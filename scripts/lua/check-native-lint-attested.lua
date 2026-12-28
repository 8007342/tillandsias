#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1235-rfub, order:2112-nlrf, spec:ci-release
-- @env TILLANDSIAS_NATIVE_LINT_BASE TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_NATIVE_LINT_UNATTESTED
--
-- check-native-lint-attested.lua — a relay may not land a change to a cfg-gated
-- platform crate that no host has LINTED NATIVELY for that exact content.
-- (Port of scripts/check-native-lint-attested.sh, order 2710-7mu4.)
--
-- THE DEFECT (1235-rfub). A relayed macOS-only change carrying a clippy hard
-- error landed on trunk and reddened every macOS build: the relaying Linux gate
-- compiles STUBS for the cfg-gated tray modules (739-6r6n) and never linted it.
-- A Linux clippy for aarch64-apple-darwin dies in ring's build script
-- (lenovinha, 2026-09-28), so the gate cannot re-run the lint: this check
-- requires that SOME host did, and its verdict says so.
--
-- THE ATTESTATION is a commit trailer written ONLY by scripts/lua/attest-native-lint.lua
-- after its clippy run exits 0:
--     Native-Lint: <host> <platform> <crate-path>=<tree-sha> clippy-all-targets-D-warnings
-- or a ref refs/attest/native-lint/<tree> (2112-nlrf): a parentless commit whose
-- tree IS that subtree and whose message carries the line. <tree-sha> is the
-- LINTED content; a later edit to the crate makes the attestation stale.
--
-- SCOPE: a gated crate is in scope when its subtree differs between base and
-- HEAD. KNOWN LIMIT: path dependencies are not bound.
--
-- Output (stdout; the why/remedy on stderr):
--   ok:native-lint:not-in-scope                       no gated crate changed
--   ok:native-lint:attested:<crate>@<host>[,...]      attested — NOT re-run here
--   refused:native-lint:unattested:<crate>            (rc 1)
--   refused:native-lint:stale:<crate>                 (rc 1) attested content != HEAD
--   ok:native-lint:base-unavailable                   no base ref; nothing judged
--   override:native-lint:unattested:<pkg>:<reason>    then ok:native-lint:override-recorded (rc 0)
--   hold:native-lint:<pkg>:<merged-subtree-sha>       then blocked:native-lint:held (rc 3)
--   refused:native-lint:unknown-arg:<arg>             (rc 2)
-- The override and hold lines are printed as the .sh printed them; the runner's
-- verdict grammar has no such word, so each is followed by one closing verdict
-- line with the .sh's exit code. Callers read override:/hold: by line, and the
-- first line of a refusal, so neither reading changes.
--
-- NO HOST AVAILABLE: TILLANDSIAS_NATIVE_LINT_UNATTESTED="<reason>" (relay) or a
-- `Native-Lint-Unattested: <reason>` trailer in base..HEAD (work ref) lands it as
-- NAMED DEBT. An empty value is not an override.
--
-- CALLERS: land-on-platform-branch.sh (the relay) and land-queue.sh.
--
-- Usage: tillandsias-plan script run scripts/lua/check-native-lint-attested.lua -- [--base REF] [--hold] [--candidate REF]
--        tillandsias-plan script run scripts/lua/check-native-lint-attested.lua -- --list

-- <crate path>:<package>:<platform whose native lint is required>
local GATED_CRATES = { "crates/tillandsias-macos-tray:tillandsias-macos-tray:darwin" }

if arg[1] == "--list" then
    for _, e in ipairs(GATED_CRATES) do out.line(e) end
    verdict.emit("ok:native-lint:listed", 0)
end

