#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:850-bif2, spec:accel-capability-probe, order:1125-wi4d, order:1546-b8ba, order:2898-habu
-- @env LOCALAPPDATA TILLANDSIAS_HEADLESS_BIN TILLANDSIAS_HOST_KIND
-- @env-profile podman
--
-- host-capability-probe.lua — this host's capability row, for the Linux, macOS
-- and forge loci. Ported from host-capability-probe.sh. The Windows-host locus
-- keeps its own generator, windows-host-capability-probe.lua.
--
-- It wraps the real probe (`tillandsias --capabilities`, accel_probe.rs) into a
-- ready-to-file fragment. Rows used to be assembled by hand, and one was filed
-- through an unquoted heredoc that ran its own backticks (850-bif2).
--
-- Usage: tillandsias-plan script run --helper scripts/lua/host-capability-probe.lua -- [flags]
--   --fragment    a ledger fragment (default: the bare document JSON)
--   --locus L     default: in-guest when TILLANDSIAS_HOST_KIND=forge, windows-host
--                 when the document says windows, else bare-metal
--   --writer W    default: forge | windows | macos | linux_immutable | linux_mutable
--   --ts T        default: now, UTC
--
-- A --helper: stdout is the document or fragment alone, so it can be redirected
-- into plan/index.d/<utc>-capability-row-<host>.yaml, and it is written only
-- after everything succeeded. Any failure exits 1 with the reason on stderr and
-- nothing on stdout (the .sh's exit 2 for "no usable binary" is gone; the
-- message says which it was). Writes nothing.
--
-- TILLANDSIAS_HEADLESS_BIN names the probe binary. Otherwise the first current
-- one of ./target/release, ./target/debug (1154-6big), the Windows install
-- directory and PATH.

local function fail(why) error("host-capability-probe: " .. why, 0) end

local opt, fragment = {}, false
do
    local i = 1
    while i <= #arg do
        local name = arg[i]:match("^%-%-(%a+)$")
        if name == "fragment" then
            fragment = true
            i = i + 1
        elseif name == "locus" or name == "writer" or name == "ts" then
            local v = arg[i + 1] or ""
            if v == "" then fail("usage: --" .. name .. " needs a value") end
            opt[name] = v
            i = i + 2
        else
            fail("usage: [--fragment] [--locus L] [--writer W] [--ts T], not " .. arg[i])
        end
    end
end

-- No cwd: the runner starts a child at the root of the checkout it is run in,
-- which is whose ./target the candidates name.
local function run(argv)
    local r = proc.run{ argv = argv, stdin = "", timeout_ms = 120000 }
    return r.status == "exited" and r.code or -1, r.stdout or "", r.status
end

-- ------------------------------------------------------------- probe binary
-- 1171-ccf2. install-windows.ps1 installs here and does not put it on PATH.
-- LOCALAPPDATA is unset off Windows, so a Linux guest never looks.
local function windows_install()
    local base = env.get("LOCALAPPDATA") or ""
    return base ~= "" and base:gsub("\\", "/") .. "/Programs/Tillandsias/tillandsias.exe" or ""
end

-- 1172-dyvd. RUNNING IS NOT CURRENT. A stale binary that runs published a row
-- saying yolanda had no GPU and no NPU; it has both, and scheduling reads the
-- row. Every current build prints `accel_side=` in its envelope, so a binary
-- without it predates the contract: refused by name, and the search goes on.
-- Never judged by mtime: a fresh clone makes every source file newer.
local function resolve()
    for _, c in ipairs{ env.get("TILLANDSIAS_HEADLESS_BIN") or "", "./target/release/tillandsias",
        "./target/debug/tillandsias", windows_install(), "tillandsias" } do
        if c ~= "" and run{ c, "--inference-tier" } == 0 then
            local code, caps = run{ c, "--capabilities" }
            if code == 0 and text.contains(caps, "accel_side=") then return c end
            log.raw("refused:probe:stale-candidate:" .. c .. "\n"
                .. "  why: it RUNS but its --capabilities failed or omits accel_side, so it predates the\n"
                .. "  current envelope contract and would publish a row in an older vocabulary (1172-dyvd).\n"
                .. "  remedy: rebuild it (cargo build --release -p tillandsias-headless), or set\n"
                .. "  TILLANDSIAS_HEADLESS_BIN to a current binary.")
        end
    end
    fail("no CURRENT tillandsias binary (build or install one; a stale candidate that was refused is named above, 1172-dyvd)")
end
local PROBE = resolve()

-- ----------------------------------------------------------------- document
-- --fresh (852-dk9z): the probe bypasses its cache, so a row is a fresh probe.
-- Output: one envelope line, then the JSON document, which is passed on as is.
local code, raw = run{ PROBE, "--capabilities", "--fresh" }
if code ~= 0 then fail(PROBE .. " --capabilities --fresh failed (exit " .. code .. ")") end
raw = raw:gsub("\r\n", "\n"):gsub("\n+$", "")
if raw:sub(1, 12) == "accel_class=" then raw = raw:match("^[^\n]*\n(.*)$") or "" end
local ok, doc = pcall(json.parse, raw)
local host = ok and type(doc) == "table" and type(doc.host) == "table" and doc.host or {}
-- A FLOOR, not an equality (793-qr4t): the document only grows, and an exact
-- pin made the first schema bump unpublishable on every host.
if type(host.host_id) ~= "string" or host.host_id == "" or (tonumber(doc.schema_version) or 0) < 2 then
    fail("the probe document is not a schema-2-or-later capability document with a host_id")
end
if not fragment then
    out.line(raw)
    do return end
end

-- ----------------------------------------------------------------- fragment
-- 1125-wi4d. The document already says what kind of host this is. Guessing it
-- again from uname labelled a Windows host linux_mutable at bare-metal, which
-- wedged its ledger (the fold keys on host_id and locus) and misrouted work.
local forge = env.get("TILLANDSIAS_HOST_KIND") == "forge"
local windows = host.host_kind == "windows"
local function immutable()
    if run{ "test", "-e", "/run/ostree-booted" } == 0 then return true end
    local _, _, status = run{ "rpm-ostree", "--version" }
    return status ~= "spawn_failed"
end
local function writer()
    if forge then return "forge" end
    if windows then return "windows" end
    local _, kernel = run{ "uname", "-s" }
    if text.trim(kernel) == "Darwin" then return "macos" end
    return immutable() and "linux_immutable" or "linux_mutable"
end
local locus = opt.locus or (forge and "in-guest" or windows and "windows-host" or "bare-metal")
out.line("# Ledger fragment — append-only, IMMUTABLE once written.\n"
    .. "# Capability row for host_id '" .. host.host_id .. "' (locus " .. locus .. "), generated by\n"
    .. "# scripts/lua/host-capability-probe.lua --fragment (order 850-bif2) around the\n"
    .. "# accel_probe.rs document — never hand-assembled (the unquoted-heredoc\n"
    .. "# incident on this packet is why this generator exists).\n"
    .. "# NOTE: compaction deliberately refuses to fold 'capabilities:' fragments\n"
    .. "# (order 843-624y) — the channel has no base representation yet (846-idhn).\n"
    .. "capabilities:\n"
    .. '  - ts: "' .. (opt.ts or os.date("!%Y-%m-%dT%H:%M:%SZ")) .. '"\n'
    .. "    host: " .. (opt.writer or writer()) .. "\n"
    .. "    locus: " .. locus .. "\n"
    .. "    document:\n"
    .. "      " .. raw:gsub("\n", "\n      "))
