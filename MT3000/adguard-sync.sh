#!/bin/sh
# GL-MT3000 (firmware 4.x): copy settings from another AdGuard Home into the
# router's own, on demand and every hour, from a panel on the AdGuard Home page.
#
#   sh adguard-sync.sh             install (redone after firmware upgrades)
#   sh adguard-sync.sh check       show the settings and the last result
#   sh adguard-sync.sh uninstall   remove it and put back what AdGuard had before
#   sh adguard-sync.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/adguard-sync"
APP="$APP_DIR/adguard-sync.sh"
CORE="$APP_DIR/sync.lua"
PANEL="$APP_DIR/panel.js"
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
-- Copies another AdGuard Home's settings into this router's. The admin page
-- talks to this, and cron runs "sync.lua run".
local cjson = require "cjson"

local DIR = "/etc/adguard-sync"
local CONFIG = DIR .. "/config.json"
local AUTH = DIR .. "/auth"            -- curl reads the login from here
local APPLIED = DIR .. "/applied.json" -- what was last written, to avoid needless restarts
local TOUCHED = DIR .. "/touched.json" -- the settings "undo" has to put back
local STATE = "/tmp/adguard-sync.json"
local BUSY = "/tmp/adguard-sync.running"
local AGH_CONFIG = "/etc/AdGuardHome/config.yaml"
local AGH_BIN = "/usr/bin/AdGuardHome"
local AGH_INIT = "/etc/init.d/adguardhome"
local CURL = "/usr/bin/curl"

local function quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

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

local function write(path, text)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

local function write_private(path, text)
    os.execute("umask 077; mkdir -p " .. DIR .. "; : > " .. path)
    return write(path, text)
end

local function read_json(path)
    local ok, t = pcall(cjson.decode, read(path) or "")
    return ok and type(t) == "table" and t or {}
end

local function set_state(t) write(STATE, cjson.encode(t)) end

---------------------------------------------------------------- the other AdGuard

local function get(url, path)
    local out = sh(CURL .. " -sS -m 8 -K " .. AUTH .. " -w '\\n%{http_code}' " .. quote(url .. path))
    local body, code = out:match("^(.*)\n(%d+)%s*$")
    code = tonumber(code) or 0
    if code == 401 or code == 403 or code == 429 then
        error({ auth = true, msg = "It refused the username or password. Automatic sync is paused until you save them again." })
    end
    if code == 0 then error({ msg = "Could not reach it. Check the address, and that this router can get there." }) end
    local ok, t = pcall(cjson.decode, body)
    if code ~= 200 or not ok or type(t) ~= "table" then
        error({ msg = "That address did not answer like an AdGuard Home (code " .. code .. ")." })
    end
    return t
end

