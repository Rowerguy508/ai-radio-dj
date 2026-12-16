#!/usr/bin/env bash
# Tests for the mini preamble and clean-start scripts (ci-mini-preamble.sh, ci-mini-fresh-sims.sh,
# ci-mini-clean-finish.sh) and the MINI_FRESH_DD link in ci-selfhosted-prep.sh. Fake xcodebuild,
# xcrun/simctl and df on PATH, so it runs on ubuntu-latest with no Xcode. -Fry
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PRE="$SCRIPT_DIR/ci-mini-preamble.sh"
SIMS="$SCRIPT_DIR/ci-mini-fresh-sims.sh"
FIN="$SCRIPT_DIR/ci-mini-clean-finish.sh"
PREP="$SCRIPT_DIR/ci-selfhosted-prep.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/rt" "$tmp/ws/ios/AeroDJCore/.build"

cat > "$tmp/bin/xcodebuild" <<'INNER'
#!/usr/bin/env bash
[ "${1:-}" = "-version" ] || exit 1
printf 'Xcode 26.6\nBuild version 17F113\n'
INNER
cat > "$tmp/bin/xcrun" <<'INNER'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_SIMCTL_LOG:?}"
case "$*" in
  "simctl list runtimes")
    printf '== Runtimes ==\n'
    printf 'iOS 26.2 (26.2 - 23C54) - com.apple.CoreSimulator.SimRuntime.iOS-26-2\n'
    printf 'iOS 26.5 (26.5 - 23F77) - com.apple.CoreSimulator.SimRuntime.iOS-26-5\n'
    printf 'tvOS 26.2 (26.2 - 23K) - com.apple.CoreSimulator.SimRuntime.tvOS-26-2\n' ;;
  "simctl erase "*) [ "${FAKE_ERASE_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
INNER
cat > "$tmp/bin/df" <<'INNER'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
printf '/dev/disk1 999999999 0 %s 50%% /\n' $((20 * 1024 * 1024))
INNER
chmod +x "$tmp/bin/"*

export FAKE_SIMCTL_LOG="$tmp/simctl.log"
: > "$FAKE_SIMCTL_LOG"

run_pre() { # run_pre JOB [VAR=val...]
  local job=$1; shift
  rm -f "$tmp/env"
  env PATH="$tmp/bin:$PATH" HOME="$tmp/home" RUNNER_TEMP="$tmp/rt" GITHUB_ENV="$tmp/env" \
    GITHUB_WORKSPACE="$tmp/ws" RUNNER_NAME=claudio-mini GITHUB_SHA=feed0000 GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=1 \
    "$@" bash "$PRE" "$job" >"$tmp/out" 2>&1
}

# 1. Hosted: prints the labelled line, exports nothing.
run_pre runtime-mode RUNNER_ENV=github-hosted PR_HEAD_SHA=abc12345 || fail "hosted preamble exited non-zero: $(cat "$tmp/out")"
grep -q '^MINI-PREAMBLE runner=claudio-mini env=github-hosted job=runtime-mode head=abc12345 xcode=Xcode 26.6 Build version 17F113 runtime=iOS 26.2 .*iOS 26.5 ' "$tmp/out" \
  || fail "hosted preamble line wrong: $(cat "$tmp/out")"
grep -q tvOS "$tmp/out" && fail "runtime should list iOS runtimes only: $(cat "$tmp/out")"
[ -s "$tmp/env" ] && fail "hosted preamble must not write GITHUB_ENV: $(cat "$tmp/env")"

# 2. Head falls back to GITHUB_SHA when there is no PR head.
run_pre runtime-mode RUNNER_ENV=github-hosted PR_HEAD_SHA= || fail "fallback run failed"
grep -q ' head=feed0000 ' "$tmp/out" || fail "head should fall back to GITHUB_SHA: $(cat "$tmp/out")"

# 3. Missing xcodebuild/xcrun: prints unavailable, still exits 0.
rm -f "$tmp/env"
mkdir -p "$tmp/notools"
for t in bash env grep sed tr mktemp mkdir rm cat dirname; do ln -sf "$(command -v $t)" "$tmp/notools/$t"; done
env PATH="$tmp/notools" HOME="$tmp/home" RUNNER_ENV=github-hosted bash "$PRE" core-tests >"$tmp/out" 2>&1 || fail "preamble failed without Xcode tools: $(cat "$tmp/out")"
grep -q 'xcode=unavailable' "$tmp/out" || fail "missing xcodebuild should print unavailable: $(cat "$tmp/out")"
grep -q 'runtime=unavailable' "$tmp/out" || fail "missing xcrun should print unavailable: $(cat "$tmp/out")"

# 4. Self-hosted runtime-mode: fresh TMPDIR and fresh DerivedData recorded.
run_pre runtime-mode RUNNER_ENV=self-hosted PR_HEAD_SHA=abc12345 || fail "self-hosted preamble failed: $(cat "$tmp/out")"
fresh_tmp=$(sed -n 's/^TMPDIR=//p' "$tmp/env")
fresh_dd=$(sed -n 's/^MINI_FRESH_DD=//p' "$tmp/env")
[ -d "$fresh_tmp" ] || fail "fresh TMPDIR not created: $(cat "$tmp/env")"
case "$fresh_tmp" in "$tmp/rt"/mini-runtime-mode.*) ;; *) fail "fresh TMPDIR not under RUNNER_TEMP: $fresh_tmp" ;; esac
[ -d "$fresh_dd" ] || fail "fresh DerivedData not created: $(cat "$tmp/env")"
case "$fresh_dd" in "$tmp/home"/ci-dd/runtime-mode.42-1.*) ;; *) fail "fresh DerivedData name wrong: $fresh_dd" ;; esac
grep -q "^MINI_CLEAN_DD=$fresh_dd$" "$tmp/env" || fail "MINI_CLEAN_DD not recorded"
grep -q "^MINI_CLEAN_TMPDIR=$fresh_tmp$" "$tmp/env" || fail "MINI_CLEAN_TMPDIR not recorded"
grep -q '^DERIVED_DATA=' "$tmp/env" && fail "runtime-mode must leave DERIVED_DATA to the prep step"

