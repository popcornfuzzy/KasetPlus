import AppKit
import SwiftUI

// MARK: - NowPlayingSidebarCommentsCard

/// The comments card under Up Next: how many there are, and the top of the conversation.
///
/// It previews nothing until the page has been opened once — reading a comment costs a request, and the
/// card must not start one for every track the queue plays. So until then it is its name and nothing
/// else: no filler sentence under a heading that already says what the card is. Once a page is on hand
/// it shows the count and the first comment's face, name and opening line, so the card says what is
/// inside it rather than only that it is there.
@available(macOS 26.0, *)
struct NowPlayingSidebarCommentsCard: View {
    /// The page's own wording for the total, or `nil` before a page has loaded.
    let countText: String?
    /// The first comment, once there is one to show.
    let preview: VideoComment?
    let action: () -> Void

    var body: some View {
        NowPlayingSidebarCard(onTap: self.action) {
            VStack(alignment: .leading, spacing: 8) {
                self.header

                if let preview {
                    self.previewRow(preview)
                }
            }
        }
    }

    /// The card's own label row: the bubble, "Comments" at the size its name deserves, and the count at
    /// the right once a page has spoken.
    ///
    /// Deliberately not `NowPlayingSidebarSectionHeader`. The other cards keep a quiet name beside a
    /// chevron because their content is always there to open; this card holds nothing until its page has
    /// been read, so its name carries it and is set as a title. The row is duplicated here on purpose: a
    /// shared style would have made the queue's and the lyric window's names as loud.
    private var header: some View {
        Button(action: self.action) {
            HStack(spacing: 7) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text(String(localized: "Comments"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 0)

                if let countText = self.countText {
                    Text(countText)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        // The bare number is the card's business, but spoken on its own it is a number
                        // about nothing.
                        .accessibilityLabel(String(localized: "\(countText) comments"))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Open the comments"))
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsSection)
        .accessibilityHint(String(localized: "Open the comments"))
    }

    /// The top comment as a quiet two-line excerpt: a face, the name it is from, and the start of what
    /// it says.
    private func previewRow(_ comment: VideoComment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            CommentAvatar(url: comment.avatarURL, side: 22, initials: comment.authorName)

            VStack(alignment: .leading, spacing: 1) {
                Text(comment.authorName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(self.previewText(for: comment))
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Top comment from \(comment.authorName)"))
    }

    /// The card's one-line excerpt: the words, or what the attachment is when there are none.
    private func previewText(for comment: VideoComment) -> String {
        if !comment.text.isEmpty { return comment.text }
        guard let attachment = comment.attachment else { return "" }
        return attachment.isGIF ? String(localized: "GIF") : String(localized: "Image attached to the comment")
    }
}

// MARK: - NowPlayingSidebarCommentsPage

/// The comments page: the conversation for the track that is playing, in the column it was opened in.
///
/// Its name and its back control are the window toolbar's, like the column's other pages, so the page
/// starts at the top of the column with the count and the order it is read in. The comment box stays
/// at the bottom.
@available(macOS 26.0, *)
struct NowPlayingSidebarCommentsPage: View {
    @Environment(CommentsService.self) private var commentsService
    /// The track the conversation belongs to. An episode's comments are its video's, exactly as a
    /// song's are its own video's.
    let videoId: String?

    var body: some View {
        VStack(spacing: 0) {
            if self.showsHeader {
                self.header
                Divider().opacity(0.25)
            }

            if let error = self.commentsService.errorMessage, !self.commentsService.comments.isEmpty {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .padding(.horizontal, NowPlayingSidebarLayout.padding)
                    .padding(.vertical, 4)
            }

            self.content

            if self.showsComposer {
                Divider().opacity(0.25)
                CommentComposerView(
                    placeholder: String(localized: "Add a comment…"),
                    submitTitle: String(localized: "Comment"),
                    errorMessage: self.commentsService.postingError,
                    isSubmitting: self.commentsService.isPosting,
                    onSubmit: { text in
                        await self.commentsService.postComment(text: text)
                    }
                )
                .id(self.videoId)
                .padding(.horizontal, NowPlayingSidebarLayout.padding)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: self.videoId) {
            guard let videoId = self.videoId else { return }
            await self.commentsService.loadIfNeeded(videoId: videoId)
        }
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsPage)
    }

    /// Whether the count and the sort control have anything to say.
    private var showsHeader: Bool {
        guard self.videoId != nil, !self.commentsService.commentsAreTurnedOff else { return false }
        guard self.commentsService.totalCount != nil
            || self.commentsService.availableSorts.count > 1
        else { return false }
        return true
    }

    /// Whether the page offers a box the viewer can write in.
    private var showsComposer: Bool {
        self.videoId != nil
            && !self.commentsService.commentsAreTurnedOff
            && self.commentsService.canPostComment
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            if let total = self.commentsService.totalCount {
                Text(String(localized: "\(total) comments"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if self.commentsService.availableSorts.count > 1 {
                self.sortPicker
            }
        }
        .padding(.horizontal, NowPlayingSidebarLayout.padding)
        .padding(.vertical, 8)
    }

    /// The offered orders as two small chips. The selected one is a tinted pill, the other plain text —
    /// the picker is a choice between two words, not a control that needs a border to be found.
    private var sortPicker: some View {
        HStack(spacing: 2) {
            ForEach(self.commentsService.availableSorts) { option in
                let isSelected = option == self.commentsService.sort
                Button {
                    HapticService.toggle()
                    Task { await self.commentsService.select(sort: option) }
                } label: {
                    Text(option.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .contentShape(.capsule)
                        .modifier(CommentSortChip(selected: isSelected))
                }
                .buttonStyle(.plain)
                .help(option == .top ? String(localized: "Show the top comments") : String(localized: "Show the newest comments"))
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if self.videoId == nil {
            LyricsStateView(
                icon: "play.circle",
                title: String(localized: "No Song Playing"),
                message: String(localized: "Play a song to read its comments.")
            )
        } else if self.commentsService.isLoading, self.commentsService.comments.isEmpty {
            LyricsStateView(
                icon: nil,
                title: String(localized: "Loading comments…"),
                message: nil,
                isLoading: true
            )
        } else if self.commentsService.commentsAreTurnedOff {
            LyricsStateView(
                icon: "bubble.left.and.bubble.right",
                title: String(localized: "Comments Are Turned Off"),
                message: String(localized: "The owner of this video turned comments off, so there is nothing to read here.")
            )
        } else if let error = self.commentsService.errorMessage, self.commentsService.comments.isEmpty {
            VStack(spacing: 10) {
                LyricsStateView(
                    icon: "exclamationmark.bubble",
                    title: String(localized: "Couldn't Load Comments"),
                    message: error
                )

                Button(String(localized: "Try Again")) {
                    guard let videoId = self.videoId else { return }
                    Task { await self.commentsService.load(videoId: videoId, forceRefresh: true) }
                }
                .controlSize(.small)
                .padding(.bottom, 24)
            }
        } else if self.commentsService.comments.isEmpty {
            LyricsStateView(
                icon: "bubble.left.and.bubble.right",
                title: String(localized: "No Comments Yet"),
                message: String(localized: "This track hasn't been talked about yet.")
            )
        } else {
            self.list
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(self.commentsService.comments.enumerated()), id: \.element.id) { index, comment in
                    if index > 0 {
                        Divider().opacity(0.18)
                    }

                    NowPlayingSidebarCommentRow(
                        comment: comment,
                        isLoadingReplies: self.commentsService.loadingReplyIds.contains(comment.id),
                        onShowReplies: {
                            Task { await self.commentsService.loadReplies(for: comment.id) }
                        }
                    )
                }

                if self.commentsService.canLoadMore {
                    self.loadMoreFooter
                }
            }
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
    }

    /// The end of the conversation: a spinner while the next page is in flight, and a quiet row that
    /// asks for it as it scrolls into view — the column is read by scrolling, so reaching the end is
    /// the request.
    private var loadMoreFooter: some View {
        HStack {
            Spacer()
            if self.commentsService.isLoadingMore {
                SidebarSpinner(side: 14)
            } else {
                Text(String(localized: "Loading more comments…"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.vertical, 14)
        .onAppear {
            Task { await self.commentsService.loadMore() }
        }
    }
}

// MARK: - CommentSortChip

/// The pill a selected sort wears, so the unselected one can be plain text.
///
/// A tint of the label colour rather than a glass surface: the page already sits on the column's glass
/// cards, and a second glass layer over them is a pane of glass on a pane of glass — the wash behind it
/// stops reading as the artwork.
private struct CommentSortChip: ViewModifier {
    let selected: Bool

    func body(content: Content) -> some View {
        if self.selected {
            content.background(.primary.opacity(0.12), in: .capsule)
        } else {
            content
        }
    }
}

// MARK: - NowPlayingSidebarCommentRow

/// One comment: the author's face and name, the age in the page's own words, the text, any image or
/// GIF, and the things that can be done with it.
///
/// Replies are part of the same row rather than a separate surface: a thread opened here grows where it
/// was read, indented behind a rule, so the conversation keeps its shape.
@available(macOS 26.0, *)
struct NowPlayingSidebarCommentRow: View {
    @Environment(CommentsService.self) private var commentsService
    let comment: VideoComment
    var isLoadingReplies = false
    var onShowReplies: (() -> Void)?

    /// Whether the replies on hand are on screen. A thread opens by its own button and closes by it.
    @State private var showsReplies = false
    /// Whether the reply box is open under this comment.
    @State private var isReplying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            self.body(for: self.comment, isReply: false)

            if self.isReplying {
                CommentComposerView(
                    placeholder: String(localized: "Add a reply…"),
                    submitTitle: String(localized: "Reply"),
                    errorMessage: self.commentsService.replyError,
                    isSubmitting: self.commentsService.replyingTo == self.comment.id,
                    onCancel: {
                        withAnimation(AppAnimation.standard) { self.isReplying = false }
                    },
                    onSubmit: { text in
                        let posted = await self.commentsService.reply(
                            to: self.comment.id,
                            text: text
                        )
                        if posted {
                            withAnimation(AppAnimation.standard) {
                                self.isReplying = false
                                self.showsReplies = true
                            }
                        }
                        return posted
                    }
                )
                .padding(.leading, 38)
                .padding(.top, 6)
            }

            if self.showsReplies, !self.comment.replies.isEmpty {
                self.replies
                    .padding(.leading, 38)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, NowPlayingSidebarLayout.padding)
        .padding(.vertical, 10)
    }

    // MARK: - A comment

    private func body(for comment: VideoComment, isReply: Bool) -> some View {
        HStack(alignment: .top, spacing: isReply ? 8 : 10) {
            CommentAvatar(
                url: comment.avatarURL,
                side: isReply ? 20 : 30,
                initials: comment.authorName
            )

            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(comment.authorName)
                            .font(.system(size: isReply ? 11 : 12, weight: .semibold))
                            .lineLimit(1)

                        if !comment.publishedTime.isEmpty {
                            Text(comment.publishedTime)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }

                    if !comment.text.isEmpty {
                        Text(comment.text)
                            .font(.system(size: isReply ? 12 : 13))
                            .lineSpacing(2)
                            .foregroundStyle(.primary.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(self.accessibilityLabel(for: comment))

                if let attachment = comment.attachment {
                    CommentAttachmentView(attachment: attachment)
                        .padding(.top, 2)
                }

                if !isReply {
                    self.actions(for: comment)
                        .padding(.top, 2)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The like, the reply and the replies: the things a comment can be asked for.
    private func actions(for comment: VideoComment) -> some View {
        HStack(spacing: 12) {
            if comment.actions.canLike {
                Button {
                    HapticService.toggle()
                    Task { await self.commentsService.toggleLike(commentId: comment.id) }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: comment.rating == .like ? "hand.thumbsup.fill" : "hand.thumbsup")
                        if let likes = comment.displayLikeCount, likes != "0", !likes.isEmpty {
                            Text(likes)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(comment.rating == .like ? .primary : .tertiary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(comment.rating == .like ? String(localized: "Unlike") : String(localized: "Like"))
                .accessibilityLabel(comment.rating == .like ? String(localized: "Unlike") : String(localized: "Like"))
                .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsLikeButton)
            } else if let likes = comment.likeCount, likes != "0", !likes.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "hand.thumbsup")
                    Text(likes)
                }
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .accessibilityLabel(String(localized: "\(likes) likes"))
            }

            if comment.actions.canReply {
                Button {
                    HapticService.toggle()
                    withAnimation(AppAnimation.standard) { self.isReplying.toggle() }
                } label: {
                    Text(String(localized: "Reply"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Reply to this comment"))
                .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsReplyButton)
            }

            if comment.hasReplies {
                Button {
                    HapticService.toggle()
                    if !self.showsReplies, self.comment.replies.isEmpty {
                        self.onShowReplies?()
                    }
                    withAnimation(AppAnimation.standard) {
                        self.showsReplies.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        if self.isLoadingReplies {
                            SidebarSpinner(side: 10)
                        } else {
                            Text(Self.repliesLabel(comment.replyCount))
                            Image(systemName: self.showsReplies ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(self.showsReplies
                    ? String(localized: "Hide the replies")
                    : String(localized: "Show the replies"))
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - Replies

    private var replies: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(self.comment.replies.enumerated()), id: \.element.id) { index, reply in
                if index > 0 {
                    Divider().opacity(0.14)
                }
                self.body(for: reply, isReply: true)
                    .padding(.vertical, 8)
            }

            if self.comment.hasUnloadedReplies, self.showsReplies {
                Button {
                    HapticService.toggle()
                    self.onShowReplies?()
                } label: {
                    HStack(spacing: 4) {
                        if self.isLoadingReplies {
                            SidebarSpinner(side: 10)
                        } else {
                            Text(String(localized: "Show more replies"))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.vertical, 8)
            }
        }
        .overlay(alignment: .leading) {
            // The rule the replies hang from: it says they belong to the comment above without a box.
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(.quaternary)
                .frame(width: 2)
                .padding(.leading, -12)
        }
    }

    private static func repliesLabel(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 reply")
            : String(localized: "\(count) replies")
    }

    private func accessibilityLabel(for comment: VideoComment) -> String {
        [comment.authorName, comment.publishedTime, comment.text]
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
    }
}

// MARK: - CommentComposerView

/// The box a comment or a reply is written in: the text and the icon button that posts it. The page
/// draws it at the bottom of the conversation; a row draws it under the comment it answers.
@available(macOS 26.0, *)
struct CommentComposerView: View {
    let placeholder: String
    let submitTitle: String
    var errorMessage: String?
    var isSubmitting = false
    var onCancel: (() -> Void)?
    let onSubmit: @MainActor (String) async -> Bool

    @State private var text = ""
    @FocusState private var isFocused: Bool

    /// The glass container's corner radius.
    private static let containerRadius = NowPlayingSidebarLayout.cardCornerRadius
    /// The gap between the glass edge and the send button, top and bottom.
    private static let sendButtonPadding: CGFloat = 8
    /// The send button follows the glass corner: the outer radius minus the padding.
    private static let sendButtonRadius = Self.containerRadius - Self.sendButtonPadding

    private var hasText: Bool {
        !self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSubmit: Bool {
        self.hasText && !self.isSubmitting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField(self.placeholder, text: self.$text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .focused(self.$isFocused)
                    .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsComposerField)

                if let onCancel {
                    Button(String(localized: "Cancel")) {
                        onCancel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                Button {
                    Task { @MainActor in
                        let submitted = await self.onSubmit(self.text)
                        if submitted {
                            self.text = ""
                            self.isFocused = false
                        }
                    }
                } label: {
                    Group {
                        if self.isSubmitting {
                            SidebarSpinner(side: 10)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .frame(width: 26, height: 26)
                    .foregroundStyle(self.hasText ? Color.white : Color.secondary)
                    .background(
                        self.hasText ? PackageResourceLookup.brandAccent : Color.primary.opacity(0.12),
                        in: .rect(cornerRadius: Self.sendButtonRadius)
                    )
                    .contentShape(.rect(cornerRadius: Self.sendButtonRadius))
                }
                .buttonStyle(.plain)
                .disabled(!self.canSubmit)
                .help(self.submitTitle)
                .accessibilityLabel(self.submitTitle)
                .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsComposerPost)
            }
            .padding(.leading, 12)
            .padding(.trailing, Self.sendButtonPadding)
            .padding(.vertical, Self.sendButtonPadding)
            .glassEffect(.regular, in: .rect(cornerRadius: Self.containerRadius))

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
            }
        }
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.commentsComposer)
    }
}

// MARK: - CommentAttachmentView

/// The image or GIF a comment carries, drawn under its text.
///
/// A GIF is drawn by `AnimatedImageView`, which decodes its frames and plays them; SwiftUI's
/// `Image` shows only the first frame. A still image goes through the app's cached loader.
@available(macOS 26.0, *)
struct CommentAttachmentView: View {
    let attachment: CommentAttachment

    var body: some View {
        Group {
            if self.attachment.isGIF {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    AnimatedImageView(url: self.attachment.url)
                }
            } else {
                CachedAsyncImage(
                    url: self.attachment.url,
                    identity: self.attachment.url.absoluteString,
                    targetSize: CGSize(width: 480, height: 270)
                ) { image in
                    image.resizable().aspectRatio(contentMode: .fit)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                }
            }
        }
        .aspectRatio(self.attachment.aspectRatio, contentMode: .fit)
        .frame(maxWidth: 320, maxHeight: 220)
        .clipShape(.rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
        .accessibilityLabel(
            self.attachment.isGIF
                ? String(localized: "GIF attached to the comment")
                : String(localized: "Image attached to the comment")
        )
    }
}

// MARK: - AnimatedImageView

/// An `NSImageView` that plays the frames of an animated GIF or WebP.
///
/// AppKit's `NSImageView.animates` does not play animated WebP, which YouTube sends GIF comments in.
/// The frames are decoded with ImageIO and shown in turn, so those comments animate too.
@available(macOS 26.0, *)
struct AnimatedImageView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.loadedURL != self.url else { return }
        coordinator.loadedURL = self.url
        coordinator.loadTask?.cancel()
        coordinator.player?.stop()

        let player = AnimatedImagePlayer { [weak nsView] image in
            guard let nsView else { return }
            nsView.image = NSImage(
                cgImage: image,
                size: NSSize(width: image.width, height: image.height)
            )
        }
        coordinator.player = player

        let url = self.url
        coordinator.loadTask = Task { [weak player] in
            guard let data = try? await URLSession.shared.data(from: url).0,
                  !Task.isCancelled,
                  let animated = AnimatedImage.decode(data),
                  let player
            else { return }
            player.play(animated)
        }
    }

    static func dismantleNSView(_ nsView: NSImageView, coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        coordinator.player?.stop()
        nsView.image = nil
    }

    @MainActor
    final class Coordinator {
        var loadedURL: URL?
        var loadTask: Task<Void, Never>?
        var player: AnimatedImagePlayer?
    }
}

// MARK: - CommentAvatar

/// A commenter's picture, round, at the size its row uses — or their initial when there is none.
///
/// Round because that is what a face means here: the artwork in the queue and the cards is square, and a
/// square face would read as another cover.
@available(macOS 26.0, *)
struct CommentAvatar: View {
    let url: URL?
    let side: CGFloat
    var initials: String = ""

    var body: some View {
        CachedAsyncImage(
            url: self.url,
            identity: self.url?.absoluteString,
            targetSize: CGSize(width: self.side * 2, height: self.side * 2)
        ) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                Circle().fill(.quaternary)
                Text(self.initial)
                    .font(.system(size: self.side * 0.42, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: self.side, height: self.side)
        .clipShape(.circle)
        // A hairline keeps a pale avatar from dissolving into the card's glass.
        .overlay {
            Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    /// The first letter of a handle, without the `@`.
    private var initial: String {
        let name = self.initials.hasPrefix("@") ? String(self.initials.dropFirst()) : self.initials
        return name.first.map { String($0).uppercased() } ?? "?"
    }
}
