#!/usr/bin/env bash
set -euo pipefail

LIVE_SERVER=0
if [[ "${1:-}" == --live-server ]]; then
  LIVE_SERVER=1
  shift
fi
if [[ "$#" -ne 4 ]]; then
  echo "usage: $0 [--live-server] <previous-version> <previous-dmg> <candidate-version> <candidate-dmg>" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BREW_REPOSITORY="$(brew --repository)"
TRIAL="$(mktemp -d "${TMPDIR:-/tmp}/myterm-homebrew.XXXXXXXX")"
TRIAL="$(cd "$TRIAL" && pwd -P)"
echo "Homebrew evidence: $TRIAL"

PREFIX="$TRIAL/prefix"
APPS="$TRIAL/apps"
CASK="$PREFIX/Library/Taps/rehearsal/homebrew-local/Casks/myterm.rb"
BREW="$PREFIX/bin/brew"
mkdir -p "$PREFIX/bin" "$PREFIX/Library" "$APPS" "$TRIAL/home" "$TRIAL/temp"
ditto "$BREW_REPOSITORY/bin/brew" "$BREW"
ditto "$BREW_REPOSITORY/Library/Homebrew" "$PREFIX/Library/Homebrew"

# Homebrew must never install into a real prefix or expand the cask's paths in the real home.
TRIAL_HOME="$TRIAL/home"
STATE="$TRIAL_HOME/Library/Application Support/myterm"
WORKSPACES="$STATE/rust-terminal/workspaces"
export HOMEBREW_CACHE="$TRIAL/cache" HOMEBREW_LOGS="$TRIAL/logs" HOMEBREW_TEMP="$TRIAL/temp"
export XDG_CACHE_HOME="$TRIAL/xdg-cache" XDG_CONFIG_HOME="$TRIAL/xdg-config" XDG_DATA_HOME="$TRIAL/xdg-data"
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_AUTOREMOVE=1

trial_brew() {
  env HOME="$TRIAL_HOME" "$BREW" "$@"
}
test "$(trial_brew --prefix)" = "$PREFIX"

publisher='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "89DBN36T4T"'
verify_dmg() {
  /usr/bin/codesign --verify --strict -R "=$publisher and identifier \"com.gordonbeeming.myterm.dmg\"" "$1"
  local verdict
  verdict="$(/usr/sbin/spctl --assess --raw --type open --context context:primary-signature "$1" |
    /usr/bin/plutil -extract assessment:authority.assessment:authority:source raw -o - -)"
  test "$verdict" = "Notarized Developer ID"
}

field() { /usr/bin/plutil -extract "$1" raw -o - "$2"; }

selected_executable() {
  if [[ ! -f "$SELECTION" || "$(field manifest.version "$SELECTION")" != "$1" ]]; then
    echo "The Homebrew postflight did not select bundled server version $1. See the cask logs." >&2
    return 1
  fi
  python3 - "$(field executable "$SELECTION")" <<'PY'
from urllib.parse import unquote, urlparse
import sys

url = urlparse(sys.argv[1])
assert url.scheme == 'file' and not url.netloc
print(unquote(url.path))
PY
}

frontend_peer() {
  python3 - "$SOCKET" "$1" <<'PY'
import ctypes
import errno
import os
import socket
import struct
import sys
import time

libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
deadline = time.monotonic() + 8
while time.monotonic() < deadline:
    try:
        with socket.socket(socket.AF_UNIX) as stream:
            stream.connect(sys.argv[1])
            # Darwin SOL_LOCAL and LOCAL_PEERPID identify the kernel's socket peer.
            try:
                pid, = struct.unpack('i', stream.getsockopt(0, 2, 4))
            except OSError as error:
                if error.errno != errno.ENOTCONN:
                    raise
                pid = 0
        if not pid:
            time.sleep(0.05)
            continue
        path = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, path, len(path)) and os.path.realpath(os.fsdecode(path.value)) == os.path.realpath(sys.argv[2]):
            print(pid)
            sys.exit(0)
    except (FileNotFoundError, ConnectionRefusedError, ConnectionResetError):
        pass
    time.sleep(0.05)
