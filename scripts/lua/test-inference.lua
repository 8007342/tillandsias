-- @env PATH HOME XDG_RUNTIME_DIR TILLANDSIAS_LIVE_INFERENCE_FIXTURE
-- @trace spec:inference-container, spec:enclave-network
--
-- test-inference.lua — diagnostic: launch the inference container in
-- isolation, wait for its health check, and probe /api/version inside it.
-- Ported from scripts/test-inference.sh (order 2238-gpxz pays the carried
-- shell-to-lua item); same container, flags, mounts and probe.
--
-- Model cache: DELIBERATELY the real user cache, not a tempdir (order 438).
-- The cache holds multi-GB model blobs, so redirecting it would force a full
-- re-download on every run and the test would stop being run at all. A
-- simultaneous app run touching the same cache can race this test; accepted
-- because the model store is content-addressed and read-mostly.
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference.lua [-- <image>]
-- Verdict: ok:inference-diagnostic:healthy | blocked:inference-diagnostic:<why>
--          | could-not-run:inference-diagnostic:no-podman

local NAME = "tillandsias-diagnostic-inference"
local function podman(args, ms)
    local argv = { "podman" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = ms or 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), XDG_RUNTIME_DIR = env.get("XDG_RUNTIME_DIR") } })
end
local function cleanup() podman({ "rm", "-f", NAME }, 60000) end
local function tail_logs()
    local r = podman({ "logs", NAME }, 30000)
    local ls = text.lines((r.stdout or "") .. (r.stderr or ""))
    for i = math.max(1, #ls - 29), #ls do out.line(ls[i]) end
end
local function fail(why)
    tail_logs()
    cleanup()
    verdict.emit("blocked:inference-diagnostic:" .. why, 1)
end

-- @live-fixture TILLANDSIAS_LIVE_INFERENCE_FIXTURE
-- OPT-IN ONLY (2207-v7x2): this starts a REAL inference container against the
-- operator's real model cache, so a gate never runs it as a changed fixture.
if env.get("TILLANDSIAS_LIVE_INFERENCE_FIXTURE") ~= "1" then
    verdict.emit("could-not-run:inference-diagnostic:live-fixture-not-opted-in — set TILLANDSIAS_LIVE_INFERENCE_FIXTURE=1 to launch a real inference container", 3)
end

if podman({ "--version" }, 15000).code ~= 0 then
    verdict.emit("could-not-run:inference-diagnostic:no-podman", 3)
end

local version = text.trim(fs.read("VERSION") or "")
local image = arg[1]
if image == nil or image == "" then image = "tillandsias-inference:v" .. version end
local cache = env.get("HOME") .. "/.cache/tillandsias/models"

out.line("[diagnostic] Starting inference container isolation test...")
out.line("[diagnostic] Image: " .. image)
out.line("[diagnostic] Container: " .. NAME)
cleanup()
proc.run({ argv = { "mkdir", "-p", cache }, timeout_ms = 10000 })

out.line("[diagnostic] Launching container with model cache at: " .. cache)
local r = podman({ "run", "--detach", "--name", NAME, "--hostname", "inference",
    "--cap-drop=ALL", "--security-opt=no-new-privileges", "--userns=keep-id",
    "-v", cache .. ":/home/ollama/.ollama/models:rw",
    image }, 120000)
if r.code ~= 0 then
    out.line("[diagnostic] ERROR: failed to start inference container: " .. text.trim((r.stderr or "") .. (r.stdout or "")))
    cleanup()
    verdict.emit("blocked:inference-diagnostic:start-failed", 1)
end

out.line("[diagnostic] Waiting for container health...")
if podman({ "wait", "--condition=healthy", NAME }, 300000).code ~= 0 then
    out.line("[diagnostic] ERROR: inference container failed health check")
    fail("unhealthy")
end

-- 2719-psdf: lemond is the only server; :11434 is its Ollama-compatible routes
-- behind the image's caddy shim, so both are asked.
out.line("[diagnostic] Verifying Lemonade /api/v1/health and :11434 /api/version inside the container...")
if podman({ "exec", NAME, "curl", "-fsS", "-o", "/dev/null", "http://localhost:13305/api/v1/health" }, 60000).code ~= 0
    or podman({ "exec", NAME, "curl", "-fsS", "-o", "/dev/null", "http://localhost:11434/api/version" }, 60000).code ~= 0 then
    out.line("[diagnostic] ERROR: inference API probe failed")
    fail("api-probe-failed")
end

out.line("[diagnostic] Inference container is healthy: Lemonade answers on :13305 and :11434")
cleanup()
verdict.emit("ok:inference-diagnostic:healthy", 0)
