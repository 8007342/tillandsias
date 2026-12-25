#!/usr/bin/env -S tillandsias-plan script run
-- @env PODMAN_SYNC_SEARCH_ROOT PODMAN_SYNC_ESCAPE_HATCHES
-- @read-env PODMAN_SYNC_SEARCH_ROOT
-- @trace spec:podman-orchestration, order:1533-ew3n
-- Lua-authoritative source scan.  The root is intentionally repo-relative;
-- fixtures set TILLANDSIAS_REPO_ROOT to their throwaway tree.
local root = env.get("PODMAN_SYNC_SEARCH_ROOT") or "crates"
local raw_allowed = env.get("PODMAN_SYNC_ESCAPE_HATCHES")
-- The caller-owned spawns this crate allows, each a process whose lifetime is
-- its caller's by design, never a podman query that should be bounded:
--   1. main.rs build_image_with_logging: the streamed image build;
--   2. toolchain_exec.rs run_session (1637-5765): an interactive toolchain
--      session (`flutter run`), ended by its client's disconnect;
--   3. imagegen_models.rs run_streamed (1874-h9ns): a model fetch or an
--      image generation, whose progress is read from its own output stream
--      (events, not polling) and which ends when the process exits.
--   4. main.rs run_rejoin (1911-3dqo): `podman attach` to a running forge,
--      an interactive session that ends when its operator detaches or exits.
--   5. imagegen_warm.rs open_session (1971-3erz): one `podman exec -i <c> /bin/sh`
--      into the resident image engine, whose lifetime is that engine's: it is
--      killed when the engine is released (TTL, a studio job, other model files)
--      and ends with the container; each request on it is bounded by curl's
--      own --max-time. A fresh exec per call cost ~110 ms (measured on yoga).
--   6. job_queue.rs spawn_in_forge (2094-ay52): an admitted queue job, the
--      caller's declared argv run by `podman exec` in its own forge. A build
--      or test bundle runs for minutes to about half an hour by design; its
--      end is the process exit, which the queue waits for as an event (no
--      poll), and the memory ceiling, not a timeout, bounds it.
--   7. mesh_events.rs stream_lines (3009-tau8): the two long-lived Mesh
--      event sources, `podman events --filter container=tillandsias-warp` and
--      `podman exec tillandsias-warp ip -o monitor address`, read line by line
--      for as long as msg-serve runs. Events, not polling (coordinator ruling
--      2026-12-21); a stream ends with podman or its container and is
--      subscribed again.
-- An eighth needs the same justification here, in the same commit.
if raw_allowed == nil or raw_allowed == "" then raw_allowed = "7" end
if not text.is_match(raw_allowed, "^-?[0-9]+$") then
    verdict.emit("blocked:podman-sync-bounded:invalid-escape-hatches:" .. raw_allowed, 2)
