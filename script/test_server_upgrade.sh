#!/bin/bash
# Updates a whole server of an earlier release to this one while 24 terminals are open in it, with
# the real launchd and the service definition the Mac app writes. The idle terminals have to move
# to the new server, the busy ones have to go on untouched, and the earlier owner has to leave.
#
#   script/test_server_upgrade.sh [tag]        the earlier release, v1.9.38-beta when not given
#   UPGRADE_KILLS=20                           also kill the new frontend that often, each time while terminals move
#   UPGRADE_BACK=1                             afterwards go back to the earlier release, and forward again
#   UPGRADE_COST=1                             only measure what a server costs while 30 terminals stay busy
#   UPGRADE_OLD_SERVER=<file>                  use this build of the earlier release
#
# The job has a label and a folder of its own. Nothing of an installed MyTerm is read or changed.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:-v1.9.38-beta}

while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only
source "$repository/script/select_signing_identity.sh"
identity=$(myterm_select_signing_identity 0)
[[ "$identity" != "-" ]] || { echo "The server needs a signing identity with a team" >&2; exit 1; }

# Short, because socket paths have to fit in sockaddr_un.
run=$(mktemp -d /private/tmp/mt-up-XXXXXX)
label="com.gordonbeeming.myterm.local-terminal.${run##*/}"
leftovers() {
    # Shells and what runs in them are found by the folder they are in.
    # Listed first, so that what looks for them is not among them.
    local listing
    listing=$(ps -axww -o pid=,command=)
    {
        awk -v marker="${run##*/}" 'index($0, marker) { print $1 }' <<<"$listing"
        { lsof -a -d cwd -F pn 2>/dev/null || true; } |
            awk -v marker="${run##*/}" '/^p/ { pid = substr($0, 2) } /^n/ && index($0, marker) { print pid }'
    } | sort -u | grep -vx "$$" || true
}
cleanup() {
    local result=$?
    trap - EXIT
    if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
        launchctl bootout "gui/$(id -u)/$label" || { echo "launchd still has $label" >&2; result=1; }
    fi
    if [[ "$result" != 0 ]]; then
        tail -n 60 "$run/service.stderr" >&2 2>/dev/null || true
        cat "$run/home/restore-state/owners.json" >&2 2>/dev/null || true
    fi
    local left
    left=$(leftovers)
    [[ -z "$left" ]] || kill -9 $left 2>/dev/null || true
    sleep 1
    left=$(leftovers)
    [[ -z "$left" ]] || { echo "Processes survived the run:" >&2
        ps -ww -o pid=,command= -p "$(tr '\n' ',' <<<"$left" | sed 's/,$//')" >&2 || true; result=1; }
    rm -rf "$run"
    exit "$result"
}
trap cleanup EXIT
chmod 700 "$run"

earlier=${UPGRADE_OLD_SERVER:-}
if [[ -z "$earlier" ]]; then
    mkdir "$run/source"
    git -C "$repository" archive "$tag" Services | tar -x -C "$run/source"
    (cd "$run/source/Services/local-terminal" && cargo +1.99.1 build --bin myterm-server)
    earlier="$run/source/Services/local-terminal/target/debug/myterm-server"
fi
cd "$repository/Services/local-terminal"
# What it costs is only told by the build that people run.
server=target/debug/myterm-server
if [[ "${UPGRADE_COST:-0}" == 1 ]]; then
    server=target/release/myterm-server
    cargo +1.99.1 build --release --bin myterm-server
else
    cargo +1.99.1 build --bin myterm-server
fi
tests=$(cargo +1.99.1 test --no-run --bin myterm-server --message-format=json 2>/dev/null |
    sed -n 's/.*"executable":"\([^"]*\)".*/\1/p' | tail -n 1)
[[ -x "$tests" ]] || { echo "The tests were not built" >&2; exit 1; }

# Each release has a place of its own, as the app keeps them.
mkdir -p "$run/old" "$run/new" "$run/client"
cp "$earlier" "$run/old/myterm-server"
cp "$server" "$run/new/myterm-server"
cp "$tests" "$run/client/tests"
sign() { codesign --force --sign "$identity" --options runtime --identifier "$2" "$1"; }
sign "$run/old/myterm-server" com.gordonbeeming.myterm.dev.local-terminal
sign "$run/new/myterm-server" com.gordonbeeming.myterm.dev.local-terminal
# The server only talks to the app, which this stands in for.
sign "$run/client/tests" com.gordonbeeming.myterm.dev
! launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || { echo "$label is already loaded" >&2; exit 1; }

name=a_server_of_an_earlier_release_is_updated_in_place
[[ "${UPGRADE_COST:-0}" != 1 ]] || name=a_server_that_waits_for_busy_sessions_costs_little
MYTERM_TEST_OLD_SERVER="$run/old/myterm-server" MYTERM_TEST_NEW_SERVER="$run/new/myterm-server" \
MYTERM_TEST_UPGRADE_FOLDER="$run" MYTERM_TEST_UPGRADE_LABEL="$label" \
MYTERM_TEST_UPGRADE_KILLS="${UPGRADE_KILLS:-0}" MYTERM_TEST_UPGRADE_BACK="${UPGRADE_BACK:-0}" \
    "$run/client/tests" --ignored --exact --nocapture \
    "tests::upgrade_tests::$name" 2>&1 | tee "$run/tests.log"
# A name that matches nothing exits 0, which must not read as a pass.
grep -q "UPGRADE complete" "$run/tests.log"
cat "$run/service.stderr"
