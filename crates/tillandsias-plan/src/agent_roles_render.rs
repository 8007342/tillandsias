// @trace order:3001-bef6, spec:project-agent-roles
//
// `tillandsias-plan roles render`: a project's roles in one harness's own
// format (openspec/changes/project-agent-roles, section 6). A pure function of
// the roles and the lane's facts; the caller writes the result and prints the
// notes.
//
// A role only ever gets narrower here. One that the lane cannot run as declared
// is left out with its reason, never offered with another tool list or model.

use crate::agent_roles::{HARNESSES, Role};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::path::Path;

/// The provider whose models run on this host. Every other one is a cloud.
const LOCAL_PROVIDER: &str = "lemonade-router/";
const EXPERTS: [&str; 4] = [
    "experts_retrieve",
    "expert_capability",
    "spec_answer",
    "methodology_ask",
];
const MESSAGES: [&str; 4] = ["msg_send", "msg_recv", "msg_list", "msg_status"];

/// What the running lane has.
#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Facts {
    /// Names of the design's section 3, `mcp:<server>` included.
    pub tools: Vec<String>,
    /// Tier to model, in the harness's own spelling.
    pub models: BTreeMap<String, String>,
    /// Agents the harness has without us: the project's own and the image's.
    #[serde(default)]
    pub native_agents: Vec<String>,
}

#[derive(Debug, PartialEq)]
pub struct Rendered {
    /// Claude Code: `{"files": {"<name>.md": text}}`. OpenCode: `{"agent": {..}}`.
    pub value: Value,
    /// `note:agent-role:<name>:unavailable:<reason>`, in the file's order.
    pub notes: Vec<String>,
}

impl Facts {
    /// The facts, or why they cannot be used. They come from the image, so a
    /// fault is ours and is not a launch note.
    pub fn parse(text: &str, harness: &str) -> Result<Self, String> {
        let facts: Facts = serde_json::from_str(text).map_err(|e| format!("facts: {e}"))?;
        for (tier, model) in &facts.models {
            let local = match tier.as_str() {
                "local-small" | "local-large" => true,
                "cloud-small" | "cloud-large" => false,
                _ => return Err(format!("facts: unknown tier {tier}")),
            };
            if model.is_empty()
                || !model
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "._/:@-".contains(c))
            {
                return Err(format!("facts: {tier} has no usable model name"));
            }
            // A tier is a promise about where text goes.
            if harness == "opencode" && local != model.starts_with(LOCAL_PROVIDER) {
                return Err(format!("facts: {tier} may not run on {model}"));
            }
        }
        Ok(facts)
    }
}

/// `None` for a harness this does not know.
pub fn render(roles: &[Role], harness: &str, facts: &Facts) -> Option<Rendered> {
    let known = HARNESSES.iter().find(|h| h.name == harness)?;
    let mut notes = Vec::new();
    let mut offered: Vec<(&Role, &str)> = Vec::new();
    for r in roles {
        let model = if known.limits.is_none() {
            Err("harness-has-no-tool-limit".to_string())
        } else {
            model_for(r, harness, facts)
        };
        match model {
            Ok(model) => offered.push((r, model)),
            Err(reason) => notes.push(format!("note:agent-role:{}:unavailable:{reason}", r.name)),
        }
    }
    let value = if harness == "opencode" {
        let agents: Map<String, Value> = offered
            .iter()
            .map(|(r, model)| (opencode_name(r), opencode_agent(r, model, &offered, facts)))
            .collect();
        json!({ "agent": agents })
    } else {
        let files: Map<String, Value> = offered
            .iter()
            .map(|(r, model)| (format!("{}.md", r.name), claude_file(r, model).into()))
            .collect();
        json!({ "files": files })
    };
    Some(Rendered { value, notes })
}

/// The role's model here, or why the role is left out.
fn model_for<'a>(r: &Role, harness: &str, facts: &'a Facts) -> Result<&'a str, String> {
    let native = |name: &str| facts.native_agents.iter().any(|n| n == name);
    if native(&r.name) || (harness == "opencode" && native(&opencode_name(r))) {
        return Err("native-agent-has-this-name".into());
    }
    let model = facts.models.get(r.tier.as_str());
    let model = match model {
        // Claude Code's models all run in the cloud, whatever the facts say.
        Some(m) if !(harness == "claude-code" && r.tier.is_local()) => m,
        _ if r.tier.is_local() => return Err("no-local-model".into()),
        _ => return Err("no-cloud-model".into()),
    };
    match r.tools.iter().find(|t| !facts.tools.contains(t)) {
        Some(t) => Err(format!("tool-not-in-lane:{t}")),
        None => Ok(model),
    }
}

/// The last line gives the limit in words: it is all there is where the harness
/// does not hold a role to its turns.
fn prompt(r: &Role) -> String {
    format!(
        "{}\n\nStop after {} turns. If you are not done, report what is missing.\n",
        r.prompt.trim_end(),
        r.turns
    )
}

