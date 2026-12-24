#!/bin/sh
# GL-MT3000 (firmware 4.x): countries that skip the VPN. Sites in the countries you pick
# go straight out, everything else of the devices in your VPN rules stays on the VPN.
#
#   sh country-lists.sh install          add it (nothing changes until you pick a country)
#   sh country-lists.sh set vn on|off    pick a country (two-letter code)
#   sh country-lists.sh check            show the countries and the VPN rules that use them
#   sh country-lists.sh refresh          get fresh lists now (also runs every night)
#   sh country-lists.sh uninstall        take the lists out of the VPN rules and remove it
#   sh country-lists.sh --update         get the latest from GitHub and install it again
#
# It uses GL.iNet's own "all addresses except these" list on each VPN rule, so there is no
# routing code here. A rule that already has a list of its own is left alone.
# IPv4 only. Lists: ipdeny.com.

APP_DIR="/etc/country-lists"
APP="$APP_DIR/country-lists.sh"
INIT="/etc/init.d/country-lists"
BOOT_LINK="/etc/rc.d/S99country-lists"
KEEP_LIST="/lib/upgrade/keep.d/country-lists"
SEL="$APP_DIR/countries"        # one code per line
ZONES="$APP_DIR/zones"
OURS="$APP_DIR/rules"           # tunnel numbers of the VPN rules we added the list to
GL_LISTS="/etc/domain_mac_list" # where GL.iNet keeps the list of each rule
MAX=8000                        # ranges in all: GL.iNet adds them one by one
URL="${COUNTRY_LISTS_URL:-https://www.ipdeny.com/ipblocks/data/aggregated}"
CRON="/etc/crontabs/root"

cron_off() { grep -q '# country-lists$' "$CRON" 2>/dev/null && sed -i '/# country-lists$/d' "$CRON"; }
# cron_on "<when>" <action>: exactly one line for this add-on
cron_on() {
    line="$1 sh $APP $2 >/dev/null 2>&1 # country-lists"
    grep -qxF "$line" "$CRON" 2>/dev/null && return 0
    mkdir -p "${CRON%/*}"; cron_off
    # a last line with no line ending would otherwise be joined to ours
    [ -s "$CRON" ] && [ -n "$(tail -c 1 "$CRON")" ] && echo >>"$CRON"
    echo "$line" >>"$CRON"
    /etc/init.d/cron restart >/dev/null 2>&1
}
valid() { echo "$1" | grep -qE '^[a-z]{2}$'; }
picks() { cat "$SEL" 2>/dev/null; }
all_ranges() { for c in $(picks); do cat "$ZONES/$c" 2>/dev/null; done | sort -u; }

# whole <file>: every line is a real IPv4 range, and the last line is not cut off
whole() {
    [ -s "$1" ] && [ -z "$(tail -c 1 "$1")" ] && awk -F'[./]' '
        !/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ || $1 > 255 || $2 > 255 || $3 > 255 || $4 > 255 || $5 < 8 || $5 > 32 { bad = 1; exit }
        END { exit (bad || NR < 5) }' "$1"
}

# get <code>: fetch a fresh list. A bad one, or one less than half as long as the list
# we have, is thrown away and the old one stays.
get() {
    mkdir -p "$ZONES" || return 1
    rc=1
    if curl -fsS -m 60 --retry 2 -o /tmp/country-lists.new "$URL/$1-aggregated.zone" 2>/dev/null \
        && whole /tmp/country-lists.new; then
        had=0; [ -f "$ZONES/$1" ] && had="$(wc -l <"$ZONES/$1")"
        if [ $(($(wc -l </tmp/country-lists.new) * 2)) -ge "$had" ]; then
            cmp -s /tmp/country-lists.new "$ZONES/$1" || cp /tmp/country-lists.new "$ZONES/$1"
            rc=0
        fi
    fi
    rm -f /tmp/country-lists.new
    [ $rc = 0 ] || echo "$1: could not get a good list."
    return $rc
}

# the VPN rules of GL.iNet's VPN page: "<section> <tunnel number>"
vpn_rules() {
    uci -q -X show route_policy | sed -n 's/^route_policy\.\([A-Za-z0-9_]*\)=rule$/\1/p' | while read -r s; do
        case "$(uci -q get "route_policy.$s.via_type")" in wireguard | openvpn) ;; *) continue ;; esac
        t="$(uci -q get "route_policy.$s.tunnel_id")"
        case "$t" in '' | *[!0-9]*) ;; *) echo "$s $t" ;; esac
    done
}
ours() { grep -qx "$1" "$OURS" 2>/dev/null; }

# swap the addresses in a running rule: no tunnel or connection is touched
live() {
    ipset list -n 2>/dev/null | grep -qx "dst_net$1" || return 0
    { echo "create country_new hash:net family inet"; sed 's/^/add country_new /' "$2"; } >/tmp/country-lists.set
    ipset destroy country_new 2>/dev/null
    ipset restore -exist -file /tmp/country-lists.set && ipset swap country_new "dst_net$1"
    ipset destroy country_new 2>/dev/null
    rm -f /tmp/country-lists.set
}

