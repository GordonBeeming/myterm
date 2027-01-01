#!/usr/bin/env bash
# Runs the server tests that mostly wait, which CI leaves out. Run it before a pull request that
# touches how sessions or conversations move, restart, resume or are handed over.
#
#   script/test_server_slow.sh [name...]   only the slow tests whose names contain one of these
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
crate="$root/Services/local-terminal"
workers="${SLOW_TEST_WORKERS:-6}"
# A test must not find the server this shell is running in. MYTERM_TEST_* are settings for the tests,
# such as MYTERM_TEST_OLD_OWNER, which names a real earlier release to move from.
for name in $(env | sed -n 's/^\(MYTERM[A-Z_]*\)=.*/\1/p'); do
    case "$name" in MYTERM_TEST_*) ;; *) unset "$name" ;; esac
done
logs="$(mktemp -d "${TMPDIR:-/tmp}/myterm-slow.XXXXXX")"
export CARGO_TARGET_DIR="$root/Services/terminal-state/target"
python3 "$root/Services/terminal-state/dependencies/prepare.py"
cargo +1.99.1 test --locked --manifest-path "$crate/Cargo.toml" --features slow-tests --no-run \
    --message-format=json >"$logs/build.json"
python3 - "$logs/build.json" >"$logs/programs" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    message = json.loads(line)
    if message.get("executable") and message["profile"]["test"]:
        print(message["executable"])
PY

grep -rhA4 'not(feature = "slow-tests")' "$crate/src" "$crate/tests" \
    | sed -n 's/^ *\(async \)\{0,1\}fn \([a-z0-9_]*\)(.*/\2/p' | sort -u >"$logs/marked"
: >"$logs/queue"
found=0
while IFS= read -r program; do
    "$program" --list 2>/dev/null | sed -n 's/: test$//p' | while IFS= read -r test; do
        grep -qxF "${test##*::}" "$logs/marked" || continue
        if [ $# -gt 0 ]; then
            matched=""
            for wanted in "$@"; do case "$test" in *"$wanted"*) matched=1 ;; esac; done
            [ -n "$matched" ] || continue
        fi
        printf '%s\0%s\0' "$program" "$test" >>"$logs/queue"
    done
done <"$logs/programs"
found=$(($(tr -cd '\0' <"$logs/queue" | wc -c) / 2))
[ "$found" -gt 0 ] || { echo "No slow test matches." >&2; exit 1; }
echo "$found slow tests, $workers at a time. Logs: $logs"

# Each in a process of its own, as they set up servers that must not see each other's environment.
cd "$crate"
export logs
status=0
xargs -0 -n 2 -P "$workers" bash -c '
    log="$logs/$(basename "$1")-${2//::/.}.log"
    started=$SECONDS
    if "$1" --exact "$2" --test-threads=1 >"$log" 2>&1 && grep -q "^test result: ok. 1 passed" "$log"; then
        echo "ok      $((SECONDS - started))s $2"
    else
        echo "FAILED  $((SECONDS - started))s $2  ($log)"
        exit 1
    fi' slow <"$logs/queue" || status=1
[ "$status" = 0 ] && echo "All $found passed." || echo "Some failed." >&2
exit "$status"
