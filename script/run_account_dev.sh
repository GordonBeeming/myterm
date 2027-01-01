#!/usr/bin/env bash
# Runs the development Mac app against two real servers and a relay on this computer.
#
# Server A is the app's own. Server B is a standalone server with its own folder and HOME, joined to
# the same account with the real commands. Everything lives in one temporary folder; leaving this
# script by any route stops what it started and removes it. An installed MyTerm is not touched.
#
#   script/run_account_dev.sh [--no-build]     runs until Ctrl+C, or until <run>/stop exists
#   script/run_account_dev.sh step <run> <json> sends the app one step and prints the answer
#   script/run_account_dev.sh restart-b <run>   stops all of server B and starts it again
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)

if [[ "${1:-}" == "step" ]]; then
    exec python3 - "$2" "$3" <<'PY'
import json, os, sys, time
drive = os.path.join(sys.argv[1], "drive")
step = json.loads(sys.argv[2])
counter = os.path.join(drive, "last")
step["id"] = (int(open(counter).read()) if os.path.exists(counter) else 0) + 1
open(counter, "w").write(str(step["id"]))
with open(os.path.join(drive, "command.tmp"), "w") as out:
    json.dump(step, out)
os.replace(os.path.join(drive, "command.tmp"), os.path.join(drive, "command.json"))
answer = os.path.join(drive, f"result-{step['id']}.json")
deadline = time.time() + 150
while not os.path.exists(answer):
    if time.time() > deadline:
        sys.exit("the app did not answer")
    time.sleep(0.2)
print(open(answer).read())
PY
fi

while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')

# Stops every process of server B, its session owner and shells included, and starts it again.
if [[ "${1:-}" == restart-b ]]; then
    run=${2:?usage: $0 restart-b <run folder>}
    [[ -f "$run/b/environment" ]] || { echo "No server B in $run" >&2; exit 1; }
    server_pids() { ps -axww -o pid=,command= | awk -v program="$run/b/myterm-server" '$2 == program { print $1 }'; }
    before=$(server_pids)
    [[ -n "$before" ]] || { echo "Server B is not running" >&2; exit 1; }
    kill $before
    for _ in $(seq 1 50); do [[ -z "$(server_pids)" ]] && break; sleep 0.2; done
    [[ -z "$(server_pids)" ]] || { echo "Server B did not stop" >&2; exit 1; }
    echo "server B stopped: $(wc -w <<<"$before" | tr -d ' ') processes"
    source "$run/b/environment"
    (cd "$run/b/home" && exec env "${environment_b[@]}" "$run/b/myterm-server" "$run/b/terminal.sock" \
        >>"$run/b/server.log" 2>&1 </dev/null) &
    echo "server B started again"
    exit 0
fi

build=1
for argument in "$@"; do
    case "$argument" in
        --no-build) build=0 ;;
        *) echo "unknown argument: $argument" >&2; exit 2 ;;
    esac
done


app="$repository/dist/rust-workspaces/myterm-dev.app"
lock=myterm-dev-run
run=""
relay_pid=""
app_pid=""
owns_lock=0
socket_folders=()
domains_before=""

preference_domains() {
    find "$HOME/Library/Preferences" -maxdepth 1 -name 'com.gordonbeeming.myterm.dev.rust-workspaces.*.plist' \
        2>/dev/null | sort
}

