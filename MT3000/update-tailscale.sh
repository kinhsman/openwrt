#!/bin/sh
# update-tailscale.sh - GL-MT3000: replace the firmware's Tailscale with the
# latest stable release from pkgs.tailscale.com, and add an Update button to the
# Tailscale page of the admin panel. It also stops a Tailscale restart from
# sometimes rebooting the router (see "The reboot fix" below).
#
#   sh update-tailscale.sh             update, and redo it after firmware upgrades
#   sh update-tailscale.sh check       show installed and latest versions
#   sh update-tailscale.sh button      only add the Update button and the reboot fix
#   sh update-tailscale.sh uninstall   go back to the firmware's own Tailscale
#   sh update-tailscale.sh --update    get the latest of this script from GitHub (Tailscale itself is not touched)
#
# The download is checksum checked. If Tailscale does not come back online after
# the switch, the previous version is put back.
#
# The reboot fix: this router has a 31-second hardware watchdog (mtk-wdt).
# gl_tailscale's "restart" first burns up to 10s polling for tailscaled to already
# be up, then does a full `/etc/init.d/firewall restart` (flush and rebuild every
# table). Stacked together, that can starve the watchdog ping and hard-reset the
# router. So /usr/bin/gl_tailscale is patched in place: the pointless poll loop is
# dropped and both `firewall restart` calls become `firewall reload`. A firmware
# upgrade puts the original back, so this is applied again on every boot.

BIN="/usr/sbin"
BASE="https://pkgs.tailscale.com/stable"
WORK="/tmp/update-tailscale"
LOG="/tmp/update-tailscale.log"

APP_DIR="/etc/update-tailscale"
APP="$APP_DIR/update-tailscale.sh"
INIT="/etc/init.d/update-tailscale"
BOOT_LINK="/etc/rc.d/S99update-tailscale"
KEEP_LIST="/lib/upgrade/keep.d/update-tailscale"

TARGET="/usr/bin/gl_tailscale"
ORIG="$TARGET.orig"
# the reboot fix used to be its own add-on (fix-tailscale-watchdog-reboot.sh)
OLD_FIX_DIR="/etc/fix-tailscale-watchdog"
OLD_FIX_FILES="/etc/init.d/fix-tailscale-watchdog /etc/rc.d/S98fix-tailscale-watchdog /lib/upgrade/keep.d/fix-tailscale-watchdog"

PAGE="/www/views/gl-sdk4-ui-tailscaleview.common.js.gz"
RPC="/usr/lib/oui-httpd/rpc/ts_update"   # what the button talks to

current() { "$BIN/tailscale" version 2>/dev/null | head -n 1; }
state() { tailscale status --json 2>/dev/null | jsonfilter -e "@.$1" 2>/dev/null; }
online() { [ "$(state BackendState)" = Running ] && [ "$(state Self.Online)" = true ]; }

wait_online() {
    for i in $(seq 1 45); do online && return 0; sleep 2; done
    return 1
}

lookup() {
    json="$(curl -fsSL --max-time 30 "$BASE/?mode=json")" || return 1
    LATEST="$(echo "$json" | jsonfilter -e '@.TarballsVersion')"
    TARBALL="$(echo "$json" | jsonfilter -e '@.Tarballs.arm64')"
    [ -n "$LATEST" ] && [ -n "$TARBALL" ]
}

# Memory is tight (no swap, about 140 MB free). /tmp is RAM, so only the small
# download and a compressed copy of the old version go there. The big files are
# unpacked straight onto flash, one at a time. Keeping all 70 MB or more in /tmp
# froze the router at boot.
download() {
    rm -rf "$WORK"; mkdir -p "$WORK" || return 1
    curl -fsSL --max-time 600 -o "$WORK/$TARBALL" "$BASE/$TARBALL" || return 1
    sum="$(curl -fsSL --max-time 30 "$BASE/$TARBALL.sha256")" || return 1
    echo "$sum  $WORK/$TARBALL" | sha256sum -c - >/dev/null 2>&1 ||
        { echo "Checksum does not match."; return 1; }
    DIR="${TARBALL%.tgz}"
}

# Unpack one program onto flash, check it runs on this router, then rename it into place.
put_new() {
    n="$1"; rm -f "$BIN/$n.new"
    tar -xzOf "$WORK/$TARBALL" "$DIR/$n" >"$BIN/$n.new" && chmod 755 "$BIN/$n.new" || { rm -f "$BIN/$n.new"; return 1; }
    if [ "$n" = tailscaled ]; then "$BIN/$n.new" --version; else "$BIN/$n.new" version; fi >/dev/null 2>&1 ||
        { rm -f "$BIN/$n.new"; return 1; }
    mv -f "$BIN/$n.new" "$BIN/$n"
}

