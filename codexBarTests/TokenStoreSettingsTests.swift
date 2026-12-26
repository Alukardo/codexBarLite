import Foundation
import XCTest

@MainActor
final class TokenStoreSettingsTests: CodexBarTestCase {
    func testQuotaWindowStartSettingSavesAndReloadsWithoutStartingRequests() throws {
        let store = self.makeTokenStore(openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
            result: .failure(URLError(.notConnectedToInternet))
        ))
        for enabled in [true, false] {
            try store.saveOpenAIAccountSettings(OpenAIAccountSettingsUpdate(
                accountOrder: [], accountUsageMode: .switchAccount, accountOrderingMode: .quotaSort,
                manualActivationBehavior: .updateConfigOnly, remoteConnectionAccountID: nil,
                hybridTargetSelection: nil, showsQuotaWindowStart: enabled
            ))
            store.load()
            XCTAssertEqual(store.config.openAI.showsQuotaWindowStart, enabled)
            XCTAssertEqual(try CodexBarConfigStore().load().openAI.showsQuotaWindowStart, enabled)
        }
    }

    func testFailedSwitchRollsBackSelectionButKeepsOutgoingRotation() throws {
        let a = try self.makeOAuthAccount(accountID: "acct_switch_rollback_a", email: "a@example.com")
        let b = try self.makeOAuthAccount(accountID: "acct_switch_rollback_b", email: "b@example.com")
        let rotatedAt = Date(timeIntervalSinceNow: 60)
        let rotated = try self.makeOAuthAccount(
            accountID: a.accountId, email: a.email,
            refreshToken: "synthetic-rollback-rotation",
            accessTokenExpiresAt: Date(timeIntervalSinceNow: 7_200),
            tokenLastRefreshAt: rotatedAt
        )
        let sync = FailingSwitchSyncService()
        let store = self.makeTokenStore(
            syncService: sync,
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        store.addOrUpdate(a)
        store.addOrUpdate(b)
        try store.activate(a)
        try self.writeAuthJSON(
            accessToken: rotated.accessToken, refreshToken: rotated.refreshToken,
            idToken: rotated.idToken, remoteAccountID: rotated.remoteAccountId,
            lastRefresh: rotatedAt
        )

        sync.shouldFail = true
        XCTAssertThrowsError(try store.activate(b))
        XCTAssertEqual(store.activeAccount()?.accountId, a.accountId)
        XCTAssertEqual(store.oauthAccount(accountID: a.accountId)?.refreshToken, rotated.refreshToken)
        let disk = try CodexBarConfigStore().load()
        XCTAssertEqual(disk.active.accountId, a.accountId)
        XCTAssertEqual(disk.oauthTokenAccounts().first(where: { $0.accountId == a.accountId })?.refreshToken,
                       rotated.refreshToken)
    }

    func testSwitchSavesOutgoingRotationWhenRefreshTimestampIsUnchanged() throws {
        let refreshedAt = Date(timeIntervalSince1970: 1_730_000_000)
        let a = try self.makeOAuthAccount(
            accountID: "acct_switch_same_time", email: "same@example.com",
            tokenLastRefreshAt: refreshedAt
        )
        var rotated = a
        rotated.refreshToken = "synthetic-same-time-rotation"
        let b = try self.makeOAuthAccount(accountID: "acct_switch_same_time_b", email: "b@example.com")
        let store = self.makeTokenStore(
            syncService: CodexSyncService(),
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        store.addOrUpdate(a)
        store.addOrUpdate(b)
        try store.activate(a)
        try self.writeAuthJSON(
            accessToken: rotated.accessToken, refreshToken: rotated.refreshToken,
            idToken: rotated.idToken, remoteAccountID: rotated.remoteAccountId,
            lastRefresh: refreshedAt
        )

        try store.activate(b)
        XCTAssertEqual(store.oauthAccount(accountID: a.accountId)?.refreshToken, rotated.refreshToken)
    }

    func testSwitchSavesOutgoingLiveOAuthCredentialsBeforeInstallingTarget() throws {
        let older = Date(timeIntervalSince1970: 1_730_000_000)
        let newer = older.addingTimeInterval(600)
        let oldA = try self.makeOAuthAccount(
            accountID: "acct_switch_a", email: "a@example.com", tokenLastRefreshAt: older
        )
        let newA = try self.makeOAuthAccount(
            accountID: oldA.accountId, email: oldA.email,
            refreshToken: "synthetic-rotated-a", accessTokenExpiresAt: Date(timeIntervalSinceNow: 7_200),
            tokenLastRefreshAt: newer
        )
        let b = try self.makeOAuthAccount(accountID: "acct_switch_b", email: "b@example.com")
        let store = self.makeTokenStore(
            syncService: CodexSyncService(),
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        store.addOrUpdate(oldA)
        store.addOrUpdate(b)
        try store.activate(oldA)
        try self.writeAuthJSON(
            accessToken: newA.accessToken, refreshToken: newA.refreshToken,
            idToken: newA.idToken, remoteAccountID: newA.remoteAccountId, lastRefresh: newer
        )

        try store.activate(b)
        XCTAssertEqual(store.oauthAccount(accountID: oldA.accountId)?.refreshToken, newA.refreshToken)
        XCTAssertEqual(store.oauthAccount(accountID: b.accountId)?.refreshToken, b.refreshToken)
        try store.activate(oldA)

        let saved = try XCTUnwrap(store.oauthAccount(accountID: oldA.accountId))
        XCTAssertEqual(saved.accessToken, newA.accessToken)
        XCTAssertEqual(saved.refreshToken, newA.refreshToken)
        XCTAssertEqual(saved.idToken, newA.idToken)
        XCTAssertEqual(saved.tokenLastRefreshAt, newer)
        let liveAuth = try self.readAuthJSON()
        let liveTokens = try XCTUnwrap(liveAuth["tokens"] as? [String: Any])
        XCTAssertEqual(liveTokens["refresh_token"] as? String, newA.refreshToken)
    }

    func testSwitchDoesNotAssignOtherIdentityOrMissingAuthToOutgoingAccount() throws {
        let a = try self.makeOAuthAccount(accountID: "acct_switch_safe_a", email: "a@example.com")
        let b = try self.makeOAuthAccount(accountID: "acct_switch_safe_b", email: "b@example.com")
        let other = try self.makeOAuthAccount(
            accountID: "acct_switch_other", email: "other@example.com",
            refreshToken: "synthetic-other"
        )
        let store = self.makeTokenStore(
            syncService: CodexSyncService(),
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        store.addOrUpdate(a)
        store.addOrUpdate(b)
        try store.activate(a)
        try self.writeAuthJSON(
            accessToken: other.accessToken, refreshToken: other.refreshToken,
            idToken: other.idToken, remoteAccountID: other.remoteAccountId,
            lastRefresh: Date(timeIntervalSinceNow: 60)
        )
        try store.activate(b)
        XCTAssertEqual(store.oauthAccount(accountID: a.accountId)?.refreshToken, a.refreshToken)
        XCTAssertEqual(store.oauthAccount(accountID: b.accountId)?.refreshToken, b.refreshToken)

        try FileManager.default.removeItem(at: CodexPaths.authURL)
        try store.activate(a)
        XCTAssertEqual(store.oauthAccount(accountID: a.accountId)?.refreshToken, a.refreshToken)
    }

    func testLoadPreservesNewerInMemoryQuotaWhenDiskFallsBackToDefaults() throws {
        let olderCheckedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let newerCheckedAt = olderCheckedAt.addingTimeInterval(600)
        let accountID = "acct_preserve_newer_quota"
        try self.writeOAuthConfig(
            accountID: accountID,
            primaryUsedPercent: 63,
            secondaryUsedPercent: 27,
            lastChecked: newerCheckedAt
        )
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try self.writeOAuthConfig(
            accountID: accountID,
            primaryUsedPercent: 0,
            secondaryUsedPercent: 0,
            lastChecked: nil
        )

        store.load()

        let loaded = try XCTUnwrap(store.oauthAccount(accountID: accountID))
        XCTAssertEqual(loaded.primaryUsedPercent, 63)
        XCTAssertEqual(loaded.secondaryUsedPercent, 27)
        XCTAssertEqual(loaded.lastChecked, newerCheckedAt)

        let repaired = try XCTUnwrap(CodexBarConfigStore().load().oauthTokenAccounts().first)
        XCTAssertEqual(repaired.primaryUsedPercent, 63)
        XCTAssertEqual(repaired.secondaryUsedPercent, 27)
        XCTAssertEqual(repaired.lastChecked, newerCheckedAt)
    }

    func testLoadAcceptsNewerQuotaSnapshotFromDisk() throws {
        let olderCheckedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let newerCheckedAt = olderCheckedAt.addingTimeInterval(600)
        let accountID = "acct_accept_newer_disk_quota"
        try self.writeOAuthConfig(
            accountID: accountID,
            primaryUsedPercent: 63,
            secondaryUsedPercent: 27,
            lastChecked: olderCheckedAt
        )
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try self.writeOAuthConfig(
            accountID: accountID,
            primaryUsedPercent: 41,
            secondaryUsedPercent: 19,
            lastChecked: newerCheckedAt
        )

        store.load()

        let loaded = try XCTUnwrap(store.oauthAccount(accountID: accountID))
        XCTAssertEqual(loaded.primaryUsedPercent, 41)
        XCTAssertEqual(loaded.secondaryUsedPercent, 19)
        XCTAssertEqual(loaded.lastChecked, newerCheckedAt)
    }

    func testReasoningEffortOptionsFollowGPT56ModelCapabilities() {
        XCTAssertEqual(
            CodexBarGlobalSettings.reasoningEffortOptions(for: "gpt-5.6-sol"),
            ["low", "medium", "high", "xhigh", "max", "ultra"]
        )
        XCTAssertEqual(
            CodexBarGlobalSettings.reasoningEffortOptions(for: "gpt-5.6-terra"),
            ["low", "medium", "high", "xhigh", "max", "ultra"]
        )
        XCTAssertEqual(
            CodexBarGlobalSettings.reasoningEffortOptions(for: "gpt-5.6-luna"),
            ["low", "medium", "high", "xhigh", "max"]
        )
    }

    func testReasoningEffortOptionsPreserveUnknownCurrentValue() {
        XCTAssertEqual(
            CodexBarGlobalSettings.reasoningEffortOptions(
                for: "future-model",
                currentValue: "future-effort"
            ),
            ["low", "medium", "high", "xhigh", "future-effort"]
        )
    }

    func testSaveModelPricingSettingsPersistsAcrossReload() throws {
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.saveModelPricingSettings(
            ModelPricingSettingsUpdate(
                upserts: [
                    "gpt-5.5": CodexBarModelPricing(
                        inputUSDPerToken: 9.9e-6,
                        cachedInputUSDPerToken: 9.9e-7,
                        outputUSDPerToken: 2.4e-5
                    ),
                ],
                removals: []
            )
        )

        XCTAssertEqual(
            store.config.modelPricing["gpt-5.5"],
            CodexBarModelPricing(
                inputUSDPerToken: 9.9e-6,
                cachedInputUSDPerToken: 9.9e-7,
                outputUSDPerToken: 2.4e-5
            )
        )

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(
            reloaded.modelPricing["gpt-5.5"],
            CodexBarModelPricing(
                inputUSDPerToken: 9.9e-6,
                cachedInputUSDPerToken: 9.9e-7,
                outputUSDPerToken: 2.4e-5
            )
        )
    }

    func testSaveGlobalSettingsPersistsAcrossReload() throws {
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.saveGlobalSettings(
            GlobalSettingsUpdate(
                defaultModel: "gpt-5.5-mini",
                reviewModel: "gpt-5.5-mini",
                reasoningEffort: "medium",
                serviceTier: "fast"
            )
        )

        XCTAssertEqual(store.config.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reasoningEffort, "medium")
        XCTAssertEqual(store.config.global.serviceTier, "fast")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reasoningEffort, "medium")
        XCTAssertEqual(reloaded.global.serviceTier, "fast")
    }

    func testUpdateReasoningEffortPreservesModels() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.5-mini",
            reviewModel: "gpt-5.5-mini",
            reasoningEffort: "medium",
            serviceTier: "standard"
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.updateReasoningEffort("high")

        XCTAssertEqual(store.config.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reasoningEffort, "high")
        XCTAssertEqual(store.config.global.serviceTier, "standard")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reasoningEffort, "high")
        XCTAssertEqual(reloaded.global.serviceTier, "standard")
    }

    func testSwitchingFromUltraToLunaFallsBackToMax() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.6-terra",
            reviewModel: "gpt-5.6-terra",
            reasoningEffort: "ultra",
            serviceTier: "standard"
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.updateRouteModel("gpt-5.6-luna")

        XCTAssertEqual(store.config.global.defaultModel, "gpt-5.6-luna")
        XCTAssertEqual(store.config.global.reviewModel, "gpt-5.6-luna")
        XCTAssertEqual(store.config.global.reasoningEffort, "max")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.defaultModel, "gpt-5.6-luna")
        XCTAssertEqual(reloaded.global.reasoningEffort, "max")
    }

    func testLunaRejectsUnsupportedUltraReasoningEffort() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.6-luna",
            reviewModel: "gpt-5.6-luna",
            reasoningEffort: "max",
            serviceTier: "standard"
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        XCTAssertThrowsError(try store.updateReasoningEffort("ultra"))
        XCTAssertEqual(store.config.global.reasoningEffort, "max")
    }

    func testCompatibleProviderUsesItsRouteModelForReasoningEffort() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.6-luna",
            reviewModel: "gpt-5.6-luna",
            reasoningEffort: "max",
            serviceTier: "standard"
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        try store.addCompatibleProvider(
            label: "Route Model",
            baseURL: "https://route.example.com/v1",
            accountLabel: "Primary",
            apiKey: "sk-route-model",
            wireAPI: .responses,
            presetID: nil,
            model: "gpt-5.6-sol"
        )

        try store.updateReasoningEffort("ultra")

        XCTAssertEqual(store.config.global.defaultModel, "gpt-5.6-luna")
        XCTAssertEqual(store.activeModel, "gpt-5.6-sol")
        XCTAssertEqual(store.config.global.reasoningEffort, "ultra")

        try store.updateRouteModel("gpt-5.6-luna")

        XCTAssertEqual(store.activeModel, "gpt-5.6-luna")
        XCTAssertEqual(store.config.global.reasoningEffort, "max")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.activeProvider()?.defaultModel, "gpt-5.6-luna")
        XCTAssertEqual(reloaded.global.reasoningEffort, "max")
    }

    func testUpdateServiceTierPreservesModelsAndReasoningEffort() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.5-mini",
            reviewModel: "gpt-5.5-mini",
            reasoningEffort: "high",
            serviceTier: "standard"
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.updateServiceTier("fast")

        XCTAssertEqual(store.config.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(store.config.global.reasoningEffort, "high")
        XCTAssertEqual(store.config.global.serviceTier, "fast")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.defaultModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reviewModel, "gpt-5.5-mini")
        XCTAssertEqual(reloaded.global.reasoningEffort, "high")
        XCTAssertEqual(reloaded.global.serviceTier, "fast")
    }

    func testServiceTierOptionsFollowCodexModelsCache() throws {
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-5.6-sol", tiers: [("priority", "Fast")]),
            CodexServiceTierCatalogTests.model("gpt-6-astra", tiers: [("priority", "Fast"), ("ultrafast", "Ultrafast")]),
            CodexServiceTierCatalogTests.model("gpt-5.5", tiers: []),
        ])
        try self.writeOAuthConfig(model: "gpt-6-astra", serviceTier: "standard")

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        XCTAssertEqual(store.serviceTierOptions(for: "gpt-6-astra"), ["standard", "fast", "ultrafast"])
        XCTAssertEqual(store.serviceTierOptions(for: "gpt-5.6-sol"), ["standard", "fast"])
        XCTAssertEqual(store.serviceTierOptions(for: "gpt-5.5"), ["standard"])
        XCTAssertEqual(store.serviceTierOptions(for: "gpt-unlisted"), ["standard", "fast"])

        try store.updateServiceTier("ultrafast")
        XCTAssertEqual(store.config.global.serviceTier, "ultrafast")

        // 目录里没有的档位一律拒绝；旧版 flex 写法则按标准档位兼容。
        XCTAssertThrowsError(try store.updateServiceTier("turbo"))
        XCTAssertEqual(store.config.global.serviceTier, "ultrafast")
        try store.updateServiceTier("flex")
        XCTAssertEqual(store.config.global.serviceTier, "standard")
        try store.updateServiceTier("ultrafast")

        // 切换到不支持 ultrafast 的模型时，档位自动收敛到该模型可用的值。
        try store.updateRouteModel("gpt-5.6-sol")
        XCTAssertEqual(store.config.global.serviceTier, "standard")
        try store.updateServiceTier("fast")
        try store.updateRouteModel("gpt-5.5")
        XCTAssertEqual(store.config.global.serviceTier, "standard")
    }

    func testLoadAutoAdjustsStoredServiceTierWhenCodexCatalogChanges() throws {
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-5.6-sol", tiers: [("priority", "Fast")]),
        ])
        try self.writeOAuthConfig(model: "gpt-5.6-sol", serviceTier: "fast")

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        XCTAssertEqual(store.config.global.serviceTier, "fast")
        XCTAssertEqual(store.codexServiceTierCatalog?.models.map(\.slug), ["gpt-5.6-sol"])

        // Codex 刷新目录后该模型不再提供 fast：下一次 load 就应把已保存的档位收敛为标准并落盘。
        try CodexServiceTierCatalogTests.writeFixture(models: [
            CodexServiceTierCatalogTests.model("gpt-5.6-sol", tiers: []),
        ])
        store.load()

        XCTAssertEqual(store.config.global.serviceTier, "standard")
        XCTAssertEqual(store.serviceTierOptions(for: "gpt-5.6-sol"), ["standard"])
        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.serviceTier, "standard")
    }

    func testInitializationAutoAdjustsLegacyFlexServiceTier() throws {
        try self.writeOAuthConfig(model: "gpt-5.6-sol", serviceTier: "flex")

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        XCTAssertEqual(store.config.global.serviceTier, "standard")
        XCTAssertNil(store.codexServiceTierCatalog)
        XCTAssertEqual(store.serviceTierOptions(for: "gpt-5.6-sol"), ["standard", "fast"])
    }

    private func writeOAuthConfig(model: String, serviceTier: String) throws {
        let accountID = "acct_service_tier"
        let account = try self.makeOAuthAccount(accountID: accountID, email: "tier@example.com")
        let stored = CodexBarProviderAccount.fromTokenAccount(account, existingID: accountID)
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: accountID,
            accounts: [stored]
        )
        try self.writeConfig(
            CodexBarConfig(
                global: CodexBarGlobalSettings(
                    defaultModel: model,
                    reviewModel: model,
                    reasoningEffort: "medium",
                    serviceTier: serviceTier
                ),
                active: CodexBarActiveSelection(providerId: provider.id, accountId: accountID),
                providers: [provider]
            )
        )
    }

    func testUpdateModelContextWindowAboveCatalogMaximumPersistsAndSynchronizes() throws {
        try CodexServiceTierCatalogTests.writeFixture(models: [[
            "slug": "gpt-6-astra", "context_window": 272_000, "max_context_window": 872_000,
        ]])
        try self.writeOAuthConfig(model: "gpt-6-astra", serviceTier: "standard")
        let store = self.makeTokenStore(
            syncService: CodexSyncService(),
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        XCTAssertEqual(store.codexServiceTierCatalog?.model(for: "gpt-6-astra")?.maxContextWindow, 872_000)
        try store.updateModelContextWindow(512_000, for: "gpt-5.5")

        try store.updateModelContextWindow(1_050_000, for: " gpt-6-astra ")

        let expected = ["gpt-6-astra": 1_050_000, "gpt-5.5": 512_000]
        XCTAssertEqual(store.config.global.modelContextWindows, expected)
        XCTAssertEqual(try CodexBarConfigStore().load().global.modelContextWindows, expected)
        XCTAssertTrue(try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            .contains("model_context_window = 1050000"))
        store.load()
        XCTAssertEqual(store.config.global.modelContextWindows, expected)

        try store.updateModelContextWindow(nil, for: "gpt-6-astra")

        XCTAssertEqual(store.config.global.modelContextWindows, ["gpt-5.5": 512_000])
        XCTAssertEqual(try CodexBarConfigStore().load().global.modelContextWindows, ["gpt-5.5": 512_000])
        XCTAssertEqual(store.config.global.displayContextWindow(for: "gpt-6-astra", catalog: store.codexServiceTierCatalog), 272_000)
        XCTAssertFalse(try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
            .contains("model_context_window"))
    }

    func testUpdateModelContextWindowPersistsPerModelOverrides() throws {
        var config = CodexBarConfig()
        config.global = CodexBarGlobalSettings(
            defaultModel: "gpt-5.5",
            reviewModel: "gpt-5.5",
            reasoningEffort: "high",
            serviceTier: "standard",
            modelContextWindows: ["gpt-5.4": 1_000_000]
        )
        try self.writeConfig(config)

        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.updateModelContextWindow(512_000, for: "gpt-5.5")

        XCTAssertEqual(store.config.global.modelContextWindows["gpt-5.5"], 512_000)
        XCTAssertEqual(store.config.global.modelContextWindows["gpt-5.4"], 1_000_000)

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.global.modelContextWindows["gpt-5.5"], 512_000)
        XCTAssertEqual(reloaded.global.modelContextWindows["gpt-5.4"], 1_000_000)

        try store.updateModelContextWindow(nil, for: "gpt-5.5")

        XCTAssertNil(store.config.global.modelContextWindows["gpt-5.5"])
        XCTAssertEqual(store.config.global.modelContextWindows["gpt-5.4"], 1_000_000)
    }

    func testSaveModelPricingSettingsSanitizesNonFiniteValues() throws {
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.saveModelPricingSettings(
            ModelPricingSettingsUpdate(
                upserts: [
                    "gpt-5.5": CodexBarModelPricing(
                        inputUSDPerToken: .infinity,
                        cachedInputUSDPerToken: -1,
                        outputUSDPerToken: 2.4e-5
                    ),
                ],
                removals: []
            )
        )

        XCTAssertEqual(
            store.config.modelPricing["gpt-5.5"],
            CodexBarModelPricing(
                inputUSDPerToken: 0,
                cachedInputUSDPerToken: 0,
                outputUSDPerToken: 2.4e-5
            )
        )
    }

    func testSaveOpenAIAccountSettingsWritesAccountOrderModeAndManualActivationBehavior() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_alpha", email: "alpha@example.com"))
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_beta", email: "beta@example.com"))

        try store.saveOpenAIAccountSettings(
            OpenAIAccountSettingsUpdate(
                accountOrder: ["acct_beta", "acct_alpha"],
                accountUsageMode: .switchAccount,
                accountOrderingMode: .manual,
                manualActivationBehavior: .launchNewInstance,
                remoteConnectionAccountID: nil,
                hybridTargetSelection: nil
            )
        )

        XCTAssertEqual(store.config.openAI.accountOrder, ["acct_beta", "acct_alpha"])
        XCTAssertEqual(store.config.openAI.accountOrderingMode, .manual)
        XCTAssertEqual(store.config.openAI.manualActivationBehavior, .updateConfigOnly)
    }

    func testSavingWebSocketOverrideUpdatesSelectedOAuthTransport() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        let account = try self.makeOAuthAccount(accountID: "acct_ws_transport", email: "ws@example.com")
        store.addOrUpdate(account)
        try store.activate(account)

        func request(_ mode: CodexWebSocketSupportOverride) -> OpenAIAccountSettingsUpdate {
            OpenAIAccountSettingsUpdate(
                accountOrder: ["acct_ws_transport"],
                accountUsageMode: .switchAccount,
                accountOrderingMode: .quotaSort,
                manualActivationBehavior: .updateConfigOnly,
                remoteConnectionAccountID: nil,
                hybridTargetSelection: nil,
                webSocketSupportOverride: mode
            )
        }

        try store.saveOpenAIAccountSettings(request(.disabled))
        var text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains(#"model_provider = "codexbar.openai-oauth""#))
        XCTAssertTrue(text.contains("supports_websockets = false"))
        let authAfterDisable = try Data(contentsOf: CodexPaths.authURL)

        try store.saveOpenAIAccountSettings(request(.automatic))
        text = try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
        XCTAssertTrue(text.contains(#"model_provider = "openai""#))
        // 旧任务仍会按 provider ID 恢复；切回内置路由后也保留兼容定义。
        XCTAssertTrue(text.contains(#"[model_providers."codexbar.openai-oauth"]"#))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authAfterDisable)
    }

    func testSaveOpenAIUsageSettingsOnlyTouchesUsageFields() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_alpha", email: "alpha@example.com"))
        try store.saveOpenAIAccountSettings(
            OpenAIAccountSettingsUpdate(
                accountOrder: ["acct_alpha"],
                accountUsageMode: .switchAccount,
                accountOrderingMode: .manual,
                manualActivationBehavior: .launchNewInstance,
                remoteConnectionAccountID: nil,
                hybridTargetSelection: nil
            )
        )

        try store.saveOpenAIUsageSettings(
            OpenAIUsageSettingsUpdate(
                usageDisplayMode: .remaining,
                showsMenuBarUsageText: true,
                plusRelativeWeight: 6,
                proRelativeToPlusMultiplier: 14,
                teamRelativeToPlusMultiplier: 2
            )
        )

        XCTAssertEqual(store.config.openAI.usageDisplayMode, .remaining)
        XCTAssertTrue(store.config.openAI.showsMenuBarUsageText)
        XCTAssertEqual(store.config.openAI.quotaSort.plusRelativeWeight, 6)
        XCTAssertEqual(store.config.openAI.quotaSort.proRelativeToPlusMultiplier, 14)
        XCTAssertEqual(store.config.openAI.quotaSort.teamRelativeToPlusMultiplier, 2)
        XCTAssertEqual(store.config.openAI.accountOrder, ["acct_alpha"])
        XCTAssertEqual(store.config.openAI.accountOrderingMode, .manual)
        XCTAssertEqual(store.config.openAI.manualActivationBehavior, .updateConfigOnly)
    }

    func testSaveDesktopSettingsClearsLegacyPathAndPreservesAccountSettings() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        try store.saveOpenAIAccountSettings(
            OpenAIAccountSettingsUpdate(
                accountOrder: [],
                accountUsageMode: .switchAccount,
                accountOrderingMode: .quotaSort,
                manualActivationBehavior: .launchNewInstance,
                remoteConnectionAccountID: nil,
                hybridTargetSelection: nil
            )
        )

        let legacyAppURL = CodexPaths.realHome.appendingPathComponent("Legacy/Codex.app")
        var legacyConfig = store.config
        legacyConfig.desktop.preferredCodexAppPath = legacyAppURL.path
        try self.writeConfig(legacyConfig)
        store.load()
        XCTAssertEqual(store.config.desktop.preferredCodexAppPath, legacyAppURL.path)

        try store.saveDesktopSettings(
            DesktopSettingsUpdate(preferredCodexAppPath: legacyAppURL.path)
        )

        XCTAssertNil(store.config.desktop.preferredCodexAppPath)
        XCTAssertEqual(store.config.openAI.accountOrderingMode, .quotaSort)
        XCTAssertEqual(store.config.openAI.manualActivationBehavior, .updateConfigOnly)
        let reloaded = try CodexBarConfigStore().load()
        XCTAssertNil(reloaded.desktop.preferredCodexAppPath)
        XCTAssertEqual(reloaded.openAI.accountOrderingMode, .quotaSort)
        XCTAssertEqual(reloaded.openAI.manualActivationBehavior, .updateConfigOnly)
    }

    func testUnpinRoundTripWithRunningClient() throws {
        var running: Set<pid_t> = [101]
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(),
                               codexRunningProcessIDs: { running })
        let a = try makeOAuthAccount(accountID: "acct_alpha", email: "alpha@example.com")
        let b = try makeOAuthAccount(accountID: "acct_beta", email: "beta@example.com")
        store.addOrUpdate(a)
        store.addOrUpdate(b)
        try store.activate(a)
        let settings = SettingsWindowCoordinator(config: store.config, accounts: store.accounts, historicalModels: [])
        func select(_ id: String?) throws {
            settings.update(\.remoteConnectionAccountID, to: id, field: .remoteConnectionAccountID)
            _ = try settings.save(using: store)
            XCTAssertEqual(try CodexBarConfigStore().loadOrMigrate().openAI.remoteConnectionAccountID, id)
            XCTAssertEqual(store.resolvedRoute?.authAccount.id, id ?? a.accountId)
            XCTAssertEqual(store.resolvedRoute?.targetAccount.id, a.accountId)
            XCTAssertFalse(store.routeFileMismatch)
        }
        try select(b.accountId)
        XCTAssertNotNil(store.pendingDesktopRoute)
        XCTAssertNil(store.pendingTargetChange)
        let extra = try makeOAuthAccount(accountID: "remote_only", email: "remote@example.com")
        _ = try store.importRemoteConnectionAccount(extra)
        XCTAssertEqual(store.remoteConnectionAccount?.accountId, b.accountId)
        XCTAssertTrue(store.remoteConnectionAccounts.contains { $0.accountId == extra.accountId })
        try select(nil)
        XCTAssertNil(store.pendingDesktopRoute)
        try select(b.accountId)
        running = [102]
        store.refreshDesktopRoute()
        XCTAssertNil(store.pendingDesktopRoute)
        try select(nil)
        XCTAssertNotNil(store.pendingDesktopRoute)
        store.load()
        XCTAssertNil(store.config.openAI.remoteConnectionAccountID)
        XCTAssertNil(store.remoteConnectionAccount)
        try select(b.accountId)
        XCTAssertNil(store.pendingDesktopRoute)
        running = [103]
        try select(a.accountId)
        XCTAssertNotNil(store.pendingDesktopRoute)
        running = [104]
        store.refreshDesktopRoute()
        try select(nil)
        XCTAssertNotNil(store.pendingDesktopRoute)
        XCTAssertFalse(try XCTUnwrap(store.resolvedRoute).routesOpenAITargetThroughGateway)
        try select(a.accountId)
        XCTAssertNil(store.pendingDesktopRoute)
    }

    func testSaveOpenAIAccountSettingsPersistsRemoteConnectionAccountID() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_alpha", email: "alpha@example.com"))
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_beta", email: "beta@example.com"))

        try store.saveOpenAIAccountSettings(
            OpenAIAccountSettingsUpdate(
                accountOrder: ["acct_alpha", "acct_beta"],
                accountUsageMode: .switchAccount,
                accountOrderingMode: .quotaSort,
                manualActivationBehavior: .updateConfigOnly,
                remoteConnectionAccountID: "acct_beta",
                hybridTargetSelection: nil
            )
        )

        XCTAssertEqual(store.config.openAI.remoteConnectionAccountID, "acct_beta")
        XCTAssertEqual(store.remoteConnectionAccount?.accountId, "acct_beta")

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.openAI.remoteConnectionAccountID, "acct_beta")
    }

    func testImportRemoteConnectionAccountPersistsTokensWithoutAddingMainAccount() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()
        store.addOrUpdate(try self.makeOAuthAccount(accountID: "acct_alpha", email: "alpha@example.com"))
        let remoteOnly = try self.makeOAuthAccount(
            accountID: "remote_only_local",
            email: "remote@example.com",
            refreshToken: "refresh-remote-only",
            remoteAccountID: "remote_openai_account"
        )

        let stored = try store.importRemoteConnectionAccount(remoteOnly, activate: true)

        XCTAssertEqual(stored.accountId, "remote_only_local")
        XCTAssertEqual(store.config.openAI.remoteConnectionAccountID, "remote_only_local")
        XCTAssertEqual(store.remoteConnectionAccount?.remoteAccountId, "remote_openai_account")
        XCTAssertEqual(store.remoteConnectionAccounts.map(\.accountId), ["remote_only_local"])
        XCTAssertEqual(store.config.oauthTokenAccounts().map(\.accountId), ["acct_alpha"])

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.openAI.remoteConnectionAccountID, "remote_only_local")
        XCTAssertEqual(reloaded.remoteConnectionAccount()?.openAIAccountId, "remote_openai_account")
        XCTAssertEqual(reloaded.remoteConnectionTokenAccounts().map(\.accountId), ["remote_only_local"])
        XCTAssertEqual(reloaded.oauthTokenAccounts().map(\.accountId), ["acct_alpha"])
    }

    func testRestoreActiveSelectionPersistsPreviousCompatibleProvider() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()

        try store.addCustomProvider(
            label: "Provider A",
            baseURL: "https://a.example.com/v1",
            accountLabel: "Alpha",
            apiKey: "sk-provider-a"
        )
        let providerA = try XCTUnwrap(store.activeProvider)
        let accountA = try XCTUnwrap(store.activeProviderAccount)

        try store.addCustomProvider(
            label: "Provider B",
            baseURL: "https://b.example.com/v1",
            accountLabel: "Beta",
            apiKey: "sk-provider-b"
        )
        XCTAssertEqual(store.activeProvider?.label, "Provider B")

        try store.restoreActiveSelection(
            activeProviderID: providerA.id,
            activeAccountID: accountA.id
        )

        XCTAssertEqual(store.activeProvider?.id, providerA.id)
        XCTAssertEqual(store.activeProviderAccount?.id, accountA.id)
    }

    func testAddCustomProviderNamedOpenRouterAvoidsReservedProviderID() throws {
        let store = TokenStore(openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(), codexRunningProcessIDs: { [] })
        store.load()

        try store.addCustomProvider(
            label: "OpenRouter",
            baseURL: "https://relay.example.com/v1",
            accountLabel: "Relay",
            apiKey: "sk-relay"
        )

        XCTAssertEqual(store.activeProvider?.kind, .openAICompatible)
        XCTAssertEqual(store.activeProvider?.id, "openrouter-custom")
    }

    func testOpenRouterManualModelFallbackWorksWithoutCatalog() throws {
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )

        try store.addOpenRouterProvider(accountLabel: "Primary", apiKey: "sk-or-v1-manual")

        XCTAssertNil(store.openRouterProvider?.openRouterEffectiveModelID)
        XCTAssertTrue(store.openRouterProvider?.cachedModelCatalog.isEmpty ?? true)

        try store.updateOpenRouterSelectedModel("google/gemini-2.5-pro")

        XCTAssertEqual(store.openRouterProvider?.selectedModelID, "google/gemini-2.5-pro")
        XCTAssertEqual(store.openRouterProvider?.openRouterEffectiveModelID, "google/gemini-2.5-pro")
        XCTAssertTrue(store.openRouterProvider?.cachedModelCatalog.isEmpty ?? true)

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(reloaded.openRouterProvider()?.selectedModelID, "google/gemini-2.5-pro")
    }

    func testOpenRouterPinnedModelsRemainAfterSwitchingCurrentModel() throws {
        let store = self.makeTokenStore(
            openRouterCatalogService: OpenRouterModelCatalogServiceSpy(
                result: .failure(URLError(.notConnectedToInternet))
            )
        )
        let fetchedAt = Date(timeIntervalSince1970: 1_710_000_500)
        let catalog = [
            CodexBarOpenRouterModel(id: "openai/gpt-4.1", name: "GPT-4.1"),
            CodexBarOpenRouterModel(id: "google/gemini-2.5-pro", name: "Gemini 2.5 Pro"),
        ]

        try store.addOpenRouterProvider(
            apiKey: "sk-or-v1-primary",
            selectedModelID: "openai/gpt-4.1",
            pinnedModelIDs: ["openai/gpt-4.1", "google/gemini-2.5-pro"],
            cachedModelCatalog: catalog,
            fetchedAt: fetchedAt
        )

        XCTAssertEqual(store.openRouterProvider?.pinnedModelIDs, ["openai/gpt-4.1", "google/gemini-2.5-pro"])
        XCTAssertEqual(store.openRouterProvider?.openRouterEffectiveModelID, "openai/gpt-4.1")

        try store.updateOpenRouterSelectedModel("google/gemini-2.5-pro")

        XCTAssertEqual(store.openRouterProvider?.openRouterEffectiveModelID, "google/gemini-2.5-pro")
        XCTAssertEqual(store.openRouterProvider?.pinnedModelIDs, ["openai/gpt-4.1", "google/gemini-2.5-pro"])
        XCTAssertEqual(store.openRouterProvider?.cachedModelCatalog.map(\.id), ["openai/gpt-4.1", "google/gemini-2.5-pro"])
    }

    func testRefreshOpenRouterModelCatalogCachesFetchedModels() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_710_000_000)
        let catalogService = OpenRouterModelCatalogServiceSpy(
            result: .success(
                OpenRouterModelCatalogSnapshot(
                    models: [
                        CodexBarOpenRouterModel(id: "anthropic/claude-3.7-sonnet", name: "Claude 3.7 Sonnet"),
                        CodexBarOpenRouterModel(id: "openai/gpt-4.1", name: "GPT-4.1"),
                    ],
                    fetchedAt: fetchedAt
                )
            )
        )
        let store = self.makeTokenStore(openRouterCatalogService: catalogService)

        try store.addOpenRouterProvider(accountLabel: "Primary", apiKey: "sk-or-v1-primary")
        try await store.refreshOpenRouterModelCatalog()

        XCTAssertEqual(catalogService.requestedAPIKeys, ["sk-or-v1-primary"])
        XCTAssertEqual(
            store.openRouterProvider?.cachedModelCatalog.map(\.id),
            ["anthropic/claude-3.7-sonnet", "openai/gpt-4.1"]
        )
        XCTAssertEqual(store.openRouterProvider?.modelCatalogFetchedAt, fetchedAt)

        let reloaded = try CodexBarConfigStore().loadOrMigrate()
        XCTAssertEqual(
            reloaded.openRouterProvider()?.cachedModelCatalog.map(\.id),
            ["anthropic/claude-3.7-sonnet", "openai/gpt-4.1"]
        )
        XCTAssertEqual(reloaded.openRouterProvider()?.modelCatalogFetchedAt, fetchedAt)
    }

    func testRefreshOpenRouterCatalogFailurePreservesSelectedModelAndCache() async throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_710_000_100)
        let catalogService = OpenRouterModelCatalogServiceSpy(
            result: .success(
                OpenRouterModelCatalogSnapshot(
                    models: [
                        CodexBarOpenRouterModel(id: "anthropic/claude-3.7-sonnet", name: "Claude 3.7 Sonnet"),
                        CodexBarOpenRouterModel(id: "google/gemini-2.5-pro", name: "Gemini 2.5 Pro"),
                    ],
                    fetchedAt: fetchedAt
                )
            )
        )
        let store = self.makeTokenStore(openRouterCatalogService: catalogService)

        try store.addOpenRouterProvider(accountLabel: "Primary", apiKey: "sk-or-v1-primary")
        try store.updateOpenRouterSelectedModel("anthropic/claude-3.7-sonnet")
        try await store.refreshOpenRouterModelCatalog()

        catalogService.result = .failure(URLError(.notConnectedToInternet))

        do {
            try await store.refreshOpenRouterModelCatalog()
            XCTFail("Expected refresh to fail")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        XCTAssertEqual(store.openRouterProvider?.openRouterEffectiveModelID, "anthropic/claude-3.7-sonnet")
        XCTAssertEqual(
            store.openRouterProvider?.cachedModelCatalog.map(\.id),
            ["anthropic/claude-3.7-sonnet", "google/gemini-2.5-pro"]
        )
        XCTAssertEqual(store.openRouterProvider?.modelCatalogFetchedAt, fetchedAt)
    }

    private func writeOAuthConfig(
        accountID: String,
        primaryUsedPercent: Double,
        secondaryUsedPercent: Double,
        lastChecked: Date?
    ) throws {
        var account = try self.makeOAuthAccount(
            accountID: accountID,
            email: "quota-cache@example.com"
        )
        account.planType = "team"
        account.primaryUsedPercent = primaryUsedPercent
        account.secondaryUsedPercent = secondaryUsedPercent
        let resetAnchor = lastChecked ?? Date(timeIntervalSince1970: 1_800_000_000)
        account.primaryResetAt = resetAnchor.addingTimeInterval(18_000)
        account.secondaryResetAt = resetAnchor.addingTimeInterval(604_800)
        account.primaryLimitWindowSeconds = 18_000
        account.secondaryLimitWindowSeconds = 604_800
        account.lastChecked = lastChecked
        let stored = CodexBarProviderAccount.fromTokenAccount(account, existingID: accountID)
        let provider = CodexBarProvider(
            id: "openai-oauth",
            kind: .openAIOAuth,
            label: "OpenAI",
            activeAccountId: accountID,
            accounts: [stored]
        )
        try self.writeConfig(
            CodexBarConfig(
                active: CodexBarActiveSelection(providerId: provider.id, accountId: accountID),
                providers: [provider]
            )
        )
    }

    private func makeTokenStore(
        syncService: any CodexSynchronizing = CodexSyncServiceNoOp(),
        openRouterCatalogService: any OpenRouterModelCatalogFetching
    ) -> TokenStore {
        TokenStore(
            syncService: syncService,
            openAIAccountGatewayService: OpenAIAccountGatewayControllerStub(),
            openRouterGatewayService: OpenRouterGatewayControllerStub(),
            openRouterModelCatalogService: openRouterCatalogService,
            aggregateGatewayLeaseStore: AggregateGatewayLeaseStoreStub(),
            aggregateRouteJournalStore: AggregateRouteJournalStoreStub(),
            codexRunningProcessIDs: { [] }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while condition() == false, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition())
    }
}

