//! Shells that the server starts for a client on another device, which brings no start-up files.

use super::*;
use crate::shell_integration::ShellIntegration;
use std::ffi::OsString;

const PROMPT: &str = "\x1b]7339;prompt\x07";

/// A person's home with every start-up file, each of which writes down that it ran.
fn home(directory: &TestDirectory, files: &str) -> io::Result<PathBuf> {
    let home = directory.0.join("home");
    let files = home.join(files);
    fs::create_dir_all(&files)?;
    for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
        fs::write(files.join(name), format!("echo {name} >> \"$HOME/order\"\n"))?;
    }
    Ok(home)
}

fn order(home: &Path) -> Vec<String> {
    stored(&home.join("order")).lines().map(str::to_owned).collect()
}

fn owner(directory: &TestDirectory, name: &str, shell: &str, restore: bool) -> io::Result<Owner> {
    let path = directory.0.join(name);
    let account = Shell::for_test_account(shell.into(), directory.0.join("home"));
    let server = Server::bind(&path, |_| Ok(()), account)?
        .with_restore_store(directory.0.join("restore.json"))
        // Each owner has a run folder of its own, as owners side by side do.
        .with_run_directory(directory.0.join(format!("run-{name}")))
        .with_restore_timing(fast_timing());
    Owner::run(path, server, restore)
}

/// What a phone sends: nothing that belongs to the server's computer.
fn phone(owner: &Owner, settings: serde_json::Value) -> io::Result<UnixStream> {
    let mut socket = owner.connect()?;
    let mut payload = [SESSION, CLIENT].concat();
    payload.extend(serde_json::to_vec(&settings)?);
    send(&mut socket, LAUNCH, &payload)?;
    expect_ready(&mut socket)?;
    Ok(socket)
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_terminal_from_a_phone_reports_its_empty_prompt_and_reads_every_startup_file_once() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory, "")?;
    let owner = owner(&directory, "first", "/bin/zsh", false)?;
    let mut terminal = phone(&owner, serde_json::json!({}))?;
    read_until(&mut terminal, PROMPT)?;
    assert_eq!(order(&home), [".zshenv", ".zprofile", ".zshrc", ".zlogin"]);

    fs::remove_file(home.join("order"))?;
    send(&mut terminal, 3, b"zsh -i -c 'echo nested-$((20+22))'; echo \"<${ZDOTDIR:-none}>\"\n")?;
    let seen = read_until(&mut terminal, PROMPT)?;
    assert!(seen.contains("\x1b]7339;busy\x07"), "{seen}");
    assert!(seen.contains("nested-42"), "{seen}");
    assert_eq!(order(&home), [".zshenv", ".zshrc"], "the shell inside reads them once too");
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_persons_own_zdotdir_still_takes_effect() -> io::Result<()> {
    // Named by the client's environment, and by the person's own .zshenv.
    for by_environment in [true, false] {
        let directory = TestDirectory::new()?;
        let home = home(&directory, "own")?;
        let own = home.join("own");
        let mut settings = serde_json::json!({});
        if by_environment {
            settings["environment"] =
                serde_json::json!({"HOME": home, "PATH": "/usr/bin:/bin", "ZDOTDIR": own});
        } else {
            fs::write(home.join(".zshenv"), "ZDOTDIR=$HOME/own\necho outer >> \"$HOME/order\"\n")?;
        }
        let owner = owner(&directory, "first", "/bin/zsh", false)?;
        let mut terminal = phone(&owner, settings)?;
        read_until(&mut terminal, PROMPT)?;
        let first = if by_environment { ".zshenv" } else { "outer" };
        assert_eq!(order(&home), [first, ".zprofile", ".zshrc", ".zlogin"]);
    }
    Ok(())
}

