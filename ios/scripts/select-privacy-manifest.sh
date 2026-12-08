#!/usr/bin/env bash
# Post-build phase for the AeroDJ target. App Store builds are Release with none
# of the AERODJ_TESTER_VOICE, AERODJ_OWNER_AB, or AERODJ_P0_DIAG compilation
# conditions. Those builds replace the bundled PrivacyInfo.xcprivacy with
# PrivacyManifests/AeroDJ-Store.xcprivacy, which matches a "Data Not Collected"
# label (no tracking, no tracking domains, no collected data types). Tester and
# owner builds keep ios/AeroDJ/PrivacyInfo.xcprivacy, already copied into the
# bundle by the resources phase.
#
# Fails toward the tester manifest: a non-Release configuration, an unreadable
# SWIFT_ACTIVE_COMPILATION_CONDITIONS, or any of those flags (in the active
# conditions or OTHER_SWIFT_FLAGS) leaves the tester file in place and exits 0.
# A missing store file, a missing bundled manifest, or a store file that still
# lists collected data types fails the build.
set -euo pipefail
[ "${CONFIGURATION:-}" = "Release" ] || { echo "privacy manifest: keeping tester (not Release)"; exit 0; }
[ -n "${SWIFT_ACTIVE_COMPILATION_CONDITIONS+x}" ] || { echo "privacy manifest: keeping tester (conditions unreadable)"; exit 0; }
flags=" ${SWIFT_ACTIVE_COMPILATION_CONDITIONS} ${OTHER_SWIFT_FLAGS:-} "
case "$flags" in
  *AERODJ_TESTER_VOICE*|*AERODJ_OWNER_AB*|*AERODJ_P0_DIAG*)
    echo "privacy manifest: keeping tester (tester/owner/diag flag)"; exit 0 ;;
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
