import AppKit
import SwiftUI

/// A small update card at the bottom of the navigation sidebar, above the profile row.
///
/// It appears when Sparkle finds an update, follows the background download and extraction, becomes
/// a restart offer once the update is staged, and stays hidden until the next launch after its close
/// button is pressed. See ADR-0085.
@available(macOS 26.0, *)
struct SidebarUpdateBanner: View {
    @Environment(UpdaterService.self) private var updaterService: UpdaterService?

    /// The version whose card the reader closed. A new launch starts with this empty again.
    @State private var dismissedVersion: String?

    /// The measured height of the banner, used to place the fade at the card's middle.
    @State private var contentHeight: CGFloat = 0

    /// The card's outer radius and inner padding. The button uses the concentric inner radius.
    private static let cardRadius = Radius.panel
    private static let cardPadding = Spacing.s

    /// Bottom scroll margin the sidebar list keeps so its last rows can scroll above the card.
    static let reservedContentHeight: CGFloat = 116

    /// How far above the card the backdrop gradient fades out.
    private static let fadeHeight: CGFloat = 64

    /// The sidebar surface behind the card, matching the profile area: dark grey in dark mode,
    /// off-white in light mode.
    private static let backdropColor = Color(nsColor: NSColor(
        name: "SidebarUpdateBackdrop",
        dynamicProvider: { appearance in
            appearance.isDark
                ? NSColor(srgbRed: 0.18, green: 0.185, blue: 0.18, alpha: 1)
                : NSColor(srgbRed: 0.91, green: 0.91, blue: 0.92, alpha: 1)
        }
    ))

    var body: some View {
        Group {
            if let update = self.updaterService?.availableUpdate,
               self.dismissedVersion != update.version
            {
                self.card(for: update)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(AppAnimation.spring, value: self.updaterService?.availableUpdate)
        .animation(AppAnimation.quick, value: self.dismissedVersion)
    }

    private func card(for update: AvailableUpdate) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .top, spacing: Spacing.s) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(PackageResourceLookup.brandAccent)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(self.title(for: update.stage))
                        .font(.kasetSmall)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Text(String(localized: "Version \(update.version)"))
                        .font(.kasetCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Button {
                    self.dismissedVersion = update.version
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Dismiss"))
                .accessibilityIdentifier(AccessibilityID.Sidebar.updateBannerDismiss)
            }

            if update.isDownloading {
                // The download state sits in the button's shape, disabled while work runs.
                Button {} label: {
                    HStack(spacing: Spacing.xs) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.secondary)

                        Text(
                            update.stage == .preparing
                                ? String(localized: "Preparing update…")
                                : String(localized: "Downloading…")
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        RoundedRectangle(cornerRadius: Radius.concentric(
                            outer: Self.cardRadius,
                            padding: Self.cardPadding
                        ))
                        .fill(Color.primary.opacity(0.10))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(true)
                .accessibilityIdentifier(AccessibilityID.Sidebar.updateBannerProgress)
            } else {
                Button {
                    self.updaterService?.installAvailableUpdate()
                } label: {
                    Text(update.isReady ? String(localized: "Restart") : String(localized: "Update"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background {
                            // Concentric with the card: inner radius = outer radius − padding.
                            RoundedRectangle(cornerRadius: Radius.concentric(
                                outer: Self.cardRadius,
                                padding: Self.cardPadding
                            ))
                            .fill(PackageResourceLookup.brandAccent)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(AccessibilityID.Sidebar.updateBannerAction)
            }
        }
        .padding(Self.cardPadding)
        .glassEffect(.regular, in: .rect(cornerRadius: Self.cardRadius))
        .padding(.horizontal, Spacing.m)
        .padding(.top, Spacing.m)
        .padding(.bottom, Spacing.s)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            self.contentHeight = height
        }
        .background(alignment: .bottom) {
            self.backdrop
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.Sidebar.updateBanner)
    }

    /// Solid sidebar background from the bottom to the card's middle, fading to clear above it.
    private var backdrop: some View {
        let fadeHeight = Self.fadeHeight
        let totalHeight = self.contentHeight + fadeHeight
        let solidPoint = totalHeight > 0
            ? (fadeHeight + self.contentHeight / 2) / totalHeight
            : 1
        let background = Self.backdropColor
        return LinearGradient(
            stops: [
                .init(color: background.opacity(0), location: 0),
                .init(color: background, location: solidPoint),
                .init(color: background, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: totalHeight)
        .allowsHitTesting(false)
    }

    private func title(for stage: AvailableUpdate.Stage) -> String {
        switch stage {
        case .available:
            String(localized: "Update available")
        case .downloading:
            String(localized: "Downloading update")
        case .preparing:
            String(localized: "Preparing update")
        case .ready:
            String(localized: "Update ready")
        }
    }
}

// MARK: - Previews

@available(macOS 26.0, *)
#Preview("Update ready") {
    SidebarUpdateBanner()
        .environment(UpdaterService(previewUpdate: AvailableUpdate(version: "0.9.6", stage: .ready)))
        .frame(width: 220)
        .padding(.vertical, Spacing.m)
        .background(Color(nsColor: .windowBackgroundColor))
}

@available(macOS 26.0, *)
#Preview("Downloading update") {
    SidebarUpdateBanner()
        .environment(UpdaterService(previewUpdate: AvailableUpdate(version: "0.9.6", stage: .downloading)))
        .frame(width: 220)
        .padding(.vertical, Spacing.m)
        .background(Color(nsColor: .windowBackgroundColor))
}

@available(macOS 26.0, *)
#Preview("Update available") {
    SidebarUpdateBanner()
        .environment(UpdaterService(previewUpdate: AvailableUpdate(version: "0.9.6", stage: .available)))
        .frame(width: 220)
        .padding(.vertical, Spacing.m)
        .background(Color(nsColor: .windowBackgroundColor))
}
