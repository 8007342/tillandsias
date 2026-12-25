#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME OS
-- @trace order:2893-rhv7, order:1313-prin, spec:git-mirror-service
--
-- test-host-push-cert.lua — host-push-cert.lua mints a certificate, keeps its
-- secrets off every command line, and installs nothing it should not.
--
-- The stub `curl` is the Vault: it logs its argv and its stdin, and signs with a
-- scratch CA through the real ssh-keygen. No Vault, no network, and nothing
-- under the real HOME is read.
--
--   1 MINT      the certificate is installed 0600, for one principal, and the verdict names it
--   2 SECRETS   secret_id and token reach curl, and are in no argv
--   3 KEY       a second mint keeps the key
--   4 REFUSED   each bad answer fails by name and leaves the installed certificate untouched
--   5 HOSTS     a CA known_hosts is copied and its alias named; without one, ABSENT
--   6 INPUTS    no document, an incomplete one, no CA: refused before Vault is asked
--
-- Verdict: ok:host-push-cert-fixture:<n> arms | violation:... | skip:...:no-ssh-keygen

local fixture = require "common.fixture"
local T = fixture.new("host-push-cert-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
if proc.run{ argv = { "ssh-keygen", "-?" }, timeout_ms = 10000 }.status == "spawn_failed" then T:skip("no-ssh-keygen") end
local W = T:scratch()
local H = "testhost"
local DIR = W.rel .. "/home/.config/tillandsias/host-push"
local KEY = DIR .. "/" .. H .. ".ed25519"
local CERT, DOC = KEY .. "-cert.pub", DIR .. "/" .. H .. ".approle.json"
local CA = W.rel .. "/home/.local/state/tillandsias/ca/intermediate.crt"
local HOSTS = W.rel .. "/home/.cache/tillandsias/forge-gitconfig/tillandsias.known_hosts"
for _, d in ipairs{ DIR, CA:match("^(.*)/"), HOSTS:match("^(.*)/"), W.rel .. "/bin" } do fs.mkdir(d) end
local GOOD = '{"role_id":"role-1","secret_id":"SECRET-ID-\\"q"}'
fs.write(DOC, GOOD); fs.write(CA, "ca\n")
T:must{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", W.abs .. "/signer" }
fs.write(W.rel .. "/bin/curl", [==[#!/usr/bin/env bash
W=']==] .. W.abs .. [==['
printf '%s\n' "$*" >> "$W/argv"; cat >> "$W/stdin"
for url in "$@"; do :; done
mode="$(cat "$W/mode")"; p=til:host-push:testhost; h=
case "$url:$mode" in
  */login:login) echo '{"errors":["invalid role or secret ID"]}'; exit 0 ;;
  */login:down) echo 'curl: (7) Failed to connect' >&2; exit 7 ;;
  */login:*) echo '{"auth":{"client_token":"VAULT-TOKEN"}}'; exit 0 ;;
  *:denied) echo '{"errors":["1 error occurred","permission denied"]}'; exit 0 ;;
  *:empty) exit 0 ;;
  *:garbage) echo '{"data":{"signed_key":"not a certificate"}}'; exit 0 ;;
  *:two) p="$p,root" ;;
  *:other) p=til:host-push:else ;;
  *:host) h=-h ;;
