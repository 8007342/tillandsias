-- @trace order:2775-rq38
--
-- common/shell.lua — THE one way a Lua script runs embedded POSIX shell.
--
--   local sh = require "common.shell"
--   local r = sh.run("resolve-policy", body, { args = {...}, cwd =, env =, stdin =, timeout_ms =, strict = true })
--   r.outcome   -- "ran" | "failed" | "could-not-run" (common.proc), plus every proc.run field
--   local out = sh.must("name", body, opts)   -- stdout, or raises naming the outcome and why
--
-- THE BODY RUNS AS A FILE, NEVER ON STDIN. `bash -s` reads the script from the
-- same stdin its children inherit, so a child that reads stdin (cat, read, ssh,
-- a podman exec) EATS THE REST OF THE SCRIPT and the lines after it never run,
-- silently (the 1520-zjmk class). Here the body is written under the scratch
-- root and run as `<posix_shell> <file> args...`; the child's stdin is EMPTY
-- unless opts.stdin is given.
--
-- strict (default true) prepends `set -euo pipefail`, so a failing producer in
-- a pipeline (`false | true`) is a failure, not a success. Pass strict = false
-- for a body that sources a file written without -u in mind, and say why.
--
-- posix_shell: Git's bash.exe on native Windows (from `git --exec-path`), else
-- "bash"; the same rule as common.fixture.posix_shell, kept here so a non-test
-- decider does not depend on the fixture library.
--
-- Scratch: reuses the script's declared scratch root, else declares
-- <repo>/target/plan-scratch, else $TMPDIR/plan-shell. Each body file is
-- removed after it runs.

local cp = require "common.proc"
local M = {}

local BASH
function M.posix_shell()
    if BASH == nil then
        BASH = "bash"
        local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
        local ep = text.trim(r.stdout or "")
        if ep:find("^%a:/.*/libexec/git%-core$") then
            BASH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe"))
        end
    end
    return BASH
end

local DIR, seq = nil, 0
local function dir()
    if DIR then return DIR end
    if not scratch.root() then
        local ok = pcall(scratch.declare, "target/plan-scratch")
        -- 2780-6qj5: the fallback runs when the caller judges ANOTHER repo (the
        -- runner roots there, where target/plan-scratch is absent). env.get
        -- raises for a name the consumer did not declare, so read TMPDIR
        -- without making every consumer declare it.
        if not ok then
            -- 2801-i2bv: scratch.declare_temp declares temp_dir()/plan-shell,
            -- the temp root declare accepts, with no env read. "/tmp" was that
            -- root only on Linux; on macOS ($TMPDIR=/var/folders/...) it was
            -- refused and every consumer run from another repo died. A plan
            -- binary from before declare_temp keeps the old path.
            if scratch.declare_temp then
                scratch.declare_temp("plan-shell")
            else
                local got, t = pcall(env.get, "TMPDIR")
                local tmp = (got and t ~= nil and t ~= "") and t or "/tmp"
                -- 2815-heta: on a host whose TMPDIR is not /tmp (and a consumer
                -- that did not declare TMPDIR) this legacy declare is refused
                -- with an opaque scratch.declare message, read as script-error.
                -- The binary is what is missing: say so, as could-not-run.
                local dok, derr = pcall(scratch.declare, tmp .. "/plan-shell")
                if not dok then
                    io.stderr:write("why  this tillandsias-plan predates scratch.declare_temp (2801-i2bv), and the legacy fallback "
                        .. tmp .. "/plan-shell was refused: " .. tostring(derr) .. "\n")
                    io.stderr:write("remedy  rebuild tillandsias-plan (cargo build --release -p tillandsias-plan) and rerun\n")
                    verdict.emit("could-not-run:common-shell:plan-binary-lacks-declare_temp", 3)
                end
            end
        end
    end
    -- a per-process leaf, so two scripts sharing a root cannot collide
    local leaf = "common-shell-" .. hash.sha256(tostring({}) .. tostring(os and os.time and os.time() or "")):sub(1, 12)
    -- native Windows: scratch.mkdir answers a \\?\C:\... path, which bash cannot open (rc 127;
    -- doris, msys 2026-12-11). The same rewrite as fixture.plain_path (2158-vrb7), inlined so
    -- common.shell needs no other module.
    local abs = scratch.mkdir(leaf)
    local unc = type(abs) == "string" and abs:match("^\\\\%?\\UNC\\(.*)$")
    local drv = type(abs) == "string" and abs:match("^\\\\%?\\(%a:.*)$")
    if unc then abs = "//" .. unc:gsub("\\", "/") elseif drv then abs = drv:gsub("\\", "/") end
    DIR = { rel = leaf, abs = abs }
    return DIR
end

function M.run(name, body, opts)
    opts = opts or {}
    local d = dir()
    seq = seq + 1
    local file = d.rel .. "/" .. (name:gsub("[^%w%-_.]", "_")) .. "-" .. seq .. ".sh"
    local strict = opts.strict ~= false
    scratch.write(file, (strict and "set -euo pipefail\n" or "") .. body .. (body:sub(-1) == "\n" and "" or "\n"))
    local argv = { M.posix_shell(), d.abs .. "/" .. file:match("[^/]+$") }
    for _, a in ipairs(opts.args or {}) do argv[#argv + 1] = a end
    local r = cp.run{ argv = argv, cwd = opts.cwd, env = opts.env, timeout_ms = opts.timeout_ms or 120000,
        stdin = opts.stdin or "" }
    pcall(scratch.rm, file)
    r.name = name
    return r
end

function M.must(name, body, opts)
    local r = M.run(name, body, opts)
    if r.outcome ~= "ran" then
        error("common.shell " .. name .. ": " .. r.outcome .. " (" .. tostring(r.why) .. ")"
            .. ((r.stderr or "") ~= "" and (": " .. (r.stderr:gsub("\n.*", ""))) or ""), 2)
    end
    return r.stdout or ""
end

return M
