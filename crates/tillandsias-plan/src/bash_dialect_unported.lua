-- @env TILLANDSIAS_DIALECT_SCAN_DIR TILLANDSIAS_DIALECT_SCAN_FILES TILLANDSIAS_BOOTSTRAP_ALLOWLIST
-- @read-env TILLANDSIAS_DIALECT_SCAN_DIR TILLANDSIAS_DIALECT_SCAN_FILES TILLANDSIAS_BOOTSTRAP_ALLOWLIST
-- @trace order:761-g36m, order:1055-6yp8, order:1374-4u6i, order:1384-ddua, order:1553-x8js
--
-- DELEGATE (2872-79zg slice 1): embedded in the plan binary by
-- crates/tillandsias-plan/src/bash_dialect.rs and run by `tillandsias-plan
-- check-bash-dialect` for the rule groups the subcommand has not ported yet.
-- It is scripts/lua/testdata/frozen-lua/check-bash-dialect.lua with the
-- ported groups removed and its diagnostics turned into records on stdout:
--   P\t<n>   the population size     F\t<i>   file i (1-based) starts
--   L\t<s>   one diagnostic line     B       the current file (or, after E,
--   E       the epilogue starts             one images/ file) is bad
-- The subcommand prints its own lines for file i, then these, so stderr stays
-- in the frozen Lua's order. Slice 2 (2872-q4dl) deleted the regex groups
-- gnu-date .. awk-v from here; slice 3 (2926-q637) the case-in-$( ) passes
-- and the images/ pass. Slice 4 ports sed-brace/sed-i/stat-c and deletes this file.
--
-- check-bash-dialect.lua — a script that bash 3.2 (the only bash macOS ships)
-- cannot run, or that silently misbehaves under BSD date/du/sed/awk, is
-- refused unless it carries a BASH_VERSINFO refusal guard or a named exemption.
--
-- PORTED from check-bash-dialect.sh (1384-ddua), every idiom, exemption,
-- diagnostic and verdict kept byte for byte. What the port makes
-- UNREPRESENTABLE rather than avoided:
--   * 1374-4u6i, the mapfile double count: the .sh summed a grep per pattern
--     over one file, and one mapfile line matched two patterns. Here a FILE is
--     a set element (`bad[f] = true`) counted once, whatever matches it.
--   * 1132-r4mt, `\b` meaning nothing on BSD grep/awk: every pattern runs on the
--     binary's regex engine, the same on every host.
--   * the empty population read as clean: `population` is a typed branch.
--
-- Verdicts (legacy grammar, legacy exit codes):
--   ok:bash-dialect-clean                      exit 0
--   blocked:bash4-unguarded:<n>                exit 1
--   blocked:bash-dialect:scan-empty            exit 1
--   blocked:bash-dialect:scan-files-multiple   exit 1
local M = {
  unguarded_hits = [===[[check-bash-dialect] UNGUARDED bash-4-ism in '$f' (first hits):]===],
  allow_note = [===[[check-bash-dialect] note: '$base' is allowlisted but carries no bash-4-ism any more — shrink the allowlist (761-g36m burndown)]===],
  sedbrace = [===[[check-bash-dialect] UNTERMINATED sed brace group in '$f' (BSD sed — the sed macOS ships — requires ';' or a newline before EVERY '}', including one closing a nested group; '{p}', '{n;s#a#b#}', '{s/x/y/}' and '{{p;}}' are fatal there: sed prints 'extra characters at the end of ... command', writes NOTHING, and a '> file' redirection leaves an EMPTY file that a cmp-only mutation check reads as a real mutation; 1545-qdb5, 1553-x8js). Write '{p;}', '{n;s#a#b#;}', '{{p;};}':]===],
  sedi = [===[[check-bash-dialect] SUFFIXLESS sed -i in '$f' (BSD sed takes the NEXT argument as the backup suffix, so 'sed -i EXPR file' reads the file name as the script and fails, or edits nothing; 'sed -i "" ...' is the BSD spelling and GNU reads the empty string as the script; 1127-waxf, 1553-x8js). Write 'sed EXPR f > f.tmp && mv f.tmp f', or 'sed -i.bak EXPR f && rm -f f.bak':]===],
  statc = [===[[check-bash-dialect] GNU-only stat -c in '$f' with no BSD 'stat -f' fallback in the same expression or function (BSD stat has no -c: it errors, the substitution is EMPTY, and a '|| echo ""' or a regex guard turns that into a quiet wrong answer — e.g. an orphaned lease never aged; 1553-x8js). Add '|| stat -f <bsd-format>' or use an mf_* helper from scripts/litmus-stdlib.sh:]===],
  site_note = [===[[check-bash-dialect] note: site allowlist entry '$key' matched nothing any more — shrink SITE_ALLOWLIST (1553-x8js burndown)]===],
  summary = [===[[check-bash-dialect] $unguarded file(s) carry bash-4-only constructs with no BASH_VERSINFO refusal guard and no allowlist entry. Either write the script bash-3.2-clean (see agent-identity.sh's case-table lowercase) or add an early exit-nonzero version refusal. Do NOT extend the allowlist — it is a burndown list (761-g36m).]===],
  allow_left = [===[[check-bash-dialect] $allowlisted_hits allowlisted legacy carrier(s) remain (761-g36m burndown)]===],
  scan_multi = [===[[check-bash-dialect] TILLANDSIAS_DIALECT_SCAN_FILES names ONE path (file or directory); got: '$TILLANDSIAS_DIALECT_SCAN_FILES']===],
  scan_empty = [===[[check-bash-dialect] TILLANDSIAS_DIALECT_SCAN_DIR='${SCAN_DIR}' matched no .sh file.]===],
}
local function sub(s, t) return (s:gsub("%$([%a_]+)", function(k) return t[k] or ("$" .. k) end):gsub("%${([%a_]+)}", function(k) return t[k] or ("${" .. k .. "}") end)) end
local function err(s) out.line("L\t" .. s) end

-- 1553-x8js: SITE allowlist for the sed-brace / sed-i / stat-c rules, for a
-- site that is justified Linux-only or owned elsewhere and must not be edited
-- here. A line-level marker ('# stat-c: ok (reason)', '# sed-i: ok (reason)',
-- '# sed-brace: ok (reason)') is the house pattern when the file may be edited;
-- this table is for when it may not. Every entry carries a reason, and an
-- entry that matches nothing is reported, so the list can only shrink.
-- key = "<path>|<rule>|<literal substring of the offending line>"
local SITE_ALLOWLIST = {
  -- (2861-4m38: the one entry, for the retired check-archive-answerability.sh, left with
  -- the .sh. Removed from the delegate and the frozen copy together, so they still agree.)
}
local SITE_ALLOWLIST_HIT = {}
for k, why in pairs(SITE_ALLOWLIST) do
  assert(type(why) == "string" and why:find("%S"), "SITE_ALLOWLIST entry without a reason: " .. k)
end

local function read(p) local ok, s = pcall(fs.read, p); if ok then return s end; return nil end
local function lines_of(s) local t = {}; for l in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end; if s:sub(-1) == "\n" then t[#t] = nil end; return t end
local function has(l, lit) return l ~= nil and l:find(lit, 1, true) ~= nil end
local function head3(list, fmt) for i = 1, math.min(3, #list) do err(fmt and fmt(list[i]) or list[i].s) end end

-- ── scan population ────────────────────────────────────────────────────────
local scan_dir_env = env.get("TILLANDSIAS_DIALECT_SCAN_DIR")
local scan_files_env = env.get("TILLANDSIAS_DIALECT_SCAN_FILES")
if (scan_dir_env == nil or scan_dir_env == "") and scan_files_env and scan_files_env ~= "" then
    if scan_files_env:find("%s") then
        err(sub(M.scan_multi, { TILLANDSIAS_DIALECT_SCAN_FILES = scan_files_env }))
        verdict.emit("blocked:bash-dialect:scan-files-multiple", 1)
    end
    scan_dir_env = scan_files_env
end
local SCAN_DIR = (scan_dir_env and scan_dir_env ~= "") and scan_dir_env or "scripts"
local files = {}
if read(SCAN_DIR) then
    files[1] = SCAN_DIR
else
    local base = SCAN_DIR:gsub("/+$", "")
    local d1, d2 = {}, {}
    local ok, all = pcall(fs.walk, base, { suffix = ".sh" })
    for _, f in ipairs(ok and all or {}) do
        local rel = f:sub(#base + 2)
        local depth = select(2, rel:gsub("/", "")) + 1
        if depth == 1 then d1[#d1 + 1] = f elseif depth == 2 then d2[#d2 + 1] = f end
    end
    for _, f in ipairs(d1) do files[#files + 1] = f end
    for _, f in ipairs(d2) do files[#files + 1] = f end
end
if (scan_dir_env == nil or scan_dir_env == "") and read("build.sh") then files[#files + 1] = "build.sh" end

local allow_path = env.get("TILLANDSIAS_BOOTSTRAP_ALLOWLIST") or "scripts/portability/bootstrap-shell-allowlist.txt"
local boot = {}
for _, l in ipairs(lines_of(read(allow_path) or "")) do
    local first = l:match("^%s*(%S+)")
    if first and not first:find("^#") then boot[first] = true end
end
local nb = 0
for _, f in ipairs(files) do if boot[(f:gsub("^%./", ""))] then nb = nb + 1 end end
out.line("P\t" .. #files)

if #files == 0 then
    err(sub(M.scan_empty, { SCAN_DIR = SCAN_DIR }))
    err("  CAUSE: the path is neither a readable file nor a directory containing *.sh or */*.sh. Nothing was judged.")
    err("  REMEDY: point it at an existing directory or a single .sh file. Do not read this as a passing dialect check — no file was read at all.")
    verdict.emit("blocked:bash-dialect:scan-empty", 1)
end

-- ── 1553-x8js: sed / stat invocations, read as shell words ────────────────
-- Line-based, like the rules above: a command word is found at a COMMAND
-- POSITION (line start, after | ; & ( { ` ! or a keyword) outside quotes, so a
-- string that MENTIONS "sed -i" is not an invocation. Its words are then read
-- with shell quoting; a quoted script left open joins the following lines.
-- Expansions ($x, ${x}, $(..)) read as '1': the rules judge the literal
-- structure, never a value only known at run time.
local CMD_KEYWORDS = { ["then"] = true, ["do"] = true, ["else"] = true, ["if"] = true, ["elif"] = true,
  ["while"] = true, ["until"] = true, ["xargs"] = true, ["command"] = true, ["exec"] = true,
  ["time"] = true, ["env"] = true, ["!"] = true }

-- Positions (1-based) where `word` starts a command on line s.
local function command_sites(s, word)
  local out, ctx, i, L = {}, { "n" }, 1, #s   -- ctx stack: n(one) / s(ingle) / d(ouble)
  local wl = #word
  local tokstart, prevtok = true, ""
  while i <= L do
    local c, q = s:sub(i, i), ctx[#ctx]
    if q == "s" then
      if c == "'" then ctx[#ctx] = "n" end
      i = i + 1
    elseif c == "\\" then
      i = i + 2
    elseif q == "d" then
      if c == '"' then ctx[#ctx] = "n"; i = i + 1
      elseif s:sub(i, i + 1) == "$(" then ctx[#ctx + 1] = "n"; ctx[#ctx + 1] = "("; tokstart = true; prevtok = "("; i = i + 2
      else i = i + 1 end
    else
      if c == "'" then ctx[#ctx] = "s"; tokstart = false; i = i + 1
      elseif c == '"' then ctx[#ctx] = "d"; tokstart = false; i = i + 1
      elseif c == "#" and tokstart then break
      elseif c == ")" and ctx[#ctx - 1] == "(" then ctx[#ctx] = nil; ctx[#ctx] = nil; tokstart = false; prevtok = ")"; i = i + 1
      elseif s:sub(i, i + 1) == "$(" then ctx[#ctx + 1] = "("; ctx[#ctx + 1] = "n"; tokstart = true; prevtok = "("; i = i + 2
      elseif c:find("[|;&({`]") then tokstart = true; prevtok = c; i = i + 1
      elseif c:find("[ \t]") then tokstart = true; i = i + 1
      elseif tokstart then
        local j = i
        while j <= L and not s:sub(j, j):find("[ \t|;&(){}`'\"<>]") do j = j + 1 end
        local tok = s:sub(i, j - 1)
        local bare = tok:match("([^/]+)$") or tok
        local atcmd = prevtok == "" or prevtok:find("^[|;&({`]") or CMD_KEYWORDS[prevtok]
            or (prevtok:find("^[A-Za-z_][A-Za-z0-9_]*=") ~= nil)
        if bare == word and atcmd and (bare == tok or tok:find("^[%w_./-]*/" .. word .. "$")) then
          out[#out + 1] = j
        end
        prevtok = tok; tokstart = false
        if j == i then j = i + 1 end
        i = j
      else
        i = i + 1
      end
    end
  end
  return out
end

-- Read shell words from position p of the joined text t. Returns a list of
-- { v = unquoted value, q = was-quoted, raw = source text }.
local function shell_words(t, p)
  local words, i, L = {}, p, #t
  while i <= L do
    while i <= L and (t:sub(i, i):find("[ \t]") or t:sub(i, i + 1) == "\\\n") do
      i = i + (t:sub(i, i) == "\\" and 2 or 1)
    end
    if i > L then break end
    local c = t:sub(i, i)
    if c:find("[|;&)\n<>`]") or c == "#" then break end
    if c:find("%d") and t:sub(i):find("^%d+[<>]") then break end
    local v, quoted, start = {}, false, i
    while i <= L do
      c = t:sub(i, i)
      if c == "'" then
        local e = t:find("'", i + 1, true); if not e then return words, true end
        v[#v + 1] = t:sub(i + 1, e - 1); quoted = true; i = e + 1
      elseif c == '"' then
        quoted = true; i = i + 1
        while true do
          if i > L then return words, true end
          local d = t:sub(i, i)
          if d == '"' then i = i + 1; break
          elseif d == "\\" and t:sub(i + 1, i + 1):find('[\\"$`\n]') then
            if t:sub(i + 1, i + 1) ~= "\n" then v[#v + 1] = t:sub(i + 1, i + 1) end; i = i + 2
          elseif d == "$" and t:sub(i + 1, i + 1) == "{" then
            local e = t:find("}", i, true) or L; v[#v + 1] = "1"; i = e + 1
          elseif d == "$" and t:sub(i + 1, i + 1) == "(" then
            local depth, k = 0, i + 1
            repeat local e = t:sub(k, k); if e == "(" then depth = depth + 1 elseif e == ")" then depth = depth - 1 end; k = k + 1 until depth == 0 or k > L
            v[#v + 1] = "1"; i = k
          elseif d == "$" and t:sub(i + 1, i + 1):find("[%w_@#?*!-]") then
            local e = t:sub(i + 1):match("^[%a_][%w_]*") or t:sub(i + 1, i + 1)
            v[#v + 1] = "1"; i = i + 1 + #e
          else v[#v + 1] = d; i = i + 1 end
        end
      elseif c == "\\" then v[#v + 1] = t:sub(i + 1, i + 1); i = i + 2
      elseif c == "$" and t:sub(i + 1, i + 1) == "{" then
        local e = t:find("}", i, true) or L; v[#v + 1] = "1"; i = e + 1
      elseif c == "$" and t:sub(i + 1, i + 1) == "(" then
        local depth, k = 0, i + 1
        repeat local e = t:sub(k, k); if e == "(" then depth = depth + 1 elseif e == ")" then depth = depth - 1 end; k = k + 1 until depth == 0 or k > L
        v[#v + 1] = "1"; i = k
      elseif c:find("[ \t|;&()\n<>`]") then break
      else v[#v + 1] = c; i = i + 1 end
    end
    words[#words + 1] = { v = table.concat(v), q = quoted, raw = t:sub(start, i - 1) }
  end
  return words, false
end

-- The words of each invocation of `word` on raw line n (joining up to 30
-- following lines while a quote is left open).
local function invocations(raw, n, word)
  local out = {}
  for _, p in ipairs(command_sites(raw[n], word)) do
    local t, last = raw[n], n
    local words, open = shell_words(t, p)
    while open and last < math.min(n + 30, #raw) do
      last = last + 1; t = t .. "\n" .. raw[last]
      words, open = shell_words(t, p)
    end
    if not open then out[#out + 1] = words end
  end
  return out
end

-- Split sed's argv into { scripts = {...}, inplace = nil | suffix }.
local function sed_argv(words)
  local scripts, inplace, inplace_empty_next, k, explicit = {}, nil, false, 1, false
  local operands = {}
  while k <= #words do
    local w = words[k].v
    if w == "--" then
      for j = k + 1, #words do operands[#operands + 1] = words[j].v end; break
    elseif w:find("^%-%-in%-place") then inplace = w:match("^%-%-in%-place=(.*)$") or ""
    elseif w:find("^%-%-expression=") then scripts[#scripts + 1] = w:match("=(.*)$"); explicit = true
    elseif w == "--expression" then scripts[#scripts + 1] = words[k + 1] and words[k + 1].v or ""; explicit = true; k = k + 1
    elseif w:find("^%-%-") then
    elseif w:find("^%-.") and not words[k].q then
      local j = 2
      while j <= #w do
        local ch = w:sub(j, j)
        if ch == "i" then
          inplace = w:sub(j + 1)
          if inplace == "" and words[k + 1] and words[k + 1].v == "" and words[k + 1].q then inplace_empty_next = true end
          break
        elseif ch == "e" then
          local rest = w:sub(j + 1)
          if rest ~= "" then scripts[#scripts + 1] = rest else scripts[#scripts + 1] = words[k + 1] and words[k + 1].v or ""; k = k + 1 end
          explicit = true; break
        elseif ch == "f" then
          if w:sub(j + 1) == "" then k = k + 1 end
          explicit = true; break
        end
        j = j + 1
      end
    else
      operands[#operands + 1] = w
    end
    k = k + 1
  end
  if not explicit and operands[1] then scripts[#scripts + 1] = operands[1] end
  return scripts, inplace, inplace_empty_next
end

-- Does a sed script hold a '}' (or nested '}') that is not preceded by ';' or
-- a newline? BSD-fatal. Returns the offending fragment or nil.
local function sed_brace_defect(s)
  local i, L, depth, term = 1, #s, 0, true
  local function ch(k) return s:sub(k, k) end
  local function read_delimited(delim)   -- i points just past the opening delimiter
    while i <= L do
      local c = ch(i)
      if c == "\\" then i = i + 2
      elseif c == delim then i = i + 1; return true
      elseif c == "\n" and delim ~= "\n" then i = i + 1
      else i = i + 1 end
    end
    return false
  end
  local function address()
    local c = ch(i)
    if c:find("%d") then
      while ch(i):find("[%d~]") do i = i + 1 end
    elseif c == "$" then i = i + 1
    elseif c == "+" or c == "~" then i = i + 1; while ch(i):find("%d") do i = i + 1 end
    elseif c == "/" then i = i + 1; read_delimited("/"); while ch(i):find("[IM]") do i = i + 1 end
    elseif c == "\\" and i < L then local d = ch(i + 1); i = i + 2; read_delimited(d); while ch(i):find("[IM]") do i = i + 1 end
    else return false end
    return true
  end
  while i <= L do
    local c = ch(i)
    if c == " " or c == "\t" then i = i + 1
    elseif c == ";" or c == "\n" then term = true; i = i + 1
    elseif c == "}" then
      if not term then return s:sub(math.max(1, i - 12), i) end
      depth = depth - 1; term = false; i = i + 1
    else
      if address() then
        while ch(i) == " " do i = i + 1 end
        if ch(i) == "," then i = i + 1; while ch(i) == " " do i = i + 1 end; address() end
      end
      while ch(i) == " " or ch(i) == "!" do i = i + 1 end
      c = ch(i)
      if c == "" then break end
      if c == "{" then depth = depth + 1; term = true; i = i + 1
      elseif c == "}" then -- an address before '}' is malformed anyway; judge it as above
      elseif c == "#" then local e = s:find("\n", i, true); i = e or (L + 1)
      elseif c == "s" or c == "y" then
        local d = ch(i + 1); i = i + 2
        read_delimited(d); read_delimited(d)
        if c == "s" then
          while ch(i):find("[gpiIeEmM%d]") and ch(i) ~= "" do i = i + 1 end
          if ch(i) == "w" then local e = s:find("\n", i, true); i = e or (L + 1) end
        end
        term = false
      elseif c == "a" or c == "i" or c == "c" then
        -- text runs to the end of the line (and on, while lines end in '\')
        local e = i
        repeat e = s:find("\n", e + 1, true) until not e or s:sub(e - 1, e - 1) ~= "\\"
        i = e or (L + 1); term = false
      elseif c == "b" or c == "t" or c == "T" or c == ":" then
        local e = i + 1
        while e <= L and not ch(e):find("[;\n]") do e = e + 1 end
        local label = s:sub(i + 1, e - 1)
        if label:find("}", 1, true) then return s:sub(i, e - 1) end
        i = e; term = false
      elseif c == "r" or c == "R" or c == "w" or c == "W" then
        local e = s:find("\n", i, true); i = e or (L + 1); term = false
      else
        i = i + 1; term = false
        if c == "q" or c == "Q" or c == "l" or c == "L" then while ch(i):find("[%d ]") and ch(i) ~= "" do i = i + 1 end end
      end
    end
  end
  return nil
end

local function marker_ok(line, name) return text.is_match(line, "#[[:space:]]*" .. name .. [=[: ok \(.*[^[:space:]].*\)]=]) end

-- stat invocations on a raw line: which carry GNU -c (or --format/--printf),
-- and which a BSD -f format (a '-f' NOT followed by '-c', which is GNU's
-- file-system mode).
local function stat_kinds(raw, n)
  local gnu, bsd = false, false
  for _, words in ipairs(invocations(raw, n, "stat")) do
    for k, w in ipairs(words) do
      local v = w.v
      if v:find("^%-%-format") or v:find("^%-%-printf") then gnu = true
      elseif v:find("^%-[A-Za-z]") and not w.q then
        local f = v:find("f", 2, true)
        local cpos = v:find("c", 2, true)
        if cpos and (not f or f > cpos) then gnu = true end
        if f then
          local nxt = (v:sub(f + 1) ~= "" and v:sub(f + 1)) or (words[k + 1] and words[k + 1].v) or ""
          if nxt:find("^%-c") or nxt:find("^%-%-format") then gnu = true else bsd = true end
        end
      end
    end
  end
  return gnu, bsd
end

-- Lines of the function enclosing line n (nil when at top level).
local function enclosing_function(raw, n)
  for h = n, 1, -1 do
    local ind = raw[h]:match("^(%s*)[%a_][%w_:%-]*%s*%(%)%s*{?%s*$") or raw[h]:match("^(%s*)function%s+[%a_][%w_:%-]*")
    if ind then
      for e = h + 1, #raw do
        if raw[e]:match("^" .. ind .. "}") then
          if e >= n then return h, e end
          break
        end
      end
      return nil
    end
  end
  return nil
end

local function x8js_sites(f, raw)
  local fkey = f:gsub("^%./", "")
  local brace, sedi, statc = {}, {}, {}
  local function allowed(rule, line)
    for k in pairs(SITE_ALLOWLIST) do
      local kf, kr, lit = k:match("^([^|]*)|([^|]*)|(.*)$")
      if kf == fkey and kr == rule and has(line, lit) then SITE_ALLOWLIST_HIT[k] = true; return true end
    end
    return false
  end
  local stat_cache = {}
  local function kinds(n) if not stat_cache[n] then stat_cache[n] = { stat_kinds(raw, n) } end; return stat_cache[n][1], stat_cache[n][2] end
  for n, line in ipairs(raw) do
    if line:find("^%s*#") then goto next_line end
    if line:find("%f[%w_]sed%f[^%w_]") then
      for _, words in ipairs(invocations(raw, n, "sed")) do
        local scripts, inplace, empty_next = sed_argv(words)
        if inplace ~= nil and (inplace == "" or empty_next) and not marker_ok(line, "sed-i") and not allowed("sed-i", line) then
          sedi[#sedi + 1] = { n = n, s = n .. ":" .. line }
        end
        -- several -e scripts are ONE script joined by newlines, as sed reads them
        local sc = table.concat(scripts, "\n")
        local bad = sc:find("}", 1, true) and sed_brace_defect(sc)
        if bad and not marker_ok(line, "sed-brace") and not allowed("sed-brace", line) then
          brace[#brace + 1] = { n = n, s = n .. ":" .. line .. "   <-- '" .. bad .. "'" }
        end
      end
    end
    if line:find("%f[%w_]stat%f[^%w_]") and (line:find("stat%s.*%-%a*c") or line:find("stat%s.*%-%-format") or line:find("stat%s.*%-%-printf")) then
      local gnu = kinds(n)
      if gnu and not marker_ok(line, "stat-c") and not allowed("stat-c", line) then
        local lo, hi = math.max(1, n - 3), math.min(#raw, n + 3)
        local fh, fe = enclosing_function(raw, n)
        local found = false
        for j = lo, hi do if has(raw[j], "stat") then local _, b = kinds(j); if b then found = true; break end end end
        if not found and fh then
          for j = fh, fe do if has(raw[j], "stat") then local _, b = kinds(j); if b then found = true; break end end end
        end
        if not found then statc[#statc + 1] = { n = n, s = n .. ":" .. line } end
      end
    end
    ::next_line::
  end
  return brace, sedi, statc
end

-- ── per file ───────────────────────────────────────────────────────────────
for fi, f in ipairs(files) do
    out.line("F\t" .. fi)
    local full = read(f)
    local base = f:match("([^/]+)$")
    local file_bad = false
    -- MAIN, the regex groups gnu-date .. awk-v and the case-in-$( ) passes are
    -- ported: bash_dialect.rs (2872-79zg, 2872-q4dl, 2926-q637)
    -- 1553-x8js: the sed/stat rules read EVERY file, whatever the TRIGGER said.
    if full and base ~= "check-bash-dialect.sh" and not base:find("^test%-check%-bash%-dialect")
        and (full:find("%f[%w_]sed%f[^%w_]") or full:find("%f[%w_]stat%f[^%w_]")) then
        local xb, xi, xs = x8js_sites(f, lines_of(full))
        if #xb > 0 then err(sub(M.sedbrace, { f = f })); head3(xb); file_bad = true end
        if #xi > 0 then err(sub(M.sedi, { f = f })); head3(xi); file_bad = true end
        if #xs > 0 then err(sub(M.statc, { f = f })); head3(xs); file_bad = true end
    end
    if file_bad then out.line("B") end
end
out.line("E")

if scan_dir_env == nil or scan_dir_env == "" then
    for k in pairs(SITE_ALLOWLIST) do
        if not SITE_ALLOWLIST_HIT[k] then err(sub(M.site_note, { key = k })) end
    end
end
verdict.ok("bash-dialect-unported")
