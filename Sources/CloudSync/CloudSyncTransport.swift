import CloudKit
import Foundation

protocol CloudSyncTransport: Sendable {
    var events: AsyncStream<CloudTransportEvent> { get }
    func start(owner: CloudOwner, epoch: UUID) async throws
    func syncNow() async throws
    func stop() async
}

struct CloudTransportEvent: Sendable {
    let owner: CloudOwner
    let epoch: UUID
    let value: Value
    enum Value: Sendable {
        /// Wake the coordinator to read committed changes from the journal.
        case received
        case sent([CloudSentRevision])
        case accountChanged
        case status(CloudTransportStatus)
    }
}

enum CloudTransportStatus: Equatable, Sendable {
    case syncing, upToDate
    case waitingForKey(String), quarantined(String), retrying(String), quota(String), itemFailure(String)
    case paused(CloudTransportError)
}

enum CloudTransportError: Error, Equatable, Sendable {
    case notStarted, zoneLost, storageFailure, accountChanged, invalidRecord, fetchRequired
}

/// The production delegate maps SDK events into this boundary. Tests replace only the engine.
enum CloudEngineEvent: Sendable {
    case state(Data)
    case fetched(records: [CKRecord], deletions: [CKRecord.ID])
    case zoneFetched(error: CKError?)
    case zoneSaved(error: CKError?)
    case zoneLost, accountChanged, fetchStarted, fetchFinished, sendStarted, sendFinished, engineStateFailure
    case sent(saved: [CKRecord], failed: [CloudEngineRecordFailure], deleted: [CKRecord.ID], failedDeletes: [CKRecord.ID: CKError])
}

struct CloudEngineRecordFailure: Sendable {
    let record: CKRecord
    let error: CKError
}

struct CloudEngineCallbacks: Sendable {
    let event: @Sendable (CloudEngineEvent) async -> Void
    let nextBatch: @Sendable (CKSyncEngine.SendChangesOptions.Scope, [CKSyncEngine.PendingRecordZoneChange]) async -> CKSyncEngine.RecordZoneChangeBatch?
}

protocol CloudEngineDriving: Sendable {
    func start(owner: CloudOwner, state: Data?, callbacks: CloudEngineCallbacks) async throws
    func setPending(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async
    func createZone() async
    func fetchChanges() async throws
    func sendChanges() async throws
    /// Returns only after operation callbacks have drained.
    func cancelOperations() async
}

struct CloudTransportJournalState: Codable, Equatable, Sendable {
    // Optional for journals created before coordinator admission existed.
    var catalogPublicationPaused: Bool?
    var includeSavedSessions: Bool?
    /// Coordinator clears this on every owner run. Retained snapshots become
    /// sendable only after saved-store recovery has resolved them in that run.
    var validatedSessionRecords: Set<String>?
    var initialized = false
    var zoneEstablished = false
    var zoneCreationRequested = false
    var zoneLost = false
    var inboxOrder: [UUID] = []
    var processedInbox: Set<UUID> = []
    var blockedRecords: [String: CloudRecordBlock] = [:]
    var retryAfter: [String: Date] = [:]
    var sessionProfiles: [String: UUID] = [:]
    var sessionDigests: [String: Data] = [:]
    var sessionReceipts: [String: UUID] = [:]
    /// A redelivery of a retired immutable record needs no inbox file. Different
    /// ciphertext or routing must still pass authentication and the original digest.
    var retiredSessionDeliveries: [String: Data]?
    /// Browser snapshots carry no native consumption evidence. Once superseded,
    /// never accept that immutable name again, even if the ciphertext changes.
    /// Keep exact ranges (including holes) for later explicit profile deletion.
    var retiredBrowserRevisions: [String: IndexSet]?
    var deletedBrowserRevisions: [String: IndexSet]?
    /// Allows older processed inbox entries to acquire typed evidence on restart.
    var sessionEvidenceChecked: Set<UUID>?
    /// Prior clients marked even opaque payloads as checked. Only a successful
    /// payload check permits removal. A missing result needs legacy validation.
    var sessionPayloadValid: [UUID: Bool]?
    var acknowledgedTombstones: Set<UUID> = []
    var pendingSessionDeletes: Set<String> = []
    var deletedSessions: Set<String> = []

    func isRetiredBrowser(_ name: String) -> Bool {
        guard let retiredBrowserRevisions, let key = Self.browserKey(name) else { return false }
        return retiredBrowserRevisions[key.prefix]?.contains(key.revision) == true
    }

    func isDeletedBrowser(_ name: String) -> Bool {
        guard let deletedBrowserRevisions, let key = Self.browserKey(name) else { return false }
        return deletedBrowserRevisions[key.prefix]?.contains(key.revision) == true
    }

