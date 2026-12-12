// Throwaway probe: can a Core Audio tap deliver discrete multichannel (5.1) audio? Not product code.
// Build: swiftc -O probes/tap51.swift -o <scratch>/tap51
// Usage (run from a scratch dir; the state file is written to the current directory):
//   tap51 --list                      devices, streams, layouts, defaults, leftovers of this probe
//   tap51 --baseline [--file F]       A + C: non-mixdown taps with the default output untouched
//   tap51 --aggregate-test [--file F] [--layout 51|quad|none] [--late-switch]
//                                     B + D: public test aggregate, made default for seconds, tapped, restored, destroyed
//   tap51 --restore                   put back the defaults recorded in ./tap51-original-defaults.txt, destroy leftovers
// Every playback is `afplay -v 0.05` and every tap is .mutedWhenTapped.
import CoreAudio
import Foundation

let sys = AudioObjectID(kAudioObjectSystemObject)
let stateFile = FileManager.default.currentDirectoryPath + "/tap51-original-defaults.txt"
let testUIDPrefix = "local.surround.test."
let testName = "Surround 5.1 Test"

// MARK: HAL helpers

func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func getProp<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ zero: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var a = addr(s, scope); var v = zero; var sz = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(o, &a, 0, nil, &sz, &v) == noErr ? v : nil
}
func getStr(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
    var a = addr(s); var v: Unmanaged<CFString>?; var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(o, &a, 0, nil, &sz, &v) == noErr, let r = v else { return "?" }
    return r.takeRetainedValue() as String
}
func ids(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var a = addr(s, scope); var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(o, &a, 0, nil, &sz) == noErr, sz > 0 else { return [] }
    var v = [AudioObjectID](repeating: 0, count: Int(sz) / 4)
    return AudioObjectGetPropertyData(o, &a, 0, nil, &sz, &v) == noErr ? v : []
}
func defaultDev(_ s: AudioObjectPropertySelector) -> AudioObjectID { getProp(sys, s, AudioObjectID(0)) ?? 0 }
func setDefault(_ s: AudioObjectPropertySelector, _ d: AudioObjectID) -> OSStatus {
    var a = addr(s); var v = d
    return AudioObjectSetPropertyData(sys, &a, 0, nil, 4, &v)
}
func devByUID(_ uid: String) -> AudioObjectID {
    var a = addr(kAudioHardwarePropertyTranslateUIDToDevice); var q = uid as CFString; var out = AudioObjectID(0); var sz = UInt32(4)
    _ = withUnsafeMutablePointer(to: &q) { AudioObjectGetPropertyData(sys, &a, UInt32(MemoryLayout<CFString>.size), $0, &sz, &out) }
    return out
}
func procObj(_ pid: pid_t) -> AudioObjectID {
    var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject); var p = pid; var out = AudioObjectID(0); var sz = UInt32(4)
    return AudioObjectGetPropertyData(sys, &a, 4, &p, &sz, &out) == noErr ? out : 0
}
func outStreams(_ d: AudioObjectID) -> [AudioStreamBasicDescription] {
    ids(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).compactMap { getProp($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()) }
}
func inStreams(_ d: AudioObjectID) -> [AudioStreamBasicDescription] {
    ids(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).compactMap { getProp($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()) }
}
func fourcc(_ v: UInt32) -> String { String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "\(v)" }
func fmt(_ f: AudioStreamBasicDescription) -> String {
    let il = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
    return "\(Int(f.mSampleRate)) Hz, \(f.mChannelsPerFrame) ch, \(f.mBitsPerChannel)-bit \((f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "float" : "int") \(il ? "interleaved" : "non-interleaved")"
}
let labelNames: [UInt32: String] = [0: "unused", 1: "L", 2: "R", 3: "C", 4: "LFE", 5: "Ls", 6: "Rs", 33: "Rls", 34: "Rrs", 0xFFFF_FFFF: "unknown"]
func layoutString(_ raw: UnsafeMutableRawPointer) -> String {
    let l = raw.assumingMemoryBound(to: AudioChannelLayout.self).pointee
    let off = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!
    let d = UnsafeBufferPointer(start: (raw + off).assumingMemoryBound(to: AudioChannelDescription.self), count: Int(l.mNumberChannelDescriptions))
    let labels = d.map { labelNames[$0.mChannelLabel] ?? ($0.mChannelLabel >> 16 == 1 ? "D\($0.mChannelLabel & 0xffff)" : "\($0.mChannelLabel)") }
    return "tag=0x\(String(l.mChannelLayoutTag, radix: 16)) [\(labels.joined(separator: " "))]"
}
func preferredLayout(_ d: AudioObjectID) -> String {
    var a = addr(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput); var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(d, &a, 0, nil, &sz) == noErr, sz > 0 else { return "none" }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 8); defer { raw.deallocate() }
    return AudioObjectGetPropertyData(d, &a, 0, nil, &sz, raw) == noErr ? layoutString(raw) : "read error"
}
func setPreferredLayout(_ d: AudioObjectID, labels: [AudioChannelLabel]?, tag: AudioChannelLayoutTag) -> OSStatus {
    let n = labels?.count ?? 0
    let size = MemoryLayout<AudioChannelLayout>.size + max(0, n - 1) * MemoryLayout<AudioChannelDescription>.stride
    let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8); defer { raw.deallocate() }
    raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    let l = raw.assumingMemoryBound(to: AudioChannelLayout.self)
    l.pointee.mChannelLayoutTag = labels == nil ? tag : kAudioChannelLayoutTag_UseChannelDescriptions
    l.pointee.mNumberChannelDescriptions = UInt32(n)
    let off = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!
    let dp = (raw + off).assumingMemoryBound(to: AudioChannelDescription.self)
    for (i, lab) in (labels ?? []).enumerated() { dp[i] = AudioChannelDescription(mChannelLabel: lab, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
    var a = addr(kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput)
    return AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(size), raw)
}
func settable(_ d: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> String {
    var a = addr(s, scope)
    guard AudioObjectHasProperty(d, &a) else { return "absent" }
    var b: DarwinBoolean = false
    return AudioObjectIsPropertySettable(d, &a, &b) == noErr ? (b.boolValue ? "settable" : "read-only") : "?"
}
func describe(_ d: AudioObjectID) -> String {
    let rate = getProp(d, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
    let tr = fourcc(getProp(d, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0)
    let o = outStreams(d)
    return "id=\(d) \"\(getStr(d, kAudioObjectPropertyName))\" uid=\(getStr(d, kAudioDevicePropertyDeviceUID)) transport=\(tr) rate=\(Int(rate)) outStreams=\(o.count) outCh=\(o.map { Int($0.mChannelsPerFrame) }) layout=\(o.isEmpty ? "-" : preferredLayout(d))"
}
func printDefaults(_ tag: String) {
    let o = defaultDev(kAudioHardwarePropertyDefaultOutputDevice), s = defaultDev(kAudioHardwarePropertyDefaultSystemOutputDevice)
    print("\(tag): defaultOutput=\(o) \"\(getStr(o, kAudioObjectPropertyName))\"  defaultSystemOutput=\(s) \"\(getStr(s, kAudioObjectPropertyName))\"")
}
func realOutputs() -> [AudioObjectID] {
    ids(sys, kAudioHardwarePropertyDevices).filter {
        !outStreams($0).isEmpty && getProp($0, kAudioDevicePropertyTransportType, UInt32(0)) != kAudioDeviceTransportTypeAggregate
    }
}

// MARK: state, cleanup, signals

nonisolated(unsafe) var origOut = AudioObjectID(0), origSys = AudioObjectID(0)
nonisolated(unsafe) var defaultChanged = false
nonisolated(unsafe) var publicAgg = AudioObjectID(0), privAgg = AudioObjectID(0)
nonisolated(unsafe) var procID: AudioDeviceIOProcID?
nonisolated(unsafe) var tapIDs: [AudioObjectID] = []
nonisolated(unsafe) var player: Process?
let cleanupLock = NSLock()

func restoreDefaults() {
    guard origOut != 0 else { return }
    if defaultDev(kAudioHardwarePropertyDefaultOutputDevice) != origOut { print("restore defaultOutput -> \(setDefault(kAudioHardwarePropertyDefaultOutputDevice, origOut))") }
    if defaultDev(kAudioHardwarePropertyDefaultSystemOutputDevice) != origSys { print("restore defaultSystemOutput -> \(setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, origSys))") }
    defaultChanged = false
}
func cleanup() {
    cleanupLock.lock(); defer { cleanupLock.unlock() }
    if let p = player, p.isRunning { kill(p.processIdentifier, SIGTERM); p.waitUntilExit(); print("cleanup: afplay pid \(p.processIdentifier) stopped") }
    player = nil
    if privAgg != 0, let p = procID { AudioDeviceStop(privAgg, p); AudioDeviceDestroyIOProcID(privAgg, p) }
    procID = nil
    if privAgg != 0 { print("cleanup: destroy private aggregate -> \(AudioHardwareDestroyAggregateDevice(privAgg))"); privAgg = 0 }
    for t in tapIDs { print("cleanup: destroy tap \(t) -> \(AudioHardwareDestroyProcessTap(t))") }
    tapIDs = []
    restoreDefaults() // before destroying the public device that may be default
    if publicAgg != 0 { print("cleanup: destroy \"\(testName)\" -> \(AudioHardwareDestroyAggregateDevice(publicAgg))"); publicAgg = 0 }
}
nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []
func installSignalHandlers() {
    for s in [SIGINT, SIGTERM, SIGHUP] {
        signal(s, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: s, queue: .global())
        src.setEventHandler { print("signal \(s): cleaning up"); cleanup(); printDefaults("after signal"); exit(128 + s) }
        src.resume(); signalSources.append(src)
    }
    atexit { cleanup() }
}
func fail(_ what: String, _ st: OSStatus) -> Never { print("FAIL \(what): \(st) (\(fourcc(UInt32(bitPattern: st))))"); cleanup(); printDefaults("after fail"); exit(1) }

// MARK: capture

let maxCB = 4000, maxCh = 16
nonisolated(unsafe) var cbCount: Int32 = 0, chTotal: Int32 = 0, bufTotal: Int32 = 0
let hostT = UnsafeMutablePointer<UInt64>.allocate(capacity: maxCB)
let peaks = UnsafeMutablePointer<Float>.allocate(capacity: maxCB * maxCh)

let ioProc: AudioDeviceIOProc = { _, _, inData, inTime, _, _, _ in
    let i = Int(cbCount); guard i < maxCB else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
    var ch = 0
    for b in list {
        let nc = Int(b.mNumberChannels)
        if nc > 0, let p = b.mData?.assumingMemoryBound(to: Float.self) {
            let frames = Int(b.mDataByteSize) / 4 / nc
            for c in 0..<nc where ch + c < maxCh {
                var pk: Float = 0
                for f in 0..<frames { pk = max(pk, abs(p[f * nc + c])) }
                peaks[i * maxCh + ch + c] = pk
            }
        }
        ch += nc
    }
    hostT[i] = inTime.pointee.mHostTime; chTotal = Int32(ch); bufTotal = Int32(list.count)
    cbCount = Int32(i + 1)
    return 0
}

func makeTap(_ d: CATapDescription, _ label: String) -> AudioObjectID? {
    d.name = "tap51-\(label)"; d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
    var t = AudioObjectID(0)
    let st = AudioHardwareCreateProcessTap(d, &t)
    print("tap \(label): mixdown=\(d.isMixdown) mono=\(d.isMono) exclusive=\(d.isExclusive) deviceUID=\(d.deviceUID ?? "nil") stream=\(d.stream.map { "\($0)" } ?? "nil") processes=\(d.processes) -> status \(st)\(st != noErr ? " (\(fourcc(UInt32(bitPattern: st))))" : "")")
    guard st == noErr, t != 0 else { print("   no tap object (id \(t))"); return nil }
    tapIDs.append(t)
    if let f = getProp(t, kAudioTapPropertyFormat, AudioStreamBasicDescription()) { print("   tap \(t) format: \(fmt(f))") } else { print("   tap \(t) format: unreadable") }
    return t
}

func startReader(_ taps: [CATapDescription]) {
    cbCount = 0
    let agg: [String: Any] = [
        kAudioAggregateDeviceNameKey: "tap51-reader",
        kAudioAggregateDeviceUIDKey: "tap51-reader-\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: taps.map { [kAudioSubTapUIDKey: $0.uuid.uuidString, kAudioSubTapDriftCompensationKey: true] },
    ]
    var st = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &privAgg)
    if st != noErr { fail("create private reader aggregate", st) }
    let ins = inStreams(privAgg)
    print("reader aggregate id=\(privAgg) taps=\(taps.count) inputStreams=\(ins.count) \(ins.map(fmt)) rate=\(getProp(privAgg, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0)")
    st = AudioDeviceCreateIOProcID(privAgg, ioProc, nil, &procID); if st != noErr { fail("CreateIOProcID", st) }
    st = AudioDeviceStart(privAgg, procID); if st != noErr { fail("AudioDeviceStart", st) }
}
func stopReader() {
    if let p = procID { AudioDeviceStop(privAgg, p); AudioDeviceDestroyIOProcID(privAgg, p); procID = nil }
    print("destroy reader aggregate -> \(AudioHardwareDestroyAggregateDevice(privAgg))"); privAgg = 0
    for t in tapIDs { print("destroy tap \(t) -> \(AudioHardwareDestroyProcessTap(t))") }
    tapIDs = []
}
func play(_ file: String) -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = ["-v", "0.05", file]
    do { try p.run() } catch { print("FAIL afplay: \(error)"); cleanup(); exit(1) }
    player = p; print("afplay -v 0.05 started, pid \(p.processIdentifier)")
    return p
}
func waitPlayer(_ extra: Double = 0.4) {
    while let p = player, p.isRunning { usleep(20_000) }
    usleep(UInt32(extra * 1e6)); player = nil
}

// Per-second peak table. origin: host time of t=0; nil means first callback with signal (onset).
func report(_ title: String, origin: UInt64?) {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
    let n = Int(cbCount), nc = min(Int(chTotal), maxCh)
    print("== \(title): callbacks=\(n) buffers=\(bufTotal) channels=\(chTotal)")
    guard n > 0, nc > 0 else { print("   no data"); return }
    let thr: Float = 0.001
    let onset = (0..<n).first { i in (0..<nc).contains { peaks[i * maxCh + $0] > thr } }
    guard let t0 = origin ?? onset.map({ hostT[$0] }) else { print("   all silent (max peak \((0..<n * maxCh).map { peaks[$0] }.max() ?? 0))"); return }
    print("   t=0 is \(origin == nil ? "signal onset" : "afplay launch"); peak per channel over the middle of each second (s+0.25 to s+0.75) to avoid edge smear")
    print("   sec | " + (1...nc).map { String(format: "  ch%-4d", $0) }.joined() + "| loudest")
    for s in 0..<7 {
        var row = [Float](repeating: 0, count: nc)
        for i in 0..<n where hostT[i] >= t0 {
            let t = Double(hostT[i] - t0) * Double(tb.numer) / Double(tb.denom) / 1e9
            if t >= Double(s) + 0.25 && t < Double(s) + 0.75 { for c in 0..<nc { row[c] = max(row[c], peaks[i * maxCh + c]) } }
        }
        let top = row.max() ?? 0
        print(String(format: "   %3d | ", s) + row.map { String(format: "%.4f  ", $0) }.joined() + "| " + (top > thr ? "ch\(row.firstIndex(of: top)! + 1)" : "-"))
    }
}

// MARK: modes

var file = "/private/tmp/claude-501/s/104049480562/scratchpad/exp/channel-id.caf"
var layoutMode = "51", lateSwitch = false, mode = ""
var args = Array(CommandLine.arguments.dropFirst())
while let a = args.first { args.removeFirst()
    switch a {
    case "--file": file = args.removeFirst()
    case "--layout": layoutMode = args.removeFirst()
    case "--late-switch": lateSwitch = true
    case "--list", "--baseline", "--aggregate-test", "--restore": mode = a
    default: print("unknown arg \(a)"); exit(2) }
}

func list() {
    printDefaults("defaults")
    for d in ids(sys, kAudioHardwarePropertyDevices) { print(describe(d)) }
    let mine = ids(sys, kAudioHardwarePropertyDevices).filter { getStr($0, kAudioDevicePropertyDeviceUID).hasPrefix(testUIDPrefix) || getStr($0, kAudioObjectPropertyName).hasPrefix("tap51") }
    print("aggregate devices present: " + ids(sys, kAudioHardwarePropertyDevices).filter { getProp($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeAggregate }.map { "\"\(getStr($0, kAudioObjectPropertyName))\"" }.joined(separator: ", "))
    print("leftovers of this probe: \(mine.count)  taps in HAL: \(ids(sys, kAudioHardwarePropertyTapList).count)")
    for d in realOutputs() where outStreams(d).reduce(0, { $0 + Int($1.mChannelsPerFrame) }) >= 6 { print("NOTE >=6-channel output (not used): \(describe(d))") }
}

func restoreFromFile() {
    guard let s = try? String(contentsOfFile: stateFile, encoding: .utf8) else { print("no state file at \(stateFile)"); return }
    for line in s.split(separator: "\n") {
        let f = line.split(separator: "\t").map(String.init); guard f.count >= 3 else { continue }
        let d = devByUID(f[2])
        let sel = f[0] == "defaultOutput" ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultSystemOutputDevice
        if d != 0 && defaultDev(sel) != d { print("set \(f[0]) -> \(f[3]) : \(setDefault(sel, d))") }
    }
    for d in ids(sys, kAudioHardwarePropertyDevices) where getStr(d, kAudioDevicePropertyDeviceUID).hasPrefix(testUIDPrefix) {
        print("destroy leftover \(getStr(d, kAudioDevicePropertyDeviceUID)) -> \(AudioHardwareDestroyAggregateDevice(d))")
    }
    printDefaults("after restore")
}

func recordOriginals() {
    origOut = defaultDev(kAudioHardwarePropertyDefaultOutputDevice); origSys = defaultDev(kAudioHardwarePropertyDefaultSystemOutputDevice)
    let txt = [("defaultOutput", origOut), ("defaultSystemOutput", origSys)].map { "\($0.0)\t\($0.1)\t\(getStr($0.1, kAudioDevicePropertyDeviceUID))\t\(getStr($0.1, kAudioObjectPropertyName))" }.joined(separator: "\n") + "\n"
    do { try txt.write(toFile: stateFile, atomically: true, encoding: .utf8) } catch { print("FAIL cannot write state file: \(error)"); exit(1) }
    print("recorded originals in \(stateFile):\n" + txt, terminator: "")
}

func baseline() {
    let me = procObj(getpid()); print("own process object: \(me)")
    let out = defaultDev(kAudioHardwarePropertyDefaultOutputDevice), uid = getStr(out, kAudioDevicePropertyDeviceUID)
    print("default output: \(describe(out))")
    // A: non-mixdown tap of the default device's stream 0, all processes except this one.
    let descA = CATapDescription(excludingProcesses: me != 0 ? [me] : [], deviceUID: uid, stream: 0)
    guard makeTap(descA, "A-device-stream0") != nil else { fail("A tap", -1) }
    startReader([descA]); _ = play(file); waitPlayer(); report("A: device-stream tap of default output, afplay 6-ch file", origin: nil); stopReader()

    // C: per-process taps of afplay (needs afplay's process object, so playback starts first).
    for variant in ["C1-stereo-mixdown", "C2-process+device-stream", "C3-process-nonmixdown"] {
        let p = play(file); let t0 = mach_absolute_time()
        var obj = AudioObjectID(0)
        for _ in 0..<100 where obj == 0 { obj = procObj(p.processIdentifier); if obj == 0 { usleep(10_000) } }
        print("\(variant): afplay process object \(obj)")
        if obj == 0 { waitPlayer(); continue }
        let d: CATapDescription
        switch variant {
        case "C1-stereo-mixdown": d = CATapDescription(stereoMixdownOfProcesses: [obj])
        case "C2-process+device-stream": d = CATapDescription(processes: [obj], deviceUID: uid, stream: 0)
        default: d = CATapDescription(stereoMixdownOfProcesses: [obj]); d.isMixdown = false
        }
        if makeTap(d, variant) != nil { startReader([d]); waitPlayer(); report("\(variant) (first ~0.1-0.3 s lost while the tap starts)", origin: t0); stopReader() } else { waitPlayer() }
    }
}
func stopTapsOnly() { for t in tapIDs { _ = AudioHardwareDestroyProcessTap(t) }; tapIDs = [] }

func aggregateTest() {
    defer { cleanup(); printDefaults("after aggregate-test") }
    recordOriginals()
    printDefaults("before")
    // Sub-devices: real outputs at the clock device's current rate, so no device's rate changes.
    let outs = realOutputs().filter { outStreams($0).reduce(0) { $0 + Int($1.mChannelsPerFrame) } <= 2 }
    guard let clock = outs.first(where: { getProp($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBuiltIn }) ?? outs.first else { fail("no output devices", -1) }
    let rate = getProp(clock, kAudioDevicePropertyNominalSampleRate, Float64(0))
    let subs = ([clock] + outs.filter { $0 != clock && getProp($0, kAudioDevicePropertyNominalSampleRate, Float64(0)) == rate }).prefix(3)
    let skipped = outs.filter { !subs.contains($0) }
    for d in subs { print("sub-device: \(describe(d))") }
    for d in skipped { print("skipped (rate differs, would be changed): \(describe(d))") }
    let subLayoutsBefore = subs.map(preferredLayout)
    let aggDesc: [String: Any] = [
        kAudioAggregateDeviceNameKey: testName,
        kAudioAggregateDeviceUIDKey: testUIDPrefix + UUID().uuidString,
        kAudioAggregateDeviceClockDeviceKey: getStr(clock, kAudioDevicePropertyDeviceUID),
        kAudioAggregateDeviceSubDeviceListKey: subs.map { [kAudioSubDeviceUIDKey: getStr($0, kAudioDevicePropertyDeviceUID), kAudioSubDeviceDriftCompensationKey: $0 == clock ? 0 : 1] },
    ] // no "stacked" key and not private: a plain public aggregate, channels concatenated
    var st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &publicAgg)
    if st != noErr { fail("create public aggregate", st) }
    for _ in 0..<100 where outStreams(publicAgg).isEmpty { usleep(20_000) }
    print("created: \(describe(publicAgg))")
    print("   output volume (main element): \(settable(publicAgg, kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)); mute: \(settable(publicAgg, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)); preferred layout: \(settable(publicAgg, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput))")
    let nch = outStreams(publicAgg).reduce(0) { $0 + Int($1.mChannelsPerFrame) }
    if layoutMode != "none" {
        let labels: [AudioChannelLabel] = layoutMode == "51" && nch >= 6 ? [1, 2, 3, 4, 5, 6] + Array(repeating: 0, count: nch - 6)
            : nch >= 4 ? [1, 2, 5, 6] + Array(repeating: 0, count: nch - 4) : [1, 2]
        let tag = labels.count == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Quadraphonic
        if labels.count == 6 || labels.count == 4 { print("set preferred layout by tag 0x\(String(tag, radix: 16)) -> \(setPreferredLayout(publicAgg, labels: nil, tag: tag))") }
        usleep(100_000)
        print("set preferred layout by descriptions \(labels.map { labelNames[$0] ?? "?" }) -> \(setPreferredLayout(publicAgg, labels: labels, tag: 0))")
        usleep(100_000)
        print("layout read back: \(preferredLayout(publicAgg))")
    }
    let uid = getStr(publicAgg, kAudioDevicePropertyDeviceUID), me = procObj(getpid())
    let nStreams = outStreams(publicAgg).count

    // Tap shape 1: one tap on stream 0 only; shape 2: one tap per output stream, all in one reader.
    for shape in nStreams > 1 ? [[0], Array(0..<nStreams)] : [[0]] {
        let descs = shape.map { CATapDescription(excludingProcesses: me != 0 ? [me] : [], deviceUID: uid, stream: UInt($0)) }
        guard zip(descs, shape).allSatisfy({ makeTap($0.0, "B-stream\($0.1)") != nil }) else { stopTapsOnly(); continue }
        var extra: CATapDescription?
        if lateSwitch, let d = Optional(CATapDescription(excludingProcesses: me != 0 ? [me] : [], deviceUID: getStr(origOut, kAudioDevicePropertyDeviceUID), stream: 0)), makeTap(d, "D-original-device") != nil { extra = d }
        startReader(descs + (extra.map { [$0] } ?? []))
        var t0: UInt64? = nil
        if lateSwitch { _ = play(file); t0 = mach_absolute_time(); usleep(1_500_000) }
        st = setDefault(kAudioHardwarePropertyDefaultOutputDevice, publicAgg); defaultChanged = true
        printDefaults("default switched (\(st))")
        if !lateSwitch { _ = play(file) }
        waitPlayer()
        restoreDefaults(); printDefaults("restored")
        report("B: \(descs.count) tap(s) on \"\(testName)\" streams \(shape)\(extra != nil ? " + 1 tap on original device (last 2 ch)" : "")", origin: t0)
        stopReader()
    }
    print("sub-device layouts unchanged: \(subLayoutsBefore == subs.map(preferredLayout))")
    print("sub-device rates now: \(subs.map { Int(getProp($0, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0) })")
}

switch mode {
case "--list": list()
case "--restore": restoreFromFile()
case "--baseline": installSignalHandlers(); baseline(); cleanup(); printDefaults("after baseline")
case "--aggregate-test": installSignalHandlers(); aggregateTest()
default: print("usage: tap51 --list | --baseline | --aggregate-test [--layout 51|quad|none] [--late-switch] | --restore  [--file F]"); exit(2)
}
