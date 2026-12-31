//! Order 1969-7qm7: the host tool surface, grouped by what each tool DOES.
//!
//! One lane socket (the forge registers it as the `host-browser` MCP server)
//! serves every host-side tool: the web preview lifecycle, the opt-in
//! toolchains, local image generation, the ComfyUI studio pipeline, the host
//! browser windows, the read-only Cloudflare reads and the web-studio co-edit
//! tools. Nothing in the names said so: `publish_local` / `service_*` /
//! `toolchain_prepare` / `studio_*` sat beside `browser.*`, `image.*`,
//! `studio.*` and `cloudflare.*`, and agents could not tell from the list
//! which tool starts a sibling container, which generates an image and which
//! only reads.
//!
//! This module holds the one index of the surface, in three forms that cannot
//! drift because they are rendered from the same table:
//!
//! - the `instructions` text the `initialize` reply carries (what an MCP
//!   client shows the agent FIRST, before any tool is called);
//! - the `tillandsias.index` tool, for a harness that drops `instructions`;
//! - the deprecated-alias table: every flat name keeps working for one
//!   release as an alias of its namespaced canonical name, and is listed
//!   LAST with a description that names the canonical tool.
//!
//! Behaviour is identical under either name: [`canonical`] rewrites the alias
//! before dispatch, and the dispatcher only ever sees canonical names.
//! @trace order:1969-7qm7, spec:host-browser-mcp, spec:mcp-tool-socket

/// A tool renamed into its group. `(canonical, deprecated alias)`.
///
/// The alias is accepted by `tools/call` and listed, deprecated, after every
/// canonical tool. It is removed one release after 1969-7qm7 ships.
pub(crate) const RENAMED: &[(&str, &str)] = &[
    ("preview.publish", "publish_local"),
    ("preview.status", "service_status"),
    ("preview.stop", "service_stop"),
    ("preview.reload", "service_reload"),
    ("preview.logs", "service_logs"),
    ("toolchain.prepare", "toolchain_prepare"),
    ("webstudio.options", "studio_options"),
    ("webstudio.open", "studio_open"),
    ("webstudio.changes", "studio_changes"),
    ("webstudio.publish_request", "studio_publish_request"),
];

/// The name the dispatcher runs: the canonical name for a deprecated alias,
/// `name` itself otherwise.
pub(crate) fn canonical(name: &str) -> &str {
    RENAMED
        .iter()
        .find(|(_, old)| *old == name)
        .map_or(name, |(new, _)| *new)
}

/// The deprecated alias of a canonical name, when it has one.
pub(crate) fn deprecated_alias(canonical: &str) -> Option<&'static str> {
    RENAMED
        .iter()
        .find(|(new, _)| *new == canonical)
        .map(|(_, old)| *old)
}

/// One group of the index: its prefix, what it is for, and what it starts.
pub(crate) struct Group {
    pub prefix: &'static str,
    pub does: &'static str,
    pub starts: &'static str,
    pub use_when: &'static str,
}

