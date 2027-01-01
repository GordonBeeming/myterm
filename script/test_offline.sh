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
[ "${#categories[@]}" -gt 0 ] || { sed -n '2,11s/^# \{0,1\}//p' "$0" >&2; exit 64; }

# A test must not find the server this shell is running in. MYTERM_TEST_* are settings for the tests,
# such as MYTERM_TEST_OLD_OWNER, which names a real earlier release to move from.
for name in $(env | sed -n 's/^\(MYTERM[A-Z_]*\)=.*/\1/p'); do
    case "$name" in MYTERM_TEST_*) ;; *) unset "$name" ;; esac
done

logs="$(mktemp -d "${TMPDIR:-/tmp}/myterm-offline.XXXXXX")"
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
# The test with two Macs is compiled only by its own script.
sed -i '' 's|^mac \(.* AccountTwoMacOfflineTests/\)|two-macs \1|' "$logs/chosen"
chosen() { awk -v stack="$1" '$1 == stack { print $3 }' "$logs/chosen" | sort -u; }
failed=()

# Each server test runs in a process of its own: they set up servers that must not see each other's
# environment.
server() {
    export CARGO_TARGET_DIR="$root/Services/terminal-state/target"
    python3 Services/terminal-state/dependencies/prepare.py
    cargo +1.99.1 test --locked --manifest-path Services/local-terminal/Cargo.toml \
        --features offline-tests --no-run --message-format=json >"$logs/build.json"
    python3 - "$logs/build.json" >"$logs/programs" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    message = json.loads(line)
    if message.get("executable") and message["profile"]["test"]:
        print(message["executable"])
PY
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

# What the Swift tests read from the Rust side. They skip themselves without it.
fixtures() {
    [ -z "${MYTERM_ENROLLMENT_RUST_BINARY:-}" ] || return 0
    mkdir -p "$logs/fixtures"
    # shellcheck source=Services/terminal-state/fixtures.sh
    source Services/terminal-state/fixtures.sh
    write_fixtures "$logs/fixtures" offline >"$logs/fixtures.log" 2>&1 || { tail -20 "$logs/fixtures.log"; return 1; }
}

# Runs the chosen suites of one Swift package, and fails when a suite it asked for didn't run.
swift_suites() {
    local stack="$1" filter ran wanted
    shift
    if [ "${#names[@]}" -gt 0 ]; then
        filter="$(chosen "$stack" | sed 's/$/$/' | paste -sd '|' -)"
    else
        filter="$(chosen "$stack" | sed 's|/.*|/|' | sort -u | paste -sd '|' -)"
    fi
    swift test "$@" --parallel --num-workers 4 --filter "$filter" --xunit-output "$logs/$stack.xml" \
        >"$logs/$stack.log" 2>&1 || { tail -40 "$logs/$stack.log"; return 1; }
    ran="$(cat "$logs/$stack"*.xml | grep -o '<testcase ' | wc -l | tr -d ' ')"
    wanted="$(chosen "$stack" | wc -l | tr -d ' ')"
    echo "$ran $stack tests ran without a failure."
    grep -hiE "skipped( -|:| after)" "$logs/$stack.log" | sort -u | sed 's/^/skipped: /' || true
    [ "$ran" -ge "$wanted" ] || { echo "$wanted were asked for." >&2; return 1; }
}

mac() {
    fixtures || return 1
    python3 -B Vendor/MyTermApproval/prepare.py --swift-host
    swift_suites mac
}

remote() {
    fixtures || return 1
    swift_suites remote --package-path Packages/MyTermRemote
}

phone() {
    COMPANION_RESULT_PATH="$logs/phone.xcresult" bash script/test_companion.sh --offline $(chosen phone | sed 's|/.*||' | sort -u) \
        >"$logs/phone.log" 2>&1 || { tail -40 "$logs/phone.log"; return 1; }
    grep -E "Executed [0-9]+ tests" "$logs/phone.log" | tail -1
}

go_tests() {
    local folder
    for folder in Services/relay Services/push-gateway; do
        (cd "$folder" && go test -race -tags offline ./...) || return 1
    done
}

# Installs what package-lock.json names when it isn't there yet.
node_tests() {
    [ -d "$1/node_modules" ] || npm ci --prefix "$1"
    npm run test:offline --prefix "$1"
}

scripts() {
    node_tests Services/relay-cloudflare && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 node_tests Services/relay/tests/browser
}

# Two app models, two real servers and a relay: the script builds and starts what the test needs.
two_macs() { bash script/test_two_mac_end_to_end.sh >"$logs/two-macs.log" 2>&1 || { tail -40 "$logs/two-macs.log"; return 1; }; }

run() {
    [ -n "$(chosen "$1")" ] || return 0
    echo "== $1"
    "$2" || failed+=("$1")
}
run server server
run mac mac
run two-macs two_macs
run remote remote
run phone phone
run go go_tests
run script scripts
[ "${#failed[@]}" -eq 0 ] || { echo "Failed: ${failed[*]}. Logs: $logs" >&2; exit 1; }
echo "All offline tests passed: ${categories[*]}."
