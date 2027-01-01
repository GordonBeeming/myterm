//! The account commands a person or the Mac app runs: `myterm-server enrollment <command>
//! <account-dir>`. Each prints one JSON object, and each can be run again after an interruption.

mod approve;
mod channel;
mod conversations;
mod create;
mod devices;
mod enroll;
mod join;
mod layout;
mod notify;
mod relay;

pub use notify::pull_membership;

use super::command::{existing_binding, AccountBinding};
use super::relay_location::{valid_relay_account_id, valid_relay_origin};
use super::statements::decode;
use super::storage::{
    install_json, install_once, prepare_state_directory, read, read_bounded, read_json,
    replace_json, signing_key, validate_state_directory,
};
use super::{AccountGenesis, Authority, Error, SigningIdentity};
use ed25519_dalek::SigningKey;
use serde::{Deserialize, Serialize};
use std::ffi::OsString;
use std::fs::{File, OpenOptions, TryLockError};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

const RECORD: &str = "account.json";
const FOUNDER_KEY: &str = "founder-signing.key";
const SERVER_DIRECTORY: &str = "server";
const LOCK: &str = "account.lock";

/// What went wrong, as the one sentence the caller shows.
#[derive(Debug)]
pub struct Failure(String);

impl Failure {
    fn new(sentence: impl Into<String>) -> Self {
        Self(sentence.into())
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for Failure {}

impl From<Error> for Failure {
    fn from(error: Error) -> Self {
        Self(error.to_string())
    }
}

impl From<io::Error> for Failure {
    fn from(error: io::Error) -> Self {
        Self(format!("Account files could not be accessed: {error}"))
    }
}

type Result<T> = std::result::Result<T, Failure>;

/// `account-dir/account.json`. The authority folder is used where it is: a second live copy of an
/// authority would fork the account.
#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Record {
    version: u8,
    #[serde(rename = "relayURL")]
    relay_url: String,
    #[serde(rename = "accountID")]
    account_id: String,
    anchor: String,
    // Absent on a server that joined: it holds neither the authority nor the founder key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    authority_directory: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    founder_key_file: Option<PathBuf>,
    server_directory: PathBuf,
    name: String,
}

impl Record {
    fn load(account: &Path) -> Result<Self> {
        match Self::find(account)? {
            Some(record) => Ok(record),
            None => Err(Failure::new("No account is set up in this folder.")),
        }
    }

    fn find(account: &Path) -> Result<Option<Self>> {
        match read_json::<Self>(&account.join(RECORD), 16 * 1024) {
            Ok(record) if record.version == 1 => Ok(Some(record)),
            Ok(_) => Err(Failure::new("This account was set up by a newer MyTerm.")),
            Err(Error::Io(error)) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn founder(&self) -> Result<SigningKey> {
        let path = self.founder_key_file.as_ref().ok_or_else(no_authority)?;
        Ok(signing_key(path, false)?)
    }

    fn authority_directory(&self) -> Result<&Path> {
        self.authority_directory.as_deref().ok_or_else(no_authority)
    }

    fn authority(&self) -> Result<(Authority, AccountBinding)> {
        let directory = self.authority_directory()?;
        let binding: AccountBinding = existing_binding(&directory.join(RECORD))?
            .ok_or_else(|| Failure::new("The account authority folder is missing."))?;
        if binding.anchor != self.anchor {
            return Err(Error::WrongAccount.into());
        }
        let signer = signing_key(&directory.join("authority-signing.key"), false)?;
        // The Mac app may hold the same database. SQLite waits for it, and the retry covers the
        // longer waits.
        let mut attempts = 0;
        loop {
            match Authority::reopen(
                &directory.join("authority"),
                &binding.genesis,
                binding.anchor.clone(),
                &signer,
            ) {
                Err(Error::Store(error)) if busy(&error) && attempts < 3 => attempts += 1,
                opened => return Ok((opened?, binding)),
            }
        }
    }
}

fn no_authority() -> Failure {
    Failure::new("This server does not hold the account authority. Run this on the server that does.")
}

fn busy(error: &rusqlite::Error) -> bool {
    matches!(
        error.sqlite_error_code(),
        Some(rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)
    )
}

/// Holds off other account commands on this folder while one changes it.
fn lock(account: &Path) -> Result<File> {
    let file = lock_file(account)?;
    file.lock()?;
    Ok(file)
}

/// The same lock, or nothing while a command holds it.
fn try_lock(account: &Path) -> Result<Option<File>> {
    let file = lock_file(account)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(error)) => Err(error.into()),
    }
}

fn lock_file(account: &Path) -> Result<File> {
    prepare_state_directory(account)?;
    Ok(OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(account.join(LOCK))?)
}

fn origin(url: &str) -> Result<String> {
    let origin = url.strip_suffix('/').unwrap_or(url);
    if !valid_relay_origin(origin) {
        return Err(Failure::new(
            "The relay address must be an https address without a port or path.",
        ));
    }
    Ok(origin.to_owned())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Adoption {
    #[serde(rename = "relayURL")]
    relay_url: String,
    #[serde(rename = "accountID")]
    account_id: String,
    anchor: String,
    authority_directory: PathBuf,
    founder_seed: super::command::Secret,
    name: String,
}

/// The relay is required; a server nobody named takes this computer's name.
fn relay_and_name<'a>(options: &[&'a str]) -> Option<(&'a str, String)> {
    let (relay, name) = match *options {
        ["--relay", relay] => (relay, None),
        ["--relay", relay, "--name", name] | ["--name", name, "--relay", relay] => (relay, Some(name)),
        _ => return None,
    };
    Some((relay, name.map_or_else(computer_name, str::to_owned)))
}

