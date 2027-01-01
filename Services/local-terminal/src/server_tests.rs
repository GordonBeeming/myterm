use super::*;
use crate::tests::{receive, send, TestDirectory};

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_expired_handshake_cannot_start_a_shell() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    server.step(100)?;
    server
        .connections
        .values_mut()
        .next()
        .unwrap()
        .handshake_deadline = Instant::now();
    send(&mut socket, START, &[20; 16])?;
    server.step(100)?;
    assert!(server.connections.is_empty());
    assert!(server.sessions.is_empty());

    let mut next = UnixStream::connect(&path)?;
    next.set_read_timeout(Some(Duration::from_secs(1)))?;
    send(&mut next, START, &[21; 16])?;
    server.step(100)?;
    server.step(100)?;
    assert_eq!(receive(&mut next)?.0, READY);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn batched_resize_waits_for_earlier_input_to_reach_the_pty() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(1)))?;
    send(&mut socket, START, &[22; 16])?;
    server.step(100)?;
    server.step(100)?;
    assert_eq!(receive(&mut socket)?.0, READY);

    send(&mut socket, INPUT, b"printf 'before resize'\r")?;
    send(&mut socket, RESIZE, &[0, 91, 0, 37])?;
    server.step(100)?;
    assert!(!server
        .sessions
        .values()
        .next()
        .unwrap()
        .pending_input
        .is_empty());
    assert_eq!(
        pty_size(&server.sessions.values().next().unwrap().pty)?,
        (80, 24)
    );

    let deadline = Instant::now() + Duration::from_secs(1);
    while pty_size(&server.sessions.values().next().unwrap().pty)? == (80, 24) {
        assert!(
            Instant::now() < deadline,
            "queued resize did not reach the PTY"
        );
        server.step(100)?;
    }
    assert!(server
        .sessions
        .values()
        .next()
        .unwrap()
        .pending_input
        .is_empty());
    assert_eq!(
        pty_size(&server.sessions.values().next().unwrap().pty)?,
        (91, 37)
    );
    Ok(())
}

fn pty_size(session: &Session) -> io::Result<(u16, u16)> {
    let mut size = std::mem::MaybeUninit::<libc::winsize>::uninit();
    check(unsafe {
        libc::ioctl(
            session.master.as_raw_fd(),
            libc::TIOCGWINSZ,
            size.as_mut_ptr(),
        )
    })?;
    let size = unsafe { size.assume_init() };
    Ok((size.ws_col, size.ws_row))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn listener_exhaustion_backs_off_without_stopping_a_live_terminal() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    // One PTY, one normal connection and one reserved command connection.
    server.descriptor_budget = 5;
    let mut client = UnixStream::connect(&path)?;
    client.set_read_timeout(Some(Duration::from_secs(1)))?;
    let session_id = [44; 16];
    send(&mut client, START, &session_id)?;
    server.step(100)?;
    server.step(100)?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, READY);
    assert!(server.can_admit(1, 2));
    assert!(!server.can_admit(2, 2));

    // Inject both kernel errors at the event-loop handler without changing
    // this process's descriptor limit for parallel fixture threads.
    server.accept_error(io::Error::from_raw_os_error(libc::EMFILE))?;
    server.accept_error(io::Error::from_raw_os_error(libc::ENFILE))?;
    assert!(server
        .accept_retry_at
        .is_some_and(|then| then > Instant::now()));

    let mut next = UnixStream::connect(&path)?;
    next.set_read_timeout(Some(Duration::from_secs(1)))?;
    send(&mut next, ATTACH, &session_id)?;
    server.step(0)?;
    assert_eq!(server.connections.len(), 1);
    assert_eq!(
        server.sessions[&session_id].pty.child.id().to_be_bytes(),
        identity[4..]
    );

    drop(client);
    server.accept_retry_at = Some(Instant::now());
    server.step(100)?;
    server.step(100)?;
    assert_eq!(receive(&mut next)?, (READY, identity));
    Ok(())
}

#[test]
fn the_file_limit_admits_a_full_server() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let mut server = Server::bind(&directory.0.join("s"), |_| Ok(()), Shell::for_test())?;
    server.descriptor_budget = FILE_LIMIT as usize - FD_HEADROOM;
    assert!(server.can_admit(MAX_SESSIONS, MAX_CONNECTIONS));
    Ok(())
}

