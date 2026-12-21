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

# 6. Self-hosted device-build: exports MINI_FRESH_DD (not DERIVED_DATA, which the job-level env in
#    ios.yml would override), and prep links the workspace-relative DERIVED_DATA to it.
run_pre device-build RUNNER_ENV=self-hosted || fail "device-build preamble failed: $(cat "$tmp/out")"
ddb=$(sed -n 's/^MINI_FRESH_DD=//p' "$tmp/env")
[ -d "$ddb" ] || fail "device-build fresh MINI_FRESH_DD missing: $(cat "$tmp/env")"
case "$ddb" in "$tmp/home"/ci-dd/device-build.42-1.*) ;; *) fail "device-build DerivedData name wrong: $ddb" ;; esac
grep -q '^DERIVED_DATA=' "$tmp/env" && fail "device-build must not export DERIVED_DATA through GITHUB_ENV: $(cat "$tmp/env")"
grep -q "^MINI_CLEAN_DD=$ddb$" "$tmp/env" || fail "device-build MINI_CLEAN_DD not recorded: $(cat "$tmp/env")"
ddd="$tmp/ws/ios/build/DerivedData-device"
mkdir -p "$(dirname "$ddd")"
env PATH="$tmp/bin:$PATH" HOME="$tmp/home" GITHUB_WORKSPACE="$tmp/ws" DERIVED_DATA="$ddd" MINI_FRESH_DD="$ddb" \
  bash "$PREP" device-build >"$tmp/out" 2>&1 || fail "device-build prep with MINI_FRESH_DD failed: $(cat "$tmp/out")"
[ "$(readlink "$ddd")" = "$ddb" ] || fail "device-build prep should link DERIVED_DATA to MINI_FRESH_DD, got $(readlink "$ddd")"

# 7. Self-hosted core-tests: leftover .build removed.
mkdir -p "$tmp/ws/ios/AeroDJCore/.build"
run_pre core-tests RUNNER_ENV=self-hosted || fail "core-tests preamble failed: $(cat "$tmp/out")"
[ ! -e "$tmp/ws/ios/AeroDJCore/.build" ] || fail "core-tests should remove leftover .build"

# 8. Finish removes only the recorded fresh dirs.
touch "$fresh_tmp/x" "$fresh_dd/y"
mkdir -p "$tmp/keep"; touch "$tmp/keep/z"
env RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=1 MINI_CLEAN_TMPDIR="$fresh_tmp" MINI_CLEAN_DD="$fresh_dd" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
[ ! -e "$fresh_tmp" ] || fail "finish should remove fresh TMPDIR"
[ ! -e "$fresh_dd" ] || fail "finish should remove fresh DerivedData"
env RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" MINI_CLEAN_TMPDIR="$tmp/keep" MINI_CLEAN_DD="$tmp/home" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
[ -e "$tmp/keep/z" ] || fail "finish must not remove a path outside the mini- prefix"
[ -d "$tmp/home/ci-dd" ] || fail "finish must not remove HOME"

