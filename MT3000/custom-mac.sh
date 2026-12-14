#!/bin/sh
# custom-mac.sh - GL-MT3000: add "Custom" to the MAC Mode menu so you can type
# your own WAN MAC address (Network > Ethernet Port > WAN settings).
#
#   sh custom-mac.sh install     add it, and add it again after firmware upgrades
#   sh custom-mac.sh uninstall   put the original menu back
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

assert(io.open(arg[2], "wb")):write(s)
LUA
}

apply() {
    tmp="$(mktemp -d)" || return 1
    rc=1
    if ! gzip -dc "$FILE" >"$tmp/old.js"; then
        echo "Menu file not found, nothing changed."
    elif grep -q 'customMac' "$tmp/old.js"; then
        echo "Custom option already there."; rc=0
    elif patch_js "$tmp/old.js" "$tmp/new.js" && gzip -9 -c "$tmp/new.js" >"$FILE.tmp" &&
        chmod 644 "$FILE.tmp" && mv "$FILE.tmp" "$FILE"; then
        echo "Custom option added. Reload the admin panel with Ctrl+F5."; rc=0
    else
        echo "This firmware's menu is different, nothing changed."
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

case "$1" in
    install) install_hook || exit 1; apply ;;
    uninstall)
        # /rom holds the untouched firmware copy.
        cp "/rom$FILE" "$FILE" || exit 1
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST"
        rmdir "$APP_DIR" 2>/dev/null
        echo "Original menu restored." ;;
    *) echo "Usage: sh $0 [install|uninstall]"; exit 2 ;;
esac
