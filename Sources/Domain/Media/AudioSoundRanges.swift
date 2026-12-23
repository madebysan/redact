import AVFoundation

extension AVAsset {
    /// Where the picture and sound begin. FFmpeg, and so the transcript, counts
    /// from there. AVFoundation counts from zero and plays nothing until then.
    func mediaStart() async throws -> CMTime {
        var start = CMTime.positiveInfinity
        var otherStart = CMTime.positiveInfinity
        for track in try await load(.tracks) {
            let segments = try await track.load(.segments)
            guard let first = segments.first(where: { !$0.isEmpty }) else { continue }
            let trackStart = first.timeMapping.target.start
            if track.mediaType == .audio || track.mediaType == .video {
                start = min(start, trackStart)
            } else {
                otherStart = min(otherStart, trackStart)
            }
        }
        // Chapters, subtitles, and timecode only count when they lead by less than a second.
        if otherStart < start, (start - otherStart).seconds < 1 { start = otherStart }
        // Less than a word's padding is not worth rebuilding the preview for.
        return start.isNumeric && start.seconds > 0.05 ? start : .zero
    }
}

extension AVAssetTrack {
    /// The parts of an audio track between its dropouts, on the asset's timeline.
    ///
    /// MP4, MOV, and M4A files store a dropout as one long sample. AVFoundation
    /// ignores that length and plays the next sample straight away, so callers
    /// must place the sound after a dropout themselves. A track without dropouts
    /// returns its whole time range.
    func soundRanges() async throws -> [CMTimeRange] {
        let (wholeTrack, segments) = try await load(.timeRange, .segments)
        let mediaMappings = segments.filter { !$0.isEmpty }.map(\.timeMapping)
        let dropouts = try await mediaDropouts(
            before: mediaMappings.map(\.source.end).max() ?? .zero
        )

        var ranges: [CMTimeRange] = []
        var soundStart = wholeTrack.start
        for mapping in mediaMappings {
            for dropout in dropouts {
                let missing = dropout.intersection(mapping.source)
                guard missing.duration > .zero else { continue }
                let soundEnd = mapping.target.start + (missing.start - mapping.source.start)
                ranges.append(CMTimeRange(start: soundStart, end: soundEnd))
                soundStart = soundEnd + missing.duration
            }
        }
        ranges.append(CMTimeRange(start: soundStart, end: wholeTrack.end))
        return ranges
    }

    var isOpus: Bool {
        get async {
            let format = try? await load(.formatDescriptions).first
            return format?.mediaSubType == .opus
        }
    }

    /// Dropouts in media time, down to a single lost packet: playback closes up
    /// each one, so short dropouts add up. Anything shorter is timestamp jitter
    /// or a slightly slow clock, where splitting would only silence real sound.
    private func mediaDropouts(before mediaEnd: CMTime) async throws -> [CMTimeRange] {
        let (descriptions, hasCursors) = try await load(
            .formatDescriptions, .canProvideSampleCursors
        )
        guard hasCursors,
              let format = descriptions.first?.audioStreamBasicDescription,
              format.mFramesPerPacket > 0 || format.mFormatID == kAudioFormatOpus,
              format.mSampleRate > 0,
              let cursor = makeSampleCursorAtFirstSampleInDecodeOrder() else {
            return []
        }

        // AVFoundation leaves the length of an Opus packet to the packet itself.
        let opusFile = format.mFramesPerPacket == 0
            ? cursor.currentChunkStorageURL.flatMap { try? FileHandle(forReadingFrom: $0) }
            : nil
        defer { try? opusFile?.close() }
        guard format.mFramesPerPacket > 0 || opusFile != nil else { return [] }
        var dropouts: [CMTimeRange] = []
        var time = cursor.presentationTimeStamp
        // Sound still missing since the last dropout; infinite once that is settled.
        var shortfall = Double.infinity
        // MP3 and FLAC cursors keep stepping past the end.
        while time < mediaEnd {
            try Task.checkCancellation()
            let packetDuration: Double
            if let opusFile {
                guard let duration = opusPacketDuration(at: cursor, in: opusFile) else { return [] }
                packetDuration = duration
            } else {
                packetDuration = Double(format.mFramesPerPacket) / format.mSampleRate
            }
            let chunk = cursor.currentChunkInfo
            let stepCount = chunk.chunkHasUniformSampleDurations.boolValue
                ? max(1, chunk.chunkSampleCount - cursor.currentSampleIndexInChunk)
                : 1
            let stepped = cursor.stepInDecodeOrder(byCount: stepCount)
            let nextTime = cursor.presentationTimeStamp
            guard nextTime > time else { break }
            let soundEnd = time + CMTime(
                seconds: Double(stepped) * packetDuration,
                preferredTimescale: max(time.timescale, nextTime.timescale)
            )
            let gap = (nextTime - soundEnd).seconds
            if gap > 0.015 {
                dropouts.append(CMTimeRange(start: soundEnd, end: nextTime))
                shortfall = gap
            } else if let dropout = dropouts.last, (nextTime - dropout.end).seconds < 0.5 {
                // Packets that catch up were only stamped late; no sound is missing.
                shortfall += gap
                if shortfall < 0.015 {
                    dropouts.removeLast()
                    shortfall = .infinity
                }
            }
            time = nextTime
        }
        return dropouts
    }

    /// The first bytes of an Opus packet give its length (RFC 6716, section 3.1).
    private func opusPacketDuration(at cursor: AVSampleCursor, in file: FileHandle) -> Double? {
        let storage = cursor.currentSampleStorageRange
        guard storage.offset >= 0,
              storage.length > 0,
              (try? file.seek(toOffset: UInt64(storage.offset))) != nil,
              let header = try? file.read(upToCount: 2),
              let first = header.first else {
            return nil
        }
        let configuration = Int(first >> 3)
        let frameMilliseconds: Double = switch configuration {
        case ..<12: [10, 20, 40, 60][configuration % 4]
        case ..<16: [10, 20][configuration % 2]
        default: [2.5, 5, 10, 20][configuration % 4]
        }
        let frameCount = switch first & 3 {
        case 0: 1
        case 3: Int((header.last ?? 0) & 63)
        default: 2
        }
        return frameMilliseconds * Double(frameCount) / 1_000
    }
}
