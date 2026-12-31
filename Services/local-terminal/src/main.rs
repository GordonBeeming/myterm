#![cfg_attr(not(test), deny(clippy::print_stderr))]

#[macro_use(log_error)]
extern crate myterm_server;

mod authentication;
mod checkpoint_stream;
#[cfg(target_os = "macos")]
mod cloud_files;
#[path = "conversation/relay_route.rs"]
mod conversation_route;
mod direct;
mod frontend;
mod handoff;
mod permissions;
mod relay_ingress;
mod restart;
mod restore;
mod retire;
mod server;
mod session;
mod socket;

use authentication::ClientAuthentication;
use direct::DirectListener;
use myterm_server::conversation::supervisor as conversation_supervisor;
use restart::{Exit, FrontendRestart};
#[cfg(test)]
use server::Server;
use session::Shell;
use std::io::{self, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

#[cfg(test)]
mod tests;

#[cfg(test)]
mod restore_tests;

fn main() -> ExitCode {
    // First, so that everything started from here inherits it. The server is still of use without.
    #[cfg(target_os = "macos")]
    if let Err(error) = cloud_files::download_when_read() {
        log_error!("MyTerm local terminal: files kept in the cloud cannot be read: {error}");
    }
    match run() {
        Ok(Exit::Finished) => ExitCode::SUCCESS,
        Ok(Exit::RestartRequested) => ExitCode::from(restart::RESTART_EXIT_CODE),
        Ok(Exit::Reloading) => ExitCode::SUCCESS,
        Err(error) => {
            log_error!("MyTerm local terminal: {error}");
            ExitCode::FAILURE
        }
    }
}

fn finished(result: io::Result<()>) -> io::Result<Exit> {
    result.map(|()| Exit::Finished)
}

fn run() -> io::Result<Exit> {
    let mut args = std::env::args_os().skip(1);
    let first = args.next();
    let second = args.next();
    if first.as_deref() == Some(std::ffi::OsStr::new("--service-capabilities")) && second.is_none()
    {
        return finished(writeln!(
            io::stdout().lock(),
            "session-owner-v{}",
            handoff::OWNER_PROTOCOL
        ));
    }
    // Apart from `--service-capabilities`, whose exact output every release checks.
    if first.as_deref() == Some(std::ffi::OsStr::new("--owner-retire-capabilities"))
        && second.is_none()
    {
        return finished(writeln!(io::stdout().lock(), "{}", retire::CAPABILITY));
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("--activation-capabilities"))
        && second.is_none()
    {
        frontend::preflight()?;
        return finished(writeln!(io::stdout().lock(), "frontend-preflight-v1"));
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("--activation-probe")) {
        let socket = second.filter(|_| args.next().is_none()).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "The server socket path is required",
            )
        })?;
        let authentication = ClientAuthentication::new()?;
        let pid = handoff::probe_owner(Path::new(&socket), |stream| {
            authentication.authenticate_server(stream)
        })?;
        return finished(writeln!(
            io::stdout().lock(),
            "session-owner-v{} {pid}",
            handoff::OWNER_PROTOCOL
        ));
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("retire-owner")) {
        let usage = || {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "Usage: myterm-server retire-owner <socket-path> --pid <pid> --started <unix-seconds>",
            )
        };
        let number = |value: std::ffi::OsString| value.into_string().ok()?.parse::<u64>().ok();
        let socket = second.ok_or_else(usage)?;
        let (pid, started) = match (
            args.next(),
            args.next(),
            args.next(),
            args.next(),
            args.next(),
        ) {
            (Some(pid_flag), Some(pid), Some(started_flag), Some(started), None)
                if pid_flag == "--pid" && started_flag == "--started" =>
            {
                let pid = number(pid).and_then(|pid| u32::try_from(pid).ok());
                (pid.ok_or_else(usage)?, number(started).ok_or_else(usage)?)
            }
            _ => return Err(usage()),
        };
        return finished(retire::run(Path::new(&socket), pid, started));
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("--permission-request")) {
        let name = second
            .filter(|_| args.next().is_none())
            .and_then(|name| name.into_string().ok())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "Usage: myterm-server --permission-request <permission>",
                )
            })?;
        return finished(permissions::run_request(&name));
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("conversation-host")) {
        return match (second, args.next(), args.next()) {
            (Some(socket), Some(state), None) => finished(run_conversation_host(
                Path::new(&socket),
                PathBuf::from(state),
            )),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Usage: myterm-server conversation-host <socket-path> <state-directory>",
            )),
        };
    }
    if first.as_deref() == Some(std::ffi::OsStr::new("enrollment")) {
        let operation = second.and_then(|operation| operation.into_string().ok());
        let directory = args.next();
        if operation.as_deref() == Some("single-use-holder") {
            let attempt = args.next().and_then(|value| value.into_string().ok());
            if let (Some(directory), Some(attempt), None) = (directory, attempt, args.next()) {
                return finished(
                    myterm_server::enrollment::command::single_use_holder(
                        &PathBuf::from(directory),
                        &attempt,
                    )
                    .map_err(io::Error::other),
                );
            }
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Usage: myterm-server enrollment single-use-holder <state-directory> <attempt-uuid>",
            ));
        }
        if let Some(operation @ ("provision-server" | "provision-single-use")) =
            operation.as_deref()
        {
            let pin = args.next().and_then(|value| value.into_string().ok());
            let name = args.next().and_then(|value| value.into_string().ok());
            let relay_access = match args.next().as_deref() {
                None => Some(false),
                Some(value) if value == "--enable-relay" => Some(true),
                _ => None,
            };
            if let (Some(directory), Some(pin), Some(name), Some(relay_access), None) =
                (directory, pin, name, relay_access, args.next())
            {
                let provision = if operation == "provision-single-use" {
                    myterm_server::enrollment::command::provision_single_use
                } else {
                    myterm_server::enrollment::command::provision
                };
                return finished(
                    provision(&PathBuf::from(directory), pin, name, relay_access)
                        .map_err(io::Error::other),
                );
            }
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("Usage: myterm-server enrollment {operation} <state-directory> <account-anchor> <name> [--enable-relay]"),
            ));
        }
        if let (Some(operation), Some(directory), None) = (operation, directory, args.next()) {
            return finished(
                myterm_server::enrollment::command::run(&operation, &PathBuf::from(directory))
                    .map_err(io::Error::other),
            );
        }
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Usage: myterm-server enrollment <operation> <state-directory>",
        ));
    }
    let (path, owns_sessions, direct_config, relay_state) = match (first, second) {
        (Some(path), None) => (PathBuf::from(path), false, None, None),
        (Some(mode), Some(path)) if mode == "session-owner" && args.next().is_none() => {
            (PathBuf::from(path), true, None, None)
        }
        (Some(path), Some(flag)) if flag == "--relay-state" => {
            let directory = args.next().map(PathBuf::from).ok_or_else(usage)?;
            if args.next().is_some() {
                return Err(usage());
            }
            (PathBuf::from(path), false, None, Some(directory))
        }
        (Some(path), Some(flag)) if flag == "--direct" && !cfg!(feature = "production") => {
            let address = args
                .next()
                .and_then(|address| address.into_string().ok())
                .and_then(|address| address.parse().ok())
                .ok_or_else(usage)?;
            let certificate = args.next().map(PathBuf::from).ok_or_else(usage)?;
            let key = args.next().map(PathBuf::from).ok_or_else(usage)?;
            let credential = args.next().map(PathBuf::from).ok_or_else(usage)?;
            if args.next().is_some() {
                return Err(usage());
            }
            (
                PathBuf::from(path),
                false,
                Some((address, certificate, key, credential)),
                None,
            )
        }
        _ => return Err(usage()),
    };
    if let Err(error) = session::raise_file_limit(server::FILE_LIMIT) {
        log_error!("Could not raise the open file limit: {error}. Fewer sessions can open.");
    }
    let authentication = ClientAuthentication::new()?;
    install_shutdown_handler()?;
    let stopping = || STOPPING.load(Ordering::Relaxed);
    if owns_sessions {
        let idle_grace = std::env::var_os("MYTERM_SESSION_OWNER_RETIRE_WHEN_IDLE")
            .is_some_and(|value| value == "1")
            .then_some(Duration::from_secs(30));
        // An owner a frontend started inherits the frontend's job name but is not a job itself.
        let service = idle_grace
            .is_none()
            .then(|| restart::Launchd::from_environment(reload_log(&path)))
            .flatten();
        handoff::run_owner(
            &path,
            Shell::for_user()?,
            idle_grace,
            service
                .as_ref()
                .map(|service| service as &dyn restart::ServiceRestarter),
            |stream| {
                authentication.authenticate_server(stream)?;
                socket::peer_pid(stream)
            },
            stopping,
        )
    } else {
        let direct = direct_config.and_then(|(address, certificate, key, credential)| {
            match DirectListener::bind(address, &certificate, &key, &credential) {
                Ok(listener) => Some(listener),
                Err(error) => {
                    log_error!("Could not start the Direct listener: {error}. The local socket remains available.");
                    None
                }
            }
        });
        let relay = relay_state.and_then(|directory| {
            let state = directory.clone();
            match relay_ingress::RelayIngress::start(directory, move |endpoint| {
                myterm_server::enrollment::approved_client_pin(&state, endpoint).map_err(io::Error::other)
            }) {
                Ok(ingress) => Some(ingress),
                Err(error) => {
                    log_error!("Could not start native relay ingress: {error}. The local socket remains available.");
                    None
                }
            }
        });
        let authentication = std::rc::Rc::new(authentication);
        let conversations = conversations(&path, std::rc::Rc::clone(&authentication));
        handoff::run_frontend_with_conversations(
            &path,
            Some(|| start_owner(&path)),
            |stream| authentication.authenticate_server(stream),
            |stream| authentication.authenticate(stream),
            direct,
            relay,
            conversations,
            FrontendRestart::from_environment(reload_log(&path)),
            stopping,
        )
    }
}

