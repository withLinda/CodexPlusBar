import Foundation

protocol OpenChamberSyncServing: Sendable {
    func reconcile(catalog: OpenChamberSyncCatalog,
                   isCurrent: @escaping @Sendable (UInt64) async -> Bool) async throws -> OpenChamberSyncResult
}

actor OpenChamberSyncService: OpenChamberSyncServing {
    private let resolveClient: @Sendable (Bool) async throws -> any OpenCodeCredentialServing
    private let gate: OpenCodeOperationGate
    private let snapshots: OpenCodeSignInSnapshotStore
    private let stateStore: OpenChamberSyncStateStore
    private let verifier: any OpenCodeOpenAICredentialVerifying
    private let now: @Sendable () -> Date
    private let selector: any SelectorControlling

    init(resolveClient: @escaping @Sendable (_ allowSharedService: Bool) async throws -> any OpenCodeCredentialServing = { allowShared in
        guard let client = try await OpenCodeLocalRuntime.discover(allowSharedService: allowShared).credentials else { throw OpenCodeCredentialError.unavailable }
        return client
    }, gate: OpenCodeOperationGate = .shared, snapshots: OpenCodeSignInSnapshotStore = .init(),
         stateStore: OpenChamberSyncStateStore = .init(), verifier: any OpenCodeOpenAICredentialVerifying = OpenCodeOpenAICredentialVerifier(),
         now: @escaping @Sendable () -> Date = { .now }, selector: (any SelectorControlling)? = nil) {
        self.resolveClient = resolveClient; self.gate = gate; self.snapshots = snapshots
        self.stateStore = stateStore; self.verifier = verifier; self.now = now
        self.selector = selector ?? SelectorControlClient(homeDirectory: snapshots.homeDirectory)
    }

    func reconcile(catalog: OpenChamberSyncCatalog, isCurrent: @escaping @Sendable (UInt64) async -> Bool) async throws -> OpenChamberSyncResult {
        defer { CloudSavedSessionChange.released() }
        if catalog.isUserInitiated {
            return try await selector.withMaintenance(reason: .manualAccountChange) {
                try await self.gate.withOperation { try await self.perform(catalog: catalog, isCurrent: isCurrent) }
            }
        }
        return try await gate.withOperation { try await self.perform(catalog: catalog, isCurrent: isCurrent) }
    }

    private func perform(catalog: OpenChamberSyncCatalog, isCurrent: @escaping @Sendable (UInt64) async -> Bool) async throws -> OpenChamberSyncResult {
        guard catalog.isTrusted else { throw OpenChamberSyncError.catalogUnavailable }
        try await check(catalog, isCurrent)
        let client = try await resolveClient(catalog.isUserInitiated)
        var inventory = try await client.inventory()
        var accounts = try inventory.oauth.map(OpenChamberSyncAccount.init)
        var state = try stateStore.load().observing(accounts: accounts, now: now())
        state.captureRemovals(catalog, accounts: accounts)
        try await check(catalog, isCurrent)
        try stateStore.save(state)
        var savedBindings: [String: String] = [:]
        for profile in catalog.profiles where profile.provider == .codex {
            if let identity = profile.openCodeOpenAIAccount { savedBindings[identity.storageKey] = try snapshots.binding(identity: identity) }
        }
        func plan(_ accounts: [OpenChamberSyncAccount], _ state: OpenChamberSyncState) throws -> OpenChamberSyncPlan {
            try OpenChamberSyncPlanner.plan(catalog: catalog, accounts: accounts, savedBindings: savedBindings, state: state, now: now())
        }
        var intended = try plan(accounts, state)
        var failedRestore: Set<UUID> = []
        var needsNewSignIn: Set<UUID> = []
        var deferredSelector = false
        for id in intended.restoreProfileIDs {
            try await check(catalog, isCurrent)
            guard let profile = catalog.profiles.first(where: { $0.id == id }), let identity = profile.openCodeOpenAIAccount else { continue }
            // A previous restoration of another local row may already satisfy this identity.
            inventory = try await client.inventory()
            accounts = try inventory.oauth.map(OpenChamberSyncAccount.init)
            if accounts.contains(where: { $0.identity.matches(identity) }) { continue }
            guard await mayRestore(inventory) else { deferredSelector = true; continue }
            var value: OpenCodeCredentialValue
            do {
                guard let saved = try snapshots.loadNativeValue(identity: identity) else {
                    needsNewSignIn.insert(id); continue
                }
                value = saved
                let auth = try value.auth()
                var refresh = auth.needsRefresh(at: now())
                if !refresh {
                    do { try await verifier.verify(auth) }
                    catch OpenCodeOpenAIVerificationError.unauthorized { refresh = true }
                }
                if refresh {
                    let beforeRefresh = try await client.inventory()
                    if try beforeRefresh.oauth.contains(where: { try $0.openAIIdentity().matches(identity) }) { continue }
                    guard await mayRestore(beforeRefresh) else { deferredSelector = true; continue }
                    let rotated = try await verifier.refresh(auth)
                    guard try rotated.identity().matches(identity) else { throw OpenCodeOpenAIAuthError.identityMismatch }
                    value = value.replacingTokens(rotated)
                    // Refresh may consume the old token: persist before cancellation or the next network request.
                    try snapshots.saveRefreshed(rotated, replacing: auth)
                    try await check(catalog, isCurrent)
                    try await verifier.verify(rotated)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if (error as? OpenCodeOpenAIAuthError)?.requiresNewSignIn == true
                    || (error as? OpenCodeOpenAIVerificationError) == .unauthorized
                    || (error as? OpenCodeOpenAIVerificationError) == .reauthenticationRequired {
                    needsNewSignIn.insert(id)
                } else { failedRestore.insert(id) }
                continue
            }
            try await check(catalog, isCurrent)
            let latest = try await client.inventory()
            guard try summaries(latest) == summaries(inventory) else { throw OpenChamberSyncError.changed }
            let newID = "cred_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            state.seenCredentialIDs.insert(newID)
            try stateStore.save(state)
            try await check(catalog, isCurrent)
            guard await mayRestore(latest) else { deferredSelector = true; continue }
            let created = try await client.create(id: newID, label: profile.label, value: value, activate: false)
            _ = try await verifiedInventory(client, expected: latest.entries + [created])
            try snapshots.saveNative(created, identity: identity)
        }

        inventory = try await client.inventory()
        accounts = try inventory.oauth.map(OpenChamberSyncAccount.init)
        state = state.observing(accounts: accounts, now: now())
        intended = try plan(accounts, state)
        for (profileID, credentialID) in intended.bindings {
            guard let profile = catalog.profiles.first(where: { $0.id == profileID }), let identity = profile.openCodeOpenAIAccount,
                  let entry = inventory.oauth.first(where: { $0.id == credentialID }) else { throw OpenChamberSyncError.changed }
            try await check(catalog, isCurrent)
            try snapshots.saveNative(entry, identity: identity)
            state.pendingSince.removeValue(forKey: credentialID)
        }
        try stateStore.save(state)
        for id in intended.renames.keys.sorted() {
            try await check(catalog, isCurrent)
            let latest = try await client.inventory()
            guard try summaries(latest) == summaries(inventory) else { throw OpenChamberSyncError.changed }
            try await check(catalog, isCurrent)
            try await client.rename(id: id, label: intended.renames[id]!)
            let expected = inventory.entries.map { entry in
                var entry = entry
                if entry.id == id { entry.label = intended.renames[id]! }
                return entry
            }
            inventory = try await verifiedInventory(client, expected: expected)
        }

        var deferred = false
        // Inactive extras first. Active removal is handled last and only after an idle check.
        let removalOrder = intended.removeIDs.sorted { a, b in
            let aActive = inventory.openAI.contains { $0.id == a && $0.active }
            let bActive = inventory.openAI.contains { $0.id == b && $0.active }
            return aActive == bActive ? a < b : !aActive
        }
        for id in removalOrder {
            guard try await mayChangeSelection() else { deferredSelector = true; continue }
            try await check(catalog, isCurrent)
            let latest = try await client.inventory()
            guard try summaries(latest) == summaries(inventory) else { throw OpenChamberSyncError.changed }
            inventory = latest
            guard let target = inventory.oauth.first(where: { $0.id == id }) else { continue }
            if target.active {
                guard (try? await client.hasRunningSessions()) == false else { deferred = true; continue }
                try await check(catalog, isCurrent)
                // Idle lookup is an await too: do not override a selection made during it.
                inventory = try await verifiedInventory(client, expected: inventory.entries)
                try await check(catalog, isCurrent)
                if let replacement = intended.replacementActiveID {
                    guard try await mayChangeSelection() else { deferredSelector = true; continue }
                    inventory = try await verifiedInventory(client, expected: inventory.entries)
                    try await check(catalog, isCurrent)
                    try await client.activate(id: replacement)
                    let expected = inventory.entries.map { entry in
                        var entry = entry
                        if entry.integrationID == "openai" { entry.active = entry.id == replacement }
                        return entry
                    }
                    inventory = try await verifiedInventory(client, expected: expected)
                }
            }
            try await check(catalog, isCurrent)
            guard try await mayChangeSelection() else { deferredSelector = true; continue }
            let expected = inventory.entries
            try await client.remove(id: id) {
                // Re-read after the client's maintenance check. Another OpenCode
                // client can change selection while that check is in flight.
                if expected.contains(where: { $0.id == id && $0.active }), try await client.hasRunningSessions() {
                    throw OpenChamberSyncError.changed
                }
                _ = try await self.verifiedInventory(client, expected: expected)
                try await self.check(catalog, isCurrent)
            }
            inventory = try await verifiedInventory(client, expected: inventory.entries.filter { $0.id != id },
                                                     allowSelectionAfterActiveDeletion: target.active && intended.replacementActiveID == nil)
            state.captureRemovals(catalog, accounts: try inventory.oauth.map(OpenChamberSyncAccount.init))
            try stateStore.save(state)
        }
        try await check(catalog, isCurrent)
        let finalInventory = try await client.inventory()
        let finalAccounts = try finalInventory.oauth.map(OpenChamberSyncAccount.init)
        state = state.observing(accounts: finalAccounts, now: now())
        let finalPlan = try plan(finalAccounts, state)
        try stateStore.save(state)
        guard finalPlan.removeIDs.allSatisfy({ id in deferredSelector || (deferred && finalInventory.oauth.contains { $0.id == id && $0.active }) }),
              finalPlan.renames.isEmpty else { throw OpenChamberSyncError.changed }
        let missing = finalPlan.needsSignInProfileIDs.union(needsNewSignIn.subtracting(finalPlan.bindings.keys))
        let deferredRestore = Set(finalPlan.restoreProfileIDs).union(failedRestore)
            .subtracting(finalPlan.bindings.keys).subtracting(missing)
        return OpenChamberSyncResult(matchedCount: finalPlan.bindings.count, totalCount: catalog.profiles.filter { $0.provider == .codex }.count,
                                    needsSignInProfileIDs: missing, pendingCredentialCount: finalPlan.pendingCredentialIDs.count,
                                    deferredActiveRemoval: deferred, deferredRestoreProfileIDs: deferredRestore,
                                    deferredSelectorMutation: deferredSelector)
    }

    private func mayChangeSelection() async throws -> Bool {
        if let maintenance = SelectorMaintenanceContext.current {
            try await maintenance.validate()
            return true
        }
        return (try? await selector.status().state) == .unavailable
    }
    private func mayRestore(_ inventory: OpenCodeCredentialInventory) async -> Bool {
        if let maintenance = SelectorMaintenanceContext.current {
            do { try await maintenance.validate(); return true } catch { return false }
        }
        guard let status = try? await selector.status() else { return false }
        return !status.ownsSelection || inventory.openAI.filter(\.active).count == 1
    }

    private func check(_ catalog: OpenChamberSyncCatalog, _ isCurrent: @Sendable (UInt64) async -> Bool) async throws {
        try Task.checkCancellation()
        guard await isCurrent(catalog.generation) else { throw OpenChamberSyncError.changed }
        try Task.checkCancellation()
    }
    private func summaries(_ inventory: OpenCodeCredentialInventory) throws -> [String] {
        // Ignore rotating token bytes, but include all account selection/membership changes.
        try inventory.openAI.map { entry in
            let identity = entry.value.type == "oauth" ? try entry.openAIIdentity().storageKey : entry.value.type ?? "unknown"
            return "\(entry.id)|\(identity)|\(entry.active)|\(entry.label)"
        }.sorted()
    }

    private func verifiedInventory(_ client: any OpenCodeCredentialServing, expected: [OpenCodeStoredCredential],
                                   allowSelectionAfterActiveDeletion: Bool = false) async throws -> OpenCodeCredentialInventory {
        let actual = try await client.inventory()
        // Deleting the selected credential can make OpenCode select a remaining
        // API key itself. Membership, identity and labels still must be unchanged.
        let expected = expected.map { entry in
            var entry = entry
            if allowSelectionAfterActiveDeletion, entry.integrationID == "openai" {
                entry.active = actual.openAI.first(where: { $0.id == entry.id })?.active ?? entry.active
            }
            return entry
        }
        let expectedInventory = OpenCodeCredentialInventory(entries: expected, connectionIDs: Set(expected.filter { $0.integrationID == "openai" }.map(\.id)))
        guard try summaries(actual) == summaries(expectedInventory) else { throw OpenChamberSyncError.changed }
        return actual
    }
}
