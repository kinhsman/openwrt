#!/bin/sh
# trim-features.sh - GL-MT3000: remove Mesh, OpenVPN Server, ZeroTier, Tor,
# Content Filter and Parental Control, and hide Data Statistics and Network
# Storage from the menu. Each one can be picked on its own.
#
#   sh trim-features.sh check             report only, changes nothing (default)
#   sh trim-features.sh install           remove what is picked (all, at first), and
#                                         redo it after firmware upgrades
#   sh trim-features.sh list              each feature and whether it is picked
#   sh trim-features.sh set mesh on       pick one: remove it now
#   sh trim-features.sh set mesh off      un-pick one: put it back now
#   sh trim-features.sh uninstall         put everything back
#   sh trim-features.sh --update          get the latest from GitHub and install it again
#
# Feature names: mesh ovpnserver zerotier tor contentfilter parental stats storage
#
# Built against firmware 4.11.4. The OpenVPN client, QoS and the traffic engine
# that QoS shares with Content Filter are left alone.

FEATURES="mesh ovpnserver zerotier tor contentfilter parental stats storage"
# Order matters inside a feature: packages that depend on others come first.
f_label() { case "$1" in
    mesh) echo "Mesh" ;; ovpnserver) echo "OpenVPN Server" ;; zerotier) echo "ZeroTier" ;;
    tor) echo "Tor" ;; contentfilter) echo "Content Filter" ;; parental) echo "Parental Control" ;;
    stats) echo "Data Statistics" ;; storage) echo "Network Storage" ;; esac; }
f_pkgs() { case "$1" in
    mesh) echo "gl-sdk5-mesh gl-sdk4-ui-mesh prplmesh" ;;
    ovpnserver) echo "gl-sdk4-ui-ovpnserver gl-sdk4-ovpn-server" ;;
    zerotier) echo "gl-sdk4-ui-zerotierview gl-sdk4-zerotier zerotier" ;;
    tor) echo "gl-sdk4-ui-torview gl-sdk4-tor tor-geoip tor" ;;
    contentfilter) echo "gl-sdk4-ui-contentprotection" ;;
    parental) echo "gl-sdk4-ui-parental-control kmod-gl-sdk4-parental-control" ;; esac; }
f_services() { case "$1" in
    mesh) echo "gl-mesh" ;; zerotier) echo "zerotier" ;; tor) echo "tor" ;; parental) echo "parental_control" ;; esac; }
# hidden from the menu only (the file name in the menu folder)
f_menu() { case "$1" in stats) echo "flowstatistics" ;; storage) echo "nasview" ;; esac; }
MENU="/usr/share/oui/menu.d"
ROOT="${ROOT:-}"   # only used for testing

APP_DIR="/etc/trim-features"
APP="$APP_DIR/trim-features.sh"
INIT="/etc/init.d/trim-features"
BOOT_LINK="/etc/rc.d/S99trim-features"
KEEP_LIST="/lib/upgrade/keep.d/trim-features"
SEL="$APP_DIR/selected"   # one feature name per line; no file means all of them

installed() { opkg list-installed 2>/dev/null | grep -q "^$1 - "; }
all_pkgs() { for f in $FEATURES; do f_pkgs "$f"; done; }

picked() { if [ -f "$SEL" ]; then grep -qx "$1" "$SEL"; else true; fi; }
valid() { for f in $FEATURES; do [ "$f" = "$1" ] && return 0; done; return 1; }
write_sel() { for f in $FEATURES; do [ "$f" = "$1" ] && [ "$2" = off ] && continue; { [ "$f" = "$1" ] && [ "$2" = on ]; } || picked "$f" || continue; echo "$f"; done >"$SEL.new" && mv "$SEL.new" "$SEL"; }

# is any part of this feature still on the router?
f_present() {
    for p in $(f_pkgs "$1"); do installed "$p" && return 0; done
    m="$(f_menu "$1")"
    [ -n "$m" ] && [ -f "$MENU/$m.json" ] && return 0
    return 1
}

show_status() {
    for f in $FEATURES; do
        if f_present "$f"; then st="in place"; else st="removed"; fi
        if picked "$f"; then pk="picked"; else pk="kept"; fi
        echo "$(f_label "$f"): $st ($pk)"
    done
}

list_picks() { for f in $FEATURES; do if picked "$f"; then echo "$f on"; else echo "$f off"; fi; done; }

