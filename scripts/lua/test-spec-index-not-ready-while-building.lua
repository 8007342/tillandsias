#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2812-hm9s, spec:expert-serve-grounded-pipeline
--
-- test-spec-index-not-ready-while-building.lua — while scripts/spec-index-ensure.sh
-- builds (it writes <root>/.build.progress "<done> <todo> <chunks>" under
-- <root>/.build.lock, 2810-m76n), both callers answer the typed
-- `not-ready:spec-index:building:<done>/<todo>` instead of the ready-looking
-- empty result doris measured (experts_retrieve: unsupported, 0 citations,
-- during a cold build on a Local Models forge, 2026-12-12).
--
--   1 premise: the real tillandsias-plan and the MCP answer at all
--   2 BUILDING  tillandsias-plan experts-retrieve answers the token
--   3 BUILDING  the forge-plan MCP's experts_retrieve answers the token
--   4 BUILDING  the forge-plan MCP's spec_answer answers the token
--   5 NEGATIVE  a finished index: experts-retrieve answers normally (not not-ready)
--   6 NEGATIVE  a finished index: both MCP tools answer the stub's retrieved answer
--   7 STALE     progress with no lock, older than `current`: experts-retrieve ignores it
--   8 STALE     the same: both MCP tools ignore it
--   9 RATE      a planted rate (5 of 20 in 50 s) gives retry_after_s=150 from both callers
--  10 NO RATE   a progress line with no started-at gives no retry_after_s from either
--
-- Hermetic: a planted index root, a stub plan binary behind the MCP (which
-- would answer `retrieved`, so a not-ready can only come from the MCP's own
-- check), the real binary for the Rust caller. No model, no GPU, no network.
--
-- Verdict: ok:spec-index-not-ready-while-building:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("spec-index-not-ready-while-building")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local MCP = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh"
if not fixture.which("jq") then T:skip("no-jq", "forge-plan.sh builds its envelopes with jq") end
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-subject", "no tillandsias-plan binary resolved (set TILLANDSIAS_PLAN_BIN)") end

local TOKEN = "not-ready:spec-index:building:5/20"
local W = T:scratch("w")
local A = W.abs
fs.mkdir(W.rel .. "/bin")
-- 2998-gz4j: both tools use an endpoint only when it lists the index's model.
fs.write(W.rel .. "/bin/curl", table.concat({
    "#!/bin/sh",
    "case \"$*\" in *http://embed.invalid/v1/models*) printf '%s\\n' '{\"object\":\"list\",\"data\":[{\"id\":\"stub\"}]}'; exit 0 ;; esac",
    "exit 7", "" }, "\n"))
fs.write(W.rel .. "/bin/plan", table.concat({
    "#!/bin/sh",
    "case \"$1\" in",
    "  capabilities) printf '%s\\n' ask experts-retrieve spec-retrieve spec-envelope capabilities json ;;",
    -- `json get -r <filter>`: pass the filter through, so each field the MCP
    -- reads (question, mode, max_results, expand) answers its own value.
    "  json) shift 2; jq \"$@\" ;;",
    "  ask|experts-retrieve) printf '%s\\n' '{\"answer\":\"stub-retrieved\",\"citations\":[{\"path\":\"README.md\"}],\"freshness\":{\"source_commit\":\"x\",\"indexed_at\":\"x\"},\"confidence\":\"retrieved\",\"results\":[{\"path\":\"README.md\"}]}' ;;",
    "esac", "exit 0", "" }, "\n"))
local ch = proc.run{ argv = { "chmod", "+x", A .. "/bin/curl", A .. "/bin/plan" }, timeout_ms = 10000 }
if ch.status ~= "exited" or ch.code ~= 0 then T:refuse("setup-failed", "chmod: " .. tostring(ch.stderr)) end

