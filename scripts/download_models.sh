#!/usr/bin/env bash
# Fetch and verify the model files Vector needs. No sudo. Resumable. Idempotent.
#
#   scripts/download_models.sh              full set: 35B model + vision projector + 4B lite model
#   scripts/download_models.sh --lite       4B lite model only
#   scripts/download_models.sh --verify-only   hash what is on disk, download nothing, exit 1 on any problem
#   scripts/download_models.sh --with-voice    also report on the Parakeet speech model (see the hook below)
#
# Existing copies are found first (Hugging Face cache, app/models) and never downloaded again.
# Every file is checked against a pinned SHA-256 (the Hugging Face LFS oid, also confirmed by hashing the
# local files). A mismatch is an error: the file is left where it is and the script exits non-zero.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="${VECTOR_MODELS_DIR:-$APP_DIR/models}"
HF_CACHE="${HF_HUB_CACHE:-${HF_HOME:-$HOME/.cache/huggingface}/hub}"
HF_HOST="https://huggingface.co"

MODE=download; LITE=0; VOICE=0
for a in "$@"; do
  case "$a" in
    --lite) LITE=1 ;;
    --verify-only) MODE=verify ;;
    --with-voice) VOICE=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $a (try --help)" >&2; exit 64 ;;
  esac
done

# name | repo | bytes | sha256 | where  (where: "hf" = Hugging Face cache layout, "models" = app/models)
FULL_FILES=(
  "Qwen3.6-35B-A3B-Q4_K_M.gguf|lmstudio-community/Qwen3.6-35B-A3B-GGUF|21166757728|4ac6a06bce551257267f49ad2226f8671a22519ccc1a4dde9d5b433d1f2a410d|hf"
  "mmproj-Qwen3.6-35B-A3B-BF16.gguf|lmstudio-community/Qwen3.6-35B-A3B-GGUF|902822016|e5c205cec2fd28f66c3895e4040021ab994b860323c3db8531640305ff49b322|models"
)
LITE_FILES=(
  "Qwen3.5-4B-Q4_K_M.gguf|lmstudio-community/Qwen3.5-4B-GGUF|2707513696|25082a7dd3776cc3c741c6347d3bd04523f05796607b3fbc32fa3a25dfa1418c|hf"
)
if [ "$LITE" = 1 ]; then FILES=("${LITE_FILES[@]}"); else FILES=("${FULL_FILES[@]}" "${LITE_FILES[@]}"); fi

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
size_of()   { stat -f %z "$1"; }

