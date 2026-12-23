import AVFoundation
import Foundation
import Testing
@testable import Redact

/// The transcript, the cuts, and the exported file must share one clock: the
/// source media's own timeline. Every source here is generated at runtime.
/// Tone A marks a word that gets cut. Tone B marks a word that stays.
private enum MarkerTone {
    static let cut = TimeRange(start: 12.22, end: 12.28)
    static let kept = TimeRange(start: 13.55, end: 13.65)
    static let sourceDuration = 18.0
}

private enum ClockSource: String, CaseIterable {
    case lateVideo
    case gappedVideo
    case lateAndGappedVideo
    case gappedAudio
    /// AVFoundation can open this one, so the preview and waveform show it.
    case gappedMovie
    /// Three lost packets at a time: each gap is short, but together they add up.
    case smallGapsMovie
    /// AVFoundation does not say how long an Opus packet is, and plays the sound
    /// after a dropout at the wrong time.
    case gappedOpusMovie
    case ordinaryOpusMovie
    /// Picture and sound both start at 5.6 seconds, and the sound has a dropout.
    case gappedOffsetMovie
    /// Without a picture, the late sound is the start of the file.
    case lateSoundOnly
    /// Chapters are a text track from zero. FFmpeg counts from it only when the
    /// sound follows within a second.
    case lateSoundWithChapters
    case laterSoundWithChapters
    case ordinaryVideo
    /// Late audio in a container whose own clock starts at 5.6 seconds.
    case lateOffsetVideo
    /// Transport streams start their clock at 1.4 seconds.
    case gappedTransportStream
    /// A dropout every seven frames, so each batch of a many-cut export has some.
    case manyGapsVideo

    var fileName: String {
        switch self {
        case .lateVideo, .ordinaryVideo: rawValue + ".mov"
        case .gappedMovie, .smallGapsMovie, .gappedOpusMovie, .ordinaryOpusMovie, .gappedOffsetMovie:
            rawValue + ".mp4"
        case .lateSoundOnly, .lateSoundWithChapters, .laterSoundWithChapters: rawValue + ".m4a"
        case .gappedVideo, .lateAndGappedVideo, .lateOffsetVideo, .manyGapsVideo: rawValue + ".mkv"
        case .gappedTransportStream: rawValue + ".ts"
        case .gappedAudio: rawValue + ".mkv"
        }
    }

    static let shiftedAudio: [ClockSource] = [
        .lateAndGappedVideo, .gappedAudio, .lateOffsetVideo, .gappedTransportStream,
    ]
    static let previewable: [ClockSource] = [
        .lateVideo, .gappedMovie, .smallGapsMovie, .gappedOpusMovie, .gappedOffsetMovie,
        .lateSoundOnly, .lateSoundWithChapters, .laterSoundWithChapters, .ordinaryOpusMovie, .ordinaryVideo,
    ]

    static let playedDirectly: [ClockSource] = [
        .lateVideo, .lateSoundWithChapters, .ordinaryOpusMovie, .ordinaryVideo,
    ]

    var audioCodec: String {
        switch self {
        case .gappedMovie, .smallGapsMovie, .gappedOffsetMovie, .lateSoundOnly, .lateSoundWithChapters,
             .laterSoundWithChapters, .gappedTransportStream: "aac"
        case .gappedOpusMovie, .ordinaryOpusMovie: "libopus"
        default: "pcm_s16le"
        }
    }
    var hasChapters: Bool { self == .lateSoundWithChapters || self == .laterSoundWithChapters }
    var hasVideo: Bool { self != .gappedAudio && self != .lateSoundOnly && !hasChapters }
    var containerStart: Double { self == .lateOffsetVideo || self == .gappedOffsetMovie ? 5.6 : 0 }
    /// Where the source's zero falls on the transcript's clock.
    var clockShift: Double {
        switch self {
        case .lateSoundOnly: 0.8
        case .laterSoundWithChapters: 1.6
        default: 0
        }
    }

