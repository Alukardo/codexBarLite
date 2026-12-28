import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum MenuSurface {
    private static func adaptive(_ dark: NSColor, _ light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    static let backgroundTop = adaptive(NSColor(red: 48.0 / 255, green: 52.0 / 255, blue: 54.0 / 255, alpha: 1), NSColor(white: 0.97, alpha: 1))
    static let backgroundBottom = adaptive(NSColor(red: 47.0 / 255, green: 52.0 / 255, blue: 55.0 / 255, alpha: 1), NSColor(white: 0.95, alpha: 1))
    static let raised = adaptive(NSColor(red: 57.0 / 255, green: 62.0 / 255, blue: 65.0 / 255, alpha: 1), NSColor.white)
    static let foreground = Color.primary
    static let line = Color.primary.opacity(0.12)
    static let muted = Color.secondary
    static var accent: Color {
        switch ApplicationPreferencesStore.shared.preferences.accentColor {
        case .teal: return Color(red: 0.25, green: 0.68, blue: 0.70)
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        }
    }
    /// 菜单与仪表盘内文字的最小字号（缩放前），低于它在常规显示器上难以辨认。
    static let minimumFontSize: CGFloat = 10
    /// 图标按钮的统一点击区域边长。
    static let iconButtonSize: CGFloat = 24
    static func font(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(size: max(size, self.minimumFontSize) * ApplicationPreferencesStore.shared.preferences.fontScale, weight: weight, design: design)
    }
}

enum MenuBarErrorSource: Equatable {
    case generic
    case refresh
    case notice
}

struct MenuBarErrorBannerState: Equatable {
    let message: String
    let source: MenuBarErrorSource
}

enum MenuBarRefreshErrorResolver {
    static func nextBanner(
        current: MenuBarErrorBannerState?,
        announceResult: Bool,
        refreshMessage: String?
    ) -> MenuBarErrorBannerState? {
        if let refreshMessage {
            guard announceResult else { return current }
            return MenuBarErrorBannerState(message: refreshMessage, source: .refresh)
        }

        guard current?.source == .refresh else { return current }
        return nil
    }
}

struct MenuBarOpenRefreshGate: Equatable {
    private(set) var didTriggerOpenRefresh = false

    mutating func shouldTriggerRefresh(isRefreshing: Bool) -> Bool {
        guard self.didTriggerOpenRefresh == false else { return false }
        self.didTriggerOpenRefresh = true
        return isRefreshing == false
    }

    mutating func resetForClose() {
        self.didTriggerOpenRefresh = false
    }
}

enum MenuBarRefreshOrigin: Equatable {
    case menuOpen
    case manual

    var refreshesSessionCache: Bool {
        self == .manual
    }
}

/// The panel owns its viewport height; page contents only determine the scroll extent.
/// A native ScrollView lays out one display tree, without a second hidden hosting view.
struct AdaptiveMenuScrollContainer<Content: View>: View {
    let maxHeight: CGFloat
    let content: Content

    init(maxHeight: CGFloat, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            self.content
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(height: max(1, self.maxHeight), alignment: .top)
    }
}

private struct ViewReferenceReader: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> ReporterView {
        ReporterView(onResolve: onResolve)
    }

    func updateNSView(_ nsView: ReporterView, context: Context) {
        nsView.onResolve = onResolve
        nsView.resolveIfAttached()
    }

    final class ReporterView: NSView {
        var onResolve: (NSView) -> Void

        init(onResolve: @escaping (NSView) -> Void) {
            self.onResolve = onResolve
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            resolveIfAttached()
        }

        override func layout() {
            super.layout()
            resolveIfAttached()
        }

        func resolveIfAttached() {
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.onResolve(self)
            }
        }
    }
}


@MainActor
final class GatewayTrafficIndicator: ObservableObject {
    @Published private(set) var traffic = GatewayTraffic()
    private var subscription: AnyCancellable?
    private let reader = CoalescedBackgroundRefreshController<Set<String>?>()
    private var history: [OpenAIAggregateRouteRecord] = []
    private var revision = 0

    func start(_ store: TokenStore) {
        stop()
        history = OpenAIAggregateRouteJournalStore().routeHistory()
        subscription = store.gatewayActivityChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak store] in
                if let store { self?.refresh(store) }
            }
        refresh(store)
    }

    func stop() {
        subscription = nil
        reader.reset()
        history = []
        traffic = GatewayTraffic()
    }

    func refresh(_ store: TokenStore) {
        guard subscription != nil else { return }
        revision += 1
        let current = revision
        var snapshot = store.gatewayTraffic
        snapshot.active = []
        guard store.isOfficialPoolSelected, store.resolvedRoute?.routesOpenAITargetThroughGateway == true else {
            if traffic != snapshot { traffic = snapshot }
            return
        }
        let bindings = store.poolTaskBindings
        let records = history
        let root = CodexPaths.codexRoot
        reader.requestRefresh { _ in
            try? CodexQuotaResumeObservationStore(codexRootURL: root)
                .runningPoolAccounts(bindings: bindings, history: records)
        } apply: { [weak self] active in
            guard let self, self.revision == current else { return }
            snapshot.active = (active ?? self.traffic.active).subtracting(snapshot.blocked)
            if self.traffic != snapshot { self.traffic = snapshot }
        }
    }
}

struct MenuBarView: View {
    @EnvironmentObject var store: TokenStore
    @EnvironmentObject var oauth: OAuthManager
    @EnvironmentObject var updateCoordinator: UpdateCoordinator
    @ObservedObject private var preferencesStore: ApplicationPreferencesStore
    private let presentContextWindowAlert: @MainActor (NSAlert) -> NSApplication.ModalResponse

    @MainActor
    init(preferencesStore: ApplicationPreferencesStore? = nil,
         presentContextWindowAlert: @escaping @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) {
        self._preferencesStore = ObservedObject(wrappedValue: preferencesStore ?? .shared)
        self.presentContextWindowAlert = presentContextWindowAlert
    }

    @State private var isPanelVisible = false
    private let resetCreditsPanelID = "reset-credits-hover-panel"
    private let runningThreadAttributionService = OpenAIRunningThreadAttributionService()

    @State private var isRefreshing = false
    @State private var errorBanner: MenuBarErrorBannerState?
    @State private var now = Date()
    @State private var runningThreadAttribution = OpenAIRunningThreadAttribution.empty
    @State private var refreshingAccounts: Set<String> = []
    @State private var copiedOpenAIAccountGroupEmail: String?
    @State private var isResetCreditsHovered = false
    @State private var isResetCreditsPanelHovered = false
    @State private var isResetCreditsPanelPresented = false
    @State private var isResetCreditsPanelPinned = false
    @State private var openRefreshGate = MenuBarOpenRefreshGate()
    @State private var pendingResetCreditsHide: DispatchWorkItem?
    @State private var pendingCopiedOpenAIAccountGroupEmailHide: DispatchWorkItem?
    @State private var resetCreditsAnchorView: NSView?
    @State private var isProvidersExpanded = true
    @StateObject private var indicator = GatewayTrafficIndicator()
    private var gatewayTraffic: GatewayTraffic { indicator.traffic }
    @State private var savedPoolAccountID: String?
    @State private var observedFailures: [CodexBarHybridTargetSelection: (status: Int, expires: Date)] = [:]
    @AppStorage(DesktopRouteSnapshot.reminderKey) private var remindAfterSwitch = true
    @State private var routeCounts = RouteObservation()
    @State private var isResetCreditsExpanded = false
    @State private var switchFeedback: OpenAIStatusBannerPresentation?
    @State private var pendingResetCredit: RateLimitResetCreditItem?
    @State private var isConsumingResetCredit = false
    @State private var isAligningQuota = false
    @State private var alignQuotaFeedback: OpenAIQuotaAlignmentFeedback?
    @State private var alignQuotaFeedbackClearTask: Task<Void, Never>?
    @State private var statusItemAvailableContentHeight: CGFloat?
    @State private var countdownTimerConnection: Cancellable?
    @State private var runningThreadTimerConnection: Cancellable?
    @State private var runningThreadRefreshController = CoalescedBackgroundRefreshController<OpenAIRunningThreadAttribution>()
    @AppStorage(MenuBarPopoverSizing.preferredHeightDefaultsKey) private var preferredMenuHeight = 0.0

