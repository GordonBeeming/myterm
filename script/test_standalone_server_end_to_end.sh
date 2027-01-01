#!/bin/bash
# A server with no Mac app, set up with MyTermServerManager commands only, and a simulated phone:
# install for login, create the account, pair with the 8-digit code, use a terminal and a
# conversation, then restart the computer, log in, and reconnect without pairing again.
#
# What stands in for the real thing: the relay runs locally, the manager is a development build
# that installs a development server into a temporary home, and standalone_launchctl.py stands in
# for launchd. Nothing outside the temporary folders is read, registered or changed.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)

while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
if ! command -v node >/dev/null 2>&1 && command -v fnm >/dev/null 2>&1; then eval "$(fnm env)"; fi
command -v node >/dev/null 2>&1 || { echo "node is required" >&2; exit 1; }
# One build folder for every server test, as a second copy takes gigabytes.
export CARGO_TARGET_DIR="$repository/Services/terminal-state/target"
export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only
source "$repository/script/select_signing_identity.sh"
identity=$(myterm_select_signing_identity 0)
[[ "$identity" != "-" ]] || { echo "The server needs a signing identity with a team" >&2; exit 1; }

# Kept between runs so that only the first builds everything.
build=${MYTERM_STANDALONE_BUILD:-${TMPDIR:-/tmp}/myterm-standalone-manager-build}
(cd "$repository/Services/local-terminal" && cargo +1.99.1 build --bin myterm-server)
swift build --package-path "$repository" --scratch-path "$build" --product MyTermServerManager \
    -Xswiftc -DMYTERM_TEST_SERVER_MANAGER
swift build --package-path "$repository/Packages/MyTermRemote" --build-tests

