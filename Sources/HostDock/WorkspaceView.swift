import AppKit
import HostDockCore
import SwiftUI

@MainActor
func focusWorkspaceSession(_ app: AppModel, id: UUID) {
    func focus() -> Bool {
        guard !app.connectionPickerPresented, !app.closingTabs, !app.shuttingDown,
              app.selectedSessionID == id, app.visibleWorkspaceMode == .terminal,
              let session = app.selectedSession, session.connected, session.terminalReady,
              let window = session.terminal.view.window else { return false }
        let terminal = session.terminal.view
        if window.firstResponder === terminal || terminal.findFieldFocused { return true }
        return window.makeFirstResponder(terminal)
    }
    if !focus() { DispatchQueue.main.async { _ = focus() } }
}

struct WorkspaceView: View {
    @ObservedObject var app: AppModel
    let windowReady: Bool
    @ObservedObject private var catalog: ConnectionCatalog

    init(app: AppModel, windowReady: Bool = true) { self.app = app; self.windowReady = windowReady; catalog = app.catalog }

    private var visibleIDs: Set<UUID> {
        if let expanded = app.workspace.expandedSessionID { return [expanded] }
        return Set(app.workspace.slots.prefix(app.workspace.layout.rawValue).compactMap { $0 })
    }
    private var focusTarget: UUID? {
        !app.connectionPickerPresented && app.visibleWorkspaceMode == .terminal
            && app.selectedSession?.terminalReady == true ? app.selectedSessionID : nil
    }

    var body: some View {
        HStack(spacing: 0) {
            ServerSidebar(app: app).frame(width: 238)
            Rectangle().fill(DockTheme.border).frame(width: 1)
            VStack(spacing: 0) {
                WorkspaceTabs(app: app)
                Rectangle().fill(DockTheme.border).frame(height: 1)
                if let error = catalog.loadError { DockNotice(text: error).padding(12) }
                if let notice = app.workspaceNotice {
                    HStack { DockNotice(text: notice); Button("关闭") { app.workspaceNotice = nil } }.padding(10)
                }
                WorkspaceGrid(app: app)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DockTheme.background).foregroundStyle(DockTheme.text).tint(DockTheme.accent)
        .disabled(app.closingTabs || app.shuttingDown)
        .sheet(isPresented: Binding(get: { windowReady && app.connectionPickerPresented }, set: { app.connectionPickerPresented = $0 })) {
            ConnectionPickerView(app: app)
        }
        .confirmationDialog("关闭会话？传输将取消，未上传的编辑保留为本机草稿。", isPresented: Binding(get: { app.closingSessionID != nil }, set: { if !$0 { app.closingSessionID = nil } })) {
            if let session = app.sessions.first(where: { $0.id == app.closingSessionID }) {
                Button("保留草稿并关闭“\(session.profile.name)”", role: .destructive) { Task { await app.closeTab(session) } }
            }
        }
        .confirmationDialog("关闭所有标签？", isPresented: $app.closeAllConfirmationPresented) {
            Button("取消", role: .cancel, action: app.cancelCloseAllTabs)
            Button("保留草稿并关闭全部", role: .destructive) { Task { await app.closeAllTabs() } }
        } message: {
            Text("未上传的编辑将保留为本机草稿，传输将取消并清理临时文件，已完成项目保留。AI 后台连接继续运行。")
        }
        .onChange(of: visibleIDs, initial: true) { _, ids in
            for session in app.sessions { session.setVisible(ids.contains(session.id)) }
        }
        .onChange(of: focusTarget) { _, id in
            if let id { focusWorkspaceSession(app, id: id) }
            else if !app.connectionPickerPresented { app.selectedSession?.terminal.view.resignTerminalInput() }
        }
    }
}

extension ConnectionCatalog {
    // 显示和筛选必须使用同一条记录，历史中可能还留着改名前的别称。
    func recentSidebarProfiles(matching search: String) -> [ConnectionProfile] {
        recent.compactMap { item in
            let row = profile(for: item.endpoint) ?? item.draft()
            return search.isEmpty || "\(row.name) \(row.displaySubtitle)".localizedStandardContains(search) ? row : nil
        }
    }
}

private struct ServerSidebar: View {
    @ObservedObject var app: AppModel
    @ObservedObject private var catalog: ConnectionCatalog
    @ViewState private var category = ConnectionPickerTab.recent
    @ViewState private var search = ""
    @ViewState private var pendingExpanded = false
    @ViewState private var deleting: ConnectionProfile?
    @ViewState private var clearingHistory = false
    init(app: AppModel) { self.app = app; catalog = app.catalog }

