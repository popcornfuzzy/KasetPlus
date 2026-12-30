import SwiftUI

// MARK: - Spacing

/// Spacing values the app uses most. New code uses these; older views still contain literals.
enum Spacing {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24

    /// The horizontal inset of a page's content.
    static let page: CGFloat = 24
}

// MARK: - Radius

/// Corner radius values the app uses. `Radius.m` (8) is the most common and is the default of
/// `InteractiveRowStyle`; `.xl` (14) and `.panel` (20) are the glass surfaces.
enum Radius {
    static let xs: CGFloat = 4
    static let s: CGFloat = 6
    static let m: CGFloat = 8
    static let l: CGFloat = 12
    static let xl: CGFloat = 14
    /// The Now Playing sidebar's glass card (`NowPlayingSidebarLayout.cardCornerRadius`).
    static let card: CGFloat = 16
    static let panel: CGFloat = 20

    /// The radius a child inside a rounded parent must use: `outer` minus `padding`, never below 0.
    ///
    /// Equal gaps all round keep the two curves parallel. A child that reuses the parent's radius,
    /// or invents its own, leaves a wedge at the corners. See `docs/design-system.md`.
    static func concentric(outer: CGFloat, padding: CGFloat) -> CGFloat {
        max(0, outer - padding)
    }
}

// MARK: - KasetColor

/// Semantic colours the app's shared components use.
enum KasetColor {
    /// Hover and press fill behind a list row (`InteractiveRowStyle`).
    static let hoverFill = Color.primary.opacity(0.06)

    /// Fill of an unselected filter chip (`SearchView`).
    static let chipFill = Color.secondary.opacity(0.2)

    /// The system accent colour: selected chip, prominent controls.
    static let accent = Color.accentColor
}

// MARK: - Typography

/// Text styles the app's views use most. Sizes come from the existing views, not from a new scale.
extension Font {
    static let kasetCaption = Font.system(size: 11, weight: .regular)
    static let kasetSmall = Font.system(size: 12, weight: .medium)
    static let kasetBody = Font.system(size: 13, weight: .regular)
    static let kasetRowTitle = Font.system(size: 13, weight: .medium)
    static let kasetSectionTitle = Font.system(size: 15, weight: .medium)
}
