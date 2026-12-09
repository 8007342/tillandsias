// @trace spec:inference-engine-slots
//! Engine slot abstraction and backend pinning per spec:inference-engine-slots.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
// @trace spec:inference-engine-slots
pub enum EngineKind {
    /// Lemonade Server, the inference container's one server (2719-psdf).
    Lemonade,
    Ollama,
    LlamaServer,
    HostNativeSidecar,
}

impl EngineKind {
    // @trace spec:inference-engine-slots
    pub fn as_str(&self) -> &'static str {
        match self {
            EngineKind::Lemonade => "lemonade",
            EngineKind::Ollama => "ollama",
            EngineKind::LlamaServer => "llama-server",
            EngineKind::HostNativeSidecar => "host-native-sidecar",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
// @trace spec:inference-engine-slots
pub struct EngineSlotDescriptor {
    pub slot_id: String,
    pub engine_kind: EngineKind,
    pub bound_device_class: String,
    pub lane: String, // "container" | "host-native"
    pub endpoint_url: String,
    pub readiness_url: String,
}

// @trace spec:inference-engine-slots
pub fn default_engine_kind() -> EngineKind {
    // 2719-psdf: the inference container runs Lemonade alone; the ollama
    // daemon and the TILLANDSIAS_INFERENCE_ENGINE ollama/llama-server slot
    // are retired.
    EngineKind::Lemonade
}

// @trace spec:inference-engine-slots
pub fn validate_slot_registration(
    engine_kind: EngineKind,
    device_class: &str,
    usable: bool,
) -> Result<(), String> {
    if !usable {
        return Err(format!(
            "refused slot registration: device class '{}' is unusable",
            device_class
        ));
    }
    // SLOT-3: An NPU lane MUST NOT be added to the ollama engine kind
    if engine_kind == EngineKind::Ollama && device_class.eq_ignore_ascii_case("npu") {
        return Err("refused slot registration: NPU backends are prohibited on the ollama engine kind (SLOT-3)".to_string());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    // @trace spec:inference-engine-slots
    fn test_default_engine_is_lemonade() {
        assert_eq!(default_engine_kind(), EngineKind::Lemonade);
        assert_eq!(default_engine_kind().as_str(), "lemonade");
    }

    #[test]
    // @trace spec:inference-engine-slots
    fn test_npu_refused_on_ollama() {
        let res = validate_slot_registration(EngineKind::Ollama, "npu", true);
        assert!(res.is_err());
        assert!(res.unwrap_err().contains("NPU backends are prohibited"));
    }

    #[test]
    // @trace spec:inference-engine-slots
    fn test_npu_allowed_on_llama_server() {
        let res = validate_slot_registration(EngineKind::LlamaServer, "npu", true);
        assert!(res.is_ok());
    }

    #[test]
    // @trace spec:inference-engine-slots
    fn test_unusable_device_refused() {
        let res = validate_slot_registration(EngineKind::LlamaServer, "gpu", false);
        assert!(res.is_err());
    }
}