    var keptAudioExpression: String {
        switch self {
        case .lateVideo, .lateOffsetVideo, .lateSoundOnly, .lateSoundWithChapters: "gte(t,0.8)"
        case .laterSoundWithChapters: "gte(t,1.6)"
        case .gappedVideo, .gappedAudio, .gappedMovie, .gappedOpusMovie, .gappedOffsetMovie,
             .gappedTransportStream: "not(between(t,5,7))"
        case .lateAndGappedVideo: "gte(t,0.8)*not(between(t,5,7))"
        case .manyGapsVideo: "gte(t,11.9)+not(between(mod(t,7/30),1/30,6/30))"
        case .smallGapsMovie: "gte(t,12)+gt(mod(n,20),2)"
        case .ordinaryVideo, .ordinaryOpusMovie: "1"
        }
    }
}

/// Serialized so the FFmpeg runs do not starve timing-sensitive tests.
@Suite(.serialized)
private struct MediaClockTests {
    @Test(arguments: ClockSource.allCases)
    func extractedAudioKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            let audioURL = try await fixture.extractAudio()
            let tones = try fixture.toneStarts(in: audioURL)

            #expect(tones.count == 2)
            // AAC that starts the file late carries its 21 ms encoder delay.
            let tolerance = [
                .gappedTransportStream, .gappedOffsetMovie, .lateSoundOnly, .laterSoundWithChapters,
            ].contains(source) ? 0.03 : 0.01
            #expect(abs((tones.first ?? 0) - (MarkerTone.cut.start - source.clockShift)) < tolerance)
            #expect(abs((tones.last ?? 0) - (MarkerTone.kept.start - source.clockShift)) < tolerance)
        }
    }

    /// Cuts the first tone where the extracted audio heard it, through every
    /// strategy that edits the audio, then checks what is left in the file.
    @Test(arguments: ClockSource.shiftedAudio, [2, 60])
    func cutToneIsGoneAndKeptToneStaysInPlace(
        source: ClockSource,
        rangeCount: Int
    ) async throws {
        try await withClockFixture(source) { fixture in
            let audioURL = try await fixture.extractAudio()
            let heardAt = try #require(fixture.toneStarts(in: audioURL).first)
            let segments = keptRanges(
                count: rangeCount,
                removingToneAt: TimeRange(start: heardAt, end: heardAt + 0.06)
            )
            let expectedToneStart = editedTime(MarkerTone.kept.start, in: segments)
            let presets: [ExportPreset] = source.hasVideo
                ? [.mkvVideo, .wavAudio]
                : [.wavAudio, .m4aAudio]

            for preset in presets {
                for enhanceAudio in [false, true] {
                    let outputURL = try await fixture.export(
                        segments: segments,
                        preset: preset,
                        enhanceAudio: enhanceAudio
                    )
                    let tones = try fixture.toneStarts(in: outputURL)

                    #expect(tones.count == 1, "\(preset.id) enhanced: \(enhanceAudio)")
                    #expect(
                        abs((tones.first ?? 0) - expectedToneStart) < 0.05,
                        "\(preset.id) enhanced: \(enhanceAudio)"
                    )
                    if preset.mediaKind == .video {
                        let flash = try fixture.flashStart(in: outputURL) ?? 0
                        #expect(abs(flash - expectedToneStart) < 0.1, "\(preset.id) picture")
                    }
                }
            }
        }
    }

    /// Every cut lies inside a dropout, where an error would repeat and add up.
    @Test func manyCutsInsideDropoutsKeepSoundAndPictureInStep() async throws {
        try await withClockFixture(.manyGapsVideo) { fixture in
            var segments: [TimeRange] = []
            var start = 0.0
            for cycle in 0..<51 {
                segments.append(TimeRange(start: start, end: Double(cycle * 7 + 3) / 30))
                start = Double(cycle * 7 + 5) / 30
            }
            segments.append(TimeRange(start: start, end: 17))
            let outputURL = try await fixture.export(
                segments: segments,
                preset: .mkvVideo,
                enhanceAudio: false
            )
            let tones = try fixture.toneStarts(in: outputURL)
            let flash = try fixture.flashStart(in: outputURL) ?? 0

            #expect(tones.count == 2)
            #expect(abs((tones.first ?? 0) - editedTime(MarkerTone.cut.start, in: segments)) < 0.02)
            #expect(abs((tones.last ?? 0) - editedTime(MarkerTone.kept.start, in: segments)) < 0.02)
            #expect(abs(flash - editedTime(MarkerTone.kept.start, in: segments)) < 0.05)
        }
    }

    @Test(arguments: ClockSource.shiftedAudio)
    func singleRangeExportKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            // Starts before the late audio and before the dropout.
            for start in [0.0, 4.5] {
                for enhanceAudio in [false, true] {
                    let outputURL = try await fixture.export(
                        segments: [TimeRange(start: start, end: 17)],
                        preset: .wavAudio,
                        enhanceAudio: enhanceAudio
                    )
                    let tones = try fixture.toneStarts(in: outputURL)
                    #expect(tones.count == 2)
                    #expect(abs((tones.first ?? 0) - (MarkerTone.cut.start - start)) < 0.05)
                }
            }
        }
    }

    @Test(arguments: ClockSource.shiftedAudio)
    func unchangedExportKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            for enhanceAudio in [false, true] {
                let outputURL = try await fixture.export(
                    segments: [TimeRange(start: 0, end: MarkerTone.sourceDuration)],
                    preset: .wavAudio,
                    sourceIsUnchanged: true,
                    enhanceAudio: enhanceAudio
                )
                let tones = try fixture.toneStarts(in: outputURL)
                #expect(tones.count == 2)
                #expect(abs((tones.first ?? 0) - MarkerTone.cut.start) < 0.05)
            }
        }
    }

    @Test(arguments: ClockSource.previewable)
    func editedPreviewKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            let builder = AVPreviewCompositionBuilder()
            #expect(await builder.prepareAudio(sourceURL: fixture.sourceURL) == (source == .gappedOpusMovie))
            let keptStart = MarkerTone.kept.start - source.clockShift
            // The first range starts before the dropout, the second inside it.
            for start in [4.0, 6.0] {
                let segments = [
                    TimeRange(start: start, end: MarkerTone.cut.start - source.clockShift - 0.1),
                    TimeRange(start: MarkerTone.cut.end - source.clockShift + 0.1, end: 17),
                ]
                let preview = try await builder.build(
                    sourceURL: fixture.sourceURL,
                    keptRanges: segments
                )
                let tones = try await fixture.toneStarts(in: preview.asset)

                #expect(tones.count == 1)
                #expect(abs((tones.first ?? 0) - editedTime(keptStart, in: segments)) < 0.05)
            }
        }
    }

    @MainActor
    @Test(arguments: ClockSource.previewable)
    private func uneditedPreviewKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            let controller = PlaybackController()
            defer { controller.close() }
            let plan = RenderPlan(
                transcript: SourceTranscript(
                    words: [],
                    language: "en",
                    duration: MarkerTone.sourceDuration
                ),
                edits: EditDecisionList(),
                policy: .mediaV1
            )
            // The file itself plays while a decoded copy of its audio is prepared.
            let expectedInstalls = source == .gappedOpusMovie ? 2 : 1
            var installs = 0
            controller.onPreviewInstalled = { _ in installs += 1 }
            controller.loadMedia(url: fixture.sourceURL, words: [], renderPlan: plan)
            for _ in 0..<1_000 where installs < expectedInstalls {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            #expect(installs == expectedInstalls)
            let asset = try #require(controller.player.currentItem?.asset)
            let tones = try await fixture.toneStarts(in: asset)

            #expect(tones.count == 2)
            #expect(abs((tones.first ?? 0) - (MarkerTone.cut.start - source.clockShift)) < 0.05)
            #expect(abs((tones.last ?? 0) - (MarkerTone.kept.start - source.clockShift)) < 0.05)
            #expect((asset is AVURLAsset) == ClockSource.playedDirectly.contains(source), "Ordinary files play directly")
        }
    }

    @Test func decodedPreviewAudioIsRemovedWhenNoLongerNeeded() async throws {
        try await withClockFixture(.gappedOpusMovie) { fixture in
            let decodedAudio = DecodedPreviewAudio()
            #expect(await decodedAudio.prepare(from: fixture.sourceURL))
            let first = try #require(await decodedAudio.url(for: fixture.sourceURL))
            #expect(FileManager.default.fileExists(atPath: first.path))
            #expect(await decodedAudio.url(for: fixture.directory) == nil)

            #expect(await decodedAudio.prepare(from: fixture.sourceURL))
            let second = try #require(await decodedAudio.url(for: fixture.sourceURL))
            #expect(!FileManager.default.fileExists(atPath: first.path))

            await decodedAudio.discard()
            #expect(!FileManager.default.fileExists(atPath: second.path))
            #expect(await decodedAudio.url(for: fixture.sourceURL) == nil)
        }
    }

    /// Some recorders stamp a packet late although no sound is missing.
    @Test func lateTimestampsAreNotDropouts() async throws {
        try await withClockFixture(.ordinaryVideo) { fixture in
            let url = fixture.directory.appendingPathComponent("late-timestamps.m4a")
            try runClockFFmpeg(fixture.ffmpegPath, [
                "-i", fixture.sourceURL.path, "-vn", "-c:a", "aac", "-ac", "2",
                "-bsf:a", "setts=ts=TS+if(mod(N\\,8)\\,0\\,864)", url.path,
            ])
            #expect(try await soundRangeCount(in: url) == 1)

            // A real dropout just before a late packet still counts.
            let gappedURL = fixture.directory.appendingPathComponent("dropout-then-late.m4a")
            try runClockFFmpeg(fixture.ffmpegPath, [
                "-i", fixture.sourceURL.path, "-vn", "-c:a", "aac", "-ac", "2",
                "-bsf:a", "setts=ts=TS+if(gte(N\\,100)\\,48000)+if(eq(N\\,104)\\,864)", gappedURL.path,
            ])
            #expect(try await soundRangeCount(in: gappedURL) == 2)
        }
    }

    @Test(arguments: ClockSource.previewable)
    func waveformKeepsTheSourceClock(source: ClockSource) async throws {
        try await withClockFixture(source) { fixture in
            let duration = MarkerTone.sourceDuration - source.clockShift
            let samples = try await WaveformView.analyzeAudio(at: fixture.sourceURL, duration: duration)
            let secondsPerSample = duration / Double(samples.count)
            let loud = samples.indices.filter { samples[$0] < 0.4 }.map { Double($0) * secondsPerSample }

            #expect(abs((loud.first ?? 0) - (MarkerTone.cut.start - source.clockShift)) < 0.05)
            #expect(abs((loud.last ?? 0) - (MarkerTone.kept.end - source.clockShift)) < 0.05)
        }
    }

    /// FFmpeg holds the silence for a gap in memory, so it must arrive in pieces.
    @Test func longDropoutIsFilledWithoutHoldingItInMemory() async throws {
        try await withClockFixture(.ordinaryVideo) { fixture in
            let gappedURL = fixture.directory.appendingPathComponent("long-dropout.mkv")
            try runClockFFmpeg(fixture.ffmpegPath, [
                "-i", fixture.sourceURL.path, "-vn", "-af", "asetpts='PTS+if(gte(T,5),900/TB)'",
                "-c:a", "pcm_s16le", gappedURL.path,
            ])
            // The plain fill puts the same samples in the same places.
            for url in [gappedURL, fixture.sourceURL] {
                let plain = try fixture.fill(url, filter: "aresample=async=1:first_pts=0")
                let filled = try fixture.fill(url, filter: FFmpegExportPlan.audioClockFilter)
                #expect(filled.md5 == plain.md5)
                #expect(filled.peakMegabytes < 150)
            }
        }
    }
}

