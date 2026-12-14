-- @trace order:1542-qkc8, order:1838-nwyn
--
-- test-typed-door-recipe-forwards-runtime-env.lua — the Linux detach recipe in
-- skills/advance-work-from-plan/SKILL.md section 5 forwards XDG_RUNTIME_DIR to the
-- typed door EXPLICITLY (order 1542-qkc8), and says so for the measured reason: the
-- door clears its environment, so toolbox/podman dies inside it without the
-- variable ("failed to initialize container tillandsias-builder", 2026-10-03).
-- Three things this control pins, none of them a host claim:
--   * the recipe passes the variable by the door's own supported --env form; it
--     never asserts the default run-door environment inherits it (1838-nwyn put
--     XDG_RUNTIME_DIR in ENV_BASE_PASSTHROUGH, and that policy has moved before —
--     the recipe must not depend on what the door happens to carry)
--   * exactly ONE --env, so no env allowlist grows here, and the macOS line stays
--     untouched because nothing was measured on it
--   * the archived 2026-10-03 receipts still say what the recipe says: the probe
--     exited 0 with --env, both without-env runs exited 1
-- PURE TEXT: it reads the recipe and the receipts, spawns nothing, creates no
-- scratch, so it runs on any host in milliseconds and leaves no children (a gate
-- step that left a process holding its pipe would be refused — 1924-dcoy).
--
--   1 the linux line carries --env "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR" BEFORE
--     --timeout-ms and keeps the rest of the detach form intact
--   2 the recipe passes exactly one --env, and it is that one (no allowlist)
--   3 the macos line is unchanged: no setsid, no --env, still ends in & disown
--   4 the recipe's own prose names order 1542-qkc8 and the cleared environment
--   5 no prose in the file claims the variable is inherited or already carried
--   6 the archived receipts agree with the recipe's account of them
--
-- GRAMMAR ok:typed-door-recipe-runtime-env:6 arms | violation:typed-door-recipe-runtime-env:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("typed-door-recipe-runtime-env")

local SKILL = "skills/advance-work-from-plan/SKILL.md"
local EVID = "plan/issues/evidence/typed-gate-runtime-env-20261003/"
local ENV_FLAG = '--env "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"'

local function read(path)
    local ok, s = pcall(fs.read, path)
    if not ok or type(s) ~= "string" then T:refuse("missing-input", path .. ": " .. tostring(s)) end
    return s
end

