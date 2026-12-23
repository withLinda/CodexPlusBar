import Foundation
import Observation

struct MenuBarStatusAppearance: Equatable {
    let symbolName: String
    let content: MenuBarStatusContent
}

enum MenuBarStatusContent: Equatable {
    case text(String)
    case usage(profileLabel: String, fiveHourText: String, sevenDayText: String)

    var accessibilityText: String {
        switch self {
        case let .text(message):
            message
        case let .usage(label, fiveHour, sevenDay):
            "\(label), 5 hour \(fiveHour), 7 day \(sevenDay)"
        }
    }
}

private struct ProfileStateCounts {
    var ready = 0
    var needsLogin = 0
    var failed = 0

    var hasKnownState: Bool {
        ready > 0 || needsLogin > 0 || failed > 0
    }
}

struct OpenChamberActionStatus: Equatable {
    let profileID: UUID
    let message: String
    let tone: CodexStatusTone
}

@Observable
@MainActor
final class PlusProfileController {
    static let touchIDPasskeyHelpMessage = "Touch ID works when the OpenAI passkey is in Apple Passwords or synced into this Chrome profile. Touch ID help opens the full Chrome setup; normal sign-in stays lightweight."

    var profiles: [PlusProfileSnapshot] = [] {
        didSet { selectorPublisher?.update(profiles: profiles, observations: [:], trusted: selectorCatalogTrusted) }
    }
    var selectedProfileID: UUID?
    @ObservationIgnored private var inactiveProfiles: [PlusProfile] = []
    /// Backups and catalog writes include inactive records, unlike the live profile list.
    var storedProfiles: [PlusProfile] { profiles.map(\.profile) + inactiveProfiles }
    var statusMessage: String?
    var isRefreshing = false {
        didSet { if oldValue, !isRefreshing { CloudSavedSessionChange.released() } }
    }
    private(set) var isTransferring = false
    var isWaitingForCloudRecovery = false
    var isLocalOperationBlocked: Bool { isTransferring || isWaitingForCloudRecovery }
    @ObservationIgnored private var activeDataOperations = 0 {
        didSet { if oldValue > 0, activeDataOperations == 0 { CloudSavedSessionChange.released() } }
    }
    var dashboardStatus: PlusDashboardStatus = .empty
    var chromeSignInProfileIDs: Set<UUID> = []
    var switchingProfileIDs: Set<UUID> = []
    var openCodeSwitchingProfileIDs: Set<UUID> = []
    var openChamberActionStatus: OpenChamberActionStatus?
    var desktopSignInStatus: OpenChamberActionStatus?
    private var desktopSignInRepairProfileIDs: Set<UUID> = []
    private var openChamberSignInRepairProfileIDs: Set<UUID> = []
    private(set) var openChamberCheckProgress: OpenChamberSignInCheckProgress?
    private(set) var openChamberCheckError: String?
    private var openChamberUncheckedProfileIDs: Set<UUID>?
    @ObservationIgnored private var openChamberCheckTask: Task<Void, Never>?
    @ObservationIgnored private let signInChecker: any OpenChamberSignInChecking
    private(set) var appSignInRepairProgress: AppSignInRepairProgress? {
        didSet { if oldValue != nil, appSignInRepairProgress == nil { CloudSavedSessionChange.released() } }
    }
    private(set) var appSignInRepairStatus: OpenChamberActionStatus?
    @ObservationIgnored private var appSignInRepairTask: Task<Void, Never>?
    @ObservationIgnored private var repairExpectedProfile: PlusProfile?
    @ObservationIgnored private var repairedDestinations: [AppSignInDestination] = []
    @ObservationIgnored private let repairService: any AppSignInRepairing
    var openChamberSyncResult: OpenChamberSyncResult? { syncScheduler.result }
    var openChamberSyncMessage: String? { syncScheduler.message }
    var isOpenChamberSyncing: Bool { syncScheduler.isSyncing }
    @ObservationIgnored private let syncScheduler: OpenChamberSyncScheduler
    @ObservationIgnored private var removingProfileIDs: Set<UUID> = []

    @ObservationIgnored private let catalogStore: ProfileCatalogStore
    @ObservationIgnored private let dataService: PlusProfileDataServing
    @ObservationIgnored private let accountSwitchService: any CodexAccountSwitchServing
    @ObservationIgnored private let openCodeAuthService: any OpenCodeOpenAIAuthServing
    @ObservationIgnored private let autoRefreshIntervalNanoseconds: UInt64
    @ObservationIgnored private let maxConcurrentProfileRefreshes: Int
    @ObservationIgnored private let autoRefreshSleep: @Sendable (UInt64) async throws -> Void
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var autoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private let selectorPublisher: (any SelectorExportPublishing)?
    @ObservationIgnored private var selectorCatalogTrusted = false
    @ObservationIgnored var onCatalogCommit: (@MainActor (CloudCatalogCommit) -> Void)?
    @ObservationIgnored private var catalogCommitSequence: UInt64 = 0
    @ObservationIgnored private var lastCommittedProfiles: [PlusProfile]?
    @ObservationIgnored var cloudCatalogWriteAdmission: (@MainActor () throws -> Void)?
    private var cloudDraftOwner: UUID?
    private var cloudAdoptionProfileID: UUID?
    var isImportingCloudSession: Bool { cloudAdoptionProfileID != nil }
    @ObservationIgnored var onCloudDraftReleased: (@MainActor () -> Void)?

    func setCloudDraftOwner(_ id: UUID?) {
        let previous = cloudDraftOwner
        cloudDraftOwner = id
        if previous != nil, previous != id { onCloudDraftReleased?() }
    }
    var cloudProtectedProfileIDs: Set<UUID> {
        if activeDataOperations > 0 || isRefreshing || appSignInRepairProgress != nil || isTransferring {
            return Set(storedProfiles.map(\.id))
        }
        return Set([cloudDraftOwner].compactMap { $0 }).union(chromeSignInProfileIDs)
            .union(switchingProfileIDs).union(openCodeSwitchingProfileIDs)
    }

    func prepareCloudCatalogApply() async { await syncScheduler.pauseForManualOperation() }

    func finishCloudCatalogApply(removed: [PlusProfile]) async {
        guard !removed.isEmpty else { syncScheduler.resumeAfterManualOperation(); return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1; syncScheduler.resumeAfterManualOperation() }
        for profile in removed where profile.provider == .codex {
            // Browser data only; durable origin protection also gates native sync.
            do { try await dataService.removeProfileData(for: profile) }
            catch { statusMessage = "A removed profile's browser data could not be cleaned up." }
        }
    }

    func cloudCommittedRows() throws -> [PlusProfile] {
        let result = try catalogStore.loadProfilesWithReport()
        guard result.sourceExists else { throw CloudJournalError.catalogUnavailable }
        return result.profiles
    }

    func cloudSessionSnapshotService() -> CloudSessionSnapshotService {
        .init(providers: [
            { [dataService] in try await dataService.captureSavedSession(for: $0) },
            { [accountSwitchService] in try await accountSwitchService.captureSavedSession(for: $0) },
            { [openCodeAuthService] in try await openCodeAuthService.captureSavedSession(for: $0) }
        ])
    }

    func cloudSessionCaptureAllowed(for id: UUID) -> Bool {
        !isLocalOperationBlocked && activeDataOperations == 0 && !isRefreshing && appSignInRepairProgress == nil &&
            !chromeSignInProfileIDs.contains(id) && switchingProfileIDs.isEmpty && openCodeSwitchingProfileIDs.isEmpty
    }

    func beginCloudSessionAdoption(for id: UUID) throws {
        guard canBeginCloudSessionAdoption(for: id) else { throw CloudSessionError.unavailable }
        cloudAdoptionProfileID = id
        activeDataOperations += 1
    }

    func canBeginCloudSessionAdoption(for id: UUID) -> Bool {
        cloudSessionCaptureAllowed(for: id) && cloudAdoptionProfileID == nil && cloudDraftOwner != id && openChamberCheckProgress == nil
    }

