import Foundation
import Testing
@testable import CodexPlusBar

struct PlusProfileModelsTests {
    @Test
    func profileTagsNormalizeToDisplayOrderWithoutDuplicates() {
        let tags = PlusProfile.normalizedTags([.pending, .active, .needAction, .active])

        #expect(tags == [.active, .needAction, .pending])
        #expect(tags.map(\.rawValue) == ["active", "need_action", "pending"])
        #expect(tags.map(\.displayName) == ["Active", "Need action", "Pending"])
        #expect(PlusProfileTag.active.statusTone == .success)
        #expect(PlusProfileTag.needAction.statusTone == .critical)
        #expect(PlusProfileTag.pending.statusTone == .info)
        #expect(PlusProfileTag.active.profileTagTone == .active)
        #expect(PlusProfileTag.needAction.profileTagTone == .needAction)
        #expect(PlusProfileTag.pending.profileTagTone == .pending)
        #expect(PlusProfileTag.needAction.systemImage == "exclamationmark.triangle")
        #expect(PlusProfileTag.active.systemImage != PlusProfileTag.pending.systemImage)
    }

    @Test
    func profileTagCountsSummarizeStatusBuckets() {
        let active = sampleSnapshot(tags: [.active])
        let action = sampleSnapshot(tags: [.needAction, .pending])
        let pending = sampleSnapshot(tags: [.pending])
        let untagged = sampleSnapshot(tags: [])

        let counts = ProfileFilterCounts(snapshots: [active, action, pending, untagged])

        #expect(counts.active == 1)
        #expect(counts.needAction == 1)
        #expect(counts.pending == 2)
        #expect(counts.count(for: .needAction) == 1)
    }

    @Test
    func profileFilterCanToggleCodexSelection() {
        let codex = sampleSnapshot(tags: [], provider: .codex)
        #expect(ProfileFilter(provider: .codex).apply(to: [codex]).map(\.id) == [codex.id])

        var filter = ProfileFilter()
        filter.toggle(.codex)
        #expect(filter.selectedProvider == .codex)
        #expect(filter.isEmpty == false)
        filter.toggle(.codex)
        #expect(filter.selectedProvider == nil)
        #expect(filter.isEmpty)
    }

    @Test
    func profileProviderCountsSummarizeCodexProfiles() {
        let counts = ProfileFilterCounts(snapshots: [
            sampleSnapshot(tags: [], provider: .codex),
            sampleSnapshot(tags: [], provider: .codex),
            sampleSnapshot(tags: [], provider: ProfileProvider(rawValue: "unsupported")),
        ])

        #expect(counts.codex == 2)
        #expect(counts.count(for: .codex) == 2)
    }

    @Test
    func compactTagSummaryUsesPriorityTagAndOverflowCount() {
        let summary = ProfileTagSummary(tags: [.active, .pending, .needAction])

        #expect(summary.primaryTag == .needAction)
        #expect(summary.overflowCount == 2)
        #expect(summary.accessibilityValue == "Need action, Active, Pending")
    }

    @Test
    func compactTagSummaryCollapsesWhenTagsAreEmpty() {
        let summary = ProfileTagSummary(tags: [])

        #expect(summary.primaryTag == nil)
        #expect(summary.overflowCount == 0)
        #expect(summary.accessibilityValue == "No tags")
    }

