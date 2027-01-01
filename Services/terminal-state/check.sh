#!/usr/bin/env bash
set -euo pipefail

# `server` runs the Rust tests. `app` runs the Swift tests that read what Rust wrote, after only the
# Rust tests that write it. CI runs the two side by side; without an argument both run here.
part="${1:-all}"
case "$part" in
    all | server | app) ;;
    *) echo "usage: check.sh [server|app]" >&2; exit 64 ;;
esac

service="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$service/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -r "$scratch"' EXIT
export MYTERM_HANDOFF_REPLAY_CHECKPOINT_FIXTURE="$scratch/handoff-replay-checkpoint.json"
export MYTERM_PTY_CHECKPOINT_FIXTURE="$scratch/pty-checkpoint.json"
export MYTERM_PTY_OUTPUT_FIXTURE="$scratch/pty-continuation.bin"
export MYTERM_DENSE_CHECKPOINT_FIXTURE="$scratch/dense-terminal-checkpoint.json"
export MYTERM_HYPERLINK_CHECKPOINT_FIXTURE="$scratch/hyperlink-checkpoint.json"
export MYTERM_PENDING_GRAPHICS_CHECKPOINT_FIXTURE="$scratch/pending-graphics-checkpoint.json"
export MYTERM_RASTER_CHECKPOINT_FIXTURE="$scratch/raster-checkpoint.json"
export MYTERM_BOUNDED_CHECKPOINT_FIXTURE="$scratch/bounded-history-checkpoint.json"
export MYTERM_LARGE_GRAPHICS_CHECKPOINT_FIXTURE="$scratch/large-graphics-checkpoint.json"
export MYTERM_RESIZE_CHECKPOINT_FIXTURE="$scratch/resize-checkpoint.json"
python3 "$service/dependencies/prepare.py"
export CARGO_TARGET_DIR="$service/target"
if [ "$part" = app ]; then
    cargo +1.99.1 test --locked --manifest-path "$service/Cargo.toml" --test checkpoint
    cargo +1.99.1 test --locked --manifest-path "$root/Services/local-terminal/Cargo.toml" --bins -- \
        --test-threads=1 checkpoint replacement_replays_ordered_output_to_the_same_controller
    cargo +1.99.1 build --locked --manifest-path "$root/Services/local-terminal/Cargo.toml"
else
    cargo +1.99.1 test --locked --manifest-path "$service/Cargo.toml"
    cargo +1.99.1 test --locked --manifest-path "$root/Services/local-terminal/Cargo.toml" -- --test-threads=1
fi
# The Swift tests skip themselves without these, which would look like a pass.
for name in HANDOFF_REPLAY_CHECKPOINT PTY_CHECKPOINT PTY_OUTPUT DENSE_CHECKPOINT HYPERLINK_CHECKPOINT \
    PENDING_GRAPHICS_CHECKPOINT RASTER_CHECKPOINT BOUNDED_CHECKPOINT LARGE_GRAPHICS_CHECKPOINT RESIZE_CHECKPOINT; do
    variable="MYTERM_${name}_FIXTURE"
    test -s "${!variable}" || { echo "no Rust test wrote $variable" >&2; exit 1; }
done
[ "$part" != server ] || exit 0
export MYTERM_ENROLLMENT_RUST_BINARY="$CARGO_TARGET_DIR/debug/myterm-server"
python3 -B "$root/Vendor/MyTermApproval/prepare.py" --swift-host
swift test --package-path "$root" --filter 'TerminalCheckpointTests|WezTermCheckpointTests|LocalRustTerminalConnectionTests|testWorkerLinkPreparationRejectsAnOlderAuthoritySnapshot'
swift test --package-path "$root/Packages/MyTermRemote" --filter '[Ee]nrollment'
