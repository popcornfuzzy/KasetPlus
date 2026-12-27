#if DEBUG
import AppKit
import SwiftUI

// MARK: - VocalBalancePreview

/// The vocal balance control, on screen, without a song.
///
/// The fullscreen player's right-edge pill and slider only show up once a track is playing and its
/// stems are ready, which makes the control awkward to look at while it is being designed.
/// `swift run Kaset --preview-vocals` opens a small window of the app's own `VocalBalanceView` over
/// a blurred stand-in for the player backdrop, with a driver for its states — off, download
/// progress, separating progress, active, error — and a live readout of the stem gains. The slider
/// is the real one: drag it, or double-click it to snap back to the original mix. Clicking the mic
/// button turns the balance on and off; clicking the exit button closes the window.
///
/// It needs no model, no stems and no network, and exits before `KasetApp.main()` builds any
/// service. Debug builds only, like `--probe`: `main.swift` compiles the branch out of a release app.
@MainActor
enum VocalBalancePreview {
    nonisolated static var isRequested: Bool {
        CommandLine.arguments.contains("--preview-vocals")
    }

    static func run() -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let delegate = VocalBalancePreviewDelegate()
        self.delegate = delegate
        application.delegate = delegate
        application.run()
        exit(0)
    }

    /// `NSApplication.delegate` is weak, so the delegate is kept here.
    private static var delegate: VocalBalancePreviewDelegate?
}

// MARK: - VocalBalancePreviewDelegate

@MainActor
private final class VocalBalancePreviewDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Vocal balance"
        window.contentMinSize = NSSize(width: 760, height: 540)
        window.contentView = NSHostingView(rootView: VocalBalancePreviewContent())
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.window = window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - VocalBalancePreviewContent

/// The states the control can be in, as the preview driver lists them.
private enum VocalBalancePreviewState: String, CaseIterable, Identifiable {
    case idle
    case downloading
    case paused
    case preparing
    case separating
    case holding
    case active
    case error

    var id: String { self.rawValue }

    var title: String {
        switch self {
        case .idle: "Off"
        case .downloading: "Downloading"
        case .paused: "Paused"
        case .preparing: "Preparing"
        case .separating: "Separating"
        case .holding: "Starting"
        case .active: "Active"
        case .error: "Error"
        }
    }

    /// Whether the state shows a progress number, so the driver offers a progress slider.
    var showsProgress: Bool {
        self == .downloading || self == .paused || self == .separating
    }
}

