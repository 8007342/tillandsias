#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1437-5czv, order:1242-4x53
--
-- test-headless-env-lock-is-single.lua — exactly one crate-wide ENV_LOCK/
-- ENV_LOCK2 mutex definition may exist under crates/tillandsias-headless/src,
-- and it must live in test_support.rs. Two independent mutexes serialize
-- nothing against each other, which is why local_projects, remote_projects,
-- tray::mod (ENV_LOCK and ENV_LOCK2) and vault_bootstrap each kept their own
-- for years while resource_lock::tests::is_held_reflects_lock_lifecycle, which
-- took none of them, failed only in a full parallel run (1242-4x53).
-- Lua port of the .sh fixture.
--
--   1 STRUCTURAL  exactly one `static ENV_LOCK[2]:` definition, in test_support.rs
--                 (pure file reads; always runs)
--   2 STRESS      the test/feature/thread shape that failed once on macuahuitl's
--                 full parallel run passes 10/10 rounds. Runs only with
--                 `-- --stress`: ten cargo test runs do not belong in every gate.
--                 The .sh ran it by default (opt out with TILLANDSIAS_SKIP_STRESS=1).
--
-- Usage: tillandsias-plan script run scripts/lua/test-headless-env-lock-is-single.lua [-- --stress]
-- Verdict: ok:headless-env-lock:<count> | violation:headless-env-lock:<count>

local NAME = "headless-env-lock"
local SRC = "crates/tillandsias-headless/src"
local stress = false
for _, a in ipairs(arg or {}) do if a == "--stress" then stress = true end end

local ok_walk, walked = pcall(fs.walk, SRC)
if not ok_walk or not walked then verdict.could_not_run(NAME, "cannot walk " .. SRC) end

local sites = {}
for _, f in ipairs(walked) do
    f = f:gsub("^%./", "")
    if f:match("%.rs$") then
        local ok_read, body = pcall(fs.read, f)
        if ok_read and body then
            for i, l in ipairs(text.lines(body)) do
                if l:match("static%s+ENV_LOCK2?%s*:") then sites[#sites + 1] = f .. ":" .. i end
            end
        end
    end
end
table.sort(sites)

local arm1 = #sites == 1 and sites[1]:sub(1, #(SRC .. "/test_support.rs:")) == SRC .. "/test_support.rs:"
if arm1 then
    out.line("arm 1 ok: exactly one ENV_LOCK definition, in test_support.rs")
else
    out.line("arm 1 FAILED: " .. #sites .. " ENV_LOCK/ENV_LOCK2 definition(s), not the required single test_support.rs one:")
    for _, s in ipairs(sites) do out.line("  " .. s) end
end

local arm2 = true
if stress then
    local rounds, ok_rounds = 10, 0
    for i = 1, rounds do
        local r = proc.run({ argv = { "cargo", "test", "--quiet", "-p", "tillandsias-headless",
            "--features", "tray,listen-vsock", "mcp_connection_serves_browser_family_over_the_socket",
            "--", "--test-threads=8" }, timeout_ms = 1800000 })
        if r.code == 0 then ok_rounds = ok_rounds + 1
        else out.line("round " .. i .. " FAILED:"); out.line((r.stdout or "") .. (r.stderr or "")) end
    end
    arm2 = ok_rounds == rounds
    out.line("arm 2 " .. (arm2 and "ok" or "FAILED") .. ": " .. ok_rounds .. "/" .. rounds .. " stress rounds passed")
else
    out.line("skip:headless-env-lock-stress:not-requested (pass -- --stress)")
end

if arm1 and arm2 then verdict.emit("ok:" .. NAME .. ":" .. #sites, 0) end
verdict.emit("violation:" .. NAME .. ":" .. #sites, 1)
