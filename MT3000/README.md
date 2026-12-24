# GL-MT3000 (Beryl AX) add-ons

Small add-ons for GL.iNet firmware 4.x. Built and checked on 4.11.4.

## Start here

Run this on the router. It adds one page: **Applications > Add-ons**.

```sh
wget -qO /tmp/ao.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/addons.sh && sh /tmp/ao.sh
```

On that page every add-on has a switch. On installs it. Off removes it.

- The router checks GitHub once a day.
- The page shows "N updates available".
- Nothing installs by itself. You press **Update all**, or **Update** on one row.

**After a firmware upgrade**

The firmware puts back some of its own files. The add-ons fix them again by themselves.

- The Add-ons page comes back first and shows a progress card.
- The heavy ones go one at a time: Remove GoodCloud, Trim features, then the Tailscale updater. The rest show **Waiting for its turn**.
- The Tailscale step waits until the router is quiet. Tailscale is down for about 3 minutes while it switches. The Cloudflare remote page drops with it.
- Changes are paused until all are done. About 10 minutes in all.
- The card disappears 90 seconds after the last one finishes.
- Use the router's LAN address during this time. Tailscale and Cloudflare come back last.
- Checked on 4.11.4 and 4.11.5, both ways.

No `wget` with HTTPS? Run `opkg update && opkg install wget` first.
After any install or undo, reload the admin panel (Ctrl+F5, or Cmd+Shift+R on a Mac).

## What is in here

