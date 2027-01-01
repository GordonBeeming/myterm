use super::*;
use std::fs;
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::{
    atomic::{AtomicBool, AtomicU32, Ordering},
    Arc,
};
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub(crate) struct TestDirectory(pub(crate) PathBuf);

impl TestDirectory {
    pub(crate) fn new() -> io::Result<Self> {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let path = PathBuf::from(format!(
            "/tmp/myterm-local-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::DirBuilder::new().mode(0o700).create(&path)?;
        Ok(Self(path))
    }
}

impl Drop for TestDirectory {
    fn drop(&mut self) {
        // What owners started here type resumes from is outside it, and named for their sockets.
        for name in fs::read_dir(&self.0).into_iter().flatten().flatten().map(|entry| entry.file_name()) {
            let name = name.to_string_lossy();
            let Some(owner) = [".o.", ".r."].iter().find_map(|kind| name.strip_prefix(kind)) else {
                continue;
            };
            let owner = owner.split('.').next().unwrap_or_default();
            let launchers = crate::restore::launcher_directory(&self.0.join(format!(".o.{owner}")));
            match fs::remove_dir_all(&launchers) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => {
                    eprintln!("Could not clean up {}: {error}", launchers.display());
                }
                _ => {}
            }
        }
        if let Err(error) = fs::remove_dir_all(&self.0) {
            eprintln!("Could not clean up test directory: {error}");
        }
    }
}

struct TestServer {
    path: PathBuf,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<io::Result<()>>>,
    _directory: TestDirectory,
}

impl TestServer {
    fn new() -> io::Result<Self> {
        Self::with_authentication(|_| Ok(()))
    }

    fn with_authentication(
        authenticate: impl Fn(&UnixStream) -> io::Result<()> + Send + 'static,
    ) -> io::Result<Self> {
        let directory = TestDirectory::new()?;
        let path = directory.0.join("s");
        let mut server = Server::bind(&path, authenticate, Shell::for_test())?;
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = Arc::clone(&stop);
        let worker = thread::spawn(move || {
            while !stopping.load(Ordering::Acquire) {
                server.step(100)?;
            }
            Ok(())
        });
        Ok(Self {
            path,
            stop,
            worker: Some(worker),
            _directory: directory,
        })
    }

    fn connect(&self) -> io::Result<UnixStream> {
        let client = UnixStream::connect(&self.path)?;
        client.set_read_timeout(Some(Duration::from_secs(5)))?;
        Ok(client)
    }
}

impl Drop for TestServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(worker) = self.worker.take() {
            if let Err(error) = worker.join().unwrap() {
                panic!("Terminal server failed: {error}");
            }
        }
    }
}

pub(crate) fn send(socket: &mut UnixStream, kind: u8, payload: &[u8]) -> io::Result<()> {
    socket.write_all(&[kind])?;
    socket.write_all(&(payload.len() as u32).to_be_bytes())?;
    socket.write_all(payload)
}

pub(crate) fn receive(socket: &mut UnixStream) -> io::Result<(u8, Vec<u8>)> {
    let mut header = [0; 5];
    socket.read_exact(&mut header)?;
    let size = u32::from_be_bytes(header[1..].try_into().unwrap());
    assert!(size <= 65_536);
    let mut payload = vec![0; size as usize];
    socket.read_exact(&mut payload)?;
    Ok((header[0], payload))
}

