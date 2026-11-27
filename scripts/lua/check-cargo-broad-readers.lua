-- @env PATH HOME
-- @trace order:2438-kfgv, order:2437-v9vv
--
-- check-cargo-broad-readers.lua — every cargo test that can read the WHOLE checkout (all of
-- scripts/, the corpus roots) is named by BROAD_READERS in build.sh, so the workspace pass's
-- input list (_CARGO_WORKSPACE_TEST_INPUTS) never stands for a test it cannot see.
--
-- WHY (2438-kfgv). The workspace cargo pass skips on a land whose changes none of its inputs
-- name. Its list names scripts/ file by file; a test that walks the real checkout reads scripts/
-- that no list names, so it must run as BROAD_READERS on every scripts/ change. A static input
-- scan sees such a test only through a literal; a NEW one calling chunk_corpus(<real root>) or
-- walking CARGO_MANIFEST_DIR/../.. would be invisible to it. This check is the other half.
--
-- RULE. Over crates/**/*.rs, a function is BROAD when its body calls chunk_corpus( or walks a
-- directory (read_dir( WalkDir walkdir:: walk_files( fs.walk), or calls a BROAD function by name,
-- to a fixpoint. A #[test] fn whose body names the real root (CARGO_MANIFEST_DIR, manifest_dir(),
-- repo_root() or a "../.." join) and is BROAD must be named in BROAD_READERS (test(=<path>::<fn>)
-- by its fn name, or its whole test binary(<name>)); otherwise it is refused by name.
-- Every uncertainty WIDENS: a false positive asks for a BROAD_READERS line, never a missed test.
--
-- Usage: tillandsias-plan script run scripts/lua/check-cargo-broad-readers.lua [-- --build-sh F --root DIR]
-- Verdict: ok:cargo-broad-readers:<n> named | violation:cargo-broad-readers:<n>

local NAME = "cargo-broad-readers"
local buildsh, root = "build.sh", nil
do
    local i = 1
    while arg and arg[i] do
        if arg[i] == "--build-sh" then buildsh = arg[i + 1]; i = i + 2
        elseif arg[i] == "--root" then root = arg[i + 1]; i = i + 2
        else i = i + 1 end
    end
end
local src = fs.read(buildsh) or ""
local decl = src:match("\n_CARGO_BROAD_READERS='([^']*)'")
if not decl then verdict.emit("violation:" .. NAME .. ":no-declaration (build.sh carries no _CARGO_BROAD_READERS)", 1) end
local named_fn, named_bin = {}, {}
for t in decl:gmatch("test%(=([%w_:]+)%)") do named_fn[t:match("([%w_]+)$")] = true end
for b in decl:gmatch("binary%(([%w_]+)%)") do named_bin[b] = true end

-- fn name -> the names it calls; BROAD fn names; test fns with their file and body.
-- The hole is only a walk that can cover scripts/ (the workspace list names every other top
-- directory whole, so a walk under images/ or plan/ is already an input). BROAD, then: calls
-- chunk_corpus (its corpus includes scripts/), or walks AND either names a scripts path or walks
-- a root variable directly (read_dir(&root), walk_files(&repo, ...), fs.walk(".")).
local WALK = { "read_dir%(", "WalkDir", "walkdir::", "walk_files%(", "fs%.walk" }
local function prim(b)
    if b:find("chunk_corpus(", 1, true) then return true end
    local walks = false
    for _, p in ipairs(WALK) do if b:find(p) then walks = true; break end end
    if not walks then return false end
    return b:find('"scripts', 1, true) ~= nil
        or b:find("read_dir%(%s*&?%s*[%w_]*root[%w_]*%s*[%)%.]") ~= nil
        or b:find("read_dir%(%s*&?%s*repo[%w_]*%s*[%)%.]") ~= nil
        or b:find("walk_files%(%s*&?%s*[%w_]*root[%w_]*%s*,") ~= nil
        or b:find("WalkDir::new%(%s*&?%s*[%w_]*root[%w_]*%s*%)") ~= nil
end
local calls_of, broad, tests = {}, {}, {}
local base = root and (root .. "/crates") or "crates"
local okw, files = pcall(fs.walk, base, { suffix = ".rs" })
if not okw or not files then verdict.could_not_run(NAME, "cannot walk " .. base) end
for _, f in ipairs(files) do
    if not f:find("/target/", 1, true) then
        local body = fs.read(f) or ""
        local pos = 1
        while true do
            local s, e, name = body:find("\n[%s%w_]*fn ([%w_]+)%s*[<(]", pos)
            if not s then break end
            local open = body:find("{", e, true)
            local semi = body:find(";", e, true)
            if not open or (semi and semi < open) then pos = e; goto continue end
            local fbody = body:match("%b{}", open) or ""
            local before = body:sub(math.max(1, s - 200), s)
            -- the names this body calls, once (the fixpoint works on these sets, not the text)
            local calls = calls_of[name] or {}
            for c in fbody:gmatch("([%w_]+)%s*%(") do calls[c] = true end
            calls_of[name] = calls
            if prim(fbody) then broad[name] = true end
            if before:find("#%[test%][%s\n]*[^\n]*$") or before:find("#%[test%]%s*\n[^\n]*$") or before:match("#%[test%]%s*$") then
                tests[#tests + 1] = { name = name, file = f, body = fbody }
            end
            pos = e
            ::continue::
        end
    end
end
local changed = true
while changed do
    changed = false
    for n, calls in pairs(calls_of) do
        if not broad[n] then
            for c in pairs(calls) do
                if broad[c] then broad[n] = true; changed = true; break end
            end
        end
    end
end
local function real_root(b)
    return b:find("CARGO_MANIFEST_DIR", 1, true) or b:find("manifest_dir()", 1, true) or b:find("repo_root()", 1, true) or b:find('"../.."', 1, true)
end
local function reaches(b)
    if prim(b) then return true end
    for c in b:gmatch("([%w_]+)%s*%(") do if broad[c] then return true end end
    return false
end
local bad, ok = {}, 0
for _, t in ipairs(tests) do
    if real_root(t.body) and reaches(t.body) then
        local bin = t.file:match("/tests/([%w_]+)%.rs$")
        if named_fn[t.name] or (bin and named_bin[bin]) then ok = ok + 1
        else bad[#bad + 1] = t.file .. " :: " .. t.name end
    end
end
table.sort(bad)
for _, b in ipairs(bad) do out.line("REFUSED: " .. b) end
if #bad > 0 then
    out.line("  why: this test can read the whole checkout (it names the real root and reaches a directory walk or chunk_corpus), but BROAD_READERS does not name it, so a scripts-only land would skip it (2438-kfgv)")
    out.line("  remedy: add test(=<module path>::<fn>) to _CARGO_BROAD_READERS in build.sh, or narrow the test to the paths it means")
    verdict.emit("violation:" .. NAME .. ":" .. #bad, 1)
end
verdict.ok(NAME, ok .. " named")