# Print the path of an existing copy (following symlinks), or nothing.
find_existing() {
  local name="$1" repo="$2" where="$3" p
  if [ "$where" = models ]; then
    [ -f "$MODELS_DIR/$name" ] && echo "$MODELS_DIR/$name"
    return 0
  fi
  local dir="$HF_CACHE/models--${repo//\//--}/snapshots"
  for p in "$dir"/*/"$name"; do
    [ -e "$p" ] && { echo "$p"; return 0; }
  done
  return 0
}

fail=0
note_fail() { echo "  FAIL: $*" >&2; fail=1; }

# Check one file already on disk. Returns 0 only if size and SHA-256 both match.
verify_file() {
  local path="$1" bytes="$2" sha="$3" got
  local real; real="$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")"
  [ -L "$path" ] && real="$(readlink -f "$path" 2>/dev/null || python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$path")"
  local sz; sz="$(size_of "$real")"
  if [ "$sz" != "$bytes" ]; then echo "  size $sz, expected $bytes" >&2; return 1; fi
  echo "  hashing $(basename "$path") ($((sz / 1048576)) MiB) ..."
  got="$(sha256_of "$real")"
  if [ "$got" != "$sha" ]; then echo "  sha256 $got, expected $sha" >&2; return 1; fi
  return 0
}

# Download into the right place, resumable. Hugging Face files go in the cache layout
# (blobs/<sha256>, snapshots/<revision>/<name> -> ../../blobs/<sha256>) so other tools find them too.
download_file() {
  local name="$1" repo="$2" bytes="$3" sha="$4" where="$5" url tmp final
  url="$HF_HOST/$repo/resolve/main/$name"
  if [ "$where" = models ]; then
    mkdir -p "$MODELS_DIR"; tmp="$MODELS_DIR/$name.part"; final="$MODELS_DIR/$name"
  else
    local root="$HF_CACHE/models--${repo//\//--}"
    mkdir -p "$root/blobs"; tmp="$root/blobs/$sha.incomplete"; final="$root/blobs/$sha"
  fi
  local have=0; [ -f "$tmp" ] && have="$(size_of "$tmp")"
  local free_kb need_kb
  free_kb="$(df -k "$(dirname "$tmp")" | awk 'NR==2{print $4}')"
  need_kb=$(( (bytes - have) / 1024 + 1048576 ))   # the rest of the file plus 1 GiB spare
  if [ "$free_kb" -lt "$need_kb" ]; then
    echo "  not enough free disk: $((free_kb / 1048576)) GiB free, need about $((need_kb / 1048576)) GiB" >&2; return 1
  fi
  echo "  downloading $name ($((bytes / 1048576)) MiB, resuming from $((have / 1048576)) MiB) from $repo"
  curl -L -C - --fail --retry 5 --retry-delay 3 -o "$tmp" "$url"
  if ! verify_file "$tmp" "$bytes" "$sha"; then
    echo "  refusing the download: checksum mismatch. Partial file kept at $tmp (delete it to start over)." >&2; return 1
  fi
  mv "$tmp" "$final"
  if [ "$where" != models ]; then
    local rev; rev="$(curl -sL "$HF_HOST/api/models/$repo" | python3 -c 'import sys,json;print(json.load(sys.stdin)["sha"])')"
    [ -n "$rev" ] || { echo "  could not read the repository revision" >&2; return 1; }
    local snap="$HF_CACHE/models--${repo//\//--}/snapshots/$rev"
    mkdir -p "$snap" "$HF_CACHE/models--${repo//\//--}/refs"
    ln -sf "../../blobs/$sha" "$snap/$name"
    printf '%s' "$rev" > "$HF_CACHE/models--${repo//\//--}/refs/main"
  fi
}

echo "Vector models ($([ "$LITE" = 1 ] && echo lite || echo full), mode: $MODE)"
echo "  Hugging Face cache: $HF_CACHE"
echo "  Projector folder:   $MODELS_DIR"

for entry in "${FILES[@]}"; do
  IFS='|' read -r name repo bytes sha where <<<"$entry"
  echo "== $name"
  existing="$(find_existing "$name" "$repo" "$where")"
  if [ -n "$existing" ]; then
    echo "  found: $existing"
    if verify_file "$existing" "$bytes" "$sha"; then
      echo "  OK  sha256 $sha"
    else
      note_fail "$name does not match the pinned checksum; not touching it. Move it away and run again to fetch a good copy."
    fi
  elif [ "$MODE" = verify ]; then
    note_fail "$name is missing"
  else
    if download_file "$name" "$repo" "$bytes" "$sha" "$where"; then
      echo "  OK  downloaded and verified sha256 $sha"
    else
      note_fail "$name could not be downloaded and verified"
    fi
  fi
done

# ---- Parakeet speech model (HOOK, not wired to a download) ------------------------------------------
# The speech model is fetched by FluidAudio itself, not by this script: ParakeetTranscriber loads
# "FluidInference/parakeet-tdt-0.6b-v3-coreml" into
#   ~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3
# on the first `vector setup` (once, then offline). It is a Core ML bundle of many small files, not one GGUF,
# so there is no single checksum to pin here. If a pinned manifest is added later, verify it in this block.
PARAKEET_DIR="$HOME/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3"
if [ "$VOICE" = 1 ] || [ "$LITE" = 0 ]; then
  echo "== Parakeet speech model (managed by FluidAudio)"
  if [ -d "$PARAKEET_DIR" ]; then echo "  found: $PARAKEET_DIR (not checksummed here)"
  else echo "  not present yet: run 'vector setup' once with the network on; it downloads this model."; fi
fi

echo
if [ "$fail" = 0 ]; then echo "All requested model files verified."; else echo "Problems found (see FAIL lines above)." >&2; exit 1; fi
