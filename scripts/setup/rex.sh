#!/bin/bash
#
#  ▓▓▓▓▓▓▓▓▓▓
# ░▓ author ▓ Akash Goyal
# ░▓ file   ▓ scripts/setup/rex.sh
# ░▓▓▓▓▓▓▓▓▓▓
#
# ------------------------------------------------------------------------------
# Rex (Superlogical) setup, macOS. Safe to re-run; iTerm2 and tmux are untouched.
#
#   1. Validate + reload rex/.config/rex/init.lua (keys, project jumper, resume)
#   2. `rex terminfo setup`: TERM=xterm-rex, with an ssh guard so hosts without
#      the entry still get xterm-256color (adds one Include to ~/.ssh/config)
#   3. App settings to match iTerm2: Gruvbox themes (imported once), font,
#      spacing, cursor, left Option = Alt, copy on select, key hints. Needs Rex
#      running with Settings → General → Remote Control on (`rex.client.
#      remoteControl`; this script turns it on while Rex is closed).
# Docs: https://www.superlogical.com/rex/docs
# ------------------------------------------------------------------------------

if [[ -n "${CI:-}" ]]; then
    echo "Skipping Rex setup in CI environment"
    exit 0
fi

DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export DOTFILES_DIR
CORE_FILE="${DOTFILES_DIR}/scripts/lib/core.sh"
if [[ ! -f "$CORE_FILE" ]]; then
    echo "Error: Core library not found at $CORE_FILE" >&2
    exit 1
fi
# shellcheck source=scripts/lib/core.sh
source "$CORE_FILE"
set -euo pipefail

readonly REX_APP="/Applications/Rex.app"
REX_BIN="${HOME}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
# Before Rex's first launch the server isn't unpacked yet: use the app's copy.
[[ -x "$REX_BIN" ]] || REX_BIN="/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
readonly REX_BIN
readonly AGENT_LABEL="com.dotfiles.rex-settings"
readonly AGENT_PLIST="${HOME}/Library/LaunchAgents/${AGENT_LABEL}.plist"
readonly REX_PREFS="${HOME}/Library/Preferences/com.superlogical.rex.plist"
readonly THEMES="${HOME}/.config/rex/themes"
readonly FONT="JetBrainsMonoNL Nerd Font Mono"

# Rex finds its server under XDG_RUNTIME_DIR when set; macOS normally has none.
unset XDG_RUNTIME_DIR

rex() { "$REX_BIN" "$@"; }
# Run a client action in the app (quoted "do": it is also a shell keyword).
rex_do() { local c="$1"; shift; rex -C "$c" "do" "$@"; }

app_client() {
    rex client ls --json 2>/dev/null \
        | python3 -c 'import json,sys; c=[x for x in json.load(sys.stdin).get("clients",[]) if (x.get("info") or {}).get("kind")=="app"]; print(c[0].get("client_id","") if c else "")' 2>/dev/null || true
}

# Names of the custom themes already imported into the app (avoids duplicates).
imported_themes() {
    defaults export com.superlogical.rex - 2>/dev/null | python3 -c '
import json, plistlib, sys
d = plistlib.loads(sys.stdin.buffer.read())
for t in json.loads(d.get("Workspace.customThemes", "[]")): print(t.get("name", ""))' 2>/dev/null || true
}

# True when Rex still has our look: Gruvbox imported and selected, our font.
# Rex updates have reset the app's preferences (1.0 did, twice).
settings_ok() {
    defaults export com.superlogical.rex - 2>/dev/null | /usr/bin/python3 -c '
import json, plistlib, sys
d = plistlib.loads(sys.stdin.buffer.read())
themes = {t.get("id"): t.get("name") for t in json.loads(d.get("Workspace.customThemes", "[]"))}
ok = ("JetBrainsMono" in d.get("Workspace.terminalFontName", "")
      and themes.get(d.get("Workspace.darkThemeID")) == "Gruvbox Dark")
sys.exit(0 if ok else 1)' 2>/dev/null
}

# Wait (up to $1 seconds) for the Rex app to connect to its server.
wait_for_app() {
    local i
    for (( i = 0; i < ${1:-60}; i += 2 )); do
        [[ -n "$(app_client)" ]] && return 0
        sleep 2
    done
    return 1
}

# LaunchAgent: re-run `rex.sh --ensure` whenever Rex's preferences or the app
# itself change (an update), and at login. --ensure is a no-op (one `defaults`
# read) while the settings are intact.
install_agent() {
    mkdir -p "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs"
    cat > "$AGENT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${AGENT_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${DOTFILES_DIR}/scripts/setup/rex.sh</string>
        <string>--ensure</string>
    </array>
    <key>WatchPaths</key>
    <array>
        <string>${REX_PREFS}</string>
        <string>${REX_APP}/Contents/Info.plist</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>ThrottleInterval</key><integer>15</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin</string>
        <key>DOTFILES_DIR</key><string>${DOTFILES_DIR}</string>
    </dict>
    <key>StandardOutPath</key><string>${HOME}/Library/Logs/dotfiles-rex.log</string>
    <key>StandardErrorPath</key><string>${HOME}/Library/Logs/dotfiles-rex.log</string>
</dict>
</plist>
PLIST
    launchctl bootout "gui/$(id -u)/${AGENT_LABEL}" >/dev/null 2>&1 || true
    if launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST" 2>/dev/null; then
        success "Rex settings watcher installed (re-applies them after Rex updates)"
    else
        warning "could not load ${AGENT_PLIST}; Rex settings won't be re-applied automatically"
    fi
}

