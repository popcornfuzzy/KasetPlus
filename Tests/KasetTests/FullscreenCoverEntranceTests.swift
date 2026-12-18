import CoreGraphics
import Testing
@testable import Kaset

/// The fullscreen player opens by flying the player bar's cover into the large one. The cover that flies
/// is the real card, laid out at rest and only scaled and offset, so these pin the two frames it has to
/// match: the first is exactly the bar's thumbnail, the last is exactly the resting card. A move cannot
/// look continuous if either end is wrong.
@Suite
struct FullscreenCoverEntranceTests {
    /// A window where the cover rests at 380pt near the middle and the bar's 36pt thumbnail sits below
    /// and left of it — the arrangement the app has (from its own log: bar at (440,660), cover at
    /// (255,269)).
    private static let sample = FullscreenCoverEntrance(
        restFrame: CGRect(x: 300, y: 200, width: 380, height: 380),
        originFrame: CGRect(x: 24, y: 742, width: 36, height: 36)
    )

    /// Width of the card as drawn at a progress: its resting width, the entrance scale, and the paused
    /// dip the card applies itself.
    private static func drawnWidth(_ entrance: FullscreenCoverEntrance, at progress: CGFloat) -> CGFloat {
        entrance.restFrame.width * entrance.scale(at: progress) * entrance.restScale
    }

    /// Centre of the card as drawn at a progress.
    private static func drawnCentre(_ entrance: FullscreenCoverEntrance, at progress: CGFloat) -> CGPoint {
        let offset = entrance.offset(at: progress)
        return CGPoint(
            x: entrance.restFrame.midX + offset.width,
            y: entrance.restFrame.midY + offset.height
        )
    }

    @Test("The cover starts exactly on the player bar's thumbnail")
    func startsOnTheThumbnail() {
        let entrance = Self.sample
        #expect(abs(Self.drawnWidth(entrance, at: 0) - entrance.originFrame.width) < 0.001)
        #expect(Self.drawnCentre(entrance, at: 0) == CGPoint(x: entrance.originFrame.midX, y: entrance.originFrame.midY))
    }

    @Test("The cover lands at its resting size and place")
    func landsAtRest() {
        let entrance = Self.sample
        #expect(entrance.scale(at: 1) == 1)
        #expect(entrance.offset(at: 1) == .zero)
        #expect(Self.drawnWidth(entrance, at: 1) == entrance.restFrame.width)
    }

    @Test("A paused cover still starts at the thumbnail, though it is drawn a little smaller at rest")
    func pausedCoverStartsAtTheThumbnail() {
        var entrance = Self.sample
        entrance.restScale = 0.94
        #expect(abs(Self.drawnWidth(entrance, at: 0) - entrance.originFrame.width) < 0.001)
        #expect(abs(Self.drawnWidth(entrance, at: 1) - entrance.restFrame.width * 0.94) < 0.001)
    }

    @Test("Halfway, the cover is half grown and half way there")
    func halfWayIsHalfTheTravel() {
        let entrance = Self.sample
        let start = entrance.scale(at: 0)
        #expect(abs(entrance.scale(at: 0.5) - (start + (1 - start) / 2)) < 0.001)
        #expect(abs(entrance.offset(at: 0.5).height - entrance.offset(at: 0).height / 2) < 0.001)
        #expect(abs(entrance.offset(at: 0.5).width - entrance.offset(at: 0).width / 2) < 0.001)
    }

    @Test("The move travels from the bar up to the cover")
    func travelsUpwardFromTheBar() {
        // Window coordinates put y down, and the player bar is under the stage: the cover starts lower
        // than it rests.
        #expect(Self.sample.offset(at: 0).height > 0)
        #expect(Self.sample.offset(at: 0).width < 0)
    }

    @Test("Before either frame is measured, the cover is drawn at rest")
    func unmeasuredFramesDrawAtRest() {
        let entrance = FullscreenCoverEntrance(restFrame: .zero, originFrame: .zero)
        #expect(!entrance.isMeasurable)
        #expect(entrance.scale(at: 0) == 1)
        #expect(entrance.offset(at: 0) == .zero)
    }

    @Test("A zero-height frame is not a measurement")
    func zeroHeightIsNotMeasured() {
        let entrance = FullscreenCoverEntrance(
            restFrame: CGRect(x: 0, y: 0, width: 380, height: 0),
            originFrame: CGRect(x: 0, y: 0, width: 36, height: 36)
        )
        #expect(!entrance.isMeasurable)
    }

    @Test("The cover's corner starts at the bar thumbnail's radius and lands at the card's")
    func cornerRadiusStartsAtTheThumbnailAndLandsAtTheCard() {
        let entrance = Self.sample
        let restRadius: CGFloat = 14
        let startLocal = entrance.cornerRadius(at: 0, restRadius: restRadius)
        #expect(abs(startLocal * entrance.scale(at: 0) - FullscreenCoverEntrance.barThumbnailCornerRadius) < 0.001)
        let endLocal = entrance.cornerRadius(at: 1, restRadius: restRadius)
        #expect(abs(endLocal * entrance.scale(at: 1) - restRadius) < 0.001)
    }

    @Test("A paused cover still starts with the thumbnail's corner radius")
    func pausedCornerRadiusStartsAtTheThumbnail() {
        var entrance = Self.sample
        entrance.restScale = 0.94
        let restRadius: CGFloat = 14
        let startLocal = entrance.cornerRadius(at: 0, restRadius: restRadius)
        #expect(abs(startLocal * entrance.scale(at: 0) * entrance.restScale
            - FullscreenCoverEntrance.barThumbnailCornerRadius) < 0.001)
        let endLocal = entrance.cornerRadius(at: 1, restRadius: restRadius)
        #expect(abs(endLocal * entrance.scale(at: 1) * entrance.restScale
            - restRadius * entrance.restScale) < 0.001)
    }

    @Test("Before either frame is measured, the corner is the resting radius")
    func unmeasuredCornerRadiusIsTheRestRadius() {
        let entrance = FullscreenCoverEntrance(restFrame: .zero, originFrame: .zero)
        #expect(entrance.cornerRadius(at: 0, restRadius: 14) == 14)
    }
}
