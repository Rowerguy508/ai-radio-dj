#!/usr/bin/env bash
# Post-build phase for the AeroDJ target. App Store builds are Release with none
# of AERODJ_TESTER_VOICE, AERODJ_OWNER_AB, or AERODJ_P0_DIAG in
# SWIFT_ACTIVE_COMPILATION_CONDITIONS or OTHER_SWIFT_FLAGS. An unset conditions
# variable is empty, not a reason to keep the tester file: a plain Release still
# replaces the bundled PrivacyInfo.xcprivacy with
# PrivacyManifests/AeroDJ-Store.xcprivacy (Data Not Collected: no tracking, no
# tracking domains, no collected data types).
#
# Every other path copies the tester manifest back. SRCROOT is the ios/
# directory, and the tester file is ${SRCROOT}/AeroDJ/PrivacyInfo.xcprivacy.
# Copying it over ${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/PrivacyInfo.xcprivacy
# puts the tester manifest back when an incremental archive kept a store file
# that Copy Resources did not refresh. If that bundled file is missing, the
# phase logs it and exits 0 so a Debug build is not failed. The tester file is
# linted and copied only when it exists.
#
# A missing store file, a missing bundled manifest on the store path, or a
# store file that still lists collected data types fails the build.
set -euo pipefail

keep_tester() {
  local why=$1
  local src="${SRCROOT}/AeroDJ/PrivacyInfo.xcprivacy"
  local dest="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/PrivacyInfo.xcprivacy"
  if [ ! -f "$dest" ]; then
    echo "privacy manifest: keeping tester (no bundled manifest at $dest)"
    exit 0
  fi
  if [ ! -f "$src" ]; then
    echo "privacy manifest: keeping tester (tester manifest missing at $src)"
    exit 0
  fi
  plutil -lint "$src" >/dev/null
  cp -f "$src" "$dest"
  echo "privacy manifest: keeping tester ($why)"
  exit 0
}

[ "${CONFIGURATION:-}" = "Release" ] || keep_tester "not Release"
flags=" ${SWIFT_ACTIVE_COMPILATION_CONDITIONS:-} ${OTHER_SWIFT_FLAGS:-} "
case "$flags" in
  *AERODJ_TESTER_VOICE*|*AERODJ_OWNER_AB*|*AERODJ_P0_DIAG*)
    keep_tester "tester/owner/diag flag" ;;
esac
src="${SRCROOT}/PrivacyManifests/AeroDJ-Store.xcprivacy"
dest="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/PrivacyInfo.xcprivacy"
[ -f "$src" ]  || { echo "error: missing $src" >&2; exit 1; }
[ -f "$dest" ] || { echo "error: no bundled manifest at $dest" >&2; exit 1; }
plutil -lint "$src" >/dev/null
cp -f "$src" "$dest"
[ "$(plutil -extract NSPrivacyCollectedDataTypes raw -o - "$dest")" = "0" ] \
  || { echo "error: store manifest still lists collected data types" >&2; exit 1; }
echo "privacy manifest: store (Data Not Collected)"