# Processes started from the run's folder or working in it, and everything they started. The app's
# server and session owner are named by their socket folder instead. A command line counts only
# when it is the program itself that comes from the run, or it is one of the servers, so that a
# shell that merely mentions the folder is left alone.
run_processes() {
    local sockets="" listing found folder
    ((${#socket_folders[@]})) && for folder in "${socket_folders[@]}"; do sockets+="${folder##*/} "; done
    listing=$(ps -axww -o pid=,ppid=,command=)
    found=$(
        awk -v run="${run##*/}" -v app="$app/Contents/MacOS/" -v sockets="$sockets" '
            BEGIN { count = split(sockets, socket, " ") }
            {
                if (index($3, run) || index($3, app) == 1) { print $1; next }
                if ($3 !~ /(myterm-server|MyTermSessionHost)$/) next
                if (index($0, run)) { print $1; next }
                for (i = 1; i <= count; i++) if (index($0, socket[i])) { print $1; next }
            }' <<<"$listing"
        { lsof -a -d cwd -F pn 2>/dev/null || true; } |
            awk -v marker="${run##*/}" '/^p/ { pid = substr($0, 2) } /^n/ && index($0, marker) { print pid }'
    )
    awk -v roots="$(tr '\n' ' ' <<<"$found")" -v self="$$" '
        BEGIN { count = split(roots, list, " "); for (i = 1; i <= count; i++) keep[list[i]] = 1 }
        { parent[$1] = $2 }
        END {
            do { grew = 0
                for (pid in parent) if (!(pid in keep) && (parent[pid] in keep)) { keep[pid] = 1; grew = 1 }
            } while (grew)
            for (pid in keep) if (pid in parent && pid != self) print pid
        }' <<<"$listing"
}

# The app's server job, found by the run folder in what launchd loaded, so no other is ever named.
run_jobs() {
    local label printed
    for label in $(launchctl list | awk '$3 ~ /^com\.gordonbeeming\.myterm\.dev\.local-terminal\./ { print $3 }'); do
        printed=$(launchctl print "gui/$(id -u)/$label" 2>/dev/null) || continue
        grep -qF "${run##*/}" <<<"$printed" || continue
        echo "$label"
        local folder
        folder=$(grep -oE '/private/tmp/myterm-rust-[0-9]+-[0-9a-f]+' <<<"$printed" | head -1 || true)
        [[ -z "$folder" ]] || echo "folder=$folder"
    done
}

remember_jobs() {
    local line
    while IFS= read -r line; do
        [[ "$line" != folder=* ]] || socket_folders+=("${line#folder=}")
    done < <(run_jobs)
}

cleanup() {
    local status=$? line pids folder
    trap - EXIT INT TERM HUP
    set +e
    if [[ -n "$run" ]]; then
        [[ -z "$app_pid" ]] || kill "$app_pid" 2>/dev/null
        while IFS= read -r line; do
            if [[ "$line" == folder=* ]]; then socket_folders+=("${line#folder=}")
            else launchctl bootout "gui/$(id -u)/$line" && echo "unloaded $line"
            fi
        done < <(run_jobs)
        if [[ -n "$relay_pid" ]]; then kill "$relay_pid" 2>/dev/null; wait "$relay_pid" 2>/dev/null; fi
        pids=$(run_processes)
        [[ -z "$pids" ]] || kill $pids 2>/dev/null
        sleep 3
        pids=$(run_processes)
        [[ -z "$pids" ]] || kill -9 $pids 2>/dev/null
        sleep 1
        pids=$(run_processes)
        if [[ -n "$pids" ]]; then
            echo "Processes left behind:" >&2
            ps -ww -o pid=,command= -p "$(tr '\n' ',' <<<"$pids" | sed 's/,$//')" >&2
            status=1
        fi
        # The app's keychain items are named after a hash of this run's support folder.
        local path service
        for path in "$run/support/MyTerm Rust Workspaces Development" \
            "${run#/private}/support/MyTerm Rust Workspaces Development"; do
            service="com.gordonbeeming.myterm.dev.companion.$(printf '%s' "$path" | openssl dgst -sha256 -binary | base64)"
            while security delete-generic-password -s "$service" >/dev/null 2>&1; do echo "removed a keychain item"; done
        done
        local domain
        while IFS= read -r domain; do
            [[ -n "$domain" ]] || continue
            defaults delete "$(basename "$domain" .plist)" 2>/dev/null
            rm -f "$domain"
        done < <(comm -13 <(echo "$domains_before") <(preference_domains))
        ((${#socket_folders[@]})) && for folder in "${socket_folders[@]}"; do rm -rf "$folder"; done
        rm -rf "$run"
        [[ ! -e "$run" ]] || { echo "Folder left behind: $run" >&2; status=1; }
    fi
    [[ "$owns_lock" == 0 ]] || envlock release "$lock"
    echo "run cleaned up (status $status)"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

envlock acquire "$lock" --wait
owns_lock=1

if [[ "$build" == 1 ]]; then
    MYTERM_BUILD_TEST_RELAY_HOOK=1 CARGO_INCREMENTAL=0 \
        "$repository/script/build_and_run.sh" --local-rust-workspaces --bundle
fi
[[ -x "$app/Contents/MacOS/myterm-server" ]] || { echo "Build the app first" >&2; exit 1; }
# A build without the hook would take none of this and use the real relay.
grep -qa MYTERM_TEST_RELAY_SIGNIN "$app/Contents/MacOS/myterm-dev" ||
    { echo "The app in dist was not built with the test relay hook" >&2; exit 1; }

run=$(mktemp -d /tmp/mt-dev-XXXXXX)
run=$(cd -P "$run" && pwd)
mkdir "$run/support" "$run/tmp" "$run/drive"
mkdir -m 700 "$run/b"
mkdir -p "$run/b/home" "$run/b/work" "$run/b/srv/restore"
chmod 700 "$run/b/srv" "$run/b/srv/restore"
domains_before=$(preference_domains)
echo "run folder: $run"

"$repository/script/test_account_end_to_end.sh" --relay >"$run/relay.log" 2>&1 &
relay_pid=$!
settings=""
for _ in $(seq 1 240); do
    settings=$(sed -n 's/.*settings in \(.*relay\.json\).*/\1/p' "$run/relay.log")
    [[ -z "$settings" ]] || break
    kill -0 "$relay_pid" 2>/dev/null || { cat "$run/relay.log" >&2; exit 1; }
    sleep 0.5
done
[[ -n "$settings" ]] || { echo "The relay did not start" >&2; cat "$run/relay.log" >&2; exit 1; }
setting() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))
for key in sys.argv[2].split("."): v=v[key]
print(v)' "$settings" "$1"; }
origin=$(setting relayOrigin)
sign_in=$(setting signIn)
address=$(setting serverEnvironment.MYTERM_TEST_RELAY_ADDRESS)
authority=$(setting serverEnvironment.MYTERM_TEST_RELAY_CA)
server_environment=(MYTERM_TEST_RELAY_ADDRESS="$address" MYTERM_TEST_RELAY_CA="$authority" MYTERM_TEST_NO_BROWSER=1)

/usr/bin/open -n -g "$app" --stdout "$run/app.log" --stderr "$run/app.log" \
    --env MYTERM_APPLICATION_SUPPORT_DIRECTORY="$run/support" --env TMPDIR="$run/tmp/" \
    --env MYTERM_TEST_RELAY_ADDRESS="$address" --env MYTERM_TEST_RELAY_CA="$authority" \
    --env MYTERM_TEST_RELAY_SIGNIN="$sign_in" --env MYTERM_TEST_RELAY_LINK=1 \
    --env MYTERM_TEST_RUN_FOLDER="$run/drive"
for _ in $(seq 1 40); do
    app_pid=$(ps -axww -o pid=,command= | awk -v path="$app/Contents/MacOS/myterm-dev" '$2 == path && !found++ { print $1 }')
    [[ -z "$app_pid" ]] || break
    sleep 0.5
done
[[ -n "$app_pid" ]] || { echo "The app did not start" >&2; cat "$run/app.log" >&2; exit 1; }
echo "app pid: $app_pid"

# The app links, then enrols its own server.
echo "waiting for the app's server to join the account"
ready=0
account_a=""
for _ in $(seq 1 60); do
    answer=$("$0" step "$run" '{"do":"state"}')
    remember_jobs
    if grep -q 'ready(serverEndpointID' <<<"$answer"; then ready=1; break; fi
    kill -0 "$app_pid" 2>/dev/null || { echo "The app quit" >&2; cat "$run/app.log" >&2; exit 1; }
    sleep 2
done
[[ "$ready" == 1 ]] || { echo "The app's server did not join the account:" >&2; echo "$answer" >&2; exit 1; }
account_a=$(find "$run/support" -type d -name server-account)
echo "server A ready: $account_a"

# Server B, joined with the commands a person would run.
cp "$app/Contents/MacOS/myterm-server" "$run/b/myterm-server"
environment_b=(HOME="$run/b/home" TMPDIR="$run/b/work/" MYTERM_RESTORE_DIRECTORY="$run/b/srv/restore"
    SHELL=/bin/zsh "${server_environment[@]}")
# A server starts shells with the account's own home whatever HOME it was given. zsh reads
# ZDOTDIR first, so these files give B's shells a home inside the run instead.
mkdir -p "$run/b/home"
cat >"$run/b/home/.zshenv" <<ZSHENV
export HOME='$run/b/home'
export ZDOTDIR='$run/b/home'
cd '$run/b/home'
ZSHENV
printf "PS1='server-b$ '\n" >"$run/b/home/.zshrc"
environment_b+=(ZDOTDIR="$run/b/home")
env "${environment_b[@]}" "$run/b/myterm-server" enrollment join-account "$run/b/srv/server-account" \
    --relay "$origin" --name "Second server" >"$run/b/join.out" 2>"$run/b/join.err" &
join_pid=$!
signed=0
approved=0
for _ in $(seq 1 180); do
    if [[ "$signed" == 0 ]]; then
        page=$(sed -n 's/.*Sign in to continue: \([^ ]*\).*/\1/p' "$run/b/join.err" | sed -n 1p)
        if [[ -n "$page" ]]; then
            python3 - "$sign_in" "$page" <<'PY'
import json, sys, urllib.request
request = urllib.request.Request(sys.argv[1], json.dumps({"url": sys.argv[2]}).encode(), {"Content-Type": "application/json"})
callback = json.load(urllib.request.urlopen(request, timeout=30))["callback"]
urllib.request.urlopen(callback, timeout=30).read()
PY
            signed=1
        fi
    fi
    if [[ "$approved" == 0 && -s "$run/b/join.out" ]] && grep -q requestID "$run/b/join.out"; then
        request=$(head -1 "$run/b/join.out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["requestID"])')
        head -1 "$run/b/join.out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])' |
            env TMPDIR="$run/tmp/" "${server_environment[@]}" "$app/Contents/MacOS/myterm-server" \
                enrollment approve "$account_a" "$request"
        approved=1
    fi
    kill -0 "$join_pid" 2>/dev/null || break
    sleep 0.5
done
wait "$join_pid" || { echo "join-account failed" >&2; cat "$run/b/join.err" >&2; exit 1; }
grep -q '"ready"' "$run/b/join.out" || { echo "join-account did not finish" >&2; cat "$run/b/join.out" >&2; exit 1; }
echo "server B joined"

env "${environment_b[@]}" "$run/b/myterm-server" agent-hooks install all >"$run/b/hooks.log" 2>&1 ||
    { echo "agent hooks did not install on server B:"; cat "$run/b/hooks.log"; }
(cd "$run/b/home" && exec env "${environment_b[@]}" "$run/b/myterm-server" "$run/b/terminal.sock" \
    >"$run/b/server.log" 2>&1) &
echo "server B running"
declare -p environment_b >"$run/b/environment"

# B writes its own entry into the account's layout, so the app finds it without being told.
listed=0
for _ in $(seq 1 60); do
    "$0" step "$run" '{"do":"state"}' >"$run/drive/listed.json"
    if grep -q '"Second server"' "$run/drive/listed.json"; then listed=1; break; fi
    sleep 2
done
[[ "$listed" == 1 ]] || { echo "Server B never appeared in the app by itself" >&2; tail -20 "$run/b/server.log" >&2; exit 1; }
echo "server B appeared in the app by itself"

# Nothing else may run on B until a shell there is known to be inside the run.
"$0" step "$run" '{"do":"newTab","kind":"terminal","server":"Second server"}' >/dev/null
sleep 4
python3 - "$0" "$run" <<'PY'
import json, subprocess, sys
script, run = sys.argv[1], sys.argv[2]
subprocess.run([script, "step", run, json.dumps({"do": "type", "text": f"echo $HOME > {run}/b/shell-home\n"})], check=True, capture_output=True)
PY
sleep 2
shell_home=$(cat "$run/b/shell-home" 2>/dev/null || true)
[[ "$shell_home" == "$run/b/home" ]] ||
    { echo "A shell on server B has HOME '$shell_home', not the run's folder; stopping" >&2; exit 1; }
echo "server B's shells have HOME=$shell_home"
"$0" step "$run" '{"do":"key","key":"w","mods":["cmd"]}' >/dev/null
echo "RUN=$run"
echo "send steps with: script/run_account_dev.sh step $run '{\"do\":\"state\"}'"
echo "stop with Ctrl+C or: touch $run/stop"
while [[ ! -e "$run/stop" ]]; do
    kill -0 "$app_pid" 2>/dev/null || { echo "The app quit"; break; }
    remember_jobs
    sleep 2
done