# 5. prep links $DERIVED_DATA to the fresh dir when MINI_FRESH_DD is set, and to ci-dd/JOB otherwise.
dd="$tmp/ws/ios/build/DerivedData-runtime"
mkdir -p "$(dirname "$dd")"
env PATH="$tmp/bin:$PATH" HOME="$tmp/home" GITHUB_WORKSPACE="$tmp/ws" DERIVED_DATA="$dd" MINI_FRESH_DD="$fresh_dd" \
  bash "$PREP" runtime-mode >"$tmp/out" 2>&1 || fail "prep with MINI_FRESH_DD failed: $(cat "$tmp/out")"
[ "$(readlink "$dd")" = "$fresh_dd" ] || fail "prep should link to MINI_FRESH_DD, got $(readlink "$dd")"
env PATH="$tmp/bin:$PATH" HOME="$tmp/home" GITHUB_WORKSPACE="$tmp/ws" DERIVED_DATA="$dd" \
  bash "$PREP" runtime-mode >"$tmp/out" 2>&1 || fail "prep without MINI_FRESH_DD failed: $(cat "$tmp/out")"
[ "$(readlink "$dd")" = "$tmp/home/ci-dd/runtime-mode" ] || fail "prep without MINI_FRESH_DD should link ci-dd/JOB, got $(readlink "$dd")"
mkdir -p "$tmp/elsewhere"
env PATH="$tmp/bin:$PATH" HOME="$tmp/home" GITHUB_WORKSPACE="$tmp/ws" DERIVED_DATA="$dd" MINI_FRESH_DD="$tmp/elsewhere" \
  bash "$PREP" runtime-mode >"$tmp/out" 2>&1 || fail "prep with unexpected MINI_FRESH_DD failed"
[ "$(readlink "$dd")" = "$tmp/home/ci-dd/runtime-mode" ] || fail "prep should ignore an unexpected MINI_FRESH_DD"

