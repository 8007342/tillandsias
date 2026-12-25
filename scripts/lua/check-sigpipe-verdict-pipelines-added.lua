#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1084-nzqc, order:1130-qk7d, order:2141-2m3f, order:1443-xkwb, order:2701-gr4c
-- @env PATH HOME TMPDIR TILLANDSIAS_SIGPIPE_ROOT TILLANDSIAS_SIGPIPE_BASE TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_BOOTSTRAP_ALLOWLIST
--
-- check-sigpipe-verdict-pipelines-added.lua — ported from
-- scripts/check-sigpipe-verdict-pipelines-added.sh (2701-gr4c). Same rules,
-- same population line, same verdicts and exit codes, same REFUSED blocks.
--
-- WHAT IT REFUSES, in lines a change ADDS to a shell file that sets pipefail
-- (DIFF-SCOPED: the existing corpus is never judged; that is the census's job):
--   1 a VERDICT pipeline SIGPIPE can decide: an unbounded producer (cat, find,
--     git log/diff/..., grep -r, cargo, podman/docker logs/ps/...) or a printf/
--     echo of an expansion, piped into an early-exiting consumer (grep -q,
--     grep -m1, head, sed ...q), in an if/while/until/elif or before && / ||.
--     Under pipefail a MATCH then surfaces as a failure (1084-nzqc, 1130-qk7d).
--   2 a printf/echo WRITER piped into a reader that may not read stdin, in a
--     verdict position (2141-2m3f): the writer takes EPIPE.
-- A line carrying `sigpipe-ok:` is a reviewed exception. Backslash-continued
-- lines are judged as one logical line, touched if any physical line was added.
--
-- FIDELITY NOTES. The three named EREs run through `grep -E` / `sed -E`
-- (argv, no shell), exactly as the .sh ran them. The .sh's `case` globs are
-- reproduced literally: `[[:space:]]*if\ *` is ONE whitespace character, then
-- anything, then `if `, then anything; inside an ERE bracket `\(` is a
-- backslash and a paren.
--
--   population=<n> bootstrap=<b>                     (stderr; check-decider-retirement reads it)
--   ok:sigpipe-verdict-added:<n> checked                               0
--   violation:sigpipe-verdict-added:<n>                                1
--   blocked:sigpipe-verdict-added:scan-empty                           1
--   skip:sigpipe-verdict-added:base-unavailable:no-base-in-checkout:<ref>  0  (no base named)
--   could-not-run:sigpipe-verdict-added:base-unavailable:<ref>         3  (a named base is missing)

local function err(s) io.stderr:write(s .. "\n") end

local ROOT = env.get("TILLANDSIAS_SIGPIPE_ROOT") or ""
local here = text.trim(proc.run{ argv = { "pwd" }, timeout_ms = 5000 }.stdout or "")
if ROOT == "" then ROOT = here
elseif not (ROOT:sub(1, 1) == "/" or ROOT:find("^%a:[/\\]")) then ROOT = here .. "/" .. ROOT end
local named = (env.get("TILLANDSIAS_SIGPIPE_BASE") or "") .. (env.get("TILLANDSIAS_GATE_DIFF_BASE") or "")
local BASE = env.get("TILLANDSIAS_SIGPIPE_BASE") or ""
if BASE == "" then BASE = env.get("TILLANDSIAS_GATE_DIFF_BASE") or "" end
if BASE == "" then BASE = "origin/linux-next" end

local function run(argv, stdin)
    local r = proc.run{ argv = argv, cwd = ROOT, stdin = stdin, timeout_ms = 300000 }
    return r.stdout or "", (r.status == "exited") and r.code or -1
end
local function lines(s, keep_empty)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do if keep_empty or l ~= "" then out[#out + 1] = l end end
    return out
end
local function split0(s)
    local out = {}
    for p in s:gmatch("([^%z]+)") do out[#out + 1] = p end
    return out
end
local function sorted_unique(t)
    local seen, out = {}, {}
    for _, v in ipairs(t) do if v ~= "" and not seen[v] then seen[v] = true; out[#out + 1] = v end end
    table.sort(out) -- byte order, as LC_ALL=C sort
    return out
end

-- ── population (reported on stderr) ──────────────────────────────────────────
local tracked = split0((run({ "git", "ls-files", "-z", "--", "*.sh", "build.sh" })))
local untracked = split0((run({ "git", "ls-files", "-z", "--others", "--exclude-standard", "--", "*.sh", "build.sh" })))
local all_sh = {}
for _, f in ipairs(tracked) do all_sh[#all_sh + 1] = f end
for _, f in ipairs(untracked) do all_sh[#all_sh + 1] = f end
local PIPEFAIL_ERE = "^[[:space:]]*set[[:space:]]+-[a-zA-Z]*o[[:space:]]+pipefail"
local population = {}
if #all_sh > 0 then
    local argv = { "grep", "-lE", PIPEFAIL_ERE, "/dev/null" }
    for _, f in ipairs(all_sh) do argv[#argv + 1] = f end
    for _, f in ipairs(lines((run(argv)))) do if f ~= "/dev/null" then population[#population + 1] = f end end
end
population = sorted_unique(population)
local allowlist = env.get("TILLANDSIAS_BOOTSTRAP_ALLOWLIST") or ""
if allowlist == "" then allowlist = here .. "/scripts/portability/bootstrap-shell-allowlist.txt" end
local allow = {}
local ab = proc.run{ argv = { "cat", allowlist }, timeout_ms = 10000 }
if ab.status == "exited" and ab.code == 0 then
    for _, l in ipairs(lines(ab.stdout or "")) do
        local p = l:match("^(%S+)")
        if p and p:sub(1, 1) ~= "#" then allow[p] = true end
    end
end
local nb = 0
for _, f in ipairs(population) do if allow[f] then nb = nb + 1 end end
err(string.format("population=%d bootstrap=%d", #population, nb))

if #all_sh == 0 then
    err("  no tracked or untracked *.sh (or build.sh) under " .. ROOT .. "; nothing is guarded")
    verdict.emit("blocked:sigpipe-verdict-added:scan-empty", 1)
end

local _, bc = run({ "git", "rev-parse", "--verify", "--quiet", BASE .. "^{tree}" })
if bc ~= 0 then
    if named ~= "" then
        err("  why: the caller named base '" .. BASE .. "', and it does not resolve in " .. ROOT .. ", so no added line could be judged")
        err("  remedy: fetch it, or point TILLANDSIAS_SIGPIPE_ROOT/TILLANDSIAS_SIGPIPE_BASE at a repo and ref that agree")
        verdict.emit("could-not-run:sigpipe-verdict-added:base-unavailable:" .. BASE, 3)
    end
    err("  why: no base was named and this checkout has no " .. BASE .. " (a shallow or single-branch clone, or a mirror without it), so there is no diff to judge; this is not a pass")
    err("  remedy: git fetch origin linux-next, then re-run to have added lines judged")
    verdict.emit("skip:sigpipe-verdict-added:base-unavailable:no-base-in-checkout:" .. BASE, 0)
end

-- ── the three named EREs, run by grep -E / sed -E as the .sh ran them ────────
local UNBOUNDED_PRODUCER_RE = [=[(^|[;&|(]|[[:space:]])(/[^[:space:]|;&()]*/)?(cat|find|journalctl|coredumpctl|grep[[:space:]]+-[a-zA-Z]*[rR][a-zA-Z]*|git[[:space:]]+(log|diff|show|ls-files|ls-tree|grep)|cargo|podman[[:space:]]+(logs|events|ps|images)|docker[[:space:]]+(logs|ps|images))([[:space:]]|$)]=]
local PRODUCER_UNKNOWN_SIZE_RE = [=[(^|[;&|(]|[[:space:]])(printf|echo)([[:space:]]|$)[^|]*"\$]=]
local EARLY_EXIT_CONSUMER_RE = [=[\|[[:space:]]*(grep[[:space:]]+[^|]*-[a-zA-Z]*q|grep[[:space:]]+[^|]*-m[[:space:]]*1|head[[:space:]]|sed[[:space:]]+-n?[[:space:]]*.?[0-9]*q)]=]
local function ere(re, s)
    -- native-argv: the .sh's own grep -E on a here-string; the ERE is kept verbatim
    local _, c = run({ "grep", "-qE", re }, s .. "\n")
    return c == 0
end

local function is_space(ch) return ch ~= "" and ch:match("^%s$") ~= nil end
-- The .sh's case glob `[[:space:]]*KW\ *|KW\ *`: the line starts with KW+space,
-- or starts with one whitespace character and contains KW+space anywhere.
local function verdict_glob(l)
    for _, kw in ipairs({ "if ", "while ", "until ", "elif " }) do
        if l:sub(1, #kw) == kw then return true end
        if is_space(l:sub(1, 1)) and l:find(kw, 2, true) then return true end
    end
    return false
end

local function is_verdict_context(line)
    if verdict_glob(line) then return true end
    -- native-argv: the .sh's sed -E strip of everything up to the consumer, kept verbatim
    local after = run({ "sed", "-E", "s/.*" .. EARLY_EXIT_CONSUMER_RE .. "//" }, line)
    after = after:gsub("\n$", "")
    if after == line then return false end
    return after:find("&&", 1, true) ~= nil or after:find("||", 1, true) ~= nil
end

local FULL_READERS = {}
for w in ("cat tail awk gawk mawk sort uniq wc tee tr cut base64 md5sum sha1sum sha256sum jq yq xargs od hexdump cmp diff column paste fold fmt rev tac nl comm join split read while"):gmatch("%S+") do
    FULL_READERS[w] = true
end

-- A `|` inside quotes is not a pipe: mask it as \x02.
local function mask_quoted(l)
    local out, q = {}, nil
    for i = 1, #l do
        local c = l:sub(i, i)
        if not q then
            if c == "'" or c == '"' then q = c end
        elseif c == q then
            q = nil
        elseif c == "|" then
            c = "\2"
        end
        out[#out + 1] = c
    end
    return table.concat(out)
end

-- printf/echo where the preceding char is start or one of [[:space:]\(!;&]
-- (an ERE bracket: the backslash is literal) and the next is space or end.
local function writer_at_start(prod)
    for _, kw in ipairs({ "printf", "echo" }) do
        local init = 1
        while true do
            local p = prod:find(kw, init, true)
            if not p then break end
            local before = p > 1 and prod:sub(p - 1, p - 1) or ""
            local nxt = prod:sub(p + #kw, p + #kw)
            if (before == "" or is_space(before) or before:match("^[\\(!;&]$")) and (nxt == "" or is_space(nxt)) then
                return true
            end
            init = p + 1
        end
    end
    return false
end

local function writer_into_nonreader(line)
    -- case "$1" in *printf*'|'*|*echo*'|'*)
    local pp, pe = line:find("printf", 1, true), line:find("echo", 1, true)
    local ok = (pp and line:find("|", pp + 6, true)) or (pe and line:find("|", pe + 4, true))
    if not ok then return false end
    if line:gsub("^%s+", ""):sub(1, 1) == "#" then return false end -- a comment decides nothing
    local l = mask_quoted(line)
    local s = l:gsub("||", "\1")
    local bar = s:find("|", 1, true)
    if not bar then return false end
    local prod, rest = s:sub(1, bar - 1), s:sub(bar + 1)
    if not writer_at_start(prod) then return false end
    local cons = rest:match("^([^|;&\1]*)") or ""
    cons = cons:gsub("^%s+", "")
    local w = cons:match("^(%S*)") or ""
    w = w:gsub('"', ""):gsub("'", ""):gsub("^.*/", "")
    if w == "" then return false end
    if w:sub(1, 1) == "(" or w:sub(1, 1) == "{" or w == "if" or w == "then" or w == "do" or w == "else"
        or w:find("=", 1, true) then return false end
    if w == "grep" or w == "egrep" or w == "fgrep" or w == "head" or w == "sed" then return false end
    if w:find("JQ", 1, true) or w:find("jq", 1, true) then return false end
    if FULL_READERS[w] then return false end
    if verdict_glob(l) then return true end
    -- [[ "$prod" =~ (^|[[:space:]])\![[:space:]] ]]
    for i = 1, #prod do
        if prod:sub(i, i) == "!" and (i == 1 or is_space(prod:sub(i - 1, i - 1))) and is_space(prod:sub(i + 1, i + 1)) then
            return true
        end
    end
    -- after="${rest#*"$cons"}": everything after the first occurrence of cons
    local after = rest
    local cp = cons ~= "" and rest:find(cons, 1, true) or nil
    if cons == "" then after = rest elseif cp then after = rest:sub(cp + #cons) end
    return after:find("&&", 1, true) ~= nil or after:find("\1", 1, true) ~= nil
end

local function sets_pipefail(body)
    for _, l in ipairs(lines(body)) do
        if l:match("^%s*set%s+%-%a*o%s+pipefail") then return true end
    end
    return false
end
local function trim100(s) return (s:gsub("^%s+", "")):sub(1, 100) end

-- ── the changed files ───────────────────────────────────────────────────────
local changed = {}
for _, f in ipairs(lines((run({ "git", "diff", "--name-only", BASE })))) do changed[#changed + 1] = f end
for _, f in ipairs(lines((run({ "git", "ls-files", "--others", "--exclude-standard" })))) do changed[#changed + 1] = f end
changed = sorted_unique(changed)

local checked, violations = 0, 0
for _, f in ipairs(changed) do
    local body, fc = run({ "cat", "--", f })
    if fc == 0 and f:match("%.sh$") and sets_pipefail(body) then
        local added = {}
        local _, tc = run({ "git", "ls-files", "--error-unmatch", "--", f })
        if tc == 0 then
            local d = run({ "git", "diff", BASE, "--", f })
            for _, l in ipairs(lines(d, true)) do
                if l:sub(1, 1) == "+" then added[#added + 1] = l:sub(2) end
            end
        else
            for _, l in ipairs(lines(body, true)) do added[#added + 1] = l end
            if added[#added] == "" then added[#added] = nil end
        end
        if #added > 0 then
            checked = checked + 1
            local addset = {}
            for _, a in ipairs(added) do addset[a] = true end
            local phys = lines(body, true)
            if phys[#phys] == "" then phys[#phys] = nil end
            local logical, touched = nil, false
            for _, p in ipairs(phys) do
                if logical then logical = logical .. " " .. p:gsub("^%s+", "") else logical = p end
                if addset[p] then touched = true end
                if logical:sub(-1) == "\\" then
                    logical = logical:sub(1, -2)
                else
                    local a, was = logical, touched
                    logical, touched = nil, false
                    if was and a ~= "" and not a:find("sigpipe-ok:", 1, true) then
                        if writer_into_nonreader(a) then
                            violations = violations + 1
                            err("REFUSED: " .. f .. " — this change ADDS a writer piped into a reader that may not read (2141-2m3f):")
                            err("         " .. trim100(a))
                            err("         If the reader exits without consuming stdin, the writer takes EPIPE and")
                            err("         pipefail fails a line whose command succeeded. Feed it a here-string:")
                            err('         cmd <<<"$var"   (or cmd <<<$\'literal\')')
                            err("         Reviewed and the reader always consumes stdin? append: # sigpipe-ok: <reason>")
                        elseif is_verdict_context(a) and ere(EARLY_EXIT_CONSUMER_RE, a) then
                            local producer = a:match("^([^|]*)") or a
                            if ere(UNBOUNDED_PRODUCER_RE, producer) or ere(PRODUCER_UNKNOWN_SIZE_RE, producer) then
                                violations = violations + 1
                                err("REFUSED: " .. f .. " — this change ADDS a verdict pipeline that SIGPIPE can decide:")
                                err("         " .. trim100(a))
                                err("         An unbounded producer feeds an early-exiting consumer under pipefail,")
                                err("         so a MATCH can surface as a failure. Capture first, or use a")
                                err('         here-string: grep -q PATTERN <<<"$var"')
                                err("         Reviewed and genuinely bounded? append: # sigpipe-ok: <reason>")
                            end
                        end
                    end
                end
            end
        end
    end
end

if violations > 0 then
    err("This check is diff-scoped — it flags ONLY pipelines added in this change, never the existing corpus.")
    err("  why: " .. violations .. " added pipeline(s) let SIGPIPE decide a verdict under pipefail (each REFUSED block above names one)")
    err('  remedy: at each site, capture the output first or use a here-string (grep -q PATTERN <<<"$var"); a genuinely bounded one takes # sigpipe-ok: <reason>')
    verdict.emit("violation:sigpipe-verdict-added:" .. violations, 1)
end
verdict.emit("ok:sigpipe-verdict-added:" .. checked .. " checked", 0)
