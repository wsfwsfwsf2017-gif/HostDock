import AppKit
import HostDockCore
import SwiftUI
import Testing
@testable import HostDock

@Suite(.serialized)
@MainActor
struct FileInteractionRepairTests {
    @Test func disconnectWithQueuedWorkRequiresConfirmationBoundToThoseJobs() async throws {
        let fixture = try SessionFixture()
        defer { fixture.clean() }
        let app = fixture.app(transports: [FakeSessionConnection(home: fixture.remote(0))])
        let session = try app.connect(profile: fixture.profiles[0], password: "test", rememberPassword: false)
        try await waitUntil { session.remote.directoryReady && session.connected }
        let gate = TestGate()
        let first = Task { try await session.runFileOperation("执行中") { try await gate.wait() } }
        try await waitUntil { session.fileQueue.running }
        session.requestDisconnect { count, finish in
            #expect(count == 1)
            finish(false)
        }
        #expect(session.connected && !session.disconnecting && session.transferring)
        var confirm: (@MainActor (Bool) -> Void)?
        session.requestDisconnect { _, finish in confirm = finish }
        let second = Task { try await session.runFileOperation("等待") { Issue.record("等待项不应执行") } }
        try await waitUntil { session.fileQueue.jobs.count == 2 }
        confirm?(true)
        #expect(!session.disconnecting)
        session.requestDisconnect { count, finish in
            #expect(count == 2)
            finish(true)
        }
        try await waitUntil { !session.connected && !session.disconnecting }
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(!session.fileQueue.hasWork && app.sessions.count == 1)
        await app.shutdown()
    }

    @Test func queuedFileDeletionNeverRecursesIntoReplacementDirectory() async throws {
        let fixture = try SessionFixture()
        defer { fixture.clean() }
        let app = fixture.app(transports: [FakeSessionConnection(home: fixture.remote(0))])
        let session = try app.connect(profile: fixture.profiles[0], password: "test", rememberPassword: false)
        try await waitUntil { session.remote.directoryReady && session.connected }
        let store = try #require(session.remote.store)
        let entry = try #require(session.remote.roots.first?.entry)
        let gate = TestGate()
        let busy = Task { try await session.runFileOperation("等待") { try await gate.wait() } }
        try await waitUntil { session.fileQueue.running }
        let deletion = Task { try await session.runFileOperation("删除", remotePaths: [entry.path]) {
            try await FileOperations.remove([entry], in: store)
        } }
        try await waitUntil { session.fileQueue.jobs.count == 2 }
        let path = URL(fileURLWithPath: entry.path)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let child = path.appendingPathComponent("keep")
        try Data("untouched".utf8).write(to: child)
        await gate.open()
        try await busy.value
        await #expect(throws: HostDockError.self) { try await deletion.value }
        #expect(session.fileQueue.jobs.last?.state == .failed)
        #expect(try Data(contentsOf: child) == Data("untouched".utf8))
        await app.shutdown()
    }

