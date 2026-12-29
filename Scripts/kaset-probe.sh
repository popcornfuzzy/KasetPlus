#!/bin/bash
#
# Runs Kaset's own window, offscreen, and prints what it shows.
#
# Nothing appears on screen: the process is `.prohibited` (it can never become the active app), its
# window is fully transparent and is never made key. Unlike the UI tests it needs no installed app, no
# accessibility permission and no free screen.
#
#   Scripts/kaset-probe.sh state
#   Scripts/kaset-probe.sh open library
#   Scripts/kaset-probe.sh ax playlistDetailView
#   Scripts/kaset-probe.sh press playlistDetailView.playButton
#   Scripts/kaset-probe.sh render /tmp/kaset.png
#   Scripts/kaset-probe.sh scenario feed          # exits non-zero on failure
#   Scripts/kaset-probe.sh design-system /tmp/ds.png dark  # design-system gallery offscreen
#
set -euo pipefail

cd "$(dirname "$0")/.."
swift build --product Kaset >/dev/null
exec ./.build/debug/Kaset --probe "$@"
