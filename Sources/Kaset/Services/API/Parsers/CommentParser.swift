import Foundation

// MARK: - CommentParser

/// Reads the pages YouTube's web comments endpoint answers with.
///
/// A comment's text does not live in its renderer any more: the renderer is a view model that names
/// entity keys, and the text, author and counts are in `frameworkUpdates` (`commentEntityPayload` for
/// the words, `commentSurfaceEntityPayload` for the avatar and any image or GIF). The older inline
/// `commentRenderer` shape is still read, so a payload in either form lands in the same model.
enum CommentParser {
    // MARK: - Pages

    /// A comment page, whether it opened the section (`next` with a video id), paged it, or loaded
    /// a thread's replies.
    static func parse(_ data: [String: Any]) -> CommentPage {
        let entities = self.commentEntities(in: data)
        let surfaces = self.commentSurfaces(in: data)
        let toolbarStates = self.toolbarStates(in: data)
        let toolbarSurfaces = self.toolbarSurfaces(in: data)
        let items = self.continuationItems(in: data)

        var page = CommentPage()

        for item in items {
            if let header = item["commentsHeaderRenderer"] as? [String: Any] {
                page.totalCount = self.headerCount(in: header)
                page.composer = self.composer(in: header)
                for (sort, token) in self.sortTokens(in: header) {
                    page.sortTokens[sort] = token
                }
                continue
            }

            if item["commentThreadRenderer"] != nil {
                if let comment = self.comment(
                    from: item,
                    entities: entities,
                    surfaces: surfaces,
                    toolbarStates: toolbarStates,
                    toolbarSurfaces: toolbarSurfaces
                ) {
                    page.comments.append(comment)
                }
                continue
            }

            if item["commentViewModel"] != nil || item["commentRenderer"] != nil {
                if let comment = self.comment(
                    from: item,
                    entities: entities,
                    surfaces: surfaces,
                    toolbarStates: toolbarStates,
                    toolbarSurfaces: toolbarSurfaces
                ) {
                    page.comments.append(comment)
                }
            }
        }

        if let last = items.last,
           let continuation = last["continuationItemRenderer"] as? [String: Any]
        {
            page.continuation = self.continuationToken(in: continuation)
        }

        return page
    }

    /// Every token that opens a comment section, in the order the page carries them.
    ///
    /// The comments are an `itemSectionRenderer` whose `sectionIdentifier` says so, and the token is
    /// the continuation item inside it. Matching on the identifier rather than on a payload path is
    /// what keeps this from grabbing the video's other sections (chapters, radio, a playlist).
    ///
    /// A watch page names the section twice — in the watch results and again inside its engagement
    /// panels — and only one of the two opens the page that carries the header, its count and its sort
    /// orders. The client asks each in turn rather than betting on which one the payload happens to
    /// list first, since the walk over a dictionary does not promise an order.
    static func sectionTokens(in data: [String: Any]) -> [String] {
        var tokens: [String] = []
        for section in self.commentSections(in: data) {
            for item in section["contents"] as? [[String: Any]] ?? [] {
                guard let continuation = item["continuationItemRenderer"] as? [String: Any],
                      let token = self.continuationToken(in: continuation),
                      !tokens.contains(token)
                else { continue }
                tokens.append(token)
            }
        }
        return tokens
    }

    // MARK: - Comments

