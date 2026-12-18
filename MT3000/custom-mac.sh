#!/bin/sh
# custom-mac.sh - GL-MT3000: add "Custom" to the MAC Mode menu so you can type
# your own WAN MAC address (Network > Ethernet Port > WAN settings), and show a
# Factory / Clone / Custom / Random badge next to the address on that page.
#
#   sh custom-mac.sh install     add it, and add it again after firmware upgrades
#   sh custom-mac.sh uninstall   put the original menu back
#   sh custom-mac.sh --update    get the latest from GitHub and install it again
#
# Built against firmware 4.11.4. If a later firmware changes the menu, the script
# leaves it untouched and says so.

FILE="/www/views/gl-sdk4-ui-ethernet-port.common.js.gz"
APP_DIR="/etc/custom-mac"
APP="$APP_DIR/custom-mac.sh"
INIT="/etc/init.d/custom-mac"
BOOT_LINK="/etc/rc.d/S99custom-mac"
KEEP_LIST="/lib/upgrade/keep.d/custom-mac"

# "Custom" saves as GL.iNet's own "clone" mode, so the router's backend and the
# address check stay exactly as shipped. Only the page changes.
patch_js() {
    lua - "$1" "$2" <<'LUA'
local s = assert(io.open(arg[1], "rb")):read("*a")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end

-- the new menu entry
swap([[value:"clone"},{label:this.$t("internet.random_btn")]],
     [[value:"clone"},{label:"Custom",value:"custom"},{label:this.$t("internet.random_btn")]])

-- what the menu shows and stores
swap([[model:{value:t.form.macaddr.mode,callback:function(e){t.$set(t.form.macaddr,"mode",e)},expression:"form.macaddr.mode"}]],
     [[model:{value:"clone"===t.form.macaddr.mode&&t.form.customMac?"custom":t.form.macaddr.mode,callback:function(e){t.$set(t.form,"customMac","custom"===e),t.$set(t.form.macaddr,"mode","custom"===e?"clone":e)},expression:"form.macaddr.mode"}]])

-- a plain text box for the address
swap([=[["clone"===t.form.macaddr.mode?e("div",{staticClass:"mac-clone-field"},[]=],
     [=[["clone"===t.form.macaddr.mode&&t.form.customMac?e("div",{key:"mac-custom",staticClass:"mac-clone-field"},[e("el-input",{staticClass:"inp",attrs:{placeholder:"AA:BB:CC:DD:EE:FF",maxlength:17},on:{change:t.touchCloneMacField},model:{value:t.form.macCloneAddr,callback:function(e){t.$set(t.form,"macCloneAddr",e)},expression:"form.macCloneAddr"}})],1):"clone"===t.form.macaddr.mode?e("div",{staticClass:"mac-clone-field"},[]=])

-- reopen as "Custom" when the saved address is not one of the known devices
swap([[this.$set(this.form,"macCloneAddr",this.firstClientMac||"")}}catch(t){}},getFormData(){const t=this.$deepCopy(this.form);]],
     [[this.$set(this.form,"macCloneAddr",this.firstClientMac||""),t&&!this.clientList.some((e=>e.mac===t))&&this.$set(this.form,"customMac",!0)}}catch(t){}},getFormData(){const t=this.$deepCopy(this.form);delete t.customMac;]])

-- badge: the router saves Custom as "clone", so an address that belongs to no
-- known device reads as Custom (same rule the settings window uses)
swap([=[this.ports=r.map((t=>{const e=a.find((e=>e.name===t.name))||{};return{...t,...e}}))}catch(t){}}]=],
     [=[const n=await x("call",["sid","clients","get_list",{}]).catch((()=>null)),o=(n&&n.clients||[]).map((t=>String(t.mac).toUpperCase()));this.ports=r.map((t=>{const e=a.find((e=>e.name===t.name))||{},r={...t,...e},n=r.macaddr;return n&&(r.macBadge="default"===n.mode?"Factory":"random"===n.mode?"Random":"clone"===n.mode?o.includes(String(n.macaddr).toUpperCase())?"Clone":"Custom":""),r}))}catch(t){}}]=])

swap([=[t._v(t._s(t.formatCell("value",t.isWanMode(r.mode)?t.wanMac(r.macaddr):"").text))])]]=],
     [=[t._v(t._s(t.formatCell("value",t.isWanMode(r.mode)?t.wanMac(r.macaddr):"").text))]),t.isWanMode(r.mode)&&r.macBadge?e("span",{staticClass:"mac-badge",staticStyle:{display:"inline-block","margin-left":"8px",padding:"0 8px","font-size":"12px","line-height":"18px","white-space":"nowrap","vertical-align":"middle",border:"1px solid var(--primary)","border-radius":"9px",color:"var(--primary)"}},[t._v(t._s(r.macBadge))]):t._e()]]=])

assert(io.open(arg[2], "wb")):write(s)
LUA
}

apply() {
    tmp="$(mktemp -d)" || return 1
    rc=1
    if ! gzip -dc "$FILE" >"$tmp/now.js"; then
        echo "Menu file not found, nothing changed."
    else
        # Already changed once? Start again from the untouched firmware copy, so
        # a newer version of this script replaces an older one.
        if grep -q 'customMac' "$tmp/now.js"; then gzip -dc "/rom$FILE" >"$tmp/old.js"
        else cp "$tmp/now.js" "$tmp/old.js"; fi
        if ! patch_js "$tmp/old.js" "$tmp/new.js"; then
            echo "This firmware's menu is different, nothing changed."
        elif cmp -s "$tmp/new.js" "$tmp/now.js"; then
            echo "Already up to date."; rc=0
        elif gzip -9 -c "$tmp/new.js" >"$FILE.tmp" && chmod 644 "$FILE.tmp" && mv "$FILE.tmp" "$FILE"; then
            echo "MAC menu updated. Reload the admin panel with Ctrl+F5."; rc=0
        fi
    fi
    rm -rf "$tmp" "$FILE.tmp"
    return $rc
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; return 1; }
    mkdir -p "$APP_DIR" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99

boot() {
    /bin/sh $APP install 2>&1 | logger -t custom-mac
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/custom-mac "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/custom-mac.sh"
self_update() {
    new="/tmp/custom-mac.sh.new"
    echo "Getting the latest custom-mac.sh from GitHub..."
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

case "$1" in
    install) install_hook || exit 1; apply ;;
    uninstall)
        # /rom holds the untouched firmware copy.
        cp "/rom$FILE" "$FILE" || exit 1
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST"
        rmdir "$APP_DIR" 2>/dev/null
        echo "Original menu restored." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|uninstall|--update]"; exit 2 ;;
esac
