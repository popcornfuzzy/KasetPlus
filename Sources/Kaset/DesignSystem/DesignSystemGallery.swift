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

    @State private var toggleValue = true
    @State private var pickerValue = "home"
    @State private var sliderValue = 0.65
    @State private var textValue = ""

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

            self.settingsSection
            self.buttonSection
            self.chipSection
            self.noticeSection
            self.rowSection
            self.stateSection
            self.playbackSection
            self.surfaceSection
            self.typographySection
            self.radiusSection
        }
        .padding(Spacing.page)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Settings

    /// The settings pattern: a grouped `Form` with the native controls. Same as `GeneralSettingsView`.
    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            self.sectionTitle("Settings controls")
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

    // MARK: Buttons

    private var buttonSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Buttons")
            Text("Player header and page actions")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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
                Button {} label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove")
            }

            Text("Player bar transport (.pressable)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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

            Text("Card (.interactiveCard)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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

    // MARK: Chips and pills

    private var chipSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Chips and pills")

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
                chips: [
                    QueueTunerChip(id: "All", label: "All", isSelected: true, playlistId: "RDAMVMx", params: nil),
                    QueueTunerChip(id: "Discover", label: "Discover", isSelected: false, playlistId: "RDATa", params: nil),
                    QueueTunerChip(id: "Deep cuts", label: "Deep cuts", isSelected: false, playlistId: "RDATb", params: nil),
                ],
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

    // MARK: Notices

    /// One notice component (`KasetNotice`), two variants: a status line and a toast.
    private var noticeSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Notices")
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
            .background(
                LinearGradient(
                    colors: [.pink, .purple, .blue],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: Radius.xl)
            )
        }
    }

    // MARK: Rows

    private var rowSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Rows")

            Text("Generic row (.interactiveRow)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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

            Text("Playlist track row (PlaylistTrackRow) — full-width highlight, index, artwork, divider")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            self.trackRowSample

            Text("Account row (AccountRowView) — avatar, name, handle, type badge, checkmark")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            VStack(spacing: Spacing.xxs) {
                AccountRowView(
                    account: UserAccount(
                        id: "primary",
                        name: "John Doe",
                        handle: "@johndoe",
                        brandId: nil,
                        thumbnailURL: nil,
                        isSelected: true
                    ),
                    isSelected: true,
                    onSelect: {}
                )
                AccountRowView(
                    account: UserAccount(
                        id: "brand",
                        name: "Music Channel",
                        handle: nil,
                        brandId: "brand",
                        thumbnailURL: nil,
                        isSelected: false
                    ),
                    isSelected: false,
                    onSelect: {}
                )
            }
            .padding(Spacing.s)
            .frame(width: 320, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [.blue.opacity(0.55), .purple.opacity(0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: Radius.l)
            )
        }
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
                .padding(.leading, PlaylistTrackRow.contentInset + PlaylistTrackRow.indexColumnWidth
                    + PlaylistTrackRow.columnSpacing + PlaylistTrackRow.thumbnailSize.width + Spacing.l)
        }
    }

    // MARK: States and loading

    private var stateSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("States and loading")

            Text("State view (KasetStateView) — page variant with actions (ErrorView)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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

            Text("Compact variant — empty and loading (LyricsStateView)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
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

            Text("Skeleton loading (SkeletonView family)")
                .font(.kasetCaption)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: Spacing.l) {
                SkeletonCardView(width: 96, height: 96)
                SkeletonRowView()
                    .frame(width: 360)
            }
        }
    }

    // MARK: Playback

    private var playbackSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Playback")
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
            HStack(spacing: Spacing.l) {
                NowPlayingIndicator(isPlaying: true)
                NowPlayingIndicator(isPlaying: false)
            }
        }
    }

    // MARK: Surfaces

    private var surfaceSection: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            self.sectionTitle("Glass surfaces")
            // Over artwork-like colour, as the player bar and popovers sit in the app: Liquid Glass
            // samples what is under it. The offscreen probe cannot draw Liquid Glass at all, so
            // check these in the Canvas.
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack(spacing: Spacing.m) {
                    Text("Player bar · capsule")
                        .font(.kasetSmall)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    Text("Popover · radius 14")
                        .font(.kasetSmall)
                        .padding(Spacing.m)
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Radius.xl))
                    Text("Sidebar card · radius 16")
                        .font(.kasetSmall)
                        .padding(10)
                        .glassEffect(.regular, in: .rect(cornerRadius: NowPlayingSidebarLayout.cardCornerRadius))
                    Text("Panel · radius 20")
                        .font(.kasetSmall)
                        .padding(Spacing.m)
                        .glassEffect(.regular, in: .rect(cornerRadius: Radius.panel))
                }
                // Tinted glass cannot be rendered offscreen (the probe's layer render goes blank), so
                // the offscreen gallery skips these two samples; the Canvas draws them.
                if !CommandLine.arguments.contains("--probe") {
                    HStack(spacing: Spacing.m) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .frame(width: 30, height: 30)
                            .contentShape(Circle())
                            .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .circle)

                        Text("Tinted capsule over video")
                            .font(.kasetSmall)
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .capsule)

                        Text("12:34")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .glassEffect(.regular, in: .rect(cornerRadius: Radius.s))
                            .clipShape(.rect(cornerRadius: Radius.s))
                    }
                }
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [.pink, .purple, .blue],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: Radius.xl)
            )
        }
    }

    // MARK: Reference

    private var typographySection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            self.sectionTitle("Typography")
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

    private var radiusSection: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            self.sectionTitle("Radius")
            HStack(alignment: .bottom, spacing: Spacing.m) {
                ForEach([
                    ("xs", Radius.xs),
                    ("s", Radius.s),
                    ("m", Radius.m),
                    ("l", Radius.l),
                    ("xl", Radius.xl),
                    ("card", Radius.card),
                    ("panel", Radius.panel),
                ], id: \.0) { name, radius in
                    VStack(spacing: Spacing.xs) {
                        RoundedRectangle(cornerRadius: radius)
                            .fill(KasetColor.accent.opacity(0.35))
                            .frame(width: 44, height: 44)
                        Text("\(name) \(Int(radius))")
                            .font(.kasetCaption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.kasetSectionTitle)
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
