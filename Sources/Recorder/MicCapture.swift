import Foundation
import AVFoundation
import CoreAudio
import os

/// Microphone capture via `AVAudioEngine`'s input node, written MONO to `mic.caf`.
///
/// Design notes:
/// - We deliberately run this as an *independent* engine from the system-audio tap.
///   The model records both sources to separate CAFs and `StereoMixer` aligns them
///   afterward using each stream's first-sample host time (the "merge-on-stop"
///   fallback path). That is why `start()` records `firstHostTime` from the very
///   first delivered buffer's `AVAudioTime`.
/// - The input format is taken LIVE from the hardware (`inputFormat(forBus:)`) — we
///   never hardcode 44.1/48 kHz, or AVAudioEngine asserts on a sample-rate mismatch
///   (Bluetooth mics / AirPods commonly run 16 kHz mono input).
/// - The tap block fires on an audio thread. This class only *invokes* its
///   `onLevelDB` / `onFatalError` callbacks from that thread; the model is responsible
///   for hopping to main before touching UI/model state.
///
/// Which input device the engine runs on:
/// - The engine is ALWAYS bound explicitly to one device, through the input node's
///   `kAudioOutputUnitProperty_CurrentDevice` (AVAudioEngine has no API of its own for
///   picking an input on macOS). "System default" means binding to the device that is the
///   default input right now, not letting the engine follow the default on its own.
/// - The device it should be on is the one the user chose (`setPreferredInputUID`) while
///   that device is connected, otherwise the system default input.
/// - Every event that might change that — a device connecting or disconnecting, the default
///   input changing, the user choosing another device, the engine posting
///   `AVAudioEngineConfigurationChange` — only schedules `reconcile()`. It compares the
///   engine with the device it should be on and rebuilds only when the engine has stopped or
///   is on another device. Events are hints, never commands: an engine bound through
///   `kAudioOutputUnitProperty_CurrentDevice` posts a configuration change right after it
///   starts while it keeps running, and rebuilding on every such notification once made each
///   new engine trigger the next rebuild, so the mic recorded next to nothing.
/// - A fresh `AVAudioEngine` is built for every start and rebuild. An engine that lived
///   through a device change keeps a stale format and could block inside `start()`
///   indefinitely — the "app hangs when I press Record after plugging a device in" bug.
/// - A rebuild keeps appending to the SAME file. If the new device runs at another sample
///   rate, buffers are resampled to the file's rate, and the time the mic was offline is
///   filled with silence so the mic stays aligned with the desktop stream.
///
/// Concurrency: written for Swift 5 language mode. Engine lifecycle (`start`, `stop`,
/// `reconcile`) is serialized on `controlQueue`. State touched from
/// the audio thread is guarded by `lock` — hence `@unchecked Sendable`.
final class MicCapture: @unchecked Sendable {

    /// dBFS per buffer (computed via `RMSMeter`). Called on the audio thread.
    var onLevelDB: ((Float) -> Void)?
    /// Called on an arbitrary thread when the engine fails fatally.
    var onFatalError: ((Error) -> Void)?

    // MARK: - Errors

    enum MicError: LocalizedError {
        case couldNotCreateFile(URL, underlying: Error)
        case invalidInputFormat
        case noInputDevice
        case couldNotSelectDevice(OSStatus)

        var errorDescription: String? {
            switch self {
            case .couldNotCreateFile(let url, let underlying):
                return "Could not open mic file at \(url.lastPathComponent): \(underlying.localizedDescription)"
            case .invalidInputFormat:
                return "Microphone reported an unusable input format (0 channels or 0 Hz)."
            case .noInputDevice:
                return "No microphone is connected."
            case .couldNotSelectDevice(let status):
                return "Could not switch the microphone to the selected input device (OSStatus \(status))."
            }
        }
    }

    private static let log = Logger(subsystem: "io.github.gekich.Recorder", category: "MicCapture")

    // MARK: - Engine lifecycle (only touched on `controlQueue`)

    private let controlQueue = DispatchQueue(label: "io.github.gekich.Recorder.micControl")
    /// The engine for the current recording; nil when stopped.
    private var engine: AVAudioEngine?
    /// The device `engine` is bound to.
    private var engineDevice: AudioDeviceID?
    /// Observer for the current engine's `AVAudioEngineConfigurationChange`.
    private var configObserver: NSObjectProtocol?
    /// UID of the input device chosen by the user; nil = the system default input.
    private var preferredInputUID: String?
    /// Device-list and default-input listener, alive while recording.
    private var deviceObservation: AudioInputDevices.Observation?
    /// Pending debounced `reconcile()`. Device changes arrive in bursts (a Bluetooth device
    /// connecting fires several notifications and isn't usable on the first one), so events
    /// wait for things to settle.
    private var pendingReconcile: DispatchWorkItem?
    /// Queue the Core Audio listener is delivered on. It only forwards to `controlQueue`, so
    /// removing the listener from `controlQueue` never waits on a callback queued there.
    private let deviceListenerQueue = DispatchQueue(label: "io.github.gekich.Recorder.micDeviceListener")

