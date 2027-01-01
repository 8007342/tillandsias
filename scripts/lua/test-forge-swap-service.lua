#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1376-8zdz, order:1448-kmyn, order:2981-3ueb, order:3118-muhn, order:3118-2rmb, order:3119-348r
--
-- test-forge-swap-service.lua — the non-root arms of 1376-8zdz's closure, and of
-- 1448-kmyn's (arms 8-12: the binary's own --swap on|off|status). PORTED from
-- scripts/test-forge-swap-service.sh, same arms and lines; history in
-- `git log -- scripts/test-forge-swap-service.sh`.
--
-- The live arm (a forge launch lists /var/swap/tillandsias-<id> at pri 10, stop
-- removes it, kill -9 of the tray removes it within 3 min) needs the operator's
-- one-time sudo install and is recorded on the row, not here.
--   1 the sources of scripts/forge-swap/, staged in a scratch prefix with both
--     placeholders filled (the arms up to 7 judge them, with no product binary); 3 systemd-analyze verify accepts the units;
--   4 the helper refuses "../x", "a b", a 65-char id and "" with refused:instance
--     and creates nothing, and stop refuses a traversal id;
--   5 the polkit rule, evaluated by node over fixture (action, subject) pairs;
--   6 gc stops exactly the instances whose lease is not held;
--   6b gc swapoffs and removes an ACTIVE tillandsias-* swapfile whose unit is
--     gone and whose lease is not held (2866-reqn), and keeps one with a unit,
--     one with a held lease, and any non-tillandsias swap;
--   6c-6f (2981-3ueb) /proc/swaps names a swapfile MOUNT-RELATIVE (/swap/tillandsias-x for
--     /srv/fastbuild/swap/tillandsias-x): stop swapoffs and removes it, reap keeps it while
--     active, a failed rm is refused: never ok:, and gc collects a mount-relative orphan;
--   7 the §9.6 size policy; 7b the total across instances is capped (default 2x RAM);
--   7c-7g (3118-2rmb) a swapfile whose size cannot be read is refused, one that vanished counts 0;
--   7h-7n (3118-2rmb) no usable total RAM is refused, and start then runs no swap tool;
--   8-12 --swap on writes the staged files with their modes, a second on changes
--     nothing and keeps an edited swap.conf, a hostile --user is refused, off removes every installed path and the per-launch swapfile, the removal
--     list is complete, and off on an empty root removes nothing.
-- Each needed tool is checked first; a missing one is a NAMED skip, never a pass.
-- --swap is never run live here: on a host with pkexec it would prompt.
--
-- Verdict: ok:forge-swap-service:<n> arms (skipped=<k>), or a FAIL:forge-swap-service:<pass>/<total>
-- (skipped=<k>) line, then violation:forge-swap-service:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-swap-service")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local PATH = env.get("PATH") or "/usr/bin:/bin"
local skipped = 0
local function skp(m) skipped = skipped + 1; out.line("skip " .. m) end

local W = T:scratch("w")
local P = W.abs .. "/root"
local H = P .. "/usr/local/libexec/tillandsias-swap"

local function run(argv, e, extra)
    local spec = {}
    for i, a in ipairs(argv) do spec[i] = a end
    spec.env = e or { PATH = PATH }
    -- 2305-zm8j: a gate exports TILLANDSIAS_* and CARGO_TARGET_DIR (forge host
    -- kind, seed branch, embed endpoint...), and the runtime passes them on to
    -- this subject. Every call here judges the script's own defaults: drop them.
    spec.env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }
    spec.cwd = ROOT
    if extra then for k, v in pairs(extra) do spec[k] = v end end
    local r = T:run(spec)
    return text.trim(r.stdout or ""), r.code, r
end
local function sh(script, args, e)
    local argv = { SH, "-s", "--" }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    return run(argv, e, { stdin = script })
end
local function has_tool(t) return fixture.which(t) ~= nil end
-- The six files as scripts/forge-swap/ has them, placeholders filled, under `rel`.
local FILES = {
    { "tillandsias-swap", "usr/local/libexec/tillandsias-swap", "755" },
    { "tillandsias-swap@.service", "etc/systemd/system/tillandsias-swap@.service", "644" },
    { "tillandsias-swap-gc.service", "etc/systemd/system/tillandsias-swap-gc.service", "644" },
    { "tillandsias-swap-gc.timer", "etc/systemd/system/tillandsias-swap-gc.timer", "644" },
    { "50-tillandsias-swap.rules", "etc/polkit-1/rules.d/50-tillandsias-swap.rules", "644" },
    { "swap.conf", "etc/tillandsias/swap.conf", "644" },
}
local function stage(rel, abs, user)
    for _, f in ipairs(FILES) do
        T:must{ "mkdir", "-p", abs .. "/" .. f[2]:match("^(.*)/") }
        local body = fs.read("scripts/forge-swap/" .. f[1])
        body = body:gsub("@(%u[%u_]*)@", { HELPER = abs .. "/usr/local/libexec/tillandsias-swap", INSTALL_USER = user })
        fs.write(rel .. "/" .. f[2], body)
        T:must{ "chmod", f[3], abs .. "/" .. f[2] }
    end
