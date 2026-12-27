import AppKit
import HostDockCore
import SwiftUI
import Testing
@testable import HostDock

@MainActor
private func elements(_ root: AnyObject) -> [NSObject] {
    var visited = Set<ObjectIdentifier>()
    func walk(_ item: AnyObject) -> [NSObject] {
        guard visited.insert(ObjectIdentifier(item)).inserted else { return [] }
        var result: [NSObject] = []
        if let object = item as? NSObject {
            result.append(object)
            let selector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: selector), let children = object.perform(selector)?.takeUnretainedValue() as? [AnyObject] {
                for child in children { result += walk(child) }
            }
        }
        if let view = item as? NSView { for child in view.subviews { result += walk(child) } }
        return result
    }
    return walk(root)
}

@MainActor
private func modeButton(_ title: String, in window: NSWindow) throws -> NSObject {
    try #require(elements(window.contentView!).first { object in
        let label = NSSelectorFromString("accessibilityLabel"), press = NSSelectorFromString("accessibilityPerformPress")
        return object.responds(to: label) && object.responds(to: press)
            && object.perform(label)?.takeUnretainedValue() as? String == title
    })
}

@MainActor
private func press(_ button: NSObject) -> Bool {
    let selector = NSSelectorFromString("accessibilityPerformPress")
    typealias Action = @convention(c) (AnyObject, Selector) -> Bool
    return unsafeBitCast(button.method(for: selector), to: Action.self)(button, selector)
}

@MainActor
private func frame(_ button: NSObject) throws -> NSRect {
    try #require((button.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue)
}

@MainActor
private func interactionWindow(app: AppModel) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = "HostDock 工作区交互检查"
    window.contentView = NSHostingView(rootView: WorkspaceView(app: app))
    return window
}

// 仅在明确要求前台检查时激活隔离测试窗口。通常不抢走正在使用的应用的焦点。
@MainActor
private func presentForInteraction(_ window: NSWindow, otherwiseOrderBack: Bool) {
    if ProcessInfo.processInfo.environment["HOSTDOCK_INTERACTION_FRONT"] == "1" {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    } else if otherwiseOrderBack {
        NSApp.setActivationPolicy(.accessory)
        window.orderBack(nil)
    }
}

