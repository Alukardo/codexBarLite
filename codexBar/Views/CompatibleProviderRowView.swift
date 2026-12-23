import SwiftUI

struct CompatibleProviderRowView: View {
    private var mint: Color { MenuSurface.accent }
    private var graphite: Color { MenuSurface.raised }
    let provider: CodexBarProvider
    let automatic: Bool
    let savedAccountID: String?
    let traffic: (CodexBarProviderAccount) -> AccountTraffic
    let onActivate: (CodexBarProviderAccount) -> Void
    let onEditProvider: () -> Void
    let onAddAccount: () -> Void
    let onEditAccount: (CodexBarProviderAccount) -> Void
    let onDeleteAccount: (CodexBarProviderAccount) -> Void
    let onDeleteProvider: () -> Void
    let onReviewCompatibility: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(provider.label)
                    .font(MenuSurface.font(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Text(provider.hostLabel)
                    .font(MenuSurface.font(size: 9, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08))
                    .foregroundColor(Color.primary.opacity(0.64))
                    .cornerRadius(3)
                    .lineLimit(1)

                Spacer()

                Button(action: onAddAccount) {
                    Image(systemName: "plus")
                        .font(MenuSurface.font(size: 10))
                }
                .buttonStyle(.borderless)

                .help(L.zh ? "在此站添加账号" : "Add account to this provider")

                Button(action: onEditProvider) {
                    Image(systemName: "pencil")
                        .font(MenuSurface.font(size: 11))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.borderless)
                .help(L.zh ? "编辑中转站" : "Edit provider")

                Button(action: onDeleteProvider) {
                    Image(systemName: "trash")
                        .font(MenuSurface.font(size: 10))
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
            }

            if provider.usesChatCompletionsGateway {
                HStack(spacing: 6) {
                    Text(L.providerChatModeTitle)
                        .font(MenuSurface.font(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(L.providerReviewCompatibility, action: onReviewCompatibility)
                        .buttonStyle(.borderless)
                        .font(MenuSurface.font(size: 10))
                }
                .padding(.leading, 14)
            }

            ForEach(provider.accounts) { account in
                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(height: 1)
                HStack(spacing: 6) {
                    let state = traffic(account)
                    state.indicator
                    Text(account.label)
                        .font(MenuSurface.font(size: 11, weight: state == .current ? .semibold : .regular, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)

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
                .fill(self.graphite)
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}
