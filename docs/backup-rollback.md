# Backup, update and rollback

Nothing here needs a service stop: `bulkvpn-deploy.sh` is a run-once tool.

## What exists where

| Where | What | Source of truth |
|---|---|---|
| pve `/root/bulkvpn`, pve-1 `/root/bulkvpn` | `bulkvpn-deploy.sh` + `assets/` (copies, not git checkouts) | this repo |
| Each Proxmox node, `/root/bulkvpn-<YYYYmmdd-HHMMSS>.log` | log of every run | none (keep or delete) |
| Each protected guest | the kill-switch files listed below | pushed by the script |

Only the host copy is "installed" by hand. The guests get their files from whatever script version last ran with them as a target.

## Host copy

### Backup and update

```bash
ID=$(date +%Y%m%d)
cp -a /root/bulkvpn /root/bulkvpn.bak-$ID
# replace /root/bulkvpn/bulkvpn-deploy.sh and /root/bulkvpn/assets/ with the repo's
bash -n /root/bulkvpn/bulkvpn-deploy.sh
DRY_RUN=1 /root/bulkvpn/bulkvpn-deploy.sh
```

`cp -a` keeps modes and timestamps. Use a unique `<id>` (a date, or date plus a letter) so an older backup is never overwritten. Replacing the files does not touch any guest.

### Rollback

```bash
mv /root/bulkvpn /root/bulkvpn.failed-$ID
cp -a /root/bulkvpn.bak-$ID /root/bulkvpn
```

Delete the `.bak-*` and `.failed-*` directories once the new copy has run cleanly.

### What a host rollback does not undo

Running the script is what changes guests. If a run with `FORCE_REDEPLOY=1` already rewrote a guest, restoring the old host copy does not revert that guest. Re-run the old script with `FORCE_REDEPLOY=1` to push the old files back, or remove the kill-switch from the guest (below). `push_file` writes atomically (temp file, `nft -c` for the ruleset, then `mv`), so a failed push leaves the previous file in place.

## Guest side: remove the kill-switch from one guest

Files and state the deploy creates in a guest (from `deploy_killswitch` and the `CMD_*` strings in `bulkvpn-deploy.sh`):

| Item | Path / name |
|---|---|
| rotate/watchdog script | `/usr/local/bin/mullvad-rotate.sh` |
| nft ruleset file | `/etc/nftables.d/mullvad-killswitch.nft` |
| units | `/etc/systemd/system/mullvad-killswitch.service`, `mullvad-healthcheck.service`, `mullvad-healthcheck.timer` |
| loaded nft table | `inet mullvad_killswitch` |
| runtime ip rules | priority 5200 (`LAN_BYPASS_PRIO`), `to <lan> lookup main` |
| Tailscale exit node | set by the rotator |
| rotator log | `/var/log/mullvad-rotate.log` |

Teardown, in the safe order (open egress before clearing the exit node). Run in the guest, or via `pct exec <ctid> -- bash -c '...'` / `qm guest exec <vmid> -- bash -c '...'` from the node:

```bash
systemctl disable --now mullvad-healthcheck.timer mullvad-healthcheck.service mullvad-killswitch.service 2>/dev/null
nft list tables | grep -i mullvad | while read _ fam name; do nft delete table $fam $name; done
tailscale set --exit-node= --exit-node-allow-lan-access=false
while ip rule show | grep -q "^5200:"; do ip rule del priority 5200; done
rm -f /usr/local/bin/mullvad-rotate.sh /var/log/mullvad-rotate.log /etc/nftables.d/mullvad-killswitch.nft \
      /etc/systemd/system/mullvad-killswitch.service \
      /etc/systemd/system/mullvad-healthcheck.service \
      /etc/systemd/system/mullvad-healthcheck.timer
systemctl daemon-reload
```

Tailscale stays installed and enrolled. The `/etc/nftables.d/` file must go too: the unit is coupled to `nftables.service`, and leaving the file lets a later nftables reload bring the table back. A torn-down guest counts as unprotected, so the next plain run of the script redeploys to it unless it is deselected.

How this was checked (honest scope): the list of files, units, table name and priority comes from **reading the script** (`deploy_killswitch`, `CMD_PROTECTED`, `CMD_ENABLE`, `LAN_BYPASS_PRIO`). The table load/delete step was **run for real** in a throwaway user+network namespace (`unshare -rn`) with the repo's real `assets/nftables/mullvad-killswitch.nft`: after loading, `nft list tables` showed `inet mullvad_killswitch`; after the `nft delete table` loop it listed nothing. The systemd, `tailscale` and `ip rule` steps were **not executed** (no guest, no tailscaled, the bats stubs do not model teardown). No live guest was touched.

## Exercise log

### 2026-12-11: host-copy backup/restore on a scratch directory

Done under a scratch dir (not `/root`), with `bulkvpn-deploy.sh` and `assets/` from `main` at 621d789 as `bulkvpn/`.

1. Recorded `sha256sum` of every file.
2. `cp -a bulkvpn bulkvpn.bak-20261211`: ok.
3. Simulated an update: appended a line to the script and to `assets/mullvad-rotate.sh`, added a stray file `assets/stray`. `bash -n` on the script: ok.
4. Rollback: `mv bulkvpn bulkvpn.failed-20261211 && cp -a bulkvpn.bak-20261211 bulkvpn`.
5. Compared checksums of the restored tree to step 1: identical, and the stray file was gone. Script mode 755 preserved.

Not exercised: `DRY_RUN=1` against a real node, and anything on pve or pve-1.