    // MARK: - Shared, lock-protected state

    /// Guards everything below; locked briefly inside the tap block.
    private let lock = OSAllocatedUnfairLock()

    /// Destination file. Created on `start`, finalized (set nil) on `stop`.
    private var file: AVAudioFile?

    /// Format of `file`: mono Float32 at the sample rate of the device the recording
    /// started on. Buffers from a later device at another rate are resampled to it.
    private var fileFormat: AVAudioFormat?

    /// Resampler from the current device's mono format to `fileFormat`; nil while the
    /// current device runs at the file's rate.
    private var converter: AVAudioConverter?

    /// When true, the tap block computes meters but does NOT write to disk.
    private var paused = false

    /// Host time (mach_absolute_time domain) of the first buffer we wrote. `nil` until
    /// the first non-paused buffer arrives.
    private var firstHostTime: UInt64?

    /// Host time just past the last frame written; used to measure how long the mic was
    /// offline during an engine restart.
    private var lastWriteEndHostTime: UInt64?

    /// Set by an engine restart: the next written buffer is preceded by silence covering
    /// the time the mic was offline. Cleared by pausing (a pause is meant to cut audio
    /// out of both streams, so that gap must not be filled).
    private var fillGapBeforeNextWrite = false

    /// Total frames written to disk.
    private var frameCount: AVAudioFramePosition = 0

    /// Whether a recording is in progress (file open, writes allowed).
    private var running = false

    // MARK: - Authorization

    /// Checks / requests microphone (audio) capture permission.
    /// On macOS the capture-permission path is `AVCaptureDevice` (the
    /// `AVAudioSession.requestRecordPermission` API is iOS-only).
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Start