fn receive_output(socket: &mut UnixStream, expected: &str) -> io::Result<()> {
    let mut output = Vec::new();
    while !String::from_utf8_lossy(&output).contains(expected) {
        let (kind, bytes) = receive(socket)?;
        if kind == 0x88 {
            continue;
        }
        assert_eq!(kind, 0x82, "{}", String::from_utf8_lossy(&bytes));
        output.extend(bytes);
        assert!(output.len() < 65_536);
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn starts_a_real_shell_and_receives_output_over_the_socket() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    send(&mut client, 1, &[42; 16])?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);
    assert_eq!(identity.len(), 8);
    assert_eq!(&identity[..4], &std::process::id().to_be_bytes());
    let shell_pid = u32::from_be_bytes(identity[4..].try_into().unwrap());
    send(&mut client, 3, b"printf 'actual-pid=%s\\n' \"$$\"\n")?;
    receive_output(&mut client, &format!("actual-pid={shell_pid}"))?;
    send(&mut client, 3, b"exit\n")?;
    loop {
        let (kind, payload) = receive(&mut client)?;
        if kind == 0x83 {
            assert!(String::from_utf8_lossy(&payload).contains("exit status: 0"));
            break;
        }
        assert_eq!(kind, 0x82);
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn reattaches_to_the_same_shell_after_a_client_disconnects() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut first = server.connect()?;
    let session_id = [13; 16];
    send(&mut first, 1, &session_id)?;
    let (kind, identity) = receive(&mut first)?;
    assert_eq!(kind, 0x81);
    send(
        &mut first,
        3,
        b"counter=41; printf 'counter=%s\\n' \"$counter\"\n",
    )?;
    receive_output(&mut first, "counter=41\r\n")?;
    drop(first);

    let mut unknown = server.connect()?;
    send(&mut unknown, 2, &[0; 16])?;
    let (kind, payload) = receive(&mut unknown)?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&payload).contains("No live terminal session"));
    drop(unknown);

    let mut duplicate = server.connect()?;
    send(&mut duplicate, 1, &session_id)?;
    let (kind, payload) = receive(&mut duplicate)?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&payload).contains("already running"));
    drop(duplicate);

    let mut next = server.connect()?;
    send(&mut next, 2, &session_id)?;
    assert_eq!(receive(&mut next)?, (0x81, identity.clone()));
    send(&mut next, 4, &[0, 91, 0, 37])?;
    send(
        &mut next,
        3,
        b"read rows cols <<EOF\n$(stty size)\nEOF\nprintf 'counter=%s rows=%s cols=%s pid=%s\\n' \"$((counter+1))\" \"$rows\" \"$cols\" \"$$\"\n",
    )?;
    let shell_pid = u32::from_be_bytes(identity[4..].try_into().unwrap());
    receive_output(
        &mut next,
        &format!("counter=42 rows=37 cols=91 pid={shell_pid}"),
    )?;
    send(&mut next, 3, b"exit\n")?;
    loop {
        let (kind, payload) = receive(&mut next)?;
        if kind == 0x83 {
            assert!(String::from_utf8_lossy(&payload).contains("exit status: 0"));
            break;
        }
        assert_eq!(kind, 0x82);
    }
    drop(next);

    let mut gone = server.connect()?;
    send(&mut gone, 2, &session_id)?;
    let (kind, payload) = receive(&mut gone)?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&payload).contains("No live terminal session"));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_unexpected_same_uid_client_cannot_start_a_shell() -> io::Result<()> {
    let server = TestServer::with_authentication(|socket| {
        crate::authentication::ClientAuthentication::for_team("TESTTEAM01")?.authenticate(socket)
    })?;
    let mut client = server.connect()?;
    match send(&mut client, 1, &[42; 16]) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::BrokenPipe => {}
        Err(error) => return Err(error),
    }
    assert_eq!(
        receive(&mut client)?,
        (0x83, b"Untrusted local terminal client".to_vec())
    );
    assert_eq!(client.read(&mut [0; 1])?, 0);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn reclaims_a_stale_socket_but_preserves_a_live_socket_and_other_files() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let stale = crate::socket::Socket::bind(&path)?;
    // Move the published inode aside during normal cleanup to reproduce the
    // path and ownership record an interrupted daemon leaves behind.
    let orphan = directory.0.join("orphan");
    fs::rename(&path, &orphan)?;
    drop(stale);
    fs::rename(orphan, &path)?;
    let authenticate = |_: &UnixStream| Ok(());

    let server = Server::bind(&path, authenticate, Shell::for_test())?;
    let duplicate = Server::bind(&path, authenticate, Shell::for_test());
    assert!(duplicate.is_err());
    UnixStream::connect(&path)?;
    drop(server);
    assert!(!path.exists());

    fs::write(&path, b"keep")?;
    assert!(Server::bind(&path, authenticate, Shell::for_test()).is_err());
    assert_eq!(fs::read(&path)?, b"keep");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn preserves_an_external_live_listener_even_with_a_full_accept_queue() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let listener = UnixListener::bind(&path)?;
    crate::session::check(unsafe { libc::listen(listener.as_raw_fd(), 1) })?;
    let authenticate = |_: &UnixStream| Ok(());

    let unoccupied_backlog = Server::bind(&path, authenticate, Shell::for_test());
    assert!(matches!(unoccupied_backlog, Err(error) if error.kind() == io::ErrorKind::AddrInUse));

    let queued = UnixStream::connect(&path)?;
    let full_backlog = UnixStream::connect(&path).expect_err("Darwin backlog should be full");
    assert_eq!(full_backlog.kind(), io::ErrorKind::ConnectionRefused);
    let candidate = Server::bind(&path, authenticate, Shell::for_test());
    assert!(matches!(candidate, Err(error) if error.kind() == io::ErrorKind::AddrInUse));

    let accepted = listener.accept()?;
    drop(accepted);
    drop(queued);
    UnixStream::connect(&path)?;
    drop(listener);
    let unrecorded = Server::bind(&path, authenticate, Shell::for_test());
    assert!(matches!(unrecorded, Err(error) if error.kind() == io::ErrorKind::AddrInUse));
    fs::write(directory.0.join("s.lock"), b"incomplete")?;
    let incomplete = Server::bind(&path, authenticate, Shell::for_test());
    assert!(matches!(incomplete, Err(error) if error.kind() == io::ErrorKind::AddrInUse));
    assert!(path.exists());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn opted_in_viewer_can_distinguish_backlog_from_the_end_of_the_shell() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut controller = server.connect()?;
    let mut launch = vec![41; 32];
    launch.extend(br#"{"columns":80,"rows":24,"cellWidth":9,"cellHeight":16}"#);
    send(&mut controller, 11, &launch)?;
    let (identity, sequence, _) = receive_checkpoint(&mut controller)?;
    send(&mut controller, 13, &sequence.to_be_bytes())?;

    let mut old_viewer = server.connect()?;
    send(&mut old_viewer, 20, &[])?;
    let inventory = [&[0][..], &[41; 16]].concat();
    assert_eq!(receive(&mut old_viewer)?, (0x8a, inventory));
    let old_ids = [[41; 16], [42; 16]].concat();
    send(&mut old_viewer, 12, &old_ids)?;
    let (_, sequence, _) = receive_checkpoint(&mut old_viewer)?;
    send(&mut old_viewer, 13, &sequence.to_be_bytes())?;

    let attach = |viewer: &mut UnixStream| -> io::Result<(Vec<u8>, Vec<u8>, u64, Vec<u8>)> {
        send(viewer, 20, &[0; 16])?;
        let inventory = [&[2][..], &[41; 16]].concat();
        assert_eq!(receive(viewer)?, (0x8a, inventory));
        send(viewer, 18, &[[41; 16], [43; 16]].concat())?;
        receive_checkpoint_with_control(viewer)
    };
    let mut viewer = server.connect()?;
    let (_, control, sequence, _) = attach(&mut viewer)?;
    send(&mut viewer, 13, &sequence.to_be_bytes())?;
    send(
        &mut controller,
        3,
        b"/usr/bin/head -c 1048576 /dev/zero; printf 'owner after burst=%s\\n' \"$$\"\n",
    )?;
    let mut drained = 0;
    // Let the stalled sockets fill but read the queued notices before their close deadlines.
    while drained < 600 * 1024 {
        let (kind, bytes) = receive(&mut controller)?;
        assert_eq!(kind, 0x82);
        drained += bytes.len();
    }

    let legacy_end = b"Local terminal output fell behind. Reattach to continue.";
    loop {
        let (kind, bytes) = receive(&mut old_viewer)
            .map_err(|error| io::Error::other(format!("legacy viewer: {error}")))?;
        if kind == 0x83 {
            assert_eq!(bytes, legacy_end);
            break;
        }
        assert_eq!(kind, 0x82);
    }
    let mut last = sequence;
    let mut delivered_burst = false;
    loop {
        let (kind, bytes) = receive(&mut viewer)
            .map_err(|error| io::Error::other(format!("sequenced viewer: {error}")))?;
        if kind == 0x91 {
            assert!(bytes.is_empty());
            break;
        }
        assert_eq!(kind, 0x8a);
        last += 1;
        assert_eq!(&bytes[..8], &last.to_be_bytes());
        let output = &bytes[8..];
        if delivered_burst {
            assert!(output.iter().all(|byte| *byte == 0));
        } else if let Some(start) = output.iter().position(|byte| *byte == 0) {
            assert!(output[start..].iter().all(|byte| *byte == 0));
            delivered_burst = true;
        }
    }
    assert!(delivered_burst);

    let shell_pid = u32::from_be_bytes(identity[4..8].try_into().unwrap());
    let marker = format!("owner after burst={shell_pid}\r\n");
    let mut output = Vec::<u8>::new();
    while !output[output.len().saturating_sub(1024)..]
        .windows(marker.len())
        .any(|window| window == marker.as_bytes())
    {
        let (kind, bytes) = receive(&mut controller)?;
        assert_eq!(kind, 0x82);
        output.extend(bytes);
        assert!(drained + output.len() <= 1_050_000);
    }

    let mut recovered = server.connect()?;
    let (new_identity, new_control, checkpoint, bytes) = attach(&mut recovered)?;
    assert_eq!(new_identity, identity);
    assert_eq!(new_control, control);
    assert!(checkpoint > last);
    let snapshot: serde_json::Value = serde_json::from_slice(&bytes)?;
    assert_eq!(snapshot["sequence"].as_u64(), Some(checkpoint));
    send(&mut recovered, 13, &checkpoint.to_be_bytes())?;
    send(&mut controller, 3, b"exit\n")?;
    loop {
        let (kind, bytes) = receive(&mut recovered)?;
        if kind == 0x83 {
            assert!(bytes.starts_with(b"Terminal shell ended"));
            break;
        }
        assert_eq!(kind, 0x8a);
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn slow_client_receives_large_output_in_order_before_shell_exit() -> io::Result<()> {
    const EXPECTED: usize = 2 * 1024 * 1024;
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    send(&mut client, 1, &[14; 16])?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);
    assert_eq!(&identity[..4], &std::process::id().to_be_bytes());
    send(
        &mut client,
        3,
        b"head -c 2097152 /dev/zero; printf 'flushed=%s\\n' \"$$\"; exit\n",
    )?;
    thread::sleep(Duration::from_millis(250));

    let shell_pid = u32::from_be_bytes(identity[4..].try_into().unwrap());
    let marker = format!("flushed={shell_pid}\r\n");
    let mut output = Vec::new();
    loop {
        let (kind, payload) = receive(&mut client)?;
        if kind == 0x83 {
            assert!(
                String::from_utf8_lossy(&payload).contains("exit status: 0"),
                "{}",
                String::from_utf8_lossy(&payload)
            );
            break;
        }
        assert_eq!(kind, 0x82);
        output.extend(payload);
        assert!(output.len() < EXPECTED + 1024);
    }
    let body = output
        .iter()
        .position(|byte| *byte == 0)
        .expect("missing streamed output");
    assert!(output[body..body + EXPECTED].iter().all(|byte| *byte == 0));
    assert!(output[body + EXPECTED..].starts_with(marker.as_bytes()));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn socket_input_waits_for_the_pty_without_dropping_bytes() -> io::Result<()> {
    const EXPECTED: usize = 512 * 1024;
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    client.set_write_timeout(Some(Duration::from_secs(5)))?;
    send(&mut client, 1, &[15; 16])?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);
    send(
        &mut client,
        3,
        b"stty raw -echo; printf 'input-ready\\r\\n'; sleep 0.5; n=$(head -c 524288 | tr -cd q | wc -c | tr -d ' '); stty sane; printf 'received=%s pid=%s\\n' \"$n\" \"$$\"\n",
    )?;
    receive_output(&mut client, "input-ready\r\n")?;
    let block = vec![b'q'; 65_536];
    for _ in 0..EXPECTED / block.len() {
        send(&mut client, 3, &block)?;
    }
    let shell_pid = u32::from_be_bytes(identity[4..].try_into().unwrap());
    receive_output(&mut client, &format!("received={EXPECTED} pid={shell_pid}"))?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_abrupt_detach_drains_blocked_output_and_preserves_both_processes() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    send(&mut client, 1, &[16; 16])?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);
    assert_eq!(&identity[..4], &std::process::id().to_be_bytes());

    let marker_file = server.path.with_file_name("done");
    let command = format!(
        "kept=43; head -c 2097152 /dev/zero; printf '%s' \"$$\" > {}\n",
        marker_file.display()
    );
    send(&mut client, 3, command.as_bytes())?;
    thread::sleep(Duration::from_millis(250));
    assert!(
        !marker_file.exists(),
        "terminal output should have applied backpressure"
    );
    drop(client);

    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let shell_pid = u32::from_be_bytes(identity[4..].try_into().unwrap());
    loop {
        match fs::read_to_string(&marker_file) {
            Ok(marker) if marker == shell_pid.to_string() => break,
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        assert!(
            std::time::Instant::now() < deadline,
            "detached PTY did not drain"
        );
        thread::sleep(Duration::from_millis(20));
    }

    let mut reattached = server.connect()?;
    send(&mut reattached, 2, &[16; 16])?;
    assert_eq!(receive(&mut reattached)?, (0x81, identity));
    send(
        &mut reattached,
        3,
        b"printf 'same=%s pid=%s\\n' \"$kept\" \"$$\"\n",
    )?;
    receive_output(&mut reattached, &format!("same=43 pid={shell_pid}"))?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn shutting_down_the_server_reaps_its_owned_shell() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    send(&mut client, 1, &[17; 16])?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);
    let shell_pid = libc::pid_t::from_be_bytes(identity[4..].try_into().unwrap());
    send(
        &mut client,
        3,
        b"printf 'shell=%s\\n' \"$$\"; exec /bin/sleep 30\n",
    )?;
    receive_output(&mut client, &format!("shell={shell_pid}"))?;
    drop(server);
    assert_eq!(unsafe { libc::kill(shell_pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_abrupt_detach_is_seen_while_terminal_input_is_backpressured() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    client.set_write_timeout(Some(Duration::from_millis(250)))?;
    let id = [18; 16];
    send(&mut client, 1, &id)?;
    let (kind, identity) = receive(&mut client)?;
    assert_eq!(kind, 0x81);

    send(
        &mut client,
        3,
        b"stty raw -echo; printf 'paste-paused\\r\\n'; sleep 5\n",
    )?;
    receive_output(&mut client, "paste-paused\r\n")?;
    let block = vec![b'q'; 65_536];
    let blocked = (0..16).try_for_each(|_| send(&mut client, 3, &block));
    let error = blocked.expect_err("the stalled PTY should backpressure the socket");
    assert!(matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
    ));
    drop(client);

    let mut reattached = server.connect()?;
    reattached.set_read_timeout(Some(Duration::from_secs(1)))?;
    send(&mut reattached, 2, &id)?;
    let (kind, payload) = receive(&mut reattached)?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&payload));
    assert_eq!(payload, identity);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn independent_configured_ptys_reattach_and_stop_without_affecting_each_other() -> io::Result<()> {
    let server = TestServer::new()?;
    let directory = TestDirectory::new()?;
    let mut alpha = server.connect()?;
    let mut beta = server.connect()?;
    let alpha_id = [[31; 16], [32; 16]].concat();
    let beta_id = [[33; 16], [32; 16]].concat();
    let mut launch = alpha_id.clone();
    launch.extend(
        format!(
            r#"{{"shell":"/bin/sh","arguments":["-i"],"cwd":"{}","columns":90,"rows":36,"environment":{{"MYTERM_TEST_PROFILE":"expected-profile","MYTERM_STARTUP_PARENT_PID":"123"}}}}"#,
            directory.0.display()
        )
        .as_bytes(),
    );
    send(&mut alpha, 5, &launch)?;
    assert_eq!(receive(&mut alpha)?.0, 0x81);
    assert_eq!(receive(&mut alpha)?.0, 0x84);
    send(&mut beta, 5, &beta_id)?;
    let (kind, beta_identity) = receive(&mut beta)?;
    assert_eq!(kind, 0x81);
    assert_eq!(receive(&mut beta)?.0, 0x84);

    send(&mut beta, 4, &[0, 120, 0, 50])?;
    send(
        &mut beta,
        3,
        b"counter=40; printf 'beta geometry=%s\\n' \"$(stty size)\"\n",
    )?;
    receive_output(&mut beta, "beta geometry=50 120\r\n")?;
    send(
        &mut alpha,
        3,
        b"printf 'profile=%s cwd=%s size=%s counter=%s\\n' \"$MYTERM_TEST_PROFILE\" \"$PWD\" \"$(stty size)\" \"$counter\"\n",
    )?;
    let canonical_directory = directory.0.canonicalize()?;
    // Darwin can report the logical /tmp path or its physical /private/tmp spelling.
    receive_output(
        &mut alpha,
        &format!(
            "{} size=36 90 counter=\r\n",
            canonical_directory.file_name().unwrap().to_string_lossy()
        ),
    )?;
    send(
        &mut alpha,
        3,
        b"printf 'profile=%s\\n' \"$MYTERM_TEST_PROFILE\"\n",
    )?;
    receive_output(&mut alpha, "profile=expected-profile\r\n")?;

    send(&mut beta, 10, &[])?;
    receive_frame(&mut beta, 0x83)?;
    let mut reattached = server.connect()?;
    send(&mut reattached, 6, &beta_id)?;
    assert_eq!(receive(&mut reattached)?, (0x81, beta_identity));
    assert_eq!(receive(&mut reattached)?.0, 0x84);
    send(
        &mut reattached,
        3,
        b"printf 'reattached counter=%s\\n' \"$((counter+2))\"\n",
    )?;
    receive_output(&mut reattached, "reattached counter=42\r\n")?;

    send(&mut alpha, 9, &[])?;
    let payload = receive_frame(&mut alpha, 0x83)?;
    assert!(String::from_utf8_lossy(&payload).contains("stopped"));
    let mut stale = server.connect()?;
    send(&mut stale, 6, &alpha_id)?;
    assert_eq!(
        receive(&mut stale)?,
        (
            0x83,
            b"No live terminal session matches this identifier".to_vec()
        ),
    );
    let mut retry = server.connect()?;
    send(&mut retry, 5, &launch)?;
    assert_eq!(
        receive(&mut retry)?,
        (
            0x83,
            b"This terminal session identifier has already ended".to_vec()
        ),
    );
    send(
        &mut reattached,
        3,
        b"printf 'beta still live: %s\\n' \"$(stty size)\"\n",
    )?;
    receive_output(&mut reattached, "beta still live: 50 120\r\n")?;
    Ok(())
}

fn receive_frame(socket: &mut UnixStream, expected: u8) -> io::Result<Vec<u8>> {
    let mut ignored_output = 0;
    while ignored_output < 65_536 {
        let (kind, payload) = receive(socket)?;
        if kind == expected {
            return Ok(payload);
        }
        assert_eq!(
            kind,
            0x82,
            "Unexpected frame {kind:#x} before {expected:#x}: {:?}",
            String::from_utf8_lossy(&payload)
        );
        ignored_output += payload.len();
    }
    Err(io::Error::other(format!(
        "Expected frame {expected:#x} did not arrive"
    )))
}

fn control(owner: [u8; 16], revision: u64, connected: bool) -> Vec<u8> {
    [&owner[..], &revision.to_be_bytes(), &[u8::from(connected)]].concat()
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn viewer_requires_explicit_current_revision_to_control_and_resize() -> io::Result<()> {
    let server = TestServer::new()?;
    let session = [35; 16];
    let alice = [36; 16];
    let bob = [37; 16];
    let mut owner = server.connect()?;
    send(&mut owner, 5, &[session, alice].concat())?;
    let (kind, identity) = receive(&mut owner)?;
    assert_eq!(kind, 0x81);
    let first = control(alice, 1, true);
    assert_eq!(receive(&mut owner)?, (0x84, first.clone()));

    let mut viewer = server.connect()?;
    send(&mut viewer, 6, &[session, bob].concat())?;
    assert_eq!(receive(&mut viewer)?, (0x81, identity.clone()));
    assert_eq!(receive_frame(&mut viewer, 0x84)?, first);

    for (kind, payload) in [(3, &b"counter=wrong\n"[..]), (4, &[0, 92, 0, 35]), (9, &[])] {
        send(&mut viewer, kind, payload)?;
        assert_eq!(receive_frame(&mut viewer, 0x85)?, first);
    }
    send(
        &mut owner,
        3,
        b"printf 'unchanged=%s, geometry=%s\\n' \"$counter\" \"$(stty size)\"\n",
    )?;
    receive_output(&mut viewer, "unchanged=, geometry=24 80\r\n")?;
    drop(owner);
    assert_eq!(receive_frame(&mut viewer, 0x84)?, control(alice, 1, false));

    send(&mut viewer, 7, &control(alice, 0, false)[..24])?;
    assert_eq!(receive_frame(&mut viewer, 0x85)?, control(alice, 1, false));
    send(&mut viewer, 7, &first[..24])?;
    let second = control(bob, 2, true);
    assert_eq!(receive_frame(&mut viewer, 0x84)?, second);

    let mut displaced = server.connect()?;
    send(&mut displaced, 6, &[session, alice].concat())?;
    assert_eq!(receive(&mut displaced)?, (0x81, identity));
    assert_eq!(receive_frame(&mut displaced, 0x84)?, second);
    send(&mut displaced, 3, b"counter=still-wrong\n")?;
    assert_eq!(receive_frame(&mut displaced, 0x85)?, second);
    send(&mut viewer, 4, &[0, 110, 0, 44])?;
    assert_eq!(receive_frame(&mut displaced, 0x88)?, [0, 110, 0, 44]);
    send(
        &mut viewer,
        3,
        b"printf 'new-geometry=%s, counter=%s\\n' \"$(stty size)\" \"$counter\"\n",
    )?;
    receive_output(&mut displaced, "new-geometry=44 110, counter=\r\n")?;
    send(&mut viewer, 8, &second[..24])?;
    let released = control([0; 16], 3, false);
    assert_eq!(receive_frame(&mut displaced, 0x84)?, released);
    assert_eq!(receive_frame(&mut viewer, 0x88)?, [0, 110, 0, 44]);
    assert_eq!(receive_frame(&mut viewer, 0x84)?, released);
    send(&mut displaced, 7, &released[..24])?;
    assert_eq!(
        receive_frame(&mut displaced, 0x84)?,
        control(alice, 4, true)
    );
    Ok(())
}

pub(crate) fn receive_checkpoint(client: &mut UnixStream) -> io::Result<(Vec<u8>, u64, Vec<u8>)> {
    let (identity, _, sequence, checkpoint) = receive_checkpoint_with_control(client)?;
    Ok((identity, sequence, checkpoint))
}

fn receive_checkpoint_with_control(
    client: &mut UnixStream,
) -> io::Result<(Vec<u8>, Vec<u8>, u64, Vec<u8>)> {
    let (kind, identity) = receive(client)?;
    assert_eq!(kind, 0x81, "{}", String::from_utf8_lossy(&identity));
    assert_eq!(identity.len(), 9);
    assert_eq!(identity[8], 1);
    let controls = receive_frame(client, 0x84)?;
    let (kind, begin) = receive(client)?;
    assert_eq!(kind, 0x86);
    assert_eq!(begin.len(), 12);
    let sequence = u64::from_be_bytes(begin[..8].try_into().unwrap());
    let length = u32::from_be_bytes(begin[8..].try_into().unwrap()) as usize;
    assert!((1..=myterm_terminal_state::MAXIMUM_CHECKPOINT_BYTES).contains(&length));
    let mut checkpoint = Vec::with_capacity(length);
    while checkpoint.len() < length {
        let (kind, bytes) = receive(client)?;
        assert_eq!(kind, 0x87);
        assert!(!bytes.is_empty() && bytes.len() <= length - checkpoint.len());
        checkpoint.extend(bytes);
    }
    Ok((identity, controls, sequence, checkpoint))
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn real_pty_checkpoint_preserves_the_shell_and_the_server_alone_replies() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut first = server.connect()?;
    let gate = server.path.with_file_name("resume");
    let script = r#"
        /bin/stty raw -echo
        printf 'original\033[?1049h\033[H\033[<u\033[>5u\033[>4;2malternate\033[6'
        while [ ! -e "$1" ]; do /bin/sleep 0.02; done
        printf n
        reply=$(/bin/dd bs=1 count=7 2>/dev/null)
        [ "$reply" = "$(printf '\033[1;10R')" ] || exit 91
        printf '\033[?1049lreply-checked=%s' "$$"
        input=$(/bin/dd bs=1 count=1 2>/dev/null)
        [ "$input" = x ] || exit 92
    "#;
    let ids = [1; 32];
    let mut launch = ids.to_vec();
    let options = serde_json::json!({
        "shell": "/bin/sh", "arguments": ["-c", script, "sh", gate.to_str().unwrap()],
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16, "scrollback": 5000,
    });
    launch.extend(serde_json::to_vec(&options)?);
    send(&mut first, 11, &launch)?;
    let (identity, sequence, _) = receive_checkpoint(&mut first)?;
    send(&mut first, 13, &sequence.to_be_bytes())?;
    receive_output(&mut first, "alternate\u{1b}[6")?;
    drop(first);

    let mut inventory = server.connect()?;
    send(&mut inventory, 20, &[])?;
    let mut expected = vec![0];
    expected.extend_from_slice(&ids[..16]);
    assert_eq!(receive(&mut inventory)?, (0x8a, expected));
    send(&mut inventory, 20, &ids[..16])?;
    assert_eq!(receive(&mut inventory)?, (0x8a, vec![0]));
    drop(inventory);

    let mut old_client = server.connect()?;
    send(&mut old_client, 6, &ids)?;
    assert_eq!(
        receive(&mut old_client)?.0,
        0x83,
        "Raw attach must not bypass server query authority"
    );

    let mut probe = server.connect()?;
    send(&mut probe, 15, &ids)?;
    assert_eq!(
        receive(&mut probe)?.0,
        0x84,
        "Metadata lookup must work without importing state"
    );

    let mut fresh = server.connect()?;
    send(&mut fresh, 12, &ids)?;
    let (reattached, sequence, checkpoint) = receive_checkpoint(&mut fresh)?;
    assert_eq!(reattached, identity);
    let value: serde_json::Value = serde_json::from_slice(&checkpoint)?;
    assert_eq!(value["sequence"], sequence);
    assert_eq!(value["state"]["alternateActive"], true);
    assert_eq!(value["state"]["keyboard"][1]["flags"], 5);
    assert_eq!(value["pending"], serde_json::json!([27, 91, 54]));

    // The shell finishes its query before the new client acknowledges import.
    fs::write(gate, [])?;
    let mut live = Vec::new();
    let shell_pid = u32::from_be_bytes(identity[4..8].try_into().unwrap());
    let marker = format!("reply-checked={shell_pid}");
    while !String::from_utf8_lossy(&live).contains(&marker) {
        let (kind, bytes) = receive(&mut fresh)?;
        assert_eq!(kind, 0x82);
        live.extend(bytes);
        assert!(live.len() < 8192);
    }
    assert!(live.starts_with(b"n\x1b[?1049l"));
    send(&mut fresh, 13, &sequence.to_be_bytes())?;
    send(&mut fresh, 3, b"x")?;
    let (kind, ended) = receive(&mut fresh)?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&ended).contains("exit status: 0"));

    if let Some(path) = std::env::var_os("MYTERM_PTY_CHECKPOINT_FIXTURE") {
        fs::write(path, checkpoint)?;
    }
    if let Some(path) = std::env::var_os("MYTERM_PTY_OUTPUT_FIXTURE") {
        fs::write(path, live)?;
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn checkpoint_attachment_fences_input_until_import_acknowledgement() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    let mut launch = [3; 32].to_vec();
    launch.extend(br#"{"columns":20,"rows":6,"cellWidth":9,"cellHeight":16}"#);
    send(&mut client, 11, &launch)?;
    receive_checkpoint(&mut client)?;
    send(&mut client, 3, b"echo should-not-appear\n")?;
    loop {
        let (kind, bytes) = receive(&mut client)?;
        if kind == 0x83 {
            assert_eq!(
                bytes,
                b"Apply the terminal checkpoint before sending requests"
            );
            break;
        }
        assert_eq!(kind, 0x82);
        assert!(!String::from_utf8_lossy(&bytes).contains("should-not-appear"));
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn viewer_receives_controller_resize_after_snapshot_while_import_pending() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut owner = server.connect()?;
    let session_id = [4; 16];
    let owner_id = [5; 16];
    let viewer_id = [6; 16];
    let mut launch = [session_id, owner_id].concat();
    launch.extend(br#"{"columns":20,"rows":6,"cellWidth":9,"cellHeight":16}"#);
    send(&mut owner, 11, &launch)?;
    let (_, owner_cut, _) = receive_checkpoint(&mut owner)?;
    send(&mut owner, 13, &owner_cut.to_be_bytes())?;

    let mut viewer = server.connect()?;
    send(&mut viewer, 12, &[session_id, viewer_id].concat())?;
    let (_, viewer_cut, before) = receive_checkpoint(&mut viewer)?;
    let before: serde_json::Value = serde_json::from_slice(&before)?;
    assert_eq!(before["state"]["columns"], 20);

    let geometry = [0, 32, 0, 8, 0, 9, 0, 16];
    send(&mut owner, 4, &geometry)?;
    for connection in [&mut owner, &mut viewer] {
        loop {
            match receive(connection)? {
                (0x88, payload) => {
                    assert_eq!(payload, geometry);
                    break;
                }
                (0x82, _) => {}
                unexpected => panic!("unexpected frame: {unexpected:?}"),
            }
        }
    }
    send(&mut viewer, 13, &viewer_cut.to_be_bytes())?;

    let mut after = server.connect()?;
    send(&mut after, 12, &[session_id, viewer_id].concat())?;
    let (_, after_cut, after) = receive_checkpoint(&mut after)?;
    assert!(after_cut > viewer_cut);
    let after: serde_json::Value = serde_json::from_slice(&after)?;
    assert_eq!(after["state"]["columns"], 32);
    assert_eq!(after["state"]["rows"], 8);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn separate_authenticated_stop_reaches_a_shell_with_backpressured_input() -> io::Result<()> {
    let server = TestServer::new()?;
    let session = [39; 16];
    let owner = [40; 16];
    let mut terminal = server.connect()?;
    terminal.set_write_timeout(Some(Duration::from_millis(250)))?;
    send(&mut terminal, 5, &[session, owner].concat())?;
    let ready = receive(&mut terminal)?;
    assert_eq!(ready.0, 0x81);
    let owner_state = control(owner, 1, true);
    assert_eq!(receive(&mut terminal)?, (0x84, owner_state.clone()));
    send(
        &mut terminal,
        3,
        b"stty raw -echo; printf 'blocked-ready\\r\\n'; sleep 30\n",
    )?;
    receive_output(&mut terminal, "blocked-ready\r\n")?;
    let block = vec![b'x'; 65_536];
    let error = (0..32)
        .try_for_each(|_| send(&mut terminal, 3, &block))
        .expect_err("test must apply input backpressure");
    assert!(matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
    ));

    let mut viewer_stop = server.connect()?;
    send(
        &mut viewer_stop,
        14,
        &[&session[..], &[41; 16], &owner_state[..24]].concat(),
    )?;
    assert_eq!(
        receive(&mut viewer_stop)?,
        (
            0x83,
            b"Terminal control changed. Refresh and try again.".to_vec()
        ),
    );
    let mut stale_stop = server.connect()?;
    send(
        &mut stale_stop,
        14,
        &[&session[..], &owner, &control(owner, 0, true)[..24]].concat(),
    )?;
    assert_eq!(
        receive(&mut stale_stop)?,
        (
            0x83,
            b"Terminal control changed. Refresh and try again.".to_vec()
        ),
    );
    let mut stop = server.connect()?;
    send(
        &mut stop,
        14,
        &[&session[..], &owner, &owner_state[..24]].concat(),
    )?;
    assert_eq!(
        receive(&mut stop)?,
        (0x83, b"Terminal session stopped".to_vec())
    );
    assert_eq!(
        receive_frame(&mut terminal, 0x83)?,
        b"Terminal session stopped"
    );
    let pid = libc::pid_t::from_be_bytes(ready.1[4..].try_into().unwrap());
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while unsafe { libc::kill(pid, 0) } == 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "stopped shell was not reaped"
        );
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn explicit_environment_clears_daemon_variables_and_preserves_terminal_defaults() -> io::Result<()>
{
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    let mut payload = [[42; 16], [43; 16]].concat();
    payload.extend(
        br#"{"shell":"/usr/bin/env","arguments":[],"environment":{"MYTERM_TEST_ENV":"expected","MYTERM_REPORT_KEY":"chosen"}}"#,
    );
    send(&mut client, 5, &payload)?;
    assert_eq!(receive(&mut client)?.0, 0x81);
    assert_eq!(receive(&mut client)?.0, 0x84);
    let mut output = Vec::new();
    loop {
        let (kind, payload) = receive(&mut client)?;
        if kind == 0x83 {
            assert!(String::from_utf8_lossy(&payload).contains("exit status: 0"));
            break;
        }
        assert_eq!(kind, 0x82);
        output.extend(payload);
    }
    let text = String::from_utf8(output).expect("environment output is ASCII");
    let mut lines: Vec<_> = text.lines().collect();
    lines.sort_unstable();
    // The server's own, whatever the client asked for.
    let key = lines.iter().position(|line| line.starts_with("MYTERM_REPORT_KEY="));
    let key = lines.remove(key.expect("the shell has a report key"));
    assert_eq!(key.len(), "MYTERM_REPORT_KEY=".len() + 64);
    assert_eq!(
        lines,
        [
            "MYTERM_TEST_ENV=expected",
            "SHELL=/usr/bin/env",
            "TERM=xterm-256color"
        ]
    );
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn fast_shell_preserves_pty_output_until_the_owner_reads() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let wrote = directory.0.join("wrote");
    let options = serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", "printf 'last output\\n'; : > \"$1\"", "sh", wrote]
    }))?;
    let mut pty = Shell::for_test().start(session::LaunchOptions::parse(&options)?)?;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !wrote.try_exists()? {
        assert!(std::time::Instant::now() < deadline, "shell did not write");
        thread::sleep(Duration::from_millis(5));
    }

    // Give the shell time to exit before the owner consumes any PTY output.
    let before_read = std::time::Instant::now() + Duration::from_millis(200);
    while pty.child.try_wait()?.is_none() && std::time::Instant::now() < before_read {
        thread::sleep(Duration::from_millis(5));
    }
    let mut output = Vec::new();
    let mut bytes = [0; 64];
    loop {
        match pty.master.read(&mut bytes) {
            Ok(0) => break,
            Ok(count) => output.extend_from_slice(&bytes[..count]),
            Err(error) if error.raw_os_error() == Some(libc::EIO) => break,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                assert!(std::time::Instant::now() < deadline, "PTY did not drain");
                thread::sleep(Duration::from_millis(5));
            }
            Err(error) => return Err(error),
        }
    }
    let status = loop {
        if let Some(status) = pty.child.try_wait()? {
            break status;
        }
        assert!(std::time::Instant::now() < deadline, "shell did not exit");
        thread::sleep(Duration::from_millis(5));
    };
    assert!(status.success());
    assert_eq!(output, b"last output\r\n");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_shell_gets_the_file_limit_the_server_started_with() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let reported = directory.0.join("limit");
    let mut current = std::mem::MaybeUninit::<libc::rlimit>::uninit();
    session::check(unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, current.as_mut_ptr()) })?;
    let current = unsafe { current.assume_init() };
    // Lower than this process's own limit, so only the child's setting can produce it.
    let started_with = libc::rlimit { rlim_cur: current.rlim_cur.min(256) - 7, rlim_max: current.rlim_max };
    let options = serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", "ulimit -n > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"", "sh", reported]
    }))?;
    let mut pty = Shell::for_test()
        .with_file_limit(started_with)
        .start(session::LaunchOptions::parse(&options)?)?;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !reported.try_exists()? {
        assert!(std::time::Instant::now() < deadline, "shell did not report its limit");
        thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(fs::read_to_string(&reported)?.trim(), started_with.rlim_cur.to_string());
    let _ = pty.child.wait();
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn resize_burst_preserves_the_controller_when_output_queue_is_full() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut client = server.connect()?;
    client.set_write_timeout(Some(Duration::from_secs(1)))?;
    send(&mut client, 5, &[[45; 16], [46; 16]].concat())?;
    assert_eq!(receive(&mut client)?.0, 0x81);
    assert_eq!(receive(&mut client)?.0, 0x84);
    send(
        &mut client,
        3,
        b"head -c 1048576 /dev/zero; printf 'prompt-after-stream\\n'\n",
    )?;
    thread::sleep(Duration::from_millis(200));

    let mut resizes = Vec::new();
    for columns in 100..500u16 {
        resizes.extend([4, 0, 0, 0, 4]);
        resizes.extend(columns.to_be_bytes());
        resizes.extend([0, 35]);
    }
    client.write_all(&resizes)?;
    send(
        &mut client,
        3,
        b"printf 'final-size=%s\\n' \"$(stty size)\"\n",
    )?;
    let marker = b"final-size=35 499\r\n";
    let mut output = Vec::new();
    let mut last_geometry = Vec::new();
    loop {
        let (kind, payload) = receive(&mut client)?;
        match kind {
            0x88 => last_geometry = payload,
            0x82 => {
                let start = output.len().saturating_sub(marker.len() - 1);
                output.extend(payload);
                assert!(output.len() <= 1024 * 1024 + 4096);
                if output[start..]
                    .windows(marker.len())
                    .any(|window| window == marker)
                {
                    break;
                }
            }
            _ => panic!(
                "Unexpected frame {kind:#x}: {:?}",
                String::from_utf8_lossy(&payload)
            ),
        }
    }
    assert_eq!(last_geometry, [1, 243, 0, 35]);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn unread_query_flood_preserves_the_pty_process_and_server() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut owner = server.connect()?;
    let id = [48; 16];
    let client = [49; 16];
    let mut launch = [id, client].concat();
    let script = r#"
        /bin/stty raw -echo
        /usr/bin/awk 'BEGIN { for (i = 0; i < 90000; i++) printf "\033[c" }'
        printf 'query-flood-finished=%s\n' "$$"
        /bin/sleep 30
    "#;
    let options = serde_json::json!({
        "shell": "/bin/sh", "arguments": ["-c", script],
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16,
    });
    launch.extend(serde_json::to_vec(&options)?);
    send(&mut owner, 11, &launch)?;
    let (identity, sequence, _) = receive_checkpoint(&mut owner)?;
    send(&mut owner, 13, &sequence.to_be_bytes())?;
    let pid = u32::from_be_bytes(identity[4..8].try_into().unwrap());
    let marker = format!("query-flood-finished={pid}\n");
    assert_eq!(
        collect_live_body(&mut owner, marker.as_bytes(), 300_000)?,
        [b"\x1b[c".repeat(90_000), marker.into_bytes()].concat()
    );

    let mut stop = server.connect()?;
    let revision = control(client, 1, true);
    send(&mut stop, 14, &[&id[..], &client, &revision[..24]].concat())?;
    assert_eq!(
        receive(&mut stop)?,
        (0x83, b"Terminal session stopped".to_vec())
    );
    Ok(())
}

