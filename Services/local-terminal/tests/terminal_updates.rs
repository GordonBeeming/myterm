//! An update from a release whose session owner says nothing of its agents or its lines, v1.8, with
//! everything a person may have open. `script/test_old_terminals.sh` has both servers.

mod whole_server;

use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::thread;
use std::time::Duration;
use whole_server::WholeServer;

/// Reports as the app's hooks do, and works on `long` until the test lets it finish.
const AGENT: &str = r#"#!/bin/sh
here=$(dirname "$0")
id=$1
[ "$1" = --resume ] && id=$2
report() { printf '\033]7337;agent=claude;event=%s;session=%s;turn_start=%s\033\\' "$1" "$id" "$2"; }
echo "$id $*" >> "$here/runs"
report ready
echo "agent $id is here"
while read -r line; do
  report working 1
  if [ "$line" = long ]; then while [ ! -e "$here/gate" ]; do sleep 0.05; done; fi
  echo "answered $line"
  report finished
done
"#;

const PROMPT: u8 = 0x41;
const UNTOUCHED: u8 = 0x42;
const IDLE: u8 = 0x43;
const WORKING: u8 = 0x44;
const PROGRAM: u8 = 0x45;
/// What a shell runs by itself has no process to see.
const LOOP: u8 = 0x46;
const ALL: [u8; 6] = [PROMPT, UNTOUCHED, IDLE, WORKING, PROGRAM, LOOP];

