import CoreAudio
import Foundation

/// AudioObjectGetPropertyData の薄い関数だけ。状態は持たない。
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var a = address(selector), v = initial, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func objects(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector), s: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &s) == noErr else { return nil }
        return s?.takeRetainedValue() as String?
    }

    static func defaultDevice(input: Bool) -> AudioObjectID? {
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        return value(system, selector, AudioObjectID(kAudioObjectUnknown)).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    /// 隠したデバイスも UID から見つかる。
    static func device(uid: String) -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice), cf = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<CFString>.size), &cf, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func uid(_ device: AudioObjectID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }
    static func tapUID(_ tap: AudioObjectID) -> String? { string(tap, kAudioTapPropertyUID) }
    static func sampleRate(_ device: AudioObjectID) -> Double? { value(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) }

    static func streamCount(_ device: AudioObjectID, input: Bool) -> Int {
        objects(device, kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput).count
    }

    static func isBuiltIn(_ device: AudioObjectID) -> Bool {
        value(device, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
    }

    static func builtInInput() -> AudioObjectID? {
        objects(system, kAudioHardwarePropertyDevices).first { isBuiltIn($0) && streamCount($0, input: true) > 0 }
    }

    /// 自プロセスの process object。
    static func processObject() -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject), pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func processObjects(bundleID: String) -> [AudioObjectID] {
        objects(system, kAudioHardwarePropertyProcessObjectList).filter { string($0, kAudioProcessPropertyBundleID) == bundleID }
    }

    static func isRunningSomewhere(_ device: AudioObjectID) -> Bool {
        value(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)).map { $0 != 0 } ?? false
    }

    /// 変化を queue の上で知らせる。返り値を呼ぶと登録を外す。
    static func listen(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, on queue: DispatchQueue,
                       _ handler: @escaping () -> Void) -> () -> Void {
        var a = address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(id, &a, queue, block)
        return {
            var a = address(selector)
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
        }
    }
}