/// The name a person gave this computer, where the system keeps one apart from its
/// network name, so the list on a phone reads the way they expect.
fn computer_name() -> String {
    let given = cfg!(target_os = "macos")
        .then(|| std::process::Command::new("/usr/sbin/scutil").args(["--get", "ComputerName"]).output())
        .and_then(std::result::Result::ok)
        .filter(|output| output.status.success())
        .and_then(|output| String::from_utf8(output.stdout).ok());
    usable_name(given.or_else(host_name).as_deref().unwrap_or_default())
}

fn host_name() -> Option<String> {
    let mut buffer = [0_u8; 256];
    // SAFETY: the pointer and length describe the whole buffer.
    if unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } != 0 {
        return None;
    }
    let end = buffer.iter().position(|byte| *byte == 0).unwrap_or(buffer.len());
    String::from_utf8(buffer[..end].to_vec()).ok()
}

/// Cut and cleaned to what an account accepts as a name.
fn usable_name(name: &str) -> String {
    let mut kept = String::new();
    for character in name.trim().chars().filter(|character| !character.is_control()) {
        if kept.len() + character.len_utf8() > 160 {
            break;
        }
        kept.push(character);
    }
    if kept.trim().is_empty() { "Server".to_owned() } else { kept }
}

#[cfg(test)]
mod name_tests {
    use super::{relay_and_name, usable_name};

    #[test]
    fn a_server_nobody_named_still_has_a_name_the_account_accepts() {
        let (relay, name) = relay_and_name(&["--relay", "https://relay.example"]).unwrap();
        assert_eq!(relay, "https://relay.example");
        assert_eq!(name, usable_name(&name));
        assert_eq!(usable_name(" \n"), "Server");
        assert_eq!(usable_name(&"é".repeat(200)).len(), 160);
        assert!(relay_and_name(&["--name", "only"]).is_none());
    }
}

fn adopt(account: &Path, input: Adoption) -> Result<serde_json::Value> {
    let relay_url = origin(&input.relay_url)?;
    let account_id = input.account_id.to_ascii_lowercase();
    if !valid_relay_account_id(&account_id) {
        return Err(Failure::new("The relay account identifier is not valid."));
    }
    super::EnrollmentRequest::validate_name(&input.name)?;
    if !input.authority_directory.is_absolute() {
        return Err(Failure::new("The authority folder must be an absolute path."));
    }
    validate_state_directory(&input.authority_directory)?;
    let seed = Zeroizing::new(decode::<32>(input.founder_seed.text())?);
    let founder = SigningKey::from_bytes(&seed);
    let _lock = lock(account)?;
    let account = account.canonicalize()?;
    let record = Record {
        version: 1,
        relay_url,
        account_id,
        anchor: input.anchor,
        authority_directory: Some(input.authority_directory),
        founder_key_file: Some(account.join(FOUNDER_KEY)),
        server_directory: account.join(SERVER_DIRECTORY),
        name: input.name,
    };
    let (authority, binding) = record.authority()?;
    let genesis: AccountGenesis = binding.genesis.read().map_err(Failure::from)?;
    if AccountGenesis::anchor(&binding.genesis)? != record.anchor
        || genesis.first_client != SigningIdentity::from_key(&founder)
    {
        return Err(Failure::new("The founder key does not belong to this account."));
    }
    if let Some(receipt) = authority.relay_location()? {
        let location: super::RelayLocation = receipt.read()?;
        if location.relay_origin != record.relay_url || location.relay_account_id != record.account_id {
            return Err(Failure::new("This account already uses a different relay."));
        }
    }
    if let Some(existing) = Record::find(&account)? {
        if existing.anchor != record.anchor
            || existing.account_id != record.account_id
            || existing.relay_url != record.relay_url
            || existing.authority_directory != record.authority_directory
        {
            return Err(Failure::new("Another account is already set up in this folder."));
        }
    }
    install_key(&account.join(FOUNDER_KEY), &founder)?;
    match install_json(&account.join(RECORD), &record) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            replace_json(&account.join(RECORD), &record)?
        }
        result => result?,
    }
    status(&account)
}

