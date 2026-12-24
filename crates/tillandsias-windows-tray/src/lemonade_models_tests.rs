//! Tests for the Lemonade model catalog and first-use pull (order 2457-lcat).
//!
//! The flow tests use an injected [`LemonadeAdmin`] that counts every call,
//! so "nothing was pulled" is a counted zero. The HTTP test runs the real
//! client against a stub server on 127.0.0.1: no real network.
//!
//! @trace order:2457-lcat

use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(Default)]
struct FakeAdmin {
    have: Mutex<Vec<String>>,
    listed: AtomicUsize,
    pulls: AtomicUsize,
    polls: AtomicUsize,
}

impl FakeAdmin {
    fn with(have: &[&str]) -> Self {
        let f = Self::default();
        *f.have.lock().unwrap() = have.iter().map(|s| s.to_string()).collect();
        f
    }
    fn calls(&self) -> usize {
        self.listed.load(Ordering::SeqCst)
            + self.pulls.load(Ordering::SeqCst)
            + self.polls.load(Ordering::SeqCst)
    }
}

impl LemonadeAdmin for FakeAdmin {
    fn downloaded(&self) -> BoxFuture<'_, io::Result<Vec<String>>> {
        self.listed.fetch_add(1, Ordering::SeqCst);
        let v = self.have.lock().unwrap().clone();
        Box::pin(async move { Ok(v) })
    }
    fn pull(&self, id: &str) -> BoxFuture<'_, io::Result<()>> {
        self.pulls.fetch_add(1, Ordering::SeqCst);
        // The fake "download" lands immediately; progress reports it done.
        self.have.lock().unwrap().push(id.to_string());
        Box::pin(async { Ok(()) })
    }
    fn progress(&self, _id: &str) -> BoxFuture<'_, io::Result<PullProgress>> {
        self.polls.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Ok(PullProgress::Done) })
    }
}

fn host() -> HostDevices {
    HostDevices {
        gpu_mem_gb: Some(24.0),
        gpu_mem_kind: tillandsias_core::local_models::GpuMemKind::Dedicated,
        npu: true,
        npu_gen: None,
        source: "default",
    }
}

fn fast() -> PollPolicy {
    PollPolicy {
        interval: Duration::from_millis(1),
        max_polls: 5,
    }
}

async fn ensure(
    on: bool,
    role: &str,
    admin: &FakeAdmin,
    book: &ConsentBook,
    token: Option<&str>,
) -> Outcome {
    ensure_role(on, &catalog(), role, &host(), admin, book, token, fast()).await
}

#[test]
fn catalog_parses_and_covers_the_lineup() {
    let cat = catalog();
    for role in [
        "coder",
        "reasoning",
        "vision",
        "chat",
        "fast",
        "embedding",
        "stt",
        "tts",
        "image",
        "music",
        "sfx",
        "3d",
        "video",
    ] {
        assert!(cat.iter().any(|e| e.role == role), "role {role} missing");
    }
    let ids: std::collections::HashSet<_> = cat.iter().map(|e| e.id.as_str()).collect();
    assert_eq!(ids.len(), cat.len(), "a model id is listed twice");
}

#[test]
fn a_bad_catalog_row_is_refused() {
    assert!(parse_catalog("coder\tX\tquantum\t1.0\topen:mit\n").is_err());
    assert!(parse_catalog("coder\tX\tgpu\t1.0\tmaybe\n").is_err());
    assert!(parse_catalog("coder\tX\tgpu\n").is_err());
}

