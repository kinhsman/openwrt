#!/bin/sh
# GL-MT3000 (firmware 4.x): sync another AdGuard Home's settings into the router's own, from a panel on the
# AdGuard Home page. Keep an exact copy on a schedule, or sync once and edit afterwards.
# The sync engine is the one in kinhsman/nucbox-travel-router (openwrt/ag-sync.uc), in Lua for this firmware.
#
#   sh adguard-sync.sh             install (redone after firmware upgrades)
#   sh adguard-sync.sh check       check both AdGuards now and show the result. Changes nothing.
#   sh adguard-sync.sh uninstall   remove it and put back what AdGuard had before the first sync
#   sh adguard-sync.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/adguard-sync"
APP="$APP_DIR/adguard-sync.sh"
CORE="$APP_DIR/sync.lua"
PANEL="$APP_DIR/panel.js"
BEFORE="$APP_DIR/before-copy.yaml"
AGH_CONFIG="/etc/AdGuardHome/config.yaml"
RPC="/usr/lib/oui-httpd/rpc/adguard_sync"            # what the panel talks to
VALIDATOR="/usr/share/gl-validator.d/adguard_sync.lua"
PAGE="/www/views/gl-sdk4-ui-adguardhome.common.js.gz"
INIT="/etc/init.d/adguard-sync"
BOOT_LINK="/etc/rc.d/S99adguard-sync"
KEEP_LIST="/lib/upgrade/keep.d/adguard-sync"
CRON="/etc/crontabs/root"
CHANGED=0

reload_web() { nginx -c /etc/nginx/nginx.conf -s reload >/dev/null 2>&1; }

# put <file>: write stdin there, only when it differs
put() {
    cat >"$1.new" || return 1
    if cmp -s "$1.new" "$1"; then rm -f "$1.new"
    else mv "$1.new" "$1" && CHANGED=1; fi
}

