-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2838-hhr4
--
-- test-credential-store-note-parity.lua — slice 3 of the check-credential-channel port
-- answers as the .sh does. On each recorded world it runs
--   (a) the .sh's OWN _ccc_note_relative_store_helper / _ccc_stamp_path, with the helpers
--       they call (_ccc_common_dir, _ccc_store_removal_lines), EXTRACTED from
--       scripts/check-credential-channel.sh at test time, never copied;
--   (b) scripts/lua/check-credential-channel.lua -- store-note | stamp-path;
-- and requires the same stderr bytes and exit code, and for stamp-path the same path.
--
-- Worlds are real scratch repos (a main checkout, a linked worktree) and a directory
-- outside any repo. That one is a mktemp -d, NOT a dir under the scratch: the scratch
-- sits inside this checkout, and the runner runs a child at the repo root enclosing its
-- cwd, walking up past GIT_CEILING_DIRECTORIES, so an "outside" dir under target/
-- answered this checkout's git dir (measured on the first run of this fixture).
--
-- Output: ok:/FAIL: per world, then ok:credential-store-note-parity:<n> |
-- violation:credential-store-note-parity:<n>-failed (the litmus reads it).

local fixture = require "common.fixture"
local T = fixture.new("credential-store-note-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
local SH_SRC = "scripts/check-credential-channel.sh"
local DRIVER = ROOT .. "/scripts/lua/check-credential-channel.lua"
local MODULE = "lib/lua/common/credential_store_note.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own function text ───────────────────────────────────────
local function extract(src, name)
    local out, on = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not on and l:match("^" .. name .. "%(%) *{") then on = true end
        if on then
            out[#out + 1] = l
            if l == "}" then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local sh_text = fs.read(SH_SRC)
local parts = {}
for _, f in ipairs{ "_ccc_common_dir", "_ccc_store_removal_lines", "_ccc_note_relative_store_helper", "_ccc_stamp_path" } do
    local body = extract(sh_text, f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. 'case "$1" in\n  store-note) _ccc_note_relative_store_helper ;;\n  stamp-path) _ccc_stamp_path ;;\nesac\nexit $?\n')

-- ── the worlds ─────────────────────────────────────────────────────────────
local REPO, WT = D .. "/repo", D .. "/wt"
local OUT = text.trim(T:must{ "mktemp", "-d" }.stdout or "")
if OUT == "" or OUT:sub(1, #ROOT) == ROOT then T:refuse("setup-failed", "mktemp -d gave no dir outside the checkout: [" .. OUT .. "]") end
T:must{ "git", "init", "-q", REPO }
T:must{ "git", "-C", REPO, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "seed" }
T:must{ "git", "-C", REPO, "worktree", "add", "-q", WT }
local ENV = { PATH = env.get("PATH"), HOME = env.get("HOME"), GIT_CEILING_DIRECTORIES = D }

local function helpers(list)
    T:run{ "git", "-C", REPO, "config", "--local", "--unset-all", "credential.helper" }
    for _, h in ipairs(list) do T:must{ "git", "-C", REPO, "config", "--local", "--add", "credential.helper", h } end
end
local function run(argv, cwd)
    -- PWD as a calling shell exports it: the module runs git there (see its header)
    local e = { PWD = cwd }
    for k, v in pairs(ENV) do e[k] = v end
    argv.cwd, argv.env, argv.env_unset = cwd, e, { "TILLANDSIAS_*" }
    return T:run(argv)
end
local function note(name, cwd, want, driver)
    local s = run({ BASH, D .. "/harness.sh", "store-note" }, cwd) -- native-argv: the .sh's own function is the reference
    local l = run({ RUNNER, "script", "run", driver or DRIVER, "--", "store-note" }, cwd)
    local ok = (s.stderr or "") == (l.stderr or "") and s.code == l.code
        and text.trim(l.stdout or "") == "ok:credential-store-note:" .. want
    return ok, ("sh rc=%s | lua=%s rc=%s\n  sh stderr:  [%s]\n  lua stderr: [%s]"):format(
        tostring(s.code), text.trim(l.stdout or ""), tostring(l.code), s.stderr or "", l.stderr or "")
end
local function stamp(name, cwd, want_suffix)
    local s = run({ BASH, D .. "/harness.sh", "stamp-path" }, cwd) -- native-argv: the reference
    local l = run({ RUNNER, "script", "run", DRIVER, "--", "stamp-path" }, cwd)
    local sv = s.stdout or ""
    local lv = (text.trim(l.stdout or "")):match("^ok:credential%-stamp%-path:(.*)$")
    T:arm("stamp-path: " .. name .. " (" .. sv .. ")", lv == sv and s.code == l.code and sv:sub(-#want_suffix) == want_suffix,
        "sh=[" .. sv .. "] lua=[" .. tostring(lv) .. "] want suffix " .. want_suffix)
end

local NOTES = {
    { "no credential.helper at all", {}, "none" },
    { "a non-store helper (the keyring)", { "libsecret" }, "none" },
    { "a bare store helper", { "store" }, "named" },
    { "store with --file", { "store --file=/x/.gh-credentials" }, "named" },
    { "a store listed after another helper", { "libsecret", "store --file=/y" }, "named" },
    { "a helper that only starts with the word (storex)", { "storex" }, "none" },
}
for _, w in ipairs(NOTES) do
    helpers(w[2])
    local ok, why = note(w[1], REPO, w[3])
    T:arm("store-note: " .. w[1] .. " (" .. w[3] .. ")", ok, why)
end
helpers({ "store" })
local ok, why = note("in a linked worktree", WT, "named")
T:arm("store-note: the repo's store helper is named from a linked worktree too", ok, why)
ok, why = note("outside a repo", OUT, "none")
T:arm("store-note: outside a git repo there is nothing to name", ok, why)

stamp("main checkout", REPO, "/repo/.git/tillandsias-credential-verified")
stamp("linked worktree shares the common dir", WT, "/repo/.git/tillandsias-credential-verified")
stamp("outside a repo falls back to .", OUT, "./tillandsias-credential-verified")

-- ── teeth: a mutant that names only a BARE store helper must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub('l == "store" or l:sub%(1, 6%) == "store "', 'l == "store"', 1)
if n ~= 1 then
    T:arm("MUTANT setup: the `store <args>` rule is present to remove", false, "pattern not found")
else
    fs.write(W.rel .. "/mutant.lua", "-- @env PATH HOME PWD\nlocal M = (function()\n" .. mutated .. "\nend)()\n"
        .. 'local h = M.store_note()\nverdict.emit("ok:credential-store-note:" .. (h and "named" or "none"), 0)\n')
    helpers({ "store --file=/x/.gh-credentials" })
    local mok = note("mutant", REPO, "named", D .. "/mutant.lua")
    T:arm("MUTANT that ignores `store --file=...` diverges from the .sh (parity has teeth)", not mok, "the mutant matched the .sh")
end

T:run{ "rmdir", OUT }
T:finish({ ok = function(k) return "ok:credential-store-note-parity:" .. k end })