#[test]
fn recommend_follows_device_and_vram() {
    let cat = catalog();
    // 24 GB of VRAM: the GPU vision model fits.
    assert_eq!(
        recommend(&cat, "vision", &host()).unwrap().id,
        "Qwen3.6-35B-A3B-GGUF"
    );
    // 8 GB of VRAM: it does not, the NPU row is next.
    let small = HostDevices {
        gpu_mem_gb: Some(8.0),
        gpu_mem_kind: tillandsias_core::local_models::GpuMemKind::Dedicated,
        npu: true,
        npu_gen: None,
        source: "default",
    };
    assert_eq!(
        recommend(&cat, "vision", &small).unwrap().id,
        "qwen3.6-moe-35b-a3b-FLM"
    );
    // Unknown VRAM, no NPU: only CPU rows remain.
    let cpu_only = HostDevices {
        gpu_mem_gb: None,
        gpu_mem_kind: tillandsias_core::local_models::GpuMemKind::Dedicated,
        npu: false,
        npu_gen: None,
        source: "default",
    };
    assert_eq!(
        recommend(&cat, "stt", &cpu_only).unwrap().id,
        "Whisper-Large-v3-Turbo"
    );
    assert!(recommend(&cat, "vision", &cpu_only).is_none());
}

#[tokio::test]
async fn dark_without_the_flag_nothing_is_asked_or_pulled() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let out = ensure(false, "coder", &admin, &book, None).await;
    assert_eq!(out, Outcome::Dark);
    assert_eq!(admin.calls(), 0, "a dark tray must not even ask Lemonade");
    assert_eq!(book.offers_minted(), 0);
    // A flag-off env read is also OFF.
    assert!(!lemonade_relay::opted_in_from(None));
}

#[tokio::test]
async fn a_missing_model_asks_once_and_pulls_once_and_a_second_use_does_not_ask() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();

    let Outcome::Ask { id, token, ask } = ensure(true, "coder", &admin, &book, None).await else {
        panic!("a missing model must ask first");
    };
    assert_eq!(id, "Qwen3-Coder-30B-A3B-Instruct-GGUF");
    assert!(ask.contains("18.6 GB"), "{ask}");
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0, "no pull before yes");

    let out = ensure(true, "coder", &admin, &book, Some(&token)).await;
    assert_eq!(out, Outcome::Pulled { id: id.clone() });
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 1);

    // Second use: on disk now, no ask, no pull.
    let out = ensure(true, "coder", &admin, &book, None).await;
    assert_eq!(out, Outcome::Ready { id: id.clone() });
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 1);
    assert_eq!(book.offers_minted(), 1, "asked exactly once");

    // The token was single use.
    let replay = ensure(true, "coder", &FakeAdmin::with(&[]), &book, Some(&token)).await;
    assert!(!matches!(replay, Outcome::Ask { .. }), "the grant holds");
}

#[tokio::test]
async fn a_held_grant_repulls_without_asking_and_a_restart_asks_again() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("grants.tsv");
    let book = ConsentBook::at(path.clone());
    let admin = FakeAdmin::with(&[]);
    let Outcome::Ask { token, .. } = ensure(true, "chat", &admin, &book, None).await else {
        panic!("ask first");
    };
    ensure(true, "chat", &admin, &book, Some(&token)).await;

    // The same tray, the cache emptied: the yes stands, no second ask.
    let admin2 = FakeAdmin::with(&[]);
    let out = ensure(true, "chat", &admin2, &book, None).await;
    assert_eq!(
        out,
        Outcome::Pulled {
            id: "Qwen3-14B-GGUF".into()
        }
    );
    assert_eq!(book.offers_minted(), 1);

    // 2477-lgrt: a restarted tray on the same file asks again. The file is
    // an audit log, and a grant is never read back from disk.
    assert!(
        std::fs::read_to_string(&path)
            .unwrap()
            .contains("Qwen3-14B-GGUF	")
    );
    let book2 = ConsentBook::at(path);
    let out = ensure(true, "chat", &FakeAdmin::with(&[]), &book2, None).await;
    assert!(matches!(out, Outcome::Ask { .. }), "{out:?}");
}

