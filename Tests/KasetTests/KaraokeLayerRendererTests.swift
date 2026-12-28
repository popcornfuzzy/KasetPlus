import AppKit
import CoreGraphics
import CoreImage
import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import Kaset

/// The Core Animation karaoke renderer: its flow, its layer tree, its keyframes, and what a
/// static frame renders to.
///
/// The live path's motion is Core Animation's, so these tests hold the baked-in structure: the
/// tree is built once, each word carries its fill window as keyframes on its mask, and a static
/// evaluation draws the fill where the model says it is.
@MainActor
@Suite
struct KaraokeLayerRendererTests {
    private static let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

    private static func line(_ text: String, words: [TimedWord], duration: Int = 2000) -> SyncedLyricLine {
        SyncedLyricLine(timeInMs: 0, duration: duration, text: text, words: words)
    }

    private static func scene(
        line: SyncedLyricLine,
        fontSize: CGFloat = 40,
        width: CGFloat = 320,
        lineSpacing: CGFloat = 2,
        emphasis: Double = 1,
        showsGlow: Bool = true,
        style: LyricsAnimationStyle = .appleMusic,
        timing: RichLyricsTiming = .standard,
        isTrailingAligned: Bool = false,
        isRightToLeft: Bool = false,
        staticState: KaraokeLayerScene.StaticRowState? = nil
    ) -> KaraokeLayerScene {
        let layout = KaraokeLineLayout(line: line, fontSize: fontSize, style: style)
        return KaraokeLayerScene(
            layout: layout,
            textColor: Self.black,
            width: width,
            lineSpacing: lineSpacing,
            dimOpacity: 0.32,
            emphasis: emphasis,
            showsGlow: showsGlow,
            style: style,
            timing: timing,
            isTrailingAligned: isTrailingAligned,
            isRightToLeft: isRightToLeft,
            scale: 1,
            staticState: staticState
        )
    }

    @Test("Primary lyric text resolves to the full label colour, not the translucent label colour")
    func primaryTextResolvesToFullLabelColour() throws {
        let dark = try #require(KaraokeLayerHostView.resolvedTextColor(.primary, colorScheme: .dark).components)
        #expect(dark.count == 4)
        #expect(abs(dark[0] - 1) < 0.001 && abs(dark[1] - 1) < 0.001 && abs(dark[2] - 1) < 0.001)
        #expect(abs(dark[3] - 1) < 0.001, "dark-mode primary text is translucent white")

        let light = try #require(KaraokeLayerHostView.resolvedTextColor(.primary, colorScheme: .light).components)
        #expect(light.count == 4)
        #expect(abs(light[0]) < 0.001 && abs(light[1]) < 0.001 && abs(light[2]) < 0.001)
        #expect(abs(light[3] - 1) < 0.001, "light-mode primary text is translucent black")

        // Secondary text keeps its translucent colour.
        let secondary = try #require(KaraokeLayerHostView.resolvedTextColor(.secondary, colorScheme: .dark).components)
        #expect(secondary[3] < 0.7)
    }

    // MARK: Flow

    @Test("Flow wraps greedily and places trailing and right-to-left rows from the trailing edge")
    func flowPlacement() throws {
        let widths: [CGFloat] = [40, 50, 30, 60]
        let gaps: [CGFloat] = [0, 10, 10, 10]

        let rows = KaraokeFlow.rows(widths: widths, gaps: gaps, maxWidth: 100)
        #expect(rows.count == 2)
        #expect(rows[0].indices == [0, 1])
        #expect(rows[0].width == 100)
        #expect(rows[1].indices == [2, 3])
        #expect(rows[1].width == 100)

        let lead = KaraokeFlow.origins(
            row: rows[0],
            widths: widths,
            gaps: gaps,
            boundsWidth: 200,
            isRightToLeft: false,
            isTrailingAligned: false
        )
        #expect(lead.map(\.x) == [0, 50])

        let trailing = KaraokeFlow.origins(
            row: rows[0],
            widths: widths,
            gaps: gaps,
            boundsWidth: 200,
            isRightToLeft: false,
            isTrailingAligned: true
        )
        #expect(trailing.map(\.x) == [100, 150])

        let rtl = KaraokeFlow.origins(
            row: rows[0],
            widths: widths,
            gaps: gaps,
            boundsWidth: 200,
            isRightToLeft: true,
            isTrailingAligned: false
        )
        // Reading order starts at the trailing edge: the first word's right edge is the bounds' edge.
        #expect(rtl[0].x == 160)
        #expect(rtl[1].x == 100)
    }

    // MARK: Tree

