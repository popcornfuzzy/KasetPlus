import AppKit
import Observation
import SwiftUI

// MARK: - NowPlayingSidebarLayout

/// Shared geometry of the Now Playing sidebar, so its root view and its sections cannot drift apart.
enum NowPlayingSidebarLayout {
    /// Horizontal inset of everything except the artwork, which is edge to edge.
    static let padding: CGFloat = 14

    /// Horizontal inset of the column's lyric page, a little tighter than `padding`.
    ///
    /// The page *is* the lyric sheet, so every point taken off its sides is a point of line before it
    /// wraps — and while the page is open the column is the only thing on screen. Tighter than the
    /// overview, roomier than the sheet's own 16 on both sides of a 14pt page (which is what it used to
    /// be, at 30pt a side).
    static let lyricsPagePadding: CGFloat = 18

    /// Size of a lyric line on the column's lyric page: the sheet's own 16, a step up for a page the
    /// reader has opened on purpose.
    static let lyricsPageLineFontSize: CGFloat = 18

    /// How tall the artwork may be. It is a square until a short window makes it shrink.
    static let artworkMinHeight: CGFloat = 150
    static let artworkMaxHeight: CGFloat = 520
    static let artworkMaxDimension: CGFloat = 520

    /// Height of the three-line lyric window in the sidebar's preview.
    static let lyricsPreviewHeight: CGFloat = 116

    /// Height of the podcast transcript window once its card is opened.
    ///
    /// Taller than the lyric preview because a transcript paragraph is read, not glanced at — and
    /// still a window, so the column's overview keeps its shape around it.
    static let transcriptPanelHeight: CGFloat = 280

    /// Side of the small artwork on the up-next row.
    static let rowArtworkSide: CGFloat = 40

    /// What the content below the artwork needs at rest — title block, both section headers, the lyric
    /// preview, the up-next row and the spacing between them — so the artwork can take what is left of
    /// the column and the rest scrolls rather than overflowing it.
    static let reservedHeight: CGFloat = 316

    /// How far above the first row the rows' wash fades in, so the cover's own bottom fade continues into
    /// the rows instead of being cut by a straight edge as they travel over it
    /// (`NowPlayingSidebarView.rowsBackdrop`).
    static let rowsBackdropFeather: CGFloat = 64

    /// Rounding of the cards that open into a page (`NowPlayingSidebarCard`) — and so of the window
    /// those pages grow out of, which starts as the card's own shape.
    static let cardCornerRadius: CGFloat = 16

    /// Softens the top and bottom of the three-line lyric window, so the rows that run past it fade
    /// instead of being cut through the middle of their glyphs.
    static let lyricsPreviewFadeMask = LinearGradient(
        stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.14),
            .init(color: .black, location: 0.86),
            .init(color: .clear, location: 1),
        ],
        startPoint: .top,
        endPoint: .bottom
    )
}

// MARK: - NowPlayingSidebarColumnGeometry

/// The width arithmetic of the resizable Now Playing column.
///
/// Pulled out of the view as a plain value so the invariants that stop the main content being cropped —
/// the column is never wider than the window can give it, and never narrower than its floor — can be
/// reasoned about and tested without a window on screen.
struct NowPlayingSidebarColumnGeometry {
    /// Width actually offered to the detail area. `MainWindow` measures it rather than guessing.
    var availableWidth: CGFloat
    /// Minimum width the detail area keeps; the column may not eat into it.
    var detailMinWidth: CGFloat
    /// Width reserved for the drag handle between the content and the column.
    var handleWidth: CGFloat
    var minWidth: CGFloat
    var maxWidth: CGFloat
    /// Absolute floor for when even `minWidth` cannot fit the window. Below this the content wins, so
    /// the window stays usable on a small display.
    var floorWidth: CGFloat

    /// The widest the column may be without squeezing the detail area below `detailMinWidth`.
    ///
    /// A plain `HStack` resolves an over-tight fit by letting the *fixed* child win and the flexible one
    /// overflow underneath it — which is exactly the detail view vanishing behind the column. Capping
    /// the column at the space that actually exists means the stack always fits, so nothing is ever
    /// covered, however far the divider is dragged.
    var ceiling: CGFloat {
        guard self.availableWidth > 0, self.availableWidth.isFinite else { return self.maxWidth }
        return max(
            self.floorWidth,
            self.availableWidth - self.detailMinWidth - self.handleWidth
        )
    }

