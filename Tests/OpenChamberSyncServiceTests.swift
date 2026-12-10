import Foundation
import Testing
@testable import CodexPlusBar

struct OpenChamberSyncServiceTests {
    @Test(arguments: [true, false]) func aCompletedDeletionDoesNotRemoveALaterCLISignInAfterRestart(lostResponse: Bool) async throws {
        let f = try SyncServiceFixture(); defer { f.remove() }
        let old = try nativeCredential("expired")
        let client = SyncTestClient([old], loseDeleteResponse: lostResponse)
        let catalog = try f.catalog([], removed: [old])
        _ = try? await f.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        try #require(await client.entries.isEmpty)
        // An acknowledged delete has retired even the exact ID. After a lost
        // response only the ID from the interrupted operation may be retried.
        let new = OpenCodeStoredCredential(id: lostResponse ? "cred_new" : old.id, integrationID: "openai", label: old.label,
                                           active: true, value: old.value)
        await client.append(new)
        _ = try await f.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        #expect(await client.entries == [new])
    }

    @Test func selectionDuringLastSelectorCheckDoesNotRemoveRunningAccount() async throws {
        let f = try SyncServiceFixture(); defer { f.remove() }
        let kept = try nativeCredential("keep", active: true), old = try nativeCredential("old")
        let client = SyncTestClient([kept, old])
        let selector = SelectionDuringRemoval(client: client, target: old.id)
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: f.snapshots,
            stateStore: f.state, verifier: SyncTestVerifier(), selector: selector)
        _ = try? await service.reconcile(catalog: f.catalog([kept], removed: [old]), isCurrent: { _ in true })
        #expect(await client.entries.first(where: \.active)?.id == old.id)
        #expect(await client.entries.count == 2)
    }

    @Test func syncDeletesOnlyRecordedIdentitiesWithNoRemainingProfile() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let deleted = try nativeCredential("removed", email: "same@example.com")
        let cliOnly = try nativeCredential("cli", email: "same@example.com", active: true)
        let kept = try nativeCredential("relinked")
        let duplicate = OpenCodeStoredCredential(id: "cred_duplicate", integrationID: "openai",
            label: kept.label, active: false, value: kept.value)
        let client = SyncTestClient([deleted, cliOnly, kept, duplicate])
        var catalog = try fixture.catalog([kept])
        catalog.nativeSelectionProtection.explicitlyRemoved = try [deleted, kept].map { try $0.openAIIdentity() }
        _ = try await fixture.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        #expect(await client.entries == [cliOnly, kept, duplicate])
        #expect(await client.operations == ["remove:cred_removed"])
    }

    @Test func selectorAllowsInactiveRestoreWithoutChangingConfirmedActiveConnection() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let active = try nativeCredential("active", active: true), missing = try nativeCredential("missing")
        try fixture.snapshots.saveNative(missing, identity: missing.openAIIdentity())
        let client = SyncTestClient([active])
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, verifier: SyncTestVerifier(), selector: MaintenanceTestControl(state: .auto))
        let result = try await service.reconcile(catalog: fixture.catalog([active, missing]), isCurrent: { _ in true })
        #expect(result.matchedCount == 2)
        #expect(!result.deferredSelectorMutation)
        #expect(await client.inventory().openAI.first(where: \.active) == active)
    }

    @Test func nativeLoginAppearingDuringSnapshotVerificationPreventsSavedTokenRefresh() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let active = try nativeCredential("active", active: true), missing = try nativeCredential("missing")
        try fixture.snapshots.saveNative(missing, identity: missing.openAIIdentity())
        let client = SyncTestClient([active]), verifier = AppearingNativeVerifier(client: client, entry: missing)
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, verifier: verifier, selector: MaintenanceTestControl(state: .auto))
        let result = try await service.reconcile(catalog: fixture.catalog([active, missing]), isCurrent: { _ in true })
        #expect(await verifier.refreshes == 0)
        #expect(result.matchedCount == 2)
    }

    @Test func selectorOwnershipDefersAllRemovalsButKeepsVerifiedBindings() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha", active: true), old = try nativeCredential("old")
        let client = SyncTestClient([a, old])
        let selector = MaintenanceTestControl(state: .auto)
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, selector: selector)
        let result = try await service.reconcile(catalog: fixture.catalog([a], removed: [old]), isCurrent: { _ in true })
        #expect(result.deferredSelectorMutation)
        #expect(result.matchedCount == 1)
        #expect(await client.operations.isEmpty)
        #expect(await client.entries.count == 2)
    }

    @Test func selectorOwnershipDefersFirstNativeCredentialCreation() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let entry = try nativeCredential("alpha")
        try fixture.snapshots.saveNative(entry, identity: entry.openAIIdentity())
        let client = SyncTestClient([])
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, selector: MaintenanceTestControl(state: .auto))
        let result = try await service.reconcile(catalog: fixture.catalog([entry]), isCurrent: { _ in true })
        #expect(result.deferredSelectorMutation)
        #expect(await client.operations.isEmpty)
    }

    @Test func malformedRefreshResponseDefersRestoreInsteadOfRequestingNewSignIn() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let entry = try nativeCredential("alpha")
        try fixture.snapshots.saveNative(entry, identity: entry.openAIIdentity())
        let client = SyncTestClient([])
        let catalog = try fixture.catalog([entry])
        let verifier = OpenCodeOpenAICredentialVerifier(request: { request in
            let url = try #require(request.url)
            let refreshing = url.path == "/oauth/token"
            let response = try #require(HTTPURLResponse(url: url, statusCode: refreshing ? 200 : 401, httpVersion: nil, headerFields: nil))
            return (Data(#"{"access_token":"","refresh_token":"synthetic-new","expires_in":3600}"#.utf8), response)
        })
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, verifier: verifier, selector: SelectorControlClient(homeDirectory: fixture.home, connectionRefused: { true }))
        let result = try await service.reconcile(catalog: catalog, isCurrent: { _ in true })
        #expect(result.needsSignInProfileIDs.isEmpty)
        #expect(result.deferredRestoreProfileIDs == Set(catalog.profiles.map(\.id)))
    }

    @Test(arguments: [OpenCodeOpenAIVerificationError.unavailable, .invalidResponse, .httpStatus(500), .reauthenticationRequired])
    func restoreDistinguishesTemporaryFailureFromRejectedCredential(failure: OpenCodeOpenAIVerificationError) async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let entry = try nativeCredential("alpha")
        try fixture.snapshots.saveNative(entry, identity: entry.openAIIdentity())
        let client = SyncTestClient([])
        let catalog = try fixture.catalog([entry])
        let service = OpenChamberSyncService(resolveClient: { _ in client }, gate: .init(), snapshots: fixture.snapshots,
            stateStore: fixture.state, verifier: FailedRestoreVerifier(failure: failure), selector: SelectorControlClient(homeDirectory: fixture.home, connectionRefused: { true }))
        let result = try await service.reconcile(catalog: catalog, isCurrent: { _ in true })
        let id = try #require(catalog.profiles.first?.id)
        if failure == .reauthenticationRequired {
            #expect(result.needsSignInProfileIDs == [id])
            #expect(result.deferredRestoreProfileIDs.isEmpty)
        } else {
            #expect(result.needsSignInProfileIDs.isEmpty)
            #expect(result.deferredRestoreProfileIDs == [id])
        }
        #expect(await client.operations.isEmpty)
    }

    @Test func selectionChangeDuringIdleCheckStopsActivation() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha"), b = try nativeCredential("beta"), old = try nativeCredential("old", active: true)
        let client = SyncTestClient([a, b, old])
        await client.changeSelectionDuringIdle(to: b.id)
        await #expect(throws: OpenChamberSyncError.changed) {
            try await fixture.service(client).reconcile(catalog: fixture.catalog([a, b], removed: [old]), isCurrent: { _ in true })
        }
        #expect(await client.operations.isEmpty)
        #expect(await client.entries.first(where: \.active)?.id == b.id)
    }

    @Test func newlyActiveDuplicateAfterRenameIsNotDeletedFromStalePlan() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha", active: true)
        let duplicate = OpenCodeStoredCredential(id: "cred_duplicate", integrationID: "openai", label: a.label, active: false, value: a.value)
        let client = SyncTestClient([a, duplicate])
        await client.changeSelectionAfterRename(to: duplicate.id)
        var profile = try syncProfile(a); profile.label = "Renamed"
        await #expect(throws: OpenChamberSyncError.changed) {
            try await fixture.service(client).reconcile(catalog: .init(generation: 1, profiles: [profile], isTrusted: true), isCurrent: { _ in true })
        }
        #expect(await client.entries.count == 2)
        #expect(await client.entries.first(where: \.active)?.id == duplicate.id)
        #expect(await client.operations == ["rename:cred_alpha"])
    }

    @Test func unboundSameEmailDifferentWorkspacesRequireIdentity() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha", email: "shared@example.com", active: true)
        let b = try nativeCredential("beta", email: "shared@example.com")
        let client = SyncTestClient([a, b])
        var profile = try syncProfile(a); profile.openCodeOpenAIAccount = nil
        let runtime = OpenCodeLocalRuntime(authURL: fixture.home.appendingPathComponent("auth.json"), credentials: client)
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: { runtime }, operationGate: .init())
        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) { try await service.saveCurrent(for: profile) }
    }

    @Test func restoreDoesNotActivateRetainedAccount() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha", active: true), b = try nativeCredential("beta")
        try fixture.snapshots.saveNative(b, identity: b.openAIIdentity())
        let client = SyncTestClient([a])
        let result = try await fixture.service(client).reconcile(catalog: fixture.catalog([a, b]), isCurrent: { _ in true })
        #expect(result.matchedCount == 2)
        let entries = await client.entries
        #expect(entries.filter(\.active).map(\.id) == [a.id])
        #expect(entries.count == 2)
    }

    @Test func runningSessionsDeferActiveRemoval() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha"), old = try nativeCredential("old", active: true)
        let client = SyncTestClient([a, old], running: true)
        let result = try await fixture.service(client).reconcile(catalog: fixture.catalog([a], removed: [old]), isCurrent: { _ in true })
        #expect(result.deferredActiveRemoval)
        #expect(await client.entries.count == 2)
    }

    @Test func idleActivatesReplacementBeforeDeletingOldAccount() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let a = try nativeCredential("alpha"), old = try nativeCredential("old", active: true)
        let client = SyncTestClient([a, old])
        _ = try await fixture.service(client).reconcile(catalog: fixture.catalog([a], removed: [old]), isCurrent: { _ in true })
        #expect(await client.operations == ["activate:cred_alpha", "remove:cred_old"])
        #expect(await client.entries.map(\.id) == [a.id])
    }

    @Test func noDesiredCredentialRemovesOldAccountOnlyWhenIdle() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let old = try nativeCredential("old", active: true)
        let client = SyncTestClient([old])
        _ = try await fixture.service(client).reconcile(catalog: fixture.catalog([], removed: [old]), isCurrent: { _ in true })
        #expect(await client.entries.isEmpty)
    }

    @Test func catalogChangeStopsFurtherMutations() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let old = try nativeCredential("old")
        let client = SyncTestClient([old])
        await #expect(throws: (any Error).self) {
            try await fixture.service(client).reconcile(catalog: fixture.catalog([]), isCurrent: { _ in false })
        }
        #expect(await client.operations.isEmpty)
    }

    @Test func committedCreateLostResponseDoesNotDuplicateOnRetry() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let b = try nativeCredential("beta")
        try fixture.snapshots.saveNative(b, identity: b.openAIIdentity())
        let client = SyncTestClient([], loseCreateResponse: true)
        let catalog = try fixture.catalog([b])
        _ = try? await fixture.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        let result = try await fixture.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        #expect(result.matchedCount == 1)
        #expect(await client.entries.count == 1)
    }

    @Test func committedDeleteLostResponseConverges() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let old = try nativeCredential("old")
        let client = SyncTestClient([old], loseDeleteResponse: true)
        let catalog = try fixture.catalog([], removed: [old])
        _ = try? await fixture.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        let result = try await fixture.service(client).reconcile(catalog: catalog, isCurrent: { _ in true })
        #expect(result.matchedCount == 0)
        #expect(await client.entries.isEmpty)
    }

    @Test func nativeRotationNeverOverwrittenBySnapshot() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let old = try nativeCredential("alpha")
        try fixture.snapshots.saveNative(old, identity: old.openAIIdentity())
        var fresh = old; fresh.value.fields["refresh"] = .string("fresh")
        let client = SyncTestClient([fresh])
        _ = try await fixture.service(client).reconcile(catalog: fixture.catalog([old]), isCurrent: { _ in true })
        #expect(await client.operations.isEmpty)
        #expect(try fixture.snapshots.loadNativeValue(identity: old.openAIIdentity()) == fresh.value)
    }

    @Test func manualSaveAndSyncCannotOverlap() async throws {
        let gate = OpenCodeOperationGate(), barrier = SyncBarrier()
        let first = Task { try await gate.withOperation { await barrier.wait(); return 1 } }
        await barrier.started()
        await #expect(throws: OpenCodeOpenAIAuthError.busy) { try await gate.withOperation { 2 } }
        await barrier.release()
        #expect(try await first.value == 1)
        #expect(try await gate.withOperation { 3 } == 3)
    }

    @Test func cancelAfterRequestStopsNextWrite() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let barrier = SyncBarrier()
        let removed = try [nativeCredential("old"), nativeCredential("other")]
        let client = SyncTestClient(removed, removalBarrier: barrier)
        let service = fixture.service(client), catalog = try fixture.catalog([], removed: removed)
        let task = Task { try await service.reconcile(catalog: catalog, isCurrent: { _ in true }) }
        await barrier.started(); task.cancel(); await barrier.release()
        _ = try? await task.value
        #expect(await client.operations.count == 1)
        #expect(await client.entries.count == 1)
    }

    @Test func newlyObservedLoginSurvivesUntilSavedOrGraceExpires() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        let client = SyncTestClient([])
        _ = try await fixture.service(client).reconcile(catalog: fixture.catalog([]), isCurrent: { _ in true })
        let entry = try nativeCredential("new")
        await client.append(entry)
        let pending = try await fixture.service(client).reconcile(catalog: fixture.catalog([]), isCurrent: { _ in true })
        #expect(pending.pendingCredentialCount == 1)
        let saved = try await fixture.service(client).reconcile(catalog: fixture.catalog([entry]), isCurrent: { _ in true })
        #expect(saved.pendingCredentialCount == 0)
        #expect(saved.matchedCount == 1)
        #expect(await client.entries.count == 1)
    }
}