private final class FailingSwitchSyncService: CodexSynchronizing {
    var shouldFail = false

    func synchronize(config: CodexBarConfig) throws {
        if self.shouldFail { throw NSError(domain: "TestSwitch", code: 1) }
    }

    func synchronizeProviderDefinitions(config: CodexBarConfig) throws {}
}

private final class CodexSyncServiceNoOp: CodexSynchronizing {
    func synchronize(config _: CodexBarConfig) throws {}
}

private final class OpenAIAccountGatewayControllerStub: OpenAIAccountGatewayControlling {
    func startIfNeeded() {}
    func stop() {}
    func updateState(
        accounts _: [TokenAccount],
        quotaSortSettings _: CodexBarOpenAISettings.QuotaSortSettings,
        accountUsageMode _: CodexBarOpenAIAccountUsageMode,
        reserveActiveAccountQuota: Bool,
        reserveActiveAccountQuotaPercent: Int,
        loginPolicy: PoolLoginPolicy,
        defaultProxy _: OpenAIAccountGatewayConfiguredProxy?,
        proxyByAccountID _: [String: OpenAIAccountGatewayConfiguredProxy]
    ) {}

    func currentRoutedAccountID() -> String? { nil }
    func stickyBindingsSnapshot() -> [OpenAIAggregateStickyBindingSnapshot] { [] }
    func clearStickyBinding(threadID _: String) -> Bool { false }
}

