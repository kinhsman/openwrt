# Scripts for OpenWRT
## Prerequisites:
Ensure `wget` is installed

```bash
opkg update
opkg install wget
```

---
## OpenWRT Ookla Speedtest Installer

   ```
   wget -qO- https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/speedtest-install.sh | ash
   ```
   ```
   speedtest
   ```

---
## OpenWRT Import and Replace Wireguard config of a VPN Concentrator
   ```sh
   wget -O /usr/bin/import_wg https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/import_wg.sh && chmod +x /usr/bin/import_wg
   ```
   ***Usage:*** ensure the file `wg0.conf` file is obtained before running the import command
   ```
   import_wg wg0.conf
   ```

---
## Auto Restart VPN upon ping loss
   ```sh
   wget -O /usr/bin/vpn_auto_restart https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/vpn_ping_check_and_restart.sh && chmod +x /usr/bin/vpn_auto_restart || echo "Error: Script download or setup failed."
   ```


   STOP: modify the PING destination within the script
   ```
   nano /usr/bin/vpn_auto_restart
   ```
   ```
   (crontab -l 2>/dev/null; echo "* * * * * /usr/bin/vpn_auto_restart") | crontab - && /etc/init.d/cron restart
   ```

   Check Cron Status
   ```
   /etc/init.d/cron status
   ```
   Check logs
   ```
   logread | grep PingCheck
   ```

---
## Tailscale updater script
   ```sh
   wget -O /usr/sbin/update_tailscale https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/update_tailscale.sh && chmod +x /usr/sbin/update_tailscale || echo "Error: Script download or setup failed."
   ```



---
## GL.iNet: Remove GoodCloud and AstroWarp
Run on the router. It removes them again after firmware upgrades, as long as "Keep settings" is on.
   ```sh
   wget -qO /tmp/rg.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/scripts/remove-goodcloud.sh && sh /tmp/rg.sh install
   ```
   To stop it
   ```sh
   sh /etc/remove-goodcloud/remove-goodcloud.sh uninstall
   ```

Checked on GL-MT3000 4.11.4 firmware in an emulator. Based on [Thaad-QR/glinet-remove-goodcloud](https://github.com/Thaad-QR/glinet-remove-goodcloud).

---
## GL-MT3000: type your own WAN MAC address
Adds "Custom" to MAC Mode under Network > Ethernet Port > WAN settings. Also shows a Factory / Clone / Custom / Random badge next to the WAN address. Custom means the address belongs to no known device. Built against firmware 4.11.4 and kept through upgrades when "Keep settings" is on.
   ```sh
   wget -qO /tmp/cm.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/custom-mac.sh && sh /tmp/cm.sh install
   ```
   To put the original menu back
   ```sh
   sh /etc/custom-mac/custom-mac.sh uninstall
   ```

---
## GL-MT3000: remove features you do not use
Removes Mesh, OpenVPN Server, ZeroTier, Tor, Content Filter and Parental Control, and hides Data Statistics. Built against firmware 4.11.4 and redone after upgrades when "Keep settings" is on. The OpenVPN client and QoS stay.
   ```sh
   wget -qO /tmp/tf.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/trim-features.sh && sh /tmp/tf.sh install
   ```
   To stop redoing it (removed features come back with a firmware upgrade or factory reset)
   ```sh
   sh /etc/trim-features/trim-features.sh uninstall
   ```

---
## GL-MT3000: update Tailscale to the latest
Replaces the firmware's Tailscale with the latest stable release, checks the download, and goes back if it does not come online. Also adds a Version row to the Tailscale page of the admin panel, with an Update button when a newer release is out. Redone after firmware upgrades when "Keep settings" is on.
   ```sh
   wget -qO /tmp/ut.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/update-tailscale.sh && sh /tmp/ut.sh
   ```
   To go back to the firmware's Tailscale
   ```sh
   sh /etc/update-tailscale/update-tailscale.sh uninstall
   ```

---
## GL-MT3000: Cloudflare DDNS instead of GL's Dynamic DNS
Removes GL's Dynamic DNS and puts a new page at Applications > Dynamic DNS: paste your own API token (the page shows how to make one), load your domains, pick one and a name. Checked every 5 minutes and when the internet reconnects. IPv4 only, not proxied. Comes back after firmware upgrades when "Keep settings" is on.
   ```sh
   wget -qO /tmp/cd.sh https://raw.githubusercontent.com/kinhsman/openwrt/main/MT3000/cloudflare-ddns.sh && sh /tmp/cd.sh
   ```
   To remove it and get GL's Dynamic DNS back
   ```sh
   sh /etc/cloudflare-ddns/cloudflare-ddns.sh uninstall
   ```
