#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:inference-policy-router
-- @trace order:2686-wvip
--
-- test-capability-record-shape.lua — the CAP (capability record) shape gate,
-- over the builder's own fixtures in crates/tillandsias-headless/src/testdata/capability/
-- (capability::tests::litmus_fixtures_match_the_builder fails when they drift).
-- Replaces shape.jq: new code carries no jq (the jq call-site ratchet).
--
-- Arms: host, host-changed and guest pass the shape; the epoch bumps on a change;
-- a guest's profile is unknown with local lanes off; and NEGATIVE CONTROLS
-- (residency, code in a field, a missing field, an extra field, a non-boolean
-- capability) are each refused, so a check that accepts everything cannot pass.
--
-- Verdict: ok:capability-record-shape:<n> arms | violation:capability-record-shape:<arm>

local D = "crates/tillandsias-headless/src/testdata/capability"

local REQUIRED = { "schema_version", "epoch", "observed_at", "max_age_secs", "scope", "profile",
    "accel", "roles", "models", "max_loaded", "versions", "capabilities" }
local CAPS = { "local_chat", "local_experts", "embed", "vision", "image", "tts", "transcribe",
    "music", "cloud" }

local function set(list) local s = {} for _, k in ipairs(list) do s[k] = true end return s end
local REQ, CAPSET = set(REQUIRED), set(CAPS)

local function load(name)
    local body = fs.read(D .. "/" .. name .. ".json")
    if not body then out.line("FAIL: cannot read " .. name) verdict.emit("violation:capability-record-shape:read", 1) end
    return json.parse(body)
end

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local c = {} for k, x in pairs(v) do c[k] = deep_copy(x) end return c
end

-- Walk every key path and string value.
local function walk(v, path, on_key, on_string)
    if type(v) == "table" then
        for k, x in pairs(v) do
            local p = path == "" and tostring(k) or (path .. "." .. tostring(k))
            on_key(p)
            walk(x, p, on_key, on_string)
        end
    elseif type(v) == "string" then
        on_string(v)
    end
end

local CODE = { "function", "return ", "=>", "require%(", "os%.", "eval", "%$%(", "`", "<script", "%f[%w]end%f[%W]" }

-- "ok" or "bad:<reason>", the same rules shape.jq had.
local function shape(r)
    for k in pairs(r) do if not REQ[k] then return "bad:extra-field:" .. k end end
    for _, k in ipairs(REQUIRED) do if r[k] == nil then return "bad:missing-field:" .. k end end
    local resid, code = false, false
    walk(r, "", function(p)
        local l = p:lower()
        if l:find("resid", 1, true) or l:find("warm", 1, true) or l:find("loaded_now", 1, true) then resid = true end
    end, function(s)
        for _, pat in ipairs(CODE) do if s:find(pat) then code = true end end
    end)
    if resid then return "bad:residency-field" end
    if code then return "bad:code-in-field" end
    local n = 0
    for k, v in pairs(r.capabilities) do
        if not CAPSET[k] then return "bad:capability-set" end
        if type(v) ~= "boolean" then return "bad:capability-not-boolean" end
        n = n + 1
    end
    if n ~= #CAPS then return "bad:capability-set" end
    if type(r.epoch) ~= "number" or r.epoch < 1 then return "bad:epoch" end
    if type(r.max_age_secs) ~= "number" or r.max_age_secs < 1 then return "bad:max-age" end
    for _, m in pairs(r.models) do
        for _, f in ipairs({ "ctx", "synth_refusal_floor", "fat" }) do
            local t = type(m[f])
            if t ~= "number" and t ~= "boolean" then return "bad:model-field" end
        end
    end
    return "ok"
end

local arms = 0
local function arm(ok, name, why)
    if not ok then
        out.line("FAIL " .. name .. ": " .. tostring(why))
        verdict.emit("violation:capability-record-shape:" .. name, 1)
    end
    out.line("ok: " .. name)
    arms = arms + 1
end

local host, changed, guest = load("host"), load("host-changed"), load("guest")
for _, nr in ipairs({ { "host", host }, { "host-changed", changed }, { "guest", guest } }) do
    local name, r = nr[1], nr[2]
    local s = shape(r)
    arm(s == "ok", "shape-" .. name, s)
end

-- The epoch bumps on a change, and something other than epoch/observed_at changed.
local a, b = deep_copy(host), deep_copy(changed)
a.epoch, a.observed_at, b.epoch, b.observed_at = nil, nil, nil, nil
arm(changed.epoch > host.epoch and json.encode(a) ~= json.encode(b), "epoch-bumped-on-change",
    host.epoch .. " -> " .. changed.epoch)

-- A guest's profile is unknown, never windows, with every local lane off.
local local_on = false
for k, v in pairs(guest.capabilities) do if k ~= "cloud" and v then local_on = true end end
arm(guest.scope == "guest" and guest.profile == "unknown" and table.is_empty(guest.roles)
    and not local_on and not json.encode(guest):find("windows", 1, true), "guest-unknown", guest.profile)

-- NEGATIVE CONTROLS: each broken record is refused.
local function broken(mut) local r = deep_copy(host) mut(r) return shape(r) end
local model_names = {}
for k in pairs(host.models) do model_names[#model_names + 1] = k end
table.sort(model_names)
local first_model = model_names[1]
local negatives = {
    { "residency", function(r) r.models[first_model].resident = true end },
    { "code-in-accel", function(r) r.accel.envelope = "os.execute(1)" end },
    { "code-in-profile", function(r) r.profile = "function() return 1 end" end },
    { "missing-max-age", function(r) r.max_age_secs = nil end },
    { "extra-field", function(r) r.render = "x" end },
    { "capability-not-boolean", function(r) r.capabilities.cloud = "yes" end },
}
for _, n in ipairs(negatives) do
    local name, mut = n[1], n[2]
    local s = broken(mut)
    arm(s:sub(1, 4) == "bad:", "refuses-" .. name, s)
end

verdict.emit("ok:capability-record-shape:" .. arms .. " arms", 0)
