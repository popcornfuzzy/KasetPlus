import SwiftUI
import Testing
@testable import Kaset

/// Pins the look of every surface that draws `SyncedLyricsDisplayView`.
///
/// The sheet is one implementation — clock, scroll, line changes, karaoke fill — and the palette is
/// meant to be the *only* thing a surface changes about it. That makes these numbers the surfaces'
/// look rather than an implementation detail, so they are asserted here in full: a change to either
/// palette has to be a deliberate edit to this file, not a side effect of a refactor.
///
/// The line *sizes* are part of this too (`lineFontSize`), except for the Now Playing column's lyric
/// page, which passes its own size over the palette's — see ``LyricsSurfaceSizeTests``.
@Suite("Lyrics sheet palette")
@MainActor
struct LyricsSheetPaletteTests {
    /// The panel's sheet: the app's own colours at reading size. Also what the Now Playing column's
    /// preview card and lyric page get, the page overriding only the size.
    @Test("the panel's palette is unchanged")
    func panelPaletteIsPinned() {
        let pinned = LyricsSheetPalette(
            leadColor: .primary,
            backgroundVocalColor: .secondary,
            dotColor: .primary,
            creditColor: .secondary,
            lineFontSize: 16,
            backgroundFontScale: 1,
            backgroundFontInset: -2,
            lineSpacing: 2,
            stackingSpacing: 2,
            rowSpacing: 0,
            rowVerticalPadding: 5,
            topSpacer: 60,
            bottomSpacer: 120,
            horizontalPadding: 16,
            trailingPadding: 0,
            gapLineSpacing: 2,
            dotSize: 7,
            dotSpacing: 5,
            dotLift: 2.8,
            dotsVerticalPadding: 7,
            alignsContentToSingerEdge: false,
            fixesLineSize: true,
            highlightsHoveredRows: false,
            startsLyricsPollOnAppear: true
        )

        #expect(LyricsSheetPalette.panel == pinned)
    }

    /// The fullscreen player's sheet: white over artwork at 36 pt, its rows receding out of focus and
    /// lifting under the pointer.
    @Test("the fullscreen player's palette is unchanged")
    func fullscreenPaletteIsPinned() {
        let pinned = LyricsSheetPalette(
            leadColor: .white,
            backgroundVocalColor: .white.opacity(0.55),
            dotColor: .white,
            creditColor: .white.opacity(0.55),
            lineFontSize: 36,
            backgroundFontScale: 0.62,
            backgroundFontInset: 0,
            lineSpacing: 2,
            stackingSpacing: 6,
            rowSpacing: 18,
            rowVerticalPadding: 0,
            topSpacer: 28,
            bottomSpacer: 84,
            horizontalPadding: 0,
            trailingPadding: 16,
            gapLineSpacing: 18,
            dotSize: 13,
            dotSpacing: 9,
            dotLift: 5.2,
            dotsVerticalPadding: 13,
            alignsContentToSingerEdge: true,
            fixesLineSize: false,
            highlightsHoveredRows: true,
            startsLyricsPollOnAppear: false
        )

        #expect(LyricsSheetPalette.fullscreen == pinned)
    }