fn collect_live_body(socket: &mut UnixStream, marker: &[u8], limit: usize) -> io::Result<Vec<u8>> {
    let mut output = Vec::new();
    loop {
        let (kind, bytes) = receive(socket)?;
        assert_eq!(kind, 0x82, "Unexpected frame {kind:#x}");
        output.extend(bytes);
        assert!(output.len() <= limit);
        if output.ends_with(marker) {
            return Ok(output);
        }
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn checkpoint_controller_throttles_output_during_import_without_stalling_other_sessions(
) -> io::Result<()> {
    let server = TestServer::new()?;
    let mut owner = server.connect()?;
    let id = [50; 16];
    let client = [51; 16];
    let mut launch = [id, client].concat();
    let options = serde_json::json!({
        "shell": "/bin/sh", "arguments": ["-c", "/usr/bin/head -c 1048576 /dev/zero; printf 'owner-saw-every-byte'"],
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16,
    });
    launch.extend(serde_json::to_vec(&options)?);
    send(&mut owner, 11, &launch)?;
    let (_, sequence, _) = receive_checkpoint(&mut owner)?;

    let mut other = server.connect()?;
    send(&mut other, 1, &[52; 16])?;
    assert_eq!(receive(&mut other)?.0, 0x81);
    thread::sleep(Duration::from_millis(250));
    send(&mut other, 3, b"printf 'unrelated-is-responsive\\n'\n")?;
    receive_output(&mut other, "unrelated-is-responsive\r\n")?;

    send(&mut owner, 13, &sequence.to_be_bytes())?;
    let marker = b"owner-saw-every-byte";
    let output = collect_live_body(&mut owner, marker, 1024 * 1024 + marker.len())?;
    assert_eq!(output.len(), 1024 * 1024 + marker.len());
    assert!(output[..1024 * 1024].iter().all(|&byte| byte == 0));
    let (kind, ended) = receive(&mut owner)?;
    assert_eq!(kind, 0x83);
    assert!(String::from_utf8_lossy(&ended).contains("exit status: 0"));
    Ok(())
}

#[test]
fn reply_budget_keeps_complete_replies_and_recovers_after_multipart_overflow() -> io::Result<()> {
    let mut terminal =
        myterm_terminal_state::TerminalState::new(myterm_terminal_state::Geometry {
            columns: 20,
            rows: 6,
            cell_width: 9,
            cell_height: 16,
        })?;
    // DSR replies with four bytes. XTVERSION starts with a two-byte DCS prefix
    // in a separate writer call, which must not escape when the remainder fails.
    let batch = terminal.advance_with_reply_budget(b"\x1b[5n\x1b[>q", 7)?;
    assert!(batch.overflow);
    assert_eq!(batch.bytes, b"\x1b[0n");
    let recovered = terminal.advance_with_reply_budget(b"\x1b[5n", 4)?;
    assert!(
        !recovered.overflow,
        "recovered data {:#x?}",
        recovered.bytes
    );
    assert_eq!(recovered.bytes, b"\x1b[0n");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn out_of_band_stop_remains_available_during_checkpoint_output_backpressure() -> io::Result<()> {
    let server = TestServer::new()?;
    let mut owner = server.connect()?;
    let id = [53; 16];
    let client = [54; 16];
    let mut launch = [id, client].concat();
    let options = serde_json::json!({
        "shell": "/bin/sh", "arguments": ["-c", "exec /bin/cat /dev/zero"],
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16,
    });
    launch.extend(serde_json::to_vec(&options)?);
    send(&mut owner, 11, &launch)?;
    let (identity, _, _) = receive_checkpoint(&mut owner)?;

    // Hold the import acknowledgement and leave live bytes unread.
    thread::sleep(Duration::from_millis(250));
    let mut stop = server.connect()?;
    let revision = control(client, 1, true);
    send(&mut stop, 14, &[&id[..], &client, &revision[..24]].concat())?;
    assert_eq!(
        receive(&mut stop)?,
        (0x83, b"Terminal session stopped".to_vec())
    );
    let pid = libc::pid_t::from_be_bytes(identity[4..8].try_into().unwrap());
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while unsafe { libc::kill(pid, 0) } == 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "stopped shell was not reaped"
        );
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn replacement_preserves_two_live_sessions_and_bounded_checkpoints() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let mut owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut original = HandoffProcess::start("frontend", &path, owner.id())?;
    let job = namespace.0.join("job.sh");
    fs::write(
        &job,
        r#"
        /bin/stty raw -echo
        i=0
        while [ "$i" -lt 30 ]; do
            printf 'history-%02d\r\n' "$i"
            i=$((i + 1))
        done
        printf 'foreground=%s\r\n' "$$"
        while [ ! -e "$1" ]; do /bin/sleep 0.02; done
        printf 'during-01\r\nduring-02\r\nscreen-%s\r\n\033[1;1H\033[6n' "$3"
        # The reply proves the owner processed every preceding byte without a frontend.
        reply=$(/bin/dd bs=1 count=6 2>/dev/null)
        [ "$reply" = "$(printf '\033[1;1R')" ] || exit 91
        : > "$2"
        input=$(/bin/dd bs=1 count=1 2>/dev/null)
        [ "$input" = x ] || exit 92
        printf 'continued-%s=%s\r\n' "$3" "$$"
        "#,
    )?;
    let gate = namespace.0.join("resume");
    let mut terminals = Vec::new();
    for (session, label) in [(41, "alpha"), (42, "beta")] {
        let mut socket = original.connect(&path)?;
        let id = [[session; 16], [51; 16]].concat();
        let mut launch = id.clone();
        launch.extend(serde_json::to_vec(&serde_json::json!({
            "shell": "/bin/sh", "arguments": ["-i"],
            "columns": 60, "rows": 8, "cellWidth": 9, "cellHeight": 16, "scrollback": 16,
            "environment": {"PATH": "/bin:/usr/bin", "PS1": ""},
        }))?);
        send(&mut socket, 11, &launch)?;
        let (identity, controls, sequence, _) = handoff_result(
            receive_checkpoint_with_control(&mut socket),
            "launch checkpoint",
            label,
        )?;
        let shell = u32::from_be_bytes(identity[4..8].try_into().unwrap());
        assert_eq!(identity[..4], original.id().to_be_bytes());
        assert_eq!(socket::peer_pid(&socket)?, original.id());
        assert_eq!(controls, control([51; 16], 1, true));
        send(&mut socket, 13, &sequence.to_be_bytes())?;
        send(&mut socket, 8, &controls[..24])?;
        let released = handoff_result(receive_frame(&mut socket, 0x84), "release", label)?;
        assert_eq!(released, control([0; 16], 2, false));
        send(&mut socket, 7, &released[..24])?;
        assert_eq!(
            handoff_result(receive_frame(&mut socket, 0x84), "take control", label)?,
            control([51; 16], 3, true)
        );

        let ready = namespace.0.join(label);
        let command = format!(
            concat!(
                r#"/bin/sh '{}' '{}' '{}' '{}'; status=$?; printf 'shell=%s status=%s' "$$" "$status""#,
                "\n"
            ),
            job.display(),
            gate.display(),
            ready.display(),
            label
        );
        send(&mut socket, 3, command.as_bytes())?;
        let foreground =
            handoff_result(receive_foreground(&mut socket), "foreground command", label)?;
        assert_ne!(shell, foreground);
        assert_eq!(foreground_group(shell)?, foreground);
        terminals.push((socket, id, shell, foreground, ready, label, sequence));
    }

    original.child.kill()?;
    original.child.wait()?;
    for (socket, ..) in &mut terminals {
        wait_for_handoff_disconnect(socket)?;
    }
    assert!(owner.child.try_wait()?.is_none());
    fs::write(&gate, [])?;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while terminals
        .iter()
        .any(|(_, _, _, _, ready, _, _)| !ready.exists())
    {
        assert!(
            std::time::Instant::now() < deadline,
            "foreground did not receive a reply while detached"
        );
        thread::sleep(Duration::from_millis(10));
    }

    let mut replacement = HandoffProcess::start("frontend", &path, owner.id())?;
    for (mut stale, id, shell, foreground, _, label, previous_sequence) in terminals {
        let mut socket = replacement.connect(&path)?;
        send(&mut socket, 12, &id)?;
        let (identity, controls, sequence, checkpoint) = handoff_result(
            receive_checkpoint_with_control(&mut socket),
            "reattach checkpoint",
            label,
        )?;
        assert_eq!(identity[..4], replacement.id().to_be_bytes());
        assert_eq!(socket::peer_pid(&socket)?, replacement.id());
        assert_eq!(identity[4..8], shell.to_be_bytes());
        assert_eq!(foreground_group(shell)?, foreground);
        assert_eq!(controls, control([51; 16], 3, true));
        assert!(sequence > previous_sequence);
        assert!(checkpoint.len() <= myterm_terminal_state::MAXIMUM_CHECKPOINT_BYTES);
        assert_checkpoint_history(&checkpoint, label)?;

        assert!(
            send(&mut stale, 3, b"y").is_err(),
            "stale frontend still accepts input"
        );
        send(&mut socket, 13, &sequence.to_be_bytes())?;
        send(&mut socket, 3, b"x")?;
        let last = format!("shell={shell} status=0");
        let live = handoff_result(
            collect_live_body(&mut socket, last.as_bytes(), 8192),
            "continued output",
            label,
        )?;
        let expected = format!("continued-{label}={foreground}\r\n{last}");
        assert_eq!(live, expected.as_bytes());
        assert_ne!(foreground_group(shell)?, foreground);
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn graceful_replacement_keeps_partial_terminal_input_on_the_same_shell() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let mut owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut original = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut old = original.connect(&path)?;
    let id = [[43; 16], [51; 16]].concat();
    let mut launch = id.clone();
    launch.extend(serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", "/bin/stty raw -echo; printf 'input-ready'; input=$(/bin/dd bs=1 count=4 2>/dev/null); printf 'combined=%s' \"$input\""],
        "columns": 60, "rows": 8, "cellWidth": 9, "cellHeight": 16, "scrollback": 16,
    }))?);
    send(&mut old, 11, &launch)?;
    let (old_identity, _, sequence, _) = receive_checkpoint_with_control(&mut old)?;
    send(&mut old, 13, &sequence.to_be_bytes())?;
    collect_live_body(&mut old, b"input-ready", 8192)?;

    old.write_all(b"\x03\x00\x00\x00\x02a")?;
    session::check(unsafe { libc::kill(original.id() as libc::pid_t, libc::SIGTERM) })?;
    thread::sleep(Duration::from_millis(350));
    old.write_all(b"b")?;
    assert!(original.child.wait()?.success());
    assert!(owner.child.try_wait()?.is_none());

    let mut replacement = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut current = replacement.connect(&path)?;
    send(&mut current, 12, &id)?;
    let (new_identity, _, sequence, _) = receive_checkpoint_with_control(&mut current)?;
    assert_ne!(&old_identity[..4], &new_identity[..4]);
    assert_eq!(&old_identity[4..8], &new_identity[4..8], "same live shell");
    assert_eq!(socket::peer_pid(&current)?, replacement.id());
    send(&mut current, 13, &sequence.to_be_bytes())?;
    send(&mut current, 3, b"cd")?;
    collect_live_body(&mut current, b"combined=abcd", 8192)?;
    Ok(())
}

