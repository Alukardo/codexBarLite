import SwiftUI

enum AccountTraffic: Equatable {
    case current, idle, rateLimited, warning(String)

    var hint: String {
        switch self {
        case .current: return L.zh ? "已选为请求目标" : "Selected target"
        case .idle: return L.zh ? "可用，未选中" : "Available, not selected"
        case .rateLimited: return L.zh ? "请求暂时受限，请稍后重试" : "Rate limited. Retry later."
        case .warning(let reason): return reason
        }
    }
    private var color: Color {
        switch self {
        case .current: return .green
        case .idle: return .secondary
        case .rateLimited: return .orange
        case .warning: return .red
        }
    }

    var indicator: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .accessibilityLabel(hint).help(hint)
    }

    static var automaticHint: String {
        L.zh ? "请先关闭自动调度，再手动选择账号。" : "Turn off automatic routing to select an account."
    }

    func allowsSelection(saved: Bool) -> Bool {
        if self == .rateLimited { return true }
        if case .warning = self { return true }
        return !saved
    }

    @MainActor func useButton(automatic: Bool = false, saved: Bool? = nil, _ action: @escaping () -> Void) -> some View {
        let selected = saved ?? (self == .current)
        let enabled = !automatic && allowsSelection(saved: selected)
        let reason = automatic ? Self.automaticHint : !enabled
            ? (L.zh ? "已选为请求目标" : "Already selected")
            : hint
        return Button(action: action) {
            Text(L.useBtn)
                .font(MenuSurface.font(size: 10, weight: .medium))
                .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.56))
                .frame(width: 36, height: 16)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(enabled ? Color.blue : Color.white.opacity(0.13)))
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(!enabled)
            .accessibilityHint(reason)
            .overlay { if !enabled { Color.clear.contentShape(Rectangle()).help(reason) } }
            .help(reason)
    }

    static func official(_ account: TokenAccount, current: Bool, reserve: Bool, failure: String?, rateLimited: Bool = false) -> Self {
        if account.isBanned { return .warning(L.zh ? "账号已停用" : "Account suspended") }
        if account.tokenExpired { return .warning(L.zh ? "请在更多菜单中重新授权" : "Reauthorize in More") }
        if reserve ? !ReserveModelPolicy.isAvailable(account: account) : account.quotaExhausted {
            return .warning(L.zh ? "额度不足" : "Quota exhausted")
        }
        if rateLimited { return .rateLimited }
        if let failure { return .warning(failure) }
        return current ? .current : .idle
    }
}

import AppKit
import SwiftUI

/// Inline metadata keeps update freshness visible without reserving a footer row.
struct AccountUpdateLabel: View {
    let isCurrent: Bool
    let updatedAt: Date?
    var now: Date = Date()
    var additionalHelp: String? = nil

