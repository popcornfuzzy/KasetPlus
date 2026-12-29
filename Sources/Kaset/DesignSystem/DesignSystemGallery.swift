import SwiftUI

// MARK: - DesignSystemGallery

/// The design system as the app actually uses it: the shared components, the system controls and
/// the glass surfaces, in the same configuration the views use. The living reference.
///
/// Look at it in Xcode Canvas (`#Preview` below) or render it offscreen without Xcode:
/// `Scripts/kaset-probe.sh design-system /tmp/design-system.png dark`.
@available(macOS 26.0, *)
struct DesignSystemGallery: View {
    /// Whether the gallery scrolls. True for the Canvas and a window; the offscreen probe passes
    /// false so it can draw the whole list at its full height.
    var scrolls = true

    var body: some View {
        Group {
            if self.scrolls {
                // The gallery is taller than one screen, so it scrolls to fit any Canvas or window.
                ScrollView(.vertical) {
                    self.content
                }
            } else {
                self.content
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            Text("Design System")
                .font(.title3)
                .fontWeight(.semibold)

            GallerySettingsSection()
            GalleryButtonSection()
            GalleryChipSection()
            GalleryNoticeSection()
            GalleryRowSection()
            GalleryStateSection()
            GalleryPlaybackSection()
            GallerySurfaceSection()
            GalleryTypographySection()
            GalleryRadiusSection()
        }
        .padding(Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - GallerySectionTitle

@available(macOS 26.0, *)
private struct GallerySectionTitle: View {
    let title: String

    var body: some View {
        Text(self.title)
            .font(.kasetSectionTitle)
    }
}

// MARK: - GallerySettingsSection

/// The settings pattern: a grouped `Form` with the native controls. Same as `GeneralSettingsView`.
@available(macOS 26.0, *)
private struct GallerySettingsSection: View {
    @State private var toggleValue = true
    @State private var pickerValue = "home"
    @State private var sliderValue = 0.65
    @State private var textValue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            GallerySectionTitle(title: "Settings controls")
            Form {
                Section {
                    Toggle("Haptic Feedback", isOn: self.$toggleValue)
                    Picker("Default Page on Launch", selection: self.$pickerValue) {
                        Text("Home").tag("home")
                        Text("Library").tag("library")
                        Text("Search").tag("search")
                    }
                    Slider(value: self.$sliderValue, in: 0 ... 1)
                    TextField("Playlist title", text: self.$textValue)
                        .textFieldStyle(.roundedBorder)
                } header: {
                    Text("General")
                }
            }
            .formStyle(.grouped)
            .frame(height: 210)
        }
    }
}

// MARK: - GalleryButtonSection

@available(macOS 26.0, *)
private struct GalleryButtonSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Buttons")
            Text("Player header and page actions")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.pageActions
            Text("Player bar transport (.pressable)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.transportButtons
            Text("Card (.interactiveCard)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.cardButton
        }
    }

    private var pageActions: some View {
        HStack(spacing: Spacing.s) {
            Button {} label: { Label("Play", systemImage: "play.fill") }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            Button {} label: { Image(systemName: "shuffle") }
                .buttonStyle(.glass)
                .controlSize(.large)
                .help("Shuffle")
            Button("Show All Results") {}
                .buttonStyle(.borderedProminent)
            Button("Cancel") {}
                .buttonStyle(.bordered)
            self.removeButton
        }
    }

    private var removeButton: some View {
        Button {} label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove")
    }

    private var transportButtons: some View {
        HStack(spacing: Spacing.l) {
            Button {} label: { Image(systemName: "backward.fill") }
                .font(.system(size: 17, weight: .medium))
                .buttonStyle(.pressable)
            Button {} label: { Image(systemName: "play.fill") }
                .font(.system(size: 22, weight: .medium))
                .buttonStyle(.pressable)
            Button {} label: { Image(systemName: "forward.fill") }
                .font(.system(size: 17, weight: .medium))
                .buttonStyle(.pressable)
        }
    }

    private var cardButton: some View {
        Button {} label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                RoundedRectangle(cornerRadius: Radius.m)
                    .fill(.blue.gradient)
                    .frame(width: 120, height: 120)
                Text("Card title")
                    .font(.kasetRowTitle)
                Text("Card subtitle")
                    .font(.kasetCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.interactiveCard)
    }
}

// MARK: - GalleryChipSection

@available(macOS 26.0, *)
private struct GalleryChipSection: View {
    private static let queueChips: [QueueTunerChip] = [
        QueueTunerChip(id: "All", label: "All", isSelected: true, playlistId: "RDAMVMx", params: nil),
        QueueTunerChip(id: "Discover", label: "Discover", isSelected: false, playlistId: "RDATa", params: nil),
        QueueTunerChip(id: "Deep cuts", label: "Deep cuts", isSelected: false, playlistId: "RDATb", params: nil),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Chips and pills")
            Text("Search filter chip (.chip) — accent fill when selected")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            HStack(spacing: Spacing.s) {
                self.chip("All", isSelected: true)
                self.chip("Songs", isSelected: false)
                self.chip("Albums", isSelected: false)
            }
            Text("Queue tuner chips (QueueTunerChipsView) — accent fill when selected")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            QueueTunerChipsView(
                chips: Self.queueChips,
                isLoading: false,
                onSelect: { _ in }
            )
            .padding(.horizontal, -Spacing.l)
            Text("Comment sort pill (CommentSortChip) — grey pill on the selected sort")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            HStack(spacing: Spacing.xs) {
                self.sortPill("Top", isSelected: true)
                self.sortPill("Newest", isSelected: false)
            }
            Text("Account type badge (AccountTypeBadge)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            HStack(spacing: Spacing.s) {
                AccountTypeBadge(label: "Primary", isPrimary: true)
                AccountTypeBadge(label: "Brand", isPrimary: false)
            }
        }
    }

