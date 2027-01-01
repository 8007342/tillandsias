#!/usr/bin/env bash
# Tillandsias Uninstaller
# @trace spec:app-lifecycle
# freshness: auditor=windows-yolanda-opus5-20260818t1119z date=2026-08-18 verdict=updated scope=standing FRESHNESS audit (top unstamped, seed=20260818). Still MEANINGFUL and USEFUL, and its destructive paths are SOUND (804-bpke seams keep the macOS arm testable without deleting a real binary; 804-wfcu documents the userdel -r overlap). NOT COMPLETE, and that is what was fixed: install.sh appends a MARKED PATH block to ~/.profile and ~/.bashrc, adds ~/.zprofile and ~/.zshrc under zsh, and writes ~/.config/fish/conf.d/tillandsias.fish outright — and this script removed none of them, so every uninstall left the shells exporting a PATH entry for a directory it had just deleted. The markers existed only for install-side idempotency and nothing ever used them for removal. Symmetric removal added with scripts/test-uninstall-path-block.sh 5/5. Cache coverage re-checked against this cycle's new capabilities.json artifact: already covered by CACHE_DIR under --wipe, no change needed.
set -euo pipefail

# Seams, for the fixture only (804-bpke). Both default to the shipped values, so
# a real uninstall is unchanged. They exist because this script removes paths
# OUTSIDE $HOME (/usr/local/bin) and branches on uname, so a test that could not
# redirect those two things would have to either skip the macOS arm or delete a
# real installed binary to run.
#
# 1181-bkem: TILLANDSIAS_RESET_KEEP_MODELS=1 is an opt-in, per-run environment
# flag. With --wipe, it spares $CACHE_DIR/models (the downloaded model cache)
# instead of deleting it with the rest of the cache; unset, --wipe is unchanged
# from before this flag existed. It never widens what --wipe alone would not
# already remove, and it is a documented no-op without --wipe.
_uname_s="${TILLANDSIAS_UNINSTALL_FAKE_UNAME:-$(uname -s)}"

# 1401-p3k7: a faked uname means a fixture is running, and a fixture that fakes
# HOME still reaches the two things HOME does not redirect: the absolute
# /Applications sweep and the tray stop. Measured on a Mac 2026-09-26: a
# pre-build litmus run deleted /Applications/Tillandsias.app. So refuse, before
# anything runs, unless BOTH seams point somewhere else. A real uninstall never
# sets the fake uname and is unaffected.
if [[ -n "${TILLANDSIAS_UNINSTALL_FAKE_UNAME:-}" ]] \
    && { [[ -z "${TILLANDSIAS_UNINSTALL_APPS_DIR:-}" ]] || [[ -z "${TILLANDSIAS_UNINSTALL_TRAY_PROC:-}" ]]; }; then
    echo "refused:uninstall:fake-uname-without-sandbox-seams (1401-p3k7)" >&2
    echo "  set TILLANDSIAS_UNINSTALL_APPS_DIR to a scratch dir and" >&2
    echo "  TILLANDSIAS_UNINSTALL_TRAY_PROC to a nonce name, or this run would" >&2
    echo "  delete the real /Applications/Tillandsias.app and stop the real tray." >&2
    exit 3
fi

IS_MACOS=false
if [[ "$_uname_s" == "Darwin" ]]; then
    IS_MACOS=true
    INSTALL_DIR="${TILLANDSIAS_UNINSTALL_INSTALL_DIR:-/usr/local/bin}"
    LIB_DIR="$HOME/Library/Application Support/tillandsias/lib"
    DATA_DIR="$HOME/Library/Application Support/tillandsias"
    CONFIG_DIR="$HOME/Library/Application Support/tillandsias"
    LOG_DIR="$HOME/Library/Logs/tillandsias"
    CACHE_DIR="$HOME/Library/Caches/tillandsias"
else
    INSTALL_DIR="$HOME/.local/bin"
    LIB_DIR="$HOME/.local/lib/tillandsias"
    DATA_DIR="$HOME/.local/share/tillandsias"
    CONFIG_DIR="$HOME/.config/tillandsias"
    LOG_DIR="$HOME/.local/state/tillandsias"
    CACHE_DIR="$HOME/.cache/tillandsias"
