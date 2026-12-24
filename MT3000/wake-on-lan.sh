#!/bin/sh
# GL-MT3000 (firmware 4.x): Wake on LAN. Adds a "wol" command that wakes a computer.
#
#   sh wake-on-lan.sh install       add the command
#   sh wake-on-lan.sh uninstall     remove it (and the saved names)
#   sh wake-on-lan.sh --update      get the latest from GitHub and install it again
#
#   wol add nas aa:bb:cc:dd:ee:ff   save a name
#   wol nas                         wake it (an address works too)
#   wol list                        show the saved names
#   wol del nas                     forget it

APP_DIR="/etc/wake-on-lan"
APP="$APP_DIR/wake-on-lan.sh"
INIT="/etc/init.d/wake-on-lan"
BOOT_LINK="/etc/rc.d/S99wake-on-lan"
KEEP_LIST="/lib/upgrade/keep.d/wake-on-lan"
CMD="/usr/bin/wol"
NAMES="$APP_DIR/names"         # "<name> <address>" per line

is_mac() { echo "$1" | grep -qiE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; }

# The "magic packet": 6 bytes of ff, then the address 16 times. Sent to everyone on the LAN.
send() {
    to="$(ip -4 addr show br-lan 2>/dev/null | sed -n 's/.* brd \([0-9.]*\) .*/\1/p' | head -n 1)"
    [ -n "$to" ] || { echo "The LAN has no address."; return 1; }
    lua - "$1" "$to" <<'LUA'
local bytes = arg[1]:gsub(":", ""):gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end)
local packet = string.rep(string.char(255), 6) .. bytes:rep(16)
local s = assert(require("socket").udp())
assert(s:setoption("broadcast", true))
local sent = 0
for _, port in ipairs({ 9, 7 }) do if s:sendto(packet, arg[2], port) then sent = sent + 1 end end
os.exit(sent > 0 and 0 or 1)
LUA
}

wol() {
    case "$1" in
        add)
            echo "$2" | grep -qE '^[A-Za-z0-9_-]{1,32}$' && is_mac "$3" || { echo "Usage: wol add <name> aa:bb:cc:dd:ee:ff"; return 2; }
            case "$2" in add | del | list) echo "Pick another name."; return 2 ;; esac
            { grep -v "^$2 " "$NAMES" 2>/dev/null; echo "$2 $(echo "$3" | tr 'A-F' 'a-f')"; } >"$NAMES.new"
            mv "$NAMES.new" "$NAMES" && echo "Saved $2." ;;
        del)
            grep -q "^$2 " "$NAMES" 2>/dev/null || { echo "No such name."; return 1; }
            grep -v "^$2 " "$NAMES" >"$NAMES.new"; mv "$NAMES.new" "$NAMES"; echo "Forgot $2." ;;
        list) if [ -s "$NAMES" ]; then cat "$NAMES"; else echo "No names saved yet."; fi ;;
        '') echo "Usage: wol <name or address> | wol add <name> <address> | wol list | wol del <name>"; return 2 ;;
        *)
            mac="$1"
            is_mac "$mac" || mac="$(awk -v n="$1" '$1 == n { print $2 }' "$NAMES" 2>/dev/null)"
            [ -n "$mac" ] || { echo "No such name: $1. Try: wol list"; return 1; }
            if send "$mac"; then echo "Sent to $1."; else echo "Could not send."; return 1; fi ;;
    esac
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    /bin/sh $APP install 2>&1 | logger -t wake-on-lan
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/wake-on-lan "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP_DIR/" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}
# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/wake-on-lan.sh"
self_update() {
    new="/tmp/wake-on-lan.sh.new"
    echo "Getting the latest wake-on-lan.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "/tmp/wake-on-lan.sh.new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "/tmp/wake-on-lan.sh.new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "/tmp/wake-on-lan.sh.new"
    return $rc
}

case "$1" in
    install)
        install_hook || exit 1
        printf '#!/bin/sh\nexec sh %s wol "$@"\n' "$APP" >"$CMD" && chmod 755 "$CMD" || exit 1
        echo "Ready. Type: wol add <name> <address>, then: wol <name>" ;;
    wol) shift; wol "$@" ;;
    uninstall)
        rm -f /usr/bin/wol /etc/rc.d/S99wake-on-lan /etc/init.d/wake-on-lan /lib/upgrade/keep.d/wake-on-lan
        rm -rf /etc/wake-on-lan
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|uninstall|--update]"; exit 2 ;;
esac
