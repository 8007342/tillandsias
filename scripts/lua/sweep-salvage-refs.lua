#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_SALVAGE_ROOT TILLANDSIAS_SALVAGE_REMOTE TILLANDSIAS_CYCLE_STATE_DIR
-- @trace order:874-w2gc, order:1148-3439, order:1173-a5ng
--
-- sweep-salvage-refs.lua — the CONSUMER the salvage net was missing.
-- Ported from scripts/sweep-salvage-refs.sh (deleted with this port); the
-- verdict grammar is unchanged.
--
-- ORDER 874-w2gc. 872-c9nd/874-s8vf made pushing a dirty tree to
-- refs/heads/salvage/* work; nothing then LOOKED at those refs. A salvaged tree
-- nobody notices is prose-with-extra-steps. This sweep turns a salvage ref into
-- a durable record, so rescued work is visible in the plan.
--
-- RE-POINTED BY ORDER 1148-3439: --apply once appended events to packet
-- 874-s8vf, and once that packet was archived apply mode filed NOTHING while
-- report mode kept counting. The standing per-host files under
-- plan/salvage-refs.d/ are never archived, append-only, and need no plan binary.
--
-- What it does, in order:
--   1. `git ls-remote <remote> 'refs/heads/salvage/*'` — the ground truth.
--   2. A ref already NAMED (exact string) anywhere under plan/salvage-refs.d/
--      is "seen" and never re-filed.
--   3. With --apply, appends one line per UNSEEN ref to THIS host's
--      plan/salvage-refs.d/<host>.md (header on first use): first-seen UTC,
--      ref, sha, ancestry (which of linux-next/windows-next/osx-next/main
--      contain the sha, via origin/*, or `none`), and the salvage commit's
--      changed-file count against its parent (`-` without a parent). Report
--      mode never writes. scripts/lua/check-salvage-refs-ledger.lua gates the
--      ledger's grammar and reachability.
--
--   DELETION RULE (order 1173-a5ng) — DELETE NO SOONER THAN THE PASS AFTER THE
--   MARKER LANDED ON TRUNK, and never within one gate-duration of it. A gate
--   already running on an older snapshot has no marker in its copy of this
--   ledger, the ref is gone from origin, and the checker refuses it (measured on
--   yolanda 2026-09-13: marked 20:29Z, deleted 20:31Z, a land refused ~20:35Z).
--   THIS RULE IS A REDUCTION, NOT A GUARANTEE: the checker's trunk fallback is
--   what resolves the race; this rule shrinks the window it has to cover.
--
--   4. Reports the local overlap-refusals.jsonl (873-zcim): total, new since
--      the consumed cursor, and the newest line. --apply advances the cursor.
--      Host-local telemetry, reported for the coordinator, never written to a
--      ledger.
--
-- RETENTION: salvage refs are kept until a human or coordinator confirms the
-- content merged or consciously abandoned; deletion then needs
-- TILLANDSIAS_SALVAGE_DELETE_OK=1 past the pre-push guard. No time-based
-- reaping. A disposed ref gets a trailing ` deleted` marker BY HAND; this
-- script never removes or rewrites a line and never writes that marker.
--
-- Usage: tillandsias-plan script run scripts/lua/sweep-salvage-refs.lua -- [--apply]
--
-- Verdict grammar (last line):
--   ok:salvage-sweep:refs=<total>:new=<unseen>:filed=<lines-written>:refusals-new=<n>
--   fail:salvage-sweep:<reason>      (exit 1; no-root exits 2)
--
-- Seams (fixtures): TILLANDSIAS_SALVAGE_ROOT (repo root; also honoured by
-- check-salvage-refs-ledger.lua), TILLANDSIAS_SALVAGE_REMOTE (default origin),
-- TILLANDSIAS_CYCLE_STATE_DIR (shared with cycle-checkout-lock.sh).

local ROOT = env.get("TILLANDSIAS_SALVAGE_ROOT") or ""
if ROOT == "" then
    local t = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
    ROOT = (t.status == "exited" and t.code == 0) and text.trim(t.stdout or "") or ""
end
local probe = proc.run{ argv = { "test", "-d", ROOT }, timeout_ms = 10000 }
if ROOT == "" or probe.code ~= 0 then verdict.emit("fail:salvage-sweep:no-root", 2) end

local REMOTE = env.get("TILLANDSIAS_SALVAGE_REMOTE") or ""
if REMOTE == "" then REMOTE = "origin" end
local STATE_DIR = env.get("TILLANDSIAS_CYCLE_STATE_DIR") or ""
if STATE_DIR == "" then STATE_DIR = (env.get("HOME") or "") .. "/.cache/tillandsias" end
local REFUSALS = STATE_DIR .. "/overlap-refusals.jsonl"
local CURSOR = STATE_DIR .. "/overlap-refusals.cursor"
local LEDGER_DIR = "plan/salvage-refs.d"
local BRANCHES = { "linux-next", "windows-next", "osx-next", "main" }
local APPLY = arg[1] == "--apply"

local function run(argv, stdin)
    return proc.run{ argv = argv, cwd = ROOT, stdin = stdin, timeout_ms = 300000 }
end
local function ok(r) return r.status == "exited" and r.code == 0 end
local function fail(reason) verdict.emit("fail:salvage-sweep:" .. reason, 1) end

-- ── 1. ground truth ──────────────────────────────────────────────────────────
local ls = run{ "git", "ls-remote", REMOTE, "refs/heads/salvage/*" }
if not ok(ls) then
    local first = text.lines((ls.stdout or "") .. (ls.stderr or ""))[1] or ""
    fail("ls-remote:" .. first:sub(1, 80))
end

local total, new, filed = 0, 0, 0
local new_refs = {}
for _, l in ipairs(text.lines(ls.stdout or "")) do
    local sha, ref = l:match("^(%S+)\t(%S+)$")
    if ref then
        total = total + 1
        -- 2. seen = the ref path is already named in the standing ledger.
        if not ok(run{ "grep", "-rqF", "--", ref, LEDGER_DIR }) then
            new = new + 1
            new_refs[#new_refs + 1] = { ref = ref, sha = sha }
            print("unseen: " .. ref .. " " .. sha)
        end
    end
end

-- ── 3. file unseen refs to the standing per-host ledger (apply mode only) ────
if APPLY and new > 0 then
    local h = run{ "hostname", "-s" }
    local host = ((ok(h) and h.stdout) or ""):lower():gsub("[^a-z0-9-]", "")
    if host == "" then host = "unknown" end
    local ledger_file = LEDGER_DIR .. "/" .. host .. ".md"
    if not ok(run{ "test", "-f", ledger_file }) then
        if not ok(run{ "mkdir", "-p", LEDGER_DIR }) then fail("mkdir:" .. LEDGER_DIR) end
        local header = table.concat({
            "# salvage-refs ledger -- " .. host .. ".md (order 1148-3439)",
            "# Append-only: one line per refs/heads/salvage/* ref this ledger has ever",
            "# recorded. Written by: scripts/lua/sweep-salvage-refs.lua --apply.",
            "# Grammar: | <utc-first-seen> | <ref> | <sha> | <ancestry> | <files> |",
            "#   ancestry: on:<branch>[,<branch>...] for every one of linux-next,",
            "#   windows-next, osx-next, main whose origin/<branch> ref contains the sha,",
            "#   or none.",
            "#   files: git diff --name-only <sha>^ <sha> count, or - when no parent exists.",
            "# A ref confirmed merged or consciously abandoned gets a trailing \" deleted\"",
            "# marker appended BY HAND; a line is otherwise immutable, never removed or",
            "# rewritten.",
            "# Gate: scripts/lua/check-salvage-refs-ledger.lua (not yet wired into",
            "# ./build.sh --check — see that script's header for where it belongs).",
        }, "\n") .. "\n"
        if not ok(run({ "tee", ledger_file }, header)) then fail("file-create:" .. ledger_file) end
    end
    for _, e in ipairs(new_refs) do
        -- Bring the objects local for ancestry/diff; never creates a local ref.
        run{ "git", "fetch", "-q", REMOTE, e.ref }
        local on = {}
        for _, b in ipairs(BRANCHES) do
            if ok(run{ "git", "rev-parse", "-q", "--verify", REMOTE .. "/" .. b })
                and ok(run{ "git", "merge-base", "--is-ancestor", e.sha, REMOTE .. "/" .. b }) then
                on[#on + 1] = b
            end
        end
        local ancestry = #on > 0 and ("on:" .. table.concat(on, ",")) or "none"
        local files = "-"
        if ok(run{ "git", "rev-parse", "-q", "--verify", e.sha .. "^" }) then
            local d = run{ "git", "diff", "--name-only", e.sha .. "^", e.sha }
            local n = 0
            for _, f in ipairs(text.lines(d.stdout or "")) do if f ~= "" then n = n + 1 end end
            files = tostring(n)
        end
        local line = string.format("| %s | %s | %s | %s | %s |\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), e.ref, e.sha, ancestry, files)
        if ok(run({ "tee", "-a", ledger_file }, line)) then
            filed = filed + 1
            print("filed: " .. e.ref)
        else
            fail("file-ref:" .. e.ref)
        end
    end
end

-- ── 4. overlap-refusals consumer (873-zcim residue) ──────────────────────────
local function cat(p)
    local r = proc.run{ argv = { "cat", p }, timeout_ms = 30000 }
    return ok(r) and (r.stdout or "") or nil
end
local body = cat(REFUSALS)
local lines = {}
for _, l in ipairs(text.lines(body or "")) do lines[#lines + 1] = l end
local newest = lines[#lines] or ""
-- `wc -l` counts newline-terminated lines; a final unterminated line is not counted.
local ref_total = #lines
if body and body ~= "" and body:sub(-1) ~= "\n" then ref_total = ref_total - 1 end
local consumed = tonumber(((cat(CURSOR) or ""):gsub("[^0-9]", ""))) or 0
-- A truncated or rotated file must not make the delta negative.
if consumed > ref_total then consumed = 0 end
local ref_new = ref_total - consumed
if ref_new > 0 then
    print("overlap-refusals: " .. ref_new .. " new since last sweep; newest:")
    print(newest)
end
if APPLY and ref_new > 0 then
    proc.run{ argv = { "mkdir", "-p", STATE_DIR }, timeout_ms = 10000 }
    proc.run{ argv = { "tee", CURSOR }, stdin = ref_total .. "\n", timeout_ms = 10000 }
end

verdict.emit(string.format("ok:salvage-sweep:refs=%d:new=%d:filed=%d:refusals-new=%d", total, new, filed, ref_new), 0)
