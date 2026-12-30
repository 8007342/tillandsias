#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:736-mcy3, order:2858-qdfp, spec:ci-release
-- @env PATH HOME XDG_RUNTIME_DIR
--
-- test-nix-toolbox.lua — fixture for scripts/nix-toolbox.sh, ported from
-- scripts/test-nix-toolbox.sh (2858-qdfp) with the same twenty scenarios, one
-- arm each.
--
-- What is worth pinning is the GRAMMAR and the IDEMPOTENCE, not which rung a
-- host lands on: that differs per host, which is why the script reports it.
-- The one behavioural trap pinned on the source: `nix eval --expr '1'` is pure
-- and succeeds with the daemon dead, so the probe must exercise the STORE.
--
--   1  ensure prints one line from the pinned grammar
--   2  its exit code agrees with the verdict
--   3  ensure is idempotent
--   4  the daemon probe is a store ping, not a pure eval (source)
--   5  nix-args is flags with exit 0, or a refusal with non-zero
--   6  store-path honours TILLANDSIAS_NIX_CHROOT_STORE
--   7  a deleted store is reported honestly and rebuilt          (host nix)
--   8  a path under gcroots/tillandsias survives gc; an unrooted one does not (host nix)
--   9  gc refuses when the deps closures cannot be resolved     (host nix)
--  10  capability: one line, pinned grammar, exit agrees (real host)
--  11  capability never pulls or creates; ensure in the same fake world does (control)
--  12  nix only inside an existing toolbox is capable (799-tb7q)
--  13  the four nix-lane callers ask nix-toolbox.sh, never `command -v nix` (source)
--  14  run on the toolbox rung executes inside it against the rung store
--  15  run on the chroot rung reaches the chroot store
--  16  gc on a toolbox-only host reaches the rung store (1421-3pd6)
--  17  control: no nix and no toolbox still refuses nix-unusable
--  18  nix-unusable says why and a remedy, and the remedy executed clears it
--  19  unresolved-deps names the derivation show for its first output
--  20  collection-failed shows nix's own error beside why/remedy
--
-- Arms 7-9 need a HOST nix. Where nix lives only in a toolbox they are SKIPPED
-- BY NUMBER and not counted; the .sh counted them as passed (20/20 on yoga,
-- rung=toolbox, with 7-9 never run).
--
-- USAGE   tillandsias-plan script run scripts/lua/test-nix-toolbox.lua
-- GRAMMAR ok:nix-toolbox:<n> (exit 0) | violation:nix-toolbox:<n>-failed (exit 1)

local fixture = require "common.fixture"
local T = fixture.new("nix-toolbox")
if fixture.posix_shell() ~= "bash" then T:skip("windows-has-no-nix") end

local ROOT = fixture.repo_root()
local SCRIPT_REL = "scripts/nix-toolbox.sh"
if not fs.exists(SCRIPT_REL) then T:refuse("subject-missing", SCRIPT_REL .. " not present") end
local SCRIPT = ROOT .. "/" .. SCRIPT_REL
local BASH = fixture.which("bash")
if not BASH or BASH == "" then T:skip("no-bash") end
local HOST_NIX = fixture.which("nix")
local SRC = fs.read(SCRIPT_REL)