private actor SelectionDuringRemoval: SelectorControlling {
    let client: SyncTestClient
    let target: String
    var calls = 0
    init(client: SyncTestClient, target: String) { self.client = client; self.target = target }
    func status() async -> SelectorControlStatus {
        calls += 1
        if calls == 2 {
            await client.activate(id: target)
            await client.setRunning(true)
        }
        return .init(state: .unavailable, epoch: nil, holdsCount: 0)
    }
    func beginMaintenance(operationID: UUID, reason: SelectorMaintenanceReason) async throws -> SelectorMaintenanceHold? { nil }
    func endMaintenance(_ hold: SelectorMaintenanceHold) async throws {}
}

private struct FailedRestoreVerifier: OpenCodeOpenAICredentialVerifying {
    let failure: OpenCodeOpenAIVerificationError
    func verify(_ auth: OpenCodeOpenAIAuth) async throws { throw failure }
    func refresh(_ auth: OpenCodeOpenAIAuth) async throws -> OpenCodeOpenAIAuth { throw failure }
}

private actor AppearingNativeVerifier: OpenCodeOpenAICredentialVerifying {
    let client: SyncTestClient
    let entry: OpenCodeStoredCredential
    var refreshes = 0
    init(client: SyncTestClient, entry: OpenCodeStoredCredential) { self.client = client; self.entry = entry }
    func verify(_ auth: OpenCodeOpenAIAuth) async throws {
        await client.append(entry)
        throw OpenCodeOpenAIVerificationError.unauthorized
    }
    func refresh(_ auth: OpenCodeOpenAIAuth) async throws -> OpenCodeOpenAIAuth {
        refreshes += 1
        throw OpenCodeOpenAIVerificationError.reauthenticationRequired
    }
}

