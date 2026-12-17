-- @env PATH HOME TMPDIR USER LANG XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS TILLANDSIAS_TOOL_MATERIALIZE_FORCE_MARGIN_FAIL TILLANDSIAS_TOOL_MATERIALIZE_LOADAVG TILLANDSIAS_TOOL_MATERIALIZE_CPUS TILLANDSIAS_TOOL_MATERIALIZE_AVAIL_KB TILLANDSIAS_TOOL_MATERIALIZE_STUB_OUTPUT
-- @trace order:914-ahsy, order:1269-gfdi, order:1300-q7eq, order:2626-yzqe, order:2795-yr68, spec:ci-release
--
-- test-tool-materialize.lua — fixture for order 914-ahsy: scripts/lib/tool-materialize.sh and
-- scripts/lib/no-tool-path.sh, plus a pilot: a script that runs jq once per line of a log
-- (loop-success-probe.sh until its port, 2920-uhht). Ported from
-- scripts/test-tool-materialize.sh (2795-yr68); same arms in the same order, and the
-- same output lines, because scripts/lua/test-tool-materialize-litmus-surfaces-arm.lua reads
-- them ("ARM 7", the measurements, "tool-materialize: FAIL", the named margin skip).
-- The subjects are SOURCED shell libraries, so each arm runs a bash body; Lua orchestrates,
-- times and judges.
--
-- WHAT THIS PINS, and why each arm exists rather than being obvious:
--
-- The 799-tb7q sweep left 17 jq callers unconverted because each invokes jq inside a LOOP
-- and the per-call toolbox dispatch costs ~265 ms. The packet concluded they need
-- RESTRUCTURING to a single jq pass. Measured, they do not: materializing the toolbox's
-- binary once costs ~1.0 s and then runs at host speed, because it IS the host's binary at
-- that point. These arms stop that claim rotting into a comment nobody can check.
--
-- THREE MEASUREMENT TRAPS THIS FILE PAID FOR, all found by building the harness:
--
--   1. `command -v` ANSWERS FOR SHELL FUNCTIONS. The session that wrote lib/no-tool-path.sh
--      had a `grep` function in its environment, so `command -v grep` returned the bare name
--      and the curated bin got a self-referential dangling symlink; every consumer inside
--      the curated PATH then died with "grep: command not found". Arm 2b is the regression.
--   2. A COPY TESTED ON A HOST THAT HAS THE TOOL PROVES NOTHING. PATH governs binaries, not
--      shared libraries: `cat /usr/bin/jq > host/jq` runs on a host whose libjq is present.
--      Arm 4 asserts via `ldd` that the PRIVATE library copies are the ones loaded.
--   3. OVERRIDING XDG_RUNTIME_DIR BREAKS TOOLBOX. podman loses its user-session socket,
--      materialization silently falls back to per-call dispatch, and the probe reports a
--      false `timeout`. The pilot keeps the real one.
--
-- PORT NOTE: the .sh timed runs with GNU `date +%s%N` and skipped arm 7 on BSD date; the
-- runner's clock (time.now_ms) works everywhere, so that skip is gone.
--
-- Usage: tillandsias-plan script run scripts/lua/test-tool-materialize.lua
-- Verdict: ok:tool-materialize:all | violation:tool-materialize:<n>-failed

local fixture = require "common.fixture"
local shell = require "common.shell"
local ROOT = fixture.repo_root()
local fail = 0
local function ok(s) out.line("ok: " .. s) end
local function bad(s) out.line("FAIL: " .. s); fail = fail + 1 end
local function skip(s) out.line("skip: " .. s) end
local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