# 8b. Finish DerivedData: only this run's JOB.RUN_ID-RUN_ATTEMPT-XXXXXX dir under $HOME/ci-dd.
cidd="$tmp/home/ci-dd"
mkdir -p "$cidd/device-build" "$cidd/other" "$ddb"
touch "$cidd/device-build/keep" "$cidd/other/keep" "$cidd/keepfile" "$ddb/keep"
fin_dd() { # fin_dd MINI_CLEAN_DD
  env RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=1 MINI_CLEAN_DD="$1" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed on '$1': $(cat "$tmp/out")"
}
# Negative: empty path, $HOME/ci-dd and "$HOME/ci-dd/" (trailing slash), shared per-job dir,
# wrong run id, wrong attempt, short suffix, nested path, symlink with a fresh-looking name.
ln -sfn "$cidd/device-build" "$cidd/device-build.42-1.LLLLLL"
for bad in "" "$cidd" "$cidd/" "$cidd/device-build" "$cidd/other" "$cidd/keepfile" \
           "$cidd/device-build.99-1.ABCDEF" "$cidd/device-build.42-2.ABCDEF" \
           "$cidd/device-build.42-1.ABCDE" "$cidd/device-build.42-1.ABCDEF/sub" \
           "$cidd/device-build.42-1.LLLLLL"; do
  case "$bad" in *99-1*|*42-2*) mkdir -p "$bad" ;; esac
  fin_dd "$bad"
  [ -d "$cidd" ] || fail "finish removed $cidd (MINI_CLEAN_DD='$bad')"
  [ -e "$cidd/device-build/keep" ] || fail "finish removed shared $cidd/device-build (MINI_CLEAN_DD='$bad')"
  [ -e "$cidd/other/keep" ] || fail "finish removed $cidd/other (MINI_CLEAN_DD='$bad')"
  [ -e "$cidd/keepfile" ] || fail "finish removed $cidd/keepfile (MINI_CLEAN_DD='$bad')"
  [ -d "$ddb" ] || fail "finish removed the fresh device-build dir (MINI_CLEAN_DD='$bad')"
  case "$bad" in *99-1*|*42-2*) [ -d "$bad" ] || fail "finish removed another run's dir $bad" ;; esac
done
[ -L "$cidd/device-build.42-1.LLLLLL" ] || fail "finish removed a symlink"
rm -f "$cidd/device-build.42-1.LLLLLL"
# Positive: the recorded fresh device-build dir for this run is removed; the shared dir stays.
fin_dd "$ddb"
[ ! -e "$ddb" ] || fail "finish should remove this run's fresh device-build dir $ddb: $(cat "$tmp/out")"
[ -e "$cidd/device-build/keep" ] || fail "finish must keep shared $cidd/device-build"
# Positive without GITHUB_RUN_ID/GITHUB_RUN_ATTEMPT: the name pattern alone decides.
ok2="$cidd/studio-screenshots.7-3.Zz9abc"
mkdir -p "$ok2"
env -u GITHUB_RUN_ID -u GITHUB_RUN_ATTEMPT RUNNER_TEMP="$tmp/rt" HOME="$tmp/home" MINI_CLEAN_DD="$ok2" bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
[ ! -e "$ok2" ] || fail "finish should remove a well-named fresh dir when run id is unset: $(cat "$tmp/out")"

# 9. Fresh simulators: shuts down and erases each UDID; rejects junk; fails on erase error.
#    Linux has no /usr/bin/lockf, so a stand-in built on flock plays macOS lockf for the
#    mini-wide simulator lock (MINI_LOCKF). Each fake job's lock lives under its HOME.
cat > "$tmp/lockf" <<'INNER'
#!/usr/bin/env bash
# Test stand-in for macOS /usr/bin/lockf: lockf [-ks] [-t sec] file command...
while [ $# -gt 0 ]; do
  case "$1" in
    -k|-s) shift ;;
    -t) t=$2; shift 2 ;;
    *) break ;;
  esac
