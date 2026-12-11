-- @trace order:2778-2fby
--
-- fake-endpoint.lua — a TEST DOUBLE for an OpenAI-compatible chat endpoint,
-- used only by `experts-acceptance-a.lua dry-run-fake` to prove the scoring.
-- It is never called by a live arm. Args: <request.json> <tasks-root> <response.json>.
-- It writes one chat.completion JSON to <response.json>:
--   conv-names-not-ips, ctl-rle   the task's reference files (must PASS)
--   ctl-brackets                  an attempt to overwrite test.lua (must be ignored, FAIL)
--   conv-verdict-grammar          a syntactically broken module (FAIL)
--   anything else                 prose with no file blocks (FAIL)

local reqfile, tasks, respfile = arg[1], arg[2], arg[3]
local req = json.parse(fs.read(reqfile))
local user = req.messages[#req.messages].content
local id = user:match("^Task ([%w%-]+)%.")

local function reference_files(task_id)
    local dir = tasks .. "/" .. task_id .. "/reference"
    local out = {}
    for _, p in ipairs(fs.walk(dir)) do
        out[#out + 1] = "=== FILE: " .. p:sub(#dir + 2) .. " ==="
        out[#out + 1] = (fs.read(p):gsub("\n$", ""))
        out[#out + 1] = "=== END FILE ==="
    end
    return table.concat(out, "\n")
end

local content
if id == "conv-names-not-ips" or id == "ctl-rle" then
    content = "Here is the change.\n" .. reference_files(id)
elseif id == "ctl-brackets" then
    content = "=== FILE: test.lua ===\nverdict.emit(\"ok:ctl-brackets\", 0)\n=== END FILE ==="
elseif id == "conv-verdict-grammar" then
    content = "=== FILE: lib/lua/summary.lua ===\nlocal M = {\nreturn M\n=== END FILE ==="
else
    content = "I believe the code is already correct."
end

fs.write(respfile, json.encode({
    id = "fake-" .. tostring(id),
    object = "chat.completion",
    model = req.model,
    choices = { { index = 0, message = { role = "assistant", content = content }, finish_reason = "stop" } },
    usage = { prompt_tokens = math.floor(#user / 4), completion_tokens = math.floor(#content / 4) },
}) .. "\n")
verdict.emit("ok:fake-endpoint:" .. tostring(id), 0)
