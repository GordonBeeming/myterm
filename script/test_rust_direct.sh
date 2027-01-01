#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

# One build folder for every server test, as a second copy takes gigabytes.
export CARGO_TARGET_DIR="$root/Services/terminal-state/target"
fixture="$(mktemp -d /tmp/myterm-direct-tests.XXXXXXXX)"
fixture_pid=''
owner_pid=''
cargo_pid=''
cleanup() {
    local status=$?
    local pid
    trap - EXIT
    if [[ -n "$cargo_pid" ]]; then
        touch "$fixture/stop"
        if [[ -n "$fixture_pid" ]]; then kill -CONT "$fixture_pid" 2>/dev/null || true; fi
        if [[ -n "$owner_pid" ]]; then kill -CONT "$owner_pid" 2>/dev/null || true; fi
        if ! wait "$cargo_pid"; then status=1; fi
        for pid in "$fixture_pid" "$owner_pid"; do
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
                echo "Direct fixture process $pid is still running" >&2
                status=1
            fi
        done
    fi
    if [[ "$status" != 0 && -f "$fixture/rust.log" ]]; then
        cat "$fixture/rust.log" >&2
    fi
    rm -rf "$fixture"
    exit "$status"
}
trap cleanup EXIT

(
    umask 077
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
        -subj /CN=myterm-direct-fixture -addext 'subjectAltName=DNS:myterm-direct-fixture' \
        -addext 'basicConstraints=critical,CA:FALSE' -keyout "$fixture/key.pem" -out "$fixture/server.pem"
    openssl rand -out "$fixture/credential" 32
    openssl rand -out "$fixture/wrong-credential" 32
)
fingerprint="$(openssl x509 -in "$fixture/server.pem" -outform DER | shasum -a 256 | cut -d ' ' -f 1)"

# Build before starting the bounded fixture lifetime.
python3 -B Vendor/MyTermApproval/prepare.py --swift-host
swift build --jobs 8 --build-tests
test_bundle="$(swift build --show-bin-path)/MyTermPlatformTests.xctest"
test_class=MyTermPlatformTests.DirectRustTerminalConnectionTests
waiting_class=MyTermPlatformTests.DirectRustTerminalConnectionOfflineTests
initial_tests=(
    "$waiting_class/testAuthenticatedSwiftClientReattachesToSameRustPTYAfterStall"
    "$test_class/testDirectEndpointRejectsConfigurationWritableByOtherUsers"
    "$test_class/testExplicitDirectConfigurationNeverFallsBackToLocal"
    "$waiting_class/testFreshNativeViewImportsDirectCheckpointThenAppliesResizeAndLiveOutputInOrder"
)
initial_selection="$(IFS=,; printf '%s' "${initial_tests[*]}")"
python3 Services/terminal-state/dependencies/prepare.py
cargo +1.99.1 test --locked --manifest-path Services/local-terminal/Cargo.toml --no-run
MYTERM_DIRECT_FIXTURE_DIR="$fixture" cargo +1.99.1 test --locked \
    --manifest-path Services/local-terminal/Cargo.toml \
    frontend::tests::direct_bridge_drains_accepted_input_when_tls_output_fails -- --exact --ignored
MYTERM_DIRECT_FIXTURE_DIR="$fixture" cargo +1.99.1 test --locked \
    --manifest-path Services/local-terminal/Cargo.toml \
    tests::serves_swift_direct_integration_fixture -- --exact --ignored > "$fixture/rust.log" 2>&1 &
cargo_pid="$!"
await_fixture() {
    local marker="$1"
    for ((i = 0; i < 150; i++)); do
        if [[ -f "$fixture/$marker" ]]; then return 0; fi
        if ! kill -0 "$cargo_pid" 2>/dev/null; then break; fi
        sleep 0.1
    done
    echo "Rust Direct fixture did not publish $marker" >&2
    return 1
}
await_fixture ready
read -r fixture_pid owner_pid port < "$fixture/ready"
printf 'Direct fixture bound to 127.0.0.1:%s, frontend PID %s, owner PID %s\n' "$port" "$fixture_pid" "$owner_pid"

export MYTERM_DIRECT_FIXTURE_DIR="$fixture" MYTERM_DIRECT_FIXTURE_PID="$fixture_pid"
export MYTERM_DIRECT_FIXTURE_OWNER="$owner_pid" MYTERM_DIRECT_FIXTURE_PORT="$port" MYTERM_DIRECT_FIXTURE_PIN="$fingerprint"
# The fixture has a fixed lifetime. Run its already-built test bundle without discovering unrelated SwiftPM tests.
xcrun xctest -XCTest "$initial_selection" "$test_bundle"
touch "$fixture/replace"
await_fixture replacement
read -r fixture_pid replacement_owner replacement_port < "$fixture/replacement"
[[ "$replacement_owner" == "$owner_pid" && "$replacement_port" == "$port" ]]
export MYTERM_DIRECT_FIXTURE_PID="$fixture_pid"
xcrun xctest -XCTest "$test_class/testRestartedSwiftProcessReattachesToSavedDirectShell" "$test_bundle"
