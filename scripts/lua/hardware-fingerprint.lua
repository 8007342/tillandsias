#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:805-r98w, order:1375-2x4e, order:2880-3k7a
-- @env HOME PATH TILLANDSIAS_INSTALLED_BIN
-- @env-inherit XDG_CACHE_HOME
--
-- hardware-fingerprint.lua — a comparable HARDWARE FINGERPRINT derived from a
-- capability document, so two hosts can be shown identical rather than asserted
-- identical. Ported from hardware-fingerprint.sh; the fingerprints are the same.
--
-- WHY. Fleet accel findings are confounded: hosts differ in hardware AND OS AND
-- container substrate at once. A same-hardware pair leaves the substrate as the
-- only free variable, but a control you cannot VERIFY is not a control. This
-- answers "is this the same machine MODEL", not "the same installation", so it
-- leaves out kernel release, driver version, hostname and probe identity.
--
-- `compare` exists to REFUSE a twin claim, not to bless one. On its first real
-- use (2026-08-30, yoga vs yolanda) it refused: AMD ships the Radeon 840M and
-- 860M under ONE PCI name, and only the CPU model told the two hosts apart.
--
-- Usage: tillandsias-plan script run scripts/lua/hardware-fingerprint.lua --
--          [--json] [<capabilities.json>]     the fingerprint, or every hashed field
--          compare <a.json> <b.json>
-- With no file it asks the installed tray (`--capabilities`). A relative path is
-- read from the repository root. Reads only; writes nothing.
--
-- Last line, and exit code:
--   ok:hardware-fingerprint:<16 hex>            0
--   ok:hardware-fingerprint:twin:<16 hex>       0
--   violation:hardware-fingerprint:not-twins    1
--   refused:cross-vantage-comparison            2
--   refused:hardware-fingerprint:<reason>       2   (why on stderr)
--
-- `tillandsias --hardware-fingerprint` is a separate implementation with
-- its own hash (accel_probe.rs); the two values are not comparable.

local NAME = "hardware-fingerprint"
-- Part of the hashed string on purpose: if the field set changes, every
-- fingerprint changes, so an old value is never silently compared with a new one.
local SCHEMA = "hwfp-v1"
-- The hashed fields, in hash order. gpu_model IS A WEAK DISCRIMINATOR: two parts
-- can share one PCI name, and across platforms it is not even the same kind of
-- fact (WSL2 reports the /dev/dxg path, native Windows may report nothing).
local FIELDS = { "cpu_model", "cpu_physical", "cpu_logical", "gpu_model", "npu_vendor", "npu_node", "ram_class_gb" }

-- A refusal unwinds to the one verdict call at the bottom.
local function refuse(reason, why) error({ line = "refused:" .. reason, why = why }, 0) end

-- JSON null, false and absent all mean "not recorded".
local function known(v, default)
    if v == nil or v == false or v == json.null then return default end
    return v
end
local function tbl(v) return type(v) == "table" and v or {} end

local function parse(body, what)
    local ok, doc = pcall(json.parse, body)
    if not ok or type(doc) ~= "table" then
        refuse(NAME .. ":not-json", what .. " is not a readable JSON capability document")
    end
    return doc
end

local function load(path)
    -- A document may live outside the repository, where fs.read does not reach.
    local r = proc.run{ argv = { "cat", "--", path }, timeout_ms = 30000 }
    if not r.ok then
        refuse(NAME .. ":cannot-read", "cannot read " .. path .. ": an absent document is not evidence of anything")
    end
    return parse(r.stdout, path)
end

local function from_tray()
    local which = require("common.fixture").which
    local named, home = env.get("TILLANDSIAS_INSTALLED_BIN") or "", env.get("HOME") or ""
    local bin = (named ~= "" and which(named)) or (home ~= "" and which(home .. "/.local/bin/tillandsias")) or which("tillandsias")
    if not bin then
        refuse(NAME .. ":no-document", "no capability document given and no installed tillandsias to ask")
    end
    local r = proc.run{ argv = { bin, "--capabilities" }, timeout_ms = 300000 }
    if not r.ok then refuse(NAME .. ":capabilities-failed", bin .. " --capabilities failed (" .. tostring(r.status) .. ")") end
    -- The tray prints a one-line accel summary first, then the document.
    return parse(r.stdout:match("^[^\n]*\n(.*)$") or "", bin .. " --capabilities")
end