fn report(event: &str) -> Vec<u8> {
    format!("\x1b]7337;agent=claude;event={event};session=abc\x1b\\").into_bytes()
}

#[test]
fn the_scanner_reads_each_agent_event() {
    for (event, state, busy) in [
        ("working", AgentState::Working, true),
        ("awaitingInput", AgentState::AwaitingInput, true),
        ("awaiting_input", AgentState::AwaitingInput, true),
        ("notification", AgentState::AwaitingInput, true),
        ("finished", AgentState::Finished, false),
        ("idle", AgentState::Finished, false),
        ("ready", AgentState::Ready, false),
        ("exited", AgentState::Exited, false),
        ("session_end", AgentState::Exited, false),
        ("WORKING", AgentState::Working, true),
    ] {
        let mut scanner = AgentActivityScanner::default();
        scanner.observe(&report(event));
        assert_eq!(scanner.state, Some(state), "{event}");
        assert_eq!(scanner.is_busy(), busy, "{event}");
    }
}

#[test]
fn the_scanner_accepts_a_bell_terminator() {
    let mut scanner = AgentActivityScanner::default();
    scanner.observe(b"\x1b]7337;agent=codex;event=working\x07");
    assert!(scanner.is_busy());
}

#[test]
fn the_scanner_sees_a_report_split_at_any_byte() {
    for terminator in [&b"\x1b\\"[..], &b"\x07"[..]] {
        let mut whole = b"\x1b]7337;agent=claude;event=working;session=abc".to_vec();
        whole.extend_from_slice(terminator);
        for split in 0..=whole.len() {
            let mut scanner = AgentActivityScanner::default();
            scanner.observe(&whole[..split]);
            scanner.observe(&whole[split..]);
            assert_eq!(scanner.state, Some(AgentState::Working), "split at {split}");
        }
        let mut scanner = AgentActivityScanner::default();
        for byte in &whole {
            scanner.observe(std::slice::from_ref(byte));
        }
        assert_eq!(scanner.state, Some(AgentState::Working), "one byte at a time");
    }
}

#[test]
fn the_last_report_wins_and_other_output_is_ignored() {
    let mut scanner = AgentActivityScanner::default();
    let mut stream = b"prompt$ \x1b[31mred\x1b[0m \x1b]0;a title\x07".to_vec();
    stream.extend(report("working"));
    stream.extend_from_slice(b"more output\r\n\x1b]7338;token\x07");
    scanner.observe(&stream);
    assert_eq!(scanner.state, Some(AgentState::Working));
    scanner.observe(&report("finished"));
    assert_eq!(scanner.state, Some(AgentState::Finished));
    assert!(!scanner.is_busy());
}

#[test]
fn the_scanner_ignores_reports_it_cannot_trust() {
    for bytes in [
        &b"\x1b]7337;event=working\x07"[..],
        b"\x1b]7337;agent=claude\x07",
        b"\x1b]7337;agent=claude;event=dancing\x07",
        b"\x1b]7337;agent=;event=working\x07",
        b"\x1b]7337agent=claude;event=working\x07",
        b"\x1b]73370;agent=claude;event=working\x07",
        b"\x1b]7337;agent=claude;event=working",
        b"\x1b]7337;agent=claude;event=working\x18\x07",
        b"\x1b]7337;agent=claude;event=working\x1bX",
        b"7337;agent=claude;event=working\x07",
        b"\x1b]7337;agent=claude;event=working;\xff\x07",
    ] {
        let mut scanner = AgentActivityScanner::default();
        scanner.observe(bytes);
        assert_eq!(scanner.state, None, "{bytes:?}");
    }
}

#[test]
fn an_overlong_report_is_dropped_and_does_not_poison_the_next() {
    let mut scanner = AgentActivityScanner::default();
    let mut long = b"\x1b]7337;agent=claude;event=working;title64=".to_vec();
    long.extend(vec![b'A'; AgentActivityScanner::MAX_PAYLOAD + 1]);
    long.push(0x07);
    scanner.observe(&long);
    assert_eq!(scanner.state, None);
    assert!(scanner.payload.is_empty(), "nothing is kept for a dropped report");
    scanner.observe(&report("awaitingInput"));
    assert_eq!(scanner.state, Some(AgentState::AwaitingInput));
}

