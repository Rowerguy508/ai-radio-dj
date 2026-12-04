#!/usr/bin/env bash
# Tests ci-mini-route.sh and ci-mini-watchdog.sh (fake `gh`) and ci-mini-preflight.sh (fake df/xcode tools).
# Runs on ubuntu-latest in the "Mini route script tests" job (mini-route-selftest) of ios.yml;
# needs bash, jq, perl. Also covers ci-mini-watchdog.sh. -Atlas
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# ---- route: fake gh serves the preflight run list and jobs from fixtures ----
# FAKE_RUNS (workflow runs json), FAKE_JOBS (jobs json), FAKE_GH_FAIL=1 (every call fails),
# FAKE_THIS (this run's run_started_at). Every call is logged to $tmp/calls.
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_CALLS"
[ "${FAKE_GH_FAIL:-0}" = 1 ] && exit 1
case "$*" in
  *"-X POST"*"/rerun"*) exit 0 ;;
  *"run cancel"*) exit 0 ;;
  *"/workflows/"*"/runs?"*) cat "$FAKE_RUNS" ;;
  *"/actions/runs/"*"/jobs"*) cat "$FAKE_JOBS" ;;
  *"/actions/runs/"*) echo "$FAKE_THIS" ;;
esac
GH
chmod +x "$tmp/bin/gh"
export FAKE_CALLS="$tmp/calls"

runs() { # status conclusion run_started_at
  cat > "$tmp/runs.json" <<JSON
{"workflow_runs":[{"id":99,"status":"$1","conclusion":$2,"created_at":"$3","run_started_at":"$3"},
 {"id":50,"status":"completed","conclusion":"success","created_at":"2020-01-01T00:00:00Z","run_started_at":"2020-01-01T00:00:00Z"}]}
JSON
}
job() { # status conclusion okStepConclusion
  cat > "$tmp/jobs.json" <<JSON
{"jobs":[{"name":"Mini preflight watchdog","status":"in_progress","conclusion":null,"steps":[]},
 {"name":"Mini preflight (informational)","status":"$1","conclusion":$2,"steps":[
  {"name":"Verdict - mini healthy","conclusion":$3},{"name":"Verdict - mini unhealthy","conclusion":"skipped"}]}]}
JSON
}

route() { # env assignments...; prints the mini= value
  : > "$tmp/out"; : > "$tmp/calls"
  env PATH="$tmp/bin:$PATH" GITHUB_OUTPUT="$tmp/out" GH_REPO=o/r RUN_ID=1 RUN_ATTEMPT=1 HEAD_SHA=abc \
    FAKE_RUNS="$tmp/runs.json" FAKE_JOBS="$tmp/jobs.json" WAIT_SECONDS=2 POLL_SECONDS=1 "$@" \
    bash "$SCRIPT_DIR/ci-mini-route.sh" >/dev/null
  sed -n 's/^mini=//p' "$tmp/out"
}
expect() { [ "$1" = "$2" ] || fail "$3: expected $2, got $1"; }
T1=2026-12-02T10:00:00Z
T0=2026-12-02T09:00:00Z

runs completed '"success"' $T1; job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=true)" up "healthy preflight"
runs completed '"success"' $T1; job completed '"success"' '"skipped"'
expect "$(route MINI_ELIGIBLE=true)" down "unhealthy verdict"
runs completed '"failure"' $T1; job completed '"failure"' '"skipped"'
expect "$(route MINI_ELIGIBLE=true)" down "preflight job failed"
runs completed '"cancelled"' $T1; job completed '"cancelled"' 'null'
expect "$(route MINI_ELIGIBLE=true)" down "run cancelled by the watchdog (mini offline)"
runs in_progress null $T1; job queued null null
expect "$(route MINI_ELIGIBLE=true)" down "still queued at the deadline"
runs in_progress null $T1; job in_progress null null
expect "$(route MINI_ELIGIBLE=true)" down "preflight hung"
runs completed '"success"' $T1; echo '{"jobs":[]}' > "$tmp/jobs.json"
expect "$(route MINI_ELIGIBLE=true)" down "run completed with no preflight job"
runs completed '"success"' $T1; job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=false)" off "AERODJ_SELF_HOSTED=0 => route off (hosted)"
[ ! -s "$tmp/calls" ] || fail "AERODJ_SELF_HOSTED=0 must not call the API"

