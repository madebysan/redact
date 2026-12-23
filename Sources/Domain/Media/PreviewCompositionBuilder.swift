import AVFoundation
import Foundation

enum PreviewCompositionError: LocalizedError, Equatable {
    case noMediaTracks
    case couldNotCreateTrack

    var errorDescription: String? {
        switch self {
        case .noMediaTracks:
            return "The selected file has no audio or video track for preview."
        case .couldNotCreateTrack:
            return "Redact could not create the edited preview track."
        }
    }
}

/// The builder stops mutating the composition before this value crosses back to MainActor.
/// AVAsset does not declare Sendable, so this wrapper records that ownership boundary.
struct PreparedPreview: @unchecked Sendable {
    let asset: AVAsset
}

protocol PreviewCompositionBuilding: Sendable {
    func build(sourceURL: URL, keptRanges: [TimeRange]) async throws -> PreparedPreview

    /// Whether playing the file directly would leave the transcript's clock.
    func needsComposition(sourceURL: URL) async -> Bool

    /// Decodes audio that `build` could not place otherwise. Returns whether a
    /// preview built before this should be built again.
    func prepareAudio(sourceURL: URL) async -> Bool
    func discardPreparedAudio() async
}

extension PreviewCompositionBuilding {
    func needsComposition(sourceURL: URL) async -> Bool { false }
    func prepareAudio(sourceURL: URL) async -> Bool { false }
    func discardPreparedAudio() async {}
}

struct AVPreviewCompositionBuilder: PreviewCompositionBuilding, Sendable {
    private let decodedAudio = DecodedPreviewAudio()

    func needsComposition(sourceURL: URL) async -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        if let start = try? await asset.mediaStart(), start > .zero { return true }
        for track in (try? await asset.loadTracks(withMediaType: .audio)) ?? [] {
            // Opus plays directly until `prepareAudio` has found dropouts and decoded it.
            if await track.isOpus {
                if await decodedAudio.url(for: sourceURL) != nil { return true }
                continue
            }
            if let ranges = try? await track.soundRanges(), ranges.count > 1 { return true }
        }
        return false
    }

    /// AVFoundation can play the sound after a dropout in Opus seconds early,
    /// wherever the pieces are cut.
    func prepareAudio(sourceURL: URL) async -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              tracks.count == 1,
              await tracks[0].isOpus,
              let ranges = try? await tracks[0].soundRanges(),
              ranges.count > 1 else {
            return false
        }
        return await decodedAudio.prepare(from: sourceURL)
    }

    func discardPreparedAudio() async {
        await decodedAudio.discard()
    }

    func build(sourceURL: URL, keptRanges: [TimeRange]) async throws -> PreparedPreview {
        try Task.checkCancellation()
        let sourceAsset = AVURLAsset(url: sourceURL)
        let decodedAsset = await decodedAudio.url(for: sourceURL).map { AVURLAsset(url: $0) }
        let mediaStart: CMTime
        let sourceDuration: CMTime
        let tracks: [AVAssetTrack]

        do {
            mediaStart = try await sourceAsset.mediaStart()
            sourceDuration = try await sourceAsset.load(.duration) - mediaStart
            let videoTracks = try await sourceAsset.loadTracks(withMediaType: .video)
            let audioTracks = try await (decodedAsset ?? sourceAsset).loadTracks(withMediaType: .audio)
            tracks = videoTracks + audioTracks
        } catch {
            throw PreviewCompositionError.noMediaTracks
        }

        guard sourceDuration.isNumeric,
              sourceDuration.seconds.isFinite,
              sourceDuration.seconds > 0,
              !tracks.isEmpty else {
            throw PreviewCompositionError.noMediaTracks
        }

        let composition = AVMutableComposition()
        for sourceTrack in tracks {
            try Task.checkCancellation()
            let isDecodedAudio = decodedAsset != nil && sourceTrack.mediaType == .audio
            let trackStart = isDecodedAudio ? .zero : mediaStart
            let isOpus = await sourceTrack.isOpus
            let contentRanges = sourceTrack.mediaType == .audio && !isOpus
                ? try await sourceTrack.soundRanges()
                : [try await sourceTrack.load(.timeRange)]
            guard let compositionTrack = composition.addMutableTrack(
                withMediaType: sourceTrack.mediaType,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw PreviewCompositionError.couldNotCreateTrack
            }

            if sourceTrack.mediaType == .video {
                compositionTrack.preferredTransform = try await sourceTrack.load(.preferredTransform)
            }

            var editedCursor = CMTime.zero
            for range in keptRanges {
                try Task.checkCancellation()
                let keptTimeRange = clampedTimeRange(
                    range,
                    sourceDuration: sourceDuration
                )
                guard keptTimeRange.duration > .zero else { continue }
                let trackRange = CMTimeRange(
                    start: keptTimeRange.start + trackStart,
                    duration: keptTimeRange.duration
                )
                for contentRange in contentRanges {
                    let sourceRange = CMTimeRangeGetIntersection(
                        trackRange,
                        otherRange: contentRange
                    )
                    guard sourceRange.isValid, !sourceRange.isEmpty else { continue }
                    let trackOffset = CMTimeSubtract(
                        sourceRange.start,
                        trackRange.start
                    )
                    try compositionTrack.insertTimeRange(
                        sourceRange,
                        of: sourceTrack,
                        at: CMTimeAdd(editedCursor, trackOffset)
                    )
                }
                editedCursor = CMTimeAdd(editedCursor, keptTimeRange.duration)
            }
        }

        return PreparedPreview(asset: composition)
    }

    private func clampedTimeRange(
        _ range: TimeRange,
        sourceDuration: CMTime
    ) -> CMTimeRange {
        let durationSeconds = max(0, sourceDuration.seconds)
        let start = max(0, min(range.start, durationSeconds))
        let end = max(start, min(range.end, durationSeconds))
        let timeScale = sourceDuration.timescale > 0 ? sourceDuration.timescale : 600
        return CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: timeScale),
            duration: CMTime(seconds: end - start, preferredTimescale: timeScale)
        )
    }
}
