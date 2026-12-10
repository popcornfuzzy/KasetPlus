# 0068 — Comments belong to the video, and the column reads them lazily

## Status

Accepted.

## Context

The Now Playing sidebar shows what is around the track: lyrics, the queue, related music. Comments
were missing, and the obvious place to get them was the API the app already speaks.
`music.youtube.com`'s `next` does not carry them — for a song, an art track or a podcast episode the
response has no comment key of any kind, and the comments a listener sees on the song's page are the
ones on the YouTube video the track is backed by. That video's host is `www.youtube.com`, which answers
the same `next` endpoint with a `WEB` client identity.

Two smaller facts shaped the client. First, the key: the web host accepts the app's own Innertube key
(`YTMusicClient.apiKey`), verified against the comment pages themselves, so reading comments needs no
key of its own — no second literal, and no scrape of the host's HTML. Second, a watch page names its
comment section twice (in the watch results and again inside `engagementPanels`), and only one of those
tokens opens the page that carries the header — the count and the sort orders. The walk that finds
them goes over dictionaries and promises no order.

## Decision

**A separate client, protocol and service.** `YouTubeCommentsClient` speaks to
`https://www.youtube.com/youtubei/v1/next`; `CommentsService` holds what the column reads. Neither is
bolted onto `YTMusicClientProtocol`: the host, the identity and the failure mode ("comments are turned
off") are different, and the app's existing mocks and tests should not have to grow a method for a
feature none of them exercise.

**Comments are read as entities.** A comment's words, author and counts are no longer in its renderer:
`commentThreadRenderer` carries a view model naming keys, and the payloads are in
`frameworkUpdates.entityBatchUpdate.mutations` — `commentEntityPayload` for the text, author, likes and
replies, `commentSurfaceEntityPayload` for the avatar. `CommentParser` joins them by key and still
reads the older inline `commentRenderer` shape, so a page in either form lands in one model.

**Ask every section token until one has a header.** The client opens the first page that carries a
`commentsHeaderRenderer`; a page without one is kept as the fallback. That is one request in the
common case and two when the unordered walk met the engagement panel first.

**The viewer's session rides along, and the page says what it can do.** Every request carries the
app's cookies for `youtube.com` and a `SAPISIDHASH` computed over `https://www.youtube.com` — the web
host's own origin, not the music one — when the app is signed in, and just that origin when it is not.
That is what makes the read personal: `author.isCurrentUser` marks the viewer's own comments
(`VideoComment.isByViewer`), the toolbar's `likeState` marks what they have already rated
(`CommentRating`), and the header's `createRenderer` is the comment box — a sign-in prompt signed out,
`CommentComposer(canPost: true, createParams:)` signed in (`CommentsService.canPostComment`).

The writes are deliberately not here. Like, dislike, reply and post all need an endpoint the
signed-in page names — the toolbar's `likeCommand`/`unlikeCommand`/`replyCommand` commands, or the
composer's `createCommentParams` — and a request carrying the session above. When those are built,
the work is: record the commands through `api-explorer` with a signed-in session, POST them, and fold
the answer back into ``CommentsService``. Nothing about the transport has to change for that; what a
reader sees today is the same page with three fields filled in.

**The card costs nothing until it is opened.** The card under Up Next is a title row and, once a page
has loaded, the count and the top comment as a face, a name and two lines. It starts no request: the
queue plays track after track, and each preview would be a request per track. The count and the preview
appear because the page was opened, and the session cache keeps them for a track played again.

Before its page is opened the card is its name and nothing else: no filler sentence under a heading
that already says what the card is. That leaves the name to carry the card, so it is set at 13 pt
semibold in the label colour and the row drops the chevron the shared header wears — the bubble stays
quiet beside it, the count is the bare number at the right, and the accent colour is not used. The row
is written in the card rather than given to `NowPlayingSidebarSectionHeader`, so the queue and lyric
window keep their quieter names.

**The page is a page, not a sheet.** Like the column's other pages, its name and back control are the
window toolbar's, so the conversation gets the column's full height. Sort orders are two chips, shown
only when the payload offers more than one; replies open inside their comment behind a rule and an
indent, so a thread keeps the shape it was read in and nothing moves when it grows. Reaching the end of
the list asks for the next page.

**`VideoComment`, not `Comment`.** The name says whose comment it is and keeps it from colliding with
`Testing.Comment` in the test target.

## Consequences

The feature depends on a host the app does not otherwise call, and on a key the app already holds being
accepted there; should YouTube stop accepting it, the comments page reports an error and the card stays
quiet, and the key would have to be read from the host's page instead. Comments are read-only for now:
no posting, voting or replying is offered, though the session is already sent and the page's viewer
state is already read, so those are a UI and a POST away rather than a redesign. Videos with comments
turned off answer with a state of their own rather than an empty list, because that is what happened.