fn resumes_after_a_restart(shell: &str) -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory, "")?;
    {
        let owner = owner(&directory, "first", shell, false)?;
        let _terminal = phone(&owner, serde_json::json!({}))?;
        let settings = serde_json::json!({
            "command": "echo resumed-by-$USER",
            "directory": home,
        });
        assert_eq!(set_restore(&owner, &settings.to_string())?, b"Terminal restore saved");
        let store = directory.0.join("restore.json");
        wait_for("the command to reach disk", || stored(&store).contains("resumed-"));
        assert!(!stored(&store).contains("ZDOTDIR"), "the next owner has files of its own");
    }
    fs::remove_dir_all(directory.0.join("run-first"))?;
    let owner = owner(&directory, "second", shell, true)?;
    let mut terminal = attach(&owner)?;
    expect_ready(&mut terminal)?;
    // The shell still has the server's environment, as the first one did.
    let user = std::env::var("USER").map_err(io::Error::other)?;
    read_until(&mut terminal, &format!("resumed-by-{user}"))?;
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_in_zsh_resumes_after_a_server_restart() -> io::Result<()> {
    resumes_after_a_restart("/bin/zsh")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_in_bash_resumes_after_a_server_restart() -> io::Result<()> {
    resumes_after_a_restart("/bin/bash")
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn an_agent_in_fish_resumes_after_a_server_restart() -> io::Result<()> {
    let installed = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
        .into_iter()
        .find(|path| Path::new(path).exists());
    match installed {
        Some(fish) => resumes_after_a_restart(fish),
        None => {
            eprintln!("fish is not installed, so this tested nothing");
            Ok(())
        }
    }
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_shell_starts_without_the_integration_when_its_files_cannot_be_written() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory, "")?;
    let owner = owner(&directory, "first", "/bin/zsh", false)?;
    let files = directory.0.join("run-first/shell-integration");
    fs::remove_dir_all(&files)?;
    fs::write(&files, "in the way")?;
    let mut terminal = phone(&owner, serde_json::json!({}))?;
    send(&mut terminal, 3, b"echo \"plain-$((20+22))\"\n")?;
    read_until(&mut terminal, "plain-42\r\n")?;
    assert_eq!(order(&home), [".zshenv", ".zprofile", ".zshrc", ".zlogin"]);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn files_that_went_missing_are_put_back_for_the_next_shell() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory, "")?;
    let owner = owner(&directory, "first", "/bin/zsh", false)?;
    fs::remove_dir_all(directory.0.join("run-first/shell-integration"))?;
    fs::create_dir(directory.0.join("run-first/shell-integration"))?;
    let mut terminal = phone(&owner, serde_json::json!({}))?;
    read_until(&mut terminal, PROMPT)?;
    assert_eq!(order(&home), [".zshenv", ".zprofile", ".zshrc", ".zlogin"]);
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: sessions")]
fn a_terminal_of_the_app_keeps_what_the_app_gave_it() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let home = home(&directory, "own")?;
    let owner = owner(&directory, "first", "/bin/zsh", false)?;
    let mut terminal = phone(
        &owner,
        serde_json::json!({"environment": {
            "HOME": home, "PATH": "/usr/bin:/bin", "MYTERM_PANE_ID": "the-app's",
            "MYTERM_RESOURCE_DIR": "/the/app", "ZDOTDIR": home.join("own"),
        }}),
    )?;
    send(&mut terminal, 3, b"echo \"<$MYTERM_PANE_ID|$MYTERM_RESOURCE_DIR|${ZDOTDIR##*/}>\"\n")?;
    read_until(&mut terminal, "<the-app's|/the/app|own>")?;
    Ok(())
}

#[test]
fn the_files_of_another_copy_of_myterm_are_not_taken_for_a_persons_own() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let zsh = Path::new("/bin/zsh");
    let integration = ShellIntegration::install(&directory.0.join("one"), None)?;
    let other = ShellIntegration::install(&directory.0.join("two"), None)?;
    let original = |found: PathBuf| -> io::Result<Option<OsString>> {
        let additions = integration.prepare(zsh, |name| {
            (name == "ZDOTDIR").then(|| found.clone().into_os_string())
        })?;
        Ok(additions
            .environment
            .into_iter()
            .find_map(|(name, value)| value.filter(|_| name == "MYTERM_ORIGINAL_ZDOTDIR")))
    };
    assert_eq!(original(integration.resources().join("zsh"))?, None);
    assert_eq!(original(other.resources().join("zsh"))?, None);
    assert_eq!(original("/own".into())?, Some("/own".into()));
    Ok(())
}

#[test]
fn a_bash_profile_gets_one_line_and_keeps_the_rest() -> io::Result<()> {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let directory = TestDirectory::new()?;
    let home = directory.0.join("home");
    fs::create_dir(&home)?;
    let kept = directory.0.join("dotfiles-profile");
    fs::write(&kept, "export OWN=1")?;
    fs::set_permissions(&kept, fs::Permissions::from_mode(0o640))?;
    symlink(&kept, home.join(".profile"))?;
    let integration = ShellIntegration::install(&directory.0.join("run"), Some(home.clone()))?;
    for _ in 0..2 {
        assert_eq!(integration.missing(Path::new("/bin/bash"), None), None);
    }
    let text = fs::read_to_string(&kept)?;
    assert!(text.starts_with("export OWN=1\nif [ -n"), "{text}");
    assert_eq!(text.matches("# myterm-managed-bash-startup\n").count(), 1);
    assert_eq!(fs::metadata(&kept)?.permissions().mode() & 0o777, 0o640);
    assert!(!home.join(".bash_profile").exists());
    Ok(())
}
