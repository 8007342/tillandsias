-- @env PATH HOME TILLANDSIAS_SET_FIELD_MUTANT
-- @trace order:1285-vz27, spec:spec-traceability
--
-- test-set-field-refuses-unknown-flags.lua — set-field refuses an unknown flag BY NAME before any
-- write, a valueless flag no longer eats the next flag's name, --value-file carries prose verbatim,
-- and a value byte-identical to another flag's argument is refused. Ported from the .sh of the same
-- name (the defect history lives on 1285-vz27); same arms, same verdict line.
--
-- EVERY ARM WRITES TO A COPY. The ledger is copied into a scratch dir and passed with --index: a
-- test for a tool whose defect is an unwanted write must not be able to produce one.
--
-- ARM 5 (MUTANT) is opt-in, TILLANDSIAS_SET_FIELD_MUTANT=1: it restores the permissive parse in
-- crates/tillandsias-plan/src/main.rs, rebuilds, proves the write lands, then restores and rebuilds.
--
-- Usage: tillandsias-plan script run scripts/lua/test-set-field-refuses-unknown-flags.lua
-- Verdict: ok:set-field-unknown-flags:<p>/<n>[ (<k> skipped)] | blocked:set-field-unknown-flags:<f>-failed-of-<n>
--          | skip:set-field-unknown-flags:<reason>

local fixture = require "common.fixture"
local T = fixture.new("set-field-unknown-flags")
local ROOT = fixture.repo_root()
local skipped = 0
local function skiparm(name) out.line("skip: " .. name); skipped = skipped + 1 end

-- The BUILT binary via the shared probe (721-nyev), never whatever is on PATH.
local BIN = fixture.plan_binary()
if BIN == "" then T:skip("no-built-binary (cargo build -p tillandsias-plan)") end

-- A throwaway ledger; fragments too, so an overlay-only packet still resolves.
local D = T:scratch("ledger")
local LED, LED_REL = D.abs .. "/plan", D.rel .. "/plan"
fs.mkdir(LED_REL)
if T:run{ "cp", ROOT .. "/plan/index.yaml", LED .. "/" }.code ~= 0 then T:skip("no-ledger-to-copy") end
T:run{ "cp", "-r", ROOT .. "/plan/index.d", LED .. "/" }
local IDX = LED .. "/index.yaml"
local function frags()
    local ok, l = pcall(fs.list, LED_REL .. "/index.d")
    return ok and #l or 0
end

-- A row to write against, picked from the ledger itself so the fixture does not rot.
local REF
for line in (T:run{ BIN, "--index", IDX, "ready", cwd = ROOT }.stdout or ""):gmatch("[^\n]+") do
    REF = line:match("^(%d%d%d%d?%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9])")
    if REF then break end
end
if not REF then T:skip("no-resolvable-row-in-the-copy") end
local TS = os.date("!%Y-%m-%dT%H:%M:%SZ")

local function setf(...)
    local argv = { BIN, "--index", IDX, "set-field", REF, "notes", ... }
    argv.cwd = ROOT
    local r = T:run(argv)
    return (r.stdout or "") .. (r.stderr or "")
end
local function head1(s) return (s:match("^[^\n]*") or "") end
local function tail1(s) return (s:gsub("\n+$", ""):match("([^\n]*)$") or "") end
local function has(s, needle) return s:find(needle, 1, true) ~= nil end

-- ARM 1: an unknown flag is refused, by name, before any write.
local b = frags()
local o = setf("arm1", "--append", "--host", "yoga", "--ts", TS, "--dry-run")
local a = frags()
if a ~= b then
    T:arm("ARM 1: an unknown flag still WROTE (" .. b .. " -> " .. a .. " fragments) — the ledger-corrupting path is open", false, o)
else
    T:arm("ARM 1: --dry-run is refused BY NAME and nothing is written (pre-fix: absorbed in silence, write landed)",
        has(o, "unknown flag '--dry-run'"), head1(o))
end
-- The refusal also says what IS accepted.
T:arm("ARM 1b: the refusal lists the accepted flags, value-taking and valueless separately",
    has(o, "--value-file") and has(o, "--append"), "the refusal names the bad flag but not the accepted set")

