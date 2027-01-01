#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:meta-orchestration, order:1441-myz3, order:2379-p5dq, order:2896-6x5s, order:3118-94sc
--
-- test-openspec-pin.lua — the project's openspec CLI pin: scripts/lua/openspec-pin.lua (the coordinator's side,
-- 1-6) and ensure_openspec_pinned / ensure_forge_harnesses in images/default/lib-common.sh (the forge's,
-- 7-9), then every entrypoint (10). npm and the CLI are stubs, so no registry is asked. 7 and 8 carry the
-- weight: a pinned project runs exactly its pin, and the background refresh does not move it to @latest.
-- Ported from the .sh of the same name. The script runner scrubs a child's environment, so the stubs read
-- theirs from $W/stub.env, which every pin() call writes.
--
-- Usage: tillandsias-plan script run scripts/lua/test-openspec-pin.lua
-- Verdict: ok:openspec-pin:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("openspec-pin")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local PIN_LUA, LIB = "scripts/lua/openspec-pin.lua", "images/default/lib-common.sh"
local pin_src, lib = fs.read(PIN_LUA):gsub("\r\n", "\n"), "\n" .. fs.read(LIB):gsub("\r\n", "\n")
local W = T:scratch()
fs.mkdir(W.rel .. "/stubs")
-- The stub CLI: `update` rewrites each generated skill to its own version and records its config dir.
fs.write(W.rel .. "/stubs/openspec.tmpl", [[
#!/usr/bin/env bash
[ -n "${STUB_LOG:-}" ] || . "__STUBENV__"
case "${1:-}" in
    --version) echo "${STUB_REPORTS:-__VERSION__}" ;;
    update)
        printf '%s\n' "${XDG_CONFIG_HOME:-unset}" >>"$STUB_LOG.xdg"
        for f in .claude/skills/openspec-*/SKILL.md .github/skills/openspec-*/SKILL.md; do
            [ -f "$f" ] || continue
            printf -- '---\nname: x\ngeneratedBy: "%s"\n---\n' "__VERSION__" >"$f"
        done
        [ -z "${STUB_ORPHAN:-}" ] || echo "Left 1 files in .codex/ that differ from the copy in .agents/. Nothing was overwritten."
        [ -z "${STUB_STRAY:-}" ] || echo stray >stray.txt
        [ -z "${STUB_UPDATE_RC:-}" ] || { echo "update broke" >&2; exit "$STUB_UPDATE_RC"; } ;;
esac
exit 0
]])
fs.write(W.rel .. "/stubs/npm", [[
#!/usr/bin/env bash
E="$(cd "$(dirname "$0")/.." && pwd)/stub.env"
[ -n "${STUB_LOG:-}" ] || . "$E"
printf '%s\n' "$*" >>"$STUB_LOG"
case "${1:-}" in
    view) [ -z "${STUB_OFFLINE:-}" ] || exit 1; echo "$STUB_LATEST" ;;
    install)
        shift; prefix=""; global=0; spec=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --prefix) prefix="$2"; shift 2 ;;
                -g) global=1; shift ;;
                --*) shift ;;
                *) spec="$1"; shift ;;
            esac
        done
        v="${spec##*@}"; [ "$v" = latest ] && v="$STUB_LATEST"
        if [ "$global" = 1 ]; then bin="${prefix:-$NPM_CONFIG_PREFIX}/bin"; else bin="$prefix/node_modules/.bin"; fi
        case "$spec" in
            @fission-ai/openspec@*) name=openspec ;;
            @openai/codex@*) name=codex ;;
            *) name="stub-$(printf '%s' "${spec%@*}" | tr -c 'a-z0-9' '-')" ;;
        esac
        mkdir -p "$bin" && sed -e "s/__VERSION__/$v/" -e "s#__STUBENV__#$E#" "$STUB_TEMPLATE" >"$bin/$name" && chmod +x "$bin/$name" ;;
