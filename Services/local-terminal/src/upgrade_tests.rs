//! An update of a whole server, run by launchd as the Mac app has it: the programs of two
//! releases, each signed, and one service definition after the other. script/test_server_upgrade.sh
//! prepares it.

use super::handover_tests::{ask, parent};
use super::mover_tests::{rows_of, runs, shell_now, Client};
use super::*;
use crate::server::session_text;
use std::collections::BTreeMap;
use std::path::Path;
use std::process::Command;
use std::time::Instant;

type Id = [u8; 16];

/// The job of a test, which no other job shares a name with.
struct Job {
    label: String,
    definition: PathBuf,
    path: PathBuf,
    home: PathBuf,
}

impl Job {
    fn target(&self) -> String {
        format!("gui/{}/{}", unsafe { libc::getuid() }, self.label)
    }

    fn launchctl(arguments: &[&str]) -> io::Result<String> {
        let output = Command::new("/bin/launchctl").args(arguments).output()?;
        if !output.status.success() {
            let error = String::from_utf8_lossy(&output.stderr).into_owned();
            return Err(io::Error::other(format!("launchctl {arguments:?}: {error}")));
        }
        Ok(String::from_utf8_lossy(&output.stdout).into_owned())
    }

    /// What the app does with a server of another release than the one that runs.
    fn run(&self, server: &Path) -> io::Result<()> {
        // As the app writes it, apart from HOME, which keeps the test out of this account's own.
        let definition = serde_json::json!({
            "Label": self.label,
            "ProgramArguments": [server, self.path],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "StandardErrorPath": self.path.with_file_name("service.stderr"),
            "EnvironmentVariables": {
                "MYTERM_RESTORE_DIRECTORY": self.home.join("restore-state"),
                "HOME": self.home,
            },
        });
        fs::write(&self.definition, definition.to_string())?;
        let converted = Command::new("/usr/bin/plutil")
            .args(["-convert", "xml1"])
            .arg(&self.definition)
            .status()?;
        assert!(converted.success());
        if Self::launchctl(&["print", &self.target()]).is_ok() {
            Self::launchctl(&["bootout", &self.target()])?;
        }
        let domain = format!("gui/{}", unsafe { libc::getuid() });
        let definition = self.definition.to_string_lossy();
        let deadline = Instant::now() + Duration::from_secs(20);
        // launchd refuses for a moment after the last one has left.
        while let Err(error) = Self::launchctl(&["bootstrap", &domain, &definition]) {
            if Instant::now() > deadline {
                return Err(error);
            }
            thread::sleep(Duration::from_millis(200));
        }
        Ok(())
    }

    fn pid(&self) -> Option<u32> {
        let printed = Self::launchctl(&["print", &self.target()]).ok()?;
        let line = printed.lines().find_map(|line| line.trim().strip_prefix("pid = "))?;
        line.parse().ok()
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        if let Err(error) = Self::launchctl(&["bootout", &self.target()]) {
            eprintln!("The test's job could not be removed: {error}");
        }
    }
}

fn wait_until(what: &str, limit: Duration, mut check: impl FnMut() -> bool) {
    let deadline = Instant::now() + limit;
    while !check() {
        assert!(Instant::now() < deadline, "timed out waiting until {what}");
        thread::sleep(Duration::from_millis(500));
    }
}

fn start_of(variable: &str) -> io::Result<PathBuf> {
    std::env::var_os(variable)
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::other(format!("{variable} is required")))
}

/// Gives the sessions that are still with the earlier owner an empty line that the frontend sees.
fn touch(path: &Path, shells: &BTreeMap<Id, u32>, prompts: &[Id], agents: &[Id]) -> io::Result<()> {
    let waits = |id: &&Id| shell_now(path, **id) == Some(shells[*id]);
    for id in prompts.iter().filter(waits) {
        Client::attach(path, *id)?.run("true")?;
    }
    for id in agents.iter().filter(waits) {
        let mut client = Client::attach(path, *id)?;
        client.enter(b"hello\r")?;
        client.until("answered hello")?;
    }
    Ok(())
}

