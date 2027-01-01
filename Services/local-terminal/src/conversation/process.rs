//! Short-lived helper processes with a deadline and a bounded amount of output.

use std::io::{self, Read, Write};
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use crate::process_end::{collect, group_runs};

pub struct Output {
    pub status: ExitStatus,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    /// Standard output went past the limit and the rest was thrown away.
    pub overflowed: bool,
}

const STDERR_LIMIT: usize = 16 * 1024;
/// How long a killed group gets to empty. It takes milliseconds; this is for a loaded machine.
pub const GROUP_TIMEOUT: Duration = Duration::from_secs(1);

/// Kills every process in a group. `ESRCH` means there is none left.
pub fn signal_group(group: libc::pid_t) -> io::Result<()> {
    // SAFETY: signalling a process group has no memory effects.
    match unsafe { libc::killpg(group, libc::SIGKILL) } {
        -1 => Err(io::Error::last_os_error()),
        _ => Ok(()),
    }
}

/// Signals until nothing in the group can run. Processes that have exited and not been collected
/// are still in it, for a few milliseconds or for hours, and the signal never answers `ESRCH`
/// while they are. A group that still runs at the end is a real failure.
pub fn end_group(
    group: libc::pid_t,
    mut signal: impl FnMut() -> io::Result<()>,
    within: Duration,
) -> io::Result<()> {
    let deadline = Instant::now() + within;
    loop {
        let outcome = signal();
        if matches!(&outcome, Err(error) if error.raw_os_error() == Some(libc::ESRCH)) {
            return Ok(());
        }
        if !group_runs(group) {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(outcome
                .err()
                .unwrap_or_else(|| io::Error::other("it is still running")));
        }
        thread::sleep(Duration::from_millis(5));
    }
}

pub fn run(
    command: &mut Command,
    input: Option<Vec<u8>>,
    timeout: Duration,
    stdout_limit: usize,
) -> io::Result<Output> {
    run_in_group(command, input, timeout, stdout_limit, &mut None)
}

/// As `run`, for a helper that has no business leaving anything behind: its whole group is
/// ended however it finished.
pub fn run_and_sweep(
    command: &mut Command,
    input: Option<Vec<u8>>,
    timeout: Duration,
    stdout_limit: usize,
) -> io::Result<Output> {
    let mut group = None;
    let output = run_in_group(command, input, timeout, stdout_limit, &mut group);
    if let Some(group) = group {
        if let Err(error) = end_group(group, || signal_group(group), GROUP_TIMEOUT) {
            log_error!("Could not stop everything a helper started: {error}");
        }
    }
    output
}

fn run_in_group(
    command: &mut Command,
    input: Option<Vec<u8>>,
    timeout: Duration,
    stdout_limit: usize,
    started: &mut Option<libc::pid_t>,
) -> io::Result<Output> {
    // A group of its own, so that a timeout also stops whatever the helper started.
    command
        .process_group(0)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn()?;
    if let (Some(input), Some(mut stdin)) = (input, child.stdin.take()) {
        thread::spawn(move || {
            // A helper that does not read its input closes the pipe, which is not a failure.
            let _ = stdin.write_all(&input);
        });
    }
    let stdout = drain(child.stdout.take(), stdout_limit);
    let stderr = drain(child.stderr.take(), STDERR_LIMIT);
    let deadline = Instant::now() + timeout;
    let group = child.id() as libc::pid_t;
    *started = Some(group);
    let timed_out = || io::Error::new(io::ErrorKind::TimedOut, "The command took too long");
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            kill_group(group);
            collect(&mut child)?;
            return Err(timed_out());
        }
        thread::sleep(Duration::from_millis(5));
    };
    let remaining = || deadline.saturating_duration_since(Instant::now()) + Duration::from_secs(1);
    // Something the helper left running can hold the pipes open.
    let collect = |receiver: mpsc::Receiver<(Vec<u8>, bool)>| {
        receiver.recv_timeout(remaining()).map_err(|_| {
            kill_group(group);
            timed_out()
        })
    };
    let (stdout, overflowed) = collect(stdout)?;
    let (stderr, _) = collect(stderr)?;
    Ok(Output {
        status,
        stdout,
        stderr,
        overflowed,
    })
}

fn kill_group(group: libc::pid_t) {
    // SAFETY: signalling a process group has no memory effects.
    if unsafe { libc::killpg(group, libc::SIGKILL) } == -1 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(libc::ESRCH) {
            log_error!("Could not stop a helper process: {error}");
        }
    }
}

fn drain(
    source: Option<impl Read + Send + 'static>,
    limit: usize,
) -> mpsc::Receiver<(Vec<u8>, bool)> {
    let (sender, receiver) = mpsc::channel();
    thread::spawn(move || {
        let mut kept = Vec::new();
        let mut overflowed = false;
        if let Some(mut source) = source {
            let mut buffer = [0; 4096];
            loop {
                match source.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(count) => {
                        let room = limit - kept.len();
                        kept.extend_from_slice(&buffer[..count.min(room)]);
                        overflowed |= count > room;
                    }
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }
        }
        // The caller may have given up already.
        let _ = sender.send((kept, overflowed));
    });
    receiver
}
