//! ORDER 3125-h3c3: which stored files a project's own rules would let go.
//!
//! @trace order:3125-h3c3
//! (design: openspec/changes/r2-storage-tools, section 7)
//!
//! This makes a list and nothing else; no code here can delete. The rules come
//! from the project's default branch, never from an agent's working copy.

use crate::r2_store::Listed;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

pub(crate) const POLICY: &str = ".tillandsias/r2-policy.toml";
const DAY_S: u64 = 86_400;
/// The list may be long; an agent needs its start and its sums.
const SHOWN: usize = 100;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Policy {
    /// List files only until this much is left.
    free_down_to_gb: u64,
    #[serde(default)]
    rule: Vec<Rule>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Rule {
    /// `clips/{shot}/*.mp4`: `*` is any text and `{name}` too, both inside one
    /// folder; files with the same `{name}`s are one group.
    files: String,
    keep_newest: usize,
    #[serde(default = "month")]
    min_age_days: u64,
}

fn month() -> u64 {
    30
}

impl Policy {
    pub fn read(text: &str) -> Result<Self, &'static str> {
        let p: Policy = toml::from_str(text).map_err(|_| "policy-unreadable")?;
        if p.rule.is_empty() || p.rule.iter().any(|r| pieces(&r.files).is_none()) {
            return Err("policy-bad-rule");
        }
        // One version of everything stays, whatever a file says.
        if p.rule.iter().any(|r| r.keep_newest == 0) {
            return Err("policy-keeps-nothing");
        }
        Ok(p)
    }
}

/// `clips/`, any, `/`, any, `.mp4`; true where the text names the group.
fn pieces(pattern: &str) -> Option<Vec<Result<String, bool>>> {
    let (mut out, mut text, mut it) = (Vec::new(), String::new(), pattern.chars());
    while let Some(c) = it.next() {
        let named = match c {
            '*' => false,
            '{' => {
                let name: String = it.by_ref().take_while(|c| *c != '}').collect();
                if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
                    return None;
                }
                true
            }
            '}' => return None,
            c => {
                text.push(c);
                continue;
            }
        };
        // Two open parts side by side could be split anywhere.
        if text.is_empty() && matches!(out.last(), Some(Err(_))) {
            return None;
        }
        if !text.is_empty() {
            out.push(Ok(std::mem::take(&mut text)));
        }
        out.push(Err(named));
    }
    if !text.is_empty() {
        out.push(Ok(text));
    }
    (!out.is_empty()).then_some(out)
}

/// The group `key` falls in, or `None` when the pattern is not about it. The
/// first way to fit wins, shortest open parts first.
fn group(p: &[Result<String, bool>], key: &str) -> Option<Vec<String>> {
    match p.split_first() {
        None => key.is_empty().then(Vec::new),
        Some((Ok(text), rest)) => group(rest, key.strip_prefix(text.as_str())?),
        Some((Err(named), rest)) => {
            let folder_end = key.find('/').unwrap_or(key.len());
            key.char_indices()
                .map(|(i, c)| i + c.len_utf8())
                .take_while(|end| *end <= folder_end)
                .find_map(|end| {
                    let mut g = group(rest, &key[end..])?;
                    if *named {
                        g.insert(0, key[..end].to_string());
                    }
                    Some(g)
                })
        }
    }
}

