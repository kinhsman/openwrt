#!/bin/sh
# GL-MT3000 (firmware 4.x): a live traffic chart on the Internet page. It shows
# the last 3 minutes of download and upload on the connection in use. The router
# keeps the history, so the chart is already full when the page opens.
#
#   sh live-traffic.sh             install (redone after firmware upgrades)
#   sh live-traffic.sh check       show what is being recorded
#   sh live-traffic.sh uninstall   remove it
#   sh live-traffic.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/live-traffic"
APP="$APP_DIR/live-traffic.sh"
JS="/www/live-traffic.js"
HOME_HTML="/www/gl_home.html"
RPC="/usr/lib/oui-httpd/rpc/live_traffic"       # what the chart talks to
INIT="/etc/init.d/live-traffic"
BOOT_LINK="/etc/rc.d/S99live-traffic"
KEEP_LIST="/lib/upgrade/keep.d/live-traffic"
RUN_DIR="/tmp/live-traffic"
LOG="$RUN_DIR/samples"
KEEP=180                                        # seconds of history
CHANGED=0

reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then rm -f "$1.new"
    else mv "$1.new" "$1" && CHANGED=1; fi
}

# The connection in use: the preferred default route, VPN tunnels left out.
# Only shell built-ins, because this runs every second.
uplink() {
    dev=""; best=999999
    while read -r i d _ _ _ _ m _; do
        case "$i" in wg*|tun*|tailscale*) continue ;; esac
        [ "$d" = 00000000 ] && [ "$m" -lt "$best" ] && { dev="$i"; best="$m"; }
    done </proc/net/route
}

# one line a second: uptime, device, bytes received, bytes sent (kept in memory)
sample() {
    mkdir -p "$RUN_DIR" || exit 1
    n=0
    while :; do
        uplink
        read -r up _ </proc/uptime
        rx=0; tx=0
        if [ -n "$dev" ]; then
            read -r rx <"/sys/class/net/$dev/statistics/rx_bytes"
            read -r tx <"/sys/class/net/$dev/statistics/tx_bytes"
        fi 2>/dev/null
        echo "$up ${dev:--} $rx $tx" >>"$LOG"
        n=$((n + 1))
        if [ "$n" -ge 60 ]; then
            n=0
            tail -n "$KEEP" "$LOG" >"$LOG.new" && mv "$LOG.new" "$LOG"
        fi
        sleep 1
    done
}