# A small compressed copy of what runs now, in case the new one does not come online.
backup_old() {
    mkdir -p "$WORK/old" && gzip -1 -c "$BIN/tailscaled" >"$WORK/old/tailscaled.gz" || return 1
    if [ -L "$BIN/tailscale" ]; then : >"$WORK/old/tailscale.link"
    else gzip -1 -c "$BIN/tailscale" >"$WORK/old/tailscale.gz"; fi
}

restore_old() {
    for n in tailscaled tailscale; do
        [ -f "$WORK/old/$n.gz" ] || continue
        gzip -dc "$WORK/old/$n.gz" >"$BIN/$n.new" && chmod 755 "$BIN/$n.new" && mv -f "$BIN/$n.new" "$BIN/$n"
    done
    [ -f "$WORK/old/tailscale.link" ] && ln -sf tailscaled "$BIN/tailscale.new" && mv -f "$BIN/tailscale.new" "$BIN/tailscale"
    return 0
}

# Rename into place: a running program cannot be written over.
put() { cp "$1" "$2.new" && chmod 755 "$2.new" && mv -f "$2.new" "$2"; }

# The firmware ships "tailscale" as a link to "tailscaled"; releases ship two files.
install_from() {
    put "$1/tailscaled" "$BIN/tailscaled" || return 1
    if [ -L "$1/tailscale" ]; then
        ln -sf tailscaled "$BIN/tailscale.new" && mv -f "$BIN/tailscale.new" "$BIN/tailscale"
    else
        put "$1/tailscale" "$BIN/tailscale"
    fi
}

restart() {
    [ "$(uci -q get tailscale.settings.enabled)" = 1 ] || return 0
    # GL.iNet's own restart also restores its routes and settings.
    if [ -x /usr/bin/gl_tailscale ]; then /usr/bin/gl_tailscale restart
    else /etc/init.d/tailscale restart; fi
}

swap() {
    was=0; online && was=1
    backup_old || return 1
    if put_new tailscaled && put_new tailscale; then
        restart
        if [ $was = 0 ] || wait_online; then echo "Done. Tailscale is now $(current)."; return 0; fi
    fi
    echo "Tailscale did not come back online, putting the previous version back."
    restore_old
    restart
    echo "Rolled back to $(current)."
    return 1
}

# Backend for the button: logged-in admins only, and it takes no input.
add_rpc() {
    cat >"/tmp/ts_update.$$" <<EOF
local M = {}
local SCRIPT = "$APP"
local FLAG = "/tmp/update-tailscale.running"

local function running()
    local f = io.open(FLAG)
    if f then f:close() return true end
    return false
end

local function output(cmd)
    local p = ngx.pipe.spawn(cmd)
    return p:stdout_read_all() or ""
end

function M.check()
    local out = output({"timeout", "8", "/bin/sh", SCRIPT, "check"})
    local installed, latest = out:match("Installed: (%S+)%s+Latest: (%S+)")
    if not installed then
        installed = output({"timeout", "5", "$BIN/tailscale", "version"}):match("^(%S+)")
    end
    return { installed = installed, latest = latest, running = running() }
end

function M.update()
    if not running() then
        os.execute("touch " .. FLAG .. "; (export PATH=/usr/sbin:/usr/bin:/sbin:/bin; /bin/sh "
            .. SCRIPT .. " update; rm -f " .. FLAG .. ") </dev/null >/tmp/update-tailscale.ui.log 2>&1 &")
    end
    return { running = true }
end

return M
EOF
    if cmp -s "/tmp/ts_update.$$" "$RPC"; then rm -f "/tmp/ts_update.$$"
    else mv "/tmp/ts_update.$$" "$RPC" && chmod 644 "$RPC" && nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; fi
}

