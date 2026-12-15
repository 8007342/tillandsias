#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:cheatsheet-tooling, spec:cheatsheet-source-layer, order:2679-uemx, order:1459-b5fh
-- @env LC_ALL HOME CARGO_HOME CARGO_TARGET_DIR
-- preflight: serial — cargo-builds the tillandsias-policy binary into the shared target/ that other guards execute
--
-- regenerate-cheatsheet-index.lua — PORTED from regenerate-cheatsheet-index.sh
-- (2679-uemx): rebuild cheatsheets/INDEX.md from frontmatter, run by the
-- tillandsias-policy binary (`regenerate-cheatsheet-index`), which this builds
-- and hands the tree to.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/regenerate-cheatsheet-index.lua            # rewrite INDEX.md
--   tillandsias-plan script run scripts/lua/regenerate-cheatsheet-index.lua -- --check # rc 1 if a rewrite would diff
--
-- The policy binary's own output is relayed unchanged; the last line is the
-- door's verdict: ok:cheatsheet-index | violation:cheatsheet-index:policy-rc-<n>
-- | refused:no-runnable-tillandsias-policy (...).
--
-- LC_ALL is forwarded as a call literal, because the door otherwise pins every
-- child to LC_ALL=C and test-cheatsheet-index-byte-order (1459-b5fh) asks this
-- under two locales. The Rust generator sorts by bytes, so both answer the same.

local pb = require("common.policybin")
local ROOT = pb.root()
local POLICY = pb.resolve_or_refuse(ROOT)
local loc = env.get("LC_ALL")
local rc = pb.exec(POLICY, "regenerate-cheatsheet-index", ROOT, arg or {}, (loc and loc ~= "") and { LC_ALL = loc } or nil)
if rc == 0 then verdict.emit("ok:cheatsheet-index", 0) end
verdict.emit("violation:cheatsheet-index:policy-rc-" .. tostring(rc), (rc >= 1 and rc <= 3) and rc or 1,
    "  why: the generator refused, or (with --check) INDEX.md would change\n"
    .. "  remedy: tillandsias-plan script run scripts/lua/regenerate-cheatsheet-index.lua, and commit INDEX.md")