write_rpc() {
    put "$RPC" <<'LUA'
local M = {}

function M.get(args)
    local since = tonumber(args and args.since) or 0
    local h = assert(io.open("/proc/uptime"))
    local now = h:read("*n")
    h:close()
    local out = {}
    local f = io.open("/tmp/live-traffic/samples")
    if f then
        for line in f:lines() do
            local t, dev, rx, tx = line:match("^(%S+) (%S+) (%d+) (%d+)$")
            t = tonumber(t)
            if t and t > since and now - t <= 182 then
                out[#out + 1] = { t, dev, tonumber(rx), tonumber(tx) }
            end
        end
        f:close()
    end
    return { now = now, samples = out }
end

return M
LUA
}

write_js() {
    put "$JS" <<'JS'
// Live traffic chart for the Internet page (MT3000/live-traffic.sh)
(function () {
  var SPAN = 180, DOWN = "#4a6cf0", UP = "#c46a00";
  var samples = [], now = 0, busy = false, okAt = Date.now(), card = null, hover = null;

  function token() {
    var m = document.cookie.match(/(?:^|; )Admin-Token=([^;]*)/);
    return m ? decodeURIComponent(m[1]).trim() : "";
  }
  function holder() { return document.querySelector(".internet-wrapper > .card-container"); }

  function poll() {
    var t = token();
    if (busy || !t || document.hidden) return;
    // the first answer is asked for as soon as the script runs, before the page has drawn its cards
    if (!holder() && samples.length) return;
    busy = true;
    var since = samples.length ? samples[samples.length - 1][0] : 0;
    // plain fetch: a slow or missed reply must not pop up an error on the page.
    // A request that hangs is dropped, so the next second can ask again.
    var stop = new AbortController(), timer = setTimeout(function () { stop.abort(); }, 8000);
    fetch("/rpc", { method: "POST", signal: stop.signal, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "call", params: [t, "live_traffic", "get", { since: since }] }) })
      .then(function (r) { return r.json(); })
      .then(function (j) {
        var r = j.result;
        if (!r) return;
        okAt = Date.now();
        if (r.now < since) { samples = []; return; }          // the router restarted
        now = r.now;
        if (Array.isArray(r.samples)) samples = samples.concat(r.samples);
        samples = samples.filter(function (s) { return now - s[0] <= SPAN + 2; });
        draw();
      })
      .catch(function () {})
      .then(function () { clearTimeout(timer); busy = false; });
  }

  function rates() {
    var out = [];
    for (var i = 1; i < samples.length; i++) {
      var a = samples[i - 1], b = samples[i], dt = b[0] - a[0];
      if (a[1] !== b[1] || b[1] === "-" || dt <= 0 || dt > 5 || b[2] < a[2] || b[3] < a[3]) continue;
      out.push({ t: b[0], down: (b[2] - a[2]) * 8 / dt / 1e6, up: (b[3] - a[3]) * 8 / dt / 1e6 });
    }
    return out;
  }

  function name(dev) {
    if (!dev || dev === "-") return "No connection";
    if (/^apcli/.test(dev)) return "Repeater";
    if (dev === "eth0") return "Ethernet";
    if (/^(usb|eth)/.test(dev)) return "Tethering";
    if (/^(wwan|rmnet|mhi)/.test(dev)) return "Cellular";
    return dev;
  }

  function fmt(v) { return v < 10 ? v.toFixed(2) : v.toFixed(1); }
  function nice(v) {
    var p = Math.pow(10, Math.floor(Math.log(v) / Math.LN10));
    var steps = [1, 2, 4, 5, 8, 10];
    for (var i = 0; i < steps.length; i++) if (v <= steps[i] * p) return steps[i] * p;
  }

  function build() {
    var style = document.createElement("style");
    style.textContent = [
      "#wlive{margin:20px auto;border-radius:5px;overflow:hidden;color:var(--text-weak,#667)}",
      "#wlive .wl-head{display:flex;align-items:center;gap:12px;height:60px;padding:0 20px}",
      "#wlive .wl-title{font-size:18px;color:var(--text-regular,#223)}",
      "#wlive .wl-name{font-size:13px}#wlive .wl-note{margin-left:auto;font-size:12px}",
      "#wlive .wl-plot{padding-top:8px;touch-action:pan-y}#wlive svg{display:block}",
      "#wlive .wl-keys{display:flex;justify-content:center;flex-wrap:wrap;gap:4px 36px;padding:8px 12px 14px;font-size:13px}",
      "#wlive .wl-keys span{display:inline-flex;align-items:center;gap:6px;white-space:nowrap}",
      "#wlive .wl-keys i{width:12px;height:3px;border-radius:2px}",
      "#wlive .wl-keys b{font-weight:500;font-size:18px;color:var(--text-regular,#223);font-variant-numeric:tabular-nums}",
      "@media(max-width:600px){#wlive .wl-head{height:44px}#wlive .wl-title{font-size:16px}#wlive .wl-keys{gap:4px 18px;padding-bottom:10px;font-size:12px}#wlive .wl-keys b{font-size:15px}#wlive .wl-peak{display:none}}"
    ].join("");
    document.head.appendChild(style);
    card = document.createElement("div");
    card.id = "wlive";
    card.innerHTML = '<div class="wl-head"><span class="wl-title">Live traffic</span><span class="wl-name"></span><span class="wl-note"></span></div>' +
      '<div class="wl-body"><div class="wl-plot"></div><div class="wl-keys"></div></div>';
    var plot = card.querySelector(".wl-plot");
    function point(e) { var r = plot.getBoundingClientRect(); hover = (e.touches ? e.touches[0].clientX : e.clientX) - r.left; draw(); }
    function leave() { hover = null; draw(); }
    plot.addEventListener("mousemove", point);
    plot.addEventListener("touchstart", point, { passive: true });
    plot.addEventListener("touchmove", point, { passive: true });
    plot.addEventListener("mouseleave", leave);
    plot.addEventListener("touchend", leave);
  }

  // sits above the connection cards, with their width, colors and shadow
  function place() {
    var box = holder();
    if (!box) return false;
    var first = box.querySelector(".card-item");
    if (!first) return false;
    if (!card) build();
    if (card.parentNode !== box.parentNode || card.nextSibling !== box) box.parentNode.insertBefore(card, box);
    var w = first.offsetWidth, shell = box.querySelector(".gl-card-wrapper");
    var head = box.querySelector(".gl-card-wrapper .header"), body = box.querySelector(".gl-card-wrapper .container");
    if (card.style.width !== w + "px") card.style.width = w + "px";
    if (shell) card.style.boxShadow = getComputedStyle(shell).boxShadow;
    if (head) card.querySelector(".wl-head").style.background = getComputedStyle(head).backgroundColor;
    if (body) card.querySelector(".wl-body").style.background = getComputedStyle(body).backgroundColor;
    return true;
  }

  function draw() {
    if (!place()) return;
    // when replies stop, the old numbers slide left instead of sitting at "now"
    var edge = now + Math.max(0, (Date.now() - okAt) / 1000 - 2);
    var data = rates(), phone = window.innerWidth <= 600, W = card.offsetWidth, H = phone ? 92 : 140, L = 58, R = 12;
    // room for the widest scale label, whatever the speed
    function room(top) { L = Math.max(44, (top + " Mbps").length * 6.5 + 14); }
    var peakD = 0, peakU = 0;
    data.forEach(function (d) { peakD = Math.max(peakD, d.down); peakU = Math.max(peakU, d.up); });
    var top = nice(Math.max(1, peakD, peakU) * 1.05);
    room(top);
    var pw = W - L - R;
    function x(t) { return L + pw * (1 - Math.min(SPAN, edge - t) / SPAN); }
    function y(v) { return 10 + (H - 10) * (1 - v / top); }
    function path(key, fill) {
      var out = "", run = [];
      function flush() {
        if (!run.length) return;
        var line = run.map(function (d, i) { return (i ? "L" : "M") + x(d.t).toFixed(1) + " " + y(d[key]).toFixed(1); }).join("");
        out += fill ? line + "L" + x(run[run.length - 1].t).toFixed(1) + " " + y(0) + "L" + x(run[0].t).toFixed(1) + " " + y(0) + "Z" : line;
        run = [];
      }
      data.forEach(function (d) { if (run.length && d.t - run[run.length - 1].t > 3) flush(); run.push(d); });
      flush();
      return out;
    }
    var grid = [0, top / 2, top].map(function (v) {
      return '<line x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '" stroke="currentColor" stroke-opacity=".16"/>' +
        '<text x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end" font-size="11" fill="currentColor">' + +v.toFixed(2) + (v === top ? " Mbps" : "") + "</text>";
    }).join("");
    var at = data[data.length - 1], picked = null, mark = "";
    if (hover !== null && data.length) {
      data.forEach(function (d) { if (!picked || Math.abs(x(d.t) - hover) < Math.abs(x(picked.t) - hover)) picked = d; });
      at = picked;
      mark = '<line x1="' + x(at.t) + '" x2="' + x(at.t) + '" y1="10" y2="' + y(0) + '" stroke="currentColor" stroke-opacity=".5"/>' +
        '<circle cx="' + x(at.t) + '" cy="' + y(at.down) + '" r="4" fill="' + DOWN + '"/><circle cx="' + x(at.t) + '" cy="' + y(at.up) + '" r="4" fill="' + UP + '"/>';
    }
    card.querySelector(".wl-plot").innerHTML = '<svg width="' + W + '" height="' + (H + 22) + '">' + grid +
      '<path d="' + path("down", true) + '" fill="' + DOWN + '" fill-opacity=".10"/>' +
      '<path d="' + path("down") + '" fill="none" stroke="' + DOWN + '" stroke-width="2" stroke-linejoin="round"/>' +
      '<path d="' + path("up") + '" fill="none" stroke="' + UP + '" stroke-width="2" stroke-linejoin="round"/>' + mark +
      (data.length ? "" : '<text x="' + (L + pw / 2) + '" y="' + (H / 2 + 4) + '" text-anchor="middle" font-size="12" fill="currentColor">Collecting...</text>') +
      '<text x="' + L + '" y="' + (H + 18) + '" font-size="11" fill="currentColor">3 min ago</text>' +
      '<text x="' + (W - R) + '" y="' + (H + 18) + '" font-size="11" text-anchor="end" fill="currentColor">now</text></svg>';
    function key(color, label, value, peak) {
      return '<span><i style="background:' + color + '"></i>' + label + " <b>" + (value === undefined ? "-" : fmt(value)) + "</b> Mbps" +
        (picked ? "" : '<em class="wl-peak" style="font-style:normal;opacity:.75">&middot; peak ' + fmt(peak) + "</em>") + "</span>";
    }
    card.querySelector(".wl-keys").innerHTML = key(DOWN, "Download", at && at.down, peakD) + key(UP, "Upload", at && at.up, peakU) +
      (picked ? "<span>" + Math.max(0, Math.round(edge - at.t)) + " s ago</span>" : "");
    var last = samples[samples.length - 1];
    card.querySelector(".wl-name").textContent = last ? name(last[1]) : "";
    card.querySelector(".wl-note").textContent = Date.now() - okAt > 10000 ? "No reply from the router" : "";
  }

  function tick() {
    if (place() && (!card.querySelector("svg") || Date.now() - okAt > 10000)) draw();
    poll();
  }
  setInterval(tick, 1000);
  // the chart goes in the moment the page has drawn its cards, not on the next timer beat
  var raf = 0;
  new MutationObserver(function () {
    if (raf) return;
    raf = requestAnimationFrame(function () {
      raf = 0;
      var box = holder();
      if (box && box.querySelector(".card-item") && (!card || card.nextSibling !== box)) tick();
    });
  }).observe(document.body, { childList: true, subtree: true });
  window.addEventListener("hashchange", tick);
  window.addEventListener("resize", draw);
  tick();
})();
JS
}

