#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2787-j53e, spec:ci-release
-- inputs: .github/workflows/release.yml lib/lua/common/ crates/tillandsias-plan/
-- @env PATH
--
-- test-release-cosign-sign-retry.lua — every cosign sign-blob in the release
-- workflow goes through one bounded retry that fails closed (2787-j53e). Run
-- 48747881571 (v56.12.11.1) built and died at "Sign artifacts with Cosign
-- bundles" on one failed POST to rekor.sigstore.dev: one transient error cost
-- the day's only cloud build. Nothing here triggers an Actions run: the
-- function is lifted out of release.yml and driven against a stub cosign.
--
--   1 SHAPE      six steps define cosign_sign_retry, every copy byte-identical
--   2 NO BARE    no `cosign sign-blob` outside the function
--   3 CALLS      six call sites, each `|| exit 1`, each after its step's definition
--   4 BOUNDED    the default backoff gives >= 3 attempts and sums to 60..300 s
--   5 RECOVERS   two failures then a success -> rc 0, three calls, bundle written
--   6 CLOSED     always failing -> rc 1, five calls, ::error:: named, no bundle
--   7 STDIN      cosign gets /dev/null, never the caller's `while read` list
--   8 MUTANT     fail-open (return 0 after the last attempt) is caught by arm 6
--   9 MUTANT     no retry (one attempt) is caught by arm 5
--
-- GRAMMAR ok:release-cosign-sign-retry:<n> arms | violation:release-cosign-sign-retry:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("release-cosign-sign-retry")
local WF = ".github/workflows/release.yml"
local src = fs.read(WF) or ""
local lines = text.lines(src)
local PATH = env.get("PATH") or "/usr/bin:/bin"

