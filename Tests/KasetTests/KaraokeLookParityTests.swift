import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Kaset

/// Look parity between the SwiftUI karaoke renderer (`KaraokeLyricsLineView`) and the Core Animation
/// renderer (`KaraokeLayerScene`), frozen at the same playback positions.
///
/// The two paths draw the same frame from the same model at the same point in time, so a static
/// render of each must match: the fill edge, the clip, the lift, the fade and the flow. The bloom is
/// left out here because `CALayer.render(in:)` does not draw `CIFilter`s while SwiftUI's `.blur` does;
/// the halo layer's filter and opacity envelope are covered structurally in
/// `KaraokeLayerRendererTests`. This suite is a regression guard: it renders the old SwiftUI views,
/// so a look change to the classic or Braccato renderer has to be made in both places.
@MainActor
@Suite
struct KaraokeLookParityTests {
    private static let scale: CGFloat = 2
    private static let black = Color.black
    private static let blackCG = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

    private struct Raster {
        let width: Int
        let height: Int
        /// Premultiplied RGBA.
        let rgba: [UInt8]

        func alpha(x: Int, y: Int) -> Int {
            Int(self.rgba[(y * self.width + x) * 4 + 3])
        }

        var totalAlpha: Double {
            var sum = 0.0
            for y in 0 ..< self.height {
                for x in 0 ..< self.width {
                    sum += Double(self.alpha(x: x, y: y))
                }
            }
            return sum
        }

        /// Alpha-weighted centre of the drawn ink, in pixels.
        var centroid: (x: Double, y: Double) {
            var sum = 0.0
            var weightedX = 0.0
            var weightedY = 0.0
            for y in 0 ..< self.height {
                for x in 0 ..< self.width {
                    let a = Double(self.alpha(x: x, y: y))
                    sum += a
                    weightedX += a * Double(x)
                    weightedY += a * Double(y)
                }
            }
            guard sum > 0 else { return (Double(self.width) / 2, Double(self.height) / 2) }
            return (weightedX / sum, weightedY / sum)
        }
    }

