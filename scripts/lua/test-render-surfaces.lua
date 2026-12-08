-- @trace order:2685-3262 order:2711-iykj
-- @env PATH
--
-- test-render-surfaces.lua: render-surfaces.lua must render, from a CAP, ONLY
-- what the forge can run, on every harness surface, and every surface must
-- carry the same core prompt.
--
-- Arms (presence and absence are both asserted, so an empty render fails):
--   npu    a fresh NPU record renders the lemonade agents, the vision and
--          delegate models and the experts provider. This is the premise:
--          without it the cpu arm's absences would pass on a renderer that
--          drops everything.
--   cpu    a fresh linux-cpu record renders no lemonade-router provider, no
--          lemon-* or Router * LemonadeLocal agent, no vision, image or
--          delegate, no lemon-* task grant, AND renders the four core MCPs on
--          opencode, claude, copilot and antigravity, plus the cloud agent.
--   stale  the NPU record past observed_at + max_age_secs renders like cpu
--          (retrieve-only), with forge-plan still present.
--   none   no record at all renders retrieve-only.
--   core   AGENTS.md holds the core prompt verbatim, and opencode lists the
--          same file first in its instructions.
--   media  (2711-iykj) a record with every media capability renders one
--          `media:` line each (image, tts, transcribe, music, Studio, Blender)
--          in AGENTS.md, the rendered core prompt and media-capabilities.txt;
--          the npu, cpu, stale and none renders list none and leave
--          media-capabilities.txt empty; and the media render's first-turn
--          block stays within the first-turn budget (the router's 8192-token
--          windows default, opencode-router.mjs CONTEXT_BUDGET) with every
--          media line at most MEDIA_LINE_MAX chars.
--
-- Verdict: ok:render-surfaces-fixture:<n> | violation:render-surfaces-fixture:<failed>/<n>

local fixture = require "common.fixture"
local root = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then verdict.emit("could-not-run:render-surfaces-fixture:no-plan-binary", 3) end

local TD = "scripts/lua/testdata/render-surfaces"
local NOW = "2026-12-08T12:05:00Z"
local STALE_NOW = "2026-12-08T13:00:00Z"
fs.mkdir("target")
fs.mkdir("target/render-surfaces-fixture")

local function render(tag, cap, now)
    local out = "target/render-surfaces-fixture/" .. tag
    local e = { RENDER_OUT = out, RENDER_NOW = now }
    if cap then e.RENDER_CAP = TD .. "/" .. cap end
    local r = proc.run{ argv = { PB, "script", "run", "scripts/lua/render-surfaces.lua" },
        cwd = root, env = e, timeout_ms = 60000 }
    local s = (r.stdout or "") .. (r.stderr or "")
    local okp, oc = pcall(json.parse, (pcall(fs.read, out .. "/opencode/config.json")) and fs.read(out .. "/opencode/config.json") or "")
    return { out = out, log = s, code = r.code, oc = okp and oc or nil }
end

