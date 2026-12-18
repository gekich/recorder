import Foundation
import Observation
import AppKit

/// Owns every component and wires their callbacks. The model is @MainActor;
/// audio-thread callbacks hop to main via DispatchQueue.main.async before touching state.
@MainActor
@Observable
final class RecorderModel {

    // MARK: - Observable UI state

    var state: RecorderState = .idle
    var desktopLevel: Float = 0      // 0..1 meter (LEFT / desktop)
    var micLevel: Float = 0          // 0..1 meter (RIGHT / mic)
    var currentSession: RecordingSession? = nil
    var elapsed: TimeInterval = 0
    var statusMessage: String? = nil

    // MARK: - Persisted preferences (mirrored to UserDefaults via Preferences)

    /// Auto-stop after this many seconds of two-channel silence.
    var silenceTimeout: TimeInterval = 300 {
        didSet { Preferences.silenceTimeout = silenceTimeout }
    }
    /// dBFS below which a channel is considered silent.
    var silenceThresholdDB: Float = -50 {
        didSet { Preferences.silenceThresholdDB = silenceThresholdDB }
    }
    /// Whether silence auto-stop runs at all.
    var silenceAutoStopEnabled: Bool = true {
        didSet { Preferences.silenceAutoStop = silenceAutoStopEnabled }
    }

    /// The microphone to record from; nil = follow the system default input. Applied to the
    /// mic capture immediately, including mid-recording.
    var micDevice: AudioInputDevice? = nil {
        didSet {
            guard micDevice != oldValue else { return }
            Preferences.micDeviceUID = micDevice?.uid
            Preferences.micDeviceName = micDevice?.name
            mic.setPreferredInputUID(micDevice?.uid)
        }
    }

    /// Currently connected input devices, kept up to date as devices come and go.
    var inputDevices: [AudioInputDevice] = []

    /// The most recent recordings on disk (loaded at launch + after changes).
    var recentRecordings: [RecordingEntry] = []

    // MARK: - Heavy / audio objects (not observation-tracked)

    @ObservationIgnored private let tap = SystemAudioTap()
    @ObservationIgnored private let mic = MicCapture()
    /// Starting and stopping the captures can block for seconds — or, while a Bluetooth / USB
    /// device is connecting or disconnecting, much longer — inside Core Audio. Doing it on the
    /// main thread froze the whole app until it had to be force-quit. All capture start/stop
    /// work runs on this serial queue instead, which also keeps a quick Save -> Record in order.
    @ObservationIgnored private let captureQueue = DispatchQueue(label: "io.github.gekich.Recorder.capture", qos: .userInitiated)
    @ObservationIgnored private var silenceMonitor: SilenceMonitor?
    @ObservationIgnored private var deviceListObservation: AudioInputDevices.Observation?

    /// Folders of recordings that were stopped but are still being mixed into audio.m4a.
    /// They can't be deleted until the mix is done.
    private var foldersBeingSaved: Set<URL> = []

    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var recordingStartedAt: Date?

    // MARK: - Lifecycle

    func onAppear() {
        // Load persisted preferences first so the UI reflects them immediately.
        loadPreferences()

        // Load prior recordings from disk so they survive restarts.
        refreshRecordings()

        inputDevices = AudioInputDevices.all()
        deviceListObservation = AudioInputDevices.observe([.deviceList], on: .main) { [weak self] in
            MainActor.assumeIsolated { self?.inputDevices = AudioInputDevices.all() }
        }

        Task { @MainActor in
            _ = await MicCapture.requestAccess()
        }

        // Surface fatal capture errors to the UI.
        tap.onFatalError = { [weak self] error in
            DispatchQueue.main.async {
                self?.statusMessage = "Desktop audio error: \(error.localizedDescription)"
            }
        }
        mic.onFatalError = { [weak self] error in
            DispatchQueue.main.async {
                self?.statusMessage = "Mic error: \(error.localizedDescription)"
            }
        }
    }

