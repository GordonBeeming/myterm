#!/bin/bash
# A second Mac joining an account: two app models, two real myterm-servers and the relay running
# locally, with no window. Everything is in a temporary folder and stopped afterwards.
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
(cd "$repository/Services/local-terminal" && cargo +1.99.1 build --bin myterm-server)

run=""
relay_pid=""
cleanup() {
    [[ -n "$run" ]] || return 0
    if [[ -n "$relay_pid" ]]; then
        kill "$relay_pid" 2>/dev/null || true
        wait "$relay_pid" 2>/dev/null || true
        relay_pid=""
    fi
    # Session owners detach on purpose; each names this run's folder in its command line.
    local left
    left=$(ps -axww -o pid=,command= | awk -v marker="${run##*/}" 'index($0, marker) { print $1 }')
    [[ -z "$left" ]] || kill $left 2>/dev/null || true
    rm -rf "$run"
    run=""
}
trap cleanup EXIT

# One account from nothing, with the second Mac approved as `$1` says.
round() {
    run=$(mktemp -d /tmp/mt-2m-XXXXXX)
    cp "$CARGO_TARGET_DIR/debug/myterm-server" "$run/myterm-server"
    codesign --force --sign "$identity" --options runtime --identifier com.gordonbeeming.myterm.dev.local-terminal \
        "$run/myterm-server"

    "$repository/script/test_account_end_to_end.sh" --relay >"$run/relay.log" 2>&1 &
    relay_pid=$!
    local settings=""
    for _ in $(seq 1 180); do
        settings=$(sed -n 's/^relay running until interrupted; settings in //p' "$run/relay.log")
        [[ -z "$settings" ]] || break
        kill -0 "$relay_pid" 2>/dev/null || break
        sleep 1
    done
    [[ -n "$settings" ]] || { echo "The relay did not start:" >&2; cat "$run/relay.log" >&2; exit 1; }

    echo "== approving with the $1"
    E2E_TWO_MAC_APPROVE="$1" E2E_TWO_MAC_RELAY="$settings" E2E_TWO_MAC_ROOT="$run" \
        E2E_TWO_MAC_SERVER="$run/myterm-server" \
        swift test --package-path "$repository" --filter AccountTwoMacOfflineTests \
        -Xswiftc -DMYTERM_RUST_WORKSPACES -Xswiftc -DMYTERM_WEZTERM_CHECKPOINT \
        -Xswiftc -DMYTERM_LOCAL_RUST_TERMINAL \
        -Xswiftc -DMYTERM_ISOLATED_RUST_WORKSPACES -Xswiftc -DMYTERM_TEST_RELAY_HOOK
    cleanup
}
round app
round server-command
