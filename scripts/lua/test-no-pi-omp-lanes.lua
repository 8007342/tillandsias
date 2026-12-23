#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2572-lmpa, spec:simplified-tray-ux, spec:default-image
--
-- test-no-pi-omp-lanes.lua — the Pi and Oh My Pi lanes are removed
-- completely (operator direction 2026-12-04). Reads the source, runs nothing:
--   1 MENU     no tray (host-shell, headless, Windows, macOS) names a Pi or
--              Oh My Pi agent, verb, leaf or label
--   2 LAUNCH   headless has no --pi / --omp flag and no Pi / Omp agent mode;
--              the host-shell PTY maps no agent to them
--   3 IMAGE    no entrypoint-forge-pi.sh / entrypoint-forge-omp.sh, the
--              Containerfile copies neither, and no installer or generator
--              for them remains (require_pi, require_omp, lemonade_pi_config,
--              lemonade_omp_config, local-models-pi.lua)
--   4 TESTS    the Pi/omp litmus, its test, its gate step and its binding
--              are gone
-- Red before 2572-lmpa: every arm fails.
--
-- Usage: tillandsias-plan script run scripts/lua/test-no-pi-omp-lanes.lua
-- Verdict: ok:no-pi-omp-lanes:4 arms | violation:no-pi-omp-lanes:<n>-failed

local NAME = "no-pi-omp-lanes"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local passed, failed = 0, {}
local function arm(name, hits)
    if #hits == 0 then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — " .. table.concat(hits, ", ")); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end
local function scan(files, needles)
    local hits = {}
    for _, f in ipairs(files) do
        local src = rd(f)
        if src == nil then
            hits[#hits + 1] = f .. ":unreadable"
        else
            for _, n in ipairs(needles) do
                if src:find(n, 1, true) then hits[#hits + 1] = f .. ":" .. n end
            end
        end
    end
    return hits
end

arm("1 MENU no Pi or Oh My Pi entry in any tray menu", scan({
    "crates/tillandsias-host-shell/src/menu_state.rs",
    "crates/tillandsias-host-shell/src/menu_action.rs",
    "crates/tillandsias-headless/src/tray/mod.rs",
    "crates/tillandsias-windows-tray/src/notify_icon.rs",
    "crates/tillandsias-windows-tray/tests/portable_smoke.rs",
    "crates/tillandsias-macos-tray/src/menu_disabled_v2.rs",
}, { "AGENT_PI", "AGENT_OMP", "VERB_PI", "VERB_OMP", "SelectedAgent::Pi", "SelectedAgent::Omp",
     "LeafAction::Pi", "LeafAction::Omp", "LaunchKind::Pi", "LaunchKind::Omp", "Oh My Pi",
     "\"agent.pi\"", "\"agent.omp\"", "/pi/omp/" }))

arm("2 LAUNCH no --pi / --omp launch arm", scan({
    "crates/tillandsias-headless/src/main.rs",
    "crates/tillandsias-host-shell/src/pty/mod.rs",
}, { "\"--pi\"", "\"--omp\"", "ForgeAgentMode::Pi", "ForgeAgentMode::Omp", "entrypoint-forge-pi", "entrypoint-forge-omp" }))

local image = scan({
    "images/default/Containerfile",
    "images/default/lib-common.sh",
    "images/default/lib-local-models.sh",
}, { "entrypoint-forge-pi", "entrypoint-forge-omp", "require_pi", "require_omp",
     "lemonade_pi_config", "lemonade_omp_config", "local-models-pi.lua", "PI_NPM_INTEGRITY", "OMP_LINUX_X64_SHA256" })
for _, f in ipairs({ "images/default/entrypoint-forge-pi.sh", "images/default/entrypoint-forge-omp.sh",
                     "images/default/lua/local-models-pi.lua" }) do
    if fs.exists(f) then image[#image + 1] = f .. ":exists" end
end
arm("3 IMAGE no Pi or omp entrypoint, installer or generator", image)

local tests = scan({ "openspec/litmus-bindings.yaml" }, { "forge-pi-omp-harness" })
for _, f in ipairs({ "scripts/lua/test-forge-pi-omp-harness.lua", "openspec/litmus-tests/litmus-forge-pi-omp-harness.yaml",
                     "scripts/gate-steps.d/985-2454-lhar.step" }) do
    if fs.exists(f) then tests[#tests + 1] = f .. ":exists" end
end
arm("4 TESTS no Pi/omp litmus, test, gate step or binding", tests)

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
