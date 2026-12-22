import AppKit
import AVFoundation
import Foundation
import Testing
@testable import Redact

@MainActor
@Test func redactDocumentUsesNativeDirtyTrackingAndAutosave() {
    let document = RedactDocument()

    #expect(RedactDocument.autosavesInPlace)
    #expect(!document.isDocumentEdited)

    document.updateChangeCount(.changeDone)
    #expect(document.isDocumentEdited)

    document.updateChangeCount(.changeUndone)
    #expect(!document.isDocumentEdited)
}

@MainActor
@Test func redactDocumentWritesCanonicalVersionTwoData() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("redact-document-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let mediaURL = directory.appendingPathComponent("source.mov")
    try Data("media".utf8).write(to: mediaURL)
    let projectURL = directory.appendingPathComponent("project.rdt")
    let document = RedactDocument()
    document.fileURL = projectURL
    document.setSourceMediaURL(mediaURL)
    document.project.setTranscript(
        RawTranscript(
            segments: [
                RawSegment(
                    id: 0,
                    words: [
                        RawWord(word: "hello", start: 0, end: 0.5, confidence: 0.9),
                    ]
                ),
            ],
            language: "en",
            duration: 1
        )
    )

    let data = try document.data(ofType: RedactDocument.typeIdentifier)
    let decoded = try ProjectFileCodec.decode(data)

    #expect(decoded.version == 2)
    #expect(decoded.media.fingerprint != nil)
    #expect(decoded.media.relativePath == "source.mov")
    #expect(decoded.transcript.words.map(\.text) == ["hello"])

    try FileManager.default.removeItem(at: mediaURL)
    let recoveryData = try document.data(ofType: RedactDocument.typeIdentifier)
    #expect(try ProjectFileCodec.decode(recoveryData).transcript == decoded.transcript)
}

@MainActor
@Test func redactDocumentSaveAsUsesDestinationForRelativeMediaReference() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("redact-save-as-tests-" + UUID().uuidString, isDirectory: true)
    let mediaDirectory = directory.appendingPathComponent("Media", isDirectory: true)
    try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let mediaURL = mediaDirectory.appendingPathComponent("source.mov")
    try Data("media".utf8).write(to: mediaURL)
    let projectURL = directory.appendingPathComponent("project.rdt")
    let document = RedactDocument()
    document.setSourceMediaURL(mediaURL)
    document.project.setTranscript(
        RawTranscript(
            segments: [
                RawSegment(
                    id: 0,
                    words: [
                        RawWord(word: "hello", start: 0, end: 0.5, confidence: 0.9),
                    ]
                ),
            ],
            language: "en",
            duration: 1
        )
    )
    document.updateChangeCount(.changeDone)

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        document.save(
            to: projectURL,
            ofType: RedactDocument.typeIdentifier,
            for: .saveAsOperation
        ) { error in
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    let decoded = try ProjectFileCodec.decode(Data(contentsOf: projectURL))
    #expect(decoded.media.relativePath == "Media/source.mov")
    #expect(document.fileURL == projectURL)
    #expect(!document.isDocumentEdited)
}

/// AppKit reopens a never-saved project from its autosaved draft. `fileURL` is
/// nil and the contents live at `autosavedContentsFileURL`.
@MainActor
@Test func recoveredUnsavedDraftReopensWithItsTranscriptCutsAndMedia() async throws {
    let fixture = try DraftFixture()
    defer { fixture.remove() }

    let document = try RedactDocument(
        for: nil,
        withContentsOf: fixture.draftURL,
        ofType: RedactDocument.typeIdentifier
    )
    #expect(document.fileURL == nil)
    #expect(document.isDocumentEdited)
    #expect(!document.hasUnautosavedChanges)
    document.makeWindowControllers()
    defer { document.close() }
    try await waitForTranscript(in: document)

    #expect(document.project.allWords.map(\.word) == ["alpha", "bravo", "charlie"])
    #expect(document.project.editDecisionList.deletedWordIDs == ["w_1"])
    #expect(document.project.appState == .editing)
    #expect(document.project.filePath.map(resolvedPath) == resolvedPath(fixture.mediaURL.path))
    #expect(document.fileURL == nil)
    #expect(document.isDocumentEdited)

    // Edit, autosave the draft again, then save it as a real project.
    document.project.setWords(["w_2"], deleted: true)
    document.updateChangeCount(.changeDone)
    try await save(document, to: fixture.draftURL, for: .autosaveElsewhereOperation)
    let redraft = try ProjectFileCodec.decode(Data(contentsOf: fixture.draftURL))
    #expect(redraft.edits.deletedWordIDs == ["w_1", "w_2"])
    #expect(document.fileURL == nil)

    try await save(document, to: fixture.projectURL, for: .saveAsOperation)
    let saved = try ProjectFileCodec.decode(Data(contentsOf: fixture.projectURL))
    #expect(saved.edits.deletedWordIDs == ["w_1", "w_2"])
    #expect(saved.media.relativePath == "source.wav")
    #expect(saved.media.fingerprint == redraft.media.fingerprint)
    #expect(document.fileURL == fixture.projectURL)
    #expect(!document.isDocumentEdited)
}