// 仅在独立 AppKit 事件循环中检查。需要手动拖动或由外部驱动投递真实鼠标事件。
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["HOSTDOCK_SIDEBAR_DRAG_CHECK"] == "1"))
func savedSidebarDragsUseHandleNameAndFilteredRows() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let credentials = MemoryCredentialStore()
    let profiles = (1...5).map { index in
        var profile = sampleProfile(index)
        profile.localStartDirectory = fixture.root.path
        profile.lastValidatedAt = Date()
        if !index.isMultiple(of: 2) { profile.name = "筛选 " + profile.name }
        return profile
    }
    for profile in profiles { try await credentials.save("synthetic", account: profile.credentialAccount) }
    let storage = MemoryConnectionStorage(ConnectionDocument(profiles: profiles))
    let app = fixture.app(transports: [FakeSessionConnection(home: fixture.remote(0))], storage: storage, credentials: credentials)
    await app.refreshSavedConnections()
    let window = interactionWindow(app: app); defer { window.close() }
    presentForInteraction(window, otherwiseOrderBack: false)
    try await waitUntil { window.isKeyWindow && !recordButtons("已保存", in: window).isEmpty }
    try #require(press(try modeButton("已保存", in: window)))
    try await Task.sleep(for: .milliseconds(300))
    let table = try #require(elements(window.contentView!).compactMap { $0 as? NSTableView }.first { $0.numberOfRows == 5 })
    var received = [NSEvent.EventType]()
    var pressedRow: Int?
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
        if event.window === window {
            received.append(event.type)
            if event.type == .leftMouseDown { pressedRow = table.row(at: table.convert(event.locationInWindow, from: nil)) }
        }
        return event
    }
    defer { if let monitor { NSEvent.removeMonitor(monitor) } }
    func drag(handle: Bool, upward: Bool, filtered: Bool) async throws -> Bool {
        let row = table.rect(ofRow: upward ? 2 : 0)
        let target = table.rect(ofRow: upward ? 0 : 2)
        let x = handle ? row.maxX - 16 : row.minX + 82
        let y = upward ? target.minY + 4 : target.maxY - 4
        let start = table.convert(NSPoint(x: x, y: row.midY), to: nil)
        let end = table.convert(NSPoint(x: x, y: y), to: nil)
        let before = app.savedProfiles
        received.removeAll()
        pressedRow = nil
        try #require(window.isKeyWindow)
        let hit = try #require(window.contentView?.hitTest(start))
        let startRow = table.row(at: table.convert(start, from: nil))
        let endRow = table.row(at: table.convert(end, from: nil))
        try #require(startRow == (upward ? 2 : 0) && endRow == (upward ? 0 : 2))
        let dragBoard = NSPasteboard(name: .drag)
        let revision = dragBoard.changeCount
        // 输出主显示器左上角为原点的坐标，由前台运行器按步骤执行真实手势。
        let top = try #require(NSScreen.screens.first).frame.maxY
        let source = window.convertPoint(toScreen: start), destination = window.convertPoint(toScreen: end)
        let points = [source.x, top - source.y, destination.x, top - destination.y].map { String(Int($0.rounded())) }
        FileHandle.standardOutput.write(Data(("DRAG_READY " + points.joined(separator: " ") + "\n").utf8))
        for _ in 0..<70 {
            if app.savedProfiles != before || received.contains(.leftMouseUp) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(350))
        let after = app.savedProfiles
        let orderNumbers = after.map { item in profiles.firstIndex(where: { $0.id == item.id }).map { $0 + 1 } ?? -1 }
        print("SAVED_DRAG", handle ? "handle" : "name", filtered ? "filtered" : "all", orderNumbers,
              "hit", type(of: hit), "rows", startRow, endRow, "pressed", pressedRow ?? -1,
              "dragBoardChanged", revision != dragBoard.changeCount, "events", received.map(\.rawValue))
        try #require(app.sessions.isEmpty && !app.connectionPickerPresented)
        let indices = before.indices.filter { !filtered || before[$0].name.contains("筛选") }
        var expected = before
        let order = upward ? [2, 0, 1] : [1, 2, 0]
        for (index, source) in order.enumerated() { expected[indices[index]] = before[indices[source]] }
        // catalog.profiles 供按名称排序的选择器使用。侧栏对应的是原始文档顺序和认证筛选后的 savedProfiles。
        let restarted = fixture.app(transports: [], storage: storage, credentials: credentials)
        await restarted.refreshSavedConnections()
        let persisted = restarted.catalog.document.profiles == expected && restarted.savedProfiles == expected
        await restarted.shutdown()
        return pressedRow == startRow && after == expected && persisted
    }
    let handle = try await drag(handle: true, upward: false, filtered: false)
    let name = try await drag(handle: false, upward: true, filtered: false)
    let search = try #require(elements(window.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable })
    try #require(window.makeFirstResponder(search))
    let editor = try #require(window.firstResponder as? NSTextView)
    editor.insertText("筛选", replacementRange: editor.selectedRange())
    try await waitUntil { table.numberOfRows == 3 }
    let filtered = try await drag(handle: true, upward: false, filtered: true)
    let first = try #require(app.savedProfiles.first { $0.name.contains("筛选") })
    let row = table.rect(ofRow: 0)
    try clickWorkspacePoint(table.convert(NSPoint(x: row.minX + 82, y: row.midY), to: nil), in: window)
    try await Task.sleep(for: .milliseconds(350))
    try #require(app.sessions.count == 1 && app.selectedSession?.profile.id == first.id)
    await app.shutdown()
    try #require(handle && name && filtered)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["HOSTDOCK_INTERACTION_CHECK"] == "1"))
