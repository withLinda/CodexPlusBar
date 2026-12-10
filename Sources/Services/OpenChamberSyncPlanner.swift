import Foundation

enum OpenChamberSyncError: LocalizedError, Equatable {
    case catalogUnavailable, changed, stateUnavailable
    var errorDescription: String? {
        switch self {
        case .catalogUnavailable: "Save the profile list successfully before syncing OpenChamber."
        case .changed: "Accounts changed during sync. Sync will retry."
        case .stateUnavailable: "OpenChamber sync history could not be saved or read. Automatic removal is paused."
        }
    }
}

struct OpenChamberSyncCatalog: Sendable {
    let generation: UInt64
    let profiles: [PlusProfile]
    let isTrusted: Bool
    var nativeSelectionProtection = NativeSelectionProtection()
    var isUserInitiated = false
}

struct OpenChamberSyncAccount: Equatable, Sendable {
    let id: String
    let label: String
    let active: Bool
    let identity: OpenCodeOpenAIIdentity
    init(id: String, label: String, active: Bool, identity: OpenCodeOpenAIIdentity) {
        self.id = id; self.label = label; self.active = active; self.identity = identity
    }
    init(_ entry: OpenCodeStoredCredential) throws {
        self.init(id: entry.id, label: entry.label, active: entry.active, identity: try entry.openAIIdentity())
    }
}

struct OpenChamberSyncPlan: Sendable {
    var restoreProfileIDs: [UUID] = []
    var bindings: [UUID: String] = [:]
    var renames: [String: String] = [:]
    var removeIDs: [String] = []
    var replacementActiveID: String?
    var needsSignInProfileIDs: Set<UUID> = []
    var pendingCredentialIDs: Set<String> = []
}

enum OpenChamberSyncPlanner {
    static func plan(catalog: OpenChamberSyncCatalog, accounts: [OpenChamberSyncAccount], savedBindings: [String: String],
                     state: OpenChamberSyncState, now: Date) throws -> OpenChamberSyncPlan {
        guard catalog.isTrusted else { throw OpenChamberSyncError.catalogUnavailable }
        guard state.hasBaseline, Set(accounts.map(\.id)).count == accounts.count else { throw OpenChamberSyncError.stateUnavailable }
        var plan = OpenChamberSyncPlan()
        var chosen: [String: String] = [:]
        for profile in catalog.profiles.filter({ $0.provider == .codex }).sorted(by: { $0.sortOrder < $1.sortOrder }) {
            guard let identity = profile.openCodeOpenAIAccount else {
                plan.needsSignInProfileIDs.insert(profile.id); continue
            }
            if let id = chosen[identity.storageKey] { plan.bindings[profile.id] = id; continue }
            let matching = accounts.filter { $0.identity.matches(identity) }.sorted {
                if $0.active != $1.active { return $0.active }
                let a = $0.id == savedBindings[identity.storageKey], b = $1.id == savedBindings[identity.storageKey]
                if a != b { return a }
                return $0.id < $1.id
            }
            guard let account = matching.first else { plan.restoreProfileIDs.append(profile.id); continue }
            chosen[identity.storageKey] = account.id
            plan.bindings[profile.id] = account.id
            if plan.replacementActiveID == nil { plan.replacementActiveID = account.id }
            if profile.label != account.label { plan.renames[account.id] = profile.label }
        }
        // A missing profile or an old snapshot is not a deletion record. A current
        // profile wins even if a previous profile with the same identity was removed.
        for account in accounts where chosen[account.identity.storageKey] == nil {
            let key = account.identity.storageKey
            if catalog.nativeSelectionProtection.recordsRemoval(of: account.identity),
               let removal = state.removalTargets?[key],
               removal.event == catalog.nativeSelectionProtection.removalEvents?[key],
               removal.credentialIDs.contains(account.id) {
                plan.removeIDs.append(account.id)
            } else if let since = state.pendingSince[account.id],
                      now.timeIntervalSince(since) < OpenChamberSyncPreference.captureGraceInterval {
                plan.pendingCredentialIDs.insert(account.id)
            }
        }
        plan.removeIDs.sort()
        return plan
    }
}

struct OpenChamberSyncResult: Equatable, Sendable {
    let matchedCount: Int
    let totalCount: Int
    let needsSignInProfileIDs: Set<UUID>
    let pendingCredentialCount: Int
    let deferredActiveRemoval: Bool
    var deferredRestoreProfileIDs: Set<UUID> = []
    var deferredSelectorMutation = false
    var message: String {
        if deferredSelectorMutation { return "OpenChamber bindings synced; account changes are deferred while the expiry selector owns selection or cannot be verified." }
        if deferredActiveRemoval { return "Waiting for OpenChamber’s running sessions before removing its active login." }
        if pendingCredentialCount > 0 { return "Waiting for Save current sign-in (\(pendingCredentialCount) new login\(pendingCredentialCount == 1 ? "" : "s"))." }
        if !needsSignInProfileIDs.isEmpty { return "\(matchedCount) of \(totalCount) profiles linked; \(needsSignInProfileIDs.count) need sign-in." }
        if !deferredRestoreProfileIDs.isEmpty { return "OpenChamber connection restore will retry (\(deferredRestoreProfileIDs.count) pending)." }
        return "OpenChamber synced · \(matchedCount) profile\(matchedCount == 1 ? "" : "s")"
    }
}