fn handoff_result<T>(value: io::Result<T>, operation: &str, terminal: &str) -> io::Result<T> {
    value.map_err(|error| {
        io::Error::new(error.kind(), format!("{operation} for {terminal}: {error}"))
    })
}

fn receive_foreground(socket: &mut UnixStream) -> io::Result<u32> {
    let mut output = Vec::new();
    loop {
        let (kind, bytes) = receive(socket)?;
        assert_eq!(kind, 0x82);
        output.extend(bytes);
        assert!(output.len() < 65_536);
        let text = String::from_utf8_lossy(&output);
        if let Some((_, rest)) = text.split_once("foreground=") {
            if let Some((pid, _)) = rest.split_once("\r\n") {
                return pid.parse().map_err(|error| {
                    io::Error::other(format!("invalid foreground PID {pid:?}: {error}"))
                });
            }
        }
    }
}

fn foreground_group(shell: u32) -> io::Result<u32> {
    let output = std::process::Command::new("/bin/ps")
        .args(["-p", &shell.to_string(), "-o", "tpgid="])
        .output()?;
    assert!(output.status.success(), "shell {shell} no longer exists");
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .map_err(io::Error::other)
}

fn wait_for_handoff_disconnect(socket: &mut UnixStream) -> io::Result<()> {
    let mut drained = 0;
    loop {
        match receive(socket) {
            Ok((_, bytes)) => {
                drained += bytes.len();
                assert!(
                    drained < 65_536,
                    "disconnected frontend still forwards data"
                );
            }
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::UnexpectedEof | io::ErrorKind::ConnectionReset
                ) =>
            {
                return Ok(())
            }
            Err(error) => return Err(error),
        }
    }
}

