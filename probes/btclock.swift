// Throwaway probe (task 19): how Bluetooth outputs' IOProc timestamps behave, one or two at once. Not product code.
// SILENT: writes zeros only. Changes no device setting: reads properties, and creates/starts/stops its own IOProcs.
// If a device has input streams, its inputs are turned off FOR THIS IOPROC ONLY (IOProcStreamUsage), as the app
// does, so the speaker never switches to the call profile.
// Build: swiftc -O probes/btclock.swift -o <scratch>/btclock
// Usage: btclock --list
//        btclock --seconds N --out DIR [--only NAME_SUBSTRING]
import CoreAudio
import Foundation

nonisolated(unsafe) var stopFlag: Int32 = 0
let maxCB = 200_000

/// One callback: host now, output hostTime, output sampleTime, rateScalar, frames, inNow sampleTime, inNow hostTime.
struct Rec {
    var n = 0
    let now = UnsafeMutablePointer<UInt64>.allocate(capacity: maxCB)
    let host = UnsafeMutablePointer<UInt64>.allocate(capacity: maxCB)
    let sample = UnsafeMutablePointer<Double>.allocate(capacity: maxCB)
    let rate = UnsafeMutablePointer<Double>.allocate(capacity: maxCB)
    let frames = UnsafeMutablePointer<UInt32>.allocate(capacity: maxCB)
    let nowSample = UnsafeMutablePointer<Double>.allocate(capacity: maxCB)
    let nowHost = UnsafeMutablePointer<UInt64>.allocate(capacity: maxCB)
}

let ioProc: AudioDeviceIOProc = { _, inNow, _, _, outData, outTime, ctx in
    let t = mach_absolute_time()
    let list = UnsafeMutableAudioBufferListPointer(outData)
    var fr: UInt32 = 0
    for b in list {
        if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
        if fr == 0, b.mNumberChannels > 0 { fr = b.mDataByteSize / (4 * b.mNumberChannels) }
    }
    let r = ctx!.assumingMemoryBound(to: Rec.self)
    let i = r.pointee.n
    guard i < maxCB else { return 0 }
    r.pointee.now[i] = t
    r.pointee.host[i] = outTime.pointee.mHostTime
    r.pointee.sample[i] = outTime.pointee.mSampleTime
    r.pointee.rate[i] = outTime.pointee.mRateScalar
    r.pointee.frames[i] = fr
    r.pointee.nowSample[i] = inNow.pointee.mSampleTime
    r.pointee.nowHost[i] = inNow.pointee.mHostTime
    r.pointee.n = i + 1
    return 0
}

func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func get<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ zero: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var a = addr(s, scope); var v = zero; var sz = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(o, &a, 0, nil, &sz, &v) == noErr ? v : nil
}
func name(_ d: AudioObjectID) -> String {
    var a = addr(kAudioObjectPropertyName); var cf: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &cf) == noErr, let s = cf?.takeRetainedValue() else { return "?" }
    return s as String
}
func streams(_ d: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var a = addr(kAudioDevicePropertyStreams, scope); var sz: UInt32 = 0
    return AudioObjectGetPropertyDataSize(d, &a, 0, nil, &sz) == noErr ? Int(sz) / 4 : 0
}
func devices() -> [AudioObjectID] {
    var a = addr(kAudioHardwarePropertyDevices); var sz: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &sz) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
    AudioObjectGetPropertyData(sys, &a, 0, nil, &sz, &ids)
    return ids
}
func isBT(_ d: AudioObjectID) -> Bool {
    let t: UInt32 = get(d, kAudioDevicePropertyTransportType, 0) ?? 0
    return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
}

