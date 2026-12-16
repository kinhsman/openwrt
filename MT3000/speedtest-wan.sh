#!/bin/sh
# GL-MT3000 (firmware 4.x): a Speedtest button on each connection of the Internet
# page (Ethernet, Repeater, Tethering, Cellular), shown only while it is up.
# The test is Ookla's official command line, tied to that one connection.
#
#   sh speedtest-wan.sh             install (redone after firmware upgrades)
#   sh speedtest-wan.sh check       show what is connected and the last results
#   sh speedtest-wan.sh uninstall   remove it
#
# Ookla's program is downloaded from Ookla on the first test and checked against a
# fixed checksum. It is for personal use: https://www.speedtest.net/about/eula

APP_DIR="/etc/speedtest-wan"
APP="$APP_DIR/speedtest-wan.sh"
CORE="$APP_DIR/speed.lua"
BIN="$APP_DIR/bin/speedtest"
WIDGET="$APP_DIR/widget.js"
RPC="/usr/lib/oui-httpd/rpc/speedtest_wan"      # what the buttons talk to
PAGE="/www/views/gl-sdk4-ui-internet.common.js.gz"
INIT="/etc/init.d/speedtest-wan"
BOOT_LINK="/etc/rc.d/S99speedtest-wan"
KEEP_LIST="/lib/upgrade/keep.d/speedtest-wan"
RUN_DIR="/tmp/speedtest-wan"
URL="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-aarch64.tgz"
TGZ_SHA="3953d231da3783e2bf8904b6dd72767c5c6e533e163d3742fd0437affa431bd3"
BIN_SHA="d99fa13293f658b53eaa79fe81f4b210db39fdfc1e9698f33da3f234a6008df7"
CHANGED=0

reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then rm -f "$1.new"
    else mv "$1.new" "$1" && CHANGED=1; fi
}

sum_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

get_ookla() {
    [ "$(sum_of "$BIN")" = "$BIN_SHA" ] && return 0
    echo "Downloading Ookla's Speedtest..."
    mkdir -p "$APP_DIR/bin" "$RUN_DIR/dl" || return 1
    curl -sSfL -m 90 -o "$RUN_DIR/dl/o.tgz" "$URL" || { echo "[error] Could not download Ookla's Speedtest."; return 1; }
    [ "$(sum_of "$RUN_DIR/dl/o.tgz")" = "$TGZ_SHA" ] || { echo "[error] The download does not match its checksum."; return 1; }
    tar -xzf "$RUN_DIR/dl/o.tgz" -C "$RUN_DIR/dl" speedtest || return 1
    [ "$(sum_of "$RUN_DIR/dl/speedtest")" = "$BIN_SHA" ] || { echo "[error] The program does not match its checksum."; return 1; }
    cp "$RUN_DIR/dl/speedtest" "$BIN" && chmod 755 "$BIN" || return 1
    rm -f "$RUN_DIR/dl/o.tgz" "$RUN_DIR/dl/speedtest"
}

bytes() { cat "/sys/class/net/$1/statistics/rx_bytes" "/sys/class/net/$1/statistics/tx_bytes" 2>/dev/null | awk '{t += $1} END {printf "%.0f", t}'; }

# run_test <device> <kind>: started in the background by the page
run_test() {
    out="$RUN_DIR/out"
    {
        if get_ookla; then
            before="$(bytes "$1")"
            HOME="$APP_DIR" timeout 150 "$BIN" --accept-license --accept-gdpr --progress=yes --interface="$1"
            rc=$?
            after="$(bytes "$1")"
            # proof of which connection carried it
            echo
            echo "Line check: $1 carried $(awk -v a="$after" -v b="$before" 'BEGIN {printf "%.0f", (a - b) / 1000000}') MB"
            [ "$rc" = 143 ] && echo "[error] The test took too long and was stopped."
        fi
    } >"$out" 2>&1
    grep -q 'Upload:.*data used' "$out" && cp "$out" "$APP_DIR/last-$2.txt"
    echo >"$RUN_DIR/done"
    rmdir "$RUN_DIR/lock" 2>/dev/null
}