fn assert_checkpoint_history(checkpoint: &[u8], label: &str) -> io::Result<()> {
    use base64::{engine::general_purpose::STANDARD, Engine};

    let checkpoint: serde_json::Value = serde_json::from_slice(checkpoint)?;
    let normal = &checkpoint["state"]["normal"];
    let lines = normal["lines"]
        .as_array()
        .expect("checkpoint contains the normal screen");
    assert!(
        lines.len() <= 16 + 8,
        "checkpoint exceeded the requested scrollback and viewport"
    );
    let contents = lines
        .iter()
        .map(|line| {
            let packed = STANDARD
                .decode(line["cells"].as_str().expect("encoded cells"))
                .map_err(io::Error::other)?;
            decode_checkpoint_line(&packed)
        })
        .collect::<io::Result<Vec<_>>>()?;
    let position = |marker: &str| {
        let mut matches = contents
            .iter()
            .enumerate()
            .filter(|(_, line)| line.contains(marker));
        let (index, _) = matches
            .next()
            .unwrap_or_else(|| panic!("checkpoint is missing {marker}"));
        assert!(matches.next().is_none(), "checkpoint duplicated {marker}");
        index
    };
    let history = position("history-18");
    let first = position("during-01");
    let second = position("during-02");
    let screen = position(&format!("screen-{label}"));
    let viewport = contents.len() - 8;
    assert!(
        history < viewport,
        "retained text must extend beyond the viewport"
    );
    assert!(
        screen >= viewport,
        "the current screen must contain its last marker"
    );
    assert!(
        !contents.iter().any(|line| line.contains("history-00")),
        "old history was not evicted"
    );
    assert!(history < first && first < second && second < screen);
    assert_eq!(normal["cursor"], serde_json::json!([0, 0]));
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn candidate_authenticates_live_owner_without_replacing_the_active_lease() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("terminal.sock");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut active = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut client = active.connect(&path)?;
    assert!(namespace.0.join(".o.01f06b8e9a7ba6b1").exists());
    let probe_path = namespace.0.join(".p.01f06b8e9a7ba6b1");
    let mut untrusted = UnixStream::connect(probe_path)?;
    untrusted.set_read_timeout(Some(Duration::from_secs(2)))?;
    let mut response = [0];
    match untrusted.read(&mut response) {
        Ok(0) => {}
        Err(error) if error.kind() == io::ErrorKind::ConnectionReset => {}
        other => panic!("unauthenticated preflight did not close without a response: {other:?}"),
    }
    send(&mut client, 1, &[47; 16])?;
    let (ready, identity) = receive(&mut client)?;
    assert_eq!(ready, 0x81);
    assert_eq!(identity[..4], active.id().to_be_bytes());

    let mut candidate = HandoffProcess::start("candidate-probe", &path, owner.id())?;
    assert!(candidate.child.wait()?.success());
    send(&mut client, 3, b"printf 'preflight-preserved-lease\n'\n")?;
    receive_output(&mut client, "preflight-preserved-lease\r\n")
}

fn decode_checkpoint_line(mut packed: &[u8]) -> io::Result<String> {
    const CELL_HEADER: usize = 13;
    let mut line = String::new();
    while !packed.is_empty() {
        let header = packed.first_chunk::<CELL_HEADER>().expect("cell header");
        let repeat = u16::from_be_bytes(header[2..4].try_into().unwrap());
        let size = u32::from_be_bytes(header[9..13].try_into().unwrap()) as usize;
        let text = std::str::from_utf8(&packed[CELL_HEADER..CELL_HEADER + size])
            .map_err(io::Error::other)?;
        for _ in 0..repeat {
            line.push_str(text);
        }
        packed = &packed[CELL_HEADER + size..];
    }
    Ok(line)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn public_and_owner_sockets_reject_untrusted_processes_and_other_instances() -> io::Result<()> {
    let home = TestDirectory::new()?;
    let other = TestDirectory::new()?;
    let path = home.0.join("s");
    let private_name = ".o.043a718774c572bd"; // SHA-256 prefix of the public socket basename.
    let private = home.0.join(private_name);
    let other_public = other.0.join("s");
    let mut owner = HandoffProcess::start("owner", &path, std::process::id())?;

    // The fixture app is an authorized terminal client but cannot get an owner lease.
    let mut direct = owner.connect(&private)?;
    wait_for_handoff_disconnect(&mut direct)?;

    // Even an authenticated frontend from another instance cannot adopt this
    // owner, including when a private endpoint has been redirected to it.
    std::os::unix::fs::symlink(&private, other.0.join(private_name))?;
    let mut foreign = HandoffProcess::start("foreign-frontend", &other_public, owner.id())?;
    assert!(
        foreign.child.wait()?.success(),
        "expected explicit cross-instance rejection"
    );
    assert!(owner.child.try_wait()?.is_none());

    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut valid = frontend.connect(&path)?;
    let id = [41; 16];
    send(&mut valid, 1, &id)?;
    let (ready, identity) = receive(&mut valid)?;
    assert_eq!(ready, 0x81);
    assert_eq!(identity[..4], frontend.id().to_be_bytes());
    let mut probe = owner.connect(&private)?;
    assert_eq!(socket::peer_pid(&probe)?, owner.id());
    wait_for_handoff_disconnect(&mut probe)?;
    let mut denied = HandoffProcess::start("untrusted-app", &path, 0)?;
    assert!(
        denied.child.wait()?.success(),
        "an untrusted process gained public terminal access"
    );
    send(&mut valid, 3, b"printf 'still-running\\n'\n")?;
    receive_output(&mut valid, "still-running\r\n")?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_stalled_reader_is_disconnected_when_its_attachment_is_replaced() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut stalled = frontend.connect(&path)?;
    let session_id = [63; 16];
    send(&mut stalled, 1, &session_id)?;
    assert_eq!(receive(&mut stalled)?.0, 0x81);
    let peer_events = socket::PeerEvents::new(&stalled)?;
    send(
        &mut stalled,
        3,
        b"printf 'started\\n'; /usr/bin/head -c 8388608 /dev/zero\n",
    )?;
    receive_output(&mut stalled, "started\r\n")?;

    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let mut available = 0;
        session::check(unsafe {
            libc::ioctl(stalled.as_raw_fd(), libc::FIONREAD, &mut available)
        })?;
        if available > 0 {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "terminal did not fill the public receive queue"
        );
        thread::sleep(Duration::from_millis(10));
    }
    thread::sleep(Duration::from_millis(100));

    let mut replacement = frontend.connect(&path)?;
    send(&mut replacement, 2, &session_id)?;
    assert_eq!(receive(&mut replacement)?.0, 0x81);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !peer_events.closed()? {
        assert!(
            std::time::Instant::now() < deadline,
            "stalled attachment retained its frontend slot"
        );
        thread::sleep(Duration::from_millis(20));
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn closing_a_client_drains_its_last_terminal_input() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut client = frontend.connect(&path)?;
    let session_id = [61; 16];
    send(&mut client, 1, &session_id)?;
    let identity = receive_frame(&mut client, 0x81)?;
    let marker = namespace.0.join("final-input");
    let staged_marker = namespace.0.join("final-input.tmp");
    let input = format!(
        "printf delivered > '{}' && /bin/mv '{}' '{}'\n",
        staged_marker.display(),
        staged_marker.display(),
        marker.display()
    );
    send(&mut client, 3, input.as_bytes())?;
    drop(client);

    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !marker.exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "closing client discarded its final input"
        );
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(fs::read(marker)?, b"delivered");
    let mut attachment = frontend.connect(&path)?;
    send(&mut attachment, 2, &session_id)?;
    assert_eq!(receive_frame(&mut attachment, 0x81)?, identity);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn only_an_idle_detached_owner_retires() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let mut owner = HandoffProcess::start("idle-retiring-owner", &path, std::process::id())?;
    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut client = frontend.connect(&path)?;
    let launch = [[64; 16], [65; 16]].concat();
    send(&mut client, 5, &launch)?;
    let identity = receive_frame(&mut client, 0x81)?;
    frontend.child.kill()?;
    frontend.child.wait()?;
    wait_for_handoff_disconnect(&mut client)?;

    thread::sleep(Duration::from_millis(650));
    assert!(
        owner.child.try_wait()?.is_none(),
        "a live shell kept no session owner"
    );
    let mut replacement = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut client = replacement.connect(&path)?;
    send(&mut client, 6, &launch)?;
    assert_eq!(receive_frame(&mut client, 0x81)?[4..], identity[4..]);
    assert_eq!(
        receive_frame(&mut client, 0x84)?,
        control([65; 16], 1, true)
    );
    send(&mut client, 9, &[])?;
    assert_eq!(
        receive_frame(&mut client, 0x83)?,
        b"Terminal session stopped"
    );
    replacement.child.kill()?;
    replacement.child.wait()?;

    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while owner.child.try_wait()?.is_none() {
        assert!(
            std::time::Instant::now() < deadline,
            "empty detached owner did not retire"
        );
        thread::sleep(Duration::from_millis(20));
    }
    assert!(owner.child.wait()?.success());
    let mut managed = HandoffProcess::start("owner", &path, std::process::id())?;
    thread::sleep(Duration::from_millis(650));
    assert!(
        managed.child.try_wait()?.is_none(),
        "a managed owner retired without its supervisor"
    );
    Ok(())
}

