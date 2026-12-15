#!/usr/bin/env -S tillandsias-plan script run
-- centicolon-grade-observed.lua — the Observing half of the CentiColon grader (order 1395-88tp).
-- @trace order:1395-88tp, order:1469-vhuk, order:2860-994d
--
-- OBSERVING, never cached: its verdict depends on a run log, not on repo bytes
-- alone. It reads two files the caller places inside the repository root:
--
--   tillandsias-plan predicate scripts/lua/centicolon-grade-observed.lua --class observing \
--       --arg '<static.json>|<results.jsonl>'
--
-- <static.json> is centicolon-grade-static.lua's JSON; <results.jsonl> is the
-- per-test litmus results stream (run-litmus-test.sh -> cycle-metrics.sh
-- metrics-emit timing-batch (2804-rvnj): {"step":"litmus:<name>","status":"pass|fail|skip",
-- "digest":"<sha256 of the litmus file>","regime":…,"spec":…,"spec_digest":…,
-- "host":…,"ts":…}).
--
-- positively_tested (design §4.2 fact 4): a CANDIDATE step (enforced, reachable,
-- tiered — decided by the static half) whose litmus file has a results record
-- with the SAME digest, and the LATEST such record is `pass`. A record for other
-- bytes counts for nothing; a later `fail` for the same bytes un-earns it; a
-- `skip` earns nothing. Everything below the rung keeps its reason, so R is
-- printed with its residue, never as a bare number.
--
-- STEP, not file (2860-994d): the record's status is the FILE's verdict, and a
-- file passes with a skipped step beside a passing one, or records `advisory`
-- for a step that only noted. A candidate is credited only when its own step is
-- in the record's `passed_steps`; a step outside it is `step-not-asserted`, and
-- a record with no `passed_steps` (an older producer) is `unmeasured-steps` —
-- never credit, because it cannot say which steps held.

-- Every LIST field is built with json.array() so an empty list encodes as []
-- and never as {} (1398-3qiz). The fallback keeps an older binary working.
local A = json.array or function(t) return t or {} end