# the files the admin panel loads, plus one script tag in its entry page
write_page() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -f "$HOME_HTML" ] || { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    CHANGED=0
    write_rpc
    [ "$CHANGED" = 1 ] && reload_web
    write_js
    # the address changes with the script, so a browser never keeps an old copy
    tag="<script src=\"/live-traffic.js?v=$(sha256sum "$JS" | cut -c1-8)\"></script>"
    grep -qF "$tag" "$HOME_HTML" && return 0
    sed -i -e 's#<script src="/live-traffic.js[^"]*"></script>##g' -e "s#</body>#$tag</body>#" "$HOME_HTML"
    grep -qF "$tag" "$HOME_HTML" || { echo "This firmware's admin page is different, so no chart was added."; return 1; }
}

install_all() {
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1
    write_page || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1

start_service() {
    sh $APP page 2>&1 | logger -t live-traffic
    procd_open_instance
    procd_set_param command /bin/sh $APP sample
    procd_set_param respawn
    procd_close_instance
}
EOF
    chmod 755 "$INIT"
    ln -sf "../init.d/live-traffic" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
    "$INIT" restart 2>/dev/null        # quiet about "was not running yet"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/live-traffic.sh"
self_update() {
    new="/tmp/live-traffic.sh.new"
    echo "Getting the latest live-traffic.sh from GitHub..."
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
        echo "Ready: Internet page, Live traffic. Reload with Ctrl+F5." ;;
    page) write_page ;;
    sample) sample ;;
    check)
        [ -f "$LOG" ] || { echo "Not recording."; exit 0; }
        echo "Seconds recorded: $(wc -l <"$LOG")"
        tail -n 2 "$LOG" | awk 'NR == 1 {t = $1; r = $3; s = $4; next} {d = $1 - t; if (d > 0) printf "%s  down %.2f up %.2f Mbps\n", $2, ($3 - r) * 8 / d / 1000000, ($4 - s) * 8 / d / 1000000}' ;;
    uninstall)
        [ -x "$INIT" ] && "$INIT" stop >/dev/null 2>&1
        sed -i 's#<script src="/live-traffic.js[^"]*"></script>##g' "$HOME_HTML"
        rm -f "$JS" "$RPC" "$BOOT_LINK" "$INIT" "$KEEP_LIST"
        rm -rf /etc/live-traffic /tmp/live-traffic
        reload_web
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
