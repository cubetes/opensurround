import CoreAudio
import Foundation
import Synchronization
import os

enum AudioError: LocalizedError {
    case deviceGone(String), tooManySpeakers, nothingPlaying, osStatus(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case .deviceGone(let name): return "\(name) isn’t connected."
        case .tooManySpeakers: return "OpenSurround can play on up to 8 speakers. Untick one to add another."
        case .nothingPlaying: return "None of the chosen apps is playing."
        case .osStatus(_, let what): return what
        }
    }

    /// An OS call failed: log the code once, here, and carry the user's text.
    static func failed(_ status: OSStatus, _ text: String) -> AudioError {
        Logger(subsystem: "local.surround", category: "audio").error("\(text, privacy: .public) (error \(status))")
        return .osStatus(status, text)
    }

    // Texts the user can read (design §6.5): plain words, the speaker's or microphone's name where there is one, a full stop.
    static let listenFailed = "OpenSurround couldn’t listen to your Mac’s sound. Try again."
    static let soundSettings = "OpenSurround can’t work with your Mac’s current sound settings. Try another output in System Settings › Sound, then try again."
    static func speakerStart(_ name: String) -> String { "\(name) couldn’t start. Try switching it off and on." }
    static func speakerFormat(_ name: String) -> String { "\(name) can’t play this way. Try another speaker." }
    static func micFormat(_ name: String) -> String { "\(name) can’t be used as a microphone. Try another one." }
    static func micOpen(_ name: String) -> String { "OpenSurround couldn’t open \(name). Try another microphone." }
    static func micStart(_ name: String) -> String { "\(name) couldn’t start. Try another microphone." }
    static func micStop(_ name: String) -> String { "\(name) didn’t stop cleanly. Try again." }
    /// Every text above and the fixed ones, for a test that checks their form.
    static func allTexts(name: String) -> [String] {
        [listenFailed, soundSettings, speakerStart(name), speakerFormat(name), micFormat(name), micOpen(name), micStart(name), micStop(name),
         AudioError.deviceGone(name).errorDescription!, AudioError.tooManySpeakers.errorDescription!, AudioError.nothingPlaying.errorDescription!]
    }
}

/// Largest block either callback handles; bigger blocks are skipped (output gets silence).
// lean: 8,192-frame cap; raise it if a device ever asks for bigger IO buffers (none does at default settings).
let maxCallbackFrames = 8192

/// An `AudioBufferList`'s buffers, read from its memory. Callbacks use this, not `UnsafeMutableAudioBufferListPointer`:
/// that overlay type is resilient, so each count and subscript is a call into the CoreAudio overlay (seen in the Release build).
@inline(__always) func audioBuffers(_ list: UnsafePointer<AudioBufferList>) -> UnsafeBufferPointer<AudioBuffer> {
    let first = UnsafeRawPointer(list) + MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
    return UnsafeBufferPointer(start: first.assumingMemoryBound(to: AudioBuffer.self), count: Int(list.pointee.mNumberBuffers))
}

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
    // Guaranteed, not retained per call: the owner holds a retain until the IOProc is stopped and destroyed.
    return Unmanaged<CaptureContext>.fromOpaque(client)._withUnsafeGuaranteedRef { ctx in
        let list = audioBuffers(inData)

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
}

/// One audio process object (an app, a helper or a daemon that has opened audio).
struct AudioProcess: Equatable, Sendable {
    let id: AudioObjectID
    let pid: pid_t
    let bundleID: String   // empty for command-line tools such as afplay
}

/// What a tap listens to. `waiting` = apps were chosen but none of them has an audio process: no tap exists.
enum CaptureScope: Equatable, Sendable {
    case everything, processes([AudioObjectID]), waiting
}

