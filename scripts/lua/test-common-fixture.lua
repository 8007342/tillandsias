#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2080-zcur, order:2084-senw, order:2158-vrb7, order:2974-q53a, order:2535-cmlu
-- @env PATH
--
-- test-common-fixture.lua — the shared Lua test kit resolves through the
-- runner's `require` and does what its users rely on.
--   1 require "common.fixture" and "common.verdict" return module tables
--     (pre-fix: no require global, the script errors before any arm)
--   2 a bad module name is refused, never resolved outside lib/lua
--   3 repo_root() is absolute and accepted as a proc.run cwd
--   4 git_repo() builds a repo with one commit on main and a local identity
--   5 scratch dirs are gone after cleanup
--   6 T:scratch().abs works as a git remote (init --bare, remote add, push)
--   7 T:scratch().abs is accepted by rm -rf
--     (6, 7 pre-2158-vrb7 on msys: .abs was \\?\C:\..., refused by both)
--   8 plain_path strips \\?\ and \\?\UNC\, leaves other paths unchanged
--  10 native_path: /c/x -> C:/x and \\?\C:\x -> C:/x on native Windows; identity
--     for /c/x elsewhere (a legal directory there)
--  11 plan_binary is absolute, native, and runs
--  12 which finds a spawnable tool on PATH, nil when absent (2257-qnt7)
--  13 is_abs accepts /x, C:/x and C:\x, and nothing relative
--  14 a failing arm is named even when its diagnostic was cut inside a character (2322-a756)
--  15 under direct_shell a stub first on PATH beats the real tool (2974-q53a)
--  18 every common.verdict function prints its exact line and exits with its code (2535-cmlu)
--   9 posix_shell is Git's bash.exe on native Windows, else the caller's default ("bash" when none)
--
-- Usage: tillandsias-plan script run scripts/lua/test-common-fixture.lua
-- Verdict: ok:common-fixture:<n> arms | violation:common-fixture:<n>-failed
-- msys record: yolanda 2026-11-22 msys ok:common-fixture:11 arms (at 1eb143c62, 3 runs; one earlier red on arm 11 with --version, unexplained, now probed with build-id and reported)

local fixture = require "common.fixture"
local V = require "common.verdict"
local T = fixture.new("common-fixture")

T:arm("1 require resolves common.fixture and common.verdict",
    type(fixture.new) == "function" and type(V.ok) == "function"
        and require "common.fixture" == fixture, type(fixture))

local okp, err = pcall(require, "../etc/passwd")
T:arm("2 a module name with a path separator is refused", not okp and tostring(err):find("not a module name", 1, true), err)

local root = fixture.repo_root()
local r = proc.run{ argv = { "git", "rev-parse", "--is-inside-work-tree" }, cwd = root }
T:arm("3 repo_root is absolute and a valid cwd",
    (root:sub(1, 1) == "/" or root:find("^%a:/")) and r.code == 0, root)

local repo = T:git_repo()
local log = T:run{ "git", "log", "--format=%an %s", "main", cwd = repo.abs }
T:arm("4 git_repo has one commit on main by the fixture identity",
    log.code == 0 and text.trim(log.stdout) == "fixture init", log.stdout .. log.stderr)

-- 2158-vrb7: .abs goes straight to git and rm. Pre-fix on msys it was
-- \\?\C:\..., which git reads as a //host/share and the rm policy refuses.
local function try(argv)
    local ok, res = pcall(T.run, T, argv)
    if not ok then return { code = -1, stdout = "", stderr = tostring(res) } end
    return res
end
local O, W = T:scratch("origin"), T:git_repo("work")
local i = try{ "git", "init", "-q", "--bare", O.abs }
local a = try{ "git", "-C", W.abs, "remote", "add", "origin", O.abs }
local p = try{ "git", "-C", W.abs, "push", "-q", "origin", "main" }
local c = try{ "git", "-C", O.abs, "rev-parse", "--verify", "-q", "refs/heads/main" }
T:arm("6 scratch .abs works as a git remote: init, remote add, push",
    i.code == 0 and a.code == 0 and p.code == 0 and c.code == 0,
    O.abs .. " | " .. (p.stderr or "") .. (a.stderr or ""))
local J = T:scratch("junk")
fs.write(J.rel .. "/f", "z")
local rm = try{ "rm", "-rf", J.abs .. "/" }
T:arm("7 scratch .abs is accepted by rm -rf", rm.code == 0 and not fs.exists(J.rel .. "/f"), J.abs .. " | " .. (rm.stderr or ""))
T:arm("8 plain_path strips the verbatim prefix and leaves other paths alone",
    fixture.plain_path("\\\\?\\C:\\a\\b") == "C:/a/b"
        and fixture.plain_path("\\\\?\\UNC\\srv\\s\\x") == "//srv/s/x"
        and fixture.plain_path("/home/x") == "/home/x" and fixture.plain_path("C:/a") == "C:/a",
    fixture.plain_path("\\\\?\\C:\\a\\b"))

