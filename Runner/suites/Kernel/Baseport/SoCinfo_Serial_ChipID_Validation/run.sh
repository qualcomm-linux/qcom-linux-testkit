#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate reading the SoC serial number and chip id through Linux: the socinfo
# serial_number sysfs attribute and the chip_id debugfs entry are present for
# the reported socinfo format, well-formed, and return the same values on
# repeated, concurrent and (optionally) post-rebind reads.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="SoCinfo_Serial_ChipID_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

READS=20
READERS=4
EXERCISE=0
ALLOW_ZERO_SERIAL=0
EXPECT_SERIAL=""
EXPECT_CHIP_ID=""

usage() {
    cat <<EOF
Usage: $0 [--reads N] [--readers N] [--exercise 0|1] [--allow-zero-serial 0|1]
          [--expect-serial N] [--expect-chip-id NAME] [--help]

  --reads              Sequential and per-reader read count, 1 to 1000 (default $READS).
  --readers            Concurrent reader processes, 1 to 32 (default $READERS).
  --exercise           1 also unbinds and rebinds the socinfo driver and requires
                       identical values afterwards (default $EXERCISE).
  --allow-zero-serial  1 accepts serial_number 0 (unfused parts) (default $ALLOW_ZERO_SERIAL).
  --expect-serial      Require this decimal serial number.
  --expect-chip-id     Require this chip id string.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --reads|--readers|--exercise|--allow-zero-serial|--expect-serial|--expect-chip-id)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --reads) READS=$2 ;;
                --readers) READERS=$2 ;;
                --exercise) EXERCISE=$2 ;;
                --allow-zero-serial) ALLOW_ZERO_SERIAL=$2 ;;
                --expect-serial) EXPECT_SERIAL=$2 ;;
                --expect-chip-id) EXPECT_CHIP_ID=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
if ! is_unsigned_number "$READS" || [ "$READS" -lt 1 ] || [ "$READS" -gt 1000 ]; then
    test_result_finish FAIL "--reads must be an integer from 1 to 1000, got '$READS'"
fi
if ! is_unsigned_number "$READERS" || [ "$READERS" -lt 1 ] || [ "$READERS" -gt 32 ]; then
    test_result_finish FAIL "--readers must be an integer from 1 to 32, got '$READERS'"
fi
case "$EXERCISE" in 0|1) ;; *) test_result_finish FAIL "--exercise must be 0 or 1, got '$EXERCISE'" ;; esac
case "$ALLOW_ZERO_SERIAL" in 0|1) ;; *) test_result_finish FAIL "--allow-zero-serial must be 0 or 1, got '$ALLOW_ZERO_SERIAL'" ;; esac
if [ -n "$EXPECT_SERIAL" ] && ! socinfo_value_well_formed u32 "$EXPECT_SERIAL"; then
    test_result_finish FAIL "--expect-serial must be a 32-bit decimal value, got '$EXPECT_SERIAL'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut head readlink basename sort wc; then
    test_result_finish SKIP "Image-provided utilities for socinfo identity validation are unavailable (awk grep sed tr cat cut head readlink basename sort wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

SOCINFO_DRIVER_DIR="/sys/bus/platform/drivers/qcom-socinfo"
REBIND_PENDING=0
READER_PIDS=""

# cleanup
# Stop concurrent readers, rebind socinfo if this test left it unbound, and
# unload the module only when this test loaded it.
cleanup() {
    cleanup_failed=0
    for pid in $READER_PIDS; do
        kill "$pid" 2>/dev/null || true
    done
    READER_PIDS=""
    if [ "$REBIND_PENDING" -eq 1 ]; then
        if printf 'qcom-socinfo\n' >"$SOCINFO_DRIVER_DIR/bind" 2>/dev/null ||
           [ -L "$SOCINFO_PLATFORM_DEVICE/driver" ]; then
            REBIND_PENDING=0
        else
            log_fail "Could not rebind qcom-socinfo to its driver"
            cleanup_failed=1
        fi
    fi
    if [ "$cleanup_failed" -eq 0 ] && [ "${SOCINFO_MODULE_LOADED:-0}" -eq 1 ]; then
        SOCINFO_MODULE_LOADED=0
        modprobe -r socinfo >/dev/null 2>&1 || log_warn "The socinfo module loaded by this test could not be unloaded"
    fi
    if [ "$cleanup_failed" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "socinfo identity validation interrupted"' HUP INT TERM

socinfo_require_driver
case $? in
    0) ;;
    2) test_result_finish SKIP "$SOCINFO_REASON" ;;
    *) test_result_finish FAIL "$SOCINFO_REASON" ;;
esac
SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices) ||
    test_result_finish FAIL "socinfo is bound but no soc device reports family Snapdragon under /sys/bus/soc/devices"
log_info "socinfo soc device: $SOC_DIR"

