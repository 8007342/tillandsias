-- @trace order:2719-rjry
--
-- common.agent_seed_world — a shell world in which lib-common.sh's seed_*
-- functions run as they do in the image: the named functions, the
-- _agent_seed/_agent_seed_write wrappers they call, lua/agent-config-seed.lua
-- BESIDE the sourced lib.sh (the wrapper resolves it from BASH_SOURCE), and a
-- bin/ holding tillandsias-plan to put first on PATH.
--
-- Functions are cut from images/default/lib-common.sh at HEAD, or from `lib`
-- when given (a parity fixture passes the pre-port text). Each name must be
-- found: a world missing its subject refuses, it never runs nothing and
-- agrees with everything.
--
--   local world = require("common.agent_seed_world")
--   local w = world.build(T, { "seed_claude_bypass_consent" }, { stub = "trace_lifecycle() { :; }\n" })
--   -- w.lib (abs, to source), w.bin (abs, to prepend to PATH), w.dir

local fixture = require("common.fixture")
local M = {}

M.WRAPPERS = { "_agent_seed", "_agent_seed_write" }

-- The text of `name() {` ... the first `}` at column 0, or nil.
function M.cut(lib, name)
    return ("\n" .. lib):match("\n(" .. name:gsub("[%-%.]", "%%%0") .. "%(%) {\n.-\n}\n)")
end

-- opts.lib: the lib-common.sh text to cut from (default: the working tree's);
-- opts.stub: shell prepended (default: a no-op trace_lifecycle);
-- opts.wrappers = false: do not add _agent_seed/_agent_seed_write;
-- opts.plan: the plan binary (default fixture.plan_binary(); "" = none, the
-- world then has an EMPTY bin/ so PATH finds no runner there).
function M.build(T, names, opts)
    opts = opts or {}
    local lib = opts.lib or fs.read("images/default/lib-common.sh")
    local d = T:scratch("seed-world")
    local body = { opts.stub or "trace_lifecycle() { :; }\n" }
    local want = {}
    if opts.wrappers ~= false then for _, n in ipairs(M.WRAPPERS) do want[#want + 1] = n end end
    for _, n in ipairs(names) do want[#want + 1] = n end
    for _, n in ipairs(want) do
        local f = M.cut(lib, n)
        if not f then T:refuse("no-subject", n .. "() is not in the lib text this world was built from") end
        body[#body + 1] = f
    end
    fs.mkdir(d.rel .. "/lua")
    fs.mkdir(d.rel .. "/bin")
    fs.write(d.rel .. "/lua/agent-config-seed.lua", fs.read("images/default/lua/agent-config-seed.lua"))
    fs.write(d.rel .. "/lib.sh", table.concat(body))
    local plan = opts.plan
    if plan == nil then plan = fixture.plan_binary() end
    if plan ~= "" then T:must{ "ln", "-sf", plan, d.abs .. "/bin/tillandsias-plan" } end
    return { dir = d, lib = d.abs .. "/lib.sh", bin = d.abs .. "/bin", plan = plan }
end

return M
