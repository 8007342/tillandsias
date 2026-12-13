-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2849-7u9i
--
-- test-credential-plaintext-store-parity.lua — slice 8 of the check-credential-channel port
-- answers as the .sh does. The reference is the .sh's OWN text, EXTRACTED at test time: the
-- opening of credential_channel_verdict (from its _ccc_note_relative_store_helper call to
-- the close of the .gh-credentials `if`), wrapped in a function that answers rc 99 when the
-- verdict falls through, plus the helpers it calls. Beside it runs the module through a
-- scratch wrapper (this slice adds no driver verb; see the module header).
--
-- Compared: the answer line, the exit code and the stderr bytes.
-- Output: ok:credential-plaintext-store-parity:<n> | violation:...:<n>-failed.

local fixture = require "common.fixture"
local T = fixture.new("credential-plaintext-store-parity")
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
local SH_SRC = "scripts/check-credential-channel.sh"
local MODULE = "lib/lua/common/credential_plaintext_store.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own text ─────────────────────────────────────────────────
local sh_lines = text.lines(fs.read(SH_SRC))
local function extract(name)
    local out, on = {}, false
    for _, l in ipairs(sh_lines) do
        if not on and l:match("^" .. name .. "%(%) *{") then
            on = true
            if l:match("}%s*$") then return l .. "\n" end
        end
        if on then
            out[#out + 1] = l
            if l == "}" then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local function opening()
    local out, inside, on = {}, false, false
    for _, l in ipairs(sh_lines) do
        if l == "credential_channel_verdict() {" then inside = true end
        if inside and not on and l == "  _ccc_note_relative_store_helper" then on = true end
        if on then
            out[#out + 1] = l
            if l == "  fi" then return table.concat(out, "\n") .. "\n" end
        end
    end
    return nil
end
local parts = {}
for _, f in ipairs{ "_ccc_common_dir", "_ccc_note_relative_store_helper", "_afford", "_ccc_seed_remedy_line", "_ccc_store_removal_lines" } do
    local body = extract(f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
local block = opening()
if not block then T:refuse("setup-failed", "could not extract the opening of credential_channel_verdict from " .. SH_SRC) end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. "opening() {\n  local git_dir cred_file\n" .. block .. "  return 99\n}\n"
    .. 'out="$(opening)" && rc=0 || rc=$?\nprintf "%s\\n" "$out"\nexit "$rc"\n')
local function wrapper(modsrc)
    return "-- @env PATH HOME PWD\n" .. modsrc
        .. 'local v, rc = M.verdict()\nif v == nil then verdict.emit("ok:credential-plaintext:rc=99:", 0) end\n'
        .. 'verdict.emit("ok:credential-plaintext:rc=" .. rc .. ":" .. v, 0)\n'
end
fs.write(W.rel .. "/wrapper.lua", wrapper('local M = require("common.credential_plaintext_store")\n'))

-- ── the worlds ─────────────────────────────────────────────────────────────
local REPO = D .. "/proj"
T:must{ "git", "init", "-q", REPO }
T:must{ "git", "-C", REPO, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "seed" }
local LINKED = D .. "/linked"
T:must{ "git", "-C", REPO, "worktree", "add", "-q", "--detach", LINKED }
local OUTSIDE = T:must{ "mktemp", "-d" }.stdout:gsub("\n+$", "")
local STORE = REPO .. "/.git/.gh-credentials"
local function store(content)
    T:run{ "rm", "-f", STORE }
    if content then T:must{ "tee", STORE, stdin = content } end
end
local function helper(h)
    T:run{ "git", "-C", REPO, "config", "--local", "--unset-all", "credential.helper" }
    if h then T:must{ "git", "-C", REPO, "config", "--local", "credential.helper", h } end
end
local function run(script, dir)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), PWD = dir }
    local s = T:run{ BASH, D .. "/harness.sh", cwd = dir, env = e, env_unset = { "TILLANDSIAS_*" } } -- native-argv: the .sh's own text is the reference
    local l = T:run{ RUNNER, "script", "run", script, cwd = dir, env = e, env_unset = { "TILLANDSIAS_*" } }
    return s, l
end
local function same(name, dir, want, wrc)
    local s, l = run(D .. "/wrapper.lua", dir)
    local sv = text.trim(s.stdout or "")
    local lrc, lv = (text.trim(l.stdout or "")):match("^ok:credential%-plaintext:rc=(%d+):(.*)$")
    local ok = sv == want and s.code == wrc and lv == sv and tonumber(lrc) == s.code and (s.stderr or "") == (l.stderr or "")
    T:arm(name .. " (" .. (sv ~= "" and sv or "<falls through>") .. ", rc " .. tostring(s.code) .. ")", ok,
        ("sh=[%s] rc=%s | lua=[%s] rc=%s raw=[%s]\n  sh stderr:  [%s]\n  lua stderr: [%s]"):format(
        sv, tostring(s.code), tostring(lv), tostring(lrc), text.trim(l.stdout or ""), s.stderr or "", l.stderr or ""))
end

store(nil); helper(nil)
same("no store, no helper: falls through", REPO, "", 99)
store("")
same("an EMPTY store file is not a store (the .sh asks -s)", REPO, "", 99)
store("https://x-access-token:FAKE@github.com\n")
same("a non-empty store is refused", REPO, "blocked:plaintext-credential-store", 1)
same("the store under a linked worktree's COMMON dir is refused there too", LINKED, "blocked:plaintext-credential-store", 1)
helper("store")
same("a store helper AND a store: the note, then the refusal", REPO, "blocked:plaintext-credential-store", 1)
store(nil)
same("a store helper alone: the note, then falls through", REPO, "", 99)
helper("store --file .gh-credentials")
same("a relative store helper with arguments is noted", REPO, "", 99)
helper("cache")
same("a non-store helper is not noted", REPO, "", 99)
helper(nil)
same("outside any git repository: falls through", OUTSIDE, "", 99)

-- ── teeth: a mutant that never refuses an existing store must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub("if not nonempty%(cred_file%) then return nil end", "if true then return nil end", 1)
if n ~= 1 then
    T:arm("MUTANT setup: the store refusal is present to remove", false, "pattern not found")
else
    fs.write(W.rel .. "/mutant.lua", wrapper("local M = (function()\n" .. mutated .. "\nend)()\n"))
    store("https://x-access-token:FAKE@github.com\n")
    local s, m = run(D .. "/mutant.lua", REPO)
    T:arm("MUTANT that accepts an existing store falls through where the .sh refuses (parity has teeth)",
        text.trim(s.stdout or "") == "blocked:plaintext-credential-store" and text.contains(m.stdout or "", "rc=99:"),
        "sh=" .. (s.stdout or "") .. " mutant=" .. (m.stdout or "") .. (m.stderr or ""))
end
T:run{ "rmdir", OUTSIDE }

T:finish({ ok = function(k) return "ok:credential-plaintext-store-parity:" .. k end })
