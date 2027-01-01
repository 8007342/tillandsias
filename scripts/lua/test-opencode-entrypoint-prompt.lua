#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace spec:forge-opencode-onboarding, order:429, order:767-nkkq, order:2369-8vq3, order:2918-9caj, order:2957-d7vr
--
-- test-opencode-entrypoint-prompt.lua — which argv images/default/entrypoint-forge-opencode.sh hands the
-- harness. HERMETIC: the runner's environment is scrubbed, so a lane's own TILLANDSIAS_OPENCODE_PROMPT
-- cannot flip a case (it once did). The common lib and the supervisor are image content, so both are
-- redirected at stubs. Ported from the .sh of the same name.
--
-- Usage: tillandsias-plan script run scripts/lua/test-opencode-entrypoint-prompt.lua
-- Verdict: ok:opencode-entrypoint-prompt:<n> arms | violation:opencode-entrypoint-prompt:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("opencode-entrypoint-prompt")
local SH = fixture.posix_shell()
local SUBJECT = "images/default/entrypoint-forge-opencode.sh"
if not fs.exists(SUBJECT) then T:refuse("subject-missing") end
local src = fs.read(SUBJECT):gsub("\r\n", "\n")
local W = T:scratch()

local function redirect(s, from, to)
    if not s:find(from, 1, true) then T:refuse("redirect-anchor-missing", from) end
    return (s:gsub((from:gsub("%p", "%%%0")), (to:gsub("%%", "%%%%"))))
end
local function plant(name, body)
    body = redirect(body, "source /usr/local/lib/tillandsias/lib-common.sh", 'source "$FIXTURE_DIR/lib-common.sh"')
    body = redirect(body, "source /usr/local/lib/tillandsias/lib-local-models.sh", 'source "$FIXTURE_DIR/lib-local-models.sh"')
    body = redirect(body, "/home/forge/.config/opencode/config.json", '"$FIXTURE_DIR/config.json"')
    fs.write(W.rel .. "/" .. name, redirect(body, "/usr/local/bin/harness-supervisor", '"$FIXTURE_DIR"/supervisor-stub'))
end
plant("entry.sh", src)
-- $1 is the harness NAME; the command starts at $2, as in the real supervisor.
fs.write(W.rel .. "/supervisor-stub", '#!/usr/bin/env bash\nshift\nexec "$@"\n')
fs.write(W.rel .. "/opencode-fake", '#!/usr/bin/env bash\n{ for a in "$@"; do printf "[%s]" "$a"; done; printf "\\n"; } >> "$FIXTURE_DIR/calls"\nexit "${OPENCODE_FAKE_EXIT:-0}"\n')
fs.write(W.rel .. "/openspec-fake", "#!/usr/bin/env bash\nexit 0\n")
local lib = { 'OC_BIN="$FIXTURE_DIR/opencode-fake"', 'OS_BIN="$FIXTURE_DIR/openspec-fake"', 'PROJECT_DIR="$FIXTURE_DIR/project"', "curl() { return 1; }" }
for _, f in ipairs{ "trace_lifecycle", "populate_hot_paths", "clone_project_from_mirror", "require_opencode", "require_openspec",
    "apply_opencode_config_overlay", "prepare_opencode_vault_auth", "opencode_actual_auth_ok", "ensure_forge_prebuilt_tools",
    "start_flaky_installs", "ensure_forge_harnesses", "inject_startup_context", "export_ssh_env", "export_project_env",
    "configure_git_identity", "show_banner", "find_project_dir" } do lib[#lib + 1] = f .. "() { :; }" end
fs.write(W.rel .. "/lib-common.sh", table.concat(lib, "\n") .. "\n")
fs.mkdir(W.rel .. "/project")
-- 2918-9caj: the REAL lib-local-models.sh (its run-selection is under test), with the
-- functions that would reach Lemonade, start the router or rewrite the config made no-ops.
local LIBLM = "images/default/lib-local-models.sh"
if not fs.exists(LIBLM) then T:refuse("subject-missing", LIBLM) end
local quiet = {}
for _, f in ipairs{ "lemonade_export_no_proxy", "lemonade_opencode_config", "opencode_router_start", "opencode_router_limits",
    "opencode_first_turn_prompt", "opencode_cloud_agents_config", "local_models_lane_prepare", "local_models_default_agent",
    "local_models_offline_defaults" } do quiet[#quiet + 1] = f .. "() { :; }" end
fs.write(W.rel .. "/lib-local-models.sh", fs.read(LIBLM):gsub("\r\n", "\n") .. "\n" .. table.concat(quiet, "\n") .. "\n")
local LOCAL_CFG = '{"model":"lemonade-router/auto","small_model":"lemonade-router/auto","default_agent":"Router LemonadeLocal",'
    .. '"agent":{"Router LemonadeLocal":{"model":"lemonade-router/auto","mode":"primary"}}}\n'
local CLOUD_CFG = '{"model":"opencode/big-pickle","small_model":"opencode/gpt-5-nano",'
    .. '"agent":{"Router LemonadeLocal":{"model":"lemonade-router/auto","mode":"primary"}}}\n'

local RUN = 'cd "$1" || exit 96; export FIXTURE_DIR="$(pwd)" HOME="$(pwd)"; rm -f calls\n'
    .. 'chmod +x supervisor-stub opencode-fake openspec-fake\n"$BASH" "./$2" </dev/null\n'
local function launch(env_, entry)
    fs.write(W.rel .. "/config.json", env_.CFG or LOCAL_CFG)
    env_.CFG = nil
    local e = { PATH = env.get("PATH") }
    for k, v in pairs(env_) do e[k] = v end
    local r = proc.run{ argv = { SH, "-s", "--", W.abs, entry or "entry.sh" }, stdin = RUN, env = e, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "OPENCODE_*" } }
    local calls = fs.exists(W.rel .. "/calls") and fs.read(W.rel .. "/calls"):gsub("\r", "") or ""
    return calls, r.code, "rc=" .. tostring(r.code) .. " calls=" .. calls .. " " .. (r.stderr or ""):sub(1, 300), r.stdout or ""
end

-- 2957-d7vr: an unattended prompt ends with the completion-token request (the
-- wording is the entrypoint's OC_COMPLETION_SUFFIX constant, read from the source).
local SUFFIX = src:match('\n%s*OC_COMPLETION_SUFFIX="([^"\n]+)"')
if not SUFFIX then T:refuse("subject-missing", "OC_COMPLETION_SUFFIX") end
local function asked(p) return p .. "\n\n" .. SUFFIX end
local P = "Use the /forge-continuous-enhancement skill"
local calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = P }
T:arm("1 a prompt runs in OpenCode's run mode", calls == "[run][--auto][" .. asked(P) .. "]\n" and rc == 0, got)
calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = "exit probe", OPENCODE_FAKE_EXIT = "37" }
T:arm("2 and its exit code is the lane's", rc == 37 and calls == "[run][--auto][" .. asked("exit probe") .. "]\n", got)
calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = "structured probe", TILLANDSIAS_AGENT_RESULT_FORMAT = "json" }
T:arm("3 structured output is asked for only when wanted", calls == "[run][--auto][--format][json][" .. asked("structured probe") .. "]\n", got)
calls, rc, got = launch{}
T:arm("4 no prompt is OpenCode with no arguments", calls == "\n" and rc == 0, got)

