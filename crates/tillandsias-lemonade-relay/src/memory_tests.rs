// @trace order:2918-gnyp
use super::*;

/// doris (Radeon 890M, 64 GB), Lemonade 2026.50.10, 2026-12-18, with Qwen4-35B
/// on the GPU and qwen3-it-4b-FLM on the NPU. Windows said 8.61 GiB RAM free.
const DORIS_BOTH_LOADED: &str = r#"{"cpu_percent":0.0,"gpu_percent":0.05,"gpus":[{"gpu_percent":0.05,"id":"amd:0x00000000_0xE33CF1AC","memory_total_gb":47.4482421875,"memory_type":"shared","memory_used_gb":27.45,"name":"AMD Radeon(TM) 890M Graphics","vendor":"amd"}],"memory_gb":53.0,"npu_percent":null,"primary_gpu_id":"amd:0x00000000_0xE33CF1AC","vram_gb":27.45}"#;
const DORIS_RAM: HostRam = HostRam {
    total_mib: 63_097,
    available_mib: 8_816,
};

fn one_gpu(kind: &str, total: f64, used: &str) -> String {
    format!(
        r#"{{"gpus":[{{"memory_type":"{kind}","memory_total_gb":{total},"memory_used_gb":{used}}}]}}"#
    )
}

#[test]
fn unified_free_is_never_more_than_the_ram_that_is_free() {
    let m = host_memory(Some(DORIS_BOTH_LOADED.as_bytes()), Some(DORIS_RAM));
    let g = &m["gpus"][0];
    assert_eq!(g["kind"], "unified");
    assert_eq!(g["total_mib"], 48_587);
    assert_eq!(g["used_mib"], 28_108);
    // The GPU counter alone says 20 GiB: it does not see the NPU model or
    // anything else in RAM. A load sized by it runs the host out of memory.
    // The display keeps 10% of the 48587 MiB it shares.
    assert_eq!(g["display_reserve_mib"], 4_858, "{m}");
    assert_eq!(g["free_mib"], 8_816 - 4_858, "{m}");
    assert_eq!(m["ram"]["free_mib"], 8_816);
    assert_eq!(m["ram"]["total_mib"], 63_097);
}

#[test]
fn unified_free_is_the_gpu_figure_when_that_is_the_smaller() {
    let s = one_gpu("shared", 8.0, "3.0");
    let m = host_memory(Some(s.as_bytes()), Some(DORIS_RAM));
    // 5 GiB left by the counter, less the 2 GiB floor of the display reserve.
    assert_eq!(m["gpus"][0]["free_mib"], 3_072, "{m}");
    let s = one_gpu("shared", 8.0, "7.0");
    let m = host_memory(Some(s.as_bytes()), Some(DORIS_RAM));
    assert_eq!(m["gpus"][0]["free_mib"], 0, "inside the reserve: {m}");
}

#[test]
fn unified_free_without_host_ram_is_null_with_a_reason() {
    let m = host_memory(Some(DORIS_BOTH_LOADED.as_bytes()), None);
    assert!(m["gpus"][0]["free_mib"].is_null(), "{m}");
    assert_eq!(m["gpus"][0]["reason"], "host-ram-unmeasured");
    assert_eq!(m["gpus"][0]["total_mib"], 48_587, "the rest is still said");
    assert!(m["ram"]["free_mib"].is_null());
    assert_eq!(m["ram"]["reason"], "host-ram-unmeasured");
}

#[test]
fn a_gpu_whose_kind_is_not_shared_never_borrows_a_guess() {
    // Only "shared" has been seen on a real host. Any other word is passed on,
    // and free is withheld rather than computed by an assumed rule.
    let s = one_gpu("wobbly", 24.0, "4.0");
    let m = host_memory(Some(s.as_bytes()), Some(DORIS_RAM));
    assert!(m["gpus"][0]["kind"].is_null(), "{m}");
    assert!(m["gpus"][0]["free_mib"].is_null(), "{m}");
    assert_eq!(m["gpus"][0]["reason"], "memory-kind-unknown:wobbly");
}

#[test]
fn an_unreadable_counter_is_null_never_zero() {
    let s = one_gpu("shared", 47.0, "null");
    let m = host_memory(Some(s.as_bytes()), Some(DORIS_RAM));
    assert!(m["gpus"][0]["used_mib"].is_null(), "{m}");
    assert!(m["gpus"][0]["free_mib"].is_null(), "{m}");
    assert_eq!(m["gpus"][0]["reason"], "gpu-counter-unreadable");
    for (body, why) in [
        (None, "system-stats-unavailable"),
        (Some("not json"), "system-stats-unreadable"),
        (Some(r#"{"cpu_percent":1}"#), "system-stats-unreadable"),
    ] {
        let m = host_memory(body.map(str::as_bytes), Some(DORIS_RAM));
        assert!(m["gpus"].is_null(), "not asked is not 'no GPU': {m}");
        assert_eq!(m["gpus_reason"], why);
        assert_eq!(m["ram"]["free_mib"], 8_816, "the rest is still said");
    }
}

#[test]
fn the_block_is_small_and_names_no_hardware_id() {
    let gpu = r#"{"id":"amd:0x00000000_0xE33CF1AC","memory_type":"shared","memory_total_gb":47.4,"memory_used_gb":27.4,"name":"AMD Radeon(TM) 890M Graphics"}"#;
    let many = format!(r#"{{"gpus":[{}]}}"#, vec![gpu; 64].join(","));
    let t = host_memory(Some(many.as_bytes()), Some(DORIS_RAM)).to_string();
    // The whole answer must fit 1024 tokens; this block gets at most 1 KiB.
    assert!(t.len() <= 1024, "{} bytes", t.len());
    assert!(!t.contains("0xE33CF1AC"), "{t}");
}

#[test]
fn health_carries_the_block_and_a_non_object_body_is_unchanged() {
    let m = host_memory(Some(DORIS_BOTH_LOADED.as_bytes()), Some(DORIS_RAM));
    let h = health_with_memory(r#"{"status":"ok"}"#.into(), m.clone());
    let v: Value = serde_json::from_str(&h).unwrap();
    assert_eq!(v["status"], "ok");
    assert_eq!(v["tillandsias_memory"], m);
    assert_eq!(health_with_memory("not json".into(), m), "not json");
}
