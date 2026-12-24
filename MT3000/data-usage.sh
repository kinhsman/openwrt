#!/bin/sh
# GL-MT3000 (firmware 4.x): data usage. Counts what each internet connection used this
# month, shows it on the Internet page, and warns at 80% and 100% of a limit you set.
# It only warns. It never stops a connection.
#
#   sh data-usage.sh install              start counting (from now)
#   sh data-usage.sh limit phone 20       limit in GB; 0 takes it off. Links: ethernet, repeater, phone, cellular
#   sh data-usage.sh day 4                the day of the month the count starts again (1 to 28)
#   sh data-usage.sh check                show the numbers
#   sh data-usage.sh uninstall            remove it and its numbers
#   sh data-usage.sh --update             get the latest from GitHub and install it again

APP_DIR="/etc/data-usage"
APP="$APP_DIR/data-usage.sh"
INIT="/etc/init.d/data-usage"
BOOT_LINK="/etc/rc.d/S99data-usage"
KEEP_LIST="/lib/upgrade/keep.d/data-usage"
JS="/www/data-usage.js"
HOME_HTML="/www/gl_home.html"
RPC="/usr/lib/oui-httpd/rpc/data_usage"         # what the card talks to
CONF="$APP_DIR/conf"            # "day <n>" and "limit <link> <GB>"
SAVED="$APP_DIR/usage"          # "cycle <date>" and "<link> <received> <sent>", on flash
RUN_DIR="/tmp/data-usage"
LIVE="$RUN_DIR/usage"           # the same, up to the minute
LAST="$RUN_DIR/last"            # "<device> <received> <sent>" at the last reading
SAVE_EVERY=15                   # minutes between writes to flash
CHANGED=0
CRON="/etc/crontabs/root"

cron_off() { grep -q '# data-usage$' "$CRON" 2>/dev/null && sed -i '/# data-usage$/d' "$CRON"; }
# cron_on "<when>" <action>: exactly one line for this add-on
cron_on() {
    line="$1 sh $APP $2 >/dev/null 2>&1 # data-usage"
    grep -qxF "$line" "$CRON" 2>/dev/null && return 0
    mkdir -p "${CRON%/*}"; cron_off
    # a last line with no line ending would otherwise be joined to ours
    [ -s "$CRON" ] && [ -n "$(tail -c 1 "$CRON")" ] && echo >>"$CRON"
    echo "$line" >>"$CRON"
    /etc/init.d/cron restart >/dev/null 2>&1
}
reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then mv "$1.new" "$1"; else mv "$1.new" "$1" && CHANGED=1; fi
}

reset_day() { d="$(sed -n 's/^day //p' "$CONF" 2>/dev/null)"; echo "${d:-1}"; }
limit_of() { sed -n "s/^limit $1 //p" "$CONF" 2>/dev/null; }

# the first day of the current cycle, as YYYYMMDD
cycle() {
    date +'%Y %m %d' | awk -v r="$(reset_day)" '{ y = $1 + 0; m = $2 + 0; if ($3 + 0 < r) { m--; if (!m) { m = 12; y-- } } printf "%04d%02d%02d\n", y, m, r }'
}

counters() { sed -n 's/^ *\([^ :]*\): *\(.*\)$/\1 \2/p' /proc/net/dev | awk '{ print $1, $2, $10 }'; }

# "<device> <link>" of every internet connection that is up
links() {
    uci -q show network | sed -n 's/^network\.\([A-Za-z0-9_]*\)=interface$/\1/p' | while read -r n; do
        case "$n" in
            *6) continue ;;
            wan | secondwan) l=ethernet ;;
            wwan*) l=repeater ;;
            tethering*) l=phone ;;
            modem*) l=cellular ;;
            *) continue ;;
        esac
        d="$(ubus call "network.interface.$n" status 2>/dev/null | jsonfilter -q -e '@.l3_device')"
        [ -n "$d" ] && echo "$d $l"
    done
}

save() { [ -s "$LIVE" ] && { cmp -s "$LIVE" "$SAVED" || { cp "$LIVE" "$SAVED.new" && mv "$SAVED.new" "$SAVED"; }; }; }

