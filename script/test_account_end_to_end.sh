#!/bin/bash
# Real myterm-server, the Worker running locally, and the Swift account client, with no Mac app.
# Everything runs in a temporary folder and is stopped afterwards; an installed MyTerm is not touched.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)

while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(MYTERM[A-Z0-9_]*\)=.*/\1/p')
if ! command -v node >/dev/null 2>&1 && command -v fnm >/dev/null 2>&1; then eval "$(fnm env)"; fi
command -v node >/dev/null 2>&1 || { echo "node is required" >&2; exit 1; }
# One build folder for every server test, as a second copy takes gigabytes.
export CARGO_TARGET_DIR="$repository/Services/terminal-state/target"
# Full debug information and incremental state are what fill the disk.
export CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=line-tables-only

# --relay runs only the local relay until interrupted, for servers started by hand.
if [[ "${1:-}" == "--relay" ]]; then
    (cd "$repository/Services/relay-cloudflare" && npm run build)
    MYTERM_E2E_ROOT=$(mktemp -d /tmp/mt-relay-XXXXXX) MYTERM_E2E_RELAY_ONLY=1 \
        exec node "$repository/Packages/MyTermRemote/Tests/EndToEnd/harness.mjs"
fi

source "$repository/script/select_signing_identity.sh"
identity=$(myterm_select_signing_identity 0)
[[ "$identity" != "-" ]] || { echo "The server needs a signing identity with a team" >&2; exit 1; }

# E2E_OLD_OWNER and E2E_OLD_HOST name release tags. The first server then runs that release's
# session owner and conversation host, built from its own source into the existing build folder as
# test programs, so that nothing replaces the server binary. What was built from that source is
# removed again afterwards; the crates it shares with this release stay.
scratch=""
run=""
# Everything of a run is either started from its folder or works in it. Shells hide their command
# line's origin, so the second look is at where each process works.
leftovers() {
    local listing
    listing=$(ps -axww -o pid=,command=)
    {
        awk -v marker="${run##*/}" 'index($0, marker) { print $1 }' <<<"$listing"
        { lsof -a -d cwd -F pn 2>/dev/null || true; } |
            awk -v marker="${run##*/}" '/^p/ { pid = substr($0, 2) } /^n/ && index($0, marker) { print pid }'
    } | sort -u
}
# Fails when the harness left a process or the folder behind, after removing both.
check_run() {
    [[ -n "$run" ]] || return 0
    local left="" attempt
    for attempt in 1 2 3 4 5; do
        left=$(leftovers)
        [[ -n "$left" ]] || break
        sleep 1
    done
    local failed=0
    if [[ -n "$left" ]]; then
        echo "The end-to-end run left processes behind:" >&2
        ps -ww -o pid=,command= -p "$(tr '\n' ',' <<<"$left" | sed 's/,$//')" >&2 || true
        kill -9 $left 2>/dev/null || true
        failed=1
    fi
    if [[ -e "$run" ]]; then
        echo "The end-to-end run left its folder behind: $run" >&2
        rm -rf "$run"
        failed=1
    fi
    run=""
    return "$failed"
}
cleanup() {
    check_run || true
    [[ -n "$scratch" ]] || return 0
    node "$repository/Packages/MyTermRemote/Tests/EndToEnd/remove_old_builds.mjs" "$scratch"
    rm -rf "$scratch"
}
trap cleanup EXIT

