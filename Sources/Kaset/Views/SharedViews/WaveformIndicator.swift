import AppKit
import SwiftUI

// MARK: - WaveformIndicator

/// The queue row's "now playing" indicator, for anywhere else in the app that draws one.
///
/// It hosts ``WaveformView`` — the queue's own renderer — rather than drawing bars of its own, so the
/// queue row and a playlist or album row show the same indicator by construction: three bars, 3 pt
/// wide and 2 pt apart, rising to 12, 14 and 10 pt over round trips of 1.6, 2.1 and 1.25 s, on Core
/// Animation, centred on the accent-red when playing and held at rest when not. The numbers live in
/// `WaveformView.rendering`, and a test pins them.
///
/// This used to be a second implementation in SwiftUI (`EqualizerView`/`NowPlayingIndicator`), which
/// animated different heights at different rates and drew a static speaker glyph when paused.
@available(macOS 26.0, *)
struct WaveformIndicator: NSViewRepresentable {
    /// Whether the bars move: the track is playing.
    var isAnimating: Bool

    /// The bars' colour. The queue tints them red while playing and greys them at rest.
    var tint: NSColor = .systemRed

    /// The size the queue's row gives the indicator.
    static let size = NSSize(width: 24, height: 16)

    /// The size this host gives the view — the queue's, unless a caller has a narrower slot of its
    /// own. The bars centre themselves inside whatever they are given.
    var size: NSSize = WaveformIndicator.size

    /// The colours the queue's row uses: red while playing, the row's quieter grey at rest.
    static let playingTint: NSColor = .systemRed
    static var restingTint: NSColor { QueueRowTextColor.detail }

    func makeNSView(context: Context) -> WaveformView {
        let view = Self.makeWaveform(isAnimating: self.isAnimating, tint: self.tint, size: self.size)
        // The SwiftUI frame decides the size; the bars centre themselves inside it.
        view.translatesAutoresizingMaskIntoConstraints = true
        return view
    }

    func updateNSView(_ view: WaveformView, context: Context) {
        view.tintColor = self.tint
        if view.isAnimating != self.isAnimating {
            view.isAnimating = self.isAnimating
        }
    }

    /// A configured ``WaveformView``, built the way the queue row builds it — the one place a host
    /// learns the view's size, so the queue and this wrapper cannot configure it differently.
    static func makeWaveform(
        isAnimating: Bool,
        tint: NSColor,
        size: NSSize = WaveformIndicator.size
    ) -> WaveformView {
        let view = WaveformView(frame: NSRect(origin: .zero, size: size))
        view.tintColor = tint
        view.isAnimating = isAnimating
        return view
    }
}
