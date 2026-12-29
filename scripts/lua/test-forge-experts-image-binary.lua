#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2683-3q5h, spec:expert-serve-grounded-pipeline
--
-- test-forge-experts-image-binary.lua — a forge on the tillandsias project serves Local Experts
-- from the image's tillandsias-plan unless the checkout's crates/tillandsias-plan is newer than
-- the commit the image was built from (policy-bin/source-commit). A newer crate builds in the
-- background and never blocks expert-serve. The real lane block and functions are cut out of
-- images/default/lib-common.sh (it cannot be sourced outside the image) and driven against a
-- fixture git checkout, a stub image binary and a stub cargo that only records its invocation.
-- No forge, no model, no real cargo.
--
--   1 unchanged checkout: expert-serve starts on the image binary, cargo is never invoked
--   2 an unrelated commit after the image's commit is still unchanged
--   3 a crate commit after the image's commit is newer: background build, serve not blocked
--   4 uncommitted crate changes are newer          5 no recorded commit is newer
--   6 newer with the build in the cache volume: restored before serve, no cargo
--   7 NEGATIVE CONTROL the lane without the image check (pre-2683) invokes cargo before serve
--   8 NEGATIVE CONTROL a helper verdict that always says newer invokes cargo
--   9 spec-index-ensure on an unchanged checkout picks the image binary, no cargo
--  10 spec-index-ensure on a newer crate picks the checkout build
--  11 NEGATIVE CONTROL spec-index-ensure without the rule (pre-2683) picks the checkout build
--  12 the stager (record_source_commit, plus .stamp and tillandsias-plan) leaves git status --porcelain images/ empty
--  13 NEGATIVE CONTROL the same with the source-commit ignore line removed shows the file untracked
--  14 a project without the crate is ready on the image binary, no cargo (3073-dxh5)
--  15 the same with an image binary that cannot answer is degraded(no-plan-crate)
--  16 a newer crate on a 4 GiB guest: no build, the image binary serves (2764-kezp)
--  17 CONTROL the same guest with FORGE_EXPERTS_BUILD_MIN_MEM_MB=0 builds
--  The rule itself is ONE module, images/default/lua/plan-image-bin.lua, run for real here.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-experts-image-binary.lua
-- Verdict: ok:forge-experts-image-binary:<n> arms | violation:forge-experts-image-binary:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-experts-image-binary")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local src = "\n" .. fs.read("images/default/lib-common.sh"):gsub("\r\n", "\n")
local function cut(name)
    local a = src:find("\n" .. name .. "() {\n", 1, true)
    local b = a and src:find("\n}\n", a, true)
    if not b then T:refuse("function-not-found", name) end
    return src:sub(a + 1, b + 2)
end
local function block(from, to)
    local a = src:find(from, 1, true)
    local b = a and src:find(to, a, true)
    if not b then T:refuse("lane-block-not-found", from) end
    return src:sub(a, b + #to - 1)
end
local FNS = cut("_forge_experts_checkout_newer_than_image") .. cut("forge_experts_use_image_binary") .. cut("_forge_experts_source_hash")
    .. cut("_forge_experts_probe_answer_surface") .. cut("_forge_experts_set_state")
    .. cut("ensure_forge_experts") .. cut("start_expert_serve_fail_soft")
local LANE = block("        _fe_rc=0\n", "        esac\n")
local W = T:scratch()

local SIE_SRC = "\n" .. fs.read("scripts/spec-index-ensure.sh"):gsub("\r\n", "\n")
local SIE = (function()
    local a = SIE_SRC:find("\n_sie_plan_binary() {\n", 1, true)
    local b = a and SIE_SRC:find("\n}\n", a, true)
    if not b then T:refuse("function-not-found", "_sie_plan_binary") end
    return SIE_SRC:sub(a + 1, b + 2)
end)()
local REAL_PLAN = fixture.plan_binary()
if not REAL_PLAN or REAL_PLAN == "" then T:refuse("no-plan-binary", "resolve_plan_binary found none to run the helper") end
local HELPER = ROOT .. "/images/default/lua/plan-image-bin.lua"

-- A fresh checkout whose image was built at its first commit, then `mutate`, then `body`.
local n = 0
local function setup(w, mutate)
    return "set -u\nmkdir -p '" .. w .. "'\nW=\"$(cd '" .. w .. "' && pwd)\"\nexport REAL_PLAN='" .. REAL_PLAN .. "' FORGE_PLAN_IMAGE_BIN_LUA='" .. HELPER .. "'\n" .. [[
mkdir -p "$W/bin" "$W/img" "$W/home" "$W/state" "$W/cache" "$W/target/release"
P="$W/proj"
git init -q -b main "$P"
git -C "$P" config user.email fixture@example.invalid; git -C "$P" config user.name fixture
git -C "$P" config commit.gpgsign false
mkdir -p "$P/crates/tillandsias-plan/src"
printf '[package]\nname = "tillandsias-plan"\n' > "$P/crates/tillandsias-plan/Cargo.toml"
printf 'fn main() {}\n' > "$P/crates/tillandsias-plan/src/main.rs"
printf 'readme\n' > "$P/README"
git -C "$P" add -A; git -C "$P" commit -qm crate
git -C "$P" rev-parse HEAD > "$W/img/source-commit"
cat > "$W/img/tillandsias-plan" <<'X'
#!/bin/sh
case "$1" in
    capabilities) printf 'answer\nexpert-serve\n' ;;
    expert-serve) echo "serve $0" >> "$EVENTS" ;;
    script) exec "$REAL_PLAN" "$@" ;;
