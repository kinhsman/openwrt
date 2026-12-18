# Rules for MT3000 add-ons

How every add-on for the GL-MT3000 (Beryl AX) in this folder is built and kept up to date. The list of add-ons, with their install and undo lines, is in the [readme](README.md).

## 1. Every add-on is a script in this folder
Any addition to the admin panel, or any other custom change to the router, is an install script in `MT3000/` of this repo. Applying it by hand on the router is not enough: if it is not here, it does not exist.

Look at `custom-mac.sh` for a small example.

## 2. It survives reboots and firmware upgrades
After a reboot, and after a firmware upgrade with "Keep settings" on, the add-on is still there and still working. If the firmware upgrade overwrites a file the add-on changed, the add-on puts its change back by itself.

## 3. It has a one-line undo that really undoes it
Undo puts the router back as it was before the install. Stopping the add-on from being applied again is not an undo: whatever it changed has to be restored.

## 4. It is installed with one line
The install is one `wget ... && sh ...` line that runs on the router and needs nothing else.

## 5. It is in the readme
Each add-on has a section in [README.md](README.md) saying what it does in plain words, with its install line and its undo line.

## 6. It has an `--update` flag
`--update` fetches the latest version of the script from GitHub (`kinhsman/openwrt`, branch `main`) and reapplies it, so updating is one command on the router and never a hand-copy of files:

```sh
sh /etc/<add-on>/<add-on>.sh --update
```

Status: no script has `--update` yet. They take plain words (`check`, `install`, `uninstall`) and `update-tailscale.sh` has an `update` word that updates Tailscale itself, not the script. Adding the flag to all of them is still to do.

## 7. Push, then check the live file
After a change: commit, push, then check the file as GitHub serves it. Install on the router from GitHub with the readme line, as a user would. Do not leave a hand-copied version running on the router.

## Related
- The GoodCloud removal script exists twice: `scripts/remove-goodcloud.sh` in this repo and the fork `kinhsman/glinet-remove-goodcloud`. A change goes to both.
- Only the MT3000 is supported here, not the Mudi 7.
