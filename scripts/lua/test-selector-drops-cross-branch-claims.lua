#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1034-whsp, order:1083-gzqj, order:1140-5bre, order:1740-urxb
--
-- test-selector-drops-cross-branch-claims.lua — PORTED from
-- scripts/test-selector-drops-cross-branch-claims.sh, same nine assertions. The
-- measured history (relay gaps of 19m to 2h02m; 147 held on two siblings while
-- this host worked it; a baseline that read the fleet's claim state; the
-- low-end tier refusal read as an empty batch on esmeraldinha; the p1 drop that
-- left an empty batch on the v56.10.15.1 cut) is in
-- `git log -p -- scripts/test-selector-drops-cross-branch-claims.sh`.
--
-- Pin: the selector must not OFFER a packet a sibling branch already holds, and
-- must not pretend to know when it cannot look. A checker that cannot fold the
-- siblings must leave the batch ALONE and say so (1024-c3h3's could-not-run).
--
-- Nothing here reads live state. TILLANDSIAS_HOST_TIER=general takes the tier
-- gate (847-wgy4) out of the subject; TILLANDSIAS_PLAN_BIN points the selector at
-- a shim adding `--index <fixture-index.yaml>`, a ledger THIS FILE owns
-- (1083-gzqj arm 2); TILLANDSIAS_XBRANCH_CHECK swaps the cross-branch checker for
-- a stub answering held / clean / blind. Every arm reads its own run's output,
-- never a count from a second live read (1140-5bre).
--
-- Verdict: ok:selector-drops-cross-branch-claims:9 arms |
-- violation:selector-drops-cross-branch-claims:<n>-failed | refused: with no plan binary.

local fixture = require "common.fixture"
local T = fixture.new("selector-drops-cross-branch-claims")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "this fixture cannot drive the selector at all") end

local W = T:scratch("xbranch-selector")
local function exe(name, body)
    fs.write(W.rel .. "/" .. name, body)
    T:must{ "chmod", "+x", W.abs .. "/" .. name }
    return W.abs .. "/" .. name
end

local function ledger(rows)
    local s = "plan_index:\n"
    for _, r in ipairs(rows) do
        s = s .. "  - packet_id: " .. r[1] .. "\n    order: " .. r[2] .. "\n    status: ready\n    kind: bug\n"
            .. "    priority: " .. r[3] .. "\n    desired_release: v0.5\n    pickup_role: any\n"
            .. "    title: " .. r[4] .. "\n"
            .. "    unscoreable: fixture row, never landed — exists only to give the arms a subject\n"
    end
    return s
end
fs.write(W.rel .. "/fixture-index.yaml", ledger({
    { "xbranch-fixture-alpha", "9990-aaaa", "p2", "fixture row alpha for the cross-branch selector arms" },
    { "xbranch-fixture-beta", "9991-bbbb", "p2", "fixture row beta for the cross-branch selector arms" },
    { "xbranch-fixture-gamma", "9992-cccc", "p2", "fixture row gamma for the cross-branch selector arms" },
}))
fs.write(W.rel .. "/urgent-index.yaml", ledger({
    { "xbranch-fixture-urgent-held", "9993-dddd", "p1", "fixture p1 row that a sibling branch holds" },
    { "xbranch-fixture-urgent-free", "9994-eeee", "p1", "fixture p1 row that nobody holds" },
    { "xbranch-fixture-routine", "9995-ffff", "p2", "fixture p2 row" },
}))
local SHIM = exe("plan-shim.sh", "#!/usr/bin/env bash\nexec '" .. PLAN .. "' --index '" .. W.abs .. "/fixture-index.yaml' \"$@\"\n")
local SHIM_URGENT = exe("plan-shim-urgent.sh", "#!/usr/bin/env bash\nexec '" .. PLAN .. "' --index '" .. W.abs .. "/urgent-index.yaml' \"$@\"\n")

local OK2 = 'echo "ok:cross-branch-claims:2 sibling branch(es) checked"'
local STUB = {
    held = exe("stub-held.sh", "#!/usr/bin/env bash\nshift\nfor id in \"$@\"; do echo \"claimed-elsewhere:$id:osx-next\"; done\n" .. OK2 .. "\nexit 1\n"),
    clean = exe("stub-clean.sh", "#!/usr/bin/env bash\n" .. OK2 .. "\nexit 0\n"),
    blind = exe("stub-blind.sh", "#!/usr/bin/env bash\necho \"blocked:fetch-failed\"\nexit 2\n"),
    -- holds only 9993-dddd, so a re-asked candidate is vetted and passes. The list is
    -- baked in: the Lua runner does not forward a test-only env var to the stub (2792-7j8a).
    some = exe("stub-some.sh", "#!/usr/bin/env bash\nshift\nrc=0\nfor id in \"$@\"; do\n"
        .. "    case \" 9993-dddd \" in *\" $id \"*) echo \"claimed-elsewhere:$id:osx-next\"; rc=1 ;; esac\ndone\n"
        .. OK2 .. "\nexit \"$rc\"\n"),
}

