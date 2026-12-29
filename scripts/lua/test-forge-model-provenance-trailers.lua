#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2886-qv5i, spec:forge-git-identity-anonymization
--
-- test-forge-model-provenance-trailers.lua — every agent commit in a forge says which
-- models made it. The forge writes the Model:/Lane: trailers through its
-- prepare-commit-msg hook; the model is never asked to. Reference: tlatoani.net
-- c8cc245 (2026-12-15) came from the Local Models lane with no model trailer at all.
-- Design: plan/issues/model-provenance-design-2026-12-16.md.
--
--   1 the image installs images/default/model-provenance.sh as
--     tillandsias-model-provenance, executable
--   2 Claude Code transcripts: one Model: line per model and agent, inside the window
--     only, <synthetic> skipped, Lane: cloud
--   3 OpenCode's opencode.db (the 1.19.6 schema measured 2026-12-16): local models give
--     Lane: local; a local plus a cloud model give Lane: mixed (needs sqlite3)
--   4 no session data prints `Model: unknown reason=no-session`, never a guess
--   5 opt-out: off prints `reason=opt-out`, none prints nothing
--   6 the hook appends the helper's lines on an agent commit, keeps an existing
--     Model: line, and adds none without an agent
--   7 the hook's marker is model-provenance-v1, so forges holding the old hook reinstall
--
-- Verdict: ok:forge-model-provenance-trailers:<n> arms | violation:forge-model-provenance-trailers:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-model-provenance-trailers")
local SH = fixture.posix_shell()
local W = T:scratch()

local HELPER = "images/default/model-provenance.sh"
local CF = fs.read("images/default/Containerfile") or ""
T:arm("1 the helper exists", fs.exists(HELPER), HELPER)
T:arm("1 the image installs it as tillandsias-model-provenance",
    CF:find("COPY model-provenance.sh /usr/local/bin/tillandsias-model-provenance", 1, true) ~= nil
        and CF:find("/usr/local/bin/tillandsias-model-provenance \\", 1, true) ~= nil, "Containerfile")
if not fs.exists(HELPER) then T:finish() return end
fs.write(W.rel .. "/helper.sh", fs.read(HELPER))

local function run(body, e)
    local envs = { HOME = W.abs .. "/home", GIT_CONFIG_NOSYSTEM = "1", GIT_CEILING_DIRECTORIES = W.abs:match("^(.*)/"),
        TILLANDSIAS_OPENCODE_DB = W.abs .. "/none.db", TILLANDSIAS_CLAUDE_PROJECTS = W.abs .. "/none" }
    for k, v in pairs(e or {}) do envs[k] = v end
    fs.write(W.rel .. "/run.sh", body)
    local r = T:run{ SH, W.abs .. "/run.sh", cwd = W.abs, env = envs, env_unset = { "TILLANDSIAS_*", "GIT_*", "XDG_DATA_HOME" } }
    return (r.stdout or ""), "rc=" .. tostring(r.code) .. " " .. ((r.stdout or "") .. (r.stderr or "")):gsub("\n", " | ")
end
local function helper(args, e) return run('"' .. SH .. '" "' .. W.abs .. '/helper.sh" ' .. (args or "") .. "\n", e) end

-- 2: Claude Code. Window starts 2026-12-15T00:00:00Z = 1797292800.
local SINCE = "--since-epoch 1797292800"
fs.mkdir(W.rel .. "/cc/proj")
fs.write(W.rel .. "/cc/proj/s.jsonl", table.concat({
    '{"type":"assistant","timestamp":"2026-12-14T23:00:00.000Z","message":{"model":"claude-old-1"}}',
    '{"type":"assistant","timestamp":"2026-12-15T10:00:00.000Z","message":{"model":"claude-opus-5-5"}}',
    '{"type":"assistant","timestamp":"2026-12-15T10:01:00.000Z","message":{"model":"claude-opus-5-5"}}',
    '{"type":"assistant","isSidechain":true,"timestamp":"2026-12-15T10:02:00.000Z","message":{"model":"claude-haiku-5-5"}}',
    '{"type":"assistant","timestamp":"2026-12-15T10:03:00.000Z","message":{"model":"<synthetic>"}}',
    '{"type":"user","timestamp":"2026-12-15T10:04:00.000Z","message":{"content":"model"}}',
}, "\n") .. "\n")
local o, raw = helper(SINCE, { TILLANDSIAS_CLAUDE_PROJECTS = W.abs .. "/cc" })
T:arm("2 one line per Claude model and agent, with turns",
    o:find("Model: anthropic/claude-opus-5-5@unknown agent=main lane=cloud turns=2\n", 1, true)
        and o:find("Model: anthropic/claude-haiku-5-5@unknown agent=subagent lane=cloud turns=1\n", 1, true), raw)
T:arm("2 lines before the window and <synthetic> are skipped",
    not o:find("claude-old-1", 1, true) and not o:find("synthetic", 1, true), raw)
T:arm("2 Lane: cloud", o:find("Lane: cloud\n", 1, true) ~= nil, raw)

-- 3: OpenCode, the 1.19.6 store.
fs.write(W.rel .. "/has-sqlite.sh", "command -v sqlite3 >/dev/null\n")
local has_sqlite = (T:run{ SH, W.abs .. "/has-sqlite.sh" }.code == 0)
if not has_sqlite then
    out.line("skip: arm 3 needs sqlite3 (present in the forge image)")
