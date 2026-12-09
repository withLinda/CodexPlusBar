import CryptoKit
import Darwin
import Foundation

struct OpenCodeOpenAIIdentity: Codable, Equatable, Sendable {
    let accountID: String
    let userID: String
    let email: String

    var storageKey: String {
        SHA256.hash(data: Data("\(accountID)\n\(userID)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func matches(_ other: Self) -> Bool {
        accountID == other.accountID && userID == other.userID
    }
}

/// OpenCode's OAuth format, not Codex CLI's `tokens` object.
struct OpenCodeOpenAIAuth: Codable, Equatable, Sendable {
    let type: String
    let refresh: String
    let access: String
    let expires: Int64
    let accountId: String

    func identity() throws -> OpenCodeOpenAIIdentity {
        guard type == "oauth" else { throw OpenCodeOpenAIAuthError.unsupportedCredential }
        guard !refresh.isEmpty, !access.isEmpty, expires >= 0 else { throw OpenCodeOpenAIAuthError.invalidCredential }
        let claims = try accessClaims()
        guard let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let account = auth["chatgpt_account_id"] as? String, !account.isEmpty,
              account == accountId,
              let user = auth["chatgpt_user_id"] as? String, !user.isEmpty,
              let profile = claims["https://api.openai.com/profile"] as? [String: Any],
              let email = profile["email"] as? String, !email.isEmpty else {
            throw OpenCodeOpenAIAuthError.invalidCredential
        }
        // Local identity consistency check, not cryptographic JWT verification.
        return OpenCodeOpenAIIdentity(accountID: account, userID: user, email: email)
    }

    func needsRefresh(at date: Date) -> Bool {
        // OpenCode stores milliseconds; JWT exp is seconds. Neither proves that
        // the server still accepts the credential, so live verification is required.
        let cutoff = date.timeIntervalSince1970 + 30
        if Double(expires) / 1000 <= cutoff { return true }
        if let expiry = try? accessClaims()["exp"] as? Double { return expiry <= cutoff }
        return false
    }

    private func accessClaims() throws -> [String: Any] {
        let parts = access.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw OpenCodeOpenAIAuthError.invalidCredential }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenCodeOpenAIAuthError.invalidCredential
        }
        return claims
    }
}

enum OpenCodeOpenAIAuthError: LocalizedError, Equatable {
    case authFileMissing, providerMissing, unsupportedCredential, profileCredentialMissing
    case invalidCredential, identityMismatch, changedWhileReading, writeFailed
    case localInstanceRequired, ambiguousInstance, environmentOverride, runtimeUnavailable, busy
    case bridgeUnavailable, credentialNotFound
    case sharedServiceUnavailable, sharedSyncUnavailable

    var requiresNewSignIn: Bool {
        switch self {
        case .profileCredentialMissing, .credentialNotFound, .invalidCredential, .unsupportedCredential: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .authFileMissing: return "Sign in to OpenAI in the local OpenChamber instance first."
        case .providerMissing: return "No OpenAI sign-in was found in the local OpenChamber instance."
        case .unsupportedCredential: return "Connect OpenAI with ChatGPT in OpenChamber first. API-key connections cannot be switched here."
        case .profileCredentialMissing: return "Save this profile’s OpenChamber sign-in in the manager first."
        case .invalidCredential: return "This OpenChamber sign-in is incomplete. Sign in again in OpenChamber, then save it here."
        case .identityMismatch: return "The OpenChamber sign-in belongs to a different account. Select the matching profile and save again."
        case .changedWhileReading: return "OpenChamber changed its sign-in during the switch. Wait for its current work to finish, then try again."
        case .writeFailed: return "Could not save the OpenChamber sign-in. Check access to the local sign-in files."
        case .localInstanceRequired: return "Open the local OpenChamber desktop app, then try again."
        case .ambiguousInstance: return "More than one OpenCode process may be using this sign-in store. Close the other instance, then try again."
        case .environmentOverride: return "This OpenChamber instance uses a custom sign-in store that CodexPlusBar does not support."
        case .runtimeUnavailable: return "CodexPlusBar could not verify OpenChamber’s local server. For OpenChamber 2.9, turn on Use shared OpenCode service in Settings → General → OpenCode Server."
        case .sharedServiceUnavailable: return "OpenChamber has not confirmed a ready shared local service. Check the OpenCode 2.x CLI and the server status in OpenChamber → Settings → General → OpenCode Server."
        case .sharedSyncUnavailable: return "Automatic login-list sync is unavailable for a shared OpenCode service. Save, switch, or repair individual profiles instead."
        case .bridgeUnavailable: return "Could not access OpenChamber 2’s sign-in service. Check its local OpenAI connection and try again."
        case .credentialNotFound: return "This saved OpenChamber connection no longer exists. Save the account’s current sign-in again."
        case .busy: return "Another OpenChamber sign-in action is still running."
        }
    }
}

