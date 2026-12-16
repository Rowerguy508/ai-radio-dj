#!/usr/bin/env bash
# Self-hosted Mac only (workflows call it under `runner.environment == 'self-hosted'`), after the
# job has picked its simulator(s) and before it boots or builds for them.
#   ci-mini-fresh-sims.sh UDID [UDID...]
# Shuts down and erases each picked simulator, so the job starts from a factory-fresh device
# instead of whatever a previous job left on it (same erase the hosted Duo job does before its
# run). Only the UDIDs passed in are touched; no simulator is created or deleted, so the job's
# own device pick (iPhone 16e pin, iPad pick) is unchanged.
# The mini-wide simulator lock (ci-mini-sim-lock.sh, /usr/bin/lockf under $HOME) is taken
# earlier, at the start of the pick step, before any simulator is selected or booted. Before
# erasing, this script checks it: if this job holds it, it keeps it; otherwise it waits
# (bounded) and fails instead of erasing. The always() cleanup releases it. -Fry
set -euo pipefail

[ "$#" -ge 1 ] || { echo "usage: ci-mini-fresh-sims.sh UDID [UDID...]" >&2; exit 2; }

for udid in "$@"; do
  if ! [[ "$udid" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
    echo "::error::RUNNER INFRA: refusing to erase simulator with unexpected UDID '${udid}'."
    exit 1
  fi
done

# The lock is taken in the pick step, before any simulator is selected or booted. Keep it if
# this job already holds it; otherwise take it now (waits, bounded) or fail without erasing.
"$(dirname "$0")/ci-mini-sim-lock.sh" acquire || exit 1

for udid in "$@"; do
  if ! [[ "$udid" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
    echo "::error::RUNNER INFRA: refusing to erase simulator with unexpected UDID '${udid}'."
    exit 1
  fi
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  if xcrun simctl erase "$udid"; then
    echo "MINI-CLEAN fresh simulator: erased $udid"
  else
    echo "::error::RUNNER INFRA: could not erase simulator $udid for a clean start. This is not a code failure."
    exit 1
  fi
done