esac
X
cp "$W/img/tillandsias-plan" "$W/target/release/tillandsias-plan"
cat > "$W/bin/cargo" <<'X'
#!/bin/sh
echo "cargo $*" >> "$EVENTS"
exit 1
X
chmod +x "$W/img/tillandsias-plan" "$W/target/release/tillandsias-plan" "$W/bin/cargo"
export EVENTS="$W/events" PATH="$W/bin:$PATH" HOME="$W/home"
export FORGE_EXPERTS_BIN_DIR="$W/home/.local/bin" FORGE_EXPERTS_STATE_DIR="$W/state"
export FORGE_IMAGE_PLAN_BIN="$W/img/tillandsias-plan" FORGE_IMAGE_PLAN_COMMIT_FILE="$W/img/source-commit"
export FORGE_EXPERTS_CACHE_DIR="$W/cache" TILLANDSIAS_EXPERT_SERVE_PORT=1 FORGE_EXPERT_CORPUS_SH="$W/none"
printf 'MemTotal: 16000000 kB\n' > "$W/meminfo"; export FORGE_EXPERTS_MEMINFO="$W/meminfo"
: > "$EVENTS"
trace_lifecycle() { printf '[%s] %s\n' "$1" "$2" >> "$W/trace"; }
tail() { :; }
export -f tail
cd "$P"
]] .. (mutate or "") .. "\n"
end
local function sh(script)
    local r = T:run{ SH, "-s", cwd = ROOT, env_unset = { "TILLANDSIAS_*", "FORGE_*", "CARGO_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, stdin = script }
    return text.trim(r.stdout or "") .. (r.code ~= 0 and (" exit=" .. tostring(r.code)) or "")
end

-- The forge lane and expert-serve exactly as start_forge_experts_async orders them.
-- Prints "rc=<n> cargo=<calls> serve=<image|local|none> order=<events in order>".
local function scenario(mutate, opts)
    opts = opts or {}
    n = n + 1
    return sh(setup(W.abs .. "/s" .. n, mutate) .. (opts.fns or FNS) .. "\n" .. (opts.lane or LANE) .. [[
start_expert_serve_fail_soft >/dev/null 2>&1 || true
wait
cargo=$(grep -c '^cargo' "$EVENTS")
serve=none
grep -q "^serve $W/img/" "$EVENTS" && serve=image
grep -q "^serve $W/home/" "$EVENTS" && serve=local
order=$(cut -d' ' -f1 "$EVENTS" | uniq | paste -sd- -)
echo "rc=$_fe_rc cargo=$cargo serve=$serve order=${order:-none}"
]])
end

-- spec-index-ensure.sh's binary choice, with a checkout build under CARGO_TARGET_DIR (what
-- resolve_plan_binary answers first in a forge). Prints "bin=<image|target|other> cargo=<calls>".
local function sie(mutate, fn)
    n = n + 1
    return sh(setup(W.abs .. "/s" .. n, mutate) .. [[
ROOT="$P"
export CARGO_TARGET_DIR="$W/target"
. "]] .. ROOT .. [[/scripts/plan-binary-probe.sh"
]] .. (fn or SIE) .. [[
b="$(_sie_plan_binary)" || b=""
case "$b" in "$W/img/"*) b=image ;; "$W/target/"*) b=target ;; *) b="other:$b" ;; esac
echo "bin=$b cargo=$(grep -c '^cargo' "$EVENTS")"
]])
end
local function arm(name, want, got) T:arm(name, got == want, got) end

