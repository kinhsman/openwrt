#!/bin/sh
# GL-MT3000 (firmware 4.x): a history chart on the Network Quality page. It shows
# the last hour, 6 hours or day of latency and packet loss to the address the page
# is set to check (the "Internet reachability target"). The router keeps the
# history, so the chart is already full when the page opens.
#
# It sends no pings of its own. The Network Quality service already pings that
# address every second; this only writes down its answer every 5 seconds.
#
#   sh network-history.sh             install (redone after firmware upgrades)
#   sh network-history.sh check       show what is being recorded
#   sh network-history.sh uninstall   remove it
#   sh network-history.sh --update    get the latest from GitHub and install it again
#
# The history lives in memory (no wear on the flash), so it starts over after a reboot.

APP_DIR="/etc/network-history"
APP="$APP_DIR/network-history.sh"
JS="/www/network-history.js"
HOME_HTML="/www/gl_home.html"
RPC="/usr/lib/oui-httpd/rpc/network_history"    # what the chart talks to
INIT="/etc/init.d/network-history"
BOOT_LINK="/etc/rc.d/S99network-history"
KEEP_LIST="/lib/upgrade/keep.d/network-history"
RUN_DIR="/tmp/network-history"
LOG="$RUN_DIR/samples"
EVERY=5                                         # seconds between samples
KEEP=17400                                      # samples kept: a bit over a day
CHANGED=0

reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then rm -f "$1.new"
    else mv "$1.new" "$1" && CHANGED=1; fi
}

# one line each time: epoch, target, internet ms, gateway ms, loss % (-1 = unknown)
sample() {
    mkdir -p "$RUN_DIR" || exit 1
    n=0; m=5
    while :; do
        now="$(date +%s)"
        tg="$(uci -q get network-quality.global.ethernet_ping_address)"
        row="$(ubus call network-quality snapshot 2>/dev/null | awk -F'[:,]' '
            /"internet_latency"/ { a = $2 + 0; got++ }
            /"wan_gateway_latency"/ { g = $2 + 0 }
            /"packet_loss_percent"/ { l = $2 + 0; got++ }
            END { if (got == 2) printf "%d %d %.1f", (a > 0 ? a : -1), (g > 0 ? g : -1), l }')"
        # a clock that is not set yet (right after boot) would put the sample at the wrong time
        if [ -n "$row" ] && [ -n "$tg" ] && [ "$now" -gt 1700000000 ]; then
            echo "$now $tg $row" >>"$LOG"
            n=$((n + 1)); m=$((m + 1))
            if [ "$m" -ge 6 ]; then        # every 30 seconds, so the 6 hour and 24 hour views are ready
                m=0
                command -v lua >/dev/null && lua -e "dofile('$RPC').refresh()" 2>/dev/null
            fi
            if [ "$n" -ge 120 ]; then
                n=0
                tail -n "$KEEP" "$LOG" >"$LOG.new" && mv "$LOG.new" "$LOG"
            fi
        fi
        sleep "$EVERY"
    done
}

write_rpc() {
    put "$RPC" <<'LUA'
local M = {}

local DIR = "/tmp/network-history/"
local LOG = DIR .. "samples"
local KEEP = 90000                      -- the longest span the chart asks for, in seconds
local CACHED = { [25] = true, [90] = true }   -- the 6 hour and 24 hour views

-- Moves f to a line start shortly before the first line whose time is >= want.
-- The log is in time order, so a halving search finds it without reading the file.
local function seek_time(f, size, want)
    local lo, hi = 0, size
    while hi - lo > 4096 do
        local mid = math.floor((lo + hi) / 2)
        f:seek("set", mid)
        f:read("*l")
        local t = tonumber((f:read("*l") or ""):match("^(%d+) "))
        if t and t < want then lo = mid else hi = mid end
    end
    f:seek("set", lo)
    if lo > 0 then f:read("*l") end
end

-- the address of the newest sample (the one the page checks now)
local function last_target()
    local f = io.open(LOG)
    if not f then return nil end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 300))
    local target
    for line in f:lines() do target = line:match("^%d+ (%S+) ") or target end
    f:close()
    return target