    private func matches(_ profile: ConnectionProfile) -> Bool {
        search.isEmpty || "\(profile.name) \(profile.displaySubtitle) \(profile.endpoint.address)".localizedStandardContains(search)
    }
    private func open(_ profile: ConnectionProfile) {
        do { try app.openProfile(profile); if let id = app.selectedSessionID { focusWorkspaceSession(app, id: id) } }
        catch { app.workspaceNotice = error.localizedDescription }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HostDockMark().frame(width: 25, height: 25)
                Text("HostDock").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(action: app.showConnections) { Image(systemName: "plus").frame(width: 16, height: 16) }
                    .buttonStyle(DockButtonStyle()).help("新建连接（⌘K）").accessibilityLabel("新建连接")
                    .disabled(app.pickerCancelling || app.shuttingDown)
            }.padding(.horizontal, 16).frame(height: 60)
            DockTabs(options: [(ConnectionPickerTab.recent, "最近访问"), (.saved, "已保存")], selection: $category)
                .padding(.horizontal, 10).accessibilityLabel("服务器分类")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(DockTheme.secondary)
                TextField("搜索服务器", text: $search).textFieldStyle(.plain).accessibilityLabel("搜索服务器")
            }.font(.system(size: 12)).padding(11).background(DockTheme.surface, in: RoundedRectangle(cornerRadius: 8)).padding(10)
            if category == .saved {
                List {
                    movableRows(app.savedProfiles.filter(matches))
                    if !app.pendingProfiles.isEmpty {
                        DisclosureGroup("待完善（\(app.pendingProfiles.count)）", isExpanded: $pendingExpanded) {
                            movableRows(app.pendingProfiles.filter(matches))
                        }.font(.system(size: 12)).foregroundStyle(DockTheme.secondary)
                    }
                    if catalog.profiles.isEmpty { empty("尚未保存服务器") }
                    else if !catalog.profiles.contains(where: matches) { empty("没有匹配的服务器") }
                }.listStyle(.plain).scrollContentBackground(.hidden)
            } else {
                let rows = catalog.recentSidebarProfiles(matching: search)
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(rows, id: \.endpoint.identity) { serverRow($0) }
                        if catalog.recent.isEmpty { empty("暂无最近访问") }
                        else if rows.isEmpty { empty("没有匹配的服务器") }
                    }.padding(.horizontal, 10).padding(.bottom, 12)
                }
            }
            if category == .recent && !catalog.recent.isEmpty {
                HStack { Spacer(); Button("清空历史") { clearingHistory = true }.buttonStyle(.plain).font(.caption).foregroundStyle(DockTheme.secondary) }
                    .padding(14).disabled(catalog.loadError != nil || app.updatingRecords)
            }
        }
        .background(DockTheme.background).disabled(app.shuttingDown)
        .confirmationDialog("删除服务器记录及已保存的认证？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            if let profile = deleting { Button("删除“\(profile.name)”", role: .destructive) {
                Task { do { try await app.removeProfile(profile) } catch { app.workspaceNotice = error.localizedDescription }; deleting = nil }
            } }
        }
        .confirmationDialog("清空最近访问？已保存服务器和认证将保留。", isPresented: $clearingHistory) {
            Button("清空历史", role: .destructive) { do { try catalog.clearHistory() } catch { app.workspaceNotice = error.localizedDescription } }
        }
    }

    private func movableRows(_ profiles: [ConnectionProfile]) -> some View {
        ForEach(profiles) { profile in
            HStack(spacing: 0) {
                serverRow(profile, movable: true)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11)).foregroundStyle(DockTheme.secondary)
                    .frame(width: 24, height: 36).accessibilityHidden(true).allowsHitTesting(false)
            }
            .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 3, trailing: 4))
            .listRowSeparator(.hidden)
        }
        .onMove { offsets, destination in
            var ids = profiles.map(\.id)
            ids.move(fromOffsets: offsets, toOffset: destination)
            do { try catalog.reorderProfiles(ids) }
            catch { app.workspaceNotice = error.localizedDescription }
        }
    }

    private func empty(_ message: String) -> some View {
        Text(message).font(.system(size: 12)).foregroundStyle(DockTheme.secondary).padding(.vertical, 22)
    }

    private func serverRow(_ profile: ConnectionProfile, movable: Bool = false) -> some View {
        let opened = app.sessions.filter { $0.profile.id == profile.id || $0.profile.endpoint == profile.endpoint }
        let label = HStack(spacing: 6) {
            SidebarLabel(name: profile.name, address: profile.displaySubtitle, symbol: "server.rack")
            Spacer(minLength: 0)
            if !opened.isEmpty { Circle().fill(opened.contains(where: \.needsAttention) ? Color.orange : opened.contains(where: \.connectionIndicatorHealthy) ? Color.green : DockTheme.secondary).frame(width: 5, height: 5) }
        }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(opened.contains { $0.id == app.selectedSessionID } ? DockTheme.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        return Group {
            if movable {
                // 原生 List 需要接收拖动起点。仅在轻点完成时打开，避免按钮跟踪按下后截走拖动。
                label.contentShape(Rectangle()).onTapGesture { open(profile) }
                    .focusable()
                    .onKeyPress(keys: [.return, .space], phases: .down) { _ in open(profile); return .handled }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(profile.name)，\(profile.displaySubtitle)")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open(profile) }
            } else {
                Button { open(profile) } label: { label }.buttonStyle(.plain)
            }
        }.modifier(DockHoverCursor())
            .contextMenu {
                Button("打开连接") { open(profile) }
                Button("复制服务器 IP") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(profile.targetHost, forType: .string)
                }
                Button("编辑服务器…") { app.showProfile(profile, editing: true) }.disabled(app.isActive(profile))
                Button("修改认证…") { app.showProfile(profile, authenticating: true) }.disabled(app.isActive(profile))
                if catalog.profiles.contains(where: { $0.id == profile.id }) {
                    Divider()
                    Button("删除服务器…", role: .destructive) { deleting = profile }.disabled(app.isActive(profile))
                }
            }
    }
}

