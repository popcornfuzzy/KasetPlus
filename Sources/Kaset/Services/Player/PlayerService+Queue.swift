import Foundation

// MARK: - Queue Management

@MainActor
extension PlayerService {
    // MARK: - Automix Tuning

    /// Replaces the queue's tuning row with the chips the server sent for this queue.
    /// - Parameter chips: The parsed `subHeaderChipCloud` chips, in server order.
    func setQueueTunerChips(_ chips: [QueueTunerChip]) {
        self.queueTunerChips = chips
        self.activeQueueTunerId = chips.first(where: { $0.isSelected })?.id
        if !chips.isEmpty {
            self.logger.debug("Queue tuning row available with \(chips.count) chips")
        }
    }

    /// Marks one chip as the active tuning while keeping the rest of the row.
    ///
    /// A re-tuned response does not repeat the chip row, so the row from the previous response is
    /// kept and only the selection is moved.
    /// - Parameter chipId: Identifier of the chip the user picked.
    func markQueueTunerChipSelected(_ chipId: String) {
        guard !self.queueTunerChips.isEmpty else { return }
        self.queueTunerChips = self.queueTunerChips.map { $0.selecting($0.id == chipId) }
        self.activeQueueTunerId = chipId
    }

    /// Puts back the tuning row a saved session carried, with its own active chip.
    ///
    /// The row is server data Kaset cannot re-derive from the restored songs, so the chips are
    /// persisted with the queue. A session saved before the row was persisted restores without one.
    /// - Parameters:
    ///   - chips: The chips saved with the queue, in server order.
    ///   - activeTunerId: The chip that was selected when the session was saved.
    func restoreQueueTunerChips(_ chips: [QueueTunerChip], activeTunerId: String?) {
        guard !chips.isEmpty else {
            self.setQueueTunerChips([])
            return
        }

        let resolvedActiveId = activeTunerId ?? chips.first(where: { $0.isSelected })?.id
        self.setQueueTunerChips(chips.map { $0.selecting($0.id == resolvedActiveId) })
    }

    /// Re-tunes the current automix queue using one of the server's tuning chips.
    ///
    /// A tuned variant is a different mix playlist, so the upcoming songs are replaced while the
    /// track that is playing keeps playing. The current track stays at the front of the queue so
    /// "next" walks the newly tuned songs.
    /// - Parameter chip: The chip the user selected.
    func applyQueueTunerChip(_ chip: QueueTunerChip) async {
        guard !chip.isSelected else { return }
        guard !self.isApplyingQueueTuner else {
            self.logger.debug("Ignoring tuning request while another is in flight")
            return
        }
        guard let client = self.ytMusicClient else {
            self.logger.warning("No YTMusicClient available for tuning the queue")
            return
        }

        // Move the selection immediately so the tap feels instant. It is reverted if the tuning
        // cannot be applied, so the row never claims a mix the queue is not playing.
        let previousChips = self.queueTunerChips
        self.markQueueTunerChipSelected(chip.id)

        self.isApplyingQueueTuner = true
        defer {
            self.isApplyingQueueTuner = false
        }

        self.logger.info("Applying queue tuning '\(chip.label)'")

        do {
            let result = try await client.getTunedMixQueue(
                playlistId: chip.playlistId,
                params: chip.params,
                videoId: self.currentTrack?.videoId
            )

            let tunedSongs = self.normalizedVariants(result.songs)
            guard !tunedSongs.isEmpty else {
                self.setQueueTunerChips(previousChips)
                self.logger.warning("Tuning '\(chip.label)' returned no songs; keeping the current queue")
                return
            }

            // Replacing the upcoming songs is an undoable queue change, but it must not restart
            // playback, so unlike `playWithMix` this does not touch the player.
            self.clearForwardSkipNavigationStack()
            self.recordQueueStateForUndo()

            var newQueue = tunedSongs
            if let current = self.currentTrack {
                newQueue.removeAll { $0.videoId == current.videoId }
                newQueue.insert(current, at: 0)
            }

            self.queue = newQueue
            self.currentIndex = 0
            // A tuned mix is a new context; hand-queued rows do not survive it.
            self.manualQueueCount = 0
            self.mixContinuationToken = result.continuationToken

            if result.tunerChips.isEmpty {
                self.markQueueTunerChipSelected(chip.id)
            } else {
                self.setQueueTunerChips(result.tunerChips)
            }

            self.saveQueueForPersistence()
            self.logger.info("Tuned queue '\(chip.label)' applied with \(newQueue.count) songs")
        } catch {
            self.setQueueTunerChips(previousChips)
            self.logger.warning("Failed to apply queue tuning '\(chip.label)': \(error.localizedDescription)")
        }
    }