    /// The width the column occupies for a desired width: clamped to its own bounds, then to the space.
    func effective(desired: CGFloat) -> CGFloat {
        // A `NaN` (a corrupt stored width, say) must not propagate through `min`/`max` and wedge the
        // column; infinities clamp naturally to the column's own bounds.
        let bounded = desired.isNaN ? self.minWidth : desired
        let clamped = min(max(bounded, self.minWidth), self.maxWidth)
        return min(clamped, self.ceiling)
    }
}

// MARK: - NowPlayingSidebarBackground

/// The sidebar's own background: the cover art itself, blurred into a wash of its colors, filling the
/// whole column.
///
/// It is a blur of the artwork rather than a palette extracted from it. A palette reduces a cover to
/// one flat color; a heavy blur keeps the image's *structure* — light where it is light, warm where it
/// is warm — so the column reads as one continuous surface made of the album rather than a picture
/// sitting on a tinted panel. The hero artwork at the top then dissolves into this same wash (see
/// `NowPlayingSidebarArtwork`), so there is no seam between the real cover and its color.
@available(macOS 26.0, *)
struct NowPlayingSidebarBackground: View {
    let artworkURL: URL?
    /// Identity of the artwork (the track's id), so a re-reported URL for the same cover — YouTube
    /// rotates size and signature tokens — does not re-decode the blur source.
    let identity: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: NSImage?
    /// Identity of the image on screen, so a new cover crossfades in over the old one.
    @State private var artworkIdentity: String?

    init(artworkURL: URL?, identity: String?) {
        self.artworkURL = artworkURL
        self.identity = identity
        // Paint the cover we already have in memory on the first frame. A wash created fresh — the
        // rows' backdrop when the overview comes back from a page — otherwise started with no image
        // and showed the dark window color until the async load finished, which read as a black flash
        // before the right cover faded in.
        if let artworkURL, let cached = ImageCache.shared.cachedImage(for: artworkURL) {
            _artwork = State(initialValue: cached)
            _artworkIdentity = State(initialValue: identity ?? artworkURL.absoluteString)
        }
    }

    var body: some View {
        // The plain color is what sizes the wash. The artwork is an *overlay* on it, never a stack
        // sibling: a `.resizable()` image with `aspectRatio(contentMode: .fill)` inside a stack sizes
        // itself from the proposal rather than from the available width — it became a square of the
        // column's height (758×758 for a 300pt column) and spilled the whole wash far outside the
        // column, which read as a huge empty band beside the content.
        Color(nsColor: .windowBackgroundColor)
            .overlay {
                ZStack {
                    if let artwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .blur(radius: 42)
                            // Flipped vertically (and zoomed past the blur's soft edges, so the wash
                            // reaches every corner instead of fading out into the window background at
                            // the sides). The hero artwork dissolves downward, so the wash's *top* edge
                            // continues the cover's bottom edge rather than repeating its top: the
                            // picture and its color meet along the same seam.
                            .scaleEffect(x: 1.3, y: -1.3)
                            .opacity(self.colorScheme == .dark ? 0.9 : 0.6)
                            // A new cover is a new view, so the old and the new crossfade instead of
                            // the blur popping when the async load finishes.
                            .id(self.artworkIdentity)
                            .transition(.opacity)
                    }
                }
            }
            // A scrim over the wash, so the title, the lyric window and the queue stay legible
            // whatever the cover looks like — a bright cover must not wash the text out.
            .overlay { self.scrim }
            .clipped()
            // The wash is pure decoration, so it must never take a click. It bleeds up behind the
            // toolbar (see the caller), which is exactly where the content's own toolbar controls —
            // the playlist search field, sort, refresh — sit on top of the column's x-range. A
            // `Color` is hit-testable by SwiftUI, so without this the wash silently swallowed every
            // click and scroll that landed on those controls: the visual artifact was gone but the
            // invisible layer stayed.
            .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.3), value: self.colorScheme)
        .task(id: self.identity ?? self.artworkURL?.absoluteString) {
            await self.loadArtwork()
        }
    }

    private var scrim: some View {
        Group {
            if self.colorScheme == .dark {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.04), location: 0),
                        .init(color: .black.opacity(0.30), location: 0.42),
                        .init(color: .black.opacity(0.68), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.04), location: 0),
                        .init(color: .white.opacity(0.42), location: 0.45),
                        .init(color: .white.opacity(0.72), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private func loadArtwork() async {
        let identity = self.identity ?? self.artworkURL?.absoluteString
        guard let url = self.artworkURL else {
            self.setArtwork(nil, identity: nil)
            return
        }

        // A blur needs real pixels: at a tiny size the wash is a flat smear with no structure left.
        // 400pt is still a cheap decode, and it is cached against the same cover the hero shows.
        guard let image = await ImageCache.shared.image(
            for: url,
            targetSize: CGSize(width: 400, height: 400)
        ) else { return }
        guard !Task.isCancelled else { return }

        self.setArtwork(image, identity: identity)
    }

    /// Swaps the wash's artwork in one animated step: the old cover fades out while the new one fades
    /// in, so a track change never shows the blur pop. The swap is animated here rather than through
    /// `.animation(value: identity)` because the image arrives after the async load, in its own
    /// transaction.
    private func setArtwork(_ image: NSImage?, identity: String?) {
        if self.reduceMotion {
            self.artwork = image
            self.artworkIdentity = identity
        } else {
            withAnimation(AppAnimation.ambient) {
                self.artwork = image
                self.artworkIdentity = identity
            }
        }
    }
}

