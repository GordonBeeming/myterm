#!/usr/bin/env bash
# Runs the tests that wait, which CI leaves out. "Test packs" in AGENTS.md says when to run which.
#
#   script/test_offline.sh <category>... [--stack <name>]... [--name <text>]...
#   script/test_offline.sh all
#
# Categories: sessions conversations relay app phone updates.
# Stacks: server mac remote phone go script. Without --stack, every stack that has such a test runs.
# --name keeps only the tests whose names contain the text.
# WORKERS is how many server tests run at a time (6).
# KEEP_LOGS=1 keeps the logs of a run that passed.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
known="sessions conversations relay app phone updates"
categories=() stacks=() names=()
while [ $# -gt 0 ]; do
    case "$1" in
        --stack) stacks+=("${2:?--stack needs a name}"); shift 2 ;;
        --name) names+=("${2:?--name needs a text}"); shift 2 ;;
        all) for category in $known; do categories+=("$category"); done; shift ;;
        *) case " $known " in
               *" $1 "*) categories+=("$1"); shift ;;
               *) echo "There is no category $1. Use: $known all" >&2; exit 64 ;;
           esac ;;
    esac
done
[ "${#categories[@]}" -gt 0 ] || { sed -n '2,12s/^# \{0,1\}//p' "$0" >&2; exit 64; }

# A test must not find the server this shell is running in. MYTERM_TEST_* are settings for the tests,
# such as MYTERM_TEST_OLD_OWNER, which names a real earlier release to move from.
for name in $(env | sed -n 's/^\(MYTERM[A-Z_]*\)=.*/\1/p'); do
    case "$name" in MYTERM_TEST_*) ;; *) unset "$name" ;; esac
done

