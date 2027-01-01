#!/usr/bin/env bash
# Two real servers and a relay on this computer, with no Mac app, for driving the phone app in a
# simulator. Everything lives in one temporary folder; leaving by any route stops what it started
# and removes it. An installed MyTerm is not touched.
#
# The agent on both servers is a stand-in `claude` that answers with what it was sent, so that no
# real model or sign-in is involved.
#
#   script/run_account_phone.sh                    runs until Ctrl+C, or until <run>/stop exists
#   script/run_account_phone.sh approve <run> <requestID> <code>
#   script/run_account_phone.sh restart <run> a|b  stops and starts that server's frontend
#   script/run_account_phone.sh relay <run> drop|resume
#
# Build the app for it with:
#   OTHER_SWIFT_FLAGS='$(inherited) -DMYTERM_ISOLATED_RUST_WORKSPACES -DMYTERM_TEST_RELAY_HOOK'
# and launch it with the MYTERM_TEST_RELAY_* values in <run>/phone.env.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)

server_environment() {
    local run=$1 key=$2
    env_list=(HOME="$run/$key/home" ZDOTDIR="$run/$key/home" TMPDIR="$run/$key/work/"
        MYTERM_RESTORE_DIRECTORY="$run/$key/srv/restore" SHELL=/bin/zsh
        MYTERM_TEST_RELAY_ADDRESS="$(cat "$run/address")" MYTERM_TEST_RELAY_CA="$(cat "$run/authority")"
        MYTERM_TEST_NO_BROWSER=1)
}

start_server() {
    local run=$1 key=$2
    server_environment "$run" "$key"
    (cd "$run/$key/home" && exec env "${env_list[@]}" "$run/myterm-server" "$run/$key/terminal.sock" \
        >>"$run/$key/server.log" 2>&1) &
    echo $! >"$run/$key/pid"
}

case "${1:-}" in
approve)
    server_environment "$2" a
    echo "$4" | env "${env_list[@]}" "$2/myterm-server" enrollment approve "$2/a/srv/server-account" "$3"
    exit ;;
restart)
    pid=$(cat "$2/$3/pid")
    # A server that already died is exactly what a restart is asked to bring back.
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid"
        sleep 5
    fi
    start_server "$2" "$3"
    echo "server $3 restarted"
    exit ;;
relay)
    signal=STOP
    [[ "$3" == drop ]] || signal=CONT
    group=$(ps -o pgid= -p "$(cat "$2/relay.pid")" | tr -d ' ')
    pgrep -g "$group" | while read -r pid; do
        command=$(ps -o command= -p "$pid")
        [[ "$command" != *harness.mjs* && "$command" != *workerd* ]] || kill -"$signal" "$pid"
    done
    echo "relay $3"
    exit ;;
"") ;;
*) echo "unknown argument: $1" >&2; exit 2 ;;
esac

while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
source "$repository/script/select_signing_identity.sh"
identity=$(myterm_select_signing_identity 0)
[[ "$identity" != "-" ]] || { echo "The server needs a signing identity with a team" >&2; exit 1; }

