#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:811-28eh, order:1077-vzwq, order:1063-nraf, spec:ci-release
--
-- test-spec-index-endpoint-classification.lua — fixture for the embed-endpoint failure
-- CLASSIFICATION in scripts/spec-index-ensure.sh. Ported from
-- scripts/test-spec-index-endpoint-classification.sh; same arms, same verdict token.
--
-- WHY IT EXISTS (811-28eh). The producer once reported embed-endpoint-refused for every
-- failure, including nothing listening at all. "Refused" asserts a server answered and
-- declined. The classification now comes from curl's exit code and the HTTP status; this
-- fixture proves it in both directions WITHOUT a real embedding service.
--
--   case 1  a CLOSED port reads as embed-endpoint-absent, and stderr says NOTHING IS LISTENING
--   case 2  NEGATIVE CONTROL: a server answering 400 reads as embed-endpoint-refused
--           (needs nmap-ncat's --sh-exec and timeout(1); BSD nc and netcat-openbsd skip by name)
--   case 3  every classifier arm exists in the CODE (comments stripped) and keys on _curl_rc
--   case 4  the completed-batch counter makes died-mid-request a distinct verdict
--
-- Arms are COUNTED AS THEY RUN and skips are named (1077-vzwq). A free port is one where
-- curl exits exactly 7 (connection refused), never "curl failed" (rc 52/56 mean something
-- answered). Ports start at 19917, below every host's ephemeral range.
--
-- ISOLATION (1063-nraf, 1077-vzwq): the producer runs with FORGE_SPEC_INDEX_ROOT empty,
-- TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1, and its CHECKOUT and TMPDIR inside kit scratch, so
-- no rung of its root ladder reaches the real index.
--
-- Usage: tillandsias-plan script run scripts/lua/test-spec-index-endpoint-classification.lua
-- Verdict: ok:spec-index-endpoint-classification-fixture:<n-ran>
--        | violation:spec-index-endpoint-classification-fixture:<case>

local fixture = require "common.fixture"
local NAME = "spec-index-endpoint-classification-fixture"
local T = fixture.new(NAME)
local ROOT = fixture.repo_root()
local SCRIPT_REL = "scripts/spec-index-ensure.sh"
local BASH = fixture.which("bash")
local CURL = fixture.which("curl")

local function fail(msg)
    out.line("FAIL: " .. msg)
    T:cleanup()
    verdict.emit("violation:" .. NAME .. ":" .. (msg:match("^(case %d)") or "setup"):gsub(" ", "-"), 1)
end
if not fs.exists(SCRIPT_REL) then fail("not found: " .. SCRIPT_REL) end

local TOTAL, ran, skipped = 4, 0, {}
local function ran_arm(s) ran = ran + 1; out.line("ok: " .. s) end
local function skip_arm(id, why) skipped[#skipped + 1] = id; out.line("skip:spec-index-endpoint-classification:" .. id .. ": " .. why) end

if not CURL or CURL == "" then
    skip_arm("no-curl", "the fixture's own port probe needs curl")
    out.line("PASS: spec-index endpoint classification fixture 0/" .. TOTAL .. " ran (no curl on this host)")
    verdict.emit("ok:" .. NAME .. ":0", 0)
end

local function curl_rc(port)
    return T:run{ CURL, "-s", "--max-time", "1", "-o", "/dev/null", "http://127.0.0.1:" .. port, timeout_ms = 10000 }.code
end
local function free_port(base)
    for p = base, base + 49 do
        if curl_rc(p) == 7 then return p end
    end
end

local W = T:scratch("work")
fs.mkdir(W.rel .. "/stage")
local function run_against(endpoint)
    local r = T:run{ BASH, ROOT .. "/" .. SCRIPT_REL, cwd = ROOT, timeout_ms = 120000,
        env = { FORGE_SPEC_INDEX_ROOT = "", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
            TILLANDSIAS_SPEC_INDEX_TMPDIR = W.abs .. "/stage", TILLANDSIAS_SPEC_INDEX_CHECKOUT = W.abs,
            TILLANDSIAS_EMBED_ENDPOINT = endpoint } }
    local first = ""
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l:find("^blocked:spec%-index:") or l:find("^skip:spec%-index:") then first = l; break end
    end
    return first, r.stderr or ""
end
local function is_skip(s) return s:find("^skip:spec%-index:") ~= nil end

local CLOSED = free_port(19917)
if not CLOSED then fail("no free port in 19917-19966 to use as the closed-port arm") end

-- case 1
local o, err = run_against("http://127.0.0.1:" .. CLOSED .. "/v1")
if is_skip(o) then
    skip_arm("absent-not-refused", "producer declined a precondition: " .. o)
else
    if o == "blocked:spec-index:embed-endpoint-refused" then
        fail("case 1: a closed port must NOT read as 'refused' — that names the wrong subject (811-28eh), got '" .. o .. "'")
    elseif o ~= "blocked:spec-index:embed-endpoint-absent" then
        fail("case 1: expected embed-endpoint-absent, got '" .. o .. "'")
    end
    if not err:find("NOTHING IS LISTENING", 1, true) then
        fail("case 1: the absent verdict must say so in words, stderr was: " .. err:sub(1, 300))
    end
    ran_arm("case 1 — a closed port reads as ABSENT, and says nothing is listening")
end

-- case 2 (NEGATIVE CONTROL)
local prereq = ""
local NC, TIMEOUT = fixture.which("nc"), fixture.which("timeout")
if not NC or NC == "" then prereq = "no nc on PATH"
else
    local h = T:run{ NC, "-h", timeout_ms = 10000 }
    if not ((h.stdout or "") .. (h.stderr or "")):find("--sh-exec", 1, true) then prereq = "nc lacks --sh-exec (needs nmap-ncat)" end
end
if prereq == "" and (not TIMEOUT or TIMEOUT == "") then prereq = "no timeout(1)" end
if prereq ~= "" then
    skip_arm("refused-negative-control", prereq .. "; classification of >=400 unverified here")
else
    local PORT = free_port(CLOSED + 1)
    if not PORT then fail("no free port for the case 2 listener") end
    -- PERSISTENT canned 400 (-k): a one-shot listener is consumed by the readiness probe.
    local srv = proc.spawn{ argv = { TIMEOUT, "60", NC, "-lk", "127.0.0.1", tostring(PORT), "--sh-exec",
        "printf 'HTTP/1.1 400 Bad Request\\r\\nContent-Length: 27\\r\\nConnection: close\\r\\n\\r\\n{\"error\":\"fixture refusal\"}'" },
        timeout_ms = 70000 }
    local up = false
    for _ = 1, 40 do
        if curl_rc(PORT) ~= 7 then up = true; break end
        T:run{ "/bin/sleep", "0.25", timeout_ms = 5000 }
    end
    if not up then
        skip_arm("refused-negative-control", "could not bring up a local listener; classification of >=400 unverified here")
    else
        o = run_against("http://127.0.0.1:" .. PORT .. "/v1")
        if is_skip(o) then
            skip_arm("refused-negative-control", "producer declined a precondition: " .. o)
        elseif o == "blocked:spec-index:embed-endpoint-absent" then
            srv:kill(); fail("case 2: a server that ANSWERED 400 must read as 'refused', not 'absent' — got '" .. o .. "'")
        elseif o ~= "blocked:spec-index:embed-endpoint-refused" then
            srv:kill(); fail("case 2: expected embed-endpoint-refused, got '" .. o .. "'")
        else
            ran_arm("case 2 — a server answering 400 reads as REFUSED (the distinction is real)")
        end
    end
    srv:kill()
end

-- case 3: scan CODE, not prose (comments stripped, 1055-6yp8).
local code = {}
for _, l in ipairs(text.lines(fs.read(SCRIPT_REL) or "")) do code[#code + 1] = (l:gsub("#.*", "")) end
code = table.concat(code, "\n")
for _, tok in ipairs{ "embed-endpoint-absent", "embed-endpoint-timeout", "embed-endpoint-died-mid-request",
        "embed-endpoint-unreachable", "embed-endpoint-refused" } do
    if not code:find(tok, 1, true) then
        fail("case 3: classifier arm '" .. tok .. "' is missing from the CODE of " .. SCRIPT_REL .. " (comments do not count)")
    end
end
if not code:find("_curl_rc", 1, true) then fail("case 3: classification must key on curl's exit code") end
ran_arm("case 3 — every classifier arm exists in code and keys on a measured signal")

-- case 4
if not code:find("_embed_batches_ok", 1, true) then
    fail("case 4: no completed-batch counter — a mid-workload death cannot be distinguished from an absent endpoint")
end
if not code:find("died-mid-request", 1, true) then fail("case 4: no died-mid-request verdict") end
ran_arm("case 4 — a death after successful batches is a distinct, reachable verdict")

T:cleanup()
if #skipped > 0 then
    out.line("PASS: spec-index endpoint classification fixture " .. ran .. "/" .. TOTAL .. " ran; SKIPPED: " .. table.concat(skipped, " "))
    for _, s in ipairs(skipped) do
        if s == "refused-negative-control" then
            out.line("note: the absent/refused DISTINCTION is unestablished on this host — case 1 alone is satisfiable by renaming every failure to 'absent'")
        end
    end
else
    out.line("PASS: spec-index endpoint classification fixture " .. ran .. "/" .. TOTAL
        .. " (absent-not-refused, refused-negative-control, arms-are-measured, death-distinguishable)")
end
verdict.emit("ok:" .. NAME .. ":" .. ran, 0)
