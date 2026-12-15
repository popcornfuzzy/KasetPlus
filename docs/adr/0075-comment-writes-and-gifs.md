# 0075 — Comment writes and read-only GIFs stay on the Music host

## Status

Accepted.

## Context

ADR-0068 made the Now Playing sidebar read a video's comments and stopped there: the page already
carried the viewer's like state and the comment box, but no like, reply or post was offered. The
writes need the commands the signed-in page issues, and those commands are only in the page.

Two things changed since. First, the Music host answers the same `next` endpoint with the `WEB`
client and returns the comments, their toolbar commands and the comment box; `WEB_REMIX` still
returns none. The app already sends the viewer's cookies and a `SAPISIDHASH` for the Music origin,
so the host needs no second session. Second, YouTube added image and GIF comments. A comment's
attachment is a surface entity (`imageAttachmentViewModel`).

The writes are account-mutating requests. The app must send the page's own opaque tokens back
unchanged, and it must not invent a token.

## Decision

**The comments client speaks to `music.youtube.com` with the `WEB` client.** The host, the origin
and the `SAPISIDHASH` are the Music ones. Reading and writing therefore use one session and one
host, and the app never calls `www.youtube.com` for comments.

**A like is the toolbar's action token.** Each comment's `engagementToolbarSurfaceEntityPayload`
carries `likeCommand`, `unlikeCommand` and `replyCommand`. The like and unlike commands each wrap a
`performCommentActionEndpoint` with an opaque `action`. The client posts that token to
`comment/perform_comment_action` as `{"actions": ["<token>"]}`. The service flips the comment's
rating only after the host accepts it.

**A post is the composer's parameters and the text.** The comment box's submit button carries
`createCommentParams` on its `serviceEndpoint`. The client posts them to `comment/create_comment`
with `commentText`. A reply uses the reply dialog's `createReplyParams` and posts to
`comment/create_comment_reply`. The parser reads both the current submit-button path and the older
`submitEndpoint` shape.

**A GIF is read from the surface and drawn.** The parser reads
`commentSurfaceEntityPayload.imageAttachmentViewModel.commentImageAttachmentViewModel` (and the
direct `commentImageAttachmentViewModel` shape) into `CommentAttachment`. A GIF is decoded with
ImageIO and its frames are shown in turn by `AnimatedImageView`, because SwiftUI's `Image` shows
only the first frame and AppKit's `NSImageView.animates` does not play the animated WebP YouTube
sends GIF comments in. GIFs are read-only: the composer posts text only, with no GIF picker or GIF
field. A GIF-only comment still shows its attachment.

**The page owns the writing UI.** The comment box sits at the bottom of the conversation, one line
in a glass container with an icon send button. The send button takes the accent colour only once
there is text. A reply box opens under the comment it answers; the like control is the comment's own
count. The service keeps the posting and reply errors so the box can say what the host refused. A 401
or 403 is `YTMusicError.authExpired`, as everywhere else.

## Consequences

The app can like, reply and post without a second host or a second session. The tokens are
short-lived and belong to the page that issued them, so a failed write is retried by reloading the
page, not by reusing an old token.

GIFs and image attachments are read and drawn only. The app does not post GIFs or upload images, so
an uploaded image attachment is read and drawn but cannot be created here.

The comments remain the video's, not the track's: a song, an art track and a podcast episode each
show the conversation on the YouTube video they are backed by.
