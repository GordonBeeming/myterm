//! The `BROWSER` and `open` commands an agent sees. A headless agent has no pane to open a page
//! beside, so they report the URL to the host, which shows it to every client.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::thread;
use std::time::Duration;

const SOCKET: &str = "o.sock";
const URL_LIMIT: usize = 2048;

const SHIM: &str = r#"#!/bin/sh
# Web pages go to the conversation. Everything else goes to the system's open.
count=0
for argument in "$@"; do
    case "$argument" in
        http://*|https://*) count=$((count + 1)) ;;
        -g|-j|-n|-F|-u|--url) ;;
        *) exec /usr/bin/open "$@" ;;
    esac
done
[ "$count" -gt 0 ] || exec /usr/bin/open "$@"
for argument in "$@"; do
    case "$argument" in
        http://*|https://*)
            reply=$(printf '%s\n%s\n' "$MYTERM_CONVERSATION_ID" "$argument" |
                /usr/bin/nc -w 5 -U "$MYTERM_OPEN_SOCKET")
            [ "$reply" = ok ] || /usr/bin/open "$argument" || exit 1
            ;;
    esac
done
"#;

pub struct Shims {
    // Dropped first: stopping the listener needs the socket, which the folder's removal takes.
    _listener: ListenerStop,
    directory: tempfile::TempDir,
}

impl Shims {
    /// Writes the shims into a private folder and starts the socket they report to.
    pub fn new(report: impl Fn(&str, String) -> bool + Send + 'static) -> io::Result<Self> {
        let directory = tempfile::Builder::new()
            .prefix("myterm-open-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir()?;
        let bin = directory.path().join("bin");
        fs::create_dir(&bin)?;
        for path in [bin.join("open"), directory.path().join("browser")] {
            fs::write(&path, SHIM)?;
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700))?;
        }
        let socket = directory.path().join(SOCKET);
        let listener = UnixListener::bind(&socket)?;
        fs::set_permissions(&socket, fs::Permissions::from_mode(0o600))?;
        let thread = thread::Builder::new()
            .name("conversation-open".into())
            .spawn(move || listen(listener, report))?;
        Ok(Self {
            _listener: ListenerStop {
                socket,
                thread: Some(thread),
            },
            directory,
        })
    }

    /// Points an agent's environment at the shims.
    pub fn apply(&self, conversation: &str, environment: &mut BTreeMap<String, String>) {
        let root = self.directory.path();
        let text = |path: PathBuf| path.to_string_lossy().into_owned();
        let bin = text(root.join("bin"));
        let path = match environment.get("PATH") {
            Some(path) if !path.is_empty() => format!("{bin}:{path}"),
            _ => format!("{bin}:/usr/bin:/bin"),
        };
        environment.insert("PATH".into(), path);
        environment.insert("BROWSER".into(), text(root.join("browser")));
        environment.insert("MYTERM_OPEN_SOCKET".into(), text(root.join(SOCKET)));
        environment.insert("MYTERM_CONVERSATION_ID".into(), conversation.into());
    }
}

/// Ends the listening thread when the host goes.
struct ListenerStop {
    socket: PathBuf,
    thread: Option<thread::JoinHandle<()>>,
}

impl Drop for ListenerStop {
    fn drop(&mut self) {
        let woken = std::os::unix::net::UnixStream::connect(&self.socket)
            .and_then(|mut stream| stream.write_all(b"\n\n").map(|()| stream));
        // Held open until the thread has gone: macOS refuses a read timeout on a socket whose
        // peer has already left, and the listener would then skip the request to stop.
        let _wake = match woken {
            Ok(stream) => stream,
            Err(error) => {
                log_error!("Could not stop the page opening socket: {error}");
                return;
            }
        };
        // The host can be dropped from the listener's own report, which cannot join itself.
        if let Some(thread) = self.thread.take() {
            if thread.thread().id() != thread::current().id() && thread.join().is_err() {
                log_error!("The page opening socket stopped unexpectedly.");
            }
        }
    }
}

fn listen(listener: UnixListener, report: impl Fn(&str, String) -> bool) {
    for stream in listener.incoming() {
        let Ok(mut stream) = stream else {
            thread::sleep(Duration::from_millis(100));
            continue;
        };
        if let Err(error) = stream.set_read_timeout(Some(Duration::from_secs(2))) {
            log_error!("Could not read a page opening request: {error}");
            continue;
        }
        let mut lines = BufReader::new((&stream).take(8 * 1024)).lines();
        let (Some(Ok(conversation)), Some(Ok(url))) = (lines.next(), lines.next()) else {
            continue;
        };
        if conversation.is_empty() && url.is_empty() {
            return;
        }
        let web = url.starts_with("http://") || url.starts_with("https://");
        if web && url.len() <= URL_LIMIT && report(&conversation, url) {
            if let Err(error) = stream.write_all(b"ok\n") {
                log_error!("Could not answer a page opening request: {error}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn dropping_the_shims_ends_the_listener() {
        let held = Arc::new(());
        let captured = Arc::clone(&held);
        let shims = Shims::new(move |_, _| Arc::strong_count(&captured) > 0).expect("shims");
        drop(shims);
        // The listener owns the other reference until its thread has ended.
        assert_eq!(Arc::strong_count(&held), 1);
    }
}
