// @trace order:3001-ff4f, spec:project-agent-roles
//
// A project's own agent roles, `.tillandsias/agent-roles.yaml`, and
// `tillandsias-plan roles check` (openspec/changes/project-agent-roles).
//
// The file is written by whoever can push to the project. So an unknown field
// is refused by name, never ignored: that keeps permission modes, hooks, MCP
// servers and credentials out. One fault refuses the whole file, and the caller
// (a forge start) goes on without roles.

use serde_yaml::{Mapping, Value};
use std::collections::BTreeMap;
use std::path::Path;

pub const RELATIVE_PATH: &str = ".tillandsias/agent-roles.yaml";
pub const MAX_ROLES: usize = 12;
pub const MAX_PURPOSE_CHARS: usize = 200;
pub const MAX_PROMPT_BYTES: usize = 8 * 1024;
pub const MAX_TURNS: u64 = 100;
/// Room for every role's longest prompt, and for the rest of the file.
const MAX_FILE_BYTES: u64 = 128 * 1024;
const TOOLS: [&str; 7] = [
    "read", "search", "edit", "shell", "web", "experts", "messages",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tier {
    LocalSmall,
    LocalLarge,
    CloudSmall,
    CloudLarge,
}

impl Tier {
    fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "local-small" => Self::LocalSmall,
            "local-large" => Self::LocalLarge,
            "cloud-small" => Self::CloudSmall,
            "cloud-large" => Self::CloudLarge,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::LocalSmall => "local-small",
            Self::LocalLarge => "local-large",
            Self::CloudSmall => "cloud-small",
            Self::CloudLarge => "cloud-large",
        }
    }

    pub fn is_local(self) -> bool {
        matches!(self, Self::LocalSmall | Self::LocalLarge)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Role {
    pub name: String,
    pub purpose: String,
    /// The prompt's text, read from `prompt_file` when the role names one.
    pub prompt: String,
    pub tier: Tier,
    pub tools: Vec<String>,
    pub turns: u32,
    pub may_call: Vec<String>,
}

impl Role {
    /// No declared tool can change anything. A shell can, and so may a server
    /// this check knows nothing about.
    pub fn is_read_only(&self) -> bool {
        self.tools
            .iter()
            .all(|t| matches!(t.as_str(), "read" | "search" | "web" | "experts"))
    }
}

/// Why a file was refused: `refused:agent-roles:<field>:<cause>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    pub field: String,
    pub cause: String,
}

impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "refused:agent-roles:{}:{}", self.field, self.cause)
    }
}

fn no<T>(field: &str, cause: impl Into<String>) -> Result<T, Refusal> {
    Err(Refusal {
        field: token(field),
        cause: cause.into(),
    })
}

/// The project's text as one short token: a field name is printed in a launch
/// note, so it must not carry a line break or a sentence.
fn token(s: &str) -> String {
    s.chars()
        .take(40)
        .map(|c| match c {
            'a'..='z' | 'A'..='Z' | '0'..='9' | '_' | '-' | '.' => c,
            _ => '_',
        })
        .collect()
}

/// The project's roles; `None` when it declares no file.
pub fn load(root: &Path) -> Result<Option<Vec<Role>>, Refusal> {
    let path = root.join(RELATIVE_PATH);
    if std::fs::symlink_metadata(&path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) {
        return Ok(None);
    }
    let text = read_inside(root, RELATIVE_PATH, MAX_FILE_BYTES).or_else(|c| no("file", c))?;
    parse(&text, root).map(Some)
}

/// A text file inside `root`, symlinks followed and checked, or the cause.
fn read_inside(root: &Path, relative: &str, max: u64) -> Result<String, &'static str> {
    let root = root.canonicalize().map_err(|_| "unreadable")?;
    let path = root
        .join(relative)
        .canonicalize()
        .map_err(|_| "unreadable")?;
    if !path.starts_with(&root) {
        return Err("outside-project");
    }
    let meta = std::fs::metadata(&path).map_err(|_| "unreadable")?;
    if !meta.is_file() {
        return Err("not-a-file");
    }
    if meta.len() > max {
        return Err("too-long");
    }
    std::fs::read_to_string(&path).map_err(|_| "unreadable")
}