/// Ends the frontend while sessions move, and has launchd start it again.
fn end_it(job: &Job, round: u32) -> io::Result<()> {
    // They begin to move after 30 seconds of quiet, and each takes a second or two.
    thread::sleep(Duration::from_millis(30_000 + u64::from(round % 9) * 710));
    let pid = job.pid().ok_or_else(|| io::Error::other("the frontend is not running"))?;
    let pid = libc::pid_t::try_from(pid).map_err(io::Error::other)?;
    let moves = || {
        fs::read_to_string(job.home.join("restore-state/owners.json"))
            .map(|ledger| ledger.contains("\"step\""))
    };
    // Every other time in the middle of a move, at a point in it that differs.
    let deadline = Instant::now() + Duration::from_secs(8);
    while round % 2 == 1 && !moves()? && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(1));
    }
    thread::sleep(Duration::from_millis(u64::from(round) * 11));
    let moving = moves()?;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGKILL) }, 0);
    println!("killed frontend {pid} {}", if moving { "in the middle of a move" } else { "between moves" });
    wait_until("the killed frontend is gone", Duration::from_secs(10), || job.pid().is_none());
    Job::launchctl(&["kickstart", &job.target()]).map(|_| ())
}

#[test]
#[ignore = "script/test_server_upgrade.sh gives it two signed servers and a folder"]
fn a_server_of_an_earlier_release_is_updated_in_place() -> io::Result<()> {
    let (old, new) = (start_of("MYTERM_TEST_OLD_SERVER")?, start_of("MYTERM_TEST_NEW_SERVER")?);
    let root = start_of("MYTERM_TEST_UPGRADE_FOLDER")?;
    let kills: u32 = std::env::var("MYTERM_TEST_UPGRADE_KILLS")
        .map_or(Ok(0), |kills| kills.parse())
        .map_err(io::Error::other)?;
    let path = root.join("terminal.sock");
    let job = Job {
        label: std::env::var("MYTERM_TEST_UPGRADE_LABEL").map_err(io::Error::other)?,
        definition: root.join("service.plist"),
        path: path.clone(),
        home: root.join("home"),
    };
    fs::create_dir_all(&job.home)?;
    job.run(&old)?;

    let many = |from: u8, count: u8| (from..from + count).map(|id| [id; 16]).collect::<Vec<Id>>();
    let (prompts, agents, working) = (many(1, 8), many(21, 8), many(41, 4));
    let (servers, drafts, beside) = (many(61, 2), many(71, 1), many(81, 1));
    let mut shells = BTreeMap::new();
    for id in &prompts {
        let mut client = Client::launch(&path, *id)?;
        client.run(&format!("echo prompt {}", id[0]))?;
        shells.insert(*id, client.shell);
    }
    for id in agents.iter().chain(&working) {
        let mut client = Client::launch(&path, *id)?;
        client.start_agent(&path, *id, &format!("a{}", id[0]))?;
        shells.insert(*id, client.shell);
    }
    for id in &servers {
        let mut client = Client::launch(&path, *id)?;
        client.enter(b"tail -f /dev/null\r")?;
        client.until("7339;busy")?;
        shells.insert(*id, client.shell);
    }
    for id in &drafts {
        let mut client = Client::launch(&path, *id)?;
        client.run("true")?;
        client.enter(b"echo half")?;
        client.until("half")?;
        shells.insert(*id, client.shell);
    }
    for id in &beside {
        let mut client = Client::launch(&path, *id)?;
        client.run("tail -f /dev/null &")?;
        shells.insert(*id, client.shell);
    }
    for id in &working {
        let mut client = Client::attach(&path, *id)?;
        client.enter(b"long\r")?;
        client.until("event=working")?;
    }
    let old_owner = parent(shells[&prompts[0]])?;
    assert!(shells.values().all(|shell| parent(*shell).is_ok_and(|owner| owner == old_owner)));
    // Nobody supervises it: the frontend that started it has left it behind before.
    assert_ne!(Some(old_owner), job.pid());
    println!("{} sessions with the earlier owner {old_owner}, frontend {:?}", shells.len(), job.pid());

    let updating = Instant::now();
    job.run(&new)?;
    for (id, shell) in &shells {
        assert_eq!(shell_now(&path, *id), Some(*shell), "{} is not as it was", id[0]);
    }
    println!("updated, and every session answers after {:?}", updating.elapsed());
    assert_eq!(parent(old_owner)?, 1, "launchd looks after it");

    let moving = Instant::now();
    touch(&path, &shells, &prompts, &agents)?;
    for round in 0..kills {
        end_it(&job, round)?;
        touch(&path, &shells, &prompts, &agents)?;
    }
    let idle: Vec<Id> = prompts.iter().chain(&agents).copied().collect();
    let moved = |ids: &[Id]| {
        ids.iter()
            .filter(|id| shell_now(&path, **id).is_some_and(|shell| shell != shells[*id]))
            .count()
    };
    let mut seen = 0;
    wait_until("the idle sessions have moved", Duration::from_secs(900), || {
        // Looks are clients that come and go, which a move waits for.
        thread::sleep(Duration::from_secs(5));
        let now = moved(&idle);
        if now != seen {
            seen = now;
            println!("{now} moved after {:?}", moving.elapsed());
        }
        now == idle.len()
    });
    let stay: Vec<Id> = working.iter().chain(&servers).chain(&drafts).chain(&beside).copied().collect();
    for id in &stay {
        assert_eq!(shell_now(&path, *id), Some(shells[id]), "{} was not left alone", id[0]);
    }
    let new_owner = parent(shell_now(&path, prompts[0]).ok_or(io::ErrorKind::NotFound)?)?;
    assert_ne!(new_owner, old_owner);
    for id in &idle {
        let shell = shell_now(&path, *id).ok_or(io::ErrorKind::NotFound)?;
        assert_eq!(parent(shell)?, new_owner);
        assert!(!process_is_running(shells[id]), "the shell of {} still runs", id[0]);
    }
    for id in &prompts {
        let shown = Client::attach(&path, *id)?.seen;
        let text = format!("prompt {}", id[0]);
        assert!(String::from_utf8_lossy(&shown).contains(&text), "{} lost its screen", id[0]);
    }

    // What was at work has worked all along, and goes once it is done.
    fs::write(path.with_file_name("gate"), b"")?;
    for id in &working {
        // The earlier owner cannot say whether more was typed before the update, and the line that
        // is sent now settles it.
        let mut client = Client::attach(&path, *id)?;
        client.enter(b"more\r")?;
        client.until("answered more")?;
    }
    for id in &servers {
        let mut client = Client::attach(&path, *id)?;
        client.enter(b"\x03")?;
        client.until("7339;prompt")?;
        client.run("true")?;
    }
    let (kind, reply) = ask(
        &path,
        60,
        serde_json::json!({ "sessions": [session_text(drafts[0]), session_text(beside[0])] })
            .to_string()
            .as_bytes(),
    )?;
    let told: serde_json::Value = serde_json::from_slice(&reply)?;
    assert_eq!(kind, 0x93);
    assert_eq!(
        told["sessions"],
        serde_json::json!([
            { "id": session_text(drafts[0]) },
            { "id": session_text(beside[0]), "staying": "backgroundJobs" },
        ])
    );
    let last: Vec<Id> = working.iter().chain(&servers).chain(&drafts).copied().collect();
    wait_until("the busy sessions have moved", Duration::from_secs(400), || {
        thread::sleep(Duration::from_secs(5));
        let left: Vec<u8> = last
            .iter()
            .filter(|id| shell_now(&path, **id).is_none_or(|shell| shell == shells[*id]))
            .map(|id| id[0])
            .collect();
        println!("still with the earlier owner: {left:?}");
        left.is_empty()
    });
    assert!(process_is_running(old_owner), "it left with a session");
    let mut client = Client::attach(&path, beside[0])?;
    assert_eq!(client.shell, shells[&beside[0]]);
    client.run("kill %1; wait")?;
    client.run("true")?;
    wait_until("the last session has moved", Duration::from_secs(120), || {
        thread::sleep(Duration::from_secs(5));
        moved(&beside) == 1
    });
    wait_until("the earlier owner has left by itself", Duration::from_secs(60), || {
        !process_is_running(old_owner)
    });

    thread::sleep(Duration::from_secs(3));
    let runs = runs(&path)?;
    for id in agents.iter().chain(&working) {
        let name = format!("a{}", id[0]);
        let of_it: Vec<_> = runs.iter().filter(|run| run.0 == name).collect();
        let alive = of_it.iter().filter(|run| process_is_running(run.1)).count();
        assert_eq!((of_it.len(), alive), (2, 1), "{name}: {of_it:?}");
        let mut client = Client::attach(&path, *id)?;
        client.enter(b"again\r")?;
        client.until("answered again")?;
    }
    let written = fs::read_to_string(job.home.join("restore-state/owners.json"))?;
    assert!(written.contains("\"moves\":[]"), "{written}");
    if std::env::var("MYTERM_TEST_UPGRADE_BACK").is_ok_and(|back| back == "1") {
        let everyone: Vec<Id> = shells.keys().copied().collect();
        go_back(&job, (&old, &new), &everyone, &agents)?;
    }
    println!("UPGRADE complete after {:?}", updating.elapsed());
    Ok(())
}

