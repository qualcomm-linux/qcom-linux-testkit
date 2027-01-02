#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_llcc.sh"

TESTNAME="LLCC_SCID_Consumer_Probe_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'debugfs_release_owned_mount; test_result_finish "FAIL" "$TESTNAME interrupted by a signal"' HUP INT TERM

usage() {
    cat <<USAGE
Usage: $0 [--help]

Checks that no driver is stuck in deferred probe behind the LLCC driver and
that the kernel log has no failed slice request from a client.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            test_result_finish "SKIP" "$TESTNAME: usage printed"
            ;;
        *)
            usage
            test_result_finish "FAIL" "$TESTNAME: unknown option: $1"
            ;;
    esac
done

log_info "Starting $TESTNAME (Yocto base and overlay)"
nodes_file="$SCRIPT_DIR/llcc_nodes.log"
if ! llcc_discover_nodes "$nodes_file"; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no enabled qcom,*-llcc node in the runtime device tree"
fi

bound=0
while IFS= read -r node; do
    [ -n "$node" ] || continue
    if drv=$(llcc_bound_driver "$node") && [ "$drv" = "qcom-llcc" ]; then
        bound=$((bound + 1))
    else
        test_result_record "FAIL" "LLCC node $node is not bound to qcom-llcc: clients of llcc_slice_getd() get -EPROBE_DEFER"
    fi
done <"$nodes_file"
log_info "[LLCC-PROVIDER] bound providers: $bound"

debugfs_root_mount_owned || true
deferred="${DEBUGFS_ROOT:-/sys/kernel/debug}/devices_deferred"
if [ -r "$deferred" ]; then
    cp "$deferred" "$SCRIPT_DIR/devices_deferred.log" 2>/dev/null || true
    total=$(wc -l <"$SCRIPT_DIR/devices_deferred.log" | tr -d ' ')
    log_info "[LLCC-DEFERRED] devices_deferred lines: $total"
    head -n 20 "$SCRIPT_DIR/devices_deferred.log" | while IFS= read -r line; do
        log_info "[LLCC-DEFERRED] $line"
    done
    hit=$(grep -i -E 'llcc|system-cache|qcom_llcc_edac' "$SCRIPT_DIR/devices_deferred.log" | head -n 3 | tr '\n' '|')
    if [ -n "$hit" ]; then
        test_result_record "FAIL" "device(s) deferred on the LLCC provider: $hit"
    else
        test_result_record "PASS" "no device in devices_deferred is waiting on LLCC ($total deferred in total)"
    fi
else
    test_result_record "SKIP" "devices_deferred not readable at $deferred (debugfs unavailable)"
fi
debugfs_release_owned_mount || log_warn "could not unmount the debugfs mount this test made"

scan_dmesg_errors "$SCRIPT_DIR" "llcc|system.cache" "EDAC device registered|polling mode|-517|EPROBE_DEFER|deferred probe" || true
if [ ! -s "$SCRIPT_DIR/dmesg_snapshot.log" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: kernel log snapshot empty or unreadable (DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unset})"
fi
collected=$(wc -l <"$SCRIPT_DIR/dmesg_snapshot.log" | tr -d ' ')
: >"$SCRIPT_DIR/llcc_client_errors.log"
grep -i -E 'llcc|system.?cache' "$SCRIPT_DIR/dmesg_snapshot.log" |
    grep -i -E 'fail|error|invalid|cannot|unable' |
    grep -v -i -E -- '-517|EPROBE_DEFER|deferred probe' >"$SCRIPT_DIR/llcc_client_errors.log" || true
log_info "[LLCC-CLIENT] snapshot lines collected: $collected, client error lines counted: $(wc -l <"$SCRIPT_DIR/llcc_client_errors.log" | tr -d ' ')"
if [ -s "$SCRIPT_DIR/llcc_client_errors.log" ] || [ -s "$SCRIPT_DIR/dmesg_errors.log" ]; then
    test_result_record "FAIL" "LLCC slice errors in the kernel log: $(head -n 1 "$SCRIPT_DIR/llcc_client_errors.log" "$SCRIPT_DIR/dmesg_errors.log" 2>/dev/null | grep -v '^==>' | head -n 1)"
else
    test_result_record "PASS" "no failed LLCC slice request in the kernel log"
fi

test_result_finish