done
file=$1; shift
exec 9>>"$file"
if [ -n "${t:-}" ]; then flock -w "$t" -x 9 || exit 75; else flock -x 9 || exit 75; fi
exec "$@"
INNER
chmod +x "$tmp/lockf"
export LOCK="$SCRIPT_DIR/ci-mini-sim-lock.sh"
lk() { # lk RUN JOB cmd...  (runs a lock-aware command as one fake mini job, HOME=$tmp/home)
  local r=$1 j=$2; shift 2
  env PATH="$tmp/bin:$PATH" HOME="$tmp/home" MINI_LOCKF="$tmp/lockf" RUNNER_TEMP="$tmp/rt" \
    GITHUB_RUN_ID="$r" GITHUB_RUN_ATTEMPT=1 GITHUB_JOB="$j" "$@"
}
A=11111111-2222-3333-4444-555555555555
export A B=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE
: > "$FAKE_SIMCTL_LOG"
lk 42 runtime-mode bash "$SIMS" "$A" "$B" >"$tmp/out" 2>&1 || fail "fresh sims failed: $(cat "$tmp/out")"
grep -q "simctl erase $A" "$FAKE_SIMCTL_LOG" || fail "did not erase $A"
grep -q "simctl erase $B" "$FAKE_SIMCTL_LOG" || fail "did not erase $B"
grep -q "simctl delete" "$FAKE_SIMCTL_LOG" && fail "must not delete simulators"
grep -q '^MINI-LOCK acquired' "$tmp/out" || fail "fresh sims should take the simulator lock: $(cat "$tmp/out")"
lk 42 runtime-mode bash "$FIN" >"$tmp/out" 2>&1 || fail "finish failed"
grep -q '^MINI-LOCK released' "$tmp/out" || fail "finish should release the simulator lock: $(cat "$tmp/out")"
lk 42 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK free' || fail "lock should be free after finish"
set +e
lk 42 runtime-mode bash "$SIMS" "booted" >"$tmp/out" 2>&1; c=$?
lk 42 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK free' || fail "junk UDID must be refused before taking the lock"
lk 42 runtime-mode FAKE_ERASE_FAIL=1 bash "$SIMS" "$A" >"$tmp/out" 2>&1; c2=$?
lk 42 runtime-mode bash "$FIN" >"$tmp/out2" 2>&1
lk 42 runtime-mode bash "$SIMS" >"$tmp/out" 2>&1; c3=$?
set -e
[ "$c" -ne 0 ] || fail "junk UDID should fail"
[ "$c2" -ne 0 ] || fail "erase failure should fail"
[ "$c3" -ne 0 ] || fail "no UDID should fail"

# 9b. Simulator lock: two mini jobs pick the same "iPhone 16e" UDID; the second waits and, when
#     the wait runs out, refuses instead of erasing. The first job then fails, and its always()
#     cleanup (ci-mini-clean-finish.sh) releases the lock, so the second job can proceed.
: > "$FAKE_SIMCTL_LOG"
lk 101 runtime-mode GITHUB_ENV="$tmp/envA" bash "$SIMS" "$A" >"$tmp/outA" 2>&1 || fail "job A fresh sims failed: $(cat "$tmp/outA")"
grep -q '^MINI_SIM_LOCK_TOKEN=' "$tmp/envA" || fail "lock token not exported to GITHUB_ENV"
tokA=$(sed -n 's/^MINI_SIM_LOCK_TOKEN=//p' "$tmp/envA" | tail -n 1)
[ "$(grep -c "simctl erase $A" "$FAKE_SIMCTL_LOG")" = 1 ] || fail "job A should erase once"
set +e
lk 102 studio-screenshots MINI_SIM_LOCK_WAIT_SECONDS=5 bash "$SIMS" "$A" "$B" >"$tmp/outB" 2>&1; cb=$?
set -e
[ "$cb" -ne 0 ] || fail "job B should refuse while job A holds the simulator lock: $(cat "$tmp/outB")"
grep -q 'MINI-LOCK waiting for the mini simulator lock held by pid=.* run=101 .*job=runtime-mode' "$tmp/outB" || fail "job B should log that it waits and who holds the lock: $(cat "$tmp/outB")"
grep -q 'timed out after 5s waiting for the mini simulator lock' "$tmp/outB" || fail "job B should time out: $(cat "$tmp/outB")"
[ "$(grep -c "simctl erase $A" "$FAKE_SIMCTL_LOG")" = 1 ] || fail "job B must not erase the simulator job A is using"
grep -q "simctl erase $B" "$FAKE_SIMCTL_LOG" && fail "job B must not erase any simulator without the lock"
# Job B's cleanup must not release job A's lock.
lk 102 studio-screenshots bash "$FIN" >"$tmp/out" 2>&1
grep -q 'held by another job' "$tmp/out" || fail "another job's cleanup must not release the lock: $(cat "$tmp/out")"
lk 101 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK held by .*run=101' || fail "job A should still hold the lock"
# Job A fails; its always() cleanup releases the lock (token from GITHUB_ENV).
lk 101 runtime-mode MINI_SIM_LOCK_TOKEN="$tokA" bash "$FIN" >"$tmp/out" 2>&1 || fail "job A finish failed"
grep -q '^MINI-LOCK released' "$tmp/out" || fail "failed job A's cleanup should release the lock: $(cat "$tmp/out")"
lk 102 studio-screenshots MINI_SIM_LOCK_WAIT_SECONDS=5 GITHUB_ENV="$tmp/envB" bash "$SIMS" "$A" "$B" >"$tmp/outB" 2>&1 || fail "job B should get the lock after job A released it: $(cat "$tmp/outB")"
[ "$(grep -c "simctl erase $A" "$FAKE_SIMCTL_LOG")" = 2 ] || fail "job B should erase after getting the lock"
# Release without a token (fresh-sims step killed before exporting it) matches run, attempt and job.
lk 102 runtime-mode bash "$FIN" >"$tmp/out" 2>&1
grep -q 'held by another job' "$tmp/out" || fail "same run id but another job must not release the lock: $(cat "$tmp/out")"
lk 102 studio-screenshots bash "$FIN" >"$tmp/out" 2>&1
grep -q '^MINI-LOCK released' "$tmp/out" || fail "cleanup without a token should release its own job's lock: $(cat "$tmp/out")"

