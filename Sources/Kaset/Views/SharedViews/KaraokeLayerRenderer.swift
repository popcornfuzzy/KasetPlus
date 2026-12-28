import Accelerate
import AppKit
import CoreText
import QuartzCore
import SwiftUI

// MARK: - KaraokeFlow

/// Greedy word flow shared by the SwiftUI layout (`KaraokeWordFlowLayout`) and the Core Animation
/// renderer, so the two cannot wrap a line differently.
enum KaraokeFlow {
    struct Row: Equatable {
        var indices: [Int] = []
        var width: CGFloat = 0
    }

    /// Greedy first-fit rows, matching what `Text` does with the same words as one string.
    static func rows(widths: [CGFloat], gaps: [CGFloat], maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()

        for index in widths.indices {
            let gap = gaps.indices.contains(index) ? gaps[index] : 0
            let needed = current.indices.isEmpty ? widths[index] : gap + widths[index]
            if !current.indices.isEmpty, current.width + needed > maxWidth {
                rows.append(current)
                current = Row()
            }

            current.width += current.indices.isEmpty ? widths[index] : needed
            current.indices.append(index)
        }

        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }

    /// The height of a block of rows.
    static func height(rowCount: Int, lineHeight: CGFloat, lineSpacing: CGFloat) -> CGFloat {
        CGFloat(rowCount) * lineHeight + CGFloat(max(0, rowCount - 1)) * lineSpacing
    }

    /// Where each word of a row starts, measured from the leading edge of the line's box.
    ///
    /// Right-to-left text starts at the trailing edge by its own script; a trailing-aligned row is
    /// shifted left by its own width so the row ends on the trailing edge while its words still read
    /// forwards. Identical to `KaraokeWordFlowLayout.placeSubviews`.
    static func origins(
        row: Row,
        widths: [CGFloat],
        gaps: [CGFloat],
        boundsWidth: CGFloat,
        isRightToLeft: Bool,
        isTrailingAligned: Bool
    ) -> [(index: Int, x: CGFloat)] {
        var pen = isRightToLeft
            ? boundsWidth
            : (isTrailingAligned ? boundsWidth - row.width : 0)
        var placements: [(index: Int, x: CGFloat)] = []
        placements.reserveCapacity(row.indices.count)

        for (position, index) in row.indices.enumerated() {
            if position > 0 {
                let gap = gaps.indices.contains(index) ? gaps[index] : 0
                pen += isRightToLeft ? -gap : gap
            }
            let width = widths.indices.contains(index) ? widths[index] : 0
            placements.append((index, isRightToLeft ? pen - width : pen))
            pen += isRightToLeft ? -width : width
        }
        return placements
    }
}

// MARK: - KaraokeLayerScene

/// One karaoke line as a Core Animation layer tree with its own timeline.
///
/// The tree is built once per line: each word is a set of text layers whose movement is a
/// `CAKeyframeAnimation` on that tree, and the tree is scrubbed by one number — the root layer's
/// `timeOffset` — on a container fixed at `speed = 0`. After build, no Swift runs per display frame
/// to draw anything: Core Animation evaluates the keyframes and composites the layers on the GPU.
///
/// Two looks are built here from the same measured layout:
/// - **Classic (`.appleMusic`)**: one masked lit copy per word, with a feathered gradient edge and a
///   blurred halo. The mask's two gradient stops move across the word's fill window.
/// - **Rich (`.braccato` and `.betterLyrics`)**: each word is one rasterized bitmap, with letters
///   cropped from it (`contentsRect`) while a wave makes them differ, a crisp moving band as the
///   swipe, each letter's own float/scale from
///   `RichLyricsAnimation.letterFloat`, the word's wobble from `RichLyricsAnimation.wobble`, and a
///   blurred bloom on its own opacity envelope. Braccato's line-synced words draw as staggered
///   per-word fades with the whole-word lift.
///
/// Text is rasterized **once per word** into a bitmap at the display's backing scale, not per frame
/// and not per layout pass. Word boxes and letter crops are snapped to the backing pixel grid.
/// Rows that are not live build a minimal static tree (`StaticRowState`): one plain text layer per
/// word and nothing else.
@available(macOS 26.0, *)
@MainActor
final class KaraokeLayerScene {
    /// How a row that is not being sung and will not move is drawn: one plain text layer per word
    /// in its final state, with no animations, masks, bloom or per-letter layers. The host builds
    /// this scene for finished and upcoming rows and the full animated tree only for the live row.
    enum StaticRowState: Equatable {
        case upcoming
        case previous
    }

    /// The root of the line's layer tree. Host it at the line's size and set its `timeOffset`
    /// through `setTime(_:)`; it stays at `speed = 0` so the clock is ours to scrub (seeking, pausing
    /// and the row hand-off are all just another `timeOffset`).
    let rootLayer: CALayer
    /// The size the line laid out at, given the width it was built for.
    let size: CGSize

    /// The lyric time, in milliseconds, that local time zero corresponds to. All keyframe begin
    /// times are positive offsets from it.
    let originMs: Double

    /// The position at which every animation on a rich line has finished and holds its settled
    /// values (Braccato holds the wobble's rest lift and the wave's settle). `nil` for styles whose
    /// settled frame is the ordinary frame at the clock's position.
    let settledTimeMs: Double?

    private let fontSize: CGFloat
    private let emphasis: Double
    private let showsGlow: Bool
    private let dimOpacity: Double
    private let lineHeight: CGFloat
    private let style: LyricsAnimationStyle
    private let timing: RichLyricsTiming
    private var wordLayers: [WordLayers] = []
    private var richWordLayers: [RichWordLayers] = []
    private var lineWordLayers: [LineWordLayers] = []

    /// One classic word's layers and the values needed to put them into a static state.
    ///
    /// The word's three plain states are separate layers, switched by discrete `hidden`
    /// keyframes instead of always compositing every copy: a dim word before it is sung, a
    /// gradient-masked lit copy crossing it, and a plain lit word once it is done. A finished
    /// word is therefore one unmasked image layer, and a sheet of settled words is nearly free.
    private struct WordLayers {
        let word: KaraokeWord
        let textWidth: CGFloat
        let isRightToLeft: Bool
        let fillMasks: [CAGradientLayer]
        let glowMask: CAGradientLayer?
        let glow: CALayer?
        let dimWord: CALayer
        let litBand: CALayer?
        let litPlain: CALayer
        let crest: CrestLayers?
    }

    /// The classic word's lifted crest: the word is cut into the cells the crest carries and the
    /// rest, and the crest is lifted while its swell is running (see `KaraokeWordView.lift`).
    private struct CrestLayers {
        let characters: [KaraokeCharacter]
        let characterWidths: [CGFloat]
        /// A mask is owned by one layer, so the dim and lit halves each carry their own pair.
        let baseMasks: [CAShapeLayer]
        let crestMasks: [CAShapeLayer]
        let crestContainers: [CALayer]
        /// Every masked box of the cut-out word, hidden whenever the word is at rest.
        let boxes: [CALayer]
    }

    /// One rich word's layers and the values needed to put them into a static state.
    ///
    /// The same three-state split as a classic word, plus the per-letter branch: whole-word
    /// layers draw the word whenever its letters are close enough in height to share one layer
    /// (`RichLyricsAnimation.sharedFloat`), and per-letter layers are switched in only while the
    /// letter wave makes them differ. Each letter crops its glyph out of the word's one bitmap
    /// with `contentsRect` (no cell mask), and switches between a dim, a band-masked, and a plain
    /// lit copy so a lit letter is one unmasked layer.
    private struct RichWordLayers {
        let word: KaraokeWord
        let textWidth: CGFloat
        /// Width of the word's letters (the box the SwiftUI pop scales about), or the text width
        /// when there are no measured letters.
        let contentWidth: CGFloat
        let textHeight: CGFloat
        let isRightToLeft: Bool
        let wobble: CALayer
        let uniform: CALayer
        let wordMask: CAGradientLayer
        let dimWord: CALayer
        let litBand: CALayer
        let litPlain: CALayer
        let lettersGroup: CALayer?
        let letters: [RichLetterLayers]
        let waves: [RichLyricsLetterWave]
        let glow: CALayer?
        let glowMask: CAGradientLayer?
    }

    private struct RichLetterLayers {
        let layer: CALayer
        let dim: CALayer
        let litMasked: CALayer
        let litPlain: CALayer
        let mask: CAGradientLayer
        let wave: RichLyricsLetterWave?
        let center: CGPoint
        /// The letter's cell as shares of the word's box, in reading order.
        let startShare: Double
        let endShare: Double
        /// Left edge of the cell in the word's box, in points.
        let cellLeft: CGFloat
        /// Width of the cell, in points.
        let cellWidth: CGFloat
    }

    /// One word of a line-synced rich line and the layers a static evaluation touches.
    private struct LineWordLayers {
        let word: KaraokeWord
        let container: CALayer
        let dim: CALayer
        let lit: CALayer
    }

    init(
        layout: KaraokeLineLayout,
        textColor: CGColor,
        width: CGFloat,
        lineSpacing: CGFloat,
        dimOpacity: Double,
        emphasis: Double,
        showsGlow: Bool,
        style: LyricsAnimationStyle = .appleMusic,
        timing: RichLyricsTiming = .standard,
        isTrailingAligned: Bool,
        isRightToLeft: Bool,
        scale: CGFloat,
        staticState: StaticRowState? = nil
    ) {
        self.fontSize = layout.fontSize
        self.emphasis = emphasis
        self.showsGlow = showsGlow
        self.dimOpacity = dimOpacity
        self.lineHeight = layout.lineHeight
        self.style = style
        self.timing = timing

        let rows = KaraokeFlow.rows(widths: layout.textWidths, gaps: layout.gaps, maxWidth: width)
        let height = KaraokeFlow.height(
            rowCount: rows.count,
            lineHeight: layout.lineHeight,
            lineSpacing: lineSpacing
        )
        let minStart = layout.words.map(\.fillStartMs).min() ?? 0
        self.originMs = minStart - 3000
        self.size = CGSize(width: width, height: max(height, 1))
        self.settledTimeMs = Self.settledTime(layout: layout, style: style, timing: timing)

        let root = CALayer()
        root.anchorPoint = .zero
        root.position = .zero
        root.bounds = CGRect(origin: .zero, size: self.size)
        root.masksToBounds = false
        root.speed = 0
        root.timeOffset = 0
        self.rootLayer = root

        let font = NSFont.systemFont(ofSize: layout.fontSize, weight: Self.nsWeight(for: layout.weight))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if let staticState {
            self.buildStatic(
                layout: layout,
                root: root,
                rows: rows,
                font: font,
                textColor: textColor,
                lineSpacing: lineSpacing,
                dimOpacity: dimOpacity,
                isTrailingAligned: isTrailingAligned,
                isRightToLeft: isRightToLeft,
                scale: scale,
                state: staticState
            )
        } else if style == .braccato || style == .betterLyrics {
            self.buildRich(
                layout: layout,
                root: root,
                rows: rows,
                font: font,
                textColor: textColor,
                lineSpacing: lineSpacing,
                dimOpacity: dimOpacity,
                isTrailingAligned: isTrailingAligned,
                isRightToLeft: isRightToLeft,
                scale: scale
            )
        } else {
            self.buildClassic(
                layout: layout,
                root: root,
                rows: rows,
                font: font,
                textColor: textColor,
                lineSpacing: lineSpacing,
                dimOpacity: dimOpacity,
                isTrailingAligned: isTrailingAligned,
                isRightToLeft: isRightToLeft,
                scale: scale
            )
        }
    }

    /// The settled time of a rich line: the latest moment any word's animation ends and holds.
    /// Only Braccato holds its settled lift (`RichLyricsTiming.settledLiftEm`); the classic style
    /// draws its settled frame at the clock's own position.
    private static func settledTime(
        layout: KaraokeLineLayout,
        style: LyricsAnimationStyle,
        timing: RichLyricsTiming
    ) -> Double? {
        guard style == .braccato else { return nil }
        if layout.isLineSynced {
            let hold = max(timing.wobbleDurationMs, timing.letterWaveDurationMs)
            return layout.words.map { $0.fillStartMs + hold }.max()
        }
        var latest: Double = -.infinity
        for (index, word) in layout.words.enumerated() {
            let waves = layout.letterWaves.indices.contains(index) ? layout.letterWaves[index] : []
            latest = max(latest, RichLyricsAnimation.settledTimeMs(for: word, waves: waves, timing: timing))
        }
        return latest.isFinite ? latest : nil
    }

    /// Sets the playback position the tree draws at. One property write: Core Animation evaluates
    /// every keyframe on the GPU from there.
    func setTime(_ displayTimeMs: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.rootLayer.timeOffset = max(0, (displayTimeMs - self.originMs) / 1000)
        CATransaction.commit()
    }

    /// The `beginTime` for an animation starting at `timeMs` on the paused root timeline.
    ///
    /// Core Animation reads a begin time of exactly `0` as "start now", not as timeline zero: the
    /// animation is then anchored to the root's `timeOffset` when it is first committed — the
    /// current playback position — instead of to the line's own origin. A 1 µs offset is
    /// imperceptible and keeps origin-anchored animations (the visibility switches) on the same
    /// timeline as every other animation in the tree. Without it, a row built while the line was
    /// already being sung kept its unsung dim state for seconds while the swipe band was hidden.
    private func timelineBegin(_ timeMs: Double) -> CFTimeInterval {
        let seconds = (timeMs - self.originMs) / 1000
        return seconds == 0 ? 0.000001 : seconds
    }

