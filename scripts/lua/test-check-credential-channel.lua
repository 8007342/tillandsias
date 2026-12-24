#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR
-- @trace order:860-g798, order:876-exg2, order:886-qmdz, order:892-aw9p, order:894-scxy, order:1106-k2df, order:1265-8qr6, order:778-hb3x, order:1083-gzqj, order:2222-xjgu, order:2224-gdir, order:2244-crgd, order:1903-djsq, order:2794-3bsv, spec:ci-release
--
-- test-check-credential-channel.lua — pin the 860-g798 fix: `gh auth status` succeeding
-- while git cannot push non-interactively must NEVER produce a bare ok. The measured
-- incident: a fresh clone passed `ok:gh-keyring`, entered committable work, and the first
-- push hung >10 minutes on Git Credential Manager's interactive prompt (esmeraldinha,
-- 2026-08-23). Ported from scripts/test-check-credential-channel.sh (2794-3bsv; the .sh is retired), same arms
-- in the same order, same numbering; the rationale for each arm is kept beside it.
--
-- Hermetic: a stub `gh` on PATH answers auth status green; the push probe is a fixture
-- seam (TILLANDSIAS_CRED_PROBE_CMD) so no network is touched; each scenario runs in its
-- own scratch repo. Every child gets bus.env (1903-djsq: a dead session-bus address, so a
-- stub's fall-through can never reach the operator's keyring) and an EXPLICIT environment:
-- the door passes no GIT_DIR, GH_TOKEN or GITHUB_TOKEN, which is what the .sh had to
-- `unset` by hand (2224-gdir) after an inherited GIT_DIR rewrote the real checkout's origin.
-- TILLANDSIAS_CCC_NO_LANE=1 (1456-ib6i): this pins the KEYRING path; the host's real
-- host-push lane must not answer instead.
--
-- Every scratch git call goes through g(), which refuses an empty path or one outside this
-- fixture's scratch dir BEFORE git runs (the 2244-crgd/2245-scgt guard: pre-fix, `git -C ""`
-- ran in the cwd, the real checkout).
--
-- Usage: tillandsias-plan script run scripts/lua/test-check-credential-channel.lua
-- Verdict: ok:check-credential-channel:<n> arms | violation:check-credential-channel:<n>-failed

local fixture = require "common.fixture"
local bus = require "common.privatebus"
local shell = require "common.shell"
local T = fixture.new("check-credential-channel")
local ROOT, SH = fixture.repo_root(), fixture.direct_shell()
local GUARD = ROOT .. "/scripts/check-credential-channel.sh"
local GSRC = (fs.read("scripts/check-credential-channel.sh") or ""):gsub("\r", "")
if GSRC == "" then T:refuse("guard-absent:scripts/check-credential-channel.sh") end
-- The probes the guard sources from beside itself (2851-kzra). A mutation control
-- writes a mutated PAIR, guard and helper, into one scratch directory.
local HSRC = (fs.read("scripts/credential-keyring-probes.sh") or ""):gsub("\r", "")
if HSRC == "" then T:refuse("helper-absent:scripts/credential-keyring-probes.sh") end
local S = T:scratch()
local W = S.abs
local function has(s, x) return (s or ""):find(x, 1, true) ~= nil end