fn install_key(path: &Path, key: &SigningKey) -> Result<()> {
    match install_once(path, &Zeroizing::new(key.to_bytes())[..]) {
        Err(Error::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
            if *Zeroizing::new(read(path, 32)?) != key.to_bytes() {
                return Err(Error::IdentityConflict.into());
            }
            Ok(())
        }
        result => Ok(result?),
    }
}

fn status(account: &Path) -> Result<serde_json::Value> {
    let Some(record) = Record::find(account)? else {
        return Ok(serde_json::json!({
            "state": "signed-out", "relayURL": null, "serverEndpointID": null, "name": null,
        }));
    };
    let ready = enroll::ready_endpoint(&record)?;
    Ok(serde_json::json!({
        "state": if ready.is_some() { "ready" } else { "enrolling" },
        "relayURL": record.relay_url,
        "serverEndpointID": ready,
        "name": record.name,
    }))
}

const COMMANDS: [&str; 9] = [
    "conversations",
    "join-account",
    "adopt-account",
    "create-account",
    "enroll-self",
    "approve",
    "devices",
    "remove-device",
    "status",
];

/// Reads the inbox once, as a running server does every half minute, so tests need not run one.
const PULL_INBOX: &str = "pull-inbox";

pub fn handles(command: &str) -> bool {
    COMMANDS.contains(&command) || (!cfg!(feature = "production") && command == PULL_INBOX)
}

pub fn run(command: &str, arguments: &[OsString]) -> Result<()> {
    let usage = || {
        Failure::new(match command {
            "create-account" => "Usage: myterm-server enrollment create-account <account-dir> --relay <url> [--name <name>]",
            "join-account" => "Usage: myterm-server enrollment join-account <account-dir> --relay <url> [--name <name>] [--session-stdin]",
            "approve" => "Usage: myterm-server enrollment approve <account-dir> <request-id> (code on stdin)",
            "conversations" => "Usage: myterm-server enrollment conversations <account-dir> on|off",
            "remove-device" => "Usage: myterm-server enrollment remove-device <account-dir> <endpoint-id>",
            _ => "Usage: myterm-server enrollment <command> <account-dir>",
        })
    };
    let (directory, rest) = arguments.split_first().ok_or_else(usage)?;
    let directory = Path::new(directory);
    let rest = rest
        .iter()
        .map(|argument| argument.to_str().ok_or_else(usage))
        .collect::<Result<Vec<_>>>()?;
    let result = match (command, rest.as_slice()) {
        ("adopt-account", []) => {
            let bytes = Zeroizing::new(read_bounded(io::stdin().lock(), 16 * 1024)?);
            let input = serde_json::from_slice(&bytes)
                .map_err(|_| Failure::new("The account details on stdin are not valid."))?;
            adopt(directory, input)?
        }
        ("create-account", options) => {
            let (relay, name) = relay_and_name(options).ok_or_else(usage)?;
            create::create(directory, relay, &name)?
        }
        ("join-account", options) => {
            // For a caller that has just signed in itself, so a person signs in once.
            let given = options.contains(&"--session-stdin");
            let options: Vec<&str> =
                options.iter().copied().filter(|option| *option != "--session-stdin").collect();
            let (relay, name) = relay_and_name(&options).ok_or_else(usage)?;
            join::join(directory, relay, &name, given)?
        }
        ("enroll-self", []) => enroll::enroll(directory)?,
        ("approve", [request]) => approve::approve(directory, request)?,
        ("devices", []) => devices::list(directory)?,
        ("remove-device", [endpoint]) => devices::remove(directory, endpoint)?,
        ("conversations", ["on"]) => conversations::set(directory, true)?,
        ("conversations", ["off"]) => conversations::set(directory, false)?,
        ("status", []) => status(directory)?,
        (PULL_INBOX, []) if !cfg!(feature = "production") => {
            let relay_state = Record::load(directory)?.server_directory;
            serde_json::json!({ "changed": pull_membership(&relay_state)? })
        }
        _ => return Err(usage()),
    };
    if matches!(command, "create-account" | "join-account" | "enroll-self") {
        conversations::on_unless_turned_off(directory)?;
    }
    if matches!(command, "create-account" | "join-account" | "enroll-self" | "remove-device") {
        // Not a reason to fail what has been done: the running server tries again.
        if let Err(failure) = layout::publish(directory) {
            log_error!("This server is not yet in the account's server list: {failure}");
        }
    }
    print(&result)
}

/// One JSON object on its own line.
fn print(value: &serde_json::Value) -> Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, value).map_err(io::Error::from)?;
    output.write_all(b"\n")?;
    Ok(output.flush()?)
}
