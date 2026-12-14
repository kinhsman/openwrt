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
   To undo (puts it all back, then reboot)
   ```sh
   sh /etc/remove-goodcloud/remove-goodcloud.sh uninstall
   ```

Checked on GL-MT3000 4.11.4 firmware in an emulator. Based on [Thaad-QR/glinet-remove-goodcloud](https://github.com/Thaad-QR/glinet-remove-goodcloud).

---
## GL-MT3000 (Beryl AX) add-ons
Cloudflare DDNS, AdGuard Home sync, a speed test per connection, Tailscale updates, your own WAN MAC and removing unused features, each with a one-line install and undo: [MT3000 readme](MT3000/README.md).