local function strings(list)
    local out = {}
    if type(list) ~= "table" then return out end
    for _, v in ipairs(list) do
        if type(v) == "string" and not v:find("%c") then out[#out + 1] = v end
    end
    return out
end

-- drop comments, and the lines pfRemote writes under a "pfRemote route" heading:
-- those only make sense next to that site's firewall rules
local function own_lines(list)
    local out, route = {}, false
    for _, l in ipairs(strings(list)) do
        if l:match("^%s*#") then
            route = l:find("pfRemote route", 1, true) ~= nil
        elseif l:match("%S") and not (route and l:sub(1, 2) == "[/") then
            route = false
            out[#out + 1] = l
        end
    end
    return out
end

local function fetch(cfg)
    local want = {}
    if cfg.copy_dns then
        local d = get(cfg.url, "/control/dns_info")
        want.upstream = own_lines(d.upstream_dns)
        want.fallback = strings(d.fallback_dns)
        local mode = d.upstream_mode
        want.mode = (mode == "parallel" or mode == "fastest_addr") and mode or "load_balance"
        local plain = false
        for _, l in ipairs(want.upstream) do
            if l:sub(1, 2) ~= "[/" then plain = true end
        end
        if not plain then error({ msg = "It has no general DNS server to copy, so nothing was changed." }) end
    end
    if cfg.copy_rewrites then
        want.rewrites = {}
        for _, r in ipairs(get(cfg.url, "/control/rewrite/list")) do
            local d, a = strings({ r.domain })[1], strings({ r.answer })[1]
            if d and a and r.enabled ~= false then want.rewrites[#want.rewrites + 1] = { d, a } end
        end
    end
    if cfg.copy_rules then
        want.rules = strings(get(cfg.url, "/control/filtering/status").user_rules)
    end
    return want
end

---------------------------------------------------------------- this router's AdGuard

local function split(text)
    local lines = {}
    for l in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
    if lines[#lines] == "" then lines[#lines] = nil end
    return lines
end

-- the lines that belong to "key:" at this indent
local function block(lines, key, indent)
    local head, first = string.rep(" ", indent) .. key .. ":", nil
    for i, l in ipairs(lines) do
        if l:sub(1, #head) == head then
            if first then return nil end
            first = i
        end
    end
    if not first then return nil end
    local last, deeper = first, string.rep(" ", indent + 1)
    while lines[last + 1] and lines[last + 1]:sub(1, indent + 1) == deeper do last = last + 1 end
    return first, last
end

local function yaml(s) return "'" .. s:gsub("'", "''") .. "'" end

local function yaml_list(key, indent, items)
    local pad = string.rep(" ", indent)
    if #items == 0 then return { pad .. key .. ": []" } end
    local out = { pad .. key .. ":" }
    for _, v in ipairs(items) do out[#out + 1] = pad .. "  - " .. yaml(v) end
    return out
end

local function changes(want)
    local list = {}
    if want.upstream then
        list[#list + 1] = { "upstream_dns", 2, yaml_list("upstream_dns", 2, want.upstream) }
        list[#list + 1] = { "fallback_dns", 2, yaml_list("fallback_dns", 2, want.fallback) }
        list[#list + 1] = { "upstream_mode", 2, { "  upstream_mode: " .. want.mode } }
    end
    if want.rewrites then
        local out = { #want.rewrites == 0 and "  rewrites: []" or "  rewrites:" }
        for _, r in ipairs(want.rewrites) do
            out[#out + 1] = "    - domain: " .. yaml(r[1])
            out[#out + 1] = "      answer: " .. yaml(r[2])
            out[#out + 1] = "      enabled: true"
        end
        list[#list + 1] = { "rewrites", 2, out }
    end
    if want.rules then list[#list + 1] = { "user_rules", 0, yaml_list("user_rules", 0, want.rules) } end
    return list
end

-- the new file, plus the managed parts of the old and the new one
local function rewrite(text, want)
    local lines, before, after = split(text), {}, {}
    for _, c in ipairs(changes(want)) do
        local first, last = block(lines, c[1], c[2])
        if not first then error({ msg = "This router's AdGuard settings file is not laid out as expected." }) end
        for i = first, last do before[#before + 1] = lines[i] end
        for _ = first, last do table.remove(lines, first) end
        for i, l in ipairs(c[3]) do
            table.insert(lines, first + i - 1, l)
            after[#after + 1] = l
        end
    end
    return table.concat(lines, "\n") .. "\n", table.concat(before, "\n"), table.concat(after, "\n")
end

local function healthy()
    for _ = 1, 15 do
        os.execute("sleep 2")
        if sh("netstat -lnu"):find(":3053 ", 1, true) then
            -- a made-up name, so no cache can answer for a broken AdGuard
            local p = io.popen("nslookup sync-check-" .. os.time() .. ".com 127.0.0.1 2>&1")
            local out = p:read("*a") or ""
            p:close()
            for _, answer in ipairs({ "NXDOMAIN", "Name:", "No answer" }) do
                if out:find(answer, 1, true) then return true end
            end
        end
    end
    return false
end

local function swap_in(file)
    os.execute(AGH_INIT .. " stop >/dev/null 2>&1")
    os.execute("cp " .. file .. " " .. AGH_CONFIG)
    os.execute(AGH_INIT .. " start >/dev/null 2>&1")
    return healthy()
end

local function describe(want)
    local parts = {}
    if want.upstream then parts[#parts + 1] = #want.upstream .. " DNS lines" end
    if want.rewrites then parts[#parts + 1] = #want.rewrites .. " shortcuts" end
    if want.rules then parts[#parts + 1] = #want.rules .. " rules" end
    return table.concat(parts, ", ")
end

local function sync(cfg)
    if sh("uci -q get adguardhome.config.enabled"):match("%d") ~= "1" then
        error({ msg = "Turn on AdGuard Home on this router first." })
    end
    local want = fetch(cfg)
    local current = read(AGH_CONFIG)
    if not current then error({ msg = "This router's AdGuard settings file is missing." }) end
    local text, before, after = rewrite(current, want)
    local wanted = cjson.encode(changes(want))
    local applied = read_json(APPLIED)
    -- AdGuard may reformat what we wrote, so also compare with what it kept
    if before == after or (applied.wanted == wanted and applied.kept == before) then
        return "Already the same (" .. describe(want) .. ")."
    end
    local new, backup = DIR .. "/new.yaml", DIR .. "/before-sync.yaml"
    write_private(new, text)
    if os.execute(AGH_BIN .. " --check-config --no-check-update -c " .. new .. " -w /tmp >/dev/null 2>&1") ~= 0 then
        os.remove(new)
        error({ msg = "AdGuard would not accept the new settings, so nothing was changed." })
    end
    if not read(DIR .. "/original.yaml") then write_private(DIR .. "/original.yaml", current) end
    write_private(backup, current)
    local touched = read_json(TOUCHED)
    for _, c in ipairs(changes(want)) do touched[c[1]] = true end
    write_private(TOUCHED, cjson.encode(touched))
    local ok = swap_in(new)
    os.remove(new)
    if not ok then
        swap_in(backup)
        error({ msg = "DNS stopped working with the new settings, so the old ones are back." })
    end
    local _, kept = rewrite(read(AGH_CONFIG), want)
    write_private(APPLIED, cjson.encode({ wanted = wanted, kept = kept }))
    os.execute("logger -t adguard-sync 'copied " .. describe(want) .. "'")
    return "Copied " .. describe(want) .. "."
end

local function run(force)
    local cfg = read_json(CONFIG)
    if not cfg.url then return end
    if not force and (not cfg.auto or cfg.auth_failed) then return end
    -- one at a time; a lock left by a killed run expires after 3 minutes
    local since = tonumber(read(BUSY) or "")
    if since and os.time() - since < 180 then return end
    write(BUSY, tostring(os.time()))
    local ok, result = pcall(sync, cfg)
    os.remove(BUSY)
    if not ok then
        if type(result) ~= "table" then result = { msg = "Sync failed: " .. tostring(result) } end
        if result.auth then
            cfg.auth_failed = true
            write_private(CONFIG, cjson.encode(cfg))
        end
        result = result.msg
    end
    set_state({ checked = os.time(), ok = ok, message = result })
end

-- put back the settings the sync changed, as they were before its first run
local function undo()
    local original, current = read(DIR .. "/original.yaml"), read(AGH_CONFIG)
    local touched = read_json(TOUCHED)
    if not (original and current) then return true end
    local lines, old = split(current), split(original)
    for _, k in ipairs({ { "upstream_dns", 2 }, { "fallback_dns", 2 }, { "upstream_mode", 2 },
                         { "rewrites", 2 }, { "user_rules", 0 } }) do
        local first, last = block(lines, k[1], k[2])
        local a, b = block(old, k[1], k[2])
        if touched[k[1]] and first and a then
            for _ = first, last do table.remove(lines, first) end
            for i = a, b do table.insert(lines, first + i - a, old[i]) end
        end
    end
    local text = table.concat(lines, "\n") .. "\n"
    if text ~= current then
        local new, backup = DIR .. "/new.yaml", DIR .. "/before-undo.yaml"
        write_private(new, text)
        write_private(backup, current)
        local ok = os.execute(AGH_BIN .. " --check-config --no-check-update -c " .. new .. " -w /tmp >/dev/null 2>&1") == 0
        if ok and sh("uci -q get adguardhome.config.enabled"):match("%d") == "1" then
            ok = swap_in(new)
            if not ok then swap_in(backup) end
        elseif ok then
            os.execute("cp " .. new .. " " .. AGH_CONFIG)
        end
        os.remove(new)
        if not ok then return false end
        os.remove(backup)
    end
    for _, f in ipairs({ "original.yaml", "before-sync.yaml", "touched.json" }) do os.remove(DIR .. "/" .. f) end
    return true
end

---------------------------------------------------------------- the panel

local M = {}

function M.get_status()
    local cfg, st = read_json(CONFIG), read_json(STATE)
    return {
        url = cfg.url,
        user = cfg.user,
        has_password = read(AUTH) ~= nil,
        copy_dns = cfg.copy_dns ~= false,
        copy_rewrites = cfg.copy_rewrites ~= false,
        copy_rules = cfg.copy_rules == true,
        auto = cfg.auto == true,
        running = st.running == true and os.time() - (st.started or 0) < 180,
        ok = st.ok,
        message = st.message,
        age = st.checked and os.time() - st.checked or nil,
    }
end

local function address(url)
    url = tostring(url or ""):gsub("%s", ""):gsub("/+$", "")
    if not url:match("^https?://") then url = "http://" .. url end
    local host = url:gsub("^https?://", "")
    return (host:match("^[%w%.%-]+$") or host:match("^[%w%.%-]+:%d+$")) and url or nil
end

function M.save_and_sync(args)
    local url = address(args.url)
    if not url then return { problem = "Enter the other AdGuard's address, like 192.168.1.2." } end
    local user, password = tostring(args.user or ""), tostring(args.password or "")
    if user == "" or (user .. password):find("%c") then return { problem = "Enter its username." } end
    local cfg = read_json(CONFIG)
    if password == "" and (not read(AUTH) or cfg.user ~= user or cfg.url ~= url) then
        return { problem = "Enter its password." }
    end
    if not (args.copy_dns or args.copy_rewrites or args.copy_rules) then
        return { problem = "Pick at least one thing to copy." }
    end
    if password ~= "" then
        local login = (user .. ":" .. password):gsub("\\", "\\\\"):gsub('"', '\\"')
        write_private(AUTH, 'user = "' .. login .. '"\n')
        cfg.auth_failed = nil
    end
    cfg.url, cfg.user = url, user
    cfg.copy_dns, cfg.copy_rewrites = args.copy_dns == true, args.copy_rewrites == true
    cfg.copy_rules, cfg.auto = args.copy_rules == true, args.auto == true
    write_private(CONFIG, cjson.encode(cfg))
    set_state({ running = true, started = os.time() })
    os.execute("(export PATH=/usr/sbin:/usr/bin:/sbin:/bin; lua " .. DIR .. "/sync.lua run force) </dev/null >/tmp/adguard-sync.log 2>&1 &")
    return M.get_status()
end

function M.forget()
    os.remove(AUTH)
    os.remove(CONFIG)
    os.remove(STATE)
    return M.get_status()
end

if not ngx and arg and arg[1] == "run" then run(arg[2] == "force") end
if not ngx and arg and arg[1] == "undo" then os.exit(undo() and 0 or 1) end

return M
LUA
}

write_panel() {
    put "$PANEL" <<'JS'
(function () {
  var CSS = [
    ".ags{color:var(--text-weak);max-width:635px}",
    ".ags h3{font-size:16px;margin:0 0 10px;color:var(--text-regular)}",
    ".ags-note{padding:12px 15px;border-radius:4px;margin-bottom:10px;line-height:1.5;background:rgba(82,114,247,.09)}",
    ".ags-ok{background:rgba(0,200,180,.1);color:#00a896}",
    ".ags-warn{background:rgba(245,166,35,.13);color:#b87408}",
    ".ags ul{list-style:none;margin:0;padding:0}",
    ".ags li{display:flex;justify-content:space-between;align-items:center;gap:16px;min-height:50px;padding:7px 15px;border-bottom:1px solid var(--divider)}",
    ".ags li .el-input{width:300px;max-width:60%}",
    ".ags-btns{display:flex;justify-content:center;align-items:center;gap:16px;padding-top:20px}",
    ".ags-link{color:#5272f7;cursor:pointer;font-size:13px}",
    "@media(max-width:600px){.ags li .el-input{width:190px}}"
  ].join("");

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "adguard_sync", method, args || {}]);
  }

  return {
    name: "AgSync",
    data: function () {
      return { status: null, url: "", user: "", password: "", copy_dns: true, copy_rewrites: true, copy_rules: false, auto: false };
    },
    created: function () {
      var vm = this;
      rpc("get_status").then(function (s) {
        vm.take(s);
        if (s.running) vm.wait();
      });
    },
    beforeDestroy: function () { clearTimeout(this.timer); },
    methods: {
      take: function (s) {
        var vm = this;
        vm.status = s;
        vm.url = s.url || "";
        vm.user = s.user || "";
        ["copy_dns", "copy_rewrites", "copy_rules", "auto"].forEach(function (k) { vm[k] = s[k]; });
      },
      wait: function () {
        var vm = this;
        vm.timer = setTimeout(function () {
          rpc("get_status").then(function (s) {
            vm.status = s;
            if (s.running) return vm.wait();
            if (s.ok) vm.$message.success(s.message);
            else vm.$message.error(s.message);
          }).catch(function () { vm.wait(); });
        }, 3000);
      },
      sync: function () {
        var vm = this;
        rpc("save_and_sync", {
          url: vm.url, user: vm.user, password: vm.password,
          copy_dns: vm.copy_dns, copy_rewrites: vm.copy_rewrites, copy_rules: vm.copy_rules, auto: vm.auto
        }).then(function (r) {
          if (r.problem) return vm.$message.error(r.problem);
          vm.password = "";
          vm.take(r);
          vm.wait();
        });
      },
      forget: function () {
        var vm = this;
        vm.$alert({
          content: function () { return vm.$createElement("p", "Forget the other AdGuard and stop syncing? Settings already copied stay."); },
          title: vm.$t("core.caution"), confirmText: "Forget", contentType: "vnode",
          onConfirm: function () { rpc("forget").then(function (s) { vm.password = ""; vm.take(s); }); }
        });
      }
    },
    render: function (h) {
      var vm = this, s = this.status;
      if (!s) return h("div");
      function bind(key) { return { value: vm[key], callback: function (v) { vm[key] = v; } }; }
      function input(label, key, attrs) {
        return h("li", [h("div", [label]), h("el-input", { attrs: attrs, model: bind(key) })]);
      }
      function toggle(label, key) {
        return h("li", [h("div", [label]), h("gl-switch", { attrs: { size: "small" }, model: bind(key) })]);
      }
      var body = [
        h("style", [CSS]),
        h("h3", ["Copy from another AdGuard"]),
        h("div", { staticClass: "ags-note" }, ["Copies settings from your other AdGuard Home into this one. Blocklists on this router are left alone."])
      ];
      if (!s.running && s.message)
        body.push(h("div", { staticClass: "ags-note " + (s.ok ? "ags-ok" : "ags-warn") }, [
          s.message + " " + (s.age < 60 ? "Just now." : s.age < 7200 ? Math.round(s.age / 60) + " min ago." : Math.round(s.age / 3600) + " hours ago.")
        ]));
      body.push(h("ul", [
        input("Address", "url", { placeholder: "192.168.1.2" }),
        input("Username", "user", { autocomplete: "off" }),
        input("Password", "password", { type: "password", autocomplete: "new-password", placeholder: s.has_password ? "Saved" : "" }),
        toggle("DNS servers and home names", "copy_dns"),
        toggle("Shortcuts (DNS rewrites)", "copy_rewrites"),
        toggle("Custom blocking rules", "copy_rules"),
        toggle("Sync every hour", "auto")
      ]));
      body.push(h("div", { staticClass: "ags-btns" }, [
        h("gl-button", {
          staticClass: "btn-item", attrs: { type: "primary", disabled: s.running || !this.url || !this.user },
          on: { click: this.sync }
        }, [s.running ? "Syncing..." : "Save and sync"]),
        s.has_password ? h("span", { staticClass: "ags-link", on: { click: this.forget } }, ["Forget"]) : null
      ]));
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
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" "${VALIDATOR%/*}" && chmod 700 "$APP_DIR" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    CHANGED=0
    write_core
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    # passwords have characters the router's default input check refuses;
    # the sync checks them itself
    put "$VALIDATOR" <<'EOF'
return { save_and_sync = true }
EOF
    [ "$CHANGED" = 1 ] && reload_web
    write_panel
    add_panel || return 1

    line="7 * * * * lua $CORE run # adguard-sync"
    if ! grep -qF "$line" "$CRON" 2>/dev/null; then
        echo "$line" >>"$CRON"
        /etc/init.d/cron enable
        /etc/init.d/cron restart
    fi

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t adguard-sync\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/adguard-sync" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$APP_DIR/config.json" "$APP_DIR/auth" \
        "$APP_DIR/original.yaml" "$APP_DIR/touched.json" "$APP_DIR/applied.json" "$APP_DIR/before-sync.yaml" \
        "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"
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
        lua -e "local s = dofile('$CORE').get_status()
            print('From: ' .. (s.url or 'not set') .. '   Every hour: ' .. tostring(s.auto))
            print('Last result: ' .. (s.message or 'none yet'))" ;;
    uninstall)
        sed -i '/# adguard-sync$/d' "$CRON" 2>/dev/null && /etc/init.d/cron restart
        if [ -f "$CORE" ] && ! lua "$CORE" undo; then
            echo "Could not put AdGuard's settings back, so nothing else was removed. Try again."
            exit 1
        fi
        [ -f "/rom$PAGE" ] && cp "/rom$PAGE" "$PAGE"
        rm -f "$RPC" "$VALIDATOR" "$BOOT_LINK" "$INIT" "$KEEP_LIST" "$CORE" "$PANEL" "$APP" \
            "$APP_DIR/config.json" "$APP_DIR/auth" "$APP_DIR/applied.json"
        reload_web
        rmdir "$APP_DIR" 2>/dev/null
        echo "Removed, and AdGuard has its earlier settings again." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