    /// Begin capturing the microphone, writing MONO Float32 to `url` (CAF).
    /// Blocks while Core Audio brings the device up — call it off the main thread.
    func start(writingTo url: URL) throws {
        try controlQueue.sync {
            guard let device = wantedInputDevice() else { throw MicError.noInputDevice }
            // The engine runs before the file exists; until `running` is set below, its
            // buffers only drive the meter. The file takes the device's LIVE sample rate —
            // never a hardcoded one.
            let deviceRate = try startEngine(on: device, fileRate: nil)
            guard let monoFormat = Self.monoFormat(sampleRate: deviceRate) else {
                tearDownEngine()
                throw MicError.invalidInputFormat
            }

            // Float32 mono PCM in a CAF container is cheap and append-friendly; the
            // file's processing format == monoFormat avoids implicit conversion on write.
            let outFile: AVAudioFile
            do {
                outFile = try AVAudioFile(
                    forWriting: url,
                    settings: monoFormat.settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
            } catch {
                tearDownEngine()
                throw MicError.couldNotCreateFile(url, underlying: error)
            }

            lock.withLock {
                self.file = outFile
                self.fileFormat = monoFormat
                self.paused = false
                self.firstHostTime = nil
                self.lastWriteEndHostTime = nil
                self.fillGapBeforeNextWrite = false
                self.frameCount = 0
                self.running = true
            }

            deviceObservation = AudioInputDevices.observe([.deviceList, .defaultInput], on: deviceListenerQueue) { [weak self] in
                self?.controlQueue.async { self?.scheduleReconcile() }
            }
        }
    }

    // MARK: - Input device selection

    /// Choose the input device by UID, or nil for the system default input. Takes effect on
    /// the next recording, or within a moment if one is running.
    func setPreferredInputUID(_ uid: String?) {
        controlQueue.async {
            Self.log.info("input device selected: \(uid ?? "system default", privacy: .public)")
            self.preferredInputUID = uid
            self.scheduleReconcile()
        }
    }

    /// The device the engine should be on: the chosen one while it's connected, otherwise
    /// the system default input; nil when there is no input device at all. Runs on
    /// `controlQueue`.
    private func wantedInputDevice() -> AudioDeviceID? {
        if let uid = preferredInputUID, let deviceID = AudioInputDevices.deviceID(forUID: uid) {
            return deviceID
        }
        return AudioInputDevices.defaultInputDeviceID()
    }

    /// Run `reconcile()` once events stop arriving for a moment. Runs on `controlQueue`.
    private func scheduleReconcile() {
        pendingReconcile?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        pendingReconcile = work
        controlQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Bring the engine onto the device it should be on, if it isn't running there already.
    /// The only place a running recording's engine is rebuilt. If the rebuild fails, the
    /// error is reported and the next device event tries again. Runs on `controlQueue`.
    private func reconcile() {
        guard lock.withLock({ self.running }),
              let fileRate = lock.withLock({ self.fileFormat?.sampleRate }) else { return }
        let wanted = wantedInputDevice()
        let engineRunning = engine?.isRunning ?? false
        if engineRunning, engineDevice == wanted { return }

        let reason = engineRunning
            ? "mic engine is on device \(engineDevice.map(String.init) ?? "none"), should be on \(wanted.map(String.init) ?? "none")"
            : "mic engine is not running (device \(engineDevice.map(String.init) ?? "none"), should be on \(wanted.map(String.init) ?? "none"))"
        Self.log.info("\(reason, privacy: .public); rebuilding it")
        tearDownEngine()
        guard let wanted else {
            Self.log.error("no input device; the mic is silent until one appears")
            return
        }
        lock.withLock { self.fillGapBeforeNextWrite = true }
        do {
            _ = try startEngine(on: wanted, fileRate: fileRate)
        } catch {
            Self.log.error("mic engine restart failed: \(error.localizedDescription, privacy: .public)")
            onFatalError?(error)
        }
    }

    // MARK: - Engine

    /// Build an engine bound to `device`, install the tap and start it, and make it the
    /// current engine. `fileRate` is the rate of the file being written (buffers are resampled
    /// to it), or nil to adopt the device's rate. Returns the device's input sample rate.
    /// Must run on `controlQueue`.
    private func startEngine(on device: AudioDeviceID, fileRate: Double?) throws -> Double {
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        guard let unit = inputNode.audioUnit else { throw MicError.couldNotSelectDevice(kAudio_ParamError) }
        var deviceID = device
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw MicError.couldNotSelectDevice(status) }

        let inputFormat = inputNode.inputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0,
              let deviceMono = Self.monoFormat(sampleRate: inputFormat.sampleRate),
              let fileFormat = Self.monoFormat(sampleRate: fileRate ?? inputFormat.sampleRate) else {
            throw MicError.invalidInputFormat
        }
        let newConverter: AVAudioConverter?
        if inputFormat.sampleRate == fileFormat.sampleRate {
            newConverter = nil
        } else {
            guard let c = AVAudioConverter(from: deviceMono, to: fileFormat) else {
                throw MicError.invalidInputFormat
            }
            newConverter = c
        }
        lock.withLock { self.converter = newConverter }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, when in
            self?.handleBuffer(buffer, when: when, deviceMono: deviceMono)
        }
        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw error
        }

