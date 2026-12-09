#!/usr/bin/env bash
# @trace gap:ON-008
# agent-profile.sh — Auto-load user's preferred agent profile from config.
#
# This script exports agent-specific environment variables based on the
# TILLANDSIAS_AGENT value (e.g., "claude", "opencode", "opencode-web").
#
# Usage: source agent-profile.sh
#
# Environment variables set:
#   - AGENT_PROFILE: Name of the active agent profile
#   - AGENT_PREFERENCE: User's selected agent from config
#   - AGENT_SUPPORTS_WEB: "yes" if agent supports web/browser mode
#
# These variables are useful for shell scripts and tools that need to
# adapt behavior based on which coding agent is running.

set -euo pipefail

# Determine agent profile from TILLANDSIAS_AGENT env var
# (set by Tillandsias launcher from config -> container profile)
# Live launchers always set TILLANDSIAS_AGENT. Keep the compatibility fallback
# aligned with deprecated entrypoint.sh for cached images instead of silently
# identifying every unset harness as OpenCode Web.
AGENT_PREFERENCE="${TILLANDSIAS_AGENT:-claude}"

# Export agent preference for downstream tools
export AGENT_PREFERENCE

# Set profile-specific configuration
case "${AGENT_PREFERENCE}" in
    opencode-web)
        # OpenCode Web: browser-based UI, headless HTTP server
        export AGENT_PROFILE="opencode-web"
        export AGENT_SUPPORTS_WEB="yes"
        export AGENT_DISPLAY_NAME="OpenCode Web"
        ;;
    opencode)
        # OpenCode: CLI-first agent with terminal UI
        export AGENT_PROFILE="opencode"
        export AGENT_SUPPORTS_WEB="no"
        export AGENT_DISPLAY_NAME="OpenCode"
        ;;
    claude)
        # Claude: CodeAgent integration for interactive coding
        export AGENT_PROFILE="claude"
        export AGENT_SUPPORTS_WEB="no"
        export AGENT_DISPLAY_NAME="Claude"
        ;;
    codex)
        # Codex: OpenAI's CLI coding agent
        export AGENT_PROFILE="codex"
        export AGENT_SUPPORTS_WEB="no"
        export AGENT_DISPLAY_NAME="Codex"
        ;;
    antigravity)
        # Google Antigravity: Gemini-powered coding agent
        export AGENT_PROFILE="antigravity"
        export AGENT_SUPPORTS_WEB="no"
        export AGENT_DISPLAY_NAME="Antigravity"
        ;;
    *)
        # Unknown agent — fallback to safe default
        export AGENT_PROFILE="unknown"
        export AGENT_SUPPORTS_WEB="no"
        export AGENT_DISPLAY_NAME="Unknown"
        ;;
esac

# Export all agent-related variables so they're available to shell and tools
export AGENT_PROFILE AGENT_SUPPORTS_WEB AGENT_DISPLAY_NAME

# ORDER 1446-qkx4 — skills every project in a forge gets, not only Tillandsias
# checkouts. The image copies the repo's skills/ to /opt/skills, but nothing
# linked them anywhere a harness looks, so a forge on any other project saw
# none of them. Link each GENERIC skill into every harness's USER-level skill
# directory. Never overwrite an entry that is already there (a project or the
# user may own that name), never fail: this file is sourced under set -e.
TILLANDSIAS_FORGE_GENERIC_SKILLS="${TILLANDSIAS_FORGE_GENERIC_SKILLS:-project-discipline start-a-new-project}"
link_forge_generic_skills() {
    local src_root="${TILLANDSIAS_SHARED_SKILLS_ROOT:-/opt/skills}" home="${HOME:-/home/forge}" skill dir
    for skill in $TILLANDSIAS_FORGE_GENERIC_SKILLS; do
        [ -f "$src_root/$skill/SKILL.md" ] || continue
        # 1743-h9rz: OpenCode's global skill directory is skills/ (plural), per
        # opencode.ai/docs/skills; the singular skill/ was never searched.
        for dir in "$home/.claude/skills" "$home/.codex/skills" "$home/.gemini/skills" "$home/.config/opencode/skills"; do
            [ -e "$dir/$skill" ] || [ -L "$dir/$skill" ] && continue
            mkdir -p "$dir" 2>/dev/null && ln -s "$src_root/$skill" "$dir/$skill" 2>/dev/null
        done
    done
    return 0
}
link_forge_generic_skills || true

