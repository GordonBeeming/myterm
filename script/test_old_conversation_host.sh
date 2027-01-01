#!/bin/bash
# Runs the tests of moving conversations against the conversation host of a real release, built from
# its own source: script/test_old_conversation_host.sh <tag> [test filters...]
# Everything runs in temporary folders and is stopped afterwards; an installed MyTerm is not touched.
# OLD_SERVER and NEW_SERVER name servers already built from that tag and from here.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:?A release tag is required}
shift
while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only
identity=$(security find-identity -v -p codesigning | awk -F '"' '/Apple Development/ {print $2; exit}')
identity=${CODESIGN_IDENTITY:-$identity}
[[ -n "$identity" ]] || { echo "The hosts need a signing identity with a team" >&2; exit 1; }

# Short, because a socket path has to fit in sockaddr_un.
scratch=$(mktemp -d /tmp/mt-moves-XXXXXX)
trap 'rm -rf "$scratch"' EXIT
target="$repository/Services/local-terminal/target"

if [[ -n "${OLD_SERVER:-}" ]]; then
    cp "$OLD_SERVER" "$scratch/old-server"
else
    source="$scratch/old"
    mkdir "$source"
    git -C "$repository" archive "$tag" Services/local-terminal Services/terminal-state Vendor/MyTermApproval |
        tar -x -C "$source"
    # The terminal engine is a checkout git does not hold.
    sed -i '' "s|path = \"\.engine/|path = \"$repository/Services/terminal-state/.engine/|" \
        "$source/Services/terminal-state/Cargo.toml"
    ln -s "$repository/Vendor/MyTermApproval/.approval" "$source/Vendor/MyTermApproval/.approval"
    (cd "$source/Services/local-terminal" &&
        CARGO_TARGET_DIR="$source/target" cargo +1.99.1 build --bin myterm-server)
    cp "$source/target/debug/myterm-server" "$scratch/old-server"
fi
[[ -n "${NEW_SERVER:-}" ]] ||
    (cd "$repository/Services/local-terminal" && cargo +1.99.1 build --bin myterm-server)
cp "${NEW_SERVER:-$target/debug/myterm-server}" "$scratch/new-server"
(cd "$repository/Services/local-terminal" &&
    cargo +1.99.1 test --no-run --features offline-tests --test conversation_moves --message-format=json-render-diagnostics) \
    >"$scratch/build.jsonl"
program=$(sed -n 's/.*"executable":"\([^"]*conversation_moves-[^"]*\)".*/\1/p' "$scratch/build.jsonl" | tail -1)
[[ -x "$program" ]] || { echo "The tests did not build" >&2; exit 1; }
cp "$program" "$scratch/moves"
# The old host lets in only this server's own program, which it knows by its signature.
for signed in old-server new-server moves; do
    codesign --force --sign "$identity" --options runtime \
        --identifier com.gordonbeeming.myterm.dev.local-terminal "$scratch/$signed"
done
# Only the app may use terminals.
cp "$program" "$scratch/app"
codesign --force --sign "$identity" --options runtime \
    --identifier com.gordonbeeming.myterm.dev "$scratch/app"
TMPDIR="$scratch" CONVERSATION_TEST_APP="$scratch/app" CONVERSATION_TEST_OLD_HOST="$scratch/old-server" \
    CONVERSATION_TEST_NEW_HOST="$scratch/new-server" "$scratch/moves" "$@"
