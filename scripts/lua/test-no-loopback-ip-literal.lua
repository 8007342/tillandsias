#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2774-d5e3
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_NLIL_SKEW_CHECKOUT PATH HOME
--
-- test-no-loopback-ip-literal.lua — drives check-no-loopback-ip-literal.lua
-- against the live tree and against planted scratch trees.
--
--   0 STALE: a binary not built from this tree's crates answers the named
--     skip skip:no-loopback-ip-literal-fixture:stale-plan-binary (rc 0, NO arm
--     runs, nothing is claimed passed); arm 0 proves the guard by planting a
--     skewed checkout and asserting the child skips by that name with no arm
--     output. A skip, not could-not-run: the landing queue runs before-gate
--     litmus on its pre-refresh binary (2835-yu7t) and counted could-not-run
--     red, evicting #2353 twice for a binary this very PR makes stale.
--   1 the live images/default tree is clean
--   2 NEGATIVE CONTROL: a planted 127.0.0.1 default in a .sh library fails
--   3 NEGATIVE CONTROL: a planted 127.0.0.1 default in an extensionless cli fails
--   4 a 127.0.0.1 on a comment line (#, --, //) passes
--   5 prose (a .md, a cheatsheet) passes
--   6 a test- file passes
--   7 NEGATIVE CONTROL: a new literal in an allowlisted file still fails
--
-- FALLBACK ARMS (coordinator review on #2353): every default moved to
-- `localhost` points at an IPv4-ONLY listener (dev inference --publish
-- 127.0.0.1:11434, distro ollama OLLAMA_HOST=127.0.0.1:11434, expert-serve
-- TcpListener::bind(("127.0.0.1", port))), and the forge's /etc/hosts lists
-- ::1 first. So each client the image uses for those defaults is driven, by
-- name, at a real python3 listener bound 127.0.0.1 on an ephemeral port. CPU only.
--   8 localhost resolves ::1 FIRST here (else 9-11 would be vacuous)
--   9 curl reaches it via localhost (lib-embed-endpoint probe, tellme,
--     check-local-expert-health, inference-state.lua)
--  10 bash /dev/tcp/localhost reaches it (lib-common expert-serve probe)
--  11 tillandsias-plan's Rust client (pipeline::http_get_ok, the same
--     find_map-over-addresses connect as http_post_json) reaches it: experts-probe
--     reports the embeddings endpoint answers
--  12 NEGATIVE CONTROL: a client pinned to the first address (curl -6) is
--     refused, so 9-11 measure fallback and not a dual-stack listener
--  Without python3, or where localhost is not ::1 first, 8-12 each pass as a
--  named skip (skip:no-loopback-ip-literal-fixture:arms-8-12:<why>).
--
-- Verdict: ok:no-loopback-ip-literal-fixture:13 | skip:no-loopback-ip-literal-fixture:stale-plan-binary | violation:no-loopback-ip-literal-fixture:<n> failed

local root = require("common.fixture").repo_root()
-- run 312 (macuahuitl) evicted this on arm 11: the old fallback chain was
-- TILLANDSIAS_PLAN_BIN, then <root>/target/release, then whatever
-- `tillandsias-plan` is on PATH, so the gate could measure an older installed
-- binary rather than the tree's. Take the runner the gate hands every decider
-- (TILLANDSIAS_SCRIPT_RUNNER_BIN, 1570-mxcg), then the shared probe; never a bare
-- PATH name. Arm 11 names the binary and its --version when it fails.
local fx = require("common.fixture")
local bin
if fx.named_plan_binary then bin = fx.named_plan_binary() end
if not bin or bin == "" then
    bin = env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "" -- plan-bin-env-ok: before 2815-heta's named_plan_binary lands
end
if bin == "" then bin = fx.plan_binary() end
local bin_version = "unresolved"
if bin ~= "" then
    local vr = proc.run{ argv = { bin, "--version" }, timeout_ms = 30000 }
    bin_version = (vr.status == "exited" and (vr.stdout or ""):gsub("%s+$", "")) or ("did-not-run:" .. tostring(vr.status))
end
local pass, failn = 0, 0
local function ok(m) pass = pass + 1; out.line("  [OK]   " .. m) end
local function bad(m) failn = failn + 1; out.line("  [FAIL] " .. m) end

-- 0 STALE (#2353 in the landing queue): arm 11 drives the binary's Rust
-- client, so a binary not built from THIS tree's crates/tillandsias-plan
-- measures other code. The test is the LAND QUEUE'S OWN label check
-- (scripts/land-queue.sh plan_label_skew, 2835-yu7t): the binary's build-id
-- (baked by build.rs) must equal its source-revision of this checkout's
-- crates/tillandsias-plan, compared on the hash after the last `+`. A binary
-- that cannot answer either is stale too (unknown), never fresh.
-- It used to ask images/default/lib-expert-capability.sh for
-- TILLANDSIAS_EXPERT_CAP_SKEW, which keys on MORE than the label (the
-- capabilities set against capabilities.txt, and a /dev/shm build-in-flight
-- state file: pending-build / relaunch-required) and fails OPEN when the
-- helper cannot test the checkout (co="" leaves skew=none). Run 320 skipped a
-- binary the queue had just proven current; run 321 let a stale
-- target/release binary through to arm 11. One check, the queue's, ends both.
-- TILLANDSIAS_NLIL_SKEW_CHECKOUT points the check at another checkout; arm 0
-- uses it as the negative control.
local NAME = "no-loopback-ip-literal-fixture"
local SKEW_CHECKOUT = env.get("TILLANDSIAS_NLIL_SKEW_CHECKOUT")
local srel = "target/plan-scratch/loopback-skew-" .. tostring(time.now_ms())
proc.run{ argv = { "mkdir", "-p", root .. "/" .. srel } }
local function label(argv)
    local r = proc.run{ argv = argv, stdin = "", timeout_ms = 30000 }
    if r.status ~= "exited" or r.code ~= 0 then return "" end
    local l = ((r.stdout or "") .. "\n"):match("^([^\n]*)") or ""
    return ((l:match("([^+]*)$") or ""):gsub("[^%w]", ""))
end
local want, have = "", ""
if bin ~= "" then
    want = label({ bin, "source-revision", (SKEW_CHECKOUT or root) .. "/crates/tillandsias-plan" })
    have = label({ bin, "build-id" })
end
local SKEW = (bin == "" and "no-plan-binary") or ((want ~= "" and want == have) and "none")
    or ("want=" .. (want ~= "" and want or "unknown") .. ":have=" .. (have ~= "" and have or "unknown"))
out.line("label: " .. (bin ~= "" and bin or "<no plan binary>") .. " build-id=" .. (have ~= "" and have or "unknown")
    .. " source-revision=" .. (want ~= "" and want or "unknown") .. " skew=" .. SKEW)
if SKEW ~= "none" then
    proc.run{ argv = { "rm", "-rf", root .. "/" .. srel } }
    out.line("why: " .. (bin ~= "" and bin or "<no plan binary>") .. " " .. bin_version .. " was not built from this checkout's crates/tillandsias-plan (skew: " .. SKEW
        .. "), so arm 11 would test another client; remedy: toolbox run -c tillandsias-builder cargo build --release -p tillandsias-plan, then rerun")
    verdict.emit("skip:" .. NAME .. ":stale-plan-binary", 0)
end
if SKEW_CHECKOUT then proc.run{ argv = { "rm", "-rf", root .. "/" .. srel } }; verdict.emit("ok:" .. NAME .. ":skew-none", 0) end
do
    local co = root .. "/" .. srel .. "/checkout"
    proc.run{ argv = { "mkdir", "-p", co .. "/crates" } }
    proc.run{ argv = { "cp", "-R", root .. "/crates/tillandsias-plan", co .. "/crates/tillandsias-plan" } }
    local mrel = srel .. "/checkout/crates/tillandsias-plan/src/main.rs"
    fs.write(mrel, fs.read(mrel) .. "\n// 2774-d5e3 stale-binary negative control\n")
    local child = proc.run{ argv = { bin, "script", "run", "scripts/lua/test-no-loopback-ip-literal.lua" }, cwd = root, timeout_ms = 120000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = bin, TILLANDSIAS_NLIL_SKEW_CHECKOUT = co } }
    local cout = child.stdout or ""
    local last = (cout:gsub("%s+$", "")):match("([^\n]*)$") or ""
    local fine = child.code == 0 and last == "skip:" .. NAME .. ":stale-plan-binary"
        and not cout:find("[FAIL]", 1, true) and not cout:find("[OK]", 1, true) and not cout:find("ok:" .. NAME, 1, true)
    if fine then ok("0 STALE a binary built from other sources skips as skip:" .. NAME .. ":stale-plan-binary, no arm runs or passes")
    else bad("0 STALE negative control :: rc=" .. tostring(child.code) .. " " .. cout:sub(-300)) end
    proc.run{ argv = { "rm", "-rf", root .. "/" .. srel } }
end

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

-- ── fallback arms ──────────────────────────────────────────────────────────
proc.run{ argv = { "mkdir", "-p", S .. "/v4" } }
fs.write(rel .. "/v4/srv.py", table.concat({
    "import http.server, sys",
    "class H(http.server.BaseHTTPRequestHandler):",
    "    def do_GET(self):",
    "        b = b'{\"object\":\"list\",\"data\":[{\"id\":\"m\"}]}'",
    "        self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)",
    "    def log_message(self, *a): pass",
    "s = http.server.HTTPServer(('127.0.0.1', 0), H)",
    "open(sys.argv[1], 'w').write(str(s.server_address[1]))",
    "s.serve_forever()",
}, "\n") .. "\n")
-- drive.sh <dir> <plan bin>: one line per arm, `<arm>=<0|1>`.
fs.write(rel .. "/v4/drive.sh", table.concat({
    "d=\"$1\"; bin=\"$2\"",
    "command -v python3 >/dev/null 2>&1 || { echo nopy=1; exit 0; }",
    "first=\"$(getent ahosts localhost 2>/dev/null | awk 'NR==1{print $1}')\"",
    "[ \"$first\" = ::1 ] || { echo not6first=1; exit 0; }",
    "python3 \"$d/srv.py\" \"$d/port\" & pid=$!",
    "for i in 1 2 3 4 5 6 7 8 9 10 20 30 40 50; do [ -s \"$d/port\" ] && break; sleep 0.1; done",
    "P=\"$(cat \"$d/port\" 2>/dev/null)\"",
    "echo first6=1",
    "curl -fsS -m 3 -o /dev/null \"http://localhost:$P/v1/models\" && echo curl=1 || echo curl=0",
    "(exec 3<>\"/dev/tcp/localhost/$P\") 2>/dev/null && echo devtcp=1 || echo devtcp=0",
    -- l1=ready|no-index both mean /models answered; only the index differs by
    -- host (run 326: macuahuitl publishes one, so the no-spec-index advice
    -- this used to grep never printed). unreachable still fails.
    "TILLANDSIAS_EMBED_ENDPOINT=\"http://localhost:$P/v1\" \"$bin\" experts-probe 2>&1 | grep -Eq '^experts_probe: .* l1=(ready|no-index) ' && echo plan=1 || echo plan=0",
    "curl -6 -fsS -m 3 -o /dev/null \"http://localhost:$P/v1/models\" 2>/dev/null && echo pinned=1 || echo pinned=0",
    "kill $pid 2>/dev/null; wait $pid 2>/dev/null; exit 0",
}, "\n") .. "\n")
local dr = proc.run{ argv = { require("common.fixture").posix_shell(), S .. "/v4/drive.sh", S .. "/v4", bin }, cwd = root, timeout_ms = 30000 }
local v = {}
if dr.status == "exited" then
    for k, x in (dr.stdout or ""):gmatch("(%w+)=(%d)") do v[k] = x end
end
local function arm(name, cond) if cond then ok(name) else bad(name .. " :: " .. (dr.stdout or "") .. (dr.stderr or "")) end end
-- A host without python3 (macOS gate, msys) or whose localhost is not ::1
-- first cannot run 8-12 meaningfully: each counts as a NAMED skip, so the
-- verdict stays ok:...:12 and the binding has one form.
local skip = (v.nopy == "1" and "no-python3") or (v.not6first == "1" and "localhost-not-ipv6-first") or nil
if skip then
    out.line("skip:no-loopback-ip-literal-fixture:arms-8-12:" .. skip)
    for _, n in ipairs({ "8", "9", "10", "11", "12" }) do ok(n .. " skipped: " .. skip) end
else
arm("8 localhost resolves ::1 first", v.first6 == "1")
arm("9 curl reaches an IPv4-only listener via localhost", v.curl == "1")
arm("10 bash /dev/tcp/localhost reaches it", v.devtcp == "1")
arm("11 tillandsias-plan's Rust client reaches it (bin=" .. bin .. " " .. bin_version .. ")", bin ~= "" and v.plan == "1")
arm("12 NEGATIVE CONTROL: a first-address-only client (curl -6) is refused", v.pinned == "0")
end

proc.run{ argv = { "find", S, "-delete" }, timeout_ms = 60000 }
if failn > 0 then verdict.emit("violation:no-loopback-ip-literal-fixture:" .. failn .. " failed", 1) end
verdict.emit("ok:no-loopback-ip-literal-fixture:" .. pass, 0)