# 6. Self-hosted device-build: DERIVED_DATA exported to a fresh dir.
run_pre device-build RUNNER_ENV=self-hosted || fail "device-build preamble failed: $(cat "$tmp/out")"
ddb=$(sed -n 's/^DERIVED_DATA=//p' "$tmp/env")
[ -d "$ddb" ] || fail "device-build fresh DERIVED_DATA missing: $(cat "$tmp/env")"
case "$ddb" in "$tmp/home"/ci-dd/device-build.42-1.*) ;; *) fail "device-build DerivedData name wrong: $ddb" ;; esac

# 7. Self-hosted core-tests: leftover .build removed.
mkdir -p "$tmp/ws/ios/AeroDJCore/.build"
run_pre core-tests RUNNER_ENV=self-hosted || fail "core-tests preamble failed: $(cat "$tmp/out")"
[ ! -e "$tmp/ws/ios/AeroDJCore/.build" ] || fail "core-tests should remove leftover .build"

# 8. Finish removes only the recorded fresh dirs.
touch "$fresh_tmp/x" "$fresh_dd/y"
mkdir -p "$tmp/keep"; touch "$tmp/keep/z"
env RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" MINI_CLEAN_TMPDIR="$fresh_tmp" MINI_CLEAN_DD="$fresh_dd" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
[ ! -e "$fresh_tmp" ] || fail "finish should remove fresh TMPDIR"
[ ! -e "$fresh_dd" ] || fail "finish should remove fresh DerivedData"
env RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" MINI_CLEAN_TMPDIR="$tmp/keep" MINI_CLEAN_DD="$tmp/home" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
[ -e "$tmp/keep/z" ] || fail "finish must not remove a path outside the mini- prefix"
[ -d "$tmp/home/ci-dd" ] || fail "finish must not remove HOME"

# 9. Fresh simulators: shuts down and erases each UDID; rejects junk; fails on erase error.
A=11111111-2222-3333-4444-555555555555
B=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE
: > "$FAKE_SIMCTL_LOG"
env PATH="$tmp/bin:$PATH" bash "$SIMS" "$A" "$B" >"$tmp/out" 2>&1 || fail "fresh sims failed: $(cat "$tmp/out")"
grep -q "simctl erase $A" "$FAKE_SIMCTL_LOG" || fail "did not erase $A"
grep -q "simctl erase $B" "$FAKE_SIMCTL_LOG" || fail "did not erase $B"
grep -q "simctl delete" "$FAKE_SIMCTL_LOG" && fail "must not delete simulators"
set +e
env PATH="$tmp/bin:$PATH" bash "$SIMS" "booted" >"$tmp/out" 2>&1; c=$?
env PATH="$tmp/bin:$PATH" FAKE_ERASE_FAIL=1 bash "$SIMS" "$A" >"$tmp/out" 2>&1; c2=$?
env PATH="$tmp/bin:$PATH" bash "$SIMS" >"$tmp/out" 2>&1; c3=$?
set -e
[ "$c" -ne 0 ] || fail "junk UDID should fail"
[ "$c2" -ne 0 ] || fail "erase failure should fail"
[ "$c3" -ne 0 ] || fail "no UDID should fail"

# 10. Workflow wiring: every job that can run on the mini calls the preamble right after checkout.
python3 - "$SCRIPT_DIR/../.." <<'PY' || fail "workflow wiring check failed"
import sys, os, yaml
root = sys.argv[1]
def steps(wf, job):
    d = yaml.safe_load(open(os.path.join(root, ".github/workflows", wf)))
    return d["jobs"][job]["steps"]
for wf, job, arg in [("ios.yml", "core-tests", "core-tests"), ("ios.yml", "device-build", "device-build"),
                     ("ios.yml", "runtime-mode", "runtime-mode"), ("ios.yml", "studio-screenshots", "studio-screenshots"),
                     ("mini-preflight.yml", "preflight", "mini-preflight")]:
    st = steps(wf, job)
    assert "actions/checkout" in st[0].get("uses", ""), (wf, job, "first step is not checkout")
    second = st[1]
    run = second.get("run", "")
    assert "ci-mini-preamble.sh" in run and arg in run, (wf, job, "preamble is not the step after checkout")
    assert second.get("env", {}).get("RUNNER_ENV") == "${{ runner.environment }}", (wf, job, "RUNNER_ENV")
print("wiring ok")
PY

echo "OK: mini preamble and clean-start script tests"
