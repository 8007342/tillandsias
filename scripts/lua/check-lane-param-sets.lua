#!/usr/bin/env -S tillandsias-plan script run
-- @env
-- @trace order:2722-eyvg, order:2656-qc8s, order:2875-3w9v, order:2917-tgbj, order:2944-w9ms, spec:inference-policy-router
--
-- check-lane-param-sets.lua — do the inference lane and the role map agree on
-- what each resident model runs with? (lane A, exit criterion A3, of openspec
-- change router-adaptive-runtime-and-ab-testing)
--
-- images/inference/lemonade-lane.sh carries the CUDA resident list
-- (TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT: model|ctx_size|llamacpp_args);
-- images/default/local-models-roles.json carries profiles.linux-cuda.param_sets,
-- keyed by id. The router names that id in every router.decision span, so a
-- lane arg that changes without the role map would be attributed to the wrong
-- param_set. This check fails when:
--   - a param_set's key is not the id of its own fields (a stale key);
--   - a resident line's args map to fields that are no param_set's fields;
--   - a resident arg is not in FLAGS below (a new arg must be named first);
--   - a preloaded model has no param_set, or a param_set has no resident line;
--   - (2875-3w9v) a chat model's lane ctx_size is not its own param_set's
--     ctx_size (per-model ctx: linux-cuda runs Qwen4 at 131072 and Qwen3-4B at
--     32768); the MAIN chat model (the first CODE model the profile preloads)
--     is not at the profile's chat_ctx_size; or any chat model is above it
--     (chat_ctx_size is the ceiling a model without its own ctx loads at);
--   - (2944-w9ms) a param_set's ngl is not a whole number, or its
--     mmproj_offload is not 0 or 1 (0 = --no-mmproj-offload; 1 = the flag
--     omitted, llama.cpp's default, so a lane line without the flag agrees
--     with a param_set that says 1);
--   - (2656-qc8s) the placement block's N row (Intel NPU, OpenVINO) names a
--     param_set, or a param_set's backend is not llama.cpp: the lane's
--     resident args are llama.cpp args, and an N placement is not one of them.
-- It reads no environment: the file pair is the whole input.
--
-- canonical form and id (shared with crates/tillandsias-metrics/src/param_set.rs
-- and the router; vectors in scripts/lua/testdata/param-set/vectors.json): one
-- key=value line per field, keys in ascending byte order, joined by LF, no
-- trailing LF, integers in decimal; id = first 12 hex of sha256 over it.
--
-- Negative controls run first, on in-memory copies of the real pair: each
-- mutation must be caught, or the check proves nothing and says so.
--
-- Usage: tillandsias-plan script run scripts/lua/check-lane-param-sets.lua
-- Verdict: ok:lane-param-sets:<n> resident | violation:lane-param-sets:<n>-problems

local NAME = "lane-param-sets"
local LANE = "images/inference/lemonade-lane.sh"
local ROLES = "images/default/local-models-roles.json"
local VECTORS = "scripts/lua/testdata/param-set/vectors.json"
local PROFILE = "linux-cuda"
-- 2940-tey7: each CUDA profile and the lane list it loads. linux-cuda-small is
-- the 8 GB tier (a card below 16 GiB, or unknown; host_profile.rs).
local PAIRS = {
    { PROFILE, "TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT" },
    { "linux-cuda-small", "TILLANDSIAS_LEMONADE_CUDA_SMALL_RESIDENT_DEFAULT" },
}
local BACKEND = "llamacpp:cuda"

