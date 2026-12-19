import Foundation
import SwiftUI
import AppKit

/// Drains a pipe on a background queue so a chatty child process cannot block on a
/// full pipe buffer, and the collected output survives the process exiting.
private final class PipeCollector: @unchecked Sendable {
    private let pipe: Pipe
    private let lock = NSLock()
    private var data = Data()

    init(_ pipe: Pipe) {
        self.pipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else { return }
            self.lock.lock(); self.data.append(chunk); self.lock.unlock()
        }
    }

    func finish() {
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = pipe.fileHandleForReading.availableData
        guard !rest.isEmpty else { return }
        lock.lock(); data.append(rest); lock.unlock()
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// Call summary through the Claude Code CLI (`claude -p`), when it is installed.
@MainActor
final class SummarizerAvailability: ObservableObject {
    /// Observable, unlike a bare static: the menu is often rendered before detection
    /// finishes, and SwiftUI has no way to notice a plain global changing.
    @Published private(set) var claudePath: String?
    @Published private(set) var isDetecting = false
    @Published var error: String?

    /// A path the user picked by hand, for installs no heuristic will guess.
    @AppStorage("claudeCLIPath") private var manualPath = ""
    /// This is an optional feature, so the setup card has to be silenceable.
    @AppStorage("claudeSetupDismissed") var setupDismissed = false

    var isAvailable: Bool { claudePath != nil }
    var needsSetup: Bool { !isAvailable && !isDetecting }

    /// The Claude desktop app is a different product and ships no CLI. Worth saying out
    /// loud: "I already have Claude installed" is otherwise a reasonable thing to think.
    var desktopAppInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "/Applications/Claude.app")
            || fm.fileExists(atPath: NSString(string: "~/Applications/Claude.app").expandingTildeInPath)
    }

    func detect() async {
        isDetecting = true
        error = nil
        if !manualPath.isEmpty, FileManager.default.isExecutableFile(atPath: manualPath) {
            claudePath = manualPath
        } else {
            claudePath = await Summarizer.locateClaude()
        }
        Summarizer.claudePath = claudePath
        isDetecting = false
    }

    /// Lets the user point at the binary when nothing automatic finds it.
    func chooseManually() async {
        let panel = NSOpenPanel()
        panel.title = "Locate the Claude Code CLI"
        panel.message = "Select the claude executable. Running `which claude` in a terminal prints its path."
        panel.prompt = "Use This"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSString(string: "~/.local/bin").expandingTildeInPath)

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            error = "\(url.lastPathComponent) is not executable."
            return
        }

        isDetecting = true
        let verified = await Summarizer.verifyClaude(at: url.path)
        isDetecting = false

        guard verified else {
            error = "\(url.lastPathComponent) does not look like the Claude Code CLI."
            return
        }

        manualPath = url.path
        claudePath = url.path
        Summarizer.claudePath = url.path
        error = nil
    }

    func openInstallPage() {
        guard let url = URL(string: "https://docs.claude.com/en/docs/claude-code/setup") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Call summary through the Claude Code CLI (`claude -p`), when it is installed.
enum Summarizer {
    /// Mirrors SummarizerAvailability for the non-UI code paths.
    static var claudePath: String?

    static var isAvailable: Bool { claudePath != nil }

    /// Looks in the usual install locations, then asks a login shell.
    static func locateClaude() async -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.bun/bin/claude",
            "\(home)/.volta/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/node_modules/.bin/claude",
        ]
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return found
        }
        return await shellLookup()
    }

    /// Confirms a chosen binary really is Claude Code before trusting it.
    static func verifyClaude(at path: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["--version"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: false)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                    if process.isRunning { process.terminate() }
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = (String(data: data, encoding: .utf8) ?? "").lowercased()
                continuation.resume(returning: output.contains("claude code"))
            }
        }
    }

    /// A GUI app inherits none of the user's shell PATH. `-i` matters: PATH is usually set
    /// in ~/.zshrc, which a non-interactive login shell never reads.
    private static func shellLookup() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-ilc", "command -v claude"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                // An interactive shell must never be able to block on input.
                process.standardInput = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                // A heavy ~/.zshrc can be slow; do not let startup wait on it forever.
                let deadline = DispatchTime.now() + 10
                DispatchQueue.global().asyncAfter(deadline: deadline) {
                    if process.isRunning { process.terminate() }
                }

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                let path = String(data: data, encoding: .utf8)?
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .last(where: { !$0.isEmpty }) ?? ""

                continuation.resume(
                    returning: FileManager.default.isExecutableFile(atPath: path) ? path : nil
                )
            }
        }
    }

    static func summarize(
        transcriptURL: URL,
        language: TranscriptLanguage,
        into folder: URL,
        visual: VisualAnalyzer.Report? = nil,
        showScreenshots: Bool = false
    ) async throws -> URL {
        guard let claudePath else {
            throw TranscriberError.processFailed("claude", -1, "Claude CLI not found")
        }
        let transcript = try String(contentsOf: transcriptURL, encoding: .utf8)

        // Each language gets its own prompt so the summary comes back in the language
        // the meeting was actually held in, with headings that match.
        let headings = language.summaryHeadings
        let instruction: String
        switch language {
        case .ukrainian:
            instruction = """
            Нижче транскрипт робочого дзвінка. Склади стислий підсумок у markdown українською зі структурою:
            ## \(headings.topics)
            ## \(headings.decisions)
            ## \(headings.actions)
            (з відповідальними, якщо вони зрозумілі з розмови; якщо рішень або завдань немає — так і напиши).
            Не переказуй дослівно, лише суть.
            """
        case .english:
            instruction = """
            Below is a transcript of a work call. Write a concise markdown summary in English structured as:
            ## \(headings.topics)
            ## \(headings.decisions)
            ## \(headings.actions)
            (with owners when clear from the conversation; if there are none, say so).
            Do not retell verbatim, distill the essence.
            """
        case .spanish:
            instruction = """
            A continuación hay la transcripción de una llamada de trabajo. Escribe un resumen conciso en markdown en español con esta estructura:
            ## \(headings.topics)
            ## \(headings.decisions)
            ## \(headings.actions)
            (con responsables cuando se deduzcan de la conversación; si no hay decisiones o tareas, indícalo).
            No repitas literalmente, extrae lo esencial.
            """
        case .german:
            instruction = """
            Unten steht das Transkript eines Arbeitsgesprächs. Schreibe eine knappe Zusammenfassung in Markdown auf Deutsch mit dieser Struktur:
            ## \(headings.topics)
            ## \(headings.decisions)
            ## \(headings.actions)
            (mit Verantwortlichen, sofern aus dem Gespräch erkennbar; falls es keine gibt, schreibe das).
            Nicht wörtlich nacherzählen, nur das Wesentliche.
            """
        case .russian:
            instruction = """
            Ниже транскрипт рабочего звонка. Составь краткое саммари в markdown на русском со структурой:
            ## \(headings.topics)
            ## \(headings.decisions)
            ## \(headings.actions)
            (с ответственными, если они понятны из разговора; если решений или задач нет — так и напиши).
            Не пересказывай дословно, только суть.
            """
        }
        let context = visual.map { videoContext($0, folder: folder, language: language, showScreenshots: showScreenshots) }
        let prompt = [instruction, context?.text, transcript].compactMap { $0 }.joined(separator: "\n\n")
        let summary = try await runClaude(claudePath, prompt: prompt, readableFolder: context?.imagesFolder)
        let summaryURL = folder.appendingPathComponent("summary.md")
        try summary.write(to: summaryURL, atomically: true, encoding: .utf8)
        return summaryURL
    }

    /// Rewrites an existing summary following a free-form request from the user. The
    /// transcript goes along so Claude can add things the first pass left out.
    static func revise(summaryURL: URL, transcriptURL: URL, request: String) async throws {
        guard let claudePath else {
            throw TranscriberError.processFailed("claude", -1, "Claude CLI not found")
        }
        let summary = try String(contentsOf: summaryURL, encoding: .utf8)
        let transcript = (try? String(contentsOf: transcriptURL, encoding: .utf8)) ?? ""

        let prompt = """
        You are editing the markdown summary of a work call. Apply the user's request to the \
        current summary and reply with the complete updated summary only: no preamble, no \
        commentary, no code fences. Keep the summary's language and structure unless the \
        request asks otherwise. Use the transcript as the source of truth for facts.

        <request>
        \(request)
        </request>

        <current_summary>
        \(summary)
        </current_summary>

        <transcript>
        \(transcript)
        </transcript>
        """
        let revised = try await runClaude(claudePath, prompt: prompt)
        try revised.write(to: summaryURL, atomically: true, encoding: .utf8)
    }

    /// Runs `claude -p` and returns its stdout, throwing on a failure or an empty reply.
    /// What the video adds to the transcript: who was on the call, and what was on screen —
    /// as text read on the Mac, and optionally the screenshots for Claude to look at.
    private static func videoContext(
        _ report: VisualAnalyzer.Report, folder: URL, language: TranscriptLanguage, showScreenshots: Bool
    ) -> (text: String, imagesFolder: URL?) {
        var parts: [String] = []
        let labels = language.speakerLabels
        if !report.participants.isEmpty || report.me != nil {
            var line = "Context from the call's video:"
            if !report.participants.isEmpty {
                line += " participants seen on screen: \(report.participants.joined(separator: ", "))."
            }
            if let me = report.me {
                line += " Lines labelled \"\(labels.me)\" are \(me) (the person who recorded the call)."
            }
            line += " Use real names for owners of action items when the transcript makes them clear."
            parts.append(line)
        }

        // Text read from frames where the picture changed: slides, shared screens, documents.
        // Lines repeated from earlier frames (call UI, panels) are dropped; the total is capped.
        var seen = Set<String>()
        var screens: [String] = []
        var budget = 12_000
        for keyframe in report.keyframes {
            let fresh = keyframe.text.split(separator: "\n").map(String.init).filter { line in
                let key = line.lowercased()
                return line.count > 2 && seen.insert(key).inserted
            }
            guard fresh.count >= 3, budget > 0 else { continue }
            let block = "[\(Self.clock(keyframe.time))]\n" + fresh.joined(separator: "\n")
            screens.append(String(block.prefix(budget)))
            budget -= block.count
        }

        var imagesFolder: URL?
        var images: [String] = []
        if showScreenshots, !report.keyframes.isEmpty {
            let framesURL = folder.appendingPathComponent(VisualAnalyzer.framesFolder)
            // At most ten, spread over the call.
            let step = max(1, Int((Double(report.keyframes.count) / 10).rounded(.up)))
            images = stride(from: 0, to: report.keyframes.count, by: step).map {
                let keyframe = report.keyframes[$0]
                return "[\(Self.clock(keyframe.time))] \(framesURL.appendingPathComponent(keyframe.image).path)"
            }
            imagesFolder = framesURL
        }

        if !screens.isEmpty || !images.isEmpty {
            var block = "What was shown on screen during the call"
            if !screens.isEmpty {
                block += " — text read from the screen, by timestamp:\n\n" + screens.joined(separator: "\n\n")
            }
            if !images.isEmpty {
                block += "\n\nScreenshots of what was on screen (open them with the Read tool):\n" + images.joined(separator: "\n")
            }
            block += "\n\nIf the screen showed real content (slides, documents, dashboards, code) and not just faces or the call app, add a final section \"## \(language.shownHeading)\" with what was shown and the key facts or numbers from it, tied to the discussion. Otherwise leave that section out."
            parts.append(block)
        }
        return (parts.joined(separator: "\n\n"), imagesFolder)
    }

    private static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    private static func runClaude(_ claudePath: String, prompt: String, readableFolder: URL? = nil) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claudePath)
        var arguments = ["-p", prompt, "--output-format", "text"]
        if let readableFolder {
            // Lets Claude open the screenshots and nothing else.
            arguments += ["--allowedTools", "Read", "--add-dir", readableFolder.path]
        }
        process.arguments = arguments
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        // Without this the CLI waits a few seconds for stdin data that never comes.
        process.standardInput = FileHandle.nullDevice

        // Both pipes are drained while the process runs. Reading only after it exits
        // deadlocks once a child fills the 64 KB pipe buffer, and setting the termination
        // handler after run() races with a process that exits immediately.
        let out = PipeCollector(outputPipe)
        let err = PipeCollector(errorPipe)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in
                out.finish()
                err.finish()
                continuation.resume()
            }
            do {
                try process.run()
            } catch {
                out.finish()
                err.finish()
                continuation.resume()
            }
        }

        let output = out.string
        guard process.terminationStatus == 0, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranscriberError.processFailed("claude", process.terminationStatus, err.string)
        }
        return output
    }
}
