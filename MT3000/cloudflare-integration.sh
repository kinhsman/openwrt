#!/bin/sh
# GL-MT3000 (firmware 4.x): Cloudflare Integration, one page at Applications >
# Cloudflare Integration with one API token and two switches:
#   Dynamic DNS    keeps a name on your Cloudflare domain pointed at this router
#   Remote access  opens this admin page from anywhere through a Cloudflare tunnel,
#                  behind a Cloudflare login, and can sign you in to the router
# It also removes GL's own Dynamic DNS.
#
#   sh cloudflare-integration.sh             install (redone after firmware upgrades)
#   sh cloudflare-integration.sh check       show what is installed and the last result
#   sh cloudflare-integration.sh uninstall   remove it and put GL's Dynamic DNS back
#   sh cloudflare-integration.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/cloudflare"
OLD_DIR="/etc/cloudflare-ddns"                   # where it lived before; moved over on install
APP="$APP_DIR/cloudflare-integration.sh"
OLD_APP="$APP_DIR/cloudflare-ddns.sh"            # its name before the rename; cleaned up below
CORE="$APP_DIR/ddns.lua"
DOORLUA="$APP_DIR/door.lua"                     # signs you in after the Cloudflare login
TTOKEN="$APP_DIR/tunnel-token"
BIN="$APP_DIR/cloudflared"
RUN="/tmp/cloudflare-ddns-run"
RPC="/usr/lib/oui-httpd/rpc/cloudflare_ddns"   # what the page talks to
VALID="/usr/share/gl-validator.d/cloudflare_ddns.lua"   # what the web server lets the page send
PAGE="/www/views/gl-sdk4-ui-cloudflareddns.common.js.gz"
MENU="/usr/share/oui/menu.d/cloudflare-ddns.json"
STOCK_MENU="/usr/share/oui/menu.d/dynamicdns.json"
HOME_JS="/www/views/gl-sdk4-ui-home.common.js.gz"   # draws the side menu
STOCK="gl-sdk4-ui-dynamicdns gl-sdk4-ddns"
HOTPLUG="/etc/hotplug.d/iface/99-cloudflare-ddns"
INIT="/etc/init.d/cloudflare-ddns"
BOOT_LINK="/etc/rc.d/S99cloudflare-ddns"
TUNNEL_INIT="/etc/init.d/cloudflare-tunnel"
NGX_CONF="/etc/nginx/conf.d/cloudflare-remote.conf"
KEEP_LIST="/lib/upgrade/keep.d/cloudflare-ddns"
CRON="/etc/crontabs/root"
# Cloudflare's tunnel program, pinned. Raising these two lines and running --update
# moves every router to a newer one.
CF_VER="2026.12.2"
CF_SHA="4dcab96c353485a9b7f3919c2762f2875560553469460c821a696b6f16e2d947"
CF_URL="https://github.com/cloudflare/cloudflared/releases/download/$CF_VER/cloudflared-linux-arm64"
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
-- Cloudflare Integration: the admin page talks to this, and cron runs "ddns.lua run".
local cjson = require "cjson"

local DIR = os.getenv("CF_DIR") or "/etc/cloudflare"
local TEST = os.getenv("CF_DIR") ~= nil           -- tests: no services, no downloads
local CONFIG = DIR .. "/config.json"
local AUTH = DIR .. "/auth"   -- curl reads the token from here, so it never shows in a process list
local TTOKEN = DIR .. "/tunnel-token"
local DOOR = DIR .. "/door.json"
local BIN = DIR .. "/cloudflared"
local APP = DIR .. "/cloudflare-integration.sh"
local STATE = TEST and (DIR .. "/state.json") or "/tmp/cloudflare-ddns.json"
local FETCH = TEST and (DIR .. "/fetch") or "/tmp/cloudflare-ddns-run/fetch"
local API = os.getenv("CF_API") or "https://api.cloudflare.com/client/v4"
local CURL = "/usr/bin/curl"
local READY = "http://127.0.0.1:20241/ready"
local TUNNEL = "/etc/init.d/cloudflare-tunnel"

local NEED_ZONES = "Zone, Zone, Read"
local NEED_DNS = "Zone, DNS, Edit"
local NEED_TUNNEL = "Account, Cloudflare Tunnel, Edit"
local NEED_ACCESS = "Account, Access: Apps and Policies, Edit"
local NEED_ORG = "Account, Access: Organizations, Identity Providers, and Groups, Read"

local function run(argv)
    if ngx then
        local p = ngx.pipe.spawn(argv)
        if not p then return "" end
        local out = p:stdout_read_all() or ""
        p:wait()
        return out
    end
    local words = {}
    for i, a in ipairs(argv) do words[i] = "'" .. a:gsub("'", "'\\''") .. "'" end
    local p = io.popen(table.concat(words, " ") .. " 2>/dev/null")
    local out = p:read("*a") or ""
    p:close()
    return out
end

local function sh(cmd) os.execute(cmd .. " >/dev/null 2>&1") end

local function exists(path)
    local f = io.open(path)
    if f then f:close() return true end
    return false
end

local function read_json(path)
    local f = io.open(path)
    if not f then return {} end
    local ok, t = pcall(cjson.decode, f:read("*a"))
    f:close()
    return ok and type(t) == "table" and t or {}
end

local function write_private(path, text)
    os.execute("umask 077; mkdir -p " .. DIR .. "; : > " .. path)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

local function save_token(path, token)
    return write_private(path, 'header = "Authorization: Bearer ' .. token .. '"\n')
end

local function clean_token(token)
    if type(token) ~= "string" then return nil end
    token = token:gsub("%s", "")
    return token:match("^[%w_%-]+$") and token or nil
end

-- the typed token if there is one (kept only for this call), else the saved one
local function pick_auth(token)
    if token and token ~= "" then
        local t = clean_token(token)
        if not t then return nil, "That does not look like a Cloudflare token." end
        save_token(AUTH .. ".try", t)
        return AUTH .. ".try"
    end
    if not exists(AUTH) then return nil, "Paste your API token first." end
    return AUTH
end