    // MARK: Static evaluation

    /// Puts a tree into the state it has at a playback position using the model values, with no
    /// animations involved. The live path never calls this — its state is the animations — so this
    /// is for offscreen tests and pixel comparisons, where `CALayer.render(in:)` reads model values
    /// and ignores animations.
    func applyStaticState(at displayTimeMs: Double, isSettled: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let settledBaseline = isSettled && self.timing.settledLiftEm == nil

        for entry in self.wordLayers {
            let fill = entry.word.fill(at: displayTimeMs)
            let points = Self.maskPoints(
                fill: fill,
                wordWidth: entry.textWidth,
                fontSize: self.fontSize,
                emphasis: self.emphasis,
                isRightToLeft: entry.isRightToLeft
            )
            for mask in entry.fillMasks {
                mask.startPoint = points.start
                mask.endPoint = points.end
            }
            if let glowMask = entry.glowMask {
                let padding = max(0, -(entry.glow?.position.x ?? 0))
                let mapped = Self.glowMaskPoints(
                    points,
                    wordWidth: entry.textWidth,
                    padding: padding,
                    maskWidth: glowMask.bounds.width
                )
                glowMask.startPoint = mapped.start
                glowMask.endPoint = mapped.end
            }
            let isFilling = fill > 0 && fill < 1
            if let crest = entry.crest {
                // While the word is being sung the cut-out boxes draw both copies; at rest the
                // plain one-layer states draw it instead.
                for box in crest.boxes {
                    box.isHidden = !isFilling
                }
                entry.dimWord.isHidden = fill > 0
                entry.litPlain.isHidden = fill < 1
                entry.litBand?.isHidden = true
                let frame = Self.classicCrestFrame(
                    characters: crest.characters,
                    characterWidths: crest.characterWidths,
                    word: entry.word,
                    textWidth: entry.textWidth,
                    isRightToLeft: entry.isRightToLeft,
                    fontSize: self.fontSize,
                    emphasis: self.emphasis,
                    at: displayTimeMs
                )
                let paths = Self.classicMaskPaths(
                    frame: frame?.frame,
                    width: entry.textWidth,
                    height: self.lineHeight
                )
                let lift = frame?.liftPoints ?? 0
                for shape in crest.baseMasks {
                    shape.path = paths.base
                }
                for shape in crest.crestMasks {
                    shape.path = paths.crest
                }
                for box in crest.crestContainers {
                    box.transform = CATransform3DMakeTranslation(0, lift, 0)
                }
            } else {
                entry.dimWord.isHidden = fill >= 1
                entry.litBand?.isHidden = !isFilling
                entry.litPlain.isHidden = fill < 1
            }
            if let glow = entry.glow {
                let strength = self.showsGlow && self.emphasis > 0
                    ? entry.word.glowStrength(at: displayTimeMs)
                    : 0
                glow.opacity = Float(0.5 * self.emphasis * strength)
                glow.isHidden = !isFilling || strength <= 0
            }
        }

        for entry in self.richWordLayers {
            let band = RichLyricsAnimation.band(for: entry.word, at: displayTimeMs, timing: self.timing)
            let points = Self.bandPoints(
                lit: band.lit,
                tail: band.tail,
                isRightToLeft: entry.isRightToLeft
            )
            let floats: [RichLyricsLetterFloat] = !settledBaseline && self.emphasis > 0
                ? entry.waves.enumerated().map { index, wave in
                    RichLyricsAnimation.letterFloat(
                        of: wave,
                        word: entry.word,
                        at: displayTimeMs,
                        timing: self.timing
                    )
                }
                : Array(repeating: .rest, count: entry.letters.count)
            let shared = entry.lettersGroup == nil || settledBaseline
                ? RichLyricsLetterFloat.rest
                : RichLyricsAnimation.sharedFloat(of: floats, fontSize: self.fontSize)
            let uniformMode = shared != nil
            let boxWidth = max(1, entry.textWidth)
            entry.uniform.isHidden = !uniformMode
            entry.lettersGroup?.isHidden = uniformMode
            entry.dimWord.isHidden = band.isFullyLit || !uniformMode
            entry.litBand.isHidden = band.isUnlit || band.isFullyLit || !uniformMode
            entry.litPlain.isHidden = !band.isFullyLit || !uniformMode
            entry.wordMask.startPoint = points.start
            entry.wordMask.endPoint = points.end
            if let shared {
                entry.uniform.transform = CATransform3DMakeTranslation(
                    0,
                    self.fontSize * CGFloat(shared.liftEm),
                    0
                )
            }
            for (index, letter) in entry.letters.enumerated() {
                let cellLit = band.lit >= letter.endShare
                let cellUnlit = band.tail <= letter.startShare
                letter.dim.isHidden = cellLit || uniformMode
                letter.litMasked.isHidden = cellUnlit || cellLit || uniformMode
                letter.litPlain.isHidden = !cellLit || uniformMode
                let cellWidth = max(0.001, letter.cellWidth)
                let localStart = (points.start.x * boxWidth - letter.cellLeft) / cellWidth
                let localEnd = (points.end.x * boxWidth - letter.cellLeft) / cellWidth
                letter.mask.startPoint = CGPoint(x: localStart, y: 0.5)
                letter.mask.endPoint = CGPoint(x: localEnd, y: 0.5)
                let value = floats.indices.contains(index) ? floats[index] : .rest
                letter.layer.transform = Self.letterTransform(
                    center: letter.center,
                    liftPoints: self.fontSize * CGFloat(value.liftEm),
                    scale: CGFloat(value.scale)
                )
            }
            let wobble = !settledBaseline && self.emphasis > 0
                ? RichLyricsAnimation.wobble(for: entry.word, at: displayTimeMs, timing: self.timing)
                : RichLyricsWobble.identity
            entry.wobble.transform = Self.wordTransform(
                center: CGPoint(x: entry.contentWidth / 2, y: entry.textHeight / 2),
                travelPoints: self.fontSize * CGFloat(wobble.travelEm),
                liftPoints: self.fontSize * CGFloat(wobble.liftEm),
                scaleX: CGFloat(wobble.scale)
            )
            if let glow = entry.glow {
                let strength = settledBaseline
                    ? 0
                    : RichLyricsAnimation.glow(
                        for: entry.word,
                        at: displayTimeMs,
                        timing: self.timing
                    )
                let opacity = self.timing.glowShrinksRadius
                    ? self.timing.glowOpacity * strength
                    : self.timing.glowOpacity * self.emphasis * strength
                glow.opacity = Float(opacity)
                glow.isHidden = !(strength > 0 && !band.isUnlit)
                if let glowMask = entry.glowMask {
                    let padding = max(0, -glow.position.x)
                    let mapped = Self.glowMaskPoints(
                        points,
                        wordWidth: entry.textWidth,
                        padding: padding,
                        maskWidth: glowMask.bounds.width
                    )
                    glowMask.startPoint = mapped.start
                    glowMask.endPoint = mapped.end
                }
            }
        }

        for entry in self.lineWordLayers {
            let appear = RichLyricsAnimation.lineFadeIn(
                for: entry.word,
                at: displayTimeMs,
                timing: self.timing
            )
            entry.dim.opacity = Float(appear < 1 ? self.dimOpacity : 0)
            entry.lit.opacity = Float(appear)
            let wobble = RichLyricsAnimation.wobble(for: entry.word, at: displayTimeMs, timing: self.timing)
            let liftEm = wobble.liftEm + Self.lineSyncedWaveLiftEm(
                word: entry.word,
                at: displayTimeMs,
                timing: self.timing
            )
            entry.container.transform = CATransform3DMakeTranslation(0, self.fontSize * CGFloat(liftEm), 0)
        }
    }

    // MARK: Static rows

    /// A row at rest: one rasterized word layer per word, dim while upcoming and lit (lifted by
    /// the settled lift when the style keeps one) once finished. No masks, bloom or animations.
    private func buildStatic(
        layout: KaraokeLineLayout,
        root: CALayer,
        rows: [KaraokeFlow.Row],
        font: NSFont,
        textColor: CGColor,
        lineSpacing: CGFloat,
        dimOpacity: Double,
        isTrailingAligned: Bool,
        isRightToLeft: Bool,
        scale: CGFloat,
        state: StaticRowState
    ) {
        let lift = state == .previous
            ? self.fontSize * CGFloat(self.timing.settledLiftEm ?? 0)
            : 0
        var rowTop: CGFloat = 0
        for row in rows {
            let placements = KaraokeFlow.origins(
                row: row,
                widths: layout.textWidths,
                gaps: layout.gaps,
                boundsWidth: layout.widthForFlow(size: self.size),
                isRightToLeft: isRightToLeft,
                isTrailingAligned: isTrailingAligned
            )
            for placement in placements {
                let index = placement.index
                guard layout.words.indices.contains(index),
                      layout.textWidths.indices.contains(index)
                else { continue }
                let word = layout.words[index]
                let textWidth = layout.textWidths[index]
                let image = Self.textImage(
                    text: word.text,
                    font: font,
                    color: textColor,
                    scale: scale,
                    lineHeight: layout.lineHeight
                )
                let imageSize = image?.size
                    ?? CGSize(width: ceil(textWidth), height: ceil(layout.lineHeight))

                let container = CALayer()
                container.anchorPoint = .zero
                container.position = .zero
                container.bounds = CGRect(x: 0, y: 0, width: textWidth, height: layout.lineHeight)
                container.position = Self.snapped(
                    CGPoint(
                        x: placement.x,
                        y: self.size.height - rowTop - layout.lineHeight
                    ),
                    scale: scale
                )
                container.transform = CATransform3DMakeTranslation(0, lift, 0)
                container.masksToBounds = false
                root.addSublayer(container)

                let layer = self.makeTextLayer(
                    image: image?.image,
                    imageSize: imageSize,
                    scale: scale,
                    opacity: state == .upcoming ? Float(dimOpacity) : 1
                )
                container.addSublayer(layer)
            }
            rowTop += layout.lineHeight + lineSpacing
        }
    }

    // MARK: Classic (.appleMusic)

