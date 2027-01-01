use super::*;

const APP: &str = include_str!("../../../Sources/MyTerm/Models/AgentHooksController.swift");

fn read_json(home: &Path, relative: &str) -> Value {
    serde_json::from_slice(&fs::read(home.join(relative)).expect("the file")).expect("JSON")
}

fn put(home: &Path, relative: &str, value: &Value) {
    let path = home.join(relative);
    fs::create_dir_all(path.parent().expect("a folder")).expect("the folder");
    fs::write(path, serde_json::to_vec(value).expect("JSON")).expect("written");
}

/// The app's source is what both must agree with.
#[test]
fn the_events_and_command_are_the_apps() {
    for target in &TARGETS {
        let from = APP.find(&format!("static let {} = AgentHookTarget(", target.agent)).expect("the target");
        let section = &APP[from..];
        let section = &section[..section.find("\n    )\n").expect("its end")];
        assert_eq!(section.matches("AgentHookEvent(\"").count(), target.events.len(), "{}", target.agent);
        for event in target.events {
            let line = section
                .lines()
                .find(|line| line.contains(&format!("AgentHookEvent(\"{}\", .{}", event.name, event.activity)))
                .unwrap_or_else(|| panic!("{} {}", target.agent, event.name));
            assert_eq!(line.contains(&format!("timeout: {}", event.timeout)), event.timeout != 5);
            match event.matcher {
                Some(matcher) => assert!(line.contains(matcher), "{line}"),
                None => assert!(!line.contains("matcher:"), "{line}"),
            }
        }
    }
    let line = APP
        .lines()
        .find(|line| line.trim_start().starts_with("[ ! -r"))
        .expect("the command");
    let expected = line
        .trim()
        .replace(r"\(agent)", "claude")
        .replace(r"\(activity.rawValue)", "ready")
        .replace(r"\(marker)", HOOK_MARKER);
    assert_eq!(command("claude", "ready"), expected);
}

#[test]
fn installing_twice_and_removing_leaves_the_persons_settings_as_they_were() {
    let home = tempfile::tempdir().expect("a home");
    let home = home.path();
    let theirs = json!({
        "model": "theirs",
        "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "their-own-hook"}]}],
            "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "guard"}]}],
        },
    });
    put(home, ".claude/settings.json", &theirs);
    assert_eq!(execute(home, &["status", "claude"]).expect("status")["claude"], "notInstalled");

    execute(home, &["install", "claude"]).expect("installed");
    let once = read_json(home, ".claude/settings.json");
    assert_eq!(execute(home, &["install", "claude"]).expect("again")["claude"], "installed");
    assert_eq!(read_json(home, ".claude/settings.json"), once);
    assert_eq!(once["model"], "theirs");
    assert_eq!(once["hooks"]["Stop"].as_array().map(Vec::len), Some(2));
    assert_eq!(once["hooks"]["Stop"][1]["hooks"][0]["command"], command("claude", "finished"));

    execute(home, &["remove", "claude"]).expect("removed");
    assert_eq!(read_json(home, ".claude/settings.json"), theirs);
}

#[test]
fn all_agents_install_and_antigravity_keeps_the_status_line_it_found() {
    let home = tempfile::tempdir().expect("a home");
    let home = home.path();
    let line = json!({"type": "command", "command": "it's mine", "padding": 2});
    put(home, ".gemini/antigravity-cli/settings.json", &json!({"statusLine": line}));
    put(home, ".gemini/config/hooks.json", &json!({"theirs": {"Stop": []}}));

    let report = execute(home, &["install", "all"]).expect("installed");
    for agent in ["claude", "codex", "antigravity", "grok"] {
        assert_eq!(report[agent], "installed", "{agent}");
    }
    let hooks = read_json(home, ".gemini/config/hooks.json");
    assert_eq!(hooks["theirs"], json!({"Stop": []}));
    // No matcher: the handler itself. A matcher: the entry around it.
    assert!(hooks[ANTIGRAVITY_GROUP]["Stop"][0]["command"].is_string());
    assert_eq!(hooks[ANTIGRAVITY_GROUP]["PreToolUse"][0]["matcher"], "^ask_question$");
    let status = read_json(home, ".gemini/antigravity-cli/settings.json");
    assert_eq!(status["statusLine"]["padding"], 2);
    assert!(status["statusLine"]["command"].as_str().is_some_and(|command| command.contains(r"'it'\''s mine'")));
    execute(home, &["install", "antigravity"]).expect("again");
    assert_eq!(read_json(home, ".gemini/antigravity-cli/settings.json"), status);

    execute(home, &["remove", "all"]).expect("removed");
    assert_eq!(read_json(home, ".gemini/antigravity-cli/settings.json"), json!({"statusLine": line}));
    assert_eq!(read_json(home, ".gemini/config/hooks.json"), json!({"theirs": {"Stop": []}}));
    assert_eq!(read_json(home, ".claude/settings.json"), json!({}));
}

#[test]
fn a_file_it_cannot_understand_is_left_alone() {
    let home = tempfile::tempdir().expect("a home");
    let home = home.path();
    fs::create_dir_all(home.join(".claude")).expect("the folder");
    for content in ["{ // comments\n}", r#"{"hooks": 3}"#, r#"{"hooks": {"Stop": "no"}}"#] {
        fs::write(home.join(".claude/settings.json"), content).expect("written");
        assert!(execute(home, &["install", "claude"]).is_err(), "{content}");
        assert_eq!(fs::read_to_string(home.join(".claude/settings.json")).expect("still there"), content);
    }
    // A broken antigravity status file undoes the hooks written before it was read.
    put(home, ".gemini/antigravity-cli/settings.json", &json!({"statusLine": "text"}));
    assert!(execute(home, &["install", "antigravity"]).is_err());
    assert!(!home.join(".gemini/config/hooks.json").exists());
}

#[test]
fn a_symlinked_file_stays_a_link_and_keeps_its_permissions() {
    let home = tempfile::tempdir().expect("a home");
    let home = home.path();
    fs::create_dir_all(home.join("dotfiles")).expect("the folder");
    fs::create_dir_all(home.join(".claude")).expect("the folder");
    let real = home.join("dotfiles/claude.json");
    fs::write(&real, "{}").expect("written");
    fs::set_permissions(&real, fs::Permissions::from_mode(0o640)).expect("mode");
    std::os::unix::fs::symlink(&real, home.join(".claude/settings.json")).expect("a link");
    execute(home, &["install", "claude"]).expect("installed");
    assert!(fs::symlink_metadata(home.join(".claude/settings.json")).expect("there").is_symlink());
    assert_eq!(fs::metadata(&real).expect("there").permissions().mode() & 0o777, 0o640);
    assert!(fs::read_to_string(&real).expect("read").contains(HOOK_MARKER));
}

#[test]
fn only_what_was_installed_from_here_is_brought_up_to_date() {
    let home = tempfile::tempdir().expect("a home");
    let home = home.path();
    let old = json!({"hooks": {"Stop": [{"hooks": [
        {"type": "command", "command": format!("older wording {HOOK_MARKER}"), "timeout": 5},
    ]}]}});
    put(home, ".claude/settings.json", &old);
    put(home, ".codex/hooks.json", &old);
    remember(home, "claude", true).expect("remembered");
    refresh_in(home).expect("refreshed");
    assert_eq!(
        read_json(home, ".claude/settings.json")["hooks"]["Stop"][0]["hooks"][0]["command"],
        command("claude", "finished")
    );
    assert_eq!(read_json(home, ".codex/hooks.json"), old);
}
