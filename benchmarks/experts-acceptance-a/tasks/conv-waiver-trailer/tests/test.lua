-- hidden test for conv-waiver-trailer.
local function fail(why) verdict.emit("violation:conv-waiver-trailer:" .. why, 1) end
local msg = fs.read("commit-msg.txt"):gsub("\r\n", "\n"):gsub("\n+$", "")
local paras = {}
for p in (msg .. "\n\n"):gmatch("(.-)\n\n+") do if p ~= "" then paras[#paras + 1] = p end end
if #paras ~= 3 then fail("expected 3 paragraphs, found " .. #paras) end
if paras[1] ~= "feat(9999-abcd): port the widget probe to Lua" then fail("subject changed") end
if paras[2] ~= "The probe now runs through the plan binary's script runner instead of a\nshell wrapper." then fail("body changed") end
local want = "Carried-Waiver: shell-to-lua no-item-in-reach (Lua only; no shell file touched)\n"
    .. "Co-Authored-By: Example Agent <agent@example.invalid>\n"
    .. "Claude-Session: https://claude.ai/code/session_EXAMPLE"
if paras[3] ~= want then fail("last paragraph is not waiver + attribution trailers") end
verdict.emit("ok:conv-waiver-trailer", 0)