/// Processor time a process has used so far.
fn used(pid: u32) -> io::Result<Duration> {
    // SAFETY: every field of the structure may be zero.
    let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
    let pid = libc::c_int::try_from(pid).map_err(io::Error::other)?;
    // SAFETY: the structure is the one this flavour fills.
    let read = unsafe { libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V2, (&raw mut info).cast()) };
    if read != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut base = libc::mach_timebase_info { numer: 0, denom: 0 };
    // SAFETY: it writes the two fields.
    assert_eq!(unsafe { libc::mach_timebase_info(&mut base) }, 0);
    let ticks = info.ri_user_time + info.ri_system_time;
    Ok(Duration::from_nanos(ticks * u64::from(base.numer) / u64::from(base.denom)))
}

/// Says what a server costs while 30 sessions stay with the earlier owner, all quiet and then with
/// two that print. The earlier release is measured first, with the same sessions.
#[test]
#[ignore = "script/test_server_upgrade.sh gives it two signed servers and a folder"]
fn a_server_that_waits_for_busy_sessions_costs_little() -> io::Result<()> {
    let root = start_of("MYTERM_TEST_UPGRADE_FOLDER")?;
    let job = Job {
        label: std::env::var("MYTERM_TEST_UPGRADE_LABEL").map_err(io::Error::other)?,
        definition: root.join("service.plist"),
        path: root.join("terminal.sock"),
        home: root.join("home"),
    };
    fs::create_dir_all(&job.home)?;
    job.run(&start_of("MYTERM_TEST_OLD_SERVER")?)?;
    let flag = root.join("print");
    let mut shells = Vec::new();
    for id in 1..=30 {
        let mut client = Client::launch(&job.path, [id; 16])?;
        if id > 20 {
            // Idle, and looked at closely each time, because how it was started holds it back.
            let words = format!("a{id} --dangerously-skip-permissions");
            client.start_agent(&job.path, [id; 16], &words)?;
            shells.push(client.shell);
            continue;
        }
        let command = match id {
            1 | 2 => format!("while :; do [ -e {} ] && seq 50; sleep 0.05; done", flag.display()),
            _ => "tail -f /dev/null".to_owned(),
        };
        client.enter(format!("{command}\r").as_bytes())?;
        client.until("7339;busy")?;
        shells.push(client.shell);
    }
    let measure = |release: &str| -> io::Result<()> {
        for prints in [false, true] {
            if prints {
                fs::write(&flag, b"")?;
            }
            thread::sleep(Duration::from_secs(15));
            let mut processes = owners_running(&job)?;
            processes.push(job.pid().ok_or_else(|| io::Error::other("no frontend runs"))?);
            let before = processes.iter().map(|pid| used(*pid)).collect::<io::Result<Vec<_>>>()?;
            thread::sleep(Duration::from_secs(60));
            for (pid, before) in processes.iter().zip(before) {
                let share = (used(*pid)? - before).as_secs_f64() / 60.0 * 100.0;
                let role = if Some(*pid) == job.pid() { "frontend" } else { "owner" };
                println!("COST {release} prints={prints} {role} {pid}: {share:.2}% of a core");
            }
        }
        fs::remove_file(&flag)
    };
    measure("earlier")?;
    job.run(&start_of("MYTERM_TEST_NEW_SERVER")?)?;
    let first = shell_now(&job.path, [1; 16]);
    assert_eq!(first, Some(shells[0]));
    // Gives this release an owner of its own beside the earlier one.
    let _ours = Client::launch(&job.path, [99; 16])?;
    thread::sleep(Duration::from_secs(5));
    for id in 21..=30 {
        let mut client = Client::attach(&job.path, [id; 16])?;
        client.enter(b"hello\r")?;
        client.until("answered hello")?;
    }
    // Until they have been quiet for long enough to move.
    thread::sleep(Duration::from_secs(40));
    let request = [&[9; 16][..], br#"{"action":"status"}"#].concat();
    let status: serde_json::Value = serde_json::from_slice(&ask(&job.path, 23, &request)?.1)?;
    let held = status["held"].as_array().into_iter().flatten();
    let by_start = held.filter(|held| held["staying"] == "permissionMode").count();
    assert_eq!((by_start, &status["heldTotal"]), (10, &30.into()), "{status}");
    measure("this")?;
    for (id, shell) in (1..=30).zip(&shells) {
        assert_eq!(shell_now(&job.path, [id; 16]), Some(*shell), "{id} did not stay");
    }
    println!("UPGRADE complete");
    Ok(())
}

/// The session owners of this test, by their arguments.
fn owners_running(job: &Job) -> io::Result<Vec<u32>> {
    let listed = Command::new("/bin/ps").args(["-axww", "-o", "pid=,command="]).output()?;
    let path = job.path.to_string_lossy().into_owned();
    Ok(String::from_utf8_lossy(&listed.stdout)
        .lines()
        .filter(|line| line.contains(" session-owner") && line.contains(&path))
        .filter_map(|line| line.split_whitespace().next()?.parse().ok())
        .collect())
}

/// Goes back to the earlier release once its owner has left, and then to this one again. Each has to
/// reach every terminal where it runs, and neither may start an owner or a shell beside it.
fn go_back(job: &Job, (old, new): (&Path, &Path), everyone: &[Id], agents: &[Id]) -> io::Result<()> {
    let mut before = BTreeMap::new();
    for id in everyone {
        let client = Client::attach(&job.path, *id)?;
        before.insert(*id, (client.shell, rows_of(&client.checkpoint)?));
    }
    let agents_before: Vec<u32> = runs(&job.path)?
        .iter()
        .map(|run| run.1)
        .filter(|pid| process_is_running(*pid))
        .collect();
    let owners = owners_running(job)?;
    println!("BACK: owners {owners:?}, {} sessions, {} agents", before.len(), agents_before.len());
    assert_eq!(owners.len(), 1);
    let unharmed = |when: &str| -> io::Result<()> {
        assert_eq!(owners_running(job)?, owners, "{when}: another owner was started, or this one left");
        for (id, (shell, _)) in &before {
            assert!(process_is_running(*shell), "{when}: the shell of {} has gone", id[0]);
        }
        assert!(agents_before.iter().all(|pid| process_is_running(*pid)), "{when}: an agent has gone");
        Ok(())
    };

    // Long enough for that release to look for its owner and to give up on it, and again after its
    // frontend was started anew.
    let watch = |when: &str| -> io::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(12);
        while Instant::now() < deadline {
            unharmed(when)?;
            thread::sleep(Duration::from_millis(100));
        }
        Ok(())
    };
    // What a person sees of each, and that it is the one that has run all along.
    let same = |when: &str, text: &str| -> io::Result<()> {
        // The sessions come after a byte of its own.
        let (_, listed) = ask(&job.path, 20, &[])?;
        let listed = listed.get(1..).unwrap_or_default().chunks_exact(16);
        let mut listed: Vec<Id> =
            listed.map(|id| <Id>::try_from(id).map_err(io::Error::other)).collect::<Result<_, _>>()?;
        listed.sort_unstable();
        assert_eq!(listed, before.keys().copied().collect::<Vec<_>>(), "{when}: another list");
        for (id, (shell, rows)) in &before {
            let client = Client::attach(&job.path, *id)?;
            assert_eq!(client.shell, *shell, "{when}: {} is another shell", id[0]);
            if !agents.contains(id) {
                assert!(rows_of(&client.checkpoint)? == *rows, "{when}: {} shows something else", id[0]);
            }
        }
        for id in agents {
            let mut client = Client::attach(&job.path, *id)?;
            client.enter(format!("{text}\r").as_bytes())?;
            client.until(&format!("answered {text}"))?;
        }
        Ok(())
    };

    job.run(old)?;
    watch("with the earlier release")?;
    same("with the earlier release", "earlier")?;
    let started_again = Client::launch(&job.path, everyone[0]);
    assert!(started_again.is_err(), "the earlier release started a terminal a second time");
    let frontend = job.pid().ok_or_else(|| io::Error::other("the earlier frontend is not running"))?;
    let frontend = libc::pid_t::try_from(frontend).map_err(io::Error::other)?;
    assert_eq!(unsafe { libc::kill(frontend, libc::SIGKILL) }, 0);
    wait_until("the killed frontend is gone", Duration::from_secs(10), || job.pid().is_none());
    Job::launchctl(&["kickstart", &job.target()])?;
    watch("with the earlier release started again")?;
    same("with the earlier release started again", "restarted")?;
    println!("BACK: the earlier release reached all {} sessions", before.len());

    job.run(new)?;
    watch("with this release again")?;
    same("with this release again", "back")?;
    unharmed("at the end")?;
    println!("BACK complete");
    Ok(())
}
