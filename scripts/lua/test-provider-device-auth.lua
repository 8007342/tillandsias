#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:tillandsias-vault, order:2594-u35w
-- @env PATH HOME
--
-- test-provider-device-auth.lua — offline fixture for the generic provider
-- device-auth + oauth-vault helpers (Claude/Antigravity; Codex has its own).
-- Port of scripts/test-provider-device-auth.sh (shell-to-lua debt); the same
-- 23 checks. No network, no real vault, no real provider CLIs — stubs prove
-- the contract shape:
--   [1] device-auth refuses fallbacks loudly; credentials go stdin-only into
--       vault (never argv); agy is installed on demand from lib-common
--   [2] restore materialises the claude credential file 0600, byte-identical
--   [3] restore emits the agy ANTIGRAVITY_TOKEN env channel
--   [4] entrypoints wire restore + the rotation-harvest session; the session
--       wrapper keeps the agent in the FOREGROUND (operator repro 2026-07-15:
--       backgrounding detaches the tty) and harvests on an EXIT trap
--   [5] NC: the agy probe never calls `agy auth` and still stores the token
--   [6] NC: a decoy token file is never harvested
--   [7] the backgrounded agy reads the person's keystrokes, not /dev/null
--       (1925-agin, operator on macOS 2026-11-01)
--
-- GRAMMAR ok:provider-device-auth:<n> arms | violation:provider-device-auth:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("provider-device-auth")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local IMG_REL = "images/default"
local IMG = ROOT .. "/" .. IMG_REL
local PATH = env.get("PATH") or "/usr/bin:/bin"

local function src(name) return fs.read(IMG_REL .. "/" .. name) or "" end
local function has(name, lit) return src(name):find(lit, 1, true) ~= nil end
local function any_line(name, pred)
    for l in (src(name) .. "\n"):gmatch("([^\n]*)\n") do if pred(l) then return true end end
    return false
end

-- [1] syntax + shape
local p1 = T:run{ SH, "-n", IMG .. "/provider-device-auth.sh" }
local p2 = T:run{ SH, "-n", IMG .. "/provider-oauth-vault.sh" }
T:arm("1.1 scripts parse", p1.code == 0 and p2.code == 0, "syntax error")
T:arm("1.2 claude probe pins the operator command (--claudeai)", has("provider-device-auth.sh", "--claudeai"), "--claudeai probe missing")
T:arm("1.3 fail-loud fallback refusal present", has("provider-device-auth.sh", "refusing browser or paste-token fallback"), "fallback refusal missing")
T:arm("1.4 vault write is stdin-only", has("provider-device-auth.sh", "write-stdin"), "vault write not stdin-only")
T:arm("1.5 no credential in argv", not any_line("provider-device-auth.sh", function(l)
    return l:find("vault%-cli%.sh write.*%$TOKEN") or l:find("vault%-cli%.sh write.*credentials_b64=[^ ]")
end), "credential appears in argv")
T:arm("1.6 agy env channel present (upstream #479)", has("provider-oauth-vault.sh", "ANTIGRAVITY_TOKEN"), "ANTIGRAVITY_TOKEN channel missing")
T:arm("1.7 agy login installs agy on demand", has("provider-device-auth.sh", "require_antigravity"), "agy login assumes pre-installed agy")
T:arm("1.8 require_antigravity shared in lib-common", any_line("lib-common.sh", function(l) return l:find("^require_antigravity%(%)") end), "require_antigravity not in lib-common")

-- [2] stubbed restore round-trip (claude)
local d = T:scratch()
local W, WR = d.abs, d.rel
local DOC = '{"claudeAiOauth":{"accessToken":"fixture","refreshToken":"fixture"}}'
fs.mkdir(WR .. "/bin"); fs.mkdir(WR .. "/home")
fs.write(WR .. "/bin/doc", DOC)
local function stub(rel, body)
    fs.write(WR .. "/" .. rel, body)
    T:must{ "chmod", "+x", W .. "/" .. rel }
end
stub("bin/vault-cli.sh", '#!/usr/bin/env bash\ncase "$1" in\n  read) base64 -w0 < "$(dirname "$0")/doc" ;;\n  write-stdin) cat >/dev/null ;;\nesac\n')

local r = T:run{ SH, IMG .. "/provider-oauth-vault.sh", "restore", timeout_ms = 30000,
    env = { PATH = W .. "/bin:" .. PATH, HOME = W .. "/home", TILLANDSIAS_OAUTH_PROVIDER = "claude" } }