    private func buildClassic(
        layout: KaraokeLineLayout,
        root: CALayer,
        rows: [KaraokeFlow.Row],
        font: NSFont,
        textColor: CGColor,
        lineSpacing: CGFloat,
        dimOpacity: Double,
        isTrailingAligned: Bool,
        isRightToLeft: Bool,
        scale: CGFloat
    ) {
        var rowTop: CGFloat = 0
        for row in rows {
            let placements = KaraokeFlow.origins(
                row: row,
                widths: layout.textWidths,
                gaps: layout.gaps,
                boundsWidth: layout.widthForFlow(size: self.size),
                isRightToLeft: isRightToLeft,
                isTrailingAligned: isTrailingAligned
            )
            for placement in placements {
                let index = placement.index
                guard layout.words.indices.contains(index),
                      layout.textWidths.indices.contains(index)
                else { continue }
                let word = layout.words[index]
                let textWidth = layout.textWidths[index]
                let wordIsRightToLeft = layout.wordDirections.indices.contains(index)
                    ? layout.wordDirections[index]
                    : isRightToLeft

                let container = CALayer()
                container.anchorPoint = .zero
                container.position = .zero
                container.bounds = CGRect(x: 0, y: 0, width: textWidth, height: layout.lineHeight)
                container.position = Self.snapped(
                    CGPoint(
                        x: placement.x,
                        y: self.size.height - rowTop - layout.lineHeight
                    ),
                    scale: scale
                )
                container.masksToBounds = false
                root.addSublayer(container)

                let image = Self.textImage(
                    text: word.text,
                    font: font,
                    color: textColor,
                    scale: scale,
                    lineHeight: layout.lineHeight
                )
                let imageSize = image?.size ?? CGSize(width: ceil(textWidth), height: ceil(layout.lineHeight))

                func makeTextLayer() -> CALayer {
                    let layer = CALayer()
                    layer.anchorPoint = .zero
                    layer.position = .zero
                    layer.bounds = CGRect(origin: .zero, size: imageSize)
                    layer.contents = image?.image
                    layer.contentsScale = scale
                    layer.contentsGravity = .resize
                    return layer
                }

                let characters: [KaraokeCharacter] = layout.characters.indices.contains(index)
                    ? layout.characters[index]
                    : []
                let characterWidths: [CGFloat] = layout.characterWidths.indices.contains(index)
                    ? layout.characterWidths[index]
                    : []
                let liftsCrest = !characters.isEmpty
                    && self.emphasis > 0
                    && self.fontSize * Self.classicLiftFraction * CGFloat(self.emphasis)
                    >= Self.classicVisibleLiftPoints
                let t0 = word.fillStartMs
                let t1 = word.fillStartMs + max(1, word.durationMs)

                var fillMasks: [CAGradientLayer] = []
                var baseMasks: [CAShapeLayer] = []
                var crestMasks: [CAShapeLayer] = []

                // The three plain states: dim before, band-masked lit while filling, plain lit once
                // done. Discrete `hidden` keyframes switch them, so only one is ever composited at
                // rest and a settled word is a single unmasked image layer.
                let dimWord = makeTextLayer()
                dimWord.opacity = Float(dimOpacity)
                container.addSublayer(dimWord)
                let litPlain = makeTextLayer()
                litPlain.isHidden = true
                container.addSublayer(litPlain)
                self.addVisibilityAnimation(
                    to: dimWord,
                    key: "visibility",
                    events: liftsCrest
                        ? self.visibilityEvents(initial: true, changes: [(t0, false)])
                        : self.visibilityEvents(initial: true, changes: [(t1, false)])
                )
                self.addVisibilityAnimation(
                    to: litPlain,
                    key: "visibility",
                    events: self.visibilityEvents(initial: false, changes: [(t1, true)])
                )
                var litBand: CALayer?
                if !liftsCrest {
                    let lit = makeTextLayer()
                    let mask = self.makeFillMask(
                        width: textWidth,
                        height: layout.lineHeight,
                        isRightToLeft: wordIsRightToLeft
                    )
                    lit.mask = mask
                    lit.isHidden = true
                    container.addSublayer(lit)
                    self.addMaskAnimations(
                        to: mask,
                        word: word,
                        textWidth: textWidth,
                        isRightToLeft: wordIsRightToLeft
                    )
                    fillMasks.append(mask)
                    litBand = lit
                    self.addVisibilityAnimation(
                        to: lit,
                        key: "visibility",
                        events: self.visibilityEvents(initial: false, changes: [(t0, true), (t1, false)])
                    )
                }

                // The halo: a pre-blurred bitmap of the word, cut to the fill edge by a moving
                // gradient mask. Baking the blur once keeps a live Core Image filter out of the
                // compositor, where it would be re-run on every frame the word moves.
                var glowContainer: CALayer?
                var glowMask: CAGradientLayer?
                if self.showsGlow, self.emphasis > 0 {
                    let radius = layout.fontSize * 0.16
                    let made = self.makeGlow(
                        word: word,
                        font: font,
                        color: textColor,
                        lineHeight: layout.lineHeight,
                        radius: radius,
                        scale: scale,
                        makeMask: { maskSize, padding in
                            let sourceMask = self.makeFillMask(
                                width: textWidth,
                                height: layout.lineHeight,
                                isRightToLeft: wordIsRightToLeft,
                                maskSize: maskSize,
                                padding: padding
                            )
                            self.addMaskAnimations(
                                to: sourceMask,
                                word: word,
                                textWidth: textWidth,
                                isRightToLeft: wordIsRightToLeft,
                                padding: padding
                            )
                            return sourceMask
                        }
                    )
                    if let made {
                        let glow = made.layer
                        glow.isHidden = true
                        container.addSublayer(glow)
                        self.addGlowAnimation(to: glow, word: word)
                        self.addVisibilityAnimation(
                            to: glow,
                            key: "visibility",
                            events: self.visibilityEvents(initial: false, changes: [(t0, true), (t1, false)])
                        )
                        glowContainer = glow
                        glowMask = made.mask
                    }
                }

                // The lit copies, cut to the word's fill edge by gradient masks. With a crest
                // there is one copy per half (base and crest, each masked to its cells).
                func makeLitLayer(in box: CALayer?) -> CAGradientLayer {
                    let lit = makeTextLayer()
                    let mask = self.makeFillMask(
                        width: textWidth,
                        height: layout.lineHeight,
                        isRightToLeft: wordIsRightToLeft
                    )
                    lit.mask = mask
                    if let box {
                        box.addSublayer(lit)
                    } else {
                        container.addSublayer(lit)
                    }
                    self.addMaskAnimations(
                        to: mask,
                        word: word,
                        textWidth: textWidth,
                        isRightToLeft: wordIsRightToLeft
                    )
                    fillMasks.append(mask)
                    return mask
                }

                var crestLayers: CrestLayers?
                if liftsCrest {
                    // The word is cut into the crest's cells and the rest, as `KaraokeWordView`
                    // draws it: the base holds every character except the crest's, the crest copy
                    // is lifted while its swell runs. These boxes exist only while the word is
                    // being sung; at rest the plain layers above draw it.
                    let boxBounds = CGRect(x: 0, y: 0, width: textWidth, height: layout.lineHeight)
                    let dimBaseMask = Self.classicMaskShape(width: textWidth, height: layout.lineHeight)
                    let dimCrestMask = Self.classicMaskShape(width: textWidth, height: layout.lineHeight)
                    baseMasks.append(dimBaseMask)
                    crestMasks.append(dimCrestMask)
                    let dimBaseBox = Self.classicMaskedBox(bounds: boxBounds, mask: dimBaseMask)
                    container.addSublayer(dimBaseBox)
                    let dim = makeTextLayer()
                    dim.opacity = Float(dimOpacity)
                    dimBaseBox.addSublayer(dim)
                    let crestDimBox = Self.classicMaskedBox(bounds: boxBounds, mask: dimCrestMask)
                    container.addSublayer(crestDimBox)
                    let crestDim = makeTextLayer()
                    crestDim.opacity = Float(dimOpacity)
                    crestDimBox.addSublayer(crestDim)

                    let litBaseMask = Self.classicMaskShape(width: textWidth, height: layout.lineHeight)
                    let litCrestMask = Self.classicMaskShape(width: textWidth, height: layout.lineHeight)
                    baseMasks.append(litBaseMask)
                    crestMasks.append(litCrestMask)
                    let litBaseBox = Self.classicMaskedBox(bounds: boxBounds, mask: litBaseMask)
                    container.addSublayer(litBaseBox)
                    makeLitLayer(in: litBaseBox)
                    let crestLitBox = Self.classicMaskedBox(bounds: boxBounds, mask: litCrestMask)
                    container.addSublayer(crestLitBox)
                    makeLitLayer(in: crestLitBox)

                    let boxes = [dimBaseBox, crestDimBox, litBaseBox, crestLitBox]
                    let crestEvents = self.visibilityEvents(
                        initial: false,
                        changes: [(t0, true), (t1, false)]
                    )
                    for box in boxes {
                        box.isHidden = true
                        self.addVisibilityAnimation(to: box, key: "visibility", events: crestEvents)
                    }

                    let durationMs = max(1, word.durationMs)
                    let (keyTimes, timesMs) = Self.keyframeTimes(
                        startMs: word.fillStartMs,
                        durationMs: durationMs
                    )
                    var basePaths: [CGPath] = []
                    var crestPaths: [CGPath] = []
                    var transforms: [NSValue] = []
                    basePaths.reserveCapacity(timesMs.count)
                    crestPaths.reserveCapacity(timesMs.count)
                    transforms.reserveCapacity(timesMs.count)
                    for time in timesMs {
                        let state = Self.classicCrestFrame(
                            characters: characters,
                            characterWidths: characterWidths,
                            word: word,
                            textWidth: textWidth,
                            isRightToLeft: wordIsRightToLeft,
                            fontSize: self.fontSize,
                            emphasis: self.emphasis,
                            at: time
                        )
                        let paths = Self.classicMaskPaths(
                            frame: state?.frame,
                            width: textWidth,
                            height: layout.lineHeight
                        )
                        basePaths.append(paths.base)
                        crestPaths.append(paths.crest)
                        transforms.append(
                            NSValue(
                                caTransform3D: CATransform3DMakeTranslation(0, state?.liftPoints ?? 0, 0)
                            )
                        )
                    }
                    for shape in baseMasks {
                        self.addPathAnimation(
                            to: shape,
                            key: "basePath",
                            word: word,
                            durationMs: durationMs,
                            keyTimes: keyTimes,
                            paths: basePaths
                        )
                    }
                    for shape in crestMasks {
                        self.addPathAnimation(
                            to: shape,
                            key: "crestPath",
                            word: word,
                            durationMs: durationMs,
                            keyTimes: keyTimes,
                            paths: crestPaths
                        )
                    }
                    for crestBox in [crestDimBox, crestLitBox] {
                        self.addTransformAnimation(
                            to: crestBox,
                            key: "crestLift",
                            startMs: word.fillStartMs,
                            durationMs: durationMs,
                            values: transforms
                        )
                    }
                    crestLayers = CrestLayers(
                        characters: characters,
                        characterWidths: characterWidths,
                        baseMasks: baseMasks,
                        crestMasks: crestMasks,
                        crestContainers: [crestDimBox, crestLitBox],
                        boxes: boxes
                    )
                }

                self.wordLayers.append(
                    WordLayers(
                        word: word,
                        textWidth: textWidth,
                        isRightToLeft: wordIsRightToLeft,
                        fillMasks: fillMasks,
                        glowMask: glowMask,
                        glow: glowContainer,
                        dimWord: dimWord,
                        litBand: litBand,
                        litPlain: litPlain,
                        crest: crestLayers
                    )
                )
            }
            rowTop += layout.lineHeight + lineSpacing
        }
    }

    /// The classic lift: a share of the font size, lifted about one crest at a time
    /// (`KaraokeWordView.lift`), and not drawn below the point where the wave cannot be seen.
    private static let classicLiftFraction: CGFloat = 0.02
    private static let classicVisibleLiftPoints: CGFloat = 0.25
    private static let classicMaskOverflow: CGFloat = 2000

    /// Which run of characters the classic emphasis is lifting at a playback position, where that
    /// run sits in the word's box, and how far it has risen, in points. `nil` when nothing moves.
    static func classicCrestFrame(
        characters: [KaraokeCharacter],
        characterWidths: [CGFloat],
        word: KaraokeWord,
        textWidth: CGFloat,
        isRightToLeft: Bool,
        fontSize: CGFloat,
        emphasis: Double,
        at timeMs: Double
    ) -> (frame: (x: CGFloat, width: CGFloat), liftPoints: CGFloat)? {
        guard emphasis > 0,
              fontSize * Self.classicLiftFraction * CGFloat(emphasis) >= Self.classicVisibleLiftPoints,
              let crest = KaraokeFillModel.crest(
                  of: characters,
                  at: timeMs,
                  minimumDurationMs: KaraokeTiming.standard.minimumCrestMs
              )
        else { return nil }
        let amount = crest.swell(at: timeMs) * emphasis
        guard amount > 0 else { return nil }
        let upper = min(crest.range.upperBound, characterWidths.count - 1)
        guard crest.range.lowerBound >= 0, upper >= crest.range.lowerBound else { return nil }
        let width = characterWidths[crest.range.lowerBound ... upper].reduce(0, +)
        let pen = characterWidths.prefix(crest.range.lowerBound).reduce(0, +)
        let boxWidth = max(1, textWidth)
        let x = isRightToLeft ? boxWidth - pen - width : pen
        return ((x, width), fontSize * Self.classicLiftFraction * CGFloat(amount))
    }

    /// A shape layer spanning a word's box, used as the mask that cuts the word into its crest
    /// cells and the rest. The path is replaced by the crest's motion animations.
    /// Snaps a point to the backing pixel grid. A text bitmap drawn on whole device pixels is
    /// sharp and cheap to composite; a fractional origin resamples every glyph instead.
    static func snapped(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        guard scale > 0 else { return point }
        return CGPoint(
            x: (point.x * scale).rounded() / scale,
            y: (point.y * scale).rounded() / scale
        )
    }

