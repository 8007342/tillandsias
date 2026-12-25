#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:secrets-management, spec:podman-secrets-integration, spec:secret-rotation, order:2615-vddv
-- @env TILLANDSIAS_PODMAN TILLANDSIAS_PODMAN_ARGS XDG_RUNTIME_DIR
--
-- cleanup-secrets.lua — remove every ephemeral podman secret Tillandsias
-- creates. Port of scripts/cleanup-secrets.sh (shell-to-lua debt).
--
-- Called at graceful shutdown, or by hand after a CTRL-C / SIGKILL left
-- stragglers: the tray normally drains per-container AppRole tokens and Agent
-- SecretIDs through its in-process revocation registries, but a killed tray
-- cannot.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/cleanup-secrets.lua [-- --help]
--
-- Podman: TILLANDSIAS_PODMAN (default `podman`) plus TILLANDSIAS_PODMAN_ARGS
-- (e.g. --root/--runroot for a hermetic store), the convention
-- scripts/lua/verify-image-usable.lua uses. The .sh resolved podman through
-- scripts/common.sh (its host wrapper and litmus routing); the door has
-- neither, so a remote or storage-override host passes them here instead.
--
-- Exit: 0 all removed or already absent | 1 a removal failed, or podman
-- did not answer (the .sh's require_podman) | 2 an unknown argument.
--
-- GRAMMAR ok:cleanup-secrets:<removed> removed | violation:cleanup-secrets:<n> failed
--         | could-not-run:cleanup-secrets:<why> | refused:cleanup-secrets:usage

-- The registry (spec:podman-secrets-integration Secret Names Registry). The
-- stale tillandsias-github-token stays listed: no current Tillandsias creates
-- it (the keyring-backed secret was removed in v0.3), but drift protection
-- must still see the canonical entry and shutdown stays idempotent for old
-- installs.
local SECRETS = {
    "tillandsias-ca-cert",
    "tillandsias-ca-key",
    "tillandsias-github-token",
    "tillandsias-vault-unseal",
    "tillandsias-vault-tls-cert",
    "tillandsias-vault-tls-key",
    "tillandsias-vault-tls-ca",
}
-- Per-container leftovers walked from `podman secret ls` (spec:tillandsias-vault),
-- direct tokens and Agent AppRole SecretIDs. Globs whose only wildcard is the
-- trailing `*`, matched as a prefix (the .sh case arms).
local LEFTOVER_GLOBS = { "tillandsias-vault-token-*", "tillandsias-vault-approle-*" }

local function say(msg) out.line("[cleanup-secrets] " .. msg) end

for _, a in ipairs(arg) do
    if a == "--help" or a == "-h" then
        out.line("Usage: tillandsias-plan script run scripts/lua/cleanup-secrets.lua")
        out.line("")
        out.line("Remove all ephemeral podman secrets created by Tillandsias.")
        out.line("")
        out.line("Options:")
        out.line("  --help   Show this message")
        verdict.ok("cleanup-secrets", "help")
    end
    say("Unknown argument: " .. a .. " (try --help)")
    verdict.emit("refused:cleanup-secrets:usage", 2)
end

local podman = env.get("TILLANDSIAS_PODMAN") or ""
if podman == "" then podman = "podman" end
local extra = {}
for a in (env.get("TILLANDSIAS_PODMAN_ARGS") or ""):gmatch("%S+") do extra[#extra + 1] = a end
local function pod(...)
    local argv = { podman }
    for _, a in ipairs(extra) do argv[#argv + 1] = a end
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    return proc.run{ argv = argv, timeout_ms = 60000 }
end

local v = pod("--version")
if v.code ~= 0 then
    verdict.emit("could-not-run:cleanup-secrets:podman '" .. podman .. "' did not answer --version (rc="
        .. tostring(v.code) .. "): " .. text.trim((v.stderr or ""):match("[^\n]*") or ""), 1)
end

say("Removing ephemeral podman secrets...")
local list = pod("secret", "ls", "--format", "{{.Name}}")
for name in (list.stdout or ""):gmatch("[^\n]+") do
    for _, g in ipairs(LEFTOVER_GLOBS) do
        local p = g:sub(1, -2)
        if name:sub(1, #p) == p then SECRETS[#SECRETS + 1] = name; break end
    end
end

local removed, failed = 0, 0
for _, s in ipairs(SECRETS) do
    if pod("secret", "inspect", s).code == 0 then
        if pod("secret", "rm", s).code == 0 then
            say("  Removed secret: " .. s)
            removed = removed + 1
        else
            say("Failed to remove secret: " .. s)
            failed = failed + 1
        end
    else
        say("  Secret not found (already removed): " .. s)
    end
end

if failed == 0 then
    say("All secrets cleaned up successfully (" .. removed .. " removed)")
    verdict.ok("cleanup-secrets", removed .. " removed")
end
say("Failed to remove " .. failed .. " secret(s)")
verdict.emit("violation:cleanup-secrets:" .. failed .. " failed", 1)
