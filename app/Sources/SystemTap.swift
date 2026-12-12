import CoreAudio
import Foundation
import Synchronization

enum AudioError: LocalizedError {
    case deviceGone(String), tooManySpeakers, osStatus(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case .deviceGone(let name): "\(name) is not available."
        case .tooManySpeakers: "Surround can play on at most 8 speakers."
        case .osStatus(let status, let what): "\(what) (error \(status))."
        }
    }
}

/// Largest block either callback handles; bigger blocks are skipped (output gets silence).
// lean: 8,192-frame cap; raise it if a device ever asks for bigger IO buffers (none does at default settings).
let maxCallbackFrames = 8192

/// Reads one fixed-size Core Audio property. Control thread only.
func audioProperty<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                       as _: T.Type = T.self) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { value.deallocate() }
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
    return value.pointee
}

/// Plain fields written only by the capture callback; read them after `stop()`.
struct CaptureStats {
    var blocks = 0
    var steps = 0                      // block-to-block steps measured (gaps of 0.5 s or more are pauses, not counted)
    var minStepErrorNs = 0.0, maxStepErrorNs = 0.0, sumStepErrorNs = 0.0, sumSqStepErrorNs = 0.0
    var peak: Float = 0
    var lastHostNs: UInt64 = 0
    var lastFrames = 0
}

final class CaptureContext {
    let engine: OpaquePointer
    let nsPerFrame: Double
    let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxCallbackFrames * 2)
    let stats = UnsafeMutablePointer<CaptureStats>.allocate(capacity: 1)
    let lastSoundNs = Atomic<UInt64>(0)   // host ns of the last block with a non-zero sample; 0 = never

    init(engine: OpaquePointer, rate: Double) {
        self.engine = engine
        nsPerFrame = 1e9 / rate
        stats.initialize(to: CaptureStats())
    }

    deinit {
        scratch.deallocate()
        stats.deallocate()
    }
}

/// Capture IOProc. Realtime: pointer work, one engine call, plain-field and atomic stores only.
private func captureProc(_: AudioObjectID, _: UnsafePointer<AudioTimeStamp>, inData: UnsafePointer<AudioBufferList>,
                         inTime: UnsafePointer<AudioTimeStamp>, _: UnsafeMutablePointer<AudioBufferList>,
                         _: UnsafePointer<AudioTimeStamp>, client: UnsafeMutableRawPointer?) -> OSStatus {
    guard let client, inTime.pointee.mFlags.contains(.hostTimeValid) else { return noErr }
    // Unretained: the owner holds a retain until the IOProc is stopped and destroyed.
    let ctx = Unmanaged<CaptureContext>.fromOpaque(client).takeUnretainedValue()
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))

    let stereo: UnsafePointer<Float>
    let frames: Int
    if list.count == 1, list[0].mNumberChannels == 2, let p = list[0].mData {
        frames = Int(list[0].mDataByteSize) / 8
        stereo = UnsafePointer(p.assumingMemoryBound(to: Float.self))
    } else if list.count == 2, list[0].mNumberChannels == 1, list[1].mNumberChannels == 1,
              let l = list[0].mData?.assumingMemoryBound(to: Float.self),
              let r = list[1].mData?.assumingMemoryBound(to: Float.self) {
        frames = Int(min(list[0].mDataByteSize, list[1].mDataByteSize)) / 4
        guard frames <= maxCallbackFrames else { return noErr }
        let s = ctx.scratch
        for i in 0..<frames {
            s[2 * i] = l[i]
            s[2 * i + 1] = r[i]
        }
        stereo = UnsafePointer(s)
    } else {
        return noErr   // lean: other layouts are skipped; the tap is created stereo, so only add one if a tap reports it.
    }
    guard frames > 0 else { return noErr }

    let ns = hostNanos(inTime.pointee.mHostTime)
    engine_push_stereo(ctx.engine, stereo, frames, ns)

    var peak: Float = 0
    for i in 0..<(frames * 2) {
        let v = abs(stereo[i])
        if v > peak { peak = v }
    }
    if peak > 0 { ctx.lastSoundNs.store(ns, ordering: .relaxed) }

    let st = ctx.stats
    if st.pointee.blocks > 0, ns > st.pointee.lastHostNs, ns - st.pointee.lastHostNs < 500_000_000 {
        let error = Double(ns - st.pointee.lastHostNs) - Double(st.pointee.lastFrames) * ctx.nsPerFrame
        if st.pointee.steps == 0 {
            st.pointee.minStepErrorNs = error
            st.pointee.maxStepErrorNs = error
        } else {
            if error < st.pointee.minStepErrorNs { st.pointee.minStepErrorNs = error }
            if error > st.pointee.maxStepErrorNs { st.pointee.maxStepErrorNs = error }
        }
        st.pointee.sumStepErrorNs += error
        st.pointee.sumSqStepErrorNs += error * error
        st.pointee.steps += 1
    }
    st.pointee.blocks += 1
    st.pointee.lastHostNs = ns
    st.pointee.lastFrames = frames
    if peak > st.pointee.peak { st.pointee.peak = peak }
    return noErr
}

