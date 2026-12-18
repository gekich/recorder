import Foundation
import AVFoundation

/// One past recording on disk (a folder under ~/Documents/Recordings).
struct RecordingEntry: Identifiable, Equatable {
    /// Folder path — stable identity.
    var id: String { folderURL.path }
    let folderURL: URL
    /// Best timestamp for the recording (parsed from the folder name, else file date).
    let date: Date
    /// audio.m4a, if it exists (it doesn't when the mix failed; the raw CAFs are kept).
    let audioURL: URL?
    /// Length of the recording, nil if it can't be told at all.
    let duration: TimeInterval?
    /// True when `duration` is an estimate rather than read from audio.m4a (see
    /// `RecordingsLibrary.duration(of:startedAt:)`).
    let durationIsApproximate: Bool
    /// Space the folder takes on disk, in bytes (raw CAFs included).
    let sizeOnDisk: Int64
}

/// Reads the on-disk recordings library so the panel can show prior recordings
/// after a restart — the in-memory list doesn't survive relaunches.
enum RecordingsLibrary {

    /// ~/Documents/Recordings (not created here).
    static func recordingsRoot() -> URL? {
        guard let documents = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return nil }
        return documents.appendingPathComponent("Recordings", isDirectory: true)
    }

    /// The `limit` most recent recording folders, newest first, leaving out `excluding`
    /// (the folder still being recorded into).
    static func recent(limit: Int, excluding: URL? = nil) -> [RecordingEntry] {
        let fm = FileManager.default
        guard let root = recordingsRoot(),
              let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        // Cheap pass over every folder (name + existence checks); the audio headers and
        // folder sizes are read only for the `limit` folders that are shown.
        let candidates: [(url: URL, date: Date, hasAudio: Bool)] = items.compactMap { url in
            if let excluding, url.standardizedFileURL == excluding.standardizedFileURL { return nil }
            let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey, .creationDateKey, .contentModificationDateKey,
            ])
            guard values?.isDirectory == true else { return nil }

            let audio = url.appendingPathComponent("audio.m4a")
            let hasAudio = fm.fileExists(atPath: audio.path)
            let hasRaw = fm.fileExists(atPath: url.appendingPathComponent("desktop.caf").path)
                || fm.fileExists(atPath: url.appendingPathComponent("mic.caf").path)
            // Only surface folders that actually look like recordings.
            guard hasAudio || hasRaw else { return nil }

            let fileDate = values?.creationDate ?? values?.contentModificationDate ?? .distantPast

            return (url, parseFolderDate(url.lastPathComponent) ?? fileDate, hasAudio)
        }

        return candidates.sorted { $0.date > $1.date }.prefix(limit).map { candidate in
            let (length, approximate) = Self.duration(of: candidate.url, startedAt: candidate.date)
            return RecordingEntry(
                folderURL: candidate.url,
                date: candidate.date,
                audioURL: candidate.hasAudio ? candidate.url.appendingPathComponent("audio.m4a") : nil,
                duration: length,
                durationIsApproximate: approximate,
                sizeOnDisk: Self.sizeOnDisk(of: candidate.url)
            )
        }
    }

    /// The recording's length and whether it is an estimate, best source first:
    /// 1. audio.m4a — the final mix, exact.
    /// 2. The longer of desktop.caf / mic.caf — the mix failed or never ran; approximate,
    ///    because the mix trims the two sources to a common start.
    /// 3. From the folder's start time to the last write into the folder — the files can't
    ///    be read (e.g. the app was killed mid-recording); approximate, and too long if
    ///    the recording was paused.
    static func duration(of folder: URL, startedAt: Date) -> (TimeInterval?, Bool) {
        if let exact = audioDuration(folder.appendingPathComponent("audio.m4a")) {
            return (exact, false)
        }
        let raw = ["desktop.caf", "mic.caf"].compactMap {
            audioDuration(folder.appendingPathComponent($0))
        }
        if let longest = raw.max() {
            return (longest, true)
        }
        let fm = FileManager.default
        let lastWrite = ((try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []).compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max()
        if let lastWrite, lastWrite > startedAt {
            return (lastWrite.timeIntervalSince(startedAt), true)
        }
        return (nil, true)
    }

    /// Duration of an audio file from its header, nil if it is missing, unreadable or empty.
    private static func audioDuration(_ url: URL) -> TimeInterval? {
        guard FileManager.default.fileExists(atPath: url.path),
              let file = try? AVAudioFile(forReading: url),
              file.length > 0, file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Total allocated size of the files in a recording folder.
    static func sizeOnDisk(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let size = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            total += Int64(size)
        }
        return total
    }

    /// Parse the date from a "yyyy-M-d-HHmm[-N]" folder name. Anything after the time
    /// (the "-N" collision suffix) is ignored.
    static func parseFolderDate(_ name: String) -> Date? {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              parts[3].count == 4, let hhmm = Int(parts[3]) else {
            return nil
        }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hhmm / 100
        components.minute = hhmm % 100
        return Calendar(identifier: .gregorian).date(from: components)
    }
}
