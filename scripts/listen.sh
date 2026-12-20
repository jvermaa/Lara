#!/usr/bin/env bash
# Push-to-talk check with the real microphone and hotkey: hold right Option, speak, release.
# Each transcript prints at once; ends after 3 utterances or 45 s; exit 0 only if a transcript was produced.
#
#   scripts/listen.sh              uses the built test bundle (builds it first if missing)
#   scripts/listen.sh --build      rebuild the test bundle first
#   VECTOR_VOICE_MANUAL_COUNT=5 VECTOR_VOICE_MANUAL_SECONDS=90 VECTOR_PTT_KEY=f13 scripts/listen.sh
#
# Needs Microphone and Input Monitoring for the terminal app. Offline; no model server involved.
set -uo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE="$APP_DIR/.build-shared/out/Products/Debug/VectorVoiceTests.xctest"
cd "$APP_DIR"

if [[ ! -d "$BUNDLE" || "${1:-}" == "--build" ]]; then
  echo "[listen] building the voice test bundle (one-time, a few minutes)..." >&2
  swift build --build-path .build-shared --disable-index-store -j 4 --build-tests >/dev/null 2>&1
  [[ -d "$BUNDLE" ]] || { echo "[listen] FAIL: build did not produce $BUNDLE" >&2; exit 1; }
fi
# A failure elsewhere in the shared build can stop SwiftPM before it signs this bundle; xctest then cannot load it.
codesign -v "$BUNDLE" >/dev/null 2>&1 || codesign -s - -f "$BUNDLE" >/dev/null 2>&1 \
  || { echo "[listen] FAIL: cannot sign $BUNDLE" >&2; exit 1; }

# Only the [listen] lines and a crash/failure line reach the terminal; xctest's own chatter is dropped.
VECTOR_VOICE_MANUAL=1 xcrun xctest -XCTest VectorVoiceTests.LivePushToTalkTests/testManualHoldToTalk "$BUNDLE" 2>&1 \
  | grep --line-buffered -E '^\[listen\]|error:|Fatal|crash|couldn.t be loaded'
status=${PIPESTATUS[0]}
exit "$status"