esac
exit 0
]])
-- The header of every shell here: its scratch paths, the stubs and a HOME, all under $1.
local HEAD = [[
cd "$1" || exit 96; W="$PWD"; chmod +x stubs/npm; mkdir -p home/.cache/tillandsias-project
export HOME="$W/home" STUB_LOG="$W/npm.log" STUB_TEMPLATE="$W/stubs/openspec.tmpl" STUB_LATEST="${STUB_LATEST:-2.0.0}"
export OPENSPEC_PIN_NPM="$W/stubs/npm" OPENSPEC_PIN_CACHE="$W/pin-cache" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
gitc() { git -c user.email=t@e.invalid -c user.name=t -c core.autocrlf=false "$@"; }
skill() { mkdir -p "$1/openspec-explore"; printf -- '---\nname: x\ngeneratedBy: "%s"\n---\n' "$2" >"$1/openspec-explore/SKILL.md"; }
make_repo() { # make_repo <dir> [pin]: generated skills committed from 1.0.0
    mkdir -p "$1/openspec"; skill "$1/.claude/skills" 1.0.0; skill "$1/.github/skills" 1.0.0
    [ -z "${2:-}" ] || printf '%s\n' "$2" >"$1/openspec/cli-version"
    git init -q "$1" && (cd "$1" && git config core.autocrlf false && gitc add -A && gitc commit -qm init) || exit 95
}
]]
local function shell(body, e)
    e = e or {}
    e.PATH = env.get("PATH")
    local r = T:run{ SH, "-s", "--", W.abs, ROOT, stdin = HEAD .. body .. "\n", env = e, env_unset = { "TILLANDSIAS_*", "GIT_*" }, timeout_ms = 120000 }
    return (r.stdout or ""):gsub("\r", ""), (r.stderr or ""):gsub("\r", ""), r.code
end
local function repo(name, pin)
    local _, err, code = shell("make_repo " .. name .. " " .. (pin or ""))
    if code ~= 0 then T:refuse("repo-setup", err) end
    return name