#[test]
fn a_new_sequence_inside_an_unfinished_one_starts_over() {
    let mut scanner = AgentActivityScanner::default();
    scanner.observe(b"\x1b]7337;agent=claude;event=fin");
    scanner.observe(&report("working"));
    assert_eq!(scanner.state, Some(AgentState::Working));
}

#[test]
fn only_the_bound_client_may_ask_a_relay_to_restart_the_server() {
    let client = [7; 16];
    let request = |id: [u8; 16], body: &[u8]| [&id[..], body].concat();
    let body = br#"{"action":"whenIdle"}"#;
    assert!(valid_relay_request(RESTART_SERVER, &request(client, body), &client));
    assert!(!valid_relay_request(RESTART_SERVER, &request([8; 16], body), &client));
    assert!(!valid_relay_request(RESTART_SERVER, &request([0; 16], body), &[0; 16]));
    assert!(!valid_relay_request(RESTART_SERVER, &client, &client), "no body");
    assert!(!valid_relay_request(RESTART_SERVER, &[], &client));
    assert!(!valid_relay_request(RESTART_SERVER, body, &client), "no id");
}

fn restart_server_request(
    server: &mut Server,
    socket: &mut UnixStream,
    action: &str,
) -> io::Result<serde_json::Value> {
    send(
        socket,
        RESTART_SERVER,
        &[&[0u8; 16][..], format!(r#"{{"action":"{action}"}}"#).as_bytes()].concat(),
    )?;
    server.step(100)?;
    server.step(100)?;
    let (kind, payload) = receive(socket)?;
    assert_eq!(kind, RESTART_STATUS, "{}", String::from_utf8_lossy(&payload));
    Ok(serde_json::from_slice(&payload)?)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_waiting_restart_is_committed_only_after_the_agents_have_stayed_idle() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(5)))?;
    let status = restart_server_request(&mut server, &mut socket, "status")?;
    assert_eq!(status["state"], "none");
    assert_eq!(status["busy"], 0);
    assert_eq!(status["ownerPid"], std::process::id());
    assert!(status.get("error").is_none());

    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(5)))?;
    let status = restart_server_request(&mut server, &mut socket, "whenIdle")?;
    assert_eq!(status["state"], "waiting", "the request only records the intent");
    assert!(!server.restart_due());
    let asked = Instant::now();
    while !server.restart_due() {
        server.step(50)?;
        assert!(asked.elapsed() < Duration::from_secs(5), "never became due");
    }
    assert!(asked.elapsed() >= Duration::from_millis(900), "{:?}", asked.elapsed());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_due_restart_cannot_be_cancelled_and_repeats_change_nothing() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(5)))?;
    let status = restart_server_request(&mut server, &mut socket, "now")?;
    assert_eq!(status["state"], "restarting");
    assert!(server.restart_due());
    for action in ["cancel", "whenIdle", "status"] {
        let mut socket = UnixStream::connect(&path)?;
        socket.set_read_timeout(Some(Duration::from_secs(5)))?;
        let status = restart_server_request(&mut server, &mut socket, action)?;
        assert_eq!(status["state"], "restarting", "{action}");
        assert!(server.restart_due());
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_restart_that_cannot_save_is_withdrawn_before_any_shell_stops() -> io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    let directory = TestDirectory::new()?;
    let state = directory.0.join("state");
    std::fs::DirBuilder::new().mode(0o700).create(&state)?;
    let mut server = Server::bind(&directory.0.join("s"), |_| Ok(()), Shell::for_test())?
        .with_restore_store(state.join("restore.json"));
    server.restore.as_mut().expect("a restore store").dirty = true;
    server.restart = RestartPhase::Restarting;
    std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o500))?;
    let saved = server.prepare_restart();
    std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700))?;
    assert!(saved.is_err());
    assert!(!server.restart_due(), "the restart is withdrawn, not retried every pass");
    let status = server.restart_status();
    assert_eq!(status["state"], "none");
    assert!(
        status["error"].as_str().is_some_and(|error| error.ends_with('.')),
        "the client is told why: {status}"
    );
    // Asking again clears the old reason.
    let path = directory.0.join("s");
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(5)))?;
    let status = restart_server_request(&mut server, &mut socket, "whenIdle")?;
    assert!(status.get("error").is_none(), "{status}");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_request_for_another_owner_is_answered_without_acting() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let ask = |server: &mut Server, owner: u32, action: &str| -> io::Result<serde_json::Value> {
        let mut socket = UnixStream::connect(&path)?;
        socket.set_read_timeout(Some(Duration::from_secs(5)))?;
        let body = format!(r#"{{"action":"{action}","ownerPid":{owner}}}"#);
        send(&mut socket, RESTART_SERVER, &[&[0u8; 16][..], body.as_bytes()].concat())?;
        server.step(100)?;
        server.step(100)?;
        let (kind, payload) = receive(&mut socket)?;
        assert_eq!(kind, RESTART_STATUS, "{}", String::from_utf8_lossy(&payload));
        Ok(serde_json::from_slice(&payload)?)
    };
    let other = std::process::id() + 1;
    let status = ask(&mut server, other, "now")?;
    assert_eq!(status["state"], "none");
    assert_eq!(status["error"], "The local server already restarted.");
    assert!(!server.restart_due());

    let status = ask(&mut server, std::process::id(), "now")?;
    assert_eq!(status["state"], "restarting");
    assert!(status.get("error").is_none());
    assert!(server.restart_due());
    Ok(())
}

