import CoreAudio
import Foundation
import Synchronization

/// Plain fields written only by the output callback; read them after `stop()`.
struct OutputStats {
    var callbacks = 0
    var peak: Float = 0
}

final class OutputContext {
    let engine: OpaquePointer
    let slot: UInt32
    let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxCallbackFrames * 2)
    let stats = UnsafeMutablePointer<OutputStats>.allocate(capacity: 1)
    // lean: 64 one-second peaks for the headless file check; grow it if a check ever needs more than a minute.
    let peakSeconds = 64
    let secondPeaks: UnsafeMutablePointer<Float>   // written only by the callback; read after `stop()`
    let peakOriginNs = Atomic<UInt64>(0)            // output host time of second 0; 0 = not tracking
    let level = Atomic<UInt32>(0)                   // bit pattern of the latest block's own peak, for the live meters
    let nsPerFrame: Double

    init(engine: OpaquePointer, slot: UInt32, rate: Double) {
        self.engine = engine
        self.slot = slot
        nsPerFrame = rate > 0 ? 1e9 / rate : 0
        stats.initialize(to: OutputStats())
        secondPeaks = .allocate(capacity: peakSeconds)
        secondPeaks.initialize(repeating: 0, count: peakSeconds)
    }

    /// The latest block's peak (0...1+); the model polls it for the meters.
    var lastBlockPeak: Float { Float(bitPattern: level.load(ordering: .relaxed)) }

    deinit {
        scratch.deallocate()
        stats.deallocate()
        secondPeaks.deallocate()
    }
}

