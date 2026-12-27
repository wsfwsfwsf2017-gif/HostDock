import AppKit
import Foundation
import HostDockCore
import SwiftUI
import Testing
@testable import HostDock

@MainActor
private struct EditorFixture {
    let fixture: SessionFixture
    let app: AppModel
    let session: SessionModel
    let doc: RemoteDocument
    let drafts: EditDraftStore
    let original: Data
    let a: URL
    let b: URL

    init(store: any FileStore = LocalFileStore()) async throws {
        let fixture = try SessionFixture()
        self.fixture = fixture
        a = URL(fileURLWithPath: fixture.remote(0)).appendingPathComponent("payload.txt")
        b = a.deletingLastPathComponent().appendingPathComponent("B.txt")
        original = try Data(contentsOf: a)
        drafts = EditDraftStore(directory: fixture.root.appendingPathComponent("drafts"))
        let app = fixture.app(transports: [FakeSessionConnection(home: fixture.remote(0), store: store)],
                              editors: RemoteEditors(drafts: drafts))
        self.app = app
        let session = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
        self.session = session
        try await waitUntil { session.connected && !session.connecting }
        doc = try RemoteDocument(session: session, path: a.path, contents: original, drafts: drafts, editors: app.editors)
    }

    func finish() async {
        await app.shutdown()
        fixture.clean()
    }

    var backups: [URL] {
        get throws {
            try FileManager.default.contentsOfDirectory(at: b.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".hostdock-backup-") }
        }
    }
}

@MainActor
@Suite(.serialized)
struct EditorRecoveryTests {
    @Test func saveAsOnlyReplacesConfirmedTargetAndKeepsLaterEdits() async throws {
        let gate = TestGate()
        let f = try await EditorFixture(store: GatedFileStore(gate: gate))
        f.doc.text = "edited A"
        let before = Data("original B".utf8)
        try before.write(to: f.b)
        #expect(await !f.doc.save(as: f.b.path))
        let cancelled = try #require(f.doc.pendingReplacement)
        #expect(cancelled.entry.path == f.b.path && !f.doc.conflict)
        f.doc.cancelReplacement()
        #expect(await !f.doc.confirmReplacement(cancelled))
        #expect(try Data(contentsOf: f.b) == before)
        #expect(try Data(contentsOf: f.a) == f.original)
        #expect(await !f.doc.save(as: f.b.path))
        let request = try #require(f.doc.pendingReplacement)
        let oldKey = f.doc.key
        let save = Task { await f.doc.confirmReplacement(request) }
        try await waitUntil { f.session.transferring }
        f.doc.text = "typed while saving"
        let other = try RemoteDocument(session: f.session, path: f.a.path + ".another", contents: f.original,
                                       drafts: f.drafts, editors: f.app.editors)
        #expect(await !other.save(as: f.b.path))
        #expect(other.pendingReplacement == nil)
        await gate.open()
        #expect(await save.value)
        #expect(try Data(contentsOf: f.a) == f.original)
        #expect(try Data(contentsOf: f.b) == Data("edited A".utf8))
        #expect(try f.backups.count == 1)
        let backup = try #require(f.backups.first)
        #expect(try Data(contentsOf: backup) == before)
        #expect(f.doc.path == f.b.path && f.doc.isDirty)
        #expect(try f.drafts.load(f.doc.key)?.contents == Data("typed while saving".utf8))
        #expect(try f.drafts.load(oldKey) == nil)
        await f.finish()
    }