# ORDER 1724-kcj4 — guidance every forge agent receives, whatever the project.
# The startup-context addendum reaches only Tillandsias checkouts, and only
# OpenCode is pointed at .forge-startup-context.md (1725-23q0), so guidance
# there never reached a Claude or Codex agent elsewhere. ONE file, linked as
# each harness's USER-level instructions, which every harness loads beneath a
# project's own CLAUDE.md / AGENTS.md. Never overwrite a file already there.
# ORDER 2711-iykj — media awareness. Before the guidance is linked, render it
# with one `media:` line per media tool the capability record lists (the tray
# passes the record as TILLANDSIAS_CAPABILITY_JSON at launch). The rendered
# copy becomes TILLANDSIAS_FORGE_GUIDANCE, so the links below, and copilot's
# instructions, point at it; `tellme about media` reads media-capabilities.txt
# beside it. No record, no plan binary or a failed render leaves the shipped
# guidance in place. Never fails: this file is sourced under set -e.
TILLANDSIAS_FORGE_GUIDANCE_DIR="${TILLANDSIAS_FORGE_GUIDANCE_DIR:-${HOME:-/home/forge}/.cache/tillandsias/forge-guidance}"
export TILLANDSIAS_FORGE_GUIDANCE_DIR
render_forge_media_guidance() {
    local overlay="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-${HOME:-/home/forge}/.config-overlay}"
    local out="$TILLANDSIAS_FORGE_GUIDANCE_DIR" plan="${TILLANDSIAS_FORGE_PLAN_BIN:-tillandsias-plan}"
    [ -f "$overlay/mcp/forge-media-guidance.lua" ] || return 0
    command -v "$plan" >/dev/null 2>&1 || return 0
    mkdir -p "$out" 2>/dev/null || return 0
    # The Lua runner confines fs.* to a root; HOME holds both the overlay and
    # the output in a forge, so it is the root (an overlay outside HOME just
    # fails the render, and the shipped guidance stays).
    TILLANDSIAS_REPO_ROOT="${HOME:-/home/forge}" FORGE_MEDIA_OUT="$out" FORGE_MEDIA_OVERLAY="$overlay" \
        "$plan" script run "$overlay/mcp/forge-media-guidance.lua" >/dev/null 2>&1 || return 0
    [ -s "$out/forge-agent-guidance.md" ] || return 0
    TILLANDSIAS_FORGE_GUIDANCE="$out/forge-agent-guidance.md"
    export TILLANDSIAS_FORGE_GUIDANCE
    return 0
}
render_forge_media_guidance || true

link_forge_agent_guidance() {
    local src="${TILLANDSIAS_FORGE_GUIDANCE:-${HOME:-/home/forge}/.config-overlay/mcp/forge-agent-guidance.md}"
    local home="${HOME:-/home/forge}" target
    [ -f "$src" ] || return 0
    for target in "$home/.claude/CLAUDE.md" "$home/.codex/AGENTS.md" "$home/.gemini/GEMINI.md" "$home/.config/opencode/AGENTS.md"; do
        # 2711-iykj: a link THIS function made to the other guidance copy
        # (shipped vs media-rendered) is re-pointed; anything else is kept.
        if [ -L "$target" ] && [ "$(readlink "$target")" != "$src" ]; then
            case "$(readlink "$target")" in
                "${HOME:-/home/forge}/.config-overlay/mcp/forge-agent-guidance.md" | "$TILLANDSIAS_FORGE_GUIDANCE_DIR/forge-agent-guidance.md")
                    rm -f "$target" ;;
            esac
        fi
        [ -e "$target" ] || [ -L "$target" ] && continue
        mkdir -p "${target%/*}" 2>/dev/null && ln -s "$src" "$target" 2>/dev/null
    done
    return 0
}
link_forge_agent_guidance || true

# Log agent profile activation (optional, useful for debugging)
if [ "${TRACE_LIFECYCLE:-0}" = "1" ]; then
    echo "[agent-profile] loaded: AGENT_PREFERENCE=${AGENT_PREFERENCE} AGENT_PROFILE=${AGENT_PROFILE}" >&2
fi
