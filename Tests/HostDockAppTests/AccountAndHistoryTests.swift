import Foundation
import HostDockCore
import Testing
@testable import HostDock

private actor DeletionCredentials: CredentialStore {
    enum Failure { case remove, restore, silentRestore }
    let failure: Failure
    private var value: String? = "synthetic-original"
    init(_ failure: Failure) { self.failure = failure }
    func read(account: String) -> String? { value }
    func remove(account: String) throws {
        if failure == .remove { throw HostDockError("模拟凭据删除失败") }
        value = nil
    }
    func save(_ password: String, account: String) throws {
        if failure == .restore { throw HostDockError("模拟回滚失败") }
        if failure != .silentRestore { value = password }
    }
}

actor ControlledRecordStorage: AutomationRecordStorage {
    private let base: FileAutomationRecordStorage
    private var refusing = false
    private var delayReads = false
    init(directory: URL) { base = FileAutomationRecordStorage(directory: directory) }
    func refuseChanges(_ value: Bool) { refusing = value }
    func delayEvents(_ value: Bool) { delayReads = value }
    func loadRecords() async throws -> AutomationRecordSnapshot { try await base.loadRecords() }
    func loadEvents(_ id: UUID) async throws -> [AutomationRecordEvent] {
        let events = try await base.loadEvents(id)
        if delayReads { try await Task.sleep(for: .milliseconds(180)) }
        return events
    }
    func loadProtections() async throws -> [AutomationProtection] { try await base.loadProtections() }
    func write(_ command: AutomationRecordWrite) async throws {
        if case .protections = command, refusing { throw HostDockError("模拟保护状态拒绝写入") }
        try await base.write(command)
    }
    func flush() async throws { try await base.flush() }
}

@MainActor
@Test func temporaryLoginKeepsSameAccountsSavedCredentialAndProfileAfterRestart() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    for useKey in [false, true] {
        var saved = try fixture.profiles[0].validated()
        saved.lastValidatedAt = Date()
        if useKey {
            saved.authenticationKind = .ed25519Key
            saved.privateKeyPath = fixture.remote(0) + "/payload.txt"
            saved.keyRequiresPassphrase = true
        }
        let store = MemoryConnectionStorage(ConnectionDocument(profiles: [saved]))
        let credentials = MemoryCredentialStore()
        try await credentials.save("synthetic-original", account: saved.credentialAccount)
        let first = FakeSessionConnection(home: fixture.remote(0))
        let app = fixture.app(transports: [first], storage: store, credentials: credentials)
        app.showConnections()
        var temporary = saved
        temporary.id = UUID()
        temporary.name = "临时别名"
        temporary.remoteStartDirectory = fixture.remote(1)
        let session = try app.connectFromPicker(profile: temporary, password: "synthetic-once", rememberPassword: false)
        try await waitUntil { session.connected && !session.connecting }
        #expect(await first.authenticationSecrets == ["synthetic-once"])
        #expect(session.remote.path == fixture.remote(1))
        #expect(app.catalog.recent.count == 1)
        await app.shutdown()
        let second = FakeSessionConnection(home: fixture.remote(0))
        let restarted = fixture.app(transports: [second], storage: store, credentials: credentials)
        await restarted.refreshSavedConnections()
        #expect(restarted.savedProfiles == [saved])
        #expect(try await credentials.read(account: saved.credentialAccount) == "synthetic-original")
        try restarted.openProfile(saved)
        try await waitUntil { restarted.connectionPickerPresented || restarted.selectedSession?.connected == true }
        #expect(!restarted.connectionPickerPresented)
        #expect(await second.authenticationSecrets == ["synthetic-original"])
        await restarted.shutdown()
    }
}

@MainActor
@Test func refusedProfileDeletionRestoresSavedConnectionAndOrder() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    var profiles = try fixture.profiles.map { try $0.validated() }
    profiles[0].lastValidatedAt = Date()
    let saved = profiles[0]
    let storage = MemoryConnectionStorage(ConnectionDocument(profiles: profiles))
    let credentials = MemoryCredentialStore()
    try await credentials.save("synthetic-original", account: saved.credentialAccount)
    let app = fixture.app(transports: [], storage: storage, credentials: credentials)
    await app.refreshSavedConnections()
    storage.rejectsWrites = true
    await #expect(throws: (any Error).self) { try await app.removeProfile(saved) }
    #expect(app.catalog.document.profiles == profiles)
    #expect(app.readyProfileIDs.contains(saved.id))
    storage.rejectsWrites = false
    await app.shutdown()
    let transport = FakeSessionConnection(home: fixture.remote(0))
    let restarted = fixture.app(transports: [transport], storage: storage, credentials: credentials)
    await restarted.refreshSavedConnections()
    #expect(restarted.catalog.document.profiles == profiles)
    try restarted.openProfile(saved)
    try await waitUntil { restarted.connectionPickerPresented || restarted.selectedSession?.connected == true }
    #expect(await transport.authenticationSecrets == ["synthetic-original"])
    await restarted.shutdown()
}

@MainActor
@Test func rejectedCredentialRemovalOrRollbackDoesNotMisrepresentReadiness() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    var profile = try fixture.profiles[0].validated()
    profile.lastValidatedAt = Date()
    for mode in [DeletionCredentials.Failure.remove, .restore, .silentRestore] {
        let storage = MemoryConnectionStorage(ConnectionDocument(profiles: [profile]))
        let credentials = DeletionCredentials(mode)
        let app = fixture.app(transports: [], storage: storage, credentials: credentials)
        await app.refreshSavedConnections()
        storage.rejectsWrites = mode != .remove
        do {
            try await app.removeProfile(profile)
            Issue.record("删除失败不应报告成功")
        } catch {
            if mode != .remove { #expect(error.localizedDescription.contains("恢复")) }
        }
        #expect(storage.load().profiles == [profile])
        #expect(app.readyProfileIDs.contains(profile.id) == (mode == .remove))
        #expect(await credentials.read(account: profile.credentialAccount) == (mode == .remove ? "synthetic-original" : nil))
        await app.shutdown()
    }
}

