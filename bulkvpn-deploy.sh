#!/usr/bin/env bash

set -Eeuo pipefail

### ---- Configuration -------------------------------------------------------
TS_AUTHKEY="${TS_AUTHKEY:-}"
TS_AUTHKEY_FILE="${TS_AUTHKEY_FILE:-}"
TS_AUTHKEY_GUEST_PATH="/run/bulkvpn-ts-authkey"
TS_LOGIN_SERVER="${TS_LOGIN_SERVER:-}"
TS_HOSTNAME_PREFIX_LXC="${TS_HOSTNAME_PREFIX:-ct-}"
TS_HOSTNAME_PREFIX_VM="${TS_HOSTNAME_PREFIX:-vm-}"
TS_EXTRA_ARGS="${TS_EXTRA_ARGS:-}"
MULLVAD_LAN_AUTODETECT="${MULLVAD_LAN_AUTODETECT:-1}"   # 1 = auto-allow each guest's own LAN
MULLVAD_LAN_INCLUDE_GUESTS="${MULLVAD_LAN_INCLUDE_GUESTS:-1}"  # 1 = also allow every other running guest's LAN subnet(s)
MULLVAD_LAN_SUBNET="${MULLVAD_LAN_SUBNET:-}"            # extra subnet(s) to always allow (space/comma sep)
MULLVAD_LAN_SCAN_EXCLUDE="${MULLVAD_LAN_SCAN_EXCLUDE:-}"
MULLVAD_LAN_AGENT_QUERY="${MULLVAD_LAN_AGENT_QUERY:-1}"
MULLVAD_COUNTRY_FILTER="${MULLVAD_COUNTRY_FILTER:-}"
MULLVAD_PREFERRED_NODE="${MULLVAD_PREFERRED_NODE:-}"
PVE_NODE="${PVE_NODE:-$(hostname -s)}"
PVE_LXC_CONF_DIR="${PVE_LXC_CONF_DIR:-/etc/pve/lxc}"   # CT configs; tests point it at a temp dir
SELECT_GUESTS="${SELECT_GUESTS:-}"      # space/comma vmids to deploy to; empty = menu (TTY) or all (no TTY)
DRY_RUN="${DRY_RUN:-0}"
FORCE_REDEPLOY="${FORCE_REDEPLOY:-0}"   # 1 = re-push to already-protected guests too

LXC_READY_TIMEOUT="${LXC_READY_TIMEOUT:-30}"
VM_AGENT_TIMEOUT="${VM_AGENT_TIMEOUT:-90}"
VM_EXEC_TIMEOUT="${VM_EXEC_TIMEOUT:-180}"
# BULKVPN_LOG_DIR is a test seam: the checks point it at a temp directory.
LOG_FILE="${BULKVPN_LOG_DIR:-/root}/bulkvpn-$(date '+%Y%m%d-%H%M%S').log"
### --------------------------------------------------------------------------

SUCCESS=0; SKIPPED=0; FAILED=0
WOULD_DEPLOY=0; WOULD_ENROLL=0; WOULD_FAIL=0
SELECTED_IDS=""                         # space-separated vmids chosen for deploy

