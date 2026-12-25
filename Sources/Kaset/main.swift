import AppKit

// The app has two entry points: the window, and `--probe`, which mounts that window offscreen and
// prints what it shows. The probe — and `KasetHarness` with it — exists in debug builds only.
#if DEBUG
if KasetProbe.isRequested {
    MainActor.assumeIsolated {
        KasetProbe.runAndExit()
    }
}

// The ranked cards, on screen, when the feed is not serving a chart shelf.
if ChartCardPreview.isRequested {
    MainActor.assumeIsolated {
        ChartCardPreview.run()
    }
}

// The vocal balance pill and slider, on screen, without a song: `swift run Kaset --preview-vocals`.
if VocalBalancePreview.isRequested {
    MainActor.assumeIsolated {
        VocalBalancePreview.run()
    }
}
#endif

KasetApp.main()
