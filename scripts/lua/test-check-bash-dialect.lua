#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:761-g36m, order:1055-6yp8, order:1374-4u6i, order:1553-x8js, order:2377-znx4, order:2872-79zg, order:2872-q4dl, order:2926-q637, order:2927-8rnm, order:2877-k55a, order:2884-shbl
--
-- test-check-bash-dialect.lua — check-bash-dialect.lua refuses what bash 3.2 or BSD tools cannot
-- run, passes the portable form beside it, and honours a named exemption. Ported from the .sh of the
-- same name (2377-znx4). Each arm is one scratch script; the last group asks this host's sed whether the
-- refused and the passed spellings are what the rules say.
--
-- EQUIVALENCE (2872-79zg): check-bash-dialect.lua is now a shim over the plan
-- binary's check-bash-dialect subcommand, ported in slices. Every check() below
-- ALSO runs the Lua it replaced, frozen at FROZEN, on the same scratch files, and
-- the EQUIV arms at the end require identical stdout, stderr and rc: over this
-- fixture corpus (a refused and a passed body for every rule), over one corpus
-- holding every refused body at once, and over the real tree, read ONCE into a
-- scratch snapshot that every side is rooted at (2872-q4dl; SNAPSHOT-CONTROL),
-- with one EQUIV[<group>] arm per rule group slices 2-4 ported (slice 4,
-- 2927-8rnm: sed-brace, sed-i, stat-c, the delegate gone; slice 3,
-- 2926-q637: both case-in-$( ) passes, and the images/ pass, which only a run
-- with no scan dir reads, over a scratch root of its own). EQUIV-CONTROL
-- shows that a planted one-byte difference is caught. STRIPPED and STALE-BINARY
-- pin the shim's binary lookup and its frozen-Lua fallback, each with a control.
-- STRIPPED needs no binary beside any checkout: the shim runs the runner
-- itself, arg[-1] (2884-shbl), so 2877-k55a's skip is gone; STRIPPED-SELF-
-- CONTROL hides or bogs that self-path (no-plan-binary), and STRIPPED-CONTROL
-- keeps the shared lookup's target/ rung honest.
--
-- Usage: tillandsias-plan script run scripts/lua/test-check-bash-dialect.lua
-- Verdict: ok:check-bash-dialect-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("check-bash-dialect-fixture")
local SH, PLAN, ROOT = fixture.posix_shell(), fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local CLEAN = "ok:bash-dialect-clean"
local FROZEN = "scripts/lua/testdata/frozen-lua/check-bash-dialect.lua"
local equiv = {}   -- { what, rc, out, err, frc, fout, ferr } per check()
local function both(what, e)
    local function one(argv, named)
        local ee = {}
        for k, v in pairs(e) do ee[k] = v end
        -- 2877-k55a: the shim is NAMED this fixture's binary, so these arms never
        -- depend on one beside the checkout (STRIPPED alone tests that lookup)
        if named then ee.TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN end
        local r = proc.run{ argv = argv, cwd = ROOT, env = ee, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
        return r, (r.status == "exited" and r.code or -1)
    end
    local r, rc = one({ PLAN, "script", "run", "scripts/lua/check-bash-dialect.lua" }, true)
    local f, frc = one({ PLAN, "script", "run", FROZEN })
    -- the subcommand itself, so a shim that fell back to the frozen Lua (a
    -- stale binary) cannot make the comparison trivial
    local d, drc = one({ PLAN, "check-bash-dialect" })
    for _, x in ipairs({ { "shim", r, rc }, { "subcommand", d, drc } }) do
        equiv[#equiv + 1] = { what = what .. " (" .. x[1] .. ")", rc = x[3], out = x[2].stdout or "", err = x[2].stderr or "",
            frc = frc, fout = f.stdout or "", ferr = f.stderr or "" }
    end
    return r
end
-- nil when every pair matches, else the first mismatch (a function, so the
-- control can feed it a planted difference)
local function first_mismatch(list)
    for _, p in ipairs(list) do
        if p.rc ~= p.frc or p.out ~= p.fout or p.err ~= p.ferr then
            return p.what .. ": shim rc=" .. p.rc .. " [" .. p.out:sub(1, 200) .. "] vs frozen rc=" .. p.frc .. " [" .. p.fout:sub(1, 200) .. "]"
                .. (p.err ~= p.ferr and (" stderr differs: [" .. p.err:sub(1, 300) .. "] vs [" .. p.ferr:sub(1, 300) .. "]") or "")
        end
    end
    return nil
end
local function check(files, how)
    local d, list, names = T:scratch(), {}, {}
    for n, b in pairs(files) do
        fs.write(d.rel .. "/" .. n, "#!/usr/bin/env bash\n" .. b)
        list[#list + 1] = d.abs .. "/" .. n
        names[#names + 1] = n
    end
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") }
    if how == "files" then e.TILLANDSIAS_DIALECT_SCAN_FILES = table.concat(list, "\n") else e.TILLANDSIAS_DIALECT_SCAN_DIR = d.abs end
    local r = both(table.concat(names, ","), e)
    return { rc = r.code, out = text.trim(r.stdout or ""), why = "rc=" .. tostring(r.code) .. " " .. (r.stdout or ""):sub(1, 200) .. (r.stderr or ""):sub(1, 300) }
end
local REFUSED = {}
local function refused(name, body)
    REFUSED[#REFUSED + 1] = body
    local x = check{ ["x.sh"] = body }
    T:arm(name .. " is refused", x.rc == 1 and x.out == "blocked:bash4-unguarded:1", x.why)
end
local function passes(name, body)
    local x = check{ ["x.sh"] = body }
    T:arm(name .. " passes", x.rc == 0 and x.out == CLEAN, x.why)
end
-- COMPOSED, so this file never spells an invocation another guard refuses.
local S, C, A, MF, ST = "s" .. "ed", "ca" .. "se", "a" .. "wk", "map" .. "file", "st" .. "at"
local LOWER = 'x="$1"\nprintf %s "${x,,}"\n'
refused("bash4: an unguarded expansion", LOWER)
passes("bash4: one behind a BASH_VERSINFO guard", 'if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then echo "refused:bash4-required" >&2; exit 3; fi\n' .. LOWER)
passes("bash4: a clean script", "echo ok\n")
refused("bash4: an unguarded builtin", MF .. ' -t arr < "$1"\n')
passes("bash4: the dual marker", "# bash-dialect: dual (probed fallback)\nif TZ=UTC0 printf '%(%s)T' -1 >/dev/null 2>&1; then TZ=UTC0 printf '%(%s)T' -1; else date +%s; fi\n")
passes("bash4: a comment that mentions one", "# never use ${x,,} or " .. MF .. " here\necho ok\n")
refused("date: +%s%3N", 't="$(date +%s%3N)"\necho "$t"\n')
passes("date: the same with its exemption", 't="$(date +%s%3N)" # gnu-date: ok (digit-validated)\necho "$t"\n')
refused("date: -u -d", 't=$(date -u -d "@123" +%s)\necho "$t"\n')
refused("date: -d", "date -d yesterday +%Y\n")
refused("arrays: declare -gA", "declare -gA M=()\n")
passes("arrays: declare -a", "declare -a L=()\necho ok\n")
refused("arrays: local -A", "f() { local -A m=(); m[x]=1; }\nf\n")
passes("arrays: local -r", 'f() { local -r x=1; echo "$x"; }\nf\n')
local HEAD = "set -euo pipefail\nfile_list=()\n"
local FILL = 'if [ -n "${X:-}" ]; then\n    file_list+=("a")\nfi\n'
refused("empty array under set -u", HEAD .. FILL .. 'for file in "${file_list[@]}"; do\n    echo "$file"\ndone\n')
passes("empty array: the + form", HEAD .. FILL .. 'for file in ${file_list[@]+"${file_list[@]}"}; do\n    echo "$file"\ndone\n')
passes("empty array: the exemption", HEAD .. 'file_list+=("a")\nfor file in "${file_list[@]}"; do # maybe-empty: ok (populated above)\n    echo "$file"\ndone\n')
passes("empty array: a count", HEAD .. 'if [ "${#file_list[@]}" -eq 0 ]; then echo none; fi\n')
passes("empty array: without set -u", 'file_list=()\nfor file in "${file_list[@]}"; do\n    echo "$file"\ndone\n')
local RANGE = "'/if \\[ -n \"\\${TILLANDSIAS_SIDECAR_TARGET_DIR/,/^fi/p'"
refused("procsub: sourcing one with a dot", "    . <(" .. S .. " -n " .. RANGE .. ' "$SIDECAR")\n')
refused("procsub: sourcing one by name", "source <(printf X=1)\n")
passes("procsub: the eval form", '    eval "$(' .. S .. " -n " .. RANGE .. ' "$SIDECAR")"\n')
passes("procsub: one not sourced", "diff <(sort a) <(sort b)\nwhile read -r l; do :; done < <(ls)\n")
passes("procsub: the exemption", ". <(printf X=1) # procsub-source: ok (fixture)\n")
refused("awk -v of many lines, piped (88tp)", "_pt_digests=\"$(tr '\\n' '\\0' <<<\"$_pt_files\" | xargs -0 sha256sum 2>/dev/null || true)\"\n{ printf '%s' \"$_PER_TEST_LOG\" | " .. A .. " -F'\\t' \\\n    -v digests=\"$_pt_digests\" \\\n    'BEGIN { n = split(digests, dl, \"\\n\") } { print }'; } 2>/dev/null || true\n")
refused("awk -v of many lines, captured (tsfu)", "floor_text=\"$(grep -vE '^#' \"$FLOOR\")\"\njoined=\"$(" .. A .. " -v ft=\"$floor_text\" '\n    BEGIN { n = split(ft, L, \"\\n\") } NF == 2 { print }' <<<\"$counts\")\"\n")
passes("awk: ENVIRON instead", "joined=\"$(FT=\"$floor_text\" " .. A .. " 'BEGIN { n = split(ENVIRON[\"FT\"], L, \"\\n\") }' <<<\"$counts\")\"\n")
passes("awk: -v of a scalar", "ps -W | " .. A .. " -v p=\"$pid\" '$4 == p { found = 1 } END { exit !found }'\n")
passes("awk: the exemption", A .. " -v t=\"$tags\" 'BEGIN { n = split(t, T, \"\\n\") }' # awk-v-multiline: ok (fixture)\n")
local ONE = "x=$(" .. C .. ' "$1" in /*) echo a ;; *) echo r ;; esac)\n'
refused("case in $(): one line", ONE)
passes("case in $(): one line, parenthesised", "x=$(" .. C .. ' "$1" in (/*) echo a ;; (*) echo r ;; esac)\n')
refused("case in $(): many lines", "x=$(\n  " .. C .. ' "$1" in\n    /*) echo a ;;\n    *) echo r ;;\n  esac\n)\n')
passes("case in $(): many lines, parenthesised", "x=$(\n  " .. C .. ' "$1" in\n    (/*) echo a ;;\n    (*) echo r ;;\n  esac\n)\n')
refused("case in $(): quoted and nested", 'P="$(cd / && _p="$(pwd)" && ' .. C .. ' "$_p" in /*) printf a ;; *) printf r ;; esac)"\n')
passes("case in $(): the exemption", "x=$(" .. C .. ' "$1" in /*) echo a ;; esac) # case-in-cs: ok (fixture)\n')
passes("case outside $()", "( " .. C .. ' "$1" in /*) echo a ;; esac )\nf() { ' .. C .. ' "$1" in /*) echo a ;; esac; }\nx=$(f "$1")\n')
local x = check({ ["x.sh"] = ONE }, "files")
T:arm("scan: a named file list scopes it the same", x.out == "blocked:bash4-unguarded:1", x.why)
x = check{ ["a.sh"] = MF .. ' -t arr < "$1"\n', ["b.sh"] = LOWER }
T:arm("scan: two files count two", x.rc == 1 and x.out == "blocked:bash4-unguarded:2", x.why)
refused("sed: {p}", S .. " -n '/a/{p}' \"$1\"\n")
passes("sed: {p;}", S .. " -n '/a/{p;}' \"$1\"\n")
refused("sed: a # delimiter then }", S .. ' "\\\\#marker line#{n;s#return 0#return 1#}" "$G" > "$M"\n')
passes("sed: a # delimiter then ;}", S .. ' "\\\\#marker line#{n;s#return 0#return 1#;}" "$G" > "$M"\n')
refused("sed: {s/x/y/}", S .. " '/a/{s/x/y/}' \"$1\"\n")
refused("sed: a nested close", S .. " -n '1{/a/{p;}}' \"$1\"\n")
passes("sed: nested and terminated, braces in text", S .. " -n '1{/a/{p;};}' \"$1\"\nx=\"${HOME}/s/{a}\"; " .. S .. ' "s/${x}/{lit}/" "$1"\n')
passes("sed: -e per command", S .. " -e ':a' -e '/\\\\$/{N;s/\\\\\\n//;ba' -e '}' \"$1\"\n")
passes("sed: braces over lines", S .. " -n '/a/{\np\n}' \"$1\"\n")
passes("sed: the marker with a reason", S .. " -n '/a/{p}' \"$1\" # sed-brace: ok (fixture: GNU-only tool, never run on darwin)\n")
refused("sed: the marker with none", S .. " -n '/a/{p}' \"$1\" # sed-brace: ok\n")
for _, form in ipairs{ "-i 's/a/b/' \"$f\"", "-i \"s/a/$v/\" \"$f\"", "-i '2i cat >/dev/null' \"$f\"", "-i '' 's/a/b/' \"$f\"", "-n -i 's/a/b/' \"$f\"" } do
    refused("sed in place, no suffix [" .. form .. "]", S .. " " .. form .. "\n")
end
passes("sed in place: the portable forms and a mention", S .. " 's/a/b/' \"$f\" > \"$f.tmp\" && mv \"$f.tmp\" \"$f\"\n" .. S .. " -i.bak 's/a/b/' \"$f\" && rm -f \"$f.bak\"\necho \"never write " .. S .. " -i 's/a/b/' here\"\n")
refused("stat -c with no fallback", "m=\"$(" .. ST .. " -c %Y \"$d\" 2>/dev/null || echo '')\"\n")
refused("stat -f -c", 't="$(' .. ST .. ' -f -c %T "$d" 2>/dev/null)" || t=""\n')
passes("stat -c with a BSD fallback", 'm="$(' .. ST .. ' -c %Y "$d" 2>/dev/null || ' .. ST .. ' -f %m "$d" 2>/dev/null)"\nif ! mode="$(' .. ST .. " -c '%a' \"$f\" 2>/dev/null)\"; then\n    mode=\"$(" .. ST .. " -f '%Lp' \"$f\")\"\nfi\n")
passes("stat -c with its fallback in the same function", '_mt() {\n  local m\n  m="$(' .. ST .. ' -c %Y "$1" 2>/dev/null)" && { echo "$m"; return; }\n  :\n  :\n  :\n  :\n  ' .. ST .. ' -f %m "$1"\n}\n')
passes("stat -c with its marker and a reason", 't="$(' .. ST .. ' -c %a /dev/net/tun 2>/dev/null)" # stat-c: ok (linux-only device probe)\n')

-- ── EQUIV per ported group (2872-q4dl) ────────────────────────────────────
-- One positive and one negative per slice-2 group, through check(), so the
-- shim, the subcommand and the frozen Lua all judge them; the arms below read
-- those runs back by group.
local DU = "d" .. "u"
local GROUPS = {
    { "gnu-date", "UNEXEMPTED GNU-date-ism", 't="$(date +%s%3N)"\necho "$t"\n', 'd="$(date -u +%Y)"\necho "$d"\n' },
    { "gnu-du", "UNEXEMPTED GNU-du-ism", 'n="$(' .. DU .. ' -sb "$d" | cut -f1)"\necho "$n"\n', DU .. ' -sk "$d"\n' },
    { "gnu-sed", "UNEXEMPTED GNU-sed class", S .. " 's/\\s\\+//' \"$1\"\n", S .. " 's/[[:space:]]*//' \"$1\"\n" },
    { "bash4-builtin", "UNEXEMPTED bash-4 builtin", 'read -r -N 3 x < "$1"\necho "$x"\n', 'read -r -n 3 x < "$1"\necho "$x"\n' },
    { "procsub-source", "SOURCED process substitution", "source <(printf X=1)\n", 'eval "$(printf X=1)"\n' },
    { "empty-array", "EMPTY-ARRAY expansion under set -u", HEAD .. 'for f in "${file_list[@]}"; do echo "$f"; done\n',
        HEAD .. 'for f in ${file_list[@]+"${file_list[@]}"}; do echo "$f"; done\n' },
    { "awk-v", "MULTI-LINE awk -v value", A .. " -v t=\"$tags\" 'BEGIN { n = split(t, T, \"\\n\") }'\n",
        "T=\"$tags\" " .. A .. " 'BEGIN { n = split(ENVIRON[\"T\"], L, \"\\n\") }'\n" },
    -- slice 3 (2926-q637)
    { "case-in-cs", "UNPARENTHESISED case pattern inside $( )", ONE, "x=$(" .. C .. ' "$1" in (/*) echo a ;; (*) echo r ;; esac)\n' },
    { "case-in-cs-open", "UNPARENTHESISED case pattern inside $( )",
        'v="$(git log | while read -r a b; do\n  ' .. C .. ' "$a" in origin | origin/HEAD) continue ;; esac\ndone)"\n',
        'v="$(git log | while read -r a b; do\n  ' .. C .. ' "$a" in (origin | origin/HEAD) continue ;; esac\ndone)"\n' },
    -- slice 4 (2927-8rnm)
    { "sed-brace", "UNTERMINATED sed brace group", S .. " -n '1{/a/{p;}}' \"$1\"\n", S .. " -n '1{/a/{p;};}' \"$1\"\n" },
    { "sed-i", "SUFFIXLESS sed -i", S .. " -i 's/a/b/' \"$f\"\n", S .. " -i.bak 's/a/b/' \"$f\" && rm -f \"$f.bak\"\n" },
    { "stat-c", "GNU-only stat -c", 'm="$(' .. ST .. ' -c %Y "$d" 2>/dev/null || echo \'\')"\n', 'm="$(' .. ST .. ' -c %Y "$d" 2>/dev/null || ' .. ST .. ' -f %m "$d")"\n' },
}
local group_runs = {}
for _, g in ipairs(GROUPS) do
    local from = #equiv + 1
    check{ ["pos.sh"] = g[3], ["neg.sh"] = g[4] }
    group_runs[g[1]] = { from = from, to = #equiv }
end

-- ── one snapshot of the population (2872-q4dl) ────────────────────────────
-- Each side used to walk the real tree itself, so a guard running in parallel
-- that added or removed a .sh between the frozen run and the shim's split the
-- populations (yoga: 168 vs 167). snapshot() reads the population ONCE (the
-- scripts/*.sh and scripts/*/*.sh the checker walks, build.sh, the images/
-- tree and the bootstrap allowlist) into a scratch root, and every side is
-- rooted there through TILLANDSIAS_REPO_ROOT, which the runner and the
-- subcommand both honour. src is "" for the real tree, or "<rel>/".
local function snapshot(src)
    local snap, judged = T:scratch(), 0
    local function copy(rel)
        local ok, body = pcall(fs.read, src .. rel)
        if not ok or body == nil then return false end
        local dir = rel:match("^(.*)/[^/]+$")
        if dir then fs.mkdir(snap.rel .. "/" .. dir) end
        fs.write(snap.rel .. "/" .. rel, body)
        return true
    end
    for _, top in ipairs{ "scripts", "images" } do
        local ok, all = pcall(fs.walk, src .. top, { suffix = ".sh" })
        for _, f in ipairs(ok and all or {}) do
            local rel = f:sub(#src + 1)
            local depth = select(2, rel:gsub("/", ""))
            if top == "images" then copy(rel)
            elseif depth <= 2 and copy(rel) then judged = judged + 1 end
        end
    end
    if copy("build.sh") then judged = judged + 1 end
    copy("scripts/portability/bootstrap-shell-allowlist.txt")
    return snap, judged
end
local function population(argv, root)
    local r = proc.run{ argv = argv, cwd = ROOT, env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_REPO_ROOT = root },
        env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
    return (r.stderr or ""):match("population=%d+") or ("none: " .. (r.stdout or ""):sub(1, 120))
end
-- SNAPSHOT-CONTROL: a .sh added to the live tree between the frozen run and
-- the subcommand's leaves a snapshot's two populations equal; the same
-- addition between two runs over the LIVE tree splits them (so the control
-- can see a split at all).
do
    local live = T:scratch()
    fs.mkdir(live.rel .. "/scripts")
    fs.write(live.rel .. "/scripts/a.sh", "#!/usr/bin/env bash\necho ok\n")
    local snap = snapshot(live.rel .. "/")
    local p_frozen = population({ PLAN, "script", "run", FROZEN }, snap.abs)
    fs.write(live.rel .. "/scripts/b.sh", "#!/usr/bin/env bash\necho ok\n")
    local p_sub = population({ PLAN, "check-bash-dialect" }, snap.abs)
    local l_frozen = population({ PLAN, "script", "run", FROZEN }, live.abs)
    fs.write(live.rel .. "/scripts/c.sh", "#!/usr/bin/env bash\necho ok\n")
    local l_sub = population({ PLAN, "check-bash-dialect" }, live.abs)
    T:arm("SNAPSHOT-CONTROL: a file added between the two runs does not split a snapshot's populations, and does split two live walks",
        p_frozen == "population=1" and p_sub == p_frozen and l_frozen == "population=2" and l_sub == "population=3",
        "snapshot " .. p_frozen .. " / " .. p_sub .. "; live " .. l_frozen .. " / " .. l_sub)
end

-- ── EQUIV (2872-79zg) ──────────────────────────────────────────────────────
local snap_n
do
    local all = {}
    for i, b in ipairs(REFUSED) do all[("r%02d.sh"):format(i)] = b end
    all["clean.sh"] = "echo ok\n"
    local x = check(all)
    T:arm("scan: every refused body at once counts each file once", x.out == "blocked:bash4-unguarded:" .. #REFUSED, x.why)
    local snap
    snap, snap_n = snapshot("")
    both("real tree", { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_REPO_ROOT = snap.abs })
end
local mm = first_mismatch(equiv)
T:arm("EQUIV: shim and frozen Lua agree (stdout, stderr, rc) on all " .. #equiv .. " runs (fixtures, every refused body at once, real tree)", mm == nil, mm or "")
local tree = equiv[#equiv]
T:arm("EQUIV: the real-tree pair ran and judged one snapshot of " .. snap_n .. " files",
    tree.what == "real tree (subcommand)" and tree.out:find("bash-dialect", 1, true) ~= nil
        and tree.err:find("population=" .. snap_n .. " ", 1, true) ~= nil and tree.ferr:find("population=" .. snap_n .. " ", 1, true) ~= nil,
    tree.out .. " " .. tree.err:sub(1, 120))
local function count(s, lit) local n, at = 0, 1; while true do local a, b = s:find(lit, at, true); if not a then return n end; n, at = n + 1, b + 1 end end
for _, g in ipairs(GROUPS) do
    local runs, sub_mm = group_runs[g[1]], {}
    for k = runs.from, runs.to do sub_mm[#sub_mm + 1] = equiv[k] end
    local m = first_mismatch(sub_mm)
    local named, hdr = true, g[2]:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    for _, p in ipairs(sub_mm) do
        named = named and p.err:find(hdr .. " in '[^']*/pos%.sh'") ~= nil and p.err:find(hdr .. " in '[^']*/neg%.sh'") == nil
    end
    local tn, fn = count(tree.err, g[2]), count(tree.ferr, g[2])
    T:arm("EQUIV[" .. g[1] .. "]: shim, subcommand and frozen Lua agree on its positive (named) and negative (not named), and on the real-tree snapshot (" .. tn .. " finding(s))",
        m == nil and named and tn == fn,
        (m or "") .. (named and "" or " positive not named or negative named") .. " tree " .. tn .. " vs frozen " .. fn)
end
-- EQUIV[case-in-cs-images] (2926-q637): images/**/*.sh are read for the
-- case rule only, and only when no scan dir is named, so this pair is rooted at
-- a scratch tree of its own (a clean scripts/a.sh, a positive and a negative
-- under images/) rather than run through check().
do
    local OPEN
    for _, g in ipairs(GROUPS) do if g[1] == "case-in-cs-open" then OPEN = g end end
    local r = T:scratch()
    fs.mkdir(r.rel .. "/scripts"); fs.mkdir(r.rel .. "/images/x")
    fs.write(r.rel .. "/scripts/a.sh", "#!/usr/bin/env bash\necho ok\n")
    fs.write(r.rel .. "/images/x/pos.sh", "#!/usr/bin/env bash\n" .. OPEN[3])
    fs.write(r.rel .. "/images/x/neg.sh", "#!/usr/bin/env bash\n" .. OPEN[4])
    local from = #equiv + 1
    both("images", { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_REPO_ROOT = r.abs })
    local runs = {}
    for k = from, #equiv do runs[#runs + 1] = equiv[k] end
    local m, named = first_mismatch(runs), #runs == 2
    for _, p in ipairs(runs) do
        named = named and p.out:find("blocked:bash4-unguarded:1", 1, true) ~= nil
            and p.err:find("UNPARENTHESISED case pattern inside $( ) in 'images/x/pos.sh'", 1, true) ~= nil
            and p.err:find("images/x/neg.sh", 1, true) == nil
    end
    T:arm("EQUIV[case-in-cs-images]: shim, subcommand and frozen Lua agree on an images/ positive (named, counted) and negative (not named)",
        m == nil and named, (m or "") .. (named and "" or " positive not named or negative named: " .. (runs[1] and runs[1].err:sub(1, 300) or "")))
end
local planted = { { what = "planted", rc = tree.rc, out = tree.out, err = tree.err, frc = tree.frc, fout = tree.fout .. "x", ferr = tree.ferr } }
T:arm("EQUIV-CONTROL: a planted one-byte stdout difference is caught", first_mismatch(planted) ~= nil, "first_mismatch passed a planted difference")

-- ── the shim's two protections (2872-79zg, as 2872-847h) ──────────────────
-- STRIPPED: no binary named, the shim runs the runner itself (same verdict),
-- its lib-less copy too; control: self-path hidden or bogus is
-- could-not-run:bash-dialect:no-plan-binary. STALE-BINARY: a binary answering
-- "unknown subcommand" makes the shim run the frozen Lua (same verdict);
-- control: the scratch copy, no frozen file beside it, is
-- could-not-run:bash-dialect:stale-binary.
do
    local corpus = T:scratch()
    fs.write(corpus.rel .. "/x.sh", "#!/usr/bin/env bash\n" .. LOWER)
    local co = T:scratch()   -- a checkout with the shim and no target/
    fs.mkdir(co.rel .. "/scripts/lua")
    fs.write(co.rel .. "/scripts/lua/check-bash-dialect.lua", fs.read("scripts/lua/check-bash-dialect.lua"))
    local SHIM, COPY = ROOT .. "/scripts/lua/check-bash-dialect.lua", co.abs .. "/scripts/lua/check-bash-dialect.lua"
    -- the copy runs rooted in its own scratch repo, so no probe finds this checkout's target/
    T:run{ "git", "init", "-q", co.abs }
    local function shim(script, over)
        local e = { HOME = env.get("HOME"), PATH = env.get("PATH"), TILLANDSIAS_DIALECT_SCAN_DIR = corpus.abs }
        local cwd = ROOT
        if script == COPY then cwd = co.abs; e.TILLANDSIAS_REPO_ROOT = co.abs end
        for k, v in pairs(over) do e[k] = v end
        local r = proc.run{ argv = { PLAN, "script", "run", script }, cwd = cwd, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
        return (r.status == "exited" and r.code or -1), text.trim(r.stdout or ""), (r.stderr or "")
    end
    local WANT = "blocked:bash4-unguarded:1"
    local STRIP = { TILLANDSIAS_PLAN_BIN = "", TILLANDSIAS_SCRIPT_RUNNER_BIN = "", CARGO_TARGET_DIR = "", PATH = "/usr/bin:/bin" }
    local NO_BIN = "could-not-run:bash-dialect:no-plan-binary"
    -- 2884-shbl: the runner's self-path (arg[-1]) hidden or bogus, planted
    -- right after a shim copy's header
    local function plant_self(src, value)
        return (src:gsub("\nlocal ", "\narg[-1] = " .. value .. "\nlocal ", 1))
    end
    -- STRIPPED (2884-shbl): nothing named, no target/ beside the copy, no
    -- lib/lua in it: the shim and its copy run the runner itself (arg[-1]).
    -- No skip: a fresh worktree is exactly what this arm runs.
    local s_rc, s_o = shim(SHIM, STRIP)
    local n_rc, n_o = shim(COPY, STRIP)
    T:arm("STRIPPED: with no plan binary named and none beside either checkout, the shim and its lib-less scratch copy run the runner itself (arg[-1]) and give the real verdict",
        s_rc == 1 and s_o == WANT and n_rc == 1 and n_o == WANT,
        "stripped rc=" .. s_rc .. " [" .. s_o .. "]; copy rc=" .. n_rc .. " [" .. n_o .. "]")
    local copy_src = fs.read(co.rel .. "/scripts/lua/check-bash-dialect.lua")
    fs.write(co.rel .. "/scripts/lua/check-bash-dialect.lua", plant_self(copy_src, "nil"))
    local h_rc, h_o = shim(COPY, STRIP)
    fs.write(co.rel .. "/scripts/lua/check-bash-dialect.lua", plant_self(copy_src, '"/nonexistent/tillandsias-plan"'))
    local g_rc, g_o = shim(COPY, STRIP)
    fs.write(co.rel .. "/scripts/lua/check-bash-dialect.lua", copy_src)
    T:arm("STRIPPED-SELF-CONTROL: with the runner's self-path hidden or bogus, the stripped copy is could-not-run:bash-dialect:no-plan-binary",
        plant_self(copy_src, "nil") ~= copy_src and h_rc == 3 and h_o == NO_BIN and g_rc == 3 and g_o == NO_BIN,
        "hidden rc=" .. h_rc .. " [" .. h_o .. "]; bogus rc=" .. g_rc .. " [" .. g_o .. "]")
    -- STRIPPED-CONTROL (2877-k55a, kept): the shared lookup's tail. A scratch
    -- checkout with lib/lua (common.fixture loads) and this binary at
    -- target/release, the self-path hidden: found (same verdict); binary
    -- removed: no-plan-binary.
    local cb = T:scratch()
    fs.mkdir(cb.rel .. "/scripts/lua")
    T:run{ "git", "init", "-q", cb.abs }
    T:run{ "cp", "-R", ROOT .. "/lib", cb.abs .. "/lib" }
    T:run{ "mkdir", "-p", cb.abs .. "/target/release" }
    T:run{ "cp", PLAN, cb.abs .. "/target/release/tillandsias-plan" }
    local CB = cb.abs .. "/scripts/lua/check-bash-dialect.lua"
    local function shim_in(over)
        local e = { HOME = env.get("HOME"), PATH = env.get("PATH"), TILLANDSIAS_DIALECT_SCAN_DIR = corpus.abs, TILLANDSIAS_REPO_ROOT = cb.abs }
        for k, v in pairs(over) do e[k] = v end
        local r = proc.run{ argv = { PLAN, "script", "run", CB }, cwd = cb.abs, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 120000 }
        return (r.status == "exited" and r.code or -1), text.trim(r.stdout or "")
    end
    fs.write(cb.rel .. "/scripts/lua/check-bash-dialect.lua", plant_self(fs.read("scripts/lua/check-bash-dialect.lua"), "nil"))
    local i_rc, i_o = shim_in(STRIP)
    T:run{ "rm", "-f", cb.abs .. "/target/release/tillandsias-plan" }
    local b2_rc, b2_o = shim_in(STRIP)
    T:arm("STRIPPED-CONTROL: with the self-path hidden, common.fixture's lookup finds the binary in the checkout's target/ (same verdict); with it removed, could-not-run:bash-dialect:no-plan-binary",
        i_rc == 1 and i_o == WANT and b2_rc == 3 and b2_o == NO_BIN,
        "intact rc=" .. i_rc .. " [" .. i_o .. "]; removed rc=" .. b2_rc .. " [" .. b2_o .. "]")
    local fake = T:scratch()
    fs.write(fake.rel .. "/stale-plan", "#!/bin/sh\nif [ \"$1\" = check-bash-dialect ]; then echo \"error: unknown subcommand 'check-bash-dialect'\" >&2; exit 2; fi\nexec \"" .. PLAN .. "\" \"$@\"\n")
    T:run{ "chmod", "+x", fake.abs .. "/stale-plan" }
    local FAKE = { TILLANDSIAS_SCRIPT_RUNNER_BIN = fake.abs .. "/stale-plan" }
    local b_rc, b_o, b_e = shim(SHIM, FAKE)
    local c_rc, c_o = shim(COPY, FAKE)
    T:arm("STALE-BINARY: a binary without the subcommand makes the shim run the frozen Lua (same verdict); with no frozen file it is could-not-run:bash-dialect:stale-binary",
        b_rc == 1 and b_o == WANT and c_rc == 3 and c_o == "could-not-run:bash-dialect:stale-binary",
        "fallback rc=" .. b_rc .. " [" .. b_o .. "] err=[" .. b_e:sub(1, 200) .. "]; control rc=" .. c_rc .. " [" .. c_o .. "]")
end

-- The host's own sed. A red spelling that BSD sed accepts means the rule is wrong.
local r = T:run{ SH, "-s", stdin = [==[
f() { printf 'a\nreturn 0\nb\n' | "$SED" -n "$1" >/dev/null 2>&1; }
SED=se; SED="${SED}d"
if "$SED" --version >/dev/null 2>&1; then echo gnu; else echo bsd; fi
for p in '/a/{p}' '/a/{n;s#return 0#return 1#}' '/a/{s/a/X/}' '1{/a/{p;}}'; do f "$p" && echo "red-accepted $p"; done
for p in '/a/{p;}' '/a/{n;s#return 0#return 1#;}' '/a/{s/a/X/;}' '1{/a/{p;};}'; do f "$p" || echo "green-refused $p"; done
echo done
]==] }
local o = "\n" .. (r.stdout or "")
T:arm("host sed refuses every refused spelling, if it is BSD", text.contains(o, "\ngnu\n") or not text.contains(o, "\nred-accepted "), o)
T:arm("host sed takes every passed spelling", text.contains(o, "\ndone\n") and not text.contains(o, "\ngreen-refused "), o)
T:finish()