local CRATE_COMMIT = [[printf '// newer\n' >> crates/tillandsias-plan/src/main.rs; git commit -qam newer]]

arm("1 unchanged checkout: image binary, no cargo", "rc=0 cargo=0 serve=local order=serve", scenario())
arm("2 an unrelated commit is unchanged", "rc=0 cargo=0 serve=local order=serve",
    scenario([[printf 'x\n' >> README; git commit -qam docs]]))
arm("3 a newer crate commit builds in the background, serve not blocked", "rc=1 cargo=1 serve=image order=serve-cargo",
    scenario(CRATE_COMMIT .. "\ncat > \"$W/bin/cargo\" <<'X'\n#!/bin/sh\ni=0; while ! grep -q ^serve \"$EVENTS\" && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done\necho \"cargo $*\" >> \"$EVENTS\"\nexit 1\nX"))
arm("4 uncommitted crate changes are newer", "rc=1 cargo=1",
    scenario([[printf '// dirty\n' >> crates/tillandsias-plan/src/main.rs]]):match("^rc=%d cargo=%d"))
arm("5 no recorded commit is newer", "rc=1 cargo=1",
    scenario([[: > "$W/img/source-commit"]]):match("^rc=%d cargo=%d"))
arm("6 newer with a cached build restores before serve, no cargo", "rc=2 cargo=0 serve=local order=serve",
    scenario(CRATE_COMMIT .. "\n" .. [[
cp "$W/img/tillandsias-plan" "$W/cache/tillandsias-plan"
]], { fns = FNS .. [[
_forge_experts_source_hash "$P/crates/tillandsias-plan" "$P" > "$W/cache/source-hash"
]] }))
arm("9 spec-index-ensure on an unchanged checkout: the image binary, no cargo", "bin=image cargo=0", sie())
arm("10 spec-index-ensure on a newer crate: the checkout's build", "bin=target cargo=0", sie(CRATE_COMMIT))
-- 16/17 LOW MEMORY (2764-kezp): a 4 GiB guest never starts the build; the floor is adjustable.
local SMALL = CRATE_COMMIT .. "\nprintf 'MemTotal: 3979264 kB\\n' > \"$W/meminfo\""
arm("16 a newer crate on a 4 GiB guest: no cargo, served by the image binary", "rc=1 cargo=0 serve=image order=serve", scenario(SMALL))
arm("17 CONTROL the same guest with the memory floor at 0 does build", "rc=1 cargo=1",
    scenario(SMALL .. "\nexport FORGE_EXPERTS_BUILD_MIN_MEM_MB=0"):match("^rc=%d cargo=%d"))

-- NEGATIVE CONTROLS: the same fixture must go red when the rule is removed.
arm("7 MUTATION the pre-2683 lane (synchronous build) invokes cargo before serve",
    "rc=0 cargo=1 serve=image order=cargo-serve",
    scenario(nil, { lane = "        _fe_rc=0\n        ensure_forge_experts >>/dev/null 2>&1 || true\n" }))
local function swap(s, from, to)
    local a, b = s:find(from, 1, true)
    if not a then T:refuse("mutation-anchor-missing", from) end
    return s:sub(1, a - 1) .. to .. s:sub(b + 1)
end
arm("8 MUTATION a helper verdict that always says newer invokes cargo", "rc=1 cargo=1",
    scenario(nil, { fns = swap(FNS, '"image "*) return 1 ;;', '"never "*) return 1 ;;') }):match("^rc=%d cargo=%d"))
