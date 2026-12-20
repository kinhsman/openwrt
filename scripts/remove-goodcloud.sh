#!/bin/sh
# remove-goodcloud.sh - remove GoodCloud / AstroWarp packages from a GL.iNet router
#
#   sh remove-goodcloud.sh check     report only, changes nothing (default)
#   sh remove-goodcloud.sh remove    back up, remove, verify
#   sh remove-goodcloud.sh install   remove, and redo it after firmware upgrades
#   sh remove-goodcloud.sh uninstall put it all back
#   sh remove-goodcloud.sh --update  get the latest copy from GitHub and apply it
#
# Based on a manual removal on a GL-E5800 (Mudi 7), firmware 4.10.4.
# Also checked against the GL-MT3000 4.11.4 firmware in an emulator.
# "install" survives firmware upgrades that keep settings. After a factory reset,
# or an upgrade that drops settings, install again.

ROOT="${ROOT:-}"   # only used for testing
HOME_HTML="$ROOT/www/gl_home.html"

APP_DIR="/etc/remove-goodcloud"
APP="$APP_DIR/remove-goodcloud.sh"
INIT="/etc/init.d/remove-goodcloud"
BOOT_LINK="/etc/rc.d/S99remove-goodcloud"
# Files listed in keep.d survive upgrades. Both upgrade paths read it: sysupgrade
# (MT3000) and abfota_update (E5800), which ignores /etc/sysupgrade.conf.
KEEP_LIST="/lib/upgrade/keep.d/remove-goodcloud"

# Order matters: packages that depend on others come first.
PKGS="gl-sdk4-ui-cloud gl-sdk4-cloud gl-sdk4-rtty rtty-openssl lua-eco-mqtt
gl-sdk4-ui-account gl-sdk4-ui-goodpas mptun-core aw-s2s"
SERVICES="gl-cloud rtty mptun"
BACKUP_PATHS="/etc/config/gl-cloud /etc/config/rtty /etc/config/mptun
/etc/mptun /www/gl_home.html"

installed() { opkg list-installed 2>/dev/null | grep -q "^$1 - "; }

installed_pkgs() {
    for p in $PKGS; do installed "$p" && echo "$p"; done
}

show_status() {
    echo "Packages:"
    for p in $PKGS; do
        if installed "$p"; then echo "  [installed] $p"; else echo "  [absent]    $p"; fi
    done
    echo "Services:"
    for s in $SERVICES; do
        if [ ! -x "$ROOT/etc/init.d/$s" ]; then echo "  [absent]    $s"
        elif "$ROOT/etc/init.d/$s" enabled; then echo "  [at boot]   $s"
        else echo "  [disabled]  $s"; fi
    done
}

do_remove() {
    if [ -z "$(installed_pkgs)" ]; then
        echo "No GoodCloud packages installed."
    else
        umask 077
        backup="$ROOT/root/goodcloud-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
        set --
        for f in $BACKUP_PATHS; do [ -e "$ROOT$f" ] && set -- "$@" "${f#/}"; done
        if [ $# -gt 0 ]; then
            tar -czf "$backup" -C "$ROOT/" "$@" || { echo "Backup failed, nothing changed."; exit 1; }
            echo "Backup: $backup"
        fi

        # "Command failed: ubus call service delete ... (Not found)" only means
        # that the service was not running.
        for s in $SERVICES; do
            [ -x "$ROOT/etc/init.d/$s" ] || continue
            "$ROOT/etc/init.d/$s" stop
            "$ROOT/etc/init.d/$s" disable
        done

        # No --force: opkg refuses if something else still needs a package.
        for p in $(installed_pkgs); do opkg remove "$p"; done
    fi

    # opkg keeps a modified /etc/config/rtty, so switch remote access off in it.
    if [ -f "$ROOT/etc/config/rtty" ] && uci -q get rtty.general >/dev/null; then
        uci set rtty.general.ssh_en=0
        uci set rtty.general.web_en=0
        uci commit rtty
    fi

    # The cloud button in the top bar belongs to the core UI, so just hide it.
    if [ -f "$HOME_HTML" ] && ! grep -q 'cloud-entry' "$HOME_HTML"; then
        sed -i 's#</head>#<style>.cloud-entry,.cloud-entry+.divide-right{display:none!important}</style></head>#' "$HOME_HTML"
        echo "Cloud button hidden."
    fi

    echo
    show_status
    echo
    left="$(installed_pkgs)"
    if [ -n "$left" ]; then
        echo "NOT COMPLETE. Still installed:"
        echo "$left"
        exit 1
    fi
    echo "Done. Reload the admin panel with Ctrl+F5."
}

# bring removed packages back from the firmware's read-only copy in /rom
restore_packages() {
    status="$ROOT/usr/lib/opkg/status"
    for p in $PKGS; do
        installed "$p" && continue
        list="/rom/usr/lib/opkg/info/$p.list"
        [ -f "$list" ] || continue
        while read -r f _; do
            [ -e "/rom$f" ] || [ -L "/rom$f" ] || continue
            [ -d "/rom$f" ] && [ ! -L "/rom$f" ] && continue
            # settings that are still there stay as they are
            case "$f" in /etc/config/*) [ -e "$ROOT$f" ] && continue ;; esac
            mkdir -p "$ROOT${f%/*}" && cp -a "/rom$f" "$ROOT$f"
            case "$f" in /etc/init.d/*)
                for l in /rom/etc/rc.d/[SK][0-9][0-9]"${f##*/}"; do
                    [ -L "$l" ] && mkdir -p "$ROOT/etc/rc.d" && cp -a "$l" "$ROOT/etc/rc.d/"
                done ;;
            esac
        done <"$list"
        cp /rom/usr/lib/opkg/info/"$p".* "$ROOT/usr/lib/opkg/info/"
        # and tell opkg it is installed
        awk -v RS= -v ORS='\n\n' -v want="Package: $p\n" 'index($0 "\n", want) != 1' "$status" >"$status.new" &&
            awk -v RS= -v ORS='\n\n' -v want="Package: $p\n" 'index($0 "\n", want) == 1' /rom/usr/lib/opkg/status >>"$status.new" &&
            mv "$status.new" "$status" && echo "Put back: $p"
    done
}