fi

SERVICE_USER="tillandsias"
SERVICE_GROUP="tillandsias"
SERVICE_HOME="/var/lib/tillandsias"
SYSTEMD_USER_UNIT_DIR="/etc/systemd/user"
SYSUSERS_DIR="/etc/sysusers.d"
TMPFILES_DIR="/etc/tmpfiles.d"
IS_ROOT=false
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    IS_ROOT=true
fi

WIPE=false
ASSUME_YES=false
# 1437-evzi: both flags, in any order. $1 alone used to be read for --wipe, so
# a second flag could never have been parsed. Unknown arguments are ignored as
# before. --yes is deliberately not advertised in the normal output (see the
# confirmation block below).
for _arg in "$@"; do
    case "$_arg" in
        --wipe) WIPE=true ;;
        --yes) ASSUME_YES=true ;;
    esac
done

# 1437-evzi seam: where the confirmation answer is read from. Default is the
# controlling terminal, because this script is often run as `curl ... | bash`
# and stdin is then the script, not the user. A fixture points it at a file. The
# seam only chooses WHERE the answer comes from; it can never answer for the
# user, so it cannot skip the confirmation (a path with no readable answer
# source refuses, exactly like a missing terminal).
CONFIRM_TTY="${TILLANDSIAS_UNINSTALL_TTY:-/dev/tty}"
# 1181-bkem: opt-in, per-run, never the default. See the seams comment above.
KEEP_MODELS=false
[[ "${TILLANDSIAS_RESET_KEEP_MODELS:-}" == "1" ]] && KEEP_MODELS=true

echo ""
echo "  Tillandsias Uninstaller"
echo "  ======================"
echo ""
# ── 1437-evzi: the destructive warning, BEFORE the listing ─────
# Operator ruling 2026-10-08, verbatim: "a destructive approval on uninstall,
# particularly since the vault getting destroyed means even on reinstall a user
# would need to re-login, so on uninstall a big detailed prompt is acceptable.
# Make sure it has big shiny red signs to make sure that this is a destructive
# step and cannot be undone, although it is intended during uninstall."
# Colour only when stdout is a terminal (and NO_COLOR is unset); the words are
# identical either way. Right edges are left open on purpose: a padded box
# misaligns on wide glyphs (the warning sign), a left bar never does.
_red="" _rst=""
# Colour: on when stdout is a terminal or CLICOLOR_FORCE is non-empty and not 0;
# NO_COLOR (any value) wins over both.
if [ -z "${NO_COLOR:-}" ] && { [ -t 1 ] || { [ -n "${CLICOLOR_FORCE:-}" ] && [ "${CLICOLOR_FORCE}" != "0" ]; }; }; then
    _red=$'\033[1;31m'
    _rst=$'\033[0m'
fi
_cols="$(tput cols 2>/dev/null || true)"
[[ "$_cols" =~ ^[0-9]+$ ]] || _cols=80
[ "$_cols" -gt 100 ] && _cols=100
[ "$_cols" -lt 50 ] && _cols=50
_bar=""
_i=0
while [ "$_i" -lt $((_cols - 4)) ]; do _bar="${_bar}█"; _i=$((_i + 1)); done
_wline() { printf '%s\n' "  ${_red}██  $1${_rst}"; }
echo ""
printf '%s\n' "  ${_red}${_bar}${_rst}"
_wline ""
_wline "⚠  ⚠  ⚠   DESTRUCTIVE STEP — THIS CANNOT BE UNDONE   ⚠  ⚠  ⚠"
_wline ""
_wline "This permanently deletes Tillandsias, your Vault, and every"
_wline "sign-in kept in it (GitHub and your model providers)."
_wline ""
_wline "THIS CANNOT BE UNDONE."
_wline "Even if you reinstall later, you will have to sign in again."
_wline "Your project files are NOT touched."
_wline ""
printf '%s\n' "  ${_red}${_bar}${_rst}"
echo ""

