#!/bin/sh
# GL-MT3000 (firmware 4.x): replace GL's Dynamic DNS with Cloudflare DDNS.
# Removes GL's service and page, and puts a new page at Applications > Dynamic DNS
# where you paste your own API token, pick a domain and a name.
#
#   sh cloudflare-ddns.sh             install (redone after firmware upgrades)
#   sh cloudflare-ddns.sh check       show what is installed and the last result
#   sh cloudflare-ddns.sh uninstall   remove it and put GL's Dynamic DNS back
#   sh cloudflare-ddns.sh --update    get the latest from GitHub and install it again

APP_DIR="/etc/cloudflare-ddns"
APP="$APP_DIR/cloudflare-ddns.sh"
CORE="$APP_DIR/ddns.lua"
RPC="/usr/lib/oui-httpd/rpc/cloudflare_ddns"   # what the page talks to
PAGE="/www/views/gl-sdk4-ui-cloudflareddns.common.js.gz"
MENU="/usr/share/oui/menu.d/cloudflare-ddns.json"
STOCK_MENU="/usr/share/oui/menu.d/dynamicdns.json"
HOME_JS="/www/views/gl-sdk4-ui-home.common.js.gz"   # draws the side menu
STOCK="gl-sdk4-ui-dynamicdns gl-sdk4-ddns"
HOTPLUG="/etc/hotplug.d/iface/99-cloudflare-ddns"
INIT="/etc/init.d/cloudflare-ddns"
BOOT_LINK="/etc/rc.d/S99cloudflare-ddns"
KEEP_LIST="/lib/upgrade/keep.d/cloudflare-ddns"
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
-- Cloudflare DDNS: the admin page talks to this, and cron runs "ddns.lua run".
local cjson = require "cjson"

local DIR = "/etc/cloudflare-ddns"
local CONFIG = DIR .. "/config.json"
local AUTH = DIR .. "/auth"   -- curl reads the token from here, so it never shows in a process list
local STATE = "/tmp/cloudflare-ddns.json"
local API = "https://api.cloudflare.com/client/v4"
local CURL = "/usr/bin/curl"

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

local function api(auth, method, path, body)
    local argv = { CURL, "-sS", "-m", "8", "-K", auth, "-X", method, "-H", "Content-Type: application/json" }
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
        if e.code == 1000 or e.code == 6003 or e.code == 9109 or e.code == 10000 then
            return nil, "Cloudflare refused the token. Check that it was copied whole and has both permissions."
        end
        return nil, "Cloudflare: " .. msg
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

-- the A record for a name, refusing anything we would damage by writing to it
local function lookup(auth, zone_id, fqdn)
    local r, err = api(auth, "GET", "/zones/" .. zone_id .. "/dns_records?name=" .. fqdn)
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
        r, err = api(AUTH, "POST", base, { type = "A", name = cfg.fqdn, content = ip, ttl = 1, proxied = false })
    elseif rec.content ~= ip then
        r, err = api(AUTH, "PATCH", base .. "/" .. rec.id, { content = ip })
    else
        return true
    end
    if not r then return nil, err end
    os.execute("logger -t cloudflare-ddns 'set " .. cfg.fqdn .. " to " .. ip .. "'")
    return true
end

local function update(force)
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
    local f = io.open(STATE, "w")
    if f then
        f:write(cjson.encode(st))
        f:close()
    end
end

local M = {}

function M.get_status()
    local cfg, st = read_json(CONFIG), read_json(STATE)
    local mine = cfg.fqdn ~= nil and st.fqdn == cfg.fqdn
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
    }
end

function M.get_zones(args)
    local auth, problem = pick_auth(args and args.token)
    if not auth then return { error = problem } end
    local zones, page, pages = {}, 1, 1
    repeat
        local r, err = api(auth, "GET", "/zones?per_page=50&page=" .. page)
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
    if args.token and args.token ~= "" then
        local t = clean_token(args.token)
        if not t then return { error = "That does not look like a Cloudflare token." } end
        save_token(AUTH, t)
    elseif not exists(AUTH) then
        return { error = "Paste your API token first." }
    end
    write_private(CONFIG, cjson.encode({
        enabled = true, zone_id = args.zone_id, zone = args.zone:lower(), name = short, fqdn = fqdn,
    }))
    update(true)
    return M.get_status()