-- One index root per state: "building" | "finished" | "stale".
local function plant(state)
    local r = W.rel .. "/" .. state
    fs.mkdir(r)
    fs.mkdir(r .. "/h1")
    fs.write(r .. "/h1/chunks.jsonl",
        '{"id":0,"path":"README.md","line_start":1,"line_end":2,"kind":"spec","key":"fixture-key","content_hash":"0","text":"fixture-key body"}\n')
    fs.write(r .. "/h1/vectors.jsonl", "[1.0,0.0]\n")
    fs.write(r .. "/h1/.model", "stub\n")
    fs.write(r .. "/h1/.commit", "abcdef1234567890abcdef1234567890abcdef12\n")
    fs.write(r .. "/current", "h1\n")
    if state == "building" then
        fs.write(r .. "/.build.progress", "5 20 80\n")
        fs.mkdir(r .. "/.build.lock")
        fs.write(r .. "/.build.lock/pid", "1\n") -- pid 1 is always alive
    elseif state == "rated" then
        -- 5 of 20 done, written 50 s after the embed started: 0.1/s, 15 left.
        fs.write(r .. "/.build.progress", "5 20 80 946684750\n")
        fs.mkdir(r .. "/.build.lock")
        fs.write(r .. "/.build.lock/pid", "1\n")
        local t = proc.run{ argv = { "touch", "-t", "200001010000.00", A .. "/rated/.build.progress" }, env = { TZ = "UTC" }, timeout_ms = 10000 }  -- @946684800; -t is POSIX (BSD touch has no -d @epoch)
        if t.status ~= "exited" or t.code ~= 0 then T:refuse("setup-failed", "touch: " .. tostring(t.stderr)) end
    elseif state == "stale" then
        -- A killed builder's leftover: no lock, older than the published index.
        fs.write(r .. "/.build.progress", "5 20 80\n")
        local t = proc.run{ argv = { "touch", "-t", "200001010000.00", A .. "/stale/.build.progress" }, env = { TZ = "UTC" }, timeout_ms = 10000 }
        if t.status ~= "exited" or t.code ~= 0 then T:refuse("setup-failed", "touch: " .. tostring(t.stderr)) end
    end
    if SH ~= "bash" and (state == "building" or state == "rated") then
        -- Native Windows cannot ask whether the pid lives; a build counts there
        -- while its progress is newer than the published index.
        local t = proc.run{ argv = { "touch", "-t", "199901010000.00", A .. "/" .. state .. "/current" }, timeout_ms = 10000 }
        if t.status ~= "exited" or t.code ~= 0 then T:refuse("setup-failed", "touch: " .. tostring(t.stderr)) end
    end
    return A .. "/" .. state
end

local function retrieve(root)
    local r = proc.run{ argv = { PLAN, "experts-retrieve", "--root", ROOT, "--index-dir", root .. "/h1", "--", "where is fixture-key" },
        env = { TILLANDSIAS_EMBED_ENDPOINT = "http://embed.invalid/v1", TILLANDSIAS_EMBED_MODEL = "stub" },
        timeout_ms = 60000 }
    if r.status ~= "exited" then return "", "did not exit: " .. tostring(r.status) end
    return text.trim(r.stdout or ""), r.stderr or ""
end

-- One MCP process: experts_retrieve (id 2) then spec_answer (id 3).
local function mcp(tag, root)
    local lines = {
        "#!/bin/sh",
        "unset TILLANDSIAS_HOST_KIND OLLAMA_HOST FORGE_SPEC_INDEX_DIR",
        "export PATH=\"$(cd '" .. A .. "/bin' && pwd):$PATH\"",
        "export TILLANDSIAS_PLAN_BIN='" .. A .. "/bin/plan'",
        "export FORGE_SPEC_INDEX_ROOT='" .. root .. "' TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1",
        "export TILLANDSIAS_EMBED_ENDPOINT=http://embed.invalid/v1 TILLANDSIAS_EMBED_MODEL=stub",
        "export FP_EMBED_CACHE='" .. A .. "/cache-" .. tag .. "'",
        "{",
        "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"0\"}}}'",
        "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"experts_retrieve\",\"arguments\":{\"question\":\"where is fixture-key\"}}}'",
        "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"spec_answer\",\"arguments\":{\"question\":\"where is fixture-key\"}}}'",
        -- Plain bash: Git's bin/bash.exe would put its own curl before the stub.
        "} | bash '" .. MCP .. "' 2>/dev/null",
        "",
    }
    fs.write(W.rel .. "/drive-" .. tag .. ".sh", table.concat(lines, "\n"))
    local r = proc.run{ argv = { SH, A .. "/drive-" .. tag .. ".sh" }, cwd = ROOT, timeout_ms = 120000 }
    if r.status ~= "exited" then return {}, "did not exit: " .. tostring(r.status) end
    local by = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        local id = l:match('"id":%s*(%d+)')
        if id then by[tonumber(id)] = l end
    end
    return by, r.stdout or ""
