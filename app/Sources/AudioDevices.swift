import CoreAudio
import Foundation

struct AudioDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let outputChannels: Int
    let inputChannels: Int
    let sampleRate: Double
    let transport: UInt32   // kAudioDeviceTransportType...; 0 = unknown
    let reportedLatencyMs: Double
    let inputLatencyMs: Double   // the same properties on the input scope

    var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    /// Bluetooth and AirPlay add delay; an unknown transport counts as wired.
    // lean: an aggregate device counts as wired, even when it wraps a Bluetooth one; look inside it if that ever misleads "wired only".
    var isWireless: Bool { isBluetooth || transport == kAudioDeviceTransportTypeAirPlay }
}

final class AudioDevices {
    var onChange: (() -> Void)?
    var onProcessesChange: (() -> Void)?   // an app started or stopped using audio

    private typealias Listener = (address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)
    private var systemListeners: [Listener] = []
    private var rateListeners: [AudioDeviceID: Listener] = [:]

    init() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            add(AudioObjectID(kAudioObjectSystemObject), selector) { [weak self] in self?.devicesChanged() }
        }
        add(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.onProcessesChange?() }
        watchRates()
    }

    deinit {
        for l in systemListeners { remove(AudioObjectID(kAudioObjectSystemObject), l) }
        for (id, l) in rateListeners { remove(id, l) }
    }

    func outputs() -> [AudioDevice] { all().filter { $0.outputChannels > 0 } }
    func inputs() -> [AudioDevice] { all().filter { $0.inputChannels > 0 && !$0.isBluetooth } }

    // MARK: listeners

    private func devicesChanged() {
        watchRates()
        onChange?()
    }

    /// Keep one nominal-rate listener per current device.
    private func watchRates() {
        let ids = Set(deviceIDs())
        for (id, l) in rateListeners where !ids.contains(id) {
            remove(id, l)
            rateListeners[id] = nil
        }
        for id in ids where rateListeners[id] == nil {
            rateListeners[id] = add(id, kAudioDevicePropertyNominalSampleRate) { [weak self] in self?.onChange?() }
        }
    }

    @discardableResult
    private func add(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fire: @escaping () -> Void) -> Listener {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in fire() }
        AudioObjectAddPropertyListenerBlock(object, &address, .main, block)
        let l = (address: address, block: block)
        if object == AudioObjectID(kAudioObjectSystemObject) { systemListeners.append(l) }
        return l
    }

    private func remove(_ object: AudioObjectID, _ l: Listener) {
        var address = l.address
        AudioObjectRemovePropertyListenerBlock(object, &address, .main, l.block)
    }

    // MARK: reading devices

    private func all() -> [AudioDevice] { deviceIDs().compactMap(device) }

    private func deviceIDs() -> [AudioDeviceID] {
        var address = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(sys, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private func device(_ id: AudioDeviceID) -> AudioDevice? {
        let transport: UInt32 = get(id, kAudioDevicePropertyTransportType) ?? 0
        if transport == kAudioDeviceTransportTypeAggregate, isPrivateAggregate(id) { return nil }
        guard let uid = string(id, kAudioDevicePropertyDeviceUID),
              let name = string(id, kAudioObjectPropertyName) else { return nil }
        let rate: Double = get(id, kAudioDevicePropertyNominalSampleRate) ?? 0
        return AudioDevice(
            id: id, uid: uid, name: name,
            outputChannels: channels(id, kAudioObjectPropertyScopeOutput),
            inputChannels: channels(id, kAudioObjectPropertyScopeInput),
            sampleRate: rate,
            transport: transport,
            reportedLatencyMs: latencyMs(id, rate, kAudioObjectPropertyScopeOutput),
            inputLatencyMs: latencyMs(id, rate, kAudioObjectPropertyScopeInput))
    }

    private func isPrivateAggregate(_ id: AudioDeviceID) -> Bool {
        var address = addr(kAudioAggregateDevicePropertyComposition)
        var dict: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &dict) == noErr,
              let d = dict?.takeRetainedValue() as? [String: Any] else { return false }
        return (d[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue ?? false
    }

    /// Device latency + safety offset + first stream's latency on `scope`, in ms.
    private func latencyMs(_ id: AudioDeviceID, _ rate: Double, _ scope: AudioObjectPropertyScope) -> Double {
        guard rate > 0 else { return 0 }
        let device: UInt32 = get(id, kAudioDevicePropertyLatency, scope) ?? 0
        let safety: UInt32 = get(id, kAudioDevicePropertySafetyOffset, scope) ?? 0
        var stream: UInt32 = 0
        var address = addr(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size >= 4 {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &streams) == noErr, let first = streams.first {
                stream = get(first, kAudioStreamPropertyLatency) ?? 0
            }
        }
        return (Double(device) + Double(safety) + Double(stream)) / rate * 1000   // as Double: a UInt32 sum of absurd values would trap
    }

    private func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var address = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func addr(_ selector: AudioObjectPropertySelector,
                      _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var address = addr(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }

    private func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = addr(selector)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &cf) == noErr else { return nil }
        return cf?.takeRetainedValue() as String?
    }
}
