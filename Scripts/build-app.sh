#!/usr/bin/env bash
# Build script to create Kaset.app bundle
# Based on Kuyruk/CodexBar packaging approach

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

# Values the caller exported have to win over Scripts/.env: that file exists to
# make local runs work without exporting anything, not to silently override an
# explicit choice. Scripts/generate-appcast.sh applies the same rule to the
# signing key. Without this, every caller that sets KASET_BUNDLE_ID or
# KASET_SU_FEED_URL (Scripts/test-update-flow.sh, for one) quietly builds against
# the local development values instead.
KASET_SIGNING_EXPORTED="${KASET_SIGNING:-}"
KASET_BUNDLE_ID_EXPORTED="${KASET_BUNDLE_ID:-}"
KASET_SU_FEED_URL_EXPORTED="${KASET_SU_FEED_URL:-}"
APP_IDENTITY_EXPORTED="${APP_IDENTITY:-}"
ARCHES_EXPORTED="${ARCHES:-}"
SPARKLE_PUBLIC_KEY_EXPORTED="${SPARKLE_PUBLIC_KEY:-}"
KASET_LTO_EXPORTED="${KASET_LTO:-}"
KASET_STRIP_BINARIES_EXPORTED="${KASET_STRIP_BINARIES:-}"
KASET_SAVE_DSYM_EXPORTED="${KASET_SAVE_DSYM:-}"

# Load optional local environment overrides (kept out of git).
if [[ -f "$ROOT/Scripts/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/Scripts/.env"
  set +a
fi

if [[ -n "$KASET_SIGNING_EXPORTED" ]]; then KASET_SIGNING="$KASET_SIGNING_EXPORTED"; fi
if [[ -n "$KASET_BUNDLE_ID_EXPORTED" ]]; then KASET_BUNDLE_ID="$KASET_BUNDLE_ID_EXPORTED"; fi
if [[ -n "$KASET_SU_FEED_URL_EXPORTED" ]]; then KASET_SU_FEED_URL="$KASET_SU_FEED_URL_EXPORTED"; fi
if [[ -n "$APP_IDENTITY_EXPORTED" ]]; then APP_IDENTITY="$APP_IDENTITY_EXPORTED"; fi
if [[ -n "$ARCHES_EXPORTED" ]]; then ARCHES="$ARCHES_EXPORTED"; fi
if [[ -n "$SPARKLE_PUBLIC_KEY_EXPORTED" ]]; then SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY_EXPORTED"; fi
if [[ -n "$KASET_LTO_EXPORTED" ]]; then KASET_LTO="$KASET_LTO_EXPORTED"; fi
if [[ -n "$KASET_STRIP_BINARIES_EXPORTED" ]]; then KASET_STRIP_BINARIES="$KASET_STRIP_BINARIES_EXPORTED"; fi
if [[ -n "$KASET_SAVE_DSYM_EXPORTED" ]]; then KASET_SAVE_DSYM="$KASET_SAVE_DSYM_EXPORTED"; fi

# Load version info
source "$ROOT/version.env"

# Parse optional flags while preserving positional `[release|debug]` compatibility.
CONF="release"
CONF_SET=0
ENABLE_LTO="${KASET_LTO:-0}"
STRIP_BINARIES="${KASET_STRIP_BINARIES:-1}"
SAVE_DSYM="${KASET_SAVE_DSYM:-0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    release|debug)
      CONF="$1"
      CONF_SET=1
      shift
      ;;
    --universal)
      ARCHES="arm64 x86_64"
      shift
      ;;
    --arch)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --arch requires a value (e.g., arm64, x86_64, or \"arm64 x86_64\")." >&2
        exit 64
      fi
      ARCHES="$2"
      shift 2
      ;;
    --signing)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --signing requires a value (adhoc, dev, or identity)." >&2
        exit 64
      fi
      KASET_SIGNING="$2"
      shift 2
      ;;
    --lto)
      ENABLE_LTO=1
      shift
      ;;
    --no-strip)
      STRIP_BINARIES=0
      shift
      ;;
    --save-dsym)
      SAVE_DSYM=1
      shift
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: Scripts/build-app.sh [release|debug] [options]

