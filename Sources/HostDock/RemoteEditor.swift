import AppKit
import Combine
import CryptoKit
import Darwin
import HostDockCore
import SwiftUI

struct EditDraftStore: Sendable {
    struct Draft: Codable {
        var version = 1
        let contents: Data
        let baseline: String
    }
    let directory: URL
    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("HostDock/EditDrafts")) { self.directory = directory }
    func load(_ key: String) throws -> Draft? {
        let url = directory.appendingPathComponent(key + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
            guard value.version == 1 else { throw HostDockError("草稿版本不支持。") }
            return value
        } catch { throw HostDockError("本机草稿无法读取，原文件已保留，请先备份草稿。") }
    }
    func save(_ draft: Draft, key: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Self.write(try JSONEncoder().encode(draft), to: directory.appendingPathComponent(key + ".json"))
    }
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".draft-\(UUID()).tmp")
        defer { try? fm.removeItem(at: temporary) }
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw HostDockError("无法保存本机草稿，请检查目标目录权限。")
        }
        guard Darwin.rename(temporary.path, url.path) == 0 else {
            throw HostDockError("本机草稿提交失败。")
        }
    }
    func remove(_ key: String) throws {
        let url = directory.appendingPathComponent(key + ".json")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

@MainActor
final class RemoteDocument: ObservableObject {
    struct Replacement {
        let id = UUID()
        let generation: UUID
        let entry: FileEntry
        let digest: String
    }
    static let sizeLimit = 5 * 1024 * 1024
    let session: SessionModel
    let identity: String
    let drafts: EditDraftStore
    @Published private(set) var path: String
    @Published var text: String { didSet { if text != oldValue { revision &+= 1; scheduleDraft() } } }
    @Published private(set) var saving = false
    @Published private(set) var reloading = false
    @Published private(set) var conflict = false
    @Published private(set) var pendingReplacement: Replacement?
    @Published private var oversizedDraft: EditDraftStore.Draft?
    @Published private(set) var status = ""
    @Published var isClosing = false {
        didSet { if isClosing { revision &+= 1; pendingReplacement = nil } }
    }
    private weak var editors: RemoteEditors?
    private var revision: UInt64 = 0
    private var baseline: String
    private var bom: Bool
    private var crlf: Bool
    private var draftTask: Task<Void, Never>?
    var onPathChanged: ((String, String) -> Void)?
    var key: String { Self.key(identity: identity, path: path) }
    var encoded: Data {
        let value = crlf ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") : text
        return (bom ? Data([0xef, 0xbb, 0xbf]) : Data()) + Data(value.utf8)
    }
    var isDirty: Bool { Self.hash(encoded) != baseline }
    var hasOversizedDraft: Bool { oversizedDraft != nil }
    var exceedsLimit: Bool {
        // 短文本即使全部换行并附带 BOM 也不会超限，无需在每次按键后重复编码。
        let count = text.utf8.count
        if !crlf { return count + (bom ? 3 : 0) > Self.sizeLimit }
        return count > (Self.sizeLimit - 3) / 2 && encoded.count > Self.sizeLimit
    }
    var busy: Bool { saving || reloading || isClosing || hasOversizedDraft }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func key(identity: String, path: String) -> String { hash(Data((identity + "\0" + path).utf8)) }

    init(session: SessionModel, path: String, contents: Data, drafts: EditDraftStore = EditDraftStore(),
         editors: RemoteEditors? = nil) throws {
        self.session = session; self.path = path; self.drafts = drafts
        self.editors = editors
        identity = session.verifiedRemoteIdentity
        baseline = Self.hash(contents)
        let restored = try drafts.load(Self.key(identity: identity, path: path))
        let oversized = (restored?.contents.count ?? 0) > Self.sizeLimit
        let decoded = try Self.decode(oversized ? contents : (restored?.contents ?? contents))
        text = decoded.text; bom = decoded.bom; crlf = decoded.crlf
        if oversized {
            oversizedDraft = restored
        } else if let restored {
            baseline = restored.baseline
            status = "已恢复未上传草稿；保存前会检查远端变化。"
        }
    }
    static func decode(_ data: Data, recoveringDraft: Bool = false) throws -> (text: String, bom: Bool, crlf: Bool) {
        let bom = data.starts(with: [0xef, 0xbb, 0xbf])
        let body = bom ? data.dropFirst(3) : data[...]
        guard (recoveringDraft || data.count <= sizeLimit), !data.contains(0), let value = String(data: body, encoding: .utf8) else {
            throw HostDockError("仅支持不超过 5 MiB 的 UTF-8 文本，二进制文件请下载。")
        }
        let crlf = value.contains("\r\n")
        return (value.replacingOccurrences(of: "\r\n", with: "\n"), bom, crlf)
    }
    func persistDraft() throws {
        draftTask?.cancel()
        guard !hasOversizedDraft else { return }
        if isDirty { try drafts.save(.init(contents: encoded, baseline: baseline), key: key) }
        else { try drafts.remove(key) }
    }
    func recoverOversizedDraft() throws {
        guard let draft = oversizedDraft, !isClosing else { return }
        let decoded = try Self.decode(draft.contents, recoveringDraft: true)
        oversizedDraft = nil
        text = decoded.text; bom = decoded.bom; crlf = decoded.crlf
        baseline = draft.baseline
        status = "已恢复草稿。"
    }
    func exportDraft(to url: URL) throws {
        try EditDraftStore.write(oversizedDraft?.contents ?? encoded, to: url)
        status = "已导出本机草稿。"
    }
    private func scheduleDraft() {
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)); try self?.persistDraft() }
            catch is CancellationError {}
            catch { self?.status = "草稿保存失败：\(error.localizedDescription)" }
        }
    }
    func cancelReplacement() {
        pendingReplacement = nil
        status = "已取消另存为，当前编辑已保留。"
    }
    @discardableResult
    func confirmReplacement(_ request: Replacement) async -> Bool {
        guard pendingReplacement?.id == request.id else { return false }
        pendingReplacement = nil
        guard request.generation == session.connectionGeneration else {
            status = "原连接已变化，请重新另存为。"; return false
        }
        return await save(target: request.entry.path, replacing: request)
    }
    @discardableResult
    func save(overwrite: Bool = false, as newPath: String? = nil) async -> Bool {
        guard !busy else { return false }
        pendingReplacement = nil
        if let newPath {
            conflict = false
            guard !overwrite, newPath != path, FilePath.parent(newPath) == FilePath.parent(path),
                  (try? FilePath.normalize(newPath)) == newPath else {
                status = "请使用同目录下的其他文件名。"; return false
            }
        }
        return await save(target: newPath ?? path, overwrite: overwrite)
    }
    private func save(target: String, overwrite: Bool = false, replacing: Replacement? = nil) async -> Bool {
        guard !busy else { return false }
        guard session.connected, !session.disconnecting, session.verifiedRemoteIdentity == identity,
              let store = session.remote.store else {
            status = "原服务器已断开，请重连后保存。"; return false
        }
        let generation = session.connectionGeneration
        let saveAs = target != path
        let data = encoded
        let previousKey = key
        do { try persistDraft() } catch { status = error.localizedDescription; return false }
        guard data.count <= Self.sizeLimit else { status = "已保留超过 5 MiB 的本机草稿。"; return false }
        saving = true; conflict = false
        defer { saving = false }
        let registry = editors ?? .shared
        do {
            let reservation = saveAs ? try registry.reserveSaveAs(identity: identity, path: target, drafts: drafts) : nil
            defer { if let reservation { registry.releaseSaveAs(reservation) } }
            // 核对同名目标时不占用上传队列。确认后重新预约，并在实际写入时复核目标版本。
            if saveAs, replacing == nil, let entry = try await store.metadata(at: target) {
                guard entry.path == target, entry.kind == .file, entry.size <= Self.sizeLimit else {
                    throw HostDockError("目标不是可覆盖的普通文件或超过 5 MiB，请换名。")
                }
                let contents = try await FileOperations.read(at: target, in: store, limit: Self.sizeLimit)
                guard UInt64(contents.count) == entry.size, try await store.metadata(at: target) == entry else {
                    throw FileChangedError()
                }
                guard canCommit(generation), !Task.isCancelled else { throw CancellationError() }
                pendingReplacement = Replacement(generation: generation, entry: entry, digest: Self.hash(contents))
                status = "目标已有同名文件。"
                return false
            }
            guard canCommit(generation) else { throw HostDockError("原连接已变化，请重新核对目标。") }
            let diagnosticSpan = session.diagnostics.begin(.editorSave, id: session.id, origin: session.diagnosticOrigin)
            var diagnosticFailure: DiagnosticFailure?
            defer { session.diagnostics.finish(diagnosticSpan, failure: diagnosticFailure) }
            status = "等待保存到 \(target)…"
            let expected = saveAs ? replacing?.digest : baseline
            do {
                try await session.runFileOperation("保存编辑", remotePaths: [target]) { [self] in
                    guard await canCommit(generation) else { throw HostDockError("原连接已变化，保存已停止。") }
                    try await TransferEngine().replaceContents(data, at: target, in: store, expectedDigest: expected,
                        overwriteChanged: overwrite, confirmedEntry: replacing?.entry)
                }
            } catch {
                diagnosticFailure = .classify(error)
                throw error
            }
            if isClosing { return true } // 退出或关闭会话已单独保留草稿。
            baseline = Self.hash(data)
            if saveAs {
                path = target
                onPathChanged?(previousKey, key)
            }
            do {
                try persistDraft()
                if saveAs { try drafts.remove(previousKey) }
                status = isDirty ? "该版本已上传，仍有新的修改未上传。" : "已保存到服务器"
                return true
            } catch {
                diagnosticFailure = .classify(error)
                status = "已保存到服务器，但本机草稿更新失败。\(error.localizedDescription)"
                return false
            }
        } catch {
            guard !isClosing else { return false }
            conflict = !saveAs && error is FileChangedError
            if saveAs && error is FileChangedError {
                status = "目标已变化，请重新另存为并核对目标。"
            } else if error is FileConnectionFailure {
                status = "连接中断，请先核对 \(target) 及同目录备份，未自动重试。"
            } else { status = error.localizedDescription }
            do { try persistDraft() } catch { status += " 草稿保存失败。\(error.localizedDescription)" }
            return false
        }
    }
    private func canCommit(_ generation: UUID) -> Bool {
        !isClosing && session.connected && !session.disconnecting && session.connectionGeneration == generation
            && session.verifiedRemoteIdentity == identity
    }
    func reload() async {
        guard !busy else { return }
        let generation = session.connectionGeneration, requestedPath = path, requestedRevision = revision
        guard canCommit(generation), let store = session.remote.store else { status = "请先重连原服务器。"; return }
        pendingReplacement = nil
        reloading = true
        defer { reloading = false }
        do {
            let data = try await FileOperations.read(at: requestedPath, in: store, limit: Self.sizeLimit)
            guard !isClosing, !Task.isCancelled else { return }
            guard canCommit(generation), path == requestedPath, revision == requestedRevision else {
                status = "文件、连接或输入已变化，已保留当前编辑。"
                try persistDraft()
                return
            }
            let decoded = try Self.decode(data)
            text = decoded.text; bom = decoded.bom; crlf = decoded.crlf
            baseline = Self.hash(data); conflict = false; status = "已重新载入服务器内容"
            try persistDraft()
        } catch { if !isClosing { status = error.localizedDescription } }
    }
    func discardDraft() throws {
        draftTask?.cancel()
        try drafts.remove(key)
        oversizedDraft = nil
    }
    func report(_ error: Error) { status = error.localizedDescription }
}

