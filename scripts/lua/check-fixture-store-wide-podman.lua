#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2745-5pec, order:2738-8yf8
--
-- check-fixture-store-wide-podman.lua — refuse a test or gate step that empties
-- the whole podman store of the host it runs on.
--
-- A gate runs beside an operator's tray and forges. One `podman rmi -a` in a
-- fixture deletes their images too. On 2026-12-09 macuahuitl lost its images to
-- such a call; that one was in product code (2738-8yf8), and a sweep found none
-- in the tests. This keeps it that way.
--
-- REFUSED: rmi -a/--all, image rm -a/--all, image prune -a/--all, system prune,
-- system reset. Naming an image (rmi -f TAG) is fine: a test removes what it made.
--
-- ADMITTED:
--   * a file that sets CONTAINERS_STORAGE_CONF (its podman uses a scratch store,
--     as inference-engine-parity-smoke.sh and cold-start-acceptance.lua do)
--   * a call with its own --root or --runroot
--   * a line that only carries the text (a stub, a policy question), with
--     `store-wide-podman: <reason>` on it or in the two lines above
--
-- It reads text, so it does not see a call whose words are built at run time.
--
-- READ: test fixtures, smoke and acceptance scripts, gate steps and the scripts
-- they run, and the commands in the litmus files. All of them, not only added lines.
--
-- Grammar (one line on stdout; each refused site on stderr):
--   ok:fixture-store-wide-podman:<n> checked          exit 0
--   violation:fixture-store-wide-podman:<n>           exit 1
--   could-not-run:fixture-store-wide-podman           exit 3
--
-- Pinned by scripts/lua/test-fixture-store-wide-podman.lua.

local NAME = "fixture-store-wide-podman"
local function git(...)
    local r = proc.run({ argv = { "git", ... }, timeout_ms = 60000 })
    if r.status ~= "exited" or r.code ~= 0 then verdict.could_not_run(NAME, "git " .. table.concat({ ... }, " ") .. " did not answer") end
    return r.stdout or ""
end
local ROOT = text.trim(git("rev-parse", "--show-toplevel"))