end
local function exists(p) return select(2, run({ "test", "-e", p })) == 0 end
local function nlines(s) local n = 0; for l in (s .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then n = n + 1 end end; return n end
local function helper(args, e)
    local x = { TILLANDSIAS_SWAP_CONF = "/dev/null", PATH = PATH }
    for k, v in pairs(e or {}) do x[k] = v end
    local argv = { H }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return run(argv, x)
end

-- ── 1: the staged sources ────────────────────────────────────────────────
stage(W.rel .. "/root", P, "tester")
local left = sh('cd "$1" && grep -rlE "@[A-Z_]+@" . || true\n', { P })
T:arm("1 every placeholder in scripts/forge-swap/ is one --swap on fills", left == "", left)

-- ── 3: systemd-analyze verify ─────────────────────────────────────────────
if has_tool("systemd-analyze") then
    local U = P .. "/etc/systemd/system"
    T:must{ "cp", U .. "/tillandsias-swap@.service", W.abs .. "/tillandsias-swap@abc-123.service" }
    local _, rc, r = run({ "systemd-analyze", "verify", W.abs .. "/tillandsias-swap@abc-123.service",
        U .. "/tillandsias-swap-gc.service", U .. "/tillandsias-swap-gc.timer" })
    T:arm("3 systemd-analyze verify accepts the template instance, gc service and timer", rc == 0, (r.stderr or ""):sub(1, 300))
else skp("systemd-analyze absent (not a systemd host): units unverified here") end

-- ── 4: instance refusals, and nothing created ─────────────────────────────
for _, id in ipairs({ "../x", "a b", string.rep("a", 65), "" }) do
    local o, rc = helper({ "start", id }, { SWAP_DIR = W.abs .. "/swapdir" })
    T:arm("4 start refuses instance '" .. id:sub(1, 12) .. "' with refused:instance and creates nothing",
        rc == 2 and o:sub(1, 17) == "refused:instance:" and not exists(W.abs .. "/swapdir"), "rc=" .. tostring(rc) .. " out=" .. o)
end
local o4, rc4 = helper({ "stop", "../x" })
T:arm("4b stop refuses a traversal id", rc4 == 2, "rc=" .. tostring(rc4) .. " " .. o4)

-- ── 5: the polkit rule under node ─────────────────────────────────────────
if has_tool("node") then
    fs.write(W.rel .. "/polkit.js", [[
const fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const R = { YES: "yes", NO: "no", NOT_HANDLED: "not_handled" };
let rule = null;
const polkit = { Result: R, addRule: (f) => { rule = f; } };
new Function("polkit", src)(polkit);
const act = (id, unit, verb) => ({ id, lookup: (k) => ({ unit, verb })[k] });
const sub = (user, groups) => ({ user, isInGroup: (g) => groups.includes(g) });
const M = "org.freedesktop.systemd1.manage-units";
const cases = [
  ["group member starts a matching instance", act(M, "tillandsias-swap@abc-123.service", "start"), sub("alice", ["tillandsias"]), "yes"],
  ["group member stops a matching instance", act(M, "tillandsias-swap@abc-123.service", "stop"), sub("alice", ["tillandsias"]), "yes"],
  ["installing user (no group) starts", act(M, "tillandsias-swap@abc-123.service", "start"), sub("tester", []), "yes"],
  ["restart is not granted", act(M, "tillandsias-swap@abc-123.service", "restart"), sub("alice", ["tillandsias"]), "not_handled"],
  ["another user outside the group", act(M, "tillandsias-swap@x.service", "start"), sub("mallory", ["wheel"]), "not_handled"],
  ["any other unit", act(M, "sshd.service", "stop"), sub("alice", ["tillandsias"]), "not_handled"],
  ["a traversal-shaped instance", act(M, "tillandsias-swap@../x.service", "start"), sub("alice", ["tillandsias"]), "not_handled"],
  ["a 65-char instance", act(M, "tillandsias-swap@" + "a".repeat(65) + ".service", "start"), sub("alice", ["tillandsias"]), "not_handled"],
  ["another action", act("org.freedesktop.login1.reboot", "tillandsias-swap@abc.service", "start"), sub("alice", ["tillandsias"]), "not_handled"],
];
for (const [name, a, s, want] of cases) {
  const got = rule(a, s);
  console.log((got === want ? "ok " : "FAIL ") + "polkit: " + name + " -> " + got);
}
]])
    local o = select(3, run({ "node", W.abs .. "/polkit.js", P .. "/etc/polkit-1/rules.d/50-tillandsias-swap.rules" }))
    local seen = 0
    for l in ((o.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        local m = l:match("^ok (.*)$")
        if m then seen = seen + 1; T:arm("5 " .. m, true) end
        local f = l:match("^FAIL (.*)$")
        if f then seen = seen + 1; T:arm("5 " .. f, false, f) end
    end
    if seen ~= 9 then T:arm("5 premise: node evaluated all 9 polkit cases", false, tostring(seen) .. " " .. (o.stderr or ""):sub(1, 200)) end
else skp("node absent: the polkit rule was not evaluated here (the gate's toolbox has node)") end

-- ── 6: gc stops exactly the instances whose lease is not held ─────────────
if has_tool("flock") then
    local RUN = W.rel .. "/run/1000/tillandsias"
    fs.mkdir(W.rel .. "/run"); fs.mkdir(W.rel .. "/run/1000"); fs.mkdir(RUN)
    fs.write(W.rel .. "/systemctl", "#!/bin/sh\nif [ \"$1\" = list-units ]; then\n"
        .. "  printf '%s\\n' \"tillandsias-swap@held-1.service loaded active exited x\" \\\n"
        .. "                \"tillandsias-swap@free-2.service loaded active exited x\" \\\n"
        .. "                \"tillandsias-swap@gone-3.service loaded active exited x\"\n  exit 0\nfi\n"
        .. "echo \"$*\" >> \"" .. W.abs .. "/systemctl.log\"\n")
    T:must{ "chmod", "+x", W.abs .. "/systemctl" }
    fs.write(RUN .. "/swap-held-1.lease", ""); fs.write(RUN .. "/swap-free-2.lease", "")
    local lease = W.abs .. "/run/1000/tillandsias/swap-held-1.lease"
    -- premise: hold one lease from a live process, exactly as the tray does
    local holder = proc.spawn{ argv = { "flock", lease, "sleep", "60" }, env = { PATH = PATH }, timeout_ms = 90000 }
    local held = false
    for _ = 1, 10 do
        if select(2, run({ "flock", "-n", lease, "true" })) ~= 0 then held = true; break end
        run({ "sleep", "0.2" })
    end
    if not held then
        T:arm("6 premise: the held lease is held", false, "flock -n acquired it")
    else
        -- An empty fake /proc/swaps and a scratch SWAP_DIR: gc's orphan pass
        -- (2866-reqn) must never see this host's real swaps.
        fs.write(W.rel .. "/swaps-empty", "Filename\tType\tSize\tUsed\tPriority\n")
        local o = helper({ "gc" }, { TILLANDSIAS_SWAP_SYSTEMCTL = W.abs .. "/systemctl",
            TILLANDSIAS_SWAP_LEASE_GLOB = W.abs .. "/run/*/tillandsias",
            TILLANDSIAS_SWAP_PROC_SWAPS = W.abs .. "/swaps-empty", SWAP_DIR = W.abs .. "/swap6" })
        local log = {}
        for l in ((fs.exists(W.rel .. "/systemctl.log") and fs.read(W.rel .. "/systemctl.log") or "") .. ""):gmatch("([^\n]+)") do log[#log + 1] = l end
        table.sort(log)
        local stopped = table.concat(log, ",")
        T:arm("6 gc stops the unheld and the lease-less instance, keeps the held one",
            stopped == "stop tillandsias-swap@free-2.service,stop tillandsias-swap@gone-3.service" and o == "ok:swap-gc:stopped=2:orphans=0",
            "out=" .. o .. " stopped=[" .. stopped .. "]")
    end
    holder:kill()

    -- ── 6b (2866-reqn): an ACTIVE swapfile whose unit is gone is collected ──
    -- 17 codex-worker forges left ~270 GB of active swapfiles after their units
    -- were gone: gc only stopped listed units and reap skips active files.
    -- Fake /proc/swaps, stub systemctl and swapoff (PATH), scratch SWAP_DIR and
    -- lease dir; rm is real but only ever reaches the scratch dir.
    local SD, SB = W.abs .. "/swap6b", W.abs .. "/stub6b"
    T:must{ "mkdir", "-p", SD, SB, W.abs .. "/run6b/1000/tillandsias" }
    for _, n in ipairs({ "tillandsias-orph-6", "tillandsias-live-4", "tillandsias-lease-5", "other.swap" }) do
        fs.write(W.rel .. "/swap6b/" .. n, "x")
    end
    fs.write(W.rel .. "/swaps6b", "Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n"
        .. SD .. "/tillandsias-orph-6 file 8388604 1024 10\n"
        .. SD .. "/tillandsias-live-4 file 8388604 1024 10\n"
        .. SD .. "/tillandsias-lease-5 file 8388604 1024 10\n"
        .. SD .. "/other.swap file 8388604 0 -2\n"
        .. "/dev/zram0 partition 8388604 0 100\n")
    fs.write(W.rel .. "/stub6b/systemctl", "#!/bin/sh\nif [ \"$1\" = list-units ]; then\n"
        .. "  echo 'tillandsias-swap@live-4.service loaded active exited x'\n  exit 0\nfi\n"
        .. "echo \"$*\" >> \"" .. W.abs .. "/systemctl6b.log\"\n")
    fs.write(W.rel .. "/stub6b/swapoff", "#!/bin/sh\necho \"$*\" >> \"" .. W.abs .. "/swapoff6b.log\"\n")
    T:must{ "chmod", "+x", SB .. "/systemctl", SB .. "/swapoff" }
    -- orph-6's tray crashed: its lease file exists but is not held
    fs.write(W.rel .. "/run6b/1000/tillandsias/swap-orph-6.lease", "")
    fs.write(W.rel .. "/run6b/1000/tillandsias/swap-lease-5.lease", "")
    local lease5 = W.abs .. "/run6b/1000/tillandsias/swap-lease-5.lease"
    local holder5 = proc.spawn{ argv = { "flock", lease5, "sleep", "60" }, env = { PATH = PATH }, timeout_ms = 90000 }
    local held5 = false
    for _ = 1, 10 do
        if select(2, run({ "flock", "-n", lease5, "true" })) ~= 0 then held5 = true; break end
        run({ "sleep", "0.2" })
    end
    if not held5 then
        T:arm("6b premise: lease-5 is held", false, "flock -n acquired it")
    else
        local o = helper({ "gc" }, { PATH = SB .. ":" .. PATH, TILLANDSIAS_SWAP_SYSTEMCTL = SB .. "/systemctl",
            TILLANDSIAS_SWAP_LEASE_GLOB = W.abs .. "/run6b/*/tillandsias",
            TILLANDSIAS_SWAP_PROC_SWAPS = W.abs .. "/swaps6b", SWAP_DIR = SD })
        local offs = fs.exists(W.rel .. "/swapoff6b.log") and text.trim(fs.read(W.rel .. "/swapoff6b.log")) or ""
        T:arm("6b gc swapoffs and removes the active orphan (no unit, lease not held)",
            o:match(":orphans=1$") ~= nil and offs:find(SD .. "/tillandsias-orph-6", 1, true) ~= nil and not exists(SD .. "/tillandsias-orph-6"),
            "out=" .. o .. " swapoff=[" .. offs .. "]")
        T:arm("6b negative control: gc only swapoffs the orphan (live unit, held lease, other swaps untouched)",
            offs == SD .. "/tillandsias-orph-6", "swapoff=[" .. offs .. "]")
        T:arm("6b negative control: the live-unit, held-lease and non-tillandsias files are kept",
            exists(SD .. "/tillandsias-live-4") and exists(SD .. "/tillandsias-lease-5") and exists(SD .. "/other.swap"),
            "out=" .. o)
    end
    holder5:kill()
else skp("flock absent: gc unverified here") end

-- ── 6c-6f (2981-3ueb): mount-relative /proc/swaps ────────────────────────────
-- macuahuitl 2026-12-19: 23 active swapfiles (352 GB) under /srv/fastbuild/swap, listed
-- in /proc/swaps as /swap/tillandsias-<id>; every stop and reap skipped swapoff and
-- reported ok while rm failed with EPERM.
do
    local SD, SB = W.abs .. "/swapmr", W.abs .. "/stubmr"
    T:must{ "mkdir", "-p", SD, SB }
    fs.write(W.rel .. "/stubmr/swapoff", "#!/bin/sh\necho \"$*\" >> \"" .. W.abs .. "/swapoffmr.log\"\n")
    fs.write(W.rel .. "/stubmr/systemctl", "#!/bin/sh\n[ \"$1\" = list-units ] && exit 0\nexit 0\n")
    T:must{ "chmod", "+x", SB .. "/swapoff", SB .. "/systemctl" }
    local function swaps(...)
        local t = { "Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority" }
        for _, n in ipairs({ ... }) do t[#t + 1] = "/swap/" .. n .. " file 8388604 1024 10" end
        fs.write(W.rel .. "/swapsmr", table.concat(t, "\n") .. "\n")
    end
    local E = { PATH = SB .. ":" .. PATH, TILLANDSIAS_SWAP_PROC_SWAPS = W.abs .. "/swapsmr", SWAP_DIR = SD,
        TILLANDSIAS_SWAP_SYSTEMCTL = SB .. "/systemctl", TILLANDSIAS_SWAP_LEASE_GLOB = W.abs .. "/nolease" }
    local function offs() return fs.exists(W.rel .. "/swapoffmr.log") and text.trim(fs.read(W.rel .. "/swapoffmr.log")) or "" end

    fs.write(W.rel .. "/swapmr/tillandsias-mr-1", "x"); swaps("tillandsias-mr-1")
    local o, rc = helper({ "stop", "mr-1" }, E)
    T:arm("6c stop swapoffs a swapfile /proc/swaps lists mount-relative, and removes it",
        rc == 0 and o == "ok:swap-stop:mr-1" and offs():find(SD .. "/tillandsias-mr-1", 1, true) ~= nil
            and not exists(SD .. "/tillandsias-mr-1"), "rc=" .. tostring(rc) .. " out=" .. o .. " swapoff=[" .. offs() .. "]")

    fs.write(W.rel .. "/swapmr/tillandsias-mr-2", "x"); fs.write(W.rel .. "/swapmr/tillandsias-mr-3", "x"); swaps("tillandsias-mr-2")
    o, rc = helper({ "reap" }, E)
    T:arm("6d reap keeps a file active under its mount-relative name and removes the inactive one",
        rc == 0 and o == "ok:swap-reap:removed=1" and exists(SD .. "/tillandsias-mr-2") and not exists(SD .. "/tillandsias-mr-3"),
        "rc=" .. tostring(rc) .. " out=" .. o)

    fs.write(W.rel .. "/swapmr/tillandsias-mr-4", "x"); swaps("tillandsias-mr-2")
    T:must{ "chmod", "555", SD }
    o, rc = helper({ "reap" }, E)
    T:must{ "chmod", "755", SD }
    T:arm("6e a reap whose rm fails says refused, never ok",
        rc ~= 0 and o:find("refused:swap-reap:rm-failed=1", 1, true) ~= nil, "rc=" .. tostring(rc) .. " out=" .. o)

    fs.write(W.rel .. "/swapoffmr.log", ""); swaps("tillandsias-mr-2", "tillandsias-mr-4")
    o, rc = helper({ "gc" }, E)
    T:arm("6f gc collects mount-relative orphans (no unit, no lease)",
        rc == 0 and o == "ok:swap-gc:stopped=0:orphans=2" and not exists(SD .. "/tillandsias-mr-2")
            and not exists(SD .. "/tillandsias-mr-4"), "rc=" .. tostring(rc) .. " out=" .. o .. " swapoff=[" .. offs() .. "]")
end

-- ── 7b (2981-3ueb): the total across instances is capped ─────────────────────
do
    local SD = W.abs .. "/swapcap"
    T:must{ "mkdir", "-p", SD }
    fs.write(W.rel .. "/meminfo", "MemTotal:       16000000 kB\n")   -- 16.4 GB -> cap 32 GB
    -- 3118-muhn: the helper runs only on Linux and sizes files with GNU `stat -c %s`. A
    -- BSD stat has no -c, so every file counted 0 and the cap was never reached here. Such
    -- a host gets a stat that answers that one question, as it gets a fake meminfo.
    -- The sizes are in bytes: "16GB" is 16 GiB to a BSD truncate.
    local path = PATH
    if select(2, run({ "stat", "-c", "%s", W.abs .. "/meminfo" })) ~= 0 then
        T:must{ "mkdir", "-p", W.abs .. "/stubcap" }
        fs.write(W.rel .. "/stubcap/stat", "#!/bin/sh\n[ \"$1 $2 $3\" = '-c %s --' ] || exit 64\nexec /usr/bin/stat -f %z -- \"$4\"\n")
        T:must{ "chmod", "+x", W.abs .. "/stubcap/stat" }
        path = W.abs .. "/stubcap:" .. PATH
    end
    local E = { PATH = path, TILLANDSIAS_SWAP_MEMINFO = W.abs .. "/meminfo", SWAP_DIR = SD }
    local function capped(free) local g, rc = helper({ "size-capped", free }, E); return rc == 0 and g or "refused" end
    local a1 = capped("250")
    T:must{ "truncate", "-s", "16000000000", SD .. "/tillandsias-c-1" }
    local a2 = capped("250")
    T:must{ "truncate", "-s", "16000000000", SD .. "/tillandsias-c-2" }
    local a3 = capped("250")
    T:arm("7b the total is capped at 2x RAM: none -> 24, 16 used -> 16, 32 used -> refused",
        a1 == "24" and a2 == "16" and a3 == "refused", a1 .. " " .. a2 .. " " .. a3)

    -- 3118-2rmb: a size that cannot be read is refused, never counted as 0. Only a file
    -- that vanished between the listing and the stat (its forge ended) counts 0.
    T:must{ "mkdir", "-p", W.abs .. "/stubbad" }
    local real = path == PATH and fixture.which("stat") or W.abs .. "/stubcap/stat"
    local bad = { PATH = W.abs .. "/stubbad:" .. path, TILLANDSIAS_SWAP_MEMINFO = E.TILLANDSIAS_SWAP_MEMINFO, SWAP_DIR = SD }
    -- `action` runs for c-2 only; every other file goes to the working stat.
    local function stat_that(action)
        fs.write(W.rel .. "/stubbad/stat", "#!/bin/sh\ncase \"$4\" in */tillandsias-c-2) echo hit >> \"" .. W.abs
            .. "/stubbad/hits\"; " .. action .. " ;; esac\nexec \"" .. real .. "\" \"$@\"\n")
        T:must{ "chmod", "+x", W.abs .. "/stubbad/stat" }
        fs.write(W.rel .. "/stubbad/hits", "")
    end
    local function ask(e)
        local g, rc, r = helper({ "size-capped", "250" }, e)
        local hit = fs.read(W.rel .. "/stubbad/hits") ~= ""
        return g, rc, r.stderr or "", hit
    end
    local UNREADABLE = "refused:swap-size-unreadable:" .. SD .. "/tillandsias-c-2:"
    for _, c in ipairs({
        { "7c a stat that fails on a file still there", "echo \"stat: cannot statx '$4': Input/output error\" >&2; exit 1" },
        { "7d a stat that exits 0 and prints no size", "exit 0" },
    }) do
        stat_that(c[2])
        local g, rc, err, hit = ask(bad)
        T:arm(c[1] .. " is refused by name, with no size", hit and rc == 3 and g == "" and err:find(UNREADABLE, 1, true) ~= nil,
            "hit=" .. tostring(hit) .. " rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")
    end

    -- A directory that lists names but lets nobody stat them: `[ -e ]` is false there too,
    -- so a test for existence cannot tell this from a file that vanished.
    T:must{ "chmod", "444", SD }
    local seen = select(2, run({ "test", "-e", SD .. "/tillandsias-c-1" })) ~= 0
    local g, rc, err = ask(E)
    T:must{ "chmod", "755", SD }
    if seen then
        T:arm("7e files that are listed but cannot be reached are refused", rc == 3 and g == ""
            and err:find("refused:swap-size-unreadable:", 1, true) ~= nil, "rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")
    else skp("7e: this user reads through a mode 444 directory (root)") end

    -- An operator who turned the cap off is not refused by a file it no longer needs to size.
    stat_that("echo boom >&2; exit 1")
    g, rc, err = ask({ PATH = bad.PATH, TILLANDSIAS_SWAP_MEMINFO = bad.TILLANDSIAS_SWAP_MEMINFO, SWAP_DIR = SD, SWAP_TOTAL_CAP_GB = "0" })
    T:arm("7f negative control: with the cap off an unreadable size refuses nothing", rc == 0 and g == "24", "rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")

    -- 3118-2rmb: without a usable total RAM there is no cap to apply, so the helper refuses.
    -- It used to go on with no cap at all.
    fs.write(W.rel .. "/mem-none", "MemFree:        16000000 kB\n")
    fs.write(W.rel .. "/mem-zero", "MemTotal:              0 kB\n")
    fs.write(W.rel .. "/mem-junk", "MemTotal:       plenty kB\n")
    for _, c in ipairs({ { "7h a missing meminfo", "mem-absent" }, { "7i a meminfo without MemTotal", "mem-none" },
        { "7j a MemTotal of zero", "mem-zero" }, { "7k a MemTotal that is not a number", "mem-junk" } }) do
        g, rc, err = ask({ PATH = path, SWAP_DIR = SD, TILLANDSIAS_SWAP_MEMINFO = W.abs .. "/" .. c[2] })
        T:arm(c[1] .. " is refused, with no size", rc == 3 and g == "" and err:find("refused:swap-total-ram-unreadable:" .. W.abs .. "/" .. c[2], 1, true) ~= nil,
            "rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")
    end
    g, rc, err = ask({ PATH = path, SWAP_DIR = SD, TILLANDSIAS_SWAP_MEMINFO = E.TILLANDSIAS_SWAP_MEMINFO, SWAP_TOTAL_CAP_GB = "lots" })
    T:arm("7l a configured cap that is not a number is refused", rc == 3 and g == "" and err:find("refused:swap-total-cap-config:", 1, true) ~= nil,
        "rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")

    -- `start` itself, with every tool that could make or enable swap replaced by a logger.
    local SB, SN = W.abs .. "/stubstart", W.abs .. "/swapstart"
    T:must{ "mkdir", "-p", SB }
    for _, n in ipairs({ "btrfs", "fallocate", "mkswap", "swapon", "chcon" }) do
        fs.write(W.rel .. "/stubstart/" .. n, "#!/bin/sh\necho \"" .. n .. " $*\" >> \"" .. W.abs .. "/start.log\"\n")
    end
    fs.write(W.rel .. "/stubstart/df", "#!/bin/sh\necho Avail; echo 250000000000\n")
    for _, n in ipairs({ "btrfs", "fallocate", "mkswap", "swapon", "chcon", "df" }) do T:must{ "chmod", "+x", SB .. "/" .. n } end
    local function start(mem)
        fs.write(W.rel .. "/start.log", "")
        -- premise: the loggers are found first, so no real swapon can run
        if sh("command -v swapon\n", {}, { PATH = SB .. ":" .. path }) ~= SB .. "/swapon" then return "", -1, "swapon is not the stub", "" end
        local o, code, r = helper({ "start", "ram-1" }, { PATH = SB .. ":" .. path, SWAP_DIR = SN,
            TILLANDSIAS_SWAP_MEMINFO = W.abs .. "/" .. mem, TILLANDSIAS_SWAP_PROC_SWAPS = W.abs .. "/meminfo" })
        return o, code, r.stderr or "", fs.read(W.rel .. "/start.log")
    end
    local o, code, e2, log = start("mem-absent")
    T:arm("7m start with no total RAM fails and runs no swap tool", code == 3 and o == "" and log == "",
        "rc=" .. tostring(code) .. " out=[" .. o .. "] log=[" .. log .. "] err=[" .. e2 .. "]")
    -- fallocate is a stub, so chmod finds no file on a host that is not btrfs: the log is the verdict.
    o, code, e2, log = start("meminfo")
    T:arm("7n control: with total RAM known, start does reach the swap tools", log:find("24", 1, true) ~= nil,
        "rc=" .. tostring(code) .. " out=[" .. o .. "] log=[" .. log .. "] err=[" .. e2 .. "]")

    -- Last: this one removes c-2, as a forge that ends between the listing and the stat does.
    stat_that("rm -f -- \"$4\"")
    local hit
    g, rc, err, hit = ask(bad)
    T:arm("7g a file that vanished before its stat counts 0: 16 left -> 16", hit and rc == 0 and g == "16"
        and not exists(SD .. "/tillandsias-c-2"), "hit=" .. tostring(hit) .. " rc=" .. tostring(rc) .. " out=[" .. g .. "] err=[" .. err .. "]")
end

-- ── 7: size policy (§9.6) ─────────────────────────────────────────────────
for _, pair in ipairs({ "250:24", "210:24", "150:16", "105:16", "60:8", "30:8", "28:8", "27:refused", "5:refused" }) do
    local free, want = pair:match("^(%d+):(.+)$")
    local got, rc = helper({ "size-for-free-gb", free })
    if rc ~= 0 then got = "refused" end
    T:arm("7 size: free " .. free .. " GB -> " .. want, got == want, got)
end

-- ── 8-12: the binary's own `--swap` (order 1448-kmyn) ─────────────────────
-- Resolved through the shared probe (721-nyev) from THIS checkout's default
-- target. 2305-zm8j: neither TILLANDSIAS_BIN nor CARGO_TARGET_DIR is read here
-- any more; a gate exports both for its own product binary, and honouring them
-- judged whatever binary the gate had built (refused:fixture-default-target:
-- gate-env, five arms red under the gate's variables). run() strips them too.
-- --swap is Linux-only by design (swap_cmd.rs is cfg(linux)); on Windows
-- target/debug/tillandsias.exe is the tray (1462-trch). Name the skip there.
local BIN = sh('. scripts/plan-binary-probe.sh && resolve_target_binary tillandsias debug "$PWD"\n', {})
if BIN == "" then BIN = ROOT .. "/target/debug/tillandsias" end
local os_name = run({ "uname", "-s" })
if os_name ~= "Linux" then
    skp("swap-is-linux-only: --swap arms not run on " .. os_name)
elseif select(2, run({ "test", "-x", BIN })) ~= 0 then
    skp("no tillandsias binary at " .. BIN .. ": the --swap arms did not run (./build.sh builds it)")
else
    -- Verdicts on stdout only; a runtime dir the test owns (macuahuitl-forge 2026-09-28).
    T:must{ "mkdir", "-p", "-m", "700", W.abs .. "/xdg" }
    local function swapbin(...)
        local argv = { BIN, ... }
        return run(argv, { PATH = PATH, HOME = env.get("HOME"), XDG_RUNTIME_DIR = W.abs .. "/xdg" })
    end
    local B, S = W.abs .. "/bin-root", W.abs .. "/stage-root"
    stage(W.rel .. "/stage-root", S, "tester")
    local o8, r8 = swapbin("--swap", "on", "--prefix", B, "--user", "tester")
    -- The units name the helper by an absolute path inside each root: normalise.
    local TREE = 'cd "$1" && find . -type f | LC_ALL=C sort | while read -r f; do\n'
        .. '  printf "%s %s %s\\n" "$f" "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")" "$(sed "s|$1|<ROOT>|g" "$f" | cksum)"; done\n'
    local tb, ts = sh(TREE, { B }), sh(TREE, { S })
    if r8 ~= 0 or o8 ~= "ok:swap-on:prefix=" .. B .. ":user=tester:helper=" .. B .. "/usr/local/libexec/tillandsias-swap" then
        T:arm("8 --swap on", false, "rc=" .. tostring(r8) .. " out=[" .. o8 .. "] (a binary without the verb is the pre-fix state)")
    elseif nlines(tb) ~= 6 then
        T:arm("8 premise: --swap on wrote 6 files", false, tostring(nlines(tb)))
    else
        T:arm("8 --swap on writes the files of scripts/forge-swap/, with their modes", tb == ts, "the embedded files differ: is " .. BIN .. " built from this tree?")
    end

    local o9 = swapbin("--swap", "on", "--prefix", B, "--user", "tester")
    local t9 = sh(TREE, { B })
    T:arm("9 a second --swap on changes nothing", o9:sub(1, 11) == "ok:swap-on:" and o9 == o8 and t9 == tb, o9)

    local CONF = "/bin-root/etc/tillandsias/swap.conf"
    local conf = fs.read(W.rel .. CONF)
    fs.write(W.rel .. CONF, conf .. "# the operator's edit\n")
    swapbin("--swap", "on", "--prefix", B, "--user", "tester")
    T:arm("9b and keeps an edited swap.conf", fs.read(W.rel .. CONF) == conf .. "# the operator's edit\n", "overwritten")
    fs.write(W.rel .. CONF, conf)
    local U = W.abs .. "/bad-root"
    local obad, rbad = swapbin("--swap", "on", "--prefix", U, "--user", "x; rm -rf /")
    T:arm("9c a hostile --user is refused and nothing is written", rbad == 1 and obad:sub(1, 21) == "refused:swap-on:user:" and not exists(U),
        "rc=" .. tostring(rbad) .. " " .. obad)

    local st_on = swapbin("--swap", "status", "--prefix", B)
    -- 3119-348r: a normal user may not look into rules.d. That is not a missing file.
    local RD = B .. "/etc/polkit-1/rules.d"
    T:must{ "chmod", "000", RD }
    local closed = not exists(RD .. "/50-tillandsias-swap.rules")
    local st_hid = swapbin("--swap", "status", "--prefix", B)
    T:must{ "chmod", "755", RD }
    if closed then
        T:arm("11b status calls a polkit rule it may not look at not visible, never missing",
            st_hid == "ok:swap-status:installed=unconfirmed-5/6:active=0:not-visible=/etc/polkit-1/rules.d/50-tillandsias-swap.rules", st_hid)
    else skp("11b: this user reads through a mode 000 directory (root)") end
    T:must{ "mkdir", "-p", B .. "/var/swap" }
    T:must{ "touch", B .. "/var/swap/tillandsias-launch-1", B .. "/var/swap/forge-live.swap" }
    local o10, r10 = swapbin("--swap", "off", "--prefix", B)
    local left = {}
    for _, p in ipairs({ "usr/local/libexec/tillandsias-swap", "etc/systemd/system/tillandsias-swap@.service",
        "etc/systemd/system/tillandsias-swap-gc.service", "etc/systemd/system/tillandsias-swap-gc.timer",
        "etc/polkit-1/rules.d/50-tillandsias-swap.rules", "etc/tillandsias/swap.conf" }) do
        if exists(B .. "/" .. p) then left[#left + 1] = p end
    end
    T:arm("10 --swap off removes every installed path and the per-launch swapfile, and keeps a file it did not create",
        r10 == 0 and o10 == "ok:swap-off:prefix=" .. B .. ":removed=6:swapfiles=1" and #left == 0
            and not exists(B .. "/var/swap/tillandsias-launch-1") and exists(B .. "/var/swap/forge-live.swap"),
        "rc=" .. tostring(r10) .. " out=[" .. o10 .. "] left=[" .. table.concat(left, " ") .. "]")

    -- 11: the removal is COMPLETE (the list --uninstall reuses, 1437-evzi).
    local rest = sh('cd "$1" && find . -type f | LC_ALL=C sort\n', { B })
    local st_off = swapbin("--swap", "status", "--prefix", B)
    T:arm("11 the removal list covers every file --swap on installs (status yes -> no)",
        rest == "./var/swap/forge-live.swap" and st_on == "ok:swap-status:installed=yes:active=0"
            and st_off == "ok:swap-status:installed=no:active=0",
        "left [" .. rest .. "] status on=[" .. st_on .. "] off=[" .. st_off .. "]")

    -- 12b (3120-mmn5): what the uninstaller calls; `on` has no such flag.
    local I = W.abs .. "/idle-root"
    swapbin("--swap", "on", "--prefix", I, "--user", "tester")
    local oi, ri = swapbin("--swap", "off", "--if-idle", "--prefix", I)
    local on_i, on_r = swapbin("--swap", "on", "--if-idle", "--prefix", I, "--user", "tester")
    T:arm("12b off --if-idle removes all six, and on --if-idle is refused",
        ri == 0 and oi == "ok:swap-off:prefix=" .. I .. ":removed=6:swapfiles=0"
            and on_r == 2 and on_i == "refused:swap:unknown-argument:--if-idle" and not exists(I .. "/usr/local/libexec/tillandsias-swap"),
        "off=[" .. oi .. "] on=[" .. on_i .. "]")

    -- 12: NEGATIVE CONTROL — off with nothing installed removes nothing else.
    local N = W.abs .. "/empty-root"
    T:must{ "mkdir", "-p", N .. "/etc/polkit-1/rules.d", N .. "/var/swap" }
    fs.write(W.rel .. "/empty-root/etc/polkit-1/rules.d/10-other.rules", "keep\n")
    fs.write(W.rel .. "/empty-root/var/swap/other.swap", "keep\n")
    local o12, r12 = swapbin("--swap", "off", "--prefix", N)
    T:arm("12 negative control: off with nothing installed exits 0 and removes nothing",
        r12 == 0 and o12 == "ok:swap-off:prefix=" .. N .. ":removed=0:swapfiles=0"
            and exists(N .. "/etc/polkit-1/rules.d/10-other.rules") and exists(N .. "/var/swap/other.swap"),
        "rc=" .. tostring(r12) .. " out=[" .. o12 .. "]")
end

T:finish{
    ok = function(n) return "ok:forge-swap-service:" .. n .. " arms (skipped=" .. skipped .. ")" end,
    fail = function(n)
        out.line("FAIL:forge-swap-service:" .. T.passed .. "/" .. (T.passed + n) .. " (skipped=" .. skipped .. ")")
        return "violation:forge-swap-service:" .. n .. "-failed"
    end,
}
