#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1118-zvai, order:972-a8vh, spec:enclave-network
--
-- test-enclave-network-internal-discovery.lua — does the enclave guard's repo-wide
-- discovery find the launchers it must, and stay silent about the ones it must not?
-- Ported from scripts/test-enclave-network-internal-discovery.sh; same ten cases, same
-- PASS line (litmus:unreferenced-guard-fixtures-run matches it).
--
-- HERMETIC. Every case builds a throwaway git repo in kit scratch and runs the guard in
-- `source` mode against it. Nothing reads or writes the real checkout, nothing calls podman.
--
-- WHY THESE CASES. The guard replaced a hardcoded three-file list with a sweep. A list
-- misses things; a sweep ACCUSES things. Both directions are tested: cases 1 and 7 must
-- catch, 2-6 and 8 must not accuse, 9 pins that an empty sweep refuses, 10 that the ok
-- verdict carries its scope.
--
-- THE UNISOLATED VERB IS ASSEMBLED, never written literally: a repo-wide sweep reads
-- fixtures too, and a literal unisolated create is indistinguishable from a launcher.
--
-- Usage: tillandsias-plan script run scripts/lua/test-enclave-network-internal-discovery.lua
-- Verdict: PASS: enclave network discovery (n/n) + ok:enclave-network-internal-discovery:<n>
--        | FAIL: enclave network discovery (p passed, f failed) + violation:...:<f>

local fixture = require "common.fixture"
local T = fixture.new("enclave-network-internal-discovery")
local ROOT = fixture.repo_root()
local GUARD = ROOT .. "/scripts/lua/check-enclave-network-internal.lua"
if not fs.exists("scripts/lua/check-enclave-network-internal.lua") then T:refuse("guard-missing", GUARD) end
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "no plan binary to run the guard") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end

local pass, fail = 0, 0
local function ok(s) pass = pass + 1; out.line("  ok   " .. s) end
local function bad(s, want, got)
    fail = fail + 1
    out.line("  FAIL " .. s); out.line("     expected: " .. want); out.line("     actual:   " .. got)
end

local CREATE = "create"
local function mkrepo(bare)
    local d = T:scratch()
    T:must{ "git", "init", "-q", d.abs }
    if not bare then
        fs.mkdir(d.rel .. "/scripts"); fs.mkdir(d.rel .. "/crates/x/src")
        -- one *.sh and one *.rs, or the guard's empty-discovery refusal fires everywhere
        fs.write(d.rel .. "/scripts/placeholder.sh", "#!/usr/bin/env bash\necho placeholder\n")
        fs.write(d.rel .. "/crates/x/src/placeholder.rs", "fn placeholder() {}\n")
    end
    return d
end
local function put(d, rel, body)
    fs.write(d.rel .. "/" .. rel, body)
end
local function guard(d)
    T:run{ "git", "-C", d.abs, "add", "-A" }
    local r = T:run{ PLAN, "script", "run", GUARD, "--", "source", cwd = d.abs, env_unset = { "TILLANDSIAS_ENCLAVE_NET" } }
    local last = ""
    for _, l in ipairs(text.lines((r.stdout or "") .. (r.stderr or ""))) do if l ~= "" then last = l end end
    return last, r.code
end
local function expect_ok(name, d, prefix)
    local v = guard(d)
    if v:find("^" .. (prefix or "ok:")) then ok(name) else bad(name, prefix and (prefix .. "…") or "ok:…", v) end
end

-- 1 MUST CATCH: a shell launcher that creates the enclave net unisolated
local d = mkrepo()
put(d, "scripts/bad-launcher.sh", "#!/usr/bin/env bash\nENCLAVE_NET=\"tillandsias-enclave\"\npodman network " .. CREATE
    .. " --driver bridge --subnet \"10.0.42.0/24\" \"$ENCLAVE_NET\"\n")
local v, rc = guard(d)
if v:find("^drift:launcher%-omits%-internal:") and v:find("bad-launcher.sh", 1, true) then ok("1 names an unisolated shell launcher")
else bad("1 names an unisolated shell launcher", "drift naming bad-launcher.sh", v) end
if rc ~= 1 then bad("1 exits 1 on drift", "1", tostring(rc)) end

