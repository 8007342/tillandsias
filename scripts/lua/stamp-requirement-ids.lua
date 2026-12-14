#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:spec-traceability, spec:methodology-accountability, order:976-suab, order:2625-cec7
-- @env TILLANDSIAS_SPEC_ROOT TILLANDSIAS_SPEC_GLOB PATH
--
-- stamp-requirement-ids.lua — stamp every spec requirement with a STABLE RANDOM
-- identifier, exactly once, and never again (order 976-suab). Port of
-- scripts/stamp-requirement-ids.sh (shell-to-lua debt, 2625-cec7).
--
-- WHY RANDOM AND NOT DERIVED: an id computed from the path or heading is a hash
-- of things that change; moving a spec or rewording a heading would mint a new
-- identity for the same obligation. Random once, then carried in the file.
-- WHY A COMMENT LINE AFTER THE HEADING: a refinement (most often a reworded
-- heading) keeps its id, so the id must not live in the text being reworded.
--
-- IDEMPOTENCE IS THE WHOLE CONTRACT: only what is MISSING is stamped, and an
-- existing id is never reassigned. scripts/lua/test-requirement-ids.lua asserts
-- it: a second run is a no-op and the corpus is byte-identical.
-- TOMBSTONED SPECS ARE STAMPED TOO, so retiring a requirement never shrinks the
-- denominator a cross-release comparison counts.
--
-- THE CORPUS is chosen exactly as scripts/lua/check-requirement-ids.lua chooses
-- it (TILLANDSIAS_SPEC_ROOT, TILLANDSIAS_SPEC_GLOB with one `*`, fs.walk), so the
-- stamper and the validator can never disagree about which files exist.
-- Both heading dialects are requirements (1396-35we): `### Requirement:` and
-- `### Requirement <n>:`.
--
-- Verdict (one line on stdout):
--   ok:requirement-ids-stamped:<new> new, <existing> already had one, <n> file(s) rewritten
--   could-not-run:requirement-ids-stamp:<why>                                   exit 3

local ID_LEN = 8

local root_env = env.get("TILLANDSIAS_SPEC_ROOT")
local SPEC_ROOT = (root_env and root_env ~= "") and root_env or nil
local function rooted(rel) return SPEC_ROOT and (SPEC_ROOT .. "/" .. rel) or rel end
local glob_env = env.get("TILLANDSIAS_SPEC_GLOB")
local GLOB = (glob_env and glob_env ~= "") and glob_env or "openspec/specs/*/spec.md"
local star_at = GLOB:find("*", 1, true)
if not star_at or GLOB:find("*", star_at + 1, true) then
    verdict.emit("could-not-run:requirement-ids-stamp:unsupported-glob:" .. GLOB, 3)
end
local glob_prefix = GLOB:sub(1, star_at - 1):gsub("/$", "")
local glob_suffix = GLOB:sub(star_at + 1)
local ok_walk, walked = pcall(fs.walk, rooted(glob_prefix), { suffix = glob_suffix })
local specs = ok_walk and walked or {}
table.sort(specs)

local function is_heading(line)
    return line:find("^### Requirement:") ~= nil or line:find("^### Requirement %d+:") ~= nil
end
local function is_stamp(line) return line:find("^<!%-%- req%-id: .* %-%->$") ~= nil end

-- Every id already in the corpus, so a fresh one cannot collide with a stamped one.
local bodies, taken = {}, {}
for _, f in ipairs(specs) do
    local body = fs.read(f)
    bodies[f] = body
    for id in body:gmatch("<!%-%- req%-id: (%x+) %-%->") do taken[id] = true end
end

-- Randomness from /dev/urandom, read once per need in a 64-byte batch.
local pool = ""
local function mint()
    while true do
        if #pool < ID_LEN then
            local r = proc.run{ argv = { "od", "-An", "-tx1", "-N", "64", "/dev/urandom" }, timeout_ms = 10000 }
            local hex = (r.stdout or ""):gsub("%s", "")
            if r.code ~= 0 or #hex < ID_LEN then
                verdict.emit("could-not-run:requirement-ids-stamp:no-randomness:od-rc-" .. tostring(r.code), 3)
            end
            pool = pool .. hex
        end
        local c = pool:sub(1, ID_LEN)
        pool = pool:sub(ID_LEN + 1)
        if not taken[c] then taken[c] = true; return c end
    end
end

local new_count, existing_count, files_touched = 0, 0, 0
for _, f in ipairs(specs) do
    local body = bodies[f]
    local has_req = false
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
        if is_heading(line) then has_req = true; break end
    end
    if has_req then
        -- Lines as the .sh's `read` loop saw them: a final line without a
        -- newline is still a line, and every line is written back with one.
        local lines = {}
        for line in body:gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
        local tail = body:match("([^\n]+)$")
        if tail then lines[#lines + 1] = tail end
        local outl, changed, prev_heading = {}, false, false
        for _, line in ipairs(lines) do
            if prev_heading then
                prev_heading = false
                if is_stamp(line) then
                    -- NEVER REASSIGN: this branch is what makes a re-run a no-op.
                    existing_count = existing_count + 1
                    outl[#outl + 1] = line
                    goto continue
                end
                outl[#outl + 1] = "<!-- req-id: " .. mint() .. " -->"
                new_count = new_count + 1
                changed = true
            end
            if is_heading(line) then prev_heading = true end
            outl[#outl + 1] = line
            ::continue::
        end
        -- A heading on the final line still needs its stamp.
        if prev_heading then
            outl[#outl + 1] = "<!-- req-id: " .. mint() .. " -->"
            new_count = new_count + 1
            changed = true
        end
        if changed then
            fs.write(f, table.concat(outl, "\n") .. "\n")
            files_touched = files_touched + 1
        end
    end
end

verdict.ok("requirement-ids-stamped", new_count .. " new, " .. existing_count .. " already had one, "
    .. files_touched .. " file(s) rewritten")
