import Foundation

// MARK: - PageModelBox

/// Keeps a detail page's view model once it is made.
///
/// The window is evaluated many times while a page opens and while it stays on screen, and each
/// evaluation builds a new view value. Held in a box in `@State`, the page keeps the model it was
/// opened with instead of making a new one on every evaluation — the rule `PlaylistDetailView`
/// follows, shared by the other detail pages.
@MainActor
final class PageModelBox<Model: AnyObject> {
    var model: Model?
}