else
    local function msg(p, m, a, ms) return string.format(
        [[INSERT INTO message(data) VALUES('{"role":"assistant","agent":"%s","providerID":"%s","modelID":"%s","time":{"created":%d}}');]], a, p, m, ms) end
    local t0 = 1797292800 * 1000
    fs.write(W.rel .. "/oc.sql", table.concat({
        "CREATE TABLE message(data text);",
        msg("lemonade", "Qwen4-35B-A3B", "lemon-coder", t0 + 1000),
        msg("lemonade", "Qwen4-35B-A3B", "lemon-coder", t0 + 2000),
        msg("lemonade-router", "auto", "router", t0 + 3000),
        msg("lemonade", "Old-Model", "build", t0 - 1000),
        [[INSERT INTO message(data) VALUES('{"role":"user","agent":"build","model":{"providerID":"lemonade","modelID":"Qwen4-35B-A3B"},"time":{"created":]] .. (t0 + 500) .. "}}');",
    }, "\n") .. "\n")
    run('sqlite3 "' .. W.abs .. '/oc.db" < "' .. W.abs .. '/oc.sql"\n')
    o, raw = helper(SINCE, { TILLANDSIAS_OPENCODE_DB = W.abs .. "/oc.db" })
    T:arm("3 the Local Models lane is named per agent (the c8cc245 case)",
        o:find("Model: lemonade/Qwen4-35B-A3B@unknown agent=lemon-coder lane=local turns=2\n", 1, true)
            and o:find("Model: lemonade-router/auto@unknown agent=router lane=local turns=1\n", 1, true)
            and not o:find("Old-Model", 1, true), raw)
    T:arm("3 Lane: local", o:find("Lane: local\n", 1, true) ~= nil, raw)
    o, raw = helper(SINCE, { TILLANDSIAS_OPENCODE_DB = W.abs .. "/oc.db", TILLANDSIAS_CLAUDE_PROJECTS = W.abs .. "/cc" })
    T:arm("3 a local and a cloud model give Lane: mixed", o:find("Lane: mixed\n", 1, true) ~= nil, raw)
end

o, raw = helper(SINCE)
T:arm("4 no session data says so", o == "Model: unknown reason=no-session\nLane: unknown\n", raw)

o, raw = helper(SINCE, { TILLANDSIAS_MODEL_PROVENANCE = "off", TILLANDSIAS_CLAUDE_PROJECTS = W.abs .. "/cc" })
T:arm("5 off is visible in the trailer", o == "Model: unknown reason=opt-out\nLane: unknown\n", raw)
o, raw = helper(SINCE, { TILLANDSIAS_MODEL_PROVENANCE = "none", TILLANDSIAS_CLAUDE_PROJECTS = W.abs .. "/cc" })
T:arm("5 none prints nothing", o == "", raw)

-- 6: the hook, extracted from its heredoc in lib-common.sh.
local LC = fs.read("images/default/lib-common.sh") or ""
local hook = LC:match("_install_agent_trailer_hook%(%) {.-cat > \"%$hook_file\" <<%-'HOOK'\n(.-)\nHOOK\n")
T:arm("6 the hook body is found", hook ~= nil, "no HOOK heredoc in _install_agent_trailer_hook")
if hook then
    fs.mkdir(W.rel .. "/bin")
    fs.write(W.rel .. "/bin/tillandsias-model-provenance",
        "#!/bin/sh\necho 'Model: lemonade/Qwen4-35B-A3B@unknown agent=lemon-coder lane=local turns=2'\necho 'Lane: local'\n")
    fs.write(W.rel .. "/hook", hook .. "\n")
    T:must{ "chmod", "+x", W.abs .. "/bin/tillandsias-model-provenance", W.abs .. "/hook" }
    local repo = T:git_repo("r")
    local function commit(msg, e)
        local env = {}
        for k, v in pairs(e or {}) do env[k] = v end
        local body = 'export PATH="$PWD/bin:$PATH"\ncd "' .. repo.abs .. '"\ngit config core.hooksPath "' .. W.abs .. '/hooks"\nmkdir -p "' .. W.abs .. '/hooks"\n'
            .. 'cp "' .. W.abs .. '/hook" "' .. W.abs .. '/hooks/prepare-commit-msg"\n'
            .. 'git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "' .. msg .. '"\ngit log -1 --format=%B\n'
        return run(body, env)
    end
    o, raw = commit("agent work", { TILLANDSIAS_AGENT_NAME = "OpenCode", TILLANDSIAS_GENERATED_BY = "tool=opencode" })
    T:arm("6 an agent commit carries the Model: and Lane: lines",
        o:find("\nModel: lemonade/Qwen4-35B-A3B@unknown agent=lemon-coder lane=local turns=2\n", 1, true)
            and o:find("\nLane: local\n", 1, true) and o:find("\nGenerated-By: tool=opencode\n", 1, true), raw)
    o, raw = commit("agent work\n\nModel: anthropic/claude-opus-5-5@unknown", { TILLANDSIAS_AGENT_NAME = "OpenCode" })
    T:arm("6 an existing Model: line is kept and not duplicated",
        select(2, o:gsub("\nModel: ", "")) == 1 and o:find("claude-opus-5-5", 1, true), raw)
    o, raw = commit("operator work")
    T:arm("6 no agent, no Model: line", not o:find("Model:", 1, true), raw)
end

T:arm("7 the hook marker is model-provenance-v1",
    LC:find('grep -q "model-provenance-v1" "$hook_file"', 1, true) ~= nil and (hook or ""):find("model-provenance-v1", 1, true) ~= nil,
    "install marker and hook body")
T:finish()
