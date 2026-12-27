import FoundationModels
import SwiftUI

/// Right sidebar panel displaying lyrics for the current track.
@available(macOS 26.0, *)
struct LyricsView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(SyncedLyricsService.self) private var syncedLyricsService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let client: any YTMusicClientProtocol

    @State private var loadTask: Task<Void, Never>?
    @State private var isLoadingFallback = false

    // AI explanation state
    @State private var lyricsSummary: LyricsSummary?
    @State private var partialSummary: LyricsSummary.PartiallyGenerated?
    @State private var isExplaining = false
    @State private var showExplanation = false
    @State private var explanationError: String?

    private let logger = DiagnosticsLogger.ai

    /// Namespace for glass effect morphing.
    @Namespace private var lyricsNamespace

    private var hasLyricsForCurrentTrack: Bool {
        guard let videoId = self.playerService.currentTrack?.videoId else { return false }
        return self.syncedLyricsService.currentLyricsVideoId == videoId
    }

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: 0) {
                // Header
                self.headerView

                Divider()
                    .opacity(0.3)

                // Content
                self.contentView
            }
            .frame(width: 280)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
            .glassEffectID("lyricsPanel", in: self.lyricsNamespace)
        }
        .glassEffectTransition(.materialize)
        .onChange(of: self.playerService.currentTrack?.videoId) { _, newVideoId in
            self.loadTask?.cancel()
            if let videoId = newVideoId, self.playerService.lyricsEntryId(for: videoId) != self.syncedLyricsService.search.lastLoadedIdentity {
                // Reset explanation when track changes
                self.lyricsSummary = nil
                self.partialSummary = nil
                self.showExplanation = false
                self.explanationError = nil
            }
            self.startLyricsLoad(for: newVideoId)
        }
        .onChange(of: self.playerService.observedWebMetadata) { _, _ in
            self.retryLyricsLoadIfMetadataImproved()
        }
        .onChange(of: self.playerService.currentTrack?.title) { _, _ in
            self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
        }
        .onChange(of: self.playerService.duration) { _, newDuration in
            guard newDuration > 0 else { return }
            self.retryLyricsLoadIfMetadataImproved()
        }
        .onChange(of: self.playerService.isPlaying) { _, isPlaying in
            guard isPlaying else { return }
            self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
        }
        .task {
            if let videoId = playerService.currentTrack?.videoId {
                await self.loadLyricsWhenReady(for: videoId)
            }
        }
        .onChange(of: self.syncedLyricsService.currentLyrics) { _, newLyrics in
            self.updateLyricsPolling(for: newLyrics)
        }
        .onDisappear {
            // Hand the poll over when the fullscreen lyrics take it.
            if !self.shouldKeepLyricsPollingOnDisappear {
                SingletonPlayerWebView.shared.stopLyricsPoll()
            }
        }
        .onAppear {
            self.updateLyricsPolling(for: self.syncedLyricsService.currentLyrics)
            if case .synced = self.syncedLyricsService.currentLyrics {
                SingletonPlayerWebView.shared.sendCurrentLyricsTime()
            }
        }
    }

    private var shouldKeepLyricsPollingOnDisappear: Bool {
        LyricsPollHandoff.shouldKeepPollingAfterSidebarDisappears(
            isFullscreenPresented: self.playerService.showFullscreenNowPlaying,
            hasSyncedLyrics: self.syncedLyricsService.hasSyncedLyrics(
                for: self.playerService.currentTrack?.videoId
            )
        )
    }

    private func updateLyricsPolling(for result: LyricResult) {
        if case .synced = result {
            SingletonPlayerWebView.shared.startLyricsPoll()
        } else {
            SingletonPlayerWebView.shared.stopLyricsPoll()
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack {
            Text("Lyrics")
                .font(.headline)
                .foregroundStyle(.primary)
            Spacer()

            Button {
                Task {
                    await self.refreshLyrics()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(String(localized: "Refresh lyrics"))
            .accessibilityLabel(String(localized: "Refresh lyrics"))
            .disabled(self.playerService.currentTrack == nil || self.syncedLyricsService.isLoading || self.isLoadingFallback)

            // Explain button (AI-powered)
            if self.syncedLyricsService.currentLyrics.isAvailable {
                Button {
                    if self.showExplanation {
                        self.showExplanation = false
                    } else if self.lyricsSummary != nil {
                        self.showExplanation = true
                    } else {
                        Task {
                            await self.explainLyrics()
                        }
                    }
                } label: {
                    if self.isExplaining {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.6)
                            .frame(width: 10, height: 10)
                    } else {
                        Image(systemName: self.showExplanation ? "sparkles.rectangle.stack.fill" : "sparkles")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(self.showExplanation ? .purple : .secondary)
                .help(String(localized: "Explain lyrics with AI"))
                .accessibilityLabel(self.showExplanation ? String(localized: "Hide lyrics explanation") : String(localized: "Explain lyrics with AI"))
                .requiresIntelligence()
                .disabled(self.isExplaining)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Content

    private enum ContentPhase: Equatable {
        case noTrack
        case loading
        case loaded
    }

    private var contentPhase: ContentPhase {
        guard self.playerService.currentTrack != nil else { return .noTrack }
        if !self.hasLyricsForCurrentTrack || self.syncedLyricsService.isLoading || self.isLoadingFallback {
            return .loading
        }
        return .loaded
    }

    private var contentView: some View {
        VStack(spacing: 0) {
            switch self.contentPhase {
            case .noTrack:
                self.noTrackPlayingView
                    .transition(.opacity)
            case .loading:
                self.loadingView
                    .transition(LyricsSurfaceMotion.skeletonSwap(reduceMotion: self.reduceMotion))
            case .loaded:
                self.loadedLyricsView
                    .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.reveal, value: self.contentPhase)
    }

    private var loadedLyricsView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A lower-fidelity result is shown, but a better one may still
            // arrive from another provider. The animation sits on the stack,
            // not on a transparent `Group`, so the caption's removal takes its
            // height with it and the sheet closes the gap.
            if self.syncedLyricsService.searchingForBetterLyrics {
                LyricsSearchingCaption()
            }

            Group {
                switch self.syncedLyricsService.currentLyrics {
                case let .synced(synced):
                    self.syncedLyricsContentView(synced)
                case let .plain(plain):
                    self.plainLyricsContentView(plain)
                case .unavailable:
                    self.noLyricsView
                }
            }
            // A better sheet usually arrives in the same update that removes the
            // caption: exempt the sheet so its rows swap without animating; only
            // the panel's layout moves with the caption.
            .animation(nil, value: self.syncedLyricsService.currentLyrics)
        }
        .animation(
            self.reduceMotion ? nil : LyricsSurfaceMotion.searchingCaption,
            value: self.syncedLyricsService.searchingForBetterLyrics
        )
    }

    private var loadingView: some View {
        LyricsSkeletonView(
            palette: .panel,
            statusTitle: String(localized: "Loading lyrics...", comment: "Lyrics panel loading state"),
            statusMessage: self.syncedLyricsService.loadingProvider.map { String(localized: "Searching \($0)") }
        )
    }

    private func syncedLyricsContentView(_ synced: SyncedLyrics) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // AI Explanation section (streaming or complete)
            if self.isExplaining || self.showExplanation || self.explanationError != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if self.isExplaining, let partial = partialSummary {
                            self.streamingExplanationSection(partial)
                        } else if self.showExplanation, let summary = lyricsSummary {
                            self.explanationSection(summary)
                        } else if let error = explanationError {
                            self.errorSection(error)
                        }
                    }
                }
                .frame(maxHeight: 200)
                Divider().opacity(0.3)
            }

            VStack(spacing: 0) {
                // The clock stream is read by the sheet, not by this panel: nothing else in the
                // panel changes with playback, and rebuilding its glass, header and footer ten
                // times a second to hand the sheet a number was work nothing asked for.
                LyricsClockReader { currentTimeMs, isPlaying, isFullscreenPresented in
                    SyncedLyricsDisplayView(
                        lyrics: synced,
                        currentTimeMs: currentTimeMs,
                        isPlaying: isPlaying,
                        // The fullscreen player is an overlay over this panel, so the
                        // karaoke animation is invisible while it is up: a covered sheet
                        // draws no frames at all, and keeps its clock from the samples.
                        isCovered: isFullscreenPresented,
                        onSeek: { timeMs in
                            Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) }
                        }
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.clear)

                self.sourceFooter(source: synced.source)
            }
            .onAppear {
                self.updateLyricsPolling(for: self.syncedLyricsService.currentLyrics)
            }
        }
    }

    /// Sticky footer under the panel: which provider supplied the lyrics, and a picker when it
    /// offers more than one community version. Shared with the Now Playing sidebar's lyric page, so
    /// both state the source the same way.
    private func sourceFooter(source: String?) -> some View {
        LyricsSourceFooter(source: source)
    }

    private func plainLyricsContentView(_ lyrics: Lyrics) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // AI Explanation section (streaming or complete)
                    if self.isExplaining, let partial = partialSummary {
                        self.streamingExplanationSection(partial)
                        Divider()
                            .padding(.vertical, 12)
                    } else if self.showExplanation, let summary = lyricsSummary {
                        self.explanationSection(summary)
                        Divider()
                            .padding(.vertical, 12)
                    } else if let error = explanationError {
                        self.errorSection(error)
                        Divider()
                            .padding(.vertical, 12)
                    }

                    // Lyrics text
                    Text(lyrics.text)
                        .font(.system(size: 15, weight: .medium))
                        .lineSpacing(8)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 20)

                    // The submitter credit sits at the end of the lyrics.
                    if let attribution = lyrics.attribution, attribution.hasSubmitter {
                        LyricsSubmitterCredit(attribution: attribution)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 20)
                    }
                }
            }

            self.sourceFooter(source: lyrics.source)
        }
    }

    private func explanationSection(_ summary: LyricsSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Mood
            HStack(spacing: 8) {
                Image(systemName: "heart.circle.fill")
                    .foregroundStyle(.pink)
                Text(summary.mood.capitalized)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            // Themes
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(summary.themes, id: \.self) { theme in
                        Text(theme)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.purple.opacity(0.2))
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 16)
            }

            // Explanation
            Text(summary.explanation)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .background(.purple.opacity(0.05))
    }

    /// Shows partial content as it streams in from the AI.
    private func streamingExplanationSection(_ partial: LyricsSummary.PartiallyGenerated) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Mood (shows when available)
            HStack(spacing: 8) {
                Image(systemName: "heart.circle.fill")
                    .foregroundStyle(.pink)
                if let mood = partial.mood {
                    Text(mood.capitalized)
                        .font(.subheadline.weight(.medium))
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                        .frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            // Themes (shows as they arrive)
            if let themes = partial.themes, !themes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(themes, id: \.self) { theme in
                            Text(theme)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.purple.opacity(0.2))
                                .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }

            // Explanation (shows progressively)
            if let explanation = partial.explanation {
                Text(explanation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                        .frame(width: 10, height: 10)
                    Text("Analyzing...")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .background(.purple.opacity(0.05))
    }

    /// Shows error state for failed AI explanation.
    private func errorSection(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Retry") {
                self.explanationError = nil
                Task {
                    await self.explainLyrics()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(16)
        .background(.orange.opacity(0.05))
    }

    private var noLyricsView: some View {
        LyricsStateView(
            icon: "music.note",
            title: String(localized: "No Lyrics Available"),
            message: self.syncedLyricsService.errorMessage
                ?? String(localized: "There aren't any lyrics available for this song.")
        )
    }

    private var noTrackPlayingView: some View {
        LyricsStateView(
            icon: "play.circle",
            title: String(localized: "No Song Playing"),
            message: String(localized: "Play a song to view its lyrics here.", comment: "No song playing lyrics message")
        )
    }

    // MARK: - Lyrics Loading

    /// The search state lives in `SyncedLyricsService` (`LyricsSearchCoordinator`), so this surface and
    /// the other two ask the same question — has this entry been searched, with these words? — and get
    /// the same answer. The task is still this surface's: going away cancels this search and no one
    /// else's.
    private func startLyricsLoad(for videoId: String?, forceRefresh: Bool = false) {
        guard let task = self.syncedLyricsService.search.searchTask(
            for: videoId,
            player: self.playerService,
            forceRefresh: forceRefresh
        ) else {
            // Nothing to search: drop the task still waiting for the previous track.
            if videoId == nil {
                self.loadTask?.cancel()
                self.loadTask = nil
            }
            return
        }
        self.loadTask?.cancel()
        self.loadTask = task
    }

    private func retryLyricsLoadIfMetadataImproved() {
        guard let task = self.syncedLyricsService.search.retryTaskIfMetadataImproved(
            player: self.playerService
        ) else { return }
        self.loadTask?.cancel()
        self.loadTask = task
    }

    private func loadLyricsWhenReady(for videoId: String) async {
        await self.syncedLyricsService.search.loadWhenReady(for: videoId, player: self.playerService)
    }

    private func refreshLyrics() async {
        guard let videoId = self.playerService.currentTrack?.videoId else { return }

        self.lyricsSummary = nil
        self.partialSummary = nil
        self.showExplanation = false
        self.explanationError = nil

        await self.syncedLyricsService.search.refresh(player: self.playerService)
    }

    private func explainLyrics() async {
        guard self.syncedLyricsService.currentLyrics.isAvailable,
              let track = playerService.currentTrack
        else { return }

        self.isExplaining = true
        self.explanationError = nil
        self.partialSummary = nil
        self.logger.info("Explaining lyrics for: \(track.title)")

        let instructions = """
        You are a music critic and lyricist. Analyze song lyrics and provide insights about
        their meaning, themes, and emotional content. Be insightful but accessible.
        Don't be overly academic or pretentious.
        """

        guard let session = FoundationModelsService.shared.createAnalysisSession(instructions: instructions) else {
            self.logger.warning("Apple Intelligence not available for lyrics explanation")
            self.explanationError = "Apple Intelligence is not available"
            self.isExplaining = false
            return
        }

        let textToExplain: String
        switch self.syncedLyricsService.currentLyrics {
        case let .synced(synced):
            textToExplain = synced.lines.map(\.text).joined(separator: "\n")
        case let .plain(plain):
            textToExplain = plain.text
        case .unavailable:
            return
        }

        let prompt = """
        Analyze these lyrics for "\(track.title)" by \(track.artistsDisplay):

        \(textToExplain)

        Identify the key themes, overall mood, and explain what the song is about.
        """

        do {
            // Use streaming for progressive UI updates
            let stream = session.streamResponse(
                to: prompt,
                generating: LyricsSummary.self
            )

            for try await snapshot in stream {
                // Extract partial content from snapshot for streaming UI updates
                self.partialSummary = snapshot.content
            }

            // Stream complete - convert final partial to complete summary
            if let final = self.partialSummary,
               let mood = final.mood,
               let themes = final.themes,
               let explanation = final.explanation
            {
                self.lyricsSummary = LyricsSummary(
                    themes: themes,
                    mood: mood,
                    explanation: explanation
                )
                self.showExplanation = true
                self.logger.info("Generated lyrics explanation: mood=\(mood), themes=\(themes.joined(separator: ", "))")
            }
        } catch {
            if let message = AIErrorHandler.handleAndMessage(error, context: "lyrics explanation") {
                self.explanationError = message
            }
        }

        self.partialSummary = nil
        self.isExplaining = false
    }
}

#Preview {
    let authService = AuthService()
    let client = YTMusicClient(authService: authService, webKitManager: .shared)
    LyricsView(client: client)
        .environment(PlayerService())
        .frame(height: 600)
}
