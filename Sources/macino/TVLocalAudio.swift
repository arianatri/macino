import CoreAudio
import Foundation

/// Temporarily silences the Mac's current output while ScreenCaptureKit
/// continues to capture the system mix. Restore the exact previous values.
@MainActor
final class TVLocalAudio {
    static let shared = TVLocalAudio()
    private struct Setting: Codable {
        let device: UInt32
        let uid: String
        let selector: UInt32
        let element: UInt32
        let value: Float32
    }
    private let recoveryKey = "tvLocalAudioRecovery"
    private var settings: [Setting] = []
    private var monitor: Timer?

    private func address(_ selector: UInt32, _ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: element)
    }
    private func outputDevice() -> AudioDeviceID? {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil,
                                         &size, &device) == noErr, device != 0 else { return nil }
        return device
    }
    private func deviceUID(_ device: UInt32) -> String? {
        var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &uid) == noErr else { return nil }
        return uid.map { $0.takeRetainedValue() as String }
    }
    private func deviceWithUID(_ uid: String) -> UInt32? {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !devices.isEmpty, AudioObjectGetPropertyData(system, &property, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { deviceUID($0) == uid }
    }
    private func read(_ device: UInt32, _ selector: UInt32, _ element: UInt32) -> Float32? {
        var property = address(selector, element)
        guard AudioObjectHasProperty(device, &property) else { return nil }
        if selector == kAudioDevicePropertyMute {
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return nil }
            return Float32(value)
        }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    private func writable(_ device: UInt32, _ selector: UInt32, _ element: UInt32) -> Bool {
        var property = address(selector, element)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &property) &&
            AudioObjectIsPropertySettable(device, &property, &settable) == noErr && settable.boolValue
    }
    private func write(_ setting: Setting, silent: Bool) -> Bool {
        var property = address(setting.selector, setting.element)
        if setting.selector == kAudioDevicePropertyMute {
            var value: UInt32 = silent ? 1 : UInt32(setting.value)
            return AudioObjectSetPropertyData(setting.device, &property, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &value) == noErr
        }
        var value: Float32 = silent ? 0 : setting.value
        return AudioObjectSetPropertyData(setting.device, &property, 0, nil,
            UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
    private func save(_ values: [Setting]) {
        if values.isEmpty { UserDefaults.standard.removeObject(forKey: recoveryKey) }
        else if let data = try? JSONEncoder().encode(values) { UserDefaults.standard.set(data, forKey: recoveryKey) }
    }
    /// Also called at launch to recover from an interrupted session.
    func restore() {
        monitor?.invalidate(); monitor = nil
        let saved = settings.isEmpty
            ? (UserDefaults.standard.data(forKey: recoveryKey).flatMap { try? JSONDecoder().decode([Setting].self, from: $0) } ?? [])
            : settings
        var remaining: [Setting] = []
        for original in saved {
            // AudioObjectIDs can be reused after a reboot or device reconnect.
            guard let device = deviceWithUID(original.uid) else { remaining.append(original); continue }
            let setting = Setting(device: device, uid: original.uid, selector: original.selector,
                                  element: original.element, value: original.value)
            guard let current = read(setting.device, setting.selector, setting.element) else { remaining.append(setting); continue }
            let muted: Float32 = setting.selector == kAudioDevicePropertyMute ? 1 : 0
            // Respect changes the user made while sharing.
            if current == muted && !write(setting, silent: false) { remaining.append(setting) }
        }
        settings = remaining
        save(remaining)
    }
    @discardableResult
    func silence() -> Bool {
        if monitor != nil { return true }
        if !settings.isEmpty { restore() }
        guard settings.isEmpty else { return false }
        guard let device = outputDevice(), let uid = deviceUID(device) else { return false }
        var candidates: [Setting] = []
        // Prefer a device mute, then a master volume, then per-channel volume.
        for selector in [kAudioDevicePropertyMute, kAudioDevicePropertyVolumeScalar] {
            for element in UInt32(0)...UInt32(32) {
                if element > 0 && selector == kAudioDevicePropertyMute { break }
                if writable(device, selector, element), let value = read(device, selector, element) {
                    candidates.append(Setting(device: device, uid: uid, selector: selector, element: element, value: value))
                    if element == kAudioObjectPropertyElementMain { break }
                }
            }
            if !candidates.isEmpty { break }
        }
        guard !candidates.isEmpty else { return false }
        // Record recovery before changing the device.
        save(candidates)
        for setting in candidates {
            if !write(setting, silent: true) {
                settings = candidates
                restore()
                return false
            }
        }
        settings = candidates
        monitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let first = self.settings.first, self.outputDevice() != first.device else { return }
                self.restore()
                _ = self.silence()
            }
        }
        return true
    }
}
