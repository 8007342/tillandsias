-- @trace order:2080-zcur, order:2084-senw, order:2158-vrb7
-- common.fixture — the shared test kit for scripts/lua/test-*.lua.
--
--   local fixture = require "common.fixture"
--   local T = fixture.new("my-test")
--   local dir = T:scratch()              -- {rel=, abs=}, removed by T:finish()
--   local repo = T:git_repo()            -- scratch dir with `git init` + one commit
--   local r = T:run{ "git", "status", cwd = repo.abs }
--   T:arm("1 name", cond, got)           -- prints "ok:   1 name" / "FAIL: 1 name — got: ..."
--   T:finish()                           -- cleans, then ok:<name>:<n> arms | violation:<name>:<n>-failed
--
-- Exit codes: 0 every arm passed (or skip); 1 an arm failed or the fixture
-- refused to set up (T:refuse). Scratch lives under target/plan-scratch
-- (inside the repo, so fs.* doors reach it), created and removed through the
-- scratch.* door (order 2106-scrt), whose root the kit declares as
-- target/plan-scratch the first time a test asks for a dir. A test that needs
-- its own root outside the repo calls scratch.declare itself and does not use
-- T:scratch. Lines and codes come from common.verdict; never print a verdict
-- line by hand.
local V = require "common.verdict"
local M = {}

-- ORDER 2084-senw. The repo root as an absolute path the native runner
-- accepts as a cwd on every host: git prints C:/... on Windows and /... on
-- Linux, where `pwd -P` under MSYS prints /c/... (a "relative" cwd natively).
local ROOT
function M.repo_root()
    if not ROOT then
        local r = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" } }
        ROOT = text.trim(r.stdout or "")
        if r.code ~= 0 or ROOT == "" then
            error("common.fixture.repo_root: git rev-parse --show-toplevel failed: " .. tostring(r.stderr))
        end
    end
    return ROOT
end

-- ORDER 2246-fkea (from 2218-x4s3). The POSIX shell a fixture spawns, by a
-- name the native runner can run on every host. On native Windows a bare
-- `bash` resolves to WSL's bash.exe (another filesystem, another git), and
-- /bin/bash does not exist; Git for Windows ships its own, next to git:
-- `git --exec-path` answers <env>/libexec/git-core (mingw64/ or ucrt64/, per
-- Git build), and the shell is <env>/bin/bash.exe. Everywhere else, the
-- caller's default: "bash" (PATH) unless it names one, e.g. "/bin/bash" for a
-- site that must run the shell build.sh is written for (on macOS /bin/bash is
-- 3.2 and PATH may find a newer one; the two are not interchangeable).
-- Use it as argv[1] wherever a fixture would write "bash":
--   proc.run{ argv = { fixture.posix_shell(), "-s" }, stdin = ... }
-- check-lua-fixture-native-argv-added.lua refuses a bare "bash" in an added
-- scripts/lua file, and a root taken from `pwd -P` (use repo_root()).
local GIT_BASH -- false once probed and absent
function M.posix_shell(default)
    if GIT_BASH == nil then
        GIT_BASH = false
        local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
        local ep = text.trim(r.stdout or "")
        if ep:find("^%a:/.*/libexec/git%-core$") then  -- mingw64/ or ucrt64/, per Git build
            GIT_BASH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe"))
        end
    end
    return GIT_BASH or default or "bash"
end

-- ORDER 2974-q53a. The shell for a fixture that puts a stub of a real tool first on PATH, or
-- reads how a child was killed. Git's bin/bash.exe, which posix_shell() answers, is a launcher:
-- it puts /usr/bin back in front of the PATH it is given, so a stub `uname` or `curl` never
-- runs, and it reports a child killed by SIGSEGV as 0. usr/bin/bash.exe is the shell itself.
-- The same as posix_shell() everywhere but native Windows.
function M.direct_shell(default)
    local sh = M.posix_shell(default)
    if not GIT_BASH then return sh end
    return (GIT_BASH:gsub("/bin/bash%.exe$", "/usr/bin/bash.exe"))
end

