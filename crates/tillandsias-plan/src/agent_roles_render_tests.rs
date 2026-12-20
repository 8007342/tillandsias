// @trace order:3001-bef6, spec:project-agent-roles
use super::*;
use std::path::Path;

const FILE: &str = r##"
version: 1
roles:
  - name: prover
    purpose: "Proves one lemma: \"#\" or not."
    prompt: "Prove it.\n"
    tier: cloud-small
    tools: [read, edit, shell, "mcp:lean"]
    budget: { turns: 8 }
    may_call: [lemma-finder]
  - name: lemma-finder
    purpose: "Finds existing lemmas."
    prompt: "Return names. Never guess one."
    tier: local-small
    tools: [search, experts]
    budget: { turns: 4 }
"##;
const CLAUDE: &str = r#"{"tools": ["read", "search", "edit", "shell", "experts", "mcp:lean"],
    "models": {"cloud-small": "haiku"}}"#;
const OPENCODE: &str = r#"{"tools": ["read", "search", "edit", "shell", "experts", "mcp:lean"],
    "models": {"cloud-small": "opencode/big-pickle", "local-small": "lemonade-router/delegate"}}"#;

fn roles(text: &str) -> Vec<Role> {
    crate::agent_roles::parse(text, Path::new(".")).unwrap()
}

fn run(file: &str, harness: &str, facts: &str) -> Rendered {
    render(
        &roles(file),
        harness,
        &Facts::parse(facts, harness).unwrap(),
    )
    .unwrap()
}

const PROVER_MD: &str = r##"---
name: prover
description: "Proves one lemma: \"#\" or not."
model: haiku
maxTurns: 8
tools: Read, Edit, Write, Bash, mcp__lean__*
---

Prove it.

Stop after 8 turns. If you are not done, report what is missing.
"##;

#[test]
fn claude_code_gets_the_recorded_file() {
    let got = run(FILE, "claude-code", CLAUDE);
    assert_eq!(got.value, json!({"files": {"prover.md": PROVER_MD}}));
    assert_eq!(
        got.notes,
        ["note:agent-role:lemma-finder:unavailable:no-local-model"]
    );
    // The front matter is YAML that gives the purpose back unchanged.
    let front = PROVER_MD.split("---\n").nth(1).unwrap();
    let front: serde_yaml::Value = serde_yaml::from_str(front).unwrap();
    assert_eq!(front["description"], roles(FILE)[0].purpose.as_str());
}

#[test]
fn opencode_gets_the_recorded_entries() {
    let got = run(FILE, "opencode", OPENCODE);
    assert!(got.notes.is_empty(), "{:?}", got.notes);
    let recorded = r##"{
  "agent": {
    "cloud-prover": {
      "description": "Proves one lemma: \"#\" or not.",
      "mode": "subagent",
      "model": "opencode/big-pickle",
      "permission": {
        "*": "deny",
        "bash": "allow",
        "edit": "allow",
        "lean_*": "allow",
        "list": "allow",
        "read": "allow",
        "task": {
          "*": "deny",
          "lemon-lemma-finder": "allow"
        }
      },
      "prompt": "Prove it.\n\nStop after 8 turns. If you are not done, report what is missing.\n",
      "steps": 8
    },
    "lemon-lemma-finder": {
      "description": "Finds existing lemmas.",
      "mode": "subagent",
      "model": "lemonade-router/delegate",
      "permission": {
        "*": "deny",
        "forge-plan_expert_capability": "allow",
        "forge-plan_experts_retrieve": "allow",
        "forge-plan_methodology_ask": "allow",
        "forge-plan_spec_answer": "allow",
        "glob": "allow",
        "grep": "allow",
        "task": {
          "*": "deny"
        }
      },
      "prompt": "Return names. Never guess one.\n\nStop after 4 turns. If you are not done, report what is missing.\n",
      "steps": 4
    }
  }
}"##;
    // Text, not values: the order of the rules decides which one wins.
    assert_eq!(serde_json::to_string_pretty(&got.value).unwrap(), recorded);
}

