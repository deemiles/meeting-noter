import Foundation
import AppKit

/// Moves finished recordings to Google Drive and off the Mac.
///
/// The flow for one recording: transcript ready → its own folder in Drive → transcript and
/// summary copied there → video uploaded in resumable chunks → the upload's MD5 checked
/// against the local file → only then the local video is deleted. Transcript, summary and
/// meta stay on the Mac: they are small, and search and Claude need them.
@MainActor
final class DriveSync: ObservableObject {
    @Published private(set) var account: String?
    @Published private(set) var folderName: String?
    @Published private(set) var folderLink: String?
    @Published private(set) var isConnecting = false
    @Published var error: String?
    /// Video upload progress, 0…1, per recording id.
    @Published private(set) var progress: [String: Double] = [:]
    /// Recordings whose video is being fetched back from Drive.
    @Published private(set) var downloading: Set<String> = []
    /// The last upload error per recording, until it succeeds.
    @Published private(set) var failures: [String: String] = [:]
    /// Send each new recording to Drive as soon as its transcript is ready.
    @Published var autoUploadNew: Bool {
        didSet { defaults.set(autoUploadNew, forKey: "driveAutoUpload") }
    }

    weak var store: AppState?

    private var api: DriveAPI?
    private(set) var folderID: String?
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryDelay: TimeInterval = 60
    private let defaults = UserDefaults.standard

    var isConfigured: Bool { GoogleOAuthConfig.current != nil }
    var isConnected: Bool { api != nil && account != nil && folderID != nil }

    init() {
        autoUploadNew = UserDefaults.standard.object(forKey: "driveAutoUpload") as? Bool ?? true
        account = defaults.string(forKey: "driveAccount")
        folderID = defaults.string(forKey: "driveFolderID")
        folderName = defaults.string(forKey: "driveFolderName")
        folderLink = defaults.string(forKey: "driveFolderLink")
        if let config = GoogleOAuthConfig.current, account != nil, Keychain.get("refresh_token") != nil {
            api = makeAPI(config: config)
        } else {
            account = nil
        }
    }

    /// Picks up uploads that a quit or a lost connection interrupted.
    func start() {
        resumePending()
    }

    // MARK: - Connection