| Add-on | What it does |
| --- | --- |
| [Cloudflare Integration](#cloudflare-integration) | Dynamic DNS, and remote access to the admin page |
| [AdGuard sync](#adguard-sync) | Sync settings from another AdGuard Home |
| [Live traffic chart](#live-traffic-chart) | Last 3 minutes of speed, on the Internet page |
| [Network history](#network-history) | Latency and loss over time, on the Network Quality page |
| [Speedtest button](#speedtest-button) | Test each internet connection |
| [Tailscale updater](#tailscale-updater) | Update Tailscale, and stop a restart from rebooting the router |
| [Custom WAN MAC](#custom-wan-mac) | Type your own MAC address |
| [Data usage](#data-usage) | Data used per connection this month, with limits |
| [Tethering fix](#tethering-fix) | Devices behind the router look like the phone itself |
| [VPN watchdog](#vpn-watchdog) | Restart a VPN tunnel that has gone quiet |
| [Countries that skip the VPN](#countries-that-skip-the-vpn) | Local sites go straight out, the rest stays on the VPN |
| [Wake on LAN](#wake-on-lan) | A command that wakes a computer |
| [Trim features](#trim-features) | Remove menus and services you do not use |
| [UI fixes](#ui-fixes) | Dark mode follows your phone. Home Screen icon for iOS |
| [Terminal](#terminal) | A shell window in the admin panel |
| [Remove GoodCloud](#remove-goodcloud) | Remove the cloud and AstroWarp parts |

Every add-on:

- stays after a reboot, and after a firmware upgrade when "Keep settings" is on
- has a one-line undo
- can update itself with one line (`--update`)

Each section below hides its commands. Click **Commands** to open them.

---

## Cloudflare Integration

Dynamic DNS, and remote access to this admin page. One page: **Applications > Cloudflare Integration**.

1. Paste one Cloudflare API token.
2. Load your domains.
3. Turn on what you want.

| Feature | What it does |
| --- | --- |
| **Dynamic DNS** | Keeps a name on your domain pointed at this router. IPv4 only, not proxied. Checked every 5 minutes and when the internet reconnects. |
| **Remote access** | Opens the admin page from anywhere, like `router.yourdomain.com`. Uses a Cloudflare tunnel, so you open no ports. Makes and removes the tunnel, login rule and name for you. |

The tunnel program is 36 MB. It is downloaded once and checked before use.

### Protect it

Without protection, anyone on the internet can open your router's login page.

- Keep **Use Cloudflare Access login** on.
- List the emails that may log in.
- Cloudflare then sends a one-time code to that email before the router page loads.
- With **Skip the router password** on, you are signed in to the router right after.

So list only emails you trust. Whoever passes the Cloudflare login becomes full admin.

To test it, open the address in a private window. You should see the Cloudflare login, not the router. The page shows a red banner when protection is off.

### The token

Make it at Cloudflare: My Profile > API Tokens > Create Custom Token.

| You turn on | Permissions |
| --- | --- |
| Dynamic DNS | Zone: Zone: Read. Zone: DNS: Edit. |
| Remote access | The two above, plus Account: Cloudflare Tunnel: Edit and Account: Access: Apps and Policies: Edit. |
| Remote access with the Cloudflare login | Also Account: Access: Organizations, Identity Providers, and Groups: Read. |

Include your account and your domains under Resources.

![Token permissions](images/cloudflare-token.png)

The page checks the token. If a permission is missing, it tells you which one.
The Cloudflare login needs a free Zero Trust team. Make it once at one.dash.cloudflare.com.

The menu shows a green dot while it works, and an orange one when it does not.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/ci.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-integration.sh && sh /tmp/ci.sh
```
Undo (puts GL's Dynamic DNS back, and removes the tunnel, login rule and name from Cloudflare):
```sh
sh /etc/cloudflare/cloudflare-integration.sh uninstall
```
Update:
```sh
sh /etc/cloudflare/cloudflare-integration.sh --update
```
The script was once called `cloudflare-ddns.sh`. That name still works and forwards here.
</details>

---

## AdGuard sync

Sync settings from another AdGuard Home. Adds a box to **Applications > AdGuard Home**.

- Type the other AdGuard's address (like `http://192.168.1.2:3000`) and login. Press **Save**.
- Pick **Keep an exact copy** (syncs every 5 minutes to once a day) or **Sync once, then edit freely**.
- Syncs block and allow lists, custom rules, DNS settings, rewrites, blocked services, browsing security, parental control, safe search, access lists, clients, and query log and statistics settings.
- DHCP, certificates, ports, the login and the protection switch stay this router's own. So do the upstream DNS servers, unless you turn that on.
- The health card shows whether the other AdGuard answers, what differs, the last sync, the last check, and whether lookups work.
- A sync that breaks lookups is undone. **Restore my old settings** puts back what the router had before its first sync.
- Each run is in the system log: `logread -e adguard-sync`.
- Same sync engine as the travel router's (`ag-sync.uc` in nucbox-travel-router), written in Lua for this firmware.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/as.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/adguard-sync.sh && sh /tmp/as.sh
```
Undo (removes the box, puts back AdGuard's settings from before the first sync):
```sh
sh /etc/adguard-sync/adguard-sync.sh uninstall
```
Update:
```sh
sh /etc/adguard-sync/adguard-sync.sh --update
```
</details>

---

## Live traffic chart

A chart on the Internet page. Shows the last 3 minutes of download and upload on the connection in use.

- Already full when the page opens, on any device.
- Starts empty after a reboot.
- Cost: about 0.1% of the processor to record, 0.2% more while the page is open.
- Checked on a wired connection. Not yet checked on a Wi-Fi repeater uplink.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/lt.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/live-traffic.sh && sh /tmp/lt.sh
```
Undo (removes the chart, stops the recording):
```sh
sh /etc/live-traffic/live-traffic.sh uninstall
```
Update:
```sh
sh /etc/live-traffic/live-traffic.sh --update
```
</details>

---

## Network history

A History card on the **Network Quality** page. Shows latency and packet loss to the address that page checks, plus the WAN gateway latency as a second line.

- Views: last hour, 6 hours, or a day.
- Hover or touch the chart for the exact value and time.
- On the 6 and 24 hour views, a thin line marks the worst reading in each stretch, so short spikes show.
- The loss scale is stretched at the low end (0, 1, 5, 25, 100%), so a small blip stays visible.
- Changing the target on the page starts a fresh history.

How light it is:

- Sends no pings of its own. It writes down the answer the Network Quality service already gets, every 5 seconds.
- About 0.2% of the processor.
- Keeps about a day in memory (0.6 MB), so no flash wear.
- Opens fast on any device. The page answers in about 18 ms instead of 150 to 270 ms.
- Starts empty after a reboot.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/nh.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/network-history.sh && sh /tmp/nh.sh
```
Undo (removes the chart, stops the recording):
```sh
sh /etc/network-history/network-history.sh uninstall
```
Update:
```sh
sh /etc/network-history/network-history.sh --update
```
</details>

---

## Speedtest button

A Speedtest button on the Internet page. For Ethernet, Repeater, Tethering and Cellular. Shown only while that connection is up.

- Runs Ookla's official command line through that one connection.
- Shows live numbers in a dark window: a dial, download and upload, ping, your provider and the test server.
- Ookla's program is downloaded on the first test and checked against a fixed checksum. It is downloaded again after a firmware upgrade.
- Personal use only.
- A test uses real data. Over 1 GB on a fast connection.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/sw.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/speedtest-wan.sh && sh /tmp/sw.sh
```
Undo (removes the buttons):
```sh
sh /etc/speedtest-wan/speedtest-wan.sh uninstall
```
Update:
```sh
sh /etc/speedtest-wan/speedtest-wan.sh --update
```
</details>

---

## Tailscale updater

Two things in one add-on.

**1. Update Tailscale.**
- Replaces the firmware's Tailscale with the latest stable release.
- Checks the download. Goes back if it does not come online.
- Light on memory: the big files go straight to flash, not into RAM.
- Adds a Version row to the Tailscale page, with an Update button when a newer release is out.

**2. Reboot fix.**
- The router has a 31-second hardware watchdog.
- The firmware's Tailscale restart can take longer, so the router reboots.
- The fix makes the restart shorter: it skips a 10-second wait and reloads the firewall instead of rebuilding it.
- It is applied again after every firmware upgrade.

This used to be two scripts. `fix-tailscale-watchdog-reboot.sh` still works and forwards here.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/ut.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/update-tailscale.sh && sh /tmp/ut.sh
```
Undo (back to the firmware's Tailscale):
```sh
sh /etc/update-tailscale/update-tailscale.sh uninstall
```
Update:
```sh
sh /etc/update-tailscale/update-tailscale.sh --update
```
</details>

---

## Custom WAN MAC

Adds **Custom** to MAC Mode under Network > Ethernet Port > WAN settings.

Also shows a badge next to the WAN address: Factory, Clone, Custom or Random. Custom means the address belongs to no known device.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/cm.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/custom-mac.sh && sh /tmp/cm.sh install
```
Undo (puts the original menu back):
```sh
sh /etc/custom-mac/custom-mac.sh uninstall
```
Update:
```sh
sh /etc/custom-mac/custom-mac.sh --update
```
</details>

---

## Data usage

A card on the Internet page: what each connection used this month.

- Set a limit in GB per connection, and the day the month starts again. Press **Limits** on the card.
- Warns at 80% and 100%, on the card and in the system log. It only warns.
- Counts from the moment you install it. 1 GB is 1,000,000,000 bytes.
- Saved to flash every 15 minutes and on a restart. A power cut can lose up to 15 minutes.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/data-usage.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/data-usage.sh && sh /tmp/data-usage.sh install
```
Set a limit, or the day the count starts again:
```sh
sh /etc/data-usage/data-usage.sh limit phone 20
sh /etc/data-usage/data-usage.sh day 4
```
Undo:
```sh
sh /etc/data-usage/data-usage.sh uninstall
```
Update:
```sh
sh /etc/data-usage/data-usage.sh --update
```
</details>

---

## Tethering fix

Some phone plans treat tethered devices differently. This sets the TTL of outgoing traffic to 65 (and the IPv6 hop limit), so it leaves the phone at 64, like the phone's own traffic.

- On for a USB phone and a modem. Switch it on for the repeater when that is a phone's hotspot.
- Check your plan's rules on tethering.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/tether-fix.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/tether-fix.sh && sh /tmp/tether-fix.sh install
```
Pick the connections (phone, wifi, wired):
```sh
sh /etc/tether-fix/tether-fix.sh set wifi on
```
Undo:
```sh
sh /etc/tether-fix/tether-fix.sh uninstall
```
Update:
```sh
sh /etc/tether-fix/tether-fix.sh --update
```
</details>

---

## VPN watchdog

Looks at every WireGuard and AmneziaWG tunnel once a minute.

- No handshake for 4 minutes: it restarts that tunnel, and nothing else.
- Waits 5 minutes between two restarts of the same tunnel.
- Leaves the tunnel alone when the internet itself is down.
- If you set up more than one server for a tunnel, GL.iNet may move to the next one.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/vpn-watchdog.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/vpn-watchdog.sh && sh /tmp/vpn-watchdog.sh install
```
See the tunnels now:
```sh
sh /etc/vpn-watchdog/vpn-watchdog.sh check
```
Undo:
```sh
sh /etc/vpn-watchdog/vpn-watchdog.sh uninstall
```
Update:
```sh
sh /etc/vpn-watchdog/vpn-watchdog.sh --update
```
</details>

---

## Countries that skip the VPN

For devices in your VPN rules: sites in the countries you pick go straight out, everything else stays on the VPN.

- Uses GL.iNet's own address list on each VPN rule. A rule that already has a list is left alone.
- Works for all VPN rules, also ones that are off now.
- A fresh list every night, from ipdeny.com. The tunnels stay up while it changes.
- IPv4 only. It goes by where a server's address is registered, so a foreign site with a local server also skips the VPN.
- A new VPN rule picks up the list the next night, or at once with `refresh`.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/country-lists.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/country-lists.sh && sh /tmp/country-lists.sh install
```
Pick a country (any two-letter code), or get fresh lists now:
```sh
sh /etc/country-lists/country-lists.sh set vn on
sh /etc/country-lists/country-lists.sh refresh
```
Undo:
```sh
sh /etc/country-lists/country-lists.sh uninstall
```
Update:
```sh
sh /etc/country-lists/country-lists.sh --update
```
</details>

---

## Wake on LAN

Wakes a computer on the LAN from the terminal.

```sh
wol add nas aa:bb:cc:dd:ee:ff
wol nas
```

The computer must have Wake on LAN switched on, and be on the main LAN.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/wake-on-lan.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/wake-on-lan.sh && sh /tmp/wake-on-lan.sh install
```
Undo:
```sh
sh /etc/wake-on-lan/wake-on-lan.sh uninstall
```
Update:
```sh
sh /etc/wake-on-lan/wake-on-lan.sh --update
```
</details>

---

## Trim features

Removes what you do not use.

| Removed | Hidden |
| --- | --- |
| Mesh, OpenVPN Server, ZeroTier, Tor, Content Filter, Parental Control | Data Statistics, Network Storage |

The OpenVPN client and QoS stay.

Installing removes all of them. Then pick which ones to keep:

- **On the Add-ons page:** each feature has its own switch under Trim features.
- **On the router:** one at a time. Names: `mesh ovpnserver zerotier tor contentfilter parental stats storage`.

```sh
sh /etc/trim-features/trim-features.sh set mesh off   # keep Mesh (puts it back)
sh /etc/trim-features/trim-features.sh set mesh on    # remove Mesh again
```

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/tf.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/trim-features.sh && sh /tmp/tf.sh install
```
Undo (puts everything back from the firmware's own copy, then reboot):
```sh
sh /etc/trim-features/trim-features.sh uninstall
```
Update:
```sh
sh /etc/trim-features/trim-features.sh --update
```
</details>

---

## UI fixes

- The admin panel's **Default** theme stays light. It switches to the firmware's Dark colours when your phone or computer is in dark mode. Classic and Dark in the theme menu are unchanged.
- A Home Screen icon for iOS: a white router on a dark tile. Add the page to your Home Screen again to see it.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/st.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/system-theme.sh && sh /tmp/st.sh install
```
Undo (puts the original Default theme back):
```sh
sh /etc/system-theme/system-theme.sh uninstall
```
Update:
```sh
sh /etc/system-theme/system-theme.sh --update
```
</details>

---

## Terminal

Adds **System > Terminal**. A real terminal in the browser, with colours, arrow keys, Ctrl+C, vi and top.

- Sits behind the admin login. Opens nothing on the network.
- Every visit starts a fresh shell, as root.
- A shell ends by itself a few minutes after you leave.
- Up to four shells at once.
- On a phone, a row of Esc, Tab, Ctrl+C and arrow buttons helps.
- Needs internet when you install. The screen is drawn by xterm.js, downloaded once from jsdelivr and checked against a fingerprint.

**Bonus: the `cpu` command.** `top` is hard to read. `cpu` shows how busy the router is, its memory and the busiest programs in plain columns. `cpu -w` keeps updating (Ctrl+C to stop).

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/wt.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/web-terminal.sh && sh /tmp/wt.sh
```
Undo (removes the page and any open shell):
```sh
sh /etc/web-terminal/web-terminal.sh uninstall
```
Update:
```sh
sh /etc/web-terminal/web-terminal.sh --update
```
</details>

---

## Remove GoodCloud

Removes the cloud, remote terminal and AstroWarp parts, and hides the cloud button.

It is on the Add-ons page. It also puts itself back after a firmware upgrade, when the firmware brings those parts back.

**GL.iNet's November 2026 incident:** attackers used GoodCloud to run commands on routers. With these parts gone, that path is closed on your router.

- At every boot it stops the cloud programs first, then removes them.
- It does not clean an infected router. Check it, and reinstall with "Keep settings" off if it shows any sign.
- Still install GL.iNet's security firmware: 4.11.4 or newer for the GL-MT3000.

<details>
<summary><b>Commands</b></summary>

Install:
```sh
wget -qO /tmp/rg.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/remove-goodcloud.sh && sh /tmp/rg.sh install
```
Undo (puts them back from the firmware's own copy, then reboot):
```sh
sh /etc/remove-goodcloud/remove-goodcloud.sh uninstall
```
Update:
```sh
sh /etc/remove-goodcloud/remove-goodcloud.sh --update
```
</details>

---

## The Add-ons page itself

- Undo (removes the page; the add-ons it installed stay):
  ```sh
  sh /etc/glinet-addons/addons.sh uninstall
  ```
- Update:
  ```sh
  sh /etc/glinet-addons/addons.sh --update
  ```
- The list comes from `addons.json` in this folder. A new add-on shows up on the page once it is listed there.
- Rules for writing an add-on: [RULES.md](RULES.md).
