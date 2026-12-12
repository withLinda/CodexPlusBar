import Darwin
import Foundation

/// No cached state: every operation locks and reloads, including after an uncertain rename.
/// The lock also prevents lost updates between multiple journal instances/processes.
actor CloudSyncJournal {
    static let maximumJournalBytes = 64 * 1_024 * 1_024
    static let maximumAssetBytes = 16 * 1_024 * 1_024
    let paths: CloudSyncPaths
    let owner: CloudOwner
    private let io: CloudJournalIO

    init(root: URL = CloudSyncPaths().root, owner: CloudOwner, io: CloudJournalIO = .init()) {
        paths = CloudSyncPaths(root: root)
        self.owner = owner
        self.io = io
    }

    func load() throws -> CloudJournalState {
        try catalogState()
    }

    /// MainActor catalog admission uses these synchronous operations so no local
    /// edit can interleave with its durable intent/write/receipt window. The same
    /// root flock serializes them with transport actor transactions and processes.
    nonisolated func catalogState() throws -> CloudJournalState {
        try withStorage { _, partition, inbox in try readState(partition: partition, inbox: inbox) }
    }

    /// Offline admission probes existing disk state only. Never create a partition,
    /// lock, device identity or engine just because a previous owner is remembered.
    nonisolated func existingCatalogState() throws -> CloudJournalState? {
        func existingDirectory(_ open: () throws -> Int32) throws -> Int32? {
            do { return try open() }
            catch let error as POSIXError where error.code == .ENOENT { return nil }
        }
        guard let root = try existingDirectory({ try CloudPrivateFiles.openRoot(paths.root, io: io, create: false) }) else { return nil }
        defer { close(root) }
        guard let owners = try existingDirectory({ try CloudPrivateFiles.directory("owners", in: root, io: io, create: false) }) else { return nil }
        defer { close(owners) }
        guard let partition = try existingDirectory({ try CloudPrivateFiles.directory(CloudSyncPaths.ownerDigest(owner), in: owners, io: io, create: false) }) else { return nil }
        defer { close(partition) }
        guard let lock = try CloudPrivateFiles.openFile(".lock", in: root) else { throw CloudJournalError.invalidState }
        defer { flock(lock, LOCK_UN); close(lock) }
        while flock(lock, LOCK_SH) != 0 { if errno != EINTR { throw CloudPrivateFiles.systemError() } }
        guard let bytes = try CloudPrivateFiles.read("journal.json", in: partition, limit: Self.maximumJournalBytes) else { return nil }
        let state = try CloudJournalCoding.decode(CloudJournalState.self, from: bytes)
        try state.validate(expectedOwner: owner)
        return state
    }

    func transaction<T: Sendable>(_ body: @Sendable (inout CloudJournalState) throws -> T) throws -> T {
        try catalogTransaction(body)
    }

    nonisolated func catalogTransaction<T>(_ body: (inout CloudJournalState) throws -> T) throws -> T {
        try withStorage { _, partition, inbox in
            let persisted = try readPersistedState(partition: partition, inbox: inbox)
            let previous = persisted ?? CloudJournalState(owner: owner)
            var next = previous
            let result = try body(&next)
            // readPersistedState has validated the current bytes and recovered any
            // uncertain journal rename under this lock. Preserve first-write semantics.
            if persisted != nil, next == previous {
                // The body can run arbitrary synchronous work. Keep the asset
                // integrity check on its return side even when no write is needed.
                try validateAssets(next, inbox: inbox)
                return result
            }
            try validateTransition(from: previous, to: next)
            // Generic transactions can attach an orphan (including one left by a
            // failed asset-directory fsync). Only its first publication needs a sync.
            let additions = next.receivedEnvelopes.compactMap { id, envelope in
                previous.receivedEnvelopes[id] == nil ? envelope.asset : nil
            }
            try writeState(next, partition: partition, inbox: inbox, syncBeforePublication: additions)
            return result
        }
    }

    func deviceState() throws -> CloudSyncDeviceState {
        guard !owner.container.isEmpty, !owner.userRecordName.isEmpty else { throw CloudJournalError.invalidState }
        return try CloudSyncPreferencesStore(root: paths.root, io: io).update { _ in }
    }

    /// Specialized setup boundary, not a retryable transaction body. `create` inserts an
    /// immutable Keychain item while the cross-process journal lock is held. Only its UUID
    /// is journaled. Orphans after a pre-commit failure are harmless and never published.
    func writerKeyID(deviceID: UUID, create: @Sendable () throws -> UUID) throws -> UUID {
        try withStorage { _, partition, inbox in
            var state = try readState(partition: partition, inbox: inbox)
            if let existing = state.writerKeyIDs?[deviceID] { return existing }
            let id = try create()
            if state.writerKeyIDs == nil { state.writerKeyIDs = [:] }
            state.writerKeyIDs?[deviceID] = id
            try writeState(state, partition: partition, inbox: inbox)
            return id
        }
    }

    func setPreferences(_ preferences: CloudSyncPreferences) throws {
        guard !owner.container.isEmpty, !owner.userRecordName.isEmpty else { throw CloudJournalError.invalidState }
        try CloudSyncPreferencesStore(root: paths.root, io: io).update { $0 = preferences }
    }

    /// The ciphertext is fsynced before its envelope or engine cursor can be published.
    /// A failed journal commit deliberately leaves the copied asset for recovery.
    /// Returns the delivery descriptor; a retired redelivery has no inbox entry.
    @discardableResult
    func receive(id: UUID = UUID(), recordName: String, metadata: Data = Data(), systemFields: Data = Data(),
                 ciphertext: Data, engineState: Data? = nil, transportManaged: Bool = false) throws -> CloudReceivedEnvelope {
        guard !ciphertext.isEmpty, ciphertext.count <= Self.maximumAssetBytes else { throw CloudJournalError.tooLarge }
        guard !recordName.isEmpty else { throw CloudJournalError.invalidState }
        let asset = CloudCiphertextReference(fileName: id.uuidString.lowercased() + ".asset", byteCount: ciphertext.count,
                                            digest: CloudJournalCoding.digest(ciphertext))
        let envelope = CloudReceivedEnvelope(id: id, recordName: recordName, metadata: metadata, systemFields: systemFields, asset: asset)
        return try withStorage { _, partition, inbox in
            var state = try readState(partition: partition, inbox: inbox)
            // A different process may have compacted this name since the
            // transport took its batch snapshot. Never republish retired bytes.
            if state.transport?.isRetiredBrowser(recordName) == true {
                if state.transport?.isDeletedBrowser(recordName) == true || engineState != nil {
                    state.transport?.noteRetiredBrowserReturn(recordName)
                    if let engineState { state.engineState = engineState }
                    try writeState(state, partition: partition, inbox: inbox)
                }
                return envelope
            }
            let published = state.receivedEnvelopes[id]
            // A validated inbox order can only contain IDs with receipts.
            let appendToOrder = transportManaged && (published == nil || state.transport?.inboxOrder.contains(id) != true)
            if let existing = published {
                guard existing == envelope else { throw CloudJournalError.invalidState }
                if !appendToOrder, engineState == nil || engineState == state.engineState { return existing }
            } else {
                guard state.receipts[id] == nil else { throw CloudJournalError.invalidTransition }
                state.receivedEnvelopes[id] = envelope
                state.receipts[id] = .init(phase: .received)
            }
            if let engineState { state.engineState = engineState }
            if appendToOrder {
                if state.transport == nil { state.transport = .init() }
                state.transport?.inboxOrder.append(id)
            }
            // Validate everything and bound the encoded state before mutating the inbox.
            try state.validate(expectedOwner: owner)
            let bytes = try encodedState(state)
            if published == nil {
                if let existing = try CloudPrivateFiles.read(asset.fileName, in: inbox, limit: Self.maximumAssetBytes) {
                    guard existing == ciphertext else { throw CloudJournalError.assetMismatch }
                    // This may be a retry after an uncertain asset rename.
                    try confirmDurability(asset.fileName, in: inbox)
                } else {
                    try CloudPrivateFiles.replace(asset.fileName, bytes: ciphertext, in: inbox, io: io)
                }
            }
            try validateAssets(state, inbox: inbox)
            try CloudPrivateFiles.replace("journal.json", bytes: bytes, in: partition, io: io)
            return envelope
        }
    }

    func ciphertext(for id: UUID) throws -> Data {
        try withStorage { _, partition, inbox in
            let state = try readState(partition: partition, inbox: inbox)
            guard let envelope = state.receivedEnvelopes[id] else { throw CloudJournalError.missingAsset }
            return try readAsset(envelope.asset, inbox: inbox)
        }
    }

    /// Read one immutable reference from a validated snapshot. A reader using
    /// this across awaits must revalidate its snapshot before publishing results.
    func ciphertext(fromSnapshot envelope: CloudReceivedEnvelope) throws -> Data {
        try withStorage { _, _, inbox in try readAsset(envelope.asset, inbox: inbox) }
    }

    /// Snapshot and bytes share the lock with compaction. A stale transport order
    /// snapshot can safely skip a receipt completed in the meantime.
    func pendingInboxItem(_ id: UUID) throws -> (CloudJournalState, CloudReceivedEnvelope, Data)? {
        try withStorage { _, partition, inbox in
            let state = try readState(partition: partition, inbox: inbox)
            guard let envelope = state.receivedEnvelopes[id], state.receipts[id]?.phase != .applied else { return nil }
            return (state, envelope, try readAsset(envelope.asset, inbox: inbox))
        }
    }

    /// Run before startup reconciliation (which may already have no headroom)
    /// and once per replay batch, under the same lock as inbox publication.
    @discardableResult
    func compactSessionHistory(atStartup: Bool = false,
                               legacy: (codec: CloudRecordCodec, keys: [UUID: CloudEncryptionKey])? = nil) throws -> CloudJournalState {
        try withStorage { _, partition, inbox in
            var state = try readState(partition: partition, inbox: inbox)
            var changed = false
            if atStartup, !state.sessions.isEmpty, state.restoreIntent == nil, state.restoreProfileRemap == nil {
                let previous = state
                state.compactLocalSessions()
                changed = state != previous
            }
            if let legacy {
                for id in state.transport?.sessionEvidenceChecked ?? [] where state.transport?.sessionPayloadValid?[id] == nil {
                    try Task.checkCancellation()
                    guard let stored = state.receivedEnvelopes[id],
                          let routing = try? JSONDecoder().decode(CloudRecordRouting.self, from: stored.metadata),
                          let key = legacy.keys[routing.keyID] else { continue }
                    let envelope = CloudRecordEnvelope(id: id, recordName: stored.recordName, routing: routing,
                        ciphertext: try readAsset(stored.asset, inbox: inbox), systemFields: stored.systemFields)
                    guard case .session(let document) = try? legacy.codec.decode(envelope, owner: owner, key: key),
                          state.transport?.sessionDigests[stored.recordName] == CloudJournalCoding.digest(try CloudJournalCoding.encode(document))
                    else { continue }
                    let valid = state.rememberSessionConsumption(document)
                    if state.transport?.sessionPayloadValid == nil { state.transport?.sessionPayloadValid = [:] }
                    state.transport?.sessionPayloadValid?[id] = valid
                    changed = true
                }
            }
            changed = state.retireSupersededSessions() || changed
            try finishCompaction(&state, changed: changed, partition: partition, inbox: inbox)
            return state
        }
    }

    /// Keep documents, tombstones, clocks and every pending application.
    nonisolated func compactCompletedCatalog() throws {
        try withStorage { _, partition, inbox in
            var state = try readState(partition: partition, inbox: inbox)
            let ordered = state.transport?.inboxOrder ?? []
            let orderedIDs = Set(ordered)
            let sessionIDs = state.transport.map { Set($0.sessionReceipts.values) } ?? []
            let ids = ordered + state.receipts.keys.filter { !orderedIDs.contains($0) }.sorted { $0.uuidString < $1.uuidString }
            var removed: Set<UUID> = []
            for id in ids {
                guard state.receipts[id]?.phase == .applied, let envelope = state.receivedEnvelopes[id],
                      envelope.recordName.hasPrefix("profile.") || envelope.recordName == CloudJournalState.orderRecordName,
                      !sessionIDs.contains(id) else { continue }
                if state.completedCatalogReceipts == nil { state.completedCatalogReceipts = [:] }
                state.completedCatalogReceipts?[envelope.recordName] = id
                if state.catalogAssetCleanup == nil { state.catalogAssetCleanup = [] }
                state.catalogAssetCleanup?.insert(envelope.asset.fileName)
                state.receipts.removeValue(forKey: id)
                state.receivedEnvelopes.removeValue(forKey: id)
                removed.insert(id)
            }
            if !removed.isEmpty {
                state.transport?.inboxOrder.removeAll { removed.contains($0) }
                state.transport?.processedInbox.subtract(removed)
            }
            try finishCompaction(&state, changed: !removed.isEmpty, partition: partition, inbox: inbox)
        }
    }

    /// Never unlink until the new references and retry list are durable. A crash
    /// after unlink is safe: removing an already absent asset is idempotent.
    nonisolated private func finishCompaction(_ state: inout CloudJournalState, changed: Bool,
                                              partition: Int32, inbox: Int32) throws {
        if changed { try writeState(state, partition: partition, inbox: inbox) }
        guard let cleanup = state.catalogAssetCleanup, !cleanup.isEmpty else { return }
        for name in cleanup.sorted() {
            try io.before(.cleanupUnlink, name)
            try CloudPrivateFiles.remove(name, in: inbox)
        }
        state.catalogAssetCleanup = nil
        try writeState(state, partition: partition, inbox: inbox)
    }

    /// Unlink only after durable removal of the reference and a durable applied receipt.
    /// If replacement is uncertain, keep the bytes. Unreferenced crash leftovers are not auto-deleted.
    func removeAppliedEnvelope(_ id: UUID) throws {
        try withStorage { _, partition, inbox in
            var state = try readState(partition: partition, inbox: inbox)
            guard state.receipts[id]?.phase == .applied else { throw CloudJournalError.invalidTransition }
            guard let envelope = state.receivedEnvelopes.removeValue(forKey: id) else { return }
            try writeState(state, partition: partition, inbox: inbox)
            try CloudPrivateFiles.remove(envelope.asset.fileName, in: inbox)
        }
    }

    nonisolated private func readState(partition: Int32, inbox: Int32) throws -> CloudJournalState {
        try readPersistedState(partition: partition, inbox: inbox) ?? CloudJournalState(owner: owner)
    }

    nonisolated private func readPersistedState(partition: Int32, inbox: Int32) throws -> CloudJournalState? {
        guard let bytes = try CloudPrivateFiles.read("journal.json", in: partition, limit: Self.maximumJournalBytes) else { return nil }
        let state = try CloudJournalCoding.decode(CloudJournalState.self, from: bytes)
        try state.validate(expectedOwner: owner)
        try validateAssets(state, inbox: inbox)
        // A prior process may have renamed successfully but failed its parent fsync.
        // Do not return a usable receipt/cursor until the visible commit is durable.
        try confirmDurability("journal.json", in: partition)
        return state
    }

    nonisolated private func writeState(_ state: CloudJournalState, partition: Int32, inbox: Int32,
                                        syncBeforePublication: [CloudCiphertextReference] = []) throws {
        try state.validate(expectedOwner: owner)
        try validateAssets(state, inbox: inbox)
        for asset in syncBeforePublication {
            try confirmDurability(asset.fileName, in: inbox)
        }
        try CloudPrivateFiles.replace("journal.json", bytes: encodedState(state), in: partition, io: io)
    }

    nonisolated private func encodedState(_ state: CloudJournalState) throws -> Data {
        let bytes = try CloudJournalCoding.encode(state)
        guard bytes.count <= Self.maximumJournalBytes else { throw CloudJournalError.tooLarge }
        return bytes
    }

    nonisolated private func validateAssets(_ state: CloudJournalState, inbox: Int32) throws {
        for envelope in state.receivedEnvelopes.values { _ = try readAsset(envelope.asset, inbox: inbox) }
    }

    nonisolated private func readAsset(_ reference: CloudCiphertextReference, inbox: Int32) throws -> Data {
        guard let bytes = try CloudPrivateFiles.read(reference.fileName, in: inbox, limit: Self.maximumAssetBytes) else {
            throw CloudJournalError.missingAsset
        }
        guard bytes.count == reference.byteCount, CloudJournalCoding.digest(bytes) == reference.digest else {
            throw CloudJournalError.assetMismatch
        }
        return bytes
    }

    nonisolated private func confirmDurability(_ name: String, in directory: Int32) throws {
        do {
            try io.before(.recoverySync, name)
            try CloudPrivateFiles.synchronize(name, in: directory)
        } catch { throw CloudJournalError.commitUncertain(name) }
    }

    nonisolated private func validateTransition(from previous: CloudJournalState, to next: CloudJournalState) throws {
        guard next.lamportCounter >= previous.lamportCounter else { throw CloudJournalError.invalidState }
        for (device, keyID) in previous.writerKeyIDs ?? [:] {
            guard next.writerKeyIDs?[device] == keyID else { throw CloudJournalError.invalidTransition }
        }
        for (name, generation) in previous.recordGenerations {
            guard (next.recordGenerations[name] ?? 0) >= generation else { throw CloudJournalError.invalidState }
        }
        for (scope, values) in previous.consumedSessionGenerations ?? [:] {
            guard values.isSubset(of: next.consumedSessionGenerations?[scope] ?? []) else { throw CloudJournalError.invalidTransition }
        }
        for (source, revision) in previous.sessionRevisionHighWater ?? [:] {
            guard (next.sessionRevisionHighWater?[source] ?? 0) >= revision else { throw CloudJournalError.invalidTransition }
        }
        for (source, revisions) in previous.transport?.retiredBrowserRevisions ?? [:] {
            guard revisions.isSubset(of: next.transport?.retiredBrowserRevisions?[source] ?? []) else {
                throw CloudJournalError.invalidTransition
            }
        }
        for (id, receipt) in previous.receipts {
            guard let replacement = next.receipts[id] else { throw CloudJournalError.invalidTransition }
            switch receipt.phase {
            case .received:
                guard replacement.phase != .applied else { throw CloudJournalError.invalidTransition }
            case .applying:
                guard replacement.phase != .received, replacement.plan == receipt.plan else { throw CloudJournalError.invalidTransition }
            case .applied:
                guard replacement == receipt else { throw CloudJournalError.invalidTransition }
            }
        }
        for (id, envelope) in previous.receivedEnvelopes {
            if let replacement = next.receivedEnvelopes[id] {
                guard replacement == envelope else { throw CloudJournalError.invalidState }
            } else if next.receipts[id]?.phase != .applied { throw CloudJournalError.invalidTransition }
        }
        for (name, document) in previous.profiles where document.tombstone != nil {
            guard next.profiles[name]?.tombstone != nil else { throw CloudJournalError.invalidState }
        }
    }

    nonisolated private func withStorage<T>(_ body: (Int32, Int32, Int32) throws -> T) throws -> T {
        guard !owner.container.isEmpty, !owner.userRecordName.isEmpty else { throw CloudJournalError.invalidState }
        let root = try CloudPrivateFiles.openRoot(paths.root, io: io)
        defer { close(root) }
        let lock = try CloudPrivateFiles.lock(in: root)
        defer { flock(lock, LOCK_UN); close(lock) }
        let owners = try CloudPrivateFiles.directory("owners", in: root, io: io)
        defer { close(owners) }
        let partition = try CloudPrivateFiles.directory(CloudSyncPaths.ownerDigest(owner), in: owners, io: io)
        defer { close(partition) }
        let inbox = try CloudPrivateFiles.directory("inbox", in: partition, io: io)
        defer { close(inbox) }
        // CloudKit can drive many synchronous journal operations in one callback.
        // Release Foundation's temporary decoding/encoding objects after each lock
        // scope rather than retaining them until the whole callback returns.
        return try autoreleasepool { try body(root, partition, inbox) }
    }
}