# one reading, every minute
sample() {
    # the clock is wrong until the router has been online once: a wrong month would wipe the count
    [ "$(date +%Y)" -ge 2025 ] || return 0
    mkdir -p "$RUN_DIR" "$APP_DIR"
    [ -f "$LIVE" ] || cp "$SAVED" "$LIVE" 2>/dev/null || : >"$LIVE"
    # Nothing in memory: after a restart the counters begin at 0, so all of it is new.
    # Only on the very first install the traffic of before does not count (see install).
    [ -f "$LAST" ] || : >"$LAST"
    links >"$RUN_DIR/links"; counters >"$RUN_DIR/now"
    c="$(cycle)"; old="$(sed -n 's/^cycle //p' "$LIVE")"
    if [ -n "$old" ] && [ "$old" != "$c" ]; then
        # a new month: keep the last 12 totals
        { cat "$APP_DIR/history" 2>/dev/null; awk -v c="$old" '$1 != "cycle" && $1 != "warned" { print c, $0 }' "$LIVE"; } | tail -n 48 >"$APP_DIR/history.new"
        mv "$APP_DIR/history.new" "$APP_DIR/history"
        : >"$LIVE"
    fi
    awk -v c="$c" -v F1="$RUN_DIR/links" -v F2="$LAST" -v F3="$LIVE" '
        BEGIN {
            while ((getline l < F1) > 0) { split(l, a, " "); link[a[1]] = a[2] }
            while ((getline l < F2) > 0) { split(l, a, " "); r[a[1]] = a[2]; t[a[1]] = a[3] }
            while ((getline l < F3) > 0) { split(l, a, " "); if (a[1] == "warned") print l; else if (a[1] != "cycle") { R[a[1]] = a[2]; T[a[1]] = a[3] } }
            print "cycle", c
        }
        ($1 in link) {
            # a counter that went down started again from 0
            dr = $2 - r[$1]; if (dr < 0) dr = $2
            dt = $3 - t[$1]; if (dt < 0) dt = $3
            R[link[$1]] += dr; T[link[$1]] += dt
        }
        END { for (l in R) printf "%s %.0f %.0f\n", l, R[l], T[l] }' "$RUN_DIR/now" >"$LIVE.new" && mv "$LIVE.new" "$LIVE"
    mv "$RUN_DIR/now" "$LAST"
    warn
    [ $(($(date +%M | sed 's/^0//') % SAVE_EVERY)) = 0 ] && save
    return 0
}

# once per link, step and month: a line in the system log (the card shows it all the time)
warn() {
    for l in ethernet repeater phone cellular; do
        g="$(limit_of $l)"; [ -n "$g" ] || continue
        p="$(awk -v l=$l -v g="$g" '$1 == l { printf "%d", ($2 + $3) / g / 10000000 }' "$LIVE")"
        for step in 100 80; do
            [ "${p:-0}" -ge $step ] || continue
            grep -q "^warned $l $step$" "$LIVE" || {
                echo "warned $l $step" >>"$LIVE"
                logger -t data-usage "$l used $p% of its $g GB this month"
            }
            break
        done
    done
}

show() {
    echo "Since $(sed -n 's/^cycle //p' "$LIVE" 2>/dev/null), starts again on day $(reset_day)"
    awk '$1 != "cycle" && $1 != "warned" { printf "%s %.2f\n", $1, ($2 + $3) / 1e9 }' "$LIVE" 2>/dev/null | while read -r l gb; do
        g="$(limit_of "$l")"; echo "$l: $gb GB${g:+ of $g GB}"
    done
}

# set_conf <"limit phone"|"day"> <value>: 0 takes a limit off
set_conf() {
    mkdir -p "$APP_DIR"
    { grep -v "^$1 " "$CONF" 2>/dev/null; [ "$2" = 0 ] || echo "$1 $2"; } >"$CONF.new" && mv "$CONF.new" "$CONF"
}