    private static func comment(
        from item: [String: Any],
        entities: [String: [String: Any]],
        surfaces: [String: [String: Any]],
        toolbarStates: [String: [String: Any]],
        toolbarSurfaces: [String: [String: Any]]
    ) -> VideoComment? {
        let thread = item["commentThreadRenderer"] as? [String: Any]
        let viewModel = self.viewModel(in: item)
        let legacy = (thread?["comment"] as? [String: Any])?["commentRenderer"] as? [String: Any]
            ?? (item["comment"] as? [String: Any])?["commentRenderer"] as? [String: Any]

        let entity = (viewModel?["commentKey"] as? String).flatMap { entities[$0] }
        let surface = (viewModel?["commentSurfaceKey"] as? String).flatMap { surfaces[$0] }
        // The toolbar's state is a third entity: the entity names its key, the payload says what the
        // viewer has already done to the comment.
        let toolbarState = ((entity?["properties"] as? [String: Any])?["toolbarStateKey"] as? String)
            .flatMap { toolbarStates[$0] }
        // The toolbar's commands are a fourth: like and reply each carry the token the page issued
        // for this viewer.
        let toolbarSurface = (viewModel?["toolbarSurfaceKey"] as? String)
            .flatMap { toolbarSurfaces[$0] }
        let properties = entity?["properties"] as? [String: Any]
        let toolbar = entity?["toolbar"] as? [String: Any]
        let author = entity?["author"] as? [String: Any]

        let id = properties?["commentId"] as? String
            ?? viewModel?["commentId"] as? String
            ?? viewModel?["commentKey"] as? String
            ?? legacy?["commentId"] as? String
            ?? ""

        let text = properties?["content"] as? [String: Any]
        let body = (text?["content"] as? String)
            ?? self.text(legacy?["contentText"])
            ?? ""

        guard !id.isEmpty || !body.isEmpty else { return nil }

        let avatar = ((surface?["avatar"] as? [String: Any])?["avatarViewModel"] as? [String: Any])
        let sources = (avatar?["image"] as? [String: Any])?["sources"] as? [[String: Any]] ?? []
        let avatarURL = sources.compactMap { source -> URL? in
            guard let raw = source["url"] as? String else { return nil }
            return URL(string: ParsingHelpers.normalizeURL(raw))
        }.last

        let repliesRenderer = (thread?["replies"] as? [String: Any])?["commentRepliesRenderer"] as? [String: Any]
        let replyCount = Int((toolbar?["replyCount"] as? String) ?? "")
            ?? (legacy?["replyCount"] as? Int)
            ?? 0

        return VideoComment(
            id: id.isEmpty ? ParsingHelpers.stableId(title: "comment", components: body) : id,
            authorName: (author?["displayName"] as? String) ?? self.text(legacy?["authorText"]) ?? "",
            authorChannelId: author?["channelId"] as? String,
            avatarURL: avatarURL,
            text: body,
            publishedTime: (properties?["publishedTime"] as? String)
                ?? self.text(legacy?["publishedTimeText"])
                ?? "",
            likeCount: (toolbar?["likeCountNotliked"] as? String) ?? self.text(legacy?["voteCount"]),
            likeCountLiked: toolbar?["likeCountLiked"] as? String,
            replyCount: replyCount,
            isByViewer: (author?["isCurrentUser"] as? Bool) ?? false,
            rating: self.rating(from: toolbarState),
            attachment: self.attachment(from: surface),
            actions: self.actions(from: toolbarSurface),
            replies: [],
            repliesContinuation: repliesRenderer.flatMap { self.continuationToken(in: $0) }
        )
    }

    /// A comment's view model: the thread wraps it, and the wrapper wraps it again in the current
    /// payload (a `commentViewModel` holding a `commentViewModel`).
    private static func viewModel(in item: [String: Any]) -> [String: Any]? {
        let nested = (item["commentThreadRenderer"] as? [String: Any])?["commentViewModel"]
            ?? item["commentViewModel"]
        guard let dictionary = nested as? [String: Any] else { return nil }

        if let inner = dictionary["commentViewModel"] as? [String: Any] {
            return inner
        }
        return dictionary["commentKey"] != nil ? dictionary : nil
    }

    // MARK: - Entities

    private static func commentEntities(in data: [String: Any]) -> [String: [String: Any]] {
        var entities: [String: [String: Any]] = [:]
        for mutation in self.mutations(in: data) {
            guard let payload = mutation["payload"] as? [String: Any],
                  let entity = payload["commentEntityPayload"] as? [String: Any],
                  let key = entity["key"] as? String
            else { continue }
            entities[key] = entity
        }
        return entities
    }

    /// The toolbar entities, which say what the viewer has already done to a comment.
    private static func toolbarStates(in data: [String: Any]) -> [String: [String: Any]] {
        var states: [String: [String: Any]] = [:]
        for mutation in self.mutations(in: data) {
            guard let payload = mutation["payload"] as? [String: Any],
                  let state = payload["engagementToolbarStateEntityPayload"] as? [String: Any],
                  let key = state["key"] as? String
            else { continue }
            states[key] = state
        }
        return states
    }

    /// The toolbar surfaces, which carry the like, dislike and reply commands.
    private static func toolbarSurfaces(in data: [String: Any]) -> [String: [String: Any]] {
        var surfaces: [String: [String: Any]] = [:]
        for mutation in self.mutations(in: data) {
            guard let payload = mutation["payload"] as? [String: Any],
                  let surface = payload["engagementToolbarSurfaceEntityPayload"] as? [String: Any],
                  let key = surface["key"] as? String
            else { continue }
            surfaces[key] = surface
        }
        return surfaces
    }

    /// The viewer's own rating, read from the toolbar's `likeState` (`LIKED`, `DISLIKED`, or
    /// `INDIFFERENT` for one they have not touched).
    private static func rating(from state: [String: Any]?) -> CommentRating {
        guard let likeState = (state?["likeState"] as? String)?.uppercased() else { return .unrated }
        if likeState.contains("DISLIKED") { return .dislike }
        if likeState.contains("LIKED") { return .like }
        return .unrated
    }