# Short, because a socket path has to fit in sockaddr_un.
run=$(mktemp -d /tmp/mt-ph-XXXXXX)
run=$(cd -P "$run" && pwd)
relay_pid=""
cleanup() {
    trap - EXIT INT TERM HUP
    set +e
    [[ -z "$relay_pid" ]] || { "$0" relay "$run" resume >/dev/null 2>&1; kill -- -"$relay_pid" 2>/dev/null; }
    local marker=${run##*/} pids
    pids=$(ps -axww -o pid=,command= | awk -v marker="$marker" -v self="$$" 'index($0, marker) && $1 != self { print $1 }'
        lsof -a -d cwd -F pn 2>/dev/null | awk -v marker="$marker" '/^p/ { pid = substr($0, 2) } /^n/ && index($0, marker) { print pid }')
    [[ -z "$pids" ]] || kill $pids 2>/dev/null
    sleep 2
    [[ -z "$pids" ]] || kill -9 $pids 2>/dev/null
    rm -rf "$run"
    [[ ! -e "$run" ]] || echo "Folder left behind: $run" >&2
    echo "run cleaned up"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

cp "$repository/Services/local-terminal/target/debug/myterm-server" "$run/myterm-server"
codesign --force --sign "$identity" --options runtime \
    --identifier com.gordonbeeming.myterm.dev.local-terminal "$run/myterm-server"

set -m
"$repository/script/test_account_end_to_end.sh" --relay >"$run/relay.log" 2>&1 &
relay_pid=$!
set +m
echo "$relay_pid" >"$run/relay.pid"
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
setting serverEnvironment.MYTERM_TEST_RELAY_ADDRESS >"$run/address"
setting serverEnvironment.MYTERM_TEST_RELAY_CA >"$run/authority"
# The authority file belongs to the relay's folder; the simulator reads it from this one.
cp "$(cat "$run/authority")" "$run/ca.pem"

for key in a b; do
    mkdir -m 700 "$run/$key"
    mkdir -p "$run/$key/home/bin" "$run/$key/work" "$run/$key/srv/restore" "$run/$key/home/site"
    chmod 700 "$run/$key/srv" "$run/$key/srv/restore"
    printf "export HOME='%s'\nexport PATH='%s':\$PATH\ncd '%s'\n" \
        "$run/$key/home" "$run/$key/home/bin" "$run/$key/home" >"$run/$key/home/.zshenv"
    printf "PS1='server-$key$ '\n" >"$run/$key/home/.zshrc"
    # Login shells reorder PATH after .zshenv.
    printf "export PATH='%s':\$PATH\n" "$run/$key/home/bin" >"$run/$key/home/.zprofile"
    printf 'notes kept on server %s\n' "$key" >"$run/$key/home/site/notes.txt"
    # Many files fetched at once, counted on the page, so a tunnel that drops some is seen.
    python3 - "$run/$key/home/site" "$key" <<'PY'
import base64, pathlib, sys
site, key = pathlib.Path(sys.argv[1]), sys.argv[2]
pixel = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")
(site / "files").mkdir()
for n in range(150):
    (site / "files" / f"pixel-{n}.png").write_bytes(pixel)
for n in range(50):
    (site / "files" / f"part-{n}.js").write_text("loaded++; show();\n")
tags = "".join(f'<img src="files/pixel-{n}.png" onload="loaded++; show()" onerror="failed++; show()">' for n in range(150))
tags += "".join(f'<script async src="files/part-{n}.js" onerror="failed++; show()"></script>' for n in range(50))
(site / "index.html").write_text(
    f'<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width">'
    f'<title>Site on {key}</title><h1>Served by server {key}</h1><p id=count></p>'
    '<script>var loaded = 0, failed = 0; function show() { document.getElementById("count").textContent = '
    '"Loaded " + loaded + " of 200 files, " + failed + " failed"; }</script>' + tags)
PY
    cat >"$run/$key/home/bin/claude" <<'AGENT'
#!/usr/bin/env python3
# Answers in Claude's stream format. "needs approval" in a message asks to run a command first, and
# "take your time" keeps the turn open for four minutes, so steering, queueing and stopping can be tried.
import json, os, queue, sys, threading, time
if "--version" in sys.argv: print("2.0.0 (stand-in)"); sys.exit()
if sys.argv[1:3] == ["auth", "status"]: print('{"loggedIn": true}'); sys.exit()
def say(message): print(json.dumps(message), flush=True)
def log(entry):
    with open(os.path.join(os.environ.get("HOME", "."), "agent-received.log"), "a") as out:
        out.write(json.dumps(entry) + "\n")
def words(message):
    content = message["message"]["content"]
    blocks = content if isinstance(content, list) else [{"type": "text", "text": content}]
    text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
    return sum(1 for b in blocks if b.get("type") == "image"), text
def reply(text):
    global turn
    turn += 1
    say({"type": "assistant", "message": {"id": "msg_%d_%d" % (os.getpid(), turn), "role": "assistant",
         "content": [{"type": "text", "text": text}]}})
def control(message):
    request = message["request"]["subtype"]
    say({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"],
         "response": {"commands": [], "models": [{"value": "stand-in", "displayName": "Stand-in"}]}}})
    return request
lines = queue.Queue()
def read():
    for line in sys.stdin:
        lines.put(json.loads(line))
    lines.put(None)
threading.Thread(target=read, daemon=True).start()
turn = 0
waiting = []
while True:
    message = waiting.pop(0) if waiting else lines.get()
    if message is None: break
    if message.get("type") == "control_request": control(message); continue
    if message.get("type") != "user": continue
    images, text = words(message)
    log({"images": images, "text": text})
    say({"type": "system", "subtype": "init", "session_id": "stand-in-session", "model": "stand-in"})
    say(message)
    stopped = False
    if "needs approval" in text:
        say({"type": "control_request", "request_id": "ask-%d" % turn, "request": {"subtype": "can_use_tool",
             "tool_name": "Bash", "input": {"command": "make release"}, "tool_use_id": "tool-%d" % turn}})
        while True:
            answer = lines.get()
            if answer is None: sys.exit()
            if answer.get("type") == "control_response":
                behaviour = answer["response"]["response"].get("behavior")
                log({"approval": behaviour}); reply("You answered: %s" % behaviour); break
            if answer.get("type") == "control_request": control(answer)
            else: waiting.append(answer)
    elif "take your time" in text:
        reply("Working on it.")
        end = time.time() + 240
        while time.time() < end and not stopped:
            try: other = lines.get(timeout=0.5)
            except queue.Empty: continue
            if other is None: sys.exit()
            if other.get("type") == "control_request":
                stopped = control(other) == "interrupt"
            elif other.get("type") == "user":
                more = words(other)
                log({"steer": more[1]}); say(dict(other, isReplay=True)); reply("Steered with: %s" % more[1])
        log({"stopped": stopped})
        if not stopped: reply("Finished taking my time.")
    else:
        reply("Received %d image(s) and this text: %s" % (images, text))
    say({"type": "result", "subtype": "error_during_execution" if stopped else "success",
         "is_error": stopped, "session_id": "stand-in-session"})
AGENT
    chmod 755 "$run/$key/home/bin/claude"
done

sign_in_page() {
    python3 - "$sign_in" "$1" <<'PY'
import json, sys, urllib.request
request = urllib.request.Request(sys.argv[1], json.dumps({"url": sys.argv[2]}).encode(), {"Content-Type": "application/json"})
callback = json.load(urllib.request.urlopen(request, timeout=30))["callback"]
urllib.request.urlopen(callback, timeout=30).read()
PY
}

# Runs a sign-in command with the commands a person would run, answering the passkey page.
enroll() {
    local key=$1; shift
    server_environment "$run" "$key"
    env "${env_list[@]}" "$run/myterm-server" enrollment "$@" >"$run/$key/join.out" 2>"$run/$key/join.err" &
    local pid=$! signed=0 approved=0 page
    for _ in $(seq 1 180); do
        page=$(sed -n 's/.*Sign in to continue: \([^ ]*\).*/\1/p' "$run/$key/join.err" | sed -n 1p)
        if [[ "$signed" == 0 && -n "$page" ]]; then sign_in_page "$page"; signed=1; fi
        if [[ "$key" == b && "$approved" == 0 ]] && grep -q requestID "$run/b/join.out"; then
            "$0" approve "$run" \
                "$(head -1 "$run/b/join.out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["requestID"])')" \
                "$(head -1 "$run/b/join.out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])')"
            approved=1
        fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
    done
    wait "$pid" || { echo "enrollment on $key failed" >&2; cat "$run/$key/join.err" >&2; exit 1; }
    grep -q '"ready"' "$run/$key/join.out" || { echo "enrollment on $key did not finish" >&2; cat "$run/$key/join.out" >&2; exit 1; }
}

enroll a create-account "$run/a/srv/server-account" --relay "$origin" --name "First server"
start_server "$run" a
enroll b join-account "$run/b/srv/server-account" --relay "$origin" --name "Second server"
start_server "$run" b
ports=()
for key in a b; do
    port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
    (cd "$run/$key/home/site" && exec python3 -m http.server "$port" --bind 127.0.0.1 >"$run/$key/site.log" 2>&1) &
    ports+=("$port")
done
{
    echo "MYTERM_TEST_RELAY_ADDRESS=$(cat "$run/address")"
    echo "MYTERM_TEST_RELAY_CA=$run/ca.pem"
    echo "MYTERM_TEST_RELAY_SIGNIN=$sign_in"
} >"$run/phone.env"
echo "server A page: http://localhost:${ports[0]}/   server B page: http://localhost:${ports[1]}/"
echo "RUN=$run"
echo "stop with Ctrl+C or: touch $run/stop"
while [[ ! -e "$run/stop" ]]; do sleep 2; done
