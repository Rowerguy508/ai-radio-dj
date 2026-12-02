#!/usr/bin/env bash
# Runs ON the self-hosted Mac (claudio-mini) in the "Mini preflight" job of ios.yml.
# Never fails: it records a verdict and the route job (ci-mini-route.sh) reads it. If the mini
# is unhealthy, the gated macOS jobs run on macos-latest instead of going red.
# Checks, in the same terms as the per-job prep steps (which stay as they are):
#   1. free disk (ci-selfhosted-prep.sh --check-disk: 8 GiB),
#   2. the temp dir is writable (a full disk breaks mktemp, git and xcrun before any test runs),
#   3. Xcode 26.6 and Swift 6.3 (each command bounded to 30 s).
# Writes ok=true|false and reason=... to $GITHUB_OUTPUT. -Atlas
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ok=true
reason=""

bad() {
  ok=false
  reason="${reason:+$reason; }$*"
  echo "MINI PREFLIGHT UNHEALTHY: $*"
}

bounded() { perl -e 'alarm 30; exec @ARGV' "$@"; }

if out=$(bash "$SCRIPT_DIR/ci-selfhosted-prep.sh" --check-disk 2>&1); then
  printf '%s\n' "$out"
else
  printf '%s\n' "$out" | sed 's/^::error:://'
  bad "disk check failed"
fi

if tmp=$(mktemp -d 2>&1); then
  rm -rf "$tmp"
else
  echo "$tmp"
  bad "mktemp failed (disk full?)"
fi

sel=$(bounded xcode-select -p 2>&1) || bad "xcode-select -p failed"
[ -d "$sel" ] || bad "selected Xcode path does not exist: $sel"
xcode_out=$(bounded xcodebuild -version 2>&1) || bad "xcodebuild -version failed"
swift_out=$(bounded swift --version 2>&1) || bad "swift --version failed"
printf '%s\n%s\n%s\n' "$sel" "$xcode_out" "$swift_out"
xcode_ver=$(printf '%s\n' "$xcode_out" | awk 'NR==1 { print $2 }')
swift_ver=$(printf '%s\n' "$swift_out" | sed -n 's/.*Swift version \([0-9][0-9.]*\).*/\1/p' | head -n 1)
case "$xcode_ver" in 26.6|26.6.*) ;; *) bad "Xcode is ${xcode_ver:-unknown}, need 26.6" ;; esac
case "$swift_ver" in 6.3|6.3.*) ;; *) bad "Swift is ${swift_ver:-unknown}, need 6.3" ;; esac

echo "mini preflight verdict: ok=$ok ${reason:+($reason)}"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  { echo "ok=$ok"; echo "reason=$reason"; } >> "$GITHUB_OUTPUT"
fi
exit 0
