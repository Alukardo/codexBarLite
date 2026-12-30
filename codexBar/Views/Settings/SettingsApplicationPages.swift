import AppKit
import SwiftUI

@MainActor
private extension ApplicationPreferencesStore {
    func binding<Value>(_ keyPath: WritableKeyPath<ApplicationPreferences, Value>) -> Binding<Value> {
        Binding(get: { self.preferences[keyPath: keyPath] }, set: { value in self.update { $0[keyPath: keyPath] = value } })
    }
}

struct SettingsGeneralPage: View {
    @ObservedObject var updateCoordinator: UpdateCoordinator
    @ObservedObject private var preferences = ApplicationPreferencesStore.shared
    @ObservedObject private var loginItem = LoginItemService.shared
    @State private var diagnosticCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSelectionField(L.zh ? "界面语言" : "Interface language", selection: self.preferences.binding(\.language), options: [
                (.system, L.zh ? "跟随系统" : "System"),
                (.simplifiedChinese, "简体中文"),
                (.english, "English"),
            ])
            SettingsPreferenceSection(L.zh ? "启动" : "Startup") {
                Toggle(L.zh ? "登录时启动" : "Start at login", isOn: Binding(get: { self.loginItem.isEnabled }, set: { self.loginItem.setEnabled($0) }))
                if self.loginItem.requiresApproval {
                    Button(L.zh ? "在系统设置中允许启动" : "Allow in System Settings") { self.loginItem.openSystemSettings() }
                }
                if let errorMessage = self.loginItem.errorMessage {
                    Text(errorMessage).font(.system(size: 11)).foregroundStyle(.red)
                }
            }
            SettingsPreferenceSection(L.zh ? "应用更新" : "App updates") {
                Toggle(L.zh ? "自动检查更新" : "Check for updates automatically", isOn: self.preferences.binding(\.automaticUpdateChecks))
                Toggle(L.zh ? "自动下载更新" : "Download updates automatically", isOn: self.preferences.binding(\.automaticallyDownloadUpdates))
                SettingsUpdatesPage(updateCoordinator: self.updateCoordinator)
            }
            SettingsPreferenceSection(L.zh ? "关于 Codexbar" : "About Codexbar") {
                HStack {
                    Button("GitHub") { self.openRepository(suffix: "") }
                    Button(L.zh ? "反馈问题" : "Report issue") { self.openRepository(suffix: "/issues") }
                    Button(self.diagnosticCopied ? (L.zh ? "已复制诊断" : "Diagnostics copied") : (L.zh ? "复制诊断信息" : "Copy diagnostics")) { self.copyDiagnostics() }
                }
                SettingsPreferenceNote(L.zh ? "诊断仅包含应用与系统版本，不包含凭证、账户、会话内容或文件路径。" : "Diagnostics include app and OS versions, without credentials, accounts, conversations or paths.")
            }
        }
        .font(.system(size: 12))
        .onAppear { self.loginItem.refresh() }
    }

    private func openRepository(suffix: String) {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "CodexBarGitHubReleasesURL") as? String,
              let url = URL(string: raw),
              url.host == "api.github.com" else { return }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 4, components[0] == "repos",
              let destination = URL(string: "https://github.com/\(components[1])/\(components[2])\(suffix)") else { return }
        NSWorkspace.shared.open(destination)
    }

    private func copyDiagnostics() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let report = "CodexBar Lite \(version) (\(build)) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        self.diagnosticCopied = true
    }
}

struct SettingsPanelPage: View {
    @ObservedObject private var preferences = ApplicationPreferencesStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsPreferenceSection(L.zh ? "菜单栏窗口" : "Menu bar window") {
                Toggle(L.zh ? "点击窗口外时保持打开" : "Keep open when clicking outside", isOn: self.preferences.binding(\.keepMenuOpenOnOutsideClick))
                SettingsPreferenceNote(L.zh ? "仍可点击菜单栏图标关闭窗口。" : "Click the menu bar icon again to close the panel.")
                HStack {
                    Text(L.zh ? "窗口高度" : "Panel height")
                    Spacer()
                    Text(self.preferences.preferences.preferredMenuHeight == 0 ? (L.zh ? "自动" : "Automatic") : "\(Int(self.preferences.preferences.preferredMenuHeight)) pt")
                        .monospacedDigit().foregroundStyle(SettingsPalette.muted)
                    Button(L.zh ? "重置" : "Reset") { self.preferences.update { $0.preferredMenuHeight = 0 } }
                }
                Slider(value: Binding(
                    get: { self.preferences.preferences.preferredMenuHeight == 0 ? 640 : self.preferences.preferences.preferredMenuHeight },
                    set: { height in self.preferences.update { $0.preferredMenuHeight = height } }
                ), in: 260...1200, step: 10)
                SettingsPreferenceNote(L.zh ? "也可以拖动菜单底部调整。实际高度会适应当前屏幕可用空间。" : "You can also drag the bottom edge. The panel is constrained to the current screen's available space.")
            }
            SettingsPreferenceSection(L.zh ? "额度提醒" : "Limits reminders") {
                Toggle(L.zh ? "显示重置卡到期提醒" : "Show reset-credit expiry reminder",
                       isOn: self.preferences.binding(\.showResetCreditExpiryBanner))
                    .accessibilityIdentifier("codexbar.settings.reset-credit-expiry-reminder")
                SettingsPreferenceNote(L.zh
                    ? "关闭提醒后，仍可查看和使用重置卡。"
                    : "You can still view and use reset credits with reminders off.")
            }
        }
        .font(.system(size: 12))
    }
}