private struct ClockFixture {
    let directory: URL
    let ffmpegPath: String
    let sourceURL: URL
    let service = FFmpegService()

    func extractAudio() async throws -> URL {
        let audioURL = directory.appendingPathComponent("audio.wav")
        try await service.extractAudio(
            from: sourceURL.path,
            outputPath: audioURL.path,
            operation: ProcessOperation()
        )
        return audioURL
    }

    func export(
        segments: [TimeRange],
        preset: ExportPreset,
        sourceIsUnchanged: Bool = false,
        enhanceAudio: Bool
    ) async throws -> URL {
        let outputURL = directory.appendingPathComponent(
            UUID().uuidString + "." + preset.pathExtension
        )
        try await service.exportMedia(
            inputPath: sourceURL.path,
            outputPath: outputURL.path,
            segments: segments,
            preset: preset,
            sourceInfo: try await service.getMediaInfo(filePath: sourceURL.path),
            sourceIsUnchanged: sourceIsUnchanged,
            enhanceAudio: enhanceAudio,
            operation: ProcessOperation(),
            totalDuration: segments.reduce(0) { $0 + $1.duration }
        )
        return outputURL
    }

    func fill(_ url: URL, filter: String) throws -> (md5: String, peakMegabytes: Int) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/time")
        process.arguments = [
            "-l", ffmpegPath, "-nostdin", "-v", "error", "-i", url.path, "-vn", "-af", filter,
            "-c:a", "pcm_s16le", "-f", "md5", "-",
        ]
        let output = Pipe()
        let usage = Pipe()
        process.standardOutput = output
        process.standardError = usage
        try process.run()
        let md5 = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let report = String(decoding: usage.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let peak = report.split(separator: "\n").first { $0.contains("maximum resident set size") }
        let bytes = peak?.split(separator: " ").first.flatMap { Int($0) }
        return (md5, try #require(bytes) / 1_000_000)
    }

    /// Start times of the marker tones in what AVFoundation would play.
    func toneStarts(in asset: AVAsset) async throws -> [Double] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: try await asset.loadTracks(withMediaType: .audio),
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        reader.add(output)
        reader.startReading()
        var pcm = Data()
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let block = sampleBuffer.dataBuffer else { continue }
            let start = Int(sampleBuffer.presentationTimeStamp.seconds * 48_000) * 2
            if start > pcm.count { pcm.append(Data(count: start - pcm.count)) }
            pcm.append(try block.dataBytes())
        }

