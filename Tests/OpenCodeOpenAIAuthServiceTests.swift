import Foundation
import Testing
@testable import CodexPlusBar

struct OpenCodeOpenAIAuthServiceTests {
    @Test func saveRenamesOnlyTheVerifiedNativeAccount() async throws {
        let fixture = try SyncServiceFixture(); defer { fixture.remove() }
        var active = try nativeCredential("work", active: true)
        let personal = try nativeCredential("personal")
        var profile = try syncProfile(active)
        profile.label = "Work profile"
        active.label = "OpenAI"
        let client = SyncTestClient([active, personal])
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: {
            OpenCodeLocalRuntime(authURL: fixture.home.appendingPathComponent("auth.json"), credentials: client)
        }, operationGate: .init())

        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) {
            _ = try await service.saveCurrent(for: syncProfile(personal))
        }
        #expect(await client.operations.isEmpty)
        let identity = try await service.saveCurrent(for: profile)
        _ = try await service.saveCurrent(for: profile)
        var renamed = active
        renamed.label = "Work profile"
        #expect(await client.entries == [renamed, personal])
        #expect(await client.operations == ["rename:" + active.id])
        #expect(try fixture.snapshots.binding(identity: identity) == active.id)
    }

    @Test func selectorRestartDuringVerificationPreventsLocalCredentialWrite() async throws {
        let fixture = try OpenCodeAuthFixture(); defer { fixture.remove() }
        let target = try fixture.auth("target"), original = try fixture.auth("original")
        let profile = try await fixture.prepareTarget(target)
        try fixture.write(original)
        let selector = MaintenanceTestControl(state: .auto)
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home,
            resolveRuntime: { OpenCodeLocalRuntime(authURL: fixture.authURL) },
            verifier: OpenCodeOpenAICredentialVerifier(request: { request in
                await selector.restart()
                return (Data(#"{"rate_limit":{}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }), operationGate: .init(), selector: selector)
        await #expect(throws: (any Error).self) { try await service.switchTo(profile: profile) }
        #expect(try fixture.current() == original)
    }

    @Test func manualSwitchObtainsAndReleasesMaintenanceOutsideTheLocalGate() async throws {
        let fixture = try OpenCodeAuthFixture(); defer { fixture.remove() }
        let target = try fixture.auth("target"), original = try fixture.auth("original")
        let profile = try await fixture.prepareTarget(target)
        try fixture.write(original)
        let gate = OpenCodeOperationGate()
        let selector = MaintenanceTestControl(state: .auto, gate: gate)
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home,
            resolveRuntime: { OpenCodeLocalRuntime(authURL: fixture.authURL) }, verifier: OpenCodeOpenAICredentialVerifier(request: { request in
                (Data(#"{"rate_limit":{}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }),
            operationGate: gate, selector: selector)
        try await service.switchTo(profile: profile)
        #expect(try fixture.current() == target)
        #expect(await selector.events.first == "begin")
        #expect(await selector.events.last == "end")
        #expect(await selector.state == .paused)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCHAMBER_RUNTIME_PROBE"] == "1"))
    func installedLocalRuntimeCanBeDiscoveredReadOnly() async throws {
        let runtime = try await OpenCodeLocalRuntime.discover()
        #expect(runtime.authURL.lastPathComponent == "auth.json")
        #expect(runtime.authURL.isFileURL)
        let client = try #require(runtime.credentials as? OpenCodeCredentialClient)
        #expect(try await client.supportsStoredCredentials())
        // Same read-only preflight as the bulk check; never print credentials or refresh accounts.
        _ = try await client.inventory()
    }

    @Test(arguments: ["Contents/MacOS/OpenChamber", "Contents/Resources/new layout/renamed-server",
                      "Contents/Resources/opencode-cli/opencode"])
    func discoversRegisteredOrLegacyServer(relativePath: String) throws {
        let bundle = "/Test Apps/OpenChamber.app"
        let legacy = relativePath.hasSuffix("/opencode")
        let location = try OpenCodeLocalRuntime.locate(
            processTable: " 10 1 \(bundle)/Contents/MacOS/OpenChamber\n 11 10 \(bundle)/\(relativePath)\n 12 10 \(bundle)/Contents/MacOS/OpenChamber",
            desktops: [10: bundle], registration: { pid in
                pid == 11 && !legacy ? .init(pid: 11, ownerPid: 10, runtime: "desktop", port: 4567) : nil
            }, argumentsForPID: { pid in
                #expect(pid == 11)
                return (["launcher", "serve", "--hostname", "127.0.0.1", "--port", "4567"], ["HOME": "/test"])
            })
        #expect(location.pid == 11)
        #expect(location.baseURL.absoluteString == "http://127.0.0.1:4567")
        #expect(location.allowsLegacyHealth == legacy)
    }

    @Test(arguments: ["outside-bundle", "wrong-parent", "wrong-owner", "stale-pid", "web", "port",
                      "nonlocal", "unregistered", "second-registered", "shared-store"])
    func refusesUnverifiedOrAmbiguousServer(problem: String) {
        let bundle = "/Test Apps/OpenChamber.app"
        let executable = problem == "outside-bundle" ? "/other/launcher" : bundle + "/Contents/MacOS/OpenChamber"
        var rows = "10 1 \(bundle)/Contents/MacOS/OpenChamber\n11 \(problem == "wrong-parent" ? 20 : 10) \(executable)"
        if problem == "second-registered" { rows += "\n12 10 \(executable)" }
        if problem == "shared-store" { rows += "\n12 1 /other/opencode" }
        let ambiguous = ["second-registered", "shared-store"].contains(problem)
        #expect(throws: ambiguous ? OpenCodeOpenAIAuthError.ambiguousInstance : .runtimeUnavailable) {
            try OpenCodeLocalRuntime.locate(processTable: rows, desktops: [10: bundle], registration: { pid in
                problem == "unregistered" ? nil : .init(pid: problem == "stale-pid" ? 100 : pid,
                    ownerPid: problem == "wrong-owner" ? 99 : 10, runtime: problem == "web" ? "web" : "desktop",
                    port: problem == "port" ? 4555 : 4567)
            }, argumentsForPID: { _ in
                (["launcher", "serve", "--hostname", problem == "nonlocal" ? "0.0.0.0" : "127.0.0.1",
                  "--port", "4567"], ["HOME": "/test"])
            })
        }
    }

    @Test func roundTripKeepsOtherProvidersAndLatestRefreshTokens() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let first = try fixture.auth("first")
        let second = try fixture.auth("second")
        try fixture.write(first)
        var firstProfile = fixture.profile("first")
        firstProfile.openCodeOpenAIAccount = try await fixture.service.saveCurrent(for: firstProfile)
        try fixture.write(second)
        var secondProfile = fixture.profile("second")
        secondProfile.openCodeOpenAIAccount = try await fixture.service.saveCurrent(for: secondProfile)

        let rotated = try fixture.auth("second", refresh: "rotated-refresh", expires: 2_000_000_001_000)
        try fixture.write(rotated)
        try await fixture.service.switchTo(profile: firstProfile)
        #expect(try fixture.current() == first)
        try await fixture.service.switchTo(profile: secondProfile)
        #expect(try fixture.current() == rotated)
        #expect(try fixture.othersUnchanged())
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.authURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let privateDirectory = fixture.home.appendingPathComponent("Library/Application Support/CodexPlusBar/OpenChamberSignIns")
        let files = try FileManager.default.contentsOfDirectory(at: privateDirectory, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
        for file in files {
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: privateDirectory.path)
        #expect((directoryPermissions[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test func sameAccountNeverRestoresStaleTokens() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("first"))
        var profile = fixture.profile("first")
        profile.openCodeOpenAIAccount = try await fixture.service.saveCurrent(for: profile)
        let rotated = try fixture.auth("first", refresh: "latest-refresh")
        try fixture.write(rotated)
        let before = try Data(contentsOf: fixture.authURL)
        try await fixture.service.switchTo(profile: profile)
        #expect(try Data(contentsOf: fixture.authURL) == before)
    }

    @Test func wrongProfileAndInactiveProviderCannotCaptureCredential() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("first"))
        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) {
            try await fixture.service.saveCurrent(for: fixture.profile("second"))
        }
        var inactive = fixture.profile("first")
        inactive.provider = ProfileProvider(rawValue: "retired-provider")
        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) {
            try await fixture.service.saveCurrent(for: inactive)
        }
    }

    @Test func linkedAccountRequiresBothUserAndWorkspaceIdentity() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("first"))
        var profile = fixture.profile("first")
        profile.codexAccountKey = "linked"
        let directory = fixture.home.appendingPathComponent(".codex/accounts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let registry: [String: Any] = ["accounts": [["account_key": "linked", "email": "first@example.com",
            "chatgpt_account_id": "different-workspace", "chatgpt_user_id": "user-first"]]]
        try JSONSerialization.data(withJSONObject: registry).write(to: directory.appendingPathComponent("registry.json"))
        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) {
            try await fixture.service.saveCurrent(for: profile)
        }
    }

    @Test func profileCatalogContainsIdentityButNeverTokens() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let auth = try fixture.auth("first", refresh: "private-refresh-sentinel")
        try fixture.write(auth)
        var profile = fixture.profile("first")
        profile.openCodeOpenAIAccount = try await fixture.service.saveCurrent(for: profile)
        let encoded = try JSONEncoder().encode(profile)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains(auth.refresh))
        #expect(!text.contains(auth.access))
        #expect(try JSONDecoder().decode(PlusProfile.self, from: encoded) == profile)
        profile.openCodeOpenAIAccount = nil
        let legacy = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(PlusProfile.self, from: legacy).openCodeOpenAIAccount == nil)
    }

    @Test func apiKeyOrMalformedStoreIsNeverOverwritten() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("first"))
        var profile = fixture.profile("first")
        profile.openCodeOpenAIAccount = try await fixture.service.saveCurrent(for: profile)
        for text in ["{invalid-json", "{\"openai\":{\"type\":\"api\",\"key\":\"fixture-key\"}}", "{}"] {
            let before = Data(text.utf8)
            try before.write(to: fixture.authURL)
            await #expect(throws: (any Error).self) { try await fixture.service.switchTo(profile: profile) }
            #expect(try Data(contentsOf: fixture.authURL) == before)
        }
    }

    @Test func missingAndTamperedSnapshotsCannotSwitch() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let first = try fixture.auth("first")
        try fixture.write(first)
        var profile = fixture.profile("second")
        profile.openCodeOpenAIAccount = try fixture.auth("second").identity()
        await #expect(throws: OpenCodeOpenAIAuthError.profileCredentialMissing) {
            try await fixture.service.switchTo(profile: profile)
        }
        let saved = fixture.home.appendingPathComponent("Library/Application Support/CodexPlusBar/OpenChamberSignIns")
            .appendingPathComponent(try fixture.auth("second").identity().storageKey + ".json")
        try JSONEncoder().encode(first).write(to: saved)
        await #expect(throws: OpenCodeOpenAIAuthError.identityMismatch) {
            try await fixture.service.switchTo(profile: profile)
        }
        #expect(try fixture.current() == first)
    }

    @Test func invalidJWTAccountIsRejected() throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let original = try fixture.auth("first")
        let invalid = OpenCodeOpenAIAuth(type: "oauth", refresh: original.refresh, access: original.access,
                                        expires: 10, accountId: "wrong")
        #expect(throws: OpenCodeOpenAIAuthError.invalidCredential) { try invalid.identity() }
    }

    @Test func runtimeResolutionFailureLeavesAuthUntouched() async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        try fixture.write(fixture.auth("first"))
        let before = try Data(contentsOf: fixture.authURL)
        let service = OpenCodeOpenAIAuthService(homeDirectory: fixture.home, resolveRuntime: {
            throw OpenCodeOpenAIAuthError.localInstanceRequired
        })
        await #expect(throws: OpenCodeOpenAIAuthError.localInstanceRequired) {
            try await service.saveCurrent(for: fixture.profile("first"))
        }
        #expect(try Data(contentsOf: fixture.authURL) == before)
    }

    @Test func customDataHomeAndEnvironmentOverridesAreHandled() throws {
        #expect(try OpenCodeLocalRuntime.authURL(environment: ["HOME": "/fixture"]).path == "/fixture/.local/share/opencode/auth.json")
        #expect(try OpenCodeLocalRuntime.authURL(environment: ["HOME": "/fixture", "XDG_DATA_HOME": "/custom data"]).path == "/custom data/opencode/auth.json")
        for key in ["OPENCODE_AUTH_CONTENT", "OPENCODE_DATA_DIR"] {
            #expect(throws: OpenCodeOpenAIAuthError.environmentOverride) {
                try OpenCodeLocalRuntime.authURL(environment: ["HOME": "/fixture", key: "override"])
            }
        }
    }

    @Test func competingWriteIsDetectedWithoutChangingFile() throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let current = Data("changed".utf8)
        try current.write(to: fixture.authURL)
        #expect(throws: OpenCodeOpenAIAuthError.changedWhileReading) {
            try OpenCodePrivateFile.write(Data("target".utf8), to: fixture.authURL, expected: Data("old".utf8))
        }
        #expect(try Data(contentsOf: fixture.authURL) == current)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.authURL.deletingLastPathComponent().path) == ["auth.json"])
    }
}