# The socinfo format decides which identity fields exist: serial_num since
# format 0.10 and chip_id since 0.13 (struct socinfo, socinfo_debugfs_init()).
FMT_MINOR=""
SOCDBG=""
dbg_root=$(socinfra_debugfs_root 2>/dev/null || true)
if [ -n "$dbg_root" ] && [ -d "$dbg_root/qcom_socinfo" ]; then
    SOCDBG="$dbg_root/qcom_socinfo"
    if fmt=$(socinfo_format_version "$SOCDBG") && [ "${fmt% *}" -eq 0 ]; then
        FMT_MINOR=${fmt#* }
        log_info "socinfo format 0.$FMT_MINOR"
    else
        log_warn "qcom_socinfo/info_fmt is unreadable or uses an unhandled major version"
    fi
else
    log_info "debugfs qcom_socinfo is unavailable, chip_id and the socinfo format cannot be read"
fi

# Sequence of identity reads. Prints "soc_id|serial|chip_id" for one sample.
# A missing or malformed value is "-". The driver prints chip_id with "%s\n"
# unconditionally, so a readable but empty chip_id is "<empty>".
identity_sample() {
    is_soc=$(socinfo_read_value "$1/soc_id" 2>/dev/null || printf '%s' '-')
    is_ser=$(socinfo_read_value "$1/serial_number" 2>/dev/null || printf '%s' '-')
    is_chip='-'
    if [ -n "$SOCDBG" ] && [ -r "$SOCDBG/chip_id" ]; then
        if ! is_chip=$(socinfo_read_value "$SOCDBG/chip_id" 2>/dev/null); then
            is_chip='-'
            if is_raw=$(cat "$SOCDBG/chip_id" 2>/dev/null) && [ -z "$is_raw" ]; then
                is_chip='<empty>'
            fi
        fi
    fi
    printf '%s|%s|%s\n' "$is_soc" "$is_ser" "$is_chip"
}

REF=$(identity_sample "$SOC_DIR")
SOC_ID=${REF%%|*}
rest=${REF#*|}
SERIAL=${rest%%|*}
CHIP_ID=${rest#*|}
log_info "Reference identity: soc_id=$SOC_ID serial_number=$SERIAL chip_id=$CHIP_ID"
printf '%s\n' "$REF" >"$OUT_DIR/reference.log"

# serial_number
serial_ok=0
if [ "$SERIAL" = "-" ]; then
    if [ -z "$FMT_MINOR" ]; then
        test_result_record SKIP "serial_number is not exported and the socinfo format is unknown; mount debugfs to tell an old format (before 0.10) from a missing attribute"
    elif [ "$FMT_MINOR" -lt 10 ]; then
        test_result_record SKIP "socinfo format 0.$FMT_MINOR predates serial_num (format 0.10), the firmware does not provide the serial number"
    else
        test_result_record FAIL "socinfo format 0.$FMT_MINOR provides serial_num but $SOC_DIR/serial_number is missing"
    fi
elif ! socinfo_value_well_formed u32 "$SERIAL"; then
    test_result_record FAIL "serial_number must be a 32-bit decimal value, got '$SERIAL'"
elif [ "$SERIAL" = "0" ] && [ "$ALLOW_ZERO_SERIAL" -ne 1 ]; then
    test_result_record FAIL "serial_number reads 0, the serial number fuse was not read or the part is unfused; use --allow-zero-serial 1 for unfused parts"
else
    serial_ok=1
    test_result_record PASS "serial_number is read through sysfs: $SERIAL"
fi
if [ -n "$EXPECT_SERIAL" ]; then
    if [ "$SERIAL" = "$EXPECT_SERIAL" ]; then
        test_result_record PASS "serial_number matches the expected $EXPECT_SERIAL"
    else
        test_result_record FAIL "serial_number is '$SERIAL', expected $EXPECT_SERIAL"
    fi
fi

# chip_id (SMEM_SOCINFO_CHIP_ID_LENGTH is 32 bytes including the terminator)
if [ "$CHIP_ID" = "-" ]; then
    if [ -z "$FMT_MINOR" ]; then
        test_result_record SKIP "chip_id is unavailable because debugfs qcom_socinfo cannot be read; mount debugfs at /sys/kernel/debug"
    elif [ "$FMT_MINOR" -lt 13 ]; then
        test_result_record SKIP "socinfo format 0.$FMT_MINOR predates chip_id (format 0.13)"
    elif [ "$FMT_MINOR" -gt 23 ]; then
        test_result_record SKIP "socinfo format 0.$FMT_MINOR is newer than this driver handles, chip_id is not exported"
    else
        test_result_record FAIL "socinfo format 0.$FMT_MINOR provides chip_id but $SOCDBG/chip_id is missing, unreadable or not a single line"
    fi
elif [ "$CHIP_ID" = "<empty>" ]; then
    if [ -z "$EXPECT_CHIP_ID" ]; then
        test_result_record SKIP "$SOCDBG/chip_id is present but empty, the firmware did not fill the SMEM chip_id; pass --expect-chip-id to require a value"
    fi
elif ! socinfo_value_well_formed text "$CHIP_ID" || [ "${#CHIP_ID}" -gt 31 ]; then
    test_result_record FAIL "chip_id must be printable and at most 31 characters, got '$CHIP_ID'"
else
    test_result_record PASS "chip_id is read through debugfs: $CHIP_ID"
fi
if [ -n "$EXPECT_CHIP_ID" ]; then
    if [ "$CHIP_ID" = "$EXPECT_CHIP_ID" ]; then
        test_result_record PASS "chip_id matches the expected $EXPECT_CHIP_ID"
    else
        test_result_record FAIL "chip_id is '$CHIP_ID', expected '$EXPECT_CHIP_ID'"
    fi
fi

# Repeated sequential reads must return the reference identity. soc_id is
# always part of it, so this runs even when serial_number and chip_id are not
# available.
if [ "$serial_ok" -eq 0 ] && [ "$CHIP_ID" = "-" ]; then
    log_info "serial_number and chip_id are unavailable, the stability reads check soc_id only"
fi
i=0
: >"$OUT_DIR/sequential.log"
while [ "$i" -lt "$READS" ]; do
    identity_sample "$SOC_DIR" >>"$OUT_DIR/sequential.log"
    i=$((i + 1))
done
seq_diff=$(grep -cvxF "$REF" "$OUT_DIR/sequential.log" || true)
if [ "$seq_diff" -eq 0 ]; then
    test_result_record PASS "$READS sequential reads returned the same identity"
else
    test_result_record FAIL "$seq_diff of $READS sequential reads differ from the reference identity, see $OUT_DIR/sequential.log"
fi

# Concurrent readers share the same sysfs and debugfs files.
r=0
while [ "$r" -lt "$READERS" ]; do
    (
        n=0
        while [ "$n" -lt "$READS" ]; do
            identity_sample "$SOC_DIR"
            n=$((n + 1))
        done
    ) >"$OUT_DIR/reader-$r.log" 2>&1 &
    READER_PIDS="$READER_PIDS $!"
    r=$((r + 1))
done
for pid in $READER_PIDS; do
    wait "$pid" || true
done
READER_PIDS=""
total=$((READERS * READS))
got=$(cat "$OUT_DIR"/reader-*.log | wc -l | tr -d ' ')
con_diff=$(cat "$OUT_DIR"/reader-*.log | grep -cvxF "$REF" || true)
if [ "$got" -ne "$total" ]; then
    test_result_record FAIL "Concurrent readers produced $got of $total samples"
elif [ "$con_diff" -eq 0 ]; then
    test_result_record PASS "$READERS concurrent readers returned the same identity in all $total reads"
else
    test_result_record FAIL "$con_diff of $total concurrent reads differ from the reference identity, see $OUT_DIR/reader-*.log"
fi

# Optional rebind: socinfo re-reads SMEM at probe, so the identity must survive.
if [ "$EXERCISE" -eq 1 ]; then
    if [ ! -w "$SOCINFO_DRIVER_DIR/unbind" ] || [ ! -w "$SOCINFO_DRIVER_DIR/bind" ]; then
        test_result_record FAIL "--exercise 1 requested but $SOCINFO_DRIVER_DIR/unbind or bind is not writable, run as root"
    elif ! printf 'qcom-socinfo\n' >"$SOCINFO_DRIVER_DIR/unbind" 2>/dev/null; then
        test_result_record FAIL "Unbinding qcom-socinfo from its driver failed"
    else
        REBIND_PENDING=1
        if socinfo_find_soc_device /sys/bus/soc/devices >/dev/null; then
            test_result_record FAIL "The Snapdragon soc device remained after unbinding qcom-socinfo"
        fi
        if printf 'qcom-socinfo\n' >"$SOCINFO_DRIVER_DIR/bind" 2>/dev/null; then
            REBIND_PENDING=0
            if NEW_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices); then
                after=$(identity_sample "$NEW_DIR")
                log_info "Identity after rebind ($NEW_DIR): $after"
                if [ "$after" = "$REF" ]; then
                    test_result_record PASS "Identity is unchanged after rebinding the socinfo driver"
                else
                    test_result_record FAIL "Identity changed after rebinding the socinfo driver: '$after', expected '$REF'"
                fi
            else
                test_result_record FAIL "No Snapdragon soc device was registered after rebinding qcom-socinfo"
            fi
        else
            test_result_record FAIL "Rebinding qcom-socinfo to its driver failed"
        fi
    fi
fi

test_result_finish