@MainActor
private struct VocalBalancePreviewContent: View {
    @State private var state: VocalBalancePreviewState = .active
    @State private var balance = VocalBalanceGains.original
    @State private var progress = 0.42
    /// Whether the model counts as installed: off shows the inline download notice.
    @State private var isModelInstalled = true
    @State private var showsDownloadPrompt = false
    @State private var downloadTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            self.backdrop
            HStack {
                self.driver
                Spacer(minLength: 0)
            }
            .padding(28)
        }
        .frame(minWidth: 760, minHeight: 540)
        // The same place the fullscreen player puts the control: the middle of the right edge.
        .overlay(alignment: .trailing) {
            VocalBalanceView(
                phase: self.phase,
                balance: self.$balance,
                isModelInstalled: self.isModelInstalled,
                isHoldingPlayback: self.state == .holding,
                errorMessage: self.state == .error ? "The audio stream could not be loaded." : nil,
                showsDownloadPrompt: self.$showsDownloadPrompt,
                onVocalTap: self.vocalTapped,
                onDownload: self.startDownload,
                onPauseDownload: {
                    withAnimation(.smooth(duration: 0.3)) { self.state = .paused }
                },
                onResumeDownload: {
                    withAnimation(.smooth(duration: 0.3)) { self.state = .downloading }
                },
                onClose: { NSApplication.shared.terminate(nil) }
            )
            .padding(.trailing, 18)
        }
        .onChange(of: self.state) { _, newState in
            switch newState {
            case .downloading:
                self.startDownloadProgress()
            default:
                self.downloadTask?.cancel()
                self.downloadTask = nil
            }
            self.showsDownloadPrompt = newState == .idle && !self.isModelInstalled
        }
        .onChange(of: self.isModelInstalled) { _, installed in
            self.showsDownloadPrompt = self.state == .idle && !installed
        }
    }

    private var phase: VocalSeparationService.Phase {
        switch self.state {
        case .idle, .error:
            .idle
        case .downloading:
            .downloadingModel(progress: self.progress)
        case .paused:
            .modelDownloadPaused(progress: self.progress)
        case .preparing:
            .preparingAudio
        case .separating:
            .separating(progress: self.progress)
        case .holding:
            .separating(progress: 0)
        case .active:
            .active
        }
    }

    /// The mic button: on and off at the ends, cancel in the middle, like the real control.
    private func vocalTapped() {
        withAnimation(.smooth(duration: 0.3)) {
            switch self.state {
            case .idle, .error:
                self.state = .active
            case .active, .downloading, .paused, .preparing, .separating, .holding:
                self.state = .idle
            }
        }
    }

    /// The notice's Download button: simulates the download filling the pill, then turns the
    /// balance on like a finished download would.
    private func startDownload() {
        self.showsDownloadPrompt = false
        withAnimation(.smooth(duration: 0.3)) {
            self.progress = 0.02
            self.state = .downloading
        }
    }

    /// Fills the pill while the state is downloading; Pause holds it at the current progress and
    /// Resume continues from there.
    private func startDownloadProgress() {
        self.downloadTask?.cancel()
        self.downloadTask = Task { @MainActor in
            while self.progress < 1, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self.state == .downloading else { return }
                self.progress = min(1, self.progress + 0.05)
            }
            guard !Task.isCancelled, self.state == .downloading else { return }
            withAnimation(.smooth(duration: 0.3)) {
                self.state = .active
            }
        }
    }

    private var balanceLabel: String {
        if abs(self.balance - VocalBalanceGains.original) < 0.005 {
            return "Original mix (50 / 50)"
        }
        let gains = VocalBalanceGains.gains(for: self.balance)
        return "Vocals \(Int((gains.vocals * 100).rounded()))% · Music \(Int((gains.music * 100).rounded()))%"
    }

    // MARK: - Driver

    private var driver: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Vocal balance")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                Text("The fullscreen player's right-edge control, without a song.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
            }

            Text("Drag the slider; double-click it to snap back to the original mix. The white dot marks the centre and hides while the slider rests on it.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340, alignment: .leading)

            Picker("State", selection: self.$state) {
                ForEach(VocalBalancePreviewState.allCases) { state in
                    Text(state.title).tag(state)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)

            Toggle("Model installed", isOn: self.$isModelInstalled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: 340, alignment: .leading)

            if self.state.showsProgress {
                HStack(spacing: 10) {
                    Text("Progress")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.8))
                    Slider(value: self.$progress, in: 0 ... 1)
                        .controlSize(.small)
                    Text(verbatim: "\(Int((self.progress * 100).rounded()))%")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 38, alignment: .trailing)
                }
                .frame(maxWidth: 340)
            }

            HStack(spacing: 10) {
                Text("Balance")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.8))
                Text(self.balanceLabel)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reset") {
                    withAnimation(.smooth(duration: 0.2)) {
                        self.balance = VocalBalanceGains.original
                    }
                }
                .controlSize(.small)
                .disabled(abs(self.balance - VocalBalanceGains.original) < 0.005)
            }
            .frame(maxWidth: 340)

            Text("With “Model installed” off, clicking the mic button shows the download notice beside the pill; its Download button fills the pill like the player bar's loading wash. Pause holds the download and Resume continues it.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340, alignment: .leading)

            Text("In the app the pill hides after three still seconds. In this window it always stays.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340, alignment: .leading)
        }
        .padding(20)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - Backdrop

    /// A blurred stand-in for the player's artwork backdrop, so the Liquid Glass has something to
    /// sit on.
    private var backdrop: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.42, green: 0.36, blue: 0.31),
                    Color(red: 0.28, green: 0.26, blue: 0.25),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Circle()
                .fill(Color(red: 0.85, green: 0.25, blue: 0.45).opacity(0.55))
                .frame(width: 460, height: 460)
                .offset(x: -260, y: -140)
            Circle()
                .fill(Color(red: 0.10, green: 0.35, blue: 0.75).opacity(0.5))
                .frame(width: 420, height: 420)
                .offset(x: 300, y: 190)
            Circle()
                .fill(Color(red: 0.95, green: 0.80, blue: 0.20).opacity(0.35))
                .frame(width: 320, height: 320)
                .offset(x: 40, y: 280)
        }
        .blur(radius: 70)
        .ignoresSafeArea()
    }
}
#endif
