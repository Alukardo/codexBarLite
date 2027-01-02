import AppKit
import Combine
import Foundation

struct OpenAIAccountSettingsUpdate: Equatable {
    var accountOrder: [String]
    var accountUsageMode: CodexBarOpenAIAccountUsageMode
    var accountOrderingMode: CodexBarOpenAIAccountOrderingMode
    var manualActivationBehavior: CodexBarOpenAIManualActivationBehavior
    var remoteConnectionAccountID: String?
    var hybridTargetSelection: CodexBarHybridTargetSelection?
    var aggregateGatewayProxyURL: String? = nil
    var reserveActiveAccountQuota: Bool = false
    var reserveActiveAccountQuotaPercent: Int = 5
    var showsQuotaWindowStart: Bool = false
    var webSocketSupportOverride: CodexWebSocketSupportOverride = .automatic
}

struct OpenAIUsageSettingsUpdate: Equatable {
    var usageDisplayMode: CodexBarUsageDisplayMode
    var showsMenuBarUsageText: Bool
    var plusRelativeWeight: Double
    var proRelativeToPlusMultiplier: Double
    var teamRelativeToPlusMultiplier: Double
}

struct ModelPricingSettingsUpdate: Equatable {
    var upserts: [String: CodexBarModelPricing]
    var removals: [String]
}

struct DesktopSettingsUpdate: Equatable {
    var preferredCodexAppPath: String?
}

struct GlobalSettingsUpdate: Equatable {
    var defaultModel: String
    var reviewModel: String
    var reasoningEffort: String
    var serviceTier: String
    var modelContextWindows: [String: Int]? = nil
}

struct SettingsSaveRequests: Equatable {
    var global: GlobalSettingsUpdate?
    var openAIAccount: OpenAIAccountSettingsUpdate?
    var openAIUsage: OpenAIUsageSettingsUpdate?
    var modelPricing: ModelPricingSettingsUpdate?
    var desktop: DesktopSettingsUpdate?

    init(
        global: GlobalSettingsUpdate? = nil,
        openAIAccount: OpenAIAccountSettingsUpdate? = nil,
        openAIUsage: OpenAIUsageSettingsUpdate? = nil,
        modelPricing: ModelPricingSettingsUpdate? = nil,
        desktop: DesktopSettingsUpdate? = nil
    ) {
        self.global = global
        self.openAIAccount = openAIAccount
        self.openAIUsage = openAIUsage
        self.modelPricing = modelPricing
        self.desktop = desktop
    }

    var isEmpty: Bool {
        self.global == nil &&
        self.openAIAccount == nil &&
        self.openAIUsage == nil &&
        self.modelPricing == nil &&
        self.desktop == nil
    }
}

struct OpenRouterModelCatalogSnapshot: Equatable {
    var models: [CodexBarOpenRouterModel]
    var fetchedAt: Date
}

protocol OpenRouterModelCatalogFetching {
    func fetchCatalog(apiKey: String) async throws -> OpenRouterModelCatalogSnapshot
}

struct OpenRouterModelCatalogService: OpenRouterModelCatalogFetching {
    private struct ModelsResponse: Decodable {
        struct Model: Decodable {
            let id: String
            let name: String?
        }

        let data: [Model]
    }

    private let urlSession: URLSession
    private let now: () -> Date

    init(
        urlSession: URLSession? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.urlSession = urlSession ?? URLSession(configuration: .ephemeral)
        self.now = now
    }

    func fetchCatalog(apiKey: String) async throws -> OpenRouterModelCatalogSnapshot {
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedAPIKey.isEmpty == false else {
            throw TokenStoreError.invalidInput
        }

        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(trimmedAPIKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await self.urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
        let models = decoded.data
            .map { CodexBarOpenRouterModel(id: $0.id, name: $0.name) }
            .filter { $0.id.isEmpty == false }
            .sorted { lhs, rhs in
                let left = lhs.name.lowercased()
                let right = rhs.name.lowercased()
                if left == right {
                    return lhs.id.localizedCaseInsensitiveCompare(rhs.id) == .orderedAscending
                }
                return left.localizedCaseInsensitiveCompare(right) == .orderedAscending
            }

        return OpenRouterModelCatalogSnapshot(models: models, fetchedAt: self.now())
    }
}

// Only identifiers are saved. Never persist OAuth credentials, keys or request URLs here.
struct DesktopRouteSnapshot: Codable, Equatable {
    let providerID: String
    let accountID: String
    let pool: Bool
    var processes: Set<pid_t>
    // nil for snapshots created before login changes were tracked.
    struct Login: Codable, Equatable {
        let pinned: Bool
        let accountID: String?

        init(_ route: ResolvedCodexRoute) {
            pinned = route.usesFixedOAuthIdentity
            accountID = route.authAccount.kind == .oauthTokens ? route.authAccount.id : nil
        }
    }
    var login: Login?

    func matchesTarget(_ route: ResolvedCodexRoute) -> Bool {
        let usesPool = route.mode == .aggregateGateway && route.routesOpenAITargetThroughGateway
        return providerID == route.targetProvider.id && pool == usesPool && (pool || accountID == route.targetAccount.id)
    }

    static let reminderKey = "codexbar.remindAfterRouteSwitch"
    static var file: URL { CodexPaths.codexBarRoot.appendingPathComponent("pending-desktop-route.json") }
}

final class TokenStore: ObservableObject {
    static let shared = TokenStore()
    private let requireDesktopExit: Bool

    var resolvedRoute: ResolvedCodexRoute? { try? CodexRouteResolver.resolve(config: self.config) }
    @Published private(set) var routeIssue: String?
    @Published private(set) var routeChangedAt = Date()
    @Published private(set) var historicalModels: [String] = []

    var isRouteListenerReady: Bool { self.openAIAccountGatewayService.isRouteListenerReady }
    @Published private(set) var pendingDesktopRoute: DesktopRouteSnapshot?

    // An identity-only change must not freeze live pool traffic on the previous account.
    var pendingTargetChange: DesktopRouteSnapshot? {
        guard let pendingDesktopRoute, let route = resolvedRoute,
              pendingDesktopRoute.matchesTarget(route) else { return pendingDesktopRoute }
        return nil
    }

    private func setPendingRoute(_ value: DesktopRouteSnapshot?) {
        guard value != pendingDesktopRoute else { return }
        pendingDesktopRoute = value
        do {
            if let value {
                try CodexPaths.writeSecureFile(JSONEncoder().encode(value), to: DesktopRouteSnapshot.file)
            } else if FileManager.default.fileExists(atPath: DesktopRouteSnapshot.file.path) {
                try FileManager.default.removeItem(at: DesktopRouteSnapshot.file)
            }
        } catch {
            routeIssue = L.zh ? "无法保存重启提醒，请重启 Codex 刷新状态。" : "Could not save reminder. Restart Codex to refresh."
        }
    }

    // A lease keeps already connected clients alive. It is not a new manual selection.
    @Published private(set) var legacyPoolActive = false

    private func reconciledDesktopRoute(_ snapshot: DesktopRouteSnapshot?, running: Set<pid_t>) -> DesktopRouteSnapshot? {
        guard var snapshot else { return nil }
        snapshot.processes.formIntersection(running)
        if !running.isEmpty && snapshot.processes.isEmpty { return nil }
        if let route = resolvedRoute, snapshot.matchesTarget(route),
           snapshot.login == nil || snapshot.login == DesktopRouteSnapshot.Login(route) { return nil }
        return snapshot
    }

    @Published private(set) var routeFileMismatch = false

    func verifySavedRoute() {
        guard let sync = syncService as? CodexSyncService, let route = resolvedRoute else { return }
        let mismatch = !sync.matchesRoute(route, config: config)
        if routeFileMismatch != mismatch { routeFileMismatch = mismatch }
    }

    func refreshDesktopRoute() {
        if !aggregateGatewayLeaseProcessIDs.isEmpty && refreshAggregateGatewayLeaseState() {
            pushPublishedState()
        }
        guard let pending = pendingDesktopRoute else { return }
        let next = reconciledDesktopRoute(pending, running: codexRunningProcessIDs())
        setPendingRoute(next)
        if next == nil { routeChangedAt = Date() }
    }

    private func desktopSnapshot(before previous: CodexBarConfig) -> DesktopRouteSnapshot? {
        guard requireDesktopExit else { return nil }
        let running = codexRunningProcessIDs()
        // Resolve against the original running client before considering the intermediate
        // saved selection. Returning to the original must not create a reverse transition.
        if let pending = pendingDesktopRoute,
           running.isEmpty || !pending.processes.isDisjoint(with: running) {
            return reconciledDesktopRoute(pending, running: running)
        }
        guard !running.isEmpty, let old = try? CodexRouteResolver.resolve(config: previous),
              resolvedRoute != nil else { return nil }
        let pool = old.mode == .aggregateGateway && old.routesOpenAITargetThroughGateway
        let original = DesktopRouteSnapshot(providerID: old.targetProvider.id,
                                             accountID: pool ? (aggregateRoutedAccountID ?? "") : old.targetAccount.id,
                                             pool: pool, processes: running, login: .init(old))
        return reconciledDesktopRoute(original, running: running)
    }

    func isSavedTarget(providerID: String?, accountID: String) -> Bool {
        guard let route = resolvedRoute else { return false }
        return providerID == route.targetProvider.id && accountID == route.targetAccount.id
    }

    // Keep the exit guard for destructive provider removal and credential/endpoint edits.
    private func checkTransition(from previous: CodexBarConfig, to updated: CodexBarConfig) throws {
        let old = try? CodexRouteResolver.resolve(config: previous)
        let next = try? CodexRouteResolver.resolve(config: updated)
        guard [old, next].compactMap({ $0 }).contains(where: { $0.targetProvider.kind != .openAIOAuth }) else { return }
        let changed = old?.targetProvider.id != next?.targetProvider.id ||
            old?.targetAccount.id != next?.targetAccount.id ||
            old?.targetProvider.baseURL != next?.targetProvider.baseURL ||
            old?.targetProvider.wireAPI != next?.targetProvider.wireAPI ||
            old?.targetAccount.apiKey != next?.targetAccount.apiKey
        if changed && self.requireDesktopExit && !self.codexRunningProcessIDs().isEmpty {
            throw TokenStoreError.desktopStillRunning
        }
    }

    private func commitRoute(from previous: CodexBarConfig, sync: Bool = true) throws {
        do {
            let pending = desktopSnapshot(before: previous)
            try self.persist(syncCodex: sync, previousMode: previous.openAI.accountUsageMode,
                             verifyPin: previous.openAI.remoteConnectionAccountID != config.openAI.remoteConnectionAccountID)
            setPendingRoute(pending)
            refreshDesktopRoute()
        } catch {
            self.config = previous
            verifySavedRoute()
            refreshDesktopRoute()
            throw error
        }
    }