    /// At the end of an infinite mix queue, fetches the next batch and replaces the old queue.
    /// Returns true when playback was advanced to a new batch.
    func rolloverMixQueueAtEndIfNeeded() async -> Bool {
        guard let token = self.mixContinuationToken,
              !self.isFetchingMoreMixSongs,
              let client = self.ytMusicClient,
              !self.queue.isEmpty,
              self.currentIndex >= self.queue.count - 1
        else {
            return false
        }

        self.logger.info("Rolling over mix queue at end using continuation")
        self.isFetchingMoreMixSongs = true
        defer {
            self.isFetchingMoreMixSongs = false
        }

        do {
            let result = try await client.getMixQueueContinuation(continuationToken: token)
            let nextBatch = self.normalizedVariants(result.songs)
            self.mixContinuationToken = result.continuationToken

            guard let nextSong = nextBatch.first else {
                self.logger.warning("Mix rollover returned no playable songs")
                return false
            }

            self.clearForwardSkipNavigationStack()
            self.recordQueueStateForUndo()
            self.queue = nextBatch
            self.currentIndex = 0
            self.manualQueueCount = 0

            await self.play(song: nextSong)
            self.saveQueueForPersistence()

            self.logger.info("Mix queue rolled over: replaced with \(nextBatch.count) songs")
            return true
        } catch {
            self.logger.warning("Failed to roll over mix queue: \(error.localizedDescription)")
            return false
        }
    }

    /// Plays a queue of songs starting at the specified index.
    func playQueue(_ songs: [Song], startingAt index: Int = 0) async {
        guard !songs.isEmpty else { return }
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        let safeIndex = max(0, min(index, songs.count - 1))
        let startingSong = songs[safe: safeIndex]
        // Play the song version of every video track, before any of them starts.
        let preparedSongs = self.normalizedVariants(songs)
        self.queue = preparedSongs
        self.manualQueueCount = 0
        // The clicked row can have a different id once it is resolved to its song, so the starting
        // row is found by that preferred id rather than by the id in the list that was clicked.
        // Searching for the original id made a clicked music video restart the queue at index 0 —
        // Next then walked the playlist from the top instead of from the row that was playing.
        let startingPreferredVideoId = startingSong.map { self.audioPreferredVariant($0).videoId }
        self.currentIndex = startingPreferredVideoId.flatMap { preferredVideoId in
            preparedSongs.firstIndex(where: { $0.videoId == preferredVideoId })
        } ?? min(safeIndex, preparedSongs.count - 1)
        // Clear mix continuation since this is not a mix queue
        self.mixContinuationToken = nil
        self.setQueueTunerChips([])
        if let startingSong {
            await self.play(song: startingSong)
        }
        self.saveQueueForPersistence()
    }

    /// Plays a song and fetches similar songs (radio queue) in the background.
    /// The queue will be populated with similar songs from YouTube Music's radio feature.
    func playWithRadio(song: Song) async {
        self.logger.info("Playing with radio: \(song.title)")
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()

        // Clear mix continuation since this is a song radio, not a mix
        self.mixContinuationToken = nil
        self.setQueueTunerChips([])

        // Start with just this song in the queue, already resolved to its audio variant.
        self.queue = [self.audioPreferredVariant(song)]
        self.currentIndex = 0
        self.manualQueueCount = 0
        await self.play(song: song)

        // A video seed plays as its song, so the radio is seeded by the row that is actually playing.
        // Asking for the video's id failed the "still the same song" check in `fetchAndApplyRadioQueue`
        // and discarded the fetched station, leaving a one-song queue.
        await self.fetchAndApplyRadioQueue(for: self.currentTrack?.videoId ?? song.videoId)
        self.saveQueueForPersistence()
    }

