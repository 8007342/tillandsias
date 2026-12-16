-- @env PATH HOME
-- @trace order:1257-jxu9, order:2300-6m9m, order:2888-8r8n
--
-- test-expert-accuracy-provenance.lua — record-expert-accuracy.lua keeps its provenance.
-- Two silent losses, yoga 2026-09-18: it
-- asked the ollama-native /api/show on the OpenAI-compatible base (…/v1/api/show, a 404),
-- and it wrote its series under a gitignored cache nobody else could read.
--
-- The script runs as a COPY in a scratch repo (its --path makes a directory), with the host
-- identity stubbed and `curl` stubbed to log what it was asked and answer like ollama.
--
--   1 V1 BASE  a /v1 endpoint asks the NATIVE base; the record carries F16 and bert
--   2 NO GUESS an endpoint that cannot answer leaves both unknown (negative control)
--   3 OVERRIDE TILLANDSIAS_OLLAMA_BASE names the native base outright
--   4 TRACKED  the default log is plan/metrics/expert-accuracy.d/<host>.jsonl, and the real
--              tree's git does not ignore it
--   5 PER HOST two host identities resolve to two files
--   6 APPEND   two runs leave two records, each a JSON object, and say so
--   7 GRADER   with no grade line, every top-level question set is graded and nothing below
--   8 REFUSED  a log that cannot be written is blocked with 1, an unknown flag refused with 2
--
-- Usage: tillandsias-plan script run scripts/lua/test-expert-accuracy-provenance.lua
-- Verdict: ok:expert-accuracy-provenance:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("expert-accuracy-provenance")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
local REC = "scripts/lua/record-expert-accuracy.lua"

local r = T:git_repo("ea")
for _, d in ipairs{ "/scripts/lua", "/lib/lua", "/bin" } do fs.mkdir(r.rel .. d) end
T:must{ "cp", "-R", ROOT .. "/lib/lua/common", r.abs .. "/lib/lua/" }
fs.write(r.rel .. "/" .. REC, fs.read(REC))
local function host(h)
    fs.write(r.rel .. "/scripts/derive-host-identity.sh", "#!/usr/bin/env bash\necho " .. h .. "\n")
    T:must{ "chmod", "+x", r.abs .. "/scripts/derive-host-identity.sh" }
end
host("silverblue-x-cpu-alpha")
fs.write(r.rel .. "/bin/curl", "#!/usr/bin/env bash\nurl=\nfor a in \"$@\"; do case \"$a\" in http*) url=\"$a\" ;; esac; done\n"
    .. "printf '%s\\n' \"$url\" >> '" .. r.abs .. "/curl.log'\ncase \"$url\" in\n  */v1/api/show) printf '404 page not found' ;;\n"
    .. "  http://127.0.0.1:11434/api/show|http://native.test:11434/api/show)\n    printf '{\"details\":{\"quantization_level\":\"F16\",\"family\":\"bert\"}}' ;;\n"
    .. "  http://empty.test:11434/api/show) printf '{\"details\":{}}' ;;\n"
    .. "  *) printf '404 page not found' ;;\nesac\n")