# ── Show what will be removed ──────────────────────────────────
echo "  Tillandsias will remove the following:"
echo ""
[ -f "$INSTALL_DIR/tillandsias" ] && echo "    - $INSTALL_DIR/tillandsias (app binary)"
[ -f "$INSTALL_DIR/tillandsias-uninstall" ] && echo "    - $INSTALL_DIR/tillandsias-uninstall (uninstaller)"
[ -d "$LIB_DIR" ] && echo "    - $LIB_DIR/ (libraries)"
# 804-bpke: on macOS DATA_DIR is the VM home and is preserved without --wipe,
# so it must not be listed as "will be removed" on that path — the preamble is
# the only warning the user gets (the up-front confirmation below asks once, 1437-evzi).
if [[ "$IS_MACOS" == true && "$WIPE" != true ]]; then
    [ -d "$LOG_DIR" ] && echo "    - $LOG_DIR/ (logs)"
else
    [ -d "$DATA_DIR" ] && echo "    - $DATA_DIR/ (app data, including the VM image)"
    [ -d "$CONFIG_DIR" ] && echo "    - $CONFIG_DIR/ (settings)"
    [ -d "$LOG_DIR" ] && echo "    - $LOG_DIR/ (logs)"
fi
if [[ "$IS_ROOT" == true ]]; then
    [ -f "$SYSTEMD_USER_UNIT_DIR/tillandsias.service" ] && echo "    - $SYSTEMD_USER_UNIT_DIR/tillandsias.service (systemd user service)"
    [ -f "$SYSUSERS_DIR/tillandsias.conf" ] && echo "    - $SYSUSERS_DIR/tillandsias.conf (service account sysusers entry)"
    [ -f "$TMPFILES_DIR/tillandsias.conf" ] && echo "    - $TMPFILES_DIR/tillandsias.conf (service account tmpfiles entry)"
    # 804-wfcu: name the EXPENSIVE thing, not just the directory. Under the
    # packaged service account the headless resolves its model cache from its
    # process HOME (main.rs:4013), so the weights live at
    # $SERVICE_HOME/.cache/tillandsias/models and go with the home below. The
    # macOS half of this defect (804-bpke) measured 11.83 GiB reported as
    # "preserved"; the Linux half is the same sentence over a different
    # directory. Size it so the operator sees what they are about to lose.
    if [ -d "$SERVICE_HOME" ]; then
        _svc_models="$SERVICE_HOME/.cache/tillandsias/models"
        if [ -d "$_svc_models" ]; then
            _svc_models_size="$(du -sh "$_svc_models" 2>/dev/null | cut -f1)"
            echo "    - $SERVICE_HOME/ (service account home/state, INCLUDING the model cache: ${_svc_models_size:-unknown})"
        else
            echo "    - $SERVICE_HOME/ (service account home/state)"
        fi
    fi
    [ -f "/usr/local/bin/tillandsias" ] && echo "    - /usr/local/bin/tillandsias (system binary)"
fi
if [[ "$WIPE" == true ]]; then
    [ -d "$CACHE_DIR" ] && echo "    - $CACHE_DIR/ (cache)"
    echo "    - tillandsias-forge:* container images"
    echo "    - tillandsias-web:* container images"
fi
# 3120-mmn5: the forge swap service is root-owned and only the binary knows its
# files (swap_cmd::removal_paths), so the binary is asked and no path is listed
# here. Any answer but a plain "no" counts as installed. An older binary without
# the verb refuses it and answers nothing.
SWAP_BIN=""
if [[ "$IS_MACOS" != true ]]; then
    if [ -x "$INSTALL_DIR/tillandsias" ]; then
        SWAP_BIN="$INSTALL_DIR/tillandsias"
    elif [[ "$IS_ROOT" == true && -x /usr/local/bin/tillandsias ]]; then
        SWAP_BIN=/usr/local/bin/tillandsias
    fi
fi
SWAP_INSTALLED=false
if [ -n "$SWAP_BIN" ]; then
    case "$("$SWAP_BIN" --swap status </dev/null 2>/dev/null || true)" in
        *"swap-status:installed=no"*) ;;
        *"swap-status:installed="*) SWAP_INSTALLED=true ;;
    esac
fi
[[ "$SWAP_INSTALLED" == true ]] && echo "    - the forge swap service (system files; this needs administrator rights)"
echo "    - the Tillandsias Preview CA (localhost only) from your browsers' trust stores"
echo ""
echo "  Your project files will NOT be touched."
echo ""