end

function M.forget()
    os.remove(AUTH)
    os.remove(CONFIG)
    os.remove(STATE)
    return M.get_status()
end

if not ngx and arg and arg[1] == "run" then update(arg[2] == "force") end

return M
LUA
}

write_page() {
    cat >/tmp/cloudflare-ddns-page.js <<'JS'
(function () {
  "use strict";
  var TOKEN_URL = "https://dash.cloudflare.com/profile/api-tokens";
  var CSS = [
    ".cf-wrap{padding:20px 0}.cf-main{max-width:635px;color:var(--text-weak)}",
    ".cf-note{padding:12px 15px;border-radius:4px;margin-bottom:10px;line-height:1.5;background:rgba(82,114,247,.09)}",
    ".cf-ok{background:rgba(0,200,180,.1);color:#00a896}",
    ".cf-warn{background:rgba(245,166,35,.13);color:#b87408}",
    ".cf-list{list-style:none;margin:0;padding:0}",
    ".cf-list>li{display:flex;justify-content:space-between;align-items:flex-start;gap:16px;min-height:50px;padding:10px 15px;border-bottom:1px solid var(--divider)}",
    ".cf-list>li.cf-inline{align-items:center}",
    ".cf-label{flex:none;line-height:34px}",
    ".cf-control{width:380px;max-width:100%;text-align:right}",
    ".cf-line{display:flex;gap:10px;align-items:center;justify-content:flex-end}",
    ".cf-control .el-input,.cf-control .el-select{flex:1;width:100%}",
    ".cf-sub{font-size:12px;margin-top:6px;text-align:left;word-break:break-all}",
    ".cf-link{color:#5272f7;cursor:pointer;margin-right:16px}",
    ".cf-help{margin:8px 0 0;padding:10px 12px 10px 32px;text-align:left;line-height:1.6;border-radius:4px;background:var(--background-subtitle);list-style:decimal}",
    ".cf-help li{list-style:decimal;padding:3px 0}.cf-help a{color:#5272f7}.cf-help b{font-weight:700}",
    ".cf-btns{display:flex;justify-content:center;padding-top:20px}.cf-btns .btn-item{min-width:124px}",
    "@media(max-width:600px){.cf-list>li{flex-direction:column;align-items:stretch;gap:4px}",
    ".cf-list>li.cf-inline{flex-direction:row;align-items:center}.cf-label{line-height:24px}",
    ".cf-list>li.cf-inline .cf-control{width:auto}.cf-control{width:100%}}"
  ].join("");

  function rpc(method, args) {
    return window.$rpcRequest("call", ["sid", "cloudflare_ddns", method, args || {}]);
  }

  return {
    name: "cloudflareddns",
    data: function () {
      return { status: null, token: "", zones: [], zoneId: "", name: "", enabled: false, busy: "", help: false };
    },
    computed: {
      zone: function () {
        var id = this.zoneId;
        var z = this.zones.filter(function (z) { return z.id === id; })[0];
        return z ? z.name : "";
      },
      fqdn: function () {
        var zone = this.zone, n = this.name.trim().toLowerCase();
        if (!zone) return "";
        if (!n || n === zone) return zone;
        return n.slice(-zone.length - 1) === "." + zone ? n : n + "." + zone;
      },
      canApply: function () {
        var s = this.status;
        if (!s || this.busy) return false;
        if (!this.enabled) return s.enabled;
        if (!this.zoneId || !(s.has_token || this.token.trim())) return false;
        return !s.enabled || !!s.error || !!this.token.trim() ||
          this.zoneId !== s.zone_id || this.name.trim().toLowerCase() !== (s.name || "");
      }
    },
    created: function () {
      var vm = this;
      vm.refresh(true);
      vm.timer = setInterval(function () { vm.refresh(false); }, 30000);
    },
    beforeDestroy: function () { clearInterval(this.timer); },
    methods: {
      refresh: function (fill) {
        var vm = this;
        return rpc("get_status").then(function (s) {
          vm.status = s;
          if (!fill) return;
          vm.enabled = s.enabled;
          vm.name = s.name || "";
          vm.zones = s.zone_id ? [{ id: s.zone_id, name: s.zone }] : [];
          vm.zoneId = s.zone_id || "";
          vm.help = !s.has_token;
        });
      },
      fail: function (text) { this.busy = ""; this.$message.error(text); },
      loadZones: function () {
        var vm = this;
        vm.busy = "zones";
        rpc("get_zones", { token: vm.token.trim() }).then(function (r) {
          if (r.error) return vm.fail(r.error);
          vm.busy = "";
          vm.zones = r.zones;
          if (!r.zones.some(function (z) { return z.id === vm.zoneId; }))
            vm.zoneId = r.zones.length === 1 ? r.zones[0].id : "";
          vm.$message.success("Found " + r.zones.length + (r.zones.length === 1 ? " domain" : " domains"));
        }).catch(function () { vm.busy = ""; });
      },
      values: function () {
        return { enabled: this.enabled, token: this.token.trim(), zone_id: this.zoneId, zone: this.zone, name: this.name.trim() };
      },
      apply: function () {
        var vm = this;
        if (!vm.enabled) return vm.send();
        vm.busy = "apply";
        rpc("check_name", vm.values()).then(function (r) {
          if (r.error) return vm.fail(r.error);
          if (!r.current || r.current === r.ip) return vm.send();
          vm.busy = "";
          vm.ask(r.fqdn + " already points to " + r.current + ". Change it to this router" + (r.ip ? " (" + r.ip + ")" : "") + "?",
            "Change it", vm.send);
        }).catch(function () { vm.busy = ""; });
      },
      ask: function (text, button, then) {
        var vm = this;
        vm.$alert({
          content: function () { return vm.$createElement("p", text); },
          title: vm.$t("core.caution"), confirmText: button, contentType: "vnode", onConfirm: then
        });
      },
      send: function () {
        var vm = this;
        vm.busy = "apply";
        rpc("apply", vm.values()).then(function (r) {
          if (r.has_token === undefined) return vm.fail(r.error);
          vm.busy = "";
          vm.status = r;
          vm.token = "";
          vm.help = false;
          vm.name = r.name || "";
          if (r.enabled && r.error) vm.$message.error(r.error);
          else vm.$message.success("Saved");
        }).catch(function () { vm.busy = ""; });
      },
      forget: function () {
        var vm = this;
        vm.ask("Remove the saved token and turn Cloudflare DDNS off? The record in Cloudflare stays.", "Remove", function () {
          rpc("forget").then(function () { vm.token = ""; vm.refresh(true); });
        });
      }
    },
    render: function (h) {
      var vm = this, s = this.status || {};
      function row(label, control, cls) {
        return h("li", { class: cls }, [h("div", { class: "cf-label" }, [label]), h("div", { class: "cf-control" }, control)]);
      }
      function b(text) { return h("b", [text]); }
      function note(cls, text) { return h("div", { class: "cf-note " + cls }, [text]); }
      function bind(key) { return { value: vm[key], callback: function (v) { vm[key] = v; } }; }
      function link(text, fn) { return h("span", { class: "cf-link", on: { click: fn } }, [text]); }

      var body = [note("", "Keeps a name on your own Cloudflare domain pointed at this router.")];
      if (s.enabled && s.error) body.push(note("cf-warn", s.error));
      else if (s.enabled && s.ip)
        body.push(note("cf-ok", s.fqdn + " points to " + s.ip + " (checked " +
          (s.age < 60 ? "just now" : Math.round(s.age / 60) + " min ago") + ")"));
      if (this.enabled && s.behind_nat)
        body.push(note("cf-warn", "This router is behind another router. To connect from outside, forward the port on that router too."));

      var rows = [row("Enable", [h("gl-switch", { attrs: { size: "small" }, model: bind("enabled") })], "cf-inline")];
      if (this.enabled) {
        var tokenArea = [
          h("div", { class: "cf-line" }, [
            h("el-input", {
              attrs: { type: "password", autocomplete: "new-password",
                placeholder: s.has_token ? "Saved. Paste to replace it" : "Paste your token" },
              model: bind("token")
            }),
            h("gl-button", {
              staticStyle: { margin: "0" },
              attrs: { type: "primary", size: "small", disabled: !!this.busy || !(s.has_token || this.token.trim()) },
              on: { click: this.loadZones }
            }, [this.busy === "zones" ? "Loading..." : "Load domains"])
          ]),
          h("div", { class: "cf-sub" }, [
            link(this.help ? "Hide the steps" : "How to get a token", function () { vm.help = !vm.help; }),
            s.has_token ? link("Remove saved token", this.forget) : null
          ])
        ];
        if (this.help)
          tokenArea.push(h("ol", { class: "cf-help" }, [
            h("li", ["Open ", h("a", { attrs: { href: TOKEN_URL, target: "_blank", rel: "noopener noreferrer" } }, ["Cloudflare API tokens"]), " and sign in."]),
            h("li", ["Press ", b("Create Token"), ", then use the ", b("Edit zone DNS"), " template."]),
            h("li", ["Under ", b("Permissions"), ", add one more: ", b("Zone, Zone, Read"), ". Without it your domains cannot be listed."]),
            h("li", ["Under ", b("Zone Resources"), ", include your domain."]),
            h("li", [b("Continue to summary"), ", then ", b("Create Token"), "."]),
            h("li", ["Copy it and paste it above. Cloudflare shows it only once."])
          ]));
        rows.push(row("API token", tokenArea));
        rows.push(row("Domain", [
          h("el-select", {
            attrs: { placeholder: this.zones.length ? "Pick a domain" : "Load domains first", "popper-class": "main-select", "no-data-text": "Load domains first" },
            model: bind("zoneId")
          }, this.zones.map(function (z) { return h("el-option", { key: z.id, attrs: { label: z.name, value: z.id } }); }))
        ]));
        rows.push(row("Name", [
          h("el-input", { attrs: { placeholder: "home (empty uses the domain itself)" }, model: bind("name") }),
          this.fqdn ? h("div", { class: "cf-sub" }, ["Address: " + this.fqdn]) : null
        ]));
      }
      body.push(h("ul", { class: "cf-list" }, rows));
      body.push(h("div", { class: "cf-btns" }, [
        h("gl-button", { staticClass: "btn-item", attrs: { type: "primary", disabled: !this.canApply }, on: { click: this.apply } },
          [this.busy === "apply" ? "Saving..." : "Apply"])
      ]));

      return h("div", { staticClass: "cf-wrap" }, [
        h("style", [CSS]),
        h("gl-title", { attrs: { title: "Dynamic DNS" } }),
        h("gl-card", [h("div", { class: "cf-main" }, body)])
      ]);
    }
  };
})()
JS
}

