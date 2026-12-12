#!/usr/bin/env bats
# drift-check.sh with a stub ssh: no network, nothing is run on any host.

load helpers

setup() {
    BIN="$BATS_TEST_TMPDIR/bin"; HOSTS="$BATS_TEST_TMPDIR/hosts"
    mkdir -p "$BIN" "$HOSTS"
    cat >"$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
# stub ssh: last two args are HOST and COMMAND; serve $HOSTS/HOST as the remote /root/bulkvpn
printf '%s\n' "$*" >>"$STUB_SSH_LOG"
cmd="${*: -1}"; host="${*: -2:1}"
[[ -d "$HOSTS/$host" ]] || exit 255
case "$cmd" in
    "cd '/root/bulkvpn' && sha256sum"*|"cd /root/bulkvpn && sha256sum"*|"cd "*) ;;
    *) echo "unexpected command: $cmd" >&2; exit 99 ;;
esac
[[ "$cmd" == *rm\ * || "$cmd" == *'>'* || "$cmd" == *tee* ]] && exit 98
cd "$HOSTS/$host" && sha256sum bulkvpn-deploy.sh && find assets -type f | sort | xargs sha256sum
STUB
    chmod +x "$BIN/ssh"
    export PATH="$BIN:$PATH" HOSTS STUB_SSH_LOG="$BATS_TEST_TMPDIR/ssh.log"
    : >"$STUB_SSH_LOG"
}

mkhost() {   # NAME : exact copy of the repo
    mkdir -p "$HOSTS/$1" && cp -a "$REPO/bulkvpn-deploy.sh" "$REPO/assets" "$HOSTS/$1/"
}

@test "identical node: OK, exit 0" {
    mkhost good
    run "$REPO/drift-check.sh" good
    [ "$status" -eq 0 ]
    [[ "$output" == *good*OK* ]]
}

@test "changed script: DRIFT, exit 1, names the file" {
    mkhost bad; echo '# x' >>"$HOSTS/bad/bulkvpn-deploy.sh"
    run "$REPO/drift-check.sh" bad
    [ "$status" -eq 1 ]
    [[ "$output" == *bad*DRIFT* ]]
    [[ "$output" == *"changed  bulkvpn-deploy.sh"* ]]
}

@test "missing and extra asset files are drift" {
    mkhost bad; rm "$HOSTS/bad/assets/mullvad-rotate.sh"; echo y >"$HOSTS/bad/assets/stray"
    run "$REPO/drift-check.sh" bad
    [ "$status" -eq 1 ]
    [[ "$output" == *"missing  assets/mullvad-rotate.sh"* ]]
    [[ "$output" == *"extra    assets/stray"* ]]
}

@test "several nodes: table has every row, one drifted makes exit 1" {
    mkhost a; mkhost b; echo '# x' >>"$HOSTS/b/assets/mullvad-rotate.sh"
    run "$REPO/drift-check.sh" a b
    [ "$status" -eq 1 ]
    [[ "$output" == *a*OK* && "$output" == *b*DRIFT* ]]
}

@test "unreachable node: exit 2, drift wins over unreachable" {
    mkhost a
    run "$REPO/drift-check.sh" a ghost
    [ "$status" -eq 2 ]
    [[ "$output" == *ghost*UNREACHABLE* ]]
    mkhost b; echo '# x' >>"$HOSTS/b/bulkvpn-deploy.sh"
    run "$REPO/drift-check.sh" ghost b
    [ "$status" -eq 1 ]
}

@test "ssh is called with BatchMode and only a sha256sum command" {
    mkhost a
    run "$REPO/drift-check.sh" a
    grep -q 'BatchMode=yes' "$STUB_SSH_LOG"
    [ "$(wc -l <"$STUB_SSH_LOG")" -eq 1 ]
    grep -q 'sha256sum' "$STUB_SSH_LOG"
    run grep -Eq '\brm\b|\btee\b|>|\bmv\b|\bcp\b' "$STUB_SSH_LOG"
    [ "$status" -eq 1 ]
}

@test "--prom writes a textfile with per-node gauges" {
    mkhost a; mkhost b; echo '# x' >>"$HOSTS/b/bulkvpn-deploy.sh"
    run "$REPO/drift-check.sh" --prom "$BATS_TEST_TMPDIR/d.prom" a b ghost
    [ "$status" -eq 1 ]
    grep -q '^bulkvpn_drift{node="a"} 0$' "$BATS_TEST_TMPDIR/d.prom"
    grep -q '^bulkvpn_drift{node="b"} 1$' "$BATS_TEST_TMPDIR/d.prom"
    grep -q '^bulkvpn_drift_files{node="b"} 1$' "$BATS_TEST_TMPDIR/d.prom"
    grep -q '^bulkvpn_drift_reachable{node="ghost"} 0$' "$BATS_TEST_TMPDIR/d.prom"
    run ls "$BATS_TEST_TMPDIR"/d.prom.*.tmp
    [ "$status" -ne 0 ]
}

@test "no arguments: usage, exit 2" {
    run "$REPO/drift-check.sh"
    [ "$status" -eq 2 ]
}
