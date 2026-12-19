import Foundation
import AVFoundation
import Vision
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// What the video shows, read on the Mac with Apple Vision — nothing leaves the machine.
///
/// Two things come out of it:
/// - **Who speaks.** The system-audio track is everyone but you, so the transcript can only
///   say "Them". Every call app prints names on the video tiles and outlines the tile of
///   whoever is talking (Meet blue, Zoom green, Teams purple, Slack green). Sampling frames,
///   reading the names and noticing which one sits in an outlined tile tells the voices
///   apart; a one-to-one call needs only the other person's name.
/// - **What was shown.** Frames that settle on something new — a slide, a shared screen, a
///   document — are kept as small JPEGs with their text, for the summary and the window.
enum VisualAnalyzer {
    static let reportName = "visual.json"
    static let framesFolder = "frames"

    struct Report: Codable {
        var version = 1
        /// Names seen on the video, without the user's own.
        var participants: [String]
        /// The user's own name, when the app marked it ("(You)") or it lit up while they spoke.
        var me: String?
        var observations: [Observation]
        var keyframes: [Keyframe]
        /// False when every frame was black — a window off screen or on another Space.
        var sawVideo: Bool
    }

    /// One sampled frame: the names visible on it, and which of them were outlined.
    struct Observation: Codable {
        let time: Double
        let names: [String]
        let highlighted: [String]
    }

    struct Keyframe: Codable, Identifiable {
        let time: Double
        let image: String
        let text: String
        var id: String { image }
    }

    struct Progress { let fraction: Double }

    // MARK: - Analysis

    static func analyze(
        movie: URL,
        into folder: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Report {
        let asset = AVURLAsset(url: movie)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            return Report(participants: [], me: nil, observations: [], keyframes: [], sawVideo: false)
        }
        let duration = try await asset.load(.duration).seconds
        // About one frame every 1.5 s, but never more than ~1500 for a very long call.
        let interval = max(1.5, duration / 1500)
        let times = stride(from: min(1, duration / 2), to: duration, by: interval)
            .map { CMTime(seconds: $0, preferredTimescale: 600) }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: min(0.5, interval / 3), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let framesURL = folder.appendingPathComponent(framesFolder, isDirectory: true)
        try? FileManager.default.removeItem(at: framesURL)
        try FileManager.default.createDirectory(at: framesURL, withIntermediateDirectories: true)

        var observations: [Observation] = []
        var keyframes: [Keyframe] = []
        var selfNames: [String: Int] = [:]
        var sawVideo = false
        var keyTracker = KeyframeTracker()
        var done = 0

        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            done += 1
            onProgress?(Double(done) / Double(max(times.count, 1)))
            guard case .success(let requested, let image, _) = result else { continue }
            let time = requested.seconds

            guard let frame = Frame(image) else { continue }
            if frame.isBlank { continue }
            sawVideo = true

            let lines = try recognizeText(in: image, level: .accurate, minimumHeight: 0.008)
            var names: [String] = []
            var highlighted: [String] = []
            for line in lines {
                guard let candidate = NameCandidate(line.text, box: line.box) else { continue }
                if candidate.isSelf { selfNames[candidate.name, default: 0] += 1 }
                if !names.contains(candidate.name) { names.append(candidate.name) }
                if frame.isOutlined(nameBox: line.box), !highlighted.contains(candidate.name) {
                    highlighted.append(candidate.name)
                }
            }
            observations.append(Observation(time: time, names: names, highlighted: highlighted))

            if keyTracker.isNewKeyframe(frame.thumbnail), keyframes.count < 60 {
                let name = String(format: "frame-%05d.jpg", Int(time))
                let url = framesURL.appendingPathComponent(name)
                if writeJPEG(image, to: url, maxWidth: 1400) {
                    let text = lines
                        .filter { !$0.isChrome }
                        .map(\.text)
                        .joined(separator: "\n")
                    keyframes.append(Keyframe(time: time, image: name, text: String(text.prefix(2000))))
                }
            }
        }

