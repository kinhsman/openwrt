# Rules for MT3000 add-ons

The add-ons and their install lines are in the [readme](README.md).

1. **Every add-on is a script in this folder.** Not just a change made by hand on the router. Example: `custom-mac.sh`.
2. **It survives reboots and firmware upgrades.**
3. **It has a one-line undo that really puts things back.** Not just "stop applying it".
4. **It has a one-line install.**
5. **It has a section in the readme.** What it does, its install line, its undo line, its update line.
6. **It has an `--update` flag.** It gets the latest copy from GitHub and applies it again. A bad download changes nothing.
   ```sh
   sh /etc/<add-on>/<add-on>.sh --update
   ```
   `update-tailscale.sh` is the exception: it never touches Tailscale itself.
7. **Claude updates the router with `--update` only.** Never by copying files. That tests the flag every time. If it fails, fix the script. The first install of a new add-on uses the readme line, once.
8. **Push, check, then update the router.** Commit, push, check GitHub has it, run `--update`, check the router.
9. **It is listed in `addons.json`.** That is how it shows up on the Add-ons page, with a switch.
10. **Heavy work at boot takes its turn.** After a firmware upgrade every add-on puts itself back at once. Anything that installs or removes packages, or downloads a lot, waits for its turn first (`wait_turn` and `end_turn`, see `trim-features.sh`), and retries for a while if it fails. It also drops a marker in `/tmp/addons-boot.q/<name>` while it is queued, so the page can say "Waiting". Anything that restarts a service (Tailscale) also waits until the router is quiet. Otherwise the router is overloaded for many minutes and the work can fail. The Add-ons page shows which add-ons are still putting themselves back.