# ── 1437-evzi: ask ONCE, before anything is removed or stopped ──
# Default is NO. The answer is read from the terminal (CONFIRM_TTY), never from
# stdin, so `curl ... | bash` can ask. No readable terminal and no --yes means
# refuse with nothing touched: a destructive step must never run unasked.
if [[ "$ASSUME_YES" != true ]]; then
    if { : < "$CONFIRM_TTY"; } 2>/dev/null; then
        printf '%s' "  Type \"delete\" to uninstall, or press Enter to cancel: "
        _answer=""
        IFS= read -r _answer < "$CONFIRM_TTY" || _answer=""
        echo ""
        _answer="$(tr "[:upper:]" "[:lower:]" <<<"$_answer")"
        _answer="${_answer//[[:space:]]/}"
        if [[ "$_answer" != "delete" ]]; then
            echo "  Uninstall cancelled. Nothing was removed."
            exit 1
        fi
    else
        echo "  Uninstall refused: no terminal is available to ask for confirmation. Nothing was removed." >&2
        echo "  Run it from a terminal, or add --yes to confirm in a script." >&2
        exit 1
    fi
fi

# ── 1761-bvyn: take the preview CA out of the browser trust stores ──
# While the binary still exists: it knows the stores it added the
# localhost-only preview CA to (~/.pki/nssdb, Chromium-family Flatpaks,
# Firefox profiles) and removes it from each. Never fatal to the uninstall.
if [ -x "$INSTALL_DIR/tillandsias" ]; then
    "$INSTALL_DIR/tillandsias" --internal-remove-preview-trust \
        || echo "  Note: the Tillandsias Preview CA could not be removed from every browser trust store (see the line above)."
fi

# ── 3120-mmn5: remove the forge swap service ──────────────────
# While the binary still exists. --if-idle refuses while a forge is using swap.
# If this does not succeed the rest goes on, and the binary is KEPT: it holds
# the only list of what to remove, so the command in the report still works.
SWAP_REMAINS=false
SWAP_WHY=""
SWAP_IDLE_FLAG=" --if-idle"
if [[ "$SWAP_INSTALLED" == true ]]; then
    if ! _swap_out="$("$SWAP_BIN" --swap off --if-idle </dev/null)"; then
        SWAP_REMAINS=true
        case "$_swap_out" in
            *"refused:swap-off:in-use"*) SWAP_WHY="A running forge is using it." ;;
            *"unknown-argument:--if-idle"*) SWAP_IDLE_FLAG="" ;;
            *) SWAP_WHY="It needs administrator rights, or it could not be removed." ;;
        esac
    fi
fi
# rm -f for a binary, except the one the swap service still needs.
remove_binary() { [[ "$SWAP_REMAINS" == true && "$1" == "$SWAP_BIN" ]] || rm -f "$1"; }

# ── Remove binaries ───────────────────────────────────────────
remove_binary "$INSTALL_DIR/tillandsias"
rm -f "$INSTALL_DIR/tillandsias-uninstall"

# ── Remove bundled libraries ──────────────────────────────────
rm -rf "$LIB_DIR"

# ── Remove bundled data (flake, scripts, images) ──────────────
# Order 804-bpke. On LINUX the six directories above are six distinct XDG
# paths, and DATA_DIR really is bundled data (flake, scripts, images) — cheap
# to reinstall, correct to remove unconditionally. On macOS THREE OF THEM
# COLLAPSE ONTO ONE PATH: LIB_DIR is a subdirectory of DATA_DIR, CONFIG_DIR is
# byte-identical to it, and the same directory is where the VM lives —
# vz.rs's image_root, holding rootfs.img. So this one line, written for the
# Linux meaning, deleted the entire VM.
#
# Measured on a macOS dev host 2026-08-17: DATA_DIR 11.83 GiB actual
# (rootfs.img 11.33 GiB actual / 250 GiB apparent, sparse), against a
# CACHE_DIR of 8 KB. The script then printed "Cache preserved. Use --wipe to
# remove everything." — so the default path destroyed ~11.8 GiB and reported
# preservation, while opting in to "remove everything" added 8 KB. Re-creating
# it costs a ~2.47 GB mandatory re-download (ollama engine payload + model +
# Fedora base) before the guest can serve a token again.
#
# The default therefore preserves the VM on macOS and --wipe removes it, which
# is what the closing message has always promised. Linux behaviour is
# unchanged: there DATA_DIR holds no VM.
if [[ "$IS_MACOS" == true && "$WIPE" != true ]]; then
    echo "  Preserving the VM image in $DATA_DIR (use --wipe to remove it)."