local seen, files = {}, {}
local function add(f)
    if f ~= "" and not seen[f] and fs.exists(ROOT .. "/" .. f) then seen[f] = true; files[#files + 1] = f end
end
for _, f in ipairs(text.lines(git("-C", ROOT, "ls-files", "--cached", "--others", "--exclude-standard", "--",
    "scripts/lua/test-*.lua", "scripts/lua/*-acceptance.lua", "scripts/test-*.sh", "scripts/*smoke*.sh",
    "scripts/gate-steps.d/*.step", "openspec/litmus-tests/litmus-*.yaml"))) do
    add(f)
    if f:match("%.step$") then
        for run in (fs.read(ROOT .. "/" .. f) or ""):gmatch('\nSTEP_[LS][UC][AR]I?P?T?="([^"]+)"') do add(run) end
    end
end
table.sort(files)
if #files == 0 then verdict.could_not_run(NAME, "no fixture, gate step or litmus file was found") end

-- A shell line and a Lua argv read the same once quotes and brackets are blank:
-- { "podman", "rmi", "-a" } and `podman rmi -a` both give podman rmi -a.
local function words(line)
    local out = {}
    for w in line:gsub("\\+n", " ; "):gsub("[\"'`(){}%[%],$\\=]", " "):gsub("[;|&<>]+", " ; "):gmatch("%S+") do out[#out + 1] = w end
    return out
end
local function is_podman(w)
    w = (w or ""):match("([^/]+)$") or ""
    return w:lower() == "podman" or w == "pod"
end
-- The flag that means "all", after word i and inside the same command.
local function all_flag(w, i)
    for j = i + 1, #w do
        if w[j] == ";" then return nil end
        if w[j] == "--all" or w[j]:match("^%-%a*a%a*$") then return w[j] end
    end
end
-- The store-wide call whose verb is word i, and where it starts, or nil. `rmi` is podman's alone, so
-- it counts behind a helper (podman({ "rmi", ... })) or on a line of its own;
-- `image` and `system` are plain words and need a podman before them.
local function call_at(w, i)
    local verb, sub, what = w[i], w[i + 1], nil
    if verb == "rmi" and all_flag(w, i) then what = "podman rmi " .. all_flag(w, i)
    elseif verb == "image" and (sub == "prune" or sub == "rm") and all_flag(w, i + 1) then
        what = "podman image " .. sub .. " " .. all_flag(w, i + 1)
    elseif verb == "system" and (sub == "prune" or sub == "reset") then what = "podman system " .. sub end
    if not what then return nil end
    -- Back over podman's own options and their values (at most one word each).
    local j, own_store = i - 1, false
    while j >= 1 and w[j] ~= ";" and not is_podman(w[j]) do
        if w[j] == "--root" or w[j] == "--runroot" then own_store = true end
        if w[j]:sub(1, 1) ~= "-" and (w[j - 1] or ""):sub(1, 1) ~= "-" then break end
        j = j - 1
    end
    if own_store or (verb ~= "rmi" and not is_podman(w[j])) then return nil end
    return what, is_podman(w[j]) and j or i
end
-- A litmus file is mostly prose: keep its `command:` values, blank the rest.
local function commands_only(lines)
    local out, block = {}, nil
    for n, l in ipairs(lines) do
        local indent = #l:match("^ *")
        if block and l:match("%S") and indent <= block then block = nil end
        local lead, value = l:match("^( *%-? *)command:%s*(.*)$")
        if lead then block = value:match("^[|>]") and #lead or nil end
        out[n] = (lead or block) and l or ""
    end
    return out
end

local violations = 0
for _, f in ipairs(files) do
    local body = fs.read(ROOT .. "/" .. f) or ""
    if body:find("rmi", 1, true) or body:find("prune", 1, true) or body:find("reset", 1, true) then
        local comment = f:match("%.lua$") and "^%s*%-%-" or "^%s*#"
        local lines, scratch = text.lines(body), false
        local written, judged = lines, 0
        if f:match("%.yaml$") then lines = commands_only(lines) end
        for _, l in ipairs(lines) do
            if not l:match(comment) and l:find("CONTAINERS_STORAGE_CONF%s*=") then scratch = true; break end
        end
        for n, l in ipairs(scratch and {} or lines) do
            if not l:match(comment) then
                local w = words(l)
                local own = #w
                -- An argv or command may continue on the next line.
                if l:match("[,\\]%s*$") then for _, x in ipairs(words(lines[n + 1] or "")) do w[#w + 1] = x end end
                local call
                for i = 1, #w do
                    local what, from = call_at(w, i)
                    -- A verb the line above already judged is not judged again.
                    if what and from <= own and not (from == i and judged == n) then
                        call = call or what
                        if i > own then judged = n + 1 end
                    end
                end
                local reasoned = false
                for i = math.max(1, n - 2), n do
                    if (written[i] or ""):match("store%-wide%-podman: *%S") then reasoned = true end
                end
                if call and not reasoned then
                    violations = violations + 1
                    log.raw("REFUSED: " .. f .. ":" .. n .. " runs or names `" .. call .. "`")
                    log.raw("    " .. text.trim(l):sub(1, 160))
                end
            end
        end
    end
end
if violations > 0 then
    log.raw("  why: it acts on the whole podman store, so it deletes the images of a tray or forge on the same host (2745-5pec)")
    log.raw("  remedy: remove only images the test made, by name; or set CONTAINERS_STORAGE_CONF to a scratch store;")
    log.raw("  or, if the line only carries the text, say so with `store-wide-podman: <reason>` on it or just above")
    verdict.emit("violation:" .. NAME .. ":" .. violations, 1)
end
verdict.ok(NAME, #files .. " checked")
