#!/bin/sh
# GL-MT3000 (firmware 4.x): VPN watchdog. A WireGuard or AmneziaWG tunnel whose server
# has gone quiet is restarted by itself. Only that tunnel, never the whole network.
#
#   sh vpn-watchdog.sh install      check every minute
#   sh vpn-watchdog.sh check        show each tunnel now (restarts nothing)
#   sh vpn-watchdog.sh uninstall    remove it
#   sh vpn-watchdog.sh --update     get the latest from GitHub and install it again
#
# GL.iNet sets every tunnel to say hello every 25 seconds. A healthy one therefore
# shakes hands again about every 2 minutes. No handshake for 4 minutes means it is dead.

APP_DIR="/etc/vpn-watchdog"
APP="$APP_DIR/vpn-watchdog.sh"
INIT="/etc/init.d/vpn-watchdog"
BOOT_LINK="/etc/rc.d/S99vpn-watchdog"
KEEP_LIST="/lib/upgrade/keep.d/vpn-watchdog"
STATE="/tmp/vpn-watchdog"
QUIET=240      # seconds without a handshake
WAIT=300       # seconds between two restarts of the same tunnel
CRON="/etc/crontabs/root"

cron_off() { grep -q '# vpn-watchdog$' "$CRON" 2>/dev/null && sed -i '/# vpn-watchdog$/d' "$CRON"; }
# cron_on "<when>" <action>: exactly one line for this add-on
cron_on() {
    line="$1 sh $APP $2 >/dev/null 2>&1 # vpn-watchdog"
    grep -qxF "$line" "$CRON" 2>/dev/null && return 0
    mkdir -p "${CRON%/*}"; cron_off
    # a last line with no line ending would otherwise be joined to ours
    [ -s "$CRON" ] && [ -n "$(tail -c 1 "$CRON")" ] && echo >>"$CRON"
    echo "$line" >>"$CRON"
    /etc/init.d/cron restart >/dev/null 2>&1
}
tunnels() {
    uci -q show network | sed -n "s/^network\.\([A-Za-z0-9_]*\)\.proto='wgclient'$/\1/p" | while read -r n; do
        [ "$(uci -q get "network.$n.disabled")" = 1 ] || echo "$n"
    done
}

# seconds since the last handshake; nothing when the tunnel is not there, "never" before the first
quiet_for() {
    h="$( { wg show "$1" latest-handshakes || awg show "$1" latest-handshakes; } 2>/dev/null | awk '$2 > m { m = $2 } END { if (NR) print m + 0 }')"
    [ -n "$h" ] || return 0
    if [ "$h" = 0 ]; then echo never; else echo $(($(date +%s) - h)); fi
}

# is there internet without the VPN? If not, the tunnel is not to blame.
internet() {
    dev="$(ip route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
    [ -n "$dev" ] || return 1
    for a in 1.1.1.1 8.8.8.8; do ping -c 2 -W 2 -q -I "$dev" "$a" >/dev/null 2>&1 && return 0; done
    return 1
}

run() {
    mkdir -p "$STATE"
    now="$(cut -d. -f1 /proc/uptime)"   # time since start: the clock can jump when the router first gets internet
    for n in $(tunnels); do
        q="$(quiet_for "$n")"
        # No device, or no handshake yet: GL.iNet is starting it. Give it the same time as a quiet one.
        case "$q" in
            '' | never)
                [ -s "$STATE/$n.new" ] || echo "$now" >"$STATE/$n.new"
                [ $((now - $(cat "$STATE/$n.new"))) -ge $QUIET ] || continue ;;
            *) : >"$STATE/$n.new"; [ "$q" -ge $QUIET ] || continue ;;
        esac
        last="$(cat "$STATE/$n.last" 2>/dev/null)"
        [ -n "$last" ] && [ $((now - last)) -lt $WAIT ] && continue
        internet || { logger -t vpn-watchdog "$n is quiet, but so is the internet: left alone"; continue; }
        echo "$now" >"$STATE/$n.last"; : >"$STATE/$n.new"
        logger -t vpn-watchdog "$n: last handshake ${q:-never} (seconds ago), restarting just that tunnel"
        ifup "$n"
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
    /bin/sh $APP install 2>&1 | logger -t vpn-watchdog
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/vpn-watchdog "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP_DIR/" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}
# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/vpn-watchdog.sh"
self_update() {
    new="/tmp/vpn-watchdog.sh.new"
    echo "Getting the latest vpn-watchdog.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "/tmp/vpn-watchdog.sh.new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "/tmp/vpn-watchdog.sh.new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "/tmp/vpn-watchdog.sh.new"
    return $rc
}

case "$1" in
    install)
        install_hook || exit 1
        cron_on "* * * * *" run
        echo "Watching. Log: logread | grep vpn-watchdog" ;;
    run) run ;;
    check)
        t="$(tunnels)"
        [ -n "$t" ] || { echo "No WireGuard tunnel is switched on."; exit 0; }
        for n in $t; do
            q="$(quiet_for "$n")"
            case "$q" in '') echo "$n: not started" ;; never) echo "$n: no handshake yet" ;; *) echo "$n: last handshake $q seconds ago" ;; esac
        done ;;
    uninstall)
        cron_off; /etc/init.d/cron restart >/dev/null 2>&1
        rm -f /etc/rc.d/S99vpn-watchdog /etc/init.d/vpn-watchdog /lib/upgrade/keep.d/vpn-watchdog
        rm -rf /etc/vpn-watchdog /tmp/vpn-watchdog
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|check|uninstall|--update]"; exit 2 ;;
esac
