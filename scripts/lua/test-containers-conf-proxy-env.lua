#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:923-rmtw, order:801-kqme, spec:proxy-container
-- @env PATH HOME
--
-- test-containers-conf-proxy-env.lua — fixture for
-- scripts/lua/check-containers-conf-proxy-env.lua. The nine arms are the ones
-- the shell checker carried as its own `fixture` mode before the port:
--   1 a stale [engine] env proxy block is drift (the pre-801-kqme list)
--   2 a COMMENTED block is still drift (measured on yoga)
--   3 a converged conf is ok
--   4 NC: a [containers] env proxy and a non-proxy [engine] env are clean
--   5 an absent conf is ok (the canonical state)
--   6 a reintroduced create-only writer in the source is its own drift token
--   7 a source with no converger is unavailable
--   8 the REAL main.rs carries the converger and not the writer
--   9 grammar: exactly one well-formed stdout line
--
-- GRAMMAR ok:containers-conf-proxy-env-fixture:<n> arms | violation:containers-conf-proxy-env-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("containers-conf-proxy-env-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
local CHECK = ROOT .. "/scripts/lua/check-containers-conf-proxy-env.lua"
local W = T:scratch("conf")
local CONF, MAIN = W.abs .. "/conf", W.abs .. "/main.rs"

local function put(name, ...) fs.write(W.rel .. "/" .. name, table.concat({ ... }, "\n") .. "\n") end
local function run(extra)
    local e = { TILLANDSIAS_CONTAINERS_CONF = CONF }
    for k, v in pairs(extra or {}) do e[k] = v end
    local r = T:run{ PLAN, "script", "run", CHECK, env_unset = { "TILLANDSIAS_*" }, env = e, timeout_ms = 30000 }
    return r.stdout or "", r.code
end
local function expect(name, want, rc, extra)
    local o, c = run(extra)
    T:arm(name, text.trim(o) == want and c == rc, "got '" .. text.trim(o) .. "' rc=" .. tostring(c) .. ", want '" .. want .. "' rc=" .. rc)
end

put("conf", "[network]", 'dns_servers = ["1.1.1.1"]', "", "[engine]",
    'env = ["http_proxy=http://proxy:3128", "no_proxy=localhost,inference,proxy,git-service,tillandsias-git"]')
expect("1 a stale block is drift", "drift:containers-conf-proxy-env-present:1", 1)

put("conf", "[engine]", '#env = ["http_proxy=http://proxy:3128", "HTTP_PROXY=http://proxy:3128"]')
expect("2 a commented block is still drift", "drift:containers-conf-proxy-env-present:1", 1)

put("conf", "[network]", 'dns_servers = ["1.1.1.1"]', 'pasta_options = ["--ipv4-only"]')
expect("3 a converged conf is ok", "ok:containers-conf-proxy-env-absent", 0)

put("conf", "[containers]", 'env = ["http_proxy=http://mine:8080"]', "", "[engine]", 'env = ["EDITOR=vim"]', 'runtime = "crun"')
expect("4 NC another section's env and a non-proxy engine env are clean", "ok:containers-conf-proxy-env-absent", 0)

T:must{ "rm", "-f", CONF }
expect("5 an absent conf is ok", "ok:containers-conf-proxy-env-absent", 0)

put("conf", "[network]", 'dns_servers = ["1.1.1.1"]')
put("main.rs", "fn ensure_containers_conf_proxy_env(path: &Path) {}")
expect("6 a reintroduced writer is its own drift", "drift:compiled-writer-recreates-the-block", 1, { TILLANDSIAS_HEADLESS_MAIN = MAIN })

put("main.rs", "fn something_else() {}")
expect("7 a source with no converger is unavailable", "unavailable:no-converger-in-source", 2, { TILLANDSIAS_HEADLESS_MAIN = MAIN })

local real = fs.read("crates/tillandsias-headless/src/main.rs") or ""
T:arm("8 the shipped init path converges and does not recreate",
    real:find("fn ensure_containers_conf_no_proxy_env", 1, true) ~= nil and real:find("fn ensure_containers_conf_proxy_env", 1, true) == nil,
    "crates/tillandsias-headless/src/main.rs must define the converger and not the create-only writer")

put("conf", "[engine]", 'env = ["http_proxy=http://proxy:3128"]')
local o = run()
local n, good = 0, 0
for l in o:gmatch("[^\n]+") do
    n = n + 1
    if l == "ok:containers-conf-proxy-env-absent" or l:match("^drift:containers%-conf%-proxy%-env%-present:%d+$")
        or l == "drift:compiled-writer-recreates-the-block" or l:match("^unavailable:[a-z%-]+$") then good = good + 1 end
end
T:arm("9 grammar exactly one well-formed line", n == 1 and good == 1, "lines=" .. n .. " well-formed=" .. good .. ": " .. o)

T:finish()
