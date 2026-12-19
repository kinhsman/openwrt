#!/bin/sh
# This add-on is now called cloudflare-integration.sh. This small file only passes
# the call on, so routers that still update from the old name keep working.
URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-integration.sh"
case "${1:-install}" in
    install|check|uninstall|--update)
        new="/tmp/cloudflare-integration.sh.fwd"
        if ! wget -qO "$new" "$URL"; then rm -f "$new"; echo "Could not download it, nothing changed."; exit 1; fi
        if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' || ! sh -n "$new" 2>/dev/null; then
            rm -f "$new"; echo "The download is not a whole script, nothing changed."; exit 1
        fi
        sh "$new" "${1:-install}"; rc=$?
        rm -f "$new"
        exit $rc ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
