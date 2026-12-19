#!/bin/sh
# GL-MT3000 (firmware 4.x): one page, Applications > Add-ons. Every add-on in this
# folder is a switch: on installs it, off removes it. The router checks GitHub once
# a day and the page shows "update available" with one Update all button.
# The add-ons stay separate scripts; this page only runs them.
#
#   sh addons.sh             install (redone after firmware upgrades)
#   sh addons.sh check       show what is installed and which updates are waiting
#   sh addons.sh uninstall   remove this page (the add-ons it installed stay)
#   sh addons.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/glinet-addons"
APP="$APP_DIR/addons.sh"
CORE="$APP_DIR/addons.lua"
MANIFEST="$APP_DIR/manifest.json"
RUN="/tmp/glinet-addons"
RPC="/usr/lib/oui-httpd/rpc/glinet_addons"       # what the page talks to
PAGE="/www/views/gl-sdk4-ui-addons.common.js.gz"
MENU="/usr/share/oui/menu.d/glinet-addons.json"
INIT="/etc/init.d/glinet-addons"
BOOT_LINK="/etc/rc.d/S99glinet-addons"
KEEP_LIST="/lib/upgrade/keep.d/glinet-addons"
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
-- Add-ons: the admin page talks to this, and cron runs "addons.lua scan" once a day.
local cjson = require "cjson"

local TESTDIR = os.getenv("ADDONS_DIR")            -- tests only: keeps everything in one folder
local DIR = TESTDIR or "/etc/glinet-addons"
local RUN = TESTDIR and (TESTDIR .. "/run") or "/tmp/glinet-addons"
local RAW = os.getenv("ADDONS_RAW") or "https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000"
local CORE = os.getenv("ADDONS_CORE") or (DIR .. "/addons.lua")
local MANIFEST = DIR .. "/manifest.json"
local STATE, JOB, PLAN, LOG = RUN .. "/state.json", RUN .. "/job.json", RUN .. "/plan.json", RUN .. "/job.log"
local CURL = "/usr/bin/curl"
local LUA = "/usr/bin/lua"
local STALE_AFTER = 6 * 3600          -- the page asks for a fresh check when the last one is older
local RETRY_AFTER = 600               -- and not more often than this when GitHub is out of reach

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function okres(r) return r == 0 or r == true end
local function sh(cmd) return okres(os.execute(cmd .. " >/dev/null 2>&1")) end

local function exists(path)
    local f = io.open(path)
    if f then f:close() return true end
    return false
end

local function read_all(path)
    local f = io.open(path)
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function read_json(path)
    local ok, t = pcall(cjson.decode, read_all(path) or "")
    return ok and type(t) == "table" and t or {}
end

local function write_file(path, text)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return false end
    f:write(text)
    f:close()
    return os.rename(tmp, path)
end

local function ensure_dirs() sh("mkdir -p " .. q(DIR) .. " " .. q(RUN)) end

local function lock(name, minutes)
    ensure_dirs()
    local d = RUN .. "/" .. name .. ".lock"
    if sh("mkdir " .. q(d)) then return true end
    -- a lock left behind by a crash does not block for ever
    if sh("find " .. q(d) .. " -maxdepth 0 -mmin +" .. minutes .. " | grep -q .") then
        sh("rmdir " .. q(d))
        return sh("mkdir " .. q(d))
    end
    return false
end
local function unlock(name) sh("rmdir " .. q(RUN .. "/" .. name .. ".lock")) end
local function locked(name) return exists(RUN .. "/" .. name .. ".lock") end

----------------------------------------------------------------------------
-- the list of add-ons (from GitHub, checked before it is trusted)
----------------------------------------------------------------------------
local INSTALL_WORDS = { install = true, button = true, apply = true }

