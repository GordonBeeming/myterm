//! Grok Build's Agent Client Protocol over stdio. Each conversation owns its process.
mod translate;

use super::agent::*;
use super::events::Permissions;
use super::protocol::{Decision, ErrorCode, Failure};
use super::rpc::{Client, Incoming, Protocol, Replies};
use super::{environment, images, process, util::lock};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};
use translate::State;

type Environment = BTreeMap<String, String>;
const LIMIT: Duration = Duration::from_secs(15);
static LOGIN: LazyLock<Environment> = LazyLock::new(environment::login_shell);
static INFO: Mutex<Option<(Instant, AgentInfo)>> = Mutex::new(None);
type ModelCache = (Instant, Vec<Model>, Vec<String>);
static MODELS: Mutex<Option<ModelCache>> = Mutex::new(None);
const MISSING: &str = "Grok is not installed on the server. Install Grok Build and run grok login.";
pub struct GrokFactory;

fn locate(env: &Environment) -> Option<PathBuf> {
    std::env::split_paths(env.get("PATH")?)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("grok"))
        .chain(
            env.get("HOME")
                .map(|h| Path::new(h).join(".local/bin/grok")),
        )
        .find(|p| p.is_file())
}
fn unavailable(message: &str) -> Failure {
    Failure::new(ErrorCode::AgentUnavailable, message)
}
fn probe() -> AgentInfo {
    let mut info = AgentInfo {
        agent: "grok".into(),
        available: false,
        version: None,
        problem: Some(MISSING.into()),
    };
    let Some(path) = locate(&LOGIN) else {
        return info;
    };
    let run = |arg: &str| {
        process::run(
            Command::new(&path).arg(arg).env_clear().envs(&*LOGIN),
            None,
            Duration::from_secs(5),
            8192,
        )
        .ok()
        .filter(|o| o.status.success())
    };
    info.version = run("--version")
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.split_whitespace().nth(1).map(String::from));
    if info.version.is_some() {
        info.available = run("whoami").is_some();
        info.problem = (!info.available)
            .then(|| "Grok could not confirm sign-in. Run grok login on the server.".into());
    }
    info
}
fn connect(
    env: &Environment,
    folder: &Path,
    incoming: impl FnMut(Incoming) -> Replies + Send + 'static,
) -> Result<Client, Failure> {
    let program = locate(env).ok_or_else(|| unavailable(MISSING))?;
    let client = Client::spawn(Protocol::Grok, &program, folder, env, incoming)?;
    let params = json!({
        "protocolVersion":1, "clientCapabilities":{},
        "clientInfo":{"name":"myterm","version":env!("CARGO_PKG_VERSION")}
    });
    let init = client.request("initialize", params, LIMIT)?;
    if init["protocolVersion"] != 1 {
        return Err(unavailable("Grok did not negotiate ACP version 1."));
    }
    Ok(client)
}
fn list_models() -> Result<(Vec<Model>, Vec<String>), Failure> {
    let folder = LOGIN.get("HOME").map(Path::new).unwrap_or(Path::new("/"));
    let client = connect(&LOGIN, folder, |_| Replies::default())?;
    let reply = client.request("_x.ai/models/list", json!({}), LIMIT)?;
    let mut models = Vec::new();
    let mut levels = Vec::new();
    for row in array(&reply["result"]["availableModels"]) {
        let Some(id) = row["modelId"].as_str() else {
            continue;
        };
        models.push(Model {
            id: id.into(),
            label: row["name"].as_str().unwrap_or(id).into(),
        });
        for level in array(&row["_meta"]["reasoningEfforts"]) {
            if let Some(id) = level["id"].as_str() {
                if !levels.iter().any(|s| s == id) {
                    levels.push(id.to_owned())
                }
            }
        }
    }
    Ok((models, levels))
}
fn array(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}
fn models() -> (Vec<Model>, Vec<String>) {
    if !GrokFactory.info().available {
        return Default::default();
    }
    let mut cache = lock(&MODELS);
    if let Some((until, m, r)) = &*cache {
        if *until > Instant::now() {
            return (m.clone(), r.clone());
        }
    }
    let (models, levels) = list_models().unwrap_or_else(|_| {
        log_error!("Could not fetch the Grok model list.");
        Default::default()
    });
    let ttl = if models.is_empty() { 30 } else { 600 };
    *cache = Some((
        Instant::now() + Duration::from_secs(ttl),
        models.clone(),
        levels.clone(),
    ));
    (models, levels)
}
// Before session/new the ACP command list only contains built-ins. Inspect the
// folder without creating a disposable conversation or running session hooks.
fn folder_commands(env: &Environment, folder: &Path) -> Result<Catalogue, Failure> {
    let client = connect(env, folder, |_| Replies::default())?;
    let mut result = client.request("_x.ai/commands/list", json!({"cwd":folder}), LIMIT)?;
    drop(client);
    let rows = result["commands"]
        .as_array_mut()
        .ok_or_else(|| Failure::internal("Grok did not return a command list."))?;
    let mut inspect = Command::new(locate(env).ok_or_else(|| unavailable(MISSING))?);
    inspect
        .args(["inspect", "--json"])
        .current_dir(folder)
        .env_clear()
        .envs(env);
    let output = process::run_and_sweep(&mut inspect, None, LIMIT, 8 * 1024 * 1024)
        .map_err(|_| Failure::internal("Could not inspect Grok skills in this folder."))?;
    if !output.status.success() || output.overflowed {
        return Err(Failure::internal(
            "Grok could not list the skills for this folder.",
        ));
    }
    let config: Value = serde_json::from_slice(&output.stdout)
        .map_err(|_| Failure::internal("Grok returned an unreadable skill list."))?;
    merge_skills(rows, &config["skills"]);
    Ok(translate::catalogue(&result["commands"]))
}