/// The groups in the order `tools/list` advertises them.
pub(crate) const GROUPS: &[Group] = &[
    Group {
        prefix: "preview.*",
        does: "publish, inspect, reload, stop and read the logs of this project's local WEB preview (www.<project>.localhost)",
        starts: "preview.publish starts a sibling web container on the enclave (static or local Wrangler); the others act on it",
        use_when: "the user wants the project hosted or served locally; not for a framework dev server (run that in the forge)",
    },
    Group {
        prefix: "toolchain.*",
        does: "prepare an opt-in toolchain image (flutter, lean or blender) shared beside the forge",
        starts: "toolchain.prepare builds the toolchain image once; the forge's `flutter`, `lean`, `lake`, `lean-mcp` and `blender-python` commands call it for you",
        use_when: "a toolchain command reports runtime_not_ready",
    },
    Group {
        prefix: "image.*",
        does: "generate images locally with stable-diffusion.cpp (no hosted service, no cost)",
        starts: "image.generate starts the engine container on the host GPU queue on first use; models download only with the user's consent token",
        use_when: "the user asks for a picture, sprite, texture or concept art",
    },
    Group {
        prefix: "studio.*",
        does: "the headless ComfyUI studio pipeline: run a committed workflow, validate a family spec, finish pixels, lay out a contact sheet, key footage",
        starts: "studio.run_workflow and studio.key_footage queue GPU work in the project's studio container (it must be running: studio.start {} starts it on demand, studio.status says whether it runs); validate_family, finish_pixels and contact_sheet start nothing and use no GPU",
        use_when: "the project commits ComfyUI workflows or art family specs under art/",
    },
    Group {
        prefix: "browser.*",
        does: "open and drive browser windows ON THE HOST for project-local URLs (the forge has no browser binary)",
        starts: "browser.open starts a host browser window (visible or headless); dev: true adds CDP, eval, console and network tails",
        use_when: "you need to see, screenshot, click or debug a page the preview or a dev server serves",
    },
    Group {
        prefix: "cloudflare.*",
        does: "read-only (GET) views of the operator's own Cloudflare account: accounts, zones, workers, builds, pages",
        starts: "nothing; call cloudflare.scope_probe first to learn which reads the stored sign-in permits",
        use_when: "the user asks what is deployed, built or configured on their Cloudflare account",
    },
    Group {
        prefix: "r2.*",
        does: "this project's private file storage at Cloudflare R2; listed only where the user opened it for this project (r2.usage says what is missing)",
        starts: "r2.put uploads one file; nothing stored is ever replaced",
        use_when: "the user wants a finished file on their web pages or on another computer",
    },
    Group {
        prefix: "cloud.*",
        does: "read-only usage of the operator's cloud accounts: GitHub Actions and Cloudflare Workers Builds minutes used against their free-tier caps (1966-47vt)",
        starts: "nothing; cloud.usage reads with the host's stored GitHub App and Cloudflare tokens and names any permission a provider refuses",
        use_when: "before a release, a merge to main or a deploy, or when the user asks how much of the month's free build minutes are left",
    },
    // 2094-ay52 / 2095-kgdj: design section 6.
    Group {
        prefix: "queue.*",
        does: "start a heavy job when this computer has room for it, and attend it: other projects' jobs and yours take turns, and a job may be stopped and requeued instead of freezing the machine. Costs no cloud tokens; a lane sees only its own jobs",
        starts: "queue.submit starts your declared command (an argv, no shell; idempotent and a class light, build or heavy are required) when memory allows; no model and no container is started by queueing. Only if memory is critically short and no queued job is left to stop, the forge using the most memory is frozen, never killed",
        use_when: "any compile, test suite, image build or batch that uses many cores or several GiB, split into bundles of about 30 minutes that are safe to restart. Prefer it over running the command yourself: a job started outside the queue is not protected and can stall every project on this computer",
    },
    Group {
        prefix: "watch.*",
        does: "wait for a queued job's next event inside one call (watch.wait, at most 9 minutes; a return at the bound is not an event)",
        starts: "nothing; it costs no tokens while it waits",
        use_when: "you would otherwise sleep and look, or schedule a wake",
    },
    Group {
        prefix: "webstudio.*",
        does: "co-edit this project in a visual web studio (GrapesJS, Decap, Tina, Puck, Onlook) that the operator opens",
        starts: "webstudio.open STARTS the studio through the tray and opens the dev Chromium window; webstudio.changes reads the saves it committed",
        use_when: "the user wants to author the site interactively beside you",
    },
];

/// The index tool's name.
pub(crate) const INDEX_TOOL: &str = "tillandsias.index";

/// The text an agent sees first: the `initialize` reply's `instructions`.
pub(crate) fn instructions() -> String {
    let mut s = String::from(
        "Tillandsias host tools (one MCP socket, registered in the forge as `host-browser`). \
         Every tool acts on THIS lane's project only; the host attributes the project from the socket, never from arguments. \
         Groups, by what they do:\n",
    );
    for g in GROUPS {
        s.push_str(&format!(
            "- {}: {}. Starts: {}. Use when: {}.\n",
            g.prefix, g.does, g.starts, g.use_when
        ));
    }
    s.push_str(&format!(
        "- {INDEX_TOOL}: this index, as a tool result.\n\
         The list carries short descriptions; {INDEX_TOOL} {{\"tool\": \"<name>\"}} returns one tool's whole text.\n\
         Deprecated flat names ({}) still work when called but are not listed; use the namespaced name.",
        RENAMED
            .iter()
            .map(|(new, old)| format!("{old} -> {new}"))
            .collect::<Vec<_>>()
            .join(", ")
    ));
    s
}

/// `tillandsias.index {}`: the same index, as a tool.
pub(crate) fn index_descriptor() -> serde_json::Value {
    serde_json::json!({
        "name": INDEX_TOOL,
        "description": "Which host tool does what, grouped: preview.* (local web preview, starts a sibling web container), toolchain.* (flutter or lean image), image.* (local image generation), studio.* (headless ComfyUI pipeline), browser.* (host browser windows), cloudflare.* (read-only account views), queue.* (start a heavy job when the computer has room), watch.* (wait for a queued job's next event), webstudio.* (visual co-edit studios). Call it when you are unsure which tool starts what. Listed descriptions are short: one that ends in [more] is cut, and tool: <name> returns that tool's whole description and schema. Starts nothing.",
        "inputSchema": { "type": "object", "properties": {
            "tool": { "type": "string", "description": "Optional: one tool's name, for its whole text." }
        } }
    })
}

