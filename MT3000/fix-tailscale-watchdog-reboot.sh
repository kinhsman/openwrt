#!/bin/sh
# fix-tailscale-watchdog-reboot.sh - GL-MT3000: stop restarting Tailscale
# (including from the Update button) from sometimes rebooting the router.
#
# This router has a 31-second hardware watchdog (mtk-wdt). gl_tailscale's
# "restart" action first burns up to 10s polling for tailscaled to already
# be running (pointless - it's about to be restarted either way), then runs
# a full `/etc/init.d/firewall restart` (fw3 restart = flush every table and
# rebuild every zone/chain from scratch). Stacked together, especially right
# after swapping the tailscale binary, that can take long enough to starve
# the watchdog ping and hard-reset the router mid-update.
#
# This patches /usr/bin/gl_tailscale in place:
#   - drops the pointless pre-restart poll loop (saves up to 10s)
#   - changes both `firewall restart` calls to `firewall reload`
#     (fw3 reload re-applies the ruleset without the full flush/rebuild)
#
# A firmware upgrade overwrites /usr/bin/gl_tailscale with the original slow
# version, so this re-applies itself on boot, the same way update-tailscale.sh
# re-applies the tailscale binary swap.
#
#   sh fix-tailscale-watchdog-reboot.sh             apply the patch (default)
#   sh fix-tailscale-watchdog-reboot.sh check       show patched or not
#   sh fix-tailscale-watchdog-reboot.sh uninstall   restore the firmware original

TARGET=/usr/bin/gl_tailscale
ORIG="$TARGET.orig"

APP_DIR="/etc/fix-tailscale-watchdog"
APP="$APP_DIR/fix-tailscale-watchdog-reboot.sh"
INIT="/etc/init.d/fix-tailscale-watchdog"
BOOT_LINK="/etc/rc.d/S98fix-tailscale-watchdog"
KEEP_LIST="/lib/upgrade/keep.d/fix-tailscale-watchdog"

patched() { grep -q "firewall reload" "$TARGET" 2>/dev/null; }

apply() {
    [ -f "$TARGET" ] || { echo "No $TARGET on this router."; return 1; }
    patched && { echo "Already patched."; return 0; }
    [ -f "$ORIG" ] || cp "$TARGET" "$ORIG" || return 1

    # Always derive from the untouched original so re-running this is safe.
    sed -e '/for count in `seq 1 10`/,/^    done$/d' \
        -e 's#/etc/init\.d/firewall restart#/etc/init.d/firewall reload#' \
        "$ORIG" >"$TARGET.new" || return 1
    chmod 755 "$TARGET.new" && mv -f "$TARGET.new" "$TARGET" || return 1
    echo "Patched: pre-restart poll loop removed, firewall restart -> reload."
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first."; return 1; }
    mkdir -p "$APP_DIR" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=98

boot() {
    /bin/sh $APP apply 2>&1 | logger -t fix-tailscale-watchdog
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/fix-tailscale-watchdog "$BOOT_LINK" || return 1
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST" || return 1
}

case "${1:-apply}" in
    apply) apply && install_hook ;;
    check) patched && echo "Patched." || echo "Not patched (firmware original)." ;;
    uninstall)
        [ -f "$ORIG" ] && cp "$ORIG" "$TARGET" && echo "Restored firmware original."
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST" "$ORIG"
        rmdir "$APP_DIR" 2>/dev/null ;;
    *) echo "Usage: sh $0 [check|uninstall]"; exit 2 ;;
esac