    private static func classicMaskShape(width: CGFloat, height: CGFloat) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.anchorPoint = .zero
        shape.position = .zero
        shape.bounds = CGRect(x: 0, y: 0, width: max(1, width), height: max(1, height))
        shape.fillColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        return shape
    }

    private static func classicMaskedBox(bounds: CGRect, mask: CAShapeLayer) -> CALayer {
        let box = CALayer()
        box.anchorPoint = .zero
        box.position = .zero
        box.bounds = bounds
        box.masksToBounds = false
        box.mask = mask
        return box
    }

    /// The complementary paths cutting a word's box into the crest's cells and everything else.
    /// Both span far past the line box so a lifted crest is never clipped by a mask.
    static func classicMaskPaths(
        frame: (x: CGFloat, width: CGFloat)?,
        width: CGFloat,
        height: CGFloat
    ) -> (base: CGPath, crest: CGPath) {
        let boxWidth = max(1, width)
        let y = -Self.classicMaskOverflow
        let span = height + 2 * Self.classicMaskOverflow
        let base = CGMutablePath()
        let crest = CGMutablePath()
        guard let frame, frame.width > 0 else {
            base.addRect(CGRect(x: 0, y: y, width: boxWidth, height: span))
            return (base, crest)
        }
        let x0 = min(max(frame.x, 0), boxWidth)
        let x1 = min(max(frame.x + frame.width, x0), boxWidth)
        base.addRect(CGRect(x: 0, y: y, width: x0, height: span))
        base.addRect(CGRect(x: x1, y: y, width: boxWidth - x1, height: span))
        crest.addRect(CGRect(x: x0, y: y, width: x1 - x0, height: span))
        return (base, crest)
    }

    private func addPathAnimation(
        to shape: CAShapeLayer,
        key: String,
        word: KaraokeWord,
        durationMs: Double,
        keyTimes: [NSNumber],
        paths: [CGPath]
    ) {
        let animation = CAKeyframeAnimation(keyPath: "path")
        animation.values = paths
        animation.keyTimes = keyTimes
        animation.calculationMode = .discrete
        animation.beginTime = self.timelineBegin(word.fillStartMs)
        animation.duration = max(0.001, durationMs / 1000)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        shape.add(animation, forKey: key)
    }

    /// A gradient whose first colour (white) is solid up to the lit edge, ramps to clear across the
    /// feather, and is clear after it. Moving `startPoint` and `endPoint` is the whole fill.
    private func makeFillMask(
        width: CGFloat,
        height: CGFloat,
        isRightToLeft: Bool,
        maskSize: CGSize? = nil,
        padding: CGFloat = 0
    ) -> CAGradientLayer {
        let mask = CAGradientLayer()
        mask.type = .axial
        mask.anchorPoint = .zero
        mask.position = .zero
        mask.bounds = CGRect(
            x: 0,
            y: 0,
            width: maskSize?.width ?? max(1, width),
            height: maskSize?.height ?? max(1, height)
        )
        mask.colors = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0),
        ]
        mask.locations = [0, 1]
        let points = Self.glowMaskPoints(
            Self.maskPoints(
                fill: 0,
                wordWidth: width,
                fontSize: self.fontSize,
                emphasis: self.emphasis,
                isRightToLeft: isRightToLeft
            ),
            wordWidth: max(1, width),
            padding: padding,
            maskWidth: mask.bounds.width
        )
        mask.startPoint = points.start
        mask.endPoint = points.end
        return mask
    }

    /// Where the fill mask's two stops sit at a fill amount, in unit coordinates of the word's box.
    ///
    /// The stops are **never clamped to the box and never coincide**. A `CAGradientLayer` whose
    /// start and end points are equal does not draw a hard edge — it spreads a full ramp across the
    /// layer — so an unlit word (both stops at or before the leading edge) and a lit one (both at or
    /// after the trailing edge) would each draw the *opposite* of what they mean. Keeping the stops
    /// `feather` apart and letting them cross the box edges makes the gradient extrapolate its end
    /// colours instead: clear past an unlit edge, solid white past a completed one.
    static func maskPoints(
        fill: Double,
        wordWidth: CGFloat,
        fontSize: CGFloat,
        emphasis: Double,
        isRightToLeft: Bool
    ) -> (start: CGPoint, end: CGPoint) {
        let boxWidth = max(1, wordWidth)
        let clamped = min(max(fill, 0), 1)
        // A feather of at least half a point keeps the stops apart when the decorations are off
        // (Reduce Motion), where the SwiftUI renderer draws a hard edge.
        let feather = max(
            min(fontSize * 0.7 * min(1, emphasis), boxWidth * 0.5),
            min(0.5, boxWidth * 0.5)
        )
        let edge = clamped * (boxWidth + feather)
        let startPx = edge - feather
        let endPx = edge
        let start = startPx / boxWidth
        let end = endPx / boxWidth
        if isRightToLeft {
            return (
                CGPoint(x: 1 - start, y: 0.5),
                CGPoint(x: 1 - end, y: 0.5)
            )
        }
        return (
            CGPoint(x: start, y: 0.5),
            CGPoint(x: end, y: 0.5)
        )
    }

    private func addMaskAnimations(
        to mask: CAGradientLayer,
        word: KaraokeWord,
        textWidth: CGFloat,
        isRightToLeft: Bool,
        padding: CGFloat = 0
    ) {
        let durationMs = word.durationMs
        let (keyTimes, timesMs) = Self.keyframeTimes(startMs: word.fillStartMs, durationMs: durationMs)
        var starts: [NSValue] = []
        var ends: [NSValue] = []
        starts.reserveCapacity(timesMs.count)
        ends.reserveCapacity(timesMs.count)

        for time in timesMs {
            let fill = word.fill(at: time)
            let points = Self.glowMaskPoints(
                Self.maskPoints(
                    fill: fill,
                    wordWidth: textWidth,
                    fontSize: self.fontSize,
                    emphasis: self.emphasis,
                    isRightToLeft: isRightToLeft
                ),
                wordWidth: max(1, textWidth),
                padding: padding,
                maskWidth: mask.bounds.width
            )
            starts.append(NSValue(point: NSPoint(x: points.start.x, y: points.start.y)))
            ends.append(NSValue(point: NSPoint(x: points.end.x, y: points.end.y)))
        }

        let begin = self.timelineBegin(word.fillStartMs)
        let duration = max(0.001, durationMs / 1000)
        for (keyPath, values) in [("startPoint", starts), ("endPoint", ends)] {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.keyTimes = keyTimes
            animation.calculationMode = .linear
            animation.beginTime = begin
            animation.duration = duration
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            mask.add(animation, forKey: keyPath)
        }
    }

    private func addGlowAnimation(to layer: CALayer, word: KaraokeWord) {
        let durationMs = word.durationMs
        let (keyTimes, timesMs) = Self.keyframeTimes(startMs: word.fillStartMs, durationMs: durationMs)
        let values: [NSNumber] = timesMs.map { time in
            NSNumber(value: 0.5 * self.emphasis * word.glowStrength(at: time))
        }

        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = values
        animation.keyTimes = keyTimes
        animation.calculationMode = .linear
        animation.beginTime = self.timelineBegin(word.fillStartMs)
        animation.duration = max(0.001, durationMs / 1000)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: "glowOpacity")
    }

    // MARK: Rich (Braccato / Better Lyrics envelopes)

    private func buildRich(
        layout: KaraokeLineLayout,
        root: CALayer,
        rows: [KaraokeFlow.Row],
        font: NSFont,
        textColor: CGColor,
        lineSpacing: CGFloat,
        dimOpacity: Double,
        isTrailingAligned: Bool,
        isRightToLeft: Bool,
        scale: CGFloat
    ) {
        var rowTop: CGFloat = 0
        for row in rows {
            let placements = KaraokeFlow.origins(
                row: row,
                widths: layout.textWidths,
                gaps: layout.gaps,
                boundsWidth: layout.widthForFlow(size: self.size),
                isRightToLeft: isRightToLeft,
                isTrailingAligned: isTrailingAligned
            )
            for placement in placements {
                let index = placement.index
                guard layout.words.indices.contains(index),
                      layout.textWidths.indices.contains(index)
                else { continue }
                let word = layout.words[index]
                let textWidth = layout.textWidths[index]
                let wordIsRightToLeft = layout.wordDirections.indices.contains(index)
                    ? layout.wordDirections[index]
                    : isRightToLeft
                let origin = Self.snapped(
                    CGPoint(
                        x: placement.x,
                        y: self.size.height - rowTop - layout.lineHeight
                    ),
                    scale: scale
                )
                let image = Self.textImage(
                    text: word.text,
                    font: font,
                    color: textColor,
                    scale: scale,
                    lineHeight: layout.lineHeight
                )
                let imageSize = image?.size ?? CGSize(width: ceil(textWidth), height: ceil(layout.lineHeight))

                let container = CALayer()
                container.anchorPoint = .zero
                container.position = .zero
                container.bounds = CGRect(x: 0, y: 0, width: textWidth, height: layout.lineHeight)
                container.position = origin
                container.masksToBounds = false
                root.addSublayer(container)

                if layout.isLineSynced {
                    self.buildLineSyncedRichWord(
                        word: word,
                        container: container,
                        textWidth: textWidth,
                        lineHeight: layout.lineHeight,
                        image: image?.image,
                        imageSize: imageSize,
                        scale: scale,
                        dimOpacity: dimOpacity
                    )
                } else {
                    self.buildRichWord(
                        word: word,
                        container: container,
                        index: index,
                        layout: layout,
                        textWidth: textWidth,
                        textHeight: layout.lineHeight,
                        image: image?.image,
                        imageSize: imageSize,
                        scale: scale,
                        dimOpacity: dimOpacity,
                        isRightToLeft: wordIsRightToLeft,
                        font: font,
                        textColor: textColor
                    )
                }
            }
            rowTop += layout.lineHeight + lineSpacing
        }
    }

    private func makeTextLayer(
        image: CGImage?,
        imageSize: CGSize,
        scale: CGFloat,
        opacity: Float = 1
    ) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.position = .zero
        layer.bounds = CGRect(origin: .zero, size: imageSize)
        layer.contents = image
        layer.contentsScale = scale
        layer.contentsGravity = .resize
        layer.opacity = opacity
        return layer
    }

    /// One letter's glyph cropped out of the word's single bitmap with `contentsRect`: no mask
    /// layer, no second copy of the image.
    private func makeCroppedTextLayer(
        image: CGImage?,
        imageSize: CGSize,
        cellX: CGFloat,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        scale: CGFloat,
        opacity: Float = 1
    ) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        let imageWidth = max(0.001, imageSize.width)
        let pixelScale = max(0.001, scale)
        let x0 = max(0, min(imageWidth, (cellX * pixelScale).rounded() / pixelScale))
        let x1 = max(x0, min(imageWidth, ((cellX + cellWidth) * pixelScale).rounded() / pixelScale))
        layer.position = CGPoint(x: x0, y: 0)
        layer.bounds = CGRect(x: 0, y: 0, width: max(0.001, x1 - x0), height: max(1, cellHeight))
        layer.contents = image
        layer.contentsScale = scale
        layer.contentsGravity = .resize
        layer.contentsRect = CGRect(
            x: x0 / imageWidth,
            y: 0,
            width: max(0.001, x1 - x0) / imageWidth,
            height: 1
        )
        layer.opacity = opacity
        return layer
    }

    // MARK: Visibility track

    /// Events for a layer that is switched on and off by discrete `hidden` keyframes, starting
    /// with `initial` at the timeline's origin and changing at each transition.
    private func visibilityEvents(
        initial: Bool,
        changes: [(timeMs: Double, visible: Bool)]
    ) -> [(timeMs: Double, visible: Bool)] {
        var events: [(timeMs: Double, visible: Bool)] = [(self.originMs, initial)]
        for change in changes.sorted(by: { $0.timeMs < $1.timeMs }) where change.timeMs > self.originMs {
            events.append(change)
        }
        return events
    }

    /// Events for a monotone band predicate given the times its inputs cross the cell's edges.
    private func bandVisibilityEvents(
        initial: Bool,
        transitions: [Double],
        predicate: (Double) -> Bool
    ) -> [(timeMs: Double, visible: Bool)] {
        var changes: [(timeMs: Double, visible: Bool)] = []
        var last = initial
        for time in transitions.sorted() where time > self.originMs {
            let next = predicate(time + 0.001)
            if next != last {
                changes.append((time, next))
                last = next
            }
        }
        return self.visibilityEvents(initial: initial, changes: changes)
    }

    /// Animate a layer's `hidden` flag with discrete keyframes, so a layer that is not part of the
    /// current state is culled by Core Animation instead of being composited.
    private func addVisibilityAnimation(
        to layer: CALayer,
        key: String,
        events: [(timeMs: Double, visible: Bool)]
    ) {
        guard let first = events.first else { return }
        var compressed: [(timeMs: Double, visible: Bool)] = [first]
        for event in events.dropFirst() where event.visible != compressed[compressed.count - 1].visible {
            compressed.append(event)
        }
        layer.isHidden = false
        guard compressed.count > 1 else {
            layer.isHidden = !compressed[0].visible
            return
        }
        let start = compressed[0].timeMs
        let end = compressed[compressed.count - 1].timeMs
        guard end > start else {
            layer.isHidden = !compressed[compressed.count - 1].visible
            return
        }
        let animation = CAKeyframeAnimation(keyPath: "hidden")
        animation.values = compressed.map { NSNumber(value: !$0.visible) }
        animation.keyTimes = compressed.map { NSNumber(value: ($0.timeMs - start) / (end - start)) }
        animation.calculationMode = .discrete
        animation.beginTime = self.timelineBegin(start)
        animation.duration = (end - start) / 1000
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: key)
    }

    /// When a linear band quantity (`lit` or `tail`) crosses `target` inside a swipe, or `nil` when
    /// it never does.
    private static func crossingTime(
        target: Double,
        from: Double,
        to: Double,
        swipe: RichLyricsSwipe
    ) -> Double? {
        let span = to - from
        guard abs(span) > .ulpOfOne else { return nil }
        let progress = (target - from) / span
        guard progress >= 0, progress <= 1 else { return nil }
        return swipe.startMs + swipe.durationMs * progress
    }

    // MARK: Baked bloom

    /// One word rasterized once and blurred once (three box passes over its bitmap, which is a
    /// Gaussian to within a few percent), padded by `margin` so the blur can spread past the
    /// word's box. The live tree then draws this bitmap under a moving gradient mask, with no Core
    /// Image filter and no GPU context in the compositor or at build.
    private static func blurredTextImage(
        text: String,
        font: NSFont,
        color: CGColor,
        scale: CGFloat,
        lineHeight: CGFloat,
        radius: CGFloat,
        margin: CGFloat
    ) -> (image: CGImage, size: CGSize, pad: CGFloat)? {
        guard let base = Self.textImage(
            text: text,
            font: font,
            color: color,
            scale: scale,
            lineHeight: lineHeight
        ) else { return nil }
        let padPixels = max(1, Int(ceil(margin * scale)))
        let width = base.image.width + 2 * padPixels
        let height = base.image.height + 2 * padPixels
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(
                base.image,
                in: CGRect(
                    x: padPixels,
                    y: padPixels,
                    width: base.image.width,
                    height: base.image.height
                )
            )
            return true
        }
        guard drawn else { return nil }

        let sigma = max(1.0, Double(radius * scale))
        let rawKernel = max(1, Int((4 * sigma * sigma + 1).squareRoot().rounded()))
        let kernel = rawKernel % 2 == 0 ? rawKernel + 1 : rawKernel
        var output = [UInt8](repeating: 0, count: bytesPerRow * height)
        let blurred = pixels.withUnsafeMutableBytes { sourceRaw in
            output.withUnsafeMutableBytes { targetRaw in
                var a = vImage_Buffer(
                    data: sourceRaw.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var b = vImage_Buffer(
                    data: targetRaw.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var failed = false
                for _ in 0 ..< 3 {
                    let error = vImageBoxConvolve_ARGB8888(
                        &a,
                        &b,
                        nil,
                        0,
                        0,
                        UInt32(kernel),
                        UInt32(kernel),
                        nil,
                        vImage_Flags(kvImageEdgeExtend)
                    )
                    if error != kvImageNoError { failed = true }
                    swap(&a, &b)
                }
                // After three passes the result is in the target buffer.
                return !failed
            }
        }
        guard blurred else { return nil }
        let pixelData = Data(output)
        guard let provider = CGDataProvider(data: pixelData as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else { return nil }
        let pad = CGFloat(padPixels) / scale
        return (
            image,
            CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale),
            pad
        )
    }

    /// Maps gradient stops from the word's box into a padded glow mask that covers the whole
    /// blurred bitmap. Without the padding the mask's own bounds would cut the bloom off at the
    /// four edges of the word box.
    private static func glowMaskPoint(
        _ point: CGPoint,
        wordWidth: CGFloat,
        padding: CGFloat,
        maskWidth: CGFloat
    ) -> CGPoint {
        guard padding > 0, maskWidth > 0 else { return point }
        return CGPoint(
            x: (padding + point.x * max(1, wordWidth)) / maskWidth,
            y: point.y
        )
    }

    private static func glowMaskPoints(
        _ points: (start: CGPoint, end: CGPoint),
        wordWidth: CGFloat,
        padding: CGFloat,
        maskWidth: CGFloat
    ) -> (start: CGPoint, end: CGPoint) {
        (
            Self.glowMaskPoint(
                points.start,
                wordWidth: wordWidth,
                padding: padding,
                maskWidth: maskWidth
            ),
            Self.glowMaskPoint(
                points.end,
                wordWidth: wordWidth,
                padding: padding,
                maskWidth: maskWidth
            )
        )
    }

    /// A bloom layer: the blurred word as one image layer cut by a gradient mask that covers the
    /// whole padded bitmap, so the blur can fade out past the word's box on every side.
    private func makeGlow(
        word: KaraokeWord,
        font: NSFont,
        color: CGColor,
        lineHeight: CGFloat,
        radius: CGFloat,
        scale: CGFloat,
        makeMask: (_ maskSize: CGSize, _ padding: CGFloat) -> CAGradientLayer?
    ) -> (layer: CALayer, mask: CAGradientLayer)? {
        let margin = ceil(radius * 3 + 4)
        guard let blurred = Self.blurredTextImage(
            text: word.text,
            font: font,
            color: color,
            scale: scale,
            lineHeight: lineHeight,
            radius: radius,
            margin: margin
        ) else { return nil }
        guard let mask = makeMask(blurred.size, blurred.pad) else { return nil }
        let glow = CALayer()
        glow.anchorPoint = .zero
        glow.position = CGPoint(x: -blurred.pad, y: -blurred.pad)
        glow.bounds = CGRect(origin: .zero, size: blurred.size)
        glow.masksToBounds = false
        glow.opacity = 0
        let source = CALayer()
        source.anchorPoint = .zero
        source.position = .zero
        source.bounds = CGRect(origin: .zero, size: blurred.size)
        source.contents = blurred.image
        source.contentsScale = scale
        source.contentsGravity = .resize
        mask.position = .zero
        source.mask = mask
        glow.addSublayer(source)
        return (glow, mask)
    }

    private func makeBandMask(
        width: CGFloat,
        height: CGFloat,
        isRightToLeft: Bool,
        maskSize: CGSize? = nil,
        padding: CGFloat = 0
    ) -> CAGradientLayer {
        let mask = CAGradientLayer()
        mask.type = .axial
        mask.anchorPoint = .zero
        mask.position = .zero
        mask.bounds = CGRect(
            x: 0,
            y: 0,
            width: maskSize?.width ?? max(1, width),
            height: maskSize?.height ?? max(1, height)
        )
        mask.colors = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0),
        ]
        mask.locations = [0, 1]
        // The unlit band: both stops ahead of the leading edge, so the box is clear.
        let points = Self.glowMaskPoints(
            Self.bandPoints(lit: -0.2, tail: -0.1, isRightToLeft: isRightToLeft),
            wordWidth: max(1, width),
            padding: padding,
            maskWidth: mask.bounds.width
        )
        mask.startPoint = points.start
        mask.endPoint = points.end
        return mask
    }

    /// The swipe's gradient stops at a band, in unit coordinates of the word's box: solid white up
    /// to `lit`, ramping to clear at `tail`. The band is kept **unclamped and `tail > lit`**: the
    /// band's narrow ramp is always distinct, and a band outside the box extrapolates its end colours
    /// (clear before the word starts, solid white after the swipe runs off it), which a clamped pair
    /// of coincident stops would not.
    static func bandPoints(
        lit: Double,
        tail: Double,
        isRightToLeft: Bool
    ) -> (start: CGPoint, end: CGPoint) {
        if isRightToLeft {
            return (
                CGPoint(x: 1 - lit, y: 0.5),
                CGPoint(x: 1 - tail, y: 0.5)
            )
        }
        return (
            CGPoint(x: lit, y: 0.5),
            CGPoint(x: tail, y: 0.5)
        )
    }

    /// Animates a band mask over the word's swipe window. When `cell` is given the stops are
    /// mapped from the word's box into that letter cell's coordinates, so each letter's own
    /// gradient mask draws the same word-wide band.
    private func addBandAnimations(
        to mask: CAGradientLayer,
        word: KaraokeWord,
        isRightToLeft: Bool,
        textWidth: CGFloat? = nil,
        padding: CGFloat = 0,
        cell: (left: CGFloat, width: CGFloat, boxWidth: CGFloat)? = nil
    ) {
        let swipe = RichLyricsAnimation.swipe(for: word, timing: self.timing)
        let (keyTimes, timesMs) = Self.keyframeTimes(startMs: swipe.startMs, durationMs: swipe.durationMs)
        var starts: [NSValue] = []
        var ends: [NSValue] = []
        starts.reserveCapacity(timesMs.count)
        ends.reserveCapacity(timesMs.count)

        for time in timesMs {
            let band = RichLyricsAnimation.band(for: word, at: time, timing: self.timing)
            let points = Self.bandPoints(lit: band.lit, tail: band.tail, isRightToLeft: isRightToLeft)
            var start = self.mappedPoint(points.start, cell: cell)
            var end = self.mappedPoint(points.end, cell: cell)
            if padding > 0, let textWidth {
                start = Self.glowMaskPoint(
                    start,
                    wordWidth: textWidth,
                    padding: padding,
                    maskWidth: mask.bounds.width
                )
                end = Self.glowMaskPoint(
                    end,
                    wordWidth: textWidth,
                    padding: padding,
                    maskWidth: mask.bounds.width
                )
            }
            starts.append(NSValue(point: NSPoint(x: start.x, y: start.y)))
            ends.append(NSValue(point: NSPoint(x: end.x, y: end.y)))
        }

        let begin = self.timelineBegin(swipe.startMs)
        let duration = max(0.001, swipe.durationMs / 1000)
        for (keyPath, values) in [("startPoint", starts), ("endPoint", ends)] {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.keyTimes = keyTimes
            animation.calculationMode = .linear
            animation.beginTime = begin
            animation.duration = duration
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            mask.add(animation, forKey: keyPath)
        }
    }

    private func mappedPoint(
        _ point: CGPoint,
        cell: (left: CGFloat, width: CGFloat, boxWidth: CGFloat)?
    ) -> CGPoint {
        guard let cell else { return point }
        let width = max(0.001, cell.width)
        let x = (point.x * cell.boxWidth - cell.left) / width
        return CGPoint(x: x, y: 0.5)
    }

    private func addOpacityAnimation(
        to layer: CALayer,
        key: String,
        startMs: Double,
        durationMs: Double,
        values: [NSNumber]
    ) {
        let (keyTimes, _) = Self.keyframeTimes(startMs: startMs, durationMs: durationMs, count: values.count)
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = values
        animation.keyTimes = keyTimes
        animation.calculationMode = .linear
        animation.beginTime = self.timelineBegin(startMs)
        animation.duration = max(0.001, durationMs / 1000)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: key)
    }

    private func addTransformAnimation(
        to layer: CALayer,
        key: String,
        startMs: Double,
        durationMs: Double,
        values: [NSValue]
    ) {
        let (keyTimes, _) = Self.keyframeTimes(startMs: startMs, durationMs: durationMs, count: values.count)
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = values
        animation.keyTimes = keyTimes
        animation.calculationMode = .linear
        animation.beginTime = self.timelineBegin(startMs)
        animation.duration = max(0.001, durationMs / 1000)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: key)
    }

    /// One word-timed rich word: whole-word layers while its letters are uniform, per-letter
    /// layers cropped out of the word's one bitmap only while the letter wave makes them differ,
    /// the moving swipe band, word wobble, and the baked bloom.
    private func buildRichWord(
        word: KaraokeWord,
        container: CALayer,
        index: Int,
        layout: KaraokeLineLayout,
        textWidth: CGFloat,
        textHeight: CGFloat,
        image: CGImage?,
        imageSize: CGSize,
        scale: CGFloat,
        dimOpacity: Double,
        isRightToLeft: Bool,
        font: NSFont,
        textColor: CGColor
    ) {
        let characterWidths: [CGFloat] = layout.characterWidths.indices.contains(index)
            ? layout.characterWidths[index]
            : []
        let waves: [RichLyricsLetterWave] = layout.letterWaves.indices.contains(index)
            ? layout.letterWaves[index]
            : []

        // The word's wobble (its lift-only rise for Braccato, the pop for Better Lyrics) applies to
        // everything on the word, so it sits on a layer above the letter and word layers.
        let wobble = CALayer()
        wobble.anchorPoint = .zero
        wobble.position = .zero
        wobble.bounds = CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
        wobble.masksToBounds = false
        container.addSublayer(wobble)
        let contentWidth = characterWidths.isEmpty ? textWidth : characterWidths.reduce(0, +)
        self.addWobbleAnimation(
            to: wobble,
            word: word,
            textWidth: contentWidth,
            textHeight: textHeight
        )

        let boxWidth = max(1, textWidth)
        let cellHeight = max(textHeight, imageSize.height)
        let swipe = RichLyricsAnimation.swipe(for: word, timing: self.timing)
        let originBand = RichLyricsAnimation.band(for: word, at: self.originMs, timing: self.timing)
        let tailSpan = self.timing.swipeTailTo - self.timing.swipeTailFrom
        let litSpan = self.timing.swipeLitTo - self.timing.swipeLitFrom
        let tUnlitEnd: Double? = abs(tailSpan) > .ulpOfOne
            ? Self.crossingTime(
                target: 0,
                from: self.timing.swipeTailFrom,
                to: self.timing.swipeTailTo,
                swipe: swipe
            )
            : nil
        let tFullStart: Double? = abs(litSpan) > .ulpOfOne
            ? Self.crossingTime(
                target: 1,
                from: self.timing.swipeLitFrom,
                to: self.timing.swipeLitTo,
                swipe: swipe
            )
            : nil

        // The whole-word state: dim before, band-masked while crossing, plain lit once done.
        let uniform = CALayer()
        uniform.anchorPoint = .zero
        uniform.position = .zero
        uniform.bounds = CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
        wobble.addSublayer(uniform)
        let dimWord = self.makeTextLayer(image: image, imageSize: imageSize, scale: scale, opacity: Float(dimOpacity))
        uniform.addSublayer(dimWord)
        let litPlain = self.makeTextLayer(image: image, imageSize: imageSize, scale: scale)
        uniform.addSublayer(litPlain)
        let litBand = self.makeTextLayer(image: image, imageSize: imageSize, scale: scale)
        let wordMask = self.makeBandMask(
            width: textWidth,
            height: max(textHeight, imageSize.height),
            isRightToLeft: isRightToLeft
        )
        litBand.mask = wordMask
        uniform.addSublayer(litBand)
        self.addBandAnimations(to: wordMask, word: word, isRightToLeft: isRightToLeft)

        let uniformTransitions = [tUnlitEnd, tFullStart].compactMap { $0 }
        let bandAt: (Double) -> RichLyricsBand = { time in
            RichLyricsAnimation.band(for: word, at: time, timing: self.timing)
        }
        self.addVisibilityAnimation(
            to: dimWord,
            key: "visibility",
            events: self.bandVisibilityEvents(
                initial: !originBand.isFullyLit,
                transitions: uniformTransitions
            ) { time in
                !bandAt(time).isFullyLit
            }
        )
        self.addVisibilityAnimation(
            to: litBand,
            key: "visibility",
            events: self.bandVisibilityEvents(
                initial: !originBand.isUnlit && !originBand.isFullyLit,
                transitions: uniformTransitions
            ) { time in
                let band = bandAt(time)
                return !band.isUnlit && !band.isFullyLit
            }
        )
        self.addVisibilityAnimation(
            to: litPlain,
            key: "visibility",
            events: self.bandVisibilityEvents(
                initial: originBand.isFullyLit,
                transitions: uniformTransitions
            ) { time in
                bandAt(time).isFullyLit
            }
        )

        let hasLetters = self.emphasis > 0
            && !characterWidths.isEmpty
            && waves.count == characterWidths.count
        var lettersGroup: CALayer?
        var letterEntries: [RichLetterLayers] = []

        if hasLetters {
            let group = CALayer()
            group.anchorPoint = .zero
            group.position = .zero
            group.bounds = CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
            group.masksToBounds = false
            wobble.addSublayer(group)
            lettersGroup = group

            // One 16 ms grid over the whole wave span prices every letter's float once, and
            // feeds the per-letter floats, the shared-word float and the uniform/letters switch.
            let firstWaveMs = waves.map { word.fillStartMs + $0.startMs }.min() ?? word.fillStartMs
            let lastWaveMs = waves.map { word.fillStartMs + $0.startMs + $0.durationMs }.max() ?? word.fillStartMs
            let durationMs = max(1, lastWaveMs - firstWaveMs)
            let sampleCount = min(96, max(8, Int(ceil(durationMs / 16))))
            let gridTimes: [Double] = (0 ... sampleCount).map { step in
                firstWaveMs + durationMs * Double(step) / Double(sampleCount)
            }
            let gridFloats: [[RichLyricsLetterFloat]] = gridTimes.map { time in
                waves.map { wave in
                    RichLyricsAnimation.letterFloat(of: wave, word: word, at: time, timing: self.timing)
                }
            }
            let sharedFloats: [RichLyricsLetterFloat?] = gridFloats.map {
                RichLyricsAnimation.sharedFloat(of: $0, fontSize: self.fontSize)
            }
            var uniformChanges: [(timeMs: Double, visible: Bool)] = []
            var lastUniform = true
            for (index, shared) in sharedFloats.enumerated() where (shared != nil) != lastUniform {
                lastUniform = shared != nil
                uniformChanges.append((gridTimes[index], lastUniform))
            }
            let uniformEvents = self.visibilityEvents(initial: true, changes: uniformChanges)
            self.addVisibilityAnimation(to: uniform, key: "uniformVisibility", events: uniformEvents)
            let groupEvents = uniformEvents.map { (timeMs: $0.timeMs, visible: !$0.visible) }
            group.isHidden = true
            self.addVisibilityAnimation(to: group, key: "visibility", events: groupEvents)

            // The shared branch rises as the mean of the letters' floats.
            var uniformTransforms: [NSValue] = []
            uniformTransforms.reserveCapacity(gridTimes.count)
            for shared in sharedFloats {
                let value = shared ?? .rest
                uniformTransforms.append(
                    NSValue(
                        caTransform3D: CATransform3DMakeTranslation(
                            0,
                            self.fontSize * CGFloat(value.liftEm),
                            0
                        )
                    )
                )
            }
            uniform.transform = CATransform3DIdentity
            self.addTransformAnimation(
                to: uniform,
                key: "uniformFloat",
                startMs: firstWaveMs,
                durationMs: durationMs,
                values: uniformTransforms
            )

            for charIndex in characterWidths.indices {
                let cellWidth = characterWidths[charIndex]
                let pen = characterWidths.prefix(charIndex).reduce(0, +)
                let cellX = isRightToLeft ? boxWidth - pen - cellWidth : pen
                let startShare = Double(pen / boxWidth)
                let endShare = Double((pen + cellWidth) / boxWidth)

                let letter = CALayer()
                letter.anchorPoint = .zero
                letter.position = .zero
                letter.bounds = CGRect(x: 0, y: 0, width: textWidth, height: textHeight)
                letter.masksToBounds = false
                group.addSublayer(letter)

                // Each letter is cropped from the one word bitmap with `contentsRect`: no cell
                // mask, and a lit letter is one unmasked image layer.
                let dimLetter = self.makeCroppedTextLayer(
                    image: image,
                    imageSize: imageSize,
                    cellX: cellX,
                    cellWidth: cellWidth,
                    cellHeight: cellHeight,
                    scale: scale,
                    opacity: Float(dimOpacity)
                )
                letter.addSublayer(dimLetter)
                let litPlainLetter = self.makeCroppedTextLayer(
                    image: image,
                    imageSize: imageSize,
                    cellX: cellX,
                    cellWidth: cellWidth,
                    cellHeight: cellHeight,
                    scale: scale
                )
                letter.addSublayer(litPlainLetter)
                let litMaskedLetter = self.makeCroppedTextLayer(
                    image: image,
                    imageSize: imageSize,
                    cellX: cellX,
                    cellWidth: cellWidth,
                    cellHeight: cellHeight,
                    scale: scale
                )
                let bandMask = self.makeBandMask(
                    width: cellWidth,
                    height: cellHeight,
                    isRightToLeft: isRightToLeft
                )
                litMaskedLetter.mask = bandMask
                letter.addSublayer(litMaskedLetter)
                self.addBandAnimations(
                    to: bandMask,
                    word: word,
                    isRightToLeft: isRightToLeft,
                    cell: (left: cellX, width: cellWidth, boxWidth: boxWidth)
                )

                let tTouched: Double? = abs(tailSpan) > .ulpOfOne
                    ? Self.crossingTime(
                        target: startShare,
                        from: self.timing.swipeTailFrom,
                        to: self.timing.swipeTailTo,
                        swipe: swipe
                    )
                    : nil
                let tCellLit: Double? = abs(litSpan) > .ulpOfOne
                    ? Self.crossingTime(
                        target: endShare,
                        from: self.timing.swipeLitFrom,
                        to: self.timing.swipeLitTo,
                        swipe: swipe
                    )
                    : nil
                let transitions = [tTouched, tCellLit].compactMap { $0 }
                let cellLitInitial = originBand.lit >= endShare
                let cellUnlitInitial = originBand.tail <= startShare

                self.addVisibilityAnimation(
                    to: dimLetter,
                    key: "visibility",
                    events: self.bandVisibilityEvents(
                        initial: !cellLitInitial,
                        transitions: transitions
                    ) { time in
                        bandAt(time).lit < endShare
                    }
                )
                self.addVisibilityAnimation(
                    to: litMaskedLetter,
                    key: "visibility",
                    events: self.bandVisibilityEvents(
                        initial: !cellUnlitInitial && !cellLitInitial,
                        transitions: transitions
                    ) { time in
                        let band = bandAt(time)
                        return band.tail > startShare && band.lit < endShare
                    }
                )
                self.addVisibilityAnimation(
                    to: litPlainLetter,
                    key: "visibility",
                    events: self.bandVisibilityEvents(
                        initial: cellLitInitial,
                        transitions: transitions
                    ) { time in
                        bandAt(time).lit >= endShare
                    }
                )

                let center = CGPoint(x: cellX + cellWidth / 2, y: textHeight / 2)
                let wave = waves.indices.contains(charIndex) ? waves[charIndex] : nil
                if wave != nil {
                    var transforms: [NSValue] = []
                    transforms.reserveCapacity(gridTimes.count)
                    for step in gridTimes.indices {
                        let value = gridFloats[step].indices.contains(charIndex)
                            ? gridFloats[step][charIndex]
                            : .rest
                        transforms.append(
                            NSValue(
                                caTransform3D: Self.letterTransform(
                                    center: center,
                                    liftPoints: self.fontSize * CGFloat(value.liftEm),
                                    scale: CGFloat(value.scale)
                                )
                            )
                        )
                    }
                    letter.transform = Self.letterTransform(
                        center: center,
                        liftPoints: self.fontSize * CGFloat(RichLyricsLetterFloat.rest.liftEm),
                        scale: CGFloat(RichLyricsLetterFloat.rest.scale)
                    )
                    self.addTransformAnimation(
                        to: letter,
                        key: "letterFloat",
                        startMs: firstWaveMs,
                        durationMs: durationMs,
                        values: transforms
                    )
                }
                letterEntries.append(
                    RichLetterLayers(
                        layer: letter,
                        dim: dimLetter,
                        litMasked: litMaskedLetter,
                        litPlain: litPlainLetter,
                        mask: bandMask,
                        wave: wave,
                        center: center,
                        startShare: startShare,
                        endShare: endShare,
                        cellLeft: cellX,
                        cellWidth: cellWidth
                    )
                )
            }
        } else {
            // Reduce Motion (or a word with no waves): the whole-word branch is the only state.
            uniform.transform = CATransform3DIdentity
            self.addVisibilityAnimation(
                to: uniform,
                key: "uniformVisibility",
                events: self.visibilityEvents(initial: true, changes: [])
            )
        }

        let glow = self.addRichGlow(
            to: wobble,
            word: word,
            font: font,
            color: textColor,
            textWidth: textWidth,
            textHeight: textHeight,
            scale: scale,
            isRightToLeft: isRightToLeft
        )
        self.richWordLayers.append(
            RichWordLayers(
                word: word,
                textWidth: textWidth,
                contentWidth: contentWidth,
                textHeight: textHeight,
                isRightToLeft: isRightToLeft,
                wobble: wobble,
                uniform: uniform,
                wordMask: wordMask,
                dimWord: dimWord,
                litBand: litBand,
                litPlain: litPlain,
                lettersGroup: lettersGroup,
                letters: letterEntries,
                waves: waves,
                glow: glow?.layer,
                glowMask: glow?.mask
            )
        )
    }

    /// The word's wobble: a translation and a horizontal scale about its centre.
    private func addWobbleAnimation(
        to layer: CALayer,
        word: KaraokeWord,
        textWidth: CGFloat,
        textHeight: CGFloat
    ) {
        guard self.emphasis > 0 else {
            layer.transform = CATransform3DIdentity
            return
        }
        let durationMs = max(1, self.timing.wobbleDurationMs)
        let startMs = word.fillStartMs
        let samples = self.sampleCount(durationMs: durationMs)
        let center = CGPoint(x: textWidth / 2, y: textHeight / 2)
        var transforms: [NSValue] = []
        transforms.reserveCapacity(samples + 1)
        for step in 0 ... samples {
            let time = startMs + durationMs * Double(step) / Double(samples)
            let value = RichLyricsAnimation.wobble(for: word, at: time, timing: self.timing)
            transforms.append(
                NSValue(
                    caTransform3D: Self.wordTransform(
                        center: center,
                        travelPoints: self.fontSize * CGFloat(value.travelEm),
                        liftPoints: self.fontSize * CGFloat(value.liftEm),
                        scaleX: CGFloat(value.scale)
                    )
                )
            )
        }
        layer.transform = CATransform3DIdentity
        self.addTransformAnimation(
            to: layer,
            key: "wobble",
            startMs: startMs,
            durationMs: durationMs,
            values: transforms
        )
    }

    /// The bloom behind a rich word: the baked blurred word cut by the same swipe band, fading on
    /// `RichLyricsAnimation.glow`. It is hidden, and so culled, whenever the glow is at zero.
    @discardableResult
    private func addRichGlow(
        to wobble: CALayer,
        word: KaraokeWord,
        font: NSFont,
        color: CGColor,
        textWidth: CGFloat,
        textHeight: CGFloat,
        scale: CGFloat,
        isRightToLeft: Bool
    ) -> (layer: CALayer, mask: CAGradientLayer)? {
        let glowsForWord = !self.timing.glowOnlyOnLongWords
            || RichLyricsAnimation.isLongWord(word, timing: self.timing)
        guard self.showsGlow,
              glowsForWord,
              self.timing.glowShrinksRadius || self.emphasis > 0
        else { return nil }

        let radius = self.fontSize * CGFloat(self.timing.glowRadiusEm)
        guard let made = self.makeGlow(
            word: word,
            font: font,
            color: color,
            lineHeight: textHeight,
            radius: radius,
            scale: scale,
            makeMask: { maskSize, padding in
                let bandMask = self.makeBandMask(
                    width: textWidth,
                    height: max(textHeight, 1),
                    isRightToLeft: isRightToLeft,
                    maskSize: maskSize,
                    padding: padding
                )
                self.addBandAnimations(
                    to: bandMask,
                    word: word,
                    isRightToLeft: isRightToLeft,
                    textWidth: textWidth,
                    padding: padding
                )
                return bandMask
            }
        ) else { return nil }
        let glow = made.layer
        glow.isHidden = true
        wobble.addSublayer(glow)

        let durationMs = max(
            word.durationMs * self.timing.glowDurationRatio,
            self.timing.glowMinimumDurationMs
        )
        let samples = self.sampleCount(durationMs: durationMs)
        var values: [NSNumber] = []
        values.reserveCapacity(samples + 1)
        for step in 0 ... samples {
            let time = word.fillStartMs + durationMs * Double(step) / Double(samples)
            let strength = RichLyricsAnimation.glow(for: word, at: time, timing: self.timing)
            let opacity: Double
            if self.timing.glowShrinksRadius {
                // Braccato shrinks the blur radius to nothing; the radius here is fixed and the
                // bloom fades instead (`RichLyricsAnimation.glow`'s note in the SwiftUI renderer
                // says the same of its own fixed radius).
                opacity = self.timing.glowOpacity * strength
            } else {
                opacity = self.timing.glowOpacity * self.emphasis * strength
            }
            values.append(NSNumber(value: opacity))
        }
        self.addOpacityAnimation(
            to: glow,
            key: "glowOpacity",
            startMs: word.fillStartMs,
            durationMs: durationMs,
            values: values
        )
        self.addVisibilityAnimation(
            to: glow,
            key: "visibility",
            events: self.visibilityEvents(
                initial: false,
                changes: [
                    (word.fillStartMs, true),
                    (word.fillStartMs + durationMs, false),
                ]
            )
        )
        return (glow, made.mask)
    }

    /// One word of a Braccato line-synced line: it fades in on its own staggered start and lifts
    /// with the demo's wobble and letter wave, with no bloom.
    private func buildLineSyncedRichWord(
        word: KaraokeWord,
        container: CALayer,
        textWidth: CGFloat,
        lineHeight: CGFloat,
        image: CGImage?,
        imageSize: CGSize,
        scale: CGFloat,
        dimOpacity: Double
    ) {
        let dim = self.makeTextLayer(image: image, imageSize: imageSize, scale: scale, opacity: Float(dimOpacity))
        let lit = self.makeTextLayer(image: image, imageSize: imageSize, scale: scale, opacity: 0)
        container.addSublayer(dim)
        container.addSublayer(lit)

        let fadeMs = max(1, self.timing.lineFadeInMs)
        let fadeSamples = self.sampleCount(durationMs: fadeMs)
        var dimValues: [NSNumber] = []
        var litValues: [NSNumber] = []
        for step in 0 ... fadeSamples {
            let time = word.fillStartMs + fadeMs * Double(step) / Double(fadeSamples)
            let appear = RichLyricsAnimation.lineFadeIn(for: word, at: time, timing: self.timing)
            // As in `BraccatoLineSyncedWordView`: the dim copy stays at full dim opacity under the
            // fading-in lit copy and is removed once the word has fully appeared.
            dimValues.append(NSNumber(value: appear < 1 ? dimOpacity : 0))
            litValues.append(NSNumber(value: appear))
        }
        self.addOpacityAnimation(
            to: dim,
            key: "appearDim",
            startMs: word.fillStartMs,
            durationMs: fadeMs,
            values: dimValues
        )
        self.addOpacityAnimation(
            to: lit,
            key: "appearLit",
            startMs: word.fillStartMs,
            durationMs: fadeMs,
            values: litValues
        )

        let holdMs = max(1, max(self.timing.wobbleDurationMs, self.timing.letterWaveDurationMs))
        let holdSamples = self.sampleCount(durationMs: holdMs)
        var transforms: [NSValue] = []
        transforms.reserveCapacity(holdSamples + 1)
        for step in 0 ... holdSamples {
            let time = word.fillStartMs + holdMs * Double(step) / Double(holdSamples)
            let wobble = RichLyricsAnimation.wobble(for: word, at: time, timing: self.timing)
            let liftEm = wobble.liftEm + Self.lineSyncedWaveLiftEm(
                word: word,
                at: time,
                timing: self.timing
            )
            transforms.append(
                NSValue(caTransform3D: CATransform3DMakeTranslation(0, self.fontSize * CGFloat(liftEm), 0))
            )
        }
        container.transform = CATransform3DIdentity
        self.addTransformAnimation(
            to: container,
            key: "lineLift",
            startMs: word.fillStartMs,
            durationMs: holdMs,
            values: transforms
        )
        self.lineWordLayers.append(
            LineWordLayers(word: word, container: container, dim: dim, lit: lit)
        )
        _ = textWidth
        _ = lineHeight
    }

    /// The `0.9 s` letter wave at the word's own clock: rises to `0.05em` at 40% and settles at
    /// `0.02em`, where it stays while the line is being sung (`BraccatoLineSyncedWordView`).
    static func lineSyncedWaveLiftEm(
        word: KaraokeWord,
        at timeMs: Double,
        timing: RichLyricsTiming
    ) -> Double {
        let elapsed = timeMs - word.fillStartMs
        guard elapsed > 0 else { return 0 }
        let duration = max(1, timing.letterWaveDurationMs)
        if elapsed >= duration { return timing.letterWaveSettleEm }
        let progress = elapsed / duration
        let crest = timing.letterWaveCrestOffset
        if progress < crest {
            return timing.letterWaveLiftEm * RichLyricsCurve.easeInOut.value(at: progress / crest)
        }
        let fall = RichLyricsCurve.easeOut.value(at: (progress - crest) / (1 - crest))
        return timing.letterWaveLiftEm
            + (timing.letterWaveSettleEm - timing.letterWaveLiftEm) * fall
    }

    // MARK: Transforms

    /// Scales about `center` and lifts by `liftPoints` (positive is up in the layer's y-up box).
    ///
    /// `CATransform3DConcat(a, b)` applies `a` first and then `b` (Core Animation's row-vector
    /// matrices), so the order is: move the centre to the origin, scale, then put it back and lift.
    /// Reversing it scales the centre itself, which displaces every letter sideways by its
    /// distance from the origin instead of swelling it in its own cell.
    static func letterTransform(center: CGPoint, liftPoints: CGFloat, scale: CGFloat) -> CATransform3D {
        CATransform3DConcat(
            CATransform3DConcat(
                CATransform3DMakeTranslation(-center.x, -center.y, 0),
                CATransform3DMakeScale(scale, scale, 1)
            ),
            CATransform3DMakeTranslation(center.x, center.y + liftPoints, 0)
        )
    }

    /// Scales horizontally about `center` and translates by a sideways travel and an upward lift.
    static func wordTransform(
        center: CGPoint,
        travelPoints: CGFloat,
        liftPoints: CGFloat,
        scaleX: CGFloat
    ) -> CATransform3D {
        CATransform3DConcat(
            CATransform3DConcat(
                CATransform3DMakeTranslation(-center.x, -center.y, 0),
                CATransform3DMakeScale(scaleX, 1, 1)
            ),
            CATransform3DMakeTranslation(center.x + travelPoints, center.y + liftPoints, 0)
        )
    }

    // MARK: Keyframe timing

    private func sampleCount(durationMs: Double) -> Int {
        min(96, max(8, Int(ceil(durationMs / 16))))
    }

    /// Evenly spaced keyframe times across a window, about one every 20 ms, bounded so a long held
    /// word does not carry a huge keyframe list.
    static func keyframeTimes(
        startMs: Double,
        durationMs: Double,
        count: Int? = nil
    ) -> (keyTimes: [NSNumber], timesMs: [Double]) {
        let samples = count.map { max(1, $0 - 1) } ?? min(48, max(8, Int(ceil(durationMs / 20))))
        var keyTimes: [NSNumber] = []
        var timesMs: [Double] = []
        keyTimes.reserveCapacity(samples + 1)
        timesMs.reserveCapacity(samples + 1)
        for step in 0 ... samples {
            let fraction = Double(step) / Double(samples)
            keyTimes.append(NSNumber(value: fraction))
            timesMs.append(startMs + durationMs * fraction)
        }
        return (keyTimes, timesMs)
    }

    // MARK: Text

    private static func nsWeight(for weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }

    /// Rasterizes one word once, at the display's backing scale, in the text colour.
    static func textImage(
        text: String,
        font: NSFont,
        color: CGColor,
        scale: CGFloat,
        lineHeight: CGFloat
    ) -> (image: CGImage, size: CGSize)? {
        guard !text.isEmpty else { return nil }
        let nsColor = NSColor(cgColor: color) ?? NSColor.labelColor
        let attributed = NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: nsColor]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pointSize = CGSize(
            width: max(1, ceil(advance)),
            height: max(1, ceil(lineHeight))
        )
        let pixelWidth = max(1, Int(ceil(pointSize.width * scale)))
        let pixelHeight = max(1, Int(ceil(pointSize.height * scale)))
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.scaleBy(x: scale, y: scale)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(true)
        // Baseline at the bottom of the line box, leaving the leading at the top the way a line box
        // set by `KaraokeLineLayout.lineHeight` does.
        context.textPosition = CGPoint(x: 0, y: -font.descender)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return nil }
        return (image, pointSize)
    }
}