// MARK: - NowPlayingSidebarCard

/// The translucent card the sidebar's previews sit in.
///
/// Glass, not a solid panel: the blurred artwork behind it shows through, so a preview still reads
/// as part of the sidebar rather than a card floating on top of it.
@available(macOS 26.0, *)
struct NowPlayingSidebarCard<Content: View>: View {
    var cornerRadius: CGFloat = NowPlayingSidebarLayout.cardCornerRadius
    /// Opens what the card previews. Set on the whole card, not just its header and content, so the
    /// empty space inside its edges is the same target as the text is.
    var onTap: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        let card = self.content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: self.cornerRadius))
            // The shape is taken after the padding, so the rect is the glass card's bounds rather than
            // the content's ink.
            .contentShape(.rect(cornerRadius: self.cornerRadius))

        if let onTap {
            // Simultaneous, so a row, a scroll view or a button the content draws keeps its own click
            // instead of losing it to the card — and the card still hears the ones they leave alone.
            card.simultaneousGesture(TapGesture().onEnded(onTap))
        } else {
            card
        }
    }
}

// MARK: - NowPlayingSidebarArtwork

/// The cover art at the top of the sidebar: edge to edge across the whole column, with the track's
/// animated canvas crossfading over it once the video is really drawing.
///
/// The canvas is the same `CanvasVideoView` the fullscreen player uses, with the same readiness rule —
/// the fade waits for the first *rendered* frame, never for "the item is ready", which a streaming
/// canvas reports seconds before there is a picture.
///
/// The cover is the column's backdrop now: the rows scroll over it, and a scroll view in front of it takes
/// every click in its bounds (measured), so the cover's own click-to-flip switch is not drawn here. It
/// lives with the media's other controls, in front of the scroll view (`NowPlayingSidebarMediaControls`).
@available(macOS 26.0, *)
struct NowPlayingSidebarArtwork: View {
    let track: Song?
    /// Canvas resolved for the current track, or `nil` when there is nothing to look up.
    let canvasURL: URL?
    /// Whether the animated canvas is drawn over the still artwork, or the reader switched it off by
    /// clicking the cover (the fullscreen player shares that choice).
    var showsCanvas: Bool = true
    let height: CGFloat
    let reduceMotion: Bool

    @State private var canvasReady = false
    @State private var canvasFailed = false

    var body: some View {
        self.media
        .frame(maxWidth: .infinity)
        .frame(height: self.height)
        .clipped()
        .onChange(of: self.canvasURL) { _, _ in
            // A new track's canvas reports readiness again; a canvas that failed is retried.
            self.canvasReady = false
            self.canvasFailed = false
        }
        .onChange(of: self.showsCanvas) { _, _ in
            // The player was torn down while the still artwork was on screen, so the canvas that
            // comes back has to prove it is drawing again before it crossfades in.
            self.canvasReady = false
        }
    }