local BASE = {}
for _, k in ipairs{ "PATH", "HOME", "TMPDIR", "USER", "LANG", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS" } do BASE[k] = envs(k) end
local function with(extra) local e = {}; for k, v in pairs(BASE) do e[k] = v end; for k, v in pairs(extra or {}) do e[k] = v end; return e end
-- sh(name, body, args, extra-env) -> rc, stdout (bash, cwd = the checkout)
local function sh(name, body, args, extra)
    local r = shell.run("tool-materialize-" .. name, body, { args = args or {}, cwd = ROOT, env = with(extra), strict = false, timeout_ms = 600000 })
    return r.code, r.stdout or "", r.stderr or ""
end
local function trim(s) return text.trim(s or "") end

local _, W = sh("scratch", 'mktemp -d "${TMPDIR:-/tmp}/tool-materialize.XXXXXX"\n')
W = trim(W)
if W == "" then verdict.emit("refused:tool-materialize:no-scratch-dir", 2) end
local CACHE = W .. "/cache"
local FIXLOG
local function cleanup() sh("cleanup", 'rm -rf "$1"; [ -n "$2" ] && rm -f "$2"; exit 0\n', { W, FIXLOG or "" }) end

-- ── 0/1. the libs parse, source idempotently, and define their contract ──
local rc0, o0 = sh("contract", [==[
bash -n scripts/lib/tool-materialize.sh || echo "bad: tool-materialize.sh does not parse"
bash -n scripts/lib/no-tool-path.sh     || echo "bad: no-tool-path.sh does not parse"
. scripts/lib/tool-dispatch.sh
. scripts/lib/tool-materialize.sh
. scripts/lib/tool-materialize.sh
. scripts/lib/no-tool-path.sh
command -v materialize_tool >/dev/null  || echo "bad: materialize_tool not defined after sourcing"
command -v fast_tool        >/dev/null  || echo "bad: fast_tool not defined after sourcing"
command -v make_no_tool_path >/dev/null || echo "bad: make_no_tool_path not defined after sourcing"
]==])
local contract_bad = false
for l in (o0 .. "\n"):gmatch("([^\n]*)\n") do
    local m = l:match("^bad: (.*)$"); if m then bad(m); contract_bad = true end
end
if not contract_bad then ok("libs parse, source idempotently, and define their contract") end

-- ── 2. a curated PATH that genuinely lacks jq (precondition asserted, not assumed) ──
local rc2, o2 = sh("no-tool-path", [==[
. scripts/lib/tool-dispatch.sh; . scripts/lib/no-tool-path.sh
make_no_tool_path "$1/bin" jq --with toolbox podman flatpak-spawn setpriv id getent >/dev/null 2>&1 || { echo build-failed; exit 0; }
if env -i PATH="$1/bin" sh -c 'command -v jq' >/dev/null 2>&1; then echo reaches-jq; else echo lacks-jq; fi
for e in "$1/bin"/*; do [ -e "$e" ] || { echo "dangling:$e"; break; }; done
]==], { W })
if o2:find("build-failed", 1, true) then bad("make_no_tool_path could not build a jq-less PATH")
elseif o2:find("reaches-jq", 1, true) then bad("curated PATH still reaches jq — every measurement below would be of the wrong host")
else ok("curated PATH genuinely lacks jq (precondition asserted, not assumed)") end
-- 2b
local dang = o2:match("dangling:(%S+)")
if dang then bad("curated bin entry does not resolve: " .. dang .. " (self-symlink bug, 914-ahsy)")
else ok("every curated bin entry resolves to a real binary (no self-symlinks)") end

-- ── 3. materialize_tool declines (silently, non-zero) when the host has the tool ──
local _, o3 = sh("decline", [==[
command -v jq >/dev/null 2>&1 || { echo no-host-jq; exit 0; }
. scripts/lib/tool-dispatch.sh; . scripts/lib/tool-materialize.sh
if m="$(materialize_tool jq 2>/dev/null)"; then echo "materialized:$m"
elif [ -n "$m" ]; then echo "printed:$m"
else echo declined; fi
[ "$(fast_tool jq)" = "jq" ] || echo fast-not-bare
]==])
if o3:find("no-host-jq", 1, true) then skip("arm 3 needs a host jq to assert the decline path")
else
    if o3:find("materialized:", 1, true) then bad("materialize_tool materialized jq although the host already has it: " .. (o3:match("materialized:([^\n]*)") or ""))
    elseif o3:find("printed:", 1, true) then bad("materialize_tool returned non-zero but still printed: " .. (o3:match("printed:([^\n]*)") or ""))
    else ok("materialize_tool declines (silently, non-zero) when the host has the tool") end
    if o3:find("fast-not-bare", 1, true) then bad("fast_tool should answer the bare name when the host has the tool") end
end

-- ── 4-7 need the tillandsias-builder toolbox carrying jq ──
local _, tb = sh("toolbox-probe", [==[
command -v toolbox >/dev/null 2>&1 || { echo no-toolbox; exit 0; }
toolbox run --container tillandsias-builder jq --version >/dev/null 2>&1 || { echo no-jq; exit 0; }
echo ready
]==])
local MAT = '. "$2/scripts/lib/tool-dispatch.sh"\n. "$2/scripts/lib/tool-materialize.sh"\nmaterialize_tool jq\n'
local function materialize(cache)
    local r = shell.run("tool-materialize-mat", 'export PATH="$1/bin" TILLANDSIAS_TOOL_CACHE="$3"\n' .. MAT, { args = { W, ROOT, cache }, cwd = ROOT, env = with(), strict = false, timeout_ms = 600000 })
    return trim(r.stdout)
end
if tb:find("no-toolbox", 1, true) then
    skip("arms 4-7 need a toolbox on this host")
elseif tb:find("no-jq", 1, true) then
    skip("arms 4-7 need the tillandsias-builder toolbox to carry jq")
else
    -- ── 4. the materialized jq runs AND loads its PRIVATE libjq ──
    local mt = materialize(CACHE)
    if mt == "" then
        bad("materialize_tool produced nothing on a jq-less PATH with a jq-carrying toolbox")
    else
        local bin, lib = mt:match("(%S+)$"), CACHE .. "/tillandsias-builder/lib/jq"
        local rc4, o4 = sh("private-lib", [==[
printf '{"a":1}' | env LD_LIBRARY_PATH="$2" "$1" -r .a >/dev/null 2>&1 || { echo "runs:$?"; exit 0; }
LD_LIBRARY_PATH="$2" ldd "$1" 2>/dev/null | awk '/libjq/{print "loaded:" $3}'
]==], { bin, lib })
        local loaded = o4:match("loaded:(%S+)")
        if o4:find("runs:", 1, true) then bad("the materialized jq does not actually run (exit " .. (o4:match("runs:(%d+)") or "?") .. ")")
        elseif not loaded then bad("could not determine which libjq the materialized binary loads")
        elseif loaded:sub(1, #lib + 1) == lib .. "/" then
            ok("materialized jq runs AND loads its PRIVATE libjq (" .. loaded .. ") — the copy does not depend on the host having the tool")
        else
            bad("materialized jq loaded the HOST's libjq (" .. loaded .. ") — on a host without jq this copy would fail at exec; the closure is not travelling with the binary")
        end
    end

    -- ── 5. a corrupt cache entry is re-extracted and verified, not trusted ──
    sh("corrupt", 'c="$1/tillandsias-builder"; mkdir -p "$c/bin" "$c/lib/jq"; printf \'this is not an ELF binary\\n\' > "$c/bin/jq"; chmod 755 "$c/bin/jq"; rm -f "$c/lib/jq"/*\n', { CACHE })
    local m5 = materialize(CACHE)
    if m5 == "" then
        bad("materialize_tool gave up on a corrupt cache entry instead of re-extracting")
    else
        local rc5 = sh("corrupt-run", 'printf \'{"a":1}\' | env LD_LIBRARY_PATH="$2" "$1" -r .a >/dev/null 2>&1\n', { m5:match("(%S+)$"), CACHE .. "/tillandsias-builder/lib/jq" })
        if rc5 ~= 0 then bad("materialize_tool returned a path from a CORRUPT cache entry — it trusted the cache instead of verifying it")
        else ok("a corrupt cache entry is re-extracted and verified, not trusted") end
    end

    -- ── 6-7. the pilot caller, timed on three tool paths ──
    local _, rt = sh("runtime-dir", 'printf "%s" "${XDG_RUNTIME_DIR:-/run/user/$(id -u 2>/dev/null || echo 0)}"\n')
    rt = trim(rt)
    local rtok = sh("runtime-dir-test", '[ -d "$1" ]\n', { rt })
    if rt == "" or rtok ~= 0 then
        skip("arms 6-7 need a usable XDG_RUNTIME_DIR")
    else
        FIXLOG = W .. "/pilot.jsonl"
        sh("fixlog", [==[
mkdir -p "$(dirname "$1")" 2>/dev/null; : > "$1"
i=1; while [ "$i" -le 60 ]; do printf '{"ts":%d,"stage":"proxy","state":"progress","detail":"chatter %d with spaces"}\n' "$i" "$i" >> "$1"; i=$((i + 1)); done
for st in proxy git inference forge; do printf '{"ts":9,"stage":"%s","state":"started","detail":"up"}\n' "$st" >> "$1"; done
printf '{"ts":9,"stage":"browser","state":"route_ready","detail":"ok"}\n' >> "$1"
printf '{"ts":9,"stage":"browser","state":"launched","detail":"ok"}\n'    >> "$1"
]==], { FIXLOG })
        -- fast_tool is asked once, outside the loop: inside it, every line pays for it again.
        local function pilot(extra)
            local t0 = time.now_ms()
            local r = shell.run("tool-materialize-pilot", [==[
. "$1/scripts/lib/tool-dispatch.sh"; . "$1/scripts/lib/tool-materialize.sh"
JQ="$(fast_tool jq)"; n=0; last=""
while IFS= read -r line; do
    last="$($JQ -r .state 2>/dev/null <<< "$line")" && n=$((n + 1))
done < "$2"
printf 'lines=%s last=%s\n' "$n" "$last"
]==],
                { args = { ROOT, FIXLOG }, cwd = ROOT, env = with(extra), strict = false, timeout_ms = 600000 })
            return trim(r.stdout), time.now_ms() - t0
        end
        sh("rm-cache", 'rm -rf "$1"\n', { CACHE })
        local host_out, host_ms = pilot()
        local mat_out, mat_ms = pilot{ PATH = W .. "/bin", TILLANDSIAS_TOOL_CACHE = CACHE, XDG_RUNTIME_DIR = rt, HOME = BASE.HOME or "/tmp" }
        local force = envs("TILLANDSIAS_TOOL_MATERIALIZE_FORCE_MARGIN_FAIL")
        local pc_out, pc_ms
        if force then pc_out, pc_ms = host_out, mat_ms * 2 + 1
        else pc_out, pc_ms = pilot{ PATH = W .. "/bin", TILLANDSIAS_TOOL_CACHE = "/proc/nonexistent-914ahsy", XDG_RUNTIME_DIR = rt, HOME = BASE.HOME or "/tmp" } end

        -- 6
        if host_out ~= "lines=66 last=launched" then bad("the pilot did not read the log even with host jq — fixture log is wrong, not the code: " .. host_out) end
        if host_out ~= mat_out then bad("MATERIALIZED path gives a DIFFERENT verdict than host jq: host='" .. host_out .. "' materialized='" .. mat_out .. "'")
        elseif host_out ~= pc_out then bad("PER-CALL path gives a DIFFERENT verdict than host jq: host='" .. host_out .. "' percall='" .. pc_out .. "'")
        else ok("pilot verdict identical on all three tool paths (host / materialized / per-call): " .. host_out) end

        -- 7. the regime probe: injected values first, then the host's own (LC_ALL=C pins a
        -- dotted decimal on BSD, 2626-yzqe).
        local _, reg = sh("regime", [==[
printf 'load=%s\n' "${TILLANDSIAS_TOOL_MATERIALIZE_LOADAVG-$( { cut -d' ' -f1 /proc/loadavg 2>/dev/null; } || true)}"
[ -z "${TILLANDSIAS_TOOL_MATERIALIZE_LOADAVG-}" ] && [ ! -r /proc/loadavg ] && printf 'load=%s\n' "$(LC_ALL=C sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')"
printf 'cpus=%s\n' "${TILLANDSIAS_TOOL_MATERIALIZE_CPUS-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)}"
printf 'avail=%s\n' "${TILLANDSIAS_TOOL_MATERIALIZE_AVAIL_KB-$(df -Pk "$1" 2>/dev/null | awk 'NR==2{print $4}')}"
]==], { CACHE })
        local load, cpus, avail
        for l in (reg .. "\n"):gmatch("([^\n]*)\n") do
            local k, v = l:match("^(%a+)=(.*)$")
            if k == "load" and v ~= "" then load = v elseif k == "cpus" then cpus = v elseif k == "avail" then avail = v end
        end
        cpus = tonumber(cpus) or 1
        local regime = ""
        if not load or not load:match("^[%d%.]+$") then regime = "no-regime-probe"
        else
            local ip, fp = load:match("^(%d*)%.?(%d*)$")
            local x100 = (tonumber(ip) or 0) * 100 + (tonumber(((fp or "") .. "00"):sub(1, 2)) or 0)
            if x100 >= cpus * 75 then regime = "loaded-host:load=" .. load .. ":cpus=" .. cpus end
        end
        if avail and avail:match("^%d+$") and tonumber(avail) < 262144 then
            regime = (regime ~= "" and regime .. "," or "") .. "low-space:availkb=" .. avail
        end
        local stub = envs("TILLANDSIAS_TOOL_MATERIALIZE_STUB_OUTPUT")
        local nums = mat_ms .. "ms vs " .. pc_ms .. "ms"
        if stub then out.line(stub)
        elseif mat_ms <= 0 or pc_ms <= 0 then skip("arm 7 could not time the runs")
        elseif mat_ms * 4 < pc_ms and not force then
            ok("materialized run is >4x faster than per-call dispatch (" .. nums .. "; host jq " .. host_ms .. "ms) — cold cache, extraction included; regime quiet (load " .. (load or "?") .. " on " .. cpus .. " cpus, " .. (avail or "?") .. "kB free)")
        elseif regime ~= "" then
            out.line("skip:tool-materialize-margin:" .. regime .. " (" .. nums .. ", ratio under 4x; host jq " .. host_ms .. "ms) — ratio not meaningful in this regime, re-run on a quiet host to verify the mechanism")
        else
            bad("ARM 7: materialization bought less than 4x over per-call dispatch (" .. nums .. "; host jq " .. host_ms .. "ms) — the mechanism is not working; check that the toolbox is reachable and the cache is writable. Regime probe found the host QUIET (load " .. (load or "?") .. " on " .. cpus .. " cpus, " .. (avail or "?") .. "kB free), so load is not the explanation")
        end
    end
end

cleanup()
if fail > 0 then
    out.line("tool-materialize: FAIL")
    verdict.emit("violation:tool-materialize:" .. fail .. "-failed", 1)
end
verdict.emit("ok:tool-materialize:all", 0)
