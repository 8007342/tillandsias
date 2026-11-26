-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_SKIP_STRESS
-- @trace order:1437-5czv, order:2410-g5vq
--
-- test-headless-env-lock-is-single.lua — exactly one crate-wide ENV_LOCK/ENV_LOCK2 mutex
-- definition exists under crates/tillandsias-headless/src, in test_support.rs. Ported from the
-- .sh of the same name (2410-g5vq).
--
-- WHY (1437-5czv). Two independent mutexes serialize nothing against each other, which is why
-- local_projects, remote_projects, tray::mod (two) and vault_bootstrap each kept their own for
-- years while resource_lock::tests::is_held_reflects_lock_lifecycle, which took none of them,
-- failed only in a full parallel run (1242-4x53).
--   1 STRUCTURAL exactly one static ENV_LOCK/ENV_LOCK2 definition, in test_support.rs
--   2 STRESS     the exact test/feature/thread shape that failed once on macuahuitl's full
--                parallel run passes 10/10 rounds (TILLANDSIAS_SKIP_STRESS=1 skips it, by name)
--
-- Usage: tillandsias-plan script run scripts/lua/test-headless-env-lock-is-single.lua
-- Verdict: ok:headless-env-lock:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("headless-env-lock")
local sites = {}
local r = proc.run{ argv = { "git", "ls-files", "--", "crates/tillandsias-headless/src" }, timeout_ms = 30000 }
for f in (r.stdout or ""):gmatch("[^\n]+") do
    if f:match("%.rs$") and fs.exists(f) then
        local n = 0
        for l in (fs.read(f) .. "\n"):gmatch("([^\n]*)\n") do
            n = n + 1
            if l:match("static%s+ENV_LOCK2?%s*:") then sites[#sites + 1] = f .. ":" .. n end
        end
    end
end
T:arm("1 exactly one ENV_LOCK definition, in test_support.rs",
    r.code == 0 and #sites == 1 and sites[1]:match("^crates/tillandsias%-headless/src/test_support%.rs:") ~= nil, table.concat(sites, " "))
if env.get("TILLANDSIAS_SKIP_STRESS") == "1" then
    out.line("skip: 2 headless-env-lock-stress: TILLANDSIAS_SKIP_STRESS=1")
else
    local ok, why = 0, {}
    for i = 1, 10 do
        local c = T:run{ "cargo", "test", "--quiet", "-p", "tillandsias-headless", "--features", "tray,listen-vsock",
            "mcp_connection_serves_browser_family_over_the_socket", "--", "--test-threads=8",
            timeout_ms = 1200000, env = { CARGO_TARGET_DIR = env.get("CARGO_TARGET_DIR") }, refusal_ok = true }
        if c.code == 0 then ok = ok + 1 else why[#why + 1] = "round " .. i .. ": " .. ((c.stdout or "") .. (c.stderr or "")):sub(-400) end
    end
    T:arm("2 the stress shape passes 10/10 rounds", ok == 10, ok .. "/10 " .. table.concat(why, " | "))
end
T:finish()
