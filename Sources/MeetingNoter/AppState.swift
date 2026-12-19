import Foundation
import SwiftUI
import AppKit
import ServiceManagement

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording(since: Date)
        case stopping
    }

    @Published var phase: Phase = .idle
    @Published var recordings: [Recording] = []
    @Published var lastError: String?
    @Published var elapsedText = ""
    @Published var searchQuery = ""
    @Published var summarizing: Set<String> = []
    /// The summary as it was before the last Claude edit, per recording, for one-step undo.
    @Published var summaryBeforeEdit: [String: String] = [:]
    @Published var transcriptionProgress: [String: TranscriptionProgress] = [:]
    @Published var viewingRecording: Recording?
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    /// The global start/stop shortcut; nil until the user picks one in Settings.
    @Published private(set) var recordHotKey: HotKey? = HotKey.load()

    /// The summary language picked last time; the fallback when the transcript's own
    /// language has no summary prompt. Seeded from the old pre-call language setting.
    @AppStorage("summaryLanguage") private var summaryLanguageRaw =
        UserDefaults.standard.string(forKey: "language") ?? TranscriptLanguage.ukrainian.rawValue
    @AppStorage("source") private var sourceRaw = CaptureSource.slack.rawValue
    @AppStorage("sounds") var soundsEnabled = true
    /// Read names and screen content from the video (on this Mac, with Apple Vision).
    @AppStorage("videoInsights") var videoInsightsEnabled = true
    /// Hand Claude the screenshots themselves, not only the text read from them.
    @AppStorage("claudeSeesScreens") var claudeSeesScreens = true

    /// Video analysis progress, 0…1, per recording id.
    @Published private(set) var analysisProgress: [String: Double] = [:]
    @Published private(set) var analyzing: Set<String> = []
    private var analysisTasks: [String: Task<Void, Never>] = [:]
    private var reportCache: [String: VisualAnalyzer.Report] = [:]

    let drive = DriveSync()

    /// The language a summary of this recording is written in unless the user picks
    /// another: the one it was last summarised in, else the language spoken on the call.
    func summaryLanguage(for recording: Recording) -> TranscriptLanguage {
        recording.meta.summaryLanguage.flatMap(TranscriptLanguage.init(rawValue:))
            ?? recording.transcriptLanguage
            ?? TranscriptLanguage(rawValue: summaryLanguageRaw)
            ?? .ukrainian
    }

    var source: CaptureSource {
        get { CaptureSource(rawValue: sourceRaw) ?? .slack }
        set { sourceRaw = newValue.rawValue }
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var filteredRecordings: [Recording] { filterRecordings(searchQuery) }

    func filterRecordings(_ query: String) -> [Recording] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return recordings }
        return recordings.filter { recording in
            recording.id.lowercased().contains(query)
                || transcriptText(for: recording).lowercased().contains(query)
        }
    }

    private var recorder: CallRecorder?
    private var currentFolder: URL?
    private var timer: Timer?
    private var hotKey: HotKeyManager?
    private var transcriptCache: [String: String] = [:]
    /// Running transcriptions, so they can be cancelled or restarted from the menu.
    private var transcriptionTasks: [String: Task<Void, Never>] = [:]

    init() {
        recordings = RecordingStore.loadAll()
        hotKey = HotKeyManager { [weak self] in
            Task { @MainActor in self?.toggleRecording() }
        }
        hotKey?.register(recordHotKey)
        drive.store = self
        drive.start()
    }

    // MARK: - Global shortcut

    /// Sets or clears the global shortcut. Returns false, keeping the previous one, when
    /// macOS refuses the combination because another app already holds it.
    @discardableResult
    func setRecordHotKey(_ newValue: HotKey?) -> Bool {
        guard hotKey?.register(newValue) ?? false else {
            hotKey?.register(recordHotKey)
            return false
        }
        recordHotKey = newValue
        HotKey.save(newValue)
        return true
    }

    /// While the user is typing a new combination, the old one must not start a recording.
    func suspendRecordHotKey() { hotKey?.register(nil) }

    func resumeRecordHotKey() { hotKey?.register(recordHotKey) }

    // MARK: - Recording

    func toggleRecording() {
        switch phase {
        case .idle: startRecording()
        case .recording: stopRecording()
        case .stopping: break
        }
    }

    func startRecording() {
        guard case .idle = phase else { return }
        // The hotkey reaches here without passing the menu's permission gate.
        guard PermissionsModel.recordingAllowed else {
            lastError = "Screen and microphone access are required — open the Meeting Noter menu to grant them."
            return
        }
        lastError = nil
        Task {
            guard let folder = try? RecordingStore.newRecordingFolder() else {
                lastError = "Could not create the recording folder."
                return
            }
            do {
                let recorder = CallRecorder(outputURL: folder.appendingPathComponent("recording.mov"))
                recorder.onStreamStopped = { [weak self] error in
                    Task { @MainActor in
                        // The stream died from the outside (a revoked permission, for instance).
                        guard let self, self.isRecording else { return }
                        self.lastError = error?.localizedDescription
                        self.stopRecording()
                    }
                }
                try await recorder.start(source: source)

                self.recorder = recorder
                self.currentFolder = folder
                self.phase = .recording(since: Date())
                self.startTimer(since: Date())
                self.playSound("Pop")

                let meta = RecordingMeta(date: Date(), language: "auto", duration: nil, status: .recording)
                RecordingStore.saveMeta(meta, in: folder)
            } catch {
                self.lastError = error.localizedDescription
                self.phase = .idle
                // Recording never started — do not keep the empty folder.
                let contents = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
                    .filter { $0 != ".DS_Store" } ?? []
                if contents.isEmpty {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
    }

    func stopRecording() {
        guard case .recording(let since) = phase, let recorder, let folder = currentFolder else { return }
        phase = .stopping
        stopTimer()

        Task {
            var meta = RecordingMeta(
                date: since,
                language: "auto",
                duration: Date().timeIntervalSince(since),
                status: .recorded
            )
            do {
                _ = try await recorder.stop()
            } catch {
                meta.status = .failed
                meta.errorMessage = error.localizedDescription
                lastError = error.localizedDescription
            }
            RecordingStore.saveMeta(meta, in: folder)

            self.recorder = nil
            self.currentFolder = nil
            self.phase = .idle
            self.playSound("Glass")

            var recording = Recording(folder: folder, meta: meta)
            recordings.insert(recording, at: 0)

            if meta.status == .recorded {
                // The video is read while whisper works on the audio; the two meet in
                // finishProcessing, which names the speakers before anything goes to Drive.
                if videoInsightsEnabled { startAnalysis(recording.id) }
                let task = Task { [weak self] in
                    _ = await self?.transcribe(recording, language: nil)
                }
                transcriptionTasks[recording.id] = task
                await task.value
            }
        }
    }

    // MARK: - Transcription

    /// Transcribes a recording. `language` nil means whisper detects it. A video that
    /// lives only in Drive is fetched first, and freed again once the transcript is done.
    @discardableResult
    func transcribe(_ recording: Recording, language: TranscriptLanguage?) async -> Recording {
        let id = recording.id
        updateMeta(id) {
            $0.status = .transcribing
            $0.errorMessage = nil
        }
        transcriptionProgress[id] = TranscriptionProgress(trackIndex: 0, trackCount: 2, fraction: 0)

        do {
            if !recording.hasLocalVideo, recording.isInCloud {
                try await drive.downloadVideo(of: recording)
            }
            let result = try await Transcriber.transcribe(
                movie: recording.movieURL,
                language: language,
                into: recording.folder
            ) { progress in
                Task { @MainActor in self.transcriptionProgress[id] = progress }
            }
            updateMeta(id) {
                $0.status = .done
                $0.language = result.language
            }
        } catch is CancellationError {
            // Cancelled from the menu — leave it ready to start again rather than "failed".
            updateMeta(id) {
                $0.status = .recorded
                $0.errorMessage = nil
            }
        } catch {
            updateMeta(id) {
                $0.status = .failed
                $0.errorMessage = error.localizedDescription
            }
        }

        transcriptionProgress[id] = nil
        transcriptionTasks[id] = nil
        transcriptCache[id] = nil

        if self.recording(id)?.meta.status == .done {
            await finishProcessing(id)
        }
        return self.recording(id) ?? recording
    }

    /// After a transcript: names the speakers from the video (reading it first if that
    /// has not happened yet), then hands the recording to Drive. A new recording goes up
    /// whole; one already there gets its new transcript, and a video fetched back for this
    /// run is let go again.
    private func finishProcessing(_ id: String) async {
        await analysisTasks[id]?.value
        if videoInsightsEnabled, let recording = recording(id), report(for: recording) == nil,
           recording.hasLocalVideo {
            startAnalysis(id)
            await analysisTasks[id]?.value
        }
        applySpeakerNames(id)
        drive.autoUploadNew ? drive.enqueue(id) : drive.syncTexts(id)
    }

    // MARK: - Video insights

    func report(for recording: Recording) -> VisualAnalyzer.Report? {
        if let cached = reportCache[recording.id] { return cached }
        let report = VisualAnalyzer.load(from: recording.folder)
        reportCache[recording.id] = report
        return report
    }

    private func startAnalysis(_ id: String) {
        guard analysisTasks[id] == nil, let recording = recording(id), recording.hasLocalVideo else { return }
        analyzing.insert(id)
        analysisProgress[id] = 0
        analysisTasks[id] = Task { [weak self] in
            do {
                let report = try await VisualAnalyzer.analyze(movie: recording.movieURL, into: recording.folder) { fraction in
                    Task { @MainActor in
                        guard let self, self.analyzing.contains(id) else { return }
                        self.analysisProgress[id] = fraction
                    }
                }
                self?.reportCache[id] = report
            } catch is CancellationError {
            } catch {
                self?.lastError = "Reading the video: \(error.localizedDescription)"
            }
            guard let self else { return }
            self.analyzing.remove(id)
            self.analysisProgress[id] = nil
            self.analysisTasks[id] = nil
            self.refreshViewer(recording)
        }
    }

    private func applySpeakerNames(_ id: String) {
        guard let recording = recording(id), recording.hasTranscript,
              let report = report(for: recording) else { return }
        if Transcriber.applySpeakerNames(in: recording.folder, language: recording.meta.language, report: report) {
            transcriptCache[id] = nil
            refreshViewer(recording)
        }
    }

    /// Reads the video of a recording made before this existed, or reads it again. A video
    /// that lives in Drive is fetched for it and let go afterwards.
    func analyzeVideo(_ recording: Recording) {
        let id = recording.id
        guard !analyzing.contains(id), recording.meta.status != .transcribing else { return }
        Task {
            if !recording.hasLocalVideo, recording.isInCloud {
                do {
                    try await drive.downloadVideo(of: recording)
                } catch {
                    lastError = error.localizedDescription
                    return
                }
            }
            reportCache[id] = nil
            startAnalysis(id)
            await analysisTasks[id]?.value
            applySpeakerNames(id)
            drive.syncTexts(id)
        }
    }

    /// Uploads a recording on request, reading its video first so nothing is lost when the
    /// local copy goes.
    func moveToDrive(_ id: String) {
        Task {
            if videoInsightsEnabled, let recording = recording(id), recording.hasLocalVideo,
               recording.meta.status == .done, report(for: recording) == nil {
                startAnalysis(id)
                await analysisTasks[id]?.value
                applySpeakerNames(id)
            }
            drive.enqueue(id)
        }
    }

    /// Starts (or restarts) a transcription, replacing one already in flight.
    /// `language` nil detects it; pass one when detection got it wrong.
    func retryTranscription(_ recording: Recording, language: TranscriptLanguage? = nil) {
        transcriptionTasks[recording.id]?.cancel()
        transcriptionTasks[recording.id] = Task { [weak self] in
            // Give the cancelled run a moment to tear its process down before starting again.
            try? await Task.sleep(for: .milliseconds(300))
            await self?.transcribe(recording, language: language)
        }
    }

    func cancelTranscription(_ recording: Recording) {
        transcriptionTasks[recording.id]?.cancel()
        transcriptionTasks[recording.id] = nil
    }

    func isTranscribing(_ recording: Recording) -> Bool {
        recording.meta.status == .transcribing
    }

    // MARK: - Summary

    /// Writes (or rewrites) the summary. The language is chosen here, after the call;
    /// nil keeps the recording's usual one.
    func generateSummary(_ recording: Recording, language chosen: TranscriptLanguage? = nil) {
        guard !summarizing.contains(recording.id), recording.hasTranscript else { return }
        summarizing.insert(recording.id)
        summaryBeforeEdit[recording.id] = nil
        let language = chosen ?? summaryLanguage(for: recording)
        summaryLanguageRaw = language.rawValue
        updateMeta(recording.id) { $0.summaryLanguage = language.rawValue }
        Task {
            do {
                _ = try await Summarizer.summarize(
                    transcriptURL: recording.transcriptURL,
                    language: language,
                    into: recording.folder,
                    visual: report(for: recording),
                    showScreenshots: claudeSeesScreens
                )
            } catch {
                lastError = error.localizedDescription
            }
            summarizing.remove(recording.id)
            refreshViewer(recording)
            drive.syncTexts(recording.id)
        }
    }

    /// Asks Claude to rewrite the summary following a free-form instruction.
    func reviseSummary(_ recording: Recording, request: String) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !summarizing.contains(recording.id),
              let previous = summaryText(for: recording) else { return }
        summarizing.insert(recording.id)
        Task {
            do {
                try await Summarizer.revise(
                    summaryURL: recording.summaryURL,
                    transcriptURL: recording.transcriptURL,
                    request: request
                )
                summaryBeforeEdit[recording.id] = previous
            } catch {
                lastError = error.localizedDescription
            }
            summarizing.remove(recording.id)
            refreshViewer(recording)
            drive.syncTexts(recording.id)
        }
    }

    func undoSummaryEdit(_ recording: Recording) {
        guard let previous = summaryBeforeEdit.removeValue(forKey: recording.id) else { return }
        do {
            try previous.write(to: recording.summaryURL, atomically: true, encoding: .utf8)
        } catch {
            lastError = error.localizedDescription
        }
        refreshViewer(recording)
        drive.syncTexts(recording.id)
    }

    // MARK: - List

    func recording(_ id: String) -> Recording? {
        recordings.first { $0.id == id }
    }

    /// Changes a recording's metadata in place and saves it. Always starts from the
    /// current copy, so the transcriber and the Drive uploader never undo each other.
    func updateMeta(_ id: String, _ change: (inout RecordingMeta) -> Void) {
        guard var recording = recording(id) else { return }
        change(&recording.meta)
        apply(recording)
    }

    private func apply(_ recording: Recording) {
        RecordingStore.saveMeta(recording.meta, in: recording.folder)
        transcriptCache[recording.id] = nil
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        }
        refreshViewer(recording)
    }

    private func refreshViewer(_ recording: Recording) {
        if viewingRecording?.id == recording.id {
            viewingRecording = recordings.first { $0.id == recording.id } ?? recording
        } else {
            objectWillChange.send() // refresh the summary buttons in the list
        }
    }

    func transcriptText(for recording: Recording) -> String {
        if let cached = transcriptCache[recording.id] { return cached }
        let text = (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) ?? ""
        transcriptCache[recording.id] = text
        return text
    }

    func summaryText(for recording: Recording) -> String? {
        guard recording.hasSummary else { return nil }
        return try? String(contentsOf: recording.summaryURL, encoding: .utf8)
    }

    func delete(_ recording: Recording) {
        transcriptionTasks[recording.id]?.cancel()
        analysisTasks[recording.id]?.cancel()
        reportCache[recording.id] = nil
        drive.trash(recording.meta.cloud)
        try? FileManager.default.trashItem(at: recording.folder, resultingItemURL: nil)
        recordings.removeAll { $0.id == recording.id }
        transcriptCache[recording.id] = nil
        if viewingRecording?.id == recording.id {
            viewingRecording = nil
        }
    }

    // MARK: - Settings

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastError = "Launch at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - Helpers

    private func startTimer(since: Date) {
        elapsedText = "00:00"
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, case .recording(let start) = self.phase else { return }
                let seconds = max(0, Int(Date().timeIntervalSince(start)))
                self.elapsedText = seconds >= 3600
                    ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
                    : String(format: "%02d:%02d", seconds / 60, seconds % 60)
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        elapsedText = ""
    }

    private func playSound(_ name: String) {
        guard soundsEnabled else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    /// Copies the summary as a chat-ready message rather than raw markdown.
    /// Returns false when there is no summary to copy.
    @discardableResult
    func copySummaryAsMessage(_ recording: Recording) -> Bool {
        guard let summary = summaryText(for: recording) else { return false }
        let language = summaryLanguage(for: recording)
        let message = SummaryFormatter.message(
            summary: summary, recording: recording, language: language
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(message, forType: .string)
        return true
    }

    func openTranscript(_ recording: Recording) {
        NSWorkspace.shared.open(recording.transcriptURL)
    }

    func openFolder(_ recording: Recording) {
        // Once the video has gone to Drive, select the folder itself.
        let target = recording.hasLocalVideo ? recording.movieURL : recording.folder
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func openBaseFolder() {
        try? FileManager.default.createDirectory(at: RecordingStore.baseFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(RecordingStore.baseFolder)
    }
}