else
    rm -rf "$DATA_DIR"
fi

# ── Remove settings ───────────────────────────────────────────
# On macOS CONFIG_DIR == DATA_DIR, so removing it unconditionally would undo
# the preservation above. Same guard, same reason.
if [[ "$IS_MACOS" == true && "$WIPE" != true ]]; then
    :
else
    rm -rf "$CONFIG_DIR"
fi

# ── Remove logs ───────────────────────────────────────────────
rm -rf "$LOG_DIR"

# ── Remove the shell PATH integration install.sh added ────────
#
# FRESHNESS AUDIT 2026-08-18 (order 372 class): install.sh appends a marked
# PATH block to ~/.profile and ~/.bashrc, adds ~/.zprofile and ~/.zshrc under
# zsh, and WRITES A WHOLE FILE at ~/.config/fish/conf.d/tillandsias.fish. This
# script removed none of them, so an uninstall left every shell still exporting
# a PATH entry for a directory it had just deleted, plus an orphan fish config.
#
# The markers exist precisely so the block can be found again — install.sh uses
# them for idempotency (it returns early when BEGIN is present) and nothing
# ever used them for removal. An installer that leaves a marker and an
# uninstaller that ignores it is a half-finished handshake, not a design.
#
# The strings MUST match install.sh's PATH_MARKER_BEGIN/END byte for byte.
PATH_MARKER_BEGIN="# >>> tillandsias PATH >>>"
PATH_MARKER_END="# <<< tillandsias PATH <<<"

# awk, not sed -i: this edits USER dotfiles that predate us and will outlive
# us, and `sed -i` on macOS takes a mandatory backup suffix that GNU sed does
# not, so the portable spelling is a temp file we control. Only the marked span
# is dropped; every other line is copied through byte for byte.
strip_path_block() {
    _spb_file="$1"
    [ -f "$_spb_file" ] || return 0
    grep -F "$PATH_MARKER_BEGIN" "$_spb_file" >/dev/null 2>&1 || return 0

    _spb_tmp="$_spb_file.tillandsias-uninstall.$$"
    if awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" '
        index($0, b) == 1 { skip = 1; next }
        skip && index($0, e) == 1 { skip = 0; next }
        !skip { print }
    ' "$_spb_file" > "$_spb_tmp" 2>/dev/null; then
        # Preserve the original mode: a dotfile that comes back 0644 when it was
        # 0600 is a quiet permission downgrade on a file we were only editing.
        if command -v chmod >/dev/null 2>&1; then
            chmod --reference="$_spb_file" "$_spb_tmp" 2>/dev/null || true
        fi
        mv "$_spb_tmp" "$_spb_file"
        echo "  Removed PATH block from $_spb_file"
    else
        # NEVER leave a truncated dotfile behind. A failed rewrite must leave
        # the user's shell config exactly as it was.
        rm -f "$_spb_tmp"
        echo "  WARNING: could not edit $_spb_file; its PATH block was left in place" >&2
    fi
}

for _profile in "$HOME/.profile" "$HOME/.bashrc" "$HOME/.zprofile" "$HOME/.zshrc"; do
    strip_path_block "$_profile"
done