#[tokio::test]
async fn a_wrong_or_replayed_token_pulls_nothing() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let Outcome::Ask { token, .. } = ensure(true, "coder", &admin, &book, None).await else {
        panic!("ask first");
    };
    // Bound to the model: spent on another role, it is refused and gone.
    let out = ensure(true, "chat", &admin, &book, Some(&token)).await;
    assert_eq!(
        out,
        Outcome::Refused("refused:model-pull:consent-mismatch".into())
    );
    let out = ensure(true, "coder", &admin, &book, Some(&token)).await;
    assert_eq!(
        out,
        Outcome::Refused("refused:model-pull:consent-unknown".into())
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_declined_offer_pulls_nothing() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let Outcome::Ask { token, .. } = ensure(true, "coder", &admin, &book, None).await else {
        panic!("ask first");
    };
    book.decline(&token);
    let out = ensure(true, "coder", &admin, &book, Some(&token)).await;
    assert!(matches!(out, Outcome::Refused(_)));
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_gated_licence_without_approval_is_refused_by_name() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let cat = one_row("gated:flux-non-commercial");
    let out = ensure_role(true, &cat, "coder", &host(), &admin, &book, None, fast()).await;
    assert_eq!(
        out,
        Outcome::Refused(
            "refused:model-pull:licence-gated:Test-Model-GGUF:flux-non-commercial".into()
        )
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
    assert_eq!(book.offers_minted(), 0, "a gated licence is never offered");
}

#[tokio::test]
async fn a_gated_model_already_downloaded_is_ready() {
    // The operator's own downloads are theirs: no refusal, no pull.
    let admin = FakeAdmin::with(&["Test-Model-GGUF"]);
    let book = ConsentBook::in_memory();
    let cat = one_row("gated:flux-non-commercial");
    let out = ensure_role(true, &cat, "coder", &host(), &admin, &book, None, fast()).await;
    assert_eq!(
        out,
        Outcome::Ready {
            id: "Test-Model-GGUF".into()
        }
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn an_unknown_role_is_refused_by_name() {
    let admin = FakeAdmin::with(&[]);
    let out = ensure(true, "telepathy", &admin, &ConsentBook::in_memory(), None).await;
    assert_eq!(
        out,
        Outcome::Refused("refused:model-pull:no-model-for-role:telepathy".into())
    );
}

#[test]
fn downloads_progress_parses() {
    let body = br#"{"downloads":[{"model_name":"A","status":"downloading","progress":42.5},
        {"model_name":"B","status":"completed"},{"model_name":"C","status":"failed","error":"disk"}]}"#;
    assert_eq!(
        parse_progress(body, "A").unwrap(),
        PullProgress::Running {
            percent: Some(42.5)
        }
    );
    assert_eq!(parse_progress(body, "B").unwrap(), PullProgress::Done);
    assert!(matches!(
        parse_progress(body, "C").unwrap(),
        PullProgress::Failed(_)
    ));
    assert_eq!(parse_progress(body, "Z").unwrap(), PullProgress::Absent);
}

/// One-shot stub HTTP server: records each request, answers from `replies`.
async fn stub(replies: Vec<&'static str>) -> (SocketAddr, Arc<Mutex<Vec<String>>>) {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let seen2 = seen.clone();
    tokio::spawn(async move {
        for body in replies {
            let (mut s, _) = l.accept().await.unwrap();
            let mut buf = vec![0u8; 8192];
            let mut got = Vec::new();
            loop {
                let n = s.read(&mut buf).await.unwrap();
                got.extend_from_slice(&buf[..n]);
                let text = String::from_utf8_lossy(&got).to_string();
                if let Some(h) = text.find("\r\n\r\n") {
                    let len = text[..h]
                        .lines()
                        .find_map(|l| {
                            l.to_ascii_lowercase()
                                .strip_prefix("content-length:")
                                .map(|v| v.trim().parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if got.len() >= h + 4 + len {
                        break;
                    }
                }
                if n == 0 {
                    break;
                }
            }
            seen2
                .lock()
                .unwrap()
                .push(String::from_utf8_lossy(&got).to_string());
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            s.write_all(resp.as_bytes()).await.unwrap();
        }
    });
    (addr, seen)
}

#[tokio::test]
async fn the_http_client_pulls_and_polls_lemonade_locally() {
    let (addr, seen) = stub(vec![
        r#"{"data":[{"id":"Other","downloaded":true}]}"#,
        r#"{"status":"success"}"#,
        r#"{"downloads":[{"model_name":"Qwen3-14B-GGUF","status":"completed"}]}"#,
    ])
    .await;
    let admin = HttpAdmin::at(addr);
    let book = ConsentBook::in_memory();
    book.grant_for_test("Qwen3-14B-GGUF");
    let out = ensure_role(
        true,
        &catalog(),
        "chat",
        &host(),
        &admin,
        &book,
        None,
        fast(),
    )
    .await;
    assert_eq!(
        out,
        Outcome::Pulled {
            id: "Qwen3-14B-GGUF".into()
        }
    );
    let seen = seen.lock().unwrap();
    assert!(seen[0].starts_with("GET /api/v1/models "), "{}", seen[0]);
    assert!(seen[1].starts_with("POST /api/v1/pull "), "{}", seen[1]);
    assert!(
        seen[1].contains(r#""model_name":"Qwen3-14B-GGUF""#),
        "{}",
        seen[1]
    );
    assert!(seen[2].starts_with("GET /api/v1/downloads "), "{}", seen[2]);
    assert!(seen.iter().all(|r| !r.starts_with("DELETE")));
}

#[test]
fn the_default_upstream_is_host_loopback_lemonade() {
    assert_eq!(
        HttpAdmin::tray_default().upstream,
        lemonade_relay::LEMONADE_UPSTREAM
            .parse::<SocketAddr>()
            .unwrap()
    );
}

// ── 2477-lgrt: unforgeable grants and the permissive register ──

fn one_row(licence: &str) -> Vec<Entry> {
    parse_catalog(&format!("coder\tTest-Model-GGUF\tgpu\t1.0\t{licence}\n")).unwrap()
}

#[tokio::test]
async fn a_planted_grant_line_does_not_authorise_a_pull() {
    // Anything that can write the user's files could append this line.
    let dir = std::env::temp_dir().join(format!("lgrt-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("lemonade-pull-grants.tsv");
    std::fs::write(&path, "Test-Model-GGUF\t2026-11-30T00:00:00Z\n").unwrap();
    let book = ConsentBook::at(path);
    let admin = FakeAdmin::with(&[]);
    let cat = one_row("open:apache-2.0");
    let out = ensure_role(true, &cat, "coder", &host(), &admin, &book, None, fast()).await;
    assert!(
        matches!(out, Outcome::Ask { .. }),
        "a file line is not a grant: {out:?}"
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn an_open_licence_outside_the_permissive_register_is_refused() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let cat = one_row("open:llama3.1-community");
    let out = ensure_role(true, &cat, "coder", &host(), &admin, &book, None, fast()).await;
    assert_eq!(
        out,
        Outcome::Refused(
            "refused:model-pull:licence-not-permissive:Test-Model-GGUF:llama3.1-community".into()
        )
    );
    assert_eq!(
        book.offers_minted(),
        0,
        "a non-register licence is never offered"
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
}

#[test]
fn the_permissive_set_is_the_media_licence_register_s_allowed_list() {
    let lua = include_str!("../../../scripts/lua/check-model-licence-register.lua");
    let start = lua.find("local ALLOWED = {").expect("ALLOWED table");
    let body = &lua[start..start + lua[start..].find("\n}").expect("table end")];
    let mut theirs: Vec<&str> = body
        .split("[\"")
        .skip(1)
        .filter_map(|s| s.split_once("\"]").map(|(k, _)| k))
        .collect();
    theirs.sort_unstable();
    let mut ours = PERMISSIVE_SPDX.to_vec();
    ours.sort_unstable();
    assert_eq!(ours, theirs);
}

#[test]
fn every_open_catalog_row_is_in_the_permissive_register() {
    for e in catalog() {
        if let Licence::Open(l) = &e.licence {
            assert!(PERMISSIVE_SPDX.contains(&l.as_str()), "{}: {l}", e.id);
        }
    }
}

#[test]
fn flux_2_klein_4b_is_catalogued_as_apache() {
    // black-forest-labs/FLUX.2-klein-4B LICENSE.md, Apache-2.0, sha256
    // ca02bc51900ab07789d1b70283329e7137f5af98f5161c23a1c81fc38a4af1fe (2490-dalc).
    let e = catalog()
        .into_iter()
        .find(|e| e.id == "Flux-2-Klein-4B")
        .unwrap();
    assert_eq!(e.licence, Licence::Open("apache-2.0".into()));
}

#[test]
fn nothing_forge_facing_can_spend_a_consent_token() {
    // The relay is what a forge reaches. It must never name the consent book
    // or the first-use flow, so only the tray's own UI can redeem a grant.
    let relay = include_str!("lemonade_relay.rs");
    for name in ["ConsentBook", "ensure_role", "redeem("] {
        assert!(!relay.contains(name), "lemonade_relay.rs names {name}");
    }
}

// ---- 2478-lcal: the "Local models" menu model and the click path ----

fn leaves(m: &tillandsias_host_shell::menu_state::MenuItem) -> Vec<(String, String)> {
    m.children
        .iter()
        .map(|c| (c.id.clone(), c.label.clone()))
        .collect()
}

#[test]
fn flag_off_builds_no_local_models_menu_and_mints_nothing() {
    let book = ConsentBook::in_memory();
    let menu = local_models_menu(false, &catalog(), &host(), &[], &HashMap::new());
    assert!(menu.is_none(), "flag off must not show Local models");
    assert_eq!(book.offers_minted(), 0);
}

#[tokio::test]
async fn flag_off_click_is_dark_and_sends_nothing() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let out = click_role(
        false,
        &catalog(),
        "coder",
        &host(),
        &admin,
        &book,
        fast(),
        |_| async { panic!("no dialog when dark") },
    )
    .await;
    assert_eq!(out, Outcome::Dark);
    assert_eq!(admin.calls(), 0);
    assert_eq!(book.offers_minted(), 0);
}

#[test]
fn flag_on_lists_every_role_with_status() {
    let cat = catalog();
    let have = vec!["Qwen3-14B-GGUF".to_string()];
    let menu = local_models_menu(true, &cat, &host(), &have, &HashMap::new()).expect("menu");
    assert_eq!(menu.id, MENU_LOCAL_MODELS);
    assert_eq!(menu.label, "Local models");
    let l = leaves(&menu);
    let get = |role: &str| {
        l.iter()
            .find(|(id, _)| role_for_menu_id(id) == Some(role))
            .map(|(_, lab)| lab.clone())
            .unwrap_or_else(|| panic!("no leaf for {role}"))
    };
    assert_eq!(get("chat"), "chat: ready: Qwen3-14B-GGUF");
    assert_eq!(
        get("coder"),
        "coder: not downloaded (Qwen3-Coder-30B-A3B-Instruct-GGUF)"
    );
    // sfx's first placeable row is gated: refused by name, never offered.
    assert!(
        get("sfx").starts_with("sfx: refused: refused:model-pull:licence-gated:ThinkSound-SFX"),
        "{}",
        get("sfx")
    );
    let mut roles: Vec<&str> = cat.iter().map(|e| e.role.as_str()).collect();
    roles.dedup();
    assert_eq!(l.len(), roles.len());
}

#[tokio::test]
async fn click_on_missing_permissive_model_shows_the_verbatim_ask() {
    let cat = catalog();
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let expected = ask_download(recommend(&cat, "coder", &host()).unwrap());
    let shown = Mutex::new(None);
    let out = click_role(true, &cat, "coder", &host(), &admin, &book, fast(), |ask| {
        *shown.lock().unwrap() = Some(ask);
        async { true }
    })
    .await;
    assert_eq!(shown.lock().unwrap().as_deref(), Some(expected.as_str()));
    assert_eq!(
        out,
        Outcome::Pulled {
            id: "Qwen3-Coder-30B-A3B-Instruct-GGUF".into()
        }
    );
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn click_on_gated_row_is_refused_by_name_without_an_offer() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let out = click_role(
        true,
        &catalog(),
        "sfx",
        &host(),
        &admin,
        &book,
        fast(),
        |_| async { panic!("a gated model is never offered") },
    )
    .await;
    match out {
        Outcome::Refused(r) => assert!(r.contains("licence-gated:ThinkSound-SFX"), "{r}"),
        o => panic!("expected refusal, got {o:?}"),
    }
    assert_eq!(book.offers_minted(), 0);
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn declining_spends_the_token_and_pulls_nothing() {
    let admin = FakeAdmin::with(&[]);
    let book = ConsentBook::in_memory();
    let out = click_role(
        true,
        &catalog(),
        "coder",
        &host(),
        &admin,
        &book,
        fast(),
        |_| async { false },
    )
    .await;
    match out {
        Outcome::Refused(r) => assert_eq!(r, "refused:model-pull:declined"),
        o => panic!("expected declined, got {o:?}"),
    }
    assert_eq!(book.offers_minted(), 1);
    assert!(!book.granted("Qwen3-Coder-30B-A3B-Instruct-GGUF"));
    assert_eq!(admin.pulls.load(Ordering::SeqCst), 0);
    // The declined offer is spent: no live offer remains to redeem.
    assert!(book.state.lock().unwrap().offers.is_empty());
}

#[test]
fn a_last_click_refusal_is_shown_on_the_role() {
    let mut last = HashMap::new();
    last.insert(
        "coder".to_string(),
        "refused:model-pull:pull-failed:x:boom".to_string(),
    );
    let menu = local_models_menu(true, &catalog(), &host(), &[], &last).unwrap();
    assert!(
        leaves(&menu)
            .iter()
            .any(|(_, l)| l == "coder: refused: refused:model-pull:pull-failed:x:boom")
    );
}

/// 2501-rmlm: the operator never approved a "Local models" tray submenu, and
/// every tray menu change needs the operator's approval first. The pure model
/// may stay; the tray must not paint it or route clicks to it.
#[test]
fn the_tray_paints_no_local_models_submenu() {
    let tray = include_str!("notify_icon.rs");
    for wired in ["local_models_menu(", "role_for_menu_id(", "click_role("] {
        assert!(!tray.contains(wired), "notify_icon.rs wires {wired}");
    }
}

// ── 2557-qemb ruling (b): the tray pre-loads the embed model host-side ──────

struct FakeEmbed {
    models: io::Result<String>,
    load_ok: bool,
    loads: Mutex<Vec<String>>,
    pulls: AtomicUsize,
}

impl FakeEmbed {
    fn new(models: &str, load_ok: bool) -> Self {
        Self {
            models: Ok(models.to_string()),
            load_ok,
            loads: Mutex::new(Vec::new()),
            pulls: AtomicUsize::new(0),
        }
    }
}

impl EmbedAdmin for FakeEmbed {
    fn models_raw(&self) -> BoxFuture<'_, io::Result<Vec<u8>>> {
        let r = match &self.models {
            Ok(s) => Ok(s.clone().into_bytes()),
            Err(e) => Err(io::Error::other(e.to_string())),
        };
        Box::pin(async move { r })
    }
    fn load(&self, body: String) -> BoxFuture<'_, io::Result<()>> {
        self.loads.lock().unwrap().push(body);
        let ok = self.load_ok;
        Box::pin(async move {
            if ok {
                Ok(())
            } else {
                Err(io::Error::other("catalog answered Some(500)"))
            }
        })
    }
}

fn models_json(rows: &[(&str, bool, &[&str])]) -> String {
    let data: Vec<serde_json::Value> = rows
        .iter()
        .map(|(id, d, l)| serde_json::json!({"id": id, "downloaded": d, "labels": l}))
        .collect();
    serde_json::json!({ "data": data }).to_string()
}

const E: &[&str] = &["embeddings"];

#[test]
fn the_embed_load_args_are_pinned() {
    assert_eq!(EMBED_DEFAULT_MODEL, "Qwen3-Embedding-0.6B-GGUF");
    assert_eq!(EMBED_LLAMACPP_ARGS, "--parallel 1 -b 2048 -ub 2048");
    let b: serde_json::Value = serde_json::from_str(&embed_load_body("M")).unwrap();
    assert_eq!(b["model_name"], "M");
    assert_eq!(b["llamacpp_args"], "--parallel 1 -b 2048 -ub 2048");
    // Holds the longest text a producer sends (5455 tokens) without the
    // model's maximum, which kept the NPU chat model from starting on 15 GB.
    assert_eq!(b["ctx_size"], 8192);
}

#[test]
fn embed_pick_falls_back_4b_then_nomic_then_any() {
    let pick = |rows: &[(&str, bool, &[&str])]| {
        pick_embed_model(&parse_downloaded_embedding_models(models_json(rows).as_bytes()).unwrap())
    };
    assert_eq!(
        pick(&[
            ("nomic-embed-text-v1-GGUF", true, E),
            ("Qwen3-Embedding-0.6B-GGUF", true, E)
        ])
        .as_deref(),
        Some("Qwen3-Embedding-0.6B-GGUF")
    );
    assert_eq!(
        pick(&[
            ("Qwen3-Embedding-0.6B-GGUF", false, E),
            ("nomic-embed-text-v1-GGUF", true, E),
            ("Qwen3-Embedding-4B-GGUF", true, E)
        ])
        .as_deref(),
        Some("Qwen3-Embedding-4B-GGUF")
    );
    assert_eq!(
        pick(&[
            ("Other-Embed", true, E),
            ("nomic-embed-text-v1-GGUF", true, E)
        ])
        .as_deref(),
        Some("nomic-embed-text-v1-GGUF")
    );
    assert_eq!(
        pick(&[("Chat", true, &["chat"]), ("Other-Embed", true, E)]).as_deref(),
        Some("Other-Embed")
    );
    assert_eq!(pick(&[("Chat", true, &["chat"])]), None);
}

#[tokio::test]
async fn preload_loads_with_the_pinned_args_and_never_pulls() {
    let f = FakeEmbed::new(
        &models_json(&[("Qwen3-Embedding-0.6B-GGUF", true, E)]),
        true,
    );
    let mut blocked = Vec::new();
    let got = preload_embed(&f, &mut |b| blocked = b).await;
    assert_eq!(
        got,
        EmbedPreload::Loaded("Qwen3-Embedding-0.6B-GGUF".into())
    );
    let loads = f.loads.lock().unwrap();
    assert_eq!(loads.len(), 1);
    assert!(
        loads[0].contains("--parallel 1 -b 2048 -ub 2048"),
        "{}",
        loads[0]
    );
    assert_eq!(f.pulls.load(Ordering::SeqCst), 0);
    assert!(blocked.is_empty());
}

#[tokio::test]
async fn a_failed_preload_withholds_every_embedding_model() {
    // Fail closed: the forge must see no embed model (it degrades as with no
    // endpoint), never reach an auto-loaded model that 500s on long chunks.
    let rows = models_json(&[
        ("Qwen3-Embedding-0.6B-GGUF", true, E),
        ("nomic-embed-text-v1-GGUF", true, E),
        ("Chat", true, &["chat"]),
    ]);
    let f = FakeEmbed::new(&rows, false);
    let mut blocked = Vec::new();
    let got = preload_embed(&f, &mut |b| blocked = b).await;
    assert!(matches!(got, EmbedPreload::LoadFailed { .. }), "{got:?}");
    blocked.sort();
    assert_eq!(
        blocked,
        vec!["Qwen3-Embedding-0.6B-GGUF", "nomic-embed-text-v1-GGUF"]
    );
    let none = FakeEmbed::new(&models_json(&[("Chat", true, &["chat"])]), true);
    assert_eq!(
        preload_embed(&none, &mut |_| {}).await,
        EmbedPreload::NoModel
    );
    assert!(none.loads.lock().unwrap().is_empty());
}

/// 2492-tdev: on Windows the tray's devices come from DXGI, not the fixed
/// default (red while tray_host_devices() returned HostDevices::fallback()).
#[cfg(target_os = "windows")]
#[test]
fn tray_host_devices_is_detected_by_dxgi() {
    assert_eq!(tray_host_devices().source, "dxgi");
}
