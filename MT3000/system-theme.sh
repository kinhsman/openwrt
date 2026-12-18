#!/bin/sh
# system-theme.sh - GL-MT3000: make the admin panel theme "Default" follow the
# light or dark mode of the phone or computer that opens it.
#
#   sh system-theme.sh check      report only, changes nothing (default)
#   sh system-theme.sh install    switch it on, and redo it after firmware upgrades
#   sh system-theme.sh uninstall  put the original Default theme back
#   sh system-theme.sh --update   get the latest from GitHub and install it again
#
# Default stays the light theme. When the device is in dark mode the panel
# uses the firmware's own Dark colours instead. The Classic and Dark choices in
# the theme menu are untouched. Built against firmware 4.11.4.

THEME_DIR="${ROOT:-}/www/theme"
ORIG="${ROM:-/rom}/www/theme"   # the untouched firmware copy
MARK="system-theme"

APP_DIR="/etc/system-theme"
APP="$APP_DIR/system-theme.sh"
INIT="/etc/init.d/system-theme"
BOOT_LINK="/etc/rc.d/S99system-theme"
KEEP_LIST="/lib/upgrade/keep.d/system-theme"

is_on() { zcat "$THEME_DIR/default/index.css.gz" 2>/dev/null | grep -q "$MARK"; }

show_status() {
    if is_on; then echo "Default theme follows the system (light or dark)."
    else echo "Default theme is the original light one."; fi
}

build() {
    light="$ORIG/default/index.css.gz"
    dark="$ORIG/dark/index.css.gz"
    [ -f "$light" ] && [ -f "$dark" ] || { echo "Firmware theme files not found."; return 1; }
    tmp="$THEME_DIR/default/index.css.new"
    {
        zcat "$light"
        printf '\n/* %s */\n:root { color-scheme: light; }\n' "$MARK"
        printf '@media (prefers-color-scheme: dark) {\n:root { color-scheme: dark; }\n'
        zcat "$dark"
        printf '\n}\n'
    } >"$tmp" && gzip -9 -c "$tmp" >"$tmp.gz" && rm -f "$tmp" &&
        mv "$tmp.gz" "$THEME_DIR/default/index.css.gz" || { rm -f "$tmp" "$tmp.gz"; return 1; }
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; exit 1; }
    mkdir -p "$APP_DIR" || exit 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || exit 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    (
        sleep 30
        /bin/sh $APP install 2>&1 | logger -t system-theme
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/system-theme "$BOOT_LINK" || exit 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST" || exit 1
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/system-theme.sh"
self_update() {
    new="/tmp/system-theme.sh.new"
    echo "Getting the latest system-theme.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "$new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "$new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "$new"
    return $rc
}

case "${1:-check}" in
    check) show_status ;;
    install) install_hook; build && show_status ;;
    uninstall)
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST"
        rmdir "$APP_DIR" 2>/dev/null
        cp "$ORIG/default/index.css.gz" "$THEME_DIR/default/index.css.gz" && show_status ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