    mutating func noteRetiredBrowserReturn(_ name: String) {
        guard let key = Self.browserKey(name) else { return }
        deletedBrowserRevisions?[key.prefix]?.remove(key.revision)
    }

    mutating func confirmRetiredBrowserDeletion(_ name: String) {
        guard let key = Self.browserKey(name) else { return }
        if deletedBrowserRevisions == nil { deletedBrowserRevisions = [:] }
        deletedBrowserRevisions?[key.prefix, default: []].insert(key.revision)
        pendingSessionDeletes.remove(name)
        retryAfter.removeValue(forKey: name)
        blockedRecords.removeValue(forKey: name)
    }

    static func browserKey(_ name: String) -> (prefix: String, revision: Int)? {
        guard let dot = name.lastIndex(of: "."), name[..<dot].hasSuffix(".browser"),
              let number = Int(name[name.index(after: dot)...]), number > 0, number < Int.max,
              name[name.index(after: dot)...] == String(number) else { return nil }
        return (String(name[..<dot]), number)
    }

    /// Limit the number of expanded names in the journal even after years of
    /// browser refreshes. Acknowledgements free slots for the next batch.
    mutating func queueRetiredBrowserDeletes() {
        guard !acknowledgedTombstones.isEmpty, let retiredBrowserRevisions else { return }
        for (prefix, revisions) in retiredBrowserRevisions {
            guard let profile = Self.browserProfile(prefix), acknowledgedTombstones.contains(profile) else { continue }
            for revision in revisions.subtracting(deletedBrowserRevisions?[prefix] ?? []) {
                guard pendingSessionDeletes.count < 256 else { return }
                pendingSessionDeletes.insert("\(prefix).\(revision)")
            }
        }
    }

    private static func browserProfile(_ prefix: String) -> UUID? {
        let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "session", parts[3] == "browser",
              let profile = UUID(uuidString: String(parts[1])), parts[1] == profile.uuidString.lowercased(),
              let device = UUID(uuidString: String(parts[2])), parts[2] == device.uuidString.lowercased() else { return nil }
        return profile
    }

    func validate(in state: CloudJournalState) throws {
        guard Set(inboxOrder).count == inboxOrder.count,
              validatedSessionRecords?.allSatisfy({ state.sessions[$0] != nil }) != false,
              inboxOrder.allSatisfy({ state.receipts[$0] != nil }),
              processedInbox.isSubset(of: Set(inboxOrder)),
              sessionEvidenceChecked?.isSubset(of: processedInbox) != false,
              sessionPayloadValid?.keys.allSatisfy({ sessionEvidenceChecked?.contains($0) == true }) != false,
              state.receivedEnvelopes.values.allSatisfy({ !isRetiredBrowser($0.recordName) }),
              state.sessions.keys.allSatisfy({ !isRetiredBrowser($0) }),
              pendingSessionDeletes.allSatisfy({ sessionProfiles[$0] != nil || isRetiredBrowser($0) }),
              sessionProfiles.keys.allSatisfy({ $0.hasPrefix("session.") }),
              sessionDigests.values.allSatisfy({ $0.count == 32 }),
              retiredSessionDeliveries?.allSatisfy({ sessionDigests[$0.key] != nil && $0.value.count == 32 }) != false,
              retiredBrowserRevisions?.allSatisfy({ Self.browserProfile($0.key) != nil && ($0.value.first ?? 0) > 0 }) != false,
              deletedBrowserRevisions?.allSatisfy({ $0.value.isSubset(of: retiredBrowserRevisions?[$0.key] ?? []) }) != false,
              sessionReceipts.values.allSatisfy({ processedInbox.contains($0) }),
              retryAfter.values.allSatisfy({ $0.timeIntervalSince1970.isFinite }) else { throw CloudJournalError.invalidState }
    }
}

/// CKSyncEngine.cancelOperations() may return before operations complete. Closing gates
/// new batch providers; terminal will/did pairs, not the cancellation return, drain leases.
actor CloudEngineOperationDrain {
    private var closing = false
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func canProvideBatch() -> Bool { !closing }
    func beginOperation() { active += 1 }
    func endOperation() {
        active = max(0, active - 1)
        if active == 0 {
            let pending = waiters; waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }
    func close() { closing = true }
    func waitForCompletion() async {
        if active > 0 { await withCheckedContinuation { waiters.append($0) } }
    }
}

enum CloudRecordBlock: String, Codable, Sendable {
    case invalid, quota, permanent, deleted
}

/// Serializes complete async operations, not just their individual actor turns.
/// A delegate state update cannot overtake the preceding inbox fsync during an await.
actor CloudTransportSerial {
    private var tail: Task<Void, Never>?
    func run<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let operation = Task { await previous?.value; return try await body() }
        tail = Task { _ = try? await operation.value }
        return try await operation.value
    }
}
