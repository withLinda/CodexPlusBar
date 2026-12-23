import Foundation
import Testing
import WebKit
@testable import CodexPlusBar

@MainActor
struct PlusProfileControllerTests {
    @Test(arguments: [CloudJournalIO.Operation.rename, .directorySync])
    func nativeSelectionPolicyRecoversUncertainWritesWithoutLosingRemovalIntent(operation: CloudJournalIO.Operation) throws {
        let home = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("accounts/profiles.json")
        let store = ProfileCatalogStore(fileURL: file)
        try store.updateNativeProtection(cloudRemoved: true)
        let identity = try nativeCredential("pending-remove").openAIIdentity()
        let failing = ProfileCatalogStore(fileURL: file, nativeSelectionIO: .init { event, name in
            if event == operation, name == "policy.json" { throw POSIXError(.EIO) }
        })
        #expect(throws: (any Error).self) { try failing.updateNativeProtection(explicitlyRemoved: [identity]) }
        let reopened = ProfileCatalogStore(fileURL: file)
        #expect(try reopened.nativeSelectionProtection().explicitlyRemoved == (operation == .directorySync ? [identity] : []))
        let recoveryFailure = ProfileCatalogStore(fileURL: file, nativeSelectionIO: .init { event, name in
            if event == .recoverySync, name == "policy.json" { throw POSIXError(.EIO) }
        })
        #expect(throws: CloudJournalError.commitUncertain("policy.json")) { try recoveryFailure.nativeSelectionProtection() }
        #expect(throws: CloudJournalError.commitUncertain("policy.json")) { try recoveryFailure.updateNativeProtection(cloudRemoved: true) }
        try reopened.updateNativeProtection(explicitlyRemoved: [identity])
        try reopened.updateNativeProtection(cloudRemoved: true)
        let recovered = try ProfileCatalogStore(fileURL: file).nativeSelectionProtection()
        #expect(recovered.cloudRemovalObserved)
        #expect(recovered.explicitlyRemoved == [identity])
        #expect((try FileManager.default.attributesOfItem(atPath: reopened.nativeSelectionFile.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func nativeSelectionPolicyRejectsSymlinkedPrivateRoot() throws {
        let home = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ProfileCatalogStore(fileURL: home.appendingPathComponent("accounts/profiles.json"))
        let outside = home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: store.nativeSelectionDirectory, withDestinationURL: outside)
        #expect(throws: (any Error).self) { try store.nativeSelectionProtection() }
        #expect(throws: (any Error).self) { try store.updateNativeProtection(cloudRemoved: true) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func legacyNativeSelectionPolicyRequiresPrivateSourceAndMigratesWithoutLosingIntent() throws {
        let home = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = ProfileCatalogStore(fileURL: home.appendingPathComponent("accounts/profiles.json"))
        let old = store.directory.appendingPathExtension("native-selection.json")
        let bytes = try JSONEncoder().encode(NativeSelectionProtection(cloudRemovalObserved: true,
            explicitlyRemoved: [try nativeCredential("legacy-policy").openAIIdentity()]))
        try bytes.write(to: old)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: old.path)
        #expect(throws: CloudJournalError.unsafePath) { try store.nativeSelectionProtection() }
        #expect(throws: CloudJournalError.unsafePath) { try store.updateNativeProtection(cloudRemoved: true) }
        #expect(try Data(contentsOf: old) == bytes)
        #expect(!FileManager.default.fileExists(atPath: store.nativeSelectionFile.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        let failing = ProfileCatalogStore(fileURL: home.appendingPathComponent("accounts/profiles.json"), nativeSelectionIO: .init { event, name in
            if event == .directorySync, name == "policy.json" { throw POSIXError(.EIO) }
        })
        #expect(throws: CloudJournalError.commitUncertain("policy.json")) { try failing.nativeSelectionProtection() }
        #expect(try Data(contentsOf: old) == bytes)
        #expect(try store.nativeSelectionProtection() == JSONDecoder().decode(NativeSelectionProtection.self, from: bytes))
        #expect(try Data(contentsOf: store.nativeSelectionFile) == bytes)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func nativeSelectionPolicyUsesPrivateFileAndDirectoryAndRejectsBroadenedModes() throws {
        let home = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
        let store = ProfileCatalogStore(fileURL: home.appendingPathComponent("accounts/profiles.json"))
        let identity = try nativeCredential("private-policy").openAIIdentity()
        try store.updateNativeProtection(cloudRemoved: true, explicitlyRemoved: [identity])
        let file = store.nativeSelectionFile
        let parent = file.deletingLastPathComponent()
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try store.nativeSelectionProtection() }
        #expect(throws: (any Error).self) { try store.updateNativeProtection(cloudRemoved: true) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        #expect(throws: (any Error).self) { try store.nativeSelectionProtection() }
        #expect(throws: (any Error).self) { try store.updateNativeProtection(cloudRemoved: true) }
    }

    @Test(arguments: [false, true]) func nativeSelectionPolicyRejectsFileAndAncestorSymlinks(ancestor: Bool) throws {
        let home = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ProfileCatalogStore(fileURL: home.appendingPathComponent("real/accounts/profiles.json"))
        try store.updateNativeProtection(cloudRemoved: true)
        let original = try Data(contentsOf: store.nativeSelectionFile)
        if ancestor {
            let alias = home.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home.appendingPathComponent("real"))
            let redirected = ProfileCatalogStore(fileURL: alias.appendingPathComponent("accounts/profiles.json"))
            #expect(throws: (any Error).self) { try redirected.nativeSelectionProtection() }
            #expect(throws: (any Error).self) { try redirected.updateNativeProtection(cloudRemoved: true) }
            #expect(try Data(contentsOf: store.nativeSelectionFile) == original)
        } else {
            let target = home.appendingPathComponent("outside.json")
            try original.write(to: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            try FileManager.default.removeItem(at: store.nativeSelectionFile)
            try FileManager.default.createSymbolicLink(at: store.nativeSelectionFile, withDestinationURL: target)
            #expect(throws: (any Error).self) { try store.nativeSelectionProtection() }
            #expect(throws: (any Error).self) { try store.updateNativeProtection(cloudRemoved: true) }
            #expect(try Data(contentsOf: target) == original)
        }
    }

    @Test func cloudCommitHookIncludesInactiveRowsAndDirectRemovalOnlyAfterDiskSuccess() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let active = sampleProfile(label: "synthetic-active", sortOrder: 0)
        var inactive = sampleProfile(label: "synthetic-inactive", sortOrder: 1)
        inactive.provider = .init(rawValue: "unknown-provider")
        try store.saveProfiles([active, inactive])
        var commits: [CloudCatalogCommit] = []
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]), onCatalogCommit: { change in
                #expect((try? store.loadProfiles()) == change.after)
                commits.append(change)
            }, autoStart: false)
        #expect(commits.isEmpty)
        var draft = PlusProfileDetailsDraft(profile: active)
        draft.label = "edited"
        #expect(controller.updateDetails(for: active.id, draft: draft))
        await controller.removeProfile(id: active.id)
        try #require(commits.count == 2)
        #expect(commits.map(\.sequence) == [1, 2])
        #expect(commits[0].before == [active, inactive])
        #expect(commits[0].after.contains { $0.id == inactive.id && $0.provider.rawValue == "unknown-provider" })
        #expect(commits[0].explicitDeletedIDs.isEmpty)
        #expect(commits[1].explicitDeletedIDs == [active.id])
        #expect(commits[1].after.map(\.id) == [inactive.id])
        #expect(commits.allSatisfy { $0.trustedPreimage && $0.origin == .local })
    }

    @Test func cloudCommitHookRejectsUnreadableCatalogWithoutEmittingOrOverwriting() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("profiles.json")
        let store = ProfileCatalogStore(fileURL: file)
        let profile = sampleProfile(label: "synthetic", sortOrder: 0)
        try store.saveProfiles([profile])
        var commits: [CloudCatalogCommit] = []
        let controller = PlusProfileController(catalogStore: store, dataService: StubPlusProfileDataService(refreshResults: [:]),
                                              onCatalogCommit: { commits.append($0) }, autoStart: false)
        let broken = Data("{broken".utf8)
        try broken.write(to: file)
        var draft = PlusProfileDetailsDraft(profile: profile)
        draft.label = "edit"
        #expect(!controller.updateDetails(for: profile.id, draft: draft))
        #expect(commits.isEmpty)
        #expect(try Data(contentsOf: file) == broken)
        #expect(controller.profiles.first?.profile == profile)
    }

    @Test func duplicateRepairAndRestoreReloadEmitDistinctNondeletingOrigins() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("profiles.json")
        let store = ProfileCatalogStore(fileURL: file)
        let first = sampleProfile(label: "synthetic-first", sortOrder: 0)
        try store.saveProfiles([first])
        try JSONEncoder().encode([first, first]).write(to: file)
        var commits: [CloudCatalogCommit] = []
        let controller = PlusProfileController(catalogStore: store, dataService: StubPlusProfileDataService(refreshResults: [:]),
                                              onCatalogCommit: { commits.append($0) }, autoStart: false)
        try #require(commits.count == 1)
        #expect(commits[0].origin == .migration)
        #expect(commits[0].explicitDeletedIDs.isEmpty)
        try await controller.pauseForBackup()
        let restored = sampleProfile(label: "synthetic-restored", sortOrder: 0)
        try store.saveProfiles([restored])
        controller.resumeAfterBackup(reload: true, startTasks: false)
        try #require(commits.count == 2)
        #expect(commits[1].origin == .restore)
        #expect(commits[1].before == [first])
        #expect(commits[1].after == [restored])
        #expect(commits[1].explicitDeletedIDs.isEmpty)
    }

    @Test
    func inactiveLegacyProfilesSurviveCodexEditsAndRemovalWithoutRuntimeWork() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let codex = sampleProfile(label: "codex@example.test", sortOrder: 0)
        let legacy = try legacyTestProfile()
        try store.saveProfiles([codex, legacy])
        let service = StubPlusProfileDataService(refreshResults: [codex.id: .failure(.unauthorized)])
        let controller = PlusProfileController(catalogStore: store, dataService: service, autoStart: false)

        #expect(controller.profiles.map(\.id) == [codex.id])
        await controller.refreshAll()
        await controller.openChrome(for: legacy.id)
        await controller.removeProfile(id: legacy.id)
        #expect(service.openedChromeProfileIDs.isEmpty)
        #expect(service.removedProfileIDs.isEmpty)
        var draft = PlusProfileDetailsDraft(profile: codex)
        draft.label = "Updated Codex"
        #expect(controller.updateDetails(for: codex.id, draft: draft))
        var saved = try store.loadProfiles()
        #expect(saved.first(where: { $0.id == legacy.id })?.notes == legacy.notes)
        #expect(saved.first(where: { $0.id == legacy.id })?.provider.rawValue == "claude")
        await controller.removeProfile(id: codex.id)
        saved = try store.loadProfiles()
        #expect(saved.map(\.id) == [legacy.id])
        #expect(saved.first?.webDataStoreID == legacy.webDataStoreID)
        #expect(saved.first?.password == legacy.password)
        #expect(controller.profiles.isEmpty)
        let reloaded = PlusProfileController(catalogStore: store, dataService: service, autoStart: false)
        #expect(reloaded.profiles.isEmpty)
    }

    @Test
    func selectorPublisherReceivesRefreshAndImmediateSessionInvalidation() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        var profile = sampleProfile(label: "selector@example.test", sortOrder: 0)
        let identity = OpenCodeOpenAIIdentity(accountID: "account-a", userID: "user-a", email: "unused@example.test")
        profile.openCodeOpenAIAccount = identity
        try store.saveProfiles([profile])
        let usage = PlusProfileUsage(accountID: "account-a", planType: "plus",
            primaryWindow: .init(usedPercent: 25, resetAt: .now.addingTimeInterval(3600)), secondaryWindow: nil, fetchedAt: .now)
        let evidence = SelectorObservation(identityKey: identity.storageKey, accountID: identity.accountID,
            usage: .init(observedAt: usage.fetchedAt, identityKey: identity.storageKey, allowed: true, limitReached: false,
                fiveHour: .init(remainingPercent: 75, resetAt: usage.primaryWindow.resetAt), sevenDay: .notApplicable),
            entitlement: nil, unavailableReasons: ["expiry-unknown"])
        let data = StubPlusProfileDataService(refreshResults: [profile.id: .success(.init(usage: usage, detectedNote: nil, selectorObservation: evidence))])
        var writes: [SelectorExport] = []
        let publisher = SelectorExportPublisher(binding: { _ in "credential-a" }, write: { writes.append($0) })
        let controller = PlusProfileController(catalogStore: store, dataService: data, selectorPublisher: publisher, autoStart: false)
        await controller.refreshProfile(id: profile.id)
        await publisher.publishNow()
        #expect(writes.last?.accounts.first?.usage?.fiveHour.remainingPercent == 75)
        await controller.clearSession(for: profile.id)
        #expect(writes.last?.accounts.isEmpty == true)
        await controller.removeProfile(id: profile.id)
        #expect(writes.last?.accounts.isEmpty == true)
    }

    @Test(arguments: ["{invalid", #"{"openai":{"type":"api","key":"synthetic"}}"#])
    func brokenOutgoingOpenChamberLoginDoesNotMarkSelectedSnapshotBroken(outgoing: String) async throws {
        let fixture = try OpenCodeAuthFixture()
        defer { fixture.remove() }
        let target = try fixture.auth("target")
        let profile = try await fixture.prepareTarget(target)
        let store = ProfileCatalogStore(fileURL: fixture.home.appendingPathComponent("profiles.json"))
        try store.saveProfiles([profile])
        try Data(outgoing.utf8).write(to: fixture.authURL)
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            openCodeAuthService: fixture.service, autoStart: false)
        await controller.switchOpenChamberAuth(profileID: profile.id)
        #expect(controller.openChamberActionStatus?.tone == .critical)
        #expect(!controller.openChamberSignInNeedsRepair(for: profile.id))
        #expect(try fixture.saved(target.identity()) == target)
    }

    @Test func signInRepairStaysWithItsProfileUntilSaveSucceeds() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        var first = sampleProfile(label: "studio@example.com", sortOrder: 0)
        first.codexSignIn = .init(accountID: "workspace", userID: "user", email: first.label)
        first.openCodeOpenAIAccount = .init(accountID: "workspace", userID: "user", email: first.label)
        let second = sampleProfile(label: "other@example.com", sortOrder: 1)
        try store.saveProfiles([first, second])
        let service = RepairableSignInService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            accountSwitchService: service, openCodeAuthService: service, autoStart: false)

        await controller.switchAndOpen(profileID: first.id)
        #expect(controller.desktopSignInNeedsRepair(for: first.id))
        #expect(!controller.openChamberSignInNeedsRepair(for: first.id))
        await controller.switchOpenChamberAuth(profileID: first.id)
        #expect(controller.openChamberSignInNeedsRepair(for: first.id))

        await service.setFailure(.network)
        await controller.switchAndOpen(profileID: second.id)
        await controller.switchOpenChamberAuth(profileID: second.id)
        #expect(controller.desktopSignInNeedsRepair(for: first.id))
        #expect(controller.openChamberSignInNeedsRepair(for: first.id))
        #expect(!controller.desktopSignInNeedsRepair(for: second.id))
        #expect(!controller.openChamberSignInNeedsRepair(for: second.id))

        // A failed repair or retry must not hide the only recovery action.
        await controller.saveDesktopSignIn(profileID: first.id)
        await controller.saveOpenChamberAuth(profileID: first.id)
        #expect(controller.desktopSignInNeedsRepair(for: first.id))
        #expect(controller.openChamberSignInNeedsRepair(for: first.id))

        await service.setFailure(nil)
        await controller.saveDesktopSignIn(profileID: first.id)
        #expect(!controller.desktopSignInNeedsRepair(for: first.id))
        #expect(controller.openChamberSignInNeedsRepair(for: first.id))
        await controller.saveOpenChamberAuth(profileID: first.id)
        #expect(!controller.openChamberSignInNeedsRepair(for: first.id))
    }

    @Test func successfulRetryClearsSignInRepairState() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = RepairableSignInService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            accountSwitchService: service, openCodeAuthService: service, autoStart: false)
        await controller.switchAndOpen(profileID: profile.id)
        await controller.switchOpenChamberAuth(profileID: profile.id)
        await service.setFailure(nil)
        await controller.switchAndOpen(profileID: profile.id)
        await controller.switchOpenChamberAuth(profileID: profile.id)
        #expect(!controller.desktopSignInNeedsRepair(for: profile.id))
        #expect(!controller.openChamberSignInNeedsRepair(for: profile.id))
    }

    @Test func backupWaitsForSignInWriteAndBlocksNewMutationsUntilResumed() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = PendingDesktopSaveService()
        let controller = PlusProfileController(catalogStore: store, dataService: StubPlusProfileDataService(refreshResults: [:]), accountSwitchService: service, autoStart: false)
        let saving = Task { await controller.saveDesktopSignIn(profileID: profile.id) }
        await service.waitForStart()
        var prepared = false
        let backup = Task { try await controller.pauseForBackup(); prepared = true }
        while !controller.isTransferring { await Task.yield() }
        controller.addProfile()
        controller.setTags([.pending], for: profile.id)
        #expect(controller.profiles.count == 1)
        #expect(controller.profiles[0].profile.tags.isEmpty)
        #expect(!prepared)
        await service.finish()
        await saving.value
        try await backup.value
        #expect(prepared)
        #expect(try store.loadProfiles().first?.codexSignIn != nil)
        controller.resumeAfterBackup(reload: false, startTasks: false)
        controller.addProfile()
        #expect(controller.profiles.count == 2)
    }

    @Test func desktopSaveRetainsUnrelatedMetadataEditedDuringAwait() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = PendingDesktopSaveService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]), accountSwitchService: service, autoStart: false)
        let task = Task { await controller.saveDesktopSignIn(profileID: profile.id) }
        await service.waitForStart()
        var changed = profile
        changed.detectedNote = "Plus"
        controller.profiles[0] = controller.profiles[0].updating(profile: changed)
        await service.finish()
        await task.value
        #expect(controller.profiles[0].profile.codexSignIn != nil)
        #expect(controller.profiles[0].profile.detectedNote == "Plus")
        #expect(controller.desktopSignInStatus?.tone == .success)
    }

    @Test func backgroundRefreshRetainsDesktopSignInSavedWhileItWasLoading() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let identity = CodexSignInIdentity(accountID: "workspace", userID: "user", email: profile.label)
        let usage = makeUsage(accountID: "workspace", primaryUsedPercent: 10, secondaryUsedPercent: 20)
        let data = StubPlusProfileDataService(refreshResults: [profile.id: .success(.init(usage: usage, detectedNote: "Plus", expiryRefresh: .unchanged))])
        let gate = PendingDesktopSaveService()
        data.beforeRefresh = { _ = try? await gate.saveCurrent(for: profile) }
        let controller = PlusProfileController(catalogStore: store, dataService: data,
            accountSwitchService: DesktopControllerStub(identity: identity), autoStart: false)
        let refresh = Task { await controller.refreshProfile(id: profile.id) }
        await gate.waitForStart()
        await controller.saveDesktopSignIn(profileID: profile.id)
        #expect(controller.profiles[0].profile.codexSignIn == identity)
        await gate.finish()
        await refresh.value
        #expect(controller.profiles[0].profile.codexSignIn == identity)
        #expect(try store.loadProfiles().first?.codexSignIn == identity)
        #expect(controller.profiles[0].usage == usage)
    }

    @Test func desktopSaveDoesNotAttachIdentityAfterProfileChangesDuringAwait() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = PendingDesktopSaveService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]), accountSwitchService: service, autoStart: false)
        let task = Task { await controller.saveDesktopSignIn(profileID: profile.id) }
        await service.waitForStart()
        #expect(controller.switchingProfileIDs == [profile.id])
        var changed = profile
        changed.label = "another@example.com"
        controller.profiles[0] = controller.profiles[0].updating(profile: changed)
        await service.finish()
        await task.value
        #expect(controller.profiles[0].profile.codexSignIn == nil)
        #expect(controller.profiles[0].profile.label == changed.label)
        #expect(controller.desktopSignInStatus?.tone == .critical)
        #expect(controller.switchingProfileIDs.isEmpty)
    }

    @Test func savingDesktopSignInPersistsOnlyIdentityAndKeepsBrowserState() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let identity = CodexSignInIdentity(accountID: "workspace", userID: "user", email: profile.label)
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            accountSwitchService: DesktopControllerStub(identity: identity), autoStart: false)
        let before = controller.profiles.first?.state
        await controller.saveDesktopSignIn(profileID: profile.id)
        #expect(controller.profiles.first?.profile.codexSignIn == identity)
        #expect(try store.loadProfiles().first?.codexSignIn == identity)
        #expect(controller.desktopSignInStatus?.tone == .success)
        #expect(controller.desktopSignInStatus?.profileID == profile.id)
        #expect(controller.profiles.first?.state == before)
        #expect(controller.switchingProfileIDs.isEmpty)
    }

    @Test func failedDesktopSaveDoesNotClaimSavedOrOverwriteProfile() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "studio@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            accountSwitchService: DesktopControllerStub(identity: nil), autoStart: false)
        await controller.saveDesktopSignIn(profileID: profile.id)
        #expect(controller.desktopSignInStatus?.tone == .critical)
        #expect(try store.loadProfiles() == [profile])
        #expect(controller.profiles.first?.profile.codexSignIn == nil)
    }

    @Test
    func openChamberSuccessWaitsForVerificationAndBlocksAnotherSwitch() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let first = sampleProfile(label: "first@example.com", sortOrder: 0)
        let second = sampleProfile(label: "second@example.com", sortOrder: 1)
        try store.saveProfiles([first, second])
        let authService = PendingOpenCodeAuthService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]), openCodeAuthService: authService, autoStart: false)
        let task = Task { await controller.switchOpenChamberAuth(profileID: first.id) }
        await authService.waitUntilStarted()
        #expect(controller.openChamberActionStatus?.tone == .info)
        #expect(controller.openChamberActionStatus?.message == "Switching and verifying OpenChamber OpenAI…")
        #expect(controller.openCodeSwitchingProfileIDs == [first.id])
        await controller.switchOpenChamberAuth(profileID: second.id)
        #expect(await authService.calls == 1)
        #expect(controller.openChamberActionStatus?.profileID == first.id)

        await authService.finish()
        await task.value
        #expect(controller.openChamberActionStatus?.tone == .success)
        #expect(controller.openChamberActionStatus?.message == "OpenChamber OpenAI switched and verified. Refresh OpenChamber’s Usage panel if it still shows an older result.")
        #expect(controller.openCodeSwitchingProfileIDs.isEmpty)
    }

    @Test(arguments: [OpenCodeOpenAIVerificationError.reauthenticationRequired, .unavailable, .accessDenied])
    func failedOpenChamberVerificationReplacesSuccessWithoutChangingBrowserState(cause: OpenCodeOpenAIVerificationError) async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        var profile = sampleProfile(label: "first@example.com", sortOrder: 0)
        profile.lastKnownState = .active
        try store.saveProfiles([profile])
        let authService = PendingOpenCodeAuthService()
        let controller = PlusProfileController(catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]), openCodeAuthService: authService, autoStart: false)
        let browserState = controller.profiles.first?.state
        controller.openChamberActionStatus = .init(profileID: profile.id, message: "Previous success", tone: .success)
        let task = Task { await controller.switchOpenChamberAuth(profileID: profile.id) }
        await authService.waitUntilStarted()
        #expect(controller.openChamberActionStatus?.tone == .info)
        let failure = OpenCodeOpenAISwitchError(cause: cause, recovery: .restored)
        await authService.finish(failure: failure)
        await task.value

        #expect(controller.openChamberActionStatus?.tone == .critical)
        #expect(controller.openChamberActionStatus?.message == failure.localizedDescription)
        #expect(controller.openCodeSwitchingProfileIDs.isEmpty)
        #expect(controller.profiles.first?.state == browserState)
        #expect(try store.loadProfiles() == [profile])
    }

    @Test
    func switchingAnotherProfileIsBlockedUntilCurrentSwitchFinishes() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileCatalogStore(fileURL: directory.appendingPathComponent("profiles.json"))
        let profile = sampleProfile(label: "test@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let controller = PlusProfileController(
            catalogStore: store, dataService: StubPlusProfileDataService(refreshResults: [:]),
            accountSwitchService: CodexAccountSwitchService(homeDirectory: directory), autoStart: false
        )
        let otherProfileID = UUID()
        controller.switchingProfileIDs = [otherProfileID]
        controller.statusMessage = "Existing switch"
        await controller.switchAndOpen(profileID: profile.id)
        #expect(controller.switchingProfileIDs == [otherProfileID])
        #expect(controller.statusMessage == "Existing switch")
    }

    @Test
    func loadingRepairsDuplicateProfileIdentifiersAndKeepsCurrentCopy() throws {
        let tempDirectory = makeTemporaryDirectory()
        let fileURL = tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        let store = ProfileCatalogStore(fileURL: fileURL)
        var current = sampleProfile(label: "current@example.com", sortOrder: 0)
        current.phoneNumber = "+62 812 3456"
        current.notes = "Keep this current copy"
        var staleDuplicate = current
        staleDuplicate.sortOrder = 1
        staleDuplicate.phoneNumber = nil
        staleDuplicate.notes = nil
        let data = try JSONEncoder().encode([current, staleDuplicate])
        try data.write(to: fileURL, options: .atomic)

        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )

        let row = try #require(controller.profiles.first)
        #expect(controller.profiles.count == 1)
        #expect(row.id == current.id)
        #expect(row.profile.phoneNumber == current.phoneNumber)
        #expect(row.profile.notes == current.notes)
        #expect(controller.statusMessage == "Fixed 1 duplicate saved profile.")
        #expect(try store.loadProfiles().count == 1)
    }

    @Test
    func persistenceRemovesDuplicateSnapshotsBeforeSaving() throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "current@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )
        let snapshot = try #require(controller.profiles.first)
        controller.profiles.append(snapshot)

        controller.setTags([.active], for: profile.id)

        #expect(controller.profiles.count == 1)
        #expect(controller.profiles.first?.tags == [.active])
        #expect(try store.loadProfiles().count == 1)
    }

    @Test
    func refreshAllUpdatesEachProfileWithoutCollapsingOtherRows() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let first = sampleProfile(label: "alpha@example.com", sortOrder: 0)
        let second = sampleProfile(label: "beta@example.com", sortOrder: 1)
        try store.saveProfiles([first, second])

        let firstUsage = makeUsage(accountID: "acct_alpha", primaryUsedPercent: 22, secondaryUsedPercent: 35)
        let service = StubPlusProfileDataService(
            refreshResults: [
                first.id: .success(
                    PlusProfileRefreshResult(
                        usage: firstUsage,
                        detectedNote: "Chatgpt Plus · alpha",
                        expiryRefresh: .value(Date(timeIntervalSince1970: 1_779_097_600))
                    )
                ),
                second.id: .failure(.unauthorized),
            ]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.refreshAll()

        let rows = controller.profiles
        #expect(rows.count == 2)
        #expect(rows[0].state == .ready)
        #expect(rows[0].usage?.primaryWindow.remainingPercent == 78)
        #expect(rows[0].profile.detectedNote == "Chatgpt Plus · alpha")
        #expect(rows[0].profile.expiresAt == Date(timeIntervalSince1970: 1_779_097_600))
        #expect(rows[1].state == .needsLogin)
        #expect(rows[1].usage == nil)

        let persisted = try store.loadProfiles()
        #expect(persisted[0].lastKnownState == .active)
        #expect(persisted[1].lastKnownState == .needsLogin)
    }

    @Test
    func manualRefreshRefillsFiveSlotsWithoutWaitingForSlowProfiles() async throws {
        let fixture = ControllerSyncFixture()
        defer { fixture.remove() }
        let profiles = (0..<54).map { index in
            sampleProfile(label: "account-\(index + 1)@example.com", sortOrder: index)
        }
        try fixture.store.saveProfiles(profiles)
        let service = ConcurrencyRecordingProfileDataService()
        let controller = PlusProfileController(catalogStore: fixture.store, dataService: service,
                                               accountSwitchService: DesktopControllerStub(identity: nil),
                                               syncDefaults: fixture.defaults, autoStart: false)
        let refresh = Task { await controller.refreshAll() }
        await service.waitForStarts(5)
        #expect(service.started.count == 5)

        // Keep the first four requests suspended. A failure must free just one slot.
        service.failLast()
        await service.waitForStarts(6)
        #expect(service.started.count == 6)
        #expect(controller.profiles.filter { $0.state == .failed }.count == 1)
        #expect(controller.isRefreshing)
        service.releaseAll()
        await refresh.value

        #expect(service.maxConcurrent == 5)
        #expect(service.started.count == 54)
        #expect(Set(service.started) == Set(profiles.map(\.id)))
        #expect(controller.profiles.map(\.id) == profiles.map(\.id))
        #expect(controller.profiles.filter { $0.state == .ready }.count == 53)
        #expect(controller.profiles.allSatisfy { !$0.isRefreshing })
        #expect(controller.isRefreshing == false)
    }

    @Test(arguments: [false, true])
    func interruptedManualRefreshPreservesQueuedProfiles(cancelBackup: Bool) async throws {
        let fixture = ControllerSyncFixture()
        defer { fixture.remove() }
        try fixture.store.saveProfiles((0..<8).map { sampleProfile(label: "account-\($0)", sortOrder: $0) })
        let service = ConcurrencyRecordingProfileDataService()
        let controller = PlusProfileController(catalogStore: fixture.store, dataService: service,
                                               accountSwitchService: DesktopControllerStub(identity: nil),
                                               syncDefaults: fixture.defaults, autoStart: false)
        let queued = Array(controller.profiles.dropFirst(5))
        let refresh = Task { await controller.refreshAll() }
        await service.waitForStarts(5)
        if cancelBackup {
            let pause = Task { try await controller.pauseForBackup() }
            let deadline = ContinuousClock.now + .seconds(2)
            while !controller.isTransferring, ContinuousClock.now < deadline { await Task.yield() }
            #expect(controller.isTransferring)
            service.finishLast()
            // The queue stops while four requests are still running. Cancel the
            // backup before they finish so the transfer flag is already clear.
            while controller.profiles.last?.isRefreshing == true, ContinuousClock.now < deadline { await Task.yield() }
            #expect(controller.profiles.last?.isRefreshing == false)
            pause.cancel()
            await #expect(throws: CancellationError.self) { try await pause.value }
            controller.resumeAfterBackup(reload: false, startTasks: false)
        } else {
            refresh.cancel()
        }
        service.releaseAll()
        await refresh.value
        #expect(service.started.count == 5)
        #expect(controller.profiles.prefix(5).allSatisfy { $0.state == .ready && !$0.isRefreshing })
        #expect(Array(controller.profiles.dropFirst(5)) == queued)
        #expect(controller.isRefreshing == false)
    }

    @Test
    func startupAndTimerKeepThreeSlotsAndStopDrainsOnlyStartedProfiles() async throws {
        let fixture = ControllerSyncFixture()
        defer { fixture.remove() }
        try fixture.store.saveProfiles((0..<6).map { sampleProfile(label: "account-\($0)", sortOrder: $0) })
        let clock = SyncTestClock()
        let service = ConcurrencyRecordingProfileDataService()
        let controller = PlusProfileController(
            catalogStore: fixture.store, dataService: service, accountSwitchService: DesktopControllerStub(identity: nil),
            syncService: RecordingSyncService(),
            syncDefaults: fixture.defaults,
            autoRefreshSleep: { _ in try await clock.sleep(1) },
            autoStart: false
        )
        controller.startBackgroundTasks()
        defer { controller.stopBackgroundTasks() }
        await clock.waitFor(interval: 1)
        await service.waitForStarts(3)
        service.failLast()
        await service.waitForStarts(4)
        #expect(service.started.count == 4)
        service.releaseAll()
        await service.waitForIdle(controller)
        #expect(service.started.count == 6)
        #expect(service.maxConcurrent == 3)

        service.hold = true
        await clock.advance(interval: 1)
        await service.waitForStarts(9)
        controller.stopBackgroundTasks()
        service.releaseAll()
        await service.waitForIdle(controller)
        #expect(service.maxConcurrent == 3)
        #expect(service.started.count == 9)
        #expect(controller.isRefreshing == false)
        #expect(controller.profiles.allSatisfy { !$0.isRefreshing && $0.state == .ready })
    }

    @Test
    func clearSessionKeepsProfileButMarksItForLogin() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "alpha@example.com", sortOrder: 0)
        try store.saveProfiles([profile])

        let service = StubPlusProfileDataService(
            refreshResults: [
                profile.id: .success(
                    PlusProfileRefreshResult(
                        usage: makeUsage(accountID: "acct_alpha", primaryUsedPercent: 25, secondaryUsedPercent: 40),
                        detectedNote: "Chatgpt Plus · alpha",
                        expiryRefresh: .value(Date(timeIntervalSince1970: 1_779_097_600))
                    )
                ),
            ]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.refreshAll()
        await controller.clearSession(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(row.state == .needsLogin)
        #expect(row.usage == nil)
        #expect(service.clearedProfileIDs == [profile.id])
        #expect(try store.loadProfiles().first?.lastKnownState == .needsLogin)
    }

    @Test
    func openChromeSignInMarksProfileAsWaitingForChrome() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "chrome@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = StubPlusProfileDataService(refreshResults: [:])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.openChrome(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(service.openedChromeProfileIDs == [profile.id])
        #expect(controller.isChromeSignInOpen(for: profile.id))
        #expect(service.waitedForChromeProfileIDs == [profile.id])
        #expect(row.statusMessage == "Sign in, then return here. Usage updates automatically.")
    }

    @Test
    func readyCodexOpenUsesAccountPageWithoutStartingSignInFlow() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "ready@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let usage = makeUsage(
            accountID: "acct_ready",
            primaryUsedPercent: 24,
            secondaryUsedPercent: 38
        )
        let service = StubPlusProfileDataService(
            refreshResults: [
                profile.id: .success(
                    PlusProfileRefreshResult(
                        usage: usage,
                        detectedNote: "Chatgpt Plus · ready",
                        expiryRefresh: .unchanged
                    )
                ),
            ]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.refreshAll()
        await controller.openChrome(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(service.openedChromeAccountPageProfileIDs == [profile.id])
        #expect(service.openedChromeProfileIDs.isEmpty)
        #expect(service.waitedForChromeProfileIDs.isEmpty)
        #expect(service.syncedChromeProfileIDs.isEmpty)
        #expect(controller.isChromeSignInOpen(for: profile.id) == false)
        #expect(row.state == .ready)
        #expect(row.usage?.accountID == usage.accountID)
        #expect(row.statusMessage == nil)
    }

    @Test
    func returningFromSignInBrowserAutomaticallySyncsAndRefreshesUsage() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "auto-close@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let usage = makeUsage(
            accountID: "acct_auto_close",
            primaryUsedPercent: 22,
            secondaryUsedPercent: 31
        )
        let service = StubPlusProfileDataService(
            refreshResults: [
                profile.id: .success(
                    PlusProfileRefreshResult(
                        usage: usage,
                        detectedNote: "Chatgpt Plus · close",
                        expiryRefresh: .unchanged
                    )
                ),
            ],
            syncResults: [
                profile.id: .success(
                    ChatGPTAuthContext(
                        accessToken: "token-auto-close",
                        accountID: "acct_auto_close",
                        expiresAt: nil,
                        deviceID: nil,
                        clientVersion: nil,
                        language: "en-US"
                    )
                ),
            ],
            chromeSignInFinishResults: [profile.id: true]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.openChrome(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(service.openedChromeProfileIDs == [profile.id])
        #expect(service.waitedForChromeProfileIDs == [profile.id])
        #expect(service.syncedChromeProfileIDs == [profile.id])
        #expect(controller.isChromeSignInOpen(for: profile.id) == false)
        #expect(row.state == .ready)
        #expect(row.usage?.accountID == "acct_auto_close")
    }

    @Test
    func openChromePasskeySetupShowsShortTouchIDHelpAndCanCancel() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "touchid@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = StubPlusProfileDataService(refreshResults: [:])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.openChromePasskeySetup(for: profile.id)

        var row = try #require(controller.profiles.first)
        #expect(service.openedPasskeySetupProfileIDs == [profile.id])
        #expect(controller.isChromeSignInOpen(for: profile.id))
        #expect(row.statusMessage == PlusProfileController.touchIDPasskeyHelpMessage)

        await controller.closeChromeSignIn(for: profile.id)

        row = try #require(controller.profiles.first)
        #expect(service.closedChromeProfileIDs == [profile.id])
        #expect(controller.isChromeSignInOpen(for: profile.id) == false)
        #expect(row.statusMessage == "Chrome sign-in was cancelled.")
    }

    @Test
    func syncChromeSessionRefreshesProfileAndClearsWaitingState() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "chrome@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let usage = makeUsage(accountID: "acct_chrome", primaryUsedPercent: 30, secondaryUsedPercent: 45)
        let service = StubPlusProfileDataService(
            refreshResults: [
                profile.id: .success(
                    PlusProfileRefreshResult(
                        usage: usage,
                        detectedNote: "Chatgpt Plus · chrome",
                        expiryRefresh: .unchanged
                    )
                ),
            ],
            syncResults: [
                profile.id: .success(
                    ChatGPTAuthContext(
                        accessToken: "token-chrome",
                        accountID: "acct_chrome",
                        expiresAt: nil,
                        deviceID: "device-a",
                        clientVersion: nil,
                        language: "en-US"
                    )
                ),
            ]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.openChrome(for: profile.id)
        await controller.syncChromeSession(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(service.syncedChromeProfileIDs == [profile.id])
        #expect(controller.isChromeSignInOpen(for: profile.id) == false)
        #expect(row.state == .ready)
        #expect(row.usage?.accountID == "acct_chrome")
        #expect(row.statusMessage == nil)
    }

    @Test
    func syncChromeSessionWithoutSessionKeepsChromeFlowOpen() async throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "chrome@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let service = StubPlusProfileDataService(
            refreshResults: [:],
            syncResults: [
                profile.id: .failure(.unauthorized),
            ]
        )
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: service,
            autoStart: false
        )

        await controller.openChrome(for: profile.id)
        await controller.syncChromeSession(for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(controller.isChromeSignInOpen(for: profile.id))
        #expect(row.state == .needsLogin)
        #expect(row.statusMessage == "Codex session was not ready. Stay signed in, then sync again.")
        #expect(row.isRefreshing == false)
    }

    @Test
    func updateDetailsPersistsAllFieldsWithoutChangingRuntimeStateOrOrder() throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let first = sampleProfile(label: "old@example.com", sortOrder: 0)
        let second = sampleProfile(label: "second@example.com", sortOrder: 1)
        try store.saveProfiles([first, second])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )
        let originalState = try #require(controller.profiles.first?.state)

        let didSave = controller.updateDetails(
            for: first.id,
            draft: PlusProfileDetailsDraft(
                label: "new@example.com",
                emailLink: " mail.example.com ",
                password: "secret",
                twoFactorCode: "JBSWY3DP",
                phoneNumber: "+62 812",
                notes: "Temporary"
            )
        )

        let row = try #require(controller.profiles.first)
        let persisted = try store.loadProfiles()
        #expect(didSave)
        #expect(persisted.map(\.id) == [first.id, second.id])
        #expect(row.state == originalState)
        #expect(row.profile.label == "new@example.com")
        #expect(row.profile.emailLink == "mail.example.com")
        #expect(row.profile.password == "secret")
        #expect(persisted.first?.twoFactorCode == "JBSWY3DP")
        #expect(persisted.first?.phoneNumber == "+62 812")
        #expect(persisted.first?.notes == "Temporary")
    }

    @Test
    func updateDetailsKeepsSavedProfileAndReportsFailureWhenDiskWriteFails() throws {
        let tempDirectory = makeTemporaryDirectory()
        let fileURL = tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        let store = ProfileCatalogStore(fileURL: fileURL)
        let profile = sampleProfile(label: "old@example.com", sortOrder: 0)
        try store.saveProfiles([profile])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )
        try FileManager.default.removeItem(at: tempDirectory)
        try Data().write(to: tempDirectory)

        var draft = PlusProfileDetailsDraft(profile: profile)
        draft.label = "new@example.com"
        let didSave = controller.updateDetails(for: profile.id, draft: draft)

        #expect(didSave == false)
        #expect(controller.profiles.first?.profile.label == "old@example.com")
        #expect(controller.statusMessage == "The profile list could not be saved locally.")
    }

    @Test
    func updateDetailsPersistsTrimmedEmailLinkWithoutChangingOrdering() throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let first = sampleProfile(label: "alpha@example.com", sortOrder: 0)
        let second = sampleProfile(label: "beta@example.com", sortOrder: 1)
        try store.saveProfiles([first, second])

        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )

        var draft = PlusProfileDetailsDraft(profile: first)
        draft.emailLink = "  mail.google.com/mail/u/0/#inbox  "
        let didSave = controller.updateDetails(for: first.id, draft: draft)

        let persisted = try store.loadProfiles()
        #expect(didSave)
        #expect(persisted.map(\.id) == [first.id, second.id])
        #expect(controller.profiles.first?.profile.emailLink == "mail.google.com/mail/u/0/#inbox")
        #expect(persisted.first?.emailLink == "mail.google.com/mail/u/0/#inbox")
        #expect(persisted.last?.emailLink == nil)
    }

    @Test(arguments: [
        "alpha+one@icloud.com|first-password|FIRST2FASECRET\nbeta-two@icloud.com|second-password|SECOND2FASECRET",
        "1. alpha+one@icloud.com\nfirst-password\nFIRST2FASECRET\n\n2. beta-two@icloud.com\nsecond-password\nSECOND2FASECRET",
    ])
    func importProfilesCreatesSavedRowsWithTwoFactorLiveLinkAndPrivateFields(text: String) throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let existing = sampleProfile(label: "existing@example.com", sortOrder: 0)
        try store.saveProfiles([existing])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )

        let preview = controller.importProfiles(from: text)

        let rows = controller.profiles
        let persisted = try store.loadProfiles()
        #expect(preview.canSubmit)
        #expect(preview.entries.count == 2)
        try #require(rows.count == 3)
        try #require(persisted.count == 3)
        #expect(rows.map(\.label) == [
            "existing@example.com",
            "alpha+one@icloud.com",
            "beta-two@icloud.com",
        ])
        #expect(rows[1].profile.emailLink == BulkProfileImporter.twoFactorLiveLink)
        #expect(rows[1].profile.password == "first-password")
        #expect(rows[1].profile.twoFactorCode == "FIRST2FASECRET")
        #expect(rows[1].state == .idle)
        #expect(rows[1].statusMessage == "Open Chrome to sign in with this account.")
        #expect(controller.selectedProfileID == rows[1].id)
        #expect(controller.statusMessage == "Imported 2 profiles.")
        #expect(persisted.map(\.sortOrder) == [0, 1, 2])
        #expect(persisted[2].emailLink == BulkProfileImporter.twoFactorLiveLink)
        #expect(persisted[2].password == "second-password")
        #expect(persisted[2].twoFactorCode == "SECOND2FASECRET")
    }

    @Test
    func importProfilesSavesEachEmailLinkAndDefaultsOnlyMissingOrBlankLinks() throws {
        let store = ProfileCatalogStore(fileURL: makeTemporaryDirectory().appendingPathComponent("profiles.json"))
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )
        let link = "https://mail.example.com/inbox?email=alpha%2Btag%40example.com&filter=a+b%26c"
        let preview = controller.importProfiles(from: """
        1. alpha+tag@example.com|first%password|FIRSTSECRET| \(link)
        beta@example.com|second-password|SECONDSECRET
        gamma@example.com|third-password|THIRDSECRET|http://mail.example.org/inbox
        delta@example.com|fourth-password|FOURTHSECRET|\t
        epsilon@example.com
        fifth-password
        FIFTHSECRET
        """)

        try #require(preview.canSubmit)
        let saved = try store.loadProfiles()
        #expect(saved.map(\.emailLink) == [
            link, "https://2fa.live", "http://mail.example.org/inbox", "https://2fa.live", "https://2fa.live",
        ])
        let first = try #require(saved.first)
        #expect(first.resolvedEmailLinkURL?.absoluteString == link)
        #expect(first.password == "first%password")
        #expect(first.twoFactorCode == "FIRSTSECRET")
    }

    @Test(arguments: [
        "alpha+one@icloud.com|first-password|FIRST2FASECRET\nbeta-two@icloud.com|second-password",
        "alpha@example.com|password|SECRET|https://mail.example.com\nbeta@example.com|password|SECRET|https:///",
        "alpha@example.com|password|SECRET\nbeta@example.com|password|SECRET|https://mail.example.com%2Finbox",
        "alpha+one@icloud.com|first-password|FIRST2FASECRET\n2. beta-two@icloud.com\nsecond-password",
        "alpha+one@icloud.com|first-password|FIRST2FASECRET\n2. beta-two@icloud.com\nsecond-password\nnext@example.com|next-password|NEXTSECRET",
    ])
    func importProfilesDoesNotPersistWhenAnyLineNeedsFixing(text: String) throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let existing = sampleProfile(label: "existing@example.com", sortOrder: 0)
        try store.saveProfiles([existing])
        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )

        let preview = controller.importProfiles(from: text)

        #expect(preview.canSubmit == false)
        #expect(preview.issueSummary == "Fix line 2")
        #expect(controller.profiles.map(\.label) == ["existing@example.com"])
        #expect(try store.loadProfiles().map(\.label) == ["existing@example.com"])
        #expect(controller.statusMessage == "Fix line 2")
    }

    @Test
    func updateDetailsNormalizesBlankEmailLinkToNil() throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(
            label: "alpha@example.com",
            sortOrder: 0,
            emailLink: "https://mail.google.com"
        )
        try store.saveProfiles([profile])

        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )

        var draft = PlusProfileDetailsDraft(profile: profile)
        draft.emailLink = "   "
        let didSave = controller.updateDetails(for: profile.id, draft: draft)

        #expect(didSave)
        #expect(controller.profiles.first?.profile.emailLink == nil)
        #expect(try store.loadProfiles().first?.emailLink == nil)
    }

    @Test
    func toggleTagPersistsTagsWithoutChangingRuntimeState() throws {
        let tempDirectory = makeTemporaryDirectory()
        let store = ProfileCatalogStore(
            fileURL: tempDirectory.appendingPathComponent("profiles.json", isDirectory: false)
        )
        let profile = sampleProfile(label: "alpha@example.com", sortOrder: 0)
        try store.saveProfiles([profile])

        let controller = PlusProfileController(
            catalogStore: store,
            dataService: StubPlusProfileDataService(refreshResults: [:]),
            autoStart: false
        )
        let initialState = try #require(controller.profiles.first?.state)
        let initialMessage = controller.profiles.first?.statusMessage

        controller.toggleTag(.pending, for: profile.id)
        controller.toggleTag(.active, for: profile.id)
        controller.toggleTag(.pending, for: profile.id)

        let row = try #require(controller.profiles.first)
        #expect(row.profile.tags == [.active])
        #expect(row.state == initialState)
        #expect(row.statusMessage == initialMessage)
        #expect(try store.loadProfiles().first?.tags == [.active])
    }

    @Test
    func profileFilterCombinesTagsWithOneClearLimitMode() {
        let active = menuBarSnapshot(
            label: "active@example.com",
            state: .ready,
            fiveHourRemainingPercent: 74,
            sevenDayRemainingPercent: 42,
            sortOrder: 0,
            tags: [.active]
        )
        let pending = menuBarSnapshot(
            label: "pending@example.com",
            state: .needsLogin,
            fiveHourRemainingPercent: nil,
            sevenDayRemainingPercent: nil,
            sortOrder: 1,
            tags: [.pending]
        )
        let mixed = menuBarSnapshot(
            label: "mixed@example.com",
            state: .failed,
            fiveHourRemainingPercent: nil,
            sevenDayRemainingPercent: nil,
            sortOrder: 2,
            tags: [.needAction, .pending]
        )
        let untagged = menuBarSnapshot(
            label: "untagged@example.com",
            state: .ready,
            fiveHourRemainingPercent: 32,
            sevenDayRemainingPercent: 18,
            sortOrder: 3,
            tags: []
        )
        let fullActive = menuBarSnapshot(
            label: "full-active@example.com",
            state: .ready,
            fiveHourRemainingPercent: 100,
            sevenDayRemainingPercent: 42,
            sortOrder: 4,
            tags: [.active]
        )
        let fullPending = menuBarSnapshot(
            label: "full-pending@example.com",
            state: .ready,
            fiveHourRemainingPercent: 100,
            sevenDayRemainingPercent: nil,
            sortOrder: 5,
            tags: [.pending]
        )
        let secondaryFullOnly = menuBarSnapshot(
            label: "secondary-full@example.com",
            state: .ready,
            fiveHourRemainingPercent: 74,
            sevenDayRemainingPercent: 100,
            sortOrder: 6,
            tags: []
        )
        let emptyFiveHour = menuBarSnapshot(
            label: "empty-five-hour@example.com",
            state: .ready,
            fiveHourRemainingPercent: 0,
            sevenDayRemainingPercent: 80,
            sortOrder: 7,
            tags: []
        )
        let emptySevenDay = menuBarSnapshot(
            label: "empty-seven-day@example.com",
            state: .ready,
            fiveHourRemainingPercent: 80,
            sevenDayRemainingPercent: 0,
            sortOrder: 8,
            tags: []
        )
        let exactThirtyFive = menuBarSnapshot(
            label: "exact-thirty-five@example.com",
            state: .ready,
            fiveHourRemainingPercent: 82,
            sevenDayRemainingPercent: 35,
            sortOrder: 9,
            tags: []
        )
        let lowFiveHour = menuBarSnapshot(
            label: "low-five-hour@example.com",
            state: .ready,
            fiveHourRemainingPercent: 9,
            sevenDayRemainingPercent: 80,
            sortOrder: 10,
            tags: []
        )
        let lowSevenDay = menuBarSnapshot(
            label: "low-seven-day@example.com",
            state: .ready,
            fiveHourRemainingPercent: 80,
            sevenDayRemainingPercent: 9,
            sortOrder: 11,
            tags: []
        )
        let exactTen = menuBarSnapshot(
            label: "exact-ten@example.com",
            state: .ready,
            fiveHourRemainingPercent: 10,
            sevenDayRemainingPercent: 10,
            sortOrder: 12,
            tags: []
        )
        let rows = [
            active,
            pending,
            mixed,
            untagged,
            fullActive,
            fullPending,
            secondaryFullOnly,
            emptyFiveHour,
            emptySevenDay,
            exactThirtyFive,
            lowFiveHour,
            lowSevenDay,
            exactTen,
        ]

        #expect(ProfileFilter().apply(to: rows).map(\.id) == rows.map(\.id))
        #expect(
            ProfileFilter([.active, .needAction]).apply(to: rows).map(\.id)
                == [active.id, mixed.id, fullActive.id]
        )
        #expect(
            ProfileFilter([.pending]).apply(to: rows).map(\.id)
                == [pending.id, mixed.id, fullPending.id]
        )
        #expect(
            ProfileFilter(limit: .usable).apply(to: rows).map(\.id)
                == [
                    active.id,
                    untagged.id,
                    fullActive.id,
                    fullPending.id,
                    secondaryFullOnly.id,
                    exactThirtyFive.id,
                    exactTen.id,
                ]
        )
        #expect(
            ProfileFilter(limit: .aboveThirtyFive).apply(to: rows).map(\.id)
                == [active.id, fullActive.id, fullPending.id, secondaryFullOnly.id]
        )
        #expect(
            ProfileFilter(limit: .fullFiveHour).apply(to: rows).map(\.id)
                == [fullActive.id, fullPending.id]
        )
        let limitCounts = ProfileFilterCounts(snapshots: rows)
        #expect(limitCounts.usable == 7)
        #expect(limitCounts.aboveThirtyFive == 4)
        #expect(limitCounts.fullFiveHour == 2)
        #expect(
            ProfileFilter(
                [.active],
                limit: .aboveThirtyFive
            ).apply(to: rows).map(\.id) == [active.id, fullActive.id]
        )

        var mutableFilter = ProfileFilter()
        mutableFilter.toggle(.usable)
        #expect(mutableFilter.isEmpty == false)
        #expect(mutableFilter.selectedLimit == .usable)
        mutableFilter.toggle(.aboveThirtyFive)
        #expect(mutableFilter.selectedLimit == .aboveThirtyFive)
        mutableFilter.toggle(.aboveThirtyFive)
        #expect(mutableFilter.isEmpty)
        mutableFilter.toggle(.fullFiveHour)
        mutableFilter.clear()
        #expect(mutableFilter.isEmpty)
        #expect(mutableFilter.selectedLimit == .any)
    }

    @Test
    func statusBarTextUsesPreferredReadyProfileBeforeUrgentFallback() {
        let controller = PlusProfileController(dataService: StubPlusProfileDataService(refreshResults: [:]), autoStart: false)
        let urgent = menuBarSnapshot(
            label: "urgent@example.com",
            state: .ready,
            fiveHourRemainingPercent: 12,
            sevenDayRemainingPercent: 38,
            sortOrder: 0
        )
        let preferred = menuBarSnapshot(
            label: "putrigildarahimah13@gmail.com",
            state: .ready,
            fiveHourRemainingPercent: 74,
            sevenDayRemainingPercent: 42,
            sortOrder: 1
        )
        controller.profiles = [urgent, preferred]

        let appearance = controller.statusBarAppearance(preferredProfileID: preferred.id)
        #expect(appearance.content == .usage(profileLabel: "putrig**ah13@gma", fiveHourText: "74%", sevenDayText: "42%"))
        #expect(appearance.content.accessibilityText == "putrig**ah13@gma, 5 hour 74%, 7 day 42%")
        #expect(appearance.symbolName == "exclamationmark.triangle.fill")
    }

    @Test(arguments: [
        ("alphaaccount@outlook.com", "alphaa**ount@out"),
        ("alphaaccount@icloud.com", "alphaa**ount@icl"),
        ("alphaaccount@hotmail.com", "alphaa**ount@hot"),
        ("alphaaccount@gmail.com", "alphaa**ount@gma"),
    ])
    func statusBarTextUsesOnlyThreeDomainCharactersForEmails(label: String, expectedLabel: String) {
        let controller = PlusProfileController(dataService: StubPlusProfileDataService(refreshResults: [:]), autoStart: false)
        let profile = menuBarSnapshot(
            label: label,
            state: .ready,
            fiveHourRemainingPercent: 83,
            sevenDayRemainingPercent: 72,
            sortOrder: 0
        )
        controller.profiles = [profile]

        let content = controller.statusBarAppearance(preferredProfileID: profile.id).content
        #expect(content == .usage(profileLabel: expectedLabel, fiveHourText: "83%", sevenDayText: "72%"))
    }

    @Test
    func statusBarSymbolUsesRunningFigureForHealthyReadyState() {
        let controller = PlusProfileController(dataService: StubPlusProfileDataService(refreshResults: [:]), autoStart: false)
        controller.dashboardStatus = .ready
        let profile = menuBarSnapshot(
            label: "runner@example.com",
            state: .ready,
            fiveHourRemainingPercent: 83,
            sevenDayRemainingPercent: 72,
            sortOrder: 0
        )
        controller.profiles = [profile]

        #expect(controller.statusBarAppearance().symbolName == "figure.run")
    }

    @Test
    func preferredStatusProfileFallsBackWhenPreferredProfileIsMissingOrNotReady() {
        let controller = PlusProfileController(dataService: StubPlusProfileDataService(refreshResults: [:]), autoStart: false)
        let urgent = menuBarSnapshot(
            label: "UrgentProfile",
            state: .ready,
            fiveHourRemainingPercent: 18,
            sevenDayRemainingPercent: 51,
            sortOrder: 0
        )
        let needsLogin = menuBarSnapshot(
            label: "repair@example.com",
            state: .needsLogin,
            fiveHourRemainingPercent: nil,
            sevenDayRemainingPercent: nil,
            sortOrder: 1
        )
        controller.profiles = [urgent, needsLogin]

        for id in [needsLogin.id, UUID()] {
            let content = controller.statusBarAppearance(preferredProfileID: id).content
            #expect(content == .usage(profileLabel: "UrgentP", fiveHourText: "18%", sevenDayText: "51%"))
        }
    }

    @Test
    func statusBarTextUsesSevenCharacterNonEmailPrefixWithoutEllipsis() {
        let controller = PlusProfileController(dataService: StubPlusProfileDataService(refreshResults: [:]), autoStart: false)
        let profile = menuBarSnapshot(
            label: "LongLabelProfile",
            state: .ready,
            fiveHourRemainingPercent: 83,
            sevenDayRemainingPercent: nil,
            sortOrder: 0
        )
        controller.profiles = [profile]

        let content = controller.statusBarAppearance(preferredProfileID: profile.id).content
        #expect(content == .usage(profileLabel: "LongLab", fiveHourText: "83%", sevenDayText: "—"))
    }
}

