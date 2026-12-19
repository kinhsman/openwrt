# GL-MT3000 (Beryl AX) add-ons

Scripts for GL.iNet firmware 4.x, built and checked on 4.11.4.

Every script here:
- is run on the router with one line,
- stays in place after a reboot, and after a firmware upgrade when "Keep settings" is on,
- has a one-line undo,
- updates itself with one line (`--update`, in each section below).

If the router has no `wget` with HTTPS support, run `opkg update && opkg install wget` first.
After installing or undoing, reload the admin panel with Ctrl+F5 (Cmd+Shift+R on a Mac).

## Add-ons (one page for all of them)
One page at Applications > Add-ons. Every add-on in this folder is a switch: on installs it, off removes it. The router checks GitHub once a day and shows "N updates available". Nothing installs by itself. You press **Update all**, or **Update** on one row. Turning off Cloudflare Integration or Trim features asks first.

The add-ons stay separate scripts, so their own one-line installs below still work. The list comes from `addons.json` in this folder. A new add-on shows up on the page after you add it there.

```sh
wget -qO /tmp/ao.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/addons.sh && sh /tmp/ao.sh
```
Undo (removes the page; the add-ons it installed stay):
```sh
sh /etc/glinet-addons/addons.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/glinet-addons/addons.sh --update
```

## Cloudflare Integration (Dynamic DNS and remote access)
Removes GL's Dynamic DNS and puts one page at Applications > Cloudflare Integration. Paste one Cloudflare API token (the page shows how to make it), load your domains, then turn on what you want. Each switch has its own domain and name.

- **Dynamic DNS:** keeps a name on your domain pointed at this router. Checked every 5 minutes and when the internet reconnects. IPv4 only, not proxied.
- **Remote access:** opens this admin page from anywhere, at an address like `router.yourdomain.com`. It uses a Cloudflare tunnel, so you open no ports. The add-on makes the tunnel, the login rule and the name for you, and removes them when you turn it off. The tunnel program is 36 MB and is downloaded once (it is checked before use).

**Protect it (do this).** Without it, anyone on the internet can open your router's login page. Keep "Cloudflare login first" on and list the emails that may log in. Cloudflare then asks for a one-time code sent to that email before the router page even loads. With "Skip the router password" on, you are signed in to the router straight after that. So only list emails you trust: whoever passes the Cloudflare login becomes full admin. To check it, open the address in a private window. You should see the Cloudflare login, not the router. The page shows a red banner when this is off.

**The token.** Make it at Cloudflare under My Profile > API Tokens > Create Custom Token. Give it the permissions for what you turn on:

| Feature | Permissions |
| --- | --- |
| Dynamic DNS | Zone, Zone, Read and Zone, DNS, Edit |
| Remote access | the two above, plus Account, Cloudflare Tunnel, Edit and Account, Access: Apps and Policies, Edit |
| Remote access with the Cloudflare login | also Account, Access: Organizations, Identity Providers, and Groups, Read |

Include your account and your domains under Resources. A token with every permission looks like this:

![Token permissions](images/cloudflare-token.png)

The page checks the token for you. If something is missing it says exactly which permission to add. Remote access with the login also needs a free Cloudflare Zero Trust team, which you make once at one.dash.cloudflare.com.

The menu shows a green dot while it works and an orange one when it does not.

The script used to be called `cloudflare-ddns.sh`. That name still works and forwards to this one, so older installs keep updating.

