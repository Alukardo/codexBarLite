import AppKit
import SwiftUI

struct ResetCreditItemRow: View {
    let item: RateLimitResetCreditItem
    let now: Date
    let onUse: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.accountLabel)
                    .font(MenuSurface.font(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(RateLimitResetCreditPresentation.relativeExpiry(item.expiresAt, now: self.now))
                    .font(MenuSurface.font(size: 9))
                    .monospacedDigit()
                    .foregroundColor(
                        item.remaining(now: self.now) <= RateLimitResetCreditPolicy.badgeHorizon
                            ? .orange
                            : .secondary
                    )
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: self.onUse) {
                Text(L.resetCreditUse)
                    .font(MenuSurface.font(size: 10, weight: .medium))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(height: 34, alignment: .leading)
    }
}