    /// The cover, with the canvas over it once the first frame really renders.
    private var media: some View {
        ZStack {
            self.artwork

            if let canvasURL = self.canvasURL, self.showsCanvas, !self.canvasFailed {
                CanvasVideoView(
                    url: canvasURL,
                    onReadyToPlay: { self.canvasReady = true },
                    onFailure: {
                        // Keep the still artwork and unmount the failed player so it is not retried
                        // on every render.
                        self.canvasReady = false
                        self.canvasFailed = true
                    }
                )
                .opacity(self.canvasReady ? 1 : 0)
                .animation(self.reduceMotion ? nil : .easeInOut(duration: 0.6), value: self.canvasReady)
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: self.height)
        .clipped()
        // The cover dissolves into the blurred wash below it rather than stopping at a hard edge, so
        // the real artwork and its color are one surface.
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.72),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(self.accessibilityArtworkLabel)
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.artwork)
        // Decorative: the cover art accepts no interaction, so it must not stand between a click and
        // whatever is beneath it. The column reaches to the window's top edge, so without this the
        // artwork's frame is another invisible hit target over the toolbar.
        .allowsHitTesting(false)
    }

    /// The cover, drawn as an **overlay** on a flexible color rather than as a stack sibling.
    ///
    /// A `.resizable()` image with `aspectRatio(contentMode: .fill)` in a stack reports its *filled*
    /// width as the smallest the slot may be: a 16:9 cover in the column's 300pt-tall artwork slot
    /// measured 534pt wide, and the column took that — the media, the title block and both cards were laid
    /// out 534 wide in a 300pt column and drawn past the window's right edge ("the whole sidebar goes past
    /// the right edge with everything with it"). An overlay is offered the slot's size and cannot give one
    /// back, so the cover can no longer widen the column — the same rule the wash behind the artwork
    /// follows (`NowPlayingSidebarBackground`).
    private var artwork: some View {
        Color.clear
            .overlay {
                CachedAsyncImage(
                    url: self.track?.thumbnailURL?.highQualityThumbnailURL,
                    fallbackURL: self.track?.thumbnailURL,
                    identity: self.track?.videoId,
                    targetSize: CGSize(
                        width: NowPlayingSidebarLayout.artworkMaxDimension,
                        height: NowPlayingSidebarLayout.artworkMaxDimension
                    )
                ) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    ZStack {
                        Rectangle().fill(.quaternary)
                        CassetteIcon(size: 76).foregroundStyle(.secondary)
                    }
                }
            }
            .clipped()
    }

    private var accessibilityArtworkLabel: String {
        guard let track = self.track else { return String(localized: "No Song Playing") }
        return String(localized: "Artwork for \(track.title)")
    }
}

// MARK: - NowPlayingSidebarScrollState

/// How far the overview's rows have scrolled.
///
/// The media is the column's backdrop, but its controls have to be drawn *in front of* the scroll view — a
/// scroll view takes every click in its bounds, the transparent band the cover shows through included
/// (measured: a card behind one never hears the press). They must not sit over the rows either, so the
/// scroll's own offset is published here and the small view that reads it trims its height as the rows
/// pass. Nothing else in the column reads it, so a scroll re-renders the controls and nothing else.
@available(macOS 26.0, *)
@MainActor
@Observable
final class NowPlayingSidebarScrollState {
    /// Points the rows have travelled up from the top of the scroll view. Negative while bouncing at the
    /// top; the reader clamps it.
    var offset: CGFloat = 0
}

// MARK: - NowPlayingSidebarMediaControls

/// The fixed media's own controls, drawn in front of the rows that scroll over it.
///
/// The cover is a switch (a click flips between the still artwork and the track's canvas) and the media
/// carries the video toggle. Both belong to the media, which now sits *behind* the scrolling rows — and a
/// scroll view over the media hears every click in its bounds, so neither could be drawn down there. They
/// are drawn here instead, above the scroll view, and only over the part of the media the rows have not
/// reached: the moment the rows cover a control, that control is not in the way of their clicks.
@available(macOS 26.0, *)
struct NowPlayingSidebarMediaControls: View {
    /// Height of the media these controls belong to: the video when one is showing, the cover otherwise.
    let mediaHeight: CGFloat
    /// AppKit's toolbar band: the cover runs behind it, so the invisible switch starts below it rather
    /// than taking the toolbar's own clicks.
    let topInset: CGFloat
    /// How far the rows have scrolled over the media.
    let scroll: NowPlayingSidebarScrollState
    /// Whether a canvas is on hand to flip to. A canvas that failed to load is retried for the next track;
    /// flipping visibility for it here does nothing visible, which is the price of the switch outliving it.
    let canToggleCanvas: Bool
    let showsCanvas: Bool
    let onToggleCanvas: () -> Void
    /// Whether the video toggle exists at all: a track without a video is artwork, full stop.
    let showsVideoToggle: Bool
    let isVideoShowing: Bool
    let onToggleVideo: () -> Void