usage() {
cat <<'USAGE_EOF'
bulkvpn-deploy.sh — bulk-deploy the Tailscale + Mullvad fail-closed
kill-switch across every LXC container and VM on a Proxmox VE node.

For each RUNNING guest it will, idempotently:
  1. skip it if the kill-switch is already installed & scheduled,
  2. skip it (with a warning) if the guest is not systemd-based,
  3. install + enroll Tailscale only if the guest has never been on a
     tailnet; a guest with existing Tailscale state whose status can't be
     confirmed as Running is skipped with a warning, never rebooted or
     re-enrolled,
  4. verify a Mullvad exit node is available on the tailnet,
  5. push in the kill-switch (nftables ruleset + rotate script + 3 systemd
     units), enable the boot firewall, start the 15-minute self-heal timer,
     and kick a first rotation so a verified exit node is selected.

LXC guests are driven with `pct exec`; VMs via the QEMU guest agent
(`qm guest exec`) — a VM therefore needs qemu-guest-agent installed & running.

Run as root on the Proxmox host.

Combines and builds on:
  https://github.com/thelorax1775/tailscale-mullvad-killswitch
  https://github.com/thelorax1775/TailAdjuster

--------------------------------------------------------------------------
Configuration (environment variables):
  TS_AUTHKEY               Tailscale auth key for enrollment. Only needed when a
                           selected guest has to be enrolled; such a guest
                           FAILS without it, already-enrolled guests don't care
  TS_AUTHKEY_FILE          path to a root-only file holding the auth key; used
                           when TS_AUTHKEY is unset, keeps the key out of shell
                           history
  TS_LOGIN_SERVER          alt control server (e.g. Headscale); default: none
  TS_HOSTNAME_PREFIX       hostname prefix; default: "ct-" (LXC) / "vm-" (VM)
  TS_EXTRA_ARGS            extra flags appended to every `tailscale up`
  MULLVAD_LAN_AUTODETECT   1 (default) = auto-allow each guest's own LAN subnet(s)
  MULLVAD_LAN_INCLUDE_GUESTS 1 (default) = also allow every other running
                           guest's LAN subnet(s) on the node, so containers,
                           VMs, and LXCs stay reachable to each other on the LAN.
                           The subnets come from the host side only (pct/qm
                           config ip= / ipconfigN, else the host's subnet on the
                           guest's bridge/VLAN); no guest is entered for this,
                           and only private (RFC1918) subnets are used
  MULLVAD_LAN_SCAN_EXCLUDE space/comma vmids left out of that cross-guest scan
                           (e.g. a router VM whose WAN bridge isn't LAN)
  MULLVAD_LAN_AGENT_QUERY  1 (default) = for SELECTED VMs only, also ask the QEMU
                           guest agent for its addresses (network-get-interfaces,
                           read-only); 0 = host-side config only
  MULLVAD_LAN_SUBNET       extra subnet(s) to always allow (space/comma sep); default: none
  MULLVAD_COUNTRY_FILTER   limit rotation to a country (e.g. "USA"); default: any
  MULLVAD_PREFERRED_NODE   full node name to prefer and return to, e.g.
                           us-bos-wg-101.mullvad.ts.net; on failure rotation falls
                           back within MULLVAD_COUNTRY_FILTER, and each --check-only
                           run moves back once it works again; default: none
  PVE_NODE                 Proxmox node to scan; default: `hostname -s`
  PVE_LXC_CONF_DIR         directory with the CT configs; default: /etc/pve/lxc
  SELECT_GUESTS            space/comma-separated vmids to deploy to; default:
                           unset. When unset and a terminal is attached, an
                           interactive checklist (whiptail, or a numbered text
                           prompt fallback) lets you pick which running guests
                           get the kill-switch. When unset with no terminal
                           (cron/pipe), every running guest is selected.
  DRY_RUN                  1 = change nothing; run the same read-only checks a
                           real run does (guest agent, existing kill-switch,
                           systemd, Tailscale state, Mullvad exit nodes) and
                           report WOULD deploy / WOULD enroll / WOULD skip /
                           WOULD fail per guest
  FORCE_REDEPLOY           1 = re-push assets to every guest even if already
                           protected (use to roll out config/asset changes)

Usage:  TS_AUTHKEY=tskey-... ./bulkvpn-deploy.sh [--help|--version]
--------------------------------------------------------------------------
USAGE_EOF
}
BULKVPN_VERSION="2026.12.11"   # must equal the VERSION file (check.sh + bats assert it)
[[ "${1:-}" == "--version" ]] && { printf '%s\n' "$BULKVPN_VERSION"; exit 0; }
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }

# Output is mirrored to a timestamped log from inside main(), *after* the guest
# selection menu has run — whiptail draws on stderr, so the tee redirect must
# not be in effect while the menu is on screen.

log()  { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
inc()  { eval "$1=\$(( \${$1} + 1 ))"; }   # set -e-safe counter increment
die()  { log "FATAL: $*"; exit 1; }
# is_selected: true iff vmid $1 is in the chosen SELECTED_IDS set (exact-word
# match so "10" never matches "100").
is_selected() { [[ " $SELECTED_IDS " == *" $1 "* ]]; }

DRY=false;   [[ "$DRY_RUN" == "1" ]] && DRY=true
FORCE=false; [[ "$FORCE_REDEPLOY" == "1" ]] && FORCE=true

### ---- Embedded kill-switch assets ----------------------------------------
# Single source of truth lives in assets/; these heredocs are byte-identical
# copies (tests/assets.bats fails on any drift) so the host can provision
# guests that have no working egress yet.

asset_rotate() {
cat <<'ROTATE_EOF'
#!/usr/bin/env bash
#
# mullvad-rotate.sh — rotate / self-heal the Tailscale + Mullvad exit node.
#
# Normal run     : picks a fresh random ONLINE node, switches, and VERIFIES
#                  that traffic actually flows through it. If verification
#                  fails it transparently re-acquires another node, looping
#                  until one works or candidates are exhausted.
# --check-only   : does nothing if the current tunnel is healthy; only
#                  re-acquires when connectivity is down. Run this on a short
#                  timer as a self-healing watchdog.
#
# Leak safety comes from the companion nftables kill-switch
# (mullvad-killswitch.nft): whenever no working exit node is set, all
# non-tunnel egress is DROPPED, so a failed/unverified node never leaks
# your real IP.
#
# Vendored from https://github.com/thelorax1775/tailscale-mullvad-killswitch
# The COUNTRY_FILTER / ALLOW_LAN / LAN_SUBNETS lines below are templated by
# bulkvpn-deploy.sh.

set -euo pipefail

### ---- Configuration -------------------------------------------------------
COUNTRY_FILTER=""              # e.g. "USA"; empty = any country
PREFERRED_NODE=""
ALLOW_LAN=true                 # keep LAN access to the web UI / SSH
LAN_SUBNETS=""                 # space-separated CIDRs to keep reachable directly
                               # (off the exit-node tunnel), e.g. other guests' LANs
LAN_BYPASS_PRIO=5200           # ip-rule priority (above Tailscale's ~5230 diverter)
LOG_FILE="${MULLVAD_LOG_FILE:-/var/log/mullvad-rotate.log}"
KILLSWITCH_RULES="${MULLVAD_KILLSWITCH_RULES:-/etc/nftables.d/mullvad-killswitch.nft}"
NFT="${MULLVAD_NFT:-/usr/sbin/nft}"
CHECK_TIMEOUT=8                # seconds per connectivity probe
TUNNEL_SETTLE=3                # seconds to wait after switching before probing
TAILSCALE="$(command -v tailscale || echo /usr/bin/tailscale)"
### --------------------------------------------------------------------------

CHECK_ONLY=false
[[ "${1:-}" == "--check-only" ]] && CHECK_ONLY=true

# LOG_WARNED tracks whether we've already warned about log file failure (best-effort logging).
LOG_WARNED=false
log() {
    local msg
    msg="$(date '+%Y-%m-%d %H:%M:%S')  $*"
    printf '%s\n' "$msg"
    # Best-effort append to log file; on failure, warn once and continue.
    # Wrap in { ... } 2>/dev/null so bash's own redirect error is suppressed.
    if ! $LOG_WARNED && ! { printf '%s\n' "$msg" >> "$LOG_FILE"; } 2>/dev/null; then
        LOG_WARNED=true
        printf 'WARN: cannot write to log file %s — continuing with stdout only\n' "$LOG_FILE" >&2
    fi
}
die() { log "ERROR: $*"; exit 1; }

# ensure_killswitch: the probe in verify_connectivity is only proof of a working
# tunnel while the kill-switch table is loaded. Something else can remove it
# (`systemctl restart nftables`, a package upgrade, `nft flush ruleset`) while
# mullvad-killswitch.service stays "active" (oneshot, RemainAfterExit), so check
# the table itself first, on every run, and put it back before anything else.
# If it cannot be restored, stop: no probe, no "healthy".
ensure_killswitch() {
    if "$NFT" list table inet mullvad_killswitch >/dev/null 2>&1; then
        return 0
    fi
    log "WARN: kill-switch table inet mullvad_killswitch is missing - reloading $KILLSWITCH_RULES"
    [[ -r "$KILLSWITCH_RULES" ]] || die "kill-switch table is missing and the ruleset file $KILLSWITCH_RULES is not readable - cannot restore it"
    "$NFT" -f "$KILLSWITCH_RULES" || die "kill-switch table is missing and loading $KILLSWITCH_RULES failed - cannot restore it"
    "$NFT" list table inet mullvad_killswitch >/dev/null 2>&1 \
        || die "kill-switch table is still missing after loading $KILLSWITCH_RULES"
    log "kill-switch table was missing and was reloaded from $KILLSWITCH_RULES"
}

ensure_killswitch

[[ -x "$TAILSCALE" ]] || die "tailscale binary not found at '$TAILSCALE'"

# ensure_lan_bypass: keep the configured LAN subnets reachable *directly* while
# an exit node is active. Tailscale policy-routes the default route into the
# tunnel (ip rule at priority ~5230), which otherwise swallows traffic to other
# LAN subnets reached via the gateway (--exit-node-allow-lan-access only exempts
# the node's own directly-connected subnet). A higher-priority rule sends these
# subnets to the main table so they egress via the local gateway instead of the
# tunnel — so containers/VMs/LXCs on the LAN can still reach each other. These
# rules are runtime-only, so re-assert them on every run (idempotent).
ensure_lan_bypass() {
    [[ -n "$LAN_SUBNETS" ]] || return 0
    command -v ip >/dev/null 2>&1 || return 0
    local net
    for net in $LAN_SUBNETS; do
        [[ "$net" == */* ]] || continue
        ip rule del to "$net" lookup main priority "$LAN_BYPASS_PRIO" 2>/dev/null || true
        if ip rule add to "$net" lookup main priority "$LAN_BYPASS_PRIO" 2>/dev/null; then
            log "LAN bypass: $net -> main table (direct, off tunnel)"
        fi
    done
}

# Keep the LAN reachable before anything else, on every run (including
# --check-only heals), so a reboot that comes up healthy still restores it.
ensure_lan_bypass

verify_connectivity() {
    # With the kill-switch active, ANY successful outbound TCP connect proves
    # traffic is egressing through the tunnel (raw eth0 egress is dropped).
    local host
    for host in 1.1.1.1 9.9.9.9; do
        if timeout "$CHECK_TIMEOUT" bash -c "exec 3<>/dev/tcp/${host}/443" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}


CURRENT=""
if command -v jq >/dev/null 2>&1; then
    # A failing `tailscale status` or invalid JSON must not abort the watchdog
    # under `set -euo pipefail`: log it, assume no current exit node and keep
    # going so the tunnel can still be re-acquired.
    if ! CURRENT="$("$TAILSCALE" status --json 2>/dev/null \
        | jq -r '.. | objects | select(.ExitNode? == true) | .DNSName? // empty' \
        | sed 's/\.$//' | head -n1)"; then
        CURRENT=""
        log "WARN: could not read tailscale status - assuming no current exit node"
    fi
fi

switch_to() {
    local target="$1"
    if [[ "$target" == "$CURRENT" ]]; then
        "$TAILSCALE" set --exit-node= || true
    fi
    "$TAILSCALE" set --exit-node="$target" --exit-node-allow-lan-access="$ALLOW_LAN" || return 1
    sleep "$TUNNEL_SETTLE"
    verify_connectivity && return 0
    sleep "$TUNNEL_SETTLE"
    verify_connectivity
}

if $CHECK_ONLY; then
    if verify_connectivity; then
        if [[ -z "$PREFERRED_NODE" || "$CURRENT" == "$PREFERRED_NODE" ]]; then
            log "check-only: tunnel healthy, no action"
            exit 0
        fi
        log "check-only: healthy on ${CURRENT:-none}, trying preferred $PREFERRED_NODE"
        if switch_to "$PREFERRED_NODE"; then
            log "OK: back on preferred $PREFERRED_NODE"
            exit 0
        fi
        log "WARN: preferred $PREFERRED_NODE not working, returning to ${CURRENT:-a fallback}"
        if [[ -n "$CURRENT" ]] && switch_to "$CURRENT"; then
            log "OK: staying on fallback $CURRENT"
            exit 0
        fi
        log "check-only: fallback lost too — acquiring a new node"
    else
        log "check-only: NO connectivity detected — acquiring a new node"
    fi
fi

# Gather online Mullvad candidates.
list_cmd=("$TAILSCALE" exit-node list)
[[ -n "$COUNTRY_FILTER" ]] && list_cmd+=(--filter="$COUNTRY_FILTER")

mapfile -t NODES < <(
    "${list_cmd[@]}" \
        | awk '/mullvad\.ts\.net/ && tolower($0) !~ /offline/ { print $2 }' \
        | sort -u
)
# The single quotes are literal text inside a double-quoted string, so
# $COUNTRY_FILTER does expand: ShellCheck's SC2016 is a false positive here.
# shellcheck disable=SC2016
(( ${#NODES[@]} > 0 )) || die "no online Mullvad exit nodes found${COUNTRY_FILTER:+ for '$COUNTRY_FILTER'}"


mapfile -t ORDER < <(printf '%s\n' "${NODES[@]}" | grep -vxF -e "${CURRENT:-__none__}" -e "${PREFERRED_NODE:-__none__}" | shuf)
if [[ -n "$PREFERRED_NODE" ]] && { [[ "$CURRENT" == "$PREFERRED_NODE" ]] || printf '%s\n' "${NODES[@]}" | grep -qxF "$PREFERRED_NODE"; }; then
    ORDER=("$PREFERRED_NODE" "${ORDER[@]}")
fi
[[ -n "$CURRENT" && "$CURRENT" != "$PREFERRED_NODE" ]] && ORDER+=("$CURRENT")

LABEL=""; $CHECK_ONLY && LABEL="[heal] "
log "${LABEL}Selecting from ${#NODES[@]} candidates (current: ${CURRENT:-none})"

for TARGET in "${ORDER[@]}"; do
    log "Trying $TARGET ..."
    if switch_to "$TARGET"; then
        log "OK: traffic verified through $TARGET"
        exit 0
    fi
    log "WARN: $TARGET set but no connectivity — re-acquiring"
done

# Nothing worked. The kill-switch keeps egress blocked, so this fails CLOSED.
die "exhausted ${#NODES[@]} candidates with no working tunnel — egress remains blocked by kill-switch (no leak)"
ROTATE_EOF
}

asset_nft() {
cat <<'NFT_EOF'
#!/usr/sbin/nft -f
#
# mullvad-killswitch.nft — fail-closed egress firewall for the Tailscale +
# Mullvad exit-node setup.
#
# While a working exit node is up, app traffic egresses via tailscale0 and
# tailscaled's encrypted underlay is allowed out the physical NIC. If the exit
# node drops or is unset, EVERYTHING else is dropped — your real IP never leaks.
#
# Reload idempotently with:  nft -f /etc/nftables.d/mullvad-killswitch.nft
#
# Adjust LAN to match your local subnet if it isn't 192.168.1.0/24.
# (bulkvpn-deploy.sh templates this line from resolve_lan_list: auto-detected
# guest subnets, other guests' subnets, and MULLVAD_LAN_SUBNET extras.)

define LAN = 192.168.1.0/24

add table inet mullvad_killswitch
delete table inet mullvad_killswitch
table inet mullvad_killswitch {
    chain output {
        type filter hook output priority 0; policy drop;

        # Loopback only. There is deliberately NO blanket "ct state
        # established,related accept": a flow opened through tailscale0 stays
        # "established" after the exit node goes away, the route then falls
        # back to eth0, and such a rule would let it leave with the real NIC.
        # Every packet is judged by where it is going instead; replies to an
        # inbound connection are covered by the LAN and tailscale0 rules.
        oif "lo" accept

        # App traffic that has been routed into the Tailscale tunnel.
        oifname "tailscale0" accept

        # Tailscale's own encrypted underlay (WireGuard/DERP) carries the
        # bypass mark 0x80000, so it isn't re-routed into the tunnel. Allow it,
        # otherwise tailscaled can't reach the exit node at all.
        meta mark and 0xff0000 == 0x80000 accept

        # Local network: keep the qBittorrent web UI / SSH reachable from LAN.
        ip daddr $LAN accept

        # The guest's replies to containers on a local bridge (DNS, a service on
        # the guest). Only reply-direction packets: a NEW connection from the
        # guest into a bridge is not allowed unless that subnet is in the LAN
        # set. Direction (not conntrack state) is what keeps this safe: a flow
        # the guest opened through the tunnel is direction "original", so it
        # never matches here, even if it is re-routed onto an uplink whose name
        # happens to match br-*. On such an uplink, though, replies to an
        # inbound connection from OUTSIDE the LAN set do leave the uplink;
        # see the README caveats.)
        oifname "docker*" ct direction reply accept
        oifname "br-*" ct direction reply accept
        oifname "podman*" ct direction reply accept
        oifname "cni*" ct direction reply accept

        # DHCP client (harmless if you use a static IP): only the client
        # port 68 -> server port 67, only to the IPv4 broadcast address.
        # Unicast renewals go to the DHCP server, which is on the LAN above.
        # Anything else aimed at port 67 is ordinary egress and is dropped.
        udp sport 68 udp dport 67 ip daddr 255.255.255.255 accept

        # Everything else — raw internet egress over the physical NIC — is
        # dropped by the chain policy. That is the leak protection.
    }

    chain forward {
        type filter hook forward priority 0; policy drop;

        # No blanket "ct state established,related accept" here either: a
        # forwarded flow that was NATed out tailscale0 would otherwise follow
        # the re-routed packets out of eth0 when the exit node goes away.
        oifname "tailscale0" accept

        ip daddr $LAN accept

        # Into a local container bridge, but never on the interface name
        # alone: a guest whose physical uplink is itself called br-* (netplan /
        # OpenStack bridged uplinks) would otherwise let forwarded container
        # traffic leave the real NIC with the tunnel down. Narrow cases only:
        #  - a reply to a connection the CONTAINER opened (for example out
        #    tailscale0), coming back into the bridge. Replies of DNATed
        #    connections are excluded: on a br-* uplink those are the answers
        #    to an internet client of a published port and must not leave;
        #  - a published port: the first direction of a DNATed connection;
        #  - jump to to_bridge, below: traffic from another container bridge
        #    or from tailscale0 to a private address.
        # A NEW connection a container opens (original direction, not DNATed)
        # is judged only by the rules above: out tailscale0 or to the LAN set.
        oifname "docker*" ct direction reply ct status ! dnat accept
        oifname "br-*" ct direction reply ct status ! dnat accept
        oifname "podman*" ct direction reply ct status ! dnat accept
        oifname "cni*" ct direction reply ct status ! dnat accept
        oifname "docker*" ct direction original ct status dnat accept
        oifname "br-*" ct direction original ct status dnat accept
        oifname "podman*" ct direction original ct status dnat accept
        oifname "cni*" ct direction original ct status dnat accept

        # Container to container (another bridge, or the same bridge when
        # br_netfilter is loaded), and tailscale0 to a container (a subnet
        # router advertising the container subnet).
        # NOTE: no wildcard interface name may sit inside an anonymous set
        # { }: nft 1.0.2 (Ubuntu 22.04) fails the whole file with "Byteorder
        # mismatch". Hence one jump per name and single-name rules in
        # to_bridge. tests/assets.bats guards this.
        iifname "docker*" jump to_bridge
        iifname "br-*" jump to_bridge
        iifname "podman*" jump to_bridge
        iifname "cni*" jump to_bridge
        iifname "tailscale0" jump to_bridge
    }

    # Only reached for packets that came in from a container bridge or
    # tailscale0. The private-address test is what keeps a br-* *uplink* from
    # passing public destinations. (A private non-LAN destination still passes
    # on a br-* uplink; README: Limitation.)
    chain to_bridge {
        oifname "docker*" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
        oifname "docker*" ip6 daddr fc00::/7 accept
        oifname "br-*" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
        oifname "br-*" ip6 daddr fc00::/7 accept
        oifname "podman*" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
        oifname "podman*" ip6 daddr fc00::/7 accept
        oifname "cni*" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
        oifname "cni*" ip6 daddr fc00::/7 accept
    }
}
NFT_EOF
}

asset_killswitch_service() {
cat <<'KS_EOF'
[Unit]
Description=Mullvad/Tailscale fail-closed kill-switch (nftables)
Wants=network-pre.target
After=nftables.service
PartOf=nftables.service
ReloadPropagatedFrom=nftables.service
Before=network-pre.target tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables.d/mullvad-killswitch.nft
ExecReload=/usr/sbin/nft -f /etc/nftables.d/mullvad-killswitch.nft

[Install]
WantedBy=multi-user.target
KS_EOF
}

asset_healthcheck_service() {
cat <<'HC_EOF'
[Unit]
Description=Self-heal Tailscale/Mullvad exit node if connectivity is down
After=tailscaled.service mullvad-killswitch.service
Wants=tailscaled.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mullvad-rotate.sh --check-only
HC_EOF
}

asset_healthcheck_timer() {
cat <<'HT_EOF'
[Unit]
Description=Check Mullvad exit-node connectivity every 15 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
HT_EOF
}

# Templated variants (apply per-deployment config).
# Uses bash to shell-quote values with printf '%q', then substitutes them
# into the template using awk with ENVIRON (no regex/replacement metacharacters
# involved), so special characters (&, |, ", $, etc.) are written literally and
# safely. ENVIRON is used instead of -v because -v processes backslash escapes.
rotate_templated() {   # $1 = space-separated LAN subnets to keep off the tunnel
    local lan_subnets="$1"
    # Pre-quote all values using bash printf '%q' (safe for eval)
    local cf pn ls
    cf=$(printf %q "${MULLVAD_COUNTRY_FILTER}")
    pn=$(printf %q "${MULLVAD_PREFERRED_NODE}")
    ls=$(printf %q "${lan_subnets}")
    # Export for awk ENVIRON access
    export cf pn ls
    asset_rotate | awk '
        /^COUNTRY_FILTER=/ {
            print "COUNTRY_FILTER=" ENVIRON["cf"]
            next
        }
        /^PREFERRED_NODE=/ {
            print "PREFERRED_NODE=" ENVIRON["pn"]
            next
        }
        /^LAN_SUBNETS=/ {
            print "LAN_SUBNETS=" ENVIRON["ls"]
            next
        }
        { print }
    '
}
nft_templated() {   # $1 = LAN value for the nft `define LAN` line (e.g. "{ 192.168.1.0/24 }")
    local lan_value="$1"
    export lan_value
    asset_nft | awk '
        /^define LAN = / {
            print "define LAN = " ENVIRON["lan_value"]
            next
        }
        { print }
    '
}

# Union of every running guest's own LAN subnet(s), collected up-front by
# collect_guest_lans() so each guest can be kept reachable to all the others.
GUEST_LAN_SET=""

# resolve_lan_list: echo a space-separated list of subnets to keep reachable for
# one guest — the guest's own auto-detected LAN(s) (filtered to private only),
# every other running guest's LAN(s) on the node (already private from the
# pre-scan), plus any operator-specified extras (valid CIDR, prefix >= 8),
# falling back to the RFC1918 private ranges so a guest is never locked out.
resolve_lan_list() {   # engine id
    local detected="" extras="" guests="" all
    if [[ "$MULLVAD_LAN_AUTODETECT" == "1" ]]; then
        detected="$(run_guest "$1" "$2" "$CMD_DETECT_LAN" 2>/dev/null | tr -d '\r')"
        # Filter auto-detected subnets through private_cidr_filter; log any dropped.
        if [[ -n "$detected" ]]; then
            local kept dropped
            kept="$(printf '%s\n' "$detected" | tr ' ' '\n' | private_cidr_filter | paste -sd' ' -)"
            dropped="$(printf '%s\n' "$detected" | tr ' ' '\n' | { grep -vxF -f <(printf '%s\n' "$kept" | tr ' ' '\n') || true; } | paste -sd' ' -)"
            [[ -n "$dropped" ]] && printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "resolve_lan_list: ${1}/${2} ignoring non-private subnet(s): ${dropped}" >&2
            detected="$kept"
        fi
    fi
    [[ "$MULLVAD_LAN_INCLUDE_GUESTS" == "1" ]] && guests="$GUEST_LAN_SET"
    extras="$(validate_lan_extras)" || return 1
    # normalise to one CIDR per line, keep only things that look like subnets, dedupe.
    all="$(printf '%s %s %s\n' "$extras" "$detected" "$guests" | tr ' ' '\n' | grep -E '/[0-9]+$' | sort -u || true)"
    [[ -n "$all" ]] || all=$'10.0.0.0/8\n172.16.0.0/12\n192.168.0.0/16'
    printf '%s' "$(printf '%s\n' "$all" | paste -sd' ' -)"
}

# validate_lan_extras: validate MULLVAD_LAN_SUBNET entries and print normalized ones.
# Each must be a valid IPv4 CIDR with prefix >= 8. Exits non-zero on any invalid entry.
# Uses cidr_network for validation and normalization (host bits cleared).
# Called from main() and resolve_lan_list().
validate_lan_extras() {
    [[ -n "$MULLVAD_LAN_SUBNET" ]] || { echo ""; return 0; }
    local -a entries
    local entry norm prefix
    # Split without globbing: IFS=', ' reads the comma/space separated list safely.
    IFS=', ' read -ra entries <<<"$MULLVAD_LAN_SUBNET"
    for entry in "${entries[@]}"; do
        [[ -n "$entry" ]] || continue
        norm="$(cidr_network "$entry" 2>/dev/null)" || { log "FATAL: MULLVAD_LAN_SUBNET: invalid CIDR '$entry'" >&2; return 1; }
        prefix="${norm##*/}"
        (( prefix >= 8 )) || { log "FATAL: MULLVAD_LAN_SUBNET: prefix length must be >= 8, got '$entry' (normalised: $norm)" >&2; return 1; }
        printf '%s ' "$norm"
    done
}

# validate_preferred_node: require the full Mullvad exit node DNS name.
# An empty value keeps the existing behaviour (no preferred node).
validate_preferred_node() {
    [[ -n "$MULLVAD_PREFERRED_NODE" ]] || return 0
    [[ "$MULLVAD_PREFERRED_NODE" =~ ^[a-z0-9][a-z0-9-]*\.mullvad\.ts\.net$ ]] || {
        log "FATAL: MULLVAD_PREFERRED_NODE must be a full Mullvad exit node name like us-bos-wg-101.mullvad.ts.net (as shown by tailscale exit-node list), got '$MULLVAD_PREFERRED_NODE'" >&2
        return 1
    }
}

# lan_nft_set: turn a space-separated subnet list into an nft set literal,
# e.g. "192.168.1.0/24 192.168.2.0/24" -> "{ 192.168.1.0/24, 192.168.2.0/24 }".
lan_nft_set() {   # "a b c"
    local list
    list="$(printf '%s' "$1" | tr ' ' '\n' | grep -E '/[0-9]+$' | paste -sd, - | sed 's/,/, /g')"
    printf '{ %s }' "$list"
}

### ---- In-guest command snippets ------------------------------------------
GUEST_PM='pm_install(){ if command -v apt-get >/dev/null 2>&1; then export DEBIAN_FRONTEND=noninteractive; apt-get update -y >/dev/null && apt-get install -y "$@"; elif command -v dnf >/dev/null 2>&1; then dnf install -y "$@"; elif command -v yum >/dev/null 2>&1; then yum install -y "$@"; else echo "no supported package manager"; return 1; fi; }'

CMD_HAS_SYSTEMD='test -d /run/systemd/system'
# shellcheck disable=SC2016
CMD_TS_PROBE='b=0; command -v tailscale >/dev/null 2>&1 && b=1; f=0; p=0; s=/var/lib/tailscale/tailscaled.state; if [ -s "$s" ]; then f=1; grep -qE "\"(_current-profile|_profiles|_daemon|profile-[^\"]+)\"" "$s" && p=1; fi; [ -n "$(ls -A /var/lib/tailscale 2>/dev/null)" ] && f=1; svc=$(systemctl is-active tailscaled 2>/dev/null); st=""; if [ "$b" = 1 ]; then for i in 1 2 3 4 5; do st=$(tailscale status --json 2>/dev/null | sed -n "s/.*\"BackendState\": *\"\([A-Za-z]*\)\".*/\1/p" | head -n1); case "$st" in ""|NoState|Starting) [ "$i" = 5 ] || sleep 2 ;; *) break ;; esac; done; fi; echo "bin=$b state=$f profile=$p svc=${svc:-none} backend=${st:-unknown}"'
CMD_PROTECTED='test -x /usr/local/bin/mullvad-rotate.sh && systemctl is-enabled --quiet mullvad-killswitch.service && systemctl is-active --quiet mullvad-healthcheck.timer && nft list table inet mullvad_killswitch >/dev/null 2>&1'
CMD_MULLVAD_AVAIL='tailscale exit-node list 2>/dev/null | grep -qi "mullvad.ts.net"'
# Print the guest's own directly-connected IPv4 LAN subnet(s), excluding
# loopback, link-local, and the Tailscale CGNAT range (100.64.0.0/10).
CMD_DETECT_LAN='ip -o -4 route show scope link 2>/dev/null | cut -d" " -f1 | grep "/" | grep -vE "^(127|169\.254|100)\." | sort -u | tr "\n" " "'
CMD_INSTALL_TS="$GUEST_PM"'; command -v curl >/dev/null 2>&1 || pm_install curl ca-certificates; curl -fsSL https://tailscale.com/install.sh | sh'
CMD_INSTALL_KS_DEPS="$GUEST_PM"'; command -v nft >/dev/null 2>&1 || pm_install nftables; command -v jq >/dev/null 2>&1 || pm_install jq; mkdir -p /etc/nftables.d /etc/systemd/system'
# Use restart (not just enable --now) so a re-push actually reloads the freshly
# templated nft ruleset / units — enable --now is a no-op on an already-active
# oneshot service and would leave the old LAN set loaded in the kernel.
CMD_ENABLE='systemctl daemon-reload && systemctl enable mullvad-killswitch.service && systemctl restart mullvad-killswitch.service && systemctl enable mullvad-healthcheck.timer && systemctl restart mullvad-healthcheck.timer'
CMD_KICK='/usr/local/bin/mullvad-rotate.sh'
CMD_VERIFY='test -x /usr/local/bin/mullvad-rotate.sh && systemctl is-active --quiet mullvad-healthcheck.timer && nft list table inet mullvad_killswitch >/dev/null 2>&1'

### ---- Host prerequisites ---------------------------------------------------
require_host_tools() {
    local t
    for t in pvesh pct qm jq base64; do
        command -v "$t" >/dev/null 2>&1 || die "required host tool not found: $t"
    done
}

host_tun_builtin() {
    grep -qE '(^|/)tun\.ko' "/lib/modules/$(uname -r)/modules.builtin" 2>/dev/null
}

host_tun_loaded() { [[ -d /sys/module/tun ]]; }

ensure_host_tun() {
    if host_tun_builtin; then
        log "Host: tun is built into the kernel — nothing to load"
        return 0
    fi
    if host_tun_loaded; then
        log "Host: tun module already loaded"
        return 0
    fi
    if $DRY; then
        log "Host: WOULD modprobe tun and add it to /etc/modules-load.d/tun.conf (dry run)"
        return 0
    fi
    modprobe tun 2>/dev/null || log "WARN: could not modprobe tun on host"
    grep -qxF tun /etc/modules-load.d/tun.conf 2>/dev/null \
        || echo tun >> /etc/modules-load.d/tun.conf 2>/dev/null \
        || log "WARN: could not persist tun in /etc/modules-load.d/tun.conf"
}

sanitize_hostname() { printf '%s' "$1" | tr -c 'a-zA-Z0-9-' '-' | sed 's/-\+/-/g; s/^-//; s/-$//'; }

build_up_cmd() {   # $1 hostname -> echoes the in-guest `tailscale up ...` command
    local host="$1" cmd
    cmd="tailscale up --auth-key='file:${TS_AUTHKEY_GUEST_PATH}' --hostname='${host}'"
    [[ -n "$TS_LOGIN_SERVER" ]] && cmd+=" --login-server='${TS_LOGIN_SERVER}'"
    [[ -n "$TS_EXTRA_ARGS"   ]] && cmd+=" ${TS_EXTRA_ARGS}"
    # If an exit node is used at enrollment (e.g. pinned via TS_EXTRA_ARGS),
    # allow direct LAN access automatically so we don't lose the web UI / SSH
    # to the tunnel before the first rotation. Skip if the caller set it.
    if [[ "$cmd" == *--exit-node* && "$cmd" != *--exit-node-allow-lan-access* ]]; then
        cmd+=" --exit-node-allow-lan-access=true"
    fi
    printf '%s' "$cmd"
}

### ---- Generic guest exec / file push -------------------------------------
# vm_guest_exec: run a command in a VM via the guest agent; echoes out-data,
# returns the guest command's exit code.
vm_guest_exec() {
    local vmid="$1" cmd="$2" json rc out
    json="$(qm guest exec "$vmid" --timeout "$VM_EXEC_TIMEOUT" -- bash -c "$cmd" 2>/dev/null)" || return 90
    rc="$(printf '%s' "$json"  | jq -r '.exitcode // empty' 2>/dev/null)"
    out="$(printf '%s' "$json" | jq -r '."out-data" // empty' 2>/dev/null)"
    [[ -n "$out" ]] && printf '%s' "$out"
    [[ -n "$rc" ]] || rc=91
    return "$rc"
}

push_authkey() {
    local engine="$1" id="$2" tmp rc
    case "$engine" in
        lxc)
            tmp="$(umask 077; mktemp)" || return 1
            printf '%s' "$TS_AUTHKEY" > "$tmp"
            pct push "$id" "$tmp" "$TS_AUTHKEY_GUEST_PATH" --perms 0600
            rc=$?
            rm -f "$tmp"
            return "$rc"
            ;;
        vm)
            printf '%s' "$TS_AUTHKEY" \
                | qm guest exec "$id" --timeout "$VM_EXEC_TIMEOUT" --pass-stdin 1 -- \
                    sh -c "umask 077; cat > '$TS_AUTHKEY_GUEST_PATH'" >/dev/null 2>&1
            ;;
    esac
}

remove_authkey() {
    run_guest "$1" "$2" "rm -f '$TS_AUTHKEY_GUEST_PATH'" >/dev/null 2>&1 || true
}

run_guest() {   # engine id cmd
    case "$1" in
        lxc) pct exec "$2" -- bash -c "$3" ;;
        vm)  vm_guest_exec "$2" "$3" ;;
    esac
}

