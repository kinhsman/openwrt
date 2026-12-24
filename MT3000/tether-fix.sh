#!/bin/sh
# GL-MT3000 (firmware 4.x): tethering fix. Traffic of the devices behind the router
# leaves with TTL 65 (and IPv6 hop limit 65), so after the phone's own step it is 64,
# the same as traffic of the phone itself.
#
#   sh tether-fix.sh install             switch it on (phone and modem links)
#   sh tether-fix.sh set <link> on|off   links: phone, wifi, wired
#   sh tether-fix.sh check               show the links and how much was changed
#   sh tether-fix.sh uninstall           remove it
#   sh tether-fix.sh --update            get the latest from GitHub and install it again

APP_DIR="/etc/tether-fix"
APP="$APP_DIR/tether-fix.sh"
INIT="/etc/init.d/tether-fix"
BOOT_LINK="/etc/rc.d/S99tether-fix"
KEEP_LIST="/lib/upgrade/keep.d/tether-fix"
SEL="$APP_DIR/links"            # one "<link> on" or "<link> off" per line
HOTPLUG="/etc/hotplug.d/iface/97-tether-fix"
CHAIN="TETHER_FIX"
TTL=65

picked() {
    if [ -f "$SEL" ]; then grep -qx "$1 on" "$SEL"; else [ "$1" = phone ]; fi
}
list_picks() { for l in phone wifi wired; do if picked "$l"; then echo "$l on"; else echo "$l off"; fi; done; }

# GL.iNet's names for its internet connections, IPv6 twins left out
nets() {
    uci -q show network | sed -n 's/^network\.\([A-Za-z0-9_]*\)=interface$/\1/p' | while read -r n; do
        case "$n" in
            *6) ;;
            tethering* | modem*) picked phone && echo "$n" ;;
            wwan*) picked wifi && echo "$n" ;;
            wan | secondwan) picked wired && echo "$n" ;;
        esac
    done
}
devs() {
    for n in $(nets); do
        ubus call "network.interface.$n" status 2>/dev/null | jsonfilter -q -e '@.l3_device'
    done | sort -u
}

# Our own chain, emptied and filled again, so running this twice changes nothing.
# It is hooked in last: GL.iNet's sign-in page script removes rules by number from the top.
rules() {
    want="$(devs)"
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null || continue
        if [ $ipt = iptables ]; then act="-j TTL --ttl-set $TTL"; else act="-j HL --hl-set $TTL"; fi
        $ipt -w -t mangle -N $CHAIN 2>/dev/null
        $ipt -w -t mangle -F $CHAIN || continue
        for d in $want; do $ipt -w -t mangle -A $CHAIN -o "$d" $act; done
        $ipt -w -t mangle -C POSTROUTING -j $CHAIN 2>/dev/null || $ipt -w -t mangle -A POSTROUTING -j $CHAIN
    done
    return 0
}
rules_off() {
    for ipt in iptables ip6tables; do
        command -v $ipt >/dev/null || continue
        while $ipt -w -t mangle -D POSTROUTING -j $CHAIN 2>/dev/null; do :; done
        $ipt -w -t mangle -F $CHAIN 2>/dev/null
        $ipt -w -t mangle -X $CHAIN 2>/dev/null
    done
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    /bin/sh $APP install 2>&1 | logger -t tether-fix
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/tether-fix "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP_DIR/" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}
# The firewall runs it on every start and reload, and a new connection runs it too
# (a phone gets its device name only when it is plugged in).
hook_firewall() {
    if [ "$(uci -q get firewall.tether_fix.path)" != "$APP_DIR/rules" ]; then
        uci -q batch <<EOF
set firewall.tether_fix=include
set firewall.tether_fix.type='script'
set firewall.tether_fix.path='$APP_DIR/rules'
set firewall.tether_fix.reload='1'
commit firewall
EOF
    fi
    printf '#!/bin/sh\nsh %s rules\n' "$APP" >"$APP_DIR/rules"
    printf '#!/bin/sh\n[ "$ACTION" = ifup ] && sh %s rules\n' "$APP" >"$HOTPLUG"
    echo "$HOTPLUG" >>"$KEEP_LIST"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/tether-fix.sh"
self_update() {
    new="/tmp/tether-fix.sh.new"
    echo "Getting the latest tether-fix.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "/tmp/tether-fix.sh.new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "/tmp/tether-fix.sh.new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "/tmp/tether-fix.sh.new"
    return $rc
}

case "$1" in
    install)
        install_hook && hook_firewall && rules || exit 1
        echo "On. Links: $(list_picks | sed -n 's/ on$//p' | tr '\n' ' ')" ;;
    rules) rules ;;
    list) list_picks ;;
    set)
        case "$2/$3" in phone/on | phone/off | wifi/on | wifi/off | wired/on | wired/off) ;;
            *) echo "Usage: sh $0 set phone|wifi|wired on|off"; exit 2 ;; esac
        mkdir -p "$APP_DIR"
        { list_picks | grep -v "^$2 "; echo "$2 $3"; } >"$SEL.new" && mv "$SEL.new" "$SEL" || exit 1
        rules
        echo "$2 is $3." ;;
    check)
        list_picks
        iptables -w -t mangle -nvL $CHAIN 2>/dev/null | awk 'NR > 2 { print $7 ": " $1 " packets set to TTL 65"; n++ } END { if (!n) print "None of these links is connected now." }' ;;
    uninstall)
        rules_off
        uci -q delete firewall.tether_fix && uci commit firewall
        rm -f /etc/rc.d/S99tether-fix /etc/init.d/tether-fix /lib/upgrade/keep.d/tether-fix /etc/hotplug.d/iface/97-tether-fix
        rm -rf /etc/tether-fix
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|set|check|uninstall|--update]"; exit 2 ;;
esac
