import SwiftUI
import AppKit

/// The full menu-bar panel UI for the recorder.
///
/// Layout (top -> bottom):
///   1. Header — state badge + elapsed (mm:ss) + status line
///   2. Primary controls — Record (idle) OR Pause/Resume + Save + Trash (recording/paused)
///   3. Microphone row — "Microphone" + a menu of input devices (model.micDevice)
///   4. Level meters in one row — desktop (L) and mic (R) side by side
///   5. Recent recordings — the last few folders with length + size on disk, draggable,
///      with a ⋯ actions menu (copy, reveal, delete after a confirmation dialog)
///   6. Footer — Recordings folder + Settings… + Quit
///
/// Preferences (silence auto-stop) live in a dedicated Preferences window — see
/// `PreferencesView` / `PreferencesWindowController` — opened from the footer's
/// "Settings…" button or ⌘,.
///
/// Pure SwiftUI, compiles under Swift 5 language mode. Reads the shared @Observable model
/// from the environment and never mutates audio objects directly — it only calls the
/// model's intent methods (startRecording / togglePause / saveAndStop / trashAndStop / quit).
struct RecorderPanel: View {
    @Environment(RecorderModel.self) private var model

    private let panelWidth: CGFloat = 340

    /// The recording the delete confirmation dialog is asking about.
    @State private var pendingDeletion: RecordingEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            controls

            Divider()

            micRow

            Divider()

            meters

            if !model.recentRecordings.isEmpty {
                Divider()
                recentSection
            }

            Divider()

