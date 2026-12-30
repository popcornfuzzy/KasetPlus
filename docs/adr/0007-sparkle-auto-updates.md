# ADR-0007: Sparkle Auto-Updates

## Status

Accepted

## Context

Kaset is distributed outside the Mac App Store via GitHub Releases and Homebrew Cask. Users need a reliable way to receive updates without manually downloading new versions. The lack of automatic updates creates friction for users and delays security fixes and feature rollouts.

Requirements:
- **Non-App Store distribution**: App Store's built-in update mechanism is not available
- **User trust**: Updates must be cryptographically signed to prevent tampering
- **Seamless UX**: Updates should happen with minimal user intervention
- **macOS native**: The solution should follow Apple's design patterns
- **Sandbox compatible**: Must work with macOS app sandboxing

## Decision

We integrate [Sparkle 2.x](https://sparkle-project.org/) for automatic update checks and installation.

### Key Design Choices

1. **Sparkle 2.x via Swift Package Manager**
   - Modern Swift-compatible API
   - Supports sandboxed apps via XPC services
   - EdDSA (Ed25519) signatures for security
   - Automatic delta updates for bandwidth efficiency

2. **Appcast hosted on GitHub**
   - `appcast.xml` in repository root
   - Served via GitHub raw content
   - Updated by CI on each release

3. **EdDSA code signing**
   - Private key stored in GitHub Secrets
   - Public key embedded in app bundle
   - Signatures verified before installation

4. **User preferences**
   - Toggle for automatic checks (default: enabled)
   - Manual "Check for Updates..." menu item
   - Settings UI showing last check date

### Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                        KasetApp                              │
│  ┌─────────────────┐    ┌────────────────────────────────┐  │
│  │  UpdaterService │───▶│ SPUStandardUpdaterController   │  │
│  │  (@Observable)  │    │        (Sparkle)               │  │
│  └────────┬────────┘    └───────────────┬────────────────┘  │
│           │                             │                    │
│           ▼                             ▼                    │
│  ┌─────────────────┐    ┌────────────────────────────────┐  │
│  │GeneralSettings  │    │    Sparkle Update UI           │  │
│  │  View (Toggle)  │    │  (Download/Install dialogs)    │  │
│  └─────────────────┘    └────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────┘
                              │
                              ▼
              ┌───────────────────────────────┐
              │   GitHub (appcast.xml)        │
              │   https://raw.githubusercontent│
              │   .com/sozercan/kaset/main/   │
              │   appcast.xml                 │
              └───────────────────────────────┘
```

### Update Flow

1. **Background check** (on by default, once a day):
   - Sparkle fetches `appcast.xml` from GitHub
   - Compares version against current app version

2. **Background download** (no click):
   - A newer version downloads while the app runs, and its EdDSA signature is verified
   - Sparkle stages it for installation when the app quits

3. **Applying it**:
   - Kaset quitting installs the staged update, so the next launch is the new build
   - A reader who keeps Kaset open is offered the update by Sparkle's own window at the next
     check (see
     [Automatic Downloads and the Relaunch Offer](#automatic-downloads-and-the-relaunch-offer))

4. **Manual check** (Kaset → Check for Updates...):
   - User-initiated, so Sparkle shows its own dialog: "Install Update" when one exists, "You're up
     to date" (with version history) when none does

### Automatic Downloads and the Relaunch Offer

The workflow a reader gets without touching anything is: check daily, download in the background,
apply on the next launch, and offer a relaunch if they never quit.

- **Checks are on by default.** `SUEnableAutomaticChecks` being present in `Info.plist` is what
  keeps Sparkle from asking permission on first launch, and `SUScheduledCheckInterval` sets the
  once-a-day cadence. Both are in `Scripts/build-app.sh`, which is the plist the released app ships.
- **Downloads are on by default.** `SUAllowsAutomaticUpdates` permits automatic updates and
  `SUAutomaticallyUpdate` turns them on, so a version Sparkle finds downloads by itself, verifies,
  and stages for an install on quit. The plist value is only the default: once the reader unchecks
  "Automatically download and install updates in the future" in Sparkle's own alert, their choice is
  stored in user defaults and wins.
- **A background download shows no UI, and Sparkle offers it anyway.** The automatic update driver
  downloads, verifies and extracts silently, then installs on quit — which is the point, and also why
  a reader who keeps Kaset running for days stays on the old build. Sparkle answers that itself:
  after staging an update, its next check is due at
  `max(SUScheduledCheckInterval, SUScheduledImpatientCheckInterval)`, and that check presents the
  staged update in Sparkle's own ready-to-install window. Both keys are a day (`86400`), so an update
  a reader never quit for is offered at the next daily check.
- **The offer is the sidebar card** (see [ADR-0085](0085-sidebar-update-banner.md)): a small card in
  the navigation sidebar shows when an update is found and offers a restart once it is staged. The
  app keeps Sparkle's immediate-installation handler for that button and pauses Sparkle's delayed
  offer.
- **The earlier offer was Sparkle's window, not Kaset's.** An earlier draft put up its own "Update Ready"
  alert ten minutes after the download, taking control through
  `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`. It was cut. The prompt is
  Sparkle's to give; the custom one needed a `@State` mirror to dismiss, a wait for its sheet to
  detach before the app could quit (AppKit drops a termination asked for while a sheet is up, so
  Sparkle's installer waited for a process that never went away), and it stalled Sparkle's update
  cycle while it was on screen. Sparkle's own window needs none of that, and costs only that the
  offer arrives at the next check rather than ten minutes after the download.
- **The app's only hook is a log line.** `UpdateCycleLogger` reports the extraction through
  `DiagnosticsLogger`, and decides nothing.
- **The flow is verifiable without a click.** `Scripts/test-update-flow.sh` shortens
  `SUScheduledCheckInterval` to a second, waits for the extracted line, quits the throwaway app the
  way a reader quits, and requires the installed build to report its version when the run opens it
  again — so the install-on-quit path is verified, not just written.
- **Major upgrades and informational updates are unaffected.** Sparkle refuses to auto-download
  those, so they still ask before anything happens.

### Release Process

> The concrete pipeline is defined by [ADR-0019](0019-release-pipeline-and-appcast-publication.md),
> which keeps the feed out of the tag-push job: a release is built into a draft, and the feed is
> signed once that release is published, so an update is never advertised before its download URL
> is public.

1. Tag new version: `git tag v1.2.3`
2. CI builds, archives, and creates DMG, then opens a draft release with it
3. The release is published, which signs the DMG with the EdDSA key
4. CI updates `appcast.xml` with the new entry and commits it
5. Users receive the update on their next check

## Consequences

### Positive

- **Seamless updates**: Users receive updates automatically without visiting GitHub
- **Security**: EdDSA signatures prevent malicious update injection
- **Standard UX**: Sparkle is the de facto standard for macOS app updates
- **Delta updates**: Sparkle can generate deltas to reduce download size
- **Rollback support**: Users can skip versions if needed
- **No infrastructure cost**: Hosted entirely on GitHub

### Negative

- **Framework dependency**: Adds ~2MB to app size (Sparkle.framework)
- **Key management**: EdDSA private key must be secured in CI secrets
- **Manual appcast updates**: Initial setup requires manual appcast management
- **Sandbox complexity**: May require XPC entitlements for sandboxed installation

### Neutral

- **Info.plist configuration**: Requires `SUFeedURL`, `SUPublicEDKey` entries
- **Homebrew Cask**: Users installing via Cask may see duplicate update prompts

## Implementation Notes

### Required Info.plist Keys

```xml
<key>SUFeedURL</key>
<string>https://raw.githubusercontent.com/sozercan/kaset/main/appcast.xml</string>

<key>SUPublicEDKey</key>
<string>YOUR_BASE64_ENCODED_PUBLIC_KEY</string>

<key>SUEnableAutomaticChecks</key>
<true/>

<key>SUScheduledCheckInterval</key>
<integer>86400</integer>

<!-- The check after a staged update is due at max(check, impatient); a day means the
     offer to a reader who never quits arrives at the next daily check. -->
<key>SUScheduledImpatientCheckInterval</key>
<integer>86400</integer>

<!-- Permit automatic updates, and turn background downloads on by default. -->
<key>SUAllowsAutomaticUpdates</key>
<true/>
<key>SUAutomaticallyUpdate</key>
<true/>

<!-- Required because Kaset is sandboxed; see Sandboxed Installation below. -->
<key>SUEnableInstallerLauncherService</key>
<true/>
```

### Sandboxed Installation

Kaset runs in the sandbox (`com.apple.security.app-sandbox`), so Sparkle cannot install an update
from inside the app process: mounting the downloaded disk image and replacing a bundle under
`/Applications` are both outside what the sandbox permits. Sparkle hands the work to its
`Installer.xpc` service, which runs outside the sandbox, and talks to it over Mach services named
after the **host bundle identifier** — `<bundle id>-spki` for the installer connection and
`<bundle id>-spks` for installation status.

Two settings therefore have to line up, and when either is missing the failure looks identical:
the update downloads and then reports `An error occurred while launching the installer. Please try
again later.`

1. `SUEnableInstallerLauncherService` in `Info.plist` tells Sparkle to route installation through
the XPC service. Without it Sparkle tries to submit the installer job itself and the sandbox
refuses the authorization request (`Failed to gain authorization required to update target`).
2. `Kaset.entitlements` grants `com.apple.security.temporary-exception.mach-lookup.global-name` for
`<bundle id>-spks` and `<bundle id>-spki`. Without it the service is unreachable even when it is
enabled.

The service names embed the bundle identifier, so the entitlements file writes them as
`$(PRODUCT_BUNDLE_IDENTIFIER)`. Xcode expands that when it signs; `codesign` does not, which is why
`Scripts/build-app.sh` renders the file through `Scripts/generate-entitlements.sh` first. The
release workflow re-checks both the key and the rendered exceptions on the packaged app before it
publishes a DMG.

Sparkle's own helpers are re-signed by `Scripts/build-app.sh` with the Hardened Runtime option kept
and the Downloader service's entitlements preserved, following
[Sparkle's code signing instructions](https://sparkle-project.org/documentation/sandboxing/#code-signing).
Dropping that option changes the helpers' code requirements and is a `--deep`-style mistake that
only shows up at install time.

`Scripts/test-update-flow.sh` proves the whole path end to end on a developer machine: it builds two
versions of Kaset, serves a signed appcast on `localhost`, and lets the older build update itself.
See [testing.md](../testing.md#update-installation-sparkle).

#### Migration Note

The entitlement belongs to the **installed** build, not to the update: the running app is the one
that has to reach the installer service. Releases published before this was fixed (0.7, 0.7.1 and
0.8 — still the latest stable release) ship without it, so their copy of Kaset cannot install any
later update, including the first fixed one. Those users have to download that release from GitHub
once, after which automatic updates work again. This is worth a line in the release notes rather
than a silent dead end.

Checked against the published artifacts: the 0.8 DMG's app has no `SUEnableInstallerLauncherService`
and no `-spki`/`-spks` exceptions, and a build with that same configuration reproduces
`Failed to gain authorization required to update target` followed by
`An error occurred while launching the installer.` The 0.9 prereleases do carry both settings.

### Key Generation

```bash
# Generate EdDSA keypair (run once, store private key securely)
./DerivedData/.../SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys
```

### Signing a Release

```bash
./Tools/sign-update.sh ./build/Kaset-v1.2.3.dmg
```

## References

- [Sparkle Documentation](https://sparkle-project.org/documentation/)
- [Sparkle GitHub Repository](https://github.com/sparkle-project/Sparkle)
- [Apple Code Signing Guide](https://developer.apple.com/documentation/security/code_signing_services)