T:must{ "chmod", "+x", r.abs .. "/bin/curl" }
local function rec(args, e)
    fs.write(r.rel .. "/curl.log", "")
    local full = { PATH = r.abs .. "/bin:" .. env.get("PATH"), HOME = env.get("HOME"),
        TILLANDSIAS_EXPERT_ACCURACY_GRADE_LINE = "groundtruth-result: sets=4 total=33 pass=33 fail=0",
        TILLANDSIAS_EXPERT_ACCURACY_INDEX_MODEL = "all-minilm", TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_REPO_ROOT = r.abs }
    for k, v in pairs(e or {}) do full[k] = v end
    local x = proc.run{ argv = { PLAN, "script", "run", REC, "--", args }, cwd = r.abs, env = full, timeout_ms = 120000 }
    local l = text.lines(text.trim(x.stdout or ""))
    local o = l[1] or "" -- the record or the path; the verdict is the last line
    return o, text.lines(fs.read(r.rel .. "/curl.log"))[1] or "", o:match('"quantisation":"([^"]*)"') or "", o:match('"engine":"([^"]*)"') or "", l[#l] or "", x.code
end

local o, asked, q, e = rec("--dry-run", { TILLANDSIAS_EMBED_ENDPOINT = "http://127.0.0.1:11434/v1" })
T:arm("1 V1 BASE a /v1 endpoint asks the native base", asked == "http://127.0.0.1:11434/api/show" and q == "F16" and e == "bert", asked .. " " .. q .. " " .. e .. " " .. o)
o, asked, q, e = rec("--dry-run", { TILLANDSIAS_EMBED_ENDPOINT = "http://nowhere.test:11434/v1" })
T:arm("2 NO GUESS an endpoint that cannot answer leaves both unknown", q == "unknown" and e == "unknown", asked .. " " .. q .. " " .. e)
o, asked, q, e = rec("--dry-run", { TILLANDSIAS_EMBED_ENDPOINT = "http://empty.test:11434/v1" })
T:arm("2 NO GUESS an answer without the fields leaves both unknown", asked == "http://empty.test:11434/api/show" and q == "unknown" and e == "unknown", asked .. " " .. q .. " " .. e)
o, asked, q, e = rec("--dry-run", { TILLANDSIAS_EMBED_ENDPOINT = "http://127.0.0.1:11434/v1", TILLANDSIAS_OLLAMA_BASE = "http://native.test:11434" })
T:arm("3 OVERRIDE TILLANDSIAS_OLLAMA_BASE names the native base", asked == "http://native.test:11434/api/show" and q == "F16", asked .. " " .. q)
local pa = rec("--path")
local rel = pa:match("(plan/metrics/expert%-accuracy%.d/[%w._+-]+%.jsonl)$")
local ig = proc.run{ argv = { "git", "-C", ROOT, "check-ignore", "-q", rel or "plan" }, timeout_ms = 30000 }
T:arm("4 TRACKED the default log is per-host under plan/ and git does not ignore it", rel == "plan/metrics/expert-accuracy.d/silverblue-x-cpu-alpha.jsonl" and ig.code == 1, pa .. " check-ignore=" .. tostring(ig.code))
host("silverblue-x-cpu-beta")
local pb = rec("--path")
T:arm("5 PER HOST two hosts write two files", pa ~= pb and pb:find("silverblue-x-cpu-beta.jsonl", 1, true) ~= nil, pa .. " " .. pb)
local LOG = r.rel .. "/plan/metrics/expert-accuracy.d/silverblue-x-cpu-beta.jsonl"
local _, _, _, _, v1, c1 = rec("")
rec("")
local lines = text.lines(text.trim(fs.exists(LOG) and fs.read(LOG) or ""))
local parsed = 0
for _, l in ipairs(lines) do
    local ok, d = pcall(json.parse, l)
    if ok and type(d) == "table" and d.host == "silverblue-x-cpu-beta" and d.validated_rate_pct == 100 then parsed = parsed + 1 end
end
T:arm("6 APPEND two runs leave two whole records and the verdict says what was recorded",
    c1 == 0 and v1:find("^ok:expert%-accuracy%-recorded:graded rate=100%% pass=33 graded=33 ") ~= nil and #lines == 2 and parsed == 2,
    tostring(c1) .. " " .. v1 .. " lines=" .. #lines .. " parsed=" .. parsed)
-- A grader that, like the real one, refuses the whole run on a file that is not a set.
fs.mkdir(r.rel .. "/openspec/litmus-tests/groundtruth/fixtures/plan")
for _, f in ipairs{ "a", "b", "fixtures/plan/index" } do fs.write(r.rel .. "/openspec/litmus-tests/groundtruth/" .. f .. ".yaml", "x: 1\n") end
fs.write(r.rel .. "/bin/grader", "#!/usr/bin/env bash\ncase \"$*\" in\n  *fixtures*) exit 2 ;;\n"
    .. "  *groundtruth/a.yaml*groundtruth/b.yaml) echo 'groundtruth-result: sets=2 total=9 pass=8 fail=1'; exit 1 ;;\n"
    .. "  'grade --root .') echo 'groundtruth-result: sets=1 total=5 pass=5 fail=0' ;;\nesac\n")
T:must{ "chmod", "+x", r.abs .. "/bin/grader" }
local g = rec("--dry-run", { TILLANDSIAS_EXPERT_ACCURACY_GRADE_LINE = "", TILLANDSIAS_PLAN_BIN = r.abs .. "/bin/grader" })
T:arm("7 GRADER every top-level set is graded, nothing below it, and a failed case is still a result",
    g:find('"source":"groundtruth-all-sets"', 1, true) ~= nil and g:find('"total":9', 1, true) ~= nil and g:find('"validated_fail":1', 1, true) ~= nil, g)
fs.write(r.rel .. "/afile", "")
local _, _, _, _, v7, c7 = rec("", { TILLANDSIAS_EXPERT_ACCURACY_LOG = r.abs .. "/afile/x.jsonl" })
local _, _, _, _, v8, c8 = rec("--bogus")
T:arm("8 REFUSED an unwritable log is blocked with 1 and an unknown flag refused with 2",
    c7 == 1 and v7:find("^blocked:expert%-accuracy:append%-failed:") ~= nil and c8 == 2 and v8 == "refused:unknown-argument:--bogus",
    tostring(c7) .. " " .. v7 .. " / " .. tostring(c8) .. " " .. v8)
T:finish()
