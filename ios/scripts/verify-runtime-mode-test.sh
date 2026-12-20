#!/usr/bin/env bash
# Drives verify-runtime-mode.sh with a fake xcrun. A missing runtime line is polled;
# a wrong line fails on the first read; a dead process is reported without waiting out
# the deadline. Runs on Linux or macOS. -Atlas
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CHECK="$SCRIPT_DIR/verify-runtime-mode.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/state"
echo 0 > "$tmp/state/launches"
echo 0 > "$tmp/state/running"

# Per launch, $tmp/state/spec.N is:
#   live / testStation     first poll returns that mode
#   delay:MODE             first poll empty, second returns MODE
#   never                  no line, process stays up
#   die                    no line, process is gone
cat > "$tmp/bin/xcrun" << 'FAKE'
#!/usr/bin/env bash
state="${VERIFY_RUNTIME_FAKE_STATE:?}"
cmd=$2
case "$cmd" in
  terminate)
    if [ ! -f "$state/sticky" ]; then
      echo 0 > "$state/running"
    fi
    ;;
  install) ;;
  launch)
    echo 1 > "$state/running"
    n=$(cat "$state/launches")
    n=$((n + 1))
    echo "$n" > "$state/launches"
    printf '%s\n' "$*" > "$state/launch.$n"
    ;;
  spawn)
    tool=$4
    if [ "$tool" = "launchctl" ]; then
      if [ "$(cat "$state/running")" = "1" ]; then
        echo "123 0 com.aerodj.app"
      fi
      exit 0
    fi
    n=$(cat "$state/launches")
    if printf '%s\n' "$*" | grep -q -- '--last'; then
      echo "AeroDJ diagnostic"
      exit 0
    fi
    calls="$state/logcalls.$n"
    c=0
    if [ -f "$calls" ]; then
      c=$(cat "$calls")
    fi
    c=$((c + 1))
    echo "$c" > "$calls"
    spec=$(cat "$state/spec.$n")
    case "$spec" in
      delay:*)
        if [ "$c" -ge 2 ]; then
          echo "runtime mode: ${spec#delay:}"
        fi
        ;;
      never) ;;
      die) echo 0 > "$state/running" ;;
      *) echo "runtime mode: $spec" ;;
    esac
    ;;
  *) echo "fake xcrun: $*" >&2; exit 64 ;;
esac
FAKE
chmod +x "$tmp/bin/xcrun"
export PATH="$tmp/bin:$PATH"
export VERIFY_RUNTIME_FAKE_STATE="$tmp/state"

fail() { echo "FAIL: $*" >&2; exit 1; }

reset_state() {
  rm -f "$tmp/state"/launch.* "$tmp/state"/logcalls.* "$tmp/state"/spec.* "$tmp/state/sticky"
  echo 0 > "$tmp/state/launches"
  echo 0 > "$tmp/state/running"
}

# Cold first launch: the line is absent on the first read and present on the second.
# The other two checks answer on the first read. A wrong value is not waited out.
reset_state
echo 'delay:live' > "$tmp/state/spec.1"
echo 'testStation' > "$tmp/state/spec.2"
echo 'live' > "$tmp/state/spec.3"
out=$(RUNTIME_MODE_WAIT_SECONDS=10 "$CHECK" Debug.app Release.app UDID)
printf '%s\n' "$out" | grep -F "Debug, no argument: got 'runtime mode: live' after" >/dev/null \
  || fail "cold launch did not report the live line: $out"
printf '%s\n' "$out" | grep -F "Debug, -AeroDJTestStation YES: got 'runtime mode: testStation' after" >/dev/null \
  || fail "debug argument check missing: $out"
printf '%s\n' "$out" | grep -F "Release, -AeroDJTestStation YES: got 'runtime mode: live' after" >/dev/null \
  || fail "release check missing: $out"
printf '%s\n' "$out" | grep -F "PASS:" >/dev/null || fail "no PASS: $out"
calls=$(cat "$tmp/state/logcalls.1")
[ "$calls" = "2" ] || fail "cold launch polled $calls times, want 2"
calls=$(cat "$tmp/state/logcalls.2")
[ "$calls" = "1" ] || fail "a present line was polled $calls times"

# A wrong mode fails on the first sample.
reset_state
echo 'testStation' > "$tmp/state/spec.1"
set +e
bad=$(RUNTIME_MODE_WAIT_SECONDS=30 "$CHECK" Debug.app Release.app UDID 2>&1)
rc=$?
set -e
[ "$rc" = "1" ] || fail "wrong mode exited $rc: $bad"
printf '%s\n' "$bad" | grep -F "FAILED: Debug, no argument" >/dev/null || fail "wrong mode did not fail the first check: $bad"
printf '%s\n' "$bad" | grep -F "got 'runtime mode: testStation'" >/dev/null || fail "wrong mode was not reported: $bad"
calls=$(cat "$tmp/state/logcalls.1")
[ "$calls" = "1" ] || fail "wrong mode waited ($calls polls)"
[ ! -f "$tmp/state/logcalls.2" ] || fail "later checks ran after a wrong mode"

