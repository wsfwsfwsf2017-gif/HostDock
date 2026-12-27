import AppKit
import SwiftUI
import Testing
@testable import HostDock

@MainActor
func clickWorkspacePoint(_ point: NSPoint, in window: NSWindow) throws {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        window.sendEvent(event)
    }
}

@MainActor
private func typeKey(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    window.sendEvent(event)
}

@MainActor
@Test func recentSearchUsesDisplayedProfileWithoutChangingHistory() throws {
    let catalog = ConnectionCatalog(storage: MemoryConnectionStorage())
    var saved = sampleProfile()
    saved.name = "原别称"
    try catalog.save(saved)
    try catalog.recordSuccess(profile: saved)
    let history = catalog.recent
    saved.name = "目前别称"
    try catalog.save(saved)
    #expect(catalog.recentSidebarProfiles(matching: "目前") == [saved])
    #expect(catalog.recentSidebarProfiles(matching: "原别称").isEmpty)
    #expect(catalog.recentSidebarProfiles(matching: "SERVER1") == [saved])
    #expect(catalog.recentSidebarProfiles(matching: "tester") == [saved])
    #expect(catalog.recent == history)
    try catalog.remove(saved)
    #expect(catalog.recentSidebarProfiles(matching: "原别称").first?.name == "原别称")
    let jump = ConnectionProfile(name: "开发", endpoint: ConnectionEndpoint(host: "gateway.example", port: 2222, username: "gateway-user"),
        connectionMode: .jumpServer, jumpServer: JumpServerConfiguration(username: "gateway-user", targetUsername: "target-user", targetHost: "192.0.2.59"))
    try catalog.recordSuccess(profile: jump)
    #expect(catalog.recentSidebarProfiles(matching: "target-user").first?.targetHost == jump.targetHost)
    #expect(catalog.recentSidebarProfiles(matching: jump.targetHost).first?.targetUsername == "target-user")
    #expect(catalog.recentSidebarProfiles(matching: "gateway.example").isEmpty)
}

@MainActor
@Test func splitMenuAndFileButtonUseVisibleModeAndKeepSlots() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let transports = [FakeSessionConnection(home: fixture.remote(0)), FakeSessionConnection(home: fixture.remote(1))]
    let app = fixture.app(transports: transports)
    let a = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
    let b = try app.connect(profile: fixture.profiles[1], password: "synthetic", rememberPassword: false)
    try await waitUntil { a.terminalReady && b.terminalReady }
    for layout in [WorkspaceLayout.dual, .quad] {
        app.setLayout(layout)
        let slots = app.workspace.slots
        app.openWorkspaceFiles(a)
        #expect(app.selectedSession === a && app.workspace.expandedSessionID == a.id)
        #expect(app.visibleWorkspaceMode == .files && a.workspaceMode == .files)
        app.workspace.expandedSessionID = nil
        #expect(app.visibleWorkspaceMode == .terminal && a.workspaceMode == .files)
        app.toggleWorkspaceMode()
        #expect(app.workspace.expandedSessionID == a.id && app.visibleWorkspaceMode == .files)
        app.toggleWorkspaceMode()
        #expect(app.visibleWorkspaceMode == .terminal && app.workspace.expandedSessionID == a.id)
        app.workspace.expandedSessionID = nil
        app.selectTab(b.id)
        app.toggleWorkspaceMode()
        #expect(app.workspace.expandedSessionID == b.id && b.workspaceMode == .files && a.workspaceMode == .terminal)
        app.workspace.expandedSessionID = nil
        #expect(app.workspace.layout == layout && app.workspace.slots == slots)
    }
    #expect(await transports[0].connects == 1)
    #expect(await transports[1].connects == 1)
    await app.shutdown()
}

@MainActor
@Test func splitFocusRoutesNextKeyToSelectedSession() async throws {
    try await checkSplitInput(clickHeaders: false)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["HOSTDOCK_INTERACTION_FRONT"] == "1"))
func splitHeaderRoutesNextKeyToClickedSession() async throws {
    try await checkSplitInput(clickHeaders: true)
}