fn id(session: u8) -> String {
    let part = |count: usize| format!("{session:02x}").repeat(count);
    [part(4), part(2), part(2), part(2), part(6)].join("-")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: updates")]
fn a_release_that_says_nothing_of_its_agents_is_updated_without_losing_any() {
    let named = |name| std::env::var_os(name).map(PathBuf::from);
    let (Some(release), Some(update), Some(app)) = (
        named("TERMINAL_TEST_OLD_SERVER"),
        named("TERMINAL_TEST_NEW_SERVER"),
        named("TERMINAL_TEST_APP"),
    ) else {
        return;
    };
    let folder = tempfile::Builder::new().prefix("up").tempdir().unwrap();
    let root = folder.path();
    for private in [root.to_owned(), root.join("restore")] {
        fs::create_dir_all(&private).unwrap();
        fs::set_permissions(&private, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let claude = root.join("claude");
    fs::write(&claude, AGENT).unwrap();
    fs::set_permissions(&claude, fs::Permissions::from_mode(0o700)).unwrap();
    let claude = claude.display();
    let server = WholeServer { root: root.to_owned(), app };
    let runs = || fs::read_to_string(root.join("runs")).unwrap();

    let before = server.start(&release, "old.log");
    let (kind, reason) = server.answer(52, &[PROMPT; 16]);
    assert_eq!(kind, 0x83, "this release knows more than the test is about: {reason:?}");
    let mut prompt = server.terminal_of_the_app(PROMPT);
    prompt.run("for i in {1..100}; do echo row-$i; done; cd /private/tmp; kept=here");
    let mut untouched = server.terminal_of_the_app(UNTOUCHED);
    untouched.run("echo never-touched-again");
    let [mut idle, mut working] = [(IDLE, "one"), (WORKING, "two")].map(|(session, name)| {
        let mut terminal = server.terminal_of_the_app(session);
        terminal.enter(&format!("{claude} {name}\r"));
        terminal.until(&format!("agent {name} is here"));
        server.save_command(session, &format!("{claude} --resume {name}"));
        terminal
    });
    idle.enter("hello\r");
    idle.until("answered hello");
    working.enter("long\r");
    working.until("event=working");
    let mut program = server.terminal_of_the_app(PROGRAM);
    program.enter("sed -l 's/^/got /'\r");
    let mut in_shell = server.terminal_of_the_app(LOOP);
    in_shell.enter("while read -r line; do echo \"got $line\"; done\r");
    for running in [&mut program, &mut in_shell] {
        running.enter("first\r");
        running.until("got first");
    }
    let old = [&prompt, &untouched, &idle, &working, &program, &in_shell].map(|terminal| terminal.shell);
    drop((prompt, untouched, idle, working, program, in_shell));

    before.stop();
    let _after = server.start(&update, "new.log");
    let mut terminals = ALL.map(|session| server.attach(session));
    assert_eq!(terminals.each_ref().map(|terminal| terminal.shell), old);
    for (terminal, shown) in terminals
        .iter_mut()
        .zip(["row-1", "never-touched-again", "answered hello", "agent two is here", "got first", "got first"])
    {
        terminal.until(shown);
    }
    let [mut prompt, untouched, mut idle, mut working, mut program, mut in_shell] = terminals;
    for running in [&mut program, &mut in_shell] {
        running.enter("second\r");
        running.until("got second");
    }

    // Longer than what is idle waits before it moves. Nobody can say that these are.
    thread::sleep(Duration::from_secs(40));
    assert_eq!(ALL.map(|session| server.shell_now(session)), old.map(Some));

    // Its next prompt is the evidence.
    prompt.run("echo $kept");
    server.moved(PROMPT, old[0]);
    assert_eq!(prompt.was_told_of_an_end(), None, "a client was told that its session ended");
    let mut prompt = server.attach(PROMPT);
    prompt.until("row-1");
    prompt.until("row-100");
    prompt.enter("pwd; echo it-'works'\r");
    prompt.until("/private/tmp");
    prompt.until("it-works");

    // Somebody who asks for everything at once still stops no agent that may be at work.
    drop(untouched);
    let answer = server.move_now(json!({"all": true}));
    let mut told = answer["sessions"].as_array().unwrap().clone();
    told.sort_by_key(|session| session["id"].to_string());
    let stays = |session, staying: &str| json!({"id": id(session), "staying": staying});
    let expected: Value = json!([
        {"id": id(UNTOUCHED)},
        stays(IDLE, "unknown"),
        stays(WORKING, "unknown"),
        stays(PROGRAM, "programRunning"),
        stays(LOOP, "programRunning"),
    ]);
    assert_eq!(json!(told), expected);
    server.moved(UNTOUCHED, old[1]);
    server.attach(UNTOUCHED).until("never-touched-again");
    for (session, shell) in ALL.into_iter().zip(old).skip(2) {
        assert_eq!(server.shell_now(session), Some(shell));
    }
    assert_eq!(runs(), "one one\ntwo two\n");

    // A turn that was seen to finish is the evidence for an agent.
    idle.enter("again\r");
    idle.until("answered again");
    server.moved(IDLE, old[2]);
    let mut idle = server.attach(IDLE);
    idle.until("answered hello");
    idle.until("agent one is here");
    idle.enter("there\r");
    idle.until("answered there");
    assert_eq!(server.shell_now(WORKING), Some(old[3]));
    assert_eq!(runs(), "one one\ntwo two\none --resume one\n");

    fs::write(root.join("gate"), "").unwrap();
    working.until("answered long");
    // Its turn had begun before the update, so nobody saw which one this was the end of.
    thread::sleep(Duration::from_secs(40));
    assert_eq!(server.shell_now(WORKING), Some(old[3]));
    working.enter("more\r");
    working.until("answered more");
    server.moved(WORKING, old[3]);
    let mut working = server.attach(WORKING);
    working.until("answered long");
    working.until("agent two is here");
    assert_eq!(runs(), "one one\ntwo two\none --resume one\ntwo --resume two\n");

    for (session, shell, mut running) in [(PROGRAM, old[4], program), (LOOP, old[5], in_shell)] {
        running.enter("third\r");
        running.until("got third");
        assert_eq!(server.shell_now(session), Some(shell), "it never stopped");
        running.seen.clear();
        running.enter("\u{3}");
        running.until("\u{1b}]7339;prompt\u{7}");
        // A prompt right after a key that sent no line may be older than the key.
        running.run("true");
        server.moved(session, shell);
        server.attach(session).until("got third");
    }

    // It has nothing left.
    let gone = || UnixStream::connect(server.owner(0)).is_err();
    for _ in 0..600 {
        if gone() {
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    assert!(gone(), "the earlier owner is still there");
}
