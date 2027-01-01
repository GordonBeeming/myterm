#!/usr/bin/env bash
# Fails when anything about to ship still carries a way for a test to redirect it. The hooks are
# compiled out of release builds; this is the second guard, and it reads what was actually built.
set -euo pipefail

if [[ "$#" == 0 ]]; then
    echo "usage: $0 <app bundle, folder or binary>..." >&2
    exit 2
fi

hooks='MYTERM_TEST_(RELAY_|RUN_FOLDER|SERVER_|NO_BROWSER)[A-Z_]*|TestRelayHook|TestRunDriver|TestPasskeySession|MacServerTestHook'
scanned=0
failed=0
for root in "$@"; do
    [[ -e "$root" ]] || { echo "Nothing to check at $root" >&2; exit 2; }
    while IFS= read -r -d '' file; do
        scanned=$((scanned + 1))
        status=0
        found=$(LC_ALL=C grep -a -o -E "$hooks" "$file") || status=$?
        case "$status" in
            0)
                failed=1
                echo "Test hook in $file: $(printf '%s\n' "$found" | sort -u | tr '\n' ' ')" >&2
                ;;
            1) ;;
            *) echo "Could not read $file" >&2; exit 2 ;;
        esac
    done < <(find "$root" -type f -print0)
done

[[ "$scanned" -gt 0 ]] || { echo "No files to check" >&2; exit 2; }
[[ "$failed" == 0 ]] || exit 1
echo "No test hooks in $scanned files"
