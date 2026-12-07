import Foundation
import Testing
@testable import Kaset

/// One test per row of ADR 0067's outcome table, named for the outcome it pins.
///
/// The reconciler is a pure function of what the page reported and what the session was waiting for,
/// so a row can be driven here with no WebView, no window and no page: the decision is read as a
/// list of steps. The order of the steps is the order the code used to write them, which is what
/// makes these rows a record of behaviour rather than of shape.
@Suite
@MainActor
struct RestoredPlaybackDecisionTests {
    private func inputs(
        pendingSeek: TimeInterval? = nil,
        autoResume: Bool,
        isPlaying: Bool,
        duration: TimeInterval = 200,
        observed: Double = 30,
        previous: TimeInterval = 12
    ) -> PlayerService.RestoredPlaybackInputs {
        .init(
            pendingSeek: pendingSeek,
            autoResume: autoResume,
            isPlaying: isPlaying,
            resolvedDuration: duration,
            observedProgress: observed,
            previousProgress: previous
        )
    }

    // MARK: - No pending seek

    @Test("Row 1: a resumed session whose page is already playing takes the page's word and is done")
    func noSeekResumedPlaying() {
        let decision = PlayerService.restoredPlaybackDecision(inputs(autoResume: true, isPlaying: true))

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.loading),
            .clearRestoredSession,
            .setState(.playing),
        ])

        // A page that reports zero has not started measuring yet: the position before the report stands.
        let zeroReport = PlayerService.restoredPlaybackDecision(
            inputs(autoResume: true, isPlaying: true, observed: 0)
        )
        #expect(zeroReport.steps.first == .setProgress(12))
    }

    @Test("Row 2: a resumed session whose page is silent asks it to play, and is done")
    func noSeekResumedPaused() {
        let decision = PlayerService.restoredPlaybackDecision(inputs(autoResume: true, isPlaying: false))

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.loading),
            .clearRestoredSession,
            .play,
        ])
    }

    @Test("Row 3: asking a page with no duration to play leaves the session in charge")
    func noSeekResumedWithoutDuration() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(autoResume: true, isPlaying: false, duration: 0)
        )

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.loading),
        ])
    }

    @Test("Row 4: a session that stays paused with a duration is done waiting")
    func noSeekPausedWithoutResume() {
        let decision = PlayerService.restoredPlaybackDecision(inputs(autoResume: false, isPlaying: false))

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.paused),
            .clearRestoredSession,
        ])
    }

    @Test("Row 5: a session that stays paused without a duration keeps waiting")
    func noSeekPausedWithoutDuration() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(autoResume: false, isPlaying: false, duration: 0)
        )

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.paused),
        ])
    }

    @Test("Row 6: a page that plays on its own is paused, and the session keeps watching")
    func noSeekPausedButPagePlaying() {
        let decision = PlayerService.restoredPlaybackDecision(inputs(autoResume: false, isPlaying: true))

        #expect(decision.steps == [
            .setProgress(30),
            .setState(.paused),
        ])
    }

    // MARK: - A pending seek with nothing to seek in

    @Test("Row 7: a bound too short to seek keeps the resume waiting")
    func seekWithoutDurationResumed() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: true, isPlaying: false, duration: 0, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .setState(.loading),
        ])
    }

    @Test("Row 8: a bound too short to seek leaves a paused session paused")
    func seekWithoutDurationPaused() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: false, isPlaying: false, duration: 0, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .setState(.paused),
        ])
    }

    // MARK: - A pending seek, resuming when it lands

    @Test("Row 9: a resume seeks, pauses a page that started early, and keeps watching")
    func seekResumedPlayingAwayFromTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: true, isPlaying: true, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .seek(40),
            .setState(.loading),
            .pause,
        ])
    }

    @Test("Row 10: a resume seeks and waits for the page to arrive")
    func seekResumedPausedAwayFromTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: true, isPlaying: false, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .seek(40),
            .setState(.loading),
        ])
    }

    @Test("Row 11: a resume whose page has arrived is playing, with no seek and no wait")
    func seekResumedPlayingAtTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: true, isPlaying: true, observed: 40.5)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .setState(.loading),
            .setProgress(40.5),
            .clearRestoredSession,
            .setState(.playing),
        ])
    }

    @Test("Row 12: a resume whose page has arrived but is silent asks it to play")
    func seekResumedPausedAtTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: true, isPlaying: false, observed: 40.5)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .setState(.loading),
            .setProgress(40.5),
            .clearRestoredSession,
            .play,
        ])
    }

    // MARK: - A pending seek, staying paused

    @Test("Row 13: a paused session seeks and pauses a page that started on its own")
    func seekPausedButPagePlaying() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: false, isPlaying: true, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .seek(40),
            .setState(.paused),
            .pause,
        ])
    }

    @Test("Row 14: a paused session seeks and waits, without asking the page for anything else")
    func seekPausedAwayFromTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: false, isPlaying: false, observed: 10)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .seek(40),
            .setState(.paused),
        ])
    }

    @Test("Row 15: a paused session whose page has arrived is done, with no seek")
    func seekPausedAtTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 40, autoResume: false, isPlaying: false, observed: 40.5)
        )

        #expect(decision.steps == [
            .setProgress(40),
            .setState(.paused),
            .setProgress(40.5),
            .clearRestoredSession,
        ])
    }

    // MARK: - A pending seek at zero, which needs no waiting

    @Test("Row 16: a zero target at zero with a resume asks the page to play")
    func seekZeroResumedAtTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 0, autoResume: true, isPlaying: false, observed: 0.5)
        )

        #expect(decision.steps == [
            .setProgress(0),
            .setState(.loading),
            .setProgress(0.5),
            .clearRestoredSession,
            .play,
        ])
    }

    @Test("Row 17: a zero target at zero, staying paused, is done without asking the page anything")
    func seekZeroPausedAtTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 0, autoResume: false, isPlaying: false, observed: 0.5)
        )

        #expect(decision.steps == [
            .setProgress(0),
            .setState(.paused),
            .setProgress(0.5),
            .clearRestoredSession,
        ])
    }

    @Test("Row 18: a zero target whose page came back elsewhere seeks to zero, as it always has")
    func seekZeroResumedAwayFromTarget() {
        // The quirk ADR 0067 records: the seek corrects the page, and the session is then done on the
        // target it asked for rather than on what the page last said.
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 0, autoResume: true, isPlaying: true, observed: 30)
        )

        #expect(decision.steps == [
            .setProgress(0),
            .seek(0),
            .setState(.loading),
            .setProgress(0),
            .clearRestoredSession,
            .setState(.playing),
        ])
    }

    @Test("Row 19: a zero target whose page came back elsewhere, staying paused, seeks and keeps watching")
    func seekZeroPausedAwayFromTarget() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 0, autoResume: false, isPlaying: true, observed: 30)
        )

        #expect(decision.steps == [
            .setProgress(0),
            .seek(0),
            .setState(.paused),
            .pause,
        ])
    }

    // MARK: - The bound on the target

    @Test("A target beyond the duration is clamped to it before anything else is decided")
    func targetIsClampedToDuration() {
        let decision = PlayerService.restoredPlaybackDecision(
            inputs(pendingSeek: 500, autoResume: true, isPlaying: false, duration: 200, observed: 500)
        )

        #expect(decision.steps.first == .setProgress(200))
        #expect(decision.steps.contains(.seek(200)))
    }
}