@MainActor
final class RemoteEditors: ObservableObject {
    static let shared = RemoteEditors()
    @Published var focused: RemoteDocument?
    private var windows: [String: RemoteEditorWindow] = [:]
    private var opening: Set<TransferDestination> = []
    private var savingAs: Set<TransferDestination> = []
    private var closingSessions: Set<UUID> = []
    private let drafts: EditDraftStore
    init(drafts: EditDraftStore = EditDraftStore()) { self.drafts = drafts }
    var hasUnuploadedEdits: Bool { windows.values.contains { $0.model.isDirty || $0.model.saving } }
    func hasUnuploadedEdits(in session: SessionModel) -> Bool {
        windows.values.contains { $0.model.session === session && ($0.model.isDirty || $0.model.saving) }
    }
    func closeEditors(in sessions: [SessionModel]) throws {
        let ids = Set(sessions.map(\.id))
        let owned = windows.values.filter { ids.contains($0.model.session.id) }
        closingSessions.formUnion(ids)
        do { for window in owned { window.model.isClosing = true; try window.model.persistDraft() } }
        catch {
            closingSessions.subtract(ids)
            for window in owned { window.model.isClosing = false }
            throw error
        }
        for window in owned { window.forceClose() }
    }
    func finishClosing(_ sessions: [SessionModel]) { closingSessions.subtract(sessions.map(\.id)) }
    fileprivate func reserveSaveAs(identity: String, path: String, drafts: EditDraftStore) throws -> TransferDestination {
        let target = try TransferDestination(storage: identity, path: path)
        let active = windows.values.contains {
            (try? TransferDestination(storage: $0.model.identity, path: $0.model.path)) == target
        }
        guard !active, !opening.contains(target), !savingAs.contains(target) else {
            throw HostDockError("目标正在其他窗口中使用，请先处理或换名。")
        }
        guard try drafts.load(RemoteDocument.key(identity: identity, path: path)) == nil else {
            throw HostDockError("目标已有本机草稿，请先处理草稿或换名。")
        }
        savingAs.insert(target)
        return target
    }
    fileprivate func releaseSaveAs(_ target: TransferDestination) { savingAs.remove(target) }
    func open(_ entry: FileEntry, session: SessionModel) async throws {
        guard session.connected, !session.disconnecting, !closingSessions.contains(session.id) else { throw HostDockError("原会话正在关闭或已断开。") }
        let key = RemoteDocument.key(identity: session.verifiedRemoteIdentity, path: entry.path)
        let destination = try TransferDestination(storage: session.verifiedRemoteIdentity, path: entry.path)
        guard !savingAs.contains(destination) else { throw HostDockError("文件正在另存为，请稍后打开。") }
        guard opening.insert(destination).inserted else { return }
        defer { opening.remove(destination) }
        if let existing = windows[key], existing.model.session === session {
            existing.showWindow(nil); existing.window?.makeKeyAndOrderFront(nil); return
        }
        if let old = windows[key] {
            guard !old.model.saving else { throw HostDockError("文件正在保存，请稍后打开。") }
            try old.model.persistDraft(); old.forceClose()
        }
        guard let store = session.remote.store else { throw HostDockError("服务器目录不可用。") }
        let identity = session.verifiedRemoteIdentity
        let generation = session.connectionGeneration
        let data = try await FileOperations.read(at: entry.path, in: store, limit: RemoteDocument.sizeLimit)
        guard session.connected, !session.disconnecting, session.connectionGeneration == generation,
              session.verifiedRemoteIdentity == identity, !closingSessions.contains(session.id) else { throw HostDockError("原会话已断开或正在关闭。") }
        if let existing = windows[key] { existing.showWindow(nil); existing.window?.makeKeyAndOrderFront(nil); return }
        let document = try RemoteDocument(session: session, path: entry.path, contents: data, drafts: drafts, editors: self)
        let controller = RemoteEditorWindow(model: document, owner: self)
        windows[key] = controller
        document.onPathChanged = { [weak self] before, after in
            if let value = self?.windows.removeValue(forKey: before) { self?.windows[after] = value }
        }
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }
    func contains(identity: String, path: String) -> Bool { windows[RemoteDocument.key(identity: identity, path: path)] != nil }
    func remove(_ document: RemoteDocument) {
        document.isClosing = true
        if windows[document.key]?.model === document { windows.removeValue(forKey: document.key) }
        if focused === document { focused = nil }
    }
    func prepareForQuit(flush: () async throws -> Void) async throws {
        do {
            for controller in windows.values { controller.model.isClosing = true; try controller.model.persistDraft() }
            try await flush()
        } catch { cancelQuit(); throw error }
    }
    func cancelQuit() {
        for controller in windows.values { controller.model.isClosing = false }
    }
    func closeAll() { for window in Array(windows.values) { window.forceClose() } }
}