-- 1 every definition, as text
local defs, def_lines, cur = {}, {}, nil
for i, l in ipairs(lines) do
    if l == "          cosign_sign_retry() { # <bundle> <artifact>" then cur = { l }; def_lines[#def_lines + 1] = i
    elseif cur then
        cur[#cur + 1] = l
        if l == "          }" then defs[#defs + 1] = table.concat(cur, "\n"); cur = nil end
    end
end
local same = #defs > 0
for _, d in ipairs(defs) do if d ~= defs[1] then same = false end end
T:arm("1 SHAPE six steps define cosign_sign_retry, every copy byte-identical",
    #defs == 6 and same, "definitions=" .. #defs .. " identical=" .. tostring(same))

-- 2 no bare sign-blob outside the function body
local bare = {}
for i, l in ipairs(lines) do
    if l:find("cosign sign-blob", 1, true) and not l:find('cosign sign-blob --yes --bundle "$1" "$2" </dev/null && return 0', 1, true)
        and not l:find("echo \"::", 1, true) and not l:match("^%s*#") then bare[#bare + 1] = tostring(i) end
end
T:arm("2 NO BARE no cosign sign-blob outside the retry function", #bare == 0, "bare at lines " .. table.concat(bare, ","))

-- 3 calls: each `|| exit 1`, each after a definition in its own step
local calls, bad = 0, {}
for i, l in ipairs(lines) do
    if l:match('^%s*cosign_sign_retry "') then
        calls = calls + 1
        if not l:find("|| exit 1", 1, true) then bad[#bad + 1] = i .. ":no-exit" end
        local run, def = 0, 0
        for j = i - 1, 1, -1 do
            if def == 0 and lines[j] == "          cosign_sign_retry() { # <bundle> <artifact>" then def = j end
            if lines[j]:match("^        run: |$") then run = j; break end
        end
        if def == 0 or def < run then bad[#bad + 1] = i .. ":undefined-in-step" end
    end
end
T:arm("3 CALLS six call sites, each || exit 1, each after its step's definition",
    calls == 6 and #bad == 0, "calls=" .. calls .. " bad=" .. table.concat(bad, ","))

-- 4 bounded default
local dflt = (defs[1] or ""):match("COSIGN_RETRY_DELAYS:%-([%d ]+)}") or ""
local sum, n = 0, 0
for d in dflt:gmatch("%d+") do sum = sum + tonumber(d); n = n + 1 end
T:arm("4 BOUNDED default backoff gives >= 3 attempts and sums to 60..300 s",
    n + 1 >= 3 and sum >= 60 and sum <= 300, "delays='" .. dflt .. "' attempts=" .. (n + 1) .. " sum=" .. sum)

-- behaviour: the function dedented into a file, a driver, a stub cosign
local W = T:scratch("cosign")
local function body(def)
    local out = {}
    for _, l in ipairs(text.lines(def)) do out[#out + 1] = (l:gsub("^          ", "")) end
    return table.concat(out, "\n") .. "\n"
end
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/bin/cosign", table.concat({
    "#!/usr/bin/env bash",
    'd="$STUB_DIR"; n=$(( $(cat "$d/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$d/count"',
    'cat >> "$d/stdin"',
    'if [ "$n" -le "${STUB_FAILS:-0}" ]; then echo "Error: POST https://rekor.sigstore.dev/api/v1/log/entries: 502" >&2; exit 1; fi',
    'bundle=""; while [ $# -gt 0 ]; do [ "$1" = "--bundle" ] && bundle="$2"; shift; done',
    'echo signed > "$bundle"',
}, "\n") .. "\n")
T:must{ "chmod", "+x", W.abs .. "/bin/cosign" }

local function drive(fnsrc, fails, tag)
    local D = T:scratch(tag)
    fs.write(D.rel .. "/fn.sh", fnsrc)
    fs.write(D.rel .. "/driver.sh", '. "$1"\ncosign_sign_retry "$2" "$3" || exit 1\necho driver-ok\n')
    fs.write(D.rel .. "/artifact", "payload\n")
    -- native-argv: release.yml's signing steps are bash on every runner (Linux, macOS, Windows Git Bash)
    local r = T:run{ "bash", D.abs .. "/driver.sh", D.abs .. "/fn.sh", D.abs .. "/artifact.cosign.bundle", D.abs .. "/artifact",
        env = { PATH = W.abs .. "/bin:" .. PATH, STUB_DIR = D.abs, STUB_FAILS = tostring(fails), COSIGN_RETRY_DELAYS = "0 0 0 0" },
        stdin = "list-line-1\nlist-line-2\n", timeout_ms = 60000 }
    local count = tonumber(text.trim(fs.read(D.rel .. "/count") or "0")) or 0
    return r.code, (r.stdout or "") .. (r.stderr or ""), count, fs.exists(D.rel .. "/artifact.cosign.bundle"),
        fs.exists(D.rel .. "/stdin") and (fs.read(D.rel .. "/stdin") or "") or ""
end

local FN = body(defs[1] or "")
local c5, o5, n5, b5, in5 = drive(FN, 2, "recovers")
T:arm("5 RECOVERS two failures then a success -> rc 0, three calls, bundle written",
    c5 == 0 and n5 == 3 and b5 and o5:find("driver-ok", 1, true) ~= nil and o5:find("::warning::", 1, true) ~= nil,
    "rc=" .. tostring(c5) .. " calls=" .. n5 .. " out=" .. o5:sub(1, 400))
local c6, o6, n6, b6 = drive(FN, 999, "closed")
T:arm("6 CLOSED always failing -> rc 1, five calls, ::error:: named, no bundle",
    c6 == 1 and n6 == 5 and not b6 and o6:find("::error::cosign sign-blob", 1, true) ~= nil and not o6:find("driver-ok", 1, true),
    "rc=" .. tostring(c6) .. " calls=" .. n6 .. " bundle=" .. tostring(b6) .. " out=" .. o6:sub(1, 400))
T:arm("7 STDIN cosign reads /dev/null, never the caller's while-read list", in5 == "", "cosign read: " .. in5)

local open, k8 = FN:gsub("\n  return 1\n}", "\n  return 0\n}")
local c8 = drive(open, 999, "mutant-open")
T:arm("8 MUTANT fail-open is caught (always failing would pass)", k8 == 1 and c8 == 0, "replaced=" .. k8 .. " rc=" .. tostring(c8))
local once, k9 = FN:gsub("for d in %${COSIGN_RETRY_DELAYS:%-[%d ]+} stop; do", "for d in stop; do")
local c9 = drive(once, 2, "mutant-once")
T:arm("9 MUTANT no retry is caught (two failures would fail the build)", k9 == 1 and c9 ~= 0, "replaced=" .. k9 .. " rc=" .. tostring(c9))

T:finish()
