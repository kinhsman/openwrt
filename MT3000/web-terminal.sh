#!/bin/sh
# GL-MT3000 (firmware 4.x): a shell window inside the admin panel, at System > Terminal.
# A real terminal (colours, arrow keys, vi, top, Ctrl+C), behind the admin login.
# Each visit starts a fresh shell, and it ends by itself a few minutes after you leave.
#
#   sh web-terminal.sh             install (redone after firmware upgrades)
#   sh web-terminal.sh check       show what is installed and how many shells are open
#   sh web-terminal.sh uninstall   remove it
#   sh web-terminal.sh --update    get the latest from GitHub and install it again
#
# The screen is drawn by xterm.js (MIT licence), downloaded once from jsdelivr
# and checked against the fingerprints below before it is used.

APP_DIR="/etc/web-terminal"
APP="$APP_DIR/web-terminal.sh"
CORE="$APP_DIR/terminal.lua"
SESSION="$APP_DIR/session.sh"
SHELL_SCRIPT="$APP_DIR/shell.sh"
WEB_DIR="/www/web-terminal"
RPC="/usr/lib/oui-httpd/rpc/web_terminal"   # what the page talks to
VALIDATOR="/usr/share/gl-validator.d/web_terminal.lua"
PAGE="/www/views/gl-sdk4-ui-webterminal.common.js.gz"
MENU="/usr/share/oui/menu.d/web-terminal.json"
INIT="/etc/init.d/web-terminal"
BOOT_LINK="/etc/rc.d/S99web-terminal"
KEEP_LIST="/lib/upgrade/keep.d/web-terminal"
RUN_DIR="/tmp/web-terminal"
CHANGED=0

CDN="https://cdn.jsdelivr.net/npm"
XTERM_JS="@xterm/xterm@6.0.0/lib/xterm.js"
XTERM_JS_SUM="14903579ff54664cd72f8e8699e6961a6272c21863ec1c3b118cdc8af5d4a972"
XTERM_CSS="@xterm/xterm@6.0.0/css/xterm.css"
XTERM_CSS_SUM="854a7c0fb70e8b1a083c16797ab827299fb18744f5ad34f227b48337e33293c6"
FIT_JS="@xterm/addon-fit@0.11.0/lib/addon-fit.js"
FIT_JS_SUM="ba3ea256ce0620a0992a197d6c9baea64823fc93d8da07a9e366ca9943c18527"

reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then rm -f "$1.new"
    else mv "$1.new" "$1" && CHANGED=1; fi
}

sum_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# get <file> <path on the CDN> <sha256>: keep a checked copy in $APP_DIR
get() {
    [ "$(sum_of "$APP_DIR/$1")" = "$3" ] && return 0
    curl -fsSL --connect-timeout 15 --max-time 120 -o "$APP_DIR/$1.new" "$CDN/$2" 2>/dev/null ||
        wget -qO "$APP_DIR/$1.new" "$CDN/$2" 2>/dev/null
    if [ "$(sum_of "$APP_DIR/$1.new")" = "$3" ]; then
        mv "$APP_DIR/$1.new" "$APP_DIR/$1"
    else
        rm -f "$APP_DIR/$1.new"
        echo "Could not download $1 (the router needs internet for this, once)."
        return 1
    fi
}

write_session() {
    put "$SESSION" <<'SH'
#!/bin/sh
# One shell window. telnetd only lends us a real terminal (a pty): its input
# comes from a pipe and its output goes to a file, and nothing listens on the network.
dir="$1"
cd "$dir" || exit 1
me=$$
echo "$me" >pid
exec 3<>in
[ -s init ] && cat init >&3
# The page keeps reading while it is open: three minutes of silence end
# the shell, and the leftovers are swept away half a minute after it ended.
(
    while kill -0 "$me" 2>/dev/null; do
        sleep 10
        last="$(cat seen 2>/dev/null)"
        [ -n "$last" ] && [ $(($(date +%s) - last)) -gt 180 ] && kill "$me"
    done
    sleep 30
    rm -rf "$dir"
) >/dev/null 2>&1 &
exec telnetd -i -l /etc/web-terminal/shell.sh <&3 >>out 2>/dev/null
SH
    put "$SHELL_SCRIPT" <<'SH'
#!/bin/sh
export TERM=xterm HOME=/root
cd /root
exec /bin/ash -l
SH
    chmod 755 "$SESSION" "$SHELL_SCRIPT"
}

