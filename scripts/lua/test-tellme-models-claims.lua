#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2836-yxxa, order:2717-c77j
--
-- test-tellme-models-claims.lua — `tellme models` prints each local model's
-- MEASURED claim (models.*.claim in the capability record) with its context
-- bound, one line per claimed model, and nothing for a model without one.
-- Runs the real images/default/cli/tellme against fixture capability records
-- via $TILLANDSIAS_CAPABILITY_FILE (the claim field is optional in the schema,
-- so a fixture carrying it is a record the tray can serve).
--
-- Arms:
--   1 CLAIM    a claimed model's line names its id, context, roles and text
--   2 COUNT    exactly one claim line for one claimed model of two (cardinality)
--   3 NOROLE   an empty roles list reads "no role"
--   4 NONE     a record with no claims prints no claim line, and says so
--   5 MISSING  no record prints the no-record line and exits nonzero
--
-- Usage: tillandsias-plan script run scripts/lua/test-tellme-models-claims.lua
-- Verdict: ok:tellme-models-claims:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("tellme-models-claims")
local shell = require "common.shell"
local ROOT = fixture.repo_root()
local SUBJECT = "images/default/cli/tellme"
local src = fs.read(SUBJECT) or ""

local W = T:scratch()
local function record(models)
    return json.encode({ schema_version = 1, models = models })
end
fs.write(W.rel .. "/claims.json", record({
    ["Qwen3-1.7B-GGUF"] = { ctx = 8192, synth_refusal_floor = 0.62, fat = false,
        claim = { measured_as = "Qwen3-1.7B-Q8_0", roles = { "ROUTER", "FAST" },
            realistic = "Fast tool-call routing; no code edits.", measured = "cheatsheets/x.md#q" } },
    ["Qwen3-4B-Instruct-2507-GGUF"] = { ctx = 8192, synth_refusal_floor = 0.62, fat = false },
    ["Qwen3-0.6B-GGUF"] = { ctx = 4096, synth_refusal_floor = 0.62, fat = false,
        claim = { measured_as = "Qwen3-0.6B-Q8_0", roles = {}, realistic = "Hold no role.", measured = "c" } },
}))
fs.write(W.rel .. "/none.json", record({
    ["Qwen3-4B-Instruct-2507-GGUF"] = { ctx = 8192, synth_refusal_floor = 0.62, fat = false },
}))

local function tellme(args, capfile)
    local so, stop = {}, {}
    local function sink(t) return { write = function(self, ...) for _, v in ipairs({ ... }) do t[#t + 1] = v end return self end,
        flush = function(self) return self end } end
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, TILLANDSIAS_CHEATSHEETS = W.abs .. "/cheatsheets",
        TILLANDSIAS_CAPABILITY_FILE = capfile, TELLME_EXPERT_URL = "http://127.0.0.1:9" }
    local world = { string = string, table = table, math = math, ipairs = ipairs, pairs = pairs, select = select,
        tonumber = tonumber, tostring = tostring, type = type, pcall = pcall, error = error, utf8 = utf8,
        arg = { [0] = ROOT .. "/" .. SUBJECT, table.unpack(args) },
        io = { stdout = sink(so), stderr = sink(so), popen = function(c)
            local r = shell.run("tellme-popen", c, { env = e, timeout_ms = 60000, strict = false })
            local s = r.stdout or ""
            return { read = function() local x = s; s = ""; return x end,
                close = function() return r.code == 0 or nil, "exit", r.code end }
        end },
        os = { getenv = function(n) return e[n] end, exit = function(c) stop.code = c; error(stop) end } }
    local f, why = load((src:gsub("^#![^\n]*", "")), "=tellme", "t", world)
    if not f then return "load: " .. tostring(why), -1 end
    local ok, got = pcall(f)
    if not ok and got ~= stop then so[#so + 1] = "error: " .. tostring(got) end
    return table.concat(so), stop.code
end

local function claim_lines(o)
    local n = 0
    for line in (o .. "\n"):gmatch("([^\n]*)\n") do
        if line:sub(1, 2) == "- " then n = n + 1 end
    end
    return n
end

local o, oc = tellme({ "models" }, W.abs .. "/claims.json")
T:arm("1 CLAIM a claimed model's line names id, context, roles and text",
    text.contains(o, "- Qwen3-1.7B-GGUF (context 8192; measured as Qwen3-1.7B-Q8_0; roles: ROUTER, FAST): Fast tool-call routing; no code edits. [cheatsheets/x.md#q]"),
    o:sub(1, 400))
T:arm("2 COUNT one line per claimed model and none for the unclaimed one",
    claim_lines(o) == 2 and oc == 0 and not text.contains(o, "Instruct-2507") and not text.contains(o, "error:"),
    "lines=" .. claim_lines(o) .. " code=" .. tostring(oc) .. " " .. o:sub(1, 300))
T:arm("3 NOROLE an empty roles list reads no role", text.contains(o, "- Qwen3-0.6B-GGUF (context 4096; measured as Qwen3-0.6B-Q8_0; roles: no role): Hold no role."), o:sub(1, 400))

local n, nc = tellme({ "models" }, W.abs .. "/none.json")
T:arm("4 NONE a record without claims prints no claim line and says so",
    claim_lines(n) == 0 and text.contains(n, "no measured claims") and nc == 0, "code=" .. tostring(nc) .. " " .. n:sub(1, 300))

local m, mc = tellme({ "models" }, W.abs .. "/absent.json")
T:arm("5 MISSING no record says so and exits nonzero",
    text.contains(m, "no capability record") and mc ~= 0 and claim_lines(m) == 0, "code=" .. tostring(mc) .. " " .. m:sub(1, 300))
T:finish()