write_core() {
    put "$CORE" <<'LUA'
-- Copies the settings of another AdGuard Home (the source) into this router's AdGuard Home.
-- The same engine as ag-sync.uc in kinhsman/nucbox-travel-router, in Lua because this firmware has no ucode.
--   lua sync.lua copy     make this router's settings match the source, then check they do
--   lua sync.lua check    health check only: is the source reachable, do both match, do lookups work. Changes nothing.
--   lua sync.lua restore  put back the settings this router had before its first copy
--   lua sync.lua show     print the settings and the last result
--
-- Settings (/etc/adguard-sync/config.json): url, mode (replica = keep an exact copy on a schedule, once = copy only
-- when asked), every (minutes between copies, replica only), upstreams (true = copy the source's upstream DNS servers
-- too), insecure (true = accept a self-signed certificate on the source).
-- The source's login is in /etc/adguard-sync/login (owner-only): user on line 1, password on line 2. It is never sent back.
--
-- Copied: block and allow lists, custom rules, DNS settings, DNS rewrites, blocked services, browsing security,
-- parental control, safe search, access lists, clients, query log and statistics settings.
-- Never copied, because they belong to this machine: DHCP, encryption (certificates), ports, the login.
-- The upstream DNS servers stay this router's own unless upstreams is on.
-- The access lists always keep 127.0.0.1 and ::1 allowed: every lookup reaches AdGuard from the router itself.
-- If lookups worked before a copy and stop working after it, the copy is undone.
-- The result goes to /tmp/adguard-sync.json for the panel on the AdGuard Home page.
-- Each run logs to the system log under the tag adguard-sync (logread -e adguard-sync). A crash leaves
-- its error and stack in /tmp/adguard-sync.err.

local DIR = "/etc/adguard-sync"
local CORE = DIR .. "/sync.lua"
local CONFIG = DIR .. "/config.json"
local CRED = DIR .. "/login"
local BEFORE = DIR .. "/before-copy.yaml"
local LOCAL = "http://127.0.0.1:3000"
local YAML = "/etc/AdGuardHome/config.yaml"
local AGH_INIT = "/etc/init.d/adguardhome"
local OUT = "/tmp/adguard-sync.json"
local LOCK = "/tmp/adguard-sync.lock"
local TMP = "/tmp/adguard-sync."
local ERRFILE = "/tmp/adguard-sync.err"
-- GL's build of AdGuard Home checks every API call for GL's own login: an Admin-Token cookie whose file
-- /tmp/gl_token_<token> holds the time it was made (4 bytes). A run makes its own token and removes it at the end.
local GL_TOKEN = "/tmp/gl_token_"
local CRONTAB = "/etc/crontabs/root"
local EVERY = { 5, 15, 30, 60, 180, 360, 720, 1440 }

---------------------------------------------------------------- small helpers

local function readfile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function writefile(path, text)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

local function trim(s) return (tostring(s or ""):match("^%s*(.-)%s*$")) end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function sh(cmd)
    local p = io.popen(cmd .. " 2>&1")
    if not p then return "" end
    local o = p:read("*a") or ""
    p:close()
    return o
end

local function ok(cmd)
    local r = os.execute(cmd)
    return r == 0 or r == true
end

local function lines(s)
    local t = {}
    for l in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
    return t
end

---------------------------------------------------------------- JSON that keeps [] and {} apart

local ARR, OBJ = {}, {}
local NULL = setmetatable({}, { __tostring = function() return "null" end })
local function A(t) return setmetatable(t or {}, ARR) end
local function O(t) return setmetatable(t or {}, OBJ) end
local function isarr(v) return type(v) == "table" and getmetatable(v) == ARR end
local function isobj(v) return type(v) == "table" and getmetatable(v) == OBJ end
local function isnull(v) return v == nil or v == NULL end

local function utf8(cp)
    local f = math.floor
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then return string.char(0xC0 + f(cp / 64), 0x80 + cp % 64) end
    if cp < 0x10000 then return string.char(0xE0 + f(cp / 4096), 0x80 + f(cp / 64) % 64, 0x80 + cp % 64) end
    return string.char(0xF0 + f(cp / 262144), 0x80 + f(cp / 4096) % 64, 0x80 + f(cp / 64) % 64, 0x80 + cp % 64)
end

local ESC_IN = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function jdecode(s)
    local pos = 1
    local function bad() error("bad JSON at " .. pos, 0) end
    local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
    local function str()
        local out, i = {}, pos + 1
        while true do
            local c = s:sub(i, i)
            if c == "" then bad() end
            if c == '"' then pos = i + 1 return table.concat(out) end
            if c == "\\" then
                local e = s:sub(i + 1, i + 1)
                if ESC_IN[e] then
                    out[#out + 1] = ESC_IN[e]; i = i + 2
                elseif e == "u" then
                    local cp = tonumber(s:sub(i + 2, i + 5), 16) or bad()
                    i = i + 6
                    if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i, i + 1) == "\\u" then
                        local lo = tonumber(s:sub(i + 2, i + 5), 16)
                        if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00); i = i + 6
                        end
                    end
                    out[#out + 1] = utf8(cp)
                else bad() end
            else
                local j = s:find('["\\]', i) or bad()
                out[#out + 1] = s:sub(i, j - 1); i = j
            end
        end
    end
    local val
    val = function()
        ws()
        local c = s:sub(pos, pos)
        if c == "{" then
            local t = O()
            pos = pos + 1; ws()
            if s:sub(pos, pos) == "}" then pos = pos + 1 return t end
            while true do
                ws()
                if s:sub(pos, pos) ~= '"' then bad() end
                local k = str(); ws()
                if s:sub(pos, pos) ~= ":" then bad() end
                pos = pos + 1
                t[k] = val(); ws()
                local d = s:sub(pos, pos); pos = pos + 1
                if d == "}" then return t elseif d ~= "," then bad() end
            end
        elseif c == "[" then
            local t = A()
            pos = pos + 1; ws()
            if s:sub(pos, pos) == "]" then pos = pos + 1 return t end
            while true do
                t[#t + 1] = val(); ws()
                local d = s:sub(pos, pos); pos = pos + 1
                if d == "]" then return t elseif d ~= "," then bad() end
            end
        elseif c == '"' then return str()
        elseif s:find("^true", pos) then pos = pos + 4 return true
        elseif s:find("^false", pos) then pos = pos + 5 return false
        elseif s:find("^null", pos) then pos = pos + 4 return NULL
        end
        local n = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
        if not n or n == "" then bad() end
        pos = pos + #n
        return tonumber(n) or bad()
    end
    local v = val(); ws()
    if pos <= #s then bad() end
    return v
end

local function pj(s)
    local good, v = pcall(jdecode, s or "")
    return good and v or nil
end

local ESC_OUT = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\b"] = "\\b", ["\f"] = "\\f" }
local function jstr(s)
    return '"' .. tostring(s):gsub('[%c"\\]', function(c) return ESC_OUT[c] or string.format("\\u%04x", c:byte()) end) .. '"'
end

local jencode
jencode = function(v, sorted)
    if v == nil or v == NULL then return "null" end
    local t = type(v)
    if t == "boolean" then return tostring(v) end
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%.0f", v) end
        return string.format("%.14g", v)
    end
    if t == "string" then return jstr(v) end
    if t ~= "table" then return "null" end
    local out, mt = {}, getmetatable(v)
    if mt == ARR or (mt ~= OBJ and (next(v) == nil or v[1] ~= nil)) then
        for i = 1, #v do out[i] = jencode(v[i], sorted) end
        return "[" .. table.concat(out, ",") .. "]"
    end
    local ks = {}
    for k in pairs(v) do ks[#ks + 1] = k end
    if sorted then table.sort(ks, function(a, b) return tostring(a) < tostring(b) end) end
    for _, k in ipairs(ks) do out[#out + 1] = jstr(k) .. ":" .. jencode(v[k], sorted) end
    return "{" .. table.concat(out, ",") .. "}"
end

-- one comparable form: keys sorted, lists in order
local function canon(v) return jencode(v, true) end

---------------------------------------------------------------- list helpers

local function arr(v) return isarr(v) and v or A() end
local function map(t, f) local o = A() for i, v in ipairs(t) do o[i] = f(v) end return o end
local function filter(t, f) local o = A() for _, v in ipairs(t) do if f(v) then o[#o + 1] = v end end return o end
local function has(t, x) for _, v in ipairs(t) do if v == x then return true end end return false end
local function sorted(t, less)
    table.sort(t, less or function(a, b) return tostring(a) < tostring(b) end)
    return t
end
local function slice(t, a, b) local o = A() for i = a, math.min(b, #t) do o[#o + 1] = t[i] end return o end
local function join(sep, t) local o = {} for i, v in ipairs(t) do o[i] = tostring(v) end return table.concat(o, sep) end
local function by(k) return function(a, b) return tostring(a[k] or "") < tostring(b[k] or "") end end

---------------------------------------------------------------- settings

local function read_cfg()
    local c = pj(readfile(CONFIG))
    return isobj(c) and c or O()
end

local function set_cron(cfg)
    local n = tonumber(cfg.every) or 15
    local spec = n < 60 and ("*/" .. n .. " * * * *") or n == 60 and "7 * * * *"
        or n < 1440 and ("7 */" .. math.floor(n / 60) .. " * * *") or "7 4 * * *"
    local want = (cfg.url and cfg.mode == "replica")
        and (spec .. " lua " .. CORE .. " copy >/dev/null 2>&1 # adguard-sync") or nil
    local keep, now = {}, {}
    for l in (readfile(CRONTAB) or ""):gmatch("[^\n]+") do
        if l:find("# adguard-sync", 1, true) then now[#now + 1] = l
        elseif l:match("%S") then keep[#keep + 1] = l end
    end
    if (want == nil and #now == 0) or (#now == 1 and now[1] == want) then return end
    if want then keep[#keep + 1] = want end
    os.execute("mkdir -p /etc/crontabs")
    writefile(CRONTAB, #keep > 0 and table.concat(keep, "\n") .. "\n" or "")
    os.execute("/etc/init.d/cron enable >/dev/null 2>&1; /etc/init.d/cron restart >/dev/null 2>&1")
end

local function write_private(path, text)
    os.execute("mkdir -p " .. DIR .. "; umask 077; : > " .. q(path))
    writefile(path, text)
    os.execute("chmod 600 " .. q(path))
end

local function busy()
    local pid = trim(readfile(LOCK .. ".pid") or "")
    return pid ~= "" and exists("/proc/" .. pid .. "/stat")
end

---------------------------------------------------------------- the engine

local SRC, COPY_UP, INSECURE, TOKEN = "", false, false, nil

-- a token for this router's AdGuard, good for an hour from now
local function make_token()
    local f = io.open("/dev/urandom", "rb")
    local raw = f and f:read(16) or tostring(os.time()) .. tostring(math.random())
    if f then f:close() end
    local tok = "agsync" .. raw:gsub(".", function(c) return string.format("%02x", c:byte()) end)
    local t = os.time()
    os.execute("umask 077; : > " .. GL_TOKEN .. tok)
    -- AdGuard reads the time in the router's own byte order; the MT3000 is little-endian
    writefile(GL_TOKEN .. tok, string.char(t % 256, math.floor(t / 256) % 256, math.floor(t / 65536) % 256, math.floor(t / 16777216) % 256))
    TOKEN = tok
end
local function drop_token()
    if TOKEN then os.remove(GL_TOKEN .. TOKEN); TOKEN = nil end
end

local LABEL = {
    filters = "Block lists", rules = "Custom rules", dns = "DNS settings", rewrites = "DNS rewrites", blocked = "Blocked services",
    sb = "Browsing security", parental = "Parental control", safesearch = "Safe search", access = "Access lists", clients = "Clients",
    querylog = "Query log settings", stats = "Statistics settings"
}
local ORDER = { "dns", "filters", "rules", "rewrites", "blocked", "sb", "parental", "safesearch", "access", "clients", "querylog", "stats" }
-- the source's upstream servers point at the source's own network, so they are left out unless asked for
local UPSTREAM_KEYS = { "upstream_dns", "upstream_dns_file", "bootstrap_dns", "fallback_dns", "local_ptr_upstreams", "use_private_ptr_resolvers" }
local SELF = { "127.0.0.1", "::1" }

-- one call to an AdGuard API. src = the source (uses its login), else this router's (no login: it is asked on 127.0.0.1)
local function call(src, method, path, body)
    -- reads answer fast or not at all; a change can take longer (adding a block list downloads it)
    local cmd = "curl -sS --connect-timeout 5 -m " .. (method == "GET" and 15 or 90) .. " -o " .. TMP .. "body -w '%{http_code}' -X " .. method
    if src then cmd = cmd .. " -K " .. TMP .. "curl" .. (INSECURE and " -k" or "")
    elseif TOKEN then cmd = cmd .. " -b Admin-Token=" .. TOKEN end
    if body ~= nil then
        writefile(TMP .. "req", jencode(body))
        cmd = cmd .. " -H 'Content-Type: application/json' --data-binary @" .. TMP .. "req"
    end
    local p = io.popen(cmd .. " " .. q((src and SRC or LOCAL) .. path) .. " 2>" .. TMP .. "curlerr")
    local code = 0
    if p then code = tonumber(trim(p:read("*a"))) or 0; p:close() end
    local out = readfile(TMP .. "body") or ""
    os.remove(TMP .. "body")
    return { code = code, ok = code >= 200 and code < 300, text = out, j = pj(out), err = trim(readfile(TMP .. "curlerr") or "") }
end

-- everything that is copied, as each AdGuard reports it. A part an older AdGuard does not have stays nil.
local function read_all(src)
    local function g(p)
        local r = call(src, "GET", p)
        if r.ok and r.j ~= nil and r.j ~= NULL then return r.j end
        return nil
    end
    local st = call(src, "GET", "/control/status")
    if not st.ok then
        local e
        if st.code == 401 or st.code == 403 then e = "The login was refused."
        elseif st.code ~= 0 then e = "It answered with code " .. st.code .. "."
        elseif st.err ~= "" then e = "Could not reach it: " .. st.err:gsub("^curl: %(%d+%) ", "")
        else e = "Could not reach it." end
        return { error = e }
    end
    if not isobj(st.j) or isnull(st.j.version) then return { error = "That address does not look like AdGuard Home." } end
    local blocked, bold = g("/control/blocked_services/get"), false
    if blocked == nil then
        local l = g("/control/blocked_services/list")
        if l ~= nil then blocked = O({ ids = l }); bold = true end
    end
    return {
        status = st.j, blocked_old = bold,
        filters = g("/control/filtering/status"), dns = g("/control/dns_info"), rewrites = g("/control/rewrite/list"), blocked = blocked,
        sb = g("/control/safebrowsing/status"), parental = g("/control/parental/status"), safesearch = g("/control/safesearch/status"),
        access = g("/control/access/list"), clients = g("/control/clients"), querylog = g("/control/querylog/config"), stats = g("/control/stats/config")
    }
end

-- a blocked-services schedule: only the days that have hours count. With no such day the time zone means nothing,
-- so an empty schedule in one time zone matches an empty one in another.
local function sched(v)
    if not isobj(v) then return nil end
    local o, any = O(), false
    for k, d in pairs(v) do
        if k ~= "time_zone" and isobj(d) and (not isnull(d.start) or not isnull(d["end"])) then
            o[k] = O({ start = d.start == nil and NULL or d.start, ["end"] = d["end"] == nil and NULL or d["end"] })
            any = true
        end
    end
    if not any then return nil end
    o.time_zone = isnull(v.time_zone) and "Local" or v.time_zone
    return o
end

-- names other routers look up for their own checks, kept out of the statistics there: not a difference, and added back after a copy
local CHECKS = { "example.com", "api.ipify.org", "ipinfo.io", "ipconfig.io", "ip-api.com" }
local function noisy(cfg)
    if not isobj(cfg) or not isarr(cfg.ignored) then return cfg end
    local o = O()
    for k, v in pairs(cfg) do o[k] = v end
    o.ignored = filter(cfg.ignored, function(d) return not has(CHECKS, d) end)
    return o
end

local function lists(v)
    return sorted(map(arr(v), function(f)
        return O({ url = f.url, name = isnull(f.name) and "" or f.name, enabled = f.enabled ~= false })
    end), by("url"))
end

local function access_safe(a)
    if not isobj(a) then a = O() end
    local allow = arr(a.allowed_clients)
    local deny = filter(arr(a.disallowed_clients), function(x) return not has(SELF, x) and x ~= "localhost" end)
    if #allow > 0 then for _, s in ipairs(SELF) do if not has(allow, s) then allow[#allow + 1] = s end end end
    return O({ allowed_clients = sorted(allow), disallowed_clients = sorted(deny), blocked_hosts = sorted(arr(a.blocked_hosts)) })
end

local function dns_part(d)
    if not isobj(d) then return nil end
    local o = O()
    for k, v in pairs(d) do
        -- protection on or paused is this router's own switch, so a pause here is not undone by the next sync
        if k ~= "default_local_ptr_upstreams" and k ~= "protection_enabled" and k ~= "protection_disabled_until"
            and (COPY_UP or not has(UPSTREAM_KEYS, k)) then o[k] = v end
    end
    return o
end

-- each part in one comparable form. The DNS part keeps only the source's keys, so a newer AdGuard's extra keys do not count.
local function parts(r, keys_from)
    local p = {}
    if r.filters then
        p.filters = O({ enabled = r.filters.enabled, interval = r.filters.interval, block = lists(r.filters.filters), allow = lists(r.filters.whitelist_filters) })
        p.rules = filter(arr(r.filters.user_rules), function(x) return x ~= "" end)
    end
    if r.dns then
        local d = dns_part(r.dns)
        if keys_from then
            local o = O()
            for k in pairs(keys_from) do
                local v = d and d[k]
                if v == nil then o[k] = NULL else o[k] = v end
            end
            d = o
        end
        p.dns = d
    end
    if r.rewrites ~= nil then
        p.rewrites = sorted(map(arr(r.rewrites), function(w)
            if isnull(w.enabled) then return O({ domain = w.domain, answer = w.answer }) end
            return O({ domain = w.domain, answer = w.answer, enabled = w.enabled })
        end), function(a, b)
            return tostring(a.domain) .. " " .. tostring(a.answer) < tostring(b.domain) .. " " .. tostring(b.answer)
        end)
    end
    if r.blocked then p.blocked = O({ ids = sorted(arr(r.blocked.ids)), schedule = sched(r.blocked.schedule) }) end
    if r.sb then p.sb = r.sb.enabled == true end
    if r.parental then p.parental = r.parental.enabled == true end
    if r.safesearch then p.safesearch = r.safesearch end
    if r.access then p.access = access_safe(r.access) end
    if r.clients then p.clients = sorted(arr(r.clients.clients), by("name")) end
    if r.querylog then p.querylog = noisy(r.querylog) end
    if r.stats then p.stats = noisy(r.stats) end
    return p
end

-- in plain words, what differs in one part: names only on the other AdGuard, only here, or settings that differ
local function only(a, b) return filter(a, function(x) return not has(b, x) end) end
local function names(list, n)
    if #list > n then return join(", ", slice(list, 1, n)) .. " and " .. (#list - n) .. " more" end
    return join(", ", list)
end
local function keydiff(s, l)
    local out = {}
    for k in pairs(s or {}) do if canon(s[k]) ~= canon((l or {})[k]) then out[#out + 1] = k end end
    return sorted(out)
end
local function nm(f) return (f.name ~= nil and f.name ~= "" and f.name ~= NULL) and f.name or f.url end

local function detail(k, s, l)
    local bits = {}
    local function side(there, here, what)
        if #there > 0 then bits[#bits + 1] = "only on the other: " .. names(there, 4) end
        if #here > 0 then bits[#bits + 1] = "only here: " .. names(here, 4) end
        if what then bits[#bits + 1] = what end
    end
    if k == "filters" then
        for _, wl in ipairs({ "block", "allow" }) do
            local su = map(s[wl], function(f) return f.url or "" end)
            local lu = map(l[wl], function(f) return f.url or "" end)
            local ch = {}
            for _, f in ipairs(s[wl]) do
                for _, g in ipairs(l[wl]) do
                    if f.url == g.url and (f.enabled ~= g.enabled or f.name ~= g.name) then ch[#ch + 1] = nm(f) end
                end
            end
            local pre = wl == "allow" and "allow lists " or ""
            if #only(su, lu) > 0 then bits[#bits + 1] = pre .. "only on the other: " .. names(map(filter(s[wl], function(f) return not has(lu, f.url) end), nm), 3) end
            if #only(lu, su) > 0 then bits[#bits + 1] = pre .. "only here: " .. names(map(filter(l[wl], function(f) return not has(su, f.url) end), nm), 3) end
            if #ch > 0 then bits[#bits + 1] = pre .. "on or off or renamed: " .. names(ch, 3) end
        end
        if s.enabled ~= l.enabled then bits[#bits + 1] = "filtering is " .. (s.enabled and "on" or "off") .. " there, " .. (l.enabled and "on" or "off") .. " here" end
        if s.interval ~= l.interval then bits[#bits + 1] = "update interval " .. tostring(s.interval) .. " h there, " .. tostring(l.interval) .. " h here" end
    elseif k == "rules" then side(only(s, l), only(l, s))
    elseif k == "rewrites" then
        local function f(w) return tostring(w.domain) .. " → " .. tostring(w.answer) end
        local sm, lm = map(s, f), map(l, f)
        side(only(sm, lm), only(lm, sm))
    elseif k == "blocked" then
        side(only(s.ids, l.ids), only(l.ids, s.ids), canon(s.schedule) ~= canon(l.schedule) and "the pause schedule differs" or nil)
    elseif k == "clients" then
        local function n(x) return tostring(x.name) end
        local sn, ln, ch = map(s, n), map(l, n), {}
        for _, x in ipairs(s) do
            for _, y in ipairs(l) do
                if x.name == y.name and canon(x) ~= canon(y) then ch[#ch + 1] = n(x) .. " (" .. join(", ", keydiff(x, y)) .. ")" end
            end
        end
        side(only(sn, ln), only(ln, sn), #ch > 0 and ("settings differ: " .. names(ch, 3)) or nil)
    elseif k == "sb" or k == "parental" then
        bits[#bits + 1] = (s and "on" or "off") .. " there, " .. (l and "on" or "off") .. " here"
    elseif k == "access" then
        for _, x in ipairs({ "allowed_clients", "disallowed_clients", "blocked_hosts" }) do
            if canon(s[x]) ~= canon(l[x]) then
                local here = join(", ", l[x])
                bits[#bits + 1] = x:gsub("_", " ") .. ": " .. join(", ", s[x]) .. " there, " .. (here ~= "" and here or "none") .. " here"
            end
        end
    else bits[#bits + 1] = "these settings differ: " .. names(keydiff(s, l), 6) end
    return O({ part = LABEL[k], what = #bits > 0 and table.concat(bits, "; ") or "differs" })
end

local function differ(ps, pl)
    local out = A()
    for _, k in ipairs(ORDER) do
        if ps[k] ~= nil and pl[k] ~= nil and canon(ps[k]) ~= canon(pl[k]) then out[#out + 1] = k end
    end
    return out
end

local errors = A()
local function must(r, what)
    if not r.ok then
        local d
        if r.code ~= 0 then
            local m = isobj(r.j) and not isnull(r.j.message) and tostring(r.j.message) or ""
            if m ~= "" then d = " (code " .. r.code .. ": " .. m .. ")"
            elseif r.text ~= "" and #r.text < 120 then d = " (code " .. r.code .. ": " .. trim(r.text) .. ")"
            else d = " (code " .. r.code .. ")" end
        else d = " (no answer)" end
        errors[#errors + 1] = what .. d
    end
    return r.ok
end

-- make one part of this router's AdGuard match the source
local function apply(k, s, l, rs)
    if k == "dns" then must(call(false, "POST", "/control/dns_config", dns_part(rs.dns)), "DNS settings") return end
    if k == "filters" then
        must(call(false, "POST", "/control/filtering/config", O({ enabled = s.enabled, interval = s.interval })), "Block list settings")
        for _, wl in ipairs({ false, true }) do
            local want, have = wl and s.allow or s.block, wl and l.allow or l.block
            local hv, wn = {}, {}
            for _, f in ipairs(have) do hv[f.url] = f end
            for _, f in ipairs(want) do wn[f.url] = f end
            for _, f in ipairs(have) do
                if not wn[f.url] then must(call(false, "POST", "/control/filtering/remove_url", O({ url = f.url, whitelist = wl })), "Remove list " .. tostring(f.name)) end
            end
            for _, f in ipairs(want) do
                local h = hv[f.url]
                if not h then
                    if must(call(false, "POST", "/control/filtering/add_url", O({ name = f.name, url = f.url, whitelist = wl })), "Add list " .. tostring(f.name)) and not f.enabled then
                        must(call(false, "POST", "/control/filtering/set_url", O({ url = f.url, whitelist = wl, data = O({ name = f.name, url = f.url, enabled = false }) })), "List " .. tostring(f.name))
                    end
                elseif h.name ~= f.name or h.enabled ~= f.enabled then
                    must(call(false, "POST", "/control/filtering/set_url", O({ url = f.url, whitelist = wl, data = O({ name = f.name, url = f.url, enabled = f.enabled }) })), "List " .. tostring(f.name))
                end
            end
        end
        return
    end
    if k == "rules" then must(call(false, "POST", "/control/filtering/set_rules", O({ rules = s })), "Custom rules") return end
    if k == "rewrites" then
        local hv, wn = {}, {}
        for _, w in ipairs(l) do hv[canon(w)] = true end
        for _, w in ipairs(s) do wn[canon(w)] = true end
        for _, w in ipairs(l) do
            if not wn[canon(w)] then must(call(false, "POST", "/control/rewrite/delete", O({ domain = w.domain, answer = w.answer })), "Remove rewrite " .. tostring(w.domain)) end
        end
        for _, w in ipairs(s) do
            if not hv[canon(w)] then must(call(false, "POST", "/control/rewrite/add", w), "Add rewrite " .. tostring(w.domain)) end
        end
        return
    end
    if k == "blocked" then
        if rs.blocked_old then must(call(false, "POST", "/control/blocked_services/set", s.ids), "Blocked services")
        else must(call(false, "PUT", "/control/blocked_services/update", s.schedule == nil and O({ ids = s.ids }) or s), "Blocked services") end
        return
    end
    if k == "sb" then must(call(false, "POST", "/control/safebrowsing/" .. (s and "enable" or "disable")), "Browsing security") return end
    if k == "parental" then must(call(false, "POST", "/control/parental/" .. (s and "enable" or "disable")), "Parental control") return end
    if k == "safesearch" then must(call(false, "PUT", "/control/safesearch/settings", s), "Safe search") return end
    if k == "access" then must(call(false, "POST", "/control/access/set", s), "Access lists") return end
    if k == "clients" then
        local hv, wn = {}, {}
        for _, x in ipairs(l) do hv[x.name] = x end
        for _, x in ipairs(s) do wn[x.name] = x end
        for _, x in ipairs(l) do
            if not wn[x.name] then must(call(false, "POST", "/control/clients/delete", O({ name = x.name })), "Remove client " .. tostring(x.name)) end
        end
        for _, x in ipairs(s) do
            if not hv[x.name] then must(call(false, "POST", "/control/clients/add", x), "Add client " .. tostring(x.name))
            elseif canon(hv[x.name]) ~= canon(x) then must(call(false, "POST", "/control/clients/update", O({ name = x.name, data = x })), "Client " .. tostring(x.name)) end
        end
        return
    end
    if k == "querylog" then must(call(false, "PUT", "/control/querylog/config/update", s), "Query log settings") return end
    if k == "stats" then must(call(false, "PUT", "/control/stats/config/update", s), "Statistics settings") return end
end

-- after a copy: the names in CHECKS go back on the ignored lists, as ag-quiet.uc does on the travel router
local function quiet()
    for _, path in ipairs({ "/control/stats/config", "/control/querylog/config" }) do
        local r = call(false, "GET", path)
        local cfg = r.ok and r.j or nil
        if isobj(cfg) and (isarr(cfg.ignored) or isnull(cfg.ignored)) then
            local ign = arr(cfg.ignored)
            local add = filter(CHECKS, function(d) return not has(ign, d) end)
            if #add > 0 then
                local all = A()
                for _, d in ipairs(ign) do all[#all + 1] = d end
                for _, d in ipairs(add) do all[#all + 1] = d end
                cfg.ignored = all
                call(false, "PUT", path .. "/update", cfg)
            end
        end
    end
end

local function lookups_work()
    for _ = 1, 6 do
        if ok("nslookup example.com 127.0.0.1 >/dev/null 2>&1") then return true end
        os.execute("sleep 1")
    end
    return false
end
-- this router is slower to bring AdGuard back than the travel router, so it waits up to 45 seconds
local function ag_wait()
    for _ = 1, 45 do
        if call(false, "GET", "/control/status").ok then return true end
        os.execute("sleep 1")
    end
    return false
end
local function restore_yaml(file)
    os.execute(AGH_INIT .. " stop >/dev/null 2>&1")
    sh("cp " .. q(file) .. " " .. YAML)
    os.execute(AGH_INIT .. " start >/dev/null 2>&1")
    return ag_wait()
end
local function vmm(v)
    local a, b = tostring(v or ""):match("^v?(%d+)%.(%d+)")
    return a and (a .. "." .. b) or ""
end

local what, res

local function finish(msg, code)
    os.remove(TMP .. "curl"); os.remove(TMP .. "req"); os.remove(TMP .. "curlerr")
    drop_token()
    if msg then res.message = msg end
    if #errors > 0 then res.errors = slice(errors, 1, 12) end
    if res.ok then res.last_ok = res.at end
    writefile(OUT .. ".new", jencode(res))
    os.rename(OUT .. ".new", OUT)
    -- one line per run in the system log (logread -e adguard-sync), plus one per failed step and per difference
    local function lg(t) sh("logger -t adguard-sync " .. q(t:sub(1, 400))) end
    local here = res["local"] or {}
    lg(what .. ": " .. (msg or (res.ok and "done" or "failed"))
        .. ((res.source and not isnull(res.source.version)) and (" (other " .. tostring(res.source.version) .. ", here " .. tostring(here.version or "?") .. ")") or ""))
    for _, e in ipairs(res.errors or {}) do lg("failed: " .. e) end
    for _, d in ipairs(res.details or {}) do lg("differs: " .. tostring(d.part) .. ": " .. tostring(d.what)) end
    os.remove(LOCK .. ".pid"); os.remove(LOCK)
    io.write((msg or (res.ok and "done" or "failed")) .. "\n")
    io.stdout:flush()
    os.exit(code or (res.ok and 0 or 1))
end

-- one run at a time. A run that died (power cut, crash) leaves its lock behind: its process is gone, so the next run takes over.
local function lock(mypid)
    if ok("mkdir " .. LOCK .. " 2>/dev/null") then writefile(LOCK .. ".pid", mypid) return true end
    local pid = trim(readfile(LOCK .. ".pid") or "")
    if pid ~= "" and exists("/proc/" .. pid .. "/stat") then return false end
    os.remove(LOCK .. ".pid"); os.remove(LOCK)
    if not ok("mkdir " .. LOCK .. " 2>/dev/null") then return false end
    writefile(LOCK .. ".pid", mypid)
    return true
end

local function main()
    sh("logger -t adguard-sync " .. q(what .. ": started"))

    if what == "restore" then
        if not exists(BEFORE) then finish("There is no saved copy of the old settings.", 1) end
        if not restore_yaml(BEFORE) then finish("AdGuard Home did not start again with the old settings.", 1) end
        res.ok = true; res.restored = true
        finish("Your old AdGuard settings are back.", 0)
    end

    if SRC == "" then finish("Set the other AdGuard first.", 1) end
    local cred = lines(readfile(CRED) or "")
    local function esc(s) return (tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"')) end
    os.execute("umask 077; : > " .. TMP .. "curl")
    writefile(TMP .. "curl", (cred[1] or "") ~= "" and ('user = "' .. esc(cred[1]) .. ":" .. esc(cred[2]) .. '"\n') or "")

    -- is this router's AdGuard there?
    local lr = read_all(false)
    res["local"] = O({ running = not lr.error, version = lr.status and lr.status.version })
    if lr.error then
        res["local"].error = lr.error
        finish(lr.error:find("^Could not reach it") and "This router's AdGuard Home is not answering. Turn it on first."
            or "This router's AdGuard Home: " .. lr.error, 1)
    end

    -- is the source there?
    local sr = read_all(true)
    res.source = O({ ok = not sr.error, version = sr.status and sr.status.version, error = sr.error, protection = sr.status and sr.status.protection_enabled })
    if sr.error then finish("The other AdGuard: " .. sr.error, 1) end
    if vmm(sr.status.version) ~= vmm(lr.status.version) then
        res.version_note = "The other AdGuard runs " .. tostring(sr.status.version) .. " and this one " .. tostring(lr.status.version) .. ". Some settings may not carry over."
    end

    local ps = parts(sr)
    local pl = parts(lr, ps.dns)
    local diff = differ(ps, pl)
    res.missing = filter(ORDER, function(k) return ps[k] == nil or pl[k] == nil end)   -- parts one side does not have
    local function labels(list) return map(list, function(k) return LABEL[k] end) end

    if what == "check" then
        res.same = #diff == 0; res.differ = labels(diff)
        res.details = map(diff, function(k) return detail(k, ps[k], pl[k]) end)
        res.lookups = lookups_work()
        res.ok = true
        finish(res.same and "Both match." or "They differ. The health card shows what.", 0)
    end

    -- copy
    if #diff == 0 then
        res.same = true; res.differ = A(); res.details = A(); res.copied = A(); res.ok = true; res.last_copy = res.at
        res.lookups = lookups_work()
        finish("Already the same. Nothing to sync.", 0)
    end
    local before_ok = lookups_work()
    if not exists(BEFORE) then sh("mkdir -p " .. DIR .. "; umask 077; cp " .. YAML .. " " .. BEFORE) end
    sh("cp " .. YAML .. " " .. TMP .. "prev.yaml")
    for _, k in ipairs(diff) do apply(k, ps[k], pl[k], sr) end
    if has(diff, "querylog") or has(diff, "stats") then quiet() end
    -- read back and compare again
    local lr2 = read_all(false)
    local pl2 = lr2.error and {} or parts(lr2, ps.dns)
    local diff2 = lr2.error and diff or differ(ps, pl2)
    res.copied = labels(filter(diff, function(k) return not has(diff2, k) end))
    res.differ = labels(diff2)
    res.details = lr2.error and A() or map(diff2, function(k) return detail(k, ps[k], pl2[k]) end)
    res.same = #diff2 == 0
    res.lookups = lookups_work()
    if before_ok and not res.lookups then
        local back = restore_yaml(TMP .. "prev.yaml")
        os.remove(TMP .. "prev.yaml")
        res.undone = true; res.lookups = back and lookups_work() or false
        finish("Lookups stopped working after the sync, so it was undone.", 1)
    end
    os.remove(TMP .. "prev.yaml")
    res.last_copy = res.at
    res.ok = res.same
    finish(res.same and ("Synced: " .. join(", ", res.copied) .. ".") or ("Synced, but these still differ: " .. join(", ", res.differ) .. "."), res.same and 0 or 1)
end

local function run(w)
    what = w
    local cfg = read_cfg()
    SRC = (tostring(isnull(cfg.url) and "" or cfg.url):gsub("/+$", ""))
    COPY_UP, INSECURE = cfg.upstreams == true, cfg.insecure == true
    local old = pj(readfile(OUT)) or O()
    if not isobj(old) then old = O() end
    res = O({ at = os.time(), what = what, ok = false, last_copy = old.last_copy, last_ok = old.last_ok })
    if not lock(trim(sh("echo $PPID"))) then print("A sync is already running.") os.exit(1) end
    make_token()
    -- anything unexpected still ends the run cleanly: the lock goes and the panel shows what happened
    local good, e = xpcall(main, debug.traceback)
    if not good then
        writefile(ERRFILE, tostring(e) .. "\n")
        res.ok = false
        finish("The sync stopped on an error: " .. (tostring(e):match("^[^\n]*") or "unknown"), 1)
    end
end

---------------------------------------------------------------- moving from the earlier version of this add-on

local function migrate()
    os.execute("mkdir -p " .. DIR .. "; chmod 700 " .. DIR)
    local cfg = read_cfg()
    if cfg.url and cfg.mode == nil then
        local new = O({ url = cfg.url, mode = cfg.auto == true and "replica" or "once", every = 60,
            upstreams = cfg.copy_dns ~= false, insecure = false })
        write_private(CONFIG, jencode(new))
        cfg = new
    end
    local auth = readfile(DIR .. "/auth")
    if auth then
        local login = auth:match('user = "(.*)"')
        if login and not exists(CRED) then
            login = login:gsub("\\(.)", "%1")
            local user, pass = login:match("^([^:]*):(.*)$")
            if user then write_private(CRED, user .. "\n" .. pass .. "\n") end
        end
        os.remove(DIR .. "/auth")
    end
    if exists(DIR .. "/original.yaml") then
        if not exists(BEFORE) then os.rename(DIR .. "/original.yaml", BEFORE) else os.remove(DIR .. "/original.yaml") end
    end
    for _, f in ipairs({ "applied.json", "touched.json", "before-sync.yaml", "new.yaml" }) do os.remove(DIR .. "/" .. f) end
    os.remove("/tmp/adguard-sync.running")
    os.remove("/tmp/adguard-sync.log")
    set_cron(cfg)
end

local function show()
    local cfg, r = read_cfg(), pj(readfile(OUT))
    print("From: " .. tostring(cfg.url or "not set") .. "   How: " .. (cfg.mode == "replica" and ("exact copy, synced every " .. tostring(cfg.every or 15) .. " min") or cfg.mode == "once" and "sync when asked" or "not set"))
    if not isobj(r) then print("Last result: none yet") return end
    print("Last result: " .. tostring(r.message or "none") .. (r.at and (" (" .. os.date("%Y-%m-%d %H:%M", r.at) .. ")") or ""))
    if isnull(r.last_copy) then print("Last sync: not yet") else print("Last sync: " .. os.date("%Y-%m-%d %H:%M", r.last_copy)) end
    for _, d in ipairs(arr(r.details)) do print("  " .. tostring(d.part) .. ": " .. tostring(d.what)) end
    for _, e in ipairs(arr(r.errors)) do print("  failed: " .. tostring(e)) end
    if r.lookups ~= nil and r.lookups ~= NULL then print("Lookups through this router: " .. (r.lookups and "working" or "failing")) end
end

---------------------------------------------------------------- the panel on the AdGuard Home page

local M = {}

function M.get_status()
    local cfg = read_cfg()
    local cred = lines(readfile(CRED) or "")
    return {
        url = cfg.url or "", user = cred[1] or "", has_pass = (cred[2] or "") ~= "",
        mode = cfg.mode or "replica", every = tonumber(cfg.every) or 15,
        upstreams = cfg.upstreams == true, insecure = cfg.insecure == true,
        busy = busy(), backup = exists(BEFORE),
        status = readfile(OUT) or ""
    }
end

function M.save(a)
    a = type(a) == "table" and a or {}
    if a.forget == true then
        os.remove(CONFIG); os.remove(CRED)
        set_cron({})
        return { ok = true }
    end
    local url = trim(type(a.url) == "string" and a.url or ""):gsub("/+$", "")
    local rest = url:match("^https?://(.*)$")
    if not rest or not (rest:match("^[%w%.:%-]+$") or rest:match("^[%w%.:%-]+/[%w%._~/%-]*$")) then
        return { error = "Type the address like http://192.168.1.2:3000" }
    end
    if a.mode ~= "replica" and a.mode ~= "once" then return { error = "Pick how to sync." } end
    local every = tonumber(a.every)
    if not has(EVERY, every) then return { error = "Pick how often." } end
    local user = trim(type(a.user) == "string" and a.user or "")
    if user:find("[:\r\n]") or #user > 64 then return { error = "The user name cannot have a colon." } end
    local pass = type(a.pass) == "string" and a.pass or ""
    if pass:find("[\r\n]") then return { error = "The password cannot have a line break." } end
    if pass == "" then pass = user == "" and "" or (lines(readfile(CRED) or "")[2] or "") end
    write_private(CRED, user .. "\n" .. pass .. "\n")
    local cfg = O({ url = url, mode = a.mode, every = every, upstreams = a.upstreams == true, insecure = a.insecure == true })
    write_private(CONFIG, jencode(cfg))
    set_cron(cfg)
    return { ok = true }
end

function M.run(a)
    local w = type(a) == "table" and a.what or nil
    if w ~= "copy" and w ~= "check" and w ~= "restore" then return { error = "Unknown action." } end
    if busy() then return { error = "A sync is already running." } end
    if w == "restore" then
        -- after a restore, switch to "copy once" so the next scheduled copy does not undo it
        local cfg = read_cfg()
        if cfg.url then cfg.mode = "once"; write_private(CONFIG, jencode(cfg)); set_cron(cfg) end
    end
    os.execute("(export PATH=/usr/sbin:/usr/bin:/sbin:/bin; lua " .. CORE .. " " .. w .. ") </dev/null >/dev/null 2>&1 &")
    return { ok = true }
end

if not ngx and arg and arg[1] then
    local w = arg[1]
    if w == "copy" or w == "check" or w == "restore" then run(w)
    elseif w == "migrate" then migrate()
    elseif w == "cron" then set_cron(read_cfg())
    elseif w == "show" then show()
    else print("Usage: lua " .. CORE .. " copy|check|restore|show") os.exit(2) end
end

return M
LUA
}

write_panel() {
    put "$PANEL" <<'JS'
(function () {
  var CSS = [
    ".ags{color:var(--text-weak);max-width:680px}",
    ".ags h3{font-size:16px;font-weight:500;margin:0 0 10px;color:var(--text-regular)}",
    ".ags h4{font-size:14px;font-weight:500;margin:22px 0 6px;color:var(--text-regular)}",
    ".ags-note{padding:12px 15px;border-radius:4px;margin:8px 0;line-height:1.5;background:rgba(82,114,247,.09)}",
    ".ags-warn{background:rgba(245,166,35,.13);color:#b87408}",
    ".ags ul{list-style:none;margin:0;padding:0}",
    ".ags li{display:flex;justify-content:space-between;align-items:center;gap:16px;min-height:50px;padding:7px 15px;border-bottom:1px solid var(--divider)}",
    ".ags li>div:first-child{flex:1;min-width:0}",
    ".ags-name{color:var(--text-regular)}",
    ".ags-desc{font-size:12px;line-height:1.45;margin-top:2px;word-break:break-word}",
    ".ags li .el-input{width:280px;max-width:55%}",
    ".ags-sel{height:32px;min-width:200px;max-width:55%;padding:0 8px;border:1px solid var(--divider);border-radius:4px;background:transparent;color:var(--text-regular)}",
    ".ags-sel option{color:#333}",
    ".ags-val{color:var(--text-regular);text-align:right;word-break:break-all}",
    ".ags-badge{display:inline-block;padding:2px 9px;border-radius:10px;font-size:12px;white-space:nowrap;background:rgba(128,128,128,.13)}",
    ".ags-badge.ok{background:rgba(0,200,180,.12);color:#00a896}",
    ".ags-badge.bad{background:rgba(245,80,80,.12);color:#e04848}",
    ".ags-btns{display:flex;justify-content:center;align-items:center;flex-wrap:wrap;gap:16px;padding-top:20px}",
    ".ags-link{color:#5272f7;cursor:pointer;font-size:13px}",
    ".ags-link.bad{color:#e04848}",
    "@keyframes ags-spin{to{transform:rotate(360deg)}}",
    ".ags-spin{display:inline-block;width:12px;height:12px;margin-right:8px;border:2px solid #5272f7;border-right-color:transparent;border-radius:50%;animation:ags-spin .8s linear infinite;vertical-align:-1px}",
    "@media(max-width:600px){.ags li .el-input{width:180px}.ags-sel{min-width:140px}}"
  ].join("");
  var EVERY = [[5, "Every 5 minutes"], [15, "Every 15 minutes"], [30, "Every 30 minutes"], [60, "Every hour"], [180, "Every 3 hours"], [360, "Every 6 hours"], [720, "Every 12 hours"], [1440, "Once a day"]];
  var MODE = [["replica", "Keep an exact copy"], ["once", "Sync once, then edit freely"]];

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "adguard_sync", method, args || {}]);
  }
  function label(list, v) {
    for (var i = 0; i < list.length; i++) if (list[i][0] === v) return list[i][1];
    return String(v);
  }
  function ago(t) {
    var s = Math.max(0, Date.now() / 1000 - t);
    return s < 90 ? "just now" : s < 5400 ? Math.round(s / 60) + " minutes ago" : s < 129600 ? Math.round(s / 3600) + " hours ago" : Math.round(s / 86400) + " days ago";
  }
  // a time as people read it: Today 4:16 PM, or Dec 21, 4:16 PM
  function stamp(t) {
    var d = new Date(t * 1000), n = new Date();
    var tm = d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
    return d.toDateString() === n.toDateString() ? "Today " + tm : d.toLocaleDateString([], { month: "short", day: "numeric" }) + ", " + tm;
  }

  return {
    name: "AgSync",
    data: function () {
      return { s: null, R: null, editing: false, working: false,
        d: { url: "", user: "", pass: "", mode: "replica", every: 15, upstreams: false, insecure: false } };
    },
    created: function () { this.load(true); },
    beforeDestroy: function () { clearTimeout(this.timer); },
    methods: {
      take: function (s) {
        var R = null;
        try { R = s.status ? JSON.parse(s.status) : null; } catch (e) { R = null; }
        this.s = s;
        this.R = R;
      },
      load: function (first) {
        var vm = this;
        return rpc("get_status").then(function (s) {
          vm.take(s);
          // a scheduled sync is running right now: show it and follow it quietly
          if (first && s.busy) { vm.working = true; vm.follow(vm.R ? vm.R.at : 0, true); }
          return s;
        });
      },
      // wait for the run to end: it is done when nothing runs and the result is newer than before
      follow: function (before, quiet) {
        var vm = this, n = 0;
        function tick() {
          vm.timer = setTimeout(function () {
            rpc("get_status").then(function (s) {
              vm.take(s);
              var at = vm.R && vm.R.at ? vm.R.at : 0;
              if (!s.busy && at !== before) {
                vm.working = false;
                if (!quiet && vm.R) { if (vm.R.ok) vm.$message.success(vm.R.message); else vm.$message.error(vm.R.message); }
                return;
              }
              if (++n > 300) { vm.working = false; if (!quiet) vm.$message.error("Still working. Check again in a few minutes."); return; }
              tick();
            }).catch(tick);
          }, 2000);
        }
        tick();
      },
      run: function (what) {
        var vm = this, before = vm.R && vm.R.at ? vm.R.at : 0;
        return rpc("run", { what: what }).then(function (r) {
          if (r.error) return vm.$message.error(r.error);
          vm.working = true;
          vm.s.busy = true;
          vm.follow(before, false);
        });
      },
      ask: function (title, text, ok, then) {
        var vm = this;
        vm.$alert({
          content: function () { return vm.$createElement("p", text); },
          title: title, confirmText: ok, contentType: "vnode", onConfirm: then
        });
      },
      syncNow: function () {
        var vm = this;
        if (vm.s.backup) return vm.run("copy");
        vm.ask("Sync the other AdGuard's settings here?", "This router's AdGuard settings are replaced. A copy of them is kept, so you can restore them.", "Sync", function () { vm.run("copy"); });
      },
      restore: function () {
        var vm = this;
        vm.ask("Restore your old AdGuard settings?", "Puts back what this router had before its first sync, and switches to Sync once so it is not synced over again.", "Restore", function () { vm.run("restore"); });
      },
      edit: function () {
        var s = this.s;
        this.d = { url: s.url, user: s.user, pass: "", mode: s.url ? s.mode : "replica", every: s.url ? s.every : 15, upstreams: s.upstreams, insecure: s.insecure };
        this.editing = true;
      },
      save: function () {
        var vm = this, d = vm.d;
        rpc("save", { url: d.url || "", user: d.user || "", pass: d.pass || "", mode: d.mode, every: +d.every || 15, upstreams: !!d.upstreams, insecure: !!d.insecure }).then(function (r) {
          if (r.error) return vm.$message.error(r.error);
          vm.editing = false;
          vm.load().then(function () { vm.run("check"); });
        });
      },
      stop: function () {
        var vm = this;
        vm.ask("Stop syncing?", "Forgets the other AdGuard. This router keeps its current settings.", "Stop", function () {
          rpc("save", { forget: true }).then(function () { vm.editing = false; vm.load(); vm.$message.success("Stopped syncing."); });
        });
      }
    },
    render: function (h) {
      var vm = this, s = this.s, R = this.R, d = this.d;
      if (!s) return h("div");
      function row(name, desc, ctl) {
        return h("li", [h("div", [h("div", { staticClass: "ags-name" }, [name]), desc ? h("div", { staticClass: "ags-desc" }, Array.isArray(desc) ? desc : [desc]) : null]), ctl || null]);
      }
      function badge(text, tone) { return h("span", { staticClass: "ags-badge" + (tone ? " " + tone : "") }, [text]); }
      function input(key, attrs) {
        return h("el-input", { attrs: attrs, model: { value: d[key], callback: function (v) { d[key] = v; } } });
      }
      function toggle(key) {
        return h("gl-switch", { attrs: { size: "small" }, model: { value: d[key], callback: function (v) { d[key] = v; } } });
      }
      function select(key, list, num) {
        return h("select", { staticClass: "ags-sel", on: { change: function (e) { d[key] = num ? +e.target.value : e.target.value; } } },
          list.map(function (o) { return h("option", { domProps: { value: o[0], selected: o[0] === d[key] } }, [o[1]]); }));
      }
      function button(text, type, click, off) {
        return h("gl-button", { staticClass: "btn-item", attrs: { type: type || "default", disabled: !!off }, on: { click: click } }, [text]);
      }
      var body = [h("style", [CSS]), h("h3", ["Sync from another AdGuard"])];

      if (!s.url && !vm.editing) {
        body.push(h("div", { staticClass: "ags-note" }, ["Make this AdGuard a copy of another one. Keep it an exact copy on a schedule, or sync once and change it here afterwards."]));
        body.push(h("div", { staticClass: "ags-btns" }, [button("Set up", "primary", vm.edit)]));
      } else if (vm.editing) {
        body.push(h("ul", [
          row("Address of the other AdGuard", "Its page, like http://192.168.1.2:3000", input("url", { placeholder: "http://192.168.1.2:3000" })),
          row("Its user name", "Leave empty if it has no login", input("user", { placeholder: "admin", autocomplete: "off" })),
          row("Its password", s.has_pass ? "Saved. Type a new one to change it." : "Kept on this router only",
            input("pass", { type: "password", autocomplete: "new-password", placeholder: s.has_pass ? "(kept)" : "" })),
          row("How to sync", d.mode === "replica" ? "Changes made on this router's AdGuard page are replaced at the next sync." : "Syncs when you press Sync now. Change anything here afterwards.", select("mode", MODE)),
          d.mode === "replica" ? row("How often", "Each sync also checks that both match.", select("every", EVERY, true)) : null,
          row("Sync its upstream DNS servers too", "Off keeps this router's own DNS servers.", toggle("upstreams")),
          row("Accept a self-signed certificate", "Only for an https address whose certificate is its own", toggle("insecure"))
        ]));
        body.push(h("div", { staticClass: "ags-note" }, ["Syncs block lists, custom rules, DNS settings, rewrites, blocked services, browsing security, parental control, safe search, access lists, clients, and query log and statistics settings. DHCP, certificates, ports, the login and the protection switch stay this router's own."]));
        body.push(h("div", { staticClass: "ags-btns" }, [
          button("Save", "primary", vm.save, !d.url),
          button("Cancel", "default", function () { vm.editing = false; }),
          s.url ? h("span", { staticClass: "ags-link bad", on: { click: vm.stop } }, ["Stop syncing"]) : null
        ]));
      } else {
        var late = s.mode === "replica" && R && R.last_ok && Date.now() / 1000 - R.last_ok > s.every * 60 * 3;
        body.push(h("ul", [
          row("Other AdGuard", null, h("span", { staticClass: "ags-val" }, [s.url])),
          row("How to sync", null, h("span", { staticClass: "ags-val" }, [label(MODE, s.mode)])),
          s.mode === "replica" ? row("How often", null, h("span", { staticClass: "ags-val" }, [label(EVERY, s.every)])) : null,
          row("Sync its upstream DNS servers too", null, h("span", { staticClass: "ags-val" }, [s.upstreams ? "On" : "Off"])),
          s.insecure ? row("Accept a self-signed certificate", null, h("span", { staticClass: "ags-val" }, ["On"])) : null
        ]));
        var health = [];
        if (vm.working || s.busy) health.push(h("div", { staticClass: "ags-note" }, [h("span", { staticClass: "ags-spin" }), "Working..."]));
        if (R && R.at) {
          var src = R.source || {}, here = R.local || {};
          if (R.local && !here.running) health.push(row("This router's AdGuard", R.message || "", badge("Not answering", "bad")));
          if (R.source) health.push(row("Other AdGuard", src.ok ? "Version " + src.version : (src.error || R.message || ""), badge(src.ok ? "Reachable" : "Not reachable", src.ok ? "ok" : "bad")));
          if (src.ok && R.same != null) {
            var dets = R.details && R.details.length ? R.details.map(function (x) { return h("div", [x.part + ": " + x.what]); }) : (R.differ || []).join(", ");
            health.push(row("Match", R.same ? "Everything that is synced is the same" : dets, badge(R.same ? "Same" : "Different", R.same ? "ok" : s.mode === "replica" ? "bad" : "")));
          }
          var failedSync = R.what === "copy" && !R.ok;
          health.push(row("Last sync", R.last_copy ? stamp(R.last_copy) + (failedSync ? " · " + R.message : "") : (failedSync ? R.message : ""),
            h("span", [badge(R.last_copy ? ago(R.last_copy) : "Not yet", late ? "bad" : ""), late ? " " : null, late ? badge("Overdue", "bad") : null])));
          health.push(row("Last check", stamp(R.at), badge(ago(R.at))));
          if (R.lookups != null) health.push(row("Lookups through this router", R.undone ? "The last sync broke them, so it was undone." : "", badge(R.lookups ? "Working" : "Failing", R.lookups ? "ok" : "bad")));
          if (R.restored) health.push(h("div", { staticClass: "ags-note" }, [R.message]));
          if (R.version_note) health.push(h("div", { staticClass: "ags-note ags-warn" }, [R.version_note]));
          if (R.errors && R.errors.length) health.push(h("div", { staticClass: "ags-note ags-warn" }, ["Could not sync: " + R.errors.join("; ")]));
        }
        body.push(h("h4", ["Sync health"]));
        if (health.length) body.push(h("ul", health));
        var off = vm.working || s.busy;
        body.push(h("div", { staticClass: "ags-btns" }, [
          button("Sync now", "primary", vm.syncNow, off),
          button("Check now", "default", function () { vm.run("check"); }, off),
          s.backup ? button("Restore my old settings", "default", vm.restore, off) : null,
          h("span", { staticClass: "ags-link", on: { click: vm.edit } }, ["Edit"])
        ]));
      }
      return h("gl-card", { staticStyle: { "margin-top": "20px" } }, [h("div", { staticClass: "ags" }, body)]);
    }
  };
})()
JS
}

# patch_page <firmware js> <output>: register the panel on GL's page and show it
patch_page() {
    lua - "$1" "$2" "$PANEL" <<'LUA'
local function read(p) return assert(io.open(p, "rb")):read("*a") end
local s, panel = read(arg[1]), read(arg[3]):gsub("%s+$", "")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end
swap([==[components:{RankingTable:g.exports},]==],
     "components:{RankingTable:g.exports,AgSync:" .. panel .. "},")
swap([==[t._s(t.$t("core.apply")))])],1)])]),t.oldConfig.enabled?[]==],
     [==[t._s(t.$t("core.apply")))])],1)])]),t.oldConfig.enabled?e("AgSync"):t._e(),t.oldConfig.enabled?[]==])
assert(io.open(arg[2], "wb")):write(s)
LUA
}

add_panel() {
    [ -f "$PAGE" ] || { echo "No AdGuard Home page on this router."; return 1; }
    tmp="$(mktemp -d)" || return 1
    gzip -dc "$PAGE" >"$tmp/now.js"
    # Already changed once? Start again from the untouched firmware copy.
    if grep -q 'adguard_sync' "$tmp/now.js"; then gzip -dc "/rom$PAGE" >"$tmp/old.js"
    else cp "$tmp/now.js" "$tmp/old.js"; fi
    if ! patch_page "$tmp/old.js" "$tmp/new.js"; then
        echo "This firmware's AdGuard Home page is different, so no panel was added."
    elif ! cmp -s "$tmp/new.js" "$tmp/now.js"; then
        gzip -9 -c "$tmp/new.js" >"$PAGE.tmp" && chmod 644 "$PAGE.tmp" && mv "$PAGE.tmp" "$PAGE"
    fi
    rm -f "$tmp/now.js" "$tmp/old.js" "$tmp/new.js" "$PAGE.tmp"
    rmdir "$tmp"
}

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -x /usr/bin/AdGuardHome ] ||
        { echo "This needs a GL.iNet router on firmware 4.x with AdGuard Home."; return 1; }
    command -v curl >/dev/null || { echo "This needs curl. Run: opkg update && opkg install curl"; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" "${VALIDATOR%/*}" && chmod 700 "$APP_DIR" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    CHANGED=0
    write_core
    put "$RPC" <<EOF2
return dofile("$CORE")
EOF2
    # passwords have characters the router's default input check refuses;
    # the sync checks them itself
    put "$VALIDATOR" <<'EOF2'
return { save = true, run = true }
EOF2
    [ "$CHANGED" = 1 ] && reload_web
    write_panel
    add_panel || return 1

    # settings and files from the earlier version of this add-on move over; the schedule follows the settings
    lua "$CORE" migrate

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t adguard-sync\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/adguard-sync" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$APP_DIR/config.json" "$APP_DIR/login" \
        "$BEFORE" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/adguard-sync.sh"
self_update() {
    new="/tmp/adguard-sync.sh.new"
    echo "Getting the latest adguard-sync.sh from GitHub..."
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
        echo "Ready: Applications > AdGuard Home. Reload with Ctrl+F5." ;;
    check)
        [ -f "$CORE" ] || { echo "Not installed."; exit 0; }
        lua "$CORE" check
        lua "$CORE" show ;;
    uninstall)
        # an install from the earlier version keeps its old backup under another name: move it first
        [ -f "$CORE" ] && lua "$CORE" migrate >/dev/null 2>&1
        sed -i '/# adguard-sync$/d' "$CRON" 2>/dev/null && /etc/init.d/cron restart
        if [ -f "$BEFORE" ]; then
            if [ "$(uci -q get adguardhome.config.enabled)" = 1 ]; then
                if ! lua "$CORE" restore; then
                    echo "Could not put AdGuard's settings back, so nothing else was removed. Try again."
                    exit 1
                fi
            else
                cp "$BEFORE" "$AGH_CONFIG"
            fi
        fi
        [ -f "/rom$PAGE" ] && cp "/rom$PAGE" "$PAGE"
        rm -f "$RPC" "$VALIDATOR" "$BOOT_LINK" "$INIT" "$KEEP_LIST" "$CORE" "$PANEL" "$APP" \
            "$APP_DIR/config.json" "$APP_DIR/login" "$BEFORE" \
            /tmp/adguard-sync.json /tmp/adguard-sync.err /tmp/adguard-sync.lock.pid
        rmdir /tmp/adguard-sync.lock 2>/dev/null
        reload_web
        rmdir "$APP_DIR" 2>/dev/null
        echo "Removed, and AdGuard has its earlier settings again." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
