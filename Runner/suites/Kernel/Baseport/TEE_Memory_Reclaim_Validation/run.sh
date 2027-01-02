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
TESTNAME="TEE_Memory_Reclaim_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BINARY=""
BINARY_DIR=""
TEE_DEVICE=""
ROUNDS="20"
PAGES="1 64 1024"
MIN_RANGES="300"
TRANSPORT="any"
TIMEOUT="120"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate repeated TEE user-memory registration, release and re-registration.
  --binary <value>  External tee-shm-reclaim executable (uses /dev/tee0), otherwise
                    PATH discovery, then --binary-dir, then the bundled tee_shm_client.py
  --binary-dir <value>  Directory holding a staged tee-shm-reclaim, used when none is installed
  --device <value>  TEE device to test with the bundled client, otherwise the
                    first public /dev/teeN advertising TEE_GEN_CAP_REG_MEM
  --rounds <value>  Registration rounds per buffer, at least 2
  --pages <value>  Unique positive decimal buffer sizes in pages
  --min-ranges <value>  Minimum physical ranges for the final size, 0 disables (default 300:
                    a fragmented FF-A descriptor)
  --transport <value>  any, ffa or optee-smc, verified against the tested TEE device
  --timeout <value>  Maximum helper runtime in seconds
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
            --binary)
                BINARY="$2"
                ;;
            --binary-dir)
                BINARY_DIR="$2"
                ;;
            --device)
                TEE_DEVICE="$2"
                ;;
            --rounds)
                ROUNDS="$2"
                ;;
            --pages)
                PAGES="$2"
                ;;
            --min-ranges)
                MIN_RANGES="$2"
                ;;
            --transport)
                TRANSPORT="$2"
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed readlink; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed and readlink"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
# The helper times with a monotonic clock. Seed the wall clock only so the
# log and evidence timestamps are usable.
# shellcheck disable=SC2034 # Read by ensure_reasonable_clock.
CLOCK_DIAG_FILE="$OUT_DIR/clock-diag.log"
ensure_reasonable_clock || log_warn "System clock is still unreasonable, durations stay monotonic"
wait_for_time_sync 20 || log_info "Clock is not NTP synchronized, durations stay monotonic"

for value in "$ROUNDS" "$TIMEOUT"; do
    if ! printf '%s\n' "$value" | grep -Eq '^[1-9][0-9]*$' ||
       ! awk -v value="$value" 'BEGIN {exit !(value <= 2147483647)}'; then
        test_result_finish FAIL "Rounds and timeout must be positive decimal integers within the client integer interface"
    fi
done
if [ "$ROUNDS" -lt 2 ]; then
    test_result_finish FAIL "At least two rounds are required to validate re-registration"
fi
if [ "${#TIMEOUT}" -gt 9 ]; then
    test_result_finish FAIL "--timeout must contain at most nine digits for the shared timeout helper"
fi
if ! printf '%s\n' "$MIN_RANGES" | grep -Eq '^(0|[1-9][0-9]*)$' ||
   ! awk -v value="$MIN_RANGES" 'BEGIN {exit !(value <= 2147483647)}'; then
    test_result_finish FAIL "--min-ranges must be a nonnegative decimal integer within the client interface"
fi
case "$TRANSPORT" in
    any|ffa|optee-smc)
        ;;
    *)
        test_result_finish FAIL "--transport must be any, ffa or optee-smc"
        ;;
esac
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
# Engine: an external tee-shm-reclaim (fixed /dev/tee0 ABI) when supplied or
# installed, otherwise the bundled TEE uAPI client on the selected device.
engine=""
binary_status=0
BINARY=$(test_resolve_executable tee-shm-reclaim "$BINARY") || binary_status=$?
# A copy the CI controller staged (APP_FALLBACK_DIR) comes after an installed
# one. Its file overlay has no execute bit, which the explicit-file path adds.
if [ "$binary_status" -eq 1 ] && [ -n "$BINARY_DIR" ]; then
    if [ -e "$BINARY_DIR/tee-shm-reclaim" ]; then
        binary_status=0
        BINARY=$(test_resolve_executable tee-shm-reclaim "$BINARY_DIR/tee-shm-reclaim") || binary_status=$?
    else
        log_info "No staged tee-shm-reclaim in $BINARY_DIR, using the bundled client"
    fi
fi
case "$binary_status" in
    0)
        engine=external
        if [ -n "$TEE_DEVICE" ] && [ "$TEE_DEVICE" != /dev/tee0 ]; then
            test_result_finish FAIL "The external tee-shm-reclaim helper only tests /dev/tee0, drop --binary to test --device=$TEE_DEVICE with the bundled client"
        fi
        TEE_DEVICE=/dev/tee0
        if [ ! -c "$TEE_DEVICE" ]; then
            test_result_finish SKIP "The external tee-shm-reclaim helper needs /dev/tee0, which this image does not expose"
        fi
        ;;
    2)
        test_result_finish FAIL "The explicit --binary override is invalid or cannot be made executable"
        ;;
    *)
        if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$TOOLS/tee_shm_client.py" ]; then
            test_result_finish SKIP "Neither tee-shm-reclaim nor python3 with $TOOLS/tee_shm_client.py is available, provision one of them in the image"
        fi
        engine=bundled
        BINARY="$TOOLS/tee_shm_client.py"
        ;;
