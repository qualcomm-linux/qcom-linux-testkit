#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_optee.sh"
TESTNAME="TEE_Shm_Alloc_Reclaim_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEE_DEVICE=""
ROUNDS="20"
PAGES="1 16 256"
CHURN="2000"
TIMEOUT="300"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate repeated TEE driver shared-memory allocation (TEE_IOC_SHM_ALLOC), mapping and release.
  --device <value>  TEE device to test, otherwise every public /dev/teeN
  --rounds <value>  Allocation rounds per buffer size, at least 2
  --pages <value>   Unique positive decimal buffer sizes in pages
  --churn <value>   Extra one-page allocate and release cycles, 0 disables them
  --timeout <value> Maximum client runtime per device in seconds
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --device)
                TEE_DEVICE="$2"
                ;;
            --rounds)
                ROUNDS="$2"
                ;;
            --pages)
                PAGES="$2"
                ;;
            --churn)
                CHURN="$2"
                ;;
            --timeout)
                TIMEOUT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

for value in "$ROUNDS" "$TIMEOUT"; do
    if ! printf '%s\n' "$value" | grep -Eq '^[1-9][0-9]*$' ||
       ! awk -v value="$value" 'BEGIN {exit !(value <= 2147483647)}'; then
        test_result_finish FAIL "Rounds and timeout must be positive decimal integers within the client integer interface"
    fi
done
if [ "$ROUNDS" -lt 2 ]; then
    test_result_finish FAIL "At least two rounds are required to validate reallocation after release"
fi
if [ "${#TIMEOUT}" -gt 9 ]; then
    test_result_finish FAIL "--timeout must contain at most nine digits for the shared timeout helper"
fi
if ! printf '%s\n' "$CHURN" | grep -Eq '^(0|[1-9][0-9]*)$' ||
   ! awk -v value="$CHURN" 'BEGIN {exit !(value <= 2147483647)}'; then
    test_result_finish FAIL "--churn must be a nonnegative decimal integer within the client interface"
fi
if ! printf '%s\n' "$PAGES" | awk '
    {
        for (i=1; i<=NF; i++) {
            if ($i !~ /^[1-9][0-9]*$/ || $i+0 > 2147483647 || seen[$i]++) exit 1
            count++
        }
    }
    END {if (!count) exit 1}
'; then
    test_result_finish FAIL "--pages must contain unique positive decimal page counts within the client interface"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed python3; then
    test_result_finish SKIP "Required tools are missing from the image, install awk, grep, sed and python3"
fi
CLIENT="$TOOLS/tee_shm_client.py"
if [ ! -r "$CLIENT" ]; then
    test_result_finish FAIL "The bundled TEE client $CLIENT is missing from this testkit copy"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

# The client times with a monotonic clock. Seed the wall clock only so the
# log and evidence timestamps are usable.
# shellcheck disable=SC2034 # Read by ensure_reasonable_clock.
CLOCK_DIAG_FILE="$OUT_DIR/clock-diag.log"
ensure_reasonable_clock || log_warn "System clock is still unreasonable, durations stay monotonic"
wait_for_time_sync 20 || log_info "Clock is not NTP synchronized, durations stay monotonic"

optee_capture_device_inventory "$OUT_DIR/tee-devices.tsv" ||
    test_result_finish FAIL "Cannot write the TEE device inventory under $OUT_DIR"
optee_log_device_inventory "$OUT_DIR/tee-devices.tsv" || true
if [ "${OPTEE_PUBLIC_DEVICE_COUNT:-0}" -eq 0 ]; then
    # qcom_scm registers the qcomtee platform device only when QTEE answers
    # its smcinvoke probe, OP-TEE needs a firmware/optee DT node.
    qtee_dev=absent
    [ -e /sys/bus/platform/devices/qcomtee ] && qtee_dev=present
    optee_node=absent
    [ -d /proc/device-tree/firmware/optee ] && optee_node=present
    qcomtee_cfg=$(kernel_config_state CONFIG_QCOMTEE 2>/dev/null) || qcomtee_cfg=unknown
    optee_cfg=$(kernel_config_state CONFIG_OPTEE 2>/dev/null) || optee_cfg=unknown
    test_result_finish SKIP "No public TEE character device (/dev/teeN): qcomtee platform device=$qtee_dev CONFIG_QCOMTEE=$qcomtee_cfg, DT firmware/optee=$optee_node CONFIG_OPTEE=$optee_cfg, no TEE is exposed to Linux on this board"
fi

devices=""
while IFS="$(printf '\t')" read -r class kind impl _ devnode type _; do
    [ "$class" = class ] && continue
    if [ "$kind" != public ] || [ "$type" != character ]; then
        continue
    fi
    if [ -n "$TEE_DEVICE" ] && [ "$devnode" != "$TEE_DEVICE" ]; then
        continue
    fi
    devices="$devices $devnode"
    log_info "Selected $devnode implementation_id=$impl"
done <"$OUT_DIR/tee-devices.tsv"
if [ -z "$devices" ]; then
    test_result_finish FAIL "Selected --device=$TEE_DEVICE is not a public TEE character device, see $OUT_DIR/tee-devices.tsv"