    private func chip(_ title: String, isSelected: Bool) -> some View {
        Button {} label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, 6)
                .background(isSelected ? KasetColor.accent : KasetColor.chipFill)
                .foregroundStyle(isSelected ? .white : .primary)
                .clipShape(.capsule)
        }
        .buttonStyle(.chip(isSelected: isSelected))
    }

    private func sortPill(_ title: String, isSelected: Bool) -> some View {
        Button {} label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .contentShape(.capsule)
                .modifier(CommentSortChip(selected: isSelected))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - GalleryNoticeSection

/// One notice component (`KasetNotice`), two variants: a status line and a toast.
@available(macOS 26.0, *)
private struct GalleryNoticeSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Notices")
            HStack(spacing: Spacing.m) {
                KasetNotice(icon: "wifi.slash", message: String(localized: "You're offline. Showing saved content."))
                ToastView(
                    message: "Added to Late Night",
                    undoTitle: "Undo",
                    onUndo: {},
                    onDismiss: {}
                )
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(self.gradient, in: RoundedRectangle(cornerRadius: Radius.xl))
        }
    }

    private var gradient: LinearGradient {
        LinearGradient(
            colors: [.pink, .purple, .blue],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - GalleryRowSection

@available(macOS 26.0, *)
private struct GalleryRowSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Rows")
            Text("Generic row (.interactiveRow)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.genericRow
            Text("Playlist track row (PlaylistTrackRow) — full-width highlight, index, artwork, divider")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.trackRowSample
            Text("Account row (AccountRowView) — avatar, name, handle, type badge, checkmark")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.accountRows
        }
    }

    private var genericRow: some View {
        Button {} label: {
            HStack(spacing: Spacing.s) {
                RoundedRectangle(cornerRadius: Radius.xs)
                    .fill(.secondary.opacity(0.25))
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("Track title")
                        .font(.kasetRowTitle)
                    Text("Artist · Album")
                        .font(.kasetCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(Spacing.xs)
        }
        .buttonStyle(.interactiveRow(cornerRadius: Radius.s))
    }

    /// The track row's layout, built from `PlaylistTrackRow`'s own constants and the shared row
    /// style, with the highlight shown as it is on hover.
    private var trackRowSample: some View {
        VStack(spacing: 0) {
            HStack(spacing: PlaylistTrackRow.columnSpacing) {
                Text("3")
                    .font(.kasetSmall)
                    .foregroundStyle(.secondary)
                    .frame(width: PlaylistTrackRow.indexColumnWidth)
                RoundedRectangle(cornerRadius: Radius.xs)
                    .fill(.secondary.opacity(0.25))
                    .frame(
                        width: PlaylistTrackRow.thumbnailSize.width,
                        height: PlaylistTrackRow.thumbnailSize.height
                    )
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("Track title")
                        .font(.kasetRowTitle)
                    Text("Artist · Album")
                        .font(.kasetCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("3:24")
                    .font(.kasetCaption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
            }
            .padding(.horizontal, PlaylistTrackRow.contentInset)
            .padding(.vertical, Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Rectangle().fill(PlaylistTrackRow.highlightColor))
            .buttonStyle(.interactiveRow(cornerRadius: Radius.s, drawsBackground: false))

            Divider()
                .padding(.leading, self.dividerInset)
        }
    }

    private var dividerInset: CGFloat {
        PlaylistTrackRow.contentInset + PlaylistTrackRow.indexColumnWidth
            + PlaylistTrackRow.columnSpacing + PlaylistTrackRow.thumbnailSize.width + Spacing.l
    }

    private var accountRows: some View {
        VStack(spacing: Spacing.xxs) {
            AccountRowView(account: self.primaryAccount, isSelected: true, onSelect: {})
            AccountRowView(account: self.brandAccount, isSelected: false, onSelect: {})
        }
        .padding(Spacing.s)
        .frame(width: 320, alignment: .leading)
        .background(self.accountRowsGradient, in: RoundedRectangle(cornerRadius: Radius.l))
    }

    private var accountRowsGradient: LinearGradient {
        LinearGradient(
            colors: [.blue.opacity(0.55), .purple.opacity(0.55)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var primaryAccount: UserAccount {
        UserAccount(
            id: "primary",
            name: "John Doe",
            handle: "@johndoe",
            brandId: nil,
            thumbnailURL: nil,
            isSelected: true
        )
    }

    private var brandAccount: UserAccount {
        UserAccount(
            id: "brand",
            name: "Music Channel",
            handle: nil,
            brandId: "brand",
            thumbnailURL: nil,
            isSelected: false
        )
    }
}

// MARK: - GalleryStateSection

@available(macOS 26.0, *)
private struct GalleryStateSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "States and loading")
            Text("State view (KasetStateView) — page variant with actions (ErrorView)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.pageState
            Text("Compact variant — empty and loading (LyricsStateView)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.compactStates
            Text("Skeleton loading (SkeletonView family)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.skeletons
        }
    }

    private var pageState: some View {
        KasetStateView(
            icon: "exclamationmark.triangle",
            title: String(localized: "Unable to load content"),
            message: "Check your connection and try again."
        ) {
            Button(String(localized: "Try Again")) {}
                .buttonStyle(.borderedProminent)
            Button(String(localized: "Copy Details")) {}
        }
        .frame(height: 200)
    }

    private var compactStates: some View {
        HStack(spacing: Spacing.m) {
            KasetStateView(
                icon: "music.note",
                title: "No lyrics",
                message: "Not available for this track",
                compact: true
            )
            .frame(width: 220, height: 140)
            KasetStateView(
                icon: nil,
                title: "Loading lyrics...",
                isLoading: true,
                compact: true
            )
            .frame(width: 220, height: 140)
        }
    }

    private var skeletons: some View {
        HStack(alignment: .top, spacing: Spacing.l) {
            SkeletonCardView(width: 96, height: 96)
            SkeletonRowView()
                .frame(width: 360)
        }
    }
}

// MARK: - GalleryPlaybackSection

@available(macOS 26.0, *)
private struct GalleryPlaybackSection: View {
    @State private var sliderValue = 0.65

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Playback")
            Text("Playback scrubber (PlaybackScrubber) — times above, fullscreen")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            PlaybackScrubber(value: self.$sliderValue, duration: 245, timePlacement: .above)
                .frame(width: 420)
            Text("Times beside, player bar")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            PlaybackScrubber(value: self.$sliderValue, duration: 245, timePlacement: .beside)
                .frame(width: 420)
            Text("Now playing indicator (NowPlayingIndicator)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.indicators
        }
    }

    private var indicators: some View {
        HStack(spacing: Spacing.l) {
            NowPlayingIndicator(isPlaying: true)
            NowPlayingIndicator(isPlaying: false)
        }
    }
}

// MARK: - GallerySurfaceSection

@available(macOS 26.0, *)
private struct GallerySurfaceSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            GallerySectionTitle(title: "Glass surfaces")
            // Over artwork-like colour, as the player bar and popovers sit in the app: Liquid Glass
            // samples what is under it. The offscreen probe cannot draw Liquid Glass at all, so
            // check these in the Canvas.
            VStack(alignment: .leading, spacing: Spacing.m) {
                self.surfaceSamples
                // Tinted glass cannot be rendered offscreen (the probe's layer render goes blank), so
                // the offscreen gallery skips these samples; the Canvas draws them.
                if !CommandLine.arguments.contains("--probe") {
                    self.tintedSamples
                }
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(self.gradient, in: RoundedRectangle(cornerRadius: Radius.xl))
        }
    }

    private var surfaceSamples: some View {
        HStack(spacing: Spacing.m) {
            self.capsuleSample
            self.popoverSample
            self.sidebarCardSample
            self.panelSample
        }
    }

    private var capsuleSample: some View {
        Text("Player bar · capsule")
            .font(.kasetSmall)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var popoverSample: some View {
        Text("Popover · radius 14")
            .font(.kasetSmall)
            .padding(Spacing.m)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Radius.xl))
    }

    private var sidebarCardSample: some View {
        Text("Sidebar card · radius 16")
            .font(.kasetSmall)
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: NowPlayingSidebarLayout.cardCornerRadius))
    }

    private var panelSample: some View {
        Text("Panel · radius 20")
            .font(.kasetSmall)
            .padding(Spacing.m)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.panel))
    }

    private var tintedSamples: some View {
        HStack(spacing: Spacing.m) {
            self.tintedCircleSample
            self.tintedCapsuleSample
            self.durationBadgeSample
        }
    }

    private var tintedCircleSample: some View {
        Image(systemName: "xmark")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white.opacity(0.95))
            .frame(width: 30, height: 30)
            .contentShape(Circle())
            .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .circle)
    }

    private var tintedCapsuleSample: some View {
        Text("Tinted capsule over video")
            .font(.kasetSmall)
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .capsule)
    }

    private var durationBadgeSample: some View {
        Text("12:34")
            .font(.caption2)
            .fontWeight(.medium)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.s))
            .clipShape(.rect(cornerRadius: Radius.s))
    }

    private var gradient: LinearGradient {
        LinearGradient(
            colors: [.pink, .purple, .blue],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - GalleryTypographySection

@available(macOS 26.0, *)
private struct GalleryTypographySection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            GallerySectionTitle(title: "Typography")
            Text("Section heading · .title3 semibold")
                .font(.title3)
                .fontWeight(.semibold)
            Text("Section title · .kasetSectionTitle (15 medium)")
                .font(.kasetSectionTitle)
            Text("Row title · .kasetRowTitle (13 medium)")
                .font(.kasetRowTitle)
            Text("Body · .kasetBody (13 regular)")
                .font(.kasetBody)
            Text("Small · .kasetSmall (12 medium)")
                .font(.kasetSmall)
            Text("Caption · .kasetCaption (11 regular)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - GalleryRadiusSection

@available(macOS 26.0, *)
private struct GalleryRadiusSection: View {
    private struct RadiusSample: Identifiable {
        let id: String
        let value: CGFloat
    }

    private static let samples: [RadiusSample] = [
        RadiusSample(id: "xs", value: Radius.xs),
        RadiusSample(id: "s", value: Radius.s),
        RadiusSample(id: "m", value: Radius.m),
        RadiusSample(id: "l", value: Radius.l),
        RadiusSample(id: "xl", value: Radius.xl),
        RadiusSample(id: "card", value: Radius.card),
        RadiusSample(id: "panel", value: Radius.panel),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            GallerySectionTitle(title: "Radius")
            HStack(alignment: .bottom, spacing: Spacing.m) {
                ForEach(Self.samples) { sample in
                    self.swatch(sample)
                }
            }
        }
    }

    private func swatch(_ sample: RadiusSample) -> some View {
        VStack(spacing: Spacing.xs) {
            RoundedRectangle(cornerRadius: sample.value)
                .fill(KasetColor.accent.opacity(0.35))
                .frame(width: 44, height: 44)
            Text(verbatim: "\(sample.id) \(Int(sample.value))")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Preview

@available(macOS 26.0, *)
#Preview("Design System · Light") {
    DesignSystemGallery()
        .preferredColorScheme(.light)
        .frame(width: 720, height: 760)
}

@available(macOS 26.0, *)
#Preview("Design System · Dark") {
    DesignSystemGallery()
        .preferredColorScheme(.dark)
        .frame(width: 720, height: 760)
}
