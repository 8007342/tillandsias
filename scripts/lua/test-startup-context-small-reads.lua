#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2710-q7tg
-- @env PATH
--
-- test-startup-context-small-reads.lua — lib-common.sh's _ctx_* helpers, which
-- replaced the external commands inject_startup_context forked, run SIDE BY
-- SIDE with the exact command each replaced, on the same inputs, in one shell.
-- Each case prints `old=[...]` and `new=[...]`; every pair must be byte-equal.
--
--   1 PREMISE  the helpers were extracted (an empty extraction compares
--              nothing, and nothing always agrees)
--   2 PARITY   first-line, disk-summary, version, head-bytes, line-missing,
--              exported, accel-class: every case agrees
--   3 MUTANT   a helper copy with its accel regex anchored on the FIRST match
--              disagrees with sed on a two-occurrence envelope
--
-- Usage: tillandsias-plan script run scripts/lua/test-startup-context-small-reads.lua

local NAME = "startup-context-small-reads"
local SH = require("common.fixture").posix_shell()
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer")
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name)
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | "))
        failed[#failed + 1] = name
    end
end

local REL = "target/plan-scratch/ctx-small-reads-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local body = {}
local keep = false
for _, l in ipairs(text.lines(fs.read("images/default/lib-common.sh"))) do
    if l:match("^_ctx_[%w_]+%(%) {$") then keep = true end
    if keep then body[#body + 1] = l end
    if keep and l == "}" then keep = false end
end
local HELPERS = table.concat(body, "\n") .. "\n"
local NHELP = 0
for _ in HELPERS:gmatch("\n_ctx_[%w_]+%(%) {") do NHELP = NHELP + 1 end
if HELPERS:match("^_ctx_") then NHELP = NHELP + 1 end
arm("1 PREMISE nine _ctx_ helpers extracted", NHELP == 9, NHELP)

-- inputs
fs.write(REL .. "/one.txt", "model_warm=yes warm_state=warm\nsecond\n")
fs.write(REL .. "/nonl.txt", "no trailing newline")
fs.write(REL .. "/empty.txt", "")
fs.write(REL .. "/version-ws.txt", "  56.12.6.1 \n\n")
fs.write(REL .. "/addendum.txt", "héllo wörld — a multibyte addendum\nline two\n")
fs.write(REL .. "/gi-with.txt", "target/\n.forge-startup-context.md\n")
fs.write(REL .. "/gi-without.txt", "target/\n.forge-startup-context.mdx\n")
fs.write(REL .. "/gi-nonl.txt", "target/\n.forge-startup-context.md")

local CASES = [=[
cmp() { printf 'case %s\nold=[%q]\nnew=[%q]\n' "$1" "$2" "$3"; }
D=__ABS__
for f in one nonl empty missing; do
    cmp "first-line:$f" "$(head -1 "$D/$f.txt" 2>/dev/null)" "$(_ctx_first_line "$D/$f.txt")"
done
for t in "" "ok:disk:fine" $'would-evict:a\nwould-evict:b\nok:disk:after evict' $'refused:disk-low:x\n' $'would-evict:a\n\n'; do
    o_n="$(printf '%s\n' "$t" | grep -c '^would-evict:' || true)"
    o_l="$(printf '%s\n' "$t" | tail -n 1)"
    s="$(_ctx_disk_summary "$t")"
    cmp "disk:${#t}" "$o_n|$o_l" "${s%% *}|${s#* }"
done
for f in version-ws one missing empty; do
    cmp "version:$f" "$(cat "$D/$f.txt" 2>/dev/null | tr -d '[:space:]' || echo "unknown")" "$(_ctx_read_version "$D/$f.txt")"
done
for n in 0 1 5 7 12 200; do
    cmp "head-bytes:$n" "$(head -c "$n" "$D/addendum.txt")" "$(_ctx_head_bytes "$n" "$D/addendum.txt")"
done
for f in gi-with gi-without gi-nonl missing; do
    if [[ -f "$D/$f.txt" ]] && ! grep -qxF '.forge-startup-context.md' "$D/$f.txt"; then o=missing; else o=present; fi
    if _ctx_line_missing "$D/$f.txt" '.forge-startup-context.md'; then n=missing; else n=present; fi
    cmp "line-missing:$f" "$o" "$n"
done
export GH_TOKEN=x
GITHUB_TOKEN=unexported
export HOMEBREW_GITHUB_API_TOKEN=
declare -rx READONLY_EXPORTED=1
for t in GH_TOKEN GITHUB_TOKEN HOMEBREW_GITHUB_API_TOKEN READONLY_EXPORTED NOT_SET_AT_ALL; do
    if env | grep -q "^${t}="; then o=yes; else o=no; fi
    if _ctx_exported "$t"; then n=yes; else n=no; fi
    cmp "exported:$t" "$o" "$n"
done
for e in "accel_class=workstation-gpu accel_gpu=yes" "accel_gpu=no" "accel_class= accel_gpu=no" "x accel_class=a y accel_class=b z" ""; do
    cmp "accel:${e:0:20}" "$(echo "$e" | sed -n 's/.*accel_class=\([^ ]*\).*/\1/p')" "$(_ctx_accel_class "$e")"
done
for u in "https://x-access-token:ghs_abc@github.com/o/r.git" "https://github.com/o/r.git" "https://u@h/p https://v:w@h2/q" "git://mirror/p" "" "https://a@b@c/d"; do
    cmp "strip-creds:${u:0:24}" "$(echo "$u" | sed -E 's#https://[^@/]+@#https://#')" "$(_ctx_strip_url_creds "$u")"
done
for t in $'abc\tHEAD\ndef\trefs/heads/main' $'def\trefs/heads/main' $'abc\tHEAD' $'abc\tHEADX\n' "x HEAD" ""; do
    if echo "$t" | grep -q $'\tHEAD$'; then o=yes; else o=no; fi
    if _ctx_lists_head "$t"; then n=yes; else n=no; fi
    cmp "lists-head:${#t}" "$o" "$n"
done
]=]
local function run(helpers, tag)
    fs.write(REL .. "/" .. tag .. ".sh", helpers .. CASES:gsub("__ABS__", ABS))
    local r = proc.run({ argv = { SH, ABS .. "/" .. tag .. ".sh" }, env = { PATH = env.get("PATH") or "/usr/bin:/bin" },
        cwd = ABS, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end
local function disagreements(o)
    local bad, n, cur, old = {}, 0, nil, nil
    for _, l in ipairs(text.lines(o)) do
        local c = l:match("^case (.*)$")
        if c then cur = c end
        local ov = l:match("^old=%[(.*)%]$")
        if ov then old = ov end
        local nv = l:match("^new=%[(.*)%]$")
        if nv then
            n = n + 1
            if nv ~= old then bad[#bad + 1] = cur .. ": old=" .. tostring(old) .. " new=" .. nv end
        end
    end
    return bad, n
end

local o = run(HELPERS, "real")
local bad, n = disagreements(o)
arm("2 PARITY every helper agrees with the command it replaced (" .. n .. " cases)",
    n >= 30 and #bad == 0, (#bad > 0 and table.concat(bad, "; ") or "") .. " n=" .. n .. " " .. o:sub(1, 300))

local mutant = HELPERS:gsub("local re='%.%*accel_class=%(%[%^ %]%*%)'", "local re='accel_class=([^ ]*)'", 1)
local mb = disagreements(run(mutant, "mutant"))
arm("3 MUTANT a first-match accel regex disagrees with sed", mutant ~= HELPERS and #mb > 0, #mb)

if #failed > 0 then
    verdict.emit("violation:" .. NAME .. ":" .. table.concat(failed, ","), 1, passed .. " passed")
end
verdict.ok(NAME, passed .. " arms")