-- The detach fence: the only ```bash block carrying BOTH platforms' lines, so a
-- stray --env example elsewhere in the file cannot satisfy arm 1.
local function detach_fence(md)
    local inb, body = false, nil
    for _, ln in ipairs(text.lines(md)) do
        local t = text.trim(ln)
        if not inb then
            if text.starts_with(t, "```bash") then inb, body = true, {} end
        elseif text.starts_with(t, "```") then
            inb = false
            local s = table.concat(body or {}, "\n")
            if text.contains(s, "setsid nohup") and text.contains(s, "disown") then return s end
            body = nil
        elseif body then
            body[#body + 1] = ln
        end
    end
    return nil
end

local md = read(SKILL)
local fence = detach_fence(md)
if fence == nil then T:refuse("no-detach-fence", SKILL .. " has no ```bash block holding both the setsid and the disown line") end

-- Join the shell continuations, then collapse runs of spaces, so a recipe line is
-- ONE logical line and the literals below stay single-spaced.
local joined = ((fence:gsub("[\\][ \t]*\n[ \t]*", " ")):gsub("[ \t]+", " "))

local linux, macos
for _, ln in ipairs(text.lines(joined)) do
    local t = text.trim(ln)
    if linux == nil and text.starts_with(t, "setsid nohup tillandsias-plan run") then
        linux = t
    elseif macos == nil and text.starts_with(t, "nohup tillandsias-plan run") then
        macos = t
    end
end

local code = {}
for _, ln in ipairs(text.lines(joined)) do
    local t = text.trim(ln)
    if not text.starts_with(t, "#") then code[#code + 1] = t end
end
local n_env = 0
for _, ln in ipairs(code) do
    for _ in ln:gmatch("%-%-env") do n_env = n_env + 1 end
end

-- 1
local function before(s, a, b)
    local ia, ib = s:find(a, 1, true), s:find(b, 1, true)
    return ia ~= nil and ib ~= nil and ia < ib
end

T:arm('1 linux line forwards --env "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR" before --timeout-ms, detach form intact',
    linux ~= nil and text.contains(linux, ENV_FLAG) and before(linux, "--env", "--timeout-ms")
        and text.contains(linux, "setsid nohup tillandsias-plan run --json")
        and text.contains(linux, "--timeout-ms 5400000")
        and text.contains(linux, "-- bash <script-file>")
        and text.contains(linux, "< /dev/null > gate.status 2>&1 &"),
    "linux=" .. tostring(linux))

-- 2
T:arm("2 the recipe passes exactly one --env and it is XDG_RUNTIME_DIR (no env allowlist grows here)",
    n_env == 1 and text.contains(table.concat(code, "\n"), ENV_FLAG),
    "env_flags=" .. n_env .. " code_lines=" .. #code)

-- 3
T:arm("3 the macos line is unchanged: no setsid, no --env, still ends in & disown",
    macos ~= nil and not text.contains(macos, "setsid") and not text.contains(macos, "--env")
        and text.contains(macos, "nohup tillandsias-plan run --json --timeout-ms 5400000 -- bash <script-file>")
        and text.contains(macos, "< /dev/null > gate.status 2>&1 & disown"),
    "macos=" .. tostring(macos))

-- 4
T:arm("4 the recipe's own prose names order 1542-qkc8 and the door's cleared environment",
    text.contains(fence, "1542-qkc8") and text.contains(fence:lower(), "clears its environment"),
    "order_named=" .. tostring(text.contains(fence, "1542-qkc8")) .. " reason_named=" .. tostring(text.contains(fence:lower(), "clears its environment")))

-- 5
local FORBIDDEN = {
    "inherits xdg_runtime_dir", "inherited xdg_runtime_dir",
    "already carries xdg_runtime_dir", "already has xdg_runtime_dir",
    "xdg_runtime_dir is inherited", "the door inherits xdg_runtime_dir",
    "default env carries xdg_runtime_dir", "inherited by default",
}
local low = md:lower()
local hits = {}
for _, p in ipairs(FORBIDDEN) do
    if text.contains(low, p) then hits[#hits + 1] = p end
end
T:arm("5 no prose claims XDG_RUNTIME_DIR is inherited or already carried by the door",
    #hits == 0, table.concat(hits, ", "))

-- 6
local probe = read(EVID .. "with-runtime-env-probe.json")
local noenv1 = read(EVID .. "without-runtime-env-first.json")
local noenv2 = read(EVID .. "without-runtime-env-repeat.json")
local logf = read(EVID .. "without-runtime-env.log")
local gate = read(EVID .. "with-runtime-env-full-gate-and-claim.json")
local function code_of(s) return s:match('"code":%s*(-?%d+)') end
local function ok_of(s) return s:match('"ok":%s*(%a+)') end

T:arm("6 the archived 2026-10-03 receipts agree: probe ok with --env, both without-env runs exited 1, log names the container failure",
    code_of(probe) == "0" and ok_of(probe) == "true"
        and text.contains(probe, '"argv":["toolbox","run","--container","tillandsias-builder","true"]')
        and code_of(noenv1) == "1" and ok_of(noenv1) == "false" and text.contains(noenv1, '"status":"exited"')
        and code_of(noenv2) == "1" and ok_of(noenv2) == "false" and text.contains(noenv2, '"status":"exited"')
        and text.contains(logf, "failed to initialize container tillandsias-builder")
        and code_of(gate) == "0" and ok_of(gate) == "true",
    "probe=" .. tostring(code_of(probe)) .. "/" .. tostring(ok_of(probe))
        .. " noenv=" .. tostring(code_of(noenv1)) .. "," .. tostring(code_of(noenv2))
        .. " gate=" .. tostring(code_of(gate)))

T:finish()