-- Fixture for tillandsias-mcp-call (order 3036-4fey). Stock Lua 5.4 + socat,
-- so it runs in the forge image: `lua test-tillandsias-mcp-call.lua <helper>`.
-- Prints one ok: line per arm and `ok:tillandsias-mcp-call:N/N`; exits 1 on
-- the first failure. Arms: a good result, isError, a JSON-RPC error, a slow
-- call waited for, the args reaching the tool, bad args, no socket.
local helper = arg[1] or "tillandsias-mcp-call"
local here = (arg[0]:match("^(.*)/") or ".")
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local dir = os.tmpname(); os.remove(dir); assert(os.execute("mkdir -p " .. q(dir)))
local sock = dir .. "/mcp.sock"
local function run(cmd)
    local h = io.popen(cmd .. " 2>" .. q(dir .. "/err"))
    local out = h:read("a")
    local _, _, code = h:close()
    local e = io.open(dir .. "/err"):read("a")
    return out, e, code
end
local passed, total = 0, 0
local function arm(name, cond, detail)
    total = total + 1
    if not cond then
        io.write("FAIL: ", name, ": ", detail, "\n")
        os.execute("pkill -f " .. q("UNIX-LISTEN:" .. sock) .. "; rm -rf " .. q(dir))
        os.exit(1)
    end
    passed = passed + 1
    io.write("ok: ", name, "\n")
end
local env = "TILLANDSIAS_CONTROL_SOCKET=" .. q(sock) .. " "
local call = function(rest) return run(env .. "lua " .. q(helper) .. " " .. rest) end

-- The premise first: with no socket, the helper says so (exit 3).
local out, err, code = call("studio.status @/dev/null")
arm("no socket: exit 3, named", code == 3 and err:find("no lane socket", 1, true), ("code=%s err=%s"):format(code, err))

os.execute("socat UNIX-LISTEN:" .. q(sock) .. ",fork EXEC:" .. q("lua " .. here .. "/mcp-call-stub-lane.lua") .. " >/dev/null 2>&1 &")
for _ = 1, 50 do if os.execute("test -S " .. q(sock)) then break end os.execute("sleep 0.1") end

out, err, code = call("ok.status @/dev/null")
arm("a good result prints its text, exit 0", code == 0 and out == "ran ok.status with {} é\n", ("code=%s out=%q err=%s"):format(code, out, err))

local af = dir .. "/args.json"
local w = io.open(af, "w"); w:write('{\n  "prompt": "a pot",\n  "n": 7\n}\n'); w:close()
out, err, code = call("ok.generate @" .. q(af))
arm("@args.json reaches the tool", code == 0 and out:find('"prompt": "a pot"', 1, true) and out:find('"n": 7', 1, true), ("code=%s out=%q"):format(code, out))

out, err, code = call("ok.inline " .. q('{"x":"it\'s"}'))
arm("inline JSON args reach the tool", code == 0 and out:find([["x":"it's"]], 1, true), ("code=%s out=%q"):format(code, out))

out, err, code = call("iserror.status @/dev/null")
arm("isError: exit 1, text on stderr", code == 1 and out == "" and err:find("studio is not running", 1, true), ("code=%s out=%q err=%s"):format(code, out, err))

out, err, code = call("rpcerror.nope @/dev/null")
arm("a JSON-RPC error: exit 1, message and code", code == 1 and err:find("unknown tool (code -32601)", 1, true), ("code=%s err=%s"):format(code, err))

local t0 = os.time()
out, err, code = call("slow.render @/dev/null")
arm("a slow call is waited for, and returns when answered", code == 0 and out:find("ran slow.render", 1, true) and os.time() - t0 < 10, ("code=%s out=%q took=%ds"):format(code, out, os.time() - t0))

out, err, code = run("printf %s " .. q('{"via":"stdin"}') .. " | " .. env .. "lua " .. q(helper) .. " ok.piped @-")
arm("@- reads the args from stdin", code == 0 and out:find([["via":"stdin"]], 1, true), ("code=%s out=%q err=%s"):format(code, out, err))

out, err, code = call("--timeout 1 slow.render @/dev/null")
arm("--timeout shorter than the call: exit 4, named", code == 4 and err:find("within --timeout 1 s", 1, true), ("code=%s err=%s"):format(code, err))

-- A lane that takes the connection and closes it without answering: exit 3,
-- promptly (the feeder must not hold the helper open).
local dead = dir .. "/dead.sock"
os.execute("socat UNIX-LISTEN:" .. q(dead) .. ",fork EXEC:true >/dev/null 2>&1 &")
for _ = 1, 50 do if os.execute("test -S " .. q(dead)) then break end os.execute("sleep 0.1") end
t0 = os.time()
out, err, code = run("TILLANDSIAS_CONTROL_SOCKET=" .. q(dead) .. " lua " .. q(helper) .. " ok.status @/dev/null")
os.execute("pkill -f " .. q("UNIX-LISTEN:" .. dead))
arm("a lane that closes without answering: exit 3, promptly", code == 3 and err:find("host_lane=stale", 1, true) and os.time() - t0 < 10, ("code=%s took=%ds err=%s"):format(code, os.time() - t0, err))

out, err, code = call("ok.status " .. q("[1,2]"))
arm("args that are not an object: exit 2", code == 2 and err:find("JSON object", 1, true), ("code=%s err=%s"):format(code, err))

out, err, code = call("ok.status @" .. q(dir .. "/missing.json"))
arm("an unreadable args file: exit 2", code == 2 and err:find("cannot read the args file", 1, true), ("code=%s err=%s"):format(code, err))

os.execute("pkill -f " .. q("UNIX-LISTEN:" .. sock) .. "; rm -rf " .. q(dir))
io.write(("ok:tillandsias-mcp-call:%d/%d\n"):format(passed, total))
