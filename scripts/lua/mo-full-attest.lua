#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2779-h9hn, order:614-2gqx, spec:meta-orchestration
-- @env PATH HOME PWD TMPDIR MO_FULL_HOST TILLANDSIAS_ETC_HOSTNAME MO_FULL_REMOTE_PROBE MO_FULL_DISPOSITION MO_FULL_BOUNDARY_STAMP MO_FULL_RECORDING MO_FULL_RECORD_STAMP LITMUS_GIT_DELTA_TIMEOUT_S
--
-- mo-full-attest.lua — full-mode terminal attestation for meta-orchestration
-- (614-2gqx), on common.git (2777-8kch). Ported from scripts/mo-full-attest.sh,
-- which is RETIRED (2779-h9hn); test-mo-full-attest-parity.lua still runs the
-- .sh's last version, read from git, beside this over every scenario its
-- embedded fixture had, plus the self/record boundary cases.
--
--   tillandsias-plan script run scripts/lua/mo-full-attest.lua check <log> [timeout-s]
--   tillandsias-plan script run scripts/lua/mo-full-attest.lua self [timeout-s]
--   tillandsias-plan script run scripts/lua/mo-full-attest.lua record [ledger] [timeout-s]
--   tillandsias-plan script run scripts/lua/mo-full-attest.lua host
--
-- Callers: finalize-cycle.sh (record, self; it re-sorts self's streams so
-- stdout carries only the MO-FULL line), litmus-opencode-e2e-launch.sh (check).
-- The ledger's host label is common.mofull_host, shared with
-- check-mo-full-attestations.lua; the node name inside it is
-- scripts/agent-identity.sh's tillandsias_node_name (743-mgf3).
--
-- GRAMMAR. The runner admits only house verdict words, so the .sh's
-- `MO-FULL: …` line maps one to one; the .sh's sentence goes to stderr:
--   .sh MO-FULL: PASS <disp> <branch> <sha>        -> ok:mo-full:pass:<disp>:<branch>:<sha>        rc 0
--   .sh (self) MO-FULL: <disp> <sha> <branch> <sha> -> ok:mo-full:marker:<disp>:<sha>:<branch>      rc 0
--   .sh MO-FULL: FAIL <sentence>                    -> refused:mo-full:<reason>                    rc 1|2, as the .sh
-- plus one word the .sh has no way to say: could-not-run:mo-full:git (rc 3),
-- when git gave no answer. The .sh read that as "branch mismatch" (an empty
-- current branch) or "not a git repo".
local G = require "common.git"
local SH = require "common.shell"

local function caller_dir()
    local d = env.get("PWD")
    if d ~= nil and d ~= "" and (d:sub(1, 1) == "/" or d:match("^%a:[/\\]")) then return d end
    return nil