struct OpenCodeAuthFixture: Sendable {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    let home: URL
    let authURL: URL
    let service: OpenCodeOpenAIAuthService

    init(root: URL = FileManager.default.temporaryDirectory) throws {
        home = root.appendingPathComponent("openchamber-test-\(UUID())")
        authURL = home.appendingPathComponent(".local/share/opencode/auth.json")
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let runtime = OpenCodeLocalRuntime(authURL: authURL)
        let verifier = OpenCodeOpenAICredentialVerifier(request: { request in
            #expect(request.url?.path == "/backend-api/wham/usage")
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"rate_limit":{}}"#.utf8), response)
        })
        service = OpenCodeOpenAIAuthService(homeDirectory: home, resolveRuntime: { runtime },
                                           verifier: verifier, now: { Self.now }, selector: SelectorControlClient(homeDirectory: home, connectionRefused: { true }))
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    func profile(_ name: String) -> PlusProfile {
        PlusProfile(id: UUID(), label: name + "@example.com", emailLink: nil, detectedNote: nil,
                    webDataStoreID: UUID(), sortOrder: 0, createdAt: .now, lastRefreshAt: nil, lastKnownState: .unknown)
    }

    func auth(_ name: String, refresh: String = "fixture-refresh", expires: Int64 = 2_000_000_000_000,
              jwtExpiry: Double? = nil, userID: String? = nil) throws -> OpenCodeOpenAIAuth {
        var claims: [String: Any] = [
            "https://api.openai.com/auth": ["chatgpt_account_id": "account-" + name, "chatgpt_user_id": userID ?? "user-" + name],
            "https://api.openai.com/profile": ["email": name + "@example.com"]
        ]
        claims["exp"] = jwtExpiry
        let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return OpenCodeOpenAIAuth(type: "oauth", refresh: refresh, access: "fixture.\(payload).signature",
                                 expires: expires, accountId: "account-" + name)
    }