#[test]
fn a_ready_report_never_ends_a_busy_state() {
    for busy in ["working", "awaitingInput"] {
        let mut scanner = AgentActivityScanner::default();
        scanner.observe(&report(busy));
        scanner.observe(&report("ready"));
        assert!(scanner.is_busy(), "{busy} then ready");
    }
    let mut scanner = AgentActivityScanner::default();
    scanner.observe(&report("ready"));
    assert_eq!(scanner.state, Some(AgentState::Ready), "ready alone is idle");
    scanner.observe(&report("working"));
    scanner.observe(&report("finished"));
    assert!(!scanner.is_busy());
    scanner.observe(&report("ready"));
    assert_eq!(scanner.state, Some(AgentState::Ready), "after a finished turn it is idle");
    scanner.observe(&report("working"));
    scanner.observe(&report("exited"));
    assert!(!scanner.is_busy());
}

#[test]
fn a_report_numbered_no_higher_than_the_last_is_ignored() {
    let numbered = |event: &str, sequence: u64| {
        format!("\x1b]7337;agent=claude;event={event};seq={sequence}\x07").into_bytes()
    };
    let mut scanner = AgentActivityScanner::default();
    scanner.observe(&numbered("working", 5));
    scanner.observe(&numbered("finished", 3));
    assert!(scanner.is_busy(), "an older report arriving late");
    scanner.observe(&numbered("finished", 5));
    assert!(scanner.is_busy(), "the same report again");
    scanner.observe(&numbered("finished", 6));
    assert!(!scanner.is_busy());
    // A report without a number is applied as it arrives, and a malformed number is not one.
    scanner.observe(&report("working"));
    assert!(scanner.is_busy());
    scanner.observe(b"\x1b]7337;agent=claude;event=finished;seq=007\x07");
    assert!(!scanner.is_busy());
}

/// Lists are compared by session, so the order the owner sends them in is not part of the shape.
fn by_session(mut status: serde_json::Value) -> serde_json::Value {
    for key in ["agents", "resumes"] {
        if let Some(entries) = status[key].as_array_mut() {
            entries.sort_by_key(|entry| entry["session"].as_str().map(str::to_owned));
        }
    }
    status
}

fn fixture_id(first: u8) -> Identifier {
    [
        first, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee,
        0xff,
    ]
}

#[test]
fn the_status_reply_matches_the_sample_the_app_decodes() -> io::Result<()> {
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("../tests/fixtures/restart-status.json"))?;
    let agents = vec![
        AgentEntry {
            session: fixture_id(0x00),
            awaiting_input: false,
            for_seconds: 240,
            quiet_seconds: 3,
            resumable: true,
        },
        AgentEntry {
            session: fixture_id(0x11),
            awaiting_input: true,
            for_seconds: 720,
            quiet_seconds: 700,
            resumable: false,
        },
    ];
    let resumes = vec![
        (fixture_id(0x22), ResumeState::Waiting),
        (fixture_id(0x33), ResumeState::Resuming),
        (fixture_id(0x44), ResumeState::WaitingForNetwork),
        (fixture_id(0x55), ResumeState::Back),
        (
            fixture_id(0x66),
            ResumeState::Failed(ResumeFailure::FolderMissing),
        ),
        (fixture_id(0x77), ResumeState::Back),
    ];
    let lost = BTreeSet::from(["permissionMode".to_owned()]);
    // One that is not back yet has lost nothing so far.
    let not_kept = BTreeMap::from([(fixture_id(0x33), &lost), (fixture_id(0x77), &lost)]);
    let status = status_reply("none", 4242, None, agents, resumes, &not_kept);
    assert_eq!(by_session(status), by_session(fixture));
    Ok(())
}

