#!/usr/bin/env bats
# A failing `pvesh get` while listing guests must stop the run (pre-scan) or
# count as FAILED (deploy loops); it must never look like "zero guests".

load helpers

bats_require_minimum_version 1.5.0

# flaky_pvesh N: the Nth pvesh call prints
# "pvesh: connection refused" and exits 2; every other call works. Call order of a dry run without
# SELECT_GUESTS: 1-2 select_guests (lxc, qemu), 3-4 pre-scan, 5 LXC loop, 6 VM loop.
flaky_pvesh() {
    printf '%s' 0 > "$STUB_DIR/pvesh.count"
    cat > "$STUB_BIN/pvesh" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$STUB_DIR/pvesh.count") + 1 )); printf '%s' "\$n" > "$STUB_DIR/pvesh.count"
if (( n == $1 )); then echo "pvesh: connection refused" >&2; exit 2; fi
exec bash "$BATS_TEST_DIRNAME/stubs/pve-stub.sh" "\$@"
EOF
    # the stub derives its role from its own name
    mkdir -p "$STUB_BIN/real"; cp "$BATS_TEST_DIRNAME/stubs/pve-stub.sh" "$STUB_BIN/real/pvesh"
    sed -i "s#exec bash .*#exec \"$STUB_BIN/real/pvesh\" \"\$@\"#" "$STUB_BIN/pvesh"
    chmod +x "$STUB_BIN/pvesh"
}

setup() {
    stub_setup
    export DRY_RUN=1 MULLVAD_LAN_INCLUDE_GUESTS=1
    fixture_lxc '[{"vmid":101,"status":"running","name":"ct101"}]'
    fixture_qemu '[{"vmid":301,"status":"running","name":"vm301"}]'
    printf 'net0: name=eth0,bridge=vmbr0,ip=192.168.10.57/24\n' > "$STUB_DIR/ct101.config"
    fixture_flag vm301.agent
    fixture_probe ct101 'bin=1 state=1 profile=1 svc=active backend=Running'
    fixture_probe vm301 'bin=1 state=1 profile=1 svc=active backend=Running'
    export VM_AGENT_TIMEOUT=1
}

@test "pvesh works: dry run exits 0 (control)" {
    flaky_pvesh 99
    run_main
    [ "$status" -eq 0 ]
}

@test "pvesh fails at the guest selection call: FATAL, non-zero" {
    flaky_pvesh 1
    run_main
    [ "$status" -ne 0 ]
    [[ "$output" == *"FATAL"*"pvesh"* ]]
}

@test "pvesh fails at the pre-scan call: FATAL naming pvesh and the node, non-zero" {
    flaky_pvesh 3
    run_main
    [ "$status" -ne 0 ]
    [[ "$output" == *"FATAL"*"pvesh"*"testnode"* ]]
    [[ "$output" == *"connection refused"* ]]
}

@test "pvesh fails at the pre-scan call: no guest is deployed or given the fallback LAN set" {
    flaky_pvesh 3
    run_main
    [ "$status" -ne 0 ]
    [[ "$output" != *"Scanning LXC"* ]]
    [[ "$output" != *"no guest LAN subnets detected"* ]]
    [[ "$output" != *"10.0.0.0/8"* ]]
    run -1 grep -q '^pct exec\|^pct push\|^qm guest' "$STUB_LOG"
}

@test "pvesh fails at the LXC loop call: FAILED, non-zero" {
    flaky_pvesh 5
    run_main
    [ "$status" -ne 0 ]
    [[ "$output" == *"FAILED"*"pvesh"*"LXC"* ]]
    [[ "$output" == *"FAILED=1"* ]]
}

@test "pvesh fails at the VM loop call: FAILED, non-zero" {
    flaky_pvesh 6
    run_main
    [ "$status" -ne 0 ]
    [[ "$output" == *"FAILED"*"pvesh"*"VMs"* ]]
    [[ "$output" == *"FAILED=1"* ]]
}

@test "pvesh succeeds but warns on stderr: no bogus guest rows, same counts as a clean run" {
    flaky_pvesh 99
    run_main
    [ "$status" -eq 0 ]
    clean_counts="$(grep -o 'SUCCESS=.*' <<<"$output" | tail -1)"
    sed -i '1a echo "perl: warning: Setting locale failed." >&2' "$STUB_BIN/pvesh"
    run_main
    [ "$status" -eq 0 ]
    [[ "$output" != *"SKIP"*"perl"* && "$output" != *"perl: warning"*"SKIP"* ]]
    [[ "$output" != *"ct/perl"* && "$output" != *"vm/perl"* ]]
    [ "$(grep -o 'SUCCESS=.*' <<<"$output" | tail -1)" = "$clean_counts" ]
}
