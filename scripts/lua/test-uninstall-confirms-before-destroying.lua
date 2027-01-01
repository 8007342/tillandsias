#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1437-evzi, order:2006-wahn, spec:host-state-lifecycle, order:2367-d5gx, order:3120-mmn5
--
-- test-uninstall-confirms-before-destroying.lua — scripts/uninstall.sh asks once, before anything is
-- removed (operator ruling 2026-10-08). Ported from the .sh of the same name.
--
-- HERMETIC, AND IT MUST BE: the subject deletes what HOME names. HOME is set inside the shell that
-- starts it, and that shell refuses (97) unless HOME is under this fixture's scratch.
--
-- Usage: tillandsias-plan script run scripts/lua/test-uninstall-confirms-before-destroying.lua
-- Verdict: ok:uninstall-confirms-before-destroying:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("uninstall-confirms-before-destroying")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local SUBJECT = "scripts/uninstall.sh"
if not fs.exists(SUBJECT) then T:refuse("subject-missing") end
local W = T:scratch()

local RUN = [[
work="$1" home="$2" tty="$3" subject="$4"; shift 4
cd "$work" || exit 97; work="$(pwd)"
mkdir -p stubbin
for c in podman pkill update-desktop-database userdel groupdel runuser loginctl systemctl launchctl; do
    printf '#!/bin/sh\nexit 0\n' > "stubbin/$c"
done
printf '#!/bin/sh\nexit 1\n' > stubbin/pgrep
printf '#!/bin/sh\nexit 1\n' > stubbin/sudo
chmod +x stubbin/*
HOME="$work/$home"; export HOME
case "$HOME" in */plan-scratch/uninstall-*/h-*) ;; *) exit 97 ;; esac
[ -d "$HOME" ] || exit 97
PATH="$work/stubbin:$PATH" TILLANDSIAS_UNINSTALL_FAKE_UNAME=Linux TILLANDSIAS_UNINSTALL_TTY="$work/$tty" \
    TILLANDSIAS_UNINSTALL_APPS_DIR="$HOME/Applications" TILLANDSIAS_UNINSTALL_TRAY_PROC=nonce-tray-1437 \
    "$BASH" "$subject" "$@" 2>&1 </dev/null
]]
local SEED = { [".local/bin/tillandsias"] = "bin", [".local/bin/tillandsias-uninstall"] = "unin",
    [".local/lib/tillandsias/lib.so"] = "lib", [".local/share/tillandsias/vault/store"] = "root-token",
    [".config/tillandsias/settings"] = "cfg", [".local/state/tillandsias/log"] = "log",
    [".cache/tillandsias/models/weights"] = "w" }
local function home(tag)
    for p, body in pairs(SEED) do
        local f = W.rel .. "/h-" .. tag .. "/" .. p
        fs.mkdir(f:match("^(.*)/"))
        fs.write(f, body .. "\n")
    end
    return "h-" .. tag
end
local function has(h, p) return fs.exists(W.rel .. "/" .. h .. "/" .. p) end
-- Every path, and the checksum of every file.
local function snapshot(h)
    return T:must{ SH, "-s", "--", W.abs .. "/" .. h, env = { LC_ALL = "C" },
        stdin = 'cd "$1" || exit 9\nfind . | sort\nfind . -type f | sort | while read -r p; do cksum "$p"; done\n' }.stdout