# build_old <tag> <test function>; sets `program`.
build_old() {
    local source="$scratch/$1"
    mkdir -p "$source"
    git -C "$repository" archive "$1" Services/local-terminal Services/terminal-state Vendor/MyTermApproval | tar -x -C "$source"
    # The terminal engine is a checkout git does not hold. Pointing at the one already here also
    # reuses what is built of it.
    sed -i '' "s|path = \"\.engine/|path = \"$repository/Services/terminal-state/.engine/|" \
        "$source/Services/terminal-state/Cargo.toml"
    ln -s "$repository/Vendor/MyTermApproval/.approval" "$source/Vendor/MyTermApproval/.approval"
    printf '\n#[cfg(test)]\n#[test]\n#[ignore = "run by the account end-to-end test"]\n%s\n' "$2" \
        >>"$source/Services/local-terminal/src/main.rs"
    (cd "$source/Services/local-terminal" &&
        cargo +1.99.1 test --no-run --bin myterm-server --message-format=json-render-diagnostics) \
        >"$source/build.jsonl"
    program=$(sed -n 's/.*"executable":"\([^"]*myterm_server-[^"]*\)".*/\1/p' "$source/build.jsonl" | tail -1)
    [[ -x "$program" ]] || { echo "The $1 program did not build" >&2; exit 1; }
}

old_owner=""
old_host=""
if [[ -n "${E2E_OLD_OWNER:-}${E2E_OLD_HOST:-}" ]]; then
    scratch=$(mktemp -d /tmp/mt-old-XXXXXX)
fi
if [[ -n "${E2E_OLD_OWNER:-}" ]]; then
    build_old "$E2E_OLD_OWNER" 'fn old_session_owner() -> io::Result<()> {
    let path = PathBuf::from(std::env::var_os("MYTERM_OLD_SOCKET").unwrap());
    let authentication = ClientAuthentication::new()?;
    install_shutdown_handler()?;
    handoff::run_owner(&path, Shell::for_user()?, None, None, |stream| {
        authentication.authenticate_server(stream)?;
        socket::peer_pid(stream)
    }, || STOPPING.load(Ordering::Relaxed))
    .map(|_| ())
}
// That release'"'"'s frontend, up only while one shell is started through it, as a client would.
#[cfg(test)]
#[test]
#[ignore = "run by the account end-to-end test"]
fn old_frontend_launch() -> io::Result<()> {
    let path = PathBuf::from(std::env::var_os("MYTERM_OLD_SOCKET").unwrap());
    let authentication = ClientAuthentication::new()?;
    let done = AtomicBool::new(false);
    std::thread::scope(|scope| {
        let client = scope.spawn(|| {
            let started = old_shell(&path);
            done.store(true, Ordering::Relaxed);
            started
        });
        handoff::run_frontend(
            &path,
            None::<fn() -> io::Result<()>>,
            |stream| authentication.authenticate_server(stream),
            |_| Ok(()),
            None,
            || done.load(Ordering::Relaxed),
        )?;
        let pid = client.join().map_err(|_| io::Error::other("the client failed"))??;
        println!("OLD-SHELL {pid}");
        Ok(())
    })
}

#[cfg(test)]
fn old_shell(path: &Path) -> io::Result<u32> {
    use std::io::{Read, Write};
    let started = std::time::Instant::now();
    let mut stream = loop {
        match std::os::unix::net::UnixStream::connect(path) {
            Ok(stream) => break stream,
            Err(error) if started.elapsed().as_secs() > 15 => return Err(error),
            Err(_) => std::thread::sleep(std::time::Duration::from_millis(20)),
        }
    };
    stream.set_read_timeout(Some(std::time::Duration::from_secs(10)))?;
    let mut payload = [[61_u8; 16], [94_u8; 16]].concat();
    payload.extend_from_slice(
        br#"{"shell":"/bin/sh","arguments":["-i"],"columns":80,"rows":24,"cellWidth":9,"cellHeight":16}"#,
    );
    stream.write_all(&[11])?;
    stream.write_all(&(payload.len() as u32).to_be_bytes())?;
    stream.write_all(&payload)?;
    let mut header = [0; 5];
    stream.read_exact(&mut header)?;
    let mut reply = vec![0; u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize];
    stream.read_exact(&mut reply)?;
    match (header[0], reply.get(4..8)) {
        (0x81, Some(pid)) => Ok(u32::from_be_bytes([pid[0], pid[1], pid[2], pid[3]])),
        _ => Err(io::Error::other(String::from_utf8_lossy(&reply).into_owned())),
    }
}'
    old_owner=$program