end
-- the CALLER's repository, as the .sh judged it (not the runner's root)
local C = caller_dir()
local function is_abs(p) return p:sub(1, 1) == "/" or p:match("^%a:[/\\]") ~= nil end
local function abs(p) if p and C and not is_abs(p) then return C .. "/" .. p end; return p end
local SHA = "^%x+$"
local function is_sha(s) return s ~= nil and #s == 40 and s:match(SHA) ~= nil and s:lower() == s end
local function say(s) log.raw("MO-FULL: " .. s) end
local function fail(reason, sentence, rc) say("FAIL " .. sentence); verdict.emit("refused:mo-full:" .. reason, rc or 1) end
local function nogit(why) log.raw("  why: git gave no answer: " .. tostring(why)); verdict.emit("could-not-run:mo-full:git", 3) end
local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local function cat(path)
    local r = proc.run{ argv = { "cat", abs(path) }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return r.stdout or ""
end

local args = arg or {}
local cmd = args[1]
local DEFAULT_T = tonumber(getenv("LITMUS_GIT_DELTA_TIMEOUT_S") or "120") or 120

-- remote_head: the probe override (a shell snippet, for hermetic fixtures) or ls-remote.
local function remote_head(branch)
    local probe = getenv("MO_FULL_REMOTE_PROBE")
    if probe then
        local r = SH.run("mo-full-remote-probe", probe .. "\n", { strict = false, timeout_ms = 30000, cwd = C })
        return text.trim(r.stdout or "")
    end
    local s = G.ls_remote("origin", "refs/heads/" .. branch, C)
    return s or ""
end

-- contained: the remote holds want exactly, or a descendant of it.
local function contained(branch, want, actual)
    if actual == "" then return false end
    if actual == want then return true end
    if not getenv("MO_FULL_REMOTE_PROBE") and G.rev(actual, C) ~= actual then
        G.run({ "fetch", "-q", "origin", "refs/heads/" .. branch }, { timeout_ms = 120000, cwd = C })
    end
    return G.is_ancestor(want, actual, C) == true
end

local function converge(branch, want, timeout_s)
    local deadline = os.time() + timeout_s
    local actual
    while true do
        actual = remote_head(branch):gsub("%s", "")
        if contained(branch, want, actual) then
            if actual ~= want then log.raw("note:mo-full:contained:" .. branch .. "@" .. actual) end
            return true, actual
        end
        if os.time() >= deadline then break end
        proc.run{ argv = { "sleep", "5" }, timeout_ms = 10000 }
    end
    return false, actual
end

local function check_log(path, timeout_s)
    local body = path and cat(path)
    if body == nil or body == "" then fail("log-missing", "forge log missing or empty: " .. tostring(path)) end
    local marker
    for line in body:gmatch("[^\n]+") do if line:sub(1, 9) == "MO-FULL: " then marker = line end end
    if not marker then
        local refusal
        for tok in body:gmatch("blocked:[a-z0-9][a-z0-9-]*") do refusal = tok end
        if refusal then
            fail("cycle-refused:" .. refusal:sub(9), "no marker because the cycle REFUSED and stopped: " .. refusal ..
                " — a blocked cycle that cannot push emits no marker BY DESIGN, so the fault is whatever produced " .. refusal .. ", not the agent")
        end
        fail("no-marker", "missing MO-FULL terminal marker and NO refusal verdict in the log — cause unproven; the provider may have exited between tool calls")
    end
    local f = {}
    for w in marker:gmatch("%S+") do f[#f + 1] = w end
    local disp, lsha, branch, rsha = f[2], f[3], f[4], f[5]
    if disp ~= "COMPLETE" and disp ~= "BLOCKED" then fail("malformed-disposition", "malformed disposition '" .. tostring(disp) .. "' in: " .. marker) end
    if not is_sha(lsha) or not is_sha(rsha) then fail("malformed-sha", "malformed sha in: " .. marker) end
    if branch == nil or branch == "" then fail("missing-branch", "missing branch in: " .. marker) end
    if lsha ~= rsha then
        fail("unpushed", "unpushed local commit: marker claims local=" .. lsha .. " remote=" .. rsha .. " (local commit " .. lsha .. " was not pushed)")
    end
    -- not a repository is git's answer: the .sh read it as an empty current
    -- branch (a mismatch); only no answer at all is could-not-run
    local gd, gwhy = G.git_dir(C)
    if gd == nil then nogit(gwhy) end
    local cur, why = false, nil
    if gd then cur, why = G.branch(C) end
    if cur == nil then nogit(why) end
    if cur ~= branch then
        fail("branch-mismatch", "branch mismatch: marker branch '" .. branch .. "', host on '" .. (cur or "HEAD") .. "'")
    end
    local ok, actual = converge(branch, rsha, timeout_s)
    if ok then
        say("PASS " .. disp .. " " .. branch .. " " .. rsha)
        verdict.emit("ok:mo-full:pass:" .. disp .. ":" .. branch .. ":" .. rsha, 0)
    end
    fail("remote-never-reached", "remote head " .. rsha .. " never reached (observed " .. ((actual ~= "" and actual) or "none") ..
        " on " .. branch .. ") after " .. timeout_s .. "s — commit not durably pushed or relay lost", 2)
end

local function self_attest(timeout_s, recording)
    local disp = getenv("MO_FULL_DISPOSITION") or "COMPLETE"
    if disp ~= "COMPLETE" and disp ~= "BLOCKED" then
        fail("bad-disposition", "invalid MO_FULL_DISPOSITION '" .. disp .. "' (want COMPLETE or BLOCKED)")
    end
    local gd, gwhy = G.git_dir(C)
    if gd == nil then nogit(gwhy) end
    local branch, bwhy = G.branch(C)
    if branch == nil then nogit(bwhy) end
    if branch == false then fail("detached", "detached HEAD — a marker must name the branch the cycle pushed to") end
    if branch == "main" then
        fail("on-main", "refusing to attest on protected branch 'main' — full-mode cycles commit to a platform branch")
    end
    local head, hwhy = G.rev("HEAD", C)
    if head == nil then nogit(hwhy) end
    if not is_sha(head or nil) then
        fail("no-head", "cannot read a valid local HEAD sha (not a git repo, or an unborn branch)")
    end
    local stamp = getenv("MO_FULL_BOUNDARY_STAMP") or ((gd or ".git") .. "/boundary-verified")
    local verified = ((cat(stamp) or ""):gsub("%s", ""))
    if verified == "" then
        fail("no-boundary", "no verified startup boundary for this cycle — run the guard's snapshot at Start Of Cycle and verify at Finalization; do NOT emit a marker")
    end
    if verified ~= head then
        fail("stale-boundary", "startup boundary was verified at " .. verified .. " but HEAD is now " .. head ..
            " — re-run the guard's verify after the cycle's last commit; do NOT emit a marker")
    end
    if disp == "COMPLETE" and not recording and not getenv("MO_FULL_RECORDING") then
        local rstamp = getenv("MO_FULL_RECORD_STAMP") or ((gd or ".git") .. "/mo-full-recorded")
        local recorded = ((cat(rstamp) or ""):gsub("%s", ""))
        if recorded == "" then
            fail("no-ledger-record", "this cycle wrote no durable ledger record — run 'tillandsias-plan script run scripts/lua/mo-full-attest.lua record' AFTER the work push succeeds, then commit and push the ledger; do NOT emit a marker")
        end
        if G.is_ancestor(recorded, head, C) ~= true then
            fail("record-not-ancestor", "the ledger record names " .. recorded .. ", which HEAD " .. head ..
                " does not descend from — the recorded work is not in this history; do NOT emit a marker")
        end
    end
    local ok, actual = converge(branch, head, timeout_s)
    if ok then
        if recording then return disp, head, branch, gd end
        say(disp .. " " .. head .. " " .. branch .. " " .. head)
        verdict.emit("ok:mo-full:marker:" .. disp .. ":" .. head .. ":" .. branch, 0)
    end
    fail("not-on-remote", "local HEAD " .. head .. " is not durably on origin/" .. branch .. " (observed " ..
        ((actual ~= "" and actual) or "none") .. ") after " .. timeout_s .. "s — commit unpushed or relay lost; do NOT emit a marker", 2)
end

-- host: common.mofull_host, shared with check-mo-full-attestations.lua.
local MH = require "common.mofull_host"
local function host_label() return MH.label(C, (arg or {})[0]) end

local function append(path, body)
    local d = path:match("^(.*)/[^/]*$")
    if d and d ~= "" then proc.run{ argv = { "mkdir", "-p", d }, timeout_ms = 5000 } end
    local r = proc.run{ argv = { "tee", "-a", path }, stdin = body, timeout_ms = 10000 }
    return r.status == "exited" and r.code == 0
end

-- record: verify as self does (recording, so no ledger-record precondition),
-- then append the marker to the per-host ledger, stamp the record, and mark
-- the checkout lock attested. Never touches the ledger on failure: every
-- failing path in self_attest exits before this returns.
local function record_attest(ledger, timeout_s)
    local host, root = host_label()
    if host == "" then
        fail("record-no-host", "record: cannot determine host label (no MO_FULL_HOST, no /etc/hostname hostname command)")
    end
    ledger = abs(ledger or ("plan/mo-full-attestations.d/" .. host .. ".md"))
    local disp, head, branch, gd = self_attest(timeout_s, true)
    local marker = "MO-FULL: " .. disp .. " " .. head .. " " .. branch .. " " .. head
    local exists = proc.run{ argv = { "test", "-f", ledger }, timeout_ms = 5000 }.code == 0
    local body = ""
    if not exists then
        body = "# MO-FULL attestation ledger — <host>.md (see methodology/mo-full-attestation.yaml)\n" ..
            "# One verified marker per cycle, appended by: tillandsias-plan script run scripts/lua/mo-full-attest.lua record\n" ..
            "# Grammar: MO-FULL: <COMPLETE|BLOCKED> <LOCAL_SHA> <BRANCH> <REMOTE_SHA> (LOCAL_SHA == REMOTE_SHA)\n" ..
            "# Verified at write time: startup boundary (717-3bvv) + remote convergence (614-2gqx).\n" ..
            "# Gate: scripts/lua/check-mo-full-attestations.lua (./build.sh --check).\n"
    end
    body = body .. "\n## " .. os.date("!%Y-%m-%dT%H:%M:%SZ") .. " " .. host .. "\n" .. marker .. "\n"
    if not append(ledger, body) then fail("record-ledger-unwritable", "record: could not append to " .. ledger) end
    local rstamp = getenv("MO_FULL_RECORD_STAMP") or ((gd or ".git") .. "/mo-full-recorded")
    proc.run{ argv = { "tee", rstamp }, stdin = head .. "\n", timeout_ms = 5000 }
    local lock = (root or ".") .. "/scripts/cycle-checkout-lock.sh"
    if proc.run{ argv = { "test", "-x", lock }, timeout_ms = 5000 }.code == 0 then
        proc.run{ argv = { lock, "mark-attested" }, cwd = root, timeout_ms = 30000 }
    end
    say(disp .. " " .. head .. " " .. branch .. " " .. head)
    verdict.emit("ok:mo-full:recorded:" .. disp .. ":" .. head .. ":" .. branch, 0)
end

if cmd == "check" and args[2] then
    check_log(args[2], tonumber(args[3] or "") or DEFAULT_T)
elseif cmd == "self" then
    self_attest(tonumber(args[2] or "") or DEFAULT_T)
elseif cmd == "record" then
    record_attest(args[2], tonumber(args[3] or "") or DEFAULT_T)
elseif cmd == "host" then
    local h = host_label()
    if h == "" then verdict.emit("could-not-run:mo-full:host-label", 3) end
    verdict.emit("ok:mo-full:host:" .. h, 0)
end
log.raw("usage: mo-full-attest.lua {check <log-file> [timeout-s]|self [timeout-s]|record [ledger] [timeout-s]|host}")
verdict.emit("refused:mo-full:usage", 1)