/// The Mac's output mix (minus this app), or only the chosen apps, through a private tap read by a private tap-only aggregate.
// @unchecked Sendable: all methods run on one control thread; the callback touches only `CaptureContext`.
final class SystemTap: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var retained: Unmanaged<CaptureContext>?
    private(set) var context: CaptureContext?
    private var startNs: UInt64 = 0
    /// What this tap was built for (the process list as read at creation).
    private(set) var scope = CaptureScope.everything

    /// Creates the tap and its aggregate; nothing runs until `start`. Empty `bundleIDs` = everything. Otherwise only
    /// the processes of those apps (see `matches`); throws `nothingPlaying` if there are none.
    init(bundleIDs: [String] = []) throws {
        do { try create(bundleIDs) } catch { stop(); throw error }
    }

    // MARK: choosing apps

    /// A process belongs to a chosen app when its bundle id is the chosen id or starts with it and a dot
    /// (helpers: "com.spotify.client.helper" for "com.spotify.client").
    nonisolated static func matches(_ bundleID: String, chosen: [String]) -> Bool {
        chosen.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    /// Process objects of the chosen apps, sorted; this app's own process never counts. Empty `chosen` = every process.
    nonisolated static func select(_ processes: [AudioProcess], chosen: [String], ownPID: pid_t) -> [AudioObjectID] {
        processes.filter { $0.pid != ownPID && (chosen.isEmpty || matches($0.bundleID, chosen: chosen)) }.map(\.id).sorted()
    }

    nonisolated static func scope(chosen: [String], processes: [AudioProcess], ownPID: pid_t) -> CaptureScope {
        if chosen.isEmpty { return .everything }
        let ids = select(processes, chosen: chosen, ownPID: ownPID)
        return ids.isEmpty ? .waiting : .processes(ids)
    }

    /// Rebuild only when what the tap listens to differs; other process-list changes keep it running.
    nonisolated static func shouldRebuild(current: CaptureScope?, wanted: CaptureScope) -> Bool { current != wanted }

    /// Bundle ids of the apps (not daemons) behind `bundleIDs`: each maps to its longest dotted prefix that `isApp`,
    /// so a helper counts as its app. Sorted, no repeats.
    nonisolated static func appIDs(of bundleIDs: [String], isApp: (String) -> Bool) -> [String] {
        var found = Set<String>()
        for id in bundleIDs {
            var parts = id.split(separator: ".", omittingEmptySubsequences: false)
            while !parts.isEmpty {
                let candidate = parts.joined(separator: ".")
                if isApp(candidate) { found.insert(candidate); break }
                parts.removeLast()
            }
        }
        return found.sorted()
    }

    /// Every audio process object now. Control thread only.
    static func audioProcesses() -> [AudioProcess] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard let pid = audioProperty(id, kAudioProcessPropertyPID, as: pid_t.self) else { return nil }
            var bundle: Unmanaged<CFString>?
            var bundleAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let ok = AudioObjectGetPropertyData(id, &bundleAddress, 0, nil, &bundleSize, &bundle) == noErr
            return AudioProcess(id: id, pid: pid, bundleID: ok ? (bundle?.takeRetainedValue() as String?) ?? "" : "")
        }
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
        guard status == noErr else { stop(); throw AudioError.failed(status, AudioError.listenFailed) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { stop(); throw AudioError.failed(status, AudioError.listenFailed) }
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

    private func create(_ bundleIDs: [String]) throws {
        let description: CATapDescription
        if bundleIDs.isEmpty {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [try ownProcessObject()])
            scope = .everything
        } else {
            let ids = Self.select(Self.audioProcesses(), chosen: bundleIDs, ownPID: getpid())
            guard !ids.isEmpty else { throw AudioError.nothingPlaying }
            description = CATapDescription(stereoMixdownOfProcesses: ids)
            scope = .processes(ids)
        }
        description.name = "Surround capture"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped   // only the tapped processes are silenced on the Mac's own output
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw AudioError.failed(status, AudioError.listenFailed) }

        guard let format = audioProperty(tapID, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self),
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
              format.mChannelsPerFrame == 2 else {
            throw AudioError.failed(kAudioHardwareUnsupportedOperationError, AudioError.soundSettings)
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
        guard status == noErr else { throw AudioError.failed(status, AudioError.listenFailed) }
        guard sampleRate > 0 else {
            throw AudioError.failed(kAudioHardwareUnknownPropertyError, AudioError.soundSettings)
        }
    }

    /// Our own audio process object: excluded from a global tap, or our speaker output would be captured again.
    private func ownProcessObject() throws -> AudioObjectID {
        var pid = getpid()
        var me = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        guard status == noErr, me != kAudioObjectUnknown else {
            throw AudioError.failed(status, AudioError.listenFailed)
        }
        return me
    }
}
