import AppKit
import SwiftUI
import Vision
import XCTest

/// Renders an unshown test window with an isolated empty account store; never captures the desktop.
@MainActor
final class SettingsOffscreenLayoutTests: CodexBarTestCase {
    func testRefreshControlAndWakeRestoreQuota() async throws {
        var config = OpenAIAccountGatewayRuntimeConfiguration.live
        config.port = UInt16(47600 + ProcessInfo.processInfo.processIdentifier % 1000)
        config.upstreamResponsesURL = URL(string:"https://example.invalid/responses")!
        let gateway = OpenAIAccountGatewayService(urlSession: makeMockSession(), runtimeConfiguration: config)
        defer { gateway.stop() }
        let store = TokenStore(openAIAccountGatewayService: gateway, codexRunningProcessIDs: { [123] }, loadServiceTierCatalog: { nil })
        var account = try makeOAuthAccount(accountID: "A", email: "test@example.invalid")
        account.primaryUsedPercent = 100
        account.primaryLimitWindowSeconds = 18000
        account.secondaryUsedPercent = 20
        account.secondaryLimitWindowSeconds = 604800
        account.lastChecked = Date().addingTimeInterval(-300)
        store.addOrUpdate(account)
        try store.activate(XCTUnwrap(store.oauthAccount(accountID: "A")))
        try store.setOfficialPoolEnabled(true)
        let indicator = GatewayTrafficIndicator()
        indicator.start(store)
        defer { indicator.stop() }
        let signal = #"{"type":"error","code":"usage_limit_exceeded","retry_after":3600}"#
        XCTAssertTrue(gateway.noteInBandAccountSignalForTesting(signal, accountID: "A", stickyKey: nil))
        XCTAssertThrowsError(try WhamService.shared.validatedUsage([:]))
        XCTAssertThrowsError(try WhamService.shared.validatedUsage(["rate_limit":["primary_window":["limit_window_seconds":18000]]]))
        func refresh() async {
            let outcome = await WhamService.shared.refreshOne(account: store.accounts[0], store: store, usageFetcher: { _ in
                try WhamService.shared.validatedUsage(["plan_type":"plus","rate_limit":[
                    "primary_window":["used_percent":0,"limit_window_seconds":18000],
                    "secondary_window":["used_percent":0,"limit_window_seconds":604800]]])
            }, orgNameFetcher: { _ in nil }, profileFetcher: { _ in nil }, oauthRefresh: { _ in .skipped })
            XCTAssertEqual(outcome, .updated)
            store.load()
        }
        var clicks = 0
        let button = AccountRowView.refreshUsageButton(isRefreshing: false) {
            clicks += 1
            Task { await refresh() }
        }
        let host = NSHostingView(rootView: button.frame(width: 180, height: 50))
        let window = NSWindow(contentRect: NSRect(x:0,y:0,width:180,height:50),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(pressControl("codexbar.account.refresh",host:host,window:window,fallbackPointFromTop:NSPoint(x:90,y:25)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(clicks, 1)
        XCTAssertEqual(store.accounts.first?.primaryUsedPercent, 0)
        XCTAssertTrue(indicator.traffic.blocked.isEmpty)
        XCTAssertTrue(indicator.boundIDs.isEmpty)
        var clock = Date()
        var batches = 0
        let poller = OpenAIUsagePollingService(store: store, refreshInterval: 1, now: { clock }, refreshAction: { _,_ in }, refreshAllAction: { _ in
            batches += 1
            if batches > 1 { await refresh() }
        })
        poller.start()
        defer { poller.stop() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(batches, 1)
        store.addOrUpdate(account)
        XCTAssertTrue(gateway.noteInBandAccountSignalForTesting(signal, accountID: "A", stickyKey: nil))
        clock.addTimeInterval(18001)
        for _ in 0..<2 {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(batches, 2)
        XCTAssertTrue(indicator.traffic.blocked.isEmpty)
        XCTAssertEqual(store.accounts.first?.primaryUsedPercent, 0)
        // 不发送唤醒通知，模拟下一个窗口到期后由定时轮询自行恢复。
        store.addOrUpdate(account)
        XCTAssertTrue(gateway.noteInBandAccountSignalForTesting(signal, accountID: "A", stickyKey: nil))
        clock.addTimeInterval(18001)
        for _ in 0..<40 where gateway.trafficSnapshot().blocked.contains("A") {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(batches, 3)
        XCTAssertTrue(gateway.trafficSnapshot().blocked.isEmpty)
        poller.stop()
        let reopened = TokenStore(openAIAccountGatewayService: gateway, codexRunningProcessIDs: { [123] }, loadServiceTierCatalog: { nil })
        reopened.load()
        XCTAssertEqual(reopened.accounts.first?.primaryUsedPercent, 0)
    }

    func testSettingsCatalogRendersOffscreenWithoutHorizontalOverflow() throws {
        guard Bundle.main.bundleIdentifier != "lzhl.codexAppBar" else {
            throw XCTSkip("Offscreen fixture must run in the isolated test runner, not the installed app.")
        }
        XCTAssertNotEqual(CodexPaths.realHome.path, FileManager.default.homeDirectoryForCurrentUser.path)
        XCTAssertNotNil(ProcessInfo.processInfo.environment["CODEXBAR_HOME"])
        let store = self.makeEmptyStore()
        let view = SettingsWindowView(store: store, updateCoordinator: UpdateCoordinator(), onClose: {})
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        XCTAssertFalse(window.isVisible)
        let output = URL(fileURLWithPath: "/private/tmp/codexbar-lite87-layout", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try self.render(host: host, window: window, size: CGSize(width: 540, height: 900), to: output.appendingPathComponent("settings-catalog.png"))
        let elements = self.accessibilityElements(host)
        let labels = elements.compactMap { $0.accessibilityLabel() }
        try labels.joined(separator: "\n").write(to: output.appendingPathComponent("settings-labels.txt"), atomically: true, encoding: .utf8)
        for element in elements where element.accessibilityRole() == .button {
            XCTAssertLessThanOrEqual(element.accessibilityFrame().width, 541, "Settings button overflow: \(element.accessibilityLabel() ?? "")")
        }
        XCTAssertEqual(Set(SettingsPage.applicationPages), Set([.general, .window, .appearance, .usage]))
        XCTAssertFalse(SettingsPage.allCases.contains { $0.rawValue == "records" })
        try self.render(host: host, window: window, size: CGSize(width: 540, height: 720), to: output.appendingPathComponent("settings-default-window.png"))
        if let mainButton = elements.first(where: { $0.accessibilityRole() == .button && ($0.accessibilityLabel().map { $0.contains("主画面") || $0.contains("Main") } ?? false) }) {
            _ = mainButton.accessibilityPerformPress()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            try self.render(host: host, window: window, size: CGSize(width: 540, height: 900), to: output.appendingPathComponent("settings-main-expanded.png"))
        }
    }

    func testAutomaticButtons84() throws {
        XCTAssertEqual(PoolAccountStatus(inUse: false, unavailableReason: AccountTraffic.rateLimited.hint, rateLimited: true).color, .orange)
        XCTAssertEqual(PoolAccountStatus(inUse: false, unavailableReason: "quota").color, .red)
        var taps: [Int] = []
        let states: [AccountTraffic] = [.current, .idle, .rateLimited]
        let root = VStack(spacing: 0) {
            ForEach(states.indices, id: \.self) { index in
                states[index].useButton(automatic:true) { taps.append(index) }.frame(width: 100, height: 40)
            }
        }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x:0,y:0,width:100,height:120),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        for i in 0...2 {
            XCTAssertTrue(pressControl("fixture.traffic",host:host,window:window,fallbackPointFromTop:NSPoint(x:50,y:20 + i * 40)))
        }
        XCTAssertEqual(taps,[])
    }

    func testThreeTrafficButtons83() throws {
        var taps: [Int] = []
        let states: [AccountTraffic] = [.current, .idle, .rateLimited]
        let root = VStack(spacing: 0) {
            ForEach(states.indices, id: \.self) { index in
                states[index].useButton { taps.append(index) }.frame(width: 100, height: 40)
            }
        }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x:0,y:0,width:100,height:120),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        for i in 0...2 {
            XCTAssertTrue(pressControl("fixture.traffic",host:host,window:window,fallbackPointFromTop:NSPoint(x:50,y:20 + i * 40)))
        }
        XCTAssertEqual(taps,[1,2])
    }

    func testRoundTripButtons86() throws {
        let suite = "codexbar.limits-layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ApplicationPreferencesStore(defaults: defaults)
        prefs.update {
            $0.disabledTools = ApplicationPreferences.allTools.filter { $0 != "codex" }
            $0.collapsedManagementTools = []
            $0.preferredMenuHeight = 640
        }
        let store = try self.makeManagementStore(includesAdditionalQuotaAccount: true)
        try store.addCustomProvider(label:"Relay A", baseURL:"https://a.example/v1",accountLabel:"Studio",apiKey:"fixture-only-one")
        try store.addCustomProviderAccount(providerID:"relay-a",label:"Personal",apiKey:"fixture-only-two")
        let view = MenuBarView(preferencesStore: prefs)
            .environmentObject(store).environmentObject(OAuthManager())
            .environmentObject(UpdateCoordinator()).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
        let size = CGSize(width: 360, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let output = URL(fileURLWithPath: "/private/tmp/codexbar-lite87-layout", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func snapshot(_ name: String) throws -> String {
            try self.render(host: host, window: window, size: size, to: output.appendingPathComponent(name + ".png"))
            return try self.recognizedTexts(in: host).map(\.text).joined(separator: " ").lowercased()
        }
        let shown = try snapshot("pre-block")
        XCTAssertTrue(shown.contains("中转站") || shown.contains("third-party"), shown)
        for tool in ["claude", "opencode", "grok", "deepseek", "antigravity"] {
            XCTAssertFalse(shown.contains(tool), tool)
        }
        mockDesktopRunning = true
        func tap(_ label: String, _ x: CGFloat) throws {
            let texts = try recognizedTexts(in:host)
            let pos = try XCTUnwrap(texts.last { $0.text.lowercased().contains(label) }?.bounds,texts.map(\.text).joined(separator: " "))
            XCTAssertTrue(pressControl("test.click",host:host,window:window,fallbackPointFromTop:NSPoint(x:x,y:pos.midY)))
            RunLoop.main.run(until:Date().addingTimeInterval(0.2))
        }
        try tap("personal",292)
        _ = try snapshot("changed")
        let before = store.customProviders.first!.accounts.first!.id
        XCTAssertEqual(store.resolvedRoute?.targetAccount.label,"Personal")
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,before)
        let studio = try XCTUnwrap(try recognizedTexts(in:host).last { $0.text.lowercased().contains("studio") })
        XCTAssertGreaterThan(studio.bounds.midY, 280)
        try tap("studio",292)
        _ = try snapshot("tap-original")
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id,before)
        XCTAssertNil(store.pendingDesktopRoute)
        try tap("personal",292)
        _ = try snapshot("changed-again")
        defaults.set(false,forKey:DesktopRouteSnapshot.reminderKey)
        RunLoop.main.run(until:Date().addingTimeInterval(0.25))
        let hiddenHint = try snapshot("no-reminder")
        XCTAssertFalse(hiddenHint.contains("旧会话"))
        defaults.set(true,forKey:DesktopRouteSnapshot.reminderKey)
        RunLoop.main.run(until:Date().addingTimeInterval(0.25))
        let restoredHint = try snapshot("with-reminder")
        XCTAssertTrue(restoredHint.contains("旧会话"))
        XCTAssertEqual(store.resolvedRoute?.targetAccount.label,"Personal")
        try tap("官方账号管理",332)
        _ = try snapshot("enabled")
        XCTAssertTrue(store.isOfficialPoolSelected)
        try tap("官方账号管理",332)
        _ = try snapshot("disabled")
        XCTAssertFalse(store.isOfficialPoolSelected)
        XCTAssertEqual(store.resolvedRoute?.targetAccount.label,"Personal")
        XCTAssertEqual(store.pendingDesktopRoute?.accountID,before)
        try tap("studio",292)
        _ = try snapshot("tap-after-off")
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id,before)
        XCTAssertNil(store.pendingDesktopRoute)
        try tap("官方账号管理",332)
        _ = try snapshot("pool-from-original")
        try tap("官方账号管理",332)
        let returned = try snapshot("restored-original")
        XCTAssertFalse(returned.contains("旧会话"))
        XCTAssertEqual(store.resolvedRoute?.targetAccount.id,before)
        XCTAssertNil(store.pendingDesktopRoute)
        try store.activateCustomProvider(providerID:"relay-a",accountID:before)
        _ = try snapshot("return")
        mockPID = 888
        RunLoop.main.run(until:Date().addingTimeInterval(1.4))
        _ = try snapshot("reopened")
        XCTAssertNil(store.pendingDesktopRoute)
    }

    func testUnifiedDropdownFieldsFitNarrowSettingsColumn() throws {
        let view = VStack(spacing: 16) {
            SettingsSelectionField("界面语言", selection: .constant("zh"), options: [("system", "跟随系统"), ("zh", "简体中文")])
            SettingsSelectionField("额度刷新频率", selection: .constant(60), options: [(30, "30 秒"), (60, "1 分钟")])
            SettingsSelectionField("账户", selection: .constant("fixture"), options: [("fixture", "一个很长的账户名称用于验证控件不会超出设置窗口")], showsLabel: false)
        }
        .padding(16)
        .frame(width: 360, height: 180)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func controls(in view: NSView) -> [RouteSelectionMenuButton] {
            (view as? RouteSelectionMenuButton).map { [$0] } ?? view.subviews.flatMap { controls(in: $0) }
        }
        let buttons = controls(in: host)
        XCTAssertEqual(buttons.count, 3)
        for button in buttons {
            let frame = host.convert(button.bounds, from: button)
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, 360)
            XCTAssertEqual(button.font?.pointSize, 12)
        }
        XCTAssertFalse(window.isVisible)
    }

    private func makeManagementStore(includesAdditionalQuotaAccount: Bool = false,
                                     syncService: any CodexSynchronizing = OffscreenCodexSync(),
                                     catalog: CodexServiceTierCatalog? = nil) throws -> TokenStore {
        var account = try self.makeOAuthAccount(accountID: "fixture-layout", email: "manage@example.com", isActive: true, planType: "pro")
        account.displayName = "布局验证"
        account.primaryUsedPercent = 35
        account.primaryResetAt = Date(timeIntervalSinceNow: 86_400)
        account.lunaReserveUsedPercent = 0
        account.lunaReserveResetAt = Date(timeIntervalSinceNow: 604_800)
        account.lunaReserveLimitWindowSeconds = 604_800
        account.lastChecked = Date()
        var accounts = [account]
        if includesAdditionalQuotaAccount {
            account.primaryLimitWindowSeconds = 18_000
            account.primaryResetAt = Date(timeIntervalSinceNow: 18_000)
            account.secondaryUsedPercent = 52
            account.secondaryLimitWindowSeconds = 604_800
            account.secondaryResetAt = Date(timeIntervalSinceNow: 604_800)
            account.rateLimitResetAvailableCount = 0
            var secondary = try self.makeOAuthAccount(accountID: "fixture-layout-secondary", email: "secondary@example.com", planType: "plus")
            secondary.displayName = "第二个布局账号"
            secondary.primaryUsedPercent = 78
            secondary.primaryLimitWindowSeconds = 18_000
            secondary.primaryResetAt = Date(timeIntervalSinceNow: 12_000)
            secondary.secondaryUsedPercent = 100
            secondary.secondaryLimitWindowSeconds = 604_800
            secondary.secondaryResetAt = Date(timeIntervalSinceNow: 500_000)
            secondary.lunaReserveUsedPercent = 40
            secondary.lunaReserveLimitWindowSeconds = 604_800
            secondary.lunaReserveResetAt = Date(timeIntervalSinceNow: 500_000)
            secondary.rateLimitResetAvailableCount = 0
            secondary.lastChecked = Date(timeIntervalSinceNow: -60)
            accounts = [account, secondary]
        }
        let provider = CodexBarProvider(
            id: "openai-oauth", kind: .openAIOAuth, label: "OpenAI", activeAccountId: account.accountId,
            accounts: accounts.map { CodexBarProviderAccount.fromTokenAccount($0, existingID: $0.accountId) }
        )
        try self.writeConfig(CodexBarConfig(
            global: CodexBarGlobalSettings(defaultModel: "gpt-6.1-sol", reasoningEffort: "ultra", modelContextWindows: ["gpt-6.1-sol": 272_000]),
            active: CodexBarActiveSelection(providerId: provider.id, accountId: account.accountId), providers: [provider]
        ))
        return self.makeEmptyStore(syncService: syncService, catalog: catalog)
    }

    private func pressControl(_ identifier: String, host: NSView, window: NSWindow,
                              fallbackPointFromTop: NSPoint? = nil) -> Bool {
        if let element = self.accessibilityElements(window).first(where: { $0.accessibilityIdentifier() == identifier }) {
            XCTAssertTrue(element.isAccessibilityEnabled(), "控件应可用：\(identifier)")
            if element.accessibilityPerformPress() {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                return true
            }
        }
        func buttons(in view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
        }
        if let button = buttons(in: host).first(where: {
            $0.accessibilityIdentifier() == identifier || $0.identifier?.rawValue == identifier
        }) {
            XCTAssertTrue(button.isEnabled, "原生控件应可用：\(identifier)")
            button.performClick(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            return true
        }
        guard let point = fallbackPointFromTop else { return false }
        XCTAssertFalse(window.isVisible, "只允许操作自己未显示的 fixture 窗口")
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
            timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
            timestamp: timestamp + 0.01, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, clickCount: 1, pressure: 0) else { return false }
        // SwiftUI 按钮可能同步跟踪 mouseUp；先入自身应用队列，避免跟踪阻塞。
        NSApplication.shared.postEvent(up, atStart: true)
        window.sendEvent(down)
        window.sendEvent(up)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return true
    }

    private func recognizedTexts(in host: NSView, topRange: ClosedRange<CGFloat>? = nil) throws -> [(text: String, bounds: CGRect)] {
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.customWords = ["Codex", "Grok", "Claude", "OpenCode", "DeepSeek Harness", "Antigravity", "manage@example.com"]
        request.usesLanguageCorrection = false
        if let topRange {
            request.regionOfInterest = CGRect(x: 0, y: 1 - topRange.upperBound / host.bounds.height,
                                             width: 1, height: (topRange.upperBound - topRange.lowerBound) / host.bounds.height)
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { result in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            let bounds = result.boundingBox
            return (text, CGRect(x: bounds.minX * host.bounds.width,
                                 y: (1 - bounds.maxY) * host.bounds.height,
                                 width: bounds.width * host.bounds.width,
                                 height: bounds.height * host.bounds.height))
        }
    }

    private var mockPID: pid_t = 12345
    private var mockDesktopRunning = false
    private func makeEmptyStore(syncService: any CodexSynchronizing = OffscreenCodexSync(),
                                catalog: CodexServiceTierCatalog? = nil) -> TokenStore {
        let gateway = OffscreenProviderGateway()
        return TokenStore(
            syncService: syncService,
            openAIAccountGatewayService: OffscreenAccountGateway(),
            openRouterGatewayService: gateway,
            chatCompletionsGatewayService: gateway,
            codexRunningProcessIDs: { [weak self] in self?.mockDesktopRunning == true ? [self?.mockPID ?? 12345] : [] },
            loadServiceTierCatalog: { catalog }
        )
    }

    private func render(host: NSView, window: NSWindow, size: CGSize, to url: URL) throws {
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1000)
        try png.write(to: url, options: .atomic)
        XCTAssertEqual(host.bounds.width, size.width, accuracy: 0.5)
        XCTAssertFalse(window.isVisible)
    }

    private func accessibilityElements(_ object: Any, depth: Int = 0) -> [any NSAccessibilityProtocol] {
        guard depth < 20, let element = object as? NSAccessibilityProtocol else { return [] }
        return [element] + (element.accessibilityChildren() ?? []).flatMap { self.accessibilityElements($0, depth: depth + 1) }
    }
}

private final class OffscreenCodexSync: CodexSynchronizing {
    func synchronize(config: CodexBarConfig) throws {}
}

private final class OffscreenProviderGateway: OpenRouterGatewayControlling, ChatCompletionsGatewayControlling {
    func startIfNeeded() {}
    func stop() {}
    func updateState(provider: CodexBarProvider?, isActiveProvider: Bool) {}
}

private final class OffscreenAccountGateway: OpenAIAccountGatewayControlling {
    var isRouteListenerReady: Bool { true }
    private var routed: String?
    func startIfNeeded() {}
    func stop() {}
    func updateState(accounts: [TokenAccount], quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings,
                     accountUsageMode: CodexBarOpenAIAccountUsageMode, reserveActiveAccountQuota: Bool,
        reserveActiveAccountQuotaPercent: Int, loginPolicy: PoolLoginPolicy, defaultProxy: OpenAIAccountGatewayConfiguredProxy?,
                     proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy]) {
        routed = accountUsageMode == .aggregateGateway ? accounts.first?.id : nil
    }
    func currentRoutedAccountID() -> String? { routed }
    func stickyBindingsSnapshot() -> [OpenAIAggregateStickyBindingSnapshot] { [] }
    func clearStickyBinding(threadID: String) -> Bool { false }
}
