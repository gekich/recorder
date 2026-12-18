import Foundation
import AVFoundation

// MARK: - RecorderState

enum RecorderState: Equatable {
    case idle
    /// Captures are being brought up off the main thread (can take a while when an audio
    /// device is connecting or disconnecting).
    case starting
    case recording
    case paused
}

// MARK: - CaptureResult

/// Returned by a capture's `stop()`.
struct CaptureResult {
    /// mach host time (mach_absolute_time domain) of the FIRST sample written; nil if nothing captured.
    var firstHostTime: UInt64?
    /// actual capture sample rate.
    var sampleRate: Double
    /// number of audio frames written.
    var frameCount: AVAudioFramePosition

    init(firstHostTime: UInt64? = nil, sampleRate: Double = 0, frameCount: AVAudioFramePosition = 0) {
        self.firstHostTime = firstHostTime
        self.sampleRate = sampleRate
        self.frameCount = frameCount
    }
}

// MARK: - RecordingSession

struct RecordingSession {
    /// ~/Documents/Recordings/{yyyy-M-d}-{HHmm}[-N]/
    let folderURL: URL
    /// folderURL + "desktop.caf"
    let desktopURL: URL
    /// folderURL + "mic.caf"
    let micURL: URL
    /// folderURL + "audio.m4a"
    let outputURL: URL
    let startedAt: Date

    /// Creates the dated folder and returns the session. Throws on filesystem error.
    static func create(now: Date) throws -> RecordingSession {
        let fm = FileManager.default

        let documents = try fm.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let recordingsRoot = documents
            .appendingPathComponent("Recordings", isDirectory: true)

        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.calendar = Calendar(identifier: .gregorian)
        dateFmt.dateFormat = "yyyy-M-d"

        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.calendar = Calendar(identifier: .gregorian)
        timeFmt.dateFormat = "HHmm"

        let folderName = "\(dateFmt.string(from: now))-\(timeFmt.string(from: now))"

        var folderURL = recordingsRoot.appendingPathComponent(folderName, isDirectory: true)
        // Avoid clobbering a prior recording made in the same minute (e.g. save-then-record
        // again): if the folder already exists,
        // pick the next free `-N` suffix so we never overwrite existing raw files.
        if fm.fileExists(atPath: folderURL.path) {
            var n = 2
            var candidate = recordingsRoot.appendingPathComponent("\(folderName)-\(n)", isDirectory: true)
            while fm.fileExists(atPath: candidate.path) {
                n += 1
                candidate = recordingsRoot.appendingPathComponent("\(folderName)-\(n)", isDirectory: true)
            }
            folderURL = candidate
        }
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        return RecordingSession(
            folderURL: folderURL,
            desktopURL: folderURL.appendingPathComponent("desktop.caf"),
            micURL: folderURL.appendingPathComponent("mic.caf"),
            outputURL: folderURL.appendingPathComponent("audio.m4a"),
            startedAt: now
        )
    }
}

// MARK: - Meter mapping

/// dBFS (-inf..0) -> normalized meter 0...1 for the UI.
func meterLevel(fromDB db: Float) -> Float {
    max(0, min(1, (db + 80) / 80))
}