    /// Plays an artist mix from a mix playlist ID.
    /// Fetches a fresh randomized queue from the API each time.
    /// Supports infinite mix - automatically fetches more songs as you approach the end.
    /// - Parameters:
    ///   - playlistId: The mix playlist ID (e.g., "RDEM..." for artist mix)
    ///   - startVideoId: Optional video ID to start with. If nil, API picks a random starting point.
    func playWithMix(playlistId: String, startVideoId: String?) async {
        self.logger.info("Playing mix playlist: \(playlistId), startVideoId: \(startVideoId ?? "nil (random)")")
        // The queue is fetched before anything can play. Claim the playback request now, so a song
        // clicked while the mix is loading is not replaced by the mix that was asked for first.
        self.playbackRequestGeneration += 1
        let requestGeneration = self.playbackRequestGeneration
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()

        guard let client = self.ytMusicClient else {
            self.logger.warning("No YTMusicClient available for playing mix")
            return
        }

        do {
            // Fetch mix queue from API
            let result = try await client.getMixQueue(playlistId: playlistId, startVideoId: startVideoId)
            guard requestGeneration == self.playbackRequestGeneration else {
                self.logger.info("Mix request was superseded while loading; not starting it")
                return
            }
            guard !result.songs.isEmpty else {
                self.logger.warning("Mix queue returned empty")
                return
            }

            // Store continuation token for infinite mix
            self.mixContinuationToken = result.continuationToken
            self.setQueueTunerChips(result.tunerChips)

            // Shuffle the queue to get a different order each time
            // YouTube's API returns a personalized but consistent order per session,
            // so we shuffle to give the user variety on each Mix button click.
            // Normalize afterwards so video tracks become their song variants before playback.
            let shuffledSongs = self.normalizedVariants(result.songs.shuffled())

            // Set up the queue and play the first song
            self.queue = shuffledSongs
            self.currentIndex = 0
            self.manualQueueCount = 0
            self.currentTrack = shuffledSongs[0]

            // Start playback
            await self.play(videoId: shuffledSongs[0].videoId)

            self.logger.info("Mix queue loaded with \(shuffledSongs.count) songs, hasContinuation: \(result.continuationToken != nil)")
            self.saveQueueForPersistence()
        } catch {
            self.logger.warning("Failed to fetch mix queue: \(error.localizedDescription)")
        }
    }

    /// Fetches more songs for the current mix when approaching the end of the queue.
    /// This enables "infinite mix" behavior like YouTube Music web.
    func fetchMoreMixSongsIfNeeded() async {
        let songsRemaining = self.queue.count - self.currentIndex - 1
        self.logger.debug("Infinite mix check: \(songsRemaining) songs remaining, hasContinuation: \(self.mixContinuationToken != nil)")

        // Only fetch if we have a continuation token and we're near the end
        guard let token = mixContinuationToken,
              !isFetchingMoreMixSongs,
              let client = ytMusicClient
        else {
            return
        }

        // Fetch more when we're within 10 songs of the end
        guard songsRemaining <= 10 else {
            return
        }

        self.logger.info("Fetching more mix songs, \(songsRemaining) remaining in queue")
        self.isFetchingMoreMixSongs = true

        do {
            let result = try await client.getMixQueueContinuation(continuationToken: token)
            self.logger.debug("Continuation returned \(result.songs.count) songs, hasNextToken: \(result.continuationToken != nil)")

            // Filter out songs already in queue to avoid duplicates
            let existingIds = Set(queue.map(\.videoId))
            let newSongs = self.normalizedVariants(result.songs.filter { !existingIds.contains($0.videoId) })

            if !newSongs.isEmpty {
                // Create a new array to ensure @Observable triggers UI update
                var updatedQueue = self.queue
                updatedQueue.append(contentsOf: newSongs)
                self.queue = updatedQueue
                self.logger.info("Added \(newSongs.count) new songs to queue, total: \(self.queue.count)")
                self.saveQueueForPersistence()
            }

            // Update continuation token for next batch
            self.mixContinuationToken = result.continuationToken
        } catch {
            self.logger.warning("Failed to fetch more mix songs: \(error.localizedDescription)")
        }

        self.isFetchingMoreMixSongs = false
    }

    /// Fetches radio queue and applies it, keeping the current song at the front.
    func fetchAndApplyRadioQueue(for videoId: String) async {
        guard let client = ytMusicClient else {
            self.logger.warning("No YTMusicClient available for fetching radio queue")
            return
        }

        do {
            let radioResult = try await client.getRadioQueue(videoId: videoId)
            let radioSongs = radioResult.songs
            guard !radioSongs.isEmpty else {
                self.logger.info("No radio songs returned")
                return
            }

            // Only update if we're still playing the same song
            guard let currentSong = self.currentTrack, currentSong.videoId == videoId else {
                self.logger.info("Track changed, discarding radio queue")
                return
            }

            // Ensure the current song is at the front of the queue
            // The radio queue may or may not include the seed song
            var newQueue: [Song] = []

            // Check if the current song is already in the radio queue
            let radioContainsCurrentSong = radioSongs.contains { $0.videoId == videoId }

            if radioContainsCurrentSong {
                // Find the index of current song and reorder queue to start from it
                if let currentSongIndex = radioSongs.firstIndex(where: { $0.videoId == videoId }) {
                    // Put current song first, then the rest
                    newQueue.append(currentSong)
                    for (index, song) in radioSongs.enumerated() where index != currentSongIndex {
                        newQueue.append(song)
                    }
                } else {
                    newQueue = radioSongs
                }
            } else {
                // Current song not in radio queue - prepend it
                newQueue.append(currentSong)
                newQueue.append(contentsOf: radioSongs)
            }

            self.clearForwardSkipNavigationStack()
            self.recordQueueStateForUndo()
            self.queue = self.normalizedVariants(newQueue)
            self.currentIndex = 0
            self.manualQueueCount = 0
            self.setQueueTunerChips(radioResult.tunerChips)
            self.logger.info("Radio queue updated with \(newQueue.count) songs (current song at front)")
            self.saveQueueForPersistence()
        } catch {
            self.logger.warning("Failed to fetch radio queue: \(error.localizedDescription)")
        }
    }

