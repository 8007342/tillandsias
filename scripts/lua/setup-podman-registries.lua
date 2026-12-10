-- @env PATH HOME XDG_CONFIG_HOME PODMAN
-- @trace spec:podman-registries-config, spec:podman-idiomatic-patterns, order:2741-u47a
--
-- setup-podman-registries.lua — the Lua port of scripts/setup-podman-registries.sh
-- (2741-u47a). Deploys the repo's developer registries.conf to
-- ${XDG_CONFIG_HOME:-$HOME/.config}/containers/registries.conf for DEV builds
-- (build.sh calls it, non-fatal; the user runtime never depends on it):
--   - identical already: no change, no backup
--   - differs: ONE rollback copy at registries.conf.prev, then the new file (0644)
--   - legacy registries.conf.backup.* identical to the deployed file are pruned,
--     divergent ones kept and counted
--   - then podman's short-name mode is reported
-- Usage: tillandsias-plan script run scripts/lua/setup-podman-registries.lua [-- --root <checkout>]
-- Verdict: ok:podman-registries:<deployed|current>
--   | refused:podman-registries:no-source (exit 1)
--   | could-not-run:podman-registries:no-podman (exit 3)

local args = arg or {}
local root
for i = 1, #args do if args[i] == "--root" then root = args[i + 1] end end
if not root or root == "" then
    local r = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 10000 }
    root = text.trim(r.stdout or "")
end
local PODMAN = env.get("PODMAN") or "podman"
if proc.run{ argv = { PODMAN, "--version" }, timeout_ms = 20000 }.code ~= 0 then
    verdict.emit("could-not-run:podman-registries:no-podman", 3)
end

local base = env.get("XDG_CONFIG_HOME")
if not base or base == "" then base = (env.get("HOME") or "") .. "/.config" end
local CONFIG_DIR = base .. "/containers"
local SOURCE = root .. "/.config/containers/registries.conf"
local TARGET = CONFIG_DIR .. "/registries.conf"

print("[podman-registries] Setting up podman registries configuration...")
local src = fs.exists(SOURCE) and fs.read(SOURCE) or nil
if not src then
    print("ERROR: Source registries.conf not found at " .. SOURCE)
    verdict.emit("refused:podman-registries:no-source", 1)
end
fs.mkdir(CONFIG_DIR)

local outcome
local cur = fs.exists(TARGET) and fs.read(TARGET) or nil
if cur == src then
    print("[podman-registries] already current — no change (no backup written)")
    outcome = "current"
else
    if cur then
        print("[podman-registries] content differs — saving one rollback copy to " .. TARGET .. ".prev")
        fs.write(TARGET .. ".prev", cur)
    end
    fs.write(TARGET, src)
    proc.run{ argv = { "chmod", "644", TARGET }, timeout_ms = 5000 }
    print("[podman-registries] ✓ Deployed registries.conf to " .. TARGET)
    outcome = "deployed"
end

local pruned, kept = 0, 0
for _, name in ipairs(fs.list(CONFIG_DIR) or {}) do
    local n = type(name) == "table" and (name.name or name[1]) or name
    if type(n) == "string" and n:find("^registries%.conf%.backup%.") then
        local p = CONFIG_DIR .. "/" .. n
        if fs.read(p) == src then
            if proc.run{ argv = { "rm", "-f", p }, timeout_ms = 5000 }.code == 0 then pruned = pruned + 1 end
        else
            kept = kept + 1
        end
    end
end
if pruned > 0 or kept > 0 then
    print("[podman-registries] legacy backups: pruned " .. pruned .. " identical, kept " .. kept .. " divergent")
end

print("[podman-registries] Verifying podman configuration...")
local info = proc.run{ argv = { PODMAN, "info", "--format", "{{.RegistriesConf.ShortNameMode}}" }, timeout_ms = 30000 }
local mode = info.code == 0 and text.trim(info.stdout or "") or "unknown"
print("[podman-registries] short-name-mode: " .. (mode ~= "" and mode or "unknown"))
print("[podman-registries] ✓ Setup complete")
verdict.emit("ok:podman-registries:" .. outcome, 0)
