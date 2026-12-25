import SwiftUI

/// The fullscreen lyrics panel's vocal balance control.
///
/// Off, it is a small capsule button. The first press asks to download the model — it is not
/// shipped with the app — and then separates the playing song, showing download and separation
/// progress, before the balance turns on. On, the button turns the balance off again and a slider
/// balances music (left) against vocals (right); the centre plays the song unchanged.
///
/// See docs/adr/0081-vocal-separation.md.
@available(macOS 26.0, *)
struct VocalBalanceControl: View {
    @Environment(VocalSeparationService.self) private var service
    @State private var showDownloadPrompt = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                if self.service.isActive {
                    self.slider
                }
                self.button
            }
            if let message = self.service.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 260, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Slider

    private var slider: some View {
        @Bindable var service = self.service
        return HStack(spacing: 6) {
            Image(systemName: "music.note")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityHidden(true)
            Slider(value: $service.balance, in: 0 ... 1)
                .controlSize(.small)
                .tint(.white)
                .frame(width: 150)
                .accessibilityLabel(String(localized: "Vocal balance"))
                .accessibilityIdentifier(AccessibilityID.FullscreenNowPlaying.vocalBalanceSlider)
            Image(systemName: "music.mic")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.28), in: Capsule())
    }

    // MARK: - Button

    private var button: some View {
        Button {
            if self.service.phase == .idle, !self.service.isModelInstalled {
                self.showDownloadPrompt = true
            } else {
                self.service.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                if self.service.isWorking {
                    SidebarSpinner(side: 11)
                    Text(self.workingLabel)
                    if let progress = self.workingProgress {
                        Text(verbatim: "\(Int((progress * 100).rounded()))%")
                            .monospacedDigit()
                    }
                } else {
                    Image(systemName: "music.mic")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Vocals")
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(self.service.isActive ? 0.42 : 0.28), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(self.helpText)
        .accessibilityLabel(self.accessibilityLabel)
        .accessibilityIdentifier(AccessibilityID.FullscreenNowPlaying.vocalBalanceButton)
        .alert(String(localized: "Download Vocal Separation Model?"), isPresented: self.$showDownloadPrompt) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Download")) {
                self.service.toggle()
            }
        } message: {
            Text("Vocal separation uses the HTDemucs model (about 200 MB). The download runs once and is kept on this Mac.")
        }
    }

    private var workingLabel: String {
        switch self.service.phase {
        case .downloadingModel:
            String(localized: "Downloading model…")
        case .preparingAudio:
            String(localized: "Preparing audio…")
        case .separating:
            String(localized: "Separating vocals…")
        case .idle, .active:
            String(localized: "Vocals")
        }
    }

    private var workingProgress: Double? {
        switch self.service.phase {
        case let .downloadingModel(progress), let .separating(progress):
            progress
        case .idle, .preparingAudio, .active:
            nil
        }
    }

    private var helpText: String {
        if self.service.isActive {
            return String(localized: "Turn vocal balance off")
        }
        if self.service.isWorking {
            return String(localized: "Cancel vocal separation")
        }
        if self.service.isModelInstalled {
            return String(localized: "Separate the vocals and music of this song")
        }
        return String(localized: "Download the model to separate vocals and music")
    }

    private var accessibilityLabel: String {
        if self.service.isActive {
            return String(localized: "Turn vocal balance off")
        }
        return String(localized: "Vocal balance")
    }
}
