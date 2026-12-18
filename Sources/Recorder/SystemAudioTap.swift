import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Accelerate
import os

/// Core Audio process tap (global system mix) -> desktop.caf
///
/// Captures the entire system-output mix via a `CATapDescription` process tap wrapped in a
/// private, **tap-only** aggregate device (the canonical AudioCap pattern: default output as the
/// `"master"` sub-device, the tap in the tap-list with drift compensation). The IOProc downmixes
/// each buffer to mono and hands it to a lock-free ring buffer; a dedicated background thread
/// drains that ring to a MONO Float32 `AVAudioFile`. It also records the first sample's mach host
/// time for cross-stream alignment and computes per-buffer RMS for the meter.
///
/// IMPORTANT: the IOProc must NOT call `AVAudioFile.write` or allocate — both block/malloc and
/// overran the ~10 ms realtime deadline, tearing the desktop stream at every IO-buffer boundary
/// (audible as broadband clicks / "distortion"). All disk work lives on the writer thread.
///
/// macOS 26 has a confirmed regression where `AudioHardwareCreateProcessTap` + aggregate silently
/// delivers all-zero PCM after extended uptime / sample-rate / Bluetooth changes while the IOProc
/// keeps firing. We run a WATCHDOG: if RMS ≈ 0 for ~3s while the default output device is active,
/// we tear down BOTH the tap and the aggregate and rebuild them, continuing to append to the SAME
/// `AVAudioFile`.
///
/// Output-device changes (headphones plugged in / unplugged, AirPods connecting or switching to the
/// headset profile): the aggregate is pinned to the output device it was built on, so we listen for
/// default-output changes and rebuild the tap + aggregate on the new device, again appending to the
/// same file. If the new device runs at another sample rate the writer resamples to the file's rate,
/// and the time the stream was down is filled with silence so it stays aligned with the mic.
///
/// `@unchecked Sendable`: mutable state is guarded by `lock` / the per-flag locks, and the
/// realtime-path invariants are documented at each use.
final class SystemAudioTap: @unchecked Sendable {

    // MARK: - Public callbacks (called on audio / arbitrary threads)

    /// dBFS per buffer (throttled to ~10-20 Hz). Called on the audio thread.
    var onLevelDB: ((Float) -> Void)?
    /// Called on an arbitrary thread on a fatal, unrecoverable error.
    var onFatalError: ((Error) -> Void)?

    // MARK: - Errors

    enum TapError: LocalizedError {
        case createTapFailed(OSStatus)
        case noDefaultOutputDevice(OSStatus)
        case readDeviceUIDFailed(OSStatus)
        case createAggregateFailed(OSStatus)
        case readTapFormatFailed(OSStatus)
        case invalidTapFormat
        case createIOProcFailed(OSStatus)
        case startDeviceFailed(OSStatus)
        case fileOpenFailed(String)

        var errorDescription: String? {
            switch self {
            case .createTapFailed(let s):
                return "AudioHardwareCreateProcessTap failed (OSStatus \(s)). System Audio Recording permission may be denied."
            case .noDefaultOutputDevice(let s):
                return "Could not read the default system output device (OSStatus \(s))."
            case .readDeviceUIDFailed(let s):
                return "Could not read the output device UID (OSStatus \(s))."
            case .createAggregateFailed(let s):
                return "AudioHardwareCreateAggregateDevice failed (OSStatus \(s))."
            case .readTapFormatFailed(let s):
                return "Could not read kAudioTapPropertyFormat (OSStatus \(s))."
            case .invalidTapFormat:
                return "The tap returned an unusable audio format."
            case .createIOProcFailed(let s):
                return "AudioDeviceCreateIOProcIDWithBlock failed (OSStatus \(s))."
            case .startDeviceFailed(let s):
                return "AudioDeviceStart failed (OSStatus \(s))."
            case .fileOpenFailed(let m):
                return "Could not open the desktop capture file: \(m)"
            }
        }
    }

    // MARK: - State guarded by `lock`