    var body: some View {
        // Only the part of the media the rows have not reached: everything below is theirs.
        let visibleHeight = max(0, self.mediaHeight - max(0, self.scroll.offset))

        ZStack(alignment: .bottomLeading) {
            if self.canToggleCanvas, visibleHeight > self.topInset {
                Button(action: self.onToggleCanvas) {
                    Color.clear.contentShape(.rect)
                }
                .buttonStyle(.plain)
                // Below the toolbar band, not over it.
                .padding(.top, self.topInset)
                .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.canvasToggle)
                .accessibilityLabel(self.canvasSwitchLabel)
                .help(self.canvasSwitchHelp)
            }

            // The toggle sits on the media's bottom edge, so it is only in front of the rows while nothing
            // has reached that edge; once it has, the button belongs to the rows' surface, not to theirs.
            if self.showsVideoToggle, visibleHeight >= self.mediaHeight - 1 {
                NowPlayingSidebarVideoToggle(isVideoShowing: self.isVideoShowing, action: self.onToggleVideo)
                    .padding(.bottom, 10)
                    .padding(.leading, 8)
            }
        }
        // Full width, exactly the visible height, and the controls on the media's own bottom-leading
        // corner. The order matters: a height frame around the content first, then a full-width frame
        // aligned to the top, shrank this container to the button's own width and centred it — the
        // toggle floated at the top of the column, in the middle, instead of on the media's corner.
        .frame(maxWidth: .infinity, alignment: .bottomLeading)
        .frame(height: visibleHeight, alignment: .bottomLeading)
    }

    private var canvasSwitchLabel: String {
        self.showsCanvas
            ? String(localized: "Show Still Artwork")
            : String(localized: "Show Animated Canvas")
    }

    private var canvasSwitchHelp: String {
        self.showsCanvas
            ? String(localized: "Show the still artwork")
            : String(localized: "Play the animated canvas")
    }
}

// MARK: - NowPlayingSidebarVideoToggle

/// The media's video/artwork flip: a glass capsule on the media's bottom-leading corner.
///
/// It is drawn with the media's other controls, in front of the rows (`NowPlayingSidebarMediaControls`),
/// because that is the only place a click on it can be heard. The bottom-*trailing* corner was never an
/// option: it sits in the toolbar band the media runs behind, where the window's own trailing toolbar
/// items would cover it.
@available(macOS 26.0, *)
private struct NowPlayingSidebarVideoToggle: View {
    let isVideoShowing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            // To video: icon + "Video" text; back to artwork: icon only.
            Group {
                if self.isVideoShowing {
                    Image(systemName: "photo.fill")
                        .frame(width: 30, height: 30)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "video.fill")
                        Text(String(localized: "Video"))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white.opacity(0.95))
            // The whole capsule is the button: without an explicit content shape only the glyphs
            // themselves hit-test and the capsule edges are dead.
            .contentShape(.capsule)
            .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.videoToggle)
        .accessibilityLabel(
            self.isVideoShowing
                ? String(localized: "Show Artwork")
                : String(localized: "Show Video")
        )
        .help(
            self.isVideoShowing
                ? String(localized: "Show the artwork instead of the video")
                : String(localized: "Watch the music video")
        )
    }
}

// MARK: - NowPlayingSidebarVideo


/// The music video / video podcast in the right sidebar, shown in place of the artwork.
///
/// The same singleton WebView the hidden audio layer uses is re-parented here, with the
/// video-focused presentation (`isExpanded: true, prefersVideo: true`) that extracts the
/// `<video>` element into the page's container. Its height follows the observed video aspect
/// ratio (clamped to ``NowPlayingSidebarLayout``'s sane range), so the column grows and
/// shrinks with the content instead of letterboxing it into a fixed frame.
@available(macOS 26.0, *)
struct NowPlayingSidebarVideo: View {
    let videoId: String
    let height: CGFloat
    /// Whether the video is the one on screen. The surface stays mounted while the artwork is shown
    /// (the host must not change), but it must not ask the page for its Video tab then: the page was
    /// loaded as the song on purpose, and a tab click would move it back to the video behind the app.
    let prefersVideo: Bool
    /// Whether the surface is the video's own shape (so the picture fills it) or one the column
    /// imposed (so the whole picture is letterboxed inside it).
    var fillsSurface: Bool = false

