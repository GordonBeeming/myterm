#!/bin/bash
set -euo pipefail

script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_directory=$(cd -- "$script_directory/.." && pwd)
cd "$repo_directory"

usage() {
  echo "Usage: bash script/test_companion.sh [--unit-only | --offline [TypeName...]]" >&2
  exit 2
}
case "${1:-}" in
  "") ;;
  --unit-only)
    # The unit tests that CI runs, so without the ones that wait.
    [[ $# -eq 1 ]] || usage
    set -- -only-testing:MyTermCompanionTests
    while IFS= read -r file; do
      set -- "$@" "-skip-testing:MyTermCompanionTests/$(basename "$file" .swift)"
    done < <(find Companion/Tests/Offline -name '*OfflineTests.swift')
    ;;
  --offline)
    # Only the unit tests that wait: the named types, or all of them.
    shift
    [[ $# -gt 0 ]] || set -- $(find Companion/Tests/Offline -name '*OfflineTests.swift' -exec basename {} .swift ';')
    for type in "$@"; do
      [[ "$type" == *OfflineTests ]] || usage
      set -- "$@" "-only-testing:MyTermCompanionTests/$type"
      shift
    done
    ;;
  *) usage ;;
esac
bash script/verify_companion_toolchain.sh 27.1

device_family="${COMPANION_DEVICE_FAMILY:-iPhone}"
case "$device_family" in
  iPhone|iPad|iPhoneDuo) ;;
  *) echo "COMPANION_DEVICE_FAMILY must be iPhone, iPad, or iPhoneDuo" >&2; exit 2 ;;
esac

device_id="${COMPANION_SIMULATOR_UDID:-}"
owned_device=""
cleanup() {
  if [[ -n "$owned_device" && "${COMPANION_KEEP_SIMULATOR:-0}" != "1" ]]; then
    xcrun simctl shutdown "$owned_device" >/dev/null 2>&1 || true
    xcrun simctl delete "$owned_device" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [[ -z "$device_id" ]]; then
  simulator_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
  device_description=$(xcrun simctl list --json | python3 script/select_companion_simulator.py "$device_family" "$simulator_sdk")
  IFS=$'\t' read -r runtime_id device_type <<< "$device_description"
  owned_device=$(xcrun simctl create "myterm-companion-test-${device_family}-$$" "$device_type" "$runtime_id")
  device_id="$owned_device"
fi

# Xcode passes a selection of tests that aren't in its project, having run none of them.
while IFS= read -r file; do
  if ! grep -qF "$(basename "$file")" Companion/MyTermCompanion.xcodeproj/project.pbxproj; then
    echo "$file is not in the Xcode project. Run xcodegen in Companion." >&2
    exit 1
  fi
done < <(find Companion/Tests -name '*.swift')

mkdir -p dist
result_path="${COMPANION_RESULT_PATH:-dist/companion-${device_family}.xcresult}"
if [[ -e "$result_path" ]]; then
  echo "Test results already exist at $result_path; preserve or move them before rerunning." >&2
  exit 1
fi

python3 -B Vendor/MyTermApproval/prepare.py --apple
xcodebuild test \
  -project Companion/MyTermCompanion.xcodeproj \
  -scheme MyTermCompanion \
  -destination "platform=iOS Simulator,id=$device_id" \
  -resultBundlePath "$result_path" \
  "$@" \
  CODE_SIGNING_ALLOWED=NO