private struct WorkspaceTabs: View {
    @ObservedObject var app: AppModel
    var body: some View {
        HStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(app.workspaceTabIDs, id: \.self) { id in
                            Group {
                                if let session = app.sessions.first(where: { $0.id == id }) {
                                    ConnectionTab(app: app, session: session)
                                } else if let record = app.recordTabs.first(where: { $0.id == id }) {
                                    AutomationRecordTab(app: app, record: record)
                                }
                            }.id(id).task(id: app.selectedSessionID == id) { @MainActor in
                                guard app.selectedSessionID == id else { return }
                                await Task.yield()
                                guard !Task.isCancelled, app.selectedSessionID == id, app.workspaceTabIDs.contains(id) else { return }
                                app.diagnostics.record(.tabScrollStarted, id: id, tabs: app.workspaceTabIDs.count, critical: true)
                                proxy.scrollTo(id, anchor: .trailing)
                                app.diagnostics.record(.tabScrollFinished, id: id)
                            }
                        }
                    }.padding(.horizontal, 8)
                }.scrollIndicators(.hidden)
            }.frame(maxWidth: .infinity)
            DockTabs(options: WorkspaceLayout.allCases.map { ($0, $0.title) }, selection: Binding(get: { app.workspace.layout }, set: app.setLayout))
                .frame(width: 186).accessibilityLabel("工作区布局").disabled(app.workspaceTabIDs.isEmpty)
            Button(app.closingTabs ? "关闭中…" : "关闭全部", action: app.requestCloseAllTabs)
                .buttonStyle(DockButtonStyle()).disabled(!app.canCloseAllTabs)
                .help("关闭人工连接和记录查看标签，AI 后台不受影响")
            AutomationBackgroundButton(app: app).padding(.trailing, 12)
        }.frame(height: 60).background(DockTheme.surface)
    }
}