local function clean(it)
    if type(it) ~= "table" then return nil end
    local function str(v, n) return type(v) == "string" and #v <= n and v or nil end
    local id, script, app, title = str(it.id, 60), str(it.script, 80), str(it.app, 200), str(it.title, 80)
    if not (id and script and app and title) then return nil end
    if not (id:match("^[%w%-]+$") and script:match("^[%w%-]+%.sh$") and app:match("^/[%w%-_/%.]+$")) then return nil end
    if app:find("..", 1, true) then return nil end
    if not (app:sub(1, 5) == "/etc/" or (TESTDIR and app:sub(1, #TESTDIR) == TESTDIR)) then return nil end
    local word = it.install or "install"
    if not INSTALL_WORDS[word] then return nil end
    local open = str(it.open, 40)
    if open and not open:match("^[%w%-]+$") then open = nil end
    local options
    if type(it.options) == "table" then
        for _, o in ipairs(it.options) do
            if type(o) == "table" and str(o.id, 40) and str(o.label, 80) and o.id:match("^[%w%-]+$") then
                options = options or {}
                options[#options + 1] = { id = o.id, label = o.label }
            end
        end
    end
    return {
        id = id, title = title, script = script, app = app, install = word, open = open, core = it.core == true,
        desc = str(it.desc, 300) or "", where = str(it.where, 120) or "",
        confirm_on = str(it.confirm_on, 500), confirm_off = str(it.confirm_off, 500),
        options = options, options_title = str(it.options_title, 120),
        icon = (str(it.icon, 30) or ""):match("^[%w%-]+$"),
        option_on = str(it.option_on, 500), option_off = str(it.option_off, 500),
    }
end

local function load_manifest()
    local list = {}
    for _, it in ipairs(read_json(MANIFEST)) do
        local c = clean(it)
        if c then list[#list + 1] = c end
    end
    return list
end

local function find(id)
    for _, it in ipairs(load_manifest()) do
        if it.id == id then return it end
    end
end

----------------------------------------------------------------------------
-- checking GitHub
----------------------------------------------------------------------------
local function download_manifest()
    ensure_dirs()
    local tmp = RUN .. "/manifest.new"
    if not sh(CURL .. " -fsSL --retry 2 --connect-timeout 15 -m 30 -o " .. q(tmp) .. " " .. q(RAW .. "/addons.json")) then
        os.remove(tmp)
        return false
    end
    local ok, t = pcall(cjson.decode, read_all(tmp) or "")
    local good = 0
    if ok and type(t) == "table" then
        for _, it in ipairs(t) do if clean(it) then good = good + 1 end end
    end
    if good == 0 then os.remove(tmp) return false end
    if not sh("cmp -s " .. q(tmp) .. " " .. q(MANIFEST)) then   -- write flash only when it changed
        sh("cp " .. q(tmp) .. " " .. q(MANIFEST) .. ".tmp && mv " .. q(MANIFEST) .. ".tmp " .. q(MANIFEST))
    end
    os.remove(tmp)
    return true
end

-- a script from GitHub, only kept if it came down whole
local function fetch_script(it, dir)
    sh("mkdir -p " .. q(dir))
    local path = dir .. "/" .. it.script
    if not sh(CURL .. " -fsSL --retry 2 --connect-timeout 15 -m 120 -o " .. q(path) .. " " .. q(RAW .. "/" .. it.script)) then
        os.remove(path)
        return nil
    end
    if not sh("head -n 1 " .. q(path) .. " | grep -q '^#!/bin/sh' && tail -n 1 " .. q(path) .. " | grep -q '^esac' && sh -n " .. q(path)) then
        os.remove(path)
        return nil
    end
    return path
end

local function scan(manifest_only)
    if not lock("scan", 10) then return end
    local old = read_json(STATE)
    old.tried = os.time()
    write_file(STATE, cjson.encode(old))
    local got = download_manifest()
    local err = (not got) and "Could not reach GitHub. Showing the last list." or nil
    if manifest_only then
        old.error = err
        write_file(STATE, cjson.encode(old))
        unlock("scan")
        return
    end
    local items, any_ok = {}, got
    for _, it in ipairs(load_manifest()) do
        if exists(it.app) then
            local path = fetch_script(it, RUN .. "/new")
            if path then
                items[it.id] = { update = not sh("cmp -s " .. q(path) .. " " .. q(it.app)) }
                any_ok = true
            else
                items[it.id] = (old.items or {})[it.id] or {}
                err = err or "Could not check every add-on. Try again later."
            end
        end
    end
    sh("rm -rf " .. q(RUN .. "/new"))
    write_file(STATE, cjson.encode({
        checked = any_ok and os.time() or old.checked, tried = os.time(), error = err, items = items,
    }))
    unlock("scan")
end

local function start_background(arg1)
    sh("sh -c " .. q(LUA .. " " .. q(CORE) .. " " .. arg1 .. " </dev/null >/dev/null 2>&1 &"))
end

----------------------------------------------------------------------------
-- doing the work: one add-on at a time, in the background
----------------------------------------------------------------------------
local function tail_of_log()
    local out = {}
    for line in (read_all(LOG) or ""):gmatch("[^\n]+") do out[#out + 1] = line end
    local last = {}
    for i = math.max(1, #out - 2), #out do last[#last + 1] = out[i] end
    return table.concat(last, " "):sub(1, 300)
end

-- true, or false and what went wrong
local function run_step(it, kind, opt, value)
    local cmd
    if kind == "install" then
        local path = fetch_script(it, RUN .. "/dl")
        if not path then return false, "Could not download it. Check the internet connection." end
        cmd = "sh " .. q(path) .. " " .. it.install
    else
        -- run a copy, because removing or updating replaces the script that is running
        local copy = RUN .. "/run-" .. it.script
        sh("cp " .. q(it.app) .. " " .. q(copy))
        local what = kind == "update" and "--update" or kind == "set" and ("set " .. q(opt) .. " " .. q(value)) or "uninstall"
        cmd = "sh " .. q(copy) .. " " .. what
    end
    local rc = os.execute("timeout 900 " .. cmd .. " >>" .. q(LOG) .. " 2>&1 </dev/null")
    if not okres(rc) then
        local why = tail_of_log()
        return false, "it stopped with an error." .. (why ~= "" and (" " .. why) or "")
    end
    if kind == "install" and not exists(it.app) then return false, "it did not finish installing." end
    if kind == "uninstall" and exists(it.app) then return false, "it is still installed." end
    return true
end

local VERB = { install = "Installing", uninstall = "Removing", update = "Updating", set = "Changing" }
local DONE = { install = "is installed.", uninstall = "is removed.", update = "is up to date.", set = "is changed." }

local function job()
    local plan = read_json(PLAN)
    local steps = plan.steps or {}
    local pid = tonumber((read_all("/proc/self/stat") or ""):match("^(%d+)"))
    local j = { state = "running", pid = pid, total = #steps, step = 0, started = os.time(), failures = {} }
    local function save() write_file(JOB, cjson.encode(j)) end
    save()
    os.remove(LOG)
    local done_titles = {}
    for i, stp in ipairs(steps) do
        local it = find(stp.id)
        j.step = i
        j.label = (VERB[stp.kind] or "Working on") .. " " .. (it and it.title or stp.id) .. "..."
        save()
        if it then
            local ok, why = run_step(it, stp.kind, stp.opt, stp.value)
            if ok then done_titles[#done_titles + 1] = it.title
            else j.failures[#j.failures + 1] = it.title .. ": " .. why end
        end
    end
    sh("rm -rf " .. q(RUN .. "/dl") .. "; rm -f " .. RUN .. "/run-*.sh")
    j.finished = os.time()
    if #j.failures == 0 then
        j.state = "ok"
        if #steps == 1 then
            local it = find(steps[1].id)
            j.message = (it and it.title or "It") .. " " .. DONE[steps[1].kind] .. (steps[1].kind == "update" and "" or " Reload the admin page (Ctrl+F5) to see the change.")
        else
            j.message = "Done. " .. #steps .. " add-ons updated. Reload the admin page (Ctrl+F5)."
        end
    else
        j.state = "error"
        j.message = table.concat(j.failures, "  ")
    end
    save()
    unlock("job")
    scan(false)
end

-- an add-on with options says which are picked: "name on" or "name off" per line
local function picks(it)
    if not it.options then return nil end
    local p = io.popen("timeout 10 sh " .. q(it.app) .. " list 2>/dev/null")
    local text = p and p:read("*a") or ""
    if p then p:close() end
    local on = {}
    for name, v in text:gmatch("(%S+) (%S+)") do on[name] = (v == "on") end
    local out = {}
    for _, o in ipairs(it.options) do out[#out + 1] = { id = o.id, label = o.label, on = on[o.id] == true } end
    return out
end

local function alive(pid) return type(pid) == "number" and exists("/proc/" .. pid) end

local function start_job(steps)
    if not lock("job", 60) then
        local j = read_json(JOB)
        if j.state == "running" and alive(j.pid) then return { error = "Another change is still running." } end
        unlock("job")
        if not lock("job", 60) then return { error = "Another change is still running." } end
    end
    write_file(PLAN, cjson.encode({ steps = steps }))
    write_file(JOB, cjson.encode({ state = "running", total = #steps, step = 0, started = os.time(), label = "Starting..." }))
    start_background("job")
    return nil
end

----------------------------------------------------------------------------
-- what the page calls
----------------------------------------------------------------------------
local M = {}

function M.get_status()
    ensure_dirs()
    local st = read_json(STATE)
    local now = os.time()
    local j = read_json(JOB)
    if j.state == "running" and j.pid and not alive(j.pid) then
        j.state, j.message, j.finished = "error", "The change was interrupted.", now
        write_file(JOB, cjson.encode(j))
        unlock("job")
    end
    local scanning = locked("scan")
    -- the daily cron does the regular check; this covers a router that was off at that time
    if not scanning and j.state ~= "running"
        and now - (st.checked or 0) > STALE_AFTER and now - (st.tried or 0) > RETRY_AFTER then
        start_background("scan")
        scanning = true
    end
    local items, updates = {}, 0
    for _, it in ipairs(load_manifest()) do
        local installed = exists(it.app)
        local update = installed and ((st.items or {})[it.id] or {}).update == true
        if update then updates = updates + 1 end
        items[#items + 1] = {
            id = it.id, title = it.title, desc = it.desc, where = it.where, open = it.open, core = it.core, icon = it.icon,
            installed = installed, update = update, confirm_on = it.confirm_on, confirm_off = it.confirm_off,
            options = installed and picks(it) or nil, options_title = it.options_title,
            option_on = it.option_on, option_off = it.option_off,
        }
    end
    local job_out
    if j.state then
        job_out = { state = j.state, step = j.step, total = j.total, label = j.label, message = j.message,
            age = j.finished and (now - j.finished) or nil }
    end
    return {
        items = items, updates = updates, scanning = scanning,
        checked_ago = st.checked and (now - st.checked) or nil, error = st.error, job = job_out,
    }
end

function M.scan()
    ensure_dirs()
    if not locked("scan") then start_background("scan") end
    local s = M.get_status()
    s.scanning = true
    return s
end

function M.act(args)
    local it = find(tostring(args.id or ""))
    if not it then return { error = "That add-on is not in the list." } end
    local kind, installed = args.action, exists(it.app)
    if kind == "install" then
        if it.core or installed then return { error = "It is already installed." } end
    elseif kind == "uninstall" then
        if it.core then return { error = "This page cannot remove itself." } end
        if not installed then return { error = "It is not installed." } end
    elseif kind == "update" then
        if not installed then return { error = "It is not installed." } end
    else
        return { error = "Unknown action." }
    end
    local err = start_job({ { id = it.id, kind = kind } })
    if err then return err end
    return M.get_status()
end

function M.option(args)
    local it = find(tostring(args.id or ""))
    if not it or not it.options then return { error = "That add-on has no options." } end
    if not exists(it.app) then return { error = "It is not installed." } end
    local value = args.value
    if value ~= "on" and value ~= "off" then return { error = "Unknown value." } end
    local known
    for _, o in ipairs(it.options) do if o.id == args.option then known = true end end
    if not known then return { error = "Unknown option." } end
    local err = start_job({ { id = it.id, kind = "set", opt = args.option, value = value } })
    if err then return err end
    return M.get_status()
end

function M.update_all()
    local st = read_json(STATE)
    local steps, last = {}, nil
    for _, it in ipairs(load_manifest()) do
        if exists(it.app) and ((st.items or {})[it.id] or {}).update == true then
            local step = { id = it.id, kind = "update" }
            if it.core then last = step else steps[#steps + 1] = step end   -- this page goes last
        end
    end
    if last then steps[#steps + 1] = last end
    if #steps == 0 then return { error = "Everything is up to date." } end
    local err = start_job(steps)
    if err then return err end
    return M.get_status()
end

if not ngx and arg then
    if arg[1] == "scan" then scan(false)
    elseif arg[1] == "manifest" then scan(true)
    elseif arg[1] == "job" then job() end
end

return M
LUA
}

write_page() {
    cat >/tmp/glinet-addons-page.js <<'JS'
(function () {
  "use strict";
  var CSS = [
    ".ao-wrap{padding:20px 0}.ao-main{max-width:760px;color:var(--text-weak)}.ao-gap{margin-bottom:16px}",
    ".ao-note{padding:12px 15px;border-radius:4px;margin:10px 15px;line-height:1.5;background:rgba(82,114,247,.09)}",
    ".ao-ok{background:rgba(0,200,180,.1);color:#00a896}",
    ".ao-warn{background:rgba(245,166,35,.13);color:#b87408}",
    ".ao-bad{background:rgba(224,52,52,.12);color:#d12b2b}",
    ".ao-top{display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap;padding:6px 15px}",
    ".ao-head{font-size:16px;font-weight:600;color:var(--text-main)}.ao-sub{font-size:12px;margin-top:2px}",
    ".ao-btns{display:flex;gap:14px;align-items:center}",
    ".ao-list{list-style:none;margin:0;padding:0}",
    ".ao-list>li:first-child{border-top:0}",
    ".ao-left{display:flex;gap:12px;align-items:flex-start;flex:1 1 0;min-width:0}",
    ".ao-ico{flex:none;width:36px;height:36px;border-radius:8px;display:flex;align-items:center;justify-content:center;background:rgba(82,114,247,.14);color:#5272f7}",
    ".ao-brand{background:#fff}",
    ".ao-opts{flex-basis:100%;margin-top:4px;padding:8px 12px;border-radius:4px;background:rgba(127,127,127,.08)}",
    ".ao-optt{font-size:12px;margin-bottom:4px;opacity:.8}",
    ".ao-opt{display:flex;justify-content:space-between;align-items:center;padding:6px 0;color:var(--text-main)}",
    ".ao-list>li{flex-wrap:wrap;display:flex;justify-content:space-between;align-items:center;gap:16px;padding:12px 15px;border-top:1px solid var(--divider)}",
    ".ao-name{font-weight:600;color:var(--text-main)}.ao-desc{margin-top:2px;line-height:1.4}",
    ".ao-where{font-size:12px;margin-top:2px;opacity:.8}",
    ".ao-badge{margin-left:8px;font-size:11px;font-weight:600;padding:1px 8px;border-radius:4px;background:rgba(245,166,35,.15);color:#b87408}",
    ".ao-act{display:flex;align-items:center;gap:14px;flex:none}",
    ".ao-link{color:#5272f7;cursor:pointer;font-size:13px;white-space:nowrap}",
    ".ao-link.ao-off{opacity:.45;pointer-events:none}",
    ".ao-fixed{font-size:12px;white-space:nowrap}",
    "@media(max-width:600px){.ao-list>li{align-items:flex-start}.ao-act{flex-direction:column;align-items:flex-end;gap:8px}}"
  ].join("");

  // Brand logos are from the Simple Icons collection (simpleicons.org); each is the product's own mark.
  var BRAND = {
    tailscale: { c: "#000000", d: "M24 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-9 9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm0-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm6-6a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM3 24a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zm18 .5a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm9-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-3 2.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 3a3 3 0 1 1-6 0 3 3 0 0 1 6 0zM3 5.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5z" },
    adguard: { c: "#68BC71", d: "M12 0C8.249 0 3.725.861 0 2.755 0 6.845-.051 17.037 12 24 24.051 17.037 24 6.845 24 2.755 20.275.861 15.751 0 12 0zm-.106 15.429L6.857 9.612c.331-.239 1.75-1.143 2.794.042l2.187 2.588c.009-.001 5.801-5.948 5.815-5.938.246-.22.694-.503 1.204-.101l-6.963 9.226z" },
    cloudflare: { c: "#F38020", d: "M16.5088 16.8447c.1475-.5068.0908-.9707-.1553-1.3154-.2246-.3164-.6045-.499-1.0615-.5205l-8.6592-.1123a.1559.1559 0 0 1-.1333-.0713c-.0283-.042-.0351-.0986-.021-.1553.0278-.084.1123-.1484.2036-.1562l8.7359-.1123c1.0351-.0489 2.1601-.8868 2.5537-1.9136l.499-1.3013c.0215-.0561.0293-.1128.0147-.168-.5625-2.5463-2.835-4.4453-5.5499-4.4453-2.5039 0-4.6284 1.6177-5.3876 3.8614-.4927-.3658-1.1187-.5625-1.794-.499-1.2026.119-2.1665 1.083-2.2861 2.2856-.0283.31-.0069.6128.0635.894C1.5683 13.171 0 14.7754 0 16.752c0 .1748.0142.3515.0352.5273.0141.083.0844.1475.1689.1475h15.9814c.0909 0 .1758-.0645.2032-.1553l.12-.4268zm2.7568-5.5634c-.0771 0-.1611 0-.2383.0112-.0566 0-.1054.0415-.127.0976l-.3378 1.1744c-.1475.5068-.0918.9707.1543 1.3164.2256.3164.6055.498 1.0625.5195l1.8437.1133c.0557 0 .1055.0263.1329.0703.0283.043.0351.1074.0214.1562-.0283.084-.1132.1485-.204.1553l-1.921.1123c-1.041.0488-2.1582.8867-2.5527 1.914l-.1406.3585c-.0283.0713.0215.1416.0986.1416h6.5977c.0771 0 .1474-.0489.169-.126.1122-.4082.1757-.837.1757-1.2803 0-2.6025-2.125-4.727-4.7344-4.727" },
    speedtest: { c: "#141526", d: "M11.628 16.186l-2.047-2.14 6.791-5.953 1.21 1.302zm8.837 6.047c2.14-2.14 3.535-5.117 3.535-8.466 0-6.604-5.395-12-12-12s-12 5.396-12 12c0 3.35 1.302 6.326 3.535 8.466l1.674-1.675c-1.767-1.767-2.79-4.093-2.79-6.79A9.568 9.568 0 0 1 12 4.185a9.568 9.568 0 0 1 9.581 9.581c0 2.605-1.116 5.024-2.79 6.791Z" }
  };
  var LINE = {
    terminal: '<polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/>',
    pulse: '<polyline points="3 12 7 12 10 4 14 20 17 12 21 12"/>',
    chart: '<path d="M3 3v18h18"/><polyline points="7 15 11 10 14 13 20 6"/>',
    network: '<rect x="8.2" y="1.2" width="7.6" height="7.6" rx="1.2"/><path d="M12 8.8v3.2M1 12h22M5 12v3.4M19 12v3.4"/><rect x="1.2" y="15.4" width="7.6" height="7.4" rx="1.2"/><rect x="15.2" y="15.4" width="7.6" height="7.4" rx="1.2"/>',
    chip: '<rect x="6" y="6" width="12" height="12" rx="2"/><path d="M9 2v4M15 2v4M9 18v4M15 18v4M2 9h4M2 15h4M18 9h4M18 15h4"/>',
    theme: '<circle cx="12" cy="12" r="9"/><path d="M12 3a9 9 0 0 1 0 18z" fill="currentColor"/>',
    scissors: '<circle cx="6" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><path d="M8.1 8.1 20 20M8.1 15.9 20 4"/>',
    grid: '<rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/>'
  };
  function icon(h, name) {
    var b = BRAND[name];
    if (b) return h("span", { class: "ao-ico ao-brand" }, [h("svg", {
      attrs: { viewBox: "0 0 24 24", width: 22, height: 22 },
      domProps: { innerHTML: '<path fill="' + b.c + '" d="' + b.d + '"/>' }
    })]);
    return h("span", { class: "ao-ico" }, [h("svg", {
      attrs: { viewBox: "0 0 24 24", width: 20, height: 20, fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round", "stroke-linejoin": "round" },
      domProps: { innerHTML: LINE[name] || LINE.grid }
    })]);
  }

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "glinet_addons", method, args || {}]);
  }
  function when(sec) {
    var d = new Date(Date.now() - sec * 1000);
    return d.toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
  }
  function ago(sec) {
    if (sec < 90) return "just now";
    if (sec < 5400) return Math.round(sec / 60) + " min ago";
    if (sec < 129600) return Math.round(sec / 3600) + " hours ago";
    return Math.round(sec / 86400) + " days ago";
  }

  return {
    name: "addons",
    data: function () { return { s: null }; },
    computed: {
      busy: function () { return !!(this.s && this.s.job && this.s.job.state === "running"); }
    },
    created: function () { this.dead = false; this.tick(); },
    beforeDestroy: function () { this.dead = true; clearTimeout(this.timer); },
    methods: {
      tick: function () {
        var vm = this;
        clearTimeout(vm.timer);
        rpc("get_status").then(function (r) { if (!r.error) vm.s = r; }).catch(function () {}).then(function () {
          if (vm.dead) return;
          var fast = vm.s && (vm.busy || vm.s.scanning);
          vm.timer = setTimeout(function () { vm.tick(); }, fast ? 1500 : 10000);
        });
      },
      take: function (r) {
        if (r.error) { this.$message.error(r.error); return; }
        this.s = r;
        this.tick();
      },
      ask: function (text, button, then) {
        var vm = this;
        vm.$alert({
          content: function () { return vm.$createElement("p", text); },
          title: vm.$t("core.caution"), confirmText: button, contentType: "vnode", onConfirm: then
        });
      },
      act: function (id, action) {
        var vm = this;
        rpc("act", { id: id, action: action }).then(function (r) { vm.take(r); }).catch(function () {});
      },
      toggle: function (it, on) {
        var vm = this;
        if (vm.busy) return;
        var text = on ? it.confirm_on : (it.confirm_off || "Remove " + it.title + " from the router?");
        var go = function () { vm.act(it.id, on ? "install" : "uninstall"); };
        if (text) vm.ask(text, on ? "Install" : "Remove", go); else go();
      },
      updateAll: function () {
        var vm = this;
        if (vm.busy) return;
        rpc("update_all").then(function (r) { vm.take(r); }).catch(function () {});
      },
      check: function () {
        var vm = this;
        rpc("scan").then(function (r) { vm.take(r); }).catch(function () {});
      },
      pick: function (it, o, on) {
        var vm = this;
        if (vm.busy) return;
        var text = (on ? it.option_on : it.option_off) || "";
        text = text.replace("{label}", o.label);
        var go = function () {
          rpc("option", { id: it.id, option: o.id, value: on ? "on" : "off" }).then(function (r) { vm.take(r); }).catch(function () {});
        };
        if (text) vm.ask(text, on ? "Remove" : "Put back", go); else go();
      },
      open: function (it) {
        this.$router.push({ name: it.open });
      }
    },
    render: function (h) {
      var vm = this, s = this.s;
      function note(cls, text) { return h("div", { class: "ao-note " + cls }, [text]); }
      function card(children) {
        return h("div", { class: "ao-gap" }, [h("gl-card", [h("div", { class: "ao-main" }, children)])]);
      }
      var out = [h("style", [CSS]), h("gl-title", { attrs: { title: "Add-ons" } })];
      if (!s) {
        out.push(card([note("", "Loading...")]));
        return h("div", { staticClass: "ao-wrap" }, out);
      }

      var job = s.job;
      var top = [h("div", { class: "ao-top" }, [
        h("div", [
          h("div", { class: "ao-head" }, ["Updates"]),
          h("div", { class: "ao-sub" }, [s.scanning ? "Checking GitHub..." :
            (s.checked_ago === undefined || s.checked_ago === null ? "Not checked yet" : "Last checked " + when(s.checked_ago) + " (" + ago(s.checked_ago) + ")")])
        ]),
        h("div", { class: "ao-btns" }, [
          h("span", { class: "ao-link" + (vm.busy || s.scanning ? " ao-off" : ""), on: { click: vm.check } }, ["Check now"]),
          s.updates ? h("gl-button", {
            staticStyle: { margin: "0" },
            attrs: { type: "primary", size: "small", disabled: vm.busy },
            on: { click: vm.updateAll }
          }, ["Update all (" + s.updates + ")"]) : null
        ])
      ])];
      if (vm.busy) top.push(note("", (job.label || "Working...") + (job.total > 1 ? " (" + job.step + " of " + job.total + ")" : "")));
      else if (job && job.state === "ok" && job.age < 180)
        top.push(note("ao-ok", job.message + (s.checked_ago === undefined || s.checked_ago === null ? "" : " Last checked " + when(s.checked_ago) + ".")));
      else if (job && job.state === "error" && job.age < 600) top.push(note("ao-bad", job.message));
      if (!vm.busy && s.error) top.push(note("ao-warn", s.error));
      if (!vm.busy && s.updates) top.push(note("ao-warn", s.updates === 1 ? "1 update is available." : s.updates + " updates are available."));
      out.push(card(top));

      var rows = s.items.filter(function (it) { return !it.core; }).map(function (it) {
        var title = [h("span", { class: "ao-name" }, [it.title])];
        if (it.update) title.push(h("span", { class: "ao-badge" }, ["Update available"]));
        var act = [];
        if (it.installed && it.open)
          act.push(h("span", { class: "ao-link" + (vm.busy ? " ao-off" : ""), on: { click: function () { vm.open(it); } } }, ["Open"]));
        if (it.installed && it.update)
          act.push(h("span", { class: "ao-link" + (vm.busy ? " ao-off" : ""), on: { click: function () { if (!vm.busy) vm.act(it.id, "update"); } } }, ["Update"]));
        if (it.core) act.push(h("span", { class: "ao-fixed" }, ["Always on"]));
        else act.push(h("gl-switch", {
          attrs: { size: "small", disabled: vm.busy },
          model: { value: it.installed, callback: function (on) { vm.toggle(it, on); } }
        }));
        var opts = null;
        if (it.installed && it.options) {
          opts = h("div", { class: "ao-opts" }, [
            h("div", { class: "ao-optt" }, [it.options_title || "Options"])
          ].concat(it.options.map(function (o) {
            return h("div", { class: "ao-opt", key: o.id }, [
              h("span", [o.label]),
              h("gl-switch", {
                attrs: { size: "small", disabled: vm.busy },
                model: { value: o.on, callback: function (on) { vm.pick(it, o, on); } }
              })
            ]);
          })));
        }
        return h("li", { key: it.id }, [
          h("div", { class: "ao-left" }, [
            icon(h, it.icon),
            h("div", [
              h("div", title),
              h("div", { class: "ao-desc" }, [it.desc]),
              it.where ? h("div", { class: "ao-where" }, ["Where: " + it.where]) : null
            ])
          ]),
          h("div", { class: "ao-act" }, act),
          opts
        ]);
      });
      out.push(card([h("ul", { class: "ao-list" }, rows)]));
      return h("div", { staticClass: "ao-wrap" }, out);
    }
  };
})()
JS
}

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -d /usr/share/oui/menu.d ] ||
        { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" "$RUN" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    CHANGED=0
    write_core
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    [ "$CHANGED" = 1 ] && reload_web

    write_page && gzip -9 -c /tmp/glinet-addons-page.js >"$PAGE.new" && chmod 644 "$PAGE.new" && mv "$PAGE.new" "$PAGE"
    rm -f /tmp/glinet-addons-page.js
    cat >"$MENU" <<'EOF'
{"index":10,"view":"addons","title":"Add-ons","level":2,"parent":"applications","parent_icon":"application","parent_index":55,"show_mode":["router","wds","relay","mesh","ap"]}
EOF

    line="17 4 * * * lua $CORE scan # glinet-addons"
    if ! grep -qF "$line" "$CRON" 2>/dev/null; then
        sed -i '/# glinet-addons$/d' "$CRON" 2>/dev/null
        echo "$line" >>"$CRON"
        /etc/init.d/cron enable
        /etc/init.d/cron restart
    fi

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t glinet-addons\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/glinet-addons" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$MANIFEST" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"

    # the list of add-ons now (quick), the update check in the background
    lua "$CORE" manifest
    sh -c "lua $CORE scan </dev/null >/dev/null 2>&1 &"
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/addons.sh"
self_update() {
    new="/tmp/addons.sh.new"
    echo "Getting the latest addons.sh from GitHub..."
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
        echo "Add-ons is ready: Applications > Add-ons. Reload with Ctrl+F5." ;;
    check)
        [ -f "$PAGE" ] && echo "Add-ons page: installed" || echo "Add-ons page: not installed"
        [ -f "$CORE" ] && lua -e "local s = dofile('$CORE').get_status()
            for _, it in ipairs(s.items) do
                print(string.format('%-34s %s%s', it.title, it.installed and 'installed' or '-', it.update and '   UPDATE AVAILABLE' or ''))
            end
            print(s.updates .. ' update(s) waiting. ' .. (s.error or ''))" ;;
    uninstall)
        sed -i '/# glinet-addons$/d' "$CRON" 2>/dev/null && /etc/init.d/cron restart
        rm -f "$PAGE" "$MENU" "$RPC" "$BOOT_LINK" "$INIT" "$KEEP_LIST" "$CORE" "$MANIFEST" "$APP"
        rm -rf "$RUN"
        rmdir "$APP_DIR" 2>/dev/null
        reload_web
        echo "Removed. The add-ons it installed are still installed." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