local d = T:scratch()
fs.write(d.rel .. "/x", "y")
T:cleanup()
T:arm("5 cleanup removes every scratch dir", not fs.exists(d.rel) and not fs.exists(repo.rel), d.rel)

-- 9 (2246-fkea). Native Windows: Git's own bash, whatever default is asked.
-- Elsewhere: the default the caller names, "bash" when it names none.
do
    local ep = text.trim(proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }.stdout or "")
    local a, b = fixture.posix_shell(), fixture.posix_shell("/bin/bash")
    local native_win = ep:find("^%a:/.*/libexec/git%-core$") ~= nil
    T:arm("9 posix_shell is Git's bash on native Windows, else the caller's default",
        native_win and (a == b and a:find("/bin/bash%.exe$") ~= nil)
            or (not native_win and a == "bash" and b == "/bin/bash"),
        "exec-path=" .. ep .. " posix_shell()=" .. a .. " posix_shell(\"/bin/bash\")=" .. b)
end

-- 10, 11 (2246-fkea): the third Windows trap, an msys path a native spawn
-- cannot resolve.
do
    local win = fixture.posix_shell() ~= "bash"
    local a, b = fixture.native_path("/c/Users/x"), fixture.native_path("\\\\?\\C:\\a\\b")
    T:arm("10 native_path makes an msys drive path native on Windows and leaves it alone elsewhere",
        b == "C:/a/b" and ((win and a == "C:/Users/x") or (not win and a == "/c/Users/x"))
            and fixture.native_path("/home/x") == "/home/x" and fixture.native_path("C:/a") == "C:/a",
        "win=" .. tostring(win) .. " /c/Users/x->" .. a .. " verbatim->" .. b)
    local pb = fixture.plan_binary()
    local abs = pb:sub(1, 1) == "/" or pb:find("^%a:/") ~= nil
    -- `build-id` exits 0 with no stderr; `--version` is not a subcommand and
    -- printed ~40 KB of usage (rc 2), and once on msys the arm went red with
    -- no reason recorded (yolanda, 2026-11-22). The detail now says why.
    local r = pb ~= "" and proc.run{ argv = { pb, "build-id" }, timeout_ms = 60000 } or {}
    local ran = r.status == "exited" and r.code == 0
    T:arm("11 plan_binary is absolute, native and spawnable",
        abs and ran and not (win and pb:find("^/%a/")),
        "plan_binary()=" .. pb .. " build-id status=" .. tostring(r.status) .. " code=" .. tostring(r.code)
            .. " why=" .. tostring(r.why or r.reason))
end

-- 12 ORDER 2257-qnt7: the PATH search needs no `which` binary (the WSL builder has none).
do
    local w = T:scratch()
    fs.write(w.rel .. "/only-here-tool", "#!/bin/sh\nexit 0\n")
    T:must{ "chmod", "+x", w.abs .. "/only-here-tool" }
    local bash = fixture.which("bash")
    local dir = text.trim(proc.run{ argv = { fixture.posix_shell(), "-s", "--", w.abs }, stdin = 'cd "$1" && pwd\n', timeout_ms = 10000 }.stdout or "")
    local found = fixture.which("only-here-tool", dir)
    -- A hit must be SPAWNABLE, not just found (msys: /usr/bin/bash is not).
    local ran = bash and proc.run{ argv = { bash, "--version" }, timeout_ms = 10000 } or {}
    T:arm("12 which finds a tool on PATH in a spawnable spelling, nil when absent or only a builtin",
        bash ~= nil and bash:find("bash", 1, true) ~= nil and ran.status == "exited" and ran.code == 0
            and fixture.which("no-such-tool-2246") == nil
            and fixture.which("cd", dir) == nil and fixture.which("only-here-tool") == nil
            and tostring(found):find("/only-here-tool", 1, true) ~= nil,
        "bash=" .. tostring(bash) .. " spawn=" .. tostring(ran.status) .. " found=" .. tostring(found))
end

-- 13 (2253-j2at): is_abs accepts both spellings of an absolute path.
T:arm("13 is_abs takes /x and a drive path C:/x or C:\\x, and nothing relative",
    fixture.is_abs("/home/x") and fixture.is_abs("C:/a") and fixture.is_abs("c:\\a")
        and not fixture.is_abs("a/b") and not fixture.is_abs("./a") and not fixture.is_abs("C:a")
        and not fixture.is_abs("") and not fixture.is_abs(nil),
    "is_abs(C:/a)=" .. tostring(fixture.is_abs("C:/a")))