private struct ConnectionTab: View {
    @ObservedObject var app: AppModel
    @ObservedObject var session: SessionModel
    private var region: Int? { app.workspace.slots.prefix(app.workspace.layout.rawValue).firstIndex(of: session.id) }
    private var active: Bool { app.selectedSessionID == session.id }
    var body: some View {
        HStack(spacing: 0) {
            Button { app.selectTab(session.id); focusWorkspaceSession(app, id: session.id) } label: {
                tabLabel
            }.buttonStyle(.plain)
            Button { app.requestCloseTab(session) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 30, height: 36).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("关闭会话并断开").accessibilityLabel("关闭“\(app.tabTitle(session))”")
        }
        .background(region != nil ? DockTheme.accent.opacity(0.14) : DockTheme.background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? DockTheme.accent : region != nil ? DockTheme.accent.opacity(0.35) : DockTheme.border, lineWidth: active ? 2 : 1))
        .help("\(session.profile.name)\n\(session.profile.displaySubtitle)\n\(session.status)")
        .contextMenu { menuActions }.modifier(DockHoverCursor())
    }
    private var tabLabel: some View {
        HStack(spacing: 7) {
            Circle().fill(session.needsAttention ? Color.orange : session.connectionIndicatorHealthy ? Color.green : DockTheme.secondary).frame(width: 6, height: 6)
            Text(app.tabTitle(session)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                .frame(maxWidth: 170, alignment: .leading)
            if let region, app.workspace.layout != .single {
                Text("\(region + 1)").font(.system(size: 10, weight: .semibold, design: .rounded))
                    .frame(width: 18, height: 18).background(DockTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("显示在区域 \(region + 1)")
            }
            if session.transferring { ProgressView(value: session.progress).frame(width: 28) }
        }.padding(.leading, 12).padding(.trailing, 5).frame(height: 36).contentShape(Rectangle())
    }
    @ViewBuilder private var menuActions: some View {
        Button("断开连接，保留标签", action: session.disconnect).disabled(!session.connected || session.disconnecting)
        Button("重新连接") { app.reconnect(session) }.disabled(!app.canReconnect(session))
        Button("修改认证…") { app.showConnection(session, authenticating: true) }.disabled(session.busy || session.connected)
        Button("关闭会话并断开") { app.requestCloseTab(session) }
        Divider()
        Button("关闭所有标签", action: app.requestCloseAllTabs).disabled(!app.canCloseAllTabs)
    }
}

private struct WorkspaceGrid: View {
    @ObservedObject var app: AppModel
    @ViewState private var columnStart: Double?
    @ViewState private var rowStart: Double?
    var body: some View {
        GeometryReader { geometry in
            if let expanded = app.workspace.expandedSessionID, let session = app.sessions.first(where: { $0.id == expanded }) {
                VStack(spacing: 0) {
                    HStack { Button { app.workspace.expandedSessionID = nil } label: { Label("返回分屏", systemImage: "rectangle.split.2x2") }.buttonStyle(DockButtonStyle()); Spacer() }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    SessionPanel(app: app, session: session).id(session.id)
                }
            } else if let expanded = app.workspace.expandedSessionID, let record = app.recordTabs.first(where: { $0.id == expanded }) {
                VStack(spacing: 0) {
                    HStack { Button { app.workspace.expandedSessionID = nil } label: { Label("返回分屏", systemImage: "rectangle.split.2x2") }.buttonStyle(DockButtonStyle()); Spacer() }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    AutomationRecordView(app: app, record: record).id(record.id)
                }
            } else if app.workspace.layout == .single { cell(0) }
            else {
                let width = max(1, geometry.size.width - 7)
                let height = max(1, geometry.size.height - 7)
                VStack(spacing: 0) {
                    row(0, width: width).frame(height: app.workspace.layout == .quad ? height * app.workspace.rowFraction : geometry.size.height)
                    if app.workspace.layout == .quad {
                        Rectangle().fill(DockTheme.border).frame(height: 1).frame(height: 7).contentShape(Rectangle())
                            .modifier(DockHoverCursor(cursor: .resizeUpDown)).help("拖动调整上下区域")
                            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                if rowStart == nil { rowStart = app.workspace.rowFraction }
                                app.workspace.rowFraction = min(0.8, max(0.2, (rowStart ?? 0.5) + value.translation.height / height))
                            }.onEnded { _ in rowStart = nil })
                        row(2, width: width)
                    }
                }
            }
        }.padding(10)
    }
    private func row(_ first: Int, width: Double) -> some View {
        HStack(spacing: 0) {
            cell(first).frame(width: width * app.workspace.columnFraction)
            Rectangle().fill(DockTheme.border).frame(width: 1).frame(width: 7).contentShape(Rectangle())
                .modifier(DockHoverCursor(cursor: .resizeLeftRight)).help("拖动调整左右区域")
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if columnStart == nil { columnStart = app.workspace.columnFraction }
                    app.workspace.columnFraction = min(0.8, max(0.2, (columnStart ?? 0.5) + value.translation.width / width))
                }.onEnded { _ in columnStart = nil })
            cell(first + 1)
        }
    }
    private func cell(_ index: Int) -> some View {
        let session = app.sessions.first { $0.id == app.workspace.slots[index] }
        let record = app.recordTabs.first { $0.id == app.workspace.slots[index] }
        return WorkspaceCell(app: app, session: session, record: record, index: index)
    }
}