    var body: some View {
        PersistentPlayerView(
            videoId: self.videoId,
            isExpanded: true,
            prefersVideo: self.prefersVideo,
            fillsSurface: self.fillsSurface
        )
        .frame(maxWidth: .infinity)
        .frame(height: self.height)
        .background(.black)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Music video"))
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.video)
    }
}

// MARK: - NowPlayingSidebarUpNext

/// The next song in the queue: artwork, title, artist and length, or a short empty state. Plain
/// content on the sidebar's background — no card, like the lyric window above it.
struct NowPlayingSidebarUpNext: View {
    let song: Song?

    var body: some View {
        HStack(spacing: 10) {
            if let song {
                CachedAsyncImage(
                    url: song.thumbnailURL?.highQualityThumbnailURL,
                    fallbackURL: song.thumbnailURL,
                    identity: song.videoId,
                    targetSize: CGSize(width: 84, height: 84)
                ) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(width: NowPlayingSidebarLayout.rowArtworkSide, height: NowPlayingSidebarLayout.rowArtworkSide)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(song.artistsDisplay.isEmpty ? String(localized: "Unknown Artist") : song.artistsDisplay)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // The text column takes the leftover width (minWidth 0 lets it shrink
                // under a long title); without this the title's ideal width pushes the
                // row past the column edge and the sidebar reads as cropped.
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)

                Spacer(minLength: 0)

                Text(song.durationDisplay)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            } else {
                Text(String(localized: "Nothing queued"))
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - NowPlayingSidebarQueuePage

/// The sidebar's queue page: the classic queue with the panel's own chrome turned off, filling the column
/// it is inside (`QueueSidePanelView`).
///
/// It is the one page the column does **not** inset with `NowPlayingSidebarLayout.padding`, and that is the
/// point: a queue row is its own band — the playing row's tint, and the row's own hover — so an inset around
/// the list draws a grey gutter beside a coloured band instead of giving the rows breathing room. What the
/// rows need is the cell's own insets (`QueueTableCellView`), which is what keeps the artwork and the
/// trailing controls off the column's edge.
///
/// No width is handed to the queue: a scalar width here could only ever be the column's width in a
/// *previous* layout pass, which is what left the rows and their trailing controls a frame behind the
/// column edge during a divider drag. Filling the width it is inside has no such copy to be stale, and the
/// table sizes its column to that width in its own layout pass.
///
/// Internal rather than private so the width it gives its table can be measured offscreen
/// (`NowPlayingSidebarQueuePageTests`).
@available(macOS 26.0, *)
struct NowPlayingSidebarQueuePage: View {
    /// Opens a page a queue row's menu names — see `QueueSidePanelView.onOpen`.
    var onOpen: (DetailNavigationRoute) -> Void = { _ in }

    var body: some View {
        QueueSidePanelView(
            width: nil,
            showsHeader: false,
            usesMaterialBackground: false,
            onOpen: self.onOpen
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.queuePage)
    }
}

// MARK: - NowPlayingSidebarSectionHeader

/// A card's label row: the section's icon and name, the count it carries at rest, and the chevron that
/// says the card opens.
///
/// Shared by the column's cards so every one of them states itself the same way — the lyric window's
/// "Lyrics", the queue's "Up Next" and the comments card under it. The *content* of a card is what
/// opens on a click, so this stays the quiet part of the row.
@available(macOS 26.0, *)
struct NowPlayingSidebarSectionHeader: View {
    let title: String
    let systemImage: String
    var trailing: String?
    let expandLabel: String
    var chevron: String = "chevron.right"
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            HStack(spacing: 6) {
                Image(systemName: self.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(self.title)
                    .font(.system(size: 11, weight: .semibold))
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                Image(systemName: self.chevron)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(self.expandLabel)
        .accessibilityIdentifier(self.identifier)
        .accessibilityHint(self.expandLabel)
    }
}