patch_page() {
    lua - "$1" "$2" <<'LUA'
local s = assert(io.open(arg[1], "rb")):read("*a")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end
local function after(anchor, extra) swap(anchor, anchor .. extra) end

after([==[data:()=>({]==], [==[tsu:null,tsBusy:!1,]==])

after([==[computed:{...Object(s.c)(["lang","systemStatus"]),]==],
      [==[tsNew(){const t=this.tsu;return!!(t&&t.latest&&t.installed!==t.latest)},tsText(){const t=this.tsu;return t?t.latest?t.installed===t.latest?t.installed+" (latest)":t.installed+", "+t.latest+" available":t.installed||"--":"Checking..."},]==])

after([==[methods:{...Object(s.b)(["changeShowDisableMask","getSystemStatusNow"]),]==],
      [==[tsAsk(t){return o("call",["sid","ts_update",t,{}])},tsCheck(){this.tsAsk("check").then((t=>{this.tsu=t,t.running&&!this.tsBusy&&this.tsWait()})).catch((()=>{this.tsu={}}))},tsWait(){this.tsBusy=!0;const t=()=>setTimeout((()=>{this._isDestroyed||this.tsAsk("check").then((e=>{if(this.tsu=e,e.running)return t();this.tsBusy=!1,e.latest&&e.installed===e.latest?this.$message.success("Tailscale updated to "+e.installed):this.$message.error("Tailscale was not updated, still "+e.installed)})).catch(t)}),5e3);t()},tsUpdate(){this.$alert({content:()=>this.$createElement("p","Update Tailscale to "+this.tsu.latest+"? If you are connected through Tailscale, it drops for about a minute."),title:this.$t("core.caution"),confirmText:"Update",contentType:"vnode",onConfirm:()=>{this.tsBusy=!0,this.tsAsk("update").then((()=>this.tsWait())).catch((()=>this.tsWait()))}})},]==])

swap([==[created(){this.getConfig()},]==], [==[created(){this.getConfig(),this.tsCheck()},]==])

-- a "Version" row under the Enable switch
swap([==[expression:"config.enabled"}})],1)]),t.oldConfig.enabled&&t.config.enabled?[]==],
     [==[expression:"config.enabled"}})],1)]),e("li",{staticClass:"ts-version"},[e("div",[t._v("Version")]),e("div",{staticStyle:{flex:"1","max-width":"none",display:"flex","align-items":"center","justify-content":"flex-end","flex-wrap":"wrap",gap:"12px"}},[e("span",[t._v(t._s(t.tsText))]),t.tsNew||t.tsBusy?e("gl-button",{staticStyle:{margin:"0"},attrs:{type:"primary",size:"small",disabled:t.tsBusy},on:{click:t.tsUpdate}},[t._v(t._s(t.tsBusy?"Updating...":"Update"))]):t._e()],1)]),t.oldConfig.enabled&&t.config.enabled?[]==])

assert(io.open(arg[2], "wb")):write(s)
LUA
}

add_button() {
    [ -f "$PAGE" ] || return 0
    add_rpc || return 1
    tmp="$(mktemp -d)" || return 1
    gzip -dc "$PAGE" >"$tmp/now.js"
    # Already changed once? Start again from the untouched firmware copy.
    if grep -q 'ts_update' "$tmp/now.js"; then gzip -dc "/rom$PAGE" >"$tmp/old.js"
    else cp "$tmp/now.js" "$tmp/old.js"; fi
    if ! patch_page "$tmp/old.js" "$tmp/new.js"; then
        echo "This firmware's Tailscale page is different, no button added."
    elif ! cmp -s "$tmp/new.js" "$tmp/now.js"; then
        gzip -9 -c "$tmp/new.js" >"$PAGE.tmp" && chmod 644 "$PAGE.tmp" && mv "$PAGE.tmp" "$PAGE" &&
            echo "Update button added to the Tailscale page. Reload with Ctrl+F5."
    fi
    rm -rf "$tmp" "$PAGE.tmp"
}

patched() { grep -q "firewall reload" "$TARGET" 2>/dev/null; }

apply_fix() {
    [ -f "$TARGET" ] || { echo "No $TARGET on this router, no reboot fix."; return 1; }
    patched && return 0
    [ -f "$ORIG" ] || cp "$TARGET" "$ORIG" || return 1
    # Always derive from the untouched original so re-running this is safe.
    sed -e '/for count in `seq 1 10`/,/^    done$/d' \
        -e 's#/etc/init\.d/firewall restart#/etc/init.d/firewall reload#' \
        "$ORIG" >"$TARGET.new" || return 1
    chmod 755 "$TARGET.new" && mv -f "$TARGET.new" "$TARGET" || return 1
    echo "Reboot fix applied: pre-restart poll loop removed, firewall restart -> reload."
}

