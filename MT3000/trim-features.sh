#!/bin/sh
# trim-features.sh - GL-MT3000: remove Mesh, OpenVPN Server, ZeroTier, Tor,
# Content Filter and Parental Control, and hide Data Statistics and Network
# Storage from the menu.
#
#   sh trim-features.sh check      report only, changes nothing (default)
#   sh trim-features.sh install    remove, and redo it after firmware upgrades
#   sh trim-features.sh uninstall  put everything back
#   sh trim-features.sh --update   get the latest from GitHub and install it again
#
# Built against firmware 4.11.4. The OpenVPN client, QoS and the traffic engine
# that QoS shares with Content Filter are left alone.

# Order matters: packages that depend on others come first.
PKGS="gl-sdk5-mesh gl-sdk4-ui-mesh prplmesh
gl-sdk4-ui-ovpnserver gl-sdk4-ovpn-server
gl-sdk4-ui-zerotierview gl-sdk4-zerotier zerotier
gl-sdk4-ui-torview gl-sdk4-tor tor-geoip tor
gl-sdk4-ui-contentprotection
gl-sdk4-ui-parental-control kmod-gl-sdk4-parental-control"
SERVICES="gl-mesh zerotier tor parental_control"
# hidden from the menu only, file name then the label shown in the admin panel
HIDDEN="flowstatistics:Data_Statistics nasview:Network_Storage"
MENU="/usr/share/oui/menu.d"
ROOT="${ROOT:-}"   # only used for testing

APP_DIR="/etc/trim-features"
APP="$APP_DIR/trim-features.sh"
INIT="/etc/init.d/trim-features"
BOOT_LINK="/etc/rc.d/S99trim-features"
KEEP_LIST="/lib/upgrade/keep.d/trim-features"

installed() { opkg list-installed 2>/dev/null | grep -q "^$1 - "; }
installed_pkgs() { for p in $PKGS; do installed "$p" && echo "$p"; done; }

show_status() {
    left="$(installed_pkgs)"
    if [ -n "$left" ]; then echo "Still installed:"; echo "$left"; else echo "All listed packages removed."; fi
    for h in $HIDDEN; do
        label="$(echo "${h#*:}" | tr _ ' ')"
        if [ -f "$MENU/${h%:*}.json" ]; then echo "$label: in the menu"; else echo "$label: hidden"; fi
    done
}

do_remove() {
    for s in $SERVICES; do
        [ -x "/etc/init.d/$s" ] || continue
        "/etc/init.d/$s" stop >/dev/null 2>&1
        "/etc/init.d/$s" disable
    done
    # No --force: opkg refuses if something else still needs a package.
    for p in $(installed_pkgs); do opkg remove "$p"; done

    # The filter engine stays for QoS, so make sure filtering itself is off.
    if [ "$(uci -q get gl_dpi_content_protection.content_protection.enabled)" = 1 ]; then
        uci set gl_dpi_content_protection.content_protection.enabled=0
        uci commit gl_dpi_content_protection
        /etc/init.d/gl_dpi restart
    fi
    # Tor leaves a firewall entry pointing at a file that went with it.
    if [ -n "$(uci -q get firewall.tor_skip_local)" ] && [ ! -f /etc/firewall.tor.fw3 ]; then
        uci delete firewall.tor_skip_local
        uci commit firewall
    fi
    for h in $HIDDEN; do rm -f "$MENU/${h%:*}.json"; done
    show_status
    [ -z "$(installed_pkgs)" ]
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

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; exit 1; }
    mkdir -p "$APP_DIR" || exit 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || exit 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    (
        for try in 1 2 3; do
            sleep 60
            out="\$(/bin/sh $APP install 2>&1)"
            rc=\$?
            echo "\$out" | logger -t trim-features
            [ \$rc = 0 ] && break
        done
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/trim-features "$BOOT_LINK" || exit 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST" || exit 1
}

command -v opkg >/dev/null || { echo "opkg not found: run this on the router."; exit 1; }

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/trim-features.sh"
self_update() {
    new="/tmp/trim-features.sh.new"
    echo "Getting the latest trim-features.sh from GitHub..."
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
    install) install_hook; do_remove ;;
    uninstall)
        # /rom holds the untouched firmware copy of the menu entries.
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST"
        rmdir "$APP_DIR" 2>/dev/null
        for h in $HIDDEN; do
            f="$MENU/${h%:*}.json"
            [ -f "/rom$f" ] && cp "/rom$f" "$f"
        done
        restore_packages
        echo "Everything is back. Reboot the router to finish." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