    /// Clears the entire queue and current track (for "Clear" in side panel). Records state for undo.
    func clearQueueEntirely() {
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        self.mixContinuationToken = nil
        self.setQueueTunerChips([])
        self.queue = []
        self.currentIndex = 0
        self.manualQueueCount = 0
        self.logger.info("Queue cleared entirely")
        self.saveQueueForPersistence()
    }

    /// Clears the playback queue except for the currently playing track.
    func clearQueue() {
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        // Clear mix continuation since queue is being manually cleared
        self.mixContinuationToken = nil
        self.setQueueTunerChips([])

        guard let currentTrack else {
            self.queue = []
            self.currentIndex = 0
            self.manualQueueCount = 0
            self.saveQueueForPersistence()
            return
        }
        // Keep only the current track
        self.queue = [currentTrack]
        self.currentIndex = 0
        self.manualQueueCount = 0
        self.logger.info("Queue cleared, keeping current track")
        self.saveQueueForPersistence()
    }

    /// Plays a song from the queue at the specified index.
    func playFromQueue(at index: Int) async {
        guard index >= 0, index < self.queue.count else { return }
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.currentIndex = index
        if let song = queue[safe: index] {
            await self.play(song: song)
        }
        // Check if we need to fetch more songs for infinite mix
        await self.fetchMoreMixSongsIfNeeded()
        self.saveQueueForPersistence()
    }

    /// The rows directly below the playing row that the reader queued by hand.
    ///
    /// Empty when there is no playing row, when the count has outlived the queue it described, or when
    /// the queue is shorter than the run claims — every caller reads this instead of the raw count.
    var manualQueueRange: Range<Int> {
        let start = max(0, self.currentIndex + 1)
        let end = min(self.queue.count, start + max(0, self.manualQueueCount))
        return start ..< max(start, end)
    }

    /// Where a hand-queued song goes: the front of the run ("Play Next") or its end ("Add to Queue").
    ///
    /// Clamped against the queue so a count left over from a queue that has since shrunk can never
    /// index out of bounds. An empty queue takes the song at index 0, exactly as an append used to.
    private func manualQueueInsertIndex(atFront: Bool) -> Int {
        let start = max(0, self.currentIndex + 1)
        let end = self.manualQueueRange.upperBound
        let index = atFront ? start : end
        return max(0, min(index, self.queue.count))
    }

    /// Records that `count` songs were just inserted into the hand-queued run.
    private func growManualQueue(by count: Int) {
        let start = max(0, self.currentIndex + 1)
        self.manualQueueCount = max(0, min(self.manualQueueCount + count, max(0, self.queue.count - start)))
    }

    /// Inserts songs immediately after the current track, above songs already hand-queued.
    /// - Parameter songs: The songs to insert into the queue.
    func insertNextInQueue(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        self.clearYouTubeAutoplayState()
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        let preparedSongs = self.normalizedVariants(songs)
        // An empty queue has no playing row for queued songs to sit under: the insert is just the queue.
        let hadQueue = !self.queue.isEmpty
        let insertIndex = self.manualQueueInsertIndex(atFront: true)
        self.queue.insert(contentsOf: preparedSongs, at: insertIndex)
        if hadQueue {
            self.growManualQueue(by: preparedSongs.count)
        }
        self.logger.info("Inserted \(preparedSongs.count) songs to play next at position \(insertIndex)")
        self.saveQueueForPersistence()
    }

    /// Removes every row the reader added by hand, leaving the playing row and the loaded queue.
    ///
    /// This is the queue section's clear button: the playlist, album or mix keeps playing on as if the
    /// songs had never been added.
    func clearManualQueue() {
        let run = self.manualQueueRange
        guard !run.isEmpty else { return }
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        self.queue.removeSubrange(run)
        self.manualQueueCount = 0
        self.logger.info("Cleared \(run.count) hand-queued songs from the queue")
        self.saveQueueForPersistence()
    }