do_install() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; exit 1; }
    mkdir -p "$ROOT$APP_DIR" "$ROOT/etc/init.d" "$ROOT/etc/rc.d" "$ROOT/lib/upgrade/keep.d" || exit 1
    [ "$0" -ef "$ROOT$APP" ] || cp "$0" "$ROOT$APP" || exit 1

    # Runs late in every boot. Stops the cloud programs at once, waits for the
    # firmware to settle, retries in case
    # opkg is busy, repairs the keep list and logs to "logread -e remove-goodcloud".
    cat >"$ROOT$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

# Heavy boot jobs take turns, so the router is not hit by all of them at once.
wait_turn() {
    n=0
    until mkdir /tmp/addons-boot.lock 2>/dev/null; do
        [ -n "\$(find /tmp/addons-boot.lock -mmin +15 2>/dev/null)" ] && rm -rf /tmp/addons-boot.lock && continue
        n=\$((n + 1)); [ \$n -gt 90 ] && return 0
        sleep 10
    done
    echo remove-goodcloud >/tmp/addons-boot.lock/who 2>/dev/null
}
end_turn() {
    [ "\$(cat /tmp/addons-boot.lock/who 2>/dev/null)" = remove-goodcloud ] && rm -rf /tmp/addons-boot.lock
}

boot() {
    mkdir -p /tmp/addons-boot.q; : >/tmp/addons-boot.q/remove-goodcloud
    (
        # Stop the cloud programs at once. The firmware starts them again after
        # an upgrade, and the full removal below only runs a minute or more later.
        for s in $SERVICES; do
            [ -x "/etc/init.d/\$s" ] && "/etc/init.d/\$s" stop
        done
        for try in 1 2 3 4 5 6 7 8; do
            sleep 60
            wait_turn
            out="\$(/bin/sh $APP install 2>&1)"
            rc=\$?
            end_turn
            echo "\$out" | logger -t remove-goodcloud
            [ \$rc = 0 ] && break
        done
        rm -f /tmp/addons-boot.q/remove-goodcloud
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$ROOT$INIT" && ln -sf ../init.d/remove-goodcloud "$ROOT$BOOT_LINK" || exit 1

    # The leading blank line guards against a neighbour with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$ROOT$KEEP_LIST" || exit 1
    echo "Installed: runs again after firmware upgrades that keep settings."
}

do_uninstall() {
    rm -f "$ROOT$BOOT_LINK" "$ROOT$INIT" "$ROOT$APP" "$ROOT$KEEP_LIST"
    rmdir "$ROOT$APP_DIR" 2>/dev/null
    restore_packages
    [ -f "$HOME_HTML" ] &&
        sed -i 's#<style>\.cloud-entry,\.cloud-entry+\.divide-right{display:none!important}</style>##' "$HOME_HTML"
    # remote access switches, back to how the firmware ships them
    for o in ssh_en web_en; do
        v="$(uci -c /rom/etc/config -q get "rtty.general.$o")" && uci -q set "rtty.general.$o=$v" && uci commit rtty
    done
    if [ -n "$(installed_pkgs)" ]; then echo "GoodCloud is back. Reboot the router to finish."
    else echo "Stopped. Removed packages return with a firmware upgrade or factory reset."; fi
}

need_root() { [ "$(id -u)" = 0 ] || [ -n "$ROOT" ] || { echo "Run as root."; exit 1; }; }

command -v opkg >/dev/null || { echo "opkg not found: run this on the router."; exit 1; }

model="$(cat "$ROOT/tmp/sysinfo/model" 2>/dev/null)"
echo "Model: ${model:-unknown}"
case "$model" in
    *E5800*|*MT3000*) ;;
    *) echo "WARNING: only tried on GL-E5800 and GL-MT3000. Read the README first." ;;
esac
echo

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/remove-goodcloud.sh"
self_update() {
    new="/tmp/remove-goodcloud.sh.new"
    echo "Getting the latest remove-goodcloud.sh from GitHub..."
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
    check)  show_status ;;
    remove) need_root; do_remove ;;
    install) need_root; do_install; echo; do_remove ;;
    uninstall) need_root; do_uninstall ;;
    --update) need_root; self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|remove|install|uninstall|--update]"; exit 2 ;;
esac
