import SwiftUI
import AppKit

/// The right-hand pane of the main window: everything about one recording.
struct RecordingDetailView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var summarizer: SummarizerAvailability
    @EnvironmentObject var drive: DriveSync
    @State private var copied: Copied?
    /// The summary language picked for this recording; nil until the user touches it.
    @State private var pickedLanguage: TranscriptLanguage?
    @State private var editRequest = ""
    @FocusState private var editFocused: Bool

    let recording: Recording

    private enum Copied { case notes, all }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                // An existing summary stays on screen while Claude edits it, so the user
                // can still read what they are asking to change.
                if let summary = state.summaryText(for: recording) {
                    summaryCard(summary)
                } else if state.summarizing.contains(recording.id) {
                    thinkingCard
                } else if recording.hasTranscript, summarizer.isAvailable {
                    summaryInvite
                }

                if let report = state.report(for: recording), !report.keyframes.isEmpty {
                    ScreensCard(recording: recording, keyframes: report.keyframes)
                }

                transcriptCard
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 22)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(detailBackground)
        .onChange(of: recording.id) {
            editRequest = ""
            pickedLanguage = nil
        }
    }

    private var detailBackground: some View {
        LinearGradient(
            colors: [.indigo.opacity(0.13), .purple.opacity(0.04), .clear],
            startPoint: .topLeading,
            endPoint: .bottom
        )
        .frame(maxHeight: 320, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(recording.meta.date, format: .dateTime.weekday(.wide).day().month(.wide).hour().minute())
                .font(.system(.title2, design: .rounded).weight(.semibold))

            HStack(spacing: 7) {
                if let duration = recording.meta.duration {
                    chip(icon: "clock", text: durationString(duration))
                }
                if let spoken = recording.languageLabel {
                    chip(icon: "waveform", text: recording.transcriptLanguage?.title ?? spoken)
                        .help("Language spoken on the call")
                }
                if recording.hasSummary {
                    chip(icon: "sparkles", text: "Summary", tint: .purple)
                }
                cloudChip
                Spacer(minLength: 0)
            }

            if let report = state.report(for: recording), !report.participants.isEmpty || report.me != nil {
                peopleRow(report)
            }

            actionBar
        }
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            if summarizer.isAvailable, recording.hasTranscript, recording.hasSummary {
                action(
                    "Refresh summary",
                    icon: "sparkles",
                    tint: .purple,
                    busy: state.summarizing.contains(recording.id)
                ) { state.generateSummary(recording, language: summaryLanguage.wrappedValue) }
                SummaryLanguagePicker(selection: summaryLanguage, spoken: recording.transcriptLanguage, compact: true)
                    .disabled(state.summarizing.contains(recording.id))
            }

            if recording.hasSummary {
                action(copied == .notes ? "Copied" : "Copy notes",
                       icon: copied == .notes ? "checkmark" : "text.badge.checkmark") {
                    state.copySummaryAsMessage(recording)
                    flash(.notes)
                }
            }

            if recording.hasTranscript {
                action(copied == .all ? "Copied" : "Copy all",
                       icon: copied == .all ? "checkmark" : "doc.on.doc") {
                    copyTranscript()
                    flash(.all)
                }
            }

            if state.videoInsightsEnabled, state.report(for: recording) == nil,
               recording.hasLocalVideo || recording.isInCloud, recording.meta.status == .done {
                action("Read video", icon: "eye", busy: state.analyzing.contains(recording.id)) {
                    state.analyzeVideo(recording)
                }
                .help("Find out who spoke and what was on screen")
            }
            if recording.meta.cloud?.folderID != nil {
                action("Open in Drive", icon: "arrow.up.forward.square") { drive.openInDrive(recording) }
            }
            action("Show in Finder", icon: "folder") { state.openFolder(recording) }
            Spacer(minLength: 0)
        }
    }

    /// The picker's value: the user's pick, else the language the recording would use anyway.
    private var summaryLanguage: Binding<TranscriptLanguage> {
        Binding(
            get: { pickedLanguage ?? state.summaryLanguage(for: recording) },
            set: { pickedLanguage = $0 }
        )
    }

    /// Who was on the call, as the video tiles named them.
    private func peopleRow(_ report: VisualAnalyzer.Report) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.2.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(report.participants.prefix(8), id: \.self) { name in
                personChip(name)
            }
            if let me = report.me {
                personChip(me, isMe: true)
            }
        }
    }

    private func personChip(_ name: String, isMe: Bool = false) -> some View {
        HStack(spacing: 5) {
            Text(initials(name))
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(SpeakerPalette.color(for: name).gradient, in: Circle())
            Text(isMe ? "\(name) · you" : name)
                .font(.caption)
                .foregroundStyle(isMe ? .secondary : .primary)
        }
        .padding(.leading, 3)
        .padding(.trailing, 9)
        .padding(.vertical, 3)
        .glassEffect(.regular, in: .capsule)
    }

    private func initials(_ name: String) -> String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    /// Where the video is: uploading, in Drive, failed, or only on this Mac.
    @ViewBuilder
    private var cloudChip: some View {
        if let fraction = state.analysisProgress[recording.id] {
            chip(icon: "eye", text: "Reading video \(Int(fraction * 100))%", tint: .teal)
                .contentTransition(.numericText())
                .help("Finding who spoke and what was on screen")
        }
        if let fraction = drive.progress[recording.id] {
            chip(icon: "icloud.and.arrow.up", text: "Uploading \(Int(fraction * 100))%", tint: .blue)
                .contentTransition(.numericText())
        } else if drive.downloading.contains(recording.id) {
            chip(icon: "icloud.and.arrow.down", text: "Fetching video…", tint: .blue)
        } else if let failure = drive.failures[recording.id] {
            Button { drive.retry(recording.id) } label: {
                chip(icon: "exclamationmark.icloud", text: "Upload failed · Retry", tint: .orange)
            }
            .buttonStyle(.plain)
            .help(failure)
        } else if recording.isInCloud {
            Button { drive.openInDrive(recording) } label: {
                chip(icon: "checkmark.icloud", text: recording.hasLocalVideo ? "In Drive" : "Video in Drive", tint: .blue)
            }
            .buttonStyle(.plain)
            .help("Open in Google Drive")
        } else if drive.isConnected, recording.hasLocalVideo, recording.meta.status == .done {
            Button { drive.enqueue(recording.id) } label: {
                chip(icon: "icloud.and.arrow.up", text: "Move to Drive")
            }
            .buttonStyle(.plain)
            .help("Upload the video to Google Drive and free the space on this Mac")
        }
    }

    private func flash(_ which: Copied) {
        withAnimation(.spring(duration: 0.25)) { copied = which }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 0.3)) { copied = nil }
        }
    }

    // MARK: - Summary

    private var thinkingCard: some View {
        card(title: "Summary", icon: "sparkles", tint: .purple) {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text("Claude is reading the transcript…")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    /// Shown when a transcript exists but no summary does — the action is worth inviting
    /// rather than leaving it to be discovered in the row of buttons above.
    private var summaryInvite: some View {
        HStack(spacing: 10) {
            Button {
                state.generateSummary(recording, language: summaryLanguage.wrappedValue)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Summarize this call").font(.callout.weight(.medium))
                        Text("Topics, decisions and action items via Claude, in \(summaryLanguage.wrappedValue.title).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .contentTransition(.interpolate)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            SummaryLanguagePicker(selection: summaryLanguage, spoken: recording.transcriptLanguage)

            Button {
                state.generateSummary(recording, language: summaryLanguage.wrappedValue)
            } label: {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.purple)
            }
            .buttonStyle(.plain)
            .help("Summarize")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.purple.opacity(0.12)), in: .rect(cornerRadius: 16))
    }

    private func summaryCard(_ summary: String) -> some View {
        card(title: "Summary", icon: "sparkles", tint: .purple) {
            SummaryBody(text: summary)
                .opacity(state.summarizing.contains(recording.id) ? 0.45 : 1)
            if summarizer.isAvailable {
                summaryEditor
            }
        }
    }

    /// A free-form prompt to Claude for reshaping the summary: "shorter", "add the
    /// budget numbers", "translate to English", whatever the user needs.
    private var summaryEditor: some View {
        let busy = state.summarizing.contains(recording.id)
        let canSend = !busy && !editRequest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    busy ? "Claude is working on the summary…" : "Ask Claude to change the summary…",
                    text: $editRequest,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($editFocused)
                .disabled(busy)
                .onSubmit(sendEdit)

                if busy {
                    ProgressView().controlSize(.small)
                        .frame(width: 22, height: 22)
                } else {
                    Button(action: sendEdit) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                            .foregroundStyle(canSend ? AnyShapeStyle(.purple) : AnyShapeStyle(.tertiary))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Send to Claude (Return)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

            if state.summaryBeforeEdit[recording.id] != nil, !busy {
                Button {
                    state.undoSummaryEdit(recording)
                } label: {
                    Label("Undo last edit", systemImage: "arrow.uturn.backward")
                        .font(.caption)
                }
                .buttonStyle(.link)
            }
        }
        .padding(.top, 6)
    }

    private func sendEdit() {
        let request = editRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, !state.summarizing.contains(recording.id) else { return }
        state.reviseSummary(recording, request: request)
        editRequest = ""
    }

    // MARK: - Transcript

    private var transcriptCard: some View {
        card(title: "Transcript", icon: "text.alignleft", tint: nil) {
            if recording.hasTranscript, recording.meta.status != .transcribing {
                TranscribeInLanguageMenu(recording: recording, title: "Wrong language? Transcribe again…")
                    .menuStyle(.button)
                    .buttonStyle(.link)
                    .menuIndicator(.hidden)
                    .font(.caption)
                    .fixedSize()
                TranscriptBody(text: state.transcriptText(for: recording))
                    .equatable()
            } else if recording.hasTranscript {
                transcriptPlaceholder
            } else {
                transcriptPlaceholder
            }
        }
    }

    @ViewBuilder
    private var transcriptPlaceholder: some View {
        switch recording.meta.status {
        case .transcribing:
            VStack(alignment: .leading, spacing: 10) {
                if let progress = state.transcriptionProgress[recording.id] {
                    ProgressView(value: progress.overall).progressViewStyle(.linear)
                    HStack(spacing: 8) {
                        Text("\(Int(progress.overall * 100))%")
                            .font(.callout.monospacedDigit().weight(.medium))
                        if progress.trackCount > 1 {
                            Text("track \(min(progress.trackIndex + 1, progress.trackCount)) of \(progress.trackCount)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restart") { state.retryTranscription(recording) }.buttonStyle(.link)
                        Button("Stop") { state.cancelTranscription(recording) }.buttonStyle(.link)
                    }
                    .font(.caption)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(drive.downloading.contains(recording.id)
                             ? "Fetching the video from Google Drive…"
                             : "Starting transcription…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .failed:
            VStack(alignment: .leading, spacing: 8) {
                Label(recording.meta.errorMessage ?? "Transcription failed",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { state.retryTranscription(recording) }
                    .buttonStyle(.link)
            }
        default:
            HStack(spacing: 10) {
                Text("No transcript yet.").foregroundStyle(.secondary)
                Button("Transcribe") { state.retryTranscription(recording) }
                    .buttonStyle(.link)
            }
        }
    }

    // MARK: - Building blocks

    private func card<Content: View>(
        title: String, icon: String, tint: Color?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(tint ?? .primary)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A flat fill, not glass: Liquid Glass re-samples the backdrop under the whole
        // card every frame, and a long transcript card made scrolling stutter.
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shape.fill(tint.map { $0.opacity(0.07) } ?? Color.primary.opacity(0.035))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }

    private func chip(icon: String, text: String, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption)
        }
        .foregroundStyle(tint ?? .secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
    }

    private func action(
        _ title: String, icon: String, tint: Color? = nil, busy: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: icon).font(.caption)
                }
                Text(title).font(.callout)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(tint == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .glassEffect(
            tint.map { Glass.regular.tint($0).interactive() } ?? .regular.interactive(),
            in: .capsule
        )
    }

    // MARK: - Helpers

    private func copyTranscript() {
        var text = state.transcriptText(for: recording)
        if let summary = state.summaryText(for: recording) {
            text = summary + "\n\n---\n\n" + text
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func durationString(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return minutes >= 60
            ? String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}

// MARK: - Summary rendering

/// Inline-only markdown keeps line breaks but renders "## Topics" literally, so headings
/// and bullets are laid out here while inline styling is still parsed.
private struct SummaryBody: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(text.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty {
                    Spacer().frame(height: 3)
                } else if line.hasPrefix("#") {
                    Text(inlineMarkdown(line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 5)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                    bullet(String(line.dropFirst(2)))
                } else if let match = line.range(of: #"^\d+\.\s"#, options: .regularExpression) {
                    bullet(String(line[match.upperBound...]))
                } else if line.allSatisfy({ $0 == "-" }) && line.count >= 3 {
                    Divider().padding(.vertical, 2)
                } else {
                    Text(inlineMarkdown(line))
                }
            }
        }
        .font(.callout)
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bullet(_ content: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(.tertiary)
                .frame(width: 4, height: 4)
                .offset(y: -3)
            Text(inlineMarkdown(content))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 3)
    }
}

// MARK: - Transcript rendering

/// A transcript is `[mm:ss] Speaker: line`. Rendering it as one blob wastes the structure
/// that the two-track pipeline worked to produce.
private struct TranscriptBody: View, Equatable {
    let text: String
    /// Parsed once per transcript, not on every redraw of the window.
    private let lines: [Line]

    init(text: String) {
        self.text = text
        self.lines = Self.parse(text)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text }

    private struct Line: Identifiable {
        let id: Int
        let time: String
        let speaker: String?
        let body: String
    }

    private static func parse(_ text: String) -> [Line] {
        return text.components(separatedBy: .newlines)
            .enumerated()
            .compactMap { index, raw -> Line? in
                let raw = raw.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty else { return nil }

                guard raw.hasPrefix("["), let close = raw.firstIndex(of: "]") else {
                    return Line(id: index, time: "", speaker: nil, body: raw)
                }
                let time = String(raw[raw.index(after: raw.startIndex)..<close])
                let rest = raw[raw.index(after: close)...].trimmingCharacters(in: .whitespaces)

                guard let colon = rest.firstIndex(of: ":"),
                      rest.distance(from: rest.startIndex, to: colon) <= 40 else {
                    return Line(id: index, time: time, speaker: nil, body: rest)
                }
                let speaker = String(rest[..<colon])
                let body = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return Line(id: index, time: time, speaker: speaker, body: body)
            }
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 9) {
            ForEach(lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(line.time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: 42, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 1) {
                        if let speaker = line.speaker {
                            Text(speaker)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(SpeakerPalette.color(for: speaker))
                        }
                        Text(line.body)
                            .font(.callout)
                            .lineSpacing(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }
}

/// Parses **bold** and `code` while leaving block syntax alone.
private func inlineMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(
        markdown: text,
        options: AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
    )) ?? AttributedString(text)
}

// MARK: - Speakers and screens

/// A steady colour per speaker: the same name is the same colour in the transcript and in
/// the people row, on every launch. "Me"-style labels are always green.
enum SpeakerPalette {
    private static let colors: [Color] = [.purple, .orange, .blue, .pink, .teal, .indigo, .brown, .mint]
    private static let selfLabels: Set<String> = Set(TranscriptLanguage.allCases.map(\.speakerLabels.me))

    static func color(for speaker: String) -> Color {
        if selfLabels.contains(speaker) { return .green }
        // A stable hash — String.hashValue changes between launches.
        let hash = speaker.unicodeScalars.reduce(UInt32(5381)) { ($0 << 5) &+ $0 &+ $1.value }
        return colors[Int(hash % UInt32(colors.count))]
    }
}

/// Frames where the picture settled on something new: slides, a shared screen, a document.
/// Click one to open it full size.
private struct ScreensCard: View {
    let recording: Recording
    let keyframes: [VisualAnalyzer.Keyframe]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("On screen", systemImage: "rectangle.on.rectangle")
                    .font(.headline)
                    .foregroundStyle(.teal)
                Spacer()
                Text("\(keyframes.count) \(keyframes.count == 1 ? "frame" : "frames")")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(keyframes) { keyframe in
                        Thumbnail(url: recording.folder
                            .appendingPathComponent(VisualAnalyzer.framesFolder)
                            .appendingPathComponent(keyframe.image),
                                  time: keyframe.time)
                    }
                }
                .padding(.bottom, 4)
            }
            .scrollIndicators(.hidden)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shape.fill(Color.teal.opacity(0.07))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }

    private struct Thumbnail: View {
        let url: URL
        let time: Double
        @State private var image: NSImage?
        @State private var hovering = false

        var body: some View {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                ZStack(alignment: .bottomLeading) {
                    Group {
                        if let image {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Color.primary.opacity(0.06)
                        }
                    }
                    .frame(width: 176, height: 110)
                    .clipped()

                    Text(clock)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.35 : 0.1), lineWidth: hovering ? 1.5 : 0.5))
                .scaleEffect(hovering ? 1.03 : 1)
                .animation(.spring(duration: 0.25), value: hovering)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Open full size")
            .task(id: url) { image = await Self.load(url) }
        }

        private var clock: String {
            let s = Int(time)
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        }

        /// Downsampled off the main thread, so a long strip scrolls smoothly.
        private static func load(_ url: URL) async -> NSImage? {
            await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 400,
                      ] as CFDictionary) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
        }
    }
}