# No line, process still up: wait out the short deadline, then fail.
reset_state
echo 'never' > "$tmp/state/spec.1"
set +e
bad=$(RUNTIME_MODE_WAIT_SECONDS=3 "$CHECK" Debug.app Release.app UDID 2>&1)
rc=$?
set -e
[ "$rc" = "1" ] || fail "missing line exited $rc"
printf '%s\n' "$bad" | grep -F "got '<no runtime log line>' after" >/dev/null || fail "missing line got-line: $bad"
calls=$(cat "$tmp/state/logcalls.1")
[ "$calls" -ge 2 ] || fail "missing line was not polled ($calls)"

# Process gone: stop and say so, without burning the deadline.
reset_state
echo 'die' > "$tmp/state/spec.1"
set +e
bad=$(RUNTIME_MODE_WAIT_SECONDS=30 "$CHECK" Debug.app Release.app UDID 2>&1)
rc=$?
set -e
[ "$rc" = "1" ] || fail "dead process exited $rc"
printf '%s\n' "$bad" | grep -F "The app process exited before a runtime mode line was logged." >/dev/null \
  || fail "dead process diagnostic missing: $bad"
calls=$(cat "$tmp/state/logcalls.1")
[ "$calls" = "1" ] || fail "dead process kept polling ($calls)"

# Previous launch still present after 10s: fail before install/launch, do not wait out
# the runtime-line deadline.
reset_state
echo 1 > "$tmp/state/running"
: > "$tmp/state/sticky"
set +e
bad=$(RUNTIME_MODE_WAIT_SECONDS=30 "$CHECK" Debug.app Release.app UDID 2>&1)
rc=$?
set -e
[ "$rc" = "1" ] || fail "stuck previous launch exited $rc: $bad"
printf '%s\n' "$bad" | grep -F "FAILED: previous launch of com.aerodj.app was still running after 10s." >/dev/null \
  || fail "pre-launch timeout diagnostic missing: $bad"
launches=$(cat "$tmp/state/launches")
[ "$launches" = "0" ] || fail "pre-launch timeout still launched ($launches)"
[ ! -f "$tmp/state/logcalls.1" ] || fail "pre-launch timeout still read the runtime log"

# A huge bound is capped at 300. The lines are ready immediately, so this does not wait 300s.
reset_state
echo 'live' > "$tmp/state/spec.1"
echo 'testStation' > "$tmp/state/spec.2"
echo 'live' > "$tmp/state/spec.3"
out=$(RUNTIME_MODE_WAIT_SECONDS=99999 "$CHECK" Debug.app Release.app UDID 2>&1)
printf '%s\n' "$out" | grep -F "RUNTIME_MODE_WAIT_SECONDS 99999 capped at 300." >/dev/null \
  || fail "huge bound was not capped: $out"
printf '%s\n' "$out" | grep -F "runtime wait bound: 300s" >/dev/null \
  || fail "capped bound was not 300: $out"
printf '%s\n' "$out" | grep -F "PASS:" >/dev/null || fail "capped bound did not finish the checks: $out"

# 08 is eight seconds, not an octal error.
reset_state
echo 'live' > "$tmp/state/spec.1"
echo 'testStation' > "$tmp/state/spec.2"
echo 'live' > "$tmp/state/spec.3"
out=$(RUNTIME_MODE_WAIT_SECONDS=08 "$CHECK" Debug.app Release.app UDID 2>&1)
printf '%s\n' "$out" | grep -F "runtime wait bound: 8s" >/dev/null \
  || fail "leading zero was not decimal 8: $out"
printf '%s\n' "$out" | grep -F "PASS:" >/dev/null || fail "08 did not finish the checks: $out"
if printf '%s\n' "$out" | grep -F "value too great for base" >/dev/null; then
  fail "08 was read as octal: $out"
fi

# Not a whole number: fail before any launch.
reset_state
set +e
bad=$(RUNTIME_MODE_WAIT_SECONDS=90s "$CHECK" Debug.app Release.app UDID 2>&1)
rc=$?
set -e
[ "$rc" = "1" ] || fail "non-numeric bound exited $rc: $bad"
printf '%s\n' "$bad" | grep -F "FAILED: RUNTIME_MODE_WAIT_SECONDS must be a whole number of seconds, got '90s'." >/dev/null \
  || fail "non-numeric diagnostic missing: $bad"
launches=$(cat "$tmp/state/launches")
[ "$launches" = "0" ] || fail "non-numeric bound still launched ($launches)"

echo "OK: verify-runtime-mode waits only for a missing line"