        let pcmURL = directory.appendingPathComponent(UUID().uuidString + ".pcm")
        let wavURL = pcmURL.appendingPathExtension("wav")
        try pcm.write(to: pcmURL)
        try runClockFFmpeg(ffmpegPath, [
            "-f", "s16le", "-ar", "48000", "-ac", "1", "-i", pcmURL.path, wavURL.path,
        ])
        return try toneStarts(in: wavURL)
    }

    /// When the picture turns white. The source does so at the kept tone.
    func flashStart(in url: URL) throws -> Double? {
        let framesURL = directory.appendingPathComponent(UUID().uuidString + ".gray")
        defer { try? FileManager.default.removeItem(at: framesURL) }
        try runClockFFmpeg(ffmpegPath, [
            "-i", url.path, "-an", "-vf", "fps=30,scale=1:1", "-pix_fmt", "gray", "-f", "rawvideo", framesURL.path,
        ])
        return try Data(contentsOf: framesURL).firstIndex { $0 > 200 }.map { Double($0) / 30 }
    }

    /// Start times of the 2 kHz marker tones on the file's own timeline.
    func toneStarts(in url: URL) throws -> [Double] {
        let samplesURL = directory.appendingPathComponent(UUID().uuidString + ".raw")
        defer { try? FileManager.default.removeItem(at: samplesURL) }
        try runClockFFmpeg(ffmpegPath, [
            "-i", url.path, "-vn",
            "-af", "aresample=async=1:first_pts=0,bandpass=f=2000:width_type=h:w=400",
            "-ar", "8000", "-ac", "1", "-f", "s16le", samplesURL.path,
        ])
        let samples = try Data(contentsOf: samplesURL).withUnsafeBytes {
            Array($0.bindMemory(to: Int16.self))
        }

        var bursts: [ClosedRange<Int>] = []
        for (index, sample) in samples.enumerated() where abs(Int(sample)) > 2_000 {
            if let last = bursts.last, index - last.upperBound < 160 {
                bursts[bursts.count - 1] = last.lowerBound...index
            } else {
                bursts.append(index...index)
            }
        }
        // Shorter bursts are clicks where two pieces join.
        return bursts.filter { $0.count > 160 }.map { Double($0.lowerBound) / 8_000 }
    }
}

