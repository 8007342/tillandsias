-- hidden test for conv-verdict-grammar.
local ok, M = pcall(require, "summary")
if not ok then verdict.emit("violation:conv-verdict-grammar:module does not load", 1) end
local function expect(line, code, want_line, want_code, what)
    if line ~= want_line or code ~= want_code then
        verdict.emit("violation:conv-verdict-grammar:" .. what .. " gave " .. tostring(line) .. " exit " .. tostring(code), 1)
    end
end
local l, c = M.verdict("widget", 5, {})
expect(l, c, "ok:widget:5 checked", 0, "pass")
l, c = M.verdict("widget", 5, { "a.sh:1", "b.sh:2" })
expect(l, c, "violation:widget:a.sh:1,b.sh:2", 1, "violation")
l, c = M.verdict("widget", nil, { "no base ref" })
expect(l, c, "could-not-run:widget:no base ref", 3, "could-not-run")
verdict.emit("ok:conv-verdict-grammar", 0)
