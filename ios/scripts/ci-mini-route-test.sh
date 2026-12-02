#!/usr/bin/env bash
# Tests ci-mini-route.sh (fake `gh`) and ci-mini-preflight.sh (fake df/xcode tools).
# Runs on ubuntu-latest in the "Mini route" job; needs bash, jq, perl. -Atlas
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# ---- route: fake gh serves $FAKE_GH_JSON (or fails when FAKE_GH_FAIL=1) ----
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
[ "${FAKE_GH_FAIL:-0}" = 1 ] && exit 1
cat "$FAKE_GH_JSON"
GH
chmod +x "$tmp/bin/gh"

job() { # status conclusion okStepConclusion
  cat > "$tmp/jobs.json" <<JSON
{"jobs":[{"name":"AeroDJCore tests","status":"completed","conclusion":"failure","steps":[]},
 {"name":"Mini preflight (informational)","status":"$1","conclusion":$2,"steps":[
  {"name":"Verdict - mini healthy","conclusion":$3},{"name":"Verdict - mini unhealthy","conclusion":"skipped"}]}]}
JSON
}

route() { # env assignments...; prints the mini= value
  : > "$tmp/out"
  env PATH="$tmp/bin:$PATH" GITHUB_OUTPUT="$tmp/out" GH_REPO=o/r RUN_ID=1 RUN_ATTEMPT=1 \
    FAKE_GH_JSON="$tmp/jobs.json" WAIT_SECONDS=2 POLL_SECONDS=1 "$@" \
    bash "$SCRIPT_DIR/ci-mini-route.sh" >/dev/null
  sed -n 's/^mini=//p' "$tmp/out"
}
expect() { [ "$1" = "$2" ] || fail "$3: expected $2, got $1"; }

job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=true)" up "healthy preflight"
job completed '"success"' '"skipped"'
expect "$(route MINI_ELIGIBLE=true)" down "unhealthy verdict"
job completed '"failure"' '"skipped"'
expect "$(route MINI_ELIGIBLE=true)" down "preflight job failed"
job completed '"cancelled"' 'null'
expect "$(route MINI_ELIGIBLE=true)" down "preflight cancelled"
job queued null null
expect "$(route MINI_ELIGIBLE=true)" down "preflight still queued (mini offline)"
job in_progress null null
expect "$(route MINI_ELIGIBLE=true)" down "preflight hung"
job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=false)" off "not eligible never calls the API"
expect "$(route MINI_ELIGIBLE=true FAKE_GH_FAIL=1 WAIT_SECONDS=30)" down "API unreadable"
echo '{"jobs":[]}' > "$tmp/jobs.json"
expect "$(route MINI_ELIGIBLE=true)" down "preflight job missing"
# two pages: preflight on the second
printf '%s\n%s\n' '{"jobs":[{"name":"x","status":"completed","conclusion":"success","steps":[]}]}' \
  '{"jobs":[{"name":"Mini preflight (informational)","status":"completed","conclusion":"success","steps":[{"name":"Verdict - mini healthy","conclusion":"success"}]}]}' > "$tmp/jobs.json"
expect "$(route MINI_ELIGIBLE=true)" up "paginated"

# ---- preflight: fake df, xcode-select, xcodebuild, swift ----
mkdir -p "$tmp/home" "$tmp/Xcode"
cat > "$tmp/bin/df" <<'EOF2'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/d1 999 0 ${FAKE_FREE_KB:-67108864} 1% /"
EOF2
cat > "$tmp/bin/xcode-select" <<EOF2
#!/usr/bin/env bash
echo "$tmp/Xcode"
EOF2
cat > "$tmp/bin/xcodebuild" <<'EOF2'
#!/usr/bin/env bash
echo "Xcode ${FAKE_XCODE:-26.6}"; echo "Build version 1"
EOF2
cat > "$tmp/bin/swift" <<'EOF2'
#!/usr/bin/env bash
[ "${FAKE_SWIFT_FAIL:-0}" = 1 ] && exit 1
echo "Apple Swift version ${FAKE_SWIFT:-6.3} (swiftlang)"
EOF2
chmod +x "$tmp/bin/"*
pre() { # env assignments...; prints ok= value; the script itself must always exit 0
  : > "$tmp/out"
  env PATH="$tmp/bin:$PATH" HOME="$tmp/home" TMPDIR="$tmp" GITHUB_OUTPUT="$tmp/out" "$@" \
    bash "$SCRIPT_DIR/ci-mini-preflight.sh" >"$tmp/pre.log" 2>&1 || fail "preflight must never fail: $(cat "$tmp/pre.log")"
  sed -n 's/^ok=//p' "$tmp/out"
}
expect "$(pre)" true "healthy mini"
expect "$(pre FAKE_FREE_KB=$((7 * 1024 * 1024)))" false "7 GiB free"
expect "$(pre FAKE_FREE_KB=0)" false "0 GiB free"
expect "$(pre FAKE_XCODE=27.2)" false "wrong Xcode"
expect "$(pre FAKE_SWIFT=6.2)" false "wrong Swift"
expect "$(pre FAKE_SWIFT_FAIL=1)" false "swift --version fails (the 14:22 ET failure)"
expect "$(pre TMPDIR=$tmp/does-not-exist)" false "mktemp fails"
echo "ci-mini-route tests passed"