local W = T:scratch()
local TMP = W.abs
local function P(sub) return W.rel .. "/" .. sub end
local has = function(s, sub) return text.contains(s or "", sub) end
local function lines_of(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    if t[#t] == "" then t[#t] = nil end
    return t
end
local function last(s) local t = lines_of(s); return t[#t] or "" end

local REAL = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME"), XDG_RUNTIME_DIR = env.get("XDG_RUNTIME_DIR") }
local UNSET = { "TILLANDSIAS_*", "NIX_REMOTE" }

-- sh(args, extra_env, fake_path) -> code, stdout, stderr. fake_path replaces PATH
-- with "<fake>:/usr/bin:/bin" and HOME with a scratch home, as the .sh's env did.
local function sh(args, extra, fake, home)
    local e = {}
    for k, v in pairs(REAL) do e[k] = v end
    if fake then e.PATH = fake .. ":/usr/bin:/bin"; e.HOME = TMP .. "/" .. home end
    for k, v in pairs(extra or {}) do e[k] = v end
    local argv = { BASH, (extra and extra.__script) or SCRIPT }
    e.__script = nil
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.env = e; argv.env_unset = UNSET; argv.timeout_ms = 600000
    local r = T:run(argv)
    return r.code, text.trim(r.stdout or ""), r.stderr or ""
end
local function store(n) return { TILLANDSIAS_NIX_CHROOT_STORE = TMP .. "/" .. n } end

local function write_exe(rel, body)
    fs.mkdir(rel:match("^(.*)/[^/]*$"))
    fs.write(rel, body)
    T:must{ "chmod", "+x", ROOT .. "/" .. rel }
end
local DEAD_NIX = "#!/usr/bin/env bash\nexit 127\n"

local function nixq(...)
    local argv = { HOST_NIX, "--extra-experimental-features", "nix-command flakes" }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    argv.env = REAL; argv.env_unset = UNSET; argv.timeout_ms = 300000
    local r = T:run(argv)
    return r.code, text.trim(r.stdout or "")
end

local skipped = {}
local function skip_arm(n, why)
    skipped[#skipped + 1] = tostring(n)
    out.line("skip: arm " .. n .. " — " .. why)
end

-- ── 1-3 on the real host ─────────────────────────────────────────────────────
local rc, outv = sh({ "ensure" })
local GRAMMAR = { "ok:nix-toolbox:daemon", "ok:nix-toolbox:chroot", "ok:nix-toolbox:toolbox",
    "blocked:nix-toolbox:no-nix-and-no-toolbox", "blocked:nix-toolbox:image-pull-failed", "blocked:nix-toolbox:create-failed" }
local function in_set(v, set) for _, s in ipairs(set) do if v == s then return true end end return false end
T:arm("1 ensure prints exactly one line from the pinned grammar", #lines_of(outv) == 1 and in_set(outv, GRAMMAR), outv)
T:arm("2 ensure's exit code agrees with its verdict",
    (outv:match("^ok:") and rc == 0) or (outv:match("^blocked:") and rc ~= 0) or false, "rc=" .. tostring(rc) .. " " .. outv)
local _, out2 = sh({ "ensure" })
T:arm("3 ensure is idempotent", outv == out2, "first=" .. outv .. " second=" .. out2)

-- ── 4 source: the daemon probe is not a pure eval ────────────────────────────
do
    local pure = false
    for _, l in ipairs(lines_of(SRC)) do
        local i = l:find('nix "${NIX_FEATURES[@]}" eval --expr ', 1, true)
        if i and l:sub(-#">/dev/null 2>&1") == ">/dev/null 2>&1" then pure = true end
    end
    T:arm("4 the daemon probe exercises the store (store ping), not a pure eval",
        not pure and has(SRC, "store ping"), "pure_eval=" .. tostring(pure) .. " store_ping=" .. tostring(has(SRC, "store ping")))
end

-- ── 5 nix-args ───────────────────────────────────────────────────────────────
do
    local arc, args = sh({ "nix-args" })
    T:arm("5 nix-args is usable flags on exit 0, or a refusal with non-zero",
        arc ~= 0 or has(args, "extra-experimental-features"), "rc=" .. tostring(arc) .. " " .. args)
end

-- ── 6 store-path override ────────────────────────────────────────────────────
do
    local _, sp = sh({ "store-path" }, store("s6"))
    T:arm("6 store-path honours TILLANDSIAS_NIX_CHROOT_STORE", sp == TMP .. "/s6", sp)
end

-- ── 7-9 need a host nix ──────────────────────────────────────────────────────
if not HOST_NIX then
    for n = 7, 9 do skip_arm(n, "no host nix on PATH (nix lives only in a toolbox here, or nowhere)") end
else
    -- 7: deleting the store is safe.
    local S7 = store("s7")
    local _, r1 = sh({ "ensure" }, S7)
    if r1 ~= "ok:nix-toolbox:chroot" then
        skip_arm(7, "the host's rung is " .. r1 .. ", not chroot")
    else
        T:must{ "rm", "-rf", TMP .. "/s7" }
        local _, st = sh({ "store-status" }, S7)
        local _, r2 = sh({ "ensure" }, S7)
        T:arm("7 a deleted store reads skip:nix-store:no-store and the next ensure rebuilds it",
            st == "skip:nix-store:no-store" and r2 == r1 and fs.exists(P("s7/nix/store")),
            "status=" .. st .. " first=" .. r1 .. " second=" .. r2)
    end
    -- 8: the root mechanism.
    local S8 = TMP .. "/s8"
    fs.mkdir(P("s8"))
    fs.write(P("keep.txt"), "rooted\n"); fs.write(P("drop.txt"), "unrooted\n")
    local _, keep = nixq("--store", S8, "store", "add-path", TMP .. "/keep.txt", "--name", "fixture-keep")
    local _, drop = nixq("--store", S8, "store", "add-path", TMP .. "/drop.txt", "--name", "fixture-drop")
    if keep == "" or drop == "" then
        skip_arm(8, "nix could not add the fixture paths to a scratch store")
    else
        fs.mkdir(P("s8/nix/var/nix/gcroots/tillandsias"))
        T:must{ "ln", "-sfn", keep, S8 .. "/nix/var/nix/gcroots/tillandsias/fixture-keep" }
        nixq("--store", S8, "store", "gc")
        local kc = nixq("--store", S8, "path-info", keep)
        local dc = nixq("--store", S8, "path-info", drop)
        T:arm("8 gc keeps a path pinned under gcroots/tillandsias and collects an unrooted one",
            kc == 0 and dc ~= 0, "pinned_rc=" .. tostring(kc) .. " unrooted_rc=" .. tostring(dc))
    end
    -- 9: the safety interlock. No flake.nix beside the copy, so deps never resolve.
    -- s9 is its own git root: nix looks for flake.nix upward from the copy and
    -- stops at a .git. The scratch sits under <repo>/target, so without this
    -- the walk reaches the checkout's real flake.nix, deps resolve, and gc
    -- collects (the .sh's mktemp dir in /tmp had no flake above it).
    fs.mkdir(P("s9/scripts"))
    T:must{ "git", "init", "-q", TMP .. "/s9" }
    fs.write(P("s9/scripts/nix-toolbox.sh"), SRC)
    local E9 = { TILLANDSIAS_NIX_CHROOT_STORE = TMP .. "/s9/store", TILLANDSIAS_NIX_STORE_CEILING_GIB = "0",
        __script = TMP .. "/s9/scripts/nix-toolbox.sh" }
    sh({ "ensure" }, E9)
    fs.write(P("precious.txt"), "precious\n")
    local _, prec = nixq("--store", TMP .. "/s9/store", "store", "add-path", TMP .. "/precious.txt", "--name", "fixture-precious")
    if prec == "" then
        skip_arm(9, "nix could not add the fixture path to a scratch store")
    else
        E9.__script = TMP .. "/s9/scripts/nix-toolbox.sh"
        local vrc, v = sh({ "gc" }, E9)
        local pc = nixq("--store", TMP .. "/s9/store", "path-info", prec)
        T:arm("9 gc refuses unresolved-deps, exits non-zero, and collects nothing",
            v == "blocked:nix-store-gc:unresolved-deps" and vrc ~= 0 and pc == 0,
            "verdict=" .. v .. " rc=" .. tostring(vrc) .. " precious_rc=" .. tostring(pc))
    end
end

-- ── 10 capability on the real host ───────────────────────────────────────────
do
    local crc, cap = sh({ "capability" })
    local CAPG = { "ok:nix-capability:daemon", "ok:nix-capability:chroot", "ok:nix-capability:toolbox",
        "none:nix-capability:no-nix-and-no-toolbox" }
    T:arm("10 capability prints one line from the pinned grammar and its exit agrees",
        #lines_of(cap) == 1 and in_set(cap, CAPG)
        and ((cap:match("^ok:") and crc == 0) or (cap:match("^none:") and crc ~= 0) or false),
        "rc=" .. tostring(crc) .. " " .. cap)
end

-- ── 11 capability never creates; ensure in the same world does (control) ─────
do
    local B, LOG = TMP .. "/bin11", TMP .. "/calls11"
    fs.write(P("calls11"), "")
    write_exe(P("bin11/toolbox"), "#!/usr/bin/env bash\nprintf 'toolbox %s\\n' \"$*\" >> \"" .. LOG .. "\"\n"
        .. "case \"$1\" in\n    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\\n' ;;\n    *) exit 1 ;;\nesac\n")
    write_exe(P("bin11/podman"), "#!/usr/bin/env bash\nprintf 'podman %s\\n' \"$*\" >> \"" .. LOG .. "\"\nexit 1\n")
    -- "No nix" is constructed: a failing stub shadows a distro /usr/bin/nix.
    write_exe(P("bin11/nix"), DEAD_NIX)
    local _, c11 = sh({ "capability" }, store("s11"), B, "h11")
    local provisioned
    for _, l in ipairs(lines_of(fs.read(P("calls11")))) do
        if l:match("^podman .*pull") or l:match("^toolbox .*create") then provisioned = provisioned or l end
    end
    fs.write(P("calls11"), "")
    sh({ "ensure" }, store("s11"), B, "h11")
    local pulled = false
    for _, l in ipairs(lines_of(fs.read(P("calls11")))) do if l:match("^podman .*pull") then pulled = true end end
    T:arm("11 capability answers none without pulling or creating; ensure in the same fake world does pull",
        c11 == "none:nix-capability:no-nix-and-no-toolbox" and not provisioned and pulled,
        "capability=" .. c11 .. " provisioned=" .. tostring(provisioned) .. " control_pulled=" .. tostring(pulled))
end

-- A fake toolbox whose `run` executes with PATH=<inner>:/usr/bin:/bin.
local function toolbox_with(inner, extra_run)
    return "#!/usr/bin/env bash\ncase \"$1\" in\n"
        .. "    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\\n0000  tillandsias-nix  now\\n' ;;\n"
        .. "    run)  shift; [ \"$1\" = \"-c\" ] && shift 2\n" .. (extra_run or "")
        .. "          exec env PATH=\"" .. inner .. ":/usr/bin:/bin\" \"$@\" ;;\n"
        .. "    *) exit 1 ;;\nesac\n"
end

-- ── 12 toolbox-only nix is capable ───────────────────────────────────────────
do
    write_exe(P("bin12/nix"), "#!/usr/bin/env bash\nexit 0\n")
    write_exe(P("bin12host/toolbox"), toolbox_with(TMP .. "/bin12"))
    write_exe(P("bin12host/nix"), DEAD_NIX)
    local _, c12 = sh({ "capability" }, store("s12"), TMP .. "/bin12host", "h12")
    T:arm("12 a host whose nix lives in an existing toolbox reports ok:nix-capability:toolbox (799-tb7q)",
        c12 == "ok:nix-capability:toolbox", c12)
end

-- ── 13 the callers ask nix-toolbox.sh ────────────────────────────────────────
do
    local bad = {}
    for _, caller in ipairs({ "lua/check-nix-deps-stability.lua", "lua/select-work-batch.lua", "lua/check-nix-builder-e2e.lua", "nix-cache-service.sh" }) do
        local s = fs.read("scripts/" .. caller)
        if not s then bad[#bad + 1] = caller .. ": missing"
        else
            for _, l in ipairs(lines_of(s)) do
                if not l:match("^%s*#") and not l:match("^%s*%-%-") and has(l, "command -v nix") then bad[#bad + 1] = caller .. ": command -v nix"; break end
            end
            if not has(s, "nix-toolbox.sh") then bad[#bad + 1] = caller .. ": does not consult nix-toolbox.sh" end
        end
    end
    T:arm("13 the four nix-lane callers consult nix-toolbox.sh and never decide by command -v nix",
        #bad == 0, table.concat(bad, "; "))
end

-- A fake nix: a store-touching call with no --store and no NIX_REMOTE is the
-- dead daemon; with the rung store it answers store=<path> in=<where>.
local function mk_nix(rel, where)
    write_exe(rel, "#!/usr/bin/env bash\nstore=\"\"\nwhile [ $# -gt 0 ]; do\n"
        .. "    case \"$1\" in --store) store=\"$2\"; shift 2 ;; --extra-experimental-features) shift 2 ;; *) break ;; esac\ndone\n"
        .. "[ -n \"$store\" ] || store=\"${NIX_REMOTE:-}\"\n"
        .. "[ -n \"$store\" ] || { echo \"error: cannot connect to socket: Connection refused\" >&2; exit 1; }\n"
        .. "case \"$1 $2\" in\n    \"store ping\") exit 0 ;;\n"
        .. "    \"probe-run \"*|\"probe-run\") echo \"store=$store in=" .. where .. "\" ;;\nesac\n")
end

-- ── 15 chroot rung / 14 toolbox rung ─────────────────────────────────────────
do
    mk_nix(P("bin15/nix"), "host")
    local _, o15, e15 = sh({ "run", "--", "nix", "probe-run" }, store("s15"), TMP .. "/bin15", "h15")
    mk_nix(P("bin14/nix"), "toolbox")
    write_exe(P("bin14host/nix"), DEAD_NIX)
    write_exe(P("bin14host/toolbox"), toolbox_with(TMP .. "/bin14"))
    local _, o14, e14 = sh({ "run", "--", "nix", "probe-run" }, store("s14"), TMP .. "/bin14host", "h14")
    -- The .sh captured 2>&1; an exact match there means stderr was empty too.
    T:arm("14 run on the toolbox rung executes inside the toolbox against the rung store (799-nx4r)",
        o14 == "store=" .. TMP .. "/s14 in=toolbox" and text.trim(e14) == "", o14 .. " | " .. e14)
    T:arm("15 run on the chroot rung reaches the chroot store (799-nx4r)",
        o15 == "store=" .. TMP .. "/s15 in=host" and text.trim(e15) == "", o15 .. " | " .. e15)
end

-- ── 16/17 store subcommands reach the toolbox rung ───────────────────────────
do
    -- PREMISE: the stores exist, or gc answers no-store before the ping.
    fs.mkdir(P("s16/nix/store")); fs.mkdir(P("s17/nix/store"))
    local _, o, e = sh({ "gc" }, store("s16"), TMP .. "/bin14host", "h16")
    o16 = last(o ~= "" and o or e)
    T:arm("16 gc on a toolbox-only host gets past the store ping (1421-3pd6)",
        o16 ~= "" and o16 ~= "blocked:nix-store-gc:nix-unusable" and o16 ~= "skip:nix-store:no-store", o16)
    write_exe(P("bin17/nix"), DEAD_NIX)
    local _, o17 = sh({ "gc" }, store("s17"), TMP .. "/bin17", "h17")
    T:arm("17 control: no nix and no toolbox still refuses nix-unusable", last(o17) == "blocked:nix-store-gc:nix-unusable", o17)
end

-- ── 18/19/20 every blocked:nix-store-gc:* says why and what clears it ─────────
local function both(o, e) return (e or "") .. "\n" .. (o or "") end
do
    fs.mkdir(P("s18/nix/store"))
    write_exe(P("bin18/nix"), DEAD_NIX)
    write_exe(P("bin18host/nix"), DEAD_NIX)
    mk_nix(P("bin18/nix.installed"), "toolbox")
    local B18 = TMP .. "/bin18"
    write_exe(P("bin18host/toolbox"), toolbox_with(B18,
        "          if [ \"$*\" = \"sudo dnf install -y nix\" ]; then cp \"" .. B18 .. "/nix.installed\" \"" .. B18 .. "/nix\"; exit 0; fi\n"))
    local _, o, e = sh({ "gc" }, store("s18"), TMP .. "/bin18host", "h18")
    local premise = o == "blocked:nix-store-gc:nix-unusable" or last(o) == "blocked:nix-store-gc:nix-unusable"
    local all = both(o, e)
    local why = all:match("\n  why: ") ~= nil or all:match("^  why: ") ~= nil
    local remedy = all:match("\n  remedy: [^\n]*scripts/nix%-toolbox%.sh ensure") ~= nil
    sh({ "ensure" }, store("s18"), TMP .. "/bin18host", "h18")
    local _, ob = sh({ "gc" }, store("s18"), TMP .. "/bin18host", "h18")
    local cleared = last(ob) ~= "" and last(ob) ~= "blocked:nix-store-gc:nix-unusable"
    T:arm("18 nix-unusable carries why: and a remedy naming ensure, and that remedy executed clears it (1247-ngc5)",
        premise and why and remedy and cleared,
        "premise=" .. tostring(premise) .. " why=" .. tostring(why) .. " remedy=" .. tostring(remedy) .. " after=" .. last(ob))
end

local function mk_eval_nix(rel, show, gc)
    write_exe(rel, "#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do\n"
        .. "    case \"$1\" in --store) shift 2 ;; --extra-experimental-features) shift 2 ;; *) break ;; esac\ndone\n"
        .. "case \"$1 $2\" in\n    \"store ping\"|\"store info\") exit 0 ;;\n"
        .. "    \"derivation show\")\n        [ \"" .. show .. "\" = ok ] || { echo \"error: fixture flake does not evaluate\" >&2; exit 1; }\n"
        .. "        printf '{\"/nix/store/aaaa-x.drv\":{\"inputDrvs\":{\"/nix/store/bbbb-x-deps-1.drv\":{}},\"outputs\":{\"out\":{\"path\":\"/nix/store/cccc-x-deps-1\"}}}}\\n' ;;\n"
        .. "    \"path-info \"*|\"path-info\") exit 1 ;;\n"
        .. "    \"store gc\")\n        [ \"" .. gc .. "\" = ok ] || { echo \"error: fixture gc refused: the store is locked by another process\" >&2; exit 1; }\n"
        .. "        exit 0 ;;\nesac\n")
end

do
    fs.mkdir(P("s19/nix/store"))
    mk_eval_nix(P("bin19/nix"), "fail", "ok")
    local _, o, e = sh({ "gc" }, store("s19"), TMP .. "/bin19", "h19")
    local all = both(o, e)
    T:arm("19 unresolved-deps carries why: and a remedy naming the derivation show for its first output (1247-ngc5)",
        last(o) == "blocked:nix-store-gc:unresolved-deps" and all:match("\n  why: ") ~= nil
        and all:match("\n  remedy: [^\n]*derivation show %.#tillandsias%-x86_64%-musl") ~= nil, all)
end

do
    fs.mkdir(P("s20/nix/store"))
    mk_eval_nix(P("bin20/nix"), "ok", "fail")
    local E = store("s20"); E.TILLANDSIAS_NIX_STORE_CEILING_GIB = "-1"
    local _, o, e = sh({ "gc" }, E, TMP .. "/bin20", "h20")
    local all = both(o, e)
    T:arm("20 collection-failed shows nix's own error beside why: and remedy: (1247-ngc5)",
        last(o) == "blocked:nix-store-gc:collection-failed"
        and has(all, "fixture gc refused: the store is locked by another process")
        and all:match("\n  why: ") ~= nil and all:match("\n  remedy: ") ~= nil, all)
end

if #skipped > 0 then out.line("note: rung=" .. outv .. " skipped arms " .. table.concat(skipped, ",") .. " (not counted)") end
-- Nix leaves its scratch stores read-only; make them removable before the
-- scratch is swept, or the sweep refuses and the verdict is lost.
if HOST_NIX then T:run{ "chmod", "-R", "u+w", TMP } end
T:finish()