            footer
        }
        .padding(12)
        .frame(width: panelWidth)
        // Suppress the auto-drawn focus ring on the first control when the
        // menu-bar window opens.
        .focusEffectDisabled()
    }

    // MARK: - 1. Header

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            // State indicator dot + label.
            Image(systemName: stateSymbolName)
                .foregroundStyle(stateColor)
                .font(.system(size: 14, weight: .semibold))
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 2) {
                Text(stateLabel)
                    .font(.headline)

                if let status = model.statusMessage, !status.isEmpty {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            // Elapsed time, only meaningful while recording / paused.
            if model.state == .recording || model.state == .paused {
                Text(formattedElapsed(model.elapsed))
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(model.state == .paused ? .secondary : .primary)
                    .monospacedDigit()
            }
        }
    }

    private var stateLabel: String {
        switch model.state {
        case .idle:      return "Ready"
        case .starting:  return "Starting…"
        case .recording: return "Recording"
        case .paused:    return "Paused"
        }
    }

    private var stateSymbolName: String {
        switch model.state {
        case .idle:      return "circle"
        case .starting:  return "hourglass"
        case .recording: return "record.circle.fill"
        case .paused:    return "pause.circle.fill"
        }
    }

    private var stateColor: Color {
        switch model.state {
        case .idle:      return .secondary
        case .starting:  return .secondary
        case .recording: return .red
        case .paused:    return .orange
        }
    }

    // MARK: - 2. Primary controls

    @ViewBuilder
    private var controls: some View {
        switch model.state {
        case .idle:
            Button {
                model.startRecording()
            } label: {
                Label("Record", systemImage: "record.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .keyboardShortcut("r", modifiers: [.command])

        case .starting:
            // No controls while the captures come up; Save / Discard appear once recording.
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Opening audio devices…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 28)

        case .recording, .paused:
            HStack(spacing: 8) {
                // Pause / Resume toggles between the two recording states.
                Button {
                    model.togglePause()
                } label: {
                    Label(
                        model.state == .paused ? "Resume" : "Pause",
                        systemImage: model.state == .paused ? "play.fill" : "pause.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.bordered)
                .tint(.orange)

                // Save + mix.
                Button {
                    model.saveAndStop()
                } label: {
                    Label("Save", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.blue)

                // Discard everything.
                Button(role: .destructive) {
                    model.trashAndStop()
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.large)
                .buttonStyle(.bordered)
                .tint(.red)
                .help("Discard this recording")
            }
        }
    }

    // MARK: - 3. Level meters

    /// Both channels in one row, each half the width: a speaker icon + the desktop meter,
    /// a mic icon + the mic meter.
    private var meters: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Desktop audio (left channel)")
                LevelMeter(level: model.desktopLevel, tint: .green)
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 6) {
                Image(systemName: "mic.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Microphone (right channel)")
                LevelMeter(level: model.micLevel, tint: .blue)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Microphone

    /// "Microphone" on the left, the chosen input as a menu on the right — a settings row,
    /// set in the same small type as the rest of the panel's secondary text.
    private var micRow: some View {
        HStack {
            Text("Microphone")
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            micMenu
        }
        .font(.callout)
    }

    /// The microphone to record from: "System default" or a connected input. Changing it
    /// mid-recording switches the mic within a moment.
    private var micMenu: some View {
        @Bindable var model = model
        return Menu {
            Picker("Microphone", selection: $model.micDevice) {
                Text("System default").tag(AudioInputDevice?.none)
                Divider()
                ForEach(micChoices) { device in
                    Text(micLabel(for: device)).tag(AudioInputDevice?.some(device))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(model.micDevice.map { micLabel(for: $0) } ?? "System default")
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(chosenMicMissing ? .secondary : .primary)
        .help(micHelp)
    }

    /// Connected inputs, plus the chosen device when it's disconnected so the menu still
    /// shows the selection.
    private var micChoices: [AudioInputDevice] {
        if let chosen = model.micDevice, chosenMicMissing {
            return model.inputDevices + [chosen]
        }
        return model.inputDevices
    }

    private var chosenMicMissing: Bool {
        model.micDevice.map { !model.inputDevices.contains($0) } ?? false
    }

    private func micLabel(for device: AudioInputDevice) -> String {
        model.inputDevices.contains(device) ? device.name : "\(device.name) (not connected)"
    }

    private var micHelp: String {
        guard let chosen = model.micDevice else { return "Microphone (right channel): system default input" }
        if chosenMicMissing {
            return "\(chosen.name) isn't connected; recording uses the system default input until it is"
        }
        return "Microphone (right channel): \(chosen.name)"
    }

    // MARK: - 4. Recent recordings

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent recordings")
                .font(.subheadline.weight(.semibold))

            VStack(spacing: 2) {
                ForEach(model.recentRecordings) { entry in
                    recentRow(entry)
                }
            }
        }
        .confirmationDialog(
            pendingDeletion.map { "Delete the recording from \(recentTitle($0))?" } ?? "",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { entry in
            Button("Delete", role: .destructive) {
                model.deleteRecording(entry)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("The folder and all its files (\(formattedSize(entry.sizeOnDisk))) are deleted permanently, not moved to the Trash.")
        }
    }

    @ViewBuilder
    private func recentRow(_ entry: RecordingEntry) -> some View {
        HStack(spacing: 8) {
            // Draggable region: icon + title/subtitle. Dragging it out provides audio.m4a.
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(entry.audioURL != nil ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(recentTitle(entry))
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(recentSubtitle(entry))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 4)

                if entry.audioURL != nil {
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.tertiary)
                        .font(.caption)
                }
            }
            .contentShape(Rectangle())
            .onDrag {
                entry.audioURL.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider()
            }
            .help(entry.audioURL != nil
                  ? "Drag the audio out, or use ⋯ for more"
                  : "Use ⋯ to open the folder with the raw files")

            // Actions menu.
            Menu {
                if let audio = entry.audioURL {
                    Button { model.copyFileToPasteboard(audio) } label: {
                        Label("Copy audio file", systemImage: "waveform")
                    }
                    Divider()
                }
                Button { model.reveal(entry.folderURL) } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                Divider()
                Button(role: .destructive) { pendingDeletion = entry } label: {
                    Label("Delete…", systemImage: "trash")
                }
                .disabled(!model.canDelete(entry))
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Actions")
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    /// "12:34 · 45.2 MB", or "~12:34 · 1.2 GB · raw files only" when the mix is missing.
    /// "~" marks a duration that is an estimate (see `RecordingsLibrary.duration(of:startedAt:)`).
    private func recentSubtitle(_ entry: RecordingEntry) -> String {
        var parts: [String] = []
        if let duration = entry.duration {
            parts.append((entry.durationIsApproximate ? "~" : "") + formattedElapsed(duration))
        } else {
            parts.append("length unknown")
        }
        parts.append(formattedSize(entry.sizeOnDisk))
        if entry.audioURL == nil {
            parts.append("raw files only")
        }
        return parts.joined(separator: " · ")
    }

    private func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "Dec 1, 2026 at 10:15 AM" — when the recording was started.
    private func recentTitle(_ entry: RecordingEntry) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: entry.date)
    }

    // MARK: - 5. Footer

    private var footer: some View {
        HStack(spacing: 14) {
            Button {
                model.openRecordingsFolder()
            } label: {
                Label("Recordings", systemImage: "folder")
            }
            .buttonStyle(.borderless)
            .help("Open ~/Documents/Recordings in Finder")

            Spacer()

            Button {
                openPreferences()
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: [.command])
            .help("Open Preferences")

            Button {
                model.quit()
            } label: {
                Label("Quit", systemImage: "power")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("q", modifiers: [.command])
        }
    }

    /// Open the dedicated Preferences window. The controller handles activating
    /// the app and bringing the window front — necessary for a menu-bar–only
    /// (`.accessory`) app, where windows otherwise open behind other apps.
    private func openPreferences() {
        PreferencesWindowController.shared.show(model: model)
    }

    // MARK: - Formatting helpers

    /// mm:ss (or h:mm:ss past an hour) for the elapsed timer and recording lengths.
    private func formattedElapsed(_ interval: TimeInterval) -> String {
        let total = Int(interval.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - LevelMeter

/// A simple horizontal level meter: a track and a tinted fill that grows with `level`
/// (0...1). Uses GeometryReader + Capsule so it animates smoothly.
private struct LevelMeter: View {
    let level: Float
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let clamped = CGFloat(max(0, min(1, level)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(tint.gradient)
                    .frame(width: max(2, geo.size.width * clamped))
                    .animation(.linear(duration: 0.08), value: clamped)
            }
        }
        .frame(height: 8)
    }
}