-- ARM 2: --append followed by --ts writes the positional value, not the timestamp.
b = frags()
o = setf("arm2 real value", "--append", "--ts", TS, "--host", "yoga")
a = frags()
if a <= b then
    T:arm("ARM 2: an ordinary --append write did not land (" .. b .. " -> " .. a .. ")", false, head1(o))
else
    T:arm("ARM 2: --append followed by --ts writes the POSITIONAL value, not the timestamp", has(o, "arm2 real value"), tail1(o))
end

-- ARM 3: prose from a file, metacharacters and all, with no shell in the path.
fs.write(D.rel .. "/value.txt", 'prose with $HOME and `backticks` and "quotes" & a pipe |\n')
b = frags()
o = setf("--value-file", D.abs .. "/value.txt", "--append", "--ts", TS, "--host", "yoga")
a = frags()
if a <= b then
    T:arm("ARM 3: --value-file did not write (" .. b .. " -> " .. a .. ")", false, head1(o))
else
    T:arm("ARM 3: --value-file carries prose verbatim, metacharacters and all, with no shell in the path",
        has(o, "prose with $HOME and `backticks`"), tail1(o))
end
-- A positional value AND --value-file is ambiguous and must refuse.
b = frags()
o = setf("positional too", "--value-file", D.abs .. "/value.txt", "--host", "yoga")
T:arm("ARM 3b: a positional value AND --value-file together are refused, not silently resolved",
    frags() == b and has(o, "REFUSED"), head1(o))

-- ARM 4: a value byte-identical to another flag's argument — the misparse's fingerprint.
b = frags()
o = setf("yoga", "--host", "yoga", "--ts", TS)
T:arm("ARM 4: a value byte-identical to another flag's argument is refused — the misparse's fingerprint",
    frags() == b and has(o, "byte-identical"), head1(o))

-- ARM 5 (MUTANT), opt-in.
if env.get("TILLANDSIAS_SET_FIELD_MUTANT") ~= "1" then
    skiparm("ARM 5 (MUTANT): opt-in — set TILLANDSIAS_SET_FIELD_MUTANT=1 to rebuild with the permissive parse; the pre-fix measurement is recorded on 1285-vz27")
elseif fixture.which("cargo") == nil or fixture.which("cargo") == "" then
    skiparm("ARM 5 (MUTANT): cargo is not on PATH here, so the permissive parse cannot be rebuilt")
else
    local MAIN = "crates/tillandsias-plan/src/main.rs"
    local orig = fs.read(MAIN)
    local mutated, n = orig:gsub("if VALUE_FLAGS%.contains%(&a%) {\n%s*i %+= 2;\n%s*} else if BOOL_FLAGS%.contains%(&a%) {\n%s*i %+= 1;\n%s*} else {",
        "if true { i += 2; } else if false {", 1)
    if n ~= 1 then
        skiparm("ARM 5 (MUTANT): the patch did not apply — the parse has been restructured and this arm needs updating")
    else
        fs.write(MAIN, mutated)
        T:run{ "cargo", "build", "--release", "-p", "tillandsias-plan", cwd = ROOT, timeout_ms = 900000 }
        b = frags()
        setf("mutant", "--append", "--host", "yoga", "--ts", TS, "--dry-run")
        T:arm("ARM 5 (MUTANT): with the permissive parse restored, the unknown flag is absorbed and the write LANDS — the fixture observes the defect",
            frags() > b, "the permissive parse did not reproduce the write, so ARMs 1-4 are not exercising what they claim")
        fs.write(MAIN, orig)
        T:run{ "cargo", "build", "--release", "-p", "tillandsias-plan", cwd = ROOT, timeout_ms = 900000 }
    end
end

out.line("")
T:finish{
    ok = function(p)
        local n = p
        if skipped > 0 then return "ok:set-field-unknown-flags:" .. p .. "/" .. n .. " (" .. skipped .. " skipped)" end
        return "ok:set-field-unknown-flags:" .. p .. "/" .. n
    end,
    fail = function(f) return "blocked:set-field-unknown-flags:" .. f .. "-failed-of-" .. (T.passed + f) end,
}