sys.exit('The expected signed frontend never served the disposable profile socket.')
PY
}

verify_live_server() {
  local binary="$1" expected_frontend="$2" frontend owner
  frontend="$(frontend_peer "$binary")"
  owner="$("$binary" --activation-probe "$SOCKET")"
  if [[ "$frontend" != "$expected_frontend" || "$owner" != "session-owner-v1 $OWNER_PID" ]]; then
    echo "The disposable server did not retain the expected frontend and session owner." >&2
    return 1
  fi
}

check_activation_preferences() {
  swift - <<'SWIFT'
import Foundation
let preferences = UserDefaults.standard.persistentDomain(forName: "com.gordonbeeming.myterm")
if preferences?["updates.automaticChecks"] as? Bool == false
    || preferences?["updates.serverPinnedVersion"] is String {
    FileHandle.standardError.write(Data("""
    The signed Homebrew rehearsal requires automatic checks enabled and no server pin in the
    real MyTerm preferences. Run under a test account with that policy. No preferences were changed.
    """.utf8))
    exit(1)
}
SWIFT
}

run_trial_children() {
  python3 - "$TRIAL" "$TRIAL_HOME" "$OLD_BINARY" "$SOCKET" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

trial = Path(sys.argv[1])
env = dict(os.environ, HOME=sys.argv[2])
binary, socket = sys.argv[3:]
children = []
interrupted = False

def interrupt(_signum, _frame):
    global interrupted
    interrupted = True

def stopping():
    return interrupted or (trial / "children.stop").exists()

def record(name, value):
    target = trial / name
    temporary = target.with_suffix(".tmp")
    temporary.write_text(value + "\n")
    temporary.replace(target)

for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(sig, interrupt)

try:
    if not stopping():
        with (trial / "owner.log").open("w") as log:
            owner = subprocess.Popen([binary, "session-owner", socket], env=env,
                                     stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            children.append(owner)
        with (trial / "frontend.log").open("w") as log:
            frontend = subprocess.Popen([binary, socket], env=dict(env, MYTERM_REQUIRE_EXTERNAL_SESSION_OWNER="1"),
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            children.append(frontend)
        record("children.pids", f"{owner.pid} {frontend.pid}")
    while not stopping():
        # Reaping the outgoing frontend lets the updater observe its actual exit.
        if None not in [child.poll() for child in children]:
            break
        time.sleep(0.05)
finally:
    errors = []
    # Popen reaps completed children and signals only processes it still owns.
    for child in reversed(children):
        try:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired) as error:
            errors.append(f"{child.pid}: {error}")
    record("children.done", "stopped" if not errors else "; ".join(errors))
PY
}

stop_trial_children() {
  local i
  touch "$TRIAL/children.stop" || return 1
  [[ -n "${TRIAL_SUPERVISOR_PID:-}" ]] || return 0
  for ((i=0; i<220; i++)); do
    if [[ -f "$TRIAL/children.done" ]]; then
      if [[ "$(cat "$TRIAL/children.done")" == stopped ]]; then return 0; fi
      cat "$TRIAL/children.done" >&2
      return 1
    fi
    sleep 0.1
  done
  echo "The disposable children did not finish cleanup. Inspect $TRIAL." >&2
  return 1
}

cleanup_live_server() {
  local result=$? cleaned=1
  trap - EXIT
  trap '' HUP INT TERM
  if /bin/launchctl print "$SERVICE" >/dev/null 2>&1; then
    /bin/launchctl bootout "$SERVICE" || cleaned=0
  fi
  stop_trial_children || cleaned=0
  if [[ "$cleaned" == 1 && -e "$RUNTIME" ]]; then
    if [[ -d "$RUNTIME" && -O "$RUNTIME" && ! -L "$RUNTIME" ]]; then
      /bin/rm -rf -- "$RUNTIME" || cleaned=0
    else
      echo "Unexpected disposable runtime directory at $RUNTIME." >&2
      cleaned=0
    fi
  fi
  if [[ "$MOUNTED" == 1 ]]; then
    /usr/bin/hdiutil detach "$TRIAL/candidate-volume" >/dev/null || cleaned=0
  fi
  if [[ "$result" == 0 && "$cleaned" == 0 ]]; then result=1; fi
  exit "$result"
}

if [[ "$LIVE_SERVER" == 1 ]]; then
  test "$1" != "$3"
  check_activation_preferences
  HOME="$TRIAL_HOME" check_activation_preferences
  verify_dmg "$2"
  verify_dmg "$4"
  mkdir -p "$(dirname "$WORKSPACES")"
  mkdir -m 700 "$WORKSPACES"
  # Match Foundation's canonical namespace, which can differ from `pwd -P` on macOS.
  PROFILE_PATH="$(swift - "$WORKSPACES" <<'SWIFT'
import Foundation
print(URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().path)
SWIFT
)"
  PROFILE_HASH="$(printf 'handoff-v1:%s' "$PROFILE_PATH" | /usr/bin/shasum -a 256 | cut -c 1-24)"
  SERVICE="gui/$(id -u)/com.gordonbeeming.myterm.local-terminal.$PROFILE_HASH"
  RUNTIME="/private/tmp/myterm-rust-$(id -u)-$PROFILE_HASH"
  SOCKET="$RUNTIME/terminal.sock"
  SELECTION="$WORKSPACES/server-activation/selected.json"
  MOUNTED=0
  test ! -e "$RUNTIME"
  if /bin/launchctl print "$SERVICE" >/dev/null 2>&1; then
    echo "The disposable service label is unexpectedly registered." >&2
    exit 1
  fi
  trap cleanup_live_server EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