# Atomic: decode into PATH.new.PID beside the target, chmod, (for *.nft, and
# when the guest has nft) syntax-check, then mv over the target. A push that dies
# halfway, or a ruleset nft rejects, leaves the old file untouched.
push_file() {   # engine id path mode   (file content on stdin)
    local engine="$1" id="$2" path="$3" mode="$4" b64 dir cmd check=""
    b64="$(base64 -w0)"
    dir="$(dirname "$path")"
    # shellcheck disable=SC2016  # $t expands in the guest, not here
    case "$path" in
        *.nft) check='&& { ! command -v nft >/dev/null 2>&1 || nft -c -f "$t"; }' ;;
    esac
    cmd="t='$path.new.'\$\$; mkdir -p '$dir' && { printf '%s' '$b64' | base64 -d > \"\$t\" && chmod $mode \"\$t\" $check && mv -f \"\$t\" '$path'; } || { rm -f \"\$t\"; exit 1; }"
    run_guest "$engine" "$id" "$cmd"
}

### ---- LXC helpers ----------------------------------------------------------
lxc_conf_path() { printf '%s/%s.conf' "$PVE_LXC_CONF_DIR" "$1"; }

# A CT config is the current settings first, then one [name] section per
# snapshot with its own copy of the settings. Only the lines before the first
# [..] header are the container's current settings.
lxc_current_settings() {   # $1 vmid -> echoes the current settings
    awk '/^\[.+\]$/ { exit } { print }' "$(lxc_conf_path "$1")" 2>/dev/null || true
}

