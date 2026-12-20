#!/bin/bash
# Build app/build/Vector.app (Lara, the menu-bar app, LSUIElement) from the VectorApp product. The folder name and
# bundle id stay Vector (code name): privacy grants are keyed to them.
#
#   scripts/build_app.sh            debug build (reuses the shared build tree; default)
#   CONFIG=release scripts/build_app.sh
#   SIGN_IDENTITY=- scripts/build_app.sh      force ad-hoc signing
#   scripts/build_app.sh --launch-check       also launch it, wait for the status item, quit it
#
# Signing identity, first match wins:
#   1. $SIGN_IDENTITY ("-" means ad hoc)
#   2. the first line of scripts/signing-identity.local (git-ignored), e.g. Apple Development: Your Name (TEAMID)
#   3. the first "Apple Development" identity in the login keychain
#   4. ad hoc (privacy grants then do not survive a rebuild)
# Keep the same identity from build to build: macOS keys the privacy grants to bundle id + signing identity.
#
# Uses the one shared build path (.build-shared); never creates DerivedData or a second build tree.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${CONFIG:-debug}"
BUILD_PATH="$APP_DIR/.build-shared"
OUT="$APP_DIR/build/Vector.app"
LOCAL_IDENTITY_FILE="$APP_DIR/scripts/signing-identity.local"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$SIGN_IDENTITY"
elif [[ -s "$LOCAL_IDENTITY_FILE" ]]; then
  IDENTITY="$(head -n 1 "$LOCAL_IDENTITY_FILE")"
else
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE 's/^ *[0-9]+\) [0-9A-F]+ "(Apple Development: [^"]+)".*/\1/p' | head -n 1)"
  IDENTITY="${IDENTITY:--}"
fi
LAUNCH_CHECK=0
[[ "${1:-}" == "--launch-check" ]] && LAUNCH_CHECK=1

free_kb=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')
if (( free_kb < 1500000 )); then
  echo "build_app: only $((free_kb / 1024)) MB free on the Data volume; refusing to build (need 1.5 GB)" >&2
  exit 2
fi

cd "$APP_DIR"
echo "== swift build ($CONFIG) -> $BUILD_PATH"
swift build -c "$CONFIG" --build-path "$BUILD_PATH" --disable-index-store -j 4 --product VectorApp
BIN="$(swift build -c "$CONFIG" --build-path "$BUILD_PATH" --show-bin-path)/VectorApp"
[[ -x "$BIN" ]] || { echo "build_app: no binary at $BIN" >&2; exit 1; }