private extension KaraokeLineLayout {
    /// The width a line's flow is bounded by: the scene's own width.
    func widthForFlow(size: CGSize) -> CGFloat {
        size.width
    }
}

// MARK: - KaraokeLayerLineView

/// A karaoke line drawn by `KaraokeLayerScene` and driven by the row's playback clock from a
/// display link inside the view.
///
/// The SwiftUI side only configures the scene. Once it is live, the display link calls the playback
/// clock and writes one `timeOffset` per frame — no SwiftUI body evaluation, no text layout and no
/// view diffing per frame. That is the difference from the SwiftUI path, which rebuilt and
/// re-rasterized the line's text layers on every tick.
@available(macOS 26.0, *)
struct KaraokeLayerLineView: NSViewRepresentable {
    let layout: KaraokeLineLayout
    let line: SyncedLyricLine
    let status: SyncedLyrics.LineStatus
    let isLive: Bool
    let clock: LyricsPlaybackClock
    let minimumFrameInterval: Double?
    var color: Color = .primary
    var dimOpacity: Double = 0.32
    var emphasis: Double = 1.0
    var showsGlow: Bool = true
    var lineSpacing: CGFloat = 2
    var style: LyricsAnimationStyle = .appleMusic
    var richTiming: RichLyricsTiming = .standard
    var isTrailingAligned: Bool = false
    var lineEmphasis: LyricLineEmphasis = .current

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context _: Context) -> KaraokeLayerHostView {
        KaraokeLayerHostView()
    }

    func updateNSView(_ view: KaraokeLayerHostView, context _: Context) {
        // Before the view has a frame its bounds are zero: leave the scene to `layout()`, which
        // builds it once at the real width instead of building it at a guessed width and again
        // when SwiftUI lays it out.
        let width = view.bounds.width > 0.5 ? view.bounds.width : 0
        view.update(
            layout: self.layout,
            line: self.line,
            status: self.status,
            isLive: self.isLive,
            clock: self.clock,
            minimumFrameInterval: self.minimumFrameInterval,
            color: self.color,
            colorScheme: self.colorScheme,
            dimOpacity: self.dimOpacity,
            emphasis: self.emphasis,
            showsGlow: self.showsGlow,
            lineSpacing: self.lineSpacing,
            style: self.style,
            richTiming: self.richTiming,
            isTrailingAligned: self.isTrailingAligned,
            isRightToLeft: self.layoutDirection == .rightToLeft,
            lineEmphasis: self.lineEmphasis,
            width: width
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: KaraokeLayerHostView, context _: Context) -> CGSize? {
        guard !self.layout.isLineSynced || self.style == .braccato else { return nil }
        let maxWidth = proposal.width ?? .infinity
        let rows = KaraokeFlow.rows(
            widths: self.layout.textWidths,
            gaps: self.layout.gaps,
            maxWidth: maxWidth
        )
        let naturalWidth = rows.map(\.width).max() ?? 0
        let width = proposal.width ?? naturalWidth
        let height = KaraokeFlow.height(
            rowCount: rows.count,
            lineHeight: self.layout.lineHeight,
            lineSpacing: self.lineSpacing
        )
        return CGSize(width: width, height: height)
    }
}