struct SettingsAppearancePage: View {
    @ObservedObject var coordinator: SettingsWindowCoordinator
    @ObservedObject private var preferences = ApplicationPreferencesStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSelectionField(L.zh ? "主题" : "Theme", selection: self.preferences.binding(\.theme), options: [
                (.system, L.zh ? "跟随系统" : "System"),
                (.dark, L.zh ? "深色" : "Dark"),
                (.light, L.zh ? "浅色" : "Light"),
            ])
            SettingsSelectionField(L.zh ? "强调色" : "Accent color", selection: self.preferences.binding(\.accentColor), options: [
                (.teal, L.zh ? "青色" : "Teal"),
                (.blue, L.zh ? "蓝色" : "Blue"),
                (.green, L.zh ? "绿色" : "Green"),
                (.orange, L.zh ? "橙色" : "Orange"),
                (.purple, L.zh ? "紫色" : "Purple"),
            ])
            SettingsPreferenceSection(L.zh ? "显示元素" : "Visible elements") {
                Toggle(L.zh ? "显示顶部应用图标" : "Show app icon in header", isOn: self.preferences.binding(\.showAppIcon))
                SettingsMenuBarDisplaySection(showsUsageText: Binding(
                    get: { self.coordinator.draft.showsMenuBarUsageText },
                    set: { self.coordinator.update(\.showsMenuBarUsageText, to: $0, field: .showsMenuBarUsageText) }
                ))
            }
            SettingsPreferenceSection(L.zh ? "透明度与尺寸" : "Opacity and size") {
                self.slider(L.zh ? "背景不透明度" : "Background opacity", keyPath: \.backgroundOpacity, range: 0.35...1)
                self.slider(L.zh ? "界面字号" : "Text size", keyPath: \.fontScale, range: 0.85...1.3)
                Button(L.zh ? "恢复外观默认值" : "Reset appearance") {
                    self.preferences.update {
                        $0.theme = .dark; $0.accentColor = .teal; $0.backgroundOpacity = 1; $0.fontScale = 1
                        $0.showAppIcon = true
                    }
                }
            }
        }
        .font(.system(size: 12))
    }

    private func slider(_ title: String, keyPath: WritableKeyPath<ApplicationPreferences, Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((self.preferences.preferences[keyPath: keyPath] * 100).rounded()))%")
                    .monospacedDigit().foregroundStyle(SettingsPalette.muted)
            }
            Slider(value: self.preferences.binding(keyPath), in: range, step: 0.05)
        }
    }
}

private struct QuotaSegments<Value: Equatable>: NSViewRepresentable {
    let title: String
    let options: [(Value, String)]
    @Binding var selection: Value

    final class Coordinator: NSObject {
        var parent: QuotaSegments
        init(_ parent: QuotaSegments) { self.parent = parent }

        @objc func selectSegment(_ control: NSSegmentedControl) {
            guard parent.options.indices.contains(control.selectedSegment) else { return }
            parent.selection = parent.options[control.selectedSegment].0
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: options.map { $0.1 }, trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.selectSegment(_:)))
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.setAccessibilityLabel(title)
        for (i, option) in options.enumerated() { control.setLabel(option.1, forSegment: i) }
        control.selectedSegment = options.firstIndex { $0.0 == selection } ?? -1
    }
}

struct SettingsQuotaPreferencesPage: View {
    @Binding var usageDisplayMode: CodexBarUsageDisplayMode
    @ObservedObject private var preferences = ApplicationPreferencesStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSelectionField(L.zh ? "额度刷新频率" : "Quota refresh frequency", selection: self.preferences.binding(\.quotaRefreshIntervalSeconds), options: [
                (60, L.zh ? "每分钟" : "Every minute"),
                (300, L.zh ? "每 5 分钟" : "Every 5 minutes"),
                (900, L.zh ? "每 15 分钟" : "Every 15 minutes"),
                (3600, L.zh ? "每小时" : "Hourly"),
            ])
            SettingsPreferenceNote(L.zh ? "当前账户按此间隔刷新，全账户轮询至少间隔 5 分钟。" : "This controls the current account. All-account polling runs at least five minutes apart.")
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 16) {
                let identityTitle = L.zh ? "账号显示" : "Account display"
                let width: CGFloat = L.zh ? 160 : 214
                GridRow {
                    Text(identityTitle)
                    QuotaSegments(title: identityTitle,
                                  options: [(.email, L.zh ? "邮箱" : "Email"), (.name, L.zh ? "名字" : "Name")],
                                  selection: self.preferences.binding(\.accountIdentityDisplay))
                        .frame(width: width)
                }
                GridRow {
                    Text(L.usageDisplayModeTitle)
                    QuotaSegments(title: L.usageDisplayModeTitle,
                                  options: CodexBarUsageDisplayMode.allCases.map { ($0, $0.title) },
                                  selection: $usageDisplayMode)
                        .frame(width: width)
                }
            }
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { SettingsPalette.divider.frame(height: 1) }
        }
        .font(.system(size: 12))
    }
}

struct SettingsPreferenceSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(self.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(SettingsPalette.muted)
            self.content
            SettingsPalette.divider.frame(height: 1).padding(.top, 5)
        }
    }
}

struct SettingsPreferenceNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(self.text).font(.system(size: 10)).foregroundStyle(SettingsPalette.muted).fixedSize(horizontal: false, vertical: true)
    }
}