-- ORDER 2257-qnt7. Where PATH finds a tool, or nil. Never spawn `which`: it is a
-- package of its own, absent in the WSL builder, where a spawn failure read as
-- "the tool is missing". `type -P` is bash's own PATH search: no function,
-- alias or builtin. path: the PATH to search (default: this process's). On
-- native Windows the answer is made spawnable (2258-6xu8): /usr/bin/bash is an MSYS
-- mount no drive rule can map, so cygpath says where it is, and the .exe that
-- msys hides is put back.
function M.which(tool, path)
    -- The PATH is set inside the shell: a narrow one must not stop it starting.
    local r = proc.run{ argv = { M.posix_shell(), "-s", "--", tool, path }, timeout_ms = 10000,
        -- 2974-q53a: to Git's bash, C:/x in a PATH list is two entries and a native C:\x;C:\y
        -- list is none it can search, so a tool that was there read as absent.
        stdin = '[ $# -lt 2 ] || P="$2"\n'
            .. 'if [ $# -ge 2 ] && command -v cygpath >/dev/null 2>&1; then\n'
            .. '  case "$P" in (*";"*) P="$(cygpath -u -p -- "$P")" ;; esac\n'
            .. '  P="$(printf "%s\\n" "$P" | sed -E "s#(^|:)([A-Za-z]):/#\\1/\\2/#g")"\nfi\nhit="$(PATH="${P-$PATH}"; type -P -- "$1")" || exit 1\n'
            .. 'if command -v cygpath >/dev/null 2>&1; then\n'
            .. '  case "$hit" in (*.exe) ;; (*) [ ! -f "$hit.exe" ] || hit="$hit.exe" ;; esac\n'
            .. '  hit="$(cygpath -m -- "$hit")" || exit 1\nfi\nprintf "%s\\n" "$hit"\n' }
    local p = text.trim(r.stdout or "")
    if r.code ~= 0 or p == "" then return nil end
    return p
end

-- ORDER 2246-fkea. A path a native spawn can resolve, from whatever spelling a
-- shell or the scratch door handed back: an MSYS drive path /c/x becomes C:/x
-- (Git bash's $PWD and resolve_plan_binary answer that form, and a native
-- CreateProcess cannot find it: "The system cannot find the path specified"),
-- and a verbatim \\?\C:\x becomes C:/x (plain_path). Anything else is
-- returned unchanged, so on Linux and macOS this is the identity: /c/x is
-- only rewritten when the runner is native Windows (posix_shell() found
-- Git's bash), because /c is a legal directory everywhere else.
function M.native_path(p)
    if type(p) ~= "string" then return p end
    p = M.plain_path(p)
    if M.posix_shell() ~= "bash" then  -- "bash" with no default = not native Windows
        local drive, rest = p:match("^/(%a)/(.*)$")
        if drive then return drive:upper() .. ":/" .. rest end
        drive = p:match("^/(%a)$")
        if drive then return drive:upper() .. ":/" end
    end
    return p
end

-- ORDER 2246-fkea, 2815-heta. The plan binary for a script or fixture to
-- spawn: THE one resolver (scripts/lua/check-no-direct-plan-bin-env.lua
-- refuses any other reader of TILLANDSIAS_PLAN_BIN). In order:
--   1. TILLANDSIAS_PLAN_BIN, when set: the caller naming the binary. Honoured
--      on existence alone, as scripts/plan-binary-probe.sh does (704-zcgi): a
--      litmus stub must not be run to be judged, and a named path that is
--      missing is "" -- never silently replaced by another binary.
--   2. TILLANDSIAS_SCRIPT_RUNNER_BIN, when it runs (`--version` exits): the
--      runner build.sh's _run_lua_decider resolved and handed down (1570-mxcg).
--      A worktree with no target/ has nothing else (2813-xihx).
--   3. the probe (scripts/plan-binary-probe.sh) run under posix_shell(), its
--      answer joined to repo_root() when relative and made native with
--      native_path(). Never build "$PWD/..." inside the probe's shell: under
--      Git bash that is /c/..., which a native spawn cannot resolve.
-- "" when nothing resolves. A caller declares both variables in its -- @env
-- header (env.get refuses an undeclared name); an undeclared one is read as
-- unset here, because the probe's shell still sees the process environment
-- and every pre-2815 caller of this function declared neither.
local function declared_env(k)
    local ok, v = pcall(env.get, k)
    if not ok then return "" end
    return v or ""
end

local function plan_probe()
    local root = M.repo_root()
    local r = proc.run{ argv = { M.posix_shell(), "-s" }, cwd = root, timeout_ms = 60000,
        stdin = '. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || p=""\nprintf "%s" "$p"\n' }
    if r.status ~= "exited" then return "" end
    local p = text.trim(r.stdout or "")
    if p == "" then return "" end
    if p:sub(1, 2) == "./" then p = root .. "/" .. p:sub(3)
    elseif not (p:sub(1, 1) == "/" or p:find("^%a:[/\\]")) then p = root .. "/" .. p end
    return M.native_path(p)
end

local function is_file(p)
    local r = proc.run{ argv = { M.posix_shell(), "-s", "--", p }, timeout_ms = 10000,
        stdin = '[ -f "$1" ] || [ -f "$1.exe" ]\n' }
    return r.status == "exited" and r.code == 0
end

local function runs(p)
    if p == "" then return false end
    local r = proc.run{ argv = { p, "--version" }, timeout_ms = 30000 }
    return r.status == "exited"
end

local PLAN_CACHE = {}
function M.plan_binary()
    local named = declared_env("TILLANDSIAS_PLAN_BIN")
    local runner = declared_env("TILLANDSIAS_SCRIPT_RUNNER_BIN")
    local key = named .. "\0" .. runner
    if PLAN_CACHE[key] then return PLAN_CACHE[key] end
    local p
    if named ~= "" then
        p = is_file(named) and named or ""
    elseif runs(runner) then
        p = runner
    else
        p = plan_probe()
    end
    PLAN_CACHE[key] = p
    return p
end

-- ORDER 2815-heta. The binary the CALLER named, for a decider whose contract
-- is "named, never searched" (a run with none is could-not-run, and a named
-- path that does not run is the decider's own stale/no-binary verdict):
-- TILLANDSIAS_PLAN_BIN verbatim, else TILLANDSIAS_SCRIPT_RUNNER_BIN verbatim
-- (what build.sh's _run_lua_decider names, 1570-mxcg), else nil. Nothing is
-- probed or run here; that is plan_binary()'s job. This is the env.get
-- contract the 2815-heta sweep replaced, plus the runner a fresh worktree
-- has when it has no target/ (2813-xihx).
function M.named_plan_binary()
    local p = declared_env("TILLANDSIAS_PLAN_BIN")
    if p == "" then p = declared_env("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
    if p == "" then return nil end
    return p
end

-- ORDER 2884-shbl. The binary running this script: arg[-1], which
-- `tillandsias-plan script run` sets to its own absolute path (script_run.rs
-- runner_self_path). nil when unset, relative, or not a file: never a guess.
function M.running_plan_binary()
    local p = (arg or {})[-1]
    if not M.is_abs(p) then return nil end
    if not is_file(p) then return nil end
    return p
end

-- ORDER 2884-shbl. THE plan-binary lookup for the thin shims over plan
-- subcommands (check-shell-ratchet.lua, check-bash-dialect.lua,
-- check-mo-full-attestations.lua), one copy instead of three. In order:
--   1. a NAMED binary, verbatim (a caller pinning a binary, and the shims'
--      STALE-BINARY arms, must be obeyed): opts.runner_first puts
--      TILLANDSIAS_SCRIPT_RUNNER_BIN before TILLANDSIAS_PLAN_BIN (the ratchet
--      and dialect order), else named_plan_binary()'s order (mo-full's)
--   2. the RUNNING binary (running_plan_binary): what makes a stripped
--      regime work with nothing named and no target/ anywhere
--   3. the checkout's builds, target/{release,debug} under the repo root
--   4. the builds beside the script's own checkout (arg[0] absolute), asked
--      of test(1) since fs.exists refuses a path outside a scratch root
--   5. the probe, plan_binary()
-- nil when nothing resolves; the shim then emits its own
-- could-not-run:<check>:no-plan-binary. A tree with no lib/lua (a lane or
-- preflight scratch copy) cannot load this: each shim keeps a floor of rungs
-- 1 and 2 for that case.
function M.shim_plan_binary(opts)
    opts = opts or {}
    local function nz(k) local v = declared_env(k); if v ~= "" then return v end return nil end
    local p
    if opts.runner_first then p = nz("TILLANDSIAS_SCRIPT_RUNNER_BIN") or M.named_plan_binary()
    else p = M.named_plan_binary() end
    if p then return p end
    p = M.running_plan_binary()
    if p then return p end
    for _, c in ipairs({ "target/release/tillandsias-plan", "target/debug/tillandsias-plan" }) do
        if fs.exists(c) then return c end
    end
    local co = ((arg or {})[0] or ""):match("^(.*)/scripts/lua/[^/]+%.lua$")
    if co and M.is_abs(co) then
        for _, c in ipairs({ co .. "/target/release/tillandsias-plan", co .. "/target/debug/tillandsias-plan" }) do
            local t = proc.run{ argv = { "test", "-x", c }, timeout_ms = 5000 }
            if t.status == "exited" and t.code == 0 then return c end
        end
    end
    p = M.plan_binary()
    if p and p ~= "" then return p end
    return nil
end

-- ORDER 2253-j2at. An absolute path in either spelling the fleet produces:
-- /x on Linux, macOS and MSYS, and a drive path C:/x or C:\x on native
-- Windows. A check written `p:sub(1, 1) == "/"` reads every Windows path as
-- relative (macuahuitl relayed: the Mac's attest-smoke hit the same bug).
function M.is_abs(p)
    if type(p) ~= "string" or p == "" then return false end
    return p:sub(1, 1) == "/" or p:find("^%a:[/\\]") ~= nil
end

local SCRATCH = "target/plan-scratch"

-- ORDER 2158-vrb7. scratch.mkdir returns a Windows verbatim path (\\?\C:\...).
-- git reads it as //host/share ("hostname contains invalid characters") and
-- the rm policy reads it as outside the workspace. Hand out the plain form,
-- C:/..., the spelling repo_root() already uses. Non-verbatim paths pass as-is.
function M.plain_path(p)
    if type(p) ~= "string" then return p end
    local rest = p:match("^\\\\%?\\UNC\\(.*)$")
    if rest then return "//" .. (rest:gsub("\\", "/")) end
    rest = p:match("^\\\\%?\\(%a:.*)$")
    if rest then return (rest:gsub("\\", "/")) end
    return p
end

-- Declare the kit's scratch root once (a no-op when already declared).
local function scratch_root()
    if not scratch.root() then scratch.declare(SCRATCH) end
end

-- ORDER 2974-q53a. What this host's files can do, for an arm that needs it to name its skip.
-- makes_links(): `ln -s` makes a link, dangling or not. Git for Windows copies the target.
-- keeps_modes(): a file reads back the mode chmod gave it. Git for Windows ignores chmod.
local function in_probe_dir(what, body)
    scratch_root()
    local leaf = "fixture-" .. what .. "-" .. tostring(time.now_ms())
    local ok = body(M.plain_path(scratch.mkdir(leaf)))
    scratch.rm(leaf)
    return ok
end
function M.makes_links()
    return in_probe_dir("links", function(d)
        proc.run{ argv = { "ln", "-s", "absent", d .. "/l" }, timeout_ms = 10000 }
        return proc.run{ argv = { "test", "-L", d .. "/l" }, timeout_ms = 10000 }.code == 0
    end)
end
function M.keeps_modes()
    return in_probe_dir("modes", function(d)
        proc.run{ argv = { "touch", d .. "/f" }, timeout_ms = 10000 }
        proc.run{ argv = { "chmod", "755", d .. "/f" }, timeout_ms = 10000 }
        local x = proc.run{ argv = { "test", "-x", d .. "/f" }, timeout_ms = 10000 }.code
        proc.run{ argv = { "chmod", "600", d .. "/f" }, timeout_ms = 10000 }
        local ls = proc.run{ argv = { "ls", "-l", d .. "/f" }, timeout_ms = 10000 }.stdout or ""
        return x == 0 and ls:sub(1, 10) == "-rw-------"
    end)
end

local T = {}
T.__index = T

function M.new(name)
    return setmetatable({ name = name, passed = 0, failed = {}, dirs = {}, seq = 0 }, T)
end

function T:arm(name, cond, got)
    if cond then
        self.passed = self.passed + 1
        out.line("ok:   " .. name)
    else
        -- ORDER 2322-a756: a diagnostic cut at a byte count can end inside a UTF-8 character,
        -- and out.line refuses it: the arm's failure became a script error naming no arm.
        local line = "FAIL: " .. name .. " — got: " .. tostring(got)
        if not pcall(out.line, line) then
            out.line("FAIL: " .. name .. " — got: " .. (tostring(got):gsub("[\128-\255]", "?")))
        end
        self.failed[#self.failed + 1] = name
    end
    return cond
end

-- A fresh scratch dir. rel is repo-relative (for fs.*), abs for argv/cwd.
function T:scratch(tag)
    self.seq = self.seq + 1
    local leaf = self.name .. "-" .. tostring(time.now_ms())
        .. "-" .. self.seq .. (tag and ("-" .. tag) or "")
    scratch_root()
    local d = { rel = SCRATCH .. "/" .. leaf, abs = M.plain_path(scratch.mkdir(leaf)), leaf = leaf }
    self.dirs[#self.dirs + 1] = d
    return d
end

-- A scratch dir with the shortest name the kit can give, for a fixture whose
-- subject is path length (unix-socket SUN_LEN). Same {rel=, abs=} and cleanup.
function T:short_scratch()
    self.seq = self.seq + 1
    local leaf = "s" .. tostring(time.now_ms() % 10000000) .. self.seq
    scratch_root()
    local d = { rel = SCRATCH .. "/" .. leaf, abs = M.plain_path(scratch.mkdir(leaf)), leaf = leaf }
    self.dirs[#self.dirs + 1] = d
    return d
end

-- ORDER 2744-3yj4. A directory OUTSIDE the checkout, under /tmp, for a path a
-- unix socket is bound under. short_scratch still lives under
-- <checkout>/target/plan-scratch, and from a worktree nested in another
-- checkout's target/work/ that alone ran a socket path past SUN_LEN (108).
-- Absolute only (fs.* cannot reach it); removed by T:cleanup with find -delete.
function T:short_tmp()
    local r = proc.run{ argv = { "mktemp", "-d", "/tmp/tf.XXXXXX" }, timeout_ms = 10000 }
    local p = text.trim(r.stdout or "")
    if r.code ~= 0 or p == "" then self:refuse("setup-failed", "mktemp -d /tmp/tf.XXXXXX: " .. tostring(r.stderr)) end
    self.tmps = self.tmps or {}
    self.tmps[#self.tmps + 1] = p
    return p
end

-- proc.run with argv given positionally; named fields pass through.
-- ORDER 2305-zm8j. proc.run hands a child every TILLANDSIAS_* name and
-- CARGO_TARGET_DIR, and a gate exports both. A fixture whose subject reads one
-- drops it: env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" } (the call's own
-- env still wins).
--
-- ORDER 2384-svqx — A CHILD THAT RE-ENTERS BUILD.SH MUST KEEP WHAT LETS IT INHERIT.
-- env_unset { "TILLANDSIAS_*" } also strips the variables a nested build.sh uses to
-- see that its parent already holds a lock or a sandbox, and the child then
-- re-acquires it. #1578 was evicted twice for exactly this, on Linux only:
--   - TOOLBOX_PATH, container, TILLANDSIAS_SKIP_TOOLBOX: without them build.sh
--     re-execs into a fresh toolbox and dies ("TOOLBOX_PATH not set").
--   - TILLANDSIAS_SHARED_TARGET_HELD (with TILLANDSIAS_SHARED_TARGET, CARGO_TARGET_DIR):
--     without it the child waits on its own parent's shared-target flock until
--     its timeout.
-- macOS has neither the toolbox nor flock, so a darwin run can never show it.
-- A fixture that strips TILLANDSIAS_* and runs build.sh (or anything that sources
-- with-tillandsias-builder.sh or shared-target.sh) passes env = M.gate_inherit(env).
M.GATE_INHERIT = { "TOOLBOX_PATH", "container", "TILLANDSIAS_SKIP_TOOLBOX",
    "TILLANDSIAS_SHARED_TARGET_HELD", "TILLANDSIAS_SHARED_TARGET", "CARGO_TARGET_DIR" }
-- The caller declares all of M.GATE_INHERIT in its -- @env header (env.get refuses an
-- undeclared name). A missing declaration is an error naming it, never a silent skip:
-- a skipped name is the very bug this helper exists to prevent.
function M.gate_inherit(e)
    e = e or {}
    local missing = {}
    for _, k in ipairs(M.GATE_INHERIT) do
        local ok, v = pcall(env.get, k)
        if not ok then missing[#missing + 1] = k
        elseif v and v ~= "" and e[k] == nil then e[k] = v end
    end
    if #missing > 0 then
        error("fixture.gate_inherit: add to the -- @env header: " .. table.concat(missing, " ") .. " (2384-svqx)", 2)
    end
    return e
end

-- ORDER 2392-2gm8. A command the door REFUSES (status policy_denied / policy_consent_required)
-- returns ok=false, code=nil and raises nothing; that is the door's contract (a denial is a
-- result). In a fixture it let an unchecked cleanup read as done: a refused `rm -rf` of a
-- snapshot left the checkout's gate stamp borrowed while the run was green. So a refusal ends
-- the fixture with refused:<name>:door-refused, naming the command, rule and remedy. A fixture
-- whose SUBJECT is the refusal passes refusal_ok = true and gets the result back.
function T:run(spec)
    local argv = {}
    for i, a in ipairs(spec) do argv[i] = a end
    local r = proc.run{ argv = argv, cwd = spec.cwd, env = spec.env, env_unset = spec.env_unset, stdin = spec.stdin,
        timeout_ms = spec.timeout_ms or 120000 }
    if not spec.refusal_ok and type(r.status) == "string" and r.status:match("^policy_") then
        self:refuse("door-refused", table.concat(argv, " ") .. ": " .. r.status .. " (" .. tostring(r.rule_id) .. ") "
            .. tostring(r.why) .. " — remedy: " .. tostring(r.remedy)
            .. " (if the refusal is this fixture's subject, pass refusal_ok = true; 2392-2gm8)")
    end
    return r
end

-- Run, and refuse the whole test if the setup command fails.
function T:must(spec)
    local r = self:run(spec)
    if r.code ~= 0 then
        self:refuse("setup-failed", table.concat(spec, " ") .. ": " .. tostring(r.status)
            .. " " .. tostring(r.stderr or r.why))
    end
    return r
end

-- A scratch git repo with a fixed identity and one commit on `main`.
-- The identity is local to the repo, so no ambient identity leaks in.
function T:git_repo(tag)
    local d = self:scratch(tag or "repo")
    self:must{ "git", "init", "-q", "-b", "main", d.abs }
    self:must{ "git", "-C", d.abs, "config", "user.email", "fixture@example.invalid" }
    self:must{ "git", "-C", d.abs, "config", "user.name", "fixture" }
    self:must{ "git", "-C", d.abs, "config", "commit.gpgsign", "false" }
    fs.write(d.rel .. "/README", "fixture\n")
    self:must{ "git", "-C", d.abs, "add", "README" }
    self:must{ "git", "-C", d.abs, "commit", "-q", "-m", "init" }
    return d
end

function T:cleanup()
    for _, d in ipairs(self.dirs) do scratch.rm(d.leaf) end
    self.dirs = {}
    for _, p in ipairs(self.tmps or {}) do proc.run{ argv = { "find", p, "-delete" }, timeout_ms = 15000 } end
    self.tmps = {}
end

function T:refuse(reason, detail)
    if detail then out.line("refused: " .. tostring(detail)) end
    self:cleanup()
    V.refused(self.name, reason)
end

function T:skip(reason)
    self:cleanup()
    V.skip(self.name, reason)
end

-- opts.ok / opts.fail override the verdict line for a port whose callers
-- grep an established string (exit codes stay 0 / 1).
function T:finish(opts)
    opts = opts or {}
    self:cleanup()
    if #self.failed > 0 then
        if opts.fail then V.emit(opts.fail(#self.failed, self.failed), 1) end
        V.violation(self.name, #self.failed)
    end
    if opts.ok then V.emit(opts.ok(self.passed), 0) end
    V.ok(self.name, self.passed)
end

return M
