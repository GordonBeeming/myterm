#!/bin/bash
# Updates a whole server of an earlier release, built from its own source, to this one with terminals
# open: script/test_old_terminals.sh [tag]. The default is the last stable release whose session owner
# says nothing of its agents.
# Everything runs in temporary folders and is stopped afterwards; an installed MyTerm is not touched.
# OLD_SERVER and NEW_SERVER name servers already built from that tag and from here.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:-v1.8}
while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only
identity=$(security find-identity -v -p codesigning | awk -F '"' '/Apple Development/ {print $2; exit}')
identity=${CODESIGN_IDENTITY:-$identity}
[[ -n "$identity" ]] || { echo "The servers need a signing identity with a team" >&2; exit 1; }

# Short, because a socket path has to fit in sockaddr_un.
scratch=$(mktemp -d /tmp/mt-terms-XXXXXX)
trap 'rm -rf "$scratch"' EXIT
crate="$repository/Services/local-terminal"

if [[ -z "${OLD_SERVER:-}" ]]; then
    source="$scratch/source"
    mkdir "$source"
    git -C "$repository" archive "$tag" Services/local-terminal Services/terminal-state Vendor/MyTermApproval |
        tar -x -C "$source"
    # The terminal engine is a checkout git does not hold.
    sed -i '' "s|path = \"\.engine/|path = \"$repository/Services/terminal-state/.engine/|" \
        "$source/Services/terminal-state/Cargo.toml"
    ln -s "$repository/Vendor/MyTermApproval/.approval" "$source/Vendor/MyTermApproval/.approval"
    (cd "$source/Services/local-terminal" &&
        CARGO_TARGET_DIR="$scratch/target" cargo +1.99.1 build --bin myterm-server)
    OLD_SERVER="$scratch/target/debug/myterm-server"
fi
if [[ -z "${NEW_SERVER:-}" ]]; then
    (cd "$crate" && cargo +1.99.1 build --bin myterm-server)
    NEW_SERVER="$crate/target/debug/myterm-server"
fi
(cd "$crate" &&
    cargo +1.99.1 test --no-run --features offline-tests --test terminal_updates --message-format=json-render-diagnostics) \
    >"$scratch/build.jsonl"
program=$(sed -n 's/.*"executable":"\([^"]*terminal_updates-[^"]*\)".*/\1/p' "$scratch/build.jsonl" | tail -1)
[[ -x "$program" ]] || { echo "The test did not build" >&2; exit 1; }
cp "$OLD_SERVER" "$scratch/old-server"
cp "$NEW_SERVER" "$scratch/new-server"
for signed in old-server new-server; do
    codesign --force --sign "$identity" --options runtime \
        --identifier com.gordonbeeming.myterm.dev.local-terminal "$scratch/$signed"
done
# Only the app may use terminals.
cp "$program" "$scratch/app"
codesign --force --sign "$identity" --options runtime \
    --identifier com.gordonbeeming.myterm.dev "$scratch/app"
TMPDIR="$scratch" TERMINAL_TEST_APP="$scratch/app" TERMINAL_TEST_OLD_SERVER="$scratch/old-server" \
    TERMINAL_TEST_NEW_SERVER="$scratch/new-server" "$scratch/app" --nocapture