pub fn parse(text: &str, root: &Path) -> Result<Vec<Role>, Refusal> {
    let Ok(Value::Mapping(top)) = serde_yaml::from_str::<Value>(text) else {
        return no("file", "not-a-yaml-mapping");
    };
    known_fields(&top, &["version", "roles"], "")?;
    match top.get("version") {
        None => return no("version", "missing"),
        Some(v) if v.as_u64() == Some(1) => {}
        Some(_) => return no("version", "not-1"),
    }
    let list = match top.get("roles") {
        None => return no("roles", "missing"),
        Some(Value::Sequence(list)) => list,
        Some(_) => return no("roles", "not-a-list"),
    };
    if list.len() > MAX_ROLES {
        return no("roles", format!("more-than-{MAX_ROLES}"));
    }
    let mut roles: Vec<Role> = Vec::new();
    for entry in list {
        let Value::Mapping(entry) = entry else {
            return no("roles", "not-a-mapping");
        };
        let role = parse_role(entry, root)?;
        if roles.iter().any(|r| r.name == role.name) {
            return no("name", format!("duplicate:{}", role.name));
        }
        roles.push(role);
    }
    check_calls(&roles)?;
    Ok(roles)
}

fn known_fields(map: &Mapping, known: &[&str], of: &str) -> Result<(), Refusal> {
    for key in map.keys() {
        let key = key.as_str().unwrap_or("not-a-string");
        if !known.contains(&key) {
            return no(key, format!("unknown-field{of}"));
        }
    }
    Ok(())
}

fn parse_role(map: &Mapping, root: &Path) -> Result<Role, Refusal> {
    let name = match map.get("name") {
        None => return no("name", "missing"),
        Some(v) => v.as_str().unwrap_or_default().to_string(),
    };
    if !is_name(&name) {
        return no("name", "not-a-role-name");
    }
    // Every later cause ends with the role it is about.
    let of = format!(":{name}");
    let bad = |field: &str, cause: &str| no(field, format!("{cause}{of}"));
    known_fields(
        map,
        &[
            "name",
            "purpose",
            "prompt",
            "prompt_file",
            "tier",
            "tools",
            "budget",
            "may_call",
        ],
        &of,
    )?;
    let text = |field: &str| match map.get(field) {
        None => no(field, format!("missing{of}")),
        Some(v) => match v.as_str() {
            Some(s) if !s.trim().is_empty() => Ok(s.to_string()),
            Some(_) => no(field, format!("empty{of}")),
            None => no(field, format!("not-text{of}")),
        },
    };

    let purpose = text("purpose")?;
    if purpose.chars().any(char::is_control) {
        return bad("purpose", "not-one-line");
    }
    if purpose.chars().count() > MAX_PURPOSE_CHARS {
        return bad("purpose", "too-long");
    }
    let prompt = match (map.contains_key("prompt"), map.contains_key("prompt_file")) {
        (true, true) => return bad("prompt_file", "prompt-is-also-set"),
        (false, false) => return bad("prompt", "missing"),
        (true, false) => {
            let prompt = text("prompt")?;
            if prompt.len() > MAX_PROMPT_BYTES {
                return bad("prompt", "too-long");
            }
            prompt
        }
        (false, true) => {
            let file = text("prompt_file")?;
            match read_inside(root, &file, MAX_PROMPT_BYTES as u64) {
                Ok(t) if t.trim().is_empty() => return bad("prompt_file", "empty"),
                Ok(t) => t,
                Err(cause) => return bad("prompt_file", cause),
            }
        }
    };
    let Some(tier) = Tier::parse(&text("tier")?) else {
        return bad("tier", "unknown-tier");
    };
    let tools = names(map, "tools", &of)?;
    if tools.is_empty() {
        return bad(
            "tools",
            if map.contains_key("tools") {
                "empty"
            } else {
                "missing"
            },
        );
    }
    if let Some(t) = tools.iter().find(|t| !is_tool(t)) {
        return bad("tools", &format!("unknown-tool:{}", token(t)));
    }
    let turns = match map.get("budget") {
        None => return bad("budget", "missing"),
        Some(Value::Mapping(budget)) => {
            known_fields(budget, &["turns"], &of)?;
            match budget.get("turns") {
                None => return bad("budget.turns", "missing"),
                Some(v) => match v.as_u64() {
                    Some(n @ 1..=MAX_TURNS) => n as u32,
                    _ => return bad("budget.turns", "not-1-to-100"),
                },
            }
        }
        Some(_) => return bad("budget", "not-a-mapping"),
    };
    let may_call = names(map, "may_call", &of)?;
    Ok(Role {
        name,
        purpose,
        prompt,
        tier,
        tools,
        turns,
        may_call,
    })
}

