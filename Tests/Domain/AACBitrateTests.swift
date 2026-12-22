import Foundation
import Testing
@testable import Redact

private struct EncodePath: CustomTestStringConvertible {
    let testDescription: String
    /// The enhancement filters resample to 48 kHz before encoding.
    var enhancesAudio = false
    let arguments: (_ inputPath: String, _ outputPath: String, _ info: MediaInfo) -> [String]

    static let all = [
        plan("one range", segments: [TimeRange(start: 0, end: 3.5)]),
        plan("joined ranges", segments: joinedRanges),
        plan("joined ranges at another speed", segments: joinedRanges, speed: 1.25),
        plan("unchanged with enhanced audio", segments: joinedRanges, enhancesUnchanged: true),
        batchedJoin("batched join", enhancesAudio: false),
        batchedJoin("batched join with enhanced audio", enhancesAudio: true),
    ]

    private static let joinedRanges = [
        TimeRange(start: 0, end: 2),
        TimeRange(start: 2.5, end: 3.5),
    ]

    private static func batchedJoin(_ description: String, enhancesAudio: Bool) -> EncodePath {
        EncodePath(testDescription: description, enhancesAudio: enhancesAudio) { inputPath, outputPath, info in
            var arguments = FFmpegService.batchedConcatArguments(
                manifestPath: inputPath,
                outputPath: outputPath,
                preset: .m4aAudio,
                enhanceAudio: enhancesAudio,
                audioStream: info.audioStream,
                expectedDuration: 3.5
            )
            // Reads the source directly: only the encoder choice matters here.
            arguments.removeSubrange(1...4)
            return arguments
        }
    }

    private static func plan(
        _ description: String,
        segments: [TimeRange],
        speed: Double = 1,
        enhancesUnchanged: Bool = false
    ) -> EncodePath {
        EncodePath(testDescription: description, enhancesAudio: enhancesUnchanged) { inputPath, outputPath, info in
            FFmpegExportPlan(
                inputPath: inputPath,
                outputPath: outputPath,
                segments: segments,
                preset: .m4aAudio,
                quality: nil,
                speed: speed,
                enhanceAudio: enhancesUnchanged,
                sourceInfo: info,
                sourceIsUnchanged: enhancesUnchanged
            ).arguments
        }
    }
}

/// An unknown count is treated as mono, because mono at 192k can hang FFmpeg.
@Test(arguments: EncodePath.all, [(1, "152k"), (2, "192k"), (6, "192k"), (nil, "152k")])
private func aacBitrateFollowsTheEncodedChannelCount(
    path: EncodePath,
    expectation: (channels: Int?, bitrate: String)
) throws {
    let arguments = path.arguments("/in.m4a", "/out.m4a", audioInfo(expectation.channels))
    let index = try #require(arguments.firstIndex(of: "-b:a"))

    #expect(arguments[index + 1] == expectation.bitrate)
}

/// Stereo at 192k can hang FFmpeg below 32 kHz, so only the encoded rate counts.
@Test(arguments: EncodePath.all, [
    (22_050, "152k"), (24_000, "152k"), (32_000, "192k"), (44_100, "192k"), (nil, "152k"),
])
private func aacBitrateFollowsTheEncodedSampleRate(
    path: EncodePath,
    expectation: (sampleRate: Int?, bitrate: String)
) throws {
    let info = audioInfo(2, sampleRate: expectation.sampleRate)
    let arguments = path.arguments("/in.m4a", "/out.m4a", info)
    let index = try #require(arguments.firstIndex(of: "-b:a"))

    #expect(arguments[index + 1] == (path.enhancesAudio ? "192k" : expectation.bitrate))
}

@Test(arguments: [ExportPreset.mp3Audio, .webMVideo])
private func otherCodecsKeepTheirBitrateForMono(preset: ExportPreset) throws {
    let arguments = FFmpegExportPlan(
        inputPath: "/in.m4a",
        outputPath: "/out",
        segments: [TimeRange(start: 0, end: 1)],
        preset: preset,
        quality: nil,
        speed: 1,
        sourceInfo: audioInfo(1)
    ).arguments
    let index = try #require(arguments.firstIndex(of: "-b:a"))

    #expect(arguments[index + 1] == "192k")
}

/// The encoder loops near 4 bits per sample, so a rate that is safe at 48 kHz can
/// hang at 32 kHz. Each case mixes a sample rate with a length of silence.
@Test(arguments: EncodePath.all)
private func monoSoundAfterDigitalSilenceFinishesEncoding(path: EncodePath) throws {
    try withEncodeFixture { fixture in
        for sampleRate in [16_000, 24_000, 32_000, 44_100, 48_000] {
            for silence in [0.3, 1, 1.5] {
                try fixture.expectFinishes(path, channels: 1, sampleRate: sampleRate, silence: silence)
            }
        }
    }
}

/// Slightly different channels keep the encoder from storing them as one.
@Test(arguments: EncodePath.all)
private func stereoSoundAfterDigitalSilenceFinishesEncoding(path: EncodePath) throws {
    try withEncodeFixture { fixture in
        for (sampleRate, silence) in [(22_050, 1.5), (24_000, 1.7), (32_000, 1.7), (48_000, 1.7)] {
            try fixture.expectFinishes(path, channels: 2, sampleRate: sampleRate, silence: silence)
        }
    }
}

private struct EncodeFixture {
    let ffmpegPath: String
    let directory: URL

    func expectFinishes(
        _ path: EncodePath,
        channels: Int,
        sampleRate: Int,
        silence: Double
    ) throws {
        let sourceURL = directory.appendingPathComponent("source.wav")
        let outputURL = directory.appendingPathComponent("output.m4a")
        let sound = "gte(t,\(silence))*0.3*sin(2*PI*200*t)*(1+sin(2*PI*3*t))"
        let expression = channels == 1 ? sound : "\(sound)|0.8*\(sound)"
        #expect(try finishes(ffmpegPath, [
            "-nostdin", "-y", "-f", "lavfi",
            "-i", "aevalsrc='\(expression)':s=\(sampleRate):d=4",
            "-c:a", "pcm_s16le", sourceURL.path,
        ]))
        let info = audioInfo(channels, sampleRate: sampleRate)
        #expect(
            try finishes(ffmpegPath, path.arguments(sourceURL.path, outputURL.path, info)),
            "\(sampleRate) Hz after \(silence) s of silence"
        )
    }
}

private func withEncodeFixture(_ body: (EncodeFixture) throws -> Void) throws {
    guard let ffmpeg = PathUtilities.findFFmpeg() else { return }
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("redact-aac-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(EncodeFixture(ffmpegPath: ffmpeg, directory: directory))
}

private func audioInfo(_ channels: Int?, sampleRate: Int? = 48_000) -> MediaInfo {
    MediaInfo(
        duration: 4,
        containerNames: ["m4a"],
        streams: [
            MediaStreamInfo(
                index: 0,
                kind: .audio,
                codecName: "aac",
                sampleRate: sampleRate,
                channels: channels
            ),
        ]
    )
}

/// A looping encoder ignores SIGTERM, so a stuck process is killed outright.
private func finishes(_ ffmpegPath: String, _ arguments: [String]) throws -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ffmpegPath)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let watchdog = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
    process.waitUntilExit()
    watchdog.cancel()
    return process.terminationStatus == 0
}