    @Test
    func profileDecoderDefaultsMissingTagsToEmpty() throws {
        let json = """
        {
          "id" : "4D3DD8D1-7408-4B71-A72D-4ED8CB2616EB",
          "label" : "legacy@example.com",
          "emailLink" : null,
          "detectedNote" : null,
          "expiresAt" : null,
          "webDataStoreID" : "CC19D410-7A2C-4D41-967A-97FCA178D0F2",
          "sortOrder" : 0,
          "createdAt" : 777600000,
          "lastRefreshAt" : null,
          "lastKnownState" : "unknown"
        }
        """

        let profile = try JSONDecoder().decode(PlusProfile.self, from: try #require(json.data(using: .utf8)))

        #expect(profile.tags == [])
        #expect(profile.password == nil)
        #expect(profile.twoFactorCode == nil)
        #expect(profile.phoneNumber == nil)
        #expect(profile.notes == nil)
        #expect(profile.provider == .codex)
    }

    @Test
    func profileProviderRoundTripsCodexAndOnlyOffersCodex() throws {
        let profile = sampleProfile(emailLink: nil)

        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(PlusProfile.self, from: data)

        #expect(decoded.provider == .codex)
        #expect(ProfileProvider.allCases.map(\.displayName) == ["Codex"])
    }

    @Test
    func profileDecoderNormalizesStoredTagsAndSkipsUnknownValues() throws {
        let json = """
        {
          "id" : "4D3DD8D1-7408-4B71-A72D-4ED8CB2616EB",
          "label" : "tagged@example.com",
          "emailLink" : null,
          "detectedNote" : null,
          "expiresAt" : null,
          "webDataStoreID" : "CC19D410-7A2C-4D41-967A-97FCA178D0F2",
          "sortOrder" : 0,
          "createdAt" : 777600000,
          "lastRefreshAt" : null,
          "lastKnownState" : "unknown",
          "tags" : ["pending", "active", "future_tag", "active", "need_action"]
        }
        """

        let profile = try JSONDecoder().decode(PlusProfile.self, from: try #require(json.data(using: .utf8)))

        #expect(profile.tags == [.active, .needAction, .pending])
    }

    @Test
    func resolvedEmailLinkURLReturnsExistingSchemeURL() {
        let profile = sampleProfile(emailLink: "mailto:test@example.com")

        #expect(profile.normalizedEmailLink == "mailto:test@example.com")
        #expect(profile.resolvedEmailLinkURL?.absoluteString == "mailto:test@example.com")
    }

    @Test
    func resolvedEmailLinkURLAddsHTTPSWhenSchemeIsMissing() {
        let profile = sampleProfile(emailLink: "mail.google.com/mail/u/0/#inbox")

        #expect(profile.normalizedEmailLink == "mail.google.com/mail/u/0/#inbox")
        #expect(profile.resolvedEmailLinkURL?.absoluteString == "https://mail.google.com/mail/u/0/#inbox")
    }

    @Test
    func resolvedEmailLinkURLReturnsNilForBlankOrInvalidInput() {
        #expect(sampleProfile(emailLink: "   ").normalizedEmailLink == nil)
        #expect(sampleProfile(emailLink: "   ").resolvedEmailLinkURL == nil)
        #expect(sampleProfile(emailLink: "https:///").resolvedEmailLinkURL == nil)
    }

    @Test
    func bulkProfileImportParsesPipeSeparatedRowsAndSkipsBlankLines() throws {
        let preview = BulkProfileImporter.preview(
            from: """

            denture-soggier.7q+28mxc@icloud.com|KSEt7!LpF7&c|Y2GWFRZO6MYAX7M6DMVVUNTKDF47T5YP

            62-turtle-hibachi+dzfobh@icloud.com | 8jub31^kHeuB | XHIONYU4LL74C2F5PBHR6YD5DF7ZF3BD
            swipes.risings-9o+fa7yn@icloud.com|5^VAP%%WnjaO|4H6EJROBQMAE6TIKBL3IUW4ZKIGR2QIZ
            """
        )

        #expect(preview.issues == [])
        #expect(preview.canSubmit)
        #expect(preview.countText == "3 profiles ready")
        #expect(preview.entries.map(\.email) == [
            "denture-soggier.7q+28mxc@icloud.com",
            "62-turtle-hibachi+dzfobh@icloud.com",
            "swipes.risings-9o+fa7yn@icloud.com",
        ])
        let second = try #require(preview.entries.dropFirst().first)
        #expect(second.password == "8jub31^kHeuB")
        #expect(second.twoFactorCode == "XHIONYU4LL74C2F5PBHR6YD5DF7ZF3BD")
    }