# --ensure (run by the LaunchAgent): quietly put the settings back if a Rex
# update reset them. Does nothing while they're intact or Rex isn't open.
ensure_mode() {
    settings_ok && return 0
    pgrep -xq Rex || return 0
    wait_for_app 90 || return 0
    echo "$(date '+%F %T') Rex settings were reset (Rex $(defaults read "${REX_APP}/Contents/Info.plist" CFBundleVersion 2>/dev/null)); re-applying"
    apply_app_settings
    if settings_ok; then echo "$(date '+%F %T') restored"; else echo "$(date '+%F %T') still not restored"; fi
}

# Terminal light/dark follows `dutils theme` (~/.config/dotfiles/theme), like iTerm2.
theme_scheme() {
    local m; m=$(cat "${HOME}/.config/dotfiles/theme" 2>/dev/null || echo dark)
    case "$m" in light) echo light ;; auto) echo auto ;; *) echo dark ;; esac
}

apply_app_settings() {
    local client; client=$(app_client)
    if [[ -z "$client" ]]; then
        warning "Rex app isn't running: open Rex and re-run \`make rex\` to apply its settings"
        return 0
    fi
    if ! rex_do "$client" client.setting.terminal.selection.copy_on_select value=true >/dev/null 2>&1; then
        warning "Rex app isn't accepting CLI actions: turn on Settings → General → Remote Control,"
        info "then re-run \`make rex\`."
        return 0
    fi

    local have f name
    have=$(imported_themes)
    for f in "${THEMES}/Gruvbox Dark" "${THEMES}/Gruvbox Light"; do
        name=$(basename "$f")
        grep -qxF "$name" <<<"$have" && continue
        rex_do "$client" client.theme.import path="$f" >/dev/null 2>&1 || warning "theme import failed: $f"
    done

    # Same look as the iTerm2 profile (settings/iterm/profile.json):
    # JetBrainsMonoNL Nerd Font Mono 18 with the same cell size as iTerm2:
    # 10 x 27 pt (measured: iTerm2 via CSI 16 t, Rex via `rex block call size`).
    # Width -10% matches iTerm2's 0.9; Rex's line metric differs, so +13% (not
    # 1.09) gives iTerm2's row height. No ligatures, blinking block cursor,
    # left ⌥ = Alt (Esc+). Program activity (conf.d/18-rex.zsh, Claude Code,
    # Codex): tab markers, Dock badge, macOS notifications while in background.
    local s=client.setting failed=0 kv
    for kv in \
        "themes.dark.palette value=Gruvbox Dark" \
        "themes.light.palette value=Gruvbox Light" \
        "interface.appearance.scheme value=$(theme_scheme)" \
        "interface.appearance.tint value=true" \
        "terminal.typography.font value=${FONT}" \
        "terminal.typography.size value=18" \
        "terminal.typography.line_height value=13" \
        "terminal.advanced_fonts.character_spacing value=-10%" \
        "terminal.advanced_fonts.ligatures value=false" \
        "terminal.cursor.style value=block" \
        "terminal.cursor.blink value=normal" \
        "terminal.keyboard.option value=left_sends_alt" \
        "terminal.keyboard.sequence_hints value=true" \
        "notifications.activity.tab_activity value=true" \
        "notifications.activity.system_notifications value=true" \
        "notifications.activity.status_done value=true" \
        "notifications.activity.status_error value=true" \
        "notifications.activity.status_blocked value=true" \
        "notifications.activity.dock_badge value=true"; do
        rex_do "$client" "${s}.${kv%% *}" "${kv#* }" >/dev/null 2>&1 || { warning "could not set ${kv%% *}"; failed=1; }
    done
    (( failed )) || success "Rex app: Gruvbox ($(theme_scheme)), ${FONT} 18, iTerm2 spacing, block cursor, ⌥=Alt"
}

main() {
    if [[ ! -d "$REX_APP" || ! -x "$REX_BIN" ]]; then
        [[ "${1:-}" == "--ensure" ]] || info "Rex not installed — skipping (https://www.superlogical.com/rex)"
        return 0
    fi
    if [[ "${1:-}" == "--ensure" ]]; then
        ensure_mode
        return 0
    fi
    log_message "Rex setup started"

    info "Checking Rex config (~/.config/rex/init.lua)..."
    if rex config check >/dev/null 2>&1; then
        if rex config reload >/dev/null 2>&1; then
            success "Rex config loaded"
        else
            info "Rex server not running yet; the config loads when Rex starts"
        fi
    else
        rex config check || true
        error "Rex config has errors (see above)"
    fi

    local tstatus; tstatus=$(rex terminfo status 2>/dev/null || true)
    if [[ "$tstatus" == *"entry: xterm-rex is not installed"* ]]; then
        if rex terminfo setup >/dev/null 2>&1; then
            success "Rex terminfo (xterm-rex) + ssh guard installed"
        else
            warning "rex terminfo setup failed (non-fatal); run it by hand to see why"
        fi
    fi

    # Let `rex do` drive the app (local socket, same user only). Rex rewrites
    # its prefs on quit, so only write this while the app is closed.
    if ! pgrep -xq Rex; then
        defaults write com.superlogical.rex rex.client.remoteControl -bool true
    fi

    # On a fresh install Rex may not be open yet: start it in the background.
    if ! pgrep -xq Rex; then
        info "Starting Rex in the background to apply its settings..."
        env -u XDG_RUNTIME_DIR open -g -a Rex
        wait_for_app 60 || true
    fi

    apply_app_settings
    install_agent
    log_message "Rex setup completed"
}

trap 'print_error "$LINENO" "$BASH_COMMAND" "$?"' ERR

main "$@"