func workspaceModeButtonsSwitchTheRealSessionOnceAndKeepBothFileTrees() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let transport = FakeSessionConnection(home: fixture.remote(0))
    let app = fixture.app(transports: [transport])
    let session = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
    try await waitUntil { session.terminalReady }
    let window = interactionWindow(app: app); defer { window.close() }
    presentForInteraction(window, otherwiseOrderBack: false)
    if ProcessInfo.processInfo.environment["HOSTDOCK_INTERACTION_FRONT"] == "1" {
        try await waitUntil { window.isKeyWindow && !recordButtons("文件传输", in: window).isEmpty }
    }
    try await checkModeLayouts(app: app, session: session, transport: transport, window: window)
    await app.shutdown()
}

@MainActor
private func checkModeLayouts(app: AppModel, session: SessionModel, transport: FakeSessionConnection, window: NSWindow) async throws {
    for layout in WorkspaceLayout.allCases {
        app.setLayout(layout)
        if layout != .single { app.workspace.expandedSessionID = session.id }
        try await checkModeButtons(session: session, transport: transport, window: window)
        app.workspace.expandedSessionID = nil
    }
    app.setLayout(.single)
}

@MainActor
private func checkModeButtons(session: SessionModel, transport: FakeSessionConnection, window: NSWindow) async throws {
    func layout() async throws {
        try await Task.sleep(for: .milliseconds(100)); window.contentView?.layoutSubtreeIfNeeded()
    }
    try await layout()
    let terminalFrame = try frame(modeButton("终端", in: window))
    let filesFrame = try frame(modeButton("文件传输", in: window))
    await transport.emit("WORKSPACE_MODE_BUFFER\r\n")
    try await waitUntil { String(decoding: session.terminal.view.getBufferAsData(), as: UTF8.self).contains("WORKSPACE_MODE_BUFFER") }
    for _ in 0..<10 {
        guard window.makeFirstResponder(session.terminal.view), press(try modeButton("文件传输", in: window)) else { throw HostDockError("文件传输按钮未响应") }
        try await layout()
        guard session.workspaceMode == .files, window.firstResponder !== session.terminal.view else { throw HostDockError("文件传输布局或焦点未切换") }
        guard try frame(modeButton("终端", in: window)) == terminalFrame,
              try frame(modeButton("文件传输", in: window)) == filesFrame else { throw HostDockError("模式切换按钮发生移位") }
        guard press(try modeButton("终端", in: window)) else { throw HostDockError("终端按钮未响应") }
        try await layout()
        guard session.workspaceMode == .terminal, window.firstResponder === session.terminal.view else { throw HostDockError("终端布局或焦点未切换") }
    }
    guard String(decoding: session.terminal.view.getBufferAsData(), as: UTF8.self).contains("WORKSPACE_MODE_BUFFER"),
          await transport.connects == 1, await transport.inputs.isEmpty else { throw HostDockError("切换改变了终端内容、连接或输入") }
}

@MainActor
@Test func explicitModeSwitchAndMenuToggleKeepTheirSessionAndConnection() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let transports = [FakeSessionConnection(home: fixture.remote(0)), FakeSessionConnection(home: fixture.remote(1))]
    let app = fixture.app(transports: transports)
    let first = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
    let other = try app.connect(profile: fixture.profiles[1], password: "synthetic", rememberPassword: false)
    try await waitUntil { first.terminalReady && other.terminalReady }
    for _ in 0..<10 {
        first.setWorkspaceMode(.files); first.setWorkspaceMode(.files)
        #expect(first.workspaceMode == .files && other.workspaceMode == .terminal)
        first.toggleTerminal()
        #expect(first.workspaceMode == .terminal && first.terminalReady)
    }
    #expect(await transports[0].connects == 1)
    #expect(await transports[1].connects == 1)
    await app.shutdown()
}