local failed, n = {}, 0
local function check(name, cond, detail)
    n = n + 1
    if cond then
        log.raw("ok:   " .. name .. "\n")
    else
        failed[#failed + 1] = name
        log.raw("FAIL: " .. name .. (detail and ("  -- " .. detail) or "") .. "\n")
    end
end

local CORE_MCPS = { "forge-plan", "git-tools", "host-browser", "project-info" }
local MCP_SURFACES = { "claude/mcp.json", "copilot/mcp-config.json", "antigravity/mcp_config.json" }

local function has_lemon_agent(oc)
    for name, a in pairs(oc.agent or {}) do
        if name:match("^lemon%-") or name:match("LemonadeLocal") or tostring(a.model):match("^lemonade%-router/") then return name end
    end
end
local function has_lemon_grant(oc)
    for name, a in pairs(oc.agent or {}) do
        if type(a.permission) == "table" and type(a.permission.task) == "table" and a.permission.task["lemon-*"] then return name end
    end
end
local function text(o) return json.encode(o) end

local function assert_core(tag, r)
    for _, m in ipairs(CORE_MCPS) do
        check(tag .. ": opencode renders mcp " .. m, r.oc and r.oc.mcp and r.oc.mcp[m] ~= nil)
    end
    for _, rel in ipairs(MCP_SURFACES) do
        local okp, doc = pcall(json.parse, fs.read(r.out .. "/" .. rel))
        for _, m in ipairs(CORE_MCPS) do
            check(tag .. ": " .. rel .. " renders " .. m, okp and doc.mcpServers and doc.mcpServers[m] ~= nil)
        end
    end
    check(tag .. ": cloud agent rendered", r.oc and r.oc.agent and r.oc.agent["cloud-big-pickle"] ~= nil)
end

local function assert_no_local(tag, r)
    -- an absence on a render that never happened is no evidence: require it
    check(tag .. ": a config was rendered (premise of the absences below)", r.oc ~= nil and r.code == 0, r.log)
    local oc = r.oc or {}
    check(tag .. ": no lemonade-router provider", not (oc.provider or {})["lemonade-router"])
    check(tag .. ": no tillandsias-experts provider", not (oc.provider or {})["tillandsias-experts"])
    local la = has_lemon_agent(oc)
    check(tag .. ": no lemon-* / LemonadeLocal agent", la == nil, la)
    local lg = has_lemon_grant(oc)
    check(tag .. ": no lemon-* task grant", lg == nil, lg)
    local s = text(oc)
    check(tag .. ": no vision, image or delegate model", not s:find('"vision"', 1, true) and not s:find('"image"', 1, true)
        and not s:find('"delegate"', 1, true) and not s:find("lemon-delegate", 1, true))
end

-- npu: the premise
local npu = render("npu", "linux-npu.json", NOW)
check("npu: renderer answered ok:render-surfaces:live", npu.log:find("ok:render-surfaces:live", 1, true) ~= nil, npu.log)
check("npu: lemonade-router provider rendered", npu.oc and npu.oc.provider and npu.oc.provider["lemonade-router"] ~= nil)
check("npu: lemon-coder and Router LemonadeLocal rendered", npu.oc and npu.oc.agent and npu.oc.agent["lemon-coder"] ~= nil
    and npu.oc.agent["Router LemonadeLocal"] ~= nil)
check("npu: vision and delegate models rendered", npu.oc and npu.oc.provider and npu.oc.provider["lemonade-router"]
    and npu.oc.provider["lemonade-router"].models.vision ~= nil and npu.oc.provider["lemonade-router"].models.delegate ~= nil)
check("npu: experts provider rendered", npu.oc and npu.oc.provider and npu.oc.provider["tillandsias-experts"] ~= nil)
check("npu: lemon-* task grant kept", has_lemon_grant(npu.oc or {}) ~= nil)
assert_core("npu", npu)

-- cpu: the criterion
local cpu = render("cpu", "linux-cpu.json", NOW)
check("cpu: renderer answered ok:render-surfaces:live", cpu.log:find("ok:render-surfaces:live", 1, true) ~= nil, cpu.log)
assert_no_local("cpu", cpu)
assert_core("cpu", cpu)

-- stale: the NPU record, an hour old with max_age 600s
local stale = render("stale", "linux-npu.json", STALE_NOW)
check("stale: renders retrieve-only:stale", stale.log:find("retrieve-only:stale-", 1, true) ~= nil, stale.log)
assert_no_local("stale", stale)
assert_core("stale", stale)

-- none: no record
local none = render("none", nil, NOW)
check("none: renders retrieve-only:no-record", none.log:find("retrieve-only:no-record", 1, true) ~= nil, none.log)
assert_no_local("none", none)

-- core: one prompt, every lane
local core = fs.read("images/default/config-overlay/opencode/instructions/forge-core-prompt.md")
for _, tag in ipairs({ "npu", "cpu", "stale" }) do
    local r = ({ npu = npu, cpu = cpu, stale = stale })[tag]
    local am = fs.read(r.out .. "/AGENTS.md")
    check(tag .. ": AGENTS.md holds the core prompt verbatim", am:find(core:gsub("\n*$", ""), 1, true) ~= nil)
    check(tag .. ": opencode reads the same core prompt first", r.oc and r.oc.instructions
        and r.oc.instructions[1] == "/home/forge/.config-overlay/opencode/instructions/forge-core-prompt.md")
end

-- media: present -> listed, absent -> not listed, the budget holds
local FIRST_TURN_BUDGET_TOKENS = 8192
local MEDIA_LINE_MAX = 200
local med = render("media", "linux-media.json", NOW)
check("media: renderer answered ok:render-surfaces:live", med.log:find("ok:render-surfaces:live", 1, true) ~= nil, med.log)
local function readf(path) local okr, b = pcall(fs.read, path) return okr and b or "" end
local med_am, med_core, med_txt = readf(med.out .. "/AGENTS.md"), readf(med.out .. "/forge-core-prompt.md"), readf(med.out .. "/media-capabilities.txt")
local WANT = {
    "media: you can make images with Flux-2-Klein-4B, Flux-2-Klein-9B-GGUF, SD-Turbo, +1 more via POST /api/v1/images/generations on the lemonade relay",
    "media: you can speak text aloud (TTS) with kokoro-v1 via POST /api/v1/audio/speech on the lemonade relay",
    "media: you can transcribe audio (STT) with Whisper-Base, Whisper-Large-v3-Turbo via POST /api/v1/audio/transcriptions on the lemonade relay",
    "media: you can make music and sound effects with ACE-Step-Music",
    "media: Studio image pipelines (ComfyUI-style) are available",
    "media: headless Blender (blender -b) is available for 3D renders",
}
for i, line in ipairs(WANT) do
    check("media: AGENTS.md lists line " .. i, med_am:find(line .. "\n", 1, true) ~= nil, line)
    check("media: core prompt lists line " .. i, med_core:find(line .. "\n", 1, true) ~= nil, line)
    check("media: media-capabilities.txt lists line " .. i, med_txt:find(line .. "\n", 1, true) ~= nil, line)
    check("media: line " .. i .. " within " .. MEDIA_LINE_MAX .. " chars", #line <= MEDIA_LINE_MAX, tostring(#line))
end
local est = tonumber(med.log:match("first%-turn%-block: chars=%d+ est_tokens=(%d+)"))
check("media: first-turn block reported", est ~= nil, med.log)
check("media: first-turn block within " .. FIRST_TURN_BUDGET_TOKENS .. " tokens", est ~= nil and est <= FIRST_TURN_BUDGET_TOKENS, tostring(est))
check("media: first-turn block measured from the file", est == math.ceil(#med_am / 4), tostring(est) .. " vs " .. #med_am)
-- tellme about media prints the same lines, and says "none" on an empty list.
-- tellme runs in a sandboxed Lua world whose io.popen runs a real shell (the
-- shape of test-tellme-stale-cheatsheet.lua), so no image is built.
local TELLME = fs.read("images/default/cli/tellme") or ""
local SH = fixture.posix_shell()
local function tellme_media(list)
    local buf, stop = {}, {}
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", TILLANDSIAS_MEDIA_CAPABILITIES = root .. "/" .. list }
    local sink = { write = function(self, ...) for _, v in ipairs({ ... }) do buf[#buf + 1] = v end return self end,
        flush = function(self) return self end }
    local world = { string = string, table = table, math = math, ipairs = ipairs, pairs = pairs, select = select,
        tonumber = tonumber, tostring = tostring, type = type, arg = { [0] = "tellme", "about", "media" },
        io = { stdout = sink, stderr = sink, popen = function(c)
            local r = proc.run({ argv = { SH, "-s" }, stdin = c .. "\n", env = e, timeout_ms = 60000 })
            local o = r.stdout or ""
            return { read = function() local x = o; o = ""; return x end,
                close = function() return r.code == 0 or nil, "exit", r.code end }
        end },
        os = { getenv = function(n) return e[n] end, exit = function(c) stop.code = c; error(stop) end } }
    local f, why = load((TELLME:gsub("^#![^\n]*", "")), "=tellme", "t", world)
    if not f then return "load: " .. tostring(why), nil end
    local ok, got = pcall(f)
    if not ok and got ~= stop then return "error: " .. tostring(got), nil end
    return table.concat(buf), stop.code
end
local tm, tc = tellme_media(med.out .. "/media-capabilities.txt")
check("media: tellme about media prints every media line", tc == 0 and tm == med_txt and med_txt ~= "", tm)
local tn, tnc = tellme_media(cpu.out .. "/media-capabilities.txt")
check("cpu: tellme about media lists none", tnc == 0 and not tn:find("media:", 1, true) and tn:find("no local media tool", 1, true) ~= nil, tn)

for _, tag in ipairs({ "npu", "cpu", "stale", "none" }) do
    local r = ({ npu = npu, cpu = cpu, stale = stale, none = none })[tag]
    local am = readf(r.out .. "/AGENTS.md")
    check(tag .. ": AGENTS.md rendered (premise of the media absence)", am ~= "")
    check(tag .. ": AGENTS.md lists no media line", am ~= "" and not am:find("\nmedia:", 1, true))
    check(tag .. ": rendered core prompt lists no media line", not readf(r.out .. "/forge-core-prompt.md"):find("\nmedia:", 1, true))
    check(tag .. ": media-capabilities.txt empty", readf(r.out .. "/media-capabilities.txt") == "")
end

if #failed > 0 then
    verdict.emit("violation:render-surfaces-fixture:" .. #failed .. "/" .. n, 1, "  failed: " .. table.concat(failed, "; "))
end
verdict.emit("ok:render-surfaces-fixture:" .. n, 0)
