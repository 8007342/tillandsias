#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2774-d5e3
--
-- check-no-loopback-ip-literal.lua — refuses a NEW numeric loopback literal
-- (127.0.0.1) in images/default CODE. Project rule: pretty addresses, names
-- never 127.0.0.1 — `localhost` on a bare host, the enclave service name in a
-- forge. Two defaults (lib-embed-endpoint.sh, lib-dev-env.sh) shipped the
-- numeric form and a host session reported
-- unreachable:embed-endpoint:http://127.0.0.1:11434/v1 (2774-d5e3).
--
-- POPULATION: every file under <root>/images/default except prose:
-- *.md, *.md.tmpl, and the cheatsheets/ and skills/ trees (docs that quote
-- other tools' output). A comment line (#, //, --) does not count; a file
-- whose name starts with test- or ends _test/.test does not count.
--
-- ALLOWED (each with its reason; a new entry needs one):
--   entrypoint-forge-opencode-web.sh `serve --hostname 127.0.0.1`, `UPSTREAM=127.0.0.1:4097`
--   sse-keepalive-proxy.js `'127.0.0.1:4097'`
--     a LISTENER bind and its paired upstream. Inside the forge `localhost`
--     resolves ::1 FIRST (podman /etc/hosts), so a bind by name lands on ::1
--     only; not proven safe for opencode's server, left numeric.
--   config-overlay/opencode/config.json `http://127.0.0.1:11436/v1`
--     expert-serve binds 127.0.0.1 only (expert_serve.rs) and opencode's
--     fetch is not proven to fall back from ::1 to IPv4; left numeric.
--
-- Usage: check-no-loopback-ip-literal.lua [root]   (root defaults to .)
--   ok:no-loopback-ip-literal:<files scanned>
--   violation:no-loopback-ip-literal:<n> new literal(s)   (each printed first)

local root = (args and args[1]) or arg and arg[1] or "."
if root == "" then root = "." end
local base = root .. "/images/default"

local ALLOW = {
    ["entrypoint-forge-opencode-web.sh"] = { "serve --hostname 127.0.0.1 ", "UPSTREAM=127.0.0.1:4097" },
    ["sse-keepalive-proxy.js"] = { "'127.0.0.1:4097'" },
    ["config-overlay/opencode/config.json"] = { "\"http://127.0.0.1:11436/v1\"" },
}

local function prose(rel)
    return rel:match("%.md$") or rel:match("%.md%.tmpl$")
        or rel:match("^cheatsheets/") or rel:match("^skills/")
end
local function testfile(rel)
    local name = rel:match("([^/]+)$") or rel
    return name:match("^test%-") or name:match("_test%.") or name:match("%.test%.")
end
local function allowed(rel, line)
    for _, needle in ipairs(ALLOW[rel] or {}) do
        if line:find(needle, 1, true) then return true end
    end
    return false
end

local r = proc.run{ argv = { "grep", "-rnI", "-F", "127.0.0.1", base }, timeout_ms = 30000 }
if r.status ~= "exited" or (r.code ~= 0 and r.code ~= 1) then
    verdict.emit("could-not-run:no-loopback-ip-literal:grep rc " .. tostring(r.code), 3)
end
local bad = 0
for l in (r.stdout or ""):gmatch("[^\n]+") do
    local path, _, body = l:match("^(.-):(%d+):(.*)$")
    if path then
        local rel = path:sub(#base + 2)
        local code = body:gsub("^%s+", "")
        local comment = code:match("^#") or code:match("^//") or code:match("^%-%-")
        if not prose(rel) and not testfile(rel) and not comment and not allowed(rel, body) then
            bad = bad + 1
            out.line("blocked:loopback-ip-literal:images/default/" .. rel .. ": " .. code)
        end
    end
end
if bad > 0 then
    out.line("  why: names, never 127.0.0.1 — pretty addresses; the enclave is reached by name (2774-d5e3)")
    out.line("  remedy: spell it localhost (bare host) or the enclave service name; a listener-coupled site goes in ALLOW with its reason")
    verdict.emit("violation:no-loopback-ip-literal:" .. bad .. " new literal(s) — use localhost or the enclave service name", 1)
end
verdict.emit("ok:no-loopback-ip-literal:clean", 0)
