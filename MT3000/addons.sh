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
    ".ao-img{width:22px;height:22px;object-fit:contain}",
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

  // Product logos from the selfh.st icon collection (selfh.st/icons), embedded so the page needs nothing from the internet.
  // "light" is the light-coloured logo for a dark theme, "dark" the dark logo for a light theme.
  var BRAND = {
    tailscale: {
      light: "data:image/webp;base64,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",
      dark: "data:image/webp;base64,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"
    },
    adguard: {
      light: "data:image/webp;base64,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",
      dark: "data:image/webp;base64,UklGRrYKAABXRUJQVlA4TKoKAAAv/8F/EB8QEQIBwogTvToDD56jbXMjy7Ytd2SNgFmhkb3JogEBJoEICREmpxpQiACIULQ9OSuqwUSKgEkEQKN4i2GaRZQl4GY5IuDu3/f9k89pEf2HKNlW0OaQjKXv8qqIF7B/4Fil/dYrr7wSrsrjKXzLO0vlq394JSSUV374xAjtbz4IyeXV73sL+i1klfGHT0z8ZPaH9vInwA+yaV7+NMDKm9+WbPVBgJYf6TX69W4rUKPPqOUMhPJDrySL5ASm1FG9tCMzqvpNIJbvS/B+oJYfCeR//JI/nv19dBvTn/bTIFDe9OSvxsf4N4TOE786H/ofspks4WvNf94OYuUH+Hk+yJUvgHlu02M8YCf6x6/g5wn1D6r4HyW7WHJ8BsEE8AyKCaAiVQ1QZFfzUhAvz4Idx6L7nIN86XB/S/hPAX6n/6vs31n+1V/DVbGasN2sMPpU/hbMlC+mzjfBUDmk/W5FoL0ReCuYKseMNnaaENrI7QNS2xhucrZHFz8aP6wW6XImHHvTT7vZZNy1PKOlSjpaM7+kozH33znaPVwdDR+ujrYPc7gohpN8aJvb//+B/XXf/wNmsk35nwDubXPz7wAG2xT/CaS1jf9XAGcb908Bm2XGfw+yivPKlkVvgC+45zbTdM65JZsHaQ4uc2F1d4H8uHZnwxwvOOVy0q7nDuzmAvl6G+zSXDAZprpgzmaR3lVkX1ctzugulfmoR9otmw+1XSd3X3krzuGyZT6zbsTnK0OlTXepPNnleMkGQDzShlyUX7x7gDKU0vSX9dku9ZUSwL0qJcD1Q7h5yqAdaRET46AdGSBoR2YI2pEFQasagSiDv0A64jZI54hGMMrgLpCOTBg2zSUvRjkKM15FTmZprlhBC3PRHQ/kke6vEI5MIB6EI3Mud1eDUziyZJ+eLtW10iyHayWIRXPHg5nRa1k6d9USxYeKOx5Uh95eMstG3Dn/8ZDFXS86rNK765YoJjlqmDKUqpTXrg/jXnDJC/PTm0sGwQhsPi9EqXeUOFQjA45WL4KzE3+FamQB9pBaZEeJ9GexCPBqRlH8jhLIigRzMTg37zVpdpRIHtSWvLjV7N3OKUpRIAdzs4NkpMUOEcnIc1CHWiQjMwjBhd8B2peVIqPf8RIQegu/DqoMpSLHawYs95g7+m3/zQ8QEWxX3kA7aXzy9GaegZEFY5FIxssO/SpuJnFnLC1wPL2V7yTYpYQH8ibsDMu9nsTiNsBwRk1RHqscHY7O7TChIm+hWfNv524XgSInCD2O0e1yAvXPiuYh30xRVQ9W3jnYbSr2aTEdOcCWKDsuiVDv3VJIZMZQw6hjLJDIAudDxPiE9Kl34I3E7e61ICazvTEF6Z8NQ7XHlC2JCLescYx9kVHiqFDCau8y8NwHCWHh0Ov4m/2xBBVOAHc+XZM/nGA+CRI2e2wgPJCb2GHLjrQBj9sgE0/2mq6AK0cHpIkKs91pxgGc+CHCDq/sI2CFbfbYWHEAu6pECA9JxowcTEvAOt8pOQJ+jVxD6WK8lbs0pjAHsDB3EYOiioKdejNH5goEea+qfKHHu34oY7CF/f5NQRJ5VrhrvzpRCV7NY51vyurEt2B4MIdcod8dExzchhau8WFBaDk6ME2msN5XkljhwozIczD6hI6krv38bo/AuINTZgl7l+j64LUUYJeWNU6aNCXaST/Mp8vqp8qluD68H2f4czLHLDRp0YE2kgnk06nXN6aeP3gpd48/0W03kqoE72UG/EBdU2/hCUcRo0UYVYawoCiDxxPSB+oYOX0abiMKuzQl6jGO+RVt7XfcZcbRx3kIgTb1HjjKuzgnnnD0Sa4P60S0YfhEYZemxLhIwsTDmnpvXcT1wdMOesQeE4VlWkvYQxQ5ZZrQc1w/lHEGgle8lfT6AshNCixhHRsK2GknOoxZwjLSEmv7CcZPmno9STm6FBhr5Xhk4fIAOVufYBV1rCPgto8/6SLCc0+HIqtlk8JCcKv2aYSlrFP4MDCEschzAW778VHEmHrr2JkTbB//0MaFVawlwfbxc+ZN9FSLmJJgu/hRe4yd6h8dy/WDT4LyvH45duPIuI3hl8+4iOtDbTeJldJhNGWfxonywLBcP9wR+62OwFPWRLoM2kBnZoxYmjJUzBMv0pkDxXYZvlFmK5md1waCMM31me6BsgwJZeA+uLvwXH/k3rmDgrLnjtxKwPVDwz31RkFZc29dL+D6oSI7pxdoWZIfnZLv+uGGzG2ekjx3oOj4rh/YK4eR33KkTx0FXdlnTJ1E4XNYmnQWom3NgWF7xLPv6S0r+tJt9BlK9tJpIL402yi2x3x6qpxFB3vvtNEG7gTGZbDChGRlr7B181zXv8uC9uSAlU0OH8I4pro+fN5m2mfDVVY53LNmzjnQbIfoH56pDEUOjmXdK9N2aA9QzVSOeTxwvGMIcNtRMJ7RE5VNHh9yBu9Ctx1OF1b7Srzt5KWiCDd2LtIj1POUwTuNVMHvuj7bdhIsDP764y0wfS4nxvA9CdgO5xluaC3rXGaCfbdBIhdlEHuWssxlIFzAjKbIpSUMoIVgOyrG05GUo8tmhV9Bu4nkorhIwXH9Jp8ZLpwIuXRS1Rxlmc8An0HOMrkoNnq56JDKBb+QA8P1RwfgATyGp4DPpZSqYbh+g2AGC0+EXIBU4EG8auXCG2n5qCTkkkp1fHR9Qi6pVI2bCbm0Go54128gYK+lgCtrDDNUuBFyiaX6WSDkEmsY9Frip1LJlmgvxe85Qal0aVC8pcsRxaRLiWLQpUDhdHEwVuGWxhs2OBZVahyTcEvjDQscre6sB2wo2xLYULal8Ya3SCbZlsCGwi1NzzwOyira0njDBstboosu4w1LLK1mS2zZJPccxhvePcW089doZj0qNIOk0nhD74wLewfnJOj6xoVHPJOg6xsXejxuk3N948KGwSLn+saFJYNBzvUZQi0lhQclOg6LmJIiFFNShGJKjlBJSeIspSQJpZTGhSWLVkrJEoopDU/9DY+3hF540YRCSuNCz8OtMlse48KGySy14zY89R6YtJuE6z0qmUIhpeGpt+YyybieaefzXNwmMumadr6GzSzieqadr2DTbgKuxy5niSW/aee75TNJuJ5p5/N83Eqf9IwHagUmekQgQI8oBMgRiQA5IhEgRyQC5IhGgBoRCVAjIgFqRCRAjagEiBGZADEiEyBGZALEiE6AFhEK0CJCAVpEKECLKAVIEeOBoxYD6XWXVGDjbzjtbT87J8ZMed9gPFCo4TbK6ybTSWs9JpLpG7Z+r4dbCVlNJz0q8hwhq15SeFbTSWtNJnhW00m9Ju4sk9XAv6ErVQZ4VrvW2ztZFnBWw9Z70KXdBEzXxH/BGmUmmOkKV1EbDuPVzkkzg0zXeNVr487Autm576hOC6zrzn2AOc949ajPAFhy6Fez6waq2XUD1ey6hWpm3Xj1aIMhs26jmlU3Xq2sMGTVbVc7Z4YZ0Nro5O/t4M6gurn9R2mJdsPsN7T3H4nbPePVgy3cBqsbegVSO2M8l+H5Vr2/d+Z4K3nKNev93h7unGQ6hq2ntEi7pbxqs2s9R5sMUc+3LO6cUeaI6dgU7055psW1M8tzu1OeVfGO2qx4R21XfK22LD460wxXnmtZHFGbnP3pRwc="
    },
    cloudflare: {
      light: "data:image/webp;base64,UklGRrYEAABXRUJQVlA4TKkEAAAv/8F/EBcw//M//wKBJLe1hwt4GHQj245jSQ+MKAjUexaYQCtgQm9soUyAFTQBs+kU8CeI52aRIN7Dfa11VET/J4De/n/7/+3/t/9/Dfn5P2bmHw+r4gdfPp1Jn7n5YdBnvvnJnM98+2FM5I4PW2qPZErhrsGQz9z5YUftlczI3N1bUfslZ8O/LPibDVUiOQsyi3oLqkwyILOwx1elErzI4g5dkQvoqlwCl1mhx1Y0BGys0iHLOjyyoiMgY6XAshaPq2gJuKqWBCuyWodq1+NRHXoWVKwY1KZpwrRrmjEdmhZMrBrSpmtClHV5REVXQFR1JUCRlTs8WZvHs2ub8RzaFjxVW4ITWb1Dk/V5NLu+GU3RF9BUfQkNDwhmG2HCkkfwWPYRZixlhAVLHSFh4SGhxDEckm0MjySbV8YISI4xFiR1jISEBwUSR3E4tlEmHHkUj2MfZcZRRgljff5gfj4M+8ynj5NjlDRS5MvHSzXo4yo5IuJhB8rcGIjiOG6c2sKOtnGmYTI3h5H8MLWNXTYn8s2wjzOPUu6kMk4Ypd7h/63ZGOcyyA4kDVKti4x0jAzFDVHMq1CmIdi6DYsfYTevYJlHqOYx1jBABLMMkMGEAXY839dVVwEzU2Rmfj4UHWA85RfmH3oqnP2Mn2oY7NTATyURjaNyxb/p2JDxQ0VGQ3S0JBU7mERUW/g3DQXMcoedOYGI24OCAxw7uQpmpngnyDFYT9sddsZMHbxUROMo30rmsRfa0BDt94IpqQs7mYyndPCWLERHh8WS0IedyA5mJqo9vCG+U7CFuxoyUezj7XC9gkQBQ7T1SeaxsyIR5U7eiqVfENixBKK9U7Ji7sfOCE9UenkjJoFghBNY+mUsJMA2JCI6uk0mBBFvwiwSum1QvEgywYlwp7hWKCTjunxnrMtL6ed7/Mtgg1DokBmtF1ruRYbrhNK9DziJXvd+7O5khrucZIHpTsXjxfyNzHjdySYw36h4Ep1GgdCWGW+QS20VkD+jqiMyYHdx9GPXUgAtdFkEppYKyF9lAd+wMWB3FQXmhgJoocbaLzRUQL6l9FuuNsabqDX3S1c7oNAUFRyAXBMd3fiK8QZqz/3c2YYnuRtUu01nO57f6G7u5s8OOE+6/yHEaJPrQB+d5pMNzQ9Hfde1dggneby11ZHs5/W/G8tJ0bS20rj1XpV6Etrckl4iSzs4sYVfNjGCl6USntzkiKhIBTz7rUNqwVOaJiKqUuywfF//42ZPFFn8uTZ+GuvzuvJ9T7TJ9X6ujZ80fF65syfKo/R+ruujy7/cfSbasbw+OmQWKXjY3YosGIgqoHDrwxx2NzJLLhQZcbhRDUptmYUyJJ6aqkmhJbJsoh1TailiBRO7hip2gPJXmcUqqPmqSDGscMVyDDpdbHIRFV8Uu9xZldtgTSeR5TMsf5LNKwp2WPNJtS6ywgIrvGzm7RoObMW8al1kjRXaZl42r5h3aEgMrVoX2brNvKxiwTUT7eYV2zzRoSJAq7ZNPwOscsblfgKiDo+LrEtE28/RhCzbtqhxsALRrqRaR7BmoqLkMC7h8kRZRaACTGsGlejt/7f/3/5/+//XigA=",
      dark: "data:image/webp;base64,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"
    },
    speedtest: {
      light: "data:image/webp;base64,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",
      dark: "data:image/webp;base64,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"
    }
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
  function icon(h, name, dark) {
    var b = BRAND[name];
    if (b) return h("span", { class: "ao-ico" }, [h("img", { class: "ao-img", attrs: { src: dark ? b.light : b.dark, width: 22, height: 22, alt: "" } })]);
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
    data: function () { return { s: null, dark: true }; },
    computed: {
      busy: function () { return !!(this.s && this.s.job && this.s.job.state === "running"); }
    },
    created: function () { this.dead = false; this.tick(); },
    beforeDestroy: function () { this.dead = true; clearTimeout(this.timer); },
    methods: {
      // dark theme or light: look at the first solid background behind the page
      theme: function () {
        var el = this.$el;
        while (el && el.nodeType === 1) {
          var m = getComputedStyle(el).backgroundColor.match(/[\d.]+/g);
          if (m && (m.length < 4 || parseFloat(m[3]) > 0.5)) {
            this.dark = (0.299 * m[0] + 0.587 * m[1] + 0.114 * m[2]) < 140;
            return;
          }
          el = el.parentElement;
        }
      },
      tick: function () {
        var vm = this;
        vm.theme();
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
            (s.checked_ago === undefined || s.checked_ago === null ? "Not checked yet" : "Last checked " + when(s.checked_ago) + " (" + ago(s.checked_ago) + ")" +
              (s.error ? "" : s.updates ? ". " + (s.updates === 1 ? "1 update available" : s.updates + " updates available") : ". Everything is up to date"))]),
          h("div", { class: "ao-sub" }, [
            h("a", { class: "ao-link", attrs: { href: "https://github.com/kinhsman/openwrt/tree/main/MT3000", target: "_blank", rel: "noopener noreferrer" } }, ["View all add-ons on GitHub"])
          ])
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
            icon(h, it.icon, vm.dark),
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