# Where the real bundle lives. macOS (tccd) takes the OUTERMOST directory named *.app on the executable's path for
# the app bundle when it looks up NSAppleEventsUsageDescription. Below a folder such as /Users/name.app (a home
# folder whose name ends in .app) it finds no usage string and refuses every Automation request without a dialog (-1743):
#   "Refusing TCCAccessRequestIndirect for service kTCCServiceAppleEvents and client /Users/name.app[0]
#    without NSAppleEventsUsageDescription key"
# So in that case the bundle is written to $VECTOR_INSTALL_DIR (default /Applications, as Lara.app) and build/Vector.app
# is a symlink to it; `open build/Vector.app` then runs the copy outside the *.app folder. Grants are keyed by
# bundle id + signing identity, not by path, so they carry over.
LINK=""
if [[ "$APP_DIR/" == *.app/* ]]; then
  INSTALL_DIR="${VECTOR_INSTALL_DIR:-/Applications}"
  [[ "$INSTALL_DIR/" == *.app/* ]] && { echo "build_app: VECTOR_INSTALL_DIR must not be inside a *.app folder" >&2; exit 2; }
  mkdir -p "$INSTALL_DIR" "$APP_DIR/build"
  LINK="$OUT"
  OUT="$INSTALL_DIR/Lara.app"
  echo "== $APP_DIR is inside a folder named *.app: installing to $OUT (build/Vector.app links to it)"
fi

echo "== bundle -> $OUT"
rm -rf "$OUT"
[[ -n "$LINK" ]] && { rm -rf "$LINK"; ln -s "$OUT" "$LINK"; }
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN" "$OUT/Contents/MacOS/Vector"
cp "$APP_DIR/AppResources/Info.plist" "$OUT/Contents/Info.plist"
printf 'APPL????' > "$OUT/Contents/PkgInfo"
# Icons (scripts/make_icons.swift draws them): the app icon and the menu-bar templates.
cp "$APP_DIR/Resources/AppIcon.icns" "$APP_DIR"/Resources/StatusIcon*.png "$OUT/Contents/Resources/"
# Finder and Spotlight show "Lara" in every language setting, also where the bundle folder is build/Vector.app.
cp -R "$APP_DIR/AppResources/en.lproj" "$OUT/Contents/Resources/"
# SwiftPM resource bundles, if any target ever gains one.
for b in "$(dirname "$BIN")"/*.bundle; do [[ -e "$b" ]] && cp -R "$b" "$OUT/Contents/Resources/"; done
plutil -lint "$OUT/Contents/Info.plist" >/dev/null

echo "== codesign"
ENT="$APP_DIR/AppResources/Vector.entitlements"
# Hardened runtime stays off for this local dev build (no notarisation; keeps attach/debug simple).
if [[ "$IDENTITY" != "-" ]] && security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\""; then
  codesign --force --timestamp=none --sign "$IDENTITY" --entitlements "$ENT" "$OUT"
  echo "signed with: $IDENTITY"
else
  [[ "$IDENTITY" == "-" ]] && echo "signing ad-hoc (permissions will not survive a rebuild)" \
    || echo "identity '$IDENTITY' not available; signing ad-hoc (permissions will not survive a rebuild)"
  codesign --force --sign - --entitlements "$ENT" "$OUT"
fi
codesign --verify --strict "$OUT"
codesign -dv "$OUT" 2>&1 | grep -E "Identifier|Authority=|Signature=" || true
echo "built: $OUT${LINK:+ (linked from $LINK)}"

if (( LAUNCH_CHECK )); then
  LOG="$APP_DIR/logs/app.log"
  mkdir -p "$APP_DIR/logs"
  before=$(wc -l < "$LOG" 2>/dev/null || echo 0)
  existing=" $(pgrep -f "$OUT/Contents/MacOS/Vector" | tr '\n' ' ')"
  # The app draws on the real screen (status item, first-launch permissions window): hold the screen lock.
  LOCK="$APP_DIR/tmp/screen.lock"
  mkdir -p "$APP_DIR/tmp"
  for i in $(seq 1 600); do mkdir "$LOCK" 2>/dev/null && break; sleep 2; (( i == 600 )) && { echo "screen lock busy" >&2; exit 3; }; done
  echo "build_app" > "$LOCK/owner"
  trap 'rm -f "$LOCK/owner"; rmdir "$LOCK" 2>/dev/null || true' EXIT
  echo "== launch check (VECTOR_APP_NO_START=1: no model server, no microphone)"
  open -n --env VECTOR_APP_NO_START=1 "$OUT"
  ok=0
  for _ in $(seq 1 40); do
    sleep 0.25
    if tail -n +"$((before + 1))" "$LOG" 2>/dev/null | grep -q "status item shown"; then ok=1; break; fi
  done
  tail -n +"$((before + 1))" "$LOG" 2>/dev/null | sed 's/^/  log: /'
  # Only the instance this check started; an instance the owner is running stays up.
  pid=""
  for p in $(pgrep -f "$OUT/Contents/MacOS/Vector" || true); do [[ "$existing" == *" $p "* ]] || pid=$p; done
  echo "pid: ${pid:-none}"
  [[ -n "$pid" ]] && kill -TERM "$pid" 2>/dev/null || true
  (( ok )) && echo "launch check: status item shown" || { echo "launch check: FAILED (no status item line in $LOG)" >&2; exit 1; }
fi
