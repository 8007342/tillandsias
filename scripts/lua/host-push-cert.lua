#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1313-prin, order:2893-rhv7, spec:git-mirror-service, spec:tillandsias-vault
-- @env HOME XDG_CONFIG_HOME TILLANDSIAS_HOST_PUSH_HOST TILLANDSIAS_VAULT_ADDR TILLANDSIAS_VAULT_CACERT
-- @env TILLANDSIAS_HOST_CA_KNOWN_HOSTS TILLANDSIAS_PROJECT
--
-- host-push-cert.lua — mint THIS host's ssh push certificate on demand, and
-- refuse anything that is not exactly what was asked for. Ported from
-- tillandsias-host-push-cert.sh.
--
-- Usage: tillandsias-plan script run scripts/lua/host-push-cert.lua
--
-- ON DEMAND: the certificate lives 30 minutes and a workstation pushes a few
-- times a day, so it is minted at push time and nothing runs in between.
--
-- NO KEYRING: the AppRole document was written to a 0600 file when the host was
-- provisioned, and this reads that file. A secret-service call here can abort
-- gnome-keyring 50 (1265-8qr6).
--
-- WHAT THE MATERIAL CAN DO: sign with ssh-client-signer/sign/host-<host>, and
-- nothing else. It reads no token, and signs for no other host.
--
-- SECRETS GO TO curl ON STDIN, never in argv: a command line is readable by
-- other processes while curl runs.
--
-- CHECKED HERE TOO: Vault's role permits one principal, and the certificate it
-- returns is read back before it is installed. A refused one leaves the
-- installed certificate as it was.
--
-- Verdict (one line):
--   ok:host-push-cert:<cert> known_hosts=<file> alias=<name>    0
--   ok:host-push-cert:<cert> known_hosts=ABSENT:<file>          0  (usable; host check not wired)
--   skip:host-push-cert:no-ssh-keygen                           0
--   fail:host-push-cert:<cause>                                 1  (nothing was installed)

local function fail(cause) verdict.emit("fail:host-push-cert:" .. cause, 1) end
local function setting(name, default)
    local v = env.get(name) or ""
    return v ~= "" and v or default
end
local function run(argv, stdin) return proc.run{ argv = argv, stdin = stdin or "", timeout_ms = 60000 } end
-- These files are outside the repository, where fs.read does not reach.
local function read(path)
    local r = run{ "cat", "--", path }
    return r.ok and r.stdout or nil
end
-- The value at a path of a JSON answer, when it is a non-empty string.
local function pick(body, ...)
    local ok, v = pcall(json.parse, body or "")
    for _, k in ipairs{ ... } do v = ok and type(v) == "table" and v[k] or nil end
    return type(v) == "string" and v ~= "" and v or nil
end

local HOST = setting("TILLANDSIAS_HOST_PUSH_HOST")
if not HOST then
    local r = run{ "hostname", "-s" }
    if not r.ok then r = run{ "hostname" } end
    HOST = text.trim(r.stdout or "")
end
if HOST == "" then fail("no-host-name") end

local HOME = env.get("HOME") or ""
local BASE = setting("XDG_CONFIG_HOME", HOME .. "/.config") .. "/tillandsias/host-push"
local KEY = BASE .. "/" .. HOST .. ".ed25519"
local CERT, DOC = KEY .. "-cert.pub", BASE .. "/" .. HOST .. ".approle.json"
local VAULT = setting("TILLANDSIAS_VAULT_ADDR", "https://127.0.0.1:8201")
local CA = setting("TILLANDSIAS_VAULT_CACERT", HOME .. "/.local/state/tillandsias/ca/intermediate.crt")
local PRINCIPAL = "til:host-push:" .. HOST

if run{ "ssh-keygen", "-?" }.status == "spawn_failed" then verdict.skip("host-push-cert:no-ssh-keygen") end
local doc = read(DOC)
if not doc then fail("no-approle-document:" .. DOC) end
if not read(CA) then fail("no-ca:" .. CA) end
local role_id, secret_id = pick(doc, "role_id"), pick(doc, "secret_id")
if not (role_id and secret_id) then fail("approle-document-incomplete") end