fn conversations(
    path: &Path,
    authentication: std::rc::Rc<ClientAuthentication>,
) -> Option<frontend::Conversations> {
    let durable = std::env::var_os("MYTERM_RESTORE_DIRECTORY").map(PathBuf::from);
    let Some(paths) = conversation_supervisor::Paths::new(path, durable.as_deref()) else {
        log_error!(
            "This server has no conversations, because its socket has another name than usual."
        );
        return None;
    };
    Some(frontend::Conversations {
        host: conversation_route::HostEndpoint {
            socket: paths.socket.clone(),
            authenticate: std::rc::Rc::new(move |stream| {
                authentication.authenticate_server(stream)
            }),
        },
        supervisor: conversation_supervisor::Supervisor::new(
            paths,
            std::env::current_exe,
            |paths| {
                let executable = std::env::current_exe()?;
                spawn_detached(conversation_supervisor::host_command(&executable, paths))
            },
        ),
    })
}

fn run_conversation_host(path: &Path, state: PathBuf) -> io::Result<()> {
    use myterm_server::conversation::{self, environment, scripted};

    let authentication = ClientAuthentication::new()?;
    install_shutdown_handler()?;
    // Binding holds the socket's lock, so a second host for this path stops here.
    let socket = socket::Socket::bind(path)?;
    let mut config = conversation::Config::new(state, environment::login_shell());
    config.setup_script = std::env::var_os("MYTERM_CONVERSATION_SETUP").map(PathBuf::from);
    config.socket_directory = path.parent().map(Path::to_owned);
    // A server updated in place runs its frontend from a new path, which only its signature
    // identifies. The identity is read now, while this process's own file is still there.
    let own = ClientAuthentication::new()?;
    SERVER_IDENTITY.with(|identity| {
        identity.get_or_init(|| own);
    });
    config.is_frontend = Box::new(|stream| {
        SERVER_IDENTITY.with(|identity| {
            identity
                .get()
                .is_some_and(|own| speaks_for_clients(own, stream))
        })
    });
    // The scripted agent is for tests and screenshots.
    if !cfg!(feature = "production")
        || std::env::var_os("MYTERM_CONVERSATION_SCRIPTED").is_some_and(|value| value == "1")
    {
        config
            .agents
            .push(std::sync::Arc::new(scripted::ScriptedFactory {
                timing: scripted::Timing::default(),
            }));
    }
    let host =
        conversation::Host::new(config).map_err(|failure| io::Error::other(failure.message))?;
    conversation::serve(
        host,
        socket.listener.try_clone()?,
        |stream| authentication.authenticate(stream),
        || STOPPING.load(Ordering::Relaxed),
    )
}