        let report = summarize(observations: observations, selfNames: selfNames,
                               keyframes: keyframes, sawVideo: sawVideo)
        try save(report, in: folder)
        return report
    }

    /// Names worth keeping: on screen in a good share of frames, or seen speaking.
    private static func summarize(
        observations raw: [Observation], selfNames rawSelf: [String: Int],
        keyframes: [Keyframe], sawVideo: Bool
    ) -> Report {
        // OCR misreads small labels now and then ("Dmvtro" for "Dmytro"): fold each
        // spelling into the most frequent one within a couple of letters of it.
        var frequency: [String: Int] = [:]
        for observation in raw { for name in observation.names { frequency[name, default: 0] += 1 } }
        var canonical: [String: String] = [:]
        var kept: [String] = []
        for name in frequency.keys.sorted(by: { (frequency[$0]!, $1) > (frequency[$1]!, $0) }) {
            if let match = kept.first(where: { Self.isSameName($0, name) }) {
                canonical[name] = match
            } else {
                kept.append(name)
                canonical[name] = name
            }
        }
        func fold(_ names: [String]) -> [String] {
            var out: [String] = []
            for name in names { let c = canonical[name] ?? name; if !out.contains(c) { out.append(c) } }
            return out
        }
        let observations = raw.map {
            Observation(time: $0.time, names: fold($0.names), highlighted: fold($0.highlighted))
        }
        var selfNames: [String: Int] = [:]
        for (name, count) in rawSelf { selfNames[canonical[name] ?? name, default: 0] += count }

        var seen: [String: Int] = [:]
        var lit: [String: Int] = [:]
        for observation in observations {
            for name in observation.names { seen[name, default: 0] += 1 }
            for name in observation.highlighted { lit[name, default: 0] += 1 }
        }
        let frames = max(observations.count, 1)
        let me = selfNames.max { $0.value < $1.value }?.key
        let participants = seen
            .filter { name, count in
                name != me && (Double(count) / Double(frames) >= 0.2 || (lit[name] ?? 0) >= 2)
            }
            .sorted { $0.value > $1.value }
            .map(\.key)
        return Report(participants: participants, me: me, observations: observations,
                      keyframes: keyframes, sawVideo: sawVideo)
    }

    /// Two readings of one label: same length give or take, at most ~1 edit per 6 letters.
    static func isSameName(_ a: String, _ b: String) -> Bool {
        let a = Array(a.lowercased()), b = Array(b.lowercased())
        guard abs(a.count - b.count) <= 2 else { return false }
        let limit = max(1, min(a.count, b.count) / 6)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var next = [i] + Array(repeating: 0, count: b.count)
            for j in 1...max(b.count, 1) where !b.isEmpty {
                next[j] = min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            row = next
        }
        return row[b.count] <= limit
    }

    // MARK: - Speakers

    /// Decides who said each "Them" line. `segments` are (start, end, isMe) in seconds.
    /// Returns the name per segment index, nil where the video cannot tell.
    static func speakerNames(
        for segments: [(start: Double, end: Double, isMe: Bool)],
        report: Report
    ) -> [Int: String] {
        var me = report.me
        // Not marked by the app: the name that lights up while only the user talks.
        if me == nil {
            var votes: [String: Int] = [:]
            for segment in segments where segment.isMe {
                let overlapped = segments.contains { !$0.isMe && $0.start < segment.end && $0.end > segment.start }
                guard !overlapped else { continue }
                for observation in report.observations
                where observation.time >= segment.start && observation.time <= segment.end {
                    for name in observation.highlighted { votes[name, default: 0] += 1 }
                }
            }
            let total = votes.values.reduce(0, +)
            if let best = votes.max(by: { $0.value < $1.value }), best.value >= 3,
               Double(best.value) >= 0.6 * Double(total) {
                me = best.key
            }
        }
        let others = report.participants.filter { $0 != me }

        var result: [Int: String] = [:]
        for (index, segment) in segments.enumerated() where !segment.isMe {
            var votes: [String: Int] = [:]
            for observation in report.observations
            where observation.time >= segment.start - 0.75 && observation.time <= segment.end + 0.75 {
                for name in observation.highlighted where name != me && others.contains(name) {
                    votes[name, default: 0] += 1
                }
            }
            let total = votes.values.reduce(0, +)
            if let best = votes.max(by: { $0.value < $1.value }), Double(best.value) >= 0.6 * Double(total) {
                result[index] = best.key
            } else if others.count == 1 {
                result[index] = others[0]
            }
        }
        return result
    }

    /// The user's own name as the report knows it, or as speakers' highlights reveal it.
    static func me(in report: Report) -> String? { report.me }

    // MARK: - Persistence

    static func load(from folder: URL) -> Report? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(reportName)) else { return nil }
        return try? JSONDecoder().decode(Report.self, from: data)
    }

    private static func save(_ report: Report, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: folder.appendingPathComponent(reportName), options: .atomic)
    }

    // MARK: - Text recognition

    struct TextLine {
        let text: String
        /// Normalised, origin top-left.
        let box: CGRect
        /// Browser tabs and the address bar: present on every frame, never content.
        var isChrome: Bool { box.minY < 0.09 }
    }

    static func recognizeText(in image: CGImage, level: VNRequestTextRecognitionLevel,
                              minimumHeight: Float) throws -> [TextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.minimumTextHeight = minimumHeight
        request.recognitionLanguages = ["en-US", "uk-UA", "ru-RU", "de-DE", "es-ES"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.3 else { return nil }
            let box = observation.boundingBox
            return TextLine(text: candidate.string,
                            box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        }
    }

    // MARK: - Images

    @discardableResult
    static func writeJPEG(_ image: CGImage, to url: URL, maxWidth: Int) -> Bool {
        var output = image
        if image.width > maxWidth {
            let scale = Double(maxWidth) / Double(image.width)
            let size = (Int(Double(image.width) * scale), Int(Double(image.height) * scale))
            if let context = CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: size.0, height: size.1))
                output = context.makeImage() ?? image
            }
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, output, [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

// MARK: - Name candidates

/// A line of on-screen text that looks like a person's name on a video tile.
struct NameCandidate {
    let name: String
    let isSelf: Bool

    private static let selfMarker = try! NSRegularExpression(
        pattern: #"\s*[\(\[]\s*(you|me|вы|ви|я|du|tú|yo|ich)\s*[\)\]]\s*$"#, options: .caseInsensitive)
    private static let shape = try! NSRegularExpression(
        pattern: #"^\p{Lu}[\p{L}'’.\-]*(?: \p{Lu}[\p{L}'’.\-]*){0,3}$"#)

    /// UI words that look like names: capitalised, short, everywhere in call apps.
    private static let stopWords: Set<String> = [
        "people", "contributors", "participants", "chat", "admin", "share", "mute", "unmute", "leave",
        "stop", "video", "audio", "present", "presenting", "meeting", "search", "more", "settings",
        "reactions", "react", "host", "meeting host", "record", "recording", "view", "speaker",
        "gallery", "join", "invite", "add", "add people", "huddle", "slack", "zoom", "teams",
        "microsoft teams", "google meet", "meet", "you", "me", "them", "live", "raise", "raise hand",
        "apps", "activities", "captions", "close", "camera", "mic", "microphone", "screen", "end",
        "in the meeting", "waiting", "everyone", "pinned", "pin", "unpin", "remove", "more options",
        "people in call", "call", "calls", "rooms", "whiteboard", "notes", "details", "info",
        "учасники", "чат", "люди", "ви", "вы", "демонстрація", "демонстрация", "налаштування",
        "настройки", "вийти", "выйти", "камера", "мікрофон", "микрофон", "teilnehmer", "participantes",
        "new", "today", "yesterday", "home", "activity", "files", "threads", "later", "huddles",
    ]

    init?(_ raw: String, box: CGRect) {
        // Tabs and the address bar, and anything too wide to be a tile label.
        guard box.minY >= 0.09, box.width < 0.35 else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters.subtracting(CharacterSet(charactersIn: "()"))))
        let range = NSRange(text.startIndex..., in: text)
        let isSelf = Self.selfMarker.firstMatch(in: text, range: range) != nil
        if isSelf {
            text = Self.selfMarker.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        }
        text = text.split(separator: " ").joined(separator: " ")
        guard (3...40).contains(text.count),
              Self.shape.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
              !Self.stopWords.contains(text.lowercased()) else { return nil }
        // A lone word must look like a first name, not an acronym ("PDF", "UI").
        if !text.contains(" "), text == text.uppercased() { return nil }
        name = text
        self.isSelf = isSelf
    }
}

// MARK: - Pixels

/// One decoded frame: an RGBA buffer for the outline check and a tiny grey thumbnail for
/// noticing that the picture changed.
struct Frame {
    let width: Int
    let height: Int
    private let pixels: [UInt8]
    let thumbnail: [UInt8]
    let isBlank: Bool

    static let thumbWidth = 48
    static let thumbHeight = 30

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        pixels = buffer

        var thumb = [UInt8](repeating: 0, count: Self.thumbWidth * Self.thumbHeight)
        var brightest = 0
        for ty in 0..<Self.thumbHeight {
            for tx in 0..<Self.thumbWidth {
                // Average a small grid inside the cell rather than every pixel: plenty for change detection.
                var sum = 0, count = 0
                let x0 = tx * width / Self.thumbWidth, x1 = (tx + 1) * width / Self.thumbWidth
                let y0 = ty * height / Self.thumbHeight, y1 = (ty + 1) * height / Self.thumbHeight
                for y in stride(from: y0, to: y1, by: max(1, (y1 - y0) / 4)) {
                    for x in stride(from: x0, to: x1, by: max(1, (x1 - x0) / 4)) {
                        let i = (y * width + x) * 4
                        sum += (Int(buffer[i]) * 3 + Int(buffer[i + 1]) * 6 + Int(buffer[i + 2])) / 10
                        count += 1
                    }
                }
                let value = sum / max(count, 1)
                brightest = max(brightest, value)
                thumb[ty * Self.thumbWidth + tx] = UInt8(value)
            }
        }
        thumbnail = thumb
        // A hidden window records as solid black, give or take the cursor.
        isBlank = brightest < 12
    }

    /// A saturated, reasonably bright pixel: the colour of a "speaking" outline.
    private func accent(_ x: Int, _ y: Int) -> (Bool, Double) {
        let i = (y * width + x) * 4
        let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
        let maxC = max(r, g, b), minC = min(r, g, b)
        guard maxC > 0.45, (maxC - minC) / maxC > 0.35 else { return (false, 0) }
        let delta = maxC - minC
        var hue: Double
        if maxC == r { hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
        else if maxC == g { hue = (b - r) / delta + 2 }
        else { hue = (r - g) / delta + 4 }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (true, hue)
    }

    /// Share of accent pixels along a line, and their mean hue.
    private func lineAccent(xs: ClosedRange<Int>, ys: ClosedRange<Int>) -> (Double, Double) {
        var hits = 0, total = 0
        var hueSum = 0.0
        for y in ys { for x in xs {
            total += 1
            let (isAccent, hue) = accent(x, y)
            if isAccent { hits += 1; hueSum += hue }
        } }
        return (Double(hits) / Double(max(total, 1)), hits > 0 ? hueSum / Double(hits) : 0)
    }

    /// Tile labels sit in the bottom-left corner of their tile. The tile of whoever is
    /// talking gets a thin coloured outline, so look for one to the left of the name and
    /// one below it, in the same colour.
    func isOutlined(nameBox box: CGRect) -> Bool {
        let minX = Int(box.minX * Double(width)), maxX = Int(box.maxX * Double(width))
        let minY = Int(box.minY * Double(height)), maxY = Int(box.maxY * Double(height))
        let h = max(maxY - minY, 6)
        let thin = max(10, h / 2)

        // Left edge: a vertical accent line spanning from well above the name down to it.
        var leftHue: Double?
        let top = max(0, minY - 4 * h), bottom = min(height - 1, maxY)
        var x = minX - 1
        while x >= max(0, minX - 5 * h) {
            let (ratio, hue) = lineAccent(xs: x...x, ys: top...bottom)
            if ratio >= 0.85 {
                var thickness = 1
                while x - thickness >= 0, thickness <= thin,
                      lineAccent(xs: (x - thickness)...(x - thickness), ys: top...bottom).0 >= 0.85 {
                    thickness += 1
                }
                if thickness <= thin { leftHue = hue }
                break
            }
            x -= 1
        }
        guard let leftHue else { return false }

        // Bottom edge: a horizontal accent line under the name, as wide as the label.
        let left = max(0, minX - h), right = min(width - 1, maxX)
        var y = maxY + 1
        while y <= min(height - 1, maxY + 4 * h) {
            let (ratio, hue) = lineAccent(xs: left...right, ys: y...y)
            if ratio >= 0.85 {
                var thickness = 1
                while y + thickness < height, thickness <= thin,
                      lineAccent(xs: left...right, ys: (y + thickness)...(y + thickness)).0 >= 0.85 {
                    thickness += 1
                }
                let hueGap = abs(hue - leftHue)
                return thickness <= thin && min(hueGap, 1 - hueGap) < 0.08
            }
            y += 1
        }
        return false
    }
}

/// Picks frames worth keeping: the picture has settled (two calm samples in a row) and
/// differs clearly from the last frame kept. Faces moving on webcams stay under the bar;
/// a new slide or a switch to screen sharing clears it.
struct KeyframeTracker {
    private var previous: [UInt8]?
    private var lastKept: [UInt8]?
    private var calm = 0

    mutating func isNewKeyframe(_ thumbnail: [UInt8]) -> Bool {
        defer { previous = thumbnail }
        if let previous, Self.difference(previous, thumbnail) < 4 { calm += 1 } else { calm = 0 }
        guard calm >= 1 else { return false }
        if let lastKept, Self.difference(lastKept, thumbnail) < 14 { return false }
        lastKept = thumbnail
        return true
    }

    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        var sum = 0
        for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }
}