fn merge_skills(rows: &mut Vec<Value>, skills: &Value) {
    let mut seen = rows
        .iter()
        .filter_map(|r| r["name"].as_str().map(String::from))
        .collect::<std::collections::BTreeSet<_>>();
    for skill in array(skills) {
        let Some(name) = skill["name"].as_str() else {
            continue;
        };
        if skill["userInvocable"] != true || !seen.insert(name.to_owned()) {
            continue;
        }
        let source = &skill["source"];
        rows.push(json!({
            "name":name,"description":skill["description"],"input":{"hint":skill["argumentHint"]},
            "_meta":{"scope":source["type"],"path":source["path"],"plugin":source["plugin_name"]}
        }));
    }
}

impl AgentFactory for GrokFactory {
    fn name(&self) -> &'static str {
        "grok"
    }
    fn info(&self) -> AgentInfo {
        let mut cache = lock(&INFO);
        if let Some((at, info)) = &*cache {
            if at.elapsed() < Duration::from_secs(30) {
                return info.clone();
            }
        }
        let info = probe();
        *cache = Some((Instant::now(), info.clone()));
        info
    }
    fn models(&self) -> Vec<Model> {
        models().0
    }
    fn reasonings(&self) -> Vec<String> {
        models().1
    }
    fn probe_catalogue(&self, env: &Environment, folder: &Path) -> Catalogue {
        folder_commands(env, folder).unwrap_or_else(|e| Catalogue::unavailable(e.message))
    }
    fn start(&self, o: StartOptions, events: AgentSink) -> Result<Box<dyn Agent>, Failure> {
        let state = Arc::new(Mutex::new(State::new(events.clone())));
        lock(&state).approve_all = o.approve_all;
        let reader = state.clone();
        let client = connect(&o.environment, &o.folder, move |incoming| {
            lock(&reader).receive(incoming)
        })?;
        let mut params = json!({"cwd":o.folder,"mcpServers":[],"_meta":policy(o.permissions)});
        let method = if let Some(id) = &o.session_id {
            params["sessionId"] = json!(id);
            "session/resume"
        } else {
            "session/new"
        };
        let reply = client.request(method, params.clone(), LIMIT)?;
        let id = o
            .session_id
            .or_else(|| reply["sessionId"].as_str().map(String::from))
            .filter(|s| !s.is_empty())
            .ok_or_else(|| unavailable("Grok did not return a session ID."))?;
        params["sessionId"] = json!(id);
        let mut agent = Grok {
            client,
            state,
            params,
        };
        agent.mode(o.permissions)?;
        if let Some(model) = o.model {
            agent.set_model(&model)?
        }
        if let Some(level) = o.reasoning {
            agent.set_reasoning(&level)?
        }
        {
            let mut current = lock(&agent.state);
            current.ready = true;
            current.configure_models(&reply["models"]);
            events(AgentEvent::Session { session_id: id });
            events(AgentEvent::Status(current.status.clone()));
        }
        Ok(Box::new(agent))
    }
}
fn permission_command(name: &str) -> bool {
    name.eq_ignore_ascii_case("always-approve") || name.eq_ignore_ascii_case("yolo")
}

