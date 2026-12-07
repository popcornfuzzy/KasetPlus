#!/usr/bin/env bash
#
# The unit suite, exactly as CI runs it.
#
# One place for the skip list and the retry: `tests.yml` and `release.yml` used to
# carry their own copies, and the two lists had already drifted. The excluded
# suites are environment-dependent and never gate a merge or a release
# (docs/testing.md); the integration job in `tests.yml` opts into them.
#
# Usage: Scripts/test.sh [extra swift test arguments]
set -uo pipefail

SKIP="KasetUITests|MusicIntentIntegrationTests|CanvasVideoViewTests|KaraokeLyricsPerformanceTests"
ATTEMPTS="${KASET_TEST_ATTEMPTS:-2}"

# The UI tests launch a separately built app bundle and so cannot import the app's module; they use a
# generated copy of AccessibilityID. Check it before the suite, because a stale copy is a UI test that
# looks up an identifier the app no longer sets (Tests/KasetUITests is not part of this package).
if ! Scripts/generate-ui-test-identifiers.sh --check; then
  echo "::error::Tests/KasetUITests/TestAccessibilityIdentifiers.swift is out of date."
  exit 1
fi

for attempt in $(seq 1 "$ATTEMPTS"); do
  echo "::group::swift test (attempt $attempt of $ATTEMPTS)"
  # The suite shares @MainActor singletons and waits on fixed timings, so it must
  # run serially. `swift test --help` reports `--no-parallel` as the default, but
  # running without it here executes in parallel and fails on tests that pass
  # alone — so it is always passed.
  if swift test -q --no-parallel --skip "$SKIP" "$@"; then
    echo "::endgroup::"
    exit 0
  fi
  echo "::endgroup::"
  if [ "$attempt" -lt "$ATTEMPTS" ]; then
    echo "::warning::Unit tests failed on attempt $attempt; retrying."
  fi
done

echo "::error::Unit tests failed on all $ATTEMPTS attempts."
exit 1