let args = CommandLine.arguments
func arg(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

if args.contains("--list") {
    for d in devices() where streams(d, kAudioObjectPropertyScopeOutput) > 0 {
        let t: UInt32 = get(d, kAudioDevicePropertyTransportType, 0) ?? 0
        let rate: Double = get(d, kAudioDevicePropertyNominalSampleRate, 0) ?? 0
        let busy: UInt32 = get(d, kAudioDevicePropertyDeviceIsRunningSomewhere, 0) ?? 9
        let buf: UInt32 = get(d, kAudioDevicePropertyBufferFrameSize, 0) ?? 0
        let lat: UInt32 = get(d, kAudioDevicePropertyLatency, 0, kAudioObjectPropertyScopeOutput) ?? 0
        let safety: UInt32 = get(d, kAudioDevicePropertySafetyOffset, 0, kAudioObjectPropertyScopeOutput) ?? 0
        print("\(d)\t\(name(d))\tBT=\(isBT(d))\ttransport=\(String(format: "%08x", t))\trate=\(rate)\tbuf=\(buf)\tlat=\(lat)\tsafety=\(safety)\tinStreams=\(streams(d, kAudioObjectPropertyScopeInput))\trunningSomewhere=\(busy)")
    }
    exit(0)
}

let seconds = Double(arg("--seconds") ?? "10") ?? 10
let outDir = arg("--out") ?? "."
let only = arg("--only")
let targets = devices().filter { isBT($0) && streams($0, kAudioObjectPropertyScopeOutput) > 0 && (only == nil || name($0).contains(only!)) }
guard !targets.isEmpty else { print("no Bluetooth output found"); exit(1) }

signal(SIGINT) { _ in stopFlag = 1 }
signal(SIGTERM) { _ in stopFlag = 1 }

var running: [(AudioObjectID, AudioDeviceIOProcID, UnsafeMutablePointer<Rec>)] = []
for d in targets {
    let rec = UnsafeMutablePointer<Rec>.allocate(capacity: 1)
    rec.initialize(to: Rec())
    var pid: AudioDeviceIOProcID?
    var st = AudioDeviceCreateIOProcID(d, ioProc, rec, &pid)
    guard st == noErr, let pid else { print("create failed \(st) on \(name(d))"); continue }
    let nIn = streams(d, kAudioObjectPropertyScopeInput)
    if nIn > 0 {
        // AudioHardwareIOProcStreamUsage: void* mIOProc, UInt32 mNumberStreams, UInt32 mStreamIsOn[n] -- this IOProc only.
        let off = MemoryLayout<UnsafeMutableRawPointer>.size + 4, bytes = off + nIn * 4
        let u = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 8)
        u.storeBytes(of: unsafeBitCast(pid, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        u.storeBytes(of: UInt32(nIn), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<nIn { u.storeBytes(of: UInt32(0), toByteOffset: off + i * 4, as: UInt32.self) }
        var a = addr(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let s = AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(bytes), u)
        u.deallocate()
        print("inputs off for our IOProc on \(name(d)): \(s)")
    }
    st = AudioDeviceStart(d, pid)
    print("start \(name(d)) (\(d)): \(st)")
    running.append((d, pid, rec))
}

let t0 = Date()
while stopFlag == 0 && Date().timeIntervalSince(t0) < seconds { usleep(100_000) }
for (d, pid, _) in running {
    print("stop \(name(d)): \(AudioDeviceStop(d, pid)) destroy: \(AudioDeviceDestroyIOProcID(d, pid))")
}

var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
let nsPerTick = Double(tb.numer) / Double(tb.denom)
let wall = ISO8601DateFormatter(); wall.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
// Map host ticks to wall clock for comparing with `log show`.
let hostNow = mach_absolute_time(), dateNow = Date()
for (d, _, rec) in running {
    let r = rec.pointee
    var csv = "# \(name(d)) rate=\(get(d, kAudioDevicePropertyNominalSampleRate, 0.0) ?? 0) nsPerTick=\(nsPerTick)\n"
    csv += "wall,now_ns,host_ns,sample,rate_scalar,frames,now_sample,now_host_ns\n"
    for i in 0..<r.n {
        let ns = { (t: UInt64) in Double(t) * nsPerTick }
        let w = dateNow.addingTimeInterval((ns(r.now[i]) - ns(hostNow)) / 1e9)
        csv += "\(wall.string(from: w)),\(Int64(ns(r.now[i]))),\(Int64(ns(r.host[i]))),\(r.sample[i]),\(r.rate[i]),\(r.frames[i]),\(r.nowSample[i]),\(Int64(ns(r.nowHost[i])))\n"
    }
    let file = "\(outDir)/btclock-\(name(d).replacingOccurrences(of: " ", with: "_")).csv"
    try? csv.write(toFile: file, atomically: true, encoding: .utf8)
    print("\(name(d)): \(r.n) callbacks -> \(file)")
}