/// The native snapshot and its binding are already durable; only the display name is unconfirmed.
struct OpenChamberLabelUpdateError: LocalizedError {
    let savedIdentity: OpenCodeOpenAIIdentity
    var errorDescription: String? {
        "OpenChamber sign-in saved. The account name update wasn’t confirmed. Use Save current sign-in again to retry."
    }
}

struct OpenCodeOpenAISwitchError: LocalizedError {
    enum Recovery: Equatable, Sendable {
        case unchanged, restored, currentSignInRefreshed, changedExternally, rollbackFailed

        var message: String {
            switch self {
            case .unchanged: return "The previous local sign-in was kept."
            case .restored: return "The previous local sign-in was restored."
            case .currentSignInRefreshed: return "The same account is still selected. Its refreshed sign-in was kept, but verification did not finish."
            case .changedExternally: return "The local sign-in changed during verification. It was not overwritten; check the active account in OpenChamber."
            case .rollbackFailed: return "The previous local sign-in could not be restored. Check the active account in OpenChamber before continuing."
            }
        }
    }

    let reason: String
    let recovery: Recovery
    let requiresNewSignIn: Bool

    init(cause: any Error, recovery: Recovery, requiresNewSignIn: Bool? = nil) {
        // Do not surface arbitrary transport/decoder messages containing credentials.
        if let error = cause as? OpenCodeOpenAISwitchError {
            reason = error.reason
        } else if let error = cause as? OpenCodeOpenAIVerificationError {
            reason = error.localizedDescription
        } else if let error = cause as? OpenCodeOpenAIAuthError {
            reason = error.localizedDescription
        } else if let error = cause as? SelectorControlError {
            reason = error.localizedDescription
        } else if cause is CancellationError {
            reason = "Verification was cancelled."
        } else {
            reason = "The sign-in could not be verified. Try again."
        }
        self.recovery = recovery
        self.requiresNewSignIn = requiresNewSignIn ?? ((cause as? OpenCodeOpenAISwitchError)?.requiresNewSignIn == true
            || (cause as? OpenCodeOpenAIAuthError) == .profileCredentialMissing
            || (cause as? OpenCodeOpenAIVerificationError) == .unauthorized
            || (cause as? OpenCodeOpenAIVerificationError) == .reauthenticationRequired)
    }

    var errorDescription: String? { "Switch not completed. \(reason) \(recovery.message)" }
}

protocol OpenCodeOpenAIAuthServing: CloudSavedSessionCapturing {
    func saveCurrent(for profile: PlusProfile) async throws -> OpenCodeOpenAIIdentity
    func switchTo(profile: PlusProfile) async throws
}

