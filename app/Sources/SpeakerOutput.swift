import CoreAudio
import Foundation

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

    init(engine: OpaquePointer, slot: UInt32) {
        self.engine = engine
        self.slot = slot
        stats.initialize(to: OutputStats())
    }

    deinit {
        scratch.deallocate()
        stats.deallocate()
    }
}

/// Output IOProc. Realtime: pointer work, one engine call, plain-field stores only.
private func outputProc(_: AudioObjectID, _: UnsafePointer<AudioTimeStamp>, _: UnsafePointer<AudioBufferList>,
                        _: UnsafePointer<AudioTimeStamp>, outData: UnsafeMutablePointer<AudioBufferList>,
                        outTime: UnsafePointer<AudioTimeStamp>, client: UnsafeMutableRawPointer?) -> OSStatus {
    let list = UnsafeMutableAudioBufferListPointer(outData)
    var channels = 0
    for b in 0..<list.count { channels += Int(list[b].mNumberChannels) }
    let frames = list.count > 0 ? Int(list[0].mDataByteSize) / (4 * max(Int(list[0].mNumberChannels), 1)) : 0

    guard let client, channels > 0, frames > 0, frames <= maxCallbackFrames,
          outTime.pointee.mFlags.contains(.hostTimeValid) else {
        for b in 0..<list.count { if let p = list[b].mData { memset(p, 0, Int(list[b].mDataByteSize)) } }
        return noErr
    }
    // Unretained: the owner holds a retain until the IOProc is stopped and destroyed.
    let ctx = Unmanaged<OutputContext>.fromOpaque(client).takeUnretainedValue()
    let s = ctx.scratch
    engine_render(ctx.engine, ctx.slot, s, frames, hostNanos(outTime.pointee.mHostTime))

    var peak = ctx.stats.pointee.peak
    for i in 0..<(frames * 2) {
        let v = abs(s[i])
        if v > peak { peak = v }
    }
    ctx.stats.pointee.peak = peak
    ctx.stats.pointee.callbacks += 1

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

    init(engine: OpaquePointer, device: AudioDevice) throws {
        try Self.checkFloatOutput(device)
        let id = engine_add_speaker(engine, device.sampleRate)
        guard id >= 0 else { throw device.sampleRate > 0 ? AudioError.tooManySpeakers : AudioError.deviceGone(device.name) }
        slot = UInt32(id)
        self.device = device
        self.engine = engine
        context = OutputContext(engine: engine, slot: slot)
    }

    deinit { stop() }

    func start() throws {
        guard !stopped, procID == nil else { return }
        let unmanaged = Unmanaged.passRetained(context)
        retained = unmanaged
        var status = AudioDeviceCreateIOProcID(device.id, outputProc, unmanaged.toOpaque(), &procID)
        guard status == noErr else { stop(); throw AudioError.osStatus(status, "Could not open \(device.name)") }
        status = AudioDeviceStart(device.id, procID)
        guard status == noErr else { stop(); throw AudioError.osStatus(status, "Could not start \(device.name)") }
    }

    /// Stops and destroys the IOProc, then frees the engine slot. Safe to call more than once.
    func stop() {
        guard !stopped else { return }
        stopped = true
        if let procID {
            AudioDeviceStop(device.id, procID)
            AudioDeviceDestroyIOProcID(device.id, procID)
            self.procID = nil
        }
        retained?.release()
        retained = nil
        engine_remove_speaker(engine, slot)
    }

    /// The callback writes Float32; refuse a device whose output streams take anything else.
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
                throw AudioError.osStatus(kAudioDeviceUnsupportedFormatError, "\(device.name) does not take 32-bit float audio")
            }
        }
    }
}