    /// Removes songs from the queue by video ID.
    /// - Parameter videoIds: Set of video IDs to remove.
    func removeFromQueue(videoIds: Set<String>) {
        // The row that is playing stays, as it does for every other queue change: removing it would
        // leave the track playing outside the queue and the highlight on another song.
        var removable = videoIds
        if let playingVideoId = self.currentTrack?.videoId {
            removable.remove(playingVideoId)
        }
        guard !removable.isEmpty else { return }
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        let previousCount = self.queue.count
        let removedFromManualQueue = self.manualQueueRange.filter { removable.contains(self.queue[$0].videoId) }.count
        self.queue.removeAll { removable.contains($0.videoId) }

        // Adjust currentIndex if needed
        if let current = currentTrack,
           let newIndex = queue.firstIndex(where: { $0.videoId == current.videoId })
        {
            self.currentIndex = newIndex
        } else if self.currentIndex >= self.queue.count {
            self.currentIndex = max(0, self.queue.count - 1)
        }

        // The rows that went were hand-queued ones, so the run below the playing row is shorter too.
        self.manualQueueCount = max(0, self.manualQueueCount - removedFromManualQueue)
        self.trimManualQueue()

        self.logger.info("Removed \(previousCount - self.queue.count) songs from queue")
        self.saveQueueForPersistence()
    }

    /// Keeps the hand-queued count inside the queue after a change that could invalidate it.
    private func trimManualQueue() {
        let rowsBelowPlayhead = max(0, self.queue.count - max(0, self.currentIndex + 1))
        self.manualQueueCount = max(0, min(self.manualQueueCount, rowsBelowPlayhead))
    }

    /// Whether moving the queue's `source` row to `destination` would move the **playing** row.
    ///
    /// The playing row is locked. Its index is what the queue's highlight, its auto-scroll and the
    /// WebView's own alignment all read, so a reorder that changes it makes the whole list jump — which
    /// is the glitch a drag across the playing row left behind. A drag within one side of it is
    /// unaffected, so a song can still be dropped directly under the playing one, and one above it can
    /// still be moved around the songs above it.
    ///
    /// One function, so the table's own drop feedback refuses exactly what the model refuses. A
    /// `currentIndex` below zero (no highlighted row — YouTube autoplay) locks nothing, and the row
    /// being dragged is the caller's own guard (`source == currentIndex` moves nothing by itself).
    nonisolated static func reorderMovesPlayingRow(from source: Int, to destination: Int, currentIndex: Int) -> Bool {
        guard currentIndex >= 0, source != currentIndex else { return false }
        // Dropping *above* the playing row inserts before it, which pushes it down one.
        guard destination != currentIndex else { return true }
        return (source < currentIndex && destination > currentIndex)
            || (source > currentIndex && destination <= currentIndex)
    }

    /// Reorders the queue by moving items from source indices to destination offset.
    ///
    /// Used for drag-and-drop reordering. The row that is playing neither moves nor lets anything else
    /// move it: the whole move is refused, so a drag across the playing row leaves the queue — and its
    /// highlight — exactly as they were (see `reorderMovesPlayingRow`).
    ///
    /// A drop is the move and nothing else: the row lands where it is released. The sections follow the
    /// positions rather than the songs, so a row reads as hand-queued exactly when it stands in the run
    /// under the playing row — dragging a row across the boundary files it by where it landed, which is
    /// all the reader asked for.
    /// - Parameters:
    ///   - source: Indices of items to move.
    ///   - destination: Index where items will be placed (after removal from source).
    func reorderQueue(from source: IndexSet, to destination: Int) {
        guard !source.contains(self.currentIndex) else {
            self.logger.warning("Cannot reorder: cannot move current track")
            return
        }
        guard destination != self.currentIndex else {
            self.logger.warning("Cannot reorder: destination is current track")
            return
        }
        // A single-item move is the drag path; a move that would shift the playing row is refused here
        // as well as in the table, so nothing can reorder around it by another route.
        if source.count == 1,
           let sourceRow = source.first,
           Self.reorderMovesPlayingRow(from: sourceRow, to: destination, currentIndex: self.currentIndex)
        {
            self.logger.warning("Cannot reorder: the move would shift the playing row")
            return
        }
        var newQueue = self.queue
        newQueue.move(fromOffsets: source, toOffset: destination)
        // A drop back onto a row's own slot is not a move: no undo entry, no save, nothing to redraw.
        guard newQueue != self.queue else { return }

        // The row that is playing is where it was, or the move does not happen.
        //
        // The rule above is the single-item drag the table asks about; this is the same invariant
        // stated on the *result*, so no other shape of `source` can shift the row either — and it is
        // why the playing row's index needs no adjustment after a move: it cannot have changed.
        if let playing = self.queue[safe: self.currentIndex],
           newQueue.firstIndex(where: { $0.videoId == playing.videoId }) != self.currentIndex
        {
            self.logger.warning("Cannot reorder: the move would shift the playing row")
            return
        }

        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        self.queue = newQueue
        // The run's length is how many rows the reader queued under the playing row; a drag moves a row
        // without adding or removing one, so the count only has to stay inside the queue.
        self.manualQueueCount = max(0, min(self.manualQueueCount, self.queue.count - max(0, self.currentIndex + 1)))
        self.logger.info("Queue reordered: moved from \(source) to \(destination)")
        self.saveQueueForPersistence()
    }

