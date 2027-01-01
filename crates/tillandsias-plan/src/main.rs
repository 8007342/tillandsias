//! tillandsias-plan — agent-facing CLI over the plan ledger engine.
//!
//! Slice 1 (read-only): query + integrity check. The edit surface
//! (claim/event-append/status-flip with validated flushes) is slice 2.
//!
//! @trace spec:spec-traceability

use std::path::{Path, PathBuf};
use tillandsias_plan::{
    Ledger, Schema, answer, count_release, fragments, groundtruth, loop_status, methodology, spec,
    str_field, str_list,
};

/// ORDER 569. The capability manifest, embedded from the crate's own
/// `capabilities.txt` at COMPILE TIME.
///
/// `include_str!` is the load-bearing part: the list travels INSIDE the
/// artifact, so `tillandsias-plan capabilities` describes the sources this
/// binary was built from — not the sources sitting in whatever checkout happens
/// to be mounted next to it. A stale binary therefore reports a stale (or, if it
/// predates this order, an absent) capability set, which is exactly the signal
/// order 531 lacked when a pre-expert build stamped `experts: ready` and every
/// `plan_answer` came back `confidence=unsupported`.
///
/// The forge reads the SAME filename out of the mounted checkout to learn what a
/// relaunch would provide. One file, two readers — see capabilities.txt for why
/// this is data rather than a Rust array. If it becomes a Rust array again, the
/// shell side has to hardcode a second copy and the two will drift.
// @trace order:984-i4k2
#[path = "source_revision.rs"]
mod source_revision;
// ORDER 2804-rvnj: the --emit-* writers of cycle-metrics.sh, as `metrics-emit`.
mod metrics_emit;
// ORDER 2872-79zg: check-bash-dialect.lua, ported in slices.
mod bash_dialect;
mod mo_full_attestations;
mod shell_ratchet;
// ORDER 1287-h6qn — the same file build.rs include!s, so the embedded hash and
// the runtime hash are one implementation.
mod self_rebuild;
#[path = "validator_surface.rs"]
mod validator_surface;

const CAPABILITY_MANIFEST: &str = include_str!("../capabilities.txt");

/// The manifest's tokens, comments and blank lines stripped.
fn capability_tokens() -> Vec<&'static str> {
    CAPABILITY_MANIFEST
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect()
}

/// ORDER 583-dv9n. Every subcommand name `main` can dispatch — the DISPATCH
/// side of the capability surface, where [`capability_tokens`] is the DECLARED
/// side. The relationship is deliberately one-directional:
///
///   manifest → dispatch IS enforced behaviourally:
///   litmus:expert-capability-skew-honesty invokes every declared token, with a
///   negative control proving the check can fail.
///
///   dispatch → manifest is a WARNING, never a gate. An undeclared arm makes
///   the expert UNDER-report itself, which is fail-safe by design — the MCP
///   wrapper refuses to route to it, so nothing breaks, it merely looks
///   missing. The cost was silence: a subcommand added to the CLI but not to
///   capabilities.txt worked from the host and was invisible inside every
///   forge. `capabilities` now reports the omission on stderr (the forge runs
///   that self-report at every launch probe), so the drift is visible before it
///   reaches a forge instead of after.
///
/// Keep this in sync with the dispatch in `main`. Adding a subcommand there
/// without naming it here (or in capabilities.txt) is exactly the omission this
/// order exists to surface.
const DISPATCH_ARMS: &[&str] = &[
    "set-field",
    "session-tokens",
    "lock",
    "append-event",
    "answer",
    "arrival-routing-check",
    "blocked-by",
    "build-id",
    "blocked-closure",
    "blocking-counts",
    "burndown",
    "capabilities",
    "capability-matrix",
    "carry-forward-check",
    "carry-forward-check-batch",
    "check",
    "closure-evidence-check",
    "collect",
    "compact",
    "corpus-coverage",
    "declared-closures",
    "declared-closures-check",
    "dependencies-of",
    "decompose",
    "disk-preflight",
    "discipline",
    "roles",
    "policy",
    "expert-context-pack",
    "expert-serve",
    "experts-expand",
    "experts-retrieve",
    "experts-retrieve-exact",
    "expire-claims",
    "plan-events",
    "fragment-event-packets",
    "fragment-misplaced-definitions",
    "fragment-terminal-events",
    "fragments",
    "grade",
    "hash",
    "json",
    "list-replace",
    "loop-status",
    "loop-status-append",
    "loop-status-compact",
    "loop-status-fragments",
    "loop-status-verify",
    "lua",
    "mathlib-search",
    "methodology",
    "methodology-ask",
    "metrics-log-path",
    "metrics-emit",
    "check-bash-dialect",
    "check-mo-full-attestations",
    "check-shell-ratchet",
    "wip-check-added",
    "methodology-index",
    "msg",
    "next",
    "next-order",
    "validator-surface-hash",
    "parked-blocks",
    "pipeline",
    "ask",
    "coord",
    "predicate",
    "project-embed",
    "query",
    "ready",
    "fold-at",
    "forgotten",
    "select-rows",
    "split-parents",
    "experts-probe",
    "source-revision",
    "spec-envelope",
    "score-checks",
    "spec-floor",
    "spec-index",
    "spec-refusal-calibrate",
    "spec-retrieve",
    "status",
    "time",
    "validate-yaml",
    "verify-answer",
    "yaml",
    "yaml-get",
    "yaml-json",
    "yaml-type",
];

/// ORDER 583-dv9n. The dispatch arms an arbitrary declared set omits. Split out
/// so the detection logic is unit-testable against a synthetic manifest without
/// rebuilding: the real call sites pass the compiled-in manifest.
fn manifest_drift_against(declared: &[&str]) -> Vec<&'static str> {
    let mut drift: Vec<&'static str> = DISPATCH_ARMS
        .iter()
        .copied()
        .filter(|arm| !declared.contains(arm))
        .collect();
    drift.sort_unstable();
    drift
}

/// ORDER 583-dv9n. Dispatch arms absent from the compiled-in manifest. Empty on
/// a tree where every arm is declared; a non-empty result is a warning, never a
/// gate (see [`DISPATCH_ARMS`]).
fn manifest_drift() -> Vec<&'static str> {
    manifest_drift_against(&capability_tokens())
}

const USAGE: &str = concat!(
    "usage: tillandsias-plan [--index <path>] <command>\n",
    "         commands:\n",
    "           capabilities              ORDER 569. Print this binary's subcommand capability set,\n",
    "                                     one token per line on stdout and nothing else. The set is\n",
    "                                     embedded at COMPILE time, so it describes the sources this\n",
    "                                     artifact was built from. A binary WITHOUT this subcommand\n",
    "                                     predates order 569 and its capabilities are unknowable —\n",
    "                                     that absence is itself the stale-binary signal the forge\n",
    "                                     wrapper branches on.\n",
    "           capability-matrix         ORDER 808-7yrd. The FLEET HARDWARE matrix, folded from the\n",
    "                                     `capabilities:` fragment channel: one row per host_id, its\n",
    "                                     schedulable (device_class, lane, engine) triples, and its\n",
    "                                     present-but-unusable devices. Distinct from `capabilities`\n",
    "                                     above, which reports THIS BINARY's subcommands.\n",
    "                                     `--by-hardware` (805-r98w) re-keys it on (fingerprint,\n",
    "                                     substrate) and reports control=yes|no per hardware group,\n",
    "                                     so a caller can ASK whether a substrate control exists\n",
    "                                     rather than assume one; unidentified rows are listed, never\n",
    "                                     bucketed together.\n",
    "           experts-probe             ORDER 718-ja7g. Which expert TIER is live on this host, as\n",
    "                                     ONE line: l0 (file-backed, always ready) / l1 (retrieval —\n",
    "                                     needs BOTH an embeddings endpoint and a built index) / l2\n",
    "                                     (synthesis). Closed vocabulary per tier: ready | unset |\n",
    "                                     unreachable | no-index | scheme-unsupported | malformed.\n",
    "                                     `advice=` names ONE next action. Exit 0 when every\n",
    "                                     configured tier answers, 1 otherwise — ADVISORY, not a\n",
    "                                     gate: a dev host with no endpoint is a supported state and\n",
    "                                     L0 still answers with citations. Both MCP servers consume\n",
    "                                     this instead of each re-deriving reachability.\n",
    "           corpus-coverage           Which repository file types the spec/answer corpus indexes,\n",
    "                                     which it DECLINES and why. Read-only. The declined list is\n",
    "                                     explicit so an answer's absence can be attributed to a\n",
    "                                     deliberate boundary rather than mistaken for a retrieval\n",
    "                                     miss — the two look identical from the asking side.\n",
    "           check [--strict-fragments]\n",
    "                                     integrity + schema validation (exit 1 on violations).\n",
    "                                     ORDER 796-4ydb. A fragment the fold could not parse is\n",
    "                                     always named on stdout as `malformed: <path>` and the\n",
    "                                     verdict says `incomplete:` instead of `ok:` — the checks\n",
    "                                     that passed were run over less than the plan. It exits 0\n",
    "                                     anyway, because build.sh runs this on every host and a\n",
    "                                     fleet-wide refusal makes one host's typo every host's red\n",
    "                                     build (699-dycj). --strict-fragments arms that refusal for\n",
    "                                     a caller that cannot tolerate a partial corpus: exit 3,\n",
    "                                     distinct from 1 so 'incomplete' and 'unsound' never blur.\n",
    "           closure-evidence-check <fragment.yaml>\n",
    "                                     exit 1 if the fragment sets a closure rung\n",
    "                                     (completed/verified/done) with no evidence event (686-7qcm)\n",
    "           declared-closures [--] | declared-closures-check <fragment.yaml>\n",
    "                                     ORDER 885-92iu. A `verifiable_closure` that NAMES a\n",
    "                                     litmus test must name one that exists AND that some\n",
    "                                     spec binds — execution is binding-driven, so an unbound\n",
    "                                     test runs in no suite and is as inert as a missing one.\n",
    "                                     Bare form REPORTS over the folded ledger (exit 0, there\n",
    "                                     is standing debt); `-check` GATES one fragment (exit 1),\n",
    "                                     so new debt is refused when it is FILED.\n",
    "           fragment-misplaced-definitions <fragment.yaml>\n",
    "                                     ORDER 812-d45t. Print the packet_ids of `events:`\n",
    "                                     entries that carry DEFINITION fields but no `event:` —\n",
    "                                     a packet written under the wrong key, which every gate\n",
    "                                     accepts and the fold then drops entirely.\n",
    "           fragment-event-packets <fragment.yaml>\n",
    "                                     ORDER 797-qm4t. Print EVERY packet_id an events block\n",
    "                                     addresses, whatever the event type, one per line, exit 0.\n",
    "                                     The terminal-only sibling below cannot see a `note` or\n",
    "                                     `progress` event aimed at a packet_id that does not exist,\n",
    "                                     so such work is discarded in silence. Same YAML parse and\n",
    "                                     the same exit 3 on an unparseable fragment.\n",
    "           fragment-terminal-events <fragment.yaml>\n",
    "                                     ORDER 752-pst5. Print the packet_ids whose events block\n",
    "                                     DECLARES a terminal `completed` event (inline packet\n",
    "                                     `events:` or the top-level `events:` form), one per\n",
    "                                     line, exit 0. A YAML parse bounds attribution to the\n",
    "                                     events block, so PROSE that quotes the marker inside a\n",
    "                                     block scalar is never read as a declaration. Backs the\n",
    "                                     closure-event pass of check-fragment-status-loss.lua.\n",
    "           carry-forward-check-batch <fragment.yaml>...\n",
    "                                     ORDER 1500-gu5r. carry-forward-check over MANY\n",
    "                                     fragments in one process: one tab-separated line per\n",
    "                                     result — `<path>\\tparsed`, `<path>\\tgap\\t<id>`,\n",
    "                                     `<path>\\tunreadable\\t2`, `<path>\\tunparseable\\t3` —\n",
    "                                     in argument order, exit 0. The per-file arm below is\n",
    "                                     unchanged; a caller probes for this name and falls back.\n",
    "           carry-forward-check <fragment.yaml>\n",
    "                                     ORDER 831-ezea. Print the packet_ids this fragment\n",
    "                                     TOUCHED (has an event for) and LEFT OPEN (no terminal\n",
    "                                     event, status: value, or declared status) while naming\n",
    "                                     no `next_action` — one per line, exit 0. Closures are\n",
    "                                     EXEMPT: a carry-forward note on a terminal row is a dead\n",
    "                                     letter no selector reads again. Same YAML parse and the\n",
    "                                     same exit 3 on an unparseable fragment as its three\n",
    "                                     fragment-* siblings. ADVISORY today (adoption 4.6%),\n",
    "                                     see scripts/lua/check-carry-forward.lua for the promotion bar.\n",
    "           arrival-routing-check <fragment.yaml>...\n",
    "                                     ORDER 831-ezea, the ARRIVAL half of carry-forward.\n",
    "                                     Print `population|<n>` (rows the named fragments NEWLY\n",
    "                                     DEFINE, by origin, so a G-Set re-declaration is not an\n",
    "                                     arrival) then one `overlap|<id>|<predicate>|<sentence>`\n",
    "                                     per collision with an OPEN row. Predicates: owned_files\n",
    "                                     (the rule as written, from the same fold answer_next\n",
    "                                     uses for claim exclusion, at OpenRows scope), and\n",
    "                                     deliverable / title (normalized string EQUALITY only —\n",
    "                                     the re-filing class, never semantic sameness). Does NOT\n",
    "                                     decide the pickup_role disjunct: both roles are printed\n",
    "                                     for the reader. Exit 0 with overlaps (ADVISORY, bar in\n",
    "                                     scripts/lua/check-arrival-routing.lua), 3 on a named fragment\n",
    "                                     the fold could not read.\n",
    "           next-order [prefix] [--quiet]\n",
    "                                     mint a COLLISION-FREE order token for a new packet.\n",
    "                                     The token prints first; --quiet prints only the token.\n",
    "                                     The suffix differs on every call (1874-4sqt).\n",
    "           MCP tool names are accepted as aliases: plan_status = status, plan_next = next,\n",
    "                                     methodology_ask = methodology-ask (1874-4sqt).\n",
    "           validator-surface-hash    what this binary was BUILT from; --current what the\n",
    "                                     checkout holds now; --check compares them (0 same,\n",
    "                                     3 different, 4 cannot ask) — 1287-h6qn\n",
    "           build-id                  which SOURCES this binary was compiled from (984-i4k2)\n",
    "           source-revision [dir]     what a rebuild from a checkout would bake (984-i4k2)\n",
    "                                     (<seq>-<suffix>, e.g. 581-k3f9). Never compute the\n",
    "                                     'next free order' yourself: that reads a ledger snapshot\n",
    "                                     which is stale the moment another host commits, so\n",
    "                                     concurrent filers pick the SAME number. The minted token\n",
    "                                     is PERMANENT — never renumber it. A prefix shared by two\n",
    "                                     packets is normal. See methodology/distributed-work.yaml\n",
    "                                     -> order_id_allocation.\n",
    "           plan-events <packet_id|order>\n",
    "                                     ORDER 882-vqe4. Print a packet's FOLDED events —\n",
    "                                     base PLUS fragment overlay — one per line as\n",
    "                                     <type>\\t<ts>. Exists because callers were counting\n",
    "                                     activity by grepping plan/index.d/ alone, which goes\n",
    "                                     blind the moment compaction folds a fragment into\n",
    "                                     the base. Exit 1 only for an unresolvable id; an\n",
    "                                     existing packet with no events prints nothing and\n",
    "                                     exits 0, which is what a stranded claim looks like.\n",
    "           expire-claims [--ttl-hours N] [--write] [--dry-run] [--list-live] [--now-epoch S] [--host H]\n",
    "                         (default DRY-RUN: writing requires --write; 1067-24q6)\n",
    "                                     ORDER 672-bz7u. Return stranded in_progress claims to\n",
    "                                     ready: any packet whose LAST recorded event activity is\n",
    "                                     older than the TTL (default 24h) gets a status fragment\n",
    "                                     flipping it back to ready with a progress event naming\n",
    "                                     the expiry. --dry-run lists without writing. A packet\n",
    "                                     with NO parseable activity timestamp is reported as\n",
    "                                     unknown-age and NEVER expired (fail conservative).\n",
    "           status <id|order>         one packet's status line\n",
    "           status <id|order> --field <name>\n",
    "                                     the FOLDED value of one field as JSON (1601-398e)\n",
    "           next-action <id|order>    the EFFECTIVE next_action — newest of the\n",
    "                                     packet field and any event carrying one. Reading\n",
    "                                     the field alone returns a stale queue, because\n",
    "                                     `packets:` is a G-Set and cycles append events\n",
    "                                     rather than re-declaring the packet (864-r9wt).\n",
    "           blocked-by <id|order>     packets directly blocked by X\n",
    "           dependencies-of <id|order> X's direct unsatisfied depends_on prerequisites\n",
    "           blocked-closure <id|order> everything transitively downstream of X\n",
    "           parked-blocks [id|order]  dependents invisibly blocked behind a PARKED\n",
    "                                     packet (implemented/needs_clarification/blocked/\n",
    "                                     failed); no arg = whole ledger (order 686-7qcm)\n",
    "           split-parents             ORDER 750-zrt4. Packets SPLIT INTO children that\n",
    "                                     are still `ready`, so the selector keeps offering\n",
    "                                     them: 722-ecne was ranked urgent= on four\n",
    "                                     consecutive cycles and claimed by nobody, and\n",
    "                                     606-bvnp ranked #1 claimable with all four slices\n",
    "                                     already spoken for. One TSV row per parent, NAMING\n",
    "                                     the children and their statuses so a host reading\n",
    "                                     the exclusion knows where the work went. A parent\n",
    "                                     that legitimately keeps direct work of its own\n",
    "                                     declares `retains_direct_work: true` and is never\n",
    "                                     reported; an unresolvable child is skipped, so a\n",
    "                                     typo cannot make a parent unclaimable. REPORTS\n",
    "                                     ONLY (exit 0) — auto-obsoleting a split parent\n",
    "                                     would satisfy its dependents and turn a selection\n",
    "                                     nuisance into a false green.\n",
    "           ready [role]              ready packets (optionally for a pickup role)\n",
    "           next [role] [--release V] [--limit N]\n",
    "                                     ORDER 606-xu52. The cold-start selector: at most FIVE\n",
    "                                     cited, release-aware, role-compatible, dependency-clear,\n",
    "                                     unleased claimable packets, ranked deterministically\n",
    "                                     (priority, release-targeted first, order). Release\n",
    "                                     defaults from the folded '## ACTIVE RELEASE' heading;\n",
    "                                     no release anywhere is a typed refusal. Milestones and\n",
    "                                     criteria holders are never offered as claims. Natural\n",
    "                                     aliases via `answer`: \"what's next?\" and\n",
    "                                     \"what v0.5 work can I do on linux?\".\n",
    "           blocking-counts [--release V] [--limit N] [--epic E --claimable-by ROLE]\n",
    "                                     ORDER 632-retq. `<packet_id>\\t<count>` — how many READY\n",
    "                                     packets each id blocks, counted over EVERY ready packet\n",
    "                                     rather than one role's, because a packet in another column\n",
    "                                     is frequently the thing this one waits on.\n",
    "           fold-at <rev> <out.yaml>  write that commit's folded ledger as one file\n",
    "           forgotten [--limit N] [--min-age-days N] [--now-epoch S]\n",
    "                                     ORDER 718-jqt5. READY packets the fleet has stopped\n",
    "                                     noticing, as TSV: order, packet_id, age_days, leased,\n",
    "                                     blocking. Eventless first (oldest ORDER first, since\n",
    "                                     next-order mints monotonically), then stalest, then\n",
    "                                     fewest dependents — a leaf is what a residual-maximising\n",
    "                                     selector never reaches. Milestones excluded: they are\n",
    "                                     containers, not claimable work. Total order, no seed:\n",
    "                                     the same ledger yields the same list on every host.\n",
    "           select-rows [--claimable-by R] [--release V] [--limit N]\n",
    "                                     ORDER 632-retq. The batch selector's projection, as TSV:\n",
    "                                     rank, release_target, order, packet_id, urgency, release.\n",
    "                                     Already filtered to ready + claimable + release +\n",
    "                                     dependency-clear + unleased, so the caller needs no jq.\n",
    "                                     scripts/select-work-batch.sh needed NINETEEN jq calls to\n",
    "                                     build this, which is why it could not run on a host without\n",
    "                                     jq; satisfying that dependency per host repeats the yq/ruby\n",
    "                                     exposure, so the projection moves to the binary that already\n",
    "                                     owns the ledger.\n",
    "           query [--status S] [--role R] [--release V] [--tag T]... [--limit N] [--json]\n",
    "                                     ORDER 582-26mm. THE generic filtered reader over the\n",
    "                                     FOLDED ledger (base ⊕ plan/index.d/ fragments): the only\n",
    "                                     correct way to enumerate packets by status / pickup_role /\n",
    "                                     desired_release / capability_tags. Release matching is exact;\n",
    "                                     an unknown release is an error, never an ignored constraint.\n",
    "                                     project-info plan_query and drain-queue\n",
    "                                     both route here; a reader that forgets fragments reports a\n",
    "                                     stale ledger with total confidence. TSV by default\n",
    "                                     (order<TAB>packet_id<TAB>desired_release<TAB>tags); --json\n",
    "                                     emits the plan_query projection array.\n",
    "           burndown <milestone>      release-target children with statuses\n",
    "           answer <question...>      the CITED answer envelope as JSON (order 394b)\n",
    "           disk-preflight [--repo D] [--target D] [--l0] [--floor-gib N] [--cargo-target D] [--no-worktrees] [--dry-run]\n",
    "                                     ORDER 1878-2cwt. Before a new worktree: when free\n",
    "                                     space on --target (default --repo, default .) is\n",
    "                                     below max(2 GiB, 15%) (--l0: 25%), evict CLEAN and\n",
    "                                     PUSHED worktrees, oldest HEAD first. Prints ok:disk-\n",
    "                                     preflight:... (exit 0) or refused:disk-low:<path>:<free>\n",
    "                                     (exit 1). Never evicts dirty or unpushed worktrees.\n",
    "                                     First prunes <cargo target>/debug/incremental (oldest\n",
    "                                     session first; never deps/ or build/; not while a build\n",
    "                                     holds the target) and prints pruned:incremental:<dir>:\n",
    "                                     dirs=<n>:freed=<bytes>. --floor-gib sets the floor;\n",
    "                                     --no-worktrees evicts none (2329-9etw).\n",
    "           decompose <query...>      adversarial query decomposition via LLM\n",
    "                                     (order 920-pxg6). Returns a JSON array of\n",
    "                                     {prompt, kind} variants for concurrent dispatch.\n",
    "           pipeline <query...> [--domain D]\n",
    "                                     ORDER 920-pxg6. THE grounded pipeline, CLI front-end:\n",
    "                                     tier -> decompose -> per-variant domain-filtered\n",
    "                                     retrieval from the published spec index -> synthesis\n",
    "                                     over retrieved context -> only-if-used citations ->\n",
    "                                     Rust validation -> collect merge. Emits the ratified\n",
    "                                     answer envelope: cited, or the typed unsupported:\n",
    "                                     refusal — never raw model prose. Same function as\n",
    "                                     expert-serve (one pipeline, two front-ends).\n",
    "           coord <join|send|recv|overview get|put|claim-overlay|release|claims|next|heartbeat> [--ns NS]\n",
    "                                     ORDER 1826-gi8e. The fleet coordinator client: budgeted,\n",
    "                                     batched, adaptive heartbeat. Every answer carries source;\n",
    "                                     `coord next` falls back to the git ledger when offline.\n",
    "           ask [--root D] [--domain D] [--] <query...>\n",
    "                                     ORDER 1823-4kwh. THE expert client entry for shell\n",
    "                                     front-ends (forge-plan.sh spec_answer, tellme): the\n",
    "                                     same run_grounded as `pipeline` and expert-serve, so\n",
    "                                     pack, budget, refusal and model choice live in one\n",
    "                                     place. --root names the checkout citations are\n",
    "                                     validated against (default: the --index checkout).\n",
    "           expert-context-pack [--root D] [--out F | --print]\n",
    "                                     ORDER 1815-tei4. Write the deterministic expert\n",
    "                                     context pack (<= 4800 bytes; default\n",
    "                                     <root>/.forge-expert-context.md): forge constraints,\n",
    "                                     the project's own identity, discipline and\n",
    "                                     CLAUDE.md/AGENTS.md excerpts. Leads every synthesis\n",
    "                                     prompt byte-identically (prefix-cache reuse).\n",
    "           experts-expand [--index-dir D] <excerpt-id>\n",
    "                                     ORDER 2685-jvp6. Expand an experts-retrieve id\n",
    "                                     (x1:<commit>:<a>-<b>:<path>) to its chunk text; a\n",
    "                                     typed stale: refusal when the index has moved on.\n",
    "           mathlib-search [--root D] [--mode hybrid|name|vector|text] [--k N]\n",
    "                          [--goal <binders : statement>] <query...>\n",
    "                                     ORDER 3073-mlsr. The project's lean-search service\n",
    "                                     (lean-finder fused in hybrid): ranked Mathlib hits\n",
    "                                     {name, kind, signature, module, score, source} or a\n",
    "                                     typed status with a remedy. The forge-plan MCP's\n",
    "                                     mathlib_search tool.\n",
    "           experts-retrieve [--root D] [--index-dir D] [--mode exact|survey]\n",
    "                            [--max-results N] [--expand section|chunk] <question...>\n",
    "                                     ORDER 2677-iicq. Retrieve-only Local Experts for a\n",
    "                                     cloud agent: top-k {path, lines, key, kind, tier, score,\n",
    "                                     above_floor, excerpt} above-floor first + freshness,\n",
    "                                     excerpts <= 6000 chars, typed unsupported: (scores\n",
    "                                     kept) under the floor, zero chat calls. ORDER\n",
    "                                     2886-v3eh: --mode exact answers ONE section in full\n",
    "                                     (--expand chunk: the chunk alone), or ambiguous: with\n",
    "                                     <= 3 names, never a list; --max-results caps survey.\n",
    "                                     Capability token: experts-retrieve-exact.\n",
    "           expert-serve [--port N] [--root D]\n",
    "                                     ORDER 920-pxg6. OpenAI-compatible loopback front-end\n",
    "                                     over the SAME grounded pipeline: 127.0.0.1:11436 by\n",
    "                                     default, POST /v1/chat/completions (non-stream and\n",
    "                                     stream:true SSE ending 'data: [DONE]'; the model id\n",
    "                                     IS the domain: all|spec|code|methodology|cheatsheet;\n",
    "                                     model retrieve = scored excerpts, no synthesis),\n",
    "                                     GET /v1/models, 404 JSON otherwise. Refusals are\n",
    "                                     rendered VERBATIM as completion content (HTTP 200,\n",
    "                                     finish_reason stop). Serves until stdin EOF —\n",
    "                                     </dev/null exits immediately. One pinned stderr line\n",
    "                                     on start; nothing on stdout.\n",
    "           collect                   first-wins dedup of responses via Lua runtime\n",
    "                                     (order 920-pxg6). Reads JSON array from stdin,\n",
    "                                     returns collected envelope on stdout.\n",
    "           validate-yaml <file>...   ORDER 746-htj9. Load each file with serde_yaml and\n",
    "                                     report ok:yaml-loads / blocked:yaml-load-failed /\n",
    "                                     blocked:yaml-empty (zero bytes or whitespace only) /\n",
    "                                     blocked:yaml-unreadable. THE sanctioned YAML reader:\n",
    "                                     no interpreter (yq, ruby) exists in all three\n",
    "                                     environments the gates run in; this binary does.\n",
    "           yaml-get <file> <path>    ORDER 746-htj9. Read a dotted path and print the\n",
    "                                     sequence space-joined. Missing key is EMPTY, not an\n",
    "                                     error; unparseable stays its own verdict (720-24u6).\n",
    "           yaml-json <file>          ORDER 746-htj9. Emit the document as JSON on stdout,\n",
    "                                     so rich queries compose with jq — the one query tool\n",
    "                                     present in ALL THREE environments: yaml-json f | jq '…'.\n",
    "                                     The yq filters this retires are already jq syntax.\n",
    "           yaml-type <file>          ORDER 746-htj9. Top-level node kind in yq spelling\n",
    "                                     (!!map, !!seq, !!str, …), so pre-push can assert\n",
    "                                     fragment shape without yq.\n",
    "           verify-answer [--root D]  read an envelope on stdin; exit 1 if any citation\n",
    "                                     does not resolve or its span does not contain the claim.\n",
    "                                     ORDER 801-g9nn: also derives caller-relation\n",
    "                                     (same|behind|ahead|diverged|unfetched|unknown) between D's\n",
    "                                     HEAD and the answer's commit, and exits 3 — not 1 — when a\n",
    "                                     citation is SOUND at its own commit but stale here.\n",
    "           methodology [--root D] [--file S] <yaml.path>\n",
    "                                     ORDER 394c. YAML path query over methodology.yaml and\n",
    "                                     methodology/**/*.yaml. Prints the 394b envelope: the\n",
    "                                     matched block plus a resolvable file:line. An unknown\n",
    "                                     path is confidence=unsupported, never a guess.\n",
    "           methodology-ask [--root D] [--file S] <question...>\n",
    "                                     route a canonical discipline question to its YAML path,\n",
    "                                     then answer it. Unrouted questions are unsupported.\n",
    "           methodology-index [--root D]\n",
    "                                     every indexed path with its file:line (the query surface)\n",
    "           push-row <plan/index.d/FRAGMENT.yaml>...\n",
    "                                     ORDER 2525-prow. Push fragments to trunk through the lane, and\n",
    "                                     remove each untracked copy once trunk holds the same bytes.\n",
    "           lock run [--name N] [--timeout SECS|none] [--root DIR] [--log FILE] -- CMD...\n",
    "                                     ORDER 2115-jkdv. Run CMD under a host-wide named flock\n",
    "                                     (replaces scripts/with-smoke-lock.sh). CMD inherits the TTY and\n",
    "                                     stdio but never the lock fd (CLOEXEC); exit is CMD's, 75 on\n",
    "                                     lock-wait timeout, 64 usage.\n",
    "           session-tokens [--since <utc>] [--transcript <path>]\n",
    "                                     ORDER 1437-3pj7. This session's BILLED tokens from the harness\n",
    "                                     transcript (message.usage, deduplicated by message.id), plus the\n",
    "                                     sub-agent totals; source=absent or absent:schema-drift:<field>\n",
    "                                     with zeros when it cannot measure. Never a guess.\n",
    "           discipline show [--json] | target --platform <p> | check-ref <ref> | derive [--json]  [--root D] [--seed F]\n",
    "                                     ORDER 1446-664f: derive observes the project (origin HEAD, integration\n",
    "                                     branches, work refs, author emails, PR merges, hooks) and prints\n",
    "                                     derived=<n> seed=<n|none> effective=<n>; an enforced rule refuses only\n",
    "                                     when its qualifier is observed, else warns :seed-ahead-of-reality.\n",
    "                                     Observations read the checkout's refs as of its LAST FETCH:\n",
    "                                     `git fetch origin` first (a note: line says when nothing was fetched).\n",
    "                                     ORDER 1443-w79y. The branch-discipline seed\n",
    "                                     (.tillandsias/branch-discipline.yaml): level, per-rule\n",
    "                                     enforcement, integration branch per platform, ref grammar.\n",
    "                                     No seed = level 0 advised: nothing is refused. check-ref exits\n",
    "                                     1 only when an ENFORCED rule refuses the ref.\n",
    "           roles check [--root D]\n",
    "                                     Check .tillandsias/agent-roles.yaml and show which limits each\n",
    "                                     harness enforces.\n",
    "           roles render --harness H --facts FILE [--root D]\n",
    "           policy eval [--host-kind bare-metal|forge|ci] [--regime R] [--caller C] [--cwd D]\n",
    "                       [--root D] [--seed F] -- <argv...>  |  policy show [--root D] [--seed F]\n",
    "                                     ORDER 1443-isrk. The command policy: allow | deny | consent for\n",
    "                                     one argv, from a compiled-in floor (no-shell-strings,\n",
    "                                     no-credential-mutation, soft-/hard-reset, workspace-destroy,\n",
    "                                     force-push) plus .tillandsias/command-policies.yaml, which can\n",
    "                                     only tighten it. Token on stdout, why:/remedy: on stderr;\n",
    "                                     exit 0 allow, 1 deny, 4 consent.\n",
    "           msg whoami|send|recv|list|agents|status|lint|gc [--lane <lane>]\n",
    "                                     ORDER 1506-nvqt. The fleet message bus's LOCAL store: send\n",
    "                                     (body on stdin or --body-file, never argv) checks the 600-byte/\n",
    "                                     8-line shape, refuses secret-shaped bodies and out-of-bounds\n",
    "                                     --ttl (60..604800, default 86400), resolves --to lists and\n",
    "                                     @groups from plan/fleet/, and prints ok:msg:queued:<id> at once;\n",
    "                                     status reads the receipt (pending | acked:<mailbox>@<ts> +\n",
    "                                     via:<rung> | undelivered:<reason>). There is no ack verb: the\n",
    "                                     ack is the infrastructure's. `msg` alone prints the grammar.\n",
    "           check-bash-dialect\n",
    "                                     ORDER 2872-79zg: the bash-3.2 / BSD-tool dialect check (was\n",
    "                                     scripts/lua/check-bash-dialect.lua, now a shim): same verdicts, exit 0/1/3.\n",
    "           check-mo-full-attestations [--host <label>]\n",
    "                                     ORDER 2872-ntxp: the MO-FULL ledger check (was scripts/lua/\n",
    "                                     check-mo-full-attestations.lua, now a shim); same verdict lines, exit 0/1.\n",
    "           check-shell-ratchet [--dump-floors]\n",
    "                                     ORDER 2872-847h: the shell ratchet (was scripts/lua/check-shell-ratchet.lua,\n",
    "                                     now a shim): same verdict lines and exit codes 0/1/3.\n",
    "           metrics-emit [--root <dir>] <timing|context|timing-batch|tokens|flow> [key=value ...]\n",
    "                                     ORDER 2804-rvnj: append one metrics record (the cycle-metrics.sh\n",
    "                                     --emit-* writers, same bytes); always exits 0.\n",
    "           wip-check-added <fragment.yaml>...\n",
    "                                     ORDER 2806-gfdp: refuse added fragments that file a row at\n",
    "                                     in_progress past its host's WIP limit (the set-field count).\n",
    "           metrics-log-path <basename> [repo-root]\n",
    "                                     ORDER 1125-92xa. Where THIS BINARY would put a metrics log:\n",
    "                                     <checkout>/.cache/metrics/<basename>, falling back to /tmp when\n",
    "                                     there is no writable checkout. Mirrors scripts/metrics-log-path.sh,\n",
    "                                     which a Rust binary cannot source — this subcommand exists so the\n",
    "                                     two implementations can be COMPARED by a gate (arm 1b of\n",
    "                                     scripts/lua/test-metrics-log-path-agreement.lua) instead of drifting.\n",
    "                                     Before it, the CLI wrote usage records to a hardcoded /tmp while\n",
    "                                     every shell reader looked in .cache/metrics: 901 records written,\n",
    "                                     0 readable. Reads no ledger, so it answers on a broken one.\n",
    "           append-event <id|order> <type> (--summary-file <path>|-) --ts <ISO> [--agent A] [--host H]\n",
    "                                     Prose comes from a FILE or stdin so the shell cannot expand it (971-7muc).\n",
    "                                     A literal <summary> argument still works but is REFUSED when it carries\n",
    "                                     shell-expansion residue; a balanced substitution is invisible by then.\n",
    "                                     append an event, VALIDATED before flush (refuses a broken ledger).\n",
    "                                     --agent defaults from TILLANDSIAS_AGENT_ID and REFUSES when both\n",
    "                                     are absent; --host defaults to the compiled platform (772-4se9).\n",
    "                                     WRITE TARGET differs from set-field's, invisibly at the call\n",
    "                                     site: a NEW plan/index.d/ fragment when the packet was DECLARED\n",
    "                                     in one, the folded plan/index.yaml otherwise — both print ok:.\n",
    "                                     Stage plan/ wholesale (git add plan/) BEFORE the gate, or the\n",
    "                                     event stays local while the ok: line reads as landed (746-htj9;\n",
    "                                     measured twice on 2026-08-29, on two hosts).\n",
    "           grade [--root D] [--case ID] [--envelope F|-] [--list-engines] [SET.yaml ...]\n",
    "                                     ORDER 394d. Grade the experts against the COMMITTED ground\n",
    "                                     truth. Defaults to openspec/litmus-tests/groundtruth/\n",
    "                                     expert-groundtruth-rung1.yaml; pass more query sets (or a\n",
    "                                     glob) to grade further corpora with the same harness.\n",
    "                                     --envelope grades ONE case against an envelope captured\n",
    "                                     elsewhere (e.g. off the MCP server). Exit 1 = graded RED,\n",
    "                                     exit 2 = the harness could not run at all.\n",
    "           spec-index --out <dir> [--root D] [--project [--prev <dir>] [--repo <git dir>]]\n",
    "                                     ORDER 2937-xdxy: chunks.jsonl = the existing tiers only;\n",
    "                                     project.jsonl = the project queue in value order (prose,\n",
    "                                     source newest-first by git log, tests, rest).\n",
    "           project-embed --entry <dir> --endpoint <v1 base> --model M [--prefix P]\n",
    "                         [--prev <dir>] [--health <base>] [--batch N] [--segment N]\n",
    "                                     ORDER 2937-xdxy. Embed <entry>/project.jsonl in the\n",
    "                                     background into atomically renamed segments/<seq>/;\n",
    "                                     pauses while a chat turn runs (Lemonade /health), only\n",
    "                                     with the embedder resident; resumable; reuses vectors.\n",
    "                                     ORDER 2934-qdpy. --project: the whole project (source by\n",
    "                                     symbol, plan rows, manifests by key, forge tier), files.jsonl\n",
    "                                     + coverage.tsv beside chunks.jsonl, coverage lines on stderr;\n",
    "                                     --prev reuses chunks of files whose sha256 is unchanged.\n",
    "                                     ORDER 547. Chunk the whole-spec corpus into <dir>/chunks.jsonl\n",
    "           spec-retrieve --index-dir <dir> --query-vec <f> [--query-text Q] [--k N]\n",
    "                                     network-free cosine top-k over caller-supplied embeddings\n",
    "           score-checks\n",
    "                                     ORDER 977-j6qu. THE centicolon scorer. Reads\n",
    "                                     `<check-id> <weight> <pass|fail>` lines on stdin and\n",
    "                                     prints {earned,denominator,residual,regime} — one\n",
    "                                     ranking function over the obligation lattice, so\n",
    "                                     local-ci.sh stops accumulating a second score under\n",
    "                                     the same name. `regime` names when the score left the\n",
    "                                     monotone band (a tombstone changes the denominator),\n",
    "                                     because a bare number cannot say which side it is on.\n",
    "                                     A malformed line REFUSES rather than scoring a partial\n",
    "                                     denominator, which would raise the percentage. So\n",
    "                                     do a repeated id, a weight of 0, an overflow and an\n",
    "                                     empty list (2996-8ddx): exit 2 and no score.\n",
    "           spec-refusal-calibrate --index-dir D --questions F [--k N]\n",
    "                                     ORDER 1820-m2kq. Embed a labelled question set\n",
    "                                     (JSONL {band,corpus,q} or a measure-bands TSV) against\n",
    "                                     the index and print the refusal signals (best, median,\n",
    "                                     margin, lexical overlap) with the floor-only and the\n",
    "                                     current rule's verdicts, one TSV row per question\n",
    "           spec-floor --chunks-json <f> [--query TEXT]\n",
    "                                     ORDER 1820-m2kq: also refuses a flat top-k\n",
    "                                     (TILLANDSIAS_RETRIEVE_MARGIN_FLOOR on best - median) and,\n",
    "                                     with --query, a zero-overlap best chunk\n",
    "                                     (TILLANDSIAS_RETRIEVE_LEXICAL_FLOOR).\n",
    "                                     ORDER 821-73es. Apply the grounded pipeline's retrieval\n",
    "                                     floors (TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR on the best\n",
    "                                     score, TILLANDSIAS_RETRIEVE_MIN_SCORE per chunk) to a\n",
    "                                     spec-retrieve result: the kept array, or a typed\n",
    "                                     out-of-coverage refusal object with the reason ready\n",
    "           spec-envelope --chunks-json <f> [--answer-file F] [--root D]\n",
    "                         [--corpus-commit SHA]\n",
    "                                     build a VERIFIED envelope keeping only the citations the\n",
    "                                     answer actually used. --corpus-commit stamps the frame the\n",
    "                                     INDEX was built at onto every citation (order 801-g9nn)\n",
    "           fragments                 report the append-only plan/index.d/ overlay: which\n",
    "                                     fragments are live, which are malformed, and whether\n",
    "                                     compaction is eligible\n",
    "           compact                   fold every fragment into the base ledger and delete\n",
    "                                     exactly the ones folded (refuses a lossy rewrite)\n",
    "           loop-status [--index plan/loop_status.md]\n",
    "                                     ORDER 582-nqw5. THE loop_status reader: the folded view\n",
    "                                     (base ⊕ loop_status.d/ fragments). The only correct way to\n",
    "                                     read loop_status — a reader that forgets fragments reports\n",
    "                                     a stale status with total confidence.\n",
    "           loop-status-fragments      ORDER 582-nqw5. Report the loop_status.d/ overlay: live\n",
    "                                     fragments, malformed ones, and whether compaction is eligible\n",
    "           loop-status-verify [--ledger P] [--render]\n",
    "                                     ORDER 626-zmhz. The deterministic ACTIVE-RELEASE + count gate:\n",
    "                                     cross-checks the FOLDED loop_status prose (exactly one ACTIVE\n",
    "                                     RELEASE heading, exactly one `— ACTIVE` bullet, and that bullet\n",
    "                                     IS the active release) against the FOLDED ledger's release\n",
    "                                     counts, and fails loud on stale prose. --ledger overrides\n",
    "                                     plan/index.yaml; --render prints the canonical count line.\n",
    "           list-replace <id|order> <field> (<item>... | --items-file <path> | --empty)\n",
    "                        (--reason TEXT | --reason-file <path>) [--ts ISO] [--host H]\n",
    "                                     ORDER 1601-398e. Replace a LIST field (exit_criteria,\n",
    "                                     capability_tags, depends_on, owned_files, related) with\n",
    "                                     the whole new list. The latest replace by (ts, host) is\n",
    "                                     the folded value; the declaration is never edited.\n",
    "           set-field <id|order> <field> <value> [--ts ISO] [--host H] [--agent A] [--reason TEXT]\n",
    "                                     ORDER 636-9m79. Correct a packet field by writing the LWW\n",
    "                                     channel as a NEW fragment. USE THIS instead of hand-authoring:\n",
    "                                     re-declaring a packet under `packets:` is a G-Set no-op that\n",
    "                                     parses, validates and silently does nothing — three hosts hit\n",
    "                                     that on 2026-08-09 and 11 of 21 completions were discarded.\n",
    "                                     Field-generic despite the channel's `status:` name (642-fedr).\n",
    "                                     Resolves against the FOLDED ledger, so unlike append-event it\n",
    "                                     reaches fragment-only packets (600-c266). Refuses an unknown\n",
    "                                     reference; reports a no-op instead of writing one.\n",
    "           loop-status-append [--ts ISO] [--host H] [--suffix S] [--file F]\n",
    "                                     ORDER 582-nqw5. Append ONE `## Cycle …` section (stdin or\n",
    "                                     --file) as a NEW fragment file — concurrent hosts each write\n",
    "                                     their own path, so appending status no longer conflicts.\n",
    "                                     Refuses `## Direction` and every other non-cycle heading.\n",
    "           loop-status-compact        ORDER 582-nqw5. Fold fragments into loop_status and delete\n",
    "                                     exactly the ones folded, gated on: nothing dropped, nothing\n",
    "                                     lost, operator-owned sections byte-identical, fold idempotent\n",
    "           loop-status-fragments      ORDER 582-nqw5. Report the loop_status.d/ overlay: live\n",
    "                                     fragments, malformed ones, and whether compaction is eligible\n",
    "           lua [--class cacheable|observing | --unsandboxed] <script.lua | -e code> [args...]\n",
    "                                     1375-btuf: SANDBOXED by default (observing env + json/yaml/hash/path/time);\n",
    "                                     --unsandboxed is the named raw-VM opt-in (archive-plan-packets.sh only).\n",
    "                                     Run a Lua script or snippet with the embedded, tillandsias-managed\n",
    "                                     Lua 5.4 runtime (eliminates heterogeneous external script dependencies).\n",
    "           predicate <script.lua> [arg] [--class cacheable|observing] [--name fn_name]\n",
    "                                     Default class: cacheable (no shell, no clock); observing is opt-in.\n",
    "                                     ORDER 1252-hsrz. Evaluate a Lua predicate with the capability-bounded\n",
    "                                     predicate runtime (pure shims fs.read/expect.*, shell only in observing class).\n",
    "                                     Enables forge agents to validate uncommitted specs without host recompilation.\n"
);

/// Read a cycle fragment for `loop-status-append`, refusing every input shape
/// that cannot answer promptly (order 1004-8vkv).
///
/// THREE OUTCOMES USED TO BE ONE. `loop-status-append <file>` dropped the
/// positional, fell through to stdin, and then behaved differently depending on
/// what fd 0 happened to be:
///   * an inherited SOCKET (a forge agent's stdin, by construction) — blocked
///     forever. Measured by lenovinha 2026-09-04: 26 MINUTES at 0.0% CPU in
///     unix_stream_data_wait before /proc was consulted. Nothing in the cycle
///     times out on it, and a host stuck there is indistinguishable from a host
///     mid-analysis.
///   * a CLOSED stdin — reported "fragment carries no `## Cycle` section", which
///     is a confident statement about a file the tool never opened, and sends
///     the reader to edit a fragment that was fine.
///
/// SO THE FIX IS NOT "ALSO ACCEPT A PATH". It is that every way of supplying
/// input either produces bytes or says why it cannot, in bounded time.
///
/// WHY A THREAD AND NOT AN fstat ON THE FD TYPE. Refusing by file type
/// (socket/tty/char-device) sounds tighter and is wrong twice: a FIFO is a
/// "pipe" and blocks exactly like a socket when nothing is writing, and a
/// socket that DOES have data is perfectly readable. What actually matters is
/// whether the bytes arrive, so this waits on the read with a deadline instead
/// of predicting from the descriptor's kind. A regular file or a live pipe
/// returns instantly and is unaffected.
///
/// The reader thread is deliberately left blocked when the deadline expires:
/// it holds only stdin, the process exits on the next line, and there is no
/// portable way in std to cancel a blocking read. Detaching it is the honest
/// cost of not taking a libc dependency for one poll(2).
fn read_loop_status_fragment(args: &[String]) -> String {
    use std::io::IsTerminal as _;

    const STDIN_DEADLINE: std::time::Duration = std::time::Duration::from_secs(5);

    let from_file = |f: &str| -> String {
        match std::fs::read_to_string(f) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("error: read {f}: {e}");
                std::process::exit(1);
            }
        }
    };

    if let Some(i) = args.iter().position(|a| a == "--file")
        && let Some(f) = args.get(i + 1)
    {
        return from_file(f);
    }

    // A BARE POSITIONAL IS HONOURED, not dropped. The usage line already
    // advertised `--file`, so the finder was not wrong to expect a path form to
    // exist — they used the one that reads naturally. Refusing would also have
    // satisfied the criterion; honouring it is better, because the invocation
    // that cost 26 minutes now simply works.
    //
    // Only a value that EXISTS as a file is taken, so a future flag's argument
    // is never mistaken for a fragment; anything else falls through to stdin
    // and is reported there.
    let positional = args
        .iter()
        .skip(1)
        .find(|a| !a.starts_with('-') && Path::new(a.as_str()).is_file());
    if let Some(f) = positional {
        return from_file(f);
    }

    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        eprintln!(
            "error: loop-status-append has no input — stdin is a terminal, and this \
             command does not prompt.\n  Supply the fragment one of these ways:\n    \
             tillandsias-plan loop-status-append < fragment.md\n    \
             tillandsias-plan loop-status-append --file fragment.md\n    \
             tillandsias-plan loop-status-append fragment.md"
        );
        std::process::exit(2);
    }

    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("loop-status-stdin".into())
        .spawn(move || {
            let mut raw = String::new();
            let r = std::io::Read::read_to_string(&mut std::io::stdin(), &mut raw);
            let _ = tx.send(r.map(|_| raw));
        })
        .expect("spawn the stdin reader");

    match rx.recv_timeout(STDIN_DEADLINE) {
        Ok(Ok(raw)) => raw,
        Ok(Err(e)) => {
            eprintln!("error: read stdin: {e}");
            std::process::exit(1);
        }
        Err(_) => {
            eprintln!(
                "error: loop-status-append read nothing from stdin within {}s and refused to \
                 keep waiting.\n  fd 0 is open but no one is writing to it — an inherited \
                 socket or an idle pipe.\n  This is the 26-minute silent hang of order \
                 1004-8vkv, stopped early on purpose.\n  Supply the fragment explicitly \
                 instead:\n    tillandsias-plan loop-status-append --file fragment.md\n    \
                 tillandsias-plan loop-status-append < fragment.md",
                STDIN_DEADLINE.as_secs()
            );
            std::process::exit(2);
        }
    }
}

fn usage() -> ! {
    eprintln!("{USAGE}");
    std::process::exit(2);
}

/// ORDER 569. An unrecognised subcommand is its OWN named failure, distinct from
/// the missing-operand `usage()` above.
///
/// Both used to funnel into `usage()`, which made "this binary cannot do that"
/// indistinguishable from "you forgot an argument" — and the pre-394b binary
/// order 531 shipped was worse still: it printed usage on STDOUT and exited 0,
/// so the MCP wrapper could not tell incapability from success without sniffing
/// the shape of the output. Naming the condition, listing what this artifact CAN
/// do, and exiting non-zero is what lets the wrapper (and a human reading a
/// terminal) say "wrong binary" instead of "wrong question".
///
/// If this is deleted, an agent whose forge carries a stale expert gets a usage
/// dump where it asked for an answer, and the capability probe in
/// images/default/lib-expert-capability.sh loses its negative control.
fn unknown_subcommand(name: &str) -> ! {
    // ORDER 2870-5zz8: `--help`, `-h` and `help` are asking, not mistyping. A
    // local-model agent in a forge ran `tillandsias-plan --help`, got "unknown
    // subcommand '--help'" with rc 2 and spent turns working out the tool.
    // Answer on stdout with rc 0; every other unknown name keeps the named
    // failure below.
    if matches!(name, "--help" | "-h" | "help") {
        println!("{USAGE}");
        println!("this binary can do: {}", capability_tokens().join(", "));
        println!("run a Lua script: tillandsias-plan script run <scripts/lua/x.lua> [-- args]");
        std::process::exit(0);
    }
    eprintln!(
        "error: unknown subcommand '{name}' — this tillandsias-plan was built from sources \
         that do not provide it."
    );
    eprintln!("  this binary can do: {}", capability_tokens().join(", "));
    eprintln!(
        "  if you expected '{name}' to exist, the ARTIFACT is stale relative to the checkout: \
         rebuild it (cargo build --release -p tillandsias-plan) or relaunch the forge."
    );
    eprintln!("{USAGE}");
    std::process::exit(2);
}

/// ORDER 523 (R2). Emit an envelope only after it verifies against the root its
/// own citations are relative to — and downgrade to `unsupported` naming the
/// violations when it does not.
///
/// `answer::verify` existed and was exercised only by `verify-answer` and the
/// litmus, i.e. by whoever chose to run it. Nothing on the RUNTIME path called
/// it, so an envelope could be emitted with `confidence: exact` carrying a
/// citation that `verify-answer` would refuse against the same checkout —
/// reachable in practice because the MCP wrapper probes several candidate index
/// locations and caches the first non-empty one, so the root the paths were built
/// against need not be the root a reader resolves them from.
///
/// Running the verifier at the exit point makes it unavoidable: the emitter and
/// the checker can no longer disagree about the same envelope, because the
/// emitter IS a checker.
///
/// Exits 0 in every case, including a downgrade: `unsupported` is a well-formed
/// answer, and the forge-plan MCP wrapper runs under `set -e` where a non-zero
/// status kills the server mid-request. The envelope is the signal.
///
/// ORDER 796-4ydb — the envelope is also STAMPED with whatever the fold could
/// not read. `skipped` is those corpus files: empty for the
/// methodology and spec corpora, which are loaded before and independently of
/// the ledger, and `ledger.skipped_fragments()` for the plan corpus. Every call
/// site states it explicitly so a new one has to decide rather than inherit
/// silence, which is the exact failure this order exists to fix.
/// `coord …` (order 1826-gi8e): the fleet coordinator client. Every line it
/// prints carries `source`, so a reader can always tell a coordinator answer
/// from a git-ledger one. An unreachable coordinator is not an error: `next`
/// answers from the ledger, and the other verbs say why they could not ask.
fn cmd_coord(args: &[String], index: &Path, ledger: &Ledger) {
    use serde_json::{Value, json};
    use tillandsias_plan::coordinator_client as cc;

    // The forge-plan MCP tool hands its arguments object over verbatim, so
    // the shell side needs no jq: the closed schema is checked here, and a
    // violation exits 2 with the reason, which the wrapper maps to -32602.
    if args.get(1).map(String::as_str) == Some("--mcp-args") {
        match coord_argv_from_mcp(args.get(2).map(String::as_str).unwrap_or("")) {
            Ok(argv) => return cmd_coord(&argv, index, ledger),
            Err(why) => {
                eprintln!("invalid coord arguments: {why}");
                std::process::exit(2);
            }
        }
    }
    let root = root_for(index);
    let mut ns: Option<String> = None;
    let mut since: Option<u64> = None;
    let mut ttl: Option<u64> = None;
    let mut once = false;
    let mut pos: Vec<String> = Vec::new();
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--ns" => {
                i += 1;
                ns = args.get(i).cloned();
            }
            "--since" | "--ttl" => {
                let flag = args[i].clone();
                i += 1;
                let Some(n) = args.get(i).and_then(|v| v.parse::<u64>().ok()) else {
                    eprintln!("error: {flag} takes a non-negative integer");
                    std::process::exit(2);
                };
                if flag == "--since" {
                    since = Some(n)
                } else {
                    ttl = Some(n)
                }
            }
            "--once" => once = true,
            other if other.starts_with("--") => {
                eprintln!(
                    "error: unknown option {other:?} for `coord` (known: --ns, --since, --ttl, --once)"
                );
                std::process::exit(2);
            }
            other => pos.push(other.to_string()),
        }
        i += 1;
    }
    let git = |a: &[&str]| {
        std::process::Command::new("git")
            .arg("-C")
            .arg(&root)
            .args(a)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let ns = ns.unwrap_or_else(|| {
        let dir = root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        cc::namespace_for(
            git(&["config", "--get", "remote.origin.url"]).as_deref(),
            &dir,
        )
    });
    let mut client = cc::Config::from_env()
        .map(|c| cc::Client::new(cc::HttpTransport::new(c), cc::DEFAULT_BUDGET_PER_MIN));
    let mut ask = |op: Value| match client.as_mut() {
        Some(c) => c.op(op),
        None => Err(cc::Offline::Unconfigured),
    };
    let print = |v: Value| println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
    let need = |n: usize, usage: &str| {
        if pos.len() < n {
            eprintln!("usage: tillandsias-plan coord {usage}");
            std::process::exit(2);
        }
    };

    let sub = args.get(1).map(String::as_str).unwrap_or("");
    let op = match sub {
        "join" => cc::ops::join(&ns),
        "claims" => cc::ops::claims(&ns),
        "send" => {
            need(1, "send <body> [--ttl S] [--ns NS]");
            cc::ops::send(&ns, &pos[0], ttl)
        }
        "recv" => cc::ops::recv(&ns, since.unwrap_or(0)),
        "overview" => match pos.first().map(String::as_str) {
            Some("get") => cc::ops::overview_get(&ns, git(&["rev-parse", "HEAD"]).as_deref()),
            Some("put") => {
                need(2, "overview put <json-file> [--ns NS]");
                let text = std::fs::read_to_string(&pos[1]).unwrap_or_else(|e| {
                    eprintln!("error: read {}: {e}", pos[1]);
                    std::process::exit(2);
                });
                let overview: Value = serde_json::from_str(&text).unwrap_or_else(|e| {
                    eprintln!("error: {} is not JSON: {e}", pos[1]);
                    std::process::exit(2);
                });
                cc::ops::overview_put(&ns, overview, git(&["rev-parse", "HEAD"]).as_deref())
            }
            _ => {
                eprintln!("usage: tillandsias-plan coord overview get|put <json-file>");
                std::process::exit(2);
            }
        },
        "claim-overlay" => {
            need(1, "claim-overlay <order> [--ttl S] [--ns NS]");
            cc::ops::claim(&ns, &pos[0], ttl)
        }
        "release" => {
            need(2, "release <order> <token> [--ns NS]");
            cc::ops::release(&ns, &pos[0], &pos[1])
        }
        "next" => {
            // The overlay only hides rows other hosts hold right now; the
            // ledger fold is the answer either way.
            let (overlaid, source, reason) = match ask(cc::ops::claims(&ns)) {
                Ok(r) => (cc::orders_in_claims(&r), "coordinator+git-ledger", None),
                Err(e) => (Default::default(), "git-ledger", Some(e.reason())),
            };
            let held = tillandsias_plan::sibling_claims::held_on_siblings(
                ledger,
                index,
                &root,
                &sibling_refs()
                    .iter()
                    .map(String::as_str)
                    .collect::<Vec<_>>(),
            );
            let mut hidden = overlaid.clone();
            hidden.extend(held.keys().cloned());
            let envelope = answer::answer_next_excluding(
                ledger,
                pos.first().map(String::as_str),
                None,
                None,
                &citation_path(index, &root),
                &hidden,
            );
            let verified = stamp_frame(self_verified(envelope, &root), &root)
                .with_skipped_sources(
                    ledger
                        .skipped_fragments()
                        .iter()
                        .map(|p| citation_path(p, &root))
                        .collect(),
                )
                .with_stale_ledger(answer::stale_ledger(&root, &trunk_ref()));
            let mut v = serde_json::to_value(&verified).unwrap_or(Value::Null);
            v["source"] = json!(source);
            v["overlaid"] = json!(overlaid);
            if !held.is_empty() {
                v["held_on_siblings"] = json!(held);
            }
            if let Some(r) = reason {
                v["coordinator"] = json!(r)
            }
            print(v);
            return;
        }
        "heartbeat" => {
            // One tick per call with --once; otherwise run until killed, and
            // stand down entirely while the lane marker is held.
            let marker = cc::lane_marker_dir(&root);
            let mut hb = cc::Heartbeat::default();
            loop {
                let held = cc::lane_marker_held(&marker, std::time::SystemTime::now());
                let started = std::time::Instant::now();
                let tick = if held {
                    json!({ "source": "local", "tick": "skipped", "reason": "lane-marker-held" })
                } else {
                    match ask(cc::ops::bump(&ns, git(&["rev-parse", "HEAD"]).as_deref())) {
                        Ok(r) => {
                            json!({ "source": "coordinator", "tick": "sent", "freshness": r["freshness"] })
                        }
                        Err(e) => {
                            json!({ "source": "local", "tick": "failed", "reason": e.reason() })
                        }
                    }
                };
                let next = hb.next(started.elapsed(), cc::host_busy(), held);
                let mut tick = tick;
                tick["next_s"] = json!(next.map(|d| d.as_secs()));
                print(tick);
                if once {
                    return;
                }
                std::thread::sleep(next.unwrap_or(cc::HEARTBEAT_MAX));
            }
        }
        _ => {
            eprintln!(
                "usage: tillandsias-plan coord <join|send|recv|overview get|overview put|claim-overlay|release|claims|next|heartbeat> [--ns NS]\n\
                 configure with TILLANDSIAS_COORD_URL and an Access service token in TILLANDSIAS_COORD_CLIENT_ID / TILLANDSIAS_COORD_CLIENT_SECRET"
            );
            std::process::exit(2);
        }
    };
    match ask(op) {
        Ok(r) => print(json!({ "source": "coordinator", "ns": ns, "result": r })),
        Err(e) => {
            print(json!({ "source": "unavailable", "ns": ns, "reason": e.reason() }));
            std::process::exit(3);
        }
    }
}

/// The forge-plan `coord` tool's closed schema, mapped onto `coord` argv.
/// Heartbeat is not offered (an MCP call is one request, never a loop), and
/// `overview put` is not offered (it reads a file the caller names).
fn coord_argv_from_mcp(raw: &str) -> Result<Vec<String>, String> {
    use serde_json::Value;
    let v: Value = serde_json::from_str(raw).map_err(|e| format!("not a JSON object: {e}"))?;
    let obj = v.as_object().ok_or("not a JSON object")?;
    const KEYS: &[&str] = &[
        "action",
        "ns",
        "body",
        "order",
        "token",
        "since",
        "ttl_s",
        "pickup_role",
    ];
    if let Some(k) = obj.keys().find(|k| !KEYS.contains(&k.as_str())) {
        return Err(format!("unknown field {k:?} (known: {})", KEYS.join(", ")));
    }
    let s = |k: &str| -> Result<Option<String>, String> {
        match obj.get(k) {
            None => Ok(None),
            Some(Value::String(s)) if !s.is_empty() => Ok(Some(s.clone())),
            Some(_) => Err(format!("{k} must be a non-empty string")),
        }
    };
    let n = |k: &str| -> Result<Option<u64>, String> {
        match obj.get(k) {
            None => Ok(None),
            Some(v) => v
                .as_u64()
                .map(Some)
                .ok_or(format!("{k} must be a non-negative integer")),
        }
    };
    let req = |k: &str, action: &str| s(k)?.ok_or(format!("{action} needs {k}"));
    let action = s("action")?.ok_or("action is required")?;
    let mut argv = vec!["coord".to_string()];
    match action.as_str() {
        "join" | "claims" | "recv" => argv.push(action.clone()),
        "overview_get" => argv.extend(["overview".into(), "get".into()]),
        "send" => argv.extend(["send".into(), req("body", "send")?]),
        "claim_overlay" => argv.extend(["claim-overlay".into(), req("order", "claim_overlay")?]),
        "release" => argv.extend([
            "release".into(),
            req("order", "release")?,
            req("token", "release")?,
        ]),
        "next" => {
            argv.push("next".into());
            argv.extend(s("pickup_role")?);
        }
        other => {
            return Err(format!(
                "unknown action {other:?} (known: join, send, recv, overview_get, claim_overlay, release, claims, next)"
            ));
        }
    }
    if let Some(ns) = s("ns")? {
        argv.extend(["--ns".into(), ns]);
    }
    if let Some(x) = n("since")? {
        argv.extend(["--since".into(), x.to_string()]);
    }
    if let Some(x) = n("ttl_s")? {
        argv.extend(["--ttl".into(), x.to_string()]);
    }
    Ok(argv)
}

/// ORDER 1947-pnst — the trunk a served ledger is compared with.
/// `TILLANDSIAS_PLAN_TRUNK_REF` overrides it (another project's trunk, or a
/// fixture's).
fn trunk_ref() -> String {
    std::env::var("TILLANDSIAS_PLAN_TRUNK_REF")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| answer::DEFAULT_TRUNK_REF.to_string())
}

/// ORDER 1947-pnst — the sibling platform refs whose claims `next` respects.
/// `TILLANDSIAS_PLAN_SIBLING_REFS` (space-separated) overrides them.
fn sibling_refs() -> Vec<String> {
    match std::env::var("TILLANDSIAS_PLAN_SIBLING_REFS") {
        Ok(v) if !v.trim().is_empty() => v.split_whitespace().map(str::to_string).collect(),
        _ => tillandsias_plan::sibling_claims::DEFAULT_SIBLING_REFS
            .iter()
            .map(|r| r.to_string())
            .collect(),
    }
}

/// ORDER 920-pxg6 / 1823-4kwh: `pipeline` and `ask`, the grounded pipeline's
/// CLI front-end. ORDER 2763-q2jq: dispatched BEFORE the ledger load, like
/// `experts-retrieve` and `expert-serve`: it answers from the spec index, not
/// the plan ledger, so it must work in a project with no plan/ (every
/// non-Tillandsias forge project). It used to exit 1 there with
/// "error: read plan/index.yaml", and forge-plan.sh's spec_answer blamed the
/// experts state for it.
fn cmd_ask(args: &[String], index: &Path) {
    // ORDER 920-pxg6. The grounded pipeline's CLI front-end — the
    // SAME `run_grounded` expert-serve calls (one pipeline, two
    // front-ends). Emits the ratified envelope: cited, or the typed
    // refusal. The pre-920-pxg6 skeleton — no retrieval, hardcoded
    // validated:true/confidence:0.5/citations:[], and a
    // Freshness::for_corpus stamp that presented this process's HEAD
    // as the frame of an index it never read — is deleted; freshness
    // now comes from the resolved index entry itself (801-g9nn).
    // --domain <name> filters retrieval to one corpus domain.
    // ORDER 1823-4kwh: `ask` is the same arm under the name the shell
    // front-ends call, plus --root (their checkout) and `--` (a
    // question that starts with a dash stays a question).
    let mut domain: Option<String> = None;
    let mut root_override: Option<PathBuf> = None;
    let mut query_parts = Vec::new();
    let mut i = 1;
    while i < args.len() {
        if args[i] == "--" {
            query_parts.extend(args[i + 1..].iter().cloned());
            break;
        } else if args[i] == "--domain" && i + 1 < args.len() {
            domain = Some(args[i + 1].clone());
            i += 2;
        } else if args[i] == "--root" && i + 1 < args.len() {
            root_override = Some(PathBuf::from(&args[i + 1]));
            i += 2;
        } else {
            query_parts.push(args[i].clone());
            i += 1;
        }
    }
    let query = query_parts.join(" ");
    if query.trim().is_empty() {
        usage();
    }
    let root = match root_override {
        Some(r) => r.canonicalize().unwrap_or(r),
        None => root_for(index),
    };
    // EXIT 0 EVEN WHEN UNSUPPORTED, like `answer`: the MCP wrapper
    // runs under `set -e` and the envelope IS the signal. Only the
    // runtime substrate failing to come up is a hard error.
    let unknown_freshness =
        || tillandsias_plan::answer::Freshness::new("unknown".to_string(), "unknown".to_string());
    // ORDER 2812-hm9s: spec_answer's `ask` answers the typed not-ready while
    // the spec index is still being built.
    if let Some(progress) = tillandsias_plan::spec_index::not_ready_for(
        tillandsias_plan::spec_index::resolve_dir().as_deref(),
    ) {
        println!(
            "{}",
            tillandsias_plan::spec_index::not_ready_json(&progress, &query)
        );
        return;
    }
    let envelope = match tillandsias_plan::spec_index::SpecIndexEntry::load() {
        Err(e) => tillandsias_plan::answer::Envelope::unsupported(e, unknown_freshness()),
        Ok(entry) => match tillandsias_plan::lua_runtime::create_shared_runtime(&root) {
            Err(e) => tillandsias_plan::answer::Envelope::unsupported(
                format!("the Lua tier/trim/collect scripts failed to load: {e}"),
                unknown_freshness(),
            ),
            Ok(shared_rt) => {
                let rt_handle = tokio::runtime::Runtime::new().unwrap_or_else(|e| {
                    eprintln!("error: tokio runtime init failed: {e}");
                    std::process::exit(1);
                });
                let mut cfg = tillandsias_plan::pipeline::GroundedConfig::from_env(root.clone());
                cfg.inference.domain = domain;
                rt_handle.block_on(tillandsias_plan::pipeline::run_grounded(
                    &shared_rt, &entry, &cfg, &query,
                ))
            }
        },
    };
    // Envelope-level frame stamps (default citation commit = the
    // entry frame) were already applied inside run_grounded, BEFORE
    // this emit path's HEAD default — spec-envelope's 801-g9nn rule.
    emit_verified_envelope(envelope, &root, &[]);
}

fn emit_verified_envelope(envelope: answer::Envelope, root: &Path, skipped: &[PathBuf]) {
    // Stamped AFTER self-verification: `self_verified` may replace the envelope
    // with a fresh refusal, and the corpus was still partial either way.
    let verified = stamp_frame(self_verified(envelope, root), root)
        .with_skipped_sources(skipped.iter().map(|p| citation_path(p, root)).collect());
    match serde_json::to_string_pretty(&verified) {
        Ok(json) => println!("{json}"),
        Err(e) => {
            eprintln!("error: serialize envelope: {e}");
            std::process::exit(1);
        }
    }
}

/// The environment variable a caller uses to tell the expert where it stands.
///
/// AN EXPERT CANNOT SEE ITS CALLER. The MCP server answers out of the checkout
/// it was launched in; the asking agent may be in a linked worktree several
/// commits away, or in a forge whose repo was seeded at a different sha. There
/// is no ambient way to learn the reader's HEAD, so the reader supplies it — and
/// when it does not, the field is OMITTED rather than defaulted, because a
/// `caller_relation: same` invented from the emitter's own self-consistency is
/// the precise false assurance order 801-g9nn exists to remove.
const CALLER_HEAD_ENV: &str = "TILLANDSIAS_CALLER_HEAD";

/// ORDER 801-g9nn — stamp the answer's FRAME onto the envelope on its way out.
///
/// Two stamps, and they answer different questions:
///
/// * every citation gets the commit its span was read at, defaulting to the
///   checkout HEAD already in `freshness.source_commit` — correct for the
///   deterministic layer, which reads the corpus out of the working tree at
///   query time. A retrieved answer served from an index built elsewhere sets
///   its own per-citation commit first and this leaves it alone.
/// * `caller_relation` is stamped ONLY when the reader identified itself. See
///   [`CALLER_HEAD_ENV`].
///
/// A refusal is stamped too. `unsupported` carries no citations, but it does
/// carry a freshness block, and "which frame refused you" is worth as much as
/// "which frame answered you" when two harnesses disagree about whether a packet
/// exists.
fn stamp_frame(envelope: answer::Envelope, root: &Path) -> answer::Envelope {
    let commit = envelope.freshness().source_commit().to_string();
    // 2870-3339: every emitted answer states its age against this HEAD.
    let envelope = envelope
        .with_default_citation_commit(&commit)
        .with_age_against(root);
    let Ok(caller_head) = std::env::var(CALLER_HEAD_ENV) else {
        return envelope;
    };
    let caller_head = caller_head.trim();
    if !tillandsias_plan::gitref::looks_like_sha(caller_head) {
        // A malformed hint is dropped in silence rather than stamped: an
        // envelope that reported `caller_head: HEAD` would look answered and be
        // unusable, which is worse than an absent field.
        return envelope;
    }
    let view = tillandsias_plan::gitref::GitView::new(root);
    envelope.with_caller_relation(answer::CallerRelation::ancestry_only(
        &view,
        caller_head,
        &commit,
    ))
}

/// The pure half of [`emit_verified_envelope`], split out so the downgrade is
/// unit-testable without capturing stdout. Returns the envelope unchanged when it
/// verifies, and a self-refusal naming every violation when it does not.
fn self_verified(envelope: answer::Envelope, root: &Path) -> answer::Envelope {
    let envelope = if envelope.confidence() != answer::Confidence::Unsupported {
        envelope.with_citation_root(root)
    } else {
        envelope
    };
    let violations = answer::verify(&envelope, root);
    if violations.is_empty() {
        return envelope;
    }
    answer::Envelope::unsupported(
        format!(
            "this answer FAILED its own citation check against {} and was withheld \
             ({} violation(s)): {}",
            root.display(),
            violations.len(),
            violations.join("; ")
        ),
        envelope.freshness().clone(),
    )
}

/// The repo-relative path the citations carry. A citation must name a path a
/// READER can open from the checkout root, so an absolute or `../`-laden
/// `--index` is reduced to its `plan/index.yaml`-shaped tail.
///
/// The tail is only ever used as a LABEL: `verify-answer` re-resolves it
/// against the root and re-reads the span, so a wrong label is caught there
/// rather than being trusted — and since order 523 the emitter runs that same
/// check itself before printing, so a wrong label is caught at emission too.
fn citation_path(index: &Path, root: &Path) -> String {
    if let Ok(rel) = index.strip_prefix(root) {
        return rel.to_string_lossy().replace('\\', "/");
    }
    let comps: Vec<String> = index
        .components()
        .map(|c| c.as_os_str().to_string_lossy().to_string())
        .collect();
    match comps.iter().rposition(|c| c == "plan") {
        Some(i) => comps[i..].join("/"),
        None => index.to_string_lossy().replace('\\', "/"),
    }
}

/// The checkout the citation paths are resolved against: the parent of the
/// index's `plan/` directory, falling back to the process cwd.
fn root_for(index: &Path) -> PathBuf {
    let candidate = index
        .parent()
        .and_then(Path::parent)
        .filter(|p| !p.as_os_str().is_empty())
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    candidate.canonicalize().unwrap_or(candidate)
}

/// Print one line, exiting cleanly if the reader has gone away.
///
/// WHY THIS IS NOT `println!`. Rust's `println!` PANICS on a write error, so
/// piping any list-producing command into `head` — which every agent and every
/// shell wrapper does constantly — closes the pipe and makes this binary abort
/// with exit 101 and a backtrace note on stderr:
///
///     thread 'main' panicked at library/std/src/io/stdio.rs
///     failed printing to stdout: Broken pipe (os error 32)
///
/// That is a correctness problem, not an aesthetic one. `forge-plan.sh` runs
/// under `set -euo pipefail`, and order 456 already recorded a case where a
/// non-zero exit from this binary killed the MCP server mid-session. A tool
/// whose output is routinely piped must treat a closed reader the way every
/// other unix tool does: stop writing and exit successfully.
///
/// Resetting SIGPIPE to SIG_DFL is the conventional fix, but it needs `libc`,
/// and this crate carries exactly three dependencies on purpose. Handling the
/// error costs nothing and keeps that promise.
fn emit(text: &str) {
    use std::io::Write;
    let mut out = std::io::stdout().lock();
    if let Err(e) = writeln!(out, "{text}") {
        if e.kind() == std::io::ErrorKind::BrokenPipe {
            // The reader closed early (`| head`). Nothing is wrong.
            std::process::exit(0);
        }
        eprintln!("error: write to stdout: {e}");
        std::process::exit(1);
    }
}

/// How far a hand-supplied `--ts` may sit from the host clock, in seconds.
/// Fifteen minutes: generous enough for a slow cycle that read the clock at its
/// start and writes at its end, tight enough to catch a fabricated hour.
const TS_SKEW_LIMIT_SECS: i64 = 900;

/// ORDER 796-4ydb — `check --strict-fragments` refused because the fold could
/// not read part of the corpus.
///
/// DISTINCT FROM 1 ON PURPOSE. Exit 1 means the ledger is UNSOUND — something
/// it says is wrong. This means the ledger is INCOMPLETE — something it should
/// say is missing, and what is there may be fine. A caller that cannot tell
/// them apart either escalates a typo to a corruption or, far worse, reads a
/// partial-corpus refusal as a clean tree. The pre-push plan-only lane told
/// them apart by grepping stderr prose until this existed.
const EXIT_FOLD_INCOMPLETE: i32 = 3;

fn now_epoch() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// The host string stamped on a ledger write when `--host` was not passed.
///
/// It used to fall back to the literal `"host"`, then to `"unknown"` — and
/// append-event, worse, hardcoded `"linux"`, a wrong FACT on two of the four
/// host kinds, written by the windows .exe into durable events (order
/// 772-4se9, plan/issues/plan-append-event-defaults-fabricate-host-linux-
/// 2026-08-16.md). But the platform is not an absence: the binary knows it at
/// compile time. `std::env::consts::OS` says exactly `linux`/`macos`/`windows`
/// on the three host platforms, which is the ledger's own vocabulary
/// (`--host <linux|macos|windows|...>`), so the default is now that compiled
/// fact. Callers wanting the richer identity (`linux_immutable`, a forge
/// label) still pass `--host`.
///
/// TILLANDSIAS_HOST_KIND is consulted first for compatibility — it answers a
/// DIFFERENT question (forge-vs-host, not which machine wrote this), but when
/// it is set to `forge` it is the more specific truth.
/// ORDER 1163-3krg — the pure half of next-order's "filed since" report.
///
/// Free functions rather than closures inside the subcommand arm, because the
/// row asks for `cargo test -p tillandsias-plan next_order_reports_rows_filed_since`
/// and a closure buried in a match arm cannot be tested at all. The arm reads
/// the ledger and prints; these decide.
fn order_prefix_of_value(p: &serde_yaml::Value) -> Option<u64> {
    let t = p.get("order")?.as_str()?;
    let digits: String = t.chars().take_while(char::is_ascii_digit).collect();
    digits.parse::<u64>().ok()
}

/// Did `who` file this packet? Matched on the `filed` event's `host`, or on a
/// SEGMENT of its agent_id (`<platform>-<workstation>-<backend>-<ts>`).
///
/// SEGMENT-EXACT, never substring: `me` is a workstation name and a substring
/// match would make "yoga" match a host called "yogab", and — worse in the
/// other direction — a platform word like "linux" match every linux host's
/// rows. The caller passes a workstation for that reason.
fn packet_filed_by(p: &serde_yaml::Value, who: &str) -> bool {
    let Some(evs) = p.get("events").and_then(|e| e.as_sequence()) else {
        return false;
    };
    evs.iter().any(|e| {
        if e.get("type").and_then(|t| t.as_str()) != Some("filed") {
            return false;
        }
        let host_matches = e.get("host").and_then(|h| h.as_str()) == Some(who);
        let agent_matches = e
            .get("agent_id")
            .and_then(|a| a.as_str())
            .map(|a| a.split('-').any(|seg| seg == who))
            .unwrap_or(false);
        host_matches || agent_matches
    })
}

/// Every packet whose order prefix is strictly above `base`, oldest first, as
/// (prefix, order token, first non-empty title line truncated for one screen).
fn rows_filed_since(packets: &[serde_yaml::Value], base: u64) -> Vec<(u64, String, String)> {
    let mut out: Vec<(u64, String, String)> = packets
        .iter()
        .filter_map(|p| {
            let n = order_prefix_of_value(p)?;
            if n <= base {
                return None;
            }
            let token = p
                .get("order")
                .and_then(|o| o.as_str())
                .unwrap_or_default()
                .to_string();
            let title = p
                .get("title")
                .and_then(|t| t.as_str())
                .unwrap_or("")
                .lines()
                .find(|l| !l.trim().is_empty())
                .unwrap_or("")
                .trim()
                .chars()
                .take(100)
                .collect::<String>();
            Some((n, token, title))
        })
        .collect();
    out.sort_by_key(|(n, _, _)| *n);
    out
}

/// ORDER 1184-tj2q — is this packet field a SEQUENCE?
///
/// A free function rather than an inline expression so the refusal it gates can
/// be tested: `cargo test -p tillandsias-plan set_field_refuses_a_list_valued_field`.
fn field_is_list(packet: &serde_yaml::Value, field: &str) -> bool {
    packet
        .get(field)
        .and_then(serde_yaml::Value::as_sequence)
        .is_some()
}

/// ORDER 1367-2sbc — the story a live claim was made under, read from the
/// winning status entry's own span (`story:` beside its `host:`). Read lazily on
/// the claim path rather than carried through the fold and its cache.
fn claim_story_of(
    ledger: &tillandsias_plan::Ledger,
    frag_dir: &std::path::Path,
    pid: &str,
) -> Option<String> {
    let src = ledger.field_source_of(pid, "status")?;
    let text = std::fs::read_to_string(frag_dir.join(&src.fragment_name)).ok()?;
    text.lines()
        .skip(src.line_start.saturating_sub(1))
        .take(src.line_end + 1 - src.line_start)
        .find_map(|l| {
            l.trim()
                .strip_prefix("story:")
                .map(|v| v.trim().to_string())
        })
        .filter(|v| !v.is_empty())
}

/// ORDER 2806-gfdp — the hosts that would exceed `cap` once the `added` rows
/// (pid, order, host) are counted with what each host already `held` (loose,
/// in_progress orders). Each refusal is (host, total, every order it would hold).
fn wip_over_limit(
    held: &std::collections::BTreeMap<String, Vec<String>>,
    added: &[(String, String, String)],
    cap: usize,
) -> Vec<(String, usize, Vec<String>)> {
    let mut by_host: std::collections::BTreeMap<&str, Vec<String>> =
        std::collections::BTreeMap::new();
    for (_, order, host) in added {
        by_host
            .entry(host.as_str())
            .or_default()
            .push(order.clone());
    }
    let mut out = Vec::new();
    for (host, new) in by_host {
        let mut all = held.get(host).cloned().unwrap_or_default();
        all.extend(new);
        if all.len() > cap {
            out.push((host.to_string(), all.len(), all));
        }
    }
    out
}

/// ORDER 1367-2sbc — the WIP limit lives in ONE place, the methodology rule
/// (`packet_discipline.wip_limit`). Returned with where it came from, so a
/// refusal on a scratch ledger that has no methodology says it used the default.
fn wip_limit_of(index: &std::path::Path) -> (usize, String) {
    // 1906-8vxe: kept equal to methodology packet_discipline.wip_limit.
    const DEFAULT: usize = 5;
    let rule = index
        .parent()
        .and_then(|plan| plan.parent())
        .map(|root| root.join("methodology/distributed-work.yaml"));
    let read = rule.as_ref().and_then(|p| {
        let doc: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(p).ok()?).ok()?;
        doc.get("distributed_work")
            .unwrap_or(&doc)
            .get("packet_discipline")?
            .get("wip_limit")?
            .as_u64()
    });
    match read {
        Some(n) => (
            n as usize,
            "methodology/distributed-work.yaml packet_discipline.wip_limit".into(),
        ),
        None => (
            DEFAULT,
            "the built-in default; no packet_discipline.wip_limit was readable".into(),
        ),
    }
}

/// ORDER 1588-27v3 — the hosts a claim may name, from the methodology list
/// `packet_discipline.fleet_hosts`. The WIP cap counts claims per host STRING,
/// so a string that is no fleet host holds nothing and always passes it.
enum FleetHosts {
    /// No methodology file beside the ledger: a scratch ledger, not checked.
    NoMethodology,
    /// The file is there but the list is absent or not a list of labels.
    Unreadable,
    Listed(Vec<String>),
}

fn fleet_hosts_of(index: &std::path::Path) -> FleetHosts {
    let Some(rule) = index
        .parent()
        .and_then(|plan| plan.parent())
        .map(|root| root.join("methodology/distributed-work.yaml"))
        .filter(|p| p.is_file())
    else {
        return FleetHosts::NoMethodology;
    };
    let listed = std::fs::read_to_string(&rule)
        .ok()
        .and_then(|s| serde_yaml::from_str::<serde_yaml::Value>(&s).ok())
        .and_then(|doc| {
            let list = doc
                .get("distributed_work")
                .unwrap_or(&doc)
                .get("packet_discipline")?
                .get("fleet_hosts")?
                .as_sequence()?
                .iter()
                .map(|h| h.as_str().map(str::to_string))
                .collect::<Option<Vec<String>>>()?;
            (!list.is_empty()).then_some(list)
        });
    match listed {
        Some(list) => FleetHosts::Listed(list),
        None => FleetHosts::Unreadable,
    }
}

fn resolve_writer_host() -> String {
    writer_host_from(std::env::var("TILLANDSIAS_HOST_KIND").ok())
}

/// ORDER 874-idnt — the `host:` label alphabet, enforced at write time.
///
/// The ledger's `host:` field had come to mix THREE vocabularies — node names
/// (`yoga`), host kinds (`linux_mutable`), and git-author display names
/// (`Laptopirria`) — and 864-m2vc's claim-TTL attribution compares these by
/// EXACT EQUALITY, so the mixing silently defeats it. Full unification onto
/// one vocabulary is a fleet decision this function does not make; what it
/// refuses is the class that can never be right: anything outside
/// `^[a-z0-9_-]+$`. That blocks display names, uppercase, spaces, and unicode
/// — every observed pollutant — while accepting both surviving vocabularies
/// until the unification lands.
fn host_label_is_acceptable(host: &str) -> bool {
    !host.is_empty()
        && host
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

/// An explicitly flagged `--host` is stated intent, so a malformed one is
/// REFUSED rather than silently replaced the way the env fallback path
/// corrects itself — the caller asked for a specific label and must learn it
/// was wrong, not have a different label recorded under them (874-idnt).
fn require_acceptable_host(host: String) -> String {
    if host_label_is_acceptable(&host) {
        return host;
    }
    eprintln!(
        "error: --host {host:?} is not a valid ledger host label — [a-z0-9_-]+ only \
         (874-idnt). Use the node name (e.g. macuahuitl) or a documented host kind \
         (e.g. linux_mutable); git-author display names are exactly the pollution \
         this refuses (872-k4pv)."
    );
    std::process::exit(2);
}

/// Pure core of [`resolve_writer_host`], unit-testable without env races.
fn writer_host_from(kind: Option<String>) -> String {
    if let Some(kind) = kind
        && !kind.is_empty()
    {
        if host_label_is_acceptable(&kind) {
            return kind;
        }
        // A malformed TILLANDSIAS_HOST_KIND (an author name, mixed case) must
        // not become durable ledger data; the OS constant is always canonical.
        eprintln!(
            "warning: TILLANDSIAS_HOST_KIND {kind:?} is not a valid host label \
             ([a-z0-9_-]+ only, 874-idnt) — falling back to the platform constant"
        );
    }
    std::env::consts::OS.to_string()
}

/// The agent_id for a ledger event when `--agent` was not passed.
///
/// Precedence mirrors scripts/agent-identity.sh (order 756-hn3a): an explicit
/// `--agent` wins, then launch-provided TILLANDSIAS_AGENT_ID, and when both
/// are absent the write is REFUSED. The literal string `unknown` is not an
/// identity — it is the hand-composed improvisation 756-hn3a removed from
/// claim recipes — so it counts as absent from either source (order 772-4se9).
fn resolve_writer_agent(flag: Option<String>) -> String {
    match writer_agent_from(flag, std::env::var("TILLANDSIAS_AGENT_ID").ok()) {
        Ok(agent) => agent,
        Err(msg) => {
            eprintln!("{msg}");
            std::process::exit(2);
        }
    }
}

/// Pure core of [`resolve_writer_agent`], unit-testable without env races.
/// ORDER 874-idnt — the canonical agent-id GRAMMAR, enforced where identity
/// becomes DURABLE DATA.
///
/// scripts/agent-identity.sh (order 756-hn3a, litmus-pinned) is the one
/// canonical source: `<platform>-<workstation>-<backend>-<utc-timestamp>`,
/// each component sanitized to `[a-z0-9-]`, the timestamp LOWERCASE
/// (`20260815t162555z`). Nothing enforced that at the ledger choke point, and
/// the 2026-08-24 fleet retrospective found EVERY hand-written agent_id of the
/// preceding 48 hours violating it — uppercase `T`/`Z` timestamps, including
/// the coordinator's own. A contract with one canonical source and zero
/// enforcement is a convention, and conventions lost every incident this week.
///
/// The check is structural, not a roster lookup: ≥4 dash-separated components
/// in the sanitized alphabet, ending in the canonical timestamp shape. It
/// accepts every id the helper can emit and refuses every hand-composed
/// improvisation the retrospective catalogued.
fn agent_id_is_canonical(id: &str) -> bool {
    let comps: Vec<&str> = id.split('-').collect();
    if comps.len() < 4 {
        return false;
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return false;
    }
    if comps.iter().any(|c| c.is_empty()) {
        return false;
    }
    // Timestamp: 8 digits, 't', 6 digits, 'z' — the printf '%(...)T' shape
    // agent-identity.sh emits, lowercased by its sanitize pass.
    let ts = comps[comps.len() - 1].as_bytes();
    ts.len() == 16
        && ts[..8].iter().all(u8::is_ascii_digit)
        && ts[8] == b't'
        && ts[9..15].iter().all(u8::is_ascii_digit)
        && ts[15] == b'z'
}

fn writer_agent_from(flag: Option<String>, env_id: Option<String>) -> Result<String, String> {
    let usable = |s: &String| {
        let t = s.trim();
        !t.is_empty() && t != "unknown"
    };
    let candidate = flag.filter(usable).or_else(|| env_id.filter(usable));
    match candidate {
        Some(agent) if agent_id_is_canonical(&agent) => Ok(agent),
        Some(agent) => Err(format!(
            "error: agent_id {agent:?} is not canonical — the contract is \
             <platform>-<workstation>-<backend>-<utc-timestamp>, sanitized to [a-z0-9-] with a \
             LOWERCASE timestamp (e.g. linux-macuahuitl-opus5-20260825t013400z). Derive it: \
             scripts/agent-identity.sh id <backend> (order 756-hn3a; enforcement 874-idnt — \
             every hand-written id in the 2026-08-24 retrospective violated this)."
        )),
        None => Err(
            // ORDER 1351-y98c. NAME THE INVOCATION, not just the file. This
            // said "Derive the id from scripts/agent-identity.sh", and a reader
            // who ran exactly that got `refused:agent-identity:empty-backend`,
            // because the script's interface is `id <backend>` and a bare call
            // refuses BY DESIGN (its own grammar, pinned by
            // litmus:agent-identity-canonical-source-shape). A remedy that
            // names a tool without its invocation sends the reader to a second
            // refusal with no way forward. The Some arm above already gets this
            // right; this arm now says what it says.
            "error: ledger event has no --agent and TILLANDSIAS_AGENT_ID is unset — refusing to \
             record agent_id 'unknown'. Derive it: scripts/agent-identity.sh id <backend> (order \
             756-hn3a) — a BARE invocation refuses by grammar — then pass --agent, or export \
             TILLANDSIAS_AGENT_ID."
                .to_string(),
        ),
    }
}

/// ORDER 775-b4qz. A written fragment failed write-time verification: move it
/// out of the fold's `*.yaml` glob (named for repair, out of the corpus) and
/// exit non-zero. The one thing this must never do is return — exit-0 on a
/// fragment the fold will skip is the defect class the packet closes.
fn reject_written_fragment(path: &std::path::Path, err: &str) -> ! {
    let rejected = path.with_extension("yaml.rejected");
    eprintln!("error: set-field wrote a fragment that failed write-time verification: {err}");
    if std::fs::rename(path, &rejected).is_ok() {
        eprintln!(
            "       nothing was recorded; the rejected bytes are at {} for repair (775-b4qz)",
            rejected.display()
        );
    } else {
        eprintln!(
            "       could not move it aside — REMOVE OR REPAIR {} before the next fold (775-b4qz)",
            path.display()
        );
    }
    std::process::exit(1);
}

/// Resolve the `--ts` for a ledger write (order 719-kgr5).
///
/// THE DEFECT THIS CLOSES. Every writer took `--ts` on trust, which made
/// ordering a property of agent discipline rather than of the tool. Across the
/// 2026-08-13 windows overnight run the values were hand-authored — incremented
/// by roughly an hour per cycle from an early guess — and drifted to +8.6h
/// against the real commit times, while the sibling linux host, reading its
/// clock, stayed within 17 seconds. The ledger is an append-only CRDT whose
/// fragments fold in NAME order, whose claim expiry is decided from event
/// timestamps, and whose rolling metrics window over them, so a host writing
/// hours ahead sorts its work after later work and can make a stale claim
/// outlive its TTL. It also cost a sibling a night diagnosing a clock fault
/// that did not exist: the machine clock was correct to the second.
///
/// Three properties, in the order they matter:
///
///   * ABSENT `--ts` now means the host clock, so the correct thing is the easy
///     thing. The old interface made inventing a value exactly as convenient as
///     reading one, and `append-event` went further and REQUIRED the flag —
///     "the tool does not invent timestamps" — which read as rigour but simply
///     moved the invention to the caller.
///   * A supplied value must agree with the clock within the skew limit, and a
///     refusal names BOTH values, because the symptom ("your clock is 7 hours
///     ahead") was misdiagnosed once already.
///   * `--backfill` is the escape hatch for recording something that genuinely
///     happened earlier. Explicit, typed by a person, never implicit silence.
fn resolve_ts(supplied: Option<String>, backfill: bool, subcommand: &str) -> String {
    let now = now_epoch();
    let Some(ts) = supplied else {
        return answer::epoch_to_iso8601(now);
    };
    let Some(given) = answer::iso8601_to_epoch(&ts) else {
        eprintln!(
            "error: --ts '{ts}' is not a ledger timestamp (want YYYY-MM-DDTHH:MM:SSZ, UTC) — {subcommand} refused the write"
        );
        std::process::exit(2);
    };
    let skew = given - now;
    if backfill {
        // A backfill may only reach BACKWARD. "Recording something that
        // happened earlier" is the whole justification, and a flag that also
        // waived future timestamps would hand the original defect a one-word
        // bypass.
        if skew > TS_SKEW_LIMIT_SECS {
            eprintln!(
                "error: --backfill records something that already happened, but --ts {ts} is {skew}s AHEAD of this host's clock ({}) — {subcommand} refused the write",
                answer::epoch_to_iso8601(now)
            );
            std::process::exit(2);
        }
        return ts;
    }
    if skew.abs() > TS_SKEW_LIMIT_SECS {
        eprintln!(
            "error: --ts {ts} disagrees with this host's clock {} by {}s (limit {TS_SKEW_LIMIT_SECS}s) — \
             omit --ts to use the clock, or pass --backfill if the event genuinely happened earlier; \
             {subcommand} refused the write",
            answer::epoch_to_iso8601(now),
            skew.abs()
        );
        std::process::exit(2);
    }
    ts
}

// ORDER 1386-xht9. The claim-relevant fields of one row, for `status <ref>
// --detail`. Every value is the FOLDED one (what `--field` prints); each is
// capped so one row can never dump the ledger, and the cap is SAID, never silent.
const DETAIL_FIELD_CAP: usize = 1200;
const DETAIL_EVENTS: usize = 5;
const DETAIL_EVENT_CAP: usize = 240;

fn detail_cap(s: &str, cap: usize) -> String {
    let s = s.trim_end();
    if s.chars().count() <= cap {
        return s.to_string();
    }
    let kept: String = s.chars().take(cap).collect();
    format!("{kept} …[truncated at {cap} chars; `status <ref> --field <name>` prints it whole]")
}

fn detail_value(v: &serde_yaml::Value) -> String {
    match v {
        serde_yaml::Value::String(s) => s.clone(),
        serde_yaml::Value::Sequence(items) => items
            .iter()
            .map(|i| format!("- {}", detail_value(i).trim_end()))
            .collect::<Vec<_>>()
            .join("\n"),
        other => serde_yaml::to_string(other)
            .unwrap_or_default()
            .trim_end()
            .to_string(),
    }
}

fn status_detail(header: &str, p: &serde_yaml::Value) -> String {
    let mut out = format!("{header}\n");
    let mut section = |name: &str, body: Option<String>| {
        out.push_str(&format!("{name}:"));
        match body {
            Some(b) if !b.trim().is_empty() => {
                out.push('\n');
                for l in detail_cap(&b, DETAIL_FIELD_CAP).lines() {
                    out.push_str(&format!("  {l}\n"));
                }
            }
            _ => out.push_str(" (none)\n"),
        }
    };
    for field in [
        "title",
        "owned_files",
        "unscoreable",
        "verifiable_closure",
        "exit_criteria",
    ] {
        section(field, p.get(field).map(detail_value));
    }
    // The EFFECTIVE next_action: newest event or set-field, never the
    // creation-time field (864-r9wt), through the one shared reader.
    section(
        "next_action",
        tillandsias_plan::answer::effective_next_action(p).map(|(t, _)| t.to_string()),
    );
    let mut evs: Vec<&serde_yaml::Value> = p
        .get("events")
        .and_then(serde_yaml::Value::as_sequence)
        .map(|s| s.iter().collect())
        .unwrap_or_default();
    let ts_of = |e: &serde_yaml::Value| {
        e.get("ts")
            .and_then(serde_yaml::Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    evs.sort_by_key(|e| std::cmp::Reverse(ts_of(e)));
    let total = evs.len();
    let s = |e: &serde_yaml::Value, k: &str| {
        e.get(k)
            .and_then(serde_yaml::Value::as_str)
            .unwrap_or("?")
            .to_string()
    };
    let mut ev_out = String::new();
    for e in evs.iter().take(DETAIL_EVENTS) {
        let summary = detail_cap(&s(e, "summary").replace('\n', " "), DETAIL_EVENT_CAP);
        ev_out.push_str(&format!(
            "{} {} {}: {}\n",
            s(e, "ts"),
            s(e, "type"),
            s(e, "host"),
            summary
        ));
    }
    if total > DETAIL_EVENTS {
        ev_out.push_str(&format!(
            "({} older event(s) not shown)\n",
            total - DETAIL_EVENTS
        ));
    }
    out.push_str(&format!(
        "events (newest {} of {total}):",
        DETAIL_EVENTS.min(total)
    ));
    if ev_out.is_empty() {
        out.push_str(" (none)\n");
    } else {
        out.push('\n');
        for l in ev_out.lines() {
            out.push_str(&format!("  {l}\n"));
        }
    }
    out
}

fn line(ledger: &Ledger, p: &serde_yaml::Value) -> String {
    let id = ledger.id_of(p);
    let order = p
        .get("order")
        .map(|v| match v {
            serde_yaml::Value::Number(n) => n.to_string(),
            serde_yaml::Value::String(s) => s.clone(),
            _ => "?".into(),
        })
        .unwrap_or_else(|| "?".into());
    let status = p
        .get("status")
        .and_then(serde_yaml::Value::as_str)
        .unwrap_or("?");
    // ARCHIVED rows say so. Appended as a fourth field ONLY when the packet is
    // history, so every live row — which is every row `ready`, `query` and
    // `next` can ever emit — stays byte-identical for the scripts that parse
    // this on three fields. A caller that never asks about history never sees
    // the column; one that does cannot miss it.
    if ledger.is_archived(&id) {
        return format!("{order}\t{status}\t{id}\tARCHIVED");
    }
    format!("{order}\t{status}\t{id}")
}

#[derive(Debug, PartialEq, Eq)]
struct QueryOptions {
    status: Option<String>,
    role: Option<String>,
    claimable_by: Option<String>,
    release: Option<String>,
    tags: Vec<String>,
    // ORDER 1832-5a9z: select-rows only — exact implementer_tier (untagged = opus).
    implementer_tier: Option<String>,
    limit: usize,
    json: bool,
    // ORDER 1081-gynk: blocking-counts only — the epic whose selector figure to reproduce.
    epic: Option<String>,
}

impl Default for QueryOptions {
    fn default() -> Self {
        Self {
            status: None,
            role: None,
            claimable_by: None,
            release: None,
            tags: Vec::new(),
            implementer_tier: None,
            limit: 20,
            json: false,
            epic: None,
        }
    }
}

/// Parse the closed `query` constraint vocabulary. Missing values and invalid
/// limits are errors rather than silently disappearing — a dropped constraint
/// makes a broad result look authoritative, which is worse than a refusal.
fn parse_query_options(args: &[String]) -> Result<QueryOptions, String> {
    let mut options = QueryOptions::default();
    let mut limit_seen = false;
    let mut i = 0usize;
    while i < args.len() {
        let flag = args[i].as_str();
        let value_after = |at: usize| -> Result<String, String> {
            let Some(value) = args.get(at + 1) else {
                return Err(format!("{flag} requires a value"));
            };
            if value.starts_with("--") {
                return Err(format!("{flag} requires a value"));
            }
            if value.is_empty() {
                return Err(format!("{flag} requires a non-empty value"));
            }
            Ok(value.clone())
        };
        match flag {
            "--status" => {
                if options.status.is_some() {
                    return Err("--status may be specified only once".to_string());
                }
                options.status = Some(value_after(i)?);
                i += 2;
            }
            "--role" => {
                if options.role.is_some() {
                    return Err("--role may be specified only once".to_string());
                }
                options.role = Some(value_after(i)?);
                i += 2;
            }
            "--claimable-by" => {
                if options.claimable_by.is_some() {
                    return Err("--claimable-by may be specified only once".to_string());
                }
                if options.role.is_some() {
                    return Err(
                        "--role and --claimable-by ask different questions; specify only one"
                            .to_string(),
                    );
                }
                options.claimable_by = Some(value_after(i)?);
                i += 2;
            }
            "--release" => {
                if options.release.is_some() {
                    return Err("--release may be specified only once".to_string());
                }
                options.release = Some(value_after(i)?);
                i += 2;
            }
            "--tag" => {
                options.tags.push(value_after(i)?);
                i += 2;
            }
            "--implementer-tier" => {
                let v = value_after(i)?;
                if !["local", "haiku", "sonnet", "opus"].contains(&v.as_str()) {
                    return Err(format!(
                        "--implementer-tier: unknown tier {v:?} (want local|haiku|sonnet|opus)"
                    ));
                }
                options.implementer_tier = Some(v);
                i += 2;
            }
            "--limit" => {
                if limit_seen {
                    return Err("--limit may be specified only once".to_string());
                }
                let raw = value_after(i)?;
                options.limit = raw
                    .parse::<usize>()
                    .map_err(|_| format!("--limit requires a non-negative integer, got '{raw}'"))?;
                limit_seen = true;
                i += 2;
            }
            "--json" => {
                if options.json {
                    return Err("--json may be specified only once".to_string());
                }
                options.json = true;
                i += 1;
            }
            // ORDER 1081-gynk: blocking-counts only — sum one epic's rows.
            "--epic" => {
                if options.epic.is_some() {
                    return Err("--epic may be specified only once".to_string());
                }
                options.epic = Some(value_after(i)?);
                i += 2;
            }
            other => return Err(format!("unknown query constraint: {other}")),
        }
    }
    Ok(options)
}

fn known_releases(ledger: &Ledger) -> Vec<String> {
    let mut releases: Vec<String> = ledger
        .packets
        .iter()
        .filter_map(|p| str_field(p, "desired_release"))
        .map(str::to_string)
        .collect();
    releases.sort();
    releases.dedup();
    releases
}

/// ORDER 706-ddw6. Active claim lease state, parsed from the claim-ledger-node
/// filesystem contract (${TILLANDSIAS_LEDGER_LEASE_ROOT} or
/// ${XDG_RUNTIME_DIR}/tillandsias-locks/ledger-nodes or /tmp/tillandsias-locks/ledger-nodes).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct PacketLease {
    holder: String,
    host: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    acquired_at: Option<String>,
    expires_epoch: u64,
    is_active: bool,
}

fn inspect_lease(packet_id: &str) -> Option<PacketLease> {
    let lease_root = std::env::var("TILLANDSIAS_LEDGER_LEASE_ROOT")
        .map(PathBuf::from)
        .or_else(|_| {
            std::env::var("XDG_RUNTIME_DIR")
                .map(|r| PathBuf::from(r).join("tillandsias-locks/ledger-nodes"))
        })
        .unwrap_or_else(|_| PathBuf::from("/tmp/tillandsias-locks/ledger-nodes"));
    let safe = packet_id.replace('/', "__");
    let holder_file = lease_root.join(format!("{safe}.lease")).join("holder");
    if !holder_file.is_file() {
        return None;
    }
    let content = std::fs::read_to_string(&holder_file).ok()?;
    let mut holder = String::new();
    let mut host = String::new();
    let mut acquired_at = None;
    let mut expires_epoch: u64 = 0;
    for line in content.lines() {
        if let Some(val) = line.strip_prefix("lease_id=") {
            holder = val.trim().to_string();
        } else if let Some(val) = line.strip_prefix("host=") {
            host = val.trim().to_string();
        } else if let Some(val) = line.strip_prefix("acquired_at=") {
            acquired_at = Some(val.trim().to_string());
        } else if let Some(val) = line.strip_prefix("expires_epoch=") {
            expires_epoch = val.trim().parse().unwrap_or(0);
        }
    }
    let now_epoch = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let is_active = expires_epoch > now_epoch;
    Some(PacketLease {
        holder,
        host,
        acquired_at,
        expires_epoch,
        is_active,
    })
}

/// Order 632-retq. The urgency rank + display a batch selector needs, derived
/// once, HERE, instead of in an awk block that only a host with jq ever reaches.
///
/// Three tiers, and the last is the point (order 630-6hyc): an EXPLICIT
/// priority dominates because the operator said so; otherwise urgency is
/// DERIVED from `kind`, since 202 ready packets carry a kind and only 38 carry
/// a priority; otherwise the packet is UNSCORED — rank 99, excluded from the
/// urgency term rather than coerced to a plausible p3, which is the shape that
/// made the term a constant 0 for ~82% of the pool without anyone noticing.
pub fn urgency_rank_and_display(priority: Option<&str>, kind: Option<&str>) -> (u32, String) {
    match priority.unwrap_or("") {
        "p0" => return (0, "p0".to_string()),
        "p1" => return (1, "p1".to_string()),
        "p2" => return (2, "p2".to_string()),
        "p3" => return (3, "p3".to_string()),
        _ => {}
    }
    let kind = kind.unwrap_or("");
    let rank = match kind {
        "security" | "bug" | "fix" => 4,
        "feat" | "enhancement" | "infra" | "ux" | "optimization" | "perf" | "dx" => 5,
        "research" | "exploration" | "docs" | "discussion" | "decision" | "chore" => 6,
        _ => 99,
    };
    if rank == 99 {
        (99, "unscored".to_string())
    } else {
        (rank, format!("kind:{kind}"))
    }
}

/// Order 632-retq. Is every dependency of `packet` terminal?
///
/// An id that resolves to nothing counts as BLOCKING, matching the resolver's
/// conservatism: an unresolvable dependency is an unanswered question, not an
/// absent constraint.
pub fn dependencies_are_clear(
    deps: &[String],
    terminal: &std::collections::BTreeSet<String>,
) -> bool {
    deps.iter().all(|d| terminal.contains(d))
}

fn query_json_projection(packet: &serde_yaml::Value) -> serde_json::Value {
    let mut obj = serde_json::Map::new();
    for key in [
        "packet_id",
        "order",
        "title",
        "status",
        "kind",
        "pickup_role",
        "desired_release",
        "release_target",
        // Order 627-cx24, found by the macOS lane. `priority` was absent from
        // this projection, so scripts/select-work-batch.sh — whose minimax score
        // is 2*urgency + 1.5*blocking + neglect — read `.priority // "p3"` and
        // got "p3" for EVERY packet on EVERY platform. Urgency was a constant 0
        // and the term contributed nothing to any selection ever made.
        //
        // The failure was silent by construction: the selector's `// "p3"`
        // default is indistinguishable from a genuine p3, so the scoring looked
        // like it worked and every batch was ranked on blocking+neglect alone.
        // A projection that silently drops a field a consumer scores on is the
        // same class of defect as an expression-pinned guard (622-rmit): it
        // fails in a direction nothing observes.
        "priority",
        "capability_tags",
        "deliverable",
        "depends_on",
        // ORDER 1218-25z3. `must_ship` marks a row as REQUIRED IN THE NEXT CUT,
        // and scripts/lua/check-must-ship-rows.lua reads it from this projection.
        //
        // IT IS HERE RATHER THAN AS A TAG BECAUSE THE ALTERNATIVES WERE
        // MEASURED AND BLOCKED, not because a field was the first idea:
        //   * capability_tags IS projected and IS exactly filterable, but
        //     set-field REFUSES list-valued fields (1184-tj2q) — writing one
        //     would read the existing list as unset and replace it with a
        //     string, after which the row matches NO tag query. So an existing
        //     row cannot be marked, and declarations are immutable.
        //   * a novel top-level field validates fine under `check
        //     --strict-fragments` but never reaches this JSON, so it would be
        //     writable and unreadable.
        // `must_ship` is a SCALAR, so set-field can write it on any row today.
        //
        // Adding it here is the same lesson 627-cx24 records twenty lines up: a
        // projection that silently drops a field a consumer reads fails in a
        // direction nothing observes. A consumer of THIS field reading nothing
        // would report "no rows are marked" — the answer that looks like
        // success.
        "must_ship",
        // ORDER 1443-qwpj. scripts/lua/verify-closure.lua runs a packet's OWN
        // closure command and compares the printed output — the acceptance
        // an orchestrator runs instead of reading a delegate's "met". It
        // needs the FOLDED closure (a set-field correction wins), and this
        // projection is the only surface that folds; without the key the
        // tool would have to re-implement the fold in shell.
        "verifiable_closure",
    ] {
        if let Some(value) = packet.get(key) {
            obj.insert(
                key.to_string(),
                serde_json::to_value(value).unwrap_or(serde_json::Value::Null),
            );
        }
    }
    // ORDER 1437-khnx. The tier-routing scalars, projected so the selector
    // (1437-vdz5) can read them — the must_ship lesson above: a field a
    // consumer reads must be HERE or it is writable and unreadable. Read via
    // tier_field, so the notes-line shape of today's rows projects the same.
    // NEVER DEFAULTED HERE (designer correction 2026-09-27): an untagged row
    // stays absent, so a reader can tell a filed opus from an unfiled row.
    // The operator's "No size tags get Opus" is applied by the selector
    // (1437-vdz5), which is the only place a missing tier means anything.
    for (field, _) in tillandsias_plan::TIER_FIELDS {
        if let Some(value) = tillandsias_plan::tier_field(packet, field) {
            obj.insert(field.to_string(), serde_json::Value::String(value));
        }
    }
    // ORDER 706-ddw6. Project active lease information directly.
    if let Some(packet_id) = packet.get("packet_id").and_then(serde_yaml::Value::as_str) {
        if let Some(lease) = inspect_lease(packet_id) {
            obj.insert(
                "lease".to_string(),
                serde_json::to_value(&lease).unwrap_or(serde_json::Value::Null),
            );
        } else {
            obj.insert("lease".to_string(), serde_json::Value::Null);
        }
    } else {
        obj.insert("lease".to_string(), serde_json::Value::Null);
    }
    // These are the release-query contract, not opportunistic metadata.
    // A missing field is explicit JSON null so consumers can distinguish
    // "projected but absent" from "this binary predates the projection".
    for key in ["desired_release", "release_target", "priority"] {
        obj.entry(key.to_string())
            .or_insert(serde_json::Value::Null);
    }
    serde_json::Value::Object(obj)
}

/// ORDER 1115-yvrq. Does a host of `host_role` satisfy a packet's
/// `pickup_role` requirement? Split out so it can be tested without a ledger,
/// the same reason `expire_claim_candidates` and `forgotten_sort` are.
///
/// The specific satisfies the general, never the reverse:
///   host linux-immutable, requires linux           -> true
///   host linux-immutable, requires linux-immutable -> true
///   host linux-immutable, requires linux-mutable   -> FALSE
///   host linux,           requires linux-mutable   -> FALSE
///
/// Separators are normalised because the fleet spells one role three ways:
/// packets use hyphens, scripts/lua/host-capability-probe.lua emits underscores,
/// and the worker skill's host table passes a bare platform.
fn role_satisfies(requirement: &str, host_role: &str) -> bool {
    let req = requirement.trim().to_ascii_lowercase().replace('_', "-");
    let have = host_role.trim().to_ascii_lowercase().replace('_', "-");
    if req == "any" || req == have {
        return true;
    }
    // A TOKEN boundary, not a bare prefix: `linux` must not satisfy a
    // requirement of `linuxfoo`, which a plain starts_with would allow.
    have.starts_with(&req) && have.as_bytes().get(req.len()) == Some(&b'-')
}

/// ORDER 632-retq, extracted by 1081-gynk: the batch selector's projection —
/// ready + role + release + dependency-clear + unleased + not a split parent
/// with an open slice — one row per packet,
/// `rank \t release_target \t order \t packet_id \t urgency \t release`.
/// `select-rows` prints it; `blocking-counts --epic` sums over it, so the two
/// cannot disagree about which rows an epic has (the defect 1081-gynk names:
/// a second reader of the same question returned a THIRD number).
fn select_rows_projection(ledger: &Ledger, options: &QueryOptions) -> Vec<String> {
    let mut rows = Vec::new();
    // The terminal set is computed over the WHOLE ledger, not the
    // role-filtered pool: a linux packet is frequently the thing a
    // windows packet waits on.
    let mut terminal: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
    for p in query_packets(ledger, None, None, None, None, &[], usize::MAX) {
        let status = p
            .get("status")
            .and_then(serde_yaml::Value::as_str)
            .unwrap_or("");
        if matches!(status, "done" | "completed" | "obsoleted") {
            terminal.insert(ledger.id_of(p).to_string());
        }
    }

    // ORDER 726-cjb8. A packet that has been SPLIT is a criteria holder,
    // not work — its slices are the claimable things. It stays `ready`
    // so it can hold the criteria until the children close, and until
    // this filter existed the selector kept offering the parent as the
    // urgent pick forever. 606-bvnp was split into four ready children
    // and was immediately re-offered as `urgent=` on the very next
    // cycle, outranking its own slices because it is older and p0. Two
    // other split parents sit `ready` in the ledger with the same
    // latent behaviour.
    //
    // The parent is skipped only while a child is still OPEN. Once
    // every named slice is terminal the parent becomes visible again,
    // which is exactly when someone should look at it — to close it.
    //
    // split_into entries are prose ("722-hthz — name (slice a: ...)"),
    // so child identity is tested by substring against the ids and
    // order tokens of packets that are NOT terminal. A prose entry that
    // names nothing open cannot hold the parent back.
    let open_tokens: Vec<String> = query_packets(ledger, None, None, None, None, &[], usize::MAX)
        .into_iter()
        .filter(|p| !terminal.contains(&ledger.id_of(p).to_string()))
        .flat_map(|p| {
            let mut toks = vec![ledger.id_of(p).to_string()];
            if let Some(o) = p.get("order") {
                match o {
                    serde_yaml::Value::Number(n) => toks.push(n.to_string()),
                    serde_yaml::Value::String(s) => toks.push(s.clone()),
                    _ => {}
                }
            }
            toks
        })
        .filter(|t| !t.is_empty())
        .collect();

    let matched = query_packets(
        ledger,
        Some("ready"),
        options.role.as_deref(),
        options.claimable_by.as_deref(),
        options.release.as_deref(),
        &options.tags,
        if options.implementer_tier.is_some() {
            usize::MAX
        } else {
            options.limit
        },
    );

    let mut emitted_rows = 0usize;
    for p in matched {
        // ORDER 1832-5a9z: exact-tier pool (untagged = opus, the 1437 ruling).
        if let Some(want) = options.implementer_tier.as_deref() {
            let have = tillandsias_plan::tier_field(p, "implementer_tier")
                .unwrap_or_else(|| "opus".to_string());
            if have != want {
                continue;
            }
            if emitted_rows >= options.limit {
                break;
            }
        }
        let id = ledger.id_of(p).to_string();
        let deps: Vec<String> = p
            .get("depends_on")
            .and_then(serde_yaml::Value::as_sequence)
            .map(|s| {
                s.iter()
                    .filter_map(|v| match v {
                        serde_yaml::Value::String(s) => Some(s.clone()),
                        serde_yaml::Value::Number(n) => Some(n.to_string()),
                        _ => None,
                    })
                    .collect()
            })
            .unwrap_or_default();
        if !dependencies_are_clear(&deps, &terminal) {
            continue;
        }
        if inspect_lease(&id).map(|l| l.is_active).unwrap_or(false) {
            continue;
        }
        // Split parent with at least one open slice — see above.
        if let Some(entries) = p.get("split_into").and_then(serde_yaml::Value::as_sequence) {
            let has_open_child = entries.iter().any(|e| {
                e.as_str().is_some_and(|s| {
                    open_tokens
                        .iter()
                        .any(|t| t != &id && s.contains(t.as_str()))
                })
            });
            if has_open_child {
                continue;
            }
        }
        let (rank, display) = urgency_rank_and_display(
            p.get("priority").and_then(serde_yaml::Value::as_str),
            p.get("kind").and_then(serde_yaml::Value::as_str),
        );
        let epic = p
            .get("release_target")
            .and_then(serde_yaml::Value::as_str)
            .unwrap_or("UNGROUPED");
        let order = p
            .get("order")
            .map(|v| match v {
                serde_yaml::Value::Number(n) => n.to_string(),
                serde_yaml::Value::String(s) => s.clone(),
                _ => "?".into(),
            })
            .unwrap_or_else(|| "?".into());
        let release = p
            .get("desired_release")
            .and_then(serde_yaml::Value::as_str)
            .unwrap_or("?");
        rows.push(format!(
            "{rank}\t{epic}\t{order}\t{id}\t{display}\t{release}"
        ));
        emitted_rows += 1;
    }
    rows
}

/// ORDER 582-26mm + 606-e2hg. Filter the FOLDED ledger by status and
/// desired_release (exact), pickup_role (case-insensitive substring),
/// capability_tags (every given tag must be present), then cap at `limit`.
/// Reproduces project-info.sh plan_query's original contract while making the
/// previously ignored release constraint first-class. `limit == 0` is treated
/// as "no cap" so a caller can ask for every match.
fn query_packets<'a>(
    ledger: &'a Ledger,
    status: Option<&str>,
    role: Option<&str>,
    claimable_by: Option<&str>,
    release: Option<&str>,
    tags: &[String],
    limit: usize,
) -> Vec<&'a serde_yaml::Value> {
    ledger
        .packets
        .iter()
        .filter(|p| match status {
            Some(s) => str_field(p, "status") == Some(s),
            None => true,
        })
        // ORDER 632-39p3. `--role` is a SUBSTRING FILTER ON THE FIELD, and both
        // MCP servers document it that way. `next <role>` answers a different
        // question — "what may a host of this role CLAIM" — which additionally
        // includes `pickup_role: any`.
        //
        // Both were being used as if they answered the same question, and the
        // gap was silent and expensive: `query --role macos` returned 13 packets
        // while `next macos` saw 32, so scripts/select-work-batch.sh handed a
        // Windows cycle ONE packet while 56 `any` packets sat unreachable by it.
        // The Linux lane never noticed, because its own role tag covers 131.
        //
        // Resolved by ADDING the missing question rather than redefining the
        // existing one: `--claimable-by` is claimability (role OR `any`),
        // `--role` keeps the documented substring semantics its consumers rely
        // on. Silently widening `--role` would have changed what plan_query
        // reports to every other surface — the same class of unobserved change
        // this packet exists to close.
        .filter(|p| {
            let matches_field = |r: &str| {
                let want = r.to_ascii_lowercase();
                str_field(p, "pickup_role")
                    .map(|pr| pr.to_ascii_lowercase().contains(&want))
                    .unwrap_or(false)
            };
            // ORDER 1115-yvrq. CLAIMABILITY IS SATISFACTION, NOT CONTAINMENT,
            // and the old test had the direction backwards.
            //
            // COORDINATOR RULING, macuahuitl 2026-09-06: `pickup_role` means
            // REQUIRES, not AUTHORED-ON. A selector exists to offer a host work
            // it can actually do, and authorship is already recoverable from the
            // fragment's host field and the git author, so reading the field as
            // provenance makes it useless for its one job. Do not reopen this
            // without a newer ruling.
            //
            // Under REQUIRES the question is "does this host's role SATISFY the
            // packet's requirement", so the packet's value must be a prefix of
            // the host's role on a token boundary — the specific host satisfies
            // the general requirement, never the reverse:
            //
            //   host linux-immutable, requires linux            -> yes
            //   host linux-immutable, requires linux-immutable  -> yes
            //   host linux-immutable, requires linux-mutable    -> NO
            //   host linux,           requires linux-mutable    -> NO
            //
            // The old `pickup_role.contains(host_role)` inverted that: "linux"
            // is a substring of "linux-mutable", so an immutable host was
            // offered mutable-only work. MEASURED on yoga 2026-09-06:
            // `--claimable-by linux` returned 302 rows including 1025-a896
            // (pickup_role linux-mutable, an investigation needing a writable
            // /usr on a Silverblue host that has none), where
            // `--claimable-by linux-immutable` returned 172 and excluded it.
            //
            // SEPARATORS ARE NORMALISED because the fleet spells the same role
            // three ways: packets use hyphens (`linux-mutable`),
            // scripts/lua/host-capability-probe.lua emits underscores
            // (`linux_immutable`), and the worker skill's host table passes the
            // bare platform. Both spellings happened to give the right answer
            // here by coincidence of substring matching; folding `_` to `-`
            // makes that deliberate.
            match (role, claimable_by) {
                (Some(r), _) => matches_field(r),
                (None, Some(c)) => str_field(p, "pickup_role")
                    .map(|pr| role_satisfies(pr, c))
                    .unwrap_or(false),
                (None, None) => true,
            }
        })
        .filter(|p| match release {
            Some(r) => str_field(p, "desired_release") == Some(r),
            None => true,
        })
        // A `kind: milestone` row is a criteria HOLDER — a head to group by,
        // never a row to hand out (worker_agent_protocol; 647-6c3g's own
        // notes say "never claim this for implementation"). The CLAIMABILITY
        // question therefore excludes milestones; a plain --role/--status
        // query still lists them (dashboards, burndown). Measured 2026-08-23
        // (yolanda loop cycles #7-#8): the windows batch's urgent slot
        // offered architecture-audit-epic itself, twice, and the
        // route-to-the-children knowledge lived in the agent, not the machine.
        .filter(|p| claimable_by.is_none() || str_field(p, "kind") != Some("milestone"))
        .filter(|p| {
            let have = str_list(p, "capability_tags");
            tags.iter().all(|t| have.contains(t))
        })
        // `limit == 0` means UNLIMITED and is load-bearing: drain-queue.sh passes
        // it explicitly so a default cap cannot silently truncate the ready queue.
        // `take` alone expresses that; the filter that used to sit here was
        // `|_| limit == 0 || true`, which is unconditionally true and did nothing.
        .take(if limit == 0 { usize::MAX } else { limit })
        .collect()
}

/// Distinguish "resolves, blocks nothing" from "does not resolve" for the
/// list-shaped queries, which otherwise report both as an empty stdout.
/// Diagnostic only — stdout and the exit code are untouched.
fn warn_if_unresolved(ledger: &Ledger, reference: &str) {
    if ledger.resolve(reference).is_none() {
        eprintln!("warning: {}", unresolved_reason(ledger, reference));
        eprintln!("warning: the empty result below means UNRESOLVED, not 'nothing depends on it'");
    }
}

/// Why a reference did not resolve, distinguishing the two cases a bare
/// "no packet matches" conflates.
///
/// An AMBIGUOUS order (several packets claim it) is not an unknown reference —
/// the order exists, it just does not identify one packet. Reporting that as
/// "no packet matches" tells an agent there is no such work, which is false and
/// is exactly the false-negative class order 516 removed from this surface.
/// Naming the claimants also gives the caller the packet_ids to use instead,
/// which are unique by construction.
fn unresolved_reason(ledger: &Ledger, reference: &str) -> String {
    let claimants = ledger.ambiguous_claimants(reference);
    if claimants.is_empty() {
        return format!("no packet matches '{reference}'");
    }
    format!(
        "'{}' is claimed by {} packets and identifies none of them: {}. \
         Reference one by packet_id — packet_ids are unique, order numbers are not.",
        reference,
        claimants.len(),
        claimants.join(", ")
    )
}

/// ORDER 394d — `grade`. Returns the PROCESS EXIT CODE, kept distinct on
/// purpose:
///   0 — every graded case matched its committed expected answer;
///   1 — at least one case is RED (the harness worked and disagreed);
///   2 — the harness could not run (missing/foreign/empty query set, unknown
///       engine, unreadable corpus).
///
/// Collapsing 1 and 2 is how a grading gate rots into a no-op: "the query set
/// file moved" would then read exactly like "the experts are correct".
fn run_grade(args: &[String], index: &Path) -> i32 {
    let mut index = index.to_path_buf();
    let mut root = root_for(&index);
    let mut root_explicit = false;
    let mut only_case: Option<String> = None;
    let mut envelope_src: Option<String> = None;
    let mut sets: Vec<PathBuf> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--root" => {
                i += 1;
                if let Some(r) = args.get(i) {
                    root = PathBuf::from(r);
                    root_explicit = true;
                }
            }
            // Accepted HERE as well as in the leading position. `--index` is
            // otherwise only legal before the subcommand, and a misplaced one
            // used to be swallowed as a query-set path — a flag that silently
            // becomes a filename is how a grading run ends up reading the
            // wrong ledger.
            "--index" => {
                i += 1;
                if let Some(p) = args.get(i) {
                    index = PathBuf::from(p);
                    if !root_explicit {
                        root = root_for(&index);
                    }
                }
            }
            "--case" => {
                i += 1;
                only_case = args.get(i).cloned();
            }
            "--envelope" => {
                i += 1;
                envelope_src = args.get(i).cloned();
            }
            "--list-engines" => {
                for (name, what) in groundtruth::ENGINES {
                    println!("{name}\t{what}");
                }
                return 0;
            }
            other if other.starts_with('-') => {
                // An UNKNOWN flag is a hard stop, never a positional path: a
                // typo'd `--cases` swallowed as a query-set filename would
                // grade the wrong thing and report it as an ordinary miss.
                eprintln!(
                    "HARNESS ERROR: unknown option {other:?} for `grade` (known: --root, --index, --case, --envelope, --list-engines)"
                );
                return 2;
            }
            other => sets.push(PathBuf::from(other)),
        }
        i += 1;
    }
    if sets.is_empty() {
        sets.push(root.join("openspec/litmus-tests/groundtruth/expert-groundtruth-rung1.yaml"));
    }

    let query_sets = match groundtruth::load_all(&sets) {
        Ok(q) => q,
        Err(e) => {
            eprintln!("HARNESS ERROR: {e}");
            return 2;
        }
    };
    // Each case carries its owning set's declared corpus (order 786-kjke), so
    // a fixture-backed set is graded against the ledger it was written for
    // instead of whatever `--index` the run happened to supply. The pairing is
    // what makes the declaration honourable per-set in a single run.
    let selected: Vec<(&groundtruth::QuerySet, &groundtruth::Case)> = query_sets
        .iter()
        .flat_map(|q| q.cases.iter().map(move |c| (q, c)))
        .filter(|(_, c)| only_case.as_deref().is_none_or(|id| c.id == id))
        .collect();
    if selected.is_empty() {
        eprintln!(
            "HARNESS ERROR: --case {:?} matches no case in {}",
            only_case.unwrap_or_default(),
            sets.iter()
                .map(|p| p.display().to_string())
                .collect::<Vec<_>>()
                .join(", ")
        );
        return 2;
    }

    let started = std::time::Instant::now();
    let mut outcomes: Vec<groundtruth::Outcome> = Vec::new();
    // 1258-u8re: degenerate-retrieval findings, gathered from every harness.
    let mut degenerate: Vec<String> = Vec::new();
    let mut skipped: Vec<(String, String, String)> = Vec::new();

    if let Some(src) = envelope_src {
        // ENVELOPE MODE: grade a captured envelope — the one an agent actually
        // received, e.g. off the MCP server — against the SAME committed
        // expectation the in-process run uses. Same bar, different transport.
        if selected.len() != 1 {
            eprintln!(
                "HARNESS ERROR: --envelope grades exactly one case; {} are selected (pass --case ID)",
                selected.len()
            );
            return 2;
        }
        let raw = if src == "-" {
            let mut buf = String::new();
            match std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf) {
                Ok(_) => buf,
                Err(e) => {
                    eprintln!("HARNESS ERROR: read envelope from stdin: {e}");
                    return 2;
                }
            }
        } else {
            match std::fs::read_to_string(&src) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("HARNESS ERROR: read envelope {src}: {e}");
                    return 2;
                }
            }
        };
        let envelope: answer::Envelope = match serde_json::from_str(&raw) {
            Ok(e) => e,
            Err(e) => {
                // A malformed envelope is a graded FAILURE, not a harness
                // error: "the tool returned something that is not an envelope"
                // is exactly the order-456 dead-on-arrival regression this
                // harness exists to catch.
                outcomes.push(groundtruth::Outcome {
                    id: selected[0].1.id.clone(),
                    engine: format!("{} (captured envelope)", selected[0].1.engine),
                    failures: vec![format!("input is not an answer envelope: {e}")],
                    // A malformed envelope has no citations to be stale ABOUT.
                    stale: Vec::new(),
                });
                report(&outcomes, &[], &sets, started);
                return 1;
            }
        };
        let found = groundtruth::grade_envelope_audited(&envelope, &selected[0].1.expect, &root);
        outcomes.push(groundtruth::Outcome {
            id: selected[0].1.id.clone(),
            engine: format!("{} (captured envelope)", selected[0].1.engine),
            failures: found.failures,
            stale: found.stale,
        });
    } else {
        // One harness PER RESOLVED CORPUS, cached: a set that declares its own
        // ledger is graded against that ledger, everything else against the
        // run's `--index`. Caching matters because Harness memoizes a loaded
        // ledger, and rebuilding it per case would re-read a 22k-line file.
        //
        // A declared corpus fixes BOTH the index and the ROOT for that set.
        // `--index` already implies a root (root_for), because citations are
        // resolved and re-read relative to it — so honouring the index while
        // leaving the root pointing at the checkout would make every fixture
        // citation unresolvable, which is a different false red in place of
        // the one this fixes. The declaration is resolved against the CHECKOUT
        // root, computed independently of `--index` for exactly the same
        // reason: with `--index <fixture>` the run's own root is already the
        // fixture's.
        let checkout_root = root_for(Path::new("plan/index.yaml"));
        let mut harnesses: Vec<(PathBuf, PathBuf, groundtruth::Harness)> = Vec::new();
        let mut announced: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
        for (set, case) in &selected {
            let set_index = match &set.corpus {
                Some(rel) => checkout_root.join(rel),
                None => index.clone(),
            };
            let set_root = match &set.corpus {
                Some(_) => root_for(&set_index),
                None => root.clone(),
            };
            // Say so when a set's declared corpus is not the run's index. The
            // previous behaviour was to grade against the wrong ledger in
            // silence and report the mismatch as six ordinary FAILs.
            if set_index != index && announced.insert(set.name.clone()) {
                eprintln!(
                    "note: query set {:?} declares corpus {} — grading it against that, not {}",
                    set.name,
                    citation_path(&set_index, &root),
                    citation_path(&index, &root),
                );
            }
            if !set_index.exists() {
                eprintln!(
                    "HARNESS ERROR: query set {:?} declares corpus {} which does not exist",
                    set.name,
                    citation_path(&set_index, &root),
                );
                return 2;
            }
            let slot = harnesses.iter().position(|(p, _, _)| *p == set_index);
            let slot = match slot {
                Some(s) => s,
                None => {
                    let rel = citation_path(&set_index, &set_root);
                    harnesses.push((
                        set_index.clone(),
                        set_root.clone(),
                        groundtruth::Harness::new(set_root.clone(), set_index.clone(), rel),
                    ));
                    harnesses.len() - 1
                }
            };
            let envelope = match harnesses[slot].2.run(case) {
                Ok(e) => e,
                // ORDER 888-miiy. A HOST CAPABILITY GAP skips the case LOUDLY;
                // anything else is still a hard HARNESS ERROR. The asymmetry is
                // the point: "this host has no embedding index" must not abort
                // the other 21 graded cases, and "the index is stale" must not
                // be swallowed as a skip.
                Err(e) if groundtruth::is_engine_unavailable(&e) => {
                    skipped.push((
                        case.id.clone(),
                        case.engine.clone(),
                        e.trim_start_matches(groundtruth::ENGINE_UNAVAILABLE)
                            .to_string(),
                    ));
                    continue;
                }
                Err(e) => {
                    eprintln!("HARNESS ERROR: {e}");
                    return 2;
                }
            };
            let grade_root = harnesses[slot].1.clone();
            // ORDER 1229-2862: the AUDITED form, which separates a frame-stale
            // citation from a genuine failure. `grade_envelope` folds the two
            // back together and is kept for callers that have no third outcome.
            let found = groundtruth::grade_envelope_audited(&envelope, &case.expect, &grade_root);
            outcomes.push(groundtruth::Outcome {
                id: case.id.clone(),
                engine: case.engine.clone(),
                failures: found.failures,
                stale: found.stale,
            });
        }
        for (_, _, h) in &harnesses {
            degenerate.extend(h.degenerate_retrieval().iter().cloned());
        }
    }

    // 1258-u8re criterion 4: a dead retriever, reported on its own terms. It
    // invalidates the spec.answer measurement, so it also fails the run.
    for d in &degenerate {
        println!("DEGENERATE RETRIEVAL: {d}");
    }
    let failed = report(&outcomes, &skipped, &sets, started);
    i32::from(failed > 0 || !degenerate.is_empty())
}

/// Print the per-case verdicts plus ONE machine-readable summary line, and
/// return the failure count.
fn report(
    outcomes: &[tillandsias_plan::groundtruth::Outcome],
    skipped: &[(String, String, String)],
    sets: &[PathBuf],
    started: std::time::Instant,
) -> usize {
    let mut failed = 0;
    let mut stale = 0;
    for o in outcomes {
        if o.passed() {
            println!("PASS  {}  [{}]", o.id, o.engine);
            continue;
        }
        // ORDER 1229-2862. STALE is checked BEFORE fail and is defined as "no
        // genuine failure", so a case carrying both grades FAIL and its stale
        // citations are printed underneath it. A stale index must never become
        // somewhere a real regression can sit quietly.
        if o.is_stale() {
            stale += 1;
            println!(
                "STALE {}  [{}]  NOT VALID in this checkout: the index is behind the code",
                o.id, o.engine
            );
            for sv in &o.stale {
                println!("        - {sv}");
            }
            continue;
        }
        failed += 1;
        println!("FAIL  {}  [{}]", o.id, o.engine);
        for f in &o.failures {
            println!("        - {f}");
        }
        for sv in &o.stale {
            println!("        - (also stale) {sv}");
        }
    }
    // ORDER 888-miiy. A SKIPPED case is printed per-case and counted in the
    // summary. It must never be possible to read a run that graded nothing as a
    // run that graded everything and passed — that is "an unexamined thing
    // reported as clean", which is the failure this milestone exists to kill and
    // is strictly worse than the wrong red it replaces.
    for (id, engine, why) in skipped {
        println!("SKIP  {id}  [{engine}]  NOT GRADED on this host: {why}");
    }
    let mut engines: Vec<&str> = skipped.iter().map(|(_, e, _)| e.as_str()).collect();
    engines.sort_unstable();
    engines.dedup();
    // ORDER 1229-2862. Stale engines are named in the summary for the same
    // reason skipped ones are: a condition that shrinks what a run CERTIFIES
    // must be legible from the one machine-readable line, not only from the
    // per-case output a consumer may be tailing away.
    let mut stale_engines: Vec<&str> = outcomes
        .iter()
        .filter(|o| o.is_stale())
        .map(|o| o.engine.as_str())
        .collect();
    stale_engines.sort_unstable();
    stale_engines.dedup();
    // `total` counts every case the set DECLARED, so pass+fail+skipped == total
    // and a skip cannot quietly shrink the denominator. A shrinking bar is a
    // lowered bar (the same rule the committed-set step already enforces).
    // `total` still counts every case the set DECLARED, so
    // pass+fail+stale+skipped == total. A stale case may no more shrink the
    // denominator than a skipped one may (1229-2862 keeping 888-miiy's rule).
    println!(
        "groundtruth-result: sets={} total={} pass={} fail={} stale={} skipped={}{}{} elapsed_ms={}",
        sets.len(),
        outcomes.len() + skipped.len(),
        outcomes.len() - failed - stale,
        failed,
        stale,
        skipped.len(),
        if stale_engines.is_empty() {
            String::new()
        } else {
            format!(" stale_engines={}", stale_engines.join(","))
        },
        if engines.is_empty() {
            String::new()
        } else {
            format!(" skipped_engines={}", engines.join(","))
        },
        started.elapsed().as_millis()
    );
    if stale > 0 {
        eprintln!(
            "WARNING: {} case(s) cite spans that are SOUND at the index's own commit but stale in this checkout (engines: {}). The index is behind the code; scripts/spec-index-ensure.sh republishes one. This run does not certify those cases.",
            stale,
            stale_engines.join(",")
        );
    }
    if !skipped.is_empty() {
        eprintln!(
            "WARNING: {} case(s) were NOT GRADED on this host (engines: {}). This run does not certify those engines; it certifies the {} case(s) it could grade.",
            skipped.len(),
            engines.join(","),
            outcomes.len()
        );
    }
    failed
}

/// ORDER 582-nqw5. The loop_status overlay commands. `base` is the target
/// document (`plan/loop_status.md` unless `--index` named something else); the
/// fragment store is its `*.d/` sibling, exactly like the index overlay.
fn run_loop_status(args: &[String], base: &Path) {
    match args[0].as_str() {
        "loop-status" => {
            // The READER — the only correct way to read loop_status, for the
            // same reason every ledger read goes through load_with_fragments: a
            // reader that forgets fragments reports a stale status with total
            // confidence.
            for bad in loop_status::malformed(base) {
                eprintln!(
                    "warning: loop_status fragment {} is malformed and was SKIPPED — its contents are not in the view below",
                    bad.display()
                );
            }
            let raw = match std::fs::read_to_string(base) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("error: read {}: {e}", base.display());
                    std::process::exit(1);
                }
            };
            match loop_status::fold_text(&raw, &loop_status::load_all(base)) {
                Ok(view) => {
                    // Graceful on a closed pipe: a viewer piped through
                    // `head`/`rg` must not panic mid-stream. Other write
                    // errors are real and reported.
                    use std::io::Write;
                    let mut out = std::io::stdout().lock();
                    match out.write_all(view.as_bytes()) {
                        Ok(()) => {}
                        Err(e) if e.kind() == std::io::ErrorKind::BrokenPipe => {}
                        Err(e) => {
                            eprintln!("error: write stdout: {e}");
                            std::process::exit(1);
                        }
                    }
                }
                Err(e) => {
                    eprintln!("error: fold {}: {e}", base.display());
                    std::process::exit(1);
                }
            }
        }
        "loop-status-fragments" => {
            // Report the overlay's state and whether compaction is eligible.
            // Read-only: compaction itself is a separate, deliberate act.
            let d = loop_status::drift(base);
            println!("{}", d.verdict());
            for f in loop_status::load_all(base) {
                emit(&format!("fragment: {}", f.name));
            }
            for bad in loop_status::malformed(base) {
                emit(&format!("malformed: {}", bad.display()));
            }
        }
        "loop-status-verify" => {
            // ORDER 626-zmhz. The deterministic ACTIVE-RELEASE + count gate:
            // READ-ONLY, so a coordinator runs it every cycle and it fails loud
            // the moment the operator-owned release prose contradicts the FOLDED
            // truth. Two truths are cross-checked:
            //   - the FOLDED loop_status prose: exactly one `## ACTIVE RELEASE:`
            //     heading, exactly one `— ACTIVE`-labeled release bullet, and
            //     that bullet IS the active release;
            //   - the FOLDED plan ledger: the active release's `(N open / M
            //     total tagged)` counts must equal `count_release` over base
            //     plus index.d fragments.
            // `--ledger <path>` overrides the default plan/index.yaml so an
            // isolated fixture can stage both corpora; `--render` prints the
            // canonical count line (the splice a coordinator pastes into the
            // release bullet) even when the check fails.
            let mut ledger_path = PathBuf::from("plan/index.yaml");
            if let Some(i) = args.iter().position(|a| a == "--ledger")
                && let Some(p) = args.get(i + 1)
            {
                ledger_path = PathBuf::from(p);
            }
            let render_only = args.iter().any(|a| a == "--render");

            let raw = match std::fs::read_to_string(base) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("error: read {}: {e}", base.display());
                    std::process::exit(1);
                }
            };
            let folded = match loop_status::fold_text(&raw, &loop_status::load_all(base)) {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("error: fold {}: {e}", base.display());
                    std::process::exit(1);
                }
            };
            let active = loop_status::active_release(base).unwrap_or_default();
            let problems = loop_status::verify_active_release(&folded, &active);

            let (open, total) = match Ledger::load_with_fragments(&ledger_path) {
                Ok(l) => count_release(&l, &active),
                Err(e) => {
                    eprintln!(
                        "error: load ledger {} for the folded counts: {e}",
                        ledger_path.display()
                    );
                    std::process::exit(1);
                }
            };
            let canonical = loop_status::render_count_line(open, total);

            let headings = loop_status::active_release_headings(&folded);
            let actives = loop_status::release_bullets(&folded)
                .iter()
                .filter(|b| b.active)
                .count();
            let mut count_ok = true;
            // ORDER 668-9z9h. The committed `(N open / M total)` count is a
            // point-in-time snapshot: EVERY subsequently filed release-tagged
            // packet changes the live count, so an exact-match gate went red
            // within half an hour of every green — a treadmill, not a control.
            // The count is now DERIVED live (`canonical` below) and reported as
            // an ADVISORY (`count_ok` in the verdict line + the canonical
            // splice), NOT a gate: count drift alone never fails verify. The
            // STRUCTURAL truths that CAN be wrong — the active-release name, a
            // single `## ACTIVE RELEASE:` heading, a single `— ACTIVE` bullet
            // on the right release — stay hard failures via `verify_active_release`.
            let mut count_advisories: Vec<String> = Vec::new();
            if render_only {
                // `--render` is not a gate: emit the canonical line so a
                // coordinator can splice it, and leave consistency checking to a
                // bare run.
                println!("{canonical}");
                return;
            }
            if let Some(b) = loop_status::release_bullets(&folded)
                .iter()
                .find(|b| b.version == active)
            {
                match (b.open, b.total) {
                    (Some(o), Some(t)) if o == open && t == total => {}
                    (Some(o), Some(t)) => {
                        count_ok = false;
                        count_advisories.push(format!(
                            "active release {active} count drifted — committed ({o} open / {t} total tagged), live is {canonical} (advisory, not a gate — 668-9z9h)"
                        ));
                    }
                    _ => {
                        count_ok = false;
                        count_advisories.push(format!(
                            "active release {active} bullet has no parseable count — live is {canonical} (advisory)"
                        ));
                    }
                }
            }

            let verdict = if problems.is_empty() { "ok" } else { "fail" };
            println!(
                "loop_status: verify active_release={} headings={} actives={} count_ok={} counts=\"{}\" verdict={}",
                if active.is_empty() { "-" } else { &active },
                headings,
                actives,
                if count_ok { "yes" } else { "no" },
                canonical,
                verdict
            );
            for p in &problems {
                eprintln!("problem: {p}");
            }
            // Count drift is surfaced but never gates (668-9z9h): a coordinator
            // splices `canonical` when convenient, and filing a packet in the
            // meantime does not turn a green control red.
            for a in &count_advisories {
                eprintln!("advisory: {a}");
            }
            if !problems.is_empty() {
                std::process::exit(1);
            }
        }
        "loop-status-compact" => {
            // Fold every fragment into the base and delete EXACTLY the ones
            // folded — the same delete-by-name contract as `compact`: never a
            // glob, or a fragment written by another host mid-compaction is
            // silently destroyed.
            let c = match loop_status::compact(base) {
                Ok(c) => c,
                Err(e) => {
                    eprintln!(
                        "error: compaction REFUSED — {e}\n\x20 the base is UNCHANGED and every \
                         fragment is intact — the loop-status view is already transparent, so \
                         nothing is blocked by staying uncompacted"
                    );
                    std::process::exit(1);
                }
            };
            if c.consumed.is_empty() {
                println!("ok: nothing to compact (0 fragments)");
                return;
            }
            // The gate: prose has no YAML to parse, so the structural gate must
            // prove nothing dropped, nothing lost, the operator-owned sections
            // byte-identical, and the fold idempotent — see
            // loop_status::validate_candidate.
            let base_raw = match std::fs::read_to_string(base) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("error: read {}: {e}", base.display());
                    std::process::exit(1);
                }
            };
            let fragments = loop_status::load_all(base);
            if let Err(e) = loop_status::validate_candidate(&base_raw, &c.candidate, &fragments) {
                eprintln!(
                    "error: compaction REFUSED — {e}; the base is unchanged and every fragment is intact"
                );
                std::process::exit(1);
            }
            if let Err(e) = std::fs::write(base, &c.candidate) {
                eprintln!("error: write {}: {e}", base.display());
                std::process::exit(1);
            }
            let mut removed = 0usize;
            for p in &c.consumed {
                match std::fs::remove_file(p) {
                    Ok(()) => removed += 1,
                    Err(e) => eprintln!(
                        "warning: could not remove folded fragment {}: {e}",
                        p.display()
                    ),
                }
            }
            println!(
                "ok: compacted {} fragment(s) into {} ({} removed)",
                c.consumed.len(),
                base.display(),
                removed
            );
        }
        "loop-status-append" => {
            // The WRITER surface. Takes one cycle entry on stdin (or --file),
            // validates it (refusing `## Direction` and every other non-cycle
            // heading), and writes it as a NEW fragment file — the concurrent
            // write that used to conflict on the shared base now lands on a
            // per-host path.
            let raw = read_loop_status_fragment(args);
            // 1004-8vkv: an EMPTY read must not be reported as a malformed
            // fragment. "carries no `## Cycle` section" against zero bytes is a
            // confident statement about a file that was never opened, and it
            // sent the finder to edit a fragment that was fine.
            if raw.trim().is_empty() {
                eprintln!(
                    "error: loop-status-append read 0 bytes — there was no fragment to \
                     append.\n  This is not a problem with your fragment's headings; \
                     nothing was read at all.\n  Supply it explicitly:\n    \
                     tillandsias-plan loop-status-append --file fragment.md\n    \
                     tillandsias-plan loop-status-append < fragment.md"
                );
                std::process::exit(2);
            }
            // 719-kgr5: the fragment NAME carries this stamp and fragments fold
            // in name order, so an invented value here reorders the folded
            // status view itself. Validate before compacting.
            let supplied_ts = args
                .iter()
                .position(|a| a == "--ts")
                .and_then(|i| args.get(i + 1))
                .cloned();
            let backfill = args.iter().any(|a| a == "--backfill");
            let ts = loop_status::iso_to_compact(&resolve_ts(
                supplied_ts,
                backfill,
                "loop-status-append",
            ));
            let host = args
                .iter()
                .position(|a| a == "--host")
                .and_then(|i| args.get(i + 1))
                .cloned()
                .map(require_acceptable_host)
                .unwrap_or_else(resolve_writer_host);
            let suffix = args
                .iter()
                .position(|a| a == "--suffix")
                .and_then(|i| args.get(i + 1))
                .cloned()
                .unwrap_or_else(|| {
                    format!(
                        "{:08x}",
                        std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.subsec_nanos())
                            .unwrap_or(0)
                    )
                });
            match loop_status::append(base, &raw, &ts, &suffix, &host) {
                Ok(path) => println!("ok: wrote {}", path.display()),
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            }
        }
        other => unknown_subcommand(other),
    }
}

// ── order 547 index I/O helpers (JSONL / JSON, dependency-only serde_json) ───

fn read_chunks(path: &Path) -> Vec<spec::Chunk> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| {
        eprintln!("error: read {}: {e}", path.display());
        std::process::exit(1);
    });
    let mut out = Vec::new();
    for (n, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        match serde_json::from_str::<spec::Chunk>(line) {
            Ok(c) => out.push(c),
            Err(e) => {
                eprintln!(
                    "error: {}:{}: not a chunk record: {e}",
                    path.display(),
                    n + 1
                );
                std::process::exit(1);
            }
        }
    }
    out
}

fn read_chunks_array(path: &Path) -> Vec<spec::Chunk> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| {
        eprintln!("error: read {}: {e}", path.display());
        std::process::exit(1);
    });
    serde_json::from_str::<Vec<spec::Chunk>>(&text).unwrap_or_else(|e| {
        eprintln!(
            "error: {} is not a JSON array of chunks: {e}",
            path.display()
        );
        std::process::exit(1);
    })
}

/// ORDER 821-73es. `spec-floor` consumes what `spec-retrieve` emits: scored
/// chunks. A bare-chunk array (no `score` key) is refused loudly here rather
/// than defaulting scores to anything — a floor applied to invented numbers
/// would be a confident lie about coverage.
fn read_scored_chunks_array(path: &Path) -> Vec<spec::ScoredChunk> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| {
        eprintln!("error: read {}: {e}", path.display());
        std::process::exit(1);
    });
    serde_json::from_str::<Vec<spec::ScoredChunk>>(&text).unwrap_or_else(|e| {
        eprintln!(
            "error: {} is not a JSON array of scored chunks (spec-retrieve output): {e}",
            path.display()
        );
        std::process::exit(1);
    })
}

fn read_vectors(path: &Path) -> Vec<Vec<f32>> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| {
        eprintln!("error: read {}: {e}", path.display());
        std::process::exit(1);
    });
    let mut out = Vec::new();
    for (n, line) in text.lines().enumerate() {
        if line.trim().is_empty() {
            continue;
        }
        match serde_json::from_str::<Vec<f32>>(line) {
            Ok(v) => out.push(v),
            Err(e) => {
                eprintln!(
                    "error: {}:{}: not a float vector: {e}",
                    path.display(),
                    n + 1
                );
                std::process::exit(1);
            }
        }
    }
    out
}

fn read_query_vec(path: &Path) -> Vec<f32> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| {
        eprintln!("error: read {}: {e}", path.display());
        std::process::exit(1);
    });
    // 1258-u8re: the same parser the grader uses, so the self-describing form
    // ({"model","dim","vector"}) and the legacy bare array both load here too.
    tillandsias_plan::groundtruth::parse_query_vector(&text, &path.display().to_string())
        .map(|q| q.vector)
        .unwrap_or_else(|e| {
            eprintln!("error: {e}");
            std::process::exit(1);
        })
}

/// Event type and summary prefix for a `set-field --evidence` write (696-6byc).
///
/// The type must follow the STATUS being written. It was hardcoded to
/// `completed`, harmless while every status worth attaching evidence to was
/// terminal — until the 650-dq6u ladder added the non-terminal `implemented`
/// rung. From then on an honest non-terminal write emitted a fragment claiming
/// completion in the event stream while the status channel said otherwise, and
/// `check-fragment-status-loss.lua` refused it AFTER the write and AFTER a
/// commit. It cost two cycles on this host inside one hour.
fn evidence_event_shape(status: &str) -> (&'static str, String) {
    if tillandsias_plan::is_terminal_status(status) {
        ("completed", format!("status '{status}' with evidence_refs"))
    } else {
        (
            "progress",
            format!("status '{status}' (not terminal) with evidence_refs"),
        )
    }
}

/// ORDER 706-jmi7. Lightweight UTC ISO-8601 timestamp generator without external crate deps.
fn utc_now_iso() -> String {
    let now = std::time::SystemTime::now();
    match now.duration_since(std::time::UNIX_EPOCH) {
        Ok(dur) => {
            let secs = dur.as_secs();
            let s = secs % 60;
            let m = (secs / 60) % 60;
            let h = (secs / 3600) % 24;
            let mut days = (secs / 86400) as i64;

            let mut year = 1970;
            loop {
                let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
                let ydays = if leap { 366 } else { 365 };
                if days < ydays {
                    break;
                }
                days -= ydays;
                year += 1;
            }
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0);
            let mdays = [
                31,
                if leap { 29 } else { 28 },
                31,
                30,
                31,
                30,
                31,
                31,
                30,
                31,
                30,
                31,
            ];
            let mut month = 1;
            for &dim in &mdays {
                if days < dim {
                    break;
                }
                days -= dim;
                month += 1;
            }
            let day = days + 1;
            format!("{year:04}-{month:02}-{day:02}T{h:02}:{m:02}:{s:02}Z")
        }
        Err(_) => "unknown".to_string(),
    }
}

/// ORDER 1125-92xa. Resolve a metrics log path the way `scripts/metrics-log-path.sh`
/// does, because a Rust binary cannot source a shell file.
///
/// THE DEFECT THIS CLOSES. `log_cli_usage` hardcoded `/tmp/forge-expert-usage.jsonl`
/// while every shell participant resolved `<checkout>/.cache/metrics/…` through the
/// shared rule. Writer and reader were on different paths BY CONSTRUCTION, so nothing
/// could fail and nothing reported. MEASURED on pirria 2026-09-12T02:26Z: 901 records
/// written to `/tmp`, 0 readable by their own reader — and the file grew during the
/// measurement, because the new records were the measuring agent's own gate CLI calls.
/// The instrument recorded the act of being examined, into a file its reader could not
/// open.
///
/// WHY THIS IS A SECOND IMPLEMENTATION AND NOT A SECOND RULE. 1125-92xa warns against
/// "a second hardcoded default in Rust that merely agrees with the shell today", and it
/// is right — two copies of a rule drift. The options it offers are deriving the path,
/// or refusing to log unless every caller names the log. Refusing is wrong here:
/// `log_cli_usage` is on the hot path of every CLI invocation including a human typing
/// `tillandsias-plan status`, so refusal would either spam stderr or silence the
/// channel. Shelling out to the rule file is worse — it costs a process per invocation
/// and assumes `scripts/` is beside the binary, which is false for an installed one.
///
/// So the algorithm is duplicated ON PURPOSE and the DRIFT is what gets gated: the
/// `metrics-log-path` subcommand below exposes this function's answer, and arm 1 of
/// `scripts/lua/test-metrics-log-path-agreement.lua` compares it against the shell rule's
/// answer for the same root. A divergence cannot land silently, which is the property
/// the single-file rule was protecting. Keep the two in step, and change them together.
pub fn metrics_default_log(basename: &str, repo_root: Option<&Path>) -> PathBuf {
    // Mirrors metrics_default_log() in scripts/metrics-log-path.sh: a writable
    // checkout wins, /tmp is the documented fallback for a forge or an
    // out-of-repo call. `.git` may be a directory (normal clone) or a file (a
    // linked worktree or submodule).
    //
    // ORDER 1455-d7hc: the shell rule's predicate is `[ -e "$1/.git" ]`
    // (_metrics_is_checkout, since 1268-m2ir), which ACCEPTS a worktree's `.git`
    // file. This side used to say the shell tested `-d` and kept is_dir to match
    // it; that premise went stale when the shell moved to -e, and from then on
    // a linked worktree's writer went to /tmp while its reader read the
    // checkout, so metrics written there were read by nobody.
    let root = match repo_root {
        Some(r) => Some(r.to_path_buf()),
        None => find_repo_root(),
    };
    if let Some(root) = root
        && root.join(".git").exists()
    {
        let dir = root.join(".cache").join("metrics");
        if std::fs::create_dir_all(&dir).is_ok() {
            return dir.join(basename);
        }
    }
    // ORDER 1966-ubsw: a gate's private fallback, as the shell rule honours it.
    match std::env::var_os("TILLANDSIAS_METRICS_FALLBACK_DIR") {
        Some(d) if !d.is_empty() => PathBuf::from(d).join(basename),
        _ => fallback_tmp().join(basename),
    }
}

/// ORDER 2392-nuca. The directory the shell rule's `/tmp` names. Off Windows it is
/// `/tmp`. On native Windows `PathBuf::from("/tmp")` is `<current drive>:\tmp`, while
/// Git for Windows mounts its `/tmp` on the user temp dir (`usertemp`, i.e. `%TEMP%`,
/// which is `std::env::temp_dir()`), so the writer and the shell reader named two
/// different directories whose strings agreed. The printed answer maps this back to
/// `/tmp` under msys (`metrics-log-path`), so the strings still agree.
fn fallback_tmp() -> PathBuf {
    if cfg!(windows) {
        std::env::temp_dir()
    } else {
        PathBuf::from("/tmp")
    }
}

/// The printed spelling of a resolved metrics path: under msys, a path inside the
/// Windows temp dir is spelled through Git Bash's `/tmp` mount, as the shell rule
/// prints it (2392-nuca); everything else goes through `shell_spelling`.
fn printed_metrics_path(resolved: &Path, windows: bool, msys: bool, tmp: &Path) -> String {
    if windows
        && msys
        && let Ok(rest) = resolved.strip_prefix(tmp)
    {
        let rest = shell_spelling(&rest.to_string_lossy(), true, false);
        return if rest.is_empty() {
            "/tmp".to_string()
        } else {
            format!("/tmp/{rest}")
        };
    }
    shell_spelling(&resolved.to_string_lossy(), windows, msys)
}

/// ORDER 2387-x65b. The spelling the shell rule prints for the same path, so the
/// writer's answer and the reader's compare equal as STRINGS (cycle-metrics.sh's
/// 1096-p3tn split guard and the agreement fixture both do). On Windows
/// `Path::join` adds backslashes, so the answer was `C:/<checkout>\.cache\metrics\x`
/// and `/tmp\x` while the shell said `/c/<checkout>/.cache/metrics/x` and `/tmp/x`:
/// one file, never equal. Only the PRINTED answer changes; the writer opens the
/// same file either way. Pure, so all three regimes are testable on any host.
fn shell_spelling(p: &str, windows: bool, msys: bool) -> String {
    if !windows {
        return p.to_string();
    }
    let s = p.replace('\\', "/");
    if msys {
        let b = s.as_bytes();
        if b.len() >= 2
            && b[0].is_ascii_alphabetic()
            && b[1] == b':'
            && (b.len() == 2 || b[2] == b'/')
        {
            let rest = if b.len() > 2 { &s[2..] } else { "/" };
            return format!("/{}{}", (b[0] as char).to_ascii_lowercase(), rest);
        }
    }
    s
}

/// Find the checkout THIS BINARY came from — not the one the caller happens to
/// be standing in.
///
/// ANCHOR ON THE EXECUTABLE, BECAUSE THE SHELL RULE ANCHORS ON ITS OWN FILE.
/// `metrics_default_log` in scripts/metrics-log-path.sh defaults its root from
/// `${BASH_SOURCE[0]}/..` — the checkout the RULE lives in. The first draft of
/// this function walked up from the current directory instead, which looks
/// equivalent and is not: the CLI is run from arbitrary directories, so it
/// started creating `.cache/metrics/` inside any git repo that happened to be
/// the cwd. The gate caught it immediately — the issue-capture-lane litmus builds
/// scratch repos, invokes the binary inside them, and saw an unexpected
/// untracked file that no .gitignore there covers, failing two arms about
/// something else entirely.
///
/// Anchoring on the executable also gets the installed case right by falling
/// out naturally: a binary in ~/.local/bin has no checkout above it, so this
/// returns None and the caller uses /tmp — which is exactly the documented
/// "there is no writable checkout" fallback, not a special case.
fn find_repo_root() -> Option<PathBuf> {
    let mut dir = std::env::current_exe().ok()?;
    // .../<checkout>/target/{debug,release}/tillandsias-plan -> pop to the file's dir
    dir.pop();
    loop {
        // ORDER 1454-ssg3: `.git` is a DIRECTORY in a clone and a FILE in a
        // linked worktree ("gitdir: …"). Requiring a directory made every binary
        // built in a worktree answer `unknown:validator-surface` (no checkout
        // above it), so the currency probe could not run there on any platform;
        // it presented as a darwin red only because that host measures in
        // worktrees. metrics_default_log keeps its own is_dir test on purpose
        // (it mirrors the shell's `-d`), so it still falls back to /tmp there.
        if dir.join(".git").exists() {
            return Some(dir);
        }
        if !dir.pop() {
            return None;
        }
    }
}

/// ORDER 1745-ntuq. The checkout whose validator surface "current" means: the
/// GATING checkout, not the one above the binary. With one shared
/// CARGO_TARGET_DIR (1807-shtg) every worktree's binary lives under the MAIN
/// checkout, so the exe walk hashed the main checkout's bytes whichever worktree
/// was gating or pushing. Measured on lenovinha 2026-10-24: a binary built at
/// trunk (surface e48e7014) read "stale, checkout=4cde5f77" from every worktree,
/// because the main checkout sat on an Oct 14 branch.
///
/// Order: `TILLANDSIAS_SURFACE_ROOT` (an explicit root from a caller), then the
/// nearest checkout above the cwd that holds the manifest, then the checkout
/// this binary was BUILT from (a push from a scratch repo, as the pre-push
/// fixtures make, has no manifest of its own), then the exe walk (an installed
/// binary whose build checkout is gone).
///
/// ORDER 1925-xbpv. `TILLANDSIAS_SURFACE_NO_BUILD_CHECKOUT=1` drops the
/// build-checkout fallback, test-only: it lets litmus:validator-surface-currency
/// model an installed binary whose build checkout is gone on a host where that
/// checkout still exists, so "cannot ask" stays provable as never "fresh".
fn surface_root() -> Option<PathBuf> {
    let built_in = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .map(std::path::Path::to_path_buf)
        .filter(|_| {
            std::env::var_os("TILLANDSIAS_SURFACE_NO_BUILD_CHECKOUT").as_deref()
                != Some(std::ffi::OsStr::new("1"))
        });
    surface_root_from(
        std::env::var_os("TILLANDSIAS_SURFACE_ROOT").map(PathBuf::from),
        std::env::current_dir().ok(),
        || {
            built_in
                .filter(|r| r.join(".git").exists())
                .or_else(find_repo_root)
        },
    )
}

fn surface_root_from(
    explicit: Option<PathBuf>,
    cwd: Option<PathBuf>,
    exe_walk: impl FnOnce() -> Option<PathBuf>,
) -> Option<PathBuf> {
    const MANIFEST: &str = "crates/tillandsias-plan/validator-surface.manifest";
    let is_surface_root =
        |d: &std::path::Path| d.join(".git").exists() && d.join(MANIFEST).is_file();
    if let Some(root) = explicit.filter(|r| is_surface_root(r)) {
        return Some(root);
    }
    if let Some(mut dir) = cwd {
        loop {
            if is_surface_root(&dir) {
                return Some(dir);
            }
            if !dir.pop() {
                break;
            }
        }
    }
    exe_walk()
}

/// ORDER 1287-h6qn. The hash of the validator surface this binary was BUILT
/// from, embedded by build.rs. Empty when the build could not compute one.
fn embedded_validator_surface() -> &'static str {
    env!("TILLANDSIAS_PLAN_VALIDATOR_SURFACE")
}

/// Compare what this binary was built from against what the checkout holds now.
///
/// Returns None when the question cannot be asked — an installed binary with no
/// checkout above it (find_repo_root -> None), or a manifest that names nothing.
/// "Cannot ask" is never "fresh"; the callers say so in their own words.
fn validator_surface_drift() -> Option<(String, String)> {
    let root = surface_root()?;
    let current = validator_surface::validator_surface_hash(&root)?;
    let embedded = embedded_validator_surface();
    if embedded.is_empty() || embedded != current {
        return Some((embedded.to_string(), current));
    }
    None
}

/// ORDER 1287-h6qn, output (2). Is the binary that is about to hand out an
/// identifier one the plan-only lane will refuse minutes later?
///
/// WHY THE MINT IS THE PLACE TO ASK. The lane asks this question at PUSH time,
/// when the work is already written. The sharpest instance on record is a binary
/// that allocated an order number and was then refused by the lane, for that
/// number's own fragment, minutes later in the same shell — so the identifier
/// came from a binary the lane had already decided it would not trust. Asking
/// here moves the discovery to before the row is written, where the remedy costs
/// a rebuild instead of a rebuild plus a rebase plus a re-push.
///
/// IT COMPARES CONTENT, NOT mtimes, so it is EXACT rather than conservative: a
/// rebase that rewrites a surface file with identical bytes changes nothing and
/// mints normally, while a real edit refuses. The first draft of this function
/// compared mtimes against the whole crate and would have refused every mint
/// after every rebase — the defect this row is about, reintroduced inside its
/// own fix.
/// ORDER 2152-u7s4: the highest order prefix named by a fragment FILE on trunk.
/// Fragment names are `<YYYYMMDD>t<HHMMSS>z-<order>-<suffix>-<slug>.yaml`;
/// names of any other shape (hash-named event fragments, README) are skipped.
fn highest_prefix_in_fragment_names<'a>(names: impl IntoIterator<Item = &'a str>) -> Option<u64> {
    names
        .into_iter()
        .filter_map(|n| {
            let base = n.rsplit('/').next()?;
            let mut parts = base.splitn(4, '-');
            let ts = parts.next()?;
            let order = parts.next()?;
            let suffix = parts.next()?;
            parts.next()?;
            let ts_ok = ts.len() == 16
                && ts.as_bytes()[8] == b't'
                && ts.ends_with('z')
                && ts[..8].bytes().all(|b| b.is_ascii_digit());
            let suffix_ok = suffix.len() == 4 && suffix.bytes().all(|b| b.is_ascii_alphanumeric());
            // At most 6 digits: an EVENT fragment is `<ts>-<8-hex hash>-<host>`,
            // and a hash that happens to be all digits with a 4-letter host
            // (`-33163463-yoga-silverblue.yaml`) has exactly an order's shape.
            if !(ts_ok && suffix_ok)
                || order.is_empty()
                || order.len() > 6
                || !order.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            order.parse::<u64>().ok()
        })
        .max()
}

/// The trunk ref to consult (TILLANDSIAS_NEXT_ORDER_TRUNK, default
/// origin/linux-next) and the highest prefix its fragment names carry.
/// None when git or the ref is unavailable — the caller keeps the local answer.
fn next_order_trunk_highest() -> Option<(String, u64)> {
    let trunk = std::env::var("TILLANDSIAS_NEXT_ORDER_TRUNK")
        .unwrap_or_else(|_| "origin/linux-next".to_string());
    let out = std::process::Command::new("git")
        .args(["ls-tree", "--name-only", &trunk, "plan/index.d/"])
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    highest_prefix_in_fragment_names(text.lines()).map(|h| (trunk, h))
}

fn plan_binary_currency_complaint() -> Option<String> {
    let (embedded, current) = validator_surface_drift()?;
    let built = if embedded.is_empty() {
        "unknown (this binary embeds no surface hash — built before 1287-h6qn, \
         or built where the manifest was unreadable)"
            .to_string()
    } else {
        embedded
    };
    Some(format!(
        "refused:next-order:stale-plan-binary — this binary's validator surface \
         does not match the checkout's (1287-h6qn).\n  \
         built from: {built}\n  \
         checkout:   {current}\n\
         The plan-only lane will refuse the fragment this identifier is for. \
         Rebuild first:\n  \
         cargo build --release -p tillandsias-plan\n  \
         (then scripts/check-plan-binary-current.sh to confirm it; that script \
         measures and does not rebuild; 1270-5mz8, 2068-9789)\n\
         Refusing BEFORE minting on purpose: an identifier handed out by a binary \
         the lane will not accept costs a rebuild, a rebase and a re-push once the \
         row is written, instead of a rebuild now."
    ))
}

/// ORDER 706-jmi7, path corrected by 1125-92xa. Record direct CLI invocations to
/// the shared telemetry channel
/// (${TILLANDSIAS_EXPERT_USAGE_LOG:-<checkout>/.cache/metrics/forge-expert-usage.jsonl}).
pub fn log_cli_usage(tool: &str, outcome: &str, latency_ms: u128) {
    if std::env::var_os("TILLANDSIAS_NO_TELEMETRY").is_some() {
        return;
    }
    let log_path = std::env::var("TILLANDSIAS_EXPERT_USAGE_LOG")
        .map(PathBuf::from)
        .unwrap_or_else(|_| metrics_default_log("forge-expert-usage.jsonl", None));

    let ts = utc_now_iso();
    let line = format!(
        "{{\"ts\":\"{}\",\"server\":\"cli\",\"tool\":\"{}\",\"outcome\":\"{}\",\"latency_ms\":{}}}\n",
        ts, tool, outcome, latency_ms
    );
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
    {
        use std::io::Write;
        let _ = file.write_all(line.as_bytes());
    }
}

/// ORDER 816-kq2z. The three `fragment-*` subcommands parse ONE fragment file
/// and never consult the ledger — yet they sat in the main dispatch AFTER
/// `Ledger::load_with_fragments`, which reads a 60,192-line index plus every
/// fragment in plan/index.d.
///
/// MEASURED on macuahuitl 2026-08-18: 133ms per invocation, of which 132ms is
/// that load. `capabilities`, which returns before it, costs 1ms.
///
/// check-fragment-status-loss.lua calls all three once per fragment, so the
/// waste was 3 x 102 x 132ms ~= 40s on EVERY `./build.sh --check`, on every
/// host. It crossed litmus:fragment-status-loss-attribution-shape's 30s step
/// budget when the second and third channels landed (797-qm4t, 812-d45t) —
/// which is why the symptom was a TIMEOUT rather than a wrong answer, and why
/// `--check` (no per-phase budget) stayed green while `--ci-full` went red.
///
/// Returns true when it handled the subcommand; main must return immediately.
/// These arms fall off their own end rather than exiting, so a bool is the
/// safe contract: `std::process::exit` here would skip the stdout flush and
/// can truncate piped output.
/// ORDER 831-ezea. The CARRY-FORWARD GAPS in one fragment: every packet the
/// fragment TOUCHED and LEFT OPEN while naming no next action.
///
/// WHY THIS IS A DISTINCT CHECK. The only blocking exit condition the work loop
/// enforces today is FILING A NEW ROW. Nothing anywhere requires that a cycle
/// which picked a packet up and put it down again leaves that packet resumable,
/// so arrival scales with service: every cycle adds rows and carries none
/// forward. `next_action` is the field the cold-start selector already reads
/// (answer.rs `next_action_snippet` -> the `next:` line of every `plan next`
/// row, since 606-xu52) and it is declared in plan/schema.yaml. Where a packet
/// omits it that reader falls through to handoff_note -> outcome -> title, so
/// the row advertises the packet's own NAME as its next step.
///
/// TOUCHED means the fragment carries an EVENT for the packet — the same
/// definition `fragment-event-packets` uses, deliberately, so "addresses a
/// packet" means one thing across this family. A bare `packets:` definition
/// with no events is a filing, not a touch.
///
/// LEFT OPEN means this fragment does not close the packet. Closure is read
/// from all three channels a fragment can close on: a terminal EVENT type, a
/// terminal `status:` LWW value, and a terminal status on an inline `packets:`
/// declaration. Terminal-set membership is the resolver's
/// ([`tillandsias_plan::is_terminal_status`], 650-dq6u) rather than a literal
/// list — a guard laxer OR wider than the resolver is decorative (649-b2e4),
/// and litmus:terminal-status-vocabulary-shape exists because an earlier guard
/// drifted to `done|completed|retired|obsolete`.
///
/// CLOSURES ARE EXEMPT BY DESIGN, which is the whole reason this is not simply
/// "every packet named in a fragment needs a next_action". A "what would have
/// made this cheaper" note on a terminal row is a dead letter: no selector ever
/// reads that row again, so requiring one would buy nothing and would train
/// filers to write filler.
///
/// CARRIED accepts the two channels a fragment can actually write the field on:
/// a `packets:` entry with `next_action`, and a `status:` LWW entry with
/// `field: next_action`. It does NOT accept a next_action nested inside an
/// EVENT. That shape exists in the corpus — measured 2026-08-19 on
/// plan/index.yaml, 6 event-nested (indent 10) against 65 packet-level (indent
/// 6) — but `next_action_snippet` reads the PACKET field, so an event-nested
/// value is never printed by `plan next`. Accepting it would let a fragment
/// satisfy this check with a value no selector can reach.
///
/// KNOWN LIMIT, stated rather than hidden: a `packets:` entry that RE-declares
/// an existing packet is a G-Set no-op, so a next_action written there on an
/// existing packet is discarded by the fold. This subcommand cannot tell a
/// fresh definition from a re-declaration without loading the ledger, and it
/// must not load the ledger (it lives with the 816-kq2z fragment-only arms for
/// the same 132ms reason). The discarded-declaration class is
/// check-fragment-status-loss.lua's, not this one; the remedy text points at
/// `set-field`, which writes the LWW channel.
///
/// Returns the gap packet_ids, sorted and deduplicated.
fn carry_forward_gaps(doc: &serde_yaml::Value) -> Vec<String> {
    use serde_yaml::Value;
    // Plain `fn`s rather than closures: a closure here infers a single lifetime
    // for the borrow and the returned &str, which does not compile once the
    // result outlives the call. Not a style choice.
    fn text<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
        v.get(k).and_then(Value::as_str)
    }
    fn named(v: &Value, k: &str) -> bool {
        text(v, k).is_some_and(|t| !t.trim().is_empty())
    }

    // A terminal EVENT: `type: completed` at the entry, or nested under
    // `event:` as a scalar or a mapping. Same three shapes
    // `fragment-terminal-events` accepts (752-pst5), widened from `completed`
    // alone to the whole closure ladder because a fragment that closes a packet
    // straight to `verified` or `done` has closed it just as finally. All four
    // ladder words are live event types in the corpus (measured 2026-08-19:
    // completed 550, verified 60, done 3, obsoleted 1).
    let terminal_event = |event: &Value| -> bool {
        let terminal = |t: Option<&str>| t.is_some_and(tillandsias_plan::is_terminal_status);
        if terminal(text(event, "type")) {
            return true;
        }
        if let Some(inner) = event.get("event")
            && (terminal(inner.as_str()) || terminal(text(inner, "type")))
        {
            return true;
        }
        false
    };

    let mut touched: Vec<String> = Vec::new();
    let mut closed: Vec<String> = Vec::new();
    let mut carried: Vec<String> = Vec::new();

    // Inline: packets: [{packet_id, status, next_action, events: [...]}]
    if let Some(pkts) = doc.get("packets").and_then(Value::as_sequence) {
        for p in pkts {
            let Some(pid) = text(p, "packet_id") else {
                continue;
            };
            let events = p.get("events").and_then(Value::as_sequence);
            if events.is_some_and(|evs| !evs.is_empty()) {
                touched.push(pid.to_string());
            }
            if events.is_some_and(|evs| evs.iter().any(&terminal_event)) {
                closed.push(pid.to_string());
            }
            if text(p, "status").is_some_and(tillandsias_plan::is_terminal_status) {
                closed.push(pid.to_string());
            }
            if named(p, "next_action") {
                carried.push(pid.to_string());
            }
        }
    }

    // Top-level: events: [{packet_id, event: {...}}] — declares without
    // creating, so this is the shape a cycle uses to put a packet down.
    if let Some(evs) = doc.get("events").and_then(Value::as_sequence) {
        for e in evs {
            let Some(pid) = text(e, "packet_id") else {
                continue;
            };
            if e.get("event").is_none() {
                // A misplaced DEFINITION under `events:` (812-d45t), not an
                // event. Its own subcommand reports it; counting it as a touch
                // here would put one authoring mistake in two advisories.
                continue;
            }
            touched.push(pid.to_string());
            if terminal_event(e) {
                closed.push(pid.to_string());
            }
        }
    }

    // The LWW channel, read through the one function that knows how many
    // spellings it has (1158-y3ad). `field:` is ANY field, not just status —
    // the key is misnamed and plan/index.d/README.md says so, and the comment
    // saying so used to sit directly above a read of the misnamed spelling
    // alone. A `fields:`-spelled next_action write was then invisible here,
    // which does NOT silence this pass — it makes it FIRE, because this scan
    // looks for the ABSENCE of a carry-forward. The advisory named a packet
    // whose next_action had in fact been set. (yolanda, 2026-09-13.)
    for s in tillandsias_plan::fragments::lww_entries(doc) {
        {
            let Some(pid) = text(s, "packet_id") else {
                continue;
            };
            match text(s, "field") {
                Some("status")
                    if text(s, "value").is_some_and(tillandsias_plan::is_terminal_status) =>
                {
                    closed.push(pid.to_string());
                }
                Some("next_action") if named(s, "value") => {
                    carried.push(pid.to_string());
                }
                _ => {}
            }
        }
    }

    let mut gaps: Vec<String> = touched
        .into_iter()
        .filter(|pid| !closed.contains(pid) && !carried.contains(pid))
        .collect();
    gaps.sort_unstable();
    gaps.dedup();
    gaps
}

/// ORDER 746-htj9 (dispatch position). The four YAML-reader subcommands are
/// file-local: they read the file named in their argv and NOTHING else — no
/// ledger, no schema, no fragments. Called from the ledger-free fast path in
/// `dispatch_fragment_only`, because the `Ledger::load_with_fragments` below
/// main's big match costs ~220ms of a 227ms invocation, and the litmus
/// runner calls these in a per-file loop where that overhead multiplies into
/// minutes. Measured 2026-08-29 on macuahuitl: yaml-type on a 40-line file,
/// 227ms behind the ledger load; the parse itself is under 5ms.
/// ORDER 1375-8g5t. `hash sha256 <file|->` and `time now --ms|--iso|--rfc3339`:
/// the sha256 tool and the millisecond clock, identical on every platform.
/// `hash sha256` prints the lowercase hex digest alone (no `  -`, no filename:
/// the `cut -d' ' -f1` every caller appends is not needed). `time now --ms` is
/// real milliseconds where BSD `date +%s%3N` has one-second resolution
/// (1279-a7b6). Usage errors exit 2; an unreadable file exits 1.
fn host_verbs_dispatch(subcommand: &str, args: &[String]) {
    use tillandsias_plan::host_verbs;
    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan hash sha256 <file|->  |  tillandsias-plan time now --ms|--iso|--rfc3339"
        );
        std::process::exit(2);
    };
    match (
        subcommand,
        args.get(1).map(String::as_str),
        args.get(2).map(String::as_str),
    ) {
        ("hash", Some("sha256"), Some(src)) if args.len() == 3 => {
            let digest = if src == "-" {
                host_verbs::sha256_hex_reader(std::io::stdin().lock())
            } else {
                std::fs::File::open(src).and_then(host_verbs::sha256_hex_reader)
            };
            match digest {
                Ok(d) => println!("{d}"),
                Err(e) => {
                    eprintln!("hash sha256: {src}: {e}");
                    std::process::exit(1);
                }
            }
        }
        ("time", Some("now"), Some(flag)) if args.len() == 3 => match flag {
            "--ms" => println!("{}", host_verbs::now_ms()),
            "--iso" => println!("{}", host_verbs::now_iso()),
            "--rfc3339" => println!("{}", host_verbs::now_rfc3339()),
            _ => usage(),
        },
        _ => usage(),
    }
}

/// ORDER 1401-bcd7. What `json get --help` / `yaml get --help` print, so a
/// jq-ratchet migration reads the surface instead of probing the binary for it.
/// `{SUB}` is replaced with `json` or `yaml`. Every "refused" line names the
/// reshape that stays inside the subset; scripts/lua/test-json-get-help-names-its-subset.lua
/// pins each line against what the parser actually accepts.
const JSON_QUERY_HELP: &str = "\
usage: tillandsias-plan {SUB} get [flags] <filter> [file...]

A jq SUBSET over {SUB} input. Argument order is jq's, so a call site swaps
`jq` for `tillandsias-plan {SUB} get`. No file, or `-`, reads stdin.

flags:
  -r, --raw-output       print strings without quotes
  -c, --compact-output   one line per result
  -e, --exit-status      exit 1 if the last result is false/null, 4 if none
  -n, --null-input       run the filter once against null; read no input
  -s, --slurp            read every input into one array
  -M                     accepted and ignored (output is never coloured)
  --arg k v              bind $k to the string v
  --argjson k v          bind $k to the JSON value v
  --parse-only           parse the filter and exit (0 in the subset, 3 not)
  -h, --help             this text

supported:
  paths                  .a  .a.b  .[\"x-y\"]  .a[0]  .a[-1]  .[$k]
  iterate                .a[]   keys[]   .o | keys[]
  optional               .a?   .a[]?
  pipe, comma            .a | .b     .a, .b
  alternative            .a // \"default\"
  array construction     [.a[] | .k]
  compare, logic         ==  !=  <  <=  >  >=  and  or  not
  literals               \"str\"  1  true  false  null  $var
  builtins               select(f)  has(k)  length  keys  keys_unsorted
                         type  not  empty  ascii_downcase  tostring

refused (exit 3, `unsupported:<construct>`), and the reshape:
  join(\",\")              -r '.a[]' | paste -sd, -
  \"\\(.a) \\(.b)\"          -r '.a, .b' and assemble the lines in shell
  {a: .a}                one query per field, or the array [.a, .b]
  map(f)                 [.[] | f]
  arithmetic (+ - * / %) compute in shell: $(( ... ))
  if/then/else           select(cond), with // for the default
  . as $v                --arg/--argjson, or two queries
  slices .[1:3]          index .[n], or trim in shell
  @csv @tsv @sh @base64  -r the fields and format in shell
  test split startswith contains ltrimstr
                         -r the string and match with case/grep in shell
  first last             .[0]   .[-1]
  sort unique            -r '.[]' | sort -u
  to_entries values      -r 'keys[]', then .[$k] per key with --arg k
  any                    [.[] | select(cond)] | length > 0
  ..  reduce  def  try   no reshape inside the subset: use a Lua table

exit: 0 ok; 1/4 under -e; 2 usage or unreadable input; 3 parse error or
unsupported; 5 a runtime error in some input (the rest still run).
";

/// ORDER 1375-rn9b. `json get` / `yaml get`: the jq subset, on the binary every
/// gate host already has. Argument order is jq's (flags, filter, files) so a
/// call site swaps `jq` for `tillandsias-plan json get` and nothing else.
///
/// Exit codes are jq's: 0; 1 and 4 under `-e` (last result false/null; no
/// result at all); 2 for usage and unreadable input; 3 for a filter that does
/// not parse — and here also for one outside the subset, printed as
/// `unsupported:<construct>` so the 1375-tsfu ratchet can tell the two apart;
/// 5 when any input raised a runtime error (the remaining inputs still run).
/// `--parse-only` parses and exits, for the ratchet.
///
/// Output is LF on every platform: CRLF from jq.exe was the reason
/// run-litmus-test.sh strips CR, and this closes that class at the source.
fn json_query_dispatch(subcommand: &str, args: &[String]) {
    use std::io::Write as _;
    use tillandsias_plan::json_query;

    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan {subcommand} get [-r] [-c] [-e] [-n] [-s] [--arg k v] \
             [--argjson k v] [--parse-only] <filter> [file...]"
        );
        std::process::exit(2);
    };
    let help = || -> ! {
        print!("{}", JSON_QUERY_HELP.replace("{SUB}", subcommand));
        std::process::exit(0);
    };
    match args.get(1).map(String::as_str) {
        Some("get") => {}
        Some("-h" | "--help") => help(),
        _ => usage(),
    }
    let (mut raw, mut compact, mut exit_status, mut null_input, mut slurp, mut parse_only) =
        (false, false, false, false, false, false);
    let mut opts = json_query::Opts::default();
    let mut positional: Vec<&str> = Vec::new();
    let mut i = 2;
    while i < args.len() {
        let a = args[i].as_str();
        match a {
            "--arg" | "--argjson" => {
                let (Some(k), Some(v)) = (args.get(i + 1), args.get(i + 2)) else {
                    usage();
                };
                let value = if a == "--arg" {
                    serde_json::Value::String(v.clone())
                } else {
                    match serde_json::from_str(v) {
                        Ok(v) => v,
                        Err(e) => {
                            eprintln!("{subcommand} get: --argjson {k}: invalid JSON: {e}");
                            std::process::exit(2);
                        }
                    }
                };
                opts.args.insert(k.clone(), value);
                i += 3;
                continue;
            }
            "--parse-only" => parse_only = true,
            "--help" => help(),
            "--raw-output" => raw = true,
            "--compact-output" => compact = true,
            "--exit-status" => exit_status = true,
            "--null-input" => null_input = true,
            "--slurp" => slurp = true,
            "-" => positional.push(a),
            _ if a.starts_with("--") => usage(),
            _ if a.starts_with('-') && a.len() > 1 && positional.is_empty() => {
                for c in a[1..].chars() {
                    match c {
                        'r' => raw = true,
                        'c' => compact = true,
                        'e' => exit_status = true,
                        'n' => null_input = true,
                        's' => slurp = true,
                        'h' => help(),
                        'M' => {}
                        _ => usage(),
                    }
                }
            }
            _ => positional.push(a),
        }
        i += 1;
    }
    let Some((filter_src, files)) = positional.split_first() else {
        usage();
    };
    let filter = match json_query::parse(filter_src) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(3);
        }
    };
    if parse_only {
        return;
    }
    if let Some(unbound) = filter
        .variables()
        .into_iter()
        .find(|v| !opts.args.contains_key(v))
    {
        eprintln!("parse:0: ${unbound} is not defined");
        std::process::exit(3);
    }

    // Collect every input value, in order, from every source.
    let mut inputs: Vec<serde_json::Value> = Vec::new();
    if !null_input || slurp {
        let sources: Vec<&str> = if files.is_empty() {
            vec!["-"]
        } else {
            files.to_vec()
        };
        for src in sources {
            let text = if src == "-" {
                let mut s = String::new();
                if let Err(e) = std::io::Read::read_to_string(&mut std::io::stdin(), &mut s) {
                    eprintln!("{subcommand} get: cannot read stdin: {e}");
                    std::process::exit(2);
                }
                s
            } else {
                match std::fs::read_to_string(&*tillandsias_plan::lua_predicate::host_path_str(src))
                {
                    Ok(s) => s,
                    Err(e) => {
                        eprintln!("{subcommand} get: cannot read {src}: {e}");
                        std::process::exit(2);
                    }
                }
            };
            if subcommand == "yaml" {
                match serde_yaml::from_str::<serde_yaml::Value>(&text)
                    .map_err(|e| e.to_string())
                    .and_then(|y| serde_json::to_value(y).map_err(|e| e.to_string()))
                {
                    Ok(v) => inputs.push(v),
                    Err(e) => {
                        eprintln!("yaml get: {src}: {e}");
                        std::process::exit(2);
                    }
                }
                continue;
            }
            for v in serde_json::Deserializer::from_str(&text).into_iter::<serde_json::Value>() {
                match v {
                    Ok(v) => inputs.push(v),
                    Err(e) => {
                        eprintln!("json get: {src}: cannot parse input: {e}");
                        std::process::exit(2);
                    }
                }
            }
        }
    }
    if slurp {
        let all = serde_json::Value::Array(std::mem::take(&mut inputs));
        inputs.push(all);
    } else if null_input {
        inputs = vec![serde_json::Value::Null];
    }

    let stdout = std::io::stdout();
    let mut out = std::io::BufWriter::new(stdout.lock());
    let mut last: Option<serde_json::Value> = None;
    let mut failed = false;
    for input in &inputs {
        let mut results = Vec::new();
        let r = json_query::eval_partial(input, &filter, &opts, &mut results);
        for v in results {
            let _ = writeln!(out, "{}", json_query::render(&v, raw, compact));
            last = Some(v);
        }
        if let Err(e) = r {
            let _ = out.flush();
            eprintln!("{e}");
            failed = true;
        }
    }
    let _ = out.flush();
    if failed {
        std::process::exit(5);
    }
    if exit_status {
        match last {
            None => std::process::exit(4),
            Some(serde_json::Value::Null | serde_json::Value::Bool(false)) => std::process::exit(1),
            Some(_) => {}
        }
    }
}

fn yaml_read_dispatch(subcommand: &str, args: &[String]) {
    match subcommand {
        // ORDER 746-htj9. The read half of the everywhere-reader.
        //
        // `validate-yaml` proves a file loads; the gates that caused the
        // 2026-08-15 outage needed to READ something out of it — which is why
        // they reached for yq and ruby in the first place. Shipping only the
        // validator would have left every one of them on its interpreter
        // chain, so this is the subcommand that actually retires them.
        //
        // Deliberately NOT a query language. The production call sites want a
        // dotted path to a sequence of scalars, space-joined — that is the
        // whole shape yq's `.a.b // [] | join(" ")` and the ruby `dig` exprs
        // were computing. A general engine here would be a second yq with our
        // name on it, and the packet asks for one read PATH, not one more tool.
        //
        // A missing key is EMPTY, not an error, matching the `// []` in the yq
        // exprs it replaces: the schema gate distinguishes "loads, vocabulary
        // is empty" from "will not load", and collapsing those two was the
        // 720-24u6 defect.
        "yaml-get" => {
            if args.len() < 3 {
                eprintln!("usage: tillandsias-plan yaml-get <file> <dotted.path>");
                std::process::exit(2);
            }
            let (file, path) = (&args[1], &args[2]);
            let text = match std::fs::read_to_string(file) {
                Ok(t) => t,
                Err(err) => {
                    println!("blocked:yaml-unreadable:{file}: {err}");
                    std::process::exit(1);
                }
            };
            let doc: serde_yaml::Value = match serde_yaml::from_str(&text) {
                Ok(v) => v,
                Err(err) => {
                    println!("blocked:yaml-load-failed:{file}: {err}");
                    std::process::exit(1);
                }
            };
            let mut cur = &doc;
            let mut missing = false;
            // A NUMERIC segment indexes a sequence. Real callers need this:
            // the set-field shapes test reads `status.0.value`, which under the
            // ruby it replaces was `((d["status"] || [])[0] || {})["value"]`.
            // Keys win over indices — a mapping whose key is literally "0" is
            // still reachable — so this only ever ADDS reach.
            for key in path.split('.').filter(|s| !s.is_empty()) {
                let next = cur.get(key).or_else(|| {
                    key.parse::<usize>()
                        .ok()
                        .and_then(|i| cur.as_sequence().and_then(|s| s.get(i)))
                });
                match next {
                    Some(v) => cur = v,
                    None => {
                        missing = true;
                        break;
                    }
                }
            }
            if missing || cur.is_null() {
                println!();
                return;
            }
            match cur {
                serde_yaml::Value::Sequence(items) => {
                    let parts: Vec<String> = items.iter().map(scalar_to_string).collect();
                    println!("{}", parts.join(" "));
                }
                other => println!("{}", scalar_to_string(other)),
            }
        }
        // ORDER 746-htj9. The last thing the trunk's own gate needed yq for.
        //
        // scripts/hooks/pre-push-local-gate.sh validated each pushed fragment
        // with `yq eval '.'` AND `yq eval 'type' == '!!map'`. It had a fallback
        // for hosts without yq — but the fallback could not express the second
        // check, so the map-shape assertion silently existed on some hosts and
        // not others. A gate whose strictness depends on which tools happen to
        // be installed is the same defect this packet is about, one level up.
        //
        // Names are yq's, deliberately: this replaces yq at call sites that
        // already compare against `!!map`, and inventing a new vocabulary would
        // mean editing every comparison for no gain.
        "yaml-type" => {
            if args.len() < 2 {
                eprintln!("usage: tillandsias-plan yaml-type <file>");
                std::process::exit(2);
            }
            let file = &args[1];
            let text = match std::fs::read_to_string(file) {
                Ok(t) => t,
                Err(err) => {
                    println!("blocked:yaml-unreadable:{file}: {err}");
                    std::process::exit(1);
                }
            };
            let doc: serde_yaml::Value = match serde_yaml::from_str(&text) {
                Ok(v) => v,
                Err(err) => {
                    println!("blocked:yaml-load-failed:{file}: {err}");
                    std::process::exit(1);
                }
            };
            let kind = match doc {
                serde_yaml::Value::Mapping(_) => "!!map",
                serde_yaml::Value::Sequence(_) => "!!seq",
                serde_yaml::Value::String(_) => "!!str",
                serde_yaml::Value::Bool(_) => "!!bool",
                serde_yaml::Value::Number(_) => "!!float",
                serde_yaml::Value::Null => "!!null",
                _ => "!!unknown",
            };
            println!("{kind}");
        }
        // ORDER 746-htj9. The bridge for the queries yaml-get refuses to grow
        // into.
        //
        // yaml-get deliberately stopped short of a query language, and the
        // call sites that remained after the first two tranches are exactly
        // the ones that need one: run-litmus-test.sh and local-ci.sh filter
        // litmus-bindings.yaml with `select()` expressions. Growing yaml-get
        // toward them would end at a second yq with our name on it.
        //
        // The availability table above has one more row worth reading: `jq`
        // IS present in all three environments — its only defect is that it
        // cannot read YAML. So the sanctioned rich-read path is composition,
        // not a new engine:
        //
        //     tillandsias-plan yaml-json <file> | jq '<filter>'
        //
        // and the yq filters this retires run under jq VERBATIM, because
        // `yq eval` deliberately mimics jq's language:
        //     .specs[] | select(.status=="active") | .spec_id
        //
        // A document that loads but cannot be represented as JSON (non-string
        // mapping keys are the realistic case) is its own loud verdict, kept
        // distinct from load failure per the 720-24u6 rule.
        "yaml-json" => {
            if args.len() < 2 {
                eprintln!("usage: tillandsias-plan yaml-json <file>");
                std::process::exit(2);
            }
            let file = &args[1];
            let text = match std::fs::read_to_string(file) {
                Ok(t) => t,
                Err(err) => {
                    println!("blocked:yaml-unreadable:{file}: {err}");
                    std::process::exit(1);
                }
            };
            let doc: serde_yaml::Value = match serde_yaml::from_str(&text) {
                Ok(v) => v,
                Err(err) => {
                    println!("blocked:yaml-load-failed:{file}: {err}");
                    std::process::exit(1);
                }
            };
            match serde_json::to_string(&doc) {
                Ok(json) => println!("{json}"),
                Err(err) => {
                    println!("blocked:yaml-json-unrepresentable:{file}: {err}");
                    std::process::exit(1);
                }
            }
        }
        // ORDER 746-htj9. THE YAML READ PATH THAT EXISTS EVERYWHERE.
        //
        // On 2026-08-15 two locally-correct fixes caused two outages in one
        // day, because no YAML interpreter is present in all three
        // environments this repo's gates run in:
        //
        //                     yq        ruby      jq        python3
        //   forge             present   ABSENT    present   FORBIDDEN
        //   host (Silverblue) ABSENT    ABSENT    present   FORBIDDEN
        //   builder toolbox   ABSENT    present   present   FORBIDDEN
        //
        // `jq` is the only tool present everywhere and cannot read YAML. A
        // fallback chain (`try yq, then ruby`) does not fix this: it still
        // leaves an environment with no reader, and every future YAML-reading
        // script has to remember to rewrite the same chain.
        //
        // WHY THIS LIVES ON `tillandsias-plan` AND NOT ON `tillandsias-policy`,
        // which already has an identical `validate-yaml`: availability is the
        // whole point, and only this binary HAS it. `scripts/cycle-preflight.sh`
        // rebuilds `tillandsias-plan` at the top of every cycle, so a pre-push
        // gate can rely on it being current. `tillandsias-policy` is not built
        // by default, and its facade falls through to `cargo run`, which is a
        // multi-minute build in a fresh forge and needs a network the enclave
        // may not give it. A reader that might not be there is the defect, not
        // the fix.
        //
        // serde_yaml also settles order 720-24u6 by construction: the folded
        // ledger carries 231 bare ISO-8601 timestamps, which Ruby's safe_load
        // rejects unless the caller remembers `permitted_classes: [Time, Date]`.
        // Forgetting it made the schema gate report a vocabulary divergence
        // that did not exist. serde_yaml reads them as scalars with nothing to
        // remember.
        //
        // The verdict grammar keeps LOAD FAILURE distinct from every other
        // verdict, which is the 720-24u6 negative control: a file that will not
        // parse must never be reported as anything but unparseable.
        "validate-yaml" => {
            let files = if args.len() > 1 {
                &args[1..]
            } else {
                &args[0..0]
            };
            if files.is_empty() {
                eprintln!("usage: tillandsias-plan validate-yaml <file>...");
                std::process::exit(2);
            }
            let mut failed = false;
            for file in files {
                match std::fs::read_to_string(file) {
                    // ORDER 1117-66qv. serde_yaml loads the EMPTY document as
                    // `Null`, so a zero-byte file (a heredoc that never wrote)
                    // used to answer `ok:yaml-loads` — the strongest verdict
                    // this reader emits, for a file with nothing in it. Empty
                    // is its own verdict, distinct from load failure and from
                    // the valid empty document a writer could mean.
                    Ok(text) if text.trim().is_empty() => {
                        println!("blocked:yaml-empty:{file}: file is empty or whitespace only");
                        failed = true;
                    }
                    Ok(text) => match serde_yaml::from_str::<serde_yaml::Value>(&text) {
                        Ok(_) => println!("ok:yaml-loads:{file}"),
                        Err(err) => {
                            println!("blocked:yaml-load-failed:{file}: {err}");
                            failed = true;
                        }
                    },
                    Err(err) => {
                        println!("blocked:yaml-unreadable:{file}: {err}");
                        failed = true;
                    }
                }
            }
            if failed {
                std::process::exit(1);
            }
        }
        other => unreachable!("yaml_read_dispatch called with {other}"),
    }
}

/// ORDER 1307-kic6. The positional paths of a `fragment-*` subcommand.
///
/// Flags are skipped rather than assumed absent: `fragment-terminal-events`
/// already takes `--live`, and a path list that swallowed it would read a flag
/// as a filename and report it `unreadable`.
fn fragment_arg_paths(args: &[String]) -> Vec<String> {
    args.iter()
        .skip(1)
        .filter(|a| !a.starts_with("--"))
        .cloned()
        .collect()
}

/// ORDER 1307-kic6. One framed line per input file, so a batch NEVER collapses
/// per-file verdicts into one process exit.
///
/// `<status>\t<path>\t<payload>`, where status is `ok`, `unparseable` or
/// `unreadable`. A readable fragment with nothing to report still gets one `ok`
/// line with an empty payload -- that is the difference between "read it, found
/// nothing" and "never read it", which is exactly the distinction 787-f7dh was
/// filed about when empty-stdout-exit-0 meant both.
fn emit_fragment_frame(status: &str, path: &str, payload: &str) {
    println!("{status}\t{path}\t{payload}");
}

/// The misplaced-definition signature, extracted so the single-path and
/// multi-path modes cannot drift. See the arm below for why this shape is the
/// one that matters (812-d45t).
fn fragment_misplaced_ids(doc: &serde_yaml::Value, out: &mut Vec<String>) {
    if let Some(evs) = doc.get("events").and_then(serde_yaml::Value::as_sequence) {
        for e in evs {
            if e.get("event").is_some() {
                continue;
            }
            let looks_like_definition = ["order", "title", "kind", "deliverable"]
                .iter()
                .any(|k| e.get(*k).is_some());
            if !looks_like_definition {
                continue;
            }
            let pid = e
                .get("packet_id")
                .and_then(serde_yaml::Value::as_str)
                .unwrap_or("<no packet_id>");
            out.push(pid.to_string());
        }
    }
}

/// The event-addressing signature (797-qm4t), extracted for the same reason.
fn fragment_event_packet_ids(doc: &serde_yaml::Value, out: &mut Vec<String>) {
    if let Some(pkts) = doc.get("packets").and_then(serde_yaml::Value::as_sequence) {
        for pk in pkts {
            let Some(pid) = pk.get("packet_id").and_then(serde_yaml::Value::as_str) else {
                continue;
            };
            if pk
                .get("events")
                .and_then(serde_yaml::Value::as_sequence)
                .is_some_and(|evs| !evs.is_empty())
            {
                out.push(pid.to_string());
            }
        }
    }
    if let Some(evs) = doc.get("events").and_then(serde_yaml::Value::as_sequence) {
        for e in evs {
            let Some(pid) = e.get("packet_id").and_then(serde_yaml::Value::as_str) else {
                continue;
            };
            if e.get("event").is_some() {
                out.push(pid.to_string());
            }
        }
    }
}

fn dispatch_fragment_only(subcommand: &str, args: &[String]) -> bool {
    match subcommand {
        "experts-probe" => {
            // ORDER 718-ja7g. Which expert TIER is actually live on this host,
            // as one typed line. Replaces both MCP servers each re-deriving
            // reachability from the same three env vars in their own idiom —
            // three derivations that could and did disagree.
            //
            // EXIT CODE IS ADVISORY, NOT A GATE: 0 when every configured tier
            // answers, 1 otherwise. A dev host with no endpoint is a normal,
            // supported state (L0 still answers), so a caller that treats
            // non-zero as "broken" is reading it wrong — the LINE is the
            // answer, the code is a convenience for `if` in shell.
            let timeout = std::time::Duration::from_millis(
                std::env::var("TILLANDSIAS_EXPERTS_PROBE_TIMEOUT_MS")
                    .ok()
                    .and_then(|v| v.parse::<u64>().ok())
                    .unwrap_or(3000),
            );
            let (line, all_ready) = tillandsias_plan::experts_probe::run(timeout);
            println!("{line}");
            if !all_ready {
                std::process::exit(1);
            }
            // This dispatcher's arms return whether they handled the
            // subcommand. experts-probe belongs on this LEDGER-FREE fast path:
            // it reads env and one socket, never folds the plan, and a
            // diagnostic that paid the ledger load to answer "is the endpoint
            // up" would be the slowest tool in the box.
            true
        }
        "corpus-coverage" => {
            // ORDER 810-k8jy. Every file class under a corpus root, and how the
            // indexer treats it. The packet's complaint was not that HCL and
            // PowerShell were missing — it was that their absence was
            // INVISIBLE: `walk_files` returns "no match" for a class nobody
            // considered and for one deliberately declined, and those two
            // silences are identical. UNCLASSIFIED is the difference.
            //
            // Advisory by design. A new file class appearing in the tree is
            // news, not a build break, and redding the gate for it would get
            // the check switched off the first time someone adds a .lock.
            let root = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
            let rows = tillandsias_plan::spec::corpus_coverage(&root);
            let unclassified: Vec<&(String, usize, String)> = rows
                .iter()
                .filter(|(_, _, v)| v.as_str() == "UNCLASSIFIED")
                .collect();
            for (ext, n, verdict) in &rows {
                let short = verdict
                    .split_once(':')
                    .map(|(k, _)| k)
                    .unwrap_or(verdict.as_str());
                println!("{short}\t{n}\t.{ext}");
            }
            if unclassified.is_empty() {
                println!(
                    "ok:corpus-coverage:{} class(es), 0 unclassified",
                    rows.len()
                );
            } else {
                println!(
                    "advisory:corpus-coverage:{} class(es) NEITHER indexed NOR declined — {}",
                    unclassified.len(),
                    unclassified
                        .iter()
                        .map(|(e, n, _)| format!(".{e}({n})"))
                        .collect::<Vec<_>>()
                        .join(" ")
                );
                eprintln!(
                    "A class here is a decision nobody has made yet. Add it to \
                     CORPUS_CODE_EXTS to index it, or to CORPUS_DECLINED with the \
                     reason (spec.rs, order 810-k8jy)."
                );
            }
            // This dispatcher is the LEDGER-FREE fast path and its arms return
            // whether they handled the subcommand. corpus-coverage belongs here
            // rather than in the main match precisely because it walks the
            // filesystem and never folds the plan — the 133ms ledger load would
            // be pure waste (the same reason the fragment-* arms moved here).
            true
        }
        "carry-forward-check-batch" => {
            // ORDER 1500-gu5r. The per-file arm below, over many fragments in ONE
            // process. scripts/check-carry-forward.sh (Lua since 2650-jz8m) used to spawn this binary
            // once per fragment (3,300+): 13 s on yoga, over the preflight door's
            // 5 s deadline. Same parse, same carry_forward_gaps, same verdict per
            // file; the caller reconstructs its counts and messages from these
            // lines, in argument order, so its output is unchanged.
            for path in args.iter().skip(1) {
                let raw = match std::fs::read_to_string(path) {
                    Ok(r) => r,
                    Err(_) => {
                        println!("{path}\tunreadable\t2");
                        continue;
                    }
                };
                match serde_yaml::from_str::<serde_yaml::Value>(&raw) {
                    Ok(doc) => {
                        println!("{path}\tparsed");
                        for id in carry_forward_gaps(&doc) {
                            println!("{path}\tgap\t{id}");
                        }
                    }
                    Err(_) => println!("{path}\tunparseable\t3"),
                }
            }
            true
        }
        "carry-forward-check" => {
            // ORDER 831-ezea. See [`carry_forward_gaps`] for the contract. This
            // arm is IO only: read, parse, print one packet_id per line, exit 0.
            //
            // ADVISORY BY DESIGN — exit 0 even with gaps. Measured 2026-08-19,
            // next_action adoption across the fold is 4.6% of ready rows (65
            // packet-level values in plan/index.yaml). A hard refusal at that
            // adoption would reject essentially every fragment the fleet writes
            // tonight, and a gate that blocks everyone on its first night is
            // switched off within a day. The caller
            // (scripts/lua/check-carry-forward.lua) prints the advisory and exits 0;
            // the promotion threshold is recorded there.
            //
            // Exit 3 on an unparseable fragment, identically to its three
            // siblings: silence from a parser is not evidence of absence
            // (787-f7dh), and "this fragment carries every packet forward" must
            // never be the same answer as "this fragment could not be read".
            const EXIT_FRAGMENT_UNPARSEABLE: i32 = 3;
            let Some(path) = args.get(1) else {
                eprintln!("usage: tillandsias-plan carry-forward-check <fragment.yaml>");
                std::process::exit(2);
            };
            let raw = match std::fs::read_to_string(path) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("error: read {path}: {e}");
                    std::process::exit(2);
                }
            };
            let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                Ok(d) => d,
                Err(e) => {
                    eprintln!(
                        "unparseable:{path}: {e} — the carry-forward pass cannot read this fragment, so any packet it leaves open is UNEXAMINED (831-ezea)"
                    );
                    std::process::exit(EXIT_FRAGMENT_UNPARSEABLE);
                }
            };
            for id in carry_forward_gaps(&doc) {
                emit(&id);
            }
            true
        }
        "fragment-misplaced-definitions" => {
            // ORDER 812-d45t. A PACKET DEFINITION written under the top-level
            // `events:` key instead of `packets:` is accepted by every gate and
            // then dropped entirely. Measured 2026-08-18: a closure fragment
            // filed three follow-up packets that way; `./build.sh --check` was
            // rc=0, the fragment's own status transition folded correctly, and
            // all three packets simply did not exist. The author found it only
            // by asking for the packets back afterwards.
            //
            // It is a different hole from 797-qm4t. There the packet_id named
            // nothing; here the entry is a well-formed definition sitting under
            // the wrong key, so no packet_id is even claimed — the
            // unknown-packet check cannot see it, and neither can the
            // terminal-event or status-block checks, because it declares
            // neither.
            //
            // THE SIGNATURE IS UNAMBIGUOUS: an entry under `events:` that has
            // NO `event:` key but DOES carry definition fields (order, title,
            // kind, deliverable). A real event entry always nests `event:`; a
            // real definition never appears here. Requiring a definition field
            // rather than merely "no event key" keeps a malformed-but-intended
            // event from being reported as a lost packet.
            const EXIT_FRAGMENT_UNPARSEABLE: i32 = 3;
            let paths = fragment_arg_paths(args);
            if paths.is_empty() {
                eprintln!(
                    "usage: tillandsias-plan fragment-misplaced-definitions <fragment.yaml>..."
                );
                std::process::exit(2);
            }
            // ORDER 1307-kic6. MULTI-PATH MODE, AND IT NEVER COLLAPSES A
            // VERDICT. check-fragment-status-loss.lua called this once per
            // fragment; on a host where a process spawn costs 134 ms that is
            // 1302 spawns for one of three passes. Handed every path at once it
            // is ONE spawn -- but only if a bad fragment among good ones is
            // still named individually, which is what the framed output is for.
            // Collapsing 1302 answers into one exit code would turn a
            // parse-error detector into a silent pass, which is the failure the
            // caller's own comment forbids ("checking NOTHING is not [acceptable]").
            let framed = paths.len() > 1 || args.iter().any(|a| a == "--files");
            let mut ids: Vec<String> = Vec::new();
            for path in &paths {
                let path = path.as_str();
                let raw = match std::fs::read_to_string(path) {
                    Ok(r) => r,
                    Err(e) => {
                        if framed {
                            emit_fragment_frame("unreadable", path, &format!("read {path}: {e}"));
                            continue;
                        }
                        eprintln!("error: read {path}: {e}");
                        std::process::exit(2);
                    }
                };
                let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                    Ok(d) => d,
                    Err(e) => {
                        let why = format!(
                            "{e} — the misplaced-definition pass cannot read this fragment, so any packet it drops is UNEXAMINED (812-d45t)"
                        );
                        if framed {
                            emit_fragment_frame("unparseable", path, &why);
                            continue;
                        }
                        eprintln!("unparseable:{path}: {why}");
                        std::process::exit(EXIT_FRAGMENT_UNPARSEABLE);
                    }
                };
                let mut file_ids: Vec<String> = Vec::new();
                fragment_misplaced_ids(&doc, &mut file_ids);
                file_ids.sort_unstable();
                file_ids.dedup();
                if framed {
                    if file_ids.is_empty() {
                        emit_fragment_frame("ok", path, "");
                    } else {
                        for id in &file_ids {
                            emit_fragment_frame("ok", path, id);
                        }
                    }
                } else {
                    ids.extend(file_ids);
                }
            }
            if framed {
                return true;
            }
            ids.sort_unstable();
            ids.dedup();
            for id in ids {
                emit(&id);
            }
            true
        }
        "fragment-event-packets" => {
            // ORDER 797-qm4t. Sibling of fragment-terminal-events, and the reason
            // it exists is a loss I caused and then measured.
            //
            // The unknown-packet_id checks added on the status and terminal-event
            // channels close the cases where a fragment CLAIMS a closure. They
            // cannot see a NON-TERMINAL event — `note`, `progress`, `filed` —
            // addressed to a packet_id the fold has never heard of. That event is
            // dropped in total silence: the fold ignores it, the loss guard skips
            // it, and every validator still answers ok.
            //
            // Measured 2026-08-17: fragment 20260817t184639z carried a `note`
            // event with the full GPU-passthrough measurements for order 406,
            // addressed to `inference-gpu-passthrough-fat-host-thinnest-rung` —
            // a plausible id I invented rather than asked for. The real one is
            // `inference-cuda-bringup-fat-host`. The note is on disk, is not in
            // the fold, and is not on 406. Nothing reported it; the guard said
            // ok:no-fragment-status-loss over a corpus containing it.
            //
            // Prints EVERY packet_id an events block addresses, whatever the type
            // (sorted, deduplicated), so the caller can ask the one question this
            // subcommand exists for: does the fold know this packet at all. Same
            // parse and the same exit 3 on an unparseable fragment, because
            // silence from a parser is not evidence of absence (787-f7dh).
            const EXIT_FRAGMENT_UNPARSEABLE: i32 = 3;
            let paths = fragment_arg_paths(args);
            if paths.is_empty() {
                eprintln!("usage: tillandsias-plan fragment-event-packets <fragment.yaml>...");
                std::process::exit(2);
            }
            // ORDER 1307-kic6. Multi-path mode; see fragment-misplaced-definitions
            // above for why the output is framed per file rather than collapsed.
            let framed = paths.len() > 1 || args.iter().any(|a| a == "--files");
            let mut ids: Vec<String> = Vec::new();
            for path in &paths {
                let path = path.as_str();
                let raw = match std::fs::read_to_string(path) {
                    Ok(r) => r,
                    Err(e) => {
                        if framed {
                            emit_fragment_frame("unreadable", path, &format!("read {path}: {e}"));
                            continue;
                        }
                        eprintln!("error: read {path}: {e}");
                        std::process::exit(2);
                    }
                };
                let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                    Ok(d) => d,
                    Err(e) => {
                        let why = format!(
                            "{e} — the unknown-packet pass cannot read this fragment, so any event it addresses is UNEXAMINED (797-qm4t)"
                        );
                        if framed {
                            emit_fragment_frame("unparseable", path, &why);
                            continue;
                        }
                        eprintln!("unparseable:{path}: {why}");
                        std::process::exit(EXIT_FRAGMENT_UNPARSEABLE);
                    }
                };
                let mut file_ids: Vec<String> = Vec::new();
                fragment_event_packet_ids(&doc, &mut file_ids);
                file_ids.sort_unstable();
                file_ids.dedup();
                if framed {
                    if file_ids.is_empty() {
                        emit_fragment_frame("ok", path, "");
                    } else {
                        for id in &file_ids {
                            emit_fragment_frame("ok", path, id);
                        }
                    }
                } else {
                    ids.extend(file_ids);
                }
            }
            if framed {
                return true;
            }
            ids.sort_unstable();
            ids.dedup();
            for id in ids {
                emit(&id);
            }
            true
        }
        "fragment-terminal-events" => {
            // ORDER 752-pst5. The closure-event pass of check-fragment-status-loss.lua
            // reads every fragment in plan/index.d and asks, per packet: does its
            // events block DECLARE a terminal `completed` event? The shell's old
            // answer was a line-grep with ad-hoc resets, and it could not tell an
            // event declaration from PROSE that quotes the marker inside a block
            // scalar — it invented a completion for packet 751-i9mb whose real
            // event was `type: filed` (752-pst5). A YAML parse bounds attribution
            // to the actual events block, so no indent heuristic can silently
            // disable or widen the check.
            //
            // Prints one packet_id per line (sorted, deduplicated), nothing else
            // on stdout, exit 0.
            //
            // ORDER 787-f7dh. An unparseable fragment used to `return` here —
            // a stderr note and exit 0, on the reasoning that parse failures
            // are the sibling added-fragments-parse gate's job. That made
            // "this fragment declares no terminal events" and "this fragment
            // could not be read" the SAME answer to the caller: empty stdout,
            // exit 0. The caller (check-fragment-status-loss.lua) additionally
            // sent stderr to /dev/null, so the note reached nobody and a
            // fragment carrying an undelivered closure passed the gate green.
            // Found when the 785-sqe6 fixture wrote `": "` into a summary,
            // silently invalidating its own YAML.
            //
            // The delegation was also an ASSUMPTION rather than a guarantee:
            // added-fragments-parse is DIFF-SCOPED (698-7n6q), so a malformed
            // fragment arriving by merge, hand edit, sibling branch, or one
            // already present before that gate landed is never seen by it.
            // Exit 3 makes the two cases distinguishable at the point of use;
            // silence from a parser is not evidence of absence.
            const EXIT_FRAGMENT_UNPARSEABLE: i32 = 3;
            let paths = fragment_arg_paths(args);
            if paths.is_empty() {
                eprintln!(
                    "usage: tillandsias-plan fragment-terminal-events <fragment.yaml>... [--live]"
                );
                std::process::exit(2);
            }
            // ORDER 1307-kic6. MULTI-PATH MODE, AND THE PER-FILE VERDICT IS THE
            // WHOLE POINT HERE. This subcommand's EXIT CODE is how
            // check-fragment-status-loss.lua detects an unparseable fragment --
            // 787-f7dh exists because "declares no terminal events" and "could
            // not be read" were once the same answer. Batching 1302 fragments
            // into one process must therefore NOT collapse 1302 verdicts into
            // one exit code, so framed mode reports each file's verdict on
            // stdout and an unparseable fragment among good ones is still named
            // by name. Single-path callers keep the old exit codes exactly.
            let framed = paths.len() > 1 || args.iter().any(|a| a == "--files");
            for path in &paths {
                let path = path.as_str();
                let raw = match std::fs::read_to_string(path) {
                    Ok(r) => r,
                    Err(e) => {
                        if framed {
                            emit_fragment_frame("unreadable", path, &format!("read {path}: {e}"));
                            continue;
                        }
                        eprintln!("error: read {path}: {e}");
                        std::process::exit(2);
                    }
                };
                let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                    Ok(d) => d,
                    Err(e) => {
                        let why = format!(
                            "{e} — the closure-event pass cannot read this fragment, so any terminal event it declares is UNEXAMINED (787-f7dh)"
                        );
                        if framed {
                            emit_fragment_frame("unparseable", path, &why);
                            continue;
                        }
                        eprintln!("unparseable:{path}: {why}");
                        std::process::exit(EXIT_FRAGMENT_UNPARSEABLE);
                    }
                };
                // A `declares` entry: the event carries `type: completed`, or nests
                // `event: completed` / `event: {type: completed}` (the shapes the old
                // awk reached via `/type: completed/ || /event: completed/`).
                let declares_terminal = |event: &serde_yaml::Value| -> bool {
                    if event.get("type").and_then(serde_yaml::Value::as_str) == Some("completed") {
                        return true;
                    }
                    if let Some(inner) = event.get("event")
                        && (inner.as_str() == Some("completed")
                            || inner.get("type").and_then(serde_yaml::Value::as_str)
                                == Some("completed"))
                    {
                        return true;
                    }
                    false
                };
                // ORDER 751-i9mb. Packets do not only live at `doc["packets"]`.
                // Compaction folds every fragment INTO plan/index.yaml, where they
                // live at `plan_index.steps[]` — so this subcommand, pointed at the
                // base ledger, parsed all 3.4MB and printed NOTHING with exit 0.
                // Empty-and-zero is indistinguishable from "declares no terminal
                // events", so a checker built on that answer reports clean on a
                // ledger it never examined: this guard's OWN failure class
                // (785-sqe6, 787-f7dh), and the mechanical reason packet 532 sat
                // claimable with its exit criterion already green while
                // `./build.sh --check` printed ok:no-fragment-status-loss.
                //
                // The walk stops descending at any mapping carrying `packet_id` —
                // the same rule the fold itself uses — so it is shape-independent
                // by construction and a future ledger layout cannot silently
                // re-blind it. Fragments (top-level `packets:`) and the base
                // (`plan_index.steps[]`) both fall out of the one rule.
                fn collect_packet_nodes(v: &serde_yaml::Value, out: &mut Vec<serde_yaml::Value>) {
                    if v.get("packet_id").is_some() {
                        out.push(v.clone());
                        return;
                    }
                    if let Some(map) = v.as_mapping() {
                        for (_k, val) in map {
                            collect_packet_nodes(val, out);
                        }
                    } else if let Some(seq) = v.as_sequence() {
                        for item in seq {
                            collect_packet_nodes(item, out);
                        }
                    }
                }

                // ORDER 751-i9mb. `--live` additionally applies the WITHDRAWAL rule:
                // a closure that a later `falsified` event retracted is not a live
                // declaration. Opt-in, so the existing gate's syntactic question —
                // "does this events block DECLARE a terminal event?" — is unchanged
                // and its callers keep their exact semantics. The advisory base pass
                // asks the different, semantic question, and the packet requires the
                // negative control: "a packet ... whose closure was later falsified"
                // must NOT be flagged.
                //
                // Timestamps are ISO-8601 Zulu, which orders correctly under plain
                // lexicographic comparison; an event with no ts sorts as empty and
                // therefore never wins against a stamped one.
                let live_only = args.iter().any(|a| a == "--live");
                let event_ts = |e: &serde_yaml::Value| -> String {
                    e.get("ts")
                        .and_then(serde_yaml::Value::as_str)
                        .or_else(|| e.get("event").and_then(|i| i.get("ts")?.as_str()))
                        .unwrap_or("")
                        .to_string()
                };
                let declares_falsified = |event: &serde_yaml::Value| -> bool {
                    if event.get("type").and_then(serde_yaml::Value::as_str) == Some("falsified") {
                        return true;
                    }
                    if let Some(inner) = event.get("event")
                        && (inner.as_str() == Some("falsified")
                            || inner.get("type").and_then(serde_yaml::Value::as_str)
                                == Some("falsified"))
                    {
                        return true;
                    }
                    false
                };

                let mut ids: Vec<String> = Vec::new();
                // Inline: a node carrying packet_id and events: [{type: completed}],
                // at ANY depth.
                let mut packet_nodes: Vec<serde_yaml::Value> = Vec::new();
                collect_packet_nodes(&doc, &mut packet_nodes);
                for p in &packet_nodes {
                    let Some(pid) = p.get("packet_id").and_then(serde_yaml::Value::as_str) else {
                        continue;
                    };
                    let Some(evs) = p.get("events").and_then(serde_yaml::Value::as_sequence) else {
                        continue;
                    };
                    if !evs.iter().any(declares_terminal) {
                        continue;
                    }
                    if live_only {
                        let newest_closure = evs
                            .iter()
                            .filter(|e| declares_terminal(e))
                            .map(event_ts)
                            .max()
                            .unwrap_or_default();
                        let newest_withdrawal = evs
                            .iter()
                            .filter(|e| declares_falsified(e))
                            .map(event_ts)
                            .max()
                            .unwrap_or_default();
                        // A withdrawal only counts when it POSTDATES the closure it
                        // retracts; a later re-closure wins again.
                        if !newest_withdrawal.is_empty() && newest_withdrawal > newest_closure {
                            continue;
                        }
                    }
                    ids.push(pid.to_string());
                }
                // Top-level: events: [{packet_id, event: {type: completed, ...}}]
                if let Some(evs) = doc.get("events").and_then(serde_yaml::Value::as_sequence) {
                    for e in evs {
                        let Some(pid) = e.get("packet_id").and_then(serde_yaml::Value::as_str)
                        else {
                            continue;
                        };
                        if e.get("event").is_some_and(declares_terminal) {
                            ids.push(pid.to_string());
                        }
                    }
                }
                ids.sort_unstable();
                ids.dedup();
                if framed {
                    if ids.is_empty() {
                        emit_fragment_frame("ok", path, "");
                    } else {
                        for id in &ids {
                            emit_fragment_frame("ok", path, id);
                        }
                    }
                } else {
                    for id in ids {
                        emit(&id);
                    }
                }
            }
            true
        }
        // ORDER 746-htj9 (perf). The YAML readers are file-local and belong on
        // this ledger-free path: the litmus runner calls them per test file,
        // and the ledger load below main's dispatch costs ~220ms per call that
        // these subcommands never use.
        "yaml-get" | "yaml-type" | "yaml-json" | "validate-yaml" => {
            yaml_read_dispatch(subcommand, args);
            true
        }
        // ORDER 1375-rn9b. File-local like the yaml readers: no ledger load.
        "json" | "yaml" => {
            json_query_dispatch(subcommand, args);
            true
        }
        // ORDER 1375-8g5t. File-local too: no ledger load.
        "hash" | "time" => {
            host_verbs_dispatch(subcommand, args);
            true
        }
        _ => false,
    }
}

/// Run a Lua script or snippet with the embedded, tillandsias-managed Lua 5.4 runtime.
/// 1384-bp6t. The chunk's RETURN VALUES are printed, one per line: the
/// Cacheable class has no `print` (1367-upz6 keeps it out of the pure
/// allow-list), so a pure script's only output channel is what it returns.
/// A script that returns nothing (the archiver) prints nothing, as before.
fn print_lua_returns(vals: mlua::MultiValue) {
    for v in vals {
        match v {
            mlua::Value::Nil => println!("nil"),
            mlua::Value::Boolean(b) => println!("{b}"),
            mlua::Value::Integer(i) => println!("{i}"),
            mlua::Value::Number(n) => println!("{n}"),
            mlua::Value::String(s) => println!("{}", s.to_string_lossy()),
            other => println!("{}", other.type_name()),
        }
    }
}

/// ORDER 1393-aa7v: put the C runtime's stdout in BINARY mode on Windows.
///
/// Lua's `print` and `io.write` write through C stdio, and on Windows the CRT
/// opens stdout in TEXT mode, which turns every "\n" into "\r\n". So one script
/// printed different bytes per platform (measured: "nil\ttrue\r\n" on native
/// Windows against "nil\ttrue\n" on Linux), against the determinism rule that
/// a script is one byte stream everywhere (1384-bp6t). Binary mode is a no-op
/// for Rust's own writers, which go to the handle directly, so println! output
/// was always LF and still is.
#[cfg(windows)]
fn lua_stdout_binary_mode() {
    unsafe extern "C" {
        fn _setmode(fd: i32, mode: i32) -> i32;
    }
    const STDOUT_FD: i32 = 1;
    const O_BINARY: i32 = 0x8000;
    // SAFETY: _setmode on the process's own stdout descriptor; a failure
    // (-1, e.g. no stdout) leaves the mode unchanged and is harmless.
    unsafe {
        _setmode(STDOUT_FD, O_BINARY);
    }
}

#[cfg(not(windows))]
fn lua_stdout_binary_mode() {}

fn run_lua_cli(args: &[String]) {
    if args.is_empty() {
        eprintln!("usage: tillandsias-plan lua <script.lua | -e code> [args...]");
        std::process::exit(2);
    }
    lua_stdout_binary_mode();

    if std::env::var_os("TILLANDSIAS_PLAN_BIN").is_none()
        && let Ok(exe) = std::env::current_exe()
    {
        unsafe {
            std::env::set_var("TILLANDSIAS_PLAN_BIN", exe);
        }
    }

    // 1375-btuf. SANDBOXED BY DEFAULT: the predicate bridge's Observing
    // environment plus lua_std (json/yaml/hash/path/time, fs.read rooted at
    // the repo, sh.run{argv}), with os.execute/io.popen/os.getenv gone.
    // `--class cacheable` builds the pure environment, so an author can prove
    // a predicate is pure before registering it. `--unsandboxed` is the NAMED
    // opt-in to a raw mlua::Lua::new(); its only callers live in
    // scripts/archive-plan-packets.sh (coordinator ruling 2026-09-26, pinned
    // by tests/lua_std.rs) until that archiver is ported onto the std API.
    let mut args: &[String] = args;
    let mut unsandboxed = false;
    let mut class = tillandsias_plan::lua_predicate::PredicateClass::Observing;
    loop {
        match args.first().map(String::as_str) {
            Some("--unsandboxed") => {
                unsandboxed = true;
                args = &args[1..];
            }
            Some("--class") => {
                class = match args.get(1).map(String::as_str) {
                    Some("cacheable") => tillandsias_plan::lua_predicate::PredicateClass::Cacheable,
                    Some("observing") => tillandsias_plan::lua_predicate::PredicateClass::Observing,
                    other => {
                        eprintln!("error: --class expects cacheable|observing, got {other:?}");
                        std::process::exit(2);
                    }
                };
                args = &args[2..];
            }
            _ => break,
        }
    }
    if args.is_empty() {
        eprintln!(
            "usage: tillandsias-plan lua [--class cacheable|observing | --unsandboxed] <script.lua | -e code> [args...]"
        );
        std::process::exit(2);
    }
    let lua = if unsandboxed {
        mlua::Lua::new()
    } else {
        match tillandsias_plan::lua_predicate::build_environment(class) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("error: failed to build the Lua environment: {e}");
                std::process::exit(1);
            }
        }
    };

    if args[0] == "-e" {
        if args.len() < 2 {
            eprintln!("error: -e requires a code argument");
            std::process::exit(2);
        }
        let code = &args[1];
        let arg_table = match lua.create_table() {
            Ok(t) => t,
            Err(e) => {
                eprintln!("error: failed to create Lua arg table: {e}");
                std::process::exit(1);
            }
        };
        let _ = arg_table.set(-1, "tillandsias-plan");
        let _ = arg_table.set(0, "-e");
        for (i, a) in args[2..].iter().enumerate() {
            let _ = arg_table.set((i + 1) as i64, a.as_str());
        }
        let _ = lua.globals().set("arg", arg_table);

        if let Err(e) = lua
            .load(code)
            .set_name("=(command line)")
            .eval::<mlua::MultiValue>()
            .map(print_lua_returns)
        {
            eprintln!("lua error: {e}");
            std::process::exit(1);
        }
        return;
    }

    let script_path = &args[0];
    let script_source = match std::fs::read_to_string(script_path) {
        Ok(s) => {
            if s.starts_with("#!") {
                if let Some(pos) = s.find('\n') {
                    format!("--{}", &s[2..pos]) + &s[pos..]
                } else {
                    String::new()
                }
            } else {
                s
            }
        }
        Err(e) => {
            eprintln!("error: read {script_path}: {e}");
            std::process::exit(1);
        }
    };

    let arg_table = match lua.create_table() {
        Ok(t) => t,
        Err(e) => {
            eprintln!("error: failed to create Lua arg table: {e}");
            std::process::exit(1);
        }
    };
    let _ = arg_table.set(-1, "tillandsias-plan");
    let _ = arg_table.set(0, script_path.as_str());
    for (i, a) in args[1..].iter().enumerate() {
        let _ = arg_table.set((i + 1) as i64, a.as_str());
    }
    let _ = lua.globals().set("arg", arg_table);

    if let Err(e) = lua
        .load(&script_source)
        .set_name(script_path)
        .eval::<mlua::MultiValue>()
        .map(print_lua_returns)
    {
        eprintln!("lua error: {e}");
        std::process::exit(1);
    }
}

/// ORDER 1252-hsrz. The predicate CLI entrypoint: evaluate a Lua predicate against
/// an uncommitted spec without recompiling the host binary.
fn run_predicate_cli(args: &[String]) {
    if args.is_empty() {
        eprintln!(
            "usage: tillandsias-plan predicate <script.lua> [arg] [--class cacheable|observing] [--name fn_name]"
        );
        std::process::exit(2);
    }

    let mut file_path: Option<PathBuf> = None;
    let mut arg: Option<String> = None;
    // Cacheable by DEFAULT (review of 1367-q9yc): the shell and the clock are an
    // explicit opt-in (`--class observing`), never what a bare call gets.
    let mut class = tillandsias_plan::lua_predicate::PredicateClass::Cacheable;
    let mut func_name: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--file" if i + 1 < args.len() => {
                file_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--class" if i + 1 < args.len() => {
                match args[i + 1].as_str() {
                    "cacheable" => {
                        class = tillandsias_plan::lua_predicate::PredicateClass::Cacheable
                    }
                    "observing" => {
                        class = tillandsias_plan::lua_predicate::PredicateClass::Observing
                    }
                    other => {
                        eprintln!(
                            "error: unknown predicate class: {other} (expected cacheable or observing)"
                        );
                        std::process::exit(2);
                    }
                }
                i += 2;
            }
            "--name" if i + 1 < args.len() => {
                func_name = Some(args[i + 1].clone());
                i += 2;
            }
            "--arg" if i + 1 < args.len() => {
                arg = Some(args[i + 1].clone());
                i += 2;
            }
            other if other.starts_with("--") => {
                eprintln!("error: unrecognized option '{other}'");
                std::process::exit(2);
            }
            other => {
                if file_path.is_none() {
                    file_path = Some(PathBuf::from(other));
                } else if arg.is_none() {
                    arg = Some(other.to_string());
                } else {
                    eprintln!("error: unexpected argument '{other}'");
                    std::process::exit(2);
                }
                i += 1;
            }
        }
    }

    let Some(path) = file_path else {
        eprintln!("error: missing predicate script file");
        std::process::exit(2);
    };

    if !path.exists() {
        eprintln!("error: predicate file '{}' does not exist", path.display());
        std::process::exit(1);
    }

    let name = func_name.unwrap_or_else(|| {
        path.file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("predicate")
            .to_string()
    });

    let arg_str = arg.unwrap_or_default();

    let mut reg = tillandsias_plan::lua_predicate::PredicateRegistry::new();
    if let Err(e) = reg.register_file(&name, class, &path) {
        eprintln!("error: failed to load predicate: {e}");
        std::process::exit(1);
    }

    match reg.eval(&name, &arg_str) {
        Ok(true) => {
            println!("PASS");
            std::process::exit(0);
        }
        Ok(false) => {
            println!("FAIL");
            std::process::exit(1);
        }
        Err(e) => {
            eprintln!("error: predicate failed: {e}");
            std::process::exit(1);
        }
    }
}

/// Order 3001-ff4f: `roles check [--root D]`, and 3001-bef6: `roles render
/// --harness H --facts FILE [--root D]`. Exit 0 for a valid or absent file, 1
/// for a refused one, 2 for usage or unusable facts. `render` prints JSON, and
/// the launch notes on stderr.
fn run_roles(args: &[String]) -> ! {
    use tillandsias_plan::{agent_roles, agent_roles_render};
    let here = || {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        tillandsias_plan::branch_discipline::find_root(&cwd).unwrap_or(cwd)
    };
    let fail = |why: &str| -> ! {
        eprintln!("{why}");
        std::process::exit(2);
    };
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let (args, root) = match args[..] {
        [ref rest @ .., "--root", root] => (rest.to_vec(), PathBuf::from(root)),
        _ => (args, here()),
    };
    match args[..] {
        ["check"] => {
            let (out, code) = agent_roles::check(&root);
            print!("{out}");
            std::process::exit(code);
        }
        ["render", "--harness", harness, "--facts", file] => {
            let facts = std::fs::read_to_string(file)
                .map_err(|e| format!("facts: {file}: {e}"))
                .and_then(|t| agent_roles_render::Facts::parse(&t, harness))
                .unwrap_or_else(|why| fail(&why));
            let roles = match agent_roles::load(&root) {
                Ok(roles) => roles.unwrap_or_default(),
                Err(refusal) => {
                    eprintln!("{refusal}");
                    std::process::exit(1);
                }
            };
            let Some(r) = agent_roles_render::render(&roles, harness, &facts) else {
                fail(&format!("unknown harness: {harness}"));
            };
            for note in &r.notes {
                eprintln!("{note}");
            }
            println!("{}", r.value);
            std::process::exit(0);
        }
        _ => fail(
            "usage: tillandsias-plan roles check [--root D]\n       \
             tillandsias-plan roles render --harness H --facts FILE [--root D]",
        ),
    }
}

/// ORDER 1443-w79y — `discipline show [--json] | target --platform <p> |
/// check-ref <ref>`, each accepting `--root <dir>` and `--seed <path>`.
/// Every answer names its source, level and the rule's enforcement. Exit 0
/// on every answer except a check-ref the seed REFUSES (exit 1); 2 on usage.
/// ORDER 1443-isrk. `policy eval [--host-kind k] [--regime r] [--caller c]
/// [--cwd d] [--root dir] [--seed path] -- <argv...>` and `policy show`.
///
/// eval: the verdict token on stdout; for a deny or consent, `  why:` and
/// `  remedy:` on stderr. Exit 0 allow, 1 deny, 4 consent, 2 usage. A refused
/// seed is named on stderr (`refused:policy-seed:<reason>`) and the answer
/// comes from the floor alone.
/// ORDER 1443-8pur — `tillandsias-plan run [--cwd P] [--env K=V]…
/// [--timeout-ms N] [--capture-bytes N] [--stdin-file F] -- <argv…>`.
///
/// The policy decides on argv before anything spawns. In this (plain) form the
/// child's stdout and stderr pass through byte for byte and the verb exits with
/// the child's code: 124 for a deadline, 128+N for signal N, 127 when the
/// program could not be started. A refusal prints refused:policy:<rule> (or
/// consent:policy:<class>) with why:/remedy: on stderr and exits 1 (deny) or 4
/// (consent); no child was spawned. A clipped capture is named on stderr.
fn run_run_verb(args: &[String]) -> ! {
    use tillandsias_plan::run_verb as rv;
    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan run [--json] [--caller run|mcp] [--cwd P] [--env K=V]… [--env-profile NAME]… [--env-inherit NAME]… [--timeout-ms N] [--capture-bytes N] [--stdin-file F] -- <argv…>\n\
             \x20 argv is argv: there is no command-string form and no --shell.\n\
             \x20 --json prints one object (run_id,status,code,signal,ok,stdout,stderr,truncated,wall_ms,argv,policy) and\n\
             \x20 exits 0 whenever a child ran, 1 for a policy refusal, 4 for consent, 2 for usage.\n\
             \x20 WITHOUT --json the verb mirrors the child's exit code, so a refusal (1) and a child's own exit 1\n\
             \x20 cannot be told apart by the code: a caller that must tell them apart uses --json.\n\
             \x20 --timeout-ms defaults to 300000 (300 s); a long run (a full gate) MUST pass its own, or 0 for none.\n\
             \x20 The child env is scrubbed: passed (when set) PATH HOME TMPDIR CARGO_TARGET_DIR XDG_RUNTIME_DIR\n\
             \x20 DBUS_SESSION_BUS_ADDRESS TILLANDSIAS_*; fixed LC_ALL=C LANG=C TZ=UTC; all else dropped (use --env K=V).\n\
             \x20 --env-profile NAME / --env-inherit NAME pass named caller variables (child_env::ENV_INHERIT_PROFILES);\n\
             \x20 a class-A name (loader, shell-init, program-naming, credential-shape) is refused declared or per call.\n\
             \x20 --caller names the door in the audit log: run (default) or mcp (project-info run_command).\n\
             \x20 A child the verb kills (the deadline) is timed_out on every locus. {}: on Windows a child\n\
             \x20 killed from OUTSIDE (MSYS kill) reads as exited with the MSYS code (2304 for SIGKILL), undecoded.",
            rv::WINDOWS_EXTERNAL_KILL_LIMIT
        );
        std::process::exit(2);
    };
    let mut spec = rv::RunSpec::new(Vec::new());
    let mut env_profiles: Vec<String> = Vec::new();
    let mut env_inherit: Vec<String> = Vec::new();
    let mut json = false;
    let mut caller = "run";
    let mut i = 0;
    let mut saw_dd = false;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--" {
            if !spec.argv.is_empty() && i + 1 < args.len() {
                eprintln!("error: argv came from --argv-json; do not also pass it after --");
                std::process::exit(2);
            }
            if spec.argv.is_empty() {
                spec.argv = args[i + 1..].to_vec();
            }
            saw_dd = true;
            break;
        }
        if a == "--json" {
            json = true;
            i += 1;
            continue;
        }
        // Slice 3: `--argv-json -` reads argv as a JSON array of strings on
        // stdin, so NO argument is on the command line for MSYS or wsl.exe to
        // convert (1425-8wir's `\.` → `/.`, the smoke-e2e poweroff).
        if a == "--argv-json" {
            if args.get(i + 1).map(String::as_str) != Some("-") {
                eprintln!("error: --argv-json takes `-` (the array is read from stdin)");
                std::process::exit(2);
            }
            let mut input = String::new();
            let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut input);
            let parsed: Result<Vec<String>, _> = serde_json::from_str(&input);
            match parsed {
                Ok(v) if !v.is_empty() => spec.argv = v,
                _ => {
                    eprintln!(
                        "error: --argv-json - expects a non-empty JSON array of strings on stdin, e.g. [\"git\",\"status\"]"
                    );
                    std::process::exit(2);
                }
            }
            saw_dd = true;
            i += 2;
            continue;
        }
        let Some(v) = args.get(i + 1) else { usage() };
        match a {
            // The door's name in the audit (1443-r4cj ruling): a CLOSED set, so no
            // caller can pass as the Bash bridge (pretooluse) whose count retires it.
            "--caller" => match v.as_str() {
                "run" => caller = "run",
                "mcp" => caller = "mcp",
                _ => usage(),
            },
            "--cwd" => spec.cwd = Some(PathBuf::from(v)),
            // ORDER 2031-dwwy: the declared inherit layer, the same table and
            // hard block as a script header's @env-profile / @env-inherit.
            "--env-profile" => env_profiles.push(v.to_string()),
            "--env-inherit" => env_inherit.push(v.to_string()),
            "--env" => {
                let Some((k, val)) = v.split_once('=') else {
                    usage()
                };
                if k.is_empty() {
                    usage();
                }
                spec.env.push((k.to_string(), val.to_string()));
            }
            "--timeout-ms" => spec.timeout_ms = v.parse().unwrap_or_else(|_| usage()),
            "--capture-bytes" => {
                let n: usize = v.parse().unwrap_or_else(|_| usage());
                if n == 0 {
                    usage();
                }
                spec.capture_bytes = Some(n);
            }
            "--stdin-file" => match std::fs::read(v) {
                Ok(b) => spec.stdin = Some(b),
                Err(e) => {
                    eprintln!("error: --stdin-file {v}: {e}");
                    std::process::exit(2);
                }
            },
            _ => usage(),
        }
        i += 2;
    }
    if !saw_dd || spec.argv.is_empty() {
        usage();
    }
    let outcome = match tillandsias_plan::child_env::Declared::validate(&env_profiles, &env_inherit)
    {
        Ok((declared, notes)) => {
            for n in notes {
                eprintln!("{n}");
            }
            spec.declared = declared;
            rv::execute(&spec, caller)
        }
        Err(r) => rv::RunOutcome::EnvRefused(r),
    };
    if json {
        let (value, code) = rv::outcome_json(&spec, &outcome);
        println!("{value}");
        std::process::exit(code);
    }
    match outcome {
        // A class-A name declared or set per call (2031-dwwy): named, never valued.
        rv::RunOutcome::EnvRefused(r) => {
            eprintln!("{}", r.lines());
            std::process::exit(1);
        }
        rv::RunOutcome::Refused(d) => {
            eprintln!("{}", d.token);
            if let Some(w) = &d.why {
                eprintln!("why: {w}");
            }
            if let Some(r) = &d.remedy {
                eprintln!("remedy: {r}");
            }
            std::process::exit(d.exit_code());
        }
        rv::RunOutcome::SpawnFailed { error, .. } => {
            eprintln!("error: {error}");
            std::process::exit(127);
        }
        // Started, but no status could be collected: 125, never a child code.
        rv::RunOutcome::NoStatus { reason, .. } => {
            eprintln!("no_status: {reason}");
            std::process::exit(125);
        }
        rv::RunOutcome::Ran { output, .. } => {
            use std::io::Write;
            let _ = std::io::stdout().write_all(&output.stdout);
            let _ = std::io::stderr().write_all(&output.stderr);
            if output.truncated {
                eprintln!(
                    "note:run:truncated dropped={} (raise --capture-bytes; --json reports truncated:true and ok:false)",
                    output.dropped
                );
            }
            std::process::exit(match output.completion {
                tillandsias_exec::Completion::Exited(c) => c,
                tillandsias_exec::Completion::Signaled(s) => 128 + s,
                tillandsias_exec::Completion::TimedOut { .. } => 124,
            });
        }
    }
}

/// ORDER 1443-we89 — `policy classify-bash`: the Bash-tool bridge.
///   --hook       read Claude Code's PreToolUse JSON on stdin and answer in its
///                contract: deny = exit 2 with the refusal on stderr; ask =
///                stdout {"hookSpecificOutput":{…"permissionDecision":"ask"…}};
///                allow = exit 0, silent. TILLANDSIAS_PRETOOLUSE_HOOK=off allows
///                everything and logs kill_switch=1.
///   --status     decisions=<deny>/<ask>/<allow> and the retirement condition
///   --command C  classify C directly: the verdict line (and why:/remedy:),
///                exit 0 allow, 1 deny, 4 ask. [--cwd D] [--host-kind K]
fn run_classify_bash(args: &[String]) -> ! {
    use tillandsias_plan::bash_policy as bp;
    use tillandsias_plan::command_policy as cp;
    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan policy classify-bash --hook | --status | --command <cmd> [--cwd dir] [--host-kind bare-metal|forge|ci]"
        );
        std::process::exit(2);
    };
    match args.first().map(String::as_str) {
        Some("--status") => {
            let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
            let root = tillandsias_plan::branch_discipline::find_root(&cwd).unwrap_or(cwd);
            let (d, a, al, k) = bp::status_counts(&root);
            println!("decisions={d}/{a}/{al} (deny/ask/allow) kill_switch_uses={k}");
            println!("log: {} (caller=pretooluse)", bp::log_path(&root).display());
            println!("retirement condition (all three):");
            for line in bp::RETIREMENT_CONDITION {
                println!("  {line}");
            }
            std::process::exit(0);
        }
        Some("--hook") => {
            let mut input = String::new();
            let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut input);
            let v: serde_json::Value = serde_json::from_str(&input).unwrap_or_default();
            let tool = v.get("tool_name").and_then(|x| x.as_str()).unwrap_or("");
            let cmd = v
                .pointer("/tool_input/command")
                .and_then(|x| x.as_str())
                .unwrap_or("");
            let cwd = v
                .get("cwd")
                .and_then(|x| x.as_str())
                .map(PathBuf::from)
                .or_else(|| std::env::current_dir().ok())
                .unwrap_or_else(|| PathBuf::from("."));
            let ctx = bp::context_for(&cwd);
            if std::env::var("TILLANDSIAS_PRETOOLUSE_HOOK").as_deref() == Ok("off") {
                bp::log_decision(&ctx, cmd, "allow", "kill-switch", true);
                std::process::exit(0);
            }
            // Anything that is not a Bash command is not this bridge's business.
            if tool != "Bash" || cmd.is_empty() {
                std::process::exit(0);
            }
            let mut c = bp::classify(cmd, &ctx);
            // ORDER 2094-h3rq: a merge the words cannot judge is resolved
            // through gh (fail closed). Only here, never in classify, which
            // stays pure. `gh` is resolved on the hook process PATH, which
            // a Bash command cannot change (no env override: one would let
            // an agent point the lookup at a stub).
            if c.verdict == bp::Verdict::Allow
                && let Some(d) = bp::resolve_merges(cmd, "gh")
            {
                c = d;
            }
            bp::log_decision(&ctx, cmd, c.verdict.as_str(), &c.rule, false);
            match c.verdict {
                // ORDER 2065-baby (operator approval 2026-11-09): in a FORGE, a
                // removal whose every target is inside a safe root is answered
                // `allow`, so Claude Code's own deletion prompt does not stop
                // it. Anything else stays silent and Claude Code decides.
                bp::Verdict::Allow => {
                    let roots = tillandsias_plan::safe_roots::SafeRoots::forge();
                    if let Some(answer) =
                        tillandsias_plan::safe_roots::hook_allow(ctx.host_kind, cmd, &cwd, &roots)
                    {
                        bp::log_decision(&ctx, cmd, "allow", "safe-root-removal", false);
                        println!("{answer}");
                    }
                    std::process::exit(0);
                }
                bp::Verdict::Deny => {
                    eprintln!("{}", c.token);
                    if let Some(w) = &c.why {
                        eprintln!("why: {w}");
                    }
                    if let Some(r) = &c.remedy {
                        eprintln!("remedy: {r}");
                    }
                    // 3122-3wc6: an agent took a refused compound command for
                    // one whose other parts, a commit among them, had run.
                    eprintln!("{}", bp::NOTHING_RAN);
                    std::process::exit(2);
                }
                bp::Verdict::Ask => {
                    let reason = format!(
                        "{} — {} — {}",
                        c.token,
                        c.why.unwrap_or_default(),
                        c.remedy.unwrap_or_default()
                    );
                    println!(
                        "{}",
                        serde_json::json!({"hookSpecificOutput": {
                            "hookEventName": "PreToolUse",
                            "permissionDecision": "ask",
                            "permissionDecisionReason": reason,
                        }})
                    );
                    std::process::exit(0);
                }
            }
        }
        Some("--command") => {
            let Some(cmd) = args.get(1) else { usage() };
            let mut cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
            let mut host: Option<cp::HostKind> = None;
            let mut i = 2;
            while i < args.len() {
                let Some(v) = args.get(i + 1) else { usage() };
                match args[i].as_str() {
                    "--cwd" => cwd = PathBuf::from(v),
                    "--host-kind" => host = cp::HostKind::parse(v).or_else(|| usage()),
                    _ => usage(),
                }
                i += 2;
            }
            let mut ctx = bp::context_for(&cwd);
            if let Some(h) = host {
                ctx.host_kind = h;
            }
            let c = bp::classify(cmd, &ctx);
            println!("{}", c.token);
            if let Some(w) = &c.why {
                println!("why: {w}");
            }
            if let Some(r) = &c.remedy {
                println!("remedy: {r}");
            }
            std::process::exit(match c.verdict {
                bp::Verdict::Allow => 0,
                bp::Verdict::Deny => 1,
                bp::Verdict::Ask => 4,
            });
        }
        _ => usage(),
    }
}

fn run_policy(args: &[String]) -> ! {
    use tillandsias_plan::command_policy as cp;
    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan policy eval [--host-kind bare-metal|forge|ci] [--regime interactive|gate|fixture|hook|relay] [--caller c] [--cwd dir] [--root dir] [--seed path] -- <argv...>\n       tillandsias-plan policy show [--root dir] [--seed path]\n       tillandsias-plan policy audit [--since 24h|7d|30m] [--caller c] [--root dir]\n       tillandsias-plan policy consent grant <soft-reset|hard-reset|workspace-destroy|force-push> [--ttl 30m] [--root dir] -- <argv...>   (the OPERATOR, on the host)\n       tillandsias-plan policy classify-bash --hook | --status | --command <cmd>\n       tillandsias-plan policy session-start --hook   (forge SessionStart: plan/resume.md's first section, or nothing)\n       tillandsias-plan policy host-kind   (read-only: the detected host kind and its evidence)"
        );
        std::process::exit(2);
    };
    let Some(verb) = args.first() else { usage() };
    if verb == "classify-bash" {
        run_classify_bash(&args[1..]);
    }
    // ORDER 3074-nr74 — `policy session-start --hook`: the forge SessionStart
    // hook. Reads the hook JSON for cwd, finds the project root, and prints the
    // additionalContext answer, or nothing (exit 0 either way: a start hook
    // never blocks a session).
    if verb == "session-start" {
        let mut input = String::new();
        let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut input);
        let v: serde_json::Value = serde_json::from_str(&input).unwrap_or_default();
        let cwd = v
            .get("cwd")
            .and_then(|x| x.as_str())
            .map(PathBuf::from)
            .or_else(|| std::env::current_dir().ok())
            .unwrap_or_else(|| PathBuf::from("."));
        let root = tillandsias_plan::branch_discipline::find_root(&cwd).unwrap_or(cwd);
        if let Some(answer) = tillandsias_plan::session_start::hook_json(&root) {
            println!("{answer}");
        }
        std::process::exit(0);
    }
    // ORDER 2444-vn38 — `policy host-kind`: what the policy engine reads as
    // this host's kind, and the evidence behind it (marker, launch record,
    // container record, env), with a note for each piece it ignored. Read-only
    // and override-free: it takes no argument at all, so no flag can make it
    // print a kind the engine would not use. Exit 0.
    if verb == "host-kind" {
        if args.len() > 1 {
            usage();
        }
        for line in cp::host_kind_report_here() {
            println!("{line}");
        }
        std::process::exit(0);
    }
    // ORDER 1443-w9hf — `policy audit [--since 24h|7d|…] [--caller c] [--root dir]`:
    // one line per (rule_id, decision) with its count, then the total. With no
    // log: ok:policy-audit:empty, exit 0.
    if verb == "audit" {
        let mut since: Option<chrono::Duration> = None;
        let mut caller: Option<String> = None;
        let mut root: Option<PathBuf> = None;
        let mut i = 1;
        while i < args.len() {
            let Some(v) = args.get(i + 1) else { usage() };
            match args[i].as_str() {
                "--since" => since = Some(cp::parse_since(v).unwrap_or_else(|| usage())),
                "--caller" => caller = Some(v.clone()),
                "--root" => root = Some(PathBuf::from(v)),
                _ => usage(),
            }
            i += 2;
        }
        let root = root
            .or_else(|| {
                std::env::current_dir()
                    .ok()
                    .and_then(|c| tillandsias_plan::branch_discipline::find_root(&c))
            })
            .unwrap_or_else(|| PathBuf::from("."));
        let path = cp::audit_log_path(&root);
        match cp::audit_summary(&path, since, caller.as_deref()) {
            None => {
                println!("ok:policy-audit:empty");
                eprintln!("  no audit log at {}", path.display());
            }
            Some(rows) if rows.is_empty() => println!("ok:policy-audit:empty"),
            Some(rows) => {
                let mut total = 0;
                for ((rule, decision), n) in &rows {
                    println!("{n} {rule} {decision}");
                    total += n;
                }
                println!("total={total}");
            }
        }
        std::process::exit(0);
    }
    // ORDER 1443-9f5w — `policy consent grant <class> [--ttl 30m] [--root dir]
    // -- <argv…>`: the OPERATOR approves ONE run of exactly that argv on this
    // host. Refused in a forge or CI (the variable or the evidence), and for an
    // argv that is not of that class here.
    if verb == "consent" {
        if args.get(1).map(String::as_str) != Some("grant") {
            usage()
        }
        let Some(class) = args.get(2).cloned() else {
            usage()
        };
        let mut ttl = chrono::Duration::seconds(cp::CONSENT_DEFAULT_TTL_SECS);
        let mut root: Option<PathBuf> = None;
        let mut argv: Vec<String> = Vec::new();
        let mut i = 3;
        while i < args.len() {
            let a = args[i].as_str();
            if a == "--" {
                argv = args[i + 1..].to_vec();
                break;
            }
            let Some(v) = args.get(i + 1) else { usage() };
            match a {
                "--ttl" => match cp::parse_since(v) {
                    Some(d)
                        if d.num_seconds() > 0 && d.num_seconds() <= cp::CONSENT_MAX_TTL_SECS =>
                    {
                        ttl = d
                    }
                    _ => {
                        eprintln!("error: --ttl takes 1s..24h, e.g. 30m");
                        std::process::exit(2);
                    }
                },
                "--root" => root = Some(PathBuf::from(v)),
                _ => usage(),
            }
            i += 2;
        }
        if !cp::CONSENT_CLASSES.contains(&class.as_str()) {
            println!("refused:consent:unknown-class:{class}");
            eprintln!("  classes: {}", cp::CONSENT_CLASSES.join(", "));
            std::process::exit(1);
        }
        if argv.is_empty() {
            println!("refused:consent:no-argv");
            eprintln!(
                "  a token approves ONE run of an exact argv: tillandsias-plan policy consent grant {class} -- <argv…>"
            );
            std::process::exit(1);
        }
        let here = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        let root = root
            .or_else(|| tillandsias_plan::branch_discipline::find_root(&here))
            .unwrap_or_else(|| here.clone());
        let ctx = cp::ConsentCtx::from_env(&root);
        let env_kind = std::env::var("TILLANDSIAS_HOST_KIND").ok();
        if let Some(r) = cp::grant_refusal(env_kind.as_deref(), ctx.evidence) {
            println!("{r}");
            eprintln!(
                "  why: a consent token is the operator's approval on the host; a forge or CI cannot commit operator spend (operator ruling 3, 2026-09-27)"
            );
            std::process::exit(1);
        }
        // The argv must be of this class HERE, so a token cannot be minted for
        // something the floor would not ask about.
        let protected = cp::protected_refs(&root);
        let (loaded, load) = cp::load_seed(&root, None, &protected);
        let req = cp::Request {
            argv: argv.clone(),
            cwd: here,
            workspace: root,
            host_kind: cp::HostKind::BareMetal,
            regime: "interactive".into(),
            caller: "consent-grant".into(),
            env: Vec::new(),
            script: None,
        };
        let d = cp::decide_loaded(&req, loaded.as_ref(), &load, &protected);
        if d.strictness != cp::Strictness::Consent || d.rule_id != class {
            println!("refused:consent:argv-not-in-class:{class}");
            eprintln!("  this argv answers {} here, not consent:{class}", d.token);
            std::process::exit(1);
        }
        match cp::consent_grant(&ctx, &class, &argv, ttl.num_seconds()) {
            Ok((path, until)) => {
                println!(
                    "ok:consent:{class}:until={}",
                    until.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
                );
                eprintln!("  token: {}", path.display());
                eprintln!(
                    "  approves ONE run of exactly this argv on {}; spent by the first matching run, deleted if it expires unused",
                    ctx.host
                );
                std::process::exit(0);
            }
            Err(e) => {
                println!("refused:consent:store:{}", e.kind());
                eprintln!("  {}: {e}", ctx.dir.display());
                std::process::exit(1);
            }
        }
    }
    let mut host_kind: Option<cp::HostKind> = None;
    let mut regime = "interactive".to_string();
    let mut caller = "cli".to_string();
    let mut cwd: Option<PathBuf> = None;
    let mut root: Option<PathBuf> = None;
    let mut seed: Option<PathBuf> = None;
    let mut argv: Vec<String> = Vec::new();
    let mut i = 1;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--" {
            argv = args[i + 1..].to_vec();
            break;
        }
        let Some(v) = args.get(i + 1) else { usage() };
        match a {
            "--host-kind" => match cp::HostKind::parse(v) {
                Some(k) => host_kind = Some(k),
                None => usage(),
            },
            "--regime" => {
                if !cp::REGIMES.contains(&v.as_str()) {
                    usage()
                }
                regime = v.clone();
            }
            "--caller" => caller = v.clone(),
            "--cwd" => cwd = Some(PathBuf::from(v)),
            "--root" => root = Some(PathBuf::from(v)),
            "--seed" => seed = Some(PathBuf::from(v)),
            _ => usage(),
        }
        i += 2;
    }
    let here = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let root = root
        .or_else(|| tillandsias_plan::branch_discipline::find_root(&here))
        .unwrap_or_else(|| here.clone());
    let protected = cp::protected_refs(&root);
    let (loaded, load) = cp::load_seed(&root, seed.as_deref(), &protected);
    match verb.as_str() {
        "show" => {
            println!("{}", load.verdict());
            for r in cp::FLOOR_RULES {
                println!("floor:{r}");
            }
            if let Some(s) = &loaded {
                let d = match &s.default {
                    cp::DefaultPolicy::Allow => "allow".to_string(),
                    cp::DefaultPolicy::Deny => "deny".to_string(),
                    cp::DefaultPolicy::DenyAfterQuietDays(n) => format!(
                        "deny_after_quiet_days={n} (not active: the flip reads the audit, 1443-w9hf)"
                    ),
                };
                println!("default:{d}");
                for r in &s.rules {
                    println!("seed:{}", r.id);
                }
            }
            std::process::exit(if matches!(load, cp::SeedLoad::Refused(_)) {
                1
            } else {
                0
            });
        }
        "eval" => {
            if argv.is_empty() {
                usage()
            }
            if let cp::SeedLoad::Refused(_) = load {
                eprintln!("{}", load.verdict());
            }
            let reading = match host_kind {
                Some(k) => cp::HostKindReading {
                    kind: k,
                    source: "flag",
                    disagreement: None,
                },
                None => cp::read_host_kind(&root),
            };
            if let Some(dis) = &reading.disagreement {
                eprintln!("  host_kind: {} ({dis})", reading.kind.as_str());
            }
            let req = cp::Request {
                argv,
                cwd: cwd.unwrap_or(here),
                workspace: root,
                host_kind: reading.kind,
                regime,
                caller,
                env: Vec::new(),
                script: None,
            };
            let d = cp::decide_loaded(&req, loaded.as_ref(), &load, &protected);
            cp::audit_decision(&req, &d, None);
            println!("{}", d.token);
            if let Some(w) = &d.why {
                eprintln!("  why: {w}");
            }
            if let Some(r) = &d.remedy {
                eprintln!("  remedy: {r}");
            }
            std::process::exit(d.exit_code());
        }
        _ => usage(),
    }
}

/// ORDER 1506-nvqt — `tillandsias-plan msg <verb>`. The verbs live in
/// `msg_store::run` so every one is testable against a temp store; this shim
/// only gathers the environment and decides whether stdin is a body.
fn run_msg(args: &[String], index: &Path) -> ! {
    use tillandsias_plan::msg_store;
    let fleet_dir = root_for(index).join("plan").join("fleet");
    let env = msg_store::MsgEnv::from_process(fleet_dir);
    // A terminal on stdin is not a body: reading it would block an agent that
    // forgot the pipe, so it reads as empty and the shape check refuses.
    let wants_body = matches!(args.first().map(String::as_str), Some("send" | "lint"))
        && !args.iter().any(|a| a == "--body-file");
    let mut empty: &[u8] = &[];
    let mut stdin = std::io::stdin();
    let reader: &mut dyn std::io::Read = if wants_body && !stdin_is_terminal() {
        &mut stdin
    } else {
        &mut empty
    };
    let o = msg_store::run(args, &env, reader, chrono::Utc::now());
    if !o.out.is_empty() {
        print!("{}", o.out);
    }
    if !o.err.is_empty() {
        eprint!("{}", o.err);
    }
    std::process::exit(o.code);
}

fn stdin_is_terminal() -> bool {
    use std::io::IsTerminal;
    std::io::stdin().is_terminal()
}

fn run_discipline(args: &[String], index: Option<&Path>) -> ! {
    use tillandsias_plan::branch_discipline as bd;
    use tillandsias_plan::discipline_hooks as dh;
    let usage = || -> ! {
        eprintln!(
            "usage: tillandsias-plan discipline show [--json] | target --platform <linux|forge|windows|macos> | check-ref <ref> | derive [--json]\n\
             \x20      | install-hooks | raise --to <1|2> [--integration <branch>]   [--root <dir>] [--seed <path>]\n\
             \x20      | hook <event> [git hook args...]   (run by the installed hook stubs, order 1446-xqi6)\n\
             \x20 derive and check-ref observe the checkout's refs as of its last fetch: run `git fetch origin` first."
        );
        std::process::exit(2);
    };
    // ORDER 1446-xqi6. `hook` is what an installed stub execs; its arguments are
    // git's, passed through untouched, so it is dispatched before flag parsing.
    if args.first().map(String::as_str) == Some("hook") {
        let Some(event) = args.get(1) else { usage() };
        let root = std::env::current_dir()
            .ok()
            .and_then(|cwd| bd::find_root(&cwd))
            .unwrap_or_else(|| PathBuf::from("."));
        std::process::exit(dh::run_hook(&root, event, &args[2..]));
    }
    let mut root: Option<PathBuf> = None;
    let mut seed: Option<PathBuf> = None;
    let mut platform: Option<String> = None;
    let mut raise_to: Option<String> = None;
    let mut integration: Option<String> = None;
    let mut json = false;
    let mut positional: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--root" | "--seed" | "--platform" | "--to" | "--integration" => {
                let Some(v) = args.get(i + 1) else { usage() };
                match args[i].as_str() {
                    "--root" => root = Some(PathBuf::from(v)),
                    "--seed" => seed = Some(PathBuf::from(v)),
                    "--to" => raise_to = Some(v.clone()),
                    "--integration" => integration = Some(v.clone()),
                    _ => platform = Some(v.clone()),
                }
                i += 2;
            }
            "--json" => {
                json = true;
                i += 1;
            }
            other if other.starts_with("--") => usage(),
            other => {
                positional.push(other.to_string());
                i += 1;
            }
        }
    }
    let root = root
        .or_else(|| {
            index
                .and_then(|ix| ix.parent().and_then(Path::parent))
                .map(|p| {
                    if p.as_os_str().is_empty() {
                        PathBuf::from(".")
                    } else {
                        p.to_path_buf()
                    }
                })
        })
        .or_else(|| {
            std::env::current_dir()
                .ok()
                .and_then(|cwd| bd::find_root(&cwd))
        })
        .unwrap_or_else(|| PathBuf::from("."));
    let d = bd::load(&root, seed.as_deref());
    if let Some(r) = &d.refusal {
        // The refusal is named on stderr and the answer comes from the floor,
        // so a malformed seed never refuses anyone's push.
        eprintln!(
            "{r} ({}); answering from the built-in default",
            d.seed_path
                .as_ref()
                .map(|p| p.display().to_string())
                .unwrap_or_default()
        );
    }
    match positional.first().map(String::as_str) {
        Some("show") if positional.len() == 1 => {
            if json {
                println!("{}", d.to_json());
            } else {
                println!("discipline: {}", d.provenance(None));
                println!("default_branch: {}", d.default_branch);
                for (p, b) in &d.integration {
                    println!("integration.{p}: {b}");
                }
                for (r, e) in &d.enforcement {
                    println!("enforcement.{r}: {e}");
                }
                println!("work_ref: {}", d.work_ref.as_deref().unwrap_or("-"));
                println!("salvage_ref: {}", d.salvage_ref.as_deref().unwrap_or("-"));
                println!("digest: {}", d.digest.as_deref().unwrap_or("-"));
            }
            std::process::exit(0);
        }
        Some("target") if positional.len() == 1 => {
            let Some(p) = platform.filter(|p| bd::PLATFORMS.contains(&p.as_str())) else {
                usage()
            };
            println!("{} {}", d.target(&p), d.provenance(None));
            std::process::exit(0);
        }
        Some("derive") if positional.len() == 1 => {
            // ORDER 1446-664f — the discipline the project's history shows,
            // beside the seed, and the drift between them.
            let r = bd::derive(&root, &d);
            let (lines, j) = bd::derive_report(&d, r.as_ref());
            if json {
                println!("{j}");
            } else {
                for l in lines {
                    println!("{l}");
                }
            }
            std::process::exit(0);
        }
        Some("check-ref") if positional.len() == 2 => {
            // ORDER 1446-664f — an enforced rule refuses only where the seed
            // and the observed qualifier agree.
            let reality = if d.level > 0 {
                bd::derive(&root, &d)
            } else {
                None
            };
            let a = bd::check_ref_observed(&d, &positional[1], reality.as_ref());
            println!("{}", a.verdict);
            if let Some(w) = &a.why {
                println!("why: {w}");
            }
            if let Some(r) = &a.remedy {
                println!("remedy: {r}");
            }
            println!("{}", d.provenance(a.rule));
            std::process::exit(if a.refused { 1 } else { 0 });
        }
        // ORDER 1446-xqi6 — install the level's hook stubs for this project.
        Some("install-hooks") if positional.len() == 1 => match dh::install(&root, d.level) {
            Ok(done) => {
                if let Some(line) = &done.hooks_path_set {
                    println!("{line}");
                }
                for (event, path) in &done.not_ours {
                    eprintln!(
                        "skip:discipline:hook-not-ours:{event} ({}) — left untouched",
                        path.display()
                    );
                }
                eprintln!(
                    "  hooks dir {} (core.hooksPath, repo-local); {} written this run",
                    done.dir.display(),
                    done.changed
                );
                println!(
                    "ok:discipline:hooks-installed:level={}:{} hooks",
                    done.level,
                    done.ours.len()
                );
                std::process::exit(0);
            }
            Err(verdict) => {
                println!("{verdict}");
                std::process::exit(3);
            }
        },
        // ORDER 1446-xqi6 — move the level forward, then reinstall its hooks.
        Some("raise") if positional.len() == 1 => {
            let Some(to) = raise_to.as_deref().and_then(|t| t.parse::<u8>().ok()) else {
                usage()
            };
            match dh::raise(&root, to, integration.as_deref()) {
                Ok(verdict) => {
                    println!("{verdict}");
                    let d = bd::load(&root, None);
                    match dh::install(&root, d.level) {
                        Ok(done) => {
                            if let Some(line) = &done.hooks_path_set {
                                println!("{line}");
                            }
                            println!(
                                "ok:discipline:hooks-installed:level={}:{} hooks",
                                done.level,
                                done.ours.len()
                            )
                        }
                        Err(v) => println!("{v}"),
                    }
                    std::process::exit(0);
                }
                Err(verdict) => {
                    println!("{verdict}");
                    std::process::exit(1);
                }
            }
        }
        _ => usage(),
    }
}

/// ORDER 1458-8y85 — the acknowledgement hash a deliberate `--replace` writes:
/// sha256 of the replaced value exactly as `field-get` prints it once a shell
/// command substitution has stripped its trailing newlines.
fn replace_ack_sha256(replaced: &str) -> String {
    tillandsias_plan::host_verbs::sha256_hex_reader(replaced.trim_end_matches('\n').as_bytes())
        .unwrap_or_default()
}

/// ORDER 1874-4sqt: the CLI subcommand an MCP tool name stands for, or None.
/// `plan_` is dropped and `_` becomes `-`; only a name that then matches a
/// dispatch arm is an alias, so an unknown name still fails as unknown.
fn mcp_tool_alias(name: &str) -> Option<String> {
    if !name.contains('_') {
        return None;
    }
    let candidate = name.strip_prefix("plan_").unwrap_or(name).replace('_', "-");
    DISPATCH_ARMS
        .contains(&candidate.as_str())
        .then_some(candidate)
}

/// ORDER 2451-7wm7. On Windows the C runtime opens stdout and stderr in TEXT
/// mode, which rewrites every "\n" as "\r\n". Lua's `print`, `io.write` and
/// `io.stdout` all write through C stdio, while this binary's own lines go
/// through Rust's std::io, which writes bytes as given. So one stream carried
/// both endings: measured on yolanda (msys) 2026-11-28, a decider's stdout was
/// `x\r\n` (Lua print) then `ok:...\n` (verdict), and a consumer comparing
/// lines (tests/script_run_helper.rs, 0/5 on Windows) saw a stray "\r". Binary
/// mode makes the Lua side match. The CRT is linked statically
/// (.cargo/config.toml +crt-static), so the vendored Lua shares this CRT's
/// stdio and the mode set here is the mode Lua writes with. Stdin is left in
/// text mode: io.lines() over Git's stdin relies on its "\r\n" folding.
#[cfg(windows)]
fn lua_stdio_binary_mode() {
    unsafe extern "C" {
        fn _setmode(fd: i32, mode: i32) -> i32;
    }
    const O_BINARY: i32 = 0x8000;
    for fd in [1, 2] {
        // SAFETY: _setmode takes a CRT file descriptor and a mode flag; fds 1
        // and 2 always exist in a console or piped process. A -1 return (no
        // such fd) leaves the stream as it was, which is the old behaviour.
        unsafe {
            _setmode(fd, O_BINARY);
        }
    }
}

fn main() {
    #[cfg(windows)]
    lua_stdio_binary_mode();
    let start_time = std::time::Instant::now();
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut index = PathBuf::from("plan/index.yaml");
    let mut index_explicit = false;
    if args.first().map(String::as_str) == Some("--index") {
        args.remove(0);
        if args.is_empty() {
            usage();
        }
        index = PathBuf::from(&*tillandsias_plan::lua_predicate::host_path_str(
            &args.remove(0),
        ));
        index_explicit = true;
    }
    if args.is_empty() {
        usage();
    }
    // ORDER 1874-4sqt: an agent that knows the MCP tool (`plan_status`,
    // `plan_next`, `methodology_ask`) can type that name here too.
    if let Some(canonical) = mcp_tool_alias(&args[0]) {
        args[0] = canonical;
    }
    // ORDER 2690-3msj. `--version` / `-V`: the conventional liveness probe the
    // forge image build and its litmus run (`tillandsias-plan --version`).
    // Touches nothing; prints the same identity as `build-id`.
    if args[0] == "--version" || args[0] == "-V" {
        println!(
            "tillandsias-plan {}+{}",
            env!("CARGO_PKG_VERSION"),
            env!("TILLANDSIAS_PLAN_REVISION")
        );
        return;
    }
    let subcommand = args.first().cloned().unwrap_or_else(|| "none".to_string());

    // ORDER 569. `capabilities` runs FIRST and touches nothing — no ledger, no
    // methodology corpus, no filesystem at all beyond the embedded manifest.
    //
    // That is the whole point: the forge wrapper asks a binary what it can do
    // BEFORE it knows whether an index exists, and on a checkout whose plan
    // ledger may be broken or absent. A capability probe that could fail for an
    // unrelated reason would be indistinguishable from a stale binary, which is
    // exactly the ambiguity this order exists to remove.
    //
    // STDOUT CARRIES ONLY THE TOKENS, one per line, exit 0. The shell side
    // validates that shape (`^[a-z][a-z0-9-]*$`) and treats anything else —
    // a usage dump, a warning, an empty stream — as "this binary predates the
    // manifest", which is its own named state rather than a guess.
    // ORDER 1125-92xa. Print where THIS BINARY would put a metrics log, so the
    // agreement fixture can compare the Rust participant's answer against the
    // shell rule's for the same root. Without a probe the two implementations
    // could only be compared by reading them, which is what let the writer and
    // the reader sit on different paths for 901 records.
    //
    // Deliberately early, beside `capabilities`: it must not need the ledger, so
    // it stays answerable on a host where the ledger is broken — and cheap
    // enough that the fixture can call it per arm.
    //
    // Optional second argument is the repo root, mirroring the shell rule's
    // second parameter, so the fixture can ask about a root that is NOT the cwd
    // (that is how the outside-a-checkout negative control is driven).
    // ORDER 1437-3pj7 — a session's billed token spend from its transcript.
    // Early: it reads the harness transcript, never the ledger.
    // ORDER 2115-jkdv — `lock run`: early, it never reads the ledger.
    if args[0] == "lock" {
        std::process::exit(tillandsias_plan::lock_run::main(&args[1..]));
    }
    // ORDER 2525-prow — `push-row`: the lane reads the ledger, this does not.
    if args[0] == "push-row" {
        std::process::exit(tillandsias_plan::push_row::main(&args[1..]));
    }
    if args[0] == "session-tokens" {
        let mut since = std::env::var("TILLANDSIAS_CYCLE_START_TS")
            .ok()
            .filter(|s| !s.is_empty());
        let mut transcript: Option<PathBuf> = None;
        let mut i = 1;
        while i < args.len() {
            match (args[i].as_str(), args.get(i + 1)) {
                ("--since", Some(v)) => since = Some(v.clone()),
                ("--transcript", Some(v)) => transcript = Some(PathBuf::from(v)),
                _ => {
                    eprintln!(
                        "usage: tillandsias-plan session-tokens [--since <utc>] [--transcript <path>]"
                    );
                    std::process::exit(2);
                }
            }
            i += 2;
        }
        let config = std::env::var("CLAUDE_CONFIG_DIR")
            .ok()
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var("HOME")
                    .ok()
                    .map(|h| PathBuf::from(h).join(".claude"))
            })
            .unwrap_or_default();
        let session = std::env::var("CLAUDE_CODE_SESSION_ID").ok();
        let path = tillandsias_plan::session_tokens::resolve_transcript(
            transcript.as_deref(),
            session.as_deref(),
            &config,
        );
        let answer = tillandsias_plan::session_tokens::measure(path.as_deref(), since.as_deref());
        println!("{}", answer.line());
        std::process::exit(0);
    }
    // ORDER 1506-nvqt — the fleet message bus's local store. Early: it reads the
    // lane store and plan/fleet, never the ledger, and opens no socket.
    if args[0] == "msg" {
        run_msg(&args[1..], &index);
    }
    // ORDER 1443-w79y — branch discipline. Early, beside metrics-log-path: it
    // reads the seed and the git dir, never the ledger, so it answers on a
    // checkout whose ledger is broken. Root: --root, else the --index's
    // checkout, else the nearest ancestor of the cwd holding .git.
    if args[0] == "discipline" {
        run_discipline(&args[1..], index_explicit.then_some(index.as_path()));
    }
    // Order 3001-ff4f: early, like discipline: it reads one project file.
    if args[0] == "roles" {
        run_roles(&args[1..]);
    }
    // ORDER 1443-isrk — the command policy evaluator. Early, like discipline: it
    // reads a seed and the host's evidence, never the ledger.
    if args[0] == "policy" {
        run_policy(&args[1..]);
    }
    // ORDER 2804-rvnj: early, like metrics-log-path: it reads no ledger, and a
    // metrics write must never fail (or slow) the step it measures.
    if args[0] == "metrics-emit" {
        metrics_emit::run(&args[1..]);
    }
    // ORDER 2872-79zg: the dialect check, ported from Lua. Early: it reads
    // the tree, never the ledger.
    if args[0] == "check-bash-dialect" {
        bash_dialect::run(&args[1..]);
    }
    // ORDER 2872-ntxp: the MO-FULL ledger check, ported from Lua. Early: it
    // reads plan/mo-full-attestations.d and git, never the ledger index.
    if args[0] == "check-mo-full-attestations" {
        mo_full_attestations::run(&args[1..]);
    }
    // ORDER 2872-847h: the shell ratchet, ported from Lua. Early: it reads the
    // tree and the floor files' git history, never the ledger.
    if args[0] == "check-shell-ratchet" {
        shell_ratchet::run(&args[1..]);
    }
    if args[0] == "metrics-log-path" {
        let base = args.get(1).map(String::as_str).unwrap_or("");
        if base.is_empty() {
            eprintln!("usage: tillandsias-plan metrics-log-path <basename> [repo-root]");
            std::process::exit(2);
        }
        let root = args.get(2).map(PathBuf::from);
        let resolved = metrics_default_log(base, root.as_deref());
        let msys = cfg!(windows) && std::env::var_os("MSYSTEM").is_some_and(|v| !v.is_empty());
        emit(&printed_metrics_path(
            &resolved,
            cfg!(windows),
            msys,
            &fallback_tmp(),
        ));
        return;
    }

    if args[0] == "lua" {
        run_lua_cli(&args[1..]);
        return;
    }

    // ORDER 1384-bqhy — `script run <file.lua>`, the ONE runner for a Lua
    // decider, and `script classify`, the ONE classifier the gate loop and the
    // preflight door both call. Early: neither reads the ledger.
    if args[0] == "script" {
        match args.get(1).map(String::as_str) {
            Some("run") => tillandsias_plan::script_run::cli_run(&args[2..]),
            Some("classify") => tillandsias_plan::script_run::cli_classify(&args[2..]),
            _ => {
                eprintln!(
                    "usage: tillandsias-plan script run <file.lua> [--timeout <dur>] [--trace] [-- args...]\n       tillandsias-plan script classify --rc <n> [--status <s>] [--file <path>]"
                );
                std::process::exit(2);
            }
        }
    }

    // ORDER 1443-8pur — the agent door. Early: it reads no ledger.
    if args[0] == "run" {
        run_run_verb(&args[1..]);
    }

    if args[0] == "predicate" {
        run_predicate_cli(&args[1..]);
        return;
    }

    // ORDER 964-tzmp — the derived redb cache's surface, dispatched EARLY.
    //
    // BEFORE `Ledger::load_with_fragments`, deliberately. A cache whose reader
    // pays the load it exists to avoid measures nothing: dispatched with the
    // ordinary arms these cost 294 ms, which is the load, not the lookup.
    // `capabilities` sits here for the same reason and costs 2 ms.
    if args[0] == "cache-rebuild" {
        let fragments = tillandsias_plan::fragments::load_all(&index);
        let raw = std::fs::read_to_string(&index).unwrap_or_default();
        let base: serde_yaml::Value = serde_yaml::from_str(&raw).unwrap_or_default();
        let folded = tillandsias_plan::fragments::fold(&base, &fragments);
        tillandsias_plan::ledger_cache::rebuild(&index, &folded);
        println!("ok:cache-rebuild");
        return;
    }
    if args[0] == "cache-get" {
        let Some(id) = args.get(1) else { usage() };
        match tillandsias_plan::ledger_cache::get_packet(&index, id) {
            Some(p) => println!(
                "hit:{}:{}",
                id,
                p.get("status")
                    .and_then(serde_yaml::Value::as_str)
                    .unwrap_or("?")
            ),
            None => println!("miss:{id}"),
        }
        return;
    }

    if args[0] == "capabilities" {
        for token in capability_tokens() {
            emit(token);
        }
        // ORDER 583-dv9n. Report dispatch arms the manifest omits — WARNING,
        // never a gate, on stderr only. stdout still carries exactly the
        // tokens, so the shell-side shape check (and the fail-safe under-report
        // the wrapper relies on) are untouched; the omission just stops being
        // silent. An empty drift here is the audited-clean state.
        for arm in manifest_drift() {
            eprintln!(
                "warning: dispatch arm '{arm}' is not listed in capabilities.txt — the MCP \
                 wrapper cannot route to it. Declare it in capabilities.txt or justify its \
                 absence (order 583-dv9n)."
            );
        }
        return;
    }

    // 3073-dxh5: both run BEFORE the ledger loads. In a project with no
    // plan/index.yaml (most forge projects) `build-id` exited 1 on the missing
    // ledger, and the capability line reported a current binary as one that
    // "cannot report which sources it was built from".
    if args[0] == "build-id" {
        // ORDER 984-i4k2. WHICH CODE IS THIS BINARY, as opposed to which
        // subcommands does it have.
        //
        // The expert-capability skew line compares subcommand SETS, so a
        // subcommand present in both the running binary and the checkout is
        // invisible to it however much its behaviour changed. Measured
        // 2026-09-03: four hosts' binaries predated 823e3ac0d and kept
        // writing `append-event` output into plan/index.yaml rather than a
        // fragment, while the skew line truthfully reported `skew=none`.
        // Baked by build.rs from the sources actually compiled.
        println!(
            "{}+{}",
            env!("CARGO_PKG_VERSION"),
            env!("TILLANDSIAS_PLAN_REVISION")
        );
        return;
    }
    if args[0] == "source-revision" {
        // The other half of the comparison: what a REBUILD from this
        // checkout would bake. Same code as build.rs uses (one
        // implementation, `include!`d there), so the two sides cannot
        // drift into reporting skew forever or never.
        let dir = args
            .get(1)
            .cloned()
            .unwrap_or_else(|| "crates/tillandsias-plan".to_string());
        let path = std::path::Path::new(&dir);
        if !path.is_dir() {
            eprintln!(
                "error: source-revision needs the tillandsias-plan crate directory; '{dir}' is not a directory"
            );
            std::process::exit(2);
        }
        println!(
            "{}+{}",
            env!("CARGO_PKG_VERSION"),
            source_revision::source_revision(path)
        );
        return;
    }

    // ORDER 394b. `verify-answer` deliberately runs BEFORE the ledger is
    // loaded: it audits an envelope's citations against the CHECKOUT, and a
    // verifier that needed the corpus it is auditing could not be pointed at
    // an envelope captured elsewhere.
    if args[0] == "verify-answer" {
        let mut root = root_for(&index);
        let mut root_explicit = false;
        if let Some(i) = args.iter().position(|a| a == "--root")
            && let Some(r) = args.get(i + 1)
        {
            root = PathBuf::from(r);
            root_explicit = true;
        }
        let mut raw = String::new();
        if let Err(e) = std::io::Read::read_to_string(&mut std::io::stdin(), &mut raw) {
            eprintln!("error: read stdin: {e}");
            std::process::exit(1);
        }
        let envelope: answer::Envelope = match serde_json::from_str(&raw) {
            Ok(e) => e,
            Err(e) => {
                // A malformed envelope is a FAILED verification, never a pass.
                eprintln!("REFUSED: input is not an answer envelope: {e}");
                std::process::exit(1);
            }
        };
        if !root_explicit && let Some(r) = envelope.citation_root() {
            root = PathBuf::from(r);
        }
        // ORDER 801-g9nn. The reader-side audit, not the frame-blind `verify`:
        // this is the ONE place that knows both the envelope's frame and the
        // reader's, so it is the only place that can tell a fabricated citation
        // from a citation the reader has simply not fetched yet.
        let audit = answer::audit(&envelope, &root);
        if audit.violations.is_empty() && audit.stale.is_empty() {
            // FIRST LINE IS PINNED. Litmus steps and MCP wrappers grep
            // '^ok: envelope verified'; the relation is additive below it.
            println!(
                "ok: envelope verified — {} citation(s) resolve, confidence={:?}",
                envelope.citations().len(),
                envelope.confidence()
            );
            println!("{}", audit.relation.render());
            // RESOLVING HERE IS NOT THE SAME AS HAVING BEEN READ HERE. Every
            // span matched, but if the answer's frame is one this checkout
            // cannot reach, that match is unconfirmed: the line numbers may
            // land on a DIFFERENT passage that happens to contain the same key.
            // The `ok:` prefix stays pinned for the consumers that grep it; the
            // caution is what stops it being read as "safe to open".
            if audit.relation.relation().may_differ() {
                println!(
                    "caution: the spans matched here, but this checkout is NOT the frame they were read in"
                );
            }
            return;
        }
        if audit.violations.is_empty() {
            // SOUND THERE, WRONG HERE. Exit 3, deliberately neither 0 nor 1: a
            // reader that treats this as a pass opens stale line numbers, and a
            // reader that treats it as a refusal throws away a correct answer
            // plus the fetch instruction that would fix it. It needs its own
            // code because it needs its own response.
            println!(
                "stale: envelope is sound at its own frame but NOT in this checkout — {} citation(s) moved",
                audit.stale.len()
            );
            println!("{}", audit.relation.render());
            for s in &audit.stale {
                println!("  stale: {s}");
            }
            std::process::exit(3);
        }
        eprintln!("REFUSED: {} citation violation(s):", audit.violations.len());
        for v in &audit.violations {
            eprintln!("  violation: {v}");
        }
        for s in &audit.stale {
            eprintln!("  stale: {s}");
        }
        eprintln!("{}", audit.relation.render());
        std::process::exit(1);
    }

    // ORDER 394d. `grade` runs BEFORE the ledger load for the same reason
    // `verify-answer` does: it owns its corpora (it loads each at most once and
    // reuses it across cases), and a query set that grades only the methodology
    // corpus must still run in a checkout whose plan ledger is broken.
    if args[0] == "grade" {
        std::process::exit(run_grade(&args[1..], &index));
    }

    // ORDER 1815-tei4. `expert-context-pack [--root D] [--out F | --print]`
    // runs BEFORE the ledger load: it describes ANY project in a forge, most of
    // which have no plan ledger at all.
    if args[0] == "expert-context-pack" {
        use tillandsias_plan::context_pack as cp;
        let mut root: Option<PathBuf> = None;
        let mut out: Option<PathBuf> = None;
        let mut print = false;
        let mut i = 1;
        while i < args.len() {
            match (args[i].as_str(), args.get(i + 1)) {
                ("--root", Some(v)) => {
                    root = Some(PathBuf::from(v));
                    i += 2;
                }
                ("--out", Some(v)) => {
                    out = Some(PathBuf::from(v));
                    i += 2;
                }
                ("--print", _) => {
                    print = true;
                    i += 1;
                }
                (other, _) => {
                    eprintln!(
                        "usage: tillandsias-plan expert-context-pack [--root <dir>] [--out <file> | --print] (got {other:?})"
                    );
                    std::process::exit(2);
                }
            }
        }
        let root = root
            .or_else(|| std::env::current_dir().ok())
            .unwrap_or_else(|| PathBuf::from("."));
        if print {
            print!("{}", cp::build_pack(&root));
            std::process::exit(0);
        }
        let out = out.unwrap_or_else(|| root.join(cp::PACK_FILE));
        match cp::write_pack(&root, &out) {
            Ok(n) => {
                println!("expert-context-pack: wrote {} ({n} bytes)", out.display());
                std::process::exit(0);
            }
            Err(e) => {
                eprintln!(
                    "expert-context-pack: could not write {}: {e}",
                    out.display()
                );
                std::process::exit(1);
            }
        }
    }

    // ORDER 920-pxg6. `expert-serve` runs BEFORE the ledger load for the same
    // reason `verify-answer` does: it serves the SPEC-INDEX corpus, not the
    // plan ledger, and a long-lived endpoint must come up in a checkout whose
    // plan/index.yaml is broken or absent.
    // Hybrid lane Y2 (order 2677-iicq): the retrieve-only answer on the
    // command line, for the forge-plan MCP's experts_retrieve tool and for any
    // shell. Scored excerpts plus freshness as one JSON object; no chat call.
    // Exit 0 with an answer (retrieved or a typed unsupported:), 2 on usage.
    if args[0] == "ask" || args[0] == "pipeline" {
        cmd_ask(&args, &index);
        return;
    }
    // `experts-retrieve-exact` is the capability token for targeted queries
    // (2886-v3eh) and dispatches as `experts-retrieve --mode exact`, so the
    // declared token is a real subcommand (capabilities.txt contract, 569).
    // ORDER 3073-mlsr: the project's lean-search service (and its lean-finder
    // layer) as one judged JSON object, for the forge-plan MCP's
    // mathlib_search tool. Exit 0 with an answer (hits or a typed status), 2 on usage.
    if args[0] == "mathlib-search" {
        const USAGE: &str = "usage: tillandsias-plan mathlib-search [--root <dir>] [--mode hybrid|name|vector|text] [--k N] [--goal <binders : statement>] <query...>";
        let mut root = root_for(&index);
        let (mut mode, mut k, mut goal, mut words) = (None, None, None, Vec::<String>::new());
        let mut i = 1;
        while i < args.len() {
            let flag = args[i].as_str();
            let value = args.get(i + 1).cloned();
            match flag {
                "--root" | "--mode" | "--k" | "--goal" => {
                    i += 1;
                    match flag {
                        "--root" => root = value.map(PathBuf::from).unwrap_or(root),
                        "--mode" => mode = value,
                        "--k" => k = value,
                        _ => goal = value,
                    }
                }
                "--" => {}
                w => words.push(w.to_string()),
            }
            i += 1;
        }
        let req = match tillandsias_plan::mathlib_tier::Search::new(
            &words.join(" "),
            mode.as_deref(),
            k.as_deref(),
            goal.as_deref(),
        ) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("{e}\n{USAGE}");
                std::process::exit(2);
            }
        };
        println!("{}", tillandsias_plan::mathlib_tier::search(&root, &req));
        return;
    }
    if args[0] == "experts-retrieve" || args[0] == "experts-retrieve-exact" {
        let mut root = root_for(&index);
        let mut index_dir: Option<String> = None;
        let mut words: Vec<String> = Vec::new();
        let (mut mode, mut max_results, mut expand) = (None, None, None);
        if args[0] == "experts-retrieve-exact" {
            mode = Some("exact".to_string());
        }
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--root" => {
                    i += 1;
                    if let Some(r) = args.get(i) {
                        root = PathBuf::from(r);
                    }
                }
                "--index-dir" => {
                    i += 1;
                    index_dir = args.get(i).cloned();
                }
                // ORDER 2886-v3eh: targeted queries.
                "--mode" => {
                    i += 1;
                    mode = args.get(i).cloned();
                }
                "--max-results" => {
                    i += 1;
                    max_results = args.get(i).cloned();
                }
                "--expand" => {
                    i += 1;
                    expand = args.get(i).cloned();
                }
                "--" => {}
                w => words.push(w.to_string()),
            }
            i += 1;
        }
        const RETRIEVE_USAGE: &str = "usage: tillandsias-plan experts-retrieve [--root <dir>] [--index-dir <dir>] [--mode exact|survey] [--max-results N] [--expand section|chunk] <question...>";
        let opts = match tillandsias_plan::pipeline::RetrieveOptions::parse(
            mode.as_deref(),
            max_results.as_deref(),
            expand.as_deref(),
        ) {
            Ok(o) => o,
            Err(e) => {
                eprintln!("{e}\n{RETRIEVE_USAGE}");
                std::process::exit(2);
            }
        };
        let query = words.join(" ");
        if query.trim().is_empty() {
            eprintln!("{RETRIEVE_USAGE}");
            std::process::exit(2);
        }
        let resolved = index_dir.or_else(tillandsias_plan::spec_index::resolve_dir);
        // ORDER 2812-hm9s: a build in progress answers the typed not-ready.
        if let Some(progress) = tillandsias_plan::spec_index::not_ready_for(resolved.as_deref()) {
            println!(
                "{}",
                tillandsias_plan::spec_index::not_ready_json(&progress, &query)
            );
            return;
        }
        let dir = match resolved {
            Some(d) => PathBuf::from(d),
            None => {
                println!(
                    "{}",
                    serde_json::json!({
                        "confidence": "unsupported",
                        "answer": format!("unsupported: no rung of the spec-index resolution ladder names a usable index (vectors.jsonl) — {}", tillandsias_plan::spec_index::no_index_remedy()),
                        "query": query,
                        "results": [],
                    })
                );
                return;
            }
        };
        let entry = match tillandsias_plan::spec_index::SpecIndexEntry::load_dir(&dir) {
            Ok(e) => e,
            Err(e) => {
                println!(
                    "{}",
                    serde_json::json!({"confidence": "unsupported", "answer": format!("unsupported: {e}"), "query": query, "results": []})
                );
                return;
            }
        };
        let cfg = tillandsias_plan::pipeline::GroundedConfig::from_env(root);
        println!(
            "{}",
            tillandsias_plan::pipeline::run_retrieve_with(&entry, &cfg, &query, &opts)
        );
        return;
    }

    // ORDER 2685-jvp6: expand an excerpt id from experts-retrieve to its full
    // chunk text, refusing (typed `stale:`) when the index has moved on.
    if args[0] == "experts-expand" {
        let mut index_dir: Option<String> = None;
        let mut id: Option<String> = None;
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--index-dir" => {
                    i += 1;
                    index_dir = args.get(i).cloned();
                }
                "--" => {}
                w => id = Some(w.to_string()),
            }
            i += 1;
        }
        let Some(id) = id else {
            eprintln!("usage: tillandsias-plan experts-expand [--index-dir <dir>] <excerpt-id>");
            std::process::exit(2);
        };
        let dir = match index_dir.or_else(tillandsias_plan::spec_index::resolve_dir) {
            Some(d) => PathBuf::from(d),
            None => {
                println!(
                    "{}",
                    serde_json::json!({"confidence": "unsupported", "answer": "unsupported: no usable spec index", "id": id, "stale": false})
                );
                return;
            }
        };
        match tillandsias_plan::spec_index::SpecIndexEntry::load_dir(&dir) {
            Ok(entry) => println!(
                "{}",
                tillandsias_plan::pipeline::expand_excerpt(&entry, &id)
            ),
            Err(e) => println!(
                "{}",
                serde_json::json!({"confidence": "unsupported", "answer": format!("unsupported: {e}"), "id": id, "stale": false})
            ),
        }
        return;
    }

    if args[0] == "expert-serve" {
        let mut port: u16 = tillandsias_plan::expert_serve::DEFAULT_PORT;
        let mut root = root_for(&index);
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--port" => {
                    i += 1;
                    let raw = args.get(i).cloned().unwrap_or_default();
                    match raw.parse::<u16>() {
                        Ok(p) => port = p,
                        Err(_) => {
                            eprintln!("error: --port must be a u16 (got {raw:?})");
                            std::process::exit(2);
                        }
                    }
                }
                "--root" => {
                    i += 1;
                    if let Some(r) = args.get(i) {
                        root = PathBuf::from(r);
                    }
                }
                other => {
                    eprintln!(
                        "error: unknown option {other:?} for `expert-serve` (known: --port <n>, --root <dir>)"
                    );
                    std::process::exit(2);
                }
            }
            i += 1;
        }
        let cfg = tillandsias_plan::expert_serve::ServeConfig {
            port,
            root: root.clone(),
            // 2778-zczq: expert-serve's own model calls go through the Local
            // Router on localhost:13306 when it answers, tagged lane=expert.
            grounded: tillandsias_plan::pipeline::GroundedConfig {
                router: tillandsias_plan::pipeline::RouterPolicy::Auto,
                ..tillandsias_plan::pipeline::GroundedConfig::from_env(root)
            },
            index_dir: None,
        };
        std::process::exit(tillandsias_plan::expert_serve::run_blocking(cfg));
    }

    if args[0] == "score-checks" {
        // ORDER 977-j6qu. THE SHELL STOPS COMPUTING A SECOND SCORE.
        //
        // scripts/local-ci.sh accumulated `total_cc` itself — summing a
        // weight per check — while methodology/math-foundations.yaml
        // described a `centicolon_function` over the obligation lattice
        // that nothing implemented. Two objects, one name. This routes
        // the shell through the model so there is ONE ranking function.
        //
        // INPUT is one `<check-id> <weight> <pass|fail>` per line on
        // stdin, which is what local-ci.sh already has in hand.
        // obligation::score_checks turns each line into an obligation, and
        // refuses input that has no score (order 2996-8ddx).
        use tillandsias_plan::obligation::{Regime, score_checks};
        let mut input = Vec::new();
        if let Err(e) = std::io::Read::read_to_end(&mut std::io::stdin(), &mut input) {
            eprintln!("blocked:score-checks:unreadable-input:{e}");
            std::process::exit(2);
        }
        let score = match score_checks(&input) {
            Ok(score) => score,
            Err(why) => {
                eprintln!("{why}");
                std::process::exit(2);
            }
        };
        let regime = match &score.regime {
            Regime::Monotone => "monotone".to_string(),
            Regime::Broken(why) => format!("broken:{why}"),
        };
        println!(
            "{{\"earned\":{},\"denominator\":{},\"residual\":{},\"regime\":\"{}\"}}",
            score.earned, score.denominator, score.residual, regime
        );
        return;
    }

    // ORDER 1287-h6qn. The currency question, answerable by anyone, with no
    // stamp file to be absent, lagging or orphaned under a redirected
    // CARGO_TARGET_DIR — the failure class the stamp had and this does not.
    //
    //   validator-surface-hash             what this binary was BUILT from
    //   validator-surface-hash --current   what the checkout holds NOW
    //   validator-surface-hash --check     exit 0 same, 3 different, 4 unknown
    //
    // --check is what the plan-only lane calls, so the comparison lives in ONE
    // place and the hook does not reimplement it in shell.
    //
    // BEFORE THE LEDGER LOAD, with the methodology subcommands and for the same
    // reason: this answers a question about the BINARY, and it must answer it
    // from any directory. The first draft sat in the main match and inherited
    // the ledger read, so running it outside a checkout failed with
    // "read plan/index.yaml: No such file or directory" — a currency probe
    // reporting a missing ledger, which is a wrong answer that a caller
    // treating non-zero as stale would have believed.
    if args[0] == "validator-surface-hash" {
        let want_current = args.iter().any(|a| a == "--current");
        let want_check = args.iter().any(|a| a == "--check");
        let current = surface_root().and_then(|r| validator_surface::validator_surface_hash(&r));
        if want_check {
            match current {
                None => {
                    eprintln!(
                        "unknown:validator-surface — no checkout above this binary, or the \
                         manifest names nothing. This is NOT a freshness verdict."
                    );
                    std::process::exit(4);
                }
                Some(cur) => {
                    let embedded = embedded_validator_surface();
                    if !embedded.is_empty() && embedded == cur {
                        println!("ok:validator-surface:{cur}");
                        return;
                    }
                    let built = if embedded.is_empty() {
                        "unknown"
                    } else {
                        embedded
                    };
                    eprintln!("stale:validator-surface built-from={built} checkout={cur}");
                    eprintln!(
                        "  remedy: cargo build --release -p tillandsias-plan, then scripts/check-plan-binary-current.sh to confirm (it measures; it does not rebuild) (1270-5mz8, 2068-9789)"
                    );
                    std::process::exit(3);
                }
            }
        }
        if want_current {
            match current {
                Some(h) => println!("{h}"),
                None => {
                    eprintln!("unknown:validator-surface");
                    std::process::exit(4);
                }
            }
            return;
        }
        let embedded = embedded_validator_surface();
        if embedded.is_empty() {
            eprintln!("unknown:validator-surface — this binary embeds no hash");
            std::process::exit(4);
        }
        println!("{embedded}");
        return;
    }

    // ORDER 2971-4pq2. `fold-at <rev> <out.yaml>`: a commit's folded ledger as
    // one index file. Before the ledger load, which reads the worktree's.
    if args[0] == "fold-at" {
        let (Some(rev), Some(out)) = (args.get(1), args.get(2)) else {
            usage()
        };
        let out = tillandsias_plan::lua_predicate::host_path_str(out);
        let done = fragments::fold_at(&root_for(&index), rev)
            .and_then(|doc| std::fs::write(&*out, doc).map_err(|e| format!("write {out}: {e}")));
        if let Err(e) = done {
            eprintln!("could-not-run:fold-at: {e}");
            std::process::exit(3);
        }
        println!("ok:fold-at:{rev}");
        return;
    }

    // ORDER 394c. The methodology corpus is a DIFFERENT corpus from the plan
    // ledger, so these subcommands run before (and independently of) the
    // ledger load — a checkout with a broken or absent plan/index.yaml must
    // still be able to answer a runtime-language-policy question.
    //
    // (Deliberately NOT spelling that question out here: order 394b's
    // no-python litmus step word-greps this file, and the canonical question
    // this engine answers names the very interpreter the policy bans. The
    // question itself lives in methodology.rs::CANONICAL_QUESTIONS, whose
    // no-interpreter guarantee is asserted structurally instead — the module
    // spawns no subprocess at all.)
    if args[0].starts_with("methodology") {
        let mut root = root_for(&index);
        let mut file_filter: Option<String> = None;
        let mut rest: Vec<String> = Vec::new();
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--root" => {
                    i += 1;
                    if let Some(r) = args.get(i) {
                        root = PathBuf::from(r);
                    }
                }
                "--file" => {
                    i += 1;
                    file_filter = args.get(i).cloned();
                }
                other => rest.push(other.to_string()),
            }
            i += 1;
        }
        let corpus = match methodology::Corpus::load(&root) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        };
        for (file, err) in corpus.parse_errors() {
            eprintln!("warning: {file} does not parse as YAML ({err}) — its spans are suspect");
        }
        if args[0] == "methodology-index" {
            for f in &corpus.files {
                for e in &f.entries {
                    println!("{}:{}-{}\t{}", f.rel, e.line_start, e.line_end, e.path);
                }
            }
            return;
        }
        let query = rest.join(" ");
        // EXIT 0 EVEN WHEN UNSUPPORTED, for the same reason `answer` does: the
        // MCP wrapper runs under `set -e` and the envelope IS the signal.
        let envelope = match args[0].as_str() {
            "methodology" => {
                methodology::answer_path_query(&corpus, &query, file_filter.as_deref())
            }
            "methodology-ask" => {
                methodology::answer_question(&corpus, &query, file_filter.as_deref())
            }
            // Order 569: `methodology-<something-we-do-not-have>` is an
            // INCAPABILITY, not a malformed invocation. Saying so is what lets a
            // caller tell a stale artifact from a bad question.
            other => unknown_subcommand(other),
        };
        // ORDER 523 (R2): self-verify before emitting. The methodology corpus
        // root IS the checkout, so citations resolve against `root`.
        // No ledger is loaded on this path, so there is nothing skipped to report.
        emit_verified_envelope(envelope, &root, &[]);
        return;
    }

    // ORDER 2937-xdxy. The background project embed: never blocks the forge
    // or the experts (fail-soft; exit 0 = complete, 3 = stopped early).
    if args[0] == "project-embed" {
        std::process::exit(tillandsias_plan::project_embed::cli(&args[1..]));
    }

    // ORDER 547. The whole-spec RAG corpus (openspec/specs + cheatsheets +
    // methodology) is a DIFFERENT corpus from the plan ledger, so — like
    // `methodology` — these run before (and independently of) the ledger load.
    // The crate stays network-free: `spec-index` chunks, `spec-retrieve` does
    // cosine top-k over caller-supplied embeddings, `spec-envelope` builds a
    // verifiable answer envelope. Embedding + synthesis are the caller's shell
    // job over `/v1`.
    if args[0].starts_with("spec-") {
        let mut root = root_for(&index);
        let mut out: Option<PathBuf> = None;
        let mut index_dir: Option<PathBuf> = None;
        let mut query_vec: Option<PathBuf> = None;
        // The question's words, one value for two readers: ORDER 1822-dmwz
        // feeds it to spec-retrieve's BM25 channel (--query-text; absent =
        // dense-only, byte-identical to before), and @trace order:1820-m2kq
        // feeds it to spec-floor's lexical-overlap signal (--query).
        let mut query_text: Option<String> = None;
        let mut chunks_json: Option<PathBuf> = None;
        let mut answer_file: Option<PathBuf> = None;
        // @trace order:1820-m2kq — a labelled question set (spec-refusal-calibrate).
        let mut questions: Option<PathBuf> = None;
        // ORDER 801-g9nn — the commit the INDEX was built at, which for a
        // retrieved answer is the frame the spans were read in and is NOT this
        // process's HEAD. A shared, mirror-backed index (801-a2by) is routinely
        // built by another harness at another commit; without this flag the
        // envelope would stamp the reader's own HEAD onto spans it never read
        // there, which is a worse lie than no stamp at all.
        let mut corpus_commit: Option<String> = None;
        // ORDER 2934-qdpy: spec-index --project indexes the whole project
        // (source by symbol, plan rows, manifests, a forge tier) with a
        // per-directory coverage report; --prev <dir> reuses unchanged files.
        let mut project = false;
        let mut prev: Option<PathBuf> = None;
        // ORDER 2937-xdxy: the git checkout whose log orders source by recency.
        let mut repo: Option<PathBuf> = None;
        let mut k = 8usize;
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--root" => {
                    i += 1;
                    if let Some(r) = args.get(i) {
                        root = PathBuf::from(r);
                    }
                }
                "--out" => {
                    i += 1;
                    out = args.get(i).map(PathBuf::from);
                }
                "--index-dir" => {
                    i += 1;
                    index_dir = args.get(i).map(PathBuf::from);
                }
                "--query-vec" => {
                    i += 1;
                    query_vec = args.get(i).map(PathBuf::from);
                }
                "--query-text" => {
                    i += 1;
                    query_text = args.get(i).cloned();
                }
                "--chunks-json" => {
                    i += 1;
                    chunks_json = args.get(i).map(PathBuf::from);
                }
                "--answer-file" => {
                    i += 1;
                    answer_file = args.get(i).map(PathBuf::from);
                }
                "--query" => {
                    i += 1;
                    query_text = args.get(i).cloned();
                }
                "--questions" => {
                    i += 1;
                    questions = args.get(i).map(PathBuf::from);
                }
                "--corpus-commit" => {
                    i += 1;
                    corpus_commit = args.get(i).cloned();
                }
                "--project" => project = true,
                "--prev" => {
                    i += 1;
                    prev = args.get(i).map(PathBuf::from);
                }
                "--repo" => {
                    i += 1;
                    repo = args.get(i).map(PathBuf::from);
                }
                "--k" => {
                    i += 1;
                    if let Some(v) = args.get(i) {
                        k = v.parse().unwrap_or(8);
                    }
                }
                other => {
                    eprintln!("error: unknown flag for {}: {other}", args[0]);
                    std::process::exit(2);
                }
            }
            i += 1;
        }

        match args[0].as_str() {
            "spec-index" => {
                let Some(out_dir) = out else {
                    eprintln!("error: spec-index requires --out <dir>");
                    std::process::exit(2);
                };
                if let Err(e) = std::fs::create_dir_all(&out_dir) {
                    eprintln!("error: cannot create {}: {e}", out_dir.display());
                    std::process::exit(1);
                }
                if project {
                    let t0 = std::time::Instant::now();
                    let mut pc = tillandsias_plan::project_corpus::chunk_project_corpus(
                        &root,
                        prev.as_deref(),
                    );
                    // 2937-xdxy: the project queue in value order (prose
                    // first, source newest-first, then tests, then the rest).
                    let repo = repo
                        .clone()
                        .or_else(|| root.join(".git").exists().then(|| root.clone()));
                    let recency = tillandsias_plan::project_corpus::file_recency(
                        &root,
                        repo.as_deref(),
                        pc.chunks[pc.base_count..].iter().map(|c| c.path.as_str()),
                    );
                    tillandsias_plan::project_corpus::order_by_value(&mut pc, &recency);
                    if let Err(e) = tillandsias_plan::project_corpus::write_outputs(&pc, &out_dir) {
                        eprintln!("error: write {}: {e}", out_dir.display());
                        std::process::exit(1);
                    }
                    // 2937-xdxy: the entry is born reporting its queue pending.
                    let queue = &pc.chunks[pc.base_count.min(pc.chunks.len())..];
                    if let Err(e) = tillandsias_plan::project_embed::write_progress(
                        &out_dir,
                        &tillandsias_plan::project_embed::initial_progress(queue),
                    ) {
                        eprintln!("error: write {}: {e}", out_dir.display());
                        std::process::exit(1);
                    }
                    // The coverage report goes to stderr: the build log.
                    for l in pc.coverage_lines() {
                        eprintln!("{l}");
                    }
                    let bytes: usize = pc.chunks.iter().map(|c| c.text.len()).sum();
                    eprintln!(
                        "coverage:total chunks={} files={} reused_files={} text_bytes={bytes} ms={}",
                        pc.chunks.len(),
                        pc.files.len(),
                        pc.reused_files,
                        t0.elapsed().as_millis()
                    );
                    println!(
                        "spec-index: {} chunks -> {}",
                        pc.chunks.len(),
                        out_dir.join("chunks.jsonl").display()
                    );
                    return;
                }
                let chunks = spec::chunk_corpus(&root);
                let chunks_path = out_dir.join("chunks.jsonl");
                let mut body = String::new();
                for c in &chunks {
                    match serde_json::to_string(c) {
                        Ok(line) => {
                            body.push_str(&line);
                            body.push('\n');
                        }
                        Err(e) => {
                            eprintln!("error: serialize chunk {}: {e}", c.id);
                            std::process::exit(1);
                        }
                    }
                }
                if let Err(e) = std::fs::write(&chunks_path, body) {
                    eprintln!("error: write {}: {e}", chunks_path.display());
                    std::process::exit(1);
                }
                println!(
                    "spec-index: {} chunks -> {}",
                    chunks.len(),
                    chunks_path.display()
                );
                return;
            }
            "spec-retrieve" => {
                let Some(dir) = index_dir else {
                    eprintln!("error: spec-retrieve requires --index-dir <dir>");
                    std::process::exit(2);
                };
                let Some(qv) = query_vec else {
                    eprintln!("error: spec-retrieve requires --query-vec <file>");
                    std::process::exit(2);
                };
                let chunks = read_chunks(&dir.join("chunks.jsonl"));
                let vectors = read_vectors(&dir.join("vectors.jsonl"));
                if chunks.len() != vectors.len() {
                    eprintln!(
                        "error: index is inconsistent — {} chunks but {} vectors (re-run spec-index + embed)",
                        chunks.len(),
                        vectors.len()
                    );
                    std::process::exit(1);
                }
                let query = read_query_vec(&qv);
                // ORDER 1822-dmwz: with --query-text, the pipeline's hybrid
                // ranking (dense + BM25 fused by RRF; scores stay cosine).
                let top = match query_text.as_deref() {
                    Some(text) => {
                        let lexical = spec::Bm25::from_chunks(&chunks);
                        let all: Vec<usize> = (0..vectors.len()).collect();
                        spec::hybrid_top_k(text, &query, &vectors, &lexical, &all, k)
                    }
                    None => spec::top_k(&query, &vectors, k),
                };
                // ORDER 821-73es. The score used to be dropped here, which is
                // why nothing downstream could tell "the corpus covers this"
                // from "the corpus was searched": cosine top-k always returns
                // k, so an out-of-corpus question yields k confident-looking
                // citations. Carrying the similarity is the prerequisite for
                // any refusal — a threshold cannot be applied to a number that
                // was thrown away.
                let selected: Vec<spec::ScoredChunk> = top
                    .iter()
                    .map(|(idx, score)| spec::ScoredChunk {
                        chunk: chunks[*idx].clone(),
                        score: *score,
                    })
                    .collect();
                match serde_json::to_string_pretty(&selected) {
                    Ok(s) => println!("{s}"),
                    Err(e) => {
                        eprintln!("error: serialize retrieval result: {e}");
                        std::process::exit(1);
                    }
                }
                return;
            }
            "spec-floor" => {
                // ORDER 821-73es. The coverage decision for the shell
                // spec_answer path: apply the grounded pipeline's dual
                // retrieval floors (spec::apply_retrieval_floors — ONE
                // implementation, no drift) to a spec-retrieve result.
                // Covered: the kept chunks, the same array shape
                // spec-retrieve emits. Out of coverage: a typed refusal
                // OBJECT carrying the best score and the ready-made reason,
                // so the caller refuses instead of dressing k
                // real-but-irrelevant citations as a confident answer.
                let Some(cj) = chunks_json else {
                    eprintln!("error: spec-floor requires --chunks-json <file>");
                    std::process::exit(2);
                };
                let scored = read_scored_chunks_array(&cj);
                // @trace order:1820-m2kq — all four thresholds; --query
                // (optional) arms the lexical-overlap check.
                let t = spec::RefusalThresholds::from_env();
                let (min_score, refusal) = (t.min_score, t.refusal);
                match spec::apply_refusal_rule(scored, query_text.as_deref(), &t) {
                    spec::FloorDecision::Keep(kept) => match serde_json::to_string_pretty(&kept) {
                        Ok(s) => println!("{s}"),
                        Err(e) => {
                            eprintln!("error: serialize floor result: {e}");
                            std::process::exit(1);
                        }
                    },
                    spec::FloorDecision::OutOfCoverage { best, rule } => {
                        let refused = serde_json::json!({
                            "refused": "out-of-coverage",
                            "rule": rule.as_str(),
                            "best": best,
                            "refusal_floor": refusal,
                            "min_score": min_score,
                            "margin_floor": t.margin,
                            "lexical_floor": t.lexical,
                            "reason": spec::refusal_reason("full", best, rule, &t),
                        });
                        println!("{refused}");
                    }
                }
                return;
            }
            "spec-refusal-calibrate" => {
                // ORDER 1820-m2kq. Calibration instrument for the refusal
                // rule: embed every labelled question against the live
                // index (ONE index load, not one per question), and emit the
                // signals plus the verdict of the floor-only rule and the
                // current (env/default) rule, one TSV row per question.
                // scripts/lua/measure-margin-bands.lua drives
                // it and reduces the rows to confusion counts.
                let (Some(dir), Some(qf)) = (index_dir, questions) else {
                    eprintln!(
                        "error: spec-refusal-calibrate requires --index-dir <dir> --questions <file.jsonl|file.tsv>"
                    );
                    std::process::exit(2);
                };
                let chunks = read_chunks(&dir.join("chunks.jsonl"));
                let vectors = read_vectors(&dir.join("vectors.jsonl"));
                if chunks.len() != vectors.len() || chunks.is_empty() {
                    eprintln!(
                        "error: index is inconsistent — {} chunks but {} vectors",
                        chunks.len(),
                        vectors.len()
                    );
                    std::process::exit(1);
                }
                let marker = |name: &str| {
                    std::fs::read_to_string(dir.join(name))
                        .ok()
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                };
                // 2693-masq: the index's .model names the embedder (as
                // run_retrieve and resolve_embed_pair do, #2217): the query
                // prefix and the floor must belong to the model that wrote
                // the vectors. The env only fills in for a markerless index.
                let base = std::env::var("TILLANDSIAS_EMBED_ENDPOINT")
                    .ok()
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "http://localhost:11434/v1".to_string());
                // 2844-7aax: the fallback follows the backend (a Lemonade
                // endpoint gets a Lemonade id), and an ollama name against
                // Lemonade is refused by name rather than sent to 404.
                let requested = marker(".model").or_else(|| {
                    std::env::var("TILLANDSIAS_EMBED_MODEL")
                        .ok()
                        .filter(|s| !s.is_empty())
                });
                let model = tillandsias_plan::spec_index::embed_model_for_endpoint(
                    &base,
                    requested.as_deref(),
                )
                .unwrap_or_else(|refusal| {
                    eprintln!("error: {refusal} (endpoint {base})");
                    std::process::exit(1);
                });
                let query_prefix = tillandsias_plan::spec_index::query_prefix_for(
                    &model,
                    marker(".prefix").as_deref(),
                );
                let text = std::fs::read_to_string(&qf).unwrap_or_else(|e| {
                    eprintln!("error: read {}: {e}", qf.display());
                    std::process::exit(1);
                });
                // (band, corpus, question). A .tsv is a measure-bands result
                // (band first, question last — the relabelled-561 ground
                // truth); anything else is the {band,corpus,q} JSONL.
                let is_tsv = qf.extension().is_some_and(|e| e == "tsv");
                let mut rows: Vec<(String, String, String)> = Vec::new();
                for (n, line) in text.lines().enumerate() {
                    if line.trim().is_empty() {
                        continue;
                    }
                    if is_tsv {
                        if n == 0 && line.starts_with("band\t") {
                            continue;
                        }
                        let cols: Vec<&str> = line.split('\t').collect();
                        if cols.len() < 3 {
                            continue;
                        }
                        rows.push((
                            cols[0].to_string(),
                            cols[1].to_string(),
                            cols[cols.len() - 1].to_string(),
                        ));
                    } else {
                        match serde_json::from_str::<serde_json::Value>(line) {
                            Ok(v) => {
                                let s = |key: &str| {
                                    v.get(key)
                                        .and_then(|x| x.as_str())
                                        .unwrap_or("")
                                        .to_string()
                                };
                                rows.push((s("band"), s("corpus"), s("q")));
                            }
                            Err(e) => {
                                eprintln!("error: {}:{}: {e}", qf.display(), n + 1);
                                std::process::exit(1);
                            }
                        }
                    }
                }
                let rule_t = spec::RefusalThresholds::from_env();
                let floor_only = rule_t.floor_only();
                let verdict = |d: spec::FloorDecision| match d {
                    spec::FloorDecision::Keep(_) => "answer".to_string(),
                    spec::FloorDecision::OutOfCoverage { rule, .. } => {
                        format!("refuse:{}", rule.as_str())
                    }
                };
                let fmt = |o: Option<f32>| o.map(|x| format!("{x:.4}")).unwrap_or_default();
                println!(
                    "band\tcorpus\tbest\tmedian\tmargin\tlexical\tterms\ttop1_kind\ttop1_path\tfloor_rule\tnew_rule\tquestion"
                );
                let mut measured = 0usize;
                for (band, corpus, q) in &rows {
                    let input = format!("{query_prefix}{q}");
                    let Some(qv) = tillandsias_plan::pipeline::embed_query(
                        &base,
                        &model,
                        &input,
                        std::time::Duration::from_secs(60),
                    ) else {
                        eprintln!("EMBED-FAIL\t{corpus}\t{q}");
                        continue;
                    };
                    let scored: Vec<spec::ScoredChunk> = spec::top_k(&qv, &vectors, k)
                        .iter()
                        .map(|(idx, score)| spec::ScoredChunk {
                            chunk: chunks[*idx].clone(),
                            score: *score,
                        })
                        .collect();
                    let sig = spec::refusal_signals(&scored, Some(q));
                    let (kind, path) = scored
                        .first()
                        .map(|sc| (sc.chunk.kind.clone(), sc.chunk.path.clone()))
                        .unwrap_or_default();
                    let old = verdict(spec::apply_refusal_rule(
                        scored.clone(),
                        Some(q),
                        &floor_only,
                    ));
                    let new = verdict(spec::apply_refusal_rule(scored, Some(q), &rule_t));
                    println!(
                        "{band}\t{corpus}\t{:.4}\t{}\t{}\t{}\t{}\t{kind}\t{path}\t{old}\t{new}\t{q}",
                        sig.best,
                        fmt(sig.median),
                        fmt(sig.margin),
                        fmt(sig.lexical),
                        sig.query_terms
                    );
                    measured += 1;
                }
                eprintln!(
                    "spec-refusal-calibrate: measured {measured}/{} questions with {model} (k={k}, prefix={query_prefix:?}) over {} chunks via {base}",
                    rows.len(),
                    chunks.len()
                );
                return;
            }
            "spec-envelope" => {
                let Some(cj) = chunks_json else {
                    eprintln!("error: spec-envelope requires --chunks-json <file>");
                    std::process::exit(2);
                };
                let chunks = read_chunks_array(&cj);
                let answer = match &answer_file {
                    Some(f) => std::fs::read_to_string(f).unwrap_or_default(),
                    None => {
                        let mut buf = String::new();
                        let _ = std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf);
                        buf
                    }
                };
                let mut envelope = spec::build_envelope(answer.trim(), &chunks, &root);
                // ORDER 801-g9nn. Applied BEFORE `emit_verified_envelope`, whose
                // own default stamp only fills citations that still have no
                // frame — so the index's commit wins over this process's HEAD
                // wherever the two differ, which is the whole point.
                if let Some(sha) = corpus_commit.as_deref() {
                    envelope = envelope.with_default_citation_commit(sha.trim());
                }
                // Spec corpus, not the ledger: nothing skipped to report here.
                emit_verified_envelope(envelope, &root, &[]);
                return;
            }
            other => {
                eprintln!("error: unknown spec subcommand '{other}'");
                std::process::exit(2);
            }
        }
    }

    // ORDER 582-nqw5. The loop_status overlay is a DIFFERENT corpus from the
    // plan ledger — prose, not keyed records — so its commands run before (and
    // independently of) the ledger load: a checkout with a broken
    // plan/index.yaml must still be able to read, append, and compact its
    // loop_status. The target defaults to plan/loop_status.md unless `--index`
    // named something else explicitly.
    if matches!(
        args[0].as_str(),
        "loop-status"
            | "loop-status-append"
            | "loop-status-compact"
            | "loop-status-fragments"
            | "loop-status-verify"
    ) {
        let base = if index_explicit {
            index.clone()
        } else {
            PathBuf::from(loop_status::DEFAULT_BASE)
        };
        run_loop_status(&args, &base);
        return;
    }

    // FRAGMENT-AWARE by default. Every read path must go through the same
    // overlay: a reader that forgets fragments reports a stale ledger with total
    // confidence, and if the CLI, the MCP server and the expert disagree about
    // what the plan says, the retrieval surface is worse than useless.
    // ORDER 816-kq2z: handled BEFORE the ledger load below, which these
    // three never use and which costs 132ms of their 133ms.
    if dispatch_fragment_only(&subcommand, &args) {
        return;
    }

    let ledger = match Ledger::load_with_fragments(&index) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    };
    // A fragment that cannot be parsed is SKIPPED so one bad file never makes
    // the whole plan unreadable — but skipping it quietly would lose filed work
    // with no signal, which this project refuses on principle.
    //
    // ORDER 796-4ydb — THE WARNING IS NOT THE FIX, AND USED TO BE THE WHOLE OF
    // IT. This loop printed exactly this sentence and the process exited 0, so
    // `plan_answer`, `plan_next`, the batch selector, burndown and every
    // closure check answered from a ledger they had been TOLD was partial, at
    // full confidence. The sentence stays — it is how the defect was found —
    // but it is now the human rendering of a typed condition the fold carries
    // (`Ledger::skipped_fragments`), and the two surfaces that can act on it do:
    //
    //   * `check` NAMES the file on stdout and downgrades its verdict from
    //     `ok:` to `incomplete:`, and refuses — exit 3 — only under
    //     `--strict-fragments`. The release preflight and the plan-only push
    //     lane opt in; `build.sh` does not, because it runs on every host.
    //   * `answer` / `next` DEGRADE BUT REPORT: the envelope carries
    //     `skipped_sources`, so an MCP client can see the answer is drawn from
    //     a partial corpus without parsing stderr prose.
    //
    // WHY NOT REFUSE EVERYWHERE. Two reasons, and 699-dycj states the second as
    // a design constraint on anyone who touches this. First, the tooling needed
    // to FIX a bad fragment is this same binary, and the agents doing the
    // fixing bootstrap by asking the plan what to do — a reader that hard-fails
    // would wedge every host on the one file nobody can then look up. Second,
    // an unconditional refusal turns one host's typo into every other host's
    // red build, converting a local error into a fleet outage.
    //
    // Read from the LEDGER, not by re-scanning: the fold already listed what it
    // skipped, and a second scan of a directory other hosts append to can
    // disagree with the first.
    for bad in ledger.skipped_fragments() {
        eprintln!(
            "warning: ledger fragment {} does not parse and was SKIPPED — its contents are not in the answers below",
            bad.display()
        );
    }

    let schema_path = index
        .parent()
        .map(|d| d.join("schema.yaml"))
        .unwrap_or_else(|| PathBuf::from("plan/schema.yaml"));
    let schema = Schema::load(&schema_path).unwrap_or_else(|_| Schema::minimal());

    match args[0].as_str() {
        "capability-matrix" => {
            // ORDER 808-7yrd. The fleet capability matrix, folded from the
            // `capabilities:` channel of the SAME fragments every other channel
            // uses.
            //
            // NOT named `capabilities` — that arm is taken by order 569 and
            // reports this BINARY's subcommand set. Two meanings of the word,
            // and a reader who conflates them gets a confident wrong answer.
            //
            // One line per host, then its schedulable triples. `legacy_tier` is
            // printed as DERIVED context, never as the routing input: a single
            // string cannot express "GPU present, no lane", which is the state
            // every WSL2 host is in.
            // ORDER 846-idhn. The base now CARRIES capability rows (compaction
            // serialises the channel), so reading only plan/index.d/ would show
            // an empty matrix the moment a fold consumed the fragments — the
            // exact silent-emptiness this channel exists to avoid. The base is
            // presented as a synthetic fragment; precedence is the row's own
            // (ts, host), so its position in the slice does not matter.
            // 864-v8kr: the base splice lives inside the fold now, so this
            // reads the base and hands it over rather than hand-rolling a
            // synthetic fragment that a third caller would not know to build.
            let frags = tillandsias_plan::fragments::load_all(&index);
            let base_doc: serde_yaml::Value = std::fs::read_to_string(&index)
                .ok()
                .and_then(|raw| serde_yaml::from_str(&raw).ok())
                .unwrap_or(serde_yaml::Value::Null);
            let (matrix, skipped) =
                tillandsias_plan::fragments::fold_capabilities_with_base(&base_doc, &frags);

            // ORDER 847-wgy4. `--hosts` is the ROUTING projection: one line
            // per distinct host_id, sorted (BTreeMap order), as
            //   <host_id>\t<derived_tier>\t<accels>
            // where accels is a comma-joined, sorted union across the host's
            // loci of `<class>:<vendor>:<usable|unusable>` for every gpu/npu
            // device, or `none`. The selector consumes this to (a) rank a
            // host among the matrix's hosts for collision-free epic routing
            // and (b) decide which accelerator tags the host can serve.
            // Sorted, deterministic, and machine-parseable — the human view
            // below stays the human view.
            if args.iter().any(|a| a == "--hosts") {
                let mut hosts: std::collections::BTreeMap<
                    &str,
                    (String, std::collections::BTreeSet<String>),
                > = std::collections::BTreeMap::new();
                for ((host_id, _locus), entry) in &matrix {
                    let tier = entry.document["legacy_tier"].as_str().unwrap_or("unknown");
                    let slot = hosts
                        .entry(host_id.as_str())
                        .or_insert_with(|| (tier.to_string(), Default::default()));
                    // Newest-locus tier wins only when the stored one is
                    // unknown/cpu — a machine is at least its most capable
                    // locus.
                    if slot.0 == "unknown" || (slot.0 == "cpu" && tier != "unknown") {
                        slot.0 = tier.to_string();
                    }
                    if let Some(devices) = entry.document["devices"].as_sequence() {
                        for d in devices {
                            let class = d["device_class"].as_str().unwrap_or("");
                            if class != "gpu" && class != "npu" {
                                continue;
                            }
                            let vendor = d["vendor"].as_str().unwrap_or("unknown");
                            let usable = if d["usable"].as_bool() == Some(true) {
                                "usable"
                            } else {
                                "unusable"
                            };
                            slot.1.insert(format!("{class}:{vendor}:{usable}"));
                        }
                    }
                }
                for (host_id, (tier, accels)) in &hosts {
                    let accel_csv = if accels.is_empty() {
                        "none".to_string()
                    } else {
                        accels.iter().cloned().collect::<Vec<_>>().join(",")
                    };
                    println!("{host_id}\t{tier}\t{accel_csv}");
                }
                log_cli_usage(&subcommand, "answered", start_time.elapsed().as_millis());
                return;
            }

            // ORDER 805-r98w, second half. `--by-hardware` is the SUBSTRATE-
            // CONTROL projection: the matrix keyed on (hardware fingerprint,
            // substrate) instead of on hostname, so rows sharing a machine
            // model sit together and the substrate is the only free variable
            // between them.
            //
            // WHY THIS ARM EXISTS AT ALL. `fragments::group_by_hardware` and
            // `HardwareGroup::isolates_substrate` landed with four tests and
            // NO production caller — the grouping was computable but not
            // reachable, so every actual reader of the matrix still keyed on
            // hostname and the control the order was filed to obtain could not
            // be asked for. A function nobody can invoke does not deliver the
            // capability; this is the face that does.
            //
            // WHAT IT PRINTS, and why the negative answer is the point:
            //   hardware  <fingerprint>  loci=<n>  control=<yes|no>  <locus:host ...>
            //   unidentified  <locus>:<host_id>
            // `control=no` is the expected reading today. yolanda and yoga were
            // asserted for weeks to be a twin pair and are not — hw2-f4e46bd13a0220cf
            // against hw2-e94acbd479cb8b80, different SKU, core counts and iGPU
            // bin. A caller must be able to ASK whether a control exists and be
            // told no, rather than read a grouping and assume one does; that
            // assumption is the whole defect this order removed.
            //
            // Unidentified rows are listed, never bucketed. A document with no
            // fingerprint means the probe refused to identify the machine, and
            // two machines that both failed to identify themselves are not
            // thereby the same machine — grouping them would manufacture the
            // false twin this order exists to prevent. Absent and
            // "identified as nothing" are different facts (843-624y).
            if args.iter().any(|a| a == "--by-hardware") {
                let (groups, unidentified) =
                    tillandsias_plan::fragments::group_by_hardware(&matrix);
                for g in &groups {
                    let obs = g
                        .observations
                        .iter()
                        .map(|(locus, host)| format!("{locus}:{host}"))
                        .collect::<Vec<_>>()
                        .join(" ");
                    let control = if g.isolates_substrate() { "yes" } else { "no" };
                    println!(
                        "hardware\t{}\tloci={}\tcontrol={}\t{}",
                        g.fingerprint,
                        g.observations.len(),
                        control,
                        obs
                    );
                }
                for (locus, host) in &unidentified {
                    println!("unidentified\t{locus}:{host}");
                }
                log_cli_usage(&subcommand, "answered", start_time.elapsed().as_millis());
                return;
            }

            // ORDER 861-n7f5. `--cpu-flags` is the ENGINE-DISPATCH projection:
            // one line per distinct host_id, sorted, as
            //   <host_id>\t<flags-csv>
            // where flags is the sorted union, across the host's loci, of
            // `cpu_flags` on every cpu-class device, or `none` when the host
            // published a row that carries none.
            //
            // WHY THIS EXISTS RATHER THAN A SECOND INLINE PROBE. 861-n7f5's
            // check must refuse an engine build that ignores vector features
            // the HOST advertises, and criterion 3 requires the host's half of
            // that comparison come from the published capability row — the
            // accel_probe document already carries `cpu_flags` — never from a
            // fresh `/proc/cpuinfo` read inside the checking script. 859-b2zc
            // is the standing reminder of what re-derivation costs: three
            // scripts re-implemented one probe and all three got it wrong the
            // same way. The matrix is the single source; this arm is its
            // machine-readable face.
            //
            // A host absent from the matrix prints NOTHING rather than an
            // empty-flag line: absent and "reported no flags" are different
            // facts and the caller must be able to tell them apart (843-624y).
            if args.iter().any(|a| a == "--cpu-flags") {
                let mut hosts: std::collections::BTreeMap<
                    &str,
                    std::collections::BTreeSet<String>,
                > = std::collections::BTreeMap::new();
                for ((host_id, _locus), entry) in &matrix {
                    let slot = hosts.entry(host_id.as_str()).or_default();
                    if let Some(devices) = entry.document["devices"].as_sequence() {
                        for d in devices {
                            if d["device_class"].as_str() != Some("cpu") {
                                continue;
                            }
                            if let Some(flags) = d["cpu_flags"].as_sequence() {
                                for f in flags {
                                    if let Some(s) = f.as_str() {
                                        let s = s.trim().to_ascii_lowercase();
                                        if !s.is_empty() {
                                            slot.insert(s);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                let want = args
                    .iter()
                    .position(|a| a == "--cpu-flags")
                    .and_then(|i| args.get(i + 1))
                    .filter(|a| !a.starts_with("--"))
                    .map(|a| a.to_ascii_lowercase());
                for (host_id, flags) in &hosts {
                    if want
                        .as_ref()
                        .is_some_and(|w| host_id.to_ascii_lowercase() != *w)
                    {
                        continue;
                    }
                    let csv = if flags.is_empty() {
                        "none".to_string()
                    } else {
                        flags.iter().cloned().collect::<Vec<_>>().join(",")
                    };
                    println!("{host_id}\t{csv}");
                }
                log_cli_usage(&subcommand, "answered", start_time.elapsed().as_millis());
                return;
            }

            // ORDER 843-624y. EMPTY IS NOT THE SAME FACT AS UNREPORTED, and
            // until now this arm could not tell them apart: it printed
            // "0 rows" and exited 0, which reads identically to a healthy
            // fleet that simply has not probed yet. It printed exactly that
            // for four days while the channel's only two rows sat destroyed by
            // compaction, and 808-7yrd — the packet that DELIVERED the channel
            // — read `completed` the whole time.
            //
            // The known-host set is taken from the per-host attestation
            // ledgers, which is a PROXY and is stated as one: a host appears
            // there once it has completed a full-mode cycle, so it answers
            // "which hosts are real and working", not "which hosts should
            // report capabilities". A host that has never run a cycle is
            // invisible here, and that is the right failure direction — better
            // to under-claim the fleet than to invent members of it.
            let attest_dir = index
                .parent()
                .map(|d| d.join("mo-full-attestations.d"))
                .unwrap_or_default();
            let mut known: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
            if let Ok(entries) = std::fs::read_dir(&attest_dir) {
                for e in entries.flatten() {
                    let p = e.path();
                    if p.extension().and_then(|x| x.to_str()) == Some("md")
                        && let Some(stem) = p.file_stem().and_then(|s| s.to_str())
                        && stem != "README"
                    {
                        known.insert(stem.to_string());
                    }
                }
            }
            let reporting: std::collections::BTreeSet<&str> =
                matrix.keys().map(|(h, _)| h.as_str()).collect();
            let missing: Vec<&String> = known
                .iter()
                .filter(|h| !reporting.contains(h.as_str()))
                .collect();

            if matrix.is_empty() {
                if known.is_empty() {
                    println!(
                        "capability-matrix: 0 rows, and NO KNOWN HOSTS — nothing has completed a full-mode cycle here, so the fleet is unknown rather than silent"
                    );
                } else {
                    println!(
                        "capability-matrix: 0 rows — UNREPORTED by all {} known host(s): {}. This is a GAP, not an empty fleet: every one of these has completed a cycle and none has contributed a capability row.",
                        known.len(),
                        known
                            .iter()
                            .map(String::as_str)
                            .collect::<Vec<_>>()
                            .join(", ")
                    );
                }
            } else {
                println!(
                    "capability-matrix: {} row(s), {} of {} known host(s) reporting{}",
                    matrix.len(),
                    reporting.len(),
                    known.len(),
                    if missing.is_empty() {
                        String::new()
                    } else {
                        format!(
                            " — SILENT: {}",
                            missing
                                .iter()
                                .map(|s| s.as_str())
                                .collect::<Vec<_>>()
                                .join(", ")
                        )
                    }
                );
            }
            for ((host_id, locus), entry) in &matrix {
                let kind = entry.document["host"]["host_kind"]
                    .as_str()
                    .unwrap_or("unknown");
                let source = entry.document["host"]["host_id_source"]
                    .as_str()
                    .unwrap_or("unknown");
                let tier = entry.document["legacy_tier"].as_str().unwrap_or("unknown");
                println!(
                    "host:{host_id}\tlocus:{locus}\tkind:{kind}\tid_source:{source}\tderived_tier:{tier}\tts:{}\twriter:{}\tfrom:{}",
                    entry.ts, entry.host, entry.source
                );
                // Machine RAM, when the contributing context knows it. This is
                // deliberately NOT a field on the Rust `HostInfo` (adding one
                // would give a second home to a value DeviceRecord already
                // owns), so without printing it here the number is carried in
                // the ledger and visible to nobody — the write-only field this
                // milestone keeps collecting. Printing it is the cheap half of
                // that fix; typing it waits for a consumer that needs
                // machine-capacity RAM as distinct from context-available RAM.
                //
                // Two loci legitimately disagree: this machine's guest reports
                // its 7.3 GB VM slice and Windows reports 15.2 GB installed.
                // Neither is wrong, which is why the figure is printed per-row
                // rather than once per host.
                if let Some(ram) = entry.document["host"]["system_ram_gb"].as_f64() {
                    println!("  machine_ram_gb: {ram:.2}");
                }
                // ORDER 1254-47xd, EXIT CRITERION 5. Say which of the two
                // readings above is an INPUT and which is an OUTPUT, because
                // they print together and nothing marked the difference.
                //
                // MEASURED COST: on 2026-09-18 one host read `derived_tier:
                // gpu-rocm` as "a ROCm lane exists" and another read
                // `present-unscheduled` as "no GPU lane exists", from these same
                // two lines, and BOTH were acting reasonably. `derived_tier` is
                // what dev-inference-ensure.sh BRANCHES ON to pass /dev/kfd and
                // /dev/dri — it describes what the wiring was told to do.
                // `schedulable` and `present-unscheduled` are PROBED: they
                // describe what was found afterwards. A tier that names an
                // accelerator is not evidence the accelerator was reached.
                //
                // Printed as its own line, and the existing keys and values are
                // untouched: the fleet-heartbeat matcher reads whatever
                // vocabulary this command publishes, so renaming a key to carry
                // the distinction would move the defect into that reader.
                println!(
                    "  reading: derived_tier above is a ROUTING INPUT (what the wiring was told \
                     to do); schedulable/present-unscheduled below are PROBED OUTPUTS (what was \
                     found) — a tier naming an accelerator is not evidence it was reached"
                );
                let triples = tillandsias_plan::fragments::schedulable_triples(&entry.document);
                if triples.is_empty() {
                    println!("  schedulable: none");
                }
                for (class, lane, engine) in &triples {
                    println!("  schedulable: {class}/{lane}/{engine}");
                }
                // Order 850-bif2: a USABLE device that produced no triple is
                // otherwise invisible here — the matrix showed a working RTX
                // A5000 on no line at all, which read as "this host has
                // nothing" instead of "this host has hardware no engine
                // covers". Name it, with its uncovered lanes, so the gap is
                // an engineering problem someone can see.
                if let Some(devices) = entry.document["devices"].as_sequence() {
                    for d in devices {
                        // ORDER 1011-zp59. A device left unscheduled by POLICY
                        // belongs on this line whatever `usable` says, and it
                        // is reported with ITS OWN reason.
                        //
                        // lenovinha's Vega has no ROCm runtime, so `usable` is
                        // false and the unusable arm below would print
                        // `present-unusable (rocm-runtime-missing)` — literally
                        // true, and read by everyone as "this device does not
                        // work". It works: measured through Vulkan, fully
                        // resident. It is simply beaten 3-5x by the discrete
                        // card beside it and is left off on purpose.
                        //
                        // Printing the policy reason here rather than flipping
                        // `usable` upstream keeps the capability reading honest
                        // (no Vulkan lane was probed) while making the row's
                        // IMPLICATION true, which is the whole defect.
                        if let Some(policy) = d["policy_unscheduled"].as_str() {
                            println!(
                                "  present-unscheduled: {}/{} ({})",
                                d["device_class"].as_str().unwrap_or("?"),
                                d["name"].as_str().unwrap_or("?"),
                                policy
                            );
                            continue;
                        }
                        if d["usable"].as_bool() != Some(true) {
                            continue;
                        }
                        let class = d["device_class"].as_str().unwrap_or("?");
                        let scheduled = triples.iter().any(|(c, _, _)| c == class);
                        if scheduled {
                            continue;
                        }
                        let lanes: Vec<&str> = d["lanes"]
                            .as_sequence()
                            .map(|ls| ls.iter().filter_map(|l| l.as_str()).collect())
                            .unwrap_or_default();
                        println!(
                            "  present-unscheduled: {}/{} (usable; no engine covers lanes [{}])",
                            class,
                            d["name"].as_str().unwrap_or("?"),
                            lanes.join(",")
                        );
                    }
                }
                // Measurements the matrix will not place (order 810-jeg7). An
                // unlocated number is refused rather than shown as a plain
                // figure, because the locus difference has been measured at
                // 5-10% on the embed arm — enough to have inverted a cross-host
                // conclusion once. Reported rather than dropped: a measurement
                // discarded in silence is indistinguishable from one never
                // taken.
                let (placed, unplaced) =
                    tillandsias_plan::fragments::partition_measurements(&entry.document);
                for meas in &placed {
                    println!(
                        "  measured: {}/{} suite:{} decode_tps:{}",
                        meas["device"].as_str().unwrap_or("?"),
                        meas["engine"].as_str().unwrap_or("?"),
                        meas["workload_suite"].as_str().unwrap_or("unstated"),
                        meas["decode_tps"].as_f64().unwrap_or(f64::NAN)
                    );
                }
                for (meas, why) in &unplaced {
                    println!(
                        "  measurement-refused: {}/{} ({why})",
                        meas["device"].as_str().unwrap_or("?"),
                        meas["engine"].as_str().unwrap_or("?")
                    );
                }
                // Present-unusable devices are reported BESIDE the schedulable
                // set, because "present but unreachable" and "absent" are
                // different engineering problems (806-2r4s) and a matrix that
                // shows only what is schedulable cannot tell them apart.
                if let Some(devices) = entry.document["devices"].as_sequence() {
                    for d in devices {
                        // ORDER 1011-zp59. A policy-unscheduled device was
                        // already reported above with its own reason. Falling
                        // through to here would print BOTH lines for one
                        // device, and the `present-unusable` one is exactly the
                        // false implication this order removes — so the row
                        // would still carry it, now contradicted two lines up.
                        if d["policy_unscheduled"].as_str().is_some() {
                            continue;
                        }
                        if d["usable"].as_bool() == Some(false) {
                            // `os_status` is printed BESIDE the reason, not
                            // folded into it, because they are two independent
                            // facts and 806-2r4s is precisely about not
                            // collapsing them. Windows calls this NPU healthy
                            // AND we cannot reach it; a reader who sees only
                            // the reason cannot tell "the OS says it is
                            // broken" from "the OS says it is fine and our
                            // lanes cannot get to it" — which are different
                            // engineering problems. Omitted when the
                            // contributing context did not report one, rather
                            // than guessed.
                            let os_status = d["os_status"]
                                .as_str()
                                .map(|s| format!(" os_status:{s}"))
                                .unwrap_or_default();
                            println!(
                                "  present-unusable: {}/{} ({}){os_status}",
                                d["device_class"].as_str().unwrap_or("?"),
                                d["name"].as_str().unwrap_or("?"),
                                d["unusable_reason"].as_str().unwrap_or("unstated")
                            );
                        }
                    }
                }
            }
            // Reported, never silent: a row that could not be keyed is
            // indistinguishable from a host that never contributed unless the
            // reader is told, and "the matrix looks empty" is exactly the
            // symptom a misfiled row produces.
            for s in &skipped {
                println!("skipped: {} ({})", s.source, s.reason);
            }
        }
        "fragments" => {
            // Report the overlay's state and whether compaction is eligible.
            // Read-only: compaction itself is a separate, deliberate act.
            let d = tillandsias_plan::fragments::drift(&index);
            println!("{}", d.verdict());
            for f in tillandsias_plan::fragments::load_all(&index) {
                emit(&format!("fragment: {}", f.name));
            }
            for bad in tillandsias_plan::fragments::malformed(&index) {
                emit(&format!("malformed: {}", bad.display()));
            }
        }
        "compact" => {
            // Fold every fragment into the base and delete EXACTLY the ones
            // folded.
            //
            // Two rules make this safe, and both are easy to break:
            //   1. Delete by NAME, never by glob. A fragment written by another
            //      host while this ran has not been folded, and globbing it away
            //      would silently destroy filed work — the classic
            //      GC-versus-writer race.
            //   2. VALIDATE the candidate before replacing the base. A
            //      compaction that emits a malformed base is worse than no
            //      compaction at all.
            //
            // The fold itself is TEXT-LEVEL and format-preserving
            // (fragments::compact_text): the base is never re-serialized, so
            // every comment and the exact item indentation survive BY
            // CONSTRUCTION, and the appended packets/events are emitted in the
            // shape `edit::append_event`/`push_event` recognize. A YAML
            // round-trip would drop ~120 operator comment lines and re-indent
            // list items to column 0, silently breaking every future event
            // append — the refusal-to-round-trip rationale that preceded this
            // implementation is recorded in packet
            // format-preserving-ledger-compaction.
            // A MUTATING SUBCOMMAND MUST NOT RUN ON AN UNRECOGNISED FLAG, and
            // `--help` must never BE the mutation.
            //
            // This arm read none of its arguments until 2026-08-22: every token
            // after `compact` — `--help`, `--dry-run`, a typo — was ignored and
            // the fold executed regardless. So asking the command what it did
            // was the same act as running it, on the one ledger command
            // carrying a p0 (843-624y) and a standing operator prohibition. It
            // was found exactly that way, by an agent running `compact --help`
            // to read usage and folding 27 live fragments instead.
            //
            // The safety added for 843-624y held — the three unfoldable
            // fragments were refused and survived — which is why this cost a
            // revert and not data. Two defects, one of them latent: the arm
            // was unsafe to INVOKE long before it was safe to RUN.
            let mut dry_run = false;
            for a in &args[1..] {
                match a.as_str() {
                    "--help" | "-h" => {
                        println!("usage: tillandsias-plan compact [--dry-run]");
                        println!();
                        println!("Folds every foldable fragment in plan/index.d/ into the base");
                        println!("plan/index.yaml and deletes EXACTLY the ones folded. MUTATING.");
                        println!();
                        println!(
                            "  --dry-run, -n   validate the fold and report it; write nothing"
                        );
                        println!();
                        println!("`tillandsias-plan fragments` reports overlay state read-only.");
                        return;
                    }
                    "--dry-run" | "-n" => dry_run = true,
                    other => {
                        eprintln!(
                            "error: compact: unknown argument {other:?} — refusing rather than \
                             compacting, because this command mutates the ledger"
                        );
                        std::process::exit(2);
                    }
                }
            }
            let c = match tillandsias_plan::fragments::compact_text(&index) {
                Ok(c) => c,
                Err(e) => {
                    eprintln!(
                        "error: compaction REFUSED — {e}\n\x20 the base is UNCHANGED and every \
                         fragment is intact — reading is already transparent, so nothing is \
                         blocked by staying uncompacted"
                    );
                    std::process::exit(1);
                }
            };
            // ORDER 843-624y. Fragments whose records the rendered candidate
            // does NOT carry are refused rather than consumed, and they are
            // REPORTED. Silence would trade one failure for another: before
            // this fix such a fragment was DELETED having contributed nothing;
            // if we merely skipped it, it would accumulate forever with nobody
            // told why compaction stopped shrinking the base.
            //
            // Loud on purpose. A refusal means a fragment shape the fold cannot
            // absorb — a defect in the writer or in the fold, to be FIXED, not
            // a file to route around.
            if !c.refused.is_empty() {
                eprintln!(
                    "warning: {} fragment(s) NOT consumed — the compacted base would not carry \
                     their records, so they are left on disk rather than deleted (843-624y):",
                    c.refused.len()
                );
                for (path, gaps) in &c.refused {
                    eprintln!("  {}", path.display());
                    for g in gaps {
                        eprintln!("      {g}");
                    }
                }
            }
            if c.consumed.is_empty() {
                if c.refused.is_empty() {
                    println!("ok: nothing to compact (0 fragments)");
                } else {
                    println!(
                        "ok: nothing compacted — all {} fragment(s) refused (see above)",
                        c.refused.len()
                    );
                }
                return;
            }
            // The gate: the merged ledger must load AND pass integrity before it
            // is allowed to replace a working base.
            //
            // The candidate is validated with the SAME archived-id set the live
            // loader uses. An empty set here would flag every `depends_on` that
            // points at an archived (done) packet as an unresolved reference,
            // refusing a compaction `plan check` would have accepted — verified
            // live 2026-08-03 on agent-login-flows-research / encrypted-
            // control-channel-research, both archived in plan/archive/.
            match Ledger::parse(&c.candidate, ledger.archived_ids().clone()) {
                Ok(l) => {
                    let report = l.check_integrity(&schema.reference_fields);
                    if !report.violations.is_empty() {
                        eprintln!(
                            "error: compaction REFUSED — the merged ledger violates integrity ({} violation(s)); the base is unchanged and every fragment is intact:",
                            report.violations.len()
                        );
                        for v in &report.violations {
                            eprintln!("  {v}");
                        }
                        std::process::exit(1);
                    }
                }
                Err(e) => {
                    eprintln!(
                        "error: compaction REFUSED — the merged ledger does not parse ({e}); the base is unchanged and every fragment is intact"
                    );
                    std::process::exit(1);
                }
            }
            // Deliberately AFTER parse + integrity: the useful half of a
            // dry-run is learning the fold would be ACCEPTED, which only the
            // validation above can answer. Stopping earlier would report a
            // count and prove nothing.
            if dry_run {
                println!(
                    "ok: dry-run — would fold {} fragment(s) into {} and delete them; \
                     {} refused; nothing written",
                    c.consumed.len(),
                    index.display(),
                    c.refused.len()
                );
                return;
            }
            if let Err(e) = std::fs::write(&index, &c.candidate) {
                eprintln!("error: write {}: {e}", index.display());
                std::process::exit(1);
            }
            let mut removed = 0usize;
            for p in &c.consumed {
                match std::fs::remove_file(p) {
                    Ok(()) => removed += 1,
                    Err(e) => eprintln!(
                        "warning: could not remove folded fragment {}: {e}",
                        p.display()
                    ),
                }
            }
            // ORDER 1123-k3mq — SAY WHAT WAS THROWN AWAY.
            //
            // 686-7qcm taught compaction the closure ladder, so a rung-lowering
            // write no longer corrupts the base. But the losing write was then
            // dropped AND ITS FRAGMENT DELETED, in silence: a coordinator
            // releasing an expired claim got `ok:` from set-field, `ok:
            // compacted N fragment(s)` from here, and a ledger still reading
            // `completed`. Nothing in the chain said the release had not taken,
            // which is how two maintainers read one ledger, disagree, and are
            // both correct.
            //
            // THE RULE IS STATED HERE because this is where a reader meets it.
            // `status` is a monotone join over the closure ladder and timestamps
            // do NOT order it — the one place that surprise actually costs
            // somebody something is the moment their write is refused.
            for (pid, discarded, retained, host) in &c.discarded_status {
                eprintln!(
                    "warning: status write DISCARDED for {pid}: '{discarded}' (from {}) does not \
                     apply over '{retained}' — `status` folds as a MONOTONE JOIN over the closure \
                     ladder (implemented < completed < verified < done), not last-write-wins, so a \
                     newer value that sits LOWER is refused and its timestamp is never consulted \
                     (1123-k3mq).",
                    if host.is_empty() {
                        "unknown host"
                    } else {
                        host.as_str()
                    }
                );
                eprintln!(
                    "         The fragment carrying it has been consumed, so this warning is the \
                     only remaining record. To move DOWN the ladder deliberately, re-run with \
                     `set-field {pid} status {discarded} --reopen-evidence <falsifying observation>` \
                     (650-dq6u)."
                );
            }
            println!(
                "ok: compacted {} fragment(s) into {} ({} removed)",
                c.consumed.len(),
                index.display(),
                removed
            );
        }
        "next-order" => {
            // ORDER 1287-h6qn output (2): refuse to mint from a binary the lane
            // will refuse. Checked BEFORE any parsing, so a stale binary cannot
            // hand out a token even on the flag paths. ORDER 2527-pbin: when
            // asked to, rebuild and let the fresh binary mint; otherwise refuse.
            if let Some(complaint) = plan_binary_currency_complaint() {
                if let Some(code) = surface_root().and_then(|r| self_rebuild::rebuild_and_rerun(&r))
                {
                    std::process::exit(code);
                }
                eprintln!("{complaint}");
                std::process::exit(3);
            }
            // Mint a collision-free order token for a NEW packet.
            //
            // Replaces "read the ledger, add one" — which is computed from a
            // snapshot that goes stale the moment another host commits, and so
            // makes two hosts filing in the same window pick the SAME number
            // deterministically. That happened twice in one session.
            //
            // Prints ONE token on stdout and nothing else, so it composes:
            //   order: $(tillandsias-plan next-order)
            // args[0] is the subcommand. The optional prefix is the first
            // POSITIONAL operand after it — flags and their values must be
            // skipped, or `next-order --count 5` reads "--count" as the prefix
            // and refuses a perfectly valid invocation.
            let positional: Vec<&String> = {
                let mut out = Vec::new();
                let mut i = 1usize;
                while i < args.len() {
                    // --since takes a value too (1163-3krg); reading it as the
                    // positional prefix would mint under the caller's baseline
                    // instead of the next free one.
                    if args[i] == "--count" || args[i] == "--since" {
                        i += 2; // the flag and its value
                        continue;
                    }
                    if args[i] == "--quiet" {
                        i += 1;
                        continue;
                    }
                    out.push(&args[i]);
                    i += 1;
                }
                out
            };
            let prefix = match positional.first() {
                None => None,
                Some(a) => match a.parse::<u64>() {
                    Ok(n) => Some(n),
                    // A non-numeric operand is a MISTAKE, not "use the default".
                    // Silently ignoring it would mint a token under a different
                    // prefix than the caller asked for and print it as if it had
                    // complied — the caller would only find out when the token
                    // did not sort where they expected.
                    Err(_) => {
                        eprintln!(
                            "error: prefix must be a number, got '{a}' \
                             (omit it to continue from the highest existing prefix)"
                        );
                        std::process::exit(2);
                    }
                },
            };
            // `--count N` mints N tokens in ONE invocation, guaranteed distinct
            // from each other.
            //
            // This is the surface that actually needs it. `mint` only knows what
            // is in the LEDGER, so tokens not yet written back are invisible to
            // it — and calling `next-order` N times means N separate PROCESSES,
            // none of which can see the others' draws. Filing a batch of packets
            // (the common case) is therefore exactly the unprotected shape, and
            // one invocation is the only place the guarantee can be made.
            let count = match args.iter().position(|a| a == "--count") {
                None => 1usize,
                Some(i) => match args.get(i + 1).and_then(|n| n.parse::<usize>().ok()) {
                    Some(n) if n >= 1 => n,
                    _ => {
                        eprintln!("error: --count requires a positive integer");
                        std::process::exit(2);
                    }
                },
            };
            // ORDER 1163-3krg — REPORT WHAT THE MINT ALREADY READ.
            //
            // Minting is a read of the CURRENT FOLD: the next prefix is one
            // above the highest order present, so by the time this subcommand
            // answers, it has already observed every row other hosts filed
            // since the caller last looked. It handed that back as a bare
            // number, which nobody treats as a signal.
            //
            // MEASURED 2026-09-13: lenovinha filed and claimed 1158-y3ad at
            // 15:49Z; the coordinator filed 1160-nvzs, the same defect, at
            // 16:05Z. next-order minted 1160 BECAUSE 1158 and 1159 were in the
            // coordinator's fold. The tool that filed the duplicate had already
            // read the answer.
            //
            // STDOUT IS UNTOUCHED, and that is the constraint that shapes this:
            // `order: $(tillandsias-plan next-order)` is the documented
            // composition, so the report goes to STDERR and every existing
            // caller is unchanged. It does not refuse, either — the row puts
            // that out of scope, and a filer who has read the list may well be
            // filing something genuinely different.
            //
            // THE BASELINE is --since <order> when given, else the highest
            // order THIS HOST filed, read from each packet's `filed` event.
            // When this host has filed nothing the fold remembers, there is no
            // "since" to speak of and the report says exactly that rather than
            // listing the whole ledger or silently choosing zero.
            // ORDER 1874-4sqt: the token comes FIRST. It used to print after
            // the report below, so in a terminal it was the last line under a
            // list of rows; `--quiet` drops the report and leaves the token.
            // ORDER 2152-u7s4 (yoga, 2026-11-21): the mint read only THIS checkout's
            // fold, so a checkout behind trunk minted a prefix trunk already
            // carried (2149 after 2149-3zy5 had landed). With no explicit
            // prefix, also read the FRAGMENT NAMES on trunk — one `git ls-tree`,
            // no blobs — and mint above the higher of the two. An unreadable
            // trunk leaves the local answer unchanged.
            let prefix = match prefix {
                Some(p) => Some(p),
                None => {
                    let local = tillandsias_plan::allocate::highest_prefix(&ledger);
                    match next_order_trunk_highest() {
                        Some((trunk_ref, remote)) if remote > local => {
                            if !args.iter().any(|a| a == "--quiet") {
                                eprintln!(
                                    "next-order: {trunk_ref} carries prefix {remote}, above this \
                                     checkout's {local}; minting above trunk (2152-u7s4). Fetch to see those rows."
                                );
                            }
                            Some(remote + 1)
                        }
                        _ => None,
                    }
                }
            };
            match tillandsias_plan::allocate::mint_batch(&ledger, prefix, count) {
                Ok(tokens) => {
                    for t in tokens {
                        emit(t.as_str());
                    }
                }
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            }
            if !args.iter().any(|a| a == "--quiet") {
                // 1874-4sqt wrote this advisory. It cites no order of its own:
                // a real token beside the minted one gets copied as the new
                // packet's order (1903-sj5t).
                eprintln!(
                    "next-order: the suffix is random on every call, so repeated calls \
                 return different suffixes for the same prefix; that is expected. \
                 Use one token per packet."
                );
                let since_flag = args
                    .iter()
                    .position(|a| a == "--since")
                    .and_then(|i| args.get(i + 1))
                    .and_then(|v| {
                        let digits: String = v.chars().take_while(char::is_ascii_digit).collect();
                        digits.parse::<u64>().ok()
                    });
                // THE CALLER IS A WORKSTATION, NOT A PLATFORM, and getting this
                // wrong makes the report confidently too narrow. resolve_writer_host
                // falls back to std::env::consts::OS, so on every Linux host it
                // answers "linux" — and a segment match on "linux" then matches
                // EVERY linux host's rows, making the baseline "the highest order
                // any linux host filed". Measured while writing this: the default
                // baseline came back 1182, a row macuahuitl filed, so yoga would
                // never have been told about anything lenovinha filed after it. A
                // baseline that silently includes other hosts' filings is the same
                // shape as the duplicate this row exists to prevent. With the
                // workstation it reads 1150, yoga's own last, and 37 rows to read.
                let me = std::env::var("TILLANDSIAS_WORKSTATION")
                    .ok()
                    .filter(|v| !v.trim().is_empty())
                    .or_else(|| {
                        std::process::Command::new("hostname")
                            .arg("-s")
                            .output()
                            .ok()
                            .filter(|o| o.status.success())
                            .and_then(|o| String::from_utf8(o.stdout).ok())
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty())
                    })
                    .unwrap_or_else(resolve_writer_host);
                let since = since_flag.or_else(|| {
                    ledger
                        .packets
                        .iter()
                        .filter(|p| packet_filed_by(p, &me))
                        .filter_map(order_prefix_of_value)
                        .max()
                });
                match since {
                    None => eprintln!(
                        "next-order: no row in the fold records {me} as its filer, so there is no \"since\" to report (1163-3krg). Pass --since <order> to get one."
                    ),
                    Some(base) => {
                        let newer = rows_filed_since(&ledger.packets, base);
                        if newer.is_empty() {
                            eprintln!("next-order: nothing filed since {base} (1163-3krg)");
                        } else {
                            eprintln!(
                                "next-order: {} row(s) filed since {base} — READ THESE BEFORE FILING (1163-3krg):",
                                newer.len()
                            );
                            for (_, token, title) in &newer {
                                eprintln!("  {token}  {title}");
                            }
                            eprintln!(
                                "  A duplicate is filed by not looking, not by choosing the wrong number."
                            );
                        }
                    }
                }
            }
        }
        "check" => {
            // 796-4ydb. Opt-in, because the refusal it arms is fleet-wide; see
            // the block below the integrity report for why that is not the
            // default.
            let mut strict_fragments = false;
            for a in &args[1..] {
                match a.as_str() {
                    "--strict-fragments" => strict_fragments = true,
                    other => {
                        eprintln!(
                            "error: unknown option {other:?} for `check` (known: --strict-fragments)"
                        );
                        std::process::exit(2);
                    }
                }
            }
            // INVARIANT CORE (ids + references) hard-gates: a live dangling
            // reference means the graph is a lie. SCHEMA drift (status enum,
            // required fields) is ADVISORY — the schema is evolving data
            // (operator 2026-07-17), so drift is surfaced, not blocked;
            // deliberate flushes through slice 2 will normalize it.
            let report = ledger.check_integrity(&schema.reference_fields);
            for w in &report.warnings {
                eprintln!("warning (organic reference debt): {w}");
            }
            for s in ledger.validate_against_schema(&schema) {
                eprintln!("advisory (schema drift): {s}");
            }
            // ORDER 1437-khnx — unlike general schema drift, an out-of-vocabulary
            // tier scalar is REFUSED under --strict-fragments: it would route no
            // packet, and the selector could not tell it from an untagged row.
            let tier_violations = ledger.tier_vocabulary_violations();
            for v in &tier_violations {
                eprintln!("refused:tier-vocabulary: {v}");
            }
            if strict_fragments && !tier_violations.is_empty() {
                eprintln!(
                    "refusing (--strict-fragments): {} tier field(s) outside the vocabulary (1437-khnx)",
                    tier_violations.len()
                );
                std::process::exit(1);
            }
            // ORDER 1903-sj5t — one order token on two packet_ids is a misfile:
            // every by-order verb (status, set-field, append-event) then
            // resolves to whichever packet it meets first.
            let duplicate_orders = ledger.duplicate_order_tokens();
            for d in &duplicate_orders {
                eprintln!("refused:duplicate-order: {d}");
            }
            if strict_fragments && !duplicate_orders.is_empty() {
                eprintln!(
                    "refusing (--strict-fragments): {} order token(s) name more than one packet_id (1903-sj5t)",
                    duplicate_orders.len()
                );
                std::process::exit(1);
            }
            // 686-7qcm — the invisible-block report. A dependent waiting on a
            // PARKED packet (implemented / needs_clarification / blocked /
            // failed) is otherwise silently stuck: `ready` skips it and
            // burndown does not count the block. Surface every such edge as an
            // advisory so parked work with waiting dependents is visible.
            let parked = ledger.parked_blocks();
            for pb in &parked {
                eprintln!(
                    "parked-block: {} waits on {} [{}]{}",
                    pb.dependent,
                    pb.dependency,
                    pb.status,
                    if pb.outstanding.is_empty() {
                        String::new()
                    } else {
                        format!(" — {}", pb.outstanding)
                    }
                );
            }
            // ORDER 796-4ydb — AN UNREADABLE FRAGMENT IS REPORTED HERE, AND
            // REFUSED ONLY WHEN THE CALLER ASKS.
            //
            // The first draft of this made a skipped fragment an unconditional
            // violation, and 699-dycj forbids exactly that, by name: "do not
            // simply make `check` exit non-zero and call it done — re-read why
            // 698 scoped itself first." The reason holds. `build.sh` runs this
            // command on EVERY host, so a fleet-wide refusal turns one host's
            // typo into every other host's red build, on a file they did not
            // write and may not be able to fix. That converts a local error
            // into a fleet outage — the same argument 634-39ik used to scope
            // its enforcement to the diff.
            //
            // So the split is: this command always SAYS SO, in a form a caller
            // can branch on, and refuses only under `--strict-fragments`, which
            // the surfaces that genuinely cannot tolerate a partial corpus turn
            // on for themselves. The author-side diff-scoped gate
            // (698-7n6q / check-added-fragments-parse.lua) keeps its job of
            // stopping the fragment at whoever wrote it.
            let skipped = ledger.skipped_fragments();
            for bad in skipped {
                // Same token the `fragments` subcommand uses for the same
                // condition — one word for one thing across the CLI.
                emit(&format!("malformed: {}", bad.display()));
            }

            // ORDER 866-pvsx. A fragment ENTRY the fold cannot use is a
            // different loss from a fragment FILE it cannot parse, and until
            // now only the second one was reported here. The first was detected
            // — `fragment_coverage_gaps` has caught this shape all along — but
            // only inside `compact`, where the verdict is used to refuse
            // DELETING the fragment. That protects the bytes and tells the
            // author nothing, and it only happens when the fragment count makes
            // compaction eligible. A dropped entry in a small overlay is
            // therefore reported to nobody, indefinitely.
            //
            // Reported, never refused, for exactly the 699-dycj reason spelled
            // out below for `malformed:`: `build.sh` runs this on every host, so
            // a refusal would turn one host's typo into every other host's red
            // build on a file they did not write. `--strict-fragments` arms the
            // refusal for callers that cannot tolerate a partial write.
            let dropped = tillandsias_plan::fragments::overlay_coverage_gaps(&index);
            // ORDER 2509-qibr: a pending capability row is named apart and is not a
            // loss, so one joining host does not refuse every host's plan push.
            let mut dropped_entries = 0usize;
            for (path, gaps) in &dropped {
                for gap in gaps {
                    let pending = tillandsias_plan::fragments::gap_is_pending(gap);
                    dropped_entries += usize::from(!pending);
                    let kind = if pending { "pending" } else { "dropped" };
                    emit(&format!("{kind}-entry: {}: {gap}", path.display()));
                }
            }
            // ORDER 920-eqjr. A fragment the fold can read NOTHING from is the
            // fourth authoring failure mode the ledger README warns about, and
            // the only one with no reporter: `malformed:` names files that do
            // not PARSE, `dropped-entry:` names entries the fold DROPPED, and a
            // freestyle fragment (no packets/events/fields/status/capabilities
            // channel at all) is invisible to both while every gate answers ok.
            // Two Antigravity prose findings were lost this way (refiled
            // canonically after the osx-next merge surfaced them). Same posture
            // as `malformed:` — named always, refused only by a caller that
            // opted into a partial-corpus refusal — because the same 699-dycj
            // rationale applies: build.sh runs this on every host.
            let inert = tillandsias_plan::fragments::inert_fragments(&index);
            for path in &inert {
                emit(&format!("inert-fragment: {}", path.display()));
            }
            if !report.violations.is_empty() && !skipped.is_empty() {
                // WHY THIS CAVEAT IS NOT DECORATION: a `depends_on` whose
                // target is DEFINED in the unreadable fragment reports here as
                // a dangling reference. When the fold is partial the violation
                // list is partial evidence too, and a reader who fixes the
                // "dangling" reference instead of the fragment makes it worse.
                eprintln!(
                    "note: {} fragment(s) could not be read, so the violations below may be \
                     ARTIFACTS of the missing content — repair the fragment first, then re-check",
                    skipped.len()
                );
            }
            if !report.violations.is_empty() {
                for v in &report.violations {
                    eprintln!("violation: {v}");
                }
                std::process::exit(1);
            }
            // ORDER 866-pvsx. An unusable ENTRY makes the corpus partial for
            // the same reason an unreadable FILE does — filed work is absent
            // from every answer derived from this ledger — so it lands the
            // verdict in the same place. The two causes stay named separately:
            // one is repaired by fixing a parse error, the other by rewriting an
            // entry the fold cannot use, and a reader who confuses them repairs
            // the wrong thing.
            if skipped.is_empty() && dropped_entries == 0 {
                // `emit`, not `println!`: this line is routinely piped
                // (litmus:parked-blocks-visibility-shape does `check | grep -q`),
                // and `println!` PANICS with exit 101 when the reader closes
                // early. It survived on output small enough to fit the pipe
                // buffer; adding lines above it is not the moment to keep
                // relying on that.
                emit(&format!(
                    "ok: {} packets, ids unique, live references sound ({} parked-block edge{})",
                    ledger.packets.len(),
                    parked.len(),
                    if parked.len() == 1 { "" } else { "s" }
                ));
            } else {
                // NOT `ok:`. Announcing a sound ledger when part of the corpus
                // was never read is the precise lie this order was filed
                // against — the checks that follow the colon are all true, and
                // they were run over less than the plan.
                let cause = match (skipped.len(), dropped_entries) {
                    (0, d) => format!(
                        "{d} fragment entr{} the fold could not use",
                        if d == 1 { "y" } else { "ies" }
                    ),
                    (s, 0) => format!("{s} fragment(s) could not be read"),
                    (s, d) => format!(
                        "{s} fragment(s) could not be read and {d} entr{} the fold could not use",
                        if d == 1 { "y" } else { "ies" }
                    ),
                };
                emit(&format!(
                    "incomplete: {} packets from a PARTIAL corpus — {cause}; ids unique and live \
                     references sound across what WAS read ({} parked-block edge{})",
                    ledger.packets.len(),
                    parked.len(),
                    if parked.len() == 1 { "" } else { "s" }
                ));
                if strict_fragments {
                    eprintln!("refusing (--strict-fragments): {cause}; this ledger is incomplete");
                    // DISTINCT EXIT CODE, so a caller can tell "incomplete
                    // corpus" from "unsound ledger" WITHOUT parsing prose. The
                    // pre-push plan-only lane used to grep this binary's stderr
                    // for the sentence "does not parse and was SKIPPED" and
                    // said so in a comment; that is what a condition with no
                    // machine-readable form costs its callers.
                    std::process::exit(EXIT_FOLD_INCOMPLETE);
                }
            }
        }
        "arrival-routing-check" => {
            // ORDER 831-ezea, the ARRIVAL half. Its sibling carry-forward-check
            // asks whether a cycle left the rows it touched resumable; this one
            // asks whether the rows it FILED should have been rows at all.
            //
            // THE RULE (methodology/distributed-work.yaml ->
            // new_row_only_if_independently_schedulable): a finding becomes a
            // NEW ROW only if it is independently schedulable — it names
            // owned_files no open row already owns, OR a different pickup_role
            // can claim it than every open row covering that scope. Otherwise
            // it is a next_action clause or an event on the row it belongs to.
            // Arrivals measured at lambda = 2.2 + 1.80*mu, so dL/dt = a +
            // (b-1)*mu and the sign flips at b = 1: at b = 1.80 every extra
            // cycle fills the queue faster than it drains, and this rule is the
            // only lever that moves b.
            //
            // WHAT IT DECIDES, and it is only the FIRST disjunct: file-scope
            // overlap, from [`answer::owned_file_owners`] at `OpenRows` scope —
            // the same fold `answer_next` uses for its claim exclusion, called
            // at a wider scope rather than copied. It does NOT decide the
            // pickup_role disjunct and does NOT judge whether two rows are
            // "really" the same work; both roles are PRINTED so the reader can
            // apply the half a machine cannot.
            //
            // DELIVERABLE / TITLE are a second, weaker predicate: normalized
            // string EQUALITY, nothing cleverer. It catches the re-filing class
            // (a finding written twice in the same words) and nothing else.
            // Stated as its own predicate token so a reader can never mistake
            // it for semantic sameness — see scripts/lua/check-arrival-routing.lua.
            //
            // NEWLY DEFINED is decided by `origin_source_of`, not by the
            // fragment text: a `packets:` entry that RE-declares an existing
            // packet is a G-Set no-op whose origin stays the base, so it is
            // correctly not counted as an arrival. That is the distinction
            // carry-forward-check documents itself as unable to make — this arm
            // can make it because it loads the ledger.
            //
            // Output, one record per line, `|`-delimited so a bash 3.2 caller
            // can cut it:
            //   population|<n>                     ALWAYS first. A verdict that
            //                                      names its own denominator
            //                                      can never be misread as
            //                                      health over an empty set.
            //   overlap|<new_id>|<predicate>|<sentence>
            // Exit 0 even with overlaps — ADVISORY, see the script's header for
            // the promotion bar. Exit 2 on usage. Exit 3 when a NAMED fragment
            // is one the fold could not read: its packets are absent from the
            // ledger entirely, so "no arrivals" and "unreadable" would
            // otherwise be the same answer (787-f7dh).
            const EXIT_FRAGMENT_UNPARSEABLE: i32 = 3;
            let frags = &args[1..];
            if frags.is_empty() {
                eprintln!(
                    "usage: tillandsias-plan arrival-routing-check <fragment.yaml> [<fragment.yaml>...]"
                );
                std::process::exit(2);
            }
            // FieldSource carries a fragment FILENAME, not a path, so the
            // comparison is on basenames at both ends.
            let basename = |p: &Path| {
                p.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default()
            };
            let named: std::collections::BTreeSet<String> =
                frags.iter().map(|f| basename(Path::new(f))).collect();

            let unread: Vec<String> = ledger
                .skipped_fragments()
                .iter()
                .map(|p| basename(p))
                .filter(|n| named.contains(n))
                .collect();
            if !unread.is_empty() {
                eprintln!(
                    "unparseable:{} — the fold could not read {} named fragment(s), so any row \
                     they file is UNEXAMINED by the arrival rule, not cleared by it (831-ezea)",
                    unread.join(","),
                    unread.len()
                );
                std::process::exit(EXIT_FRAGMENT_UNPARSEABLE);
            }

            // Normalized text: lowercased, punctuation dropped, whitespace
            // collapsed. Deliberately dumb — see the predicate note above.
            fn normalized(text: &str) -> String {
                text.split_whitespace()
                    .map(|w| {
                        w.chars()
                            .filter(|c| c.is_alphanumeric())
                            .flat_map(char::to_lowercase)
                            .collect::<String>()
                    })
                    .filter(|w| !w.is_empty())
                    .collect::<Vec<_>>()
                    .join(" ")
            }

            let new_rows: Vec<String> = ledger
                .packets
                .iter()
                .map(|p| ledger.id_of(p))
                .filter(|id| {
                    ledger
                        .origin_source_of(id)
                        .is_some_and(|s| named.contains(&s.fragment_name))
                })
                .collect();
            emit(&format!("population|{}", new_rows.len()));

            let owners = answer::owned_file_owners(&ledger, answer::OwnershipScope::OpenRows);
            let mut by_deliverable: std::collections::BTreeMap<
                String,
                std::collections::BTreeSet<String>,
            > = std::collections::BTreeMap::new();
            let mut by_title = by_deliverable.clone();
            for p in &ledger.packets {
                if str_field(p, "status").is_some_and(tillandsias_plan::is_terminal_status) {
                    continue;
                }
                let id = ledger.id_of(p);
                for (field, map) in [
                    ("deliverable", &mut by_deliverable),
                    ("title", &mut by_title),
                ] {
                    if let Some(v) = str_field(p, field) {
                        let key = normalized(v);
                        if !key.is_empty() {
                            map.entry(key).or_default().insert(id.clone());
                        }
                    }
                }
            }

            // "status=<s>, role=<r>" for the row an arrival collides with. The
            // role is the pickup_role DISJUNCT's raw material and this arm
            // refuses to evaluate it for the reader.
            let describe = |id: &str| -> String {
                let Some(p) = ledger.resolve(id) else {
                    return "status=?, role=?".into();
                };
                format!(
                    "status={}, pickup_role={}",
                    str_field(p, "status").unwrap_or("?"),
                    str_field(p, "pickup_role").unwrap_or("unset")
                )
            };

            for id in &new_rows {
                let Some(p) = ledger.resolve(id) else {
                    continue;
                };
                let mine = format!(
                    "pickup_role={}",
                    str_field(p, "pickup_role").unwrap_or("unset")
                );
                // SELF is excluded; a SIBLING row born in the same change is
                // NOT. Two rows filed together over one file scope is the same
                // arrival defect as one filed over an inherited scope, and
                // suppressing it would make the gate blind to the case a single
                // fragment produces on its own.
                for f in str_list(p, "owned_files") {
                    let Some(holders) = owners.get(&f) else {
                        continue;
                    };
                    for other in holders.iter().filter(|o| o.as_str() != id.as_str()) {
                        emit(&format!(
                            "overlap|{id}|owned_files|{id} ({mine}) claims owned_file '{f}', \
                             already owned by OPEN row {other} ({})",
                            describe(other)
                        ));
                    }
                }
                for (field, map) in [("deliverable", &by_deliverable), ("title", &by_title)] {
                    let Some(v) = str_field(p, field) else {
                        continue;
                    };
                    let key = normalized(v);
                    if key.is_empty() {
                        continue;
                    }
                    let Some(holders) = map.get(&key) else {
                        continue;
                    };
                    for other in holders.iter().filter(|o| o.as_str() != id.as_str()) {
                        emit(&format!(
                            "overlap|{id}|{field}|{id} ({mine}) states the same {field} as OPEN \
                             row {other} ({}) — verbatim after normalization",
                            describe(other)
                        ));
                    }
                }
            }
        }
        "parked-blocks" => {
            // 686-7qcm. List every dependent invisibly blocked behind a parked
            // packet. With a reference argument, only that packet's parked
            // dependencies; with none, the whole ledger. One TSV row per edge:
            // dependent<TAB>dependency<TAB>status<TAB>outstanding.
            let edges = match args.get(1) {
                Some(reference) => {
                    warn_if_unresolved(&ledger, reference);
                    ledger.parked_dependencies_of(reference)
                }
                None => ledger.parked_blocks(),
            };
            for pb in &edges {
                emit(&format!(
                    "{}\t{}\t{}\t{}",
                    pb.dependent, pb.dependency, pb.status, pb.outstanding
                ));
            }
        }
        "split-parents" => {
            // 750-zrt4. A packet whose residual work lives entirely in children
            // should stop competing with its own children for a cycle, without
            // an agent having to notice a four-cycle stall. One TSV row per
            // parent: parent<TAB>status<TAB>child:status,child:status.
            for sp in &ledger.split_parents() {
                let kids = sp
                    .children
                    .iter()
                    .map(|(id, st)| format!("{id}:{st}"))
                    .collect::<Vec<_>>()
                    .join(",");
                emit(&format!("{}\t{}\t{}", sp.parent, sp.status, kids));
            }
        }
        "closure-evidence-check" => {
            // 686-7qcm criterion 3. A single-FILE gate: a fragment that sets a
            // closure-ladder terminal (completed/verified/done) — via the
            // `status:` LWW channel OR an inline `packets:` status — must carry
            // an evidence-bearing event for that packet, so a closure can never
            // be recorded without a trace of what justified it. This is the
            // gate-time backstop to the set-field write-time --evidence
            // requirement; a shell wrapper diff-scopes it to newly ADDED
            // fragments so the base ledger's history is exempt. Exit 1 on a
            // closure with no evidence event, naming the packet.
            let Some(path) = args.get(1) else {
                eprintln!("usage: tillandsias-plan closure-evidence-check <fragment.yaml>");
                std::process::exit(2);
            };
            let raw = match std::fs::read_to_string(path) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("error: read {path}: {e}");
                    std::process::exit(2);
                }
            };
            let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                Ok(d) => d,
                // A parse failure is the sibling gate's job (added-fragments-parse);
                // here it is a pass-through, not this check's violation.
                Err(_) => {
                    println!(
                        "ok:closure-evidence:0 checked (unparseable — see added-fragments-parse)"
                    );
                    return;
                }
            };
            let is_closure = |s: &str| matches!(s, "completed" | "verified" | "done");
            // packet_id -> does the fragment carry an evidence-bearing event?
            let evidence_event_for = |pid: &str| -> bool {
                let has_marker = |ev: &serde_yaml::Value| -> bool {
                    let ty = ev
                        .get("type")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    if matches!(ty, "completed" | "verified" | "falsified") {
                        return true;
                    }
                    // evidence_refs field, or the word in the summary text.
                    ev.get("evidence_refs").is_some()
                        || ev
                            .get("summary")
                            .and_then(serde_yaml::Value::as_str)
                            .is_some_and(|s| s.to_lowercase().contains("evidence"))
                };
                // top-level events: [{packet_id, event: {...}}]
                if let Some(evs) = doc.get("events").and_then(serde_yaml::Value::as_sequence) {
                    for e in evs {
                        if e.get("packet_id").and_then(serde_yaml::Value::as_str) == Some(pid)
                            && e.get("event").is_some_and(has_marker)
                        {
                            return true;
                        }
                    }
                }
                // inline packet events: packets:[{packet_id, events:[{type,...}]}]
                if let Some(pkts) = doc.get("packets").and_then(serde_yaml::Value::as_sequence) {
                    for p in pkts {
                        if p.get("packet_id").and_then(serde_yaml::Value::as_str) == Some(pid)
                            && p.get("events")
                                .and_then(serde_yaml::Value::as_sequence)
                                .is_some_and(|evs| evs.iter().any(has_marker))
                        {
                            return true;
                        }
                    }
                }
                false
            };
            let mut offenders: Vec<String> = Vec::new();
            let mut checked = 0u32;
            // The LWW closures, both spellings (1158-y3ad). This scan builds
            // an OFFENDERS list, so a write it cannot see is never an offender
            // and the guard stays green — it fails OPEN, the opposite symptom
            // from carry_forward_gaps above and the same defect.
            {
                for u in tillandsias_plan::fragments::lww_entries(&doc) {
                    let field = u
                        .get("field")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    let value = u
                        .get("value")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    let pid = u
                        .get("packet_id")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    if field == "status" && is_closure(value) && !pid.is_empty() {
                        checked += 1;
                        if !evidence_event_for(pid) {
                            offenders.push(format!("{pid} (status:{value})"));
                        }
                    }
                }
            }
            // inline packets: closures
            if let Some(pkts) = doc.get("packets").and_then(serde_yaml::Value::as_sequence) {
                for p in pkts {
                    let value = p
                        .get("status")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    let pid = p
                        .get("packet_id")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    if is_closure(value) && !pid.is_empty() {
                        checked += 1;
                        if !evidence_event_for(pid) {
                            offenders.push(format!("{pid} (packets:{value})"));
                        }
                    }
                }
            }
            if offenders.is_empty() {
                println!("ok:closure-evidence:{checked} checked");
            } else {
                for o in &offenders {
                    eprintln!(
                        "violation:closure-without-evidence: {o} sets a closure rung with no evidence-bearing event in the same fragment"
                    );
                }
                eprintln!(
                    "  A closure (completed/verified/done) must carry an event with evidence_refs (or type completed/verified/falsified). Use set-field --evidence, or add the event (686-7qcm)."
                );
                std::process::exit(1);
            }
        }
        "declared-closures" | "declared-closures-check" => {
            // ORDER 885-92iu. A packet's `verifiable_closure` may NAME a litmus
            // test — `NAMED: litmus:<x>` — and until this landed, nothing checked
            // that `litmus:<x>` resolved to anything runnable.
            //
            // Order 721-77yu had already established the defect and its two
            // shapes for SHELL SCRIPTS ("Pinned by litmus:<x>" header claims):
            // `unresolvable` (no test declares that name) and `unbound` (the file
            // exists but no spec lists it in openspec/litmus-bindings.yaml, and
            // execution is binding-driven, so it runs in no suite). What that
            // checker never looked at is the LEDGER, where the same claim carries
            // more weight: methodology/convergence.yaml makes the verifiable
            // closure the thing distinguishing a reduction from a restatement.
            //
            // Measured at HEAD 2026-08-25: 795-5itp declared
            // `litmus:one-length-delimited-framing-impl` on 2026-08-17 and the
            // string existed in exactly one place in the repository — that field —
            // for eight days, while three slices landed against it and the gate
            // stayed green, truthfully.
            //
            // TWO MODES, and the split is deliberate:
            //   `declared-closures`                  full-ledger REPORT, exit 0
            //   `declared-closures-check <frag.yaml>` single-fragment GATE, exit 1
            //
            // The report never fails a build. There is standing debt (15 names
            // with no file, 3 with a file no spec binds), and a gate that reds
            // the trunk on day one gets switched off — the same argument that
            // made 795-5itp's own closure a ratchet rather than an assertion.
            // The GATE refuses NEW debt at the door, fragment-scoped exactly as
            // closure-evidence-check is, so a closure is validated when it is
            // FILED rather than after the next compaction.
            let root = root_for(&index);
            let litmus_dir = root.join("openspec/litmus-tests");
            let bindings = root.join("openspec/litmus-bindings.yaml");

            // The names that exist, and the names some spec actually binds.
            let mut existing: Vec<String> = Vec::new();
            if let Ok(rd) = std::fs::read_dir(&litmus_dir) {
                for e in rd.flatten() {
                    let p = e.path();
                    if p.extension().and_then(|s| s.to_str()) != Some("yaml") {
                        continue;
                    }
                    if let Ok(text) = std::fs::read_to_string(&p) {
                        for l in text.lines() {
                            if let Some(rest) = l.strip_prefix("name: litmus:") {
                                existing.push(rest.trim().to_string());
                            }
                        }
                    }
                }
            }
            let bound: Vec<String> = std::fs::read_to_string(&bindings)
                .unwrap_or_default()
                .lines()
                .filter_map(|l| {
                    let t = l.trim_start();
                    t.strip_prefix("- litmus:").map(|r| r.trim().to_string())
                })
                .collect();

            // Extract the litmus tokens a closure DECLARES. Field-scoped, not a
            // grep of the file: some `litmus:<x>` tokens elsewhere in the ledger
            // are spec ladder shorthands or prose, and matching those would
            // produce a number nobody trusts and get the check switched off.
            let declared_tokens = |closure: &str| -> Vec<String> {
                let mut out: Vec<String> = Vec::new();
                for (i, _) in closure.match_indices("litmus:") {
                    let rest = &closure[i + "litmus:".len()..];
                    let end = rest
                        .find(|c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'))
                        .unwrap_or(rest.len());
                    let tok = &rest[..end];
                    // A token ending on a hyphen is prose wrapped mid-name
                    // (721-77yu's `wrapped` rule); a real claim never does.
                    if tok.is_empty() || tok.ends_with('-') {
                        continue;
                    }
                    if !out.iter().any(|t| t == tok) {
                        out.push(tok.to_string());
                    }
                }
                out
            };

            // (packet label, token, verdict)
            let mut checked = 0u32;
            let mut missing: Vec<(String, String)> = Vec::new();
            let mut unbound: Vec<(String, String)> = Vec::new();

            let mut judge = |label: &str, closure: &str| {
                for tok in declared_tokens(closure) {
                    checked += 1;
                    if !existing.contains(&tok) {
                        missing.push((label.to_string(), tok));
                    } else if !bound.is_empty() && !bound.contains(&tok) {
                        unbound.push((label.to_string(), tok));
                    }
                }
            };

            let gate = subcommand == "declared-closures-check";
            if gate {
                let Some(path) = args.get(1) else {
                    eprintln!("usage: tillandsias-plan declared-closures-check <fragment.yaml>");
                    std::process::exit(2);
                };
                let raw = match std::fs::read_to_string(path) {
                    Ok(r) => r,
                    Err(e) => {
                        eprintln!("error: read {path}: {e}");
                        std::process::exit(2);
                    }
                };
                let doc: serde_yaml::Value = match serde_yaml::from_str(&raw) {
                    Ok(d) => d,
                    // A parse failure is the sibling gate's job
                    // (added-fragments-parse); a pass-through here, not a
                    // violation this check invented.
                    Err(_) => {
                        println!(
                            "ok:declared-closures:0 checked (unparseable — see added-fragments-parse)"
                        );
                        return;
                    }
                };
                if let Some(pkts) = doc.get("packets").and_then(serde_yaml::Value::as_sequence) {
                    for p in pkts {
                        let label = p
                            .get("order")
                            .and_then(serde_yaml::Value::as_str)
                            .or_else(|| p.get("packet_id").and_then(serde_yaml::Value::as_str))
                            .unwrap_or("<unnamed>")
                            .to_string();
                        if let Some(c) = p
                            .get("verifiable_closure")
                            .and_then(serde_yaml::Value::as_str)
                        {
                            judge(&label, c);
                        }
                    }
                }
                // A set-field fragment may reassign the closure text too —
                // under either spelling (1158-y3ad).
                {
                    for u in tillandsias_plan::fragments::lww_entries(&doc) {
                        if u.get("field").and_then(serde_yaml::Value::as_str)
                            == Some("verifiable_closure")
                        {
                            let label = u
                                .get("packet_id")
                                .and_then(serde_yaml::Value::as_str)
                                .unwrap_or("<unnamed>")
                                .to_string();
                            if let Some(c) = u.get("value").and_then(serde_yaml::Value::as_str) {
                                judge(&label, c);
                            }
                        }
                    }
                }
            } else {
                for p in &ledger.packets {
                    let label = p
                        .get("order")
                        .and_then(serde_yaml::Value::as_str)
                        .or_else(|| p.get("packet_id").and_then(serde_yaml::Value::as_str))
                        .unwrap_or("<unnamed>")
                        .to_string();
                    if let Some(c) = p
                        .get("verifiable_closure")
                        .and_then(serde_yaml::Value::as_str)
                    {
                        judge(&label, c);
                    }
                }
            }

            for (label, tok) in &missing {
                // 1136-n8sh: name the way out and the counterpart guard. A
                // packet whose DELIVERABLE IS THE TEST is refused from both
                // sides — 977-448j for naming no litmus, this guard for naming
                // one nothing defines yet — and neither message used to
                // mention the other or the sanctioned exit. The attractive
                // wrong turn after reading only this line is to delete the
                // pin, which lands straight back in 977-448j; the second wrong
                // turn is to leave the pin dangling, which is 1068-cxmf's
                // standing defect. The bind is intended; the silence was not.
                eprintln!(
                    "declared-closure-unresolvable: {label} declares litmus:{tok} — no litmus test declares that name. \
If this test is THIS packet's deliverable, do not delete the pin (977-448j then refuses the row for carrying no obligation) and do not leave it dangling (1068-cxmf): declare `unscoreable: unpinnable-until-the-guard-exists` instead, name {tok} in it as the future litmus filename, and write that litmus in the same commit as the thing it tests."
                );
            }
            for (label, tok) in &unbound {
                eprintln!(
                    "declared-closure-unbound: {label} declares litmus:{tok} — the test file exists but no spec binds it in openspec/litmus-bindings.yaml, so it executes in no suite."
                );
            }

            if !missing.is_empty() {
                println!("violation:declared-closure-unresolvable:{}", missing.len());
                if gate {
                    std::process::exit(1);
                }
            } else if !unbound.is_empty() {
                println!("violation:declared-closure-unbound:{}", unbound.len());
                if gate {
                    std::process::exit(1);
                }
            } else {
                println!("ok:declared-closures:{checked} checked");
            }
        }
        // ORDER 1261-bn7v. THE FOLDED VALUE OF ONE LONG-FORM FIELD, which
        // until now could not be read back at all.
        //
        // WHY IT HAD TO BE ADDED RATHER THAN COMPOSED. `query --json --limit 0`
        // does not carry long-form fields: measured across all 1058 rows, the
        // count carrying next_action, notes, context, verifiable_closure,
        // unscoreable or provenance is ZERO for each. Its projection is
        // capability_tags, desired_release, kind, lease, order, packet_id,
        // pickup_role, priority, release_target, status and title (plus
        // deliverable and depends_on where present), which is why it can print
        // `depends_on` and not `next_action`.
        //
        // WHAT IT IS FOR. 1261-bn7v: `set-field --append`'s drops-lines guard
        // compares against the fold THE WRITING HOST HOLDS, so an append
        // written against a base that lacks a peer's newer append passes the
        // guard and, because LWW is per FIELD, deletes the peer's lines with no
        // conflict and no marker. The plan lane can only refuse that if it can
        // fold ORIGIN's copy of the field and diff it line-wise — and the
        // binary resolves its ledger from the CWD, so the lane can
        // `git archive origin/linux-next plan/` into a temp dir and run this
        // there. That cwd behaviour was discriminated, not assumed: an
        // extracted tree at an older commit reports a different status than the
        // live repo from the same binary.
        //
        // Prints the folded value on stdout and nothing else, so a caller can
        // diff it directly. An UNSET field exits 3 and prints nothing, which a
        // caller must distinguish from "empty" — the ternary this milestone
        // keeps paying for (1260-2qgi).
        "field-get" => {
            let (Some(reference), Some(field)) = (args.get(1), args.get(2)) else {
                usage()
            };
            match ledger.resolve(reference) {
                Some(p) => match tillandsias_plan::str_field(p, field) {
                    Some(v) => println!("{v}"),
                    None => {
                        eprintln!("unset:field-get:{reference}.{field}");
                        std::process::exit(3);
                    }
                },
                None => {
                    eprintln!("error: {}", unresolved_reason(&ledger, reference));
                    std::process::exit(1);
                }
            }
        }
        // ORDER 2806-gfdp — a row FILED at in_progress is a claim, so it meets
        // the same WIP limit set-field enforces (1367-2sbc). The plan-only
        // lane and the gate pass the fragments a push ADDS; see wip_over_limit.
        "wip-check-added" => {
            let frag_dir = fragments::fragment_dir(&index);
            let (cap, cap_source) = wip_limit_of(&index);
            let mut added: Vec<(String, String, String)> = Vec::new(); // (pid, order, host)
            for path in &args[1..] {
                let Ok(text) = std::fs::read_to_string(path) else {
                    eprintln!("could-not-run:wip-check-added:unreadable:{path}");
                    std::process::exit(2);
                };
                let Ok(doc) = serde_yaml::from_str::<serde_yaml::Value>(&text) else {
                    continue;
                };
                let Some(pkts) = doc.get("packets").and_then(|v| v.as_sequence()) else {
                    continue;
                };
                for pk in pkts {
                    if pk.get("status").and_then(|v| v.as_str()) != Some("in_progress") {
                        continue;
                    }
                    let Some(pid) = pk.get("packet_id").and_then(|v| v.as_str()) else {
                        continue;
                    };
                    let order = pk
                        .get("order")
                        .and_then(|v| v.as_str())
                        .unwrap_or(pid)
                        .to_string();
                    // The claiming host: the fold's own lease (as set-field reads it), else
                    // the row's own `claimed` event, else nothing to count against.
                    let host = ledger
                        .status_lease_of(pid)
                        .map(|(h, _)| h.to_string())
                        .or_else(|| {
                            pk.get("events")
                                .and_then(|e| e.as_sequence())
                                .and_then(|ev| {
                                    ev.iter().rev().find_map(|e| {
                                        (e.get("type").and_then(|t| t.as_str()) == Some("claimed"))
                                            .then(|| {
                                                e.get("host")
                                                    .and_then(|h| h.as_str())
                                                    .map(str::to_string)
                                            })
                                            .flatten()
                                    })
                                })
                        });
                    if let Some(h) = host
                        && claim_story_of(&ledger, &frag_dir, pid).is_none()
                        && pk.get("story").is_none()
                    {
                        added.push((pid.to_string(), order, h));
                    }
                }
            }
            let added_pids: std::collections::BTreeSet<&str> =
                added.iter().map(|a| a.0.as_str()).collect();
            let mut held: std::collections::BTreeMap<String, Vec<String>> =
                std::collections::BTreeMap::new();
            for p in &ledger.packets {
                let Some(pid) = str_field(p, "packet_id") else {
                    continue;
                };
                if added_pids.contains(pid) || str_field(p, "status") != Some("in_progress") {
                    continue;
                }
                let Some((h, _)) = ledger.status_lease_of(pid) else {
                    continue;
                };
                if claim_story_of(&ledger, &frag_dir, pid).is_some() {
                    continue;
                }
                held.entry(h.to_string())
                    .or_default()
                    .push(str_field(p, "order").unwrap_or(pid).to_string());
            }
            let refusals = wip_over_limit(&held, &added, cap);
            if refusals.is_empty() {
                println!(
                    "ok:wip-check-added:{} added in_progress row(s) within the limit {cap}",
                    added.len()
                );
                return;
            }
            for (host, n, orders) in &refusals {
                println!(
                    "refused:wip-check-added:wip-limit:{n}/{cap} — {host} would hold {n} in_progress packet(s) outside a story: {} (2806-gfdp; the limit is {cap}, from {cap_source}).",
                    orders.join(", ")
                );
            }
            eprintln!(
                "  why: a row filed directly at in_progress is a claim, and set-field refuses a claim past the WIP limit (1367-2sbc)"
            );
            eprintln!(
                "  remedy: file the row at ready and claim it with set-field once a held packet is terminal or released (set-field --over-wip \"<why>\" records an override)"
            );
            std::process::exit(1);
        }
        "status" => {
            let Some(reference) = args.get(1) else {
                usage()
            };
            // ORDER 1601-398e. `--field <name>` prints the FOLDED value of one
            // field as JSON — a list-replace is visible here and in no
            // hand-rolled scan of the declaration, which is the reader a
            // script must use for exit_criteria and the other list fields.
            if args.get(2).map(String::as_str) == Some("--field") {
                let Some(field) = args.get(3) else { usage() };
                let Some(p) = ledger.resolve(reference) else {
                    eprintln!("error: {}", unresolved_reason(&ledger, reference));
                    std::process::exit(1);
                };
                let value = p
                    .get(field.as_str())
                    .cloned()
                    .unwrap_or(serde_yaml::Value::Null);
                match serde_json::to_string(&value) {
                    Ok(json) => println!("{json}"),
                    Err(e) => {
                        eprintln!("error: {reference}.{field} is not JSON-representable: {e}");
                        std::process::exit(1);
                    }
                }
                return;
            }
            // ORDER 1386-xht9. `--detail` prints what a CLAIMER must read first:
            // the bare status line said only order/status/slug, so every claim
            // fell back to reading the fragment file for its most important read.
            // Folded values, each capped, the effective next_action (the same
            // reader as `next-action`), and the newest events by ts.
            if args.get(2).map(String::as_str) == Some("--detail") {
                let Some(p) = ledger.resolve(reference) else {
                    eprintln!("error: {}", unresolved_reason(&ledger, reference));
                    std::process::exit(1);
                };
                print!("{}", status_detail(&line(&ledger, p), p));
                return;
            }
            match ledger.resolve(reference) {
                Some(p) => {
                    println!("{}", line(&ledger, p));
                    // 686-7qcm: name any parked dependency so a single-packet
                    // status read shows WHY the packet cannot progress and what
                    // would free it, instead of an unexplained blocked/pending.
                    for pb in ledger.parked_dependencies_of(reference) {
                        eprintln!(
                            "  blocked-on-parked: {} [{}]{}",
                            pb.dependency,
                            pb.status,
                            if pb.outstanding.is_empty() {
                                String::new()
                            } else {
                                format!(" — {}", pb.outstanding)
                            }
                        );
                    }
                }
                None => {
                    eprintln!("error: {}", unresolved_reason(&ledger, reference));
                    std::process::exit(1);
                }
            }
        }
        // ORDER 864-r9wt. The EFFECTIVE next_action, which until now could not
        // be read back at all.
        //
        // Every coordinator cycle writes its queue into `next_action` — but it
        // writes it as an EVENT, because `packets:` is a G-Set and re-declaring
        // a packet does not change its fields. So the packet-level
        // `next_action` keeps whatever it was created with while the live queue
        // accumulates in events beneath it, and reading the field returns an
        // arbitrarily old answer that LOOKS current.
        //
        // Measured 2026-08-24: this host read the packet field and acted on a
        // twenty-hour-stale queue whose three items were all closed. The
        // hand-rolled reader that did it also missed the events entirely,
        // because in the base they are NESTED under the packet rather than at
        // the document's top level — the same shape trips anyone who writes the
        // obvious loop. Three ad-hoc probes lied in one session; the fix is not
        // a better ad-hoc probe, it is for the instrument to answer.
        "next-action" => {
            let Some(reference) = args.get(1) else {
                usage()
            };
            let Some(p) = ledger.resolve(reference) else {
                eprintln!("error: {}", unresolved_reason(&ledger, reference));
                std::process::exit(1);
            };

            // ONE implementation of "newest event wins", shared with
            // plan_next's per-row snippet. This arm had its own inline copy
            // until the 2026-08-24 retrospective found the snippet still
            // reading the raw field — two copies of the rule is exactly how
            // one of them stays wrong.
            match tillandsias_plan::answer::effective_next_action(p) {
                Some((text, Some(ts))) => {
                    // 877-lwts: name the channel that actually won. A set-field
                    // win carries its ts in next_action_ts; an event win does not
                    // match it.
                    let via_field = p
                        .get("next_action_ts")
                        .and_then(serde_yaml::Value::as_str)
                        .is_some_and(|fts| fts == ts);
                    if via_field {
                        eprintln!("source: set-field (LWW) @ {ts}");
                    } else {
                        eprintln!("source: event @ {ts}");
                    }
                    println!("{}", text.trim_end());
                }
                Some((text, None)) => {
                    eprintln!("source: packet field (no timestamp — the packet's original value)");
                    println!("{}", text.trim_end());
                }
                None => {
                    println!("none:next-action:{reference}");
                }
            }
        }
        "blocked-by" | "blocked-closure" => {
            let Some(reference) = args.get(1) else {
                usage()
            };
            // Order 516: these queries answer with an empty stdout both when
            // the reference resolves and blocks nothing AND when it does not
            // resolve at all — the second case reads as "no such work", which
            // is exactly the false negative that got 394a/392a filed. Say so
            // on stderr. The exit code is deliberately left alone so existing
            // callers (litmus pipelines, the forge-plan MCP wrapper) keep
            // their contract.
            warn_if_unresolved(&ledger, reference);
            let packets = if args[0] == "blocked-by" {
                ledger.blocked_by(reference)
            } else {
                ledger.blocked_by_closure(reference)
            };
            for p in packets {
                emit(&line(&ledger, p));
            }
        }
        "dependencies-of" => {
            let Some(reference) = args.get(1) else {
                usage()
            };
            if args.len() != 2 {
                eprintln!("error: dependencies-of accepts exactly one packet id or order");
                std::process::exit(2);
            }
            let Some(packets) = ledger.dependencies_of(reference) else {
                eprintln!("error: {}", unresolved_reason(&ledger, reference));
                std::process::exit(1);
            };
            for p in packets {
                emit(&line(&ledger, p));
            }
        }
        "forgotten" => {
            // ORDER 718-jqt5 criterion 1. THE DETERMINISTIC HALF of the
            // story-shaped query surface: which ready packets has the fleet
            // stopped noticing?
            //
            // "Forgotten" is a property of the LEDGER, not a judgement, which is
            // why it belongs here and not in a prompt. The packet's framing is
            // explicit that inference should PHRASE and CLUSTER the result and
            // never decide it — otherwise the entropy stops being reproducible
            // and a batch stops being replayable from its seed.
            //
            // Three inputs, each computable exactly:
            //   age_days   days since the packet's newest event (never = oldest)
            //   leased     has anything ever claimed it
            //   blocking   how many ready packets depend on it
            //
            // WHY MINIMAX MISSES THESE. The selector scores epics by
            // `2*urgency + 1.5*blocking + neglect`, so a packet with NO
            // dependents contributes almost nothing to its epic's residual and
            // is never the reason an epic wins. Low blocking weight is not a
            // sign of low value — it is a sign of being a leaf, and leaves are
            // exactly what a residual-maximising selector never reaches.
            //
            // A SEPARATE PROJECTION FROM select-rows, DELIBERATELY, and stated
            // because the opposite mistake is the one this fleet keeps making
            // (1081-gynk): select-rows answers "what may I pick", filtered to
            // dependency-clear and unleased. This answers "what has nobody
            // touched", which must INCLUDE packets select-rows filters out —
            // a blocked or leased-then-abandoned packet is more forgotten, not
            // less. Two questions, two projections, and neither is the other's
            // subset.
            // Parsed locally rather than through parse_query_options: this
            // subcommand needs --min-age-days and --now-epoch, and neither
            // belongs on the shared struct every other query arm reads.
            let mut limit: usize = 20;
            let mut min_age_days: i64 = 0;
            let mut now: i64 = now_epoch();
            let mut i = 1;
            while i < args.len() {
                let need = |i: usize| -> String {
                    match args.get(i + 1) {
                        Some(v) => v.clone(),
                        None => {
                            eprintln!("error: {} needs a value", args[i]);
                            std::process::exit(2);
                        }
                    }
                };
                match args[i].as_str() {
                    "--limit" => {
                        limit = need(i).parse().unwrap_or_else(|_| {
                            eprintln!("error: --limit needs a non-negative integer");
                            std::process::exit(2);
                        });
                        i += 1;
                    }
                    "--min-age-days" => {
                        min_age_days = need(i).parse().unwrap_or_else(|_| {
                            eprintln!("error: --min-age-days needs an integer");
                            std::process::exit(2);
                        });
                        i += 1;
                    }
                    "--now-epoch" => {
                        now = need(i).parse().unwrap_or_else(|_| {
                            eprintln!("error: --now-epoch needs unix seconds");
                            std::process::exit(2);
                        });
                        i += 1;
                    }
                    other => {
                        eprintln!("error: unknown forgotten flag '{other}'");
                        std::process::exit(2);
                    }
                }
                i += 1;
            }

            // ORDER 718-jqt5 criterion 2. The projection MOVED to
            // `tillandsias_plan::forgotten` so the library — and therefore
            // `answer_question` — can reach it. This arm keeps the flag
            // parsing and the formatting; the computation is shared, so the
            // CLI and the story-shaped query surface cannot drift apart.
            // That shared definition IS criterion 4's negative control: a
            // second copy would pass the control the day it was written.
            let rows = tillandsias_plan::forgotten::forgotten_rows(&ledger, now, min_age_days);

            let mut shown = 0usize;
            for (age_days, _order_num, blocking, order, id, leased) in &rows {
                if shown >= limit {
                    break;
                }
                let age = match age_days {
                    Some(a) => a.to_string(),
                    None => "no-events".to_string(),
                };
                emit(&format!(
                    "forgotten\t{order}\t{id}\tage_days={age}\tleased={}\tblocking={blocking}",
                    if *leased { "yes" } else { "no" }
                ));
                shown += 1;
            }
            if shown == limit && rows.len() > shown {
                emit(&format!(
                    "  (stopped at --limit {}: {} row(s) match — this is a SAMPLE, not every \
                     forgotten packet)",
                    limit,
                    rows.len()
                ));
            }
            emit(&format!(
                "summary: forgotten={} shown={} min_age_days={}",
                rows.len(),
                shown,
                min_age_days
            ));
        }
        "blocking-counts" => {
            // ORDER 632-retq (rung 2). How many READY packets each id blocks.
            //
            // Deliberately NOT folded into `select-rows`: that one answers "what
            // may I pick", filtered to dependency-clear and unleased, while this
            // one must count edges from EVERY ready packet — including the ones
            // select-rows excludes. A linux packet is frequently the thing a
            // windows packet is waiting on, and that downstream weight is
            // exactly the residual minimax asks us to maximise. Folding them
            // would silently score the graph against a filtered subset.
            let options = match parse_query_options(&args[1..]) {
                Ok(options) => options,
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(2);
                }
            };
            let mut counts: std::collections::BTreeMap<String, usize> =
                std::collections::BTreeMap::new();
            let mut scanned = 0usize;
            for p in query_packets(
                &ledger,
                Some("ready"),
                None,
                None,
                options.release.as_deref(),
                &[],
                options.limit,
            ) {
                scanned += 1;
                if let Some(deps) = p.get("depends_on").and_then(serde_yaml::Value::as_sequence) {
                    for d in deps {
                        let key = match d {
                            serde_yaml::Value::String(s) => s.clone(),
                            serde_yaml::Value::Number(n) => n.to_string(),
                            _ => continue,
                        };
                        *counts.entry(key).or_insert(0) += 1;
                    }
                }
            }
            // ORDER 1081-gynk criterion 1: `--epic E` reproduces the selector's
            // frontier `blocking=` for one epic in ONE command. It sums these
            // per-packet counts over the epic's rows of the SAME projection
            // select-rows prints (select_rows_projection, never a re-derived
            // query: a raw query_packets returned rows=23 blocking=10 against the
            // frontier's 8/9, a third number). Pass the selector's own options:
            //   blocking-counts --epic E --claimable-by <role> [--release V] --limit 400
            // What the selector does that this cannot, said in the output: it
            // may drop rows afterwards (tier floor, tools, accelerators the host lacks).
            if let Some(epic) = options.epic.as_deref() {
                let mut rows = 0usize;
                let mut sum = 0usize;
                for row in select_rows_projection(&ledger, &options) {
                    let cols: Vec<&str> = row.split('\t').collect();
                    if cols.get(1).copied() != Some(epic) {
                        continue;
                    }
                    rows += 1;
                    sum += cols
                        .get(3)
                        .and_then(|id| counts.get(*id))
                        .copied()
                        .unwrap_or(0);
                }
                emit(&format!(
                    "epic\t{epic}\tpackets={rows}\tblocking={}\tblocking_sum={sum}",
                    sum.min(10)
                ));
                emit(
                    "  (blocking = the sum of each row's ready dependents, capped at 10, as the \
                     selector's frontier line prints it; blocking_sum is uncapped. Rows are \
                     select-rows' projection with these same options; the selector may then drop \
                     rows its host cannot take (the tier floor, a missing tool or accelerator), \
                     which this does not apply: its packets= and blocking= are then at most these, \
                     and equal whenever packets= is)",
                );
                if scanned == options.limit {
                    emit(&format!(
                        "  (dependent scan stopped at --limit {}: a SAMPLE — the selector passes --limit 400)",
                        options.limit
                    ));
                }
                return;
            }
            for (id, n) in counts {
                emit(&format!("{id}	{n}"));
            }
            // ORDER 1081-gynk: SAY WHEN THE SCAN WAS CAPPED. Exactly-at-the-cap
            // is the tell that a list is a SAMPLE, and this output is
            // well-formed either way — nothing else would say so.
            if scanned == options.limit {
                emit(&format!(
                    "  (scan stopped at --limit {}: this is a SAMPLE, not every ready packet — \
                     pass --limit <n> to scan further)",
                    options.limit
                ));
            }
        }
        "select-rows" => {
            // ORDER 632-retq. Emit the batch selector's projection directly.
            //
            // scripts/select-work-batch.sh built this with nineteen jq calls, so
            // the selector — the thing that decides what a cycle WORKS ON —
            // could not run on a host without jq. Order 632-retq made that fail
            // loud rather than counterfeit a drained ledger, which was right and
            // still left the host unable to select work. Satisfying the
            // dependency per host repeats the yq/ruby exposure recorded on
            // 2026-08-03; emitting the projection from the binary that already
            // owns the ledger deletes the class.
            //
            // Output: rank \t release_target \t order \t packet_id \t urgency \t release
            // Already filtered to ready + role + release + dependency-clear +
            // unleased, so the caller needs no further projection.
            let options = match parse_query_options(&args[1..]) {
                Ok(options) => options,
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(2);
                }
            };
            if let Some(release) = options.release.as_deref() {
                let releases = known_releases(&ledger);
                if !releases.iter().any(|known| known == release) {
                    eprintln!(
                        "error: unknown release constraint '{release}' (known desired_release values: {})",
                        releases.join(",")
                    );
                    std::process::exit(2);
                }
            }

            for row in select_rows_projection(&ledger, &options) {
                emit(&row);
            }
        }
        "query" => {
            // ORDER 582-26mm. The generic filtered reader over the FOLDED
            // ledger — the single correct way to enumerate packets by
            // status/role/tag without opening plan/index.yaml directly.
            // project-info.sh's plan_query (yq) and drain-queue.sh (awk) both
            // read the BASE only and reported a stale ledger with total
            // confidence; both now route here. The filter semantics below
            // reproduce plan_query's contract exactly: exact status/release,
            // pickup_role as a case-insensitive substring, capability_tags
            // all-must-match, then a limit.
            let options = match parse_query_options(&args[1..]) {
                Ok(options) => options,
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(2);
                }
            };
            if let Some(release) = options.release.as_deref() {
                let releases = known_releases(&ledger);
                if !releases.iter().any(|known| known == release) {
                    eprintln!(
                        "error: unknown release constraint '{release}' (known desired_release values: {})",
                        releases.join(",")
                    );
                    std::process::exit(2);
                }
            }
            let matched = query_packets(
                &ledger,
                options.status.as_deref(),
                options.role.as_deref(),
                options.claimable_by.as_deref(),
                options.release.as_deref(),
                &options.tags,
                options.limit,
            );
            if options.json {
                let arr: Vec<serde_json::Value> =
                    matched.iter().map(|p| query_json_projection(p)).collect();
                println!(
                    "{}",
                    serde_json::to_string(&serde_json::Value::Array(arr))
                        .unwrap_or_else(|_| "[]".to_string())
                );
            } else {
                for p in matched {
                    let id = ledger.id_of(p);
                    let order = p
                        .get("order")
                        .map(|v| match v {
                            serde_yaml::Value::Number(n) => n.to_string(),
                            serde_yaml::Value::String(s) => s.clone(),
                            _ => "?".into(),
                        })
                        .unwrap_or_else(|| "?".into());
                    let release = p
                        .get("desired_release")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    let tags = p
                        .get("capability_tags")
                        .and_then(serde_yaml::Value::as_sequence)
                        .map(|s| {
                            s.iter()
                                .filter_map(serde_yaml::Value::as_str)
                                .collect::<Vec<_>>()
                                .join(",")
                        })
                        .unwrap_or_default();
                    emit(&format!("{order}\t{id}\t{release}\t{tags}"));
                }
            }
        }
        "ready" => {
            // ORDER 992-w7ds. `ready` is THE roll-call view, and it read
            // identically for a row nobody has ever touched and one that was
            // claimed, worked and deliberately RELEASED with a carry-forward.
            // Measured on the live ledger 2026-09-03: 216 of 424 ready rows
            // carry events — 51% of the queue a coordinator reads as unstarted
            // is not. I dispatched two hosts onto finished work that day and
            // briefed a third on rungs that had landed days earlier.
            //
            // The marker is appended, never substituted: `line()` already
            // appends ARCHIVED conditionally as a trailing field, and the
            // callers that parse this take field 2 (status), so a further
            // trailing field is additive. Deliberately NOT a second command —
            // criterion 1 says the distinction must be in the view the roll
            // call already uses, because a check you must know to run is one
            // nobody runs.
            //
            // `worked:<n>@<host>` names the count and WHO last touched it, so a
            // coordinator can read the events or ask that host rather than
            // re-deriving. An untouched row prints nothing extra and still
            // looks exactly as it always did.
            for p in ledger.ready(args.get(1).map(String::as_str)) {
                let mut out = line(&ledger, p);
                if let Some(seq) = p
                    .get("events")
                    .and_then(serde_yaml::Value::as_sequence)
                    .filter(|s| !s.is_empty())
                {
                    let who = seq
                        .last()
                        .and_then(|e| e.get("host"))
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("-");
                    out.push_str(&format!("\tworked:{}@{}", seq.len(), who));
                }
                emit(&out);
            }
        }
        "burndown" => {
            let Some(reference) = args.get(1) else {
                usage()
            };
            warn_if_unresolved(&ledger, reference);
            for p in ledger.milestone_children(reference) {
                emit(&line(&ledger, p));
            }
        }
        "answer" => {
            // ORDER 394b. The envelope is the ONLY output shape: a question
            // this engine cannot answer deterministically comes back as
            // `confidence: "unsupported"` with an empty citation list, never
            // as prose an agent might mistake for a finding.
            //
            // EXIT 0 EVEN WHEN UNSUPPORTED, deliberately: `unsupported` is a
            // well-formed answer, and the forge-plan MCP wrapper runs under
            // `set -e` where a non-zero status kills the server mid-request
            // (see forge-plan.sh::plan_query). The envelope IS the signal.
            let question = args[1..].join(" ");
            if question.trim().is_empty() {
                usage();
            }
            let root = root_for(&index);
            let envelope =
                answer::answer_question(&ledger, &question, &citation_path(&index, &root));
            // ORDER 523 (R2): self-verify against the SAME root the citation
            // paths were built relative to. This is the exact disagreement that
            // was observed — an index reached through a probe path yielded
            // confidence=exact with a citation `verify-answer` refused.
            emit_verified_envelope(envelope, &root, ledger.skipped_fragments());
        }
        "disk-preflight" => {
            use tillandsias_plan::disk_preflight as dp;
            let mut repo = PathBuf::from(".");
            let mut target: Option<PathBuf> = None;
            let (mut l0, mut dry) = (false, false);
            let (mut floor, mut cargo_target, mut worktrees) = (None, None, true);
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--repo" | "--target" if i + 1 < args.len() => {
                        let v = PathBuf::from(&args[i + 1]);
                        if args[i] == "--repo" {
                            repo = v
                        } else {
                            target = Some(v)
                        }
                        i += 1;
                    }
                    "--floor-gib" if i + 1 < args.len() => {
                        let Ok(n) = args[i + 1].parse::<u64>() else {
                            eprintln!(
                                "disk-preflight: --floor-gib wants whole GiB, got {:?}",
                                args[i + 1]
                            );
                            std::process::exit(2);
                        };
                        floor = Some(n << 30);
                        i += 1;
                    }
                    "--cargo-target" if i + 1 < args.len() => {
                        cargo_target = Some(PathBuf::from(&args[i + 1]));
                        i += 1;
                    }
                    "--no-worktrees" => worktrees = false,
                    "--l0" => l0 = true,
                    "--dry-run" => dry = true,
                    other => {
                        eprintln!(
                            "usage: tillandsias-plan disk-preflight [--repo D] [--target D] [--l0] [--floor-gib N] [--cargo-target D] [--no-worktrees] [--dry-run] (unknown {other:?})"
                        );
                        std::process::exit(2);
                    }
                }
                i += 1;
            }
            let target = target.unwrap_or_else(|| repo.clone());
            let Some(wts) = dp::list_worktrees(&repo) else {
                println!("refused:disk-preflight:not-a-repo:{}", repo.display());
                std::process::exit(2);
            };
            let wts = if worktrees { wts } else { Vec::new() };
            // 2329-9etw: the regenerable cache before anybody's worktree.
            if let Some(ct) = cargo_target.or_else(|| dp::cargo_target_of(&repo)) {
                let limit = dp::space_of(&target)
                    .map(|s| floor.unwrap_or_else(|| dp::threshold(s.total, l0)))
                    .unwrap_or(0);
                let pruned =
                    dp::prune_incremental(&ct, &target, limit, dry, || dp::space_of(&target));
                if let Some(line) = dp::prune_line(&ct, &pruned, dry) {
                    println!("{line}");
                }
            }
            let out = dp::run_to(
                floor,
                &wts,
                l0,
                || dp::space_of(&target),
                |p| {
                    if dry {
                        println!("would-evict:{}", p.display());
                        true
                    } else {
                        dp::remove_worktree(&repo, p)
                    }
                },
            );
            for p in match &out {
                dp::Outcome::Ok { evicted, .. } | dp::Outcome::DiskLow { evicted, .. } if !dry => {
                    evicted.as_slice()
                }
                _ => &[],
            } {
                println!("evicted:{}", p.display());
            }
            // ORDER 2675-4mm8: a worktree holding another was kept; name both.
            if let dp::Outcome::Ok { kept_nested, .. } | dp::Outcome::DiskLow { kept_nested, .. } =
                &out
            {
                for (parent, child) in kept_nested {
                    println!("kept:nested:{}:holds:{}", parent.display(), child.display());
                }
            }
            println!("{}", dp::verdict(&target, &out));
            std::process::exit(if matches!(out, dp::Outcome::Ok { .. }) {
                0
            } else {
                1
            });
        }
        "decompose" => {
            // ORDER 920-pxg6. LLM-based adversarial query decomposition.
            // The model generates the adversarial variants — no regex.
            // --domain <name> sets the RAG domain context.
            let mut domain: Option<String> = None;
            let mut query_parts = Vec::new();
            let mut i = 1;
            while i < args.len() {
                if args[i] == "--domain" && i + 1 < args.len() {
                    domain = Some(args[i + 1].clone());
                    i += 2;
                } else {
                    query_parts.push(args[i].clone());
                    i += 1;
                }
            }
            let query = query_parts.join(" ");
            if query.trim().is_empty() {
                usage();
            }
            let config = tillandsias_plan::pipeline::InferenceConfig {
                domain,
                ..Default::default()
            };
            let prompts = tillandsias_plan::pipeline::decompose_with_llm(&config, &query);
            let json = serde_json::to_string(&prompts)
                .unwrap_or_else(|e| format!("{{\"error\":\"{e}\"}}"));
            println!("{json}");
        }
        "collect" => {
            // ORDER 920-pxg6. First-wins dedup of adversarial responses
            // (real validated-filtering arrives with 920-pxg6). Reads a JSON
            // array from stdin, returns the collected envelope on stdout.
            let mut raw = String::new();
            if let Err(e) = std::io::Read::read_to_string(&mut std::io::stdin(), &mut raw) {
                eprintln!("error: read stdin: {e}");
                std::process::exit(1);
            }
            let root = root_for(&index);
            let lua_dir = root.join("crates").join("tillandsias-plan").join("lua");
            let rt = match tillandsias_plan::lua_runtime::LuaRuntime::new(&lua_dir, &root) {
                Ok(rt) => rt,
                Err(e) => {
                    eprintln!("error: lua runtime init failed: {e}");
                    std::process::exit(1);
                }
            };
            match rt.call_collect("collect", &raw) {
                Ok(responses) => {
                    let json = serde_json::to_string(&responses)
                        .unwrap_or_else(|e| format!("{{\"error\":\"{e}\"}}"));
                    println!("{json}");
                }
                Err(e) => {
                    eprintln!("error: collect failed: {e}");
                    std::process::exit(1);
                }
            }
        }
        "coord" => cmd_coord(&args, &index, &ledger),
        "next" => {
            // ORDER 606-xu52. The cold-start selector: at most five cited,
            // release-aware, role-compatible, dependency-clear, unleased
            // claimable packets, ranked deterministically. Same envelope
            // discipline as `answer`: exit 0 even when the typed no-work
            // refusal comes back — the envelope IS the signal.
            let mut role: Option<String> = None;
            let mut release: Option<String> = None;
            let mut limit: Option<usize> = None;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--release" => {
                        i += 1;
                        release = args.get(i).cloned();
                    }
                    "--limit" => {
                        i += 1;
                        let raw = args.get(i).cloned().unwrap_or_default();
                        match raw.parse::<usize>() {
                            Ok(n) if (1..=answer::NEXT_LIMIT_MAX).contains(&n) => limit = Some(n),
                            _ => {
                                eprintln!(
                                    "error: --limit must be an integer in 1..={} (got {raw:?}) — plan_next is capped at five on purpose",
                                    answer::NEXT_LIMIT_MAX
                                );
                                std::process::exit(2);
                            }
                        }
                    }
                    other if other.starts_with('-') => {
                        eprintln!(
                            "error: unknown option {other:?} for `next` (known: [role], --release <vX.Y>, --limit <1..=5>)"
                        );
                        std::process::exit(2);
                    }
                    other => {
                        if role.is_some() {
                            eprintln!("error: `next` takes at most one positional pickup_role");
                            std::process::exit(2);
                        }
                        role = Some(other.to_string());
                    }
                }
                i += 1;
            }
            let root = root_for(&index);
            // 1947-pnst: rows a sibling platform branch already holds are not
            // offered; they are listed beside the answer instead.
            let held = tillandsias_plan::sibling_claims::held_on_siblings(
                &ledger,
                &index,
                &root,
                &sibling_refs()
                    .iter()
                    .map(String::as_str)
                    .collect::<Vec<_>>(),
            );
            let held_ids: std::collections::BTreeSet<String> = held.keys().cloned().collect();
            let envelope = answer::answer_next_excluding(
                &ledger,
                role.as_deref(),
                release.as_deref(),
                limit,
                &citation_path(&index, &root),
                &held_ids,
            );
            // 1947-pnst: the selector says when its ledger lags trunk.
            let verified = stamp_frame(self_verified(envelope, &root), &root)
                .with_skipped_sources(
                    ledger
                        .skipped_fragments()
                        .iter()
                        .map(|p| citation_path(p, &root))
                        .collect(),
                )
                .with_stale_ledger(answer::stale_ledger(&root, &trunk_ref()));
            let mut v = serde_json::to_value(&verified).unwrap_or(serde_json::Value::Null);
            if !held.is_empty() {
                v["held_on_siblings"] = serde_json::json!(held);
            }
            match serde_json::to_string_pretty(&v) {
                Ok(json) => println!("{json}"),
                Err(e) => {
                    eprintln!("error: serialize envelope: {e}");
                    std::process::exit(1);
                }
            }
        }
        "append-event" => {
            // append-event <ref> <type> <summary> --ts <ISO> [--agent A] [--host H]
            let mut positional: Vec<String> = Vec::new();
            let mut ts: Option<String> = None;
            // 772-4se9: no more hardcoded agent="unknown" / host="linux" —
            // those defaults fabricated a wrong host FACT on two of the four
            // host kinds and an improvised identity on all of them. Absent
            // flags now resolve after the ref resolves: host from the
            // compiled platform, agent from TILLANDSIAS_AGENT_ID or refusal.
            let mut agent: Option<String> = None;
            let mut host: Option<String> = None;
            let mut flag_type: Option<String> = None;
            let mut flag_summary: Option<String> = None;
            let mut flag_summary_file: Option<String> = None;
            let mut backfill = false;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--ts" => {
                        i += 1;
                        ts = args.get(i).cloned();
                    }
                    "--agent" => {
                        i += 1;
                        agent = args.get(i).cloned();
                    }
                    "--host" => {
                        i += 1;
                        host = args.get(i).cloned();
                    }
                    // Accept --type/--summary as explicit flags. Before this
                    // (690-2kwd fallout, 2026-08-12), passing them was silently
                    // swallowed as POSITIONAL garbage: `--type progress` stored
                    // type="--type", summary="progress", and the malformed event
                    // passed every gate (698-7n6q). Now the flag form works.
                    "--type" => {
                        i += 1;
                        flag_type = args.get(i).cloned();
                    }
                    "--summary" => {
                        i += 1;
                        flag_summary = args.get(i).cloned();
                    }
                    // ORDER 971-7muc. THE SANCTIONED PATH FOR PROSE.
                    //
                    // Prose passed through argv has already been processed by
                    // the shell before this program starts, and the damage is
                    // INVISIBLE HERE: `the \`field\` name` in double quotes
                    // arrives as `the  name` with both backticks and the word
                    // between them already gone. Two hosts lost the SUBJECT of
                    // a sentence to that on one evening, and every validator
                    // passed the result, because valid YAML containing plausible
                    // prose is exactly what the corruption produces.
                    //
                    // A file (or `-` for stdin) is read by THIS process, so the
                    // shell never sees the text and cannot expand anything in it.
                    "--summary-file" => {
                        i += 1;
                        flag_summary_file = args.get(i).cloned();
                    }
                    // 719-kgr5 escape hatch: recording an event that genuinely
                    // happened earlier. Takes no value.
                    "--backfill" => backfill = true,
                    // Any OTHER --flag is rejected loudly rather than corrupting
                    // the event by masquerading as a positional value.
                    other if other.starts_with("--") => {
                        eprintln!(
                            "error: unknown flag '{other}' for append-event \
                             (usage: <ref> <type> <summary> --ts <ISO> \
                             [--agent A] [--host H]; --type/--summary also accepted)"
                        );
                        std::process::exit(2);
                    }
                    other => positional.push(other.to_string()),
                }
                i += 1;
            }
            // type/summary may come from flags or positionals; ref is always
            // positional[0]. Missing any of the three -> usage (diverges).
            if positional.is_empty() {
                usage();
            }
            let reference = positional[0].clone();
            let etype = flag_type
                .or_else(|| positional.get(1).cloned())
                .unwrap_or_else(|| usage());
            // ORDER 971-7muc. Prose comes from a FILE when one is named: this
            // process reads it, so the shell never touched the bytes.
            let summary = match flag_summary_file.as_deref() {
                Some(path) => {
                    if flag_summary.is_some() {
                        eprintln!(
                            "error: --summary and --summary-file are mutually exclusive \
                             — pass the prose once, and prefer --summary-file (971-7muc)"
                        );
                        std::process::exit(2);
                    }
                    match read_prose_source(path) {
                        Ok(text) => text,
                        Err(e) => {
                            eprintln!("error: cannot read --summary-file {path}: {e}");
                            std::process::exit(2);
                        }
                    }
                }
                None => {
                    let text = flag_summary
                        .or_else(|| positional.get(2).cloned())
                        .unwrap_or_else(|| usage());
                    reject_shell_mangled_prose(&text);
                    text
                }
            };
            let (reference, etype, summary) = (&reference, &etype, &summary);
            // 719-kgr5. This used to REQUIRE --ts, on the reasoning that "the
            // tool does not invent timestamps" — but the caller then invented
            // them instead, for eleven consecutive cycles, drifting to +8.6h.
            // Reading the clock is not inventing a timestamp; it is the only
            // way to measure one. The flag stays available and is now CHECKED.
            let ts = resolve_ts(ts, backfill, "append-event");
            let Some(target) = ledger.resolve(reference).map(|p| ledger.id_of(p)) else {
                eprintln!("error: {}", unresolved_reason(&ledger, reference));
                std::process::exit(1);
            };
            // 896-f8ti. `resolve()` falls through to the ARCHIVE as its last
            // lookup (lib.rs:763). That ordering is CORRECT and deliberate for
            // reads — its own comment defends it — and wrong for a WRITE.
            //
            // The same comment names the fix it did not apply: "Callers that
            // must distinguish the two ask [`Self::is_archived`]; `status`, the
            // answer rows and the citation path all do." Three read paths ask.
            // This, the one write path, did not.
            //
            // MEASURED 2026-08-26: `append-event 624-q4jj` on macOS resolved to
            // the real, archived, COMPLETED packet
            // `macos-unstable-channel-installer-validation`
            // (plan/archive/packets-2026-08.yaml:6033), wrote an event for it,
            // and — since an archived packet has no block in the live base —
            // the 699-usxc arm filed a NEW FRAGMENT no live reader ever folds.
            // Every step behaved as designed; the composite blocked a release
            // preflight an hour later on a different host.
            //
            // The refusal is SEPARATE from the not-found refusal above, because
            // the two need different remedies and reporting this one as "check
            // your ref" sends the author hunting a typo that does not exist.
            // The ref was right; the target is finished.
            //
            // NOTE this predicate deliberately does NOT test "present in the
            // base": a packet declared only in an uncompacted fragment is LIVE,
            // and 699-usxc exists to let it receive events. `is_archived` is
            // true only for genuinely archived work, so that path is untouched.
            if ledger.is_archived(&target) {
                eprintln!(
                    "error: {reference} resolves to {target}, which is ARCHIVED (completed work). \
                     Events belong on live packets; an event appended here lands in a fragment no \
                     reader folds. Your reference is not a typo — the target is finished. If this \
                     work is genuinely continuing, file a new packet citing {target}, or reopen it."
                );
                std::process::exit(1);
            }
            // ORDER 1079-qb8k: A CLAIM EVENT IS NOT A CLAIM.
            //
            // `append-event --type claim` records an event; `set-field status
            // in_progress` is a SEPARATE call and is the only thing the fold
            // reads. Hosts do one. The two instruments then disagree in the
            // worst direction — the sweep sees no lease and the selector still
            // offers the packet, so a held packet is handed to a second host,
            // which is 814-iyu7 arriving through a write that never lands.
            //
            // REMEDY (b), CHOSEN ON MEASUREMENT rather than on the argument.
            // The packet offered three. Fleet-wide there are 43 packets
            // carrying a claim event, and their CURRENT statuses are: 24 ready,
            // 6 completed, 4 obsoleted, 4 blocked, 3 in_progress, 2 pending.
            //
            //   (a) make the claim event transition the status — 16 of those 43
            //       sit at a status this tool must never overwrite (completed,
            //       obsoleted, blocked, pending), so one subcommand doing two
            //       things has to grow a table of exceptions immediately.
            //   (c) make the readers honour claim events — of the 24 `ready`
            //       rows, only 4 have a claim event under 24h old; 20 are stale
            //       history (15 older than a week). A reader honouring them
            //       would treat 20 released packets as held and empty the ready
            //       set, which the packet itself names as worse than the defect.
            //   (b) refuse, and name the missing write. No hidden behaviour, no
            //       exception table, and it enforces exactly the order the
            //       worker skill already documents: claim with set-field, THEN
            //       add the narrative event.
            //
            // So this refusal breaks nothing the skill sanctions: the optional
            // narrative claim event is written AFTER the status moves, and at
            // that point the packet is in_progress and this passes.
            if etype.as_str() == "claim" {
                let st = ledger
                    .resolve(reference)
                    .and_then(|p| tillandsias_plan::str_field(p, "status"))
                    .unwrap_or("");
                if st != "in_progress" {
                    eprintln!(
                        "error: a claim EVENT does not claim {target} — it is a record, not the \
                         claim. The fold reads only the status field, so this event would leave \
                         the packet `{st}`: invisible to the stranded-claim sweep and still \
                         offered by the selector, which is how two hosts implement the same \
                         packet (814-iyu7, 1079-qb8k).\n\
                         \n\
                         Claim it first, then this event will be accepted:\n\
                         \x20 tillandsias-plan set-field {target} status in_progress \\\n\
                         \x20     --host <host> --evidence <ref> --reason \"claimed for cycle <ts> by <agent>\""
                    );
                    std::process::exit(1);
                }
            }
            // 772-4se9: identity resolves AFTER the ref so an unresolvable
            // reference still reports as such (pinned by
            // litmus:append-event-rejects-unknown-flags-shape), but BEFORE
            // any byte is written — a refusal here writes nothing.
            let agent = resolve_writer_agent(agent);
            let host = host
                .filter(|h| !h.trim().is_empty())
                .map(require_acceptable_host)
                .unwrap_or_else(resolve_writer_host);
            // 966-7umc: the base is no longer read here. It was read only to
            // locate the packet's block for an in-place append; the fragment
            // path needs neither the block nor the base text, so a scout
            // recording a finding no longer pulls a 31k-line ledger into memory
            // to write four lines. Existence and the archived refusal are both
            // settled above, against the folded ledger, before any byte is
            // written.

            // 699-usxc. A packet declared only in an uncompacted fragment has no
            // block in the BASE to append into — this arm locates packets by
            // their item prefix in plan/index.yaml. Until now that produced
            // "packet_id not found" for a packet `status` resolves perfectly
            // well, so the natural workflow "file a packet, then record progress
            // on it" failed for exactly the packets filed this cycle.
            //
            // Worse in practice than it sounds: the documented workaround
            // (`set-field <same-value> --reason`) NO-OPS when the value is
            // unchanged and writes nothing at all, so there was NO path to
            // annotate such a packet without also changing a field. That bites
            // hardest when someone is correcting a mistake in the record —
            // exactly when the ledger most needs to accept a write.
            //
            // So: write the event as a NEW FRAGMENT, which is what the overlay
            // is for and what set-field already does. The fold reads events
            // from fragments, so the result is identical to a base append from
            // every reader's point of view.
            //
            // ORDER 966-7umc: THE FRAGMENT IS NOW THE DEFAULT, NOT THE FALLBACK.
            //
            // This branch used to be conditional on `!base_hosts_packet(..)`,
            // so the common case — a packet that IS in the base — appended to
            // plan/index.yaml. That write is OUTSIDE the plan-only push lane
            // (scripts/hooks/pre-push-local-gate.sh admits only NEW files under
            // plan/index.d/, plan/loop_status.d/, plan/issues/<class>/ and
            // plan/mo-full-attestations.d/), so recording one event obliged the
            // writer to pass a full `./build.sh --check`.
            //
            // WHICH IS A GATE THE HOSTS THAT MOST NEED TO RECORD CANNOT PASS.
            // Measured 2026-09-02: an N100/WSL2 floor host (curl-installed, no
            // built router sidecar) and a CPU-only forge each hand-authored a
            // fragment to get their findings in, and said so in the fragment
            // header. A hand-authored fragment then broke the fold and stopped
            // every push in the fleet for twenty minutes. The tool was harder
            // to use than hand-writing YAML, so people hand-wrote YAML — and
            // the failure mode of hand-written YAML is exactly the one the
            // flush guard exists to prevent.
            //
            // The point is not that the base append was wrong. It is that a
            // scout with a finding must have a path that does not run a
            // compiler. `compact` folds fragments into the base later, on a
            // host that can afford the gate, which is where that cost belongs.
            //
            // `base_hosts_packet` and `edit::append_event` remain — compaction
            // is what needs them — and the ONE thing this must not do is
            // silently write a fragment the fold would skip, so the same
            // 775-b4qz parse check set-field has is applied below. It was
            // missing from this path, which is the same defect class in the
            // one place it had already been fixed.
            {
                let compact = loop_status::iso_to_compact(&ts);
                let suffix = format!(
                    "{:08x}",
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.subsec_nanos())
                        .unwrap_or(0)
                );
                let dir = fragments::fragment_dir(&index);
                if let Err(e) = std::fs::create_dir_all(&dir) {
                    eprintln!("error: create {}: {e}", dir.display());
                    std::process::exit(1);
                }
                let path = dir.join(fragments::fragment_name(&compact, &suffix, &host));
                let mut body = String::new();
                body.push_str("# Ledger fragment — append-only, IMMUTABLE once written.\n");
                body.push_str(
                    "# Written by: tillandsias-plan append-event (orders 699-usxc, 966-7umc).\n",
                );
                body.push_str(
                    "#\n# Events go to the OVERLAY, never to plan/index.yaml: a base write falls\n\
                     # outside the plan-only push lane and would oblige the writer to pass a full\n\
                     # ./build.sh --check, which is precisely the gate a floor host or a forge may\n\
                     # not be able to run. The fold reads events from fragments, so every reader\n\
                     # sees this exactly as it would a base append; `compact` folds it into the\n\
                     # base later, on a host that can afford the gate.\n",
                );
                body.push_str("events:\n");
                body.push_str(&format!("  - packet_id: {target}\n"));
                body.push_str("    event:\n");
                body.push_str(&format!("      type: {etype}\n"));
                body.push_str(&format!("      ts: \"{ts}\"\n"));
                body.push_str(&format!("      agent_id: {agent}\n"));
                body.push_str(&format!("      host: {host}\n"));
                body.push_str(&format!(
                    "      summary: {}",
                    prose_block_scalar(summary, 8)
                ));
                if let Err(e) = std::fs::write(&path, body) {
                    eprintln!("error: write {}: {e}", path.display());
                    std::process::exit(1);
                }
                // 775-b4qz: never exit 0 on a fragment the fold would skip.
                // set-field has had this since 775-b4qz; append-event never
                // did, and a fragment the fold skips is INVISIBLE — the write
                // reports success and the finding is simply absent from every
                // answer. That is strictly worse than a refusal, and it is the
                // failure a hand-authored fragment produced fleet-wide today.
                if let Err(e) = fragments::verify_written_parses(&path) {
                    reject_written_fragment(&path, &e);
                }
                println!("appended {etype} event to {target} ({})", path.display());
            }
        }
        // Order 569. Was `usage()`, which conflated "this binary cannot do that"
        // with "you forgot an operand". The wrapper needs the two apart: the
        // first means RELAUNCH/REBUILD, the second means fix the call.
        // ORDER 636-9m79. The write path for a field correction, so the LWW
        // channel is never hand-authored.
        //
        // THREE HOSTS got this wrong on 2026-08-09, independently, within hours
        // of each other and of it being documented:
        //   linux    re-declared a packet under `packets:` to mark it done — a
        //            G-Set no-op; 11 of 21 completions were discarded (635-i6vm)
        //   macos    wrote `type: completed` EVENTS with no status block, so a
        //            packet that passed 5/5 with evidence stayed claimable
        //   windows  filed 642-fedr on the naming: the channel is called
        //            `status:` but corrects ANY field, so nobody finds it
        //
        // Three independent hosts is a write-path defect, not three mistakes.
        // 636-9m79's exit criteria call a helper "the strongest — it removes the
        // choice". This also closes 600-c266: unlike `append-event`, which
        // locates packets by their item prefix in the BASE ledger and so cannot
        // see fragment-only packets, this resolves against the FOLDED ledger.
        //
        // Named `set-field`, not `set-status`: the channel is field-generic, and
        // naming it for one field is exactly what hid it.
        // ORDER 1601-398e. THE AMEND PATH FOR A LIST FIELD.
        //
        // set-field refuses lists (1184-tj2q), a changed copy of a trunk
        // fragment is refused by the plan lane, and re-declaring a packet is a
        // G-Set no-op, so until this a list field on trunk could only be
        // "superseded" by a note — which no closure check reads. Measured on
        // 1600-nn5b: the amended criteria went on trunk as a note (21274bc28)
        // while the declared list still governed closure.
        //
        // This writes ONE `list-replace` event carrying the WHOLE new list. The
        // fold treats each list field as an LWW register keyed by (ts, host);
        // the declaration stays byte-unchanged and only the folded value moves.
        "list-replace" => {
            let mut positional: Vec<String> = Vec::new();
            let mut ts: Option<String> = None;
            let mut agent: Option<String> = None;
            let mut host: Option<String> = None;
            let mut reason: Option<String> = None;
            let mut reason_file: Option<String> = None;
            let mut items_file: Option<String> = None;
            let mut empty = false;
            let mut backfill = false;
            let mut i = 1;
            while i < args.len() {
                let value = |i: &mut usize| -> String {
                    *i += 1;
                    args.get(*i).cloned().unwrap_or_else(|| {
                        eprintln!("error: {} needs a value", args[*i - 1]);
                        std::process::exit(2);
                    })
                };
                match args[i].as_str() {
                    "--ts" => ts = Some(value(&mut i)),
                    "--agent" => agent = Some(value(&mut i)),
                    "--host" => host = Some(value(&mut i)),
                    "--reason" => reason = Some(value(&mut i)),
                    "--reason-file" => reason_file = Some(value(&mut i)),
                    "--items-file" => items_file = Some(value(&mut i)),
                    "--empty" => empty = true,
                    "--backfill" => backfill = true,
                    other if other.starts_with("--") => {
                        eprintln!(
                            "error: unknown flag '{other}' for list-replace (usage: <ref> <field> \
                             <item>... | --items-file <path> | --empty, then --reason TEXT or \
                             --reason-file <path>, [--ts ISO] [--host H] [--agent A])"
                        );
                        std::process::exit(2);
                    }
                    other => positional.push(other.to_string()),
                }
                i += 1;
            }
            if positional.len() < 2 {
                usage();
            }
            let reference = positional[0].clone();
            let field = positional[1].clone();
            if !fragments::LIST_REPLACE_FIELDS.contains(&field.as_str()) {
                eprintln!(
                    "refused:list-replace:not-a-list-field — '{field}' is not one of {} (1601-398e). \
                     Scalars are written with set-field.",
                    fragments::LIST_REPLACE_FIELDS.join(", ")
                );
                std::process::exit(2);
            }
            // Items come from argv OR a file (one per line), never both: a file
            // is read by this process, so no shell can rewrite an item.
            let mut items: Vec<String> = positional[2..].to_vec();
            if let Some(path) = items_file.as_deref() {
                if !items.is_empty() {
                    eprintln!("error: pass items as arguments OR --items-file, not both");
                    std::process::exit(2);
                }
                match read_prose_source(path) {
                    Ok(text) => {
                        items = text
                            .lines()
                            .map(str::trim)
                            .filter(|l| !l.is_empty())
                            .map(String::from)
                            .collect()
                    }
                    Err(e) => {
                        eprintln!("error: cannot read --items-file {path}: {e}");
                        std::process::exit(2);
                    }
                }
            } else {
                for item in &items {
                    reject_shell_mangled_prose(item);
                }
            }
            // An empty list removes every entry, so it is accepted only when it
            // is asked for by name; a forgotten argument must not clear a list.
            if items.is_empty() != empty {
                if empty {
                    eprintln!("error: --empty takes no items — it replaces the list with []");
                } else {
                    eprintln!(
                        "refused:list-replace:empty-list — no items given. To replace \
                         {field} with an empty list, say so with --empty (1601-398e)."
                    );
                }
                std::process::exit(2);
            }
            let reason = match (reason, reason_file) {
                (Some(_), Some(_)) => {
                    eprintln!("error: --reason and --reason-file are mutually exclusive");
                    std::process::exit(2);
                }
                (Some(r), None) => {
                    reject_shell_mangled_prose(&r);
                    r
                }
                (None, Some(path)) => match read_prose_source(&path) {
                    Ok(t) => t,
                    Err(e) => {
                        eprintln!("error: cannot read --reason-file {path}: {e}");
                        std::process::exit(2);
                    }
                },
                (None, None) => String::new(),
            };
            if reason.trim().is_empty() {
                eprintln!(
                    "refused:list-replace:no-reason — a replace overrides a declaration, so it \
                     says why: --reason TEXT or --reason-file <path>"
                );
                std::process::exit(2);
            }
            let ts = resolve_ts(ts, backfill, "list-replace");
            let Some(packet) = ledger.resolve(&reference) else {
                eprintln!("error: {}", unresolved_reason(&ledger, &reference));
                std::process::exit(1);
            };
            let target = ledger.id_of(packet);
            if ledger.is_archived(&target) {
                eprintln!(
                    "error: {reference} resolves to {target}, which is ARCHIVED — a replace \
                     there lands in a fragment no reader folds"
                );
                std::process::exit(1);
            }
            // A scalar in the declaration is a different shape, not an older
            // list; replacing it would change the field's type under its readers.
            if packet.get(&field).is_some() && !field_is_list(packet, &field) {
                eprintln!(
                    "refused:list-replace:declared-scalar — {target}.{field} is declared as a \
                     scalar, not a list; nothing was written"
                );
                std::process::exit(2);
            }
            // A dependency edge to nothing is a dangling reference `check`
            // refuses, so it is refused here, before a byte is written.
            if field == "depends_on" {
                for item in &items {
                    if ledger.resolve(item).is_none() {
                        eprintln!(
                            "refused:list-replace:unresolved-dependency — '{item}' resolves to \
                             no packet; nothing was written"
                        );
                        std::process::exit(2);
                    }
                }
            }
            let agent = resolve_writer_agent(agent);
            let host = host
                .filter(|h| !h.trim().is_empty())
                .map(require_acceptable_host)
                .unwrap_or_else(resolve_writer_host);
            let compact = loop_status::iso_to_compact(&ts);
            let suffix = format!(
                "{:08x}",
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.subsec_nanos())
                    .unwrap_or(0)
            );
            let dir = fragments::fragment_dir(&index);
            if let Err(e) = std::fs::create_dir_all(&dir) {
                eprintln!("error: create {}: {e}", dir.display());
                std::process::exit(1);
            }
            let path = dir.join(fragments::fragment_name(&compact, &suffix, &host));
            let mut body = String::new();
            body.push_str("# Ledger fragment — append-only, IMMUTABLE once written.\n");
            body.push_str("# Written by: tillandsias-plan list-replace (order 1601-398e).\n");
            body.push_str(
                "#\n# The WHOLE new list for one field. The fold takes the latest replace\n\
                 # by (ts, host) as the field's value; the declaration is never edited.\n",
            );
            body.push_str("events:\n");
            body.push_str(&format!("  - packet_id: {target}\n"));
            body.push_str("    event:\n");
            body.push_str("      type: list-replace\n");
            body.push_str(&format!("      ts: \"{ts}\"\n"));
            body.push_str(&format!("      agent_id: {agent}\n"));
            body.push_str(&format!("      host: {host}\n"));
            body.push_str(&format!("      field: {field}\n"));
            if items.is_empty() {
                body.push_str("      items: []\n");
            } else {
                body.push_str("      items:\n");
                for item in &items {
                    // A JSON string is a valid YAML double-quoted scalar, so no
                    // item can be read back as a number, a bool or a mapping.
                    let quoted = serde_json::to_string(item).unwrap_or_default();
                    body.push_str(&format!("        - {quoted}\n"));
                }
            }
            body.push_str(&format!(
                "      summary: {}",
                prose_block_scalar(&reason, 8)
            ));
            if let Err(e) = std::fs::write(&path, body) {
                eprintln!("error: write {}: {e}", path.display());
                std::process::exit(1);
            }
            if let Err(e) = fragments::verify_written_parses(&path) {
                reject_written_fragment(&path, &e);
            }
            println!(
                "ok: {target}.{field} replaced with {} item(s) at {ts} by {host} ({})",
                items.len(),
                path.display()
            );
        }
        "set-field" => {
            // args[0] is the subcommand itself (same convention as the `status`
            // arm's args.get(1)); skip it or the subcommand name becomes the
            // packet reference and every invocation refuses.
            // ORDER 1285-vz27. THE PARSER USED TO SKIP `i += 2` FOR ANY TOKEN
            // STARTING WITH `--`, which is two bugs in one line:
            //
            //   an UNKNOWN flag silently ate the next token, so a typo or a
            //   flag borrowed from a sibling subcommand (--value-file, which
            //   set-field never had) vanished along with its argument; and
            //
            //   a VALUELESS flag (--append/--replace/--backfill) ate the token
            //   after it, which is normally the NEXT FLAG's name — shifting
            //   every later token left and promoting some unrelated string to
            //   the positional VALUE.
            //
            // Both then WROTE and printed a success line. Measured on macneo
            // 2026-09-19: `next_action` on a p1 row was overwritten with the
            // literal `tlatoanis-macbook-neo`, and `check` reported ok, ids
            // unique, references sound — every validator passing over a field
            // that had just been replaced by a hostname. Reproduced here on a
            // throwaway ledger with the same command line: `--append` consumed
            // `--ts`, and the row's next_action gained a dated attribution line
            // whose entire content was a bare timestamp. THE PAYLOAD DEPENDS ON
            // ARG ORDER; the defect does not.
            //
            // The vocabulary is declared so an unknown flag can be NAMED rather
            // than absorbed. A flag that takes a value must be listed here when
            // it is added, and forgetting to costs a refusal, not a silent write.
            const VALUE_FLAGS: &[&str] = &[
                "--ts",
                "--host",
                "--reason",
                "--evidence",
                "--reopen-evidence",
                "--value-file",
                "--story",
                "--over-wip",
                "--agent",
            ];
            const BOOL_FLAGS: &[&str] = &["--append", "--replace", "--backfill"];

            let positional: Vec<String> = {
                let mut out = Vec::new();
                let mut i = 1;
                while i < args.len() {
                    let a = args[i].as_str();
                    if a.starts_with("--") {
                        if VALUE_FLAGS.contains(&a) {
                            i += 2;
                        } else if BOOL_FLAGS.contains(&a) {
                            i += 1;
                        } else {
                            eprintln!(
                                "error: unknown flag '{a}' for set-field — REFUSED before any write.\n\
                                 \n\
                                 An unknown flag used to be skipped ALONG WITH THE TOKEN AFTER IT, so the\n\
                                 value that followed became the field value and the write reported success\n\
                                 (order 1285-vz27: a p1 row's next_action was overwritten with a hostname).\n\
                                 \n\
                                 set-field accepts:\n\
                                   with a value: --ts --host --reason --evidence --reopen-evidence --value-file\n\
                                                 --story --over-wip --agent\n\
                                   on their own: --append --replace --backfill\n\
                                 \n\
                                 For long prose use --value-file <path>, so no shell ever sees the text."
                            );
                            std::process::exit(2);
                        }
                    } else {
                        out.push(args[i].clone());
                        i += 1;
                    }
                }
                out
            };
            let flagged = |name: &str| -> Option<String> {
                args.iter()
                    .position(|a| a == name)
                    .and_then(|i| args.get(i + 1))
                    .cloned()
            };
            // ORDER 1285-vz27, criterion 2. PROSE FROM A FILE, so no shell ever
            // sees the text. append-event has had --summary-file for exactly
            // this reason; set-field offering only a positional <value> is what
            // pushed long-form writes through shell quoting in the first place,
            // and a long-form field is where a mangled value does the most harm.
            // ORDER 2525-prow: optional, and held to append-event's grammar.
            let agent = args.iter().any(|a| a == "--agent").then(|| {
                writer_agent_from(flagged("--agent"), None).unwrap_or_else(|msg| {
                    eprintln!("{msg}");
                    std::process::exit(2);
                })
            });
            let value_file = flagged("--value-file");
            if let Some(ref vf) = value_file {
                if positional.len() > 2 {
                    eprintln!(
                        "error: both a positional <value> and --value-file {vf} were given — REFUSED.\n\
                         Pass the value one way or the other; guessing which the caller meant is how\n\
                         1285-vz27 wrote a hostname into a p1 row's next_action."
                    );
                    std::process::exit(2);
                }
                if positional.len() < 2 {
                    eprintln!(
                        "usage: tillandsias-plan set-field <id|order> <field> --value-file <path> [...]"
                    );
                    std::process::exit(2);
                }
            }

            if value_file.is_none() && positional.len() < 3 {
                eprintln!(
                    "usage: tillandsias-plan set-field <id|order> <field> <value> [--ts ISO] [--host H] [--reason TEXT] [--append|--replace]\n\
                     \n\
                     On a long-form field (next_action, context, notes, title, deliverable,\n\
                     verifiable_closure, unscoreable, provenance, progress_summary) a value that\n\
                     drops lines the old value carried is REFUSED (1151-td46), because those lines\n\
                     may be another host's warning and the LWW channel replaces wholesale:\n\
                       --append   keep every old line, add yours under a dated attribution line\n\
                       --replace  drop them deliberately, having read what the refusal listed"
                );
                std::process::exit(2);
            }
            let (target, field) = (positional[0].clone(), positional[1].clone());
            let value = match value_file {
                Some(ref path) => match std::fs::read_to_string(path) {
                    Ok(text) => text.trim_end_matches('\n').to_string(),
                    Err(e) => {
                        eprintln!("error: --value-file {path}: {e} — REFUSED before any write");
                        std::process::exit(2);
                    }
                },
                None => positional[2].clone(),
            };

            // ORDER 1285-vz27, criterion 3. THE OBSERVABLE SIGNATURE OF THE
            // MISPARSE. When a flag ate the wrong token, the value that landed
            // was byte-identical to some OTHER flag's argument on the same
            // command line — macneo's was the --host value, and the
            // reproduction here landed the --ts value. The parse above should
            // make that unreachable, but this is cheap and it is the check that
            // would have caught the original incident BEFORE the ledger was
            // written, whatever future flag handling gets wrong.
            if value_file.is_none() {
                for f in VALUE_FLAGS.iter().chain(BOOL_FLAGS.iter()) {
                    if let Some(other) = flagged(f)
                        && other == value
                        && !other.is_empty()
                    {
                        eprintln!(
                            "error: the value is byte-identical to the argument of {f} ('{value}') — REFUSED.\n\
                                 \n\
                                 That is the signature of a flag consuming the wrong token (1285-vz27): the\n\
                                 field would be written with a timestamp, a hostname or a reason string that\n\
                                 the caller meant for a flag. If the value is genuinely meant to equal that\n\
                                 argument, pass it with --value-file, which is not subject to this check."
                        );
                        std::process::exit(2);
                    }
                }
            }

            // Resolve against the FOLDED ledger so a fragment-only packet is
            // reachable. A typo must refuse, never write a fragment that
            // silently applies to nothing.
            let Some(packet) = ledger.resolve(&target) else {
                eprintln!(
                    "error: no packet resolves '{target}' in the folded ledger (base + fragments)"
                );
                std::process::exit(1);
            };
            let Some(pid) = str_field(packet, "packet_id").map(|s| s.to_string()) else {
                eprintln!("error: resolved packet has no packet_id");
                std::process::exit(1);
            };

            // ORDER 1431-k6s7 — the write-side twin of append-event's 896-f8ti.
            // `resolve()` falls through to the ARCHIVE last, which is right for
            // reads and wrong for a write: a set-field on an archived order
            // printed ok: and filed a fragment the live fold drops ("dropped-entry
            // … NO SUCH PACKET"), caught only by the release preflight as
            // plan-ledger-incomplete (yoga: `set-field 606-um5s next_action
            // --append …`). Refuse before any write, naming it archived, with its
            // own remedy — the reference is right; the target is finished. No
            // archived-reopen path exists, so this removes nothing that worked.
            if ledger.is_archived(&pid) {
                eprintln!(
                    "error: {target} resolves to {pid}, which is ARCHIVED (completed work, in \
                     plan/archive/) — REFUSED before any write. A field set here lands in a \
                     fragment no reader folds. Your reference is not a typo; the target is \
                     finished. If this work is genuinely continuing, file a new packet citing {pid}."
                );
                std::process::exit(1);
            }

            // ORDER 1201-hsf9 — A CLAIM MUST NAME A WORKSTATION.
            //
            // `status: in_progress` is the one write whose whole purpose is to
            // tell a coordinator WHOM TO ASK. Defaulted, it records the compiled
            // platform (772-4se9, deliberate and unit-tested), so every host on
            // one platform claims under the same name and the sweep that has to
            // name one cannot. MEASURED 2026-09-15: this coordinator asked the
            // wrong host to release a live claim, and after the channel fix
            // (1198-7q95) the same wrong message was still constructible,
            // because 1155-jurn reads `claimant:windows` and esme and yolanda
            // are both windows.
            //
            // ROUTE (a) OF THE THREE THE ROW RECORDS, chosen because it is the
            // only one that keeps 772-4se9's guarantee AND its test
            // byte-identical: the default is untouched everywhere else, and the
            // claim is refused rather than mis-attributed. It makes a discipline
            // that was already written down mechanical — the worker skill's
            // canonical claim has passed `--host "$(hostname -s)"` all along,
            // and the claims that landed as `linux` were the ones that did not
            // follow it.
            //
            // NARROW BY CONSTRUCTION. It fires only when the host would be the
            // COMPILED PLATFORM: an explicit `--host` always wins (even
            // `--host linux`), and TILLANDSIAS_HOST_KIND=forge still answers, so
            // the forge lane is untouched. Only the platform fallback — the one
            // string that cannot identify a machine — is refused.
            //
            // PLACED HERE, BEFORE THE LIST/SCALAR SPLIT, AND THAT IS LOAD-BEARING.
            // set-field resolves the writer host in TWO places, once per branch
            // (1184-tj2q added the list arm). The first draft of this guard went
            // into the first `flagged("--host")` the file offered, which is the
            // LIST arm — and `status` is a scalar, so the guard was never reached
            // and a claim with no host still wrote `host: linux`. The fixture's
            // arm 1 caught it. A guard that must hold for a field belongs above
            // every branch that field can take.
            //
            // AN EXPLICIT --host ALWAYS WINS, INCLUDING `--host <platform>`.
            // The defect is a SILENT DEFAULT producing a claim nobody can
            // attribute; an explicit platform is a deliberate, traceable choice
            // by someone who can be asked why. Refusing that too would leave no
            // override at all, and a guard with no escape hatch is an argument
            // for reaching past it — the same reasoning that makes a narrow
            // override better than `--no-verify`. So the condition tests
            // ABSENCE of the flag, not the value of the resolved host.
            {
                let host_flag_given = args.iter().any(|a| a == "--host");
                let claim_host = resolve_writer_host();
                if field == "status"
                    && value == "in_progress"
                    && !host_flag_given
                    && claim_host == std::env::consts::OS
                {
                    eprintln!(
                        "refused:set-field:claim-without-a-host — a claim on '{pid}' would record \
                         its holder as '{claim_host}', the compiled platform, which every host on \
                         this platform shares (1201-hsf9).\n\
                         \n\
                         WHY THIS IS REFUSED RATHER THAN DEFAULTED. A claim's whole purpose is to \
                         tell a coordinator whom to ask to let go. Two hosts claiming as \
                         '{claim_host}' are indistinguishable exactly when a sweep needs to name \
                         one, and the coordinator then asks the wrong host — measured twice on \
                         2026-09-15.\n\
                         \n\
                         REMEDY, which the worker skill already prescribes:\n\
                           set-field {pid} status in_progress --host \"$(hostname -s)\" --reason ...\n\
                         \n\
                         An explicit --host always wins, including --host {claim_host} if you \
                         genuinely mean the platform. Every other field and every other status \
                         value is unaffected; the 772-4se9 platform default is unchanged."
                    );
                    std::process::exit(2);
                }
            }
            // ORDER 1367-2sbc — A HOST FINISHES OR RELEASES BEFORE IT STARTS MORE.
            //
            // Operator, 2026-09-23: "we have started a lot of plan work at the
            // same time and now they're all incomplete". Measured over
            // 2026-09-13..23: median concurrent claims per host was 1, but hosts
            // climbed to 10, 8 and 6, and filing outran closing six days running.
            // The rule (methodology/distributed-work.yaml packet_discipline) was
            // prose; this makes it the claim path's own refusal.
            //
            // A claim is `status in_progress`. The host's LIVE claims are the
            // packets whose winning status write is in_progress AND names this
            // host (the 1065-4t7t lease). Packets claimed with `--story <id>`
            // count as ONE unit; the cap (packet_discipline.wip_limit, read, not
            // restated) bounds the loose ones. A new story is refused while any
            // member of another held story is still in_progress.
            //
            // THE OVERRIDE IS NAMED AND RECORDED: `--over-wip "<why>"` admits the
            // claim and writes the reason and the held orders as an event, so a
            // coordinator can see every time the limit was set aside and by whom.
            let claim_story = flagged("--story");
            let over_wip = flagged("--over-wip");
            let mut wip_override_note: Option<String> = None;
            if let Some(ref s) = claim_story
                && (s.is_empty()
                    || !s
                        .chars()
                        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'))
            {
                eprintln!(
                    "error: --story '{s}' — a story id is lowercase letters, digits and '-' \
                     (it is written into the claim's own entry) — REFUSED before any write"
                );
                std::process::exit(2);
            }
            if claim_story.is_some() && !(field == "status" && value == "in_progress") {
                eprintln!(
                    "error: --story applies only to a claim (status in_progress) — REFUSED before any write"
                );
                std::process::exit(2);
            }
            // ORDER 1588-27v3 — A CLAIM NAMES A FLEET HOST.
            //
            // The cap below counts claims per host STRING. Measured on
            // tlatoanis-macbook-air 2026-10-11: the real host was refused at
            // wip 16/3, and the same claim with `--host x` WROTE a fragment,
            // because "x" holds nothing. The claim then reads as held by a host
            // nobody can ask to let go. The hosts come from ONE reviewable list,
            // packet_discipline.fleet_hosts, so a new host enters by a PR to
            // methodology, not by typing a new string. There is no override: an
            // unlisted host has no cap to go over, and --over-wip already exists
            // for the cap itself.
            if field == "status" && value == "in_progress" {
                let claim_host = flagged("--host").unwrap_or_else(resolve_writer_host);
                let refusal = match fleet_hosts_of(&index) {
                    FleetHosts::NoMethodology => None,
                    FleetHosts::Listed(ref hosts) if hosts.contains(&claim_host) => None,
                    FleetHosts::Listed(hosts) => Some(format!(
                        "refused:set-field:unknown-host:{claim_host} — '{claim_host}' is not in \
                         methodology/distributed-work.yaml packet_discipline.fleet_hosts \
                         ({}), so the WIP cap could not count this claim and no fleet host \
                         would hold it (1588-27v3).",
                        hosts.join(", ")
                    )),
                    FleetHosts::Unreadable => Some(format!(
                        "refused:set-field:no-fleet-host-list — methodology/distributed-work.yaml \
                         is beside this ledger but packet_discipline.fleet_hosts is absent or \
                         not a non-empty list of host labels, so the claim by '{claim_host}' \
                         cannot be checked (1588-27v3)."
                    )),
                };
                if let Some(why) = refusal {
                    eprintln!(
                        "{why}\n\
                         \n\
                         REMEDY: claim as your fleet host (in a forge that is \
                         $TILLANDSIAS_GIT_HOST, not the container hostname). A host that is \
                         not listed yet is added to packet_discipline.fleet_hosts by a PR \
                         before it claims. Nothing was written."
                    );
                    std::process::exit(2);
                }
            }
            if field == "status" && value == "in_progress" {
                let claim_host = flagged("--host").unwrap_or_else(resolve_writer_host);
                let frag_dir = fragments::fragment_dir(&index);
                let (cap, cap_source) = wip_limit_of(&index);
                let mut loose: Vec<String> = Vec::new();
                let mut stories: std::collections::BTreeMap<String, Vec<String>> =
                    std::collections::BTreeMap::new();
                for p in &ledger.packets {
                    let Some(other) = str_field(p, "packet_id") else {
                        continue;
                    };
                    if other == pid || str_field(p, "status") != Some("in_progress") {
                        continue;
                    }
                    let Some((h, _)) = ledger.status_lease_of(other) else {
                        continue;
                    };
                    if h != claim_host {
                        continue;
                    }
                    let order = str_field(p, "order").unwrap_or(other).to_string();
                    match claim_story_of(&ledger, &frag_dir, other) {
                        Some(st) => stories.entry(st).or_default().push(order),
                        None => loose.push(order),
                    }
                }
                let other_story = claim_story.as_ref().and_then(|s| {
                    stories
                        .iter()
                        .find(|(k, _)| *k != s)
                        .map(|(k, v)| (k.clone(), v.clone()))
                });
                let refusal = if let Some((open, members)) = other_story {
                    Some(format!(
                        "refused:set-field:story-open:{open} — {claim_host} still holds story \
                         '{open}' ({}), and a new story waits until every member of the last \
                         one is terminal or released (1367-2sbc).",
                        members.join(", ")
                    ))
                } else if claim_story.is_none() && loose.len() >= cap {
                    Some(format!(
                        "refused:set-field:wip-limit:{}/{cap} — {claim_host} already holds {} \
                         in_progress packet(s) outside a story: {} (1367-2sbc; the limit is \
                         {cap}, from {cap_source}).",
                        loose.len(),
                        loose.len(),
                        loose.join(", ")
                    ))
                } else {
                    None
                };
                if let Some(why) = refusal {
                    match over_wip {
                        Some(ref r) if !r.trim().is_empty() => {
                            wip_override_note = Some(format!(
                                "wip-override by {claim_host}: {} — admitted past: {why}",
                                r.replace('\n', " ")
                            ));
                        }
                        _ => {
                            eprintln!(
                                "{why}\n\
                                 \n\
                                 WHY: hosts that claimed without finishing climbed to ten open \
                                 packets each, and the fleet ended a week with most work open \
                                 (operator, 2026-09-23; methodology packet_discipline).\n\
                                 \n\
                                 REMEDY: close or release one of the packets named above \
                                 (set-field <order> status completed --evidence <sha>, or \
                                 status ready with a next_action saying what is left), then \
                                 claim again. Packets claimed together as one batch share \
                                 --story <id> and count as one. If this claim genuinely must \
                                 go past the limit, pass --over-wip \"<why>\"; the reason and \
                                 the held orders are recorded on the row."
                            );
                            std::process::exit(2);
                        }
                    }
                }
            }
            // ORDER 1184-tj2q — A LIST IS NOT AN UNSET SCALAR, AND TREATING IT
            // AS ONE MAKES THE ROW VANISH.
            //
            // str_field returns None for a SEQUENCE, so a list-valued field read
            // as "<unset>" and the write replaced it with a scalar string. The
            // damage is not cosmetic: capability_tags is load-bearing in the
            // selector, where 847-wgy4's tier gate reserves `low-end` work for
            // the floor hosts and subtracts it from everyone else's pool.
            //
            // MEASURED on a throwaway ledger 2026-09-14, control first:
            //   before: select-rows --tag testing  -> the row
            //   write:  set-field <row> capability_tags "testing, low-end"
            //           -> ok: r.capability_tags <unset> -> testing, low-end
            //   after:  select-rows --tag testing  -> nothing
            //           select-rows --tag low-end  -> nothing
            // One `ok:` write, and the row matches NO tag query at all —
            // including the tags it already carried.
            //
            // 1151-td46's prose guard cannot catch this: it refuses a write that
            // DROPS LINES, and here the old value reads as unset, so there are
            // no lines to drop. A guard that protects prose cannot protect a
            // list it cannot see.
            //
            // REFUSE RATHER THAN LEARN TO WRITE LISTS. Writing one correctly
            // means rendering a sequence into the LWW channel and teaching every
            // consumer to read it, which is a change to the channel's contract;
            // scalarising silently is the failure, and stopping it is the fix
            // this order owns. The refusal names the field and the paths that
            // CAN edit a list, so the caller is redirected rather than merely
            // blocked.
            // ORDER 1437-khnx — a tier scalar outside its vocabulary would be
            // written, projected and then silently match no tier filter.
            if let Some(reason) = tillandsias_plan::tier_vocabulary_refusal(&field, &value) {
                eprintln!("refused:set-field:tier-vocabulary — {pid}.{reason} (1437-khnx)");
                std::process::exit(2);
            }
            if field_is_list(packet, &field) {
                eprintln!(
                    "refused:set-field:list-valued-field — {pid}.{field} is a LIST, and set-field writes scalars only (1184-tj2q)."
                );
                eprintln!(
                    "  Writing it here would read the existing list as <unset> and replace it with a string,"
                );
                eprintln!(
                    "  after which the row matches NO tag query — including the entries it already has."
                );
                eprintln!(
                    "  Replace the whole list instead (1601-398e): tillandsias-plan list-replace {pid} {field} <item>... --reason TEXT"
                );
                eprintln!("  Nothing was written.");
                std::process::exit(2);
            }
            let current = str_field(packet, &field).unwrap_or("<unset>").to_string();
            // 699-usxc, second half. A no-op on the FIELD must not silently
            // discard a note the caller explicitly asked to record.
            //
            // This branch used to return here unconditionally, so
            // `set-field <id> <field> <same-value> --reason "..."` printed `ok`
            // and wrote NOTHING — not the row, not the reason. Combined with
            // append-event being unable to reach fragment-only packets (the
            // other half of this packet), that left NO way to annotate such a
            // packet without also changing a field, and it bit hardest while
            // trying to correct a corrupted record: the one moment the ledger
            // most needs to accept a write. `ok` for "I discarded your text" is
            // the same unevidenced-success shape as 700-nz4n's other members.
            //
            // A bare no-op stays quiet and cheap. A no-op carrying --reason or
            // --evidence records the note and says so.
            if current == value {
                let note = flagged("--reason")
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| flagged("--evidence").filter(|s| !s.trim().is_empty()));
                let Some(note) = note else {
                    println!("ok: no-op — {pid}.{field} is already '{value}'");
                    return;
                };
                // Same defaults the field-changing path below uses, so a note
                // written here is indistinguishable from one written there.
                let ts = resolve_ts(
                    flagged("--ts"),
                    args.iter().any(|a| a == "--backfill"),
                    "set-field",
                );
                let host = flagged("--host")
                    .map(require_acceptable_host)
                    .unwrap_or_else(resolve_writer_host);
                let compact = loop_status::iso_to_compact(&ts);
                let suffix = format!(
                    "{:08x}",
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.subsec_nanos())
                        .unwrap_or(0)
                );
                let dir = fragments::fragment_dir(&index);
                if let Err(e) = std::fs::create_dir_all(&dir) {
                    eprintln!("error: create {}: {e}", dir.display());
                    std::process::exit(1);
                }
                let path = dir.join(fragments::fragment_name(&compact, &suffix, &host));
                let mut body = String::new();
                body.push_str("# Ledger fragment — append-only, IMMUTABLE once written.\n");
                body.push_str("# Written by: tillandsias-plan set-field (order 699-usxc).\n");
                body.push_str(&format!(
                    "#\n# {pid}.{field} was ALREADY '{value}', so no field changed — but the caller\n\
                     # supplied a note, and discarding it silently is what this packet is about.\n"
                ));
                body.push_str("events:\n");
                body.push_str(&format!("  - packet_id: {pid}\n"));
                body.push_str("    event:\n");
                body.push_str("      type: note\n");
                body.push_str(&format!("      ts: \"{ts}\"\n"));
                body.push_str(&format!("      host: {host}\n"));
                body.push_str(&format!("      summary: {}", prose_block_scalar(&note, 8)));
                let body = fragments::with_agent(&body, agent.as_deref());
                if let Err(e) = std::fs::write(&path, body) {
                    eprintln!("error: write {}: {e}", path.display());
                    std::process::exit(1);
                }
                // 775-b4qz: never exit 0 on a fragment the fold would skip.
                if let Err(e) = fragments::verify_written_parses(&path) {
                    reject_written_fragment(&path, &e);
                }
                println!(
                    "ok: no-op — {pid}.{field} is already '{value}'; note recorded ({})",
                    path.display()
                );
                return;
            }

            // ORDER 650-dq6u — the status write gate. Write time is the hard
            // gate; `check` stays advisory (operator constraint 2026-07-17:
            // schemas evolve on the fly). Three refusals:
            //   1. a value outside plan/schema.yaml's vocabulary
            //   2. a closure-ladder downgrade without --reopen-evidence
            //      (which records the mandatory `falsified` event)
            //   3. a closure rung asserted without --evidence
            let reopen_evidence = flagged("--reopen-evidence");
            let evidence = flagged("--evidence");
            if field == "status" {
                if !schema.statuses.is_empty() && !schema.statuses.iter().any(|s| s == &value) {
                    eprintln!(
                        "error: '{value}' is not in the status vocabulary (plan/schema.yaml): {}",
                        schema.statuses.join(", ")
                    );
                    eprintln!(
                        "       retired words (claimed, stalled, provisional, failed-retryable, parked, tested) are invalid to write — see methodology/distributed-work.yaml status_transition_protocol"
                    );
                    std::process::exit(1);
                }
                // ORDER 1211-q9bm — REFUSE A TERMINAL FLIP THAT WOULD STRAND THE
                // LONG-RUNNING VIEW, at the flip rather than at someone else's gate.
                //
                // plan/long-running.md is a filtered view of ACTIVE multi_cycle
                // packets, so a terminal packet must leave it.
                // check-long-running-view.lua enforces that correctly — but it runs
                // inside the gate (build.sh), so the refusal fires for WHOEVER LANDS
                // NEXT. Measured 2026-09-15: completing 330 left its row behind, and
                // the fleet-wide land block was paid for by yoga, who had to prove
                // the refusal was not theirs, find the owner, and decide whether
                // editing another host's lane was acceptable. The author never saw it.
                //
                // The checker's own message already names the right moment — "remove
                // each stale one, in the same commit as the change that moved it" —
                // which is a COMPLETION-TIME instruction delivered at LAND TIME to a
                // different person. Everything needed to say it earlier is here: the
                // packet, the new status, multi_cycle, and the view's contents.
                //
                // NOT A REPLACEMENT FOR THE LAND-TIME CHECK. That stays: a flip made
                // by anything that bypasses set-field would strand the view again,
                // and this guard cannot see those. Same reasoning as 940-f77j — the
                // early refusal is a courtesy to the author, the gate is the backstop.
                //
                // Same shape as the fragment-status-loss precedent recorded at
                // evidence_event_shape() above, where a checker refused AFTER the
                // write and AFTER a commit and cost this host two cycles in an hour.
                if tillandsias_plan::is_terminal_status(&value)
                    && packet
                        .get("multi_cycle")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false)
                {
                    let view_path = std::env::var("TILLANDSIAS_LONG_RUNNING_VIEW")
                        .unwrap_or_else(|_| "plan/long-running.md".to_string());
                    if let Ok(view) = std::fs::read_to_string(&view_path) {
                        // The view keys rows by ORDER, in the same `| <order> |`
                        // shape the checker parses (its view_orders() sed).
                        let order = packet
                            .get("order")
                            .map(|o| match o {
                                serde_yaml::Value::Number(n) => n.to_string(),
                                serde_yaml::Value::String(s) => s.clone(),
                                _ => String::new(),
                            })
                            .unwrap_or_default();
                        // Mirror the checker's parser rather than inventing a second
                        // one: its view_orders() is
                        //   sed -n 's/^| *\([0-9][0-9a-z-]*\) *|.*/\1/p'
                        // i.e. a leading pipe, the order token as the FIRST CELL,
                        // then a pipe. Comparing the trimmed first cell says exactly
                        // that without a regex, and keeps the two in step — a looser
                        // match here would refuse a row the gate does not see.
                        let listed = !order.is_empty()
                            && view.lines().any(|l| {
                                let t = l.trim_start();
                                t.starts_with('|')
                                    && t[1..]
                                        .split('|')
                                        .next()
                                        .is_some_and(|cell| cell.trim() == order)
                            });
                        if listed {
                            eprintln!(
                                "error: '{order}' is multi_cycle and still listed in {view_path}, which is a filtered view of ACTIVE multi_cycle packets."
                            );
                            eprintln!(
                                "       Remove its row in the SAME COMMIT as this status change (the wording check-long-running-view.lua uses)."
                            );
                            eprintln!(
                                "       Refused here rather than at land time, where the cost falls on whoever lands next rather than on you (1211-q9bm)."
                            );
                            eprintln!(
                                "       The prose columns are editorial and cannot be generated, so the row is yours to delete — not this tool's."
                            );
                            std::process::exit(1);
                        }
                    }
                }
                let cur_rank = tillandsias_plan::closure_rank(&current);
                let new_rank = tillandsias_plan::closure_rank(&value);
                let is_downgrade = match (cur_rank, new_rank) {
                    (Some(c), Some(n)) => n < c,
                    // Leaving the ladder for a working state is also downward;
                    // obsoleted (supersession) and failed (attempt ended) are
                    // lateral terminal moves, not evidence retractions.
                    (Some(_), None) => !matches!(value.as_str(), "obsoleted" | "failed"),
                    _ => false,
                };
                if is_downgrade && reopen_evidence.is_none() {
                    eprintln!(
                        "error: '{current}' -> '{value}' moves DOWN the closure ladder (implemented < completed < verified < done)."
                    );
                    eprintln!(
                        "       The only path down is a falsified event: re-run with --reopen-evidence <ref> naming the falsifying observation (650-dq6u)."
                    );
                    std::process::exit(1);
                }
                if matches!(value.as_str(), "completed" | "verified" | "done")
                    && evidence.is_none()
                    && reopen_evidence.is_none()
                {
                    eprintln!(
                        "error: writing status '{value}' requires --evidence <ref> (commit SHA + a named check result; as-wired check for verified; validation/acceptance for done) — 650-dq6u."
                    );
                    std::process::exit(1);
                }
            }

            let ts = resolve_ts(
                flagged("--ts"),
                args.iter().any(|a| a == "--backfill"),
                "set-field",
            );
            let host = flagged("--host")
                .map(require_acceptable_host)
                .unwrap_or_else(resolve_writer_host);
            let reason = flagged("--reason").unwrap_or_default();

            // ORDER 1151-td46 — A LONG-FORM FIELD IS NOT A SCALAR, AND THE
            // LWW CHANNEL TREATS IT AS ONE.
            //
            // MEASURED on esme 2026-09-13 while attaching evidence to 793-zumy:
            // one set-field on next_action replaced it wholesale and dropped
            // three load-bearing lines OTHER HOSTS had written — a verification
            // debt note, "DO NOT MOVE legacy_tier WITHOUT TELLING YOGA" (a
            // downstream `grep -m1` makes key ORDER load-bearing there), and the
            // hwfp-v2 field list. They were restored only because the tool
            // happened to echo the old value's tail. check-fragment-status-loss
            // guards the STATUS channel; nothing in the gate chain reads prose.
            //
            // THE REFUSAL IS ABOUT DROPPED LINES, not about length. Rewriting a
            // long field freely is fine as long as every old line survives
            // somewhere in the new text — which is what a genuine edit of one
            // sentence looks like, and what a wholesale replacement does not.
            let long_form = matches!(
                field.as_str(),
                "next_action"
                    | "context"
                    | "notes"
                    | "title"
                    | "deliverable"
                    | "verifiable_closure"
                    | "unscoreable"
                    | "provenance"
                    | "progress_summary"
            );
            let want_replace = args.iter().any(|a| a == "--replace");
            let want_append = args.iter().any(|a| a == "--append");
            if want_replace && want_append {
                eprintln!("error: --replace and --append are mutually exclusive (1151-td46)");
                std::process::exit(2);
            }
            // --append is a MERGE, and it is the default way to add a
            // correction: the old text survives verbatim, the new text follows
            // under a dated attribution line so a later reader can tell who
            // added which half. Computed before the drop check, because after
            // the merge nothing is dropped and the check has nothing to say.
            let value = if want_append && long_form && current != "<unset>" {
                format!("{current}\n\n[{ts} {host}] {value}")
            } else {
                value
            };
            if long_form && !want_replace && current != "<unset>" {
                let new_lines: Vec<&str> = value.lines().map(str::trim_end).collect();
                let dropped: Vec<&str> = current
                    .lines()
                    .map(str::trim_end)
                    .filter(|old| !old.trim().is_empty())
                    .filter(|old| !new_lines.iter().any(|n| n == old))
                    .collect();
                if !dropped.is_empty() {
                    eprintln!(
                        "refused:set-field:would-drop-prose — {} line(s) of {pid}.{field} are not present in the new value (1151-td46):",
                        dropped.len()
                    );
                    for d in dropped.iter().take(20) {
                        eprintln!("  would drop: {d}");
                    }
                    if dropped.len() > 20 {
                        eprintln!("  ... and {} more", dropped.len() - 20);
                    }
                    eprintln!();
                    eprintln!(
                        "  Those lines may be ANOTHER HOST'S warning: this field is shared and the"
                    );
                    eprintln!(
                        "  LWW channel replaces it wholesale. Three were dropped this way on"
                    );
                    eprintln!("  2026-09-13 and caught only by luck.");
                    eprintln!(
                        "    --append   keep every old line and add yours under a dated heading"
                    );
                    eprintln!("    --replace  you have read the lines above and they should go");
                    std::process::exit(2);
                }
            }

            let compact = loop_status::iso_to_compact(&ts);
            let suffix = format!(
                "{:08x}",
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.subsec_nanos())
                    .unwrap_or(0)
            );
            let dir = fragments::fragment_dir(&index);
            if let Err(e) = std::fs::create_dir_all(&dir) {
                eprintln!("error: create {}: {e}", dir.display());
                std::process::exit(1);
            }
            let path = dir.join(fragments::fragment_name(&compact, &suffix, &host));

            // ORDER 832-698m → 775-b4qz. The value is EMITTED AS YAML, not
            // interpolated — the rendering lives in fragments::lww_value_lines
            // (via set_field_fragment_body) beside the fold it must survive,
            // with the unit tests that pin it. Short history, because this
            // line broke twice: raw interpolation let a "Wave 2: (1) …"
            // next_action open a nested mapping (fragment unparseable, ok:
            // printed anyway); the serde_yaml fix then broke on MULTI-LINE
            // prose, whose block-scalar continuation lines serde_yaml indents
            // from the document root, not the column-4 key. Both times the
            // pre-push gate caught what set-field blessed — the write-time
            // verification below is 775-b4qz closing that exit-0 gap.
            let mut event_blocks: Vec<(String, String)> = Vec::new();
            if let Some(refs) = &reopen_evidence {
                // The mandatory record for a ladder downgrade (650-dq6u): the
                // falsified event IS the transition; the LWW row above merely
                // mirrors it into the header.
                event_blocks.push((
                    "falsified".to_string(),
                    format!(
                        "falsified '{current}' claim; evidence: {} — status set to '{value}', new attempt epoch",
                        refs.replace('\n', " ")
                    ),
                ));
            } else if let Some(refs) = &evidence {
                // 696-6byc: the event TYPE must follow the status being written.
                // This was hardcoded to `completed`, which was harmless while
                // every status worth attaching evidence to was terminal. The
                // 650-dq6u ladder added the non-terminal `implemented` rung, and
                // from then on an honest `--evidence "..."` on a non-terminal
                // rung emitted a fragment claiming completion in the event
                // stream while the status channel said otherwise —
                // check-fragment-status-loss.lua (correctly) refused it, AFTER
                // the write and AFTER a commit, and its remedy text describes
                // the other violation class. It cost two cycles on this host in
                // one hour before being fixed here.
                let (event_type, prefix) = evidence_event_shape(&value);
                event_blocks.push((
                    event_type.to_string(),
                    format!("{prefix}: {}", refs.replace('\n', " ")),
                ));
            }
            if !reason.is_empty() {
                event_blocks.push(("note".to_string(), reason.replace('\n', " ")));
            }
            if let Some(note) = wip_override_note.take() {
                event_blocks.push(("note".to_string(), note));
            }
            let body =
                fragments::set_field_fragment_body(&pid, &field, &value, &ts, &host, &event_blocks);
            let body = fragments::with_agent(&body, agent.as_deref());
            let body = match claim_story {
                Some(ref st) => fragments::with_claim_story(&body, st),
                None => body,
            };
            // ORDER 1458-8y85. A DELIBERATE --replace of long-form prose writes
            // an acknowledgement into its own bytes: the sha256 of the exact
            // folded value it read and replaced. check-append-vs-origin-fold.lua
            // (1261-bn7v) admits the drop only when that hash equals ORIGIN's
            // current fold of the field, so "I read these lines and drop them"
            // is distinguishable from "I never saw them" (a peer's newer append
            // that this host had not fetched still differs, and is still
            // refused). Trailing newlines are trimmed on both sides: the guard
            // reads origin's value through a shell command substitution.
            let body = if want_replace && long_form && current != "<unset>" {
                fragments::with_replace_acknowledgement(&body, &replace_ack_sha256(&current))
            } else {
                body
            };

            if let Err(e) = std::fs::write(&path, body) {
                eprintln!("error: write {}: {e}", path.display());
                std::process::exit(1);
            }
            // 775-b4qz: re-parse with the fold's parser and confirm the value
            // reads back byte-identical BEFORE claiming success.
            if let Err(e) = fragments::verify_written_lww(&path, &pid, &field, &value) {
                reject_written_fragment(&path, &e);
            }
            println!(
                "ok: {pid}.{field} {current} -> {value} ({})",
                path.display()
            );
        }
        "plan-events" => {
            // ORDER 882-vqe4. Print a packet's FOLDED events — base plus
            // fragment overlay — one per line, `<type>\t<ts>`, oldest first as
            // stored.
            //
            // WHY A SUBCOMMAND RATHER THAN A GREP AT THE CALLER.
            // check-stranded-in-progress.sh counted a packet's activity by
            // grepping packet_id across the fragment overlay files, which sees only
            // the fragment overlay. Compaction folds fragments into the base as
            // routine garbage collection, and after a fold that grep returns
            // zero for a packet whose whole history is intact. Measured on the
            // live ledger 2026-08-25: 865-n8vq carried 35 progress events in
            // the base and the detector saw 0, so it reported a p0 the
            // coordinator had touched 106 minutes earlier as STRANDED.
            //
            // The durable fix is not a second grep with a wider window — that
            // is the same defect one storage location later. It is to ask the
            // thing that already folds correctly for every other reader. This
            // is the 704-zcgi shape: a hand-rolled re-derivation of a fold is
            // the defect, and fixing the instance without removing the copy
            // leaves the next caller to make it again.
            //
            // Exit 0 with output when the packet has events; exit 0 with NO
            // output when it exists and has none — an existing packet with no
            // activity is a real and meaningful answer, and it is precisely
            // what a genuinely stranded claim looks like. Exit 1 only when the
            // packet_id resolves to nothing, so a caller cannot silently read a
            // typo as "no activity".
            let want = match args.get(1) {
                Some(p) if !p.starts_with("--") => p.clone(),
                _ => {
                    eprintln!("usage: tillandsias-plan plan-events <packet_id|order>");
                    std::process::exit(2);
                }
            };
            let pkt = ledger.packets.iter().find(|p| {
                str_field(p, "packet_id") == Some(want.as_str())
                    || str_field(p, "order") == Some(want.as_str())
            });
            let Some(pkt) = pkt else {
                eprintln!("error: no packet matches '{want}'");
                std::process::exit(1);
            };
            if let Some(seq) = pkt.get("events").and_then(serde_yaml::Value::as_sequence) {
                for ev in seq {
                    let ty = ev
                        .get("type")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("unknown");
                    let ts = ev
                        .get("ts")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("-");
                    // ORDER 992-w7ds. `<type>\t<ts>` could not tell a CLAIM from
                    // a RELEASE — both are `note` — so a row that was claimed,
                    // worked and deliberately released reads exactly like one
                    // nobody has ever touched. Measured on the live ledger
                    // 2026-09-03: 216 of 424 `ready` rows carry events, so 51%
                    // of the queue a coordinator reads as unstarted is not.
                    // Two hosts were dispatched onto finished work that night.
                    // The host and the summary's FIRST LINE are what
                    // discriminate, so they are appended rather than replacing
                    // anything. Safe by measurement, not by assumption: this
                    // format has NO runtime consumer anywhere in the tree — only
                    // the dispatch arm, the usage string, capabilities.txt, and
                    // one comment in check-stranded-in-progress.sh describing a
                    // call 946-pdpi already moved to `expire-claims`.
                    let host = ev
                        .get("host")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("-");
                    // Truncated on CHARACTER boundaries, not bytes — a summary
                    // may carry non-ASCII and a byte slice would panic. Capped
                    // because this view is scanned, not read: an uncapped line
                    // is a paragraph, and a roll call over a few hundred rows
                    // stops being legible, which is the job it was widened for.
                    let raw = ev
                        .get("summary")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("")
                        .lines()
                        .next()
                        .unwrap_or("");
                    let summary: String = if raw.chars().count() > 100 {
                        format!("{}…", raw.chars().take(100).collect::<String>())
                    } else {
                        raw.to_string()
                    };
                    println!("{ty}\t{ts}\t{host}\t{summary}");
                }
            }
            log_cli_usage(&subcommand, "answered", start_time.elapsed().as_millis());
        }
        "expire-claims" => {
            // ORDER 672-bz7u — 641-e2qa criterion 2: a claim that produces no
            // event within its cycle must return the packet to ready
            // automatically. Lives HERE and not in bash because the claim age
            // is only knowable from the folded ledger, and grepping for it
            // shell-side is the brittle parsing 456 eliminated.
            // ORDER 1067-24q6 — THE DEFAULT IS THE FIX. This used to be
            // `let mut dry_run = false`, i.e. bare `expire-claims` WROTE.
            // Three independent hosts released another host's lease in one
            // day by running it to look: tlatoanis-macbook-air 14:49Z (bare),
            // macuahuitl 16:41Z (`--list-live`, a flag whose name says list),
            // yoga 17:5xZ (bare, while reading for 1034-whsp). Each caught it
            // only by checking `git status` afterwards; the claim recipe every
            // cycle runs is `git add plan/index.d/`, which would have
            // published the release with nothing in the commit naming it.
            //
            // The victim is BY CONSTRUCTION another host, so the runner sees
            // nothing wrong and the affected party is not present to object.
            // Writing is now opt-in; `--dry-run` stays accepted so existing
            // callers keep working and keep meaning what they say.
            let mut ttl_hours: i64 = 24;
            let mut write = false;
            let mut dry_run_flag = false;
            let mut list_live = false;
            let mut now_epoch: Option<i64> = None;
            let mut host = resolve_writer_host();
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--ttl-hours" => {
                        i += 1;
                        ttl_hours = match args.get(i).and_then(|s| s.parse().ok()) {
                            Some(n) => n,
                            None => {
                                eprintln!("error: --ttl-hours needs an integer argument");
                                std::process::exit(2);
                            }
                        };
                    }
                    "--dry-run" => dry_run_flag = true,
                    "--write" | "--apply" => write = true,
                    "--list-live" => list_live = true,
                    "--now-epoch" => {
                        i += 1;
                        now_epoch = match args.get(i).and_then(|s| s.parse().ok()) {
                            Some(n) => Some(n),
                            None => {
                                eprintln!("error: --now-epoch needs unix seconds");
                                std::process::exit(2);
                            }
                        };
                    }
                    "--host" => {
                        i += 1;
                        match args.get(i) {
                            Some(h) => host = require_acceptable_host(h.clone()),
                            None => {
                                eprintln!("error: --host needs a value");
                                std::process::exit(2);
                            }
                        }
                    }
                    other => {
                        eprintln!("error: unknown expire-claims flag '{other}'");
                        std::process::exit(2);
                    }
                }
                i += 1;
            }
            if ttl_hours < 1 {
                eprintln!("error: --ttl-hours must be >= 1 (got {ttl_hours})");
                std::process::exit(2);
            }
            // Asking for both is not a preference to resolve, it is a caller
            // that does not know which it wants. Refuse rather than pick.
            if write && dry_run_flag {
                eprintln!(
                    "error: --write and --dry-run are contradictory; pass one (default is dry-run)"
                );
                std::process::exit(2);
            }
            let dry_run = !write;
            let now = now_epoch.unwrap_or_else(|| {
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_secs() as i64)
                    .unwrap_or(0)
            });
            let cutoff = answer::epoch_to_iso8601(now - ttl_hours * 3600);
            let now_iso = answer::epoch_to_iso8601(now);
            let (expired, unknown, held) = expire_claim_candidates(&ledger, &cutoff);
            let label = if dry_run {
                "expire-candidate"
            } else {
                "expired-claim"
            };
            for (order, pid, last) in &expired {
                emit(&format!("{label}\t{order}\t{pid}\t{last}"));
            }
            for (order, pid) in &unknown {
                emit(&format!("unknown-age\t{order}\t{pid}\tnever-expired"));
            }
            // 864-k8dp: a hold is REPORTED, never silent. A claim the reaper
            // declined to take is exactly as interesting as one it took.
            for (order, pid, reason) in &held {
                emit(&format!("held-claim\t{order}\t{pid}\t{reason}"));
            }
            // ORDER 833-fpe7. `--list-live` additionally names the claims the
            // reaper would KEEP: owner host + claim ts, for the
            // resumable-claim-dirt detector. Read-only regardless of
            // --dry-run — listing must never write.
            if list_live {
                let live = live_claims(&ledger, &cutoff);
                for (order, pid, claim_host, claim_ts, last) in &live {
                    emit(&format!(
                        "live-claim\t{order}\t{pid}\t{claim_host}\t{claim_ts}\t{last}"
                    ));
                }
                // ORDER 905-wjfj — THE COUNT AND THE ROWS HAD DIFFERENT SOURCES.
                //
                // `summary: in_progress=N` counts every in_progress packet.
                // The rows above come from `live_claims`, which yields a row
                // only for a packet carrying a `claimed for cycle` event. The
                // two never had to agree, and on 2026-08-26 they did not:
                // `in_progress=1` with zero rows, on yoga and on macuahuitl an
                // hour apart, against the same ledger.
                //
                // The missing row was not an edge case. `expire_claim_candidates`
                // ends in `match last_ts { ... Some(_) => {} ... }` — a packet
                // whose newest activity is INSIDE the TTL is not expired, not
                // unknown-age and not held, so it emits nothing; and if it also
                // carries no claim event it gets no live-claim row either. Fresh
                // and unclaimed is a silent fifth bucket, and 831-ezea has been
                // sitting in it with a gate step wired into ./build.sh --check.
                //
                // FAIL-CLOSED IS RIGHT FOR 833-fpe7 AND INVERTED HERE. live_claims
                // refuses to name an owner it cannot attribute, which is correct
                // for the resumable-dirt detector: do not resume work whose owner
                // is unknown. For sibling overlap the same silence is dangerous —
                // an in_progress packet with NO claimant is the one you cannot
                // send a heads-up to, so dropping it hides exactly the case that
                // needs a human. Hence a distinct row rather than a widened
                // live_claims: the two callers want opposite defaults, and the
                // row type says which situation the reader is in.
                let mut reported: std::collections::HashSet<&str> =
                    std::collections::HashSet::new();
                for (_, pid, _) in &expired {
                    reported.insert(pid);
                }
                for (_, pid) in &unknown {
                    reported.insert(pid);
                }
                for (_, pid, _) in &held {
                    reported.insert(pid);
                }
                for (_, pid, _, _, _) in &live {
                    reported.insert(pid);
                }
                let in_progress = query_packets(
                    &ledger,
                    Some("in_progress"),
                    None,
                    None,
                    None,
                    &[],
                    usize::MAX,
                );
                let mut unclaimed = 0usize;
                for p in &in_progress {
                    let Some(pid) = str_field(p, "packet_id") else {
                        continue;
                    };
                    if reported.contains(pid) {
                        continue;
                    }
                    let order = p
                        .get("order")
                        .map(|v| match v {
                            serde_yaml::Value::Number(n) => n.to_string(),
                            serde_yaml::Value::String(s) => s.clone(),
                            _ => "?".into(),
                        })
                        .unwrap_or_else(|| "?".into());
                    let mut last = String::from("-");
                    if let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) {
                        for ev in seq {
                            let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                                continue;
                            };
                            if ts.len() < 4 || !ts.as_bytes()[..4].iter().all(u8::is_ascii_digit) {
                                continue;
                            }
                            if last == "-" || ts > last.as_str() {
                                last = ts.to_string();
                            }
                        }
                    }
                    // Field positions match `live-claim` so one parser reads
                    // both; `-` where a claim would name a host and a time,
                    // because there is no host to warn and no lease to reason
                    // about. That absence is the actionable part of the row.
                    emit(&format!(
                        "unclaimed-in-progress\t{order}\t{pid}\t-\t-\t{last}"
                    ));
                    // ORDER 1065-4t7t: SAY WHICH KIND OF UNCLAIMED THIS IS.
                    // A row whose in_progress came from the BASE index has no
                    // claimant to name and never will: compaction folds the
                    // status entry into plan/index.yaml and the (host, ts) that
                    // set it is not carried forward, so this sweep will report
                    // it unclaimed forever. That is not a stranded claim and
                    // chasing it as one wastes the reader's time — the place to
                    // look is compaction, not the sweep. A row that simply has
                    // no lease yet reads identically without this line, which
                    // is exactly the confusion worth removing at the point of
                    // output rather than in a packet nobody re-reads.
                    if ledger.status_lease_of(pid).is_none() {
                        emit(
                            "  (no claimant recorded: its in_progress status is in the base index, \
                             where compaction did not carry the claiming host and ts forward — \
                             this row cannot become attributed, see 1065-4t7t)",
                        );
                    }
                    unclaimed += 1;
                }
                // ── ORDER 1079-qb8k: REPORT THE DISAGREEMENT, DO NOT RESOLVE IT ──
                //
                // A packet can carry a `claim` EVENT while its status never
                // moved, because those are two writes and hosts do one. The two
                // instruments then disagree in the worst direction: this sweep
                // sees no lease and the selector still offers the packet, so a
                // held packet is handed to a second host.
                //
                // NOT SILENTLY RESOLVED IN EITHER DIRECTION. Transitioning the
                // packet here would rewrite another host's authorship from this
                // one; treating the event as a lease would remove it from the
                // ready set on the strength of a write the fold does not read.
                // Both are the tool deciding what a host meant. It says what it
                // sees instead.
                //
                // AGED, AND THE AGE IS THE WHOLE POINT. Measured fleet-wide on
                // 2026-09-05: 43 packets carry a claim event, 24 of them are
                // currently `ready`, and of those only FOUR have a claim event
                // under 24h old — 15 are older than a week. Reporting all 24
                // would bury the four live ones under twenty released packets
                // and make the row worthless, which is the same shape as a
                // guard that flags the whole corpus.
                let mut claim_no_status = 0usize;
                for p in query_packets(&ledger, Some("ready"), None, None, None, &[], usize::MAX) {
                    let Some(pid) = str_field(p, "packet_id") else {
                        continue;
                    };
                    let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) else {
                        continue;
                    };
                    // ORDER 1082-k3wp: A CLAIM CAN BE ANSWERED BY SAYING SO, and the
                    // answer must be a TYPE rather than a sentence.
                    //
                    // yolanda claimed 823-u5zf, then deliberately did NOT set it
                    // in_progress because the remaining half needs an observed
                    // interactive launch on the operator's machine that no agent
                    // can perform — and a FALSE HOLD is the worse half of this
                    // defect: a missing transition makes every host see a free
                    // packet that is held, while a false hold makes every host
                    // skip a packet that is free. They were right, and this row
                    // told them they owed a transition anyway, every cycle.
                    //
                    // WHY A TYPED EVENT AND NOT THE PROSE. yolanda's release says
                    // "RELEASED, and deliberately NOT set to in_progress"; an
                    // earlier note says "I AM NOT CLAIMING IT". Both are
                    // unambiguous to a reader and neither is a signal. Matching
                    // either would be a string check on prose, which is the
                    // exact family this fleet spent 2026-09-05 filing — a guard
                    // matching a doc comment, a lane pinning a quoting style, a
                    // sweep keyed on "claimed for cycle". Event types are
                    // free-form strings today (no whitelist), so `--type release`
                    // is writable with no new machinery.
                    //
                    // Closure types answer it too: a packet that reached
                    // completed/verified/implemented is not owing a claim
                    // transition, whatever its status field says.
                    let answered = seq.iter().any(|ev| {
                        matches!(
                            ev.get("type").and_then(serde_yaml::Value::as_str),
                            Some("release" | "released" | "completed" | "verified" | "implemented")
                        )
                    });
                    if answered {
                        continue;
                    }
                    let mut newest: Option<(&str, &str)> = None; // (ts, host)
                    for ev in seq {
                        if ev.get("type").and_then(serde_yaml::Value::as_str) != Some("claim") {
                            continue;
                        }
                        let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                            continue;
                        };
                        if ts <= cutoff.as_str() {
                            continue;
                        }
                        let host = ev
                            .get("host")
                            .and_then(serde_yaml::Value::as_str)
                            .unwrap_or("-");
                        if newest.is_none_or(|(cur, _)| ts > cur) {
                            newest = Some((ts, host));
                        }
                    }
                    if let Some((ts, host)) = newest {
                        let order = p
                            .get("order")
                            .and_then(|v| match v {
                                serde_yaml::Value::String(s) => Some(s.clone()),
                                serde_yaml::Value::Number(n) => Some(n.to_string()),
                                _ => None,
                            })
                            .unwrap_or_else(|| "?".into());
                        emit(&format!(
                            "claim-without-status\t{order}\t{pid}\t{host}\t{ts}\t-"
                        ));
                        claim_no_status += 1;
                    }
                }
                if claim_no_status > 0 {
                    emit(&format!(
                        "  ({claim_no_status} packet(s) carry a recent claim EVENT but status \
                         `ready`: the claiming host owes either `set-field <id> status \
                         in_progress` or, if it decided NOT to hold the packet, \
                         `append-event <id> release \"<why>\"` — a typed release, because prose \
                         saying so is not a signal any reader can act on (1082-k3wp). Not \
                         transitioned here — that would rewrite their authorship (1079-qb8k))"
                    ));
                }

                // THE PARTITION, STATED SO IT CAN BE FALSIFIED. Every in_progress
                // packet lands in exactly one bucket, and this line lets a reader
                // — or a fixture — check that against the summary's count instead
                // of trusting it. `mismatch` is the loud form: a bucket added
                // later without a row type would otherwise re-open the same hole
                // silently, which is the whole defect repeating.
                let rows = expired.len() + unknown.len() + held.len() + live.len() + unclaimed;
                emit(&format!(
                    "rows: live={} unclaimed={} expired={} held={} unknown_age={} total={rows}",
                    live.len(),
                    unclaimed,
                    expired.len(),
                    held.len(),
                    unknown.len()
                ));
                if rows != in_progress.len() {
                    emit(&format!(
                        "attention:list-live-partition-mismatch: rows={rows} in_progress={} — an in_progress packet is in no bucket or in two; --list-live is under-reporting and the sibling-overlap step built on it is blind (905-wjfj)",
                        in_progress.len()
                    ));
                }
            }
            // ORDER 1067-24q6 criterion 2: THE OPT-IN NAMES ITSELF. A reader
            // who runs this and sees rows must be able to learn how to act on
            // them without leaving the terminal — and, more importantly, must
            // be told that nothing has happened yet. The old output's only
            // mention of its mode was `mode=write` in the summary, printed
            // AFTER the mutation.
            if dry_run && !expired.is_empty() {
                emit(&format!(
                    "  ({} claim(s) above WOULD be returned to ready; nothing has been written. \
                     Re-run with --write to apply.)",
                    expired.len()
                ));
            }
            if !dry_run && !expired.is_empty() {
                let compact = loop_status::iso_to_compact(&now_iso);
                let suffix = format!(
                    "{:08x}",
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.subsec_nanos())
                        .unwrap_or(0)
                );
                let dir = fragments::fragment_dir(&index);
                if let Err(e) = std::fs::create_dir_all(&dir) {
                    eprintln!("error: create {}: {e}", dir.display());
                    std::process::exit(1);
                }
                let path = dir.join(fragments::fragment_name(&compact, &suffix, &host));
                let mut body = String::new();
                body.push_str("# Ledger fragment — append-only, IMMUTABLE once written.\n");
                body.push_str("# Written by: tillandsias-plan expire-claims (order 672-bz7u).\n");
                body.push_str("status:\n");
                for (_, pid, _) in &expired {
                    body.push_str(&format!("  - packet_id: {pid}\n"));
                    body.push_str("    field: status\n");
                    body.push_str("    value: ready\n");
                    body.push_str(&format!("    ts: \"{now_iso}\"\n"));
                    body.push_str(&format!("    host: {host}\n"));
                }
                body.push_str("\nevents:\n");
                for (_, pid, last) in &expired {
                    body.push_str(&format!("  - packet_id: {pid}\n"));
                    body.push_str("    event:\n");
                    body.push_str("      type: progress\n");
                    body.push_str(&format!("      ts: \"{now_iso}\"\n"));
                    body.push_str(&format!("      host: {host}\n"));
                    body.push_str(&format!(
                        "      summary: >\n        Claim expired by tillandsias-plan expire-claims: in_progress \
                         with no recorded activity since {last} (TTL {ttl_hours}h). Returned \
                         to ready automatically per 641-e2qa criterion 2.\n"
                    ));
                }
                if let Err(e) = std::fs::write(&path, body) {
                    eprintln!("error: write {}: {e}", path.display());
                    std::process::exit(1);
                }
                emit(&format!("fragment: {}", path.display()));
            }
            let total = query_packets(
                &ledger,
                Some("in_progress"),
                None,
                None,
                None,
                &[],
                usize::MAX,
            )
            .len();
            emit(&format!(
                "summary: in_progress={total} expired={} held={} unknown_age={} ttl_hours={ttl_hours} mode={}",
                expired.len(),
                held.len(),
                unknown.len(),
                if dry_run { "dry-run" } else { "write" }
            ));
        }
        other => unknown_subcommand(other),
    }
    log_cli_usage(&subcommand, "answered", start_time.elapsed().as_millis());
}

/// ORDER 672-bz7u. The candidate selection for `expire-claims`, split out so
/// the policy is unit-testable without a filesystem: given the folded ledger
/// and a cutoff timestamp, partition every `in_progress` packet into
/// (expired, unknown_age). A packet expires when its NEWEST recorded event
/// timestamp — any event type; `filed` counts, because a claim filed
/// in_progress with nothing after it is exactly the stranded signature — is
/// lexicographically older than the cutoff. Lexicographic comparison is sound
/// because every ledger timestamp is `YYYY-MM-DDTHH:MM:SSZ` (UTC, fixed
/// width); a timestamp that does not start with four digits is treated as
/// unparseable. A packet with NO parseable timestamp is never expired: age
/// unknown is not age infinite, and guessing marks live work abandoned —
/// the most expensive version of the 641-e2qa bug.
///
/// Expired rows are `(order, packet_id, last_activity_ts)`; unknown-age rows
/// are `(order, packet_id)`.
type ExpiredClaim<'a> = (String, &'a str, String);
type UnknownAgeClaim<'a> = (String, &'a str);
type HeldClaim<'a> = (String, &'a str, String);

/// ORDER 833-fpe7. The live complement of [`expire_claim_candidates`], for the
/// resumable-claim-dirt detector: every `in_progress` packet that the reaper
/// would NOT expire (newest event activity at or after the cutoff) AND whose
/// claim itself is younger than the TTL, with the claiming host and claim ts.
///
/// OWNERSHIP COMES FROM THE STATUS CHANNEL, NOT FROM EVENT PROSE (1065-4t7t).
///
/// This used to recognise a live claim ONLY by finding an event whose summary
/// began "claimed for cycle". That is a sentence, so a lease recorded any other
/// way was invisible and the packet read as claimable while a host was working
/// it. Four instances on 2026-09-05: a claim written "claimed <ts> by", a
/// reopen through `set-field` whose reason carried no such sentence, two proxy
/// claims that had to be phrased exactly to be seen, and order 317 called
/// unclaimed-in-progress while another host was mid-run on it. That is
/// 814-iyu7's duplication arriving through the INSTRUMENT rather than the
/// selector.
///
/// THE LEASE WAS ALREADY THERE. Every `set-field <id> status in_progress`
/// writes a status entry carrying `ts` and `host`, and the fold already records
/// which entry won (`FoldProvenance::lww_wins` -> `Ledger::status_lease_of`).
/// The authoritative claimant and claim time were present the whole time; only
/// this function was reading the wrong channel.
///
/// The event-text path REMAINS as a fallback, widened to accept what the claim
/// command actually writes rather than one sentence. It is a fallback and not
/// the primary because prose is the thing that failed.
///
/// Any host may append a note to a claimed row (freshness audits do), so "host
/// of the newest event" would be last-toucher attribution — the wrong host. A
/// row with no lease and no claim event yields no live-claim row: an owner the
/// ledger cannot name is not this host (fail closed).
///
/// Rows are `(order, packet_id, claim_host, claim_ts, last_activity_ts)`.
type LiveClaim<'a> = (String, &'a str, String, String, String);

fn live_claims<'a>(ledger: &'a Ledger, cutoff_iso: &str) -> Vec<LiveClaim<'a>> {
    let mut live: Vec<LiveClaim<'a>> = Vec::new();
    for p in query_packets(
        ledger,
        Some("in_progress"),
        None,
        None,
        None,
        &[],
        usize::MAX,
    ) {
        let Some(pid) = str_field(p, "packet_id") else {
            continue;
        };
        let order = p
            .get("order")
            .map(|v| match v {
                serde_yaml::Value::Number(n) => n.to_string(),
                serde_yaml::Value::String(s) => s.clone(),
                _ => "?".into(),
            })
            .unwrap_or_else(|| "?".into());
        let mut last_ts: Option<&str> = None;
        let mut claim: Option<(&str, &str)> = None; // (host, ts), newest claim event
        if let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) {
            for ev in seq {
                let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                    continue;
                };
                if ts.len() < 4 || !ts.as_bytes()[..4].iter().all(u8::is_ascii_digit) {
                    continue;
                }
                if last_ts.is_none_or(|cur| ts > cur) {
                    last_ts = Some(ts);
                }
                let is_claim = ev
                    .get("summary")
                    .and_then(serde_yaml::Value::as_str)
                    .is_some_and(|s| {
                        // WIDENED (1065-4t7t): "claimed for cycle", "claimed
                        // <ts> by" and "claim(<id>)" all say the same thing to
                        // a reader and said nothing to the old prefix test.
                        let t = s.trim_start();
                        t.starts_with("claimed") || t.starts_with("claim(")
                    });
                if is_claim {
                    let host = ev
                        .get("host")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    if !host.is_empty() && claim.is_none_or(|(_, cur)| ts > cur) {
                        claim = Some((host, ts));
                    }
                }
            }
        }
        // THE STATUS CHANNEL FIRST. Its (host, ts) is the entry that actually
        // set in_progress, which is what a lease is.
        let lease = ledger
            .status_lease_of(pid)
            .filter(|(h, t)| !h.is_empty() && !t.is_empty());
        let (claim_host, claim_ts) = match (lease, claim) {
            (Some((h, t)), _) => (h, t),
            (None, Some((h, t))) => (h, t),
            (None, None) => continue,
        };
        // `last_ts` still comes from events: it answers "has anything happened
        // here recently", which the status entry cannot. A row whose only
        // record is the claim itself takes the claim ts as its last activity
        // rather than being dropped for having no events.
        let last = match last_ts {
            Some(l) if l > claim_ts => l,
            _ => claim_ts,
        };
        // Both halves of "young enough": the reaper would not expire the row,
        // and the claim itself is inside the TTL. A stale claim kept alive by
        // later notes is not a resume anchor.
        if last >= cutoff_iso && claim_ts >= cutoff_iso {
            live.push((
                order,
                pid,
                claim_host.to_string(),
                claim_ts.to_string(),
                last.to_string(),
            ));
        }
    }
    live
}

fn expire_claim_candidates<'a>(
    ledger: &'a Ledger,
    cutoff_iso: &str,
) -> (
    Vec<ExpiredClaim<'a>>,
    Vec<UnknownAgeClaim<'a>>,
    Vec<HeldClaim<'a>>,
) {
    let mut expired: Vec<(String, &str, String)> = Vec::new();
    let mut unknown: Vec<(String, &str)> = Vec::new();
    let mut held: Vec<(String, &str, String)> = Vec::new();
    for p in query_packets(
        ledger,
        Some("in_progress"),
        None,
        None,
        None,
        &[],
        usize::MAX,
    ) {
        let Some(pid) = str_field(p, "packet_id") else {
            continue;
        };
        let order = p
            .get("order")
            .map(|v| match v {
                serde_yaml::Value::Number(n) => n.to_string(),
                serde_yaml::Value::String(s) => s.clone(),
                _ => "?".into(),
            })
            .unwrap_or_else(|| "?".into());
        // ORDER 864-m2vc — THE TTL MUST MEASURE THE CLAIMANT, NOT THE ROOM.
        //
        // 641-e2qa criterion 2 is "a claim that PRODUCES no event within its
        // cycle" — produced by the claimant. This scanned every event on the
        // packet regardless of author, so ANY host's note refreshed ANY host's
        // lease and the reaper was defeated for any actively-discussed row.
        //
        // Measured 2026-08-24: a coordinator note written by linux_mutable,
        // whose entire content was a statement that it was NOT working on the
        // row, extended yoga's claim on 642-fedr by twenty-one hours.
        //
        // The claimant is identified the way live_claims already does it — the
        // newest event whose summary opens "claimed for cycle". When that
        // cannot be determined the OLD any-host rule still applies, because
        // silently making the reaper more aggressive on rows whose claim
        // provenance is unreadable would expire work for a reason nobody could
        // see. The verdict says which rule it used instead of leaving the
        // reader to guess.
        let mut claim_host: Option<&str> = None;
        let mut claim_ts: Option<&str> = None;
        if let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) {
            for ev in seq {
                let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                    continue;
                };
                let is_claim = ev
                    .get("summary")
                    .and_then(serde_yaml::Value::as_str)
                    .is_some_and(|s| {
                        // WIDENED (1065-4t7t): "claimed for cycle", "claimed
                        // <ts> by" and "claim(<id>)" all say the same thing to
                        // a reader and said nothing to the old prefix test.
                        let t = s.trim_start();
                        t.starts_with("claimed") || t.starts_with("claim(")
                    });
                if !is_claim {
                    continue;
                }
                let host = ev
                    .get("host")
                    .and_then(serde_yaml::Value::as_str)
                    .unwrap_or("");
                if !host.is_empty() && claim_ts.is_none_or(|cur| ts > cur) {
                    claim_host = Some(host);
                    claim_ts = Some(ts);
                }
            }
        }

        // ORDER 1198-7q95 — THE STATUS CHANNEL FIRST, HERE TOO.
        //
        // 1065-4t7t corrected the sibling `live_claims` for exactly this and
        // left THIS function on the event channel, so the two halves of one
        // instrument disagreed about who holds a claim. The event scan above
        // finds the newest event whose summary READS like a claim, which is
        // prose; the status entry that actually set `in_progress` is a fact,
        // and the fold already records which entry won.
        //
        // MEASURED on the live ledger 2026-09-15: 888-miiy carried a status
        // write of 2026-09-15T07:36:36Z (yoga's claim, 35 minutes old) and an
        // unrelated `progress` event from 2026-09-01 by another host. This
        // function reported "2026-09-01T23:04:53Z claimant:lenovinha", the
        // coordinator acted on it and asked the wrong host to release work it
        // had never held, and `--write` would have returned a live claim to
        // ready — 1140-d6ni's duplication produced by the instrument built to
        // prevent it.
        //
        // The event path stays as the fallback for a status that came from the
        // base index, which carries no claimant; prose is the thing that
        // failed, so it is not the primary.
        let lease = ledger
            .status_lease_of(pid)
            .filter(|(h, t)| !h.is_empty() && !t.is_empty());
        if let Some((h, t)) = lease {
            claim_host = Some(h);
            claim_ts = Some(t);
        }

        let mut last_ts: Option<String> = None;
        if let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) {
            for ev in seq {
                let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                    continue;
                };
                if ts.len() < 4 || !ts.as_bytes()[..4].iter().all(u8::is_ascii_digit) {
                    continue;
                }
                // Attributable claim -> only the claimant's own events count.
                if let Some(owner) = claim_host {
                    let evh = ev
                        .get("host")
                        .and_then(serde_yaml::Value::as_str)
                        .unwrap_or("");
                    if evh != owner {
                        continue;
                    }
                }
                if last_ts.as_deref().is_none_or(|cur| ts > cur) {
                    last_ts = Some(ts.to_string());
                }
            }
        }

        // ORDER 1198-7q95 — SETTING A CLAIM *IS* ACTIVITY, so the claim's own
        // timestamp is a floor under the row's last activity, exactly as
        // `live_claims` treats it ("a row whose only record is the claim
        // itself takes the claim ts as its last activity").
        //
        // Without this floor the lease fix above would be half a fix: the
        // event loop keeps only the CLAIMANT's own events, and a claimant
        // recorded as a platform (`linux`, the deliberate default of
        // 772-4se9) matches no event written by a workstation, so a freshly
        // claimed row would fall through with last_ts = None and be reported
        // as unknown-age rather than young. A claim made a minute ago is not
        // a row of unknown age.
        if let Some(ct) = claim_ts
            && last_ts.as_deref().is_none_or(|cur| ct > cur)
        {
            last_ts = Some(ct.to_string());
        }

        // ORDER 864-k8dp — A REAP HOLD THE REAPER CAN ACTUALLY SEE.
        //
        // The reaper decides on ONE fact: time since the last event. It cannot
        // tell a stalled claim from a claim whose work is FINISHED and merely
        // unlanded, and returning the second to the pool does not free work, it
        // duplicates it — 833-fpe7's "expire-claims launders finished work into
        // lost work".
        //
        // That is live right now. yoga implemented 642-fedr and 776-cm74 in
        // full, was interrupted before committing, and is wedged behind a
        // dirty-start refusal it cannot clear itself. The only thing standing
        // between four hours of finished work and a duplicate implementation
        // was the phrase DO NOT RE-IMPLEMENT written in an event SUMMARY — free
        // text this function never reads.
        //
        // `reap_hold` is that declaration in a form the reaper can honour: the
        // newest event carrying it wins, `false` releases, and the reason is
        // mandatory because a hold with no reason is an indefinite block
        // wearing a temporary label (the 863-7mhg rule, applied here).
        let mut hold: Option<(String, String)> = None; // (ts, reason)
        if let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) {
            for ev in seq {
                let Some(raw) = ev.get("reap_hold") else {
                    continue;
                };
                let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                    continue;
                };
                if hold.as_ref().is_some_and(|(cur, _)| ts <= cur.as_str()) {
                    continue;
                }
                match raw {
                    // `reap_hold: false` is an explicit RELEASE, not a missing
                    // field — it must be able to override an earlier hold, or a
                    // hold could never be lifted without rewriting history in an
                    // append-only ledger.
                    serde_yaml::Value::Bool(false) => hold = Some((ts.to_string(), String::new())),
                    serde_yaml::Value::String(reason) if !reason.trim().is_empty() => {
                        hold = Some((ts.to_string(), reason.trim().to_string()))
                    }
                    _ => {}
                }
            }
        }
        if let Some((_, reason)) = &hold
            && !reason.is_empty()
        {
            held.push((order, pid, reason.clone()));
            continue;
        }

        match last_ts {
            Some(ts) if ts.as_str() < cutoff_iso => {
                // Name the rule in the verdict. "Nothing happened here" and
                // "the CLAIMANT did nothing here, whatever else was said" are
                // different facts, and reaping on the second is the whole point
                // of 864-m2vc — so a reader must be able to tell which one this
                // row was reaped on.
                let attributed = match claim_host {
                    Some(h) => format!("{ts}\tclaimant:{h}"),
                    None => format!("{ts}\tclaimant:unattributed(any-host-rule)"),
                };
                expired.push((order, pid, attributed));
            }
            Some(_) => {}
            None => unknown.push((order, pid)),
        }
    }
    (expired, unknown, held)
}

/// ORDER 746-htj9. Render a YAML scalar the way the shell callers expect.
/// Strings pass through unquoted; everything else takes its YAML spelling.
fn scalar_to_string(v: &serde_yaml::Value) -> String {
    match v {
        serde_yaml::Value::String(s) => s.clone(),
        serde_yaml::Value::Bool(b) => b.to_string(),
        serde_yaml::Value::Number(n) => n.to_string(),
        serde_yaml::Value::Null => String::new(),
        other => serde_yaml::to_string(other)
            .unwrap_or_default()
            .trim()
            .to_string(),
    }
}

/// ORDER 971-7muc. Refuse prose that carries the RESIDUE of shell expansion.
///
/// ── WHAT THIS CAN AND CANNOT CATCH, stated plainly because the limit is the
/// whole reason `--summary-file` exists ────────────────────────────────────────
///
/// By the time this program runs, the shell has finished. A BALANCED command
/// substitution leaves no trace whatsoever:
///
///     "the `accel_mem_budget_gb` field"   ->   argv receives:  "the  field"
///
/// Both backticks and the word between them are gone before `main` is entered.
/// No amount of inspection here can recover or even detect that. That is exactly
/// how two hosts lost the subject of a sentence on one evening (964-r98h and
/// 970-7fqk) while `validate-yaml`, `plan check`, the fragment-keys guard and
/// `./build.sh --check` all passed the result: valid YAML, plausible prose.
///
/// So this is a residue detector, not a guarantee, and it must not be mistaken
/// for one. What it CAN see:
///
///   - an UNBALANCED backtick — an odd count means one of a pair was consumed,
///     which is positive evidence that an expansion already happened;
///   - a literal `$(` — either an unexpanded substitution the author did not
///     intend to store, or the visible half of one the shell partly ate.
///
/// Prose with BALANCED backticks passes, because that is what correct
/// single-quoting delivers and refusing it would break every honest caller.
///
/// The real remedy is structural and lives one layer up: take the prose from a
/// file so the shell never sees it. This check exists so the hazardous path
/// fails loudly where it can, rather than staying silently available to whoever
/// is in a hurry — which, per the packet, is precisely when this happens.
fn reject_shell_mangled_prose(text: &str) {
    let backticks = text.chars().filter(|c| *c == '`').count();
    let unbalanced = backticks % 2 == 1;
    let has_subst = text.contains("$(");
    if !unbalanced && !has_subst {
        return;
    }
    let mut reasons: Vec<&str> = Vec::new();
    if unbalanced {
        reasons
            .push("an unbalanced backtick (odd count — one of a pair was consumed by the shell)");
    }
    if has_subst {
        reasons.push("a literal `$(` (an unexpanded or partly-expanded command substitution)");
    }
    eprintln!(
        "error: refusing to store prose passed through argv that carries {} \
         — the shell has already rewritten this text and the damage is not \
         recoverable here (971-7muc).\n\
         \n\
         Pass the prose through a file instead, so no shell ever sees it:\n\
         \n    tillandsias-plan append-event <ref> <type> --summary-file NOTE.md ...\n\
         \n  or from stdin:\n\
         \n    tillandsias-plan append-event <ref> <type> --summary-file - ... <<'EOF'\n\
         \n  Note the QUOTED heredoc delimiter ('EOF', not EOF): an unquoted one \
         expands backticks in the body and reproduces the very defect this refuses.",
        reasons.join(" and ")
    );
    std::process::exit(2);
}

/// ORDER 971-7muc. Render prose as a LITERAL block scalar, preserving newlines.
///
/// `append-event` previously wrote `summary: >` after `summary.replace('\n', " ")`
/// — a folded scalar fed text whose line breaks had already been destroyed, so
/// the two mechanisms agreed on discarding paragraph structure. A multi-paragraph
/// event summary came back as one run-on line.
///
/// This is the SAME failure signature as the argv mangling this order was filed
/// for, and it survived for the same reason: the result is valid YAML carrying
/// plausible prose, so validate-yaml, `plan check`, the fragment-keys guard and
/// `./build.sh --check` all pass it. Only a byte-identity assertion sees it, and
/// nothing asserted byte identity until now.
///
/// `|` keeps the trailing newline, `|-` strips it, so an input either way
/// round-trips exactly. Empty input degrades to `""` rather than emitting a
/// dangling `summary: |` with no body, which the fold rejects.
fn prose_block_scalar(s: &str, indent: usize) -> String {
    if s.is_empty() {
        return " \"\"\n".to_string();
    }
    let (chomp, body) = if s.ends_with('\n') {
        ("|", s.strip_suffix('\n').unwrap_or(s))
    } else {
        ("|-", s)
    };
    let pad = " ".repeat(indent);
    let mut out = format!("{chomp}\n");
    for l in body.split('\n') {
        if l.is_empty() {
            out.push('\n');
        } else {
            out.push_str(&pad);
            out.push_str(l);
            out.push('\n');
        }
    }
    out
}

/// ORDER 971-7muc. Read prose from a file, or from stdin when the path is `-`.
///
/// The point is not convenience. Prose that reaches this program through argv
/// has already been rewritten by the shell, and the rewrite is not recoverable
/// here — see [`reject_shell_mangled_prose`]. Reading the bytes ourselves is the
/// only way to guarantee that what the author wrote is what the ledger stores.
fn read_prose_source(path: &str) -> std::io::Result<String> {
    if path == "-" {
        let mut buf = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut buf)?;
        Ok(buf)
    } else {
        std::fs::read_to_string(path)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn next_order_reads_prefixes_from_trunk_fragment_names() {
        // 2152-u7s4: the names trunk carried when yoga was handed 2149 again.
        let names = [
            "plan/index.d/20261121t033905z-2149-3zy5-demucs-spec-trace-yoga.yaml",
            "plan/index.d/20261120t200452z-2118-tnut-declared-inputs-gate-roster-lenovinha.yaml",
            "plan/index.d/20261119t232820z-39e5e025-calmecacpilli.yaml",
            // An event fragment whose hash is all digits, from a 4-letter host.
            "plan/index.d/20260928t130215z-33163463-yoga-silverblue.yaml",
            "plan/index.d/README.md",
            "plan/index.d/99999999-not-a-fragment.yaml",
        ];
        assert_eq!(super::highest_prefix_in_fragment_names(names), Some(2149));
        assert_eq!(
            super::highest_prefix_in_fragment_names(["plan/index.d/README.md"]),
            None
        );
    }

    use super::role_satisfies;

    /// ORDER 1745-ntuq. A binary under checkout A's target, run from worktree B,
    /// must measure B's surface. Before the fix the root came from the exe walk
    /// alone, so it answered A — the shared-target red on every gate in B.
    #[test]
    fn surface_root_is_the_gating_checkout_not_the_one_above_the_binary() {
        let manifest = "crates/tillandsias-plan/validator-surface.manifest";
        let mk = |d: &std::path::Path| {
            std::fs::create_dir_all(d.join(".git")).unwrap();
            std::fs::create_dir_all(d.join("crates/tillandsias-plan")).unwrap();
            std::fs::write(d.join(manifest), "file x\n").unwrap();
        };
        let t = tempfile::tempdir().unwrap();
        let a = t.path().join("main");
        let b = t.path().join("main/target/work/wt-b");
        mk(&a);
        mk(&b);
        let exe_walk = || Some(a.clone());

        // from inside B (any depth): B, not A
        let deep = b.join("crates/tillandsias-plan");
        assert_eq!(
            super::surface_root_from(None, Some(deep), exe_walk),
            Some(b.clone())
        );
        // an explicit root wins over the cwd
        assert_eq!(
            super::surface_root_from(Some(a.clone()), Some(b.clone()), || None),
            Some(a.clone())
        );
        // an explicit root that is not a checkout is ignored
        assert_eq!(
            super::surface_root_from(Some(t.path().join("nope")), Some(b.clone()), || None),
            Some(b.clone())
        );
        // outside any checkout: the exe walk, as before
        let outside = tempfile::tempdir().unwrap();
        assert_eq!(
            super::surface_root_from(None, Some(outside.path().to_path_buf()), || Some(a.clone())),
            Some(a.clone())
        );
    }

    /// ORDER 1115-yvrq. THE DEFECT, as a test: an immutable host must not be
    /// offered work that requires a mutable one. Before the fix the matcher
    /// asked whether the requirement CONTAINED the host role, so "linux" was a
    /// substring of "linux-mutable" and yoga — Fedora Silverblue, read-only
    /// /usr — was offered 1025-a896.
    #[test]
    fn role_a_specific_host_does_not_satisfy_a_sibling_requirement() {
        assert!(!role_satisfies("linux-mutable", "linux-immutable"));
        assert!(!role_satisfies("linux-mutable", "linux"));
        assert!(!role_satisfies("linux-immutable", "linux-mutable"));
    }

    /// The specific satisfies the general. This is the arm that makes the fix
    /// a correction rather than a narrowing: a host declaring its precise role
    /// must still be offered every packet asking only for the platform —
    /// measured, an immutable host goes from 172 rows to 301, not down to 172.
    #[test]
    fn role_a_specific_host_satisfies_a_general_requirement() {
        assert!(role_satisfies("linux", "linux-immutable"));
        assert!(role_satisfies("linux", "linux-mutable"));
        assert!(role_satisfies("linux", "linux"));
        assert!(role_satisfies("macos", "macos"));
    }

    /// `any` is claimable by everyone, and remains a WHOLE-field test: a
    /// pickup_role of "company-lane" contains "any" and is emphatically not
    /// claimable by all (the precedent this fix preserves).
    #[test]
    fn role_any_is_universal_but_only_as_a_whole_field() {
        assert!(role_satisfies("any", "linux-immutable"));
        assert!(role_satisfies("any", "windows"));
        assert!(!role_satisfies("company-lane", "linux"));
    }

    /// The fleet spells one role three ways — packets hyphenate,
    /// host-capability-probe.lua underscores, the skill passes a bare platform.
    /// Agreement must be deliberate rather than a coincidence of substring
    /// matching.
    #[test]
    fn role_separators_are_normalised() {
        assert!(role_satisfies("linux", "linux_immutable"));
        assert!(role_satisfies("linux_immutable", "linux-immutable"));
        assert!(!role_satisfies("linux_mutable", "linux-immutable"));
    }

    /// A TOKEN boundary, not a bare prefix. Without this, `linux` would
    /// satisfy a requirement of `linuxfoo` and any future role sharing a
    /// prefix would silently collide — the same shape as the `any` substring
    /// bug this function inherited its caution from.
    #[test]
    fn role_matching_stops_at_a_token_boundary() {
        assert!(!role_satisfies("linuxfoo", "linux"));
        assert!(!role_satisfies("linux", "linuxfoo"));
        assert!(role_satisfies("linux", "linux-foo"));
    }

    use super::*;
    use answer::{Citation, CitationKind, Confidence, Envelope, Freshness};
    use std::collections::BTreeMap;

    /// 772-4se9. append-event hardcoded host="linux", writing a wrong FACT
    /// into durable events from every non-linux build. The default is now the
    /// compiled platform, so this test — compiled and run on every host that
    /// gates a push — proves no build can fabricate another platform's name.
    #[test]
    fn writer_host_default_is_the_compiled_platform_never_a_fabricated_linux() {
        let host = writer_host_from(None);
        assert_eq!(
            host,
            std::env::consts::OS,
            "absent --host and TILLANDSIAS_HOST_KIND must yield the compiled platform"
        );
        assert_ne!(
            host, "unknown",
            "the platform is a known fact, not an absence"
        );
        #[cfg(not(target_os = "linux"))]
        assert_ne!(
            host, "linux",
            "a non-linux build must never stamp host=linux by default (the 772-4se9 defect)"
        );
        // TILLANDSIAS_HOST_KIND still wins when set (forge), and an EMPTY
        // kind is absence, not an identity.
        assert_eq!(writer_host_from(Some("forge".into())), "forge");
        assert_eq!(writer_host_from(Some(String::new())), std::env::consts::OS);
    }

    /// 772-4se9. agent_id="unknown" is the hand-composed improvisation
    /// 756-hn3a removed: absent identity refuses instead of writing.
    #[test]
    fn writer_agent_refuses_absence_and_the_literal_unknown() {
        assert_eq!(
            writer_agent_from(
                Some("linux-macuahuitl-opus5-20260825t013400z".into()),
                Some("linux-macuahuitl-codex-20260825t013401z".into())
            )
            .unwrap(),
            "linux-macuahuitl-opus5-20260825t013400z",
            "an explicit --agent wins over the environment"
        );
        assert_eq!(
            writer_agent_from(None, Some("windows-yolanda-fable5-20260816t124617z".into()))
                .unwrap(),
            "windows-yolanda-fable5-20260816t124617z",
            "TILLANDSIAS_AGENT_ID is the launch-provided fallback"
        );
        assert!(
            writer_agent_from(None, None).is_err(),
            "no --agent and no TILLANDSIAS_AGENT_ID must refuse, never write 'unknown'"
        );
        assert!(
            writer_agent_from(Some("unknown".into()), None).is_err(),
            "the literal 'unknown' is not an identity from the flag"
        );
        assert!(
            writer_agent_from(None, Some("unknown".into())).is_err(),
            "the literal 'unknown' is not an identity from the environment"
        );
        assert!(
            writer_agent_from(Some("   ".into()), Some(String::new())).is_err(),
            "whitespace and empty values are absence"
        );
    }

    /// ORDER 874-idnt. The 2026-08-24 retrospective found every hand-written
    /// agent_id of 48 hours violating the 756-hn3a grammar — the contract had
    /// one canonical source (scripts/agent-identity.sh) and zero enforcement.
    /// The ledger writer is the choke point where identity becomes durable
    /// data, so the grammar is enforced HERE.
    #[test]
    fn writer_agent_refuses_noncanonical_ids_874_idnt() {
        // Everything agent-identity.sh can emit passes.
        for id in [
            "linux-macuahuitl-opus5-20260825t013400z",
            "forge-forge-tillandsias-codex-20260815t162555z",
            "windows-yolanda-fable5-20260816t124617z",
        ] {
            assert!(
                writer_agent_from(Some(id.into()), None).is_ok(),
                "canonical id {id:?} must be accepted"
            );
        }
        // The catalogued improvisations refuse, each for its own defect.
        for (id, defect) in [
            (
                "linux-macuahuitl-opus5-20260825T013400Z",
                "uppercase T/Z timestamp — the retrospective's dominant shape",
            ),
            ("flag-id", "too few components, no timestamp"),
            (
                "Laptopirria",
                "a git-author display name is not an agent id",
            ),
            ("linux-macuahuitl-opus5", "no timestamp component at all"),
            (
                "linux--macuahuitl-opus5-20260825t013400z",
                "empty component — sanitize collapses runs, so this was never emitted",
            ),
            (
                "linux-macuahuitl-opus5-2026-08-25t013400z",
                "a dashed date is not the compact timestamp shape",
            ),
        ] {
            let err = writer_agent_from(Some(id.into()), None)
                .expect_err(&format!("{id:?} must refuse: {defect}"));
            assert!(
                err.contains("agent-identity.sh"),
                "the refusal must name the canonical source as the remedy; got: {err}"
            );
        }
        // The flag does NOT shadow a valid environment id with garbage accepted:
        // a malformed flag refuses outright rather than falling through, because
        // an explicit flag is stated intent (same rule as --host).
        assert!(
            writer_agent_from(
                Some("BAD-ID".into()),
                Some("linux-macuahuitl-opus5-20260825t013400z".into())
            )
            .is_err(),
            "a malformed explicit --agent refuses; it does not silently fall back"
        );
    }

    /// ORDER 1351-y98c. A REMEDY THAT NAMES A TOOL WITHOUT ITS INVOCATION SENDS
    /// THE READER TO A SECOND REFUSAL.
    ///
    /// This arm said "Derive the id from scripts/agent-identity.sh". Run exactly
    /// as written that script answers `refused:agent-identity:empty-backend`,
    /// because its interface is `id <backend>` and a bare call refuses BY
    /// DESIGN. The reader is then refused twice with nowhere to go, while the
    /// sibling arm forty lines up in this same file already teaches the
    /// invocation.
    ///
    /// ASSERTS THE MESSAGE AND NOTHING ELSE. agent-identity.sh's own grammar —
    /// that a bare invocation refuses, and with what exit status — is pinned by
    /// litmus:agent-identity-canonical-source-shape. Re-asserting it here would
    /// give one contract two homes, which is the defect this fleet keeps paying
    /// for elsewhere. The only claim made here is about the text a caller reads.
    #[test]
    fn the_missing_agent_refusal_names_the_subcommand_not_just_the_file() {
        let err = writer_agent_from(None, None)
            .expect_err("no --agent and no env id must refuse rather than record 'unknown'");

        assert!(
            err.contains("agent-identity.sh id <backend>"),
            "the remedy must name the INVOCATION that produces an id; naming the file alone \
             sends the reader to a bare call, which refuses by grammar. Got: {err}"
        );
        assert!(
            err.contains("756-hn3a"),
            "the remedy keeps its order reference so the reader can find the contract: {err}"
        );
    }

    /// ORDER 874-idnt. The `host:` field mixed three vocabularies (node names,
    /// kind labels, git-author display names) and 864-m2vc's attribution
    /// compares them by exact equality. The alphabet check refuses the class
    /// that can never be right while accepting both surviving vocabularies.
    #[test]
    fn host_label_alphabet_874_idnt() {
        for host in [
            "macuahuitl",
            "yoga",
            "linux_mutable",
            "forge",
            "fixturehost",
        ] {
            assert!(
                host_label_is_acceptable(host),
                "{host:?} is a legitimate ledger host label"
            );
        }
        for host in ["Laptopirria", "Tlatoāni", "linux mutable", "", "MACUAHUITL"] {
            assert!(
                !host_label_is_acceptable(host),
                "{host:?} must be refused as a host label"
            );
        }
        // A malformed TILLANDSIAS_HOST_KIND self-corrects to the platform
        // constant instead of becoming durable data (env is ambient, not
        // stated intent — unlike --host, which refuses via
        // require_acceptable_host).
        assert_eq!(
            writer_host_from(Some("Laptopirria".into())),
            std::env::consts::OS,
            "a display-name TILLANDSIAS_HOST_KIND must not reach the ledger"
        );
    }

    /// 696-6byc. A non-terminal ladder rung written with `--evidence` must NOT
    /// emit a terminal event: doing so makes the fragment claim completion in
    /// the event stream while its status channel says otherwise, which
    /// check-fragment-status-loss.lua refuses — after the write, after a commit.
    #[test]
    fn evidence_event_type_follows_the_status_being_written() {
        let (ty, prefix) = evidence_event_shape("implemented");
        assert_eq!(
            ty, "progress",
            "the non-terminal `implemented` rung must not emit a terminal event"
        );
        assert!(
            prefix.contains("not terminal"),
            "the summary must not read as a completion claim; got: {prefix}"
        );
    }

    /// NEGATIVE CONTROL (bar-raise 634-39ik). A fix that simply stopped emitting
    /// `completed` for everything would satisfy the test above while destroying
    /// the signal that real closures depend on. Every genuinely terminal status
    /// must still produce a terminal event.
    #[test]
    fn terminal_statuses_still_emit_a_completion_event() {
        for status in ["completed", "verified", "done", "obsoleted"] {
            let (ty, prefix) = evidence_event_shape(status);
            assert_eq!(
                ty, "completed",
                "terminal status {status:?} must still emit a completion event — \
                 otherwise closures stop being recorded at all"
            );
            assert!(
                !prefix.contains("not terminal"),
                "terminal status {status:?} must not be labelled non-terminal"
            );
        }
    }

    /// ORDER 569. The manifest is read by THREE parties — this binary, the forge
    /// wrapper, and lib-common.sh — and two of them are shell. A token carrying a
    /// space, a comma, or an uppercase letter would parse differently on each
    /// side, so the shape is pinned here rather than discovered in a forge.
    ///
    /// Sorted + unique is not cosmetic either: the shell side compares the two
    /// capability sets as sorted token lists, and a duplicate would make a set
    /// difference report a phantom missing capability.
    /// ORDER 672-bz7u. The expiry policy's three-way partition, pinned:
    /// stale-in_progress expires, fresh-in_progress is untouched, and a
    /// packet with no parseable activity timestamp is reported but NEVER
    /// expired. Completed packets are invisible to the sweep entirely.
    #[test]
    fn expire_claims_partitions_stale_fresh_and_unknown_age() {
        let raw = concat!(
            "packets:\n",
            "  - packet_id: stale\n    order: 1\n    title: \"s\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n      - type: filed\n        ts: \"2026-08-01T00:00:00Z\"\n",
            "  - packet_id: fresh\n    order: 2\n    title: \"f\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n      - type: filed\n        ts: \"2026-08-01T00:00:00Z\"\n",
            "      - type: progress\n        ts: \"2026-08-10T00:00:00Z\"\n",
            "  - packet_id: ageless\n    order: 3\n    title: \"a\"\n    status: in_progress\n    desired_release: v0.5\n",
            "  - packet_id: done\n    order: 4\n    title: \"d\"\n    status: completed\n    desired_release: v0.5\n",
            "    events:\n      - type: completed\n        ts: \"2026-08-01T00:00:00Z\"\n",
        );
        let ledger = Ledger::parse(raw, Default::default()).expect("synthetic ledger parses");
        let (expired, unknown, _held) = expire_claim_candidates(&ledger, "2026-08-09T00:00:00Z");
        // 864-m2vc changed the SHAPE of the third element, not the
        // partitioning: it now carries the attribution rule the reap was
        // decided under. None of these fixtures has a claim-convention event,
        // so all of them fall to the any-host rule and must SAY so — a reap
        // whose rule is invisible is the thing that packet exists to end.
        assert_eq!(
            expired,
            vec![(
                "1".to_string(),
                "stale",
                "2026-08-01T00:00:00Z\tclaimant:unattributed(any-host-rule)".to_string()
            )],
            "only the stale in_progress claim expires; the fresh one's newest event is inside the TTL"
        );
        assert_eq!(
            unknown,
            vec![("3".to_string(), "ageless")],
            "no-timestamp packets are reported as unknown-age, never expired"
        );
    }

    /// ORDER 864-m2vc. The TTL measures the CLAIMANT, not the room.
    ///
    /// The defect: `expire_claim_candidates` took the newest event on the
    /// packet regardless of author, so any host's note refreshed any host's
    /// lease. Measured on the live ledger — a coordinator note by
    /// linux_mutable, whose content was "I am NOT absorbing this row",
    /// extended yoga's claim by twenty-one hours. A row several hosts discuss
    /// could never be reaped however dead its claim.
    ///
    /// `propped` is the assertion that matters: hostA claimed it and went
    /// quiet, hostB has been chatting about it ever since. Under the old rule
    /// hostB's note kept it alive forever; it must now expire, and the verdict
    /// must say the claimant is hostA so the reader can see WHY.
    #[test]
    fn a_siblings_note_no_longer_refreshes_someone_elses_lease() {
        let raw = concat!(
            "packets:\n",
            // hostA claimed and went silent; hostB keeps talking. EXPIRES.
            "  - packet_id: propped\n    order: 1\n    title: \"p\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-01T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-01T00:00Z\n",
            "      - type: note\n        ts: \"2026-08-20T00:00:00Z\"\n        host: hostb\n",
            "        summary: drive-by note from a host that does not own this\n",
            // hostA claimed and IS still working. SURVIVES.
            "  - packet_id: active\n    order: 2\n    title: \"a\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-01T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-01T00:00Z\n",
            "      - type: progress\n        ts: \"2026-08-20T00:00:00Z\"\n        host: hosta\n",
            "        summary: the claimant itself is still going\n",
            // No claim event at all: the old any-host rule still applies, and
            // the verdict must SAY so rather than silently reaping harder.
            "  - packet_id: unattributed\n    order: 3\n    title: \"u\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-20T00:00:00Z\"\n        host: hostb\n",
            "        summary: nobody ever claimed this properly\n",
        );
        let ledger = Ledger::parse(raw, Default::default()).expect("synthetic ledger parses");
        let (expired, _unknown, _held) = expire_claim_candidates(&ledger, "2026-08-10T00:00:00Z");
        let ids: Vec<&str> = expired.iter().map(|(_, pid, _)| *pid).collect();

        assert!(
            ids.contains(&"propped"),
            "a claim whose OWNER went silent must expire even though a sibling \
             kept noting on it; got {ids:?}"
        );
        assert!(
            !ids.contains(&"active"),
            "a claim whose owner is still producing events must NOT expire; got {ids:?}"
        );
        assert!(
            !ids.contains(&"unattributed"),
            "with no claim event the any-host rule still applies, so a recent \
             sibling note keeps it alive; got {ids:?}"
        );

        let propped = expired
            .iter()
            .find(|(_, pid, _)| *pid == "propped")
            .unwrap();
        assert!(
            propped.2.contains("claimant:hosta"),
            "the verdict must name the claimant it measured, got {:?}",
            propped.2
        );
    }

    /// ORDER 833-fpe7. `live_claims` is what the resumable-claim-dirt detector
    /// consults, and every clause here is a refusal it depends on: ownership
    /// comes from the claim-convention event (never the newest event's host —
    /// any host may note on a claimed row), a claim-less in_progress row
    /// yields nothing, and both the activity AND the claim itself must be
    /// inside the TTL.
    /// ORDER 1082-k3wp. A CLAIM IS ANSWERED BY A TYPE, NOT BY A SENTENCE.
    ///
    /// yolanda claimed 823-u5zf and then deliberately did NOT set it
    /// in_progress: the remaining half needs an observed interactive launch on
    /// the operator's machine, which no agent can perform. A FALSE HOLD is the
    /// worse half of 1079-qb8k's defect — a missing transition makes every host
    /// see a free packet that is held, a false hold makes every host skip a
    /// packet that is free — so declining was right, and the sweep told them
    /// they owed a transition anyway, every cycle.
    ///
    /// THE PROSE ARM IS THE POINT. yolanda's release reads "RELEASED, and
    /// deliberately NOT set to in_progress" and an earlier note reads "I AM NOT
    /// CLAIMING IT". Both are unambiguous to a reader and neither is a signal.
    /// Honouring either would be a string check on prose — a guard matching a
    /// doc comment, a lane pinning a quoting style, a sweep keyed on "claimed
    /// for cycle". This asserts prose is NOT enough, which is the design
    /// decision rather than an omission.
    #[test]
    fn a_claim_is_answered_by_a_typed_release_and_never_by_prose() {
        let raw = concat!(
            "packets:\n",
            // Claimed, nothing since: still owed. REPORTED.
            "  - packet_id: owed\n    order: 1\n    title: \"o\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle\n",
            // Claimed then TYPED release: answered. SILENT.
            "  - packet_id: released\n    order: 2\n    title: \"r\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hostb\n",
            "        summary: claimed for cycle\n",
            "      - type: release\n        ts: \"2026-08-10T08:00:00Z\"\n        host: hostb\n",
            "        summary: needs an operator-observed launch; no agent can move it\n",
            // Claimed then a NOTE that SAYS released: still owed. PROSE IS NOT A SIGNAL.
            "  - packet_id: prose\n    order: 3\n    title: \"p\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hostc\n",
            "        summary: claimed for cycle\n",
            "      - type: note\n        ts: \"2026-08-10T08:00:00Z\"\n        host: hostc\n",
            "        summary: RELEASED, and deliberately NOT set to in_progress\n",
            // Claimed then completed: a closure answers it too. SILENT.
            "  - packet_id: closed\n    order: 4\n    title: \"c\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hostd\n",
            "        summary: claimed for cycle\n",
            "      - type: completed\n        ts: \"2026-08-10T09:00:00Z\"\n        host: hostd\n",
            "        summary: shipped\n",
        );
        let ledger = Ledger::parse(raw, Default::default()).expect("synthetic ledger parses");
        let cutoff = "2026-08-09T00:00:00Z";
        let mut reported: Vec<&str> = Vec::new();
        for p in query_packets(&ledger, Some("ready"), None, None, None, &[], usize::MAX) {
            let Some(pid) = str_field(p, "packet_id") else {
                continue;
            };
            let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) else {
                continue;
            };
            let answered = seq.iter().any(|ev| {
                matches!(
                    ev.get("type").and_then(serde_yaml::Value::as_str),
                    Some("release" | "released" | "completed" | "verified" | "implemented")
                )
            });
            if answered {
                continue;
            }
            if seq.iter().any(|ev| {
                ev.get("type").and_then(serde_yaml::Value::as_str) == Some("claim")
                    && ev
                        .get("ts")
                        .and_then(serde_yaml::Value::as_str)
                        .is_some_and(|ts| ts > cutoff)
            }) {
                reported.push(pid);
            }
        }
        assert_eq!(
            reported,
            vec!["owed", "prose"],
            "a TYPED release or a closure answers the claim; a note that SAYS \
             released does not, because a reader cannot act on prose and this \
             fleet spent a day removing exactly that kind of match"
        );
    }

    /// ORDER 1079-qb8k. A CLAIM EVENT IS NOT A CLAIM, AND THE TOOL SAYS SO
    /// RATHER THAN DECIDING WHAT THE HOST MEANT.
    ///
    /// `append-event --type claim` records an event; `set-field status
    /// in_progress` is a separate call and is the only thing the fold reads.
    /// Hosts do one, and then the sweep sees no lease while the selector still
    /// offers the packet — a held packet handed to a second host.
    ///
    /// THE NEGATIVE CONTROL IS THE ARM THAT MATTERS, and the packet says so: a
    /// ready packet with NO claim event must stay out of this report and stay
    /// in the ready set. A fix that empties the ready set to be safe is worse
    /// than the defect, because a host with nothing offered stops and a
    /// coordinator reading an empty queue concludes the fleet is done.
    ///
    /// AGE IS LOAD-BEARING. Measured fleet-wide: 43 packets carry a claim
    /// event, 24 are currently `ready`, and only 4 of those have one under 24h
    /// old. Reporting all 24 would bury the live ones under twenty released
    /// packets.
    #[test]
    fn a_claim_event_without_a_status_is_reported_but_not_resolved() {
        let raw = concat!(
            "packets:\n",
            // Recent claim event, status never moved: the defect. REPORTED.
            "  - packet_id: held\n    order: 1\n    title: \"h\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-10T00:00Z\n",
            // A claim event OLDER than the cutoff: released history, not a lease.
            "  - packet_id: stale\n    order: 2\n    title: \"s\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: claim\n        ts: \"2026-07-01T00:00:00Z\"\n        host: hostb\n",
            "        summary: claimed for cycle 2026-07-01T00:00Z\n",
            // NO claim event: the negative control. Must not appear at all.
            "  - packet_id: plain\n    order: 3\n    title: \"p\"\n    status: ready\n    desired_release: v0.5\n",
            "    events:\n      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hostc\n",
            "        summary: just a note\n",
        );
        let ledger = Ledger::parse(raw, Default::default()).expect("synthetic ledger parses");
        let cutoff = "2026-08-09T00:00:00Z";
        let mut reported: Vec<(&str, String)> = Vec::new();
        for p in query_packets(&ledger, Some("ready"), None, None, None, &[], usize::MAX) {
            let Some(pid) = str_field(p, "packet_id") else {
                continue;
            };
            let Some(seq) = p.get("events").and_then(serde_yaml::Value::as_sequence) else {
                continue;
            };
            for ev in seq {
                if ev.get("type").and_then(serde_yaml::Value::as_str) != Some("claim") {
                    continue;
                }
                let Some(ts) = ev.get("ts").and_then(serde_yaml::Value::as_str) else {
                    continue;
                };
                if ts <= cutoff {
                    continue;
                }
                let host = ev
                    .get("host")
                    .and_then(serde_yaml::Value::as_str)
                    .unwrap_or("-");
                reported.push((pid, host.to_string()));
            }
        }
        assert_eq!(
            reported,
            vec![("held", "hosta".to_string())],
            "only the RECENT claim-without-status is reported: `stale` is released \
             history and `plain` has no claim event at all — reporting either would \
             remove work nobody holds from the ready set"
        );
        // AND IT IS NOT RESOLVED: the status is untouched by the report.
        assert_eq!(
            ledger.resolve("held").and_then(|p| str_field(p, "status")),
            Some("ready"),
            "the report must not transition the packet — that would rewrite the \
             claiming host's authorship from another host"
        );
    }

    /// ORDER 1065-4t7t. THE LEASE IS THE STATUS ENTRY, NOT A SENTENCE.
    ///
    /// A packet claimed through `set-field` carries a status entry with `ts`
    /// and `host`, and that is the authoritative claimant whatever the reason
    /// text says. Before this, recognition required an event summary opening
    /// "claimed for cycle", so a lease worded any other way was invisible and
    /// the row read as claimable while a host was working it.
    ///
    /// Measured on the live ledger the day this landed: the sweep went from
    /// live=3/unclaimed=2 to live=4/unclaimed=1 with no ledger change, and
    /// order 317 stopped being reported unclaimed while tlatoanis-macbook-air
    /// was mid-run on it.
    #[test]
    fn a_status_entry_is_a_lease_whatever_the_reason_text_says() {
        // Same temp-dir idiom the sibling fold tests use; no dev-dependency.
        let dir =
            tillandsias_plan::test_scratch::path(format!("tilland-lease-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("tempdir");
        let index = dir.join("index.yaml");
        std::fs::write(
            &index,
            concat!(
                "packets:\n",
                "  - packet_id: leased\n    order: 9\n    title: \"l\"\n    status: ready\n    desired_release: v0.5\n",
            ),
        )
        .expect("write base");
        let frag_dir = dir.join("index.d");
        std::fs::create_dir_all(&frag_dir).expect("frag dir");
        // A claim whose event prose says NOTHING a prefix test would match.
        std::fs::write(
            frag_dir.join("20260810t000000z-a-hosta.yaml"),
            concat!(
                "status:\n",
                "  - packet_id: leased\n    field: status\n    value: in_progress\n",
                "    ts: \"2026-08-10T00:00:00Z\"\n    host: hosta\n",
                "events:\n",
                "  - packet_id: leased\n    event:\n      type: progress\n",
                "      ts: \"2026-08-10T00:00:00Z\"\n      host: hosta\n",
                "      summary: reopened after a falsifying observation\n",
            ),
        )
        .expect("write fragment");

        let ledger = Ledger::load_with_fragments(&index).expect("folded ledger loads");
        assert_eq!(
            ledger.status_lease_of("leased"),
            Some(("hosta", "2026-08-10T00:00:00Z")),
            "the winning status entry's (host, ts) IS the lease"
        );
        let live = live_claims(&ledger, "2026-08-09T00:00:00Z");
        assert_eq!(
            live.len(),
            1,
            "a set-field claim must be seen even with no claim sentence: {live:?}"
        );
        assert_eq!(live[0].2, "hosta", "and it must name the claiming host");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn live_claims_name_the_claiming_host_and_fail_closed_without_one() {
        let raw = concat!(
            "packets:\n",
            // Fresh claim by hostA, later note by hostB: owner stays hostA.
            "  - packet_id: owned\n    order: 1\n    title: \"o\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-10T00:00Z\n",
            "      - type: note\n        ts: \"2026-08-10T02:00:00Z\"\n        host: hostb\n",
            "        summary: drive-by freshness note from another host\n",
            // ORDER 1065-4t7t: lenovinha's phrasing. "claimed <ts> by <agent>"
            // was invisible to the old prefix test and is a lease to a reader.
            "  - packet_id: worded\n    order: 6\n    title: \"w\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hostc\n",
            "        summary: claimed 2026-08-10T00:00Z by linux-hostc-claude\n",
            // in_progress with events but NO claim-convention event: no row.
            "  - packet_id: unowned\n    order: 2\n    title: \"u\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n      - type: progress\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            // Claim OUTSIDE the TTL, kept 'alive' by a later note: excluded —
            // a stale claim propped up by notes is not a resume anchor.
            "  - packet_id: propped\n    order: 3\n    title: \"p\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-01T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-01T00:00Z\n",
            "      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            "        summary: still poking at it\n",
            // Claim event missing its host: fail closed, no row.
            "  - packet_id: hostless\n    order: 4\n    title: \"h\"\n    status: in_progress\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n",
            "        summary: claimed for cycle 2026-08-10T00:00Z\n",
            // Not in_progress at all: never listed.
            "  - packet_id: done\n    order: 5\n    title: \"d\"\n    status: completed\n    desired_release: v0.5\n",
            "    events:\n",
            "      - type: note\n        ts: \"2026-08-10T00:00:00Z\"\n        host: hosta\n",
            "        summary: claimed for cycle 2026-08-10T00:00Z\n",
        );
        let ledger = Ledger::parse(raw, Default::default()).expect("synthetic ledger parses");
        let live = live_claims(&ledger, "2026-08-09T00:00:00Z");
        assert_eq!(
            live,
            vec![
                (
                    "1".to_string(),
                    "owned",
                    "hosta".to_string(),
                    "2026-08-10T00:00:00Z".to_string(),
                    "2026-08-10T02:00:00Z".to_string(),
                ),
                // ORDER 1065-4t7t: recognised now, invisible before. This is
                // lenovinha's real phrasing on 1047-h88p, which the old prefix
                // test did not match — the packet then read as claimable while
                // that host was working it.
                (
                    "6".to_string(),
                    "worded",
                    "hostc".to_string(),
                    "2026-08-10T00:00:00Z".to_string(),
                    "2026-08-10T00:00:00Z".to_string(),
                ),
            ],
            "freshly-claimed rows are live and owned by the CLAIMING host, \
             whatever wording the claim used, with claim ts and \
             newest-activity ts both reported"
        );
    }

    /// ORDER 831-ezea. The carry-forward contract, both directions in one
    /// fragment so the EXEMPTION is proved rather than asserted: `abandoned` is
    /// touched-and-left-open with no next_action and must be named; `closed` is
    /// touched and CLOSED and must not be, even though it too carries no
    /// next_action. A check that named both would be a check that just counts
    /// packets.
    fn gaps_of(raw: &str) -> Vec<String> {
        let doc: serde_yaml::Value = serde_yaml::from_str(raw).expect("fixture parses");
        carry_forward_gaps(&doc)
    }

    #[test]
    fn carry_forward_names_open_touches_and_exempts_closures() {
        let raw = concat!(
            "packets:\n",
            // Touched, left open, no next_action anywhere -> NAMED.
            "  - packet_id: abandoned\n    order: 1\n    title: \"a\"\n    status: ready\n",
            "    events:\n      - type: progress\n        ts: \"2026-08-19T00:00:00Z\"\n",
            // Touched and CLOSED by a terminal event -> exempt.
            "  - packet_id: closed-by-event\n    order: 2\n    title: \"b\"\n    status: ready\n",
            "    events:\n      - type: completed\n        ts: \"2026-08-19T00:00:00Z\"\n",
            // Touched, left open, but CARRIED at packet level -> exempt.
            "  - packet_id: carried-inline\n    order: 3\n    title: \"c\"\n    status: ready\n",
            "    next_action: \"Run scripts/foo.sh and quote the output.\"\n",
            "    events:\n      - type: progress\n        ts: \"2026-08-19T00:00:00Z\"\n",
            // Declared straight to a terminal status -> exempt.
            "  - packet_id: closed-by-declaration\n    order: 4\n    title: \"d\"\n    status: verified\n",
            "    events:\n      - type: note\n        ts: \"2026-08-19T00:00:00Z\"\n",
            // A DEFINITION with no events is a filing, not a touch -> not named.
            "  - packet_id: merely-filed\n    order: 5\n    title: \"e\"\n    status: ready\n",
        );
        assert_eq!(
            gaps_of(raw),
            vec!["abandoned".to_string()],
            "only the touched-and-left-open packet with no next_action may be named"
        );
    }

    #[test]
    fn carry_forward_reads_the_top_level_event_and_lww_channels() {
        let raw = concat!(
            "events:\n",
            // Put down with a note, nothing carried -> NAMED.
            "  - packet_id: open-note\n    event:\n      type: note\n      ts: \"2026-08-19T00:00:00Z\"\n",
            // Put down with a note, carried on the LWW channel -> exempt.
            "  - packet_id: open-carried\n    event:\n      type: progress\n      ts: \"2026-08-19T00:00:00Z\"\n",
            // Closed on the LWW status channel -> exempt.
            "  - packet_id: closed-lww\n    event:\n      type: note\n      ts: \"2026-08-19T00:00:00Z\"\n",
            // Closed by a terminal event nested under `event:` -> exempt.
            "  - packet_id: closed-nested\n    event:\n      type: done\n      ts: \"2026-08-19T00:00:00Z\"\n",
            "status:\n",
            "  - packet_id: open-carried\n    field: next_action\n    value: \"Rerun the fixture.\"\n    ts: \"2026-08-19T00:00:00Z\"\n    host: h\n",
            "  - packet_id: closed-lww\n    field: status\n    value: completed\n    ts: \"2026-08-19T00:00:00Z\"\n    host: h\n",
        );
        assert_eq!(
            gaps_of(raw),
            vec!["open-note".to_string()],
            "the LWW next_action and status channels must both be read"
        );
    }

    /// ORDER 831-ezea. An EVENT-nested `next_action` must NOT satisfy the
    /// check. The shape is real — 6 occurrences in plan/index.yaml against 65
    /// packet-level, measured 2026-08-19 — but `answer.rs next_action_snippet`
    /// reads the PACKET field, so an event-nested value is never printed on a
    /// `plan next` row. Accepting it would let a fragment pass with a value no
    /// selector can reach, which is this order's own failure class.
    #[test]
    fn an_event_nested_next_action_does_not_satisfy_carry_forward() {
        let raw = concat!(
            "packets:\n",
            "  - packet_id: buried\n    order: 1\n    title: \"a\"\n    status: ready\n",
            "    events:\n      - type: progress\n        ts: \"2026-08-19T00:00:00Z\"\n",
            "        next_action: \"invisible to plan next\"\n",
        );
        assert_eq!(
            gaps_of(raw),
            vec!["buried".to_string()],
            "a next_action the cold-start selector cannot read must not exempt the packet"
        );
    }

    /// An empty or whitespace-only value is not a carry-forward. Filler is the
    /// predictable response to any adoption push, so the check refuses it at
    /// the point where the field is read.
    #[test]
    fn a_blank_next_action_is_not_a_carry_forward() {
        let raw = concat!(
            "packets:\n",
            "  - packet_id: blank\n    order: 1\n    title: \"a\"\n    status: ready\n",
            "    next_action: \"   \"\n",
            "    events:\n      - type: progress\n        ts: \"2026-08-19T00:00:00Z\"\n",
        );
        assert_eq!(gaps_of(raw), vec!["blank".to_string()]);
    }

    /// A fragment that ONLY closes packets is the exemption in isolation — the
    /// shape a closure cycle actually writes. It must produce an EMPTY result,
    /// not a list of every id it mentions.
    #[test]
    fn a_pure_closure_fragment_has_no_carry_forward_gaps() {
        let raw = concat!(
            "events:\n",
            "  - packet_id: one\n    event:\n      type: completed\n      ts: \"2026-08-19T00:00:00Z\"\n",
            "  - packet_id: two\n    event:\n      type: verified\n      ts: \"2026-08-19T00:00:00Z\"\n",
            "status:\n",
            "  - packet_id: one\n    field: status\n    value: completed\n    ts: \"2026-08-19T00:00:00Z\"\n    host: h\n",
            "  - packet_id: two\n    field: status\n    value: verified\n    ts: \"2026-08-19T00:00:00Z\"\n    host: h\n",
        );
        assert!(
            gaps_of(raw).is_empty(),
            "closures are exempt by design: a carry-forward note on a terminal row is a dead letter"
        );
    }

    /// ORDER 812-d45t interaction. A misplaced DEFINITION under `events:`
    /// carries no `event:` key. It is already reported by
    /// `fragment-misplaced-definitions`; counting it as a touch here would put
    /// one authoring mistake into two different advisories.
    #[test]
    fn a_misplaced_definition_is_not_counted_as_a_touch() {
        let raw = concat!(
            "events:\n",
            "  - packet_id: misfiled\n    order: 9\n    title: \"written under the wrong key\"\n    kind: fix\n",
        );
        assert!(gaps_of(raw).is_empty());
    }

    #[test]
    fn the_capability_manifest_is_a_sorted_unique_shell_safe_token_list() {
        let tokens = capability_tokens();
        assert!(!tokens.is_empty(), "the capability manifest is empty");
        for t in &tokens {
            assert!(
                t.chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'),
                "capability token {t:?} is not [a-z0-9-]; the shell readers split on \
                 whitespace and join with commas"
            );
            assert!(
                t.starts_with(|c: char| c.is_ascii_lowercase()),
                "capability token {t:?} must start with a lowercase letter"
            );
        }
        let mut sorted = tokens.clone();
        sorted.sort_unstable();
        sorted.dedup();
        assert_eq!(
            sorted, tokens,
            "capabilities.txt must be sorted and free of duplicates"
        );
        assert!(
            tokens.contains(&"capabilities"),
            "the manifest must declare `capabilities` itself — the wrapper uses its \
             PRESENCE to tell a post-569 binary from a stale one"
        );
    }

    /// ORDER 569. Every capability this binary CLAIMS must also be documented,
    /// so a human reading `--help` and a machine reading `capabilities` are told
    /// the same story.
    ///
    /// Deliberately one-directional (manifest ⊆ usage, not the reverse): a
    /// subcommand that exists but is not declared makes the expert UNDER-report
    /// itself, which is fail-safe — the wrapper simply refuses to route to it.
    /// The reverse, claiming a capability that does not dispatch, is the
    /// dangerous direction, and it is caught BEHAVIOURALLY by
    /// litmus:expert-capability-skew-honesty, which invokes every declared token.
    #[test]
    fn every_declared_capability_is_documented_in_usage() {
        for t in capability_tokens() {
            assert!(
                USAGE.contains(t),
                "capability {t:?} is declared in capabilities.txt but absent from the \
                 usage text — agents would never learn it exists"
            );
        }
    }

    /// ORDER 583-dv9n. Every DISPATCH arm must be documented in usage too, so
    /// the `main` dispatch, the manifest, and the help text cannot each carry a
    /// different story. This is the arm-side half of the same pin above.
    /// ORDER 1826-gi8e — the forge-plan `coord` tool's closed schema: every
    /// action maps onto the CLI argv, and anything outside it is refused
    /// before any request is made.
    #[test]
    fn coord_mcp_args_map_to_argv_and_refuse_outside_the_schema() {
        let ok = |j: &str| coord_argv_from_mcp(j).unwrap().join(" ");
        assert_eq!(ok(r#"{"action":"join","ns":"a/b"}"#), "coord join --ns a/b");
        assert_eq!(
            ok(r#"{"action":"send","body":"hi","ttl_s":60}"#),
            "coord send hi --ttl 60"
        );
        assert_eq!(ok(r#"{"action":"recv","since":4}"#), "coord recv --since 4");
        assert_eq!(ok(r#"{"action":"overview_get"}"#), "coord overview get");
        assert_eq!(
            ok(r#"{"action":"claim_overlay","order":"1826-gi8e"}"#),
            "coord claim-overlay 1826-gi8e"
        );
        assert_eq!(
            ok(r#"{"action":"release","order":"o","token":"t"}"#),
            "coord release o t"
        );
        assert_eq!(
            ok(r#"{"action":"next","pickup_role":"linux"}"#),
            "coord next linux"
        );
        for bad in [
            "",
            "[]",
            r#"{}"#,
            r#"{"action":"heartbeat"}"#,
            r#"{"action":"send"}"#,
            r#"{"action":"release","order":"o"}"#,
            r#"{"action":"join","extra":1}"#,
            r#"{"action":"recv","since":-1}"#,
            r#"{"action":"join","ns":""}"#,
        ] {
            assert!(coord_argv_from_mcp(bad).is_err(), "accepted {bad:?}");
        }
    }

    #[test]
    fn every_dispatch_arm_is_documented_in_usage() {
        for arm in DISPATCH_ARMS {
            assert!(
                USAGE.contains(arm),
                "dispatch arm {arm:?} is absent from the usage text — a subcommand \
                 nobody can discover might as well not exist"
            );
        }
    }

    /// ORDER 583-dv9n. The drift DETECTOR is tested against a synthetic declared
    /// set — the whole point of the split-out helper is that the current tree is
    /// clean, so a mechanism test over the real manifest could never fail. A
    /// manifest that omits a dispatch arm must be reported (sorted, by name).
    #[test]
    fn manifest_drift_reports_arms_a_synthetic_manifest_omits() {
        let drift = manifest_drift_against(&["capabilities", "check", "query"]);
        assert!(
            drift.contains(&"answer"),
            "a manifest that omits `answer` must be reported as drifted"
        );
        assert!(
            drift.contains(&"loop-status"),
            "a manifest that omits `loop-status` must be reported as drifted"
        );
        assert!(
            !drift.contains(&"check"),
            "a declared arm must not be reported as drifted"
        );
        assert!(
            !drift.contains(&"query"),
            "a declared arm must not be reported as drifted"
        );
        assert_eq!(
            drift.len(),
            DISPATCH_ARMS.len() - 3,
            "the drift set must be exactly the omitted arms"
        );
        let mut sorted = drift.clone();
        sorted.sort_unstable();
        assert_eq!(sorted, drift, "the drift set must be reported sorted");
    }

    /// ORDER 523 (R2). `answer::verify` existed but nothing on the RUNTIME path
    /// called it, so the emitter and the checker could disagree about the same
    /// envelope: an answer could ship `confidence: exact` carrying a citation
    /// `verify-answer` would refuse against the same checkout. Self-verifying at
    /// the exit point makes the verifier unavoidable — but only if the downgrade
    /// actually fires, which is what this pins.
    #[test]
    fn a_failing_envelope_is_downgraded_to_unsupported_naming_the_violations() {
        let dir =
            tillandsias_plan::test_scratch::path(format!("tilland-523-sv-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mk root");
        let fresh = Freshness::new("deadbeef".to_string(), "2026-07-29T00:00:00Z".to_string());

        // A citation into a file that does not exist under `root` — precisely the
        // shape of the observed defect, where the paths were built against one
        // root and resolved against another.
        let mut authority = BTreeMap::new();
        authority.insert("packet_id".to_string(), "demo".to_string());
        let bogus = Citation::new(
            "plan/does-not-exist.yaml".to_string(),
            1,
            5,
            CitationKind::Plan,
            authority,
        );
        let envelope = Envelope::supported(
            "some confident prose",
            vec![bogus],
            Confidence::Exact,
            fresh.clone(),
        );
        // Precondition: it really did construct as a supported answer.
        assert_eq!(envelope.confidence(), Confidence::Exact);

        let out = self_verified(envelope, &dir);
        assert_eq!(
            out.confidence(),
            Confidence::Unsupported,
            "an envelope whose citation cannot resolve MUST be withheld, got: {}",
            out.answer()
        );
        assert!(
            out.citations().is_empty(),
            "a withheld answer must carry zero citations"
        );
        assert!(
            out.answer().starts_with("unsupported:"),
            "the refusal must use the pinned rendering, got: {}",
            out.answer()
        );
        assert!(
            out.answer().contains("FAILED its own citation check"),
            "the refusal must say the answer failed ITS OWN check, got: {}",
            out.answer()
        );

        // And a genuinely verifiable envelope passes through untouched.
        std::fs::create_dir_all(dir.join("plan")).expect("mk plan dir");
        std::fs::write(
            dir.join("plan/real.yaml"),
            "packet_id: demo\nstatus: ready\nline3: x\nline4: y\nline5: z\n",
        )
        .expect("write real file");
        let mut authority2 = BTreeMap::new();
        authority2.insert("packet_id".to_string(), "demo".to_string());
        let good = Citation::new(
            "plan/real.yaml".to_string(),
            1,
            2,
            CitationKind::Plan,
            authority2,
        );
        let ok_env = Envelope::supported("demo is ready", vec![good], Confidence::Exact, fresh);
        let passed = self_verified(ok_env.clone(), &dir);
        assert_eq!(
            passed,
            ok_env.with_citation_root(&dir),
            "a verifiable envelope must pass through byte-identical"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn citation_root_is_carried_and_derivable() {
        let dir =
            tillandsias_plan::test_scratch::path(format!("tilland-523-cr-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("plan")).expect("mk plan dir");
        std::fs::write(
            dir.join("plan/real.yaml"),
            "packet_id: demo\nstatus: ready\nline3: x\nline4: y\nline5: z\n",
        )
        .expect("write real file");

        let fresh = Freshness::new("deadbeef".to_string(), "2026-07-29T00:00:00Z".to_string());
        let mut authority = BTreeMap::new();
        authority.insert("packet_id".to_string(), "demo".to_string());
        let good = Citation::new(
            "plan/real.yaml".to_string(),
            1,
            2,
            CitationKind::Plan,
            authority,
        );
        let canonical_dir = dir.canonicalize().expect("canonicalize dir");
        let ok_env = Envelope::supported(
            "demo is ready",
            vec![good.clone()],
            Confidence::Exact,
            fresh,
        );
        let verified = self_verified(ok_env, &dir);
        let root_str = verified.citation_root().expect("citation_root present");
        assert!(!root_str.is_empty(), "citation_root must be non-empty");
        let root_path = Path::new(root_str);
        assert!(
            root_path.is_absolute(),
            "citation_root must be absolute: {root_str}"
        );
        assert!(
            root_path.is_dir(),
            "citation_root must be an existing directory: {root_str}"
        );
        assert_eq!(
            verified.citation_root(),
            Some(canonical_dir.display().to_string().as_str())
        );

        let json = serde_json::to_string(&verified).expect("json");
        let deserialized: Envelope = serde_json::from_str(&json).expect("deserialized");
        assert_eq!(
            deserialized.citation_root(),
            Some(canonical_dir.display().to_string().as_str())
        );

        let violations = answer::verify(
            &deserialized,
            Path::new(deserialized.citation_root().unwrap()),
        );
        assert!(
            violations.is_empty(),
            "derived root verify must pass: {:?}",
            violations
        );

        // Test passing relative path ".": citation_root must canonicalize to non-empty absolute dir
        let rel_env = Envelope::supported(
            "demo is ready",
            vec![],
            Confidence::Retrieved,
            Freshness::new("a".to_string(), "b".to_string()),
        )
        .with_citation_root(Path::new("."));
        let rel_root = rel_env.citation_root().expect("rel citation_root present");
        assert!(
            !rel_root.is_empty(),
            "relative citation_root must be non-empty"
        );
        assert!(
            Path::new(rel_root).is_absolute(),
            "relative citation_root must canonicalize to absolute"
        );
        assert!(
            Path::new(rel_root).is_dir(),
            "relative citation_root must point to an existing directory"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// ORDER 582-26mm. The generic filtered reader must reproduce plan_query's
    /// filter contract EXACTLY: exact status/release, pickup_role as a
    /// case-insensitive substring, capability_tags all-must-match, then a
    /// limit. Release is the order-606 additive constraint; the others retain
    /// the semantics project-info's yq/jq pipeline used.
    /// Order 632-retq. The urgency tiers the batch selector scores on, moved
    /// out of an awk block that only a host with jq ever reached.
    #[test]
    fn urgency_ranks_explicit_priority_then_kind_then_unscored() {
        // Tier 1: the operator said so.
        assert_eq!(urgency_rank_and_display(Some("p0"), None), (0, "p0".into()));
        assert_eq!(
            urgency_rank_and_display(Some("p2"), Some("bug")),
            (2, "p2".into()),
            "an explicit priority must dominate a kind that would rank differently"
        );
        // Tier 2: derived from kind, correctness before forward-progress
        // before research.
        assert_eq!(
            urgency_rank_and_display(None, Some("security")),
            (4, "kind:security".into())
        );
        assert_eq!(
            urgency_rank_and_display(None, Some("enhancement")),
            (5, "kind:enhancement".into())
        );
        assert_eq!(
            urgency_rank_and_display(None, Some("docs")),
            (6, "kind:docs".into())
        );
        // Tier 3, and the point of order 630-6hyc: NEITHER signal present is
        // reported as unscored, never coerced to a plausible p3. The coercion
        // made the urgency term a constant 0 for ~82% of the pool, and looked
        // exactly like a genuine p3 while doing it.
        assert_eq!(
            urgency_rank_and_display(None, None),
            (99, "unscored".into())
        );
        assert_eq!(
            urgency_rank_and_display(None, Some("some-new-kind")),
            (99, "unscored".into()),
            "an unrecognised kind is unscored, not silently ranked"
        );
        assert_ne!(
            urgency_rank_and_display(None, None).0,
            urgency_rank_and_display(Some("p3"), None).0,
            "unscored must be distinguishable from p3 — conflating them IS the defect"
        );
    }

    /// An unresolvable dependency counts as BLOCKING, matching the resolver's
    /// conservatism: an id that resolves to nothing is an unanswered question,
    /// not an absent constraint.
    #[test]
    fn dependency_clearance_treats_unknown_ids_as_blocking() {
        let mut terminal = std::collections::BTreeSet::new();
        terminal.insert("done-thing".to_string());
        assert!(dependencies_are_clear(&[], &terminal), "no deps is clear");
        assert!(dependencies_are_clear(
            &["done-thing".to_string()],
            &terminal
        ));
        assert!(
            !dependencies_are_clear(&["open-thing".to_string()], &terminal),
            "an open dependency blocks"
        );
        assert!(
            !dependencies_are_clear(&["typo-or-retired".to_string()], &terminal),
            "an id that resolves to nothing blocks — it is a question, not an absence"
        );
        assert!(
            !dependencies_are_clear(
                &["done-thing".to_string(), "open-thing".to_string()],
                &terminal
            ),
            "one blocking dependency blocks the packet"
        );
    }

    #[test]
    fn query_packets_reproduces_plan_query_filter_semantics() {
        let led = Ledger::parse(
            "plan_index:\n  steps:\n\
             \x20 - packet_id: p1\n    order: 1\n    status: ready\n    pickup_role: linux\n    desired_release: v0.5\n    release_target: milestone-a\n    capability_tags: [plan, crdt]\n\
             \x20 - packet_id: p2\n    order: 2\n    status: blocked\n    pickup_role: windows\n    desired_release: v0.6\n    capability_tags: [plan]\n\
             \x20 - packet_id: p3\n    order: 3\n    status: ready\n    pickup_role: Linux-Mutable\n    desired_release: v0.5\n    capability_tags: [crdt, plan]\n\
             \x20 - packet_id: p4\n    order: 4\n    status: ready\n    capability_tags: []\n",
            Default::default(),
        )
        .expect("parse");

        // Exact status only.
        let ready = query_packets(&led, Some("ready"), None, None, None, &[], 0);
        assert_eq!(ids(ready), vec!["p1", "p3", "p4"]);

        // pickup_role is a case-insensitive SUBSTRING.
        let linux = query_packets(&led, None, Some("linux"), None, None, &[], 0);
        assert_eq!(ids(linux), vec!["p1", "p3"]);

        // desired_release is exact; packets without it never match an explicit
        // release constraint.
        let v05 = query_packets(&led, None, None, None, Some("v0.5"), &[], 0);
        assert_eq!(ids(v05), vec!["p1", "p3"]);
        assert!(query_packets(&led, None, None, None, Some("V0.5"), &[], 0).is_empty());

        // capability_tags all-must-match, independent of order in the list.
        let crdt_plan = query_packets(
            &led,
            None,
            None,
            None,
            None,
            &["plan".into(), "crdt".into()],
            0,
        );
        assert_eq!(ids(crdt_plan), vec!["p1", "p3"]);

        // Combined filters narrow the set.
        let combo = query_packets(
            &led,
            Some("ready"),
            Some("linux"),
            None,
            Some("v0.5"),
            &["crdt".into()],
            0,
        );
        assert_eq!(ids(combo), vec!["p1", "p3"]);

        // Limit caps the result.
        let limited = query_packets(&led, Some("ready"), None, None, None, &[], 2);
        assert_eq!(ids(limited), vec!["p1", "p3"]);

        // A packet with no capability_tags matches a tag filter only if the
        // filter is empty.
        let empty_tag = query_packets(&led, Some("ready"), None, None, None, &["plan".into()], 0);
        assert_eq!(ids(empty_tag), vec!["p1", "p3"]);

        let projected = query_json_projection(led.resolve("p1").expect("p1 resolves"));
        assert_eq!(projected["desired_release"], serde_json::json!("v0.5"));
        assert_eq!(
            projected["release_target"],
            serde_json::json!("milestone-a")
        );
        let absent = query_json_projection(led.resolve("p4").expect("p4 resolves"));
        assert!(absent.get("desired_release").is_some_and(|v| v.is_null()));
        assert!(absent.get("release_target").is_some_and(|v| v.is_null()));
    }

    #[test]
    fn claimability_excludes_milestone_criteria_holders() {
        // 647-6c3g's notes say "never claim this for implementation"; the
        // machine query is where that rule must live. Measured 2026-08-23:
        // the windows batch's urgent slot offered the epic row itself twice.
        let led = Ledger::parse(
            "plan_index:\n  steps:\n\
             \x20 - packet_id: epic-head\n    order: 10\n    status: ready\n    kind: milestone\n    pickup_role: any\n\
             \x20 - packet_id: child-work\n    order: 11\n    status: ready\n    kind: bug\n    pickup_role: any\n",
            Default::default(),
        )
        .expect("parse");

        // The claimability question: milestones are heads, not hand-outs.
        let claimable = query_packets(&led, Some("ready"), None, Some("windows"), None, &[], 0);
        assert_eq!(ids(claimable), vec!["child-work"]);

        // A plain status query still lists the milestone (dashboards,
        // burndown) — the exclusion is scoped to claimability alone.
        let all_ready = query_packets(&led, Some("ready"), None, None, None, &[], 0);
        assert_eq!(ids(all_ready), vec!["epic-head", "child-work"]);
    }

    #[test]
    fn query_constraint_parser_refuses_missing_unknown_and_invalid_values() {
        let args = [
            "--status",
            "ready",
            "--release",
            "v0.5",
            "--tag",
            "experts",
            "--limit",
            "0",
            "--json",
        ]
        .map(str::to_string);
        let parsed = parse_query_options(&args).expect("valid constraints parse");
        assert_eq!(parsed.status.as_deref(), Some("ready"));
        assert_eq!(parsed.release.as_deref(), Some("v0.5"));
        assert_eq!(parsed.tags, vec!["experts"]);
        assert_eq!(parsed.limit, 0);
        assert!(parsed.json);

        for bad in [
            vec!["--release"],
            vec!["--release", "--json"],
            vec!["--role", ""],
            vec!["--tag", ""],
            vec!["--status", "ready", "--status", "blocked"],
            vec!["--role", "linux", "--role", "any"],
            vec!["--release", "v0.5", "--release", "v0.6"],
            vec!["--limit", "1", "--limit", "2"],
            vec!["--json", "--json"],
            vec!["--limit", "many"],
            vec!["--not-a-constraint", "value"],
        ] {
            let bad: Vec<String> = bad.into_iter().map(str::to_string).collect();
            assert!(
                parse_query_options(&bad).is_err(),
                "invalid constraints must be explicit errors: {bad:?}"
            );
        }
    }

    fn ids(packets: Vec<&serde_yaml::Value>) -> Vec<String> {
        packets
            .iter()
            .map(|p| {
                p.get("packet_id")
                    .and_then(serde_yaml::Value::as_str)
                    .unwrap()
                    .to_string()
            })
            .collect()
    }

    #[test]
    fn query_json_projection_includes_lease_field() {
        let raw = concat!(
            "packet_id: unleased-sample\n",
            "order: 123\n",
            "title: \"Unleased\"\n",
            "status: ready\n",
            "desired_release: v0.5\n",
        );
        let val: serde_yaml::Value = serde_yaml::from_str(raw).unwrap();
        let proj = query_json_projection(&val);
        assert!(proj.get("lease").is_some());
        assert_eq!(proj["lease"], serde_json::Value::Null);
    }

    /// ORDER 1437-khnx: both tier scalars reach the projection, from the
    /// top-level field or, for rows filed before it, from a notes line; a
    /// top-level scalar beats the note, and an out-of-vocabulary note is prose.
    #[test]
    fn projection_carries_size_and_implementer_tier() {
        let proj = |raw: &str| query_json_projection(&serde_yaml::from_str(raw).unwrap());
        let top = proj("packet_id: a\norder: 1\nsize: S\nimplementer_tier: haiku\n");
        assert_eq!(top["size"], "S");
        assert_eq!(top["implementer_tier"], "haiku");
        let noted = proj(
            "packet_id: b\norder: 2\nnotes: |\n  size: S\n  implementer_tier: haiku\n  prose\n",
        );
        assert_eq!(noted["size"], "S");
        assert_eq!(noted["implementer_tier"], "haiku");
        let both = proj(
            "packet_id: c\norder: 3\nimplementer_tier: opus\nnotes: |\n  implementer_tier: haiku\n",
        );
        assert_eq!(both["implementer_tier"], "opus");
        let prose = proj("packet_id: d\norder: 4\nnotes: |\n  size: XL\n");
        assert!(prose.get("size").is_none());
        // Untagged stays ABSENT: the untagged=opus rule is the selector's
        // (1437-vdz5), never the projection's.
        let untagged = proj("packet_id: e\norder: 5\n");
        assert!(untagged.get("implementer_tier").is_none());
        assert!(untagged.get("size").is_none());
    }

    #[test]
    fn utc_now_iso_produces_non_empty_utc_format() {
        let ts = utc_now_iso();
        assert!(ts.ends_with('Z'));
        assert!(ts.contains('T'));
        assert_eq!(ts.len(), 20);
    }
}

#[cfg(test)]
mod next_order_filed_since_tests {
    //! ORDER 1163-3krg. next-order already READS the fold to mint — these pin
    //! that it also REPORTS what it read.
    //!
    //! MEASURED 2026-09-13: lenovinha filed and claimed 1158-y3ad at 15:49Z and
    //! the coordinator filed 1160-nvzs, the same defect, at 16:05Z. next-order
    //! minted 1160 BECAUSE 1158 and 1159 were in the coordinator's fold. The
    //! tool that filed the duplicate had already read the answer.
    use super::{order_prefix_of_value, packet_filed_by, rows_filed_since};

    fn packets(yaml: &str) -> Vec<serde_yaml::Value> {
        let v: serde_yaml::Value = serde_yaml::from_str(yaml).expect("fixture yaml parses");
        v.as_sequence().expect("a sequence").clone()
    }

    const THREE: &str = r#"
- order: "1157-aaaa"
  title: the caller's own last row
  events:
    - type: filed
      host: yoga
      agent_id: linux-yoga-claude-20260913t000000z
- order: "1158-y3ad"
  title: |
    Three consumers hardcode the status spelling of the LWW channel
  events:
    - type: filed
      host: lenovinha
      agent_id: linux-lenovinha-opus5-20260913t154900z
- order: "1159-g96c"
  title: The capability-row guard derives its own locus from the context
  events:
    - type: filed
      host: lenovinha
"#;

    #[test]
    fn next_order_reports_rows_filed_since() {
        let ps = packets(THREE);
        let newer = rows_filed_since(&ps, 1157);
        assert_eq!(newer.len(), 2, "both rows filed after 1157 are reported");
        assert_eq!(newer[0].1, "1158-y3ad", "oldest first");
        assert_eq!(newer[1].1, "1159-g96c");
        // The TITLE is what makes the line actionable: an order alone is the
        // bare number this row exists to stop handing back.
        assert!(
            newer[0].2.contains("hardcode the status spelling"),
            "the title's first non-empty line is carried: {:?}",
            newer[0].2
        );
    }

    #[test]
    fn nothing_filed_since_reports_an_empty_list_not_the_whole_ledger() {
        // The negative control the row names. A baseline at or above the
        // highest order must yield NOTHING — a report that fell back to
        // listing everything would be noise a filer learns to skip.
        let ps = packets(THREE);
        assert!(rows_filed_since(&ps, 1159).is_empty());
        assert!(rows_filed_since(&ps, 9999).is_empty());
    }

    #[test]
    fn the_baseline_is_the_callers_own_last_filing_not_any_hosts() {
        // THE DEFECT FOUND WHILE WRITING THIS, and the reason the caller is
        // identified by WORKSTATION: resolve_writer_host falls back to
        // std::env::consts::OS, so "linux" would match every linux host's
        // agent_id segment and the baseline would silently include other
        // hosts' filings — narrowing the report to nothing worth reading.
        let ps = packets(THREE);
        let mine: Vec<u64> = ps
            .iter()
            .filter(|p| packet_filed_by(p, "yoga"))
            .filter_map(order_prefix_of_value)
            .collect();
        assert_eq!(mine, vec![1157], "only the row yoga filed");

        let as_platform: Vec<u64> = ps
            .iter()
            .filter(|p| packet_filed_by(p, "linux"))
            .filter_map(order_prefix_of_value)
            .collect();
        assert!(
            as_platform.len() > 1,
            "a platform word matches several hosts' rows ({as_platform:?}) — which is why the caller is a workstation"
        );
    }

    #[test]
    fn the_filer_match_is_segment_exact() {
        // Substring matching would make a workstation match its own prefix's
        // neighbours; segment-exact is what keeps "yoga" off "yogabook".
        let ps = packets(
            r#"
- order: "2000-zzzz"
  title: a row filed by a differently named host
  events:
    - type: filed
      agent_id: linux-yogabook-claude-20260913t000000z
"#,
        );
        assert!(!packet_filed_by(&ps[0], "yoga"));
        assert!(packet_filed_by(&ps[0], "yogabook"));
    }

    #[test]
    fn a_row_with_no_filed_event_is_not_attributed() {
        // Only a `filed` event attributes a row. A packet whose only events are
        // claims or notes was filed by someone this fold cannot name, and
        // guessing would move the baseline for the wrong host.
        let ps = packets(
            r#"
- order: "2001-zzzz"
  title: claimed but not filed here
  events:
    - type: claimed
      host: yoga
"#,
        );
        assert!(!packet_filed_by(&ps[0], "yoga"));
    }
}

#[cfg(test)]
mod set_field_list_guard_tests {
    //! ORDER 1184-tj2q. set-field writes scalars; a list read as `<unset>` and
    //! replaced by a string makes the row match NO tag query, including the
    //! entries it already carried.
    use super::field_is_list;

    fn packet() -> serde_yaml::Value {
        serde_yaml::from_str(
            r#"
packet_id: r
order: "9999-tag"
status: ready
priority: p2
next_action: one line
capability_tags:
  - testing
  - fixtures
owned_files:
  - scripts/a.sh
"#,
        )
        .expect("fixture parses")
    }

    #[test]
    fn set_field_refuses_a_list_valued_field() {
        let p = packet();
        assert!(field_is_list(&p, "capability_tags"));
        assert!(field_is_list(&p, "owned_files"));
    }

    #[test]
    fn scalar_fields_are_not_refused() {
        // The negative control the row names: status, priority and long-form
        // prose keep today's behaviour, including 1151-td46's drop guard. A
        // guard that refused every field would stop the fleet.
        let p = packet();
        assert!(!field_is_list(&p, "status"));
        assert!(!field_is_list(&p, "priority"));
        assert!(!field_is_list(&p, "next_action"));
    }

    #[test]
    fn an_absent_field_is_not_a_list() {
        // An unset field must stay writable — refusing it would make set-field
        // unable to ADD a scalar field that does not exist yet.
        let p = packet();
        assert!(!field_is_list(&p, "verifiable_closure"));
    }
}

#[cfg(test)]
mod shell_spelling_tests_2387_x65b {
    use super::shell_spelling;

    #[test]
    fn unix_is_identity() {
        assert_eq!(shell_spelling(r"/a\b/c", false, false), r"/a\b/c");
    }

    #[test]
    fn windows_native_uses_forward_slashes() {
        assert_eq!(
            shell_spelling(r"C:/r\.cache\metrics\x.jsonl", true, false),
            "C:/r/.cache/metrics/x.jsonl"
        );
        assert_eq!(shell_spelling(r"/tmp\x.jsonl", true, false), "/tmp/x.jsonl");
    }

    #[test]
    fn msys_uses_the_shell_drive_form() {
        assert_eq!(
            shell_spelling(r"C:/r\.cache\metrics\x.jsonl", true, true),
            "/c/r/.cache/metrics/x.jsonl"
        );
        assert_eq!(shell_spelling(r"/tmp\x.jsonl", true, true), "/tmp/x.jsonl");
        assert_eq!(shell_spelling("D:", true, true), "/d/");
    }
}

#[cfg(test)]
mod printed_metrics_path_tests_2392_nuca {
    use super::printed_metrics_path;
    use std::path::Path;

    #[test]
    fn msys_spells_the_temp_dir_through_the_tmp_mount() {
        let tmp = Path::new(r"C:\Users\u\AppData\Local\Temp");
        assert_eq!(
            printed_metrics_path(&tmp.join("x.jsonl"), true, true, tmp),
            "/tmp/x.jsonl"
        );
    }

    #[test]
    fn native_windows_prints_the_real_dir_and_unix_is_unchanged() {
        let tmp = Path::new(r"C:\Users\u\AppData\Local\Temp");
        assert_eq!(
            printed_metrics_path(&tmp.join("x.jsonl"), true, false, tmp),
            "C:/Users/u/AppData/Local/Temp/x.jsonl"
        );
        assert_eq!(
            printed_metrics_path(Path::new("/tmp/x.jsonl"), false, false, Path::new("/tmp")),
            "/tmp/x.jsonl"
        );
    }

    #[test]
    fn a_checkout_path_is_not_mistaken_for_temp() {
        let tmp = Path::new(r"C:\Users\u\AppData\Local\Temp");
        assert_eq!(
            printed_metrics_path(Path::new(r"C:/r\.cache\metrics\x.jsonl"), true, true, tmp),
            "/c/r/.cache/metrics/x.jsonl"
        );
    }
}

#[cfg(test)]
mod status_detail_tests {
    use super::*;

    fn row(yaml: &str) -> serde_yaml::Value {
        serde_yaml::from_str(yaml).expect("test yaml parses")
    }

    #[test]
    fn prints_every_claim_field_and_names_absent_ones() {
        let p = row(
            "title: T\nowned_files: [a.rs, b.lua]\nunscoreable: |\n  why it cannot be scored\nexit_criteria:\n  - one\n",
        );
        let d = status_detail("1-abcd\tready\tslug", &p);
        assert!(d.starts_with("1-abcd\tready\tslug\n"), "{d}");
        assert!(d.contains("title:\n  T\n"), "{d}");
        assert!(d.contains("owned_files:\n  - a.rs\n  - b.lua\n"), "{d}");
        assert!(
            d.contains("unscoreable:\n  why it cannot be scored\n"),
            "{d}"
        );
        assert!(d.contains("exit_criteria:\n  - one\n"), "{d}");
        assert!(d.contains("verifiable_closure: (none)\n"), "{d}");
        assert!(d.contains("events (newest 0 of 0): (none)\n"), "{d}");
    }

    #[test]
    fn events_are_newest_first_and_capped_in_count() {
        let mut y = String::from("title: T\nevents:\n");
        for i in 0..7 {
            y.push_str(&format!(
                "  - {{type: note, ts: \"2026-11-2{i}T00:00:00Z\", host: h, summary: \"n{i}\"}}\n"
            ));
        }
        let d = status_detail("h", &row(&y));
        let first = d.find("n6").expect("newest shown");
        let second = d.find("n5").expect("second newest shown");
        assert!(first < second, "newest first: {d}");
        assert!(
            !d.contains(": n1\n") && !d.contains(": n0\n"),
            "older beyond the cap are not shown: {d}"
        );
        assert!(
            d.contains("events (newest 5 of 7):") && d.contains("(2 older event(s) not shown)"),
            "{d}"
        );
    }

    #[test]
    fn a_long_field_is_truncated_and_says_so() {
        let long = "x".repeat(DETAIL_FIELD_CAP + 50);
        let d = status_detail("h", &row(&format!("title: {long}\n")));
        assert!(d.contains("…[truncated at 1200 chars"), "{d}");
        assert!(!d.contains(&long), "the whole value is not printed");
    }
}