end

-- Samples from time start on, for one address, grouped into step second buckets.
local function scan(step, target, start)
    local f = io.open(LOG)
    if not f then return {} end
    local size = f:seek("end")
    seek_time(f, size, start)
    local list, cur, key = {}, nil, nil
    for line in f:lines() do
        local t, tg, a, g, l = line:match("^(%d+) (%S+) (%-?%d+) (%-?%d+) (%-?[%d.]+)$")
        t = tonumber(t)
        if t and tg == target and t >= start then
            local k = t - t % step
            if k ~= key then
                cur = { k, 0, 0, 0, -1, 0, an = 0, gn = 0, ln = 0 }
                list[#list + 1] = cur
                key = k
            end
            a, g, l = tonumber(a), tonumber(g), tonumber(l)
            if a > 0 then cur[2] = cur[2] + a; cur.an = cur.an + 1; if a > cur[3] then cur[3] = a end end
            if g > 0 then cur[4] = cur[4] + g; cur.gn = cur.gn + 1 end
            if l >= 0 then
                cur[6] = cur[6] + l; cur.ln = cur.ln + 1
                if l > cur[5] then cur[5] = l end
            end
        end
    end
    f:close()
    return list
end

-- A row is { bucket start, average ms, worst ms, gateway ms, worst loss %, average loss % }, -1 = unknown.
local function finish(c)
    return {
        c[1],
        c.an > 0 and math.floor(c[2] / c.an * 10 + 0.5) / 10 or -1,
        c.an > 0 and c[3] or -1,
        c.gn > 0 and math.floor(c[4] / c.gn * 10 + 0.5) / 10 or -1,
        c[5],
        c.ln > 0 and math.floor(c[6] / c.ln * 10 + 0.5) / 10 or -1,
    }
end

-- The finished rows of the long views are kept in memory, so an answer only has
-- to read the few samples that came after them, not the whole day.
local function load_cache(step, target)
    local chunk = loadfile(DIR .. "agg" .. step)
    if not chunk then return nil end
    local ok, d = pcall(chunk)
    if ok and type(d) == "table" and d.target == target and type(d.rows) == "table" and tonumber(d.c) then return d end
    return nil
end

local function save_cache(step, target, c, rows)
    -- about 1000 rows are plenty for the views that use this step (a day is 960 at 90 s)
    local cut, parts, dropped = c - 1000 * step, {}, false
    for _, r in ipairs(rows) do
        if r[1] >= cut then
            parts[#parts + 1] = string.format("{%d,%s,%s,%s,%s,%s}", r[1], r[2], r[3], r[4], r[5], r[6])
        else
            dropped = true
        end
    end
    local name = DIR .. "agg" .. step
    local tmp = string.format("%s.%d", name, math.floor(os.clock() * 1000000))
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(string.format("return {target=%q,c=%d,dropped=%s,rows={%s}}", target, c, tostring(dropped), table.concat(parts, ",")))
    f:close()
    os.rename(tmp, name)
end

-- every row from time from on (the newest row may still be filling up)
local function rows_for(step, target, from)
    local rows, start, keep = {}, from, CACHED[step]
    if keep then
        local cache = load_cache(step, target)
        if cache and cache.dropped and from < (cache.rows[1] and cache.rows[1][1] or 0) then
            keep = false                -- asked for more than the kept rows reach: read the log
        elseif cache then
            rows, start = cache.rows, tonumber(cache.c)
        else
            start = 0                   -- no rows kept yet: build them from the whole log
        end
    end
    local list = scan(step, target, start)
    local all = {}
    for _, r in ipairs(rows) do all[#all + 1] = r end
    for _, c in ipairs(list) do all[#all + 1] = finish(c) end
    if keep and #list > 1 then
        local closed = {}
        for i = 1, #all - 1 do closed[i] = all[i] end
        save_cache(step, target, list[#list][1], closed)
    end
    return all
end

-- History for the address the page checks now, grouped into args.step second
-- buckets (at least 5), from args.since (or the last args.span seconds).
function M.get(args)
    local step = math.max(5, math.floor(tonumber(args and args.step) or 5))
    local span = math.min(KEEP, tonumber(args and args.span) or 86400)
    local now = os.time()
    local from = math.max(now - span, (tonumber(args and args.since) or 0))
    from = from - from % step
    local target = last_target()
    local out = {}
    if target then
        for _, r in ipairs(rows_for(step, target, from)) do
            if r[1] >= from then out[#out + 1] = r end
        end
    end
    return { now = now, target = target, step = step, samples = out }
end

-- Called by the recorder now and then, so the rows are ready before the page asks.
function M.refresh()
    local target = last_target()
    if not target then return end
    for step in pairs(CACHED) do rows_for(step, target, 0) end
end

return M
LUA
}

write_js() {
    put "$JS" <<'JS'
// History chart for the Network Quality page (MT3000/network-history.sh)
(function () {
  var EVERY = 5, DAY = 86400, LINE = "#6b7bd8", GATE = "#12b8a6", LOSS = "#e5534b";
  var RANGES = [[3600, "1 hour"], [21600, "6 hours"], [DAY, "24 hours"]];
  // seconds per row asked from the router, so a day is about 1000 rows
  var STEPS = { 3600: 5, 21600: 25, 86400: 90 };
  // each range keeps its own rows, so switching shows them at once instead of an empty chart
  var store = {}, target = "", skew = 0, req = null, card = null, hover = null;
  function reset() { RANGES.forEach(function (r) { store[r[0]] = { samples: [], loaded: false, askedAt: 0 }; }); }
  reset();
  var span = +(localStorage.getItem("nh-range") || 0);
  if (!RANGES.some(function (r) { return r[0] === span; })) span = 3600;

  function token() {
    var m = document.cookie.match(/(?:^|; )Admin-Token=([^;]*)/);
    return m ? decodeURIComponent(m[1]).trim() : "";
  }
  function grid() { return document.querySelector(".network-quality-enabled > .network-quality-metric-grid"); }
  function clock() { return Date.now() / 1000 + skew; }

  // the range on screen comes first; the others are fetched quietly so a click finds them ready
  function due(s) { return Date.now() - store[s].askedAt >= (store[s].loaded ? 25000 : 3000); }
  function poll() {
    var t = token();
    if (!t || document.hidden) return;
    // the range on screen is asked for as soon as the script runs, before the page has drawn its cards
    if (!grid() && store[span].loaded) return;
    if (req) {
      // a click must not wait behind a request for another range
      if (req.span === span || store[span].loaded || !due(span)) return;
      req.stop.abort();
    }
    var mine = due(span) ? span : null;
    if (mine === null) RANGES.forEach(function (r) { if (mine === null && !store[r[0]].loaded && due(r[0])) mine = r[0]; });
    if (mine === null) return;
    var st = store[mine], since = st.samples.length ? st.samples[st.samples.length - 1][0] : 0;
    st.askedAt = Date.now();
    // plain fetch: a slow or missed reply must not pop up an error on the page
    var stop = new AbortController(), timer = setTimeout(function () { stop.abort(); }, 10000);
    var me = req = { span: mine, stop: stop };
    fetch("/rpc", { method: "POST", signal: stop.signal, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "call", params: [t, "network_history", "get", { since: since, step: STEPS[mine], span: mine }] }) })
      .then(function (r) { return r.json(); })
      .then(function (j) {
        var r = j.result;
        if (!r || req !== me) return;
        skew = r.now - Date.now() / 1000;
        if ((r.target || "") !== target) {
          var stale = target !== "";
          target = r.target || "";
          if (stale) { reset(); draw(); return; }
        }
        st.loaded = true;
        if (Array.isArray(r.samples) && r.samples.length) {
          // the newest row of the last answer may have been unfinished, so it is replaced
          var first = r.samples[0][0];
          st.samples = st.samples.filter(function (s) { return s[0] < first; }).concat(r.samples);
        }
        var oldest = r.now - mine - STEPS[mine];
        st.samples = st.samples.filter(function (s) { return s[0] >= oldest; });
        if (mine === span) draw();
      })
      .catch(function () {})
      .then(function () { clearTimeout(timer); if (req === me) { req = null; poll(); } });
  }

  function two(n) { return n < 10 ? "0" + n : "" + n; }
  function hhmm(t) { var d = new Date(t * 1000); return two(d.getHours()) + ":" + two(d.getMinutes()); }
  function nice(v, steps) {
    for (var i = 0; i < steps.length; i++) if (v <= steps[i]) return steps[i];
    return Math.ceil(v / 1000) * 1000;
  }
  var LAT_STEPS = [10, 20, 40, 60, 100, 150, 200, 300, 500, 1000, 2000, 5000];
  // the loss scale is stretched at the low end (see yl), so a 0.3% blip is still visible
  var LT = [0, 1, 5, 25, 100];

  function build() {
    var style = document.createElement("style");
    style.textContent = [
      "#nhist{margin:20px 0 0;border-radius:5px;overflow:hidden;color:var(--text-weak,#667)}",
      "#nhist .nh-head{display:flex;align-items:center;flex-wrap:wrap;gap:6px 14px;min-height:60px;padding:8px 20px}",
      "#nhist .nh-title{font-size:18px;color:var(--text-regular,#223)}",
      "#nhist .nh-to{font-size:13px}",
      "#nhist .nh-ranges{display:flex;gap:6px;margin-left:auto}",
      "#nhist .nh-ranges button{height:28px;padding:0 12px;border:1px solid currentColor;border-radius:14px;background:none;color:inherit;font-size:12px;cursor:pointer;opacity:.7}",
      "#nhist .nh-ranges button.on{opacity:1;background:#12b8a6;border-color:#12b8a6;color:#fff}",
      "#nhist .nh-body{padding:6px 0 10px}",
      "#nhist .nh-lab{padding:10px 20px 0;font-size:13px;color:var(--text-regular,#223)}",
      "#nhist .nh-plot{position:relative;touch-action:pan-y}#nhist svg{display:block}",
      "#nhist .nh-tip{position:absolute;z-index:5;pointer-events:none;white-space:nowrap;padding:6px 12px;border:1px solid #5a5a66;border-radius:4px;background:#1b1b22;color:#f2f2f4;font-size:15px;line-height:1.3;box-shadow:0 2px 8px rgba(0,0,0,.3)}",
      "#nhist .nh-tip i{display:inline-block;width:12px;height:12px;margin-right:8px;border-radius:50%;vertical-align:-1px}",
      "#nhist .nh-tip small{display:block;font-size:11px;color:#a0a0aa}",
      "#nhist .nh-keys{display:flex;justify-content:center;flex-wrap:wrap;gap:4px 28px;padding:10px 12px 4px;font-size:13px}",
      "#nhist .nh-keys span{display:inline-flex;align-items:center;gap:6px;white-space:nowrap}",
      "#nhist .nh-keys i{width:12px;height:3px;border-radius:2px}",
      "#nhist .nh-keys b{font-weight:500;font-size:16px;color:var(--text-regular,#223);font-variant-numeric:tabular-nums}",
      "@media(max-width:600px){#nhist .nh-tip{font-size:14px;padding:5px 10px}#nhist .nh-head{padding:8px 14px}#nhist .nh-title{font-size:16px}#nhist .nh-ranges{margin-left:0;width:100%}#nhist .nh-ranges button{flex:1;height:34px}#nhist .nh-lab{padding:8px 14px 0}#nhist .nh-keys{gap:4px 16px;font-size:12px}#nhist .nh-keys b{font-size:14px}}"
    ].join("");
    document.head.appendChild(style);
    card = document.createElement("div");
    card.id = "nhist";
    card.innerHTML = '<div class="nh-head"><span class="nh-title">History</span><span class="nh-to"></span><span class="nh-ranges"></span></div>' +
      '<div class="nh-body"><div class="nh-lab">Latency</div><div class="nh-plot nh-p1"></div><div class="nh-lab">Packet loss</div><div class="nh-plot nh-p2"></div><div class="nh-keys"></div></div>';
    var ranges = card.querySelector(".nh-ranges");
    RANGES.forEach(function (r) {
      var b = document.createElement("button");
      b.type = "button"; b.textContent = r[1]; b.setAttribute("data-s", r[0]);
      b.addEventListener("click", function () { span = r[0]; localStorage.setItem("nh-range", span); hover = null; draw(); poll(); });
      ranges.appendChild(b);
    });
    card.querySelectorAll(".nh-plot").forEach(function (plot) {
      function point(e) { var r = plot.getBoundingClientRect(); hover = (e.touches ? e.touches[0].clientX : e.clientX) - r.left; draw(); }
      function leave() { hover = null; draw(); }
      plot.addEventListener("mousemove", point);
      plot.addEventListener("touchstart", point, { passive: true });
      plot.addEventListener("touchmove", point, { passive: true });
      plot.addEventListener("mouseleave", leave);
      plot.addEventListener("touchend", leave);
    });
  }

  // sits between the score cards and the Speedtest card, with their colors and shadow
  function place() {
    var g = grid();
    if (!g) return false;
    if (!card) build();
    if (card.parentNode !== g.parentNode || card.previousSibling !== g) g.parentNode.insertBefore(card, g.nextSibling);
    var shell = g.querySelector(".gl-card-wrapper"), done = document.querySelector(".network-quality-enabled .speedtest-card");
    var head = done && done.querySelector(".header"), body = done && done.querySelector(".container");
    if (shell) card.style.boxShadow = getComputedStyle(shell).boxShadow;
    if (head) card.querySelector(".nh-head").style.background = getComputedStyle(head).backgroundColor;
    if (body) card.querySelector(".nh-body").style.background = getComputedStyle(body).backgroundColor;
    else card.querySelector(".nh-body").style.background = shell ? getComputedStyle(shell).backgroundColor : "";
    return true;
  }

  // rows are { bucket start, average ms, worst ms, gateway ms, worst loss %, average loss % };
  // grouped again so a few hundred points fill the width
  function points(t0, pw) {
    var raw = store[span].samples.filter(function (s) { return s[0] >= t0 - STEPS[span]; });
    var nb = Math.max(20, Math.floor(pw / 3)), sec = span / nb, step = STEPS[span];
    function one(s) { return { t: s[0] + step / 2, a: s[1] > 0 ? s[1] : null, m: s[2] > 0 ? s[2] : null, g: s[3] > 0 ? s[3] : null, l: Math.max(0, s[4]) }; }
    if (sec <= step * 1.5) return raw.map(one);
    // the oldest rows can start just before t0, which is bucket -1, so no number can mean "none yet"
    var out = [], cur = null, idx = null;
    raw.forEach(function (s) {
      var i = Math.floor((s[0] - t0) / sec);
      if (i !== idx) { cur = { t: 0, a: 0, an: 0, m: 0, g: 0, gn: 0, l: 0, n: 0 }; out.push(cur); idx = i; }
      cur.t += s[0] + step / 2; cur.n++;
      if (s[1] > 0) { cur.a += s[1]; cur.an++; }
      if (s[2] > cur.m) cur.m = s[2];
      if (s[3] > 0) { cur.g += s[3]; cur.gn++; }
      cur.l = Math.max(cur.l, s[4]);
    });
    return out.map(function (c) { return { t: c.t / c.n, a: c.an ? c.a / c.an : null, m: c.m || null, g: c.gn ? c.g / c.gn : null, l: c.l, wide: true }; });
  }

  function ticks(t0, t1, pw) {
    var want = Math.max(3, Math.floor(pw / 90)), steps = [300, 600, 900, 1800, 3600, 7200, 10800, 21600], step = steps[steps.length - 1];
    for (var i = 0; i < steps.length; i++) if ((t1 - t0) / steps[i] <= want) { step = steps[i]; break; }
    var tz = new Date(t0 * 1000).getTimezoneOffset() * 60, out = [];
    for (var t = Math.ceil((t0 - tz) / step) * step + tz; t <= t1; t += step) out.push(t);
    return out;
  }

  function draw() {
    if (!place()) return;
    var phone = window.innerWidth <= 600, W = card.querySelector(".nh-body").offsetWidth, L = 62, R = 16, pw = W - L - R;
    var H1 = phone ? 96 : 130, H2 = phone ? 74 : 90, t1 = clock(), t0 = t1 - span;
    if (W < 120) return;
    card.querySelectorAll(".nh-ranges button").forEach(function (b) { b.className = +b.getAttribute("data-s") === span ? "on" : ""; });
    card.querySelector(".nh-to").textContent = target ? "Connectivity to " + target : "";
    var data = points(t0, pw);
    function x(t) { return L + pw * (t - t0) / span; }
    var peakA = 0, sumG = 0, nG = 0, peakL = 0, sumA = 0, nA = 0, sumL = 0, nL = 0;
    store[span].samples.forEach(function (s) {
      if (s[0] < t0) return;
      if (s[1] > 0) { peakA = Math.max(peakA, s[2]); sumA += s[1]; nA++; }
      if (s[3] > 0) { sumG += s[3]; nG++; }
      if (s[5] >= 0) { sumL += s[5]; nL++; }
      peakL = Math.max(peakL, s[4]);
    });
    var shown = 0;
    data.forEach(function (d) { shown = Math.max(shown, d.m || d.a || 0, d.g || 0); });
    var topA = nice(Math.max(1, shown) * 1.15, LAT_STEPS);
    function ya(v) { return 8 + (H1 - 8) * (1 - v / topA); }
    // a log-like scale (ln(1 + 10 v)), so 1% sits a third of the way up and 100% at the top
    function yl(v) { return 8 + (H2 - 8) * (1 - Math.log(1 + 10 * Math.max(0, Math.min(100, v))) / Math.log(1001)); }
    var xs = ticks(t0, t1, pw);
    function frame(list, name, y) {
      var g = list.map(function (v) {
        return '<line x1="' + L + '" x2="' + (W - R) + '" y1="' + y(v) + '" y2="' + y(v) + '" stroke="currentColor" stroke-opacity=".16"/>' +
          '<text x="' + (L - 8) + '" y="' + (y(v) + 4) + '" text-anchor="end" font-size="11" fill="currentColor">' + name(v) + "</text>";
      }).join("");
      xs.forEach(function (t) { g += '<line x1="' + x(t) + '" x2="' + x(t) + '" y1="8" y2="' + y(0) + '" stroke="currentColor" stroke-opacity=".08"/>'; });
      return g;
    }
    function labels(H) {
      return xs.map(function (t) { return '<text x="' + x(t) + '" y="' + (H + 16) + '" text-anchor="middle" font-size="11" fill="currentColor">' + hhmm(t) + "</text>"; }).join("");
    }
    function line(key, y, fill) {
      var out = "", run = [], gap = Math.max(STEPS[span] * 4, 100, span / Math.max(20, Math.floor(pw / 3)) * 2.5);
      function flush() {
        if (run.length) {
          var d = run.map(function (p, i) { return (i ? "L" : "M") + x(p.t).toFixed(1) + " " + y(p[key]).toFixed(1); }).join("");
          if (run.length === 1) d += "l0.1 0";       // a lone reading still shows as a dot
          out += fill ? d + "L" + x(run[run.length - 1].t).toFixed(1) + " " + y(0) + "L" + x(run[0].t).toFixed(1) + " " + y(0) + "Z" : d;
        }
        run = [];
      }
      data.forEach(function (p) {
        if (p[key] === null) { flush(); return; }
        if (run.length && p.t - run[run.length - 1].t > gap) flush();
        run.push(p);
      });
      flush();
      return out;
    }
    var picked = null, markA = "", markL = "", tipA = "", tipL = "";
    function tip(px, py, H, color, text, sub) {
      var right = px > W - 200, top = py + 10 + 46 > H + 22 ? py - 54 : py + 10;
      return '<div class="nh-tip" style="top:' + top.toFixed(0) + "px;left:" + (right ? px - 12 : px + 12).toFixed(0) + "px;" + (right ? "transform:translateX(-100%)" : "") +
        '"><i style="background:' + color + '"></i>' + text + "<small>" + sub + "</small></div>";
    }
    if (hover !== null && data.length) {
      data.forEach(function (d) { if (!picked || Math.abs(x(d.t) - hover) < Math.abs(x(picked.t) - hover)) picked = d; });
      var px = x(picked.t);
      markA = '<line x1="' + px + '" x2="' + px + '" y1="8" y2="' + ya(0) + '" stroke="currentColor" stroke-opacity=".5"/>' +
        (picked.a === null ? "" : '<circle cx="' + px + '" cy="' + ya(picked.a) + '" r="4" fill="' + LINE + '"/>');
      markL = '<line x1="' + px + '" x2="' + px + '" y1="8" y2="' + yl(0) + '" stroke="currentColor" stroke-opacity=".5"/>' +
        '<circle cx="' + px + '" cy="' + yl(picked.l) + '" r="4" fill="' + LOSS + '"/>';
      tipA = tip(px, picked.a === null ? ya(0) : ya(picked.a), H1, LINE, picked.a === null ? "No reading" : picked.a.toFixed(1) + " ms",
        hhmm(picked.t) + (picked.g ? " &middot; gateway " + picked.g.toFixed(1) + " ms" : "") + (picked.wide && picked.m ? " &middot; worst " + Math.round(picked.m) + " ms" : ""));
      tipL = tip(px, yl(picked.l), H2, LOSS, +picked.l.toFixed(1) + " %", hhmm(picked.t));
    }
    var empty = data.length ? "" : '<text x="' + (L + pw / 2) + '" y="' + (H1 / 2 + 4) + '" text-anchor="middle" font-size="12" fill="currentColor">' + (store[span].loaded ? "Collecting..." : "Loading...") + '</text>';
    var barW = Math.max(2, Math.min(8, pw / Math.max(1, Math.min(data.length, 300)) - 1));
    var bars = data.map(function (d) {
      if (d.l <= 0) return "";
      var h = Math.max(2, yl(0) - yl(d.l));
      return '<rect x="' + (x(d.t) - barW / 2).toFixed(1) + '" y="' + (yl(0) - h).toFixed(1) + '" width="' + barW.toFixed(1) + '" height="' + h.toFixed(1) + '" rx="1" fill="' + LOSS + '"/>';
    }).join("");
    card.querySelector(".nh-p1").innerHTML = '<svg width="' + W + '" height="' + (H1 + 22) + '">' + frame([0, topA / 2, topA], function (v) { return +v.toFixed(1) + (v === topA ? " ms" : ""); }, ya) +
      '<path d="' + line("a", ya, true) + '" fill="' + LINE + '" fill-opacity=".14"/>' +
      (data.length && data[0].wide ? '<path d="' + line("m", ya) + '" fill="none" stroke="' + LINE + '" stroke-opacity=".4" stroke-width="1" stroke-linejoin="round"/>' : "") +
      '<path d="' + line("g", ya) + '" fill="none" stroke="' + GATE + '" stroke-width="1.5" stroke-linejoin="round"/>' +
      '<path d="' + line("a", ya) + '" fill="none" stroke="' + LINE + '" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>' + markA + empty + labels(H1) + "</svg>" + tipA;
    card.querySelector(".nh-p2").innerHTML = '<svg width="' + W + '" height="' + (H2 + 22) + '">' + frame(LT, function (v) { return v + " %"; }, yl) + bars + markL + labels(H2) + "</svg>" + tipL;
    function key(color, label, value, unit, extra) {
      return '<span><i style="background:' + color + '"></i>' + label + " <b>" + (value === null || value === undefined ? "-" : (value < 10 ? value.toFixed(1) : Math.round(value))) + "</b> " + unit + (extra || "") + "</span>";
    }
    var shownA = picked ? picked.a : nA ? sumA / nA : null, shownG = picked ? picked.g : null;
    var keys = key(LINE, picked ? "Internet" : "Internet average", shownA, "ms", picked || !nA ? "" : '<em style="font-style:normal;opacity:.75">&middot; worst ' + peakA + "</em>");
    keys += key(GATE, picked ? "Gateway" : "Gateway average", picked ? shownG : nG ? sumG / nG : null, "ms");
    keys += key(LOSS, picked ? "Loss" : "Loss average", picked ? picked.l : nL ? sumL / nL : null, "%", picked || !nL ? "" : '<em style="font-style:normal;opacity:.75">&middot; worst ' + (+peakL.toFixed(1)) + "</em>");
    if (picked) keys += "<span>" + hhmm(picked.t) + "</span>";
    card.querySelector(".nh-keys").innerHTML = keys;
  }

  function tick() {
    if (place() && !card.querySelector("svg")) draw();
    poll();
  }
  setInterval(tick, 1000);
  // the chart goes in the moment the page has drawn its cards, not on the next timer beat
  var raf = 0;
  new MutationObserver(function () {
    if (raf) return;
    raf = requestAnimationFrame(function () {
      raf = 0;
      var g = grid();
      if (g && (!card || card.previousSibling !== g)) tick();
    });
  }).observe(document.body, { childList: true, subtree: true });
  window.addEventListener("hashchange", function () { store[span].askedAt = 0; tick(); });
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
    tag="<script src=\"/network-history.js?v=$(sha256sum "$JS" | cut -c1-8)\"></script>"
    grep -qF "$tag" "$HOME_HTML" && return 0
    sed -i -e 's#<script src="/network-history.js[^"]*"></script>##g' -e "s#</body>#$tag</body>#" "$HOME_HTML"
    grep -qF "$tag" "$HOME_HTML" || { echo "This firmware's admin page is different, so no chart was added."; return 1; }
}

install_all() {
    command -v ubus >/dev/null && ubus list network-quality >/dev/null 2>&1 || { echo "This router has no Network Quality service."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1
    write_page || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1

start_service() {
    sh $APP page 2>&1 | logger -t network-history
    procd_open_instance
    procd_set_param command /bin/sh $APP sample
    procd_set_param respawn
    procd_close_instance
}
EOF
    chmod 755 "$INIT"
    ln -sf "../init.d/network-history" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
    "$INIT" restart 2>/dev/null        # quiet about "was not running yet"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/network-history.sh"
self_update() {
    new="/tmp/network-history.sh.new"
    echo "Getting the latest network-history.sh from GitHub..."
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
        echo "Ready: Network Quality page, History. Reload with Ctrl+F5." ;;
    page) write_page ;;
    sample) sample ;;
    check)
        [ -f "$LOG" ] || { echo "Not recording."; exit 0; }
        echo "Samples recorded: $(wc -l <"$LOG")  (one every $EVERY seconds)"
        tail -n 3 "$LOG" | while read -r t tg a g l; do
            echo "$(date -d "@$t" +%H:%M:%S)  to $tg: internet $a ms, gateway $g ms, loss $l%"
        done ;;
    uninstall)
        [ -x "$INIT" ] && "$INIT" stop >/dev/null 2>&1
        sed -i 's#<script src="/network-history.js[^"]*"></script>##g' "$HOME_HTML"
        rm -f "$JS" "$RPC" "$BOOT_LINK" "$INIT" "$KEEP_LIST"
        rm -rf /etc/network-history /tmp/network-history
        reload_web
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