    @Published var accounts: [TokenAccount] = []
    @Published private(set) var config: CodexBarConfig
    @Published private(set) var aggregateRoutedAccountID: String?
    /// Codex 模型目录缓存中的服务档位信息；为 `nil` 时菜单退回内置兜底档位。
    @Published private(set) var codexServiceTierCatalog: CodexServiceTierCatalog?

    private let configStore: CodexBarConfigStore
    private let loadServiceTierCatalog: () -> CodexServiceTierCatalog?
    private let syncService: any CodexSynchronizing
    private let switchJournalStore = SwitchJournalStore()
    private let openAIAccountGatewayService: OpenAIAccountGatewayControlling
    private let openRouterGatewayService: OpenRouterGatewayControlling
    private let chatCompletionsGatewayService: ChatCompletionsGatewayControlling
    private let openRouterModelCatalogService: any OpenRouterModelCatalogFetching
    private let openRouterGatewayLeaseStore: OpenRouterGatewayLeaseStoring
    private let aggregateGatewayLeaseStore: OpenAIAggregateGatewayLeaseStoring
    private let aggregateRouteJournalStore: OpenAIAggregateRouteJournalStoring

    private let codexRunningProcessIDs: () -> Set<pid_t>
    private let usageRefreshStateQueue = DispatchQueue(label: "lzl.codexbar.usage-refresh-state")
    private var isRefreshingAllUsage = false
    private var refreshingUsageAccountIDs: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private var openRouterGatewayLeaseSnapshot: OpenRouterGatewayLeaseSnapshot?
    private var openRouterGatewayLeaseTimer: Timer?
    private var aggregateGatewayLeaseProcessIDs: Set<pid_t>
    private var aggregateGatewayLeaseTimer: Timer?
    private var lastPublishedOpenRouterSelected = false

    init(
        requireDesktopExit: Bool = true,
        configStore: CodexBarConfigStore = CodexBarConfigStore(),
        syncService: any CodexSynchronizing = CodexSyncService(),
        openAIAccountGatewayService: OpenAIAccountGatewayControlling = OpenAIAccountGatewayService.shared,
        openRouterGatewayService: OpenRouterGatewayControlling = OpenRouterGatewayService(),
        chatCompletionsGatewayService: ChatCompletionsGatewayControlling = ChatCompletionsGatewayService(),
        openRouterModelCatalogService: any OpenRouterModelCatalogFetching = OpenRouterModelCatalogService(),
        openRouterGatewayLeaseStore: OpenRouterGatewayLeaseStoring = OpenRouterGatewayLeaseStore(),
        aggregateGatewayLeaseStore: OpenAIAggregateGatewayLeaseStoring = OpenAIAggregateGatewayLeaseStore(),
        aggregateRouteJournalStore: OpenAIAggregateRouteJournalStoring = OpenAIAggregateRouteJournalStore(),
        codexRunningProcessIDs: @escaping () -> Set<pid_t> = {
            Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").map(\.processIdentifier))
        },
        loadServiceTierCatalog: @escaping () -> CodexServiceTierCatalog? = {
            CodexServiceTierCatalog.load()
        }
    ) {
        self.requireDesktopExit = requireDesktopExit
        self.configStore = configStore
        self.loadServiceTierCatalog = loadServiceTierCatalog
        self.syncService = syncService
        self.openAIAccountGatewayService = openAIAccountGatewayService
        self.openRouterGatewayService = openRouterGatewayService
        self.chatCompletionsGatewayService = chatCompletionsGatewayService
        self.openRouterModelCatalogService = openRouterModelCatalogService
        self.openRouterGatewayLeaseStore = openRouterGatewayLeaseStore
        self.aggregateGatewayLeaseStore = aggregateGatewayLeaseStore
        self.aggregateRouteJournalStore = aggregateRouteJournalStore
        self.codexRunningProcessIDs = codexRunningProcessIDs
        self.openRouterGatewayLeaseSnapshot = openRouterGatewayLeaseStore.loadLease()
        self.aggregateGatewayLeaseProcessIDs = aggregateGatewayLeaseStore.loadProcessIDs()

        var initialConfig: CodexBarConfig
        if let loaded = try? self.configStore.loadOrMigrate() {
            initialConfig = loaded
        } else {
            initialConfig = CodexBarConfig()
        }
        let clearedLegacySuspensions = initialConfig.clearLegacyUsageEndpointSuspensions()
        let initialCatalog = loadServiceTierCatalog()
        self.codexServiceTierCatalog = initialCatalog
        let adjustedServiceTier = Self.applyCompatibleServiceTier(
            to: &initialConfig,
            catalog: initialCatalog
        )
        self.config = initialConfig
        self.lastPublishedOpenRouterSelected = self.config.activeProvider()?.kind == .openRouter

        if clearedLegacySuspensions || adjustedServiceTier {
            try? self.configStore.save(initialConfig)
        }

        NotificationCenter.default.publisher(for: .openAIAccountGatewayDidRouteAccount)
            .receive(on: RunLoop.main)
            .sink { [weak self] event in
                guard let self, event.object as? OpenAIAccountGatewayControlling === self.openAIAccountGatewayService else { return }
                self.aggregateRoutedAccountID = self.openAIAccountGatewayService.currentRoutedAccountID()
                self.rotatePoolLoginIfNeeded()
            }
            .store(in: &self.cancellables)

        self.publishState()
        self.seedSwitchJournalIfNeeded()
        if self.resolvedRoute != nil {
            do {
                try self.syncService.synchronize(config: self.config)
                if requireDesktopExit, let data = try? Data(contentsOf: DesktopRouteSnapshot.file),
                   let saved = try? JSONDecoder().decode(DesktopRouteSnapshot.self, from: data) {
                    pendingDesktopRoute = saved
                    refreshDesktopRoute()
                }
                rotatePoolLoginIfNeeded()
            } catch { self.routeIssue = "配置同步失败：" + error.localizedDescription }
        } else if self.config.active.providerId != nil || self.config.openAI.hybridTargetSelection != nil {
            self.routeIssue = "无法解析请求目标，请检查供应商和账号。"
        }
    }

    var customProviders: [CodexBarProvider] {
        self.config.providers.filter { $0.kind == .openAICompatible }
    }

    var openRouterProvider: CodexBarProvider? {
        self.config.openRouterProvider()
    }

    var activeProvider: CodexBarProvider? {
        self.config.activeProvider()
    }

    var remoteConnectionAccount: TokenAccount? {
        self.config.remoteConnectionAccount()?.asTokenAccount(isActive: false)
    }

    var remoteConnectionAccounts: [TokenAccount] {
        self.config.remoteConnectionTokenAccounts()
    }

    var activeProviderAccount: CodexBarProviderAccount? {
        self.config.activeAccount()
    }

    var activeModel: String {
        if let route = try? CodexRouteResolver.resolve(config: self.config) {
            return route.effectiveModel
        }
        if let activeProvider = self.config.activeProvider(),
           activeProvider.kind == .openRouter,
           let selectedModelID = activeProvider.openRouterEffectiveModelID {
            return selectedModelID
        }
        return self.config.global.defaultModel
    }

    var aggregateRoutedAccount: TokenAccount? {
        guard let aggregateRoutedAccountID else { return nil }
        return self.accounts.first(where: { $0.accountId == aggregateRoutedAccountID })
    }

    func load() {
        self.reloadCodexServiceTierCatalog()
        if var loaded = try? self.configStore.loadOrMigrate() {
            let preservedNewerQuota = loaded.preserveNewerOAuthQuotaSnapshots(from: self.config)
            let adjustedServiceTier = Self.applyCompatibleServiceTier(
                to: &loaded,
                catalog: self.codexServiceTierCatalog
            )
            self.config = loaded
            if preservedNewerQuota || adjustedServiceTier {
                try? self.configStore.save(loaded)
            }
            if adjustedServiceTier {
                try? self.syncService.synchronize(config: loaded)
            }
            self.publishState()
            self.verifySavedRoute()
            self.refreshDesktopRoute()

        }
    }

    func addOrUpdate(_ account: TokenAccount, reconcileActiveAuth: Bool = true) {
        let result = self.config.upsertOAuthAccount(account, activate: false)
        self.persistIgnoringErrors(syncCodex: result.syncCodex, reconcileActiveAuth: reconcileActiveAuth)
    }

    func remove(_ account: TokenAccount) {
        guard var provider = self.oauthProvider() else { return }
        provider.accounts.removeAll { $0.id == account.accountId }
        self.config.removeOpenAIAccountOrder(accountID: account.accountId)

        if provider.accounts.isEmpty {
            self.config.providers.removeAll { $0.id == provider.id }
            if self.config.active.providerId == provider.id {
                let fallback = self.config.providers.first
                self.config.active.providerId = fallback?.id
                self.config.active.accountId = fallback?.activeAccount?.id
            }
        } else {
            if provider.activeAccountId == account.accountId {
                provider.activeAccountId = provider.accounts.first?.id
            }
            if self.config.active.providerId == provider.id && self.config.active.accountId == account.accountId {
                self.config.active.accountId = provider.activeAccountId
            }
            self.upsertProvider(provider)
        }

        self.config.normalizeOpenAIAccountOrder()
        self.persistIgnoringErrors(syncCodex: self.config.active.providerId == provider.id)
    }

    func activate(
        _ account: TokenAccount,
        reason: AutoRoutingSwitchReason = .manual,
        automatic: Bool = false,
        forced: Bool = false,
        protectedByManualGrace: Bool = false
    ) throws {
        if (automatic || reason.isAutomatic), self.resolvedRoute?.targetProvider.kind != .openAIOAuth { throw TokenStoreError.invalidInput }
        let previousAccountID = self.activeAccount()?.accountId
        // auth.json 属于当前实际登录身份；Reserve 和固定 OAuth 身份可能与基础账号不同。
        // 必须在改路由前吸收其轮换凭据。
        if let previousAuthAccountID = self.currentOAuthAuthAccountID {
            _ = try self.reconcileAuthJSONIfNeeded(
                accountID: previousAuthAccountID,
                preferLiveCredentials: true
            )
        } else {
            _ = try self.reconcileAuthJSONIfNeeded(accountID: account.accountId)
        }
        let previousConfig = self.config
        _ = try self.config.activateOAuthAccount(accountID: account.accountId)
        // 自动轮换延续原模型，不覆盖目标账号的手动偏好。
        if automatic, previousConfig.openAI.accountUsageMode == .aggregateGateway,
           let previous = try? CodexRouteResolver.resolve(config: previousConfig),
           previous.routesOpenAITargetThroughGateway {
            self.config.openAI.poolModelID = previous.effectiveModel
        }
        if automatic, previousConfig.openAI.reserveActiveAccountQuota,
           let outgoing = activeAccount(),
           outgoing.hasReachedActivePrimaryReserveForAggregateRouting(reservePercent: previousConfig.openAI.reserveActiveAccountQuotaPercent) {
            self.config.openAI.reservedPoolAccountIDs.insert(outgoing.accountId)
        }
        if !automatic {
            self.config.setOpenAIAccountUsageMode(.switchAccount)
            self.config.captureSwitchModeSelection()
            self.config.setHybridTargetSelection(nil)
        }
        do {
            let pending = desktopSnapshot(before: previousConfig)
            try self.persist(syncCodex: true, reconcileActiveAuth: false, previousMode: previousConfig.openAI.accountUsageMode)
            setPendingRoute(pending)
            refreshDesktopRoute()
        } catch {
            self.config = previousConfig
            try? self.configStore.save(previousConfig)
            self.verifySavedRoute()
            self.refreshDesktopRoute()
            self.publishState()
            throw error
        }
        try self.appendSwitchJournal(
            previousAccountID: previousAccountID,
            reason: reason,
            automatic: automatic,
            forced: forced,
            protectedByManualGrace: protectedByManualGrace
        )
    }

