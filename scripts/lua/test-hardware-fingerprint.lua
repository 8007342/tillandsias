#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:805-r98w, order:1375-2x4e, order:2333-rqjn, order:2880-3k7a
--
-- test-hardware-fingerprint.lua — scripts/lua/hardware-fingerprint.lua REFUSES a
-- twin claim that is not true.
--
--   1 the same machine model with another kernel/hostname is a twin
--   2 two CPU parts are not twins though every other field, the GPU name included,
--     agrees, and the refusal names the field (AMD ships the 840M and 860M under
--     one PCI name). same-gpu-different-cpu.json is yoga's document with only the
--     CPU changed, a CONSTRUCTED variant, not any host's report
--   3 a document fingerprints the same from any directory, and to the value the
--     retired .sh gave it, so a recorded fingerprint stays comparable
--   4 a document with no CPU device refuses (exit 2) in both modes: every such
--     document would otherwise hash alike
--   5 two unreadable documents are refused (exit 2), never twins
--   6 the JSON view carries every field the canonical string hashes
--   7 a cross-vantage pair is refused, not given a hardware verdict
--   8 with no file, the installed tray is asked; a tray without a document is refused
--   9 RAM is hashed as a 4 GB class, not an exact figure
--
-- Verdict: ok:hardware-fingerprint:<n> arms | violation:hardware-fingerprint:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("hardware-fingerprint")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local FP = ROOT .. "/scripts/lua/hardware-fingerprint.lua"
local FIX = "scripts/fixtures/hardware-fingerprint/"
local YOGA, OTHER, SYN = ROOT .. "/" .. FIX .. "yoga-linux.json", ROOT .. "/" .. FIX .. "yoga-linux-other-install.json",
    ROOT .. "/" .. FIX .. "same-gpu-different-cpu.json"
local W = T:scratch()
local function fp(args, extra)
    local a = { PLAN, "script", "run", FP, "--", timeout_ms = 60000 }
    for k, v in pairs(extra or {}) do a[k] = v end
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = T:run(a)
    return r.code, r.stdout or "", (r.stdout or "") .. (r.stderr or "")
end
local function has(s, w) return s:find(w, 1, true) ~= nil end

local c, o, all = fp{ "compare", YOGA, OTHER }
T:arm("1 another kernel and hostname is still a twin", c == 0 and o:sub(1, 5) == "twin:", all)

c, o, all = fp{ "compare", YOGA, SYN }
local doc, syn = json.parse(fs.read(FIX .. "yoga-linux.json")), json.parse(fs.read(FIX .. "same-gpu-different-cpu.json"))
local function gpu(x) for _, dev in ipairs(x.devices) do if dev.device_class == "gpu" then return dev.name end end end
T:arm("2 two CPU parts are NOT TWINS, naming cpu_model", c == 1 and has(all, "NOT TWINS") and has(all, "cpu_model"), "rc=" .. tostring(c) .. " " .. all)
T:arm("2 both documents share one GPU model string", gpu(doc) ~= nil and gpu(doc) == gpu(syn), tostring(gpu(doc)) .. " vs " .. tostring(gpu(syn)))

local ca, a = fp{ YOGA }
local cb, b = fp({ YOGA }, { cwd = W.abs })
T:arm("3 one document, one fingerprint, from any directory", ca == 0 and cb == 0 and a == b and a == "ok:hardware-fingerprint:f1d9c524490154ac\n", a .. " vs " .. b)

local nocpu = json.parse(fs.read(FIX .. "yoga-linux.json"))
local kept = {}
for _, dev in ipairs(nocpu.devices) do if dev.device_class ~= "cpu" then kept[#kept + 1] = dev end end
nocpu.devices = kept
fs.write(W.rel .. "/nocpu.json", json.encode(nocpu))
T:arm("4 no CPU device: --json refuses with 2", #kept > 0 and fp{ "--json", W.abs .. "/nocpu.json" } == 2, "rc=" .. tostring((fp{ "--json", W.abs .. "/nocpu.json" })))
T:arm("4 no CPU device: the plain fingerprint refuses with 2", fp{ W.abs .. "/nocpu.json" } == 2, "rc=" .. tostring((fp{ W.abs .. "/nocpu.json" })))

c, o, all = fp{ "compare", "/nonexistent/a.json", "/nonexistent/b.json" }
T:arm("5 two unreadable documents are refused with 2 and said so", c == 2 and has(all:lower(), "cannot read"), "rc=" .. tostring(c) .. " " .. all)

c, o, all = fp{ "--json", YOGA }
local okv, view = pcall(json.parse, (o:gsub("\nok:[^\n]*\n$", "")))
local lost = {}
for _, f in ipairs({ "cpu_model", "cpu_physical", "cpu_logical", "gpu_model", "npu_vendor", "npu_node", "ram_class_gb" }) do
    if not okv or type(view) ~= "table" or not o:find('"' .. f .. '"%s*:') then lost[#lost + 1] = f end
end
T:arm("6 the JSON view carries every hashed field", c == 0 and #lost == 0, "lost " .. table.concat(lost, ",") .. " " .. all)

local cross = json.parse(fs.read(FIX .. "yoga-linux.json"))
cross.host.host_kind = "windows"
fs.write(W.rel .. "/cross.json", json.encode(cross))
c, o, all = fp{ "compare", YOGA, W.abs .. "/cross.json" }
T:arm("7 a cross-vantage pair is refused, with no hardware verdict", c == 2 and has(all, "refused:cross-vantage-comparison") and not has(all, "NOT TWINS"),
    "rc=" .. tostring(c) .. " " .. all)

-- A stub tray: the accel summary line, then whatever ./doc holds.
fs.write(W.rel .. "/tray", '#!/usr/bin/env bash\n[ "$*" = --capabilities ] || exit 9\necho "accel_class=stub"\ncat "${0%/*}/doc"\n')
T:must{ "chmod", "+x", W.abs .. "/tray" }
local function tray(body)
    fs.write(W.rel .. "/doc", body)
    return fp({}, { env = { TILLANDSIAS_INSTALLED_BIN = W.abs .. "/tray" } })
end
c, o, all = tray(fs.read(FIX .. "same-gpu-different-cpu.json"))
T:arm("8 with no file it asks the installed tray and skips its summary line",
    c == 0 and o == "ok:hardware-fingerprint:8cea7664f8d46667\n", "rc=" .. tostring(c) .. " " .. all)
c, o, all = tray("not a document\n")
T:arm("8 a tray that prints no document is refused with 2", c == 2 and has(o, "refused:hardware-fingerprint:not-json"), "rc=" .. tostring(c) .. " " .. all)

local ram = json.parse(fs.read(FIX .. "yoga-linux.json"))
local function ram_class(gb)
    ram.host.ram_gb = gb
    fs.write(W.rel .. "/ram.json", json.encode(ram))
    return select(2, fp{ "--json", W.abs .. "/ram.json" }):match('"ram_class_gb": "([^"]*)"')
end
local r15, r12, r16 = ram_class(15), ram_class(12), ram_class(16)
T:arm("9 RAM is hashed as a 4 GB class", r15 == "12-16" and r12 == "12-16" and r16 == "16-20",
    tostring(r15) .. " " .. tostring(r12) .. " " .. tostring(r16))
T:finish()