-- 2 MUST NOT ACCUSE: the same launcher, compliant
d = mkrepo()
put(d, "scripts/good-launcher.sh", "#!/usr/bin/env bash\nENCLAVE_NET=\"tillandsias-enclave\"\npodman network " .. CREATE
    .. " --driver bridge --internal --subnet \"10.0.42.0/24\" \"$ENCLAVE_NET\"\n")
expect_ok("2 a compliant launcher is clean", d, "ok:enclave%-network%-internal:source")

-- 3 MUST NOT ACCUSE: a compliant create split across continuations
d = mkrepo()
put(d, "scripts/multiline.sh", "#!/usr/bin/env bash\nENCLAVE_NET=\"tillandsias-enclave\"\npodman network " .. CREATE
    .. " \\\n    --driver bridge \\\n    --internal \\\n    --subnet \"10.0.42.0/24\" \\\n    \"$ENCLAVE_NET\"\n")
expect_ok("3 a folded multi-line compliant create is clean", d)

-- 4 MUST NOT ACCUSE: a COMMENT quoting a non-compliant example
d = mkrepo()
put(d, "scripts/commented.sh", "#!/usr/bin/env bash\n# Historically this said:\n#     podman network " .. CREATE
    .. " tillandsias-enclave\n# which was wrong; it now reads:\npodman network " .. CREATE .. " --internal tillandsias-enclave\n")
expect_ok("4 a commented-out bad example is not an offence", d)

-- 5 MUST NOT ACCUSE: the verb as DATA, with no podman on the line
d = mkrepo()
put(d, "scripts/data.sh", "#!/usr/bin/env bash\nfor verb in \"network " .. CREATE
    .. " tillandsias-enclave\" \"compose up -d\"; do\n    echo \"$verb\"\ndone\n")
expect_ok("5 the verb as a data string is not an invocation", d)

-- 6 MUST NOT ACCUSE: a non-enclave network created without --internal
d = mkrepo()
put(d, "scripts/other-net.sh", "#!/usr/bin/env bash\npodman network " .. CREATE .. " --driver bridge some-unrelated-testing-net\n")
expect_ok("6 an unrelated network is out of scope, not an offence", d)

-- 7 MUST CATCH: a Rust arg-builder with no --internal
d = mkrepo()
put(d, "crates/x/src/net.rs", "fn args() -> Vec<String> {\n    vec![\"network\".into(), \"" .. CREATE
    .. "\".into(), \"tillandsias-enclave\".into()]\n}\n")
v = guard(d)
if v:find("^drift:launcher%-omits%-internal:") and v:find("net.rs", 1, true) then ok("7 names a Rust arg-builder missing the flag")
else bad("7 names a Rust arg-builder missing the flag", "drift naming net.rs", v) end

-- 8 MUST NOT ACCUSE: Rust prose that merely says "network" (the logging regression)
d = mkrepo()
put(d, "crates/x/src/logging.rs", "fn emit() {\n    let field = \"network\";\n    log(field, \"network " .. CREATE .. "d\");\n}\n")
expect_ok("8 a log field named network is not an arg-builder", d)

-- 9 AN EMPTY SWEEP IS A REFUSAL, NOT A PASS
d = mkrepo(true)
v, rc = guard(d)
if v:find("^unavailable:source%-discovery%-empty%-") then ok("9 an empty sweep refuses rather than passing")
else bad("9 an empty sweep refuses rather than passing", "unavailable:source-discovery-empty-…", v) end
if rc ~= 2 then bad("9 an empty sweep exits 2", "2", tostring(rc)) end

-- 10 THE VERDICT CARRIES ITS OWN SCOPE
d = mkrepo()
v = guard(d)
if v:find("rust=file-scoped", 1, true) and v:find("declined=docs", (v:find("rust=file-scoped", 1, true) or 1), true) then
    ok("10 the ok verdict declares its sweep and its limits")
else bad("10 the ok verdict declares its sweep and its limits", "scope carrying rust=file-scoped,declined=docs", v) end

T:cleanup()
out.line("")
if fail == 0 then
    out.line("PASS: enclave network discovery (" .. pass .. "/" .. pass .. ")")
    verdict.emit("ok:enclave-network-internal-discovery:" .. pass, 0)
end
out.line("FAIL: enclave network discovery (" .. pass .. " passed, " .. fail .. " failed)")
verdict.emit("violation:enclave-network-internal-discovery:" .. fail, 1)
