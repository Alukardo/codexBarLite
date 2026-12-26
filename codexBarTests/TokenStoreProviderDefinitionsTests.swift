import Foundation
import XCTest

@MainActor
final class TokenStoreProviderDefinitionsTests: CodexBarTestCase {
    func testRemovingInactiveProviderAccountRefreshesSavedCredential() throws {
        let oauth = try self.oauthProvider()
        let first = self.apiAccount("first")
        let second = self.apiAccount("second")
        let provider = self.compatibleProvider(accounts: [first, second])
        let store = try self.makeStore(active: oauth, providers: [oauth, provider])
        let authBefore = try Data(contentsOf: CodexPaths.authURL)

        XCTAssertTrue(try self.toml().contains("test-key-first"))
        try store.removeCustomProviderAccount(providerID: provider.id, accountID: first.id)

        let text = try self.toml()
        XCTAssertFalse(text.contains("test-key-first"))
        XCTAssertTrue(text.contains("test-key-second"))
        XCTAssertTrue(text.contains("model_provider = \"openai\""))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authBefore)
    }

    func testRemovingInactiveProviderRemovesDefinitionWithoutChangingOpenAIAuth() throws {
        let oauth = try self.oauthProvider()
        let provider = self.compatibleProvider(accounts: [self.apiAccount("unused")])
        let store = try self.makeStore(active: oauth, providers: [oauth, provider])
        let authBefore = try Data(contentsOf: CodexPaths.authURL)

        try store.removeCustomProvider(providerID: provider.id)

        XCTAssertFalse(try self.toml().contains("codexbar.compatible"))
        XCTAssertFalse(try self.toml().contains("test-key-unused"))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authBefore)
    }

    func testRemovingLastProviderOrItsLastAccountRestoresOpenAIDefault() throws {
        for removeWholeProvider in [false, true] {
            let provider = self.compatibleProvider(accounts: [self.apiAccount("last")])
            let preservedAuth = Data(
                #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"access_token":"access-valid","refresh_token":"refresh-valid","id_token":"id-valid","account_id":"openai-valid"}}"#.utf8
            )
            try CodexPaths.writeSecureFile(preservedAuth, to: CodexPaths.authURL)
            let store = try self.makeStore(active: provider, providers: [provider])
            XCTAssertTrue(try self.toml().contains("model_provider = \"codexbar.compatible\""))

            if removeWholeProvider {
                try store.removeCustomProvider(providerID: provider.id)
            } else {
                try store.removeCustomProviderAccount(providerID: provider.id, accountID: "last")
            }

            let text = try self.toml()
            XCTAssertTrue(text.contains("model_provider = \"openai\""))
            XCTAssertFalse(text.contains("codexbar.compatible"))
            XCTAssertFalse(text.contains("test-key-last"))
            XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), preservedAuth)
        }
    }

    func testRemovingLastProviderRejectsLegacyThirdPartyAuthWithoutChangingEitherConfig() throws {
        for removeWholeProvider in [false, true] {
            let provider = self.compatibleProvider(accounts: [self.apiAccount("last")])
            let legacyAuth = Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"third-party-fixture-key"}"#.utf8)
            try CodexPaths.writeSecureFile(legacyAuth, to: CodexPaths.authURL)
            let store = try self.makeStore(active: provider, providers: [provider])
            let codexBefore = try Data(contentsOf: CodexPaths.configTomlURL)
            let codexbarBefore = try Data(contentsOf: CodexPaths.barConfigURL)

            XCTAssertThrowsError(try {
                if removeWholeProvider {
                    try store.removeCustomProvider(providerID: provider.id)
                } else {
                    try store.removeCustomProviderAccount(providerID: provider.id, accountID: "last")
                }
            }()) { error in
                guard case CodexSyncError.unsafeOpenAIFallback = error else {
                    return XCTFail("Expected unsafe OpenAI fallback error, got \(error)")
                }
            }

            XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), legacyAuth)
            XCTAssertEqual(try Data(contentsOf: CodexPaths.configTomlURL), codexBefore)
            XCTAssertEqual(try Data(contentsOf: CodexPaths.barConfigURL), codexbarBefore)
            XCTAssertEqual(store.config.active.providerId, provider.id)
            XCTAssertNotNil(store.config.provider(id: provider.id))
        }
    }

    func testRemovingHybridTargetAccountReturnsToActiveOpenAIProvider() throws {
        let oauth = try self.oauthProvider()
        let first = self.apiAccount("first")
        let target = self.apiAccount("target")
        let provider = self.compatibleProvider(accounts: [first, target])
        let store = try self.makeStore(
            active: oauth,
            providers: [oauth, provider],
            hybridTarget: CodexBarHybridTargetSelection(providerId: provider.id, accountId: target.id)
        )
        XCTAssertTrue(try self.toml().contains("test-key-target"))

        try store.removeCustomProviderAccount(providerID: provider.id, accountID: target.id)

        XCTAssertNil(store.config.openAI.hybridTargetSelection)
        let text = try self.toml()
        XCTAssertTrue(text.contains("model_provider = \"openai\""))
        XCTAssertTrue(text.contains("test-key-first"))
        XCTAssertFalse(text.contains("test-key-target"))
        XCTAssertEqual(try self.readAuthJSON()["auth_mode"] as? String, "chatgpt")
    }

    func testOpenRouterSaveAndLastAccountRemovalRefreshProviderDefinitions() throws {
        let oauth = try self.oauthProvider()
        let store = try self.makeStore(active: oauth, providers: [oauth])
        let authBefore = try Data(contentsOf: CodexPaths.authURL)

        try store.addOpenRouterProvider(apiKey: "test-openrouter-one", selectedModelID: "vendor/model")
        XCTAssertTrue(try self.toml().contains("codexbar.openrouter"))
        XCTAssertTrue(try self.toml().contains("model_provider = \"openai\""))
        try store.addOpenRouterProviderAccount(apiKey: "test-openrouter-two")
        let accounts = try XCTUnwrap(store.openRouterProvider).accounts
        XCTAssertEqual(accounts.count, 2)
        for account in accounts {
            try store.removeOpenRouterProviderAccount(accountID: account.id)
        }

        XCTAssertFalse(try self.toml().contains("codexbar.openrouter"))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authBefore)
    }

    func testProviderDefinitionWriteFailureIsReportedToCaller() throws {
        let oauth = try self.oauthProvider()
        let provider = self.compatibleProvider(accounts: [self.apiAccount("old")])
        let syncService = CodexSyncService(writeSecureFile: { data, url in
            if url == CodexPaths.configTomlURL {
                throw CocoaError(.fileWriteNoPermission)
            }
            try CodexPaths.writeSecureFile(data, to: url)
        })
        let store = try self.makeStore(active: oauth, providers: [oauth, provider], syncService: syncService)

        XCTAssertThrowsError(try store.addCustomProviderAccount(
            providerID: provider.id, label: "New", apiKey: "test-new-key"
        ))
    }

    func testChatGatewayUsesResolvedHybridTargetAccountForAuthentication() throws {
        let oauth = try self.oauthProvider()
        let first = self.apiAccount("first")
        let target = self.apiAccount("target")
        let provider = self.compatibleProvider(accounts: [first, target], wireAPI: .chat)
        let gateway = ProviderDefinitionGatewaySpy()
        _ = try self.makeStore(
            active: oauth,
            providers: [oauth, provider],
            hybridTarget: CodexBarHybridTargetSelection(providerId: provider.id, accountId: target.id),
            chatGateway: gateway
        )

        XCTAssertEqual(gateway.lastProvider?.activeAccountId, target.id)
        XCTAssertEqual(gateway.lastProvider?.chatCompletionsServiceableSelection?.account.apiKey, target.apiKey)
        XCTAssertTrue(try self.toml().contains("test-key-target"))
        XCTAssertTrue(gateway.started)
    }

    func testChangingChatRouteModelUpdatesGatewayAndCodexConfiguration() throws {
        let provider = self.compatibleProvider(accounts: [self.apiAccount("chat")], wireAPI: .chat)
        let gateway = ProviderDefinitionGatewaySpy()
        let store = try self.makeStore(active: provider, providers: [provider], chatGateway: gateway)

        try store.updateRouteModel("updated-vendor-model")

        XCTAssertEqual(store.activeModel, "updated-vendor-model")
        XCTAssertEqual(store.activeProvider?.selectedModelID, "updated-vendor-model")
        XCTAssertEqual(gateway.lastProvider?.chatCompletionsServiceableSelection?.modelID, "updated-vendor-model")
        XCTAssertTrue(try self.toml().contains("model = \"updated-vendor-model\""))
    }

    func testResponsesMigrationKeepsAccountsAndStopsActiveChatGateway() throws {
        let first = self.apiAccount("first")
        let second = self.apiAccount("second")
        var provider = self.legacyDeepSeekProvider(accounts: [first, second])
        provider.activeAccountId = second.id
        provider.pinnedModelIDs.append("user-custom-model")
        provider.cachedModelCatalog = [
            CodexBarOpenRouterModel(id: "user-custom-model", name: "User Custom Model"),
            CodexBarOpenRouterModel(id: "deepseek-flash", name: "My Flash Label"),
        ]
        let gateway = ProviderDefinitionGatewaySpy()
        let authBefore = Data("{\"preserved\":true}".utf8)
        try CodexPaths.writeSecureFile(authBefore, to: CodexPaths.authURL)
        let store = try self.makeStore(active: provider, providers: [provider], chatGateway: gateway)
        XCTAssertTrue(gateway.started)
        let activeBefore = store.config.active

        try store.migrateProviderToResponses(providerID: provider.id)

        let updated = try XCTUnwrap(store.config.providers.first(where: { $0.id == provider.id }))
        XCTAssertEqual(updated.accounts, provider.accounts)
        XCTAssertEqual(updated.activeAccountId, second.id)
        XCTAssertEqual(updated.id, provider.id)
        XCTAssertEqual(updated.label, provider.label)
        XCTAssertEqual(updated.wireAPI, .responses)
        XCTAssertEqual(updated.baseURL, "https://api.deepseek.com")
        XCTAssertEqual(updated.compatibleEffectiveModelID, "deepseek-flash")
        XCTAssertEqual(updated.defaultModel, "deepseek-flash")
        XCTAssertEqual(updated.pinnedModelIDs, ["deepseek-chat", "user-custom-model", "deepseek-flash"])
        XCTAssertEqual(Array(updated.cachedModelCatalog.prefix(2)), provider.cachedModelCatalog)
        XCTAssertEqual(updated.cachedModelCatalog.filter { $0.id == "deepseek-flash" }.count, 1)
        XCTAssertTrue(updated.cachedModelCatalog.contains { $0.id == "deepseek-v4-pro" })
        XCTAssertEqual(store.config.active, activeBefore)
        XCTAssertFalse(gateway.started)
        XCTAssertNil(gateway.lastProvider)
        XCTAssertTrue(try self.toml().contains("model = \"deepseek-flash\""))
        XCTAssertFalse(try self.toml().contains("127.0.0.1:1458"))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authBefore)
    }

    func testResponsesMigrationRefreshesInactiveDefinitionWithoutChangingOAuth() throws {
        let oauth = try self.oauthProvider()
        let provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("inactive")])
        let store = try self.makeStore(active: oauth, providers: [oauth, provider])
        let authBefore = try Data(contentsOf: CodexPaths.authURL)
        let activeBefore = store.config.active

        try store.migrateProviderToResponses(providerID: provider.id)

        XCTAssertEqual(store.config.active, activeBefore)
        XCTAssertTrue(try self.toml().contains("model_provider = \"openai\""))
        XCTAssertTrue(try self.toml().contains("base_url = \"https://api.deepseek.com\""))
        XCTAssertFalse(try self.toml().contains("127.0.0.1:1458"))
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), authBefore)
    }

    func testResponsesMigrationRefreshesHybridTargetAndPreservesItsAccount() throws {
        let oauth = try self.oauthProvider()
        let first = self.apiAccount("first")
        let target = self.apiAccount("target")
        let provider = self.legacyDeepSeekProvider(accounts: [first, target])
        let hybrid = CodexBarHybridTargetSelection(providerId: provider.id, accountId: target.id)
        let gateway = ProviderDefinitionGatewaySpy()
        let store = try self.makeStore(
            active: oauth, providers: [oauth, provider], hybridTarget: hybrid, chatGateway: gateway
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
        XCTAssertTrue(gateway.started)

        try store.migrateProviderToResponses(providerID: provider.id)

        XCTAssertEqual(store.config.openAI.hybridTargetSelection, hybrid)
        XCTAssertFalse(gateway.started)
        XCTAssertTrue(try self.toml().contains("test-key-target"))
        XCTAssertTrue(try self.toml().contains("model = \"deepseek-flash\""))
        XCTAssertFalse(try self.toml().contains("127.0.0.1:1458"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: CodexPaths.authURL.path))
    }

    func testResponsesMigrationProposalsUseOfficialEndpointsAndPreserveKnownModels() {
        var provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("account")])
        provider.presetID = nil
        provider.selectedModelID = "deepseek-v4-pro"
        XCTAssertEqual(CodexBarProviderResponsesMigration.proposal(for: provider)?.modelID, "deepseek-v4-pro")

        for (url, expectedBaseURL, expectedModel) in [
            ("https://api.deepseek.com/v1/", "https://api.deepseek.com", "deepseek-flash"),
            ("https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/v1", "glm-5.3"),
            ("https://open.bigmodel.cn/api/v1", "https://open.bigmodel.cn/api/v1", "glm-5.3"),
            ("https://router.requesty.ai/v1", "https://router.requesty.ai/v1", "openai-responses/gpt-5"),
        ] {
            provider.baseURL = url
            provider.selectedModelID = "legacy-model"
            let proposal = CodexBarProviderResponsesMigration.proposal(for: provider)
            XCTAssertEqual(proposal?.baseURL, expectedBaseURL)
            XCTAssertEqual(proposal?.modelID, expectedModel)
        }
        provider.wireAPI = .responses
        XCTAssertNil(CodexBarProviderResponsesMigration.proposal(for: provider))
    }

    func testResponsesMigrationRejectsUnknownEndpointsEvenWithDeepSeekPreset() throws {
        var provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("account")])
        for url in [
            "https://relay.example/v1", "https://api.deepseek.com.evil.example/v1",
            "https://api.deepseek.com/custom", "https://api.deepseek.com/v1?route=custom",
            "https://api.deepseek.com:8443/v1", "http://api.deepseek.com/v1",
            "https://open.bigmodel.cn/api/coding/paas/v4",
        ] {
            provider.baseURL = url
            XCTAssertNil(CodexBarProviderResponsesMigration.proposal(for: provider), url)
        }
        let store = try self.makeStore(active: provider, providers: [provider])
        let previous = try Data(contentsOf: CodexPaths.barConfigURL)
        XCTAssertThrowsError(try store.migrateProviderToResponses(providerID: provider.id))
        XCTAssertEqual(store.config.providers.first, provider)
        XCTAssertEqual(try Data(contentsOf: CodexPaths.barConfigURL), previous)
    }

    func testRepeatedResponsesMigrationDoesNotWriteOrSynchronizeAgain() throws {
        let provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("account")])
        let synchronizer = ProviderMigrationSynchronizer()
        let store = try self.makeStore(active: provider, providers: [provider], syncService: synchronizer)
        try store.migrateProviderToResponses(providerID: provider.id)
        let savedData = try Data(contentsOf: CodexPaths.barConfigURL)
        let syncCount = synchronizer.calls
        let modifiedAt = try FileManager.default.attributesOfItem(atPath: CodexPaths.barConfigURL.path)[.modificationDate] as? Date

        try store.migrateProviderToResponses(providerID: provider.id)

        XCTAssertEqual(synchronizer.calls, syncCount)
        XCTAssertEqual(try Data(contentsOf: CodexPaths.barConfigURL), savedData)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: CodexPaths.barConfigURL.path)[.modificationDate] as? Date, modifiedAt)
    }

    func testFailedResponsesMigrationRestoresSavedAndPublishedConfiguration() throws {
        for activeThirdParty in [false, true] {
            let oauth = try self.oauthProvider()
            let provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("account")])
            let synchronizer = ProviderMigrationSynchronizer()
            let gateway = ProviderDefinitionGatewaySpy()
            let store = try self.makeStore(
                active: activeThirdParty ? provider : oauth,
                providers: [oauth, provider], syncService: synchronizer, chatGateway: gateway
            )
            let previous = store.config
            let savedData = try Data(contentsOf: CodexPaths.barConfigURL)
            let tomlBefore = try self.toml()
            let gatewayWasStarted = gateway.started
            synchronizer.failWrites = true

            XCTAssertThrowsError(try store.migrateProviderToResponses(providerID: provider.id))

            XCTAssertEqual(store.config.providers, previous.providers)
            XCTAssertEqual(store.config.active, previous.active)
            XCTAssertEqual(store.config.openAI.hybridTargetSelection, previous.openAI.hybridTargetSelection)
            XCTAssertEqual(try Data(contentsOf: CodexPaths.barConfigURL), savedData)
            XCTAssertEqual(try self.toml(), tomlBefore)
            XCTAssertEqual(gateway.started, gatewayWasStarted)
        }
    }

    func testDeepSeekCompatibilityDetectionDoesNotTrustHostSuffixes() {
        XCTAssertTrue(CodexBarProviderCompatibility.isDeepSeek(presetID: "deepseek", baseURL: "https://relay.example"))
        XCTAssertTrue(CodexBarProviderCompatibility.isDeepSeek(presetID: nil, baseURL: "https://api.deepseek.com/v1"))
        XCTAssertTrue(CodexBarProviderCompatibility.isDeepSeek(presetID: nil, baseURL: " \nhttps://api.deepseek.com/v1\t "))
        XCTAssertFalse(CodexBarProviderCompatibility.isDeepSeek(presetID: nil, baseURL: "https://api.deepseek.com.evil.example"))
        XCTAssertFalse(CodexBarProviderCompatibility.isDeepSeek(presetID: nil, baseURL: " https://api.deepseek.com.evil.example \n"))
        XCTAssertFalse(CodexBarProviderCompatibility.isDeepSeek(presetID: nil, baseURL: "https://api.deepseek.com@evil.example"))
    }

    func testResponsesMigrationPreservesExternallyRefreshedFixedOAuthIdentity() throws {
        for failSync in [false, true] {
            if FileManager.default.fileExists(atPath: CodexPaths.authURL.path) {
                try FileManager.default.removeItem(at: CodexPaths.authURL)
            }
            let oauth = try self.oauthProvider()
            let identity = try XCTUnwrap(oauth.activeAccount)
            let provider = self.legacyDeepSeekProvider(accounts: [self.apiAccount("target")])
            let synchronizer = ProviderMigrationSynchronizer()
            let store = try self.makeStore(
                active: provider, providers: [oauth, provider],
                remoteConnectionAccountID: identity.id, syncService: synchronizer
            )
            let previousProviders = store.config.providers
            let previousSavedConfig = try Data(contentsOf: CodexPaths.barConfigURL)
            let refreshAt = Date(timeIntervalSinceNow: 600)
            let refreshed = try self.makeOAuthAccount(
                accountID: identity.id, email: "test@example.invalid",
                refreshToken: "test-externally-refreshed-token",
                accessTokenExpiresAt: Date(timeIntervalSinceNow: 7_200),
                tokenLastRefreshAt: refreshAt
            )
            try self.writeAuthJSON(
                accessToken: refreshed.accessToken, refreshToken: refreshed.refreshToken,
                idToken: refreshed.idToken, remoteAccountID: refreshed.remoteAccountId,
                lastRefresh: refreshAt
            )
            let refreshedAuthData = try Data(contentsOf: CodexPaths.authURL)
            synchronizer.failWrites = failSync

            if failSync {
                XCTAssertThrowsError(try store.migrateProviderToResponses(providerID: provider.id))
                XCTAssertEqual(store.config.providers, previousProviders)
                XCTAssertEqual(try Data(contentsOf: CodexPaths.barConfigURL), previousSavedConfig)
                XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), refreshedAuthData)
            } else {
                try store.migrateProviderToResponses(providerID: provider.id)
                let current = try XCTUnwrap(store.config.remoteConnectionAccount())
                let saved = try XCTUnwrap(CodexBarConfigStore().load().remoteConnectionAccount())
                let authTokens = try XCTUnwrap(self.readAuthJSON()["tokens"] as? [String: Any])
                XCTAssertEqual(current.accessToken, refreshed.accessToken)
                XCTAssertEqual(current.refreshToken, refreshed.refreshToken)
                XCTAssertEqual(saved.accessToken, refreshed.accessToken)
                XCTAssertEqual(saved.refreshToken, refreshed.refreshToken)
                XCTAssertEqual(authTokens["access_token"] as? String, refreshed.accessToken)
                XCTAssertEqual(authTokens["refresh_token"] as? String, refreshed.refreshToken)
            }
        }
    }

    func testExplicitThirdPartySelectionOverridesOldTargetAndRollsBackOnFailure() throws {
        let oauth = try self.oauthProvider()
        let provider = self.compatibleProvider(accounts: [self.apiAccount("a"), self.apiAccount("b")])
        let sync = ProviderMigrationSynchronizer()
        let store = try self.makeStore(active: oauth, providers: [oauth, provider],
            hybridTarget: .init(providerId: oauth.id), syncService: sync)
        try store.activateCustomProvider(providerID: provider.id, accountID: "a")
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id, "a")
        XCTAssertNil(store.config.openAI.hybridTargetSelection)
        XCTAssertEqual(SwitchJournalStore().activationHistory().last?.providerID, provider.id)
        let before = try self.toml()
        sync.failWrites = true
        XCTAssertThrowsError(try store.activateCustomProvider(providerID: provider.id, accountID: "b"))
        XCTAssertEqual(try self.toml(), before)
        XCTAssertEqual(try CodexBarConfigStore().load().active.accountId, "a")
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id, "a")
    }

    func testLegacyBridgeReplacesAuthenticationAndModelWithoutForwardingIdentity() throws {
        let provider = self.compatibleProvider(accounts: [self.apiAccount("a")])
        let store = try self.makeStore(active: provider, providers: [provider])
        let route = try LegacyThreadRoute(XCTUnwrap(store.resolvedRoute))
        let input = ParsedGatewayRequest(method: "POST", path: route.prefix + "/responses",
            headers: ["authorization": "Bearer fixture-only", "chatgpt-account-id": "fixture", "cookie": "fixture"],
            body: Data(#"{"model":"old","service_tier":"priority","input":"hello"}"#.utf8))
        let output = try route.upstream(input)
        XCTAssertEqual(output.url?.absoluteString, "https://example.invalid/v1/responses")
        XCTAssertEqual(output.value(forHTTPHeaderField: "Authorization"), "Bearer test-key-a")
        XCTAssertNil(output.value(forHTTPHeaderField: "ChatGPT-Account-ID"))
        XCTAssertNil(output.value(forHTTPHeaderField: "Cookie"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(output.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "vendor-model")
        XCTAssertNil(body["service_tier"])
        XCTAssertThrowsError(try route.upstream(.init(method: "POST", path: "/v1/responses", headers: [:], body: input.body)))
    }

    func testSelectingCompatibleAccountInAggregateModeDoesNotRevertToOpenAI() throws {
        let oauth = try self.oauthProvider()
        let provider = self.compatibleProvider(accounts: [self.apiAccount("a")])
        let store = try self.makeStore(active: oauth, providers: [oauth, provider])
        try store.updateOpenAIAccountUsageMode(.aggregateGateway)
        try store.activateCustomProvider(providerID: provider.id, accountID: "a")
        XCTAssertEqual(store.resolvedRoute?.targetProvider.id, provider.id)
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id, "a")
        XCTAssertFalse(try self.toml().contains("chatgpt.com/backend-api/codex"))
        XCTAssertThrowsError(try store.activate(XCTUnwrap(store.accounts.first), automatic: true))
        try store.updateOpenAIAccountUsageMode(.switchAccount)
        XCTAssertEqual(store.resolvedRoute?.targetProvider.id, provider.id)
        try store.activate(XCTUnwrap(store.accounts.first))
        XCTAssertEqual(store.resolvedRoute?.targetProvider.id, oauth.id)
        XCTAssertFalse(try self.toml().contains("/alk/"))
    }

    func testLiveSwitchKeepsOriginalTargetUntilDesktopRestarts() throws {
        let oauth = try oauthProvider()
        let provider = compatibleProvider(accounts: [apiAccount("a"), apiAccount("b")])
        try writeConfig(.init(active: .init(providerId: oauth.id, accountId: oauth.activeAccountId),
                              providers: [oauth, provider]))
        var pids: Set<pid_t> = [1234]
        let sync = ProviderMigrationSynchronizer()
        func load() -> TokenStore {
            TokenStore(syncService: sync, openAIAccountGatewayService: ProviderDefinitionOpenAIGatewayStub(),
                       codexRunningProcessIDs: { pids })
        }
        let store = load()
        sync.failWrites = true
        XCTAssertThrowsError(try store.activateCustomProvider(providerID: provider.id, accountID: "a"))
        XCTAssertNil(store.pendingDesktopRoute)
        sync.failWrites = false
        try store.activateCustomProvider(providerID: provider.id, accountID: "a")
        try store.activateCustomProvider(providerID: provider.id, accountID: "b")
        XCTAssertEqual(store.pendingDesktopRoute?.providerID, oauth.id)
        XCTAssertEqual(try CodexBarConfigStore().load().active.accountId, "b")
        let reopened = load()
        XCTAssertEqual(reopened.pendingDesktopRoute, store.pendingDesktopRoute)
        pids = []
        reopened.refreshDesktopRoute()
        XCTAssertNotNil(reopened.pendingDesktopRoute)
        pids = [5678]
        reopened.refreshDesktopRoute()
        XCTAssertNil(reopened.pendingDesktopRoute)
        try reopened.setOfficialPoolEnabled(true)
        XCTAssertEqual(reopened.pendingDesktopRoute?.accountID, "b")
        XCTAssertTrue(reopened.isOfficialPoolSelected)
        pids = [6789]
        reopened.refreshDesktopRoute()
        XCTAssertNil(reopened.pendingDesktopRoute)
    }

    func testObservedRequestTargetsAreSeparatedByEndpointAndStatus() throws {
        try CodexPaths.ensureDirectories()
        let direct = URL(string: "https://third.invalid/v1")!
        let bridge = URL(string: "http://127.0.0.1:1456/alk/mock/v1")!
        let inputs = [(direct.absoluteString, 200), (bridge.absoluteString, 200),
                      ("https://chatgpt.com/backend-api/codex", 200), ("https://third.invalid/other", 200),
                      (direct.absoluteString, 429)]
        try RuntimeSQLiteFixtureSupport.writeLogsDatabase(at: CodexPaths.logsSQLiteURL, logs:
            inputs.map { url, status in
                .init(threadID: "fixture", timestamp: 100, target: "codex_http_client::client",
                      body: "trace method=POST url=\(url)/responses status=\(status) OK")
            })
        let result = RouteObservation.read(dbURL: CodexPaths.logsSQLiteURL, since: Date(timeIntervalSince1970: 99),
                                           direct: direct, bridge: bridge)
        let old = try XCTUnwrap(URL(string: "https://third.invalid/other"))
        let pending = RouteObservation.readSample(dbURL: CodexPaths.logsSQLiteURL, since: Date(timeIntervalSince1970: 99),
                                                  direct: direct, bridge: bridge, previous: old).counts
        XCTAssertEqual(pending.previous, 1)
        XCTAssertEqual(pending.direct, 1)
        XCTAssertEqual(pending.localGateway, 1)
        XCTAssertEqual(pending.official, 1)
        XCTAssertEqual(pending.failed, 1)
        XCTAssertEqual(result, RouteObservation(direct: 1, bridge: 1, official: 1, other: 1, failed: 1, available: true))
    }

    func testUnpinnedRelayPreservesLoginWithoutEnforcingIt() throws {
        let oauth = try oauthProvider()
        let relay = compatibleProvider(accounts: [apiAccount("a")])
        let store = try makeStore(active: relay, providers: [oauth, relay], remoteConnectionAccountID: oauth.activeAccountId)
        let before = try Data(contentsOf: CodexPaths.authURL)
        let settings = SettingsWindowCoordinator(config: store.config, accounts: store.accounts, historicalModels: [])
        settings.update(\.remoteConnectionAccountID, to: nil, field: .remoteConnectionAccountID)
        _ = try settings.save(using: store)
        store.load()
        XCTAssertNil(store.config.openAI.remoteConnectionAccountID)
        XCTAssertEqual(store.resolvedRoute?.targetProvider.id, relay.id)
        XCTAssertEqual(try Data(contentsOf: CodexPaths.authURL), before)
        try CodexPaths.writeSecureFile(Data("{}".utf8), to: CodexPaths.authURL)
        store.verifySavedRoute()
        XCTAssertFalse(store.routeFileMismatch)
        settings.update(\.remoteConnectionAccountID, to: oauth.activeAccountId, field: .remoteConnectionAccountID)
        _ = try settings.save(using: store)
        try CodexPaths.writeSecureFile(Data("{}".utf8), to: CodexPaths.authURL)
        store.verifySavedRoute()
        XCTAssertTrue(store.routeFileMismatch)
    }

    func testIgnoredLoginWriteRollsBackPin() throws {
        let oauth = try oauthProvider()
        let relay = compatibleProvider(accounts: [apiAccount("a")])
        let sync = CodexSyncService(writeSecureFile: { data, url in
            if url != CodexPaths.authURL { try CodexPaths.writeSecureFile(data, to: url) }
        })
        let store = try makeStore(active: relay, providers: [oauth, relay], syncService: sync)
        let settings = SettingsWindowCoordinator(config: store.config, accounts: store.accounts, historicalModels: [])
        settings.update(\.remoteConnectionAccountID, to: oauth.activeAccountId, field: .remoteConnectionAccountID)
        XCTAssertThrowsError(try settings.save(using: store)) { error in
            XCTAssertEqual(error as? CodexSyncError, .loginMismatch)
        }
        XCTAssertTrue(settings.hasChanges)
        XCTAssertNil(store.config.openAI.remoteConnectionAccountID)
        XCTAssertNil(try CodexBarConfigStore().load().openAI.remoteConnectionAccountID)
    }

    func testManualPoolRoundTripsAndRollback() throws {
        let oauth = try oauthProvider()
        let relay = compatibleProvider(accounts: [apiAccount("a"),apiAccount("b")])
        var second = compatibleProvider(accounts: [apiAccount("c")])
        second.id = "relay-two"
        second.baseURL = "https://second.invalid/v1"
        try writeConfig(.init(active:.init(providerId:oauth.id, accountId:oauth.activeAccountId), providers:[oauth,relay,second]))
        var running: Set<pid_t> = [100]
        let sync = ProviderMigrationSynchronizer()
        func reload() -> TokenStore {
            TokenStore(syncService:sync,openAIAccountGatewayService:ProviderDefinitionOpenAIGatewayStub(),
                       codexRunningProcessIDs:{ running },loadServiceTierCatalog:{ nil })
        }
        var store = reload()
        let manual = try XCTUnwrap(store.accounts.first)
        var count = 0
        func verify(_ id:String, _ auto:Bool = false) throws {
            count += 1
            let saved = try CodexBarConfigStore().load()
            let disk = try CodexRouteResolver.resolve(config:saved)
            let expected = id == "openai-test" ? oauth.id : id == "c" ? second.id : relay.id
            XCTAssertTrue(CodexSyncService().matchesRoute(disk, config: saved))
            XCTAssertEqual(disk.targetAccount.id,id)
            XCTAssertEqual(disk.targetProvider.id,expected)
            XCTAssertEqual(store.resolvedRoute?.targetAccount.id,id)
            XCTAssertEqual(store.isOfficialPoolSelected,auto)
            XCTAssertEqual(disk.routesOpenAITargetThroughGateway,auto)
            let text = try toml()
            if expected == oauth.id {
                XCTAssertEqual(text.contains("openai_base_url = "),auto)
                XCTAssertFalse(text.contains("/alk/"))
                XCTAssertTrue(text.contains("model_provider = \"openai\"") || text.contains("model_provider = \"codexbar.openai-oauth\""))
            } else {
                XCTAssertTrue(text.contains("model_provider = \"codexbar.\(expected)\""))
                XCTAssertTrue(text.contains("/alk/"))
                XCTAssertTrue(text.contains("test-key-" + id))
            }
        }
        func relayTo(_ id:String) throws {
            try store.activateCustomProvider(providerID: id == "c" ? second.id : relay.id, accountID:id)
            try verify(id)
        }
        func toggle(_ enabled: Bool, _ expected: String = "openai-test") throws {
            try store.setOfficialPoolEnabled(enabled)
            try verify(expected,enabled)
        }
        try toggle(true)
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,manual.accountId)
        try toggle(false)
        XCTAssertNil(store.pendingDesktopRoute)
        XCTAssertTrue(store.legacyPoolActive)
        running = [101]
        store.refreshDesktopRoute()
        XCTAssertFalse(store.legacyPoolActive)
        try relayTo("a")
        try store.activate(manual)
        try verify("openai-test")
        XCTAssertNil(store.pendingDesktopRoute)
        running = []
        try relayTo("a")
        running = [300]
        try relayTo("b")
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,"a")
        XCTAssertTrue(AccountTraffic.current.allowsSelection(saved:false))
        XCTAssertFalse(AccountTraffic.idle.allowsSelection(saved:true))
        XCTAssertTrue(AccountTraffic.warning("429").allowsSelection(saved:true))
        try relayTo("a")
        XCTAssertNil(store.pendingDesktopRoute)
        XCTAssertFalse(FileManager.default.fileExists(atPath:DesktopRouteSnapshot.file.path))
        try relayTo("c")
        try toggle(true)
        store = reload()
        try toggle(false,"c")
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,"a")
        try relayTo("a")
        store = reload()
        XCTAssertNil(store.pendingDesktopRoute)
        try verify("a")
        for _ in 0..<10 {
            try relayTo("b")
            try relayTo("c")
            try toggle(true)
            try toggle(false,"c")
            try relayTo("a")
            XCTAssertNil(store.pendingDesktopRoute)
        }
        sync.failWrites = true
        XCTAssertThrowsError(try store.setOfficialPoolEnabled(true))
        sync.failWrites = false
        try verify("a")
        XCTAssertNil(store.pendingDesktopRoute)
        try toggle(true)
        sync.failWrites = true
        XCTAssertThrowsError(try store.setOfficialPoolEnabled(false))
        sync.failWrites = false
        try verify("openai-test",true)
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,"a")
        try toggle(false,"a")
        XCTAssertNil(store.pendingDesktopRoute)
        XCTAssertFalse(store.legacyPoolActive)
        XCTAssertGreaterThan(count,60)
        let saved = try CodexBarConfigStore().load()
        let route = try CodexRouteResolver.resolve(config: saved)
        try CodexPaths.writeSecureFile(Data("model_provider = \"openai\"".utf8), to: CodexPaths.configTomlURL)
        XCTAssertFalse(CodexSyncService().matchesRoute(route, config: saved))
    }

    private func legacyDeepSeekProvider(accounts: [CodexBarProviderAccount]) -> CodexBarProvider {
        var provider = self.compatibleProvider(accounts: accounts, wireAPI: .chat)
        provider.presetID = "deepseek"
        provider.baseURL = "https://api.deepseek.com/v1"
        provider.defaultModel = "deepseek-chat"
        provider.selectedModelID = "deepseek-chat"
        provider.pinnedModelIDs = ["deepseek-chat"]
        return provider
    }

    private func apiAccount(_ id: String) -> CodexBarProviderAccount {
        CodexBarProviderAccount(id: id, kind: .apiKey, label: id, apiKey: "test-key-\(id)")
    }

    private func compatibleProvider(
        accounts: [CodexBarProviderAccount],
        wireAPI: CodexBarWireAPI = .responses
    ) -> CodexBarProvider {
        CodexBarProvider(
            id: "compatible", kind: .openAICompatible, label: "Compatible",
            baseURL: "https://example.invalid/v1", wireAPI: wireAPI,
            defaultModel: "vendor-model", selectedModelID: "vendor-model",
            activeAccountId: accounts.first?.id, accounts: accounts
        )
    }

    private func oauthProvider() throws -> CodexBarProvider {
        let account = CodexBarProviderAccount.fromTokenAccount(
            try self.makeOAuthAccount(accountID: "openai-test", email: "test@example.invalid"),
            existingID: "openai-test"
        )
        return CodexBarProvider(
            id: "openai-oauth", kind: .openAIOAuth, label: "OpenAI",
            activeAccountId: account.id, accounts: [account]
        )
    }

    private func makeStore(
        active: CodexBarProvider,
        providers: [CodexBarProvider],
        hybridTarget: CodexBarHybridTargetSelection? = nil,
        remoteConnectionAccountID: String? = nil,
        syncService: any CodexSynchronizing = CodexSyncService(),
        chatGateway: ProviderDefinitionGatewaySpy = ProviderDefinitionGatewaySpy()
    ) throws -> TokenStore {
        try self.writeConfig(CodexBarConfig(
            active: CodexBarActiveSelection(providerId: active.id, accountId: active.activeAccountId),
            openAI: CodexBarOpenAISettings(
                accountUsageMode: .switchAccount,
                remoteConnectionAccountID: remoteConnectionAccountID,
                hybridTargetSelection: hybridTarget
            ),
            providers: providers
        ))
        return TokenStore(
            syncService: syncService,
            openAIAccountGatewayService: ProviderDefinitionOpenAIGatewayStub(),
            openRouterGatewayService: ProviderDefinitionGatewaySpy(),
            chatCompletionsGatewayService: chatGateway,
            codexRunningProcessIDs: { [] },
            loadServiceTierCatalog: { nil }
        )
    }

    private func toml() throws -> String {
        try String(contentsOf: CodexPaths.configTomlURL, encoding: .utf8)
    }
}