/// One fact changed at a time, and the role left out with the design's words.
#[test]
fn a_role_the_lane_cannot_run_is_left_out_with_its_reason() {
    let arms = [
        (
            ", \"mcp:lean\"]",
            "]",
            "prover",
            "tool-not-in-lane:mcp:lean",
        ),
        (
            "\"experts\", ",
            "",
            "lemma-finder",
            "tool-not-in-lane:experts",
        ),
        (
            "\"cloud-small\": \"opencode/big-pickle\", ",
            "",
            "prover",
            "no-cloud-model",
        ),
        (
            ", \"local-small\": \"lemonade-router/delegate\"",
            "",
            "lemma-finder",
            "no-local-model",
        ),
        (
            "{\"tools\"",
            "{\"native_agents\": [\"prover\"], \"tools\"",
            "prover",
            "native-agent-has-this-name",
        ),
        (
            "{\"tools\"",
            "{\"native_agents\": [\"lemon-lemma-finder\"], \"tools\"",
            "lemma-finder",
            "native-agent-has-this-name",
        ),
    ];
    for (from, to, role, reason) in arms {
        assert!(OPENCODE.contains(from), "{from}");
        let got = run(FILE, "opencode", &OPENCODE.replace(from, to));
        assert_eq!(
            got.notes,
            [format!("note:agent-role:{role}:unavailable:{reason}")]
        );
        let agents = got.value["agent"].as_object().unwrap();
        assert_eq!(agents.len(), 1, "{reason}");
        assert!(!agents.keys().any(|k| k.ends_with(role)), "{reason}");
        // Nothing may call a role that is not there.
        if role == "lemma-finder" {
            assert_eq!(
                agents["cloud-prover"]["permission"]["task"],
                json!({"*": "deny"})
            );
        }
    }
}

#[test]
fn a_harness_without_a_tool_limit_gets_no_role() {
    for harness in ["codex", "copilot", "antigravity"] {
        let got = run(FILE, harness, CLAUDE);
        assert_eq!(got.value, json!({"files": {}}));
        assert_eq!(got.notes.len(), 2);
        assert!(got.notes[0].ends_with(":harness-has-no-tool-limit"));
    }
    assert_eq!(
        render(&roles(FILE), "other", &Facts::default()),
        None,
        "an unknown harness is the caller's fault"
    );
}

/// A tier is a promise about where text goes, so the facts cannot break it.
#[test]
fn a_local_tier_never_gets_a_cloud_model() {
    let bad = |from: &str, to: &str| Facts::parse(&OPENCODE.replace(from, to), "opencode");
    let local = bad("lemonade-router/delegate", "opencode/big-pickle");
    assert_eq!(
        local.unwrap_err(),
        "facts: local-small may not run on opencode/big-pickle"
    );
    assert!(bad("opencode/big-pickle", "lemonade-router/code").is_err());
    assert!(bad("opencode/big-pickle", "x\\nhooks: 1").is_err());
    assert!(bad("cloud-small", "cloud").is_err());
    assert!(bad("\"tools\"", "\"hooks\": 1, \"tools\"").is_err());
    // Claude Code has no local model even when the facts name one.
    let got = run(
        FILE,
        "claude-code",
        &CLAUDE.replace(
            "{\"cloud-small\"",
            "{\"local-small\": \"haiku\", \"cloud-small\"",
        ),
    );
    assert_eq!(got.notes.len(), 1);
}