    func refreshHistoricalModels() { self.historicalModels = [] }

    private func appendSwitchJournal() throws {
        try self.appendSwitchJournal(previousAccountID: nil)
    }

    private func appendSwitchJournal(
        previousAccountID: String?,
        reason: AutoRoutingSwitchReason = .manual,
        automatic: Bool = false,
        forced: Bool = false,
        protectedByManualGrace: Bool = false
    ) throws {
        try self.switchJournalStore.appendActivation(
            providerID: self.resolvedRoute?.targetProvider.id,
            accountID: self.resolvedRoute?.targetAccount.id,
            previousAccountID: previousAccountID,
            reason: reason,
            automatic: automatic,
            forced: forced,
            protectedByManualGrace: protectedByManualGrace
        )
    }

    private func seedSwitchJournalIfNeeded() {
        guard FileManager.default.fileExists(atPath: CodexPaths.switchJournalURL.path) == false,
              self.config.active.providerId != nil else { return }
        try? self.appendSwitchJournal()
    }

    func activeAccount() -> TokenAccount? {
        self.accounts.first(where: { $0.isActive })
    }

    private func selectActiveThirdParty() {
        self.config.setOpenAIAccountUsageMode(.switchAccount)
        self.config.setHybridTargetSelection(nil)
        self.config.captureSwitchModeSelection()
    }

    var isOfficialPoolSelected: Bool {
        guard let route = resolvedRoute else { return false }
        return route.targetProvider.kind == .openAIOAuth && route.mode == .aggregateGateway
    }

    var gatewayTraffic: GatewayTraffic { openAIAccountGatewayService.trafficSnapshot() }

    func recheckGatewayConnection() async {
        guard resolvedRoute?.routesOpenAITargetThroughGateway == true else { return }
        await openAIAccountGatewayService.recheckConnectionIssue()
    }

    var poolBindings: [OpenAIAggregateStickyBindingSnapshot] {
        guard isOfficialPoolSelected, resolvedRoute?.routesOpenAITargetThroughGateway == true else { return [] }
        return openAIAccountGatewayService.stickyBindingsSnapshot()
    }

    var gatewayActivityChanges: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: .gatewayActivityChanged)
            .filter { [weak gateway = openAIAccountGatewayService] event in
                event.object as? OpenAIAccountGatewayControlling === gateway
            }
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Ignore normal distribution, transport errors and short rate limits.
    func rotatePoolLoginIfNeeded(now: Date = Date()) {
        guard config.openAI.accountUsageMode == .aggregateGateway,
              config.openAI.remoteConnectionAccountID == nil,
              config.openAI.hybridTargetSelection == nil,
              let route = resolvedRoute, route.routesOpenAITargetThroughGateway,
              let base = activeAccount(), base.accountId == route.authAccount.id else { return }

        let traffic = gatewayTraffic
        let recentlyChecked = !base.isUsageSnapshotStale(maxAge: OpenAIUsagePollingPolicy.allAccountsRefreshInterval, now: now)
        let primaryEmpty = base.primaryExhausted && (base.primaryResetAt.map { $0 > now } ?? recentlyChecked)
        let secondaryEmpty = base.secondaryExhausted && (base.secondaryResetAt.map { $0 > now } ?? recentlyChecked)
        let exhausted = primaryEmpty || secondaryEmpty || traffic.exhausted.contains(base.accountId)
        let reserved = config.openAI.reserveActiveAccountQuota &&
            base.hasReachedActivePrimaryReserveForAggregateRouting(reservePercent: config.openAI.reserveActiveAccountQuotaPercent) &&
            (base.primaryResetAt.map { $0 > now } ?? recentlyChecked)
        guard exhausted || reserved else { return }

        let eligible = accounts.filter { candidate in
            guard candidate.accountId != base.accountId, candidate.isAvailableForNextUseRouting,
                  traffic.permitsAutomaticUse(candidate.accountId),
                  !candidate.accessToken.isEmpty, !candidate.refreshToken.isEmpty, !candidate.idToken.isEmpty,
                  candidate.expiresAt.map({ $0 > now }) ?? true else { return false }
            var proposed = config
            guard (try? proposed.activateOAuthAccount(accountID: candidate.accountId)) != nil,
                  (try? CodexRouteResolver.resolve(config: proposed))?.routesOpenAITargetThroughGateway == true else { return false }
            // Check the reserve as it would apply after promotion, not while inactive.
            return !config.openAI.reserveActiveAccountQuota || !candidate.hasReachedPrimaryReserve(
                reservePercent: config.openAI.reserveActiveAccountQuotaPercent
            )
        }
        let routed = traffic.exhausted.contains(base.accountId) ? openAIAccountGatewayService.currentRoutedAccountID() : nil
        guard let next = eligible.first(where: { $0.accountId == routed }) ?? OpenAIAccountListLayout.routingOrder(
            eligible, quotaSortSettings: config.openAI.quotaSort, manualOrder: config.openAI.preferredDisplayAccountOrder
        ).first else { return }
        do {
            try activate(next, reason: exhausted ? .autoExhausted : .autoThreshold, automatic: true, forced: exhausted)
        } catch {
            routeIssue = (L.zh ? "自动切换基础登录账号失败：" : "Pool login switch failed: ") + error.localizedDescription
        }
    }

    func setOfficialPoolEnabled(_ enabled: Bool) throws {
        refreshDesktopRoute()
        let alreadyEnabled = isOfficialPoolSelected && resolvedRoute?.routesOpenAITargetThroughGateway == true
        guard enabled != alreadyEnabled else { return }
        let previous = config
        var proposed = previous
        proposed.setHybridTargetSelection(nil)
        if enabled {
            guard let preferred = previous.oauthProvider()?.activeAccount else { throw TokenStoreError.accountNotFound }
            // Legacy explicit selections may differ from config.active.
            if let manual = resolvedRoute {
                proposed.openAI.switchModeSelection = CodexBarActiveSelection(
                    providerId: manual.targetProvider.id, accountId: manual.targetAccount.id)
            } else {
                proposed.captureSwitchModeSelection()
            }
            _ = try proposed.activateOAuthAccount(accountID: preferred.id)
            proposed.setOpenAIAccountUsageMode(.aggregateGateway)
        } else {
            proposed.setOpenAIAccountUsageMode(.switchAccount)
            if let saved = previous.openAI.switchModeSelection {
                guard let index = proposed.providers.firstIndex(where: { $0.id == saved.providerId && $0.enabled }),
                      let id = saved.accountId,
                      proposed.providers[index].accounts.contains(where: { $0.id == id }) else {
                    throw TokenStoreError.manualTargetMissing
                }
                proposed.providers[index].activeAccountId = id
                proposed.active = saved
            } else if let preferred = previous.oauthProvider()?.activeAccount {
                _ = try proposed.activateOAuthAccount(accountID: preferred.id)
            }
            proposed.captureSwitchModeSelection()
        }
        let route = try CodexRouteResolver.resolve(config: proposed)
        if enabled && !route.routesOpenAITargetThroughGateway {
            throw TokenStoreError.reservePoolUnavailable
        }
        self.config = proposed
        try self.commitRoute(from: previous)
        try self.appendSwitchJournal(previousAccountID: previous.active.accountId)
        if enabled { rotatePoolLoginIfNeeded() }
    }

    func activateCustomProvider(providerID: String, accountID: String) throws {
        let previous = self.config
        let previousAccountID = self.config.active.accountId
        guard var provider = self.config.providers.first(where: { $0.id == providerID && $0.kind == .openAICompatible }) else {
            throw TokenStoreError.providerNotFound
        }
        guard provider.accounts.contains(where: { $0.id == accountID }) else {
            throw TokenStoreError.accountNotFound
        }

        provider.activeAccountId = accountID
        self.upsertProvider(provider)
        self.config.active.providerId = provider.id
        self.config.active.accountId = accountID

        self.selectActiveThirdParty()
        try self.commitRoute(from: previous)
        try self.appendSwitchJournal(previousAccountID: previousAccountID)
    }

    func activateOpenRouterProvider(accountID: String) throws {
        let previous = self.config
        let previousAccountID = self.config.active.accountId
        _ = try self.config.activateOpenRouterAccount(accountID: accountID)
        self.selectActiveThirdParty()
        try self.commitRoute(from: previous)
        try self.appendSwitchJournal(previousAccountID: previousAccountID)
    }

    func addCustomProvider(label: String, baseURL: String, accountLabel: String, apiKey: String) throws {
        try self.addCompatibleProvider(
            label: label,
            baseURL: baseURL,
            accountLabel: accountLabel,
            apiKey: apiKey,
            wireAPI: .responses,
            presetID: nil,
            model: nil
        )
    }

    /// Add a new OpenAI-compatible provider, optionally routing it through the
    /// local chat/completions translation gateway and seeding a preset model catalog.
    func addCompatibleProvider(
        label: String,
        baseURL: String,
        accountLabel: String,
        apiKey: String,
        wireAPI: CodexBarWireAPI,
        presetID: String?,
        model: String?,
        modelCatalog: [CodexBarOpenRouterModel] = []
    ) throws {
        let previous = self.config
        let previousAccountID = self.config.active.accountId
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAccountLabel = accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedLabel.isEmpty == false,
              trimmedBaseURL.isEmpty == false,
              trimmedAPIKey.isEmpty == false else {
            throw TokenStoreError.invalidInput
        }
        // A chat-wire provider is unusable without a concrete upstream model id.
        if wireAPI == .chat, (trimmedModel?.isEmpty ?? true) {
            throw TokenStoreError.invalidInput
        }

        // Names can collide after normalization, or after an existing site is renamed.
        let stem = self.slug(from: trimmedLabel)
        var providerID = stem
        var suffix = 2
        while self.config.providers.contains(where: { $0.id == providerID }) {
            providerID = "\(stem)-\(suffix)"
            suffix += 1
        }
        let account = CodexBarProviderAccount(
            kind: .apiKey,
            label: trimmedAccountLabel.isEmpty ? "Default" : trimmedAccountLabel,
            apiKey: trimmedAPIKey,
            addedAt: Date()
        )
        let provider = CodexBarProvider(
            id: providerID,
            kind: .openAICompatible,
            label: trimmedLabel,
            enabled: true,
            baseURL: trimmedBaseURL,
            wireAPI: wireAPI,
            presetID: presetID,
            defaultModel: trimmedModel,
            selectedModelID: trimmedModel,
            cachedModelCatalog: modelCatalog,
            modelCatalogFetchedAt: modelCatalog.isEmpty ? nil : Date(),
            activeAccountId: account.id,
            accounts: [account]
        )

        self.config.providers.append(provider)
        self.config.active.providerId = provider.id
        self.config.active.accountId = account.id

        self.selectActiveThirdParty()
        try self.commitRoute(from: previous)
        try self.appendSwitchJournal(previousAccountID: previousAccountID)
    }