// MARK: - KaraokeLayerHostView

/// Hosts one `KaraokeLayerScene` and advances it on a display link while the row is live.
@available(macOS 26.0, *)
@MainActor
final class KaraokeLayerHostView: NSView {
    private struct Inputs: Equatable {
        let layout: KaraokeLineLayout
        let lineSpacing: CGFloat
        let dimOpacity: Double
        let emphasis: Double
        let showsGlow: Bool
        let style: LyricsAnimationStyle
        let richTiming: RichLyricsTiming
        let isTrailingAligned: Bool
        let isRightToLeft: Bool
        let color: Color
        let colorScheme: ColorScheme
        let staticState: KaraokeLayerScene.StaticRowState?
    }

    private var scene: KaraokeLayerScene?
    private var inputs: Inputs?
    private var currentWidth: CGFloat = 0
    private var currentScale: CGFloat = 0

    /// The layer the emphasis transform and opacity are applied to. It is our own sublayer rather
    /// than the view's backing layer: AppKit resets the backing layer's transform when it attaches
    /// the view, which left settled rows at full scale until a hover changed their emphasis again.
    private struct AppliedEmphasis: Equatable {
        let emphasis: LyricLineEmphasis
        let trailing: Bool
        let bounds: CGSize
    }

    private let emphasisLayer = CALayer()
    private var lineEmphasis: LyricLineEmphasis = .current
    private var lineEmphasisTrailing = false
    private var appliedEmphasis: AppliedEmphasis?

