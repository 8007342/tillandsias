#!/usr/bin/env -S tillandsias-plan script run
-- @env MO_FULL_HOST TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH HOME TILLANDSIAS_ETC_HOSTNAME
-- @trace order:742-ye7w, order:651-2x5s, order:848-bx2q, order:2764-phiz
-- @trace spec:meta-orchestration
--
-- check-mo-full-attestations.lua — the Lua port of
-- scripts/check-mo-full-attestations.sh (order 2764-phiz; the .sh was deleted by
-- 2764-sbrf, and test-check-mo-full-attestations.lua still runs BOTH, the .sh
-- read from the deleting commit's parent, on the same good and bad ledgers).
--
-- WHAT IT CHECKS (unchanged from the .sh; see its header for the history):
--   * EVERY plan/mo-full-attestations.d/*.md, grammar:
--     `MO-FULL: <COMPLETE|BLOCKED> <LOCAL_SHA> <BRANCH> <REMOTE_SHA>`, 40-hex
--     SHAs, LOCAL_SHA == REMOTE_SHA, a branch name, one marker after each
--     well-formed `## <ISO-UTC> <host>` heading. Anything else is refused.
--   * THE CURRENT HOST'S FILE only: each LOCAL_SHA is a real commit and is
--     reachable from the branch it names (local ref, else origin/<branch>).
--     Cross-host markers are grammar-swept only.
--   * README.md is exempt, but a column-0 marker in it is refused.
--   * a host label that cannot be resolved fails CLOSED when ledgers exist.
--   * after a clean pass, capability-roster hosts with no ledger file are
--     named (NEVER ATTESTED), advisory.
--
-- The host label comes from `mo-full-attest.lua host`, exactly as the .sh got
-- it: that script is the single source of truth for the label.
--
-- Verdict (one stdout line; diagnostics on stderr):
--   ok:mo-full-attestations:...                         exit 0
--   violation:mo-full-attestations:<n>                  exit 1
--   violation:mo-full-attestations:host-unresolved      exit 1

local LEDGER = "plan/mo-full-attestations.d"
local violations, markers, files = 0, 0, 0

local function run(argv, opts)
    local spec = { argv = argv, timeout_ms = 60000 }
    for k, v in pairs(opts or {}) do spec[k] = v end
    return proc.run(spec)
end
local function trim(s) return (s or ""):gsub("^%s+", ""):gsub("%s+$", "") end


-- the host label, from the single source of truth: common.mofull_host, the
-- same function mo-full-attest.lua's record writes with (2779-h9hn; this ran
-- `bash -s` on mo-full-attest.lua host before)
local host = (require "common.mofull_host").label(nil, (arg or {})[0]) or ""
local own_file = ""
if host ~= "" and fs.exists(LEDGER .. "/" .. host .. ".md") then own_file = LEDGER .. "/" .. host .. ".md" end
local have_dir = fs.list(LEDGER) ~= nil
if host == "" and have_dir then
    log.raw("REFUSED: " .. LEDGER)
    log.raw("   cannot resolve this host label (scripts/lua/mo-full-attest.lua host returned empty)")
    log.raw("   without it every ledger degrades to a grammar sweep and fabricated markers pass")
    verdict.emit("violation:mo-full-attestations:host-unresolved", 1)
end

local function refuse(f, ...)
    violations = violations + 1
    log.raw("REFUSED: " .. f)
    for _, d in ipairs({ ... }) do log.raw("   " .. d) end
end

local function is_sha(s) return s ~= nil and #s == 40 and s:match("^[0-9a-f]+$") ~= nil end
local function is_ts(s) return s ~= nil and s:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil end
local function is_branch(s) return s ~= nil and s:match("^[A-Za-z0-9][A-Za-z0-9._/%-]*$") ~= nil end
local function git_ok(...) return run({ "git", ... }).code == 0 end

local function verify_file(f, body)
    local last_heading, heading_marker, seen_heading, ln = "", false, false, 0
    -- every line, including a last one with no newline (bash `read || [ -n ]`)
    local lines = {}
    for l in (body .. (body:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
    if body == "" then lines = {} end
    for _, line in ipairs(lines) do
        ln = ln + 1
        if line:sub(1, 3) == "## " then
            if seen_heading and not heading_marker then
                refuse(f, "heading '" .. last_heading .. "' has no following marker line (parsing becomes ambiguous)")
            end
            local heading = line:sub(4)
            local ts, hbranch = heading:match("^(.-) (.*)$")
            if not ts then ts, hbranch = heading, heading end
            if not is_ts(ts) or hbranch == "" then
                refuse(f, "malformed heading at line " .. ln .. ": '" .. line .. "' (want '## <ISO-UTC-ts> <host>')")
            end
            last_heading, heading_marker, seen_heading = heading, false, true
        elseif line == "" or line:sub(1, 1) == "#" or line:sub(1, 2) == "--" then
            -- header comment or blank
        elseif line:sub(1, 9) == "MO-FULL: " then
            local marker = line
            markers = markers + 1
            if not seen_heading then
                refuse(f, "marker at line " .. ln .. " precedes any '## <ts> <host>' heading: " .. marker)
            end
            if heading_marker then
                refuse(f, "more than one marker after heading '" .. last_heading .. "' at line " .. ln)
            end
            heading_marker = true
            -- bash `read -r _tag disp local_sha branch remote_sha`: whitespace
            -- split, the last field takes the (trimmed) remainder
            local rest = trim(marker)
            local fields = {}
            for _ = 1, 4 do
                local w, r = rest:match("^(%S+)%s*(.*)$")
                fields[#fields + 1] = w or ""
                rest = r or ""
            end
            local disp, local_sha, branch, remote_sha = fields[2], fields[3], fields[4], trim(rest)
            if disp ~= "COMPLETE" and disp ~= "BLOCKED" then
                refuse(f, "malformed disposition '" .. disp .. "' at line " .. ln .. ": " .. marker)
            end
            if not is_sha(local_sha) or not is_sha(remote_sha) then
                refuse(f, "malformed sha at line " .. ln .. ": " .. marker)
            end
            if local_sha ~= remote_sha then
                refuse(f, "unpushed commit claim at line " .. ln .. " (LOCAL_SHA != REMOTE_SHA): " .. marker)
            end
            if not is_branch(branch) then
                refuse(f, "malformed branch '" .. branch .. "' at line " .. ln .. ": " .. marker)
            end
            if f == own_file then
                if not git_ok("cat-file", "-e", local_sha .. "^{commit}") then
                    refuse(f, "LOCAL_SHA " .. local_sha .. " is not a real commit in this repo — fabricated or tampered (line " .. ln .. "): " .. marker)
                else
                    local ref = ""
                    if git_ok("show-ref", "--verify", "--quiet", "refs/heads/" .. branch) then
                        ref = "refs/heads/" .. branch
                    elseif git_ok("show-ref", "--verify", "--quiet", "refs/remotes/origin/" .. branch) then
                        ref = "refs/remotes/origin/" .. branch
                    end
                    if ref == "" then
                        refuse(f, "marker claims branch '" .. branch .. "' with no local or remote tracking ref — this host records only its own branches, so this is tampered or lost history (line " .. ln .. "): " .. marker)
                    elseif not git_ok("merge-base", "--is-ancestor", local_sha, ref) then
                        refuse(f, "LOCAL_SHA " .. local_sha .. " is not reachable from " .. ref .. " — recorded marker was never a durable ancestor (line " .. ln .. "): " .. marker)
                    end
                end
            end
        else
            refuse(f, "unexpected line at line " .. ln .. ": '" .. line .. "' (want 'MO-FULL: …', '## …', or a header comment)")
        end
    end
    if not heading_marker and last_heading ~= "" then
        refuse(f, "heading '" .. last_heading .. "' has no following marker line")
    end
end

if have_dir then
    local names = fs.list(LEDGER) or {}
    table.sort(names)
    for _, name in ipairs(names) do
        if name:match("%.md$") then
            local f = LEDGER .. "/" .. name
            -- fs.read RAISES on an unreadable file; caught, an unreadable README
            -- is the named refusal below rather than a script error
            local okr, body = pcall(fs.read, f)
            if not okr then body = nil end
            if name == "README.md" then
                if body == nil then
                    refuse(f, "exempt file could not be read, so no marker check ran on it")
                elseif ("\n" .. body):find("\nMO%-FULL: ") then
                    refuse(f, "exempt file carries a column-0 MO-FULL marker — fabricated or misplaced",
                        "(document the grammar indented, as the rest of this README does)")
                end
            else
                files = files + 1
                if body == nil then
                    refuse(f, "ledger file could not be read, so no marker check ran on it")
                else
                    verify_file(f, body)
                end
            end
        end
    end
end

if violations > 0 then verdict.emit("violation:mo-full-attestations:" .. violations, 1) end

-- advisory: roster hosts that have never attested
local silent = {}
-- 2815-heta: the shared resolver, guarded. test-pre-push-mo-full-lane runs this
-- checker from a scratch repo that copies only a few common modules, where
-- require("common.fixture") cannot load; a hard require turned the plan-only lane red.
local bin
do
    local ok, fx = pcall(require, "common.fixture")
    if ok then bin = fx.named_plan_binary() end
    if not bin then bin = env.get("TILLANDSIAS_PLAN_BIN") end -- plan-bin-env-ok: foreign-root fallback when lib/lua/common/fixture.lua is absent
end
bin = bin or ""
if bin == "" then bin = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "" end
-- the .sh's resolve_plan_binary also probes the checkout's own builds
for _, p in ipairs({ "target/release/tillandsias-plan", "target/debug/tillandsias-plan" }) do
    if bin == "" and fs.exists(p) then bin = p end
end
if bin ~= "" then
    local r = run({ bin, "capability-matrix", "--hosts" })
    if r.code == 0 then
        for line in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
            local h = line:match("^([^\t]+)")
            if h and h ~= "" and not fs.exists(LEDGER .. "/" .. h .. ".md") then silent[#silent + 1] = h end
        end
    end
end
local note = #silent > 0 and (" — NEVER ATTESTED: " .. table.concat(silent, ",") .. " (in the capability roster, no ledger file)") or ""

if files == 0 then verdict.emit("ok:mo-full-attestations:no-ledger-dir 0 markers verified", 0) end
if own_file == "" then
    verdict.emit("ok:mo-full-attestations:" .. files .. " files " .. markers .. " markers grammar-verified (no own-host file '" .. host .. ".md' — reachability owned by the recording host)" .. note, 0)
end
verdict.emit("ok:mo-full-attestations:" .. files .. " files " .. markers .. " markers verified (" .. host .. ".md reachability-checked)" .. note, 0)