private actor PendingOpenCodeAuthService: OpenCodeOpenAIAuthServing {
    private var continuation: CheckedContinuation<Void, any Error>?
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    func saveCurrent(for profile: PlusProfile) async throws -> OpenCodeOpenAIIdentity {
        throw OpenCodeOpenAIAuthError.providerMissing
    }

    func switchTo(profile: PlusProfile) async throws {
        calls += 1
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            startedWaiter?.resume()
            startedWaiter = nil
        }
    }

    func waitUntilStarted() async {
        if continuation != nil { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func finish(failure: OpenCodeOpenAISwitchError? = nil) {
        if let failure { continuation?.resume(throwing: failure) }
        else { continuation?.resume() }
        continuation = nil
    }
}

@MainActor
private final class StubPlusProfileDataService: PlusProfileDataServing {
    var beforeRefresh: (() async -> Void)?
    private let refreshResults: [UUID: Result<PlusProfileRefreshResult, ChatGPTAPIError>]
    private let syncResults: [UUID: Result<ChatGPTAuthContext, ChatGPTAPIError>]
    private let chromeSignInFinishResults: [UUID: Bool]
    private(set) var openedChromeAccountPageProfileIDs: [UUID] = []
    private(set) var openedChromeProfileIDs: [UUID] = []
    private(set) var openedPasskeySetupProfileIDs: [UUID] = []
    private(set) var syncedChromeProfileIDs: [UUID] = []
    private(set) var waitedForChromeProfileIDs: [UUID] = []
    private(set) var closedChromeProfileIDs: [UUID] = []
    private(set) var clearedProfileIDs: [UUID] = []
    private(set) var removedProfileIDs: [UUID] = []

    init(
        refreshResults: [UUID: Result<PlusProfileRefreshResult, ChatGPTAPIError>],
        syncResults: [UUID: Result<ChatGPTAuthContext, ChatGPTAPIError>] = [:],
        chromeSignInFinishResults: [UUID: Bool] = [:]
    ) {
        self.refreshResults = refreshResults
        self.syncResults = syncResults
        self.chromeSignInFinishResults = chromeSignInFinishResults
    }

    func refreshProfile(_ profile: PlusProfile) async throws -> PlusProfileRefreshResult {
        await beforeRefresh?()
        let result = try #require(refreshResults[profile.id])
        return try result.get()
    }

    func openChromeSignIn(for profile: PlusProfile) async throws {
        openedChromeProfileIDs.append(profile.id)
    }

    func openChromeAccountPage(for profile: PlusProfile) async throws {
        openedChromeAccountPageProfileIDs.append(profile.id)
    }

    func openChromePasskeySetup(for profile: PlusProfile) async throws {
        openedPasskeySetupProfileIDs.append(profile.id)
    }

    func syncChromeSession(for profile: PlusProfile) async throws {
        syncedChromeProfileIDs.append(profile.id)
        if let result = syncResults[profile.id] {
            _ = try result.get()
        }
    }

    func waitForChromeSignInToFinish(for profile: PlusProfile) async -> Bool {
        waitedForChromeProfileIDs.append(profile.id)
        return chromeSignInFinishResults[profile.id] ?? false
    }

    func closeChromeSignIn(for profile: PlusProfile) async {
        closedChromeProfileIDs.append(profile.id)
    }

    func clearSession(for profile: PlusProfile) async throws {
        clearedProfileIDs.append(profile.id)
    }

    func removeProfileData(for profile: PlusProfile) async throws {
        removedProfileIDs.append(profile.id)
    }

}

@MainActor
private final class ConcurrencyRecordingProfileDataService: PlusProfileDataServing {
    var hold = true
    private var pending: [CheckedContinuation<Void, any Error>] = []
    private(set) var started: [UUID] = []
    private(set) var maxConcurrent = 0

    func waitForStarts(_ count: Int) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while started.count < count, ContinuousClock.now < deadline { await Task.yield() }
        #expect(started.count >= count)
    }

    func waitForIdle(_ controller: PlusProfileController) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.isRefreshing, ContinuousClock.now < deadline { await Task.yield() }
        #expect(controller.isRefreshing == false)
    }

    func failLast() {
        pending.popLast()?.resume(throwing: ChatGPTAPIError.httpStatus(503))
    }

    func finishLast() {
        pending.popLast()?.resume()
    }

    func releaseAll() {
        hold = false
        for request in pending { request.resume() }
        pending.removeAll()
    }

    func refreshProfile(_ profile: PlusProfile) async throws -> PlusProfileRefreshResult {
        started.append(profile.id)
        if hold {
            maxConcurrent = max(maxConcurrent, pending.count + 1)
            try await withCheckedThrowingContinuation { pending.append($0) }
        }
        try Task.checkCancellation()
        return PlusProfileRefreshResult(
            usage: makeUsage(
                accountID: "acct_\(profile.sortOrder)",
                primaryUsedPercent: 20 + profile.sortOrder,
                secondaryUsedPercent: 30 + profile.sortOrder
            ),
            detectedNote: "Chatgpt Plus · \(profile.sortOrder)",
            expiryRefresh: .value(Date(timeIntervalSince1970: 1_779_097_600 + TimeInterval(profile.sortOrder)))
        )
    }

    func openChromeSignIn(for profile: PlusProfile) async throws {
    }

    func openChromeAccountPage(for profile: PlusProfile) async throws {
    }

    func openChromePasskeySetup(for profile: PlusProfile) async throws {
    }

    func syncChromeSession(for profile: PlusProfile) async throws {
    }

    func waitForChromeSignInToFinish(for profile: PlusProfile) async -> Bool {
        false
    }

    func closeChromeSignIn(for profile: PlusProfile) async {
    }

    func clearSession(for profile: PlusProfile) async throws {
    }

    func removeProfileData(for profile: PlusProfile) async throws {
    }

}