```sh
wget -qO /tmp/ci.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-integration.sh && sh /tmp/ci.sh
```
Undo (puts GL's Dynamic DNS back, and removes the tunnel, login rule and name from Cloudflare):
```sh
sh /etc/cloudflare/cloudflare-integration.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/cloudflare/cloudflare-integration.sh --update
```

## Copy settings from another AdGuard Home
Adds a box to Applications > AdGuard Home: type your other AdGuard Home's address and login, then "Save and sync", with an optional hourly repeat. It copies DNS servers and names, shortcuts (DNS rewrites) and, only if you turn it on, custom blocking rules. Blocklists on this router are left alone. Each change is checked first and undone if DNS stops working. AdGuard restarts only when something changed.

```sh
wget -qO /tmp/as.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/adguard-sync.sh && sh /tmp/as.sh
```
Undo (removes the box and puts AdGuard's earlier settings back):
```sh
sh /etc/adguard-sync/adguard-sync.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/adguard-sync/adguard-sync.sh --update
```

## Live traffic chart
A chart on the Internet page with the last 3 minutes of download and upload on the connection in use. The router keeps those 3 minutes in memory, so the chart is already full when the page opens, on any device; it starts empty after a reboot. Cost on the MT3000: about 0.1% of the processor to record, 0.2% more while the page is open. The numbers were checked on a wired connection, not yet on a Wi-Fi repeater uplink.

```sh
wget -qO /tmp/lt.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/live-traffic.sh && sh /tmp/lt.sh
```
Undo (removes the chart and stops the recording):
```sh
sh /etc/live-traffic/live-traffic.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/live-traffic/live-traffic.sh --update
```

## History chart on the Network Quality page
Adds a History card to the Network Quality page: latency and packet loss to the address that page checks (the "Internet reachability target"), for the last hour, 6 hours or day, with the WAN gateway latency as a second line. Hover or touch the chart for the exact value and time; on the 6 hour and 24 hour views a thin line marks the worst reading in each stretch, so short spikes are not averaged away. The loss scale is stretched at the low end (labels 0, 1, 5, 25 and 100 %, spaced as on GL.iNet and UniFi style charts) so a small blip stays visible. It sends no pings of its own. The Network Quality service already pings that address every second; this only writes down its answer every 5 seconds (measured cost: about 0.2% of the processor). The router keeps about a day of it in memory (about 0.6 MB, no flash wear), so the chart is already full when the page opens, on any device; it starts empty after a reboot. Every 30 seconds it also prepares the 6 hour and 24 hour views (about 40 ms of work), so the router answers the page in about 18 ms instead of 150 to 270 ms. If you change the target on the page, the chart starts a fresh history for the new address.

```sh
wget -qO /tmp/nh.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/network-history.sh && sh /tmp/nh.sh
```
Undo (removes the chart and stops the recording):
```sh
sh /etc/network-history/network-history.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/network-history/network-history.sh --update
```

## Speedtest on each connection
Puts a Speedtest button on the Internet page for Ethernet, Repeater, Tethering and Cellular, shown only while that connection is up. It runs Ookla's official command line through that one connection and shows the numbers live in a dark window styled like Ookla's own page (a dial, download and upload tiles, ping, your provider and the test server). Ookla's program is downloaded from Ookla on the first test and checked against a fixed checksum; it is for personal use. A test uses real data, over 1 GB on a fast connection.

```sh
wget -qO /tmp/sw.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/speedtest-wan.sh && sh /tmp/sw.sh
```
Undo (removes the buttons):
```sh
sh /etc/speedtest-wan/speedtest-wan.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/speedtest-wan/speedtest-wan.sh --update
```

## Stop a Tailscale restart from rebooting the router
The router has a 31-second hardware watchdog. The firmware's Tailscale restart can take longer than that and reboot the router. This makes the restart shorter: it skips a 10-second wait and reloads the firewall instead of rebuilding it. Run it after installing "Update Tailscale to the latest" below, or on its own.

```sh
wget -qO /tmp/ft.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/fix-tailscale-watchdog-reboot.sh && sh /tmp/ft.sh
```
Undo (puts the firmware's file back):
```sh
sh /etc/fix-tailscale-watchdog/fix-tailscale-watchdog-reboot.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/fix-tailscale-watchdog/fix-tailscale-watchdog-reboot.sh --update
```

## Update Tailscale to the latest
Replaces the firmware's Tailscale with the latest stable release, checks the download, and goes back if it does not come online. Also adds a Version row to the Tailscale page, with an Update button when a newer release is out.

```sh
wget -qO /tmp/ut.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/update-tailscale.sh && sh /tmp/ut.sh
```
Undo (goes back to the firmware's Tailscale):
```sh
sh /etc/update-tailscale/update-tailscale.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/update-tailscale/update-tailscale.sh --update
```

## Type your own WAN MAC address
Adds "Custom" to MAC Mode under Network > Ethernet Port > WAN settings, and shows a Factory / Clone / Custom / Random badge next to the WAN address. Custom means the address belongs to no known device.

```sh
wget -qO /tmp/cm.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/custom-mac.sh && sh /tmp/cm.sh install
```
Undo (puts the original menu back):
```sh
sh /etc/custom-mac/custom-mac.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/custom-mac/custom-mac.sh --update
```

## Remove features you do not use
Removes Mesh, OpenVPN Server, ZeroTier, Tor, Content Filter and Parental Control, and hides Data Statistics and Network Storage. The OpenVPN client and QoS stay.

The install removes all of them. Then pick which to keep: on the Add-ons page, each one has its own switch under Trim features. Or on the router, one at a time (names: `mesh ovpnserver zerotier tor contentfilter parental stats storage`):
```sh
sh /etc/trim-features/trim-features.sh set mesh off   # keep Mesh (puts it back)
sh /etc/trim-features/trim-features.sh set mesh on    # remove Mesh again
```

```sh
wget -qO /tmp/tf.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/trim-features.sh && sh /tmp/tf.sh install
```
Undo (puts the features back from the firmware's own copy, then reboot):
```sh
sh /etc/trim-features/trim-features.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/trim-features/trim-features.sh --update
```

## Make the Default theme follow your phone or computer
The admin panel theme "Default" stays light, and switches to the firmware's Dark colours when the device you open it on is in dark mode. Classic and Dark in the theme menu are unchanged.

```sh
wget -qO /tmp/st.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/system-theme.sh && sh /tmp/st.sh install
```
Undo (puts the original Default theme back):
```sh
sh /etc/system-theme/system-theme.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/system-theme/system-theme.sh --update
```

## A shell window in the admin panel
Adds System > Terminal: a real terminal in the browser, with colours, arrow keys, Ctrl+C, vi and top. It sits behind the admin login and opens nothing on the network. Every visit starts a fresh shell (as root), and it ends by itself a few minutes after you leave. Up to four shells at once. The screen is drawn by xterm.js, downloaded once from jsdelivr and checked against a fingerprint before use, so the router needs internet when you install. On a phone, a row of Esc, Tab, Ctrl+C and arrow buttons helps with the keyboard.

It also adds a `cpu` command, because `top` is hard to read: `cpu` shows how busy the router is, its memory and the busiest programs in plain columns, and `cpu -w` keeps updating (Ctrl+C to stop).

```sh
wget -qO /tmp/wt.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/web-terminal.sh && sh /tmp/wt.sh
```
Undo (removes the page and any open shell):
```sh
sh /etc/web-terminal/web-terminal.sh uninstall
```
Update to the newest version from GitHub:
```sh
sh /etc/web-terminal/web-terminal.sh --update
```

## Remove GoodCloud and AstroWarp
Removes the cloud, remote terminal and AstroWarp parts and hides the cloud button.

```sh
wget -qO /tmp/rg.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/remove-goodcloud.sh && sh /tmp/rg.sh install
```
Undo (puts them back from the firmware's own copy, then reboot):
```sh
sh /etc/remove-goodcloud/remove-goodcloud.sh uninstall
```

Based on [Thaad-QR/glinet-remove-goodcloud](https://github.com/Thaad-QR/glinet-remove-goodcloud).
