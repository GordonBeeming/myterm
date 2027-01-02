#!/usr/bin/env bash
# Finds what tests left behind: programs still running and folders nobody removed.
#
#   script/check_leftovers.sh start <file>             notes what is there before the tests
#   script/check_leftovers.sh check <file> [--folders] fails when the tests added to it
#   script/check_leftovers.sh under <folder>           fails when a program in the folder is running
#   script/check_leftovers.sh around <command...>      runs the tests, then checks, with --folders
#
# A program counts when it was built in this checkout, or is in the folder, and nothing that started
# it is left. It is named, and ended. Folders count only with --folders, which is for a machine where
# nothing else runs, such as CI: elsewhere another checkout's tests, or MyTerm itself, makes them too.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
action="${1:?start, check, under or around}"
shift

# Detached programs of this checkout, or of the given folder, as "<pid> <when it started> <command>".
# With "any" first, also those whose parent still runs. The time tells a reused number apart. /tmp and
# /private/tmp are the same place.
programs() {
    ps -axww -o pid=,ppid=,lstart=,command= | awk -v which="$1" -v root="$root/" -v folder="${2:-}" '
        BEGIN { sub(/^\/private\//, "/", folder) }
        which == "any" || $2 == 1 {
            line = $0
            sub(/^ *[0-9]+ +[0-9]+ +/, "", line)
            started = substr(line, 1, 24)
            command = substr(line, 25)
            sub(/^ +/, "", command)
            if (folder != "") {
                place = command
                sub(/^\/private\//, "/", place)
                if (index(place, folder "/") == 1) print $1, started, command
                next
            }
            if (index(command, root) != 1) next
            path = substr(command, length(root) + 1)
            if (path ~ /^(\.build|Packages\/[^\/]+\/\.build|Services\/[^\/]+\/target)\//) print $1, started, command
        }' | sort
}

# Tests name what they make after MyTerm or with a UUID, which tells it apart from what tools make.
uuid='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}[^/]*$'
# Two places are MyTerm's own and stay, the same ones each time: the folder its instances find each
# other in, where only what a test adds counts, and the copy of the Claude Code mod that the shim makes
# for each version of it. A running agent can be using that copy, so a test can't remove it.
ours="/myterm-ipc-$(id -u)$|/myterm-claude-activity-[0-9a-f]{64}$"
folders() {
    local place
    {
        for place in /private/tmp "$(getconf DARWIN_USER_TEMP_DIR)" "${TMPDIR:-/tmp}"; do
            find "${place%/}/" -mindepth 1 -maxdepth 1 2>/dev/null || true
        done | sed 's|//*|/|g' | grep -iE "/myterm[^/]*$|$uuid" | grep -vE "$ours" || true
        find "/private/tmp/myterm-ipc-$(id -u)" -mindepth 1 2>/dev/null || true
    } | sort -u
}

note() {
    # What started one of these can end during the tests, which doesn't make it theirs.
    programs any >"$1.programs"
    folders >"$1.folders"
}

# Waits this many seconds for the programs that aren't in the list to go, and keeps the rest in `left`.
wait_until_gone() {
    local list="$1" folder="$2" seconds="$3"
    while :; do
        left="$(programs detached "$folder" | comm -13 "$list" -)"
        [ -n "$left" ] && [ "$seconds" -gt 0 ] || return 0
        seconds=$((seconds - 1))
        sleep 1
    done
}

signal() {
    local pid
    while read -r pid _; do kill "-$1" "$pid" 2>/dev/null || true; done <<<"$left"
}

end_programs() {
    local list="$1" folder="${2:-}" left
    # A host ends on its own shortly after its test has told it to.
    wait_until_gone "$list" "$folder" 10
    [ -n "$left" ] || return 0
    echo "The tests left these running. They are being ended:" >&2
    echo "$left" >&2
    signal TERM
    # A host gives its shells two seconds, then ends them and itself.
    wait_until_gone "$list" "$folder" 10
    if [ -n "$left" ]; then
        signal KILL
        wait_until_gone "$list" "$folder" 5
        [ -z "$left" ] || { echo "These can't be ended:" >&2; echo "$left" >&2; }
    fi
    return 1
}

check() {
    local before="$1" status=0 left folder
    end_programs "$before.programs" || status=1
    if [ "${2:-}" = --folders ]; then
        left="$(folders | comm -13 "$before.folders" -)"
        if [ -n "$left" ]; then
            echo "The tests left these behind:" >&2
            while IFS= read -r folder; do
                echo "$folder: $(find "$folder" -mindepth 1 2>/dev/null | head -5 | sed "s|^$folder/||" | paste -sd ' ' -)" >&2
            done <<<"$left"
            status=1
        fi
    fi
    return "$status"
}

case "$action" in
    start) note "${1:?a file to keep the list in}" ;;
    check) check "${1:?the file with the list}" "${2:-}" ;;
    under) end_programs /dev/null "${1:?a folder}" ;;
    around)
        [ $# -gt 0 ] || { echo "around needs a command." >&2; exit 64; }
        lists="$(mktemp -d "${RUNNER_TEMP:-/private/tmp}/leftovers.XXXXXX")"
        trap 'rm -rf "$lists"' EXIT
        note "$lists/before"
        status=0
        "$@" || status=$?
        check "$lists/before" --folders || [ "$status" -ne 0 ] || status=1
        exit "$status"
        ;;
    *) echo "Use start, check, under or around." >&2; exit 64 ;;
esac