    func write(_ auth: OpenCodeOpenAIAuth) throws {
        let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(auth))
        let root: [String: Any] = ["openai": value, "anthropic": ["type": "oauth", "refresh": "claude-keep"],
                                   "future-provider": ["unknown": ["nested", "values"], "enabled": true]]
        try JSONSerialization.data(withJSONObject: root).write(to: authURL)
    }

    func current() throws -> OpenCodeOpenAIAuth {
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any])
        let openai = try #require(root["openai"])
        return try JSONDecoder().decode(OpenCodeOpenAIAuth.self, from: JSONSerialization.data(withJSONObject: openai))
    }

    func saved(_ identity: OpenCodeOpenAIIdentity) throws -> OpenCodeOpenAIAuth {
        let url = home.appendingPathComponent("Library/Application Support/CodexPlusBar/OpenChamberSignIns")
            .appendingPathComponent(identity.storageKey + ".json")
        return try JSONDecoder().decode(OpenCodeOpenAIAuth.self, from: Data(contentsOf: url))
    }

    func prepareTarget(_ target: OpenCodeOpenAIAuth) async throws -> PlusProfile {
        try write(target)
        let identity = try target.identity()
        var profile = profile("target")
        profile.label = identity.email
        profile.openCodeOpenAIAccount = try await service.saveCurrent(for: profile)
        try write(auth("previous", refresh: "latest-outgoing-refresh"))
        return profile
    }

    func switchingService(request: @escaping OpenCodeOpenAICredentialVerifier.Request) -> OpenCodeOpenAIAuthService {
        let runtime = OpenCodeLocalRuntime(authURL: authURL)
        return OpenCodeOpenAIAuthService(homeDirectory: home, resolveRuntime: { runtime },
                                        verifier: OpenCodeOpenAICredentialVerifier(request: request, now: { Self.now }),
                                        now: { Self.now }, selector: SelectorControlClient(homeDirectory: home, connectionRefused: { true }))
    }

    func othersUnchanged() throws -> Bool {
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any])
        return NSDictionary(dictionary: root.filter { $0.key != "openai" }).isEqual(to: [
            "anthropic": ["type": "oauth", "refresh": "claude-keep"],
            "future-provider": ["unknown": ["nested", "values"], "enabled": true]
        ])
    }
}