struct SyncServiceFixture {
    let home: URL
    let snapshots: OpenCodeSignInSnapshotStore
    let state: OpenChamberSyncStateStore
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        snapshots = OpenCodeSignInSnapshotStore(homeDirectory: home)
        state = OpenChamberSyncStateStore(fileURL: home.appendingPathComponent("sync.json"))
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
    func catalog(_ entries: [OpenCodeStoredCredential], removed: [OpenCodeStoredCredential] = []) throws -> OpenChamberSyncCatalog {
        .init(generation: 1, profiles: try entries.enumerated().map { index, entry in var p = try syncProfile(entry); p.sortOrder = index; return p }, isTrusted: true,
              nativeSelectionProtection: .init(explicitlyRemoved: try removed.map { try $0.openAIIdentity() }))
    }
    func service(_ client: SyncTestClient) -> OpenChamberSyncService {
        OpenChamberSyncService(resolveClient: { _ in client }, gate: OpenCodeOperationGate(), snapshots: snapshots, stateStore: state, verifier: SyncTestVerifier(),
            selector: SelectorControlClient(homeDirectory: home, connectionRefused: { true }))
    }
}

struct SyncTestVerifier: OpenCodeOpenAICredentialVerifying {
    func verify(_ auth: OpenCodeOpenAIAuth) async throws { _ = try auth.identity() }
    func refresh(_ auth: OpenCodeOpenAIAuth) async throws -> OpenCodeOpenAIAuth { auth }
}