@MainActor
private func checkSplitInput(clickHeaders: Bool) async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let transports = (0..<4).map { FakeSessionConnection(home: fixture.remote($0 % 2)) }
    let app = fixture.app(transports: transports)
    let sessions = try (0..<4).map { try app.connect(profile: fixture.profiles[$0 % 2], password: "synthetic", rememberPassword: false) }
    try await waitUntil { sessions.allSatisfy(\.terminalReady) }
    app.selectTab(sessions[0].id)
    app.setLayout(.dual)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: WorkspaceView(app: app))
    defer { window.close() }
    if clickHeaders {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { window.isKeyWindow }
    }
    var expected = Array(repeating: [Data](), count: sessions.count)
    for layout in [WorkspaceLayout.dual, .quad] {
        app.setLayout(layout)
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        try #require(window.makeFirstResponder(sessions[0].terminal.view))
        for index in Array(1..<layout.rawValue) + [0] {
            let target = sessions[index]
            if clickHeaders {
                let bounds = target.terminal.view.convert(target.terminal.view.bounds, to: nil)
                try clickWorkspacePoint(NSPoint(x: bounds.midX, y: bounds.maxY + 28), in: window)
                try await Task.sleep(for: .milliseconds(80))
            } else { app.focusPane(index) }
            try #require(app.selectedSessionID == target.id)
            try #require(window.firstResponder === target.terminal.view)
            try typeKey("z", code: 6, in: window)
            // 通过窗口当前响应者进入 SwiftTerm 的粘贴通道，不改动系统剪贴板。
            (window.firstResponder as? SessionTerminalView)?.pasteText("paste")
            for _ in 0..<60 {
                if await transports[index].inputs.count >= expected[index].count + 2 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try typeKey("c", code: 8, modifiers: .control, in: window)
            expected[index] += [Data("z".utf8), Data("paste".utf8), Data([3])]
            try await Task.sleep(for: .milliseconds(60))
            for id in sessions.indices {
                let received = await transports[id].inputs
                try #require(received == expected[id], "区域 \(id + 1) 收到 \(received.map { [UInt8]($0) })")
            }
        }
    }
    app.removeFromSplit(1)
    try #require(app.selectedSessionID == nil && window.firstResponder !== sessions[0].terminal.view)
    await app.shutdown()
}

@MainActor
@Test func paneChangeToConnectingOrReadOnlyReleasesTerminalButFindKeepsInput() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let gate = TestGate()
    let a = FakeSessionConnection(home: fixture.remote(0))
    let b = FakeSessionConnection(home: fixture.remote(1), connectionGate: gate)
    let app = fixture.app(transports: [a, b])
    let first = try app.connect(profile: fixture.profiles[0], password: "synthetic", rememberPassword: false)
    try await waitUntil { first.terminalReady }
    app.setLayout(.dual)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: WorkspaceView(app: app))
    defer { window.close() }
    try await waitUntil { first.terminal.view.window === window }
    try #require(window.makeFirstResponder(first.terminal.view))
    // 用标准查找框验证字段编辑器的焦点保留，不读写系统查找剪贴板。
    let search = NSSearchField(frame: NSRect(x: 20, y: 30, width: 160, height: 22))
    first.terminal.view.addSubview(search)
    try #require(window.makeFirstResponder(search))
    let editor = try #require(window.firstResponder as? NSTextView)
    app.focusPane(0)
    try #require(window.firstResponder === editor)
    editor.insertText("query", replacementRange: editor.selectedRange())
    #expect(search.stringValue == "query")
    try #require(window.makeFirstResponder(first.terminal.view))
    let other = try app.connect(profile: fixture.profiles[1], password: "synthetic", rememberPassword: false)
    #expect(app.selectedSession === other && !other.terminalReady && window.firstResponder !== first.terminal.view)
    app.focusPane(0)
    try #require(window.firstResponder === first.terminal.view)
    app.focusPane(1)
    #expect(window.firstResponder !== first.terminal.view)
    await gate.open()
    try await waitUntil { other.terminalReady && other.terminal.view.window === window }
    app.focusPane(1)
    try #require(window.firstResponder === other.terminal.view)
    let record = app.automationRecords.begin(profile: fixture.profiles[0], sessionID: UUID())
    app.showRecord(record)
    #expect(app.selectedRecord === record && window.firstResponder !== other.terminal.view)
    #expect(app.visibleWorkspaceMode == nil)
    #expect(await a.inputs.isEmpty)
    #expect(await b.inputs.isEmpty)
    await app.shutdown()
}