esac
cp "$W/home/.config/tillandsias/host-push/testhost.ed25519.pub" "$W/up.pub"
ssh-keygen -q -s "$W/signer" -I fixture $h -n "$p" -V +30m "$W/up.pub" >/dev/null 2>&1
printf '{"data":{"signed_key":"%s\\n"}}\n' "$(cat "$W/up-cert.pub")"
]==])
T:must{ "chmod", "+x", W.abs .. "/bin/curl" }
local function mint(mode)
    fs.write(W.rel .. "/mode", mode); fs.write(W.rel .. "/argv", ""); fs.write(W.rel .. "/stdin", "")
    local r = T:run{ PLAN, "script", "run", "scripts/lua/host-push-cert.lua", cwd = ROOT, env_unset = { "TILLANDSIAS_*", "XDG_*" },
        env = { PATH = W.abs .. "/bin:" .. env.get("PATH"), HOME = W.abs .. "/home", TILLANDSIAS_HOST_PUSH_HOST = H } }
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end
local function mode_of(p) return (T:run{ "ls", "-l", p }.stdout or ""):sub(1, 10) end
-- Git Bash on Windows cannot show a 0600: chmod leaves -rw-r--r--, and NTFS permissions decide (830-t4qp).
fs.write(W.rel .. "/probe", "x"); T:must{ "chmod", "600", W.abs .. "/probe" }
local MODES = not (env.get("OS") == "Windows_NT" and mode_of(W.abs .. "/probe") ~= "-rw-------")
if not MODES then out.line("note: file modes are not judged: this host cannot show them") end
local function is_private(p) return not MODES or mode_of(p) == "-rw-------" end
local function principals() return (T:run{ "ssh-keygen", "-L", "-f", W.abs .. CERT:sub(#W.rel + 1) }.stdout or "") end
local ACERT = W.abs .. CERT:sub(#W.rel + 1)

local rc, o = mint("good")
T:arm("1 MINT installs one 0600 user certificate and names it", rc == 0 and o == "ok:host-push-cert:" .. ACERT .. " known_hosts=ABSENT:" .. W.abs .. HOSTS:sub(#W.rel + 1)
    and is_private(ACERT) and is_private(W.abs .. KEY:sub(#W.rel + 1)) and principals():find("til:host-push:testhost", 1, true) ~= nil, tostring(rc) .. " " .. o)
local argv, stdin = fs.read(W.rel .. "/argv"), fs.read(W.rel .. "/stdin")
local function hidden(s) return text.contains(stdin, s) and not text.contains(argv, s) end
T:arm("2 SECRETS the secret_id and the token reach curl on stdin, in no argv", hidden("SECRET-ID-") and hidden("VAULT-TOKEN") and #text.lines(text.trim(argv)) == 2, argv)
T:arm("2 a quote in a secret survives both encodings", text.contains(stdin, [==[SECRET-ID-\\\"q]==]), stdin)
local key, cert = fs.read(KEY), fs.read(CERT)
rc, o = mint("good")
T:arm("3 KEY a second mint keeps the key and renews the certificate", rc == 0 and fs.read(KEY) == key and fs.read(CERT) ~= cert, tostring(rc) .. " " .. o)

cert = fs.read(CERT)
for _, c in ipairs{ { "login", "approle-login-refused" }, { "down", "approle-login-refused" }, { "denied", "sign-refused:1 error occurred; permission denied" },
    { "empty", "sign-refused:no-signed-key" }, { "garbage", "not-a-user-certificate" }, { "host", "not-a-user-certificate" },
    { "two", "principal-count:2" }, { "other", "wrong-principal:til:host-push:else" } } do
    local code, line, err = mint(c[1])
    T:arm("4 REFUSED " .. c[1] .. " is " .. c[2] .. " and the installed certificate stays",
        code == 1 and line == "fail:host-push-cert:" .. c[2] and fs.read(CERT) == cert and not fs.exists(CERT .. ".new")
        and (c[1] ~= "down" or text.contains(err, "Failed to connect")), tostring(code) .. " " .. line)
end

fs.write(HOSTS, "# note\n@cert-authority git-abc123 ssh-ed25519 AAAA\n")
rc, o = mint("good")
T:arm("5 HOSTS the CA file is copied and its alias is named", rc == 0 and o:find(" alias=git-abc123", 1, true) ~= nil and fs.read(DIR .. "/known_hosts") == fs.read(HOSTS), o)

local function refused(name, want)
    local code, line = mint("good")
    T:arm("6 INPUTS " .. name .. " is refused before Vault is asked", code == 1 and line:find("fail:host-push-cert:" .. want, 1, true) == 1 and fs.read(W.rel .. "/argv") == "", tostring(code) .. " " .. line)
end
fs.write(DOC, '{"role_id":"role-1"}'); refused("a document with no secret_id", "approle-document-incomplete")
T:must{ "rm", "--", W.abs .. DOC:sub(#W.rel + 1) }; refused("no document", "no-approle-document:")
fs.write(DOC, GOOD); T:must{ "rm", "--", W.abs .. CA:sub(#W.rel + 1) }; refused("no CA", "no-ca:")
T:finish()