-- 14 ORDER 2322-a756: a failing arm is named even when its diagnostic was cut inside a UTF-8
-- character. In a child, so its FAIL line is never this fixture's own output.
do
    local w = T:scratch("cut")
    fs.write(w.rel .. "/cut.lua", 'local T = require("common.fixture").new("cut")\nT:arm("named", false, ("caf\\195\\169"):sub(1, 4))\nT:finish()\n')
    local r = proc.run{ argv = { fixture.plan_binary(), "script", "run", w.rel .. "/cut.lua" }, cwd = root, timeout_ms = 60000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    T:arm("14 a failing arm is named even when its diagnostic ends inside a UTF-8 character",
        r.code == 1 and text.contains(o, "FAIL: named") and text.contains(o, "caf?") and text.contains(o, "violation:cut:1-failed"), tostring(r.code) .. " " .. o:gsub("[\128-\255]", "?"))
end

-- 15 ORDER 2974-q53a: under direct_shell a stub of a real tool, first on PATH, is the one that runs.
do
    local w = T:scratch("stub")
    fs.mkdir(w.rel .. "/bin")
    fs.write(w.rel .. "/bin/uname", "#!/bin/sh\necho stub-uname\n")
    T:must{ "chmod", "+x", w.abs .. "/bin/uname" }
    local r = T:run{ fixture.direct_shell(), "-s", stdin = "uname\n", timeout_ms = 20000,
        env = { PATH = w.abs .. "/bin:" .. (env.get("PATH") or "/usr/bin:/bin") } }
    T:arm("15 under direct_shell a stub first on PATH beats the real tool", text.trim(r.stdout or "") == "stub-uname",
        fixture.direct_shell() .. " ran " .. tostring(r.stdout) .. tostring(r.stderr))
end

-- 16 ORDER 2974-q53a: an arm that skips on these two never skips off Windows.
T:arm("16 makes_links and keeps_modes are true everywhere but Windows",
    fixture.posix_shell() ~= "bash" or (fixture.makes_links() and fixture.keeps_modes()),
    "links=" .. tostring(fixture.makes_links()) .. " modes=" .. tostring(fixture.keeps_modes()))

-- 17 ORDER 2974-q53a: which() searches the directory it is given in the kit's own spelling
-- (C:/x on Windows), alone and second in a list. It found nothing there, so an "absent" arm passed.
do
    local w = T:scratch("which")
    fs.write(w.rel .. "/only-here-too", "#!/bin/sh\nexit 0\n")
    T:must{ "chmod", "+x", w.abs .. "/only-here-too" }
    local one, two = fixture.which("only-here-too", w.abs), fixture.which("only-here-too", "/usr/bin:" .. w.abs)
    -- A native Windows PATH, as a runner not started from Git's bash has it.
    local native = fixture.posix_shell() == "bash"
        or fixture.which("only-here-too", "C:\\Windows;" .. w.abs:gsub("/", "\\")) ~= nil
    T:arm("17 which searches a scratch directory, alone and in a list", one ~= nil and two ~= nil and native,
        tostring(one) .. " " .. tostring(two) .. " native=" .. tostring(native))
end

-- 18 ORDER 2535-cmlu: the line and the exit of each common.verdict function, each in a child.
do
    local w, wrong = T:scratch("verdict"), {}
    for i, c in ipairs({
        { 'ok("demo", 3)', "ok:demo:3 arms", 0 }, { 'violation("demo", 2)', "violation:demo:2-failed", 1 },
        { 'skip("demo", "no-tool")', "skip:demo:no-tool", 0 }, { 'refused("demo", "no-repo")', "refused:demo:no-repo", 1 },
        { 'emit("ok:demo:as written", 0)', "ok:demo:as written", 0 },
    }) do
        local f = w.rel .. "/v" .. i .. ".lua"
        fs.write(f, 'require("common.verdict").' .. c[1] .. "\nout.line(\"ran on\")\n")
        local r = proc.run{ argv = { fixture.plan_binary(), "script", "run", f }, cwd = root, timeout_ms = 60000 }
        if r.code ~= c[3] or text.trim(r.stdout or "") ~= c[2] then wrong[#wrong + 1] = c[1] .. " -> rc " .. tostring(r.code) .. " " .. (r.stdout or "") .. (r.stderr or "") end
    end
    T:arm("18 every common.verdict function prints its exact line, exits with its code and ends the script", #wrong == 0, table.concat(wrong, " | "))
end

T:finish()