fi
if [[ -n "${E2E_OLD_HOST:-}" ]]; then
    build_old "$E2E_OLD_HOST" 'fn old_conversation_host() -> io::Result<()> {
    let value = |name: &str| PathBuf::from(std::env::var_os(name).unwrap());
    run_conversation_host(&value("MYTERM_OLD_SOCKET"), value("MYTERM_OLD_STATE"))
}
// One finished conversation in that host, made as a client of it before this release is up.
#[cfg(test)]
#[test]
#[ignore = "run by the account end-to-end test"]
fn old_conversation_make() -> io::Result<()> {
    use std::io::{Read, Write};
    let value = |name: &str| std::env::var(name).unwrap();
    let mut stream = std::os::unix::net::UnixStream::connect(value("MYTERM_OLD_SOCKET"))?;
    stream.set_read_timeout(Some(std::time::Duration::from_secs(20)))?;
    // Sends a request and reads until a frame holds `wanted`; returns that frame.
    let mut ask = |kind: u8, body: serde_json::Value, wanted: &str| -> io::Result<String> {
        let payload = body.to_string();
        stream.write_all(&[kind])?;
        stream.write_all(&(payload.len() as u32).to_be_bytes())?;
        stream.write_all(payload.as_bytes())?;
        loop {
            let mut header = [0; 5];
            stream.read_exact(&mut header)?;
            let mut reply = vec![0; u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize];
            stream.read_exact(&mut reply)?;
            let reply = String::from_utf8_lossy(&reply).into_owned();
            if header[0] == 0xA2 {
                return Err(io::Error::other(reply));
            }
            if reply.contains(wanted) {
                return Ok(reply);
            }
        }
    };
    let client = serde_json::json!({"name": "Studio Mac", "kind": "mac"});
    ask(64, serde_json::json!({"id": "v", "clientId": "a".repeat(32), "name": "Studio Mac", "kind": "mac"}), "\"v\"")?;
    ask(24, serde_json::json!({"id": "h", "protocol": 1, "client": client}), "\"h\"")?;
    let folder = value("MYTERM_OLD_FOLDER");
    let made = ask(27, serde_json::json!({"id": "c", "agent": "scripted", "baseFolder": folder, "folder": folder}), "\"c\"")?;
    let made: serde_json::Value = serde_json::from_str(&made).map_err(io::Error::other)?;
    let conversation = made["result"]["summary"]["id"].as_str().ok_or_else(|| io::Error::other("no id"))?.to_owned();
    ask(31, serde_json::json!({"id": "s", "conversation": conversation, "text": "made by the earlier release"}), "\"s\"")?;
    ask(28, serde_json::json!({"id": "w", "conversation": conversation, "after": 0}), "turn.completed")?;
    println!("OLD-CONVERSATION {conversation}");
    Ok(())
}'
    old_host=$program
fi

# The Worker and the server share nothing, so they build at the same time.
(cd "$repository/Services/relay-cloudflare" && npm run build) &
worker=$!
# E2E_SERVER names a server already built, for a run that must not see the source change under it.
if [[ -z "${E2E_SERVER:-}" ]]; then
    (cd "$repository/Services/local-terminal" && cargo +1.99.1 build --bin myterm-server)
fi
wait "$worker"

# Short, because a socket path has to fit in sockaddr_un.
run=$(mktemp -d /tmp/mt-e2e-XXXXXX)
status=0
# The alarm outlives exec, and ends a harness that is stuck whatever it is stuck on.
MYTERM_E2E_ROOT="$run" \
MYTERM_E2E_OLD_OWNER="$old_owner" \
MYTERM_E2E_OLD_HOST="$old_host" \
MYTERM_E2E_IDENTITY="$identity" \
MYTERM_E2E_SERVER="${E2E_SERVER:-$CARGO_TARGET_DIR/debug/myterm-server}" \
    perl -e 'alarm shift; exec @ARGV or die "exec: $!"' 660 \
    node "$repository/Packages/MyTermRemote/Tests/EndToEnd/harness.mjs" || status=$?
check_run || status=1
exit "$status"