arm("11 MUTATION spec-index-ensure without the image rule (pre-2683) takes the checkout's build",
    "bin=target cargo=0", sie(nil, "_sie_plan_binary() { resolve_plan_binary; }\n"))


-- 12/13 THE STAGER LEAVES NO UNTRACKED IMAGE SOURCE (land run 268): record_source_commit, cut
-- from scripts/build-forge-plan-bin.sh, runs in a scratch checkout carrying this tree's real
-- .gitignore, next to the other files the stager (and flake.nix stagePlanBin) writes under
-- images/. `git status --porcelain images/` must be empty, or hash-image-sources.lua refuses
-- every later candidate on the landing host. The negative control drops the ignore line.
local STAGER_SRC = "\n" .. fs.read("scripts/build-forge-plan-bin.sh"):gsub("\r\n", "\n")
local RSC = (function()
    local a = STAGER_SRC:find("\nrecord_source_commit() {\n", 1, true)
    local b = a and STAGER_SRC:find("\n}\n", a, true)
    if not b then T:refuse("function-not-found", "record_source_commit") end
    return STAGER_SRC:sub(a + 1, b + 2)
end)()
local GITIGNORE = fs.read(".gitignore"):gsub("\r\n", "\n")
local function stage_porcelain(ignore)
    n = n + 1
    local w = W.abs .. "/s" .. n
    return sh("set -u\nP='" .. w .. "/proj'\n" .. [[
git init -q -b main "$P"
git -C "$P" config user.email fixture@example.invalid; git -C "$P" config user.name fixture
git -C "$P" config commit.gpgsign false
mkdir -p "$P/crates/tillandsias-plan/src" "$P/images/default/policy-bin"
printf 'fn main() {}\n' > "$P/crates/tillandsias-plan/src/main.rs"
printf 'tracked\n' > "$P/images/default/policy-bin/README"
]] .. "cat > \"$P/.gitignore\" <<'GITIGNORE_EOF'\n" .. ignore .. "\nGITIGNORE_EOF\n" .. [[
git -C "$P" add -A; git -C "$P" commit -qm base
ROOT="$P"
SOURCE_COMMIT="$ROOT/images/default/policy-bin/source-commit"
]] .. RSC .. [[
record_source_commit
printf 'bin\n' > "$P/images/default/policy-bin/tillandsias-plan"
printf 'stamp\n' > "$P/images/default/policy-bin/.stamp"
[ -s "$SOURCE_COMMIT" ] || echo "source-commit-not-written"
echo "porcelain=[$(git -C "$P" status --porcelain images/ | paste -sd, -)]"
]])
end
arm("12 the stager's writes under images/ are all ignored: porcelain empty", "porcelain=[]",
    stage_porcelain(GITIGNORE))
local without, hits = GITIGNORE:gsub("\nimages/default/policy%-bin/source%-commit\n", "\n")
if hits ~= 1 then T:refuse("mutation-anchor-missing", "images/default/policy-bin/source-commit in .gitignore") end
arm("13 MUTATION without the source-commit ignore line the file is left untracked",
    "porcelain=[?? images/default/policy-bin/source-commit]", stage_porcelain(without))

-- 3073-dxh5: most projects have no plan crate. The image's binary is their expert, so that is
-- a healthy state; it is degraded only when that binary cannot answer.
local NO_CRATE = "git rm -rq crates; git commit -qm nocrate; rm -rf crates\n"
local function state(mutate)
    n = n + 1
    return sh(setup(W.abs .. "/s" .. n, NO_CRATE .. (mutate or "")) .. FNS .. [[
ensure_forge_experts >/dev/null 2>&1
echo "state=$(cat "$W/state/state") cargo=$(grep -c '^cargo' "$EVENTS")"
]])
end
arm("14 no plan crate, image binary answers: ready, no cargo", "state=ready cargo=0", state())
arm("15 no plan crate, image binary cannot answer: degraded(no-plan-crate)", "state=degraded:no-plan-crate cargo=0",
    state([[printf '#!/bin/sh\nexit 2\n' > "$W/img/tillandsias-plan"]]))

T:finish()