Options:
  --arch <arches>     Target architecture(s), e.g. "arm64" or "arm64 x86_64" (default: host arch, arm64 on Apple Silicon)
  --universal         Build a universal binary (arm64 + x86_64)
  --signing <mode>    Signing mode: adhoc, dev (default), or identity
  --lto               Enable ThinLTO (-Xswiftc -lto=llvm-thin) for release builds
  --no-strip          Skip stripping local/debug symbols from release binaries
  --save-dsym         Extract .dSYM bundles into .build/app/dSYMs before stripping
USAGE
      exit 0
      ;;
    *)
      if [[ "$CONF_SET" == "0" ]]; then
        CONF="$1"
        CONF_SET=1
        shift
      else
        echo "ERROR: Unknown argument: $1" >&2
        exit 64
      fi
      ;;
  esac
done

# Configuration
SIGNING_MODE=${KASET_SIGNING:-dev}
APP_NAME="Kaset"
# The one identifier Kaset ships under, and the only correct value for a build anyone
# installs. It ends up inside the app's code requirement - `codesign` records
# `identifier "<bundle id>"` - so a build with a different one (a different *case*
# counts: identifiers are case sensitive) has a different Keychain identity from the
# released app, and macOS asks for access to its own Keychain items again. Override it
# only for throwaway builds such as the Scripts/test-update-flow.sh harness.
CANONICAL_BUNDLE_ID="com.popcornfuzzy.Kaset"
BUNDLE_ID="${KASET_BUNDLE_ID:-$CANONICAL_BUNDLE_ID}"

# Ad-hoc signing has no stable requirement anyway, so a custom identifier costs nothing
# there; a certificate-signed build with the wrong identifier loses the "Always Allow"
# grant that the certificate was supposed to preserve.
if [[ "$SIGNING_MODE" != "adhoc" && "$BUNDLE_ID" != "$CANONICAL_BUNDLE_ID" ]]; then
  echo "WARN: building as '$BUNDLE_ID' instead of '$CANONICAL_BUNDLE_ID'."
  echo "      The bundle identifier is part of the code requirement, so this build has a"
  echo "      different Keychain identity from the app users install, and macOS will ask for"
  echo "      access to Kaset's Keychain items again. Only pass KASET_BUNDLE_ID for throwaway"
  echo "      builds. See docs/adr/0027-stable-code-signing-identity.md."
  echo ""
fi
SU_FEED_URL="${KASET_SU_FEED_URL:-https://raw.githubusercontent.com/popcornfuzzy/KasetPlus/main/appcast.xml}"
SU_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_KEY:-o1vx9iHiGFhq2hdvof0Zv1pxf3uQSBxwSCW4WBDk2Wo=}"
BUILD_DIR="$ROOT/.build/app"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

# Build for host architecture by default (arm64 on Apple Silicon); allow overriding via ARCHES or --universal.
ARCH_LIST=( ${ARCHES:-} )
if [[ ${#ARCH_LIST[@]} -eq 0 ]]; then
  HOST_ARCH=$(uname -m)
  case "$HOST_ARCH" in
    arm64) ARCH_LIST=(arm64) ;;
    x86_64) ARCH_LIST=(x86_64) ;;
    *) ARCH_LIST=("$HOST_ARCH") ;;
  esac
fi

SWIFT_BUILD_EXTRA_ARGS=()
if [[ "$CONF" == "release" ]]; then
  # Dead-strip unreferenced functions and data sections at link time.
  SWIFT_BUILD_EXTRA_ARGS+=(-Xlinker -dead_strip)
  if [[ "$ENABLE_LTO" == "1" ]]; then
    SWIFT_BUILD_EXTRA_ARGS+=(-Xswiftc -lto=llvm-thin)
  fi
fi

