#!/bin/sh
# update-tailscale.sh - GL-MT3000: replace the firmware's Tailscale with the
# latest stable release from pkgs.tailscale.com.
#
#   sh update-tailscale.sh             update, and redo it after firmware upgrades
#   sh update-tailscale.sh check       show installed and latest versions
#   sh update-tailscale.sh uninstall   go back to the firmware's own Tailscale
#
# The download is checksum checked. If Tailscale does not come back online after
# the switch, the previous version is put back.

BIN="/usr/sbin"
BASE="https://pkgs.tailscale.com/stable"
WORK="/tmp/update-tailscale"
LOG="/tmp/update-tailscale.log"

APP_DIR="/etc/update-tailscale"
APP="$APP_DIR/update-tailscale.sh"
INIT="/etc/init.d/update-tailscale"
BOOT_LINK="/etc/rc.d/S99update-tailscale"
KEEP_LIST="/lib/upgrade/keep.d/update-tailscale"

current() { "$BIN/tailscale" version 2>/dev/null | head -n 1; }
state() { tailscale status --json 2>/dev/null | jsonfilter -e "@.$1" 2>/dev/null; }
online() { [ "$(state BackendState)" = Running ] && [ "$(state Self.Online)" = true ]; }

wait_online() {
    for i in $(seq 1 45); do online && return 0; sleep 2; done
    return 1
}

lookup() {
    json="$(curl -fsSL --max-time 30 "$BASE/?mode=json")" || return 1
    LATEST="$(echo "$json" | jsonfilter -e '@.TarballsVersion')"
    TARBALL="$(echo "$json" | jsonfilter -e '@.Tarballs.arm64')"
    [ -n "$LATEST" ] && [ -n "$TARBALL" ]
}

download() {
    rm -rf "$WORK"; mkdir -p "$WORK/new" || return 1
    curl -fsSL --max-time 600 -o "$WORK/$TARBALL" "$BASE/$TARBALL" || return 1
    sum="$(curl -fsSL --max-time 30 "$BASE/$TARBALL.sha256")" || return 1
    echo "$sum  $WORK/$TARBALL" | sha256sum -c - >/dev/null 2>&1 ||
        { echo "Checksum does not match."; return 1; }
    dir="${TARBALL%.tgz}"
    tar -xzf "$WORK/$TARBALL" -C "$WORK/new" "$dir/tailscale" "$dir/tailscaled" || return 1
    rm -f "$WORK/$TARBALL"
    mv "$WORK/new/$dir/tailscale" "$WORK/new/$dir/tailscaled" "$WORK/new/" || return 1
    # Both must run on this router before anything is replaced.
    "$WORK/new/tailscale" version >/dev/null 2>&1 && "$WORK/new/tailscaled" --version >/dev/null 2>&1
}

# Rename into place: a running program cannot be written over.
put() { cp "$1" "$2.new" && chmod 755 "$2.new" && mv -f "$2.new" "$2"; }

# The firmware ships "tailscale" as a link to "tailscaled"; releases ship two files.
install_from() {
    put "$1/tailscaled" "$BIN/tailscaled" || return 1
    if [ -L "$1/tailscale" ]; then
        ln -sf tailscaled "$BIN/tailscale.new" && mv -f "$BIN/tailscale.new" "$BIN/tailscale"
    else
        put "$1/tailscale" "$BIN/tailscale"
    fi
}

restart() {
    [ "$(uci -q get tailscale.settings.enabled)" = 1 ] || return 0
    # GL.iNet's own restart also restores its routes and settings.
    if [ -x /usr/bin/gl_tailscale ]; then /usr/bin/gl_tailscale restart
    else /etc/init.d/tailscale restart; fi
}

swap() {
    was=0; online && was=1
    mkdir -p "$WORK/old" && cp -a "$BIN/tailscaled" "$BIN/tailscale" "$WORK/old/" || return 1
    if install_from "$WORK/new"; then
        restart
        if [ $was = 0 ] || wait_online; then echo "Done. Tailscale is now $(current)."; return 0; fi
    fi
    echo "Tailscale did not come back online, putting the previous version back."
    install_from "$WORK/old"
    restart
    echo "Rolled back to $(current)."
    return 1
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first."; return 1; }
    mkdir -p "$APP_DIR" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    # A link means a firmware upgrade put the old Tailscale back.
    [ -L $BIN/tailscale ] || return 0
    (
        for try in 1 2 3 4 5; do
            sleep 90
            /bin/sh $APP 2>&1 | logger -t update-tailscale
            [ -L $BIN/tailscale ] || break
        done
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/update-tailscale "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}

update() {
    [ "$(uname -m)" = aarch64 ] || { echo "Only for 64-bit ARM routers like the MT3000."; exit 1; }
    lookup || { echo "Could not reach pkgs.tailscale.com."; exit 1; }
    echo "Installed: $(current)   Latest: $LATEST"
    if [ "$(current)" = "$LATEST" ]; then echo "Already up to date."; install_hook; exit; fi

    echo "Downloading..."
    download || { echo "Download failed, nothing changed."; rm -rf "$WORK"; exit 1; }
    need="$(du -ck "$WORK/new/tailscale" "$WORK/new/tailscaled" | tail -n 1 | cut -f1)"
    free="$(df -k "$BIN" | tail -n 1 | awk '{print $(NF-2)}')"
    [ "$free" -gt "$need" ] || { echo "Not enough space, nothing changed."; rm -rf "$WORK"; exit 1; }
    install_hook || exit 1

    echo "Switching now. If you are connected through Tailscale, this drops for a minute."
    echo "The result is also saved in $LOG."
    # Runs on even if your session drops.
    ( trap '' HUP INT; swap; rc=$?; rm -rf "$WORK"; exit $rc ) >"$LOG" 2>&1 </dev/null &
    wait $!
    rc=$?
    cat "$LOG"
    exit $rc
}

case "${1:-update}" in
    update) update ;;
    check)
        lookup || { echo "Could not reach pkgs.tailscale.com."; exit 1; }
        echo "Installed: $(current)   Latest: $LATEST" ;;
    uninstall)
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST"
        rmdir "$APP_DIR" 2>/dev/null
        # /rom holds the firmware's untouched copy.
        ( trap '' HUP INT; install_from "/rom$BIN" && restart ) >"$LOG" 2>&1 </dev/null &
        wait $!
        echo "Back to the firmware's Tailscale $(current)." ;;
    *) echo "Usage: sh $0 [check|uninstall]"; exit 2 ;;
esac
