# tailscale-mullvad-bulk-deploy

**Bulk-deploy the Tailscale + Mullvad fail-closed kill-switch across every LXC container and VM on a Proxmox VE node — in one command.**

`bulkvpn-deploy.sh` (the script keeps its original `bulkvpn` name) walks every *running* guest on a Proxmox node and, for any guest that isn't already protected, it installs Tailscale (if missing), enrolls it into your tailnet, then deploys and schedules the [Mullvad kill-switch](https://github.com/thelorax1775/tailscale-mullvad-killswitch): an nftables fail-closed egress firewall plus a self-healing exit-node rotator on a 15-minute timer. Re-runs are idempotent — already-protected guests are skipped.

It combines two upstream projects by [@thelorax1775](https://github.com/thelorax1775):

- **[tailscale-mullvad-killswitch](https://github.com/thelorax1775/tailscale-mullvad-killswitch)** — the per-host fail-closed setup (nftables ruleset + `mullvad-rotate.sh` + systemd units). Its files are vendored in [`assets/`](assets/), extended here with templated LAN subnets, a LAN-bypass `ip rule` in `mullvad-rotate.sh`, and a `forward` chain in the nftables ruleset (not in upstream yet).
- **[tailscale-bulk-join](https://github.com/thelorax1775/tailscale-bulk-join)** (formerly TailAdjuster) — the bulk "scan every LXC/VM on a Proxmox node and act on each" pattern. The enumeration, `pct exec` / `qm guest exec` mechanics, TUN handling, and idempotency checks follow it.

## Features

- One command per Proxmox node: covers running LXC containers and QEMU VMs.
- Installs and enrolls Tailscale where it is missing, then deploys the Mullvad fail-closed kill-switch.
- Fail-closed ordering: the drop-policy firewall is loaded only after Tailscale is up and a Mullvad exit node is visible.
- Auto-detects each guest's LAN and keeps guests reachable to each other on the LAN.
- Interactive guest picker (`whiptail`), or `SELECT_GUESTS` for automation.
- Idempotent re-runs, `DRY_RUN=1` preview, `FORCE_REDEPLOY=1` to roll out changes.
- Self-contained: assets are embedded in the script, nothing is fetched into guests after the firewall is up.

## What it does per guest

```
enumerate running LXC + VMs on the node
  pre-scan: union every running guest's LAN subnet(s)       [all-guests reachability]
            from host-side config only; unselected guests are never entered
  └─ for each guest:
       already protected?          → SKIP
       not systemd-based?          → SKIP (warn)  [kill-switch ships as systemd units]
       Tailscale Running?          → use it as is
       never on a tailnet?         → install (if missing) + enroll (needs TS_AUTHKEY,
                                     else FAIL for this guest only)
       has Tailscale state but not
       confirmed Running?          → SKIP (warn) — never rebooted or re-enrolled
       no Mullvad exit node seen?  → SKIP (no endpoint to protect with; never fail-close)
       deploy kill-switch:
         push 5 assets, template LAN subnet(s) (own + all guests) + country filter,
         enable boot firewall, start 15-min self-heal timer,
         kick a first rotation to select a verified exit node
       verify firewall loaded + timer active → SUCCESS
```

- **LXC** guests are driven with `pct exec`; assets are written with a base64 pipe (works for unprivileged containers).
- **VMs** are driven via the QEMU guest agent (`qm guest exec`) — the VM must have **qemu-guest-agent** installed and running, or it is skipped.

## Requirements

**On the Proxmox host:** run as `root`; `pvesh`, `pct`, `qm`, `jq`, and `base64` (all standard on PVE).

**In each guest that should be protected:**
- systemd (Alpine/OpenRC guests are detected and skipped);
- reachable egress *at deploy time* (the kill-switch is only loaded after Tailscale is up);
- VMs additionally need qemu-guest-agent.

## Usage

Run it directly on the Proxmox host as `root` (no `sudo` needed):

```bash
# with an auth key, so guests that aren't on the tailnet yet can be enrolled
TS_AUTHKEY=tskey-auth-xxxxxxdeploy ./bulkvpn-deploy.sh

# without one: fine when every selected guest is already on the tailnet;
# any guest that would need enrollment is reported as FAILED and left alone
./bulkvpn-deploy.sh

# see what it would do, change nothing (see "Dry run" below)
DRY_RUN=1 SELECT_GUESTS="101 102 205" ./bulkvpn-deploy.sh

# pick which guests to deploy to: on a terminal you get an interactive
# checklist (whiptail) of the running containers/VMs; toggle with Space, Enter
# confirms. All are pre-checked, so plain Enter = every running guest.
TS_AUTHKEY=tskey-... ./bulkvpn-deploy.sh

# or name the guests up-front (skips the menu — good for automation): a
# space/comma-separated list of vmids
SELECT_GUESTS="101 102 205" TS_AUTHKEY=tskey-... ./bulkvpn-deploy.sh

# pin exit nodes to a country; also allow an extra subnet on top of the
# auto-detected LAN (e.g. a separate management VLAN)
TS_AUTHKEY=tskey-... \
  MULLVAD_COUNTRY_FILTER=USA \
  MULLVAD_LAN_SUBNET=10.0.10.0/24 \
  ./bulkvpn-deploy.sh

TS_AUTHKEY=tskey-... \
  MULLVAD_COUNTRY_FILTER=USA \
  MULLVAD_PREFERRED_NODE=us-bos-wg-101.mullvad.ts.net \
  ./bulkvpn-deploy.sh

# re-run on the same node to roll out an updated ruleset / config to guests
# that were already protected by an earlier run
FORCE_REDEPLOY=1 TS_AUTHKEY=tskey-... ./bulkvpn-deploy.sh
```

### Choosing which guests get the kill-switch

By default the deploy targets **every running** container and VM on the node.
To pick a subset:

- **Interactively**: run it from a terminal without setting `SELECT_GUESTS` and
  you get a `whiptail` checklist of the running guests (Space toggles, Enter
  confirms). Everything is pre-checked, so a plain Enter keeps the deploy-to-all
  behavior. If `whiptail` isn't installed it falls back to a numbered text
  prompt. Cancel / an empty selection deploys to nothing.
- **Non-interactively**: set `SELECT_GUESTS` to a space/comma-separated list of
  vmids (e.g. `SELECT_GUESTS="101 102 205"`) to skip the menu — ideal for
  automation. Unknown or stopped ids are warned about and ignored. When
  `SELECT_GUESTS` is unset **and** there's no terminal (cron, a pipe), it deploys
  to every running guest, exactly as before.

The selection controls *which guests are touched at all*. Only selected guests
are ever entered (`pct exec`, `qm guest exec`) or queried through the QEMU guest
agent. The cross-guest LAN pre-scan still covers every running guest so a
protected guest stays reachable to all the others, selected or not, but for
unselected guests it reads only host-side state: the guest's Proxmox config
(`pct config` / `qm config`: the `ip=` of each `netN` line, or a VM's cloud-init
`ipconfigN`) and, when no static address is configured, the host's own subnet on
the bridge (or `bridge.tag` VLAN interface) the NIC is attached to. For selected
VMs it also asks the guest agent for its addresses (`qm guest cmd <vmid>
network-get-interfaces`, read-only; `MULLVAD_LAN_AGENT_QUERY=0` turns that off).
Only private (RFC1918) subnets are taken from the pre-scan; anything else is
logged and ignored, so a router VM's WAN bridge can't punch a hole in every
guest's firewall. Use `MULLVAD_LAN_SCAN_EXCLUDE` to leave specific guests (a
router VM, say) out of the pre-scan entirely.

### Dry run

`DRY_RUN=1` walks the selected guests through the same checks a real run makes,
in the same order, and stops short of every change. Per guest it reports the
outcome a real run would have:

| Dry-run line | Meaning |
|---|---|
| `WOULD deploy — LAN kept reachable: { … }` | Tailscale is `Running` and a Mullvad exit node is visible; a real run deploys with this LAN set |
| `WOULD enroll — …` | The guest has never been on a tailnet; a real run would enroll it (listing any `/dev/net/tun` + CT reboot and Tailscale install it needs), then deploy only if a Mullvad exit node becomes visible |
| `WOULD skip — <reason>` | A real run would skip it: no guest agent, already protected, not systemd, existing Tailscale state that isn't `Running`, or no Mullvad exit node visible |
| `WOULD fail — … TS_AUTHKEY is not set` | The guest needs enrollment and no auth key was given |

The checks run inside the selected guests are read-only: test for the
kill-switch files/units, `test -d /run/systemd/system`, the Tailscale probe
(`tailscale status --json`, the state file, `systemctl is-active tailscaled`),
`tailscale exit-node list`, and `ip route` for the LAN set. On the host it reads
config only; it does not load the `tun` module, edit CT configs, reboot, install
or push anything. The one thing it writes is its own log in
`/root/bulkvpn-<timestamp>.log`. The final tally is `WOULD_DEPLOY / WOULD_ENROLL
/ WOULD_FAIL / SKIPPED / FAILED`.

### Re-running on the same node

Re-runs are **idempotent**: by default a guest that's already protected (rotate
script present + kill-switch service enabled + self-heal timer active + the
`inet mullvad_killswitch` table actually loaded, i.e. `nft list table inet mullvad_killswitch` succeeds) is
**skipped** and left untouched — so a plain re-run does *not* re-push assets or
pick up config/asset changes on guests deployed by an earlier run. To roll out a
new ruleset or changed settings (for example this LAN-reachability update) to
guests you've already deployed to, run with `FORCE_REDEPLOY=1`: it re-pushes
every asset, reloads the nft ruleset (via `systemctl restart`, so the new LAN set
actually takes effect — `enable --now` alone is a no-op on an already-active
oneshot service), and kicks a fresh rotation that re-asserts the LAN bypass
routes. Brand-new / unprotected guests are deployed the same way with or without
the flag.

By default each guest's own LAN subnet is **auto-detected and kept reachable**, so SSH / web UIs stay up without you having to specify anything. On top of that, every other running container / VM / LXC's LAN subnet on the node is collected up-front and allowed on **every** guest, so guests stay reachable to each other on the same LAN subnet(s) they were on before the kill-switch was applied. Set `MULLVAD_LAN_INCLUDE_GUESTS=0` to keep only each guest's own subnet.

### Configuration (environment variables)

| Variable | Default | Purpose |
|---|---|---|
| `TS_AUTHKEY` | *(none)* | Tailscale auth key used to enroll guests that have never been on the tailnet. Only needed if such a guest is selected; without it that guest is reported as `FAILED` and nothing in it is changed, while already-enrolled guests deploy normally. |
| `TS_AUTHKEY_FILE` | *(none)* | Path to a root-only file containing the auth key, read when `TS_AUTHKEY` is unset. Prefer it: a key typed as `TS_AUTHKEY=… ./bulkvpn-deploy.sh` lands in shell history. The key never appears on a command line on the host or in a guest: it is written into the guest as `/run/bulkvpn-ts-authkey` (mode 0600, via `pct push` or `qm guest exec --pass-stdin`), passed as `tailscale up --auth-key=file:…`, and deleted after the join. |
| `TS_LOGIN_SERVER` | *(none)* | Alternative control server (e.g. Headscale) |
| `TS_HOSTNAME_PREFIX` | `ct-` (LXC) / `vm-` (VM) | Prefix for each guest's tailnet hostname |
| `TS_EXTRA_ARGS` | *(none)* | Extra flags appended to every `tailscale up` |
| `MULLVAD_LAN_AUTODETECT` | `1` | Auto-detect and allow each guest's own LAN subnet(s). `0` = don't. |
| `MULLVAD_LAN_INCLUDE_GUESTS` | `1` | Also allow every other running guest's LAN subnet(s) on the node, so containers, VMs, and LXCs stay reachable to each other on the LAN. Derived from host-side config without entering any guest; private (RFC1918) subnets only. `0` = each guest's own subnet only. |
| `MULLVAD_LAN_SCAN_EXCLUDE` | *(none)* | Space/comma-separated vmids to leave out of the cross-guest LAN pre-scan (e.g. a router VM) |
| `MULLVAD_LAN_AGENT_QUERY` | `1` | `1` = in the pre-scan, also ask the QEMU guest agent of **selected** VMs for their addresses (read-only `network-get-interfaces`). `0` = host-side config only. Unselected VMs are never queried either way. |
| `MULLVAD_LAN_SUBNET` | *(none)* | Extra subnet(s) to always allow, on top of auto-detect (space/comma separated; empty entries are ignored) |
| `MULLVAD_COUNTRY_FILTER` | *(any)* | Restrict exit-node rotation to a country (e.g. `USA`). Values are written literally into the watchdog script; special characters (`&`, `\|`, `"`, `$`, etc.) are preserved exactly. |
| `MULLVAD_PREFERRED_NODE` | *(none)* | Exit node to prefer and return to. The value must be the full name as listed by `tailscale exit-node list` (e.g. `us-bos-wg-101.mullvad.ts.net`); anything else stops the run before any guest is touched. Rotation tries it first; if it fails, it falls back to another node within `MULLVAD_COUNTRY_FILTER`, and every `--check-only` heal moves the guest back once the preferred node works again. A rotation while already on it stays on it. |
| `PVE_NODE` | `hostname -s` | Proxmox node to scan |
| `PVE_LXC_CONF_DIR` | `/etc/pve/lxc` | Directory holding the CT configs (`<ctid>.conf`); the tests point it at a temp directory |
| `SELECT_GUESTS` | *(unset)* | Space/comma-separated vmids to deploy to. Unset + a terminal → an interactive checklist to pick running guests; unset + no terminal (cron/pipe) → every running guest (the historical default). |
| `DRY_RUN` | `0` | `1` = change nothing; run the same read-only checks as a real run and report `WOULD deploy` / `WOULD enroll` / `WOULD skip` / `WOULD fail` per guest (see [Dry run](#dry-run)) |
| `FORCE_REDEPLOY` | `0` | `1` = re-push assets and reload the ruleset on **already-protected** guests too (use to roll out config/asset changes to guests deployed by an earlier run) |

Every run writes a timestamped log to `/root/bulkvpn-<timestamp>.log` and prints a `SUCCESS / SKIPPED / FAILED` tally.

## How the kill-switch behaves once deployed

- `mullvad-killswitch.service` loads an nftables `output` chain with a default `drop` policy at boot. Only loopback, the `tailscale0` tunnel, Tailscale's marked underlay (`0x80000`), your LAN, and the replies to connections that containers on a local bridge (`docker*`, `br-*`, `podman*`, `cni*`) opened to the guest (`ct direction reply` on those interfaces only; the guest cannot open *new* connections into a bridge unless its subnet is in the LAN set) and the DHCP client (UDP source port 68 to destination port 67 at `255.255.255.255`, nothing else) are allowed — everything else is dropped, so a dropped exit node never leaks your real IP. There is deliberately **no** blanket "established/related" accept: a connection that was opened through the tunnel is judged by where its packets go now, so when the exit node is cleared or dies it is cut off instead of continuing out the physical NIC with its Tailscale source address. Replies to inbound connections are covered by the same interface and LAN rules. Unicast DHCP renewals go to the DHCP server, which is on your LAN. **Consequence:** replies to an inbound connection are allowed only if the peer is in the LAN set or the connection arrived over `tailscale0`. Connections from anywhere else (a router port-forward from the internet, a management host on a subnet that is not in `MULLVAD_LAN_SUBNET`) used to work through the established rule and now fail silently; add that subnet to the LAN set if you need it. **Limitation (br-* uplinks):** if the guest's *physical* uplink is itself named `docker*`, `br-*`, `podman*` or `cni*` (netplan/OpenStack-style bridged uplinks, e.g. `br-ex`), the interface-name accepts cannot tell it from a container bridge. The `forward` chain is mostly safe anyway: its bridge accepts are limited to container-opened replies, DNATed (published-port) connections and bridge/tunnel-to-bridge traffic to private addresses, so a container's new connection to the internet is dropped unless it leaves through `tailscale0`. One forwarded case still leaves a br-* uplink with the tunnel down: a container's new connection to a *private non-LAN* address (for example `10.64.0.1`), because the uplink matches the bridge-to-bridge private-address rule. Replies to an internet client of a published port are dropped (`ct status ! dnat` on the reply accept; rig case). Put every private subnet you route to in `MULLVAD_LAN_SUBNET` and, if you can, name the uplink outside the four patterns. But `output`'s `ct direction reply` accepts do match the uplink, so on such a guest the guest's *replies* to inbound connections from outside the LAN set (for example a router port-forward from the internet) **do** leave the uplink even with the tunnel down; the earlier statement that those replies are dropped holds only for a normally named uplink such as `eth0`. Connections the guest itself opens are not replies and stay blocked. The leak rig runs a second time with the uplink renamed `br-up` to check all of this. Guests deployed earlier need `FORCE_REDEPLOY=1` to receive the forward-chain fix.
- The same table also has a `forward` chain with a default `drop` policy, so traffic the guest *forwards* — Docker/Podman containers on a bridge network, for example — is held to the same rule. Forwarded packets are allowed only when they leave through `tailscale0`, are addressed to the allowed LAN subnets, or are headed *into* a local container bridge (`docker*`, `br-*`, `podman*`, `cni*`) *and* are a reply to a connection a container opened (for example out `tailscale0`), belong to a DNATed (published-port) connection, or travel between two container bridges, or arrive from `tailscale0`, to a private address. That keeps container-to-container traffic and published ports working; a container's new connection to a non-LAN address needs `tailscale0`. `tailscale0` itself is also allowed into the bridges to private addresses, so a subnet router advertising the container subnet keeps working. A LAN host with a static route to the container subnet (arriving on the uplink, not DNATed) is *not* allowed by these rules; add the container subnet to `MULLVAD_LAN_SUBNET` if you need that. A container's internet traffic therefore goes through the exit node or is dropped; it can no longer slip out the physical NIC when the tunnel is down (exception: the br-* uplink limitation above).
- `mullvad-healthcheck.timer` runs `mullvad-rotate.sh --check-only` 2 minutes after boot and every 15 minutes, re-acquiring a working Mullvad exit node whenever connectivity is down.
- Manual controls inside a guest (as root): `mullvad-rotate.sh` (rotate now), `systemctl status mullvad-healthcheck.timer`, `tail -f /var/log/mullvad-rotate.log`. **The watchdog keeps healing the tunnel even if the log file cannot be written (e.g., full disk or missing directory) — it logs a single warning and continues on stdout.**

- **The watchdog checks that the kill-switch is loaded.** Every run of `mullvad-rotate.sh` (timer and `--check-only` alike) first runs `nft list table inet mullvad_killswitch`. If the table is gone (`nft flush ruleset`, `systemctl restart nftables`, an nftables package upgrade), it logs that the table was missing, reloads `/etc/nftables.d/mullvad-killswitch.nft`, and only then continues; since a connectivity probe is not proof of a tunnel without the firewall, the run goes on to re-acquire an exit node rather than report "tunnel healthy". If the ruleset file is missing or invalid, it logs an `ERROR` naming the kill-switch and exits non-zero without probing or touching Tailscale. With the table present nothing changes.
- **`nftables.service` interaction.** `mullvad-killswitch.service` declares `After=`, `PartOf=` and `ReloadPropagatedFrom=nftables.service` plus an `ExecReload=` that loads the ruleset, so a restart or reload of `nftables.service` re-applies the kill-switch immediately instead of at the next watchdog run (up to 15 minutes later). Guests without `nftables.service` are unaffected. This unit behaviour has not been exercised on a running systemd; the tests check the unit text only.
- **Already-protected guests need `FORCE_REDEPLOY=1`** to receive the new watchdog and unit. A guest whose table is currently missing is no longer treated as already protected and is deployed to by a plain run.

- **DNS lookups do not go through the tunnel.** The tool does not change the guest's DNS resolver
  (it does not modify `/etc/resolv.conf` or enable Tailscale DNS). The kill-switch allows all traffic to the LAN set (a set of subnets, port 53 included), so DNS
  lookups sent to a resolver inside the LAN set go directly and are not routed through the exit node. To send DNS lookups through the tunnel,
  point the guest at a resolver whose address is not in the LAN set; it is then reached through the exit node like any other traffic.

## Caveats

- **LAN access is automatic.** Each guest's own directly-connected LAN subnet(s) are auto-detected (from its link routes, excluding loopback / link-local / the Tailscale CGNAT range) and allowed by the firewall, so SSH / web UIs stay reachable without configuration. Guest-detected subnets that are not private (RFC1918) are **ignored** and logged; only private subnets from auto-detection are used. In addition, a one-time pre-scan unions the LAN subnet(s) of *every* running container / VM / LXC on the node (read from host-side config, without entering unselected guests — see [Choosing which guests get the kill-switch](#choosing-which-guests-get-the-kill-switch)) and allows that whole set on every guest, so guests stay reachable to each other on the same LAN subnet(s) they were on before — set `MULLVAD_LAN_INCLUDE_GUESTS=0` to allow only each guest's own subnet. If nothing is detectable the firewall falls back to the private RFC1918 ranges (never locks you out). Set `MULLVAD_LAN_SUBNET` to add extra subnets (e.g. a separate management VLAN); entries **must be valid IPv4 CIDRs with a prefix length of /8 or longer** (e.g. `10.0.10.0/24`, not `0.0.0.0/0` or `10.0.0.0/33`). Set `MULLVAD_LAN_AUTODETECT=0` to allow *only* what you list. On the Tailscale side, `--exit-node-allow-lan-access=true` is set automatically whenever an exit node is in use — the rotate script sets it on every node switch, and enrollment adds it too if you pin an exit node via `TS_EXTRA_ARGS` — so routing traffic through an exit node never blackholes direct access to your local network. Because `--exit-node-allow-lan-access` only exempts each guest's *own* directly-connected subnet, the rotate script additionally installs a high-priority `ip rule` (`to <subnet> lookup main`, priority 5200 — above Tailscale's diverter) for every allowed subnet, so traffic to *other* LAN subnets reached via the gateway egresses directly instead of being swallowed into the tunnel. That's what lets containers/VMs/LXCs on different subnets keep pinging each other once the kill-switch is active; the rules are runtime-only and re-asserted on every self-heal run (2 min after boot, then every 15 min).
- **Fail-closed ordering is enforced.** Tailscale + a visible Mullvad exit node are verified *before* the drop-policy firewall is loaded. A guest with no Mullvad exit node visible on the tailnet is **skipped** and left untouched rather than cut off — the kill-switch is only ever deployed where there's an endpoint to protect with.
- **Enrolled guests are never re-enrolled.** Before touching Tailscale the script reads, inside the guest, whether the `tailscale` binary exists, whether `/var/lib/tailscale/tailscaled.state` holds a login profile, whether `tailscaled` is active, and the `BackendState` from `tailscale status --json` (retried 5 times, 2 s apart, to ride out a daemon that is restarting). Only a guest with no Tailscale at all is installed and enrolled (and, for a CT, given `/dev/net/tun` and rebooted); a guest with Tailscale installed, no login profile and `BackendState=NeedsLogin` is enrolled without install or reboot. Any guest that has Tailscale state but isn't confirmed `Running` (expired key, `Stopped`, daemon down, status unreadable, or the probe itself failed) is **skipped with a warning** and nothing in it or its CT config is changed — fix Tailscale in that guest by hand, then re-run.
- **nftables in LXC:** privileged containers work cleanly; unprivileged containers run the firewall in their own netns and usually work, but `/dev/net/tun` passthrough for Tailscale is more reliable in a privileged CT (a warning is logged).
- **Forwarding is fail-closed too.** A guest that forwards traffic for other machines — a Linux NAT gateway, or a Tailscale subnet router or exit node advertising anything beyond the allowed LAN subnets — will have that forwarded traffic dropped unless it goes out `tailscale0` or to an allowed LAN subnet. Container bridges with names outside `docker*` / `br-*` / `podman*` / `cni*` (LXD, Incus, libvirt `virbr0`) are not on the allowlist, so traffic into them is allowed only when their subnet is in the LAN set. Traffic between a container bridge and a public-address destination is no longer allowed by name alone. Re-deploying to a guest that is already protected needs `FORCE_REDEPLOY=1` to pick up the forward chain.
- **Guests protected by an earlier version need `FORCE_REDEPLOY=1`.** Two leaks in the earlier ruleset are closed only when the new ruleset is pushed: connections opened through the tunnel kept leaving through the physical NIC after the exit node went away, and UDP to port 67 on any internet address was allowed. A plain re-run skips already-protected guests, so run with `FORCE_REDEPLOY=1` to receive the fix.
- **systemd only.** The kill-switch ships as systemd units; non-systemd guests (Alpine/OpenRC, etc.) are detected and skipped.
- **VMs need qemu-guest-agent** installed and running, or they're skipped with a note.
- **The Proxmox host itself is never modified** (beyond loading the `tun` kernel module for LXC passthrough, and adding the two `/dev/net/tun` passthrough lines to the current settings in `/etc/pve/lxc/<ctid>.conf` of a selected CT that has to be enrolled — the lines before the first `[snapshot]` header, never a snapshot section, and only the line that is missing) — only selected guests are touched. The module is loaded and persisted in `/etc/modules-load.d/tun.conf` only when it is neither built into the running kernel (`modules.builtin`) nor already loaded (`/sys/module/tun`); a dry run only reports that it would do so.

## Deployed where, updating, rollback

**Deployed where.** The script is run by hand as root on a Proxmox node. On the operator's lab it lives in `/root/bulkvpn` on **pve** (192.168.10.99) and **pve-1** (192.168.10.172). These are plain copies of `bulkvpn-deploy.sh` and `assets/`, **not git checkouts**, so they do not update themselves and can lag `main`. Check a copy with `sha256sum /root/bulkvpn/bulkvpn-deploy.sh` against the repo. It has no daemon and no UI. The only things on a node are that directory and the per-run logs `/root/bulkvpn-<date>.log`. The kill-switch itself lives inside each protected guest.

**Update** (manual; the host copy only, which changes no guest):

```bash
ID=$(date +%Y%m%d)
cp -a /root/bulkvpn /root/bulkvpn.bak-$ID            # 1. backup
# 2. replace bulkvpn-deploy.sh and assets/ from the repo (scp/rsync from a checkout)
bash -n /root/bulkvpn/bulkvpn-deploy.sh               # 3. syntax
DRY_RUN=1 /root/bulkvpn/bulkvpn-deploy.sh             # 4. dry run, changes nothing
```

A new script does not change guests that are already protected; that needs `FORCE_REDEPLOY=1` (see [Re-running on the same node](#re-running-on-the-same-node)), which rewrites guest firewalls, so do it deliberately.

**Rollback of the host copy:** `mv /root/bulkvpn /root/bulkvpn.failed-$ID && cp -a /root/bulkvpn.bak-$ID /root/bulkvpn`.

**Rollback on a guest** (remove the kill-switch from one guest): see [Removing the kill-switch from individual guests](#removing-the-kill-switch-from-individual-guests).

Full detail, what was verified and how: [docs/backup-rollback.md](docs/backup-rollback.md).

## Repository layout

```
bulkvpn-deploy.sh              # main script — run as root on the Proxmox host
check.sh                       # runs every automatic check (what CI runs)
drift-check.sh                 # read-only: deployed copy on nodes vs this repo
docs/                          # backup/rollback guide and its exercise log
.github/workflows/ci.yml       # CI: one job, `ci`, runs ./check.sh
tests/
  helpers.bash                 # shared bats helpers
  stubs/pve-stub.sh            # fake pvesh / pct / qm used by the tests
  *.bats                       # unit, drift and end-to-end tests
  leak/run.sh                  # network-namespace leak test of the kill-switch
assets/
  mullvad-rotate.sh            # → /usr/local/bin/ in each guest
  nftables/mullvad-killswitch.nft
  systemd/
    mullvad-killswitch.service
    mullvad-healthcheck.service
    mullvad-healthcheck.timer
```

The `assets/` files are the single source of truth (vendored from the upstream kill-switch repo, with the LAN-subnet templating, LAN-bypass and forward-chain additions described above). `bulkvpn-deploy.sh` embeds byte-identical copies inline (comments included) so it can provision guests without fetching anything — handy since the kill-switch itself blocks egress. `tests/assets.bats` fails if any embedded copy differs from its file by even one character. If you edit an asset, mirror the change into the matching `asset_*()` heredoc in the script.

## Checking a node for drift

`drift-check.sh` compares what is deployed on Proxmox nodes with this repo. It is read-only: for each node it runs one `ssh -o BatchMode=yes` command that only does `sha256sum` of `/root/bulkvpn/bulkvpn-deploy.sh` and everything under `/root/bulkvpn/assets/`, and compares the hashes with the repo's files. Nothing is written on a node.

```bash
./drift-check.sh pve pve-1 main                       # table; exit 1 if any node differs
./drift-check.sh --prom /var/lib/node_exporter/textfile/bulkvpn.prom pve pve-1
./drift-check.sh --dir /opt/bulkvpn pve               # other install dir on the nodes
```

Each node is reported `OK`, `DRIFT` (with a line per `changed`, `missing` or `extra` file) or `UNREACHABLE`. Exit status: 0 all match, 1 any drift, 2 only unreachable nodes or bad arguments. `--prom` writes the Prometheus textfile atomically with `bulkvpn_drift`, `bulkvpn_drift_files` and `bulkvpn_drift_reachable` per node. Extra ssh options (key, user) go in `DRIFT_SSH_OPTS`. Needs key-based ssh to each node.

## Running the checks

```bash
./check.sh
```

It runs, in order, and stops with a non-zero exit at the first failure: `bash -n` on every shell file; ShellCheck (default severity); the [bats](https://github.com/bats-core/bats-core) suite (unit tests, the asset drift test and end-to-end runs against stub `pvesh`/`pct`/`qm`, using temp directories only, never a real Proxmox node); and the leak rig, which loads the real templated nftables ruleset into throwaway network namespaces and counts which packets reach the "physical" side.

Needs `bash`, `shellcheck`, `bats`, `jq`, `nft`, `ip`, `unshare` and `python3`. The leak rig runs without root through unprivileged user namespaces, or as root (directly or via passwordless `sudo`). If it cannot create namespaces it is skipped with a message, except when `CI=true`, where that is a failure. The same script runs on every pull request and every push to `main` through `.github/workflows/ci.yml`.

For testing, `BULKVPN_LIB_ONLY=1` makes the script define its functions and return without running `main`, and `BULKVPN_LOG_DIR` moves the log directory away from `/root`. Neither changes anything when unset.

## Removing the kill-switch from individual guests

Deployment is idempotent, but there is no built-in *removal* — a guest stays
protected until you tear the kill-switch off it by hand. This section covers
peeling it back off one guest, or off several from the host, without touching
the guests you want to keep protected.

> **Order matters.** The firewall is fail-closed, so you **open egress before
> clearing the exit node** — otherwise the guest loses WAN the moment the exit
> node goes away but the drop-policy table is still loaded. The sequence below
> is already in the safe order.

> **If a guest is unreachable over the network**, don't rely on SSH — get in
> from the Proxmox host instead. For an LXC: `pct enter <ctid>`. For a VM: the
> noVNC console in the PVE web UI, or `qm terminal <vmid>`. Neither path
> traverses the guest's own networking, so a bad firewall state can't lock you
> out of the teardown.

### On a single guest (run as root inside the guest)

```bash
# 1. stop the self-healer + firewall so nothing re-asserts mid-teardown
systemctl disable --now mullvad-healthcheck.timer mullvad-healthcheck.service mullvad-killswitch.service 2>/dev/null

# 2. drop the fail-closed nft table -> egress open again (BEFORE clearing the exit node)
nft list tables | grep -i mullvad | while read _ fam name; do nft delete table $fam $name; done

# 3. clear the Mullvad exit node
tailscale set --exit-node= --exit-node-allow-lan-access=false

# 4. remove the runtime policy-routing rules the rotator installs (priority 5200)
while ip rule show | grep -q "^5200:"; do ip rule del priority 5200; done

# 5. delete the deployed assets + units
rm -f /usr/local/bin/mullvad-rotate.sh /var/log/mullvad-rotate.log /etc/nftables.d/mullvad-killswitch.nft
rm -f /etc/systemd/system/mullvad-killswitch.service \
      /etc/systemd/system/mullvad-healthcheck.service \
      /etc/systemd/system/mullvad-healthcheck.timer
systemctl daemon-reload
```

Step 1 is the important one: disabling `mullvad-healthcheck.timer` is what stops
the 15-minute rotator from re-pinning an exit node the moment you clear it.
Removing the unit files (step 5) is what keeps it from coming back on the next
reboot. Tailscale itself is left up and enrolled — only the Mullvad exit-node
routing and the kill-switch are removed.

### From the Proxmox host (per guest, no guest shell needed)

**LXC** — driven with `pct exec`, same mechanics the deploy script uses:

```bash
CTID=102
pct exec "$CTID" -- bash -c '
  systemctl disable --now mullvad-healthcheck.timer mullvad-healthcheck.service mullvad-killswitch.service 2>/dev/null
  nft list tables | grep -i mullvad | while read _ fam name; do nft delete table $fam $name; done
  tailscale set --exit-node= --exit-node-allow-lan-access=false
  while ip rule show | grep -q "^5200:"; do ip rule del priority 5200; done
  rm -f /usr/local/bin/mullvad-rotate.sh /var/log/mullvad-rotate.log /etc/nftables.d/mullvad-killswitch.nft \
        /etc/systemd/system/mullvad-killswitch.service \
        /etc/systemd/system/mullvad-healthcheck.{service,timer}
  systemctl daemon-reload
'
```

**VM** — via the QEMU guest agent (the VM needs `qemu-guest-agent` running, same
as at deploy time):

```bash
VMID=201
qm guest exec "$VMID" -- bash -c '
  systemctl disable --now mullvad-healthcheck.timer mullvad-healthcheck.service mullvad-killswitch.service 2>/dev/null
  nft list tables | grep -i mullvad | while read _ fam name; do nft delete table $fam $name; done
  tailscale set --exit-node= --exit-node-allow-lan-access=false
  while ip rule show | grep -q "^5200:"; do ip rule del priority 5200; done
  rm -f /usr/local/bin/mullvad-rotate.sh /var/log/mullvad-rotate.log /etc/nftables.d/mullvad-killswitch.nft \
        /etc/systemd/system/mullvad-killswitch.service \
        /etc/systemd/system/mullvad-healthcheck.{service,timer}
  systemctl daemon-reload
'
```

### Verifying the guest is clean

```bash
tailscale status | grep -i "exit node"        # no exit node -> returns nothing
ping -c3 8.8.8.8                               # back to normal WAN latency
curl -s https://am.i.mullvad.net/connected     # should report you are NOT connected via Mullvad
```

For a service with a web UI, also load it from another LAN box (not from inside
the guest) to confirm the earlier drop-policy isn't still blackholing LAN
replies — an in-guest `curl` to localhost will return `200` even while the
firewall is dropping traffic to other hosts.

### Note: a torn-down guest becomes a redeploy target

Deployment skips guests that are *already protected* and deploys to ones that
aren't. Once you tear the kill-switch off a guest, it counts as unprotected
again — so the **next plain run of `bulkvpn-deploy.sh` will redeploy to it.**
If you want a guest to stay unprotected on a given run, leave it unchecked in
the interactive menu, or list only the guests you *do* want via `SELECT_GUESTS`
(see [Choosing which guests get the kill-switch](#choosing-which-guests-get-the-kill-switch)).

## Project status

Working tool, last changed in 16 merged PRs (#1-#7: LAN auto-detect, cross-guest LAN reachability, FORCE_REDEPLOY, interactive guest picker, safe re-runs, repo cleanup, MULLVAD_PREFERRED_NODE; #8 added check.sh, bats tests, the asset drift test, the leak rig and CI; #9 removed the blanket established/related accept and the bare UDP 67 accept; #10 made the watchdog restore a missing kill-switch table and coupled the unit to nftables.service; #11 narrowed the forward chain for br-* uplinks; #12 made the /dev/net/tun step edit only a container's current settings, never a snapshot; #13 stopped guest-reported/mistyped subnets from disabling the kill-switch; #14/#15 fixed special character handling in templating and added deploy_killswitch render-before-push safety; #16 kept the watchdog healing when its log file cannot be written). It now has tests and CI: ShellCheck, a bats suite with stub Proxmox tools, an asset drift check and a network-namespace leak rig run on every pull request (see [Running the checks](#running-the-checks)). The tests have not been run against a live Proxmox node; that behaviour still comes from reading the script. Compared with tailscale-bulk-join, this script does not fail fast on a rejected auth key (it reboots the guest and retries the join once), and installs prerequisites only via apt, dnf or yum (Alpine is skipped anyway as non-systemd), so a plain Tailscale-only rollout is still better served by that repo.

## Credits & license

Kill-switch design and the vendored `assets/` files are from [tailscale-mullvad-killswitch](https://github.com/thelorax1775/tailscale-mullvad-killswitch); the bulk Proxmox deployment pattern is from [tailscale-bulk-join](https://github.com/thelorax1775/tailscale-bulk-join), both by [@thelorax1775](https://github.com/thelorax1775). Licensed under Apache-2.0 — see [LICENSE](LICENSE).