    @Test(arguments: ["different", "missing", "draft", "reconnect"])
    func staleConfirmationsCannotOverwriteEitherPath(reason: String) async throws {
        let f = try await EditorFixture()
        f.doc.text = "edited A"
        let before = Data("before".utf8)
        try before.write(to: f.b)
        #expect(await !f.doc.save(as: f.b.path))
        let request = try #require(f.doc.pendingReplacement)
        let key = RemoteDocument.key(identity: f.doc.identity, path: f.b.path)
        switch reason {
        case "different":
            try Data("after!".utf8).write(to: f.b)
            if let mtime = request.entry.modified {
                try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: f.b.path)
            }
        case "missing": try FileManager.default.removeItem(at: f.b)
        case "draft": try f.drafts.save(.init(contents: Data("draft B".utf8), baseline: ""), key: key)
        default:
            await f.session.shutdown()
            f.session.connect(profile: f.session.profile, password: "synthetic", rememberPassword: false)
            try await waitUntil { f.session.connected && !f.session.connecting }
        }
        #expect(await !f.doc.confirmReplacement(request))
        #expect(f.doc.pendingReplacement == nil && !f.doc.conflict)
        #expect(f.doc.path == f.a.path && f.doc.text == "edited A")
        #expect(try Data(contentsOf: f.a) == f.original)
        if reason == "missing" { #expect(!FileManager.default.fileExists(atPath: f.b.path)) }
        else { #expect(try Data(contentsOf: f.b) == (reason == "different" ? Data("after!".utf8) : before)) }
        if reason == "draft" { #expect(try f.drafts.load(key)?.contents == Data("draft B".utf8)) }
        #expect(try f.backups.isEmpty)
        await f.finish()
    }

    @Test func unsafeTargetsAreNotOfferedForReplacementAndNewFileStillWorks() async throws {
        let f = try await EditorFixture()
        f.doc.text = "edited A"
        try FileManager.default.createSymbolicLink(at: f.b, withDestinationURL: f.a)
        #expect(await !f.doc.save(as: f.b.path))
        #expect(f.doc.pendingReplacement == nil)
        try FileManager.default.removeItem(at: f.b)
        try Data(repeating: 65, count: RemoteDocument.sizeLimit + 1).write(to: f.b)
        #expect(await !f.doc.save(as: f.b.path))
        #expect(f.doc.pendingReplacement == nil)
        try FileManager.default.removeItem(at: f.b)
        #expect(await f.doc.save(as: f.b.path))
        #expect(f.doc.path == f.b.path && !f.doc.isDirty)
        #expect(try Data(contentsOf: f.a) == f.original)
        #expect(try Data(contentsOf: f.b) == Data("edited A".utf8))
        #expect(try f.backups.isEmpty)
        await f.finish()
    }

    @Test(arguments: [false, true])
    func simultaneousTargetCreationOrChangeStopsStagedSave(existing: Bool) async throws {
        let gate = TestGate()
        let f = try await EditorFixture(store: GatedFileStore(gate: gate))
        f.doc.text = "edited A"
        let save: Task<Bool, Never>
        if existing {
            try Data("original".utf8).write(to: f.b)
            #expect(await !f.doc.save(as: f.b.path))
            let request = try #require(f.doc.pendingReplacement)
            save = Task { await f.doc.confirmReplacement(request) }
        } else { save = Task { await f.doc.save(as: f.b.path) } }
        for _ in 0..<200 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.entered)
        let changed = Data("external".utf8)
        try changed.write(to: f.b)
        await gate.open()
        #expect(await !save.value)
        #expect(f.doc.pendingReplacement == nil && !f.doc.conflict && f.doc.path == f.a.path)
        #expect(try Data(contentsOf: f.b) == changed)
        #expect(try Data(contentsOf: f.a) == f.original)
        #expect(try f.backups.isEmpty)
        #expect(try f.drafts.load(f.doc.key)?.contents == f.doc.encoded)
        await f.finish()
    }

    @Test(arguments: [false, true])
    func lateReloadDoesNotReplaceInputOrRemoveDraft(closing: Bool) async throws {
        let gate = TestGate()
        let f = try await EditorFixture(store: GatedFileStore(gate: TestGate(), readGate: gate))
        let reload = Task { await f.doc.reload() }
        try await waitUntil { f.doc.reloading }
        f.doc.text = "new input"
        try f.doc.persistDraft()
        f.doc.isClosing = closing
        await gate.open()
        await reload.value
        #expect(f.doc.text == "new input" && f.doc.isDirty)
        #expect(try f.drafts.load(f.doc.key)?.contents == f.doc.encoded)
        if !closing {
            await f.doc.reload()
            #expect(f.doc.encoded == f.original && !f.doc.isDirty)
            #expect(try f.drafts.load(f.doc.key) == nil)
        }
        await f.finish()
    }

    @Test func existingOversizedDraftCanBeExportedAndTrimmedWhileOriginalIsReadable() async throws {
        let f = try await EditorFixture()
        let bom = Data([0xef, 0xbb, 0xbf])
        let original = bom + Data("original\r\n".utf8)
        try original.write(to: f.a)
        let doc = try RemoteDocument(session: f.session, path: f.a.path, contents: original, drafts: f.drafts)
        doc.text = String(repeating: "A", count: RemoteDocument.sizeLimit - 4) + "\n"
        let expected = doc.encoded
        #expect(expected.count == RemoteDocument.sizeLimit + 1)
        #expect(await !doc.save())
        try doc.persistDraft()
        let restored = try RemoteDocument(session: f.session, path: f.a.path, contents: original, drafts: f.drafts)
        #expect(restored.encoded == original && restored.hasOversizedDraft)
        try restored.persistDraft()
        #expect(try f.drafts.load(doc.key)?.contents == expected)
        #expect(await !restored.save())
        try restored.exportDraft(to: f.b)
        #expect(try Data(contentsOf: f.b) == expected)
        try restored.recoverOversizedDraft()
        #expect(restored.encoded == expected && restored.isDirty)
        #expect(await !restored.save())
        restored.text = "reduced\n"
        #expect(await restored.save())
        #expect(try Data(contentsOf: f.a) == bom + Data("reduced\r\n".utf8))
        #expect(try f.drafts.load(doc.key) == nil)
        await f.finish()
    }
}

private struct FailingEditorStore: FileStore {
    enum Stage: CaseIterable { case backup, commit, disconnected }
    let stage: Stage
    private let base = LocalFileStore()
    func canonicalDirectory(at path: String) async throws -> String { try await base.canonicalDirectory(at: path) }
    func list(at path: String) async throws -> [FileEntry] { try await base.list(at: path) }
    func metadata(at path: String) async throws -> FileEntry? { try await base.metadata(at: path) }
    func createDirectory(at path: String) async throws { try await base.createDirectory(at: path) }
    func removeFile(at path: String) async throws { try await base.removeFile(at: path) }
    func openReader(at path: String) async throws -> any FileReader { try await base.openReader(at: path) }
    func createWriter(at path: String) async throws -> any FileWriter { try await base.createWriter(at: path) }
    func setPermissions(_ permissions: UInt32, at path: String) async throws { try await base.setPermissions(permissions, at: path) }
    func move(from: String, to: String) async throws {
        if stage == .backup && to.contains(".hostdock-backup-") { throw HostDockError("synthetic backup failure") }
        if from.hasSuffix(".part") {
            if stage == .disconnected { throw FileConnectionFailure.closed }
            throw HostDockError("synthetic commit failure")
        }
        try await base.move(from: from, to: to)
    }
}

extension EditorRecoveryTests {
    @Test(arguments: FailingEditorStore.Stage.allCases)
    fileprivate func failedSaveAsKeepsAAndRecoversOrPreservesB(stage: FailingEditorStore.Stage) async throws {
        let f = try await EditorFixture(store: FailingEditorStore(stage: stage))
        f.doc.text = "edited A"
        let originalB = Data("before B".utf8)
        try originalB.write(to: f.b)
        #expect(await !f.doc.save(as: f.b.path))
        let request = try #require(f.doc.pendingReplacement)
        #expect(await !f.doc.confirmReplacement(request))
        #expect(f.doc.path == f.a.path && f.doc.isDirty)
        #expect(try Data(contentsOf: f.a) == f.original)
        #expect(try f.drafts.load(f.doc.key)?.contents == f.doc.encoded)
        if stage == .disconnected {
            #expect(f.session.fileQueue.paused && f.session.fileQueue.jobs.last?.state == .review)
            #expect(f.doc.status.contains("核对"))
            let backup = try #require(f.backups.first)
            #expect(try Data(contentsOf: backup) == originalB)
        } else {
            #expect(try Data(contentsOf: f.b) == originalB)
            #expect(try f.backups.isEmpty)
        }
        await f.finish()
    }
}

@MainActor
@Suite(.serialized)
struct EditorWindowRecoveryTests {
    @Test func quitCancellationRestoresEditingBeforeAndAfterDisconnect() async throws {
        let f = try await EditorFixture()
        let editors = f.app.editors
        defer { editors.closeAll() }
        let entry = try #require(f.session.remote.roots.first?.entry)
        try await editors.open(entry, session: f.session)
        let document = try #require(NSApp.windows.compactMap {
            ($0.contentView as? NSHostingView<RemoteEditorView>)?.rootView.document
        }.first { $0.session === f.session })
        document.text = "quit now"
        do {
            try await editors.prepareForQuit {
                #expect(document.isClosing)
                throw HostDockError("synthetic AI flush failure")
            }
            Issue.record("预期刷盘失败")
        } catch { #expect(error is HostDockError) }
        #expect(!document.isClosing && document.isDirty)
        document.text = "saved after quit cancelled"
        #expect(await document.save())
        #expect(try Data(contentsOf: f.a) == document.encoded)
        document.text = "offline"
        try await editors.prepareForQuit {}
        await f.app.shutdown()
        editors.cancelQuit()
        f.app.cancelShutdown()
        #expect(!document.isClosing && !document.session.connected)
        document.text = "edited offline"
        try document.persistDraft()
        #expect(try f.drafts.load(document.key)?.contents == document.encoded)
        #expect(await !document.save())
        await f.finish()
    }

    @Test func saveAsRejectsOpeningAndAlreadyOpenEditors() async throws {
        let gate = TestGate()
        let f = try await EditorFixture(store: GatedFileStore(gate: TestGate(), readGate: gate))
        let editors = f.app.editors
        defer { editors.closeAll() }
        let originalB = Data("before B".utf8)
        try originalB.write(to: f.b)
        let entry = try #require(try await LocalFileStore().metadata(at: f.b.path))
        let opening = Task { try await editors.open(entry, session: f.session) }
        for _ in 0..<100 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.entered)
        #expect(await !f.doc.save(as: f.b.path))
        #expect(f.doc.pendingReplacement == nil && f.doc.status.contains("窗口"))
        await gate.open()
        try await opening.value
        #expect(await !f.doc.save(as: f.b.path))
        #expect(f.doc.pendingReplacement == nil && f.doc.status.contains("窗口"))
        #expect(try Data(contentsOf: f.b) == originalB)
        await f.finish()
    }
}
