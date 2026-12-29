import AppKit

// The app has two entry points: the window, and `--probe`, which mounts that window offscreen and
// prints what it shows. The probe — and `KasetHarness` with it — exists in debug builds only.
#if DEBUG
if KasetProbe.isRequested {
    MainActor.assumeIsolated {
        KasetProbe.runAndExit()
    }
}

#endif

KasetApp.main()