    /// Single lock protecting all the mutable Core Audio handles + flags below. Acquired briefly on
    /// both the control thread and (very briefly) checked against on the audio thread for the
    /// `paused` gate via a dedicated atomic flag, so the realtime path stays lock-light.
    private let lock = OSAllocatedUnfairLock()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapUUID = UUID()

    /// The destination file. Stays open across watchdog rebuilds; finalized only on `stop()`.
    private var file: AVAudioFile?
    /// The processing format we write to disk (MONO Float32 at the tap's sample rate).
    private var writeFormat: AVAudioFormat?
    /// The format the tap actually delivers in the IOProc (used to wrap the incoming buffer list).
    private var tapFormat: AVAudioFormat?

    private var destinationURL: URL?
    private var started = false

    // Accumulated capture result.
    private var firstHostTime: UInt64?
    private var capturedSampleRate: Double = 0
    /// Frames actually written to disk. Updated ONLY by the writer thread during
    /// a session; read by `stop()` after the writer has been joined.
    private var capturedFrames: AVAudioFramePosition = 0

    // MARK: - Off-realtime disk writer (ring buffer + consumer thread)

    /// Filled by the IOProc (producer), drained by `writerThread` (consumer).
    private var ring: FloatRingBuffer?
    /// Preallocated mono scratch for multi-channel downmix in the IOProc (no
    /// per-callback allocation). Sized to comfortably exceed any IO buffer.
    private var scratch: UnsafeMutablePointer<Float>?
    private let scratchCapacity = 16_384
    /// Background thread that drains `ring` to `file`.
    private var writerThread: Thread?
    /// Set true by `stop()` to tell the writer to drain and exit.
    private let writerShouldStop = OSAllocatedUnfairLock<Bool>(initialState: false)

    private static let log = Logger(subsystem: "io.github.gekich.Recorder", category: "SystemAudioTap")

    // MARK: - Realtime-path flags (separately lock-protected so the IOProc never blocks on `lock`)

    private let paused = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Host time (mach) of the last buffer the IOProc observed with non-trivial RMS. Used by the
    /// watchdog to detect the zero-buffer regression. Initialized at start.
    private let lastLoudHostTime = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// Host time of the most recent IOProc callback (proves the proc is still firing).
    private let lastCallbackHostTime = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    // MARK: - Watchdog

    private var watchdogTimer: DispatchSourceTimer?
    /// Serializes watchdog ticks and every rebuild (watchdog- or device-change-triggered).
    private let watchdogQueue = DispatchQueue(label: "systemaudiotap.watchdog")
    /// If another app is playing audio but the tap delivers ~silence for this long, rebuild.
    private let watchdogSilenceThreshold: TimeInterval = 3.0
    /// Minimum spacing between watchdog rebuilds, so a tap that stays silent for a reason we
    /// can't see doesn't turn into a rebuild loop that churns the system device list.
    private let watchdogMinRebuildInterval: TimeInterval = 15.0
    /// Only touched on `watchdogQueue`.
    private var lastWatchdogRebuild: Date = .distantPast
    private var rebuilding = false

    // MARK: - Default-output-device listener

    private var outputListener: AudioObjectPropertyListenerBlock?
    /// Pending debounced rebuild; a Bluetooth reconnect fires several change notifications.
    /// Only touched on `watchdogQueue`.
    private var pendingDeviceRebuild: DispatchWorkItem?