@MainActor
private final class RemoteEditorWindow: NSWindowController, NSWindowDelegate {
    let model: RemoteDocument
    private weak var registry: RemoteEditors?
    private var forced = false
    private var askingClose = false
    private var changes: AnyCancellable?
    init(model: RemoteDocument, owner: RemoteEditors) {
        self.model = model; self.registry = owner
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "编辑 · \(model.path) · \(model.session.profile.name)"
        window.minSize = NSSize(width: 600, height: 400)
        super.init(window: window)
        window.contentView = NSHostingView(rootView: RemoteEditorView(document: model))
        window.delegate = self
        changes = model.objectWillChange.sink { [weak window, weak model] _ in
            DispatchQueue.main.async {
                guard let model else { return }
                window?.title = "编辑 · \(model.path) · \(model.session.profile.name)"
                window?.isDocumentEdited = model.isDirty
            }
        }
        window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func forceClose() { forced = true; window?.close() }
    func windowDidBecomeKey(_ notification: Notification) { registry?.focused = model }
    func windowDidResignKey(_ notification: Notification) {
        if registry?.focused === model { registry?.focused = nil }
    }
    func windowWillClose(_ notification: Notification) { registry?.remove(model) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if forced || (!model.isDirty && !model.saving) { return true }
        guard !askingClose else { return false }
        askingClose = true
        Task {
            let alert = NSAlert()
            alert.messageText = "此文件仍有未上传修改"
            alert.informativeText = model.path
            alert.addButton(withTitle: "保存后关闭"); alert.addButton(withTitle: "放弃修改"); alert.addButton(withTitle: "取消")
            alert.window.preventsApplicationTerminationWhenModal = false
            let response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: sender) { continuation.resume(returning: $0) }
            }
            if response == .alertFirstButtonReturn {
                if await model.save(), !model.isDirty { forceClose() }
            } else if response == .alertSecondButtonReturn {
                do { try model.discardDraft(); forceClose() } catch { model.report(error) }
            }
            askingClose = false
        }
        return false
    }
}