#[test]
fn a_status_with_thousands_of_sessions_stays_within_a_frame() -> io::Result<()> {
    let id = |number: u32| {
        let mut id = [0xff; 16];
        id[..4].copy_from_slice(&number.to_be_bytes());
        id
    };
    let agents = (0..2000)
        .map(|number| AgentEntry {
            session: id(number),
            awaiting_input: true,
            for_seconds: u64::MAX - u64::from(number),
            quiet_seconds: u64::MAX,
            resumable: false,
        })
        .collect();
    let resumes = (0..2000)
        .map(|number| {
            let state = if number >= 1900 {
                ResumeState::Failed(ResumeFailure::NoShellIntegration)
            } else {
                ResumeState::WaitingForNetwork
            };
            (id(number), state)
        })
        .collect();
    let error = "The restart was cancelled because the terminal sessions could not be saved.";
    let status = status_reply("restarting", u32::MAX, Some(error), agents, resumes, &BTreeMap::new());
    let length = serde_json::to_vec(&status)?.len();
    assert!(length < MAX_FRAME, "{length}");
    for key in ["busy", "agentsTotal", "resumesTotal"] {
        assert_eq!(status[key], 2000, "{key}");
    }
    let listed = |key: &str| status[key].as_array().map_or(0, Vec::len);
    assert_eq!(
        (listed("agents"), listed("resumes")),
        (MAX_STATUS_ENTRIES, MAX_STATUS_ENTRIES)
    );
    let failed = status["resumes"].as_array().map_or(0, |entries| {
        entries
            .iter()
            .filter(|entry| entry["state"] == "failed")
            .count()
    });
    assert_eq!(failed, 100, "a cut list keeps every failure that fits");
    Ok(())
}