-- 2918-9caj: the Local Models lane runs the prompt on the agent and model its config names.
local LM = "[run][--auto][--agent][Router LemonadeLocal][--model][lemonade-router/auto][" .. asked(P) .. "]\n"
calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = P, TILLANDSIAS_OPENCODE_LANE = "local-models" }
T:arm("6 --local-models --prompt passes --agent <default_agent> --model lemonade-router/auto", calls == LM and rc == 0, got)
local out
calls, rc, got, out = launch{ TILLANDSIAS_OPENCODE_PROMPT = P, TILLANDSIAS_OPENCODE_LANE = "local-models", CFG = CLOUD_CFG }
T:arm("7 a cloud model under --local-models is refused by token and opencode never runs",
    calls == "" and rc == 78 and out:find("refused:local-models:cloud-model-selected:opencode/big-pickle", 1, true) ~= nil,
    "stdout=" .. out:sub(-400) .. " " .. got)
calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = P, CFG = CLOUD_CFG }
T:arm("8 CONTROL without --local-models the prompted argv is the plain lane's", calls == "[run][--auto][" .. asked(P) .. "]\n" and rc == 0, got)
-- 10 (2957-d7vr) the suffix is in the --prompt argv only: the prompt arg ENDS with it, once, and
--    the TUI (no prompt) argv carries none of it.
calls, rc, got = launch{ TILLANDSIAS_OPENCODE_PROMPT = P }
local _, n = calls:gsub(SUFFIX:gsub("%p", "%%%0"), "")
local tui = launch{}
T:arm("10 the completion suffix is appended in --prompt mode only, once, at the end; the TUI argv has none",
    n == 1 and calls:sub(-(#SUFFIX + 2)) == SUFFIX .. "]\n" and tui == "\n" and not tui:find("DONE", 1, true), got)

-- MUTATION
local function mutant(name, from, to) plant(name, redirect(src, from, to)) end
mutant("noauto.sh", "--auto", "--ask")
calls, rc, got = launch({ TILLANDSIAS_OPENCODE_PROMPT = P }, "noauto.sh")
T:arm("5 MUTATION a run without --auto fails arm 1", calls ~= "" and not calls:find("[--auto]", 1, true), got)
mutant("nofmt.sh", "TILLANDSIAS_AGENT_RESULT_FORMAT", "TILLANDSIAS_NO_SUCH_FORMAT")
calls, rc, got = launch({ TILLANDSIAS_OPENCODE_PROMPT = P, TILLANDSIAS_AGENT_RESULT_FORMAT = "json" }, "nofmt.sh")
T:arm("5 MUTATION a lane that ignores the format fails arm 3", calls == "[run][--auto][" .. asked(P) .. "]\n", got)

T:finish()
