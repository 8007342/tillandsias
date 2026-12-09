-- @trace order:1941-rlim, order:2706-2aqu
-- @class observing
--
-- provider-limit.lua — the clock of images/default/lib-provider-limit.sh, run by
-- `tillandsias-plan script run --helper` (openspec change forge-lua-helpers).
-- Ported 2706-2aqu to pay the forge-helper-shell items lib-provider-limit.sh:date:*:
-- the six `date` forks (GNU and BSD spellings) become one runner call per
-- question. The shell keeps the record file, the wording and the verdicts.
--
--   now               the current UTC epoch seconds
--   stamp <hold>      `<until> <until-utc> <now-utc>`: now + hold, and both as
--                     ISO-8601 UTC (the record line minus nothing)
--   utc <epoch>       one epoch as ISO-8601 UTC (the fixture checks the
--                     conversion against the system clock with this)
--
-- The civil-date conversion is Howard Hinnant's days-from-civil inverse, exact
-- for every epoch >= 0; no host `date`, so GNU and BSD give the same answer.

local mode = arg[1] or ""

local function utc(t)
    local days, secs = t // 86400, t % 86400
    local z = days + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and mp + 3 or mp - 9
    local y = yoe + era * 400 + (m <= 2 and 1 or 0)
    return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, secs // 3600, (secs % 3600) // 60, secs % 60)
end

local function int(s)
    if type(s) ~= "string" or not s:match("^%d+$") then return nil end
    return math.tointeger(tonumber(s))
end

local now = time.now_ms() // 1000
if mode == "now" then
    print(now)
elseif mode == "stamp" and int(arg[2]) then
    local untl = now + int(arg[2])
    print(untl .. " " .. utc(untl) .. " " .. utc(now))
elseif mode == "utc" and int(arg[2]) then
    print(utc(int(arg[2])))
else
    error("provider-limit.lua: usage: now | stamp <hold-seconds> | utc <epoch>")
end