/// One `~/.claude/agents/<name>.md`. `Agent` is never in `tools`: inside a
/// sub-agent Claude Code ignores which agents that entry names, so `may_call`
/// would let the role start any agent.
fn claude_file(r: &Role, model: &str) -> String {
    let mut tools: Vec<String> = Vec::new();
    for t in &r.tools {
        match t.as_str() {
            "read" => tools.push("Read".into()),
            "search" => tools.extend(["Grep".into(), "Glob".into()]),
            "edit" => tools.extend(["Edit".into(), "Write".into()]),
            "shell" => tools.push("Bash".into()),
            "web" => tools.push("WebFetch".into()),
            "experts" => tools.extend(EXPERTS.map(|t| format!("mcp__forge-plan__{t}"))),
            "messages" => tools.extend(MESSAGES.map(|t| format!("mcp__forge-plan__{t}"))),
            other => tools.push(format!("mcp__{}__*", server(other))),
        }
    }
    // A JSON string is also a double-quoted YAML one.
    format!(
        "---\nname: {}\ndescription: {}\nmodel: {model}\nmaxTurns: {}\ntools: {}\n---\n\n{}",
        r.name,
        Value::from(r.purpose.as_str()),
        r.turns,
        tools.join(", "),
        prompt(r)
    )
}

/// The prefixes the forge's `permission.task` rules already go by.
fn opencode_name(r: &Role) -> String {
    let prefix = if r.tier.is_local() { "lemon" } else { "cloud" };
    format!("{prefix}-{}", r.name)
}

/// One `agent` entry. In `permission` the last matching rule wins, so its keys
/// are sorted: `*` comes before every name, and `a_*` before `a_b_*`.
fn opencode_agent(r: &Role, model: &str, offered: &[(&Role, &str)], facts: &Facts) -> Value {
    let mut allow: BTreeMap<String, Value> = BTreeMap::from([("*".into(), "deny".into())]);
    for t in &r.tools {
        let names: Vec<String> =
            match t.as_str() {
                "read" => vec!["read".into(), "list".into()],
                "search" => vec!["grep".into(), "glob".into()],
                "edit" => vec!["edit".into()],
                "shell" => vec!["bash".into()],
                "web" => vec!["webfetch".into()],
                "experts" => EXPERTS.map(|t| format!("forge-plan_{t}")).into(),
                "messages" => MESSAGES.map(|t| format!("forge-plan_{t}")).into(),
                other => {
                    let server = server(other);
                    // `a_*` also matches the tools of a server named `a_b`.
                    for longer in facts.tools.iter().filter(|o| {
                        o.starts_with(&format!("mcp:{server}_")) && !r.tools.contains(o)
                    }) {
                        allow.insert(format!("{}_*", self::server(longer)), "deny".into());
                    }
                    vec![format!("{server}_*")]
                }
            };
        allow.extend(names.into_iter().map(|n| (n, "allow".into())));
    }
    let mut task: BTreeMap<String, Value> = BTreeMap::from([("*".into(), "deny".into())]);
    for (callee, _) in offered.iter().filter(|(c, _)| r.may_call.contains(&c.name)) {
        task.insert(opencode_name(callee), "allow".into());
    }
    allow.insert("task".into(), json!(task));
    json!({
        "description": r.purpose,
        "mode": "subagent",
        "model": model,
        "permission": allow,
        "prompt": prompt(r),
        "steps": r.turns,
    })
}

/// Write what [`render`] made, outside the checkout (3001-mpym). Claude Code:
/// `target` is the agents folder, one file per role. OpenCode: `target` is the
/// generated config, which gains the entries. Nothing already there is
/// replaced: a file or agent of the same name stays, with a note.
pub fn install(value: &Value, harness: &str, target: &Path) -> Result<Vec<String>, String> {
    let mut notes = Vec::new();
    if harness == "opencode" {
        let refuse = |why: String| format!("refused:agent-roles:config:{}:{why}", target.display());
        let text = std::fs::read_to_string(target).map_err(|e| refuse(e.to_string()))?;
        let mut config: Value = serde_json::from_str(&text).map_err(|e| refuse(e.to_string()))?;
        let Some(top) = config.as_object_mut() else {
            return Err(refuse("not a JSON object".into()));
        };
        let agents = top.entry("agent").or_insert_with(|| json!({}));
        let Some(agents) = agents.as_object_mut() else {
            return Err(refuse("agent is not a JSON object".into()));
        };
        for (name, entry) in value["agent"].as_object().into_iter().flatten() {
            if agents.contains_key(name) {
                notes.push(format!("note:agent-role:{name}:kept-existing-agent"));
            } else {
                agents.insert(name.clone(), entry.clone());
            }
        }
        replace(target, &format!("{config}\n"))?;
        return Ok(notes);
    }
    let files = value["files"].as_object().cloned().unwrap_or_default();
    for name in files.keys() {
        let plain = Path::new(name)
            .file_name()
            .is_some_and(|f| f == name.as_str());
        if !plain || !name.ends_with(".md") {
            return Err(format!("refused:agent-roles:file-name:{name}"));
        }
    }
    std::fs::create_dir_all(target)
        .map_err(|e| format!("refused:agent-roles:folder:{}:{e}", target.display()))?;
    for (name, text) in &files {
        let path = target.join(name);
        if path.exists() {
            let role = name.trim_end_matches(".md");
            notes.push(format!("note:agent-role:{role}:kept-existing-file"));
            continue;
        }
        replace(&path, text.as_str().unwrap_or_default())?;
    }
    Ok(notes)
}

/// Whole or not at all: a reader never sees half a file.
fn replace(path: &Path, text: &str) -> Result<(), String> {
    let tmp = path.with_extension("tmp-agent-roles");
    std::fs::write(&tmp, text)
        .and_then(|()| std::fs::rename(&tmp, path))
        .map_err(|e| {
            let _ = std::fs::remove_file(&tmp);
            format!("refused:agent-roles:write:{}:{e}", path.display())
        })
}

fn server(tool: &str) -> &str {
    tool.strip_prefix("mcp:").unwrap_or(tool)
}

#[cfg(test)]
#[path = "agent_roles_render_tests.rs"]
mod tests;