# patch_menu <firmware js> <output>: green dot while DDNS works, orange when not
patch_menu() {
    lua - "$1" "$2" <<'LUA'
local s = assert(io.open(arg[1], "rb")):read("*a")
local function swap(old, new)
    local a, b = s:find(old, 1, true)
    if not a or s:find(old, b + 1, true) then os.exit(1) end
    s = s:sub(1, a - 1) .. new .. s:sub(b + 1)
end
local watch = [==[mixins:[{data:function(){return{cfDot:null}},created:function(){this.cfPoll()},]==]
    .. [==[beforeDestroy:function(){this.cfGone=!0,clearTimeout(this.cfTimer)},methods:{cfPoll:function(){]==]
    .. [==[var v=this,next=function(){v.cfGone||(v.cfTimer=setTimeout(v.cfPoll,15000))};]==]
    .. [==[window.$rpcRequest("call",["sid","cloudflare_ddns","get_status",{}]).then(function(r){]==]
    .. [==[v.cfDot=r.enabled?r.ip&&!r.error?"is-active":"is-connecting":null,next()}).catch(next)}}}],]==]
swap([==[name:"aside-nav",]==], [==[name:"aside-nav",]==] .. watch)
swap([==[...E(c),]==], [==[...E(c),cloudflareddns:this.cfDot,]==])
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

install_all() {
    [ -d /usr/lib/oui-httpd/rpc ] && [ -d /usr/share/oui/menu.d ] ||
        { echo "This needs a GL.iNet router on firmware 4.x."; return 1; }
    mkdir -p "$APP_DIR" "${KEEP_LIST%/*}" && chmod 700 "$APP_DIR" || return 1
    [ "$0" = "$APP" ] || cp "$0" "$APP" || return 1

    CHANGED=0
    write_core
    put "$RPC" <<EOF
return dofile("$CORE")
EOF
    [ "$CHANGED" = 1 ] && reload_web

    write_page && gzip -9 -c /tmp/cloudflare-ddns-page.js >"$PAGE.new" && chmod 644 "$PAGE.new" && mv "$PAGE.new" "$PAGE"
    rm -f /tmp/cloudflare-ddns-page.js
    cat >"$MENU" <<'EOF'
{"index":12,"view":"cloudflareddns","title":"Dynamic DNS","level":2,"parent":"applications","parent_icon":"application","parent_index":55,"show_mode":["router","wds","relay","mesh","ap"]}
EOF

    cat >"$HOTPLUG" <<EOF
# recheck the address whenever a connection comes up
[ "\$ACTION" = ifup ] && (sleep 15; lua $CORE run force) >/dev/null 2>&1 &
EOF
    line="*/5 * * * * lua $CORE run # cloudflare-ddns"
    if ! grep -qF "$line" "$CRON" 2>/dev/null; then
        echo "$line" >>"$CRON"
        /etc/init.d/cron enable
        /etc/init.d/cron restart
    fi

    printf '#!/bin/sh /etc/rc.common\nSTART=99\n\nstart() {\n    sh %s install 2>&1 | logger -t cloudflare-ddns\n}\n' "$APP" >"$INIT"
    chmod 755 "$INIT"
    ln -sf "../init.d/cloudflare-ddns" "$BOOT_LINK"
    # Files a firmware upgrade keeps. The leading blank line guards against a
    # previous list without a final newline.
    printf '\n%s\n%s\n%s\n%s\n%s\n%s\n' "$APP" "$APP_DIR/config.json" "$APP_DIR/auth" "$INIT" "$BOOT_LINK" "$KEEP_LIST" >"$KEEP_LIST"

    remove_stock
    add_dot
}

# --update: fetch the newest version of this script from GitHub, check that it
# came down whole, then run its install again from it. If the download fails or
# is cut short, nothing is changed. The same block is in every script of this folder.
SELF_URL="https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-ddns.sh"
self_update() {
    new="/tmp/cloudflare-ddns.sh.new"
    echo "Getting the latest cloudflare-ddns.sh from GitHub..."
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
        echo "Cloudflare DDNS is ready: Applications > Dynamic DNS. Reload with Ctrl+F5." ;;
    check)
        left="$(stock_installed)"
        echo "GL Dynamic DNS: ${left:-removed}"
        [ -f "$PAGE" ] && echo "Cloudflare page: installed" || echo "Cloudflare page: not installed"
        [ -f "$CORE" ] && lua -e "local s = dofile('$CORE').get_status()
            print('Enabled: ' .. tostring(s.enabled) .. (s.fqdn and ('  ' .. s.fqdn) or ''))
            print('Last result: ' .. (s.error or (s.ip and ('points to ' .. s.ip)) or 'none yet'))" ;;
    uninstall)
        sed -i '/# cloudflare-ddns$/d' "$CRON" 2>/dev/null && /etc/init.d/cron restart
        rm -f "$HOTPLUG" "$PAGE" "$MENU" "$RPC" "$BOOT_LINK" "$INIT" "$KEEP_LIST" \
            "$CORE" "$APP_DIR/config.json" "$APP_DIR/auth" "$APP" /tmp/cloudflare-ddns.json
        rmdir "$APP_DIR" 2>/dev/null
        restore_stock
        [ -f "/rom$HOME_JS" ] && cp "/rom$HOME_JS" "$HOME_JS"
        reload_web
        echo "Removed, and GL's Dynamic DNS is back. Your record in Cloudflare is left as it is." ;;
    --update) self_update || exit 1 ;;
    *) echo "Usage: sh $0 [check|install|uninstall|--update]"; exit 2 ;;
esac
