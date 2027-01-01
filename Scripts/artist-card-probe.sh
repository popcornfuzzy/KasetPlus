#!/bin/bash
#
# Shows the sidebar's artist card in a small window, so the native glass effect renders.
# No app data, no account, no network.
#
#   Scripts/artist-card-probe.sh [light|dark] [photo]
#
#   With no appearance, the window follows the device's current appearance.
#   photo: optional image file to use instead of the generated sample photo.
#
# To render to a PNG offscreen instead (glass material is not drawn offscreen):
#
#   Scripts/artist-card-probe.sh --png [output.png] [light|dark] [photo]
#
set -euo pipefail

cd "$(dirname "$0")/.."

swift build --product Kaset >/dev/null

if [ "${1:-}" = "--png" ]; then
    shift
    OUT="${1:-/tmp/artist-card-probe.png}"
    APPEARANCE="${2:-dark}"
    PHOTO="${3:-}"
    if [ -n "$PHOTO" ]; then
        ./.build/debug/Kaset --probe artist-card "$OUT" "$APPEARANCE" "$PHOTO"
    else
        ./.build/debug/Kaset --probe artist-card "$OUT" "$APPEARANCE"
    fi
    exit 0
fi

APPEARANCE="${1:-system}"
PHOTO="${2:-}"
if [ -n "$PHOTO" ]; then
    exec ./.build/debug/Kaset --probe artist-card-window "$APPEARANCE" "$PHOTO"
else
    exec ./.build/debug/Kaset --probe artist-card-window "$APPEARANCE"
fi
