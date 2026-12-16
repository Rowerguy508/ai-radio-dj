#!/usr/bin/env bash
# Proves that the launch argument changes the running dependency set in Debug,
# and that Release ignores it. Reads the app's own runtime log line, so the
# result comes from the running app, not from the build settings.
#
# A cold launch can log the line after a fixed sleep has already ended, so each
# launch polls `log show` until a `runtime mode:` line appears or the deadline
# passes. A line that is present but wrong fails at once. Only a missing line waits.
#
# Usage: verify-runtime-mode.sh <Debug AeroDJ.app> <Release AeroDJ.app> <simulator UDID>
# RUNTIME_MODE_WAIT_SECONDS (default 60, maximum 300) bounds how long a missing line
# is waited on. A non-number fails. Leading zeros are decimal, so 08 is 8 seconds.
set -euo pipefail

DEBUG_APP="$1"
RELEASE_APP="$2"
UDID="$3"
BUNDLE_ID="com.aerodj.app"
RUNTIME_MODE_GOT=""
RUNTIME_MODE_WAITED=0
RUNTIME_MODE_EXITED=""

# Empty means 60. Digits only; strip leading zeros and force base 10 so 08 is 8,
# not an octal error. Above 300 is capped. Anything else fails before a launch.
resolve_wait_seconds() {
  local raw stripped value
  raw=${RUNTIME_MODE_WAIT_SECONDS-}
  if [ -z "$raw" ]; then
    echo 60
    return 0
  fi
  case $raw in
    *[!0-9]*)
      echo "FAILED: RUNTIME_MODE_WAIT_SECONDS must be a whole number of seconds, got '${raw}'." >&2
      return 1
      ;;
  esac
  stripped=$raw
  while [ "${stripped#0}" != "$stripped" ]; do
    stripped=${stripped#0}
  done
  if [ -z "$stripped" ]; then
    stripped=0
  fi
  value=$((10#$stripped))
  if [ "$value" -gt 300 ]; then
    echo "RUNTIME_MODE_WAIT_SECONDS ${raw} capped at 300." >&2
    value=300
  fi
  echo "$value"
}

WAIT_SECONDS=$(resolve_wait_seconds) || exit 1
echo "runtime wait bound: ${WAIT_SECONDS}s" >&2

# True when launchd still has this app. A finished process must not burn the deadline.
# Read the list first, then grep. A pipe into `grep -q` under `pipefail` can look
# like "not running" when launchctl is still writing (SC2337).
app_is_running() {
  local listed
  listed=$(xcrun simctl spawn "$UDID" launchctl list 2>/dev/null || true)
  grep -F -q -- "$BUNDLE_ID" <<< "$listed"
}

# Install and launch an app. Sets RUNTIME_MODE_GOT to the last `runtime mode:` line
# from this launch (empty if none), RUNTIME_MODE_WAITED to seconds spent polling,
# and RUNTIME_MODE_EXITED to 1 if the process exited before any line.
runtime_mode() {
  local app="$1"
  shift
  local since deadline now line mode waited start_epoch n
  RUNTIME_MODE_GOT=""
  RUNTIME_MODE_WAITED=0
  RUNTIME_MODE_EXITED=""
  mode=""
  # The previous launch must be gone before `since` is recorded, or its line can
  # satisfy this check. simctl terminate returns when it has asked launchd to stop;
  # wait until the job is actually absent (bounded) before install and launch.
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
  n=0
  while app_is_running; do
    if [ "$n" -ge 10 ]; then
      echo "FAILED: previous launch of $BUNDLE_ID was still running after 10s. Not starting the next check."
      echo "--- app-process log lines from the last 5 minutes (diagnostic):"
      xcrun simctl spawn "$UDID" log show --style compact --last 5m \
        --predicate 'process == "AeroDJ"' | tail -40 || true
      exit 1
    fi
    n=$((n + 1))
    sleep 1
  done
  xcrun simctl install "$UDID" "$app"
  # Second resolution, no lookback. Recorded after terminate+install, just before launch.
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  xcrun simctl launch "$UDID" "$BUNDLE_ID" "$@" >/dev/null
  start_epoch=$(date +%s)
  deadline=$((start_epoch + WAIT_SECONDS))
  while :; do
    now=$(date +%s)
    line=$(xcrun simctl spawn "$UDID" log show --style compact --info --debug --start "$since" \
      --predicate "subsystem == \"$BUNDLE_ID\" AND category == \"runtime\"" \
      | grep -o 'runtime mode: [a-zA-Z]*' | tail -1 || true)
    if [ -n "$line" ]; then
      mode=$line
      break
    fi
    if ! app_is_running; then
      RUNTIME_MODE_EXITED=1
      break
    fi
    if [ "$now" -ge "$deadline" ]; then
      break
    fi
    sleep 2
  done
  waited=$(( $(date +%s) - start_epoch ))
  RUNTIME_MODE_WAITED=$waited
  RUNTIME_MODE_GOT=$mode
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
}

expect() {
  local label="$1" want="$2" got="$3"
  echo "$label: got '${got:-<no runtime log line>}' after ${RUNTIME_MODE_WAITED}s, want '$want'"
  if [ "$got" != "$want" ]; then
    echo "FAILED: $label"
    if [ -n "$RUNTIME_MODE_EXITED" ]; then
      echo "The app process exited before a runtime mode line was logged."
    fi
    echo "--- app-process log lines from the last 5 minutes (diagnostic):"
    xcrun simctl spawn "$UDID" log show --style compact --last 5m \
      --predicate 'process == "AeroDJ"' | tail -40 || true
    exit 1
  fi
}

runtime_mode "$DEBUG_APP"
expect "Debug, no argument" "runtime mode: live" "$RUNTIME_MODE_GOT"
runtime_mode "$DEBUG_APP" -AeroDJTestStation YES
expect "Debug, -AeroDJTestStation YES" "runtime mode: testStation" "$RUNTIME_MODE_GOT"
runtime_mode "$RELEASE_APP" -AeroDJTestStation YES
expect "Release, -AeroDJTestStation YES" "runtime mode: live" "$RUNTIME_MODE_GOT"
echo "PASS: the argument switches dependencies in Debug and is ignored in Release."
