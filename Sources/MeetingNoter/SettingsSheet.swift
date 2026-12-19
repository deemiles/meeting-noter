import SwiftUI
import Carbon.HIToolbox

/// Settings as a sheet on the main window. The menu bar keeps its own compact copy;
/// this one has room to explain itself.
struct SettingsSheet: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var updater: UpdaterViewModel
    @EnvironmentObject var summarizer: SummarizerAvailability
    @EnvironmentObject var permissions: PermissionsModel

    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section("Recording") {
                        toggle("Play a sound when recording starts and stops",
                               isOn: Binding(get: { state.soundsEnabled },
                                             set: { state.soundsEnabled = $0 }))
                        toggle("Launch Meeting Noter at login",
                               isOn: Binding(get: { state.launchAtLogin },
                                             set: { state.setLaunchAtLogin($0) }))
                        row(label: "Start/stop shortcut") {
                            ShortcutRecorder()
                        }
                    }

                    section("Video") {
                        VStack(alignment: .leading, spacing: 3) {
                            toggle("Recognize speakers and what was on screen",
                                   isOn: Binding(get: { state.videoInsightsEnabled },
                                                 set: { state.videoInsightsEnabled = $0 }))
                            caption("Reads names from the video tiles and keeps frames of slides and shared screens. Runs on this Mac.")
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            toggle("Let Claude look at the screenshots",
                                   isOn: Binding(get: { state.claudeSeesScreens },
                                                 set: { state.claudeSeesScreens = $0 }))
                            caption("Better summaries of charts and designs; slower, and uses more tokens. Without it Claude gets only the text read from the screen.")
                        }
                        .disabled(!state.videoInsightsEnabled)
                    }

                    // Hidden in builds without a Google OAuth client: there is nothing to set up.
                    if state.drive.isConfigured {
                        section("Google Drive") {
                            DriveSettings()
                        }
                    }

                    section("Permissions") {
                        ForEach(Permission.allCases) { permission in
                            row(label: permission.title) {
                                switch permissions.state(of: permission) {
                                case .granted, .needsRestart:
                                    Label("Granted", systemImage: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                case .notDetermined:
                                    Button("Allow") { permissions.request(permission) }
                                case .denied:
                                    Button("Open Settings") { permissions.openSettings(for: permission) }
                                }
                            }
                        }
                    }

                    section("Summaries") {
                        row(label: "Claude Code CLI") {
                            if summarizer.isDetecting {
                                ProgressView().controlSize(.small)
                            } else if summarizer.isAvailable {
                                Label("Found", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                HStack(spacing: 8) {
                                    Button("Locate…") { Task { await summarizer.chooseManually() } }
                                    Button("Look again") { Task { await summarizer.detect() } }
                                }
                            }
                        }
                        if let path = summarizer.claudePath {
                            Text(path)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .textSelection(.enabled)
                        } else {
                            Text("Summaries are optional — recording, transcription and search all work without Claude Code.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let error = summarizer.error {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }

                    section("Updates") {
                        toggle("Check for updates automatically",
                               isOn: $updater.automaticallyChecksForUpdates)
                        row(label: "Version \(updater.versionText)") {
                            Button("Check Now") { updater.checkForUpdates() }
                                .disabled(!updater.canCheckForUpdates)
                        }
                    }
                }
                .padding(24)
            }
        }
        .frame(width: 520, height: 640)
    }

    private var header: some View {
        HStack {
            Text("Settings").font(.headline)
            Spacer()
            Button("Done") { isPresented = false }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func section<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(.callout)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func row<Trailing: View>(
        label: String, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack {
            Text(label).font(.callout)
            Spacer(minLength: 12)
            trailing()
        }
        .controlSize(.small)
    }
}

/// Click, then press the combination. Esc cancels, Delete clears. The shortcut works
/// from any app, so a bare letter is refused — it would fire on every keystroke.
private struct ShortcutRecorder: View {
    @EnvironmentObject var state: AppState
    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: toggle) {
                    Text(label)
                        .font(.callout.monospaced())
                        .frame(minWidth: 110)
                        .foregroundStyle(isRecording || state.recordHotKey == nil
                                         ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
                .help(isRecording ? "Press the new shortcut. Esc cancels, Delete clears."
                                  : "Click to record a shortcut")

                if state.recordHotKey != nil, !isRecording {
                    Button {
                        state.setRecordHotKey(nil)
                        message = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove the shortcut")
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
        .onDisappear(perform: stop)
    }

    private var label: String {
        if isRecording { return "Type shortcut…" }
        return state.recordHotKey?.display ?? "None"
    }

    private func toggle() {
        isRecording ? stop() : start()
    }

    private func start() {
        message = nil
        isRecording = true
        state.suspendRecordHotKey()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event)
            return nil // swallowed, so Return and Esc do not also close the sheet
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard isRecording else { return }
        isRecording = false
        state.resumeRecordHotKey()
    }

    private func handle(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let bare = flags.intersection([.command, .control, .option, .shift]).isEmpty
        switch Int(event.keyCode) {
        case kVK_Escape where bare:
            stop()
            return
        case kVK_Delete where bare:
            stop()
            state.setRecordHotKey(nil)
            return
        default:
            break
        }

        guard let hotKey = HotKey(event: event) else {
            message = "Use ⌘, ⌃ or ⌥ together with a key."
            return
        }
        stop()
        if !state.setRecordHotKey(hotKey) {
            message = "\(hotKey.display) is taken by another app."
        }
    }
}

/// Connect, pick the folder, and see what is still only on this Mac.
private struct DriveSettings: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var drive: DriveSync

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !drive.isConfigured {
                Text("This build has no Google sign-in configured. Add a Google OAuth client to google-oauth.env and rebuild — see the README.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if drive.isConnected {
                connected
            } else {
                disconnected
            }
            if let error = drive.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.small)
    }

    private var disconnected: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "icloud.and.arrow.up")
                .font(.title2)
                .foregroundStyle(.blue)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 8) {
                Text("Keep videos in Google Drive, not on this Mac")
                    .font(.callout.weight(.medium))
                Text("Once a call is transcribed, its video goes to a Drive folder you pick and is deleted here. Transcripts and summaries stay on this Mac and are copied to Drive as well.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    drive.connect()
                } label: {
                    HStack(spacing: 6) {
                        if drive.isConnecting { ProgressView().controlSize(.mini) }
                        Text(drive.isConnecting ? "Waiting for the browser…" : "Connect Google Drive…")
                    }
                }
                .disabled(drive.isConnecting)
            }
        }
    }

    @ViewBuilder
    private var connected: some View {
        row("Account") {
            Text(drive.account ?? "").font(.callout).foregroundStyle(.secondary)
        }
        row("Folder") {
            HStack(spacing: 8) {
                Button {
                    drive.openFolderInDrive()
                } label: {
                    Label(drive.folderName ?? "Meeting Noter", systemImage: "folder.fill")
                        .lineLimit(1)
                }
                .buttonStyle(.link)
                .help("Open in Google Drive")
                Button(drive.isConnecting ? "Waiting…" : "Change…") { drive.connect() }
                    .disabled(drive.isConnecting)
            }
        }
        Toggle(isOn: $drive.autoUploadNew) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Move new recordings to Drive").font(.callout)
                Text("Uploads the video once the transcript is ready, then frees the space here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)

        let uploading = drive.progress.count
        if uploading > 0 {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(uploading == 1 ? "Uploading a recording…" : "Uploading \(uploading) recordings…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        let localOnly = drive.localOnly
        if !localOnly.isEmpty {
            row("\(localOnly.count) older \(localOnly.count == 1 ? "recording" : "recordings") on this Mac · \(size(localOnly))") {
                Button("Move to Drive") { drive.uploadLocalOnly() }
            }
        }

        Button("Disconnect", role: .destructive) { drive.disconnect() }
            .buttonStyle(.link)
            .font(.caption)
    }

    private func row<Trailing: View>(_ label: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(label).font(.callout)
            Spacer(minLength: 12)
            trailing()
        }
    }

    private func size(_ recordings: [Recording]) -> String {
        ByteCountFormatter.string(fromByteCount: recordings.reduce(0) { $0 + $1.localVideoSize }, countStyle: .file)
    }
}