# the old separate add-on's boot script and copy are not needed any more
migrate_old_fix() {
    [ -d "$OLD_FIX_DIR" ] || [ -f /etc/init.d/fix-tailscale-watchdog ] || return 0
    rm -f $OLD_FIX_FILES
    rm -rf "$OLD_FIX_DIR"
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first."; return 1; }
    mkdir -p "$APP_DIR" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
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
    echo update-tailscale >/tmp/addons-boot.lock/who 2>/dev/null
}
end_turn() {
    [ "\$(cat /tmp/addons-boot.lock/who 2>/dev/null)" = update-tailscale ] && rm -rf /tmp/addons-boot.lock
}
# Switching Tailscale restarts it and copies 70 MB onto flash. Do it only when the
# firmware has finished its own start-up work (no package work, low load), for up to 10 minutes.
wait_quiet() {
    n=0; q=0
    while [ \$n -lt 60 ]; do
        n=\$((n + 1))
        l=\$(cut -d. -f1 /proc/loadavg)
        u=\$(cut -d. -f1 /proc/uptime)
        if [ -z "\$(ps | grep '[o]pkg ')" ] && [ "\${l:-9}" -lt 2 ] && [ "\${u:-0}" -gt 240 ]; then q=\$((q + 1)); else q=0; fi
        [ \$q -ge 3 ] && return 0
        sleep 10
    done
}

boot() {
    /bin/sh $APP button 2>&1 | logger -t update-tailscale
    # A link means a firmware upgrade put the old Tailscale back.
    [ -L $BIN/tailscale ] || return 0
    mkdir -p /tmp/addons-boot.q; : >/tmp/addons-boot.q/update-tailscale
    (
        for try in 1 2 3 4 5; do
            sleep 90
            wait_turn
            wait_quiet
            /bin/sh $APP 2>&1 | logger -t update-tailscale
            end_turn
            [ -L $BIN/tailscale ] || break
        done
        rm -f /tmp/addons-boot.q/update-tailscale
    ) >/dev/null 2>&1 </dev/null &
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/update-tailscale "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST" || return 1
    migrate_old_fix
    apply_fix
    add_button
}

update() {
    [ "$(uname -m)" = aarch64 ] || { echo "Only for 64-bit ARM routers like the MT3000."; exit 1; }
    lookup || { echo "Could not reach pkgs.tailscale.com."; exit 1; }
    echo "Installed: $(current)   Latest: $LATEST"
    if [ "$(current)" = "$LATEST" ]; then echo "Already up to date."; install_hook; exit; fi

    echo "Downloading..."
    download || { echo "Download failed, nothing changed."; rm -rf "$WORK"; exit 1; }
    # One file is written at a time, so room for the biggest one (about 45 MB) is enough.
    free="$(df -k "$BIN" | tail -n 1 | awk '{print $(NF-2)}')"
    [ "$free" -gt 60000 ] || { echo "Not enough space, nothing changed."; rm -rf "$WORK"; exit 1; }
    install_hook || exit 1

    echo "Switching now. If you are connected through Tailscale, this drops for a minute."
    echo "The result is also saved in $LOG."
    # Runs on even if your session drops.
    ( trap '' HUP INT; swap; rc=$?; rm -rf "$WORK"; exit $rc ) >"$LOG" 2>&1 </dev/null &
    wait $!
    rc=$?
    cat "$LOG"
    exit $rc
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/update-tailscale.sh"
self_update() {
    new="/tmp/update-tailscale.sh.new"
    echo "Getting the latest update-tailscale.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "$new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "$new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" button; rc=$?
    rm -f "$new"
    return $rc
}

case "${1:-update}" in
    update) update ;;
    button) install_hook ;;
    check)
        lookup || { echo "Could not reach pkgs.tailscale.com."; exit 1; }
        echo "Installed: $(current)   Latest: $LATEST"
        patched && echo "Reboot fix: on" || echo "Reboot fix: off" ;;
    uninstall)
        rm -f "$BOOT_LINK" "$INIT" "$APP" "$KEEP_LIST" "$RPC"
        cp "/rom$PAGE" "$PAGE"
        rmdir "$APP_DIR" 2>/dev/null
        # /rom holds the firmware's untouched copy.
        ( trap '' HUP INT; install_from "/rom$BIN" && restart ) >"$LOG" 2>&1 </dev/null &
        wait $!
        # after the restart above, so that it used the shorter restart too
        [ -f "$ORIG" ] && cp "$ORIG" "$TARGET" && rm -f "$ORIG"
        migrate_old_fix
        echo "Back to the firmware's Tailscale $(current)." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|button|uninstall|--update]"; exit 2 ;;
esac
