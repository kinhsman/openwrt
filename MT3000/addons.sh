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
    ".ao-img{flex:none;width:36px;height:36px;border-radius:8px;object-fit:contain}",
    ".ao-tile{background:#fff;padding:4px;box-sizing:border-box}",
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
  var BRAND = {
    tailscale: "data:image/webp;base64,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",
    adguard: "data:image/webp;base64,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",
    cloudflare: "data:image/webp;base64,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",
    speedtest: "data:image/webp;base64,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"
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
  // logos that are dark on a clear background get a light tile, so they show on the dark theme
  var DARK = { tailscale: true };
  function icon(h, name) {
    var b = BRAND[name];
    if (b) return h("img", { class: "ao-img" + (DARK[name] ? " ao-tile" : ""), attrs: { src: b, width: 36, height: 36, alt: "" } });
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
