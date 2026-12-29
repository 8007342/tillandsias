//! `param_set` (2722-eyvg, lane A of openspec change
//! router-adaptive-runtime-and-ab-testing): the canonical form and id of the
//! runtime parameters a local model runs with. The Rust twin of
//! `paramSetId()` in images/default/opencode-router.mjs and of
//! scripts/lua/check-lane-param-sets.lua; all three are held to the shared
//! vectors in scripts/lua/testdata/param-set/vectors.json.
//!
//! CANONICAL FORM. A param_set is a flat object whose values are strings or
//! non-negative integers. Its canonical form is one `key=value` line per
//! field, keys in ascending byte order, lines joined by `\n`, no trailing
//! newline. Integers are written in decimal. A key is `[a-z0-9_]+`; a string
//! value is non-empty and holds no `=`, `\n` or `\r`.
//!
//! ID. The first 12 lowercase hex digits of sha256 over the canonical form's
//! UTF-8 bytes. Any parameter change is a new id, so A/B attribution is by id.
//!
//! @trace order:2722-eyvg

use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

/// Hex digits in a param_set id.
pub const ID_HEX_LEN: usize = 12;

/// Why a param_set has no canonical form.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParamSetError {
    Empty,
    BadKey(String),
    BadValue(String),
}

impl std::fmt::Display for ParamSetError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ParamSetError::Empty => write!(f, "param-set:empty"),
            ParamSetError::BadKey(k) => write!(f, "param-set:bad-key:{k}"),
            ParamSetError::BadValue(k) => write!(f, "param-set:bad-value:{k}"),
        }
    }
}

/// The canonical `key=value` form of a param_set. Keys starting with `_`
/// (documentation) are not parameters and are skipped.
pub fn canonical(fields: &Map<String, Value>) -> Result<String, ParamSetError> {
    let mut lines: Vec<(String, String)> = Vec::new();
    for (k, v) in fields {
        if k.starts_with('_') {
            continue;
        }
        if k.is_empty()
            || !k
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
        {
            return Err(ParamSetError::BadKey(k.clone()));
        }
        let val = match v {
            Value::Number(n) => n
                .as_u64()
                .map(|n| n.to_string())
                .ok_or_else(|| ParamSetError::BadValue(k.clone()))?,
            Value::String(s) if !s.is_empty() && !s.contains(['=', '\n', '\r']) => s.clone(),
            _ => return Err(ParamSetError::BadValue(k.clone())),
        };
        lines.push((k.clone(), val));
    }
    if lines.is_empty() {
        return Err(ParamSetError::Empty);
    }
    lines.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    Ok(lines
        .iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("\n"))
}

/// The 12-hex id of a param_set.
pub fn id(fields: &Map<String, Value>) -> Result<String, ParamSetError> {
    let c = canonical(fields)?;
    let digest = Sha256::digest(c.as_bytes());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    Ok(hex[..ID_HEX_LEN].to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    const VECTORS: &str = include_str!("../../../scripts/lua/testdata/param-set/vectors.json");
    const ROLE_MAP: &str = include_str!("../../../images/default/local-models-roles.json");

    fn obj(v: &Value) -> &Map<String, Value> {
        v.as_object().expect("object")
    }

    /// The shared vectors: the Lua check and the router are held to the same.
    #[test]
    fn the_shared_vectors_hold() {
        let v: Value = serde_json::from_str(VECTORS).unwrap();
        let cases = v["vectors"].as_array().unwrap();
        assert!(cases.len() >= 2);
        for c in cases {
            let f = obj(&c["fields"]);
            assert_eq!(canonical(f).unwrap(), c["canonical"].as_str().unwrap());
            assert_eq!(id(f).unwrap(), c["id"].as_str().unwrap());
        }
    }

    /// Every param_set in the role map is keyed by its own id (A3: one changed
    /// arg is a new id, so a stale key is caught here).
    #[test]
    fn every_role_map_param_set_is_keyed_by_its_id() {
        let v: Value = serde_json::from_str(ROLE_MAP).unwrap();
        let mut seen = 0;
        for (_, p) in obj(&v["profiles"]) {
            let Some(sets) = p.get("param_sets").and_then(Value::as_object) else {
                continue;
            };
            for (key, fields) in sets {
                assert_eq!(&id(obj(fields)).unwrap(), key, "param_set {key}");
                seen += 1;
            }
        }
        assert!(seen >= 3, "linux-cuda declares its three residents");
    }

    #[test]
    fn one_changed_value_is_a_new_id_and_key_order_is_irrelevant() {
        let a = serde_json::json!({"model": "m", "np": 4, "ctx_size": 65536});
        let b = serde_json::json!({"ctx_size": 65536, "np": 4, "model": "m"});
        let c = serde_json::json!({"model": "m", "np": 1, "ctx_size": 65536});
        assert_eq!(id(obj(&a)).unwrap(), id(obj(&b)).unwrap());
        assert_ne!(id(obj(&a)).unwrap(), id(obj(&c)).unwrap());
        assert_eq!(canonical(obj(&a)).unwrap(), "ctx_size=65536\nmodel=m\nnp=4");
    }

    #[test]
    fn malformed_param_sets_are_refused() {
        for (v, want) in [
            (serde_json::json!({}), "param-set:empty"),
            (serde_json::json!({"Np": 4}), "param-set:bad-key:Np"),
            (serde_json::json!({"np": -1}), "param-set:bad-value:np"),
            (serde_json::json!({"np": 1.5}), "param-set:bad-value:np"),
            (serde_json::json!({"fa": "a=b"}), "param-set:bad-value:fa"),
            (serde_json::json!({"fa": ""}), "param-set:bad-value:fa"),
            (serde_json::json!({"fa": true}), "param-set:bad-value:fa"),
        ] {
            assert_eq!(canonical(obj(&v)).unwrap_err().to_string(), want);
        }
    }
}
