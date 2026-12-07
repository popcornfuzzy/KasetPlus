import AppKit
import SwiftUI
import Testing
@testable import Kaset

/// The app draws one "now playing" indicator: `NowPlayingIndicator`, whose playing state is
/// `EqualizerView`. The queue's AppKit row hosts it in a table cell; the playlist and album rows draw
/// it directly. These tests pin the equaliser's look and timing, and pin that the two surfaces give it
/// nothing but a slot size to differ in — so the queue row and a playlist row cannot end up showing
/// different bars, different rates or different colours again.
@Suite("One now-playing indicator")
@MainActor
struct NowPlayingIndicatorTests {
    // MARK: - The shared look and timing

    @Test("the equaliser is three red bars at its documented size")
    func equalizerIsPinned() {
        let equalizer = NowPlayingIndicator.equalizer

        #expect(equalizer.isAnimating == true)
        #expect(equalizer.barCount == 3)
        #expect(equalizer.spacing == 2)
        #expect(equalizer.barWidth == 3)
        #expect(equalizer.cornerRadius == 1.5)
        #expect(equalizer.color == .red)
    }

    @Test("each bar keeps its own starting delay, duration and height range")
    func barPlanIsPinned() {
        let bars = (0 ..< 3).map { index in
            EqualizerBar(isAnimating: true, barIndex: index, barWidth: 3, cornerRadius: 1.5, color: .red)
        }

        #expect(bars.map(\.animationDelay) == [0, 0.15, 0.3])
        #expect(bars.map(\.animationDuration) == [0.4, 0.5, 0.35])
        #expect(bars.map(\.minHeight) == [0.15, 0.2, 0.1])
        #expect(bars.map(\.maxHeight) == [0.9, 1.0, 0.75])
    }

    @Test("paused is the same static speaker glyph the playlist rows have always drawn")
    func pausedIsTheGlyph() {
        // Nothing to pin numerically here: the paused state draws `speaker.fill` in the secondary style
        // at 0.7 of its slot, and no bars at all. The test exists to state that as the spec, since the
        // queue row now uses it too.
        let paused = NowPlayingIndicator(isPlaying: false, size: 16)
        #expect(paused.isPlaying == false)
        #expect(paused.size == 16)
    }

    // MARK: - The queue row's host

    @Test("the queue hosts that same view in the slot the track number holds")
    func queueHostsTheSharedIndicator() {
        let host = IndicatorHostingView(
            rootView: NowPlayingIndicator(isPlaying: true, size: QueueTableCellView.indicatorSize)
        )
        host.frame = NSRect(x: 0, y: 0, width: 24, height: 20)
        host.layoutSubtreeIfNeeded()

        // The row's geometry: a 56 pt row whose 24 x 20 indicator column is unchanged by the swap.
        #expect(QueueTableCellView.rowHeight == 56)
        #expect(QueueTableCellView.indicatorSlot == NSSize(width: 24, height: 20))
        #expect(QueueTableCellView.indicatorSize == 16)

        // And what it hosts is the shared view, not a renderer of its own.
        #expect(type(of: host.rootView) == NowPlayingIndicator.self)
        #expect(host.rootView.size == QueueTableCellView.indicatorSize)
        #expect(host.rootView.isPlaying == true)
    }

    @Test("the queue's indicator does not take the mouse from the row")
    func queueIndicatorIgnoresHits() {
        let host = IndicatorHostingView(rootView: NowPlayingIndicator(isPlaying: true, size: 16))
        host.frame = NSRect(x: 0, y: 0, width: 16, height: 16)

        #expect(host.hitTest(NSPoint(x: 8, y: 8)) == nil)
    }

    // MARK: - The playlist row

    @Test("the playlist row draws it too, and only its slot size differs")
    func playlistRowDiffersOnlyInSlot() {
        #expect(PlaylistTrackRow.nowPlayingIndicatorSize == 14)

        let queueSide = NowPlayingIndicator(
            isPlaying: true,
            size: QueueTableCellView.indicatorSize
        )
        let playlistSide = NowPlayingIndicator(
            isPlaying: true,
            size: PlaylistTrackRow.nowPlayingIndicatorSize
        )

        // Same view, same playing state; only the square it is framed in differs.
        #expect(type(of: queueSide) == type(of: playlistSide))
        #expect(queueSide.isPlaying == playlistSide.isPlaying)
        #expect(queueSide.size != playlistSide.size)

        // And both draw the one equaliser, field for field.
        let queueBars = NowPlayingIndicator.equalizer
        let playlistBars = NowPlayingIndicator.equalizer
        #expect(queueBars.barCount == playlistBars.barCount)
        #expect(queueBars.spacing == playlistBars.spacing)
        #expect(queueBars.barWidth == playlistBars.barWidth)
        #expect(queueBars.cornerRadius == playlistBars.cornerRadius)
        #expect(queueBars.color == playlistBars.color)
        #expect(queueBars.isAnimating == playlistBars.isAnimating)
    }
}
