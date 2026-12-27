#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2812-tyme, spec:forge-cache-dual
--
-- check-spec-index-mounts-2812.lua — every forge lane pins the per-project
-- tool-cache volume plus the durable spec-index mount (order 2812-tyme).
--
-- Replaces the piped grep/awk pipeline that sat in
-- openspec/litmus-tests/litmus-forge-persistent-tool-cache-mount-shape.yaml
-- (refused by test-shell-ratchet: new-piped-command).
--
-- Checks crates/tillandsias-headless/src/main.rs for:
--   1. one unit test `fn spec_index_mounts_2812_lane_<lane>()` per lane;
--   2. the negative-control test `fn spec_index_mounts_2812_negative_control()`;
--   3. `forge_spec_index_volume(project_name)` inside the body of
--      `fn build_opencode_forge_args(` (up to its first column-0 `}`).
--
-- Usage:
--   tillandsias-plan script run scripts/lua/check-spec-index-mounts-2812.lua
--   tillandsias-plan script run scripts/lua/check-spec-index-mounts-2812.lua -- --selftest
--
-- Grammar: `ok: all-lanes-spec-index-mounts-pinned` (exit 0), or
-- `violation:spec-index-mounts-2812:<reason>` naming what is missing (exit 1).

local LANES = { "claude", "codex", "opencode_agent", "antigravity", "copilot",
    "local_models", "maintenance", "opencode_cli", "opencode_web" }
local FILE = "crates/tillandsias-headless/src/main.rs"

-- Returns nil when the source satisfies every pin, else the refusal reason.
local function check(src)
    for _, t in ipairs(LANES) do
        if not src:find("fn spec_index_mounts_2812_lane_" .. t .. "()", 1, true) then
            return "no-lane-test:" .. t
        end
    end
    if not src:find("fn spec_index_mounts_2812_negative_control()", 1, true) then
        return "no-negative-control"
    end
    local in_fn, found = false, false
    for _, line in ipairs(text.lines(src)) do
        if not in_fn and line:find("^fn build_opencode_forge_args%(") then
            in_fn = true
        elseif in_fn and line:find("^}") then
            break
        end
        if in_fn and line:find("forge_spec_index_volume(project_name)", 1, true) then
            found = true; break
        end
    end
    if not found then return "opencode-builder-lacks-spec-index-mount" end
    return nil
end

local function planted(skip_lane)
    local out = {}
    for _, t in ipairs(LANES) do
        if t ~= skip_lane then out[#out + 1] = "fn spec_index_mounts_2812_lane_" .. t .. "() {}" end
    end
    out[#out + 1] = "fn spec_index_mounts_2812_negative_control() {}"
    out[#out + 1] = "fn build_opencode_forge_args(project_name: &str) {"
    out[#out + 1] = "    let v = forge_spec_index_volume(project_name);"
    out[#out + 1] = "}"
    return table.concat(out, "\n") .. "\n"
end

if arg and arg[1] == "--selftest" then
    -- Arm A: a complete planted tree passes.
    -- Arm B (negative control): a tree missing the `copilot` lane test refuses by name.
    -- Arm C: a builder without the spec-index mount refuses.
    local fail = {}
    local a = check(planted(nil))
    if a ~= nil then fail[#fail + 1] = "A:" .. a end
    local b = check(planted("copilot"))
    if b ~= "no-lane-test:copilot" then fail[#fail + 1] = "B:" .. tostring(b) end
    local c = check((planted(nil):gsub("forge_spec_index_volume%(project_name%)", "other()")))
    if c ~= "opencode-builder-lacks-spec-index-mount" then fail[#fail + 1] = "C:" .. tostring(c) end
    if #fail > 0 then
        verdict.emit("violation:spec-index-mounts-2812-selftest:" .. table.concat(fail, ","), 1)
    end
    verdict.emit("ok:spec-index-mounts-2812-selftest:3 arms", 0)
end

local ok, src = pcall(fs.read, FILE)
if not ok or not src then
    verdict.emit("violation:spec-index-mounts-2812:unreadable:" .. FILE, 1)
end
-- Negative control runs on every invocation, so a checker that silently
-- passes everything cannot report ok.
if check(planted("copilot")) ~= "no-lane-test:copilot" then
    verdict.emit("violation:spec-index-mounts-2812:negative-control-did-not-refuse", 1)
end
local why = check(src)
if why then verdict.emit("violation:spec-index-mounts-2812:" .. why, 1) end
verdict.emit("ok: all-lanes-spec-index-mounts-pinned", 0)
