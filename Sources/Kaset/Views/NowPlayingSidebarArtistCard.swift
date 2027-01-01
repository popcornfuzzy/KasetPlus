import SwiftUI

// MARK: - NowPlayingSidebarArtistCard

/// The "About the artist" card in the sidebar overview: the lead artist's picture, name,
/// subscriber count and Subscribe control, opening the artist's page.
///
/// The facts come from the artist's browse page (`getArtist`), not from the track row: the row
/// carries only an id, a name and sometimes a thumbnail. The fetch follows the artist id, so a
/// run of songs by one artist costs one request.
@available(macOS 26.0, *)
struct NowPlayingSidebarArtistCard: View {
    let artist: Artist
    let client: (any YTMusicClientProtocol)?
    let libraryViewModel: LibraryViewModel?
    let initialDetail: ArtistDetail?
    let onToggleSubscription: (() async throws -> Void)?
    let onOpen: (DetailNavigationRoute) -> Void

    @State private var detail: ArtistDetail?
    @State private var isSubscribing = false
    @State private var subscriptionOverride: Bool?
    @State private var subscribeScale: CGFloat = 1

    init(
        artist: Artist,
        client: (any YTMusicClientProtocol)?,
        libraryViewModel: LibraryViewModel? = nil,
        initialDetail: ArtistDetail? = nil,
        onToggleSubscription: (() async throws -> Void)? = nil,
        onOpen: @escaping (DetailNavigationRoute) -> Void = { _ in }
    ) {
        self.artist = artist
        self.client = client
        self.libraryViewModel = libraryViewModel
        self.initialDetail = initialDetail
        self.onToggleSubscription = onToggleSubscription
        self.onOpen = onOpen
        _detail = State(initialValue: initialDetail)
    }

    /// Whether the button shows Subscribed, including an instant optimistic toggle before the server answers.
    private var isSubscribed: Bool {
        self.subscriptionOverride ?? self.detail?.isSubscribed ?? false
    }

    /// Width of the thin glass border around the card.
    private static let glassBorderWidth: CGFloat = 4
    /// Height of the bottom transition where the sharp photo fades into the glass behind the text.
    private static let bottomTransitionHeight: CGFloat = 78