    var body: some View {
        Text(self.title)
            .font(MenuSurface.font(size: 9, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(self.detail)
            .accessibilityLabel(self.detail)
    }

    private var title: String {
        let update: String
        if let updatedAt {
            let seconds = max(0, Int(self.now.timeIntervalSince(updatedAt)))
            if seconds < 60 { update = L.zh ? "刚更新" : "now" }
            else if seconds < 3_600 { update = L.zh ? "\(seconds / 60)m前" : "\(seconds / 60)m ago" }
            else if seconds < 86_400 { update = L.zh ? "\(seconds / 3_600)h前" : "\(seconds / 3_600)h ago" }
            else { update = L.zh ? "\(seconds / 86_400)d前" : "\(seconds / 86_400)d ago" }
        } else {
            update = L.zh ? "未刷新" : "not refreshed"
        }
        return self.isCurrent ? (L.zh ? "当前 · " : "Current · ") + update : update
    }

    private var detail: String {
        var parts: [String] = []
        if self.isCurrent { parts.append(L.zh ? "当前账号" : "Current account") }
        parts.append(self.updatedAt.map {
            (L.zh ? "更新于 " : "Updated ") + $0.formatted(date: .abbreviated, time: .standard)
        } ?? (L.zh ? "尚未刷新" : "Not refreshed yet"))
        if let additionalHelp, !additionalHelp.isEmpty { parts.append(additionalHelp) }
        return parts.joined(separator: "；")
    }
}

struct PoolAccountStatus {
    let inUse: Bool
    let unavailableReason: String?

    var rateLimited = false

    var color: Color {
        if rateLimited { return .orange }
        return inUse ? .green : unavailableReason == nil ? .secondary : .red
    }

    var hint: String {
        if inUse { return L.zh ? "有会话绑定此账号" : "A session is bound to this account" }
        return unavailableReason ?? (L.zh ? "可接收新请求" : "Available for new requests")
    }
}

struct AccountRowView: View {
    private var mint: Color { MenuSurface.accent }
    let account: TokenAccount
    let accountLabel: String
    let accountDetail: String?
    let rowState: OpenAIAccountRowState
    var routeTraffic: AccountTraffic? = nil
    var automatic = false
    var poolStatus: PoolAccountStatus?
    private var traffic: AccountTraffic {
        routeTraffic ?? .official(account, current: rowState.isNextUseTarget, reserve: false, failure: nil)
    }
    let isRefreshing: Bool
    let usageDisplayMode: CodexBarUsageDisplayMode
    let defaultManualActivationBehavior: CodexBarOpenAIManualActivationBehavior?
    let onActivate: (OpenAIManualActivationTrigger) -> Void
    let onRefresh: () -> Void
    let onReauth: () -> Void
    let onDelete: () -> Void
    var onCopyEmail: (() -> Void)? = nil
    var showsQuotaDetails: Bool = false
    var now: Date = Date()
    var compactManagement = false

    @State private var isHoveringUsage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let poolStatus {
                    Circle().fill(poolStatus.color).frame(width: 7, height: 7)
                        .accessibilityLabel(poolStatus.hint)
                        .help(poolStatus.hint)
                } else {
                    traffic.indicator
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(self.accountLabel)
                        .font(MenuSurface.font(size: 11, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(self.accountLabel)
                        .accessibilityLabel(self.accountLabel)
                    if let accountDetail {
                        Text(accountDetail)
                            .font(MenuSurface.font(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 4)

                if self.compactManagement {
                    AccountUpdateLabel(isCurrent: false, updatedAt: self.account.lastChecked, now: self.now)
                        .monospacedDigit()
                        .frame(minWidth: 40, alignment: .trailing)
                }
                self.planBadge.frame(minWidth: 42, alignment: .trailing)

                traffic.useButton(automatic: automatic, saved: rowState.isNextUseTarget) {
                    onActivate(OpenAIAccountPresentation.primaryManualActivationTrigger)
                }

                self.moreActionsMenu
            }

            if self.showsQuotaDetails {
                CodexAccountQuotaView(account: self.account, mode: self.usageDisplayMode, now: self.now,
                                      showsFooter: !self.compactManagement)
            } else {
                self.usageSummary.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, self.compactManagement ? 6 : 8)
        .contentShape(Rectangle())
        .contextMenu {
            if let onCopyEmail {
                Button(L.zh ? "复制邮箱" : "Copy email", action: onCopyEmail)
                Divider()
            }
            if let defaultManualActivationBehavior,
               self.canPerformManualActivation {
                ForEach(
                    OpenAIAccountPresentation.manualActivationContextActions(
                        defaultBehavior: defaultManualActivationBehavior
                    ),
                    id: \.behavior
                ) { action in
                    Button {
                        onActivate(action.trigger)
                    } label: {
                        if action.isDefault {
                            Label(action.title, systemImage: "checkmark")
                        } else {
                            Text(action.title)
                        }
                    }
                }
            }

            Divider()
            if account.tokenExpired == false && account.isBanned == false {
                Button(L.refreshUsage, action: onRefresh)
                    .disabled(self.isRefreshing)
            }
            Button(L.reauth, action: onReauth)
            Button(role: .destructive, action: onDelete) {
                Label(L.delete, systemImage: "trash")
            }
        }
    }

    static func refreshUsageButton(isRefreshing: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(L.refreshUsage, systemImage: "arrow.clockwise") }
            .disabled(isRefreshing)
            .accessibilityIdentifier("codexbar.account.refresh")
    }

    private var moreActionsMenu: some View {
        Menu {
            if let onCopyEmail {
                Button(L.zh ? "复制邮箱" : "Copy email", action: onCopyEmail)
                Divider()
            }
            if let defaultManualActivationBehavior,
               self.canPerformManualActivation {
                ForEach(
                    OpenAIAccountPresentation.manualActivationContextActions(
                        defaultBehavior: defaultManualActivationBehavior
                    ),
                    id: \.behavior
                ) { action in
                    Button {
                        onActivate(action.trigger)
                    } label: {
                        if action.isDefault {
                            Label(action.title, systemImage: "checkmark")
                        } else {
                            Text(action.title)
                        }
                    }
                }
                Divider()
            }

            if account.tokenExpired == false && account.isBanned == false {
                Self.refreshUsageButton(isRefreshing: isRefreshing, action: onRefresh)
            }
            Divider()
            Button(L.reauth, action: onReauth)
            Button(role: .destructive, action: onDelete) {
                Label(L.delete, systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(MenuSurface.font(size: 11, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L.zh ? "更多账号操作" : "More account actions")
        .accessibilityLabel(L.zh ? "更多账号操作" : "More account actions")
    }

    private var canPerformManualActivation: Bool { !automatic && traffic.allowsSelection(saved: rowState.isNextUseTarget) }

    @ViewBuilder
    private var usageSummary: some View {
        let windows = account.usageWindowDisplays(mode: self.usageDisplayMode)
        let regularWindows = account.lunaReserveUsedPercent == nil ? windows : Array(windows.dropLast())

        let showsReserve = OpenAIAccountPresentation.showsReserveUsage(
            for: account,
            isHovered: self.isHoveringUsage
        )
        let visibleWindows = showsReserve ? Array(windows.suffix(1)) : regularWindows

        HStack(spacing: 6) {
            Text(self.usageDisplayMode.badgeTitle)
                .font(MenuSurface.font(size: 9, design: .monospaced))
                .foregroundColor(.secondary)
            ForEach(Array(visibleWindows.enumerated()), id: \.offset) { index, window in
                if index > 0 {
                    Text("•")
                        .font(MenuSurface.font(size: 9))
                        .foregroundColor(.secondary)
                }
                Text(window.label)
                    .font(MenuSurface.font(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                Text("\(Int(window.displayPercent))%")
                    .font(MenuSurface.font(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(usageColor(window))
            }
        }
        .lineLimit(1)
        .contentShape(Rectangle())
        .onHover { self.isHoveringUsage = $0 }
    }

    private var planBadge: some View {
        Text(OpenAIAccountPresentation.planBadgeTitle(for: self.account, isHovered: false))
        .font(MenuSurface.font(size: 9, weight: .medium, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.tail)
        .foregroundColor(planBadgeColor)
    }

    private var planBadgeColor: Color {
        switch account.planType.lowercased() {
        case "team": return Color(red: 0.58, green: 0.76, blue: 0.93)
        case "plus": return self.mint
        default: return Color.primary.opacity(0.62)
        }
    }

    private func usageColor(_ window: UsageWindowDisplay) -> Color {
        if window.usedPercent >= 100 { return .red }
        if window.remainingPercent <= OpenAIVisualWarningThreshold.remainingPercent {
            return .orange
        }

        switch self.usageDisplayMode {
        case .remaining:
            return self.mint
        case .used:
            if window.usedPercent >= 70 { return .orange }
            return self.mint
        }
    }
}
