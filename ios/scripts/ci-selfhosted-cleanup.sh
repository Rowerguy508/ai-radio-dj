#!/usr/bin/env bash
# Self-hosted Mac only, run with if: always(): stop leftover tests, recorders and simulators
# so a hung or cancelled job can't hold the next one.
# The pkill patterns match any process on the host whose command line contains them. That's
# fine while the mini is a CI-only box; narrow them if it is ever shared with interactive use.
# Simulators: shuts down only this job's own picked simulators (SIM_UDID for Runtime mode,
# PHONE_UDID and PAD_UDID for Studio), and only while this job holds the mini-wide simulator
# lock (ci-mini-sim-lock.sh). A job that never got the lock, or lost it, shuts nothing down, so
# it cannot shut down a simulator another mini job is using. It never runs shutdown all. The
# lock itself is released afterwards by ci-mini-clean-finish.sh. -Fry (lock part)
set -uo pipefail

here=$(dirname "$0")

if ! "$here/ci-mini-sim-lock.sh" holds; then
  echo "MINI-CLEAN cleanup: this job does not hold the mini simulator lock; not stopping or shutting down anything"
  exit 0
fi

pkill -f 'xcodebuild test' || true
pkill -f 'simctl io' || true

shut=0
for udid in "${SIM_UDID:-}" "${PHONE_UDID:-}" "${PAD_UDID:-}"; do
  [ -n "$udid" ] || continue
  if ! [[ "$udid" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
    echo "MINI-CLEAN cleanup: ignoring unexpected simulator UDID '$udid'"
    continue
  fi
  xcrun simctl shutdown "$udid" > /dev/null 2>&1 || true
  echo "MINI-CLEAN cleanup: shut down this job's simulator $udid"
  shut=1
done
[ "$shut" = 1 ] || echo "MINI-CLEAN cleanup: no simulator UDID recorded for this job; nothing shut down"
exit 0
