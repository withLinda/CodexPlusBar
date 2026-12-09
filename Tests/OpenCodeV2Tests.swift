import Foundation
import Testing
@testable import CodexPlusBar

struct OpenCodeV2Tests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCHAMBER_V2_TEST_URL"] != nil))
    func isolatedExpiredSignInsUseControlledRefresh() async throws {
        try await IsolatedOpenChamberTestGate.shared.run {
            let rawURL = try #require(ProcessInfo.processInfo.environment["OPENCHAMBER_V2_TEST_URL"])
            let url = try #require(URL(string: rawURL))
            let directory = try #require(ProcessInfo.processInfo.environment["OPENCHAMBER_NATIVE_TEST_DIRECTORY"])
            let fixture = try OpenCodeAuthFixture(root: URL(fileURLWithPath: directory)); defer { fixture.remove() }
            let authorization = "Basic " + Data("opencode:fixture-password".utf8).base64EncodedString()
            let native = OpenCodeCredentialClient(baseURL: url, authorization: authorization, directory: directory)
            let client = OpenCodeV2Client(baseURL: url, authorization: authorization, homeDirectory: fixture.home)
            let original = try await client.read()
            let expired = try fixture.auth("expired-native", expires: 0)
            let rotated = try fixture.auth("expired-native", refresh: "rotated-native")
            let entry = try await native.create(id: "cred_fixture_expired", label: "Expired", value: .legacy(expired), activate: false)
            try OpenCodeSignInSnapshotStore(homeDirectory: fixture.home).saveNative(entry, identity: expired.identity())
            var profile = fixture.profile("expired-native")
            profile.openCodeOpenAIAccount = try expired.identity()
            // This production-client read formerly returned the user's generic
            // bridge error before our verifier could refresh the expired pair.
            #expect(try await client.read(id: entry.id).auth == expired)
            #expect(try await client.read() == original)
            let runtime = OpenCodeLocalRuntime(authURL: fixture.authURL, v2: client)
            let rejected = OpenCodeOpenAICredentialVerifier(request: { request in
                #expect(request.url?.path == "/oauth/token")
                return (Data(#"{"error":"invalid_grant"}"#.utf8), nativeResponse(request, 400))
            })
            let rejectingService = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: { runtime },
                                                            verifier: rejected, now: { OpenCodeAuthFixture.now }, selector: MaintenanceTestControl(state: .paused))
            let rejection = await #expect(throws: OpenCodeOpenAISwitchError.self) {
                try await rejectingService.switchTo(profile: profile)
            }
            #expect(rejection?.requiresNewSignIn == true)
            #expect(rejection?.recovery == .unchanged)
            #expect(try await client.read() == original)
            let verifier = V2TestVerifier(refreshed: rotated)
            let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: { runtime },
                                                   verifier: verifier, now: { OpenCodeAuthFixture.now }, selector: MaintenanceTestControl(state: .paused))
            try await service.switchTo(profile: profile)
            let installed = try await client.read()
            #expect(installed.auth == rotated)
            #expect(await verifier.refreshCount == 1)
            await #expect(throws: OpenCodeOpenAIAuthError.changedWhileReading) {
                try await client.install(expired, expected: original)
            }
            #expect(try await client.read() == installed)
            _ = try await client.activate(original, expected: installed)
            try await native.remove(id: installed.id)
            try await native.remove(id: entry.id)

            // Repair an already-selected expired account as well. The old
            // bridge import called resolve() on this outgoing pair too.
            let expiredCurrent = try fixture.auth("expired-current", expires: 0)
            let rotatedCurrent = try fixture.auth("expired-current", refresh: "rotated-current")
            let currentEntry = try await native.create(id: "cred_fixture_expired_current", label: "Current",
                                                       value: .legacy(expiredCurrent), activate: true)
            var currentProfile = fixture.profile("expired-current")
            currentProfile.openCodeOpenAIAccount = try expiredCurrent.identity()
            let currentService = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: { runtime },
                                                         verifier: V2TestVerifier(refreshed: rotatedCurrent),
                                                         now: { OpenCodeAuthFixture.now }, selector: MaintenanceTestControl(state: .paused))
            try await currentService.switchTo(profile: currentProfile)
            let repaired = try await client.read()
            #expect(repaired.auth == rotatedCurrent)
            _ = try await client.activate(original, expected: repaired)
            try await native.remove(id: repaired.id)
            try await native.remove(id: currentEntry.id)
        }
    }

    @Test func nativeSnapshotSurvivesFailedRefreshInstallAndBackgroundReadback() async throws {
        let fixture = try OpenCodeAuthFixture(); defer { fixture.remove() }
        let expired = try fixture.auth("target", expires: 0)
        let refreshed = try fixture.auth("target", refresh: "rotated")
        let profile = try await fixture.prepareTarget(expired)
        let store = OpenCodeSignInSnapshotStore(homeDirectory: fixture.home)
        let native = OpenCodeStoredCredential(id: "cred_original", integrationID: "openai", label: profile.label, active: true, value: .legacy(expired))
        try store.saveNative(native, identity: expired.identity())
        let client = V2TestClient(expired, rejectedImports: 1)
        let verifier = V2TestVerifier(refreshed: refreshed)
        await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        }
        #expect(try store.loadNativeValue(identity: expired.identity())?.auth() == refreshed)
        // Sync sees the still-old live pair after the rejected installation.
        try store.saveNative(native, identity: expired.identity())
        #expect(try store.loadNativeValue(identity: expired.identity())?.auth() == refreshed)
        try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        #expect(try await client.read(id: nil).auth == refreshed)
        #expect(await verifier.refreshCount == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCHAMBER_V2_TEST_URL"] != nil))
    func isolatedServerSwitchesThroughProductionClient() async throws {
        try await IsolatedOpenChamberTestGate.shared.run { try await exerciseIsolatedBridge() }
    }

    private func exerciseIsolatedBridge() async throws {
        let rawURL = try #require(ProcessInfo.processInfo.environment["OPENCHAMBER_V2_TEST_URL"])
        let url = try #require(URL(string: rawURL))
        #expect(url.host == "127.0.0.1")
        let directory = try #require(ProcessInfo.processInfo.environment["OPENCHAMBER_NATIVE_TEST_DIRECTORY"])
        let fixture = try OpenCodeAuthFixture(root: URL(fileURLWithPath: directory))
        defer { fixture.remove() }
        let target = try fixture.auth("swift-target")
        let profile = try await fixture.prepareTarget(target)
        let legacy = try Data(contentsOf: fixture.authURL)
        let client = OpenCodeV2Client(baseURL: url,
                                     authorization: "Basic " + Data("opencode:fixture-password".utf8).base64EncodedString(),
                                     homeDirectory: fixture.home)
        let original = try await client.read()
        let runtime = OpenCodeLocalRuntime(authURL: fixture.authURL, v2: client)
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: { runtime },
                                               verifier: V2TestVerifier(), now: { OpenCodeAuthFixture.now }, selector: MaintenanceTestControl(state: .paused))
        var originalProfile = fixture.profile("original")
        originalProfile.label = try original.auth.identity().email
        originalProfile.openCodeOpenAIAccount = try await service.saveCurrent(for: originalProfile)
        try await service.switchTo(profile: profile)
        #expect(try await client.read().auth == target)
        try await service.switchTo(profile: originalProfile)
        #expect(try await client.read().id == original.id)
        #expect(try Data(contentsOf: fixture.authURL) == legacy)

        // Reproduce a saved binding whose native connection has been removed.
        // Only the isolated server receives this DELETE; never the installed app.
        let binding = fixture.home.appendingPathComponent(
            "Library/Application Support/CodexPlusBar/OpenChamberSignIns/\(try target.identity().storageKey).v2.json"
        )
        let removedID = try JSONDecoder().decode(String.self, from: Data(contentsOf: binding))
        var removal = URLRequest(url: url.appendingPathComponent("api/credential/\(removedID)"))
        removal.httpMethod = "DELETE"
        removal.setValue("Basic " + Data("opencode:fixture-password".utf8).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        removal.setValue(fixture.home.path, forHTTPHeaderField: "x-opencode-directory")
        let (_, response) = try await URLSession.shared.data(for: removal)
        #expect((response as? HTTPURLResponse)?.statusCode == 204)

        try await service.switchTo(profile: profile)
        let recovered = try await client.read()
        #expect(recovered.auth == target)
        #expect(recovered.id != removedID)
        #expect(try JSONDecoder().decode(String.self, from: Data(contentsOf: binding)) == recovered.id)
        try await service.switchTo(profile: originalProfile)
        try await service.switchTo(profile: profile)
        #expect(try await client.read().id == recovered.id)
        try await service.switchTo(profile: originalProfile)
        #expect(try Data(contentsOf: fixture.authURL) == legacy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCHAMBER_V2_BRIDGE_PROBE"] == "1"))
    func installedV2BridgeCanReadCurrentConnection() async throws {
        let runtime = try await OpenCodeLocalRuntime.discover()
        let client = try #require(runtime.v2)
        let legacy = try? Data(contentsOf: runtime.authURL)
        let current = try await client.read(id: nil)
        #expect(current.id.hasPrefix("cred_"))
        #expect(try !current.auth.identity().accountID.isEmpty)
        #expect(try await client.read(id: current.id).id == current.id)
        let native = try #require(runtime.credentials)
        let inventory = try await native.inventory()
        for entry in inventory.oauth {
            let stored = try await client.read(id: entry.id)
            let matchesStored = try stored.auth == entry.value.auth()
            #expect(matchesStored, "Switch reads must preserve the stored OAuth pair, including expired pairs")
        }
        let after = try await native.inventory()
        let unchanged = inventory.entries == after.entries
        #expect(unchanged, "Read-only probe must not refresh or change native credentials")
        print("Read-only OpenChamber switch probe checked \(inventory.oauth.count) saved OAuth connections.")
        #expect((try? Data(contentsOf: runtime.authURL)) == legacy)
    }

    @Test func discoveryRequiresV2IdentityAndMatchingProcess() throws {
        let url = try #require(URL(string: "http://127.0.0.1:4096/api/info"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        #expect(try OpenCodeLocalRuntime.isV2Info(Data(#"{"version":"2.0.15","pid":123}"#.utf8), response: response, processID: 123))
        #expect(throws: OpenCodeOpenAIAuthError.runtimeUnavailable) {
            try OpenCodeLocalRuntime.isV2Info(Data(#"{"version":"2.3.2","pid":123}"#.utf8), response: response,
                                               processID: 123, version: "2.3.1")
        }
        #expect(try !OpenCodeLocalRuntime.isV2Info(Data("<!doctype html><title>OpenCode</title>".utf8), response: response, processID: 123))
        for body in [#"{"version":"2.0.15","pid":456}"#, #"{"version":"3.0.0","pid":123}"#] {
            #expect(throws: OpenCodeOpenAIAuthError.runtimeUnavailable) {
                try OpenCodeLocalRuntime.isV2Info(Data(body.utf8), response: response, processID: 123)
            }
        }
        let denied = try #require(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
        #expect(throws: OpenCodeOpenAIAuthError.runtimeUnavailable) {
            try OpenCodeLocalRuntime.isV2Info(Data(), response: denied, processID: 123)
        }
        #expect(throws: OpenCodeOpenAIAuthError.environmentOverride) {
            try OpenCodeLocalRuntime.authURL(environment: ["HOME": "/fixture", "OPENCODE_DB": ":memory:"])
        }
    }

    @Test func savesV2CredentialRatherThanStaleLegacyFile() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("stale"))
        let before = try Data(contentsOf: fixture.authURL)
        let live = try fixture.auth("live")
        let client = V2TestClient(live)
        let service = service(fixture, client: client)
        let identity = try await service.saveCurrent(for: fixture.profile("live"))
        #expect(try identity == live.identity())
        #expect(try fixture.saved(identity) == live)
        #expect(try Data(contentsOf: fixture.authURL) == before)
    }

    @Test func connectionLookupDistinguishesMissingIDsFromUnreadableResponses() throws {
        let body = Data(#"{"data":{"id":"openai","connections":[{"type":"credential","id":"cred_present","method":"oauth","label":"Account"},{"type":"env","name":"OPENAI_API_KEY"}]}}"#.utf8)
        try OpenCodeV2Client.requireConnection("cred_present", in: body)
        #expect(throws: OpenCodeOpenAIAuthError.credentialNotFound) {
            try OpenCodeV2Client.requireConnection("cred_removed", in: body)
        }
        for invalid in ["<html>Sign in</html>", "{}", #"{"data":{"id":"openai"}}"#,
                        #"{"data":{"id":"anthropic","connections":[]}}"#,
                        #"{"data":{"id":"openai","connections":[{"type":"credential"}]}}"#,
                        #"{"data":{"id":"openai","connections":[{"type":"credential","id":null}]}}"#,
                        #"{"data":{"id":"openai","connections":[{"type":"credential","id":""}]}}"#] {
            #expect(throws: OpenCodeOpenAIAuthError.bridgeUnavailable) {
                try OpenCodeV2Client.requireConnection("cred_removed", in: Data(invalid.utf8))
            }
        }
    }

    @Test func removedBindingRetainsRotatedSnapshotAfterFailedVerificationForRetry() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let expired = try fixture.auth("target", expires: 0)
        let profile = try await fixture.prepareTarget(expired)
        let binding = try staleBinding(fixture, identity: expired.identity())
        let original = try fixture.auth("original")
        let client = V2TestClient(original)
        let rotated = try fixture.auth("target", refresh: "rotated")
        let verifier = V2TestVerifier(failAt: 1, refreshed: rotated)
        let service = service(fixture, client: client, verifier: verifier)
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service.switchTo(profile: profile)
        }
        #expect(error?.recovery == .unchanged)
        #expect(try await client.read(id: nil).auth == original)
        #expect(try fixture.saved(expired.identity()) == rotated)
        #expect(try JSONDecoder().decode(String.self, from: Data(contentsOf: binding)) == "cred_removed")
        try await service.switchTo(profile: profile)
        let recovered = try await client.read(id: nil)
        #expect(recovered.auth == rotated)
        #expect(try JSONDecoder().decode(String.self, from: Data(contentsOf: binding)) == recovered.id)
    }

    @Test(arguments: [OpenCodeOpenAIAuthError.bridgeUnavailable, .unsupportedCredential, .invalidCredential])
    func failedBoundReadCannotFallBackToSavedTokens(failure: OpenCodeOpenAIAuthError) async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let target = try fixture.auth("target")
        let profile = try await fixture.prepareTarget(target)
        let binding = try staleBinding(fixture, identity: target.identity())
        let before = try Data(contentsOf: binding)
        let original = try fixture.auth("original")
        let client = V2TestClient(original, boundReadFailure: failure)
        let verifier = V2TestVerifier()
        do {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
            Issue.record("Expected the target read failure")
        } catch let error as OpenCodeOpenAISwitchError {
            #expect(error.requiresNewSignIn)
            #expect(error.reason == failure.localizedDescription)
        } catch {
            #expect(failure == .bridgeUnavailable)
            #expect(error as? OpenCodeOpenAIAuthError == failure)
        }
        #expect(try await client.read(id: nil).auth == original)
        #expect(try Data(contentsOf: binding) == before)
        #expect(await verifier.count == 0)
        #expect(await client.imports == 0)
    }

    @Test(arguments: ["missing", "malformed", "wrong-account"])
    func removedBindingRequiresValidMatchingSnapshot(fault: String) async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let target = try fixture.auth("target")
        let profile = try await fixture.prepareTarget(target)
        _ = try staleBinding(fixture, identity: target.identity())
        let snapshot = fixture.home.appendingPathComponent(
            "Library/Application Support/CodexPlusBar/OpenChamberSignIns/\(try target.identity().storageKey).json"
        )
        let expected: OpenCodeOpenAIAuthError
        switch fault {
        case "missing":
            try FileManager.default.removeItem(at: snapshot)
            expected = .profileCredentialMissing
        case "malformed":
            try Data("invalid".utf8).write(to: snapshot)
            expected = .invalidCredential
        default:
            try JSONEncoder().encode(fixture.auth("wrong")).write(to: snapshot)
            expected = .identityMismatch
        }
        let original = try fixture.auth("original")
        let client = V2TestClient(original)
        do {
            try await service(fixture, client: client).switchTo(profile: profile)
            Issue.record("Expected invalid target snapshot to prevent switching")
        } catch let error as OpenCodeOpenAISwitchError {
            #expect(error.requiresNewSignIn)
            #expect(error.reason == expected.localizedDescription)
        } catch {
            #expect(expected != .invalidCredential)
            #expect(error as? OpenCodeOpenAIAuthError == expected)
        }
        #expect(try await client.read(id: nil).auth == original)
        #expect(await client.imports == 0)
    }

    private func staleBinding(_ fixture: OpenCodeAuthFixture, identity: OpenCodeOpenAIIdentity) throws -> URL {
        let url = fixture.home.appendingPathComponent(
            "Library/Application Support/CodexPlusBar/OpenChamberSignIns/\(identity.storageKey).v2.json"
        )
        try JSONEncoder().encode("cred_removed").write(to: url)
        return url
    }

    @Test func legacySnapshotsImportOnceThenUseNativeActivation() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let target = try fixture.auth("target")
        let targetProfile = try await fixture.prepareTarget(target)
        let before = try Data(contentsOf: fixture.authURL)
        let original = try fixture.auth("original")
        let client = V2TestClient(original)
        let service = service(fixture, client: client)
        var originalProfile = fixture.profile("original")
        originalProfile.openCodeOpenAIAccount = try await service.saveCurrent(for: originalProfile)
        try await service.switchTo(profile: targetProfile)
        #expect(try await client.read(id: nil).auth == target)
        try await service.switchTo(profile: originalProfile)
        #expect(try await client.read(id: nil).auth == original)
        try await service.switchTo(profile: targetProfile)
        #expect(await client.imports == 1)
        #expect(await client.activations == 2)
        #expect(try Data(contentsOf: fixture.authURL) == before)
    }

    @Test func failedPostSwitchVerificationRestoresNativeConnection() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let profile = try await fixture.prepareTarget(fixture.auth("target"))
        let original = try fixture.auth("original")
        let client = V2TestClient(original)
        let verifier = V2TestVerifier(failAt: 2)
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        }
        #expect(error?.recovery == .restored)
        #expect(try await client.read(id: nil).auth == original)
    }

    @Test func lostImportResponseIsReconciledAndRolledBack() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let profile = try await fixture.prepareTarget(fixture.auth("target"))
        let original = try fixture.auth("original")
        let client = V2TestClient(original, loseImportResponse: true)
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client).switchTo(profile: profile)
        }
        #expect(error?.recovery == .restored)
        #expect(try await client.read(id: nil).auth == original)
    }

    @Test func concurrentSwitchIsNeverRolledBack() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let profile = try await fixture.prepareTarget(fixture.auth("target"))
        let external = try fixture.auth("external")
        let client = try V2TestClient(fixture.auth("original"))
        let verifier = V2TestVerifier(onVerify: { count in
            if count == 2 { await client.changeExternally(external) }
        })
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        }
        #expect(error?.recovery == .changedExternally)
        #expect(try await client.read(id: nil).auth == external)
        #expect(await client.activations == 0)
    }

    @Test func cancellationAfterInstallRestoresOriginalConnection() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let profile = try await fixture.prepareTarget(fixture.auth("target"))
        let original = try fixture.auth("original")
        let client = V2TestClient(original)
        let verifier = V2TestVerifier(onVerify: { count in
            if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        })
        let service = service(fixture, client: client, verifier: verifier)
        let error = await Task {
            await #expect(throws: OpenCodeOpenAISwitchError.self) { try await service.switchTo(profile: profile) }
        }.value
        #expect(error?.recovery == .restored)
        #expect(try await client.read(id: nil).auth == original)
    }

    @Test func refreshedCurrentAccountNeverRestoresConsumedTokens() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let expired = try fixture.auth("target", expires: 0)
        let profile = try await fixture.prepareTarget(expired)
        let refreshed = try fixture.auth("target", refresh: "rotated")
        let client = V2TestClient(expired)
        let verifier = V2TestVerifier(failAt: 1, refreshed: refreshed)
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        }
        #expect(error?.recovery == .currentSignInRefreshed)
        #expect(try await client.read(id: nil).auth == refreshed)
        #expect(try fixture.saved(refreshed.identity()) == refreshed)
    }

    @Test func refreshedInactiveCredentialSurvivesFailureAndRetry() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let expired = try fixture.auth("target", expires: 0)
        var profile = fixture.profile("target")
        let original = try fixture.auth("original")
        let client = V2TestClient(expired)
        let refreshed = try fixture.auth("target", refresh: "rotated")
        let verifier = V2TestVerifier(failAt: 1, refreshed: refreshed)
        let service = service(fixture, client: client, verifier: verifier)
        profile.openCodeOpenAIAccount = try await service.saveCurrent(for: profile)
        await client.changeExternally(original)
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) { try await service.switchTo(profile: profile) }
        #expect(error?.recovery == .restored)
        #expect(try await client.read(id: nil).auth == original)
        try await service.switchTo(profile: profile)
        #expect(try await client.read(id: nil).auth == refreshed)
        #expect(await client.imports == 1)
    }

    private func service(_ fixture: OpenCodeAuthFixture, client: V2TestClient,
                         verifier: V2TestVerifier = V2TestVerifier()) -> OpenCodeOpenAIAuthService {
        OpenCodeOpenAIAuthService(homeDirectory: fixture.home,
                                 resolveRuntime: { OpenCodeLocalRuntime(authURL: fixture.authURL, v2: client) },
                                 verifier: verifier, now: { OpenCodeAuthFixture.now }, selector: MaintenanceTestControl(state: .paused))
    }

    @Test func outgoingCredentialFailureAfterVerificationDoesNotMarkTargetBroken() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let target = try fixture.auth("target")
        let profile = try await fixture.prepareTarget(target)
        let client = V2TestClient(try fixture.auth("original"))
        let verifier = V2TestVerifier(onVerify: { _ in await client.failCurrentReads() })
        let error = await #expect(throws: OpenCodeOpenAISwitchError.self) {
            try await service(fixture, client: client, verifier: verifier).switchTo(profile: profile)
        }
        #expect(error?.requiresNewSignIn == false)
        #expect(await client.imports == 0)
        #expect(try fixture.saved(target.identity()) == target)
    }
}