    func migrateProviderToResponses(providerID: String) throws {
        guard let index = self.config.providers.firstIndex(where: { $0.id == providerID }) else {
            throw TokenStoreError.providerNotFound
        }
        let provider = self.config.providers[index]
        guard provider.kind == .openAICompatible else { throw TokenStoreError.invalidInput }
        guard provider.wireAPI != .responses else { return }
        guard let proposal = CodexBarProviderResponsesMigration.proposal(for: provider),
              let preset = CodexBarProviderPresetCatalog.all.first(where: { $0.baseURL == proposal.baseURL }) else {
            throw TokenStoreError.invalidInput
        }

        var updatedConfig = self.config
        updatedConfig.providers[index].baseURL = proposal.baseURL
        updatedConfig.providers[index].wireAPI = .responses
        updatedConfig.providers[index].defaultModel = proposal.modelID
        updatedConfig.providers[index].selectedModelID = proposal.modelID
        // Presets are suggestions, not an exhaustive catalog. Keep user-saved models.
        var catalogModelIDs = Set(provider.cachedModelCatalog.map(\.id))
        for model in preset.defaultModels where catalogModelIDs.insert(model.id).inserted {
            updatedConfig.providers[index].cachedModelCatalog.append(model)
        }
        if updatedConfig.providers[index].pinnedModelIDs.contains(proposal.modelID) == false {
            updatedConfig.providers[index].pinnedModelIDs.append(proposal.modelID)
        }
        try self.saveProviderEdit(updatedConfig, providerID: providerID)
    }

