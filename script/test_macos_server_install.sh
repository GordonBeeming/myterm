#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" != 1 || "$1" != /* || ! -f "$1" || "$(id -u)" == 0 ]]; then
  echo "usage: bash $0 /absolute/path/to/signed-and-notarized.dmg (run as a non-root test user)" >&2
  exit 2
fi

DMG="$1"
ACCOUNT_HOME="$(/usr/bin/id -P "$(/usr/bin/id -u)" | /usr/bin/awk -F: '{print $(NF-1)}')"
if [[ "$ACCOUNT_HOME" != /* || ! -d "$ACCOUNT_HOME" ]]; then
  echo "Could not find the current macOS account's home directory." >&2
  exit 1
fi
TRIAL="$(mktemp -d)"
MOUNT="$TRIAL/volume"
BOOTSTRAP_MANAGER="$TRIAL/MyTermServerManager"
FIRST="install-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c 1-12)"
SECOND="$FIRST-second"
INSTANCES="$ACCOUNT_HOME/Library/Application Support/MyTerm Server"
PUBLISHER='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "89DBN36T4T"'
MOUNTED=0

manager_command() {
  local attempt result error="$1"
  shift
  for ((attempt=0; attempt<40; attempt++)); do
    if "$@" 2>"$error"; then
      return 0
    else
      result=$?
    fi
    if [[ "$(<"$error")" != *"Another operation is using this server instance. Wait and try again."* ]]; then
      cat "$error" >&2
      return "$result"
    fi
    sleep 0.1
  done
  echo "Timed out waiting for the server manager to release the instance lock." >&2
  cat "$error" >&2
  return "$result"
}

cleanup() {
  local result=$? instance
  trap - EXIT
  if [[ -x "$BOOTSTRAP_MANAGER" ]]; then
    for instance in "$FIRST" "$SECOND"; do
      if [[ -f "$INSTANCES/$instance/installation.json" ]]; then
        if ! manager_command "$TRIAL/cleanup-$instance.stderr" "$BOOTSTRAP_MANAGER" uninstall \
          --instance "$instance" --confirm-stop --erase >/dev/null; then
          echo "Cleanup failed for disposable instance $instance." >&2
          result=1
        fi
      fi
    done
  fi
  if [[ "$MOUNTED" == 1 ]]; then
    if ! /usr/bin/hdiutil detach "$MOUNT" >/dev/null; then
      echo "Could not unmount the test DMG at $MOUNT." >&2
      result=1
    fi
  fi
  if [[ "$result" != 0 ]]; then
    echo "Kept verification logs and the cleanup manager at $TRIAL." >&2
  else
    rm -rf "$TRIAL"
    echo "Standalone signed Mac install, foreground startup, instance isolation and removal passed."
  fi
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
MANIFEST="$APP/Contents/Resources/MyTermServerManifest.json"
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
# A release with a server bundle runs from it, and the manifest records that executable's own
# digest. Older releases run the standalone executable.
server="$PAYLOAD/MyTerm Server.app/Contents/MacOS/myterm-server"
expected="$(field serverBundleSHA256 < "$MANIFEST" 2>/dev/null || true)"
if [[ ! -e "$server" ]]; then
  server="$PAYLOAD/myterm-server"
  expected="$sha"
fi
if [[ ! -e "$server" ]]; then server="$PAYLOAD/myterm-local-terminal"; fi
digest="$(/usr/bin/shasum -a 256 "$server")"
[[ "${digest%% *}" == "$expected" ]]
identity="$("$server" enrollment authority-identity "$STATE")"
"$server" enrollment key-access "$STATE"

/usr/bin/hdiutil detach "$MOUNT" >/dev/null
MOUNTED=0
manager_command "$TRIAL/service.stderr" "$manager" run --instance "$FIRST" >"$TRIAL/service.log" 2>&1 &
runner_pid=$!

service_logs() {
  if [[ -s "$TRIAL/service.log" ]]; then
    cat "$TRIAL/service.log" >&2
  elif [[ -f "$TRIAL/service.stderr" ]]; then
    cat "$TRIAL/service.stderr" >&2
  fi
}

running=""
for ((attempt=0; attempt<60; attempt++)); do
  if ! kill -0 "$runner_pid" 2>/dev/null; then
    runner_result=0
    wait "$runner_pid" || runner_result=$?
    echo "The foreground server exited before readiness (exit $runner_result)." >&2
    service_logs
    exit 1
  fi
  status="$(manager_command "$TRIAL/status-$attempt.stderr" "$manager" status --instance "$FIRST")"
  if [[ "$(field running <<<"$status")" == true ]] &&
     pid="$(field frontendPID <<<"$status" 2>/dev/null)" &&
     owner="$(field sessionOwnerPID <<<"$status" 2>/dev/null)" &&
     [[ "$pid" != "$owner" ]]; then
    running="$status"
    break
  fi
  sleep 0.1
done
[[ -n "$running" ]] || {
  echo "Timed out waiting for the foreground server and session owner." >&2
  service_logs
  exit 1
}
[[ "$(field ownerUID <<<"$running")" == "$(id -u)" ]]
[[ "$(field payloadSHA256 <<<"$running")" == "$sha" ]]

for ((attempt=0; attempt<10; attempt++)); do
  status="$(manager_command "$TRIAL/status-live-$attempt.stderr" "$manager" status --instance "$FIRST")"
  [[ "$(field frontendPID <<<"$status")" == "$pid" ]]
  [[ "$(field sessionOwnerPID <<<"$status")" == "$owner" ]]
done

# The account folder is the manager's to choose; a new instance has none.
account="$(manager_command "$TRIAL/account.stderr" "$manager" account status --instance "$FIRST")"
[[ "$(field state <<<"$account")" == signed-out ]]

if manager_command "$TRIAL/refusal.stderr" "$manager" uninstall --instance "$FIRST" >"$TRIAL/uninstall.log" 2>&1; then
  echo "A running instance was removed without confirmation." >&2
  exit 1
fi
[[ "$(<"$TRIAL/uninstall.log")" == *--confirm-stop* ]]
manager_command "$TRIAL/stop.stderr" "$manager" stop --instance "$FIRST" --confirm-stop >/dev/null
if ! wait "$runner_pid"; then
  echo "The foreground server exited unsuccessfully after the stop command." >&2
  service_logs
  exit 1
fi
[[ "$("$server" enrollment authority-identity "$STATE")" == "$identity" ]]
manager_command "$TRIAL/uninstall.stderr" "$manager" uninstall --instance "$FIRST" >/dev/null
[[ ! -e "$server" && -f "$STATE/authority-signing.key" ]]
manager_command "$TRIAL/erase.stderr" "$BOOTSTRAP_MANAGER" uninstall --instance "$FIRST" --erase >/dev/null
[[ ! -e "$STATE" ]]
untouched="$("$BOOTSTRAP_MANAGER" status --instance "$SECOND")"
[[ "$(field instanceID <<<"$untouched")" == "$(field instanceID <<<"$beta")" ]]
[[ "$(field installed <<<"$untouched")" == true ]]