logs="$(mktemp -d "${TMPDIR:-/tmp}/myterm-offline.XXXXXX")"
# What the tests and their tools put in the temporary folder goes with this one. Sockets sit in it,
# and a socket's path can't be long.
scratch="$(mktemp -d /private/tmp/mto.XXXXXX)"
export TMPDIR="$scratch"
# A run beside this one has programs of its own going, which are not left behind yet.
# The last run to end looks for programs from all of them, so each one that ends leaves its list of what
# was there before it. A program in the last run's list can come from a run that started earlier.
runs="$root/.build/offline-runs"
ended="$root/.build/offline-runs-ended"
mkdir -p "$runs" "$ended"
# Held while a run joins and while one leaves, so that none starts programs during the last one's look.
# The tests run without it. It goes with this process if that is ended.
lock() { exec 9>"$root/.build/offline-runs.lock"; lockf 9; }
unlock() { exec 9>&-; }
run_beside() {
    local file
    for file in "$runs"/*; do
        [ -e "$file" ] || continue
        if kill -0 "${file##*/}" 2>/dev/null; then return 0; fi
        rm -f "$file"
    done
    return 1
}
lock
run_beside || rm -f "$ended"/*
script/check_leftovers.sh start "$logs/before"
: >"$runs/$$"
unlock
# Keeps only what was there before every one of the runs.
join_lists() {
    local file
    for file in "$ended"/*; do
        [ -e "$file" ] || continue
        comm -12 "$logs/before.programs" "$file" >"$logs/joined"
        mv "$logs/joined" "$logs/before.programs"
    done
}
passed=
finish() {
    local status=$? left=
    trap - EXIT
    # Programs the tests copied into this run's own folder can only be its own.
    script/check_leftovers.sh under "$scratch" || left=1
    lock
    rm -f "$runs/$$"
    if run_beside; then
        cp "$logs/before.programs" "$ended/$$"
        echo "Another run of this checkout is still going, so that one looks for programs left running."
    else
        join_lists
        script/check_leftovers.sh check "$logs/before" || left=1
        rm -f "$ended"/*
    fi
    unlock
    if [ -n "$left" ]; then
        echo "A test, here or in a run beside this one, didn't end what it started." >&2
        echo "See \"What a test leaves behind\" in AGENTS.md." >&2
        [ "$status" -ne 0 ] || status=1
    fi
    rm -rf "$scratch"
    if [ -n "$passed" ] && [ "$status" -eq 0 ] && [ -z "${KEEP_LOGS:-}" ]; then rm -rf "$logs"; fi
    exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
python3 script/check_ci_tests.py --list >"$logs/all"
awk -v categories=" ${categories[*]} " -v stacks=" ${stacks[*]-} " '
    index(categories, " " $2 " ") && (stacks == "  " || index(stacks, " " $1 " "))' "$logs/all" >"$logs/chosen"
if [ "${#names[@]}" -gt 0 ]; then
    printf '%s\n' "${names[@]}" >"$logs/names"
    grep -F -f "$logs/names" "$logs/chosen" >"$logs/kept" || true
    mv "$logs/kept" "$logs/chosen"
fi
[ -s "$logs/chosen" ] || { echo "No offline test matches." >&2; exit 1; }
echo "$(wc -l <"$logs/chosen" | tr -d ' ') offline tests. Logs: $logs"
# These need a relay, servers and more set up around them, which a script of their own does.
awk '$3 ~ /^AccountTwoMacOfflineTests\// { $1 = "two-macs" }
     $3 ~ /^AccountEndToEndOfflineTests\// { $1 = "account" }
     $3 ~ /^StandaloneServerPhoneOfflineTests\// { $1 = "standalone" }
     $3 ~ /^ServerRestartLiveOfflineTests\// { $1 = "signed" }
     $3 ~ /^DirectRustTerminalConnectionOfflineTests\// { $1 = "direct" }
     { print }' "$logs/chosen" >"$logs/sorted"
mv "$logs/sorted" "$logs/chosen"
chosen() { awk -v stack="$1" '$1 == stack { print $3 }' "$logs/chosen" | sort -u; }
failed=()

# Runs a command with its output in a log, shown only when the command fails. The subshell stops at
# the first failure inside it. Bash turns that off for everything called in an `if` or a `||` list,
# so the status is read afterwards instead.
logged() {
    local log="$1" status
    shift
    set +e
    (set -e; "$@") >"$log" 2>&1
    status=$?
    set -e
    if [ "$status" -ne 0 ]; then
        tail -40 "$log"
        grep -hE "^Test Case .* failed \(|: error: |^✘ |^✖ |^ *--- FAIL" "$log" | sort -u | head -40 || true
        echo "The whole log: $log"
    fi
    return "$status"
}

# The tests that may skip themselves: they need the real agents, vite or a network address, are a
# measurement, or can't start near the end of an hour. Any other skip is a test that didn't run.
# testNormalTabsAndSplits... expects an earlier server:
# see https://github.com/GordonBeeming/myterm/issues/358
may_skip='testAViteDevServerReloadsAPageInPlace|CodexRecoveryE2EOfflineTests|RemoteBrowserProxyWebViewOfflineTests'
may_skip="$may_skip|testNormalTabsAndSplitsUseSeparateRustOwnedShellsAndKeepSavedOwnership|measurement|production backup alarms finish a bounded D1 fallback"
no_unexpected_skips() {
    local skipped
    skipped="$(grep -hE "^Test Case .* skipped \(|^[^ ]+ +Test .* skipped|# SKIP|^ *--- SKIP" "$@" | sort -u || true)"
    [ -n "$skipped" ] || return 0
    grep -E "$may_skip" <<<"$skipped" | sed 's/^/may skip: /' || true
    skipped="$(grep -vE "$may_skip" <<<"$skipped" || true)"
    [ -z "$skipped" ] || { echo "These skipped themselves:" >&2; echo "$skipped" >&2; return 1; }
}

# Reads what cargo built, and prints the test programs among it.
test_programs() {
    python3 - "$1" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    message = json.loads(line)
    if message.get("executable") and message["profile"]["test"]:
        print(message["executable"])
PY
}

# Each server test runs in a process of its own: they set up servers that must not see each other's
# environment.
server() {
    export CARGO_TARGET_DIR="$root/Services/terminal-state/target"
    python3 Services/terminal-state/dependencies/prepare.py
    cargo +1.99.1 test --locked --manifest-path Services/local-terminal/Cargo.toml \
        --features offline-tests --no-run --message-format=json >"$logs/build.json"
    test_programs "$logs/build.json" >"$logs/programs"
    chosen server >"$logs/marked"
    : >"$logs/queue"
    while IFS= read -r program; do
        "$program" --list 2>/dev/null | sed -n 's/: test$//p' | while IFS= read -r test; do
            grep -qxF "${test##*::}" "$logs/marked" || continue
            printf '%s\0%s\0' "$program" "$test" >>"$logs/queue"
        done
    done <"$logs/programs"
    local missing
    missing="$(tr '\0' '\n' <"$logs/queue" | sed 's/.*:://' | sort -u | comm -13 - "$logs/marked")"
    [ -z "$missing" ] || { echo "Not in any test program: $missing" >&2; return 1; }
    export logs
    (cd Services/local-terminal && xargs -0 -n 2 -P "${WORKERS:-6}" bash -c '
        log="$logs/$(basename "$1")-${2//::/.}.log"
        started=$SECONDS
        if "$1" --exact "$2" --test-threads=1 >"$log" 2>&1 && grep -q "^test result: ok. 1 passed" "$log"; then
            echo "ok      $((SECONDS - started))s $2"
        else
            echo "FAILED  $((SECONDS - started))s $2  ($log)"
            exit 1
        fi' offline <"$logs/queue")
}

write_rust_side() {
    mkdir -p "$logs/fixtures"
    # shellcheck source=Services/terminal-state/fixtures.sh
    source Services/terminal-state/fixtures.sh
    write_fixtures "$logs/fixtures" offline
    cargo +1.99.1 test --locked --manifest-path Services/local-terminal/Cargo.toml --bin myterm-server \
        --features offline-tests --no-run --message-format=json >"$logs/fixtures/build.json"
    MYTERM_RUST_RELAY_TEST_EXECUTABLE="$(test_programs "$logs/fixtures/build.json")"
    test -x "$MYTERM_RUST_RELAY_TEST_EXECUTABLE"
    export MYTERM_RUST_RELAY_TEST_EXECUTABLE TEST_ACCOUNT_SERVER="$MYTERM_RUST_RELAY_TEST_EXECUTABLE"
    # A server refuses to run without an Apple signing team. Signed as a copy, so cargo's own stays as built.
    source script/select_signing_identity.sh
    local identity server="$scratch/myterm-server"
    identity="$(myterm_select_signing_identity 0)"
    cp "$MYTERM_ENROLLMENT_RUST_BINARY" "$server"
    codesign --force --sign "$identity" --options runtime --identifier com.gordonbeeming.myterm.dev.local-terminal "$server"
    export MYTERM_TEST_RUST_RESTART_SERVER="$server"
    export -p | grep -E '^declare -x (MYTERM_|TEST_ACCOUNT_SERVER=)' | sed 's/^declare -x/export/' >"$logs/written"
    mv "$logs/written" "$logs/rust-side"
}

# What the other tests need from the Rust side: files it wrote and the programs themselves. They
# skip themselves without it. Written once for all stacks.
rust_side() {
    [ -s "$logs/rust-side" ] || logged "$logs/fixtures.log" write_rust_side
    # shellcheck source=/dev/null
    source "$logs/rust-side"
}

# Runs the chosen suites of one Swift package, and fails when a test it asked for didn't run.
swift_suites() {
    local stack="$1" filter ran wanted
    shift
    if [ "${#names[@]}" -gt 0 ]; then
        # Swift Testing puts a function's arguments after its name, XCTest nothing.
        filter="$(chosen "$stack" | sed 's/$/([(]|$)/' | paste -sd '|' -)"
    else
        filter="$(chosen "$stack" | sed 's|/.*|/|' | sort -u | paste -sd '|' -)"
    fi
    # Without --verbose a parallel run says nothing about a test that skipped itself.
    logged "$logs/$stack.log" swift test "$@" --parallel --num-workers 4 --verbose --filter "$filter" \
        --xunit-output "$logs/$stack.xml"
    ran="$(cat "$logs/$stack"*.xml | grep -o '<testcase ' | wc -l | tr -d ' ')"
    wanted="$(chosen "$stack" | wc -l | tr -d ' ')"
    echo "$ran $stack tests ran without a failure."
    [ "$ran" -ge "$wanted" ] || { echo "$wanted were asked for." >&2; return 1; }
    no_unexpected_skips "$logs/$stack.log"
}

mac() {
    rust_side
    MYTERM_TEST_FISH_BINARY="${MYTERM_TEST_FISH_BINARY:-$(command -v fish || true)}"
    [ -n "$MYTERM_TEST_FISH_BINARY" ] || { echo "Install fish: some tests run it." >&2; return 1; }
    export MYTERM_TEST_FISH_BINARY
    python3 -B Vendor/MyTermApproval/prepare.py --swift-host
    swift_suites mac
}

# A server answers only an app with MyTerm's identity and a hardened runtime, which the system's test
# runner lacks. A signed copy of it has both. A hardened program ignores DYLD_ variables, so the copy
# sits where its own relative library paths lead to Xcode's test libraries.
signed() {
    rust_side
    source script/select_signing_identity.sh
    local home="$logs/signed" identity developer products test
    identity="$(myterm_select_signing_identity 0)"
    developer="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
    python3 -B Vendor/MyTermApproval/prepare.py --swift-host
    swift build --build-tests >"$logs/swift-build-signed.log"
    products="$(swift build --show-bin-path)"
    mkdir -p "$home/usr" "$home/Library/Xcode/bin"
    ln -s "$developer/Library/Frameworks" "$home/Library/Frameworks"
    ln -s "$developer/Library/PrivateFrameworks" "$home/Library/PrivateFrameworks"
    ln -s "$developer/usr/lib" "$home/usr/lib"
    cp "$(xcrun --find xctest)" "$home/Library/Xcode/bin/xctest"
    codesign --force --sign "$identity" --options runtime --identifier com.gordonbeeming.myterm.dev \
        "$home/Library/Xcode/bin/xctest"
    cp -cR "$products/MyTermTests.xctest" "$home/"
    find "$products" -maxdepth 1 -name '*.bundle' -exec ln -s {} "$home/" \;
    codesign --force --sign "$identity" --options runtime "$home/MyTermTests.xctest"
    test="$(chosen signed | sed 's/^/MyTermTests./' | paste -sd ',' -)"
    logged "$logs/signed.log" "$home/Library/Xcode/bin/xctest" -XCTest "$test" "$home/MyTermTests.xctest"
    grep -E "Executed [0-9]+ test" "$logs/signed.log" | tail -1
    no_unexpected_skips "$logs/signed.log"
}

remote() {
    rust_side
    swift_suites remote --package-path Packages/MyTermRemote
}

phone() {
    export COMPANION_RESULT_PATH="$logs/phone.xcresult"
    # shellcheck disable=SC2046
    logged "$logs/phone.log" bash script/test_companion.sh --offline $(chosen phone | sed 's|/.*||' | sort -u)
    grep -E "Executed [0-9]+ tests" "$logs/phone.log" | tail -1
    no_unexpected_skips "$logs/phone.log"
}

go_tests() {
    local folder
    for folder in Services/relay Services/push-gateway; do
        logged "$logs/go-${folder##*/}.log" go -C "$folder" test -v -race -tags offline ./...
        echo "$folder passed."
        no_unexpected_skips "$logs/go-${folder##*/}.log"
    done
}