    func cloudSessionAdoptionAllowed(for id: UUID) -> Bool {
        cloudAdoptionProfileID == id && activeDataOperations == 1 && !isTransferring && !isRefreshing &&
            cloudDraftOwner != id && appSignInRepairProgress == nil && openChamberCheckProgress == nil &&
            chromeSignInProfileIDs.isEmpty && switchingProfileIDs.isEmpty && openCodeSwitchingProfileIDs.isEmpty
    }

    func finishCloudSessionAdoption() {
        guard cloudAdoptionProfileID != nil else { return }
        cloudAdoptionProfileID = nil
        activeDataOperations -= 1
        syncScheduler.resumeAfterManualOperation()
        CloudSavedSessionChange.released()
    }

    func completeCloudSessionAdoption(identity: CodexSignInIdentity, kind: CloudSessionKind, profileID: UUID) throws {
        guard cloudSessionAdoptionAllowed(for: profileID) else { throw CloudSessionError.unavailable }
        var rows = try cloudCommittedRows()
        guard let index = rows.firstIndex(where: { $0.id == profileID }) else { throw CloudSessionError.unavailable }
        var updated = rows[index]
        switch kind {
        case .desktop: updated.codexSignIn = identity
        case .openChamber:
            updated.openCodeOpenAIAccount = .init(accountID: identity.accountID, userID: identity.userID, email: identity.email)
            updated.openChamberSignInCheck = .init(identityKey: updated.openCodeOpenAIAccount?.storageKey, outcome: .verified, checkedAt: .now)
        case .browser: throw CloudSessionError.unavailable
        }
        rows[index] = updated
        try saveCatalog(rows)
        let previous = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        inactiveProfiles = rows.filter { $0.provider != .codex }
        profiles = rows.filter { $0.provider == .codex }.map { row in
            previous[row.id]?.updating(profile: row) ?? .init(profile: row, state: .idle, usage: nil, statusMessage: nil, isRefreshing: false)
        }
        updateCatalogConsumers(trusted: true)
        if kind == .desktop { desktopSignInRepairProfileIDs.remove(profileID) }
        if kind == .openChamber {
            openChamberSignInRepairProfileIDs.remove(profileID)
            openChamberUncheckedProfileIDs?.remove(profileID)
            syncScheduler.clearSignInRepair(for: profileID)
        }
    }

    func adoptCloudBrowserSession(_ payload: CloudSessionPayload, for profile: PlusProfile, authorization: CloudSessionAdoptionAuthorization) async throws {
        try await dataService.adoptBrowserSession(payload, for: profile, authorization: authorization)
    }

    func completeCloudBrowserAdoption(_ incoming: PlusProfile) throws {
        guard cloudSessionAdoptionAllowed(for: incoming.id) else { throw CloudSessionError.unavailable }
        var rows = try cloudCommittedRows()
        guard let index = rows.firstIndex(where: { $0.id == incoming.id }) else { throw CloudSessionError.unavailable }
        rows[index] = rows[index].reidentified(incoming.id, webDataStoreID: incoming.webDataStoreID)
        try saveCatalog(rows)
        if let displayed = indexOfProfile(incoming.id) {
            profiles[displayed] = .init(profile: rows[index], state: .idle, usage: nil, statusMessage: nil, isRefreshing: false)
        }
        selectorPublisher?.invalidate(profileID: incoming.id)
        updateCatalogConsumers(trusted: true)
    }

    func initializeFreshCloudCatalog(state: CloudJournalState) throws {
        guard case .missing = cloudCatalogRead() else { return }
        guard lastCommittedProfiles == nil, state.committedProjection.profiles.isEmpty,
              state.profiles.isEmpty, state.order == nil, state.recordGenerations.isEmpty,
              state.receipts.isEmpty, state.initialCatalogProjection == nil, state.restoreIntent == nil,
              state.transport?.initialized != true else { throw CloudJournalError.catalogUnavailable }
        try catalogStore.initializeFreshCatalog()
        loadStoredProfiles()
    }

    @discardableResult
    func applyCloudCatalog(_ projection: CloudCatalogProjection, remap: [UUID: UUID] = [:]) throws -> [PlusProfile] {
        let current = try cloudCommittedRows()
        let byID = Dictionary(uniqueKeysWithValues: current.map { row in
            let mapped = remap[row.id].map { row.reidentified($0) } ?? row
            return (mapped.id, mapped)
        })
        let rows = projection.profiles.enumerated().map { index, row in
            var profile = byID[row.id] ?? PlusProfile(id: row.id, label: row.values.label, emailLink: nil,
                detectedNote: nil, webDataStoreID: UUID(), sortOrder: index, createdAt: row.createdAt,
                lastRefreshAt: nil, lastKnownState: .unknown)
            profile.provider = .init(rawValue: row.values.provider)
            profile.label = row.values.label; profile.emailLink = row.values.emailLink
            profile.password = row.values.password; profile.twoFactorCode = row.values.twoFactorCode
            profile.phoneNumber = row.values.phoneNumber; profile.notes = row.values.notes
            profile.tags = row.values.tags.compactMap(PlusProfileTag.init(rawValue:))
            profile.sortOrder = index
            return profile
        }
        let removed = current.filter { old in remap[old.id] == nil && !rows.contains { $0.id == old.id } }
        guard cloudProtectedProfileIDs.isDisjoint(with: Set(removed.map(\.id))) else { throw CloudJournalError.applicationPending }
        // Persist before removing rows. A crash or later automatic pass must not
        // reinterpret a cloud deletion as permission to replace the native login.
        if !removed.isEmpty {
            try catalogStore.updateNativeProtection(cloudRemoved: true, cloudRemovedIdentities: removed.compactMap(\.openCodeOpenAIAccount))
        }
        try saveCatalog(rows, origin: .remote)
        let snapshots = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        selectorCatalogTrusted = false
        for id in remap.keys { selectorPublisher?.invalidate(profileID: id) }
        for row in removed { selectorPublisher?.invalidate(profileID: row.id) }
        inactiveProfiles = rows.filter { $0.provider != .codex }
        profiles = rows.filter { $0.provider == .codex }.map { row in
            snapshots[row.id]?.updating(profile: row) ?? PlusProfileSnapshot(profile: row, state: .idle,
                usage: nil, statusMessage: nil, isRefreshing: false)
        }
        if let selectedProfileID, let mapped = remap[selectedProfileID] { self.selectedProfileID = mapped }
        if let selectedProfileID, !profiles.contains(where: { $0.id == selectedProfileID }) { self.selectedProfileID = profiles.first?.id }
        updateCatalogConsumers(trusted: true)
        updateDashboardStatus()
        return removed
    }

    init(
        catalogStore: ProfileCatalogStore = ProfileCatalogStore(),
        dataService: PlusProfileDataServing = PlusProfileDataService(),
        accountSwitchService: any CodexAccountSwitchServing = CodexAccountSwitchService(),
        openCodeAuthService: any OpenCodeOpenAIAuthServing = OpenCodeOpenAIAuthService(),
        syncService: any OpenChamberSyncServing = OpenChamberSyncService(),
        signInChecker: any OpenChamberSignInChecking = OpenChamberSignInCheckService(),
        repairService: any AppSignInRepairing = AppSignInRepairService(),
        selectorPublisher: (any SelectorExportPublishing)? = nil,
        onCatalogCommit: (@MainActor (CloudCatalogCommit) -> Void)? = nil,
        syncDefaults: UserDefaults = .standard,
        autoRefreshInterval: TimeInterval = 300,
        maxConcurrentProfileRefreshes: Int = 5,
        autoRefreshSleep: @escaping @Sendable (UInt64) async throws -> Void = {
            try await Task.sleep(for: .nanoseconds(Int64(clamping: $0)))
        },
        autoStart: Bool = true
    ) {
        self.catalogStore = catalogStore
        self.dataService = dataService
        self.accountSwitchService = accountSwitchService
        self.openCodeAuthService = openCodeAuthService
        self.signInChecker = signInChecker
        self.repairService = repairService
        self.selectorPublisher = selectorPublisher
        self.onCatalogCommit = onCatalogCommit
        self.syncScheduler = OpenChamberSyncScheduler(service: syncService, defaults: syncDefaults)
        self.autoRefreshIntervalNanoseconds = UInt64(autoRefreshInterval * 1_000_000_000)
        self.maxConcurrentProfileRefreshes = max(1, maxConcurrentProfileRefreshes)
        self.autoRefreshSleep = autoRefreshSleep
        self.syncScheduler.onBindingsChanged = { [weak self] in self?.selectorPublisher?.bindingsChanged() }
        loadStoredProfiles()

        if autoStart {
            startBackgroundTasks()
        }
    }

