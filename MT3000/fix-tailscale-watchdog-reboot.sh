#!/bin/sh
# fix-tailscale-watchdog-reboot.sh - now part of update-tailscale.sh (the Tailscale
# updater add-on). This small file only forwards, so old install and update lines
# keep working. It downloads update-tailscale.sh and applies the reboot fix with
# the Update button. It does not touch Tailscale itself.
#
#   sh fix-tailscale-watchdog-reboot.sh             apply the fix
#   sh fix-tailscale-watchdog-reboot.sh check       show whether it is on
#   sh fix-tailscale-watchdog-reboot.sh uninstall   how to remove it
#   sh fix-tailscale-watchdog-reboot.sh --update    same as apply

NEW_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/update-tailscale.sh"

forward() {
    new="/tmp/update-tailscale.sh.fwd"
    if ! wget -qO "$new" "$NEW_URL"; then
        rm -f "$new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "$new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    sh "$new" "$1"; rc=$?
    rm -f "$new"
    return $rc
}

case "${1:-apply}" in
    apply|install|--update) forward button ;;
    check) forward check ;;
    uninstall)
        echo "The reboot fix is part of the Tailscale updater now."
        echo "To remove both: sh /etc/update-tailscale/update-tailscale.sh uninstall" ;;
    *) echo "Usage: sh $0 [apply|check|uninstall|--update]"; exit 2 ;;
esac
