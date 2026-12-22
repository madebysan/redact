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

    /// Whether playing the file directly would close up a dropout in its audio.
    func audioHasDropouts(sourceURL: URL) async -> Bool
}

extension PreviewCompositionBuilding {
    func audioHasDropouts(sourceURL: URL) async -> Bool { false }
}

struct AVPreviewCompositionBuilder: PreviewCompositionBuilding, Sendable {
    func audioHasDropouts(sourceURL: URL) async -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        for track in (try? await asset.loadTracks(withMediaType: .audio)) ?? [] {
            if let ranges = try? await track.soundRanges(), ranges.count > 1 { return true }
        }
        return false
    }

    func build(sourceURL: URL, keptRanges: [TimeRange]) async throws -> PreparedPreview {
        try Task.checkCancellation()
        let sourceAsset = AVURLAsset(url: sourceURL)
        let sourceDuration: CMTime
        let tracks: [AVAssetTrack]

        do {
            sourceDuration = try await sourceAsset.load(.duration)
            let videoTracks = try await sourceAsset.loadTracks(withMediaType: .video)
            let audioTracks = try await sourceAsset.loadTracks(withMediaType: .audio)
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
            let contentRanges = sourceTrack.mediaType == .audio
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
                for contentRange in contentRanges {
                    let sourceRange = CMTimeRangeGetIntersection(
                        keptTimeRange,
                        otherRange: contentRange
                    )
                    guard sourceRange.isValid, !sourceRange.isEmpty else { continue }
                    let trackOffset = CMTimeSubtract(
                        sourceRange.start,
                        keptTimeRange.start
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