    /// Shuffles the queue, keeping the current track in place at the front.
    func shuffleQueue() {
        guard self.queue.count > 1 else { return }
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()

        // Remove current track, shuffle the rest, put current track at front.
        // A shuffle deals the hand-queued rows in with the playlist's, so afterwards they are all
        // just the queue — nothing sits in a run below the playing row any more.
        if let currentSong = queue[safe: currentIndex] {
            var shuffled = self.queue
            shuffled.remove(at: self.currentIndex)
            shuffled.shuffle()
            shuffled.insert(currentSong, at: 0)
            self.queue = shuffled
            self.currentIndex = 0
        } else {
            self.queue.shuffle()
            self.currentIndex = 0
        }
        self.manualQueueCount = 0

        self.logger.info("Queue shuffled")
        self.saveQueueForPersistence()
    }

    /// Adds songs to the hand-queued run, below everything already added and above the rest of the
    /// queue ("Add to Queue").
    /// - Parameter songs: The songs to queue by hand.
    func appendToQueue(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        // The insert shifts every row below it, so indices recorded by earlier `next()` calls no longer
        // name the rows they did.
        self.clearForwardSkipNavigationStack()
        self.recordQueueStateForUndo()
        let preparedSongs = self.normalizedVariants(songs)
        // An empty queue has no playing row for the songs to sit under: they are simply the queue.
        let hadQueue = !self.queue.isEmpty
        let insertIndex = self.manualQueueInsertIndex(atFront: false)
        self.queue.insert(contentsOf: preparedSongs, at: insertIndex)
        if hadQueue {
            self.growManualQueue(by: preparedSongs.count)
        }
        self.logger.info("Added \(preparedSongs.count) songs to the queue at position \(insertIndex)")
        self.saveQueueForPersistence()
    }

    // MARK: - Queue Persistence

    /// Serialized playback session persisted across launches.
    private struct PersistedPlaybackSession: Codable {
        let queue: [Song]
        let currentIndex: Int
        let currentVideoId: String?
        let progress: TimeInterval
        let duration: TimeInterval
        /// Optional so a session saved before the hand-queued run existed still decodes.
        let manualQueueCount: Int?
        /// The automix tuning row the queue offered; `nil` for a queue without one.
        let tunerChips: [QueueTunerChip]?
        /// The chip that was selected when the session was saved.
        let activeTunerId: String?
        /// Continuation of the infinite mix the queue came from; `nil` when the queue has no mix.
        let mixContinuationToken: String?
    }

    /// UserDefaults keys for queue persistence (no expiry; saved queue is kept until overwritten or cleared).
    private static let savedQueueKey = "kaset.saved.queue"
    private static let savedQueueIndexKey = "kaset.saved.queueIndex"
    private static let savedPlaybackSessionKey = "kaset.saved.playbackSession"

    /// Saves the current queue to UserDefaults for restoration on next launch.
    /// - Parameter isCheckpoint: The write is a position checkpoint rather than a queue change. Those
    ///   happen every few seconds during playback, so they leave a debug entry instead of the info line
    ///   a queue change does.
    func saveQueueForPersistence(isCheckpoint: Bool = false) {
        guard !self.queue.isEmpty else {
            self.removeSavedPlaybackSession()
            self.logger.info("Cleared saved playback session (queue is empty)")
            return
        }

        do {
            let encoder = JSONEncoder()
            let safeIndex = min(max(self.currentIndex, 0), self.queue.count - 1)
            let currentVideoId = self.currentTrack?.videoId ?? self.queue[safe: safeIndex]?.videoId
            let resolvedDuration = max(self.duration, self.currentTrack?.duration ?? self.queue[safe: safeIndex]?.duration ?? 0)
            let clampedProgress = resolvedDuration > 0
                ? min(max(self.progress, 0), resolvedDuration)
                : max(self.progress, 0)

            let queueData = try encoder.encode(self.queue)
            let sessionData = try encoder.encode(
                PersistedPlaybackSession(
                    queue: self.queue,
                    currentIndex: safeIndex,
                    currentVideoId: currentVideoId,
                    progress: clampedProgress,
                    duration: resolvedDuration,
                    manualQueueCount: self.manualQueueCount,
                    tunerChips: self.queueTunerChips.isEmpty ? nil : self.queueTunerChips,
                    activeTunerId: self.activeQueueTunerId,
                    mixContinuationToken: self.mixContinuationToken
                )
            )

            UserDefaults.standard.set(queueData, forKey: Self.savedQueueKey)
            UserDefaults.standard.set(safeIndex, forKey: Self.savedQueueIndexKey)
            UserDefaults.standard.set(sessionData, forKey: Self.savedPlaybackSessionKey)
            if isCheckpoint {
                self.logger.debug(
                    "Checkpointed playback session at \(Int(clampedProgress))s of \(Int(resolvedDuration))s"
                )
            } else {
                self.logger.info("Saved playback session with \(self.queue.count) songs at index \(safeIndex)")
            }
        } catch {
            self.logger.error("Failed to save playback session: \(error.localizedDescription)")
        }
    }

