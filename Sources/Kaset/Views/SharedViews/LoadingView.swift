import SwiftUI

// MARK: - FixedProgressView

/// A ProgressView wrapper with explicit frame sizing to prevent AppKit Auto Layout constraint warnings.
/// The standard ProgressView on macOS can produce spurious warnings like:
/// "has a maximum length that doesn't satisfy min <= max"
/// This wrapper provides a fixed frame to avoid these layout ambiguity issues.
struct FixedProgressView: View {
    let controlSize: ControlSize
    let scale: CGFloat

    init(controlSize: ControlSize = .regular, scale: CGFloat = 1.0) {
        self.controlSize = controlSize
        self.scale = scale
    }

    private var frameSize: CGFloat {
        switch self.controlSize {
        case .mini:
            return 12 * self.scale
        case .small:
            return 16 * self.scale
        case .regular:
            return 20 * self.scale
        case .large:
            return 24 * self.scale
        case .extraLarge:
            return 32 * self.scale
        @unknown default:
            return 20 * self.scale
        }
    }

    var body: some View {
        ProgressView()
            .controlSize(self.controlSize)
            .scaleEffect(self.scale)
            .frame(width: self.frameSize, height: self.frameSize)
    }
}

// MARK: - LoadingView

/// Reusable loading indicator view with optional message.
/// Includes a pulsing animation for visual feedback.
struct LoadingView: View {
    let message: String

    /// Whether to show skeleton placeholders instead of just a spinner.
    let showSkeleton: Bool

    /// Number of skeleton sections to show.
    let skeletonSectionCount: Int

    init(
        _ message: String = String(localized: "Loading..."),
        showSkeleton: Bool = false,
        skeletonSectionCount: Int = 3
    ) {
        self.message = message
        self.showSkeleton = showSkeleton
        self.skeletonSectionCount = skeletonSectionCount
    }

    var body: some View {
        if self.showSkeleton {
            self.skeletonContent
        } else {
            self.spinnerContent
        }
    }

    private var spinnerContent: some View {
        VStack(spacing: 16) {
            FixedProgressView(controlSize: .regular)
            Text(self.message)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var skeletonContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                ForEach(0 ..< self.skeletonSectionCount, id: \.self) { _ in
                    SkeletonSectionView()
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
    }
}

// MARK: - LaunchScreenView

/// The screen the window shows while the app resolves the saved session.
///
/// Painted with the Kaset + gradient from the website, and a live audio-bar mark in place of an
/// app icon and a spinner.
@available(macOS 26.0, *)
struct LaunchScreenView: View {
    @State private var hasAppeared = false

    private var reduceMotion: Bool {
        AccessibilityMotion.shared.reduceMotion
    }

    var body: some View {
        ZStack {
            // Keeps the drift still for readers who asked for less motion.
            LaunchMeshGradient()

            Text("Loading your music…")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.65))
                .multilineTextAlignment(.center)
                .opacity(self.hasAppeared ? 1 : 0)
                .scaleEffect(self.hasAppeared ? 1 : 0.96)
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Kaset is loading")
        .accessibilityIdentifier(AccessibilityID.MainWindow.initializingView)
        .onAppear {
            guard !self.reduceMotion else {
                self.hasAppeared = true
                return
            }
            withAnimation(.easeOut(duration: 0.55)) {
                self.hasAppeared = true
            }
        }
    }
}

// MARK: - LaunchMeshGradient

/// The website's gradient as a slowly drifting 3×3 mesh, softened toward the app's own surface:
/// pale blush pastels in light mode, deep muted plum in dark mode. Neither version pops against the
/// white or black window that replaces it.
@available(macOS 26.0, *)
private struct LaunchMeshGradient: View {
    @Environment(\.colorScheme) private var colorScheme

    /// Light mode: the website palette lifted almost to white.
    private static let lightPalette: [Color] = [
        Color(red: 0.984, green: 0.933, blue: 0.925), // soft blush
        Color(red: 1.000, green: 0.878, blue: 0.863), // pale peach
        Color(red: 1.000, green: 0.816, blue: 0.800), // soft coral
        Color(red: 0.992, green: 0.894, blue: 0.878),
        Color(red: 0.996, green: 0.847, blue: 0.847), // faint pink
        Color(red: 1.000, green: 0.827, blue: 0.812),
        Color(red: 0.973, green: 0.800, blue: 0.863), // hint of rose
        Color(red: 0.980, green: 0.824, blue: 0.863),
        Color(red: 1.000, green: 0.847, blue: 0.835),
    ]

    /// Dark mode: the same hues dropped deep toward black.
    private static let darkPalette: [Color] = [
        Color(red: 0.165, green: 0.118, blue: 0.125),
        Color(red: 0.212, green: 0.137, blue: 0.149),
        Color(red: 0.259, green: 0.149, blue: 0.149), // muted coral
        Color(red: 0.204, green: 0.129, blue: 0.141),
        Color(red: 0.243, green: 0.137, blue: 0.157),
        Color(red: 0.263, green: 0.145, blue: 0.153),
        Color(red: 0.235, green: 0.118, blue: 0.169), // muted magenta
        Color(red: 0.255, green: 0.125, blue: 0.161),
        Color(red: 0.247, green: 0.129, blue: 0.141),
    ]

    private var palette: [Color] {
        self.colorScheme == .dark ? Self.darkPalette : Self.lightPalette
    }

    private static let basePoints: [SIMD2<Float>] = [
        [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
        [0.0, 0.5], [0.5, 0.55], [1.0, 0.5],
        [0.0, 1.0], [0.5, 1.0], [1.0, 1.0],
    ]

    var body: some View {
        let paused = AccessibilityMotion.shared.reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            MeshGradient(
                width: 3,
                height: 3,
                points: Self.points(at: time, moving: !paused),
                colors: self.palette
            )
        }
        .ignoresSafeArea()
    }

    /// Corners stay pinned to the window edges; the other points drift so the washes breathe.
    private static func points(at time: TimeInterval, moving: Bool) -> [SIMD2<Float>] {
        var points = Self.basePoints
        guard moving else { return points }

        for index in points.indices {
            let phase = Double(index) * 1.7
            let driftX = Float(sin(time * 0.45 + phase)) * 0.04
            let driftY = Float(cos(time * 0.38 + phase * 1.3)) * 0.04
            if points[index].x > 0, points[index].x < 1 { points[index].x += driftX }
            if points[index].y > 0, points[index].y < 1 { points[index].y += driftY }
        }
        return points
    }
}

// MARK: - HomeLoadingView

/// A specialized loading view for the home screen with skeleton sections.
@available(macOS 26.0, *)
struct HomeLoadingView: View {
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                ForEach(0 ..< 4, id: \.self) { index in
                    SkeletonSectionView()
                        .fadeIn(delay: Double(index) * 0.1)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
    }
}

#Preview {
    VStack {
        LoadingView("Loading your music...")
        Divider()
        LoadingView("Loading...", showSkeleton: true, skeletonSectionCount: 2)
    }
    .frame(width: 600, height: 800)
}
