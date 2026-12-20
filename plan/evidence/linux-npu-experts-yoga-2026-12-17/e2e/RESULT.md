# One forge session end to end on linux-small-npu, yoga, 2026-12-18 (order 2947-4dfx)

Built from work/2946-wvya (#2544) merged with linux-next: the musl launcher was
installed by hand (see below), and the images were built with `tillandsias --init`
(v56.12.18.2). The same question went to both lanes, launched with
`tillandsias --cloud 8007342/tillandsias ... --prompt "Ask this project's Local
Experts which git branch Linux hosts checkpoint to. Answer in one sentence and cite
the file the answer came from."`

| lane | agent | wall | tools | answer |
|---|---|---|---|---|
| `--opencode` | big-pickle (opencode cloud) | 49 s | methodology_ask, methodology_path | right: `linux-next`, cites methodology/multi-host-development.yaml:75-101 |
| `--local-models` | Router LemonadeLocal · auto | 189 s | experts_retrieve (mode exact) | **miss**: calls the answer "ambiguous" across AGENTS.md, CODEX.md, GEMINI.md and asks the user to pick one |

## What works

- The profile reached the forge. The router started with `profile linux-small-npu`;
  the limits were context 16384 and output 4096, from the profile; the first-turn
  prompt was slim-8k (worst lemon-coder 9546 of 14894). The Local Models agent
  called experts_retrieve. The full chain runs on this 14 GiB laptop.

## What does not

- **The local answer was wrong where the cloud one was right.** The retrieval
  returned "Platform Branch Coordination" excerpts from three agent instruction
  files. The local model treated three sources as a conflict instead of reading
  the branch from them, and it did not reach methodology/. This is the case the
  experts bench (13/15 with frozen excerpts) did not cover: what retrieval returns
  in a live forge.
- **Not observed:** which model served each turn (GPU 4B or NPU 4B), and whether
  the NPU was used at all. The lane cleanup removed the inference container, and
  its logs went with it.
- The banner read `host: unknown (unknown)` on the local lane and `yoga (linux)`
  on the cloud lane.

## Found on the way

- `./build.sh --release --install` refused with "Portable headless launcher not
  found" (the musl target) and exited 1. An earlier draft of this file said it
  exited 0; that was my compound command's status, which was the last
  element's. Cause: the launcher was built in the shared CARGO_TARGET_DIR
  (1807-shtg), and build.sh looked in the worktree's own target/. Fixed in
  2948-nars (#2550). The old binary (v56.12.5.1) stayed installed until the
  musl launcher was installed by hand.

Limits: one question, one run per lane.