# Mirrors the job-level if in mini-preflight.yml (and MINI_ELIGIBLE in ios.yml).
# When the var is 0 the jobs must skip, not start and later be cancelled.
eligible() {
  # $1=AERODJ_SELF_HOSTED $2=AERODJ_MINI_STUDIO $3=event $4=head repo
  repo=${5:-Rowerguy508/ai-radio-dj}
  if { [ "$1" = 1 ] || [ "$2" = 1 ]; } && [ "$3" = pull_request ] && [ "$4" = "$repo" ]; then
    echo true
  else
    echo false
  fi
}
expect "$(eligible 0 "" pull_request Rowerguy508/ai-radio-dj)" false "AERODJ_SELF_HOSTED=0 skips preflight and watchdog"
expect "$(eligible 1 "" pull_request Rowerguy508/ai-radio-dj)" true "AERODJ_SELF_HOSTED=1 enables preflight"
expect "$(eligible 0 1 pull_request Rowerguy508/ai-radio-dj)" true "MINI_STUDIO=1 still enables preflight"
expect "$(eligible 1 "" push Rowerguy508/ai-radio-dj)" false "push is not eligible"
expect "$(eligible 1 "" pull_request fork/other)" false "fork PR is not eligible"
expect "$(route MINI_ELIGIBLE=true FAKE_GH_FAIL=1 WAIT_SECONDS=30)" down "API unreadable"
echo '{"workflow_runs":[]}' > "$tmp/runs.json"
expect "$(route MINI_ELIGIBLE=true)" down "no preflight run for this sha"
# re-run of ios.yml (attempt 2): an older preflight run is stale -> re-run it, never trust it
runs completed '"success"' $T0; job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=true RUN_ATTEMPT=2 FAKE_THIS=$T1)" down "stale verdict is not trusted"
grep -q -- "-X POST repos/o/r/actions/runs/99/rerun" "$tmp/calls" || fail "stale preflight must be re-run: $(cat "$tmp/calls")"
runs completed '"success"' $T1; job completed '"success"' '"success"'
expect "$(route MINI_ELIGIBLE=true RUN_ATTEMPT=2 FAKE_THIS=$T0)" up "fresh verdict on attempt 2"
grep -q "/rerun" "$tmp/calls" && fail "fresh preflight must not be re-run"

# ---- watchdog: cancels only when the preflight job has not completed ----
wd() { # env assignments...; prints cancel|none
  : > "$tmp/calls"
  env PATH="$tmp/bin:$PATH" GH_REPO=o/r RUN_ID=7 RUN_ATTEMPT=1 FAKE_JOBS="$tmp/jobs.json" \
    WAIT_SECONDS=2 POLL_SECONDS=1 "$@" bash "$SCRIPT_DIR/ci-mini-watchdog.sh" >/dev/null
  if grep -q "run cancel 7" "$tmp/calls"; then echo cancel; else echo none; fi
}
job queued null null
expect "$(wd)" cancel "queued preflight (mini offline) is cancelled"
job in_progress null null
expect "$(wd)" cancel "hung preflight is cancelled"
job completed '"success"' '"success"'
expect "$(wd)" none "finished preflight is left alone"
job completed '"success"' '"skipped"'
expect "$(wd)" none "unhealthy-but-finished preflight is left alone"
expect "$(wd FAKE_GH_FAIL=1)" cancel "unreadable API: cancel at the deadline (fail safe)"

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
