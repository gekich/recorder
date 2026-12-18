import Foundation
import CoreAudio

/// An audio input device as offered in the microphone picker.
///
/// Identified by its Core Audio **UID**, not its `AudioDeviceID`: the ID is reassigned when a
/// device disconnects and reconnects (or after a reboot), while the UID stays the same, so the
/// UID is what gets persisted.
struct AudioInputDevice: Identifiable, Hashable, Sendable {
    let uid: String
    let name: String
    var id: String { uid }

    // Equal by UID alone: the name saved with the user's choice may be stale (the device was
    // renamed in Audio MIDI Setup), and it must still match the connected device.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.uid == rhs.uid }
    func hash(into hasher: inout Hasher) { hasher.combine(uid) }
}

/// Core Audio queries for input devices: listing them, resolving a saved UID or the system
/// default, and watching for devices being connected or disconnected or the default changing.
enum AudioInputDevices {

    /// Name of the private aggregate `SystemAudioTap` builds for desktop audio. It is visible
    /// inside this process and has input streams (the tap), but it is not a microphone.
    private static let excludedNames: Set<String> = ["Recorder System Tap"]

    /// All currently connected devices that have at least one input stream, sorted by name.
    static func all() -> [AudioInputDevice] {
        deviceIDs()
            .filter(hasInputStreams)
            .compactMap { id -> AudioInputDevice? in
                guard let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id),
                      let name = stringProperty(kAudioObjectPropertyName, of: id),
                      !excludedNames.contains(name) else { return nil }
                return AudioInputDevice(uid: uid, name: name)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The current `AudioDeviceID` of the connected input device with this UID, or nil when no
    /// such device is connected.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        deviceIDs().first { id in
            hasInputStreams(id) && stringProperty(kAudioDevicePropertyDeviceUID, of: id) == uid
        }
    }

    /// The system default input device, or nil if there is none.
    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = systemAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    /// What an observation listens for.
    enum Change {
        /// A device was connected or disconnected.
        case deviceList
        /// The system default input device changed.
        case defaultInput

        fileprivate var selector: AudioObjectPropertySelector {
            switch self {
            case .deviceList: return kAudioHardwarePropertyDevices
            case .defaultInput: return kAudioHardwarePropertyDefaultInputDevice
            }
        }
    }

    /// Calls `handler` on `queue` whenever any of `changes` happens. Keep the returned token
    /// alive for as long as the notifications are wanted; releasing it stops them.
    static func observe(_ changes: [Change], on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) -> Observation {
        Observation(selectors: changes.map(\.selector), queue: queue, handler: handler)
    }

    /// Registration of Core Audio system-object property listeners; removed on deinit.
    final class Observation: @unchecked Sendable {
        private let selectors: [AudioObjectPropertySelector]
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock

        fileprivate init(selectors: [AudioObjectPropertySelector], queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
            self.selectors = selectors
            self.queue = queue
            self.block = { _, _ in handler() }
            for selector in selectors {
                var address = AudioInputDevices.systemAddress(selector)
                AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
        }

        deinit {
            for selector in selectors {
                var address = AudioInputDevices.systemAddress(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
        }
    }

    private static func systemAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    // MARK: - Core Audio property helpers

    private static func deviceIDs() -> [AudioDeviceID] {
        var address = systemAddress(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // Core Audio writes a retained CFString into the pointer.
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() else { return nil }
        return string as String
    }
}
