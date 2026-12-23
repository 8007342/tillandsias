-- test-lean-setup-lake-links.lua — every Lean project's .lake is a link into
-- the project cache before any Lean program runs (order 3056-9scd).
--
-- Usage, inside the built lean image (its lua and lfs):
--   lua test-lean-setup-lake-links.lua [<lean-setup.lua, default /usr/local/lib/tillandsias/lean-setup.lua>]
-- Prints ok:lean-setup-lake-links:<n>/<n>, or a FAIL line per arm and exits 1.
--
-- macuahuitl 2026-12-22: the lean-mcp front ran from the checkout root
-- (src/lean) while the Lean project was src/lean/lean, so the front found no
-- project, linked nothing, and the `lake serve` it started made a real .lake
-- on the tmpfs.
-- NEGATIVE CONTROL (verified 2026-12-22): with the lean-setup.lua before
-- 3056-9scd, the two link arms fail (no .lake is made below the root) and so does
-- the warning arm.
--
-- @trace spec:lean-forge-toolchain, order:3056-9scd

local lfs = require "lfs"
local setup = arg[1] or "/usr/local/lib/tillandsias/lean-setup.lua"
local tmp = (os.getenv("TMPDIR") or "/tmp") .. "/lake-links-" .. tostring(os.time())
local SRC, CACHE = tmp .. "/src", tmp .. "/lake"

local function sh(cmd)
    local p = assert(io.popen(cmd .. " 2>&1; echo rc=$?"))
    local out = p:read("a"); p:close()
    return tonumber(out:match("rc=(%d+)%s*$")), out
end
local function touch(p) local f = assert(io.open(p, "w")); f:write(""); f:close() end
local function mode(p) return lfs.symlinkattributes(p, "mode") end
local function target(p) return lfs.symlinkattributes(p, "target") end

sh("rm -rf '" .. tmp .. "'")
-- The checkout root holds a Lean project one level down, and another below it.
assert(sh("mkdir -p '" .. SRC .. "/lean/lean' '" .. SRC .. "/lean/demo/proofs' '" .. CACHE .. "' '" .. SRC .. "/web/node_modules/x'") == 0)
touch(SRC .. "/lean/lean/lean-toolchain")
touch(SRC .. "/lean/demo/proofs/lakefile.toml")
touch(SRC .. "/web/node_modules/x/lean-toolchain") -- skipped: node_modules
-- A project whose .lake is already a real directory keeps it, with a warning.
assert(sh("mkdir -p '" .. SRC .. "/old/.lake'") == 0)
touch(SRC .. "/old/lean-toolchain")

local env = "TILLANDSIAS_LEAN_SRC_ROOT='" .. SRC .. "' TILLANDSIAS_LEAN_LAKE_DIR='" .. CACHE .. "' "
-- The first Lean process: lean-lsp-mcp from the checkout ROOT.
local rc, out = sh("cd '" .. SRC .. "/lean' && " .. env .. "lua '" .. setup .. "' lean-lsp-mcp")

local arms, fails = 0, 0
local function arm(name, ok, detail)
    arms = arms + 1
    if not ok then
        fails = fails + 1
        print("FAIL:" .. name .. ": " .. tostring(detail))
    end
end

arm("setup admits lean-lsp-mcp", rc == 0, "rc=" .. tostring(rc) .. " " .. out)
arm("lean/.lake below the checkout root is a link to its cache",
    mode(SRC .. "/lean/lean/.lake") == "link" and target(SRC .. "/lean/lean/.lake") == CACHE .. "/lean__lean",
    tostring(mode(SRC .. "/lean/lean/.lake")) .. " -> " .. tostring(target(SRC .. "/lean/lean/.lake")))
arm("a project two levels down is linked too",
    target(SRC .. "/lean/demo/proofs/.lake") == CACHE .. "/lean__demo__proofs",
    tostring(target(SRC .. "/lean/demo/proofs/.lake")))
arm("node_modules is not searched", mode(SRC .. "/web/node_modules/x/.lake") == nil,
    tostring(mode(SRC .. "/web/node_modules/x/.lake")))
arm("a real .lake is kept, with the move warning",
    mode(SRC .. "/old/.lake") == "directory" and out:find("old/.lake is a directory on the ~/src tmpfs", 1, true) ~= nil,
    tostring(mode(SRC .. "/old/.lake")) .. " " .. out)

sh("rm -rf '" .. tmp .. "'")
if fails > 0 then os.exit(1) end
print(string.format("ok:lean-setup-lake-links:%d/%d", arms, arms))
