#!/usr/bin/env bash
# drift-check.sh - compare the bulkvpn copy deployed on each node with this repo.
#
#   ./drift-check.sh [--prom FILE] [--dir REMOTE_DIR] NODE-ADDRESS...
#
# For every node it runs ONE read-only command over ssh (BatchMode, no
# prompts): sha256sum of REMOTE_DIR/bulkvpn-deploy.sh and every file under
# REMOTE_DIR/assets. The hashes are compared with the files in this repo.
# Nothing is ever written on a node.
#
# Output: one row per node (OK / DRIFT / UNREACHABLE) and, for drifted nodes,
# one line per differing file (changed, missing, extra).
# Exit: 0 all match; 1 any node drifted; 2 no drift but a node was unreachable
# or the arguments were wrong.
#
# --prom FILE  also write a Prometheus textfile (node_exporter textfile
#              collector) atomically: bulkvpn_drift{node=..} 1/0,
#              bulkvpn_drift_files{node=..}, bulkvpn_drift_reachable{node=..}.
# --dir DIR    where the repo copy lives on the nodes (default /root/bulkvpn).
# DRIFT_SSH_OPTS  extra ssh options, e.g. "-i /path/key -l root".
set -u
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REMOTE_DIR=/root/bulkvpn
PROM=""
NODES=()

usage() { sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while (($#)); do
    case "$1" in
        --prom) PROM="${2:-}"; [[ -n "$PROM" ]] || { echo "--prom needs a file" >&2; exit 2; }; shift 2 ;;
        --dir) REMOTE_DIR="${2:-}"; [[ -n "$REMOTE_DIR" ]] || { echo "--dir needs a path" >&2; exit 2; }; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "drift-check.sh: unknown option $1" >&2; exit 2 ;;
        *) NODES+=("$1"); shift ;;
    esac
done
((${#NODES[@]})) || { usage >&2; exit 2; }

# Repo hashes, keyed by path relative to the repo root.
declare -A WANT
while read -r h p; do WANT["$p"]="$h"; done < <(
    cd "$REPO_DIR" && sha256sum bulkvpn-deploy.sh && find assets -type f | sort | xargs sha256sum
)

# Read-only remote command. REMOTE_DIR is quoted for the remote shell.
printf -v rd '%q' "$REMOTE_DIR"
REMOTE_CMD="cd $rd && sha256sum bulkvpn-deploy.sh && find assets -type f | sort | xargs sha256sum"

# shellcheck disable=SC2206  # intentional word splitting of the option string
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new ${DRIFT_SSH_OPTS:-})

rc=0 drifted=0 unreachable=0
rows=() details=() prom=()
for node in "${NODES[@]}"; do
    # shellcheck disable=SC2029  # the command is built locally on purpose
    if ! out="$(ssh "${SSH_OPTS[@]}" "$node" "$REMOTE_CMD" 2>/dev/null)"; then
        # sha256sum prints what it can before failing; a missing file is drift, not unreachable
        if [[ "$out" != *bulkvpn-deploy.sh* && "$out" != *assets/* ]]; then
            rows+=("$(printf '%-24s %-12s %s' "$node" UNREACHABLE "-")")
            unreachable=$((unreachable + 1))
            prom+=("bulkvpn_drift_reachable{node=\"$node\"} 0")
            continue
        fi
    fi
    declare -A HAVE=()
    while read -r h p; do [[ -n "${p:-}" ]] && HAVE["$p"]="$h"; done <<<"$out"
    diffs=()
    for p in "${!WANT[@]}"; do
        if [[ -z "${HAVE[$p]:-}" ]]; then diffs+=("missing  $p")
        elif [[ "${HAVE[$p]}" != "${WANT[$p]}" ]]; then diffs+=("changed  $p  (node ${HAVE[$p]:0:12}, repo ${WANT[$p]:0:12})"); fi
    done
    for p in "${!HAVE[@]}"; do [[ -n "${WANT[$p]:-}" ]] || diffs+=("extra    $p"); done
    n=${#diffs[@]}
    main="${HAVE[bulkvpn-deploy.sh]:-none}"
    if ((n)); then
        drifted=$((drifted + 1)); status=DRIFT
        while IFS= read -r l; do details+=("  $node: $l"); done < <(printf '%s\n' "${diffs[@]}" | sort)
    else status=OK; fi
    rows+=("$(printf '%-24s %-12s %-14s %s' "$node" "$status" "${main:0:12}" "$n file(s) differ")")
    prom+=("bulkvpn_drift{node=\"$node\"} $((n ? 1 : 0))" "bulkvpn_drift_files{node=\"$node\"} $n" "bulkvpn_drift_reachable{node=\"$node\"} 1")
    unset HAVE
done

printf '%-24s %-12s %-14s %s\n' NODE STATUS DEPLOYED-SHA DETAIL
printf 'repo: bulkvpn-deploy.sh %s\n' "${WANT[bulkvpn-deploy.sh]:0:12}"
printf '%s\n' "${rows[@]}"
((${#details[@]})) && { echo; printf '%s\n' "${details[@]}"; }

if [[ -n "$PROM" ]]; then
    tmp="$PROM.$$.tmp"
    {
        echo "# HELP bulkvpn_drift 1 if the deployed bulkvpn files differ from the repo."
        echo "# TYPE bulkvpn_drift gauge"
        echo "# HELP bulkvpn_drift_files Number of changed, missing or extra files."
        echo "# TYPE bulkvpn_drift_files gauge"
        echo "# HELP bulkvpn_drift_reachable 1 if the node answered over ssh."
        echo "# TYPE bulkvpn_drift_reachable gauge"
        printf '%s\n' "${prom[@]}" | sort
        echo "# TYPE bulkvpn_drift_last_run_timestamp_seconds gauge"
        echo "bulkvpn_drift_last_run_timestamp_seconds $(date +%s)"
    } >"$tmp"
    if ! mv "$tmp" "$PROM"; then echo "drift-check.sh: cannot write $PROM" >&2; rm -f "$tmp"; rc=2; fi
fi

((drifted)) && exit 1
((unreachable)) && exit 2
exit $rc
