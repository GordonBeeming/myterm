# Sourced. `write_fixtures <folder> [offline]` runs the Rust tests that write what the Swift tests
# read, and exports where each file is. The Swift tests skip themselves without them, which would look
# like a pass, so a file that is missing is an error. `offline` adds the files that come from a real
# shell, which only tests that wait can write.
write_fixtures() {
    local folder="$1" part="${2:-}" root variable name
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    local names="DENSE_CHECKPOINT HYPERLINK_CHECKPOINT PENDING_GRAPHICS_CHECKPOINT RASTER_CHECKPOINT
        BOUNDED_CHECKPOINT LARGE_GRAPHICS_CHECKPOINT RESIZE_CHECKPOINT"
    [ "$part" != offline ] || names="$names PTY_CHECKPOINT PTY_OUTPUT HANDOFF_REPLAY_CHECKPOINT"
    for name in $names; do export "MYTERM_${name}_FIXTURE=$folder/$name"; done
    python3 "$root/Services/terminal-state/dependencies/prepare.py"
    export CARGO_TARGET_DIR="$root/Services/terminal-state/target"
    cargo +1.99.1 test --locked --manifest-path "$root/Services/terminal-state/Cargo.toml" --test checkpoint
    if [ "$part" = offline ]; then
        cargo +1.99.1 test --locked --manifest-path "$root/Services/local-terminal/Cargo.toml" \
            --features offline-tests --bins -- --test-threads=1 \
            real_pty_checkpoint_preserves_the_shell_and_the_server_alone_replies \
            replacement_replays_ordered_output_to_the_same_controller
    fi
    for name in $names; do
        variable="MYTERM_${name}_FIXTURE"
        test -s "${!variable}" || { echo "no Rust test wrote $variable" >&2; return 1; }
    done
    cargo +1.99.1 build --locked --manifest-path "$root/Services/local-terminal/Cargo.toml"
    export MYTERM_ENROLLMENT_RUST_BINARY="$CARGO_TARGET_DIR/debug/myterm-server"
}