local function getenv(k) local v = env.get(k); if v == "" then return nil end return v end
local base = getenv("TILLANDSIAS_NATIVE_LINT_BASE") or getenv("TILLANDSIAS_GATE_DIFF_BASE") or "origin/linux-next"
local HOLD, CANDIDATE = false, nil
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--base" and arg[i + 1] then base = arg[i + 1]; i = i + 1
    elseif a == "--candidate" and arg[i + 1] then CANDIDATE = arg[i + 1]; i = i + 1
    elseif a == "--hold" then HOLD = true
    else
        log.raw("  why: an unknown argument would otherwise be ignored, and a mistyped --hold would evict instead of holding")
        log.raw("  remedy: use only --base <ref>, --hold and --candidate <ref>, or --list alone")
        verdict.emit("refused:native-lint:unknown-arg:" .. a, 2)
    end
    i = i + 1
end

local function git(args)
    local a = { "git" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = proc.run({ argv = a, timeout_ms = 60000 })
    return r.code == 0, text.trim(r.stdout or "")
end
local function rev(spec)
    local ok, s = git({ "rev-parse", "--verify", "--quiet", spec })
    if ok and s ~= "" then return s end
    return nil
end

if not CANDIDATE then
    if rev("HEAD^2") then CANDIDATE = "HEAD^2" else CANDIDATE = "HEAD" end
end

-- Does <line> begin "Native-Lint: <host> <platform> <path>=<tree> "? Returns host.
local function lint_line_host(line, platform, path, tree)
    local host, rest = line:match("^Native%-Lint: ([^ ]+) (.*)$")
    if not host then return nil end
    local want = platform .. " " .. path .. "=" .. tree .. " "
    if rest:sub(1, #want) == want then return host end
    return nil
end

-- ref_host: the attesting host of refs/attest/native-lint/<tree>, or nil.
local function ref_host(platform, path, tree)
    local r = "refs/attest/native-lint/" .. tree
    if rev(r .. "^{tree}") ~= tree then return nil end
    local ok, msg = git({ "log", "-1", "--format=%B", r })
    if not ok then return nil end
    for line in (msg .. "\n"):gmatch("([^\n]*)\n") do
        local h = lint_line_host(line, platform, path, tree)
        if h then return h end
    end
    return nil
end

if not rev(base .. "^{commit}") then
    log.raw("  note: base ref '" .. base .. "' unavailable — nothing judged")
    verdict.emit("ok:native-lint:base-unavailable", 0)
end

local _, trailers = git({ "log", "--format=%(trailers:key=Native-Lint,valueonly)", base .. "..HEAD" })
local tlines = {}
for t in (trailers .. "\n"):gmatch("([^\n]*)\n") do
    if t:match("%S") then tlines[#tlines + 1] = t end
end

local attested, refusals, holds, in_scope, why = {}, {}, {}, 0, {}
local last_platform = "darwin"
for _, entry in ipairs(GATED_CRATES) do
    local path, pkg, platform = entry:match("^([^:]+):([^:]+):(.+)$")
    last_platform = platform
    local head_tree = rev("HEAD:" .. path)
    if head_tree and head_tree ~= rev(base .. ":" .. path) then
        in_scope = in_scope + 1
        local match = ref_host(platform, path, head_tree)
        local seen
        if not match then
            for _, t in ipairs(tlines) do
                -- <host> <platform> <path>=<tree> <what>
                local w = {}
                for x in t:gmatch("%S+") do w[#w + 1] = x end
                if #w >= 3 and w[2] == platform and w[3]:sub(1, #path + 1) == path .. "=" then
                    seen = w[1]
                    if w[3]:sub(#path + 2) == head_tree then match = w[1]; break end
                end
            end
        end
        -- --hold: the candidate's OWN content attested, the merged content not.
        local held
        if not match and HOLD then
            local cand_tree = rev(CANDIDATE .. ":" .. path)
            if cand_tree and cand_tree ~= head_tree then
                local by_trailer = false
                for _, t in ipairs(tlines) do
                    local w = {}
                    for x in t:gmatch("%S+") do w[#w + 1] = x end
                    if #w >= 4 and w[2] == platform and w[3] == path .. "=" .. cand_tree then by_trailer = true; break end
                end
                if ref_host(platform, path, cand_tree) or by_trailer then held = head_tree end
            end
        end
        local remedy_tail = {
            "  no " .. platform .. " host available? the land WAITS, or set",
            "  TILLANDSIAS_NATIVE_LINT_UNATTESTED=\"<reason>\" (relay) or add a trailer",
            '  "Native-Lint-Unattested: <reason>" to a commit of the change (work ref) to land it as recorded debt.',
        }
        if match then
            attested[#attested + 1] = pkg .. "@" .. match
        elseif held then
            holds[#holds + 1] = pkg .. ":" .. held
        elseif seen then
            refusals[#refusals + 1] = "refused:native-lint:stale:" .. pkg
            why[#why + 1] = "  why: " .. seen .. " attested a native " .. platform .. " lint of " .. path .. ", but not of the content being"
            why[#why + 1] = "  landed: the crate changed after the attestation (" .. path .. "=" .. head_tree .. " now)."
            why[#why + 1] = "  remedy: on a " .. platform .. " host, re-run tillandsias-plan script run scripts/lua/attest-native-lint.lua on this ref."
            for _, l in ipairs(remedy_tail) do why[#why + 1] = l end
        else
            refusals[#refusals + 1] = "refused:native-lint:unattested:" .. pkg
            why[#why + 1] = "  why: this change touches " .. path .. ", a cfg-gated crate this gate compiles as STUBS and"
            why[#why + 1] = "  cannot lint (1235-rfub: a useless_format landed that way and reddened trunk)."
            why[#why + 1] = "  accountable: the AUTHORING " .. platform .. " host. remedy: on that host run"
            why[#why + 1] = "  tillandsias-plan script run scripts/lua/attest-native-lint.lua, which lints natively and records the result."
            for _, l in ipairs(remedy_tail) do why[#why + 1] = l end
        end
    end
end

if #refusals > 0 then
    local reason = getenv("TILLANDSIAS_NATIVE_LINT_UNATTESTED")
    -- THE SAME NAMED DEBT, CARRIED BY THE CHANGE ITSELF: a per-candidate trailer.
    if not reason then
        local _, d = git({ "log", "--format=%(trailers:key=Native-Lint-Unattested,valueonly)", base .. "..HEAD" })
        for l in (d .. "\n"):gmatch("([^\n]*)\n") do
            if l:match("%S") then reason = l; break end
        end
    end
    if reason then
        for _, r in ipairs(refusals) do out.line(r) end
        for _, l in ipairs(why) do log.raw(l) end
        for _, entry in ipairs(GATED_CRATES) do
            out.line("override:native-lint:unattested:" .. entry:match("^[^:]+:([^:]+):") .. ":" .. reason)
        end
        log.raw("  DEBT: landing an UNLINTED cfg-gated crate on the operator's named reason; recorded, not excused")
        verdict.emit("ok:native-lint:override-recorded", 0)
    end
    for k = 1, #refusals - 1 do out.line(refusals[k]) end
    for _, l in ipairs(why) do log.raw(l) end
    verdict.emit(refusals[#refusals], 1)
end
if #holds > 0 then
    for _, h in ipairs(holds) do out.line("hold:native-lint:" .. h) end
    log.raw("  why: the candidate's own crate content was natively linted, but the content being landed")
    log.raw("  (its merge onto a base that also changed the crate) was not. An unlinted combination does")
    log.raw("  not land, and this PR is not at fault, so it is HELD, not evicted.")
    log.raw("  remedy: on a darwin host, tillandsias-plan script run scripts/lua/attest-native-lint.lua -- --ref --push --at <the merge commit>;")
    log.raw("  the same candidate passes once refs/attest/native-lint/<sha> exists.")
    verdict.emit("blocked:native-lint:held", 3)
end
if in_scope == 0 then verdict.emit("ok:native-lint:not-in-scope", 0) end
log.raw("  note: attested by the named host, NOT re-run here — this gate cannot lint " .. last_platform)
verdict.emit("ok:native-lint:attested:" .. table.concat(attested, ","), 0)
