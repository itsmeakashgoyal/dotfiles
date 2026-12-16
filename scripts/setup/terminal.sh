#!/bin/bash
#
#  ▓▓▓▓▓▓▓▓▓▓
# ░▓ author ▓ Akash Goyal
# ░▓ file   ▓ scripts/setup/terminal.sh
# ░▓▓▓▓▓▓▓▓▓▓
#
# ------------------------------------------------------------------------------
# macOS Terminal.app: "Gruvbox Dark" / "Gruvbox Light" profiles that look like
# Rex and iTerm2: same Gruvbox palette (scripts/dutils/theme.py),
# JetBrainsMonoNL Nerd Font Mono 16 (a touch smaller than Rex's 18) with
# Rex's character-cell proportions,
# blinking block cursor, Option as Meta, no bell. Gruvbox Dark becomes the
# default and startup profile.
#
# Terminal.app stores colours/fonts as archived NSColor/NSFont objects, so the
# profiles are built with JavaScript for Automation (osascript, built in) and
# written to Terminal's preferences. Terminal rewrites its preferences when it
# quits, so this only runs while Terminal is closed (run it from Rex/iTerm2).
#   make terminal        (also run by install.sh on macOS)
# ------------------------------------------------------------------------------

if [[ -n "${CI:-}" ]]; then
    echo "Skipping Terminal.app setup in CI environment"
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

readonly FONT="JetBrainsMonoNLNFM-Regular"   # PostScript name of JetBrainsMonoNL Nerd Font Mono
readonly FONT_SIZE=16
# Width/height multipliers giving the same 10 x 27 pt cells as Rex and iTerm2
# at 18 pt (they scale with the font: ~8.9 x 24 pt at 16). Measured: Terminal doesn't answer CSI 16 t, so the window was
# resized between 20 and 30 rows and CSI 14 t / 18 t compared (1.09 → 28 pt).
readonly WIDTH_SPACING=0.9
readonly HEIGHT_SPACING=1.05

palette_json() {
    python3 -c "
import json, sys
sys.path.insert(0, '${DOTFILES_DIR}/scripts/dutils')
sys.path.insert(0, '${DOTFILES_DIR}/scripts/lib')
import theme
print(json.dumps(theme.GRUVBOX))"
}

main() {
    log_message "Terminal.app setup started"
    if ! os::is_mac; then
        return 0
    fi
    if pgrep -xq Terminal; then
        warning "Terminal.app is running: quit it (⌘Q) and re-run \`make terminal\` from Rex or iTerm2"
        return 0
    fi
    if ! compgen -G "${HOME}/Library/Fonts/JetBrainsMonoNLNerdFontMono-Regular.*" >/dev/null \
        && ! compgen -G "/Library/Fonts/JetBrainsMonoNLNerdFontMono-Regular.*" >/dev/null; then
        warning "JetBrainsMono Nerd Font not installed yet (brew bundle installs it); using it anyway"
    fi

    local palette; palette=$(palette_json)
    TP_PALETTE="$palette" TP_FONT="$FONT" TP_FONT_SIZE="$FONT_SIZE" \
    TP_WIDTH="$WIDTH_SPACING" TP_HEIGHT="$HEIGHT_SPACING" \
    osascript -l JavaScript <<'JXA'
ObjC.import('AppKit');
const env = $.NSProcessInfo.processInfo.environment;
const get = (k) => ObjC.unwrap(env.objectForKey(k));
const palette = JSON.parse(get('TP_PALETTE'));

const color = (hex) => {
    const n = parseInt(hex.slice(1), 16);
    const c = $.NSColor.colorWithSRGBRedGreenBlueAlpha(((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, 1);
    return $.NSKeyedArchiver.archivedDataWithRootObjectRequiringSecureCodingError(c, true, null);
};
const font = $.NSKeyedArchiver.archivedDataWithRootObjectRequiringSecureCodingError(
    $.NSFont.fontWithNameSize(get('TP_FONT'), parseFloat(get('TP_FONT_SIZE'))), true, null);

const ansiNames = ['Black', 'Red', 'Green', 'Yellow', 'Blue', 'Magenta', 'Cyan', 'White'];
const profile = (name, p) => {
    const d = $.NSMutableDictionary.dictionary;
    const set = (k, v) => d.setObjectForKey(v, k);
    set('name', name);
    set('type', 'Window Settings');
    set('ProfileCurrentVersion', 2.07);
    ansiNames.forEach((n, i) => {
        set(`ANSI${n}Color`, color(p.ansi[i]));
        set(`ANSIBright${n}Color`, color(p.ansi[i + 8]));
    });
    set('BackgroundColor', color(p['Background']));
    set('TextColor', color(p['Foreground']));
    set('TextBoldColor', color(p['Bold']));
    set('CursorColor', color(p['Cursor']));
    set('SelectionColor', color(p['Selection']));
    set('Font', font);
    set('FontAntialias', true);
    set('FontWidthSpacing', parseFloat(get('TP_WIDTH')));
    set('FontHeightSpacing', parseFloat(get('TP_HEIGHT')));
    set('UseBoldFonts', true);
    set('UseBrightBold', true);
    set('CursorType', 0);          // block
    set('CursorBlink', true);
    set('useOptionAsMetaKey', true);
    set('Bell', false);
    set('VisualBell', false);
    set('VisualBellOnlyWhenMuted', false);
    set('columnCount', 140);
    set('rowCount', 40);
    set('ShowActiveProcessInTitle', true);
    set('shellExitAction', 1);     // close the window when the shell exits cleanly
    return d;
};

const domain = 'com.apple.Terminal';
const ud = $.NSUserDefaults.standardUserDefaults;
const prefs = $.NSMutableDictionary.dictionaryWithDictionary(ud.persistentDomainForName(domain) || $.NSDictionary.dictionary);
const windows = $.NSMutableDictionary.dictionaryWithDictionary(prefs.objectForKey('Window Settings') || $.NSDictionary.dictionary);
windows.setObjectForKey(profile('Gruvbox Dark', palette.dark), 'Gruvbox Dark');
windows.setObjectForKey(profile('Gruvbox Light', palette.light), 'Gruvbox Light');
prefs.setObjectForKey(windows, 'Window Settings');
prefs.setObjectForKey('Gruvbox Dark', 'Default Window Settings');
prefs.setObjectForKey('Gruvbox Dark', 'Startup Window Settings');
ud.setPersistentDomainForName(prefs, domain);
'ok';
JXA
    success "Terminal.app: Gruvbox Dark (default) + Gruvbox Light, ${FONT} ${FONT_SIZE}, Rex cell proportions, block cursor, ⌥=Meta"
    log_message "Terminal.app setup completed"
}

trap 'print_error "$LINENO" "$BASH_COMMAND" "$?"' ERR

main "$@"