-- The key never leaves this host, and is kept: certificates are what expire.
if not read(KEY .. ".pub") then
    if run{ "test", "-e", KEY }.ok then fail("no-public-key") end
    if not run{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", PRINCIPAL, "-f", KEY }.ok then fail("keygen") end
end
local public = text.trim(read(KEY .. ".pub") or "")
if public == "" then fail("no-public-key") end

-- ---- Vault --------------------------------------------------------------------
-- One curl config on stdin: the body, and the token when there is one.
local function quoted(s) return '"' .. s:gsub('[\\"]', "\\%0") .. '"' end
local function post(path, body, token)
    local config = "data = " .. quoted(json.encode(body)) .. "\n"
    if token then config = config .. "header = " .. quoted("X-Vault-Token: " .. token) .. "\n" end
    local r = run({ "curl", "-sS", "--cacert", CA, "-X", "POST", "-K", "-", VAULT .. path }, config)
    if not r.ok then log.raw("[host-push-cert] " .. path .. ": " .. text.trim(r.stderr ~= "" and r.stderr or tostring(r.why or r.status))) end
    return r.stdout
end
local token = pick(post("/v1/auth/approle/login", { role_id = role_id, secret_id = secret_id }), "auth", "client_token")
if not token then fail("approle-login-refused") end
local answer = post("/v1/ssh-client-signer/sign/host-" .. HOST,
    { public_key = public, cert_type = "user", valid_principals = PRINCIPAL }, token)
local signed = pick(answer, "data", "signed_key")
if not signed then
    local ok, v = pcall(json.parse, answer or "")
    local errors = ok and type(v) == "table" and type(v.errors) == "table" and table.concat(v.errors, "; ") or ""
    fail("sign-refused:" .. (errors ~= "" and errors:gsub("%s+", " ") or "no-signed-key"))
end

-- ---- read it back before installing it --------------------------------------------
-- The file sits beside the installed one, so the move is a rename.
local TMP = CERT .. ".new"
local function reject(cause) run{ "rm", "-f", "--", TMP } fail(cause) end
if not run({ "tee", TMP }, text.trim(signed) .. "\n").ok or not run{ "chmod", "600", TMP }.ok then reject("cert-unwritable") end
local dump = run{ "ssh-keygen", "-L", "-f", TMP }.stdout or ""
if not dump:find("user certificate", 1, true) then reject("not-a-user-certificate") end
local principals, inside = {}, false
for _, l in ipairs(text.lines(dump)) do
    if l:find("^%s*Principals:") then inside = true
    elseif l:find("^%s*Critical Options:") or l:find("^%s*Extensions:") then inside = false
    elseif inside and l:find("%S") then principals[#principals + 1] = text.trim(l) end
end
if #principals ~= 1 then reject("principal-count:" .. #principals) end
if principals[1] ~= PRINCIPAL then reject("wrong-principal:" .. principals[1]) end
if not run{ "mv", "-f", "--", TMP, CERT }.ok then reject("cert-install") end

-- ---- host verification: trust the CA, never a pinned key ------------------------------
-- Each mirror rebuild mints a new host key, so a pinned one breaks and teaches
-- people to turn checking off. The forge's gitconfig writer keeps the CA line;
-- this copies that file. Its name is what the caller passes as HostKeyAlias:
-- the host certificate is for git-<mirror-id>, which 127.0.0.1 never matches.
local source = setting("TILLANDSIAS_HOST_CA_KNOWN_HOSTS",
    HOME .. "/.cache/tillandsias/forge-gitconfig/" .. setting("TILLANDSIAS_PROJECT", "tillandsias") .. ".known_hosts")
local known, hosts, alias = BASE .. "/known_hosts", read(source), nil
if hosts and run{ "cp", "-f", "--", source, known }.ok and run{ "chmod", "600", known }.ok then
    for _, l in ipairs(text.lines(hosts)) do alias = alias or l:match("^@cert%-authority%s+(%S+)") end
end
if alias then verdict.emit("ok:host-push-cert:" .. CERT .. " known_hosts=" .. known .. " alias=" .. alias, 0) end
verdict.emit("ok:host-push-cert:" .. CERT .. " known_hosts=ABSENT:" .. source, 0)
