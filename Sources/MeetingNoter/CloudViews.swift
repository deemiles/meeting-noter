import SwiftUI

/// A recording's place in Google Drive at a glance: uploading, failed, or safely there.
/// Draws nothing for a recording Drive has never seen.
struct CloudBadge: View {
    @EnvironmentObject var drive: DriveSync
    let recording: Recording

    var body: some View {
        Group {
            if let fraction = drive.progress[recording.id] {
                ZStack {
                    Circle().stroke(.blue.opacity(0.2), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.04, fraction))
                        .stroke(.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.4), value: fraction)
                }
                .frame(width: 12, height: 12)
                .help("Uploading to Google Drive — \(Int(fraction * 100))%")
            } else if drive.downloading.contains(recording.id) {
                Image(systemName: "icloud.and.arrow.down")
                    .foregroundStyle(.blue)
                    .symbolEffect(.pulse)
                    .help("Fetching the video from Google Drive")
            } else if let failure = drive.failures[recording.id] {
                Image(systemName: "exclamationmark.icloud")
                    .foregroundStyle(.orange)
                    .help(failure)
            } else if recording.isInCloud {
                Image(systemName: recording.hasLocalVideo ? "icloud" : "checkmark.icloud")
                    .foregroundStyle(.tertiary)
                    .help("The video is in Google Drive")
            }
        }
        .font(.caption)
    }
}

/// "Transcribe again in…": detection usually gets the language right, but a short or
/// mixed-language call can fool it.
struct TranscribeInLanguageMenu: View {
    @EnvironmentObject var state: AppState
    let recording: Recording
    var title = "Transcribe again in"

    var body: some View {
        Menu(title) {
            Button("Detect automatically") { state.retryTranscription(recording) }
            Divider()
            ForEach(TranscriptLanguage.allCases) { language in
                Button {
                    state.retryTranscription(recording, language: language)
                } label: {
                    if recording.meta.language == language.rawValue {
                        Label(language.title, systemImage: "checkmark")
                    } else {
                        Text(language.title)
                    }
                }
            }
        }
    }
}

/// The summary's language, chosen after the call. A glass capsule that sits next to the
/// Summarize button and only changes what the next summary will be written in.
struct SummaryLanguagePicker: View {
    @Binding var selection: TranscriptLanguage
    /// What whisper heard, marked in the list so the choice is informed.
    let spoken: TranscriptLanguage?
    var compact = false

    var body: some View {
        Menu {
            ForEach(TranscriptLanguage.allCases) { language in
                Button {
                    withAnimation(.spring(duration: 0.25)) { selection = language }
                } label: {
                    let title = language == spoken ? "\(language.title) — spoken on the call" : language.title
                    if selection == language {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "globe").font(.caption)
                Text(compact ? selection.rawValue.uppercased() : selection.title)
                    .font(.callout)
                    .contentTransition(.numericText())
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .glassEffect(.regular.interactive(), in: .capsule)
        .help("Language of the summary")
    }
}