fn policy(p: Permissions) -> Value {
    json!({"autoMode":p==Permissions::Skip,"yoloMode":p==Permissions::Full})
}
struct Grok {
    client: Client,
    state: Arc<Mutex<State>>,
    params: Value,
}
impl Grok {
    fn mode(&self, p: Permissions) -> Result<(), Failure> {
        let mode = if p == Permissions::Plan {
            "plan"
        } else {
            "default"
        };
        let params = json!({"sessionId":self.params["sessionId"],"modeId":mode});
        self.client.request("session/set_mode", params, LIMIT)?;
        lock(&self.state).applied_policy(p);
        Ok(())
    }
    fn configure(&self, key: &str, value: &str) -> Result<(), Failure> {
        let result = self.client.request(
            "session/set_config_option",
            json!({"sessionId":self.params["sessionId"],"configId":key,"value":value}),
            LIMIT,
        )?;
        if !array(&result["configOptions"])
            .iter()
            .any(|v| v["id"] == key && v["currentValue"] == value)
        {
            return Err(Failure::invalid("Grok did not apply this setting."));
        }
        Ok(())
    }
}
// Grok accepts an unknown "images" field without delivering the attachment.
// An interjection uses the same content blocks as a regular prompt.
fn interjection(session: &Value, key: &str, input: Input) -> Value {
    let mut params = json!({"sessionId":session,"text":input.text,"interjectionId":key});
    if !input.images.is_empty() {
        params["content"] = images::for_grok(input)
    }
    params
}

