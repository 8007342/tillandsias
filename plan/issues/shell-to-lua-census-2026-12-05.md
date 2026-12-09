# Shell-to-Lua census: the remaining .sh, by what each needs to run (2026-12-05)

Filed by tlatoanis-macbook-air at macuahuitl's request. It is the shared .sh pool for macbookair, yoga and lenovinha. Source: every `*.sh` on linux-next at `18cbc48e9` (458 files), plus the files of every open PR at the same moment.

**Refreshed by yoga on 2026-12-08 at linux-next `95dce80e4`** (order 2698-yrdh, coordinator macuahuitl-fedora). The refresh changed only notes, appended to each row: 90 rows whose file no longer exists at that commit are marked `GONE` (ported or removed; not offered), and 34 rows listed in `scripts/portability/bootstrap-shell-allowlist.txt` are marked `stays-shell`, because they must run without the plan binary. Classes, line counts and the **Open PR** column were NOT re-judged and are still as of `18cbc48e9`; grep open PRs before you take a file, as the original rule says. Before this refresh, the first five small pure tools it listed (11-45 lines) were already gone, and both unported pure deciders of 150 lines or less were allowlisted.

**How a class is decided.** A heuristic read of each file's own text; the first match wins, most constraining first:

1. **windows**: the path names windows/wsl, or the body invokes `wsl.exe -d`/`powershell -` or carries a Windows-only guard.
2. **tray**: drives the macOS tray (`osascript`, `launchctl`, `open -a`, pkill/killall of the tray).
3. **vm-guest**: VM or guest internals (`drives-vm`, `virtiofs`, `vsock`, `rootfs.img`, `cloud-init`).
4. **listener**: opens a socket (`nc -l`, `socat … LISTEN`, `http.server`, `--listen`).
5. **release-land**: `gh release`, `land-queue`, `promote-stable`, `git tag`, `gh pr merge`, `release-preflight`, `cosign`.
6. **podman**: calls `podman`, `buildah`, `toolbox run`/`enter` or `systemd-run`.
7. **pure**: none of the above.

A mention can still mislead. The **signal** column shows the exact match, so any row can be re-judged at a glance. Four rows were corrected by hand after review, and their note says why. Treat the class as a starting point, not a verdict: read a fixture before running it, as always.

**Open PR** lists every open PR that touches the file. Claim with the other two hosts before porting any file (2026-12-05 rule), and grep open PRs again at the time you take it. **Lua twin** = `scripts/lua/<same name>.lua` already exists, so the .sh may be a leftover caller rather than real work.

## Summary: class × role

| class | who can take it | tool | fixture | decider | hook | image | evidence | total | touched by an open PR |
|---|---|---|---|---|---|---|---|---|---|
| **pure** | any host, macOS included | 123 | 40 | 30 | 5 | 84 | 2 | **284** | 51 |
| **podman** | a host with podman (yoga, lenovinha; macOS for host-podman steps only) | 55 | 21 | 10 | 2 | 17 | 4 | **109** | 23 |
| **release-land** | release/land tooling: the coordinator's lane, port with care | 16 | 5 | 2 | 2 | 0 | 1 | **26** | 5 |
| **vm-guest** | macOS with a VM, never while a smoke or arm runs | 14 | 0 | 1 | 0 | 6 | 0 | **21** | 4 |
| **windows** | yolanda (Windows / WSL) | 9 | 2 | 0 | 0 | 0 | 0 | **11** | 2 |
| **tray** | macOS, never against the operator's live tray | 2 | 1 | 0 | 0 | 0 | 0 | **3** | 0 |
| **listener** | any host; opens a socket, so check port use | 2 | 1 | 0 | 0 | 1 | 0 | **4** | 2 |
| **all** | | 221 | 70 | 43 | 9 | 108 | 7 | **458** | 87 |

