import AppKit
import QuartzCore

// MARK: - PlayBadgeView

/// The frosted-glass play badge shown on a hovered song card.
///
/// A real `NSVisualEffectView` (the AppKit counterpart of SwiftUI's `.ultraThinMaterial`) in a
/// circular mask, with the play glyph on top. It is created only while a song card is hovered and
/// removed again when the hover ends or a scroll starts, so nothing extra is composited while the
/// feed scrolls.
@available(macOS 26.0, *)
@MainActor
private final class PlayBadgeView: NSVisualEffectView {
    static let diameter: CGFloat = 48

    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.material = .underWindowBackground
        self.blendingMode = .withinWindow
        self.state = .followsWindowActiveState
        self.wantsLayer = true
        self.layer?.masksToBounds = true
        self.layer?.cornerRadius = Self.diameter / 2
        self.maskImage = Self.circularMask()

        let symbol = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 22, weight: .regular))
        symbol?.isTemplate = true
        self.iconView.image = symbol
        self.iconView.contentTintColor = .labelColor
        self.iconView.imageScaling = .scaleNone
        self.addSubview(self.iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PlayBadgeView is not loaded from a nib")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        guard let image = self.iconView.image else { return }
        let size = image.size
        self.iconView.frame = CGRect(
            x: self.bounds.midX - size.width / 2 + 2,
            y: self.bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        ).integral
    }

    private static func circularMask() -> NSImage {
        let size = NSSize(width: Self.diameter, height: Self.diameter)
        return NSImage(size: size, flipped: true) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }
}

// MARK: - HomeCardView

/// One Home card, drawn by a single layer-backed AppKit view.
///
/// The view draws its artwork (or placeholder), chart rank, title and subtitle in one `draw(_:)`
/// pass. Its backing layer carries the hover spring scale and shadow; a hovered song card adds one
/// small `NSVisualEffectView` play badge above the drawing. No subview or SwiftUI tree sits inside
/// it for the artwork, text or rank. Hover tracking is an `NSTrackingArea` that is removed while
/// the feed scrolls, so cards travelling under a stationary pointer never enter or leave hover.
@available(macOS 26.0, *)
@MainActor
final class HomeCardView: NSView {
    /// The card currently drawn. Read by the menu builder and the image loader's cancellation.
    private(set) var item: HomeSectionItem?
    private var rank: Int?
    private var image: NSImage?
    private var titleText: NSAttributedString?
    private var titleHeight: CGFloat = 0
    private var subtitleText: NSAttributedString?
    private var imageLoadTask: Task<Void, Never>?
    private var imageLoadGeneration: UInt64 = 0

    private var onClick: (() -> Void)?
    private var menuProvider: ((HomeCardView) -> NSMenu?)?

    private var trackingArea: NSTrackingArea?
    private var hoverTrackingEnabled = true
    private var isHovering = false
    private var isPressed = false

    private var playBadge: PlayBadgeView?
    private var badgeHideTask: Task<Void, Never>?

    /// Hover feedback is drawn only while hovering *and* tracking is enabled.
    private var showsHover: Bool {
        self.isHovering && self.hoverTrackingEnabled
    }

    private var cardContentRect: CGRect {
        CGRect(
            x: HomeCardLayout.bleed,
            y: HomeCardLayout.bleed,
            width: HomeCardLayout.cardWidth,
            height: HomeCardLayout.cardHeight
        )
    }

    private var artworkRect: CGRect {
        CGRect(
            x: HomeCardLayout.bleed,
            y: HomeCardLayout.bleed,
            width: HomeCardLayout.artworkSide,
            height: HomeCardLayout.artworkSide
        )
    }

    private var badgeRect: CGRect {
        let artwork = self.artworkRect
        let diameter = PlayBadgeView.diameter
        return CGRect(
            x: artwork.midX - diameter / 2,
            y: artwork.midY - diameter / 2,
            width: diameter,
            height: diameter
        ).integral
    }