pub(crate) struct HandoffProcess {
    pub(crate) child: std::process::Child,
}

impl HandoffProcess {
    fn start(role: &str, path: &std::path::Path, peer: u32) -> io::Result<Self> {
        let child = Self::command(role, path, peer)?.spawn()?;
        Ok(Self { child })
    }

    fn command(role: &str, path: &std::path::Path, peer: u32) -> io::Result<std::process::Command> {
        Ok(Self::command_of(&std::env::current_exe()?, role, path, peer))
    }

    fn command_of(
        binary: &std::path::Path,
        role: &str,
        path: &std::path::Path,
        peer: u32,
    ) -> std::process::Command {
        let mut command = std::process::Command::new(binary);
        command
            .args([
                "--ignored",
                "--exact",
                "tests::handoff_process_fixture",
                "--nocapture",
            ])
            .env("MYTERM_TEST_HANDOFF_ROLE", role)
            .env("MYTERM_TEST_HANDOFF_PATH", path)
            .env("MYTERM_TEST_HANDOFF_PEER", peer.to_string())
            .stdout(std::process::Stdio::null());
        command
    }

    fn id(&self) -> u32 {
        self.child.id()
    }

    fn connect(&mut self, path: &std::path::Path) -> io::Result<UnixStream> {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            match UnixStream::connect(path) {
                Ok(client) => {
                    client.set_read_timeout(Some(Duration::from_secs(5)))?;
                    return Ok(client);
                }
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                    ) && self.child.try_wait()?.is_none()
                        && std::time::Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(10))
                }
                Err(error) => return Err(error),
            }
        }
    }
}

impl Drop for HandoffProcess {
    fn drop(&mut self) {
        if self.child.try_wait().is_ok_and(|status| status.is_none()) {
            // Request the owner's normal PTY cleanup before reaping the test process.
            unsafe { libc::kill(self.id() as libc::pid_t, libc::SIGTERM) };
        }
        self.child.wait().expect("reap handoff test process");
    }
}

#[test]
#[ignore = "subprocess fixture for session-owner integration tests"]
fn handoff_process_fixture() -> io::Result<()> {
    let Some(role) = std::env::var_os("MYTERM_TEST_HANDOFF_ROLE") else {
        return Ok(());
    };
    let path = PathBuf::from(std::env::var_os("MYTERM_TEST_HANDOFF_PATH").unwrap());
    let peer: u32 = std::env::var("MYTERM_TEST_HANDOFF_PEER")
        .unwrap()
        .parse()
        .unwrap();
    let app = unsafe { libc::getppid() } as u32;
    if role == "candidate-probe" {
        let owner = handoff::probe_owner(&path, |stream| {
            // Signature verification can outlast a rejected lease connection.
            thread::sleep(Duration::from_millis(200));
            if socket::peer_pid(stream)? != peer {
                return Err(io::Error::from(io::ErrorKind::PermissionDenied));
            }
            Ok(())
        })?;
        assert_eq!(owner, peer);
        return Ok(());
    }
    if role == "untrusted-app" {
        let mut stream = UnixStream::connect(&path)?;
        stream.set_read_timeout(Some(Duration::from_secs(2)))?;
        send(&mut stream, 2, &[41; 16])?;
        assert_eq!(
            receive(&mut stream)?,
            (0x83, b"Untrusted local terminal client".to_vec())
        );
        return Ok(());
    }
    install_shutdown_handler()?;
    let stopping = || STOPPING.load(Ordering::Relaxed);
    if role == "reloading-frontend" {
        // A frontend as the app runs it: it reloads itself when its owner is retired, and starts
        // an owner when it finds none. A peer of zero accepts whichever owner it started.
        let directory = path.parent().unwrap().to_path_buf();
        let exit = handoff::run_frontend_with_relay(
            &path,
            Some(|| {
                let child = HandoffProcess::command("owner", &path, app)?.spawn()?;
                fs::write(directory.join("replacement-owner.pid"), child.id().to_string())
            }),
            |stream| {
                if peer != 0 && socket::peer_pid(stream)? != peer {
                    return Err(io::Error::from(io::ErrorKind::PermissionDenied));
                }
                Ok(())
            },
            |stream| {
                if socket::peer_pid(stream)? != app {
                    return Err(io::Error::from(io::ErrorKind::PermissionDenied));
                }
                Ok(())
            },
            None,
            None,
            crate::restart::FrontendRestart {
                external_owner: false,
                service: Some(Box::new(ReloadRecorder(directory.join("reloaded")))),
            },
            stopping,
        )?;
        if exit == crate::restart::Exit::RestartRequested {
            std::process::exit(i32::from(crate::restart::RESTART_EXIT_CODE));
        }
        return Ok(());
    }
    if role == "side-by-side-frontend" || role == "supervised-frontend" {
        return handover_tests::frontend_beside(&path, role == "supervised-frontend", stopping);
    }
    if role == "owner" || role == "idle-retiring-owner" {
        let slot = std::env::var("MYTERM_SESSION_OWNER_SLOT").map_or(0, |slot| slot.parse().unwrap());
        handoff::run_owner(
            &path,
            slot,
            Shell::for_test(),
            (role == "idle-retiring-owner").then_some(Duration::from_millis(400)),
            None,
            |stream| {
                let pid = socket::peer_pid(stream)?;
                if pid == peer {
                    return Err(io::Error::from(io::ErrorKind::PermissionDenied));
                }
                Ok(pid)
            },
            stopping,
        )
        .map(|_| ())
    } else {
        let direct = if role == "direct-frontend" {
            let directory = path.parent().unwrap();
            let address = std::env::var("MYTERM_TEST_DIRECT_ADDRESS")
                .unwrap()
                .parse()
                .unwrap();
            let listener = crate::direct::DirectListener::bind(
                address,
                &directory.join("server.pem"),
                &directory.join("key.pem"),
                &directory.join("credential"),
            )?;
            std::fs::write(
                directory.join("direct-address"),
                listener.listener.local_addr()?.to_string(),
            )?;
            Some(listener)
        } else {
            None
        };
        let result = handoff::run_frontend(
            &path,
            None::<fn() -> io::Result<()>>,
            |stream| {
                if socket::peer_pid(stream)? != peer {
                    return Err(io::Error::from(io::ErrorKind::PermissionDenied));
                }
                Ok(())
            },
            |stream| {
                if socket::peer_pid(stream)? != app {
                    return Err(io::Error::from(io::ErrorKind::PermissionDenied));
                }
                Ok(())
            },
            direct,
            stopping,
        );
        if role == "foreign-frontend" {
            let error = result.expect_err("a foreign frontend adopted the owner");
            assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
            assert_eq!(
                error.to_string(),
                "Local terminal session owner belongs to a different server instance"
            );
            return Ok(());
        }
        result.map(|_| ())
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn replacement_waits_for_checkpoint_ack_before_displacing_the_controller() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let (session, client) = ([66; 16], [67; 16]);
    let ids = [session, client].concat();
    let mut launch = ids.clone();
    launch.extend(serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", r#"
            /bin/stty raw -echo
            printf 'ready'
            for index in 1 2 3; do
                value=$(/bin/dd bs=1 count=1 2>/dev/null)
                printf 'accepted-%s=%s on %s\n' "$index" "$value" "$$"
            done
        "#],
        "columns": 50, "rows": 8, "cellWidth": 9, "cellHeight": 16,
    }))?);
    let mut active = frontend.connect(&path)?;
    send(&mut active, 11, &launch)?;
    let (identity, controller, sequence, _) = receive_checkpoint_with_control(&mut active)?;
    assert_eq!(controller, control(client, 1, true));
    let shell = u32::from_be_bytes(identity[4..8].try_into().unwrap());
    send(&mut active, 13, &sequence.to_be_bytes())?;
    assert_eq!(collect_live_body(&mut active, b"ready", 8192)?, b"ready");

    let mut failed = frontend.connect(&path)?;
    send(&mut failed, 12, &ids)?;
    let (candidate_identity, candidate_control, _, _) =
        receive_checkpoint_with_control(&mut failed)?;
    assert_eq!(candidate_identity, identity);
    assert_eq!(candidate_control, controller);

    send(&mut active, 3, b"a")?;
    let first = format!("accepted-1=a on {shell}\n");
    assert_eq!(
        collect_live_body(&mut active, first.as_bytes(), 8192)?,
        first.as_bytes()
    );
    send(&mut failed, 3, b"x")?;
    assert_eq!(
        receive_frame(&mut failed, 0x83)?,
        b"Apply the terminal checkpoint before sending requests"
    );

    let mut stopping = frontend.connect(&path)?;
    send(&mut stopping, 12, &ids)?;
    let (candidate_identity, candidate_control, _, _) =
        receive_checkpoint_with_control(&mut stopping)?;
    assert_eq!(candidate_identity, identity);
    assert_eq!(candidate_control, controller);
    send(&mut stopping, 9, &[])?;
    assert_eq!(
        receive_frame(&mut stopping, 0x83)?,
        b"Apply the terminal checkpoint before sending requests"
    );

    send(&mut active, 3, b"b")?;
    let second = format!("accepted-2=b on {shell}\n");
    assert_eq!(
        collect_live_body(&mut active, second.as_bytes(), 8192)?,
        second.as_bytes()
    );

    let mut replacement = frontend.connect(&path)?;
    send(&mut replacement, 12, &ids)?;
    let (candidate_identity, candidate_control, sequence, _) =
        receive_checkpoint_with_control(&mut replacement)?;
    assert_eq!(candidate_identity, identity);
    assert_eq!(candidate_control, controller);
    send(&mut replacement, 13, &sequence.to_be_bytes())?;
    wait_for_handoff_disconnect(&mut active)?;
    send(&mut replacement, 3, b"c")?;
    let third = format!("accepted-3=c on {shell}\n");
    assert_eq!(
        collect_live_body(&mut replacement, third.as_bytes(), 8192)?,
        third.as_bytes()
    );
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_stalled_replacement_cannot_throttle_the_live_controller() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let ids = [[68; 16], [69; 16]].concat();

    // The candidate's socket reaches the owner first, so descriptor order
    // cannot give an unfinished attachment priority over the live one.
    let mut candidate = frontend.connect(&path)?;
    send(&mut candidate, 16, b"terminal-replay-v1")?;
    assert_eq!(
        receive(&mut candidate)?,
        (0x89, b"terminal-replay-v1".to_vec())
    );

    let mut launch = ids.clone();
    launch.extend(serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", r#"
            /bin/stty raw -echo
            printf 'ready'
            /bin/dd bs=1 count=1 2>/dev/null >/dev/null
            /usr/bin/head -c 2097152 /dev/zero
            printf 'finished'
        "#],
        "columns": 50, "rows": 8, "cellWidth": 9, "cellHeight": 16,
    }))?);
    let mut active = frontend.connect(&path)?;
    send(&mut active, 11, &launch)?;
    let (identity, controller, sequence, _) = receive_checkpoint_with_control(&mut active)?;
    send(&mut active, 13, &sequence.to_be_bytes())?;
    assert_eq!(collect_live_body(&mut active, b"ready", 8192)?, b"ready");

    send(&mut candidate, 12, &ids)?;
    let (candidate_identity, candidate_control, _, _) =
        receive_checkpoint_with_control(&mut candidate)?;
    assert_eq!(candidate_identity, identity);
    assert_eq!(candidate_control, controller);
    send(&mut active, 3, b"x")?;
    let mut expected = vec![0; 2 * 1024 * 1024];
    expected.extend_from_slice(b"finished");
    assert_eq!(
        collect_live_body(&mut active, b"finished", expected.len())?,
        expected
    );
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn replacement_replays_ordered_output_to_the_same_controller() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let gate = namespace.0.join("continue");
    let done = namespace.0.join("done");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut original = HandoffProcess::start("frontend", &path, owner.id())?;
    let id = [61; 16];
    let client = [62; 16];
    let startup_token = "38e752bf-3652-4802-8221-a5d2975c1aeb";
    let mut socket = original.connect(&path)?;
    send(&mut socket, 16, b"terminal-replay-v1")?;
    assert_eq!(
        receive(&mut socket)?,
        (0x89, b"terminal-replay-v1".to_vec())
    );
    let mut launch = [id, client].concat();
    launch.extend(serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", r#"
            /bin/stty raw -echo
            printf 'before'
            while [ ! -e "$1" ]; do /bin/sleep .02; done
            printf 'during\033]7338;'
            /bin/sleep .02
            printf '%s\007\033[5n' "$MYTERM_STARTUP_TOKEN"
            reply=$(/bin/dd bs=1 count=4 2>/dev/null)
            [ "$reply" = "$(printf '\033[0n')" ] || exit 91
            : > "$2"
            /bin/dd bs=1 count=1 2>/dev/null
            printf 'after'
        "#, "sh", gate, done],
        "environment": {"MYTERM_STARTUP_TOKEN": startup_token},
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16,
    }))?);
    send(&mut socket, 17, &launch)?;
    let (identity, controller, checkpoint, bytes) = receive_checkpoint_with_control(&mut socket)?;
    if let Some(path) = std::env::var_os("MYTERM_HANDOFF_REPLAY_CHECKPOINT_FIXTURE") {
        fs::write(path, bytes)?;
    }
    send(&mut socket, 13, &checkpoint.to_be_bytes())?;
    let mut applied = checkpoint;
    let mut before = Vec::new();
    while before.len() < 6 {
        let (kind, bytes) = receive(&mut socket)?;
        assert_eq!(kind, 0x8a);
        assert_eq!(&bytes[..8], &(applied + 1).to_be_bytes());
        applied += 1;
        before.extend_from_slice(&bytes[8..]);
    }
    assert_eq!(before, b"before");

    original.child.kill()?;
    original.child.wait()?;
    fs::write(gate, [])?;
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while !done.exists() {
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }

    let mut replacement = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut resumed = replacement.connect(&path)?;
    let mut observer = replacement.connect(&path)?;
    send(&mut observer, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut observer)?.0, 0x89);
    send(
        &mut observer,
        19,
        &[&id[..], &[63; 16], &applied.to_be_bytes()].concat(),
    )?;
    let observer_start = applied;

    send(&mut resumed, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut resumed)?.0, 0x89);
    send(
        &mut resumed,
        19,
        &[&id[..], &client, &applied.to_be_bytes()].concat(),
    )?;
    let (kind, reattached) = receive(&mut resumed)?;
    assert_eq!(kind, 0x81);
    assert_eq!(&identity[4..8], &reattached[4..8]);
    assert_eq!(
        reattached[8], 3,
        "remember shell readiness across replacement"
    );
    assert_eq!(receive(&mut resumed)?, (0x84, controller.clone()));

    let mut replay = Vec::new();
    loop {
        let (kind, bytes) = receive(&mut resumed)?;
        if kind == 0x8c {
            assert_eq!(bytes, applied.to_be_bytes());
            break;
        }
        assert_eq!(kind, 0x8a);
        assert_eq!(&bytes[..8], &(applied + 1).to_be_bytes());
        applied += 1;
        replay.extend_from_slice(&bytes[8..]);
    }
    let (kind, observed_identity) = receive(&mut observer)?;
    assert_eq!(kind, 0x81);
    assert_eq!(observed_identity, reattached);
    let (kind, observed_control) = receive(&mut observer)?;
    assert_eq!(kind, 0x84);
    assert_eq!(observed_control[..24], controller[..24]);
    let mut observed = Vec::new();
    let mut observed_sequence = observer_start;
    loop {
        let (kind, bytes) = receive(&mut observer)?;
        if kind == 0x8c {
            assert_eq!(bytes, applied.to_be_bytes());
            break;
        }
        assert_eq!(kind, 0x8a);
        observed_sequence += 1;
        assert_eq!(&bytes[..8], &observed_sequence.to_be_bytes());
        observed.extend_from_slice(&bytes[8..]);
    }
    assert_eq!(observed, replay);
    send(&mut observer, 13, &applied.to_be_bytes())?;
    send(&mut observer, 3, b"wrong")?;
    if observed_control[24] == 0 {
        assert_eq!(receive_frame(&mut observer, 0x84)?, controller);
    }
    assert_eq!(receive(&mut observer)?, (0x85, controller));

    send(&mut resumed, 13, &applied.to_be_bytes())?;
    send(&mut resumed, 3, b"x")?;
    loop {
        let (kind, bytes) = receive(&mut resumed)?;
        if kind == 0x83 {
            break;
        }
        assert_eq!(kind, 0x8a);
        assert_eq!(&bytes[..8], &(applied + 1).to_be_bytes());
        applied += 1;
        replay.extend_from_slice(&bytes[8..]);
    }
    let expected = format!("during\x1b]7338;{startup_token}\x07\x1b[5nxafter");
    assert_eq!(replay, expected.as_bytes());

    let mut finished = replacement.connect(&path)?;
    send(&mut finished, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut finished)?.0, 0x89);
    send(
        &mut finished,
        19,
        &[&id[..], &client, &applied.to_be_bytes()].concat(),
    )?;
    let (kind, reason) = receive(&mut finished)?;
    assert_eq!(kind, 0x83);
    assert_eq!(reason, b"Terminal shell ended (exit status: 0)");

    let mut behind = replacement.connect(&path)?;
    send(&mut behind, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut behind)?.0, 0x89);
    send(
        &mut behind,
        19,
        &[&id[..], &client, &(applied - 1).to_be_bytes()].concat(),
    )?;
    assert_eq!(
        receive(&mut behind)?,
        (
            0x83,
            crate::checkpoint_stream::REPLAY_GAP.as_bytes().to_vec()
        )
    );
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn replay_window_exhaustion_is_explicit_and_does_not_restart_the_shell() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("socket");
    let gate = namespace.0.join("continue");
    let done = namespace.0.join("done");
    let owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut original = HandoffProcess::start("frontend", &path, owner.id())?;
    let ids = [[71_u8; 16], [72_u8; 16]].concat();
    let mut launch = ids.clone();
    launch.extend(serde_json::to_vec(&serde_json::json!({
        "shell": "/bin/sh",
        "arguments": ["-c", r#"
            /bin/stty raw -echo
            while [ ! -e "$1" ]; do /bin/sleep .02; done
            /usr/bin/head -c 524288 /dev/zero
            printf 'retained-last\033[5n'
            reply=$(/bin/dd bs=1 count=4 2>/dev/null)
            [ "$reply" = "$(printf '\033[0n')" ] || exit 91
            : > "$2"
            /bin/dd bs=1 count=1 2>/dev/null
        "#, "sh", gate, done],
        "columns": 20, "rows": 6, "cellWidth": 9, "cellHeight": 16,
    }))?);
    let mut socket = original.connect(&path)?;
    send(&mut socket, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut socket)?.0, 0x89);
    send(&mut socket, 17, &launch)?;
    let (identity, sequence, _) = receive_checkpoint(&mut socket)?;
    send(&mut socket, 13, &sequence.to_be_bytes())?;

    original.child.kill()?;
    original.child.wait()?;
    wait_for_handoff_disconnect(&mut socket)?;
    fs::write(gate, [])?;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !done.exists() {
        assert!(std::time::Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }

    let mut replacement = HandoffProcess::start("frontend", &path, owner.id())?;
    let mut invalid = replacement.connect(&path)?;
    send(&mut invalid, 16, b"future-replay")?;
    assert_eq!(
        receive(&mut invalid)?,
        (0x83, b"Incompatible terminal replay capability".to_vec())
    );
    let mut replay = replacement.connect(&path)?;
    send(&mut replay, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut replay)?.0, 0x89);
    send(
        &mut replay,
        19,
        &[ids.as_slice(), &sequence.to_be_bytes()].concat(),
    )?;
    assert_eq!(
        receive(&mut replay)?,
        (0x83, b"Terminal output continuity is unavailable".to_vec())
    );

    let mut repeated_launch = replacement.connect(&path)?;
    send(&mut repeated_launch, 16, b"terminal-replay-v1")?;
    assert_eq!(receive(&mut repeated_launch)?.0, 0x89);
    send(&mut repeated_launch, 17, &launch)?;
    assert_eq!(
        receive(&mut repeated_launch)?,
        (
            0x83,
            b"A terminal session with this identifier is already running".to_vec()
        )
    );

    // A compatible older client still gets the existing checkpoint envelope and original shell.
    let mut existing = replacement.connect(&path)?;
    send(&mut existing, 12, &ids)?;
    let (restored, current, checkpoint) = receive_checkpoint(&mut existing)?;
    assert_eq!(&restored[4..], &identity[4..]);
    assert!(current > sequence);
    assert!(!checkpoint.is_empty());
    send(&mut existing, 13, &current.to_be_bytes())?;
    send(&mut existing, 3, b"x")?;
    receive_output(&mut existing, "x")?;
    Ok(())
}