@MainActor
@Test func failedEarlyReleaseCannotUnlockOnOrdinaryFlushOrRestart() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    var other = fixture.profiles[0]
    other.id = UUID()
    other.endpoint.username = "other"
    let profiles = [fixture.profiles[0], other]
    let directory = fixture.root.appendingPathComponent("protection")
    let storage = ControlledRecordStorage(directory: directory)
    let history = AutomationRecords(storage: storage)
    let (app, controller) = try await recordController(fixture, transports: [], profiles: profiles, records: history)
    let id = UUID(), target = other.targetHost
    history.protect(host: target, sessionIDs: [id])
    try await history.flush()
    let original = try #require(history.protection(host: target))
    await storage.refuseChanges(true)
    await history.release(original.serverKey)
    #expect(history.notice != nil)
    #expect(!history.canRetrySaving)
    #expect(history.protection(sessionID: id)?.until == original.until)
    await storage.refuseChanges(false)
    try await history.flush()
    for profile in profiles {
        let response = await controller.handle(ControlRequest(command: "connect", arguments: ["profile": profile.id.uuidString]))
        #expect(response.error?.code == "SERVER_PROTECTED")
    }
    await controller.setEnabled(false); await app.shutdown()
    let restarted = AutomationRecords(storage: FileAutomationRecordStorage(directory: directory))
    await restarted.restore()
    #expect(restarted.protection(host: target)?.until == original.until)
    #expect(restarted.protection(sessionID: id)?.until == original.until)
    await restarted.release(original.serverKey)
    #expect(restarted.protectedServers.isEmpty)
    #expect(try await storage.loadProtections().isEmpty)
}

@MainActor
@Test func closingARecordDuringLoadingDoesNotReopenItOrLoseOutput() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let storage = ControlledRecordStorage(directory: fixture.root.appendingPathComponent("records"))
    let history = AutomationRecords(storage: storage)
    let app = fixture.app(transports: [], automationRecords: history)
    await history.restore()
    let record = history.begin(profile: fixture.profiles[0], sessionID: UUID())
    history.emit(record, kind: .result, title: "first")
    try await history.flush()
    await storage.delayEvents(true)
    app.showRecord(record)
    try await waitUntil { record.loading }
    app.closeRecord(record.id)
    history.emit(record, kind: .result, title: "second")
    try await history.flush()
    try await Task.sleep(for: .milliseconds(250))
    #expect(app.recordTabs.isEmpty && !record.loaded && !record.loading && record.events.isEmpty)
    app.showRecord(record)
    try await waitUntil { record.loading }
    history.emit(record, kind: .result, title: "third")
    try await waitUntil { record.loaded && !record.loading }
    #expect(record.events.map(\.title) == ["first", "second", "third"])
    #expect(app.recordTabs.count == 1)
    await app.shutdown()
}

@MainActor
@Test func offlineRecordCleanupIsScopedToOneSessionAfterHistoryDeletion() async throws {
    let fixture = try SessionFixture(); defer { fixture.clean() }
    let transports = (0..<3).map { _ in FakeSessionConnection(home: fixture.remote(0)) }
    let (app, controller) = try await recordController(fixture, transports: transports)
    for _ in transports {
        try #require(await controller.handle(ControlRequest(command: "connect", arguments: ["profile": fixture.profiles[0].id.uuidString])).ok)
    }
    let old = app.backgroundSessions[0], second = app.backgroundSessions[1], online = app.backgroundSessions[2]
    for session in [old, second] {
        try #require(await controller.handle(ControlRequest(command: "disconnect", arguments: ["session": session.id.uuidString])).ok)
    }
    let history = app.automationRecords
    let record = try #require(history.record(sessionID: old.id))
    let trace = RecordOpenTrace(recordID: record.id, window: nil, diagnostics: .disabled)
    try #require(app.requestRecordOpen(trace))
    await history.delete(record)
    trace.disappeared()
    try await waitUntil { app.pendingRecordOpen == nil }
    #expect(app.workspaceNotice?.contains("已删除") == true)
    #expect(app.recordTabs.isEmpty && history.record(sessionID: old.id) == nil)
    #expect(controller.canClear(old) && !controller.canClear(online))
    await controller.protectAndStop(old.id)
    await controller.clearFinishedConnections(only: old.id)
    await controller.clearFinishedConnections(only: online.id)
    #expect(app.backgroundSessions.map(\.id) == [second.id, online.id])
    #expect(online.connected && history.protectedServers.isEmpty)
    #expect(history.record(sessionID: second.id) != nil)
    await controller.setEnabled(false); await app.shutdown()
}

@Test func dateOfLatestAbnormalRunSurvivesANormalExitWithoutCallingItTheLastRun() throws {
    let fixture = try DiagnosticFixture(); defer { fixture.clean() }
    let earlier = fixture.log()
    earlier.flush()
    let normal = fixture.log()
    normal.markNormalExit()
    let current = fixture.log()
    let status = current.status()
    #expect(status.previousRun?.id == earlier.run.id)
    let text = try #require(status.recentAbnormalRun)
    #expect(text.contains(Date(timeIntervalSince1970: earlier.run.startedAt).formatted(date: .abbreviated, time: .shortened)))
    #expect(!text.contains("上次未正常结束"))
    current.markNormalExit()
}