esac
log_info "Registration engine=$engine binary=$BINARY"

optee_capture_device_inventory "$OUT_DIR/tee-devices.tsv" ||
    test_result_finish FAIL "Cannot write the TEE device inventory under $OUT_DIR"
optee_log_device_inventory "$OUT_DIR/tee-devices.tsv" || true
if [ "${OPTEE_PUBLIC_DEVICE_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "No public TEE character device (/dev/teeN) is exposed, enable a TEE driver such as OP-TEE in the kernel and DT"
fi

if [ "$engine" = bundled ]; then
    : >"$OUT_DIR/tee-caps.log"
    selected=""
    qtee_seen=0
    while IFS="$(printf '\t')" read -r class kind impl _ devnode type _; do
        [ "$class" = class ] && continue
        if [ "$kind" != public ] || [ "$type" != character ]; then
            continue
        fi
        if [ -n "$TEE_DEVICE" ] && [ "$devnode" != "$TEE_DEVICE" ]; then
            continue
        fi
        caps=$(python3 "$TOOLS/tee_shm_client.py" caps "$devnode" 2>&1) || caps="query failed: $caps"
        printf '%s %s\n' "$devnode" "$caps" >>"$OUT_DIR/tee-caps.log"
        [ "$impl" = 4 ] && qtee_seen=1
        case "$caps" in
            *"reg_mem=yes"*)
                [ -n "$selected" ] || selected=$devnode
                ;;
        esac
    done <"$OUT_DIR/tee-devices.tsv"
    log_file_with_label TEE-caps "$OUT_DIR/tee-caps.log"
    if [ -n "$TEE_DEVICE" ] && [ ! -s "$OUT_DIR/tee-caps.log" ]; then
        test_result_finish FAIL "Selected --device=$TEE_DEVICE is not a public TEE character device, see $OUT_DIR/tee-devices.tsv"
    fi
    if [ -z "$selected" ]; then
        if [ -n "$TEE_DEVICE" ]; then
            test_result_finish FAIL "Selected --device=$TEE_DEVICE does not advertise TEE_GEN_CAP_REG_MEM ($(head -n 1 "$OUT_DIR/tee-caps.log"))"
        fi
        hint=""
        if [ "$qtee_seen" -eq 1 ]; then
            hint=", QTEE (qcomtee) advertises TEE_GEN_CAP_OBJREF only and shares driver-allocated memory instead, validated by TEE_Shm_Alloc_Reclaim_Validation"
        fi
        test_result_finish SKIP "No TEE device advertises TEE_GEN_CAP_REG_MEM for user-memory registration ($(tr '\n' ';' <"$OUT_DIR/tee-caps.log"))$hint"
    fi
    TEE_DEVICE=$selected
fi
if [ ! -r "$TEE_DEVICE" ] || [ ! -w "$TEE_DEVICE" ]; then
    test_result_finish SKIP "TEE memory registration requires read/write access to $TEE_DEVICE"
fi
tee_class=${TEE_DEVICE##*/}
if [ "$TRANSPORT" != any ]; then
    # OP-TEE registers its TEE class devices without a parent, so the class
    # device has no device link. Require it to report OP-TEE
    # (TEE_IMPL_ID_OPTEE=1), then find which OP-TEE driver is bound: the FF-A
    # one on the arm_ffa bus (optee_ffa_abi.c) or the SMC one on the platform
    # bus (optee_smc_abi.c, compatible linaro,optee-tz). Both are named optee.
    impl=$(cat "/sys/class/tee/$tee_class/implementation_id" 2>/dev/null)
    if [ "$impl" != 1 ]; then
        test_result_finish SKIP "The tested $TEE_DEVICE is not OP-TEE (implementation_id=${impl:-unreadable}), --transport $TRANSPORT applies to OP-TEE images only"
    fi
    bound=""
    : >"$OUT_DIR/transport.log"
    for pair in arm_ffa:ffa platform:optee-smc; do
        bus=${pair%%:*}
        for device in /sys/bus/"$bus"/drivers/optee/*; do
            if [ ! -L "$device" ] || [ ! -e "$device/driver" ]; then
                continue
            fi
            subsystem=$(readlink -f "$device/subsystem" 2>/dev/null)
            [ "${subsystem##*/}" = "$bus" ] || continue
            bound="$bound ${pair#*:}"
            printf 'tee=%s implementation=optee bus=%s device=%s driver=%s\n' "$TEE_DEVICE" "$bus" \
                "$(readlink -f "$device")" "$(readlink -f "$device/driver")" >>"$OUT_DIR/transport.log"
        done
    done
    log_file_with_label TEE-transport "$OUT_DIR/transport.log"
    case " $bound " in
        *" $TRANSPORT "*)
            test_result_record PASS "OP-TEE on $TEE_DEVICE is bound over $TRANSPORT"
            ;;
        *)
            test_result_finish FAIL "--transport $TRANSPORT was requested but OP-TEE on $TEE_DEVICE is bound over:${bound:- no optee driver on arm_ffa or platform}, see $OUT_DIR/transport.log"
            ;;
    esac