/// `a_*` would also match the tools of a server named `a_b`.
#[test]
fn a_server_does_not_bring_the_tools_of_one_with_a_longer_name() {
    let facts = OPENCODE.replace("\"mcp:lean\"", "\"mcp:lean\", \"mcp:lean_admin\"");
    let got = run(FILE, "opencode", &facts);
    let rules = got.value["agent"]["cloud-prover"]["permission"].to_string();
    assert!(
        rules.contains(r#""lean_*":"allow","lean_admin_*":"deny""#),
        "{rules}"
    );
}

#[test]
fn every_tool_name_is_translated_for_both_harnesses() {
    let file = FILE.replace("[search, experts]", "[web, messages]");
    let facts = OPENCODE.replace("\"experts\"", "\"web\", \"messages\"");
    let got = run(&file, "opencode", &facts).value.to_string();
    for name in ["webfetch", "forge-plan_msg_send", "forge-plan_msg_status"] {
        assert!(got.contains(&format!("\"{name}\":\"allow\"")), "{name}");
    }
    let file = file.replace("local-small", "cloud-small");
    let facts = CLAUDE.replace("\"experts\"", "\"web\", \"messages\"");
    let got = run(&file, "claude-code", &facts).value;
    assert!(got["files"]["lemma-finder.md"].as_str().unwrap().contains(
        "tools: WebFetch, mcp__forge-plan__msg_send, mcp__forge-plan__msg_recv, \
         mcp__forge-plan__msg_list, mcp__forge-plan__msg_status\n"
    ));
}

// ── install (3001-mpym): the entrypoint's write, outside the checkout ──────

fn rendered(harness: &str) -> Value {
    let facts = if harness == "opencode" {
        OPENCODE
    } else {
        CLAUDE
    };
    run(FILE, harness, facts).value
}

#[test]
fn claude_code_files_are_written_and_an_existing_one_is_kept() {
    let dir = tempfile::tempdir().unwrap();
    let agents = dir.path().join("agents");
    let notes = install(&rendered("claude-code"), "claude-code", &agents).unwrap();
    assert_eq!(
        std::fs::read_to_string(agents.join("prover.md")).unwrap(),
        PROVER_MD
    );
    assert!(notes.is_empty(), "{notes:?}");

    std::fs::write(agents.join("prover.md"), "the user's own\n").unwrap();
    let notes = install(&rendered("claude-code"), "claude-code", &agents).unwrap();
    assert_eq!(
        std::fs::read_to_string(agents.join("prover.md")).unwrap(),
        "the user's own\n"
    );
    assert_eq!(notes, ["note:agent-role:prover:kept-existing-file"]);
}

#[test]
fn opencode_entries_join_the_config_and_an_existing_agent_is_kept() {
    let dir = tempfile::tempdir().unwrap();
    let cfg = dir.path().join("config.json");
    let ours = r#"{"model": "x", "agent": {"lemon-coder": {"model": "lemonade-router/code"},
        "lemon-lemma-finder": {"prompt": "theirs"}}}"#;
    std::fs::write(&cfg, ours).unwrap();
    let notes = install(&rendered("opencode"), "opencode", &cfg).unwrap();
    let got: Value = serde_json::from_str(&std::fs::read_to_string(&cfg).unwrap()).unwrap();
    assert_eq!(got["model"], "x");
    assert_eq!(got["agent"]["lemon-coder"]["model"], "lemonade-router/code");
    assert_eq!(got["agent"]["lemon-lemma-finder"]["prompt"], "theirs");
    assert_eq!(got["agent"]["cloud-prover"]["steps"], 8);
    assert_eq!(
        notes,
        ["note:agent-role:lemon-lemma-finder:kept-existing-agent"]
    );
}

#[test]
fn a_config_that_is_missing_or_not_an_object_is_refused_and_left_alone() {
    let dir = tempfile::tempdir().unwrap();
    let cfg = dir.path().join("config.json");
    let why = install(&rendered("opencode"), "opencode", &cfg).unwrap_err();
    assert!(why.starts_with("refused:agent-roles:config:"), "{why}");
    assert!(!cfg.exists());
    std::fs::write(&cfg, "[1]").unwrap();
    let why = install(&rendered("opencode"), "opencode", &cfg).unwrap_err();
    assert!(why.starts_with("refused:agent-roles:config:"), "{why}");
    assert_eq!(std::fs::read_to_string(&cfg).unwrap(), "[1]");
}

#[test]
fn a_file_name_that_leaves_the_folder_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let evil = json!({ "files": { "../x.md": "x" } });
    let why = install(&evil, "claude-code", &dir.path().join("agents")).unwrap_err();
    assert_eq!(why, "refused:agent-roles:file-name:../x.md");
    assert!(!dir.path().join("x.md").exists());
}