    @Test
    func bulkProfileImportRemovesOnlyRealNumberedListMarkers() {
        let preview = BulkProfileImporter.preview(
            from: """
            1. 67_asylums_ringing+sample@icloud.com|password-one|SECRETONE
            2. normal-profile@icloud.com|password-two|SECRETTWO
              3. 9lives-profile@icloud.com|password-three|SECRETTHREE
            4.profile-starts-with-a-number@icloud.com|password-four|SECRETFOUR
            55profile-starts-with-digits@icloud.com|password-five|SECRETFIVE
            """
        )

        #expect(preview.issues == [])
        #expect(preview.canSubmit)
        #expect(preview.entries.map(\.email) == [
            "67_asylums_ringing+sample@icloud.com",
            "normal-profile@icloud.com",
            "9lives-profile@icloud.com",
            "4.profile-starts-with-a-number@icloud.com",
            "55profile-starts-with-digits@icloud.com",
        ])
    }

    @Test(arguments: [
        "not a link", "mail.example.com", "file:///tmp/inbox", "https:///", "https://%20",
        "https://mail.example.com/%zz", "http://mail.example.com:99999",
        "https://mail.example.com%2Finbox", "https://mail.example.com%3A443",
        "https://[bad]/inbox", "https://mail.example.com:4444444444444444444444444444/",
        "https://trusted.example@other.example/",
    ])
    func bulkProfileImportFlagsInvalidEmailLinkOnItsOwnLine(link: String) {
        let preview = BulkProfileImporter.preview(from: """
        alpha@example.com|password|SECRET

        beta@example.com|password|SECRET|\(link)
        gamma@example.com|password|SECRET|https://mail.example.com/inbox
        """)

        #expect(preview.canSubmit == false)
        #expect(preview.issues == [
            BulkProfileImportIssue(lineNumber: 3, message: "Use an HTTP or HTTPS email link"),
        ])
        #expect(preview.entries.map(\.email) == ["alpha@example.com", "gamma@example.com"])
    }

    @Test
    func bulkProfileImportAllowsEncodedQueryValuesAndIPv6Hosts() throws {
        let link = "https://[::1]:8443/inbox?folder=team%2Finbox&email=me%40example.com"
        let preview = BulkProfileImporter.preview(from: "me@example.com|password|SECRET|\(link)")

        try #require(preview.canSubmit)
        #expect(preview.entries.first?.emailLink == link)
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func bulkProfileImportParsesNumberedThreeLineBlocks(lineEnding: String) {
        let text = """

        1. alpha@example.com
        first-password
        FIRSTSECRET

          2. 67_beta@example.com
        second-password
        SECONDSECRET


        3. 4.gamma@example.com
        third-password
        THIRDSECRET

        """.replacingOccurrences(of: "\n", with: lineEnding)

        let preview = BulkProfileImporter.preview(from: text)

        #expect(preview.issues.isEmpty)
        #expect(preview.canSubmit)
        #expect(preview.entries == [
            BulkProfileImportEntry(email: "alpha@example.com", password: "first-password", twoFactorCode: "FIRSTSECRET"),
            BulkProfileImportEntry(email: "67_beta@example.com", password: "second-password", twoFactorCode: "SECONDSECRET"),
            BulkProfileImportEntry(email: "4.gamma@example.com", password: "third-password", twoFactorCode: "THIRDSECRET"),
        ])
    }

    @Test
    func bulkProfileImportKeepsMultilineCredentialsLiteralAlongsidePipeRows() {
        let preview = BulkProfileImporter.preview(
            from: """
            pipe@example.com|pipe-password|PIPESECRET
            4.name@example.com
            12. password|with|pipes
            SECRETONE

            2. other@example.com
            password@example.com
            SECRETTWO
            last@example.com|last-password|LASTSECRET
            """
        )

        #expect(preview.issues.isEmpty)
        #expect(preview.canSubmit)
        #expect(preview.entries == [
            BulkProfileImportEntry(email: "pipe@example.com", password: "pipe-password", twoFactorCode: "PIPESECRET"),
            BulkProfileImportEntry(email: "4.name@example.com", password: "12. password|with|pipes", twoFactorCode: "SECRETONE"),
            BulkProfileImportEntry(email: "other@example.com", password: "password@example.com", twoFactorCode: "SECRETTWO"),
            BulkProfileImportEntry(email: "last@example.com", password: "last-password", twoFactorCode: "LASTSECRET"),
        ])
    }

    @Test(arguments: [
        "1. first@example.com\nnext@example.com|next-password|NEXTSECRET",
        "1. first@example.com\nfirst-password\nnext@example.com|next-password|NEXTSECRET",
    ])
    func bulkProfileImportDoesNotConsumeFollowingPipeRowWhenBlockIsIncomplete(text: String) {
        let preview = BulkProfileImporter.preview(from: text)

        #expect(preview.canSubmit == false)
        #expect(preview.issues.map(\.lineNumber) == [1])
        #expect(preview.entries == [
            BulkProfileImportEntry(email: "next@example.com", password: "next-password", twoFactorCode: "NEXTSECRET"),
        ])
    }

    @Test
    func bulkProfileImportRejectsAmbiguousNumberedEmailCredentials() {
        let preview = BulkProfileImporter.preview(
            from: """
            1. owner@example.com
            2. user@example.com
            2FASECRET
            """
        )

        #expect(preview.canSubmit == false)
        #expect(preview.entries.isEmpty)
        #expect(preview.issues.map(\.lineNumber) == [1, 2])
    }

    @Test
    func bulkProfileImportPreservesWhitespaceInMultilineCredentials() {
        let preview = BulkProfileImporter.preview(
            from: "1. owner@example.com\n password with spaces \n 2FASECRET "
        )

        #expect(preview.canSubmit)
        #expect(preview.entries == [
            BulkProfileImportEntry(
                email: "owner@example.com",
                password: " password with spaces ",
                twoFactorCode: " 2FASECRET "
            ),
        ])
    }

    @Test(arguments: [
        "1. incomplete@example.com",
        "1. incomplete@example.com\npassword",
        "1. incomplete@example.com\n\nSECRET",
        "1. incomplete@example.com\npassword\n\n2. next@example.com\nnext-password\nNEXTSECRET",
        "1. incomplete@example.com\npassword\n2. next@example.com\nnext-password\nNEXTSECRET",
    ])
    func bulkProfileImportRejectsIncompleteBlocks(text: String) {
        let preview = BulkProfileImporter.preview(from: text)

        #expect(preview.canSubmit == false)
        #expect(preview.issues.first?.lineNumber == 1)
        #expect(preview.entries.contains { $0.email == "incomplete@example.com" } == false)
    }

    @Test(arguments: ["\n", "\r\n"])
    func bulkProfileImportReportsOriginalLineNumbersForInvalidBlocks(lineEnding: String) {
        let text = """
        1. valid@example.com
        password
        SECRET

        2. not-an-email
        password
        SECRET

        3. incomplete@example.com
        password
        """.replacingOccurrences(of: "\n", with: lineEnding)

        let preview = BulkProfileImporter.preview(from: text)

        #expect(preview.canSubmit == false)
        #expect(preview.entries.map(\.email) == ["valid@example.com"])
        #expect(preview.issues.map(\.lineNumber) == [5, 9])
    }

    @Test
    func bulkProfileImportReportsLineIssuesBeforeImport() {
        let preview = BulkProfileImporter.preview(
            from: """
            valid@example.com|password|JBSWY3DPEHPK3PXP
            missing-pipes@example.com password JBSWY3DPEHPK3PXP
            |blank-email|JBSWY3DPEHPK3PXP
            empty-code@example.com|password|
            extra@example.com|password|SECRET|https://mail.example.com|extra
            """
        )

        #expect(preview.entries.map(\.email) == ["valid@example.com"])
        #expect(preview.canSubmit == false)
        #expect(preview.countText == "1 profile ready")
        #expect(preview.issues.map(\.lineNumber) == [2, 3, 4, 5])
        #expect(preview.issues.map(\.message) == [
            "Use email|password|2FA[|email link] or three lines: email, password, 2FA",
            "Email is empty",
            "2FA code is empty",
            "Use email|password|2FA[|email link] or three lines: email, password, 2FA",
        ])
        #expect(preview.issueSummary == "Fix lines 2, 3, 4, 5")
    }

    @Test
    func detailsDraftPreservesPrivateTextAndNormalizesOptionalValues() {
        let updated = PlusProfileDetailsDraft(
            label: "owner@example.com",
            emailLink: "  mail.example.com  ",
            password: " pass with spaces ",
            twoFactorCode: " JBSW Y3DP ",
            phoneNumber: "  +62 812 3456  ",
            notes: "  Temporary account  "
        ).applying(to: sampleProfile(emailLink: nil))

        #expect(updated.label == "owner@example.com")
        #expect(updated.emailLink == "mail.example.com")
        #expect(updated.password == " pass with spaces ")
        #expect(updated.twoFactorCode == " JBSW Y3DP ")
        #expect(updated.phoneNumber == "+62 812 3456")
        #expect(updated.notes == "Temporary account")
    }

    @Test
    func detailsDraftNormalizesWhitespaceOnlyOptionalValuesToNil() {
        let updated = PlusProfileDetailsDraft(
            label: "owner@example.com",
            emailLink: " ",
            password: "\n",
            twoFactorCode: "\t",
            phoneNumber: "  ",
            notes: "\n "
        ).applying(to: sampleProfile(emailLink: "https://mail.example.com"))

        #expect(updated.emailLink == nil)
        #expect(updated.password == nil)
        #expect(updated.twoFactorCode == nil)
        #expect(updated.phoneNumber == nil)
        #expect(updated.notes == nil)
    }

    @Test
    func usageSummaryIncludesBothWindowsWithFullPercentAndResetText() {
        let referenceDate = Date(timeIntervalSince1970: 1_776_000_000)
        let summary = sampleUsage(referenceDate: referenceDate).usageSummary(referenceDate: referenceDate)

        #expect(summary.primary.shortTitle == "5H")
        #expect(summary.primary.valueText == "78%")
        #expect(summary.primary.resetText == "4h 59m")
        #expect(summary.secondary.shortTitle == "7D")
        #expect(summary.secondary.valueText == "62%")
        #expect(summary.secondary.resetText == "4d 23h")
        #expect(summary.accessibilityValue == "5H 78%, resets in 4h 59m. 7D 62%, resets in 4d 23h.")
    }

    @Test
    func usageSummaryKeepsSevenDayPlaceholderWhenWindowIsUnavailable() {
        let referenceDate = Date(timeIntervalSince1970: 1_776_000_000)
        let usage = PlusProfileUsage(
            accountID: "acct_alpha",
            planType: "chatgpt_plus",
            primaryWindow: WorkspaceLimitWindow(
                usedPercent: 22,
                resetAt: referenceDate.addingTimeInterval(17_940)
            ),
            secondaryWindow: nil,
            fetchedAt: referenceDate
        )

        let summary = usage.usageSummary(referenceDate: referenceDate)

        #expect(summary.secondary.shortTitle == "7D")
        #expect(summary.secondary.valueText == "—")
        #expect(summary.secondary.resetText == "Unavailable")
        #expect(summary.accessibilityValue == "5H 78%, resets in 4h 59m. 7D unavailable.")
    }
}