fi

render_local_cask() {
  local version="$1" dmg="$2" variant="$3" checksum
  checksum="$(shasum -a 256 "$dmg" | awk '{print $1}')"
  bash "$ROOT_DIR/script/render_homebrew_cask.sh" "$version" "$checksum" "$CASK"
  python3 - "$CASK" "$dmg" "$variant" <<'PY'
from pathlib import Path
import sys

cask, dmg = map(Path, sys.argv[1:3])
lines = cask.read_text().splitlines(keepends=True)
url_line, = [index for index, line in enumerate(lines) if line.startswith('  url "')]
lines[url_line] = f'  url "{dmg.resolve(strict=True).as_uri()}"\n'
if sys.argv[3] == "published":
    # The previous installed metadata is part of the upgrade surface.
    lines[-1:-1] = [
        '\n  zap trash: [\n',
        '    "~/Library/Application Support/myterm",\n',
        '    "~/Library/Preferences/com.gordonbeeming.myterm.plist",\n',
        '    "~/Library/WebKit/com.gordonbeeming.myterm",\n',
        '  ]\n',
    ]
cask.write_text("".join(lines))
PY
}

render_local_cask "$1" "$2" published
trial_brew trust --tap rehearsal/local
trial_brew install --cask --appdir="$APPS" rehearsal/local/myterm | tee "$TRIAL/install.log"
APP="$APPS/myterm.app"
app_version() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"
}
test "$(app_version)" = "$1"

install -d -m 700 "$WORKSPACES"
mkdir -p "$TRIAL_HOME/Library/Preferences" "$TRIAL_HOME/Library/WebKit/com.gordonbeeming.myterm"
printf '{"fixture":"workspace configuration"}\n' > "$STATE/workspace-state.json"
printf '{"fixture":"terminal ownership"}\n' > "$STATE/rust-terminal/workspaces/selection.json"
printf 'Fixture preferences\n' > "$TRIAL_HOME/Library/Preferences/com.gordonbeeming.myterm.plist"
printf 'Fixture website data\n' > "$TRIAL_HOME/Library/WebKit/com.gordonbeeming.myterm/fixture"
(
  cd "$TRIAL_HOME"
  shasum -a 256 "Library/Application Support/myterm/workspace-state.json" \
    "Library/Application Support/myterm/rust-terminal/workspaces/selection.json" \
    "Library/Preferences/com.gordonbeeming.myterm.plist" \
    "Library/WebKit/com.gordonbeeming.myterm/fixture"
) > "$TRIAL/state.sha256"

check_state() {
  (cd "$TRIAL_HOME" && shasum -a 256 -c "$TRIAL/state.sha256")
}