    @Test("A word-timed line is one container per word with switched plain states and crest boxes")
    func layerTreeStructure() throws {
        let line = Self.line(
            "alpha bravo",
            words: [TimedWord(timeInMs: 0, word: "alpha"), TimedWord(timeInMs: 500, word: " bravo")]
        )
        let layout = KaraokeLineLayout(line: line, fontSize: 40, style: .appleMusic)
        let scene = Self.scene(line: line)

        let containers = try #require(scene.rootLayer.sublayers)
        #expect(containers.count == 2)

        let firstWidth = layout.textWidths[0]
        let secondWidth = layout.textWidths[1]
        let gap = layout.gaps[1]
        #expect(abs(containers[0].frame.minX) < 0.01)
        // Word origins snap to the backing pixel grid (scale 1 here), so allow half a point.
        #expect(abs(containers[1].frame.minX - (firstWidth + gap)) <= 0.5)
        #expect(containers[0].frame.minY == scene.size.height - layout.lineHeight)
        #expect(abs(containers[0].frame.height - layout.lineHeight) < 0.01)
        #expect(abs(containers[0].frame.width - firstWidth) < 0.01)
        #expect(abs(containers[1].frame.width - secondWidth) < 0.01)

        for container in containers {
            let sublayers = try #require(container.sublayers)
            // Dim word, plain lit word, halo, then the four crest-cut boxes.
            #expect(sublayers.count == 7)
            let dimWord = sublayers[0], litPlain = sublayers[1], glow = sublayers[2]
            let dimBase = sublayers[3], dimCrest = sublayers[4]
            let litBase = sublayers[5], litCrest = sublayers[6]
            #expect(dimWord.animation(forKey: "visibility") is CAKeyframeAnimation)
            #expect(litPlain.animation(forKey: "visibility") is CAKeyframeAnimation)
            #expect(dimWord.contents != nil)
            #expect(litPlain.contents != nil)
            #expect(dimWord.mask == nil)
            #expect(litPlain.mask == nil)

            // The halo is a baked blurred bitmap, not a live Core Image filter.
            #expect(glow.filters == nil)
            let glowSource = try #require(glow.sublayers?.first)
            #expect(glowSource.contents != nil)
            let glowMask = try #require(glowSource.mask as? CAGradientLayer)
            #expect(glowMask.bounds.size == glowSource.bounds.size)
            #expect(glowMask.position == .zero)
            #expect(glow.position.x < 0 && glow.position.y < 0)
            #expect(glow.frame.maxX > container.bounds.width)
            #expect(glow.frame.maxY > container.bounds.height)
            #expect(glow.animation(forKey: "visibility") is CAKeyframeAnimation)
            #expect(glow.animation(forKey: "glowOpacity") is CAKeyframeAnimation)

            for box in [dimBase, dimCrest, litBase, litCrest] {
                #expect(box.mask is CAShapeLayer)
                #expect(box.animation(forKey: "visibility") is CAKeyframeAnimation)
            }
            for box in [dimBase, dimCrest] {
                let dim = try #require(box.sublayers?.first)
                #expect(abs(Double(dim.opacity) - 0.32) < 0.0001)
            }
            #expect((dimBase.mask as? CAShapeLayer)?.animation(forKey: "basePath") is CAKeyframeAnimation)
            #expect((dimCrest.mask as? CAShapeLayer)?.animation(forKey: "crestPath") is CAKeyframeAnimation)
            #expect(dimCrest.animation(forKey: "crestLift") is CAKeyframeAnimation)
            #expect((litBase.mask as? CAShapeLayer)?.animation(forKey: "basePath") is CAKeyframeAnimation)
            #expect((litCrest.mask as? CAShapeLayer)?.animation(forKey: "crestPath") is CAKeyframeAnimation)
            #expect(litCrest.animation(forKey: "crestLift") is CAKeyframeAnimation)

            for box in [litBase, litCrest] {
                let lit = try #require(box.sublayers?.first)
                let mask = try #require(lit.mask as? CAGradientLayer)
                #expect(mask.colors?.count == 2)
                #expect(mask.locations?.count == 2)

                let start = try #require(mask.animation(forKey: "startPoint") as? CAKeyframeAnimation)
                let end = try #require(mask.animation(forKey: "endPoint") as? CAKeyframeAnimation)
                #expect(start.beginTime == end.beginTime)
                #expect(abs(start.duration - end.duration) < 0.0001)
                #expect(start.fillMode == .both)
                #expect(!start.isRemovedOnCompletion)
                #expect(start.values?.isEmpty == false)
                #expect(start.values?.count == end.values?.count)
                #expect(start.keyTimes?.count == start.values?.count)
            }
        }
    }