    // 容差让系统可以把这些唤醒与其他定时器合并，降低能耗。
    private let countdownTimer = Timer.publish(every: 10, tolerance: 2, on: .main, in: .common)
    private let runningThreadTimer = Timer.publish(
        every: OpenAIRunningThreadAttributionService.defaultRecentActivityWindow,
        tolerance: 1,
        on: .main,
        in: .common
    )
    private static let shortDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter
    }()
    private static let relativeChineseFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
    private static let relativeEnglishFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var groupedAccounts: [OpenAIAccountGroup] {
        OpenAIAccountListLayout.groupedAccounts(
            from: store.accounts,
            summary: self.runningThreadSummary,
            quotaSortSettings: self.store.config.openAI.quotaSort,
            preferredAccountOrder: self.store.config.openAI.preferredDisplayAccountOrder,
            highlightActiveAccount: false
        )
    }

    private var runningThreadSummary: OpenAIRunningThreadAttribution.Summary {
        self.runningThreadAttribution.summary
    }

    private var openAIRuntimeRouteSnapshot: OpenAIRuntimeRouteSnapshot {
        self.store.openAIRuntimeRouteSnapshot(
            runningThreadAttribution: self.runningThreadAttribution,
            now: self.now
        )
    }

    private var switchTargetAccount: TokenAccount? {
        if let selectedAccountID = self.store.config.openAI.switchModeSelection?.accountId,
           let account = self.store.oauthAccount(accountID: selectedAccountID) {
            return account
        }
        return self.store.activeAccount()
    }

    private var latestRoutedAccount: TokenAccount? {
        guard let accountID = self.openAIRuntimeRouteSnapshot.latestRoutedAccountID else {
            return nil
        }
        return self.store.oauthAccount(accountID: accountID)
    }

    private func reportSwitchFailure(_ error: Error) {
        let message: String
        if case TokenStoreError.desktopStillRunning = error {
            message = L.zh
                ? "已保留原请求目标。请保存任务，完全退出 Codex 并结束旧 CLI 会话，再切换账号或开启自动调度。"
                : "The current route is unchanged. Save your work, quit Codex and close old CLI sessions, then retry."
        } else {
            message = error.localizedDescription
        }
        switchFeedback = OpenAIStatusBannerPresentation(
            title: L.zh ? "切换未完成" : "Switch not completed",
            message: message, actionTitle: nil, tone: .warning
        )
    }

    private var runtimeRouteBanner: OpenAIStatusBannerPresentation? {
        OpenAIAccountPresentation.runtimeRouteBanner(
            snapshot: self.openAIRuntimeRouteSnapshot,
            latestRoutedAccount: self.latestRoutedAccount,
            switchTargetAccount: self.switchTargetAccount,
            preferences: self.preferences
        )
    }

    private var resetCreditItems: [RateLimitResetCreditItem] {
        RateLimitResetCreditPresentation.items(from: self.store.accounts, now: self.now, preferences: self.preferences)
    }

    private var resetCreditBanner: OpenAIStatusBannerPresentation? {
        RateLimitResetCreditPresentation.banner(from: self.store.accounts, now: self.now, preferences: self.preferences)
    }

    private var resetCreditTotalAvailableCount: Int {
        // count 优先用接口的 available_count，但接口拿不到明细、或卡没带 expiresAt 时，
        // 以实际可展示的 available 卡数兜底，避免“count>0 但列表空白”被整体隐藏。
        store.accounts.reduce(0) { partial, account in
            let listed = account.availableRateLimitResetCredits(now: self.now).count
            return partial + max(account.rateLimitResetAvailableCount, listed)
        }
    }

    private var requestRouteSummary: (title: String, detail: String, model: String)? {
        guard self.store.config.openAI.remoteConnectionAccountID != nil ||
            self.store.config.openAI.hybridTargetSelection != nil else { return nil }
        do {
            let route = try CodexRouteResolver.resolve(config: self.store.config)
            return (
                "\(L.remoteConnectionAccountTitle): \(route.authAccount.label)",
                "\(L.requestTargetTitle): \(route.targetProvider.label) · \(route.targetAccount.label)",
                route.effectiveModel
            )
        } catch {
            return (
                error.localizedDescription,
                L.requestRouteSetupHint,
                self.store.activeModel
            )
        }
    }

    private var availableCount: Int {
        store.accounts.filter {
            let traffic = officialTraffic($0)
            if case .warning = traffic { return false }
            if isAutomatic && poolStatus($0, traffic: traffic).unavailableReason != nil { return false }
            return true
        }.count
    }

    private var openAIAvailabilityBadgeTitle: String? {
        OpenAIAccountPresentation.headerAvailabilityBadgeTitle(
            availableCount: self.availableCount,
            totalCount: self.store.accounts.count
        )
    }

    private var visibleOpenRouterProvider: CodexBarProvider? {
        guard let provider = store.openRouterProvider,
              provider.accounts.isEmpty == false else {
            return nil
        }
        return provider
    }

    var body: some View {
        menuContentStack
        .frame(width: MenuBarStatusItemIdentity.popoverContentWidth)
        .preferredColorScheme(self.preferredColorScheme)
        .tint(MenuSurface.accent)
        .onChange(of: preferences) { _ in requestStatusItemLayoutRefresh() }
        .onReceive(countdownTimer) { _ in
            now = Date()
            if isResetCreditsPanelPresented { showResetCreditsPanel() }
        }
        .onChange(of: self.resetCreditItems.map(\.id)) { _ in
            self.syncResetCreditsPanelAfterItemsChange()
        }
        .onReceive(runningThreadTimer) { _ in
            refreshRunningThreadAttribution()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAILoginDidSucceed)) { _ in
            self.clearError()
            refreshRunningThreadAttribution()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAILoginDidFail)) { notification in
            self.setGenericError(
                notification.userInfo?["message"] as? String ?? "OpenAI login failed."
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexbarStatusItemMenuWillOpen)) { _ in
            self.handleMenuPresentationOpened()
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexbarStatusItemMenuDidOpen)) { _ in
            self.showLegacyProviderNoticeIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexbarStatusItemMenuDidClose)) { _ in
            self.handleMenuPresentationClosed()
        }
        .onReceive(NotificationCenter.default.publisher(for: .codexbarStatusItemAvailableContentHeightDidChange)) { notification in
            let height = notification.userInfo?["height"] as? CGFloat
            if self.statusItemAvailableContentHeight != height {
                self.statusItemAvailableContentHeight = height
            }
        }
        .onChange(of: self.errorBanner) { _ in
            self.requestStatusItemLayoutRefresh()
        }
        .onChange(of: self.switchFeedback) { _ in
            self.requestStatusItemLayoutRefresh()
        }
    }

    private var routeNotice: some View {
        Group {
            if let switchFeedback {
                self.openAIStatusBanner(switchFeedback, onDismiss: { self.switchFeedback = nil })
                    .padding(.horizontal, 14)
                    .accessibilityIdentifier("codexbar.route.feedback")
            } else if remindAfterSwitch && store.pendingDesktopRoute != nil {
                let loginOnly = store.pendingTargetChange == nil
                self.openAIStatusBanner(.init(
                    title: L.zh ? "请重启 Codex 刷新状态" : "Restart Codex to refresh",
                    message: loginOnly
                        ? (L.zh ? "登录设置已更改。请保存工作并重启 Codex 或集成版 ChatGPT，独立 CLI 需单独重启。"
                                : "Login settings changed. Save your work and restart Codex or ChatGPT. Restart separate CLI sessions too.")
                        : L.zh ? "旧会话可能继续消耗原供应商额度。请保存任务，完全退出并重开 Codex。集成版请重启 ChatGPT，独立 CLI 需单独重启。"
                        : "Old sessions may still charge the previous provider. Save your work, quit and reopen Codex or its ChatGPT host. Restart separate CLI sessions too.",
                    actionTitle: nil, tone: .warning
                ))
                .padding(.horizontal, 14)
                .accessibilityIdentifier("codexbar.route.restart")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }

    private var menuContentStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            self.menuHeader

            // 提醒按文字实际高度占位，仅列表滚动。切换目标后重新从首行展示。
            VStack(spacing: 0) {
                routeNotice
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        scrollableMenuBody
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .id("routeTop")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .onChange(of: store.pendingDesktopRoute) { pending in
                        if pending != nil { proxy.scrollTo("routeTop", anchor: .top) }
                    }
                    .onChange(of: remindAfterSwitch) { enabled in
                        if enabled && store.pendingDesktopRoute != nil { proxy.scrollTo("routeTop", anchor: .top) }
                    }
                }
            }
            .frame(height: MenuBarPopoverSizing.scrollBodyHeightLimit(
                availableHeight: self.statusItemAvailableContentHeight,
                preferredHeight: CGFloat(self.preferredMenuHeight)
            ), alignment: .top)

            Spacer(minLength: 0)
            MenuBarHeightResizeHandle()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, MenuBarPopoverSizing.topContentInset)
        .padding(.bottom, MenuBarPopoverSizing.bottomContentInset)
        .frame(height: MenuBarPopoverSizing.clampedHeight(
            desiredHeight: MenuBarPopoverSizing.defaultHeight,
            availableHeight: self.statusItemAvailableContentHeight,
            preferredHeight: CGFloat(self.preferredMenuHeight)
        ))
        .background(
            LinearGradient(
                colors: [MenuSurface.backgroundTop.opacity(self.preferences.backgroundOpacity), MenuSurface.backgroundBottom.opacity(self.preferences.backgroundOpacity)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }

    private var preferences: ApplicationPreferences { self.preferencesStore.preferences }

    private var preferredColorScheme: ColorScheme? {
        switch self.preferences.theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    private var menuHeader: some View {
        HStack(spacing: 8) {
            if preferences.showAppIcon {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 25, height: 25)
            }
            Text("CodexBar").font(MenuSurface.font(size: 14, weight: .semibold))
            Text("LITE").font(MenuSurface.font(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(MenuSurface.accent)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(MenuSurface.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
            Spacer()
            addManagementMenu
            refreshToolbarButton
            settingsToolbarButton
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var activeOpenAIAccount: TokenAccount? {
        if let pending = store.pendingTargetChange {
            guard pending.providerID == store.config.oauthProvider()?.id else { return nil }
            return store.oauthAccount(accountID: pending.accountID)
        }
        if let route = self.store.resolvedRoute {
            guard route.targetProvider.kind == .openAIOAuth else { return nil }
            if isAutomatic {
                if let id = gatewayTraffic.active.sorted().first { return store.oauthAccount(accountID: id) }
                return store.aggregateRoutedAccount
            }
            return self.store.accounts.first(where: { $0.accountId == route.targetAccount.id })
        }
        guard self.store.activeProvider?.kind == .openAIOAuth else { return nil }
        let selectedAccountID = self.store.activeProviderAccount?.id
        return self.store.accounts.first(where: { $0.accountId == selectedAccountID })
            ?? self.store.accounts.first(where: \.isActive)
    }

    @ViewBuilder
    private var scrollableMenuBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let pendingAvailability = self.updateCoordinator.pendingAvailability {
                self.updateAvailableBanner(availability: pendingAvailability)
            }
            VStack(alignment: .leading, spacing: 14) {
                codexAccountRouteCard
                openAIAccountsSection
                providersSection
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .task(id: isPanelVisible ? store.routeChangedAt : nil) {
                if isPanelVisible { await observeAccountTraffic() }
            }
            if let banner = self.errorBanner {
                HStack {
                    let isNotice = banner.source == .notice
                    Image(systemName: isNotice ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(isNotice ? MenuSurface.accent : .yellow)
                    Text(banner.message)
                        .font(.caption)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        self.clearError()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(10)
                .background(MenuSurface.raised, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .padding(.bottom, 8)
    }

    private func targetLabel(_ provider: CodexBarProvider?, _ id: String, pool: Bool) -> String {
        if pool { return L.zh ? "OpenAI · 自动调度" : "OpenAI · Auto routing" }
        guard let provider else { return L.zh ? "原服务已移除" : "Previous provider removed" }
        if provider.kind == .openAIOAuth, let account = store.oauthAccount(accountID: id) {
            return "OpenAI · " + accountIdentity(account)
        }
        guard let account = provider.accounts.first(where: { $0.id == id }) else { return provider.label }
        return provider.label + " · " + privacyLabel(account.label)
    }

    private func pendingRouteSummary(_ old: DesktopRouteSnapshot, route: ResolvedCodexRoute) -> some View {
        let original = store.config.provider(id: old.providerID)
        let before = targetLabel(original, old.accountID, pool: old.pool)
        let after = targetLabel(route.targetProvider, route.targetAccount.id, pool: isAutomatic)
        return VStack(alignment: .leading, spacing: 5) {
            if old.matchesTarget(route) {
                Text((L.zh ? "请求目标未变 · " : "Unchanged target · ") + after)
                    .font(MenuSurface.font(size: 11, weight: .semibold))
                if old.pool, !route.usesFixedOAuthIdentity, let login = store.oauthAccount(accountID: route.authAccount.id) {
                    Text((L.zh ? "已保存基础登录账号 · " : "Saved pool login · ") + accountIdentity(login))
                } else {
                    Text(route.usesFixedOAuthIdentity
                         ? (L.zh ? "已固定登录身份，旧会话可能仍使用之前的身份。" : "Login pinned. Existing sessions may still use the previous login.")
                         : (L.zh ? "已取消固定登录身份，旧会话可能仍保留原登录。" : "Login unpinned. Existing sessions may retain their login."))
                }
            } else {
                Text((L.zh ? "请求目标（重启前）· " : "Before restart · ") + before)
                    .font(MenuSurface.font(size: 11, weight: .semibold))
                Text((L.zh ? "已保存的新目标 · " : "Saved target · ") + after)
                    .font(MenuSurface.font(size: 11, weight: .medium))
            }
            Text(observationSummary(original: original, destination: route.targetProvider))
                .foregroundStyle(.secondary)
        }
        .font(MenuSurface.font(size: 10))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("codexbar.route.pending")
    }

    private func observationSummary(original: CodexBarProvider?, destination: CodexBarProvider) -> String {
        guard routeCounts.available else { return L.zh ? "等待可读取的 Codex HTTP 日志" : "Waiting for Codex HTTP logs" }
        let same = original?.id == destination.id || (original?.baseURL != nil && original?.baseURL == destination.baseURL)
        var parts = [String]()
        if routeCounts.direct + routeCounts.bridge > 0 {
            parts.append((same ? (L.zh ? "同一地址" : "Shared endpoint") : destination.label) + " ×\(routeCounts.direct + routeCounts.bridge)")
        }
        if routeCounts.previous > 0, let original { parts.append(original.label + " ×\(routeCounts.previous)") }
        if routeCounts.localGateway > 0 { parts.append((L.zh ? "本机网关" : "Local gateway") + " ×\(routeCounts.localGateway)") }
        if routeCounts.official > 0 { parts.append("OpenAI ×\(routeCounts.official)") }
        if routeCounts.other > 0 { parts.append((L.zh ? "其他" : "Other") + " ×\(routeCounts.other)") }
        if routeCounts.failed > 0 { parts.append((L.zh ? "失败" : "Failed") + " ×\(routeCounts.failed)") }
        if parts.isEmpty { return L.zh ? "切换后尚未观察到 HTTP 请求" : "No HTTP requests observed since switching" }
        return (L.zh ? "近 5 分钟 HTTP · " : "HTTP · 5 min · ") + parts.joined(separator: "  ")
            + (L.zh ? "（按地址统计，无法区分账号）" : " (endpoints only, accounts unknown)")
    }

    @ViewBuilder
    private var codexAccountRouteCard: some View {
        if self.activeOpenAIAccount != nil
            || self.requestRouteSummary != nil
            || (self.store.activeProvider != nil && self.store.activeProviderAccount != nil) {
            VStack(alignment: .leading, spacing: 10) {
                if store.routeFileMismatch {
                    Text(L.zh ? "请核对 Codex 的登录身份、请求目标和默认模型，当前配置不匹配或无法读取。"
                              : "Check the Codex login, target and default model. The configuration differs or cannot be read.")
                        .font(MenuSurface.font(size: 10)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let issue = store.routeIssue {
                    Text(issue).font(MenuSurface.font(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if let pending = store.pendingDesktopRoute, let route = store.resolvedRoute {
                    pendingRouteSummary(pending, route: route)
                } else if let route = store.resolvedRoute, route.targetProvider.kind != .openAIOAuth {
                    ThirdPartyRouteStatus(store: store, route: route, seen: routeCounts, isPanelVisible: isPanelVisible)
                } else if let route = store.resolvedRoute {
                    let target = isAutomatic ? (L.zh ? "OpenAI · 自动调度" : "OpenAI · Auto routing")
                        : "OpenAI · " + (activeOpenAIAccount.map { accountIdentity($0) } ?? privacyLabel(route.targetAccount.label))
                    Text((L.zh ? "请求目标 · " : "Target · ") + target)
                        .font(MenuSurface.font(size: 11, weight: .semibold)).lineLimit(1)
                }
                if store.pendingDesktopRoute == nil, store.resolvedRoute?.targetProvider.kind == .openAIOAuth,
                   routeCounts.available && routeCounts.other > 0 {
                    Text(L.zh ? "近 5 分钟检测到其他地址的请求，请核对旧会话和独立客户端。"
                              : "Other endpoints seen in the last 5 min. Check older sessions and other clients.")
                        .font(MenuSurface.font(size: 10)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if store.legacyPoolActive && remindAfterSwitch && store.pendingDesktopRoute == nil {
                    Text(L.zh ? "自动调度已关闭。旧连接仍保留账号池，请重启 Codex 刷新状态。"
                              : "Auto routing is off. Old connections retain pool access. Restart Codex to refresh.")
                        .font(MenuSurface.font(size: 10)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isAutomatic { poolRouteSummary }
                self.codexRouteControls
                if store.resolvedRoute?.routesOpenAITargetThroughGateway == true,
                   let recent = gatewayTraffic.lastRequest, recent.time >= store.routeChangedAt,
                   recent.model != store.activeModel {
                    Text((L.zh ? "网关最近请求 · " : "Latest gateway request · ") + recent.model)
                        .font(MenuSurface.font(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var codexRouteControls: some View {
        if let requestRouteSummary {
            self.modelSelectionRow(currentModel: requestRouteSummary.model)
        } else if self.store.activeProvider != nil,
                  self.store.activeProviderAccount != nil {
            self.modelSelectionRow(currentModel: self.store.activeModel)
        }
    }

    private func modelSelectionRow(currentModel: String) -> some View {
        HStack(spacing: 4) {
            self.compactSelectionMenu(
                title: ReserveModelPolicy.displayName(for: currentModel),
                accessibilityLabel: L.zh ? "模型" : "Model",
                options: self.store.routeModelOptions(currentModel: currentModel),
                currentValue: currentModel,
                titleForOption: ReserveModelPolicy.displayName(for:),
                fillsAvailableWidth: true
            ) { modelID in
                Task { await self.updateSelectedRouteModel(modelID) }
            }
            .frame(maxWidth: .infinity)
            .help(L.zh ? "新会话默认模型 · \(currentModel)。已有会话沿用自己的选择。" : "Default for new chats · \(currentModel). Existing chats keep their selection.")

            let effectiveReasoningEffort = CodexBarGlobalSettings.compatibleReasoningEffort(
                self.store.config.global.reasoningEffort,
                for: currentModel,
                catalog: self.store.codexServiceTierCatalog
            )
            self.compactSelectionMenu(
                title: effectiveReasoningEffort,
                accessibilityLabel: L.zh ? "推理强度" : "Reasoning effort",
                options: CodexBarGlobalSettings.reasoningEffortOptions(
                    for: currentModel,
                    currentValue: effectiveReasoningEffort,
                    catalog: self.store.codexServiceTierCatalog
                ),
                currentValue: effectiveReasoningEffort
            ) { effort in
                Task { await self.updateSelectedReasoningEffort(effort) }
            }
            .layoutPriority(1)

            // 档位名单来自 Codex 的模型目录缓存，随后端能力自动变化。
            let effectiveServiceTier = CodexBarGlobalSettings.compatibleServiceTier(
                self.store.config.global.serviceTier,
                for: currentModel,
                catalog: self.store.codexServiceTierCatalog
            )
            self.compactSelectionMenu(
                title: effectiveServiceTier,
                accessibilityLabel: L.zh ? "服务档位" : "Service tier",
                options: self.store.serviceTierOptions(for: currentModel),
                currentValue: effectiveServiceTier
            ) { serviceTier in
                Task { await self.updateSelectedServiceTier(serviceTier) }
            }
            .layoutPriority(1)

            self.contextWindowMenu(currentModel: currentModel)
                .layoutPriority(1)
        }
        .font(MenuSurface.font(size: 10, weight: .medium, design: .monospaced))
        .lineLimit(1)
    }

    private func contextWindowMenu(currentModel: String) -> some View {
        let catalogModel = self.store.codexServiceTierCatalog?.model(for: currentModel)
        let currentWindow = self.store.config.global.displayContextWindow(for: currentModel, catalog: self.store.codexServiceTierCatalog)
        let overrideWindow = self.store.config.global.contextWindowOverride(for: currentModel)
        let presetOptions = Array(Set(CodexBarGlobalSettings.presetContextWindows
            + [catalogModel?.contextWindow, catalogModel?.maxContextWindow, overrideWindow].compactMap { $0 })).sorted()
        var items = presetOptions.map { window in
            RouteSelectionMenuItem(
                id: String(window), title: self.formatContextWindow(window), isSelected: window == currentWindow
            ) {
                self.requestContextWindowUpdate(window, for: currentModel)
            }
        }
        items.append(.separator)
        items.append(RouteSelectionMenuItem(id: "custom", title: L.contextWindowCustomAction) {
            self.promptForCustomContextWindow(currentModel: currentModel)
        })
        if overrideWindow != nil {
            items.append(RouteSelectionMenuItem(id: "default", title: L.contextWindowUseModelDefaultAction) {
                Task { await self.updateSelectedContextWindow(nil, for: currentModel) }
            })
        }
        return RouteSelectionMenu(
            title: self.formatContextWindow(currentWindow),
            accessibilityLabel: L.zh ? "上下文窗口" : "Context window",
            items: items,
            compact: true
        )
        .fixedSize(horizontal: false, vertical: true)
        .help(L.contextWindowMenuHelp(currentModel))
    }

    private func compactSelectionMenu(
        title: String,
        accessibilityLabel: String,
        options: [String],
        currentValue: String,
        titleForOption: (String) -> String = { $0 },
        fillsAvailableWidth: Bool = false,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        RouteSelectionMenu(
            title: title,
            accessibilityLabel: accessibilityLabel,
            items: options.map { value in
                RouteSelectionMenuItem(id: value, title: titleForOption(value), isSelected: value == currentValue) {
                    onSelect(value)
                }
            },
            compact: true,
            fillsAvailableWidth: fillsAvailableWidth
        )
        .fixedSize(horizontal: false, vertical: true)
    }

    private var refreshToolbarButton: some View {
        Button {
            Task { await self.refresh(origin: .manual, announceResult: true) }
        } label: {
            if self.isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(MenuSurface.font(size: 12, weight: .medium))
            }
        }
        .buttonStyle(.plain)
        .frame(width: 26, height: 28)
        .foregroundStyle(MenuSurface.muted)
        .disabled(self.isRefreshing)
        .help(L.refreshUsage)
    }

    private var addManagementMenu: some View {
        Menu {
            Button {
                self.startOAuthLogin()
            } label: {
                Label(L.zh ? "添加 Codex 账号" : "Add Codex account", systemImage: "person.crop.circle.badge.plus")
            }
            .accessibilityIdentifier("codexbar.login.codex")
            Button {
                self.openAddProviderWindow()
            } label: {
                Label(L.zh ? "连接中转站" : "Connect provider", systemImage: "link")
            }
            .accessibilityIdentifier("codexbar.management.codex.connect-provider")
        } label: {
            Image(systemName: "plus")
                .font(MenuSurface.font(size: 13, weight: .semibold))
                .frame(width: 26, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .foregroundStyle(MenuSurface.muted)
        .accessibilityLabel(L.zh ? "添加账号或 Provider" : "Add account or provider")
        .accessibilityIdentifier("codexbar.login-openai.toolbar")
    }

    private var settingsToolbarButton: some View {
        Button(action: self.openSettingsWindow) {
            Image(systemName: "gearshape")
                .font(MenuSurface.font(size: 13, weight: .medium))
                .frame(width: 30, height: 32)
        }
        .buttonStyle(.plain)
        .foregroundStyle(MenuSurface.muted)
        .help(L.settings)
        .accessibilityIdentifier("codexbar.header.settings")
    }

    private func updateAvailableBanner(availability: AppUpdateAvailability) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(MenuSurface.font(size: 16, weight: .semibold))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(L.menuUpdateAvailableTitle(availability.release.version))
                    .font(MenuSurface.font(size: 11, weight: .medium))
                Text(L.menuUpdateAvailableSubtitle(availability.currentVersion, availability.release.version))
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button(L.menuUpdateAction) {
                Task { await self.updateCoordinator.handleToolbarAction() }
            }
            .disabled(self.updateCoordinator.isChecking)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func openAIAvailabilityBadge(title: String) -> some View {
        Text(title)
            .font(MenuSurface.font(size: 10))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(availableCount > 0 ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
            .foregroundColor(availableCount > 0 ? .green : .red)
            .cornerRadius(4)
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var openAIAccountsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L.zh ? "官方账号管理" : "Official accounts")
                    .font(MenuSurface.font(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Spacer(minLength: 0)

                if let openAIAvailabilityBadgeTitle {
                    self.openAIAvailabilityBadge(title: openAIAvailabilityBadgeTitle)
                }

                Spacer(minLength: 8)

                Toggle(L.zh ? "自动调度" : "Auto routing", isOn: Binding(
                    get: { isAutomatic },
                    set: { enabled in
                        do {
                            try store.setOfficialPoolEnabled(enabled)
                            switchFeedback = nil
                            clearError()
                        } catch { reportSwitchFailure(error) }
                    }
                ))
                .toggleStyle(OfficialPoolSwitchStyle())
                .font(MenuSurface.font(size: 11, weight: .medium))
                .fixedSize()
                .disabled(store.accounts.isEmpty)
                .help(L.zh ? "仅调度官方账号。关闭后恢复开启前的账号或中转站。" : "Route among OpenAI accounts. Turn off to restore manual routing.")
                .accessibilityIdentifier("codexbar.official.auto")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 10) {
                self.officialAccountDetails
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 11)
            .background(RoundedRectangle(cornerRadius: 8).fill(MenuSurface.raised))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.12))
            }
        }
    }

    private var officialAccountDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let resetCreditBanner {
                self.openAIStatusBanner(
                    resetCreditBanner,
                    onAction: {
                        if let soonest = RateLimitResetCreditPresentation.soonest(
                            from: self.store.accounts,
                            now: self.now,
                            preferences: self.preferences
                        ) {
                            self.beginResetCreditConfirmation(soonest)
                        }
                    },
                    onDismiss: {
                        self.preferencesStore.update { $0.showResetCreditExpiryBanner = false }
                    }
                )
                .accessibilityIdentifier("codexbar.reset-credit-expiry-banner")
            }

            if let pendingResetCredit {
                self.resetCreditConfirmation(pendingResetCredit)
            } else if self.resetCreditItems.isEmpty == false {
                self.resetCreditsSection(self.resetCreditItems)
            } else if self.resetCreditTotalAvailableCount > 0 {
                // 有数量但拿不到（或无 expiresAt）可展示的卡：不能整个隐掉，提示用户存在但缺详情。
                self.resetCreditsMissingDetailNotice(count: self.resetCreditTotalAvailableCount)
            }

            if !self.store.accounts.isEmpty,
               self.store.config.openAI.showsQuotaWindowStart || runtimeRouteBanner?.actionTitle != nil {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if self.store.config.openAI.showsQuotaWindowStart {
                        if self.isAligningQuota {
                            ProgressView().controlSize(.mini)
                        }
                        Button {
                            Task { await self.alignQuotaWindows() }
                        } label: {
                            Text(self.alignQuotaRowTitle).lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .font(MenuSurface.font(size: 10, weight: .medium))
                        .foregroundStyle(self.alignQuotaRowColor)
                        .disabled(self.isAligningQuota)
                        .help(L.alignQuotaHint)
                        .accessibilityIdentifier("codexbar.align-quota-button")
                    }
                    if let runtimeRouteBanner, let actionTitle = runtimeRouteBanner.actionTitle {
                        Button(actionTitle) {
                            self.clearStaleAggregateStickyIfNeeded()
                        }
                        .buttonStyle(.borderless)
                        .font(MenuSurface.font(size: 10, weight: .medium))
                        .foregroundColor(runtimeRouteBanner.tone == .warning ? .orange : .secondary)
                        .help(L.aggregateRuntimeClearStaleStickyHint)
                    }
                }
                .padding(.horizontal, 10)
            }

            if store.accounts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L.zh ? "还没有 Codex 账号" : "No Codex account added")
                        .font(MenuSurface.font(size: 11, weight: .medium))
                    Text(L.zh ? "使用顶部加号添加 OpenAI OAuth 账号" : "Use the plus button above to add an OpenAI OAuth account")
                        .font(MenuSurface.font(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(MenuSurface.raised)
                )
            } else {
                self.openAIAccountGroupsView(self.groupedAccounts)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func providerDisclosure(_ count: Int) -> some View {
        Button {
            isProvidersExpanded.toggle()
            requestStatusItemLayoutRefresh()
            DispatchQueue.main.async { self.requestStatusItemLayoutRefresh() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(MenuSurface.font(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isProvidersExpanded ? 90 : 0))
                    .animation(.easeInOut(duration: 0.12), value: isProvidersExpanded)
                Text(L.zh ? "第三方中转站" : "Third-party providers")
                    .font(MenuSurface.font(size: 11, weight: .bold, design: .monospaced))
                Text("\(count)")
                    .font(MenuSurface.font(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var providersSection: some View {
        let openRouterProvider = self.visibleOpenRouterProvider
        let providerCount = store.customProviders.count + (openRouterProvider == nil ? 0 : 1)

        if providerCount > 0 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    providerDisclosure(providerCount)
                    Button {
                        openAddProviderWindow(defaultPreset: .custom)
                    } label: {
                        Label(L.zh ? "添加中转站" : "Add provider", systemImage: "plus")
                            .font(MenuSurface.font(size: 10, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                }

                if isProvidersExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(store.customProviders) { provider in
                            CompatibleProviderRowView(
                                provider: provider,
                                automatic: isAutomatic,
                                savedAccountID: store.resolvedRoute?.targetProvider.id == provider.id ? store.resolvedRoute?.targetAccount.id : nil,
                                traffic: { relayTraffic(provider, $0) }
                            ) { account in
                                Task {
                                    await activateCompatibleProvider(
                                        providerID: provider.id,
                                        accountID: account.id
                                    )
                                }
                            } onEditProvider: {
                                openProviderEditor(provider)
                            } onAddAccount: {
                                openAddProviderAccountWindow(provider: provider)
                            } onEditAccount: { account in
                                openProviderEditor(provider, account: account)
                            } onDeleteAccount: { account in
                                deleteCompatibleAccount(providerID: provider.id, accountID: account.id)
                            } onDeleteProvider: {
                                deleteProvider(providerID: provider.id)
                            } onReviewCompatibility: {
                                _ = self.reviewLegacyProviderCompatibility(providerID: provider.id)
                            }
                        }

                        if let provider = openRouterProvider {
                            OpenRouterProviderRowView(
                                provider: provider,
                                automatic: isAutomatic,
                                savedAccountID: store.resolvedRoute?.targetProvider.id == provider.id ? store.resolvedRoute?.targetAccount.id : nil,
                                traffic: { relayTraffic(provider, $0) }
                            ) { account in
                                Task {
                                    if provider.openRouterEffectiveModelID == nil {
                                        openEditOpenRouterWindow(provider: provider)
                                        return
                                    }
                                    await activateOpenRouterProvider(accountID: account.id)
                                }
                            } onSelectModel: { modelID in
                                Task {
                                    await selectOpenRouterModel(modelID)
                                }
                            } onAddAccount: {
                                openAddOpenRouterAccountWindow(provider: provider)
                            } onEditModel: {
                                openEditOpenRouterWindow(provider: provider)
                            } onEditAccount: { account in
                                openProviderEditor(provider, account: account)
                            } onDeleteAccount: { account in
                                deleteOpenRouterAccount(accountID: account.id)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func openAIAccountGroupsView(_ groups: [OpenAIAccountGroup]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(groups) { group in
                if group.id != groups.first?.id { MenuSurface.line.frame(height: 1) }
                VStack(alignment: .leading, spacing: 2) {
                    if group.accounts.count > 1 || group.representativeAccount.map({
                        self.accountIdentity($0) != self.privacyLabel($0.displayIdentifier)
                    }) == true {
                        if let copyableEmail = OpenAIAccountPresentation.copyableAccountGroupEmail(group.email) {
                            Button {
                                self.copyOpenAIAccountGroupEmail(copyableEmail)
                            } label: {
                                self.openAIAccountGroupHeaderLabel(group)
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                        } else {
                            self.openAIAccountGroupHeaderLabel(group)
                        }
                    }

                    ForEach(group.accounts) { account in
                        let traffic = officialTraffic(account)
                        let rowState = OpenAIAccountRowState(
                            isNextUseTarget: store.isSavedTarget(providerID: store.config.oauthProvider()?.id, accountID: account.accountId),
                            runningThreadCount: self.runningThreadSummary.runningThreadCount(for: account.accountId),
                            accountUsageMode: .switchAccount
                        )
                        AccountRowView(
                            account: account,
                            accountLabel: self.privacyLabel(account.displayIdentifier),
                            accountDetail: self.accountDetail(account, isSharedGroup: group.accounts.count > 1),
                            rowState: rowState,
                            routeTraffic: traffic,
                            automatic: isAutomatic,
                            poolStatus: isAutomatic ? poolStatus(account, traffic: traffic) : nil,
                            isRefreshing: refreshingAccounts.contains(account.id),
                            usageDisplayMode: self.store.config.openAI.usageDisplayMode,
                            defaultManualActivationBehavior: self.store.config.openAI.manualActivationBehavior,
                            onActivate: { trigger in
                                Task { await activateAccount(account, trigger: trigger) }
                            },
                            onRefresh: { Task { await refreshAccount(account, announceResult: true) } },
                            onReauth: { reauthAccount(account) },
                            onDelete: { store.remove(account) },
                            onCopyEmail: OpenAIAccountPresentation.copyableAccountGroupEmail(group.email).map { email in
                                { self.copyOpenAIAccountGroupEmail(email) }
                            },
                            showsQuotaDetails: true,
                            now: self.now,
                            compactManagement: true
                        )
                        .accessibilityIdentifier("codexbar.management.codex.other.\(account.accountId)")
                    }
                }
            }
        }
    }

    private func openAIAccountGroupHeaderLabel(_ group: OpenAIAccountGroup) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(group.representativeAccount.map(self.accountIdentity) ?? self.privacyLabel(group.email))
                .font(MenuSurface.font(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(MenuSurface.foreground.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            if let copiedConfirmation = OpenAIAccountPresentation.accountGroupCopyConfirmationText(
                groupEmail: group.email,
                copiedEmail: self.copiedOpenAIAccountGroupEmail
            ) {
                Text(copiedConfirmation)
                    .font(MenuSurface.font(size: 9, weight: .medium))
                    .foregroundColor(.green)
                    .lineLimit(1)
            } else if let remark = group.headerQuotaRemark(now: now) {
                Text(remark)
                    .font(MenuSurface.font(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(.orange)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 2)
    }

    private func resetCreditsSection(_ items: [RateLimitResetCreditItem]) -> some View {
        let collapsed = RateLimitResetCreditPresentation.collapsedItems(items)
        let canExpand = RateLimitResetCreditPresentation.canExpand(items)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L.resetCreditsSectionTitle)
                    .font(MenuSurface.font(size: 11, weight: .medium))
                Text(L.resetCreditCount(items.count))
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
                if let soonest = items.first {
                    Button(L.resetCreditUseSoonest) {
                        self.beginResetCreditConfirmation(soonest)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(MenuSurface.font(size: 10, weight: .medium))
                }
                if canExpand {
                    Button {
                        self.isResetCreditsExpanded.toggle()
                        self.requestStatusItemLayoutRefresh()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(MenuSurface.font(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                            .rotationEffect(.degrees(self.isResetCreditsExpanded ? 90 : 0))
                    }
                    .buttonStyle(.plain)
                    .help(L.resetCreditShowAllHint)
                }
            }

            ForEach(self.isResetCreditsExpanded ? items : collapsed) { item in
                ResetCreditItemRow(item: item, now: self.now) {
                    self.beginResetCreditConfirmation(item)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MenuSurface.raised)
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MenuSurface.line, lineWidth: 1))
    }

    private func resetCreditsMissingDetailNotice(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(MenuSurface.font(size: 10, weight: .semibold))
                .foregroundColor(.orange)
            Text(L.resetCreditMissingDetails(count))
                .font(MenuSurface.font(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MenuSurface.raised)
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MenuSurface.line, lineWidth: 1))
    }

    private func resetCreditConfirmation(_ item: RateLimitResetCreditItem) -> some View {
        var displayedItem = item
        if let account = self.store.oauthAccount(accountID: item.accountId) {
            displayedItem.accountLabel = self.accountIdentity(account)
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(L.resetCreditConfirm)
                .font(MenuSurface.font(size: 11, weight: .medium))
            Text(
                RateLimitResetCreditPresentation.confirmMessage(
                    for: displayedItem,
                    now: self.now
                )
            )
            .font(MenuSurface.font(size: 10))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if item.hasMostlyUnusedWindows() {
                Text(L.resetCreditEmptyWindowWarning)
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(L.resetCreditCancel) {
                    self.pendingResetCredit = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(self.isConsumingResetCredit)

                Button(L.resetCreditConfirm) {
                    Task { await self.consumeResetCredit(item) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(self.isConsumingResetCredit)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MenuSurface.raised)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.16), lineWidth: 0.8)
        }
    }

    private func openAIStatusBanner(
        _ banner: OpenAIStatusBannerPresentation,
        onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        let accentColor: Color = banner.tone == .warning ? .orange : MenuSurface.accent
        let iconName = banner.tone == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(MenuSurface.font(size: 12, weight: .semibold))
                .foregroundColor(accentColor)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(banner.title)
                    .font(MenuSurface.font(size: 11, weight: .medium))
                    .foregroundColor(.primary)

                Text(banner.message)
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let actionTitle = banner.actionTitle,
                   let onAction {
                    Button(actionTitle, action: onAction)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .font(MenuSurface.font(size: 10, weight: .medium))
                }
            }

            Spacer(minLength: 4)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(MenuSurface.font(size: 9, weight: .semibold))
                        .frame(width: MenuSurface.iconButtonSize, height: MenuSurface.iconButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .help(L.zh ? "关闭提醒" : "Dismiss reminder")
                .accessibilityLabel(L.zh ? "关闭提醒" : "Dismiss reminder")
                .accessibilityIdentifier("codexbar.status-banner.dismiss")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MenuSurface.raised)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(accentColor.opacity(0.16), lineWidth: 0.8)
        }
    }

    private func copyOpenAIAccountGroupEmail(_ email: String) {
        guard let copiedEmail = OpenAIAccountGroupEmailCopyAction.perform(email: email) else {
            return
        }

        self.copiedOpenAIAccountGroupEmail = copiedEmail
        self.pendingCopiedOpenAIAccountGroupEmailHide?.cancel()
        let hideWorkItem = DispatchWorkItem {
            self.copiedOpenAIAccountGroupEmail = nil
            self.pendingCopiedOpenAIAccountGroupEmailHide = nil
        }
        self.pendingCopiedOpenAIAccountGroupEmailHide = hideWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: hideWorkItem)
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return L.justUpdated }
        if seconds < 3600 { return L.minutesAgo(seconds / 60) }
        return L.hoursAgo(seconds / 3600)
    }

    private func accountIdentity(_ account: TokenAccount) -> String {
        OpenAIAccountPresentation.identityLabel(for: account, preferences: self.preferences)
    }

    private func accountDetail(_ account: TokenAccount, isSharedGroup: Bool) -> String? {
        if let organization = account.organizationName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !organization.isEmpty, organization != self.accountIdentity(account),
           !(self.preferences.hideAccountEmail && organization.contains("@")) {
            return organization
        }
        guard isSharedGroup, !account.accountId.isEmpty, !account.accountId.contains("@") else { return nil }
        return "…" + account.accountId.suffix(6)
    }

    private func privacyLabel(_ value: String) -> String {
        guard self.preferences.hideAccountEmail, value.contains("@") else { return value }
        return L.zh ? "账户已隐藏" : "Account hidden"
    }

    private func formatContextWindow(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: value % 1_000_000 == 0 ? "%.0fM" : "%.2fM", Double(value) / 1_000_000)
        }
        if value >= 1_000, value % 1_000 == 0 {
            return "\(value / 1_000)k"
        }
        return "\(value)"
    }

    private func parseContextWindowInput(_ value: String) -> Int? {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: ",", with: "")
            .lowercased()
        guard normalized.isEmpty == false else { return nil }

        let multiplier: Double
        let numericPart: String
        if normalized.hasSuffix("k") {
            multiplier = 1_000
            numericPart = String(normalized.dropLast())
        } else if normalized.hasSuffix("m") {
            multiplier = 1_000_000
            numericPart = String(normalized.dropLast())
        } else {
            multiplier = 1
            numericPart = normalized
        }

        guard let number = Double(numericPart),
              number.isFinite,
              number > 0 else {
            return nil
        }
        guard let result = Int(exactly: (number * multiplier).rounded()) else { return nil }
        return CodexBarGlobalSettings.normalizedModelContextWindow(result)
    }

    private func promptForCustomContextWindow(currentModel: String) {
        let alert = NSAlert()
        alert.messageText = L.contextWindowCustomTitle
        alert.informativeText = L.contextWindowCustomMessage(currentModel)
        alert.addButton(withTitle: L.save)
        alert.addButton(withTitle: L.cancel)

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        input.placeholderString = self.formatContextWindow(CodexBarGlobalSettings.defaultContextWindow(for: currentModel, catalog: self.store.codexServiceTierCatalog))
        input.stringValue = self.formatContextWindow(
            self.store.config.global.displayContextWindow(for: currentModel, catalog: self.store.codexServiceTierCatalog)
        )
        alert.accessoryView = input

        guard self.presentContextWindowAlert(alert) == .alertFirstButtonReturn else { return }
        guard let contextWindow = self.parseContextWindowInput(input.stringValue) else {
            self.showInvalidContextWindowAlert()
            return
        }
        self.requestContextWindowUpdate(contextWindow, for: currentModel)
    }

    private func requestContextWindowUpdate(_ contextWindow: Int, for modelID: String) {
        guard self.confirmLargeContextWindowIfNeeded(contextWindow, modelID: modelID) else { return }
        Task { await self.updateSelectedContextWindow(contextWindow, for: modelID) }
    }

    private func confirmLargeContextWindowIfNeeded(_ contextWindow: Int, modelID: String) -> Bool {
        let defaultWindow = CodexBarGlobalSettings.defaultContextWindow(for: modelID, catalog: self.store.codexServiceTierCatalog)
        let exceededMaximum = self.store.codexServiceTierCatalog?.model(for: modelID)?.maxContextWindow
            .flatMap { contextWindow > $0 ? $0 : nil }
        guard contextWindow > defaultWindow || exceededMaximum != nil else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.contextWindowLargeConfirmationTitle
        alert.informativeText = L.contextWindowLargeConfirmationMessage(
            modelID,
            self.formatContextWindow(contextWindow),
            self.formatContextWindow(defaultWindow),
            catalogMaximum: exceededMaximum.map(self.formatContextWindow)
        )
        alert.addButton(withTitle: L.contextWindowLargeConfirmationConfirm)
        alert.addButton(withTitle: L.cancel)
        return self.presentContextWindowAlert(alert) == .alertFirstButtonReturn
    }

    private func showInvalidContextWindowAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L.contextWindowInvalidTitle
        alert.informativeText = L.contextWindowInvalidMessage
        alert.addButton(withTitle: "OK")
        _ = self.presentContextWindowAlert(alert)
    }

    private func requestStatusItemLayoutRefresh() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .codexbarRequestStatusItemLayoutRefresh,
                object: nil
            )
        }
    }

    private func beginResetCreditConfirmation(_ item: RateLimitResetCreditItem) {
        self.closeResetCreditsPanel()
        self.pendingResetCredit = item
    }

    private func resolveResetCreditsAnchor(_ view: NSView) {
        if self.resetCreditsAnchorView !== view {
            self.resetCreditsAnchorView = view
        }
        guard self.isResetCreditsPanelPresented else { return }
        self.showResetCreditsPanel()
    }

    private func setResetCreditsHover(_ hovering: Bool) {
        self.isResetCreditsHovered = hovering
        if hovering {
            self.presentResetCreditsPanel()
        } else {
            self.scheduleResetCreditsPanelHideIfNeeded()
        }
    }

    private func setResetCreditsPanelHover(_ hovering: Bool) {
        self.isResetCreditsPanelHovered = hovering
        if hovering {
            self.presentResetCreditsPanel()
        } else {
            self.scheduleResetCreditsPanelHideIfNeeded()
        }
    }

    private func toggleResetCreditsPanelPinned() {
        if self.isResetCreditsPanelPinned {
            self.isResetCreditsPanelPinned = false
            if self.isResetCreditsHovered == false && self.isResetCreditsPanelHovered == false {
                self.closeResetCreditsPanel()
            }
            return
        }
        self.isResetCreditsPanelPinned = true
        self.presentResetCreditsPanel()
    }

    private func presentResetCreditsPanel() {
        guard RateLimitResetCreditPresentation.canExpand(self.resetCreditItems) else {
            self.closeResetCreditsPanel()
            return
        }
        self.pendingResetCreditsHide?.cancel()
        self.pendingResetCreditsHide = nil
        self.isResetCreditsPanelPresented = true
        self.showResetCreditsPanel()
    }

    private func scheduleResetCreditsPanelHideIfNeeded() {
        guard self.isResetCreditsPanelPinned == false else { return }
        self.pendingResetCreditsHide?.cancel()
        let work = DispatchWorkItem {
            if self.isResetCreditsPanelPinned == false,
               self.isResetCreditsHovered == false,
               self.isResetCreditsPanelHovered == false {
                self.closeResetCreditsPanel()
            }
        }
        self.pendingResetCreditsHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    private func closeResetCreditsPanel() {
        self.pendingResetCreditsHide?.cancel()
        self.pendingResetCreditsHide = nil
        self.isResetCreditsPanelPresented = false
        self.isResetCreditsHovered = false
        self.isResetCreditsPanelHovered = false
        self.isResetCreditsPanelPinned = false
        DetachedWindowPresenter.shared.close(id: self.resetCreditsPanelID)
    }

    private func syncResetCreditsPanelAfterItemsChange() {
        guard self.isResetCreditsPanelPresented else { return }
        if RateLimitResetCreditPresentation.canExpand(self.resetCreditItems) {
            self.showResetCreditsPanel()
        } else {
            self.closeResetCreditsPanel()
        }
    }

    private func showResetCreditsPanel() {
        guard self.isResetCreditsPanelPresented,
              RateLimitResetCreditPresentation.canExpand(self.resetCreditItems),
              let anchorView = self.resetCreditsAnchorView,
              let window = anchorView.window else { return }

        let items = self.resetCreditItems
        let frameInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorFrame = window.convertToScreen(frameInWindow)
        let panelSize = CGSize(
            width: ResetCreditsPanelView.panelWidth,
            height: ResetCreditsPanelView.panelHeight(itemCount: items.count)
        )
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorFrame) } ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let spacing: CGFloat = 12
        let margin: CGFloat = 8

        var originX = anchorFrame.maxX + spacing
        if originX + panelSize.width > visibleFrame.maxX - margin {
            originX = anchorFrame.minX - spacing - panelSize.width
        }
        originX = min(max(originX, visibleFrame.minX + margin), visibleFrame.maxX - panelSize.width - margin)

        var originY = anchorFrame.maxY - panelSize.height
        originY = min(max(originY, visibleFrame.minY + margin), visibleFrame.maxY - panelSize.height - margin)

        DetachedWindowPresenter.shared.showHoverPanel(
            id: self.resetCreditsPanelID,
            size: panelSize,
            origin: CGPoint(x: originX, y: originY)
        ) {
            ResetCreditsPanelView(
                items: items,
                now: self.now,
                onUse: { item in
                    self.beginResetCreditConfirmation(item)
                }
            )
            .onHover { hovering in
                self.setResetCreditsPanelHover(hovering)
            }
        }
    }

    private func activateAccount(
        _ account: TokenAccount,
        trigger: OpenAIManualActivationTrigger = .primaryTap
    ) async {
        guard !isAutomatic else { return }
        do {
            let result = try await OpenAIManualActivationExecutor.execute(
                targetAccountID: account.accountId,
                targetMode: .switchAccount,
                configuredBehavior: self.store.config.openAI.manualActivationBehavior,
                trigger: trigger
            ) {
                try self.store.activate(
                    account,
                    reason: .manual,
                    automatic: false,
                    forced: false,
                    protectedByManualGrace: false
                )
            } launchNewInstance: {
                try self.store.activate(
                    account,
                    reason: .manual,
                    automatic: false,
                    forced: false,
                    protectedByManualGrace: false
                )
            }

            self.switchFeedback = store.pendingDesktopRoute == nil && !store.legacyPoolActive ? OpenAIAccountPresentation.manualSwitchBanner(
                result: result, targetAccount: account, preferences: preferences
            ) : nil
            self.refreshRunningThreadAttribution()
            self.clearError()
            Task { @MainActor in
                OpenAIUsagePollingService.shared.refreshNow()
            }
        } catch {
            self.reportSwitchFailure(error)
        }
    }

    private func activateCompatibleProvider(providerID: String, accountID: String) async {
        guard !isAutomatic else { return }
        guard self.reviewLegacyProviderCompatibility(providerID: providerID) else { return }
        let previousActiveProviderID = self.store.config.active.providerId
        let previousActiveAccountID = self.store.config.active.accountId

        do {
            try await CompatibleProviderUseExecutor.execute(
                configuredBehavior: self.store.config.openAI.manualActivationBehavior
            ) {
                try self.store.activateCustomProvider(
                    providerID: providerID,
                    accountID: accountID
                )
            } restorePreviousSelection: {
                try self.store.restoreActiveSelection(
                    activeProviderID: previousActiveProviderID,
                    activeAccountID: previousActiveAccountID
                )
            } launchNewInstance: {
                try self.store.activateCustomProvider(
                    providerID: providerID,
                    accountID: accountID
                )
            }

            self.switchFeedback = nil
            self.clearError()
        } catch {
            self.reportSwitchFailure(error)
        }
    }

    private func activateOpenRouterProvider(accountID: String) async {
        guard !isAutomatic else { return }
        let previousActiveProviderID = self.store.config.active.providerId
        let previousActiveAccountID = self.store.config.active.accountId

        do {
            try await CompatibleProviderUseExecutor.execute(
                configuredBehavior: self.store.config.openAI.manualActivationBehavior
            ) {
                try self.store.activateOpenRouterProvider(accountID: accountID)
            } restorePreviousSelection: {
                try self.store.restoreActiveSelection(
                    activeProviderID: previousActiveProviderID,
                    activeAccountID: previousActiveAccountID
                )
            } launchNewInstance: {
                try self.store.activateOpenRouterProvider(accountID: accountID)
            }

            self.switchFeedback = nil
            self.clearError()
        } catch {
            self.reportSwitchFailure(error)
        }
    }

    private func selectOpenRouterModel(_ modelID: String) async {
        guard !isAutomatic else { return }
        do {
            try self.store.updateOpenRouterSelectedModel(modelID)
            if let provider = self.store.openRouterProvider,
               self.store.resolvedRoute?.targetProvider.id != provider.id,
               let accountID = provider.activeAccountId {
                await self.activateOpenRouterProvider(accountID: accountID)
                return
            }
            self.clearError()
        } catch {
            self.reportSwitchFailure(error)
        }
    }

    private func updateSelectedRouteModel(_ modelID: String) async {
        do {
            try self.store.updateRouteModel(modelID)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func updateSelectedReasoningEffort(_ effort: String) async {
        do {
            try self.store.updateReasoningEffort(effort)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func updateSelectedServiceTier(_ serviceTier: String) async {
        do {
            try self.store.updateServiceTier(serviceTier)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func updateSelectedContextWindow(_ contextWindow: Int?, for modelID: String) async {
        do {
            try self.store.updateModelContextWindow(contextWindow, for: modelID)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private var isAutomatic: Bool {
        store.isOfficialPoolSelected && store.resolvedRoute?.routesOpenAITargetThroughGateway == true
    }

    private func requestFailure(_ site: String, _ account: String) -> String? {
        let key = CodexBarHybridTargetSelection(providerId: site, accountId: account)
        guard let failure = observedFailures[key], failure.expires > Date() else { return nil }
        return (L.zh ? "请求异常 · HTTP " : "Request failed · HTTP ") + String(failure.status)
    }

    private var recentPoolID: String? {
        store.aggregateRoutedAccountID ?? savedPoolAccountID
    }

    private var poolRouteSummary: some View {
        let active = store.accounts.filter { gatewayTraffic.active.contains($0.accountId) }
        let recent = store.accounts.first { $0.accountId == recentPoolID }
        let label: String
        let accounts: [TokenAccount]
        if !active.isEmpty {
            label = L.zh ? "任务执行中" : "Running tasks"
            accounts = active
        } else if let recent {
            label = L.zh ? "最近使用" : "Last used"
            accounts = [recent]
        } else {
            label = L.zh ? "等待首次请求" : "Waiting for first request"
            accounts = []
        }
        let names = accounts.map { accountIdentity($0) }.joined(separator: L.zh ? "、" : ", ")
        let summary = names.isEmpty ? label : label + " · " + names
        return Text(summary)
            .font(MenuSurface.font(size: 11, weight: .medium))
            .foregroundStyle(active.isEmpty ? Color.secondary : Color.green)
            .fixedSize(horizontal: false, vertical: true)
            .help(L.zh ? "显示正在执行任务的账号，包括执行工具和等待结果的阶段。" : "Includes running tasks while tools execute or wait for results.")
            .accessibilityIdentifier("codexbar.pool.route")
    }

    private func poolStatus(_ account: TokenAccount, traffic: AccountTraffic) -> PoolAccountStatus {
        let id = account.accountId
        let prefs = store.config.openAI
        let reason: String?
        if account.quotaExhausted || gatewayTraffic.exhausted.contains(id) {
            reason = L.zh ? "额度已耗尽" : "Quota exhausted"
        } else if case .warning(let message) = traffic {
            reason = message
        } else if prefs.reserveActiveAccountQuota, account.isActive || prefs.reservedPoolAccountIDs.contains(id),
                  account.hasReachedPrimaryReserve(reservePercent: prefs.reserveActiveAccountQuotaPercent) {
            reason = L.zh ? "已达到额度预留线" : "Quota reserve reached"
        } else {
            reason = nil
        }
        return PoolAccountStatus(inUse: gatewayTraffic.active.contains(id), unavailableReason: reason)
    }

    private func officialTraffic(_ account: TokenAccount) -> AccountTraffic {
        let id = account.accountId
        let route = store.resolvedRoute
        let official = route?.targetProvider.kind == .openAIOAuth
        let selected = isAutomatic
            ? (gatewayTraffic.active.isEmpty ? store.aggregateRoutedAccountID == id : gatewayTraffic.active.contains(id))
            : official && route?.targetAccount.id == id
        let provider = store.config.oauthProvider()
        let current = store.pendingTargetChange.map { $0.providerID == provider?.id && $0.accountID == id } ?? selected
        let model = provider?.accounts.first(where: { $0.id == id })?.selectedModelID
            ?? provider?.defaultModel ?? store.config.global.defaultModel
        var failure = requestFailure(provider?.id ?? "", id)
        if gatewayTraffic.blocked.contains(id) {
            failure = L.zh ? "请求受限，等待额度恢复" : "Rate limited"
        } else if !isAutomatic, let code = gatewayTraffic.failures[id] {
            failure = (L.zh ? "请求异常 · HTTP " : "Request failed · HTTP ") + String(code)
        }
        return .official(account, current: current, reserve: ReserveModelPolicy.isReserve(model), failure: failure)
    }

    private func relayTraffic(_ site: CodexBarProvider, _ account: CodexBarProviderAccount) -> AccountTraffic {
        if site.kind == .openRouter && site.openRouterEffectiveModelID == nil {
            return .warning(L.requestTargetMissingModel)
        }
        if account.apiKey?.isEmpty != false { return .warning(L.zh ? "缺少 API Key" : "Missing API key") }
        if let failure = requestFailure(site.id, account.id) { return .warning(failure) }
        if let old = store.pendingTargetChange {
            return old.providerID == site.id && old.accountID == account.id ? .current : .idle
        }
        guard let route = store.resolvedRoute, route.targetProvider.id == site.id,
              route.targetAccount.id == account.id else { return .idle }
        return .current
    }

    @MainActor
    private func observeAccountTraffic() async {
        routeCounts = RouteObservation()
        indicator.refresh(store)
        savedPoolAccountID = isAutomatic && store.aggregateRoutedAccountID == nil ? store.lastKnownPoolAccountID() : nil
        guard let route = store.resolvedRoute else { return }
        let start = store.routeChangedAt
        let key = CodexBarHybridTargetSelection(providerId: route.targetProvider.id, accountId: route.targetAccount.id)
        let direct: URL
        let bridge: URL
        if route.targetProvider.kind == .openAIOAuth {
            direct = OpenAIAccountGatewayConfiguration.upstreamResponsesURL.deletingLastPathComponent()
            bridge = direct
        } else {
            guard let relay = try? LegacyThreadRoute(route), let local = URL(string: relay.localURL) else { return }
            direct = relay.destination
            bridge = local
        }
        let pending = store.pendingTargetChange
        let previousURL: URL? = pending.map { snapshot in
            let provider = store.config.provider(id: snapshot.providerID)
            if provider?.kind == .openAIOAuth { return OpenAIAccountGatewayConfiguration.upstreamResponsesURL.deletingLastPathComponent() }
            if provider?.kind == .openRouter { return URL(string: OpenRouterGatewayConfiguration.baseURLString) ?? direct }
            if provider?.usesChatCompletionsGateway == true { return URL(string: ChatCompletionsGatewayConfiguration.baseURLString) ?? direct }
            return provider?.baseURL.flatMap { URL(string: $0) } ?? direct
        }
        while !Task.isCancelled && isPanelVisible {
            store.refreshDesktopRoute()
            guard store.routeChangedAt == start else { return }
            if observedFailures.values.contains(where: { $0.expires <= Date() }) {
                observedFailures = observedFailures.filter { $0.value.expires > Date() }
            }
            indicator.refresh(store)
            store.verifySavedRoute()
            let db = CodexPaths.logsSQLiteURL
            let since = max(start, Date().addingTimeInterval(-300))
            let sample = await Task.detached(priority: .utility) {
                RouteObservation.readSample(dbURL: db, since: since, direct: direct, bridge: bridge, previous: previousURL)
            }.value
            guard !Task.isCancelled, store.routeChangedAt == start else { return }
            store.refreshDesktopRoute()
            guard store.routeChangedAt == start else { return }
            routeCounts = sample.counts
            if pending == nil, !route.routesOpenAITargetThroughGateway, !store.routeFileMismatch, let code = sample.latestStatus {
                if code >= 400 {
                    observedFailures[key] = (code, sample.timestamp.addingTimeInterval(300))
                } else if (200..<300).contains(code) {
                    observedFailures[key] = nil
                }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func clearStaleAggregateStickyIfNeeded() {
        let snapshot = self.openAIRuntimeRouteSnapshot
        guard self.store.clearStaleAggregateSticky(using: snapshot) else { return }
        self.clearError()
        self.refreshRunningThreadAttribution()
    }

    private func activeProviderSummaryTitle(
        activeProvider: CodexBarProvider,
        activeAccount: CodexBarProviderAccount
    ) -> String {
        if activeProvider.kind == .openAIOAuth &&
            self.store.config.openAI.accountUsageMode == .aggregateGateway {
            let routedAccount = self.store.aggregateRoutedAccount ??
                activeAccount.asTokenAccount(isActive: false)
            return OpenAIAccountPresentation.aggregateSummaryTitle(
                providerLabel: activeProvider.label,
                routedAccount: routedAccount,
                usageDisplayMode: self.store.config.openAI.usageDisplayMode
            )
        }
        return "\(activeProvider.label) · \(activeAccount.label)"
    }

    private func deleteCompatibleAccount(providerID: String, accountID: String) {
        do {
            try store.removeCustomProviderAccount(providerID: providerID, accountID: accountID)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func deleteProvider(providerID: String) {
        do {
            try store.removeCustomProvider(providerID: providerID)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func deleteOpenRouterAccount(accountID: String) {
        do {
            try store.removeOpenRouterProviderAccount(accountID: accountID)
            self.clearError()
        } catch {
            self.setGenericError(error.localizedDescription)
        }
    }

    private func startOAuthLogin() {
        self.requestCloseStatusItemMenu()
        OpenAILoginCoordinator.shared.start()
    }

    private func openSettingsWindow() {
        self.requestCloseStatusItemMenu()
        CodexBarSettingsWindowPresenter.open(
            store: self.store
        )
    }

    private func openAddProviderWindow(defaultPreset: AddProviderPreset = .preset) {
        self.requestCloseStatusItemMenu()
        DetachedWindowPresenter.shared.show(
            id: "add-provider",
            title: "Add Provider",
            size: CGSize(width: 520, height: 620)
        ) {
            AddProviderSheet(store: store, defaultPreset: defaultPreset) { result in
                guard self.confirmDeepSeekCompatibility(presetID: result.presetID, baseURL: result.baseURL) else { return }
                do {
                    if let openRouterSelection = result.openRouterSelection {
                        try store.addOpenRouterProvider(
                            apiKey: openRouterSelection.apiKey,
                            selectedModelID: openRouterSelection.selectedModelID,
                            pinnedModelIDs: openRouterSelection.pinnedModelIDs,
                            cachedModelCatalog: openRouterSelection.cachedModelCatalog,
                            fetchedAt: openRouterSelection.fetchedAt
                        )
                    } else {
                        try store.addCompatibleProvider(
                            label: result.label,
                            baseURL: result.baseURL,
                            accountLabel: result.accountLabel,
                            apiKey: result.apiKey,
                            wireAPI: result.wireAPI,
                            presetID: result.presetID,
                            model: result.model,
                            modelCatalog: result.modelCatalog
                        )
                    }
                    self.clearError()
                    DetachedWindowPresenter.shared.close(id: "add-provider")
                    self.showProviderCompatibilityNoticeIfNeeded(wireAPI: result.wireAPI)
                } catch {
                    self.setGenericError(error.localizedDescription)
                }
            } onCancel: {
                DetachedWindowPresenter.shared.close(id: "add-provider")
            }
        }
    }

    private func openProviderEditor(_ provider: CodexBarProvider, account: CodexBarProviderAccount? = nil) {
        requestCloseStatusItemMenu()
        let id = "edit-provider-\(provider.id)-\(account?.id ?? "site")"
        let title = account == nil ? (L.zh ? "编辑中转站" : "Edit provider") : (L.zh ? "编辑账号" : "Edit account")
        DetachedWindowPresenter.shared.show(
            id: id, title: title, size: CGSize(width: 460, height: account == nil ? 430 : 270)
        ) {
            ProviderEditor(provider: provider, account: account) { name, address, wire, model, key in
                if let account {
                    try store.editProviderAccount(provider, accountID: account.id, label: name, replacementKey: key)
                } else {
                    guard confirmDeepSeekCompatibility(presetID: provider.presetID, baseURL: address) else { return }
                    try store.editProvider(provider, label: name, baseURL: address, wireAPI: wire, model: model)
                }
                clearError()
                DetachedWindowPresenter.shared.close(id: id)
                if account == nil && wire != provider.wireAPI { showProviderCompatibilityNoticeIfNeeded(wireAPI: wire) }
            } onCancel: {
                DetachedWindowPresenter.shared.close(id: id)
            }
        }
    }

    private func openAddProviderAccountWindow(provider: CodexBarProvider) {
        self.requestCloseStatusItemMenu()
        DetachedWindowPresenter.shared.show(
            id: "add-provider-account-\(provider.id)",
            title: "Add Account",
            size: CGSize(width: 400, height: 220)
        ) {
            AddProviderAccountSheet(provider: provider) { label, apiKey in
                guard self.confirmDeepSeekCompatibility(presetID: provider.presetID, baseURL: provider.baseURL ?? "") else { return }
                do {
                    try store.addCustomProviderAccount(providerID: provider.id, label: label, apiKey: apiKey)
                    self.clearError()
                    DetachedWindowPresenter.shared.close(id: "add-provider-account-\(provider.id)")
                    self.showProviderCompatibilityNoticeIfNeeded(wireAPI: provider.wireAPI)
                } catch {
                    self.setGenericError(error.localizedDescription)
                }
            } onCancel: {
                DetachedWindowPresenter.shared.close(id: "add-provider-account-\(provider.id)")
            }
        }
    }

    private func confirmDeepSeekCompatibility(presetID: String?, baseURL: String) -> Bool {
        guard CodexBarProviderCompatibility.isDeepSeek(presetID: presetID, baseURL: baseURL) else { return true }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L.providerDeepSeekCompatibilityTitle
        alert.informativeText = L.providerDeepSeekCompatibilityMessage
        alert.addButton(withTitle: L.providerSaveWithLimitations)
        alert.addButton(withTitle: L.providerReturnToEdit)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func reviewLegacyProviderCompatibility(providerID: String) -> Bool {
        guard let provider = self.store.customProviders.first(where: { $0.id == providerID }) else { return false }
        guard provider.usesChatCompletionsGateway else { return true }
        self.requestCloseStatusItemMenu()
        let alert = NSAlert()
        alert.alertStyle = .informational
        if let migration = CodexBarProviderResponsesMigration.proposal(for: provider) {
            alert.messageText = L.providerMigrationTitle
            alert.informativeText = L.providerMigrationMessage(
                provider.label, provider.baseURL ?? "", migration.baseURL,
                provider.compatibleEffectiveModelID ?? "—", migration.modelID
            )
            if CodexBarProviderCompatibility.isDeepSeek(presetID: provider.presetID, baseURL: provider.baseURL ?? "") {
                alert.informativeText += "\n\n" + L.providerDeepSeekCompatibilityMessage
            }
            alert.addButton(withTitle: L.providerMigrateToResponses)
            alert.addButton(withTitle: L.providerKeepCurrentConfiguration)
            alert.addButton(withTitle: L.cancel)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                do {
                    try self.store.migrateProviderToResponses(providerID: providerID)
                    self.clearError()
                    return true
                } catch {
                    self.setGenericError(error.localizedDescription)
                    return false
                }
            case .alertSecondButtonReturn:
                return true
            default:
                return false
            }
        }
        alert.messageText = L.providerChatModeTitle
        alert.informativeText = L.providerChatCompatibilityMessage + "\n\n" + L.providerLegacyNoticeMessage
        alert.addButton(withTitle: L.providerKeepCurrentConfiguration)
        alert.addButton(withTitle: L.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showLegacyProviderNoticeIfNeeded() {
        let noticeKey = "codexbar.legacyChatProviderNotice.v1"
        guard self.store.customProviders.contains(where: { $0.usesChatCompletionsGateway }),
              UserDefaults.standard.bool(forKey: noticeKey) == false else { return }
        UserDefaults.standard.set(true, forKey: noticeKey)
        DispatchQueue.main.async {
            self.requestCloseStatusItemMenu()
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = L.providerLegacyNoticeTitle
            alert.informativeText = L.providerLegacyNoticeMessage
            alert.addButton(withTitle: L.providerChatCompatibilityDismiss)
            alert.runModal()
        }
    }

    private func showProviderCompatibilityNoticeIfNeeded(wireAPI: CodexBarWireAPI) {
        guard wireAPI == .chat else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L.providerChatCompatibilityTitle
        alert.informativeText = L.providerChatCompatibilityMessage
        alert.addButton(withTitle: L.providerChatCompatibilityDismiss)
        alert.runModal()
    }

    private func openAddOpenRouterAccountWindow(provider: CodexBarProvider) {
        self.requestCloseStatusItemMenu()
        DetachedWindowPresenter.shared.show(
            id: "add-openrouter-account",
            title: "Add OpenRouter Account",
            size: CGSize(width: 520, height: 620)
        ) {
            AddOpenRouterAccountSheet(provider: provider, store: store) { selection in
                do {
                    try store.addOpenRouterProviderAccount(
                        apiKey: selection.apiKey,
                        selectedModelID: selection.selectedModelID,
                        pinnedModelIDs: selection.pinnedModelIDs,
                        cachedModelCatalog: selection.cachedModelCatalog,
                        fetchedAt: selection.fetchedAt
                    )
                    self.clearError()
                    DetachedWindowPresenter.shared.close(id: "add-openrouter-account")
                } catch {
                    self.setGenericError(error.localizedDescription)
                }
            } onCancel: {
                DetachedWindowPresenter.shared.close(id: "add-openrouter-account")
            }
        }
    }

    private func openEditOpenRouterWindow(provider: CodexBarProvider) {
        self.requestCloseStatusItemMenu()
        DetachedWindowPresenter.shared.show(
            id: "edit-openrouter-model",
            title: "OpenRouter Models",
            size: CGSize(width: 480, height: 460)
        ) {
            EditOpenRouterModelSheet(
                provider: provider,
                store: store
            ) { message in
                self.setGenericError(message)
            } onClose: {
                DetachedWindowPresenter.shared.close(id: "edit-openrouter-model")
            }
        }
    }

    private func handleMenuPresentationOpened() {
        store.refreshDesktopRoute()
        store.verifySavedRoute()
        indicator.start(store)
        isPanelVisible = true
        countdownTimerConnection?.cancel()
        countdownTimerConnection = countdownTimer.connect()
        runningThreadTimerConnection?.cancel()
        runningThreadTimerConnection = runningThreadTimer.connect()
        store.markActiveAccount()
        isProvidersExpanded = true
        refreshRunningThreadAttribution()
        triggerRefreshOnOpenIfNeeded()
    }

    private func handleMenuPresentationClosed() {
        indicator.stop()
        isPanelVisible = false
        switchFeedback = nil
        runningThreadRefreshController.reset()
        countdownTimerConnection?.cancel()
        countdownTimerConnection = nil
        runningThreadTimerConnection?.cancel()
        runningThreadTimerConnection = nil
        openRefreshGate.resetForClose()
        pendingResetCreditsHide?.cancel()
        pendingResetCreditsHide = nil
        pendingCopiedOpenAIAccountGroupEmailHide?.cancel()
        pendingCopiedOpenAIAccountGroupEmailHide = nil
        copiedOpenAIAccountGroupEmail = nil
        isResetCreditsPanelPresented = false
        isResetCreditsHovered = false
        isResetCreditsPanelHovered = false
        isResetCreditsPanelPinned = false
        pendingResetCredit = nil
        isConsumingResetCredit = false
        self.clearAlignQuotaFeedback()
        DetachedWindowPresenter.shared.close(id: resetCreditsPanelID)
    }

    private func triggerRefreshOnOpenIfNeeded() {
        self.store.reloadCodexServiceTierCatalog()
        guard openRefreshGate.shouldTriggerRefresh(isRefreshing: isRefreshing) else { return }
        Task { await refresh(origin: .menuOpen, force: false, announceResult: false) }
    }

    private func refresh(
        origin: MenuBarRefreshOrigin,
        force: Bool = true,
        announceResult: Bool = false
    ) async {
        guard force || store.hasStaleOAuthUsageSnapshot(maxAge: preferences.quotaRefreshIntervalSeconds) else { return }
        guard store.beginAllUsageRefresh() else { return }
        isRefreshing = true
        defer {
            store.endAllUsageRefresh()
            isRefreshing = false
        }
        let outcomes = await WhamService.shared.refreshAll(store: store)
        store.load()
        now = Date()
        refreshRunningThreadAttribution()
        self.applyRefreshFeedback(
            announceResult: announceResult,
            message: self.refreshFailureMessage(from: outcomes)
        )
    }

    private func consumeResetCredit(_ item: RateLimitResetCreditItem) async {
        guard let account = self.store.oauthAccount(accountID: item.accountId) else {
            self.pendingResetCredit = nil
            return
        }

        self.isConsumingResetCredit = true
        defer { self.isConsumingResetCredit = false }

        do {
            let result = try await WhamService.shared.consumeResetCredit(
                account: account,
                creditId: item.creditId
            )
            switch result.code {
            case .reset:
                self.pendingResetCredit = nil
                self.setNotice(L.resetCreditUsed(result.windowsReset))
                // 用卡成功后必须刷新该账号额度；这次刷新哪怕失败/被跳过也要有可见反馈，
                // 不能静默。announceResult: true 会把刷新失败展示出来。
                await self.refreshAccount(account, announceResult: true)
            case .alreadyRedeemed:
                self.pendingResetCredit = nil
                self.setNotice(L.resetCreditAlreadyRedeemed)
                await self.refreshAccount(account, announceResult: true)
            case .nothingToReset:
                self.setGenericError(L.resetCreditNothingToReset)
            case .noCredit:
                self.pendingResetCredit = nil
                await self.refreshAccount(account, announceResult: false)
                self.setGenericError(L.resetCreditNoCredit)
            case .unknown:
                self.setGenericError(L.resetCreditConsumeFailed)
            }
        } catch {
            self.setGenericError(L.resetCreditConsumeFailed)
        }
    }

    private func refreshAccount(_ account: TokenAccount, announceResult: Bool) async {
        refreshingAccounts.insert(account.id)
        defer { refreshingAccounts.remove(account.id) }

        let outcome = await self.refreshOneRetryingIfSkipped(account)
        store.load()
        now = Date()
        refreshRunningThreadAttribution()
        self.applyRefreshFeedback(
            announceResult: announceResult,
            message: self.refreshFailureMessage(for: account, outcome: outcome)
        )
    }

    /// 同一账号同一时间只允许一次刷新在跑；如果这次请求撞上了别的刷新（比如打开菜单触发的
    /// 全量刷新还没跑完），`refreshOne` 会直接返回 `.skipped`，什么都不做。
    /// 对于用户主动触发的刷新（点刷新按钮、用完重置卡后自动刷新），不能就此放弃——
    /// 短暂等一下、等占用释放后再补一次真正的刷新，避免界面看起来“没反应”。
    private func refreshOneRetryingIfSkipped(
        _ account: TokenAccount,
        maxAttempts: Int = 5,
        retryDelayNanoseconds: UInt64 = 500_000_000
    ) async -> WhamRefreshOutcome {
        var attempt = 0
        while true {
            let currentAccount = self.store.oauthAccount(accountID: account.accountId) ?? account
            let outcome = await WhamService.shared.refreshOne(account: currentAccount, store: store)
            guard outcome == .skipped else { return outcome }
            attempt += 1
            guard attempt < maxAttempts else { return outcome }
            try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
        }
    }

    private func alignQuotaWindows() async {
        guard self.store.config.openAI.showsQuotaWindowStart,
              self.isAligningQuota == false else { return }
        self.isAligningQuota = true
        self.clearAlignQuotaFeedback()
        defer { self.isAligningQuota = false }

        let report = await OpenAIQuotaAlignmentService.shared.align(
            accounts: self.store.accounts,
            defaultModel: self.store.config.global.defaultModel,
            isEnabled: self.store.config.openAI.showsQuotaWindowStart,
            proxyRouting: OpenAIQuotaAlignmentProxyRouting(config: self.store.config),
            shouldContinue: {
                self.store.config.openAI.showsQuotaWindowStart
            },
            refreshAccount: { account in
                self.refreshingAccounts.insert(account.id)
                defer { self.refreshingAccounts.remove(account.id) }
                let outcome = await self.refreshOneRetryingIfSkipped(account)
                self.store.load()
                self.now = Date()
                guard outcome == .updated else { return nil }
                return self.store.oauthAccount(accountID: account.accountId)
            }
        )
        self.refreshRunningThreadAttribution()

        if report.wasAlreadyRunning || report.wasDisabled {
            return
        }

        if let feedback = OpenAIQuotaAlignmentFeedback.from(report) {
            self.presentAlignQuotaFeedback(feedback)
        }
    }

    private var alignQuotaRowTitle: String {
        if self.isAligningQuota {
            return L.alignQuotaAction
        }
        return self.alignQuotaFeedback?.message ?? L.alignQuotaAction
    }

    private var alignQuotaRowColor: Color {
        if self.isAligningQuota {
            return .secondary
        }
        if self.alignQuotaFeedback?.isError == true {
            return .orange
        }
        if self.alignQuotaFeedback?.isSuccess == true {
            return .green
        }
        return .secondary
    }

    private func presentAlignQuotaFeedback(_ feedback: OpenAIQuotaAlignmentFeedback) {
        self.alignQuotaFeedbackClearTask?.cancel()
        self.alignQuotaFeedback = feedback
        self.alignQuotaFeedbackClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard Task.isCancelled == false else { return }
            self.alignQuotaFeedback = nil
        }
    }

    private func clearAlignQuotaFeedback() {
        self.alignQuotaFeedbackClearTask?.cancel()
        self.alignQuotaFeedbackClearTask = nil
        self.alignQuotaFeedback = nil
    }

    private func reauthAccount(_: TokenAccount) {
        self.startOAuthLogin()
    }

    private func requestCloseStatusItemMenu() {
        NotificationCenter.default.post(name: .codexbarRequestCloseStatusItemMenu, object: nil)
    }

    private func refreshFailureMessage(from outcomes: [WhamRefreshOutcome]) -> String? {
        let failures = outcomes.compactMap(\.errorMessage)
        guard failures.isEmpty == false else { return nil }
        if outcomes.contains(.updated) || outcomes.contains(.skipped) {
            return failures.first
        }
        return failures.first ?? "Refresh failed."
    }

    private func refreshFailureMessage(for account: TokenAccount, outcome: WhamRefreshOutcome) -> String? {
        guard let message = outcome.errorMessage else { return nil }
        let label = self.accountIdentity(account)
        return "\(label): \(message)"
    }

    private func clearError() {
        self.errorBanner = nil
    }

    private func setGenericError(_ message: String?) {
        guard let message else {
            self.clearError()
            return
        }
        self.errorBanner = MenuBarErrorBannerState(message: message, source: .generic)
    }

    private func setNotice(_ message: String?) {
        guard let message else {
            self.clearError()
            return
        }
        self.errorBanner = MenuBarErrorBannerState(message: message, source: .notice)
    }

    private func applyRefreshFeedback(announceResult: Bool, message: String?) {
        self.errorBanner = MenuBarRefreshErrorResolver.nextBanner(
            current: self.errorBanner,
            announceResult: announceResult,
            refreshMessage: message
        )
    }

    private func refreshRunningThreadAttribution() {
        let now = Date()
        let service = self.runningThreadAttributionService

        self.runningThreadRefreshController.requestRefresh(now: now) { refreshDate in
            service.load(now: refreshDate)
        } apply: { attribution in
            if self.runningThreadAttribution != attribution {
                self.now = Date()
                self.runningThreadAttribution = attribution
            }
        }
    }
}

private enum AddProviderPreset: String, CaseIterable, Identifiable {
    case preset
    case custom

    var id: String { self.rawValue }

    var title: String {
        switch self {
        case .preset:
            return L.addProviderPresetTab
        case .custom:
            return "Custom"
        }
    }
}

private struct AddProviderResult {
    let preset: AddProviderPreset
    let label: String
    let baseURL: String
    let accountLabel: String
    let apiKey: String
    let wireAPI: CodexBarWireAPI
    let presetID: String?
    let model: String?
    let modelCatalog: [CodexBarOpenRouterModel]
    let openRouterSelection: OpenRouterSelectionPayload?
}

private struct OpenRouterSelectionPayload: Equatable {
    let apiKey: String
    let selectedModelID: String
    let pinnedModelIDs: [String]
    let cachedModelCatalog: [CodexBarOpenRouterModel]
    let fetchedAt: Date?
}

private func normalizedOpenRouterModelID(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func orderedPinnedOpenRouterModelIDs(
    selectedModelIDs: Set<String>,
    cachedModels: [CodexBarOpenRouterModel],
    manualModelID: String
) -> [String] {
    let normalizedManualModelID = normalizedOpenRouterModelID(manualModelID)
    let orderedFromCatalog = cachedModels.map(\.id).filter { selectedModelIDs.contains($0) }
    let remaining = selectedModelIDs.subtracting(orderedFromCatalog).sorted()
    var ordered = orderedFromCatalog + remaining
    if let normalizedManualModelID,
       ordered.contains(normalizedManualModelID) == false {
        ordered.append(normalizedManualModelID)
    }
    return ordered
}

private func makeOpenRouterSelectionPayload(
    apiKey: String,
    selectedModelIDs: Set<String>,
    manualModelID: String,
    cachedModels: [CodexBarOpenRouterModel],
    fetchedAt: Date?
) -> OpenRouterSelectionPayload? {
    guard let normalizedAPIKey = normalizedOpenRouterModelID(apiKey) else {
        return nil
    }

    let orderedPinnedModelIDs = orderedPinnedOpenRouterModelIDs(
        selectedModelIDs: selectedModelIDs,
        cachedModels: cachedModels,
        manualModelID: manualModelID
    )
    guard let selectedModelID = normalizedOpenRouterModelID(manualModelID) ?? orderedPinnedModelIDs.first else {
        return nil
    }

    return OpenRouterSelectionPayload(
        apiKey: normalizedAPIKey,
        selectedModelID: selectedModelID,
        pinnedModelIDs: orderedPinnedModelIDs,
        cachedModelCatalog: cachedModels,
        fetchedAt: fetchedAt
    )
}

private struct OpenRouterModelPickerSection: View {
    @ObservedObject var store: TokenStore
    @Binding var apiKey: String
    @Binding var selectedModelIDs: Set<String>
    @Binding var manualModelID: String
    @Binding var cachedModels: [CodexBarOpenRouterModel]
    @Binding var fetchedAt: Date?

    let refreshAction: (String) async throws -> OpenRouterModelCatalogSnapshot
    let helperText: String

    @State private var searchText = ""
    @State private var isRefreshing = false
    @State private var note: String?

    private var filteredModels: [CodexBarOpenRouterModel] {
        let trimmedSearch = self.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedSearch.isEmpty == false else { return self.cachedModels }
        return self.cachedModels.filter { model in
            model.id.localizedCaseInsensitiveContains(trimmedSearch) ||
                model.name.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var statusText: String {
        if let fetchedAt {
            return "\(cachedModels.count) cached models · updated \(fetchedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        if cachedModels.isEmpty == false {
            return "\(cachedModels.count) cached models"
        }
        return "No cached models yet"
    }

    private var selectedCountText: String {
        "\(self.selectedModelIDs.count) selected"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(self.statusText)
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)

                Spacer()

                Button(isRefreshing ? "Refreshing..." : "Refresh Models") {
                    Task {
                        await self.refreshModels()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRefreshing || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if cachedModels.isEmpty == false {
                HStack(spacing: 8) {
                    TextField("Search Models", text: $searchText)
                    Text(self.selectedCountText)
                        .font(MenuSurface.font(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }

                List {
                    ForEach(self.filteredModels) { model in
                        Toggle(isOn: self.bindingForModel(model.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.name)
                                    .font(MenuSurface.font(size: 11, weight: .medium))
                                    .foregroundColor(.primary)
                                Text(model.id)
                                    .font(MenuSurface.font(size: 9))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.vertical, 2)
                        }
                        .toggleStyle(.checkbox)
                    }

                    if self.filteredModels.isEmpty {
                        Text("No models match the current search.")
                            .font(MenuSurface.font(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 220, maxHeight: 260)
            }

            TextField("Manual model ID fallback (optional)", text: $manualModelID)
            Text(helperText)
                .font(MenuSurface.font(size: 10))
                .foregroundColor(.secondary)

            if let note {
                Text(note)
                    .font(MenuSurface.font(size: 10))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func toggleModel(_ modelID: String) {
        if self.selectedModelIDs.contains(modelID) {
            self.selectedModelIDs.remove(modelID)
        } else {
            self.selectedModelIDs.insert(modelID)
        }
    }

    private func bindingForModel(_ modelID: String) -> Binding<Bool> {
        Binding(
            get: { self.selectedModelIDs.contains(modelID) },
            set: { isSelected in
                if isSelected {
                    self.selectedModelIDs.insert(modelID)
                } else {
                    self.selectedModelIDs.remove(modelID)
                }
            }
        )
    }

    private func refreshModels() async {
        self.isRefreshing = true
        self.note = nil
        defer {
            self.isRefreshing = false
        }

        do {
            let snapshot = try await self.refreshAction(self.apiKey)
            self.cachedModels = snapshot.models
            self.fetchedAt = snapshot.fetchedAt
            self.note = "Refreshed \(snapshot.models.count) models. Checked models will be available directly after saving."
        } catch {
            self.note = "Refresh failed. Keeping the current selection and cached models."
        }
    }
}

private struct AddProviderSheet: View {
    @ObservedObject var store: TokenStore

    @State private var preset: AddProviderPreset
    @State private var label = ""
    @State private var baseURL = ""
    @State private var accountLabel = ""
    @State private var apiKey = ""
    @State private var customWireAPI: CodexBarWireAPI = .responses
    @State private var customModel = ""
    @State private var selectedPresetID: String
    @State private var presetModelID = ""
    @State private var openRouterSelectedModelIDs: Set<String>
    @State private var openRouterManualModelID: String
    @State private var openRouterCachedModels: [CodexBarOpenRouterModel]
    @State private var openRouterFetchedAt: Date?

    let onSave: (AddProviderResult) -> Void
    let onCancel: () -> Void

    init(
        store: TokenStore,
        defaultPreset: AddProviderPreset = .preset,
        onSave: @escaping (AddProviderResult) -> Void,
        onCancel: @escaping () -> Void
    ) {
        let existingProvider = store.openRouterProvider
        self._preset = State(initialValue: defaultPreset)
        self.store = store
        self.onSave = onSave
        self.onCancel = onCancel
        let firstPreset = CodexBarProviderPresetCatalog.all.first
        self._selectedPresetID = State(initialValue: firstPreset?.id ?? "")
        self._presetModelID = State(initialValue: firstPreset?.defaultModelID ?? "")
        self._openRouterSelectedModelIDs = State(initialValue: Set(existingProvider?.pinnedModelIDs ?? []))
        self._openRouterManualModelID = State(initialValue: existingProvider?.openRouterEffectiveModelID ?? "")
        self._openRouterCachedModels = State(initialValue: existingProvider?.cachedModelCatalog ?? [])
        self._openRouterFetchedAt = State(initialValue: existingProvider?.modelCatalogFetchedAt)
    }

    private var selectedPreset: CodexBarProviderPreset? {
        CodexBarProviderPresetCatalog.preset(id: self.selectedPresetID)
    }

    private var selectedPresetIsOpenRouter: Bool {
        self.selectedPreset?.kind == .openRouter
    }

    private var canSave: Bool {
        let trimmedAPIKey = self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedAPIKey.isEmpty == false else { return false }

        switch self.preset {
        case .preset:
            if self.selectedPresetIsOpenRouter {
                return self.openRouterSelectionPayload != nil
            }
            return self.selectedPreset != nil &&
                self.presetModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        case .custom:
            let hasBasics = self.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false &&
                self.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if self.customWireAPI == .chat {
                return hasBasics && self.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            return hasBasics
        }
    }

    private var openRouterSelectionPayload: OpenRouterSelectionPayload? {
        makeOpenRouterSelectionPayload(
            apiKey: self.apiKey,
            selectedModelIDs: self.openRouterSelectedModelIDs,
            manualModelID: self.openRouterManualModelID,
            cachedModels: self.openRouterCachedModels,
            fetchedAt: self.openRouterFetchedAt
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Provider")
                .font(.headline)

            Picker("Preset", selection: $preset) {
                ForEach(AddProviderPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)

            switch preset {
            case .preset:
                presetSection
            case .custom:
                customSection
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save") {
                    onSave(self.makeResult())
                }
                .buttonStyle(.borderedProminent)
                .disabled(canSave == false)
            }
        }
        .padding(16)
        .frame(width: self.preset == .custom ? 380 : 460)
        .onChange(of: selectedPresetID) { _ in
            self.presetModelID = self.selectedPreset?.defaultModelID ?? ""
        }
    }

    @ViewBuilder private var presetSection: some View {
        HStack {
            Text(L.addProviderPresetVendor)
            Spacer()
            RouteSelectionMenu(
                title: self.selectedPreset?.displayName ?? L.addProviderPresetVendor,
                accessibilityLabel: L.addProviderPresetVendor,
                items: CodexBarProviderPresetGroup.allCases.flatMap { group in
                    CodexBarProviderPresetCatalog.all.filter { $0.group == group }.map { preset in
                        RouteSelectionMenuItem(id: preset.id, title: "\(group.title) · \(preset.displayName)", isSelected: self.selectedPresetID == preset.id) {
                            self.selectedPresetID = preset.id
                        }
                    }
                },
                fontSize: 12
            )
            .frame(maxWidth: 270)
        }

        if self.selectedPresetIsOpenRouter {
            OpenRouterModelPickerSection(
                store: self.store,
                apiKey: $apiKey,
                selectedModelIDs: $openRouterSelectedModelIDs,
                manualModelID: $openRouterManualModelID,
                cachedModels: $openRouterCachedModels,
                fetchedAt: $openRouterFetchedAt,
                refreshAction: { apiKey in
                    try await self.store.previewOpenRouterModelCatalog(apiKey: apiKey)
                },
                helperText: "Pick one or more models here. The first checked model becomes the current model by default, and all checked models will appear in the OpenRouter section for direct switching."
            )
        } else {
            HStack(spacing: 8) {
                TextField(L.addProviderModel, text: $presetModelID)
                if let models = selectedPreset?.defaultModels, models.isEmpty == false {
                    RouteSelectionMenu(
                        title: L.addProviderModel,
                        accessibilityLabel: L.addProviderModel,
                        items: models.map { model in
                            RouteSelectionMenuItem(id: model.id, title: model.name, isSelected: self.presetModelID == model.id) {
                                self.presetModelID = model.id
                            }
                        },
                        fontSize: 12
                    )
                    .fixedSize()
                }
            }
        }

        TextField("Account label", text: $accountLabel)
        SecureField("API key", text: $apiKey)

        if let note = selectedPreset?.note {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var customSection: some View {
        TextField("Provider name", text: $label)
        TextField("Base URL", text: $baseURL)
        Picker(L.addProviderWireAPI, selection: $customWireAPI) {
            ForEach(CodexBarWireAPI.allCases) { wire in
                Text(wire.title).tag(wire)
            }
        }
        .pickerStyle(.segmented)
        if customWireAPI == .chat {
            TextField(L.addProviderModel, text: $customModel)
            Text(L.addProviderWireAPIChatHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        TextField("Account label", text: $accountLabel)
        SecureField("API key", text: $apiKey)
    }

    private func makeResult() -> AddProviderResult {
        switch preset {
        case .preset:
            let selected = self.selectedPreset
            if selected?.kind == .openRouter {
                return AddProviderResult(
                    preset: .preset,
                    label: "OpenRouter",
                    baseURL: "",
                    accountLabel: accountLabel,
                    apiKey: apiKey,
                    wireAPI: .responses,
                    presetID: selected?.id,
                    model: nil,
                    modelCatalog: [],
                    openRouterSelection: self.openRouterSelectionPayload
                )
            }
            return AddProviderResult(
                preset: .preset,
                label: selected?.displayName ?? self.selectedPresetID,
                baseURL: selected?.baseURL ?? "",
                accountLabel: accountLabel,
                apiKey: apiKey,
                wireAPI: selected?.wireAPI ?? .chat,
                presetID: selected?.id,
                model: presetModelID,
                modelCatalog: selected?.defaultModels ?? [],
                openRouterSelection: nil
            )
        case .custom:
            return AddProviderResult(
                preset: .custom,
                label: label,
                baseURL: baseURL,
                accountLabel: accountLabel,
                apiKey: apiKey,
                wireAPI: customWireAPI,
                presetID: nil,
                model: customWireAPI == .chat ? customModel : nil,
                modelCatalog: [],
                openRouterSelection: nil
            )
        }
    }
}

private struct ProviderEditor: View {
    let provider: CodexBarProvider
    let account: CodexBarProviderAccount?
    let onSave: (String, String, CodexBarWireAPI, String, String) throws -> Void
    let onCancel: () -> Void
    @State private var name = ""
    @State private var address = ""
    @State private var wire = CodexBarWireAPI.responses
    @State private var model = ""
    @State private var key = ""
    @State private var errorText = ""
    @State private var confirmAddress = false

    private func save() {
        do {
            try onSave(name, address.trimmingCharacters(in: .whitespacesAndNewlines), wire, model, key)
        } catch {
            errorText = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(provider.label).font(.headline).lineLimit(1)
            Form {
                TextField(account == nil ? (L.zh ? "站点名称" : "Provider") : (L.zh ? "账号名称" : "Account"), text: $name)
                if account != nil {
                    SecureField(L.zh ? "新 API Key" : "New API key", text: $key)
                    Text(L.zh ? "留空保留原密钥" : "Leave blank to keep the existing key").font(.caption)
                } else {
                    TextField("Base URL", text: $address)
                    Picker(L.addProviderWireAPI, selection: $wire) {
                        ForEach(CodexBarWireAPI.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    TextField(L.addProviderModel, text: $model)
                    Text(wire == .chat ? L.addProviderWireAPIChatHint :
                         (L.zh ? "模型 ID 可留空，使用默认模型" : "Leave blank for the default model"))
                        .font(.caption)
                }
            }
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button(L.zh ? "取消" : "Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(L.zh ? "保存" : "Save") {
                    if account == nil && address.trimmingCharacters(in: .whitespacesAndNewlines) != provider.baseURL {
                        confirmAddress = true
                    } else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          (account == nil && wire == .chat && model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            name = account?.label ?? provider.label
            address = provider.baseURL ?? ""
            wire = provider.wireAPI
            model = provider.selectedModelID ?? provider.defaultModel ?? ""
        }
        .alert(L.zh ? "确认更换中转站地址？" : "Change provider address?", isPresented: $confirmAddress) {
            Button(L.zh ? "取消" : "Cancel", role: .cancel) {}
            Button(L.zh ? "确认更换" : "Change", action: save)
        } message: {
            Text(L.zh ? "此站全部账号的密钥将用于新地址。请确认地址可信。\n\(address)" :
                 "All account keys on this provider will be used at the new address. Verify it first.\n\(address)")
        }
    }
}

private struct AddProviderAccountSheet: View {
    let provider: CodexBarProvider
    let onSave: (String, String) -> Void
    let onCancel: () -> Void

    @State private var label = ""
    @State private var apiKey = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Account · \(provider.label)")
                .font(.headline)

            TextField("Account label", text: $label)
            SecureField("API key", text: $apiKey)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save") {
                    onSave(label, apiKey)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}

private struct AddOpenRouterAccountSheet: View {
    let provider: CodexBarProvider
    @ObservedObject var store: TokenStore
    let onSave: (OpenRouterSelectionPayload) -> Void
    let onCancel: () -> Void

    @State private var apiKey = ""
    @State private var selectedModelIDs: Set<String>
    @State private var manualModelID: String
    @State private var cachedModels: [CodexBarOpenRouterModel]
    @State private var fetchedAt: Date?

    init(
        provider: CodexBarProvider,
        store: TokenStore,
        onSave: @escaping (OpenRouterSelectionPayload) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.provider = provider
        self.store = store
        self.onSave = onSave
        self.onCancel = onCancel
        self._selectedModelIDs = State(initialValue: Set(provider.pinnedModelIDs))
        self._manualModelID = State(initialValue: provider.openRouterEffectiveModelID ?? "")
        self._cachedModels = State(initialValue: provider.cachedModelCatalog)
        self._fetchedAt = State(initialValue: provider.modelCatalogFetchedAt)
    }

    private var canSave: Bool {
        self.selectionPayload != nil
    }

    private var selectionPayload: OpenRouterSelectionPayload? {
        makeOpenRouterSelectionPayload(
            apiKey: self.apiKey,
            selectedModelIDs: self.selectedModelIDs,
            manualModelID: self.manualModelID,
            cachedModels: self.cachedModels,
            fetchedAt: self.fetchedAt
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Account · \(provider.label)")
                .font(.headline)

            SecureField("API key", text: $apiKey)
            OpenRouterModelPickerSection(
                store: self.store,
                apiKey: $apiKey,
                selectedModelIDs: $selectedModelIDs,
                manualModelID: $manualModelID,
                cachedModels: $cachedModels,
                fetchedAt: $fetchedAt,
                refreshAction: { apiKey in
                    try await self.store.previewOpenRouterModelCatalog(apiKey: apiKey)
                },
                helperText: "Account labels are auto-generated for OpenRouter. Pick the models here; after saving, these checked models will appear directly in the OpenRouter section."
            )

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save") {
                    if let selectionPayload {
                        onSave(selectionPayload)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(canSave == false)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

private struct EditOpenRouterModelSheet: View {
    let provider: CodexBarProvider
    @ObservedObject var store: TokenStore
    let onError: (String?) -> Void
    let onClose: () -> Void

    @State private var manualModelID: String
    @State private var selectedModelIDs: Set<String>
    @State private var cachedModels: [CodexBarOpenRouterModel]
    @State private var fetchedAt: Date?

    init(
        provider: CodexBarProvider,
        store: TokenStore,
        onError: @escaping (String?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.provider = provider
        self.store = store
        self.onError = onError
        self.onClose = onClose
        self._manualModelID = State(initialValue: provider.openRouterEffectiveModelID ?? "")
        self._selectedModelIDs = State(initialValue: Set(provider.pinnedModelIDs))
        self._cachedModels = State(initialValue: provider.cachedModelCatalog)
        self._fetchedAt = State(initialValue: provider.modelCatalogFetchedAt)
    }

    private var canSave: Bool {
        self.selectionPayload != nil
    }

    private var currentProvider: CodexBarProvider {
        self.store.openRouterProvider ?? self.provider
    }

    private var selectionPayload: OpenRouterSelectionPayload? {
        makeOpenRouterSelectionPayload(
            apiKey: self.currentProvider.activeAccount?.apiKey ?? "",
            selectedModelIDs: self.selectedModelIDs,
            manualModelID: self.manualModelID,
            cachedModels: self.cachedModels,
            fetchedAt: self.fetchedAt
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("OpenRouter Models")
                .font(.headline)

            Text("Checked models will stay visible in the OpenRouter section. The current model defaults to the first checked model unless you enter a manual fallback below.")
                .font(MenuSurface.font(size: 10))
                .foregroundColor(.secondary)

            OpenRouterModelPickerSection(
                store: self.store,
                apiKey: .constant(self.currentProvider.activeAccount?.apiKey ?? ""),
                selectedModelIDs: $selectedModelIDs,
                manualModelID: $manualModelID,
                cachedModels: $cachedModels,
                fetchedAt: $fetchedAt,
                refreshAction: { _ in
                    try await self.store.refreshOpenRouterModelCatalog()
                    let refreshedProvider = self.store.openRouterProvider ?? self.currentProvider
                    return OpenRouterModelCatalogSnapshot(
                        models: refreshedProvider.cachedModelCatalog,
                        fetchedAt: refreshedProvider.modelCatalogFetchedAt ?? Date()
                    )
                },
                helperText: "You can still enter an exact OpenRouter model ID manually. Checked models become your direct-use list in the main menu."
            )

            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                Button("Save") {
                    guard let selectionPayload else {
                        self.onError("请选择至少一个模型，或输入一个手动模型 ID")
                        return
                    }
                    do {
                        try self.store.updateOpenRouterModelSelection(
                            selectedModelID: selectionPayload.selectedModelID,
                            pinnedModelIDs: selectionPayload.pinnedModelIDs,
                            cachedModelCatalog: selectionPayload.cachedModelCatalog,
                            fetchedAt: selectionPayload.fetchedAt
                        )
                        self.onError(nil)
                        self.onClose()
                    } catch {
                        self.onError(error.localizedDescription)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(canSave == false)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

private struct OpenRouterProviderRowView: View {
    let provider: CodexBarProvider
    let automatic: Bool
    let savedAccountID: String?
    let traffic: (CodexBarProviderAccount) -> AccountTraffic
    let onActivate: (CodexBarProviderAccount) -> Void
    let onSelectModel: (String) -> Void
    let onAddAccount: () -> Void
    let onEditModel: () -> Void
    let onEditAccount: (CodexBarProviderAccount) -> Void
    let onDeleteAccount: (CodexBarProviderAccount) -> Void

    private var orderedPinnedModelIDs: [String] {
        orderedPinnedOpenRouterModelIDs(
            selectedModelIDs: Set(self.provider.pinnedModelIDs),
            cachedModels: self.provider.cachedModelCatalog,
            manualModelID: self.provider.openRouterEffectiveModelID ?? ""
        )
    }

    private func displayName(for modelID: String) -> String {
        self.provider.cachedModelCatalog.first(where: { $0.id == modelID })?.name ?? modelID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(provider.label)
                    .font(MenuSurface.font(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.primary)

                Text(provider.openRouterEffectiveModelID ?? "No model selected")
                    .font(MenuSurface.font(size: 9, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.08))
                    .foregroundColor(provider.openRouterEffectiveModelID == nil ? .orange : .secondary)
                    .cornerRadius(3)

                Spacer()

                Button(action: onAddAccount) {
                    Image(systemName: "plus")
                        .font(MenuSurface.font(size: 10))
                }
                .buttonStyle(.borderless)

                Button(action: onEditModel) {
                    Image(systemName: "pencil")
                        .font(MenuSurface.font(size: 10))
                }
                .buttonStyle(.borderless)
            }

            Text(
                provider.modelCatalogFetchedAt.map {
                    "\(provider.cachedModelCatalog.count) cached models · \($0.formatted(date: .abbreviated, time: .shortened))"
                } ?? (
                    provider.cachedModelCatalog.isEmpty
                        ? "No cached models. Refresh the catalog or enter a model ID manually."
                        : "\(provider.cachedModelCatalog.count) cached models"
                )
            )
            .font(MenuSurface.font(size: 9))
            .foregroundColor(.secondary)
            .padding(.leading, 14)

            if self.orderedPinnedModelIDs.isEmpty == false {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(self.orderedPinnedModelIDs, id: \.self) { modelID in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(self.displayName(for: modelID))
                                    .font(MenuSurface.font(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundColor(.primary)
                                Text(modelID)
                                    .font(MenuSurface.font(size: 9))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            if modelID == self.provider.openRouterEffectiveModelID {
                                Text("Current")
                                    .font(MenuSurface.font(size: 9, weight: .semibold))
                                    .foregroundColor(MenuSurface.accent)
                            } else {
                                Button(L.zh ? "使用" : "Use") {
                                    self.onSelectModel(modelID)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .font(MenuSurface.font(size: 9, weight: .medium))
                                .tint(automatic ? Color.gray : MenuSurface.accent)
                                .disabled(automatic)
                                .help(automatic ? AccountTraffic.automaticHint : modelID)
                            }
                        }
                        .padding(.leading, 14)
                    }
                }
            } else if self.provider.openRouterEffectiveModelID == nil {
                HStack(spacing: 8) {
                    Text("No model configured yet.")
                        .font(MenuSurface.font(size: 10, weight: .medium))
                        .foregroundColor(.orange)

                    Spacer()

                    Button("Set Model") {
                        self.onEditModel()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .font(MenuSurface.font(size: 9, weight: .semibold))
                }
                .padding(.leading, 14)
            }

            ForEach(provider.accounts) { account in
                Rectangle()
                    .fill(MenuSurface.line)
                    .frame(height: 1)
                HStack(spacing: 6) {
                    let state = traffic(account)
                    state.indicator
                    Text(account.label)
                        .font(MenuSurface.font(size: 11, weight: state == .current ? .semibold : .regular, design: .monospaced))

                    Spacer()

                    Text(account.maskedAPIKey)
                        .font(MenuSurface.font(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    state.useButton(automatic: automatic, saved: savedAccountID == account.id) { onActivate(account) }

                    Button {
                        onEditAccount(account)
                    } label: {
                        Image(systemName: "pencil")
                            .font(MenuSurface.font(size: 11))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.borderless)
                    .help(L.zh ? "编辑账号" : "Edit account")

                    Button {
                        onDeleteAccount(account)
                    } label: {
                        Image(systemName: "trash")
                            .font(MenuSurface.font(size: 10))
                    }
                    .buttonStyle(.borderless)
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 11)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(MenuSurface.raised)
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MenuSurface.line, lineWidth: 1))
    }
}

private struct OfficialPoolSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 7) {
                configuration.label
                Capsule()
                    .fill(configuration.isOn ? Color.blue : Color.white.opacity(0.20))
                    .frame(width: 32, height: 17)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 13, height: 13).padding(2)
                    }
            }
            .frame(height: 21)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? (L.zh ? "开启" : "On") : (L.zh ? "关闭" : "Off"))
    }
}

private struct ThirdPartyRouteStatus: View {
    @ObservedObject var store: TokenStore
    let route: ResolvedCodexRoute
    let seen: RouteObservation
    let isPanelVisible: Bool
    @State private var bridgeReady: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text((L.zh ? "请求目标 · " : "Target · ") + route.targetProvider.label + " · " + route.targetAccount.label)
                .font(MenuSurface.font(size: 11, weight: .semibold)).lineLimit(1)
            if bridgeReady == false {
                Text(L.zh ? "旧线程网关未就绪，请检查端口 1456 并重新启动 Codexbar。" : "Legacy gateway unavailable. Check port 1456 and restart Codexbar.")
                    .foregroundStyle(.orange)
            }
            if seen.official > 0 || seen.other > 0 {
                Text(L.zh ? "检测到其他线路。OpenAI 或旧网关 \(seen.official) 次，其他地址 \(seen.other) 次。请检查旧客户端。"
                          : "Other traffic detected. OpenAI or old gateway \(seen.official), other endpoints \(seen.other). Check older clients.")
                    .foregroundStyle(.orange)
            }
            if !seen.available {
                Text(L.zh ? "等待 HTTP 请求记录" : "Waiting for HTTP observations")
            } else if seen.direct + seen.bridge > 0 {
                Text(L.zh ? "近 5 分钟 HTTP 成功 · 目标地址 \(seen.direct) · 旧线程转发 \(seen.bridge)"
                          : "HTTP successes in 5 min · target \(seen.direct) · legacy bridge \(seen.bridge)")
            } else {
                Text(L.zh ? "尚未观察到目标 HTTP 请求成功。恢复旧线程时请保持 Codexbar 运行。"
                          : "No confirmed HTTP success yet. Keep Codexbar running for old threads.")
            }
            if seen.failed > 0 {
                Text(L.zh ? "同期未成功的请求 · \(seen.failed)" : "Unsuccessful requests · \(seen.failed)")
                    .foregroundStyle(.orange)
            }
        }
        .font(MenuSurface.font(size: 10)).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: isPanelVisible ? store.routeChangedAt : nil) {
            while !Task.isCancelled && isPanelVisible {
                bridgeReady = store.isRouteListenerReady
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
}
