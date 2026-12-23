import AppKit
import AVFoundation
import DSWaveformImage

/// Waveform visualization at the bottom of the left panel.
/// Uses DSWaveformImage for rendering. Click to seek.
class WaveformView: NSView {
    var onSeek: ((Double) -> Void)?

    private let waveformImageView = NSImageView()
    private let cutMarkerOverlay = CutMarkerOverlayView()
    private let cursorView = NSView()
    private let topDivider = NSView()
    private var totalDuration: Double = 0
    private var waveformTask: Task<Void, Never>?
    private var cursorLeadingConstraint: NSLayoutConstraint?

    /// Audio is analysed once at this resolution and resampled to the pixel
    /// width of the strip whenever it is laid out.
    private nonisolated static let analysisSampleCount = 4000
    private var sourceSamples: [Float] = []
    private var renderedSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    deinit {
        waveformTask?.cancel()
    }

    private func setup() {
        wantsLayer = true
        layer?.backgroundColor = Theme.surface2.cgColor

        // Waveform image
        waveformImageView.imageScaling = .scaleAxesIndependently
        waveformImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(waveformImageView)

        cutMarkerOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cutMarkerOverlay)

        // Cursor line
        cursorView.wantsLayer = true
        cursorView.layer?.backgroundColor = Theme.waveformCursor.cgColor
        cursorView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cursorView)

        topDivider.wantsLayer = true
        topDivider.layer?.backgroundColor = Theme.divider.cgColor
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topDivider)

        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: topAnchor),
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            waveformImageView.topAnchor.constraint(equalTo: topAnchor),
            waveformImageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            waveformImageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            waveformImageView.bottomAnchor.constraint(equalTo: bottomAnchor),

            cutMarkerOverlay.topAnchor.constraint(equalTo: topAnchor),
            cutMarkerOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            cutMarkerOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            cutMarkerOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            cursorView.topAnchor.constraint(equalTo: topAnchor),
            cursorView.bottomAnchor.constraint(equalTo: bottomAnchor),
            cursorView.widthAnchor.constraint(equalToConstant: 1.5),
        ])
        let cursorLeading = cursorView.leadingAnchor.constraint(equalTo: leadingAnchor)
        cursorLeading.isActive = true
        cursorLeadingConstraint = cursorLeading
    }

    /// Whether a rendered waveform image is currently installed.
    var hasRenderedWaveform: Bool {
        waveformImageView.image != nil
    }

    /// Show canonical removed source-time ranges over the source waveform.
    func updateDeletedRanges(_ ranges: [TimeRange], duration: Double) {
        totalDuration = duration
        cutMarkerOverlay.update(ranges: ranges, duration: duration)
    }

    /// Analyse the audio once; rendering happens at the strip's pixel width in `layout()`.
    func loadAudio(url: URL, duration: Double) {
        totalDuration = duration
        waveformTask?.cancel()
        sourceSamples = []
        renderedSize = .zero
        waveformImageView.image = nil

        waveformTask = Task { [weak self] in
            do {
                let samples = try await Self.analyzeAudio(at: url, duration: duration)
                try Task.checkCancellation()
                self?.sourceSamples = samples
                self?.renderedSize = .zero
                self?.renderWaveformIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                // Silently fail — waveform is not critical
            }
        }
    }

    override func layout() {
        super.layout()
        renderWaveformIfNeeded()
    }

    /// The drawer only renders when it receives exactly one sample per pixel, so
    /// the analysed samples are resampled to `width × scale` before each render.
    private func renderWaveformIfNeeded() {
        guard !sourceSamples.isEmpty, bounds.width >= 1, bounds.height >= 1 else { return }
        let size = bounds.size
        guard size != renderedSize else { return }

        let scale = window?.backingScaleFactor ?? 2
        let pixelCount = max(1, Int(size.width * scale))
        let samples = Self.resample(sourceSamples, to: pixelCount)
        let configuration = Waveform.Configuration(
            size: size,
            backgroundColor: .clear,
            style: .striped(
                .init(
                    color: Theme.waveformBar,
                    width: 2,
                    spacing: 1
                )
            ),
            scale: scale,
            verticalScalingFactor: 0.8
        )
        let drawer = WaveformImageDrawer()
        guard let image = drawer.waveformImage(
            from: samples,
            with: configuration,
            renderer: LinearWaveformRenderer()
        ) else {
            return
        }
        waveformImageView.image = image
        renderedSize = size
    }

    /// Amplitudes across `duration`, from 0 (loudest) to 1 (silent).
    nonisolated static func analyzeAudio(at url: URL, duration: Double) async throws -> [Float] {
        let samples = try await WaveformAnalyzer().samples(
            fromAudioAt: url,
            count: analysisSampleCount
        )
        let asset = AVURLAsset(url: url)
        guard duration > 0,
              let track = try await asset.loadTracks(withMediaType: .audio).first,
              case let soundRanges = try await track.soundRanges(),
              case let mediaStart = try await asset.mediaStart().seconds,
              soundRanges.count > 1 || mediaStart > 0 else {
            return samples
        }

        // The analyser closes up dropouts and counts from the asset's zero, so put
        // each part back where it belongs.
        let count = Double(samples.count)
        let samplesPerSecond = try await count / track.load(.timeRange).duration.seconds
        var placed = [Float](repeating: 1, count: samples.count)
        var soundBefore = 0.0
        for range in soundRanges {
            let start = range.start.seconds - mediaStart
            let first = max(0, Int((start / duration * count).rounded(.up)))
            let end = min(samples.count, Int(((range.end.seconds - mediaStart) / duration * count).rounded(.up)))
            for index in first..<max(first, end) {
                let time = soundBefore + Double(index) / count * duration - start
                placed[index] = samples[min(samples.count - 1, Int(time * samplesPerSecond))]
            }
            soundBefore += range.duration.seconds
        }
        return placed
    }

    /// Averages the analysed samples into `count` buckets.
    static func resample(_ samples: [Float], to count: Int) -> [Float] {
        guard count > 0, !samples.isEmpty else { return [] }
        var result: [Float] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let start = min(index * samples.count / count, samples.count - 1)
            let end = min(max(start + 1, (index + 1) * samples.count / count), samples.count)
            let bucket = samples[start..<end]
            result.append(bucket.reduce(0, +) / Float(bucket.count))
        }
        return result
    }

    /// Update cursor position to match current playback time.
    func updateCursor(time: Double) {
        guard totalDuration > 0, bounds.width > 0 else { return }
        let fraction = max(0, min(1, time / totalDuration))
        cursorLeadingConstraint?.constant = CGFloat(fraction) * bounds.width
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = Theme.surface2.cgColor
        topDivider.layer?.backgroundColor = Theme.divider.cgColor
        cursorView.layer?.backgroundColor = Theme.waveformCursor.cgColor
    }

    // MARK: - Click to Seek

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location), bounds.width > 0, totalDuration > 0 else { return }

        let fraction = Double(location.x / bounds.width)
        let seekTime = fraction * totalDuration
        onSeek?(seekTime)
    }
}

