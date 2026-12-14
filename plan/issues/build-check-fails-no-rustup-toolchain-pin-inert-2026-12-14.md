# `build.sh --check` fails on pre-existing lints: no rustup in the forge, so the pinned toolchain is inert

- Host: macuahuitl (Linux forge, opencode lane). Project: tillandsias. Reported 2026-12-14.
- Found while running the pre-push gate for order 1542-qkc8 on branch `work/1542-qkc8`.
- Spec: none claimed. This is a forge-provisioning + gate-robustness finding, not a
  spec violation; the spec-adjacent half is that `rust-toolchain.toml`'s pin is
  declared as authoritative ("THE one Rust toolchain every build uses") while nothing
  verifies a build actually honours it.

## Evidence

`./build.sh --check` → **rc=101**. `./build.sh --floor` → **rc=0** (passes).

The four `error:` lines are all the same two lints, reported once per compile unit
(bin and bin-test):

- `vault_bootstrap.rs` `is_running_in_vm`, at its `/etc/tillandsias/in-vm` marker
  branch. Clippy names the site
  `crates/tillandsias-headless/src/vault_bootstrap.rs:529:5` <!-- cite-ok: a verbatim clippy diagnostic, so it cannot be symbolised without destroying the quote; the durable symbol citation is just above -->
  and reports `error: this \`if\` guard returns a bool literal and is followed by
  another` (`needless_bool`, denied by `-D warnings`). Clippy's own help: reduce to
  `std::path::Path::new("/etc/tillandsias/in-vm").exists()`.
- `exec_allowlist.rs` `verbatim_argv_is_allowed`, at its
  `name.is_empty() || VERBATIM_ARGV_FORBIDDEN.contains(&name)` branch — same lint,
  named by clippy as
  `crates/tillandsias-headless/src/exec_allowlist.rs:133:5` <!-- cite-ok: a verbatim clippy diagnostic, so it cannot be symbolised without destroying the quote; the durable symbol citation is just above -->
  whose help is `!(name.is_empty() || VERBATIM_ARGV_FORBIDDEN.contains(&name))`.
- `error: could not compile \`tillandsias-headless\` (bin "tillandsias") due to 2 previous errors`
- `error: could not compile \`tillandsias-headless\` (bin "tillandsias" test) due to 2 previous errors`

**Neither site is mine, and neither is new.** Both are byte-identical on
`origin/linux-next` (`git show origin/linux-next:<path>` reproduces the same
`if … { return true; } false` shape at both lines). The last commits touching them
are `219a09df5` (1719-83po) and `8da69db29` (2568-yu6q), both older than this
branch. `git diff --name-only origin/linux-next...HEAD` for `work/1542-qkc8` lists
exactly two files — `skills/advance-work-from-plan/SKILL.md` and
`scripts/lua/test-typed-door-recipe-forwards-runtime-env.lua` — none of them
Rust. (The gate step `scripts/gate-steps.d/1070-1542-qkc8.step` was filed
alongside this finding and later withheld: `check-gate-step-regimes` refuses a
Linux-only `STEP_SECOND_REGIME` record, and no darwin/msys host was reachable
from this forge to supply a genuine one — see the ASK note event on 1542-qkc8.)

**Why the lints fire here and not on the pinned compiler.** `rust-toolchain.toml`
declares `channel = "1.99.0"` (order 1562-tc7p), and its own header says rustup
reads that file for every cargo/rustc run under this tree. This forge has **no
rustup at all**:

- `rustup` → `command not found`; no `~/.rustup`, no `~/.cargo/bin`.
- `rustc`, `cargo`, `cargo-clippy`, `clippy-driver` all resolve to `/usr/sbin/`
  Fedora system packages: `rustc 1.100.0 (0ef1bc386 2026-11-09)
  (Fedora 1.100.0-1.fc44)`, `clippy 0.1.100`.
- `build.sh` only prepends `$HOME/.cargo/bin` to PATH *when that directory
  exists* (its "Prefer a rustup-managed toolchain" block), so a
  rustup-less host is tolerated by design and silently falls through to whatever
  cargo is on PATH.

Clippy 1.100.0's `needless_bool` is stricter than 1.99.0's: it now rejects the
`if cond { return true; } <literal>` idiom, which the two sites above use. The
error text names the newer docs explicitly —
`rust-lang.github.io/rust-clippy/rust-1.100.0/index.html#needless_bool`.

So the gate is not compiling the toolchain the repository declares, and the two
"failures" are a compiler-version mismatch, not a defect in the code.

## Root cause

Two independent gaps that combine:

1. **The pin is declared but not enforced.** Nothing in the gate checks that the
   compiler actually used matches `rust-toolchain.toml`'s `channel`.
   `scripts/lua/check-toolchain-pinned.lua` validates only that the *declared*
   channel does not float (it refuses `flake.nix`'s `rust-bin.<channel>.latest`);
   it never resolves the channel or confirms a matching toolchain is installed. A
   forge without rustup therefore passes that guard while every Rust gate runs on a
   different compiler than the pin names.
2. **A pre-existing lint breakage hides every new gate step.** `--check` aborts at
   the clippy stage before reaching `scripts/gate-steps.d/`, so on this host a newly
   added step is never exercised by `--check` at all. During 1542-qkc8 the new step
   `1070-1542-qkc8.step` had to be validated by running its fixture directly plus
   the three standing guards, because `--check` could not reach it.

The combination is what makes this worse than a normal broken-gate report: the gate
fails for a reason unrelated to the change under test, and the failure simultaneously
suppresses the part of the gate the change is actually about.

## Work (bounded follow-up)

1. **Decide the regime** — this is an operator decision, not an agent one:
   either provision rustup + 1.99.0 into the forge image so the pin is honoured and
   Rust gates compile what the pin declares, or move the pin deliberately as
   `rust-toolchain.toml` itself instructs ("MOVING THE PIN IS A DELIBERATE PR …
   gate it on every platform") and fix the two lints for 1.100.0.
2. **Make the toolchain guard fail loud.** Add a check that the compiler the Rust
   gates actually resolve to matches `rust-toolchain.toml`'s `channel`, and *refuse*
   (not skip) when no rustup is present to honour it. Today the mismatch is silent.
3. **Stop one pre-existing lint from hiding new steps.** Either run gate steps
   before/independently of the full clippy pass, or give `--check` a recorded
   baseline so a known pre-existing failure is reported as such and the remaining
   steps still run.

## What was deliberately NOT done

The two-line mechanical fix clippy itself suggests was **not** applied: it rewrites
Rust in a crate that no order on this branch owns, it is outside 1542-qkc8's scope
and exit criteria, and applying it would paper over a pin that is not being honoured
rather than fixing why the gate disagrees with the repository's own declaration.
Filed here for a decision instead.