    // Animation keys on the backing layer, so a state change can replace or remove the last one.
    private static let scaleAnimationKey = "homeCard.scale"
    private static let shadowOpacityAnimationKey = "homeCard.shadowOpacity"
    private static let shadowRadiusAnimationKey = "homeCard.shadowRadius"
    private static let shadowOffsetAnimationKey = "homeCard.shadowOffset"
    private static let cardAnimationKeys = [
        scaleAnimationKey, shadowOpacityAnimationKey, shadowRadiusAnimationKey, shadowOffsetAnimationKey,
    ]
    private static let badgeAnimationKey = "homeCard.badge"

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.masksToBounds = false
        // The card paints from `needsDisplay = true` (configure, artwork arrival, appearance
        // change), so let every such mark redraw the layer contents instead of only resizes.
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HomeCardView is not loaded from a nib")
    }

    // MARK: - Configure

    func configure(
        item: HomeSectionItem,
        rank: Int?,
        hoverTrackingEnabled: Bool,
        onClick: @escaping () -> Void,
        menuProvider: @escaping (HomeCardView) -> NSMenu?
    ) {
        self.imageLoadTask?.cancel()
        self.imageLoadTask = nil
        self.imageLoadGeneration &+= 1

        self.discardPlayBadge()
        self.item = item
        self.rank = rank
        self.onClick = onClick
        self.menuProvider = menuProvider
        self.image = nil

        self.configureText(for: item)
        self.setAccessibilityLabel(item.title)
        self.setHoverTrackingEnabled(hoverTrackingEnabled)
        self.loadArtwork(for: item)
        self.applyLayerAppearance(animated: false)
        self.needsDisplay = true
        // Draw now rather than waiting for a later display pass: a cell reused during a fast
        // scroll must arrive with its card already painted, not as an empty slot for a frame.
        self.displayIfNeeded()
    }

    override func prepareForReuse() {
        self.imageLoadTask?.cancel()
        self.imageLoadTask = nil
        self.imageLoadGeneration &+= 1
        self.discardPlayBadge()
        self.item = nil
        self.rank = nil
        self.image = nil
        self.titleText = nil
        self.subtitleText = nil
        self.titleHeight = 0
        self.onClick = nil
        self.menuProvider = nil
        self.isHovering = false
        self.isPressed = false
        self.removeTrackingAreaIfNeeded()
        self.layer?.removeAllAnimations()
        self.layer?.transform = CATransform3DIdentity
        self.layer?.shadowOpacity = 0
        self.layer?.shadowRadius = 0
        self.layer?.shadowOffset = .zero
        self.needsDisplay = true
    }

    /// Paints the configured card immediately, for the collection view's `willDisplay` hook.
    func displayImmediately() {
        self.displayIfNeeded()
    }

    /// Removes or restores this card's hover tracking. Called for every visible card when the feed
    /// starts and ends a scroll.
    func setHoverTrackingEnabled(_ enabled: Bool) {
        let oldShowsHover = self.showsHover
        let oldPressed = self.isPressed

        self.hoverTrackingEnabled = enabled
        if enabled {
            if self.trackingArea == nil {
                self.installTrackingArea()
            }
            // The scroll may stop with the pointer already over this card.
            self.isHovering = self.pointerIsInside
        } else {
            self.removeTrackingAreaIfNeeded()
            self.discardPlayBadge()
            self.isHovering = false
            self.isPressed = false
        }

        if oldShowsHover != self.showsHover || oldPressed != self.isPressed {
            self.applyLayerAppearance(animated: false)
            self.updatePlayBadge(animated: false)
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let item = self.item, let context = NSGraphicsContext.current?.cgContext else { return }

        let content = self.cardContentRect
        let artwork = self.artworkRect
        let artworkClip = NSBezierPath(
            roundedRect: artwork,
            xRadius: HomeCardLayout.cornerRadius,
            yRadius: HomeCardLayout.cornerRadius
        )

        NSGraphicsContext.saveGraphicsState()
        artworkClip.addClip()
        if let image = self.image {
            let target = Self.aspectFillRect(imageSize: image.size, in: artwork)
            image.draw(
                in: target,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
        } else {
            self.drawPlaceholder(for: item, in: artwork)
        }
        if let rank = self.rank {
            self.drawRank(rank, in: artwork, context: context)
        }
        NSGraphicsContext.restoreGraphicsState()

        let titleRect = CGRect(
            x: content.minX,
            y: artwork.maxY + HomeCardLayout.titleSpacing,
            width: HomeCardLayout.cardWidth,
            height: self.titleHeight
        )
        self.titleText?.draw(
            with: titleRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )

        if let subtitle = self.subtitleText {
            let subtitleHeight = ceil(subtitle.size().height)
            let subtitleRect = CGRect(
                x: content.minX,
                y: titleRect.maxY + HomeCardLayout.titleSubtitleSpacing,
                width: HomeCardLayout.cardWidth,
                height: subtitleHeight
            )
            subtitle.draw(
                with: subtitleRect,
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
        }
    }

    private func drawPlaceholder(for item: HomeSectionItem, in rect: CGRect) {
        let colors = Self.placeholderColors(for: item)
        if let gradient = NSGradient(starting: colors.start, ending: colors.end) {
            gradient.draw(
                from: NSPoint(x: rect.minX, y: rect.minY),
                to: NSPoint(x: rect.maxX, y: rect.maxY),
                options: []
            )
        } else {
            colors.start.setFill()
            rect.fill()
        }

        if let symbol = Self.placeholderSymbol(for: item, pointSize: 36) {
            let size = symbol.size
            let symbolRect = CGRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            symbol.draw(
                in: symbolRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )
        }
    }

    /// A chart rank cut out of the artwork's bottom-leading corner, on the page background.
    private func drawRank(_ rank: Int, in artworkRect: CGRect, context: CGContext) {
        guard let outline = RankGlyphOutline.path(for: "\(rank)") else { return }
        let ink = outline.boundingRect
        let path = outline.cgPath

        context.saveGState()
        context.translateBy(x: artworkRect.minX, y: artworkRect.maxY - ink.height)
        context.addPath(path)
        self.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        }
        context.fillPath()
        context.restoreGState()
    }

    private func configureText(for item: HomeSectionItem) {
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineBreakMode = .byTruncatingTail
        let titleFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let title = NSAttributedString(string: item.title, attributes: [
            .font: titleFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: titleStyle,
        ])
        let measured = title.boundingRect(
            with: NSSize(width: HomeCardLayout.cardWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height
        let lineHeight = ceil(titleFont.ascender - titleFont.descender + titleFont.leading)
        self.titleHeight = min(max(ceil(measured), lineHeight), lineHeight * 2)
        self.titleText = title

        if let subtitle = item.subtitle {
            let subtitleStyle = NSMutableParagraphStyle()
            subtitleStyle.lineBreakMode = .byTruncatingTail
            self.subtitleText = NSAttributedString(string: subtitle, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: subtitleStyle,
            ])
        } else {
            self.subtitleText = nil
        }
    }

    private static func placeholderColors(for item: HomeSectionItem) -> (start: NSColor, end: NSColor) {
        // A mood card carries its colour in the playlist description.
        if case let .playlist(playlist) = item,
           let description = playlist.description,
           description.hasPrefix("#"),
           let color = Self.color(hex: description)
        {
            return (color, color.withAlphaComponent(0.7))
        }

        // Stable title-based gradient (FNV-1a, as `HomeSectionItemCard` uses).
        var seed: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in item.title.utf8 {
            seed ^= UInt64(byte)
            seed = seed &* 0x0000_0100_0000_01B3
        }
        let hue1 = CGFloat(seed % 360) / 360.0
        let hue2 = (hue1 + 0.1).truncatingRemainder(dividingBy: 1.0)
        let start = NSColor(calibratedHue: hue1, saturation: 0.6, brightness: 0.5, alpha: 1)
        let end = NSColor(calibratedHue: hue2, saturation: 0.7, brightness: 0.35, alpha: 1)
        return (start, end)
    }

    private static func color(hex: String) -> NSColor? {
        var sanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized = sanitized.replacingOccurrences(of: "#", with: "")
        var rgb: UInt64 = 0
        guard Scanner(string: sanitized).scanHexInt64(&rgb) else { return nil }
        switch sanitized.count {
        case 6:
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                blue: CGFloat(rgb & 0xFF) / 255.0,
                alpha: 1
            )
        case 8:
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
                green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
                blue: CGFloat(rgb & 0xFF) / 255.0,
                alpha: CGFloat((rgb >> 24) & 0xFF) / 255.0
            )
        default:
            return nil
        }
    }

    private static func placeholderSymbol(for item: HomeSectionItem, pointSize: CGFloat) -> NSImage? {
        let name: String
        switch item {
        case .song: name = "music.note"
        case .album: name = "square.stack"
        case .playlist: name = "music.note.list"
        case .artist: name = "person.fill"
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.white.withAlphaComponent(0.8)]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    private static func aspectFillRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return rect }
        let scale = max(rect.width / imageSize.width, rect.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - Artwork

    private func loadArtwork(for item: HomeSectionItem) {
        let candidates = item.thumbnailURL?.highQualityThumbnailCandidates ?? []
        guard !candidates.isEmpty else { return }

        let generation = self.imageLoadGeneration
        if let cached = ImageCache.shared.cachedImage(
            for: candidates[0],
            targetSize: HomeCardLayout.artworkSize
        ) {
            self.image = cached
            return
        }

        self.imageLoadTask = Task { [weak self] in
            for candidate in candidates {
                guard !Task.isCancelled else { return }
                guard let image = await ImageCache.shared.image(
                    for: candidate,
                    targetSize: HomeCardLayout.artworkSize
                ) else {
                    continue
                }
                guard !Task.isCancelled, let self, self.imageLoadGeneration == generation else { return }
                self.image = image
                self.needsDisplay = true
                self.displayIfNeeded()
                return
            }
        }
    }

    // MARK: - Hover badge

    private func updatePlayBadge(animated: Bool) {
        let shouldShow: Bool
        if case .song = self.item, self.showsHover {
            shouldShow = true
        } else {
            shouldShow = false
        }

        if shouldShow {
            self.badgeHideTask?.cancel()
            self.badgeHideTask = nil
            let badge = self.playBadge ?? self.makePlayBadge()
            if badge.superview == nil {
                self.addSubview(badge)
            }
            badge.frame = self.badgeRect
            self.showPlayBadge(badge, animated: animated)
        } else if let badge = self.playBadge, !badge.isHidden {
            self.hidePlayBadge(badge, animated: animated)
        }
    }

    private func makePlayBadge() -> PlayBadgeView {
        let badge = PlayBadgeView(frame: self.badgeRect)
        badge.isHidden = true
        self.playBadge = badge
        return badge
    }

    private func discardPlayBadge() {
        self.badgeHideTask?.cancel()
        self.badgeHideTask = nil
        self.playBadge?.removeFromSuperview()
        self.playBadge = nil
    }

    private func showPlayBadge(_ badge: PlayBadgeView, animated: Bool) {
        badge.isHidden = false
        let layer = badge.layer
        layer?.removeAnimation(forKey: Self.badgeAnimationKey)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.opacity = 1
        layer?.transform = CATransform3DIdentity
        CATransaction.commit()

        guard animated, !AccessibilityMotion.shared.reduceMotion else { return }

        let shrunk = Self.centeredScaleTransform(for: badge, scale: 0.85)
        let group = CAAnimationGroup()
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0
        opacity.toValue = 1
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: shrunk)
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        group.animations = [opacity, scale]
        group.duration = 0.15
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(group, forKey: Self.badgeAnimationKey)
    }

    /// Scales a badge about its centre.
    ///
    /// The badge's backing layer has its anchor point at the layer origin (AppKit's layer-backed
    /// views do), so a plain scale shrinks toward the corner. The translation compensates so the
    /// centre stays fixed.
    private static func centeredScaleTransform(for view: NSView, scale: CGFloat) -> CATransform3D {
        let bounds = view.bounds
        let layer = view.layer
        let anchorPoint = layer?.anchorPoint ?? CGPoint(x: 0.5, y: 0.5)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let anchor = CGPoint(x: anchorPoint.x * bounds.width, y: anchorPoint.y * bounds.height)
        let offset = CGPoint(
            x: (1 - scale) * (center.x - anchor.x),
            y: (1 - scale) * (center.y - anchor.y)
        )
        return CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeTranslation(offset.x, offset.y, 0)
        )
    }

    private func hidePlayBadge(_ badge: PlayBadgeView, animated: Bool) {
        self.badgeHideTask?.cancel()
        self.badgeHideTask = nil
        let layer = badge.layer
        layer?.removeAnimation(forKey: Self.badgeAnimationKey)

        let shrink = Self.centeredScaleTransform(for: badge, scale: 0.85)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.opacity = 0
        layer?.transform = shrink
        CATransaction.commit()

        guard animated, !AccessibilityMotion.shared.reduceMotion else {
            if self.playBadge === badge {
                self.discardPlayBadge()
            } else {
                badge.removeFromSuperview()
            }
            return
        }

        let group = CAAnimationGroup()
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 1
        opacity.toValue = 0
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.toValue = NSValue(caTransform3D: shrink)
        group.animations = [opacity, scale]
        group.duration = 0.15
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(group, forKey: Self.badgeAnimationKey)

        self.badgeHideTask = Task { [weak self, weak badge] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self, let badge, !self.showsHover else { return }
            if self.playBadge === badge {
                self.discardPlayBadge()
            } else {
                badge.removeFromSuperview()
            }
        }
    }

    // MARK: - Hover and press

    private var pointerIsInside: Bool {
        guard let window = self.window, !self.bounds.isEmpty else { return false }
        let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return self.bounds.contains(point)
    }

    private func installTrackingArea() {
        guard self.trackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        self.addTrackingArea(area)
        self.trackingArea = area
    }

    private func removeTrackingAreaIfNeeded() {
        guard let area = self.trackingArea else { return }
        self.removeTrackingArea(area)
        self.trackingArea = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if self.hoverTrackingEnabled {
            self.installTrackingArea()
        } else {
            self.removeTrackingAreaIfNeeded()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        self.setHovering(true)
    }

    override func mouseExited(with event: NSEvent) {
        self.setHovering(false)
    }

    private func setHovering(_ hovering: Bool) {
        guard self.hoverTrackingEnabled, self.isHovering != hovering else { return }
        self.isHovering = hovering
        self.applyLayerAppearance(animated: true)
        self.updatePlayBadge(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard self.item != nil else { return }
        self.isPressed = true
        self.applyLayerAppearance(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard self.isPressed else { return }
        let point = self.convert(event.locationInWindow, from: nil)
        if !self.bounds.contains(point) {
            self.isPressed = false
            self.applyLayerAppearance(animated: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard self.item != nil else { return }
        let point = self.convert(event.locationInWindow, from: nil)
        let clickedInside = self.bounds.contains(point)
        let wasPressed = self.isPressed
        self.isPressed = false
        self.applyLayerAppearance(animated: true)
        if wasPressed, clickedInside {
            self.onClick?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        self.setHovering(false)
        return self.menuProvider?(self)
    }

    override func accessibilityPerformPress() -> Bool {
        guard self.item != nil else { return false }
        self.onClick?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsDisplay = true
    }

    /// Scales the card about its centre and draws its hover shadow on the backing layer.
    ///
    /// The changes are explicit Core Animation springs: AppKit's layer-backed views do not run
    /// implicit animations for direct layer property writes, so the first version snapped.
    private func applyLayerAppearance(animated: Bool) {
        guard let layer = self.layer else { return }
        let bounds = self.bounds
        let scale: CGFloat = self.isPressed ? 0.98 : (self.showsHover ? 1.02 : 1.0)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let anchor = CGPoint(
            x: layer.anchorPoint.x * bounds.width,
            y: layer.anchorPoint.y * bounds.height
        )
        // The backing layer's anchor point is not its centre; compose the scale about the centre
        // in the layer's own anchor frame.
        let offset = CGPoint(
            x: (1 - scale) * (center.x - anchor.x),
            y: (1 - scale) * (center.y - anchor.y)
        )
        let targetTransform = CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeTranslation(offset.x, offset.y, 0)
        )
        let showsHover = self.showsHover
        let targetShadowOpacity: Float = showsHover ? 0.15 : 0
        let targetShadowRadius: CGFloat = showsHover ? 12 : 0
        let targetShadowOffset = showsHover ? CGSize(width: 0, height: 4) : .zero

        let presentation = layer.presentation()
        let fromTransform = presentation?.transform ?? layer.transform
        let fromShadowOpacity = presentation?.shadowOpacity ?? layer.shadowOpacity
        let fromShadowRadius = presentation?.shadowRadius ?? layer.shadowRadius
        let fromShadowOffset = presentation?.shadowOffset ?? layer.shadowOffset

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        layer.shadowPath = CGPath(
            roundedRect: self.cardContentRect,
            cornerWidth: HomeCardLayout.cornerRadius,
            cornerHeight: HomeCardLayout.cornerRadius,
            transform: nil
        )
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = targetShadowOpacity
        layer.shadowRadius = targetShadowRadius
        layer.shadowOffset = targetShadowOffset
        CATransaction.commit()

        guard animated, !AccessibilityMotion.shared.reduceMotion else {
            for key in Self.cardAnimationKeys {
                layer.removeAnimation(forKey: key)
            }
            return
        }

        layer.add(
            Self.springAnimation(
                keyPath: "transform",
                from: NSValue(caTransform3D: fromTransform),
                to: NSValue(caTransform3D: targetTransform)
            ),
            forKey: Self.scaleAnimationKey
        )
        layer.add(
            Self.springAnimation(
                keyPath: "shadowOpacity",
                from: NSNumber(value: fromShadowOpacity),
                to: NSNumber(value: targetShadowOpacity)
            ),
            forKey: Self.shadowOpacityAnimationKey
        )
        layer.add(
            Self.springAnimation(
                keyPath: "shadowRadius",
                from: NSNumber(value: Double(fromShadowRadius)),
                to: NSNumber(value: Double(targetShadowRadius))
            ),
            forKey: Self.shadowRadiusAnimationKey
        )
        layer.add(
            Self.springAnimation(
                keyPath: "shadowOffset",
                from: NSValue(size: fromShadowOffset),
                to: NSValue(size: targetShadowOffset)
            ),
            forKey: Self.shadowOffsetAnimationKey
        )
    }

    /// `AppAnimation.spring` (response 0.35, dampingFraction 0.7) as a Core Animation spring.
    private static func springAnimation(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let response: CGFloat = 0.35
        let dampingFraction: CGFloat = 0.7
        let stiffness = pow(2 * .pi / response, 2)
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.mass = 1
        animation.stiffness = stiffness
        animation.damping = 4 * .pi * dampingFraction / response
        animation.initialVelocity = 0
        animation.fromValue = from
        animation.toValue = to
        animation.duration = animation.settlingDuration
        return animation
    }
}

// MARK: - HomeCardItem

/// A recycled collection-view item holding one `HomeCardView`.
@available(macOS 26.0, *)
@MainActor
final class HomeCardItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("HomeCardItem")

    private let cardView = HomeCardView(
        frame: NSRect(x: 0, y: 0, width: HomeCardLayout.slotWidth, height: HomeCardLayout.slotHeight)
    )

    override func loadView() {
        self.cardView.autoresizingMask = [.width, .height]
        self.view = self.cardView
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        self.cardView.prepareForReuse()
    }

    func configure(
        item: HomeSectionItem,
        rank: Int?,
        hoverTrackingEnabled: Bool,
        onSelect: @escaping (HomeSectionItem) -> Void,
        menuProvider: @escaping (HomeCardView) -> NSMenu?
    ) {
        self.cardView.configure(
            item: item,
            rank: rank,
            hoverTrackingEnabled: hoverTrackingEnabled,
            onClick: { onSelect(item) },
            menuProvider: menuProvider
        )
    }

    func setHoverTrackingEnabled(_ enabled: Bool) {
        self.cardView.setHoverTrackingEnabled(enabled)
    }

    func displayImmediately() {
        self.cardView.displayImmediately()
    }
}