@MainActor
@Test func savedProjectReopensAtItsOwnFile() async throws {
    let fixture = try DraftFixture()
    defer { fixture.remove() }
    try FileManager.default.moveItem(at: fixture.draftURL, to: fixture.projectURL)

    let document = RedactDocument()
    try document.load(from: fixture.projectURL)
    document.makeWindowControllers()
    defer { document.close() }
    try await waitForTranscript(in: document)

    #expect(document.fileURL == fixture.projectURL)
    #expect(!document.isDocumentEdited)
    #expect(document.project.editDecisionList.deletedWordIDs == ["w_1"])
    #expect(document.project.filePath.map(resolvedPath) == resolvedPath(fixture.mediaURL.path))
}

@MainActor
private struct DraftFixture {
    let directory: URL
    let mediaURL: URL
    let draftURL: URL
    let projectURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("redact-draft-tests-" + UUID().uuidString, isDirectory: true)
        let draftDirectory = directory.appendingPathComponent("Autosave", isDirectory: true)
        try FileManager.default.createDirectory(
            at: draftDirectory,
            withIntermediateDirectories: true
        )
        mediaURL = directory.appendingPathComponent("source.wav")
        draftURL = draftDirectory.appendingPathComponent("Unsaved Redact Project.rdt")
        projectURL = directory.appendingPathComponent("project.rdt")

        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        try AVAudioFile(forWriting: mediaURL, settings: format.settings).write(from: buffer)

        let original = RedactDocument()
        original.setSourceMediaURL(mediaURL)
        original.project.setTranscript(
            RawTranscript(
                segments: [
                    RawSegment(id: 0, words: ["alpha", "bravo", "charlie"].enumerated().map {
                        RawWord(
                            word: $0.element,
                            start: Double($0.offset),
                            end: Double($0.offset) + 0.5,
                            confidence: 1
                        )
                    }),
                ],
                language: "en",
                duration: 3
            )
        )
        original.project.setWords(["w_1"], deleted: true)
        try original.data(ofType: RedactDocument.typeIdentifier).write(to: draftURL)
    }

    nonisolated func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private func resolvedPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

@MainActor
private func waitForTranscript(in document: RedactDocument) async throws {
    for _ in 0..<200 where !document.project.hasEditableTranscript {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(document.project.hasEditableTranscript, "The window never received the project")
}

@MainActor
private func save(
    _ document: RedactDocument,
    to url: URL,
    for operation: NSDocument.SaveOperationType
) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        document.save(to: url, ofType: RedactDocument.typeIdentifier, for: operation) { error in
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }
}

@Test func projectMediaReferenceUsesRelativeFallbackAndFingerprint() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("redact-reference-tests-" + UUID().uuidString, isDirectory: true)
    let mediaDirectory = directory.appendingPathComponent("Media", isDirectory: true)
    try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let mediaURL = mediaDirectory.appendingPathComponent("source.mov")
    try Data("media".utf8).write(to: mediaURL)
    let projectURL = directory.appendingPathComponent("project.rdt")
    let reference = ProjectMediaReference(
        displayName: "source.mov",
        fingerprint: try MediaFingerprint.make(for: mediaURL),
        relativePath: "Media/source.mov",
        bookmarkData: nil
    )

    #expect(reference.resolvedURL(relativeTo: projectURL) == mediaURL)

    try Data("different media".utf8).write(to: mediaURL)
    #expect(reference.resolvedURL(relativeTo: projectURL) == nil)
}
