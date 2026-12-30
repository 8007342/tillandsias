#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_LEL_SKEW_CHECKOUT
-- @trace order:2778-q569, order:2763-q2jq, order:2768-kxhz, order:2677-iicq, order:2575-lmxd, order:2693-masq, spec:forge-environment-discoverability
--
-- test-local-experts-every-lane.lua — Local Experts work out of the box in
-- EVERY forge lane (operator direction 2026-12-10): each lane's agent gets the
-- forge-plan MCP and, through it, experts_retrieve, and the Local Router's
-- coding agents may call it too.
--
-- For each lane overlay AS THE FORGE INSTALLS IT:
--   claude, antigravity, copilot  the overlay is merged into the user config by
--       the same helper the entrypoint runs (images/default/lua/agent-config-
--       seed.lua mcp-merge, lib-common.sh::_apply_mcp_overlay), and the merged
--       .mcpServers["forge-plan"] is read back;
--   opencode  the overlay IS the user config (Containerfile COPY); .mcp
--       ["forge-plan"] must be enabled;
--   codex     register-experts.sh is run against a recording fake `codex`
--       CLI (CODEX_BIN), and the `mcp add forge-plan -- <command>` it issues is
--       read back.
-- Then, per lane:
--   0 STALE       before any arm, the binary is probed for skew against this
--       checkout (lib-expert-capability.sh); a mismatch is could-not-run:
--       local-experts-every-lane:stale-plan-binary, and a child run against a
--       perturbed checkout copy must give exactly that (negative control)
--   a REGISTERED  forge-plan is registered, its command is under the image's
--       /home/forge/.config-overlay/, a Containerfile COPY puts the overlay
--       source there and it is executable; the lane's own overlay is installed
--       by the Containerfile (and, for codex, the entrypoint runs it); copilot's
--       tools filter admits experts_retrieve
--   b LISTED      the REAL forge-plan MCP at that command, driven over stdio,
--       lists experts_retrieve in tools/list
--   c ON-TOPIC    experts_retrieve over the committed fixture index
--       (scripts/lua/testdata/local-experts-every-lane/index) and a stub embed
--       endpoint reached by NAME (http://localhost:<port>/v1, embed-stub.py)
--       answers verdict relevant with a cited hit: the fixture spec's path,
--       above_floor, an excerpt naming it
--   d OFF-TOPIC   an unrelated question answers verdict no_relevant_hit with a
--       why and a remedy, and no hit above_floor
--   e SPEC_ANSWER spec_answer answers the on-topic question with a citation of
--       the fixture file, in a project with NO plan/ (coordinator's live
--       finding on v56.12.10.1: `ask` died on plan/index.yaml and forge-plan.sh
--       hid it behind "exited non-zero — experts state: degraded")
--   c2 STOCK-ENV  (2768-kxhz) experts_retrieve with TILLANDSIAS_EMBED_ENDPOINT
--       UNSET and the stub named only through the resolver's candidate env
--       (TILLANDSIAS_INFERENCE_ENDPOINT): the server resolves the pair
--       (lib-embed-endpoint.sh resolve_embed_pair) and answers with a cited hit
-- The MCP runs in scripts/lua/testdata/local-experts-every-lane/project, a
-- project that is not Tillandsias (no plan/, openspec/ or methodology/).
-- And across lanes:
--   f COVERAGE    every lane directory under images/default/config-overlay
--       (all but mcp/) is one this check knows, and the population is at
--       least 5 (claude, codex, opencode, antigravity, copilot)
--   g NEG-REG     negative control: an overlay copy with forge-plan removed
--       from every lane fails (a) for every lane
--   h NEG-TOOL    negative control: a forge-plan.sh copy whose tools/list does
--       not name experts_retrieve fails (b)
--   j SWAP        (2768-kxhz) the server starts on an old binary lacking
--       experts-retrieve; a current one is installed to ~/.local/bin mid-session
--       and the next call answers, with no server restart
--   k NEG-EMBED   (2768-kxhz) negative control: no reachable embedder, and the
--       refusal carries the resolver's own why and remedy
--   i ROUTER      lemon-coder, lemon-delegate and lemon-router have forge-plan_experts_retrieve
--       on (2763-q2jq item 2), and a copy without it fails the predicate
--   l STANDALONE  (R14, order 2778-q569) the tools/list descriptions of
--       experts_retrieve, spec_answer and methodology_ask, and the lemon-experts
--       description, ask for a STANDALONE question; a stripped copy fails
--
-- A lane that cannot register an MCP server would be a FAIL naming the lane,
-- never a pass. Needs bash, jq (register-experts.sh, forge-plan.sh) and
-- python3 (the stub embed endpoint); without one the verdict is could-not-run
-- naming it. The plan binary is resolved by scripts/plan-binary-probe.sh, not
-- PATH.
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-experts-every-lane.lua
-- Verdict: ok:local-experts-every-lane:<n> arms | violation:local-experts-every-lane:<n>-failed
--        | could-not-run:local-experts-every-lane:stale-plan-binary
--        | refused:local-experts-every-lane:no-plan-binary | could-not-run:local-experts-every-lane:<why>

local fixture = require "common.fixture"
local NAME = "local-experts-every-lane"
local T = fixture.new(NAME)
local ROOT, PLAN, SH = fixture.repo_root(), fixture.plan_binary(), fixture.posix_shell()
if PLAN == "" then
    out.line("why: the forge-plan MCP and the config-merge helper both run on tillandsias-plan; remedy: cargo build --release -p tillandsias-plan (toolbox run -c tillandsias-builder)")
    T:refuse("no-plan-binary", "no tillandsias-plan resolved by scripts/plan-binary-probe.sh")
end
-- 2763-q2jq follow-up (macbookair's first macOS run): a stale release binary
-- built on another branch failed the 5 spec_answer arms as if the code were
-- broken. Probe it first with the house skew probe (lib-expert-capability.sh:
-- the binary's build-id against source-revision crates/tillandsias-plan) and
-- refuse by name on a mismatch. TILLANDSIAS_LEL_SKEW_CHECKOUT points the probe
-- at another checkout; arm 0 uses it as the negative control.
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local SKEW_CHECKOUT = env.get("TILLANDSIAS_LEL_SKEW_CHECKOUT")
local function skew_of(checkout)
    local W0 = T:scratch("skew")
    fs.write(W0.rel .. "/skew.sh", '. "$1"\ntillandsias_expert_capability "$2" "$3" >/dev/null 2>&1\nprintf %s "${TILLANDSIAS_EXPERT_CAP_SKEW:-<unset>}"\n')
    local r = T:run{ SH, W0.abs .. "/skew.sh", ROOT .. "/images/default/lib-expert-capability.sh", PLAN, checkout,
        env_unset = { "TILLANDSIAS_EXPERT_*" }, timeout_ms = 60000 }
    return text.trim(r.stdout or "")
end
local SKEW = skew_of(SKEW_CHECKOUT or ROOT)
if SKEW ~= "none" then
    out.line("why: " .. PLAN .. " was not built from this checkout's crates/tillandsias-plan (skew: " .. SKEW
        .. "), so its answers would test other code; remedy: cargo build --release -p tillandsias-plan (toolbox run -c tillandsias-builder), then rerun")
    T:cleanup()
    verdict.could_not_run(NAME .. ":stale-plan-binary", "rebuild: cargo build --release -p tillandsias-plan")
end
if SKEW_CHECKOUT then T:finish{} end -- the negative control's child never reaches the arms

-- 0 negative control: the same binary against a checkout whose crate source
-- differs must refuse as stale-plan-binary, with no arm run.
local NW = T:scratch("skewneg")
T:must{ "mkdir", "-p", NW.abs .. "/checkout/crates" }
T:must{ "cp", "-R", ROOT .. "/crates/tillandsias-plan", NW.abs .. "/checkout/crates/tillandsias-plan" }
local mrel = NW.rel .. "/checkout/crates/tillandsias-plan/src/main.rs"
fs.write(mrel, fs.read(mrel) .. "\n// 2763-q2jq stale-binary negative control\n")
local child = T:run{ PLAN, "script", "run", "scripts/lua/test-local-experts-every-lane.lua", cwd = ROOT, timeout_ms = 120000,
    env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_LEL_SKEW_CHECKOUT = NW.abs .. "/checkout" } }
local cout = child.stdout or ""
T:arm("0 STALE a binary built from other sources refuses could-not-run:" .. NAME .. ":stale-plan-binary, no arm fails",
    child.code == 3 and has(cout, "could-not-run:" .. NAME .. ":stale-plan-binary") and not has(cout, "FAIL:"),
    "rc=" .. tostring(child.code) .. " " .. cout:sub(-200))

for _, tool in ipairs({ "jq", "python3" }) do
    if not fixture.which(tool) then
        T:cleanup()
        verdict.could_not_run(NAME, tool .. " is not on this host's PATH (bash and jq run forge-plan.sh and register-experts.sh; python3 serves the stub embed endpoint); install it, or run where it is")
    end
end

local IMG = "/home/forge/.config-overlay"
local SRC_REL = "images/default/config-overlay"
local DATA = ROOT .. "/scripts/lua/testdata/local-experts-every-lane"
local SPEC_PATH = "docs/zorblax-relay.txt" -- the fixture's on-topic chunk
-- A project that is NOT Tillandsias: no plan/, no openspec/, no methodology/
-- (2763-q2jq: spec_answer died on the missing plan/index.yaml in every such project).
local PROJ = DATA .. "/project"
for _, d in ipairs({ "plan", "openspec", "methodology" }) do
    if T:run{ "test", "-e", PROJ .. "/" .. d }.code == 0 then
        T:refuse("fixture-not-foreign", "why: the fixture project has " .. d .. "/, so it would not catch a Tillandsias-only assumption; remedy: remove " .. PROJ .. "/" .. d)
    end
end
local CF = fs.read("images/default/Containerfile")
local CODEX_EP = fs.read("images/default/entrypoint-forge-codex.sh")
local LIBC = fs.read("images/default/lib-common.sh")
local function pj(s) local ok, v = pcall(json.parse, s or ""); if ok and type(v) == "table" then return v end end

local LANES = {
    { name = "claude", file = "claude/mcp.json", how = "merge", applier = "apply_claude_config_overlay" },
    { name = "antigravity", file = "antigravity/mcp_config.json", how = "merge", applier = "apply_antigravity_config_overlay" },
    { name = "copilot", file = "copilot/mcp-config.json", how = "merge", applier = "apply_copilot_config_overlay", filter = true },
    { name = "opencode", file = "opencode/config.json", how = "opencode" },
    { name = "codex", file = "codex/register-experts.sh", how = "codex" },
}
local W = T:scratch("w")

-- The fake codex CLI: `mcp list --json` answers an empty list, `mcp add`
-- appends its argv to a log; register-experts.sh is otherwise unchanged.
fs.write(W.rel .. "/codex", table.concat({
    "#!/bin/sh",
    "if [ \"$1 $2\" = 'mcp list' ]; then printf '[]\\n'; exit 0; fi",
    "if [ \"$1 $2\" = 'mcp add' ]; then shift 2; printf '%s\\n' \"$*\" >> \"$CODEX_HOME/add.log\"; exit 0; fi",
    "exit 2", "" }, "\n"))
T:must{ "chmod", "+x", W.abs .. "/codex" }

-- install(lane, src_abs) -> the forge-plan command the installed lane config
-- names (in image spelling), plus extras; or nil, why.
local n_codex = 0
local function install(lane, src_abs)
    local path = src_abs .. "/" .. lane.file
    if lane.how == "merge" then
        local r = T:run{ PLAN, "script", "run", "--helper", ROOT .. "/images/default/lua/agent-config-seed.lua", "--", "mcp-merge",
            cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME"), AGENT_SEED_OVERLAY = path } }
        local cfg = pj(r.stdout)
        if not cfg then return nil, "the mcp-merge helper did not produce a config: " .. (r.stdout or ""):sub(1, 120) end
        local fp = (cfg.mcpServers or {})["forge-plan"]
        if type(fp) ~= "table" then return nil, "the installed config registers no forge-plan server" end
        if lane.filter then
            local okf = false
            for _, t in ipairs(fp.tools or {}) do if t == "*" or t == "experts_retrieve" then okf = true end end
            if not okf then return nil, "copilot's tools filter does not admit experts_retrieve: " .. json.encode(fp.tools or {}) end
        end
        return fp.command
    elseif lane.how == "opencode" then
        local cfg = pj(fs.read(path))
        if not cfg then return nil, "the opencode overlay is not JSON" end
        local fp = (cfg.mcp or {})["forge-plan"]
        if type(fp) ~= "table" then return nil, "the opencode config registers no forge-plan server" end
        if fp.enabled ~= true then return nil, "opencode's forge-plan server is not enabled" end
        return (fp.command or {})[1], cfg
    else
        n_codex = n_codex + 1
        local home = W.abs .. "/codex-home-" .. n_codex
        T:must{ "mkdir", "-p", home }
        local r = T:run{ SH, path, cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME"),
            CODEX_BIN = W.abs .. "/codex", CODEX_HOME = home, TILLANDSIAS_CONFIG_OVERLAY_ROOT = src_abs } }
        local log = fs.exists(W.rel .. "/codex-home-" .. n_codex .. "/add.log") and fs.read(W.rel .. "/codex-home-" .. n_codex .. "/add.log") or ""
        for _, l in ipairs(text.lines(log)) do
            local cmd = l:match("^forge%-plan .*%-%- (%S+)$") or l:match("^forge%-plan %-%- (%S+)$")
            if cmd then
                if cmd:sub(1, #src_abs + 1) == src_abs .. "/" then cmd = IMG .. cmd:sub(#src_abs + 1) end
                return cmd
            end
        end
        return nil, "register-experts.sh issued no `codex mcp add forge-plan` (rc " .. tostring(r.code) .. "): " .. log:sub(1, 160)
    end
end

-- image_source(cmd, src_abs) -> the overlay source the image installs at cmd,
-- or nil, why.
local function image_source(cmd)
    if type(cmd) ~= "string" or cmd:sub(1, #IMG + 1) ~= IMG .. "/" then
        return nil, "the forge-plan command is not under the image overlay " .. IMG .. ": " .. tostring(cmd)
    end
    local rel = cmd:sub(#IMG + 2)
    local covered = false
    for src, dst in CF:gmatch("\nCOPY config%-overlay/(%S+) (%S+)") do
        local full = IMG .. "/" .. rel
        if dst == full and src == rel then covered = true end
        if dst:sub(-1) == "/" and full:sub(1, #dst) == dst and src:sub(-1) == "/" and src .. full:sub(#dst + 1) == rel then covered = true end
    end
    if not covered then return nil, "no Containerfile COPY installs config-overlay/" .. rel .. " at " .. cmd end
    return rel
end

local function lane_installed(lane)
    if not has(CF, "COPY config-overlay/" .. lane.file .. " ") then return false, "the Containerfile does not install config-overlay/" .. lane.file end
    if lane.applier and not has(LIBC, lane.applier .. "()") then return false, "lib-common.sh has no " .. lane.applier end
    if lane.how == "codex" and not has(CODEX_EP, "/usr/local/bin/register-codex-experts") then return false, "entrypoint-forge-codex.sh does not run register-codex-experts" end
    return true
end

-- check_registered(lane, src_abs) -> source rel path, or nil, why.
local function check_registered(lane, src_abs)
    local cmd, why = install(lane, src_abs)
    if not cmd then return nil, why end
    local rel, why2 = image_source(cmd)
    if not rel then return nil, why2 end
    if T:run{ "test", "-x", src_abs .. "/" .. rel }.code ~= 0 then return nil, src_abs .. "/" .. rel .. " is not executable" end
    return rel
end

-- The stub embed endpoint, by name, for the whole run.
local portf = W.rel .. "/embed.port"
local stub = proc.spawn{ argv = { "python3", "-I", DATA .. "/embed-stub.py", W.abs .. "/embed.port", "300" }, cwd = ROOT,
    env = { PATH = env.get("PATH") }, timeout_ms = 310000 }
for _ = 1, 40 do
    if fs.exists(portf) then break end
    T:run{ "sleep", "0.25" }
end
local port = fs.exists(portf) and text.trim(fs.read(portf)) or ""
if port == "" then stub:kill(); T:refuse("stub-down", "why: embed-stub.py wrote no port within 10 s; remedy: run python3 -I " .. DATA .. "/embed-stub.py <file> and read its error") end
local ENDPOINT = "http://localhost:" .. port .. "/v1"

-- The index in the forge's published layout (<root>/current names the entry),
-- the rung forge-plan.sh's spec_answer resolves (FORGE_SPEC_INDEX_ROOT).
T:must{ "mkdir", "-p", W.abs .. "/idxroot" }
T:must{ "cp", "-R", DATA .. "/index", W.abs .. "/idxroot/fx" }
fs.write(W.rel .. "/idxroot/current", "fx\n")

-- drive(mcp_abs) -> responses by id: {[2]=tools/list, [3]=on-topic, [4]=off-topic}
-- opts (2768-kxhz): env = the env lines (default: #2260's, endpoint exported);
-- body = the request lines between initialize and the pipe close (default: the
-- tools/list + on/off-topic + spec_answer calls below).
local n_drive = 0
local function drive(mcp_abs, opts)
    opts = opts or {}
    n_drive = n_drive + 1
    local outf = W.abs .. "/mcp-" .. n_drive .. ".jsonl"
    local function req(id, method, params)
        return "  printf '%s\\n' '" .. json.encode({ jsonrpc = "2.0", id = id, method = method, params = params }) .. "'"
    end
    local q = function(s) return { name = "experts_retrieve", arguments = { question = s } } end
    local lines = {
        "#!/bin/sh",
        "unset TILLANDSIAS_EMBED_MODEL OLLAMA_HOST TILLANDSIAS_LEMONADE_URL TILLANDSIAS_LEMONADE_TRANSPORT FORGE_SPEC_INDEX_DIR TILLANDSIAS_SPEC_EXPERT_MODEL",
    }
    for _, l in ipairs(opts.env or {
        "export TILLANDSIAS_PLAN_BIN='" .. PLAN .. "'",
        "export TILLANDSIAS_EMBED_ENDPOINT='" .. ENDPOINT .. "'",
        "export TILLANDSIAS_REPO_ROOT='" .. PROJ .. "' TILLANDSIAS_INFERENCE_ENDPOINT='" .. ENDPOINT:gsub("/v1$", "") .. "'",
    }) do lines[#lines + 1] = l end
    lines[#lines + 1] = "export FORGE_SPEC_INDEX_ROOT='" .. W.abs .. "/idxroot' TILLANDSIAS_SPEC_INDEX_DIR='" .. W.abs .. "/idxroot/fx' TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1"
    lines[#lines + 1] = "cd '" .. (opts.cwd or PROJ) .. "' || exit 3"
    lines[#lines + 1] = "{"
    lines[#lines + 1] = req(1, "initialize", { protocolVersion = "2024-11-05", capabilities = {}, clientInfo = { name = "litmus", version = "0" } })
    for _, l in ipairs(opts.body or {
        req(2, "tools/list", {}),
        req(3, "tools/call", q("how does the zorblax relay forward frames")),
        req(4, "tools/call", q("what is a good recipe for sourdough bread")),
        req(5, "tools/call", { name = "spec_answer", arguments = { question = "how does the zorblax relay forward frames" } }),
    }) do lines[#lines + 1] = type(l) == "table" and req(l[1], l[2], l[3]) or l end
    lines[#lines + 1] = "} | bash '" .. mcp_abs .. "' > '" .. outf .. "' 2>/dev/null"
    lines[#lines + 1] = ""
    fs.write(W.rel .. "/drive-" .. n_drive .. ".sh", table.concat(lines, "\n"))
    T:run{ SH, W.abs .. "/drive-" .. n_drive .. ".sh", cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, timeout_ms = 120000 }
    local byid = {}
    local rel = W.rel .. "/mcp-" .. n_drive .. ".jsonl"
    for _, l in ipairs(text.lines(fs.exists(rel) and fs.read(rel) or "")) do
        local v = pj(l)
        if v and v.id then byid[v.id] = v end
    end
    return byid
end
local function tool_listed(resp, name)
    for _, t in ipairs((((resp or {}).result or {}).tools) or {}) do if t.name == name then return t end end
end
local function envelope(resp)
    local c = ((((resp or {}).result or {}).content) or {})[1] or {}
    return pj(c.text) or {}
end

-- The forge's stock env (2768-kxhz): the endpoint var unset, the inference
-- endpoint named, the dev hook out.
local function stock_env(inference)
    return {
        "unset TILLANDSIAS_EMBED_ENDPOINT",
        "export TILLANDSIAS_PLAN_BIN='" .. PLAN .. "' TILLANDSIAS_EXEC_ENV=runtime",
        "export TILLANDSIAS_REPO_ROOT='" .. PROJ .. "' TILLANDSIAS_INFERENCE_ENDPOINT='" .. inference .. "'",
    }
end

-- Per lane.
local SRC_ABS = ROOT .. "/" .. SRC_REL
local drives, stock_drives, opencode_cfg, er_tool, tools_resp = {}, {}, nil, nil, nil
for _, lane in ipairs(LANES) do
    local inst_ok, inst_why = lane_installed(lane)
    local rel, why = check_registered(lane, SRC_ABS)
    if lane.how == "opencode" then local _, c = install(lane, SRC_ABS); opencode_cfg = c end
    T:arm(lane.name .. " a REGISTERED forge-plan in the installed config, at an image path the Containerfile fills",
        inst_ok and rel ~= nil, (inst_why or "") .. (why or ""))
    local d = rel and drives[rel]
    if rel and not d then d = drive(SRC_ABS .. "/" .. rel); drives[rel] = d end
    d = d or {}
    local t = tool_listed(d[2], "experts_retrieve")
    er_tool = er_tool or t
    if t then tools_resp = tools_resp or d[2] end
    T:arm(lane.name .. " b LISTED the real forge-plan MCP lists experts_retrieve", t ~= nil,
        d[2] and "tools/list lacks it" or "no tools/list answer")
    local on = envelope(d[3])
    local hit = (on.results or {})[1] or {}
    T:arm(lane.name .. " c ON-TOPIC verdict relevant with a cited hit (path, above_floor, excerpt)",
        (on.relevance or {}).verdict == "relevant" and hit.path == SPEC_PATH and hit.above_floor == true
            and has(tostring(hit.excerpt or ""):lower(), "zorblax"),
        json.encode(on):sub(1, 240))
    local off = envelope(d[4])
    local rv = off.relevance or {}
    local any_above = false
    for _, h in ipairs(off.results or {}) do if h.above_floor == true then any_above = true end end
    T:arm(lane.name .. " d OFF-TOPIC verdict no_relevant_hit with why and remedy, nothing above_floor",
        rv.verdict == "no_relevant_hit" and tostring(rv.why or "") ~= "" and tostring(rv.remedy or "") ~= "" and not any_above,
        json.encode(off):sub(1, 240))
    local sa = envelope(d[5])
    local cite = (sa.citations or {})[1] or {}
    local sans = tostring(sa.answer or "")
    T:arm(lane.name .. " e SPEC_ANSWER answers in a project with no plan/: cited, not an exit-non-zero blame",
        sa.confidence ~= nil and sa.confidence ~= "unsupported" and cite.path == SPEC_PATH
            and not has(sans, "exited") and not has(sans, "plan/index.yaml"),
        json.encode(sa):sub(1, 300))
    -- c2 STOCK-ENV (2768-kxhz, yoga's repro): no TILLANDSIAS_EMBED_ENDPOINT.
    -- The forge-plan server must resolve the pair itself (resolve_embed_pair)
    -- from the resolver's own candidate env, here TILLANDSIAS_INFERENCE_ENDPOINT
    -- naming the stub by name; TILLANDSIAS_EXEC_ENV=runtime keeps the bare-host
    -- dev hook (which derives an endpoint at launch) out, as in a forge.
    local sd = rel and stock_drives[rel]
    if rel and not sd then
        sd = drive(SRC_ABS .. "/" .. rel, { env = stock_env(ENDPOINT:gsub("/v1$", "")),
            body = { { 3, "tools/call", { name = "experts_retrieve", arguments = { question = "how does the zorblax relay forward frames" } } } } })
        stock_drives[rel] = sd
    end
    local so = envelope((sd or {})[3])
    local shit = (so.results or {})[1] or {}
    T:arm(lane.name .. " c2 STOCK-ENV no TILLANDSIAS_EMBED_ENDPOINT: the server resolves the embed pair and answers with a cited hit",
        (so.relevance or {}).verdict == "relevant" and shit.path == SPEC_PATH and shit.above_floor == true,
        json.encode(so):sub(1, 240))
end

-- j SWAP (2768-kxhz, yoga's repro): the server starts on an old binary (a
-- wrapper whose capability list lacks experts-retrieve, found in the checkout's
-- target/release because nothing is installed yet); a current binary is then
-- installed to ~/.local/bin mid-session. The next call must use it, with no
-- server restart. The first call must refuse with the restart remedy, never
-- "retrying is futile".
local SW = W.abs .. "/swap"
T:must{ "mkdir", "-p", SW .. "/home", SW .. "/proj/plan", SW .. "/proj/target/release" }
T:must{ "git", "init", "-q", SW .. "/proj" }
fs.write(W.rel .. "/swap/proj/plan/index.yaml", "plan_index: {}\n")
fs.write(W.rel .. "/swap/proj/target/release/tillandsias-plan", table.concat({
    "#!/bin/sh",
    "if [ \"$1\" = capabilities ]; then",
    "  '" .. PLAN .. "' capabilities > '" .. SW .. "/caps.txt' || exit 1",
    "  exec grep -vx experts-retrieve '" .. SW .. "/caps.txt'",
    "fi",
    "exec '" .. PLAN .. "' \"$@\"", "" }, "\n"))
T:must{ "chmod", "+x", SW .. "/proj/target/release/tillandsias-plan" }
local zq = { name = "experts_retrieve", arguments = { question = "how does the zorblax relay forward frames" } }
local sw = drive(SRC_ABS .. "/mcp/forge-plan.sh", { cwd = SW .. "/proj", env = {
        "unset TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_PLAN_INDEX",
        "export HOME='" .. SW .. "/home' TILLANDSIAS_EXEC_ENV=runtime",
        "export TILLANDSIAS_EMBED_ENDPOINT='" .. ENDPOINT .. "'",
        "export TILLANDSIAS_REPO_ROOT='" .. PROJ .. "' TILLANDSIAS_INFERENCE_ENDPOINT='" .. ENDPOINT:gsub("/v1$", "") .. "'",
    }, body = {
        { 3, "tools/call", zq },
        "  sleep 6",
        "  mkdir -p '" .. SW .. "/home/.local/bin' && cp '" .. PLAN .. "' '" .. SW .. "/home/.local/bin/tillandsias-plan'",
        { 6, "tools/call", zq },
        "  sleep 6",
    } })
local s1, s2 = envelope(sw[3]), envelope(sw[6])
local s1a = tostring(s1.answer or "")
local s2hit = (s2.results or {})[1] or {}
T:arm("j SWAP an old binary refuses with the restart remedy; after a mid-session install the next call answers, no restart",
    has(s1a, "predates experts-retrieve") and has(s1a, "restart the MCP server") and not has(s1a, "futile")
        and (s2.relevance or {}).verdict == "relevant" and s2hit.path == SPEC_PATH,
    "first=" .. s1a:sub(1, 200) .. " second=" .. json.encode(s2):sub(1, 200))

-- k NEG-EMBED negative control: no reachable embedder (the named endpoint has
-- nothing listening). The refusal carries the resolver's own why and remedy
-- (resolve_embed_pair's verdict and TILLANDSIAS_EMBED_REMEDY), not a bare
-- "no embedding endpoint".
local nd = drive(SRC_ABS .. "/mcp/forge-plan.sh", { env = stock_env("http://localhost:9"),
    body = { { 3, "tools/call", zq } } })
local ne = envelope(nd[3])
local na = tostring(ne.answer or "")
T:arm("k NEG-EMBED with no reachable embedder the refusal carries the resolver's why/remedy",
    ne.confidence == "unsupported" and has(na, "why:") and has(na, "unreachable:embed-pair")
        and has(na, "remedy:") and has(na, "start-the-inference-service"),
    na:sub(1, 300))

-- e coverage
local known, unknown = {}, {}
for _, lane in ipairs(LANES) do known[lane.file:match("^([^/]+)/")] = true end
local listed = 0
-- fs.list names files only; the lanes are directories.
local dirs = T:must{ "find", SRC_ABS, "-mindepth", "1", "-maxdepth", "1", "-type", "d" }
for _, e in ipairs(text.lines(dirs.stdout or "")) do
    local n = e:match("([^/\\]+)$")
    if n and n ~= "mcp" then
        listed = listed + 1
        if not known[n] then unknown[#unknown + 1] = n end
    end
end
T:arm("f COVERAGE every lane directory is checked and the population is at least 5",
    #unknown == 0 and #LANES >= 5 and listed >= 5,
    "lanes=" .. #LANES .. " dirs=" .. listed .. " unchecked=" .. table.concat(unknown, ","))

-- f negative control: forge-plan removed from every lane in an overlay copy
local NEG = W.abs .. "/neg-overlay"
T:must{ "cp", "-Rp", SRC_ABS, NEG }
local NEG_REL = W.rel .. "/neg-overlay"
for _, lane in ipairs(LANES) do
    local f = NEG_REL .. "/" .. lane.file
    if lane.how == "codex" then
        local s = fs.read(f)
        -- the whole server line, env forwards included (2830-svmj)
        local stripped, n = s:gsub("\nforge%-plan[^\n]*\n", "\n")
        if n ~= 1 then T:arm("setup: the codex server list has exactly one forge-plan line", false, "matched " .. n) end
        fs.write(f, stripped)
    else
        local cfg = pj(fs.read(f))
        if lane.how == "opencode" then cfg.mcp["forge-plan"] = nil else cfg.mcpServers["forge-plan"] = nil end
        fs.write(f, json.encode(cfg))
    end
end
local wrongly = {}
for _, lane in ipairs(LANES) do
    if check_registered(lane, NEG) ~= nil then wrongly[#wrongly + 1] = lane.name end
end
T:arm("g NEG-REG an overlay copy without forge-plan fails (a) in every lane", #wrongly == 0,
    "still registered: " .. table.concat(wrongly, ","))

-- g negative control: a forge-plan.sh whose tools/list does not name experts_retrieve
local sh = fs.read(NEG_REL .. "/mcp/forge-plan.sh")
local renamed, nsub = sh:gsub('"name":"experts_retrieve"', '"name":"experts_retrieve_withdrawn"')
fs.write(NEG_REL .. "/mcp/forge-plan.sh", renamed)
local gd = drive(NEG .. "/mcp/forge-plan.sh")
T:arm("h NEG-TOOL a forge-plan.sh that does not list experts_retrieve fails (b)",
    nsub == 1 and gd[2] ~= nil and tool_listed(gd[2], "experts_retrieve") == nil,
    "substitutions=" .. nsub .. " listed=" .. tostring(tool_listed(gd[2], "experts_retrieve") ~= nil))

-- h the Local Router's coding agents may call it
local function router_ok(cfg)
    local bad = {}
    local ag = (cfg or {}).agent or {}
    for _, n in ipairs({ "lemon-coder", "lemon-delegate", "lemon-router" }) do
        if (((ag[n] or {}).tools) or {})["forge-plan_experts_retrieve"] ~= true then bad[#bad + 1] = n end
    end
    if type(((cfg or {}).mcp or {})["forge-plan"]) ~= "table" then bad[#bad + 1] = "mcp:forge-plan" end
    return #bad == 0, table.concat(bad, ",")
end
local rok, rwhy = router_ok(opencode_cfg)
local negcfg = pj(fs.read(SRC_REL .. "/opencode/config.json")) or {}
for _, n in ipairs({ "lemon-coder", "lemon-delegate", "lemon-router" }) do
    local tl = (((negcfg.agent or {})[n] or {}).tools) or {}
    tl["forge-plan_experts_retrieve"] = nil
end
local nok = router_ok(negcfg)
T:arm("i ROUTER lemon-coder, lemon-delegate and lemon-router have forge-plan_experts_retrieve on (and a copy without it fails)",
    rok and er_tool ~= nil and not nok, rwhy)

-- l R14 (order 2778-q569): the Experts descriptions ask for a STANDALONE
-- question naming the thing (session test 2766-76ha: bare follow-up hit@8
-- 2/10, agent-written standalone 9/10). Read from the REAL tools/list and the
-- installed opencode config; a copy with the guidance stripped must fail.
local GUIDE = "STANDALONE question"
local STANDALONE_TOOLS = { "experts_retrieve", "spec_answer", "methodology_ask" }
local function standalone_ok(resp, cfg)
    local bad = {}
    for _, n in ipairs(STANDALONE_TOOLS) do
        if not has((tool_listed(resp, n) or {}).description, GUIDE) then bad[#bad + 1] = n end
    end
    if not has((((cfg or {}).agent or {})["lemon-experts"] or {}).description, GUIDE) then bad[#bad + 1] = "lemon-experts" end
    return #bad == 0, table.concat(bad, ",")
end
local sok, swhy = standalone_ok(tools_resp, opencode_cfg)
local negresp = pj(json.encode(tools_resp or {})) or {}
for _, t in ipairs(((negresp.result or {}).tools) or {}) do
    if type(t.description) == "string" then t.description = t.description:gsub("STANDALONE question", "question") end
end
local negx = pj(json.encode(opencode_cfg or {})) or {}
local lx = (negx.agent or {})["lemon-experts"]
if lx and type(lx.description) == "string" then lx.description = lx.description:gsub("STANDALONE question", "question") end
local nsok = standalone_ok(negresp, negx)
T:arm("l STANDALONE experts_retrieve, spec_answer, methodology_ask and lemon-experts ask for a standalone question (and a stripped copy fails)",
    sok and tools_resp ~= nil and not nsok, "missing guidance: " .. swhy)

-- What the tool definition costs a Local Router turn (2763-q2jq item 2; the
-- Windows-small first-turn budget is 8192 tokens). ~4 chars per token.
if er_tool then
    local chars = #json.encode(er_tool)
    out.line("info: experts_retrieve tool definition " .. chars .. " chars, ~" .. math.floor((chars + 3) / 4) .. " tokens")
end

stub:kill()
T:finish{}