    /// Restores the queue from UserDefaults if available.
    /// - Returns: True if queue was restored, false otherwise.
    @discardableResult
    func restoreQueueFromPersistence() -> Bool {
        let decoder = JSONDecoder()

        if let sessionData = UserDefaults.standard.data(forKey: Self.savedPlaybackSessionKey) {
            do {
                let savedSession = try decoder.decode(PersistedPlaybackSession.self, from: sessionData)
                guard !savedSession.queue.isEmpty else {
                    self.logger.info("Saved playback session is empty")
                    UserDefaults.standard.removeObject(forKey: Self.savedPlaybackSessionKey)
                    return self.restoreLegacyQueueFromPersistence(using: decoder)
                }

                let resolvedIndex = self.resolvedPersistedQueueIndex(
                    savedIndex: savedSession.currentIndex,
                    currentVideoId: savedSession.currentVideoId,
                    in: savedSession.queue
                )

                self.applyRestoredPlaybackSession(
                    queue: savedSession.queue,
                    currentIndex: resolvedIndex,
                    progress: savedSession.progress,
                    duration: savedSession.duration,
                    manualQueueCount: savedSession.manualQueueCount ?? 0,
                    tunerChips: savedSession.tunerChips ?? [],
                    activeTunerId: savedSession.activeTunerId,
                    mixContinuationToken: savedSession.mixContinuationToken
                )
                self.logger.info(
                    "Restored playback session with \(savedSession.queue.count) songs at index \(resolvedIndex)"
                )
                return true
            } catch {
                self.logger.error("Failed to restore playback session: \(error.localizedDescription)")
                UserDefaults.standard.removeObject(forKey: Self.savedPlaybackSessionKey)
            }
        }

        return self.restoreLegacyQueueFromPersistence(using: decoder)
    }

    /// Clears the saved queue from UserDefaults.
    func clearSavedQueue() {
        self.removeSavedPlaybackSession()
        self.logger.info("Cleared saved queue")
    }

    /// Restores the legacy queue/index payload when no playback session is available.
    private func restoreLegacyQueueFromPersistence(using decoder: JSONDecoder) -> Bool {
        guard let queueData = UserDefaults.standard.data(forKey: Self.savedQueueKey),
              let savedIndex = UserDefaults.standard.object(forKey: Self.savedQueueIndexKey) as? Int
        else {
            self.logger.info("No saved queue found")
            return false
        }

        do {
            let savedQueue = try decoder.decode([Song].self, from: queueData)
            guard !savedQueue.isEmpty else {
                self.logger.info("Saved queue is empty")
                self.clearSavedQueue()
                return false
            }

            let resolvedIndex = self.resolvedPersistedQueueIndex(
                savedIndex: savedIndex,
                currentVideoId: nil,
                in: savedQueue
            )
            let restoredDuration = savedQueue[safe: resolvedIndex]?.duration ?? 0

            self.applyRestoredPlaybackSession(
                queue: savedQueue,
                currentIndex: resolvedIndex,
                progress: 0,
                duration: restoredDuration
            )
            self.logger.info("Restored legacy queue with \(savedQueue.count) songs at index \(resolvedIndex)")
            return true
        } catch {
            self.logger.error("Failed to restore legacy queue: \(error.localizedDescription)")
            self.clearSavedQueue()
            return false
        }
    }

    /// Removes all persisted queue/session payloads.
    private func removeSavedPlaybackSession() {
        UserDefaults.standard.removeObject(forKey: Self.savedQueueKey)
        UserDefaults.standard.removeObject(forKey: Self.savedQueueIndexKey)
        UserDefaults.standard.removeObject(forKey: Self.savedPlaybackSessionKey)
    }

