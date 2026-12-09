-- @trace order:2719-psdf, spec:inference-container, spec:inference-engine-slots
--
-- test-inference-lemonade-only.lua — the inference image runs ONE supervised
-- server, Lemonade (lemond). The ollama daemon, its self-install and the
-- TILLANDSIAS_INFERENCE_ENGINE ollama/llama-server slot are gone; :11434 stays an
-- address, answered by lemond's Ollama-compatible routes through a caddy proxy
-- that serves no model. STATIC over images/inference (code lines only: a comment
-- recording the history is not the defect); no download, no container.
--
--   1 no ollama daemon, install or OLLAMA_* env in the image's code
--   2 the entrypoint supervises lemond's PID, last, and a failed lane is fatal
--   3 the lane records lemond's PID and has no opt-out of its own
--   4 :11434 is a reverse proxy to lemond, copied into the image
--   5 the retired helpers (llama-server slot, preload, tuning, integrity,
--     decode floor, stall watchdog) are neither shipped nor copied
--   each arm also runs on a seeded copy of its input, which must go red
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-only.lua
-- Verdict: ok:inference-lemonade-only:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("inference-lemonade-only")

local DIR = "images/inference/"
local function code_of(src)
    local out = {}
    for l in (src:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        if not l:match("^%s*#") then out[#out + 1] = l end
    end
    return "\n" .. table.concat(out, "\n") .. "\n"
end
local function read(p) return fs.read(DIR .. p) or "" end

local EP, LANE, CF, SHIM = read("entrypoint.sh"), read("lemonade-lane.sh"), read("Containerfile"), read("lemonade-ollama.Caddyfile")

-- 1 ---------------------------------------------------------------------
local function no_ollama(...)
    for _, src in ipairs{ ... } do
        local c = code_of(src)
        -- "ollama " .. "serve": the closure greps the tree for the joined text.
        for _, bad in ipairs{ "ollama " .. "serve", "ollama pull", "ollama list", "OLLAMA_", "ollama-linux-", "/usr/bin/ollama" } do
            if text.contains(c, bad) then return false, bad end
        end
    end
    return true
end
local ok1, why1 = no_ollama(EP, LANE, CF)
T:arm("1 no ollama daemon, install or OLLAMA_* env in the image code", ok1, "found: " .. tostring(why1))
T:arm("1 SEEDED an entrypoint that starts the daemon is red", not no_ollama(EP .. "\nollama " .. "serve &\n"), "the check cannot see a daemon")

-- 2 ---------------------------------------------------------------------
local function supervises_lemond(src)
    local lines = {}
    for l in code_of(src):gmatch("[^\n]+") do
        local t = text.trim(l)
        if t ~= "" then lines[#lines + 1] = t end
    end
    local last_two = (lines[#lines - 1] or "") .. " ; " .. (lines[#lines] or "")
    local fatal = code_of(src):find('if ! tillandsias_lemonade_lane; then\n[^\n]*FATAL[^\n]*\n%s*exit 1\n') ~= nil
    return last_two == '. /usr/local/bin/tillandsias-supervise.sh ; tillandsias_supervise "$LEMONADE_PID"' and fatal, last_two
end
local ok2, got2 = supervises_lemond(EP)
T:arm("2 the entrypoint ends supervising lemond, and a failed lane exits 1", ok2, got2)
T:arm("2 SEEDED supervising another PID is red",
    not supervises_lemond((EP:gsub('tillandsias_supervise "%$LEMONADE_PID"', 'tillandsias_supervise "$OTHER_PID"'))), "the check accepts any PID")

-- 3 ---------------------------------------------------------------------
local function lane_ok(src)
    local c = code_of(src)
    return c:find('exec "%$LEMONADE_BIN"') ~= nil and text.contains(c, "LEMONADE_PID=$!")
        and text.contains(c, "tillandsias_lemonade_install || return 1")
        and not text.contains(c, "TILLANDSIAS_LEMONADE:-1")
end
T:arm("3 the lane execs lemond, records its PID, and has no opt-out of its own", lane_ok(LANE), "see lemonade-lane.sh")
T:arm("3 SEEDED an install failure that returns 0 is red",
    not lane_ok((LANE:gsub("tillandsias_lemonade_install || return 1", "tillandsias_lemonade_install || return 0", 1))), "the check accepts a swallowed failure")

-- 4 ---------------------------------------------------------------------
local function shim_ok(shim, cf)
    local c = code_of(shim)
    return text.contains(c, ":11434 {") and text.contains(c, "reverse_proxy localhost:{$LEMONADE_PORT}")
        and not text.contains(c, "respond ")
        and text.contains(cf, "COPY lemonade-ollama.Caddyfile /usr/local/share/tillandsias/lemonade-ollama.Caddyfile")
        and text.contains(code_of(LANE), "caddy run --adapter caddyfile --config \"$LEMONADE_COMPAT_SHIM\" &")
end
T:arm("4 :11434 is a reverse proxy to lemond, shipped and started", shim_ok(SHIM, CF), "see lemonade-ollama.Caddyfile / Containerfile / lemonade-lane.sh")
T:arm("4 SEEDED a shim that answers on its own is red",
    not shim_ok(SHIM .. "\n:11434 {\n\trespond `{\"version\":\"x\"}` 200\n}\n", CF), "a self-answering shim passed")

-- 5 ---------------------------------------------------------------------
local RETIRED = { "llama-server-lane.sh", "llama-server.Caddyfile", "preload-policy.sh", "engine-tuning.sh",
    "engine-integrity.sh", "decode-floor-pin.sh", "gpu-stall-watchdog.sh" }
local function none_retired(cf)
    for _, f in ipairs(RETIRED) do
        if fs.exists(DIR .. f) or text.contains(code_of(cf), "COPY " .. f) then return false, f end
    end
    return true
end
local ok5, why5 = none_retired(CF)
T:arm("5 the retired ollama-era helpers are neither shipped nor copied", ok5, "still present: " .. tostring(why5))
T:arm("5 SEEDED a Containerfile copying one is red", not none_retired(CF .. "\nCOPY engine-tuning.sh /x\n"), "the check cannot see a COPY")

T:finish()