actor SyncTestClient: OpenCodeCredentialServing {
    var entries: [OpenCodeStoredCredential]
    var operations: [String] = []
    var running: Bool
    func setRunning(_ value: Bool) { running = value }
    var loseCreateResponse: Bool
    var loseDeleteResponse: Bool
    let removalBarrier: SyncBarrier?
    var idleSelection: String?
    var renameSelection: String?
    func changeSelectionDuringIdle(to id: String) { idleSelection = id }
    func changeSelectionAfterRename(to id: String) { renameSelection = id }
    init(_ entries: [OpenCodeStoredCredential], running: Bool = false, loseCreateResponse: Bool = false, loseDeleteResponse: Bool = false, removalBarrier: SyncBarrier? = nil) {
        self.entries = entries; self.running = running; self.loseCreateResponse = loseCreateResponse; self.loseDeleteResponse = loseDeleteResponse; self.removalBarrier = removalBarrier
    }
    func append(_ entry: OpenCodeStoredCredential) { entries.append(entry) }
    func replaceValue(id: String, value: OpenCodeCredentialValue) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].value = value }
    }
    func inventory() -> OpenCodeCredentialInventory { .init(entries: entries, connectionIDs: Set(entries.filter { $0.integrationID == "openai" }.map(\.id))) }
    func create(id: String, label: String, value: OpenCodeCredentialValue, activate: Bool) throws -> OpenCodeStoredCredential {
        guard !entries.contains(where: { $0.id == id }) else { throw OpenCodeCredentialError.invalidResponse }
        if activate { for i in entries.indices where entries[i].integrationID == "openai" { entries[i].active = false } }
        let entry = OpenCodeStoredCredential(id: id, integrationID: "openai", label: label, active: activate || !entries.contains(where: { $0.active }), value: value)
        entries.append(entry); operations.append("create:" + id)
        if loseCreateResponse { loseCreateResponse = false; throw URLError(.timedOut) }
        return entry
    }
    func rename(id: String, label: String) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i].label = label }
        operations.append("rename:" + id)
        if let renameSelection { for i in entries.indices { entries[i].active = entries[i].id == renameSelection } }
    }
    func activate(id: String) { for i in entries.indices { entries[i].active = entries[i].id == id }; operations.append("activate:" + id) }
    func remove(id: String, beforeRemoval: @Sendable () async throws -> Void) async throws {
        try await beforeRemoval()
        entries.removeAll { $0.id == id }; operations.append("remove:" + id)
        if let removalBarrier { await removalBarrier.wait() }
        if loseDeleteResponse { loseDeleteResponse = false; throw URLError(.timedOut) }
    }
    func hasRunningSessions() -> Bool {
        if let idleSelection { for i in entries.indices { entries[i].active = entries[i].id == idleSelection } }
        return running
    }
}

actor SyncBarrier {
    private var continuation: CheckedContinuation<Void, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0; startedContinuation?.resume(); startedContinuation = nil } }
    func started() async { if continuation == nil { await withCheckedContinuation { startedContinuation = $0 } } }
    func release() { continuation?.resume(); continuation = nil }
}
