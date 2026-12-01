#!/usr/bin/env bash
#
# package-release.sh - One-click optimized macOS build & DMG packaging script for Kaset+.
#
# Defaults to an optimized Apple Silicon (arm64) release build with dead-stripping,
# release symbol stripping, and LZFSE (ULFO) DMG compression. Pass --universal to
# build a universal (arm64 + x86_64) DMG instead.
#
# Usage:
#   Scripts/package-release.sh [options]
#
# Options:
#   --universal            Build universal binary (arm64 + x86_64)
#   --arch <arches>        Explicit arch list (default: arm64)
#   --test                 Run deterministic unit tests before building
#   --lto                  Enable ThinLTO (-Xswiftc -lto=llvm-thin)
#   --no-strip             Keep local/debug symbols in release binaries
#   --save-dsym            Save .dSYM bundles in .build/app/dSYMs before stripping
#   --signing <mode>       Signing mode: dev (default if cert exists, else adhoc), adhoc, or identity
#   --dmg-format <fmt>     DMG compression format: ULFO (default) or UDZO
#   --output <path>        Custom DMG output path (default: dist/kaset-v<version>-<arch>.dmg)
#   -h, --help             Show this help message

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

source "$ROOT/version.env"

ARCH_MODE="arm64"
ARCH_SLUG="arm64"
RUN_TESTS=0
ENABLE_LTO=0
STRIP_BINARIES=1
SAVE_DSYM=0
SIGNING_MODE="${KASET_SIGNING:-dev}"
DMG_FORMAT="${KASET_DMG_FORMAT:-ULFO}"
OUTPUT_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      ARCH_MODE="arm64 x86_64"
      ARCH_SLUG="universal"
      shift
      ;;
    --arch)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --arch requires a value." >&2
        exit 64
      fi
      ARCH_MODE="$2"
      ARCH_SLUG=$(echo "$2" | tr ' ' '-')
      shift 2
      ;;
    --test)
      RUN_TESTS=1
      shift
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
    --signing)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --signing requires a value (adhoc, dev, or identity)." >&2
        exit 64
      fi
      SIGNING_MODE="$2"
      shift 2
      ;;
    --dmg-format)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --dmg-format requires ULFO or UDZO." >&2
        exit 64
      fi
      DMG_FORMAT="$2"
      shift 2
      ;;
    --output)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --output requires a file path." >&2
        exit 64
      fi
      OUTPUT_PATH="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      exit 64
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Kaset+ is a native macOS 26 (SwiftUI/AppKit/WebKit) app and must be built on macOS." >&2
  echo "Run this script on a Mac running macOS 26+ with Xcode 26+, or trigger the GitHub Actions macos-26 workflow." >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "ERROR: Swift toolchain not found. Install Xcode 26+ and run 'xcode-select --install'." >&2
  exit 1
fi

echo "==> Environment"
sw_vers || true
swift --version

if [[ "$RUN_TESTS" == "1" ]]; then
  echo ""
  echo "==> Running unit tests (deterministic suite)"
  swift test -q --no-parallel --skip "KasetUITests|MusicIntentIntegrationTests|CanvasVideoViewTests"
fi

if [[ -z "$OUTPUT_PATH" ]]; then
  OUTPUT_PATH="$ROOT/dist/kaset-v${MARKETING_VERSION}-${ARCH_SLUG}.dmg"
fi

echo ""
echo "==> Building Kaset.app (v${MARKETING_VERSION}, arch: ${ARCH_MODE})"
BUILD_ARGS=(release --arch "$ARCH_MODE" --signing "$SIGNING_MODE")
if [[ "$ENABLE_LTO" == "1" ]]; then
  BUILD_ARGS+=(--lto)
fi
if [[ "$STRIP_BINARIES" == "0" ]]; then
  BUILD_ARGS+=(--no-strip)
fi
if [[ "$SAVE_DSYM" == "1" ]]; then
  BUILD_ARGS+=(--save-dsym)
fi

"$ROOT/Scripts/build-app.sh" "${BUILD_ARGS[@]}"

echo ""
echo "==> Verifying code signature"
codesign --verify --deep --strict "$ROOT/.build/app/Kaset.app"

echo ""
echo "==> Packaging DMG ($DMG_FORMAT)"
KASET_DMG_FORMAT="$DMG_FORMAT" "$ROOT/Scripts/create-dmg.sh" "$OUTPUT_PATH" "$ROOT/.build/app/Kaset.app"

SHA_FILE="${OUTPUT_PATH}.sha256"
(cd "$(dirname "$OUTPUT_PATH")" && shasum -a 256 "$(basename "$OUTPUT_PATH")") > "$SHA_FILE"

echo ""
echo "🎉 Optimized release ready!"
echo "   App:      $ROOT/.build/app/Kaset.app"
echo "   DMG:      $OUTPUT_PATH"
echo "   Checksum: $SHA_FILE"