end
-- o: {answer=, args=, env=, subject=}; no answer means no terminal.
local function uninstall(h, o)
    if o.answer then fs.write(W.rel .. "/ans", o.answer .. "\n") end
    local argv = { SH, "-s", "--", W.abs, h, o.answer and "ans" or "no-terminal", o.subject or (ROOT .. "/" .. SUBJECT) }
    for _, a in ipairs(o.args or {}) do argv[#argv + 1] = a end
    local env_ = { PATH = env.get("PATH") }
    for k, v in pairs(o.env or {}) do env_[k] = v end
    local r = proc.run{ argv = argv, stdin = RUN, timeout_ms = 60000, env = env_,
        env_unset = { "TILLANDSIAS_*", "NO_COLOR", "CLICOLOR_FORCE" } }
    if r.code == 97 then T:refuse("home-not-sandboxed", tostring(r.stderr)) end
    return r.code, r.stdout or ""
end
local function untouched(name, h, o, want)
    local before = snapshot(h)
    local rc, said = uninstall(h, o)
    T:arm(name .. ": nothing removed", snapshot(h) == before, said)
    T:arm(name .. ": refused, and it says why", rc == 1 and text.contains(said, want), "rc=" .. tostring(rc) .. " " .. said)
    return said
end

untouched("1 Enter cancels", home("enter"), { answer = "" }, "Nothing was removed")
untouched("1 no cancels", home("no"), { answer = "no" }, "Nothing was removed")
untouched("1 anything else cancels", home("garbage"), { answer = "yes please" }, "Nothing was removed")

local h = home("delete")
local rc, said = uninstall(h, { answer = "DeLeTe" })
T:arm("2 delete, in any case, proceeds", rc == 0 and text.contains(said, "Uninstall complete")
    and not has(h, ".local/bin/tillandsias") and not has(h, ".local/share/tillandsias") and not has(h, ".config/tillandsias"), said)

untouched("3 no terminal", home("notty"), {}, "--yes")
h = home("yes")
rc = uninstall(h, { args = { "--yes" } })
T:arm("3 no terminal with --yes proceeds", rc == 0 and not has(h, ".local/bin/tillandsias"), rc)
T:arm("4 --yes alone keeps the cache", has(h, ".cache/tillandsias"), "gone")
for i, args in ipairs{ { "--wipe", "--yes" }, { "--yes", "--wipe" } } do
    h = home("wipe" .. i)
    rc = uninstall(h, { args = args })
    T:arm("4 " .. table.concat(args, " ") .. " removes the cache", rc == 0 and not has(h, ".cache/tillandsias"), rc)
end

local RED, ESC = "\27[1;31m", "\27"
h = home("colour")
rc, said = uninstall(h, { answer = "" })
T:arm("5 a pipe has no escape bytes", not text.contains(said, ESC), said)
T:arm("5 and carries both warnings", text.contains(said:lower(), "cannot be undone") and text.contains(said:lower(), "sign in again"), said)
T:arm("5 --yes is not advertised when it can ask", not text.contains(said, "--yes"), said)
rc, said = uninstall(h, { answer = "", env = { CLICOLOR_FORCE = "1" } })
T:arm("6 forced colour is bold red, same words", text.contains(said, RED) and text.contains(said:lower(), "cannot be undone")
    and text.contains(said:lower(), "sign in again"), said)
rc, said = uninstall(h, { answer = "", env = { CLICOLOR_FORCE = "0" } })
T:arm("6 CLICOLOR_FORCE=0 is not force", not text.contains(said, ESC), said)
rc, said = uninstall(h, { answer = "", env = { CLICOLOR_FORCE = "1", NO_COLOR = "1" } })
T:arm("6 NO_COLOR wins over force", not text.contains(said, ESC), said)
T:arm("6 and no colour run removed anything", has(h, ".local/bin/tillandsias"), "gone")

-- 8 (3120-mmn5): the forge swap service goes while the binary that knows its files still exists.
-- The binary here is a stub that logs each call; no real `--swap off` runs.
local function with_swap(tag, status, off_out, off_rc)
    local hh = home(tag)
    local bin = W.rel .. "/" .. hh .. "/.local/bin/tillandsias"
    fs.write(bin, "#!/bin/sh\necho \"$*\" >> \"" .. W.abs .. "/calls-" .. tag .. "\"\ncase \"$*\" in\n"
        .. "'--swap status') echo '" .. status .. "' ;;\n'--swap off'*) echo '" .. off_out .. "'; exit " .. off_rc .. " ;;\nesac\n")
    T:must{ "chmod", "+x", W.abs .. "/" .. hh .. "/.local/bin/tillandsias" }
    return hh, function() local p = W.rel .. "/calls-" .. tag; return fs.exists(p) and fs.read(p) or "" end
end
local BIN, NAMED = ".local/bin/tillandsias", "forge swap service"
local PARTIAL = "ok:swap-status:installed=unconfirmed-5/6:active=0:not-visible=/x"
local calls
h, calls = with_swap("sw-none", "ok:swap-status:installed=no:active=0:not-visible=/x", "", 0)
rc, said = uninstall(h, { answer = "delete" })
T:arm("8a not installed: never asked to remove it, never mentioned", rc == 0 and not text.contains(calls(), "--swap off")
    and not text.contains(said:lower(), NAMED) and not has(h, BIN), calls() .. said)

h, calls = with_swap("sw-cancel", PARTIAL, "", 0)
rc, said = uninstall(h, { answer = "" })
T:arm("8b it is listed before the one confirmation, and cancelling removes nothing", rc == 1 and text.contains(said, NAMED)
    and not text.contains(calls(), "--swap off") and has(h, BIN), calls() .. said)

h, calls = with_swap("sw-ok", PARTIAL, "ok:swap-off:prefix=/:removed=6:swapfiles=0", 0)
rc, said = uninstall(h, { answer = "delete" })
T:arm("8c unconfirmed counts as installed: removed only if idle, then the binary goes", rc == 0
    and text.contains(calls(), "--swap off --if-idle\n") and text.contains(said, "- Forge swap service")
    and text.contains(said, "Uninstall complete") and not has(h, BIN), calls() .. said)

for _, c in ipairs({
    { "sw-denied", "8d refused rights", "blocked:swap-off:needs-root", " --swap off --if-idle && sudo rm -f " },
    { "sw-live", "8e a running forge", "refused:swap-off:in-use:1", "A running forge is using it." },
    { "sw-old", "8f a binary without --if-idle", "refused:swap:unknown-argument:--if-idle", " --swap off && sudo rm -f " },
}) do
    h, calls = with_swap(c[1], PARTIAL, c[3], 1)
    rc, said = uninstall(h, { answer = "delete" })
    local cmd = "sudo " .. W.abs .. "/" .. h .. "/" .. BIN .. " --swap off"
    T:arm(c[2] .. ": the rest goes, it says so, and keeps the binary its command needs", rc == 0
        and text.contains(said, "STILL INSTALLED") and text.contains(said, c[4]) and text.contains(said, cmd) and has(h, BIN)
        and not text.contains(said, "Uninstall complete") and not text.contains(said, "- App binary")
        and not has(h, ".local/share/tillandsias") and not has(h, ".config/tillandsias"), said)
end

-- MUTATION, in the same sandbox.
local src = fs.read(SUBJECT):gsub("\r\n", "\n")
local function mutant(name, from, to)
    local a, b = src:find(from, 1, true)
    if not a then T:refuse("mutation-anchor-missing", name) end
    fs.write(W.rel .. "/" .. name .. ".sh", src:sub(1, a - 1) .. to .. src:sub(b + 1))
    return W.abs .. "/" .. name .. ".sh"
end
h = home("m-enter")
uninstall(h, { answer = "", subject = mutant("any-answer", 'if [[ "$_answer" != "delete" ]]; then', "if false; then") })
T:arm("7 MUTATION an uninstaller that takes any answer removes on Enter", not has(h, ".local/bin/tillandsias"), "kept")
h = home("m-notty")
uninstall(h, { subject = mutant("no-terminal", 'confirm in a script." >&2\n        exit 1', 'confirm in a script." >&2') })
T:arm("7 MUTATION one that does not stop without a terminal removes", not has(h, ".local/bin/tillandsias"), "kept")

h = with_swap("sw-mutant", PARTIAL, "blocked:swap-off:needs-root", 1)
uninstall(h, { answer = "delete", subject = mutant("drops-binary", 'remove_binary "$INSTALL_DIR/tillandsias"', 'rm -f "$INSTALL_DIR/tillandsias"') })
T:arm("9 MUTATION one that always removes the binary loses what the command needs", not has(h, BIN), "kept")

T:finish()
