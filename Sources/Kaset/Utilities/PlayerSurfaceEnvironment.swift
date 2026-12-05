import SwiftUI

extension EnvironmentValues {
    /// Whether the real player WebView may be mounted.
    ///
    /// On everywhere the app runs. The offscreen harness (`KasetHarness`) turns it off: mounting
    /// `PersistentPlayerView` creates the shared `WKWebView` and loads music.youtube.com, which would
    /// turn a unit test into an integration test against the real site — the one thing a test that
    /// must not reach the network, the account or the Keychain cannot afford.
    @Entry var playerSurfaceEnabled: Bool = true
}