// 测试专用入口：由隔离运行器加载，供坐标点击检查使用，不进入应用包。
@_cdecl("HostDockWorkspaceProbeStart")
func startWorkspaceProbe() {
    Task { @MainActor in
        do {
            let fixture = try SessionFixture(); defer { fixture.clean() }
            let transport = FakeSessionConnection(home: fixture.remote(0))
            var profile = fixture.profiles[0]
            profile.name = "演示服务器"; profile.endpoint = ConnectionEndpoint(host: "192.0.2.10", port: 22, username: "demo")
            let app = fixture.app(transports: [transport], storage: MemoryConnectionStorage(ConnectionDocument(profiles: [profile])))
            let session = try app.connect(profile: profile, password: "synthetic", rememberPassword: false)
            try await waitUntil { session.terminalReady }
            NSApp.setActivationPolicy(.accessory)
            let window = interactionWindow(app: app)
            window.orderBack(nil)
            print("WORKSPACE_PROBE_ROOT", fixture.root.path)
            if ProcessInfo.processInfo.environment["HOSTDOCK_WORKSPACE_CHECK"] == "1" {
                for _ in 0..<600 {
                    if elements(window.contentView!).contains(where: { object in
                        let selector = NSSelectorFromString("accessibilityLabel")
                        return object.responds(to: selector) && object.perform(selector)?.takeUnretainedValue() as? String == "文件传输"
                    }) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try await checkModeLayouts(app: app, session: session, transport: transport, window: window)
                print("WORKSPACE_BUTTON_CHECK_PASS")
            }
            for count in 0..<1800 {
                if count % 10 == 0 { await transport.emit("demo output \(count / 10)\r\n") }
                try await Task.sleep(for: .milliseconds(100))
            }
            window.close(); await app.shutdown(); fixture.clean()
            NSApp.terminate(nil)
        } catch {
            print("WORKSPACE_PROBE_FAILED", error.localizedDescription)
            NSApp.terminate(nil)
        }
    }
}

@MainActor
private func recordButtons(_ label: String, in window: NSWindow) -> [NSObject] {
    guard let root = window.contentView else { return [] }
    return elements(root).filter { object in
        let name = NSSelectorFromString("accessibilityLabel")
        guard object.responds(to: name), object.responds(to: NSSelectorFromString("accessibilityPerformPress")),
              let title = object.perform(name)?.takeUnretainedValue() as? String else { return false }
        return title.contains(label)
    }
}

// Run separately in a window session with HOSTDOCK_RECORD_POPOVER_CHECK=<iterations>.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["HOSTDOCK_RECORD_POPOVER_CHECK"] != nil))
func recordPopoverClosesBeforeWorkspaceChanges() async throws {
    func waitForRecordStep(_ name: String, _ ready: () -> Bool) async throws {
        do { try await waitUntil(ready) }
        catch { throw HostDockError("记录窗口测试在 \(name) 阶段超时。") }
    }
    let count = Int(ProcessInfo.processInfo.environment["HOSTDOCK_RECORD_POPOVER_CHECK"] ?? "") ?? 1
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let diagnostics = try DiagnosticFixture(); defer { diagnostics.clean() }
    let log = diagnostics.log()
    let transports = [FakeSessionConnection(home: fixture.remote(0), failure: .network)]
        + (0..<4).map { _ in FakeSessionConnection(home: fixture.remote(1)) }
    let credentials = MemoryCredentialStore()
    let recordStorage = ControlledRecordStorage(directory: fixture.root.appendingPathComponent("records"))
    let app = fixture.app(transports: transports, credentials: credentials,
                          automationRecords: AutomationRecords(storage: recordStorage, diagnostics: log), diagnostics: log)
    let failed = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
    let online = try app.connect(profile: fixture.profiles[1], password: "synthetic", rememberPassword: false)
    let history = app.automationRecords
    let suite = "HostDock-record-probe-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    app.automation = AutomationController(app: app, defaults: defaults, socketURL: fixture.root.appendingPathComponent("control.sock"))
    await app.automation.setEnabled(true)
    try #require(app.automation.enabled)
    for index in 1...3 {
        var profile = sampleProfile(index)
        profile.localStartDirectory = fixture.root.path
        try await credentials.save("synthetic", account: profile.credentialAccount)
        try app.connectBackground(profile: profile)
    }
    try await waitForRecordStep("connect") { failed.connectionError != nil && online.terminalReady && app.backgroundSessions.allSatisfy(\.connected) }
    let target = try #require(history.record(sessionID: app.backgroundSessions[1].id))
    history.emit(target, kind: .result, title: "synthetic")
    let old = history.begin(profile: sampleProfile(4), sessionID: UUID())
    history.end(sessionID: try #require(old.header.sessionID), reason: "测试结束")
    let window = interactionWindow(app: app); defer { window.close() }
    presentForInteraction(window, otherwiseOrderBack: true)
    let output = Task { @MainActor in
        while !Task.isCancelled {
            await transports[1].emit("synthetic\r\n")
            history.emit(target, kind: .terminal, data: Data("output\r\n".utf8))
            try await Task.sleep(for: .milliseconds(70))
        }
    }
    defer { output.cancel() }
    for iteration in 0..<count {
        await recordStorage.delayEvents(!iteration.isMultiple(of: 2))
        let layout = WorkspaceLayout.allCases[iteration % WorkspaceLayout.allCases.count]
        app.setLayout(layout)
        app.selectTab(online.id)
        try await Task.sleep(for: .milliseconds(100))
        try await waitForRecordStep("toolbar") { !recordButtons("AI 后台", in: window).isEmpty }
        let button = try #require(recordButtons("AI 后台", in: window).first)
        try #require(press(button))
        var popover: NSWindow?
        try await waitForRecordStep("panel") {
            popover = NSApp.windows.first { $0 !== window && $0.isVisible && recordButtons("查看记录", in: $0).count == 3 }
            return popover != nil
        }
        let panel = try #require(popover)
        let historical = iteration % 5 == 4
        if historical {
            try #require(press(try modeButton("历史记录", in: panel)))
            try await waitForRecordStep("history") { recordButtons("查看记录", in: panel).count == 1 }
        }
        let record = historical ? old : target
        let buttons = recordButtons("查看记录", in: panel)
        let view = buttons[historical ? 0 : 1]
        try #require(press(view))
        if iteration.isMultiple(of: 4) { _ = press(view) }
        try await waitForRecordStep("open") { !panel.isVisible && app.selectedRecord === record && record.loaded && !record.loading }
        try await Task.sleep(for: .milliseconds(70))
        try #require(app.recordTabs.count == 1 && app.workspace.layout == layout)
        try #require(!record.events.isEmpty)
        app.selectTab(online.id)
        try await Task.sleep(for: .milliseconds(35))
        try #require(press(try modeButton("关闭 AI 记录查看", in: window)))
        try await waitForRecordStep("close") { app.workspaceTabIDs.count == 2 }
    }
    output.cancel()
    log.flush()
    let rows = try diagnostics.entries()
    let clicks = rows.filter { $0.event == .viewRecordClicked }
    try #require(clicks.count == count)
    for click in clicks {
        let events = rows.filter { $0.related == click.related }.map(\.event)
        let waiting = try #require(events.firstIndex(of: .recordWaitingForPopoverClose))
        let resumed = try #require(events.firstIndex(of: .recordOpenResumed))
        let closed = try #require(events.firstIndex(of: .popoverDidClose))
        let created = try #require(events.firstIndex(of: .recordTabCreated))
        try #require(waiting < closed && closed < resumed && resumed < created, "\(events)")
        let laidOut = try #require(events.firstIndex(of: .recordTextFirstLayoutFinished))
        try #require(created < laidOut)
    }
    try #require(app.backgroundSessions.count == 3 && app.backgroundSessions.allSatisfy { $0.connected && !$0.terminalRunning })
    try #require(online.terminalReady && !failed.connected)
    await app.shutdown()
}

// 与工作区按钮检查共用隔离运行器模式，使用实际 AppKit 事件循环。
@_cdecl("HostDockRecordProbeStart")
func startRecordProbe() {
    Task { @MainActor in
        do { try await recordPopoverClosesBeforeWorkspaceChanges(); print("OK"); exit(0) }
        catch { print("FAIL", error); exit(1) }
    }
}
