#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" != 2 || ( "$2" != com.gordonbeeming.myterm && "$2" != com.gordonbeeming.myterm.rust-rehearsal ) ]]; then
  echo "usage: $0 <myterm.app> <production-or-rehearsal-bundle-id>" >&2
  exit 2
fi

APP_BUNDLE="$1"
SERVER="$APP_BUNDLE/Contents/MacOS/myterm-server"
INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"
BUNDLE_ID="$2"

[[ -x "$SERVER" ]]
legacy_server="$APP_BUNDLE/Contents/MacOS/myterm-local-terminal"
[[ -f "$legacy_server" && ! -L "$legacy_server" ]]
/usr/bin/cmp -s "$SERVER" "$legacy_server"
plutil -lint "$INFO_PLIST"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO_PLIST")" == "$BUNDLE_ID" ]]
codesign --verify --deep --strict "$APP_BUNDLE"
verify_runtime_signature() {
  local artifact="$1" identifier="$2" requirement signature flags="(runtime)"
  requirement="=anchor apple generic and identifier \"$identifier\" and certificate leaf[subject.OU] = \"89DBN36T4T\""
  requirement="$requirement and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
  signature="$(codesign -dv "$artifact" 2>&1)"
  # Pull requests have no signing certificate. Only a caller that says so may check an ad hoc build,
  # and only of the version that is never released.
  if [[ "${MYTERM_AD_HOC_RELEASE_CHECK:-0}" == "1" && "$signature" == *"Signature=adhoc"* \
    && "$(plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")" == "0.0.0" ]]; then
    codesign --verify --test-requirement "=identifier \"$identifier\"" "$artifact"
    flags="(adhoc,runtime)"
  else
    codesign --verify --test-requirement "$requirement" "$artifact"
  fi
  if [[ "$signature" != *"flags="*"$flags"* ]]; then
    echo "Missing hardened runtime: $artifact" >&2
    return 1
  fi
}

verify_runtime_signature "$APP_BUNDLE" "$BUNDLE_ID"
verify_runtime_signature "$SERVER" "$BUNDLE_ID.local-terminal"

if [[ "$BUNDLE_ID" == com.gordonbeeming.myterm ]]; then
  PERMISSION_APP="$APP_BUNDLE/Contents/Helpers/MyTerm.app"
  verify_runtime_signature "$PERMISSION_APP" "$BUNDLE_ID.server-permissions"
  [[ "$(plutil -extract CFBundleDisplayName raw "$PERMISSION_APP/Contents/Info.plist")" == MyTerm ]]
  [[ "$(plutil -extract LSBackgroundOnly raw "$PERMISSION_APP/Contents/Info.plist")" == true ]]
  SERVER_APP="$APP_BUNDLE/Contents/Helpers/MyTerm Server.app"
  SERVER_IN_BUNDLE="$SERVER_APP/Contents/MacOS/myterm-server"
  verify_runtime_signature "$SERVER_APP" "$BUNDLE_ID.local-terminal"
  [[ "$(plutil -extract CFBundleIdentifier raw "$SERVER_APP/Contents/Info.plist")" == "$BUNDLE_ID.local-terminal" ]]
  [[ "$(plutil -extract CFBundleExecutable raw "$SERVER_APP/Contents/Info.plist")" == myterm-server ]]
  [[ "$(plutil -extract LSBackgroundOnly raw "$SERVER_APP/Contents/Info.plist")" == true ]]
  # The signature must seal the Info.plist, or macOS would key privacy grants on the path instead.
  [[ "$(codesign -dv "$SERVER_IN_BUNDLE" 2>&1)" != *"Info.plist=not bound"* ]]
  MANAGER="$APP_BUNDLE/Contents/MacOS/MyTermServerManager"
  MANIFEST="$APP_BUNDLE/Contents/Resources/MyTermServerManifest.json"
  [[ -x "$MANAGER" ]]
  verify_runtime_signature "$MANAGER" "$BUNDLE_ID.server-manager"
  [[ "$(plutil -extract MyTermServerManifestVersion raw "$INFO_PLIST")" == 1 ]]
  [[ "$(plutil -extract schema raw -expect integer "$MANIFEST")" == 1 ]]
  [[ "$(plutil -extract version raw "$MANIFEST")" == "$(plutil -extract CFBundleShortVersionString raw "$INFO_PLIST")" ]]
  [[ "$(plutil -extract build raw "$MANIFEST")" == "$(plutil -extract CFBundleVersion raw "$INFO_PLIST")" ]]
  [[ "$(plutil -extract channel raw "$MANIFEST")" == "$(plutil -extract MyTermReleaseChannel raw "$INFO_PLIST")" ]]
  server_sha256="$(/usr/bin/shasum -a 256 "$SERVER")"
  [[ "$(plutil -extract serverSHA256 raw "$MANIFEST")" == "${server_sha256%% *}" ]]
  manager_sha256="$(/usr/bin/shasum -a 256 "$MANAGER")"
  [[ "$(plutil -extract managerSHA256 raw "$MANIFEST")" == "${manager_sha256%% *}" ]]
  server_bundle_sha256="$(/usr/bin/shasum -a 256 "$SERVER_IN_BUNDLE")"
  [[ "$(plutil -extract serverBundleSHA256 raw "$MANIFEST")" == "${server_bundle_sha256%% *}" ]]
  [[ "$("$SERVER_IN_BUNDLE" --service-capabilities)" == session-owner-v1 ]]
  [[ "$("$SERVER" --service-capabilities)" == session-owner-v1 ]] || {
    echo "The distribution payload must support a supervised session owner." >&2
    exit 1
  }
fi