/// Whether the peer may say which client it forwards. Its path is not enough for that: a path says
/// nothing about who runs the program or what it runs by now, and the signature check does.
fn speaks_for_clients(own: &ClientAuthentication, peer: &std::os::unix::net::UnixStream) -> bool {
    own.authenticate_server(peer).is_ok()
}

#[cfg(test)]
#[test]
fn running_the_same_program_is_not_enough_to_speak_for_clients() -> io::Result<()> {
    let (peer, _this_process) = std::os::unix::net::UnixStream::pair()?;
    assert!(myterm_server::conversation::Config::new(
        PathBuf::new(),
        Default::default()
    )
    .is_frontend
    .as_ref()(&peer));
    assert!(!speaks_for_clients(
        &ClientAuthentication::for_team("ABCDEFGHIJ")?,
        &peer
    ));
    Ok(())
}

/// Where the helper that reloads the service writes when the service has no log of its own.
fn reload_log(socket: &Path) -> PathBuf {
    socket.with_file_name("restart-reload.log")
}

fn usage() -> io::Error {
    let syntax = if cfg!(feature = "production") {
        "Usage: myterm-server <socket-path> [--relay-state <state-directory>]"
    } else {
        "Usage: myterm-server <socket-path> [--direct <ip:port> <server.pem> <key.pem> <client-credential-file> | --relay-state <state-directory>]"
    };
    io::Error::new(io::ErrorKind::InvalidInput, syntax)
}