    @Test("A settled classic word composites only its one plain lit layer")
    func classicSettledTreeIsMinimal() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let scene = Self.scene(line: line)
        scene.applyStaticState(at: 60_000)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let sublayers = try #require(container.sublayers)
        let visible = sublayers.filter { !$0.isHidden }
        #expect(visible.count == 1)
        #expect(visible.first === sublayers[1])
        #expect(visible.first?.mask == nil)
    }

    @Test("The fill mask's keyframes run from clear to lit across the word's fill window")
    func fillKeyframesCoverTheWordWindow() throws {
        let line = Self.line(
            "MMMM",
            words: [TimedWord(timeInMs: 0, word: "MMMM")],
            duration: 1000
        )
        let layout = KaraokeLineLayout(line: line, fontSize: 40, style: .appleMusic)
        let word = try #require(layout.words.first)
        let scene = Self.scene(line: line)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let lit = try #require(container.sublayers?.last?.sublayers?.first)
        let mask = try #require(lit.mask as? CAGradientLayer)

        let start = try #require(mask.animation(forKey: "startPoint") as? CAKeyframeAnimation)
        #expect(abs(start.beginTime - (word.fillStartMs - scene.originMs) / 1000) < 0.0001)
        #expect(abs(start.duration - word.durationMs / 1000) < 0.0001)

        let values = try #require(start.values as? [NSValue]).map(\.pointValue)
        let ends = try #require((mask.animation(forKey: "endPoint") as? CAKeyframeAnimation)?.values as? [NSValue])
            .map(\.pointValue)
        // First keyframe: nothing lit — the stops sit before the leading edge, clear across the box.
        #expect(values.first!.x < 0)
        #expect(abs(ends.first!.x) < 0.0001)
        #expect(abs(values.first!.y - 0.5) < 0.0001)
        // Last keyframe: everything lit — the stops sit at and past the trailing edge.
        #expect(abs(values.last!.x - 1) < 0.0001)
        #expect(ends.last!.x > 1)
        #expect(abs(values.last!.y - 0.5) < 0.0001)
        // Distinct stops throughout: a CAGradientLayer with equal points spreads a full ramp.
        for (starts, finish) in zip(values, ends) {
            #expect(finish.x > starts.x)
        }
        // Monotone, so the fill never moves backwards.
        for (previous, next) in zip(values, values.dropFirst()) {
            #expect(next.x >= previous.x - 0.0001)
        }
    }

    @Test("The halo layer carries a baked blur bitmap and a zero-ended opacity envelope")
    func glowLayerEnvelope() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let scene = Self.scene(line: line, emphasis: 1, showsGlow: true)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let sublayers = try #require(container.sublayers)
        #expect(sublayers.count == 7)
        let glow = sublayers[2]

        // The blur is baked into the bitmap once, so no live Core Image filter sits in the tree.
        #expect(glow.filters == nil)
        let source = try #require(glow.sublayers?.first)
        #expect(source.contents != nil)
        #expect(source.mask is CAGradientLayer)
        let mask = try #require(source.mask as? CAGradientLayer)
        #expect(mask.animation(forKey: "startPoint") != nil)

        let animation = try #require(glow.animation(forKey: "glowOpacity") as? CAKeyframeAnimation)
        let values = try #require(animation.values as? [NSNumber]).map(\.doubleValue)
        #expect(abs(values.first ?? -1) < 0.0001)
        #expect(abs(values.last ?? -1) < 0.0001)
        #expect((values.max() ?? 0) > 0.1)
        #expect((values.max() ?? 0) <= 0.5 + 0.0001)

        // No decorations: no halo layer and no crest boxes: dim word, plain lit word, band lit word.
        let plain = Self.scene(line: line, emphasis: 0, showsGlow: true)
        let plainContainer = try #require(plain.rootLayer.sublayers?.first)
        #expect(plainContainer.sublayers?.count == 3)

        let hidden = Self.scene(line: line, emphasis: 1, showsGlow: false)
        let hiddenContainer = try #require(hidden.rootLayer.sublayers?.first)
        #expect(hiddenContainer.sublayers?.count == 6)
    }

    @Test("Right-to-left words fill from the trailing edge")
    func rightToLeftMaskMirrors() {
        let ltr = KaraokeLayerScene.maskPoints(
            fill: 0.4,
            wordWidth: 100,
            fontSize: 20,
            emphasis: 1,
            isRightToLeft: false
        )
        let rtl = KaraokeLayerScene.maskPoints(
            fill: 0.4,
            wordWidth: 100,
            fontSize: 20,
            emphasis: 1,
            isRightToLeft: true
        )
        #expect(abs(ltr.start.x - rtl.start.x - (2 * ltr.start.x - 1)) < 0.0001)
        #expect(abs(rtl.start.x + ltr.start.x - 1) < 0.0001)
        #expect(abs(rtl.end.x + ltr.end.x - 1) < 0.0001)
        #expect(rtl.start.x > rtl.end.x)
    }

    // MARK: Static frames

    @Test("A static evaluation puts the fill mask where the model says the fill is")
    func staticStateMatchesTheModel() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let layout = KaraokeLineLayout(line: line, fontSize: 40, style: .appleMusic)
        let word = try #require(layout.words.first)
        let scene = Self.scene(line: line)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let lit = try #require(container.sublayers?.last?.sublayers?.first)
        let mask = try #require(lit.mask as? CAGradientLayer)

        let unsung = KaraokeLayerScene.maskPoints(
            fill: word.fill(at: -500),
            wordWidth: layout.textWidths[0],
            fontSize: 40,
            emphasis: 1,
            isRightToLeft: false
        )
        scene.applyStaticState(at: -500)
        #expect(abs(mask.startPoint.x - unsung.start.x) < 0.0001)
        #expect(abs(mask.endPoint.x - unsung.end.x) < 0.0001)
        #expect(mask.startPoint.x < 0)
        #expect(abs(mask.endPoint.x) < 0.0001)

        let halfFill = word.fill(at: 480)
        #expect(halfFill > 0.1 && halfFill < 0.95)
        let half = KaraokeLayerScene.maskPoints(
            fill: halfFill,
            wordWidth: layout.textWidths[0],
            fontSize: 40,
            emphasis: 1,
            isRightToLeft: false
        )
        scene.applyStaticState(at: 480)
        #expect(abs(mask.startPoint.x - half.start.x) < 0.0001)
        #expect(abs(mask.endPoint.x - half.end.x) < 0.0001)
        #expect(mask.startPoint.x < mask.endPoint.x)

        scene.applyStaticState(at: 60_000)
        #expect(abs(mask.startPoint.x - 1) < 0.0001)
        #expect(mask.endPoint.x > 1)
    }

    @Test("The scene's timeline scrubs to a position without rebuilding")
    func timelineScrubsByTimeOffset() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let scene = Self.scene(line: line)
        #expect(scene.rootLayer.speed == 0)
        scene.setTime(scene.originMs + 1500)
        #expect(abs(scene.rootLayer.timeOffset - 1.5) < 0.0001)
        scene.setTime(scene.originMs - 500)
        #expect(scene.rootLayer.timeOffset == 0)
    }

    @Test("No animation starts at a zero begin time, which Core Animation anchors to commit time")
    func animationsAreAnchoredToTimelineOrigin() throws {
        let line = Self.line(
            "alpha bravo",
            words: [TimedWord(timeInMs: 0, word: "alpha"), TimedWord(timeInMs: 800, word: " bravo")],
            duration: 2000
        )
        let cases: [(LyricsAnimationStyle, RichLyricsTiming)] = [
            (.appleMusic, .standard),
            (.braccato, .braccato),
            (.betterLyrics, .standard),
        ]

        for (style, timing) in cases {
            let scene = Self.scene(line: line, style: style, timing: timing)
            var checked = 0
            var visibilityBegins: [CFTimeInterval] = []

            func check(_ layer: CALayer) {
                for key in layer.animationKeys() ?? [] {
                    guard let animation = layer.animation(forKey: key) else { continue }
                    checked += 1
                    // A begin time of exactly zero means "start now" to Core Animation: on the
                    // paused root it would anchor the animation to the clock when the scene is
                    // committed, shifting its keyframes by the whole elapsed part of the line.
                    #expect(animation.beginTime != 0, "\(style) \(key) begins at timeline zero")
                    #expect(animation.beginTime > 0, "\(style) \(key) has a negative begin time")
                    if key == "visibility" { visibilityBegins.append(animation.beginTime) }
                }
                if let mask = layer.mask { check(mask) }
                for sublayer in layer.sublayers ?? [] { check(sublayer) }
            }
            check(scene.rootLayer)
            #expect(checked > 0)
            #expect(visibilityBegins.contains { abs($0 - 0.000001) < 1e-9 })
        }
    }

    @Test("A row's line emphasis animates on the host layer without rebuilding its scene")
    func lineEmphasisAnimatesOnHostLayer() throws {
        let line = Self.line(
            "alpha bravo",
            words: [TimedWord(timeInMs: 0, word: "alpha"), TimedWord(timeInMs: 800, word: " bravo")],
            duration: 2000
        )
        let layout = KaraokeLineLayout(line: line, fontSize: 20, style: .braccato)
        let clock = LyricsPlaybackClock()

        let host = KaraokeLayerHostView()
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        func update(_ emphasis: LyricLineEmphasis, trailing: Bool = false) {
            host.update(
                layout: layout,
                line: line,
                status: .upcoming,
                isLive: false,
                clock: clock,
                minimumFrameInterval: nil,
                color: .white,
                colorScheme: .dark,
                dimOpacity: 0.32,
                emphasis: 1,
                showsGlow: true,
                lineSpacing: 2,
                style: .braccato,
                richTiming: .braccato,
                isTrailingAligned: trailing,
                isRightToLeft: false,
                lineEmphasis: emphasis,
                width: 320
            )
        }

        update(.current)
        // The emphasis lives on a child layer, not the AppKit-managed backing layer: AppKit
        // resets the backing layer's transform when it attaches the view.
        let layer = try #require(host.layer?.sublayers?.first)
        #expect(abs(layer.opacity - 1) < 0.001)
        #expect(layer.animation(forKey: "lineEmphasis.opacity") == nil)
        let root = try #require(layer.sublayers?.first)

        let leaving = LyricLineEmphasis.values(distance: -1)
        update(leaving)
        // The emphasis is the layer's own: the scene is kept, not rebuilt.
        #expect(layer.sublayers?.first === root)
        #expect(abs(Double(layer.opacity) - leaving.opacity) < 0.001)
        #expect(abs(layer.transform.m11 - leaving.scale) < 0.0001)
        #expect(abs(layer.transform.m22 - leaving.scale) < 0.0001)
        // Leading anchor: the scale pivots on the leading edge, drift follows screen direction.
        let size = layer.bounds.size
        let anchor = CGPoint(x: layer.anchorPoint.x * size.width, y: layer.anchorPoint.y * size.height)
        let flippedParent = layer.superlayer?.isGeometryFlipped ?? false
        let leadingDrift = (1 - leaving.scale) * (size.height / 2 - anchor.y)
            + (flippedParent ? leaving.drift : -leaving.drift)
        #expect(abs(layer.transform.m41 - (1 - leaving.scale) * (0 - anchor.x)) < 0.01)
        #expect(abs(layer.transform.m42 - leadingDrift) < 0.01)
        let transformAnimation = try #require(layer.animation(forKey: "lineEmphasis.transform") as? CABasicAnimation)
        let opacityAnimation = try #require(layer.animation(forKey: "lineEmphasis.opacity") as? CABasicAnimation)
        #expect(transformAnimation.duration == KaraokeTiming.standard.scrollLeadMs / 1000)
        #expect(opacityAnimation.duration == KaraokeTiming.standard.scrollLeadMs / 1000)
        #expect(transformAnimation.fromValue != nil)
        #expect(transformAnimation.toValue != nil)

        // Trailing anchor pivots on the other edge.
        update(leaving, trailing: true)
        #expect(abs(layer.transform.m41 - (1 - leaving.scale) * (size.width - anchor.x)) < 0.01)
    }

    @Test("Inactive rows hosted by SwiftUI keep their scaled emphasis without a hover")
    func inactiveRowsKeepEmphasisAfterHosting() throws {
        let lines = (0 ..< 6).map { index in
            SyncedLyricLine(
                timeInMs: index * 2000,
                duration: 2000,
                text: "alpha bravo",
                words: [
                    TimedWord(timeInMs: index * 2000, word: "alpha"),
                    TimedWord(timeInMs: index * 2000 + 900, word: " bravo"),
                ]
            )
        }
        let sheet = SyncedLyrics(lines: lines, source: "EmphasisHostingTest")
        let hosting = NSHostingView(
            rootView: SyncedLyricsDisplayView(
                lyrics: sheet,
                currentTimeMs: 2500,
                isPlaying: true,
                statedWindowVisible: true,
                reduceMotion: false,
                allowsScrolling: false,
                animationStyle: .braccato,
                palette: .fullscreen,
                onSeek: { _ in }
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        hosting.wantsLayer = true
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        func hosts(in view: NSView) -> [KaraokeLayerHostView] {
            var found: [KaraokeLayerHostView] = []
            if let host = view as? KaraokeLayerHostView { found.append(host) }
            for subview in view.subviews { found += hosts(in: subview) }
            return found
        }

        // Wait until SwiftUI attaches the hosted rows and finishes the layout that applies their
        // emphasis. The number of rows and the applied transform depend on when SwiftUI runs its
        // layout, so poll for the settled state instead of waiting a fixed time.
        let deadline = Date().addingTimeInterval(2)
        var hosted: [KaraokeLayerHostView] = []
        var scales: [CGFloat] = []
        var opacities: [Float] = []
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            hosted = hosts(in: hosting)
            scales = hosted.compactMap { $0.layer?.sublayers?.first?.transform.m11 }
            opacities = hosted.compactMap { $0.layer?.sublayers?.first?.opacity }
            if hosted.count >= 3,
               scales.contains(where: { $0 < 0.99 }),
               opacities.contains(where: { $0 < 0.99 }) {
                break
            }
        }

        #expect(hosted.count >= 3)
        #expect(scales.contains { $0 < 0.99 }, "inactive rows are still at full scale before any hover")
        #expect(opacities.contains { $0 < 0.99 })
    }

    @Test("Wrapped words are placed on more than one row")
    func wrappingAddsRows() throws {
        let line = Self.line(
            "alpha bravo charlie",
            words: [
                TimedWord(timeInMs: 0, word: "alpha"),
                TimedWord(timeInMs: 400, word: " bravo"),
                TimedWord(timeInMs: 800, word: " charlie"),
            ]
        )
        let layout = KaraokeLineLayout(line: line, fontSize: 20, style: .appleMusic)
        let width = layout.textWidths[0] + layout.gaps[1] + layout.textWidths[1] + 2
        let scene = Self.scene(line: line, fontSize: 20, width: width)

        let rows = KaraokeFlow.rows(
            widths: layout.textWidths,
            gaps: layout.gaps,
            maxWidth: width
        )
        #expect(rows.count == 2)
        let expectedHeight = KaraokeFlow.height(
            rowCount: rows.count,
            lineHeight: layout.lineHeight,
            lineSpacing: 2
        )
        #expect(abs(scene.size.height - expectedHeight) < 0.01)

        let containers = try #require(scene.rootLayer.sublayers)
        #expect(containers.count == 3)
        // The third word starts the second row.
        #expect(containers[2].frame.minY < containers[0].frame.minY)
    }

    // MARK: Braccato

    @Test("A Braccato word is per-letter layers with a moving band, a float and a word wobble")
    func braccatoWordLayers() throws {
        let line = Self.line("la", words: [TimedWord(timeInMs: 0, word: "la")], duration: 500)
        let scene = Self.scene(line: line, style: .braccato, timing: .braccato)
        #expect(scene.settledTimeMs != nil)

        let container = try #require(scene.rootLayer.sublayers?.first)
        let wobble = try #require(container.sublayers?.first)
        let branches = try #require(wobble.sublayers)
        // A short word does not bloom (`glowOnlyOnLongWords`): the uniform word branch and the
        // per-letter branch.
        #expect(branches.count == 2)
        let uniform = branches[0]
        let letters = try #require(branches[1].sublayers)
        #expect(letters.count == 2)
        #expect(uniform.animation(forKey: "uniformFloat") is CAKeyframeAnimation)
        #expect(uniform.animation(forKey: "uniformVisibility") is CAKeyframeAnimation)
        #expect(branches[1].animation(forKey: "visibility") is CAKeyframeAnimation)

        // Whole-word states: dim, plain lit, band-masked lit.
        let wordLayers = try #require(uniform.sublayers)
        #expect(wordLayers.count == 3)
        #expect(wordLayers[0].animation(forKey: "visibility") is CAKeyframeAnimation)
        #expect(wordLayers[1].animation(forKey: "visibility") is CAKeyframeAnimation)
        #expect(wordLayers[2].animation(forKey: "visibility") is CAKeyframeAnimation)
        let wordBand = try #require(wordLayers[2].mask as? CAGradientLayer)
        #expect(wordBand.animation(forKey: "startPoint") != nil)
        #expect(wordBand.animation(forKey: "endPoint") != nil)

        let wobbleAnimation = try #require(wobble.animation(forKey: "wobble") as? CAKeyframeAnimation)
        #expect(wobbleAnimation.fillMode == .both)
        #expect(!wobbleAnimation.isRemovedOnCompletion)
        #expect((wobbleAnimation.values?.count ?? 0) >= 9)

        for letter in letters {
            let sublayers = try #require(letter.sublayers)
            // Dim, plain lit and band-masked lit copies, all cropped from the word bitmap.
            #expect(sublayers.count == 3)
            let dim = try #require(sublayers.first)
            let litMasked = try #require(sublayers.last)
            #expect(dim.mask == nil)
            #expect(litMasked.mask is CAGradientLayer)
            #expect(dim.contentsRect.width < 1)
            #expect(dim.contentsRect.width > 0)
            #expect(dim.contents != nil && litMasked.contents != nil)
            for layer in sublayers {
                #expect(layer.animation(forKey: "visibility") is CAKeyframeAnimation)
            }
            let band = try #require(litMasked.mask as? CAGradientLayer)
            #expect(band.animation(forKey: "startPoint") != nil)
            #expect(band.animation(forKey: "endPoint") != nil)

            let float = try #require(letter.animation(forKey: "letterFloat") as? CAKeyframeAnimation)
            #expect(float.fillMode == .both)
            #expect(!float.isRemovedOnCompletion)
            let transforms = try #require(float.values as? [NSValue]).map(\.caTransform3DValue)
            // The float rises above the rest position at some point in its window.
            let lift = transforms.map { $0.m42 }
            #expect((lift.max() ?? 0) > 0)
            #expect(abs(lift.first ?? 1) < 0.0001)
        }
    }

    @Test("A long Braccato word carries a blurred bloom, and a short one does not")
    func braccatoLongWordBloom() throws {
        let short = Self.line("la", words: [TimedWord(timeInMs: 0, word: "la")], duration: 500)
        let long = Self.line("la", words: [TimedWord(timeInMs: 0, word: "la")], duration: 2000)

        let shortScene = Self.scene(line: short, style: .braccato, timing: .braccato)
        let shortWobble = try #require(shortScene.rootLayer.sublayers?.first?.sublayers?.first)
        #expect(shortWobble.sublayers?.count == 2)

        let longScene = Self.scene(line: long, style: .braccato, timing: .braccato)
        let longWobble = try #require(longScene.rootLayer.sublayers?.first?.sublayers?.first)
        let sublayers = try #require(longWobble.sublayers)
        #expect(sublayers.count == 3)
        let glow = try #require(sublayers.last)
        #expect(glow.filters == nil)
        let source = try #require(glow.sublayers?.first)
        #expect(source.contents != nil)
        let glowMask = try #require(source.mask as? CAGradientLayer)
        #expect(glowMask.bounds.size == source.bounds.size)
        #expect(glowMask.position == .zero)
        #expect(glow.animation(forKey: "visibility") is CAKeyframeAnimation)
        let opacity = try #require(glow.animation(forKey: "glowOpacity") as? CAKeyframeAnimation)
        let values = try #require(opacity.values as? [NSNumber]).map(\.doubleValue)
        #expect(abs(values.first ?? -1) < 0.0001)
        #expect(abs(values.last ?? -1) < 0.0001)
        #expect((values.max() ?? 0) > 0.1 && (values.max() ?? 0) <= 0.9 + 0.0001)
    }

    @Test("Braccato's line-synced words fade in staggered and hold the lifted rest")
    func braccatoLineSyncedWords() throws {
        let line = SyncedLyricLine(timeInMs: 0, duration: 1000, text: "alpha bravo", words: nil)
        let layout = KaraokeLineLayout(line: line, fontSize: 20, style: .braccato)
        #expect(layout.isLineSynced)
        #expect(layout.words.count == 2)

        let scene = Self.scene(
            line: line,
            fontSize: 20,
            style: .braccato,
            timing: .braccato
        )
        let containers = try #require(scene.rootLayer.sublayers)
        #expect(containers.count == 2)

        let settled = try #require(scene.settledTimeMs)
        #expect(settled > 0)

        for container in containers {
            let sublayers = try #require(container.sublayers)
            #expect(sublayers.count == 2)
            #expect(sublayers[0].animation(forKey: "appearDim") != nil)
            #expect(sublayers[1].animation(forKey: "appearLit") != nil)
            let lift = try #require(container.animation(forKey: "lineLift") as? CAKeyframeAnimation)
            let transforms = try #require(lift.values as? [NSValue]).map(\.caTransform3DValue)
            let lastLift = transforms.last?.m42 ?? 0
            let expectedHold = 20 * CGFloat((RichLyricsTiming.braccato.settledLiftEm ?? 0))
            #expect(abs(lastLift - expectedHold) < 0.01)
        }
    }

    @Test("Letter and word transforms scale about their own centre and then lift")
    func transformAnchorOrder() {
        func apply(_ t: CATransform3D, _ point: CGPoint) -> CGPoint {
            CGPoint(
                x: point.x * t.m11 + point.y * t.m21 + t.m41,
                y: point.x * t.m12 + point.y * t.m22 + t.m42
            )
        }

        let center = CGPoint(x: 45, y: 5)
        let letter = KaraokeLayerScene.letterTransform(center: center, liftPoints: 6, scale: 1.1)
        let letterCenter = apply(letter, center)
        #expect(abs(letterCenter.x - 45) < 0.0001)
        #expect(abs(letterCenter.y - 11) < 0.0001)
        let letterLeft = apply(letter, CGPoint(x: 40, y: 5))
        #expect(abs(letterLeft.x - 39.5) < 0.0001)
        #expect(abs(letterLeft.y - 11) < 0.0001)
        let letterRight = apply(letter, CGPoint(x: 50, y: 5))
        #expect(abs(letterRight.x - 50.5) < 0.0001)

        let word = KaraokeLayerScene.wordTransform(center: center, travelPoints: 3, liftPoints: 4, scaleX: 1.1)
        let wordCenter = apply(word, center)
        #expect(abs(wordCenter.x - 48) < 0.0001)
        #expect(abs(wordCenter.y - 9) < 0.0001)
        let wordLeft = apply(word, CGPoint(x: 40, y: 5))
        #expect(abs(wordLeft.x - 42.5) < 0.0001)
        #expect(abs(wordLeft.y - 9) < 0.0001)
    }

    @Test("Reduce Motion keeps a Braccato word's letters and wobble at rest")
    func braccatoReduceMotionKeepsMotionOff() throws {
        let line = Self.line("la", words: [TimedWord(timeInMs: 0, word: "la")], duration: 500)
        let scene = Self.scene(line: line, emphasis: 0, style: .braccato, timing: .braccato)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let wobble = try #require(container.sublayers?.first)
        #expect(wobble.animation(forKey: "wobble") == nil)
        #expect(CATransform3DIsIdentity(wobble.transform))
        // No letter branch is built at all: the whole-word branch draws the word.
        let branches = try #require(wobble.sublayers)
        #expect(branches.count == 1)
        let uniform = try #require(branches.first)
        #expect(uniform.animation(forKey: "uniformFloat") == nil)
        #expect(CATransform3DIsIdentity(uniform.transform))
        // The swipe and its mask stay: Reduce Motion keeps the highlight, not the bounce.
        let litBand = try #require(uniform.sublayers?.last)
        let band = try #require(litBand.mask as? CAGradientLayer)
        #expect(band.animation(forKey: "startPoint") != nil)
    }

    @Test("A classic word's crest lifts while it is sung and settles with the word")
    func classicCrestLifts() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let scene = Self.scene(line: line)
        let container = try #require(scene.rootLayer.sublayers?.first)
        let crest = try #require(container.sublayers?[4])

        scene.applyStaticState(at: -500)
        #expect(abs(crest.transform.m42) < 0.0001)
        let settled = crest.transform

        scene.applyStaticState(at: 400)
        #expect(crest.transform.m42 > 0.05)
        #expect(!CATransform3DEqualToTransform(crest.transform, settled))

        scene.applyStaticState(at: 60_000)
        #expect(abs(crest.transform.m42) < 0.0001)
    }

    // MARK: Helpers

    private static func renderAlpha(
        _ scene: KaraokeLayerScene,
        size: CGSize,
        at timeMs: Double
    ) throws -> [UInt8] {
        scene.applyStaticState(at: timeMs)
        let width = Int(size.width)
        let height = Int(size.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(
            CGContext(
                data: &rgba,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scene.rootLayer.render(in: context)
        CATransaction.commit()
        return (0 ..< (width * height)).map { rgba[$0 * 4 + 3] }
    }

    @Test("The band gradient keeps its stops distinct and mirrors for right-to-left text")
    func bandPointsMirrorAndStayDistinct() {
        let unlit = KaraokeLayerScene.bandPoints(lit: -0.2, tail: -0.1, isRightToLeft: false)
        #expect(unlit.start.x == -0.2 && unlit.end.x == -0.1)
        let full = KaraokeLayerScene.bandPoints(lit: 1.4, tail: 1.5, isRightToLeft: false)
        #expect(full.start.x == 1.4 && full.end.x == 1.5)

        let mid = KaraokeLayerScene.bandPoints(lit: 0.3, tail: 0.4, isRightToLeft: false)
        #expect(abs(mid.start.x - 0.3) < 0.0001)
        #expect(abs(mid.end.x - 0.4) < 0.0001)
        let mirrored = KaraokeLayerScene.bandPoints(lit: 0.3, tail: 0.4, isRightToLeft: true)
        #expect(abs(mirrored.start.x - 0.7) < 0.0001)
        #expect(abs(mirrored.end.x - 0.6) < 0.0001)
        // Never coincident: a CAGradientLayer with equal start and end spreads a full ramp.
        #expect(unlit.start.x != unlit.end.x)
        #expect(full.start.x != full.end.x)
    }

    @Test("A row at rest is one plain text layer per word, with no animations or masks")
    func staticRowsAreMinimal() throws {
        let line = Self.line(
            "alpha bravo",
            words: [TimedWord(timeInMs: 0, word: "alpha"), TimedWord(timeInMs: 500, word: " bravo")]
        )
        let upcoming = Self.scene(line: line, style: .betterLyrics, staticState: .upcoming)
        let previous = Self.scene(line: line, style: .betterLyrics, staticState: .previous)
        let animated = Self.scene(line: line, style: .betterLyrics)

        for scene in [upcoming, previous] {
            let containers = try #require(scene.rootLayer.sublayers)
            #expect(containers.count == 2)
            for container in containers {
                let children = try #require(container.sublayers)
                #expect(children.count == 1)
                #expect(children[0].mask == nil)
                #expect((children[0].animationKeys() ?? []).isEmpty)
                #expect((container.animationKeys() ?? []).isEmpty)
            }
        }
        let upcomingWord = try #require(upcoming.rootLayer.sublayers?.first?.sublayers?.first)
        #expect(abs(upcomingWord.opacity - 0.32) < 0.001)
        let previousWord = try #require(previous.rootLayer.sublayers?.first?.sublayers?.first)
        #expect(previousWord.opacity == 1)
        #expect(CATransform3DIsIdentity(try #require(previous.rootLayer.sublayers?.first).transform))

        func layerCount(_ root: CALayer) -> Int {
            var count = 0
            var queue = root.sublayers ?? []
            while !queue.isEmpty {
                let layer = queue.removeLast()
                count += 1
                if let subs = layer.sublayers { queue.append(contentsOf: subs) }
                if let mask = layer.mask { queue.append(mask) }
            }
            return count
        }
        #expect(layerCount(previous.rootLayer) < layerCount(animated.rootLayer) / 10)

        // Braccato holds its settled lift on a finished row.
        let braccato = Self.scene(line: line, style: .braccato, timing: .braccato, staticState: .previous)
        let lifted = try #require(braccato.rootLayer.sublayers?.first)
        #expect(abs(lifted.transform.m42 - 40 * CGFloat(RichLyricsTiming.braccato.settledLiftEm ?? 0)) < 0.01)
    }

    @Test("A static classic frame draws a dim unsung word, a split half-filled one and a bright sung one")
    func staticClassicPixels() throws {
        let line = Self.line("MMMM", words: [TimedWord(timeInMs: 0, word: "MMMM")], duration: 1000)
        let layout = KaraokeLineLayout(line: line, fontSize: 40, style: .appleMusic)
        let columns = Int(ceil(layout.textWidths[0])) + 60
        let size = CGSize(width: columns, height: Int(ceil(layout.lineHeight)) + 20)

        let unsung = try Self.renderAlpha(Self.scene(line: line, width: size.width), size: size, at: -500)
        #expect(abs(Double(unsung.max() ?? 0) - 0.32 * 255) < 20, "unsung max alpha \(unsung.max() ?? 0)")

        let sung = try Self.renderAlpha(Self.scene(line: line, width: size.width), size: size, at: 60_000)
        #expect((sung.max() ?? 0) >= 235)

        let half = try Self.renderAlpha(Self.scene(line: line, width: size.width), size: size, at: 480)
        #expect((half.max() ?? 0) > (unsung.max() ?? 0))
        // A half-filled word has less total ink than a fully sung one, and its leading side is
        // brighter than its trailing side.
        let halfMean = Double(half.reduce(0) { $0 + Int($1) }) / Double(half.count)
        let sungMean = Double(sung.reduce(0) { $0 + Int($1) }) / Double(sung.count)
        #expect(halfMean < sungMean)
        let halfWidth = Int(size.width) / 2
        let halfHeight = Int(size.height)
        func leftMean() -> Double {
            var sum = 0
            for y in 0 ..< halfHeight {
                for x in 0 ..< halfWidth { sum += Int(half[y * Int(size.width) + x]) }
            }
            return Double(sum)
        }
        func rightMean() -> Double {
            var sum = 0
            for y in 0 ..< halfHeight {
                for x in halfWidth ..< Int(size.width) { sum += Int(half[y * Int(size.width) + x]) }
            }
            return Double(sum)
        }
        #expect(leftMean() > rightMean())
    }

}
