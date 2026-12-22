import AVFoundation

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

    /// Dropouts in media time, down to a single lost packet: playback closes up
    /// each one, so short dropouts add up. Anything shorter is timestamp jitter
    /// or a slightly slow clock, where splitting would only silence real sound.
    private func mediaDropouts(before mediaEnd: CMTime) async throws -> [CMTimeRange] {
        let (descriptions, hasCursors) = try await load(
            .formatDescriptions, .canProvideSampleCursors
        )
        guard hasCursors,
              let format = descriptions.first?.audioStreamBasicDescription,
              format.mFramesPerPacket > 0,
              format.mSampleRate > 0,
              let cursor = makeSampleCursorAtFirstSampleInDecodeOrder() else {
            return []
        }

        let packetDuration = Double(format.mFramesPerPacket) / format.mSampleRate
        var dropouts: [CMTimeRange] = []
        var time = cursor.presentationTimeStamp
        // Sound still missing since the last dropout; infinite once that is settled.
        var shortfall = Double.infinity
        // MP3 and FLAC cursors keep stepping past the end.
        while time < mediaEnd {
            try Task.checkCancellation()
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
}