    private static func renderOld(
        layout: KaraokeLineLayout,
        style: LyricsAnimationStyle,
        timing: RichLyricsTiming,
        at timeMs: Double,
        width: CGFloat,
        height: CGFloat,
        emphasis: Double,
        isTrailingAligned: Bool,
        isSettled: Bool
    ) throws -> Raster {
        let view = KaraokeLyricsLineView(
            layout: layout,
            displayTimeMs: timeMs,
            color: Self.black,
            emphasis: emphasis,
            showsGlow: false,
            lineSpacing: 2,
            style: style,
            isSettled: isSettled,
            richTiming: timing,
            isTrailingAligned: isTrailingAligned
        )
        .frame(width: width, height: height, alignment: .topLeading)
        let renderer = ImageRenderer(content: view)
        renderer.scale = Self.scale
        let image = try #require(renderer.cgImage, "ImageRenderer produced no image")
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { raw in
            if let context = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return Raster(width: w, height: h, rgba: rgba)
    }

    private static func renderNew(
        layout: KaraokeLineLayout,
        style: LyricsAnimationStyle,
        timing: RichLyricsTiming,
        at timeMs: Double,
        width: CGFloat,
        height: CGFloat,
        emphasis: Double,
        isTrailingAligned: Bool,
        isSettled: Bool
    ) throws -> Raster {
        let scene = KaraokeLayerScene(
            layout: layout,
            textColor: Self.blackCG,
            width: width,
            lineSpacing: 2,
            dimOpacity: 0.32,
            emphasis: emphasis,
            showsGlow: false,
            style: style,
            timing: timing,
            isTrailingAligned: isTrailingAligned,
            isRightToLeft: false,
            scale: Self.scale
        )
        scene.applyStaticState(at: timeMs, isSettled: isSettled)
        let w = Int((width * Self.scale).rounded())
        let h = Int((height * Self.scale).rounded())
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        try rgba.withUnsafeMutableBytes { raw in
            let context = try #require(
                CGContext(
                    data: raw.baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            context.scaleBy(x: Self.scale, y: Self.scale)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scene.rootLayer.render(in: context)
            CATransaction.commit()
        }
        return Raster(width: w, height: h, rgba: rgba)
    }

    /// Column ink-profile correlation: how alike the two frames are left to right.
    private static func correlation(_ old: Raster, _ new: Raster) -> Double {
        let w = min(old.width, new.width)
        let h = min(old.height, new.height)
        var columnsOld = [Double](repeating: 0, count: w)
        var columnsNew = [Double](repeating: 0, count: w)
        for y in 0 ..< h {
            for x in 0 ..< w {
                columnsOld[x] += Double(old.alpha(x: x, y: y))
                columnsNew[x] += Double(new.alpha(x: x, y: y))
            }
        }
        // A 5-pixel box smooth keeps sub-pixel antialias differences (SwiftUI's snapshot
        // rasterizer against Core Animation's scaled bitmap layers) from reading as a profile
        // difference; real shifts, missing ink or a moved edge still show in the correlation.
        func smoothed(_ columns: [Double]) -> [Double] {
            guard columns.count > 4 else { return columns }
            var out = [Double](repeating: 0, count: columns.count)
            for x in columns.indices {
                var sum = 0.0
                var n = 0.0
                for d in -2 ... 2 where columns.indices.contains(x + d) {
                    sum += columns[x + d]
                    n += 1
                }
                out[x] = sum / n
            }
            return out
        }
        columnsOld = smoothed(columnsOld)
        columnsNew = smoothed(columnsNew)
        let meanOld = columnsOld.reduce(0, +) / Double(w)
        let meanNew = columnsNew.reduce(0, +) / Double(w)
        var cov = 0.0
        var varianceOld = 0.0
        var varianceNew = 0.0
        for x in 0 ..< w {
            let deltaOld = columnsOld[x] - meanOld
            let deltaNew = columnsNew[x] - meanNew
            cov += deltaOld * deltaNew
            varianceOld += deltaOld * deltaOld
            varianceNew += deltaNew * deltaNew
        }
        return (varianceOld > 0 && varianceNew > 0)
            ? cov / (varianceOld * varianceNew).squareRoot()
            : 0
    }

    private struct Case {
        let name: String
        let line: SyncedLyricLine
        let style: LyricsAnimationStyle
        let timing: RichLyricsTiming
        let width: CGFloat
        let fontSize: CGFloat
        let times: [Double]
        var emphasis: Double = 1
        var isTrailingAligned: Bool = false
        var isSettled: Bool = false
    }

    @Test("The layer renderer draws the same frozen frames as the SwiftUI renderer")
    func frozenFramesMatch() throws {
        func makeCase(
            _ name: String,
            _ line: SyncedLyricLine,
            _ style: LyricsAnimationStyle,
            width: CGFloat,
            fontSize: CGFloat,
            times: [Double],
            emphasis: Double = 1,
            isTrailingAligned: Bool = false,
            isSettled: Bool = false,
            timing: RichLyricsTiming? = nil
        ) -> Case {
            Case(
                name: name,
                line: line,
                style: style,
                timing: timing ?? (style == .braccato ? .braccato : .standard),
                width: width,
                fontSize: fontSize,
                times: times,
                emphasis: emphasis,
                isTrailingAligned: isTrailingAligned,
                isSettled: isSettled
            )
        }

        let wordLine = SyncedLyricLine(
            timeInMs: 0,
            duration: 2000,
            text: "alpha bravo",
            words: [TimedWord(timeInMs: 0, word: "alpha"), TimedWord(timeInMs: 900, word: " bravo")]
        )
        let lineSynced = SyncedLyricLine(timeInMs: 0, duration: 1000, text: "alpha bravo", words: nil)
        let longWord = SyncedLyricLine(
            timeInMs: 0,
            duration: 3600,
            text: "supercalifragilistic wow",
            words: [TimedWord(timeInMs: 0, word: "supercalifragilistic"), TimedWord(timeInMs: 1800, word: " wow")]
        )
        let wrapped = SyncedLyricLine(
            timeInMs: 0,
            duration: 2000,
            text: "alpha bravo charlie delta",
            words: [
                TimedWord(timeInMs: 0, word: "alpha"),
                TimedWord(timeInMs: 500, word: " bravo"),
                TimedWord(timeInMs: 1000, word: " charlie"),
                TimedWord(timeInMs: 1500, word: " delta"),
            ]
        )
        // The words read and fill right to left; the flow is left-to-right here, as it is on an
        // English system. An RTL layout direction now anchors the row at the trailing edge in
        // reading order; the old SwiftUI `KaraokeWordFlowLayout` was mirrored twice by SwiftUI and
        // drew the row from the leading edge, so placement is not compared.
        let arabic = SyncedLyricLine(
            timeInMs: 0,
            duration: 2000,
            text: "مرحبا بالعالم",
            words: [TimedWord(timeInMs: 0, word: "مرحبا"), TimedWord(timeInMs: 900, word: " بالعالم")]
        )

        let cases: [Case] = [
            makeCase("braccato word", wordLine, .braccato, width: 600, fontSize: 36, times: [-100, 0, 300, 800, 1300, 2400, 3600]),
            makeCase("classic word", wordLine, .appleMusic, width: 600, fontSize: 36, times: [-200, 300, 900, 1500, 3000]),
            makeCase("braccato line-synced", lineSynced, .braccato, width: 600, fontSize: 36, times: [-50, 50, 150, 400, 1200]),
            makeCase("braccato panel", wordLine, .braccato, width: 248, fontSize: 16, times: [300, 800, 2400], emphasis: 0.55),
            makeCase("classic panel", wordLine, .appleMusic, width: 248, fontSize: 16, times: [300, 900, 2400], emphasis: 0.55),
            makeCase("braccato long word", longWord, .braccato, width: 900, fontSize: 36, times: [200, 900, 1500, 2300, 5000]),
            makeCase("braccato wrapped trailing", wrapped, .braccato, width: 260, fontSize: 36, times: [300, 900, 1500, 3000], isTrailingAligned: true),
            makeCase("braccato arabic", arabic, .braccato, width: 600, fontSize: 36, times: [300, 1300, 3600]),
            makeCase("braccato reduce motion", wordLine, .braccato, width: 600, fontSize: 36, times: [300, 1300, 3600], emphasis: 0),
            makeCase("better lyrics word", wordLine, .betterLyrics, width: 600, fontSize: 36, times: [-100, 0, 300, 800, 1300, 2400, 3600]),
            makeCase("better lyrics panel", wordLine, .betterLyrics, width: 248, fontSize: 16, times: [300, 900, 2400], emphasis: 0.55),
            makeCase("better lyrics long word", longWord, .betterLyrics, width: 900, fontSize: 36, times: [200, 900, 1500, 2300, 5000]),
            makeCase("better lyrics wrapped trailing", wrapped, .betterLyrics, width: 260, fontSize: 36, times: [300, 900, 1500, 3000], isTrailingAligned: true),
            makeCase("better lyrics word slide", wordLine, .betterLyrics, width: 600, fontSize: 36, times: [300, 800, 1300], timing: .withWordSlide),
            makeCase("better lyrics reduce motion", wordLine, .betterLyrics, width: 600, fontSize: 36, times: [300, 1300, 3600], emphasis: 0),
            makeCase("better lyrics settled", wordLine, .betterLyrics, width: 600, fontSize: 36, times: [1800], isSettled: true),
        ]

        for testCase in cases {
            let layout = KaraokeLineLayout(line: testCase.line, fontSize: testCase.fontSize, style: testCase.style)
            let rowCount = KaraokeFlow.rows(widths: layout.textWidths, gaps: layout.gaps, maxWidth: testCase.width).count
            let height = CGFloat(rowCount) * layout.lineHeight + CGFloat(max(0, rowCount - 1)) * 2
            for time in testCase.times {
                let old = try Self.renderOld(
                    layout: layout,
                    style: testCase.style,
                    timing: testCase.timing,
                    at: time,
                    width: testCase.width,
                    height: height,
                    emphasis: testCase.emphasis,
                    isTrailingAligned: testCase.isTrailingAligned,
                    isSettled: testCase.isSettled
                )
                let new = try Self.renderNew(
                    layout: layout,
                    style: testCase.style,
                    timing: testCase.timing,
                    at: time,
                    width: testCase.width,
                    height: height,
                    emphasis: testCase.emphasis,
                    isTrailingAligned: testCase.isTrailingAligned,
                    isSettled: testCase.isSettled
                )
                let label = "\(testCase.name) at \(Int(time)) ms"
                let oldSum = old.totalAlpha
                let newSum = new.totalAlpha
                if oldSum > 0 || newSum > 0 {
                    let ratio = abs(newSum - oldSum) / max(1, oldSum)
                    #expect(ratio < 0.04, "\(label): ink differs by \(ratio * 100)% (old \(oldSum), new \(newSum))")
                }
                let corr = Self.correlation(old, new)
                #expect(corr > 0.99, "\(label): column profile correlation \(corr)")
                let oldCenter = old.centroid
                let newCenter = new.centroid
                let dx = abs(oldCenter.x - newCenter.x) / Double(Self.scale)
                let dy = abs(oldCenter.y - newCenter.y) / Double(Self.scale)
                #expect(dx < 1.5, "\(label): ink centre moved \(dx) pt horizontally")
                #expect(dy < 1.5, "\(label): ink centre moved \(dy) pt vertically")
            }
        }
    }
}