local function split(s, sep)
    local out = {}
    for item in (s or ""):gmatch("[^" .. sep .. "]+") do out[#out + 1] = item end
    return out
end

local function norm_name(n)
    if n:sub(1, 7) == "litmus:" then return n end
    return "litmus:" .. n
end

-- One regime's latest record for a candidate, judged against the obligation
-- (1469-vhuk). Mandatory provenance is the subject the run names: its spec and
-- that spec's digest. Missing either is unmeasured, never credit; another
-- spec is the wrong subject; the obligation's own spec at other bytes is
-- spec-changed (a green record for an older spec.md earns nothing).
local function judge(rec, o, c)
    if type(rec.spec) ~= "string" or rec.spec == "" or type(rec.spec_digest) ~= "string" or rec.spec_digest == "" then
        return "unmeasured-provenance"
    end
    if rec.spec ~= o.spec then return "wrong-subject" end
    if rec.spec_digest ~= o.spec_digest then return "spec-changed" end
    if rec.status == "fail" then return "failed" end
    if rec.status ~= "pass" and rec.status ~= "advisory" then return "skipped" end
    if type(rec.passed_steps) ~= "table" then return "unmeasured-steps" end
    for _, n in ipairs(rec.passed_steps) do
        if n == c.step_name then return "green" end
    end
    return "step-not-asserted"
end
-- Across regimes and candidates the worst reason stands: a candidate is green
-- only when EVERY regime that ran it is green, and a fail anywhere is named.
local RANK = { unrun = 0, green = 1, skipped = 2, ["step-not-asserted"] = 2, ["unmeasured-steps"] = 2,
         ["spec-changed"] = 3, ["unmeasured-provenance"] = 4, ["wrong-subject"] = 5, failed = 6 }

local function observe(arg)
    local parts = split(arg, "|")
    local st = json.parse(fs.read(parts[1]))
    -- latest[name][digest][regime] = {ts, status, host, seq, ...}: each regime
    -- keeps its own outcome (1469-vhuk REGIME), so a later pass on one
    -- platform never masks a fail on another.
    local latest, records = {}, 0
    local okr, text = pcall(fs.read, parts[2] or "")
    if okr then
        local seq = 0
        for line in (text .. "\n"):gmatch("([^\n]*)\n") do
            if line:match("^%s*{") then
                local okd, r = pcall(json.parse, line)
                if okd and type(r) == "table" and type(r.step) == "string"
                    and r.step:sub(1, 7) == "litmus:" and type(r.digest) == "string" then
                    seq = seq + 1; records = records + 1
                    local by = latest[r.step] or {}
                    local rg = type(r.regime) == "string" and r.regime or "unknown"
                    local per = by[r.digest] or { order = {} }
                    local prev = per[rg]
                    local ts = tostring(r.ts or "")
                    if not prev then per.order[#per.order + 1] = rg end
                    if not prev or ts > prev.ts or (ts == prev.ts and seq > prev.seq) then
                        per[rg] = { ts = ts, status = r.status, host = r.host, seq = seq,
                                    regime = rg, spec = r.spec, spec_digest = r.spec_digest,
                                    passed_steps = r.passed_steps }
                    end
                    by[r.digest] = per
                    latest[r.step] = by
                end
            end
        end
    end

    local hist = { declared = 0, traced = 0, positively_tested = 0 }
    local reasons, obs = {}, A()
    for _, o in ipairs(st.obligations or {}) do
        local state, reason, by_host, regime = o.state, o.reason, nil, nil
        if #(o.candidates or {}) > 0 then
            reason = "unrun"
            for _, c in ipairs(o.candidates) do
                local per = (latest[norm_name(c.litmus)] or {})[c.digest]
                local verdict, at = nil, nil
                for _, rg in ipairs(per and per.order or {}) do
                    local v = judge(per[rg], o, c)
                    if not verdict or RANK[v] > RANK[verdict] then verdict, at = v, per[rg] end
                end
                if verdict == "green" then
                    state = "positively_tested"; reason = "green"; by_host = at.host
                    regime = at.regime
                    break
                elseif verdict and RANK[verdict] > RANK[reason] then
                    reason = verdict; regime = at.regime
                end
            end
        end
        hist[state] = hist[state] + 1
        if state ~= "positively_tested" then reasons[reason] = (reasons[reason] or 0) + 1 end
        obs[#obs + 1] = { id = o.id, req_id = o.req_id, spec = o.spec, state = state,
                          reason = reason, host = by_host, regime = regime }
    end
    local snapshot = A()
    for _, o in ipairs(obs) do
        snapshot[#snapshot + 1] = table.concat({ o.id, o.state, tostring(o.spec), tostring(o.req_id) }, " ")
    end
    local denominator = #obs
    -- UNMEASURED (1670-gcwu): over a non-empty litmus corpus with zero resolved
    -- requirement keys nothing CAN be traced, so R = denominator is the absence
    -- of a measurement, not a measurement. Said in the JSON and in the verdict,
    -- so no consumer presents it as a grade.
    local measured = not ((st.litmus_files or 0) > 0 and (st.resolved_keys or 0) == 0)
    return {
        schema = "centicolon-grade-observed/1",
        measured = measured,
        unmeasured_reason = (not measured) and "zero-resolved-requirement-keys" or nil,
        records = records,
        denominator = denominator,
        satisfied = hist.positively_tested,
        R = denominator - hist.positively_tested,
        histogram = hist,
        residue_reasons = reasons,
        obligations = obs,
        snapshot = snapshot,
        static_refused = st.refused or A(),
    }
end

_G["centicolon-grade-observed"] = function(arg)
    local out = observe(arg)
    expert.log_info("centicolon-grade-observed:" .. json.encode(out))
    expert.log_info(string.format(
        "%s:centicolon-grade-observed:R=%d satisfied=%d denominator=%d declared=%d traced=%d positively_tested=%d records=%d%s",
        out.measured and "ok" or "unmeasured",
        out.R, out.satisfied, out.denominator, out.histogram.declared, out.histogram.traced,
        out.histogram.positively_tested, out.records,
        out.measured and "" or (" reason=" .. out.unmeasured_reason)))
    return true
end