remove_feature() {
    f="$1"
    for s in $(f_services "$f"); do
        [ -x "/etc/init.d/$s" ] || continue
        "/etc/init.d/$s" stop >/dev/null 2>&1
        "/etc/init.d/$s" disable
    done
    # No --force: opkg refuses if something else still needs a package.
    for p in $(f_pkgs "$f"); do installed "$p" && opkg remove "$p"; done
    case "$f" in
        contentfilter)
            # The filter engine stays for QoS, so make sure filtering itself is off.
            if [ "$(uci -q get gl_dpi_content_protection.content_protection.enabled)" = 1 ]; then
                uci set gl_dpi_content_protection.content_protection.enabled=0
                uci commit gl_dpi_content_protection
                /etc/init.d/gl_dpi restart
            fi ;;
        tor)
            # Tor leaves a firewall entry pointing at a file that went with it.
            if [ -n "$(uci -q get firewall.tor_skip_local)" ] && [ ! -f /etc/firewall.tor.fw3 ]; then
                uci delete firewall.tor_skip_local
                uci commit firewall
            fi ;;
    esac
    m="$(f_menu "$f")"
    [ -n "$m" ] && rm -f "$MENU/$m.json"
    return 0
}

do_remove() {
    for f in $FEATURES; do picked "$f" && remove_feature "$f"; done
    show_status
    for f in $FEATURES; do picked "$f" && f_present "$f" && return 1; done
    return 0
}

# put one feature back from the firmware's read-only copy in /rom
restore_feature() {
    m="$(f_menu "$1")"
    [ -n "$m" ] && [ -f "/rom$MENU/$m.json" ] && cp "/rom$MENU/$m.json" "$MENU/$m.json"
    restore_packages "$(f_pkgs "$1")"
}

# bring removed packages back from the firmware's read-only copy in /rom
restore_packages() {
    status="$ROOT/usr/lib/opkg/status"
    for p in $1; do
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

# Heavy boot jobs take turns, so the router is not hit by all of them at once.
wait_turn() {
    n=0
    until mkdir /tmp/addons-boot.lock 2>/dev/null; do
        [ -n "\$(find /tmp/addons-boot.lock -mmin +15 2>/dev/null)" ] && rm -rf /tmp/addons-boot.lock && continue
        n=\$((n + 1)); [ \$n -gt 90 ] && return 0
        sleep 10
    done
    echo trim-features >/tmp/addons-boot.lock/who 2>/dev/null
}
end_turn() {
    [ "\$(cat /tmp/addons-boot.lock/who 2>/dev/null)" = trim-features ] && rm -rf /tmp/addons-boot.lock
}

boot() {
    mkdir -p /tmp/addons-boot.q; : >/tmp/addons-boot.q/trim-features
    (
        for try in 1 2 3 4 5 6 7 8; do
            sleep 60
            wait_turn
            out="\$(/bin/sh $APP install 2>&1)"
            rc=\$?
            end_turn
            echo "\$out" | logger -t trim-features
            [ \$rc = 0 ] && break
        done
        rm -f /tmp/addons-boot.q/trim-features
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/trim-features "$BOOT_LINK" || exit 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" "$SEL" >"$KEEP_LIST" || exit 1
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
    list) list_picks ;;
    install) install_hook; do_remove ;;
    set)
        valid "$2" && { [ "$3" = on ] || [ "$3" = off ]; } || { echo "Usage: sh $0 set <feature> on|off. Features: $FEATURES"; exit 2; }
        [ -f "$APP" ] || { echo "Turn Trim features on first."; exit 1; }
        write_sel "$2" "$3" || exit 1
        if [ "$3" = on ]; then
            remove_feature "$2"
            if f_present "$2"; then echo "$(f_label "$2") could not be removed, something else needs it."; exit 1; fi
            echo "$(f_label "$2") is removed."
        else
            restore_feature "$2"
            echo "$(f_label "$2") is back. Reboot the router to finish."
        fi ;;
    uninstall)
        # /rom holds the untouched firmware copy of the menu entries.
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST" "$SEL"
        rmdir "$APP_DIR" 2>/dev/null
        for f in $FEATURES; do restore_feature "$f"; done
        echo "Everything is back. Reboot the router to finish." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|list|install|set <feature> on|off|uninstall|--update]"; exit 2 ;;
esac