local function select(stub, plan_bin, budget, extra)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME"),
        TILLANDSIAS_HOST_TIER = "general", TILLANDSIAS_XBRANCH_CHECK = stub, TILLANDSIAS_PLAN_BIN = plan_bin }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/select-work-batch.lua", "--", "linux", "--budget", budget, cwd = ROOT, env = e, timeout_ms = 300000 }
    return (r.stdout or "") .. (r.stderr or "")
end
local function lines(s) local t = {}; for l in (s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end; return t end
local function packets(s) local n = 0; for _, l in ipairs(lines(s)) do if l:sub(1, 6) == "packet" then n = n + 1 end end; return n end
local function first(s, pats)
    for _, l in ipairs(lines(s)) do for _, p in ipairs(pats) do if l:find(p) then return l end end end
    return nil
end
-- The DROP sentence, not the bare `cross-branch:` prefix, which also carries the
-- could-not-fold notice arm 3 requires: keying on the prefix makes arms 1 and 3
-- contradict each other. Arms 1 and 3 read "no drop" off this sentence's
-- absence, sound only because arm 2 pins that every drop is NAMED.
local DROP = "^cross%-branch: .* is claimed on a sibling branch"
local function dropped(s) return first(s, { DROP }) ~= nil end

-- 0 BASELINE: the unfiltered batch, taken with the clean stub.
local base = select(STUB.clean, SHIM, "3")
local nb = packets(base)
T:arm("the selector emits a batch (" .. nb .. " packet(s)) — the arms below have a subject", nb >= 1,
    "every arm below would be vacuous — it said: " .. (first(base, { "^refused:", "^blocked:" }) or ("(no typed refusal; first line: " .. (lines(base)[1] or "") .. ")")))

-- 1 NOTHING HELD: the batch is untouched.
local o1 = select(STUB.clean, SHIM, "3")
T:arm("a clean sibling check leaves the batch alone and says nothing", packets(o1) >= 1 and not dropped(o1),
    packets(o1) < 1 and ("a clean check emptied the batch — it said: " .. (first(o1, { "^refused:", "^blocked:", "^cross%-branch:" }) or "(nothing typed)"))
        or ("a clean check dropped a packet: " .. tostring(first(o1, { DROP }))))

-- 1b NEGATIVE CONTROL: arm 1's predicate must NOT hold where a drop really happened.
local ctl = select(STUB.held, SHIM, "3")
T:arm("CONTROL: arm 1's predicate fails when a drop really happened — it has teeth",
    not (packets(ctl) >= 1 and not dropped(ctl)), "arm 1's predicate ALSO holds when packets were really dropped")

-- 2 HELD: every offered packet is dropped, and NAMED.
local o2 = select(STUB.held, SHIM, "3")
T:arm("packets held on a sibling are dropped from the batch", packets(o2) == 0, packets(o2) .. " held packet(s) were still offered")
T:arm("the drop is NAMED, not silent", dropped(o2), "dropped without saying why — a host cannot tell that from an empty queue")

-- 3 COULD-NOT-FOLD: fail open, loudly.
local o3 = select(STUB.blind, SHIM, "3")
T:arm("a checker that cannot look leaves the batch alone", packets(o3) >= 1 and not dropped(o3),
    "an unanswerable check emptied or dropped from the batch (packets=" .. packets(o3) .. ")")
T:arm("and it says the check could not run, rather than implying nothing is held",
    o3:find("says NOTHING about who holds", 1, true) ~= nil, "the could-not-fold path is silent")

-- 4 A DROP REOPENS THE URGENCY QUESTION (1740-urxb): two p1, one p2, budget 1;
-- the sibling holds the first p1, so the free p1 must replace it.
local o4 = select(STUB.some, SHIM_URGENT, "1")
T:arm("a dropped p1 is replaced by the next claimable p1, not by p2 work or nothing",
    first(o4, { "^packet\t9994%-eeee" }) ~= nil, "it offered: " .. (first(o4, { "^packet" }) or "(nothing)"))
T:arm("the held p1 is not offered", first(o4, { "^packet\t9993%-dddd" }) == nil, "the held p1 was still offered")

T:finish{}