private func makeUsage(
    accountID: String,
    primaryUsedPercent: Int,
    secondaryUsedPercent: Int
) -> PlusProfileUsage {
    PlusProfileUsage(
        accountID: accountID,
        planType: "chatgpt_plus",
        primaryWindow: WorkspaceLimitWindow(
            usedPercent: primaryUsedPercent,
            resetAt: Date(timeIntervalSince1970: 1_776_000_900)
        ),
        secondaryWindow: WorkspaceLimitWindow(
            usedPercent: secondaryUsedPercent,
            resetAt: Date(timeIntervalSince1970: 1_776_086_400)
        ),
        fetchedAt: Date(timeIntervalSince1970: 1_776_000_000)
    )
}

private func menuBarSnapshot(
    label: String,
    state: PlusProfileState,
    fiveHourRemainingPercent: Int?,
    sevenDayRemainingPercent: Int?,
    sortOrder: Int,
    tags: [PlusProfileTag] = []
) -> PlusProfileSnapshot {
    let profile = PlusProfile(
        id: UUID(),
        label: label,
        emailLink: nil,
        detectedNote: nil,
        tags: tags,
        webDataStoreID: UUID(),
        sortOrder: sortOrder,
        createdAt: Date(timeIntervalSince1970: 1_776_000_000 + TimeInterval(sortOrder)),
        lastRefreshAt: nil,
        lastKnownState: state.storedState
    )

    let usage = makeMenuBarUsage(
        accountID: "acct_\(sortOrder)",
        fiveHourRemainingPercent: fiveHourRemainingPercent,
        sevenDayRemainingPercent: sevenDayRemainingPercent
    )

    return PlusProfileSnapshot(
        profile: profile,
        state: state,
        usage: usage,
        statusMessage: nil,
        isRefreshing: false
    )
}

