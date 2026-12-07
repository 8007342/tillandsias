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
--   8 NEGATIVE CONTROL an ancestor test that always says newer invokes cargo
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
local NEWER = cut("_forge_experts_checkout_newer_than_image")
local FNS = NEWER .. cut("forge_experts_use_image_binary") .. cut("_forge_experts_source_hash")
    .. cut("_forge_experts_probe_answer_surface") .. cut("_forge_experts_set_state")
    .. cut("ensure_forge_experts") .. cut("start_expert_serve_fail_soft")
local LANE = block("        _fe_rc=0\n", "        esac\n")
local W = T:scratch()

-- One scenario: a fresh checkout whose image was built at its first commit, then `mutate`, then
-- the lane and expert-serve exactly as start_forge_experts_async orders them. Prints
-- "rc=<n> cargo=<calls> serve=<image|built|none> order=<serve-first|cargo-first|serve-only|...>".
local n = 0
local function scenario(mutate, opts)
    opts = opts or {}
    n = n + 1
    local w = W.abs .. "/s" .. n
    local script = "set -u\nW='" .. w .. "'\n" .. [[
mkdir -p "$W/bin" "$W/img" "$W/home" "$W/state" "$W/cache"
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
esac
X
cat > "$W/bin/cargo" <<'X'
#!/bin/sh
echo "cargo $*" >> "$EVENTS"
exit 1
X
chmod +x "$W/img/tillandsias-plan" "$W/bin/cargo"
export EVENTS="$W/events" PATH="$W/bin:$PATH" HOME="$W/home"
export FORGE_EXPERTS_BIN_DIR="$W/home/.local/bin" FORGE_EXPERTS_STATE_DIR="$W/state"
export FORGE_IMAGE_PLAN_BIN="$W/img/tillandsias-plan" FORGE_IMAGE_PLAN_COMMIT_FILE="$W/img/source-commit"
export FORGE_EXPERTS_CACHE_DIR="$W/cache" TILLANDSIAS_EXPERT_SERVE_PORT=1 FORGE_EXPERT_CORPUS_SH="$W/none"
: > "$EVENTS"
trace_lifecycle() { printf '[%s] %s\n' "$1" "$2" >> "$W/trace"; }
tail() { :; }
export -f tail
cd "$P"
]] .. (mutate or "") .. "\n" .. (opts.fns or FNS) .. "\n" .. (opts.lane or LANE) .. [[
start_expert_serve_fail_soft >/dev/null 2>&1 || true
wait
cargo=$(grep -c '^cargo' "$EVENTS")
serve=none
grep -q "^serve $W/img/" "$EVENTS" && serve=image
grep -q "^serve $W/home/" "$EVENTS" && serve=local
order=$(cut -d' ' -f1 "$EVENTS" | uniq | paste -sd- -)
echo "rc=$_fe_rc cargo=$cargo serve=$serve order=${order:-none}"
]]
    local r = T:run{ SH, "-s", cwd = ROOT, env_unset = { "TILLANDSIAS_*", "FORGE_*", "CARGO_*" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, stdin = script }
    return text.trim(r.stdout or "") .. (r.code ~= 0 and (" exit=" .. tostring(r.code)) or "")
end
local function arm(name, want, got) T:arm(name, got == want, got) end

local CRATE_COMMIT = [[printf '// newer\n' >> crates/tillandsias-plan/src/main.rs; git commit -qam newer]]

arm("1 unchanged checkout: image binary, no cargo", "rc=0 cargo=0 serve=local order=serve", scenario())
arm("2 an unrelated commit is unchanged", "rc=0 cargo=0 serve=local order=serve",
    scenario([[printf 'x\n' >> README; git commit -qam docs]]))
arm("3 a newer crate commit builds in the background, serve not blocked", "rc=1 cargo=1 serve=image order=serve-cargo",
    scenario(CRATE_COMMIT .. "\ncat > \"$W/bin/cargo\" <<'X'\n#!/bin/sh\nsleep 1\necho \"cargo $*\" >> \"$EVENTS\"\nexit 1\nX"))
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

-- NEGATIVE CONTROLS: the same fixture must go red when the rule is removed.
arm("7 MUTATION the pre-2683 lane (synchronous build) invokes cargo before serve",
    "rc=0 cargo=1 serve=image order=cargo-serve",
    scenario(nil, { lane = "        _fe_rc=0\n        ensure_forge_experts >>/dev/null 2>&1 || true\n" }))
local always = NEWER:gsub("        return 1\n    fi\n    return 0\n}", "        return 0\n    fi\n    return 0\n}")
if always == NEWER then T:refuse("mutation-anchor-missing", "is-ancestor return 1") end
arm("8 MUTATION an ancestor test that always says newer invokes cargo", "rc=1 cargo=1",
    scenario(nil, { fns = FNS:gsub(NEWER:gsub("%p", "%%%0"), (always:gsub("%%", "%%%%"))) }):match("^rc=%d cargo=%d"))

T:finish()