private func withClockFixture(
    _ source: ClockSource,
    _ body: (ClockFixture) async throws -> Void
) async throws {
    guard let ffmpeg = PathUtilities.findFFmpeg() else { return }
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("redact-media-clock-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let sourceURL = directory.appendingPathComponent(source.fileName)
    let toneExpression = [MarkerTone.cut, MarkerTone.kept]
        .map { "between(t,\($0.start),\($0.end))" }
        .joined(separator: "+")
    let audio = "aevalsrc='0.4*sin(2*PI*2000*t)*(\(toneExpression))"
        + "+0.01*sin(2*PI*200*t)':s=48000:d=\(MarkerTone.sourceDuration)"
    var arguments = [String]()
    if source.hasVideo {
        arguments += [
            "-f", "lavfi", "-i", "color=black:size=64x36:rate=30:duration=\(MarkerTone.sourceDuration),"
                + "drawbox=color=white:t=fill:enable='gte(t,\(MarkerTone.kept.start))'",
        ]
    }
    arguments += ["-f", "lavfi", "-i", audio]
    if source.hasChapters {
        let chaptersURL = directory.appendingPathComponent("chapters.txt")
        try ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1\nSTART=0\nEND=18\ntitle=A\n"
            .write(to: chaptersURL, atomically: true, encoding: .utf8)
        arguments += ["-i", chaptersURL.path, "-map", "0:a", "-map_chapters", "1"]
    }
    arguments += [
        "-af", "aselect='\(source.keptAudioExpression)'",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        // FFmpeg can only start a transport stream at the next keyframe.
        "-g", source == .gappedTransportStream ? "1" : "250",
        "-c:a", source.audioCodec, "-ac", "2",
        "-output_ts_offset", String(source.containerStart),
        sourceURL.path,
    ]
    try runClockFFmpeg(ffmpeg, arguments)
    try await body(ClockFixture(directory: directory, ffmpegPath: ffmpeg, sourceURL: sourceURL))
}

private func soundRangeCount(in url: URL) async throws -> Int {
    let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
    return try await track.soundRanges().count
}

private func runClockFFmpeg(_ ffmpegPath: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ffmpegPath)
    process.arguments = ["-nostdin", "-v", "error", "-y"] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw FFmpegError.exportFailed(process.terminationStatus, "Synthetic media step failed")
    }
}

/// `count` kept ranges on 30 fps frame boundaries, with one gap placed over `tone`.
private func keptRanges(count: Int, removingToneAt tone: TimeRange) -> [TimeRange] {
    let cutStart = ((tone.start - 0.02) * 30).rounded(.down) / 30
    let cutEnd = ((tone.end + 0.02) * 30).rounded(.up) / 30
    var ranges = (0..<(count - 1)).map { index in
        let slot = cutStart / Double(count - 1)
        let start = (Double(index) * slot * 30).rounded() / 30
        let end = (Double(index + 1) * slot * 30).rounded() / 30
        return TimeRange(start: start, end: index == count - 2 ? cutStart : end - 1.0 / 30)
    }
    ranges.append(TimeRange(start: cutEnd, end: 17))
    return ranges
}

private func editedTime(_ sourceTime: Double, in segments: [TimeRange]) -> Double {
    TimelineMap(keptRanges: segments).editedTime(forSourceTime: sourceTime)
}