# 9c. Stale lock: the holder dies (job killed hard), so the lock is free and the next job takes it.
lk 201 runtime-mode bash "$SIMS" "$A" >"$tmp/out" 2>&1 || fail "stale setup failed: $(cat "$tmp/out")"
hp=$(sed -n 's/^pid=//p' "$tmp/home/ci-mini-sim.lock.owner")
[ -n "$hp" ] || fail "holder pid not recorded"
kill -9 "$hp" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$hp" 2>/dev/null || break; sleep 0.2; done
lk 201 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK stale' || fail "dead holder should show as stale: $(lk 201 runtime-mode bash "$LOCK" status)"
lk 202 studio-screenshots MINI_SIM_LOCK_WAIT_SECONDS=10 bash "$SIMS" "$A" >"$tmp/out" 2>&1 || fail "job after a dead holder should get the lock: $(cat "$tmp/out")"
grep -q 'stale simulator lock' "$tmp/out" || fail "taking over a dead holder's lock should be logged: $(cat "$tmp/out")"
lk 202 studio-screenshots bash "$FIN" >"$tmp/out" 2>&1
lk 202 studio-screenshots bash "$LOCK" status | grep -q '^MINI-LOCK free' || fail "lock should be free at the end"
# No lockf at all: refuse rather than erase unlocked.
: > "$FAKE_SIMCTL_LOG"
set +e
lk 203 runtime-mode MINI_LOCKF="$tmp/no-such-lockf" bash "$SIMS" "$A" >"$tmp/out" 2>&1; c4=$?
set -e
[ "$c4" -ne 0 ] || fail "missing lockf should fail"
grep -q "simctl erase" "$FAKE_SIMCTL_LOG" && fail "must not erase without the lock"