echo "🔨 Building $APP_NAME ($CONF) for ${ARCH_LIST[*]}..."
if [[ "$CONF" == "release" ]]; then
  echo "   Optimizations: dead_strip=on, lto=$([[ "$ENABLE_LTO" == "1" ]] && echo "thin" || echo "off"), strip=$([[ "$STRIP_BINARIES" == "1" ]] && echo "on" || echo "off")"
fi

# Clean previous build
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

# Build only the packaged app products (skips compiling the standalone api-explorer CLI).
# Cache SwiftPM bin paths per architecture in the parent shell (Bash 3.2 compatible).
BIN_DIR_ARM64=""
BIN_DIR_X86_64=""
BIN_DIR_OTHER=""
BIN_DIR_OTHER_ARCH=""

for ARCH in "${ARCH_LIST[@]}"; do
  echo "  → Building Kaset and KasetPresenceBridge for $ARCH..."
  swift build -c "$CONF" --arch "$ARCH" --product "$APP_NAME" \
    ${SWIFT_BUILD_EXTRA_ARGS[@]+"${SWIFT_BUILD_EXTRA_ARGS[@]}"}
  swift build -c "$CONF" --arch "$ARCH" --product KasetPresenceBridge \
    ${SWIFT_BUILD_EXTRA_ARGS[@]+"${SWIFT_BUILD_EXTRA_ARGS[@]}"}

  ARCH_BIN_DIR=$(swift build -c "$CONF" --arch "$ARCH" --show-bin-path | tail -n 1)
  case "$ARCH" in
    arm64) BIN_DIR_ARM64="$ARCH_BIN_DIR" ;;
    x86_64) BIN_DIR_X86_64="$ARCH_BIN_DIR" ;;
    *)
      BIN_DIR_OTHER_ARCH="$ARCH"
      BIN_DIR_OTHER="$ARCH_BIN_DIR"
      ;;
  esac
done

# Create app bundle structure
echo "📦 Creating app bundle..."
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"

build_bin_dir() {
  local arch="$1"
  local cached=""
  case "$arch" in
    arm64) cached="$BIN_DIR_ARM64" ;;
    x86_64) cached="$BIN_DIR_X86_64" ;;
    *)
      if [[ "$arch" == "$BIN_DIR_OTHER_ARCH" ]]; then
        cached="$BIN_DIR_OTHER"
      fi
      ;;
  esac
  if [[ -n "$cached" ]]; then
    echo "$cached"
    return 0
  fi

  # Fallback if called for an uncached architecture.
  swift build -c "$CONF" --arch "$arch" --show-bin-path | tail -n 1
}

# Build path helper
build_product_path() {
  local name="$1"
  local arch="$2"
  local bin_dir
  bin_dir=$(build_bin_dir "$arch")
  echo "${bin_dir}/${name}"
}

# Verify binary architectures
verify_binary_arches() {
  local binary="$1"; shift
  local expected=("$@")
  local actual
  actual=$(lipo -archs "$binary")
  for arch in "${expected[@]}"; do
    if [[ "$actual" != *"$arch"* ]]; then
      echo "ERROR: $binary missing arch $arch (have: ${actual})" >&2
      exit 1
    fi
  done
}

compile_asset_catalog() {
  local source_catalog="$1"
  local output_dir="$2"
  if [[ -d "$source_catalog" ]] && command -v actool &>/dev/null; then
    actool --compile "$output_dir" \
      --platform macosx \
      --minimum-deployment-target 26.0 \
      "$source_catalog" 2>/dev/null || true
  fi
}