lxc_is_unprivileged() { lxc_current_settings "$1" | grep -q '^unprivileged: 1'; }

wait_for_lxc_ready() {
    local vmid="$1" i
    for (( i=0; i<LXC_READY_TIMEOUT; i++ )); do
        pct exec "$vmid" -- true >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}

LXC_TUN_DEV_LINE='lxc.cgroup2.devices.allow: c 10:200 rwm'
LXC_TUN_MNT_LINE='lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file'

lxc_tun_configured() {   # only the current settings count, never a snapshot section
    local cur
    cur="$(lxc_current_settings "$1")"
    grep -q '^lxc.cgroup2.devices.allow: c 10:200 rwm' <<<"$cur" \
        && grep -q '^lxc.mount.entry: /dev/net/tun' <<<"$cur"
}

enable_tun_lxc() {   # returns 0 = no change, 1 = changed (reboot needed)
    local vmid="$1" conf cur add="" tmp
    conf="$(lxc_conf_path "$vmid")"
    cur="$(lxc_current_settings "$vmid")"
    grep -q '^lxc.cgroup2.devices.allow: c 10:200 rwm' <<<"$cur" \
        || add+="${LXC_TUN_DEV_LINE}"$'\n'
    grep -q '^lxc.mount.entry: /dev/net/tun' <<<"$cur" \
        || add+="${LXC_TUN_MNT_LINE}"$'\n'
    [[ -z "$add" ]] && return 0
    if [[ ! -f "$conf" ]]; then
        log "  [CT $vmid] WARN: $conf not found; /dev/net/tun lines NOT written"
        return 0
    fi
    tmp="$(mktemp)" || { log "  [CT $vmid] WARN: mktemp failed; /dev/net/tun lines NOT written"; return 0; }
    # Insert at the end of the current settings, before the blank lines that
    # separate them from the first snapshot header.
    if ! awk -v add="$add" '
        { l[NR] = $0 }
        END {
            n = NR
            for (i = 1; i <= NR; i++) if (l[i] ~ /^\[.+\]$/) { n = i - 1; h = 1; break }
            while (h && n > 0 && l[n] ~ /^[[:space:]]*$/) n--
            for (i = 1; i <= n; i++) print l[i]
            printf "%s", add
            for (i = n + 1; i <= NR; i++) print l[i]
        }' "$conf" > "$tmp"; then
        log "  [CT $vmid] WARN: rewriting $conf failed; left untouched, /dev/net/tun lines NOT written"
        rm -f "$tmp"; return 0
    fi
    # The rewrite must be the original plus exactly the added lines; anything
    # else (full disk, truncated output) must never replace the CT config.
    local want got
    want=$(( $(awk 'END { print NR }' "$conf") + $(grep -c '' <<<"${add%$'\n'}") ))
    got="$(awk 'END { print NR }' "$tmp")"
    if [[ "$got" != "$want" ]]; then
        log "  [CT $vmid] WARN: rewritten config has $got lines, expected $want; $conf left untouched, /dev/net/tun lines NOT written"
        rm -f "$tmp"; return 0
    fi
    if ! cat "$tmp" > "$conf"; then
        log "  [CT $vmid] WARN: writing $conf failed; /dev/net/tun lines NOT written"
        rm -f "$tmp"; return 0
    fi
    rm -f "$tmp"
    return 1
}

