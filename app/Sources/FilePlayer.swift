import AVFoundation
import Foundation
import Synchronization

struct BedBlock { let stampNs: UInt64; let frames: Int }   // pure schedule element

enum FilePlayerError: Error { case noAudioTrack, unreadable(String), protected }

extension FilePlayerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: "This file has no sound."
        case .protected: "This file is copy-protected and cannot be played here."
        case .unreadable: "Surround could not open this file."
        }
    }
}

/// One file's sound into the engine: decoded by AVFoundation to Float32 at the engine's rate (6 channels in bed order
/// L R C LFE Ls Rs, or 2), pushed from its own feeder thread in 10 ms blocks stamped with scheduled host times,
/// like the calibrator's feeder. Pushes happen under `state`'s lock, so once `stop()` returns the engine is never touched again.
// @unchecked Sendable: `state` is behind a Mutex; the reader and decode buffer are used by init, then only the feeder thread.
final class FilePlayer: @unchecked Sendable {
    let channels: Int                              // 2 or 6 as delivered to the engine
    let sourceChannels: Int                        // what the file has (1, 2, 6, 8 …)
    let duration: Double
    let hasVideo: Bool

    /// Runs start this far after "now", as the calibrator's do.
    static let startLeadNs = 3 * Calibrator.second / 10
    /// A block is pushed once its stamp is less than this ahead of now: 150 ms of slack over the 100 ms minimum.
    static let pushAheadNs = startLeadNs - Calibrator.second / 20

    private let rate: Double
    private let blockFrames: Int
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var engine: OpaquePointer?
    private var decoded: [Float] = []   // interleaved; samples before `readPos` are already pushed
    private var readPos = 0

    private enum Mode { case idle, playing, paused, stopped }
    private struct State {
        var mode = Mode.idle
        var runStartNs: UInt64 = 0   // the current run's block 0 stamp
        var runFrame = 0             // file frame of the current run's block 0
        var runBlocks = 0            // blocks pushed in the current run
        var frames = 0               // file frames pushed so far
        var stalls = 0
        var failed = false
    }
    private let state = Mutex(State())

