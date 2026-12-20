-- @trace order:2679-uemx, order:770-ifeg, order:1005-m6rz
--
-- common.policybin — build tillandsias-policy and return the first policy
-- binary that RUNS, for the thin drivers ported from the cheatsheet .sh
-- wrappers (fetch-cheatsheet-source, regenerate-cheatsheet-index). Same steps
-- as check-cheatsheet-tiers.lua (2241-chtr) did inline:
--
--   cargo resolves through common.cargosites (PATH, $CARGO_HOME/bin,
--   $HOME/.cargo/bin; 1005-m6rz)
--   RUN-DON'T-STAT (770-ifeg): $CARGO_TARGET_DIR/debug then target/debug, each
--   bare then .exe; a candidate that cannot execute (rc 126/127, or no spawn)
--   is not a candidate, so another platform's artifact on a shared checkout is
--   skipped instead of exec'd into "Exec format error".
--
-- M.resolve(root) -> bin | nil, reason
--   reason is "cargo-absent", "build-failed:<stderr>" or "not-runnable".

local M = {}

local function runs(bin, a)
    local p = proc.run{ argv = { bin, a }, timeout_ms = 60000 }
    return p.code ~= nil and p.code ~= 126 and p.code ~= 127
end

function M.resolve(root)
    local cargo = require("common.cargosites").resolve(function(bin) return runs(bin, "--version") end)
    if not cargo then return nil, "cargo-absent" end
    local b = proc.run{ argv = { cargo, "build", "--quiet", "--manifest-path", root .. "/Cargo.toml", "-p", "tillandsias-policy" },
        timeout_ms = 1800000 }
    if not b.ok then return nil, "build-failed:" .. (b.stderr or "") end
    local ctd = env.get("CARGO_TARGET_DIR") or ""
    if ctd ~= "" and not ctd:find("^/") and not ctd:find("^%a:") then ctd = root .. "/" .. ctd end
    local dirs = {}
    if ctd ~= "" then dirs[#dirs + 1] = ctd .. "/debug" end
    dirs[#dirs + 1] = root .. "/target/debug"
    for _, d in ipairs(dirs) do
        for _, c in ipairs({ d .. "/tillandsias-policy", d .. "/tillandsias-policy.exe" }) do
            if runs(c, "--help") then return c end
        end
    end
    return nil, "not-runnable"
end

-- The repository root: git's answer, else the runner's own cwd.
function M.root()
    local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
    local r = text.trim(top.stdout or "")
    if not top.ok or r == "" then return "." end
    return r
end

-- Resolve or end the script with the .sh's own refusal, exit 1.
function M.resolve_or_refuse(root)
    local bin, why = M.resolve(root)
    if bin then return bin end
    if why and why:find("^build%-failed:") then log.raw(why:sub(14)) end
    verdict.emit("refused:no-runnable-tillandsias-policy (" .. tostring(why)
        .. "; probed target/debug and CARGO_TARGET_DIR by execution)", 1)
end

-- Run the policy subcommand and relay its streams (stderr, then stdout).
-- Returns its exit code; the caller emits the verdict line the door requires
-- as the last line, after the binary's own output, as 2241-chtr's port does.
function M.exec(bin, sub, root, args, call_env)
    local argv = { bin, sub, "--repo-root", root }
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    local p = proc.run{ argv = argv, env = call_env, timeout_ms = 1800000 }
    if (p.stderr or "") ~= "" then log.raw((p.stderr:gsub("\n$", ""))) end
    for _, l in ipairs(text.lines(p.stdout or "")) do out.line(l) end
    return p.code or 1
end

return M
