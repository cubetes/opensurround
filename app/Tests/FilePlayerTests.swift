import AVFoundation
import Foundation
import Testing
@testable import Surround

/// Writes test files into a fresh temporary folder; `deinit` deletes it.
final class TestFiles {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("surround-tests-\(UUID().uuidString)")
    static let freqs: [Double] = [300, 500, 700, 900, 1100, 1300, 1500, 1700]

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// `seconds` of a different 0.25 sine in each channel (`freqs[c]` in file channel c), in `tag`'s channel order.
    func audio(_ name: String, tag: AudioChannelLayoutTag, seconds: Double = 1, rate: Double = 48_000) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: AVAudioChannelLayout(layoutTag: tag)!)
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = AVAudioFrameCount(seconds * rate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n))
        buffer.frameLength = n
        for c in 0..<Int(format.channelCount) {
            for i in 0..<Int(n) { buffer.floatChannelData![c][i] = Float(0.25 * sin(2 * .pi * Self.freqs[c] * Double(i) / rate)) }
        }
        try file.write(from: buffer)
        return url
    }

    /// A few frames of picture and no sound.
    func silentMovie() async throws -> URL {
        let url = folder.appendingPathComponent("picture-only.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for k in 0..<3 {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(try #require(pixels), withPresentationTime: CMTime(value: Int64(k), timescale: 30)))
        }
        input.markAsFinished()
        await withCheckedContinuation { done in writer.finishWriting { done.resume() } }
        #expect(writer.status == .completed)
        return url
    }
}

/// Amplitude of `freq` in channel `ch` of interleaved `x` (`n` channels).
func amplitude(_ x: [Float], channel ch: Int, of n: Int, freq: Double, rate: Double) -> Double {
    var re = 0.0, im = 0.0
    let frames = x.count / n
    for i in 0..<frames {
        let p = 2 * .pi * freq * Double(i) / rate
        re += Double(x[i * n + ch]) * cos(p)
        im += Double(x[i * n + ch]) * sin(p)
    }
    return 2 * (re * re + im * im).squareRoot() / Double(max(frames, 1))
}

struct FileScheduleTests {
    @Test func blockStampsComeFromTheFrameIndex() {
        let b = FilePlayer.block(3, startHostNs: 1_000_000_000, rate: 48_000)
        #expect(b.frames == 480 && b.stampNs == 1_030_000_000)
        // 11,025 Hz: 110-frame blocks of 9.977 ms. A million blocks in, the stamp is still exact (no summed rounding).
        let far = FilePlayer.block(1_000_000, startHostNs: 0, rate: 11_025)
        #expect(far.frames == 110 && far.stampNs == UInt64((110e6 * 1e9 / 11_025).rounded()))
    }

    @Test func blocksArePushedBetween250And100MsEarly() {
        let b = BedBlock(stampNs: 10_000_000_000, frames: 480)
        #expect(FilePlayer.latestPushNs(b) == 9_900_000_000)
        #expect(!FilePlayer.isDue(b, nowNs: 9_750_000_000))
        #expect(FilePlayer.isDue(b, nowNs: 9_750_000_001))
        #expect(FilePlayer.startLeadNs == 300_000_000)   // a run's first block is due 50 ms after it is set up
    }

    @Test func pictureDelayAddsTheUpmixOnlyForStereoIn3D() {
        #expect(FilePlayer.pictureDelayMs(mixTotalMs: 309, channels: 6, upmixMode: 2, rate: 48_000) == 309)
        #expect(abs(FilePlayer.pictureDelayMs(mixTotalMs: 309, channels: 2, upmixMode: 2, rate: 48_000) - (309 + 1024 / 48.0)) < 1e-9)
        #expect(FilePlayer.pictureDelayMs(mixTotalMs: 309, channels: 2, upmixMode: 1, rate: 48_000) == 309)
        #expect(FilePlayer.pictureDelayMs(mixTotalMs: 309, channels: 2, upmixMode: 0, rate: 48_000) == 309)
    }

    @Test func pictureStartsWhenTheRunIsHeard() {
        // Run from 12.5 s of the file, block 0 stamped 100 s; sound is heard 309 ms after its stamp.
        let early = FilePlayer.pictureStart(nowNs: 100_050_000_000, runStartNs: 100_000_000_000, runPosition: 12.5, delayMs: 309)
        #expect(early.seconds == 12.5 && early.hostNs == 100_309_000_000)
        // Re-sync 2 s later: the picture jumps to what is heard then.
        let later = FilePlayer.pictureStart(nowNs: 102_309_000_000, runStartNs: 100_000_000_000, runPosition: 12.5, delayMs: 309)
        #expect(abs(later.seconds - 14.5) < 1e-9 && later.hostNs == 102_309_000_000)
    }

    @Test func hostTimeIsTheHostClock() {
        let ticks = mach_absolute_time()
        let mine = FilePlayer.hostTime(ns: hostNanos(ticks))
        let theirs = CMClockMakeHostTimeFromSystemUnits(ticks)
        #expect(abs(mine.seconds - theirs.seconds) < 1e-6)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        #expect(abs(FilePlayer.hostTime(ns: hostNanos(mach_absolute_time())).seconds - now.seconds) < 0.01)
    }
}

/// Serialised on the main thread: `FilePlayer.init` waits for AVFoundation on the concurrency pool.
@MainActor @Suite(.serialized)
struct FileReadingTests {
    private func read(_ url: URL, rate: Double = 44_100) throws -> (player: FilePlayer, samples: [Float]) {
        let p = try FilePlayer(url: url, engineRate: rate)
        return (p, p.decodeRest())
    }