impl Agent for Grok {
    fn process(&self) -> Option<libc::pid_t> {
        self.client.process()
    }
    fn send(&mut self, input: Input) -> Result<(), Failure> {
        // Permission changes must pass the host's full-access gate.
        if input
            .text
            .split_whitespace()
            .next()
            .and_then(|cmd| cmd.strip_prefix('/'))
            .is_some_and(permission_command)
        {
            return Err(Failure::invalid(
                "Change permissions in the conversation settings.",
            ));
        }
        let content = images::for_grok(input);
        let mut state = lock(&self.state);
        let id = state.start()?;
        self.client.write(json!({
            "id":id, "method":"session/prompt",
            "params":{"sessionId":self.params["sessionId"],"prompt":content}
        }))
    }
    fn steer(&mut self, key: &str, input: Input) -> Result<Steer, Failure> {
        if input.text.trim_start().starts_with('/') {
            return Ok(Steer::Refused);
        }
        let params = interjection(&self.params["sessionId"], key, input);
        match self
            .client
            .ask("_x.ai/interject", params, Duration::from_secs(5))
        {
            Ok(Ok(r)) if r["result"]["status"] == "queued" => Ok(Steer::Taken),
            Ok(Err(_)) => Ok(Steer::Refused),
            _ => Ok(Steer::Unanswered),
        }
    }
    fn answer(&mut self, key: &str, d: &Decision) -> Result<(), Failure> {
        if let Some(response) = lock(&self.state).answer(key, d)? {
            self.client.write(response)?
        }
        Ok(())
    }
    fn interrupt(&mut self) -> Result<(), Failure> {
        self.client.write(
            json!({"method":"session/cancel","params":{"sessionId":self.params["sessionId"]}}),
        )?;
        for reply in lock(&self.state).cancel_prompts() {
            self.client.write(reply)?
        }
        Ok(())
    }
    fn stop_background(&mut self) -> Result<(), Failure> {
        self.client.request(
            "_x.ai/session/background_work/kill",
            json!({"sessionId":self.params["sessionId"]}),
            LIMIT,
        )?;
        lock(&self.state).clear_background();
        Ok(())
    }
    fn set_model(&mut self, m: &str) -> Result<(), Failure> {
        self.configure("model", m)
    }
    fn set_reasoning(&mut self, r: &str) -> Result<(), Failure> {
        self.configure("reasoning_effort", r)
    }
    fn set_permissions(&mut self, p: Permissions) -> Result<(), Failure> {
        if lock(&self.state).busy() {
            return Err(Failure::new(
                ErrorCode::Busy,
                "Wait for Grok to finish before changing its permissions.",
            ));
        }
        // Reapply both flags, even when the old choice looked identical. A timeout
        // between these RPCs leaves the child's effective permissions unknown.
        let mut params = self.params.clone();
        params["_meta"] = policy(p);
        let changed = self
            .client
            .request("session/resume", params, LIMIT)
            .and_then(|_| self.mode(p));
        if changed.is_err() {
            self.client.terminate()
        }
        changed
    }

    fn catalogue(&self, refresh: bool) -> Catalogue {
        let mut state = lock(&self.state);
        if let Some(started) = state.loading {
            if started.elapsed() < LIMIT {
                return Catalogue::loading();
            }
            state.loading = None;
            state.commands = Some(Catalogue::unavailable(
                "Grok did not return its commands in time.",
            ));
        }
        if !refresh {
            if let Some(commands) = &state.commands {
                return commands.clone();
            }
        }
        let params = json!({"sessionId":self.params["sessionId"],"cwd":self.params["cwd"]});
        if let Err(error) = self
            .client
            .write(json!({"id":0,"method":"_x.ai/commands/list","params":params}))
        {
            return Catalogue::unavailable(error.message);
        }
        state.loading = Some(Instant::now());
        Catalogue::loading()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn steering_an_image_uses_prompt_blocks() {
        let file = tempfile::NamedTempFile::with_suffix(".png").unwrap();
        std::fs::write(file.path(), b"\x89PNG\r\n\x1a\nrest").unwrap();
        let images = [super::super::events::Image {
            name: "snapshot".into(),
            path: file.path().to_str().unwrap().into(),
        }];
        let params = interjection(
            &json!("session"),
            "queued",
            Input {
                text: "look",
                images: &images,
            },
        );
        assert_eq!(params["content"][2]["mimeType"], "image/png");
        assert_eq!(params["interjectionId"], "queued");
        assert_eq!(params["content"][0]["text"], "look");
    }

    #[test]
    fn draft_skills_require_user_invocation_and_preserve_commands() {
        let mut rows = vec![json!({"name":"compact"})];
        merge_skills(
            &mut rows,
            &json!([
            {"name":"compact","userInvocable":true},{"name":"hidden","userInvocable":false},
            {"name":"review","userInvocable":true,"source":{"type":"plugin","plugin_name":"example","path":"/path/SKILL.md"}}
            ]),
        );
        let commands = translate::catalogue(&Value::Array(rows));
        assert_eq!(commands.entries.len(), 2);
        assert_eq!(commands.entries[0].kind, EntryKind::Command);
        assert_eq!(commands.entries[1].plugin.as_deref(), Some("example"));
    }
}
