# Fleet pool wiring, 2026-12-20: every manual step and the row that automates it

Order 3028-prst. Distilled from the pool wiring log the coordinator
(macuahuitl-fedora) kept on 2026-12-20, relayed verbatim to yoga on
2026-12-21. Code is cited by symbol, not by file and line.

## Operator direction (2026-12-20)

Hand-wire the pool once, record every manual step, and make later launches
wire themselves on the same Cloudflare and GitHub project and credentials.
Hosts are signed in to Cloudflare; there is no SSH between hosts; the
enclaves are tunnelled together into one enclave. Helpers: doris and
lenovinha, with memo later.

Rules that held throughout:

- no raw Lemonade port on the LAN;
- no plaintext credentials at rest;
- forges get no tokens;
- the router hides its backends;
- the link PR keeps `land:hold` until the operator approves the surface.

## The steps, as logged (times UTC, 2026-12-20)

| Host | Time | Manual step | Measured or found |
|---|---|---|---|
| macuahuitl | 16:39 to 22:54 | touched `config/manual-residency` to stop the stray-unload watch evicting a hand-loaded model | the switch is global, not per request |
| lenovinha | 18:15 to 18:17 | pulled Goedel-Prover-V2-8B Q4_K_M by hand | sha256 919203ed…914c02, snapshot 43fab68 |
| lenovinha | 18:15 | built `images/lean` plus a jq layer by hand; `lake exe cache get`; `lake build` | jq is outside the image policy |
| lenovinha | before 18:18 | fit trials on 8 GB VRAM | 4B-MTP at ctx 131072 with 4 slots fits; Goedel with 2 slots loads only at ctx 32768 (7.4 GB) and cannot sit beside the 4B |
| lenovinha | 18:18 | loaded 4B-MTP (ctx 131072, `-ngl 99`, 4 slots) and a 0.6B embedder in RAM | 7.2 GB in total |
| doris | 18:10 to 19:00 | read-only inventory; read the sign-in state from the tray log | no published inventory, no sign-in query |
| (design) | | #2697: a relay Worker, later dropped for Cloudflare Mesh | the relay's 120 s idle limit is below the 126 s first token of a 26.6k prompt; raising it to 600 s is the operator's open question |
| yoga | ~18:15 | FLM serve in rootless podman with `/dev/accel0` | Qwen3-4B: NPU prefill 640 tok/s, decode 18.6; 840M prefill 220, decode 18.4 |
| doris | 18:23 to 18:28 | Qwen4-35B at ctx 65536 | short prompt TTFT 1.0 s, 17.4 tok/s; 26.6k prompt TTFT 126 s, 16.3 tok/s |
| yoga | 18:28 | `--init` refused over a stray 18.2 image tag; untagged by hand | |
| yoga | 18:40 | `--ensure-enclave` defect | fixed by #2698 |
| yolanda | | licences and sha256 by hand through the Hugging Face API | Pythagoras-4B sha256 2e2ef65b…6023 |
| yolanda | | harness out of memory | the model costed at 3584 MiB, real about 4.9 GB |
| yolanda | | bench: NPU 583/17.1, Vulkan 301/13.5 (prefill/decode tok/s) | Goedel on Vulkan crashes with 0xC0000409 |
| all hosts | | llama-server's prompt cache grew RAM without bound | `--cache-ram 1024` keeps it flat |
| lenovinha | 20:10 to 20:12 | Pythagoras 98 tok/s; Kimina-1.7B 195/325/495 tok/s at 1/2/4 requests | the first ten-lemma run was void: the cache filled RAM |
| yoga | 21:03 | pulled `cloudflare/mesh` (licence approved by the operator) | pinned by digest in #2705 |

## Each step mapped to the row that removes it

| Manual step | Row | State |
|---|---|---|
| global `manual-residency` file | 3028-ryh4, a residency lease per forge request (2941-5cc6 owns the re-apply it pauses) | new |
| hand pull and hash check of a GGUF | 3028-h4ja, a pinned model manifest {repo, file, snapshot, sha256} that the lane pulls and verifies | new |
| hand build of the Lean image with a jq layer | 3028-keue, the lean front builds `tillandsias-lean` on first use, with no jq | new |
| 8 GB fit trials | 2940-tey7, VRAM-tier param_sets | landed (row still in_progress) |
| read-only inventory by hand | 2540-tres, the tray publishes host resources | ready |
| sign-in state read from the tray log | 3028-fwx5, the router asks the tray whether the host is signed in before it dials | new |
| FLM by hand in podman with `/dev/accel0` | 2936-rsgq (FLM in the container's Lemonade), 2932-v7kd (`/dev/accel` passthrough) | implemented |
| hand benches | 3028-8djv, a bench verb that refuses to load when free memory is short | new |
| unbounded prompt cache | #2704, `--cache-ram 1024` by default on low-RAM profiles | landed |
| `--init` refused over a stray tag, untagged by hand | 3028-6aee, `--init` names the newer stray tag and offers to untag it | new |
| model costed at 3584 MiB, real about 4.9 GB | 3013-fpiu | ready |
| enclaves joined by hand | 3009-tau8, `--mesh-login` (#2705 landed, #2715 open) | in_progress |
| Goedel on Vulkan crash | 3015-zbrg | ready |
| relay idle limit of 120 s | operator question on #2697 (raise it to 600 s) | open |

## Ownership

The residency lease, the model manifest, the bench verb and the router's
sign-in check are Local Models work, which memo and doris own. Yoga filed
these rows at the coordinator's request; yoga implements none of them
without the operator's go-ahead. The `--init` stray-tag row and the
lean-front row are outside the Local Models lane.

## Exit criterion (3028-prst)

On today's code a fresh host joining the pool needs at least one of the
manual steps above. The row closes when every mapped row is implemented and
a fresh host joins with none of them.