#[test]
fn a_full_status_of_agents_that_all_lost_something_stays_within_a_frame() -> io::Result<()> {
    let id = |number: u32| {
        let mut id = [0xff; 16];
        id[..4].copy_from_slice(&number.to_be_bytes());
        id
    };
    let agents = (0..2000)
        .map(|number| AgentEntry {
            session: id(number),
            awaiting_input: true,
            for_seconds: u64::MAX,
            quiet_seconds: u64::MAX,
            resumable: false,
        })
        .collect();
    let resumes = (0..2000).map(|number| (id(number), ResumeState::Back)).collect();
    let lost = ["launchOptions", "permissionMode", "pluginMissing"].map(str::to_owned).into();
    let not_kept = (1500..2000).map(|number| (id(number), &lost)).collect();
    let error = "The restart was cancelled because the terminal sessions could not be saved.";
    let status = status_reply("restarting", u32::MAX, Some(error), agents, resumes, &not_kept);
    let length = serde_json::to_vec(&status)?.len();
    assert!(length < MAX_FRAME, "{length}");
    let listed = status["resumes"].as_array().map_or(0, |entries| {
        entries.iter().filter(|entry| entry["notKept"].as_array().is_some_and(|codes| codes.len() == 3)).count()
    });
    assert_eq!(listed, MAX_STATUS_ENTRIES, "what was lost is listed before what was not");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn the_activity_clock_restarts_only_when_the_activity_changes() {
    let mut scanner = AgentActivityScanner::default();
    assert!(scanner.observe(&report("working")));
    let since = scanner.since;
    assert!(since.is_some());
    std::thread::sleep(Duration::from_millis(5));
    scanner.observe(&report("working"));
    scanner.observe(&report("ready"));
    assert_eq!(scanner.since, since);
    scanner.observe(&report("awaitingInput"));
    assert!(scanner.since > since);
    assert!(!scanner.observe(b"plain output"));
    assert!(
        !scanner.observe(&report("exited")),
        "an agent leaving is not one that came back"
    );
}

/// A server with one shell that is being stopped. It stands for one the kernel never finishes.
fn with_a_stuck_shell(
    directory: &TestDirectory,
    grace: Duration,
) -> io::Result<(Server, libc::pid_t)> {
    let path = directory.0.join("s");
    let ready = directory.0.join("ready");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    let script = format!("trap '' HUP; : > '{}'; while :; do sleep 0.1; done", ready.display());
    let settings = serde_json::json!({ "shell": "/bin/sh", "arguments": ["-c", script] });
    let mut request = [[22; 16], [23; 16]].concat();
    request.extend(serde_json::to_vec(&settings)?);
    send(&mut socket, LAUNCH, &request)?;
    let deadline = Instant::now() + Duration::from_secs(10);
    while !ready.exists() {
        assert!(Instant::now() < deadline, "the shell did not start");
        server.step(20)?;
    }
    let (_, session) = server.sessions.drain().next().ok_or(io::ErrorKind::NotFound)?;
    let mut shell = session.pty.begin_stop_with_grace(grace);
    shell.never_reaped = true;
    let pid = libc::pid_t::try_from(shell.id()).map_err(io::Error::other)?;
    server.stopping_shells.push(shell);
    Ok((server, pid))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_server_leaves_without_a_killed_shell_that_stays() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    // Longer than it waits after a kill, so that leaving before the kill would show.
    let grace = KILLED_SHELL_LIMIT + Duration::from_millis(500);
    let (server, pid) = with_a_stuck_shell(&directory, grace)?;
    // SAFETY: it only asks whether the process is there.
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "the hangup ended it");
    let began = Instant::now();
    drop(server);
    let took = began.elapsed();
    assert!(took >= KILLED_SHELL_LIMIT + Duration::from_secs(1), "it left after {took:?}");
    assert!(took < grace + KILLED_SHELL_LIMIT * 3, "it left after {took:?}");
    let mut status = 0;
    // SAFETY: the shell is a child of this process, and nothing else waits for it.
    assert_eq!(unsafe { libc::waitpid(pid, &raw mut status, libc::WNOHANG) }, pid);
    assert!(libc::WIFSIGNALED(status) && libc::WTERMSIG(status) == libc::SIGKILL);
    Ok(())
}

/// A session that was closed holds a place, and keeps its owner from being empty, until its shell
/// is gone.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_killed_shell_that_stays_does_not_hold_its_place() -> io::Result<()> {
    for whole_session in [false, true] {
        let directory = TestDirectory::new()?;
        let (mut server, pid) = with_a_stuck_shell(&directory, Duration::from_millis(200))?;
        let deadline = Instant::now() + Duration::from_secs(10);
        if whole_session {
            // How a restart waits for the shells.
            let mut shell = server.stopping_shells.pop().ok_or(io::ErrorKind::NotFound)?;
            shell.whole_session = true;
            while !shell.advance(&SessionTable::scan()) {
                assert!(Instant::now() < deadline, "the restart still waits for the shell");
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        while !server.stopping_shells.is_empty() {
            assert!(Instant::now() < deadline, "it still waits for the shell");
            server.step(20)?;
        }
        let mut status = 0;
        // SAFETY: the shell is a child of this process, and nothing else waits for it.
        assert_eq!(unsafe { libc::waitpid(pid, &raw mut status, libc::WNOHANG) }, pid);
        assert!(libc::WIFSIGNALED(status) && libc::WTERMSIG(status) == libc::SIGKILL);
    }
    Ok(())
}

/// The same when the shell had left already, which a signal cannot reach.
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_server_leaves_without_a_shell_that_is_on_its_way_out() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let (server, pid) = with_a_stuck_shell(&directory, Duration::from_secs(1))?;
    // SAFETY: the shell is a child of this process.
    assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
    let began = Instant::now();
    drop(server);
    assert!(began.elapsed() < Duration::from_secs(5), "it left after {:?}", began.elapsed());
    let mut status = 0;
    // SAFETY: as above.
    assert_eq!(unsafe { libc::waitpid(pid, &raw mut status, libc::WNOHANG) }, pid);
    Ok(())
}