/// A list of distinct strings; empty when the field is absent.
fn names(map: &Mapping, field: &str, of: &str) -> Result<Vec<String>, Refusal> {
    let list = match map.get(field) {
        None => return Ok(Vec::new()),
        Some(Value::Sequence(list)) => list,
        Some(_) => return no(field, format!("not-a-list{of}")),
    };
    let mut out: Vec<String> = Vec::new();
    for v in list {
        let Some(s) = v.as_str() else {
            return no(field, format!("not-text{of}"));
        };
        if out.iter().any(|o| o == s) {
            return no(field, format!("duplicate:{}{of}", token(s)));
        }
        out.push(s.to_string());
    }
    Ok(out)
}

fn is_name(s: &str) -> bool {
    (2..=32).contains(&s.len())
        && s.starts_with(|c: char| c.is_ascii_lowercase())
        && s.chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

fn is_tool(s: &str) -> bool {
    TOOLS.contains(&s)
        || s.strip_prefix("mcp:").is_some_and(|server| {
            (1..=64).contains(&server.len())
                && server
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        })
}

/// `may_call` names roles of this file, never leads from a local role to a
/// cloud one, and has no cycle.
fn check_calls(roles: &[Role]) -> Result<(), Refusal> {
    let by_name: BTreeMap<&str, &Role> = roles.iter().map(|r| (r.name.as_str(), r)).collect();
    for r in roles {
        for callee in &r.may_call {
            let Some(c) = by_name.get(callee.as_str()) else {
                return no(
                    "may_call",
                    format!("unknown-role:{}:{}", token(callee), r.name),
                );
            };
            if r.tier.is_local() && !c.tier.is_local() {
                return no("may_call", format!("local-calls-cloud:{callee}:{}", r.name));
            }
        }
    }
    // Drop roles whose callees are all gone; what is left is, or reaches, a cycle.
    let mut left: Vec<&Role> = roles.iter().collect();
    loop {
        let before = left.len();
        let names: Vec<&str> = left.iter().map(|r| r.name.as_str()).collect();
        left.retain(|r| r.may_call.iter().any(|c| names.contains(&c.as_str())));
        if left.len() == before {
            break;
        }
    }
    match left.first() {
        Some(r) => no("may_call", format!("cycle:{}", r.name)),
        None => Ok(()),
    }
}

/// How far a harness holds a role to a limit. `enforced` needs a test on the
/// pinned version that showed it (3001-7x4j); documentation is not enough.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Limit {
    Enforced,
    PromptOnly,
}

impl Limit {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Enforced => "enforced",
            Self::PromptOnly => "prompt-only",
        }
    }
}

pub struct Harness {
    pub name: &'static str,
    /// The tool and turn limits; `None` when no tool limit is known, and then
    /// the harness is offered no roles.
    pub limits: Option<(Limit, Limit)>,
}

pub const HARNESSES: [Harness; 5] = [
    Harness {
        name: "claude-code",
        limits: Some((Limit::PromptOnly, Limit::PromptOnly)),
    },
    Harness {
        name: "opencode",
        limits: Some((Limit::PromptOnly, Limit::PromptOnly)),
    },
    Harness {
        name: "codex",
        limits: None,
    },
    Harness {
        name: "copilot",
        limits: None,
    },
    Harness {
        name: "antigravity",
        limits: None,
    },
];

/// The output and exit code of `roles check`.
pub fn check(root: &Path) -> (String, i32) {
    let roles = match load(root) {
        Ok(None) => return ("ok:agent-roles:none\n".into(), 0),
        Ok(Some(roles)) => roles,
        Err(refusal) => return (format!("{refusal}\n"), 1),
    };
    let mut out = String::new();
    for r in &roles {
        out += &format!(
            "role {} tier={} turns={} read-only={}\n",
            r.name,
            r.tier.as_str(),
            r.turns,
            if r.is_read_only() { "yes" } else { "no" }
        );
        for h in &HARNESSES {
            out += &match h.limits {
                Some((tools, turns)) => format!(
                    "  {} tools={} turns={}\n",
                    h.name,
                    tools.as_str(),
                    turns.as_str()
                ),
                None => format!("  {} unavailable:harness-has-no-tool-limit\n", h.name),
            };
        }
    }
    out += &format!("ok:agent-roles:{}\n", roles.len());
    (out, 0)
}

#[cfg(test)]
#[path = "agent_roles_tests.rs"]
mod tests;