-- The document's identifying fields.
local function fields(doc)
    local function first(class)
        for _, d in ipairs(tbl(doc.devices)) do
            if type(d) == "table" and d.device_class == class then return d end
        end
        return {}
    end
    local cpu, gpu, npu = first("cpu"), first("gpu"), first("npu")
    local cores = tbl(cpu.cpu_cores)
    -- RAM is a 4 GB CLASS: one model reports a slightly different total when
    -- firmware reserves more. DOCUMENT-ONLY: reading /proc/meminfo when it is
    -- missing would borrow this machine's number for another host's document,
    -- and bless a false twin. "unknown" only costs one field.
    local gb, ram = known(tbl(doc.host).ram_gb), "unknown"
    if type(gb) == "number" then
        local low = math.floor(gb / 4) * 4
        ram = string.format("%d-%d", low, low + 4)
    end
    return {
        cpu_model = known(cpu.name, "none"),
        cpu_physical = known(cores.physical, 0),
        cpu_logical = known(cores.logical, 0),
        gpu_model = known(gpu.name, "none"),
        npu_vendor = known(npu.vendor, "none"),
        npu_node = known(npu.device_node, "none"),
        ram_class_gb = ram,
    }
end

-- Hashed over a string built here field by field, never over a JSON
-- serialization: serializers differ in key order and number spelling.
local function fingerprint(f, what)
    -- A document that taught us nothing must not fingerprint: every such
    -- document would hash alike and compare as twins.
    if f.cpu_model == "none" or f.cpu_model == "" then
        refuse(NAME .. ":no-cpu-device", what .. " carries no CPU device, so there is nothing to fingerprint")
    end
    local s = { SCHEMA }
    for _, k in ipairs(FIELDS) do s[#s + 1] = k .. "=" .. tostring(f[k]) end
    return hash.sha256(table.concat(s, "\n") .. "\n"):sub(1, 16)
end

local function compare(a, b)
    local da, db = load(a), load(b)
    -- The substrate CHANGES the device records: one machine reports a
    -- paravirtual GPU under WSL2 and no GPU natively. So across vantages neither
    -- verdict can be given, and NOT TWINS would read as "different hardware".
    local ka, kb = known(tbl(da.host).host_kind, "unknown"), known(tbl(db.host).host_kind, "unknown")
    if ka ~= kb then
        refuse("cross-vantage-comparison", a .. " is host_kind=" .. tostring(ka) .. "; " .. b .. " is host_kind=" .. tostring(kb)
            .. ". One machine seen from two vantages reports different devices; compare documents taken from the same vantage")
    end
    local fa, fb = fields(da), fields(db)
    local ha, hb = fingerprint(fa, a), fingerprint(fb, b)
    if ha == hb then
        out.line("twin: both documents fingerprint " .. ha
            .. " — same machine model, so a difference between these hosts isolates the substrate")
        return "ok:" .. NAME .. ":twin:" .. ha, 0
    end
    out.line("NOT TWINS: " .. a .. " fingerprints " .. ha .. ", " .. b .. " fingerprints " .. hb)
    out.line("The hosts differ in these identifying fields:")
    for _, k in ipairs(FIELDS) do
        if fa[k] ~= fb[k] then out.line("  " .. k .. ": " .. json.encode(fa[k]) .. " vs " .. json.encode(fb[k])) end
    end
    out.line("A comparison between these two hosts does NOT isolate the OS or the container")
    out.line("substrate: any delta bundles the hardware difference above. Do not key a tier")
    out.line("matrix on this pair as a control (805-r98w).")
    return "violation:" .. NAME .. ":not-twins", 1
end

local function main()
    local args = arg or {}
    if args[1] == "compare" then
        if #args ~= 3 then refuse(NAME .. ":usage", "usage: compare <a.json> <b.json>") end
        return compare(args[2], args[3])
    end
    local as_json = args[1] == "--json"
    local path = args[as_json and 2 or 1] or ""
    local f = fields(path ~= "" and load(path) or from_tray())
    local fp = fingerprint(f, path ~= "" and path or "the installed tray's document")
    if as_json then
        out.line('{\n  "fingerprint": "' .. fp .. '",')
        for i, k in ipairs(FIELDS) do
            out.line('  "' .. k .. '": ' .. json.encode(f[k]) .. (i < #FIELDS and "," or "\n}"))
        end
    end
    return "ok:" .. NAME .. ":" .. fp, 0
end

local ok, line, code = pcall(main)
if not ok then
    if type(line) ~= "table" then error(line, 0) end
    log.raw("  why: " .. line.why)
    line, code = line.line, 2
end
verdict.emit(line, code)