# The fish block lives in a file install.sh created outright, so removing the
# whole file is correct — but only if it is OURS. A user who put their own
# lines in it keeps the file and loses just the block.
FISH_CONF="$HOME/.config/fish/conf.d/tillandsias.fish"
if [ -f "$FISH_CONF" ]; then
    if [ -n "$(awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" '
        index($0, b) == 1 { skip = 1; next }
        skip && index($0, e) == 1 { skip = 0; next }
        !skip && NF { print }
    ' "$FISH_CONF" 2>/dev/null)" ]; then
        strip_path_block "$FISH_CONF"
    else
        rm -f "$FISH_CONF"
        echo "  Removed $FISH_CONF"
    fi
fi

# ── Remove service account runtime ────────────────────────────
if [[ "$IS_ROOT" == true ]]; then
    if command -v runuser >/dev/null 2>&1; then
        SERVICE_UID="$(id -u "$SERVICE_USER" 2>/dev/null || echo "")"
        if [[ -n "$SERVICE_UID" ]]; then
            runuser -u "$SERVICE_USER" -- env HOME="$SERVICE_HOME" XDG_RUNTIME_DIR="/run/user/$SERVICE_UID" \
                systemctl --user disable --now tillandsias.service podman.socket 2>/dev/null || true
        fi
    fi
    loginctl disable-linger "$SERVICE_USER" 2>/dev/null || true
fi

# ── Remove service-account unit files and policy ──────────────
if [[ "$IS_ROOT" == true ]]; then
    rm -f "$SYSTEMD_USER_UNIT_DIR/tillandsias.service"
    rm -f "$SYSUSERS_DIR/tillandsias.conf"
    rm -f "$TMPFILES_DIR/tillandsias.conf"
fi

# ── Linux desktop cleanup ─────────────────────────────────────
rm -f "$HOME/.local/share/applications/tillandsias.desktop"
# ORDER 591-icon: the SCALABLE svg is what the tray now writes (the three
# png paths below were removed here for months while nothing created them —
# the remove side existed and the install side did not). Keep all four: the
# pngs are harmless no-ops on a fresh install and matter on an upgraded one.
rm -f "$HOME/.local/share/icons/hicolor/scalable/apps/tillandsias.svg"
rm -f "$HOME/.local/share/icons/hicolor/32x32/apps/tillandsias.png"
rm -f "$HOME/.local/share/icons/hicolor/128x128/apps/tillandsias.png"
rm -f "$HOME/.local/share/icons/hicolor/256x256/apps/tillandsias.png"
rm -f "$HOME/.config/autostart/tillandsias.desktop"
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true

# ── macOS desktop cleanup ─────────────────────────────────────
# Stop the tray FIRST. install-macos.sh already does this before it replaces
# the bundle; the uninstaller did not, so `uninstall` left the tray running
# from a bundle that no longer exists — menu bar icon still there, still
# OWNING THE VM, surviving until logout, on a machine the user believes they
# have uninstalled from. Verified live on tlatoanis-macbook-air 2026-08-30:
# pid alive 12m after a "complete" uninstall with its bundle deleted.
# Same two-stage stop as the installer, and the same tolerance of absence.
#
# ── ORDER 1231-cbie: THE GUARD THIS HEADING ALREADY CLAIMED ──────────────────
#
# This block sat at COLUMN 0 under a "macOS desktop cleanup" heading, four lines
# after an unconditional LINUX cleanup block — so the heading read as scope and
# was not one. It ran on EVERY platform, and uninstall.sh is a SHIPPED RELEASE
# ARTIFACT (release.yml installs it and asserts it is present), so the reach was
# every machine that installs a release and later uninstalls.
#
# WHY THAT MATTERED ON LINUX SPECIFICALLY: there is no `tillandsias-tray`
# process here. The launcher is `tillandsias`. So every match `-f` could produce
# on a Linux host was a FALSE one — an editor, a grep, a CI shell, or the agent
# command running the uninstall — and the ladder then sent it SIGTERM and
# SIGKILL. scripts/e2e-preflight.sh condemns this exact form by name, with a
# measurement: its own first draft "reported PRESENT against its own invoking
# shell". That warning never travelled the two files to here.
#
# THE MATCHER IS NOW `-x`, MEASURED ON DARWIN 2026-09-17 (1231-cbie, second
# half). `-f` matches a COMMAND LINE, so it killed anything merely mentioning
# the string; `-x` matches the EXECUTABLE NAME exactly.
#
# The three facts a Linux host could not establish, each measured here:
#   1. CFBundleExecutable is `tillandsias-tray` and CFBundleName is
#      `Tillandsias`, so they DIFFER — a matcher keyed on the bundle name
#      would have matched nothing at all.
#   2. `tillandsias-tray` is exactly 16 characters, historically MAXCOMLEN on
#      BSD, so `-x` was not obviously safe. It is: `ps -o comm=` reports the
#      full path untruncated and `pgrep -x tillandsias-tray` matches it.
#   3. The collateral damage is real and `-x` removes it. With a live decoy
#      named `tillandsias-tray` and an innocent `tail -f .../tillandsias-tray.log`
#      running alongside, `pgrep -f` returned BOTH pids and `pgrep -x` returned
#      only the decoy. Under the old form that `tail` got SIGTERM then SIGKILL.
#
# THE TWO-STAGE STOP IS DELIBERATELY KEPT, not collapsed: a tray was observed
# alive 12m after a "complete" uninstall, and the sweeps fixture pins the
# stop's existence for that reason. Only the matcher narrowed.
#
# 1401-p3k7: the process name is a seam (default the real one) so a fixture
# reaches this branch with a nonce name instead of stopping a live tray.
if [[ "$IS_MACOS" == true ]]; then
    _tray="${TILLANDSIAS_UNINSTALL_TRAY_PROC:-tillandsias-tray}"
    if pgrep -x "$_tray" >/dev/null 2>&1; then
        pkill -TERM -x "$_tray" 2>/dev/null || true
        sleep 1
        pkill -KILL -x "$_tray" 2>/dev/null || true
    fi
fi

# BOTH candidate install dirs, in the installer's own precedence order.
# install-macos.sh prefers /Applications and falls back to
# $HOME/Applications only when /Applications is not writable — so the
# DEFAULT target on an admin account (most personal Macs) was the one this
# block used to miss entirely. It removed the LaunchAgent below either way,
# leaving the worst possible state: the app still installed, and the thing
# that launches it gone, with the uninstaller reporting success.
#
# The `.bak` sibling goes with it. install-macos.sh moves any existing app
# aside to `Tillandsias.app.bak` before extracting; nothing ever reads it
# back (there is no rollback path) and nothing removes it on success, so it
# outlives the install it was taken from. Uninstalling must not leave a
# 30 MB copy of a removed application behind.
#
# 1401-p3k7: the system dir is a seam (default /Applications). Every fixture
# that ran this script faked HOME but not this ABSOLUTE path, so each Mac gate
# and pre-build litmus run deleted the operator's installed app.
for _app_dir in "${TILLANDSIAS_UNINSTALL_APPS_DIR:-/Applications}" "$HOME/Applications"; do
    rm -rf "$_app_dir/Tillandsias.app" "$_app_dir/Tillandsias.app.bak"
done
rm -f "$HOME/Library/LaunchAgents/com.tillandsias.tray.plist"

SERVICE_HOME_REMOVED=false
SERVICE_MODELS_NOT_SPARED=false
if [[ "$IS_ROOT" == true ]]; then
    remove_binary /usr/local/bin/tillandsias
    rm -f /usr/local/bin/tillandsias-uninstall
    # 804-wfcu. `userdel -r` removes the account's HOME, and `rm -rf` finishes
    # the job, so both of these take $SERVICE_HOME/.cache/tillandsias/models
    # with them — the packaged service account's weights. That is defensible on
    # an uninstall; claiming afterwards that the cache was preserved is not.
    # Record what happened so the closing message can tell the truth.
    [ -d "$SERVICE_HOME" ] && SERVICE_HOME_REMOVED=true
    # 1181-bkem: this script never moves or chowns files out of a root-owned
    # service home on the invoking user's word, so under the flag we do not
    # try to spare this copy — we only say, truthfully, that it is not spared.
    if [[ "$KEEP_MODELS" == true && -d "$SERVICE_HOME/.cache/tillandsias/models" ]]; then
        SERVICE_MODELS_NOT_SPARED=true
    fi
    userdel -r "$SERVICE_USER" 2>/dev/null || true
    groupdel "$SERVICE_GROUP" 2>/dev/null || true
    rm -rf "$SERVICE_HOME"
    if [[ "$SERVICE_MODELS_NOT_SPARED" == true ]]; then
        echo "keep-models: $SERVICE_HOME/.cache/tillandsias/models is NOT spared by this script (service account home; not touched with reduced privilege)"
    fi
fi

if [[ "$WIPE" == true ]]; then
    # Remove cache (container images, opencode, openspec, secrets). 1181-bkem:
    # under the flag, spare $CACHE_DIR/models and remove everything else
    # directly under $CACHE_DIR instead of the whole tree, and say so — a run
    # that kept models must not be able to read back as a clean room by
    # accident.
    if [[ "$KEEP_MODELS" == true && -d "$CACHE_DIR/models" ]]; then
        _models_size="$(du -sh "$CACHE_DIR/models" 2>/dev/null | cut -f1)"
        find "$CACHE_DIR" -mindepth 1 -maxdepth 1 ! -name models -exec rm -rf {} +
        echo "keep-models: spared $CACHE_DIR/models (${_models_size:-unknown})"
    else
        rm -rf "$CACHE_DIR"
    fi

    # Remove all versioned forge and web images. The GNU-only no-run-if-empty
    # xargs flag is gone (851-28b5): the empty case is genuinely reachable
    # (fresh store, prior rmi), so guard on non-empty input instead — same
    # behavior on BSD and GNU xargs. Image refs contain no whitespace.
    imgs="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^tillandsias-forge:' || true)"
    [ -n "$imgs" ] && printf '%s\n' "$imgs" | xargs podman rmi 2>/dev/null || true
    imgs="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^tillandsias-web:' || true)"
    [ -n "$imgs" ] && printf '%s\n' "$imgs" | xargs podman rmi 2>/dev/null || true

    # Remove cached nix build output
    rm -rf "$CACHE_DIR/build-output" 2>/dev/null || true
fi

# ── Report ─────────────────────────────────────────────────────
echo ""
if [[ "$SWAP_REMAINS" == true ]]; then
    echo "  Uninstall finished, except for the forge swap service. The following were removed:"
    echo ""
else
    echo "  Uninstall complete. The following were removed:"
    echo ""
    echo "    - App binary"
    [[ "$SWAP_INSTALLED" == true ]] && echo "    - Forge swap service"
fi
echo "    - Libraries"
# 804-bpke: report what this run actually did, per platform and per mode.
if [[ "$IS_MACOS" == true && "$WIPE" != true ]]; then
    echo "    - Logs"
    echo "    - Desktop launcher"
else
    echo "    - App data"
    echo "    - Settings"
    echo "    - Logs"
    echo "    - Desktop launcher"
fi
[[ "$WIPE" == true ]] && echo "    - Cache and container images"
if [[ "$IS_MACOS" == true && "$WIPE" == true ]]; then
    echo "    - VM image ($DATA_DIR)"
fi
echo ""
echo "  Your project files were NOT touched."
# 804-bpke: name what was actually preserved. The old unconditional line said
# "Cache preserved" on a macOS run that had just deleted the VM — the one
# expensive thing on the disk — while the cache it named was 8 KB.
if [[ "$WIPE" != true ]]; then
    if [[ "$IS_MACOS" == true ]]; then
        echo "  VM image, settings and cache preserved. Use --wipe to remove everything."
    elif [[ "$SERVICE_HOME_REMOVED" == true ]]; then
        # 804-wfcu: the invoking user's cache IS preserved, but the service
        # account's home just went — models included. Saying "Cache preserved"
        # here is the same false reassurance 804-bpke removed on macOS: true of
        # the 8 KB nobody cares about, false of the gigabytes they do.
        echo "  Your cache ($CACHE_DIR) is preserved. The service account home"
        echo "  $SERVICE_HOME was REMOVED, including any model cache it held."
        echo "  Use --wipe to remove your cache too."
    else
        echo "  Cache preserved. Use --wipe to remove everything."
    fi
fi
echo ""
if [[ "$SWAP_REMAINS" == true ]]; then
    printf -v _swap_q '%q' "$SWAP_BIN"
    echo "  The forge swap service is STILL INSTALLED.${SWAP_WHY:+ $SWAP_WHY}"
    echo "  The app binary was kept because it is needed to remove the service."
    echo "  When no forge is running, this removes both:"
    echo ""
    echo "    sudo $_swap_q --swap off$SWAP_IDLE_FLAG && sudo rm -f $_swap_q"
    echo ""
fi