        engine = newEngine
        engineDevice = device
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            // Posted on an internal AVFoundation thread.
            self?.controlQueue.async { self?.scheduleReconcile() }
        }
        Self.log.info("mic engine running on device \(device, privacy: .public): \(inputFormat.sampleRate, privacy: .public) Hz, \(inputFormat.channelCount, privacy: .public) ch")
        return inputFormat.sampleRate
    }

    /// Stop the current engine (if any) and release it. Must run on `controlQueue`.
    private func tearDownEngine() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        engineDevice = nil
    }

    // MARK: - Audio-thread tap block

    /// Called on an audio thread for every captured buffer. `deviceMono` is mono
    /// Float32 at the device's current rate.
    private func handleBuffer(_ buffer: AVAudioPCMBuffer, when: AVAudioTime, deviceMono: AVAudioFormat) {
        // Always compute a meter level, even while paused, so the UI keeps moving.
        let db = RMSMeter.dBFS(buffer)
        onLevelDB?(db)

        // Determine the host time of this buffer (mach_absolute_time domain).
        let hostTime = when.isHostTimeValid ? when.hostTime : mach_absolute_time()

        guard buffer.frameLength > 0 else { return }

        // Mono at the device rate: write the incoming buffer directly when it is already
        // mono Float32, otherwise downmix by averaging.
        let mono: AVAudioPCMBuffer
        if buffer.format.channelCount == 1 && buffer.format.commonFormat == .pcmFormatFloat32 {
            mono = buffer
        } else if let downmixed = MicCapture.downmixToMono(buffer, monoFormat: deviceMono) {
            mono = downmixed
        } else {
            // Format we can't handle (e.g. non-Float32 and downmix failed); skip safely.
            return
        }

        // Append to disk under the lock (respecting pause + post-stop guards).
        lock.withLock {
            guard self.running, !self.paused, let file = self.file, let fileFormat = self.fileFormat else { return }

            let writeBuffer: AVAudioPCMBuffer
            if let converter = self.converter {
                guard let converted = MicCapture.resample(mono, with: converter, to: fileFormat) else { return }
                writeBuffer = converted
            } else {
                writeBuffer = mono
            }

            do {
                if self.fillGapBeforeNextWrite {
                    self.fillGapBeforeNextWrite = false
                    if let lastEnd = self.lastWriteEndHostTime, hostTime > lastEnd {
                        let gapSeconds = Double(AudioConvertHostTimeToNanos(hostTime - lastEnd)) / 1e9
                        let gapFrames = AVAudioFrameCount(gapSeconds * fileFormat.sampleRate)
                        try MicCapture.writeSilence(frames: gapFrames, format: fileFormat, to: file)
                        self.frameCount += AVAudioFramePosition(gapFrames)
                        MicCapture.log.info("filled \(gapSeconds, privacy: .public) s of mic silence across the device change")
                    }
                }
                try file.write(from: writeBuffer)
                if self.firstHostTime == nil {
                    self.firstHostTime = hostTime
                }
                self.frameCount += AVAudioFramePosition(writeBuffer.frameLength)
                let durationNanos = UInt64(Double(mono.frameLength) / deviceMono.sampleRate * 1e9)
                self.lastWriteEndHostTime = hostTime + AudioConvertNanosToHostTime(durationNanos)
            } catch {
                // A write failure is fatal for this capture; report once and stop writing.
                self.running = false
                self.file = nil
                self.onFatalError?(error)
            }
        }
    }

    private static func monoFormat(sampleRate: Double) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    }

    /// Resample one mono buffer to `format`. The converter keeps its filter state between
    /// calls, so consecutive buffers join without seams.
    private static func resample(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    /// Append `frames` frames of silence to `file`.
    private static func writeSilence(frames: AVAudioFrameCount, format: AVAudioFormat, to file: AVAudioFile) throws {
        let chunk: AVAudioFrameCount = 16_384
        guard frames > 0, let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let samples = silence.floatChannelData?[0] else { return }
        samples.initialize(repeating: 0, count: Int(chunk))
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = min(remaining, chunk)
            try file.write(from: silence)
            remaining -= silence.frameLength
        }
    }

    /// Average all channels of `buffer` into a single mono Float32 buffer with `monoFormat`.
    /// Returns nil if the source isn't Float32-accessible.
    private static func downmixToMono(_ buffer: AVAudioPCMBuffer, monoFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0 else {
            return AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 1)
        }
        guard let channels = buffer.floatChannelData else { return nil }
        let channelCount = Int(buffer.format.channelCount)

        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frames) else {
            return nil
        }
        mono.frameLength = frames
        guard let dst = mono.floatChannelData?[0] else { return nil }

        let n = Int(frames)
        if channelCount == 1 {
            // Straight copy (covers the rare case the caller passed a 1-ch non-shortcut buffer).
            dst.update(from: channels[0], count: n)
        } else {
            let inv = 1.0 / Float(channelCount)
            for i in 0..<n {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    sum += channels[ch][i]
                }
                dst[i] = sum * inv
            }
        }
        return mono
    }

    // MARK: - Pause

    /// Gate writes without tearing down the engine; meters keep updating while paused.
    func setPaused(_ paused: Bool) {
        lock.withLock {
            self.paused = paused
            if paused { self.fillGapBeforeNextWrite = false }
        }
    }

    // MARK: - Stop

    /// Stop the engine, finalize the file, and return what was captured.
    /// Blocks while Core Audio stops the device — call it off the main thread.
    func stop() -> CaptureResult {
        controlQueue.sync {
            // Stop the graph first so no more buffers arrive after we drop the file.
            deviceObservation = nil
            pendingReconcile?.cancel()
            pendingReconcile = nil
            tearDownEngine()

            // Snapshot + finalize state. Setting `file = nil` flushes/closes the AVAudioFile.
            return lock.withLock {
                let result = CaptureResult(
                    firstHostTime: self.firstHostTime,
                    sampleRate: self.fileFormat?.sampleRate ?? 0,
                    frameCount: self.frameCount
                )
                self.running = false
                self.file = nil   // releasing the AVAudioFile finalizes the CAF on disk
                self.converter = nil
                return result
            }
        }
    }
}
