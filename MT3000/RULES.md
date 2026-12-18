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

How it works, the same in every script:
- It downloads the script to `/tmp` first and checks that it came down whole (starts as a shell script, ends with the closing `esac`, passes `sh -n`). If the download fails or is cut short, nothing on the router is changed.
- It then runs the script's own install action from the new copy, which also replaces the copy in `/etc/<add-on>/`. Running it when already on the latest version just applies it again.
- `update-tailscale.sh` is the one that differs: `--update` there refreshes the script, its boot hook and the Update button, and does not swap or restart Tailscale. Updating Tailscale itself is still `sh /etc/update-tailscale/update-tailscale.sh`.

A new add-on is not finished without it. Copy the `self_update` block from any existing script, and add `--update` to the usage line, the usage comment at the top and the readme section.

## 7. Claude updates the router with `--update`, nothing else
When Claude updates an add-on on the router, it always runs `sh /etc/<add-on>/<add-on>.sh --update`. It never copies files over by hand and never reruns the readme install line for an add-on that is already there. That way every update also tests the flag itself, and a bug in it shows up straight away. If `--update` fails, the script gets fixed and pushed; it is not worked around.

The one exception is the first time: an add-on that is not on the router yet, or a copy so old it has no `--update`, is installed once with its readme install line. After that it is `--update` every time.

## 8. Push, check, then update the router
After a change: commit, push, check the file as GitHub serves it (GitHub's raw links can show an older copy for a few minutes, so compare against the commit if they differ), then run `--update` on the router and check the result there. Do not leave a hand-copied version running on the router.

## Related
- The GoodCloud removal script exists twice: `scripts/remove-goodcloud.sh` in this repo and the fork `kinhsman/glinet-remove-goodcloud`. A change goes to both.
- Only the MT3000 is supported here, not the Mudi 7.
