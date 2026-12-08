import CoreText
import SwiftUI

// MARK: - RankGlyph

/// A chart rank, drawn from its own outline so the numeral lands on the corner of the artwork.
///
/// `Text` is laid out on a font's line box, not on its ink: `Futura` at 76 pt carries a left side bearing
/// and a descent's worth of empty space under every digit, so a padded `Text` sits a few points inside the
/// artwork no matter which insets it is given — and by a different amount for each digit, since "1" has a
/// far wider bearing than "3". Parsing the glyph outlines and framing the canvas to their own bounding box
/// puts the ink — every character of it — on the left and bottom edges, flush.
///
/// Filled with the page's own background and carrying no shadow, the numeral reads as a shape cut out of
/// the picture rather than a badge laid over it.
struct RankGlyph: View {
    let rank: Int
    let colour: Color
    var size: CGFloat = 76

    var body: some View {
        let path = RankGlyphOutline.path(for: "\(self.rank)")

        Canvas { context, _ in
            guard let path else { return }
            context.fill(path, with: .color(self.colour))
        }
        .frame(width: path?.boundingRect.width ?? 0, height: path?.boundingRect.height ?? 0)
        .allowsHitTesting(false)
        .accessibilityLabel(Text("Rank \(self.rank)"))
    }
}

// MARK: - RankGlyphOutline

/// The numeral's outlines, in a frame of their own.
enum RankGlyphOutline {
    /// macOS's geometric face: single-width, circular forms.
    static let fontName = "Futura-Bold"

    /// `Futura-Bold` at 76 pt: a single digit is about 60 pt of ink in a 160 pt artwork.
    static let fontSize: CGFloat = 76

    /// The glyphs of `text`, flipped into a y-down frame whose origin is the ink's bottom-left corner —
    /// so the path touches all four edges of its bounding box, which is what the rank's canvas frames to.
    static func path(for text: String, size: CGFloat = RankGlyphOutline.fontSize) -> Path? {
        let font = CTFontCreateWithName(Self.fontName as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [.font: font as NSFont])
        let line = CTLineCreateWithAttributedString(attributed)

        let glyphs = CGMutablePath()
        for case let run as CTRun in CTLineGetGlyphRuns(line) as NSArray {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }

            var runGlyphs = [CGGlyph](repeating: 0, count: count)
            var runPositions = [CGPoint](repeating: .zero, count: count)
            let range = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, range, &runGlyphs)
            CTRunGetPositions(run, range, &runPositions)

            for index in 0 ..< count {
                guard let glyph = CTFontCreatePathForGlyph(font, runGlyphs[index], nil) else { continue }
                glyphs.addPath(glyph, transform: CGAffineTransform(
                    translationX: runPositions[index].x,
                    y: runPositions[index].y
                ))
            }
        }

        let ink = glyphs.boundingBoxOfPath
        guard ink.width > 0, ink.height > 0 else { return nil }

        // Core Text's origin is the baseline on an upward y axis; SwiftUI's is the top-left on a downward
        // one. Flip, then move the ink's own bounding box onto the origin.
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -ink.minX, ty: ink.maxY)
        guard let placed = glyphs.copy(using: &flip) else { return nil }
        return Path(placed)
    }
}

#Preview {
    HStack(spacing: 12) {
        RankGlyph(rank: 1, colour: .white)
        RankGlyph(rank: 22, colour: .white)
        RankGlyph(rank: 333, colour: .white)
    }
    .padding()
    .background(.black)
}
