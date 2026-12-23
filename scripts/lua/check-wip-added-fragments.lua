#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2806-gfdp, order:1367-2sbc
-- @env TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_BIN
--
-- check-wip-added-fragments.lua — a fragment that FILES a row at status in_progress is a
-- claim, so it meets the WIP limit `set-field ... status in_progress` enforces (1367-2sbc).
--
-- WHY THIS EXISTS. Measured on yoga 2026-12-11: row 2805-6etw was filed by hand as a new
-- fragment with `status: in_progress` while yoga already held 5 (the limit), leaving 6, and
-- the plan-only push lane accepted it. set-field is the only path that counted. The lane now
-- asks `tillandsias-plan wip-check-added` per pushed fragment; this is the same question on
-- the gate side, so a change that reaches trunk through a gated work ref is held to it too.
--
-- DIFF-SCOPED, like check-added-fragments-parse: only fragments ADDED versus the base (and
-- untracked or staged ones), so a sibling's inherited over-limit state never reds this host.
--
-- GRAMMAR (one line on stdout)
--   ok:wip-added-fragments:<n> checked
--   violation:wip-added-fragments:<the binary's refusal line>      (rc 1)
--   blocked:wip-added-fragments:no-plan-binary                      (rc 1)

local FRAG_DIR = "plan/index.d"
local function run(argv, ms) return proc.run{ argv = argv, timeout_ms = ms or 60000 } end
local function okr(r) return r.status == "exited" and r.code == 0 end
local function split(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then t[#t + 1] = l end end
    return t
end

local top = run({ "git", "rev-parse", "--show-toplevel" }, 30000)
local ROOT = text.trim(top.stdout or "")
if not okr(top) or ROOT == "" then
    verdict.emit("ok:wip-added-fragments:0 checked", 0, "  note: not inside a git checkout — skipped")
end
local function git(...) local a = { "git", "-C", ROOT }; for _, v in ipairs({ ... }) do a[#a + 1] = v end; return run(a) end

local PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
if PLAN == "" then PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or "" end
local has = false
if PLAN ~= "" then
    for _, l in ipairs(split(run({ PLAN, "capabilities" }, 30000).stdout)) do
        if text.trim(l) == "wip-check-added" then has = true end
    end
end
if not has then
    verdict.emit("blocked:wip-added-fragments:no-plan-binary", 1,
        "  why: no tillandsias-plan with wip-check-added resolves, so a claim filed past the WIP limit would pass unread\n"
        .. "  remedy: cargo build --release -p tillandsias-plan")
end

local base = env.get("TILLANDSIAS_GATE_DIFF_BASE") or ""
if base == "" then base = "origin/linux-next" end
if not okr(git("rev-parse", "--verify", "--quiet", base .. "^{commit}")) then
    verdict.emit("ok:wip-added-fragments:0 checked", 0, "  note: base ref '" .. base .. "' unavailable — skipped")
end

local seen, files = {}, {}
for _, r in ipairs({
    git("diff", "--name-only", "--diff-filter=A", base, "--", FRAG_DIR .. "/*.yaml"),
    git("ls-files", "--others", "--exclude-standard", "--", FRAG_DIR .. "/*.yaml"),
    git("diff", "--name-only", "--cached", "--diff-filter=A", "--", FRAG_DIR .. "/*.yaml"),
}) do
    for _, f in ipairs(split(r.stdout)) do
        if not seen[f] and okr(run({ "test", "-f", ROOT .. "/" .. f }, 10000)) then
            seen[f] = true; files[#files + 1] = ROOT .. "/" .. f
        end
    end
end
table.sort(files)
if #files == 0 then verdict.emit("ok:wip-added-fragments:0 checked", 0) end

local argv = { PLAN, "wip-check-added" }
for _, f in ipairs(files) do argv[#argv + 1] = f end
local r = proc.run{ argv = argv, cwd = ROOT, timeout_ms = 120000 }
if okr(r) then verdict.emit("ok:wip-added-fragments:" .. #files .. " checked", 0) end
local first = split(r.stdout)[1] or ("rc=" .. tostring(r.code) .. " " .. text.trim(r.stderr or ""):sub(1, 200))
log.raw(text.trim(r.stdout or ""))
log.raw(text.trim(r.stderr or ""))
verdict.emit("violation:wip-added-fragments:" .. first, 1)