    /// The commands a comment's toolbar carries. Each command wraps an `innertubeCommand`; the
    /// like and unlike commands name a `performCommentActionEndpoint`, and the reply command names a
    /// dialog whose reply button carries `createReplyParams`.
    private static func actions(from surface: [String: Any]?) -> CommentActions {
        guard let surface else { return CommentActions() }
        return CommentActions(
            like: self.action(from: surface["likeCommand"] as? [String: Any]),
            unlike: self.action(from: surface["unlikeCommand"] as? [String: Any]),
            replyParams: self.replyParams(from: surface["replyCommand"] as? [String: Any])
        )
    }

    private static func action(from command: [String: Any]?) -> String? {
        guard let innertube = command?["innertubeCommand"] as? [String: Any],
              let endpoint = innertube["performCommentActionEndpoint"] as? [String: Any]
        else { return nil }
        return endpoint["action"] as? String
    }

    private static func replyParams(from command: [String: Any]?) -> String? {
        guard let innertube = command?["innertubeCommand"] as? [String: Any],
              let endpoint = innertube["createCommentReplyDialogEndpoint"] as? [String: Any],
              let dialog = endpoint["dialog"] as? [String: Any],
              let renderer = dialog["commentReplyDialogRenderer"] as? [String: Any],
              let button = (renderer["replyButton"] as? [String: Any])?["buttonRenderer"] as? [String: Any],
              let service = button["serviceEndpoint"] as? [String: Any],
              let create = service["createCommentReplyEndpoint"] as? [String: Any]
        else { return nil }
        return create["createReplyParams"] as? String
    }

    /// The image or GIF attached to a comment, read from its surface entity.
    ///
    /// The attachment is a view model (`imageAttachmentViewModel`) holding the image view model
    /// (`commentImageAttachmentViewModel`); the image view model is also read directly on the surface.
    private static func attachment(from surface: [String: Any]?) -> CommentAttachment? {
        guard let surface else { return nil }
        let viewModel = surface["imageAttachmentViewModel"] as? [String: Any]
        let image = (viewModel?["commentImageAttachmentViewModel"] as? [String: Any])
            ?? (surface["commentImageAttachmentViewModel"] as? [String: Any])
        guard let image else { return nil }

        let sources = (image["image"] as? [String: Any])?["sources"] as? [[String: Any]] ?? []
        guard let source = sources.last,
              let raw = source["url"] as? String,
              let url = URL(string: ParsingHelpers.normalizeURL(raw))
        else { return nil }

        let width = (source["width"] as? Int) ?? (image["width"] as? Int)
        let height = (source["height"] as? Int) ?? (image["height"] as? Int)
        // YouTube sends an animated GIF as an animated WebP (`IMAGE_FORMAT_ANIMATED_WEBP`), so the
        // hint and the URL both have to be read, not just a `.gif` extension.
        let hint = (image["imageFormatHint"] as? String)?.uppercased() ?? ""
        let isGIF = hint.contains("GIF")
            || hint.contains("ANIMATED")
            || url.absoluteString.lowercased().contains("animated")
            || url.pathExtension.lowercased() == "gif"

        return CommentAttachment(
            url: url,
            width: width,
            height: height,
            isGIF: isGIF
        )
    }

    /// The comment box: a signed-out viewer gets a sign-in prompt, a signed-in one gets the
    /// parameters `comment/create_comment` needs.
    ///
    /// The parameters sit on the submit button's `serviceEndpoint` in the current payload; the
    /// older `submitEndpoint` shape is still read.
    private static func composer(in header: [String: Any]) -> CommentComposer? {
        guard let simplebox = (header["createRenderer"] as? [String: Any])?["commentSimpleboxRenderer"] as? [String: Any]
        else { return nil }

        if simplebox["prepareAccountEndpoint"] != nil || simplebox["signInEndpoint"] != nil {
            return CommentComposer(canPost: false, createParams: nil)
        }

        let service = ((simplebox["submitButton"] as? [String: Any])?["buttonRenderer"] as? [String: Any])?["serviceEndpoint"] as? [String: Any]
        let create = (service?["createCommentEndpoint"] as? [String: Any])
            ?? ((simplebox["submitEndpoint"] as? [String: Any])?["createCommentEndpoint"] as? [String: Any])
        let params = create?["createCommentParams"] as? String
        return CommentComposer(canPost: params != nil, createParams: params)
    }