# Installs what package-lock.json names when it isn't there yet.
node_tests() {
    local log="$logs/node-${1##*/}.log"
    [ -d "$1/node_modules" ] || npm ci --prefix "$1"
    logged "$log" npm run test:offline --prefix "$1"
    grep -E '^(ℹ|#) (tests|pass|skipped) ' "$log" || echo "$1 passed."
    no_unexpected_skips "$log"
}

scripts() {
    rust_side
    swift build --package-path Packages/MyTermRemote --build-tests >"$logs/swift-build.log"
    export MYTERM_ACCOUNT_SWIFT=1 MYTERM_RELAY_NATIVE_STORAGE=1 MYTERM_RELAY_SWIFT_PREBUILT=1
    export MYTERM_APPROVAL_SWIFT_PACKAGE="$root/Packages/MyTermRemote"
    export MYTERM_RELAY_ROUTING_AUTHORITY_BINARY="$MYTERM_ENROLLMENT_RUST_BINARY"
    node_tests Services/relay-cloudflare
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 node_tests Services/relay/tests/browser
}

# Each script builds and starts what its test needs, and removes it again.
two_macs() { logged "$logs/two-macs.log" bash script/test_two_mac_end_to_end.sh; }
account() { logged "$logs/account.log" bash script/test_account_end_to_end.sh; }
direct() { logged "$logs/direct.log" bash script/test_rust_direct.sh && no_unexpected_skips "$logs/direct.log"; }
standalone() { logged "$logs/standalone.log" bash script/test_standalone_server_end_to_end.sh; }

run() {
    [ -n "$(chosen "$1")" ] || return 0
    echo "== $1"
    local started=$SECONDS status
    # Not in an `if`, for the same reason as in `logged`.
    set +e
    (set -e; "$2")
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then echo "$1 passed in $((SECONDS - started))s."; else failed+=("$1"); fi
}
run server server
run mac mac
run signed signed
run two-macs two_macs
run direct direct
run account account
run standalone standalone
run remote remote
run phone phone
run go go_tests
run script scripts
[ "${#failed[@]}" -eq 0 ] || { echo "Failed: ${failed[*]}. Logs: $logs" >&2; exit 1; }
passed=1
echo "All offline tests passed: ${categories[*]}."