private actor V2TestClient: OpenCodeV2Serving {
    private var current: OpenCodeV2Credential
    private var credentials: [String: OpenCodeV2Credential]
    private let loseImportResponse: Bool
    private let boundReadFailure: OpenCodeOpenAIAuthError?
    private(set) var imports = 0
    private(set) var activations = 0
    private var rejectedImports: Int
    private var currentReadFailure = false
    func failCurrentReads() { currentReadFailure = true }

    init(_ auth: OpenCodeOpenAIAuth, loseImportResponse: Bool = false,
          boundReadFailure: OpenCodeOpenAIAuthError? = nil, rejectedImports: Int = 0) {
        current = OpenCodeV2Credential(id: "cred_original", auth: auth)
        credentials = [current.id: current]
        self.loseImportResponse = loseImportResponse
        self.boundReadFailure = boundReadFailure
        self.rejectedImports = rejectedImports
    }

    func read(id: String?) throws -> OpenCodeV2Credential {
        if id == nil, currentReadFailure { throw OpenCodeOpenAIAuthError.invalidCredential }
        if id != nil, let boundReadFailure { throw boundReadFailure }
        guard let value = id == nil ? current : credentials[id!] else { throw OpenCodeOpenAIAuthError.credentialNotFound }
        return value
    }

    func install(_ auth: OpenCodeOpenAIAuth, expected: OpenCodeV2Credential) throws -> OpenCodeV2Credential {
        if rejectedImports > 0 { rejectedImports -= 1; throw URLError(.cannotConnectToHost) }
        guard current == expected else { throw OpenCodeOpenAIAuthError.changedWhileReading }
        imports += 1
        current = OpenCodeV2Credential(id: "cred_import_\(imports)", auth: auth)
        credentials[current.id] = current
        if loseImportResponse { throw URLError(.cancelled) }
        return current
    }

    func activate(_ credential: OpenCodeV2Credential, expected: OpenCodeV2Credential) throws -> OpenCodeV2Credential {
        guard current == expected else { throw OpenCodeOpenAIAuthError.changedWhileReading }
        activations += 1
        current = try read(id: credential.id)
        return current
    }

    func changeExternally(_ auth: OpenCodeOpenAIAuth) {
        current = OpenCodeV2Credential(id: "cred_external", auth: auth)
        credentials[current.id] = current
    }
}

private actor V2TestVerifier: OpenCodeOpenAICredentialVerifying {
    let failAt: Int?
    let refreshed: OpenCodeOpenAIAuth?
    let onVerify: @Sendable (Int) async -> Void
    var count = 0
    var refreshCount = 0

    init(failAt: Int? = nil, refreshed: OpenCodeOpenAIAuth? = nil,
         onVerify: @escaping @Sendable (Int) async -> Void = { _ in }) {
        self.failAt = failAt
        self.refreshed = refreshed
        self.onVerify = onVerify
    }

    func verify(_ auth: OpenCodeOpenAIAuth) async throws {
        count += 1
        await onVerify(count)
        if count == failAt { throw OpenCodeOpenAIVerificationError.unauthorized }
    }

    func refresh(_ auth: OpenCodeOpenAIAuth) throws -> OpenCodeOpenAIAuth {
        refreshCount += 1
        return try #require(refreshed, "Unexpected token refresh")
    }
}