local cred = WR .. "/home/.claude/.credentials.json"
local ok, body = pcall(fs.read, cred)
body = ok and body or ""
-- 2611-bsdp: GNU stat -c, then BSD stat -f %Lp (darwin's /usr/bin/stat has no -c).
local m = T:run{ "stat", "-c", "%a", W .. "/home/.claude/.credentials.json" }
if m.code ~= 0 then m = T:run{ "stat", "-f", "%Lp", W .. "/home/.claude/.credentials.json" } end
local mode = text.trim(m.stdout or "")
T:arm("2.1 restore materialises the credential file", r.code == 0 and body ~= "", "rc=" .. tostring(r.code))
if fixture.keeps_modes() then T:arm("2.2 credential file is 0600", r.code == 0 and mode == "600", "mode=" .. mode)
else out.line("skip: 2.2 this host keeps no unix file modes (Windows)") end
T:arm("2.3 opaque document byte-identical", r.code == 0 and body == DOC, "document corrupted")

-- [3] stubbed restore emits the agy env channel
r = T:run{ SH, IMG .. "/provider-oauth-vault.sh", "restore", timeout_ms = 30000,
    env = { PATH = W .. "/bin:" .. PATH, HOME = W .. "/home", TILLANDSIAS_OAUTH_PROVIDER = "antigravity",
        TILLANDSIAS_AGY_TOKEN_ENV_FILE = W .. "/agy-token.env" } }
local ok3, envf = pcall(fs.read, WR .. "/agy-token.env")
T:arm("3 ANTIGRAVITY_TOKEN env file emitted", r.code == 0 and ok3 and envf and ("\n" .. envf):find("\nexport ANTIGRAVITY_TOKEN=", 1, true) ~= nil,
    "rc=" .. tostring(r.code) .. " env file missing export")

-- [4] entrypoint wiring
T:arm("4.1 claude entrypoint restores from vault", has("entrypoint-forge-claude.sh", "provider-oauth-vault restore"), "claude restore not wired")
T:arm("4.2 claude rotation-harvest session wired", has("entrypoint-forge-claude.sh", "codex-oauth-session -- "), "claude session wrapper missing")
T:arm("4.3 session wrapper runs the agent in the foreground (tty preserved)", not any_line("codex-oauth-session.sh", function(l)
    return not l:find("^%s*#") and l:find('"%$@"%s*&')
end), "session wrapper backgrounds the interactive agent (breaks tty)")
T:arm("4.4 harvest on EXIT trap", any_line("codex-oauth-session.sh", function(l) return l:find("trap [a-z_]+ EXIT") end), "harvest-on-exit trap missing")
T:arm("4.5 antigravity entrypoint restores from vault", has("entrypoint-forge-antigravity.sh", "provider-oauth-vault restore"), "antigravity restore not wired")
T:arm("4.6 antigravity sources the token env channel", has("entrypoint-forge-antigravity.sh", "agy-token.env"), "antigravity env channel not sourced")
T:arm("4.7 claude API-key launches skip OAuth restore", has("entrypoint-forge-claude.sh", "ANTHROPIC_API_KEY"), "claude API-key guard missing")
T:arm("4.8 antigravity API-key launches skip OAuth restore", has("entrypoint-forge-antigravity.sh", "GEMINI_API_KEY"), "antigravity API-key guard missing")

-- [5] NC: the agy probe rejects 'auth' and succeeds end to end (1496-x76p)
fs.mkdir(WR .. "/agy/bin"); fs.mkdir(WR .. "/agy/home")
local A = W .. "/agy"
stub("agy/bin/agy", [=[#!/usr/bin/env bash
for arg in "$@"; do
    if [[ "$arg" == "--help" ]]; then
        printf 'Usage of agy:\nAvailable subcommands:\n  mcp             Manage MCP servers\n  update          Update CLI\n'
        exit 0
    fi
done
if [[ "${1:-}" == "auth" ]]; then echo 'Error: unexpected argument "auth".' >&2; exit 2; fi
mkdir -p "$HOME/.gemini/antigravity-cli"
echo "fixture-token-secret" > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
exit 0
]=])
stub("agy/bin/vault-cli.sh", '#!/usr/bin/env bash\ncase "$1" in\n  read) exit 0 ;;\n  write-stdin) cat >/dev/null ;;\nesac\n')
fs.write(WR .. "/agy/lib-common.sh", "#!/usr/bin/env bash\nrequire_antigravity() { return 0; }\n")
local function agy(extra, stdin)
    local e = { PATH = A .. "/bin:" .. PATH, HOME = A .. "/home", TILLANDSIAS_LIB_COMMON = A .. "/lib-common.sh" }
    for k, v in pairs(extra or {}) do e[k] = v end
    return T:run{ SH, IMG .. "/provider-device-auth.sh", "antigravity", env = e, stdin = stdin, timeout_ms = 90000 }.code
end
T:arm("5 NC agy avoids 'auth' and stores the token in Vault", agy() == 0, "agy negative control failed")

-- [6] NC: a decoy token file is never harvested
fs.mkdir(WR .. "/agy/home/.gemini/decoy"); fs.mkdir(WR .. "/agy/home/.config/antigravity")
fs.write(WR .. "/agy/home/.gemini/decoy/other-token", "decoy-token-data\n")
fs.write(WR .. "/agy/home/.config/antigravity/token.json", "decoy-token-data\n")
T:must{ "rm", "-f", A .. "/home/.gemini/antigravity-cli/antigravity-oauth-token" }
stub("agy/bin/agy", '#!/usr/bin/env bash\nfor arg in "$@"; do\n    [[ "$arg" == "--help" ]] && { echo "Usage: agy"; exit 0; }\ndone\nexit 1\n')
local rc6 = agy({ TILLANDSIAS_AGY_AUTH_FILE = A .. "/home/vault-target-token" })
T:arm("6 NC a decoy token is never harvested", rc6 ~= 0 and not (pcall(fs.read, WR .. "/agy/home/vault-target-token")),
    "rc=" .. tostring(rc6) .. " — the decoy was harvested or the target file was created")

-- [7] the backgrounded agy receives stdin (1925-agin)
T:must{ "rm", "-f", A .. "/home/.gemini/antigravity-cli/antigravity-oauth-token", A .. "/home/vault-target-token" }
stub("agy/bin/agy", [=[#!/usr/bin/env bash
for arg in "$@"; do
    [[ "$arg" == "--help" ]] && { printf 'Usage of agy:\nAvailable subcommands:\n  update  Update CLI\n'; exit 0; }
done
IFS= read -r key || exit 1
[[ "$key" == "select-sign-in" ]] || exit 1
mkdir -p "$HOME/.gemini/antigravity-cli"
echo "fixture-token-from-keys" > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
sleep 30
]=])
T:arm("7 the backgrounded agy receives stdin and its token reaches Vault", agy(nil, "select-sign-in\n") == 0,
    "the backgrounded agy never saw a keystroke (stdin was /dev/null)")
T:finish()