    /// Everything the two surfaces were allowed to differ in before they shared a row, one assertion
    /// each, so a value that quietly converged on the other surface's is named rather than compared.
    @Test("the surfaces keep every difference they had")
    func surfacesKeepTheirOwnLook() {
        let panel = LyricsSheetPalette.panel
        let player = LyricsSheetPalette.fullscreen

        // Text: size, colour, and the backing vocal's own size and colour.
        #expect(panel.lineFontSize == 16)
        #expect(player.lineFontSize == 36)
        #expect(panel.leadColor == .primary)
        #expect(player.leadColor == .white)
        #expect(panel.backgroundVocalColor == .secondary)
        #expect(player.backgroundVocalColor == .white.opacity(0.55))
        #expect(panel.backgroundFontScale == 1)
        #expect(player.backgroundFontScale == 0.62)
        #expect(panel.backgroundFontInset == -2)
        #expect(player.backgroundFontInset == 0)

        // Line metrics: the panel pads each row, the player spaces its stack.
        #expect(panel.rowSpacing == 0)
        #expect(player.rowSpacing == 18)
        #expect(panel.rowVerticalPadding == 5)
        #expect(player.rowVerticalPadding == 0)
        #expect(panel.stackingSpacing == 2)
        #expect(player.stackingSpacing == 6)
        #expect(panel.gapLineSpacing == 2)
        #expect(player.gapLineSpacing == 18)

        // The sheet's own air, including the player's asymmetric trailing inset for a duet.
        #expect(panel.topSpacer == 60)
        #expect(player.topSpacer == 28)
        #expect(panel.bottomSpacer == 120)
        #expect(player.bottomSpacer == 84)
        #expect(panel.horizontalPadding == 16)
        #expect(player.horizontalPadding == 0)
        #expect(panel.trailingPadding == 0)
        #expect(player.trailingPadding == 16)

        // Pause dots.
        #expect(panel.dotSize == 7)
        #expect(player.dotSize == 13)
        #expect(panel.dotSpacing == 5)
        #expect(player.dotSpacing == 9)
        #expect(panel.dotLift == 2.8)
        #expect(player.dotLift == 5.2)
        #expect(panel.dotsVerticalPadding == 7)
        #expect(player.dotsVerticalPadding == 13)
        #expect(panel.dotColor == .primary)
        #expect(player.dotColor == .white)

        // Pointer and the two alignment rules the shared row used to get wrong.
        #expect(panel.highlightsHoveredRows == false)
        #expect(player.highlightsHoveredRows == true)
        #expect(panel.alignsContentToSingerEdge == false)
        #expect(player.alignsContentToSingerEdge == true)
        #expect(panel.fixesLineSize == true)
        #expect(player.fixesLineSize == false)

        // Air at the foot of the sheet, and who owns the lyrics poll.
        #expect(panel.creditColor == .secondary)
        #expect(player.creditColor == .white.opacity(0.55))
        #expect(panel.startsLyricsPollOnAppear == true)
        #expect(player.startsLyricsPollOnAppear == false)

        #expect(panel != player)
    }
}

/// The one surface that draws the shared sheet at a size of its own rather than its palette's.
@Suite("Lyrics surface sizes")
@MainActor
struct LyricsSurfaceSizeTests {
    @Test("the column's lyric page keeps its own larger size")
    func lyricsPageDrawsLarger() {
        #expect(SettingsManager.nowPlayingSidebarLyricsFontSizeDefault == 20)
        #expect(SettingsManager.clampedNowPlayingSidebarLyricsFontSize(20) == 20)
        #expect(SettingsManager.clampedNowPlayingSidebarLyricsFontSize(999) == 32)
        #expect(SettingsManager.clampedNowPlayingSidebarLyricsFontSize(1) == 14)
        #expect(SettingsManager.clampedNowPlayingSidebarLyricsFontSize(.nan) == 20)
        #expect(SettingsManager.nowPlayingSidebarLyricsFontSizeDefault > Double(SyncedLyricsDisplayView.defaultLineFontSize))
        // The page still uses the panel's look; only the size is its own.
        #expect(SyncedLyricsDisplayView.defaultLineFontSize == LyricsSheetPalette.panel.lineFontSize)
    }

    /// The page insets the sheet itself (`lyricsPagePadding`), so its palette carries no inset. It used
    /// to take the panel's 16 through a `horizontalPadding:` argument the sheet never read, and padded
    /// every line a second time inside the page's own 18.
    @Test("the column's lyric page takes the page's inset and adds none of its own")
    func lyricsPageHasNoInsetOfItsOwn() {
        let page = LyricsSheetPalette.lyricsPage

        #expect(page.horizontalPadding == 0)
        #expect(page.trailingPadding == 0)
        #expect(NowPlayingSidebarLayout.lyricsPagePadding == 18)

        // Only the inset is the page's own: everything else is the panel's sheet.
        #expect(page.lineFontSize == LyricsSheetPalette.panel.lineFontSize)
        #expect(page.rowVerticalPadding == LyricsSheetPalette.panel.rowVerticalPadding)
        #expect(page.topSpacer == LyricsSheetPalette.panel.topSpacer)
        #expect(page.bottomSpacer == LyricsSheetPalette.panel.bottomSpacer)

        // The three surfaces' insets side by side, so one that drifts to a neighbour is named here.
        #expect(LyricsSheetPalette.panel.horizontalPadding == 16)
        #expect(LyricsSheetPalette.panel.trailingPadding == 0)
        #expect(LyricsSheetPalette.fullscreen.horizontalPadding == 0)
        #expect(LyricsSheetPalette.fullscreen.trailingPadding == 16)
    }
}
