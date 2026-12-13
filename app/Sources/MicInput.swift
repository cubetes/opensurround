import AVFoundation
import CoreAudio
import Foundation

/// Plain fields written only by the microphone callback; read them after the IOProc is stopped.
struct MicState {
    var count = 0               // frames written to `buffer`
    var startHostNs: UInt64 = 0 // host time of frame 0
    var nextSampleTime = 0.0    // device sample time the next callback should start at
    var gaps = 0                // callbacks that did not follow on (a dropped cycle shifts every later index)
}

final class MicContext {
    let buffer: UnsafeMutablePointer<Float>
    let capacity: Int
    let state = UnsafeMutablePointer<MicState>.allocate(capacity: 1)

    init(capacity: Int) {
        self.capacity = capacity
        buffer = .allocate(capacity: capacity)
        state.initialize(to: MicState())
    }

    deinit {
        buffer.deallocate()
        state.deallocate()
    }
}

/// Microphone IOProc. Realtime: averages the channels into the preallocated buffer; plain-field stores only.
private func micProc(_: AudioObjectID, _: UnsafePointer<AudioTimeStamp>, inData: UnsafePointer<AudioBufferList>,
                     inTime: UnsafePointer<AudioTimeStamp>, _: UnsafeMutablePointer<AudioBufferList>,
                     _: UnsafePointer<AudioTimeStamp>, client: UnsafeMutableRawPointer?) -> OSStatus {
    guard let client else { return noErr }
    // Guaranteed, not retained per call: the owner holds a retain until the IOProc is stopped and destroyed.
    return Unmanaged<MicContext>.fromOpaque(client)._withUnsafeGuaranteedRef { ctx in
        let st = ctx.state
        let list = audioBuffers(inData)
        var channels = 0
        for b in 0..<list.count { channels += Int(list[b].mNumberChannels) }
        guard channels > 0 else { return noErr }
        let frames = Int(list[0].mDataByteSize) / (4 * max(Int(list[0].mNumberChannels), 1))
        let n = min(frames, ctx.capacity - st.pointee.count)   // a full buffer stops writing
        guard n > 0 else { return noErr }
        let time = inTime.pointee
        let sampleTimeValid = time.mFlags.contains(.sampleTimeValid)
        if st.pointee.count == 0 {
            guard time.mFlags.contains(.hostTimeValid), sampleTimeValid else { return noErr }
            st.pointee.startHostNs = hostNanos(time.mHostTime)
        } else if !sampleTimeValid || abs(time.mSampleTime - st.pointee.nextSampleTime) > 0.5 {
            st.pointee.gaps += 1
        }
        st.pointee.nextSampleTime = time.mSampleTime + Double(frames)
        let out = ctx.buffer + st.pointee.count
        for f in 0..<n { out[f] = 0 }
        for b in 0..<list.count {
            let c = Int(list[b].mNumberChannels)
            guard c > 0, let p = list[b].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = min(n, Int(list[b].mDataByteSize) / (4 * c))
            for f in 0..<count {
                for k in 0..<c { out[f] += p[f * c + k] }
            }
        }
        let scale = 1 / Float(channels)
        for f in 0..<n { out[f] *= scale }
        st.pointee.count += n
        return noErr
    }
}

/// Records one input device, mono. Never touches the default input, its rate or its volume.
// @unchecked Sendable: immutable; each `record` owns its own context and IOProc.
final class MicInput: @unchecked Sendable {
    let device: AudioDevice
    let sampleRate: Double

    init(device: AudioDevice) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        // lean: trusts the nominal rate; measure the real one against host time if a microphone's clock ever blurs the timing
        guard let rate = audioProperty(device.id, kAudioDevicePropertyNominalSampleRate, as: Float64.self), rate > 0,
              AudioObjectGetPropertyDataSize(device.id, &address, 0, nil, &size) == noErr, size > 0 else {
            throw AudioError.deviceGone(device.name)
        }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &streams) == noErr else {
            throw AudioError.deviceGone(device.name)
        }
        // lean: float-only, like SpeakerOutput; add integer conversion if a real microphone reports an integer format.
        for stream in streams {
            guard let f = audioProperty(stream, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self),
                  f.mFormatFlags & kAudioFormatFlagIsFloat != 0, f.mBitsPerChannel == 32 else {
                throw AudioError.failed(kAudioDeviceUnsupportedFormatError, AudioError.micFormat(device.name))
            }
        }
        self.device = device
        sampleRate = rate
    }

    /// Records for `seconds`, then always stops and destroys the IOProc. Cancellable.
    func record(seconds: Double) async throws -> (samples: [Float], startHostNs: UInt64) {
        let ctx = MicContext(capacity: max(1, Int((seconds * sampleRate).rounded(.up))))
        let retained = Unmanaged.passRetained(ctx)
        var procID: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcID(device.id, micProc, retained.toOpaque(), &procID)
        guard status == noErr, let procID else {
            retained.release()
            throw AudioError.failed(status, AudioError.micOpen(device.name))
        }
        status = AudioDeviceStart(device.id, procID)
        var failure: Error? = status == noErr ? nil : AudioError.failed(status, AudioError.micStart(device.name))
        if failure == nil {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { failure = error }
        }
        let stopStatus = AudioDeviceStop(device.id, procID)
        let destroyStatus = AudioDeviceDestroyIOProcID(device.id, procID)
        // lean: a failed stop/destroy leaks the context, as the IOProc may live on. Revisit if such failures are ever seen.
        guard stopStatus == noErr, destroyStatus == noErr else {
            throw failure ?? AudioError.failed(stopStatus != noErr ? stopStatus : destroyStatus, AudioError.micStop(device.name))
        }
        defer { retained.release() }
        if let failure { throw failure }
        let state = ctx.state.pointee
        let alive = audioProperty(device.id, kAudioDevicePropertyDeviceIsAlive, as: UInt32.self) ?? 0
        guard alive != 0 else { throw AudioError.deviceGone(device.name) }
        guard state.count > 0 else { throw CalibrationError.noUsableAudio }   // e.g. sample time never valid
        guard state.gaps == 0 else { throw CalibrationError.droppedAudio }
        return (Array(UnsafeBufferPointer(start: ctx.buffer, count: state.count)), state.startHostNs)
    }

    /// The built-in microphone, else the first input.
    static func builtIn(_ inputs: [AudioDevice]) -> AudioDevice? {
        inputs.first { audioProperty($0.id, kAudioDevicePropertyTransportType, as: UInt32.self) == kAudioDeviceTransportTypeBuiltIn }
            ?? inputs.first
    }

    /// Whether microphone access is granted; asks once when the user has not decided yet.
    static func allowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}