/// Owns credentials off the UI actor. Never writes tokens to profiles.json or logs.
actor OpenCodeOpenAIAuthService: OpenCodeOpenAIAuthServing {
    private let homeDirectory: URL
    private let storeDirectory: URL
    private let resolveRuntime: @Sendable () async throws -> OpenCodeLocalRuntime
    private let verifier: any OpenCodeOpenAICredentialVerifying
    private let now: @Sendable () -> Date
    private var isOperating = false
    private let operationGate: OpenCodeOperationGate
    private let snapshots: OpenCodeSignInSnapshotStore
    private let selector: any SelectorControlling

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         resolveRuntime: @escaping @Sendable () async throws -> OpenCodeLocalRuntime = {
             try await OpenCodeLocalRuntime.discover()
         },
         verifier: any OpenCodeOpenAICredentialVerifying = OpenCodeOpenAICredentialVerifier(),
         now: @escaping @Sendable () -> Date = { .now },
         operationGate: OpenCodeOperationGate = .shared, selector: (any SelectorControlling)? = nil) {
        self.homeDirectory = homeDirectory
        storeDirectory = homeDirectory.appendingPathComponent("Library/Application Support/CodexPlusBar/OpenChamberSignIns")
        self.resolveRuntime = resolveRuntime
        self.verifier = verifier
        self.now = now
        self.operationGate = operationGate
        self.snapshots = OpenCodeSignInSnapshotStore(homeDirectory: homeDirectory)
        self.selector = selector ?? SelectorControlClient(homeDirectory: homeDirectory)
    }

    func saveCurrent(for profile: PlusProfile) async throws -> OpenCodeOpenAIIdentity {
        defer { CloudSavedSessionChange.released() }
        return try await operationGate.withOperation { try await self.saveCurrentUnlocked(for: profile) }
    }

    func captureSavedSession(for profile: PlusProfile) async throws -> CloudSessionPayload? {
        guard profile.provider == .codex, let identity = profile.openCodeOpenAIAccount else { return nil }
        let snapshots = snapshots
        // Read the saved vault only. Native maintenance intentionally ends in
        // Paused, so entering it for background export would disable Auto.
        return try await operationGate.withOperation { try snapshots.capture(identity) }
    }

    private func saveCurrentUnlocked(for profile: PlusProfile) async throws -> OpenCodeOpenAIIdentity {
        guard !isOperating else { throw OpenCodeOpenAIAuthError.busy }
        isOperating = true
        defer { isOperating = false }
        let runtime = try await resolveRuntime()
        try Task.checkCancellation()
        if let client = runtime.credentials {
            let inventory: OpenCodeCredentialInventory?
            do { inventory = try await client.inventory() }
            catch OpenCodeCredentialError.unavailable { inventory = nil }
            if let inventory {
                guard let current = inventory.openAI.first(where: \.active) else { throw OpenCodeOpenAIAuthError.providerMissing }
                let identity = try current.openAIIdentity()
                if profile.openCodeOpenAIAccount == nil, profile.codexSignIn == nil, profile.codexAccountKey == nil {
                    let sameEmail = try inventory.oauth.map { try $0.openAIIdentity() }.filter {
                        $0.email.caseInsensitiveCompare(identity.email) == .orderedSame
                    }
                    guard Set(sameEmail.map(\.storageKey)).count == 1 else { throw OpenCodeOpenAIAuthError.identityMismatch }
                }
                try validate(identity, for: profile)
                try snapshots.saveNative(current, identity: identity)
                if current.label != profile.label {
                    // Use the saved ID even if Auto selects another account during the request.
                    do { try await client.rename(id: current.id, label: profile.label) }
                    catch { throw OpenChamberLabelUpdateError(savedIdentity: identity) }
                }
                return identity
            }
        }
        if let v2 = runtime.v2 {
            let current = try await v2.read(id: nil)
            let identity = try current.auth.identity()
            try validate(identity, for: profile)
            try saveV2(current, identity: identity)
            return identity
        }
        let auth = try credential(in: readStore(runtime.authURL).object)
        let identity = try auth.identity()
        try validate(identity, for: profile)
        try save(auth, identity: identity)
        return identity
    }

    func switchTo(profile: PlusProfile) async throws {
        defer { CloudSavedSessionChange.released() }
        try await selector.withMaintenance(reason: .manualAccountChange) {
            try await self.operationGate.withOperation { try await self.switchToUnlocked(profile: profile) }
        }
    }

    private func switchToUnlocked(profile: PlusProfile) async throws {
        guard !isOperating else { throw OpenCodeOpenAIAuthError.busy }
        isOperating = true
        defer { isOperating = false }
        guard profile.provider == .codex, let selected = profile.openCodeOpenAIAccount else {
            throw OpenCodeOpenAIAuthError.profileCredentialMissing
        }
        let runtime = try await resolveRuntime()
        try Task.checkCancellation()
        if let v2 = runtime.v2 {
            try await switchV2(v2, selected: selected)
            return
        }
        let original = try readStore(runtime.authURL)
        let outgoing = try credential(in: original.object)
        let outgoingIdentity = try outgoing.identity()

        // OpenCode rotates refresh tokens. Save the latest outgoing pair before
        // restoring another account; do not resurrect an old snapshot on a no-op.
        try save(outgoing, identity: outgoingIdentity)
        let isCurrentAccount = selected.matches(outgoingIdentity)
        let target: OpenCodeOpenAIAuth
        do {
            if isCurrentAccount {
                target = outgoing
            } else {
                let targetURL = storeURL(for: selected)
                guard FileManager.default.fileExists(atPath: targetURL.path) else {
                    throw OpenCodeOpenAIAuthError.profileCredentialMissing
                }
                do { target = try JSONDecoder().decode(OpenCodeOpenAIAuth.self, from: Data(contentsOf: targetURL)) }
                catch { throw OpenCodeOpenAIAuthError.invalidCredential }
            }
            guard try selected.matches(target.identity()) else { throw OpenCodeOpenAIAuthError.identityMismatch }
        } catch {
            // Only errors from the selected snapshot imply that this profile needs repair.
            guard let authError = error as? OpenCodeOpenAIAuthError,
                  [.invalidCredential, .unsupportedCredential].contains(authError) else { throw error }
            throw OpenCodeOpenAISwitchError(cause: error, recovery: .unchanged, requiresNewSignIn: true)
        }

        var expected = original.data
        var installed: Data?
        var recovery = OpenCodeOpenAISwitchError.Recovery.unchanged
        do {
            let prepared = try await verifiedCredential(target) { refreshed in
                // A successful OAuth refresh may consume the old refresh token.
                // Persist immediately, even if the next request is cancelled/fails.
                try self.save(refreshed, identity: selected)
                if isCurrentAccount {
                    // This repairs the same account; rolling it back would restore
                    // a consumed token. Keep the fresh pair but report any failure.
                    let repaired = try self.replacingOpenAI(in: original.object, with: refreshed)
                    try await SelectorMaintenanceContext.settle { try await SelectorMaintenanceContext.check() }
                    try OpenCodePrivateFile.write(repaired, to: runtime.authURL, expected: expected)
                    expected = repaired
                    recovery = .currentSignInRefreshed
                }
            }
            try Task.checkCancellation()
            try requireUnchanged(runtime.authURL, expected: expected)
            if isCurrentAccount { return }

            let output = try replacingOpenAI(in: original.object, with: prepared)
            try await SelectorMaintenanceContext.check()
            try OpenCodePrivateFile.write(output, to: runtime.authURL, expected: expected)
            installed = output
            try requireUnchanged(runtime.authURL, expected: output)
            // Never rotate again during post-write verification: failure rolls
            // back only our exact write, without overwriting another process.
            try await verifier.verify(prepared)
            try Task.checkCancellation()
            try requireUnchanged(runtime.authURL, expected: output)
        } catch {
            if let installed {
                do {
                    try await SelectorMaintenanceContext.settle { try await SelectorMaintenanceContext.check() }
                    try requireUnchanged(runtime.authURL, expected: installed)
                    try OpenCodePrivateFile.write(original.data, to: runtime.authURL, expected: installed)
                    try requireUnchanged(runtime.authURL, expected: original.data)
                    recovery = .restored
                } catch OpenCodeOpenAIAuthError.changedWhileReading {
                    recovery = .changedExternally
                } catch {
                    recovery = .rollbackFailed
                }
            } else if (try? Data(contentsOf: runtime.authURL)) != expected {
                recovery = .changedExternally
            }
            throw OpenCodeOpenAISwitchError(cause: error, recovery: recovery)
        }
    }

    private func verifiedCredential(_ auth: OpenCodeOpenAIAuth,
                                    didRefresh: (OpenCodeOpenAIAuth) async throws -> Void) async throws -> OpenCodeOpenAIAuth {
        let recovered: OpenCodeOpenAIAuth
        do { recovered = try snapshots.resolved(auth) }
        catch {
            throw OpenCodeOpenAISwitchError(cause: error, recovery: .unchanged,
                                           requiresNewSignIn: (error as? OpenCodeOpenAIAuthError)?.requiresNewSignIn == true)
        }
        if recovered != auth { try await didRefresh(recovered) }
        let auth = recovered
        if !auth.needsRefresh(at: now()) {
            do {
                try await verifier.verify(auth)
                return auth
            } catch OpenCodeOpenAIVerificationError.unauthorized {
                // A non-expired token can still be rejected. Refresh only once.
            }
        }
        try Task.checkCancellation()
        try await SelectorMaintenanceContext.check()
        let refreshed = try await verifier.refresh(auth)
        guard try auth.identity().matches(refreshed.identity()) else { throw OpenCodeOpenAIAuthError.identityMismatch }
        try snapshots.saveRefreshed(refreshed, replacing: auth)
        try await didRefresh(refreshed)
        try Task.checkCancellation()
        try await verifier.verify(refreshed)
        return refreshed
    }

    private func requireUnchanged(_ url: URL, expected: Data) throws {
        guard try Data(contentsOf: url) == expected else { throw OpenCodeOpenAIAuthError.changedWhileReading }
    }

    private func replacingOpenAI(in root: [String: Any], with auth: OpenCodeOpenAIAuth) throws -> Data {
        var updated = root
        updated["openai"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(auth))
        return try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
    }

    private func validate(_ identity: OpenCodeOpenAIIdentity, for profile: PlusProfile) throws {
        guard profile.provider == .codex else { throw OpenCodeOpenAIAuthError.identityMismatch }
        if let saved = profile.openCodeOpenAIAccount {
            guard saved.matches(identity) else { throw OpenCodeOpenAIAuthError.identityMismatch }
            return
        }
        if let account = profile.codexSignIn {
            guard account.accountID == identity.accountID, account.userID == identity.userID else {
                throw OpenCodeOpenAIAuthError.identityMismatch
            }
        } else if profile.codexAccountKey != nil {
            let account = try CodexLegacySignInImporter(homeDirectory: homeDirectory).linkedAccount(for: profile)
            guard account.chatgptAccountID == identity.accountID, account.chatgptUserID == identity.userID else {
                throw OpenCodeOpenAIAuthError.identityMismatch
            }
        } else {
            guard profile.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == identity.email.lowercased() else {
                throw OpenCodeOpenAIAuthError.identityMismatch
            }
        }
    }

    private func readStore(_ url: URL) throws -> (data: Data, object: [String: Any]) {
        guard FileManager.default.fileExists(atPath: url.path) else { throw OpenCodeOpenAIAuthError.authFileMissing }
        do {
            let data = try Data(contentsOf: url)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw OpenCodeOpenAIAuthError.invalidCredential
            }
            return (data, object)
        } catch { throw OpenCodeOpenAIAuthError.invalidCredential }
    }

    private func credential(in root: [String: Any]) throws -> OpenCodeOpenAIAuth {
        guard let value = root["openai"] as? [String: Any] else { throw OpenCodeOpenAIAuthError.providerMissing }
        guard value["type"] as? String == "oauth" else { throw OpenCodeOpenAIAuthError.unsupportedCredential }
        do {
            let auth = try JSONDecoder().decode(OpenCodeOpenAIAuth.self, from: JSONSerialization.data(withJSONObject: value))
            _ = try auth.identity()
            return auth
        } catch { throw OpenCodeOpenAIAuthError.invalidCredential }
    }

    private func storeURL(for identity: OpenCodeOpenAIIdentity) -> URL {
        storeDirectory.appendingPathComponent(identity.storageKey + ".json")
    }

    private func save(_ auth: OpenCodeOpenAIAuth, identity: OpenCodeOpenAIIdentity) throws {
        do {
            let nativeURL = storeDirectory.appendingPathComponent(identity.storageKey + ".native.json")
            if FileManager.default.fileExists(atPath: nativeURL.path), let value = try snapshots.loadNativeValue(identity: identity) {
                try snapshots.saveValue(value.replacingTokens(auth), identity: identity)
            } else {
                try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storeDirectory.path)
                try OpenCodePrivateFile.write(JSONEncoder().encode(snapshots.resolved(auth)), to: storeURL(for: identity))
                CloudSavedSessionChange.committed()
            }
        } catch { throw OpenCodeOpenAIAuthError.writeFailed }
    }

    private func v2BindingURL(_ identity: OpenCodeOpenAIIdentity) -> URL {
        storeDirectory.appendingPathComponent(identity.storageKey + ".v2.json")
    }

    private func saveV2(_ credential: OpenCodeV2Credential, identity: OpenCodeOpenAIIdentity) throws {
        try save(credential.auth, identity: identity)
        try OpenCodePrivateFile.write(JSONEncoder().encode(credential.id), to: v2BindingURL(identity))
    }

    private func switchV2(_ client: any OpenCodeV2Serving, selected: OpenCodeOpenAIIdentity) async throws {
        let original = try await client.read(id: nil)
        let outgoingIdentity = try original.auth.identity()
        try saveV2(original, identity: outgoingIdentity)
        let sameAccount = selected.matches(outgoingIdentity)
        var existing: OpenCodeV2Credential?
        let target: OpenCodeOpenAIAuth
        do {
        if sameAccount {
            existing = original
        } else if FileManager.default.fileExists(atPath: v2BindingURL(selected).path) {
            let id = try JSONDecoder().decode(String.self, from: Data(contentsOf: v2BindingURL(selected)))
            do { existing = try await client.read(id: id) }
            catch OpenCodeOpenAIAuthError.credentialNotFound {
                // Native connection IDs can disappear after reconnecting or
                // removing an account. The saved OAuth snapshot remains usable
                // only after the normal identity, refresh, and live checks below.
                existing = nil
            }
        }
        if let existing {
            target = existing.auth
        } else {
            guard FileManager.default.fileExists(atPath: storeURL(for: selected).path) else {
                throw OpenCodeOpenAIAuthError.profileCredentialMissing
            }
            do { target = try JSONDecoder().decode(OpenCodeOpenAIAuth.self, from: Data(contentsOf: storeURL(for: selected))) }
            catch { throw OpenCodeOpenAIAuthError.invalidCredential }
        }
        guard try selected.matches(target.identity()) else { throw OpenCodeOpenAIAuthError.identityMismatch }
        } catch {
            guard let authError = error as? OpenCodeOpenAIAuthError,
                  [.invalidCredential, .unsupportedCredential].contains(authError) else { throw error }
            throw OpenCodeOpenAISwitchError(cause: error, recovery: .unchanged, requiresNewSignIn: true)
        }
        var expected = original
        var installed: OpenCodeV2Credential?
        var attemptedAuth: OpenCodeOpenAIAuth?
        var recovery = OpenCodeOpenAISwitchError.Recovery.unchanged
        do {
            let prepared = try await verifiedCredential(target) { refreshed in
                try self.save(refreshed, identity: selected)
                if sameAccount || existing != nil {
                    attemptedAuth = refreshed
                    let previous = expected
                    let repaired = try await SelectorMaintenanceContext.settle {
                        try await SelectorMaintenanceContext.check()
                        return try await client.install(refreshed, expected: previous)
                    }
                    expected = repaired
                    if sameAccount { recovery = .currentSignInRefreshed }
                    else { installed = repaired }
                    try self.saveV2(repaired, identity: selected)
                }
            }
            try Task.checkCancellation()
            guard try await client.read(id: nil) == expected else { throw OpenCodeOpenAIAuthError.changedWhileReading }
            if sameAccount { return }
            attemptedAuth = prepared
            let result: OpenCodeV2Credential
            try await SelectorMaintenanceContext.check()
            if let installed, installed.auth == prepared {
                result = installed
            } else if let existing, existing.auth == prepared {
                result = try await client.activate(existing, expected: expected)
            } else {
                result = try await client.install(prepared, expected: expected)
            }
            installed = result
            guard result.auth == prepared else { throw OpenCodeOpenAIAuthError.changedWhileReading }
            try saveV2(result, identity: selected)
            try await verifier.verify(result.auth)
            try Task.checkCancellation()
            guard try await client.read(id: nil) == result else { throw OpenCodeOpenAIAuthError.changedWhileReading }
        } catch {
            // A cancelled/failed HTTP response may follow a committed import.
            // Reconcile in an uncancelled task before deciding what to restore.
            let current = try? await SelectorMaintenanceContext.settle { try await client.read(id: nil) }
            if let current, sameAccount, let attemptedAuth, current.auth == attemptedAuth {
                try? saveV2(current, identity: selected)
                recovery = .currentSignInRefreshed
            } else if let current, !sameAccount,
                      current == installed || (installed == nil && attemptedAuth != nil && current.auth == attemptedAuth) {
                do {
                    let restored = try await SelectorMaintenanceContext.settle {
                        try await SelectorMaintenanceContext.check()
                        return try await client.activate(original, expected: current)
                    }
                    guard restored.id == original.id else { throw OpenCodeOpenAIAuthError.changedWhileReading }
                    recovery = .restored
                } catch OpenCodeOpenAIAuthError.changedWhileReading {
                    recovery = .changedExternally
                } catch { recovery = .rollbackFailed }
            } else if current != expected {
                recovery = current == nil ? .rollbackFailed : .changedExternally
            }
            throw OpenCodeOpenAISwitchError(cause: error, recovery: recovery)
        }
    }
}

enum OpenCodePrivateFile {
    /// Create private from the first byte, then atomically rename on the same volume.
    /// OpenCode does not participate in our lock: the optimistic check detects
    /// competing writes, but is not a cross-process compare-and-swap guarantee.
    static func write(_ data: Data, to url: URL, expected: Data? = nil, requireAbsent: Bool = false) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".auth-\(UUID()).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw OpenCodeOpenAIAuthError.writeFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            if let expected, try Data(contentsOf: url) != expected { throw OpenCodeOpenAIAuthError.changedWhileReading }
            if requireAbsent {
                // An atomic no-clobber commit: another writer may have created the file after read().
                guard link(temporary.path, url.path) == 0 else {
                    if errno == EEXIST { throw OpenCodeOpenAIAuthError.changedWhileReading }
                    throw OpenCodeOpenAIAuthError.writeFailed
                }
            } else {
                guard rename(temporary.path, url.path) == 0 else { throw OpenCodeOpenAIAuthError.writeFailed }
            }
        } catch let error as OpenCodeOpenAIAuthError { throw error }
        catch { throw OpenCodeOpenAIAuthError.writeFailed }
    }
}