fn start_owner(path: &Path) -> io::Result<()> {
    let mut command = Command::new(std::env::current_exe()?);
    command
        .arg("session-owner")
        .arg(path)
        .env("MYTERM_SESSION_OWNER_RETIRE_WHEN_IDLE", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    spawn_detached(command)?;
    Ok(())
}

/// Starts a long-lived part of the server that outlives this frontend.
fn spawn_detached(mut command: Command) -> io::Result<Child> {
    // launchd cleans up a stopped job's process group. The child has its own
    // group and must survive even an abrupt replacement of that job.
    let file_limit = session::child_file_limit();
    unsafe {
        command.pre_exec(move || {
            session::apply_child_file_limit(file_limit)?;
            session::check(libc::setsid())?;
            Ok(())
        });
    }
    command.spawn()
}

thread_local! {
    /// What the conversation host checks a frontend's signature against. Only the thread that
    /// accepts connections uses it.
    static SERVER_IDENTITY: std::cell::OnceCell<ClientAuthentication> =
        const { std::cell::OnceCell::new() };
}

static STOPPING: AtomicBool = AtomicBool::new(false);

extern "C" fn request_shutdown(_: libc::c_int) {
    // Defer PTY and child cleanup to the event loop.
    STOPPING.store(true, Ordering::Relaxed);
}

fn install_shutdown_handler() -> io::Result<()> {
    let mut action = libc::sigaction {
        sa_sigaction: request_shutdown as *const () as libc::sighandler_t,
        sa_mask: 0,
        sa_flags: 0,
    };
    session::check(unsafe { libc::sigemptyset(&mut action.sa_mask) })?;
    for signal in [libc::SIGTERM, libc::SIGINT] {
        session::check(unsafe { libc::sigaction(signal, &action, std::ptr::null_mut()) })?;
    }
    Ok(())
}
