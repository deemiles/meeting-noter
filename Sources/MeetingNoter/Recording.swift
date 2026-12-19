import Foundation

enum RecordingStatus: String, Codable {
    case recording      // capture in progress
    case recorded       // captured, not transcribed yet
    case transcribing   // transcription in progress
    case done           // transcript ready
    case failed         // something went wrong
}

struct RecordingMeta: Codable {
    var date: Date
    /// The transcript's language: detected by whisper, or forced by the user on a re-run.
    /// "auto" until the first transcription finishes.
    var language: String
    var duration: TimeInterval?
    var status: RecordingStatus
    var errorMessage: String?
    /// The language the summary was written in — picked after the call, not before it.
    var summaryLanguage: String?
    /// Where the recording lives in Google Drive. Present once it is queued for upload.
    var cloud: CloudInfo?
}

/// Drive file IDs for one recording. Every recording gets its own folder in Drive, with the
/// video, the transcript and the summary inside.
struct CloudInfo: Codable, Equatable {
    var folderID: String?
    var videoID: String?
    var videoLink: String?
    /// An unfinished resumable upload, so a restart or a lost network picks up where it was.
    var uploadSession: String?
    var transcriptID: String?
    var subtitlesID: String?
    var summaryID: String?
    var folderLink: String?

    var hasVideo: Bool { videoID != nil }
}

struct Recording: Identifiable {
    let folder: URL
    var meta: RecordingMeta

    var id: String { folder.lastPathComponent }
    var movieURL: URL { folder.appendingPathComponent("recording.mov") }
    var transcriptURL: URL { folder.appendingPathComponent("transcript.txt") }
    var subtitlesURL: URL { folder.appendingPathComponent("transcript.srt") }
    var summaryURL: URL { folder.appendingPathComponent("summary.md") }

    var hasTranscript: Bool {
        FileManager.default.fileExists(atPath: transcriptURL.path)
    }

    var hasSummary: Bool {
        FileManager.default.fileExists(atPath: summaryURL.path)
    }

    var hasLocalVideo: Bool {
        FileManager.default.fileExists(atPath: movieURL.path)
    }

    /// The video is safely in Drive (and normally gone from this Mac).
    var isInCloud: Bool { meta.cloud?.hasVideo == true }

    /// The transcript's language when it is one Meeting Noter has prompts for.
    var transcriptLanguage: TranscriptLanguage? { TranscriptLanguage(rawValue: meta.language) }

    /// Short label for the list and the header, e.g. "UK"; nil before detection.
    var languageLabel: String? {
        meta.language == "auto" || meta.language.isEmpty ? nil : meta.language.uppercased()
    }

    var localVideoSize: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: movieURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
}

enum RecordingStore {
    static var baseFolder: URL {
        #if DEBUG
        if let home = ProcessInfo.processInfo.environment["MEETINGNOTER_HOME"] {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        #endif
        return FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingNoter", isDirectory: true)
    }

    static func newRecordingFolder(date: Date = Date()) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = baseFolder.appendingPathComponent(formatter.string(from: date), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func saveMeta(_ meta: RecordingMeta, in folder: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(meta) {
            try? data.write(to: folder.appendingPathComponent("meta.json"))
        }
    }

    static func loadAll() -> [Recording] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: baseFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var result: [Recording] = []
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let metaURL = folder.appendingPathComponent("meta.json")
            let movieURL = folder.appendingPathComponent("recording.mov")

            var meta: RecordingMeta
            if let data = try? Data(contentsOf: metaURL),
               let decoded = try? decoder.decode(RecordingMeta.self, from: data) {
                meta = decoded
            } else if fm.fileExists(atPath: movieURL.path) {
                // Video without metadata (a crash before the save, say) — reconstruct it.
                let created = (try? movieURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                meta = RecordingMeta(date: created, language: "auto", duration: nil, status: .recorded)
                saveMeta(meta, in: folder)
            } else {
                // Empty folder left by a failed start — drop it.
                let contents = (try? fm.contentsOfDirectory(atPath: folder.path))?
                    .filter { $0 != ".DS_Store" } ?? []
                if contents.isEmpty {
                    try? fm.removeItem(at: folder)
                }
                continue
            }

            // If the app died mid-recording or mid-transcription, let the user retry.
            if meta.status == .transcribing || meta.status == .recording {
                meta.status = .recorded
                // The per-track wav and json are deleted by the transcriber's defer, which
                // never ran if the process was killed. They are pure scratch — a wav for an
                // hour-long call is well over a hundred megabytes.
                removeScratchFiles(in: folder)
            }
            result.append(Recording(folder: folder, meta: meta))
        }
        return result.sorted { $0.meta.date > $1.meta.date }
    }

    /// Intermediate files the transcriber writes next to the recording.
    private static func removeScratchFiles(in folder: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix("track-")
            && (name.hasSuffix(".wav") || name.hasSuffix(".json")) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