    private var line: SyncedLyricLine?
    private var words: [KaraokeWord] = []
    private var status: SyncedLyrics.LineStatus = .upcoming
    private var isLive = false
    private var style: LyricsAnimationStyle = .appleMusic
    private var clock: LyricsPlaybackClock?
    private var minimumFrameInterval: Double?

    private var link: CADisplayLink?
    private var lastTickDate: Date?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.configureLayers()
    }

    private func configureLayers() {
        self.wantsLayer = true
        self.layer?.masksToBounds = false
        self.emphasisLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        self.emphasisLayer.masksToBounds = false
        self.layer?.addSublayer(self.emphasisLayer)
    }

    /// Nothing in a line is a target; the row above owns the seek tap.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        if self.bounds.width > 0.5, self.inputs != nil {
            let widthChanged = abs(self.bounds.width - self.currentWidth) > 0.5
            let scaleChanged = self.currentScale > 0 && abs(self.backingScale - self.currentScale) > 0.01
            if self.scene == nil || widthChanged || scaleChanged {
                self.rebuildScene(width: self.bounds.width)
            }
        }
        if self.inputs != nil {
            self.applyLineEmphasis(animated: false)
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if self.inputs != nil {
            self.applyLineEmphasis(animated: false)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if self.inputs != nil {
            self.applyLineEmphasis(animated: false)
        }
        self.updateTicking()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            self.stopLink()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // AppKit calls this for the whole subtree whenever SwiftUI changes a view's frame
        // transform — every frame of a scroll or emphasis animation — not only when the
        // display scale changes. Rebuilding on every callback rebuilt every visible row's
        // whole scene per animation frame, which is what made line changes stutter. Only a
        // real scale change needs fresh text rasters.
        guard self.inputs != nil, self.bounds.width > 0.5, self.currentScale > 0 else { return }
        let scale = self.backingScale
        guard abs(scale - self.currentScale) > 0.01 else { return }
        self.rebuildScene(width: self.bounds.width)
    }

    func update(
        layout: KaraokeLineLayout,
        line: SyncedLyricLine,
        status: SyncedLyrics.LineStatus,
        isLive: Bool,
        clock: LyricsPlaybackClock,
        minimumFrameInterval: Double?,
        color: Color,
        colorScheme: ColorScheme,
        dimOpacity: Double,
        emphasis: Double,
        showsGlow: Bool,
        lineSpacing: CGFloat,
        style: LyricsAnimationStyle,
        richTiming: RichLyricsTiming,
        isTrailingAligned: Bool,
        isRightToLeft: Bool,
        lineEmphasis: LyricLineEmphasis,
        width: CGFloat
    ) {
        self.line = line
        self.words = layout.words
        self.status = status
        self.isLive = isLive
        self.style = style
        self.clock = clock
        self.minimumFrameInterval = minimumFrameInterval
        let emphasisChanged = self.appliedEmphasis.map {
            $0.emphasis != lineEmphasis || $0.trailing != isTrailingAligned
        } ?? false
        self.lineEmphasis = lineEmphasis
        self.lineEmphasisTrailing = isTrailingAligned

        let inputs = Inputs(
            layout: layout,
            lineSpacing: lineSpacing,
            dimOpacity: dimOpacity,
            emphasis: emphasis,
            showsGlow: showsGlow,
            style: style,
            richTiming: richTiming,
            isTrailingAligned: isTrailingAligned,
            isRightToLeft: isRightToLeft,
            color: color,
            colorScheme: colorScheme,
            staticState: !isLive && self.status == .previous
                ? .previous
                : (!isLive && self.status == .upcoming ? .upcoming : nil)
        )
        let inputsChanged = inputs != self.inputs
        if inputsChanged {
            self.inputs = inputs
        }
        let widthKnown = width > 0.5
        let widthChanged = widthKnown && abs(width - self.currentWidth) > 0.5
        let scaleChanged = widthKnown && self.currentScale > 0 && abs(self.backingScale - self.currentScale) > 0.01
        if widthKnown, self.scene == nil || inputsChanged || widthChanged || scaleChanged {
            self.inputs = inputs
            self.rebuildScene(width: width)
        }

        self.updateTicking()
        if isLive {
            self.scene?.setTime(clock.displayPositionMs)
        } else {
            self.renderStatic()
        }
        self.applyLineEmphasis(animated: emphasisChanged && self.window != nil)
    }

    // MARK: Row emphasis

    /// Puts the row's line emphasis (opacity, scale about the singer's edge, and drift) on the
    /// dedicated emphasis layer that wraps the scene.
    ///
    /// The surrounding SwiftUI row leaves these properties alone for layer-drawn rows. SwiftUI
    /// animating them over an `NSViewRepresentable` re-ran its attribute graph and AppKit layout
    /// for the whole visible column on every frame of a line change; animating this layer keeps
    /// the same motion without any SwiftUI work per frame. The layer is our own sublayer, not the
    /// view's backing layer, because AppKit resets a backing layer's transform when it attaches the
    /// view. Its anchor is its leading edge at vertical centre, so a scale pivots there; for a
    /// trailing row the scale's half-width offset moves the pivot to that edge instead.
    private func applyLineEmphasis(animated: Bool) {
        self.syncEmphasisLayerGeometry()
        let emphasis = self.lineEmphasis
        let trailing = self.lineEmphasisTrailing
        let size = self.bounds.size
        guard size.width > 0.5, size.height > 0.5,
              self.emphasisLayer.superlayer === self.layer
        else { return }
        let target = AppliedEmphasis(emphasis: emphasis, trailing: trailing, bounds: size)
        if self.appliedEmphasis == target { return }

        let layer = self.emphasisLayer
        let scale = emphasis.scale
        let anchor = CGPoint(x: layer.anchorPoint.x * size.width, y: layer.anchorPoint.y * size.height)
        let targetAnchor = CGPoint(x: trailing ? size.width : 0, y: size.height / 2)
        // The emphasis layer sits in the host layer's coordinate space; its axis is y-up unless
        // the host layer is geometry-flipped. The drift is a screen-space offset (positive down).
        let flippedParent = layer.superlayer?.isGeometryFlipped ?? false
        let driftY = flippedParent ? emphasis.drift : -emphasis.drift
        var transform = CATransform3DIdentity
        transform.m11 = scale
        transform.m22 = scale
        transform.m41 = (1 - scale) * (targetAnchor.x - anchor.x)
        transform.m42 = (1 - scale) * (targetAnchor.y - anchor.y) + driftY
        let opacity = Float(emphasis.opacity)

        let emphasisAnimations = layer.animationKeys()?.contains { $0.hasPrefix("lineEmphasis.") } ?? false
        let fromTransform: CATransform3D
        let fromOpacity: Float
        if emphasisAnimations, let presentation = layer.presentation() {
            fromTransform = presentation.transform
            fromOpacity = presentation.opacity
        } else {
            fromTransform = layer.transform
            fromOpacity = layer.opacity
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = transform
        layer.opacity = opacity
        CATransaction.commit()

        self.appliedEmphasis = target

        layer.removeAnimation(forKey: "lineEmphasis.transform")
        layer.removeAnimation(forKey: "lineEmphasis.opacity")
        guard animated else { return }
        let duration = KaraokeTiming.standard.scrollLeadMs / 1000
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = NSValue(caTransform3D: fromTransform)
        transformAnimation.toValue = NSValue(caTransform3D: transform)
        transformAnimation.duration = duration
        transformAnimation.timingFunction = timing
        layer.add(transformAnimation, forKey: "lineEmphasis.transform")
        let opacityAnimation = CABasicAnimation(keyPath: "opacity")
        opacityAnimation.fromValue = fromOpacity
        opacityAnimation.toValue = opacity
        opacityAnimation.duration = duration
        opacityAnimation.timingFunction = timing
        layer.add(opacityAnimation, forKey: "lineEmphasis.opacity")
    }

    /// Keeps the emphasis wrapper covering the host view's bounds, with its anchor at the leading
    /// edge's vertical centre.
    private func syncEmphasisLayerGeometry() {
        guard let hostLayer = self.layer else { return }
        if self.emphasisLayer.superlayer !== hostLayer {
            self.emphasisLayer.removeFromSuperlayer()
            hostLayer.addSublayer(self.emphasisLayer)
        }
        let size = self.bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        let bounds = CGRect(origin: .zero, size: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.emphasisLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        self.emphasisLayer.bounds = bounds
        self.emphasisLayer.position = CGPoint(x: 0, y: size.height / 2)
        if let root = self.scene?.rootLayer, root.frame.size != size {
            root.frame = bounds
        }
        CATransaction.commit()
    }

    // MARK: Scene

    private var backingScale: CGFloat {
        self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func rebuildScene(width: CGFloat) {
        guard let inputs = self.inputs else { return }
        self.currentWidth = width
        let scale = self.backingScale
        self.currentScale = scale
        self.syncEmphasisLayerGeometry()
        let scene = KaraokeLayerScene(
            layout: inputs.layout,
            textColor: Self.resolvedTextColor(inputs.color, colorScheme: inputs.colorScheme),
            width: width,
            lineSpacing: inputs.lineSpacing,
            dimOpacity: inputs.dimOpacity,
            emphasis: inputs.emphasis,
            showsGlow: inputs.showsGlow,
            style: inputs.style,
            timing: inputs.richTiming,
            isTrailingAligned: inputs.isTrailingAligned,
            isRightToLeft: inputs.isRightToLeft,
            scale: scale,
            staticState: inputs.staticState
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.scene?.rootLayer.removeFromSuperlayer()
        scene.rootLayer.frame = CGRect(origin: .zero, size: self.bounds.size)
        self.emphasisLayer.addSublayer(scene.rootLayer)
        CATransaction.commit()
        self.scene = scene

        if self.isLive {
            scene.setTime(self.clock?.displayPositionMs ?? 0)
        } else {
            self.renderStatic()
        }
    }

    /// Resolves a SwiftUI colour to a concrete sRGB `CGColor` in the row's appearance, because text
    /// is rasterized into a bitmap once and cannot carry a dynamic colour.
    ///
    /// `.primary` is the full label colour here — opaque white in dark mode, opaque black in light,
    /// like the fullscreen sheet's white. `NSColor(Color.primary)` is the *translucent* label colour
    /// (about 85% alpha), and a baked text raster cannot pick up the vibrancy that makes SwiftUI's
    /// own `.primary` text opaque on the glass lyric surfaces; the sung line came out grey instead
    /// of the full white/black it was.
    static func resolvedTextColor(_ color: Color, colorScheme: ColorScheme) -> CGColor {
        if color == .primary {
            let full: NSColor = colorScheme == .dark
                ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            return full.cgColor
        }
        let nsColor = NSColor(color)
        let appearanceName: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
        let appearance = NSAppearance(named: appearanceName)
        var resolved: CGColor = NSColor.labelColor.cgColor
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = (nsColor.usingColorSpace(.sRGB) ?? nsColor).cgColor
            }
        } else {
            resolved = (nsColor.usingColorSpace(.sRGB) ?? nsColor).cgColor
        }
        return resolved
    }

    // MARK: Clock

    private func updateTicking() {
        guard self.isLive, self.window != nil else {
            self.stopLink()
            return
        }

        if self.link == nil {
            // A display link from the screen, not from the view: `NSView.displayLink` stops ticking for
            // a window that is offscreen (the offscreen probe hosts one), while the screen's link keeps
            // the row's clock advancing whenever the row is live. A row in a hidden, covered or
            // occluded window is not live (`KaraokeFrameBudget.plan`), so its link is stopped anyway.
            let link = (self.window?.screen ?? NSScreen.main)?.displayLink(
                target: self,
                selector: #selector(self.tick(_:))
            ) ?? self.displayLink(target: self, selector: #selector(self.tick(_:)))
            let fps = 1.0 / max(0.001, self.minimumFrameInterval ?? KaraokeFrameBudget.live)
            let rate = Float(min(max(fps, 1), 240))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
            link.add(to: .main, forMode: .common)
            self.link = link
            self.lastTickDate = nil
        }
    }

    private func stopLink() {
        self.link?.invalidate()
        self.link = nil
        self.lastTickDate = nil
    }

    @objc private func tick(_: CADisplayLink) {
        guard let clock = self.clock, let scene = self.scene else { return }
        let now = Date()
        if let minimum = self.minimumFrameInterval, let last = self.lastTickDate,
           now.timeIntervalSince(last) < minimum * 0.9
        {
            return
        }
        self.lastTickDate = now
        let time = clock.advance(to: now)
        #if DEBUG
        KaraokeDrawProbe.record(isLive: true)
        #endif
        scene.setTime(time)
    }

    private func renderStatic() {
        guard let scene = self.scene, let line = self.line else { return }
        let time: Double
        if self.style == .braccato, self.status == .previous, let settled = scene.settledTimeMs {
            // Braccato holds its settled lift (`fill: forwards`): the settled frame is the latest
            // moment any word's animation ends, not the end of its fill.
            time = settled
        } else {
            time = KaraokeFillModel.staticTimeMs(for: self.status, words: self.words, line: line)
        }
        scene.setTime(time)
        #if DEBUG
        KaraokeDrawProbe.record(isLive: false)
        #endif
    }
}