private final class OpenRouterGatewayControllerStub: OpenRouterGatewayControlling {
    func startIfNeeded() {}
    func stop() {}
    func updateState(provider _: CodexBarProvider?, isActiveProvider _: Bool) {}
}

private final class AggregateGatewayLeaseStoreStub: OpenAIAggregateGatewayLeaseStoring {
    func loadProcessIDs() -> Set<pid_t> { [] }
    func saveProcessIDs(_: Set<pid_t>) {}
    func clear() {}
}

private final class AggregateRouteJournalStoreStub: OpenAIAggregateRouteJournalStoring {
    func recordRoute(threadID _: String, accountID _: String, timestamp _: Date) {}
    func routeHistory() -> [OpenAIAggregateRouteRecord] { [] }
}

private final class OpenRouterModelCatalogServiceSpy: OpenRouterModelCatalogFetching {
    var result: Result<OpenRouterModelCatalogSnapshot, Error>
    private(set) var requestedAPIKeys: [String] = []

    init(result: Result<OpenRouterModelCatalogSnapshot, Error>) {
        self.result = result
    }

    func fetchCatalog(apiKey: String) async throws -> OpenRouterModelCatalogSnapshot {
        self.requestedAPIKeys.append(apiKey)
        return try self.result.get()
    }
}
