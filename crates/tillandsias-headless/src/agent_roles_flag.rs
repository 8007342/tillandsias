//! The host-only flag that lets a forge write a project's agent roles
//! (order 3001-mpym, openspec/changes/project-agent-roles task 4).
//!
//! DARK: off unless the host's own environment says `1`, `on` or `true`. Off,
//! the forge gets no variable at all, so its entrypoint writes nothing new.
//! Only the operator turns it on; the flag's row carries its deadline.
//!
//! @trace order:3001-mpym, spec:project-agent-roles

pub(crate) const FLAG: &str = "TILLANDSIAS_AGENT_ROLES";

/// The `--env` pair for a forge, or nothing while the flag is off.
pub(crate) fn forge_env_args() -> Vec<String> {
    env_args_from(std::env::var(FLAG).ok().as_deref())
}

fn env_args_from(value: Option<&str>) -> Vec<String> {
    // The same words as the other host flags: `1`, `on` or `true`, nothing else.
    let on = value
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true"));
    if on {
        vec!["--env".into(), format!("{FLAG}=1")]
    } else {
        Vec::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn off_the_forge_gets_no_variable_at_all() {
        for off in [
            None,
            Some(""),
            Some("0"),
            Some("off"),
            Some("false"),
            Some("yes"),
            Some("2"),
        ] {
            assert!(env_args_from(off).is_empty(), "{off:?}");
        }
    }

    #[test]
    fn on_the_forge_gets_exactly_one_pair() {
        for on in ["1", "on", "true", " ON "] {
            assert_eq!(
                env_args_from(Some(on)),
                ["--env", "TILLANDSIAS_AGENT_ROLES=1"],
                "{on:?}"
            );
        }
    }
}