write_rpc() {
    put "$RPC" <<'LUA'
local M = {}
local LINKS = { ethernet = true, repeater = true, phone = true, cellular = true }

local function lines(path)
    local out, f = {}, io.open(path)
    if f then for l in f:lines() do out[#out + 1] = l end f:close() end
    return out
end

function M.get()
    local used, limit, seen, day, cycle = {}, {}, {}, 1, nil
    for _, l in ipairs(lines("/tmp/data-usage/usage")) do
        local name, rx, tx = l:match("^(%l+) (%d+) (%d+)$")
        if LINKS[name] then used[name] = tonumber(rx) + tonumber(tx) end
        cycle = l:match("^cycle (%d+)$") or cycle
    end
    for _, l in ipairs(lines("/etc/data-usage/conf")) do
        local name, gb = l:match("^limit (%l+) (%d+)$")
        if LINKS[name] then limit[name] = tonumber(gb) end
        day = tonumber(l:match("^day (%d+)$")) or day
    end
    local out = {}
    for _, name in ipairs({ "ethernet", "repeater", "phone", "cellular" }) do
        if used[name] or limit[name] then out[#out + 1] = { link = name, bytes = used[name] or 0, limit = limit[name] or 0 } end
    end
    return { links = out, day = day, cycle = cycle }
end

-- everything is checked before it reaches the shell: a known link and whole numbers only
function M.set(args)
    args = args or {}
    local cmd
    if args.day ~= nil then
        local d = tonumber(args.day)
        if not d or d ~= math.floor(d) or d < 1 or d > 28 then return { error = "The day must be 1 to 28." } end
        cmd = string.format("day %d", d)
    else
        local gb = tonumber(args.limit)
        if not LINKS[args.link] or not gb or gb ~= math.floor(gb) or gb < 0 or gb > 99999 then return { error = "The limit must be a whole number of GB." } end
        cmd = string.format("limit %s %d", args.link, gb)
    end
    os.execute("sh /etc/data-usage/data-usage.sh " .. cmd .. " >/dev/null 2>&1")
    return M.get()
end

return M
LUA
}

write_js() {
    put "$JS" <<'JS'
// Data usage card for the Internet page (MT3000/data-usage.sh)
(function () {
  var NAMES = { ethernet: "Ethernet", repeater: "Repeater", phone: "Tethering", cellular: "Cellular" };
  var data = null, card = null, busy = false, askedAt = 0, open = false, note = "";

  function token() {
    var m = document.cookie.match(/(?:^|; )Admin-Token=([^;]*)/);
    return m ? decodeURIComponent(m[1]).trim() : "";
  }
  function holder() { return document.querySelector(".internet-wrapper > .card-container"); }
  function call(fn, args) {
    return fetch("/rpc", { method: "POST", body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "call", params: [token(), "data_usage", fn, args || {}] }) })
      .then(function (r) { return r.json(); }).then(function (j) { return j.result; });
  }
  function poll() {
    if (busy || !token() || document.hidden || !holder() || Date.now() - askedAt < 30000) return;
    busy = true; askedAt = Date.now();
    call("get").then(function (r) { if (r && Array.isArray(r.links)) { data = r; if (!open) draw(); } })
      .catch(function () {}).then(function () { busy = false; });
  }
  function gb(b) { var v = b / 1e9; return v < 10 ? v.toFixed(2) : v < 100 ? v.toFixed(1) : String(Math.round(v)); }
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; }

  function build() {
    var s = el("style");
    s.textContent = [
      "#wdata{margin:20px auto;border-radius:5px;overflow:hidden;color:var(--text-weak,#667);font-size:13px}",
      "#wdata .wd-head{display:flex;align-items:center;gap:12px;height:60px;padding:0 20px}",
      "#wdata .wd-title{font-size:18px;color:var(--text-regular,#223)}",
      "#wdata .wd-btn{margin-left:auto;background:none;border:0;padding:8px;font:inherit;color:var(--primary,#4a6cf0);cursor:pointer}",
      "#wdata .wd-body{padding:6px 20px 14px}",
      "#wdata .wd-row{display:grid;grid-template-columns:90px 1fr 150px;gap:12px;align-items:center;min-height:34px}",
      "#wdata .wd-row b{font-weight:500;color:var(--text-regular,#223);font-variant-numeric:tabular-nums}",
      "#wdata .wd-val{text-align:right}#wdata .wd-bar{height:6px;border-radius:3px;background:rgba(127,127,127,.2);overflow:hidden}",
      "#wdata .wd-bar i{display:block;height:100%;background:#4a6cf0}#wdata .wd-80 i{background:#c46a00}#wdata .wd-100 i{background:#d03b3b}",
      "#wdata .wd-warn{color:#c46a00}#wdata .wd-over{color:#d03b3b}",
      "#wdata input{width:72px;height:28px;padding:0 8px;border:1px solid rgba(127,127,127,.5);border-radius:4px;background:transparent;color:inherit;font:inherit}",
      "@media(max-width:600px){#wdata .wd-head{height:44px}#wdata .wd-title{font-size:16px}#wdata .wd-row{grid-template-columns:76px 1fr 118px}}"
    ].join("");
    document.head.appendChild(s);
    card = el("div"); card.id = "wdata";
  }

  function save(box) {
    var jobs = [];
    [].forEach.call(box.querySelectorAll("input"), function (i) {
      if (i.value.trim() === i.getAttribute("data-was")) return;
      jobs.push(i.name === "day" ? { day: i.value.trim() } : { link: i.name, limit: i.value.trim() || "0" });
    });
    note = "";
    jobs.reduce(function (p, a) {
      return p.then(function () { return call("set", a); }).then(function (r) { if (!r || r.error) throw new Error(r && r.error || "Not saved."); data = r; });
    }, Promise.resolve()).then(function () { open = false; draw(); }).catch(function (e) { note = e.message; draw(); });
  }

  function draw() {
    if (!data || !place()) return;
    card.textContent = "";
    var head = el("div", "wd-head"), body = el("div", "wd-body"), btn = el("button", "wd-btn", open ? "Save" : "Limits");
    head.appendChild(el("span", "wd-title", "Data used this month"));
    head.appendChild(btn);
    btn.onclick = function () { if (open) save(body); else { open = true; draw(); } };
    function field(name, value, label) {
      var i = el("input"); i.name = name; i.type = "text"; i.inputMode = "numeric"; i.value = value; i.setAttribute("data-was", value); i.setAttribute("aria-label", label); return i;
    }
    // while setting limits every kind of link is there, used or not
    var rows = open ? Object.keys(NAMES).map(function (k) { return data.links.filter(function (l) { return l.link === k; })[0] || { link: k, bytes: 0, limit: 0 }; }) : data.links;
    rows.forEach(function (l) {
      var row = el("div", "wd-row"), pct = l.limit ? l.bytes / l.limit / 1e7 : 0, val = el("span", "wd-val");
      row.appendChild(el("span", "", NAMES[l.link]));
      if (open) {
        row.appendChild(el("span", "", "Limit, empty for none"));
        val.appendChild(field(l.link, l.limit ? String(l.limit) : "", NAMES[l.link] + " limit in GB")); val.appendChild(document.createTextNode(" GB"));
      } else {
        var bar = el("div", l.limit ? "wd-bar" + (pct >= 100 ? " wd-100" : pct >= 80 ? " wd-80" : "") : "");
        if (l.limit) { var fill = el("i"); fill.style.width = Math.min(100, pct) + "%"; bar.appendChild(fill); }
        row.appendChild(bar);
        val.appendChild(el("b", "", gb(l.bytes))); val.appendChild(document.createTextNode(l.limit ? " of " + l.limit + " GB" : " GB"));
      }
      row.appendChild(val); body.appendChild(row);
      if (!open && pct >= 80) body.appendChild(el("div", pct >= 100 ? "wd-over" : "wd-warn", NAMES[l.link] + (pct >= 100 ? " is over its limit." : " is close to its limit.")));
    });
    if (!rows.length) body.appendChild(el("div", "wd-row", "Collecting..."));
    if (open) {
      var r = el("div", "wd-row"), v = el("span", "wd-val"); r.appendChild(el("span", "", "Starts again")); r.appendChild(el("span", "", "Day of the month, 1 to 28"));
      v.appendChild(field("day", String(data.day), "Day of the month")); r.appendChild(v); body.appendChild(r);
    }
    if (note) body.appendChild(el("div", "wd-over", note));
    card.appendChild(head); card.appendChild(body); place();
  }

  // under the connection cards, with their width, colors and shadow
  function place() {
    var box = holder(), first = box && box.querySelector(".card-item");
    if (!first) return false;
    if (!card) build();
    if (card.previousSibling !== box) box.parentNode.insertBefore(card, box.nextSibling);
    card.style.width = first.offsetWidth + "px";
    var shell = box.querySelector(".gl-card-wrapper"), h = box.querySelector(".gl-card-wrapper .header"), b = box.querySelector(".gl-card-wrapper .container");
    if (shell) card.style.boxShadow = getComputedStyle(shell).boxShadow;
    if (h && card.firstChild) card.firstChild.style.background = getComputedStyle(h).backgroundColor;
    if (b && card.lastChild) card.lastChild.style.background = getComputedStyle(b).backgroundColor;
    return true;
  }

  setInterval(function () { if (!holder()) { open = false; note = ""; askedAt = 0; return; } poll(); if (data && card && card.previousSibling !== holder()) draw(); }, 1000);
  window.addEventListener("resize", place);
  poll();
})();
JS
}