**Not free to port** (see each row's note): the whole `image` column (108 files under `images/`) stays shell, ruled by the coordinator on 2026-12-06 because a container may ship no plan binary or Lua runner, unless a row says the image ships the runner (2637-e8ww); `skills/start-a-new-project/scaffold.sh` and `scripts/test-support/secret-tool-fake.sh` stay shell; `scripts/tillandsias-host-push-cert.sh` mints a credential; `scripts/test-git-mirror-vault-agent-auto-auth.sh` stays shell behind the credential door (GIT_CREDENTIAL_HELPER, coordinator 2026-12-06); `scripts/test-token-instrument.sh` anchors another fixture. **Done from this pool so far:** validate-spec-cheatsheet-binding (#1936), verify-closure (#1937, the .sh kept until the next stable, 2620-vcrt). **The free pure pool** (pure, no open PR, fixture/decider/tool): **144** files when cut. 2 of them already had a Lua twin. **Re-measured 2026-12-06 (tlatoani)** over every `pure` row not marked not-free (195): **121 are actually free**; 31 are gone (ported and deleted since the cut), 32 are touched by an open PR (e.g. check-groundtruth-regime-invariance #1331, check-refusal-affordance-added #1334), 8 are in scripts/portability/bootstrap-shell-allowlist.txt (check-yaml-reader-availability, check-gate-memory-floor and others: the plan binary cannot vouch for itself), and 3 have a scripts/lua twin. Before taking a row, check the file exists, has no scripts/lua twin, is in no open PR (`gh pr list --search <name>`) and is not bootstrap-allowlisted.

## Every file

Sorted by class, then path. `lines` is the file's own line count.

| class | path | role | lines | signal | open PR | Lua twin | note |
|---|---|---|---:|---|---|---|---|
| pure | `.codex/tillandsias.profile.sh` | tool | 21 | - |  |  |  |
| pure | `build-git.sh` | tool | 8 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `build-inference.sh` | tool | 8 | - |  |  |  |
| pure | `build-proxy.sh` | tool | 8 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `build.sh` | tool | 7842 | `Windows-only` | #1226 #1331 #1334 #1626 #1627 #1629 |  | cross-platform; its 'Windows-only' match is one branch's comment; stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/chromium/browser-audio-start.sh` | image | 50 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/chromium/chromium-framework-launch.sh` | image | 55 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/brew-shim-exec.sh` | image | 225 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/claude-approvals-vault.sh` | image | 127 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/codex-device-auth.sh` | image | 43 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/codex-oauth-vault.sh` | image | 138 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/codex-safe-state.sh` | image | 350 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/codex/register-experts.sh` | image | 105 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/mcp/agent-profile.sh` | image | 116 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/mcp/git-tools.sh` | image | 195 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/mcp/host-browser.sh` | image | 40 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/mcp/mcp-usage-log.sh` | image | 222 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/mcp/project-info.sh` | image | 1506 | - | #1170 |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/config-overlay/shell-helpers.sh` | image | 310 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/entrypoint-forge-copilot.sh` | image | 162 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/default/entrypoint-forge-opencode-web.sh` | image | 179 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/default/entrypoint.sh` | image | 23 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/default/forge-welcome.sh` | image | 194 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/help-de.sh` | image | 110 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/help-es.sh` | image | 110 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/help-fr.sh` | image | 110 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/help-ja.sh` | image | 110 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/help.sh` | image | 125 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-embed-endpoint.sh` | image | 294 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-experts-probe.sh` | image | 108 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-flaky-installs.sh` | image | 120 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-inference-state.sh` | image | 131 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-lane.sh` | image | 45 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-ledger-freshness.sh` | image | 65 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-local-models.sh` | image | 232 | - | #1852 |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-localized-errors.sh` | image | 110 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-mcp-build-id.sh` | image | 63 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-project-engine-capability.sh` | image | 187 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-provider-limit.sh` | image | 146 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/lib-push-capability.sh` | image | 183 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ar.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/de.sh` | image | 74 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/en.sh` | image | 73 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/es.sh` | image | 74 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/fr.sh` | image | 74 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/hi.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/it.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ja.sh` | image | 74 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ko.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/nah.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/pt.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ro.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ru.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/ta.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/te.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/zh-Hans.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/locales/zh-Hant.sh` | image | 14 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/opencode-tool-start-follower.sh` | image | 62 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/provider-device-auth.sh` | image | 152 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/default/provider-oauth-vault.sh` | image | 157 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/ensure-mirror-head.sh` | image | 66 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/git-credential-tillandsias.sh` | image | 101 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/healthcheck.sh` | image | 33 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/post-receive-hook.sh` | image | 114 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/pre-receive-hook.sh` | image | 794 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/probe-upstream-auth.sh` | image | 321 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/publish-discipline.sh` | image | 121 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/publish-relay-state.sh` | image | 127 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/publish-sync-state.sh` | image | 247 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/reconcile-exported-heads.sh` | image | 108 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/relay-refs.sh` | image | 359 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/seed-mirror.sh` | image | 56 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/sshd-identity.sh` | image | 360 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/tillandsias-receive.sh` | image | 89 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/vault-agent-bootstrap.sh` | image | 39 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/git/vault-cli.sh` | image | 349 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/decode-floor-pin.sh` | image | 158 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/engine-integrity.sh` | image | 133 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/engine-tuning.sh` | image | 205 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/gpu-stall-watchdog.sh` | image | 147 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/llama-server-lane.sh` | image | 281 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/preload-policy.sh` | image | 129 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/inference/tiers/tiers.sh` | image | 97 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/router/router-reload.sh` | image | 29 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/warp/entrypoint.sh` | image | 15 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/web-wrangler/entrypoint.sh` | image | 7 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/web/entrypoint.sh` | image | 18 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `images/webkit/browser-audio-start.sh` | image | 50 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `images/webkit/webkit-launch.sh` | image | 12 | - |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| pure | `observatorium.sh` | tool | 52 | - |  |  | retired (2640-476c): superseded by scripts/run-observatorium.sh and --observatorium; no executable caller; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `plan/evidence/1625-grk8-wasm32-2026-10-12/in-forge-check.sh` | evidence | 25 | - |  |  |  |
| pure | `plan/issues/evidence/1533-ew3n-retroactive-parity/reproduce.sh` | evidence | 14 | - |  |  |  |
| pure | `run-safe-browser.sh` | tool | 5 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/agent-identity.sh` | tool | 268 | - |  |  |  |
| pure | `scripts/archiver-check-memo.sh` | tool | 107 | - |  |  | ported (2644-5mi4): scripts/lua/archiver-check-memo.lua, byte-identical digest; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/bench-accel-lane.sh` | tool | 437 | - |  |  |  |
| pure | `scripts/bench-inference-floor.sh` | tool | 491 | - |  |  |  |
| pure | `scripts/build-macos-dmg.sh` | tool | 145 | - |  |  |  |
| pure | `scripts/bump-version.sh` | tool | 146 | - |  |  |  |
| pure | `scripts/capture.sh` | tool | 156 | - |  |  |  |
| pure | `scripts/census-admitted-missing-evidence.sh` | tool | 236 | - |  |  | ported (2646-6z7d): scripts/lua/census-admitted-missing-evidence.lua, identical output; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/census-litmus-step-enforcement.sh` | tool | 181 | - |  |  | ported (2648-szu8): scripts/lua/census-litmus-step-enforcement.lua, identical table and lists; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/centicolon-grade.sh` | tool | 142 | - |  |  |  |
| pure | `scripts/check-added-test-is-referenced.sh` | decider | 218 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-append-vs-origin-fold.sh` | decider | 254 | - |  |  |  |
| pure | `scripts/check-archive-answerability.sh` | decider | 440 | - |  |  |  |
| pure | `scripts/check-arrival-routing.sh` | decider | 251 | - | #1626 |  |  |
| pure | `scripts/check-build-cache-sweep.sh` | decider | 277 | - |  |  |  |
| pure | `scripts/check-carry-forward.sh` | decider | 172 | - |  |  | ported (2650-jz8m): scripts/lua/check-carry-forward.lua, identical stdout and stderr; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-daily-maintenance.sh` | decider | 277 | - |  |  | ported (2674-49rr): scripts/lua/check-daily-maintenance.lua, same verdicts, exit codes and marker; its fixture arms joined litmus:daily-maintenance-day-boundary; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-dead-env-branches.sh` | decider | 362 | - | #1933 |  |  |
| pure | `scripts/check-deslop-due.sh` | decider | 612 | - |  |  | ported (2664-fm7u): scripts/lua/check-deslop-due.lua, same verdicts and exit polarity; fixture scripts/lua/test-check-deslop-due.lua bound in litmus:deslop-due-clock-shape; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-forge-findings-persisted.sh` | decider | 303 | - |  |  |  |
| pure | `scripts/check-gate-memory-floor.sh` | decider | 72 | - |  | yes | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/check-groundtruth-regime-invariance.sh` | decider | 159 | - | #1331 |  |  |
| pure | `scripts/check-issue-citation-convention.sh` | decider | 141 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/check-jq-callsite-ratchet.sh` | decider | 208 | - |  |  |  |
| pure | `scripts/check-litmus-pin-claims.sh` | decider | 181 | - |  |  |  |
| pure | `scripts/check-mcp-expert-health.sh` | decider | 806 | - |  |  |  |
| pure | `scripts/check-mcp-live-build.sh` | decider | 436 | - |  |  |  |
| pure | `scripts/check-mcp-surface.sh` | decider | 352 | - |  |  |  |
| pure | `scripts/check-mo-full-attestations.sh` | decider | 393 | - |  |  |  |
| pure | `scripts/check-pickup-role-grammar.sh` | decider | 255 | - | #1192 |  |  |
| pure | `scripts/check-plan-binary-current.sh` | decider | 294 | - | #1629 |  |  |
| pure | `scripts/check-plan-binary-probe-usage.sh` | decider | 337 | - |  |  |  |
| pure | `scripts/check-refusal-affordance-added.sh` | decider | 162 | - | #1334 |  |  |
| pure | `scripts/check-resumable-claim-dirt.sh` | decider | 184 | - |  |  | PORTED: scripts/lua/check-resumable-claim-dirt.lua (exit 4 retired: ok:...:clean-tree 0, ok:...:resumable 0, refused:...:unattributable 3; readers dispatch on the token); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-script-exec-bits.sh` | decider | 176 | - |  |  |  |
| pure | `scripts/check-sigpipe-verdict-pipelines-added.sh` | decider | 356 | - | #1225 |  |  |
| pure | `scripts/check-skill-canonicalization.sh` | decider | 260 | - | #1192 |  |  |
| pure | `scripts/check-stranded-in-progress.sh` | decider | 290 | - |  |  | ported (2653-5uka): scripts/lua/check-stranded-in-progress.lua, json not jq, identical report; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/check-test-baseline.sh` | decider | 275 | - |  |  |  |
| pure | `scripts/check-yaml-reader-availability.sh` | decider | 79 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/checksum.sh` | tool | 45 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/claim-ledger-node.sh` | tool | 277 | - |  |  |  |
| pure | `scripts/claude-delegate.sh` | tool | 70 | - |  |  | PORTED: scripts/lua/claude-delegate.lua; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/convergence-log-path.sh` | tool | 77 | - |  |  |  |
| pure | `scripts/cycle-checkout-lock.sh` | tool | 525 | - |  |  |  |
| pure | `scripts/cycle-metrics.sh` | tool | 1707 | - | #1213 |  |  |
| pure | `scripts/delegate-outcome.sh` | tool | 367 | - | #1195 |  |  |
| pure | `scripts/derive-host-identity.sh` | tool | 196 | - |  |  |  |
| pure | `scripts/dev-host-experts.sh` | tool | 128 | - |  |  |  |
| pure | `scripts/distill-forge-diagnostics.sh` | tool | 39 | - |  |  | ported: scripts/lua/distill-forge-diagnostics.lua, byte-identical summary; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/drain-queue.sh` | tool | 221 | - |  |  |  |
| pure | `scripts/ensure-hooks.sh` | tool | 159 | - | #1223 |  |  |
| pure | `scripts/fetch-cheatsheet-source.sh` | tool | 28 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/fetch-debug-source.sh` | tool | 74 | - |  |  | ported: scripts/lua/fetch-debug-source.lua; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/finalize-cycle.sh` | tool | 216 | - | #1195 |  |  |
| pure | `scripts/fixtures/codex-mcp-stub.sh` | fixture | 140 | - |  |  |  |
| pure | `scripts/fixtures/ignore-term-and-sleep.sh` | fixture | 6 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/dev-ensure-model-b.sh` | fixture | 1 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/dev-hook-missing.sh` | fixture | 1 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/dev-hook-model-a.sh` | fixture | 1 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/inference-script-missing.sh` | fixture | 1 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/inference-script-prose-only.sh` | fixture | 2 | - |  |  |  |
| pure | `scripts/fixtures/source-agreements/inference-script-renamed.sh` | fixture | 1 | - |  |  |  |
| pure | `scripts/fixtures/spawn-grandchild.sh` | fixture | 10 | - |  |  |  |
| pure | `scripts/fixtures/write-both-fds.sh` | fixture | 7 | - |  |  |  |
| pure | `scripts/fleet-activity.sh` | tool | 170 | - |  |  |  |
| pure | `scripts/fleet-heartbeat.sh` | tool | 458 | - |  |  |  |
| pure | `scripts/forge-diagnostics-annex.sh` | tool | 146 | - |  |  |  |
| pure | `scripts/forge-validate.sh` | tool | 160 | - |  |  |  |
| pure | `scripts/freshness-inventory.sh` | tool | 570 | - | #1214 |  |  |
| pure | `scripts/freshness-regime-budget.sh` | tool | 110 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/gate-stamp.sh` | tool | 1133 | - |  |  |  |
| pure | `scripts/gate-step-metrics-attribution.sh` | tool | 84 | - |  |  |  |
| pure | `scripts/gate-tree-hygiene.sh` | tool | 94 | - | PORTED: scripts/lua/gate-tree-hygiene.lua (grammar change, coordinator ruling 2026-12-07) |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/generate-dashboard.sh` | tool | 118 | - |  |  |  |
| pure | `scripts/generate-evidence-bundle.sh` | tool | 361 | - |  |  |  |
| pure | `scripts/generate-repo-key.sh` | tool | 286 | - |  |  |  |
| pure | `scripts/hardware-fingerprint.sh` | tool | 290 | - |  |  |  |
| pure | `scripts/hash-image-sources.sh` | tool | 148 | - |  |  |  |
| pure | `scripts/hooks/claude-pretooluse-command-policy.sh` | hook | 59 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/hooks/post-commit-dashboard-refresh.sh` | hook | 38 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/hooks/pre-commit-openspec.sh` | hook | 533 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/hooks/pre-push-linux-next-merged.sh` | hook | 124 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/hooks/pre-push-no-stale-base-revert.sh` | hook | 97 | - |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| pure | `scripts/inference-tier-probe.sh` | tool | 49 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/install-cycle-timer.sh` | tool | 76 | - |  |  |  |
| pure | `scripts/install-forge-swap-service.sh` | tool | 64 | - | #1180 |  |  |
| pure | `scripts/install-hooks.sh` | tool | 296 | - |  |  |  |
| pure | `scripts/install-readme-pre-push-hook.sh` | tool | 70 | - | #1178 |  |  |
| pure | `scripts/install-release-tier-timer.sh` | tool | 116 | - |  |  |  |
| pure | `scripts/land-on-platform-branch.sh` | tool | 992 | - | #1195 |  |  |
| pure | `scripts/lib-ca-path.sh` | tool | 57 | - |  |  |  |
| pure | `scripts/lib-e2e-mode.sh` | tool | 66 | - |  |  |  |
| pure | `scripts/lib-sigpipe-verdict.sh` | tool | 180 | - |  |  |  |
| pure | `scripts/litmus-codex-e2e-launch.sh` | tool | 91 | - |  |  |  |
| pure | `scripts/litmus-covering-specs.sh` | tool | 652 | - |  |  |  |
| pure | `scripts/litmus-git-delta-wait.sh` | tool | 131 | - | #1173 #1183 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/litmus-helper-tray-network-bootstrap.sh` | tool | 68 | - | #1173 #1183 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/litmus-opencode-e2e-launch.sh` | tool | 120 | - |  |  |  |
| pure | `scripts/litmus-stdlib.sh` | tool | 341 | - | #1630 |  |  |
| pure | `scripts/local-delegate-replay/verify-set.sh` | tool | 124 | - |  |  |  |
| pure | `scripts/local-delegate.sh` | tool | 71 | - |  | yes |  |
| pure | `scripts/loop-status-metrics-audit.sh` | tool | 148 | - | #1195 |  | PORTED: scripts/lua/loop-status-metrics-audit.lua (verdict ok:/violation:/blocked:loop-status-metrics-audit:, exit codes kept); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/loop-success-probe.sh` | tool | 183 | - |  |  |  |
| pure | `scripts/materialize-macos-tar-to-img.sh` | tool | 150 | - | RETIRED: caller-less (coordinator ruling 2026-12-07), with materialize/macos.rs |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/merge-floor-driver.sh` | tool | 24 | - |  |  |  |
| pure | `scripts/meta-orchestration-worktree-guard.sh` | tool | 337 | - |  |  |  |
| pure | `scripts/metrics-log-path.sh` | tool | 217 | `Windows-only` |  |  | cross-platform; 'Windows-only' names one branch |
| pure | `scripts/mo-full-attest.sh` | tool | 745 | - |  |  |  |
| pure | `scripts/nix-build-container.sh` | tool | 108 | - |  |  |  |
| pure | `scripts/nix-deps-drv-paths.sh` | tool | 82 | - | #1179 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/nix-push-cache.sh` | tool | 138 | - |  |  | RETIRED: no caller (coordinator 2026-12-07); removed with its floor rows; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/nvidia-cdi-ensure.sh` | tool | 136 | - |  |  |  |
| pure | `scripts/openspec-pin.sh` | tool | 261 | - |  |  |  |
| pure | `scripts/plan-binary-probe.sh` | tool | 513 | - |  |  |  |
| pure | `scripts/preflight-fixtures-default-target.sh` | tool | 269 | - | #1629 |  |  |
| pure | `scripts/probe-silverblue-update-skew.sh` | tool | 123 | - | #1202 |  | PORTED: scripts/lua/probe-silverblue-update-skew.lua (skew: is now degraded:silverblue-update-skew:); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/rank-refusal-hits.sh` | tool | 99 | - | #1334 |  |  |
| pure | `scripts/reclaim-stranded-claims.sh` | tool | 190 | - |  |  | PORTED: scripts/lua/reclaim-stranded-claims.lua (rows and summary kept; verdict line added, exit codes kept); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/record-ci-phase-result.sh` | tool | 108 | - |  |  |  |
| pure | `scripts/record-expert-accuracy.sh` | tool | 297 | - |  |  |  |
| pure | `scripts/refusal-calibration/analyze-bands.sh` | tool | 76 | - |  |  |  |
| pure | `scripts/refusal-calibration/apply-relabelled-561.sh` | tool | 114 | - |  |  |  |
| pure | `scripts/refusal-calibration/measure-bands.sh` | tool | 86 | - |  |  |  |
| pure | `scripts/refusal-calibration/measure-margin-bands.sh` | tool | 135 | - |  |  |  |
| pure | `scripts/refusal-calibration/measure-recall-at-k.sh` | tool | 141 | - |  |  |  |
| pure | `scripts/regenerate-cheatsheet-index.sh` | tool | 28 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/regenerate-readme.sh` | tool | 163 | - |  |  |  |
| pure | `scripts/release-website-marker.sh` | tool | 38 | - |  |  | **ported** 2026-12-06 to scripts/lua/release-website-marker.lua (the .sh deleted; promote-stable.sh runs it on the real plan binary in the caller's cwd); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/remote-probe-judge.sh` | tool | 31 | - |  |  |  |
| pure | `scripts/report-held-claims.sh` | tool | 79 | - |  |  | ported: scripts/lua/report-held-claims.lua (held verdict word warn: became advisory:); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/resolve-open-pr.sh` | tool | 66 | - |  |  | **ported** 2026-12-06 to scripts/lua/resolve-open-pr.lua (the .sh deleted; the release skill and test-resolve-open-pr.lua repointed); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/resolve-release-run.sh` | tool | 81 | - |  |  | **ported** 2026-12-06 to scripts/lua/resolve-release-run.lua (the .sh deleted; the release skill step 7 and test-resolve-release-run.lua repointed); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/resolve-smoke-release.sh` | tool | 70 | - | #1206 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/run-litmus-test.sh` | tool | 3565 | `wsl.exe -d` | #1212 |  | cross-platform runner; wsl.exe is its Windows branch |
| pure | `scripts/salvage-audit.sh` | tool | 148 | - |  |  | PORTED: scripts/lua/salvage-audit.lua (skipped:/fail: now skip:/refused:/could-not-run:salvage-audit:, exit 0 kept); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/salvage-dirty-worktree.sh` | tool | 409 | - |  |  |  |
| pure | `scripts/scan-litmus-expression-pinning.sh` | tool | 141 | - |  |  | retired (2657-t7fb): no caller; the rule it ranked is enforced on added steps by scripts/lua/check-litmus-expression-pinning-added.lua (gate step 832); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/sccache-wrapper.sh` | tool | 52 | - |  |  |  |
| pure | `scripts/session-tokens.sh` | tool | 41 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/shared-target.sh` | tool | 121 | - | #1231 |  |  |
| pure | `scripts/stamp-requirement-ids.sh` | tool | 121 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/summarize-cargo.sh` | tool | 52 | - | #1175 |  |  |
| pure | `scripts/summarize-go-mod.sh` | tool | 47 | - | #1175 |  |  |
| pure | `scripts/summarize-nix.sh` | tool | 54 | - | #1175 |  |  |
| pure | `scripts/summarize-package-json.sh` | tool | 69 | - | #1175 |  |  |
| pure | `scripts/summarize-pubspec.sh` | tool | 124 | - | #1175 |  |  |
| pure | `scripts/summarize-pyproject.sh` | tool | 64 | - | #1175 |  |  |
| pure | `scripts/sweep-salvage-refs.sh` | tool | 198 | - |  |  | PORTED: scripts/lua/sweep-salvage-refs.lua (verdict grammar unchanged); GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/sync-image-cheatsheets-for-commit.sh` | tool | 85 | - |  |  |  |
| pure | `scripts/terminology-check-memo.sh` | tool | 88 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-awk-float-lc-numeric.sh` | fixture | 200 | - |  |  |  |
| pure | `scripts/test-check-credential-channel.sh` | fixture | 755 | - |  |  |  |
| pure | `scripts/test-claims-fleet-visible.sh` | fixture | 564 | - |  |  |  |
| pure | `scripts/test-fleet-heartbeat-sees-a-ledger-filed-blocker.sh` | fixture | 230 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-forge-swap-service.sh` | fixture | 238 | - | #1180 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-fragment-status-loss.sh` | fixture | 656 | - |  |  |  |
| pure | `scripts/test-gate-step-skip-exit.sh` | fixture | 169 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-git-mirror-vault-agent-auto-auth.sh` | fixture | 348 | - |  |  | stays-shell (credential-door: GIT_CREDENTIAL_HELPER): coordinator 2026-12-06. The Lua runner refuses that name to every child (class A credential-shape, 2029-39bt §4.6), and the fixture must point the real relay at the real helper through it. No new locator and no door exemption, because a credential gate is not weakened for a test |
| pure | `scripts/test-groundtruth-corpus-declaration.sh` | fixture | 444 | - | #1933 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-opencode-vault-auth-content.sh` | fixture | 203 | - | #1202 |  |  |
| pure | `scripts/test-plan-binary-probe.sh` | fixture | 177 | - |  |  |  |
| pure | `scripts/test-plan-field-get.sh` | fixture | 93 | - | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-plan-lane-agreeing-deletion.sh` | fixture | 90 | - | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-plan-only-lane-structural.sh` | fixture | 530 | - | #1629 |  |  |
| pure | `scripts/test-plan-orders-fragment-fold.sh` | fixture | 172 | - | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-pre-push-plan-lane-fails-closed-without-binary.sh` | fixture | 269 | - | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-pre-push-work-ref-lane.sh` | fixture | 238 | - | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-preflight-fixtures-default-target.sh` | fixture | 297 | - | #1629 |  |  |
| pure | `scripts/test-relay-preflight.sh` | fixture | 523 | - | #1334 |  |  |
| pure | `scripts/test-salvage-net.sh` | fixture | 537 | - | #1934 |  |  |
| pure | `scripts/test-script-exec-bits.sh` | fixture | 270 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-selector-drops-cross-branch-claims.sh` | fixture | 323 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-set-field-refuses-unknown-flags.sh` | fixture | 204 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-sigpipe-verdict-pipelines.sh` | fixture | 221 | - | #1225 |  |  |
| pure | `scripts/test-skill-canonicalization-remedy.sh` | fixture | 231 | - | #1192 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-support/private-session-bus.sh` | fixture | 25 | - |  |  |  |
| pure | `scripts/test-support/scratch-git.sh` | fixture | 85 | - |  |  |  |
| pure | `scripts/test-support/secret-tool-fake.sh` | fixture | 64 | - |  |  | **stays shell, do not port**: a fake `secret-tool` EXECUTABLE that tests put on PATH, so it must be a program, not a Lua script |
| pure | `scripts/test-token-instrument.sh` | fixture | 231 | - |  |  | **port only with its anchor**: test-gate-changed-intake.lua arm 2 uses this .sh as the live example of a `preflight: gate-only` fixture; re-anchor that arm first; GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/test-tray-surface-parity-gate.sh` | fixture | 146 | - | #1202 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/tillandsias-cycle-driver.sh` | tool | 200 | - |  |  | **not a free port**: the ExecStart of the installed scheduler (tillandsias-cycle.service.in, install-cycle-task.ps1); a port changes installed units, and verifying it means firing a real unattended agent cycle; an operator-attended row |
| pure | `scripts/tillandsias-host-push-cert.sh` | tool | 151 | - |  |  | **not a free port**: it mints this host's ssh push certificate from a Vault AppRole, so verifying a port means minting a credential; an operator-attended row, not pool work |
| pure | `scripts/timing-log.sh` | tool | 304 | - |  |  | **stays shell, do not port**: a sourced LIBRARY (timing_emit/timing_begin/timing_reap…) that 29 files `.` into their own shell; a Lua script cannot define functions in its caller's shell |
| pure | `scripts/trace-coverage.sh` | tool | 333 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/update-convergence-dashboard.sh` | tool | 585 | - |  |  |  |
| pure | `scripts/validate-spec-cheatsheet-binding-fast.sh` | tool | 11 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/validate-spec-cheatsheet-binding.sh` | tool | 137 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `scripts/validate-traces.sh` | tool | 332 | - |  |  | **needs an output-contract decision first**: `--coverage-threshold` prints a JSON object on stdout that `local-ci.sh` (via jq) and `test-trace-coverage.lua` (json.parse, 12 arms) consume, and a Lua port must end stdout on a verdict line; the fixture also mutates the .sh source text by anchor. Claimed by macbookair 2026-12-05, waiting on the coordinator |
| pure | `scripts/verify-closure.sh` | tool | 242 | - |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| pure | `skills/start-a-new-project/scaffold.sh` | tool | 221 | - |  |  | **stays shell, do not port**: the skill runs it in USER projects, which have no tillandsias-plan to run Lua (agreed by macbookair and lenovinha) |
| podman | `build-forge.sh` | tool | 114 | ` podman ` |  |  |  |
| podman | `images/default/codex-oauth-session.sh` | image | 116 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/default/config-overlay/mcp/forge-plan.sh` | image | 1816 | ` podman ` | #1170 |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/default/config-overlay/mcp/lib-dev-env.sh` | image | 182 | ` podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/default/entrypoint-forge-antigravity.sh` | image | 176 | `(podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/default/entrypoint-forge-claude.sh` | image | 232 | `(podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/default/entrypoint-forge-codex.sh` | image | 253 | `(podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/default/entrypoint-terminal.sh` | image | 172 | `(podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/default/harness-supervisor.sh` | image | 130 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/default/lib-expert-capability.sh` | image | 403 | ` podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/default/vault-cli.sh` | image | 250 | ` podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/git/ssh-lane-sidecar.sh` | image | 290 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/inference/lemonade-lane.sh` | image | 167 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/inference/supervise.sh` | image | 45 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/proxy/entrypoint.sh` | image | 133 | ` podman ` | #1931 |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/proxy/squid-supervisor.sh` | image | 237 | ``podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `images/vault/entrypoint.sh` | image | 361 | ` podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `images/vm/bootstrap/30-enclave.sh` | image | 33 | ` podman ` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| podman | `launch.sh` | tool | 75 | ` podman ` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `plan/evidence/1637-5765-flutter-host-measurement-2026-10-14/image-run/measure-image.sh` | evidence | 46 | `(podman ` |  |  |  |
| podman | `plan/evidence/1637-5765-flutter-host-measurement-2026-10-14/measure.sh` | evidence | 79 | ` podman ` |  |  |  |
| podman | `plan/evidence/1641-xbvq-browser-wayland-socket-2026-10-12/probe.sh` | evidence | 65 | ` podman ` |  |  |  |
| podman | `plan/evidence/482c-engine-parity-2026-10-12/timer-sampler.sh` | evidence | 16 | `podman ` |  |  |  |
| podman | `run-forge-standalone.sh` | tool | 148 | ` podman ` |  |  |  |
| podman | `run_smoke.sh` | tool | 55 | ` podman ` |  |  |  |
| podman | `scripts/archive-plan-packets.sh` | tool | 622 | `toolbox run` |  |  |  |
| podman | `scripts/build-forge-plan-bin.sh` | tool | 190 | `(podman ` |  |  |  |
| podman | `scripts/build-image.sh` | tool | 927 | ` podman ` |  |  |  |
| podman | `scripts/change-class.sh` | tool | 346 | ` podman` |  |  |  |
| podman | `scripts/check-capability-row.sh` | decider | 927 | ` podman ` | #1195 |  |  |
| podman | `scripts/check-credential-channel.sh` | decider | 1552 | ` podman ` | #1195 |  |  |
| podman | `scripts/check-enclave-ca-consistency.sh` | decider | 114 | ` podman ` | #1216 #1931 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/check-enclave-network-internal.sh` | decider | 238 | ``podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/check-enclave-service-health.sh` | decider | 540 | ` podman ` | #1216 #1931 |  |  |
| podman | `scripts/check-host-tools.sh` | decider | 343 | `_podman ` | #1630 |  |  |
| podman | `scripts/check-nix-builder-e2e.sh` | decider | 224 | ` podman ` |  |  |  |
| podman | `scripts/check-nix-deps-stability.sh` | decider | 269 | ``podman ` |  |  |  |
| podman | `scripts/check-no-competing-gate.sh` | decider | 323 | `toolbox run` |  |  |  |
| podman | `scripts/check-running-image-freshness.sh` | decider | 216 | ` podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/clamp-ca-material.sh` | tool | 224 | ` podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/cleanup-secrets.sh` | tool | 109 | ` podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/clear-vault-host-credentials.sh` | tool | 143 | ``podman ` |  |  |  |
| podman | `scripts/common.sh` | tool | 387 | `/podman ` |  |  |  |
| podman | `scripts/configure-codex.sh` | tool | 91 | ` podman ` |  |  |  |
| podman | `scripts/configure-ollama.sh` | tool | 242 | ` podman ` |  |  |  |
| podman | `scripts/container-teardown-straggler-probe.sh` | tool | 104 | ``podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/cycle-preflight.sh` | tool | 452 | ` podman ` | #1216 |  |  |
| podman | `scripts/dev-inference-ensure.sh` | tool | 523 | ` podman` |  |  |  |
| podman | `scripts/diagnose-proxy.sh` | tool | 132 | `_podman` | #1931 |  |  |
| podman | `scripts/e2e-step2-linux.sh` | tool | 54 | ` podman ` |  |  |  |
| podman | `scripts/ensure-nvidia-cdi.sh` | tool | 147 | `toolbox run` |  |  |  |
| podman | `scripts/ensure_toolbox.sh` | tool | 49 | `toolbox run` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `scripts/forge-e2e-rate-limit.sh` | tool | 80 | ``podman ` | PORTED: scripts/lua/forge-e2e-rate-limit.lua (grammar change, coordinator ruling 2026-12-07) |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/forge-liveness-probe.sh` | tool | 205 | ` podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/hooks/post-commit-expert-refresh.sh` | hook | 203 | ` podman ` | #1202 |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `scripts/hooks/pre-push-main-branch-affordance.sh` | hook | 14 | `toolbox run` |  | yes | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| podman | `scripts/inference-engine-parity-smoke.sh` | tool | 360 | ` podman` |  |  |  |
| podman | `scripts/launch-chromium.sh` | tool | 163 | `_podman` |  |  |  |
| podman | `scripts/lib-dispatch-reap.sh` | tool | 197 | `toolbox run` |  |  |  |
| podman | `scripts/lib-env-forward.sh` | tool | 56 | `toolbox run` |  |  |  |
| podman | `scripts/lib/build-network.sh` | tool | 19 | ``podman ` |  |  |  |
| podman | `scripts/lib/enclave-proxy.sh` | tool | 68 | ` podman ` |  |  |  |
| podman | `scripts/lib/no-tool-path.sh` | tool | 137 | `toolbox run` |  |  |  |
| podman | `scripts/lib/tool-dispatch.sh` | tool | 122 | `toolbox run` |  |  |  |
| podman | `scripts/lib/tool-materialize.sh` | tool | 170 | `toolbox run` |  |  |  |
| podman | `scripts/litmus-helper-event-driven.sh` | tool | 73 | ` podman ` | #1173 #1183 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/litmus-helper-storage-isolation.sh` | tool | 134 | `(podman ` | #1173 #1183 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/manage-cache.sh` | tool | 257 | ` podman ` |  |  |  |
| podman | `scripts/nix-cache-service.sh` | tool | 551 | ` podman ` |  |  |  |
| podman | `scripts/nix-toolbox.sh` | tool | 666 | ``podman ` |  |  |  |
| podman | `scripts/podman-neutralize-proxy.sh` | tool | 42 | ` podman ` |  |  |  |
| podman | `scripts/probe-complement-selfcheck.sh` | tool | 82 | ` podman ` |  |  | RETIRED: caller-less one-off measurement; GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/probe-nix-capability.sh` | tool | 176 | ` podman ` |  |  | PORTED: scripts/lua/probe-nix-capability.lua (JSON record then ok:/could-not-run:probe-nix-capability:<verdict>); GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/provider-limit-relay.sh` | tool | 216 | ` podman ` |  |  |  |
| podman | `scripts/refusal-calibration/inject-negatives.sh` | tool | 116 | ` podman ` |  |  |  |
| podman | `scripts/research-warp-sidecar-rootless.sh` | tool | 313 | ` podman ` |  |  |  |
| podman | `scripts/run-forge-project.sh` | tool | 183 | ` podman ` |  |  |  |
| podman | `scripts/run-observatorium.sh` | tool | 312 | `_podman` |  |  |  |
| podman | `scripts/run-safe-browser.sh` | tool | 48 | ` podman ` |  |  |  |
| podman | `scripts/scan-litmus-false-pass.sh` | tool | 114 | ` podman ` |  |  | PORTED: scripts/lua/scan-litmus-false-pass.lua (podman is only a deny-list word); GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/select-work-batch.sh` | tool | 1380 | ``podman ` | #1202 |  |  |
| podman | `scripts/selective-tillandsias-reset.sh` | tool | 162 | ``podman ` |  |  |  |
| podman | `scripts/setup-podman-registries.sh` | tool | 78 | ` podman ` |  |  |  |
| podman | `scripts/smoke-agent-watch.sh` | tool | 159 | ``podman ` |  |  |  |
| podman | `scripts/smoke-consecutive-lanes.sh` | tool | 90 | ` podman ` | PORTED: scripts/lua/smoke-consecutive-lanes.lua |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/stage-image-cheatsheets.sh` | tool | 234 | ` podman ` |  |  |  |
| podman | `scripts/test-build-image-installed-version-alias.sh` | fixture | 162 | ` podman` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-concurrent-forge-shared-stack.sh` | fixture | 222 | ` podman ` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-enclave-network-internal-discovery.sh` | fixture | 246 | `'podman ` | #1629 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-gate-stamp-memoization.sh` | fixture | 463 | ` podman ` |  |  |  |
| podman | `scripts/test-guest-binaries-nix-lane.sh` | fixture | 350 | `toolbox run` | #1214 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-host-tools.sh` | fixture | 588 | ` podman ` | #1630 |  |  |
| podman | `scripts/test-nix-cache-service.sh` | fixture | 228 | ` podman ` |  |  |  |
| podman | `scripts/test-nix-toolbox.sh` | fixture | 468 | `/podman ` |  |  |  |
| podman | `scripts/test-no-competing-gate.sh` | fixture | 354 | `toolbox run` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-plan-binary-copy-refresh.sh` | fixture | 159 | ` podman ` | #1629 |  |  |
| podman | `scripts/test-podman-mock-refusal.sh` | fixture | 341 | ``podman ` | #1629 |  |  |
| podman | `scripts/test-podman-sync-budgets.sh` | fixture | 176 | ` podman ` | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-portability-idioms.sh` | fixture | 292 | ``podman ` | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-pre-push-empty-ref-list.sh` | fixture | 199 | ` podman ` | #1202 #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-running-image-freshness.sh` | fixture | 168 | ` podman ` | #1921 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-support/github-login-fake.sh` | fixture | 61 | ` podman ` |  |  |  |
| podman | `scripts/test-support/litmus-fake-podman-guard.sh` | fixture | 72 | ` podman ` |  |  |  |
| podman | `scripts/test-support/podman-mock.sh` | fixture | 685 | ` podman ` |  |  |  |
| podman | `scripts/test-tool-materialize-litmus-surfaces-arm.sh` | fixture | 316 | `toolbox run` | #1202 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| podman | `scripts/test-tool-materialize.sh` | fixture | 413 | ` podman` |  |  |  |
| podman | `scripts/test-vault-shutdown-forwards-sigterm.sh` | fixture | 289 | ``podman ` |  |  |  |
| podman | `scripts/with-nix-builder.sh` | tool | 453 | ` podman ` |  |  |  |
| podman | `scripts/with-tillandsias-builder.sh` | tool | 688 | ` podman ` |  |  |  |
| release-land | `plan/issues/evidence/1546-b8ba-darwin-20261003/host-capability-probe.pre-fix.sh` | evidence | 252 | `release-preflight` |  |  |  |
| release-land | `scripts/allocate-gate-step-prefix.sh` | tool | 212 | `land-queue` |  |  |  |
| release-land | `scripts/attest-native-lint.sh` | tool | 167 | `land-queue` |  |  |  |
| release-land | `scripts/check-native-lint-attested.sh` | decider | 222 | `land-queue` |  |  |  |
| release-land | `scripts/check-release-asset-integrity.sh` | decider | 238 | `cosign` | #1206 |  |  |
| release-land | `scripts/ensure-cosign.sh` | tool | 270 | `cosign` |  |  |  |
| release-land | `scripts/hooks/pre-push-local-gate.sh` | hook | 2487 | `release-preflight` | #1206 #1627 #1629 |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| release-land | `scripts/hooks/pre-push-version-guard.sh` | hook | 270 | `release-preflight` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| release-land | `scripts/host-capability-probe.sh` | tool | 260 | `release-preflight` |  |  |  |
| release-land | `scripts/install.sh` | tool | 435 | `promote-stable` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| release-land | `scripts/land-queue.sh` | tool | 1888 | `land-queue` |  |  |  |
| release-land | `scripts/lib-freeze-paths.sh` | tool | 54 | `release-preflight` |  |  |  |
| release-land | `scripts/promote-stable.sh` | tool | 523 | `promote-stable` | #1206 |  |  |
| release-land | `scripts/push-plan-fragments-to-trunk.sh` | tool | 538 | `release-preflight` |  |  |  |
| release-land | `scripts/release-freeze.sh` | tool | 411 | `release-preflight` |  |  |  |
| release-land | `scripts/release-preflight-local.sh` | tool | 167 | `release-preflight` | #1179 |  |  |
| release-land | `scripts/release-preflight.sh` | tool | 426 | `release-preflight` |  |  |  |
| release-land | `scripts/spec-index-ensure.sh` | tool | 1006 | `land-queue` |  |  |  |
| release-land | `scripts/stage-unstable-installers.sh` | tool | 159 | `promote-stable` |  |  |  |
| release-land | `scripts/test-change-class.sh` | fixture | 340 | `land-queue` |  |  |  |
| release-land | `scripts/test-image-build-convergence.sh` | fixture | 213 | `release-preflight` |  |  |  |
| release-land | `scripts/test-pending-capability-row-does-not-wedge.sh` | fixture | 290 | `release-preflight` |  |  |  |
| release-land | `scripts/test-refusal-affordance-added.sh` | fixture | 173 | `land-queue` | #1334 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| release-land | `scripts/test-smoke-verifies-a-signature.sh` | fixture | 203 | `cosign` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| release-land | `scripts/verify-version-monotonic.sh` | tool | 194 | `git tag` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| release-land | `scripts/verify.sh` | tool | 85 | `cosign` |  |  |  |
| vm-guest | `images/default/entrypoint-forge-opencode.sh` | image | 359 | `vsock` | #1852 |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| vm-guest | `images/default/lib-common.sh` | image | 6111 | `VZ guest` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| vm-guest | `images/inference/entrypoint.sh` | image | 1028 | `virtiofs` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| vm-guest | `images/router/entrypoint.sh` | image | 110 | `VZ guest` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| vm-guest | `images/vm/bootstrap/10-systemd.sh` | image | 38 | `vsock` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| vm-guest | `images/vm/bootstrap/20-tillandsias.sh` | image | 116 | `vsock` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww) |
| vm-guest | `scripts/build-guest-binaries.sh` | tool | 471 | `vsock` |  |  |  |
| vm-guest | `scripts/build-macos-tray.sh` | tool | 326 | `vsock` | #1195 |  |  |
| vm-guest | `scripts/build-sidecar.sh` | tool | 369 | `VZ guest` |  |  |  |
| vm-guest | `scripts/census-litmus-layer-classification.sh` | tool | 311 | `vsock` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |
| vm-guest | `scripts/check-scorable-obligation-added.sh` | decider | 530 | `vsock` |  |  |  |
| vm-guest | `scripts/diagnose-macos-enclave.sh` | tool | 146 | `rootfs.img` |  |  |  |
| vm-guest | `scripts/diagnose-macos-provision.sh` | tool | 184 | `rootfs.img` |  |  |  |
| vm-guest | `scripts/e2e-preflight.sh` | tool | 341 | `--exec-guest` |  |  | drives the guest via --exec-guest, not the tray |
| vm-guest | `scripts/gate-changed.sh` | tool | 899 | `vsock` |  |  |  |
| vm-guest | `scripts/lib-build-version.sh` | tool | 69 | `vsock` |  |  |  |
| vm-guest | `scripts/local-ci.sh` | tool | 1962 | `vsock` | #1195 |  |  |
| vm-guest | `scripts/native-scratch-dir.sh` | tool | 132 | `virtiofs` |  |  |  |
| vm-guest | `scripts/relay-preflight.sh` | tool | 827 | `vsock` | #1334 |  |  |
| vm-guest | `scripts/tray-diagnose.sh` | tool | 231 | `rootfs.img` |  |  |  |
| vm-guest | `scripts/uninstall.sh` | tool | 524 | `rootfs.img` |  |  |  |
| windows | `scripts/install-chromium.sh` | tool | 411 | `powershell.exe -` | #1182 |  |  |
| windows | `scripts/lib-wsl-capture.sh` | tool | 70 | `path:lib-wsl-capture.sh` |  |  |  |
| windows | `scripts/lib-wsl-exec.sh` | tool | 98 | `path:lib-wsl-exec.sh` |  |  |  |
| windows | `scripts/test-pretooluse-command-policy.sh` | fixture | 264 | `wsl.exe -d` | #1627 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| windows | `scripts/test-wsl-builder-kill-reaches-guest.sh` | fixture | 222 | `path:test-wsl-builder-kill-reaches-guest.sh` |  |  |  |
| windows | `scripts/with-wsl2-builder.sh` | tool | 501 | `path:with-wsl2-builder.sh` |  |  |  |
| windows | `scripts/wsl-guest-session.sh` | tool | 209 | `path:wsl-guest-session.sh` |  |  |  |
| windows | `scripts/wsl-plan-expert-ensure.sh` | tool | 63 | `path:wsl-plan-expert-ensure.sh` |  | yes |  |
| windows | `scripts/wsl2-build-memory-cap.sh` | tool | 51 | `path:wsl2-build-memory-cap.sh` |  |  |  |
| windows | `scripts/wsl2-build-target-prune.sh` | tool | 57 | `path:wsl2-build-target-prune.sh` |  |  |  |
| windows | `scripts/wsl2-src-mirror.sh` | tool | 161 | `path:wsl2-src-mirror.sh` |  |  |  |
| tray | `scripts/e2e-step2-macos.sh` | tool | 114 | `pkill -KILL -x tillandsias-tray` |  |  |  |
| tray | `scripts/install-macos.sh` | tool | 450 | `osascript` |  |  | stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| tray | `scripts/test-macos-vsock-inference-closure.sh` | fixture | 305 | `pkill -f "Tillandsias.app/Contents/MacOS/tillandsias-tray` |  |  |  |
| listener | `images/git/entrypoint.sh` | image | 980 | `--listen` |  |  | stays-shell (in-image): coordinator 2026-12-06, no plan binary or Lua runner in the image (2637-e8ww); stays-shell: scripts/portability/bootstrap-shell-allowlist.txt (must run without the plan binary) |
| listener | `scripts/litmus-helper-browser-isolation.sh` | tool | 28 | `nc -l` | #1173 #1183 |  | GONE at 95dce80e4 (ported or removed; not offered) |
| listener | `scripts/orchestrate-enclave.sh` | tool | 490 | `--listen` | #1931 |  |  |
| listener | `scripts/test-spec-index-endpoint-classification.sh` | fixture | 269 | `nc -l` |  |  | GONE at 95dce80e4 (ported or removed; not offered) |