fi
if [ "$MIN_RANGES" -gt 0 ] && [ ! -r /proc/self/pagemap ]; then
    test_result_finish SKIP "Physical-range verification needs /proc/self/pagemap access and CAP_SYS_ADMIN"
fi
# FF-A logs unregister errors before reclaiming, successful reclaim can hide
# the earlier error from the return code. Scan only the window of this run.
tee_error_pattern='mem_reclaim:|unregister[_ ]shm|shm_unregister.*(fail|error)'
tee_fault_modules='optee|qcomtee|tee_shm|tee_core|arm_ffa|ffa_'
log_mark=$(kernel_log_mark) ||
    test_result_finish SKIP "Reclaim validation needs readable kernel logs, grant dmesg access before execution"
system_resource_snapshot >"$OUT_DIR/resources-before.log" 2>/dev/null || true
printf 'engine=%s binary=%s device=%s rounds=%s pages=%s min_ranges=%s transport=%s\n' \
    "$engine" "$BINARY" "$TEE_DEVICE" "$ROUNDS" "$PAGES" "$MIN_RANGES" "$TRANSPORT" >"$OUT_DIR/invocation.log"
log_file_with_label TEE-invocation "$OUT_DIR/invocation.log"
if [ "$engine" = bundled ]; then
    set -- python3 "$BINARY" reclaim "$TEE_DEVICE" "$ROUNDS" "$MIN_RANGES"
else
    set -- "$BINARY" "$ROUNDS" "$MIN_RANGES"
fi
for pages in $PAGES; do
    set -- "$@" "$pages"
done
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "TEE memory reclaim validation interrupted"' HUP INT TERM
log_info "Running: $* (timeout ${TIMEOUT}s)"
run_with_bounded_timeout "$TIMEOUT" "$@" >"$OUT_DIR/helper.log" 2>&1
helper_status=$?
log_file_with_label TEE-helper "$OUT_DIR/helper.log"
log_info "Helper exit status=$helper_status"
system_resource_snapshot >"$OUT_DIR/resources-after.log" 2>/dev/null || true
log_info "Resources before: $(cat "$OUT_DIR/resources-before.log" 2>/dev/null)"
log_info "Resources after: $(cat "$OUT_DIR/resources-after.log" 2>/dev/null)"
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_finish FAIL "Kernel log became unavailable after memory registration, the release path is unverified"
fi
kernel_log_window_scan TEE-KERNEL "$OUT_DIR/kernel-window.log" "$tee_error_pattern" "$tee_fault_modules"
case $? in
    0)
        test_result_finish FAIL "TEE memory registration or release logged $KERNEL_LOG_WINDOW_COUNT kernel error line(s), first: $KERNEL_LOG_WINDOW_FIRST"
        ;;
    2)
        test_result_finish FAIL "Kernel log window $OUT_DIR/kernel-window.log could not be scanned, the release path is unverified"
        ;;
esac
if [ "$helper_status" -eq 77 ]; then
    if grep -q '^tee-shm-reclaim-.* ' "$OUT_DIR/helper.log" ||
       ! grep -Fq 'no TEE_GEN_CAP_REG_MEM' "$OUT_DIR/helper.log"; then
        test_result_finish FAIL "Helper returned SKIP (status 77) after partial execution or without a dynamic-memory capability reason, last line: $(tail -n 1 "$OUT_DIR/helper.log" | cut -c1-200)"
    fi
    test_result_finish SKIP "The tested $TEE_DEVICE lacks TEE_GEN_CAP_REG_MEM, use a dynamic-shared-memory-enabled image"
fi
if [ "$helper_status" -ne 0 ]; then
    test_result_finish FAIL "Memory registration helper exited status=$helper_status, last line: $(tail -n 1 "$OUT_DIR/helper.log" | cut -c1-200)"
fi
if ! result_problem=$(awk -v pages="$PAGES" '
    BEGIN {
        expected["tee-shm-reclaim-open"]=1
        count=split(pages, sizes, /[[:space:]]+/)
        for (i=1; i<=count; i++) if (sizes[i] != "") expected["tee-shm-reclaim-" sizes[i] "p"]=1
    }
    /^tee-shm-reclaim-/ {
        if (NF != 2 || !($1 in expected) || $2 != "pass" || seen[$1]++) {
            if (problem == "") problem = "line \"" $0 "\""
        }
    }
    END {
        for (name in expected) if (seen[name] != 1 && problem == "") problem = "no result for " name
        if (problem != "") { print problem; exit 1 }
    }
' "$OUT_DIR/helper.log"); then
    test_result_finish FAIL "Helper results are failed, missing, duplicated or unexpected: ${result_problem:-unparsed helper log}"
fi
test_result_record PASS "Every buffer size ($PAGES pages) was registered and released $ROUNDS times on $TEE_DEVICE with engine=$engine and no TEE kernel errors"

test_result_finish