    func editProvider(_ original: CodexBarProvider, label: String, baseURL: String,
                      wireAPI: CodexBarWireAPI, model: String) throws {
        guard original.kind == .openAICompatible,
              let index = config.providers.firstIndex(of: original) else {
            throw TokenStoreError.providerNotFound
        }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, wireAPI != .chat || !modelID.isEmpty,
              let url = URLComponents(string: address),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw TokenStoreError.invalidInput }
        var provider = original
        provider.label = name
        provider.baseURL = address
        provider.wireAPI = wireAPI
        if original.baseURL != address {
            provider.presetID = nil
            provider.cachedModelCatalog = []
            provider.modelCatalogFetchedAt = nil
            provider.pinnedModelIDs = []
        }
        if modelID != (original.selectedModelID ?? original.defaultModel ?? "") {
            provider.defaultModel = modelID.isEmpty ? nil : modelID
            provider.selectedModelID = provider.defaultModel
        }
        var updated = config
        updated.providers[index] = provider
        try saveProviderEdit(updated, providerID: original.id)
    }

    func editProviderAccount(_ original: CodexBarProvider, accountID: String,
                             label: String, replacementKey: String) throws {
        guard original.kind != .openAIOAuth,
              let index = config.providers.firstIndex(of: original),
              let account = original.accounts.firstIndex(where: { $0.id == accountID && $0.kind == .apiKey })
        else { throw TokenStoreError.providerNotFound }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = replacementKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw TokenStoreError.invalidInput }
        var updated = config
        updated.providers[index].accounts[account].label = name
        if !key.isEmpty { updated.providers[index].accounts[account].apiKey = key }
        try saveProviderEdit(updated, providerID: original.id)
    }

    private func saveProviderEdit(_ proposed: CodexBarConfig, providerID: String) throws {
        var updatedConfig = proposed
        if let route = try? CodexRouteResolver.resolve(config: updatedConfig),
           route.authAccount.kind == .oauthTokens {
            updatedConfig = self.configStore.reconcileAuthJSON(
                in: updatedConfig, onlyAccountIDs: [route.authAccount.id]
            ).config
        }

        // Publish only after both persisted files agree. A failed sync must not leave
        // the saved provider inconsistent with the running gateway.
        try self.checkTransition(from: self.config, to: updatedConfig)
        let previousData = try Data(contentsOf: CodexPaths.barConfigURL)
        do {
            try self.configStore.save(updatedConfig)
            if (try? CodexRouteResolver.resolve(config: updatedConfig))?.targetProvider.id == providerID {
                try self.syncService.synchronize(config: updatedConfig)
            } else {
                try self.syncService.synchronizeProviderDefinitions(config: updatedConfig)
            }
        } catch {
            if (try? Data(contentsOf: CodexPaths.barConfigURL)) != previousData {
                try CodexPaths.writeSecureFile(previousData, to: CodexPaths.barConfigURL)
            }
            throw error
        }
        self.config = updatedConfig
        self.routeChangedAt = Date()
        self.publishState()
        self.verifySavedRoute()
        self.refreshDesktopRoute()
    }

    func addOpenRouterProvider(
        accountLabel: String = "",
        apiKey: String,
        selectedModelID: String? = nil,
        pinnedModelIDs: [String] = [],
        cachedModelCatalog: [CodexBarOpenRouterModel] = [],
        fetchedAt: Date? = nil
    ) throws {
        _ = try self.config.upsertOpenRouterProvider(
            accountLabel: accountLabel,
            apiKey: apiKey,
            activate: false
        )
        if selectedModelID != nil ||
            pinnedModelIDs.isEmpty == false ||
            cachedModelCatalog.isEmpty == false ||
            fetchedAt != nil {
            try self.config.setOpenRouterModelSelection(
                selectedModelID: selectedModelID,
                pinnedModelIDs: pinnedModelIDs,
                cachedModelCatalog: cachedModelCatalog,
                fetchedAt: fetchedAt
            )
        }
        try self.persistProviderChanges(syncCodex: false)
    }

    func addOpenRouterProviderAccount(
        label: String = "",
        apiKey: String,
        selectedModelID: String? = nil,
        pinnedModelIDs: [String] = [],
        cachedModelCatalog: [CodexBarOpenRouterModel] = [],
        fetchedAt: Date? = nil
    ) throws {
        _ = try self.config.upsertOpenRouterProvider(
            accountLabel: label,
            apiKey: apiKey,
            activate: false
        )
        if selectedModelID != nil ||
            pinnedModelIDs.isEmpty == false ||
            cachedModelCatalog.isEmpty == false ||
            fetchedAt != nil {
            try self.config.setOpenRouterModelSelection(
                selectedModelID: selectedModelID,
                pinnedModelIDs: pinnedModelIDs,
                cachedModelCatalog: cachedModelCatalog,
                fetchedAt: fetchedAt
            )
        }
        try self.persistProviderChanges(syncCodex: false)
    }

    func updateOpenRouterDefaultModel(_ value: String?) throws {
        try self.updateOpenRouterSelectedModel(value)
    }

    func updateOpenRouterSelectedModel(_ value: String?) throws {
        guard value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw TokenStoreError.invalidInput
        }
        try self.config.setOpenRouterSelectedModel(value)
        let shouldSyncCodex = self.openRouterIsCurrentRequestTarget
        try self.persistProviderChanges(syncCodex: shouldSyncCodex)
    }

    func updateOpenRouterModelSelection(
        selectedModelID: String?,
        pinnedModelIDs: [String],
        cachedModelCatalog: [CodexBarOpenRouterModel],
        fetchedAt: Date?
    ) throws {
        try self.config.setOpenRouterModelSelection(
            selectedModelID: selectedModelID,
            pinnedModelIDs: pinnedModelIDs,
            cachedModelCatalog: cachedModelCatalog,
            fetchedAt: fetchedAt
        )
        let shouldSyncCodex = self.openRouterIsCurrentRequestTarget
        try self.persistProviderChanges(syncCodex: shouldSyncCodex)
    }

    func refreshOpenRouterModelCatalog() async throws {
        guard let provider = self.openRouterProvider,
              let account = provider.activeAccount,
              let apiKey = account.apiKey else {
            throw TokenStoreError.accountNotFound
        }

        let snapshot = try await self.openRouterModelCatalogService.fetchCatalog(apiKey: apiKey)
        try self.config.updateOpenRouterModelCatalog(snapshot.models, fetchedAt: snapshot.fetchedAt)
        try self.persistProviderChanges(syncCodex: false)
    }

    func previewOpenRouterModelCatalog(apiKey: String) async throws -> OpenRouterModelCatalogSnapshot {
        try await self.openRouterModelCatalogService.fetchCatalog(apiKey: apiKey)
    }

    func addCustomProviderAccount(providerID: String, label: String, apiKey: String) throws {
        guard var provider = self.config.providers.first(where: { $0.id == providerID && $0.kind == .openAICompatible }) else {
            throw TokenStoreError.providerNotFound
        }
        let trimmedAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedAPIKey.isEmpty == false else { throw TokenStoreError.invalidInput }

        let account = CodexBarProviderAccount(
            kind: .apiKey,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Account \(provider.accounts.count + 1)" : label.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: trimmedAPIKey,
            addedAt: Date()
        )
        provider.accounts.append(account)
        if provider.activeAccountId == nil {
            provider.activeAccountId = account.id
        }
        self.upsertProvider(provider)
        try self.persistProviderChanges(syncCodex: false)
    }

    func removeCustomProviderAccount(providerID: String, accountID: String) throws {
        guard var provider = self.config.providers.first(where: { $0.id == providerID && $0.kind == .openAICompatible }) else {
            throw TokenStoreError.providerNotFound
        }
        let previousConfig = self.config
        provider.accounts.removeAll { $0.id == accountID }
        if self.config.openAI.hybridTargetSelection?.providerId == providerID,
           self.config.openAI.hybridTargetSelection?.accountId == accountID {
            self.config.openAI.hybridTargetSelection = nil
        }
        if provider.accounts.isEmpty {
            self.config.providers.removeAll { $0.id == providerID }
            if self.config.openAI.hybridTargetSelection?.providerId == providerID {
                self.config.openAI.hybridTargetSelection = nil
            }
            if self.config.active.providerId == providerID {
                let fallback = self.config.providers.first
                self.config.active.providerId = fallback?.id
                self.config.active.accountId = fallback?.activeAccount?.id
                try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: fallback != nil)
                return
            }
        } else {
            if provider.activeAccountId == accountID {
                provider.activeAccountId = provider.accounts.first?.id
            }
            if self.config.active.providerId == providerID && self.config.active.accountId == accountID {
                self.upsertProvider(provider)
                self.config.active.accountId = provider.activeAccountId
                try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: true)
                return
            }
            self.upsertProvider(provider)
        }
        try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: false)
    }

    func removeCustomProvider(providerID: String) throws {
        let previousConfig = self.config
        self.config.providers.removeAll { $0.id == providerID }
        if self.config.openAI.hybridTargetSelection?.providerId == providerID {
            self.config.openAI.hybridTargetSelection = nil
        }
        if self.config.active.providerId == providerID {
            let fallback = self.oauthProvider() ?? self.openRouterProvider ?? self.customProviders.first
            self.config.active.providerId = fallback?.id
            self.config.active.accountId = fallback?.activeAccount?.id
            try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: fallback != nil)
            return
        }
        try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: false)
    }

    func removeOpenRouterProviderAccount(accountID: String) throws {
        guard var provider = self.openRouterProvider else {
            throw TokenStoreError.providerNotFound
        }
        let previousConfig = self.config

        provider.accounts.removeAll { $0.id == accountID }
        if self.config.openAI.hybridTargetSelection?.providerId == provider.id,
           self.config.openAI.hybridTargetSelection?.accountId == accountID {
            self.config.openAI.hybridTargetSelection = nil
        }
        if provider.accounts.isEmpty {
            self.config.providers.removeAll { $0.id == provider.id }
            if self.config.openAI.hybridTargetSelection?.providerId == provider.id {
                self.config.openAI.hybridTargetSelection = nil
            }
            if self.config.active.providerId == provider.id {
                let fallback = self.oauthProvider() ?? self.customProviders.first
                self.config.active.providerId = fallback?.id
                self.config.active.accountId = fallback?.activeAccount?.id
                try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: fallback != nil)
                return
            }
        } else {
            if provider.activeAccountId == accountID {
                provider.activeAccountId = provider.accounts.first?.id
            }
            if self.config.active.providerId == provider.id && self.config.active.accountId == accountID {
                self.upsertProvider(provider)
                self.config.active.accountId = provider.activeAccountId
                try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: true)
                return
            }
            self.upsertProvider(provider)
        }

        try self.persistProviderRemoval(previousConfig: previousConfig, syncCodex: false)
    }

    func markActiveAccount() {
        self.publishState()
    }

    func saveOpenAIAccountSettings(_ request: OpenAIAccountSettingsUpdate) throws {
        try self.saveSettings(
            SettingsSaveRequests(openAIAccount: request)
        )
    }

    func importRemoteConnectionAccount(
        _ account: TokenAccount,
        activate: Bool = false,
        reconcileActiveAuth: Bool = true
    ) throws -> TokenAccount {
        let previousRemoteConnectionAccountID = self.config.openAI.remoteConnectionAccountID
        let previousHybridTargetSelection = self.config.openAI.hybridTargetSelection
        let stored = self.config.upsertRemoteConnectionAccount(account)
        if activate {
            self.config.setRemoteConnectionAccountID(stored.id)
        }
        let shouldSyncCodex = self.shouldSyncCodexAfterSavingSettings(
            requests: SettingsSaveRequests(
                openAIAccount: OpenAIAccountSettingsUpdate(
                    accountOrder: self.config.openAI.accountOrder,
                    accountUsageMode: self.config.openAI.accountUsageMode,
                    accountOrderingMode: self.config.openAI.accountOrderingMode,
                    manualActivationBehavior: self.config.openAI.manualActivationBehavior,
                    remoteConnectionAccountID: self.config.openAI.remoteConnectionAccountID,
                    hybridTargetSelection: self.config.openAI.hybridTargetSelection,
                    reserveActiveAccountQuota: self.config.openAI.reserveActiveAccountQuota,
                    reserveActiveAccountQuotaPercent: self.config.openAI.reserveActiveAccountQuotaPercent,
                    showsQuotaWindowStart: self.config.openAI.showsQuotaWindowStart,
                    webSocketSupportOverride: self.config.openAI.webSocketSupportOverride
                )
            ),
            previousUsageMode: self.config.openAI.accountUsageMode,
            previousWebSocketSupportOverride: self.config.openAI.webSocketSupportOverride,
            previousRemoteConnectionAccountID: previousRemoteConnectionAccountID,
            previousHybridTargetSelection: previousHybridTargetSelection,
            updatedConfig: self.config
        )
        try self.persist(syncCodex: shouldSyncCodex, reconcileActiveAuth: reconcileActiveAuth)
        self.publishState()
        return stored.asTokenAccount(isActive: false) ?? account
    }

    func updateOpenAIAccountUsageMode(_ mode: CodexBarOpenAIAccountUsageMode) throws {
        let previousMode = self.config.openAI.accountUsageMode
        guard previousMode != mode else { return }

        let previous = self.config
        if previousMode == .switchAccount, mode != .switchAccount {
            self.config.captureSwitchModeSelection()
        }
        self.config.setOpenAIAccountUsageMode(mode)
        if mode == .aggregateGateway,
           let provider = self.oauthProvider() {
            self.config.active.providerId = provider.id
            self.config.active.accountId = provider.activeAccountId
        } else if mode == .switchAccount {
            self.config.restoreSwitchModeSelectionIfAvailable()
        }

        let changed = self.resolvedRoute?.targetProvider.id != (try? CodexRouteResolver.resolve(config: previous))?.targetProvider.id
        try self.commitRoute(from: previous, sync: mode == .aggregateGateway ||
            self.config.active.providerId == self.oauthProvider()?.id ||
            changed)
        if changed { try self.appendSwitchJournal(previousAccountID: previous.active.accountId) }
    }

    func restoreOpenAIAccountUsageMode(
        _ mode: CodexBarOpenAIAccountUsageMode,
        activeProviderID: String?,
        activeAccountID: String?
    ) throws {
        self.config.setOpenAIAccountUsageMode(mode)
        self.config.active.providerId = activeProviderID
        self.config.active.accountId = activeAccountID
        try self.persist(syncCodex: activeProviderID != nil)
    }

    func restoreActiveSelection(
        activeProviderID: String?,
        activeAccountID: String?
    ) throws {
        self.config.active.providerId = activeProviderID
        self.config.active.accountId = activeAccountID
        try self.persist(syncCodex: activeProviderID != nil)
    }

    func saveOpenAIUsageSettings(_ request: OpenAIUsageSettingsUpdate) throws {
        try self.saveSettings(
            SettingsSaveRequests(openAIUsage: request)
        )
    }

    func saveDesktopSettings(_ request: DesktopSettingsUpdate) throws {
        try self.saveSettings(
            SettingsSaveRequests(desktop: request)
        )
    }

    func saveModelPricingSettings(_ request: ModelPricingSettingsUpdate) throws {
        try self.saveSettings(
            SettingsSaveRequests(modelPricing: request)
        )
    }

    func saveGlobalSettings(_ request: GlobalSettingsUpdate) throws {
        try self.saveSettings(
            SettingsSaveRequests(global: request)
        )
    }

    func routeModelOptions(currentModel: String) -> [String] {
        let route = try? CodexRouteResolver.resolve(config: self.config)
        let provider = route?.targetProvider ?? self.activeProvider
        var candidates = [currentModel]
        if let provider, provider.kind == .openRouter {
            candidates.append(contentsOf: provider.pinnedModelIDs)
            candidates.append(contentsOf: provider.cachedModelCatalog.prefix(10).map(\.id))
        } else {
            let listedModels = self.codexServiceTierCatalog?.selectableModelIDs ?? []
            candidates.append(contentsOf: listedModels.isEmpty
                ? ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5"]
                : listedModels)
        }
        let canSelectReserve = route?.targetProvider.kind == .openAIOAuth &&
            ReserveModelPolicy.isAvailable(account: route?.targetAccount.asTokenAccount(isActive: true))
        if canSelectReserve { candidates.append(ReserveModelPolicy.modelID) }
        var seen: Set<String> = []
        return candidates.compactMap { modelID in
            let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, (!ReserveModelPolicy.isReserve(trimmed) || canSelectReserve),
                  seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    func updateRouteModel(_ modelID: String) throws {
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedModelID.isEmpty == false else {
            throw TokenStoreError.invalidInput
        }
        let compatibleReasoningEffort = CodexBarGlobalSettings.compatibleReasoningEffort(
            self.config.global.reasoningEffort,
            for: trimmedModelID,
            catalog: self.codexServiceTierCatalog
        )
        let compatibleServiceTier = CodexBarGlobalSettings.compatibleServiceTier(
            self.config.global.serviceTier,
            for: trimmedModelID,
            catalog: self.codexServiceTierCatalog
        )

        if let route = try? CodexRouteResolver.resolve(config: self.config) {
            switch route.targetProvider.kind {
            case .openRouter:
                guard !ReserveModelPolicy.isReserve(trimmedModelID) else { throw TokenStoreError.reserveUnavailable }
                try self.config.setOpenRouterSelectedModel(trimmedModelID)
                self.config.global.reasoningEffort = compatibleReasoningEffort
                try self.persist(syncCodex: true)
            case .openAICompatible:
                guard !ReserveModelPolicy.isReserve(trimmedModelID) else { throw TokenStoreError.reserveUnavailable }
                try self.updateProviderDefaultModel(
                    providerID: route.targetProvider.id,
                    modelID: trimmedModelID,
                    reasoningEffort: compatibleReasoningEffort
                )
            case .openAIOAuth:
                if ReserveModelPolicy.isReserve(trimmedModelID),
                   !ReserveModelPolicy.isAvailable(account: route.targetAccount.asTokenAccount(isActive: true)) {
                    throw TokenStoreError.reserveUnavailable
                }
                if let authAccountID = self.currentOAuthAuthAccountID {
                    _ = try self.reconcileAuthJSONIfNeeded(accountID: authAccountID, preferLiveCredentials: true)
                }
                let previousConfig = self.config
                do {
                    try self.config.setOAuthSelectedModel(accountID: route.targetAccount.id, value: trimmedModelID)
                    if route.mode == .aggregateGateway, self.config.openAI.hybridTargetSelection == nil {
                        self.config.openAI.poolModelID = ReserveModelPolicy.isReserve(trimmedModelID) ? nil : trimmedModelID
                    }
                    if !ReserveModelPolicy.isReserve(trimmedModelID) {
                        SettingsSaveRequestApplier.apply(
                            GlobalSettingsUpdate(
                                defaultModel: trimmedModelID,
                                reviewModel: trimmedModelID,
                                reasoningEffort: compatibleReasoningEffort,
                                serviceTier: compatibleServiceTier
                            ),
                            to: &self.config,
                            catalog: self.codexServiceTierCatalog
                        )
                    }
                    try self.persist(syncCodex: true, reconcileActiveAuth: false)
                } catch {
                    self.config = previousConfig
                    defer { self.publishState() }
                    try self.configStore.save(previousConfig)
                    throw error
                }
            }
            return
        }

        guard !ReserveModelPolicy.isReserve(trimmedModelID) else { throw TokenStoreError.reserveUnavailable }
        try self.saveGlobalSettings(
            GlobalSettingsUpdate(
                defaultModel: trimmedModelID,
                reviewModel: trimmedModelID,
                reasoningEffort: compatibleReasoningEffort,
                serviceTier: compatibleServiceTier
            )
        )
    }

    func updateReasoningEffort(_ effort: String) throws {
        let trimmedEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedEffort.isEmpty == false else {
            throw TokenStoreError.invalidInput
        }
        guard CodexBarGlobalSettings.supportsReasoningEffort(
            trimmedEffort,
            for: self.activeModel,
            catalog: self.codexServiceTierCatalog
        ) else {
            throw TokenStoreError.invalidInput
        }

        try self.saveGlobalSettings(
            GlobalSettingsUpdate(
                defaultModel: self.config.global.defaultModel,
                reviewModel: self.config.global.reviewModel,
                reasoningEffort: trimmedEffort,
                serviceTier: self.config.global.serviceTier
            )
        )
    }

    func updateServiceTier(_ serviceTier: String) throws {
        guard let normalizedServiceTier = CodexBarGlobalSettings.normalizedServiceTier(serviceTier),
              CodexBarGlobalSettings.supportsServiceTier(
                  normalizedServiceTier,
                  for: self.activeModel,
                  catalog: self.codexServiceTierCatalog
              ) else {
            throw TokenStoreError.invalidInput
        }

        try self.saveGlobalSettings(
            GlobalSettingsUpdate(
                defaultModel: self.config.global.defaultModel,
                reviewModel: self.config.global.reviewModel,
                reasoningEffort: self.config.global.reasoningEffort,
                serviceTier: normalizedServiceTier
            )
        )
    }

    /// 当前模型按 Codex 模型目录可选的服务档位。
    func serviceTierOptions(for modelID: String) -> [String] {
        CodexBarGlobalSettings.serviceTierOptions(for: modelID, catalog: self.codexServiceTierCatalog)
    }

    /// 重新读取 Codex 模型目录缓存；Codex 每次启动都会刷新这份文件，codexbar 只做只读消费。
    func reloadCodexServiceTierCatalog() {
        let catalog = self.loadServiceTierCatalog()
        if catalog != self.codexServiceTierCatalog {
            self.codexServiceTierCatalog = catalog
        }
    }

    /// 让已保存的档位跟随目录自动收敛到当前模型可用的值；发生调整时返回 `true`。
    private static func applyCompatibleServiceTier(
        to config: inout CodexBarConfig,
        catalog: CodexServiceTierCatalog?
    ) -> Bool {
        guard let route = try? CodexRouteResolver.resolve(config: config),
              route.targetProvider.kind == .openAIOAuth,
              !ReserveModelPolicy.isReserve(route.effectiveModel) else {
            return false
        }
        let compatible = CodexBarGlobalSettings.compatibleServiceTier(
            config.global.serviceTier,
            for: route.effectiveModel,
            catalog: catalog
        )
        guard compatible != config.global.serviceTier else { return false }
        config.global.serviceTier = compatible
        return true
    }

    func updateModelContextWindow(_ contextWindow: Int?, for modelID: String) throws {
        guard let normalizedModelID = CodexBarGlobalSettings.normalizedModelID(modelID) else {
            throw TokenStoreError.invalidInput
        }
        // 显式覆盖值不受本地模型缓存限制；界面在超出目录范围时要求确认。
        var modelContextWindows = self.config.global.modelContextWindows
        if let normalizedWindow = CodexBarGlobalSettings.normalizedModelContextWindow(contextWindow) {
            modelContextWindows[normalizedModelID] = normalizedWindow
        } else {
            modelContextWindows.removeValue(forKey: normalizedModelID)
        }

        try self.saveGlobalSettings(
            GlobalSettingsUpdate(
                defaultModel: self.config.global.defaultModel,
                reviewModel: self.config.global.reviewModel,
                reasoningEffort: self.config.global.reasoningEffort,
                serviceTier: self.config.global.serviceTier,
                modelContextWindows: modelContextWindows
            )
        )
    }

    func saveSettings(_ requests: SettingsSaveRequests) throws {
        guard requests.isEmpty == false else { return }

        // Keep credentials rotated by Codex before replacing the outgoing login.
        if let request = requests.openAIAccount,
           request.remoteConnectionAccountID != self.config.openAI.remoteConnectionAccountID,
           let outgoing = currentOAuthAuthAccountID {
            _ = try reconcileAuthJSONIfNeeded(accountID: outgoing)
        }
        let previous = self.config
        let previousUsageMode = self.config.openAI.accountUsageMode
        let previousWebSocketSupportOverride = self.config.openAI.webSocketSupportOverride
        let previousRemoteConnectionAccountID = self.config.openAI.remoteConnectionAccountID
        let previousHybridTargetSelection = self.config.openAI.hybridTargetSelection
        var updatedConfig = self.config
        try SettingsSaveRequestApplier.apply(requests, to: &updatedConfig, catalog: self.codexServiceTierCatalog)

        self.config = updatedConfig
        let shouldSyncCodex = self.shouldSyncCodexAfterSavingSettings(
            requests: requests,
            previousUsageMode: previousUsageMode,
            previousWebSocketSupportOverride: previousWebSocketSupportOverride,
            previousRemoteConnectionAccountID: previousRemoteConnectionAccountID,
            previousHybridTargetSelection: previousHybridTargetSelection,
            updatedConfig: updatedConfig
        )
        let targetChanged = previousHybridTargetSelection != self.config.openAI.hybridTargetSelection ||
            (try? CodexRouteResolver.resolve(config: previous))?.targetProvider.id != self.resolvedRoute?.targetProvider.id
        try self.commitRoute(from: previous, sync: shouldSyncCodex || targetChanged)
        if targetChanged { try self.appendSwitchJournal(previousAccountID: previous.active.accountId) }
        if requests.openAIAccount != nil { rotatePoolLoginIfNeeded() }
    }

    private func updateProviderDefaultModel(
        providerID: String,
        modelID: String,
        reasoningEffort: String? = nil
    ) throws {
        guard let providerIndex = self.config.providers.firstIndex(where: { $0.id == providerID }) else {
            throw TokenStoreError.providerNotFound
        }
        guard self.config.providers[providerIndex].kind != .openRouter else {
            try self.config.setOpenRouterSelectedModel(modelID)
            try self.persist(syncCodex: true)
            return
        }

        self.config.providers[providerIndex].defaultModel = modelID
        if self.config.providers[providerIndex].kind == .openAICompatible {
            self.config.providers[providerIndex].selectedModelID = modelID
        }
        if let reasoningEffort {
            self.config.global.reasoningEffort = reasoningEffort
        }
        try self.persist(syncCodex: true)
    }

    func hasStaleOAuthUsageSnapshot(maxAge: TimeInterval, now: Date = Date()) -> Bool {
        self.accounts.contains {
            $0.isSuspended == false &&
            $0.tokenExpired == false &&
            $0.isUsageSnapshotStale(maxAge: maxAge, now: now)
        }
    }

    func beginUsageRefresh(accountID: String) -> Bool {
        self.usageRefreshStateQueue.sync {
            self.refreshingUsageAccountIDs.insert(accountID).inserted
        }
    }

    func endUsageRefresh(accountID: String) {
        _ = self.usageRefreshStateQueue.sync {
            self.refreshingUsageAccountIDs.remove(accountID)
        }
    }

    func beginAllUsageRefresh() -> Bool {
        self.usageRefreshStateQueue.sync {
            guard self.isRefreshingAllUsage == false else { return false }
            self.isRefreshingAllUsage = true
            return true
        }
    }

    func reconcileAuthJSONIfNeeded(
        accountID: String? = nil,
        preferLiveCredentials: Bool = false
    ) throws -> Bool {
        let changed = self.absorbNewerAuthJSONIfNeeded(
            accountID: accountID,
            preferLiveCredentials: preferLiveCredentials
        )
        guard changed else { return false }
        try self.configStore.save(self.config)
        self.publishState()
        return true
    }

    func oauthAccount(accountID: String) -> TokenAccount? {
        self.accounts.first(where: { $0.accountId == accountID })
    }

    var idlePoolBindings: [OpenAIAggregateStickyBindingSnapshot] {
        guard aggregateGatewayLeaseProcessIDs.isEmpty else { return [] }
        let cutoff = Date().addingTimeInterval(-CodexThreadRuntimeStore.defaultRecentActivityWindow)
        return poolBindings.filter { $0.updatedAt < cutoff }
    }

    func releaseCompletedBinding(_ binding: OpenAIAggregateStickyBindingSnapshot, turn: String) async -> Bool {
        let root = CodexPaths.codexRoot
        let confirmed = await Task.detached(priority: .userInitiated) {
            CodexQuotaResumeObservationStore(codexRootURL: root).completedBindingTurn(binding)
        }.value
        guard confirmed == turn, idlePoolBindings.contains(binding) else { return false }
        return openAIAccountGatewayService.clearStickyBinding(ifUnchanged: binding)
    }

    func openAIRuntimeRouteSnapshot(
        runningThreadAttribution: OpenAIRunningThreadAttribution,
        now: Date = Date()
    ) -> OpenAIRuntimeRouteSnapshot {
        let stickyBindings = self.openAIAccountGatewayService.stickyBindingsSnapshot()
        let latestStickyBinding = stickyBindings.first
        let latestRouteRecord = self.aggregateRouteJournalStore.routeHistory().last
        let latestRouteAt = latestStickyBinding?.updatedAt ?? latestRouteRecord?.timestamp
        let latestRoutedAccountID = self.aggregateRoutedAccountID
            ?? latestStickyBinding?.accountID
            ?? latestRouteRecord?.accountID
        let runningThreadIDs = runningThreadAttribution.activeThreadIDs
        let leaseActive = self.aggregateGatewayLeaseProcessIDs.isEmpty == false ||
            self.aggregateGatewayLeaseStore.hasActiveLease()
        let recentActivityWindow = runningThreadAttribution.recentActivityWindow

        let staleStickyEligible: Bool
        if let latestStickyBinding,
           runningThreadAttribution.summary.isUnavailable == false,
           runningThreadIDs.contains(latestStickyBinding.threadID) == false,
           leaseActive == false,
           now.timeIntervalSince(latestStickyBinding.updatedAt) > recentActivityWindow {
            staleStickyEligible = true
        } else {
            staleStickyEligible = false
        }

        return OpenAIRuntimeRouteSnapshot(
            configuredMode: self.config.openAI.accountUsageMode,
            effectiveMode: self.effectiveGatewayMode,
            aggregateRuntimeActive: self.effectiveGatewayMode == .aggregateGateway,
            latestRoutedAccountID: latestRoutedAccountID,
            latestRoutedAccountIsSummary: latestRoutedAccountID != nil,
            stickyAffectsFutureRouting: latestStickyBinding != nil && self.config.openAI.accountUsageMode == .aggregateGateway,
            leaseActive: leaseActive,
            staleStickyEligible: staleStickyEligible,
            staleStickyThreadID: staleStickyEligible ? latestStickyBinding?.threadID : nil,
            latestRouteAt: latestRouteAt
        )
    }

    @discardableResult
    func clearStaleAggregateSticky(using snapshot: OpenAIRuntimeRouteSnapshot) -> Bool {
        guard snapshot.staleStickyEligible,
              let threadID = snapshot.staleStickyThreadID else {
            return false
        }
        return self.openAIAccountGatewayService.clearStickyBinding(threadID: threadID)
    }

    func endAllUsageRefresh() {
        self.usageRefreshStateQueue.sync {
            self.isRefreshingAllUsage = false
        }
    }

    // MARK: - Private

    private func oauthProvider() -> CodexBarProvider? {
        self.config.providers.first(where: { $0.kind == .openAIOAuth })
    }

    private func upsertProvider(_ provider: CodexBarProvider) {
        if let index = self.config.providers.firstIndex(where: { $0.id == provider.id }) {
            self.config.providers[index] = provider
        } else {
            self.config.providers.append(provider)
        }
    }

    private var currentOAuthAuthAccountID: String? {
        guard let route = try? CodexRouteResolver.resolve(config: self.config),
              route.authAccount.kind == .oauthTokens else { return nil }
        return route.authAccount.id
    }

    private func persist(syncCodex: Bool, reconcileActiveAuth: Bool = true,
                         previousMode: CodexBarOpenAIAccountUsageMode? = nil, verifyPin: Bool = false) throws {
        if syncCodex, reconcileActiveAuth,
           let authAccountID = self.currentOAuthAuthAccountID {
            _ = self.absorbNewerAuthJSONIfNeeded(accountID: authAccountID)
        }
        let before = (syncCodex || verifyPin) ? try? Data(contentsOf: CodexPaths.barConfigURL) : nil
        try self.configStore.save(self.config)
        do {
            if verifyPin, try self.configStore.load().openAI.remoteConnectionAccountID != self.config.openAI.remoteConnectionAccountID {
                throw CodexSyncError.loginMismatch
            }
            if syncCodex {
                try self.syncService.synchronize(config: self.config)
                self.routeChangedAt = Date()
                self.routeIssue = nil
                verifySavedRoute()
            }
        } catch {
            if let before { try CodexPaths.writeSecureFile(before, to: CodexPaths.barConfigURL) }
            throw error
        }
        if let previousMode, previousMode != self.config.openAI.accountUsageMode {
            self.captureAggregateGatewayLeasesIfNeeded(previousMode: previousMode, newMode: self.config.openAI.accountUsageMode)
        }
        self.publishState()
    }

    private func persistProviderChanges(syncCodex: Bool) throws {
        try self.persist(syncCodex: syncCodex)
        if syncCodex == false {
            try self.syncService.synchronizeProviderDefinitions(config: self.config)
        }
    }

    private func persistProviderRemoval(previousConfig: CodexBarConfig, syncCodex: Bool) throws {
        let previous = try? CodexRouteResolver.resolve(config: previousConfig)
        let changed = previous?.targetProvider.id != self.resolvedRoute?.targetProvider.id ||
            previous?.targetAccount.id != self.resolvedRoute?.targetAccount.id
        let fullSync = syncCodex || (changed && self.resolvedRoute != nil)
        do {
            try self.checkTransition(from: previousConfig, to: self.config)
            try self.persistProviderChanges(syncCodex: fullSync)
        } catch {
            self.config = previousConfig
            defer { self.publishState() }
            try self.configStore.save(previousConfig)
            throw error
        }
        if !fullSync { verifySavedRoute() }
        refreshDesktopRoute()
        if changed { try self.appendSwitchJournal(previousAccountID: previous?.targetAccount.id) }
    }

    private func persistIgnoringErrors(syncCodex: Bool, reconcileActiveAuth: Bool = true) {
        do {
            try self.persist(syncCodex: syncCodex, reconcileActiveAuth: reconcileActiveAuth)
        } catch {
            self.publishState()
        }
    }

    private func publishState() {
        _ = self.refreshAggregateGatewayLeaseState()
        _ = self.refreshOpenRouterGatewayLeaseState()
        self.pushPublishedState()
    }

    private func absorbNewerAuthJSONIfNeeded(
        accountID: String? = nil,
        preferLiveCredentials: Bool = false
    ) -> Bool {
        let reconciled = self.configStore.reconcileAuthJSON(
            in: self.config,
            onlyAccountIDs: accountID.map { Set([$0]) },
            preferLiveCredentials: preferLiveCredentials
        )
        guard reconciled.changed else { return false }
        self.config = reconciled.config
        return true
    }

    private func pushPublishedState() {
        self.accounts = self.config.oauthTokenAccounts()
        let publishedGatewayMode = self.publishedOpenAIGatewayMode
        let route = self.resolvedRoute
        let legacy: LegacyThreadRoute?
        if let route, route.targetProvider.kind != .openAIOAuth {
            do { legacy = try LegacyThreadRoute(route) }
            catch {
                legacy = nil
                self.routeIssue = "旧线程路由不可用：" + error.localizedDescription
            }
        } else { legacy = nil }
        self.openAIAccountGatewayService.setLegacyRoute(legacy)
        self.openAIAccountGatewayService.updateState(
            accounts: route?.targetProvider.kind == .openAIOAuth ? self.accounts : [],
            quotaSortSettings: self.config.openAI.quotaSort,
            accountUsageMode: publishedGatewayMode,
            reserveActiveAccountQuota: self.config.openAI.reserveActiveAccountQuota,
            reserveActiveAccountQuotaPercent: self.config.openAI.reserveActiveAccountQuotaPercent,
            loginPolicy: PoolLoginPolicy(
                manualOrder: config.openAI.preferredDisplayAccountOrder,
                reservedIDs: config.openAI.reservedPoolAccountIDs,
                preferHTTP: isOfficialPoolSelected && config.openAI.webSocketSupportOverride != .enabled
            ),
            defaultProxy: self.openAIAggregateGatewayDefaultProxy(),
            proxyByAccountID: self.openAIAggregateGatewayProxyByAccountID()
        )
        self.openRouterGatewayService.updateState(
            provider: self.openRouterGatewayProviderForCurrentRoute(),
            isActiveProvider: self.openRouterIsCurrentRequestTarget
        )
        self.chatCompletionsGatewayService.updateState(
            provider: self.chatCompletionsGatewayProviderForCurrentRoute(),
            isActiveProvider: self.chatCompletionsIsCurrentRequestTarget
        )
        self.reconcileOpenAIAccountGatewayLifecycle()
        self.reconcileOpenRouterGatewayLifecycle()
        self.reconcileChatCompletionsGatewayLifecycle()
        self.aggregateRoutedAccountID = self.openAIAccountGatewayService.currentRoutedAccountID()
        let leased = !aggregateGatewayLeaseProcessIDs.isEmpty && route?.targetProvider.kind == .openAIOAuth &&
            config.openAI.accountUsageMode != .aggregateGateway
        if legacyPoolActive != leased { legacyPoolActive = leased }
        self.lastPublishedOpenRouterSelected = self.openRouterIsCurrentRequestTarget
    }

    private var effectiveGatewayMode: CodexBarOpenAIAccountUsageMode {
        if self.publishedOpenAIGatewayMode == .aggregateGateway {
            return .aggregateGateway
        }
        return .switchAccount
    }

    private var publishedOpenAIGatewayMode: CodexBarOpenAIAccountUsageMode {
        if self.config.openAI.accountUsageMode == .aggregateGateway ||
            self.aggregateGatewayLeaseProcessIDs.isEmpty == false {
            return .aggregateGateway
        }
        return .switchAccount
    }

    private var openAIIsCurrentRequestTarget: Bool {
        if let requestTargetProvider = self.config.requestTargetProvider() {
            return requestTargetProvider.kind == .openAIOAuth
        }
        return self.config.activeProvider()?.kind == .openAIOAuth
    }

    private var shouldRunOpenAIAccountGatewayListener: Bool {
        if let route = self.resolvedRoute, route.targetProvider.kind != .openAIOAuth { return true }
        return self.publishedOpenAIGatewayMode == .aggregateGateway ||
            (self.config.openAI.remoteConnectionAccountID != nil && self.openAIIsCurrentRequestTarget)
    }

    private func openAIAggregateGatewayDefaultProxy() -> OpenAIAccountGatewayConfiguredProxy? {
        OpenAIAccountGatewayConfiguredProxy(address: self.config.openAI.aggregateGatewayProxyURL)
    }

    private func openAIAggregateGatewayProxyByAccountID() -> [String: OpenAIAccountGatewayConfiguredProxy] {
        let proxyByKey = OpenAIAccountGatewayConfiguredProxy.profilesByKey(
            fromInteropProxiesJSON: self.config.openAI.interopProxiesJSON
        )
        guard proxyByKey.isEmpty == false,
              let provider = self.config.oauthProvider() else {
            return [:]
        }

        var result: [String: OpenAIAccountGatewayConfiguredProxy] = [:]
        for account in provider.accounts {
            guard let proxyKey = account.interopProxyKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                  proxyKey.isEmpty == false,
                  let proxy = proxyByKey[proxyKey] else {
                continue
            }
            result[account.id] = proxy
        }
        return result
    }

    private func reconcileOpenAIAccountGatewayLifecycle() {
        if self.shouldRunOpenAIAccountGatewayListener {
            self.openAIAccountGatewayService.startIfNeeded()
        } else {
            self.openAIAccountGatewayService.stop()
        }
    }

    private func reconcileOpenRouterGatewayLifecycle() {
        if self.shouldRunOpenRouterGatewayListener {
            self.openRouterGatewayService.startIfNeeded()
        } else {
            self.openRouterGatewayService.stop()
        }
    }

    private func reconcileChatCompletionsGatewayLifecycle() {
        if self.shouldRunChatCompletionsGatewayListener {
            self.chatCompletionsGatewayService.startIfNeeded()
        } else {
            self.chatCompletionsGatewayService.stop()
        }
    }

    private var shouldRunChatCompletionsGatewayListener: Bool {
        self.chatCompletionsServiceableProvider() != nil && self.chatCompletionsIsCurrentRequestTarget
    }

    private var chatCompletionsIsCurrentRequestTarget: Bool {
        if let requestTargetProvider = self.config.requestTargetProvider() {
            return requestTargetProvider.usesChatCompletionsGateway
        }
        return self.config.activeProvider()?.usesChatCompletionsGateway == true
    }

    private func chatCompletionsServiceableProvider() -> CodexBarProvider? {
        guard let provider = self.chatCompletionsGatewayProviderForCurrentRoute(),
              provider.chatCompletionsServiceableSelection != nil else {
            return nil
        }
        return provider
    }

    private func chatCompletionsGatewayProviderForCurrentRoute() -> CodexBarProvider? {
        guard let route = try? CodexRouteResolver.resolve(config: self.config),
              route.targetProvider.usesChatCompletionsGateway else {
            return nil
        }
        var provider = route.targetProvider
        provider.activeAccountId = route.targetAccount.id
        return provider
    }

    private var shouldRunOpenRouterGatewayListener: Bool {
        let hasActiveLease = self.openRouterGatewayLeaseSnapshot?.leasedProcessIDs.isEmpty == false
        return self.openRouterServiceableProvider() != nil &&
            (self.openRouterIsCurrentRequestTarget || hasActiveLease)
    }

    private var openRouterIsCurrentRequestTarget: Bool {
        if let requestTargetProvider = self.config.requestTargetProvider() {
            return requestTargetProvider.kind == .openRouter
        }
        return self.config.activeProvider()?.kind == .openRouter
    }

    private func openRouterServiceableProvider() -> CodexBarProvider? {
        guard let provider = self.openRouterGatewayProviderForCurrentRoute(),
              provider.openRouterServiceableSelection != nil else {
            return nil
        }
        return provider
    }

    private func openRouterGatewayProviderForCurrentRoute() -> CodexBarProvider? {
        guard var provider = self.config.openRouterProvider() else {
            return nil
        }
        guard self.config.openAI.hybridTargetSelection?.providerId == provider.id else {
            return provider
        }
        guard let accountID = self.config.openAI.hybridTargetSelection?.accountId,
              provider.accounts.contains(where: { $0.id == accountID }) else {
            return nil
        }
        provider.activeAccountId = accountID
        return provider
    }

    private func refreshOpenRouterGatewayLeaseState() -> Bool {
        let activeProviderIsOpenRouter = self.openRouterIsCurrentRequestTarget
        guard let provider = self.openRouterServiceableProvider() else {
            return self.clearOpenRouterGatewayLease()
        }

        if activeProviderIsOpenRouter {
            return self.clearOpenRouterGatewayLease()
        }

        let runningProcessIDs = self.codexRunningProcessIDs()
        let existingProcessIDs = self.openRouterGatewayLeaseSnapshot?.processIDs ?? []
        let shouldAcquireLease = self.lastPublishedOpenRouterSelected && runningProcessIDs.isEmpty == false

        if existingProcessIDs.isEmpty {
            guard shouldAcquireLease else {
                self.configureOpenRouterGatewayLeaseTimer()
                return false
            }
            self.openRouterGatewayLeaseSnapshot = OpenRouterGatewayLeaseSnapshot(
                processIDs: runningProcessIDs,
                sourceProviderId: provider.id
            )
            self.persistOpenRouterGatewayLeaseState()
            self.configureOpenRouterGatewayLeaseTimer()
            return true
        }

        let updatedProcessIDs = runningProcessIDs
        if updatedProcessIDs.isEmpty {
            return self.clearOpenRouterGatewayLease()
        }

        if updatedProcessIDs != existingProcessIDs {
            self.openRouterGatewayLeaseSnapshot = OpenRouterGatewayLeaseSnapshot(
                processIDs: updatedProcessIDs,
                sourceProviderId: provider.id
            )
            self.persistOpenRouterGatewayLeaseState()
            self.configureOpenRouterGatewayLeaseTimer()
            return true
        }

        self.configureOpenRouterGatewayLeaseTimer()
        return false
    }

    private func clearOpenRouterGatewayLease() -> Bool {
        let changed = self.openRouterGatewayLeaseSnapshot != nil
        self.openRouterGatewayLeaseSnapshot = nil
        self.persistOpenRouterGatewayLeaseState()
        self.configureOpenRouterGatewayLeaseTimer()
        return changed
    }

    private func persistOpenRouterGatewayLeaseState() {
        guard let lease = self.openRouterGatewayLeaseSnapshot,
              lease.leasedProcessIDs.isEmpty == false else {
            self.openRouterGatewayLeaseStore.clear()
            return
        }
        self.openRouterGatewayLeaseStore.saveLease(lease)
    }

    private func configureOpenRouterGatewayLeaseTimer() {
        let shouldPoll = self.config.activeProvider()?.kind != .openRouter &&
            self.openRouterGatewayLeaseSnapshot?.leasedProcessIDs.isEmpty == false

        if shouldPoll {
            if self.openRouterGatewayLeaseTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    if self.refreshOpenRouterGatewayLeaseState() {
                        self.pushPublishedState()
                    }
                }
                timer.tolerance = 0.5
                RunLoop.main.add(timer, forMode: .common)
                self.openRouterGatewayLeaseTimer = timer
            }
            return
        }

        self.openRouterGatewayLeaseTimer?.invalidate()
        self.openRouterGatewayLeaseTimer = nil
    }

    private func captureAggregateGatewayLeasesIfNeeded(
        previousMode: CodexBarOpenAIAccountUsageMode,
        newMode: CodexBarOpenAIAccountUsageMode
    ) {
        if previousMode == .aggregateGateway, newMode != .aggregateGateway {
            self.aggregateGatewayLeaseProcessIDs = self.codexRunningProcessIDs()
            self.persistAggregateGatewayLeaseState()
            self.configureAggregateGatewayLeaseTimer()
            return
        }

        if newMode == .aggregateGateway, self.aggregateGatewayLeaseProcessIDs.isEmpty == false {
            self.aggregateGatewayLeaseProcessIDs.removeAll()
            self.persistAggregateGatewayLeaseState()
            self.configureAggregateGatewayLeaseTimer()
        }
    }

    private func refreshAggregateGatewayLeaseState() -> Bool {
        if self.config.openAI.accountUsageMode == .aggregateGateway {
            let changed = self.aggregateGatewayLeaseProcessIDs.isEmpty == false
            if changed {
                self.aggregateGatewayLeaseProcessIDs.removeAll()
                self.persistAggregateGatewayLeaseState()
            }
            self.configureAggregateGatewayLeaseTimer()
            return changed
        }

        let runningProcessIDs = self.codexRunningProcessIDs()
        let prunedProcessIDs = self.aggregateGatewayLeaseProcessIDs.intersection(runningProcessIDs)
        // 只有「租约是否仍然生效」这个外部可见的布尔状态发生翻转时才算 changed 并广播刷新。
        // 多进程场景下租约集合会一个个减少，但只要还非空，横幅/网关运行状态这些界面呈现
        // 都不受影响；如果每次集合缩小都当成 changed 去 publishState，手动切换模式下会
        // 跟着这个 2 秒定时器反复触发菜单重渲染/重排，表现为面板持续抖动。
        let wasActive = self.aggregateGatewayLeaseProcessIDs.isEmpty == false
        self.aggregateGatewayLeaseProcessIDs = prunedProcessIDs
        let isActive = prunedProcessIDs.isEmpty == false
        let changed = isActive != wasActive
        if changed {
            self.persistAggregateGatewayLeaseState()
        }
        self.configureAggregateGatewayLeaseTimer()
        return changed
    }

    private func persistAggregateGatewayLeaseState() {
        if self.aggregateGatewayLeaseProcessIDs.isEmpty {
            self.aggregateGatewayLeaseStore.clear()
        } else {
            self.aggregateGatewayLeaseStore.saveProcessIDs(self.aggregateGatewayLeaseProcessIDs)
        }
    }

    private func configureAggregateGatewayLeaseTimer() {
        let shouldPoll = self.config.openAI.accountUsageMode != .aggregateGateway &&
            self.aggregateGatewayLeaseProcessIDs.isEmpty == false

        if shouldPoll {
            if self.aggregateGatewayLeaseTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    if self.refreshAggregateGatewayLeaseState() {
                        self.pushPublishedState()
                    }
                }
                timer.tolerance = 0.5
                RunLoop.main.add(timer, forMode: .common)
                self.aggregateGatewayLeaseTimer = timer
            }
            return
        }

        self.aggregateGatewayLeaseTimer?.invalidate()
        self.aggregateGatewayLeaseTimer = nil
    }

    private func slug(from label: String) -> String {
        let lowered = label.lowercased()
        let slug = lowered.replacingOccurrences(
            of: #"[^a-z0-9]+"#,
            with: "-",
            options: .regularExpression
        ).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let resolved = slug.isEmpty ? "provider-\(UUID().uuidString.lowercased())" : slug
        if resolved == "openai-oauth" { return "openai-oauth-custom" }
        if resolved == "openrouter" {
            return "openrouter-custom"
        }
        return resolved
    }

    private func shouldSyncCodexAfterSavingSettings(
        requests: SettingsSaveRequests,
        previousUsageMode: CodexBarOpenAIAccountUsageMode,
        previousWebSocketSupportOverride: CodexWebSocketSupportOverride,
        previousRemoteConnectionAccountID: String?,
        previousHybridTargetSelection: CodexBarHybridTargetSelection?,
        updatedConfig: CodexBarConfig
    ) -> Bool {
        if requests.global != nil {
            return updatedConfig.activeProvider() != nil ||
                updatedConfig.requestTargetProvider() != nil
        }
        guard let openAIAccountRequest = requests.openAIAccount else { return false }
        let oauthProviderID = updatedConfig.oauthProvider()?.id
        let openAIIsSelected = updatedConfig.active.providerId == oauthProviderID
        if openAIAccountRequest.webSocketSupportOverride != previousWebSocketSupportOverride ||
            openAIAccountRequest.remoteConnectionAccountID != previousRemoteConnectionAccountID {
            return updatedConfig.activeProvider() != nil ||
                updatedConfig.requestTargetProvider() != nil
        }
        if openAIAccountRequest.accountUsageMode != previousUsageMode {
            return openAIIsSelected ||
                openAIAccountRequest.accountUsageMode == .aggregateGateway
        }
        if openAIAccountRequest.hybridTargetSelection != previousHybridTargetSelection {
            return updatedConfig.activeProvider() != nil ||
                updatedConfig.requestTargetProvider() != nil
        }
        return false
    }
}