/// What would go, oldest first, and why the rest stays.
pub(crate) fn plan(
    policy: &Policy,
    listed: &[Listed],
    protected: &BTreeSet<String>,
    now: u64,
) -> Value {
    let used: u64 = listed.iter().map(|o| o.1).sum();
    let target = policy.free_down_to_gb * 1_000_000_000;
    let rules: Vec<_> = policy
        .rule
        .iter()
        .filter_map(|r| Some((pieces(&r.files)?, r)))
        .collect();
    let mut kept: BTreeMap<&str, u64> = BTreeMap::new();
    type Dated<'a> = Vec<(u64, &'a Listed)>;
    let mut groups: BTreeMap<(usize, Vec<String>), Dated> = BTreeMap::new();
    for o in listed {
        let found = rules
            .iter()
            .enumerate()
            .find_map(|(i, (p, _))| Some((i, group(p, &o.0)?)))
            .filter(|_| !o.0.starts_with("state/"));
        let Some(g) = found else {
            *kept.entry("no rule").or_default() += 1;
            continue;
        };
        // A date nobody can read counts as new.
        let at = chrono::DateTime::parse_from_rfc3339(&o.2)
            .map_or(u64::MAX, |d| d.timestamp().max(0) as u64);
        groups.entry(g).or_default().push((at, o));
    }
    let mut may_go: Vec<(u64, &Listed)> = Vec::new();
    for ((i, _), mut files) in groups {
        let rule = rules[i].1;
        files.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.0.cmp(&a.1.0)));
        for (n, (at, o)) in files.into_iter().enumerate() {
            let why = if protected.contains(&o.0) {
                "approved or pinned"
            } else if n < rule.keep_newest {
                "newest of its group"
            } else if now.saturating_sub(at) < rule.min_age_days * DAY_S {
                "too young"
            } else {
                may_go.push((at, o));
                continue;
            };
            *kept.entry(why).or_default() += 1;
        }
    }
    may_go.sort_by(|a, b| (a.0, &a.1.0).cmp(&(b.0, &b.1.0)));
    let (mut left, mut go) = (used, Vec::new());
    for (_, o) in may_go {
        if left <= target {
            *kept.entry("not needed").or_default() += 1;
            continue;
        }
        left -= o.1;
        go.push(json!({"key": o.0, "size": o.1, "date": o.2}));
    }
    let n = go.len();
    go.truncate(SHOWN);
    json!({
        "dry_run": true,
        "note": "Nothing was deleted. This is what the project's rules would let go; show it to the user.",
        "would_delete": go,
        "would_delete_files": n,
        "would_free_bytes": used - left,
        "stored_bytes": {"now": used, "after": left, "goal": target},
        "goal_reached": left <= target,
        "kept": kept,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_798_750_000; // 2026-12-31
    const GB: u64 = 1_000_000_000;

    fn file(key: &str, gb: u64, day: &str) -> Listed {
        (key.into(), gb * GB, format!("2026-{day}T00:00:00.000Z"))
    }
    fn policy(goal: u64) -> Policy {
        Policy::read(&format!(
            "free_down_to_gb = {goal}\n[[rule]]\nfiles = \"clips/{{shot}}/*.mp4\"\nkeep_newest = 1\n"
        ))
        .unwrap()
    }
    fn keys(v: &Value) -> Vec<&str> {
        let a = v["would_delete"].as_array().unwrap();
        a.iter().map(|x| x["key"].as_str().unwrap()).collect()
    }

    #[test]
    fn r2_evict_lists_old_versions_oldest_first_and_only_as_many_as_needed() {
        let all = [
            file("clips/a/1.mp4", 2, "10-03"),
            file("clips/a/2.mp4", 2, "10-01"),
            file("clips/a/3.mp4", 2, "10-09"),
            file("clips/b/1.mp4", 2, "01-01"),
            file("clips/a/4.mp4", 2, "12-30"),
            file("notes.txt", 1, "01-01"),
        ];
        let none = BTreeSet::new();
        let v = plan(&policy(0), &all, &none, NOW);
        // b/1 is its group's only one, a/4 the newest of its own.
        assert_eq!(
            keys(&v),
            ["clips/a/2.mp4", "clips/a/1.mp4", "clips/a/3.mp4"]
        );
        assert_eq!(
            (&v["goal_reached"], &v["dry_run"]),
            (&json!(false), &json!(true))
        );
        assert_eq!(v["kept"], json!({"newest of its group": 2, "no rule": 1}));
        let v = plan(&policy(8), &all, &none, NOW);
        assert_eq!(keys(&v), ["clips/a/2.mp4", "clips/a/1.mp4"]);
        assert_eq!(
            (&v["goal_reached"], &v["stored_bytes"]["after"]),
            (&json!(true), &json!(7 * GB))
        );
        assert!(keys(&plan(&policy(11), &all, &none, NOW)).is_empty());
    }

    #[test]
    fn r2_evict_never_lists_protected_young_undated_or_state_files() {
        let p =
            Policy::read("free_down_to_gb = 0\n[[rule]]\nfiles = \"{dir}/*\"\nkeep_newest = 1\n")
                .unwrap();
        let mut undated = file("clips/undated", 1, "01-01");
        undated.2 = "yesterday".into();
        let all = [
            file("clips/liked", 1, "01-01"),
            file("clips/young", 1, "12-15"),
            undated,
            file("clips/new", 1, "12-30"),
            file("state/pins.json", 1, "01-01"),
            file("state/z", 1, "01-02"),
            file("clips/old", 1, "01-01"),
        ];
        let v = plan(&p, &all, &BTreeSet::from(["clips/liked".to_string()]), NOW);
        assert_eq!(keys(&v), ["clips/old"]);
    }

    #[test]
    fn r2_evict_patterns_stay_inside_a_folder_and_bad_rules_are_refused() {
        let g = |p: &str, k: &str| group(&pieces(p).unwrap(), k);
        assert_eq!(
            g("clips/{shot}/*.mp4", "clips/s1/a.mp4"),
            Some(vec!["s1".into()])
        );
        assert_eq!(g("{a}-v*.png", "x-y-v2.png"), Some(vec!["x-y".into()]));
        for k in [
            "clips/s1/deep/a.mp4",
            "clips/s1/a.mp4x",
            "clips//a.mp4",
            "xclips/s1/a.mp4",
        ] {
            assert_eq!(g("clips/{shot}/*.mp4", k), None, "{k}");
        }
        let rule = |f: &str, n: usize| {
            format!("free_down_to_gb = 1\n[[rule]]\nfiles = \"{f}\"\nkeep_newest = {n}\n")
        };
        assert!(Policy::read(&rule("a/*", 1)).is_ok());
        for bad in [
            rule("a/*", 0),
            rule("", 1),
            rule("a/{", 1),
            rule("a/**", 1),
            rule("a/*", 1) + "min_age = 0\n",
            "free_down_to_gb = 1\n".into(),
        ] {
            assert!(Policy::read(&bad).is_err(), "{bad}");
        }
    }
}