private final class ProviderMigrationSynchronizer: CodexSynchronizing {
    var calls = 0
    var failWrites = false

    private var service: CodexSyncService {
        CodexSyncService(writeSecureFile: { data, url in
            if self.failWrites, url == CodexPaths.configTomlURL {
                throw CocoaError(.fileWriteNoPermission)
            }
            try CodexPaths.writeSecureFile(data, to: url)
        })
    }

    func synchronize(config: CodexBarConfig) throws {
        self.calls += 1
        try self.service.synchronize(config: config)
    }

    func synchronizeProviderDefinitions(config: CodexBarConfig) throws {
        self.calls += 1
        try self.service.synchronizeProviderDefinitions(config: config)
    }
}

private final class ProviderDefinitionGatewaySpy: OpenRouterGatewayControlling, ChatCompletionsGatewayControlling {
    private(set) var lastProvider: CodexBarProvider?
    private(set) var started = false
    func startIfNeeded() { self.started = true }
    func stop() { self.started = false }
    func updateState(provider: CodexBarProvider?, isActiveProvider: Bool) {
        self.lastProvider = provider
    }
}

private final class ProviderDefinitionOpenAIGatewayStub: OpenAIAccountGatewayControlling {
    func startIfNeeded() {}
    func stop() {}
    func updateState(
        accounts: [TokenAccount],
        quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings,
        accountUsageMode: CodexBarOpenAIAccountUsageMode,
        reserveActiveAccountQuota: Bool,
        reserveActiveAccountQuotaPercent: Int,
        loginPolicy: PoolLoginPolicy,
        defaultProxy: OpenAIAccountGatewayConfiguredProxy?,
        proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy]
    ) {}
    func currentRoutedAccountID() -> String? { nil }
    func stickyBindingsSnapshot() -> [OpenAIAggregateStickyBindingSnapshot] { [] }
    func clearStickyBinding(threadID: String) -> Bool { false }
}