/// Output IOProc. Realtime: pointer work, one engine call, plain-field stores and one atomic load and one atomic store only.
private func outputProc(_: AudioObjectID, _: UnsafePointer<AudioTimeStamp>, _: UnsafePointer<AudioBufferList>,
                        _: UnsafePointer<AudioTimeStamp>, outData: UnsafeMutablePointer<AudioBufferList>,
                        outTime: UnsafePointer<AudioTimeStamp>, client: UnsafeMutableRawPointer?) -> OSStatus {
    let list = audioBuffers(outData)
    var channels = 0
    for b in 0..<list.count { channels += Int(list[b].mNumberChannels) }
    let frames = list.count > 0 ? Int(list[0].mDataByteSize) / (4 * max(Int(list[0].mNumberChannels), 1)) : 0

    guard let client, channels > 0, frames > 0, frames <= maxCallbackFrames,
          outTime.pointee.mFlags.contains(.hostTimeValid) else {
        for b in 0..<list.count { if let p = list[b].mData { memset(p, 0, Int(list[b].mDataByteSize)) } }
        return noErr
    }
    // Guaranteed, not retained per call: the owner holds a retain until the IOProc is stopped and destroyed.
    return Unmanaged<OutputContext>.fromOpaque(client)._withUnsafeGuaranteedRef { ctx in
        let s = ctx.scratch
        let outNs = hostNanos(outTime.pointee.mHostTime)
        engine_render(ctx.engine, ctx.slot, s, frames, outNs)

        var peak: Float = 0
        for i in 0..<(frames * 2) {
            let v = abs(s[i])
            if v > peak { peak = v }
        }
        ctx.level.store(peak.bitPattern, ordering: .relaxed)
        if peak > ctx.stats.pointee.peak { ctx.stats.pointee.peak = peak }
        ctx.stats.pointee.callbacks += 1
        let origin = ctx.peakOriginNs.load(ordering: .relaxed)
        if origin != 0 {   // each frame into the second it plays in, so a block across a boundary does not blur two seconds
            let from = Double(Int64(bitPattern: outNs &- origin))
            for f in 0..<frames {
                let t = from + Double(f) * ctx.nsPerFrame
                guard t >= 0 else { continue }
                let second = Int(t / 1e9)
                guard second < ctx.peakSeconds else { break }
                let v = max(abs(s[2 * f]), abs(s[2 * f + 1]))
                if v > ctx.secondPeaks[second] { ctx.secondPeaks[second] = v }
            }
        }

        // Device channels in buffer order: 1 channel gets the average, else L, R, then zeros.
        var first = 0
        for b in 0..<list.count {
            let n = Int(list[b].mNumberChannels)
            defer { first += n }
            guard n > 0, let p = list[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let bufferFrames = Int(list[b].mDataByteSize) / (4 * n)
            let count = min(frames, bufferFrames)
            if count < bufferFrames { memset(p + count * n, 0, (bufferFrames - count) * n * 4) }
            for f in 0..<count {
                let l = s[2 * f], r = s[2 * f + 1]
                for k in 0..<n {
                    let c = first + k
                    p[f * n + k] = channels == 1 ? 0.5 * (l + r) : c == 0 ? l : c == 1 ? r : 0
                }
            }
        }
        return noErr
    }
}

/// One output device fed by one engine slot. One-shot: `stop()` frees the slot for good.
// @unchecked Sendable: all methods run on one control thread; the callback touches only `OutputContext`.
final class SpeakerOutput: @unchecked Sendable {
    let slot: UInt32
    let device: AudioDevice
    let context: OutputContext
    private let engine: OpaquePointer
    private var procID: AudioDeviceIOProcID?
    private var retained: Unmanaged<OutputContext>?
    private var stopped = false
    /// nil: the device has no input streams. false: turning them off for our IOProc failed, so they run.
    private(set) var inputDisabled: Bool?

    init(engine: OpaquePointer, device: AudioDevice) throws {
        try Self.checkFloatOutput(device)
        let id = engine_add_speaker(engine, device.sampleRate)
        guard id >= 0 else { throw device.sampleRate > 0 ? AudioError.tooManySpeakers : AudioError.deviceGone(device.name) }
        slot = UInt32(id)
        self.device = device
        self.engine = engine
        context = OutputContext(engine: engine, slot: slot, rate: device.sampleRate)
    }

    deinit { stop() }

    func start() throws {
        guard !stopped, procID == nil else { return }
        let unmanaged = Unmanaged.passRetained(context)
        retained = unmanaged
        var status = AudioDeviceCreateIOProcID(device.id, outputProc, unmanaged.toOpaque(), &procID)
        guard status == noErr, let procID else { stop(); throw AudioError.failed(status, AudioError.speakerStart(device.name)) }
        inputDisabled = disableInputs(procID)
        status = AudioDeviceStart(device.id, procID)
        guard status == noErr else { stop(); throw AudioError.failed(status, AudioError.speakerStart(device.name)) }
    }

    /// Stops and destroys the IOProc, then frees the engine slot. Safe to call more than once.
    func stop() {
        guard !stopped else { return }
        stopped = true
        if let procID {
            let stopStatus = AudioDeviceStop(device.id, procID)
            let destroyStatus = AudioDeviceDestroyIOProcID(device.id, procID)
            self.procID = nil
            // lean: a failed stop/destroy leaks the context, as the IOProc may live on, and engine_free still runs;
            // a surviving callback would use a freed engine. Revisit if such failures are ever seen.
            if stopStatus != noErr || destroyStatus != noErr { retained = nil }
        }
        retained?.release()
        retained = nil
        engine_remove_speaker(engine, slot)
    }

    /// Turns the device's input streams off for our IOProc, so an output never opens a microphone
    /// (on Bluetooth that would also switch to the call profile). Returns nil if there are no inputs.
    private func disableInputs(_ procID: AudioDeviceIOProcID) -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device.id, &address, 0, nil, &size) == noErr else { return false }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return nil }
        // AudioHardwareIOProcStreamUsage: void* mIOProc, UInt32 mNumberStreams, UInt32 mStreamIsOn[count].
        let isOnOffset = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let byteCount = isOnOffset + count * MemoryLayout<UInt32>.size
        let usage = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { usage.deallocate() }
        usage.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        usage.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<count { usage.storeBytes(of: 0, toByteOffset: isOnOffset + i * 4, as: UInt32.self) }
        address.mSelector = kAudioDevicePropertyIOProcStreamUsage
        return AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(byteCount), usage) == noErr
    }

    /// The callback writes Float32; refuse a device whose output streams take anything else.
    // lean: float-only devices; add integer conversion if a real speaker reports an integer virtual format.
    private static func checkFloatOutput(_ device: AudioDevice) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device.id, &address, 0, nil, &size) == noErr, size > 0 else {
            throw AudioError.deviceGone(device.name)
        }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &streams) == noErr else {
            throw AudioError.deviceGone(device.name)
        }
        for stream in streams {
            guard let f = audioProperty(stream, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self),
                  f.mFormatFlags & kAudioFormatFlagIsFloat != 0, f.mBitsPerChannel == 32 else {
                throw AudioError.failed(kAudioDeviceUnsupportedFormatError, AudioError.speakerFormat(device.name))
            }
        }
    }
}