/// The Mac's whole output mix (minus this app) through a private tap read by a private tap-only aggregate.
// @unchecked Sendable: all methods run on one control thread; the callback touches only `CaptureContext`.
final class SystemTap: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var retained: Unmanaged<CaptureContext>?
    private(set) var context: CaptureContext?
    private var startNs: UInt64 = 0

    /// Creates the tap and its aggregate; nothing runs until `start`.
    init() throws {
        do { try create() } catch { stop(); throw error }
    }

    deinit { stop() }

    /// The aggregate's current rate, which is the rate blocks arrive at.
    var sampleRate: Double { audioProperty(aggregateID, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 0 }

    /// Whether any non-zero sample has arrived since `start`.
    var heardSound: Bool { (context?.lastSoundNs.load(ordering: .relaxed) ?? 0) != 0 }

    /// Time since the last non-zero sample, or since `start` if none yet. 0 before `start`.
    var secondsOfSilence: Double {
        guard let context else { return 0 }
        let last = context.lastSoundNs.load(ordering: .relaxed)
        let from = last != 0 ? last : startNs
        let now = hostNanos(mach_absolute_time())
        return now > from ? Double(now - from) / 1e9 : 0
    }

    func start(engine: OpaquePointer) throws {
        guard procID == nil, aggregateID != kAudioObjectUnknown else { return }
        let ctx = CaptureContext(engine: engine, rate: sampleRate)
        context = ctx
        let unmanaged = Unmanaged.passRetained(ctx)
        retained = unmanaged
        startNs = hostNanos(mach_absolute_time())
        var status = AudioDeviceCreateIOProcID(aggregateID, captureProc, unmanaged.toOpaque(), &procID)
        guard status == noErr else { stop(); throw AudioError.osStatus(status, "Could not start capture") }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { stop(); throw AudioError.osStatus(status, "Could not start capture") }
    }

    /// Stops and destroys the IOProc, then the aggregate, then the tap. Safe to call more than once.
    func stop() {
        if let procID {
            let stopStatus = AudioDeviceStop(aggregateID, procID)
            let destroyStatus = AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
            // lean: a failed stop/destroy leaks the context, as the IOProc may live on, and engine_free still runs;
            // a surviving callback would use a freed engine. Revisit if such failures are ever seen.
            if stopStatus != noErr || destroyStatus != noErr { retained = nil }
        }
        retained?.release()
        retained = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func create() throws {
        // Exclude our own process, or our speaker output would be captured again.
        var pid = getpid()
        var me = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        guard status == noErr, me != kAudioObjectUnknown else {
            throw AudioError.osStatus(status, "Could not find Surround's own audio process")
        }

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        description.name = "Surround capture"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw AudioError.osStatus(status, "Could not create the system audio tap") }

        guard let format = audioProperty(tapID, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self),
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
              format.mChannelsPerFrame == 2 else {
            throw AudioError.osStatus(kAudioHardwareUnsupportedOperationError, "The system audio tap has an unexpected format")
        }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Surround capture",
            kAudioAggregateDeviceUIDKey: "local.surround.capture-\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw AudioError.osStatus(status, "Could not create the capture device") }
        guard sampleRate > 0 else {
            throw AudioError.osStatus(kAudioHardwareUnknownPropertyError, "Could not read the capture rate")
        }
    }
}