extension TokenStore {
    /// 仅供测试使用：直接调用聚合网关租约的刷新逻辑，模拟后台定时器的一次 tick，
    /// 而不必等待真实的 2 秒 `Timer` 触发。返回值语义与内部私有实现一致：
    /// 只有「租约是否仍然生效」这个外部可见的布尔状态发生翻转时才返回 true。
    @discardableResult
    func refreshAggregateGatewayLeaseStateForTesting() -> Bool {
        self.refreshAggregateGatewayLeaseState()
    }
}

enum TokenStoreError: LocalizedError {
    case reservePoolUnavailable
    case manualTargetMissing
    case accountNotFound
    case providerNotFound
    case invalidInput
    case reserveUnavailable
    case desktopStillRunning

    var errorDescription: String? {
        switch self {
        case .manualTargetMissing:
            return L.zh ? "原手动账号已移除或停用。请恢复账号后重试。" : "The previous manual account is unavailable. Restore it before retrying."
        case .reservePoolUnavailable:
            return L.zh ? "GPT Reserve 只支持指定官方账号。请先选择常规模型。" : "Choose a regular model first. GPT Reserve requires a specific account."
        case .desktopStillRunning:
            return "切换尚未执行。请先保存任务并完全退出 Codex 桌面端、结束旧 CLI，再切换和恢复原线程。旧客户端不会自动换线路。"
        case .accountNotFound: return "未找到账号"
        case .providerNotFound: return "未找到 provider"
        case .invalidInput: return "输入无效"
        case .reserveUnavailable: return L.zh ? "此账号的 Reserve 额度不可用，请刷新用量或重新登录后再试。" : "Reserve is unavailable for this account. Refresh usage or sign in again."
        }
    }
}