#[test]
#[ignore = "launch through script/test_rust_direct.sh"]
fn serves_swift_direct_integration_fixture() -> io::Result<()> {
    let Some(directory) = std::env::var_os("MYTERM_DIRECT_FIXTURE_DIR").map(PathBuf::from) else {
        return Ok(());
    };
    let socket = directory.join("s");
    let mut owner = HandoffProcess::start("owner", &socket, 0)?;
    let owner_id = owner.id();
    let mut frontend = start_direct_fixture_frontend(&socket, owner_id, "127.0.0.1:0")?;
    let address = std::fs::read_to_string(directory.join("direct-address"))?;
    let address: std::net::SocketAddr = address.parse().map_err(io::Error::other)?;
    write_direct_fixture_ready(&directory, "ready", frontend.id(), owner_id, address.port())?;

    let deadline = std::time::Instant::now() + Duration::from_secs(75);
    while std::time::Instant::now() < deadline && !directory.join("stop").exists() {
        if directory.join("replace").exists() && !directory.join("replacement").exists() {
            let previous = frontend.id();
            assert_eq!(
                unsafe { libc::kill(previous as libc::pid_t, libc::SIGTERM) },
                0
            );
            assert!(frontend.child.wait()?.success());
            assert!(
                owner.child.try_wait()?.is_none(),
                "frontend exit killed the PTY owner"
            );
            frontend = start_direct_fixture_frontend(&socket, owner_id, &address.to_string())?;
            assert_ne!(frontend.id(), previous);
            write_direct_fixture_ready(
                &directory,
                "replacement",
                frontend.id(),
                owner_id,
                address.port(),
            )?;
        }
        thread::sleep(Duration::from_millis(20));
    }
    assert!(
        directory.join("stop").exists(),
        "Direct Swift fixture exceeded its lifetime"
    );
    Ok(())
}

fn start_direct_fixture_frontend(
    socket: &std::path::Path,
    owner_id: u32,
    address: &str,
) -> io::Result<HandoffProcess> {
    let child = HandoffProcess::command("direct-frontend", socket, owner_id)?
        .env("MYTERM_TEST_DIRECT_ADDRESS", address)
        .spawn()?;
    let mut frontend = HandoffProcess { child };
    drop(frontend.connect(socket)?);
    Ok(frontend)
}

fn write_direct_fixture_ready(
    directory: &std::path::Path,
    name: &str,
    frontend: u32,
    owner: u32,
    port: u16,
) -> io::Result<()> {
    let temporary = directory.join("ready.tmp");
    std::fs::write(&temporary, format!("{frontend} {owner} {port}\n"))?;
    std::fs::rename(temporary, directory.join(name))
}

#[path = "handover_tests.rs"]
pub(crate) mod handover_tests;
#[path = "mover_tests.rs"]
mod mover_tests;
#[path = "first_place_tests.rs"]
mod first_place_tests;
#[path = "resume_command_tests.rs"]
mod resume_command_tests;
#[path = "upgrade_tests.rs"]
mod upgrade_tests;
#[path = "relay_session_tests.rs"]
mod relay_session_tests;

struct ReloadRecorder(PathBuf);

impl crate::restart::ServiceRestarter for ReloadRecorder {
    fn restart(&self) -> io::Result<()> {
        fs::write(&self.0, b"reloaded")
    }
}

/// Describes a process the way the server's own program would look, whatever it really is.
struct Described {
    program: &'static str,
    public: PathBuf,
    started: u64,
    arguments: Option<Vec<std::ffi::OsString>>,
}

impl Described {
    fn new(program: &'static str, public: &std::path::Path, started: u64) -> Self {
        Self { program, public: public.to_owned(), started, arguments: None }
    }
}

