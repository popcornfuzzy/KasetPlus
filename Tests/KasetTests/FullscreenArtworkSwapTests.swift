import CoreGraphics
import Testing
@testable import Kaset

/// A track change in the fullscreen player is one sequence with two covers: the old one slides out
/// while the new one slides in, in the direction of the skip and both opaque. These pin the travel,
/// the seam between the covers and the direction so the pair cannot silently collapse back into a
/// single cross-faded cover or lose the skip-back reversal.
@Suite
struct FullscreenArtworkSwapTests {
    private static let side: CGFloat = 380

    @Test("A forward skip sends the old cover left and brings the new one in from the right")
    func forwardDirections() {
        let side = Self.side
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 0, side: side, direction: .forward) == 0)
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 1, side: side, direction: .forward) == -side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 0, side: side, direction: .forward) == side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 1, side: side, direction: .forward) == 0)
        for progress in stride(from: 0.0, through: 1.0, by: 0.125) {
            #expect(FullscreenArtworkSwap.outgoingOffset(progress: progress, side: side, direction: .forward) <= 0)
            #expect(FullscreenArtworkSwap.incomingOffset(progress: progress, side: side, direction: .forward) >= 0)
        }
    }

    @Test("A skip back reverses the move: old cover right, new one in from the left")
    func backwardDirections() {
        let side = Self.side
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 0, side: side, direction: .backward) == 0)
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 1, side: side, direction: .backward) == side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 0, side: side, direction: .backward) == -side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 1, side: side, direction: .backward) == 0)
        for progress in stride(from: 0.0, through: 1.0, by: 0.125) {
            #expect(FullscreenArtworkSwap.outgoingOffset(progress: progress, side: side, direction: .backward) >= 0)
            #expect(FullscreenArtworkSwap.incomingOffset(progress: progress, side: side, direction: .backward) <= 0)
        }
    }

    @Test("The two covers travel exactly one card width, so the old one is fully out at rest")
    func fullTravel() {
        let side = Self.side
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 1, side: side) == -side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 0, side: side) == side)
    }

    @Test("At every step the old cover's edge stays on the new cover's edge, both ways")
    func seamStaysTogether() {
        let side = Self.side
        for direction in [FullscreenArtworkSwap.Direction.forward, .backward] {
            for progress in stride(from: 0.0, through: 1.0, by: 0.1) {
                let outgoing = FullscreenArtworkSwap.outgoingOffset(progress: progress, side: side, direction: direction)
                let incoming = FullscreenArtworkSwap.incomingOffset(progress: progress, side: side, direction: direction)
                // The outgoing cover's leading edge and the incoming cover's trailing edge coincide.
                let leading = outgoing + direction.sign * side / 2
                let trailing = incoming - direction.sign * side / 2
                #expect(abs(Double(leading - trailing)) < 0.001)
            }
        }
    }

    @Test("Halfway the seam is at the middle of the card")
    func halfway() {
        let side = Self.side
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 0.5, side: side) == -side / 2)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 0.5, side: side) == side / 2)
    }

    @Test("Progress outside zero and one is clamped, so a cover never rests off the card")
    func clamping() {
        let side = Self.side
        #expect(FullscreenArtworkSwap.incomingOffset(progress: -0.5, side: side) == side)
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 1.5, side: side) == 0)
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: -0.5, side: side) == 0)
        #expect(FullscreenArtworkSwap.outgoingOffset(progress: 1.5, side: side) == -side)
    }

    @Test("The travel scales with the card")
    func travelScalesWithSide() {
        #expect(FullscreenArtworkSwap.incomingOffset(progress: 0, side: 200)
            < FullscreenArtworkSwap.incomingOffset(progress: 0, side: 380))
    }
}
