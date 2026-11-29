#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" != 1 || "$1" != /* || ! -f "$1" || "$(id -u)" == 0 ]]; then
  echo "usage: bash $0 /absolute/path/to/signed-and-notarized.dmg (run as a non-root test user)" >&2
  exit 2
fi

DMG="$1"
TRIAL="$(mktemp -d)"
MOUNT="$TRIAL/volume"
BOOTSTRAP_MANAGER="$TRIAL/MyTermServerManager"
FIRST="install-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c 1-12)"
SECOND="$FIRST-second"
INSTANCES="$HOME/Library/Application Support/MyTerm Server"
PUBLISHER='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "89DBN36T4T"'
MOUNTED=0

cleanup() {
  local result=$?
  trap - EXIT
  if [[ -x "$BOOTSTRAP_MANAGER" ]]; then
    for instance in "$FIRST" "$SECOND"; do
      if [[ -f "$INSTANCES/$instance/installation.json" ]]; then
        "$BOOTSTRAP_MANAGER" uninstall --instance "$instance" --confirm-stop --erase >/dev/null || result=1
      fi
    done
  fi
  if [[ "$MOUNTED" == 1 ]]; then
    /usr/bin/hdiutil detach "$MOUNT" >/dev/null || exit 1
  fi
  rm -rf "$TRIAL"
  exit "$result"
}
trap cleanup EXIT

assessment() {
  local result
  result="$(/usr/sbin/spctl --assess --raw "$@" | /usr/bin/plutil -extract assessment:authority.assessment:authority:source raw -o - -)"
  [[ "$result" == "Notarized Developer ID" ]]
}

field() { /usr/bin/plutil -extract "$1" raw -o - -; }

/usr/bin/codesign --verify --strict -R "=$PUBLISHER and identifier \"com.gordonbeeming.myterm.dmg\"" "$DMG"
assessment --type open --context context:primary-signature "$DMG"
mkdir "$MOUNT"
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MOUNT" "$DMG" >/dev/null
MOUNTED=1
APP="$MOUNT/myterm.app"
INSTALLER="$APP/Contents/MacOS/MyTermServerManager"
/usr/bin/codesign --verify --deep --strict -R "=$PUBLISHER and identifier \"com.gordonbeeming.myterm\"" "$APP"
assessment --type execute "$APP"
manager_sha="$(/usr/bin/shasum -a 256 "$INSTALLER")"
[[ "${manager_sha%% *}" == "$(field managerSHA256 < "$APP/Contents/Resources/MyTermServerManifest.json")" ]]
/usr/bin/codesign --verify --strict -R "=$PUBLISHER and identifier \"com.gordonbeeming.myterm.server-manager\"" "$INSTALLER"
cp "$INSTALLER" "$BOOTSTRAP_MANAGER"

alpha="$("$INSTALLER" install --instance "$FIRST" --startup manual)"
version="$(field version <<<"$alpha")"
beta="$("$INSTALLER" install --instance "$SECOND" --startup manual --pin "$version")"
sha="$(field payloadSHA256 <<<"$alpha")"
[[ "$sha" == "$(field payloadSHA256 <<<"$beta")" ]]
[[ "$(field instanceID <<<"$alpha")" != "$(field instanceID <<<"$beta")" ]]
[[ "$(field socketPath <<<"$alpha")" != "$(field socketPath <<<"$beta")" ]]
[[ "$(field automaticActivation <<<"$beta")" == false ]]

PAYLOAD="$INSTANCES/$FIRST/payloads/$sha"
STATE="$INSTANCES/$FIRST/state"
manager="$PAYLOAD/MyTermServerManager"
server="$PAYLOAD/myterm-local-terminal"
digest="$(/usr/bin/shasum -a 256 "$server")"
[[ "${digest%% *}" == "$sha" ]]
identity="$("$server" enrollment authority-identity "$STATE")"
"$server" enrollment key-access "$STATE"

/usr/bin/hdiutil detach "$MOUNT" >/dev/null
MOUNTED=0
"$manager" run --instance "$FIRST" >"$TRIAL/service.log" 2>&1 &
running=""
for ((attempt=0; attempt<60; attempt++)); do
  status="$("$manager" status --instance "$FIRST")"
  if [[ "$(field running <<<"$status")" == true ]] &&
     pid="$(field frontendPID <<<"$status" 2>/dev/null)" &&
     owner="$(field sessionOwnerPID <<<"$status" 2>/dev/null)" &&
     [[ "$pid" != "$owner" ]]; then
    running="$status"
    break
  fi
  sleep 0.1
done
[[ -n "$running" ]] || { cat "$TRIAL/service.log" >&2; exit 1; }
[[ "$(field ownerUID <<<"$running")" == "$(id -u)" ]]
[[ "$(field payloadSHA256 <<<"$running")" == "$sha" ]]

if "$manager" uninstall --instance "$FIRST" >"$TRIAL/uninstall.log" 2>&1; then
  echo "A running instance was removed without confirmation." >&2
  exit 1
fi
[[ "$(<"$TRIAL/uninstall.log")" == *--confirm-stop* ]]
"$manager" stop --instance "$FIRST" --confirm-stop >/dev/null
[[ "$("$server" enrollment authority-identity "$STATE")" == "$identity" ]]
"$manager" uninstall --instance "$FIRST" >/dev/null
[[ ! -e "$server" && -f "$STATE/authority-signing.key" ]]
"$BOOTSTRAP_MANAGER" uninstall --instance "$FIRST" --erase >/dev/null
[[ ! -e "$STATE" ]]
untouched="$("$BOOTSTRAP_MANAGER" status --instance "$SECOND")"
[[ "$(field instanceID <<<"$untouched")" == "$(field instanceID <<<"$beta")" ]]
[[ "$(field installed <<<"$untouched")" == true ]]

echo "Standalone signed Mac install, foreground startup, instance isolation and removal passed."