# Make the VPN rules match the picked countries. Only a rule that gains or loses its list
# makes GL.iNet load its rules again.
apply() {
    all="/tmp/country-lists.all"; all_ranges >"$all"
    n="$(($(wc -l <"$all")))"
    if [ "$n" -gt $MAX ]; then
        rm -f /tmp/country-lists.all
        echo "That is $n address ranges, more than the $MAX this router handles well."; return 1
    fi
    changed=0; keep=""
    mkdir -p "$APP_DIR" "$GL_LISTS"
    # a here-document, not a pipe, so the variables below are still set afterwards
    while read -r s t; do
        [ -n "$t" ] || continue
        f="$GL_LISTS/dst_net$t"; to="$(uci -q get "route_policy.$s.to")"
        if [ "$n" -gt 0 ]; then
            if [ -n "$to" ] && ! { ours "$t" && [ "$to" = "!dst_net$t" ]; }; then echo "VPN rule $t has its own list, left alone."; continue; fi
            keep="$keep $t"
            cmp -s "$all" "$f" || { cp "$all" "$f"; live "$t" "$f"; }
            [ "$to" = "!dst_net$t" ] && continue
            uci set "route_policy.$s.to_type=ipset"
            uci set "route_policy.$s.to=!dst_net$t"
            uci set "route_policy.$s.to_list_external=$f"
            changed=1
        elif ours "$t"; then
            # changed by hand since then? then it is no longer ours to remove
            [ "$to" = "!dst_net$t" ] && [ "$(uci -q get "route_policy.$s.to_list_external")" = "$f" ] || continue
            uci -q delete "route_policy.$s.to_type"
            uci -q delete "route_policy.$s.to"
            uci -q delete "route_policy.$s.to_list_external"
            rm -f "/etc/domain_mac_list/dst_net${t:?}"; changed=1
        fi
    done <<EOF
$(vpn_rules)
EOF
    rm -f /tmp/country-lists.all
    for t in $keep; do echo "$t"; done >"$OURS"
    [ "$changed" = 1 ] || return 0
    uci commit route_policy
    # nothing to load while every VPN rule is off
    for r in $(vpn_rules | cut -d' ' -f1); do
        [ "$(uci -q get "route_policy.$r.enabled")" = 1 ] || continue
        [ -x /usr/bin/rtp2.sh ] && /usr/bin/rtp2.sh >/dev/null 2>&1
        break
    done
    return 0
}

refresh() {
    bad=0
    for c in $(picks); do get "$c" || bad=1; done     # a failed one keeps its old list
    apply || bad=1
    return $bad
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    /bin/sh $APP install 2>&1 | logger -t country-lists
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/country-lists "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP_DIR/" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}
# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/country-lists.sh"
self_update() {
    new="/tmp/country-lists.sh.new"
    echo "Getting the latest country-lists.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "/tmp/country-lists.sh.new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "/tmp/country-lists.sh.new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "/tmp/country-lists.sh.new"
    return $rc
}

case "$1" in
    install)
        install_hook || exit 1
        cron_on "23 3 * * *" refresh
        apply
        if [ -s "$SEL" ]; then echo "On. Skipping the VPN: $(picks | tr '\n' ' ')"
        else echo "Ready. Pick a country: sh $APP set vn on"; fi ;;
    list)
        # the ones on the Add-ons page, then any other picked by hand
        for c in vn sg th tw jp $(picks); do echo "$c"; done | awk '!s[$0]++' | while read -r c; do
            if grep -qx "$c" "$SEL" 2>/dev/null; then echo "$c on"; else echo "$c off"; fi
        done ;;
    set)
        valid "$2" && { [ "$3" = on ] || [ "$3" = off ]; } || { echo "Usage: sh $0 set <two-letter country> on|off"; exit 2; }
        mkdir -p "$APP_DIR"; [ -f "$SEL" ] || : >"$SEL"
        cp "$SEL" "$SEL.old"
        if [ "$3" = on ]; then get "$2" || exit 1; fi
        { grep -vx "$2" "$SEL.old"; [ "$3" = on ] && echo "$2"; } >"$SEL"
        if ! apply; then mv "$SEL.old" "$SEL"; apply >/dev/null; exit 1; fi
        rm -f /etc/country-lists/countries.old
        if [ "$3" = on ]; then echo "$2 skips the VPN now ($(($(wc -l <"$ZONES/$2"))) address ranges)."; else echo "$2 uses the VPN again."; fi ;;
    refresh) refresh ;;
    check)
        for c in $(picks); do echo "$c: $(($(wc -l <"$ZONES/$c"))) address ranges"; done
        [ -s "$SEL" ] || echo "No country picked."
        vpn_rules | while read -r s t; do
            if ours "$t"; then u="uses the lists"; else u="does not use them"; fi
            if [ "$(uci -q get "route_policy.$s.enabled")" = 1 ]; then e=on; else e=off; fi
            echo "VPN rule $(uci -q get "route_policy.$s.name") ($e): $u"
        done ;;
    uninstall)
        : >"$SEL"; apply
        cron_off; /etc/init.d/cron restart >/dev/null 2>&1
        rm -f /etc/rc.d/S99country-lists /etc/init.d/country-lists /lib/upgrade/keep.d/country-lists
        rm -rf /etc/country-lists
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|set|check|refresh|uninstall|--update]"; exit 2 ;;
esac
