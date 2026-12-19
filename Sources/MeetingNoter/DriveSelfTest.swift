#if DEBUG
import Foundation

/// End-to-end check of the Drive flow against a local mock of Google (scripts/mock-google.py):
/// `MEETINGNOTER_GOOGLE_ENDPOINT=… MEETINGNOTER_HOME=<scratch copy> MeetingNoter --drive-selftest`.
/// Runs the real AppState and DriveSync — sign-in, upload with injected failures, checksum,
/// local delete, summary sync, re-transcription from Drive, trash.
@MainActor
enum DriveSelfTest {
    private static var failed = false

    static func run() async -> Bool {
        guard let endpoint = GoogleEndpoints.override else {
            print("FAIL MEETINGNOTER_GOOGLE_ENDPOINT is not set")
            return false
        }
        let state = AppEnvironment.shared.state
        let drive = state.drive
        drive.disconnect() // leftovers from an earlier run

        guard let first = state.recordings.first, first.hasLocalVideo else {
            print("FAIL no recording with a video in MEETINGNOTER_HOME")
            return false
        }
        let id = first.id
        let originalMD5 = (try? FileChecksum.md5(of: first.movieURL)) ?? ""
        let originalSize = first.localVideoSize
        print("Recording \(id): \(originalSize) bytes, md5 \(originalMD5)")

        // 1. Sign-in with the folder picked on the consent screen.
        check(!drive.isConnected, "starts disconnected")
        drive.connect()
        await wait(30) { drive.isConnected || drive.error != nil }
        check(drive.isConnected, "connected (\(drive.account ?? "-"), error: \(drive.error ?? "none"))")
        check(drive.folderName == "Picked folder", "uses the folder picked in the Picker (\(drive.folderName ?? "-"))")
        check(drive.localOnly.count == state.recordings.count, "offers \(drive.localOnly.count) older recording(s) for upload")

        // 2. Upload — the mock drops one chunk and answers another with 503.
        drive.uploadLocalOnly()
        await wait(180) {
            let r = state.recording(id)
            return (r?.hasLocalVideo == false && drive.progress[id] == nil) || drive.failures[id] != nil
        }
        var recording = state.recording(id)!
        check(drive.failures[id] == nil, "upload finished without a reported failure (\(drive.failures[id] ?? "none"))")
        check(!recording.hasLocalVideo, "local video deleted after upload")
        check(recording.meta.cloud?.videoID != nil, "video ID saved in meta.json")
        check(recording.meta.cloud?.uploadSession == nil, "upload session cleared")
        check(recording.meta.cloud?.transcriptID != nil && recording.meta.cloud?.subtitlesID != nil,
              "transcript.txt and transcript.srt copied")
        check(recording.hasTranscript, "transcript still on this Mac")
        check(state.report(for: recording)?.sawVideo == true, "video was read before its local copy went")
        check(state.transcriptText(for: recording).contains("Polina Pak:"), "transcript names the other speaker")

        var mock = await mockState(endpoint)
        let video = mock.files[recording.meta.cloud?.videoID ?? ""]
        check(video?.md5 == originalMD5 && video?.size == Int(originalSize), "Drive copy is byte-identical")
        check(video?.parents.first == recording.meta.cloud?.folderID, "video is inside the recording's folder")
        check(mock.files[recording.meta.cloud?.folderID ?? ""]?.parents.first == "F_PICKED",
              "recording's folder is inside the picked folder")
        check(mock.files[recording.meta.cloud?.folderID ?? ""]?.name == id, "recording's folder is named \(id)")
        check(mock.injectedFailures >= 2, "survived \(mock.injectedFailures) injected upload failures")
        check(mock.refreshes >= 1, "refreshed an expired access token (\(mock.refreshes)×)")

        // 3. A summary written later follows the recording to Drive.
        try? "## Topics\n- self-test".write(to: recording.summaryURL, atomically: true, encoding: .utf8)
        drive.syncTexts(id)
        // (The copied recording may already have had a summary, uploaded in step 2.)
        await wait(30) {
            mock.files[state.recording(id)?.meta.cloud?.summaryID ?? ""]?.content == "## Topics\n- self-test"
        } refresh: { mock = await mockState(endpoint) }
        recording = state.recording(id)!
        check(mock.files[recording.meta.cloud?.summaryID ?? ""]?.content == "## Topics\n- self-test", "summary.md synced")

        // ...and an edit replaces the same file instead of adding another.
        let summaryID = recording.meta.cloud?.summaryID
        try? "## Topics\n- edited".write(to: recording.summaryURL, atomically: true, encoding: .utf8)
        drive.syncTexts(id)
        await wait(30) {
            mock.files[summaryID ?? ""]?.content == "## Topics\n- edited"
        } refresh: { mock = await mockState(endpoint) }
        check(state.recording(id)?.meta.cloud?.summaryID == summaryID
              && mock.files[summaryID ?? ""]?.content == "## Topics\n- edited", "summary edit updated in place")

        // 4. Re-transcribing fetches the video back from Drive, then frees it again.
        state.retryTranscription(recording, language: .english)
        await wait(20) { state.recording(id)?.meta.status == .transcribing }
        await wait(300) {
            let r = state.recording(id)
            return r?.meta.status != .transcribing && r?.hasLocalVideo == false && drive.progress[id] == nil
        }
        recording = state.recording(id)!
        mock = await mockState(endpoint)
        check(recording.meta.status == .done, "re-transcription done (\(recording.meta.errorMessage ?? "ok"))")
        check(recording.meta.language == "en", "forced language recorded (\(recording.meta.language))")
        check(state.transcriptText(for: recording).contains("Polina Pak:")
              && state.transcriptText(for: recording).contains("Me:"), "names re-applied to the new transcript")
        check(mock.downloads == 1, "video fetched from Drive once (\(mock.downloads))")
        check(!recording.hasLocalVideo, "fetched video freed again")
        check(mock.files.values.filter { $0.name.hasSuffix(".mov") && !$0.trashed }.count == 1, "no duplicate video in Drive")

        // 5. Deleting the recording sends its Drive folder to the Drive trash.
        let folderID = recording.meta.cloud?.folderID ?? ""
        state.delete(recording)
        await wait(15) { mock.files[folderID]?.trashed == true } refresh: { mock = await mockState(endpoint) }
        check(mock.files[folderID]?.trashed == true, "Drive folder moved to the Drive trash")

        drive.disconnect()
        check(!drive.isConnected && mock.files.isEmpty == false, "disconnected")
        print(failed ? "\nSELFTEST FAILED" : "\nSELFTEST PASSED")
        return !failed
    }

    private static func check(_ condition: Bool, _ message: String) {
        print("\(condition ? "PASS" : "FAIL")  \(message)")
        if !condition { failed = true }
    }

    private static func wait(
        _ seconds: Double,
        until condition: () -> Bool,
        refresh: (() async -> Void)? = nil
    ) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            await refresh?()
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private struct MockState: Decodable {
        struct File: Decodable {
            let name: String
            let parents: [String]
            let md5: String
            let size: Int
            let trashed: Bool
            let content: String?
        }
        let files: [String: File]
        let downloads: Int
        let injectedFailures: Int
        let refreshes: Int
    }

    private static func mockState(_ endpoint: String) async -> MockState {
        let url = URL(string: "\(endpoint)/_state")!
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let state = try? JSONDecoder().decode(MockState.self, from: data) else {
            return MockState(files: [:], downloads: -1, injectedFailures: -1, refreshes: -1)
        }
        return state
    }
}
#endif