private final class CutMarkerOverlayView: NSView {
    private var ranges: [TimeRange] = []
    private var totalDuration: Double = 0

    override var isOpaque: Bool { false }

    func update(ranges: [TimeRange], duration: Double) {
        self.ranges = ranges
        totalDuration = duration
        let countDescription = ranges.count == 1 ? "1 removed range" : "\(ranges.count) removed ranges"
        setAccessibilityLabel("\(countDescription) on source waveform")
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard totalDuration > 0, bounds.width > 0 else { return }
        let x = { (time: Double) in CGFloat(max(0, min(1, time / self.totalDuration))) * self.bounds.width }
        let blockRect = { (start: Double, end: Double) in
            NSRect(x: x(start), y: 5, width: max(2, x(end) - x(start)), height: self.bounds.height - 10)
        }

        // Kept ranges read as blocks over the waveform, separated by the cuts.
        var keptStart = 0.0
        let keptFill = NSColor(red: 0.27, green: 0.4, blue: 0.62, alpha: 0.28)
        let keptEdge = NSColor(red: 0.36, green: 0.5, blue: 0.75, alpha: 0.7)
        for range in ranges + [TimeRange(start: totalDuration, end: totalDuration)] {
            if range.start > keptStart + 0.01 {
                let path = NSBezierPath(roundedRect: blockRect(keptStart, range.start).insetBy(dx: 1, dy: 0), xRadius: 3, yRadius: 3)
                keptFill.setFill(); path.fill()
                keptEdge.setStroke(); path.lineWidth = 1; path.stroke()
            }
            keptStart = max(keptStart, range.end)
        }

        // Cuts: hatched red with solid edges, never narrower than 2 pt.
        for range in ranges {
            let rect = blockRect(range.start, range.end)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            Theme.error.withAlphaComponent(0.1).setFill()
            rect.fill()
            let hatch = NSBezierPath()
            var hx = rect.minX - rect.height
            while hx < rect.maxX {
                hatch.move(to: NSPoint(x: hx, y: rect.minY))
                hatch.line(to: NSPoint(x: hx + rect.height, y: rect.maxY))
                hx += 6
            }
            Theme.error.withAlphaComponent(0.35).setStroke()
            hatch.lineWidth = 1.5
            hatch.stroke()
            NSGraphicsContext.restoreGraphicsState()
            Theme.error.withAlphaComponent(0.75).setFill()
            NSRect(x: rect.minX, y: rect.minY, width: 1, height: rect.height).fill()
            NSRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
        }
    }
}
