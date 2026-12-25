#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN
-- @trace spec:ci-release, order:831-ezea, order:1500-gu5r, order:2650-jz8m
--
-- check-carry-forward.lua — name the packets a cycle picked up and put back
-- down without saying what to do next. Ported from scripts/check-carry-forward.sh
-- (2650-jz8m): the same single stdout verdict and the same stderr advisory.
--
-- THE DEFECT (831-ezea). The only blocking exit condition the work loop
-- enforces is FILING a row; nothing requires a cycle that touched a packet and
-- left it open to leave it resumable. `next_action` is the carry-forward
-- artifact (plan/schema.yaml), read by answer.rs `next_action_snippet` for the
-- `next:` line of every `plan next` row; without it the reader falls through to
-- the packet's own title, and the next cycle replays instead of resuming.
--
-- CLOSURES ARE EXEMPT: a note on a terminal row is a dead letter no selector
-- reads again, and without the exemption the rule would be met with filler.
--
-- ADVISORY, NOT A GATE, with a number attached. Measured 2026-08-19: 17 of 367
-- ready rows (4.6%) carried a packet-level next_action. A refusal at that
-- adoption would reject nearly every fragment the fleet writes, and a gate
-- switched off within a day reads as coverage (699-dycj). PROMOTION BAR: make
-- the `advisory:` exit 1 when ready-row adoption is >= 40% AND the gap ratio
-- this prints sits near zero over a week of fresh fragments.
--
-- THE CHECK ITSELF lives in the plan binary (`carry-forward-check`, batched as
-- `carry-forward-check-batch` since 1500-gu5r: one process for the directory
-- instead of 3,300+). That binary is resolved by plan-binary-probe.sh (704-zcgi,
-- by execution: 721-nyev), so TILLANDSIAS_PLAN_BIN pins it, independent of the
-- runner running this script. A binary that predates the subcommand is STALE
-- HOST STATE and skips loudly (702-68zj): a line grep cannot tell a
-- `next_action:` key from prose quoting one.
--
-- An UNREADABLE fragment is neither checked nor clean (787-f7dh): counted and
-- named on stderr, never a second red (check-fragment-status-loss.lua already
-- refuses that class).
--
-- GRAMMAR — exactly one line on stdout, exit 0 always, today:
--   ^(ok:carry-forward:[0-9]+ of [0-9]+ fragments|advisory:carry-forward:[0-9]+ of [0-9]+ fragments|skipped:carry-forward:(no-plan-binary|stale-plan-binary))$
-- `skipped:` is its own word: a pass that never ran never reports `ok`.
--
-- The root is this process's repository (TILLANDSIAS_REPO_ROOT when a fixture
-- points it at a scratch tree).
--
-- Usage: tillandsias-plan script run scripts/lua/check-carry-forward.lua

local FRAG_DIR = "plan/index.d"

