-- hidden test for conv-proc-run-timeout. proc.run is replaced by a stub that,
-- like the real door, RAISES on a field it does not know.
local function fail(why) verdict.emit("violation:conv-proc-run-timeout:" .. why, 1) end
local KNOWN = { argv = 1, cwd = 1, env = 1, env_unset = 1, stdin = 1, timeout_ms = 1, group = 1, detach = 1, capture_bytes = 1 }
local scenario, seen_timeout
proc = {
    run = function(spec)
        for k in pairs(spec) do
            if not KNOWN[k] then error("proc.run: unknown field '" .. tostring(k) .. "'") end
        end
        seen_timeout = spec.timeout_ms
        if scenario == "up" then return { status = "exited", code = 0, ok = true, stdout = "", stderr = "" } end
        if scenario == "down" then return { status = "exited", code = 1, ok = false, stdout = "", stderr = "" } end
        return { status = "timed_out", after_ms = 5000, ok = false, stdout = "", stderr = "" }
    end,
}
local ok, M = pcall(require, "probe")
if not ok then fail("module does not load") end
local function run(s)
    scenario = s
    local pok, line, code = pcall(M.probe)
    if not pok then fail("probe raised: " .. tostring(line)) end
    return line, code
end
local l, c = run("up")
if l ~= "ok:probe:up" or c ~= 0 then fail("up gave " .. tostring(l)) end
if seen_timeout ~= 5000 then fail("deadline is not 5000 ms") end
l, c = run("down")
if l ~= "violation:probe:down" or c ~= 1 then fail("down gave " .. tostring(l)) end
l, c = run("timeout")
if l ~= "could-not-run:probe:timed-out" or c ~= 3 then fail("timeout gave " .. tostring(l) .. " exit " .. tostring(c)) end
verdict.emit("ok:conv-proc-run-timeout", 0)