# Short, because socket paths have to fit in sockaddr_un. /private/tmp has no links to resolve.
run=$(mktemp -d /private/tmp/mt-sa-XXXXXX)
relay_root=$(mktemp -d /private/tmp/mt-sa-relay-XXXXXX)
relay=""
runtime=""
loaded=()
leftovers() {
    local listing
    listing=$(ps -axww -o pid=,command=)
    {
        awk -v marker="${run##*/}" 'index($0, marker) { print $1 }' <<<"$listing"
        [[ -z "$runtime" ]] || awk -v marker="${runtime##*/}" 'index($0, marker) { print $1 }' <<<"$listing"
        { lsof -a -d cwd -F pn 2>/dev/null || true; } |
            awk -v marker="${run##*/}" '/^p/ { pid = substr($0, 2) } /^n/ && index($0, marker) { print pid }'
    } | sort -u
}
cleanup() {
    local result=$?
    trap - EXIT
    local job
    for job in ${loaded[@]+"${loaded[@]}"}; do
        launchctl bootout "$job" || { echo "launchd still has $job; remove it with launchctl bootout." >&2; result=1; }
    done
    if [[ -f "$run/jobs/jobs.json" ]]; then
        "$run/launchctl" shutdown || echo "The stand-in jobs could not be stopped." >&2
    fi
    # The conversation host and shells outlive the server's jobs on purpose, so they are
    # stopped here, and shown so that anything else left behind is seen.
    local left
    left=$(leftovers)
    if [[ -n "$left" ]]; then
        echo "Stopping what still runs after the jobs:" >&2
        ps -ww -o pid=,command= -p "$(tr '\n' ',' <<<"$left" | sed 's/,$//')" >&2 || true
        kill -9 $left 2>/dev/null || true
        sleep 1
        [[ -z "$(leftovers)" ]] || { echo "Processes survived the run." >&2; result=1; }
    fi
    [[ -z "$relay" ]] || kill "$relay" 2>/dev/null || true
    [[ -z "$runtime" ]] || rm -rf "$runtime"
    if [[ "$result" != 0 && -d "$run/jobs" ]]; then
        tail -n 60 "$run"/jobs/*.log >&2 2>/dev/null || true
        find "$runtime" "$run" -name '*.log' -path '*terminal.sock*' -exec tail -n 60 {} + >&2 2>/dev/null || true
    fi
    # For diagnosing a failure: the folders are removed either way.
    if [[ -n "${E2E_LOGS:-}" ]]; then
        cp "$run"/jobs/*.log "$E2E_LOGS/" 2>/dev/null || true
        find "$run" -name owners.json -exec cp {} "$E2E_LOGS/" \; 2>/dev/null || true
    fi
    rm -rf "$run" "$relay_root"
    exit "$result"
}
trap cleanup EXIT

# The release a person downloads, made of development builds.
app="$run/myterm.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$run/home" "$run/jobs"
chmod 700 "$run" "$run/home" "$run/jobs"
cp "$CARGO_TARGET_DIR/debug/myterm-server" "$app/Contents/MacOS/myterm-server"
cp "$build/debug/MyTermServerManager" "$app/Contents/MacOS/MyTermServerManager"
sign() {
    codesign --force --sign "$identity" --options runtime --identifier "$2" "$1"
}
sign "$app/Contents/MacOS/myterm-server" com.gordonbeeming.myterm.dev.local-terminal
sign "$app/Contents/MacOS/MyTermServerManager" com.gordonbeeming.myterm.dev.server-manager
digest() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MyTermReleaseChannel</key><string>beta</string>
</dict></plist>
PLIST
cat >"$app/Contents/Resources/MyTermServerManifest.json" <<JSON
{"schema":1,"version":"1.0.0","build":"1","channel":"beta",
 "serverSHA256":"$(digest "$app/Contents/MacOS/myterm-server")",
 "managerSHA256":"$(digest "$app/Contents/MacOS/MyTermServerManager")"}
JSON

MYTERM_E2E_ROOT="$relay_root" MYTERM_E2E_RELAY_ONLY=1 \
    node "$repository/Packages/MyTermRemote/Tests/EndToEnd/harness.mjs" >"$run/relay.log" 2>&1 &
relay=$!
(cd "$repository/Services/relay-cloudflare" && npm run build >/dev/null)
for _ in $(seq 1 200); do
    [[ -f "$relay_root/relay.json" ]] && break
    kill -0 "$relay" 2>/dev/null || { cat "$run/relay.log" >&2; exit 1; }
    sleep 0.1
done
[[ -f "$relay_root/relay.json" ]] || { echo "The local relay did not start" >&2; cat "$run/relay.log" >&2; exit 1; }
setting() { /usr/bin/plutil -extract "$1" raw -o - "$relay_root/relay.json"; }

printf '#!/bin/sh\nexec python3 "%s" "$@"\n' "$repository/script/standalone_launchctl.py" >"$run/launchctl"
chmod 700 "$run/launchctl"
/usr/bin/plutil -extract serverEnvironment json -o "$run/jobs/relay-environment.json" "$relay_root/relay.json"
export MYTERM_TEST_SERVER_HOME="$run/home" MYTERM_TEST_SERVER_LAUNCHCTL="$run/launchctl"
export MYTERM_TEST_SERVER_JOBS="$run/jobs"
MYTERM_TEST_RELAY_ADDRESS=$(setting serverEnvironment.MYTERM_TEST_RELAY_ADDRESS)
MYTERM_TEST_RELAY_CA=$(setting serverEnvironment.MYTERM_TEST_RELAY_CA)
export MYTERM_TEST_RELAY_ADDRESS MYTERM_TEST_RELAY_CA MYTERM_TEST_NO_BROWSER=1

# E2E_UPDATE=1 also updates the server to a second version while terminals are open. The same
# programs under a new version number are a new build to the server, which compares where they run from.
newer=""
if [[ "${E2E_UPDATE:-}" == 1 ]]; then
    newer="$run/newer/myterm.app"
    mkdir -p "$run/newer"
    cp -R "$app" "$newer"
    /usr/bin/plutil -replace CFBundleShortVersionString -string 1.0.1 "$newer/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleVersion -string 2 "$newer/Contents/Info.plist"
    sed -i '' 's/"version":"1.0.0","build":"1"/"version":"1.0.1","build":"2"/' \
        "$newer/Contents/Resources/MyTermServerManifest.json"
fi

# From here on the server side is the manager commands in docs/MAC_SERVER.md.
installer="$app/Contents/MacOS/MyTermServerManager"
"$installer" install --instance e2e --startup login >"$run/install.json"
status="$("$installer" status --instance e2e)"
url="$(/usr/bin/plutil -extract manager raw -o - - <<<"$status")"
url="${url#file://}"
manager="$(printf '%b' "${url//\%/\\x}")"
[[ -x "$manager" ]] || { echo "The documented way to find the manager gave: $manager" >&2; exit 1; }
socket="$(/usr/bin/plutil -extract socketPath raw -o - - <<<"$status")"
runtime="${socket%/terminal.sock}"
rm -rf "$app" # The DMG is unmounted after installation.

"$manager" account create --instance e2e >"$run/create.json" 2>"$run/create.log" &
creating=$!
address=""
for _ in $(seq 1 300); do
    address=$(sed -n 's/^Sign in to continue: \([^ ]*\).*/\1/p' "$run/create.log")
    [[ -n "$address" ]] && break
    kill -0 "$creating" 2>/dev/null || { cat "$run/create.log" >&2; exit 1; }
    sleep 0.1
done
[[ -n "$address" ]] || { echo "No sign-in address was printed" >&2; cat "$run/create.log" >&2; exit 1; }
# What the person's browser does with the address.
callback=$(curl -fsS -H 'Content-Type: application/json' -d "{\"url\":\"$address\"}" "$(setting signIn)" |
    /usr/bin/plutil -extract callback raw -o - -)
curl -fsS "$callback" >/dev/null
wait "$creating" || { cat "$run/create.log" >&2; exit 1; }
cat "$run/create.log" >&2
"$manager" agent-hooks install all --instance e2e
"$manager" account status --instance e2e

status_of_tests=0
MYTERM_STANDALONE_RELAY_ORIGIN="$(setting relayOrigin)" \
MYTERM_STANDALONE_RELAY_HTTP="$(setting relayHTTP)" \
MYTERM_STANDALONE_MANAGER="$manager" \
MYTERM_STANDALONE_INSTANCE=e2e \
MYTERM_STANDALONE_RUNTIME="$runtime" \
MYTERM_STANDALONE_FOLDER="$run" \
MYTERM_STANDALONE_UPDATE="$newer" \
    swift test --skip-build --package-path "$repository/Packages/MyTermRemote" --filter standaloneServerPhone \
    2>&1 | tee "$run/tests.log" || status_of_tests=$?
# A filter that matches nothing exits 0, which must not read as a pass.
grep -q "STANDALONE complete" "$run/tests.log" || status_of_tests=1
[[ "$status_of_tests" == 0 ]] || exit "$status_of_tests"

# The stand-in only imitates launchd, so the login items are also given to the real one, under
# labels made from this run's folder. Each is a copy that adds where the test's relay and home are.
"$run/launchctl" shutdown
leftover=$(leftovers)
[[ -z "$leftover" ]] || kill -9 $leftover 2>/dev/null || true
for plist in "$run"/home/Library/LaunchAgents/*.plist; do
    [[ "$(/usr/bin/plutil -extract RunAtLoad raw -o - "$plist")" == true ]] || continue
    copy="$run/jobs/${plist##*/}"
    cp "$plist" "$copy"
    for name in HOME MYTERM_TEST_SERVER_HOME MYTERM_TEST_SERVER_LAUNCHCTL MYTERM_TEST_SERVER_JOBS \
        MYTERM_TEST_RELAY_ADDRESS MYTERM_TEST_RELAY_CA MYTERM_TEST_NO_BROWSER; do
        value=${!name}
        [[ "$name" != HOME ]] || value="$run/home"
        /usr/bin/plutil -insert "EnvironmentVariables.$name" -string "$value" "$copy"
    done
    label=$(/usr/bin/plutil -extract Label raw -o - "$copy")
    [[ "$label" == com.gordonbeeming.myterm.local-terminal.* ]] || { echo "Unexpected label $label" >&2; exit 1; }
    ! launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || { echo "$label is already loaded" >&2; exit 1; }
    launchctl bootstrap "gui/$(id -u)" "$copy"
    loaded+=("gui/$(id -u)/$label")
done
[[ ${#loaded[@]} == 2 ]] || { echo "Expected a server and a session owner to start at login" >&2; exit 1; }
for _ in $(seq 1 100); do
    status="$("$manager" status --instance e2e)"
    /usr/bin/plutil -extract frontendPID raw -o - - <<<"$status" >/dev/null 2>&1 &&
        /usr/bin/plutil -extract sessionOwnerPID raw -o - - <<<"$status" >/dev/null 2>&1 && break
    sleep 0.1
done
for job in "${loaded[@]}"; do launchctl print "$job" | grep -E "state =|pid =|program ="; done
echo "$status"
/usr/bin/plutil -extract frontendPID raw -o - - <<<"$status" >/dev/null
/usr/bin/plutil -extract sessionOwnerPID raw -o - - <<<"$status" >/dev/null
echo "launchd started both login items, and the server reports running."