    /// Resolves the queue index from saved metadata, preferring the saved video ID when available.
    private func resolvedPersistedQueueIndex(
        savedIndex: Int,
        currentVideoId: String?,
        in queue: [Song]
    ) -> Int {
        if let currentVideoId,
           let matchingIndex = queue.firstIndex(where: { $0.videoId == currentVideoId })
        {
            return matchingIndex
        }

        return min(max(savedIndex, 0), queue.count - 1)
    }

    // MARK: - Queue Metadata Enrichment

    /// How many rows one queue change may enrich.
    ///
    /// A 200-row restore is *one* change. Without a cap it would serialise 200 `getSong` calls — twenty
    /// seconds of requests at the spacing below — before the reader had touched anything. The next
    /// change carries on from where this one stopped, and the rows nearest the playhead are the ones
    /// that get filled first.
    static let enrichmentBatchLimit = 8

    /// Watches the queue and enriches what changed.
    ///
    /// This replaces a 30 s sweep of the whole queue: a queue that has not changed has nothing to
    /// enrich, so a clock only ever re-asked the same questions. The observer re-arms itself after
    /// every change and holds the player weakly, so it adds no task of its own to keep alive.
    func observeQueueEnrichment() {
        withObservationTracking {
            _ = self.queue
        } onChange: {
            // Detached, like every other setting/state observation here: a `Task {}` would inherit the
            // access list of the scope that wrote the queue (see `docs/common-bug-patterns.md`).
            Task.detached { [weak self] in
                await self?.queueChanged()
            }
        }
    }

    private func queueChanged() {
        self.observeQueueEnrichment()
        self.scheduleEnrichmentPass()
    }

    /// Coalesces a burst of changes into one bounded pass.
    private func scheduleEnrichmentPass() {
        self.enrichmentPass?.cancel()
        self.enrichmentPass = Task { @MainActor [weak self] in
            // A moment's quiet: adding a row usually touches the queue more than once.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            await self.enrichQueueMetadata(limit: Self.enrichmentBatchLimit)
        }
    }

    /// Identifies songs in the queue that need metadata enrichment.
    /// - Returns: Array of tuples containing index and videoId for songs needing enrichment.
    func identifySongsNeedingEnrichment() -> [(index: Int, videoId: String)] {
        var songsNeedingEnrichment: [(index: Int, videoId: String)] = []

        for (index, song) in queue.enumerated() {
            // Check if song needs enrichment:
            // 1. No artists or all artists are empty/unknown
            // 2. Title is placeholder ("Loading..." or empty)
            // 3. No thumbnail
            let needsEnrichment = song.artists.isEmpty ||
                song.artists.allSatisfy { $0.name.isEmpty || $0.name == "Unknown Artist" } ||
                song.title.isEmpty ||
                song.title == "Loading..." ||
                song.thumbnailURL == nil

            if needsEnrichment {
                songsNeedingEnrichment.append((index: index, videoId: song.videoId))
            }
        }

        return songsNeedingEnrichment
    }

    /// Enriches up to `limit` incomplete rows, nearest the playhead first.
    ///
    /// A row that has already been asked about is never asked again, whatever came back: a provider
    /// that has no better metadata for a video would otherwise be asked for it on every change.
    func enrichQueueMetadata(limit: Int = .max) async {
        guard let client = self.ytMusicClient else { return }

        let playhead = max(0, self.queueHighlightIndex ?? self.currentIndex)
        let candidates = self.identifySongsNeedingEnrichment()
            .filter { !self.enrichedVideoIds.contains($0.videoId) }
            .sorted { abs($0.index - playhead) < abs($1.index - playhead) }

        guard !candidates.isEmpty else { return }
        let batch = Array(candidates.prefix(limit))
        self.logger.info("Enriching metadata for \(batch.count) of \(candidates.count) incomplete queue rows")

        // Process in small batches to avoid overwhelming the API; one song at a time to be gentle.
        for (index, videoId) in batch {
            // Check if still needed (song might have been removed or replaced)
            guard index < queue.count, queue[index].videoId == videoId else { continue }

            do {
                let enrichedSong = try await client.getSong(videoId: videoId)
                // Only a row that was actually asked about is settled. A failed fetch stays
                // eligible, so a transient error is retried by a later pass rather than leaving the
                // row "Loading..." for the session.
                self.enrichedVideoIds.insert(videoId)

                if index < queue.count, queue[index].videoId == videoId {
                    queue[index] = enrichedSong
                    self.logger.debug("Enriched song \(index): '\(enrichedSong.title)' - artists: \(enrichedSong.artistsDisplay)")
                }

                if batch.count > 1 {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                self.logger.warning("Failed to enrich metadata for song \(videoId): \(error.localizedDescription)")
            }
        }

        self.saveQueueForPersistence()
    }
}