/// The index as a tool result.
pub(crate) fn index_result() -> serde_json::Value {
    serde_json::json!({
        "groups": GROUPS.iter().map(|g| serde_json::json!({
            "prefix": g.prefix, "does": g.does, "starts": g.starts, "use_when": g.use_when
        })).collect::<Vec<_>>(),
        "deprecated_aliases": RENAMED.iter().map(|(new, old)| serde_json::json!({
            "alias": old, "canonical": new
        })).collect::<Vec<_>>(),
        "instructions": instructions(),
    })
}

/// A listed descriptor for the deprecated alias of `canonical`: the same
/// schema, a description that names the canonical tool.
pub(crate) fn deprecated_descriptor(canonical: &serde_json::Value) -> Option<serde_json::Value> {
    let name = canonical["name"].as_str()?;
    let alias = deprecated_alias(name)?;
    let mut d = canonical.clone();
    d["name"] = serde_json::json!(alias);
    d["description"] = serde_json::json!(format!(
        "Deprecated alias of {name} (1969-7qm7; removed one release later). Use {name}. {}",
        canonical["description"].as_str().unwrap_or("")
    ));
    Some(d)
}

/// Re-list `canonical_tools` with every renamed tool's deprecated alias
/// appended after all of them, in table order.
pub(crate) fn with_deprecated_aliases(
    canonical_tools: Vec<serde_json::Value>,
) -> Vec<serde_json::Value> {
    let mut out = canonical_tools;
    let aliases: Vec<serde_json::Value> = RENAMED
        .iter()
        .filter_map(|(new, _)| out.iter().find(|t| t["name"] == *new))
        .filter_map(deprecated_descriptor)
        .collect();
    out.extend(aliases);
    out
}

/// Longest listed tool description, and longest listed argument description.
/// A first sentence longer than this is kept whole: never cut mid-sentence.
const SHORT_TOOL: usize = 200;
const SHORT_ARG: usize = 110;

/// The leading whole sentences of `text` that fit in `cap`, then `[more]` when
/// anything was left out. What a tool starts is never left out silently: a
/// dropped "Starts nothing." is kept.
fn shorten(text: &str, cap: usize) -> String {
    if text.len() <= cap {
        return text.to_string();
    }
    let mut ends: Vec<usize> = text
        .match_indices(". ")
        .map(|(i, _)| i + 1)
        .filter(|e| !["e.g.", "i.e."].iter().any(|a| text[..*e].ends_with(a)))
        .collect();
    ends.push(text.len());
    let end = ends
        .iter()
        .copied()
        .take_while(|e| *e <= cap)
        .last()
        .unwrap_or(ends[0]);
    if end == text.len() {
        return text.to_string();
    }
    let nothing = "Starts nothing.";
    let keep = if text[end..].contains(nothing) {
        format!(" {nothing}")
    } else {
        String::new()
    };
    format!("{}{keep} [more]", &text[..end])
}

/// Shorten every `description` inside a schema, and drop its `x-` annotations
/// (a client never validates against them).
fn compact_schema(v: &mut serde_json::Value) {
    match v {
        serde_json::Value::Object(o) => {
            o.retain(|k, _| !k.starts_with("x-"));
            for (k, x) in o.iter_mut() {
                match x.as_str() {
                    Some(d) if k == "description" => *x = shorten(d, SHORT_ARG).into(),
                    _ => compact_schema(x),
                }
            }
        }
        serde_json::Value::Array(a) => a.iter_mut().for_each(compact_schema),
        _ => {}
    }
}