# 9d. The lock is taken in the pick step, before any simulator is selected or booted. Job A holds
#     it (as its pick step does); job B's pick step waits and, when the wait runs out, fails
#     without listing, picking or booting the shared simulator. Then B's always() cleanup runs:
#     B never got the lock, so it must not shut down A's simulator. A's cleanup holds the lock
#     and shuts down only A's own UDID, never "all", and releases the lock.
CLEAN="$SCRIPT_DIR/ci-selfhosted-cleanup.sh"
pick_step() { # pick_step: what the self-hosted pick step does first, then a pick and a boot
  bash "$LOCK" acquire || return 1
  xcrun simctl list devices available > /dev/null
  echo "PICKED $A"
  xcrun simctl boot "$A"
}
: > "$FAKE_SIMCTL_LOG"
lk 301 runtime-mode GITHUB_ENV="$tmp/envA" bash -c "$(declare -f pick_step); pick_step" >"$tmp/outA" 2>&1 || fail "job A pick step failed: $(cat "$tmp/outA")"
tokA=$(sed -n 's/^MINI_SIM_LOCK_TOKEN=//p' "$tmp/envA" | tail -n 1)
grep -q "simctl boot $A" "$FAKE_SIMCTL_LOG" || fail "job A should boot its simulator"
: > "$FAKE_SIMCTL_LOG"
set +e
lk 302 studio-screenshots MINI_SIM_LOCK_WAIT_SECONDS=5 bash -c "$(declare -f pick_step); pick_step" >"$tmp/outB" 2>&1; cb=$?
set -e
[ "$cb" -ne 0 ] || fail "job B pick step should fail while job A holds the lock: $(cat "$tmp/outB")"
grep -q 'timed out after 5s waiting for the mini simulator lock' "$tmp/outB" || fail "job B pick step should time out waiting: $(cat "$tmp/outB")"
grep -q 'PICKED' "$tmp/outB" && fail "job B must not pick while waiting for the lock"
[ ! -s "$FAKE_SIMCTL_LOG" ] || fail "job B must not list, pick or boot any simulator while job A holds the lock: $(cat "$FAKE_SIMCTL_LOG")"
# Job B never got the lock; its cleanup must not shut anything down.
lk 302 studio-screenshots PHONE_UDID="$A" PAD_UDID="$B" bash "$CLEAN" >"$tmp/out" 2>&1 || fail "job B cleanup failed: $(cat "$tmp/out")"
grep -q 'does not hold the mini simulator lock' "$tmp/out" || fail "cleanup of a job without the lock should say so: $(cat "$tmp/out")"
grep -q 'simctl shutdown' "$FAKE_SIMCTL_LOG" && fail "a job that never got the lock must not shut down another job's simulator: $(cat "$FAKE_SIMCTL_LOG")"
lk 301 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK held by .*run=301' || fail "job A should still hold the lock after job B's cleanup"
# Job A fails; its cleanup holds the lock, shuts down only its own UDID, then releases the lock.
lk 301 runtime-mode SIM_UDID="$A" bash "$CLEAN" >"$tmp/out" 2>&1 || fail "job A cleanup failed: $(cat "$tmp/out")"
grep -q "simctl shutdown $A" "$FAKE_SIMCTL_LOG" || fail "job A's cleanup should shut down its own simulator: $(cat "$FAKE_SIMCTL_LOG")"
grep -q 'simctl shutdown all' "$FAKE_SIMCTL_LOG" && fail "cleanup must not shut down all simulators"
lk 301 runtime-mode MINI_SIM_LOCK_TOKEN="$tokA" bash "$FIN" >"$tmp/out" 2>&1
grep -q '^MINI-LOCK released' "$tmp/out" || fail "job A's clean-finish should release the lock: $(cat "$tmp/out")"
# Re-entrant: the fresh-sims step of the job that holds the lock keeps it and erases.
lk 303 runtime-mode bash "$LOCK" acquire >"$tmp/out" 2>&1 || fail "acquire failed: $(cat "$tmp/out")"
lk 303 runtime-mode bash "$SIMS" "$A" >"$tmp/out" 2>&1 || fail "fresh sims by the lock holder failed: $(cat "$tmp/out")"
grep -q 'already holds the mini simulator lock' "$tmp/out" || fail "fresh sims should keep the lock the pick step took: $(cat "$tmp/out")"
lk 303 runtime-mode bash "$FIN" >"$tmp/out" 2>&1

# 9e. Hold tied to the job's lifetime, no time cap: when the job's runner process is gone, the
#     holder exits and the lock is free. No MAX_HOLD time cap remains in the lock script.
grep -q 'MAX_HOLD' "$LOCK" && fail "the lock must not be dropped by a time cap"
sleep 300 & jobpid=$!
lk 401 runtime-mode MINI_SIM_LOCK_JOB_PID="$jobpid" bash "$LOCK" acquire >"$tmp/out" 2>&1 || fail "acquire with job pid failed: $(cat "$tmp/out")"
grep -q "runner pid $jobpid" "$tmp/out" || fail "holder should record the job's runner pid: $(cat "$tmp/out")"
lk 401 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK held by .*run=401' || fail "lock should be held while the job lives"
kill "$jobpid" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  lk 401 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK free' && break
  sleep 0.3