end
local allowed = tonumber(raw_allowed)
local files
if root:sub(1, 1) == "/" then
    -- `fs.walk` deliberately refuses external starts.  Preserve the historical
    -- explicit-root seam with one typed, argv-only listing; Lua still owns every
    -- filter, verdict and source read (which is limited by @read-env above).
    -- `-H` follows only the supplied start path, matching legacy grep -r.
    -- Do not use `-L`: interior symlinks remain outside this scan's contract.
    local present = proc.run({ argv = { "test", "-e", root }, timeout_ms = 30000 })
    if not present.ok then
        verdict.emit("blocked:podman-sync-bounded:search-root-unreadable:" .. root, 2)
    end
    local listed = proc.run({ argv = { "find", "-H", root, "-type", "f", "-name", "*.rs" }, timeout_ms = 30000 })
    if not listed.ok then verdict.emit("blocked:podman-sync-bounded:search-root-unreadable:" .. root, 2) end
    files = {}
    for _, file in ipairs(text.lines(listed.stdout or "")) do files[#files + 1] = file end
    -- ORDER 2416-pscn: on Windows find is an msys tool and prints /tmp/... or /c/... paths, which
    -- this native reader cannot open. Where cygpath answers, map the listing to the C:/ spelling
    -- in one argv-only call; elsewhere (Linux) nothing changes.
    if #files > 0 then
        local probe = proc.run({ argv = { "cygpath", "-m", "/" }, timeout_ms = 10000 })
        if probe.ok and text.trim(probe.stdout or ""):match("^%a:/") then
            local argv = { "cygpath", "-m" }
            for _, f in ipairs(files) do argv[#argv + 1] = f end
            local mapped = proc.run({ argv = argv, timeout_ms = 30000 })
            if not mapped.ok then verdict.emit("blocked:podman-sync-bounded:search-root-unreadable:" .. root, 2) end
            files = text.lines(mapped.stdout or "")
        end
    end
else
    files = fs.walk(root, { suffix = ".rs" })
end
local function raw_lines(s)
    local out = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do out[#out + 1] = line end
    if s:sub(-1) == "\n" then out[#out] = nil end
    return out
end
-- ORDER 2416-pscn: READ EVERY LISTED FILE ONCE, UP FRONT. lines_matching used to wrap each read in
-- pcall and drop a failure, so a file it could not open counted as zero matches and the check could
-- say ok over files it never read (measured on doris: a real violation under an unreadable listing
-- read ok:podman-sync-bounded:0). A listed file that cannot be read now blocks, by name.
local sources, unreadable = {}, {}
for _, file in ipairs(files) do
    local ok, source = pcall(fs.read, file)
    if ok then sources[file] = source else unreadable[#unreadable + 1] = file end
end
if #unreadable > 0 then
    for _, f in ipairs(unreadable) do log.raw("unreadable: " .. f) end
    verdict.emit("blocked:podman-sync-bounded:unreadable:" .. #unreadable, 2,
        "  why: the listing named files this check could not read, so it cannot say they are clean (2416-pscn)\n"
        .. "  remedy: make them readable, or point PODMAN_SYNC_SEARCH_ROOT at a root this reader can open")
end
local scan = require "common.line_scan"   -- 2910-k2ny: skip a file no line of which can match
local function lines_matching(pattern, filter, include_tests)
    local matches = {}
    for _, file in ipairs(files) do
        if include_tests or not text.is_match(file, [[/tests?/]]) then
            local source = sources[file]
            if source and scan.may_match(source, pattern) then
                local normalized, raw = text.lines(source), raw_lines(source)
                for n, line in ipairs(normalized) do
                    if text.is_match(line, pattern) and (not filter or filter(file, line)) then
                        matches[#matches + 1] = file .. ":" .. n .. ":" .. raw[n]
                    end
                end
            end
        end
    end
    return matches
end
local direct = lines_matching([=[Command::new\((")?[^)]*podman]=], function(file, line)
    return not text.is_match(line, [=[^[[:space:]]*//]=]) and not line:find("source.contains", 1, true)
        and not line:find("fn podman_cmd_sync_std", 1, true) and not file:find("src/lib.rs", 1, true)
end)
if #direct > 0 then
    for _, line in ipairs(direct) do log.raw(line) end
    verdict.emit("violation:direct-command:" .. #direct, 1)
end
local hatches = lines_matching([=[spawn_caller_owned_lifetime\(\)]=], function(_, line)
    return not line:find("pub fn spawn_caller_owned_lifetime", 1, true)
end, true)
if #hatches > allowed then
    log.raw("expected at most " .. allowed .. " caller-owned spawn(s); found " .. #hatches .. ":")
    for _, line in ipairs(hatches) do log.raw(line) end
    verdict.emit("violation:escape-hatch-grew:" .. #hatches, 1)
end
-- 2717-hcm6: run_until_dropped is bounded by its guard (a drop kills and reaps,
-- pinned by dropping_the_guard_kills_and_reaps_podman), so it is not one of the
-- caller-owned spawns above. Its callers are counted all the same:
--   1. readiness.rs watch_exit: `podman wait` beside the notify socket, dropped
--      when the launch has its one outcome, at the latest at its deadline.
--   2. that test itself.
-- A third caller needs its own line here, in the same commit.
local DROPPED_ALLOWED = 2
local dropped = lines_matching([=[[.]run_until_dropped[(]]=], function(_, line)
    return not text.is_match(line, [=[^[[:space:]]*//]=])
end)
if #dropped > DROPPED_ALLOWED then
    log.raw("expected at most " .. DROPPED_ALLOWED .. " run_until_dropped caller(s); found " .. #dropped .. ":")
    for _, line in ipairs(dropped) do log.raw(line) end
    verdict.emit("violation:drop-bounded-spawn-grew:" .. #dropped, 1)
end
local capture = lines_matching("read_to_end", function(file, line)
    return file:find("tillandsias-podman/src/", 1, true) and not text.is_match(line, [=[^[[:space:]]*//]=])
end)
if #capture > 0 then
    for _, line in ipairs(capture) do log.raw(line) end
    verdict.emit("violation:unbounded-capture:" .. #capture, 1)
end
local sleep = lines_matching([=[(^|[^[:alnum:]_])(std::)?thread::sleep[[:space:]]*\(]=], function(file, line)
    return file:find("tillandsias-podman/src/", 1, true) and not text.is_match(line, [=[^[[:space:]]*(//|/\*|\*)]=])
        and not line:find("source.contains", 1, true)
end)
if #sleep > 0 then
    for _, line in ipairs(sleep) do log.raw(line) end
    verdict.emit("violation:sleep-poll:" .. #sleep, 1)
end
verdict.emit("ok:podman-sync-bounded:" .. #hatches, 0)