-- llamacpp arg -> param_set field; true = takes a value, false = a switch (1);
-- a number = a switch that sets the field to that value.
local FLAGS = {
    ["-b"] = { "b", true }, ["--batch-size"] = { "b", true },
    ["-ub"] = { "ub", true }, ["--ubatch-size"] = { "ub", true },
    ["-fa"] = { "fa", true }, ["--flash-attn"] = { "fa", true },
    ["-ctk"] = { "ctk", true }, ["--cache-type-k"] = { "ctk", true },
    ["-ctv"] = { "ctv", true }, ["--cache-type-v"] = { "ctv", true },
    ["-np"] = { "np", true }, ["--parallel"] = { "np", true },
    ["-kvu"] = { "kv_unified", false }, ["--kv-unified"] = { "kv_unified", false },
    ["--n-cpu-moe"] = { "n_cpu_moe", true }, ["-ncmoe"] = { "n_cpu_moe", true },
    ["--spec-type"] = { "spec_type", true },
    -- 2917-tgbj: each verified present at llama.cpp b12973 (the build lemond
    -- 2026.50.5 bundles), common/arg.cpp line; a flag not in this table is
    -- refused, so an absent flag can never reach the lane.
    ["--kv-unified-per-slot"] = { "kv_unified_per_slot", true },          -- arg.cpp:1641
    ["-ctxcp"] = { "ctx_checkpoints", true }, ["--ctx-checkpoints"] = { "ctx_checkpoints", true }, -- arg.cpp:1689
    ["-cram"] = { "cache_ram", true }, ["--cache-ram"] = { "cache_ram", true }, -- arg.cpp:1707
    ["--chat-template-kwargs"] = { "chat_template_kwargs", true },        -- arg.cpp:3603
    ["--reasoning-budget"] = { "reasoning_budget", true },                -- arg.cpp:3803
    ["--reasoning-budget-message"] = { "reasoning_budget_message", true }, -- arg.cpp:3811
    -- 2944-w9ms: explicit GPU layers (an automatic fit silently moved layers
    -- to RAM, 2.5-3x slower on lenovinha) and the projector placement.
    ["-ngl"] = { "ngl", true }, ["--gpu-layers"] = { "ngl", true }, ["--n-gpu-layers"] = { "ngl", true }, -- arg.cpp:2797
    ["--no-mmproj-offload"] = { "mmproj_offload", 0 },                     -- arg.cpp:2589
}

-- 2944-w9ms: per-key value rules beyond the canonical form.
local function key_rule(k, v)
    if k == "ngl" and (type(v) ~= "number" or v < 0 or v ~= math.floor(v)) then
        return "ngl must be a whole number of layers, got " .. tostring(v)
    end
    if k == "mmproj_offload" and v ~= 0 and v ~= 1 then
        return "mmproj_offload must be 0 (--no-mmproj-offload) or 1 (omitted), got " .. tostring(v)
    end
end

-- The fields a lane line must hash to: mmproj_offload 1 is llama.cpp's default
-- and the lane writes nothing for it.
local function as_lane(fields)
    if fields.mmproj_offload ~= 1 then return fields end
    local f = {}
    for k, v in pairs(fields) do if k ~= "mmproj_offload" then f[k] = v end end
    return f
end

local function read(path)
    local ok, s = pcall(fs.read, path)
    if not ok or not s or s == "" then verdict.could_not_run(NAME, path .. " unreadable") end
    return s
end

-- A JSON number that is a whole number, written in decimal; else the string.
local function val(v)
    if type(v) == "number" then
        if v >= 0 and v == math.floor(v) then return string.format("%d", v) end
        return nil
    end
    if type(v) == "string" and v ~= "" and not v:find("[=\r\n]") then return v end
    return nil
end

