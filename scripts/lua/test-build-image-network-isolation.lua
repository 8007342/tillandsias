-- @env PATH HOME
-- @trace order:1955-chrn, order:2410-g5vq
--
-- test-build-image-network-isolation.lua — a podman build argv never pairs --isolation chroot with
-- a network other than host. Ported from the .sh of the same name (2410-g5vq).
--
-- WHY (1955-chrn). podman refuses that pair outright ("cannot set --network other than host with
-- --isolation chroot"), and chroot is build-image.sh's default, so 1955-hq7k's unconditional
-- --network=private failed every image build (mirror-sshd-posture-shape and
-- mirror-host-cert-and-sshd-shape went red in the v56.11.3.1 release gate).
--
--   1 chroot -> build_network_args prints nothing
--   2 oci    -> build_network_args prints --network=private (the 1955-hq7k fix kept)
--   3 STATIC build-image.sh adds no --network of its own outside the helper, and resolves
--            BUILD_ISOLATION before it asks the helper
--
-- Usage: tillandsias-plan script run scripts/lua/test-build-image-network-isolation.lua
-- Verdict: ok:build-network-isolation:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("build-network-isolation")
local SH = fixture.posix_shell()
local LIB, BI = "scripts/lib/build-network.sh", "scripts/build-image.sh"

local function args(iso)
    local r = T:run{ SH, "-s", "--", iso, stdin = '. "' .. LIB .. '" || exit 3\ndeclare -F build_network_args >/dev/null || exit 4\nbuild_network_args "$1"\n', timeout_ms = 30000, refusal_ok = true }
    return r.code, text.trim(r.stdout or "")
end
local c, o = args("chroot")
T:arm("1 chroot builds carry no --network", c == 0 and o == "", "rc=" .. tostring(c) .. " out=" .. o)
c, o = args("oci")
T:arm("2 oci builds keep --network=private", c == 0 and o == "--network=private", "rc=" .. tostring(c) .. " out=" .. o)

local iso, use, raw, n = nil, nil, {}, 0
for l in (fs.read(BI) .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if not iso and l:match("^BUILD_ISOLATION=") then iso = n end
    if not use and l:find('build_network_args "$BUILD_ISOLATION"', 1, true) then use = n end
    if l:find("--network", 1, true) and not l:match("^%s*#") then raw[#raw + 1] = n .. ":" .. l end
end
T:arm("3 build-image.sh takes its build network only from the helper, after BUILD_ISOLATION",
    iso ~= nil and use ~= nil and iso < use and #raw == 0,
    "iso=" .. tostring(iso) .. " use=" .. tostring(use) .. " raw=" .. table.concat(raw, " | "))
T:finish()