private extension CloudJournalState {
    mutating func retireSupersededSessions() -> Bool {
        guard var transport else { return false }
        var latest: [String: UInt64] = [:]
        var verified: [UUID: (source: String, revision: UInt64)] = [:]
        for id in transport.sessionEvidenceChecked ?? [] {
            guard transport.sessionPayloadValid?[id] == true,
                  receipts[id]?.phase == .received, let envelope = receivedEnvelopes[id],
                  !transport.deletedSessions.contains(envelope.recordName),
                  let profile = transport.sessionProfiles[envelope.recordName],
                  transport.sessionDigests[envelope.recordName] != nil,
                  let key = CloudRecordCodec.sessionRevision(envelope.recordName, profileID: profile) else { continue }
            verified[id] = key
            latest[key.source] = max(latest[key.source] ?? 0, key.revision)
        }

        var removed: Set<UUID> = []
        for (id, key) in verified {
            guard let envelope = receivedEnvelopes[id], dirtyGenerations[envelope.recordName] == nil else { continue }
            let name = envelope.recordName
            // The immutable digest was checked on merge. Another encryption of
            // the same document needs no second asset if the first is verified.
            let duplicate = transport.sessionReceipts[name].map { $0 != id && verified[$0] != nil } ?? false
            guard duplicate || key.revision < (latest[key.source] ?? 0) else { continue }
            if transport.sessionReceipts[name] == id {
                transport.sessionReceipts.removeValue(forKey: name)
                if transport.retiredSessionDeliveries == nil { transport.retiredSessionDeliveries = [:] }
                transport.retiredSessionDeliveries?[name] = CloudReceivedEnvelope.deliveryDigest(
                    metadata: envelope.metadata, ciphertextDigest: envelope.asset.digest)
            }
            if catalogAssetCleanup == nil { catalogAssetCleanup = [] }
            catalogAssetCleanup?.insert(envelope.asset.fileName)
            receivedEnvelopes.removeValue(forKey: id)
            receipts.removeValue(forKey: id)
            transport.sessionPayloadValid?.removeValue(forKey: id)
            removed.insert(id)
        }
        if !removed.isEmpty {
            transport.inboxOrder.removeAll { removed.contains($0) }
            transport.processedInbox.subtract(removed)
            transport.sessionEvidenceChecked?.subtract(removed)
        }

        // Old builds also saved fields for acknowledged local captures that
        // no longer have a sendable body, even if they never came back via fetch.
        let obsolete = systemFields.keys.filter { name in
            transport.sessionProfiles[name] != nil && sessions[name] == nil && dirtyGenerations[name] == nil
        }
        for name in obsolete { systemFields.removeValue(forKey: name) }

        // Browser refreshes dominate the history. Retire the name completely,
        // not just its body: the range is an unconditional replay fence. Native
        // records still need exact digests to check consumption on re-delivery.
        let retained = Set(receivedEnvelopes.values.map(\.recordName))
        for (name, profile) in transport.sessionProfiles {
            guard let browser = CloudTransportJournalState.browserKey(name),
                  sessions[name] == nil, dirtyGenerations[name] == nil, !retained.contains(name),
                  transport.blockedRecords[name] == nil, !transport.pendingSessionDeletes.contains(name),
                  !transport.deletedSessions.contains(name),
                  let key = CloudRecordCodec.sessionRevision(name, profileID: profile),
                  key.revision < max(latest[key.source] ?? 0, sessionRevisionHighWater?[key.source] ?? 0) else { continue }
            if transport.retiredBrowserRevisions == nil { transport.retiredBrowserRevisions = [:] }
            transport.retiredBrowserRevisions?[browser.prefix, default: []].insert(browser.revision)
            transport.sessionProfiles.removeValue(forKey: name)
            transport.sessionDigests.removeValue(forKey: name)
            transport.retiredSessionDeliveries?.removeValue(forKey: name)
            recordGenerations.removeValue(forKey: name)
            payloadDigests.removeValue(forKey: name)
        }
        transport.queueRetiredBrowserDeletes()
        let changed = self.transport != transport
        self.transport = transport
        return changed || !obsolete.isEmpty
    }
}