    var body: some View {
        let name = self.detail?.name ?? self.artist.name

        ZStack(alignment: .topLeading) {
            // One loader for both photo layers: the background and the sharp inset copy share the
            // same loaded image, so a song change does not fetch or decode it twice.
            Color.clear
                .overlay {
                    CachedAsyncImage(
                        url: self.imageURL,
                        identity: self.artist.id,
                        targetSize: CGSize(width: 640, height: 360)
                    ) { image in
                        self.photoLayers(name: name) {
                            self.filledPhoto(image)
                        }
                    } placeholder: {
                        self.photoLayers(name: name) {
                            SkeletonView.rectangle(cornerRadius: 0)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    // A fresh view when the resolved URL arrives, so a row with no thumbnail yet seeds
                    // from the image cache instead of keeping the placeholder it started with.
                    .id(self.imageURL?.absoluteString ?? "no-image")
                }
                .clipped()
                .contentShape(.rect)

            VStack(alignment: .leading, spacing: 0) {
                NowPlayingSidebarSectionHeader(
                    title: String(localized: "About the artist"),
                    expandLabel: String(localized: "Open the artist"),
                    identifier: AccessibilityID.NowPlayingSidebar.artistSection,
                    action: self.openArtist
                )
                // Light secondary tones on the dark photo, without changing the button's appearance.
                .environment(\.colorScheme, .dark)

                Spacer(minLength: 0)

                HStack(alignment: .bottom, spacing: 8) {
                    Button(action: self.openArtist) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let note = self.subscriberNote {
                                Text(note)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Open the artist"))
                    .accessibilityLabel(String(localized: "About \(name)"))
                    .accessibilityHint(String(localized: "Open the artist"))

                    if let channelId = self.channelId {
                        self.subscribeButton(channelId: channelId, name: name)
                    }
                }
            }
            .padding(NowPlayingSidebarLayout.padding)
        }
        .frame(height: NowPlayingSidebarLayout.artistCardHeight)
        .clipShape(.rect(cornerRadius: NowPlayingSidebarLayout.cardCornerRadius))
        .task(id: self.artist.id) {
            await self.loadDetail()
        }
    }

    /// The channel the Subscribe control acts on: the page's own when it has answered, otherwise
    /// the one the track's artist id already carries (`MPLAUC…` drops its library prefix).
    private var channelId: String? {
        self.detail?.channelId ?? self.artist.publicChannelId
    }

    /// The subscriber line under the name, or `nil` until the page has answered.
    private var subscriberNote: String? {
        Self.subscriberText(self.detail?.subscriberCount)
    }

    /// The subscriber count as a complete phrase. The page usually returns the phrase already
    /// ("1.5M subscribers"), but a short count ("9.41K") has no noun of its own.
    static func subscriberText(_ raw: String?) -> String? {
        guard let count = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !count.isEmpty else {
            return nil
        }
        if count.localizedCaseInsensitiveContains("subscriber") {
            return count
        }
        return String(format: String(localized: "%@ subscribers"), count)
    }

    // MARK: - Image

    /// The resolved photo URL: the artist page's once it has answered, otherwise the row's own.
    private var imageURL: URL? {
        self.detail?.thumbnailURL?.squareArtistAvatarURL
            ?? self.detail?.thumbnailURL?.highQualityThumbnailURL
            ?? self.artist.thumbnailURL
    }

    /// The artist's photo, full-bleed and aligned to the top of the card.
    private func filledPhoto(_ image: Image) -> some View {
        GeometryReader { proxy in
            image.resizable()
                .aspectRatio(contentMode: .fill)
                .frame(
                    width: proxy.size.width,
                    height: proxy.size.height,
                    alignment: .top
                )
                .clipped()
        }
    }

    /// The card's photo background, glass layer and sharp inset copy, built from one photo view.
    /// The sharp copy is drawn twice from the same image so the glass sits between the two.
    @ViewBuilder
    private func photoLayers<Photo: View>(
        name: String,
        @ViewBuilder photo: () -> Photo
    ) -> some View {
        ZStack(alignment: .topLeading) {
            Button(action: self.openArtist) {
                photo()
            }
            .buttonStyle(.plain)
            .help(String(localized: "Open the artist"))
            .accessibilityLabel(String(localized: "Artist photo of \(name)"))
            .accessibilityHint(String(localized: "Open the artist"))

            // The other cards' glass over the whole card, so its blur and edge lighting stay available
            // behind the bottom transition and along the thin border.
            Color.clear
                .glassEffect(.regular, in: .rect(cornerRadius: NowPlayingSidebarLayout.cardCornerRadius))
                .allowsHitTesting(false)

            // A sharp copy of the photo on top, inset by the thin border and hidden by a soft fade at
            // the bottom: the top and sides stay a hard border, the bottom shows blurred glass.
            photo()
                .mask {
                    RoundedRectangle(
                        cornerRadius: max(
                            NowPlayingSidebarLayout.cardCornerRadius - Self.glassBorderWidth,
                            0
                        )
                    )
                    .fill(.black)
                    .padding(Self.glassBorderWidth)
                }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle().fill(.black)
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Self.bottomTransitionHeight)
                        .padding(.bottom, Self.glassBorderWidth)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Subscribe

    private func subscribeButton(channelId: String, name: String) -> some View {
        let isSubscribed = self.isSubscribed

        let button = Button {
            Task { await self.toggleSubscription(channelId: channelId) }
        } label: {
            Text(isSubscribed ? String(localized: "Subscribed") : String(localized: "Subscribe"))
                .font(.system(size: 12, weight: .semibold))
                .fixedSize()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .help(isSubscribed
            ? String(localized: "Unsubscribe from \(name)")
            : String(localized: "Subscribe to \(name)"))
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.artistSubscribeButton)

        return button
        .scaleEffect(self.subscribeScale)
        .animation(.easeInOut(duration: 0.18), value: isSubscribed)
        .sensoryFeedback(.selection, trigger: isSubscribed)
        .onChange(of: isSubscribed) { _, _ in
            self.playSubscribeBounce()
        }
    }

    /// A small bounce so the instant toggle feels like a like button.
    private func playSubscribeBounce() {
        guard !AccessibilityMotion.shared.reduceMotion else { return }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.55)) {
            self.subscribeScale = 1.07
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(110))
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                self.subscribeScale = 1
            }
        }
    }

    private func openArtist() {
        self.onOpen(.artist(self.detail?.artist ?? self.artist))
    }

    private func loadDetail() async {
        guard let client = self.client else { return }
        self.detail = nil
        do {
            let loaded = try await client.getArtist(id: self.artist.id)
            guard !Task.isCancelled else { return }
            self.detail = loaded
        } catch is CancellationError {
            return
        } catch {
            DiagnosticsLogger.api.debug("Sidebar artist card failed to load \(self.artist.id): \(error.localizedDescription)")
        }
    }

    private func toggleSubscription(channelId: String) async {
        guard !self.isSubscribing, self.client != nil || self.onToggleSubscription != nil else { return }
        let wasSubscribed = self.isSubscribed
        let target = !wasSubscribed

        // Optimistic: show the new state at once, like a like button.
        self.subscriptionOverride = target
        self.isSubscribing = true
        defer { self.isSubscribing = false }

        let artist = self.detail?.artist ?? self.artist

        do {
            if let client = self.client {
                if wasSubscribed {
                    try await SongActionsHelper.unsubscribeFromArtist(
                        artist,
                        channelId: channelId,
                        client: client,
                        libraryViewModel: self.libraryViewModel
                    )
                } else {
                    try await SongActionsHelper.subscribeToArtist(
                        artist,
                        channelId: channelId,
                        client: client,
                        libraryViewModel: self.libraryViewModel
                    )
                }
            } else if let onToggleSubscription = self.onToggleSubscription {
                try await onToggleSubscription()
            }
            self.detail?.isSubscribed = target
            self.subscriptionOverride = target
        } catch {
            // The server did not accept it: put the button back.
            self.detail?.isSubscribed = wasSubscribed
            self.subscriptionOverride = nil
            DiagnosticsLogger.api.error("Sidebar artist subscription failed: \(error.localizedDescription)")
            ToastCenter.shared.show(String(localized: "Couldn't update artist subscription"))
        }
    }
}