write_core() {
    put "$CORE" <<'LUA'
-- What the Speedtest buttons on the Internet page talk to.
local cjson = require "cjson"

local DIR = "/etc/speedtest-wan"
local RUN = "/tmp/speedtest-wan"
local KINDS = { "Cable", "Repeater", "Tethering", "Modem" } -- the page's card names
local NAMES = { Cable = { "wan", "secondwan", "usbwan" }, Repeater = { "wwan" }, Tethering = { "tethering" } }

local function sh(cmd)
    local p = io.popen(cmd .. " 2>/dev/null")
    local out = p:read("*a") or ""
    p:close()
    return out
end

local function read(path)
    local f = io.open(path)
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function age(path)
    local t = tonumber(sh("date -r " .. path .. " +%s"))
    return t and os.time() - t or nil
end

-- the network device of a connection that is up, by the page's card name
local function devices()
    local names = {}
    for kind, list in pairs(NAMES) do
        for _, n in ipairs(list) do names[n] = kind end
    end
    local found = {}
    for n in sh("ubus list 'network.interface.*'"):gmatch("network%.interface%.([%w_]+)") do
        local kind = names[n] or (n:match("^modem") and not n:match("_6$") and "Modem")
        if kind and not found[kind] then
            local ok, s = pcall(cjson.decode, sh("ubus call network.interface." .. n .. " status"))
            local dev = ok and s.up == true and s.l3_device
            if type(dev) == "string" and dev:match("^[%w%.%-_]+$") then found[kind] = dev end
        end
    end
    return found
end

-- the test's screen as a terminal shows it: a carriage return redraws the line
local function screen(text)
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        line = line:gsub("%s+$", "")
        line = line:match("([^\r]*)$")
        lines[#lines + 1] = line
    end
    text = table.concat(lines, "\n")
    local start = text:find("Speedtest by Ookla", 1, true)
    if start then text = text:sub(start) end -- skip the first-run licence notice
    return (text:gsub("%s+$", "")):sub(-3000)
end

-- a lock left by a killed test expires
local function busy()
    local a = age(RUN .. "/lock")
    return a ~= nil and a < 240
end

local M = {}

function M.get_status()
    local running, up, last = busy(), {}, {}
    local ok, kept = pcall(cjson.decode, running and read(RUN .. "/up.json") or "")
    local found = not (ok and type(kept) == "table") and devices() or nil
    for _, k in ipairs(KINDS) do
        if found then up[k] = found[k] ~= nil else up[k] = kept[k] == true end
        local f = DIR .. "/last-" .. k .. ".txt"
        local text = read(f)
        if text then last[k] = { text = screen(text), age = age(f) } end
    end
    local kind = (read(RUN .. "/kind") or ""):match("%a+")
    local now
    if kind and (running or read(RUN .. "/done")) then
        now = { kind = kind, running = running, text = screen(read(RUN .. "/out") or "") }
    end
    return { up = up, last = last, now = now }
end

-- just the running test's screen, cheap enough to ask several times a second
function M.get_live()
    local kind = (read(RUN .. "/kind") or ""):match("%a+")
    if not kind then return {} end
    local lock = io.open(RUN .. "/lock")
    if lock then lock:close() end
    local running = lock ~= nil and read(RUN .. "/done") == nil
    return { now = { kind = kind, running = running, text = screen(read(RUN .. "/out") or "") } }
end

function M.start(args)
    local kind = tostring(args and args.kind)
    local found = devices()
    local dev = found[kind]
    if not dev then return { problem = "That connection is not up." } end
    if busy() then return { problem = "A test is already running." } end
    os.execute("mkdir -p " .. RUN .. "; rmdir " .. RUN .. "/lock 2>/dev/null")
    if not sh("mkdir " .. RUN .. "/lock && echo ok"):match("ok") then return { problem = "A test is already running." } end
    os.execute("rm -f " .. RUN .. "/done; : > " .. RUN .. "/out; echo " .. kind .. " > " .. RUN .. "/kind")
    local up = {}
    for _, k in ipairs(KINDS) do up[k] = found[k] ~= nil end
    local f = io.open(RUN .. "/up.json", "w")
    if f then
        f:write(cjson.encode(up))
        f:close()
    end
    os.execute("(export PATH=/usr/sbin:/usr/bin:/sbin:/bin; sh " .. DIR .. "/speedtest-wan.sh run " .. dev .. " " .. kind .. ") </dev/null >/dev/null 2>&1 &")
    return {}
end

return M
LUA
}

write_widget() {
    put "$WIDGET" <<'JS'
(function () {
  var CSS = [
    ".card-item{position:relative}",
    ".wst-open{position:absolute;top:35px;right:66px;z-index:2;display:flex;align-items:center;gap:6px;height:30px;padding:0 14px;border-radius:15px;border:1px solid #5272f7;background:transparent;color:#5272f7;font-size:13px;cursor:pointer}",
    ".wst-open:hover,.wst-open:focus-visible{background:rgba(82,114,247,.12)}",
    "@media(max-width:600px){.wst-open{right:56px;width:30px;padding:0;justify-content:center}.wst-open span{display:none}}",
    ".small-card .wst-open{right:56px;width:30px;padding:0;justify-content:center}.small-card .wst-open span{display:none}",
    ".wst-body{padding:20px}",
    ".wst-dlg{width:740px!important;max-width:96vw!important}",
    ".wst-nums{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;text-align:center}",
    // the firmware's own dialog colours, so it matches every other window in light and dark
    ".wst-dlg .el-dialog__header{padding:0 14px 0 20px}",
    ".wst-dlg .el-dialog__title{color:var(--text-title)}",
    ".wst-head{display:flex;align-items:center;justify-content:space-between;width:100%;color:var(--text-title);font-size:18px}",
    ".wst-x{display:flex;align-items:center;justify-content:center;width:32px;height:32px;padding:0;border:0;border-radius:6px;background:transparent;color:var(--text-regular);cursor:pointer}",
    ".wst-x:hover,.wst-x:focus-visible{background:var(--background-subtitle);color:var(--text-strong)}",
    ".wst-nums b{display:block;font-weight:400;font-size:26px;color:var(--text-strong);font-variant-numeric:tabular-nums}",
    ".wst-nums span{font-size:12px;color:var(--text-regular)}",
    ".wst-where{margin:10px 0;text-align:center;font-size:13px;color:var(--text-regular);min-height:18px}",
    ".wst-out{margin:0;min-height:270px;padding:10px 12px;border-radius:4px;background:var(--background-content);color:var(--text-regular);font:12px/1.5 monospace;white-space:pre-wrap;word-break:break-word;text-align:left}",
    ".wst-note{margin:10px 0 0;font-size:12px;color:var(--text-regular);text-align:center}",
    ".wst-btns{display:flex;justify-content:center;padding-top:16px}",
    // last, so it wins over the rules above on a phone
    "@media(max-width:600px){.wst-body{padding:12px}.wst-out{min-height:0;font-size:10px;padding:8px}.wst-x{width:44px;height:44px}}"
  ].join("");
  var TITLES = { Cable: "Ethernet", Repeater: "Repeater", Tethering: "Tethering", Modem: "Cellular" };
  var last = null, lastAt = 0, waiting = false;

  function rpc(method, args) {
    // the test fills the line, so give replies longer than the page's usual 10 s
    return window.$rpcRequest("call", ["sid", "speedtest_wan", method, args || {}], { timeout: 30000 });
  }
  // the four cards share one answer instead of each asking the router
  function status(fresh) {
    if (fresh || !last || (!waiting && Date.now() - lastAt > 900)) {
      lastAt = Date.now();
      waiting = true;
      last = rpc("get_status");
      last.then(function () { waiting = false; }, function () { waiting = false; last = null; });
    }
    return last;
  }
  function pick(text, re) { var m = re.exec(text || ""); return m ? m[1] : null; }
  function ago(s) {
    return s < 90 ? "just now" : s < 5400 ? Math.round(s / 60) + " min ago" : s < 129600 ? Math.round(s / 3600) + " hours ago" : Math.round(s / 86400) + " days ago";
  }

  return {
    name: "WanSpeed",
    props: { kind: String },
    data: function () { return { s: null, open: false, asking: false }; },
    created: function () { this.poll(true); },
    beforeDestroy: function () { this.gone = true; clearTimeout(this.timer); },
    methods: {
      poll: function (fresh) {
        var vm = this;
        clearTimeout(vm.timer);
        function mine() { return vm.s && vm.s.now && vm.s.now.running && vm.s.now.kind === vm.kind; }
        function next() {
          if (vm.gone) return;
          // Ookla redraws about 10 times a second, so follow it that closely
          vm.timer = setTimeout(vm.poll, vm.open && mine() ? 120 : 5000);
        }
        // while the window is open on a running test, ask only for the test's screen;
        // every 5 seconds do the full check, which also notices a stuck lock
        if (!fresh && vm.open && mine() && Date.now() - (vm.fullAt || 0) < 5000) {
          rpc("get_live").then(function (l) {
            if (!l.now) return;
            vm.s = { up: vm.s.up, last: vm.s.last, now: l.now };
            if (!l.now.running) { vm.fullAt = 0; return status(true).then(function (s) { vm.s = s; }); }
          }).then(next, next);
          return;
        }
        vm.fullAt = Date.now();
        status(fresh).then(function (s) { vm.s = s; next(); }).catch(next);
      },
      start: function () {
        var vm = this;
        vm.asking = true;
        // stays "Testing..." until the router says where the test is
        function settle() { vm.asking = false; vm.poll(); }
        rpc("start", { kind: vm.kind }).then(function (r) {
          if (r.problem) vm.$message.error(r.problem);
          return status(true).then(function (s) { vm.s = s; });
        }).then(settle, settle);
      }
    },
    render: function (h) {
      var vm = this, s = this.s, kind = this.kind;
      if (!s || !TITLES[kind] || !s.up[kind]) return h();
      var now = s.now && s.now.kind === kind ? s.now : null;
      var other = s.now && s.now.running && s.now.kind !== kind;
      var running = !!(now && now.running) || vm.asking;
      var kept = s.last && s.last[kind];
      var text = now ? now.text : kept ? kept.text : "";
      var error = !running && pick(text, /\[error\]\s*(.+)/);
      var down = pick(text, /Download:\s*([\d.]+) Mbps/), up = pick(text, /Upload:\s*([\d.]+) Mbps/);
      var ping = pick(text, /(?:Idle )?Latency:\s*([\d.]+) ms/);
      var server = pick(text, /Server:\s*(.+?)(?:\s*\(id: ?\d+\))?\s*\n/), isp = pick(text, /ISP:\s*(.+)/);
      var where = error || (server ? server + (isp ? " · " + isp : "") : running ? "Starting..." : "No test yet.");
      if (!running && !error && kept && server) where += " · " + (now ? "just now" : ago(kept.age));
      function number(label, value) {
        return h("div", [h("b", [value || "–"]), h("span", [label])]);
      }
      var gauge = h("svg", { attrs: { width: 15, height: 15, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round" } }, [
        h("path", { attrs: { d: "M4 18a9 9 0 1 1 16 0" } }), h("path", { attrs: { d: "M12 14l4-4" } })
      ]);
      return h("div", [
        h("style", [CSS]),
        h("button", {
          staticClass: "wst-open", attrs: { type: "button", title: "Speedtest", "aria-label": "Speedtest " + TITLES[kind] },
          on: { click: function (e) { e.stopPropagation(); vm.open = true; vm.poll(true); } }
        }, [gauge, h("span", ["Speedtest"])]),
        h("el-dialog", {
          attrs: { visible: vm.open, title: "Speedtest: " + TITLES[kind], "custom-class": "wst-dlg", "append-to-body": true, top: "4vh", "show-close": false },
          on: { "update:visible": function (v) { vm.open = v; } }
        }, [
          // our own title row, because the firmware's close icon draws as an empty box here
          h("div", { staticClass: "wst-head", slot: "title" }, [
            h("span", ["Speedtest: " + TITLES[kind]]),
            h("button", { staticClass: "wst-x", attrs: { type: "button", title: "Close", "aria-label": "Close" }, on: { click: function () { vm.open = false; } } }, [
              h("svg", { attrs: { width: 18, height: 18, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round" } }, [
                h("path", { attrs: { d: "M6 6l12 12M18 6L6 18" } })
              ])
            ])
          ]),
          h("div", { staticClass: "wst-body" }, [
          h("div", { staticClass: "wst-nums" }, [number("Download Mbps", down), number("Upload Mbps", up), number("Ping ms", ping)]),
          h("div", { staticClass: "wst-where" }, [where]),
          h("pre", { staticClass: "wst-out" }, [text || "Ookla's own text shows here while the test runs."]),
          h("p", { staticClass: "wst-note" }, ["A test uses real data, over 1 GB on a fast connection."]),
          h("div", { staticClass: "wst-btns" }, [
            h("gl-button", {
              staticClass: "btn-item", attrs: { type: "primary", disabled: running || other }, on: { click: vm.start }
            }, [running ? "Testing..." : other ? "Another test is running" : text ? "Test again" : "Start test"])
          ])
          ])
        ])
      ]);
    }
  };
})()
JS
}

# patch_page <firmware js> <output>: put a button on every connection card
patch_page() {
    lua - "$1" "$2" "$WIDGET" <<'LUA'
local function read(p) return assert(io.open(p, "rb")):read("*a") end
local s, widget = read(arg[1]), read(arg[3]):gsub("%s+$", "")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end
swap([==[components:{CableCard:]==], "components:{WanSpeed:" .. widget .. ",CableCard:")
swap([==[[a(t.name+"Card",{ref:t.name,refInFor:!0,tag:"component"})],1)]==],
     [==[[a(t.name+"Card",{ref:t.name,refInFor:!0,tag:"component"}),a("WanSpeed",{attrs:{kind:t.name}})],1)]==])
assert(io.open(arg[2], "wb")):write(s)
LUA
}

add_buttons() {
    [ -f "$PAGE" ] || { echo "No Internet page on this router."; return 1; }
    tmp="$(mktemp -d)" || return 1
    gzip -dc "$PAGE" >"$tmp/now.js"
    # Already changed once? Start again from the untouched firmware copy.
    if grep -q 'speedtest_wan' "$tmp/now.js"; then gzip -dc "/rom$PAGE" >"$tmp/old.js"
    else cp "$tmp/now.js" "$tmp/old.js"; fi
    if ! patch_page "$tmp/old.js" "$tmp/new.js"; then
        echo "This firmware's Internet page is different, so no button was added."
    elif ! cmp -s "$tmp/new.js" "$tmp/now.js"; then
        gzip -9 -c "$tmp/new.js" >"$PAGE.tmp" && chmod 644 "$PAGE.tmp" && mv "$PAGE.tmp" "$PAGE"
    fi
    rm -f "$tmp/now.js" "$tmp/old.js" "$tmp/new.js" "$PAGE.tmp"
    rmdir "$tmp"
}

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] || { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    [ "$(uname -m)" = aarch64 ] || { echo "This is set up for the GL-MT3000 (aarch64) only."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    CHANGED=0
    write_core
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    [ "$CHANGED" = 1 ] && reload_web
    write_widget
    add_buttons || return 1

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t speedtest-wan\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/speedtest-wan" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    {
        printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST"
        for k in Cable Repeater Tethering Modem; do echo "$APP_DIR/last-$k.txt"; done
    } >"$KEEP_LIST"
}

case "${1:-install}" in
    install)
        install_all || exit 1
        echo "Ready: Internet page, Speedtest button. Reload with Ctrl+F5." ;;
    run)
        run_test "$2" "$3" ;;
    check)
        [ -f "$CORE" ] || { echo "Not installed."; exit 0; }
        lua -e "local s = dofile('$CORE').get_status()
            for _, k in ipairs({ 'Cable', 'Repeater', 'Tethering', 'Modem' }) do
                local t = s.last[k] and s.last[k].text or ''
                print(k .. ': ' .. (s.up[k] and 'connected' or 'not connected') ..
                    (t ~= '' and ('  down ' .. (t:match('Download:%s*([%d%.]+)') or '?') .. ' up ' .. (t:match('Upload:%s*([%d%.]+)') or '?') .. ' Mbps') or ''))
            end" ;;
    uninstall)
        [ -f "/rom$PAGE" ] && cp "/rom$PAGE" "$PAGE"
        rm -f "$RPC" "$BOOT_LINK" "$INIT" "$KEEP_LIST"
        rm -rf /etc/speedtest-wan /tmp/speedtest-wan
        reload_web
        echo "Removed." ;;
    *) echo "Usage: sh $0 [check|install|uninstall]"; exit 2 ;;
esac
