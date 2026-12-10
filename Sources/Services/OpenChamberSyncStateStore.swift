import Foundation

struct OpenChamberSyncState: Codable, Equatable, Sendable {
    var hasBaseline = false
    var seenCredentialIDs: Set<String> = []
    var pendingSince: [String: Date] = [:]
    struct Removal: Codable, Equatable, Sendable {
        let event: UUID?
        let credentialIDs: Set<String>
    }
    var removalTargets: [String: Removal]?

    /// Freeze the native IDs before sending DELETE. Even a lost response or a
    /// restart must not expand this deletion to a later CLI sign-in.
    mutating func captureRemovals(_ catalog: OpenChamberSyncCatalog, accounts: [OpenChamberSyncAccount]) {
        let policy = catalog.nativeSelectionProtection
        let current = Set(catalog.profiles.compactMap { $0.openCodeOpenAIAccount?.storageKey })
        var targets = removalTargets ?? [:]
        let removed = Set(policy.explicitlyRemoved.map(\.storageKey))
        targets = targets.filter { removed.contains($0.key) }
        for identity in policy.explicitlyRemoved {
            let key = identity.storageKey
            let event = policy.removalEvents?[key]
            if current.contains(key) {
                targets[key] = Removal(event: event, credentialIDs: [])
            } else {
                let present = Set(accounts.filter { $0.identity.matches(identity) }.map(\.id))
                let pending: Set<String>
                if let previous = targets[key], previous.event == event {
                    pending = previous.credentialIDs.intersection(present)
                } else { pending = present }
                targets[key] = Removal(event: event, credentialIDs: pending)
            }
        }
        removalTargets = targets
    }

    static func baseline(_ accounts: [OpenChamberSyncAccount]) -> Self {
        Self(hasBaseline: true, seenCredentialIDs: Set(accounts.map(\.id)), pendingSince: [:])
    }

    func observing(accounts: [OpenChamberSyncAccount], now: Date) -> Self {
        guard hasBaseline else { return .baseline(accounts) }
        var result = self
        let ids = Set(accounts.map(\.id))
        for id in ids.subtracting(seenCredentialIDs) { result.pendingSince[id] = now }
        result.seenCredentialIDs.formUnion(ids)
        result.pendingSince = result.pendingSince.filter { ids.contains($0.key) }
        return result
    }
}

struct OpenChamberSyncStateStore: Sendable {
    let fileURL: URL
    init(fileURL: URL = JSONFileStorage.applicationSupportFileURL(named: "OpenChamberSyncState.json")) { self.fileURL = fileURL }
    func load() throws -> OpenChamberSyncState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .init() }
        guard let data = try? Data(contentsOf: fileURL), let result = try? JSONDecoder().decode(OpenChamberSyncState.self, from: data),
              result.pendingSince.keys.allSatisfy({ result.seenCredentialIDs.contains($0) }) else {
            throw OpenChamberSyncError.stateUnavailable
        }
        return result
    }
    func save(_ state: OpenChamberSyncState) throws {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try OpenCodePrivateFile.write(JSONEncoder().encode(state), to: fileURL)
        } catch { throw OpenChamberSyncError.stateUnavailable }
    }
}