    /// Signs in and lets the user pick the destination folder in Google's own picker.
    /// Picking nothing keeps the current folder, or creates "Meeting Noter" at the top of
    /// My Drive. Also used to change the folder later.
    func connect() {
        guard let config = GoogleOAuthConfig.current else {
            error = DriveError.notConfigured.localizedDescription
            return
        }
        guard !isConnecting else { return }
        isConnecting = true
        error = nil

        Task {
            var rollback: (() -> Void)?
            defer {
                rollback?()
                isConnecting = false
            }
            do {
                let grant = try await GoogleAuth.authorize(config: config)
                // Stored first: the calls below may need to refresh the access token.
                let previousToken = Keychain.get("refresh_token")
                Keychain.set(grant.refreshToken, for: "refresh_token")
                rollback = { Keychain.set(previousToken, for: "refresh_token") }
                let api = makeAPI(config: config, accessToken: grant.accessToken, expiresAt: grant.expiresAt)

                var folder: DriveFile?
                if let picked = grant.pickedIDs.first, let file = try await api.file(picked), file.isFolder {
                    folder = file
                }
                if folder == nil, let current = folderID,
                   let file = try await api.file(current), file.isFolder, file.trashed != true {
                    folder = file
                }
                if folder == nil {
                    folder = try await api.createFolder(name: "Meeting Noter", parent: nil)
                }
                let email = try await api.userEmail()

                rollback = nil
                self.api = api
                setFolder(folder!)
                account = email
                defaults.set(email, forKey: "driveAccount")
                failures = [:]
                resumePending()
            } catch DriveError.cancelled {
                // The user closed the consent screen; nothing to report.
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func disconnect() {
        worker?.cancel()
        retryTask?.cancel()
        worker = nil
        queue = []
        progress = [:]
        if let token = Keychain.get("refresh_token") {
            Task { await GoogleAuth.revoke(token: token) }
        }
        Keychain.set(nil, for: "refresh_token")
        api = nil
        account = nil
        folderID = nil
        folderName = nil
        folderLink = nil
        for key in ["driveAccount", "driveFolderID", "driveFolderName", "driveFolderLink"] {
            defaults.removeObject(forKey: key)
        }
    }

    func openFolderInDrive() {
        if let folderLink, let url = URL(string: folderLink) {
            NSWorkspace.shared.open(url)
        }
    }

    private func setFolder(_ folder: DriveFile) {
        folderID = folder.id
        folderName = folder.name ?? "Meeting Noter"
        folderLink = folder.webViewLink ?? "https://drive.google.com/drive/folders/\(folder.id)"
        defaults.set(folderID, forKey: "driveFolderID")
        defaults.set(folderName, forKey: "driveFolderName")
        defaults.set(folderLink, forKey: "driveFolderLink")
    }

    private func makeAPI(config: GoogleOAuthConfig, accessToken: String? = nil, expiresAt: Date = .distantPast) -> DriveAPI {
        let api = DriveAPI(config: config, accessToken: accessToken, expiresAt: expiresAt)
        Task {
            await api.setSignedOutHandler { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.disconnect()
                    self.error = "Google Drive access was revoked — connect again in Settings."
                }
            }
        }
        return api
    }

    // MARK: - Queue

    /// Recordings with a transcript whose video is still only on this Mac and was never
    /// queued — the ones recorded before Drive was connected.
    var localOnly: [Recording] {
        (store?.recordings ?? []).filter {
            $0.meta.status == .done && $0.hasLocalVideo && $0.meta.cloud == nil
        }
    }

    func uploadLocalOnly() {
        for recording in localOnly { store?.moveToDrive(recording.id) }
    }

    /// Queues a recording for upload. Does nothing until its transcript is ready.
    func enqueue(_ id: String) {
        guard isConnected else { return }
        store?.updateMeta(id) { meta in
            if meta.cloud == nil { meta.cloud = CloudInfo() }
        }
        failures[id] = nil
        if !queue.contains(id) { queue.append(id) }
        runQueue()
    }

    /// Re-copies the transcript and summary of a recording that is already in Drive.
    func syncTexts(_ id: String) {
        guard store?.recording(id)?.meta.cloud != nil else { return }
        enqueue(id)
    }

    func retry(_ id: String) {
        enqueue(id)
    }

    private func resumePending() {
        guard isConnected else { return }
        for recording in store?.recordings ?? [] where recording.meta.cloud != nil
            && recording.meta.status == .done
            && (recording.hasLocalVideo || recording.meta.cloud?.folderID == nil) {
            enqueue(recording.id)
        }
    }

    private func runQueue() {
        guard worker == nil else { return }
        worker = Task {
            // Taken off the queue before it runs, so a change made meanwhile (a fresh
            // summary, say) queues it again instead of being lost.
            while !Task.isCancelled, !queue.isEmpty {
                await process(queue.removeFirst())
            }
            worker = nil
        }
    }

    private func process(_ id: String) async {
        // Wait for the transcript, and for the video to be read: once it is uploaded the
        // local copy goes. Both re-queue the recording when they finish.
        guard let api, let rootID = folderID,
              let recording = store?.recording(id),
              recording.meta.status == .done,
              store?.analyzing.contains(id) != true else { return }
        do {
            let folder = try await ensureFolder(for: recording, api: api, rootID: rootID)
            try await uploadTexts(of: recording, to: folder, api: api)

            if recording.hasLocalVideo {
                if store?.recording(id)?.meta.cloud?.videoID == nil {
                    progress[id] = 0
                    try await uploadVideo(of: recording, to: folder, api: api)
                }
                // Only a verified copy in Drive lets the local file go.
                if store?.recording(id)?.meta.cloud?.videoID != nil, store?.recording(id)?.meta.status == .done {
                    try FileManager.default.removeItem(at: recording.movieURL)
                    store?.updateMeta(id) { _ in }
                }
            }
            progress[id] = nil
            failures[id] = nil
            retryDelay = 60
        } catch is CancellationError {
            progress[id] = nil
        } catch {
            progress[id] = nil
            failures[id] = error.localizedDescription
            if Self.isTransient(error) { scheduleRetry() }
        }
    }

    private func ensureFolder(for recording: Recording, api: DriveAPI, rootID: String) async throws -> String {
        if let existing = recording.meta.cloud?.folderID { return existing }
        guard let root = try await api.file(rootID), root.trashed != true else {
            error = DriveError.folderMissing.localizedDescription
            throw DriveError.folderMissing
        }
        let folder = try await api.createFolder(name: recording.id, parent: root.id)
        store?.updateMeta(recording.id) {
            $0.cloud?.folderID = folder.id
            $0.cloud?.folderLink = folder.webViewLink
        }
        return folder.id
    }

    private func uploadTexts(of recording: Recording, to folder: String, api: DriveAPI) async throws {
        let files: [(URL, String, WritableKeyPath<CloudInfo, String?>)] = [
            (recording.transcriptURL, "text/plain", \.transcriptID),
            (recording.subtitlesURL, "application/x-subrip", \.subtitlesID),
            (recording.summaryURL, "text/markdown", \.summaryID),
        ]
        for (url, mime, key) in files {
            guard let data = try? Data(contentsOf: url) else { continue }
            let existing = store?.recording(recording.id)?.meta.cloud?[keyPath: key]
            let file = try await api.put(data, name: url.lastPathComponent, mimeType: mime,
                                         parent: folder, existing: existing)
            store?.updateMeta(recording.id) { $0.cloud?[keyPath: key] = file.id }
        }
    }

    private func uploadVideo(of recording: Recording, to folder: String, api: DriveAPI) async throws {
        let id = recording.id
        let movieURL = recording.movieURL
        let file = try await api.uploadResumable(
            fileURL: movieURL,
            name: "\(id).mov",
            mimeType: "video/quicktime",
            parent: folder,
            session: store?.recording(id)?.meta.cloud?.uploadSession,
            onSession: { session in
                Task { @MainActor [weak self] in
                    self?.store?.updateMeta(id) { $0.cloud?.uploadSession = session }
                }
            },
            onProgress: { fraction in
                Task { @MainActor [weak self] in
                    guard self?.progress[id] != nil else { return }
                    self?.progress[id] = fraction
                }
            }
        )

        let localMD5 = try await Task.detached { try FileChecksum.md5(of: movieURL) }.value
        guard file.md5Checksum?.lowercased() == localMD5 else {
            try? await api.trash(file.id)
            store?.updateMeta(id) { $0.cloud?.uploadSession = nil }
            throw DriveError.checksumMismatch
        }
        store?.updateMeta(id) {
            $0.cloud?.videoID = file.id
            $0.cloud?.videoLink = file.webViewLink
            $0.cloud?.uploadSession = nil
        }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 1800)
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            resumePending()
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        if let drive = error as? DriveError { return drive.isTransient }
        return false
    }

    // MARK: - Other operations

    /// Fetches the video back, for a re-transcription.
    func downloadVideo(of recording: Recording) async throws {
        guard let videoID = recording.meta.cloud?.videoID else { throw DriveError.badResponse }
        guard let api else { throw DriveError.notConnected }
        downloading.insert(recording.id)
        defer { downloading.remove(recording.id) }
        let partial = recording.folder.appendingPathComponent("recording.download")
        try await api.download(videoID, to: partial)
        try FileManager.default.moveItem(at: partial, to: recording.movieURL)
    }

    /// Moves the recording's Drive folder to the Drive trash, alongside the local delete.
    func trash(_ cloud: CloudInfo?) {
        guard let api, let folder = cloud?.folderID ?? cloud?.videoID else { return }
        Task { try? await api.trash(folder) }
    }

    func openInDrive(_ recording: Recording) {
        let link = recording.meta.cloud?.videoLink ?? recording.meta.cloud?.folderLink
        if let link, let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }
}