    /// Pull persisted preferences into the observable properties. The `didSet`
    /// write-backs are idempotent (same value in → same value out).
    private func loadPreferences() {
        silenceTimeout = Preferences.silenceTimeout
        silenceThresholdDB = Preferences.silenceThresholdDB
        silenceAutoStopEnabled = Preferences.silenceAutoStop
        if let uid = Preferences.micDeviceUID {
            micDevice = AudioInputDevice(uid: uid, name: Preferences.micDeviceName ?? uid)
        }
    }

    // MARK: - Recording control

    func startRecording() {
        guard state == .idle else { return }

        let session: RecordingSession
        do {
            session = try RecordingSession.create(now: Date())
        } catch {
            statusMessage = "Could not create recording folder: \(error.localizedDescription)"
            return
        }
        currentSession = session

        // Silence monitor (auto-stop after prolonged silence on both channels).
        // Only armed when the user has auto-stop enabled.
        if silenceAutoStopEnabled {
            silenceMonitor = SilenceMonitor(
                thresholdDB: silenceThresholdDB,
                timeout: silenceTimeout,
                onTimeout: { [weak self] in
                    // onTimeout is invoked on MAIN per contract.
                    self?.saveAndStop()
                }
            )
        } else {
            silenceMonitor = nil
        }

        // Wire level callbacks (called on audio threads -> hop to main).
        tap.onLevelDB = { [weak self] db in
            DispatchQueue.main.async {
                guard let self else { return }
                self.desktopLevel = meterLevel(fromDB: db)
                self.silenceMonitor?.noteLevel(db)
            }
        }
        mic.onLevelDB = { [weak self] db in
            DispatchQueue.main.async {
                guard let self else { return }
                self.micLevel = meterLevel(fromDB: db)
                self.silenceMonitor?.noteLevel(db)
            }
        }

        state = .starting
        statusMessage = "Starting…"

        // Start both captures off the main thread. The mic goes first: opening a Bluetooth
        // headset's mic switches it to its headset profile, which replaces the system output
        // device. Building the desktop tap afterwards pins it to the device that will
        // actually stay, instead of one that disappears a moment later.
        let tap = self.tap
        let mic = self.mic
        captureQueue.async { [weak self] in
            var startError: Error?
            do {
                try mic.start(writingTo: session.micURL)
                try tap.start(writingTo: session.desktopURL)
            } catch {
                startError = error
                _ = tap.stop()
                _ = mic.stop()
            }
            DispatchQueue.main.async {
                self?.finishStarting(error: startError)
            }
        }

        // If Core Audio is still busy after a few seconds, say why the app is waiting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.state == .starting else { return }
            self.statusMessage = "Waiting for the audio device…"
        }
    }

    /// Main thread, once both captures have started (or one failed).
    private func finishStarting(error: Error?) {
        guard state == .starting else { return }
        if let error {
            statusMessage = "Could not start capture: \(error.localizedDescription)"
            if let session = currentSession {
                try? FileManager.default.removeItem(at: session.folderURL)
            }
            state = .idle
            currentSession = nil
            silenceMonitor = nil
            return
        }

        silenceMonitor?.start()

        state = .recording
        statusMessage = nil
        startElapsedTimer(from: Date())
    }

    func togglePause() {
        switch state {
        case .recording:
            tap.setPaused(true)
            mic.setPaused(true)
            silenceMonitor?.stop()
            state = .paused
        case .paused:
            tap.setPaused(false)
            mic.setPaused(false)
            silenceMonitor?.start()
            state = .recording
        case .idle, .starting:
            break
        }
    }

    func saveAndStop() {
        // A start still in progress finishes first; the controls aren't offered meanwhile.
        if state == .starting { return }
        guard state != .idle, let session = currentSession else {
            resetToIdle()
            return
        }

        cancelTimers()
        state = .idle
        statusMessage = "Saving…"

        // Stop off the main thread (Core Audio may block), then mix; keep raw CAFs regardless
        // of outcome.
        let tap = self.tap
        let mic = self.mic
        let outputURL = session.outputURL
        let desktopURL = session.desktopURL
        let micURL = session.micURL
        let folderURL = session.folderURL
        foldersBeingSaved.insert(folderURL)
        captureQueue.async { [weak self] in
            let desktopResult = tap.stop()
            let micResult = mic.stop()
            // Mix on a utility task so a long mix doesn't hold up the next recording's start.
            Task.detached(priority: .utility) { [weak self] in
                await MainActor.run { [weak self] in self?.statusMessage = "Mixing…" }
                do {
                    try StereoMixer.mix(
                        desktopURL: desktopURL,
                        micURL: micURL,
                        desktopResult: desktopResult,
                        micResult: micResult,
                        outputURL: outputURL
                    )
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.foldersBeingSaved.remove(folderURL)
                        self.statusMessage = "Saved \(outputURL.lastPathComponent)"
                        self.refreshRecordings()
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.foldersBeingSaved.remove(folderURL)
                        self.statusMessage = "Mix failed (raw files kept): \(error.localizedDescription)"
                        self.refreshRecordings()
                    }
                }
            }
        }

        currentSession = nil
        silenceMonitor = nil
    }

    func trashAndStop() {
        if state == .starting { return }
        guard state != .idle else {
            resetToIdle()
            return
        }

        cancelTimers()

        // Stop off the main thread (Core Audio may block); delete the files once they're closed.
        let tap = self.tap
        let mic = self.mic
        let folderURL = currentSession?.folderURL
        captureQueue.async { [weak self] in
            _ = tap.stop()
            _ = mic.stop()
            if let folderURL {
                try? FileManager.default.removeItem(at: folderURL)
            }
            DispatchQueue.main.async { self?.refreshRecordings() }
        }

        state = .idle
        currentSession = nil
        silenceMonitor = nil
        statusMessage = "Discarded"
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Helpers

    private func startElapsedTimer(from start: Date) {
        recordingStartedAt = start
        elapsed = 0
        elapsedTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let started = self.recordingStartedAt else { return }
                if self.state == .recording {
                    self.elapsed = Date().timeIntervalSince(started)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private func cancelTimers() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
        silenceMonitor?.stop()
    }

    private func resetToIdle() {
        cancelTimers()
        state = .idle
        currentSession = nil
        silenceMonitor = nil
        elapsed = 0
    }

    // MARK: - Recordings library

    /// Reload the recent-recordings list from disk. The folder of a recording in progress
    /// is left out: it isn't finished, and it must not be deleted from the list.
    func refreshRecordings() {
        recentRecordings = RecordingsLibrary.recent(limit: 4, excluding: currentSession?.folderURL)
    }

    /// Whether a recording's folder can be deleted now (it isn't being recorded or mixed).
    func canDelete(_ entry: RecordingEntry) -> Bool {
        let folder = entry.folderURL.standardizedFileURL
        if currentSession?.folderURL.standardizedFileURL == folder { return false }
        return !foldersBeingSaved.contains { $0.standardizedFileURL == folder }
    }

    /// Permanently delete a recording's folder (audio.m4a and the raw files). The panel
    /// asks for confirmation before calling this.
    func deleteRecording(_ entry: RecordingEntry) {
        guard canDelete(entry) else {
            statusMessage = "That recording is still being saved."
            return
        }
        do {
            try FileManager.default.removeItem(at: entry.folderURL)
            statusMessage = "Deleted \(entry.folderURL.lastPathComponent)"
        } catch {
            statusMessage = "Could not delete: \(error.localizedDescription)"
        }
        refreshRecordings()
    }

    /// Put a file on the clipboard (paste into Finder / Mail / …).
    func copyFileToPasteboard(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        statusMessage = "Copied \(url.lastPathComponent)"
    }

    /// Reveal an arbitrary file/folder in Finder.
    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Open ~/Documents/Recordings in Finder (creating it if needed).
    func openRecordingsFolder() {
        guard let root = RecordingsLibrary.recordingsRoot() else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }
}
