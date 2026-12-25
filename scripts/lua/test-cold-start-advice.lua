#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2755-8jmx
--
-- test-cold-start-advice.lua — every "still preparing" reply tells an agent how to wait.
-- doris 2026-12-10: a model called browser.open 20-odd times, every 5-6 s, through one engine build.
-- A reply site is a Rust line that builds `"state": "preparing"` or `LaunchError::Preparing {`. Within
-- ten lines it calls the shared `wait_advice(`, or the line above says where the advice comes from:
-- `// cold-start-advice: <where>`.
--
-- Usage: tillandsias-plan script run scripts/lua/test-cold-start-advice.lua
-- Verdict: ok:cold-start-advice:<n> arms | violation:cold-start-advice:<n>-failed

local NAME, WINDOW = "cold-start-advice", 10

-- How many reply sites `src` has before its test module, and the lines of those with no advice.
local function scan(src)
    local lines, sites, bare = {}, 0, {}
    for _, l in ipairs(text.lines(src)) do
        l = l:gsub("\r$", "")
        if l:find("^mod tests") or l:find("^pub mod tests") then break end
        lines[#lines + 1] = l
    end
    for i, l in ipairs(lines) do
        local code = l:gsub("^%s+", "")
        local reply = code:find('"state":%s*"preparing"') or code:find("^return LaunchError::Preparing {")
            or code:find("^LaunchError::Preparing {")
        if reply and code:sub(1, 2) ~= "//" then
            sites = sites + 1
            local told = (lines[i - 1] or ""):find("// cold%-start%-advice: %S") ~= nil
            for k = i, math.min(i + WINDOW, #lines) do
                if lines[k]:find("wait_advice(", 1, true) then told = true end
            end
            if not told then bare[#bare + 1] = i end
        end
    end
    return sites, bare
end

local passed, failed = 0, 0
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else failed = failed + 1; out.line("FAIL: " .. name .. " — got: " .. tostring(got)) end
end

local r = proc.run({ argv = { "git", "ls-files", "--", "crates/*/src/*.rs" }, timeout_ms = 60000 })
if r.code ~= 0 then verdict.emit("refused:" .. NAME .. ":git-could-not-run", 1) end
local total, bare = 0, {}
for path in (r.stdout or ""):gmatch("[^\r\n]+") do
    local src = fs.read(path) or ""
    if src:find("preparing", 1, true) or src:find("LaunchError::Preparing", 1, true) then
        local n, b = scan(src)
        total = total + n
        for _, at in ipairs(b) do bare[#bare + 1] = path .. ":" .. at end
    end
end
arm("0 PREMISE the sources hold preparing replies to read", total >= 5, total)
arm("1 ADVICE every preparing reply says how to wait (wait_advice, or // cold-start-advice: above it)",
    #bare == 0, table.concat(bare, " "))
local SITE = 'fn f() {\n    json!({\n        "state": "preparing",\n        "m": "x",\n'
local n, b = scan(SITE .. "    })\n}\n")
arm("2 CONTROL a reply with no advice is found", n == 1 and #b == 1, n .. "/" .. #b)
n, b = scan(SITE .. '        "a": wait_advice(5, "t"),\n    })\n}\n')
arm("3 CONTROL a reply with the shared advice is not", n == 1 and #b == 0, n .. "/" .. #b)
n, b = scan("mod tests {\n" .. SITE)
arm("4 CONTROL a test module is not read", n == 0, n)

if failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
