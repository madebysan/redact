import Foundation

/// A temporary, decoded copy of a file's audio for the preview to play. It sits on
/// the transcript's clock, with silence where the sound is missing.
actor DecodedPreviewAudio {
    /// One folder per running Redact, so clearing leftovers cannot touch a copy in use.
    private static let folder: URL = {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("redact-preview-audio", isDirectory: true)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
            guard let owner = pid_t(name), kill(owner, 0) == -1, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        return root.appendingPathComponent(String(getpid()), isDirectory: true)
    }()

    private var workspace: TemporaryWorkspace?
    private var copy: (sourceURL: URL, url: URL)?

    init() {
        _ = Self.folder
    }

    deinit {
        try? workspace?.cleanup()
    }

    func url(for sourceURL: URL) -> URL? {
        copy?.sourceURL == sourceURL ? copy?.url : nil
    }

    func prepare(from sourceURL: URL) async -> Bool {
        guard let newWorkspace = try? TemporaryWorkspace.create(in: Self.folder) else { return false }
        do {
            let url = try newWorkspace.fileURL(named: "audio.m4a")
            try await FFmpegService().decodeAudio(
                from: sourceURL.path,
                outputPath: url.path,
                operation: ProcessOperation()
            )
            try Task.checkCancellation()
            discard()
            workspace = newWorkspace
            copy = (sourceURL, url)
            return true
        } catch {
            try? newWorkspace.cleanup()
            return false
        }
    }

    func discard() {
        try? workspace?.cleanup()
        workspace = nil
        copy = nil
    }
}