fi

# qcom_tzmem logs "SHM Bridge not supported" at probe when TZ has no bridge,
# then the QTEE pool allocates without secure-world registration.
bridge=not-logged
if dmesg 2>/dev/null | grep -q 'SHM Bridge not supported'; then
    bridge=not-supported
fi
log_info "QTEE SHM bridge state from the boot log: $bridge"

tee_error_pattern='SHM Bridge failed|qcom_tzmem.*(fail|error)|qcomtee.*(fail|error)|unregister shm .*failed|mem_reclaim:'
tee_fault_modules='optee|qcomtee|qcom_tzmem|qcom_scm|tee_shm|tee_core|arm_ffa|ffa_'
log_mark=$(kernel_log_mark) ||
    test_result_finish SKIP "Allocation release validation needs readable kernel logs, grant dmesg access before execution"
system_resource_snapshot >"$OUT_DIR/resources-before.log" 2>/dev/null || true
printf 'client=%s devices=%s rounds=%s pages=%s churn=%s timeout=%s bridge=%s\n' \
    "$CLIENT" "${devices# }" "$ROUNDS" "$PAGES" "$CHURN" "$TIMEOUT" "$bridge" >"$OUT_DIR/invocation.log"
log_file_with_label TEE-invocation "$OUT_DIR/invocation.log"

# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "TEE shared-memory allocation validation interrupted"' HUP INT TERM
for device in $devices; do
    name=${device##*/}
    if [ ! -r "$device" ] || [ ! -w "$device" ]; then
        test_result_record SKIP "$device is a public TEE device but this user cannot open it read/write, run as root"
        continue
    fi
    set -- python3 "$CLIENT" alloc "$device" "$ROUNDS" "$CHURN"
    for pages in $PAGES; do
        set -- "$@" "$pages"
    done
    log_info "Running: $*"
    run_with_bounded_timeout "$TIMEOUT" "$@" >"$OUT_DIR/client-$name.log" 2>&1
    client_status=$?
    log_file_with_label "TEE-client-$name" "$OUT_DIR/client-$name.log"
    if [ "$client_status" -ne 0 ]; then
        log_info "MemFree/MemAvailable: $(grep -E '^Mem(Free|Available):' /proc/meminfo 2>/dev/null | tr -s ' \n' ' ')"
        log_info "buddyinfo: $(tr -s ' \n' ' ' </proc/buddyinfo 2>/dev/null)"
        test_result_record FAIL "$device: allocation client exited status=$client_status, last line: $(tail -n 1 "$OUT_DIR/client-$name.log" | cut -c1-200)"
        continue
    fi
    if ! result_problem=$(awk -v pages="$PAGES" -v churn="$CHURN" '
        BEGIN {
            expected["tee-shm-alloc-open"]=1
            if (churn > 0) expected["tee-shm-alloc-churn"]=1
            count=split(pages, sizes, /[[:space:]]+/)
            for (i=1; i<=count; i++) if (sizes[i] != "") expected["tee-shm-alloc-" sizes[i] "p"]=1
        }
        /^tee-shm-alloc-/ {
            if (NF != 2 || !($1 in expected) || $2 != "pass" || seen[$1]++) {
                if (problem == "") problem = "line \"" $0 "\""
            }
        }
        END {
            for (name in expected) if (seen[name] != 1 && problem == "") problem = "no result for " name
            if (problem != "") { print problem; exit 1 }
        }
    ' "$OUT_DIR/client-$name.log"); then
        test_result_record FAIL "$device: client results are failed, missing, duplicated or unexpected: ${result_problem:-unparsed client log}"
        continue
    fi
    test_result_record PASS "$device: sizes ($PAGES pages) allocated, mapped, zero-checked, pattern-checked and released $ROUNDS times each, closed-while-mapped buffer kept alive, churn=$CHURN"
done

system_resource_snapshot >"$OUT_DIR/resources-after.log" 2>/dev/null || true
log_info "Resources before: $(cat "$OUT_DIR/resources-before.log" 2>/dev/null)"
log_info "Resources after: $(cat "$OUT_DIR/resources-after.log" 2>/dev/null)"
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_finish FAIL "Kernel log became unavailable after the allocations, the release path is unverified"
fi
kernel_log_window_scan TEE-KERNEL "$OUT_DIR/kernel-window.log" "$tee_error_pattern" "$tee_fault_modules"
case $? in
    0)
        test_result_record FAIL "TEE shared-memory allocation or release logged $KERNEL_LOG_WINDOW_COUNT kernel error line(s) (window $KERNEL_LOG_SINCE_STATUS), first: $KERNEL_LOG_WINDOW_FIRST"
        ;;
    1)
        log_info "Kernel log window ($KERNEL_LOG_SINCE_STATUS) has no qcom_tzmem, SHM bridge, qcomtee or TEE fault lines"
        ;;
    *)
        test_result_record FAIL "Kernel log window $OUT_DIR/kernel-window.log could not be scanned, the release path is unverified"
        ;;
esac

test_result_finish