# Strip debug and non-global symbols from release Mach-O executables before signing.
strip_release_binary() {
  local binary="$1"
  local name="$2"
  [[ "$CONF" == "release" && "$STRIP_BINARIES" == "1" ]] || return 0

  if [[ "$SAVE_DSYM" == "1" ]] && command -v dsymutil &>/dev/null; then
    mkdir -p "$BUILD_DIR/dSYMs"
    dsymutil "$binary" -o "$BUILD_DIR/dSYMs/${name}.dSYM" 2>/dev/null || true
  fi

  if command -v strip &>/dev/null; then
    local before_size after_size
    before_size=$(stat -f%z "$binary" 2>/dev/null || echo 0)
    strip -S -x "$binary"
    after_size=$(stat -f%z "$binary" 2>/dev/null || echo 0)
    if [[ "$before_size" -gt 0 && "$after_size" -gt 0 ]]; then
      echo "  → Stripped ${name}: $((before_size / 1024)) KB → $((after_size / 1024)) KB"
    fi
  fi
}

# Install binary (handles universal builds)
install_binary() {
  local name="$1"
  local dest="$2"
  local binaries=()
  for arch in "${ARCH_LIST[@]}"; do
    local src
    src=$(build_product_path "$name" "$arch")
    if [[ ! -f "$src" ]]; then
      echo "ERROR: Missing ${name} build for ${arch} at ${src}" >&2
      exit 1
    fi
    binaries+=("$src")
  done
  if [[ ${#ARCH_LIST[@]} -gt 1 ]]; then
    lipo -create "${binaries[@]}" -output "$dest"
  else
    cp "${binaries[0]}" "$dest"
  fi
  chmod +x "$dest"
  verify_binary_arches "$dest" "${ARCH_LIST[@]}"
  strip_release_binary "$dest" "$name"
}

# Copy executable
install_binary "$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# The Discord Rich Presence helper. It is a separate app bundle rather than a child process because
# a child inherits Kaset's sandbox and could not reach the Discord client's socket. Kaset launches
# this bundle itself with NSWorkspace: a sandboxed app may not register a launch agent, and the items
# it may register are sandboxed ones. See docs/adr/0039-discord-rich-presence.md.
BRIDGE_HELPER_NAME="KasetPresenceBridge"
BRIDGE_HELPER_APP="$APP_BUNDLE/Contents/Helpers/$BRIDGE_HELPER_NAME.app"
mkdir -p "$BRIDGE_HELPER_APP/Contents/MacOS"
install_binary "$BRIDGE_HELPER_NAME" "$BRIDGE_HELPER_APP/Contents/MacOS/$BRIDGE_HELPER_NAME"

cat > "$BRIDGE_HELPER_APP/Contents/Info.plist" <<BRIDGEHELPERPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${BRIDGE_HELPER_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}.PresenceBridge</string>
    <key>CFBundleName</key>
    <string>Kaset Presence Helper</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
BRIDGEHELPERPLIST

# Refuse to package a binary that predates the sources: a stale product from another
# build system is worse than a failed build, because the app silently runs old code.
STALE_SOURCE=$(find Sources -name '*.swift' -newer "$APP_BUNDLE/Contents/MacOS/$APP_NAME" -print -quit)
if [[ -n "$STALE_SOURCE" ]]; then
  echo "ERROR: Packaged binary is older than $STALE_SOURCE, so it does not contain the current sources." >&2
  exit 1
fi

# Generate Info.plist with build metadata
BUILD_TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>ar</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>kaset</string>
    <key>CFBundleIconName</key>
    <string>kaset</string>
    <key>NSAccentColorName</key>
    <string>AccentColor</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 popcornfuzzy. Based on Kaset, © 2025 Sertac Ozercan.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>LSUIElement</key>
    <false/>

    <!-- URL Scheme Registration -->
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
        <string>${BUNDLE_ID}</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>kaset</string>
            </array>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
        </dict>
    </array>

    <!-- Sparkle Auto-Update Configuration -->
    <key>SUFeedURL</key>
    <string>${SU_FEED_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${SU_PUBLIC_ED_KEY}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUScheduledCheckInterval</key>
    <integer>86400</integer>

    <!-- After staging a downloaded update Sparkle waits max(check, impatient) for its
         next check, and that check is the one that offers the update to a reader who
         never quit. A day, like the check: the offer lands at the next daily check.
         See docs/adr/0007-sparkle-auto-updates.md. -->
    <key>SUScheduledImpatientCheckInterval</key>
    <integer>86400</integer>
    <key>SUAllowsAutomaticUpdates</key>
    <true/>

    <!-- Every update Sparkle finds is downloaded in the background and installed when
         Kaset quits, so the next launch runs it. See
         docs/adr/0007-sparkle-auto-updates.md. -->
    <key>SUAutomaticallyUpdate</key>
    <true/>

    <!-- Kaset is sandboxed, so Sparkle has to install updates from outside the sandbox
         through its Installer service. Without this key the updater submits the installer
         job itself, which the sandbox refuses, and every update fails after downloading.
         See docs/adr/0007-sparkle-auto-updates.md. -->
    <key>SUEnableInstallerLauncherService</key>
    <true/>

    <!-- AppleScript Support -->
    <key>NSAppleScriptEnabled</key>
    <true/>
    <key>OSAScriptingDefinition</key>
    <string>Kaset.sdef</string>

    <!-- Google Cast discovery and audio streaming -->
    <key>NSLocalNetworkUsageDescription</key>
    <string>Kaset looks for Google Cast devices on your network and streams audio to the device you choose.</string>
    <!-- Required for the Core Audio process tap that captures playback while casting. Without this key
         macOS never prompts, and the tap runs but delivers silence. -->
    <key>NSAudioCaptureUsageDescription</key>
    <string>Kaset captures the audio it is playing so it can send it to the Google Cast device you choose.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_googlecast._tcp</string>
    </array>

    <!-- Build Metadata -->
    <key>KasetBuildTimestamp</key>
    <string>${BUILD_TIMESTAMP}</string>
    <key>KasetGitCommit</key>
    <string>${GIT_COMMIT}</string>
</dict>
</plist>
PLIST

# Create PkgInfo
echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

# Copy AppleScript definition
SDEF_PATH="$ROOT/Sources/Kaset/Resources/Kaset.sdef"
if [[ -f "$SDEF_PATH" ]]; then
  echo "📜 Copying AppleScript definition..."
  cp "$SDEF_PATH" "$APP_BUNDLE/Contents/Resources/Kaset.sdef"
fi

# Copy or generate app icon (.icon bundle for macOS 26+ Liquid Glass, .icns for CFBundleIconFile).
# Info.plist sets CFBundleIconFile=kaset, which LaunchServices resolves to kaset.icns (not kaset.png).
ICON_BUNDLE_SOURCE="$ROOT/Sources/Kaset/Resources/kaset.icon"
ICNS_SOURCE="$ROOT/Sources/Kaset/Resources/kaset.icns"
PNG_ICON_SOURCE="$ROOT/Sources/Kaset/Resources/kaset.png"

generate_icns_from_png() {
  local src_png="$1"
  local dest_icns="$2"
  command -v sips &>/dev/null && command -v iconutil &>/dev/null || return 1

  local tmp_dir iconset_dir
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/kaset-icon.XXXXXX")
  iconset_dir="$tmp_dir/kaset.iconset"
  mkdir -p "$iconset_dir"

  local sizes="16 32 128 256 512"
  for sz in $sizes; do
    local sz2x=$((sz * 2))
    sips -z "$sz" "$sz" "$src_png" --out "$iconset_dir/icon_${sz}x${sz}.png" >/dev/null 2>&1 || { rm -rf "$tmp_dir"; return 1; }
    sips -z "$sz2x" "$sz2x" "$src_png" --out "$iconset_dir/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1 || { rm -rf "$tmp_dir"; return 1; }
  done

  if iconutil -c icns "$iconset_dir" -o "$dest_icns" >/dev/null 2>&1; then
    rm -rf "$tmp_dir"
    return 0
  fi

  rm -rf "$tmp_dir"
  return 1
}

if [[ -d "$ICON_BUNDLE_SOURCE" ]]; then
  echo "🎨 Copying Liquid Glass .icon bundle..."
  cp -R "$ICON_BUNDLE_SOURCE" "$APP_BUNDLE/Contents/Resources/kaset.icon"
fi

if [[ -f "$ICNS_SOURCE" ]]; then
  echo "🎨 Copying app icon (kaset.icns)..."
  cp "$ICNS_SOURCE" "$APP_BUNDLE/Contents/Resources/kaset.icns"
elif [[ -f "$PNG_ICON_SOURCE" ]]; then
  if generate_icns_from_png "$PNG_ICON_SOURCE" "$APP_BUNDLE/Contents/Resources/kaset.icns"; then
    echo "🎨 Generated multi-resolution kaset.icns from kaset.png"
  else
    echo "WARN: iconutil/sips unavailable; falling back to kaset.png"
    cp "$PNG_ICON_SOURCE" "$APP_BUNDLE/Contents/Resources/kaset.png"
  fi
fi

# Compile asset catalog if actool is available
XCASSETS_PATH="$ROOT/Sources/Kaset/Resources/Assets.xcassets"
if [[ -d "$XCASSETS_PATH" ]] && command -v actool &>/dev/null; then
  echo "🎨 Compiling asset catalog..."
  compile_asset_catalog "$XCASSETS_PATH" "$APP_BUNDLE/Contents/Resources"
fi

# Embed Sparkle.framework
SPARKLE_FRAMEWORK=""
for arch in "${ARCH_LIST[@]}"; do
  CANDIDATE=$(build_product_path "" "$arch")
  CANDIDATE_DIR=$(dirname "$CANDIDATE")
  if [[ -d "$CANDIDATE_DIR/Sparkle.framework" ]]; then
    SPARKLE_FRAMEWORK="$CANDIDATE_DIR/Sparkle.framework"
    break
  fi
done

# Also check the default build path
if [[ -z "$SPARKLE_FRAMEWORK" ]] && [[ -d ".build/$CONF/Sparkle.framework" ]]; then
  SPARKLE_FRAMEWORK=".build/$CONF/Sparkle.framework"
fi

if [[ -n "$SPARKLE_FRAMEWORK" ]]; then
  echo "✨ Embedding Sparkle.framework..."
  cp -R "$SPARKLE_FRAMEWORK" "$APP_BUNDLE/Contents/Frameworks/"
  chmod -R a+rX "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true
else
  echo "WARN: Sparkle.framework not found in build output. Auto-updates will not work."
fi

# SwiftPM resource bundles are emitted next to the built binary
FIRST_ARCH="${ARCH_LIST[0]}"
BINARY_PATH=$(build_product_path "$APP_NAME" "$FIRST_ARCH")
PREFERRED_BUILD_DIR=$(dirname "$BINARY_PATH")
shopt -s nullglob
SWIFTPM_BUNDLES=("${PREFERRED_BUILD_DIR}/"*.bundle)
shopt -u nullglob
if [[ ${#SWIFTPM_BUNDLES[@]} -gt 0 ]]; then
  for bundle in "${SWIFTPM_BUNDLES[@]}"; do
    bundle_name=$(basename "$bundle")
    bundle_dest="$APP_BUNDLE/Contents/Resources/$bundle_name"
    echo "  → Copying resource bundle: $bundle_name"
    cp -R "$bundle" "$APP_BUNDLE/Contents/Resources/"
    # Resources live at the bundle root or under Contents/Resources, depending on the
    # build system that produced the bundle.
    for resources_root in "$bundle_dest" "$bundle_dest/Contents/Resources"; do
      if [[ -d "$resources_root/Assets.xcassets" ]] && command -v actool &>/dev/null; then
        echo "    ↳ Compiling bundle asset catalog"
        compile_asset_catalog "$resources_root/Assets.xcassets" "$resources_root"
        # Prune uncompiled source catalog once Assets.car has been generated.
        if [[ -f "$resources_root/Assets.car" ]]; then
          rm -rf "$resources_root/Assets.xcassets"
        fi
        break
      fi
    done
  done

  # Mirror the packaged localizations into the app's top-level Resources
  # directory so both the SwiftPM resource bundle and Bundle.main lookups can
  # resolve them. Kaset ships .lproj/Localizable.strings files; a string catalog
  # must not be added alongside them, because SwiftPM would then emit two build
  # tasks for the same output path.
  # See docs/adr/0016-strings-files-as-localization-source-of-truth.md.
  for bundle in "${SWIFTPM_BUNDLES[@]}"; do
    bundle_name=$(basename "$bundle")
    bundle_dest="$APP_BUNDLE/Contents/Resources/$bundle_name"

    # SwiftPM resource bundles either keep their resources at the bundle root
    # (classic .build layout) or under Contents/Resources (Swift Build layout).
    for resources_root in "$bundle_dest" "$bundle_dest/Contents/Resources"; do
      for lproj in "$resources_root"/*.lproj; do
        [[ -d "$lproj" ]] || continue
        lproj_name=$(basename "$lproj")
        echo "  → Copying localization: $lproj_name"
        mkdir -p "$APP_BUNDLE/Contents/Resources/$lproj_name"
        cp -R "$lproj/." "$APP_BUNDLE/Contents/Resources/$lproj_name/"
      done
    done
  done
fi

# Strip extended attributes to prevent AppleDouble (._*) files that break code sealing
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
find "$APP_BUNDLE" -name '._*' -delete 2>/dev/null || true

# Sign the app
echo "🔏 Signing app..."
if [[ "$SIGNING_MODE" == "adhoc" ]]; then
  SIGNING_IDENTITY="-"
  TIMESTAMP_ARG=""
  APP_HARDENED_RUNTIME=0
elif [[ "$SIGNING_MODE" == "dev" ]]; then
  # Use Apple Development certificate
  CODESIGN_HASH=$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | awk '{print $2}' || true)
  if [[ -z "$CODESIGN_HASH" ]]; then
    echo "WARN: No Apple Development certificate found. Falling back to ad-hoc signing."
    SIGNING_IDENTITY="-"
  else
    SIGNING_IDENTITY="$CODESIGN_HASH"
  fi
  TIMESTAMP_ARG=""
  APP_HARDENED_RUNTIME=0
else
  SIGNING_IDENTITY="${APP_IDENTITY:-Developer ID Application}"
  TIMESTAMP_ARG="--timestamp"
  APP_HARDENED_RUNTIME=1
fi

if [[ "$SIGNING_MODE" == "adhoc" ]]; then
  echo ""
  echo "WARN: signing ad-hoc. Every build gets a new code hash, so macOS asks for"
  echo "      Keychain access again after every install (Kaset's cookie archive and"
  echo "      Last.fm credentials). Sign with a certificate to avoid that:"
  echo "        KASET_SIGNING=dev Scripts/build-app.sh release          # local"
  echo "        KASET_SIGNING_P12=<base64 .p12> ... (CI secrets)        # workflow"
  echo "      See docs/adr/0027-stable-code-signing-identity.md."
  echo ""
fi

# codesign resolves an identity through the calling user's keychain search list. CI
# deliberately keeps the imported identity out of that list: Scripts/import-signing-identity.sh
# imports the .p12 into .build/signing.keychain-db so the build never touches the
# developer's own keychain. Without --keychain, codesign then reports
# "<hash>: no identity found" for an identity that `security find-identity <keychain>`
# lists happily, which is exactly how every signed CI build failed.
SIGNING_KEYCHAIN="${KASET_SIGNING_KEYCHAIN:-$ROOT/.build/signing.keychain-db}"

CODESIGN_ARGS=(--force --sign "$SIGNING_IDENTITY")
if [[ -n "$APP_IDENTITY_EXPORTED" && -f "$SIGNING_KEYCHAIN" ]]; then
  CODESIGN_ARGS+=(--keychain "$SIGNING_KEYCHAIN")
  echo "  → Identity from: $SIGNING_KEYCHAIN"
fi
if [[ -n "$TIMESTAMP_ARG" ]]; then
  CODESIGN_ARGS+=("$TIMESTAMP_ARG")
fi

# Only a Developer ID build enables the Hardened Runtime on the app itself: it is
# what a notarized build needs, while ad-hoc and development builds keep the
# signature they have always used.
APP_CODESIGN_ARGS=("${CODESIGN_ARGS[@]}")
if [[ "$APP_HARDENED_RUNTIME" == "1" ]]; then
  APP_CODESIGN_ARGS+=(--options runtime)
fi

# Sparkle ships its helpers ad-hoc signed with the Hardened Runtime enabled, and
# re-signing them without that option changes their code requirements. Sparkle's
# own instructions for re-signing the framework are followed here, including
# preserving the Downloader service's entitlements and avoiding --deep (which is
# what breaks sandboxed installation).
# https://sparkle-project.org/documentation/sandboxing/#code-signing
sign_sparkle_component() {
  local target="$1"
  shift
  if [[ -n "$TIMESTAMP_ARG" ]]; then
    codesign --force --options runtime --timestamp "$@" --sign "$SIGNING_IDENTITY" "$target"
  else
    codesign --force --options runtime "$@" --sign "$SIGNING_IDENTITY" "$target"
  fi
}

SPARKLE="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
  echo "  → Signing Sparkle.framework..."
  # Nested services and helper tools first, then the framework that contains them.
  if [[ -d "$SPARKLE/Versions/B/XPCServices/Installer.xpc" ]]; then
    sign_sparkle_component "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
  fi
  if [[ -d "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" ]]; then
    sign_sparkle_component --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
      || sign_sparkle_component "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
  fi
  if [[ -f "$SPARKLE/Versions/B/Autoupdate" ]]; then
    sign_sparkle_component "$SPARKLE/Versions/B/Autoupdate"
  fi
  if [[ -d "$SPARKLE/Versions/B/Updater.app" ]]; then
    sign_sparkle_component "$SPARKLE/Versions/B/Updater.app"
  fi
  sign_sparkle_component "$SPARKLE"
fi

# The helper is signed before the app, and deliberately without entitlements: signing it with
# Kaset.entitlements would put it inside the App Sandbox too, which is the one thing it must escape.
# It stays a nested bundle in Contents/Helpers, so the app's own signature covers its seal.
if [[ -d "$BRIDGE_HELPER_APP" ]]; then
  echo "  → Signing the Discord presence helper..."
  codesign "${APP_CODESIGN_ARGS[@]}" "$BRIDGE_HELPER_APP"
fi

# Sign the app bundle with entitlements. The bundled entitlements file uses
# $(PRODUCT_BUNDLE_IDENTIFIER), which Xcode expands but codesign does not, and
# Sparkle's Mach service exceptions are derived from the bundle identifier.
if [[ -f "$ROOT/Kaset.entitlements" ]]; then
  RENDERED_ENTITLEMENTS="$BUILD_DIR/Kaset.entitlements"
  "$ROOT/Scripts/generate-entitlements.sh" "$BUNDLE_ID" "$RENDERED_ENTITLEMENTS"
  codesign "${APP_CODESIGN_ARGS[@]}" --entitlements "$RENDERED_ENTITLEMENTS" "$APP_BUNDLE"
else
  codesign "${APP_CODESIGN_ARGS[@]}" "$APP_BUNDLE"
fi

APP_SIZE=$(du -sh "$APP_BUNDLE" 2>/dev/null | awk '{print $1}' || echo "unknown")

echo ""
echo "✅ Build complete!"
echo "📍 App location: $APP_BUNDLE ($APP_SIZE)"
echo "   Version: ${MARKETING_VERSION} (${BUILD_NUMBER})"
echo "   Commit:  ${GIT_COMMIT}"
echo "   Arches:  ${ARCH_LIST[*]}"
echo ""
echo "To run: open $APP_BUNDLE"
echo "To install: cp -r $APP_BUNDLE /Applications/"