end
-- openspec-pin.lua in a repo: its verdict (the last line) and exit code, as "verdict rc", its stderr, its first line.
local function pin(dir, args, e, script)
    local o, err, code = shell([[
for v in STUB_LOG STUB_TEMPLATE STUB_LATEST STUB_OFFLINE STUB_ORPHAN STUB_STRAY STUB_UPDATE_RC STUB_REPORTS; do printf "%s='%s'\n" "$v" "${!v:-}"; done > stub.env
cd "]] .. dir .. '" && exec "' .. PLAN .. '" script run "' .. (script or (ROOT .. "/" .. PIN_LUA)) .. '" -- ' .. args, e)
    local l = text.lines(text.trim(o))
    return (l[#l] or "") .. " " .. tostring(code), err, l[1] or ""
end
local function is(name, got, want, err) return T:arm(name, got == want, got .. " " .. (err or "")) end

local U, R = repo("unpinned"), repo("pinned", "1.0.0")
local v, err, first = pin(U, "pin")
is("1 no pin is named absent", v, "absent:openspec-pin 2", err)
is("1 drift says the same", (pin(U, "drift")), "absent:openspec-pin 2")
v, err, first = pin(R, "pin")
is("1 a pin is read, and printed alone on the first line", v .. " " .. first, "ok:openspec-pin:1.0.0 0 1.0.0", err)
is("2 check: a newer release is due", (pin(R, "check")), "due:openspec-bump:1.0.0->2.0.0 1")
is("2 check: current", (pin(R, "check", { STUB_LATEST = "1.0.0" })), "ok:openspec-pin-current:1.0.0 0")
is("2 check: a registry that cannot be reached is unknown", (pin(R, "check", { STUB_OFFLINE = "1" })), "unknown:openspec-latest:registry-unreachable 2")
local N = repo("numeric", "1.9.0")
is("2 check: versions compare as numbers", (pin(N, "check", { STUB_LATEST = "1.10.0" })), "due:openspec-bump:1.9.0->1.10.0 1")
is("3 drift: the generated skills match", (pin(R, "drift")), "ok:openspec-generated-matches-pin:1.0.0:2 0")
shell("cd pinned && skill .github/skills 0.9.0 && gitc commit -qam skew")
v, err = pin(R, "drift")
is("3 drift: a skewed skill", v, "drift:openspec-generated:1.0.0:1 1", err)
T:arm("3 is named", text.contains(err, ".github/skills/openspec-explore/SKILL.md generatedBy=0.9.0"), err)

local B = repo("bump", "1.0.0")
fs.write(W.rel .. "/bump/scratch.txt", "dirt\n")
is("4 bump refuses a dirty tree", (pin(B, "bump")), "refused:openspec-bump:dirty-tree 1")
shell("rm -f bump/scratch.txt")
v, err = pin(B, "bump")
is("4 bump regenerates at the new pin", v, "ok:openspec-bumped:1.0.0->2.0.0:3-paths 0", err)
T:arm("4 it wrote the pin and the skills match it", text.trim(fs.read(W.rel .. "/bump/openspec/cli-version")) == "2.0.0"
    and pin(B, "drift") == "ok:openspec-generated-matches-pin:2.0.0:2 0", fs.read(W.rel .. "/bump/openspec/cli-version"))
local o = shell('x="$(cat npm.log.xdg)"; case "$x" in ""|unset|"$HOME"/.config*) echo machine ;; *) if [ -e "$x" ]; then echo kept; else echo isolated; fi ;; esac\n'
    .. "[ -x pin-cache/2.0.0/node_modules/.bin/openspec ] && echo cached; git -C bump rev-list --count HEAD")
is("4 with its own config, cleaned up, a version-keyed install, and no commit", text.trim(o):gsub("\n", " "), "isolated cached 1")
local x = repo("orphan", "1.0.0")
v, err = pin(x, "bump", { STUB_ORPHAN = "1" })
is("5 a copy the CLI left behind stops the bump for review", v, "blocked:openspec-bump-review:1.0.0->2.0.0:drift-or-superseded-copies 3", err)
T:arm("5 and is named", text.contains(err, "superseded copy left by the CLI: .codex (superseded by .agents)"), err)
x = repo("stray", "1.0.0")
v, err = pin(x, "bump", { STUB_STRAY = "1" })
is("6 a write outside the generated surface stops the bump", v, "blocked:openspec-bump-review:1.0.0->2.0.0:paths-outside-generated-surface 3", err)
T:arm("6 and is named", text.contains(err, "stray.txt"), err)
x = repo("broken-update", "1.0.0")
v, err = pin(x, "bump", { STUB_UPDATE_RC = "7" })
is("6 an update that fails stops the bump, and its output is shown", v .. tostring(text.contains(err, "  update: update broke")),
    "blocked:openspec-bump-review:1.0.0->2.0.0:update-exit-7 3true", err)
v, err, first = pin(R, "install 3.0.0")
is("6 install prints the cached binary", v .. " " .. first, "ok:openspec-installed:3.0.0 0 " .. W.abs .. "/pin-cache/3.0.0/node_modules/.bin/openspec", err)
is("6 an install that reports another version is refused", (pin(R, "install 3.1.0", { STUB_REPORTS = "9.9.9" })), "refused:openspec-install:3.1.0:installed-reports-9.9.9 1")
fs.mkdir(W.rel .. "/pin-cache/3.2.0"); fs.write(W.rel .. "/pin-cache/3.2.0/keep", "x")
v, err = pin(R, "install 3.2.0")
is("6 a broken cache entry is refused, not deleted", v .. tostring(fs.exists(W.rel .. "/pin-cache/3.2.0/keep")), "refused:openspec-install:3.2.0:cache-entry-broken 1true", err)
o = shell("ls -A bump/target pinned/target stray/target | grep openspec-pin; ls pin-cache | tr '\\n' ' '")
is("6 no scratch is left behind, and the refused version is not cached", text.trim(o), "2.0.0 3.0.0 3.2.0")
-- LOCAL NOTES: the CLI rewrites a generated file whole, and the overlay puts the note back.
local NOTED = ".claude/skills/openspec-explore/SKILL.md"
local function noted(name, target)
    repo(name, "1.0.0")
    fs.write(W.rel .. "/" .. name .. "/openspec/cli-overlay.md", "Notes.\n\n<!-- overlay: " .. (target or NOTED) .. " -->\n> local note,\n> two lines\n<!-- /overlay -->\n")
    fs.write(W.rel .. "/" .. name .. "/" .. NOTED, '---\nname: x\ngeneratedBy: "1.0.0"\n---\n\n> local note,\n> two lines\n\nbody\n')
    shell("cd " .. name .. " && gitc add -A && gitc commit -qm noted")
    return name
end
x = noted("noted")
is("6n drift: the note is present", (pin(x, "drift")), "ok:openspec-generated-matches-pin:1.0.0:2 0")
v, err = pin(x, "bump")
local after = fs.read(W.rel .. "/noted/" .. NOTED)
is("6n bump, then the note is still present", v, "ok:openspec-bumped:1.0.0->2.0.0:3-paths 0", err)
is("6n below the frontmatter, once, in the regenerated file", after, '---\nname: x\ngeneratedBy: "2.0.0"\n---\n\n> local note,\n> two lines\n', err)
shell("cd noted && gitc add -A && gitc commit -qm bumped")
is("6n a second bump at the same version changes nothing", (pin(x, "bump --to 2.0.0")), "ok:openspec-bumped:2.0.0->2.0.0:0-paths 0")
shell("cd noted && skill .claude/skills 2.0.0 && gitc commit -qam lost")
v, err = pin(x, "drift")
is("6n drift: a note deleted by hand is drift, and named", v .. tostring(text.contains(err, NOTED .. " lacks its note")), "drift:openspec-generated:2.0.0:1 1true", err)
v, err = pin(noted("noted-gone", ".claude/skills/openspec-gone/SKILL.md"), "bump")
is("6n a note whose file is gone stops the bump for review", v .. tostring(text.contains(err, "openspec-gone/SKILL.md lacks its note")),
    "blocked:openspec-bump-review:1.0.0->2.0.0:drift-or-superseded-copies 3true", err)
x = noted("noted-kept", ".claude/commands/opsx/kept.md")
fs.mkdir(W.rel .. "/noted-kept/.claude/commands/opsx")
local kept = "---\nname: k\n---\n\n> local note,\n> two lines\n\nbody\n"
fs.write(W.rel .. "/noted-kept/.claude/commands/opsx/kept.md", kept)
shell("cd noted-kept && gitc add -A && gitc commit -qm kept")
v, err = pin(x, "bump")
is("6n a file the CLI left alone does not get its note twice", v .. tostring(fs.read(W.rel .. "/noted-kept/.claude/commands/opsx/kept.md") == kept), "ok:openspec-bumped:1.0.0->2.0.0:3-paths 0true", err)
x = repo("noted-bad", "1.0.0")
fs.write(W.rel .. "/noted-bad/openspec/cli-overlay.md", "<!-- overlay: " .. NOTED .. " -->\nnever closed\n")
shell("cd noted-bad && gitc add -A && gitc commit -qm bad")
v = pin(x, "bump")
is("6n a malformed overlay is refused before anything changes", v .. " " .. text.trim(fs.read(W.rel .. "/noted-bad/openspec/cli-version")), "refused:openspec-overlay:malformed 1 1.0.0")

-- The forge side: only the functions under test, from the shipped library or a mutant of them.
local function cut(name)
    local a = lib:find("\n" .. name .. "() {\n", 1, true)
    local b = a and select(2, lib:find("\n}\n", a, true))
    if not b then T:refuse("function-missing", name) end
    return lib:sub(a + 1, b)
end
-- 3071-q44e: codex refreshes by staging a slot, so its helpers are cut too.
local FUNCS = cut("openspec_pin_marker") .. cut("ensure_openspec_pinned") .. cut("ensure_forge_harnesses")
    .. cut("codex_slot_root") .. cut("codex_stage_refresh") .. cut("codex_code_mode_host_present")
-- 3118-94sc: the library runs in the forge (GNU mv); codex_stage_refresh swaps its slot
-- link with `mv -fT`. A BSD mv has no -T; its -h (never follow a symlink target) does the
-- same to a link, so a host without GNU mv gets that spelling and the arm still judges
-- the shipped function.
local FORGE = [[
command mv --version >/dev/null 2>&1 || mv() {
    if [ "$1" = -fT ]; then shift; command mv -fh "$@"; else command mv "$@"; fi
}
trace_lifecycle() { :; }; harness_record_last_good() { :; }; harness_probe() { :; }; harness_last_good_file() { echo "$W/last-good-$1"; }
export HOME="$W/$FORGE_HOME"; mkdir -p "$HOME/.cache/tillandsias-project"
export NPM_CONFIG_PREFIX="$HOME/global" TILLANDSIAS_HARNESS_FALLBACK_DIR="$W/no-fallback"; PATH="$W/stubs:$PATH"
OS_BIN="$NPM_CONFIG_PREFIX/bin/openspec"; version() { echo "$1=$("$OS_BIN" --version)"; }
installs() { echo "$1=$(grep -c "^install .*$2" "$STUB_LOG")"; }; fresh() { : >"$STUB_LOG"; }
]]
local function forge(home, lines, funcs)
    local s, e2 = shell("FORGE_HOME=" .. home .. "\n" .. FORGE .. (funcs or FUNCS) .. lines)
    s = " " .. s:gsub("%s+", " ")
    return function(kv) return s:find(" " .. kv .. " ", 1, true) ~= nil end, s .. " " .. e2:sub(1, 200)
end
repo("forge-pinned", "1.0.0"); repo("forge-unpinned"); repo("forge-bad", "latest")
local PINNED = 'npm install -g --no-audit @fission-ai/openspec@latest\nversion before\nensure_openspec_pinned "$W/forge-pinned"\nversion after\n'
    .. 'echo "marker=$(cat "$(openspec_pin_marker)")"\n[ -e "$HOME/.cache/tillandsias-project/npm-update.lock" ] && echo lock-left\n'
local REFRESH = 'fresh; ( ensure_forge_harnesses ) >/dev/null 2>&1; installs openspec @fission-ai/openspec@latest; installs codex @openai/codex@latest; version refreshed\n'
    .. '[ -x "$(codex_slot_root)/next/bin/codex" ] && echo codex-staged\n'
local has, got = forge("h7", PINNED .. 'fresh; ensure_openspec_pinned "$W/forge-pinned"; installs warm .\n')
T:arm("7 a pinned project gets exactly its pin, not the @latest already installed", has("before=2.0.0") and has("after=1.0.0"), got)
T:arm("7 its marker is written, its lock released", has("marker=1.0.0") and not has("lock-left"), got)
T:arm("7 a warm launch installs nothing", has("warm=0"), got)
has, got = forge("h8", PINNED .. REFRESH)
T:arm("8 the background refresh leaves a pinned openspec alone", has("openspec=0") and has("refreshed=1.0.0"), got)
T:arm("8 CONTROL and still refreshes the others: codex is staged into next, not reinstalled in place", has("codex=1") and has("codex-staged"), got)
has, got = forge("h8u", PINNED .. 'rm -f "$(openspec_pin_marker)"\n' .. REFRESH)
T:arm("8 CONTROL an unpinned project still gets @latest", has("openspec=1") and has("refreshed=2.0.0"), got)
has, got = forge("h9", 'fresh; ensure_openspec_pinned "$W/forge-unpinned"; ensure_openspec_pinned "$W/forge-bad"; installs any .\n[ -e "$(openspec_pin_marker)" ] && echo marked\n')
T:arm("9 no pin, or one that is not a version, installs nothing and marks nothing", has("any=0") and not has("marked"), got)

for _, ep in ipairs{ "entrypoint-forge-claude.sh", "entrypoint-forge-opencode.sh", "entrypoint-forge-opencode-web.sh", "entrypoint-terminal.sh" } do
    local s = fs.read("images/default/" .. ep)
    local p, i = s:find('ensure_openspec_pinned "$PROJECT_DIR"', 1, true), s:find('openspec_init_if_absent "$PROJECT_DIR"', 1, true)
    T:arm("10 " .. ep .. " pins before it inits", p ~= nil and i ~= nil and p < i, tostring(p) .. "/" .. tostring(i))
end

-- MUTATION
local function swap(s, from, to)
    local a, b = s:find(from, 1, true)
    if not a then T:refuse("mutation-anchor-missing", from) end
    return s:sub(1, a - 1) .. to .. s:sub(b + 1)
end
fs.write(W.rel .. "/text-compare.lua", swap(pin_src, "if p ~= q then return p < q end", "return a < b"))
is("11 MUTATION a pin compared as text fails arm 2", (pin(N, "check", { STUB_LATEST = "1.10.0" }, W.abs .. "/text-compare.lua")), "ok:openspec-pin-current:1.9.0 0")
fs.write(W.rel .. "/no-overlay.lua", swap(pin_src, "    apply_overlays()\n", ""))
is("11 MUTATION a bump that forgets the notes fails arm 6n", (pin(noted("noted-m"), "bump", nil, W.abs .. "/no-overlay.lua")), "blocked:openspec-bump-review:1.0.0->2.0.0:drift-or-superseded-copies 3")
has, got = forge("h11", PINNED .. REFRESH, swap(FUNCS, 'if [ "$bin" = openspec ] && [ -s "$(openspec_pin_marker)" ]; then', "if false; then"))
T:arm("11 MUTATION a refresh that does not know the pin fails arm 8", has("openspec=1") and has("refreshed=2.0.0"), got)
has, got = forge("h12", PINNED, swap(FUNCS, '"@fission-ai/openspec@$pin"', '"@fission-ai/openspec@latest"'))
T:arm("11 MUTATION an install that ignores the pin fails arm 7", has("after=2.0.0"), got)

T:finish()
