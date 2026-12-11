-- @trace order:2774-d5e3
-- @env TILLANDSIAS_PLAN_BIN
--
-- test-no-loopback-ip-literal.lua — drives check-no-loopback-ip-literal.lua
-- against the live tree and against planted scratch trees.
--
--   1 the live images/default tree is clean
--   2 NEGATIVE CONTROL: a planted 127.0.0.1 default in a .sh library fails
--   3 NEGATIVE CONTROL: a planted 127.0.0.1 default in an extensionless cli fails
--   4 a 127.0.0.1 on a comment line (#, --, //) passes
--   5 prose (a .md, a cheatsheet) passes
--   6 a test- file passes
--   7 NEGATIVE CONTROL: a new literal in an allowlisted file still fails
--
-- Verdict: ok:no-loopback-ip-literal-fixture:7 | violation:no-loopback-ip-literal-fixture:<n> failed

local root = text.trim(proc.run{ argv = { "pwd", "-P" } }.stdout or "")
local bin = env.get("TILLANDSIAS_PLAN_BIN") or (root .. "/target/release/tillandsias-plan")
if not fs.exists(bin) then bin = "tillandsias-plan" end
local pass, failn = 0, 0
local function ok(m) pass = pass + 1; out.line("  [OK]   " .. m) end
local function bad(m) failn = failn + 1; out.line("  [FAIL] " .. m) end

local rel = "target/plan-scratch/loopback-lit-" .. tostring(time.now_ms())
local S = root .. "/" .. rel
local function check(dir)
    local r = proc.run{ argv = { bin, "script", "run", "scripts/lua/check-no-loopback-ip-literal.lua", "--", dir },
        cwd = root, timeout_ms = 30000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local n = 0
local function tree(files)
    n = n + 1
    local d = rel .. "/t" .. n
    for path, body in pairs(files) do
        local full = d .. "/images/default/" .. path
        proc.run{ argv = { "mkdir", "-p", (root .. "/" .. full):match("^(.*)/[^/]+$") } }
        fs.write(full, body)
    end
    return root .. "/" .. d
end
local function expect(name, want_fail, files)
    local code, o = check(tree(files))
    if (code ~= 0) == want_fail then ok(name) else bad(name .. " (rc " .. tostring(code) .. "): " .. o) end
end

local code, o = check(root)
if code == 0 then ok("1 the live images/default tree is clean") else bad("1 live tree: " .. o) end
expect("2 a planted .sh default fails", true,
    { ["lib-x.sh"] = 'ep="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://127.0.0.1:11434}"\n' })
expect("3 a planted extensionless cli default fails", true,
    { ["cli/x"] = 'local U = env("X") or "http://127.0.0.1:11436"\n' })
expect("4 comment lines pass", false,
    { ["lib-x.sh"] = "# was http://127.0.0.1:11434\n", ["cli/x"] = "-- 127.0.0.1\n", ["x.js"] = "  // 127.0.0.1\n" })
expect("5 prose passes", false,
    { ["notes.md"] = "curl http://127.0.0.1:1\n", ["cheatsheets/a/b.txt"] = "127.0.0.1\n" })
expect("6 a test- file passes", false, { ["test-x.sh"] = "u=http://127.0.0.1:9\n" })
expect("7 a new literal in an allowlisted file fails", true,
    { ["sse-keepalive-proxy.js"] = "const a = '127.0.0.1:4097';\nconst b = 'http://127.0.0.1:9';\n" })

proc.run{ argv = { "find", S, "-delete" }, timeout_ms = 60000 }
if failn > 0 then verdict.emit("violation:no-loopback-ip-literal-fixture:" .. failn .. " failed", 1) end
verdict.emit("ok:no-loopback-ip-literal-fixture:" .. pass, 0)
