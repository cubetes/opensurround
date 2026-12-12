// Throwaway probe: process tap -> private aggregate -> IOProc. Not product code.
// Usage: swift probes/tap.swift [--seconds N] [--mute unmuted|muted|when] [--fallback] [--list]
//   --fallback  put the default output device in the aggregate as main sub-device
//   --list      only list leftover probe aggregates/taps in the HAL, then exit
import CoreAudio
import Foundation

nonisolated(unsafe) var stopFlag: Int32 = 0
let maxCB = 20000

struct Stats {
    var n = 0
    var frames = [UInt32](repeating: 0, count: maxCB)
    var host = [UInt64](repeating: 0, count: maxCB)
    var peak = [Float](repeating: 0, count: maxCB)
    var nbuf: UInt32 = 0
    var chans: UInt32 = 0
}

let ioProc: AudioDeviceIOProc = { _, _, inData, inTime, _, _, ctx in
    let s = ctx!.assumingMemoryBound(to: Stats.self)
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
    guard s.pointee.n < maxCB, let b = list.first, let p = b.mData?.assumingMemoryBound(to: Float.self) else { return 0 }
    let count = Int(b.mDataByteSize) / 4
    var pk: Float = 0
    for i in 0..<count { let v = abs(p[i]); if v > pk { pk = v } }
    let i = s.pointee.n
    s.pointee.nbuf = UInt32(list.count)
    s.pointee.chans = b.mNumberChannels
    s.pointee.frames[i] = UInt32(count) / max(b.mNumberChannels, 1)
    s.pointee.host[i] = inTime.pointee.mHostTime
    s.pointee.peak[i] = pk
    s.pointee.n = i + 1
    return 0
}

func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ zero: T) -> T? {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = zero; var sz = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &sz, &v) == noErr ? v : nil
}
func idList(_ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &ids)
    return ids
}
func listProbeObjects() {
    let devs = idList(kAudioHardwarePropertyDevices)
    var found = 0
    for d in devs {
        if let n: CFString = getProp(d, kAudioObjectPropertyName, "" as CFString), (n as String).hasPrefix("tapprobe") { print("ORPHAN aggregate: \(n) id=\(d)"); found += 1 }
    }
    let taps = idList(kAudioHardwarePropertyTapList)
    print("devices=\(devs.count) taps listed=\(taps.count) probe aggregates=\(found)")
}

var seconds = 10.0, mute = CATapMuteBehavior.mutedWhenTapped, fallback = false
var args = Array(CommandLine.arguments.dropFirst())
while let a = args.first { args.removeFirst()
    switch a {
    case "--seconds": seconds = Double(args.removeFirst()) ?? 10
    case "--mute": let m = args.removeFirst(); mute = m == "unmuted" ? .unmuted : m == "muted" ? .muted : .mutedWhenTapped
    case "--fallback": fallback = true
    case "--list": listProbeObjects(); exit(0)
    default: print("unknown arg \(a)"); exit(2) }
}

var tapID = AudioObjectID(kAudioObjectUnknown), aggID = AudioObjectID(kAudioObjectUnknown)
var procID: AudioDeviceIOProcID?
let stats = UnsafeMutablePointer<Stats>.allocate(capacity: 1); stats.initialize(to: Stats())

func cleanup() {
    if aggID != 0, let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p); procID = nil; print("cleanup: IOProc stopped+destroyed") }
    if aggID != 0 { print("cleanup: destroy aggregate -> \(AudioHardwareDestroyAggregateDevice(aggID))"); aggID = 0 }
    if tapID != 0 { print("cleanup: destroy tap -> \(AudioHardwareDestroyProcessTap(tapID))"); tapID = 0 }
}
for s in [SIGINT, SIGTERM] { signal(s) { _ in stopFlag = 1 } }

func fail(_ what: String, _ st: OSStatus) -> Never { print("FAIL \(what): \(st)"); cleanup(); exit(1) }

guard let me: AudioObjectID = {
    var pid = getpid(); var out = AudioObjectID(0); var sz = UInt32(4)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(4), &pid, &sz, &out) == noErr && out != 0 ? out : nil
}() else { print("FAIL: own PID has no process object (not yet an audio client; trying empty exclude list)"); exit(1) }
print("own process object: \(me)")

