#!/bin/sh
# GL-MT3000 (firmware 4.x): a Speedtest button on each connection of the Internet
# page (Ethernet, Repeater, Tethering, Cellular), shown only while it is up.
# The test is Ookla's official command line, tied to that one connection.
#
#   sh speedtest-wan.sh             install (redone after firmware upgrades)
#   sh speedtest-wan.sh check       show what is connected and the last results
#   sh speedtest-wan.sh uninstall   remove it
#   sh speedtest-wan.sh --update    get the latest from GitHub and install it again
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
            # the address this connection shows to the internet (Cloudflare's own check)
            ip="$(curl -s -m 6 --interface "$1" https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p')"
            case "$ip" in *[!0-9a-fA-F.:]*|"") ;; *) echo "Public IP: $ip" ;; esac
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
    // the window is always dark, like Ookla's own page
    // thin digits: Oswald ExtraLight (SIL Open Font License) cut down to 0-9 . and -
    '@font-face{font-family:WstDigits;font-weight:200;src:url(data:font/woff2;base64,d09GMgABAAAAAASwAA8AAAAAB+QAAARYAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGyAcKgZgP1NUQVQqAEARCAqIfIdIATYCJAM0CxwABCAFWAcgDAcbEAYABp6H77Q/d2aqSSVlN23ADVRxAX49G8XXAxn/n3vHtbGo8zkaSzDxRN65jbFsjIUf9YNHa9HYxwNJJRBMdS4kA9RrmaUdw8NTEECnmFLE4fIPk4gGEIvhrBxlLfUo3FK3rd63g3wmj/manMjfxIFyijIO+GIuMkunTOFMhaN2rD+4j6dowajd/P8HENcih3mMYlMbTylHRRASESAbAYpRDm7ctO+2KuoivASWAZUNLWK5RjMv3iWMTCvG+tMttMdvjr2NEA9AMgYEicVIAyAFgEIgE+QQyL+Np9n3h/cp06uid8vMTCszGdTa6oyE8vTU6nRNW33K0pKoRy8vG05dXEQ5amFh9NR3l1GVpTf0U15bWG/xbUPceTc9dF22XPjgo7cWGeINMnWnxiksWL4cXTK4GNXm8RRGso6J4aijuHzx9TX3q+zk6CmnXMFTTzWrtLQwfNRRHT3juP71HDNSRJcpg2ZAZ9KgZiPDxXsTVU15qVlXU9CVW99UkyMm6xRIjm0aLy3AjTDOhVLwZJ97KJusPXPJksIhPcmzTz5a90Js1xQ81z/8uFbwZrb3vtcWLDL1IBbRTxnWDO6jy7ScNSvnLegw64s6JxfjefJg8/XFwJgYEN0bGSjb6lzjqtgcNbk9UVOcdK1xorQy7q3vPitvuG9vX1C9srvryvxXap99Fjd8dNrv7d/sbn02Lf//u1sb6a3/cOT4Jk9hqNM9GDIZX8+NaCnd6b66NcPt9vGJrfPtJcMtwePfNTe08J0+4G2rGF6R1ikpSmqe1dpY+0RlyBMxbnAjOdJm/7B7RXTS0T3msFpthCRJ6UwxVgyHWu2Dge7qif5p61zS+b6qEZetZkPESOdff3f9+N8gsx2zf/3e8Mw9/JBo8rZUTju6jXmeaFP7dO6sb6Rwdn1D2eXHN11W2/rPyvh3O4wuY/muYXv2mmaLrZS/dEuwr3p7ZLWnekOw12zy1VWHBiVDuib67IPVt1f6nLeavCVNNn9L2ZYZX/XmcJ+9uemK0vCqQObUIWN+yTk3XhgqHj+G/df9F988UKQfm8ZfuiPcV7XWZsrzbXuwbs46N9RfPhnsttv9PeVTxqhlOlz34HS+z2SrWhvuszXWX10WtPcXhM789dc7C0L99vLg3XVXfDyZ5+2IDnjNlgFvtCPXe4SYbgrU1UQGJL0+xlUzU2L8raOk1+ZrKd8qq9kU/QJLoK9qW3S1u3Kjr9d+fNs3/14YLhpb09h4d2nYFciYOgnbppWbqP2h+Y1mABBAK5zV7rjs1rk002+JqvolwOLXV60H+MJzKJns2G/yvNoFxKMorf+koLKDIaUWKNu5UlZ/AJMSh0u8dMpX9MpnOOQ7+uU9XPIjLjmGbPkFq/yGlbuxSRF1CJDCICoAQpun0oiKaEkopMK7jkAyqZsJ2RQSZT0b2c82VrOHsenaPCc3sQ8nh9iHK1bjj6g4c7HL6KT7IYkdf5d2OgAA) format("woff2")}',
    ".wst-dlg{width:520px!important;max-width:96vw!important;background:#121212!important;border-radius:14px!important;overflow:hidden;color:#f2f2f4}",
    ".wst-dlg .el-dialog__header{padding:10px 12px 0 22px;background:transparent!important;border:0!important}",
    ".wst-dlg .el-dialog__body{padding:0!important;background:transparent!important;color:#f2f2f4!important}",
    ".wst-head{display:flex;align-items:center;justify-content:space-between;width:100%;color:#9a9aa5;font-size:16px}",
    ".wst-head .wst-sub{color:#6e6e78;font-size:13px}",
    ".wst-x{display:flex;align-items:center;justify-content:center;width:32px;height:32px;padding:0;border:0;border-radius:6px;background:transparent;color:#9a9aa5;cursor:pointer}",
    ".wst-x:hover,.wst-x:focus-visible{background:#26262c;color:#fff}",
    ".wst-body{position:relative;padding:10px 22px 34px}",
    ".wst-tiles{display:grid;grid-template-columns:repeat(2,170px);justify-content:center;gap:18px}",
    ".wst-tile{display:flex;flex-direction:column;min-height:120px;padding:10px 14px 9px;border:1px solid #484850;border-radius:18px;text-align:right;white-space:nowrap}",
    ".wst-tile .wst-lab{display:flex;align-items:center;gap:7px;font-size:17px;font-weight:600;color:#dcdce0}",
    ".wst-num{display:block;margin-top:auto;font-family:WstDigits,'Arial Narrow',sans-serif;font-size:46px;line-height:1;font-weight:200;color:#e6e6ea}",
    ".wst-unit{margin-top:4px;font-size:14px;font-weight:600;color:#8c8c94}",
    ".wst-ping{display:flex;align-items:center;justify-content:center;gap:30px;margin:14px 0 0;font-size:15px;color:#a4a4ac}",
    ".wst-ping span{display:flex;align-items:center;gap:6px;font-size:17px;font-weight:600;color:#e6e6ea}",
    ".wst-gauge{display:block;width:100%;max-width:300px;margin:60px auto 6px}",
    ".wst-gauge text{font-family:inherit}",
    ".wst-gauge .wst-big{font-family:WstDigits,'Arial Narrow',sans-serif}",
    ".wst-foot{display:grid;grid-template-columns:1fr 1fr;gap:16px;margin-top:26px}",
    ".wst-who{display:flex;align-items:center;gap:10px;min-width:0}",
    ".wst-who b{display:block;font-size:21px;font-weight:300;letter-spacing:.3px;color:#f2f2f4;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}",
    ".wst-who small{display:block;font-size:15px;font-weight:300;color:#8a8a93;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}",
    ".wst-who>div{min-width:0}",
    ".wst-who.wst-l>div{text-align:right}",
    ".wst-who.wst-l{justify-content:flex-end}",
    ".wst-bar{position:absolute;left:0;bottom:0;height:3px;background:#a855f7;transition:width .3s linear,opacity .4s}",
    ".wst-msg{margin:16px 0 0;text-align:center;font-size:13px;color:#8a8a93;min-height:18px}",
    ".wst-msg.wst-err{color:#ff7a7a}",
    ".wst-btns{display:flex;justify-content:center;gap:14px;align-items:center;padding-top:10px}",
    ".wst-go{min-width:150px;height:40px;padding:0 24px;border:0;border-radius:20px;background:#7c4dff;color:#fff;font-size:15px;cursor:pointer}",
    ".wst-go:hover:not(:disabled){background:#8f66ff}",
    ".wst-go:disabled{background:#2a2a31;color:#7a7a84;cursor:default}",
    ".wst-link{border:0;background:none;color:#8a8a93;font-size:13px;cursor:pointer;text-decoration:underline}",
    ".wst-out{margin:12px 0 0;max-height:260px;overflow:auto;padding:10px 12px;border-radius:8px;background:#1b1b20;color:#b8b8c2;font:12px/1.5 monospace;white-space:pre-wrap;word-break:break-word;text-align:left}",
    // last, so it wins over the rules above on a phone
    "@media(max-width:600px){.wst-body{padding:6px 12px 28px}.wst-tiles{grid-template-columns:1fr 1fr;gap:10px}.wst-tile{min-height:104px;padding:8px 10px 7px;border-radius:16px}",
    ".wst-tile .wst-lab{font-size:15px;gap:6px}.wst-num{font-size:44px}.wst-unit{font-size:13px;margin-top:2px}.wst-ping{gap:16px;font-size:13px;margin-top:12px}.wst-ping span{font-size:15px;gap:5px}",
    ".wst-gauge{max-width:280px;margin:40px auto 4px}.wst-foot{gap:8px;margin-top:20px}.wst-who{gap:8px}.wst-who b{font-size:18px}.wst-who small{font-size:13px}.wst-x{width:44px;height:44px}.wst-out{font-size:10px}}"
    ,
    // text in speedtest.net's font and sizes (Avenir when the font can't load), and its GO button
    ".wst-dlg,.wst-dlg *:not(.wst-num):not(.wst-big):not(.wst-out){font-family:Montserrat,Avenir,'Avenir Next',sans-serif}",
    ".wst-head{color:#a2a2a2}",
    ".wst-tiles{grid-template-columns:repeat(2,140px);gap:14px}",
    ".wst-tile{min-height:98px;padding:9px 9px 8px;border-radius:10px}",
    ".wst-tile .wst-lab{font-size:16px;gap:6px;color:#d1d1d1}.wst-tile .wst-lab svg{width:16px;height:16px}",
    ".wst-num{font-size:40px}.wst-unit{font-size:12px;margin-top:2px;color:#a2a2a2}",
    ".wst-ping{gap:22px;font-size:14px;color:#d1d1d1}.wst-ping span{font-size:14px;color:#d1d1d1;gap:5px}.wst-ping svg{width:16px;height:16px}",
    ".wst-who b{font-size:18px;font-weight:400;letter-spacing:0}.wst-who small{font-weight:400;color:#a2a2a2}.wst-who>svg{width:32px;height:32px}",
    ".wst-msg,.wst-link{font-size:12px;color:#a2a2a2}",
    ".wst-ready{display:grid;place-items:center;height:262px;margin:60px auto 6px}",
    ".wst-ready>*{grid-area:1/1}",
    ".wst-ring{box-sizing:border-box;width:180px;height:180px;border-radius:50%;border:2px solid #26c5dd;opacity:0;pointer-events:none;animation:wst-ring 3.55s linear infinite}",
    "@keyframes wst-ring{0%{opacity:0;transform:scale(1)}12.5%{transform:scale(.995)}16.667%{opacity:1}50%{opacity:0;transform:scale(1.3)}100%{opacity:0;transform:none}}",
    "@media(prefers-reduced-motion:reduce){.wst-ring{animation:none}}",
    ".wst-gobtn{position:relative;box-sizing:border-box;width:180px;height:180px;padding:2px;border:0;border-radius:50%;background:linear-gradient(#2de5d1,#1fa4e9);cursor:pointer;outline:none}",
    ".wst-gobtn:focus-visible{box-shadow:0 0 0 3px rgba(38,197,221,.4)}",
    ".wst-gobtn span{display:flex;align-items:center;justify-content:center;width:100%;height:100%;border-radius:50%;background:#121212;color:#fff;font-size:40px;font-weight:500;transition:background .2s}",
    ".wst-gobtn:hover span{background:#17282c}",
    "@media(max-width:600px){.wst-tiles{grid-template-columns:repeat(2,minmax(0,140px));gap:10px}.wst-tile{min-height:98px;padding:9px 8px 8px;border-radius:10px}.wst-tile .wst-lab{font-size:14px;gap:5px}.wst-num{font-size:38px}.wst-unit{font-size:12px}",
    ".wst-ping{gap:14px;font-size:13px}.wst-ping span{font-size:13px}.wst-who b{font-size:16px}.wst-who small{font-size:13px}.wst-who>svg{width:30px;height:30px}.wst-ready{height:245px;margin:40px auto 4px}}"
    ,
    // big numbers in the closest free match to speedtest.net's own thin font, and their result tile size
    ".wst-dlg .wst-num,.wst-gauge .wst-big{font-family:'Sofia Sans Extra Condensed',WstDigits,'Arial Narrow',sans-serif;font-weight:200}",
    ".wst-dlg .wst-num{font-size:46px;letter-spacing:1px;color:#d1d1d1;margin:auto 0;padding-right:8px}",
    ".wst-tiles{grid-template-columns:repeat(2,184px);gap:16px}.wst-tile{min-height:110px}.wst-unit{padding-right:8px}",
    ".wst-ping em{font-style:normal;font-weight:500;color:#a2a2a2;margin-left:-18px}",
    "@media(max-width:600px){.wst-tiles{grid-template-columns:repeat(2,minmax(0,170px));gap:10px}.wst-tile{min-height:104px}.wst-dlg .wst-num{font-size:42px;padding-right:4px}.wst-unit{padding-right:4px}.wst-ping em{margin-left:-10px}}"
    ,
    ".wst-result{display:table;margin:2px auto 0;padding:8px 12px;font-size:13px;color:#339fe0!important;text-decoration:none}",
    ".wst-result:hover,.wst-result:focus-visible{text-decoration:underline}"
  ].join("");
  var TITLES = { Cable: "Ethernet", Repeater: "Repeater", Tethering: "Tethering", Modem: "Cellular" };
  var last = null, lastAt = 0, waiting = false;

  function rpc(method, args, timeout) {
    // the test fills the line, so give replies longer than the page's usual 10 s
    return window.$rpcRequest("call", ["sid", "speedtest_wan", method, args || {}], { timeout: timeout || 30000 });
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

  var STOPS = [0, 5, 10, 50, 100, 250, 500, 750, 1000];
  // 0..270 degrees along the dial, the same uneven scale Ookla uses
  function sweep(v) {
    v = Math.max(0, Math.min(1000, v || 0));
    for (var i = 1; i < STOPS.length; i++)
      if (v <= STOPS[i]) return (i - 1 + (v - STOPS[i - 1]) / (STOPS[i] - STOPS[i - 1])) * 33.75;
    return 270;
  }
  // the test's screen as numbers
  function parse(text) {
    var o = { idle: null, down: null, up: null, dl: null, ul: null, pd: null, pu: null, dd: false, done: false }, sec = "";
    String(text || "").split("\n").forEach(function (l) {
      var m;
      if ((m = /Idle Latency:\s*([\d.]+) ms/.exec(l))) o.idle = m[1];
      if ((m = /^\s*(Download|Upload):\s*([\d.]+) Mbps(.*)$/.exec(l))) {
        sec = m[1] === "Download" ? "d" : "u";
        o[sec === "d" ? "down" : "up"] = m[2];
        var pct = /\]\s*(\d+)%/.exec(m[3]), lat = /latency:\s*([\d.]+) ms/.exec(m[3]);
        if (pct) o[sec === "d" ? "pd" : "pu"] = +pct[1];
        if (lat) o[sec === "d" ? "dl" : "ul"] = lat[1];
        if (/data used/.test(m[3])) o[sec === "d" ? "dd" : "done"] = true;
      } else if (sec && (m = /^\s+([\d.]+) ms\s+\(jitter/.exec(l))) {
        o[sec === "d" ? "dl" : "ul"] = m[1];
      }
    });
    return o;
  }
  var COLOR = { d: "#12c2b5", u: "#a65cf0", p: "#c9a227", g: "#9a9aa5", person: "#7f7f8a", server: "#7f7f8a" };
  function svgNode(h, w, sw, kids) {
    return h("svg", { attrs: { width: w, height: w, viewBox: "0 0 24 24", fill: "none", "stroke-width": sw, "stroke-linecap": "round", "stroke-linejoin": "round" } }, kids);
  }
  // a ringed icon: down and up arrows, ping, person, server
  function icon(h, name, w, sw, off, color) {
    var c = off ? "#7a7a84" : color || COLOR[name] || COLOR.g, ring = h("circle", { attrs: { cx: 12, cy: 12, r: 10.5, stroke: c } });
    function p(d) { return h("path", { attrs: { d: d, stroke: c } }); }
    var shapes = {
      d: [p("M12 7v10M8 13l4 4 4-4")],
      u: [p("M12 17V7M8 11l4-4 4 4")],
      p: [p("M7.5 9.5h9M13.5 6.5l3 3-3 3M16.5 14.5h-9M10.5 11.5l-3 3 3 3")],
      person: [h("circle", { attrs: { cx: 12, cy: 9.5, r: 3, stroke: c } }), p("M6.5 18c.8-3 3-4.2 5.5-4.2s4.7 1.2 5.5 4.2")],
      server: [h("ellipse", { attrs: { cx: 12, cy: 7.5, rx: 4.6, ry: 1.9, stroke: c } }), p("M7.4 7.5v9c0 1.1 2 1.9 4.6 1.9s4.6-.8 4.6-1.9v-9"), p("M7.4 12c0 1.1 2 1.9 4.6 1.9s4.6-.8 4.6-1.9")]
    };
    var key = name === "person" || name === "server" ? name : name;
    return svgNode(h, w, sw || 1.8, [ring].concat(shapes[key] || []));
  }

  return {
    name: "WanSpeed",
    props: { kind: String },
    data: function () { return { s: null, open: false, asking: false, ease: 0 }; },
    created: function () { this.poll(true); this.pump(); },
    beforeDestroy: function () { this.gone = true; clearTimeout(this.timer); clearTimeout(this.liveTimer); clearTimeout(this.barTimer); cancelAnimationFrame(this.raf); },
    methods: {
      // readings arrive only a few times a second (fewer from far away), so the
      // number, needle and dial glide towards the newest one on every frame
      glide: function (aim, phase) {
        var vm = this, at = 0;
        vm.aim = aim;
        vm.aimPhase = phase;
        if (aim === null || vm.raf) return;
        var still = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
        function frame(t) {
          if (vm.gone || vm.aim === null) { vm.raf = 0; vm.ease = 0; return; }
          if (vm.easePhase !== vm.aimPhase) { vm.easePhase = vm.aimPhase; vm.ease = 0; }
          var k = still ? 1 : 1 - Math.exp(-Math.min(100, at ? t - at : 16) / 220);
          var v = vm.ease + (vm.aim - vm.ease) * k;
          vm.ease = Math.abs(vm.aim - v) < 0.01 ? vm.aim : v;
          at = t;
          vm.raf = requestAnimationFrame(frame);
        }
        vm.raf = requestAnimationFrame(frame);
      },
      mine: function () { var n = this.s && this.s.now; return !!(n && n.running && n.kind === this.kind); },
      // the full check: what is connected, the last results, a stuck lock
      poll: function (fresh) {
        var vm = this;
        clearTimeout(vm.timer);
        function next() {
          if (!vm.gone) { clearTimeout(vm.timer); vm.timer = setTimeout(vm.poll, 5000); }
        }
        status(fresh).then(function (s) {
          // while the window follows a running test, pump() has the newer screen
          if (vm.open && vm.mine() && s.now && s.now.running && s.now.kind === vm.kind) s = { up: s.up, last: s.last, now: vm.s.now };
          vm.s = s;
          next();
        }).catch(next);
      },
      // the running test's screen. Asked on a clock instead of one reply after
      // another: a test fills the line, and a single reply that gets held up
      // would otherwise freeze the dial until it arrives. Late replies are dropped.
      pump: function () {
        var vm = this;
        if (vm.gone) return;
        var on = vm.open && vm.s && (vm.mine() || vm.asking);
        vm.flying = vm.flying || 0;
        if (on && vm.flying < 3) {
          var n = vm.sent = (vm.sent || 0) + 1;
          vm.flying++;
          rpc("get_live", null, 8000).then(function (l) {
            vm.flying--;
            if (vm.gone || n <= (vm.seen || 0) || !l.now || l.now.kind !== vm.kind) return;
            vm.seen = n;
            if (l.now.running) vm.s = { up: vm.s.up, last: vm.s.last, now: l.now };
            else if (vm.mine() && !vm.ending) {
              vm.ending = true;
              status(true).then(function (s) { vm.s = s; vm.ending = false; }, function () { vm.ending = false; });
            }
          }, function () { vm.flying--; });
        }
        vm.liveTimer = setTimeout(vm.pump, on ? 200 : 400);
      },
      // download and upload each get the whole bar. Ookla often ends a part before
      // its own percentage reaches 100, so the end of the test is shown full for a moment.
      // Between the two parts there is no pause: the bar must change when the upload starts
      bar: function (phase, P) {
        var vm = this, t = Date.now(), b = vm.b || (vm.b = { p: "", at: {} });
        if (phase !== b.p) {
          if (b.p === "u" && !phase) {
            b.ended = b.p;
            b.hold = t + 700;
            clearTimeout(vm.barTimer);
            vm.barTimer = setTimeout(function () { vm.$forceUpdate(); }, 720);
          }
          if (phase === "i") { b.ended = null; b.at = {}; }
          b.p = phase;
        }
        if (b.ended && t < b.hold && !phase) return { of: b.ended, width: 100, on: true };
        if (!phase) return { of: b.ended || "d", width: b.ended ? 100 : 0, on: false };
        if (phase === "i") return { of: "d", width: 3, on: true };
        var pct = phase === "d" ? P.pd : P.pu;
        if (pct !== null) b.at[phase] = pct;
        else if (phase === "d" ? P.dd : P.done) b.at[phase] = 100;
        return { of: phase, width: b.at[phase] || 0, on: true };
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
      // while a new test is being started, never show the previous test's numbers
      var fresh = vm.asking && !(now && now.running);
      var text = fresh ? "" : now ? now.text : kept ? kept.text : "";
      var error = !running && pick(text, /\[error\]\s*(.+)/);
      var P = parse(text);
      var phase = running ? (P.up !== null || P.dd ? "u" : P.down !== null ? "d" : "i") : "";
      var server = pick(text, /Server:\s*(.+?)(?:\s*\(id: ?\d+\))?\s*\n/), isp = pick(text, /ISP:\s*(.+)/);
      var ip = pick(text, /Public IP:\s*(\S+)/);
      var link = pick(text, /Result URL:\s*(https:\/\/www\.speedtest\.net\/result\/[\w\/.-]+)/);
      var cut = server ? server.indexOf(" - ") : -1;
      var sname = server ? (cut > 0 ? server.slice(0, cut) : server) : "", scity = cut > 0 ? server.slice(cut + 3) : "";
      var live = phase === "d" ? P.down : phase === "u" ? P.up : null;
      var bar = vm.bar(phase, P);
      vm.glide(live === null || !vm.open ? null : +live, phase);
      var shown = live === null ? 0 : vm.ease;
      var ang = 135 + sweep(shown);
      var msg = error || (running && phase === "i" ? "Finding the nearest server..." : !running && !server && !error ? "No test yet." : "");
      function tile(which, label, value) {
        // the icon lights up once its part has started
        var lit = value !== null || phase === which;
        return h("div", { staticClass: "wst-tile" }, [
          h("div", { staticClass: "wst-lab" }, [icon(h, which, 20, 0, !lit), label]),
          h("span", { staticClass: "wst-num" }, [value === null ? "--" : value]),
          h("span", { staticClass: "wst-unit" }, ["Mbps"])
        ]);
      }
      function lat(which, v) { return h("span", [icon(h, "p", 20, 0, false, COLOR[which]), v === null ? "--" : String(Math.round(+v))]); }
      var gid = "wstg-" + kind, R = 165, CX = 200, CY = 190;
      function pt(deg, r) { var t = deg * Math.PI / 180; return [CX + r * Math.cos(t), CY + r * Math.sin(t)]; }
      var a0 = pt(135, R), a1 = pt(45, R);
      var arc = "M" + a0[0].toFixed(1) + " " + a0[1].toFixed(1) + "A" + R + " " + R + " 0 1 1 " + a1[0].toFixed(1) + " " + a1[1].toFixed(1);
      var labels = STOPS.map(function (v, i) {
        var q = pt(135 + i * 33.75, 125);
        return h("text", {
          attrs: { x: q[0].toFixed(1), y: q[1].toFixed(1), "text-anchor": "middle", "dominant-baseline": "central", "font-size": 19, "font-weight": 700, fill: live !== null && shown >= v ? "#ffffff" : "#55555e" }
        }, [String(v)]);
      });
      var gauge = h("svg", { staticClass: "wst-gauge", attrs: { viewBox: "0 0 400 350", role: "img", "aria-label": "Speed dial" } }, [
        h("defs", [
          h("linearGradient", { attrs: { id: gid, gradientUnits: "userSpaceOnUse", x1: 0, y1: 330, x2: 0, y2: 30 } }, [
            // download is blue to green, upload is violet to pink, as on Ookla's page
            h("stop", { attrs: { offset: "0", "stop-color": phase === "d" ? "#4aa3ff" : "#6a4bd2" } }),
            h("stop", { attrs: { offset: "0.55", "stop-color": phase === "d" ? "#6fe9f0" : "#c866f0" } }),
            h("stop", { attrs: { offset: "1", "stop-color": phase === "d" ? "#82f7a0" : "#f77bc4" } })
          ]),
          h("clipPath", { attrs: { id: gid + "c" } }, [h("circle", { attrs: { cx: CX, cy: CY, r: 150 } })]),
          h("filter", { attrs: { id: gid + "b", x: "-30%", y: "-30%", width: "160%", height: "160%" } }, [h("feGaussianBlur", { attrs: { stdDeviation: 16 } })]),
          h("linearGradient", { attrs: { id: gid + "n", x1: 0, y1: 0, x2: 1, y2: 0 } }, [
            h("stop", { attrs: { offset: "0", "stop-color": "#b9b9c0", "stop-opacity": 0 } }), h("stop", { attrs: { offset: "1", "stop-color": "#b9b9c0", "stop-opacity": 0.9 } })
          ])
        ]),
        h("circle", { attrs: { cx: CX, cy: CY, r: 150, fill: "#0b0b0b" } }),
        // a soft glow inside the dial, only beside the lit part of the arc
        h("g", { attrs: { "clip-path": "url(#" + gid + "c)" } }, [
          h("path", { staticClass: "wst-fill", attrs: { d: arc, fill: "none", stroke: "url(#" + gid + ")", "stroke-width": 100, pathLength: 270, opacity: 0.28, filter: "url(#" + gid + "b)", "stroke-dasharray": sweep(shown).toFixed(2) + " 400" } })
        ]),
        h("path", { attrs: { d: arc, fill: "none", stroke: "#23232f", "stroke-width": 30 } }),
        h("path", { staticClass: "wst-fill", attrs: { d: arc, fill: "none", stroke: "url(#" + gid + ")", "stroke-width": 30, pathLength: 270, "stroke-dasharray": sweep(shown).toFixed(2) + " 400" } }),
        h("g", labels),
        h("g", { staticClass: "wst-needle", style: { transform: "translate(" + CX + "px," + CY + "px) rotate(" + ang.toFixed(2) + "deg)" } }, [
          h("polygon", { attrs: { points: "0,-11 106,-3.5 106,3.5 0,11", fill: "url(#" + gid + "n)" } })
        ]),
        h("text", { staticClass: "wst-big", attrs: { x: 200, y: 300, "text-anchor": "middle", "font-size": 50, "font-weight": 200, fill: "#e6e6ea" } }, [live === null ? "--" : shown.toFixed(2)]),
        h("g", { attrs: { transform: "translate(150 318)", opacity: 0.55 } }, [icon(h, phase === "u" ? "u" : "d", 22, 0, !phase || phase === "i")]),
        h("text", { attrs: { x: 180, y: 335, "font-size": 20, fill: "#5f5f69" } }, ["Mbps"])
      ]);
      var gaugeIcon = h("svg", { attrs: { width: 15, height: 15, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round" } }, [
        h("path", { attrs: { d: "M4 18a9 9 0 1 1 16 0" } }), h("path", { attrs: { d: "M12 14l4-4" } })
      ]);
      // ready to test: the GO button stands where the dial will be
      var ready = !running && !other;
      var stage = ready ? h("div", { staticClass: "wst-ready" }, [
        h("div", { staticClass: "wst-ring" }),
        h("button", { staticClass: "wst-gobtn", attrs: { type: "button", "aria-label": "Start speed test" }, on: { click: vm.start } }, [h("span", ["GO"])])
      ]) : gauge;
      return h("div", [
        h("style", [CSS]),
        vm.open ? h("link", { attrs: { rel: "stylesheet", href: "https://fonts.googleapis.com/css2?family=Montserrat:wght@400;500;600;700&family=Sofia+Sans+Extra+Condensed:wght@200&display=swap" } }) : null,
        h("button", {
          staticClass: "wst-open", attrs: { type: "button", title: "Speedtest", "aria-label": "Speedtest " + TITLES[kind] },
          on: { click: function (e) { e.stopPropagation(); vm.open = true; vm.poll(true); } }
        }, [gaugeIcon, h("span", ["Speedtest"])]),
        h("el-dialog", {
          attrs: { visible: vm.open, title: "Speedtest by Ookla", "custom-class": "wst-dlg", "append-to-body": true, top: "4vh", "show-close": false },
          on: { "update:visible": function (v) { vm.open = v; } }
        }, [
          // our own title row, because the firmware's close icon draws as an empty box here
          h("div", { staticClass: "wst-head", slot: "title" }, [
            h("span", ["Speedtest by Ookla", h("span", { staticClass: "wst-sub" }, [" \u00b7 " + TITLES[kind]])]),
            h("button", { staticClass: "wst-x", attrs: { type: "button", title: "Close", "aria-label": "Close" }, on: { click: function () { vm.open = false; } } }, [
              h("svg", { attrs: { width: 18, height: 18, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round" } }, [
                h("path", { attrs: { d: "M6 6l12 12M18 6L6 18" } })
              ])
            ])
          ]),
          h("div", { staticClass: "wst-body" }, [
            h("div", { staticClass: "wst-tiles" }, [
              tile("d", "Download", phase !== "d" ? P.down : null),
              tile("u", "Upload", phase !== "u" ? P.up : null)
            ]),
            h("div", { staticClass: "wst-ping" }, ["Ping", h("em", ["ms"]), lat("p", P.idle), lat("d", P.dl), lat("u", P.ul)]),
            stage,
            h("div", { staticClass: "wst-foot" }, [
              h("div", { staticClass: "wst-who wst-l" }, [
                h("div", [h("b", [isp || "--"]), h("small", [ip || ""])]),
                icon(h, "person", 42, 1.1)
              ]),
              h("div", { staticClass: "wst-who" }, [
                icon(h, "server", 42, 1.1),
                h("div", [h("b", [sname || "--"]), h("small", [scity])])
              ])
            ]),
            h("p", { staticClass: "wst-msg" + (error ? " wst-err" : "") }, [msg]),
            !running && !error && link ? h("a", { staticClass: "wst-result", attrs: { href: link, target: "_blank", rel: "noopener noreferrer" } }, ["View result on speedtest.net"]) : null,
            h("div", { staticClass: "wst-btns" }, [
              other ? h("button", { staticClass: "wst-go", attrs: { type: "button", disabled: true } }, ["Another test is running"]) : null
            ]),
            // a new element per part, so the bar starts from the left instead of running backwards
            h("div", { key: "bar-" + bar.of, staticClass: "wst-bar", style: { width: bar.width + "%", opacity: bar.on ? 1 : 0, background: bar.of === "u" ? "#a855f7" : "#12c2b5" } })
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

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/speedtest-wan.sh"
self_update() {
    new="/tmp/speedtest-wan.sh.new"
    echo "Getting the latest speedtest-wan.sh from GitHub..."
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
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
