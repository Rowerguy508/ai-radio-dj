#!/usr/bin/env bash
# Cases for select-privacy-manifest.sh against a temp TARGET_BUILD_DIR.
# A Release with no tester/owner/diag flag, including an unset
# SWIFT_ACTIVE_COMPILATION_CONDITIONS, swaps in the store manifest.
# Debug, and a tester/owner/diag flag in either variable, copy the tester
# manifest back over whatever is already bundled. When the host has no plutil
# (Linux), a stub on PATH lints and counts the collected-data array.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
IOS=$(cd "$SCRIPT_DIR/.." && pwd)
SELECT="$SCRIPT_DIR/select-privacy-manifest.sh"
TESTER="$IOS/AeroDJ/PrivacyInfo.xcprivacy"
STORE="$IOS/PrivacyManifests/AeroDJ-Store.xcprivacy"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! command -v plutil >/dev/null 2>&1; then
  mkdir -p "$tmp/bin"
  cat > "$tmp/bin/plutil" << 'EOF'
#!/usr/bin/env python3
"""Stand-in for plutil -lint and plutil -extract key raw -o - file."""
import plistlib
import sys

args = sys.argv[1:]
if args[:1] == ["-lint"] and len(args) == 2:
    with open(args[1], "rb") as fh:
        plistlib.load(fh)
    raise SystemExit(0)
if (
    len(args) >= 6
    and args[0] == "-extract"
    and args[1] == "NSPrivacyCollectedDataTypes"
    and args[2] == "raw"
    and args[3] == "-o"
    and args[4] == "-"
):
    with open(args[-1], "rb") as fh:
        data = plistlib.load(fh)
    types = data.get("NSPrivacyCollectedDataTypes")
    if not isinstance(types, list):
        print("missing")
    else:
        print(len(types))
    raise SystemExit(0)
sys.stderr.write("stub plutil: unsupported %r\n" % (args,))
raise SystemExit(1)
EOF
  chmod +x "$tmp/bin/plutil"
  export PATH="$tmp/bin:$PATH"
fi

pass=0

# run NAME keep|swap EXPECT [seed-store] ENV_ASSIGN...
# Default seed is the tester manifest. seed-store starts from the store file
# so a keep path has to copy the tester manifest back.
run() {
  local name=$1 mode=$2 expect=$3
  shift 3
  local seed="$TESTER"
  if [ "${1:-}" = "seed-store" ]; then
    seed="$STORE"
    shift
  fi
  local build="$tmp/build-$pass" log="$tmp/log" status=0
  mkdir -p "$build/AeroDJ.app"
  cp "$seed" "$build/AeroDJ.app/PrivacyInfo.xcprivacy"
  set +e
  env -u SWIFT_ACTIVE_COMPILATION_CONDITIONS -u OTHER_SWIFT_FLAGS \
    SRCROOT="$IOS" \
    TARGET_BUILD_DIR="$build" \
    UNLOCALIZED_RESOURCES_FOLDER_PATH="AeroDJ.app" \
    "$@" \
    bash "$SELECT" > "$log" 2>&1
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo "FAIL: $name (exit $status)" >&2
    cat "$log" >&2
    exit 1
  fi
  local dest="$build/AeroDJ.app/PrivacyInfo.xcprivacy"
  if [ "$mode" = keep ]; then
    if ! cmp -s "$TESTER" "$dest"; then
      echo "FAIL: $name (tester manifest was replaced)" >&2
      cat "$log" >&2
      exit 1
    fi
  elif [ "$mode" = swap ]; then
    if ! cmp -s "$STORE" "$dest"; then
      echo "FAIL: $name (store manifest was not installed)" >&2
      cat "$log" >&2
      exit 1
    fi
  else
    echo "FAIL: bad mode $mode" >&2
    exit 1
  fi
  if ! grep -qF -- "$expect" "$log"; then
    echo "FAIL: $name (missing '$expect')" >&2
    cat "$log" >&2
    exit 1
  fi
  pass=$((pass + 1))
  echo "ok: $name"
}

run "Debug keeps tester" keep \
  "privacy manifest: keeping tester (not Release)" \
  CONFIGURATION=Debug SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG

run "Release with AERODJ_TESTER_VOICE keeps tester" keep \
  "privacy manifest: keeping tester (tester/owner/diag flag)" \
  CONFIGURATION=Release SWIFT_ACTIVE_COMPILATION_CONDITIONS=AERODJ_TESTER_VOICE

run "Release with -DAERODJ_OWNER_AB in OTHER_SWIFT_FLAGS only keeps tester" keep \
  "privacy manifest: keeping tester (tester/owner/diag flag)" \
  CONFIGURATION=Release SWIFT_ACTIVE_COMPILATION_CONDITIONS=RELEASE OTHER_SWIFT_FLAGS=-DAERODJ_OWNER_AB

run "Release with SWIFT_ACTIVE_COMPILATION_CONDITIONS unset swaps in the store manifest" swap \
  "privacy manifest: store (Data Not Collected)" \
  CONFIGURATION=Release

run "plain Release with DEBUG_NONE swaps in the store manifest" swap \
  "privacy manifest: store (Data Not Collected)" \
  CONFIGURATION=Release SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG_NONE

run "Release with conditions unset and -DAERODJ_P0_DIAG only in OTHER_SWIFT_FLAGS keeps tester" keep \
  "privacy manifest: keeping tester (tester/owner/diag flag)" \
  CONFIGURATION=Release OTHER_SWIFT_FLAGS=-DAERODJ_P0_DIAG

run "tester Release restores the tester manifest over a store file" keep \
  "privacy manifest: keeping tester (tester/owner/diag flag)" \
  seed-store \
  CONFIGURATION=Release SWIFT_ACTIVE_COMPILATION_CONDITIONS=AERODJ_TESTER_VOICE

run "Debug restores the tester manifest over a store file" keep \
  "privacy manifest: keeping tester (not Release)" \
  seed-store \
  CONFIGURATION=Debug SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG

echo "OK: $pass select-privacy-manifest cases"