    /// Which file channel's sine dominates each output channel (nil = silent), and the strongest leak elsewhere.
    private func dominant(_ x: [Float], channels n: Int, sources: Int, rate: Double) -> [Int?] {
        (0..<n).map { c in
            let a = (0..<sources).map { amplitude(x, channel: c, of: n, freq: TestFiles.freqs[$0], rate: rate) }
            let top = a.indices.max { a[$0] < a[$1] }!
            return a[top] > 0.1 ? top : nil
        }
    }

    @Test func sixChannelsComeInBedOrder() throws {
        let files = try TestFiles()
        let r = try read(try files.audio("bed.caf", tag: kAudioChannelLayoutTag_MPEG_5_1_A))
        #expect(r.player.channels == 6 && r.player.sourceChannels == 6 && !r.player.hasVideo)
        #expect(abs(r.player.duration - 1) < 0.01)
        #expect(dominant(r.samples, channels: 6, sources: 6, rate: 44_100) == [0, 1, 2, 3, 4, 5])
        for c in 0..<6 {   // each sine at its level in its own channel, nothing in the others
            for f in 0..<6 {
                let a = amplitude(r.samples, channel: c, of: 6, freq: TestFiles.freqs[f], rate: 44_100)
                #expect(c == f ? abs(a - 0.25) < 0.01 : a < 0.005, "channel \(c), sine \(f): \(a)")
            }
        }
    }

    @Test func otherOrdersAreMappedToBedOrder() throws {
        let files = try TestFiles()
        // AAC order C L R Ls Rs LFE: file channel 0 is C, so the bed's L (0) carries file channel 1, and so on.
        let aac = try read(try files.audio("aac-order.caf", tag: kAudioChannelLayoutTag_MPEG_5_1_D))
        #expect(dominant(aac.samples, channels: 6, sources: 6, rate: 44_100) == [1, 2, 0, 5, 3, 4])
        // 7.1 (L R C LFE Ls Rs Rls Rrs): folded to 5.1, each back channel into its side at −3 dB.
        let wide = try read(try files.audio("7.1.caf", tag: kAudioChannelLayoutTag_MPEG_7_1_C))
        #expect(wide.player.channels == 6 && wide.player.sourceChannels == 8)
        #expect(dominant(wide.samples, channels: 6, sources: 8, rate: 44_100) == [0, 1, 2, 3, 4, 5])
        #expect(abs(amplitude(wide.samples, channel: 4, of: 6, freq: TestFiles.freqs[6], rate: 44_100) - 0.25 * 0.7071) < 0.01)
        #expect(abs(amplitude(wide.samples, channel: 5, of: 6, freq: TestFiles.freqs[7], rate: 44_100) - 0.25 * 0.7071) < 0.01)
    }

    @Test func stereoAndMonoGiveTwoChannels() throws {
        let files = try TestFiles()
        let stereo = try read(try files.audio("stereo.caf", tag: kAudioChannelLayoutTag_Stereo))
        #expect(stereo.player.channels == 2 && stereo.player.sourceChannels == 2)
        #expect(dominant(stereo.samples, channels: 2, sources: 2, rate: 44_100) == [0, 1])
        let mono = try read(try files.audio("mono.caf", tag: kAudioChannelLayoutTag_Mono))
        #expect(mono.player.channels == 2 && mono.player.sourceChannels == 1)
        #expect(dominant(mono.samples, channels: 2, sources: 1, rate: 44_100) == [0, 0])
    }

    @Test func fileWithoutSoundOrMissingIsAnError() async throws {
        let files = try TestFiles()
        let movie = try await files.silentMovie()
        let none = #expect(throws: FilePlayerError.self) { try FilePlayer(url: movie, engineRate: 48_000) }
        #expect({ if case .noAudioTrack? = none { true } else { false } }())
        let missing = #expect(throws: FilePlayerError.self) {
            try FilePlayer(url: files.folder.appendingPathComponent("missing.mp4"), engineRate: 48_000)
        }
        #expect({ if case .unreadable? = missing { true } else { false } }())
        #expect(FilePlayerError.noAudioTrack.localizedDescription == "This file has no sound.")
        #expect(FilePlayerError.unreadable("x").localizedDescription == "Surround could not open this file.")
        #expect(FilePlayerError.protected.localizedDescription == "This file is copy-protected and cannot be played here.")
    }

    @Test func pauseAndResumeKeepThePosition() throws {
        let files = try TestFiles()
        let engine = try #require(engine_new(48_000))
        defer { engine_free(engine) }
        let player = try FilePlayer(url: try files.audio("short.caf", tag: kAudioChannelLayoutTag_MPEG_5_1_A, seconds: 0.8),
                                    engineRate: 48_000)
        let ended = DispatchSemaphore(value: 0)
        let start = hostNanos(mach_absolute_time()) + FilePlayer.startLeadNs
        player.play(engine: engine, startHostNs: start) { ended.signal() }
        defer { player.stop() }   // before the engine is freed
        Thread.sleep(forTimeInterval: 0.2)
        player.pause()
        let paused = player.positionSeconds
        #expect(paused > 0 && paused < 0.8)
        Thread.sleep(forTimeInterval: 0.05)
        #expect(player.positionSeconds == paused)   // nothing pushed while paused
        #expect(player.run.startHostNs == start && player.run.positionSeconds == 0)

        let again = hostNanos(mach_absolute_time()) + FilePlayer.startLeadNs
        player.resume(startHostNs: again)
        #expect(player.run.startHostNs == again && player.run.positionSeconds == paused)   // a new run from the same place
        #expect(ended.wait(timeout: .now() + 3) == .success)   // plays to the end
        #expect(abs(player.positionSeconds - 0.8) < 0.011 && player.stalls == 0 && !player.failed && !player.isPlaying)
    }
}
