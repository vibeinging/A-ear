import AVFoundation
import CoreAudio

public struct InputDevice: Sendable, Identifiable, Equatable {
    public let id: String
    /// Stable CoreAudio device UID across reconnects and reboots.
    public let uid: String
    public let deviceID: AudioDeviceID
    public let name: String
    public let manufacturer: String
    public let transport: String
    public let isDefault: Bool

    public var isVirtual: Bool {
        transport == "虚拟" || transport == "聚合设备"
    }

    public var isBluetooth: Bool {
        transport == "蓝牙"
    }

    public init(
        id: String,
        uid: String,
        deviceID: AudioDeviceID,
        name: String,
        manufacturer: String,
        transport: String,
        isDefault: Bool
    ) {
        self.id = id
        self.uid = uid
        self.deviceID = deviceID
        self.name = name
        self.manufacturer = manufacturer
        self.transport = transport
        self.isDefault = isDefault
    }
}

/// Input devices as CoreAudio sees them — the same list AVAudioEngine picks from.
public enum AudioDevices {
    public static func inputs() -> [InputDevice] {
        let defaultID = defaultInputID
        return allDeviceIDs()
            .filter { inputChannelCount($0) > 0 }
            .map { device($0, isDefault: $0 == defaultID) }
            .sorted { lhs, rhs in
                if lhs.isVirtual != rhs.isVirtual { return !lhs.isVirtual }
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    /// Picks the best automatic microphone when the user chooses "follow system default".
    /// Avoids switching Bluetooth headphones out of A2DP stereo music mode into HFP call mode
    /// whenever a wired/USB or built-in physical microphone is also connected.
    public static func preferredAutomaticInput(from candidates: [InputDevice]? = nil) -> InputDevice? {
        let all = candidates ?? inputs()
        guard !all.isEmpty else { return nil }
        if let sysDefault = all.first(where: { $0.isDefault && !$0.isVirtual }) {
            if !sysDefault.isBluetooth {
                return sysDefault
            }
            if let nonBluetoothPhysical = all.first(where: { !$0.isVirtual && !$0.isBluetooth }) {
                return nonBluetoothPhysical
            }
            return sysDefault
        }
        if let nonBluetoothPhysical = all.first(where: { !$0.isVirtual && !$0.isBluetooth }) {
            return nonBluetoothPhysical
        }
        if let firstPhysical = all.first(where: { !$0.isVirtual }) {
            return firstPhysical
        }
        return all.first(where: { $0.isDefault }) ?? all.first
    }

    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
        inputs().first(where: { $0.uid == uid })?.deviceID
    }

    public static func device(forUID uid: String) -> InputDevice? {
        inputs().first(where: { $0.uid == uid })
    }

    public static var defaultInputID: AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else { return nil }
        return deviceID
    }

    public static var defaultInputName: String {
        guard let deviceID = defaultInputID else { return "未设置" }
        return name(of: deviceID)
    }

    /// Devices with input channels that are real hardware — not a virtual device some app installed.
    /// Mac mini has no built-in microphone, so this can be empty on a perfectly working Mac.
    public static func physicalInputs() -> [InputDevice] {
        inputs().filter { $0.transport != "虚拟" && $0.transport != "聚合设备" }
    }

    /// Returns true when the CoreAudio input device reports hardware/driver input mute
    /// (e.g. physical mute button on USB conference speakerphones or headsets).
    public static func isInputMuted(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }
        let elements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1]
        for element in elements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: element
            )
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr, muted != 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Details

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func inputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard let base = raw.baseAddress,
              AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, base) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(base.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func device(_ deviceID: AudioDeviceID, isDefault: Bool) -> InputDevice {
        let uid = string(deviceID, kAudioDevicePropertyDeviceUID, fallback: String(deviceID))
        return InputDevice(
            id: uid,
            uid: uid,
            deviceID: deviceID,
            name: string(deviceID, kAudioObjectPropertyName, fallback: "设备 \(deviceID)"),
            manufacturer: string(deviceID, kAudioObjectPropertyManufacturer, fallback: ""),
            transport: transportName(integer(deviceID, kAudioDevicePropertyTransportType)),
            isDefault: isDefault
        )
    }

    public static func name(of deviceID: AudioDeviceID) -> String {
        string(deviceID, kAudioObjectPropertyName, fallback: "设备 \(deviceID)")
    }

    private static func string(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector, fallback: String) -> String {
        // The out parameter is a CFString that CoreAudio hands over unretained.
        var value: Unmanaged<CFString>?
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr, let value else { return fallback }
        return value.takeUnretainedValue() as String
    }

    private static func integer(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var value: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    private static func transportName(_ code: UInt32) -> String {
        switch code {
        case 0: return "未知"
        case 0x626C7420: return "内置"       // 'blt '
        case 0x75736220: return "USB"        // 'usb '
        case 0x76697274: return "虚拟"       // 'virt'
        case 0x61676772: return "聚合设备"   // 'aggr'
        case 0x626C7565: return "蓝牙"       // 'blue'
        case 0x68646D69: return "HDMI"       // 'hdmi'
        case 0x64707274: return "DisplayPort" // 'dprt'
        case 0x74686E64: return "雷雳"       // 'thnd'
        case 0x61766220: return "AVB"        // 'avb '
        case 0x61697270: return "AirPlay"    // 'airp'
        default: return String(format: "%08x", code)
        }
    }
}

/// Calls back when the default input device changes or devices come and go — a microphone
/// plugged in, unplugged, or chosen in System Settings.
public final class InputDeviceObserver: @unchecked Sendable {
    private static let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDevices,
    ]

    private let queue = DispatchQueue(label: "com.four.aear.device-observer")
    private var blocks: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock] = [:]

    public init() {}

    /// The handler runs on a private queue, once per change.
    public func start(_ handler: @escaping @Sendable () -> Void) {
        guard blocks.isEmpty else { return }
        for selector in Self.selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr else { continue }
            blocks[selector] = block
        }
    }

    public func stop() {
        for (selector, block) in blocks {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
        blocks.removeAll()
    }

    deinit {
        stop()
    }
}
