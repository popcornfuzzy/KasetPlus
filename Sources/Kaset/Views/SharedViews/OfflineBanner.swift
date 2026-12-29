import SwiftUI

// MARK: - OfflineBanner

/// A slim, non-blocking notice that the network is gone.
///
/// Pages keep whatever they last loaded underneath it, so a brief drop does not replace the reader's
/// library or feed with an error screen.
@available(macOS 26.0, *)
struct OfflineBanner: View {
    @State private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        Group {
            if !self.networkMonitor.isConnected {
                KasetNotice(icon: "wifi.slash", message: String(localized: "You're offline. Showing saved content."))
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: self.networkMonitor.isConnected)
    }
}
