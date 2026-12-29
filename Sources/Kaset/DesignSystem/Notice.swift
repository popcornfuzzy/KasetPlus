import SwiftUI

/// The app's small glass capsule notice at the top of the window.
///
/// Two variants share this one component:
/// - a status line: an icon and a message (`OfflineBanner`);
/// - a toast: an icon, a message and an optional undo pill and close button (`ToastView`).
///
/// Both use Liquid Glass so they read the same over any page.
@available(macOS 26.0, *)
struct KasetNotice<Trailing: View>: View {
    let icon: String
    let message: String
    let trailing: Trailing

    init(icon: String, message: String, @ViewBuilder trailing: () -> Trailing) {
        self.icon = icon
        self.message = message
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: self.icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            Text(self.message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            self.trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }
}

@available(macOS 26.0, *)
extension KasetNotice where Trailing == EmptyView {
    /// The status-line variant: no trailing controls.
    init(icon: String, message: String) {
        self.init(icon: icon, message: message) { EmptyView() }
    }
}