write_page() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -f "$HOME_HTML" ] || { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    CHANGED=0
    write_rpc
    [ "$CHANGED" = 1 ] && reload_web
    write_js
    # the address changes with the script, so a browser never keeps an old copy
    tag="<script src=\"/data-usage.js?v=$(sha256sum "$JS" | cut -c1-8)\"></script>"
    grep -qF "$tag" "$HOME_HTML" && return 0
    sed -i -e 's#<script src="/data-usage.js[^"]*"></script>##g' -e "s#</body>#$tag</body>#" "$HOME_HTML"
    grep -qF "$tag" "$HOME_HTML" || { echo "This firmware's admin page is different, so no card was added."; return 1; }
}

install_hook() {
    [ -f "$0" ] || { echo "Save the script to a file first, then run install."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" || return 1
    [ "$0" -ef "$APP" ] || cp "$0" "$APP" || return 1
    cat >"$INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99
STOP=10

stop() {
    /bin/sh $APP save
}

boot() {
    /bin/sh $APP install 2>&1 | logger -t data-usage
}
EOF
    chmod +x "$INIT" && ln -sf ../init.d/data-usage "$BOOT_LINK" || return 1
    # Files listed here survive upgrades. The leading blank line guards against
    # a neighbouring list with no final newline.
    printf '\n%s\n%s\n%s\n%s\n' "$APP_DIR/" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}
# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/data-usage.sh"
self_update() {
    new="/tmp/data-usage.sh.new"
    echo "Getting the latest data-usage.sh from GitHub..."
    if ! wget -qO "$new" "$SELF_URL"; then
        rm -f "/tmp/data-usage.sh.new"; echo "Could not download it, nothing changed."; return 1
    fi
    if ! head -n 1 "$new" | grep -q '^#!/bin/sh' || ! tail -n 1 "$new" | grep -q '^esac' \
        || ! sh -n "$new" 2>/dev/null; then
        rm -f "/tmp/data-usage.sh.new"; echo "The download is not a whole script, nothing changed."; return 1
    fi
    if cmp -s "$new" "$APP" 2>/dev/null; then echo "Already the latest version, applying it again."
    else echo "Newer version found."; fi
    sh "$new" install; rc=$?
    rm -f "/tmp/data-usage.sh.new"
    return $rc
}

case "$1" in
    install)
        first=1; [ -f "$CONF" ] && first=0
        install_hook || exit 1
        # the shutdown link saves the last minutes
        ln -sf ../init.d/data-usage /etc/rc.d/K10data-usage
        echo /etc/rc.d/K10data-usage >>"$KEEP_LIST"
        if [ $first = 1 ]; then echo "day 1" >"$CONF"; mkdir -p "$RUN_DIR"; counters >"$LAST"; fi
        write_page || exit 1
        sample
        cron_on "* * * * *" sample
        echo "Counting. Internet page, Data used this month. Reload with Ctrl+F5." ;;
    sample) sample ;;
    save) save ;;
    limit)
        case "$2" in ethernet | repeater | phone | cellular) ;; *) echo "Links: ethernet, repeater, phone, cellular"; exit 2 ;; esac
        echo "$3" | grep -qE '^[0-9]{1,5}$' || { echo "Give whole GB, like: limit phone 20"; exit 2; }
        set_conf "limit $2" "$(echo "$3" | sed 's/^0*\(.\)/\1/')"
        # a new limit warns afresh
        [ -f "$LIVE" ] && sed -i "/^warned $2 /d" "$LIVE"
        echo "Saved." ;;
    day)
        echo "$2" | grep -qE '^([1-9]|1[0-9]|2[0-8])$' || { echo "The day must be 1 to 28."; exit 2; }
        set_conf day "$2"
        # the count goes on: only its start date moves
        [ -f "$LIVE" ] && sed -i "s/^cycle .*/cycle $(cycle)/" "$LIVE"
        echo "Saved." ;;
    check) show ;;
    uninstall)
        cron_off; /etc/init.d/cron restart >/dev/null 2>&1
        sed -i 's#<script src="/data-usage.js[^"]*"></script>##g' "$HOME_HTML"
        rm -f /www/data-usage.js /usr/lib/oui-httpd/rpc/data_usage /etc/rc.d/K10data-usage
        rm -f /etc/rc.d/S99data-usage /etc/init.d/data-usage /lib/upgrade/keep.d/data-usage
        rm -rf /etc/data-usage /tmp/data-usage
        reload_web
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [install|limit|day|check|uninstall|--update]"; exit 2 ;;
esac
