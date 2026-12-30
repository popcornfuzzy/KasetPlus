import SwiftUI

/// The app's state view for an empty, error or loading surface: an icon or spinner, a title, an
/// optional message and optional actions.
///
/// Two variants: the default (a page) and `compact` (a narrow surface, such as the sidebar
/// preview). `LyricsStateView` and `ErrorView` both draw through this view.
@available(macOS 26.0, *)
struct KasetStateView<Actions: View>: View {
    let icon: String?
    let title: String
    let message: String?
    var isLoading: Bool = false
    var compact: Bool = false
    let actions: Actions

    init(
        icon: String?,
        title: String,
        message: String? = nil,
        isLoading: Bool = false,
        compact: Bool = false,
        @ViewBuilder actions: () -> Actions
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.isLoading = isLoading
        self.compact = compact
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: self.compact ? Spacing.s : Spacing.m) {
            if self.isLoading {
                // Pure SwiftUI spinner: the AppKit-backed `ProgressView` crashes inside a layout
                // pass re-entered by a height change. This one draws no AppKit view.
                SidebarSpinner(side: self.compact ? 16 : 20)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: self.compact ? 26 : 40))
                    .foregroundStyle(.tertiary)
            }

            Text(self.title)
                .font(self.compact ? .subheadline : .headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let message {
                Text(message)
                    .font(self.compact ? .caption : .subheadline)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }

            self.actions
        }
        .padding(.horizontal, self.compact ? Spacing.m : Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@available(macOS 26.0, *)
extension KasetStateView where Actions == EmptyView {
    /// A state with no action buttons.
    init(
        icon: String?,
        title: String,
        message: String? = nil,
        isLoading: Bool = false,
        compact: Bool = false
    ) {
        self.init(
            icon: icon,
            title: title,
            message: message,
            isLoading: isLoading,
            compact: compact
        ) { EmptyView() }
    }
}