    private static func commentSurfaces(in data: [String: Any]) -> [String: [String: Any]] {
        var surfaces: [String: [String: Any]] = [:]
        for mutation in self.mutations(in: data) {
            guard let payload = mutation["payload"] as? [String: Any],
                  let surface = payload["commentSurfaceEntityPayload"] as? [String: Any],
                  let key = surface["key"] as? String
            else { continue }
            surfaces[key] = surface
        }
        return surfaces
    }

    private static func mutations(in data: [String: Any]) -> [[String: Any]] {
        guard let updates = data["frameworkUpdates"] as? [String: Any],
              let batch = updates["entityBatchUpdate"] as? [String: Any],
              let mutations = batch["mutations"] as? [[String: Any]]
        else { return [] }
        return mutations
    }

    // MARK: - Headers and tokens

    /// The comment total as the header words it: `commentsCount` is the short form ("2.4M"), and
    /// `countText` carries the long one ("2,463,183 Comments") and the sort menu with it.
    private static func headerCount(in header: [String: Any]) -> String? {
        if let short = self.text(header["commentsCount"]), !short.isEmpty {
            return short
        }
        guard let long = self.text(header["countText"]), !long.isEmpty else { return nil }
        return long
            .replacingOccurrences(of: " Comments", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The sort orders a header offers, each with the token that asks for it.
    private static func sortTokens(in header: [String: Any]) -> [CommentSort: String] {
        guard let menu = (header["sortMenu"] as? [String: Any])?["sortFilterSubMenuRenderer"] as? [String: Any],
              let entries = menu["subMenuItems"] as? [[String: Any]]
        else { return [:] }

        var tokens: [CommentSort: String] = [:]
        for entry in entries {
            guard let title = entry["title"] as? String,
                  let sort = CommentSort.matching(title: title),
                  let service = entry["serviceEndpoint"] as? [String: Any],
                  let token = self.continuationToken(in: service)
            else { continue }
            tokens[sort] = token
        }
        return tokens
    }

    /// Every continuation item a page carries, whichever endpoint delivered it.
    private static func continuationItems(in data: [String: Any]) -> [[String: Any]] {
        var items: [[String: Any]] = []
        for endpoint in data["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [] {
            if let command = endpoint["reloadContinuationItemsCommand"] as? [String: Any],
               let page = command["continuationItems"] as? [[String: Any]]
            {
                items.append(contentsOf: page)
            }
            if let action = endpoint["appendContinuationItemsAction"] as? [String: Any],
               let page = action["continuationItems"] as? [[String: Any]]
            {
                items.append(contentsOf: page)
            }
        }
        if items.isEmpty {
            for action in data["onResponseReceivedActions"] as? [[String: Any]] ?? [] {
                guard let append = action["appendContinuationItemsAction"] as? [String: Any],
                      let page = append["continuationItems"] as? [[String: Any]]
                else { continue }
                items.append(contentsOf: page)
            }
        }
        return items
    }

    /// The payloads that declare themselves the comment section.
    private static func commentSections(in value: Any) -> [[String: Any]] {
        var sections: [[String: Any]] = []

        func walk(_ value: Any, depth: Int) {
            guard depth < 40 else { return }
            if let dictionary = value as? [String: Any] {
                if let identifier = dictionary["sectionIdentifier"] as? String,
                   identifier.lowercased().contains("comment")
                {
                    sections.append(dictionary)
                }
                for child in dictionary.values {
                    walk(child, depth: depth + 1)
                }
            } else if let array = value as? [Any] {
                for child in array {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(value, depth: 0)
        return sections
    }

    /// A continuation token anywhere under a payload, in payload order.
    private static func continuationToken(in value: Any) -> String? {
        var token: String?

        func walk(_ value: Any) {
            guard token == nil else { return }
            if let dictionary = value as? [String: Any] {
                if let command = dictionary["continuationCommand"] as? [String: Any],
                   let found = command["token"] as? String,
                   !found.isEmpty
                {
                    token = found
                    return
                }
                for child in dictionary.values {
                    walk(child)
                }
            } else if let array = value as? [Any] {
                for child in array {
                    walk(child)
                }
            }
        }

        walk(value)
        return token
    }

    /// Text of a text node (`simpleText`, or `runs` joined).
    private static func text(_ value: Any?) -> String? {
        guard let dictionary = value as? [String: Any] else { return nil }
        if let simple = dictionary["simpleText"] as? String { return simple }
        guard let runs = dictionary["runs"] as? [[String: Any]] else { return nil }
        let text = runs.compactMap { $0["text"] as? String }.joined()
        return text.isEmpty ? nil : text
    }
}