/// What `tools/list` answers by default. Every agent pays for this list in its
/// first turn: at full length it was about 13k tokens, which with the other
/// servers left a local model no room to work and OpenCode compacted the
/// conversation after almost every step (memo, 2026-12-27). Same tools, same
/// arguments; [`INDEX_TOOL`] with `tool` returns the whole text of one, and
/// `tools/list` with `{"full": true}` the whole list.
pub(crate) fn compact_listing(tools: Vec<serde_json::Value>) -> Vec<serde_json::Value> {
    tools
        .into_iter()
        .map(|mut t| {
            if t["name"] != INDEX_TOOL
                && let Some(d) = t["description"].as_str()
            {
                t["description"] = shorten(d, SHORT_TOOL).into();
            }
            compact_schema(&mut t["inputSchema"]);
            t
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shorten_keeps_whole_sentences_and_says_when_it_cut() {
        assert_eq!(shorten("One. Two.", 20), "One. Two.");
        assert_eq!(shorten("One two. Three four five.", 12), "One two. [more]");
        assert_eq!(
            shorten("A first sentence over the cap. Next.", 5),
            "A first sentence over the cap. [more]"
        );
        assert_eq!(
            shorten("Read it. Long detail here, really. Starts nothing.", 10),
            "Read it. Starts nothing. [more]"
        );
        assert_eq!(
            shorten("Name it, e.g. Foo or bar. More.", 5),
            "Name it, e.g. Foo or bar. [more]"
        );
        // No sentence end inside the text: nothing to cut at.
        assert_eq!(
            shorten("no sentence end at all", 5),
            "no sentence end at all"
        );
    }

    #[test]
    fn compact_listing_keeps_names_and_arguments() {
        let full = serde_json::json!({"name": "a.b", "description": format!("Do it. {}", "x".repeat(300)),
            "inputSchema": {"type": "object", "required": ["description"], "properties": {
                "description": {"type": "string", "description": format!("Short. {}", "y".repeat(200)), "x-note": 1}}}});
        let c = compact_listing(vec![full]).remove(0);
        assert_eq!(c["description"], "Do it. [more]");
        let arg = &c["inputSchema"]["properties"]["description"];
        assert_eq!(arg["type"], "string");
        assert_eq!(arg["description"], "Short. [more]");
        assert!(arg.get("x-note").is_none());
        assert_eq!(c["inputSchema"]["required"][0], "description");
    }

    #[test]
    fn every_alias_resolves_to_its_canonical_and_canonical_is_fixed() {
        for (new, old) in RENAMED {
            assert_eq!(canonical(old), *new);
            assert_eq!(canonical(new), *new);
            assert_eq!(deprecated_alias(new), Some(*old));
        }
        assert_eq!(canonical("browser.open"), "browser.open");
        assert_eq!(deprecated_alias("browser.open"), None);
    }

    #[test]
    fn canonical_names_are_namespaced_and_aliases_are_not() {
        for (new, old) in RENAMED {
            assert!(new.contains('.'), "{new}");
            assert!(!old.contains('.'), "{old}");
            let prefix = new.split('.').next().unwrap();
            assert!(
                GROUPS.iter().any(|g| g.prefix == format!("{prefix}.*")),
                "{new} belongs to a listed group"
            );
        }
    }

    #[test]
    fn the_instructions_name_what_each_group_starts() {
        let text = instructions();
        for g in GROUPS {
            assert!(text.contains(g.prefix), "{}", g.prefix);
            assert!(text.contains(g.starts), "{}", g.prefix);
        }
        assert!(text.contains("sibling web container"));
        assert!(text.contains("host browser window"));
        assert!(text.contains("studio container"));
        // 1969-cfyt: the studio starts on demand, never by config + relaunch.
        assert!(text.contains("studio.start {}"));
        assert!(!text.contains(".tillandsias/config.toml"));
        for (new, old) in RENAMED {
            assert!(text.contains(&format!("{old} -> {new}")));
        }
    }

    #[test]
    fn deprecated_descriptor_keeps_the_schema_and_names_the_canonical_tool() {
        let canon = serde_json::json!({
            "name": "preview.publish",
            "description": "Publish.",
            "inputSchema": { "type": "object", "required": ["category"] }
        });
        let d = deprecated_descriptor(&canon).unwrap();
        assert_eq!(d["name"], "publish_local");
        assert_eq!(d["inputSchema"], canon["inputSchema"]);
        let desc = d["description"].as_str().unwrap();
        assert!(desc.starts_with("Deprecated alias of preview.publish"));
        assert!(desc.ends_with("Publish."));
        assert!(deprecated_descriptor(&serde_json::json!({"name": "browser.open"})).is_none());
    }

    #[test]
    fn aliases_are_listed_after_every_canonical_tool() {
        let tools = with_deprecated_aliases(vec![
            serde_json::json!({"name": "preview.publish", "description": "a", "inputSchema": {}}),
            serde_json::json!({"name": "browser.open", "description": "b", "inputSchema": {}}),
            serde_json::json!({"name": "webstudio.open", "description": "c", "inputSchema": {}}),
        ]);
        let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(
            names,
            [
                "preview.publish",
                "browser.open",
                "webstudio.open",
                "publish_local",
                "studio_open"
            ]
        );
    }
}

/// 2095-kgdj: in-forge agents read the queue's three sentences (queue heavy
/// work; make it idempotent and bundle it; wait with watch.wait) in the
/// forge-wide guidance and in the forge-quick-intro skill.
#[cfg(test)]
mod queue_guidance_tests {
    #[test]
    fn the_forge_guidance_and_quick_intro_name_the_queue() {
        let root = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..");
        for rel in [
            "images/default/config-overlay/mcp/forge-agent-guidance.md",
            "skills/forge-quick-intro/SKILL.md",
        ] {
            let text = std::fs::read_to_string(root.join(rel)).unwrap();
            for needle in ["queue.submit", "idempotent", "watch.wait"] {
                assert!(text.contains(needle), "{rel} names {needle}");
            }
        }
    }
}