private struct WorkspaceCell: View {
    @ObservedObject var app: AppModel
    let session: SessionModel?
    let record: AutomationRecord?
    let index: Int
    private var active: Bool { app.workspace.activeSlot == index }
    var body: some View {
        VStack(spacing: 0) {
            if let session {
                if app.workspace.layout != .single {
                    SplitPaneHeader(app: app, session: session, index: index)
                    Rectangle().fill(DockTheme.border).frame(height: 1)
                }
                SessionPanel(app: app, session: session, compact: app.workspace.layout != .single).id(session.id)
            } else if let record {
                if app.workspace.layout != .single {
                    HStack {
                        Label("AI · 只读", systemImage: "eye").font(.system(size: 12))
                        Spacer()
                        Button { app.removeFromSplit(index) } label: { Image(systemName: "xmark").frame(width: 32, height: 32) }
                            .buttonStyle(.plain).help("移出分屏，保留查看标签和 AI 连接")
                    }.padding(.horizontal, 12).frame(height: 42)
                    Divider()
                }
                AutomationRecordView(app: app, record: record).id(record.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "server.rack").font(.system(size: 28, weight: .light)).foregroundStyle(DockTheme.accent)
                    Text(app.workspaceTabIDs.isEmpty ? "选择服务器，开始工作" : active ? "点击服务器或标签，填入此区域" : "点击选择此空位")
                        .font(.system(size: 14, weight: .medium))
                    Button("新建连接", action: app.showConnections).buttonStyle(DockButtonStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(DockTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(active && app.workspace.layout != .single ? DockTheme.accent : DockTheme.border, lineWidth: active && app.workspace.layout != .single ? 2 : 1).allowsHitTesting(false))
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            app.focusPane(index)
        })
        .accessibilityElement(children: .contain).accessibilityLabel("区域 \(index + 1)\(active ? "，活动区域" : "")")
    }
}

private struct SplitPaneHeader: View {
    @ObservedObject var app: AppModel
    @ObservedObject var session: SessionModel
    let index: Int
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(session.needsAttention ? Color.orange : session.connectionIndicatorHealthy ? Color.green : DockTheme.secondary).frame(width: 5, height: 5)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.tabTitle(session)).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(session.profile.displaySubtitle).font(.system(size: 10, design: .monospaced)).foregroundStyle(DockTheme.secondary).lineLimit(1)
            }.help(session.profile.name + "\n" + session.profile.displaySubtitle)
            Spacer(minLength: 0)
            Button { app.openWorkspaceFiles(session) } label: { Label("文件", systemImage: "folder").font(.system(size: 12)) }
                .buttonStyle(.plain).padding(8).background(DockTheme.background, in: RoundedRectangle(cornerRadius: 6))
                .help("放大此区域，打开完整文件工作区").disabled(!session.connected)
            Button { app.removeFromSplit(index) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 32, height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).modifier(DockHoverCursor()).help("移出分屏，保留连接")
                .accessibilityLabel("将“\(app.tabTitle(session))”移出分屏，保留连接")
        }.padding(.horizontal, 12).frame(height: 52)
    }
}
