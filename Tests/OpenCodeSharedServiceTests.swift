import Darwin
import Foundation
import Testing
@testable import CodexPlusBar

struct OpenCodeSharedServiceTests {
    private let ready = Data(#"{"status":"ok","runtime":"desktop","openCodeAuthSource":"shared-service","opencodeBinarySource":"shared-service","openCodeRunning":true,"isOpenCodeReady":true,"openCodePort":43210}"#.utf8)

    @Test func requiresDesktopToActuallyUseTheRegisteredPort() throws {
        let service = try registration()
        #expect(try service.endpoint(health: ready).absoluteString == "http://127.0.0.1:43210")
        for (field, value) in [("shared-service", "rotated"), ("desktop", "web"), ("true", "false"), ("43210", "43211"), ("\"ok\"", "\"starting\"")] {
            let health = Data(String(decoding: ready, as: UTF8.self).replacingOccurrences(of: field, with: value).utf8)
            #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) { try service.endpoint(health: health) }
        }
    }

    @Test(arguments: ["http://example.com:43210", "http://127.0.0.1:43210/path", "http://user@127.0.0.1:43210",
                      "http://127.0.0.1:43210?test", "http://0.0.0.0:43210", "https://127.0.0.1:43210"])
    func rejectsNonlocalOrDecoratedRegistration(url: String) throws {
        let service = try registration(url: url)
        #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) { try service.endpoint(health: ready) }
    }

    @Test func settingsAndRegistrationHaveDifferentTrustRequirements() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.json")
        #expect(try OpenCodeSharedService.desktopPort(settings: file) == nil)
        try Data(#"{"desktopLocalPort":4500}"#.utf8).write(to: file)
        #expect(try OpenCodeSharedService.desktopPort(settings: file) == nil)
        try Data(#"{"useGlobalOpenCodeService":true,"desktopLocalPort":4500}"#.utf8).write(to: file)
        #expect(try OpenCodeSharedService.desktopPort(settings: file) == 4500)
        let record = root.appendingPathComponent("service.json")
        try registrationBytes().write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        #expect(try OpenCodeSharedService.readRegistration(at: record).pid == 123)
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: record)
        #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) { try OpenCodeSharedService.readRegistration(at: link) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: record.path)
        #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) { try OpenCodeSharedService.readRegistration(at: record) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHARED_SERVICE_FIXTURE"] != nil))
    func refusesDetachedHelperEvenWhenProfileMatches() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["SHARED_SERVICE_HOME"])
        await #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) {
            _ = try await OpenCodeLocalRuntime.discover(home: URL(fileURLWithPath: root))
        }
    }

    @Test func usesUpstreamShortSocketForLongUTF8ProfilePath() throws {
        let home = try CodexSignInFixture.directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let launchFile = home.appendingPathComponent("Library/Application Support/dev.openchamber.desktop/server-agent.json")
        try FileManager.default.createDirectory(at: launchFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let profile = "/Profiles/" + String(repeating: "中", count: 24) + "/OpenChamber"
        let launch: [String: Any] = ["settingsPath": "/config/settings.json", "env": [:], "userDataDir": profile]
        try JSONSerialization.data(withJSONObject: launch).write(to: launchFile)
        let paths = try OpenCodeSharedService.DesktopPaths(home: home, environment: [:])
        #expect(paths.controlSocket.path == "/tmp/openchamber-\(getuid())/ecf5581a7248b162.sock")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHARED_SERVICE_FIXTURE"] != nil))
    func unreadableSharedConfigurationStillTriesLegacyDiscovery() async throws {
        let home = try CodexSignInFixture.directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".config/openchamber")
        let other = home.appendingPathComponent("config-target")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: other.appendingPathComponent("settings.json"))
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: other)
        // The fixture uses 2.9.1 so there is no legacy process for the old scanner to select.
        await #expect(throws: OpenCodeOpenAIAuthError.runtimeUnavailable) {
            try await OpenCodeLocalRuntime.discover(home: home)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHARED_SERVICE_FIXTURE"] != nil))
    func refusesHelperForAnotherDesktopProfile() async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["SHARED_SERVICE_HOME"])
        let home = try CodexSignInFixture.directory()
        defer { try? FileManager.default.removeItem(at: home) }
        // Same running helper, settings, and service. Only the desktop profile differs.
        let launchFile = home.appendingPathComponent("Library/Application Support/dev.openchamber.desktop/server-agent.json")
        try FileManager.default.createDirectory(at: launchFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let launch: [String: Any] = ["settingsPath": fixture + "/openchamber/settings.json",
                                     "env": ["XDG_STATE_HOME": fixture + "/state"], "userDataDir": home.path]
        try JSONSerialization.data(withJSONObject: launch).write(to: launchFile)
        await #expect(throws: OpenCodeOpenAIAuthError.sharedServiceUnavailable) {
            try await OpenCodeLocalRuntime.discover(home: home)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SHARED_SERVICE_FIXTURE"] != nil))
    func saveAndRepairOnIsolatedSharedService() async throws {
        // Only exercise a fresh daemon seeded by scripts/test_openchamber_shared_service.py.
        let marker = try #require(ProcessInfo.processInfo.environment["SHARED_SERVICE_FIXTURE"])
        let root = try #require(ProcessInfo.processInfo.environment["SHARED_SERVICE_HOME"])
        let fixtureHome = URL(fileURLWithPath: root)
        // Stand in for the desktop's Unix socket client. The helper, daemon,
        // OS peer lookup, authenticated API and on-disk stores are all real.
        let paths = try OpenCodeSharedService.DesktopPaths(home: fixtureHome, environment: [:])
        let peer = try connectToFixtureSocket(paths.controlSocket)
        defer { close(peer) }
        let desktop = [getpid(): "/Applications/OpenChamber.app"]
        let runtime = try await OpenCodeLocalRuntime.discover(desktops: desktop, home: fixtureHome)
        let client = try #require(runtime.credentials)
        let initial = try await client.inventory()
        try #require(initial.entries.count == 2)
        let otherProvider = try #require(initial.entries.first { $0.id == "cred_other_\(marker)" })
        let original = try #require(initial.openAI.first)
        try #require(original.active && original.id == "cred_\(marker)" && original.label == marker)
        let home = try CodexSignInFixture.directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let snapshots = OpenCodeSignInSnapshotStore(homeDirectory: home)
        let save = OpenCodeOpenAIAuthService(homeDirectory: home, resolveRuntime: { runtime })
        var profile = CodexSignInFixture.profile()
        profile.openCodeOpenAIAccount = try await save.saveCurrent(for: profile)
        let identity = try original.openAIIdentity()
        #expect(profile.openCodeOpenAIAccount?.matches(identity) == true)
        #expect(try snapshots.loadNativeValue(identity: identity) == original.value)
        let savedAccounts = try await client.inventory()
        var expected = original
        expected.label = profile.label
        #expect(savedAccounts.openAI == [expected])
        #expect(savedAccounts.entries.contains(otherProvider))
        let fresh = try CodexSignIn(data: CodexSignInFixture.data(refresh: "fixture-rotated"))
        let repair = OpenChamberRepairInstaller(resolveClient: { client }, snapshots: snapshots, verifier: SyncTestVerifier(),
                                                gate: .init(), selector: MaintenanceTestControl(state: .paused))
        try await repair.install(fresh, for: profile)
        let after = try await client.inventory()
        let active = after.openAI.first(where: \.active)
        let repaired = try #require(active)
        #expect(try repaired.value.auth().refresh == fresh.refreshToken)
        #expect(try snapshots.loadNativeValue(identity: identity) == repaired.value)
        #expect(after.openAI.count == 1)
        #expect(after.entries.contains(otherProvider))

        // The same repair must leave another selected account alone.
        let otherSignIn = try CodexSignIn(data: CodexSignInFixture.data(account: "another-workspace"))
        let selected = try await client.create(id: "cred_selected_\(marker)", label: "Other account",
                                               value: .legacy(otherSignIn.openChamberAuth()), activate: true)
        let renewed = try CodexSignIn(data: CodexSignInFixture.data(refresh: "fixture-renewed-again"))
        try await repair.install(renewed, for: profile)
        let final = try await client.inventory()
        #expect(final.entries.count == 3)
        #expect(final.entries.contains(otherProvider))
        #expect(final.openAI.first(where: \.active) == selected)
        let inactive = try #require(final.openAI.first { !$0.active })
        #expect(try inactive.value.auth().refresh == renewed.refreshToken)
        #expect(try snapshots.loadNativeValue(identity: identity) == inactive.value)
        let sync = OpenChamberSyncService(resolveClient: { allowShared in
            let discovered = try await OpenCodeLocalRuntime.discover(desktops: desktop, home: fixtureHome, allowSharedService: allowShared)
            return try #require(discovered.credentials)
        }, gate: .init(), snapshots: snapshots, stateStore: .init(fileURL: home.appendingPathComponent("sync.json")),
           selector: MaintenanceTestControl(state: .auto))
        let catalog = OpenChamberSyncCatalog(generation: 1, profiles: [], isTrusted: true,
            nativeSelectionProtection: .init(explicitlyRemoved: [identity]), isUserInitiated: true)
        _ = try await sync.reconcile(catalog: catalog, isCurrent: { _ in true })
        let synced = try await client.inventory()
        #expect(synced.entries.count == 2)
        #expect(synced.entries.contains(otherProvider))
        #expect(synced.openAI == [selected])
        await #expect(throws: OpenCodeOpenAIAuthError.sharedSyncUnavailable) {
            try await OpenCodeLocalRuntime.discover(allowSharedService: false, home: fixtureHome)
        }
    }

    private func connectToFixtureSocket(_ url: URL) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = url.path.utf8CString
        try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }

    private func registration(url: String = "http://127.0.0.1:43210") throws -> OpenCodeSharedService.Registration {
        try JSONDecoder().decode(OpenCodeSharedService.Registration.self, from: registrationBytes(url: url))
    }

    private func registrationBytes(url: String = "http://127.0.0.1:43210") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": "fixture", "pid": 123, "version": "2.3.2",
                                                     "url": url, "password": "fixture-only"])
    }
}