impl crate::retire::Processes for Described {
    fn user(&self, _pid: u32) -> io::Result<u32> {
        Ok(unsafe { libc::geteuid() })
    }

    fn started(&self, _pid: u32) -> io::Result<u64> {
        Ok(self.started)
    }

    fn executable(&self, _pid: u32) -> io::Result<PathBuf> {
        Ok(PathBuf::from("/Applications/MyTerm.app").join(self.program))
    }

    fn arguments(&self, _pid: u32) -> io::Result<Vec<std::ffi::OsString>> {
        Ok(self.arguments.clone().unwrap_or_else(|| {
            vec![
                self.program.into(),
                "session-owner".into(),
                self.public.clone().into(),
            ]
        }))
    }
}

#[cfg(target_os = "macos")]
fn started_at(pid: u32) -> u64 {
    use crate::retire::Processes;
    crate::retire::System.started(pid).expect("the start time of a running process")
}

fn terminate(pid: u32) {
    unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
}

fn refused(result: io::Result<()>, reason: &str) {
    let error = result.expect_err("the retirement must be refused");
    assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{error}");
    assert!(error.to_string().contains(reason), "{error}");
}

#[cfg(target_os = "macos")]
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn only_this_instances_owner_can_be_retired() -> io::Result<()> {
    use crate::retire::retire;
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner_path = handoff::owner_endpoint(&path)?;
    let mut owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let frontend = HandoffProcess::start("frontend", &path, owner.id())?;
    let _client = owner_connected_client(&frontend, &path)?;
    let began = started_at(owner.id());
    let described = |program| Described::new(program, &path, began);

    // Another program of the account, judged by the system's own account of it.
    let mut other = std::process::Command::new("/bin/sleep").arg("30").spawn()?;
    refused(
        retire(&path, other.id(), started_at(other.id()), &crate::retire::System),
        "it is not the server program",
    );
    // Not a name an owner's program has had.
    refused(retire(&path, owner.id(), began, &described("something-else")), "it is not the server program");
    // The right process by a number that is no longer the one that was seen.
    refused(
        retire(&path, owner.id(), began + 1, &described("myterm-server")),
        "not the process that was seen starting",
    );
    // Arguments are matched by position, not by presence.
    let public: std::ffi::OsString = path.clone().into();
    for arguments in [
        vec!["myterm-server".into(), "session-owner".into(), namespace.0.join("another").into()],
        vec!["myterm-server".into(), public.clone(), "session-owner".into()],
        vec!["myterm-server".into(), "session-owner".into(), public.clone(), "--extra".into()],
        vec!["session-owner".into(), public.clone()],
        vec!["myterm-server".into(), path.clone().into()],
    ] {
        let mut wrong = described("myterm-server");
        wrong.arguments = Some(arguments);
        refused(retire(&path, owner.id(), began, &wrong), "it does not serve this socket");
    }
    // Looks right, but no owner holds this instance's lock.
    let other_path = namespace.0.join("unused");
    refused(
        retire(&other_path, other.id(), 7, &Described::new("myterm-server", &other_path, 7)),
        "owner lock is not held",
    );
    // Numbers that are never an owner's.
    for pid in [0, 1, std::process::id()] {
        refused(retire(&path, pid, began, &described("myterm-server")), "its number is not an owner's");
    }
    other.kill()?;
    other.wait()?;

    assert_eq!(
        crate::restart::previous_owner(&owner_path),
        crate::restart::PreviousOwner::NotRestarting,
        "a refusal leaves no marker"
    );
    assert!(owner.child.try_wait()?.is_none(), "and stops nothing");
    Ok(())
}

fn wait_for_owner_lock(path: &std::path::Path) -> io::Result<()> {
    let owner_path = handoff::owner_endpoint(path)?;
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while !socket::lock_is_held(&owner_path) {
        assert!(std::time::Instant::now() < deadline, "the owner never took its lock");
        thread::sleep(Duration::from_millis(20));
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn every_name_an_owner_has_had_is_accepted() -> io::Result<()> {
    use crate::retire::retire;
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let _owner = HandoffProcess::start("owner", &path, std::process::id())?;
    wait_for_owner_lock(&path)?;
    let mut gone = std::process::Command::new("/usr/bin/true").spawn()?;
    gone.wait()?;
    for program in ["myterm-server", "MyTerm Terminal Server", "myterm-local-terminal"] {
        // The process described has left, so only the checks before the signal can refuse it.
        retire(&path, gone.id(), 9, &Described::new(program, &path, 9))
            .unwrap_or_else(|error| panic!("{program} was refused: {error}"));
    }
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_retirement_of_an_owner_that_left_after_the_marker_succeeds_and_keeps_it() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner_path = handoff::owner_endpoint(&path)?;
    let _owner = HandoffProcess::start("owner", &path, std::process::id())?;
    wait_for_owner_lock(&path)?;
    let mut gone = std::process::Command::new("/usr/bin/true").spawn()?;
    let pid = gone.id();
    gone.wait()?;
    let described = Described::new("myterm-server", &path, 5);
    for _ in 0..2 {
        crate::retire::retire(&path, pid, 5, &described)?;
        assert!(
            crate::restart::marker_is_from(&owner_path, pid),
            "the marker of the retirement that stopped it must stand"
        );
    }
    Ok(())
}

fn owner_connected_client(frontend: &HandoffProcess, path: &std::path::Path) -> io::Result<UnixStream> {
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        match UnixStream::connect(path) {
            Ok(client) => {
                client.set_read_timeout(Some(Duration::from_secs(10)))?;
                return Ok(client);
            }
            Err(error) if std::time::Instant::now() < deadline => {
                let _ = (error, frontend.id());
                thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err(error),
        }
    }
}

fn restart_status(path: &std::path::Path) -> io::Result<serde_json::Value> {
    let mut client = owner_connected_client_at(path)?;
    send(
        &mut client,
        23,
        &[&[0u8; 16][..], br#"{"action":"status"}"#].concat(),
    )?;
    let (kind, payload) = receive(&mut client)?;
    assert_eq!(kind, 0x8d, "{}", String::from_utf8_lossy(&payload));
    Ok(serde_json::from_slice(&payload)?)
}

fn owner_connected_client_at(path: &std::path::Path) -> io::Result<UnixStream> {
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        match UnixStream::connect(path) {
            Ok(client) => {
                client.set_read_timeout(Some(Duration::from_secs(10)))?;
                return Ok(client);
            }
            Err(error) if std::time::Instant::now() < deadline => {
                let _ = error;
                thread::sleep(Duration::from_millis(20));
            }
            Err(error) => {
                show_what_runs("no server answers");
                return Err(error);
            }
        }
    }
}

/// With MYTERM_TEST_TRACE, prints what every process of a test does right now. A test that waited
/// in vain is over before anyone can look.
fn show_what_runs(why: &str) {
    if std::env::var_os("MYTERM_TEST_TRACE").is_none() {
        return;
    }
    let run = |program: &str, arguments: &[&str]| {
        let output = std::process::Command::new(program).args(arguments).output();
        output.map_or_else(|error| error.to_string(), |output| String::from_utf8_lossy(&output.stdout).into_owned())
    };
    println!("{why}: {}", run("/usr/bin/uptime", &[]));
    let listed = run("/bin/ps", &["-axww", "-o", "pid=,ppid=,stat=,etime=,time=,command="]);
    for process in listed.lines().filter(|line| line.contains("handoff_process_fixture")) {
        println!("{process}");
        if let Some(pid) = process.split_whitespace().next() {
            println!("{}", run("/usr/bin/sample", &[pid, "1", "-mayDie", "-file", "/dev/stdout"]));
        }
    }
}

/// An owner as an earlier release runs it: named by its arguments, holding only the locks in
/// the temporary folder.
#[cfg(target_os = "macos")]
fn start_named_owner(path: &std::path::Path) -> io::Result<HandoffProcess> {
    let mut command = HandoffProcess::command("owner", path, std::process::id())?;
    command.arg("session-owner").arg(path);
    Ok(HandoffProcess {
        child: command.spawn()?,
    })
}

#[cfg(target_os = "macos")]
fn process_is_running(pid: u32) -> bool {
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

#[cfg(target_os = "macos")]
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_owner_whose_folder_was_emptied_is_not_joined_by_a_second_one() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let mut owner = start_named_owner(&path)?;
    let mut first = HandoffProcess::start("reloading-frontend", &path, owner.id())?;
    assert_eq!(restart_status(&path)?["ownerPid"], owner.id());
    let (client, shell) = relay_session_tests::launch_fixture_session(&path, [81; 16])?;
    drop(client);
    terminate(first.id());
    first.child.wait()?;
    // A frontend that replaces it, as an update does, joins the owner that is there.
    let mut replaced = HandoffProcess::start("reloading-frontend", &path, owner.id())?;
    assert_eq!(restart_status(&path)?["ownerPid"], owner.id());
    assert!(!namespace.0.join("replacement-owner.pid").exists());
    assert!(process_is_running(shell), "the shell did not survive");
    terminate(replaced.id());
    replaced.child.wait()?;
    for entry in fs::read_dir(&namespace.0)? {
        fs::remove_file(entry?.path())?;
    }

    // Another owner started by itself, as a service job would, leaves at once.
    let mut job = start_named_owner(&path)?;
    assert!(!job.child.wait()?.success());

    let _second = HandoffProcess::start("reloading-frontend", &path, 0)?;
    let mut client = owner_connected_client_at(&path)?;
    let (kind, reason) = receive(&mut client)?;
    let reason = String::from_utf8_lossy(&reason).into_owned();
    assert_eq!(kind, 0x83, "{reason}");
    assert!(reason.contains("still running"), "{reason}");
    // It goes on refusing rather than giving up and starting one.
    thread::sleep(Duration::from_secs(3));
    assert!(!namespace.0.join("replacement-owner.pid").exists());
    assert!(owner.child.try_wait()?.is_none());
    assert!(process_is_running(shell), "the shell did not survive");

    // Once that owner has crashed, a new one is started.
    owner.child.kill()?;
    owner.child.wait()?;
    let replacement = wait_for_replacement(&namespace.0)?;
    let status = restart_status(&path)?;
    assert_eq!(status["ownerPid"], replacement);
    terminate(replacement);
    Ok(())
}

#[cfg(target_os = "macos")]
fn wait_for_replacement(directory: &std::path::Path) -> io::Result<u32> {
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        match fs::read_to_string(directory.join("replacement-owner.pid")) {
            Ok(text) if !text.is_empty() => {
                return text.trim().parse().map_err(io::Error::other)
            }
            result if std::time::Instant::now() >= deadline => {
                return Err(io::Error::other(format!("no owner was started: {result:?}")))
            }
            _ => thread::sleep(Duration::from_millis(20)),
        }
    }
}

#[cfg(target_os = "macos")]
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_boot_with_no_owner_process_starts_one() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let _frontend = HandoffProcess::start("reloading-frontend", &path, 0)?;
    let replacement = wait_for_replacement(&namespace.0)?;
    assert_eq!(restart_status(&path)?["ownerPid"], replacement);
    terminate(replacement);
    Ok(())
}

#[cfg(target_os = "macos")]
#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_owner_retired_from_outside_is_replaced_by_the_frontend_that_outlives_it() -> io::Result<()> {
    let namespace = TestDirectory::new()?;
    let path = namespace.0.join("s");
    let owner_path = handoff::owner_endpoint(&path)?;
    let mut owner = HandoffProcess::start("owner", &path, std::process::id())?;
    let mut first = HandoffProcess::start("reloading-frontend", &path, owner.id())?;
    // The owner is up and leased to the frontend once a client is answered through it.
    assert_eq!(restart_status(&path)?["ownerPid"], owner.id());

    // The owner knows nothing of restarts: it exits cleanly on SIGTERM and writes no marker.
    let described = Described::new("myterm-server", &path, started_at(owner.id()));
    crate::retire::retire(&path, owner.id(), described.started, &described)?;
    assert!(owner.child.wait()?.success());

    // The frontend that had its lease reloads itself, because the marker names that owner.
    assert!(first.child.wait()?.success());
    assert!(namespace.0.join("reloaded").exists());
    assert_eq!(
        crate::restart::previous_owner(&owner_path),
        crate::restart::PreviousOwner::Gone
    );

    // The frontend that takes its place finds no owner and a marker of one that has left.
    let mut second = HandoffProcess::start("reloading-frontend", &path, 0)?;
    let status = restart_status(&path)?;
    let replacement: u32 = fs::read_to_string(namespace.0.join("replacement-owner.pid"))?
        .trim()
        .parse()
        .map_err(io::Error::other)?;
    assert_eq!(status["ownerPid"], replacement);
    assert_ne!(replacement, owner.id());
    assert_eq!(
        crate::restart::previous_owner(&owner_path),
        crate::restart::PreviousOwner::NotRestarting,
        "the marker is spent once the replacement answers"
    );
    assert!(second.child.try_wait()?.is_none());
    terminate(replacement);
    Ok(())
}