### ---- VM helpers -----------------------------------------------------------
vm_agent_ready() { qm guest cmd "$1" ping >/dev/null 2>&1; }

wait_for_vm_agent() {
    local vmid="$1" i
    for (( i=0; i<VM_AGENT_TIMEOUT; i++ )); do
        vm_agent_ready "$vmid" && return 0
        sleep 1
    done
    return 1
}

### ---- Kill-switch deployment (engine-agnostic) ----------------------------
deploy_killswitch() {   # engine id label
    local engine="$1" id="$2" label="$3"

    log "  [$label] installing kill-switch dependencies (nftables, jq)"
    run_guest "$engine" "$id" "$CMD_INSTALL_KS_DEPS" \
        || { log "  [$label] FAILED to install dependencies"; return 1; }

    local lan_list lan_set
    lan_list="$(resolve_lan_list "$engine" "$id")"
    lan_set="$(lan_nft_set "$lan_list")"
    log "  [$label] LAN kept reachable: $lan_set"

    log "  [$label] rendering kill-switch assets"
    local rotate_script nft_ruleset
    rotate_script="$(rotate_templated "$lan_list")" || { log "  [$label] FAILED to render rotate script"; return 1; }
    [[ -n "$rotate_script" ]] || { log "  [$label] FAILED: rendered rotate script is empty"; return 1; }
    # Validate syntax before pushing
    bash -n <<<"$rotate_script" || { log "  [$label] FAILED: rendered rotate script has syntax errors"; return 1; }

    nft_ruleset="$(nft_templated "$lan_set")" || { log "  [$label] FAILED to render nft ruleset"; return 1; }
    [[ -n "$nft_ruleset" ]] || { log "  [$label] FAILED: rendered nft ruleset is empty"; return 1; }

    log "  [$label] pushing kill-switch assets"
    printf '%s\n' "$rotate_script" | push_file "$engine" "$id" /usr/local/bin/mullvad-rotate.sh 755 || return 1
    printf '%s\n' "$nft_ruleset"   | push_file "$engine" "$id" /etc/nftables.d/mullvad-killswitch.nft 644 || return 1
    asset_killswitch_service    | push_file "$engine" "$id" /etc/systemd/system/mullvad-killswitch.service 644 || return 1
    asset_healthcheck_service   | push_file "$engine" "$id" /etc/systemd/system/mullvad-healthcheck.service 644 || return 1
    asset_healthcheck_timer     | push_file "$engine" "$id" /etc/systemd/system/mullvad-healthcheck.timer 644 || return 1

    log "  [$label] enabling firewall service + 15-min self-heal timer"
    run_guest "$engine" "$id" "$CMD_ENABLE" || { log "  [$label] FAILED to enable units"; return 1; }

    log "  [$label] kicking first rotation to select a verified exit node"
    if ! run_guest "$engine" "$id" "$CMD_KICK"; then
        log "  [$label] WARN: initial rotation did not verify a tunnel (timer will keep retrying)"
    fi

    run_guest "$engine" "$id" "$CMD_VERIFY" \
        || { log "  [$label] FAILED post-deploy verification"; return 1; }
    return 0
}