local frags = {}
local names, ok = fs.list(FRAG_DIR)
if ok then
    for _, n in ipairs(names) do
        if n:sub(1, 1) ~= "." and n:sub(-5) == ".yaml" then frags[#frags + 1] = FRAG_DIR .. "/" .. n end
    end
end
table.sort(frags)
-- FAST PATH: a freshly compacted checkout has no fragments and costs no subprocess.
if #frags == 0 then verdict.emit("ok:carry-forward:0 of 0 fragments", 0) end

-- The POSIX shell for the probe: Git for Windows' bash on a native Windows
-- runner, else bash (2246-fkea, inlined: this runs from scratch copies).
local SH
do
    local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
    local ep = text.trim(r.stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then SH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    SH = SH or "bash"
end
local pr = proc.run{ argv = { SH, "-s" }, timeout_ms = 60000,
    stdin = '. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || exit 1\n'
        .. 'printf "%s" "$p"\n' }
local PLAN = text.trim(pr.stdout or "")
if pr.code ~= 0 or PLAN == "" then
    log.raw("  tillandsias-plan not built; the carry-forward pass did not run")
    verdict.emit("skipped:carry-forward:no-plan-binary", 0)
end

local caps = {}
do
    local c = proc.run{ argv = { PLAN, "capabilities" }, timeout_ms = 30000 }
    for _, l in ipairs(text.lines(c.stdout or "")) do caps[l] = true end
end
if not caps["carry-forward-check"] then
    log.raw("  note: " .. PLAN .. " predates carry-forward-check — pass SKIPPED (rebuild with 'cargo build --release -p tillandsias-plan')")
    verdict.emit("skipped:carry-forward:stale-plan-binary", 0)
end

local checked, gap_fragments, gap_packets, unparseable = 0, 0, 0, 0
local report = {}

if caps["carry-forward-check-batch"] then
    -- One process for the whole directory: `<path>\tparsed`, `<path>\tgap\t<id>`
    -- or `<path>\t(unreadable|unparseable)\t<rc>`, in argument order.
    local argv = { PLAN, "carry-forward-check-batch" }
    for _, f in ipairs(frags) do argv[#argv + 1] = f end
    local b = proc.run{ argv = argv, timeout_ms = 300000 }
    local seen = {}
    for _, l in ipairs(text.lines(b.stdout or "")) do
        local path, kind, rest = l:match("^([^\t]*)\t([^\t]*)\t?(.*)$")
        if path and path ~= "" then
            if kind == "parsed" then
                checked = checked + 1
            elseif kind == "gap" then
                if not seen[path] then seen[path] = true; gap_fragments = gap_fragments + 1 end
                gap_packets = gap_packets + 1
                report[#report + 1] = path .. ": " .. rest
            elseif kind == "unreadable" or kind == "unparseable" then
                unparseable = unparseable + 1
                log.raw("  note: " .. path .. " could not be read (exit " .. rest .. ") — its open packets are UNEXAMINED, not carried")
            end
        end
    end
else
    -- A binary without the batch subcommand: one call per fragment, its own status.
    for _, f in ipairs(frags) do
        local r = proc.run{ argv = { PLAN, "carry-forward-check", f }, timeout_ms = 60000 }
        if r.code ~= 0 then
            unparseable = unparseable + 1
            log.raw("  note: " .. f .. " could not be read (exit " .. tostring(r.code) .. ") — its open packets are UNEXAMINED, not carried")
        else
            checked = checked + 1
            local ids = {}
            for _, l in ipairs(text.lines(r.stdout or "")) do if l ~= "" then ids[#ids + 1] = l end end
            if #ids > 0 then
                gap_fragments = gap_fragments + 1
                gap_packets = gap_packets + #ids
                for _, id in ipairs(ids) do report[#report + 1] = f .. ": " .. id end
            end
        end
    end
end

if gap_fragments == 0 then
    verdict.emit("ok:carry-forward:0 of " .. checked .. " fragments", 0)
end

for _, line in ipairs(report) do
    log.raw("  advisory: " .. line .. " was touched and left OPEN with no next_action — the next cycle sees the packet's title as its next step")
end
log.raw("  CAUSE: the cycle recorded what it DID and not what comes next, so the packet is not resumable. plan/schema.yaml declares next_action; answer.rs next_action_snippet is its reader.")
log.raw("  REMEDY: tillandsias-plan set-field <id|order> next_action \"<first concrete command or edit>\" --reason \"carry-forward\"")
log.raw("          Use set-field, not a re-declaration under `packets:` — that channel is a G-Set and the fold discards the field (635-i6vm).")
log.raw("  EXEMPT: packets this fragment CLOSED. A carry-forward note on a terminal row is a dead letter no selector reads again.")
log.raw("  ADVISORY ONLY at " .. gap_packets .. " packet(s): next_action adoption is 4.6% of ready rows (17/367, measured 2026-08-19). Promotion bar is >= 40% — see the header of this file.")
verdict.emit("advisory:carry-forward:" .. gap_fragments .. " of " .. checked .. " fragments", 0)