    /// Opens `url` for reading. Blocks while AVFoundation inspects the file: call it from the main thread or a plain
    /// thread, never from a Swift-concurrency pool thread (the inspection runs on that pool).
    init(url: URL, engineRate: Double) throws {
        let info = try Self.inspectBlocking(url)
        sourceChannels = info.sourceChannels
        duration = info.duration
        hasVideo = info.hasVideo
        channels = info.sourceChannels > 2 ? 6 : 2
        rate = engineRate
        blockFrames = Self.blockFrames(rate: engineRate)
        do { reader = try AVAssetReader(asset: info.asset) } catch { throw FilePlayerError.unreadable(error.localizedDescription) }
        // More than six channels (7.1) come folded to 5.1 by AVFoundation: back and side pairs to Ls/Rs at −3 dB each.
        output = AVAssetReaderTrackOutput(track: info.track, outputSettings: Self.outputSettings(channels: channels, rate: engineRate))
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw FilePlayerError.unreadable("the reader refused the output format") }
        reader.add(output)
        guard reader.startReading() else { throw FilePlayerError.unreadable(reader.error?.localizedDescription ?? "start failed") }
        decoded.reserveCapacity((2 * Int(engineRate) + 16_384) * channels)
    }

    deinit { reader.cancelReading() }

    /// Starts the feeder thread; `onEnd` runs on it once the whole file is pushed, or the reader failed (`failed`).
    func play(engine: OpaquePointer, startHostNs: UInt64, onEnd: @escaping @Sendable () -> Void) {
        let started = state.withLock { s in
            guard s.mode == .idle else { return false }
            (s.mode, s.runStartNs, s.runFrame, s.runBlocks) = (.playing, startHostNs, 0, 0)
            return true
        }
        guard started else { return }
        self.engine = engine
        let thread = Thread { [self] in feed(onEnd: onEnd) }
        thread.name = "Surround file feeder"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// No more blocks after the one in progress; the engine fades the bed out when the pushed sound runs out.
    func pause() { state.withLock { s in if s.mode == .playing { s.mode = .paused } } }

    /// A new run from where the pause left off, block 0 stamped `startHostNs`.
    // lean: no seek; add with reader.timeRange when wanted.
    func resume(startHostNs: UInt64) {
        state.withLock { s in
            guard s.mode == .paused else { return }
            (s.mode, s.runStartNs, s.runFrame, s.runBlocks) = (.playing, startHostNs, s.frames, 0)
        }
    }

    /// Ends playback for good. After it returns nothing more is pushed.
    func stop() { state.withLock { $0.mode = .stopped } }

    /// File position of the sound pushed so far (not yet heard: it is heard `pictureDelayMs` after its stamp).
    var positionSeconds: Double { Double(state.withLock { $0.frames }) / rate }

    /// The current run: block 0's stamp and its file position. Changes on resume and after a stall.
    var run: (startHostNs: UInt64, positionSeconds: Double) {
        let r = state.withLock { ($0.runStartNs, $0.runFrame) }
        return (r.0, Double(r.1) / rate)
    }

    var isPlaying: Bool { state.withLock { $0.mode == .playing } }
    var stalls: Int { state.withLock { $0.stalls } }
    /// The reader failed before the end of the file (corrupt data).
    var failed: Bool { state.withLock { $0.failed } }

    // MARK: feeder thread

    private enum Step { case pushed, wait, end, exit }

    private func feed(onEnd: @Sendable () -> Void) {
        var readerDone = false
        while true {
            let now = hostNanos(mach_absolute_time())
            let available = (decoded.count - readPos) / channels
            let step = state.withLock { s -> Step in
                guard s.mode != .stopped else { return .exit }
                guard s.mode == .playing else { return .wait }
                if readerDone && available == 0 {
                    s.mode = .stopped
                    return .end
                }
                guard available >= blockFrames || readerDone else { return .wait }
                let b = Self.block(s.runBlocks, startHostNs: s.runStartNs, rate: rate)
                guard Self.isDue(b, nowNs: now) else { return .wait }
                if now > Self.latestPushNs(b) {
                    // Late audio would play out of step: start a new run from here instead.
                    (s.runStartNs, s.runFrame, s.runBlocks) = (now + Self.startLeadNs, s.frames, 0)
                    s.stalls += 1
                    return .pushed
                }
                let n = min(b.frames, available)
                decoded.withUnsafeBufferPointer { p in
                    let block = p.baseAddress! + readPos
                    if channels == 6 { engine_push_bed(engine, block, n, b.stampNs) } else { engine_push_stereo(engine, block, n, b.stampNs) }
                }
                readPos += n * channels
                s.frames += n
                s.runBlocks += 1
                return .pushed
            }
            switch step {
            case .exit:
                reader.cancelReading()
                return
            case .end:
                onEnd()
                return
            case .pushed:
                continue
            case .wait:
                // Decode between pushes, one sample buffer at a time, keeping about a second ready.
                if !readerDone && available < Int(rate) {
                    readerDone = !decodeNext()
                    if readerDone && reader.status == .failed { state.withLock { $0.failed = true } }
                } else {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
    }

    /// Appends one decoded sample buffer; false at the end of the file or on a read failure.
    private func decodeNext() -> Bool {
        if readPos > Int(rate) / 2 * channels {   // drop pushed samples now and then, not on every block
            decoded.removeSubrange(0..<readPos)
            readPos = 0
        }
        guard let sample = output.copyNextSampleBuffer() else { return false }
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return true }
        let count = CMBlockBufferGetDataLength(data) / 4 / channels * channels
        let old = decoded.count
        decoded.append(contentsOf: repeatElement(0, count: count))
        let status = decoded.withUnsafeMutableBufferPointer {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress! + old)
        }
        if status != kCMBlockBufferNoErr { decoded.removeSubrange(old...) }
        return true
    }

    /// Test hook: the rest of the file as the engine would get it. Only before `play`.
    func decodeRest() -> [Float] {
        while decodeNext() {}
        return Array(decoded[readPos...])
    }

    // MARK: opening

    private static func outputSettings(channels: Int, rate: Double) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A : kAudioChannelLayoutTag_Stereo
        return [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channels,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)]
    }

    private struct Info: @unchecked Sendable {   // AVFoundation objects handed back once, then used by one thread
        let asset: AVURLAsset, track: AVAssetTrack, sourceChannels: Int, duration: Double, hasVideo: Bool
    }

    private final class Outcome: @unchecked Sendable { var result: Result<Info, Error>? }   // written before the signal, read after

    /// The interface's initialiser is synchronous; AVFoundation's loading is async only.
    private static func inspectBlocking(_ url: URL) throws -> Info {
        let outcome = Outcome(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do { outcome.result = .success(try await inspect(url)) } catch { outcome.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try outcome.result!.get()
    }

    private static func inspect(_ url: URL) async throws -> Info {
        let asset = AVURLAsset(url: url)
        let audio: [AVAssetTrack], video: [AVAssetTrack], readable: Bool, protected: Bool, duration: CMTime
        do {
            (readable, protected, duration) = try await asset.load(.isReadable, .hasProtectedContent, .duration)
            audio = try await asset.loadTracks(withMediaType: .audio)
            video = try await asset.loadTracks(withMediaType: .video)
        } catch { throw FilePlayerError.unreadable(error.localizedDescription) }
        guard !protected else { throw FilePlayerError.protected }
        guard readable else { throw FilePlayerError.unreadable("not readable") }
        // lean: first enabled audio track only, no track chooser; attach one here if files with several languages matter.
        var track: AVAssetTrack?
        for t in audio {
            if (try? await t.load(.isEnabled)) == true { track = t; break }
        }
        guard let track = track ?? audio.first else { throw FilePlayerError.noAudioTrack }
        let formats = (try? await track.load(.formatDescriptions)) ?? []
        let channels = formats.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame } ?? 0
        guard channels > 0 else { throw FilePlayerError.unreadable("no audio format") }
        return Info(asset: asset, track: track, sourceChannels: Int(channels), duration: duration.seconds.isFinite ? duration.seconds : 0,
                    hasVideo: !video.isEmpty)
    }

    // MARK: timing arithmetic (pure)

    /// 10 ms at `rate`, at least one frame.
    static func blockFrames(rate: Double) -> Int { max(1, Int((rate / 100).rounded())) }

    /// Block `k` of a run whose block 0 is stamped `startHostNs`: stamped from its first frame's index, so no rounding
    /// error builds up over a film.
    static func block(_ k: Int, startHostNs: UInt64, rate: Double) -> BedBlock {
        let n = blockFrames(rate: rate)
        return BedBlock(stampNs: startHostNs + UInt64((Double(k * n) * 1e9 / rate).rounded()), frames: n)
    }

    /// The latest host time a block may go in: 100 ms before its stamp.
    static func latestPushNs(_ b: BedBlock) -> UInt64 { b.stampNs - Calibrator.second / 10 }

    /// Whether a block is close enough to its stamp to push now.
    static func isDue(_ b: BedBlock, nowNs: UInt64) -> Bool { b.stampNs < nowNs + pushAheadNs }

    /// Stamp to sound for this file: base + the latest speaker (`mixTotalMs`), plus the 3D upmix's 1,024 frames only
    /// for a stereo file in 3D mode (six channels skip the upmix).
    static func pictureDelayMs(mixTotalMs: Double, channels: Int, upmixMode: Int, rate: Double) -> Double {
        mixTotalMs + (channels == 2 ? AppModel.upmixLatencyMs(mode: upmixMode, rate: rate) : 0)
    }

    /// When and where the picture starts so it matches the sound: the run's position at the moment its first block is
    /// heard, or, once that has passed (a re-sync mid-run), the position heard at `nowNs`.
    static func pictureStart(nowNs: UInt64, runStartNs: UInt64, runPosition: Double, delayMs: Double) -> (seconds: Double, hostNs: UInt64) {
        let heard = runStartNs + UInt64((max(delayMs, 0) * 1e6).rounded())
        return nowNs <= heard ? (runPosition, heard) : (runPosition + Double(nowNs - heard) / 1e9, nowNs)
    }

    /// Host nanoseconds as a time on the host clock (`CMClockGetHostTimeClock`), for `AVPlayer.setRate(_:time:atHostTime:)`.
    static func hostTime(ns: UInt64) -> CMTime { CMTime(value: Int64(ns), timescale: 1_000_000_000) }
}