    @Test func expandedFolderRefreshRestoresOnlyExistingSelection() async throws {
        let fixture = try SessionFixture()
        defer { fixture.clean() }
        let folder = URL(fileURLWithPath: fixture.remote(0)).appendingPathComponent("folder")
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let child = nested.appendingPathComponent("first")
        try Data().write(to: child)
        let model = BrowserModel()
        await model.attach(store: LocalFileStore(), home: fixture.remote(0))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileBrowserPane(model: model, remote: true, subtitle: "test"))
        window.contentView = host
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let tree = try #require(outline(in: host))
        for index in 0..<2 {
            tree.expandItem(tree.item(atRow: index))
            try await waitUntil { tree.numberOfRows == 3 + index }
        }
        tree.selectRowIndexes([2], byExtendingSelection: false)
        #expect(model.selection == [child.path])
        try Data("updated".utf8).write(to: child)
        await model.refresh()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        #expect(tree.numberOfRows == 4 && tree.selectedRow == 2)
        #expect(model.selectedEntries.first?.size == 7 && model.selection == [child.path])
        try FileManager.default.removeItem(at: child)
        await model.refresh()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        #expect(tree.numberOfRows == 3 && tree.selectedRowIndexes.isEmpty)
        #expect(model.selection.isEmpty && model.selectedEntries.isEmpty)
    }

    @Test func pasteUsesOnlyASingleSelectedFolderAsDestination() {
        let directory = FileEntry(path: "/root/dir", kind: .directory)
        let file = FileEntry(path: "/root/item", kind: .file)
        #expect(FileActions.destination(for: [directory], in: "/root") == directory.path)
        for selection in [[], [file], [file, directory], [FileEntry(path: "/root/link", kind: .symbolicLink)]] {
            #expect(FileActions.destination(for: selection, in: "/root") == "/root")
        }
    }

    @Test func nativePasteAndMenuPasteUseTheSameSelectedFolder() async throws {
        let fixture = try SessionFixture()
        let original = FileClipboard.shared.item
        defer { FileClipboard.shared.item = original; fixture.clean() }
        let app = fixture.app(transports: [FakeSessionConnection(home: fixture.remote(0))])
        let session = try app.connect(profile: fixture.profiles[0], password: "test", rememberPassword: false)
        try await waitUntil { session.remote.directoryReady && session.local.directoryReady && session.connected }
        for remote in [false, true] {
            let target = remote ? session.remote : session.local
            let store = try #require(target.store)
            let folder = URL(fileURLWithPath: target.path).appendingPathComponent("selected")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let paths = ["/keyboard.txt", "/menu.txt"]
            for suffix in paths { try Data("copy".utf8).write(to: URL(fileURLWithPath: target.path + suffix)) }
            await target.refresh()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 520),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: FileBrowserPane(model: target, remote: remote, subtitle: "test", session: session))
            window.contentView = host
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let tree = try #require(outline(in: host))
            tree.selectRowIndexes([0], byExtendingSelection: false)
            #expect(target.selection == [folder.path])
            let actions = FileActions(session: session, remote: remote)
            let gate = TestGate()
            let prepareRead = target.prepareRead
            target.prepareRead = {
                try await gate.wait()
                return try await prepareRead?() ?? false
            }
            for suffix in paths {
                let entry = try #require(await store.metadata(at: target.path + suffix))
                try actions.putClipboard([entry], cut: false)
                let count = session.fileQueue.jobs.count
                let remoteRevision = session.remote.revision
                if suffix == paths.first {
                    let validation = try #require(tree as? NSMenuItemValidation)
                    let paste = NSMenuItem(title: "粘贴", action: NSSelectorFromString("paste:"), keyEquivalent: "v")
                    target.pathDraft = target.path + "/other"
                    #expect(!validation.validateMenuItem(paste))
                    #expect(!actions.canPaste)
                    target.pathDraft = target.path
                    #expect(validation.validateMenuItem(paste))
                    #expect(NSApp.sendAction(NSSelectorFromString("paste:"), to: tree, from: nil))
                } else {
                    let menu = actions.menu(entries: target.selectedEntries, directory: target.path, window: nil)
                    menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "粘贴" && $0.isEnabled }))
                }
                try await waitUntil { session.fileQueue.jobs.count > count }
                try await waitUntil { !session.transferring }
                #expect(session.fileQueue.jobs.last?.state == .succeeded)
                if suffix == paths.first {
                    try await waitUntil { target.loading }
                    #expect(!actions.canPaste)
                    let menu = actions.menu(entries: target.selectedEntries, directory: target.path, window: nil)
                    #expect(menu.items.first { $0.title == "粘贴" }?.isEnabled == false)
                    await gate.open()
                }
                // 任务先完成，随后才会依次刷新本机和远端。等本轮刷新发布后再操作下一侧。
                try await waitUntil {
                    session.remote.revision > remoteRevision && session.local.directoryReady && session.remote.directoryReady
                }
                #expect(target.selection == [folder.path])
                #expect(actions.canPaste)
                #expect(target.error == nil)
                #expect(FileManager.default.fileExists(atPath: folder.path + suffix))
                #expect(try Data(contentsOf: URL(fileURLWithPath: folder.path + suffix)) == Data("copy".utf8))
            }
        }
        await app.shutdown()
    }

    private func outline(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        for child in view.subviews { if let result = outline(in: child) { return result } }
        return nil
    }
}