private func sampleSnapshot(
    tags: [PlusProfileTag],
    provider: ProfileProvider = .codex
) -> PlusProfileSnapshot {
    PlusProfileSnapshot(
        profile: sampleProfile(emailLink: nil, tags: tags, provider: provider),
        state: .idle,
        usage: nil,
        statusMessage: nil,
        isRefreshing: false
    )
}

private func sampleProfile(
    emailLink: String?,
    tags: [PlusProfileTag] = [],
    provider: ProfileProvider = .codex
) -> PlusProfile {
    PlusProfile(
        id: UUID(),
        provider: provider,
        label: "alpha@example.com",
        emailLink: emailLink,
        detectedNote: nil,
        tags: tags,
        webDataStoreID: UUID(),
        sortOrder: 0,
        createdAt: Date(timeIntervalSince1970: 1_776_000_000),
        lastRefreshAt: nil,
        lastKnownState: .unknown
    )
}

private func sampleUsage(referenceDate: Date) -> PlusProfileUsage {
    PlusProfileUsage(
        accountID: "acct_alpha",
        planType: "chatgpt_plus",
        primaryWindow: WorkspaceLimitWindow(
            usedPercent: 22,
            resetAt: referenceDate.addingTimeInterval(17_940)
        ),
        secondaryWindow: WorkspaceLimitWindow(
            usedPercent: 38,
            resetAt: referenceDate.addingTimeInterval(428_400)
        ),
        fetchedAt: referenceDate
    )
}