### ---- Per-guest orchestration ---------------------------------------------
ts_classify() {
    local probe="$1" bin state profile svc backend
    if [[ ! "$probe" =~ bin=([01])\ state=([01])\ profile=([01])\ svc=([^ ]*)\ backend=([A-Za-z]+) ]]; then
        printf 'keep|could not read Tailscale state from the guest'
        return 0
    fi
    bin="${BASH_REMATCH[1]}"; state="${BASH_REMATCH[2]}"; profile="${BASH_REMATCH[3]}"
    svc="${BASH_REMATCH[4]}"; backend="${BASH_REMATCH[5]}"

    if [[ "$backend" == "Running" ]]; then
        printf 'ready|'
    elif [[ "$profile" == "1" && "$backend" == "unknown" ]]; then
        printf 'keep|Tailscale has a login profile but its status could not be read after retries (tailscaled: %s)' "$svc"
    elif [[ "$profile" == "1" ]]; then
        printf 'keep|Tailscale has a login profile but its backend is %s (tailscaled: %s)' "$backend" "$svc"
    elif [[ "$bin" == "0" && "$state" == "1" ]]; then
        printf 'keep|/var/lib/tailscale holds state but the tailscale binary is missing'
    elif [[ "$bin" == "0" ]]; then
        printf 'install|'
    elif [[ "$backend" == "NeedsLogin" ]]; then
        printf 'enroll|'
    elif [[ "$backend" == "unknown" ]]; then
        printf 'keep|tailscale is installed but its status could not be read after retries (tailscaled: %s)' "$svc"
    else
        printf 'keep|tailscale is installed but its backend is %s (tailscaled: %s)' "$backend" "$svc"
    fi
}

guest_reboot() {
    case "$1" in
        lxc) pct reboot "$2" >/dev/null 2>&1 || true; wait_for_lxc_ready "$2" ;;
        vm)  qm reboot "$2" >/dev/null 2>&1 || true; wait_for_vm_agent "$2" ;;
    esac
}

enroll_guest() {
    local engine="$1" id="$2" label="$3" host="$4" action="$5"

    if [[ -z "$TS_AUTHKEY" ]]; then
        log "  [$label] FAILED — guest needs Tailscale enrollment but TS_AUTHKEY is not set"
        return 1
    fi

    if [[ "$engine" == "lxc" && "$action" == "install" ]]; then
        lxc_is_unprivileged "$id" && log "  [$label] WARN: unprivileged CT — /dev/net/tun may need a privileged container"
        if ! enable_tun_lxc "$id"; then
            log "  [$label] added /dev/net/tun to config — rebooting CT"
            guest_reboot lxc "$id" || { log "  [$label] FAILED — CT not ready after reboot"; return 1; }
        fi
    fi

    if [[ "$action" == "install" ]]; then
        log "  [$label] installing Tailscale"
        run_guest "$engine" "$id" "$CMD_INSTALL_TS" || { log "  [$label] FAILED to install Tailscale"; return 1; }
    fi

    log "  [$label] enrolling into tailnet as '$host'"
    push_authkey "$engine" "$id" || { log "  [$label] FAILED to place the auth key in the guest"; return 1; }
    if ! run_guest "$engine" "$id" "$(build_up_cmd "$host")"; then
        log "  [$label] join failed — rebooting and retrying once"
        guest_reboot "$engine" "$id" || true
        push_authkey "$engine" "$id" || { log "  [$label] FAILED to place the auth key in the guest"; return 1; }
        run_guest "$engine" "$id" "$(build_up_cmd "$host")" \
            || { remove_authkey "$engine" "$id"; log "  [$label] FAILED to join tailnet"; return 1; }
    fi
    remove_authkey "$engine" "$id"
    return 0
}

skip_guest() {
    if $DRY; then
        log "  [$1] WOULD skip — $2"
    else
        log "  [$1] SKIP — $2"
    fi
    inc SKIPPED
}

dry_enroll_report() {
    local engine="$1" id="$2" label="$3" host="$4" action="$5" steps=""
    if [[ -z "$TS_AUTHKEY" ]]; then
        log "  [$label] WOULD fail — guest needs Tailscale enrollment but TS_AUTHKEY is not set"
        inc WOULD_FAIL
        return 0
    fi
    if [[ "$engine" == "lxc" && "$action" == "install" ]] && ! lxc_tun_configured "$id"; then
        steps+="add /dev/net/tun to the CT config and reboot the CT, "
    fi
    [[ "$action" == "install" ]] && steps+="install Tailscale, "
    log "  [$label] WOULD enroll — ${steps}join the tailnet as '$host', then deploy if a Mullvad exit node becomes visible (dry run)"
    inc WOULD_ENROLL
}

process_guest() {
    local engine="$1" vmid="$2" name="$3" kind label host probe verdict action reason
    if [[ "$engine" == "lxc" ]]; then
        kind="LXC"; label="ct/${vmid} (${name})"
        host="$(sanitize_hostname "${TS_HOSTNAME_PREFIX_LXC}${name}")"
    else
        kind="VM"; label="vm/${vmid} (${name})"
        host="$(sanitize_hostname "${TS_HOSTNAME_PREFIX_VM}${name}")"
    fi
    log "$kind $label"

    if [[ "$engine" == "vm" ]] && ! wait_for_vm_agent "$vmid"; then
        skip_guest "$label" "qemu-guest-agent not responding (install & start it in the guest)"; return 0
    fi
    if run_guest "$engine" "$vmid" "$CMD_PROTECTED"; then
        if ! $FORCE; then
            skip_guest "$label" "kill-switch already installed & scheduled (set FORCE_REDEPLOY=1 to re-push)"; return 0
        fi
        if $DRY; then
            log "  [$label] FORCE_REDEPLOY — already protected; checking whether a re-push would go ahead"
        else
            log "  [$label] FORCE_REDEPLOY — re-pushing assets to already-protected guest"
        fi
    fi
    if ! run_guest "$engine" "$vmid" "$CMD_HAS_SYSTEMD"; then
        skip_guest "$label" "guest is not systemd-based"; return 0
    fi

    probe="$(run_guest "$engine" "$vmid" "$CMD_TS_PROBE" 2>/dev/null | tr -d '\r')" || true
    verdict="$(ts_classify "$probe")"
    action="${verdict%%|*}"; reason="${verdict#*|}"
    case "$action" in
        ready)
            log "  [$label] Tailscale already active" ;;
        install|enroll)
            if $DRY; then
                dry_enroll_report "$engine" "$vmid" "$label" "$host" "$action"; return 0
            fi
            enroll_guest "$engine" "$vmid" "$label" "$host" "$action" || { inc FAILED; return 0; } ;;
        *)
            skip_guest "$label" "WARN: ${reason}. Not rebooting or re-enrolling a guest that may already be on the tailnet; fix Tailscale in the guest and re-run."
            return 0 ;;
    esac

    if ! run_guest "$engine" "$vmid" "$CMD_MULLVAD_AVAIL"; then
        skip_guest "$label" "no Mullvad exit node visible on tailnet (nothing to protect with)"; return 0
    fi

    if $DRY; then
        log "  [$label] WOULD deploy — LAN kept reachable: $(lan_nft_set "$(resolve_lan_list "$engine" "$vmid")") (dry run)"
        inc WOULD_DEPLOY
        return 0
    fi

    if deploy_killswitch "$engine" "$vmid" "$label"; then
        log "  [$label] SUCCESS — kill-switch deployed & scheduled"; inc SUCCESS
    else
        inc FAILED
    fi
}

