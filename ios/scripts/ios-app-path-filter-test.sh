#!/usr/bin/env bash
# Self-check for the ios.yml `app` path filter (Sentinel on #736).
# A Core-only edit of CloudVoiceConsent.swift (consent copy) must yield app=true
# so Studio screenshots still run. A Core-only test edit must yield app=false.
# Evaluates the dorny/paths-filter@v3 / picomatch patterns listed under `app:`. -Atlas
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
YML="$ROOT/.github/workflows/ios.yml"

if [ ! -f "$YML" ]; then
  echo "FAIL: missing $YML" >&2
  exit 1
fi

# Quoted patterns in the `app:` filter, up to the next filter key (`core:`).
mapfile -t PATTERNS < <(
  sed -n '/^[[:space:]]*app:[[:space:]]*$/,/^[[:space:]]*core:[[:space:]]*$/p' "$YML" \
    | sed -n "s/^[[:space:]]*-[[:space:]]*'\(.*\)'[[:space:]]*$/\1/p"
)

if [ "${#PATTERNS[@]}" -eq 0 ]; then
  echo "FAIL: no app: patterns in $YML" >&2
  exit 1
fi

# Picomatch-compatible for the patterns this filter actually uses.
match_one() {
  local path=$1 pat=$2
  case "$pat" in
    "ios/*")
      [[ "$path" == ios/* && "$path" != ios/*/* ]]
      ;;
    "ios/!(AeroDJCore)/**")
      # ios/<segment>/... where segment is not exactly AeroDJCore.
      if [[ "$path" != ios/*/* ]]; then
        return 1
      fi
      local rest=${path#ios/}
      local seg=${rest%%/*}
      [[ "$seg" != "AeroDJCore" ]]
      ;;
    "ios/AeroDJCore?*/**")
      # Sibling of AeroDJCore whose name starts with AeroDJCore plus at least one char.
      if [[ "$path" != ios/*/* ]]; then
        return 1
      fi
      local rest=${path#ios/}
      local seg=${rest%%/*}
      [[ "$seg" == AeroDJCore?* && "$seg" != AeroDJCore ]]
      ;;
    *)
      [[ "$path" == "$pat" ]]
      ;;
  esac
}

app_filter() {
  local path=$1 pat
  for pat in "${PATTERNS[@]}"; do
    if match_one "$path" "$pat"; then
      return 0
    fi
  done
  return 1
}

pass=0
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect() {
  local name=$1 path=$2 want=$3
  local got=false
  if app_filter "$path"; then
    got=true
  fi
  if [ "$got" != "$want" ]; then
    fail "$name ($path): app=$got, wanted $want"
  fi
  pass=$((pass + 1))
}

listed() {
  local want=$1 pat
  for pat in "${PATTERNS[@]}"; do
    if [ "$pat" = "$want" ]; then
      return 0
    fi
  done
  return 1
}

COPY_PATHS=(
  ios/AeroDJCore/Sources/AeroDJCore/Voice/CloudVoiceConsent.swift
  ios/AeroDJCore/Sources/AeroDJCore/Interludes/LocalArea.swift
  ios/AeroDJCore/Sources/AeroDJCore/Interludes/LocalFactsWiring.swift
  ios/AeroDJCore/Sources/AeroDJCore/DJ/LatinHost.swift
  ios/AeroDJCore/Sources/AeroDJCore/Studio/PlaybackFailureCopy.swift
  ios/AeroDJCore/Sources/AeroDJCore/Studio/SearchFailureCopy.swift
  ios/AeroDJCore/Sources/AeroDJCore/Studio/StudioScreenPresentation.swift
  ios/AeroDJCore/Sources/AeroDJCore/Studio/GenreProviding.swift
)

for path in "${COPY_PATHS[@]}"; do
  [ -f "$ROOT/$path" ] || fail "missing $path"
  listed "$path" || fail "app filter is missing $path"
  expect "Core copy $path" "$path" true
done

# Sentinel: a Core-only edit to CloudVoiceConsent.swift yields app=true, and a
# Core-only test edit yields app=false.
expect "CloudVoiceConsent.swift" \
  ios/AeroDJCore/Sources/AeroDJCore/Voice/CloudVoiceConsent.swift true
expect "Core-only test edit" \
  ios/AeroDJCore/Tests/AeroDJCoreTests/CloudVoiceConsentV3Tests.swift false

# Nearby Core sources and tests must stay app=false (the filter is not all of Core).
expect "CloudVoiceConsentCache.swift (not copy)" \
  ios/AeroDJCore/Sources/AeroDJCore/Voice/CloudVoiceConsentCache.swift false
expect "Package.swift" ios/AeroDJCore/Package.swift false
expect "GenreProvidingTests.swift" \
  ios/AeroDJCore/Tests/AeroDJCoreTests/GenreProvidingTests.swift false

# Existing app globs still hold.
expect "app source" ios/AeroDJ/SettingsView.swift true
expect "workflow" .github/workflows/ios.yml true
expect "top-level ios file" ios/project.yml true
expect "AeroDJCoreUI sibling" ios/AeroDJCoreUI/Foo.swift true

echo "OK: $pass ios.yml app path-filter cases"
