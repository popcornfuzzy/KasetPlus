import AppKit
import Testing
@testable import Kaset

/// The queue row's greys, against the system ones they replace.
///
/// The row is drawn inside the Now Playing sidebar's material, whose content lives in a **vibrant**
/// appearance. Measured on this Mac, `secondaryLabelColor` under `VibrantLight` lands as a grey of 0.43
/// and `tertiaryLabelColor` as 0.70 — so the artist, the track number and the duration were drawn in
/// near-background greys, which is the washed-out row these tests are about (the same numbers are in
/// `EmphasizedMaterialView`'s table, and the fix follows `Sidebar.rowForeground(for:)`).
///
/// The values are compared **as they land on the panel**, since the system colours arrive with alpha in
/// the plain appearances: a colour is layered over a light or a dark material and the result is what the
/// reader sees. Under `VibrantLight` the queue's artist lands at 0.19 against the system's 0.43, and under
/// `VibrantDark` at 0.82 against 0.41 — darker than the system in light mode, lighter in dark, in all four
/// appearances.
@Suite(.serialized)
@MainActor
struct QueueRowTextColorTests {
    private static let lightMaterial: CGFloat = 0.95
    private static let darkMaterial: CGFloat = 0.12
    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .vibrantLight, .vibrantDark]

    /// The colour as it lands on a panel of `background`, in `appearance`, or nil if it cannot be resolved.
    private func painted(
        _ color: NSColor,
        over background: CGFloat,
        in appearance: NSAppearance
    ) -> CGFloat? {
        var result: CGFloat?
        appearance.performAsCurrentDrawingAppearance {
            guard let gray = color.usingColorSpace(.genericGray) else { return }
            let alpha = gray.alphaComponent
            result = gray.whiteComponent * alpha + background * (1 - alpha)
        }
        return result
    }

    /// Two landed greys are the same colour when they are within a shade of each other.
    ///
    /// A tolerance rather than `==`: one of the two paths goes through a `CGColor` and back, which is not
    /// required to round-trip to the same floating-point white. The greys this file is about are three
    /// tenths of a shade apart, so a hundredth is a comparison and not a fudge.
    private func sameShade(_ lhs: CGFloat?, _ rhs: CGFloat?) -> Bool {
        guard let lhs, let rhs else { return false }
        return abs(lhs - rhs) < 0.01
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        var found: [NSTextField] = []
        if let field = view as? NSTextField { found.append(field) }
        for subview in view.subviews {
            found.append(contentsOf: self.textFields(in: subview))
        }
        return found
    }

    private func field(_ text: String, in view: NSView) -> NSTextField? {
        self.textFields(in: view).first { $0.stringValue == text }
    }

    private func indicatorHost(in view: NSView) -> IndicatorHostingView? {
        if let host = view as? IndicatorHostingView { return host }
        for subview in view.subviews {
            if let found = self.indicatorHost(in: subview) { return found }
        }
        return nil
    }

    private func configuredCell(
        appearance: NSAppearance,
        isCurrentTrack: Bool = false,
        isPlaying: Bool = false,
        index: Int = 0
    ) -> QueueTableCellView {
        let cell = QueueTableCellView(frame: NSRect(x: 0, y: 0, width: 350, height: 56))
        cell.appearance = appearance
        cell.configure(
            song: TestFixtures.makeSong(id: "video-1", title: "Song", artistName: "Artist", artistId: "UC1"),
            index: index,
            isCurrentTrack: isCurrentTrack,
            isPlaying: isPlaying,
            actions: QueueCellActions(onPlay: {})
        )
        return cell
    }

    @Test("Every appearance answers which side of the line it draws on")
    func appearanceKnowsItsScheme() throws {
        // `bestMatch(from:)` is what a dynamic colour's provider is asked, so a vibrant appearance has to
        // answer with the scheme underneath it rather than falling through to light.
        let aqua = try #require(NSAppearance(named: .aqua))
        let darkAqua = try #require(NSAppearance(named: .darkAqua))
        let vibrantLight = try #require(NSAppearance(named: .vibrantLight))
        let vibrantDark = try #require(NSAppearance(named: .vibrantDark))

        #expect(aqua.isDark == false)
        #expect(darkAqua.isDark)
        #expect(vibrantLight.isDark == false)
        #expect(vibrantDark.isDark)
    }

    @Test("Light mode draws the queue's greys darker than the system's, dark mode lighter")
    func queueGreysBeatTheSystemOnes() throws {
        for name in Self.appearances {
            let appearance = try #require(NSAppearance(named: name))
            let background = appearance.isDark ? Self.darkMaterial : Self.lightMaterial
            let wantsDarker = !appearance.isDark

            for (ours, system) in [
                (QueueRowTextColor.artist, NSColor.secondaryLabelColor),
                (QueueRowTextColor.detail, NSColor.tertiaryLabelColor),
            ] {
                let mine = try #require(self.painted(ours, over: background, in: appearance))
                let theirs = try #require(self.painted(system, over: background, in: appearance))
                let message = "\(name.rawValue): ours \(mine) vs the system's \(theirs)"

                if wantsDarker {
                    #expect(mine < theirs, "not darker — \(message)")
                } else {
                    #expect(mine > theirs, "not lighter — \(message)")
                }
            }
        }
    }

    @Test("The artist line keeps more contrast than the number, the duration and the resting waveform")
    func theTwoGreysAreOrdered() throws {
        for name in Self.appearances {
            let appearance = try #require(NSAppearance(named: name))
            let background = appearance.isDark ? Self.darkMaterial : Self.lightMaterial
            let artist = try #require(self.painted(QueueRowTextColor.artist, over: background, in: appearance))
            let detail = try #require(self.painted(QueueRowTextColor.detail, over: background, in: appearance))

            // Both pull away from the material, the artist a little further than the rest of the row.
            if appearance.isDark {
                #expect(artist > detail && detail > background, "\(name.rawValue)")
            } else {
                #expect(artist < detail && detail < background, "\(name.rawValue)")
            }
        }
    }

    @Test("A row draws its artist, duration and number in the queue's greys")
    func rowsDrawTheQueueGreys() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let background = appearance.isDark ? Self.darkMaterial : Self.lightMaterial

            // A row that is not playing: the number is drawn in the indicator column.
            let cell = self.configuredCell(appearance: appearance, index: 4)
            let artist = try #require(self.field("Artist", in: cell))
            let duration = try #require(self.field("3:00", in: cell))
            let number = try #require(self.field("5", in: cell))

            for (field, color) in [
                (artist, QueueRowTextColor.artist),
                (duration, QueueRowTextColor.detail),
                (number, QueueRowTextColor.detail),
            ] {
                let drawn = try #require(field.textColor)
                #expect(
                    self.sameShade(
                        self.painted(drawn, over: background, in: appearance),
                        self.painted(color, over: background, in: appearance)
                    ),
                    "\(name.rawValue): \"\(field.stringValue)\" is not drawn in the queue's grey"
                )
            }
        }
    }

    @Test("The playing row draws the shared indicator in place of its number")
    func theCurrentRowShowsTheSharedIndicator() throws {
        let appearance = try #require(NSAppearance(named: .darkAqua))
        let cell = self.configuredCell(appearance: appearance, isCurrentTrack: true, isPlaying: true)

        let host = try #require(self.indicatorHost(in: cell))
        #expect(type(of: host.rootView) == NowPlayingIndicator.self)
        #expect(host.rootView.isPlaying)
        // The number it replaces is not drawn beside it.
        #expect(self.field("1", in: cell)?.isHidden ?? true)
    }

    @Test("Switching the appearance repaints the row's tint, which holds a resolved colour")
    func appearanceSwitchRepaintsTheRowTint() throws {
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        let cell = self.configuredCell(appearance: light, isCurrentTrack: true, isPlaying: false)
        let inLight = try #require(cell.layer?.backgroundColor)
        cell.appearance = dark
        let inDark = try #require(cell.layer?.backgroundColor)

        #expect(inLight != inDark, "the row kept the light appearance's tint")

        // And the dark row's tint is the red wash resolved in the dark appearance, not the light one's.
        var expected: CGColor?
        dark.performAsCurrentDrawingAppearance {
            expected = NSColor.systemRed.withAlphaComponent(0.1).cgColor
        }
        let expectedComponents = try #require(expected.flatMap { NSColor(cgColor: $0) })
            .usingColorSpace(.sRGB)
        let actualComponents = try #require(NSColor(cgColor: inDark)).usingColorSpace(.sRGB)
        let drift = abs(
            (expectedComponents?.redComponent ?? 0) - (actualComponents?.redComponent ?? 1)
        )
        #expect(drift < 0.02, "the repainted tint is not the appearance's own red wash")
    }
}