-- need: the permission this call needs, named as Cloudflare names it, for the error text
local function api(auth, method, path, body, need)
    local argv = { CURL, "-sS", "-m", "20", "-K", auth, "-X", method, "-H", "Content-Type: application/json" }
    if body then
        argv[#argv + 1] = "--data"
        argv[#argv + 1] = cjson.encode(body)
    end
    argv[#argv + 1] = API .. path
    local ok, r = pcall(cjson.decode, run(argv))
    if not ok or type(r) ~= "table" then
        return nil, "Could not reach Cloudflare. Check the internet connection."
    end
    if r.success ~= true then
        local e = type(r.errors) == "table" and r.errors[1] or {}
        local msg = tostring(e.message or "unknown error")
        local code = e.code
        if code == 1000 or code == 6003 or code == 6111 then
            return nil, "Cloudflare does not accept this token. Check that it was copied whole.", code
        end
        if code == 9109 or code == 10000 or code == 9106 or code == 10001 then
            return nil, "Cloudflare refused the token." .. (need and (" It needs this permission: " .. need .. ".") or ""), code
        end
        return nil, "Cloudflare: " .. msg, code
    end
    return r
end

local function public_ip()
    local out = run({ CURL, "-4", "-sS", "-m", "6", "https://cloudflare.com/cdn-cgi/trace" })
    return out:match("ip=(%d+%.%d+%.%d+%.%d+)")
end

local function behind_nat()
    local src = run({ "/sbin/ip", "-4", "route", "get", "1.1.1.1" }):match("src (%S+)")
    if not src then return false end
    local a, b = src:match("^(%d+)%.(%d+)")
    a, b = tonumber(a), tonumber(b)
    return a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31)
        or (a == 100 and b >= 64 and b <= 127)
end

-- "home" or "home.example.com" both mean home.example.com; empty means the domain itself
local function full_name(zone, name)
    zone = tostring(zone or ""):lower()
    local short = tostring(name or ""):lower():gsub("%s", "")
    if not zone:match("^[%w%-][%w%.%-]*$") then return nil end
    if short == zone then short = "" end
    if short:sub(-#zone - 1) == "." .. zone then short = short:sub(1, -#zone - 2) end
    if short ~= "" and (not short:match("^[%w_][%w_%.%-]*$") or short:match("[%.%-]$") or short:find("..", 1, true)) then
        return nil
    end
    return short, short == "" and zone or short .. "." .. zone
end

local function is_id(id) return type(id) == "string" and id:match("^%x+$") ~= nil end

local function first_line(path)
    local f = io.open(path)
    if not f then return nil end
    local line = f:read("*l")
    f:close()
    return line
end

local function pid_of(name) return run({ "/bin/sh", "-c", "pidof " .. name }):match("%d+") ~= nil end

----------------------------------------------------------------------------
-- Dynamic DNS
----------------------------------------------------------------------------

-- the A record for a name, refusing anything we would damage by writing to it
local function lookup(auth, zone_id, fqdn)
    local r, err = api(auth, "GET", "/zones/" .. zone_id .. "/dns_records?name=" .. fqdn, nil, NEED_DNS)
    if not r then return nil, err end
    local found = {}
    for _, rec in ipairs(r.result or {}) do
        if rec.type == "CNAME" then
            return nil, fqdn .. " is already a CNAME in Cloudflare. Pick another name."
        end
        if rec.type == "A" then found[#found + 1] = rec end
    end
    if #found > 1 then
        return nil, fqdn .. " has several addresses in Cloudflare. Remove the extra ones first."
    end
    return { record = found[1] }
end

local function sync(cfg, ip)
    local found, err = lookup(AUTH, cfg.zone_id, cfg.fqdn)
    if not found then return nil, err end
    local rec, r = found.record, nil
    local base = "/zones/" .. cfg.zone_id .. "/dns_records"
    if not rec then
        r, err = api(AUTH, "POST", base, { type = "A", name = cfg.fqdn, content = ip, ttl = 1, proxied = false }, NEED_DNS)
    elseif rec.content ~= ip then
        r, err = api(AUTH, "PATCH", base .. "/" .. rec.id, { content = ip }, NEED_DNS)
    else
        return true
    end
    if not r then return nil, err end
    sh("logger -t cloudflare-ddns 'set " .. cfg.fqdn .. " to " .. ip .. "'")
    return true
end

local function save_state(st)
    local f = io.open(STATE, "w")
    if f then
        f:write(cjson.encode(st))
        f:close()
    end
end

local function ddns_update(force)
    local cfg = read_json(CONFIG)
    if not cfg.enabled or not cfg.zone_id then return end
    local st = read_json(STATE)
    local now = os.time()
    local ip = public_ip()
    if not ip then
        st.fqdn, st.error = cfg.fqdn, "Could not find this router's public address."
    elseif force or st.error or st.fqdn ~= cfg.fqdn or st.ip ~= ip or now - (st.verified or 0) >= 3600 then
        -- Cloudflare is only asked when something changed, plus once an hour
        local ok, err = sync(cfg, ip)
        st.ip, st.fqdn, st.error = ip, cfg.fqdn, err
        if ok then st.verified = now end
    end
    st.checked = now
    save_state(st)
end

----------------------------------------------------------------------------
-- Remote access
----------------------------------------------------------------------------

local function account_of(auth, zone_id)
    local r, err = api(auth, "GET", "/zones/" .. zone_id, nil, NEED_ZONES)
    if not r then return nil, err end
    local a = type(r.result) == "table" and r.result.account
    if type(a) ~= "table" or not is_id(a.id) then return nil, "Cloudflare did not say which account owns this domain." end
    return a.id
end

local function tunnel_path(acc, id, tail) return "/accounts/" .. acc .. "/cfd_tunnel/" .. id .. (tail or "") end

-- a list of emails (or @domain.com) from what was typed; nil and the bad entry if one is wrong
local function parse_emails(s)
    local list, seen = {}, {}
    if type(s) == "table" then s = table.concat(s, ",") end
    for e in tostring(s or ""):gmatch("[^%s,;]+") do
        e = e:lower()
        if e:match("^[%w._%%+%-]+@[%w.-]+%.%a%a+$") or e:match("^@[%w.-]+%.%a%a+$") then
            if not seen[e] then seen[e] = true; list[#list + 1] = e end
        else
            return nil, e
        end
    end
    return list
end

local function include_rules(emails)
    local inc = {}
    for _, e in ipairs(emails) do
        if e:sub(1, 1) == "@" then inc[#inc + 1] = { email_domain = { domain = e:sub(2) } }
        else inc[#inc + 1] = { email = { email = e } } end
    end
    return inc
end

-- how long the Cloudflare login lasts before it asks for the email code again
local SESSIONS = { ["30m"] = true, ["1h"] = true, ["6h"] = true, ["12h"] = true, ["24h"] = true, ["168h"] = true, ["720h"] = true }

local function start_fetch()
    if TEST then return end
    sh("sh -c 'sh " .. APP .. " fetch </dev/null >/dev/null 2>&1 &'")
end

local function tunnel_ctl(action)
    if TEST then return end
    sh(TUNNEL .. " " .. action)
end

-- Turn the tunnel on. The program must be there, else fetch it (it starts the tunnel when done).
-- A restart cuts every connection through the tunnel, including the page the user is
-- looking at, so it waits a few seconds to let the answer out first. It is only asked
-- for when the tunnel itself changed.
local function tunnel_up(restart)
    if TEST then return end
    if not exists(TTOKEN) then return end
    tunnel_ctl("enable")
    if not exists(BIN) then
        start_fetch()
    elseif restart then
        sh("sh -c '(sleep 4; " .. TUNNEL .. " restart) </dev/null >/dev/null 2>&1 &'")
    else
        tunnel_ctl("start")   -- does nothing when it is already running
    end
end

local function tunnel_down()
    tunnel_ctl("stop")
    tunnel_ctl("disable")
    os.remove(TTOKEN)
    os.remove(BIN)
    os.remove(DOOR)
end

local function save_remote(cfg, r)
    cfg.remote = r
    write_private(CONFIG, cjson.encode(cfg))
end

-- delete what we made in Cloudflare for this remote access; the problems come back as a list
local function teardown(auth, r)
    local problems = {}
    local function gone(res, err, code)
        if res or code == 81044 or code == 1003 or code == 1004 or (err and err:find("not found", 1, true)) then return end
        problems[#problems + 1] = err
    end
    if r.access_id and r.account_id then
        gone(api(auth, "DELETE", "/accounts/" .. r.account_id .. "/access/apps/" .. r.access_id, nil, NEED_ACCESS))
    end
    if r.dns_id and r.zone_id then
        gone(api(auth, "DELETE", "/zones/" .. r.zone_id .. "/dns_records/" .. r.dns_id, nil, NEED_DNS))
    end
    if r.tunnel_id and r.account_id then
        api(auth, "DELETE", tunnel_path(r.account_id, r.tunnel_id, "/connections"), nil, NEED_TUNNEL)
        gone(api(auth, "DELETE", tunnel_path(r.account_id, r.tunnel_id), nil, NEED_TUNNEL))
    end
    return problems
end

-- the address the whole internet gets for this name, asked of Cloudflare's own DNS
-- (this router's DNS may still remember "no such name" for a few minutes)
local function public_address(fqdn)
    local out = run({ CURL, "-sS", "-m", "5", "-H", "accept: application/dns-json",
        "https://1.1.1.1/dns-query?type=A&name=" .. fqdn })
    local ok, j = pcall(cjson.decode, out)
    if not ok or type(j) ~= "table" or j.Status ~= 0 or type(j.Answer) ~= "table" then return nil end
    for _, a in ipairs(j.Answer) do
        if a.type == 1 and type(a.data) == "string" and a.data:match("^%d+%.%d+%.%d+%.%d+$") then return a.data end
    end
end

-- true when opening the name sends you to the Cloudflare login, false when it does not, nil when unsure
local function gate_probe(fqdn, ip)
    local out = run({ CURL, "-sS", "-m", "10", "-o", "/dev/null", "--resolve", fqdn .. ":443:" .. ip,
        "-w", "%{http_code} %{redirect_url}", "https://" .. fqdn .. "/" })
    local code, url = out:match("^(%d+)%s*(.*)$")
    if not code or code == "000" then return nil end
    if url:find("cloudflareaccess.com", 1, true) then return true end
    local n = tonumber(code)
    if n >= 500 or n == 403 then return nil end
    return false
end

-- Is the name visible on the internet yet, and does the login answer there?
-- Asked at most every 10 seconds while waiting, every 5 minutes once all is well.
local function refresh_checks(r, st)
    local now = os.time()
    local same = st.check_fqdn == r.fqdn
    if same and st.dns_ip and now - (st.dns_at or 0) < 300 and (not r.gate or st.gate_ok == true) then return st end
    if same and now - (st.dns_at or 0) < 10 then return st end
    st.check_fqdn, st.dns_at, st.gate_ok = r.fqdn, now, nil
    st.dns_ip = public_address(r.fqdn)
    if st.dns_ip and r.gate then st.gate_ok = gate_probe(r.fqdn, st.dns_ip) end
    save_state(st)
    return st
end

-- runs from cron: keeps the program and tunnel up, and checks the login is really in front
local function remote_watch()
    local cfg = read_json(CONFIG)
    local r = cfg.remote
    if TEST or not r or not r.enabled or not exists(TTOKEN) then return end
    local state = first_line(FETCH)
    if not exists(BIN) then
        if state ~= "downloading" then start_fetch() end
    elseif not pid_of("cloudflared") then
        tunnel_ctl("start")
    end
    refresh_checks(r, read_json(STATE))
end

local M = {}

local function fetch_state() return first_line(FETCH) end

local function remote_status()
    local cfg = read_json(CONFIG)
    local r = cfg.remote or {}
    local st = read_json(STATE)
    local out = {
        enabled = r.enabled == true, zone_id = r.zone_id, zone = r.zone, name = r.name, fqdn = r.fqdn,
        gate = r.gate ~= false, emails = r.emails or {}, auto = r.auto ~= false, session = r.session or "24h",
        error = st.remote_error,
    }
    if out.enabled then
        local f = fetch_state()
        out.fetching = f == "downloading" or nil
        if f and f:sub(1, 6) == "error:" then out.error = out.error or f:sub(7) end
        out.program = exists(BIN)
        local ok, ready = pcall(cjson.decode, run({ CURL, "-s", "-m", "2", READY }))
        out.connected = ok and type(ready) == "table" and ready.status == 200 and (ready.readyConnections or 0) > 0
        if out.connected and not TEST then
            st = refresh_checks(r, st)
            out.dns = st.check_fqdn == r.fqdn and st.dns_ip ~= nil
            if out.gate and out.dns then out.gate_ok = st.gate_ok end
            out.ready = out.dns and (not out.gate or out.gate_ok == true) or false
        end
    end
    return out
end

function M.get_status()
    local cfg, st = read_json(CONFIG), read_json(STATE)
    local mine = cfg.fqdn ~= nil and st.fqdn == cfg.fqdn
    local rem = remote_status()
    local dot
    if cfg.enabled or rem.enabled then
        dot = "ok"
        if cfg.enabled and not (mine and st.ip and not st.error) then dot = "warn" end
        if rem.enabled and (rem.error or not rem.ready) then dot = "warn" end
    end
    return {
        has_token = exists(AUTH),
        enabled = cfg.enabled == true,
        zone_id = cfg.zone_id,
        zone = cfg.zone,
        name = cfg.name,
        fqdn = cfg.fqdn,
        ip = mine and st.ip or nil,
        error = mine and st.error or nil,
        age = mine and st.checked and os.time() - st.checked or nil,
        behind_nat = behind_nat(),
        remote = rem,
        dot = dot,
    }
end

-- Which permissions the token lacks, per feature. Each test is a call that cannot
-- change anything: a read, or an edit aimed at something that does not exist.
-- A refusal for authority means the permission is missing; any other answer
-- (not found, bad input) means Cloudflare let us try.
local NOWHERE = string.rep("0", 32)
local NOUUID = "00000000-0000-0000-0000-000000000000"

local function allowed(auth, method, path, body, need)
    local r, err, code = api(auth, method, path, body, need)
    if r then return true end
    if code == 9109 or code == 10000 or code == 9106 or code == 10001 then return false end
    if code == 1000 or code == 6003 or code == 6111 then return nil, err end
    if err and err:find("Could not reach", 1, true) then return nil, err end
    return true
end

function M.check_token(args)
    local auth, problem = pick_auth(args.token)
    if not auth then return { error = problem } end
    local function done(out)
        os.remove(AUTH .. ".try")
        return out
    end
    local zone_id = is_id(args.zone_id) and args.zone_id or nil
    local ok, err = allowed(auth, "GET", "/zones?per_page=1", nil, NEED_ZONES)
    if ok == nil then return done({ error = err }) end
    local lacks = {}
    local function need(text) lacks[text] = true end
    if not ok then need(NEED_ZONES) end
    local acc
    if ok then
        local list = api(auth, "GET", "/zones?per_page=1", nil, NEED_ZONES)
        if not zone_id and list and type(list.result) == "table" and list.result[1] then zone_id = list.result[1].id end
        if zone_id then acc = account_of(auth, zone_id) end
        if not zone_id then return done({ error = "This token sees no domains. Include your domain in the token's Zone Resources." }) end
        if not allowed(auth, "PATCH", "/zones/" .. zone_id .. "/dns_records/" .. NOWHERE, {}, NEED_DNS) then need(NEED_DNS) end
    end
    local out = { ddns = { missing = {} }, remote = { missing = {} } }
    local acct = {}
    if acc then
        if not allowed(auth, "DELETE", "/accounts/" .. acc .. "/cfd_tunnel/" .. NOUUID, nil, NEED_TUNNEL) then acct[NEED_TUNNEL] = true end
        if not allowed(auth, "PUT", "/accounts/" .. acc .. "/access/apps/" .. NOUUID,
            { name = "check", domain = "check.invalid", type = "self_hosted" }, NEED_ACCESS) then acct[NEED_ACCESS] = true end
        if args.gate ~= false and not allowed(auth, "GET", "/accounts/" .. acc .. "/access/organizations", nil, NEED_ORG) then
            acct[NEED_ORG] = true
        end
    end
    local order = { NEED_ZONES, NEED_DNS, NEED_TUNNEL, NEED_ACCESS, NEED_ORG }
    for _, text in ipairs(order) do
        if lacks[text] then
            out.ddns.missing[#out.ddns.missing + 1] = text
            out.remote.missing[#out.remote.missing + 1] = text
        elseif acct[text] then
            out.remote.missing[#out.remote.missing + 1] = text
        end
    end
    -- Dynamic DNS only needs the two zone permissions
    return done(out)
end

function M.get_zones(args)
    local auth, problem = pick_auth(args and args.token)
    if not auth then return { error = problem } end
    local zones, page, pages = {}, 1, 1
    repeat
        local r, err = api(auth, "GET", "/zones?per_page=50&page=" .. page, nil, NEED_ZONES)
        if not r then
            os.remove(AUTH .. ".try")
            return { error = err }
        end
        for _, z in ipairs(r.result or {}) do zones[#zones + 1] = { id = z.id, name = z.name } end
        pages = type(r.result_info) == "table" and r.result_info.total_pages or 1
        page = page + 1
    until page > pages or page > 10
    os.remove(AUTH .. ".try")
    if #zones == 0 then
        return { error = "This token sees no domains. Give it the Zone Read permission and include your domain." }
    end
    return { zones = zones }
end

-- what is at that name now, so the page can ask before changing it
function M.check_name(args)
    local short, fqdn = full_name(args.zone, args.name)
    if not fqdn then return { error = "That name has characters a web address cannot have." } end
    if not is_id(args.zone_id) then return { error = "Pick a domain first." } end
    local auth, problem = pick_auth(args.token)
    if not auth then return { error = problem } end
    local found, err = lookup(auth, args.zone_id, fqdn)
    os.remove(AUTH .. ".try")
    if not found then return { error = err } end
    return { fqdn = fqdn, current = found.record and found.record.content or nil, ip = public_ip() }
end

-- Dynamic DNS on or off (the page's first Apply step)
function M.apply(args)
    local cfg = read_json(CONFIG)
    if args.enabled ~= true then
        cfg.enabled = false
        write_private(CONFIG, cjson.encode(cfg))
        return M.get_status()
    end
    local short, fqdn = full_name(args.zone, args.name)
    if not fqdn then return { error = "That name has characters a web address cannot have." } end
    if not is_id(args.zone_id) then return { error = "Pick a domain first." } end
    if cfg.remote and cfg.remote.enabled and cfg.remote.fqdn == fqdn then
        return { error = "Remote access already uses " .. fqdn .. ". Pick another name." }
    end
    if args.token and args.token ~= "" then
        local t = clean_token(args.token)
        if not t then return { error = "That does not look like a Cloudflare token." } end
        save_token(AUTH, t)
    elseif not exists(AUTH) then
        return { error = "Paste your API token first." }
    end
    cfg.enabled, cfg.zone_id, cfg.zone, cfg.name, cfg.fqdn = true, args.zone_id, args.zone:lower(), short, fqdn
    write_private(CONFIG, cjson.encode(cfg))
    ddns_update(true)
    return M.get_status()
end

local function set_remote_error(text)
    local st = read_json(STATE)
    st.remote_error = text
    save_state(st)
end

-- Remote access on, changed or off (the page's second Apply step)
function M.apply_remote(args)
    local cfg = read_json(CONFIG)
    local old = cfg.remote or {}
    if args.enabled ~= true then
        if old.tunnel_id or old.dns_id or old.access_id then
            if not exists(AUTH) then return { error = "Paste your API token first, so the tunnel can be removed from Cloudflare." } end
            tunnel_ctl("stop")
            local problems = teardown(AUTH, old)
            if #problems > 0 then return { error = problems[1] } end
        end
        tunnel_down()
        old.enabled, old.tunnel_id, old.dns_id, old.access_id, old.aud, old.team = false, nil, nil, nil, nil, nil
        save_remote(cfg, old)
        set_remote_error(nil)
        return M.get_status()
    end

    local short, fqdn = full_name(args.zone, args.name)
    if not fqdn or short == "" then return { error = "Pick a name for remote access, like router." } end
    if not is_id(args.zone_id) then return { error = "Pick a domain first." } end
    if cfg.enabled and cfg.fqdn == fqdn then return { error = "Dynamic DNS already uses " .. fqdn .. ". Pick another name." } end
    local gate = args.gate ~= false
    local auto = gate and args.auto ~= false
    local emails, bad = parse_emails(args.emails)
    if not emails then return { error = bad .. " is not an email address." } end
    if gate and #emails == 0 then return { error = "Type the email that may log in." } end
    local session = args.session or old.session or "24h"
    if not SESSIONS[session] then return { error = "Pick how long the login lasts from the list." } end

    if args.token and args.token ~= "" then
        local t = clean_token(args.token)
        if not t then return { error = "That does not look like a Cloudflare token." } end
        save_token(AUTH, t)
    elseif not exists(AUTH) then
        return { error = "Paste your API token first." }
    end

    local function fail(err)
        set_remote_error(err)
        return { error = err }
    end

    -- a different name or domain than before: take the old one down first
    local r = old
    if r.fqdn and (r.fqdn ~= fqdn or r.zone_id ~= args.zone_id) and (r.tunnel_id or r.dns_id or r.access_id) then
        tunnel_ctl("stop")
        local problems = teardown(AUTH, r)
        if #problems > 0 then return fail(problems[1]) end
        r = {}
    end

    local acc, err = account_of(AUTH, args.zone_id)
    if not acc then return fail(err) end
    r.enabled, r.zone_id, r.zone, r.name, r.fqdn, r.account_id = true, args.zone_id, args.zone:lower(), short, fqdn, acc
    r.gate, r.auto, r.emails, r.session = gate, auto, emails, session

    -- the tunnel
    local restart = r.tunnel_id == nil
    local tid = r.tunnel_id
    if tid then
        local res = api(AUTH, "GET", tunnel_path(acc, tid), nil, NEED_TUNNEL)
        local gone_at = res and type(res.result) == "table" and res.result.deleted_at
        if not res or type(res.result) ~= "table" or (gone_at ~= nil and gone_at ~= cjson.null) then tid = nil end
    end
    if not tid then
        local host = first_line("/proc/sys/kernel/hostname") or "router"
        local res, e = api(AUTH, "POST", "/accounts/" .. acc .. "/cfd_tunnel",
            { name = "glinet-" .. host:gsub("[^%w%-]", "") .. "-" .. os.date("%m%d%H%M"), config_src = "cloudflare" }, NEED_TUNNEL)
        if not res then return fail(e) end
        tid = res.result.id
        restart = true
        r.tunnel_id = tid
        save_remote(cfg, r)
    end
    local tok, e = api(AUTH, "GET", tunnel_path(acc, tid, "/token"), nil, NEED_TUNNEL)
    if not tok or type(tok.result) ~= "string" then return fail(e or "Cloudflare did not give the tunnel a key.") end
    write_private(TTOKEN, tok.result)
    local ing, e2 = api(AUTH, "PUT", tunnel_path(acc, tid, "/configurations"), { config = { ingress = {
        { hostname = fqdn, service = "http://127.0.0.1:8480" },
        { service = "http_status:404" } } } }, NEED_TUNNEL)
    if not ing then return fail(e2) end

    -- the login in front, made before the name exists, so the name is never open
    if gate then
        local org, e3, c3 = api(AUTH, "GET", "/accounts/" .. acc .. "/access/organizations", nil, NEED_ORG)
        if not org or type(org.result) ~= "table" or type(org.result.auth_domain) ~= "string" then
            if c3 == 9109 or c3 == 10000 or c3 == 9106 or c3 == 10001 or c3 == 1000 or c3 == 6003 or c3 == 6111 or e3 == "Could not reach Cloudflare. Check the internet connection." then
                return fail(e3)
            end
            return fail("Cloudflare Zero Trust is not set up on this account yet. Open one.dash.cloudflare.com once, pick a team name, then try again." ..
                (e3 and (" (" .. e3 .. ")") or ""))
        end
        local team = org.result.auth_domain
        local body = {
            name = "GL.iNet remote access " .. fqdn, domain = fqdn, type = "self_hosted",
            session_duration = session, app_launcher_visible = false,
            policies = { { name = "Allowed emails", decision = "allow", include = include_rules(emails), precedence = 1 } },
        }
        local app, e4
        if r.access_id then app, e4 = api(AUTH, "PUT", "/accounts/" .. acc .. "/access/apps/" .. r.access_id, body, NEED_ACCESS) end
        if not app then app, e4 = api(AUTH, "POST", "/accounts/" .. acc .. "/access/apps", body, NEED_ACCESS) end
        if not app or type(app.result) ~= "table" or not app.result.aud then return fail(e4 or "Cloudflare did not create the login.") end
        r.access_id, r.aud, r.team = app.result.id, app.result.aud, team
        save_remote(cfg, r)
    elseif r.access_id then
        api(AUTH, "DELETE", "/accounts/" .. acc .. "/access/apps/" .. r.access_id, nil, NEED_ACCESS)
        r.access_id, r.aud, r.team = nil, nil, nil
    end

    -- the name
    local target = tid .. ".cfargotunnel.com"
    local recs, e5 = api(AUTH, "GET", "/zones/" .. args.zone_id .. "/dns_records?name=" .. fqdn, nil, NEED_DNS)
    if not recs then return fail(e5) end
    local mine
    for _, rec in ipairs(recs.result or {}) do
        if rec.type == "CNAME" and tostring(rec.content):match("%.cfargotunnel%.com$") and rec.id == r.dns_id then mine = rec
        else return fail(fqdn .. " is already used in Cloudflare. Pick another name.") end
    end
    local dns = { type = "CNAME", name = fqdn, content = target, proxied = true, ttl = 1, comment = "GL.iNet remote access" }
    local d, e6
    if mine then d, e6 = api(AUTH, "PUT", "/zones/" .. args.zone_id .. "/dns_records/" .. mine.id, dns, NEED_DNS)
    else d, e6 = api(AUTH, "POST", "/zones/" .. args.zone_id .. "/dns_records", dns, NEED_DNS) end
    if not d then return fail(e6) end
    r.dns_id = d.result.id

    save_remote(cfg, r)
    write_private(DOOR, cjson.encode({ team = r.team, aud = r.aud, emails = emails, auto = auto and gate }))
    set_remote_error(nil)
    local st = read_json(STATE)
    st.check_fqdn, st.dns_ip, st.gate_ok = nil, nil, nil
    save_state(st)
    tunnel_up(restart)
    return M.get_status()
end

-- remove the saved token and turn both features off; the problems come back as a list
function M.forget()
    local problems = {}
    local cfg = read_json(CONFIG)
    local r = cfg.remote
    if r and (r.tunnel_id or r.dns_id or r.access_id) and exists(AUTH) then
        tunnel_ctl("stop")
        problems = teardown(AUTH, r)
    end
    tunnel_down()
    os.remove(AUTH)
    os.remove(CONFIG)
    os.remove(STATE)
    local s = M.get_status()
    s.problems = problems
    return s
end

if not ngx and arg and arg[1] == "run" then
    ddns_update(arg[2] == "force")
    remote_watch()
end

return M
LUA
}

# What signs you in after the Cloudflare login. nginx runs this for the first page
# that arrives through the tunnel. It trusts nothing it cannot check: no valid
# Cloudflare proof means the normal router login page.
write_door() {
    put "$DOORLUA" <<'LUA'
local cjson = require "cjson"
local ubus = require "oui.ubus"

local DIR = "/etc/cloudflare"
local CACHE = "/tmp/cloudflare-door"
local OPENSSL = "/usr/bin/openssl"
local CURL = "/usr/bin/curl"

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

-- GL's web server has its own ngx.pipe: it runs a command and returns what it printed
local function spawn(argv)
    local p = ngx.pipe.spawn(argv)
    if not p then return nil end
    return p:stdout_read_all() or ""
end

local function b64url(s)
    s = s:gsub("%-", "+"):gsub("_", "/")
    return ngx.decode_base64(s .. string.rep("=", (4 - #s % 4) % 4))
end

local function log(msg) ngx.log(ngx.NOTICE, "cloudflare sign-in: ", msg) end

-- Cloudflare's public keys for this team, kept on disk. Asked again only when a
-- key we do not have shows up, and never more than once in 5 minutes.
local function key_file(kid, team)
    local pem = CACHE .. "/" .. kid .. ".pem"
    if read(pem) then return pem end
    local stamp = CACHE .. "/asked"
    local last = tonumber(read(stamp) or "0") or 0
    if ngx.time() - last < 300 then return nil end
    os.execute("mkdir -p " .. CACHE)
    write(stamp, tostring(ngx.time()))
    local body = spawn({ CURL, "-sS", "-m", "8", "https://" .. team .. "/cdn-cgi/access/certs" })
    local ok, certs = pcall(cjson.decode, body or "")
    if not ok or type(certs) ~= "table" or type(certs.public_certs) ~= "table" then return nil end
    for _, c in ipairs(certs.public_certs) do
        if type(c.kid) == "string" and c.kid:match("^%x+$") and type(c.cert) == "string" then
            local crt = CACHE .. "/" .. c.kid .. ".crt"
            write(crt, c.cert)
            local pub = spawn({ OPENSSL, "x509", "-in", crt, "-pubkey", "-noout" })
            if pub and pub:find("BEGIN PUBLIC KEY", 1, true) then write(CACHE .. "/" .. c.kid .. ".pem", pub) end
        end
    end
    return read(pem) and pem or nil
end

local function allowed(email, list)
    email = tostring(email or ""):lower()
    for _, e in ipairs(list) do
        if e == email or (e:sub(1, 1) == "@" and email:sub(-#e) == e) then return true end
    end
    return false
end

-- true and the email when the token is Cloudflare's, for this app, and still good
local function verify(jwt, cfg)
    local h, p, sig = jwt:match("^([%w_%-]+)%.([%w_%-]+)%.([%w_%-]+)$")
    if not h then return nil, "not a token" end
    local ok1, head = pcall(cjson.decode, b64url(h) or "")
    local ok2, claims = pcall(cjson.decode, b64url(p) or "")
    if not (ok1 and ok2 and type(head) == "table" and type(claims) == "table") then return nil, "unreadable" end
    if head.alg ~= "RS256" or type(head.kid) ~= "string" or not head.kid:match("^%x+$") then return nil, "wrong kind of key" end

    local now = ngx.time()
    if claims.iss ~= "https://" .. cfg.team then return nil, "wrong issuer" end
    local aud = claims.aud
    local aud_ok = aud == cfg.aud
    if type(aud) == "table" then
        for _, a in ipairs(aud) do if a == cfg.aud then aud_ok = true end end
    end
    if not aud_ok then return nil, "wrong app" end
    if (tonumber(claims.exp) or 0) <= now then return nil, "expired" end
    if (tonumber(claims.nbf) or 0) > now + 60 then return nil, "not yet valid" end
    if not allowed(claims.email, cfg.emails or {}) then return nil, "email not allowed" end

    local pem = key_file(head.kid, cfg.team)
    if not pem then return nil, "no key for it" end
    os.execute("mkdir -p " .. CACHE)
    local tag = CACHE .. "/t" .. ngx.var.connection .. "-" .. ngx.var.connection_requests
    local sigbin = b64url(sig)
    if not sigbin or not write(tag .. ".sig", sigbin) or not write(tag .. ".dat", h .. "." .. p) then return nil, "no disk" end
    local out = spawn({ OPENSSL, "dgst", "-sha256", "-verify", pem, "-signature", tag .. ".sig", tag .. ".dat" })
    os.remove(tag .. ".sig")
    os.remove(tag .. ".dat")
    if not out or not out:find("Verified OK", 1, true) then return nil, "bad signature" end
    return true, claims.email
end

local function session_ok(sid)
    local s = ubus.call("gl-session", "session", { sid = sid })
    return type(s) == "table" and s.username ~= nil
end

-- the router's own login, done with the stored password hash so nobody types it
local function sign_in()
    local ch = ubus.call("gl-session", "challenge", { username = "root" })
    if type(ch) ~= "table" or ch.code ~= 0 or type(ch.data) ~= "table" then return nil end
    local d = ch.data
    local stored
    for line in io.lines("/etc/shadow") do
        stored = line:match("^root:([^:]*):")
        if stored then break end
    end
    local prefix = "$" .. tostring(d.alg) .. "$" .. tostring(d.salt) .. "$"
    if not stored or stored:sub(1, #prefix) ~= prefix then return nil end
    -- the text goes through a private temp file, so it never shows in a process list
    local tmp = CACHE .. "/h" .. ngx.var.connection .. "-" .. ngx.var.connection_requests
    os.execute("umask 077; mkdir -p " .. CACHE)
    if not write(tmp, "root:" .. stored .. ":" .. tostring(d.nonce)) then return nil end
    local sum = spawn({ "/usr/bin/sha256sum", tmp })
    os.remove(tmp)
    local hash = sum and sum:match("^(%x+)")
    if not hash then return nil end
    local res = ubus.call("gl-session", "login", { username = "root", hash = hash })
    if type(res) ~= "table" or res.code ~= 0 or type(res.data) ~= "table" then return nil end
    return res.data.sid
end

local cfg = cjson.decode(read(DIR .. "/door.json") or "{}")
if type(cfg) ~= "table" or not cfg.auto or not cfg.team or not cfg.aud then return end

local cookie = ngx.var.http_cookie or ""
local sid = cookie:match("Admin%-Token=([%w]+)")
if sid and session_ok(sid) then return end

local jwt = ngx.var.http_cf_access_jwt_assertion
if not jwt or jwt == "" then return end
local ok, who = verify(jwt, cfg)
if not ok then
    log("refused: " .. tostring(who))
    return
end
local new = sign_in()
if not new then
    log("could not sign in " .. who)
    return
end
local secure = ngx.var.http_x_forwarded_proto == "https" and "; Secure" or ""
ngx.var.cf_cookie = "Admin-Token=" .. new .. "; Path=/; SameSite=Lax" .. secure
log("signed in " .. who)
LUA
}

# A door only the tunnel program can reach (127.0.0.1). It hands everything to the
# normal admin page, and signs you in first when the Cloudflare proof is good.
write_nginx() {
    put "$NGX_CONF" <<'NGX'
# cloudflare-ddns: where the Cloudflare tunnel on this router connects
server {
    listen 127.0.0.1:8480;
    set $cf_cookie "";
    client_max_body_size 512m;
    proxy_http_version 1.1;
    proxy_read_timeout 300s;
    proxy_set_header Host $http_host;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $http_connection;
    proxy_set_header X-Forwarded-For $http_cf_connecting_ip;
    proxy_set_header Cf-Access-Jwt-Assertion "";

    location = / {
        access_by_lua_file /etc/cloudflare/door.lua;
        add_header Set-Cookie $cf_cookie;
        proxy_pass http://127.0.0.1:80;
    }

    location / {
        proxy_pass http://127.0.0.1:80;
    }
}
NGX
}

write_tunnel_init() {
    put "$TUNNEL_INIT" <<EOF
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1

start_service() {
    [ -x $BIN ] && [ -s $TTOKEN ] || return 0
    procd_open_instance
    procd_set_param command $BIN --no-autoupdate tunnel --metrics 127.0.0.1:20241 run --token-file $TTOKEN
    procd_set_param env GOMEMLIMIT=64MiB
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
    chmod 755 "$TUNNEL_INIT"
}

# fetch: download Cloudflare's tunnel program (checked), then start the tunnel
fetch_bin() {
    mkdir -p "$RUN"
    mkdir "$RUN/fetch.lock" 2>/dev/null || {
        # a lock left behind by a crash does not block for ever
        [ -n "$(find "$RUN/fetch.lock" -mmin +10 2>/dev/null)" ] && rmdir "$RUN/fetch.lock" 2>/dev/null
        mkdir "$RUN/fetch.lock" 2>/dev/null || return 0
    }
    if [ -x "$BIN" ] && echo "$CF_SHA  $BIN" | sha256sum -c >/dev/null 2>&1; then
        rm -f "$RUN/fetch"
    else
        echo downloading >"$RUN/fetch"
        free="$(df -k /overlay | tail -n 1 | awk '{print $4}')"
        if [ "${free:-0}" -lt 56000 ]; then
            echo "error:Not enough space on the router. Free up about 55 MB first." >"$RUN/fetch"
            rmdir "$RUN/fetch.lock"; return 1
        fi
        if curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 15 -m 600 -o "$RUN/cloudflared.new" "$CF_URL" &&
            echo "$CF_SHA  $RUN/cloudflared.new" | sha256sum -c >/dev/null 2>&1 &&
            cp "$RUN/cloudflared.new" "$BIN.new" && chmod 755 "$BIN.new" && mv "$BIN.new" "$BIN"; then
            rm -f "$RUN/fetch"
        else
            echo "error:Could not download Cloudflare's tunnel program. It will try again in a few minutes." >"$RUN/fetch"
            rm -f "$RUN/cloudflared.new" "$BIN.new"
            rmdir "$RUN/fetch.lock"; return 1
        fi
        rm -f "$RUN/cloudflared.new"
    fi
    rmdir "$RUN/fetch.lock"
    if [ -s "$TTOKEN" ]; then
        "$TUNNEL_INIT" enable >/dev/null 2>&1
        "$TUNNEL_INIT" restart >/dev/null 2>&1
    fi
}

write_page() {
    cat >/tmp/cloudflare-ddns-page.js <<'JS'
(function () {
  "use strict";
  var TOKEN_URL = "https://dash.cloudflare.com/profile/api-tokens";
  var ZT_URL = "https://one.dash.cloudflare.com/";
  var SESSIONS = [["30m", "30 minutes"], ["1h", "1 hour"], ["6h", "6 hours"], ["12h", "12 hours"],
    ["24h", "24 hours"], ["168h", "7 days"], ["720h", "30 days"]];
  var SHOT_URL = "https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/images/cloudflare-token.png";
  var CSS = [
    ".cf-wrap{padding:20px 0}.cf-main{max-width:635px;color:var(--text-weak)}.cf-gap{margin-bottom:16px}",
    ".cf-note{padding:12px 15px;border-radius:4px;margin:10px 0;line-height:1.5;background:rgba(82,114,247,.09)}",
    ".cf-ok{background:rgba(0,200,180,.1);color:#00a896}",
    ".cf-warn{background:rgba(245,166,35,.13);color:#b87408}",
    ".cf-danger{background:rgba(224,52,52,.12);color:#d12b2b;font-weight:600}",
    ".cf-head{display:flex;justify-content:space-between;align-items:center;gap:16px;padding:6px 15px 14px;border-bottom:1px solid var(--divider)}",
    ".cf-title{font-size:16px;font-weight:600;color:var(--text-main)}.cf-desc{font-size:12px;margin-top:2px}",
    ".cf-list{list-style:none;margin:0;padding:0}",
    ".cf-list>li{display:flex;justify-content:space-between;align-items:flex-start;gap:16px;min-height:50px;padding:10px 15px;border-bottom:1px solid var(--divider)}",
    ".cf-list>li:last-child{border-bottom:none}",
    ".cf-list>li.cf-inline{align-items:center}",
    ".cf-label{flex:none;line-height:34px}",
    ".cf-control{width:380px;max-width:100%;text-align:right}",
    ".cf-line{display:flex;gap:10px;align-items:center;justify-content:flex-end}",
    ".cf-control .el-input,.cf-control .el-select{flex:1;width:100%}",
    ".cf-sub{font-size:12px;margin-top:6px;text-align:left;word-break:break-all}",
    ".cf-link{color:#5272f7;cursor:pointer;margin-right:16px}",
    ".cf-sec{display:flex;align-items:center;gap:8px;padding:14px 15px 0;font-weight:600;color:var(--text-main)}",
    ".cf-badge{font-size:11px;font-weight:600;padding:1px 8px;border-radius:4px;background:rgba(0,200,180,.12);color:#00a896}",
    ".cf-help{margin:8px 0 0;padding:10px 12px 10px 32px;text-align:left;line-height:1.6;border-radius:4px;background:var(--background-subtitle);list-style:decimal}",
    ".cf-help li{list-style:decimal;padding:3px 0}.cf-help a{color:#5272f7}.cf-help b{font-weight:700}",
    ".cf-help ul{margin:2px 0 4px;padding-left:18px;list-style:disc}.cf-help ul li{list-style:disc;padding:1px 0}",
    ".cf-shot{display:block;max-width:100%;margin:8px 0 2px;border-radius:6px;border:1px solid var(--divider)}",
    ".cf-btns{display:flex;justify-content:center;padding-top:4px}.cf-btns .btn-item{min-width:124px}",
    "@media(max-width:600px){.cf-list>li{flex-direction:column;align-items:stretch;gap:4px}",
    ".cf-list>li.cf-inline{flex-direction:row;align-items:center}.cf-label{line-height:24px}",
    ".cf-list>li.cf-inline .cf-control{width:auto}.cf-control{width:100%}}"
  ].join("");

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "cloudflare_ddns", method, args || {}]);
  }
  function fqdnOf(zone, name) {
    var n = name.trim().toLowerCase();
    if (!zone) return "";
    if (!n || n === zone) return zone;
    return n.slice(-zone.length - 1) === "." + zone ? n : n + "." + zone;
  }

  return {
    name: "cloudflareddns",
    data: function () {
      return {
        status: null, token: "", zones: [], busy: "", help: false, perm: null,
        d: { on: false, zone: "", name: "" },
        r: { on: false, zone: "", name: "", gate: true, emails: "", auto: true, session: "24h" }
      };
    },
    computed: {
      zoneName: function () {
        var zs = this.zones;
        return function (id) {
          var z = zs.filter(function (z) { return z.id === id; })[0];
          return z ? z.name : "";
        };
      },
      dFqdn: function () { return fqdnOf(this.zoneName(this.d.zone), this.d.name); },
      rFqdn: function () { return fqdnOf(this.zoneName(this.r.zone), this.r.name); },
      dChanged: function () {
        var s = this.status, d = this.d;
        if (!s) return false;
        if (!s.enabled) return d.on;
        return !d.on || !!s.error || d.zone !== s.zone_id || d.name.trim().toLowerCase() !== (s.name || "");
      },
      rChanged: function () {
        var s = this.status, r = this.r;
        if (!s) return false;
        var rs = s.remote || {};
        if (!rs.enabled) return r.on;
        return !r.on || !!rs.error || r.zone !== rs.zone_id || r.name.trim().toLowerCase() !== (rs.name || "") ||
          r.gate !== rs.gate || r.auto !== rs.auto || r.session !== (rs.session || "24h") || r.emails.trim().toLowerCase() !== (rs.emails || []).join(", ");
      },
      canApply: function () {
        var s = this.status;
        if (!s || this.busy) return false;
        var typed = !!this.token.trim();
        if (this.d.on && (!this.d.zone || !(s.has_token || typed))) return false;
        if (this.r.on && (!this.r.zone || !this.r.name.trim() || !(s.has_token || typed))) return false;
        return this.dChanged || this.rChanged || (typed && (this.d.on || this.r.on));
      }
    },
    created: function () {
      var vm = this;
      vm.refresh(true);
      vm.timer = setInterval(function () { vm.refresh(false); }, 10000);
    },
    beforeDestroy: function () { clearInterval(this.timer); },
    methods: {
      refresh: function (fill) {
        var vm = this;
        return rpc("get_status").then(function (s) {
          vm.status = s;
          if (!fill) return;
          var rs = s.remote || {};
          vm.d = { on: s.enabled, zone: s.zone_id || "", name: s.name || "" };
          vm.r = { on: rs.enabled, zone: rs.zone_id || "", name: rs.name || "", gate: rs.gate !== false,
            emails: (rs.emails || []).join(", "), auto: rs.auto !== false, session: rs.session || "24h" };
          var zs = [];
          if (s.zone_id) zs.push({ id: s.zone_id, name: s.zone });
          if (rs.zone_id && rs.zone_id !== s.zone_id) zs.push({ id: rs.zone_id, name: rs.zone });
          vm.zones = zs;
          vm.help = !s.has_token;
          if (s.has_token && (s.enabled || rs.enabled)) vm.checkPerms();
        });
      },
      fail: function (text) { this.busy = ""; this.$message.error(text); },
      checkPerms: function () {
        var vm = this;
        return rpc("check_token", { token: vm.token.trim(), zone_id: vm.r.on ? vm.r.zone : vm.d.zone, gate: vm.r.gate }).then(function (c) {
          vm.perm = c.error ? null : c;
          return c;
        }).catch(function () { vm.perm = null; return {}; });
      },
      missingText: function (list) {
        return "The token is missing: " + list.join("; ") + ". Open the token in Cloudflare, add it, then press Update token.";
      },
      loadZones: function () {
        var vm = this;
        vm.busy = "zones";
        rpc("get_zones", { token: vm.token.trim() }).then(function (r) {
          if (r.error) return vm.fail(r.error);
          vm.busy = "";
          vm.zones = r.zones;
          [vm.d, vm.r].forEach(function (f) {
            if (!r.zones.some(function (z) { return z.id === f.zone; }))
              f.zone = r.zones.length === 1 ? r.zones[0].id : "";
          });
          vm.$message.success("Found " + r.zones.length + (r.zones.length === 1 ? " domain" : " domains"));
          vm.checkPerms();
        }).catch(function () { vm.busy = ""; });
      },
      ask: function (text, button, then) {
        var vm = this;
        vm.$alert({
          content: function () { return vm.$createElement("p", text); },
          title: vm.$t("core.caution"), confirmText: button, contentType: "vnode", onConfirm: then
        });
      },
      ddnsValues: function () {
        var d = this.d;
        return { enabled: d.on, token: this.token.trim(), zone_id: d.zone, zone: this.zoneName(d.zone), name: d.name.trim() };
      },
      remoteValues: function () {
        var r = this.r;
        return { enabled: r.on, token: this.token.trim(), zone_id: r.zone, zone: this.zoneName(r.zone), name: r.name.trim(),
          gate: r.gate, emails: r.emails.trim(), auto: r.auto, session: r.session };
      },
      apply: function () {
        var vm = this;
        vm.busy = "apply";
        vm.checkPerms().then(function (c) {
          var lack = (vm.r.on && c.remote ? c.remote.missing : []).concat(vm.d.on && c.ddns ? c.ddns.missing : []);
          lack = lack.filter(function (t, i) { return lack.indexOf(t) === i; });
          if (c.error) return vm.fail(c.error);
          if (lack.length) return vm.fail(vm.missingText(lack));
          vm.stepDdns(function () { vm.stepRemote(function () { vm.finish(); }); });
        });
      },
      stepDdns: function (next) {
        var vm = this;
        if (!vm.dChanged && !(vm.token.trim() && vm.d.on)) return next();
        if (!vm.d.on) return vm.sendDdns(next);
        rpc("check_name", vm.ddnsValues()).then(function (r) {
          if (r.error) return vm.fail(r.error);
          if (!r.current || r.current === r.ip) return vm.sendDdns(next);
          vm.busy = "";
          vm.ask(r.fqdn + " already points to " + r.current + ". Change it to this router" + (r.ip ? " (" + r.ip + ")" : "") + "?",
            "Change it", function () { vm.busy = "apply"; vm.sendDdns(next); });
        }).catch(function () { vm.busy = ""; });
      },
      sendDdns: function (next) {
        var vm = this;
        rpc("apply", vm.ddnsValues()).then(function (r) {
          if (r.has_token === undefined) return vm.fail(r.error);
          vm.status = r;
          if (r.enabled && r.error) return vm.fail(r.error);
          next();
        }).catch(function () { vm.busy = ""; });
      },
      stepRemote: function (next) {
        var vm = this;
        if (!vm.rChanged && !(vm.token.trim() && vm.r.on)) return next();
        rpc("apply_remote", vm.remoteValues()).then(function (r) {
          if (r.has_token === undefined) return vm.fail(r.error);
          vm.status = r;
          next();
        }).catch(function () { vm.busy = ""; });
      },
      finish: function () {
        var vm = this;
        vm.busy = "";
        vm.token = "";
        vm.help = false;
        vm.perm = null;
        vm.refresh(true).then(function () { vm.$message.success(vm.r.on ? "Saved. The remote link is ready when the green banner shows." : "Saved"); });
      },
      forget: function () {
        var vm = this;
        vm.ask("Remove the saved token and turn both features off? Remote access is also removed from Cloudflare. The Dynamic DNS record stays.",
          "Remove", function () {
            vm.busy = "forget";
            rpc("forget").then(function (r) {
              vm.busy = "";
              vm.token = "";
              if (r.problems && r.problems.length) vm.$message.error(r.problems[0]);
              vm.refresh(true);
            }).catch(function () { vm.busy = ""; });
          });
      }
    },
    render: function (h) {
      var vm = this, s = this.status || {}, rs = s.remote || {};
      function row(label, control, cls) {
        return h("li", { class: cls }, [h("div", { class: "cf-label" }, [label]), h("div", { class: "cf-control" }, control)]);
      }
      function b(text) { return h("b", [text]); }
      function note(cls, text) { return h("div", { class: "cf-note " + cls }, [text]); }
      function bind(obj, key) { return { value: obj[key], callback: function (v) { obj[key] = v; } }; }
      function link(text, fn) { return h("span", { class: "cf-link", on: { click: fn } }, [text]); }
      function head(title, desc, obj) {
        return h("div", { class: "cf-head" }, [
          h("div", [h("div", { class: "cf-title" }, [title]), h("div", { class: "cf-desc" }, [desc])]),
          h("gl-switch", { attrs: { size: "small" }, model: bind(obj, "on") })
        ]);
      }
      function zoneSelect(obj) {
        return h("el-select", {
          attrs: { placeholder: vm.zones.length ? "Pick a domain" : "Load domains first", "popper-class": "main-select", "no-data-text": "Load domains first" },
          model: bind(obj, "zone")
        }, vm.zones.map(function (z) { return h("el-option", { key: z.id, attrs: { label: z.name, value: z.id } }); }));
      }
      function card(children) {
        return h("div", { class: "cf-gap" }, [h("gl-card", [h("div", { class: "cf-main" }, children)])]);
      }

      // token
      var tokenArea = [
        h("div", { class: "cf-line" }, [
          h("el-input", {
            attrs: { type: "password", autocomplete: "new-password",
              placeholder: s.has_token ? "Saved. Paste to replace it" : "Paste your token" },
            model: bind(vm, "token")
          }),
          h("gl-button", {
            staticStyle: { margin: "0" },
            attrs: { type: "primary", size: "small", disabled: !!vm.busy || !(s.has_token || vm.token.trim()) },
            on: { click: vm.loadZones }
          }, [vm.busy === "zones" ? "Loading..." : "Load domains"])
        ]),
        h("div", { class: "cf-sub" }, [
          link(vm.help ? "Hide the steps" : "How to get a token", function () { vm.help = !vm.help; }),
          s.has_token ? link("Remove saved token", vm.forget) : null
        ])
      ];
      if (vm.help)
        tokenArea.push(h("ol", { class: "cf-help" }, [
          h("li", ["Open ", h("a", { attrs: { href: TOKEN_URL, target: "_blank", rel: "noopener noreferrer" } }, ["Cloudflare API tokens"]), " and sign in."]),
          h("li", ["Press ", b("Create Token"), ", then ", b("Create Custom Token"), "."]),
          h("li", ["Add the permissions for what you want to turn on:",
            h("ul", [
              h("li", [b("Dynamic DNS"), ": Zone, Zone, Read and Zone, DNS, Edit"]),
              h("li", [b("Remote access"), ": the two above, plus:"]),
              h("li", ["Account, Cloudflare Tunnel, Edit"]),
              h("li", ["Account, Access: Apps and Policies, Edit"]),
              h("li", ["Account, Access: Organizations, Identity Providers, and Groups, Read (for the Cloudflare login)"])
            ])]),
          h("li", ["Under ", b("Account Resources"), " and ", b("Zone Resources"), ", include your account and your domains."]),
          h("li", [b("Continue to summary"), ", then ", b("Create Token"), ". Copy it and paste it above. Cloudflare shows it only once."]),
          h("li", ["Both features together look like this:", h("img", { class: "cf-shot", attrs: { src: SHOT_URL, alt: "Token permissions" } })])
        ]));
      var tokenCard = card([h("ul", { class: "cf-list" }, [row("API token", tokenArea)])]);

      // dynamic dns
      var ddnsBody = [head("Dynamic DNS", "Keeps a name pointed at this router's address", vm.d)];
      if (vm.d.on) {
        if (vm.perm && vm.perm.ddns && vm.perm.ddns.missing.length) ddnsBody.push(note("cf-warn", vm.missingText(vm.perm.ddns.missing)));
        if (s.enabled && s.error) ddnsBody.push(note("cf-warn", s.error));
        else if (s.enabled && s.ip)
          ddnsBody.push(note("cf-ok", s.fqdn + " points to " + s.ip + " (checked " +
            (s.age < 60 ? "just now" : Math.round(s.age / 60) + " min ago") + ")"));
        if (s.behind_nat)
          ddnsBody.push(note("cf-warn", "This router is behind another router. To connect from outside, forward the port on that router too."));
        ddnsBody.push(h("ul", { class: "cf-list" }, [
          row("Domain", [zoneSelect(vm.d)]),
          row("Name", [
            h("el-input", { attrs: { placeholder: "home (empty uses the domain itself)" }, model: bind(vm.d, "name") }),
            vm.dFqdn ? h("div", { class: "cf-sub" }, ["Address: " + vm.dFqdn]) : null
          ])
        ]));
      }

      // remote access
      var remBody = [head("Remote access", "Open this admin page from anywhere", vm.r)];
      if (vm.r.on) {
        if (vm.perm && vm.perm.remote && vm.perm.remote.missing.length) remBody.push(note("cf-warn", vm.missingText(vm.perm.remote.missing)));
        if (!vm.r.gate)
          remBody.push(note("cf-danger", "Not protected. Anyone on the internet can reach your router's login page. Turn on \"Use Cloudflare Access login\"."));
        else if (rs.enabled && rs.gate_ok === false)
          remBody.push(note("cf-danger", "Cloudflare login is not active on " + rs.fqdn + ". Anyone on the internet can reach your router's login page."));
        if (rs.enabled && rs.error) {
          var ztHint = rs.error.indexOf("Zero Trust") >= 0;
          remBody.push(h("div", { class: "cf-note cf-warn" }, [rs.error + " ",
            ztHint ? h("a", { attrs: { href: ZT_URL, target: "_blank", rel: "noopener noreferrer" }, style: { color: "#5272f7" } }, ["Open Zero Trust"]) : null]));
        } else if (rs.enabled && rs.fetching) remBody.push(note("", "Downloading Cloudflare's tunnel program (36 MB). This takes a minute."));
        else if (rs.enabled && rs.ready) remBody.push(h("div", { class: "cf-note " + (vm.r.gate ? "cf-ok" : "cf-warn") }, [
          "Ready. ",
          h("a", { attrs: { href: "https://" + rs.fqdn, target: "_blank", rel: "noopener noreferrer" }, style: { color: "inherit", textDecoration: "underline", fontWeight: "600" } }, ["https://" + rs.fqdn]),
          " is live" + (rs.gate ? " and behind your Cloudflare login." : ".")]));
        else if (rs.enabled && rs.connected && !rs.dns) remBody.push(note("", "Connected. Waiting for " + rs.fqdn + " to spread across the internet. This usually takes under a minute. This turns green when the link is ready."));
        else if (rs.enabled && rs.connected) remBody.push(note("", "Connected. Checking that the Cloudflare login answers..."));
        else if (rs.enabled) remBody.push(note("cf-warn", "Not connected yet."));
        var rows = [
          row("Domain", [zoneSelect(vm.r)]),
          row("Name", [
            h("el-input", { attrs: { placeholder: "router" }, model: bind(vm.r, "name") }),
            vm.rFqdn ? h("div", { class: "cf-sub" }, ["Address: " + vm.rFqdn]) : null
          ])
        ];
        remBody.push(h("ul", { class: "cf-list" }, rows));
        remBody.push(h("div", { class: "cf-sec" }, ["Protect it", h("span", { class: "cf-badge" }, ["Recommended"])]));
        var prot = [row("Use Cloudflare Access login", [h("gl-switch", { attrs: { size: "small" }, model: bind(vm.r, "gate") })], "cf-inline")];
        if (vm.r.gate) {
          prot.push(row("Allowed emails", [
            h("el-input", { attrs: { placeholder: "you@gmail.com" }, model: bind(vm.r, "emails") }),
            h("div", { class: "cf-sub" }, ["Only these emails get in. Separate several with commas. Cloudflare emails each a one-time code."])
          ]));
          prot.push(row("Stay logged in for", [
            h("el-select", { attrs: { "popper-class": "main-select" }, model: bind(vm.r, "session") },
              SESSIONS.map(function (o) { return h("el-option", { key: o[0], attrs: { label: o[1], value: o[0] } }); })),
            h("div", { class: "cf-sub" }, ["After this, Cloudflare asks for the email code again."])
          ]));
          prot.push(row("Skip the router password", [h("gl-switch", { attrs: { size: "small" }, model: bind(vm.r, "auto") })], "cf-inline"));
        }
        remBody.push(h("ul", { class: "cf-list" }, prot));
      }

      return h("div", { staticClass: "cf-wrap" }, [
        h("style", [CSS]),
        h("gl-title", { attrs: { title: "Cloudflare Integration" } }),
        tokenCard,
        card(ddnsBody),
        card(remBody),
        h("div", { class: "cf-btns" }, [
          h("gl-button", { staticClass: "btn-item", attrs: { type: "primary", disabled: !vm.canApply }, on: { click: vm.apply } },
            [vm.busy === "apply" ? "Saving..." : "Apply"])
        ])
      ]);
    }
  };
})()
JS
}

# patch_menu <firmware js> <output>: green dot while it works, orange when not
patch_menu() {
    lua - "$1" "$2" <<'LUA'
local s = assert(io.open(arg[1], "rb")):read("*a")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end
-- the same text in two places (top bar and side menu); an unknown firmware is left alone
local function swap_all(old, new)
    local out, i, n = {}, 1, 0
    while true do
        local a, b = s:find(old, i, true)
        if not a then break end
        out[#out + 1] = s:sub(i, a - 1) .. new
        i, n = b + 1, n + 1
    end
    if n == 0 then return end
    out[#out + 1] = s:sub(i)
    s = table.concat(out)
end
local watch = [==[mixins:[{data:function(){return{cfDot:null}},created:function(){this.cfPoll()},]==]
    .. [==[beforeDestroy:function(){this.cfGone=!0,clearTimeout(this.cfTimer)},methods:{cfPoll:function(){]==]
    .. [==[var v=this,next=function(){v.cfGone||(v.cfTimer=setTimeout(v.cfPoll,15000))};]==]
    .. [==[window.$rpcRequest("call",["sid","cloudflare_ddns","get_status",{}]).then(function(r){]==]
    .. [==[v.cfDot=r.dot==="ok"?"is-active":r.dot==="warn"?"is-connecting":null,next()}).catch(next)}}}],]==]
swap([==[name:"aside-nav",]==], [==[name:"aside-nav",]==] .. watch)
swap([==[...E(c),]==], [==[...E(c),cloudflareddns:this.cfDot,]==])
-- Logout: when this page was opened through Cloudflare, log out of Cloudflare too,
-- or the next refresh signs you straight back in.
swap_all([==[handleLogout(){r.logout().then((t=>{this.$router.push({name:"login"})}))}]==],
    [==[handleLogout(){r.logout().then((t=>{const go=()=>this.$router.push({name:"login"});]==]
    .. [==[fetch("/cdn-cgi/access/get-identity",{credentials:"same-origin"}).then((e=>e.json())).then((e=>{]==]
    .. [==[e&&e.email?window.location.href="/cdn-cgi/access/logout":go()})).catch(go)}))}]==])
assert(io.open(arg[2], "wb")):write(s)
LUA
}

# GL only puts a menu dot on its own services, so teach the menu ours
add_dot() {
    [ -f "$HOME_JS" ] || return 0
    tmp="$(mktemp -d)" || return 1
    gzip -dc "$HOME_JS" >"$tmp/now.js"
    # Already changed once? Start again from the untouched firmware copy.
    if grep -q 'cloudflare_ddns' "$tmp/now.js"; then gzip -dc "/rom$HOME_JS" >"$tmp/old.js"
    else cp "$tmp/now.js" "$tmp/old.js"; fi
    if ! patch_menu "$tmp/old.js" "$tmp/new.js"; then
        echo "This firmware's menu is different, so no green dot was added."
    elif ! cmp -s "$tmp/new.js" "$tmp/now.js"; then
        gzip -9 -c "$tmp/new.js" >"$HOME_JS.tmp" && chmod 644 "$HOME_JS.tmp" && mv "$HOME_JS.tmp" "$HOME_JS"
    fi
    rm -f "$tmp/now.js" "$tmp/old.js" "$tmp/new.js" "$HOME_JS.tmp"
    rmdir "$tmp"
}

stock_installed() {
    for p in $STOCK; do opkg list-installed "$p" | grep -q . && echo "$p"; done
}

remove_stock() {
    [ -x /etc/init.d/gl_ddns ] && { /etc/init.d/gl_ddns stop; /etc/init.d/gl_ddns disable; } >/dev/null 2>&1
    present="$(stock_installed)"
    if [ -n "$present" ]; then
        # other admin pages still read these settings, so keep that file
        [ -f /etc/config/gl_ddns ] && cp /etc/config/gl_ddns /tmp/gl_ddns.keep
        opkg remove $present
        [ -f /tmp/gl_ddns.keep ] && mv /tmp/gl_ddns.keep /etc/config/gl_ddns
        left="$(stock_installed)"
        [ -z "$left" ] || { echo "Could not remove: $left"; return 1; }
        echo "GL's Dynamic DNS removed."
    fi
    # files that an earlier "uninstall" copied back are unknown to opkg
    for p in $STOCK; do
        [ -f "/rom/usr/lib/opkg/info/$p.list" ] || continue
        while read -r f _; do
            case "$f" in /etc/config/*) continue ;; esac
            [ -f "$f" ] && rm -f "$f"
        done <"/rom/usr/lib/opkg/info/$p.list"
    done
    rm -f "$STOCK_MENU"
}

restore_stock() {
    for p in $STOCK; do
        [ -f "/rom/usr/lib/opkg/info/$p.list" ] || continue
        while read -r f _; do
            case "$f" in /etc/config/*) continue ;; esac
            [ -e "/rom$f" ] && mkdir -p "$(dirname "$f")" && cp -a "/rom$f" "$f"
        done <"/rom/usr/lib/opkg/info/$p.list"
    done
    [ -f "/rom$STOCK_MENU" ] && cp "/rom$STOCK_MENU" "$STOCK_MENU"
    [ -x /etc/init.d/gl_ddns ] && /etc/init.d/gl_ddns enable >/dev/null 2>&1
}

# Older versions kept everything in /etc/cloudflare-ddns. Move it all over, settings,
# keys and the tunnel program included. The tunnel stops first, because its files
# are about to move, and starts again at the end of the install.
migrate_dir() {
    [ -d "$OLD_DIR" ] && [ ! -e "$APP_DIR" ] || return 0
    [ -x "$TUNNEL_INIT" ] && "$TUNNEL_INIT" stop >/dev/null 2>&1
    mv "$OLD_DIR" "$APP_DIR" || return 1
    case "$0" in "$OLD_DIR"/*) SELF="$APP_DIR/${0##*/}" ;; esac
    echo "Moved $OLD_DIR to $APP_DIR."
}

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -d /usr/share/oui/menu.d ] ||
        { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    SELF="$0"
    migrate_dir || return 1
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" "$RUN" && chmod 700 "$APP_DIR" || return 1
    [ "$SELF" = "$APP" ] || cp "$SELF" "$APP" || return 1
    [ "$OLD_APP" = "$APP" ] || rm -f "$OLD_APP"

    CHANGED=0
    write_core
    write_door
    write_nginx
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    # the web server only lets plain words through by default; emails need @ and a few more
    put "$VALID" <<'EOF'
return { apply_remote = { emails = "^[%w%.%+@,; _%-]*$" } }
EOF
    if [ "$CHANGED" = 1 ]; then
        # never leave the admin page without its web server over a bad rule
        if ! nginx -t -c /etc/nginx/nginx.conf >/dev/null 2>&1; then
            rm -f "$NGX_CONF"
            echo "The web server did not accept the remote access door, so it was left out."
        fi
        reload_web
    fi

    write_page && gzip -9 -c /tmp/cloudflare-ddns-page.js >"$PAGE.new" && chmod 644 "$PAGE.new" && mv "$PAGE.new" "$PAGE"
    rm -f /tmp/cloudflare-ddns-page.js
    cat >"$MENU" <<'EOF'
{"index":12,"view":"cloudflareddns","title":"Cloudflare Integration","level":2,"parent":"applications","parent_icon":"application","parent_index":55,"show_mode":["router","wds","relay","mesh","ap"]}
EOF

    cat >"$HOTPLUG" <<EOF
# recheck the address whenever a connection comes up
[ "\$ACTION" = ifup ] && (sleep 15; lua $CORE run force) >/dev/null 2>&1 &
EOF
    line="*/5 * * * * lua $CORE run # cloudflare-ddns"
    if ! grep -qF "$line" "$CRON" 2>/dev/null; then
        sed -i '/# cloudflare-ddns$/d' "$CRON" 2>/dev/null
        echo "$line" >>"$CRON"
        /etc/init.d/cron enable
        /etc/init.d/cron restart
    fi

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t cloudflare-ddns\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/cloudflare-ddns" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline. The tunnel program is left out on
    # purpose (it is 36 MB): it is downloaded again when it is missing.
    printf '\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$APP_DIR/config.json" "$APP_DIR/auth" "$TTOKEN" "$APP_DIR/door.json" \
        "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"

    # the tunnel: only when remote access was set up (its key file exists)
    CHANGED=0
    write_tunnel_init
    if [ -s "$TTOKEN" ]; then
        "$TUNNEL_INIT" enable >/dev/null 2>&1
        if [ -x "$BIN" ] && echo "$CF_SHA  $BIN" | sha256sum -c >/dev/null 2>&1; then
            if [ "$CHANGED" = 1 ]; then "$TUNNEL_INIT" restart >/dev/null 2>&1
            elif ! pidof cloudflared >/dev/null 2>&1; then "$TUNNEL_INIT" start >/dev/null 2>&1; fi
        else
            sh -c "sh $APP fetch </dev/null >/dev/null 2>&1 &"
        fi
    fi

    remove_stock
    add_dot
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-integration.sh"
self_update() {
    new="/tmp/cloudflare-integration.sh.new"
    echo "Getting the latest cloudflare-integration.sh from GitHub..."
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
        echo "Cloudflare Integration is ready: Applications > Cloudflare Integration. Reload with Ctrl+F5." ;;
    fetch) fetch_bin ;;
    check)
        left="$(stock_installed)"
        echo "GL Dynamic DNS: ${left:-removed}"
        [ -f "$PAGE" ] && echo "Cloudflare page: installed" || echo "Cloudflare page: not installed"
        [ -f "$CORE" ] && lua -e "local s = dofile('$CORE').get_status()
            print('Dynamic DNS: ' .. (s.enabled and ((s.fqdn or '?') .. '  ' .. (s.error or (s.ip and ('points to ' .. s.ip)) or 'no result yet')) or 'off'))
            local r = s.remote
            if not r.enabled then print('Remote access: off') else
                print('Remote access: ' .. (r.fqdn or '?') .. '  ' .. (r.error or (r.fetching and 'downloading the tunnel program') or (r.ready and 'ready' or (r.connected and (r.dns and 'connected, checking the login' or 'connected, name not visible on the internet yet') or 'not connected'))))
                print('Use Cloudflare Access login: ' .. tostring(r.gate) .. '   Skip the router password: ' .. tostring(r.auto))
                if not r.gate then print('WARNING: not protected, anyone on the internet can reach the router login page.') end
            end" ;;
    uninstall)
        sed -i '/# cloudflare-ddns$/d' "$CRON" 2>/dev/null && /etc/init.d/cron restart
        if [ -f "$CORE" ]; then
            left="$(lua -e "local r = dofile('$CORE').forget() for _, p in ipairs(r.problems or {}) do print(p) end")"
            [ -n "$left" ] && printf 'Could not remove all of remote access from Cloudflare. Delete the tunnel, the login rule and the name by hand there:\n%s\n' "$left"
        fi
        [ -x "$TUNNEL_INIT" ] && { "$TUNNEL_INIT" stop; "$TUNNEL_INIT" disable; } >/dev/null 2>&1
        rm -f "$HOTPLUG" "$PAGE" "$MENU" "$RPC" "$VALID" "$BOOT_LINK" "$INIT" "$KEEP_LIST" "$TUNNEL_INIT" "$NGX_CONF" \
            "$CORE" "$DOORLUA" "$BIN" "$TTOKEN" "$APP_DIR/door.json" "$APP_DIR/config.json" "$APP_DIR/auth" "$APP" "$OLD_APP" /tmp/cloudflare-ddns.json
        rm -rf "$RUN" /tmp/cloudflare-door
        rmdir "$APP_DIR" 2>/dev/null
        rm -rf "$OLD_DIR"
        restore_stock
        [ -f "/rom$HOME_JS" ] && cp "/rom$HOME_JS" "$HOME_JS"
        reload_web
        echo "Removed, and GL's Dynamic DNS is back. Your record in Cloudflare is left as it is." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