end

local b_root = plant("building")
local b_out = retrieve(b_root)
local b_mcp = mcp("building", b_root)
T:arm("1 premise: the real binary and the MCP both answered",
    b_out ~= "" and b_mcp[2] ~= nil and b_mcp[3] ~= nil, b_out .. " / " .. tostring(b_mcp[2]))
local ok, v = pcall(json.parse, b_out)
T:arm("2 BUILDING experts-retrieve answers " .. TOKEN,
    ok and type(v) == "table" and v.answer == TOKEN and v.confidence == "not-ready", b_out)
T:arm("3 BUILDING MCP experts_retrieve answers the token (non-empty, not unsupported)",
    (b_mcp[2] or ""):find(TOKEN, 1, true) ~= nil and (b_mcp[2] or ""):find("stub-retrieved", 1, true) == nil,
    b_mcp[2])
T:arm("4 BUILDING MCP spec_answer answers the token",
    (b_mcp[3] or ""):find(TOKEN, 1, true) ~= nil and (b_mcp[3] or ""):find("stub-retrieved", 1, true) == nil,
    b_mcp[3])

local f_root = plant("finished")
local f_out = retrieve(f_root)
local f_mcp = mcp("finished", f_root)
T:arm("5 NEGATIVE finished index: experts-retrieve answers normally",
    f_out ~= "" and f_out:find("not-ready", 1, true) == nil and f_out:find('"query"', 1, true) ~= nil, f_out)
T:arm("6 NEGATIVE finished index: both MCP tools answer the stub's retrieved answer",
    (f_mcp[2] or ""):find("stub-retrieved", 1, true) ~= nil and (f_mcp[3] or ""):find("stub-retrieved", 1, true) ~= nil,
    tostring(f_mcp[2]) .. " / " .. tostring(f_mcp[3]))

local s_root = plant("stale")
local s_out = retrieve(s_root)
local s_mcp = mcp("stale", s_root)
T:arm("7 STALE progress, no lock, older than current: experts-retrieve ignores it",
    s_out ~= "" and s_out:find("not-ready", 1, true) == nil, s_out)
T:arm("8 STALE the MCP ignores it on both tools",
    (s_mcp[2] or ""):find("stub-retrieved", 1, true) ~= nil and (s_mcp[3] or ""):find("stub-retrieved", 1, true) ~= nil,
    tostring(s_mcp[2]) .. " / " .. tostring(s_mcp[3]))

local r_root = plant("rated")
local r_out = retrieve(r_root)
local r_mcp = mcp("rated", r_root)
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
T:arm("9 RATE planted rate gives retry_after_s=150 from experts-retrieve and both MCP tools",
    has(r_out, '"retry_after_s":150') and has(r_mcp[2], 'retry_after_s') and has(r_mcp[2], '150')
        and has(r_mcp[3], 'retry_after_s') and has(r_mcp[3], '150'),
    r_out .. " / " .. tostring(r_mcp[2]))
T:arm("10 NO RATE no started-at: no retry_after_s from any caller",
    has(b_out, TOKEN) and not has(b_out, "retry_after_s") and not has(b_mcp[2], "retry_after_s") and not has(b_mcp[3], "retry_after_s"),
    b_out .. " / " .. tostring(b_mcp[2]))
T:finish{}