-- g(dir, args...): git -C <dir>, refused unless <dir> is inside this fixture's scratch.
local function g(dir, ...)
    if not dir or dir == "" then error("scratch git: empty repo path (2244-crgd)") end
    if dir:sub(1, #W + 1) ~= W .. "/" then error("scratch git: " .. dir .. " is outside the fixture scratch (2245-scgt)") end
    local argv = { "git", "-C", dir }
    for _, a in ipairs{ ... } do argv[#argv + 1] = a end
    return proc.run{ argv = argv, env = bus.env(), timeout_ms = 60000 }
end
local ID = { "-c", "user.email=t@t", "-c", "user.name=t" }
local function commit(dir, msg)
    return g(dir, ID[1], ID[2], ID[3], ID[4], "commit", "-q", "--allow-empty", "-m", msg)
end
local function exe(path, body) fs.write(path:sub(#ROOT + 2), body); T:must{ "chmod", "+x", path } end

-- The guard, run in <repo> with stubs first on PATH. probe = nil leaves the probe seam
-- unset (the default path, where 876-exg2/886-qmdz live).
local function guard(repo, opts)
    opts = opts or {}
    -- Git for Windows sets credential.helper=manager in its system config, which the guard would judge.
    local e = bus.env{ PATH = (opts.bin or (W .. "/bin")) .. ":" .. env.get("PATH"), TILLANDSIAS_CCC_NO_LANE = "1",
        GIT_CONFIG_NOSYSTEM = "1" }
    if opts.home then e.HOME = opts.home end
    if opts.probe ~= nil then e.TILLANDSIAS_CRED_PROBE_CMD = opts.probe end
    for k, v in pairs(opts.env or {}) do e[k] = v end
    local argv = { SH, opts.script or GUARD }
    if opts.mode then argv[#argv + 1] = opts.mode end
    local r
    if opts.token then
        -- The runner never hands a credential-shaped variable to a child (2029-39bt), so a
        -- fixture token is exported INSIDE a wrapper, as a literal: the value is not a credential.
        r = shell.run("credential-channel-token-env", 'export "$1=fixture"; shift; exec "$@"\n',
            { args = { opts.token, table.unpack(argv) }, cwd = repo, env = e, strict = false, timeout_ms = 300000 })
    else
        r = proc.run{ argv = argv, cwd = repo, env = e, timeout_ms = 300000 }
    end
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end

fs.mkdir(S.rel .. "/bin"); fs.mkdir(S.rel .. "/bin-noauth")
-- auth status green; everything else inert.
exe(W .. "/bin/gh", '#!/usr/bin/env bash\n[ "$1 ${2:-}" = "auth status" ] && exit 0\nexit 0\n')
-- gh present but holding NO usable auth: without it PATH falls through to the REAL gh, and
-- arm 12 passes on this host's live credential rather than on the condition it claims.
exe(W .. "/bin-noauth/gh", '#!/usr/bin/env bash\n[ "$1 ${2:-}" = "auth status" ] && { echo "not logged in" >&2; exit 1; }\nexit 1\n')
-- 1903-djsq: a SERVING secret service, stubbed; the healthy-store premise is stated here.
local BUSCTL_OK = '#!/usr/bin/env bash\necho "NAME PID"\necho "org.freedesktop.secrets 1 gnome-keyring-d"\nexit 0\n'
exe(W .. "/bin/busctl", BUSCTL_OK); exe(W .. "/bin-noauth/busctl", BUSCTL_OK)

local function scratch_repo(name)
    local d = W .. "/repo-" .. name
    T:must{ "git", "init", "-q", "-b", "main", d, env = bus.env() }
    -- core.hooksPath is GLOBAL and REPLACES .git/hooks (a forge sets it), so pin it per repo
    -- or the REAL forge hooks run instead of this fixture's (889-twhe, 877-mynm).
    g(d, "config", "core.hooksPath", ".git/hooks")
    commit(d, "x")
    return d
end

-- ── 1. THE INCIDENT SHAPE: gh green + probe fails + interactive helper ──────
local D = scratch_repo("a")
g(D, "config", "credential.helper", "manager")
local out, rc, err = guard(D, { probe = "false" })
T:arm("1 gh-green + GCM helper -> blocked, not ok", has(out, "blocked:interactive-credential-helper") and rc ~= 0, out .. " rc=" .. rc)
T:arm("1b remedy points git at gh (keyring), never a plaintext store (2222-xjgu)",
    has(err, "gh auth git-credential") and not has(err, "credential-store --file"), err:sub(1, 300))

-- ── 2. gh green + probe fails + NO interactive helper -> distinct verdict ───
-- 894-scxy: the stub's `gh api user` succeeds, so GitHub accepts the identity and only the
-- PUSH is refused: a different remedy (repo permission / SSO / scope) than a dead token.
D = scratch_repo("b")
out, rc = guard(D, { probe = "false" })
T:arm("2 gh-green + push refused -> names the push, not the keyring", has(out, "blocked:credential-accepted-but-push-refused") and rc ~= 0, out .. " rc=" .. rc)

-- ── 2b. 1106-k2df: THE CLASS THAT DEFEATED THE REST-API PROBE ────────────
-- A fine-grained PAT: reads succeed, `.permissions.push` answers true (it reports the USER's
-- role, not the TOKEN's grants), and the push is denied 403. This arm states the reason in
-- the remote's own words, so a rewrite cannot stop covering it and still pass arm 2. A 403
-- is AUTHORIZATION, a 401 AUTHENTICATION; opposite remedies, and neither may seed.
D = scratch_repo("k2df")
exe(W .. "/probe-403", '#!/usr/bin/env bash\necho "remote: Permission to 8007342/tillandsias.git denied to 8007342." >&2\necho "fatal: unable to access \'https://github.com/8007342/tillandsias.git/\': The requested URL returned error: 403" >&2\nexit 128\n')
out, rc = guard(D, { probe = W .. "/probe-403" })
T:arm("2b 1106-k2df: authenticates + 403 -> refused, and the PUSH is named",
    not out:match("^ok:") and not has(out, "seeding") and has(out, "blocked:credential-accepted-but-push-refused") and rc ~= 0, out .. " rc=" .. rc)

-- ── 3. gh green + probe SUCCEEDS -> the verified ok ─────────────────────────
D = scratch_repo("c")
out, rc = guard(D, { probe = "true" })
T:arm("3 working channel -> ok:gh-keyring-push-verified", out == "ok:gh-keyring-push-verified" and rc == 0, out .. " rc=" .. rc)

-- ── 4. 2222-xjgu: a store file is REFUSED, whatever its probe says ──────
-- A GitHub token in plaintext on durable disk violates credentials_at_rest, so the file
-- itself is the defect: every probe answers blocked:plaintext-credential-store, the remedy
-- never re-seeds a store, and the guard leaves the file in place.
D = scratch_repo("d")
local gd = text.trim(g(D, "rev-parse", "--absolute-git-dir").stdout or "")
local ST = gd .. "/.gh-credentials"
fs.write(ST:sub(#ROOT + 2), "x\n")
for _, probe in ipairs{ "false", "true", "" } do
    out, rc, err = guard(D, { probe = probe })
    T:arm("4 a store file with probe [" .. (probe == "" and "none" or probe) .. "] is refused",
        out == "blocked:plaintext-credential-store" and rc ~= 0, out .. " rc=" .. rc)
end
T:arm("4b the remedy is the operator's keyring sign-in, never a plaintext store",
    has(err, "tillandsias --github-login") and not has(err, "credential-store --file") and not has(err, 'credential.helper "store'), err:sub(1, 300))
T:arm("4c the guard leaves the file in place (removal is the operator's)", (fs.read(ST:sub(#ROOT + 2)) or "") ~= "", "the store file was removed or emptied")
-- GH_TOKEN / GITHUB_TOKEN presence alone is not a green.
for _, v in ipairs{ "GH_TOKEN", "GITHUB_TOKEN" } do
    local arm = v == "GITHUB_TOKEN" and "github-token-env" or "gh-token-env"
    local E = scratch_repo("env-" .. v)
    local o1, r1 = guard(E, { probe = "false", token = v })
    local o2, r2 = guard(E, { probe = "true", token = v })
    T:arm("4d " .. v .. " set: refused probe blocks, passing probe verifies",
        o1 == "blocked:" .. arm .. "-push-refused" and r1 ~= 0 and o2 == "ok:" .. arm .. "-push-verified" and r2 == 0,
        "refused [" .. o1 .. "] rc=" .. r1 .. "; passing [" .. o2 .. "] rc=" .. r2)
end
-- reverify runs the same verdict function, so it inherits the fix: asserted, not assumed.
out, rc = guard(D, { probe = "false", mode = "reverify" })
T:arm("4e reverify refuses the same dead store credential", not has(out, "ok:") and not has(out, "unverified:") and rc ~= 0, out .. " rc=" .. rc)

-- ── 4f. A REFUSED probe must not erase the credential (1004-8p76) ─────────
-- Needs a local server answering 401, and scripts may not run a python runtime, so this
-- arm lives in Rust: crates/tillandsias-core/tests/credential_probe_never_erases.rs.

-- ── 5. MUTATION CONTROL: the pre-fix guard must FAIL this suite ─────────────
-- Reconstruct the old arm (bare ok:gh-keyring on gh auth status alone) and assert
-- scenario 1 would have passed it: the suite detects the regression this fix prevents.
local function lines_of(s) local a = {}; for l in (s .. "\n"):gmatch("([^\n]*)\n") do a[#a + 1] = l end; if a[#a] == "" then a[#a] = nil end; return a end
local old = {}
for _, l in ipairs(lines_of(GSRC)) do
    l = l:gsub("ok:gh%-keyring%-push%-verified", "ok:gh-keyring")
    local ind = l:match("^( *)_probe_cmd=")
    if ind then l = ind .. '_probe_cmd="true"' end
    old[#old + 1] = l
end
local oldh = {}
for _, l in ipairs(lines_of(HSRC)) do
    local ind = l:match("^( *)_probe_cmd=")
    if ind then l = ind .. '_probe_cmd="true"' end
    oldh[#oldh + 1] = l
end
local function pair(name, gtext, htext)
    fs.mkdir(S.rel .. "/" .. name)
    fs.write(S.rel .. "/" .. name .. "/check-credential-channel.sh", gtext)
    if htext then fs.write(S.rel .. "/" .. name .. "/credential-keyring-probes.sh", htext) end
    return W .. "/" .. name .. "/check-credential-channel.sh"
end
local OLD = pair("old", table.concat(old, "\n") .. "\n", table.concat(oldh, "\n") .. "\n")
D = scratch_repo("e")
g(D, "config", "credential.helper", "manager")
out = guard(D, { script = OLD })
T:arm("5 MUTATION: the pre-fix arm passes the incident shape (the suite has teeth)", out == "ok:gh-keyring", out)

-- ── 6. 876-exg2: OUR OWN PRE-PUSH HOOK REFUSING IS NOT A CREDENTIAL FAULT ──
-- A local bare remote (no network, no credential) and a pre-push hook that always refuses.
-- The default probe fails for a reason unrelated to authentication, as on a real host whose
-- gate stamp went stale. These arms leave the probe seam UNSET: the seam bypasses the
-- retry, and the whole defect lives on the default path.
local function with_remote(name, hook)
    local d, bare = W .. "/hookrepo-" .. name, W .. "/bare-" .. name .. ".git"
    T:must{ "git", "init", "-q", "--bare", bare, env = bus.env() }
    T:must{ "git", "init", "-q", "-b", "main", d, env = bus.env() }
    g(d, "config", "core.hooksPath", ".git/hooks")
    commit(d, "x")
    g(d, "remote", "add", "origin", bare)
    g(d, "push", "-q", "origin", "main")
    commit(d, "y")
    exe(d .. "/.git/hooks/pre-push", "#!/usr/bin/env bash\n" .. hook .. "\n")
    return d
end
D = with_remote("refuse", 'echo "✗ pre-push refused: the tree changed since ./build.sh --check last passed" >&2; exit 1')
out, rc, err = guard(D)
T:arm("6 hook refusal -> ok:...-hook-refused, NOT blocked:*, exit 0 (the skill hard-stops on non-zero)",
    out == "ok:gh-keyring-push-verified-hook-refused" and rc == 0, out .. " rc=" .. rc)
T:arm("6b the note names ./build.sh --check, not credential seeding", has(err, "build.sh --check"), err:sub(1, 300))
T:arm("6c no misleading credential remedy printed", not has(err, "credential-store --file"), err:sub(1, 300))

-- ── 7. NEGATIVE CONTROL: the true positive 860-g798 caught must survive. ───
-- When the push cannot authenticate at ALL, --no-verify does not rescue it.
D = with_remote("broken", "exit 0")
g(D, "remote", "set-url", "origin", W .. "/does-not-exist.git")
out, rc = guard(D)
T:arm("7 an unreachable remote is still blocked:* and exits non-zero (the retry rescues nothing real)", out:match("^blocked:") ~= nil and rc ~= 0, out .. " rc=" .. rc)

-- ── 8. MUTATION CONTROL: the PRE-876-exg2 guard must fail arm 6. ──────────
-- Strip the retry block (the awk the .sh used: from the marker line up to, not including,
-- the END-OF-PROBE-RETRIES line).
local function strip(marker)
    local o, skip = {}, false
    for _, l in ipairs(lines_of(HSRC)) do
        if has(l, marker) then skip = true end
        if skip and has(l, "# END-OF-PROBE-RETRIES") then skip = false end
        if not skip then o[#o + 1] = l end
    end
    return table.concat(o, "\n") .. "\n", #o
end
local pre, npre = strip("# ORDER 876-exg2.")
T:arm("8a PREMISE the 876-exg2 block was found and removed", npre < #lines_of(HSRC), "nothing stripped: the marker moved")
local PRE876 = pair("pre-876", GSRC, pre)
D = with_remote("mutation", "echo refused >&2; exit 1")
out = guard(D, { script = PRE876 })
T:arm("8 MUTATION: the pre-fix guard calls our own hook a credential fault (arm 6 has teeth)", out:match("^blocked:") ~= nil, out)

-- ── 8b. 886-qmdz: a BEHIND branch must not read as a credential fault. ─────
-- `git push origin HEAD` refuses a branch behind its remote as a non-fast-forward, AFTER
-- the credential authenticated. Start-Of-Cycle fetches before fast-forwarding, so this is
-- the most normal state a cycle enters the guard in. The hook is a no-op here.
local function behind_repo(name)
    local d, bare = W .. "/behindrepo-" .. name, W .. "/bare-behind-" .. name .. ".git"
    T:must{ "git", "init", "-q", "--bare", "-b", "main", bare, env = bus.env() }
    T:must{ "git", "init", "-q", "-b", "main", d, env = bus.env() }
    g(d, "config", "core.hooksPath", ".git/hooks")
    g(d, "remote", "add", "origin", bare)
    commit(d, "base"); g(d, "push", "-q", "origin", "main")
    commit(d, "ahead"); g(d, "push", "-q", "origin", "main")
    g(d, "reset", "-q", "--hard", "HEAD~1")
    exe(d .. "/.git/hooks/pre-push", "#!/usr/bin/env bash\nexit 0\n")
    return d
end
D = behind_repo("one")
T:arm("8b PREMISE a behind branch really is refused by the remote", g(D, "push", "--dry-run", "--no-verify", "origin", "HEAD").code ~= 0,
    "the fixture is not behind: arm 8b would pass vacuously")
out, rc, err = guard(D)
T:arm("8b behind branch -> ok:...-refstate-refused, NOT blocked:*, exit 0", out == "ok:gh-keyring-push-verified-refstate-refused" and rc == 0, out .. " rc=" .. rc)
T:arm("8b2 the note names the fast-forward remedy", has(err, "ff-only"), err:sub(1, 300))
T:arm("8b3 no misleading credential remedy printed for a ref-state refusal", not has(err, "credential-store --file"), err:sub(1, 300))

-- ── 8c. MUTATION CONTROL for 886-qmdz: the pre-fix guard must fail arm 8b. ──
local pre2, npre2 = strip("# ORDER 886-qmdz.")
T:arm("8c PREMISE the 886-qmdz block was found and removed", npre2 < #lines_of(HSRC), "nothing stripped: the marker moved")
local PRE886 = pair("pre-886", GSRC, pre2)
out = guard(behind_repo("two"), { script = PRE886 })
T:arm("8c MUTATION: the pre-fix guard calls a behind branch a credential fault (arm 8b has teeth)", out:match("^blocked:") ~= nil, out)

-- ═══ 892-aw9p: a correct verdict has a SHELF LIFE ══════════════════════
-- calmecacpilli 2026-08-25: the guard passed, two pushes succeeded, ~50 minutes later the
-- keyring token was invalid. The verdict was true when issued; the host was wedged anyway.

-- ── 10. reverify passes through a healthy channel unchanged. ─────────────────
D = with_remote("reverify_ok", "exit 0")
out, rc = guard(D, { mode = "reverify" })
T:arm("10 reverify on a healthy channel -> ok:*, exit 0", out:match("^ok:") ~= nil and rc == 0, out .. " rc=" .. rc)

-- ── 11. THE HEADLINE: a credential that DIED reads differently from one never there. ──
D = with_remote("reverify_died", "exit 0")
guard(D)
T:arm("11a a passing verdict records a stamp", (fs.read((D .. "/.git/tillandsias-credential-verified"):sub(#ROOT + 2)) or "") ~= "",
    "no stamp written on a pass: reverify cannot tell died from absent")
g(D, "remote", "set-url", "origin", W .. "/does-not-exist.git")
out, rc, err = guard(D, { mode = "reverify", bin = W .. "/bin-noauth" })
T:arm("11 a credential that DIED mid-cycle is named as such", out == "blocked:credential-expired-mid-cycle" and rc ~= 0, out .. " rc=" .. rc)
T:arm("11b the diagnosis states it worked and then stopped", has(err, "DIED DURING THIS CYCLE"), err:sub(1, 300))
-- 1497-ahmd: the remedy is the OPERATOR's re-seed, not `gh auth refresh` (1025-a896).
T:arm("11c the remedy names the operator's token re-seed", has(err, "tillandsias --github-login"), err:sub(1, 300))
T:arm("11d it points at the 872-c9nd salvage path instead of discarding work", has(err, "salvage-dirty-worktree"), err:sub(1, 300))

-- ── 12. NEGATIVE CONTROL: with NO prior pass, reverify must NOT claim expiry. ─
-- unknown: joined the accepted list with 1189-2ra5; the arm asserts only that a host which
-- never had a pass is not told it LOST one.
D = with_remote("reverify_never", "exit 0")
g(D, "remote", "set-url", "origin", W .. "/does-not-exist.git")
out, rc = guard(D, { mode = "reverify", bin = W .. "/bin-noauth" })
T:arm("12 no prior pass -> an ordinary verdict, not a false expiry",
    out ~= "blocked:credential-expired-mid-cycle" and (out:match("^blocked:") or out:match("^missing:") or out:match("^unknown:")) ~= nil, out .. " rc=" .. rc)

-- ── 13. The healthy path costs NO extra round trip per push. ─────────────────
-- 1083-gzqj: STRUCTURAL, not a count. reverify is a separate mode called ONCE, so every
-- probe invocation site belongs inside credential_channel_verdict(); a probe added to the
-- default path fails, a fourth added inside the function passes. Comment lines never count
-- (888-m75r). Declared vacuity floor: at least one site, or the pattern has rotted.
-- 2851-kzra moved the probe into scripts/credential-keyring-probes.sh, so the one claim is
-- now three: every push site is inside the helper's _ccc_push_probe; the guard carries
-- none; and the guard calls _ccc_push_probe only inside credential_channel_verdict().
local function extent(lines, opener)
    local a, b
    for i, l in ipairs(lines) do
        if not a and l == opener then a = i
        elseif a and not b and l:match("^}") then b = i end
    end
    return a, b
end
local function sites(lines)
    local out = {}
    for i, l in ipairs(lines) do
        local site = l:match("timeout [0-9]+ +git push %-%-dry%-run") or l:find("_probe_cmd=", 1, true)
        if site and not l:match("^%s*#") then out[#out + 1] = i end
    end
    return out
end
local GL, HL = lines_of(GSRC), lines_of(HSRC)
local ps, pe = extent(HL, "_ccc_push_probe() {")
local hs, hout = sites(HL), {}
for _, i in ipairs(hs) do if not (ps and pe and i > ps and i < pe) then hout[#hout + 1] = tostring(i) end end
T:arm("13 every push site is inside the helper's _ccc_push_probe()",
    ps and pe and #hs >= 1 and #hout == 0,
    "extent=" .. tostring(ps) .. "-" .. tostring(pe) .. " sites=" .. #hs .. " outside=" .. table.concat(hout, ","))
local gs = sites(GL)
T:arm("13b the guard itself carries no push site", #gs == 0, "guard lines " .. table.concat(gs, ","))
local fs_start, fs_end = extent(GL, "credential_channel_verdict() {")
local calls, outside = 0, {}
for i, l in ipairs(GL) do
    if l:find("_ccc_push_probe", 1, true) and not l:match("^%s*#") and not l:find("_ccc_push_probe() {", 1, true) then
        calls = calls + 1
        if not (fs_start and fs_end and i > fs_start and i < fs_end) then outside[#outside + 1] = tostring(i) end
    end
end
T:arm("13c the guard calls the probe only inside credential_channel_verdict(); the default path carries none",
    fs_start and fs_end and calls >= 1 and #outside == 0,
    "extent=" .. tostring(fs_start) .. "-" .. tostring(fs_end) .. " calls=" .. calls .. " outside=" .. table.concat(outside, ","))

-- 2851-kzra: a guard without its helper fails closed and says so.
local LONE = pair("lone", GSRC, nil)
out, rc, err = guard(D, { script = LONE })
T:arm("13d a guard whose helper is missing answers blocked:credential-guard-incomplete, exit 1, naming the file",
    out == "blocked:credential-guard-incomplete" and rc == 1 and has(err, "credential-keyring-probes.sh"), out .. " rc=" .. tostring(rc))

-- ═══ 894-scxy: name the layer that FAILED, not the one we OBSERVED ═════
-- gh prints "The token in keyring is invalid"; on pirria the keyring was healthy in every
-- component and GitHub answered 401. Three hosts diagnosed the wrong subsystem from that
-- string. All states below are driven by a stubbed gh and never extract a secret.
local function layer_case(name, apirc, apierr)
    local d, bin = W .. "/layer-" .. name, W .. "/layerbin-" .. name
    fs.mkdir(S.rel .. "/layerbin-" .. name)
    T:must{ "git", "init", "-q", "-b", "main", d, env = bus.env() }
    g(d, "config", "core.hooksPath", ".git/hooks")
    commit(d, "x")
    g(d, "remote", "add", "origin", W .. "/does-not-exist.git")  -- push always fails
    exe(bin .. "/gh", '#!/usr/bin/env bash\ncase "$1 ${2:-}" in\n    "auth status") echo "Logged in to github.com"; exit 0 ;;\n    "api user")    printf \'%s\\n\' \'' .. apierr .. '\' >&2; exit ' .. apirc .. ' ;;\nesac\nexit 0\n')
    exe(bin .. "/busctl", BUSCTL_OK)  -- a serving store by default
    return d, bin
end
local LD, LB

-- ── 14. DIRECTION ONE: healthy keyring, token REJECTED by GitHub. ────────────
LD, LB = layer_case("rejected", 1, "HTTP 401: Bad credentials")
out, rc, err = guard(LD, { bin = LB, home = W .. "/nohome-rejected" })
T:arm("14 healthy keyring + 401 -> names GitHub, not the keyring", out == "blocked:credential-rejected-by-github" and rc ~= 0, out .. " rc=" .. rc)
T:arm("14b the diagnosis says outright that the keyring is not the problem", has(err, "keyring is not the problem"), err:sub(1, 300))
-- PIN THE NEGATION, NOT THE ABSENCE OF THE WORD: a word-absence test fired on the warning
-- "Do NOT go looking at secret-service" itself.
T:arm("14c explicitly steers the reader AWAY from the secret store", has(err, "Do NOT go looking at secret-service"), err:sub(1, 300))
T:arm("14d prescribes no keyring action on a rejection", not err:lower():find("unlock", 1, true) and not err:lower():find("secret-tool", 1, true), err:sub(1, 300))

-- ── 15. DIRECTION TWO: the credential cannot be RETRIEVED at all. ────────────
-- No secret-service on the bus (headless/cron). Nothing was presented to GitHub.
LD, LB = layer_case("noservice", 1, "connection refused")
exe(LB .. "/busctl", '#!/usr/bin/env bash\n[ "${1:-}" = "--user" ] && [ "${2:-}" = "list" ] && { echo "org.freedesktop.DBus"; exit 0; }\nexit 1\n')
out, rc, err = guard(LD, { bin = LB, home = W .. "/nohome-noservice" })
T:arm("15 no secret-service on the bus -> unretrievable, not rejected", out == "blocked:credential-unretrievable-no-keyring-service", out .. " rc=" .. rc)
T:arm("15b names it a LOCAL retrieval failure", err:lower():find("local retrieval failure", 1, true) ~= nil, err:sub(1, 300))
T:arm("15c does not prescribe a token refresh for a retrieval failure", not err:lower():find("gh auth refresh", 1, true), err:sub(1, 300))

-- ── 16. DIRECTION TWO(b): the collection exists and is NOT PROBED. ──────────
-- 1265-8qr6: the guard no longer reads the Locked property (the real call aborts
-- gnome-keyring-daemon 50.0, which re-activates LOCKED). The cooperative stub is kept: if
-- the guard starts probing again it sees `b true`, answers the old verdict, and this reds.
LD, LB = layer_case("locked", 1, "connection refused")
exe(LB .. "/busctl", '#!/usr/bin/env bash\nif [ "${1:-}" = "--user" ] && [ "${2:-}" = "list" ]; then\n    echo "org.freedesktop.secrets"; exit 0\nfi\nif [ "${1:-}" = "--user" ] && [ "${2:-}" = "get-property" ]; then\n    echo "b true"; exit 0\nfi\nexit 1\n')
out, rc = guard(LD, { bin = LB, home = W .. "/nohome-locked" })
T:arm("16 unprobed collection -> unknown:secret-service-unprobed, and it FAILS CLOSED", out == "unknown:secret-service-unprobed" and rc ~= 0, out .. " rc=" .. rc)

-- ── 17. THE THIRD STATE: a PLAINTEXT token, no keyring at all. ──
-- An oauth_token key in ~/.config/gh/hosts.yml means keyring probes say nothing here.
LD, LB = layer_case("plaintext", 1, "HTTP 401: Bad credentials")
fs.mkdir(S.rel .. "/home-plaintext/.config/gh")
fs.write(S.rel .. "/home-plaintext/.config/gh/hosts.yml", "github.com:\n    oauth_token: REDACTED\n")
out, rc, err = guard(LD, { bin = LB, home = W .. "/home-plaintext" })
T:arm("17 plaintext fallback is its own state, not 'keyring healthy'", out == "blocked:credential-plaintext-token-rejected", out .. " rc=" .. rc)
T:arm("17b says outright that keyring probes are irrelevant here", err:lower():find("keyring probes say nothing", 1, true) ~= nil, err:sub(1, 300))

-- ── 18. NEGATIVE CONTROL: GitHub ACCEPTS the identity, only the push fails. ──
LD, LB = layer_case("accepted", 0, "")
out, rc, err = guard(LD, { bin = LB, home = W .. "/nohome-accepted" })
T:arm("18 GitHub accepts but push refused -> names the push", out == "blocked:credential-accepted-but-push-refused", out .. " rc=" .. rc)
T:arm("18b rules out BOTH previously-conflated causes explicitly", err:lower():find("neither a keyring fault nor a dead token", 1, true) ~= nil, err:sub(1, 300))

-- ── 19. SECURITY: no arm above ever materialises a secret. ───────────────────
local st = {}
for i, l in ipairs(GL) do if has(l, "secret-tool") and not l:match("^%s*#") then st[#st + 1] = i .. ":" .. l end end
T:arm("19 the guard never calls secret-tool (discrimination is via gh api user)", #st == 0, table.concat(st, " | "))

-- ── 20 / 9. Every verdict is a single pinned token (litmus:credential-channel-check-shape). ──
local function grammar(v)
    return v:match("^ok:[a-z0-9%-]+$") or v:match("^blocked:[a-z0-9%-]+$") or v == "missing:no-credential-channel"
end
local badv = {}
for _, v in ipairs{ "blocked:credential-rejected-by-github", "blocked:credential-unretrievable-no-keyring-service",
                    "blocked:credential-unretrievable-keyring-locked", "blocked:credential-plaintext-token-rejected",
                    "blocked:credential-accepted-but-push-refused", "ok:gh-keyring-push-verified-hook-refused" } do
    if not grammar(v) then badv[#badv + 1] = v end
end
T:arm("20 the 894-scxy verdicts and the hook-refused verdict match the pinned grammar", #badv == 0, table.concat(badv, ", "))

-- ── 10 (778-hb3x). An error verdict SAYS WHICH ERROR. ──────────────────
-- An unseeded mirror and a dead network used to produce identical text. The two functions
-- are extracted from the guard (it ends in a standalone block, so it cannot be sourced) and
-- the extraction is proved non-empty BEFORE any arm reads a verdict from it.
local function extract(name)
    local o, on = {}, false
    for _, l in ipairs(GL) do
        if l:match("^" .. name:gsub("_", "%%_") .. "%(%) {") then on = true end
        if on then o[#o + 1] = l end
        if on and l:match("^}") then break end
    end
    return table.concat(o, "\n")
end
local FNS = extract("_ccc_timeout") .. "\n" .. extract("forge_upstream_auth_verdict") .. "\n"
T:arm("778-hb3x PREMISE the verdict functions were extracted from the guard",
    has(FNS, "_ccc_timeout()") and has(FNS, "forge_upstream_auth_verdict()"), "the arms below would be vacuous")
fs.write(S.rel .. "/fns.sh", FNS)
local now = tostring(time.now_ms() // 1000)
for i, c in ipairs{
    { "error/no-local-heads/" .. now, "NO LOCAL HEADS", "no-local-heads names the unseeded mirror" },
    { "error/transport/" .. now, "network or transport failure", "transport still reads as a transport failure" },
    { "error/" .. now, "network/transport failure?", "a reasonless error keeps the legacy wording" } } do
    local src = W .. "/auth-src-" .. i
    T:must{ "git", "init", "-q", "--bare", src, env = bus.env() }
    local blob = text.trim(proc.run{ argv = { "git", "-C", src, "hash-object", "-w", "--stdin" }, stdin = "", env = bus.env(), timeout_ms = 30000 }.stdout or "")
    g(src, "update-ref", "refs/tillandsias/upstream-auth/" .. c[1], blob)
    local r = shell.run("credential-channel-auth-verdict", '. "$1"\nset +e\nforge_upstream_auth_verdict "$2" 2>&1\n',
        { args = { W .. "/fns.sh", src }, strict = false, env = bus.env(), timeout_ms = 60000 })
    local msg = (r.stdout or "") .. (r.stderr or "")
    T:arm("778-hb3x " .. c[3], has(msg, c[2]), msg:gsub("\n", " "):sub(1, 160))
    -- The VERDICT TOKEN must not move: consumers branch on it.
    T:arm("778-hb3x the verdict token is unchanged for " .. c[1], has(msg, "blocked:upstream-auth-error"), msg:gsub("\n", " "):sub(1, 160))
end

-- ── 2244-crgd: THE GUARD BITES. An empty scratch path, or the real checkout, is refused
-- before git runs. The probe is READ-ONLY (rev-parse --git-dir): this arm used to call
-- `remote set-url origin` on both, so a BROKEN guard made the test itself rewrite the
-- host's origin. A mutant with g()'s refusal removed did exactly that on yoga 2026-12-11.
-- Now a broken guard only reads, and the origin comparison still names the damage if
-- anything else ever writes.
local before = text.trim(proc.run{ argv = { "git", "-C", ROOT, "remote", "get-url", "origin" }, timeout_ms = 30000 }.stdout or "")
local e1 = pcall(g, "", "rev-parse", "--git-dir")
local e2 = pcall(g, ROOT, "rev-parse", "--git-dir")
local after = text.trim(proc.run{ argv = { "git", "-C", ROOT, "remote", "get-url", "origin" }, timeout_ms = 30000 }.stdout or "")
T:arm("2244-crgd an empty or real-checkout scratch target is refused, and the real origin is untouched",
    not e1 and not e2 and before == after, "empty-ok=" .. tostring(e1) .. " real-ok=" .. tostring(e2) .. " [" .. before .. "] -> [" .. after .. "]")

T:finish()
