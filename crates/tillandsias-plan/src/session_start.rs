//! ORDER 3074-nr74 — `policy session-start --hook`: the forge Claude session's
//! SessionStart hook. When the project has `plan/resume.md`, the session starts
//! with its first `## ` section (at most [`MAX_LINES`] lines) and a one-line
//! pointer to the rest; with no such file it adds nothing. The injected text is
//! agent-facing: wording approved by the operator 2026-12-24.

use std::path::Path;

/// Lines of the first section kept; a long section is cut and says so.
pub const MAX_LINES: usize = 60;
/// Claude Code caps a hook's additionalContext at 10 000 characters; stay under.
pub const MAX_CHARS: usize = 9_000;
/// 3074-nr74: the pointer line after the excerpt (wording approved by the operator 2026-12-24).
pub const POINTER: &str = "more: plan/resume.md; ask plan_answer / experts_retrieve";

/// The first `## ` section of a resume document, from its heading to the next
/// `## ` heading, at most [`MAX_LINES`] lines. None when it has no such section.
pub fn first_section(text: &str) -> Option<String> {
    let mut lines = text.lines().skip_while(|l| !l.starts_with("## "));
    let head = lines.next()?;
    let mut out = vec![head.to_string()];
    let mut cut = false;
    for l in lines {
        if l.starts_with("## ") {
            break;
        }
        if out.len() == MAX_LINES {
            cut = true;
            break;
        }
        out.push(l.to_string());
    }
    while out.len() > 1 && out.last().is_some_and(|l| l.trim().is_empty()) {
        out.pop();
    }
    if cut {
        out.push("… (cut; the rest is in plan/resume.md)".to_string());
    }
    Some(out.join("\n"))
}

/// The additionalContext for the project at `root`, or None when it has no
/// `plan/resume.md` (or the file has no `## ` section).
pub fn context_for(root: &Path) -> Option<String> {
    let text = std::fs::read_to_string(root.join("plan").join("resume.md")).ok()?;
    let mut s = first_section(&text)?;
    if s.len() > MAX_CHARS {
        let mut cut = MAX_CHARS;
        while !s.is_char_boundary(cut) {
            cut -= 1;
        }
        s.truncate(cut);
        s.push_str("\n…");
    }
    Some(format!("{s}\n\n{POINTER}"))
}

/// The SessionStart hook answer Claude Code reads, or None to stay silent.
pub fn hook_json(root: &Path) -> Option<String> {
    let ctx = context_for(root)?;
    Some(
        serde_json::json!({"hookSpecificOutput": {
            "hookEventName": "SessionStart",
            "additionalContext": ctx,
        }})
        .to_string(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const RESUME: &str = "# Where to pick up (2026-12-24)\n\nintro line\n\n## Session 3 (newest)\nwork A\nwork B\n\n## Session 2\nolder\n## State\nold state\n";

    #[test]
    fn the_first_section_runs_to_the_next_heading() {
        let s = first_section(RESUME).expect("a section");
        assert!(s.starts_with("## Session 3 (newest)"), "{s}");
        assert!(s.contains("work B"), "{s}");
        assert!(!s.contains("Session 2") && !s.contains("intro line"), "{s}");
    }

    #[test]
    fn a_long_section_is_cut_at_the_line_cap_and_says_so() {
        let body: String = (0..200).map(|i| format!("line {i}\n")).collect();
        let s = first_section(&format!("## Only\n{body}")).expect("a section");
        assert_eq!(s.lines().count(), MAX_LINES + 1, "{s}");
        assert!(
            s.lines().last().unwrap_or("").contains("plan/resume.md"),
            "{s}"
        );
    }

    #[test]
    fn no_section_or_no_file_adds_nothing() {
        assert!(first_section("# Title only\nno sections\n").is_none());
        let dir = crate::test_scratch::dir("session-start-none");
        assert!(hook_json(&dir).is_none());
    }

    #[test]
    fn the_hook_answer_carries_the_excerpt_and_the_pointer() {
        let dir = crate::test_scratch::dir("session-start-some");
        std::fs::create_dir_all(dir.join("plan")).unwrap();
        std::fs::write(dir.join("plan").join("resume.md"), RESUME).unwrap();
        let v: serde_json::Value =
            serde_json::from_str(&hook_json(&dir).expect("an answer")).unwrap();
        assert_eq!(v["hookSpecificOutput"]["hookEventName"], "SessionStart");
        let ctx = v["hookSpecificOutput"]["additionalContext"]
            .as_str()
            .unwrap_or("");
        assert!(ctx.contains("work A") && ctx.ends_with(POINTER), "{ctx}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