struct RemoteEditorView: View {
    @ObservedObject var document: RemoteDocument
    @ViewState private var askingReload = false
    @ViewState private var askingOverwrite = false
    @ViewState private var askingSaveAs = false
    @ViewState private var askingReplacement = false
    @ViewState private var askingDiscard = false
    @ViewState private var filename = ""
    private func exportDraft() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: document.path).lastPathComponent + ".draft"
        panel.prompt = "导出"
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            do { try document.exportDraft(to: url) } catch { document.report(error) }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(document.session.profile.name).font(.headline)
                    Text(document.path).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                Button("重新载入") { askingReload = true }
                Button("另存为…") { filename = URL(fileURLWithPath: document.path).lastPathComponent; askingSaveAs = true }
                Button("保存") { Task { await document.save() } }.keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(DockButtonStyle(prominent: true))
            }.buttonStyle(DockButtonStyle()).padding(14).disabled(document.busy)
            Divider()
            if document.hasOversizedDraft || document.exceedsLimit {
                HStack {
                    Text(document.hasOversizedDraft ? "本机草稿超过 5 MiB，当前显示服务器原文。" : "内容超过 5 MiB，请缩减后再上传。")
                        .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if document.hasOversizedDraft {
                        Button("恢复草稿") {
                            do { try document.recoverOversizedDraft() } catch { document.report(error) }
                        }
                        Button("放弃草稿…") { askingDiscard = true }
                    }
                    Button("导出草稿…", action: exportDraft)
                }.buttonStyle(DockButtonStyle()).padding(10).disabled(document.isClosing)
                Divider()
            }
            EditorText(document: document)
            Divider()
            HStack {
                if document.saving || document.reloading { ProgressView().controlSize(.small) }
                Text(document.status.isEmpty ? "UTF-8 · 保存后自动上传" : document.status)
                    .font(.system(size: 11)).textSelection(.enabled)
                Spacer()
                Text(document.isDirty || document.hasOversizedDraft ? "未上传修改" : "已同步").font(.system(size: 11)).foregroundStyle(DockTheme.secondary)
                if document.conflict {
                    Button("覆盖远端…") { askingOverwrite = true }.buttonStyle(DockButtonStyle()).disabled(document.busy)
                }
            }.padding(10)
        }.background(DockTheme.surface).foregroundStyle(DockTheme.text).tint(DockTheme.accent)
        .alert("重新载入将放弃当前修改", isPresented: $askingReload) {
            Button("取消", role: .cancel) {}
            Button("重新载入", role: .destructive) { Task { await document.reload() } }
        }
        .alert("确认覆盖服务器上的新版本？", isPresented: $askingOverwrite) {
            Button("取消", role: .cancel) {}
            Button("覆盖并保留备份", role: .destructive) { Task { await document.save(overwrite: true) } }
        } message: {
            Text(document.session.profile.name + " · " + document.session.profile.displaySubtitle + "\n" + document.path)
        }
        .alert("确认覆盖同名文件？", isPresented: $askingReplacement, presenting: document.pendingReplacement) { request in
            Button("取消", role: .cancel) { document.cancelReplacement() }.keyboardShortcut(.defaultAction)
            Button("覆盖并保留备份", role: .destructive) { Task { await document.confirmReplacement(request) } }
        } message: { request in
            Text(document.session.profile.name + " · " + document.session.profile.displaySubtitle + "\n" + request.entry.path)
        }
        .alert("放弃本机草稿？", isPresented: $askingDiscard) {
            Button("取消", role: .cancel) {}
            Button("放弃草稿", role: .destructive) {
                do { try document.discardDraft() } catch { document.report(error) }
            }
        } message: {
            Text("删除后无法恢复。服务器上的原文件保持不变。")
        }
        .alert("另存为同目录文件", isPresented: $askingSaveAs) {
            TextField("文件名", text: $filename)
            Button("取消", role: .cancel) {}
            Button("保存") {
                Task {
                    do {
                        let path = try FilePath.join(FilePath.parent(document.path), name: filename)
                        await document.save(as: path)
                        askingReplacement = document.pendingReplacement != nil
                    } catch { document.report(error) }
                }
            }
        }
    }
}

private struct EditorText: NSViewRepresentable {
    @ObservedObject var document: RemoteDocument
    func makeCoordinator() -> Coordinator { Coordinator(document) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        let text = NSTextView(frame: .zero)
        text.isRichText = false; text.allowsUndo = true; text.usesFindBar = true; text.isIncrementalSearchingEnabled = true
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.textColor = DockTheme.textNS; text.backgroundColor = DockTheme.surfaceNS
        text.textContainerInset = NSSize(width: 16, height: 16)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.string = document.text; text.delegate = context.coordinator
        text.isEditable = !document.isClosing && !document.hasOversizedDraft
        scroll.documentView = text
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        if text.string != document.text { text.string = document.text }
        text.isEditable = !document.isClosing && !document.hasOversizedDraft
        text.textColor = DockTheme.textNS; text.backgroundColor = DockTheme.surfaceNS
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        let document: RemoteDocument
        init(_ document: RemoteDocument) { self.document = document }
        func textDidChange(_ notification: Notification) {
            if let text = notification.object as? NSTextView { document.text = text.string }
        }
    }
}
