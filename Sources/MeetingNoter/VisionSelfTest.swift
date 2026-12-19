#if DEBUG
import Foundation
import AppKit
import Vision

/// `MeetingNoter --vision-selftest`: draws call-app-like frames (three tiles, one outlined)
/// in Meet, Zoom and Teams colours, runs the real detection on them and checks who it
/// thinks is talking — including frames with colourful video and no outline at all.
enum VisionSelfTest {
    private static let people = ["Anna Kovalenko", "Mark Stein", "Dmytro Trubitsyn (You)"]

    static func run() -> Bool {
        var failed = false
        func check(_ ok: Bool, _ message: String) {
            print(ok ? "PASS" : "FAIL", message)
            if !ok { failed = true }
        }
        let styles: [(String, NSColor)] = [
            ("Meet", NSColor(red: 0.54, green: 0.71, blue: 0.97, alpha: 1)),
            ("Zoom", NSColor(red: 0.18, green: 0.80, blue: 0.25, alpha: 1)),
            ("Teams", NSColor(red: 0.48, green: 0.43, blue: 0.96, alpha: 1)),
        ]
        var observations: [VisualAnalyzer.Observation] = []
        var time = 0.0
        for (style, color) in styles {
            for speaker in [0, 1, 2, nil] as [Int?] {
                let image = draw(outlined: speaker, color: color, busyVideo: true)
                let (names, lit) = detect(image)
                let expected = speaker.map { [NameCandidate(people[$0], box: CGRect(x: 0, y: 0.5, width: 0.1, height: 0.02))!.name] } ?? []
                check(Set(names).count == 3, "\(style): read all three names (\(names))")
                check(lit == expected, "\(style): outlined \(speaker.map { people[$0] } ?? "nobody") → detected \(lit)")
                observations.append(.init(time: time, names: names, highlighted: lit))
                time += 1
            }
        }

        // Speaker assignment over those frames: Them lines at Anna's and Mark's frames.
        let report = VisualAnalyzer.Report(participants: ["Anna Kovalenko", "Mark Stein"], me: "Dmytro Trubitsyn",
                                           observations: observations, keyframes: [], sawVideo: true)
        let segments: [(start: Double, end: Double, isMe: Bool)] = [(0, 0.2, false), (1, 1.2, false), (2, 2.2, true), (4, 4.2, false)]
        let names = VisualAnalyzer.speakerNames(for: segments, report: report)
        check(names[0] == "Anna Kovalenko" && names[1] == "Mark Stein" && names[2] == nil && names[3] == "Anna Kovalenko",
              "assigns Them lines to the outlined person (\(names.sorted { $0.key < $1.key }))")

        let oneToOne = VisualAnalyzer.Report(participants: ["Polina Pak"], me: "Dmytro Trubitsyn",
                                             observations: [], keyframes: [], sawVideo: true)
        check(VisualAnalyzer.speakerNames(for: [(0, 5, false)], report: oneToOne)[0] == "Polina Pak",
              "one-to-one call without outlines names the other person")
        check(VisualAnalyzer.isSameName("Dmytro Trubitsyn", "Dmvtro Trubitsyn")
              && !VisualAnalyzer.isSameName("Anna Kovalenko", "Mark Stein"), "folds OCR misspellings only")
        print(failed ? "\nVISION SELFTEST FAILED" : "\nVISION SELFTEST PASSED")
        return !failed
    }

    private static func detect(_ image: CGImage) -> ([String], [String]) {
        guard let frame = Frame(image),
              let lines = try? VisualAnalyzer.recognizeText(in: image, level: .accurate, minimumHeight: 0.008)
        else { return ([], []) }
        var names: [String] = [], lit: [String] = []
        for line in lines {
            guard let candidate = NameCandidate(line.text, box: line.box) else { continue }
            names.append(candidate.name)
            if frame.isOutlined(nameBox: line.box) { lit.append(candidate.name) }
        }
        return (names, lit)
    }

    /// 1600×1000, dark call UI, three tiles; the speaking one gets a 4 px outline.
    private static func draw(outlined: Int?, color: NSColor, busyVideo: Bool) -> CGImage {
        let size = NSSize(width: 1600, height: 1000)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(white: 0.12, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        for index in 0..<3 {
            let tile = NSRect(x: 60 + CGFloat(index) * 510, y: 250, width: 480, height: 420)
            // Colourful "webcam" content, the usual source of false outlines.
            NSColor(white: 0.25, alpha: 1).setFill()
            NSBezierPath(roundedRect: tile, xRadius: 12, yRadius: 12).fill()
            if busyVideo {
                for stripe in 0..<6 {
                    NSColor(hue: CGFloat(stripe) / 6, saturation: 0.8, brightness: 0.8, alpha: 1).setFill()
                    NSRect(x: tile.minX + 60 + CGFloat(stripe) * 55, y: tile.minY + 120, width: 40, height: 220).fill()
                }
            }
            if index == outlined {
                color.setStroke()
                let path = NSBezierPath(roundedRect: tile.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12)
                path.lineWidth = 4
                path.stroke()
            }
            let label = NSAttributedString(string: people[index], attributes: [
                .font: NSFont.systemFont(ofSize: 20, weight: .medium), .foregroundColor: NSColor.white,
            ])
            label.draw(at: NSPoint(x: tile.minX + 16, y: tile.minY + 14))
        }
        image.unlockFocus()
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }
}
#endif