    /// Starts the refresh loops after app startup work (such as the Chrome
    /// storage migration) has completed.  Keeping this separate from `init`
    /// prevents a first-run migration from racing session work.
    func startBackgroundTasks() {
        guard !isLocalOperationBlocked else { return }
        guard bootstrapTask == nil, autoRefreshTask == nil else {
            return
        }

        bootstrapTask = Task { [weak self] in
            await self?.refreshAll(trigger: .automatic)
        }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let sleep = self?.autoRefreshSleep, let interval = self?.autoRefreshIntervalNanoseconds else { return }
                do { try await sleep(interval) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.refreshAll(trigger: .automatic)
            }
        }
        syncScheduler.start()
        selectorPublisher?.start()
    }

    func stopBackgroundTasks() {
        bootstrapTask?.cancel(); bootstrapTask = nil
        autoRefreshTask?.cancel(); autoRefreshTask = nil
        syncScheduler.stop()
        selectorPublisher?.stop()
    }

    func pauseForBackup() async throws {
        guard !isTransferring else { throw BackupError.busy }
        isTransferring = true
        selectorPublisher?.stop()
        for profile in profiles { selectorPublisher?.invalidate(profileID: profile.id) }
        openChamberCheckTask?.cancel()
        appSignInRepairTask?.cancel()
        bootstrapTask?.cancel(); autoRefreshTask?.cancel()
        await syncScheduler.pauseForManualOperation()
        // Closing the app-owned sign-in session releases its return-to-app waiter.
        // Existing writes drain; new mutations are refused by the transfer gate.
        while activeDataOperations > 0 || isRefreshing {
            for profile in profiles { await dataService.closeChromeSignIn(for: profile.profile) }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
        }
        for profile in profiles { await dataService.closeChromeSignIn(for: profile.profile) }
        chromeSignInProfileIDs.removeAll()
        await bootstrapTask?.value
        await autoRefreshTask?.value
        bootstrapTask = nil; autoRefreshTask = nil
        // An already-running manual sign-in may have resumed sync in its defer.
        await syncScheduler.pauseForManualOperation()
        try Task.checkCancellation()
    }

    func resumeAfterBackup(reload: Bool, startTasks: Bool = true) {
        if reload {
            statusMessage = nil
            loadStoredProfiles(origin: .restore)
        }
        isTransferring = false
        bootstrapTask = nil; autoRefreshTask = nil
        syncScheduler.resumeAfterManualOperation()
        if startTasks { startBackgroundTasks() }
    }

    deinit {
        appSignInRepairTask?.cancel()
        openChamberCheckTask?.cancel()
        bootstrapTask?.cancel()
        autoRefreshTask?.cancel()
    }

    var selectedProfile: PlusProfileSnapshot? {
        guard let selectedProfileID else {
            return profiles.first
        }

        return profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first
    }

    func statusBarAppearance(
        preferredProfileID: UUID? = nil,
        referenceDate: Date = .now
    ) -> MenuBarStatusAppearance {
        let urgent = mostUrgentHealthyProfile()
        let showsWarning = urgent?.usage.map { $0.fiveHourRemainingPercent <= 20 } == true
        let pinned = preferredProfileID.flatMap { id in
            profiles.first { $0.id == id && $0.state == .ready && $0.usage != nil }
        }
        let content = (pinned ?? urgent).map {
            MenuBarStatusContent.usage(
                profileLabel: DisplayFormatter.compactStatusProfileLabel($0.label),
                fiveHourText: $0.fiveHourText,
                sevenDayText: $0.sevenDayText
            )
        } ?? fallbackStatusContent(referenceDate: referenceDate)
        return MenuBarStatusAppearance(
            symbolName: showsWarning ? "exclamationmark.triangle.fill" : dashboardStatus.symbolName,
            content: content
        )
    }

    private func fallbackStatusContent(referenceDate: Date) -> MenuBarStatusContent {
        if isRefreshing {
            return .text(profiles.isEmpty ? "Checking…" : "Refreshing…")
        }

        switch dashboardStatus {
        case .empty:
            return .text("Add profile")
        case .needsLogin:
            return .text("Login needed")
        case .failed:
            return .text("Check profiles")
        case .mixedAttention:
            return .text("\(profileStateCounts.ready)/\(profiles.count) ready")
        case .refreshing:
            return .text("Refreshing…")
        case .ready:
            if let refreshedAt = profiles.lazy.compactMap(\.lastRefreshAt).max(),
               let updated = DisplayFormatter.updatedText(refreshedAt, referenceDate: referenceDate) {
                return .text(updated.replacingOccurrences(of: "Updated ", with: ""))
            }

            return .text("\(profileStateCounts.ready) ready")
        }
    }

    func addProfile(
        label: String? = nil,
        provider: ProfileProvider = .codex
    ) {
        guard !isLocalOperationBlocked else { return }
        let nextIndex = profiles.count + 1
        let newProfile = PlusProfile(
            id: UUID(),
            provider: provider,
            label: label ?? "Account \(nextIndex)",
            emailLink: nil,
            detectedNote: nil,
            webDataStoreID: UUID(),
            sortOrder: profiles.count,
            createdAt: .now,
            lastRefreshAt: nil,
            lastKnownState: .unknown
        )

        profiles.append(
            PlusProfileSnapshot(
                profile: newProfile,
                state: .idle,
                usage: nil,
                statusMessage: "Open Chrome to sign in to \(provider.displayName).",
                isRefreshing: false
            )
        )
        selectedProfileID = newProfile.id
        persistProfiles()
        updateDashboardStatus()
    }

    @discardableResult
    func importProfiles(from rawText: String) -> BulkProfileImportPreview {
        let preview = BulkProfileImporter.preview(from: rawText)
        guard !isLocalOperationBlocked else { return preview }
        guard preview.canSubmit else {
            statusMessage = preview.issueSummary ?? "Paste at least one profile row."
            updateDashboardStatus()
            return preview
        }

        let previousProfiles = profiles
        let previousSelectedProfileID = selectedProfileID
        let createdAt = Date.now
        let startSortOrder = profiles.count
        let importedProfiles = preview.entries.enumerated().map { offset, entry in
            PlusProfile(
                id: UUID(),
                label: entry.email,
                emailLink: entry.emailLink ?? BulkProfileImporter.twoFactorLiveLink,
                detectedNote: nil,
                password: entry.password,
                twoFactorCode: entry.twoFactorCode,
                webDataStoreID: UUID(),
                sortOrder: startSortOrder + offset,
                createdAt: createdAt.addingTimeInterval(Double(offset) / 1_000),
                lastRefreshAt: nil,
                lastKnownState: .unknown
            )
        }

        profiles.append(contentsOf: importedProfiles.map { profile in
            PlusProfileSnapshot(
                profile: profile,
                state: .idle,
                usage: nil,
                statusMessage: "Open Chrome to sign in with this account.",
                isRefreshing: false
            )
        })
        selectedProfileID = importedProfiles.first?.id

        guard persistProfiles() else {
            profiles = previousProfiles
            selectedProfileID = previousSelectedProfileID
            updateDashboardStatus()
            return preview
        }

        statusMessage = importedProfiles.count == 1
            ? "Imported 1 profile."
            : "Imported \(importedProfiles.count) profiles."
        updateDashboardStatus()
        return preview
    }

    func selectProfile(id: UUID?) {
        selectedProfileID = id ?? profiles.first?.id
    }

    @discardableResult
    func updateDetails(for profileID: UUID, draft: PlusProfileDetailsDraft, base: PlusProfileDetailsDraft? = nil) -> Bool {
        guard !isLocalOperationBlocked, appSignInRepairProgress?.profileID != profileID else { return false }
        guard let index = indexOfProfile(profileID) else {
            return false
        }

        let previousProfiles = profiles
        let snapshot = profiles[index]
        profiles[index] = snapshot.updating(profile: draft.applying(to: snapshot.profile, base: base))

        guard persistProfiles() else {
            profiles = previousProfiles
            return false
        }

        return true
    }

    func setTags(_ tags: [PlusProfileTag], for profileID: UUID) {
        guard !isLocalOperationBlocked else { return }
        guard let index = indexOfProfile(profileID) else { return }
        var updatedProfile = profiles[index].profile
        updatedProfile.tags = PlusProfile.normalizedTags(tags)
        profiles[index] = profiles[index].updating(profile: updatedProfile)
        persistProfiles()
    }

    func toggleTag(_ tag: PlusProfileTag, for profileID: UUID) {
        guard !isLocalOperationBlocked else { return }
        guard let index = indexOfProfile(profileID) else { return }
        var updatedTags = profiles[index].profile.normalizedTags

        if updatedTags.contains(tag) {
            updatedTags.removeAll { $0 == tag }
        } else {
            updatedTags.append(tag)
        }

        setTags(updatedTags, for: profileID)
    }

    func moveSelectedProfileUp() {
        guard !isLocalOperationBlocked else { return }
        guard let selectedProfileID,
              let index = indexOfProfile(selectedProfileID),
              index > 0 else { return }

        profiles.swapAt(index, index - 1)
        persistProfiles()
    }

    func moveSelectedProfileDown() {
        guard !isLocalOperationBlocked else { return }
        guard let selectedProfileID,
              let index = indexOfProfile(selectedProfileID),
              index < profiles.count - 1 else { return }

        profiles.swapAt(index, index + 1)
        persistProfiles()
    }

    enum RefreshTrigger { case manual, automatic }

    func refreshAll(trigger: RefreshTrigger = .manual) async {
        guard !Task.isCancelled, !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        guard isRefreshing == false else { return }
        guard profiles.isEmpty == false else {
            statusMessage = "Add a profile, then sign in one by one."
            updateDashboardStatus()
            return
        }

        isRefreshing = true
        statusMessage = nil
        updateDashboardStatus()

        // Keep queued rows' previous state and message until their request starts.
        let profileIDs = profiles.map(\.id)
        profiles = profiles.map { $0.updating(isRefreshing: true) }
        let limit = trigger == .automatic ? min(3, maxConcurrentProfileRefreshes) : maxConcurrentProfileRefreshes
        await withTaskGroup(of: Void.self) { group in
            for (index, profileID) in profileIDs.enumerated() {
                if index >= limit { await group.next() }
                guard !Task.isCancelled, !isLocalOperationBlocked else {
                    // A backup may be cancelled while active requests finish.
                    // Clear only the rows we won't start, while we know which they are.
                    let queued = Set(profileIDs[index...])
                    profiles = profiles.map { queued.contains($0.id) ? $0.updating(isRefreshing: false) : $0 }
                    break
                }

                // Cancellation stops new work. Let each admitted refresh finish its
                // writes without turning a cancelled network request into a failure.
                let refresh = Task { await self.refreshProfile(id: profileID, isPartOfRefreshAll: true) }
                group.addTask { await refresh.value }
            }
        }

        isRefreshing = false
        statusMessage = makeGlobalStatusMessage()
        updateDashboardStatus()
    }

    func refreshProfile(id profileID: UUID) async {
        await refreshProfile(id: profileID, isPartOfRefreshAll: false)
    }

    func switchAndOpen(profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard switchingProfileIDs.isEmpty, let index = indexOfProfile(profileID),
              profiles[index].profile.provider == .codex else { return }
        let profile = profiles[index].profile
        switchingProfileIDs.insert(profileID)
        desktopSignInStatus = .init(profileID: profileID, message: "Switching and reopening ChatGPT / Codex…", tone: .info)
        defer { switchingProfileIDs.remove(profileID) }
        do {
            try await accountSwitchService.switchAndOpen(profile: profile)
            desktopSignInRepairProfileIDs.remove(profileID)
            desktopSignInStatus = .init(profileID: profileID, message: "Sign-in verified. Desktop app reopened.", tone: .success)
            statusMessage = "Switched to \(profile.displayLabel) and reopened ChatGPT / Codex."
        } catch {
            let message = desktopSignInMessage(error)
            if (error as? CodexSignInError)?.requiresNewSignIn == true
                || (error as? CodexSignInSwitchError)?.requiresNewSignIn == true {
                desktopSignInRepairProfileIDs.insert(profileID)
            }
            desktopSignInStatus = .init(profileID: profileID, message: message, tone: .critical)
            statusMessage = message
        }
    }

    func saveDesktopSignIn(profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard switchingProfileIDs.isEmpty, let index = indexOfProfile(profileID),
              profiles[index].profile.provider == .codex else { return }
        let profile = profiles[index].profile
        switchingProfileIDs.insert(profileID)
        desktopSignInStatus = .init(profileID: profileID, message: "Saving the current desktop sign-in…", tone: .info)
        defer { switchingProfileIDs.remove(profileID) }
        do {
            let identity = try await accountSwitchService.saveCurrent(for: profile)
            guard let currentIndex = indexOfProfile(profileID) else {
                throw CodexSignInError.concurrentChange
            }
            let previous = profiles[currentIndex]
            guard previous.profile.provider == profile.provider,
                  previous.profile.label == profile.label,
                  previous.profile.codexAccountKey == profile.codexAccountKey,
                  previous.profile.codexSignIn == profile.codexSignIn,
                  previous.profile.openCodeOpenAIAccount == profile.openCodeOpenAIAccount else {
                throw CodexSignInError.concurrentChange
            }
            var updated = previous.profile
            updated.codexSignIn = identity
            profiles[currentIndex] = previous.updating(profile: updated)
            guard persistProfiles() else {
                profiles[currentIndex] = previous
                throw CodexSignInError.storageFailed
            }
            desktopSignInStatus = .init(profileID: profileID, message: "Desktop sign-in saved.", tone: .success)
            desktopSignInRepairProfileIDs.remove(profileID)
        } catch {
            desktopSignInStatus = .init(profileID: profileID, message: desktopSignInMessage(error), tone: .critical)
        }
    }

    private func desktopSignInMessage(_ error: any Error) -> String {
        if let error = error as? CodexSignInError { return error.localizedDescription }
        if let error = error as? CodexSignInSwitchError { return error.localizedDescription }
        if error is CancellationError { return "The desktop sign-in action was cancelled." }
        return "The desktop sign-in could not be saved or switched. Try again."
    }

    func desktopSignInNeedsRepair(for profileID: UUID) -> Bool {
        desktopSignInRepairProfileIDs.contains(profileID)
    }

    var canRepairAppSignIns: Bool {
        !isLocalOperationBlocked && !isImportingCloudSession && appSignInRepairProgress == nil && openChamberCheckProgress == nil
            && switchingProfileIDs.isEmpty && openCodeSwitchingProfileIDs.isEmpty && chromeSignInProfileIDs.isEmpty
    }

    func repairBothSignIns(profileID: UUID) async {
        guard canRepairAppSignIns, let profile = profiles.first(where: { $0.id == profileID })?.profile,
              profile.provider == .codex else { return }
        repairExpectedProfile = profile
        repairedDestinations = []
        appSignInRepairStatus = nil
        desktopSignInStatus = nil; openChamberActionStatus = nil
        appSignInRepairProgress = .init(profileID: profileID, destination: .desktop, message: "Preparing sign-in repair…")
        activeDataOperations += 1
        let task = Task { [weak self, repairService] in
            guard let self else { return }
            await syncScheduler.pauseForManualOperation()
            do {
                // Existing browser work drains before the authorization window takes ownership.
                while activeDataOperations > 1 || isRefreshing {
                    try await Task.sleep(for: .milliseconds(50))
                }
                try Task.checkCancellation()
                try await repairService.repair(profile: profile, openURL: { [weak self] url in
                    guard let self else { throw CancellationError() }
                    try await self.openRepairAuthorization(url, profile: profile)
                }, progress: { [weak self] progress in
                    await self?.setRepairProgress(progress)
                }, completed: { [weak self] completion in
                    guard let self else { throw CancellationError() }
                    try await self.applyRepairCompletion(completion)
                }, isCurrent: { [weak self] in await self?.repairProfileIsCurrent() == true })
                appSignInRepairStatus = .init(profileID: profileID, message: "Both app sign-ins updated.", tone: .success)
            } catch {
                let message: String
                if error is CancellationError { message = "Repair cancelled." }
                else if let error = error as? AppSignInRepairError { message = error.localizedDescription }
                else if let error = error as? SelectorControlError { message = error.localizedDescription }
                else if let error = error as? CodexSignInError { message = error.localizedDescription }
                else if let error = error as? OpenCodeCredentialError { message = error.localizedDescription }
                else if let error = error as? OpenCodeOpenAIVerificationError { message = error.localizedDescription }
                else { message = "Repair could not finish. Try again." }
                let prefix = repairedDestinations.isEmpty ? "" : repairedDestinations.map(\.title).joined(separator: " and ") + " updated. "
                appSignInRepairStatus = .init(profileID: profileID, message: prefix + message,
                    tone: error is CancellationError ? .neutral : .warning)
            }
            await dataService.closeChromeSignIn(for: profile)
            appSignInRepairProgress = nil; repairExpectedProfile = nil; appSignInRepairTask = nil
            activeDataOperations -= 1
            syncScheduler.resumeAfterManualOperation()
        }
        appSignInRepairTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelAppSignInRepair() { appSignInRepairTask?.cancel() }

    private func openRepairAuthorization(_ url: URL, profile: PlusProfile) async throws {
        try Task.checkCancellation()
        guard repairProfileIsCurrent() else { throw AppSignInRepairError.changed }
        try await dataService.openAppAuthorization(url, for: profile)
    }

    private func setRepairProgress(_ progress: AppSignInRepairProgress) {
        appSignInRepairProgress = progress
    }

    private func repairProfileIsCurrent() -> Bool {
        guard let expected = repairExpectedProfile, let current = profiles.first(where: { $0.id == expected.id })?.profile else { return false }
        return current.provider == expected.provider && current.label == expected.label
            && current.codexSignIn == expected.codexSignIn && current.openCodeOpenAIAccount == expected.openCodeOpenAIAccount
    }

    private func applyRepairCompletion(_ completion: AppSignInRepairCompletion) throws {
        guard repairProfileIsCurrent(), let expected = repairExpectedProfile, let index = indexOfProfile(expected.id) else {
            throw AppSignInRepairError.changed
        }
        let previous = profiles[index]
        var updated = previous.profile
        switch completion.destination {
        case .desktop: updated.codexSignIn = completion.identity
        case .openChamber:
            let identity = OpenCodeOpenAIIdentity(accountID: completion.identity.accountID, userID: completion.identity.userID, email: completion.identity.email)
            updated.openCodeOpenAIAccount = identity
            updated.openChamberSignInCheck = .init(identityKey: identity.storageKey, outcome: .verified, checkedAt: .now)
        }
        profiles[index] = previous.updating(profile: updated)
        guard persistProfiles() else { profiles[index] = previous; throw AppSignInRepairError.storageFailed }
        repairExpectedProfile = updated
        repairedDestinations.append(completion.destination)
        switch completion.destination {
        case .desktop: desktopSignInRepairProfileIDs.remove(updated.id)
        case .openChamber:
            openChamberSignInRepairProfileIDs.remove(updated.id)
            openChamberUncheckedProfileIDs?.remove(updated.id)
            syncScheduler.clearSignInRepair(for: updated.id)
        }
    }

    func openChamberSignInNeedsRepair(for profileID: UUID) -> Bool {
        guard let profile = profiles.first(where: { $0.id == profileID })?.profile, profile.provider == .codex else { return false }
        return profile.currentOpenChamberSignInCheck?.outcome == .needsSignIn
            || openChamberSignInRepairProfileIDs.contains(profileID)
            || syncScheduler.signInRepairProfileIDs.contains(profileID)
    }

    var canCheckOpenChamberSignIns: Bool {
        !isLocalOperationBlocked && !isImportingCloudSession && appSignInRepairProgress == nil && openChamberCheckProgress == nil && openCodeSwitchingProfileIDs.isEmpty
            && profiles.contains { $0.profile.provider == .codex }
    }

    var openChamberSignInRepairCount: Int {
        profiles.filter { openChamberSignInNeedsRepair(for: $0.id) }.count
    }

    var openChamberSignInCheckMessage: String? {
        let count = openChamberSignInRepairCount
        if let progress = openChamberCheckProgress {
            return "Checking OpenChamber · \(progress.completed)/\(progress.total) · \(count) need sign-in"
        }
        let eligible = profiles.filter { $0.profile.provider == .codex }
        let hasEvidence = eligible.contains { $0.profile.currentOpenChamberSignInCheck != nil }
        guard hasEvidence || count > 0 || openChamberUncheckedProfileIDs != nil || openChamberCheckError != nil else { return nil }
        let unchecked = eligible.filter { snapshot in
            let outcome = snapshot.profile.currentOpenChamberSignInCheck?.outcome
            return openChamberUncheckedProfileIDs?.contains(snapshot.id) == true || outcome == nil || outcome == .unchecked
        }.count
        return "OpenChamber · \(count) need sign-in" + (unchecked > 0 ? " · \(unchecked) not checked" : "")
            + (openChamberCheckError.map { " · \($0)" } ?? "")
    }

    func checkAllOpenChamberSignIns() async {
        guard canCheckOpenChamberSignIns else { return }
        let input = profiles.map(\.profile).filter { $0.provider == .codex }
        openChamberCheckProgress = .init(completed: 0, total: input.count)
        openChamberUncheckedProfileIDs = Set(input.map(\.id))
        openChamberCheckError = nil
        activeDataOperations += 1
        let task = Task { [weak self, signInChecker] in
            guard let self else { return }
            await syncScheduler.pauseForManualOperation()
            defer {
                openChamberCheckProgress = nil
                activeDataOperations -= 1
                openChamberCheckTask = nil
                syncScheduler.resumeAfterManualOperation()
            }
            do {
                try Task.checkCancellation()
                try await signInChecker.check(profiles: input) { [weak self] update in
                    await self?.applySignInCheck(update)
                }
            } catch is CancellationError {
                // Keep completed results and show the remaining unchecked count.
            } catch {
                openChamberCheckError = (error as? SelectorControlError)?.localizedDescription
                    ?? (error as? OpenCodeOpenAIAuthError)?.localizedDescription
                    ?? (error as? OpenCodeCredentialError)?.localizedDescription
                    ?? "The OpenChamber sign-in check could not finish. Try again."
            }
        }
        openChamberCheckTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func cancelOpenChamberSignInCheck() { openChamberCheckTask?.cancel() }

    private func applySignInCheck(_ update: OpenChamberSignInCheckUpdate) {
        openChamberCheckProgress?.completed += 1
        guard let index = indexOfProfile(update.profileID), profiles[index].profile.provider == .codex,
              profiles[index].profile.openCodeOpenAIAccount?.storageKey == update.record.identityKey else { return }
        var profile = profiles[index].profile
        if update.record.outcome != .unchecked {
            openChamberUncheckedProfileIDs?.remove(profile.id)
            if update.record.outcome == .verified {
                openChamberSignInRepairProfileIDs.remove(profile.id)
                syncScheduler.clearSignInRepair(for: profile.id)
            } else { openChamberSignInRepairProfileIDs.insert(profile.id) }
        }
        // A network failure must not erase a previously confirmed rejection.
        if update.record.outcome != .unchecked || profile.currentOpenChamberSignInCheck?.outcome != .needsSignIn {
            profile.openChamberSignInCheck = update.record
            profiles[index] = profiles[index].updating(profile: profile)
            if !persistProfiles() { openChamberCheckError = "Check results could not be saved." }
        }
    }

    private func clearOpenChamberCheck(for profileID: UUID, verified: Bool) {
        guard let index = indexOfProfile(profileID) else { return }
        var profile = profiles[index].profile
        profile.openChamberSignInCheck = verified
            ? .init(identityKey: profile.openCodeOpenAIAccount?.storageKey, outcome: .verified, checkedAt: .now) : nil
        profiles[index] = profiles[index].updating(profile: profile)
        openChamberUncheckedProfileIDs?.remove(profileID)
        persistProfiles()
    }

    func saveOpenChamberAuth(profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil, openChamberCheckProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard openCodeSwitchingProfileIDs.isEmpty, let index = indexOfProfile(profileID),
              profiles[index].profile.provider == .codex else { return }
        let profile = profiles[index].profile
        openCodeSwitchingProfileIDs.insert(profileID)
        if openChamberSignInNeedsRepair(for: profileID) { openChamberSignInRepairProfileIDs.insert(profileID) }
        var saved = false
        openChamberActionStatus = .init(profileID: profileID, message: "Checking the local OpenChamber sign-in…", tone: .info)
        defer { openCodeSwitchingProfileIDs.remove(profileID); syncScheduler.resumeAfterManualOperation(repairedProfileID: saved ? profileID : nil) }
        await syncScheduler.pauseForManualOperation()
        do {
            let identity: OpenCodeOpenAIIdentity
            var labelWarning: String?
            do { identity = try await openCodeAuthService.saveCurrent(for: profile) }
            catch let error as OpenChamberLabelUpdateError {
                identity = error.savedIdentity
                labelWarning = error.localizedDescription
            }
            // Profile edits/removal can happen while the local backend is checked.
            guard let currentIndex = indexOfProfile(profileID),
                  profiles[currentIndex].profile.provider == profile.provider,
                  profiles[currentIndex].profile.label == profile.label,
                  profiles[currentIndex].profile.codexSignIn == profile.codexSignIn,
                  profiles[currentIndex].profile.codexAccountKey == profile.codexAccountKey,
                  profiles[currentIndex].profile.openCodeOpenAIAccount == profile.openCodeOpenAIAccount else {
                throw OpenCodeOpenAIAuthError.changedWhileReading
            }
            let previous = profiles[currentIndex]
            var updated = previous.profile
            updated.openCodeOpenAIAccount = identity
            updated.openChamberSignInCheck = nil
            profiles[currentIndex] = previous.updating(profile: updated)
            guard persistProfiles() else {
                profiles[currentIndex] = previous
                throw OpenCodeOpenAIAuthError.writeFailed
            }
            openChamberActionStatus = .init(profileID: profileID, message: labelWarning ?? "OpenChamber sign-in saved.",
                                            tone: labelWarning == nil ? .success : .warning)
            openChamberSignInRepairProfileIDs.remove(profileID)
            openChamberUncheckedProfileIDs?.remove(profileID)
            saved = true
        } catch {
            openChamberActionStatus = .init(profileID: profileID, message: error.localizedDescription, tone: .critical)
        }
    }

    func switchOpenChamberAuth(profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil, openChamberCheckProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard openCodeSwitchingProfileIDs.isEmpty, let index = indexOfProfile(profileID),
              profiles[index].profile.provider == .codex else { return }
        openCodeSwitchingProfileIDs.insert(profileID)
        let profile = profiles[index].profile
        if openChamberSignInNeedsRepair(for: profileID) { openChamberSignInRepairProfileIDs.insert(profileID) }
        var switched = false
        openChamberActionStatus = .init(profileID: profileID, message: "Switching and verifying OpenChamber OpenAI…", tone: .info)
        defer { openCodeSwitchingProfileIDs.remove(profileID); syncScheduler.resumeAfterManualOperation(repairedProfileID: switched ? profileID : nil) }
        await syncScheduler.pauseForManualOperation()
        do {
            try await openCodeAuthService.switchTo(profile: profile)
            openChamberSignInRepairProfileIDs.remove(profileID)
            clearOpenChamberCheck(for: profileID, verified: true)
            switched = true
            openChamberActionStatus = .init(profileID: profileID,
                message: "OpenChamber OpenAI switched and verified. Refresh OpenChamber’s Usage panel if it still shows an older result.", tone: .success)
        } catch {
            if (error as? OpenCodeOpenAIAuthError) == .profileCredentialMissing
                || (error as? OpenCodeOpenAISwitchError)?.requiresNewSignIn == true
                || (error as? OpenCodeOpenAIVerificationError) == .unauthorized
                || (error as? OpenCodeOpenAIVerificationError) == .reauthenticationRequired {
                openChamberSignInRepairProfileIDs.insert(profileID)
            }
            openChamberActionStatus = .init(profileID: profileID, message: error.localizedDescription, tone: .critical)
        }
    }

    func clearSession(for profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        selectorPublisher?.invalidate(profileID: profileID)

        do {
            try await dataService.clearSession(for: snapshot.profile)
            guard let currentIndex = indexOfProfile(profileID),
                  profiles[currentIndex].profile.provider == snapshot.profile.provider else { return }
            let current = profiles[currentIndex]
            var updatedProfile = current.profile
            updatedProfile.lastKnownState = .needsLogin
            profiles[currentIndex] = current.updating(
                profile: updatedProfile,
                state: .needsLogin,
                usage: .some(nil),
                statusMessage: .some(
                    "Open Chrome to sign in to \(snapshot.profile.provider.displayName) again."
                ),
                isRefreshing: false
            )
            chromeSignInProfileIDs.remove(profileID)
            persistProfiles()
            updateDashboardStatus()
        } catch {
            applyFailure(
                ChatGPTAPIError.map(error),
                to: profileID,
                preserveUsage: true
            )
        }
    }

    func removeProfile(id profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard !removingProfileIDs.contains(profileID), let index = indexOfProfile(profileID) else { return }
        removingProfileIDs.insert(profileID)
        defer { removingProfileIDs.remove(profileID) }
        let snapshot = profiles[index]
        selectorPublisher?.invalidate(profileID: profileID)

        do {
            try await dataService.removeProfileData(for: snapshot.profile)
            guard let currentIndex = indexOfProfile(profileID) else { return }
            let candidate = profiles.filter { $0.id != profileID }.enumerated().map { offset, snapshot in
                var profile = snapshot.profile; profile.sortOrder = offset
                return snapshot.updating(profile: profile)
            }
            do { try saveCatalog(candidate.map(\.profile) + inactiveProfiles, explicitDeletedIDs: [profileID]) }
            catch {
                updateCatalogConsumers(trusted: false)
                statusMessage = "The profile list could not be saved locally."
                return
            }
            profiles = candidate
            desktopSignInRepairProfileIDs.remove(profileID)
            openChamberSignInRepairProfileIDs.remove(profileID)
            updateCatalogConsumers(trusted: true)
            chromeSignInProfileIDs.remove(profileID)

            if selectedProfileID == profileID {
                selectedProfileID = profiles.indices.contains(currentIndex)
                    ? profiles[currentIndex].id
                    : profiles.last?.id
            }

            statusMessage = profiles.isEmpty ? "All profiles were removed." : nil
            updateDashboardStatus()
        } catch {
            applyFailure(
                ChatGPTAPIError.map(error),
                to: profileID,
                preserveUsage: true
            )
        }
    }

    func isChromeSignInOpen(for profileID: UUID) -> Bool {
        chromeSignInProfileIDs.contains(profileID)
    }

    func openChrome(for profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]

        if snapshot.state == .ready, snapshot.usage != nil {
            do {
                try await dataService.openChromeAccountPage(for: snapshot.profile)
            } catch {
                applyFailure(
                    ChatGPTAPIError.map(error),
                    to: profileID,
                    preserveUsage: true
                )
            }
            return
        }

        do {
            try await dataService.openChromeSignIn(for: snapshot.profile)
            chromeSignInProfileIDs.insert(profileID)
            if let refreshedIndex = indexOfProfile(profileID) {
                profiles[refreshedIndex] = profiles[refreshedIndex].updating(
                    statusMessage: .some(
                        "Sign in, then return here. Usage updates automatically."
                    ),
                    isRefreshing: false
                )
            }
            updateDashboardStatus()

            let didFinish = await dataService.waitForChromeSignInToFinish(
                for: snapshot.profile
            )
            guard didFinish, chromeSignInProfileIDs.contains(profileID) else {
                return
            }

            await syncChromeSession(for: profileID)
        } catch {
            applyFailure(
                ChatGPTAPIError.map(error),
                to: profileID,
                preserveUsage: true
            )
        }
    }

    func openChromePasskeySetup(for profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]

        do {
            try await dataService.openChromePasskeySetup(for: snapshot.profile)
            chromeSignInProfileIDs.insert(profileID)
            if let refreshedIndex = indexOfProfile(profileID) {
                profiles[refreshedIndex] = profiles[refreshedIndex].updating(
                    statusMessage: .some(Self.touchIDPasskeyHelpMessage),
                    isRefreshing: false
                )
            }
            updateDashboardStatus()
        } catch {
            applyFailure(
                ChatGPTAPIError.map(error),
                to: profileID,
                preserveUsage: true
            )
        }
    }

    func syncChromeSession(for profileID: UUID) async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        markRefreshStarted(for: profileID)

        do {
            try await dataService.syncChromeSession(for: snapshot.profile)
            chromeSignInProfileIDs.remove(profileID)
            await refreshProfile(id: profileID)
        } catch {
            let mappedError = ChatGPTAPIError.map(error)
            if mappedError == .unauthorized {
                markChromeSignInNeedsMoreTime(profileID: profileID)
                return
            }

            applyFailure(mappedError, to: profileID, preserveUsage: true)
        }
    }

    func closeChromeSignIn(for profileID: UUID) async {
        guard !isTransferring, !isImportingCloudSession, appSignInRepairProgress == nil else { return }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        await dataService.closeChromeSignIn(for: snapshot.profile)
        chromeSignInProfileIDs.remove(profileID)

        if let refreshedIndex = indexOfProfile(profileID) {
            profiles[refreshedIndex] = profiles[refreshedIndex].updating(
                statusMessage: .some("Chrome sign-in was cancelled."),
                isRefreshing: false
            )
        }
        updateDashboardStatus()
    }

    private func refreshProfile(id profileID: UUID, isPartOfRefreshAll: Bool) async {
        // Repair waits for Refresh all to finish, including its queued profiles.
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil || isPartOfRefreshAll else {
            // The transfer can start between scheduling a row and running its task.
            if isPartOfRefreshAll, let index = indexOfProfile(profileID) {
                profiles[index] = profiles[index].updating(isRefreshing: false)
            }
            return
        }
        activeDataOperations += 1
        defer { activeDataOperations -= 1 }
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        markRefreshStarted(for: profileID)

        do {
            let ticket = await selectorPublisher?.beginRefresh(profileID: profileID)
            let result = try await dataService.refreshProfile(snapshot.profile)
            if let ticket { await selectorPublisher?.completeRefresh(ticket: ticket, observation: result.selectorObservation) }
            guard let currentIndex = indexOfProfile(profileID) else { return }
            let current = profiles[currentIndex]
            var updatedProfile = current.profile
            updatedProfile.detectedNote = result.detectedNote
            if case let .value(expiresAt) = result.expiryRefresh {
                updatedProfile.expiresAt = expiresAt
            }
            updatedProfile.lastRefreshAt = result.usage.fetchedAt
            updatedProfile.lastKnownState = .active

            profiles[currentIndex] = current.updating(
                profile: updatedProfile,
                state: .ready,
                usage: .some(result.usage),
                statusMessage: .some(nil),
                isRefreshing: false
            )
            persistProfiles()
        } catch {
            let mappedError = ChatGPTAPIError.map(error)
            let preserveUsage = mappedError != .unauthorized
            applyFailure(mappedError, to: profileID, preserveUsage: preserveUsage)
        }

        if !isPartOfRefreshAll {
            statusMessage = makeGlobalStatusMessage()
            updateDashboardStatus()
        }
    }

    private func loadStoredProfiles(origin: CloudCatalogCommit.Origin = .migration) {
        let previousCommitted = lastCommittedProfiles
        for profile in profiles { selectorPublisher?.invalidate(profileID: profile.id) }
        openChamberUncheckedProfileIDs = nil
        openChamberCheckError = nil
        desktopSignInRepairProfileIDs.removeAll()
        openChamberSignInRepairProfileIDs.removeAll()
        syncScheduler.resetSignInRepairState()
        desktopSignInStatus = nil
        openChamberActionStatus = nil
        let storedProfiles: [PlusProfile]
        var repairMessage: String?
        var trusted = false

        do {
            let loadResult = try catalogStore.loadProfilesWithReport()
            inactiveProfiles = loadResult.profiles.filter { $0.provider != .codex }
            let activeProfiles = loadResult.profiles.filter { $0.provider == .codex }
            trusted = loadResult.sourceExists
            let pendingRestore = FileManager.default.fileExists(atPath: catalogStore.directory.appendingPathComponent(BackupService.receiptName).path)
            let migration = pendingRestore ? (activeProfiles, changed: false) : accountSwitchService.migrate(activeProfiles)
            storedProfiles = migration.0
            if migration.changed {
                do {
                    try saveCatalog(storedProfiles + inactiveProfiles, origin: origin)
                    repairMessage = "Imported saved desktop sign-ins."
                } catch {
                    trusted = false
                    repairMessage = "Desktop sign-ins were imported, but the profile links could not be saved."
                }
            }

            if loadResult.removedDuplicateCount > 0 {
                do {
                    try saveCatalog(storedProfiles + inactiveProfiles, origin: origin)
                    repairMessage = loadResult.removedDuplicateCount == 1
                        ? "Fixed 1 duplicate saved profile."
                        : "Fixed \(loadResult.removedDuplicateCount) duplicate saved profiles."
                } catch {
                    trusted = false
                    repairMessage = "A duplicate profile was hidden, but the saved list could not be repaired."
                }
            }
        } catch {
            storedProfiles = []
            statusMessage = "The saved profile list could not be read. Starting with an empty list."
        }

        profiles = storedProfiles.map { profile in
            PlusProfileSnapshot(
                profile: profile,
                state: initialState(for: profile),
                usage: nil,
                statusMessage: initialMessage(for: profile),
                isRefreshing: false
            )
        }
        selectedProfileID = profiles.first?.id
        if trusted {
            let committed = ProfileCatalogStore.normalizedProfiles(storedProfiles + inactiveProfiles)
            if origin == .restore, catalogCommitSequence < UInt64.max {
                emitCatalogCommit(before: previousCommitted ?? [], after: committed, explicitDeletedIDs: [],
                                  origin: .restore, trustedPreimage: previousCommitted != nil)
            }
            lastCommittedProfiles = committed
        } else {
            lastCommittedProfiles = nil
        }
        updateCatalogConsumers(trusted: trusted)
        statusMessage = repairMessage ?? statusMessage
        updateDashboardStatus()
    }

    func syncOpenChamberNow() async {
        guard !isLocalOperationBlocked, !isImportingCloudSession, appSignInRepairProgress == nil,
              openChamberCheckProgress == nil, openCodeSwitchingProfileIDs.isEmpty else { return }
        await syncScheduler.syncNow(userInitiated: true)
    }

    private func initialState(for profile: PlusProfile) -> PlusProfileState {
        switch profile.lastKnownState {
        case .unknown, .active:
            return .idle
        case .needsLogin:
            return .needsLogin
        case .failed:
            return .failed
        }
    }

    private func initialMessage(for profile: PlusProfile) -> String? {
        switch profile.lastKnownState {
        case .unknown:
            return "Refresh to load live usage for this account."
        case .active:
            return "Live usage will refresh automatically."
        case .needsLogin:
            return "Open Chrome to sign in to \(profile.provider.displayName) again."
        case .failed:
            return "Refresh this profile to retry the last failed request."
        }
    }

    private func markRefreshStarted(for profileID: UUID) {
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        profiles[index] = snapshot.updating(
            state: snapshot.usage == nil ? .loading : snapshot.state,
            statusMessage: .some(nil),
            isRefreshing: true
        )
    }

    private func applyFailure(
        _ error: ChatGPTAPIError,
        to profileID: UUID,
        preserveUsage: Bool
    ) {
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        var updatedProfile = snapshot.profile

        switch error {
        case .unauthorized:
            updatedProfile.lastKnownState = .needsLogin
            profiles[index] = snapshot.updating(
                profile: updatedProfile,
                state: .needsLogin,
                usage: preserveUsage ? nil : .some(nil),
                statusMessage: .some(
                    "Open Chrome to sign in to \(snapshot.profile.provider.displayName) again."
                ),
                isRefreshing: false
            )
        default:
            updatedProfile.lastKnownState = .failed
            profiles[index] = snapshot.updating(
                profile: updatedProfile,
                state: .failed,
                usage: preserveUsage ? nil : .some(nil),
                statusMessage: .some(error.errorDescription ?? "This profile could not be refreshed."),
                isRefreshing: false
            )
        }

        persistProfiles()
        updateDashboardStatus()
    }

    private func markChromeSignInNeedsMoreTime(profileID: UUID) {
        guard let index = indexOfProfile(profileID) else { return }
        let snapshot = profiles[index]
        var updatedProfile = snapshot.profile
        updatedProfile.lastKnownState = .needsLogin
        profiles[index] = snapshot.updating(
            profile: updatedProfile,
            state: .needsLogin,
            usage: .some(nil),
            statusMessage: .some(
                "\(snapshot.profile.provider.displayName) session was not ready. "
                    + "Stay signed in, then sync again."
            ),
            isRefreshing: false
        )
        persistProfiles()
        updateDashboardStatus()
    }

    private func updateDashboardStatus() {
        if profiles.isEmpty {
            dashboardStatus = .empty
            return
        }

        let stateCounts = profileStateCounts

        if isRefreshing && stateCounts.ready == 0 {
            dashboardStatus = .refreshing
            return
        }

        if stateCounts.ready == profiles.count {
            dashboardStatus = .ready
            return
        }

        if stateCounts.ready == 0 && stateCounts.needsLogin == profiles.count {
            dashboardStatus = .needsLogin
            return
        }

        if stateCounts.ready == 0 && stateCounts.failed > 0 {
            dashboardStatus = .failed
            return
        }

        if stateCounts.hasKnownState {
            dashboardStatus = .mixedAttention
            return
        }

        dashboardStatus = .refreshing
    }

    private func makeGlobalStatusMessage() -> String? {
        if profiles.isEmpty {
            return "Add a profile, then sign in one by one."
        }

        let stateCounts = profileStateCounts
        let loginCount = stateCounts.needsLogin
        let failureCount = stateCounts.failed

        if loginCount == 0 && failureCount == 0 {
            return nil
        }

        var parts: [String] = []
        if loginCount > 0 {
            parts.append(loginCount == 1 ? "1 profile needs login" : "\(loginCount) profiles need login")
        }
        if failureCount > 0 {
            parts.append(failureCount == 1 ? "1 profile failed to refresh" : "\(failureCount) profiles failed to refresh")
        }

        return parts.joined(separator: " · ")
    }

    private func mostUrgentHealthyProfile() -> PlusProfileSnapshot? {
        profiles.lazy
            .filter { $0.state == .ready && $0.usage != nil }
            .min { lhs, rhs in
                let lhsRemaining = lhs.usage?.fiveHourRemainingPercent ?? 101
                let rhsRemaining = rhs.usage?.fiveHourRemainingPercent ?? 101

                if lhsRemaining == rhsRemaining {
                    let lhsReset = lhs.usage?.primaryWindow.resetAt ?? .distantFuture
                    let rhsReset = rhs.usage?.primaryWindow.resetAt ?? .distantFuture

                    if lhsReset == rhsReset {
                        return lhs.label.localizedStandardCompare(rhs.label) == .orderedAscending
                    }

                    return lhsReset < rhsReset
                }

                return lhsRemaining < rhsRemaining
            }
    }

    private var profileStateCounts: ProfileStateCounts {
        profiles.reduce(into: ProfileStateCounts()) { counts, snapshot in
            if snapshot.state == .ready, snapshot.usage != nil {
                counts.ready += 1
            } else if snapshot.state == .needsLogin {
                counts.needsLogin += 1
            } else if snapshot.state == .failed {
                counts.failed += 1
            }
        }
    }

    private func indexOfProfile(_ profileID: UUID) -> Int? {
        profiles.firstIndex(where: { $0.id == profileID })
    }

    @discardableResult
    private func persistProfiles() -> Bool {
        var seenProfileIDs: Set<UUID> = []
        let uniqueProfiles = profiles.filter { snapshot in
            seenProfileIDs.insert(snapshot.id).inserted
        }

        profiles = uniqueProfiles.enumerated().map { index, snapshot in
            var updatedProfile = snapshot.profile
            updatedProfile.sortOrder = index
            return snapshot.updating(profile: updatedProfile)
        }

        do {
            try saveCatalog(storedProfiles)
            updateCatalogConsumers(trusted: true)
            return true
        } catch {
            updateCatalogConsumers(trusted: false)
            statusMessage = "The profile list could not be saved locally."
            return false
        }
    }

    private func updateCatalogConsumers(trusted: Bool) {
        selectorCatalogTrusted = trusted
        do {
            syncScheduler.update(profiles: profiles.map(\.profile), trusted: trusted,
                                 nativeSelectionProtection: try catalogStore.nativeSelectionProtection())
        } catch { syncScheduler.update(profiles: profiles.map(\.profile), trusted: false) }
        selectorPublisher?.update(profiles: profiles, observations: [:], trusted: trusted)
    }

    /// Fresh disk truth, including inactive providers. An absent or unreadable file
    /// never stands in for an empty catalog at the cloud reconciliation boundary.
    func cloudCatalogRead() -> CloudCatalogRead {
        do {
            let result = try catalogStore.loadProfilesWithReport()
            guard result.sourceExists else { return .missing }
            return .trusted(.init(profiles: result.profiles.map {
                .init(id: $0.id, createdAt: $0.createdAt, values: CloudProfileProjection.values(from: $0))
            }))
        } catch { return .unreadable }
    }

    /// All controller writes converge here. The sink must enqueue synchronously;
    /// it must not apply remote changes reentrantly from this post-commit callback.
    private func saveCatalog(_ rows: [PlusProfile], origin: CloudCatalogCommit.Origin = .local,
                             explicitDeletedIDs: Set<UUID> = []) throws {
        try cloudCatalogWriteAdmission?()
        guard catalogCommitSequence < UInt64.max else { throw CloudJournalError.invalidState }
        let previous = try catalogStore.loadProfilesWithReport()
        let committed = ProfileCatalogStore.normalizedProfiles(rows)
        if origin == .local, !explicitDeletedIDs.isEmpty {
            try catalogStore.updateNativeProtection(explicitlyRemoved: previous.profiles.filter { explicitDeletedIDs.contains($0.id) }.compactMap(\.openCodeOpenAIAccount))
        }
        try catalogStore.saveProfiles(committed)
        let deleted = previous.sourceExists
            ? explicitDeletedIDs.intersection(Set(previous.profiles.map(\.id))).subtracting(Set(committed.map(\.id))) : []
        emitCatalogCommit(before: previous.profiles, after: committed, explicitDeletedIDs: deleted,
                          origin: origin, trustedPreimage: previous.sourceExists)
    }

    private func emitCatalogCommit(before: [PlusProfile], after: [PlusProfile], explicitDeletedIDs: Set<UUID>,
                                   origin: CloudCatalogCommit.Origin, trustedPreimage: Bool) {
        catalogCommitSequence += 1
        lastCommittedProfiles = after
        onCatalogCommit?(.init(before: before, after: after, explicitDeletedIDs: explicitDeletedIDs,
                              sequence: catalogCommitSequence, origin: origin, trustedPreimage: trustedPreimage))
    }
}