    private static let defaultOutputAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
    ]

    // MARK: - Gap filling across rebuilds

    /// Host time just past the last frame the IOProc enqueued. Written on the realtime thread.
    private let lastIOEndHostTime = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    /// Host time of the first enqueued buffer after the latest rebuild; nil until it arrives.
    private let firstIOHostTimeSinceRebuild = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    /// Set by a rebuild to the end of the audio written before it; the writer turns the gap
    /// up to `firstIOHostTimeSinceRebuild` into silence. Cleared by pausing, because a pause
    /// is meant to cut audio out of both streams.
    private let pendingGapStart = OSAllocatedUnfairLock<UInt64?>(initialState: nil)

    // Throttle the meter callback to ~15 Hz.
    private var lastMeterPostHostTime: UInt64 = 0
    private static let meterIntervalNanos: UInt64 = 66_000_000 // ~15 Hz

    // mach timebase, cached.
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    private static func hostTimeToNanos(_ hostTime: UInt64) -> UInt64 {
        let tb = timebase
        // Avoid overflow on the multiply for large host times.
        return hostTime / UInt64(tb.denom) * UInt64(tb.numer)
            + (hostTime % UInt64(tb.denom)) * UInt64(tb.numer) / UInt64(tb.denom)
    }

    // MARK: - Public API

    /// Build the tap + aggregate, open the file, install the IOProc and start the device.
    func start(writingTo url: URL) throws {
        lock.lock()
        defer { lock.unlock() }

        guard !started else { return }

        destinationURL = url
        tapUUID = UUID()
        firstHostTime = nil
        capturedFrames = 0

        // 1) Build tap + aggregate and read the tap format.
        let built = try buildTapAndAggregateLocked()

        // 2) Open the destination file MONO Float32 at the tap's sample rate.
        guard let writeFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: built.tapFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            // Clean up the partially-built tap/aggregate before throwing.
            destroyTapAndAggregateLocked()
            throw TapError.invalidTapFormat
        }

        do {
            // AVAudioFile flushes per write -> at most one buffer lost on crash.
            let f = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: writeFmt.sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                    AVLinearPCMIsBigEndianKey: false
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            self.file = f
        } catch {
            destroyTapAndAggregateLocked()
            throw TapError.fileOpenFailed(error.localizedDescription)
        }

        self.writeFormat = writeFmt
        self.tapFormat = built.tapFormat
        Self.log.info("tap format: \(built.tapFormat.sampleRate, privacy: .public) Hz, \(built.tapFormat.channelCount, privacy: .public) ch, interleaved=\(built.tapFormat.isInterleaved, privacy: .public)")
        self.capturedSampleRate = built.tapFormat.sampleRate

        // 3) Spin up the off-realtime writer (ring + drain thread) BEFORE the
        //    IOProc starts producing. ~4 s of mono float headroom; the IOProc
        //    only ever copies into this ring, never touches the disk.
        let ringFrames = max(Int(writeFmt.sampleRate * 4), 48_000)
        let newRing = FloatRingBuffer(capacityFrames: ringFrames)
        self.ring = newRing
        self.scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        writerShouldStop.withLock { $0 = false }
        lastIOEndHostTime.withLock { $0 = nil }
        firstIOHostTimeSinceRebuild.withLock { $0 = nil }
        pendingGapStart.withLock { $0 = nil }
        startWriterThread(file: self.file!, writeFormat: writeFmt, ring: newRing,
                          sourceRate: built.tapFormat.sampleRate)

        // 4) Install IOProc + start the aggregate device.
        do {
            try installIOProcAndStartLocked()
        } catch {
            stopWriterThreadAndDrain()
            self.ring = nil
            self.scratch?.deallocate()
            self.scratch = nil
            file = nil   // finalize/close the just-opened file
            destroyTapAndAggregateLocked()
            throw error
        }

        started = true

        // Prime watchdog timestamps to "now".
        let now = mach_absolute_time()
        lastLoudHostTime.withLock { $0 = now }
        lastCallbackHostTime.withLock { $0 = now }
        startWatchdog()
        startOutputDeviceListener()
    }

    /// Gate writes. Device keeps running, meters keep updating. Thread-safe.
    func setPaused(_ isPaused: Bool) {
        paused.withLock { $0 = isPaused }
        if isPaused { pendingGapStart.withLock { $0 = nil } }
    }

    /// Stop the IOProc, destroy the aggregate + tap, finalize the file.
    func stop() -> CaptureResult {
        stopOutputDeviceListener()
        stopWatchdog()

        lock.lock()
        defer { lock.unlock() }

        guard started else {
            return CaptureResult(
                firstHostTime: firstHostTime,
                sampleRate: capturedSampleRate,
                frameCount: capturedFrames
            )
        }
        started = false

        // Tear down Core Audio first: AudioDeviceStop blocks until the last
        // IOProc callback returns, so the producer is fully stopped after this.
        destroyTapAndAggregateLocked()

        // Drain whatever the IOProc already enqueued, then join the writer so
        // it releases its reference to `file` before we finalize it.
        stopWriterThreadAndDrain()

        if let dropped = ring?.totalDropped, dropped > 0 {
            Self.log.error("desktop tap dropped \(dropped) frames (consumer fell behind)")
        }
        ring = nil
        scratch?.deallocate()
        scratch = nil

        // Finalize the file (setting nil flushes + closes — last reference now).
        file = nil
        writeFormat = nil
        tapFormat = nil

        return CaptureResult(
            firstHostTime: firstHostTime,
            sampleRate: capturedSampleRate,
            frameCount: capturedFrames
        )
    }

    // MARK: - Build / teardown (must hold `lock`)

    private struct BuildResult {
        var tapFormat: AVAudioFormat
    }

    /// Create the process tap and the private tap-only aggregate device, and read the tap format.
    /// Caller MUST hold `lock`. On any failure, partially-created objects are destroyed and the
    /// error is thrown.
    @discardableResult
    private func buildTapAndAggregateLocked() throws -> BuildResult {
        // --- 1. Process tap: global stereo mix, passthrough, private. ---
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = tapUUID
        desc.muteBehavior = .unmuted   // passthrough: the user still hears their audio
        desc.isPrivate = true          // do not advertise this tap system-wide

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            throw TapError.createTapFailed(tapStatus)
        }
        self.tapID = newTapID

        // --- 2. Default system output device + its UID (the aggregate's master clock). ---
        let outputDevice: AudioObjectID
        do {
            outputDevice = try Self.defaultSystemOutputDevice()
        } catch {
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapID = kAudioObjectUnknown
            throw error
        }

        let outputUID: String
        do {
            outputUID = try Self.deviceUID(outputDevice)
        } catch {
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapID = kAudioObjectUnknown
            throw error
        }

        // --- 3. Private, tap-only aggregate device. Output = master (drift comp off); tap in the
        //        tap-list with drift compensation on. The mic is NOT part of this aggregate. ---
        let aggregateUID = UUID().uuidString
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Recorder System Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputUID,
                    kAudioSubDeviceDriftCompensationKey: 0
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: 1
                ]
            ]
        ]

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &newAggregateID
        )
        guard aggStatus == noErr, newAggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapID = kAudioObjectUnknown
            throw TapError.createAggregateFailed(aggStatus)
        }
        self.aggregateID = newAggregateID

        // --- 4. Read the tap's actual stream format. ---
        let format: AVAudioFormat
        do {
            format = try Self.tapStreamFormat(newTapID)
        } catch {
            AudioHardwareDestroyAggregateDevice(newAggregateID)
            self.aggregateID = kAudioObjectUnknown
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapID = kAudioObjectUnknown
            throw error
        }

        return BuildResult(tapFormat: format)
    }

    /// Install the IOProc on the aggregate and start it. Caller MUST hold `lock`. Uses the current
    /// `tapFormat` (set by the caller before calling, except during a rebuild where we re-read it).
    private func installIOProcAndStartLocked() throws {
        guard aggregateID != kAudioObjectUnknown else {
            throw TapError.createIOProcFailed(kAudioHardwareBadObjectError)
        }
        guard let tapFmt = tapFormat else {
            throw TapError.invalidTapFormat
        }

        // The IOProc runs on a Core Audio realtime thread. It captures `self` weakly via an
        // unmanaged-free closure: we keep `self` alive for the recording's duration and only tear
        // the proc down (synchronously) before releasing, so a strong capture is safe and avoids
        // per-callback retain traffic.
        var newProcID: AudioDeviceIOProcID?
        let ioBlock: AudioDeviceIOBlock = { [weak self] _, inInputData, inInputTime, _, _ in
            guard let self else { return }
            self.handleIO(inputData: inInputData, inputTime: inInputTime, tapFormat: tapFmt)
        }

        let createStatus = AudioDeviceCreateIOProcIDWithBlock(
            &newProcID, aggregateID, nil, ioBlock
        )
        guard createStatus == noErr, let procID = newProcID else {
            throw TapError.createIOProcFailed(createStatus)
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.ioProcID = nil
            throw TapError.startDeviceFailed(startStatus)
        }
    }

    /// Destroy the IOProc, aggregate device, and tap. Caller MUST hold `lock`. Best-effort; safe to
    /// call when partially built. Does NOT touch the file (so a watchdog rebuild keeps appending).
    private func destroyTapAndAggregateLocked() {
        if let procID = ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        ioProcID = nil

        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    // MARK: - IO callback (realtime thread)

    private func handleIO(
        inputData: UnsafePointer<AudioBufferList>,
        inputTime: UnsafePointer<AudioTimeStamp>,
        tapFormat: AVAudioFormat
    ) {
        let now = mach_absolute_time()
        lastCallbackHostTime.withLock { $0 = now }

        // Wrap the incoming buffer list without copying. If the format is unexpected, bail.
        guard let pcm = AVAudioPCMBuffer(
            pcmFormat: tapFormat,
            bufferListNoCopy: inputData,
            deallocator: nil
        ) else {
            return
        }

        let frameCount = pcm.frameLength
        guard frameCount > 0, let channelData = pcm.floatChannelData else { return }

        let channelCount = Int(tapFormat.channelCount)
        let n = vDSP_Length(frameCount)

        // The global stereo tap usually delivers INTERLEAVED Float32 (L,R,L,R… in one buffer).
        // For an interleaved buffer only channelData[0] is valid and channel `ch` starts at
        // channelData[0] + ch with a step of `stride` (= channelCount); for a deinterleaved one each
        // channel has its own pointer with a step of 1. Reading interleaved data as if it were
        // per-channel wrote, per IO buffer, the first half of the frames stretched to twice their
        // length (an octave lower) and dropped the second half: system audio came out muffled and
        // unintelligible, with a seam every IO buffer.
        let stride = pcm.stride
        let interleaved = tapFormat.isInterleaved
        func channel(_ ch: Int) -> UnsafeMutablePointer<Float> {
            interleaved ? channelData[0] + ch : channelData[ch]
        }

        // --- Compute RMS for the meter + watchdog (channel 0, cheap). ---
        var rms: Float = 0
        vDSP_rmsqv(channel(0), stride, &rms, n)
        if rms > 0.000_03 { // ~ -90 dBFS; treat anything above as "loud" for the watchdog
            lastLoudHostTime.withLock { $0 = now }
        }
        let db: Float = rms > 0 ? 20 * log10(rms) : -120

        // Throttle meter callbacks to ~15 Hz.
        if Self.hostTimeToNanos(now &- lastMeterPostHostTime) >= Self.meterIntervalNanos {
            lastMeterPostHostTime = now
            onLevelDB?(db)
        }

        // --- Honor pause gate (meters keep updating above; only the write is gated). ---
        if paused.withLock({ $0 }) {
            return
        }

        // --- Downmix to mono and enqueue for the writer thread. ---
        // REALTIME-SAFE ONLY: no allocation, no file I/O, no `self.lock` here. We downmix into a
        // preallocated scratch buffer (vDSP) and hand the samples to a lock-free ring; a background
        // thread drains the ring to disk. The ring/scratch pointers are assigned before the device
        // is started and cleared only after AudioDeviceStop returns (which blocks until this
        // callback finishes), so these reads are safe lock-free with a single producer.
        // Taking `self.lock` here would deadlock against stop()/rebuild, which hold it across
        // AudioDeviceStop.
        guard let ring = self.ring else { return }

        // Record the first sample's host time for cross-stream alignment.
        let bufferHostTime = inputTime.pointee.mHostTime
        if firstHostTime == nil {
            firstHostTime = bufferHostTime
        }
        firstIOHostTimeSinceRebuild.withLock { if $0 == nil { $0 = bufferHostTime } }
        let bufferNanos = UInt64(Double(frameCount) / tapFormat.sampleRate * 1_000_000_000)
        lastIOEndHostTime.withLock { $0 = bufferHostTime &+ AudioConvertNanosToHostTime(bufferNanos) }

        if channelCount <= 1 {
            // Already mono (stride 1 either way): enqueue straight from the input buffer.
            ring.write(channelData[0], count: Int(frameCount))
        } else if let scratch = self.scratch {
            // Average all channels into mono, in scratch-sized chunks (IO buffers are tiny, so
            // this loop runs once in practice).
            let total = Int(frameCount)
            var offset = 0
            while offset < total {
                let chunk = min(total - offset, scratchCapacity)
                let cn = vDSP_Length(chunk)
                vDSP_vclr(scratch, 1, cn)
                for ch in 0..<channelCount {
                    vDSP_vadd(scratch, 1, channel(ch) + offset * stride, stride, scratch, 1, cn)
                }
                var scale = 1.0 / Float(channelCount)
                vDSP_vsmul(scratch, 1, &scale, scratch, 1, cn)
                ring.write(scratch, count: chunk)
                offset += chunk
            }
        }
    }

    // MARK: - Writer thread (drains the ring to disk, off the realtime path)

    /// Start the background consumer that drains `ring` into `file`. The thread holds its own
    /// strong references to `file`/`ring` for its lifetime and exits when `writerShouldStop` is set
    /// AND the ring has been fully drained.
    ///
    /// `sourceRate` is the rate of the samples the IOProc enqueues (the tap's rate). When it differs
    /// from the file's rate (a rebuild landed on a device with another rate) the writer resamples.
    /// Before the first chunk it writes the silence a rebuild asked for via `pendingGapStart`.
    private func startWriterThread(file: AVAudioFile, writeFormat: AVAudioFormat, ring: FloatRingBuffer,
                                   sourceRate: Double) {
        let chunkFrames = 4096
        let thread = Thread { [weak self] in
            guard let sourceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false
            ), let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(chunkFrames)
            ), let dst = buffer.floatChannelData?[0] else { return }

            var resampler: (converter: AVAudioConverter, output: AVAudioPCMBuffer)?
            if sourceRate != writeFormat.sampleRate,
               let converter = AVAudioConverter(from: sourceFormat, to: writeFormat),
               let output = AVAudioPCMBuffer(
                   pcmFormat: writeFormat,
                   frameCapacity: AVAudioFrameCount(Double(chunkFrames) * writeFormat.sampleRate / sourceRate) + 64
               ) {
                resampler = (converter, output)
                SystemAudioTap.log.info("resampling desktop audio \(sourceRate, privacy: .public) Hz -> \(writeFormat.sampleRate, privacy: .public) Hz")
            }
            var gapChecked = false

            while true {
                let stopRequested = self?.writerShouldStop.withLock { $0 } ?? true
                let n = ring.read(into: dst, maxCount: chunkFrames)
                if n > 0 {
                    buffer.frameLength = AVAudioFrameCount(n)
                    do {
                        if !gapChecked {
                            gapChecked = true
                            try self?.writePendingGap(to: file, format: writeFormat)
                        }
                        var out = buffer
                        if let resampler {
                            guard SystemAudioTap.resample(buffer, with: resampler.converter, into: resampler.output) else {
                                continue
                            }
                            out = resampler.output
                        }
                        try file.write(from: out)
                        self?.capturedFrames += AVAudioFramePosition(out.frameLength)
                    } catch {
                        self?.onFatalError?(error)
                    }
                } else if stopRequested {
                    break               // empty AND asked to stop -> fully drained
                } else {
                    usleep(5_000)        // 5 ms; the ring holds several seconds of headroom
                }
            }
        }
        thread.name = "io.github.gekich.Recorder.desktopWriter"
        thread.qualityOfService = .userInitiated
        writerThread = thread
        thread.start()
    }

    /// Writer thread: if a rebuild left a gap, append silence covering it so the desktop stream
    /// stays aligned with the mic.
    private func writePendingGap(to file: AVAudioFile, format: AVAudioFormat) throws {
        guard let gapStart = pendingGapStart.withLock({ value -> UInt64? in
            defer { value = nil }
            return value
        }), let resumedAt = firstIOHostTimeSinceRebuild.withLock({ $0 }), resumedAt > gapStart else { return }

        let gapSeconds = Double(AudioConvertHostTimeToNanos(resumedAt - gapStart)) / 1e9
        let chunk: AVAudioFrameCount = 16_384
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let samples = silence.floatChannelData?[0] else { return }
        samples.initialize(repeating: 0, count: Int(chunk))
        var remaining = AVAudioFrameCount(gapSeconds * format.sampleRate)
        while remaining > 0 {
            silence.frameLength = min(remaining, chunk)
            try file.write(from: silence)
            capturedFrames += AVAudioFramePosition(silence.frameLength)
            remaining -= silence.frameLength
        }
        Self.log.info("filled \(gapSeconds, privacy: .public) s of desktop silence across the rebuild")
    }

    /// Resample one chunk into `output`. The converter keeps its filter state between calls, so
    /// consecutive chunks join without seams. Returns false if nothing was produced.
    private static func resample(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                 into output: AVAudioPCMBuffer) -> Bool {
        output.frameLength = 0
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
        return status != .error && output.frameLength > 0
    }

    /// Signal the writer to finish draining and block until it exits. Safe to call when no writer
    /// is running. The writer never takes `self.lock`, so calling this under `lock` cannot deadlock.
    private func stopWriterThreadAndDrain() {
        writerShouldStop.withLock { $0 = true }
        if let thread = writerThread {
            while !thread.isFinished { usleep(2_000) }
        }
        writerThread = nil
    }

    // MARK: - Watchdog (macOS 26 zero-buffer regression)

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.watchdogTick()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func watchdogTick() {
        // Don't intervene while paused (silence is expected) or mid-rebuild.
        if paused.withLock({ $0 }) { return }

        lock.lock()
        let isRunning = started && !rebuilding
        let outDevice = lock_currentOutputDeviceLocked()
        lock.unlock()
        guard isRunning else { return }

        // Only rebuild if another app is actually playing audio — otherwise silence is legitimately
        // silence and a rebuild would be pointless churn. (The output device's own "running
        // somewhere" flag can't be used: our aggregate keeps it running, so it is always true.)
        guard outDevice != nil, Self.anotherProcessIsPlayingAudio() else { return }
        guard Date().timeIntervalSince(lastWatchdogRebuild) >= watchdogMinRebuildInterval else { return }

        let now = mach_absolute_time()
        let lastLoud = lastLoudHostTime.withLock { $0 }
        let elapsedNanos = Self.hostTimeToNanos(now &- lastLoud)
        let elapsedSeconds = Double(elapsedNanos) / 1_000_000_000.0

        if elapsedSeconds >= watchdogSilenceThreshold {
            lastWatchdogRebuild = Date()
            Self.log.info("tap silent for \(elapsedSeconds, privacy: .public) s while audio is playing; rebuilding")
            rebuildTapAndAggregate()
        }
    }

    // MARK: - Default-output-device listener

    private func startOutputDeviceListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Runs on watchdogQueue. Debounce: wait for the device list to settle.
            guard let self else { return }
            self.pendingDeviceRebuild?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                Self.log.info("default output device changed; rebuilding the tap")
                self.rebuildTapAndAggregate()
            }
            self.pendingDeviceRebuild = work
            self.watchdogQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
        for var address in Self.defaultOutputAddresses {
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, watchdogQueue, block)
        }
        outputListener = block
    }

    private func stopOutputDeviceListener() {
        if let block = outputListener {
            for var address in Self.defaultOutputAddresses {
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, watchdogQueue, block)
            }
            outputListener = nil
        }
        // Drop a debounced rebuild that hasn't run yet; `rebuildTapAndAggregate` also bails once
        // `started` is false, so one that slips through is harmless.
        watchdogQueue.async { [weak self] in
            self?.pendingDeviceRebuild?.cancel()
            self?.pendingDeviceRebuild = nil
        }
    }

    /// Read the current default output device (caller holds `lock`; just a convenience wrapper that
    /// swallows errors so the watchdog stays quiet).
    private func lock_currentOutputDeviceLocked() -> AudioObjectID? {
        return try? Self.defaultSystemOutputDevice()
    }

    /// Tear down and rebuild BOTH the tap and the aggregate, reinstall the IOProc, and keep writing
    /// to the SAME file. Rebuilding only one is insufficient per the regression report.
    private func rebuildTapAndAggregate() {
        lock.lock()

        guard started, !rebuilding else {
            lock.unlock()
            return
        }
        rebuilding = true

        // Destroy existing Core Audio objects (leaves `file` untouched). AudioDeviceStop blocks
        // until the last IOProc callback returns, so the ring receives nothing more after this.
        destroyTapAndAggregateLocked()

        // The file keeps its original format, but the rebuilt tap may run at another rate, so the
        // writer is restarted for it below. Let the current writer drain what the previous tap
        // enqueued (at the old rate) and exit first.
        stopWriterThreadAndDrain()

        // Remember where the written audio ends, so the next writer can fill the outage with
        // silence. Set only after the old writer has exited, so it can't consume the request.
        let gapStart = lastIOEndHostTime.withLock { $0 }
        firstIOHostTimeSinceRebuild.withLock { $0 = nil }
        if !paused.withLock({ $0 }) {
            pendingGapStart.withLock { $0 = gapStart }
        }

        // Fresh tap UUID for the rebuild.
        tapUUID = UUID()

        do {
            let built = try buildTapAndAggregateLocked()
            // The IOProc wraps buffers in the new tap format; the new writer resamples them to the
            // file's original rate when the two differ.
            self.tapFormat = built.tapFormat
            Self.log.info("rebuilt tap format: \(built.tapFormat.sampleRate, privacy: .public) Hz, \(built.tapFormat.channelCount, privacy: .public) ch")
            if let file, let writeFormat, let ring {
                writerShouldStop.withLock { $0 = false }
                startWriterThread(file: file, writeFormat: writeFormat, ring: ring,
                                  sourceRate: built.tapFormat.sampleRate)
            }
            try installIOProcAndStartLocked()
        } catch {
            rebuilding = false
            lock.unlock()
            // Rebuild failed: this is fatal for the desktop stream. Surface it; the mic recording
            // and raw desktop-so-far file remain intact.
            onFatalError?(error)
            return
        }

        // Reset watchdog clocks so we give the fresh tap a fair window before judging it again.
        let now = mach_absolute_time()
        lastLoudHostTime.withLock { $0 = now }
        lastCallbackHostTime.withLock { $0 = now }

        rebuilding = false
        lock.unlock()
    }

    // MARK: - Core Audio property helpers

    /// Read the default system output device ID.
    private static func defaultSystemOutputDevice() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            throw TapError.noDefaultOutputDevice(status)
        }
        return deviceID
    }

    /// Read a device's UID string.
    private static func deviceUID(_ deviceID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // CoreAudio writes a retained CFString into the pointer; bridge it to Swift afterward.
        var cfUID: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfUID)
        guard status == noErr, let uid = cfUID?.takeRetainedValue() else {
            throw TapError.readDeviceUIDFailed(status)
        }
        return uid as String
    }

    /// Read `kAudioTapPropertyFormat` ('tfmt') and build an `AVAudioFormat`.
    private static func tapStreamFormat(_ tapID: AudioObjectID) throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr else {
            throw TapError.readTapFormatFailed(status)
        }
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw TapError.invalidTapFormat
        }
        return format
    }

    /// Is any process other than this one currently running audio output? Uses the HAL process
    /// objects (macOS 14.2+).
    private static func anotherProcessIsPlayingAudio() -> Bool {
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &listAddress, 0, nil, &size, &processes) == noErr else {
            return false
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        for process in processes {
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid != ownPID else { continue }

            var runningAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &runningSize, &running) == noErr,
               running != 0 {
                return true
            }
        }
        return false
    }
}
