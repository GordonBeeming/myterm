#!/usr/bin/env bash
# Finds what tests left behind: programs still running and folders nobody removed.
#
#   script/check_leftovers.sh start <file>            notes what is there before the tests
#   script/check_leftovers.sh check <file> [--folders]  fails when the tests added to it
#
# A program counts when it was built in this checkout and nothing that started it is left. It is
# ended, and named. Folders count only with --folders, which is for a machine where nothing else
# runs, such as CI: elsewhere another checkout's tests, or MyTerm itself, makes them too.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
action="${1:?start or check}" before="${2:?a file to keep the list in}"

# Detached programs of this checkout, as "<pid> <when it started> <command>". The time tells a
# reused number apart.
programs() {
    ps -axww -o pid=,ppid=,lstart=,command= | awk -v root="$root/" '
        $2 == 1 {
            line = $0
            sub(/^ *[0-9]+ +[0-9]+ +/, "", line)
            started = substr(line, 1, 24)
            command = substr(line, 25)
            sub(/^ +/, "", command)
            if (index(command, root) != 1) next
            path = substr(command, length(root) + 1)
            if (path ~ /^(\.build|Packages\/[^\/]+\/\.build|Services\/[^\/]+\/target)\//) print $1, started, command
        }' | sort
}

# Tests name what they make after MyTerm or with a UUID, which tells it apart from what tools make.
uuid='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}[^/]*$'
folders() {
    local place
    for place in /private/tmp "$(getconf DARWIN_USER_TEMP_DIR)" "${TMPDIR:-/tmp}"; do
        find "${place%/}/" -mindepth 1 -maxdepth 1 2>/dev/null || true
    done | sed 's|//*|/|g' | grep -iE "/myterm[^/]*$|$uuid" | sort -u || true
}

case "$action" in
    start)
        programs >"$before.programs"
        folders >"$before.folders"
        ;;
    check)
        status=0
        # A host ends on its own shortly after its test has told it to.
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            left="$(programs | comm -13 "$before.programs" -)"
            [ -n "$left" ] || break
            sleep 1
        done
        if [ -n "$left" ]; then
            echo "The tests left these running. They are being ended:" >&2
            echo "$left" >&2
            while read -r pid _; do kill "$pid" 2>/dev/null || true; done <<<"$left"
            status=1
        fi
        if [ "${3:-}" = --folders ]; then
            left="$(folders | comm -13 "$before.folders" -)"
            if [ -n "$left" ]; then
                echo "The tests left these behind:" >&2
                while IFS= read -r folder; do
                    echo "$folder: $(find "$folder" -mindepth 1 2>/dev/null | head -5 | sed "s|^$folder/||" | paste -sd ' ' -)" >&2
                done <<<"$left"
                status=1
            fi
        fi
        exit "$status"
        ;;
    *) echo "Use start or check." >&2; exit 64 ;;
esac
