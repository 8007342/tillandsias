-- @trace order:1118-d3b6, order:2332-rxkr, order:2719-psdf
--
-- test-inference-engine-pinned-and-npu-honest.lua — the inference engine is pinned and its
-- digest verified before it is executed, and NPU state is reported. Ported from the .sh of
-- the same name (2332-rxkr). STATIC, code only (a comment quoting the old URL is not the
-- defect); no download. Since 2719-psdf the engine is Lemonade (lemonade-lane.sh); the
-- entrypoint keeps the NPU banner.
--
--   1 no releases/latest download          2 a concrete version, and the URL uses it
--   3 every accepted arch has a digest     4 checksummed, three refusals, no skip
--   5 verified before unpacking            6 NPU state is a computed value
--   7 CONTROL the spec still has NPU rows
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-engine-pinned-and-npu-honest.lua
-- Verdict: ok:inference-engine-pinned-and-npu-honest:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("inference-engine-pinned-and-npu-honest")
local function code_of(path)
    local lines = {}
    for l in (fs.read(path):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        if not l:match("^%s*#") then lines[#lines + 1] = l end
    end
    return "\n" .. table.concat(lines, "\n") .. "\n"
end
local EP = code_of("images/inference/entrypoint.sh")
local CODE = code_of("images/inference/lemonade-lane.sh")
local function has(s) return text.contains(CODE, s) end
local function at(s) return CODE:find(s, 1, true) end

T:arm("1 no releases/latest download in live code", not has("releases/latest/download") and not text.contains(EP, "releases/latest/download"), "found")
T:arm("2a a concrete engine version is pinned", CODE:find('LEMONADE_VERSION="%d+%.%d+%.%d+"') ~= nil, "no pinned LEMONADE_VERSION")
T:arm("2b the download URL is built from it", has("releases/download/v${LEMONADE_VERSION}/"), "the pin does not reach the fetch")
local arches, bare = 0, {}
for arch in CODE:gmatch('LEMONADE_ARCH="([a-z0-9]+)"') do
    arches = arches + 1
    local hex = CODE:match('LEMONADE_ARCH="' .. arch .. '";%s*LEMONADE_SHA256="([0-9a-f]+)"')
    if not hex or #hex ~= 64 then bare[#bare + 1] = arch end
end
T:arm("3 every accepted arch carries a 64-hex digest", arches >= 2 and #bare == 0, "arches=" .. arches .. " without: " .. table.concat(bare, " "))
T:arm("4a the payload is checksummed", has("sha256sum"), "no sha256sum")
for _, s in ipairs{ "engine-integrity-refused:no-pinned-digest", "engine-integrity-refused:no-verifier", "engine-integrity-refused:payload-digest-mismatch" } do
    T:arm("4b refuses: " .. s, has(s), "that path falls through and executes the payload")
end
T:arm("4c a missing verifier is not skipped", not has("skipping checksum verification"), "found")
local v, x = at("payload-digest-mismatch"), at("tar -xzf")
T:arm("5 the digest is checked before the archive is unpacked", v ~= nil and x ~= nil and v < x, "verify=" .. tostring(v) .. " extract=" .. tostring(x))
T:arm("6 NPU state is a computed value the banner reports", EP:find("\n%s*NPU_STATUS=") ~= nil and EP:find("%${?NPU_STATUS") ~= nil, "no NPU_STATUS computed and printed")
T:arm("7 CONTROL the spec still has NPU rows", fs.read("openspec/specs/inference-container/spec.md"):upper():find("NPU", 1, true) ~= nil, "arm 6 pins telemetry for a removed requirement")
T:finish()
