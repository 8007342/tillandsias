-- @trace order:2736-8vbc, spec:ci-release
--
-- check-litmus-bound-or-tombstoned.lua — every litmus file is either BOUND (its
-- `name: litmus:<x>` appears in some spec's litmus_tests in
-- openspec/litmus-bindings.yaml) or TOMBSTONED (a `# @tombstone <reason>`
-- header line AND `status: retired`). Anything else is unrunnable:
-- scripts/run-litmus-test.sh --test refuses an unbound litmus rc 3, so its
-- steps never run anywhere and nobody is told (2736-8vbc: four build litmus
-- re-pointed by #2194 sat like that).
--
-- Arguments: [litmus dir or one file] [bindings file]
-- Verdict: ok:litmus-bound-or-tombstoned:<n> files <b> bound <t> tombstoned
--        | violation:litmus-bound-or-tombstoned:<k> (one line per file)
--        | refused:litmus-bound-or-tombstoned:<why>

local NAME = "litmus-bound-or-tombstoned"
local TARGET = arg[1] or "openspec/litmus-tests"
local BINDINGS = arg[2] or "openspec/litmus-bindings.yaml"
-- population floor for the real corpus (707 files on 2026-12-09): a sweep that
-- read far fewer judged a fraction of the corpus, not the corpus
local MIN_FILES = 650
-- CARRIED: the files that failed when this check was written (2026-12-09).
-- Each needs a per-file decision (bind under its spec, or tombstone naming where
-- its property lives), filed as follow-up row 2737-n8n7. The list
-- only SHRINKS: an entry whose file now passes, or no longer exists, is itself
-- a violation, so a fix must delete its line here.
local CARRIED = {
    ["litmus-build-trace-index-dispatch-coverage.yaml"] = true,
    ["litmus-ca-ephemeral.yaml"] = true,
    ["litmus-clickable-trace-index-generation.yaml"] = true,
    ["litmus-clickable-trace-index-observatorium-skeleton.yaml"] = true,
    ["litmus-control-dispatch-shape.yaml"] = true,
    ["litmus-cross-platform-terminal-attach.yaml"] = true,
    ["litmus-macos-tray-menu-renders.yaml"] = true,
    ["litmus-mount-cleanup.yaml"] = true,
    ["litmus-nix-cache-size-signal.yaml"] = true,
    ["litmus-no-dangling-removed-component-refs.yaml"] = true,
    ["litmus-publish-local-e2e.yaml"] = true,
    ["litmus-status-check-stack-verification.yaml"] = true,
    ["litmus-token-file-cleanup.yaml"] = true,
    ["litmus-tray-host-control-socket-unix-shape.yaml"] = true,
    ["litmus-vault-auto-unseal-no-prompt.yaml"] = true,
    ["litmus-vm-provisioning-idempotent.yaml"] = true,
    ["litmus-vm-shutdown-drains-forges.yaml"] = true,
    ["litmus-windows-tray-menu-renders.yaml"] = true,
}


if not fs.exists(TARGET) then
    verdict.emit("refused:" .. NAME .. ":no-target:" .. TARGET, 1, "  why: nothing to sweep")
end
local btext = fs.exists(BINDINGS) and fs.read(BINDINGS) or nil
if not btext then
    verdict.emit("refused:" .. NAME .. ":no-bindings:" .. BINDINGS, 1, "  why: without the registry nothing can be judged bound")
end

local bound = {}
local nbind = 0
for l in (btext:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
    local n = l:match("^%s*%-%s*(litmus:[%w%._%-]+)%s*$")
    if n then bound[n] = true; nbind = nbind + 1 end
end
if nbind == 0 then
    verdict.emit("refused:" .. NAME .. ":no-bindings-read:" .. BINDINGS, 1,
        "  why: the registry parsed to zero litmus names; a format change would make every file look unbound")
end

local is_dir = not TARGET:match("%.ya?ml$")
local files = {}
if is_dir then
    for _, f in ipairs(fs.walk(TARGET, { suffix = ".yaml" })) do
        if f:match("/litmus%-[^/]*%.yaml$") then files[#files + 1] = f end
    end
else
    files = { TARGET }
end
table.sort(files)

local hits, nb, nt = {}, 0, 0
for _, f in ipairs(files) do
    local body = fs.read(f):gsub("\r", "")
    local name = body:match("\nname:%s*[\"']?(litmus:[%w%._%-]+)") or body:match("^name:%s*[\"']?(litmus:[%w%._%-]+)")
    local tomb = body:match("^#%s*@tombstone%s+%S") or body:match("\n#%s*@tombstone%s+%S")
    local retired = body:match("\nstatus:%s*retired%s*\n") ~= nil
    if name and bound[name] then
        nb = nb + 1
        if tomb and retired then hits[#hits + 1] = f .. ": " .. name .. " is tombstoned AND bound; unbind it or lift the tombstone" end
    elseif tomb and retired then
        nt = nt + 1
    elseif not name then
        hits[#hits + 1] = f .. ": no `name: litmus:<x>` line, so no binding can name it"
    elseif tomb then
        hits[#hits + 1] = f .. ": " .. name .. " has @tombstone but not `status: retired`"
    else
        hits[#hits + 1] = f .. ": " .. name .. " is bound under no spec in " .. BINDINGS .. " and carries no @tombstone"
    end
end


-- the ratchet: a carried file's failure is not reported; a carried entry that
-- no longer fails (fixed, renamed, deleted) is (whole-corpus runs only)
local carried_n = 0
do
    local failing, kept = {}, {}
    for _, h in ipairs(hits) do failing[(h:match("([^/]+%.yaml):"))] = true end
    for _, h in ipairs(hits) do
        local base = h:match("([^/]+%.yaml):")
        if CARRIED[base] then carried_n = carried_n + 1 else kept[#kept + 1] = h end
    end
    if is_dir then
        local stale = {}
        for base in pairs(CARRIED) do
            if not failing[base] then stale[#stale + 1] = base end
        end
        table.sort(stale)
        for _, base in ipairs(stale) do
            kept[#kept + 1] = base .. ": carried in CARRIED but no longer fails; delete its line from " .. "scripts/lua/check-litmus-bound-or-tombstoned.lua"
        end
    end
    hits = kept
end
if #hits == 0 then
    if is_dir and #files < MIN_FILES then
        verdict.emit("refused:" .. NAME .. ":population:" .. #files .. " files", 1,
            "  why: fewer than " .. MIN_FILES .. " litmus files read; the sweep judged a fraction of the corpus")
    end
    verdict.emit("ok:" .. NAME .. ":" .. #files .. " files " .. nb .. " bound " .. nt .. " tombstoned " .. carried_n .. " carried", 0)
end
for _, h in ipairs(hits) do log.raw("  " .. h) end
verdict.emit("violation:" .. NAME .. ":" .. #hits, 1,
    "  why: an unbound, untombstoned litmus is refused by run-litmus-test.sh --test, so its steps run nowhere (2736-8vbc)\n"
    .. "  remedy: add `- litmus:<name>` under its spec's litmus_tests in " .. BINDINGS
    .. ", or retire it: a `# @tombstone <reason>` header naming where its live property moved, plus `phase: retired` and `status: retired`")
