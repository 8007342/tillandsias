#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2791-hz3c, order:2788-ttv7, order:2790-nnae, order:977-448j, order:976-kk6x
-- @env TILLANDSIAS_GATE_DIFF_BASE PATH HOME TMPDIR
--
-- check-scorable-obligation-added.lua — refuse a NEWLY FILED packet that carries
-- nothing the centicolon scorer can read. Ported from the retired
-- scripts/check-scorable-obligation-added.sh: stage 1 (2788-ttv7) proved the two
-- byte-identical on stdout, stderr and exit code over 17 scenarios, on Linux and
-- on msys; stage 2 (2790-nnae) repointed every caller and deleted the .sh. Its
-- rationale is carried VERBATIM, in source order, in the section at the end of
-- this header ("RATIONALE CARRIED FROM THE RETIRED .sh"); where it names bash
-- idioms (mapfile, awk, `|| true`) it describes the code the Lua replicates.
--
-- SAME GRAMMAR, stdout one line, exit code as the .sh:
--   skip:no-new-packets                                  0
--   ok:scorable-obligations:<n> checked                  0
--   violation:scorable-obligation-parse-failure:<n>      1
--   violation:scorable-obligation-missing:<n>            1
-- plus, where the .sh had none (2768-ys8s): git that could not run refuses
--   refused:scorable-obligation:git-could-not-run        1
--   refused:scorable-obligation:base-unresolvable:<base> 1   (2791-hz3c)
-- The .sh's `|| true` read a git that never started as "no new packets".
--
-- THE BLOCK PARSER replicates _BLOCK_AWK rule by rule, in order, including the
-- state awk leaves UNINITIALISED: a packet_id reached without a list-item line
-- keeps the previous row's first/buf/unscoreable, and unscoreable starts as ""
-- (which no scorable case matches), exactly as in awk.
--
-- Usage: tillandsias-plan script run scripts/lua/check-scorable-obligation-added.lua [-- <base-ref>]
--
-- ── RATIONALE CARRIED FROM THE RETIRED .sh (2790-nnae), in source order ──────
--
-- check-scorable-obligation-added.sh — refuse a NEWLY FILED packet that carries
-- nothing the centicolon scorer can read, and refuse it as a GATE rather than
-- asking politely.
--
-- WHY "HARD" IS THE WHOLE POINT. The operator's ruling was "require it hard
-- going forward", and the fleet already has the evidence for why a soft version
-- is the same as none: the daily-maintenance marker existed only as prose from
-- 2026-08-13 to 08-17, so "did the gate run" had no answer at all, and the
-- cheapest way to satisfy it was to skip it.
--
-- WHAT IS ALREADY ENFORCED, so this does not duplicate it:
-- check-declared-closures-added.sh (885-92iu) refuses a new packet whose
-- `verifiable_closure` NAMES a litmus test that cannot run — unresolvable or
-- unbound. What it never asks is whether a closure exists AT ALL. A new packet
-- with no closure, or with a closure that is pure prose, passes that gate
-- silently, and is exactly the row rung 4 could not score.
--
-- MEASURED (977-3dee, same day): of 563 packets, 112 carry a verifiable_closure
-- and only 25 name a litmus test. Retroactive coverage came to 2.6%. That is the
-- standing debt this gate must NOT red — a gate that reds the trunk on day one
-- gets switched off, which is the failure the sibling packet is about. So the
-- scope is NEW rows only.
--
-- WHAT COUNTS AS SCORABLE. Any of:
--   * a `verifiable_closure` naming a `litmus:<test>` — the pin rung 4 used;
--   * a closure naming a `scripts/<name>.sh` — a script verdict is as
--     mechanical as a litmus test, and refusing it would push an honest author
--     toward a dishonest `unscoreable:`. ADDED after this gate refused the very
--     first real packet filed through it (994-8r3w), whose closure names a
--     script; the refusal was correct about the letter and wrong about the
--     intent, and a gate that makes the honest path harder than the escape
--     hatch is worse than no gate;
--   * a closure naming a `cargo test` invocation — same argument as the
--     script form, and ADDED for the same reason it was (1033-ev5r). This gate
--     refused a packet whose closure was
--     `cargo test -p tillandsias-headless --test vsock_listener_e2e ... passes`.
--     That verdict is as mechanical as a script's: it is a command with an exit
--     code, runnable by anyone, and a reader can check it without asking the
--     author what they meant. The author's available moves under the old
--     grammar were to invent a `scripts/` wrapper that does nothing but shell
--     out to cargo, or to write `unscoreable:` about a row that is plainly
--     scorable. Both are worse records than the cargo line. This is the
--     994-8r3w lesson recurring in a second dialect, which is itself the
--     argument for stating the PRINCIPLE — a closure is scorable when it names
--     something mechanically checkable — rather than accumulating a list of
--     blessed prefixes;
--   * an explicit `unscoreable: <reason>` — a STATED refusal.
--
-- THE SECOND IS NOT A LOOPHOLE, IT IS THE POINT. Some rows genuinely close by
-- other means: a measurement, a script verdict, an operator decision. Demanding
-- a litmus test of all of them would make the gate unsatisfiable, and an
-- unsatisfiable gate is switched off. What this refuses is SILENCE — a row that
-- says nothing about how it could ever be scored. A stated reason is auditable
-- and greppable; an omission is neither.
--
-- THE QUESTION IS ABOUT THE FOLDED PACKET, NOT ONE FRAGMENT'S BYTES (1071-adhj).
--
-- This gate used to judge each added fragment alone, and that FORCED the repair
-- the ledger convention forbids. Filing a packet without an obligation reds the
-- push; the author fixes it by adding a correction fragment; the push now
-- carries the declaration AND the correction, and this gate still refused,
-- because the declaring fragment's own bytes still lacked the block. The only
-- way through was to amend the append-only fragment in place — and two hosts
-- doing that to the same file on 2026-09-05 produced duplicate `unscoreable:`
-- keys, unparseable fragments, and three events orphaned from their packet:
--
--   blocked:all-fragments-intact:2 damaged
--   blocked:fragment-events-land:3 event(s) attached to no packet
--
-- Neither host was careless. Both checked trunk first, and trunk is the view
-- 1034-whsp measured as hours stale for a platform host, so an in-place
-- amendment by a second party is a race neither party can observe.
--
-- THE FOLD NEEDS NO PLAN BINARY, and that is the part worth stating rather than
-- assuming. A scorable obligation is MONOTONE under the ledger's G-Set union:
-- once any fragment declares one for a packet, the folded packet has one, and
-- nothing can take it away. So the fold for THIS predicate is a union scan, not
-- a ledger reconstruction. The packet feared this gate would have to shell out
-- to `tillandsias-plan` and then either BLOCK every host that has not built or
-- pass silently when it could not run — 1024-c3h3 exactly. It does neither.
--
-- MEASURED on this repo, 2026-09-05: one awk pass over 585 fragments plus the
-- 63,445-line base costs 36ms. The second pass runs ONLY when the first found a
-- packet without an obligation in its own bytes, which is the uncommon case.
-- This is still a sub-second refusal with no built artifact in its path.
--
-- BOTH PASSES USE ONE GRAMMAR, deliberately: the same awk block-splitter and the
-- same `_scorable_p` predicate decide "is this scorable" in the declaring
-- fragment and in the correction. Two spellings of the rule would let a
-- correction satisfy the gate with a closure the declaration could not use.
--
-- Grammar (one line on stdout, nothing else):
--   ^(ok:scorable-obligations:[0-9]+ checked|violation:scorable-obligation-missing:[0-9]+|violation:scorable-obligation-parse-failure:[0-9]+|skip:no-new-packets)$
--   [ … code … ]
-- Fragments ADDED versus the base, plus wholly untracked ones — new debt only.
--
-- NOT `mapfile` (761-g36m): it is bash-4-only and macOS ships bash 3.2, so a
-- shared gate that used it would refuse to run on one host and pass vacuously
-- there — a gate that cannot execute is indistinguishable from one that found
-- nothing.
-- THREE SOURCES, AND THE THIRD IS NOT OPTIONAL (order 1101-b5rc). A fragment
-- passes through three git states on its way to a push — untracked, staged,
-- committed — and the first two sources cover only the first and third.
-- `--diff-filter=A BASE...HEAD` is committed-only, and `ls-files --others`
-- excludes the index by definition, so a STAGED path was in neither set and
-- this gate could not see it.
--
-- THE DANGEROUS VERDICT WAS NOT `skip:`. `skip:no-new-packets` appears only
-- when nothing else is new. MEASURED on lenovinha 2026-09-06 with one
-- committed valid row and one staged row carrying no obligation at all:
--
--   untracked                          -> refused, correctly
--   staged, same bytes                 -> skip:no-new-packets
--   committed-valid + staged-violating -> ok:scorable-obligations:1 checked
--
-- An affirmative pass with a real count, on a tree holding exactly the row this
-- gate exists to reject. The discriminator was `git add` and nothing else.
--
-- The four sibling guards that share this enumeration
-- (check-added-fragments-parse, check-arrival-routing,
-- check-declared-closures-added, check-fragment-closure-evidence-added)
-- ALREADY carry the --cached source and were measured seeing the staged row;
-- this gate was the only one blind. Keep the three sources together.
--   [ … code … ]
-- ONE block-splitter, used for the declaring fragment AND for the fold. Two
-- copies would drift, and a correction could then satisfy the gate with a
-- closure the declaration was refused for.
--
-- IT IS CHANNEL-AWARE, and that is order 1093-hzhi. A `- packet_id:` line is
-- written at the SAME indent under `packets:` and under `events:`, so splitting
-- on the indent alone counted an events entry as a packet row. A fragment
-- carrying a new packet AND a note about an existing one — the two-channel
-- shape plan/index.d/README.md documents — was therefore refused with a
-- violation naming a packet that is not declared in the file. That false
-- refusal was not merely noise: its obvious remedy is to add `unscoreable:` to
-- the named packet, an in-place edit of a LANDED fragment, which is the exact
-- operation the 2026-09-05 collision forbids. It steered authors toward the one
-- repair the tree has already learned is destructive, and macuahuitl hit it the
-- same night and split a closure fragment instead — which then tripped
-- check-fragment-closure-evidence-added, because that guard wants the rung and
-- its evidence in ONE file. The workaround for this guard is a violation of
-- that one.
--
-- THE DECLARING CHANNELS ARE AN ALLOWLIST, and it has two members for a
-- reason. Fragments declare under `packets:`; the base index declares under
-- `plan_index:` and has NO top-level `packets:` key at all. An allowlist of
-- `packets` alone would silently find zero rows in plan/index.yaml and break
-- PASS 2 — the monotone fold 1071-adhj added — reintroducing the false refusal
-- that packet exists to prevent. An unknown channel is SKIPPED rather than
-- assumed to declare: both passes then under-count, and under-counting here
-- produces a loud refusal, never a silent pass.
--
-- `channel` and `indecl` reset per FILE. awk carries variables across operands,
-- and the fold scans every fragment plus the base in one invocation, so without
-- the FNR reset a fragment with no top-level key would inherit the previous
-- file'"'"'s channel.
--   [ … code … ]
-- A ROW STARTS AT THE LIST MARKER, NOT AT `packet_id:`, and that is
-- field-order independence rather than tidiness. Splitting on
-- `- packet_id:` assumes packet_id is the FIRST key of the row. It is
-- in every fragment, and it is NOT in plan/index.yaml, where rows are
-- written `- order: 873-vgyg` with `packet_id:` a line below. Those
-- rows were invisible to the splitter, and the ids only ever appeared
-- because their EVENTS entries elsewhere happened to be counted —
-- which is the very miscount 1093-hzhi removes. Fixing one without the
-- other would take two real packets out of the fold.
--
-- Packet rows sit at 2 spaces (fragments) or 4 (the base index).
-- Everything nested inside a row — its events, its exit_criteria — is
-- deeper, so anchoring to those two depths keeps the block boundary
-- exactly at the row.
-- A ROW IS A LIST ITEM WHOSE FIRST KEY IS packet_id OR order — NOT any
-- dash at a given depth. ORDER 1331-884p.
--
-- This matched /^  - |^    - /, i.e. ANY list item at 2 or 4 spaces. A
-- capability_tags entry and an owned_files entry sit at exactly those
-- depths, so a nested item RESET THE ROW mid-record: pid, first and
-- unscoreable were cleared together and everything after it — including
-- the verifiable_closure — was never captured.
--
-- MEASURED on macneo 2026-09-21: 142 of 1,450 fragments in plan/index.d
-- contained at least one packet whose closure this pass could not read.
-- The failure was SILENT, which is the serious half: an unparsed row
-- emitted no usable record, fell to the deferred path below (1071-adhj)
-- and PASSED, and a deferral is indistinguishable from a satisfied
-- obligation. The loud half was wrong in the other direction — when the
-- id happened to survive, the refusal read "carries no scorable
-- obligation" about a file that carried one, which cost five wrong
-- repairs before the awk was instrumented.
--
-- Both documented row forms start with one of these two keys: fragments
-- write `- packet_id: x`, and plan/index.yaml writes `- order: 873-vgyg`
-- with packet_id a line below (the reason the id rule keeps its optional
-- dash). A nested value item (`- plan`, `- scripts/foo.sh`) has no key
-- and cannot match.
-- THE DEPTH ANCHOR STAYS, BOUNDED. Dropping it entirely re-created
-- this very defect out of documentation: plan/index.yaml carries a
-- `- packet_id: ...` line at indent 14 INSIDE A BLOCK SCALAR, as prose
-- explaining how a repair fragment works. An unanchored marker mints a
-- PHANTOM packet there, whose id is the trailing comment last word, and
-- the real row loses its closure to it — record count 1167 against 1166.
-- Rows live at 0, 2 or 4 (flat fragments, nested fragments, the base
-- index); nothing legitimate is deeper, so deep prose is out of reach.
-- Found by the forge adversarial check against this branch.
-- NO APOSTROPHES ANYWHERE ABOVE: this awk program is a single-quoted
-- shell string and one would end it (see the \047 note further down).
--   [ … code … ]
-- Then take the id from wherever in the row it appears — ON the marker
-- line (`- packet_id: x`, every fragment and most base rows) or on a
-- later line of the same row (`- order: ...` then `packet_id: x`).
-- The optional dash is what makes the two forms one case.
--   [ … code … ]
-- An `unscoreable:` FIELD is a stated refusal and is scorable by itself.
--   [ … code … ]
-- verifiable_closure, block-scalar or inline.
--   [ … code … ]
-- THE INLINE FORM IS UNQUOTED BEFORE IT IS MATCHED. The patterns in
-- _scorable_p are ANCHORED to the first character (scripts/*.sh*,
-- litmus:*, cargo test*), so a closure written as a double-quoted YAML
-- scalar began with a quote character and matched nothing. A plainly
-- scorable row was refused for its QUOTING, and the same words written
-- as a block scalar passed. Measured on lenovinha while filing
-- 1137-dzzu, whose closure names two scripts and was refused anyway.
--
-- This is the 994-8r3w lesson in a third dialect: the verdict was
-- correct about the letter and wrong about the intent, and the moves
-- available to the filer were to learn an undocumented formatting rule
-- or to write unscoreable: about a plainly scorable row. Both are worse
-- records than the closure being filed.
--
-- ONLY A MATCHED PAIR IS STRIPPED, and only from the ends. A closure
-- that legitimately contains a quote keeps it, and a lone leading quote
-- is left alone rather than guessed at. NOTE \047 is the single quote,
-- which cannot appear literally inside this single-quoted awk program.
--   [ … code … ]
-- An EMPTY closure stays empty and stays refused: a bare pair of
-- quotes unquotes to nothing, which is silence, which is what
-- this gate exists to refuse. Stripping must never turn an empty
-- scalar into a pass.
--   [ … code … ]
-- Any other key at field depth ends the block scalar.
--   [ … code … ]
-- ONE scorability predicate, same reason. See the header for why each form
-- counts; the list is a grammar, not a set of blessed prefixes.
--   [ … code … ]
-- ── PASS 1: the fragments this push ADDS ────────────────────────────────────
--   [ … code … ]
-- Only fragments that DEFINE packets. An events-only fragment adds no
-- obligation and must not be demanded of.
--   [ … code … ]
-- `body` is the closure's FIRST LINE, not the whole packet, and the
-- patterns are ANCHORED to it. See the header for why (1036-w2kd).
--   [ … code … ]
-- SCORABLE. Now the SECOND question, which is a different one:
-- is the score it will produce COMPARABLE with the previous run?
-- A row that tombstones an obligation changes the denominator
-- scope, which math-foundations.yaml names as leaving the band
-- where centicolon_function is monotone (rung 3 returns
-- Regime::Broken for exactly this).
--
-- THIS IS NOT A VIOLATION AND MUST NOT BE ONE. Tombstoning is
-- legitimate — the operator's rule at proximity.yaml:47 requires
-- it when a requirement's meaning changes. What would be wrong is
-- letting the resulting score be read as comparable. So it is
-- NAMED, loudly, and the gate still passes.
-- 1036-jamx: the DECLARATIVE forms only. A bare `tombstone`
-- substring also matches prose REFERRING to this mechanism —
-- "the tombstone/regime scan still needs" tripped it — which is
-- the same defect the scorable patterns above were just anchored
-- to fix, in this script's sibling arm. The signal stays prose
-- because the fixture's contract is prose (`notes: this row will
-- tombstone req-old`), so it is narrowed to verb forms rather
-- than moved to a field, which would change another packet's
-- design unilaterally.
--   [ … code … ]
-- NOT in this fragment's bytes. That is not yet a verdict: the
-- obligation may live in a correction fragment (1071-adhj). Defer.
-- Carry WHAT THE PARSER CAPTURED (`body`, the closure's first
-- line) into the deferral. The witness below must fire only when
-- the parser captured NOTHING — a row whose closure was read and
-- is merely prose is correctly told it carries no SCORABLE
-- obligation, and calling that a parse failure would be a second
-- message that describes the parser instead of the file.
--   [ … code … ]
-- ── PASS 2: the FOLD, and only when pass 1 left a question open ─────────────
-- A scorable obligation is monotone under the G-Set union, so scanning every
-- fragment for one is the fold for this predicate. No plan binary, no built
-- artifact, and it runs only in the uncommon case. Measured at 36ms over 585
-- fragments plus the base.
-- BUILD THE FILE LIST DEFENSIVELY. awk treats a missing operand as FATAL and
-- then emits NOTHING AT ALL — not even from the files it read before reaching
-- it. Measured: one readable fragment plus a non-existent plan/index.yaml
-- produced zero output and rc 2. A `2>/dev/null` on the awk hides that
-- completely, and the guard would silently fall back to its old per-fragment
-- behaviour on any tree without a base index — refusing packets a correction
-- had in fact repaired. That is a FALSE VIOLATION rather than a false pass, so
-- it would have been found eventually; it would have been found by an author
-- being told to edit an append-only fragment in place, which is the exact
-- harm this packet exists to stop.
--   [ … code … ]
-- ── THE WITNESS: does the row's OWN TEXT carry what the parser did not read? ─
-- ORDER 1331-884p. The refusal "carries no scorable obligation" describes what
-- this script PARSED and asserts it about the FILE. When the two disagree the
-- message is confidently wrong, it names an actionable remedy that is already
-- present, and the reader spends their repairs on the file instead of the
-- parser. Measured cost: five wrong repairs on 1330-j5is (the field's spelling,
-- its block-scalar form, the row's indentation, staleness of the staged blob,
-- and a known-good control copied verbatim) before anyone instrumented the awk.
--
-- So before EITHER verdict — the loud one or the silent deferral — re-read the
-- row out of the file with an INDEPENDENT reader. If the field is there and the
-- parser did not capture it, that is a PARSE FAILURE of this script, and it is
-- reported as one, naming the file and the line it could not parse. It is never
-- reported as a property of the row.
--   [ … code … ]
-- AN EMPTY QUOTED SCALAR IS NOT AN OBLIGATION. `verifiable_closure: ""`
-- unquotes to nothing, which the parser deliberately keeps empty and
-- keeps refused. The parser read it correctly, so this is a silent row
-- and NOT a parse failure — witnessing it would turn a correct refusal
-- into a false accusation against the checker itself.
--   [ … code … ]
-- ── ADJUDICATE what pass 1 deferred ─────────────────────────────────────────
--   [ … code … ]
-- The field IS in the row. This script failed to read it. Say THAT.
--   [ … code … ]
-- NAME THE NEW-TEST CASE AND ITS EXIT. A packet whose DELIVERABLE IS
-- THE TEST is refused from BOTH sides and neither message said so: this
-- guard refuses it for naming no litmus, and if the filer then names the
-- one the packet will write, check-declared-closures-added.sh refuses it
-- for naming a test nothing defines (885-92iu) and build.sh exits 1. The
-- attractive wrong turn is to declare the pin and let it dangle, which
-- is 1068-cxmf's standing defect, already four instances deep. Measured
-- 2026-09-12 filing 1130-i6xj: both refusals, in succession, same row.
-- The bind is INTENDED; only the silence about the exit was not
-- (1136-n8sh).
--   [ … code … ]
-- MORE SPECIFIC THAN "missing", and reported INSTEAD of it: a row this
-- script could not parse has not been judged, so calling it unscored would
-- be an assertion about a file nobody read.

local cp = require "common.proc"
-- log.raw ends each write with its own newline; strip ours so stderr matches the .sh byte for byte.
local function err(s) log.raw((s:gsub("\n$", ""))) end

-- `-- --dump-records <file>...` is a TEST SEAM (2790-nnae), not a verdict: it
-- prints the block parser's records for each named file, parsed one file at a
-- time as the .sh's awk was, and judges nothing. One line per record:
-- test-scorable-obligation-splitter.lua reads it to pin the splitter itself.
-- `-- --dump-records-from <list>` reads the file names from <list> (repo-relative,
-- one per line) instead of argv: the live-ledger pass names ~3,800 files, and on
-- native Windows that argv fails to spawn ("filename or extension is too long",
-- os error 206; doris, msys 2026-12-11).
-- test-scorable-obligation-splitter.lua reads it to pin the splitter itself.
local DUMP = (arg or {})[1] == "--dump-records" or (arg or {})[1] == "--dump-records-from"
local BASE = (not DUMP) and (arg or {})[1] or nil
if BASE == nil or BASE == "" then BASE = env.get("TILLANDSIAS_GATE_DIFF_BASE") end
if BASE == nil or BASE == "" then BASE = "origin/linux-next" end

local function git(...)
    local r = cp.run{ argv = { "git", ... }, timeout_ms = 120000 }
    if r.outcome == "could-not-run" then
        err("  why: git " .. table.concat({ ... }, " ") .. " could not run (" .. tostring(r.why) .. "), so no added fragment was judged\n")
        err("  remedy: make git runnable here and re-run; this is not 'no new packets'\n")
        verdict.emit("refused:scorable-obligation:git-could-not-run", 1)
    end
    -- "failed" contributes nothing, as the .sh's `|| true` did; the second value says why.
    if r.outcome == "ran" then return r.stdout or "" end
    return "", text.lines(text.trim(r.stderr or ""))[1] or "git gave no reason"
end

-- ── changed: added vs BASE...HEAD, staged-added, untracked; sort -u ─────────
local changed = {}
if not DUMP then
local seen = {}
-- 2791-hz3c: a base that is missing, or shares no history with HEAD, is not "no new packets".
local since_base, why = git("diff", "--name-only", "--diff-filter=A", BASE .. "...HEAD", "--", "plan/index.d/")
if why then
    err("  why: the fragments this branch adds are read against " .. BASE .. ", and git cannot compare with it, so none was judged\n")
    err("  git: " .. why .. "\n")
    err("  remedy: fetch that ref (git fetch origin), or name another with TILLANDSIAS_GATE_DIFF_BASE\n")
    verdict.emit("refused:scorable-obligation:base-unresolvable:" .. BASE, 1)
end
for _, out in ipairs({
    since_base,
    git("diff", "--name-only", "--cached", "--diff-filter=A", "--", "plan/index.d/"),
    git("ls-files", "--others", "--exclude-standard", "--", "plan/index.d/"),
}) do
    for l in out:gmatch("[^\n]+") do
        if not seen[l] then seen[l] = true; changed[#changed + 1] = l end
    end
end
table.sort(changed)
if #changed == 0 then verdict.emit("skip:no-new-packets", 0) end
end

-- ── the block parser (_BLOCK_AWK) ──────────────────────────────────────────
local function last_field(s)
    local last
    for w in s:gmatch("[^ \t]+") do last = w end
    return last or ""
end
local function is_item_start(l)
    -- ^( {0,4})-[ \t]+(packet_id|order):[ \t]*[^ \t]
    local sp, rest = l:match("^( *)%-[ \t]+(.*)$")
    if not sp or #sp > 4 then return false end
    local key, after = rest:match("^(%a[%w_]*):(.*)$")
    if key ~= "packet_id" and key ~= "order" then return false end
    return after:match("^[ \t]*[^ \t]") ~= nil
end
local function is_pid_line(l)
    -- ^[ \t]*-?[ \t]*packet_id:[ \t]*[^ \t]
    return l:match("^[ \t]*%-?[ \t]*packet_id:[ \t]*[^ \t]") ~= nil
end

-- blocks(files) -> list of { pid, unscoreable, first, buf }
local function blocks(files)
    local outl = {}
    local pid, channel, indecl, first, buf, uns, inclosure = "", "", false, "", "", "", false
    local function flush()
        if pid ~= "" then outl[#outl + 1] = { pid = pid, uns = uns, first = first, buf = buf } end
    end
    for _, f in ipairs(files) do
        flush(); pid = ""; channel = ""; indecl = false
        local data = fs.read(f) or ""
        if data ~= "" and data:sub(-1) ~= "\n" then data = data .. "\n" end
        for l in data:gmatch("([^\n]*)\n") do
            local skip = false
            local top = l:match("^([A-Za-z_][A-Za-z0-9_]*):[ \t]*$")
            if top then
                flush(); pid = ""
                channel = top
                indecl = (channel == "packets" or channel == "plan_index")
                skip = true
            end
            if not skip and not indecl then skip = true end
            if not skip then
                if is_item_start(l) then
                    flush(); pid = ""; first = ""; buf = ""; uns = "no"; inclosure = false
                end
                if is_pid_line(l) and pid == "" then pid = last_field(l) end
                if pid == "" then skip = true end
            end
            if not skip then
                buf = buf .. " " .. l
                if l:match("^[ \t]*unscoreable:[ \t]*[^ \t]") then
                    uns = "yes"; inclosure = false
                elseif l:match("^[ \t]*verifiable_closure:[ \t]*[|>]") then
                    inclosure = true
                elseif l:match("^[ \t]*verifiable_closure:[ \t]*[^ \t|>]") then
                    if first == "" then
                        local line = l:gsub("^[ \t]*verifiable_closure:[ \t]*", ""):gsub("[ \t]+$", "")
                        if (#line >= 2 and line:match('^".*"$')) or (#line >= 2 and line:match("^'.*'$")) then
                            line = line:sub(2, -2)
                        end
                        if line ~= "" then first = line end
                    end
                    inclosure = false
                elseif l:match("^[ \t]*[a-z_]+:[ \t]") or l:match("^[ \t]*[a-z_]+:$") then
                    inclosure = false
                elseif inclosure then
                    if first == "" then
                        local line = l:gsub("^[ \t]+", ""):gsub("[ \t]+$", "")
                        if line ~= "" then first = line end
                    end
                end
            end
        end
    end
    flush()
    return outl
end

if DUMP then
    local files = {}
    if arg[1] == "--dump-records-from" then
        local list = arg[2] and fs.read(arg[2])
        if not list then verdict.emit("refused:scorable-obligation-records:list-unreadable:" .. tostring(arg[2]), 2) end
        for l in (list:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then files[#files + 1] = l end end
    else
        for i = 2, #arg do files[#files + 1] = arg[i] end
    end
    local n = 0
    for _, f in ipairs(files) do
        for _, b in ipairs(blocks({ f })) do
            n = n + 1
            out.line(f .. "\30" .. b.pid .. "\31" .. b.uns .. "\31" .. b.first)
        end
    end
    verdict.emit("ok:scorable-obligation-records:" .. n, 0)
end

-- _scorable_p: the .sh's case patterns over "<unscoreable>:<first>", as globs.
local SCORABLE = { "yes:*", "no:litmus:*", "no:scripts/*.sh*", "no:bash scripts/*.sh*", "no:sh scripts/*.sh*",
    "no:cargo test*", "no:cargo run*", "no:./build.sh*", "no:bash ./build.sh*" }
local GLOBS = {}
for i, g in ipairs(SCORABLE) do
    GLOBS[i] = "^" .. g:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*") .. "$"
end
local function scorable(u, body)
    local s = u .. ":" .. body
    for _, p in ipairs(GLOBS) do if s:find(p) then return true end end
    return false
end
local function tombstones(whole)
    for _, w in ipairs({ "tombstones", "tombstoning", "will tombstone", "tombstone:" }) do
        if whole:find(w, 1, true) then return true end
    end
    return false
end

local checked, regime_broken, rdetail = 0, 0, ""
local pending = {}
for _, f in ipairs(changed) do
    local data = fs.exists(f) and fs.read(f) or nil
    if data and ("\n" .. data):find("\npackets:") then
        for _, b in ipairs(blocks({ f })) do
            checked = checked + 1
            if scorable(b.uns, b.first) then
                if tombstones(b.buf) then
                    regime_broken = regime_broken + 1
                    rdetail = rdetail .. "  " .. f .. ": packet '" .. b.pid .. "' tombstones an obligation — its score is OUTSIDE the monotone regime and must not be compared with the previous run (977-448j)\n"
                end
            else
                pending[#pending + 1] = { pid = b.pid, f = f, body = b.first }
            end
        end
    end
end

-- The fold: a pending row whose packet is scorable anywhere in the ledger.
local satisfied = {}
if #pending > 0 then
    local fold = {}
    local names = fs.list("plan/index.d") or {}
    table.sort(names)
    for _, n in ipairs(names) do
        if n:match("%.yaml$") then fold[#fold + 1] = "plan/index.d/" .. n end
    end
    if fs.exists("plan/index.yaml") then fold[#fold + 1] = "plan/index.yaml" end
    for _, b in ipairs(blocks(fold)) do
        if scorable(b.uns, b.first) then satisfied[b.pid] = true end
    end
end

-- _row_obligation_line: the parse-failure witness, "<line>:<field>" or nil.
local function split_ws(s)
    local t, i = {}, 1
    while true do
        local a, b = s:find("[ \t]+", i)
        if not a then t[#t + 1] = s:sub(i); break end
        t[#t + 1] = s:sub(i, a - 1)
        i = b + 1
    end
    return t
end
local function row_obligation_line(f, want)
    local data = fs.read(f) or ""
    if data ~= "" and data:sub(-1) ~= "\n" then data = data .. "\n" end
    local inrow, nr = false, 0
    for l in data:gmatch("([^\n]*)\n") do
        nr = nr + 1
        if l:match("^  %- packet_id:") or l:match("^  %- order:") or l:match("^    %- packet_id:") or l:match("^    %- order:") then
            inrow = false
        end
        if l:match("^[ \t]*%-?[ \t]*packet_id:[ \t]*") then
            local F = split_ws(l)
            if F[#F] == want then inrow = true end
        end
        if inrow then
            local field, rest = l:match("^[ \t]*(verifiable_closure):(.*)$")
            if not field then field, rest = l:match("^[ \t]*(unscoreable):(.*)$") end
            if field then
                local empty = rest:match('^[ \t]*$') or rest:match('^[ \t]*""[ \t]*$') or rest:match("^[ \t]*''[ \t]*$")
                if not empty and rest:match("^[ \t]*[^ \t]") then return nr .. ":" .. field end
            end
        end
    end
    return nil
end

local violations, parse_failures, corrected = 0, 0, 0
local detail, pdetail, cdetail = "", "", ""
for _, p in ipairs(pending) do
    local witness = nil
    if p.body == "" then witness = row_obligation_line(p.f, p.pid) end
    if witness then
        parse_failures = parse_failures + 1
        local ln, field = witness:match("^(%d+):(.*)$")
        pdetail = pdetail .. "  " .. p.f .. ":" .. ln .. ": packet '" .. p.pid .. "' carries '" .. field .. "' at that line and this checker did not parse it — the row was NOT evaluated. This is a defect in scripts/lua/check-scorable-obligation-added.lua, not in the fragment: do not edit the fragment to satisfy it (1331-884p)\n"
    elseif satisfied[p.pid] then
        corrected = corrected + 1
        cdetail = cdetail .. "  " .. p.f .. ": packet '" .. p.pid .. "' has no obligation in its own bytes; another fragment or the base index supplies one — accepted on the FOLDED packet (1071-adhj)\n"
    else
        violations = violations + 1
        detail = detail .. "  " .. p.f .. ": packet '" .. p.pid .. "' carries no scorable obligation — add a verifiable_closure naming a litmus:<test>, or an explicit 'unscoreable: <reason>' (977-448j). IF THIS PACKET'S DELIVERABLE IS THE TEST ITSELF, pinning a name nothing defines yet will be refused by 885-92iu — use 'unscoreable: unpinnable-until-the-guard-exists', name the future litmus filename in it, and write that litmus in the same commit as the thing it tests (1136-n8sh)\n"
    end
end

if checked == 0 then verdict.emit("skip:no-new-packets", 0) end
if parse_failures > 0 then
    err(pdetail)
    err("  The obligation is IN the fragment at the line named above.\n")
    err("  A row this checker cannot parse must never pass by deferral, and\n")
    err("  must never be reported as a row that says nothing (1331-884p).\n")
    err("  why: " .. parse_failures .. " added plan fragment(s) could not be parsed, so their scoring obligation was never judged\n")
    err("  remedy: fix the YAML at the line named above so the fragment parses, then re-run\n")
    verdict.emit("violation:scorable-obligation-parse-failure:" .. parse_failures, 1)
end
if violations > 0 then
    err(detail)
    err("  A new row that says nothing about how it could be scored is the row\n")
    err("  rung 4 could not backfill. State the pin, or state why there is none.\n")
    err("  why: " .. violations .. " new row(s) say nothing about how they could be scored\n")
    err("  remedy: give each row named above its pin (a litmus or fixture that scores it), or, only when none can exist, unscoreable: <the reason>\n")
    verdict.emit("violation:scorable-obligation-missing:" .. violations, 1)
end
if corrected > 0 then
    err(cdetail)
    err("note:scorable-obligation-by-correction:" .. corrected .. "\n")
end
if regime_broken > 0 then
    err(rdetail)
    err("note:scorable-obligation-regime-broken:" .. regime_broken .. "\n")
end
verdict.emit("ok:scorable-obligations:" .. checked .. " checked", 0)
