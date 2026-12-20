// @trace order:3001-ff4f, spec:project-agent-roles
use super::*;
use std::path::PathBuf;

const PROVER: &str = r#"
  - name: prover
    purpose: "Proves one lemma."
    prompt_file: agents/prover.md
    tier: cloud-small
    tools: [read, search, edit, shell, "mcp:lean"]
    budget: { turns: 8 }
    may_call: [lemma-finder]
"#;
const FINDER: &str = r#"
  - name: lemma-finder
    purpose: "Finds existing lemmas."
    prompt: "Return names. Never guess one."
    tier: local-small
    tools: [read, search, experts]
    budget: { turns: 4 }
"#;

fn good() -> String {
    format!("version: 1\nroles:{PROVER}{FINDER}")
}

/// A project with a prompt file, and a file next to it that is not its own.
struct Project(PathBuf);
impl Project {
    fn new(name: &str) -> Self {
        let dir = crate::test_scratch::path(format!("agent-roles-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("p/agents/dir")).unwrap();
        std::fs::create_dir_all(dir.join("p/.tillandsias")).unwrap();
        std::fs::write(dir.join("p/agents/prover.md"), "Prove it.\n").unwrap();
        std::fs::write(dir.join("p/agents/empty.md"), " \n").unwrap();
        std::fs::write(
            dir.join("p/agents/long.md"),
            "x".repeat(MAX_PROMPT_BYTES + 1),
        )
        .unwrap();
        std::fs::write(dir.join("outside.md"), "not yours\n").unwrap();
        Self(dir)
    }
    fn root(&self) -> PathBuf {
        self.0.join("p")
    }
    fn write(&self, text: &str) {
        std::fs::write(self.root().join(RELATIVE_PATH), text).unwrap();
    }
}
impl Drop for Project {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn the_designs_example_is_accepted() {
    let p = Project::new("good");
    p.write(&good());
    let roles = load(&p.root()).unwrap().unwrap();
    assert_eq!(roles.len(), 2);
    assert_eq!(roles[0].prompt, "Prove it.\n");
    assert_eq!((roles[0].tier, roles[0].turns), (Tier::CloudSmall, 8));
    assert_eq!(roles[0].may_call, ["lemma-finder"]);
    assert!(!roles[0].is_read_only() && roles[1].is_read_only());
}

/// One arm for each refusal: one edit to the accepted file, and the exact line.
#[test]
fn each_fault_refuses_the_file_and_names_the_field() {
    let p = Project::new("faults");
    let long = "x".repeat(MAX_PURPOSE_CHARS + 1);
    let long_purpose = format!("purpose: \"{long}\"");
    let long_prompt = format!("prompt: \"{}\"", "x".repeat(MAX_PROMPT_BYTES + 1));
    let finder = "prompt: \"Return names. Never guess one.\"";
    let arms: &[(&str, &str, &str)] = &[
        ("version: 1\n", "", "version:missing"),
        ("version: 1", "version: 2", "version:not-1"),
        (
            "version: 1\n",
            "version: 1\nhooks: {}\n",
            "hooks:unknown-field",
        ),
        ("roles:\n", "other:\n", "other:unknown-field"),
        (
            "tier: cloud-small\n",
            "tier: cloud-small\n    permissionMode: bypassPermissions\n",
            "permissionMode:unknown-field:prover",
        ),
        (
            "tier: cloud-small\n",
            "tier: cloud-small\n    \"x\\ny: ok\": 1\n",
            "x_y__ok:unknown-field:prover",
        ),
        (
            "  - name: prover\n    purpose",
            "  - purpose",
            "name:missing",
        ),
        ("name: prover", "name: Prover", "name:not-a-role-name"),
        ("name: prover", "name: p", "name:not-a-role-name"),
        ("name: prover", "name: 3prover", "name:not-a-role-name"),
        (
            "name: prover",
            "name: lemma-finder",
            "name:duplicate:lemma-finder",
        ),
        (
            "    purpose: \"Proves one lemma.\"\n",
            "",
            "purpose:missing:prover",
        ),
        ("\"Proves one lemma.\"", "\" \"", "purpose:empty:prover"),
        ("\"Proves one lemma.\"", "[a]", "purpose:not-text:prover"),
        (
            "\"Proves one lemma.\"",
            "\"a\\nb\"",
            "purpose:not-one-line:prover",
        ),
        (
            "purpose: \"Proves one lemma.\"",
            &long_purpose,
            "purpose:too-long:prover",
        ),
        (
            "    prompt_file: agents/prover.md\n",
            "",
            "prompt:missing:prover",
        ),
        (
            "prompt_file: agents/prover.md\n",
            "prompt_file: agents/prover.md\n    prompt: x\n",
            "prompt_file:prompt-is-also-set:prover",
        ),
        (finder, "prompt: \"\"", "prompt:empty:lemma-finder"),
        (finder, &long_prompt, "prompt:too-long:lemma-finder"),
        (
            "agents/prover.md",
            "agents/none.md",
            "prompt_file:unreadable:prover",
        ),
        (
            "agents/prover.md",
            "agents/empty.md",
            "prompt_file:empty:prover",
        ),
        (
            "agents/prover.md",
            "agents/long.md",
            "prompt_file:too-long:prover",
        ),
        (
            "agents/prover.md",
            "agents/dir",
            "prompt_file:not-a-file:prover",
        ),
        (
            "agents/prover.md",
            "../outside.md",
            "prompt_file:outside-project:prover",
        ),
        ("    tier: cloud-small\n", "", "tier:missing:prover"),
        (
            "tier: cloud-small",
            "tier: cheap",
            "tier:unknown-tier:prover",
        ),
        (
            "    tools: [read, search, experts]\n",
            "",
            "tools:missing:lemma-finder",
        ),
        (
            "tools: [read, search, experts]",
            "tools: []",
            "tools:empty:lemma-finder",
        ),
        (
            "tools: [read, search, experts]",
            "tools: all",
            "tools:not-a-list:lemma-finder",
        ),
        (
            "tools: [read, search, experts]",
            "tools: [1]",
            "tools:not-text:lemma-finder",
        ),
        (
            "tools: [read, search, experts]",
            "tools: [read, read]",
            "tools:duplicate:read:lemma-finder",
        ),
        (
            "tools: [read, search, experts]",
            "tools: [all]",
            "tools:unknown-tool:all:lemma-finder",
        ),
        ("mcp:lean", "mcp:", "tools:unknown-tool:mcp_:prover"),
        ("    budget: { turns: 8 }\n", "", "budget:missing:prover"),
        (
            "budget: { turns: 8 }",
            "budget: 8",
            "budget:not-a-mapping:prover",
        ),
        (
            "budget: { turns: 8 }",
            "budget: {}",
            "budget.turns:missing:prover",
        ),
        (
            "budget: { turns: 8 }",
            "budget: { turns: 0 }",
            "budget.turns:not-1-to-100:prover",
        ),
        (
            "budget: { turns: 8 }",
            "budget: { turns: 101 }",
            "budget.turns:not-1-to-100:prover",
        ),
        (
            "budget: { turns: 8 }",
            "budget: { turns: 8, minutes: 5 }",
            "minutes:unknown-field:prover",
        ),
        (
            "may_call: [lemma-finder]",
            "may_call: [nobody]",
            "may_call:unknown-role:nobody:prover",
        ),
        (
            "may_call: [lemma-finder]",
            "may_call: [prover]",
            "may_call:cycle:prover",
        ),
        (
            "turns: 4 }\n",
            "turns: 4 }\n    may_call: [prover]\n",
            "may_call:local-calls-cloud:prover:lemma-finder",
        ),
        (
            "local-small",
            "cloud-large\n    may_call: [prover]",
            "may_call:cycle:prover",
        ),
    ];
    for (from, to, want) in arms {
        let text = good().replacen(from, to, 1);
        assert_ne!(text, good(), "the arm changes nothing: {from}");
        p.write(&text);
        let (out, code) = check(&p.root());
        assert_eq!(
            (out.as_str(), code),
            (format!("refused:agent-roles:{want}\n").as_str(), 1),
            "{to}"
        );
    }
    for (text, want) in [
        ("version: 1\n", "roles:missing"),
        ("version: 1\nroles: {}\n", "roles:not-a-list"),
        ("version: 1\nroles: [x]\n", "roles:not-a-mapping"),
        ("- a\n", "file:not-a-yaml-mapping"),
        ("a: [\n", "file:not-a-yaml-mapping"),
        (
            "version: 1\nversion: 1\nroles: []\n",
            "file:not-a-yaml-mapping",
        ),
    ] {
        p.write(text);
        assert_eq!(
            check(&p.root()),
            (format!("refused:agent-roles:{want}\n"), 1),
            "{text}"
        );
    }
    p.write(&"#".repeat(MAX_FILE_BYTES as usize + 1));
    assert_eq!(check(&p.root()).0, "refused:agent-roles:file:too-long\n");
}

#[test]
fn twelve_roles_are_accepted_and_thirteen_refused() {
    let p = Project::new("count");
    for (n, want) in [
        (12, "ok:agent-roles:12"),
        (13, "refused:agent-roles:roles:more-than-12"),
    ] {
        let roles: String = (0..n)
            .map(|i| FINDER.replace("lemma-finder", &format!("r{i:02}")))
            .collect();
        p.write(&format!("version: 1\nroles:{roles}"));
        assert_eq!(check(&p.root()).0.lines().last(), Some(want));
    }
}

/// A prompt or the file itself behind a symlink that leaves the project.
#[cfg(unix)]
#[test]
fn a_symlink_out_of_the_project_is_refused() {
    use std::os::unix::fs::symlink;
    let p = Project::new("links");
    let prompt = p.root().join("agents/prover.md");
    p.write(&good());
    std::fs::remove_file(&prompt).unwrap();
    symlink("../../outside.md", &prompt).unwrap();
    assert_eq!(
        check(&p.root()).0,
        "refused:agent-roles:prompt_file:outside-project:prover\n"
    );
    // One that stays inside is fine.
    std::fs::write(p.root().join("real.md"), "Prove it.").unwrap();
    std::fs::remove_file(&prompt).unwrap();
    symlink("../real.md", &prompt).unwrap();
    assert_eq!(check(&p.root()).1, 0);

    let file = p.root().join(RELATIVE_PATH);
    std::fs::rename(&file, p.0.join("roles.yaml")).unwrap();
    symlink(p.0.join("roles.yaml"), &file).unwrap();
    assert_eq!(
        check(&p.root()).0,
        "refused:agent-roles:file:outside-project\n"
    );
}

#[test]
fn the_report_claims_no_limit_that_no_test_has_shown() {
    let p = Project::new("report");
    assert_eq!(check(&p.root()), ("ok:agent-roles:none\n".into(), 0));
    p.write(&good());
    let (out, code) = check(&p.root());
    assert_eq!(code, 0);
    assert!(
        out.starts_with(
            "role prover tier=cloud-small turns=8 read-only=no\n  \
         claude-code tools=prompt-only turns=prompt-only\n  \
         opencode tools=prompt-only turns=prompt-only\n  \
         codex unavailable:harness-has-no-tool-limit\n"
        ),
        "{out}"
    );
    assert!(
        out.contains("role lemma-finder tier=local-small turns=4 read-only=yes\n"),
        "{out}"
    );
    assert!(
        out.ends_with("ok:agent-roles:2\n") && !out.contains("enforced"),
        "{out}"
    );
}