write_core() {
    put "$CORE" <<'LUA'
-- What the Terminal page talks to: start a shell, send keys, read what it printed.
local cjson = require "cjson"

local DIR = "/etc/web-terminal"
local RUN = "/tmp/web-terminal"
local MAX_SHELLS = 4          -- the oldest one is closed to make room
local MAX_OUT = 1048576       -- the output file is emptied once it is this big and read
local CHUNK = 49152          -- most bytes sent back per read
local MAX_IN = 65536

local M = {}

local function sh(cmd)
    local p = io.popen(cmd .. " 2>/dev/null")
    local out = p:read("*a") or ""
    p:close()
    return out
end

local function read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function write(path, s)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end

-- base64, so any byte can travel inside JSON
local ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local ENC, DEC = {}, {}
for i = 1, 64 do
    ENC[i - 1] = ALPHA:sub(i, i)
    DEC[ALPHA:byte(i)] = i - 1
end

local function b64enc(s)
    local out, n = {}, 0
    for i = 1, #s, 3 do
        local a, b, c = s:byte(i, i + 2)
        local v = a * 65536 + (b or 0) * 256 + (c or 0)
        n = n + 1
        out[n] = ENC[math.floor(v / 262144)] .. ENC[math.floor(v / 4096) % 64] ..
            (b and ENC[math.floor(v / 64) % 64] or "=") .. (c and ENC[v % 64] or "=")
    end
    return table.concat(out)
end

local function b64dec(s)
    local out, n, v, k = {}, 0, 0, 0
    for i = 1, #s do
        local d = DEC[s:byte(i)]
        if d then
            v, k = v * 64 + d, k + 1
            if k == 4 then
                n = n + 1
                out[n] = string.char(math.floor(v / 65536), math.floor(v / 256) % 256, v % 256)
                v, k = 0, 0
            end
        end
    end
    n = n + 1
    if k == 2 then out[n] = string.char(math.floor(v / 16))
    elseif k == 3 then out[n] = string.char(math.floor(v / 1024), math.floor(v / 4) % 256) end
    return table.concat(out)
end

-- telnet: the window size is sent as bytes in the input, and a 255 byte is doubled
local function esc(n)
    local c = string.char(n)
    return n == 255 and c .. c or c
end

local function size_bytes(cols, rows)
    return "\255\250\031" .. esc(math.floor(cols / 256)) .. esc(cols % 256) ..
        esc(math.floor(rows / 256)) .. esc(rows % 256) .. "\255\240"
end

local function clamp(v, lo, hi, default)
    v = tonumber(v) or default
    return math.max(lo, math.min(hi, math.floor(v)))
end

local function dir_of(id)
    if type(id) == "string" and #id == 16 and id:match("^%x+$") then return RUN .. "/" .. id end
end

local function seen_age(dir)
    local t = tonumber(read(dir .. "/seen") or "")
    return t and os.time() - t or nil
end

-- "run", "starting" (the shell script has not written its number yet) or "gone"
local function state(dir)
    local pid = tonumber(read(dir .. "/pid") or "")
    if not pid then
        local a = seen_age(dir)
        return (a and a < 10) and "starting" or "gone"
    end
    local cmd = read("/proc/" .. pid .. "/cmdline")
    return (cmd and cmd:find("telnetd", 1, true)) and "run" or "gone"
end

local function close_dir(dir)
    local pid = tonumber(read(dir .. "/pid") or "")
    if pid and state(dir) == "run" then sh("kill " .. pid) end
    sh("rm -rf " .. dir)
end

local function shells()
    local list = {}
    for id in sh("ls -1 " .. RUN):gmatch("%x+") do
        local dir = dir_of(id)
        if dir then list[#list + 1] = { dir = dir, age = seen_age(dir) or 1e9 } end
    end
    return list
end

function M.open(a)
    a = type(a) == "table" and a or {}
    local cols, rows = clamp(a.cols, 20, 500, 80), clamp(a.rows, 5, 200, 24)
    sh("mkdir -p -m 700 " .. RUN)

    local live = {}
    for _, s in ipairs(shells()) do
        if state(s.dir) == "gone" then close_dir(s.dir) else live[#live + 1] = s end
    end
    table.sort(live, function(x, y) return x.age < y.age end)   -- newest first
    for i = MAX_SHELLS, #live do close_dir(live[i].dir) end

    local f = io.open("/dev/urandom", "rb")
    local raw = f and f:read(8)
    if f then f:close() end
    if not raw or #raw < 8 then return { error = "No random numbers." } end
    local id = (raw:gsub(".", function(c) return string.format("%02x", c:byte()) end))
    local dir = RUN .. "/" .. id
    sh("mkdir -m 700 " .. dir .. " && mkfifo -m 600 " .. dir .. "/in && : >" .. dir .. "/out")
    write(dir .. "/seen", tostring(os.time()))
    write(dir .. "/init", size_bytes(cols, rows))
    sh("start-stop-daemon -b -S -n wt-" .. id .. " -x /bin/sh -- " .. DIR .. "/session.sh " .. dir .. " >/dev/null")
    return { id = id }
end

local function out_size(dir)
    local f = io.open(dir .. "/out", "rb")
    if not f then return nil end
    local n = f:seek("end")
    f:close()
    return n
end

-- With wait set, a read with nothing new is held open (up to 2 s) and answered the
-- moment the shell prints. That keeps the panel quiet while nothing happens.
function M.read(a)
    a = type(a) == "table" and a or {}
    local dir = dir_of(a.id)
    local size = dir and out_size(dir)
    if not size then return { alive = false, data = "", pos = 0, gen = 0 } end

    write(dir .. "/seen", tostring(os.time()))
    local gen = tonumber(read(dir .. "/gen") or "") or 0
    local pos = tonumber(a.pos) or 0
    if tonumber(a.gen) ~= gen or pos < 0 or pos > size then pos = 0 end

    local st = state(dir)
    local wait = tonumber(a.wait) or 0
    if ngx and wait > 0 and size <= pos and st ~= "gone" then
        local stop = ngx.now() + math.min(wait, 2)
        while ngx.now() < stop do
            ngx.sleep(0.04)
            size = out_size(dir) or size
            st = state(dir)
            if size ~= pos or st == "gone" then break end
        end
        write(dir .. "/seen", tostring(os.time()))
        if size < pos then pos = 0 end
    end

    local data = ""
    if size > pos then
        local f = io.open(dir .. "/out", "rb")
        if f then
            f:seek("set", pos)
            data = f:read(math.min(CHUNK, size - pos)) or ""
            f:close()
        end
    end
    pos = pos + #data

    if pos >= size and size > MAX_OUT then   -- read everything and it is big: start the file over
        write(dir .. "/out", "")
        gen = gen + 1
        write(dir .. "/gen", tostring(gen))
        pos = 0
    end
    return { alive = st ~= "gone", data = b64enc(data), pos = pos, gen = gen }
end

-- send bytes into the shell's input pipe
local function feed(a, bytes)
    local dir = dir_of(a.id)
    local st = dir and state(dir)
    if st == "starting" then return { ok = false, retry = true } end
    if st ~= "run" then return { ok = false, alive = false } end
    local f = io.open(dir .. "/in", "ab")
    if not f then return { ok = false, alive = false } end
    f:write(bytes)
    f:close()
    return { ok = true }
end

function M.write(a)
    a = type(a) == "table" and a or {}
    if type(a.data) ~= "string" or #a.data > MAX_IN * 2 then return { ok = false } end
    local bytes = b64dec(a.data)
    if #bytes > MAX_IN then return { ok = false } end
    -- the page numbers what it sends, and sends a chunk again when no answer came
    -- back: a number already seen is not typed twice
    local dir, seq = dir_of(a.id), tonumber(a.seq)
    if dir and seq and seq <= (tonumber(read(dir .. "/wseq") or "") or 0) then return { ok = true } end
    local r = feed(a, (bytes:gsub("\255", "\255\255")))
    if r.ok and dir and seq then write(dir .. "/wseq", tostring(seq)) end
    return r
end

function M.resize(a)
    a = type(a) == "table" and a or {}
    return feed(a, size_bytes(clamp(a.cols, 20, 500, 80), clamp(a.rows, 5, 200, 24)))
end

function M.close(a)
    local dir = dir_of(type(a) == "table" and a.id)
    if dir then close_dir(dir) end
    return { ok = true }
end

function M.status()
    local n = 0
    for _, s in ipairs(shells()) do
        if state(s.dir) == "run" then n = n + 1 end
    end
    return { open = n }
end

return M
LUA
}

# "cpu": CPU use and the busiest programs in plain words (top is hard to read)
write_cpu() {
    put "$APP_DIR/cpu.lua" <<'LUA'
-- cpu [count] [-w]: how busy the router is and which programs use it. -w keeps updating.
local limit, watch = 12, false
for _, a in ipairs(arg) do
    if a == "-w" then watch = true elseif tonumber(a) then limit = tonumber(a) end
end

local function read(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local me = (read("/proc/self/stat") or ""):match("^(%d+)")

local function snapshot()
    local s = { procs = {}, cores = 0 }
    for line in (read("/proc/stat") or ""):gmatch("[^\n]+") do
        if line:match("^cpu%s") then
            local v = {}
            for n in line:gmatch("%d+") do v[#v + 1] = tonumber(n) end
            s.total = 0
            for i = 1, 8 do s.total = s.total + (v[i] or 0) end
            s.idle, s.wait = v[4] or 0, v[5] or 0
        elseif line:match("^cpu%d") then
            s.cores = s.cores + 1
        end
    end
    local ls = io.popen("ls -1 /proc 2>/dev/null")
    for pid in ls:lines() do
        if pid:match("^%d+$") then
            local st = read("/proc/" .. pid .. "/stat")
            local comm, rest
            if st then comm, rest = st:match("^%d+ %((.*)%) (.*)$") end
            if comm and pid ~= me then
                local f = {}
                for w in rest:gmatch("%S+") do f[#f + 1] = w end
                local mem = read("/proc/" .. pid .. "/statm")
                s.procs[pid] = {
                    comm = comm,
                    ticks = (tonumber(f[12]) or 0) + (tonumber(f[13]) or 0),
                    -- memory only this program holds (workers of one program share most of theirs)
                    rss = math.max((tonumber(mem and mem:match("^%d+ (%d+)")) or 0)
                        - (tonumber(mem and mem:match("^%d+ %d+ (%d+)")) or 0), 0) * 4096,
                }
            end
        end
    end
    ls:close()
    return s
end

-- a name a person recognises: scripts show their own name, kernel threads are one line
local function label(pid, comm)
    local cmd = read("/proc/" .. pid .. "/cmdline") or ""
    if cmd == "" then return "kernel tasks" end
    if comm == "lua" or comm == "sh" or comm == "ash" or comm == "eco" or comm == "bash" then
        local first = true
        for arg in cmd:gmatch("([^%z]+)") do
            if first then first = false
            elseif arg:sub(1, 1) ~= "-" then return comm .. " " .. (arg:match("([^/]+)$") or arg) end
        end
    end
    return comm
end

local function show(a, b)
    local dt = math.max(b.total - a.total, 1)
    local busy = 100 * (dt - (b.idle - a.idle) - (b.wait - a.wait)) / dt
    local rows, by = {}, {}
    for pid, p in pairs(b.procs) do
        local name = label(pid, p.comm)
        local r = by[name]
        if not r then r = { name = name, n = 0, cpu = 0, rss = 0 }; by[name] = r; rows[#rows + 1] = r end
        local before = a.procs[pid]
        r.n = r.n + 1
        r.cpu = r.cpu + 100 * (p.ticks - (before and before.ticks or 0)) / dt
        r.rss = r.rss + p.rss
    end
    table.sort(rows, function(x, y)
        if math.abs(x.cpu - y.cpu) > 0.05 then return x.cpu > y.cpu end
        return x.rss > y.rss
    end)

    local mem = read("/proc/meminfo") or ""
    local total = tonumber(mem:match("MemTotal:%s+(%d+)")) or 0
    local avail = tonumber(mem:match("MemAvailable:%s+(%d+)")) or 0
    local load = (read("/proc/loadavg") or ""):match("^(%S+)") or "?"
    local up = tonumber((read("/proc/uptime") or ""):match("^(%d+)")) or 0
    local temp = tonumber(read("/sys/class/thermal/thermal_zone0/temp") or "")
    local t = tty and "\27[1m" or ""
    local z = tty and "\27[0m" or ""

    print(string.format("%sCPU %d%% busy%s  (%d cores, load %s)", t, math.floor(busy + 0.5), z, b.cores, load))
    print(string.format("Memory %d of %d MB used, %d MB free", math.floor((total - avail) / 1024), math.floor(total / 1024), math.floor(avail / 1024)))
    print(string.format("Up %dd %dh%s", math.floor(up / 86400), math.floor(up % 86400 / 3600),
        temp and string.format(", %d C", math.floor(temp / 1000)) or ""))
    print()
    print(t .. " CPU%  MEM MB  PROGRAM" .. z)
    for i = 1, math.min(limit, #rows) do
        local r = rows[i]
        print(string.format("%5.1f %7.1f  %s%s", r.cpu, r.rss / 1048576, r.name:sub(1, 26), r.n > 1 and (" x" .. r.n) or ""))
    end
end

tty = os.execute("[ -t 1 ]") == 0
-- Lua ignores Ctrl+C while it waits for a command it started, but that command
-- stops, so a wait that did not end normally means Ctrl+C: leave.
local function pause()
    if os.execute("sleep 1") ~= 0 then os.exit(130) end
end
local prev = snapshot()
repeat
    pause()
    local now = snapshot()
    if watch then io.write("\27[H\27[2J") end
    show(prev, now)
    if watch then print("\nUpdates every second. Ctrl+C to stop.") end
    prev = now
until not watch
LUA
    printf '#!/bin/sh\nexec lua %s/cpu.lua "$@"\n' "$APP_DIR" | put /usr/bin/cpu
    chmod 755 /usr/bin/cpu
}

write_page() {
    cat >/tmp/web-terminal-page.js <<'JS'
(function () {
  "use strict";
  var BASE = "/web-terminal/", VER = "6.0.0";
  var CSS = [
    ".wt-wrap{padding:20px 0}",
    ".wt-bar{display:flex;flex-wrap:wrap;gap:6px;align-items:center;margin-bottom:8px}",
    ".wt-key{height:30px;min-width:44px;padding:0 10px;border:1px solid var(--divider);border-radius:4px;background:var(--background-card);color:var(--text-regular);font-size:13px;cursor:pointer}",
    ".wt-key:hover{border-color:#5272f7;color:#5272f7}",
    ".wt-key.wt-new{background:#5272f7;border-color:#5272f7;color:#fff}",
    ".wt-state{margin-left:auto;font-size:12px;color:var(--text-weak)}",
    ".wt-paste{margin-bottom:8px}",
    ".wt-box{display:block;width:100%;box-sizing:border-box;padding:8px;border:1px solid var(--divider);border-radius:4px;background:#16181d;color:#d7dae0;font:16px Menlo,Consolas,monospace}",
    ".wt-prow{display:flex;gap:6px;margin-top:6px}",
    ".wt-term{height:calc(100vh - 300px);min-height:320px;padding:8px 2px 4px 8px;border-radius:4px;background:#16181d;overflow:hidden}",
    ".wt-term .xterm,.wt-term .xterm-viewport{height:100%}",
    "@media(max-width:600px){.wt-bar{flex-wrap:nowrap;gap:4px}.wt-key{flex:1 1 0;min-width:0;height:44px;padding:0 2px;font-size:12px}.wt-ok{display:none}.wt-term{height:calc(100vh - 300px);min-height:240px}}"
  ].join("");

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "web_terminal", method, args || {}]);
  }

  function addTag(tag, attrs) {
    return new Promise(function (resolve, reject) {
      var el = document.createElement(tag);
      for (var k in attrs) el[k] = attrs[k];
      el.onload = resolve;
      el.onerror = reject;
      document.head.appendChild(el);
    });
  }
  function loadFiles() {
    if (window.Terminal && window.FitAddon) return Promise.resolve();
    if (!document.getElementById("wt-css"))
      addTag("link", { id: "wt-css", rel: "stylesheet", href: BASE + "xterm.css?v=" + VER });
    return addTag("script", { src: BASE + "xterm.js?v=" + VER })
      .then(function () { return addTag("script", { src: BASE + "addon-fit.js?v=" + VER }); });
  }

  function toB64(text) {
    var bytes = new TextEncoder().encode(text), s = "";
    for (var i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
    return btoa(s);
  }
  function fromB64(b64) {
    var s = atob(b64), bytes = new Uint8Array(s.length);
    for (var i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i);
    return bytes;
  }

  // The shell's terminal speaks telnet. Drop its negotiation bytes, keep the text.
  function Filter() { this.st = 0; }
  Filter.prototype.run = function (bytes) {
    var out = new Uint8Array(bytes.length), n = 0, st = this.st;
    for (var i = 0; i < bytes.length; i++) {
      var b = bytes[i];
      if (st === 0) { if (b === 255) st = 1; else out[n++] = b; }
      else if (st === 1) { st = b >= 251 && b <= 254 ? 2 : b === 250 ? 3 : 0; }
      else if (st === 2) st = 0;
      else if (st === 3) { if (b === 255) st = 4; }
      else st = b === 240 ? 0 : 3;
    }
    this.st = st;
    return out.subarray(0, n);
  };

  function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) { navigator.clipboard.writeText(text); return; }
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.style.cssText = "position:fixed;opacity:0";
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand("copy"); } catch (e) { /* nothing else to try */ }
    document.body.removeChild(ta);
  }

  return {
    name: "webterminal",
    data: function () { return { state: "Starting...", live: false, pasteOpen: false, pasteText: "" }; },
    mounted: function () {
      var vm = this;
      vm.dead = false;
      vm.onWindow = function () { vm.refit(); };
      window.addEventListener("resize", vm.onWindow);
      loadFiles().then(function () { vm.begin(); }).catch(function () {
        vm.state = "The terminal files are missing. Run the install command again.";
      });
    },
    beforeDestroy: function () {
      this.dead = true;
      window.removeEventListener("resize", this.onWindow);
      this.teardown();
    },
    methods: {
      teardown: function () {
        clearTimeout(this.timer);
        clearTimeout(this.sizeTimer);
        clearTimeout(this.rwatch);
        clearTimeout(this.wwatch);
        this.rtok = (this.rtok || 0) + 1;
        this.wtok = (this.wtok || 0) + 1;
        if (this.watch) { this.watch.disconnect(); this.watch = null; }
        if (this.id) { rpc("close", { id: this.id }).catch(function () {}); this.id = null; }
        if (this.term) { this.term.dispose(); this.term = null; }
        this.live = false;
      },
      begin: function () {
        var vm = this, el = vm.$refs.term;
        if (vm.dead || !el) return;
        vm.teardown();
        el.innerHTML = "";
        var term = new window.Terminal({
          cursorBlink: true, fontSize: 14, lineHeight: 1.2, scrollback: 5000,
          fontFamily: 'Menlo, Consolas, "DejaVu Sans Mono", monospace',
          theme: { background: "#16181d", foreground: "#d7dae0", cursor: "#d7dae0" }
        });
        var fit = new window.FitAddon.FitAddon();
        term.loadAddon(fit);
        term.open(el);
        fit.fit();
        term.attachCustomKeyEventHandler(function (e) {
          // copy what is selected; otherwise Ctrl+C goes to the shell as usual
          if (e.type === "keydown" && (e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "c" && term.hasSelection()) {
            copyText(term.getSelection());
            return false;
          }
          return true;
        });
        term.onData(function (d) { vm.send(d); });
        term.onResize(function (s) {
          clearTimeout(vm.sizeTimer);
          vm.sizeTimer = setTimeout(function () {
            if (vm.id) rpc("resize", { id: vm.id, cols: s.cols, rows: s.rows }).catch(function () {});
          }, 150);
        });
        vm.term = term;
        vm.fit = fit;
        vm.filter = new Filter();
        vm.pos = 0; vm.gen = 0; vm.queue = ""; vm.chunk = null; vm.seq = 0; vm.failSince = 0;
        vm.sending = false; vm.reading = false;
        if (window.ResizeObserver) { vm.watch = new ResizeObserver(function () { vm.refit(); }); vm.watch.observe(el); }
        vm.state = "Starting...";
        rpc("open", { cols: term.cols, rows: term.rows }).then(function (r) {
          if (vm.dead || vm.term !== term) { if (r && r.id) rpc("close", { id: r.id }); return; }
          if (!r || !r.id) { vm.state = (r && r.error) || "Could not start a shell."; return; }
          vm.id = r.id;
          vm.live = true;
          vm.state = "Connected";
          term.focus();
          vm.pump(0);
        }).catch(function () { vm.state = "Could not start a shell."; });
      },
      refit: function () {
        var vm = this;
        clearTimeout(vm.fitTimer);
        vm.fitTimer = setTimeout(function () { if (vm.fit && vm.term) { try { vm.fit.fit(); } catch (e) { /* page is hidden */ } } }, 100);
      },
      pump: function (delay) {
        var vm = this;
        clearTimeout(vm.timer);
        if (delay) vm.timer = setTimeout(function () { vm.pull(); }, delay);
        else vm.pull();   // straight away, so a hidden tab is not slowed by timers
      },
      pull: function () {
        var vm = this, term = vm.term;
        if (vm.dead || !vm.id || vm.reading) return;
        var token = ++vm.rtok, began = Date.now();
        vm.reading = true;
        // a reply that never comes is given up on after 5 s; late replies are ignored
        clearTimeout(vm.rwatch);
        vm.rwatch = setTimeout(function () {
          if (vm.reading && vm.rtok === token) { vm.reading = false; vm.pump(0); }
        }, 5000);
        rpc("read", { id: vm.id, pos: vm.pos, gen: vm.gen, wait: 1 }).then(function (r) {
          if (vm.rtok !== token || vm.dead || vm.term !== term) return;
          clearTimeout(vm.rwatch);
          vm.reading = false;
          vm.failSince = 0;
          if (vm.state === "Reconnecting...") vm.state = "Connected";
          if (r.data) term.write(vm.filter.run(fromB64(r.data)));
          vm.pos = r.pos;
          vm.gen = r.gen;
          if (!r.alive && !r.data) { vm.finish("Session ended"); return; }
          // the router holds an empty read for about a second; if it came back at once, ease off
          vm.pump(r.data || Date.now() - began > 400 ? 0 : 200);
        }).catch(function () {
          if (vm.rtok !== token || vm.dead || vm.term !== term) return;
          clearTimeout(vm.rwatch);
          vm.reading = false;
          vm.lost();
          vm.pump(vm.failSince ? 1000 : 300);
        });
      },
      lost: function () {
        if (!this.failSince) this.failSince = Date.now();
        if (Date.now() - this.failSince > 90000) { this.finish("Connection lost"); return; }
        this.state = "Reconnecting...";
      },
      finish: function (why) {
        this.live = false;
        this.state = why;
        this.rtok += 1;
        this.wtok += 1;
        if (this.id) { rpc("close", { id: this.id }).catch(function () {}); this.id = null; }
        if (this.term) this.term.write("\r\n\x1b[2m[" + why.toLowerCase() + "]\x1b[0m\r\n");
      },
      send: function (text) {
        this.queue += text;
        this.flush();
      },
      flush: function () {
        var vm = this;
        if (vm.sending || !vm.id || !vm.live) return;
        if (!vm.chunk) {   // the chunk in hand stays until the router has it
          if (!vm.queue) return;
          var n = Math.min(vm.queue.length, 4096), code = vm.queue.charCodeAt(n - 1);
          if (code >= 0xD800 && code < 0xDC00 && n < vm.queue.length) n += 1;   // keep a pair together
          vm.chunk = vm.queue.slice(0, n);
          vm.queue = vm.queue.slice(n);
          vm.seq += 1;
          vm.chunkSeq = vm.seq;
        }
        var token = ++vm.wtok;
        vm.sending = true;
        clearTimeout(vm.wwatch);
        vm.wwatch = setTimeout(function () {
          if (vm.sending && vm.wtok === token) { vm.sending = false; vm.flush(); }
        }, 5000);
        rpc("write", { id: vm.id, data: toB64(vm.chunk), seq: vm.chunkSeq }).then(function (r) {
          if (vm.wtok !== token || vm.dead) return;
          clearTimeout(vm.wwatch);
          vm.sending = false;
          if (r && r.retry) { setTimeout(function () { vm.flush(); }, 100); return; }
          vm.chunk = null;
          if (!vm.reading) vm.pump(0);
          vm.flush();
        }).catch(function () {
          if (vm.wtok !== token || vm.dead) return;
          clearTimeout(vm.wwatch);
          vm.sending = false;
          vm.lost();
          setTimeout(function () { vm.flush(); }, 500);
        });
      },
      // One tap: read the clipboard (iOS asks once with a Paste bubble). If that is
      // not allowed, open a real text box, where a long press shows Paste.
      paste: function () {
        var vm = this;
        if (!vm.live || !vm.term) return;
        if (navigator.clipboard && navigator.clipboard.readText && window.isSecureContext) {
          navigator.clipboard.readText().then(function (t) {
            if (t) { vm.term.paste(t); vm.term.focus(); } else vm.pasteOpen = true;
          }).catch(function () { vm.pasteOpen = true; });
        } else vm.pasteOpen = true;
      },
      sendPaste: function (run) {
        if (!this.pasteText || !this.term) return;
        this.term.paste(this.pasteText);
        if (run) this.send("\r");
        this.pasteText = "";
        this.pasteOpen = false;
        this.term.focus();
      },
      press: function (seq) {
        if (seq.length === 1 && seq !== "\t" && seq !== "\x1b" && seq !== "\x03") {
          var app = this.term && this.term.modes.applicationCursorKeysMode;
          seq = (app ? "\x1bO" : "\x1b[") + seq;
        }
        this.send(seq);
        if (this.term) this.term.focus();
      }
    },
    render: function (h) {
      var vm = this;
      function key(label, seq) {
        return h("button", { staticClass: "wt-key", attrs: { type: "button", disabled: !vm.live }, on: { click: function () { vm.press(seq); } } }, [label]);
      }
      var bar = [
        h("button", { staticClass: "wt-key", attrs: { type: "button", disabled: !vm.live }, on: { click: vm.paste } }, ["Paste"]),
        key("Esc", "\x1b"), key("Tab", "\t"), key("Ctrl+C", "\x03"),
        key("Up", "A"), key("Down", "B"), key("Left", "D"), key("Right", "C")
      ];
      if (!vm.live && vm.term)
        bar.push(h("button", { staticClass: "wt-key wt-new", attrs: { type: "button" }, on: { click: function () { vm.begin(); } } }, ["New shell"]));
      bar.push(h("span", { staticClass: "wt-state" + (vm.live ? " wt-ok" : "") }, [vm.state]));
      return h("div", { staticClass: "wt-wrap" }, [
        h("style", [CSS]),
        h("gl-title", { attrs: { title: "Terminal" } }),
        h("gl-card", [
          h("div", { staticClass: "wt-bar" }, bar),
          vm.pasteOpen ? h("div", { staticClass: "wt-paste" }, [
            h("textarea", {
              staticClass: "wt-box",
              attrs: { rows: 3, placeholder: "Press and hold here, tap Paste, then tap Send", autocapitalize: "off", autocorrect: "off", spellcheck: "false" },
              domProps: { value: vm.pasteText },
              on: { input: function (e) { vm.pasteText = e.target.value; } }
            }),
            h("div", { staticClass: "wt-prow" }, [
              h("button", { staticClass: "wt-key wt-new", attrs: { type: "button", disabled: !vm.pasteText }, on: { click: function () { vm.sendPaste(false); } } }, ["Send"]),
              h("button", { staticClass: "wt-key wt-new", attrs: { type: "button", disabled: !vm.pasteText }, on: { click: function () { vm.sendPaste(true); } } }, ["Send and press Enter"]),
              h("button", { staticClass: "wt-key", attrs: { type: "button" }, on: { click: function () { vm.pasteOpen = false; vm.pasteText = ""; } } }, ["Close"])
            ])
          ]) : null,
          h("div", { ref: "term", staticClass: "wt-term" })
        ])
      ]);
    }
  };
})()
JS
}

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -d /usr/share/oui/menu.d ] ||
        { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    [ -x /usr/sbin/telnetd ] || busybox telnetd --help >/dev/null 2>&1 ||
        { echo "This firmware has no terminal support (telnetd) to build on."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" "$WEB_DIR" && chmod 700 "$APP_DIR" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    get xterm.js "$XTERM_JS" "$XTERM_JS_SUM" || return 1
    get xterm.css "$XTERM_CSS" "$XTERM_CSS_SUM" || return 1
    get addon-fit.js "$FIT_JS" "$FIT_JS_SUM" || return 1
    for f in xterm.js xterm.css addon-fit.js; do
        cmp -s "$APP_DIR/$f" "$WEB_DIR/$f" || cp "$APP_DIR/$f" "$WEB_DIR/$f" || return 1
    done

    CHANGED=0
    write_session
    write_core
    write_cpu
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    # The panel refuses + and = in what a page sends. The keys travel as base64, so
    # the writing call is exempt (the core checks its input itself).
    put "$VALIDATOR" <<'EOF'
return { write = true }
EOF
    [ "$CHANGED" = 1 ] && reload_web

    write_page && gzip -9 -c /tmp/web-terminal-page.js >"$PAGE.new" && chmod 644 "$PAGE.new" && mv "$PAGE.new" "$PAGE"
    rm -f /tmp/web-terminal-page.js
    cat >"$MENU" <<'EOF'
{"index":95,"view":"webterminal","title":"Terminal","level":2,"parent":"system","parent_icon":"setting","parent_index":70,"show_mode":["router","wds","relay","mesh","ap"]}
EOF

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t web-terminal\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/web-terminal" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$APP_DIR/xterm.js" "$APP_DIR/xterm.css" \
        "$APP_DIR/addon-fit.js" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/web-terminal.sh"
self_update() {
    new="/tmp/web-terminal.sh.new"
    echo "Getting the latest web-terminal.sh from GitHub..."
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
        echo "Terminal is ready: System > Terminal. Reload with Ctrl+F5." ;;
    check)
        [ -f "$PAGE" ] && echo "Terminal page: installed" || { echo "Terminal page: not installed"; exit 0; }
        [ -f "$CORE" ] && lua -e "print('Shells open: ' .. dofile('$CORE').status().open)"
        for f in xterm.js xterm.css addon-fit.js; do
            [ -f "$WEB_DIR/$f" ] && echo "$f: ok" || echo "$f: missing"
        done ;;
    uninstall)
        [ -f "$CORE" ] && lua -e "local m = dofile('$CORE')
            for id in io.popen('ls -1 $RUN_DIR 2>/dev/null'):read('*a'):gmatch('%x+') do m.close({ id = id }) end"
        rm -f /usr/bin/cpu "$PAGE" "$MENU" "$RPC" "$VALIDATOR" "$BOOT_LINK" "$INIT" "$KEEP_LIST"
        rm -rf "$WEB_DIR" "$RUN_DIR" "$APP_DIR"
        reload_web
        echo "Removed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