### ---- Guest enumeration & selection ---------------------------------------
# list_guests: echo TSV rows "vmid<TAB>status<TAB>name" for one engine.
list_guests() {   # lxc | qemu
    pvesh get "/nodes/$PVE_NODE/$1" --output-format json \
        | jq -r '.[] | [.vmid, .status, .name] | @tsv'
}

# guest_rows ENG: like list_guests, but into the global GUEST_ROWS and with a
# return status that survives (a failure inside `done < <(list_guests ..)` is
# invisible to set -e, so callers loop over "$GUEST_ROWS" with a here-string).
GUEST_ROWS=""
guest_rows() {   # lxc | qemu
    # stdout = rows; stderr goes to a temp file and is only shown on failure
    local errf err
    errf="$(mktemp)"
    if GUEST_ROWS="$(list_guests "$1" 2>"$errf")"; then
        rm -f "$errf"; return 0
    fi
    err="$(cat "$errf")"; rm -f "$errf"
    log "pvesh: cannot list $1 guests on node '$PVE_NODE': ${err:-no output}"
    GUEST_ROWS=""
    return 1
}

# select_guests: populate SELECTED_IDS with the vmids to deploy to. Enumerates
# the RUNNING guests once, then resolves the selection from (in priority order):
#   1. SELECT_GUESTS       — explicit space/comma vmid list (non-interactive)
#   2. no terminal         — every running guest (historical default; cron/pipe)
#   3. whiptail checklist  — interactive TUI, all guests pre-checked
#   4. numbered text prompt — fallback when whiptail is absent
select_guests() {
    local vmid status name eng elabel
    local -a run_ids=() run_desc=()
    for eng in lxc qemu; do
        [[ "$eng" == "lxc" ]] && elabel="ct" || elabel="vm"
        guest_rows "$eng" || die "pvesh failed listing $eng guests on node '$PVE_NODE' — not continuing with an incomplete guest list"
        while IFS=$'\t' read -r vmid status name; do
            [[ "$status" == "running" ]] || continue
            run_ids+=("$vmid")
            run_desc+=("$elabel  ${name:-<noname>}")
        done <<< "$GUEST_ROWS"
    done

    (( ${#run_ids[@]} > 0 )) || die "no running guests found on node '$PVE_NODE'"

    # 1. Explicit non-interactive selection.
    if [[ -n "$SELECT_GUESTS" ]]; then
        local tok
        for tok in $(printf '%s' "$SELECT_GUESTS" | tr ',' ' '); do
            if printf '%s\n' "${run_ids[@]}" | grep -qxF "$tok"; then
                SELECTED_IDS+=" $tok"
            else
                log "WARN: SELECT_GUESTS id '$tok' is not a running guest on '$PVE_NODE' — ignoring"
            fi
        done
        # Word splitting is wanted: one vmid per line for sort.
        # shellcheck disable=SC2086
        SELECTED_IDS="$(printf '%s\n' $SELECTED_IDS | sort -un | paste -sd' ' -)"
        [[ -n "$SELECTED_IDS" ]] || die "SELECT_GUESTS matched no running guests"
        return 0
    fi

    # 2. No terminal → historical behavior: every running guest.
    if [[ ! -t 0 || ! -t 1 ]]; then
        SELECTED_IDS="$(printf '%s ' "${run_ids[@]}")"
        log "No terminal attached and SELECT_GUESTS unset — deploying to all running guests."
        return 0
    fi

    # 3. Interactive whiptail checklist.
    if command -v whiptail >/dev/null 2>&1; then
        local -a items=() ; local i rc=0 chosen
        for i in "${!run_ids[@]}"; do
            items+=("${run_ids[$i]}" "${run_desc[$i]}" ON)
        done
        chosen="$(whiptail --title "bulkvpn — select guests" \
            --checklist "Space toggles, Enter confirms. Deploy the kill-switch to:" \
            20 72 "$(( ${#run_ids[@]} < 12 ? ${#run_ids[@]} : 12 ))" \
            "${items[@]}" 3>&1 1>&2 2>&3)" || rc=$?
        (( rc == 0 )) || { log "Selection cancelled — nothing deployed."; exit 0; }
        SELECTED_IDS="$(printf '%s' "$chosen" | tr -d '"')"   # tags come back quoted
        [[ -n "$SELECTED_IDS" ]] || { log "No guests selected — nothing deployed."; exit 0; }
        return 0
    fi

    # 4. Plain numbered text fallback.
    local i tok reply
    printf '\nSelect guests to deploy the kill-switch to (node %s):\n\n' "$PVE_NODE"
    for i in "${!run_ids[@]}"; do
        printf '  %2d) %-8s %s\n' "$(( i + 1 ))" "${run_ids[$i]}" "${run_desc[$i]}"
    done
    printf '\nEnter list numbers and/or vmids separated by spaces, or "all" [all]: '
    read -r reply || reply="all"
    if [[ -z "$reply" || "$reply" == "all" ]]; then
        SELECTED_IDS="$(printf '%s ' "${run_ids[@]}")"; return 0
    fi
    for tok in $reply; do
        if printf '%s\n' "${run_ids[@]}" | grep -qxF "$tok"; then
            SELECTED_IDS+=" $tok"                                 # a vmid
        elif [[ "$tok" =~ ^[0-9]+$ ]] && (( tok >= 1 && tok <= ${#run_ids[@]} )); then
            SELECTED_IDS+=" ${run_ids[$(( tok - 1 ))]}"           # a list index
        else
            log "WARN: '$tok' is neither a listed number nor a running vmid — ignoring"
        fi
    done
    # Word splitting is wanted: one vmid per line for sort.
    # shellcheck disable=SC2086
    SELECTED_IDS="$(printf '%s\n' $SELECTED_IDS | sort -un | paste -sd' ' -)"
    [[ -n "$SELECTED_IDS" ]] || { log "No valid guests selected — nothing deployed."; exit 0; }
}

### ---- Cross-guest LAN discovery -------------------------------------------
cidr_network() {
    local a b c d len n m
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
    len=$((10#${BASH_REMATCH[5]}))
    (( a < 256 && b < 256 && c < 256 && d < 256 && len <= 32 )) || return 1
    n=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    m=$(( len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    n=$(( n & m ))
    printf '%d.%d.%d.%d/%d\n' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 )) "$len"
}

lan_cidr_filter() {
    grep -E '^[0-9.]+/[0-9]+$' | grep -vE '^(127|169\.254|100)\.' | sort -u || true
}

private_cidr_filter() {
    awk -F'[./]' '
        NF == 5 && (($1 == 10 && $5 >= 8) ||
                    ($1 == 172 && $2 >= 16 && $2 <= 31 && $5 >= 12) ||
                    ($1 == 192 && $2 == 168 && $5 >= 16)) { print }'
}

host_bridge_subnets() {
    local dev="$1"
    [[ -n "$dev" ]] || return 0
    [[ -n "${2:-}" ]] && dev="${1}.${2}"
    { ip -4 -o route show dev "$dev" scope link 2>/dev/null || true; } | awk '{ print $1 }'
}

pve_net_subnets() {
    local cfg="$1" line idx kv bridge tag ip
    local -a kvs=()
    local -A net_bridge=() net_tag=() net_ip=()
    while IFS= read -r line; do
        [[ "$line" =~ ^(net|ipconfig)([0-9]+):\ (.*)$ ]] || continue
        idx="${BASH_REMATCH[2]}"
        IFS=, read -ra kvs <<<"${BASH_REMATCH[3]}"
        for kv in "${kvs[@]}"; do
            case "$kv" in
                bridge=*) net_bridge[$idx]="${kv#bridge=}" ;;
                tag=*)    net_tag[$idx]="${kv#tag=}" ;;
                ip=*)     net_ip[$idx]="${kv#ip=}" ;;
            esac
        done
    done <<<"$cfg"
    for idx in "${!net_bridge[@]}"; do
        bridge="${net_bridge[$idx]}"; tag="${net_tag[$idx]:-}"; ip="${net_ip[$idx]:-}"
        if [[ "$ip" == */* ]]; then
            cidr_network "$ip" || true
        else
            host_bridge_subnets "$bridge" "$tag"
        fi
    done
    return 0
}

vm_agent_subnets() {
    local cidr
    qm guest cmd "$1" network-get-interfaces 2>/dev/null \
        | jq -r '.[]? | select((.name // "") | test("^(lo$|tailscale|docker|br-|veth|cni|podman)") | not)
                 | ."ip-addresses"[]? | select(."ip-address-type" == "ipv4")
                 | "\(."ip-address")/\(.prefix)"' 2>/dev/null \
        | while IFS= read -r cidr; do cidr_network "$cidr" || true; done
}

is_scan_excluded() {
    [[ " $(printf '%s' "$MULLVAD_LAN_SCAN_EXCLUDE" | tr ',' ' ') " == *" $1 "* ]]
}

collect_guest_lans() {
    [[ "$MULLVAD_LAN_INCLUDE_GUESTS" == "1" ]] || return 0
    local vmid status name found kept dropped subs="" eng elabel

    log "Pre-scan: collecting LAN subnets from host-side guest config (no guest is entered) ..."
    for eng in lxc qemu; do
        [[ "$eng" == "lxc" ]] && elabel="ct" || elabel="vm"
        guest_rows "$eng" || die "pvesh failed listing $eng guests on node '$PVE_NODE' during the LAN pre-scan — refusing to deploy with the broad fallback LAN set"
        while IFS=$'\t' read -r vmid status name; do
            [[ "$status" == "running" ]] || continue
            if is_scan_excluded "$vmid"; then
                log "Pre-scan: ${elabel}/${vmid} (${name}) excluded by MULLVAD_LAN_SCAN_EXCLUDE"
                continue
            fi
            if [[ "$eng" == "lxc" ]]; then
                found="$(pve_net_subnets "$(pct config "$vmid" 2>/dev/null)" | lan_cidr_filter)"
            else
                found="$(pve_net_subnets "$(qm config "$vmid" 2>/dev/null)" | lan_cidr_filter)"
                if [[ "$MULLVAD_LAN_AGENT_QUERY" == "1" ]] && is_selected "$vmid" && vm_agent_ready "$vmid"; then
                    found="$(printf '%s\n%s\n' "$found" "$(vm_agent_subnets "$vmid")" | lan_cidr_filter)"
                fi
            fi
            kept="$(printf '%s\n' "$found" | private_cidr_filter | paste -sd' ' -)"
            dropped="$(printf '%s\n' "$found" | { grep -vxF -f <(printf '%s\n' "$kept" | tr ' ' '\n') || true; } | paste -sd' ' -)"
            [[ -n "$dropped" ]] && log "Pre-scan: ${elabel}/${vmid} (${name}) ignoring non-private subnet(s): ${dropped} (add them with MULLVAD_LAN_SUBNET if they really are LAN)"
            if [[ -n "$kept" ]]; then
                log "Pre-scan: ${elabel}/${vmid} (${name}) -> ${kept}"
                subs+=" ${kept}"
            elif [[ -z "$found" ]]; then
                log "Pre-scan: ${elabel}/${vmid} (${name}) -> nothing derivable"
            fi
        done <<< "$GUEST_ROWS"
    done

    GUEST_LAN_SET="$(printf '%s' "$subs" | tr ' ' '\n' | lan_cidr_filter | tr '\n' ' ')"
    if [[ -n "$GUEST_LAN_SET" ]]; then
        log "Pre-scan: guest LAN subnets kept reachable everywhere: ${GUEST_LAN_SET}"
    else
        log "Pre-scan: no guest LAN subnets detected"
    fi
}

### ---- Main -----------------------------------------------------------------
main() {
    require_host_tools

    # Pick which guests to deploy to *before* redirecting output — whiptail draws
    # on stderr, so the tee redirect below must not be active during the menu.
    select_guests

    # Mirror all output to a timestamped log from here on.
    exec > >(tee -a "$LOG_FILE") 2>&1

    log "bulkvpn — Mullvad kill-switch bulk deploy"
    local lanmode; [[ "$MULLVAD_LAN_AUTODETECT" == "1" ]] && lanmode="auto${MULLVAD_LAN_SUBNET:+ +($MULLVAD_LAN_SUBNET)}" || lanmode="${MULLVAD_LAN_SUBNET:-RFC1918}"
    [[ "$MULLVAD_LAN_INCLUDE_GUESTS" == "1" ]] && lanmode+=" +all-guests"
    log "Node: $PVE_NODE   LAN: $lanmode   Country: ${MULLVAD_COUNTRY_FILTER:-any}   Dry-run: $DRY   Force-redeploy: $FORCE"
    log "Selected guests: $SELECTED_IDS"
    if [[ -z "$TS_AUTHKEY" && -n "$TS_AUTHKEY_FILE" ]]; then
        [[ -r "$TS_AUTHKEY_FILE" ]] || die "TS_AUTHKEY_FILE is set but not readable: $TS_AUTHKEY_FILE"
        TS_AUTHKEY="$(tr -d '\r\n' < "$TS_AUTHKEY_FILE")"
    fi
    [[ -n "$TS_AUTHKEY" ]] || log "TS_AUTHKEY not set — fine if every selected guest is already on the tailnet; a guest that needs enrollment will fail"
    log "Log:  $LOG_FILE"
    log "----------------------------------------------------------------------"

    # Validate MULLVAD_LAN_SUBNET early: each entry must be a valid CIDR with prefix >= 8.
    # Invalid entries stop the script before any guest is touched.
    validate_lan_extras >/dev/null || return 1

    # Validate MULLVAD_PREFERRED_NODE early: when set, it must be a full Mullvad
    # exit node DNS name. Invalid entries stop the script before any guest is touched.
    validate_preferred_node || return 1

    ensure_host_tun

    # Union every running guest's LAN subnet(s) first, so each guest's firewall
    # can keep all the other containers/VMs/LXCs on the LAN reachable.
    collect_guest_lans
    log "----------------------------------------------------------------------"

    log "Scanning LXC containers on $PVE_NODE ..."
    if guest_rows lxc; then :; else log "FAILED: pvesh could not list LXC containers on node '$PVE_NODE'"; inc FAILED; fi
    while IFS=$'\t' read -r vmid status name; do
        [[ -n "$vmid" ]] || continue   # empty list (here-string yields one blank row)
        [[ "$status" == "running" ]] || { log "LXC ct/${vmid} (${name}) SKIP — not running"; inc SKIPPED; continue; }
        is_selected "$vmid" || { log "LXC ct/${vmid} (${name}) SKIP — not selected"; inc SKIPPED; continue; }
        process_guest lxc "$vmid" "$name" || log "LXC ct/${vmid}: unexpected error (continuing)"
    done <<< "$GUEST_ROWS"

    log "----------------------------------------------------------------------"
    log "Scanning VMs on $PVE_NODE ..."
    if guest_rows qemu; then :; else log "FAILED: pvesh could not list VMs on node '$PVE_NODE'"; inc FAILED; fi
    while IFS=$'\t' read -r vmid status name; do
        [[ -n "$vmid" ]] || continue
        [[ "$status" == "running" ]] || { log "VM vm/${vmid} (${name}) SKIP — not running"; inc SKIPPED; continue; }
        is_selected "$vmid" || { log "VM vm/${vmid} (${name}) SKIP — not selected"; inc SKIPPED; continue; }
        process_guest vm "$vmid" "$name" || log "VM vm/${vmid}: unexpected error (continuing)"
    done <<< "$GUEST_ROWS"

    log "----------------------------------------------------------------------"
    if $DRY; then
        log "Done (dry run, nothing changed).  WOULD_DEPLOY=$WOULD_DEPLOY  WOULD_ENROLL=$WOULD_ENROLL  WOULD_FAIL=$WOULD_FAIL  SKIPPED=$SKIPPED  FAILED=$FAILED"
    else
        log "Done.  SUCCESS=$SUCCESS  SKIPPED=$SKIPPED  FAILED=$FAILED"
    fi
    log "Full log: $LOG_FILE"
    (( FAILED == 0 ))
}

# Test seam: with BULKVPN_LIB_ONLY=1 the script only defines its functions and
# stops here, so the checks (./check.sh) can source it without running a deploy.
# main stays in the body of the `if` (not behind `||`) so `set -e` still applies
# inside it exactly as before.
if [[ "${BULKVPN_LIB_ONLY:-}" != "1" ]]; then
    main "$@"
fi