let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
desc.name = "tapprobe-tap"; desc.isPrivate = true; desc.muteBehavior = mute
print("tap created with muteBehavior=\(mute.rawValue) (0 unmuted,1 muted,2 mutedWhenTapped) private=true")
var st = AudioHardwareCreateProcessTap(desc, &tapID)
if st != noErr { fail("CreateProcessTap", st) }
print("tap id=\(tapID)")

if let f: AudioStreamBasicDescription = getProp(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription()) {
    let il = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
    print("tap format: rate=\(f.mSampleRate) channels=\(f.mChannelsPerFrame) bits=\(f.mBitsPerChannel) float=\((f.mFormatFlags & kAudioFormatFlagIsFloat) != 0) interleaved=\(il) bytesPerFrame=\(f.mBytesPerFrame)")
}

var defOut: String? = nil
if fallback, let d: AudioObjectID = getProp(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, 0),
   let u: CFString = getProp(d, kAudioDevicePropertyDeviceUID, "" as CFString) { defOut = u as String }
var aggDesc: [String: Any] = [
    kAudioAggregateDeviceNameKey: "tapprobe-agg",
    kAudioAggregateDeviceUIDKey: "tapprobe-agg-\(UUID().uuidString)",
    kAudioAggregateDeviceIsPrivateKey: true,
    kAudioAggregateDeviceTapAutoStartKey: true,
    kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
]
if let u = defOut {
    aggDesc[kAudioAggregateDeviceMainSubDeviceKey] = u
    aggDesc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: u]]
    print("aggregate shape: FALLBACK main sub-device = default output \(u)")
} else { print("aggregate shape: tap only") }
st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
if st != noErr { fail("CreateAggregateDevice", st) }
print("aggregate id=\(aggID)")

if let r: Float64 = getProp(aggID, kAudioDevicePropertyNominalSampleRate, 0) { print("aggregate nominal rate=\(r)") }
st = AudioDeviceCreateIOProcID(aggID, ioProc, stats, &procID)
if st != noErr { fail("CreateIOProcID", st) }
st = AudioDeviceStart(aggID, procID)
if st != noErr { fail("DeviceStart", st) }
print("started; running \(seconds) s (pid \(getpid()))")

let end = Date().addingTimeInterval(seconds)
while stopFlag == 0 && Date() < end { usleep(50_000) }
print(stopFlag != 0 ? "signal received, stopping early" : "time up")
cleanup()

// Report
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
let n = stats.pointee.n
print("callbacks=\(n) buffers/callback=\(stats.pointee.nbuf) channelsPerBuffer(interleaved if 2)=\(stats.pointee.chans)")
if n > 2 {
    let fr = (0..<n).map { stats.pointee.frames[$0] }
    print("frames/callback: min=\(fr.min()!) max=\(fr.max()!) typical=\(fr[n / 2])")
    var steps = [Double]()
    for i in 1..<n { steps.append(Double(stats.pointee.host[i] &- stats.pointee.host[i - 1]) * Double(tb.numer) / Double(tb.denom) / 1e6) }
    let s = steps.sorted()
    print(String(format: "ms between callbacks: median=%.3f min=%.3f max=%.3f", s[s.count / 2], s.first!, s.last!))
}
// peak per second of wall time
if n > 0 {
    let t0 = stats.pointee.host[0]; var buckets = [Float](repeating: 0, count: Int(seconds.rounded(.up)) + 1); var cnt = [Int](repeating: 0, count: buckets.count)
    for i in 0..<n { let sec = Int(Double(stats.pointee.host[i] - t0) * Double(tb.numer) / Double(tb.denom) / 1e9); if sec < buckets.count { buckets[sec] = max(buckets[sec], stats.pointee.peak[i]); cnt[sec] += 1 } }
    print("peak per second: " + buckets.enumerated().map { String(format: "%d:%.4f(%dcb)", $0.offset, $0.element, cnt[$0.offset]) }.joined(separator: " "))
    print(String(format: "overall peak=%.5f", stats.pointee.peak.prefix(n).max()!))
}
