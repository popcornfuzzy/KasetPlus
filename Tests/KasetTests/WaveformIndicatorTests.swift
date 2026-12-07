import AppKit
import SwiftUI
import Testing
@testable import Kaset

/// The app had two "now playing" indicators: the queue row's `WaveformView` and a SwiftUI equaliser
/// the playlist and album rows drew. They animated different heights at different rates, and the
/// paused state was a speaker glyph in one and resting bars in the other. The playlist rows now host
/// the queue's view; these tests pin the queue's numbers and prove the second host builds the same
/// thing, driving it the same way, so they cannot drift apart again.
@Suite("Now playing indicator")
@MainActor
struct WaveformIndicatorTests {
    // MARK: - The queue's indicator

    @Test("the queue's indicator is three bars at its documented size")
    func queueRenderingIsPinned() {
        let rendering = WaveformView.rendering

        #expect(rendering.barCount == 3)
        #expect(rendering.barWidth == 3)
        #expect(rendering.barSpacing == 2)
        #expect(rendering.cornerRadius == 1)
        #expect(rendering.peakHeights == [12, 14, 10])
        #expect(rendering.floorHeight == 4)
        #expect(rendering.restHeight == 8)
        #expect(rendering.roundTripDurations == [1.6, 2.1, 1.25])
    }

    @Test("the queue's indicator lays those bars out, centred and at rest")
    func queueLaysOutItsBars() {
        let view = WaveformView(frame: NSRect(x: 0, y: 0, width: 24, height: 16))
        let bars = view.layer?.sublayers ?? []

        #expect(bars.count == WaveformView.rendering.barCount)
        #expect(bars.allSatisfy { $0.frame.width == WaveformView.rendering.barWidth })
        #expect(bars.allSatisfy { $0.frame.height == WaveformView.rendering.restHeight })
        #expect(bars.allSatisfy { $0.cornerRadius == WaveformView.rendering.cornerRadius })
        #expect(bars.allSatisfy { $0.frame.midY == view.bounds.midY })
        // 3 bars of 3 pt with 2 pt between them, centred in the 24 pt slot the queue's row gives it.
        #expect(bars.map(\.frame.minX) == [5.5, 10.5, 15.5])
        // At rest, nothing moves.
        #expect(bars.allSatisfy { $0.animation(forKey: WaveformView.animationKey) == nil })
    }

    // MARK: - The animation

    @Test("the queue drives each bar on its own round trip, from floor to peak and back")
    func queueAnimationIsPinned() {
        let view = WaveformView(frame: NSRect(x: 0, y: 0, width: 24, height: 16))
        view.isAnimating = true
        let animations = Self.barAnimations(in: view)

        #expect(animations.count == 3)
        #expect(animations.map(\.duration) == [1.6, 2.1, 1.25])
        #expect(animations.map(\.floor) == [4, 4, 4])
        #expect(animations.map(\.peak) == [12, 14, 10])
        #expect(animations.allSatisfy { $0.repeatsForever })
        #expect(animations.allSatisfy { $0.timingFunction == CAMediaTimingFunction(name: .easeInEaseOut) })

        view.isAnimating = false
        #expect(Self.barAnimations(in: view).isEmpty)
    }

    // MARK: - The playlist row's host

    @Test("the playlist row hosts the queue's own indicator, sized as the row was")
    func playlistHostBuildsTheQueueIndicator() {
        let view = WaveformIndicator.makeWaveform(
            isAnimating: true,
            tint: WaveformIndicator.playingTint
        )

        // The same view type the queue's row adds, with the same numbers behind it.
        #expect(type(of: view) == WaveformView.self)
        #expect(view.frame.size == WaveformIndicator.size)
        #expect(view.layer?.sublayers?.count == WaveformView.rendering.barCount)
        #expect(view.layer?.sublayers?.allSatisfy { $0.frame.width == WaveformView.rendering.barWidth } == true)
    }

    @Test("a playlist row's indicator is drawn by the queue's renderer, not a second one")
    func playlistRowDrawsThroughTheSharedHost() {
        let host = NSHostingView(rootView: WaveformIndicator(isAnimating: true, tint: .systemRed))
        host.frame = NSRect(x: 0, y: 0, width: 14, height: 14)
        host.layoutSubtreeIfNeeded()

        let hosted = Self.waveforms(in: host)
        #expect(hosted.count == 1)
        #expect(hosted.first?.layer?.sublayers?.count == 3)
        #expect(hosted.first?.isAnimating == true)
    }

    @Test("in the playlist row's slot the bars centre inside it, as the queue's do in its own")
    func playlistSlotCentresTheBars() {
        let view = WaveformIndicator.makeWaveform(
            isAnimating: false,
            tint: .systemRed,
            size: NSSize(width: 14, height: 14)
        )
        let bars = view.layer?.sublayers ?? []

        #expect(bars.count == 3)
        // 13 pt of bars in a 14 pt slot: half a point either side, not the queue slot's 5.5.
        #expect(bars.map(\.frame.minX) == [0.5, 5.5, 10.5])
        #expect(bars.allSatisfy { $0.frame.height == 8 })
        #expect(bars.allSatisfy { $0.frame.midY == view.bounds.midY })
    }

    @Test("both hosts drive the bars the same way")
    func bothHostsDriveItTheSameWay() {
        let queue = WaveformView(frame: NSRect(x: 0, y: 0, width: 24, height: 16))
        queue.isAnimating = true

        let playlists = WaveformIndicator.makeWaveform(
            isAnimating: true,
            tint: WaveformIndicator.playingTint
        )

        let queueBars = Self.barAnimations(in: queue)
        let playlistBars = Self.barAnimations(in: playlists)
        #expect(playlistBars.count == queueBars.count)
        #expect(playlistBars.map(\.duration) == queueBars.map(\.duration))
        #expect(playlistBars.map(\.peak) == queueBars.map(\.peak))
        #expect(playlistBars.map(\.floor) == queueBars.map(\.floor))

        // And both stop together: pausing a track settles both at rest.
        queue.isAnimating = false
        playlists.isAnimating = false
        #expect(Self.barAnimations(in: queue).isEmpty)
        #expect(Self.barAnimations(in: playlists).isEmpty)
    }

    // MARK: - Helpers

    private struct BarAnimation {
        let duration: CFTimeInterval
        let floor: CGFloat
        let peak: CGFloat
        let repeatsForever: Bool
        let timingFunction: CAMediaTimingFunction?
    }

    private static func barAnimations(in view: WaveformView) -> [BarAnimation] {
        let bars = view.layer?.sublayers ?? []
        return bars.compactMap { bar -> BarAnimation? in
            guard let animation = bar.animation(forKey: WaveformView.animationKey) as? CAKeyframeAnimation,
                  let values = animation.values?.compactMap({ ($0 as? NSNumber)?.doubleValue }),
                  values.count == 3
            else { return nil }
            return BarAnimation(
                duration: animation.duration,
                floor: CGFloat(values[0]),
                peak: CGFloat(values[1]),
                repeatsForever: animation.repeatCount == .infinity,
                timingFunction: animation.timingFunction
            )
        }
    }

    private static func waveforms(in view: NSView) -> [WaveformView] {
        var found: [WaveformView] = []
        if let waveform = view as? WaveformView {
            found.append(waveform)
        }
        for subview in view.subviews {
            found.append(contentsOf: self.waveforms(in: subview))
        }
        return found
    }
}
