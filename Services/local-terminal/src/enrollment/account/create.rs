//! Creating an account from the command line: a browser sign-in that returns to this machine, then
//! the account's first keys.

use super::relay::{http, send, Endpoint, Refusal};
use super::{
    install_key, lock, origin, Failure, Record, Result, FOUNDER_KEY, RECORD, SERVER_DIRECTORY,
};
use crate::enrollment::command::{configure_authority, AccountBinding};
use crate::enrollment::storage::{
    install_json, install_once, prepare_state_directory, signing_key,
};
use crate::enrollment::{
    AccountGenesis, EnrollmentRequest, Error, RelayLocation, Signed, SigningIdentity,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use reqwest::Url;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::io::{self, BufRead, BufReader, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::path::Path;
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

/// Present until the relay has confirmed the new account.
const UNCONFIRMED: &str = "pending-genesis";
const SIGN_IN_LIMIT: Duration = Duration::from_secs(300);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Session {
    pub(super) account_id: String,
    pub(super) session: crate::enrollment::command::Secret,
}

pub(super) fn create(account: &Path, relay: &str, name: &str) -> Result<serde_json::Value> {
    let relay_url = origin(relay)?;
    EnrollmentRequest::validate_name(name)?;
    let _lock = lock(account)?;
    let account = account.canonicalize()?;
    let unconfirmed = account.join(UNCONFIRMED);
    let existing = Record::find(&account)?;
    if existing.is_some() && !unconfirmed.try_exists()? {
        return super::enroll::enroll_locked(&account);
    }
    if existing.as_ref().is_some_and(|record| record.relay_url != relay_url) {
        return Err(Failure::new("Another account is already set up in this folder."));
    }
    // Someone without an account yet needs the page that makes a passkey.
    let page = if existing.is_some() { "login" } else { "register" };
    let session = sign_in(&relay_url, page)?;
    let record = match existing {
        Some(record) if record.account_id == session.account_id => record,
        Some(_) => return Err(Failure::new("Sign in with the same account as before.")),
        None => prepare(&account, relay_url, session.account_id.clone(), name)?,
    };
    establish(&record, &session)?;
    std::fs::remove_file(unconfirmed)?;
    super::enroll::enroll_locked(&account)
}

/// Makes the founder and authority keys and the signed genesis that binds them.
fn prepare(account: &Path, relay_url: String, account_id: String, name: &str) -> Result<Record> {
    let authority_directory = account.join("authority");
    prepare_state_directory(&authority_directory)?;
    let authority = signing_key(&authority_directory.join("authority-signing.key"), true)?;
    let founder = signing_key(&account.join(FOUNDER_KEY), true)?;
    install_key(&account.join(FOUNDER_KEY), &founder)?;
    if founder.to_bytes() == authority.to_bytes() {
        return Err(Error::IdentityConflict.into());
    }
    let saved = crate::enrollment::command::existing_binding(
        &authority_directory.join("pending-account.json"),
    )?;
    let binding = match saved {
        Some(binding) => binding,
        None => {
            let genesis = Signed::sign(
                &founder,
                &AccountGenesis::new(&founder, &authority, &mut rand::rngs::OsRng),
            )?;
            AccountBinding { anchor: AccountGenesis::anchor(&genesis)?, genesis }
        }
    };
    let anchor = configure_authority(binding, &authority_directory)?;
    let record = Record {
        version: 1,
        relay_url,
        account_id,
        anchor,
        authority_directory: Some(authority_directory),
        founder_key_file: Some(account.join(FOUNDER_KEY)),
        server_directory: account.join(SERVER_DIRECTORY),
        name: name.to_owned(),
    };
    match install_once(&account.join(UNCONFIRMED), b"") {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {}
        result => result?,
    }
    install_json(&account.join(RECORD), &record)?;
    Ok(record)
}

/// Claims the relay account for this genesis.
fn establish(record: &Record, session: &Session) -> Result<()> {
    let founder = record.founder()?;
    let client = http()?;
    // Endpoint proofs name only the origin, account and anchor, which are known before a
    // location is signed.
    let location = RelayLocation {
        account: record.anchor.clone(),
        sequence: 0,
        previous: record.anchor.clone(),
        relay_origin: record.relay_url.clone(),
        relay_account_id: record.account_id.clone(),
    };
    let endpoint = Endpoint { client: &client, location: &location, key: &founder };
    let body = serde_json::json!({
        "endpointId": endpoint.id()?,
        "anchor": record.anchor,
        "signingKey": SigningIdentity::from_key(&founder),
    });
    match endpoint.act::<serde_json::Value>("genesis", &body, Some(session.session.text()))? {
        Ok(_) => Ok(()),
        // Either an earlier run got this far, or the relay account belongs to another genesis.
        // Only the first lets this founder connect.
        Err(Refusal::Status(401 | 409)) => {
            let body = serde_json::json!({ "endpointId": endpoint.id()? });
            match endpoint.act::<serde_json::Value>("connect", &body, None)? {
                Ok(_) => Ok(()),
                Err(_) => Err(Failure::new(
                    "This sign-in already has an account. Set it up from a device that is already on it.",
                )),
            }
        }
        Err(refusal) => Err(refusal.into()),
    }
}

pub(super) fn sign_in(relay_url: &str, page: &str) -> Result<Session> {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
    let port = listener.local_addr()?.port();
    let redirect = format!("http://127.0.0.1:{port}/callback");
    let secret = || URL_SAFE_NO_PAD.encode(super::enroll::random_bytes::<32>());
    let state = secret();
    let verifier = Zeroizing::new(secret());
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    let url = Url::parse_with_params(
        &format!("{relay_url}/auth/{page}"),
        [
            ("redirect_uri", redirect.as_str()),
            ("state", state.as_str()),
            ("code_challenge", challenge.as_str()),
            ("code_challenge_method", "S256"),
            ("device_kind", "host"),
        ],
    )
    .map_err(|_| Failure::new("The relay address is not valid."))?;
    // The address carries no secret: the code it returns is useless without the verifier.
    crate::write_log(&format!("Sign in to continue: {url}"));
    if browser_is_elsewhere(cfg!(target_os = "linux"), |name| std::env::var_os(name).is_some()) {
        // A browser opened here would be on a screen nobody is looking at, and the
        // address only reaches this computer's callback through a forwarded port.
        crate::write_log(&format!(
            "This is a remote or screenless session. On the computer with your browser run: \
             ssh -N -L {port}:127.0.0.1:{port} <you>@<this computer>   then open the address above."
        ));
    } else {
        open_browser(url.as_str());
    }
    let code = wait_for_code(&listener, &state)?;
    let client = http()?;
    let body = serde_json::to_vec(&serde_json::json!({
        "code": *code, "codeVerifier": *verifier, "redirectUri": redirect,
    }))
    .map_err(|_| Failure::new("The sign-in could not be encoded."))?;
    send::<Session>(client.post(format!("{relay_url}/v1/passkeys/session")), body)
        .map_err(|_| Failure::new("The relay did not accept the sign-in."))
}

fn browser_is_elsewhere(linux: bool, has: impl Fn(&str) -> bool) -> bool {
    has("SSH_CONNECTION") || (linux && !has("DISPLAY") && !has("WAYLAND_DISPLAY"))
}

/// The printed address is the fallback, so failing to open a browser is only reported.
fn open_browser(url: &str) {
    let opener = if cfg!(target_os = "macos") { "/usr/bin/open" } else { "xdg-open" };
    // Tests answer the printed address themselves.
    if !cfg!(feature = "production") && std::env::var_os("MYTERM_TEST_NO_BROWSER").is_some() {
        return;
    }
    let opened = std::process::Command::new(opener)
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status();
    if !opened.is_ok_and(|status| status.success()) {
        crate::write_log("A browser could not be opened. Open the address above yourself.");
    }
}

fn wait_for_code(listener: &TcpListener, state: &str) -> Result<Zeroizing<String>> {
    listener.set_nonblocking(true)?;
    let deadline = Instant::now() + SIGN_IN_LIMIT;
    while Instant::now() < deadline {
        match listener.accept() {
            // Anything else on this machine can connect, so a wrong request is answered and ignored.
            Ok((stream, _)) => match answer(stream, state) {
                Ok(Some(code)) => return Ok(code),
                Ok(None) => {}
                Err(error) => log_error!("A sign-in connection failed: {error}"),
            },
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(error) => return Err(error.into()),
        }
    }
    Err(Failure::new("Sign-in was not completed in time."))
}

fn answer(mut stream: TcpStream, state: &str) -> io::Result<Option<Zeroizing<String>>> {
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut line = Zeroizing::new(String::new());
    BufReader::new(io::Read::take(&stream, 4096)).read_line(&mut line)?;
    let code = callback_code(&line, state);
    let (status, text) = match code {
        Some(_) => ("200 OK", "Signed in. You can close this page and return to MyTerm."),
        None => ("404 Not Found", "This is not the MyTerm sign-in response."),
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{text}",
        text.len()
    )?;
    Ok(code)
}

fn callback_code(line: &str, state: &str) -> Option<Zeroizing<String>> {
    let target = line.strip_prefix("GET ")?.split(' ').next()?;
    let url = Url::parse(&format!("http://127.0.0.1{target}")).ok()?;
    if !target.starts_with('/') || url.path() != "/callback" {
        return None;
    }
    let single = |name: &str| {
        let mut values = url.query_pairs().filter(|(key, _)| key == name);
        let value = values.next()?.1.into_owned();
        values.next().is_none().then_some(value)
    };
    if single("state")? != state {
        return None;
    }
    single("code").filter(|code| !code.is_empty() && code.len() <= 128).map(Zeroizing::new)
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_browser_is_opened_only_where_someone_can_see_it() {
        let only = |set: &'static [&'static str]| move |name: &str| set.contains(&name);
        assert!(!super::browser_is_elsewhere(false, only(&[])));
        assert!(super::browser_is_elsewhere(false, only(&["SSH_CONNECTION"])));
        assert!(super::browser_is_elsewhere(true, only(&[])));
        assert!(!super::browser_is_elsewhere(true, only(&["DISPLAY"])));
        assert!(!super::browser_is_elsewhere(true, only(&["WAYLAND_DISPLAY"])));
    }

    use super::*;

    #[test]
    fn only_the_callback_with_this_attempts_state_gives_a_code() {
        let code = |line: &str| callback_code(line, "wanted").map(|code| code.to_string());
        assert_eq!(code("GET /callback?code=abc&state=wanted HTTP/1.1\r\n"), Some("abc".into()));
        for line in [
            "GET /callback?code=abc&state=other HTTP/1.1\r\n",
            "GET /callback?code=abc HTTP/1.1\r\n",
            "GET /callback?code=abc&code=def&state=wanted HTTP/1.1\r\n",
            "GET /elsewhere?code=abc&state=wanted HTTP/1.1\r\n",
            "POST /callback?code=abc&state=wanted HTTP/1.1\r\n",
            "GET @example.com/callback?code=abc&state=wanted HTTP/1.1\r\n",
        ] {
            assert_eq!(code(line), None, "{line}");
        }
    }
}