local function canonical(fields)
    local keys = {}
    for k in pairs(fields) do
        if k:sub(1, 1) ~= "_" then keys[#keys + 1] = k end
    end
    table.sort(keys)
    local lines = {}
    for _, k in ipairs(keys) do
        if not k:match("^[a-z0-9_]+$") then return nil, "bad key " .. k end
        local s = val(fields[k])
        if not s then return nil, "bad value for " .. k end
        lines[#lines + 1] = k .. "=" .. s
    end
    if #lines == 0 then return nil, "empty" end
    return table.concat(lines, "\n")
end

local function id_of(fields)
    local c, why = canonical(fields)
    if not c then return nil, why end
    return hash.sha256(c):sub(1, 12), c
end

-- The resident lines of the lane's default list.
local function lane_lines(lane_text, var)
    -- 2917-tgbj: a quoted heredoc (the args carry ' and " for lemond's parser).
    local body = lane_text:match("\n" .. (var or "TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT") .. "=%$%(cat <<'RESIDENT'\n(.-)\nRESIDENT\n")
    if not body then return nil end
    local out = {}
    for line in body:gmatch("[^\n]+") do
        local model, ctx, args = line:match("^([^|]+)|([^|]+)|(.*)$")
        out[#out + 1] = { raw = line, model = model, ctx = ctx, args = args }
    end
    return out
end

-- Fields a resident line declares, or nil + why.
local function lane_fields(l)
    if not l.model then return nil, "line is not model|ctx_size|args: " .. l.raw end
    local f = { model = l.model, backend = BACKEND, ctx_size = tonumber(l.ctx) or l.ctx }
    -- Tokenised as lemond's parse_custom_args does (include/lemon/utils/
    -- custom_args.h:12): space-separated, ' or " groups, quotes dropped.
    local toks, cur, q, any = {}, "", nil, false
    for ch in l.args:gmatch(".") do
        if not q and (ch == "'" or ch == '"') then q = ch; any = true
        elseif q and ch == q then q = nil
        elseif not q and ch == " " then if any or cur ~= "" then toks[#toks + 1] = cur end; cur = ""; any = false
        else cur = cur .. ch; any = true end
    end
    if q then return nil, "unbalanced quote on " .. l.model end
    if any or cur ~= "" then toks[#toks + 1] = cur end
    local i = 1
    while i <= #toks do
        local spec = FLAGS[toks[i]]
        if not spec then return nil, "unknown llamacpp arg " .. toks[i] .. " on " .. l.model end
        if type(spec[2]) == "number" then
            f[spec[1]] = spec[2]
            i = i + 1
        elseif spec[2] then
            local v = toks[i + 1]
            if not v then return nil, toks[i] .. " has no value on " .. l.model end
            f[spec[1]] = tonumber(v) or v
            i = i + 2
        else
            f[spec[1]] = 1
            i = i + 1
        end
    end
    return f
end

local function chat_models(profile)
    local chat = {}
    for role, ids in pairs(profile.roles or {}) do
        if role ~= "EMBED" then for _, m in ipairs(ids) do chat[m] = true end end
    end
    return chat
end

-- Every disagreement between one lane text and one decoded role map.
local function check(lane_text, roles, pname, var)
    pname = pname or PROFILE
    var = var or "TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT"
    local problems = {}
    local function bad(s) problems[#problems + 1] = pname .. ": " .. s end
    local profile = roles.profiles and roles.profiles[pname]
    if not profile then bad("role map has no " .. pname .. " profile"); return problems, 0 end
    local sets = profile.param_sets or {}
    local by_model = {}
    for key, fields in pairs(sets) do
        local id, why = id_of(fields)
        if not id then bad("param_set " .. key .. ": " .. why)
        elseif id ~= key then bad("param_set " .. key .. " is keyed stale: its fields hash to " .. id) end
        for k, v in pairs(fields) do
            local why2 = key_rule(k, v)
            if why2 then bad("param_set " .. key .. ": " .. why2) end
        end
        if fields.model and fields._treatment ~= true then by_model[fields.model] = id_of(as_lane(fields)) or id end
    end
    -- 2737-a5zp: a `_treatment: true` entry is an alternative warmth may load
    -- under a promoted tuning. Its key is verified like any other; it needs no
    -- resident line, but its model must have a default param_set.
    for key, fields in pairs(sets) do
        if fields._treatment == true and not by_model[fields.model or ""] then
            bad("treatment param_set " .. key .. " names " .. tostring(fields.model) .. ", which has no default param_set")
        end
    end
    local lines = lane_lines(lane_text, var)
    if not lines then bad(LANE .. " has no " .. var .. "=$(cat <<'RESIDENT' ... RESIDENT)"); return problems, 0 end
    local resident = {}
    local chat = chat_models(profile)
    local ctx_of = {}
    for _, fields in pairs(sets) do
        if fields.model and fields._treatment ~= true then ctx_of[fields.model] = fields.ctx_size end
    end
    -- The main chat model: the first CODE model the profile preloads.
    local main
    local pre = {}
    for _, m in ipairs(profile.preload or {}) do pre[m] = true end
    for _, m in ipairs((profile.roles or {}).CODE or {}) do
        if pre[m] then main = m; break end
    end
    if not main then bad("no preloaded CODE model: the main chat model is unknown") end
    for _, l in ipairs(lines) do
        local f, why = lane_fields(l)
        if not f then bad(why) else
            resident[f.model] = true
            local id = id_of(f)
            local want = by_model[f.model]
            if not want then bad(f.model .. " is resident in the lane but has no param_set")
            elseif id ~= want then
                bad(f.model .. ": lane args hash to " .. tostring(id) .. ", role map param_set is " .. want)
            end
            local own = ctx_of[f.model]
            if own and tonumber(own) ~= tonumber(f.ctx_size) then
                bad(f.model .. ": lane ctx_size " .. tostring(f.ctx_size) .. " is not its param_set ctx_size " .. tostring(own))
            end
            if chat[f.model] then
                local cap = tonumber(profile.chat_ctx_size)
                if f.model == main and cap ~= tonumber(f.ctx_size) then
                    bad(f.model .. " (main chat model): lane ctx_size " .. tostring(f.ctx_size) .. " is not chat_ctx_size " .. tostring(profile.chat_ctx_size))
                elseif not cap or (tonumber(f.ctx_size) or 0) > cap then
                    bad(f.model .. ": lane ctx_size " .. tostring(f.ctx_size) .. " is above chat_ctx_size " .. tostring(profile.chat_ctx_size))
                end
            end
        end
    end
    -- 2940-tey7: a small card holds one chat LLM; a second one spills to RAM.
    local cap_chat = tonumber(profile.max_chat_resident)
    if cap_chat then
        local nchat = 0
        local embed = {}
        for _, m in ipairs((profile.roles or {}).EMBED or {}) do embed[m] = true end
        for _, l in ipairs(lines) do
            if l.model and not embed[l.model] then nchat = nchat + 1 end
        end
        if nchat > cap_chat then bad(nchat .. " chat models resident, max_chat_resident is " .. cap_chat) end
    end
    for _, m in ipairs(profile.preload or {}) do
        if not by_model[m] then bad("preloaded " .. m .. " has no param_set") end
        if not resident[m] then bad("preloaded " .. m .. " has no resident line in the lane") end
    end
    for m in pairs(by_model) do
        if not resident[m] then bad("param_set for " .. m .. " has no resident line in the lane") end
    end
    -- 2656-qc8s: the N row is OpenVINO's; it never borrows a llama.cpp param_set.
    local n = ((roles.placement or {}).rows or {}).N
    if n and n.param_set ~= nil then bad("placement row N names a param_set; OpenVINO runs no llama.cpp args") end
    for key, fields in pairs(sets) do
        if tostring(fields.backend or ""):sub(1, 9) ~= "llamacpp:" then
            bad("param_set " .. key .. " backend " .. tostring(fields.backend) .. " is not llama.cpp")
        end
    end
    return problems, #lines
end

local lane_text = read(LANE)
local roles_text = read(ROLES)
local function roles() return json.parse(roles_text) end

-- Shared vectors first: this file's canonical form is the router's and Rust's.
local vec = json.parse(read(VECTORS))
local nvec = 0
for _, c in ipairs(vec.vectors or {}) do
    local id, can = id_of(c.fields)
    if can ~= c.canonical or id ~= c.id then
        verdict.emit("violation:" .. NAME .. ":vector-" .. tostring(c.id) .. "-differs (got " .. tostring(id) .. ")", 1)
    end
    nvec = nvec + 1
end
if nvec < 2 then verdict.could_not_run(NAME, VECTORS .. " holds fewer than two vectors") end

-- Negative controls: each mutation of the real pair must be caught.
-- A lane mutation edits only the resident list, never the comments above it.
local function in_body(l, pat, rep, var)
    local pre, body, post = l:match("^(.-\n" .. (var or "TILLANDSIAS_LEMONADE_CUDA_RESIDENT_DEFAULT") .. "=%$%(cat <<'RESIDENT'\n)(.-)(\nRESIDENT\n.*)$")
    if not body then return l end
    return pre .. (body:gsub(pat, rep, 1)) .. post
end
-- Re-key one model's default param_set after a field change, so only the
-- lane/role-map agreement (not a stale key) can catch it.
local function rekey(r, model, field, v)
    local sets = r.profiles[PROFILE].param_sets
    for k, f in pairs(sets) do
        if f.model == model and f._treatment ~= true then
            sets[k] = nil
            f[field] = v
            sets[id_of(f)] = f
            return
        end
    end
end
local controls = {
    { "lane --parallel 4 -> 1 on the 4B", function(l, r)
        return in_body(l, "(Qwen3%-4B%-Instruct%-2507%-GGUF|[^\n]-)%-%-parallel 4", "%1--parallel 1"), r end },
    { "lane --n-cpu-moe 36 -> 99", function(l, r) return in_body(l, "%-%-n%-cpu%-moe 36", "--n-cpu-moe 99"), r end },
    { "lane gains an unknown arg", function(l, r) return in_body(l, "(Embedding%-4B%-GGUF|[^\n]-%-%-kv%-unified)", "%1 --mlock"), r end },
    { "lane gains a flag absent at b12973: --kv-unified-per-seq (2917-tgbj)", function(l, r)
        return in_body(l, "%-%-kv%-unified%-per%-slot 131072", "--kv-unified-per-seq 131072"), r end },
    { "lane reasoning budget 4096 -> 2048, role map unchanged (2917-tgbj)", function(l, r)
        return in_body(l, "%-%-reasoning%-budget 4096", "--reasoning-budget 2048"), r end },
    { "lane loses the budget message's closing quote (2917-tgbj)", function(l, r)
        return in_body(l, 'so far%."', "so far."), r end },
    { "role map drops ngl on Qwen4, re-keyed, lane keeps -ngl 99 (2944-w9ms)", function(l, r)
        rekey(r, "Qwen4-35B-A3B-GGUF", "ngl", nil); return l, r end },
    { "lane gains --no-mmproj-offload on the 4B, role map unchanged (2944-w9ms)", function(l, r)
        return in_body(l, "(Qwen3%-4B%-Instruct%-2507%-GGUF|[^\n]-%-%-kv%-unified)", "%1 --no-mmproj-offload"), r end },
    { "role map mmproj_offload 2 on the embedder, re-keyed (2944-w9ms)", function(l, r)
        rekey(r, "Qwen3-Embedding-4B-GGUF", "mmproj_offload", 2); return l, r end },
    { "role map ngl \"all\" on the 4B, re-keyed (2944-w9ms)", function(l, r)
        rekey(r, "Qwen3-4B-Instruct-2507-GGUF", "ngl", "all"); return l, r end },
    { "a stale role-map key", function(l, r)
        local p = r.profiles[PROFILE]
        for _, f in pairs(p.param_sets) do f.np = 2; break end
        return l, r end },
    { "a preloaded model without a param_set", function(l, r)
        local p = r.profiles[PROFILE]
        for k, f in pairs(p.param_sets) do if f.model == "Qwen4-35B-A3B-GGUF" then p.param_sets[k] = nil end end
        return l, r end },
    { "chat_ctx_size disagrees with the lane", function(l, r)
        r.profiles[PROFILE].chat_ctx_size = 32768; return l, r end },
    { "lane 4B ctx 32768 -> 65536 (2875-3w9v)", function(l, r)
        return in_body(l, "Qwen3%-4B%-Instruct%-2507%-GGUF|32768|", "Qwen3-4B-Instruct-2507-GGUF|65536|"), r end },
    { "lane Qwen4 ctx 262144 -> 131072 (2917-tgbj)", function(l, r)
        return in_body(l, "Qwen4%-35B%-A3B%-GGUF|262144|", "Qwen4-35B-A3B-GGUF|131072|"), r end },
    { "role map 4B ctx back to 65536, re-keyed, lane unchanged (2875-3w9v)", function(l, r)
        rekey(r, "Qwen3-4B-Instruct-2507-GGUF", "ctx_size", 65536); return l, r end },
    { "main model at 131072 in lane and role map, chat_ctx_size 262144 (2917-tgbj)", function(l, r)
        rekey(r, "Qwen4-35B-A3B-GGUF", "ctx_size", 131072)
        return in_body(l, "Qwen4%-35B%-A3B%-GGUF|262144|", "Qwen4-35B-A3B-GGUF|131072|"), r end },
    { "4B above chat_ctx_size in lane and role map (2875-3w9v)", function(l, r)
        rekey(r, "Qwen3-4B-Instruct-2507-GGUF", "ctx_size", 524288)
        return in_body(l, "Qwen3%-4B%-Instruct%-2507%-GGUF|32768|", "Qwen3-4B-Instruct-2507-GGUF|524288|"), r end },
    { "a treatment keyed by a stale id (2737-a5zp)", function(l, r)
        r.profiles[PROFILE].param_sets["000000000000"] =
            { _treatment = true, model = "Qwen3-4B-Instruct-2507-GGUF", backend = BACKEND, ctx_size = 65536, np = 2 }
        return l, r end },
    { "a treatment for a model with no default (2737-a5zp)", function(l, r)
        local f = { _treatment = true, model = "No-Such-Model", backend = BACKEND, ctx_size = 4096, np = 2 }
        r.profiles[PROFILE].param_sets[id_of(f)] = f
        return l, r end },
    { "the N placement row names a param_set (2656-qc8s)", function(l, r)
        r.placement = r.placement or { rows = {} }
        r.placement.rows.N = r.placement.rows.N or {}
        r.placement.rows.N.param_set = "d99e4fff21b3"
        return l, r end },
    { "an openvino param_set in the cuda profile (2656-qc8s)", function(l, r)
        local f = { _treatment = true, model = "Qwen3-4B-Instruct-2507-GGUF", backend = "openvino:npu", ctx_size = 65536 }
        r.profiles[PROFILE].param_sets[id_of(f)] = f
        return l, r end },
}
-- 2940-tey7: the small tier is checked too. Its main model loses -ngl 99, or
-- a second chat LLM joins its one-model resident list: each must be caught.
local SMALL_VAR = PAIRS[2][2]
local small_controls = {
    { "lane small main model loses ngl", function(l, r)
        return in_body(l, "(Qwen3%.5%-4B%-MTP%-GGUF|[^\n]-) %-ngl 99", "%1", SMALL_VAR), r end },
    { "lane small second chat model", function(l, r)
        return in_body(l, "\n", "\nQwen3-14B-GGUF|32768|-b 2048 -ub 2048 --parallel 1\n", SMALL_VAR), r end },
}
local ncontrol = 0
for _, c in ipairs(small_controls) do
    local l, r = c[2](lane_text, roles())
    if l == lane_text then verdict.could_not_run(NAME, "negative control did not apply: " .. c[1]) end
    if #check(l, r, PAIRS[2][1], SMALL_VAR) == 0 then
        verdict.emit("violation:" .. NAME .. ":negative-control-passed:" .. c[1]:gsub("%s", "-"), 1)
    end
    ncontrol = ncontrol + 1
end
for _, c in ipairs(controls) do
    local l, r = c[2](lane_text, roles())
    if c[1]:sub(1, 4) == "lane" and l == lane_text then
        verdict.could_not_run(NAME, "negative control did not apply: " .. c[1])
    end
    local probs = check(l, r)
    if #probs == 0 then
        verdict.emit("violation:" .. NAME .. ":negative-control-passed:" .. c[1]:gsub("%s", "-"), 1)
    end
    ncontrol = ncontrol + 1
end

-- Positive control (2737-a5zp): a correctly keyed treatment for a resident
-- model adds no problem, so the treatment rule does not refuse everything.
do
    local r = roles()
    local f = { _treatment = true, model = "Qwen3-4B-Instruct-2507-GGUF", backend = BACKEND, ctx_size = 65536, np = 2 }
    r.profiles[PROFILE].param_sets[id_of(f)] = f
    local probs = check(lane_text, r)
    if #probs > 0 then
        verdict.emit("violation:" .. NAME .. ":positive-control-refused:valid-treatment:" .. probs[1]:gsub("%s", "-"), 1)
    end
end

-- Positive controls (2944-w9ms): mmproj_offload 0 with --no-mmproj-offload in
-- the lane, and mmproj_offload 1 with no flag in the lane, both agree.
do
    local r = roles()
    rekey(r, "Qwen3-4B-Instruct-2507-GGUF", "mmproj_offload", 0)
    local l = in_body(lane_text, "(Qwen3%-4B%-Instruct%-2507%-GGUF|[^\n]-%-%-kv%-unified)", "%1 --no-mmproj-offload")
    local probs = check(l, r)
    if l == lane_text or #probs > 0 then
        verdict.emit("violation:" .. NAME .. ":positive-control-refused:mmproj-offload-0:" .. tostring(probs[1]):gsub("%s", "-"), 1)
    end
    r = roles()
    rekey(r, "Qwen3-Embedding-4B-GGUF", "mmproj_offload", 1)
    probs = check(lane_text, r)
    if #probs > 0 then
        verdict.emit("violation:" .. NAME .. ":positive-control-refused:mmproj-offload-1:" .. probs[1]:gsub("%s", "-"), 1)
    end
end

local problems, n = {}, 0
for _, pair in ipairs(PAIRS) do
    local p, k = check(lane_text, roles(), pair[1], pair[2])
    for _, x in ipairs(p) do problems[#problems + 1] = x end
    n = n + k
end
if #problems > 0 then
    for _, p in ipairs(problems) do out.line("FAIL: " .. p) end
    out.line("why: the router names a param_set id in every router.decision span; a lane arg that disagrees with the role map is attributed to the wrong parameters")
    out.line("remedy: change " .. LANE .. " and " .. ROLES .. " profiles." .. PROFILE .. ".param_sets (and linux-cuda-small with its SMALL list) together, and key each param_set by the id this check prints")
    verdict.emit("violation:" .. NAME .. ":" .. #problems .. "-problems", 1)
end
out.line("ok: " .. nvec .. " shared vectors, " .. ncontrol .. " negative controls caught")
verdict.emit("ok:" .. NAME .. ":" .. n .. " resident", 0)
