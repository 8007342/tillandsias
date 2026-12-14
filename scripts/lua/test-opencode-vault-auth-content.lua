#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:default-image, spec:tillandsias-vault, spec:podman-secrets-integration, order:431, order:1787-i2ir, order:2756-ktwv
-- @env PATH HOME TILLANDSIAS_FORGE_OPENCODE_BIN
--
-- test-opencode-vault-auth-content.lua — OpenCode consumes a Vault-derived
-- OPENCODE_AUTH_CONTENT document while auth.json stays absent (order 431).
-- Ported from scripts/test-opencode-vault-auth-content.sh (2756-ktwv,
-- shell-to-lua): Lua owns the setup, the stubs, the source-shape and JSON
-- checks and the binary choice; bash runs ONLY the lib-common functions under
-- test, one short `bash -s` per arm, because those functions are bash.
--
-- The functions are extracted from images/default/lib-common.sh by name,
-- `name() {` through the first column-0 `}`, never by sourcing the whole lib
-- (that would run forge-container setup on the build host). The two
-- render-contract functions come along because harness_probe() calls
-- opencode_render_contract_cached: a function extracted without its callees
-- loads fine and dies at "command not found" when that branch runs.
--
-- ARMS
--   1 LOAD       the three subject functions are defined after extraction.
--   2 SHAPE      the Gemini value reaches jq over stdin (`jq -Rsc`), never
--                through `--arg` (which would put it in jq's argv).
--   3 FREE       credential-absent: ambient non-Vault content is discarded and
--                an empty stale auth.json is removed.
--   4 VAULT      the Vault Gemini key becomes exactly {"google":{"type":"api",
--                "key":<key>}}, ambient content does not win, no auth.json.
--   5 PROBE-      NEGATIVE CONTROL (1787-i2ir): a binary that IGNORES
--                OPENCODE_AUTH_CONTENT (Homebrew opencode 2.0.25's answer) is
--                refused by opencode_auth_contract_ok...
--   6 PROBE+     ...and one that honours it (npm opencode-ai 1.19.3's) passes.
--   7 INSTALLED  the opencode a FORGE runs (TILLANDSIAS_FORGE_OPENCODE_BIN, or a
--                PATH opencode inside an npm opencode-ai package) passes both
--                probes and persists no credential; any other is a named skip.
--   8-9 MUTANT   a lib whose free lane keeps ambient content fails arm 3's
--                check; one assembling the record with `--arg` fails arm 2's.
--   10 PARITY    the pre-port .sh (read from the parent of the commit that
--                deleted it) passes on this tree exactly when this file does.
--
-- Usage: tillandsias-plan script run scripts/lua/test-opencode-vault-auth-content.lua
-- Success line: ok:opencode-vault-auth-content:<n> arms (the litmus keys on it).

local fixture = require "common.fixture"
local T = fixture.new("opencode-vault-auth-content")
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the functions under test are bash)") end
if not fixture.which("jq") then T:skip("no-jq (prepare_opencode_vault_auth assembles the record with jq)") end

local lib_src = fs.read(LIB)
local FUNCS = { "opencode_auth_file_path", "opencode_remove_stale_auth_file", "prepare_opencode_vault_auth",
    "opencode_auth_contract_ok", "opencode_actual_auth_ok", "harness_contract_help_cmd", "harness_contract_flags",
    "harness_contract_ok", "harness_probe", "opencode_render_contract_ok", "opencode_render_contract_cached" }
local function extract(src, name)
    local out_, inside = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not inside and l:sub(1, #name + 2) == name .. "()" then inside = true end
        if inside then
            out_[#out_ + 1] = l
            if l == "}" then break end
        end
    end
    return table.concat(out_, "\n")
end
local function functions_of(src)
    local parts = { 'trace_lifecycle() { TRACE_LOG="${TRACE_LOG:-} $*"; }' }
    for _, n in ipairs(FUNCS) do parts[#parts + 1] = extract(src, n) end
    return table.concat(parts, "\n")
end

local W = T:scratch("work")
local home, data, state, bin, stub = W.abs .. "/home", W.abs .. "/data", W.abs .. "/state", W.abs .. "/bin", W.abs .. "/stub"
for _, d in ipairs({ "/home", "/data", "/data/opencode", "/state", "/bin", "/stub" }) do fs.mkdir(W.rel .. d) end
local function x(rel_path, body)
    fs.write(W.rel .. rel_path, body)
    T:run{ "chmod", "+x", W.abs .. rel_path }
end

-- Generated per run: no credential literal lives in this committed fixture.
local KEY = "runtime-gemini-" .. tostring(time.now_ms()) .. "-" .. tostring(math.random(100000, 999999))
fs.write(W.rel .. "/gemini-key", KEY) -- read by the stub: a credential-shaped env name never reaches a child (2029-39bt)
x("/bin/vault-cli.sh", '#!/usr/bin/env bash\n[ "$*" = "read -field=key secret/gemini/api-key" ] || exit 64\ncat "$(dirname "$0")/../gemini-key"\n')
x("/stub/opencode-ignores", '#!/usr/bin/env bash\n[ "$*" = "auth list" ] || exit 64\necho "No authenticated integrations"\n')
x("/stub/opencode-honours", table.concat({ '#!/usr/bin/env bash', '[ "$*" = "auth list" ] || exit 64',
    'name="${OPENCODE_AUTH_CONTENT:-}"; name="${name#\\{\\"}"; name="${name%%\\"*}"',
    'case "${OPENCODE_AUTH_CONTENT:-}" in "{\\"$name\\":"*) ;; *) name="" ;; esac',
    '[ -n "$name" ] || { echo "No authenticated integrations"; exit 0; }',
    "printf '%s\\n' \"●  $name api\" \"└  1 credentials\"", "" }, "\n"))

-- One bash run: the extracted functions, then `body`. The env is built here,
-- never inherited, so the host's own OPENCODE_* cannot leak into an arm.
local function bash(funcs, body, extra)
    local e = { PATH = bin .. ":" .. (env.get("PATH") or "/usr/bin:/bin"), HOME = home,
        XDG_DATA_HOME = data, XDG_STATE_HOME = state, LC_ALL = "C" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 60000, env = e, stdin = funcs .. "\n" .. body .. "\n" }
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end
local AUTH = W.rel .. "/data/opencode/auth.json"
local LIVE = functions_of(lib_src)

-- 1 LOAD
local o1 = bash(LIVE, "for f in prepare_opencode_vault_auth opencode_auth_contract_ok opencode_actual_auth_ok; do declare -F \"$f\" >/dev/null || echo \"missing:$f\"; done; echo loaded")
T:arm("1 LOAD the three subject functions are defined after extraction", o1 == "loaded", o1)

-- 2 SHAPE
local function shape_ok(src)
    local body = extract(src, "prepare_opencode_vault_auth")
    return body:find("jq -Rsc", 1, true) ~= nil and not text.is_match(body, [[jq .*--arg .*gemini]])
end
T:arm("2 SHAPE the Gemini value reaches jq over stdin (jq -Rsc), never --arg", shape_ok(lib_src), "prepare body fails the shape")

-- 3 FREE
local function free_lane(funcs)
    fs.write(AUTH, "")
    local o, rc = bash(funcs, 'prepare_opencode_vault_auth || { echo prepare-failed; exit 0; }; echo "kept=${OPENCODE_AUTH_CONTENT+x}"',
        { OPENCODE_AUTH_CONTENT = "ambient-" .. tostring(time.now_ms()) })
    return o, rc, fs.exists(AUTH)
end
local o3, rc3, stale3 = free_lane(LIVE)
T:arm("3 FREE the credential-free lane drops ambient content and removes the stale auth.json",
    rc3 == 0 and o3 == "kept=" and not stale3, "rc=" .. tostring(rc3) .. " out=" .. o3 .. " auth.json=" .. tostring(stale3))

-- 4 VAULT
local o4, rc4 = bash(LIVE, "prepare_opencode_vault_auth || { echo prepare-failed; exit 0; }; printf '%s' \"$OPENCODE_AUTH_CONTENT\"",
    { TILLANDSIAS_OPENCODE_AUTH_EXPECTED = "1", OPENCODE_AUTH_CONTENT = "ambient-must-not-win" })
local okj, doc = pcall(json.parse, o4)
local nkeys = 0
if okj and type(doc) == "table" then for _ in pairs(doc) do nkeys = nkeys + 1 end end
T:arm("4 VAULT the Vault key becomes exactly the google api record; ambient content loses; no auth.json",
    rc4 == 0 and okj and nkeys == 1 and type(doc.google) == "table" and doc.google.type == "api"
        and doc.google.key == KEY and (function() local n = 0 for _ in pairs(doc.google) do n = n + 1 end return n end)() == 2
        and not fs.exists(AUTH),
    "rc=" .. tostring(rc4) .. " doc-parsed=" .. tostring(okj) .. " keys=" .. nkeys)

-- 5-6 PROBE controls
local o5 = bash(LIVE, 'if opencode_auth_contract_ok "' .. stub .. '/opencode-ignores"; then echo accepted; else echo refused; fi')
T:arm("5 PROBE- the contract probe refuses an opencode that ignores OPENCODE_AUTH_CONTENT", o5 == "refused", o5)
local o6 = bash(LIVE, 'if opencode_auth_contract_ok "' .. stub .. '/opencode-honours"; then echo accepted; else echo refused; fi')
T:arm("6 PROBE+ the contract probe accepts an opencode that honours OPENCODE_AUTH_CONTENT", o6 == "accepted", o6)

-- 7 INSTALLED: only the opencode a forge runs (npm opencode-ai) is judged.
local forge_bin = env.get("TILLANDSIAS_FORGE_OPENCODE_BIN") or ""
local real, why = "", ""
if forge_bin ~= "" then
    real = forge_bin
else
    local p = fixture.which("opencode")
    if p then
        local rp = text.trim(T:run{ "readlink", "-f", p }.stdout or "")
        if rp:find("/node_modules/opencode-ai/", 1, true) then real = p
        else why = "PATH opencode " .. p .. " resolves to " .. rp .. ", not an npm opencode-ai package; forges install opencode-ai from npm (set TILLANDSIAS_FORGE_OPENCODE_BIN to judge one)" end
    else
        why = "no forge OpenCode (npm opencode-ai) on this host"
    end
end
if real ~= "" then
    local o7 = bash(LIVE, table.concat({
        "prepare_opencode_vault_auth || { echo prepare-failed; exit 0; }",
        'opencode_auth_contract_ok "' .. real .. '" || { echo contract-refused; exit 0; }',
        'opencode_actual_auth_ok "' .. real .. '" || { echo actual-refused; exit 0; }',
        "echo both-ok" }, "\n"), { TILLANDSIAS_OPENCODE_AUTH_EXPECTED = "1" })
    local leak = T:run{ "grep", "-R", "-a", "-l", "-F", "-e", KEY, data, state }
    T:arm("7 INSTALLED the forge opencode passes both probes and persists no credential (" .. real .. ")",
        o7 == "both-ok" and leak.code ~= 0 and not fs.exists(AUTH), "out=" .. o7 .. " leaked-into=" .. text.trim(leak.stdout or ""))
elseif forge_bin ~= "" then
    T:arm("7 INSTALLED TILLANDSIAS_FORGE_OPENCODE_BIN is executable", false, forge_bin)
else
    out.line("skip: 7 INSTALLED " .. why .. "; hermetic contract coverage continues")
end

-- 8-9 MUTANTS: each check above can fail.
local keeps = lib_src:gsub("        # Never honor an ambient, non%-Vault credential%.\n        unset OPENCODE_AUTH_CONTENT\n", "", 1)
if keeps == lib_src then
    T:arm("8 MUTANT premise: the free-lane unset was found to remove", false, "anchor moved in " .. LIB)
else
    local o8, _, _ = free_lane(functions_of(keeps))
    T:arm("8 MUTANT a free lane that keeps ambient content fails arm 3's check", o8 ~= "kept=", o8)
end
local argv_leak = lib_src:gsub("jq %-Rsc '{google:{type:\"api\",key:%.}}'", "jq -nc --arg gemini \"$gemini_key\" '{google:{type:\"api\",key:$gemini}}'", 1)
if argv_leak == lib_src then
    T:arm("9 MUTANT premise: the jq -Rsc assembly was found to rewrite", false, "anchor moved in " .. LIB)
else
    T:arm("9 MUTANT a record assembled with jq --arg fails arm 2's check", not shape_ok(argv_leak), "shape still ok")
end

-- 10 PARITY with the pre-port .sh, read from the parent of the deleting commit.
local SH_REL = "scripts/test-opencode-vault-auth-content.sh"
local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
if del == "" then
    out.line("skip: 10 PARITY no commit deletes " .. SH_REL .. " yet")
else
    local old = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if old.code ~= 0 then
        out.line("skip: 10 PARITY cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^ (shallow clone?)")
    else
        -- It resolves the lib as <its dir>/../images/default/lib-common.sh, so
        -- it runs from a scratch tree of that shape (never the checkout:
        -- check-checkout-writers), beside a copy of THIS tree's lib.
        local P = T:scratch("parity")
        for _, d in ipairs({ "/scripts", "/images", "/images/default" }) do fs.mkdir(P.rel .. d) end
        fs.write(P.rel .. "/scripts/test-opencode-vault-auth-content.sh", old.stdout)
        fs.write(P.rel .. "/images/default/lib-common.sh", lib_src)
        local r = T:run{ SH, P.abs .. "/scripts/test-opencode-vault-auth-content.sh", cwd = P.abs, timeout_ms = 120000,
            env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = home } }
        local sh_pass = r.code == 0 and (r.stdout or ""):find("PASS: OpenCode Vault auth content and no-file assertion", 1, true) ~= nil
        T:arm("10 PARITY the pre-port .sh (" .. del:sub(1, 9) .. "^) passes on this tree exactly when this file does",
            sh_pass == (#T.failed == 0), "sh rc=" .. tostring(r.code) .. " lua-failed=" .. #T.failed .. " err=" .. (r.stderr or ""):sub(1, 300))
    end
end

T:finish()