done
lk 401 runtime-mode bash "$LOCK" status | grep -q '^MINI-LOCK free' || fail "lock should be free once the job's runner process is gone: $(lk 401 runtime-mode bash "$LOCK" status)"

# 9f. The wait deadline is strict: a waiting job gives up within the deadline plus a small margin.
lk 501 runtime-mode bash "$LOCK" acquire >"$tmp/out" 2>&1 || fail "acquire failed"
t0=$(date +%s)
set +e
lk 502 studio-screenshots MINI_SIM_LOCK_WAIT_SECONDS=4 bash "$LOCK" acquire >"$tmp/outB" 2>&1; cb=$?
set -e
el=$(( $(date +%s) - t0 ))
[ "$cb" -ne 0 ] || fail "waiting job should fail at the deadline"
[ "$el" -le 7 ] || fail "waiting job took ${el}s for a 4s deadline"
lk 501 runtime-mode bash "$FIN" >"$tmp/out" 2>&1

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
# device-build: self-hosted prep must relocate DerivedData (link to MINI_FRESH_DD), not only
# disk-check, and the preamble must not try to export DERIVED_DATA (job-level env wins).
db = steps("ios.yml", "device-build")
prep = [s for s in db if "ci-selfhosted-prep.sh" in s.get("run", "")]
assert len(prep) == 1, ("device-build", "expected one self-hosted prep step", len(prep))
assert prep[0].get("run", "").strip() == "ios/scripts/ci-selfhosted-prep.sh device-build", ("device-build prep", prep[0].get("run"))
assert prep[0].get("if") == "runner.environment == 'self-hosted'", ("device-build prep if", prep[0].get("if"))
pre = open(os.path.join(root, "ios/scripts/ci-mini-preamble.sh")).read()
assert "set_env DERIVED_DATA" not in pre, "preamble must not export DERIVED_DATA through GITHUB_ENV"
# Simulator lock: taken at the start of each pick step, before any simctl call in that step.
for job, pick in (("runtime-mode", "Boot an iPhone simulator"), ("studio-screenshots", "Pick iPhone (closed) and iPad (open) simulators")):
    st = steps("ios.yml", job)
    ps = [s for s in st if s.get("name") == pick]
    assert len(ps) == 1, (job, pick, "pick step not found")
    run = ps[0].get("run", "")
    assert "ci-mini-sim-lock.sh acquire" in run, (job, "pick step must take the simulator lock")
    assert '"${RUNNER_ENV:-}" = "self-hosted"' in run, (job, "lock only on self-hosted")
    assert ps[0].get("env", {}).get("RUNNER_ENV") == "${{ runner.environment }}", (job, "RUNNER_ENV")
    assert run.index("ci-mini-sim-lock.sh acquire") < run.index("simctl"), (job, "lock must be taken before any simctl call")
    assert run.index("ci-mini-sim-lock.sh acquire") < run.index("pick() {") if "pick() {" in run else True, (job, "lock before pick")
clean = open(os.path.join(root, "ios/scripts/ci-selfhosted-cleanup.sh")).read()
assert "simctl shutdown all" not in clean, "cleanup must not shut down all simulators"
# Simulator lock: runtime-mode and studio release it in their always() self-hosted cleanup.
for job in ("runtime-mode", "studio-screenshots"):
    st = steps("ios.yml", job)
    fin = [s for s in st if "ci-mini-clean-finish.sh" in s.get("run", "")]
    assert len(fin) == 1 and fin[0].get("if") == "always() && runner.environment == 'self-hosted'", (job, "clean-finish must be always() on self-hosted")
print("wiring ok")
PY

echo "OK: mini preamble and clean-start script tests"