private func makeMenuBarUsage(
    accountID: String,
    fiveHourRemainingPercent: Int?,
    sevenDayRemainingPercent: Int?
) -> PlusProfileUsage? {
    guard let fiveHourRemainingPercent else {
        return nil
    }

    let fiveHourWindow = WorkspaceLimitWindow(
        usedPercent: 100 - fiveHourRemainingPercent,
        resetAt: Date(timeIntervalSince1970: 1_776_000_900)
    )
    let sevenDayWindow = sevenDayRemainingPercent.map {
        WorkspaceLimitWindow(
            usedPercent: 100 - $0,
            resetAt: Date(timeIntervalSince1970: 1_776_086_400)
        )
    }

    return PlusProfileUsage(
        accountID: accountID,
        planType: "chatgpt_plus",
        primaryWindow: fiveHourWindow,
        secondaryWindow: sevenDayWindow,
        fetchedAt: Date(timeIntervalSince1970: 1_776_000_000)
    )
}

private func sampleProfile(label: String, sortOrder: Int, emailLink: String? = nil) -> PlusProfile {
    PlusProfile(
        id: UUID(),
        label: label,
        emailLink: emailLink,
        detectedNote: nil,
        tags: [],
        webDataStoreID: UUID(),
        sortOrder: sortOrder,
        createdAt: Date(timeIntervalSince1970: 1_776_000_000 + TimeInterval(sortOrder)),
        lastRefreshAt: nil,
        lastKnownState: .unknown
    )
}

private func makeTemporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