if [[ "$LIVE_SERVER" == 1 ]]; then
  OLD_BINARY="$(selected_executable "$1")"
  mkdir -m 700 "$TRIAL/candidate-volume"
  run_trial_children &
  TRIAL_SUPERVISOR_PID=$!
  for ((i=0; i<100; i++)); do
    [[ -s "$TRIAL/children.pids" || -f "$TRIAL/children.done" ]] && break
    sleep 0.1
  done
  if ! read -r OWNER_PID FRONTEND_PID < "$TRIAL/children.pids"; then
    echo "The disposable children did not report their PIDs. Inspect $TRIAL." >&2
    exit 1
  fi
  verify_live_server "$OLD_BINARY" "$FRONTEND_PID"

  /usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$TRIAL/candidate-volume" "$4" >/dev/null
  MOUNTED=1
  TAMPERED_APP="$TRIAL/tampered/myterm.app"
  /usr/bin/ditto "$TRIAL/candidate-volume/myterm.app" "$TAMPERED_APP"
  /usr/bin/hdiutil detach "$TRIAL/candidate-volume" >/dev/null
  MOUNTED=0
  printf '{}\n' > "$TAMPERED_APP/Contents/Resources/MyTermServerManifest.json"
  if "$APP/Contents/MacOS/MyTermServerManager" update-bundled --namespace "$WORKSPACES" \
    --current-app "$APP" --source-app "$TAMPERED_APP" >"$TRIAL/tampered.log" 2>&1; then
    echo "The signed updater accepted a tampered candidate." >&2
    exit 1
  fi
  /usr/bin/grep -Eq 'sealed resource|MyTermServerManifest\.json' "$TRIAL/tampered.log"
  test "$(selected_executable "$1")" = "$OLD_BINARY"
  verify_live_server "$OLD_BINARY" "$FRONTEND_PID"
  printf 'Tampered candidate rejected. Frontend %s and owner %s still serve version %s.\n' \
    "$FRONTEND_PID" "$OWNER_PID" "$1" | tee "$TRIAL/signed-live.log"
fi

render_local_cask "$3" "$4" candidate
trial_brew upgrade --cask --no-quit --no-ask rehearsal/local/myterm | tee "$TRIAL/upgrade.log"
test "$(app_version)" = "$3"
bash "$ROOT_DIR/script/verify_rust_workspace_bundle.sh" "$APP" com.gordonbeeming.myterm
check_state

if [[ "$LIVE_SERVER" == 1 ]]; then
  NEW_BINARY="$(selected_executable "$3")"
  NEW_PID="$(frontend_peer "$NEW_BINARY")"
  test "$NEW_BINARY" != "$OLD_BINARY"
  test "$NEW_PID" != "$FRONTEND_PID"
  verify_live_server "$NEW_BINARY" "$NEW_PID"
  # A release with a server bundle runs from the copy inside it.
  if [[ "$NEW_BINARY" == */"MyTerm Server.app"/Contents/MacOS/myterm-server ]]; then
    SEALED_SERVER="$APP/Contents/Helpers/MyTerm Server.app/Contents/MacOS/myterm-server"
  else
    SEALED_SERVER="$APP/Contents/MacOS/myterm-server"
  fi
  /usr/bin/cmp -s "$NEW_BINARY" "$SEALED_SERVER"
  printf 'Homebrew activated %s → %s. Frontend %s → %s, owner %s retained.\n' \
    "$1" "$3" "$FRONTEND_PID" "$NEW_PID" "$OWNER_PID" | tee -a "$TRIAL/signed-live.log"
fi

# Exercise zap immediately after upgrading the installed metadata from the previous cask.
trial_brew uninstall --cask --zap rehearsal/local/myterm | tee "$TRIAL/zap.log"
test ! -e "$APP"
check_state

trial_brew install --cask --appdir="$APPS" rehearsal/local/myterm | tee "$TRIAL/reinstall.log"
test "$(app_version)" = "$3"
check_state

trial_brew uninstall --cask rehearsal/local/myterm | tee "$TRIAL/uninstall.log"
test ! -e "$APP"
check_state
echo "Verified Homebrew upgrade, installed signatures, and state retention after uninstall."
