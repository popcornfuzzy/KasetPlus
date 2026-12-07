import Foundation
import Observation

// MARK: - PlayerTransition

/// What changed when the player moved from one thing to another.
///
/// The three observers that used to poll `PlayerService` every 500 ms were each waiting for the same
/// handful of facts: which track is playing, whether it is running, and — because it arrives after the
/// track does — how long it is. This is that snapshot, and nothing else. **Position is deliberately
/// absent**: it changes on the player's own clock, so a stream of positions would be the poll this
/// replaces, with the same wakeups and a longer type.
///
/// Title and artist ride along because two of the consumers need them for their own reason: the
/// scrobbler treats a metadata change under the same video ID as a real track change, and the
/// notification body is the artist line. Comparing them is what makes a transition a *value*.
struct PlayerTransition: Equatable, Sendable {
    /// The playing track's video ID, or `nil` when nothing is playing.
    let videoId: String?
    /// The playing track's title, empty when nothing is playing.
    let title: String
    /// The playing track's artists, joined as it is displayed. Empty when nothing is playing.
    let artistLine: String
    let isPlaying: Bool
    /// The track's length, or `0` while it is still unknown. A track's duration usually arrives after
    /// the track does, and consumers that draw a progress bar need to hear about it.
    let duration: TimeInterval
}

// MARK: - PlayerService + transitions

extension PlayerService {
    /// The player's goal state as one comparable value.
    var transitionSnapshot: PlayerTransition {
        let track = self.currentTrack
        return PlayerTransition(
            videoId: track?.videoId,
            title: track?.title ?? "",
            artistLine: track?.artistsDisplay ?? "",
            isPlaying: self.isPlaying,
            duration: self.duration
        )
    }

    /// Publishes one snapshot per change to the track, the play state or the track's duration.
    ///
    /// This is observation, not polling: the stream yields the current snapshot at subscription and
    /// then parks in `withObservationTracking` until one of the three values it states changes. A
    /// consumer that is told nothing is not being scheduled at all — the difference between this and a
    /// 500 ms loop for a feature nobody has switched on.
    ///
    /// The tracking is re-armed after every change because `withObservationTracking` reports a change
    /// once. `onChange` runs *before* the new value is applied, and both it and this loop run on the
    /// main actor, so the loop's next read — which is the yield — sees the value that was written.
    ///
    /// The stream ends when its consumer stops iterating: termination cancels the observing task, so a
    /// dropped consumer leaves nothing behind.
    func trackTransitions() -> AsyncStream<PlayerTransition> {
        let (stream, continuation) = AsyncStream<PlayerTransition>.makeStream(
            of: PlayerTransition.self,
            bufferingPolicy: .bufferingNewest(1)
        )

        let observing = Task { @MainActor [weak self] in
            var last: PlayerTransition?
            while !Task.isCancelled {
                guard let self else { return }
                let snapshot = self.transitionSnapshot
                if snapshot != last {
                    last = snapshot
                    continuation.yield(snapshot)
                }
                await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                    // A tracking scope reports its first change once, so one resume is all this needs.
                    withObservationTracking {
                        _ = self.currentTrack
                        _ = self.isPlaying
                        _ = self.duration
                    } onChange: {
                        resume.resume()
                    }
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in observing.cancel() }
        return stream
    }
}
