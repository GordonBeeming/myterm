#!/usr/bin/env bash
set -euo pipefail

# `server` runs the Rust tests. `app` runs the Swift tests that read what Rust wrote, after only the
# Rust tests that write it. CI runs the two side by side; without an argument both run here.
# Tests that wait are in neither: script/test_offline.sh runs them.
part="${1:-all}"
case "$part" in
    all | server | app) ;;
    *) echo "usage: check.sh [server|app]" >&2; exit 64 ;;
esac

service="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$service/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -r "$scratch"' EXIT
export CARGO_TARGET_DIR="$service/target"
if [ "$part" != app ]; then
    python3 "$service/dependencies/prepare.py"
    cargo +1.99.1 test --locked --manifest-path "$service/Cargo.toml"
    cargo +1.99.1 test --locked --manifest-path "$root/Services/local-terminal/Cargo.toml"
fi
[ "$part" != server ] || exit 0
# shellcheck source=Services/terminal-state/fixtures.sh
source "$service/fixtures.sh"
write_fixtures "$scratch"
python3 -B "$root/Vendor/MyTermApproval/prepare.py" --swift-host
swift test --package-path "$root" --skip OfflineTests \
    --filter 'TerminalCheckpointTests|WezTermCheckpointTests|LocalRustTerminalConnectionTests|testWorkerLinkPreparationRejectsAnOlderAuthoritySnapshot'
swift test --package-path "$root/Packages/MyTermRemote" --skip OfflineTests --filter '[Ee]nrollment'
