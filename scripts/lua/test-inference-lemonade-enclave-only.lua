-- @trace order:2555-xx2m, order:2557-9tjn, spec:inference-container
--
-- test-inference-lemonade-enclave-only.lua — the Lemonade Server of the inference
-- image is pinned and verified, reached by its enclave name only, never published to the
-- host, and locked to one GPU runtime. STATIC over the Containerfile, the lane script and
-- the launcher; no download, no container.
--
--   1 a concrete Lemonade version          2 every arch has a 64-hex digest
--   3 verified before unpacking, at first run (2589-lmfr), never at image creation
--               4 forges get the enclave NAME, never an IP
--   5 the launcher publishes no Lemonade port to the host
--   6 the lane pins one backend and locks fetching (2557)
--   7 no opt-out of its own: lemond is the only server (2719-psdf); a host
--     without local inference sets TILLANDSIAS_NO_LOCAL_INFERENCE instead
--   8 CONTROL the spec still has the enclave-only requirement
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-enclave-only.lua
-- Verdict: ok:inference-lemonade-enclave-only:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("inference-lemonade-enclave-only")

local function code(path)
    local out = {}
    for l in (fs.read(path):gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        if not l:match("^%s*#") and not l:match("^%s*//") then out[#out + 1] = l end
    end
    return "\n" .. table.concat(out, "\n") .. "\n"
end

local CF = code("images/inference/Containerfile")
local LANE = code("images/inference/lemonade-lane.sh")
local LL = code("crates/tillandsias-headless/src/lemonade_lane.rs")
local MAIN = code("crates/tillandsias-headless/src/main.rs")

-- 2589-lmfr: the engine is fetched at FIRST RUN by the lane (image creation is
-- microdnf-only), so the pin and the verify live in lemonade-lane.sh.
T:arm("1 a concrete Lemonade version is pinned", LANE:find('LEMONADE_VERSION="%d+%.%d+%.%d+"') ~= nil, "no pinned LEMONADE_VERSION")
local bare = {}
for _, a in ipairs{ "x64", "arm64" } do
    local hex = LANE:match('LEMONADE_ARCH="' .. a .. '";%s*LEMONADE_SHA256="([0-9a-f]+)"')
    if not hex or #hex ~= 64 then bare[#bare + 1] = a end
end
T:arm("2 x64 and arm64 each carry a 64-hex digest", #bare == 0, "without: " .. table.concat(bare, " "))
local v = LANE:find("payload-digest-mismatch", 1, true)
local x = LANE:find("tar -xzf", 1, true)
T:arm("3a the digest is checked before the archive is unpacked", v ~= nil and x ~= nil and v < x, "verify=" .. tostring(v) .. " extract=" .. tostring(x))
for _, r in ipairs{ "no-pinned-digest", "no-verifier", "payload-digest-mismatch" } do
    T:arm("3b refuses: " .. r, text.contains(LANE, "engine-integrity-refused:" .. r), "that path falls through to an unverified engine")
end
T:arm("3c image creation downloads no Lemonade archive", not text.contains(CF, "lemonade.tar.gz"), "the Containerfile still fetches the engine")

T:arm("4a the forge URL is the enclave name", text.contains(LL, 'ENCLAVE_LEMONADE_URL: &str = "http://inference:13305/api/v1"'), "ENCLAVE_LEMONADE_URL is not http://inference:13305/api/v1")
T:arm("4b the launcher hands forges that URL", text.contains(MAIN, "lemonade_lane::forge_lemonade_url()"), "main.rs never sets TILLANDSIAS_LEMONADE_URL from forge_lemonade_url")
T:arm("5 the launcher names no Lemonade port (nothing to publish)", not text.contains(MAIN, "13305"), "main.rs mentions 13305: a host publish of the enclave Lemonade?")

T:arm("6a the lane pins one llama.cpp backend", text.contains(LANE, '"llamacpp.backend=$_tlp_backend"'), "no llamacpp.backend pin")
T:arm("6b the lane locks fetching another backend", text.contains(LANE, "no_fetch_executables=true"), "no no_fetch_executables=true")
T:arm("6e the lane bounds the context (auto would reserve ~30 GB)", LANE:find('"ctx_size=${TILLANDSIAS_LEMONADE_CTX:-', 1, true) ~= nil, "no ctx_size bound")
T:arm("6c the lane keeps several models resident", LANE:find("max_loaded_models=", 1, true) ~= nil, "no max_loaded_models")
T:arm("6d ROCm is never the automatic choice", not LANE:find("echo rocm", 1, true), "the auto path can pick rocm")
T:arm("7 the lane has no opt-out of its own (2719-psdf: lemond is the only server)", not text.contains(LANE, "TILLANDSIAS_LEMONADE:-1"), "TILLANDSIAS_LEMONADE=0 would leave the container serving nothing")

local spec = "openspec/changes/enclave-lemonade-linux/specs/inference-container/spec.md"
local live = "openspec/specs/inference-container/spec.md"
local s = (fs.exists and fs.exists(spec)) and fs.read(spec) or fs.read(live)
T:arm("8 CONTROL the spec still requires the enclave-only lane", s:find("enclave", 1, true) ~= nil and s:find("13305", 1, true) ~= nil, "arms 4-5 pin a removed requirement")
T:finish()
