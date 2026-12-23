#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the CPUSS register dump interface of the Memory Dump V2 msm_mem_dump
# device: core_reg_num, register_config, register_reset and format_version,
# including every command, rejected requests and capacity bounds. Debug build.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memdump.sh"

TESTNAME="Memory_Dump_CPUSS_Register_Config_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0
FILL_LIMIT=0

usage() {
    cat <<USG
Usage: $0 [--required 0|1] [--fill-limit N] [--help]

Validates the CPUSS register dump interface of msm_mem_dump (core_reg_num,
register_config, register_reset, format_version): every command, ordering of
per-core and system registers, rejected requests, core_reg_num semantics and
capacity limits. The register list must be at its default at start and is
left at its default.

  --required 0|1  1 fails instead of skipping when Memory Dump V2 is not
                  enabled in this kernel (default 0)
  --fill-limit N  most system registers added while checking the region bound
                  (default 0: twice the per-core capacity found in step 8,
                  so the limit follows the region size, at most 16384)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required) [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"; REQUIRED=$2; shift 2 ;;
        --fill-limit) [ "$#" -ge 2 ] || test_result_finish FAIL "--fill-limit needs a value"; FILL_LIMIT=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;; esac
if ! is_unsigned_number "$FILL_LIMIT" || [ "$FILL_LIMIT" -lt 0 ]; then
    test_result_finish FAIL "--fill-limit must be an unsigned integer, got '$FILL_LIMIT'"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat wc cmp tr; then
    test_result_finish SKIP "Image-provided utilities for Memory Dump V2 validation are unavailable (awk grep sed cat wc cmp tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

memdump_prepare "$REQUIRED" reg
LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
CHANGED=0
CLEANUP_ERR=""

cleanup() {
    [ "$CHANGED" -eq 1 ] || return 0
    CHANGED=0
    if ! memdump_reg_reset "$OUT_DIR/cleanup-reset.err"; then
        CLEANUP_ERR="register_reset rejected 1: $(cat "$OUT_DIR/cleanup-reset.err" 2>/dev/null)"
    elif ! memdump_reg_is_default; then
        CLEANUP_ERR="register_config or core_reg_num is not at its default after register_reset"
    else
        log_info "Cleanup: register_reset restored core_reg_num=1 and an empty register list"
        return 0
    fi
    log_error "Cleanup failed: $CLEANUP_ERR"
    return 1
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

# check_listing <case> <expected-entries-file>
check_listing() {
    if ! memdump_reg_snapshot cur; then
        test_result_record FAIL "$1: register_config is unreadable or lists an unexpected line: $(cat "$OUT_DIR/reg-cur.bad" 2>/dev/null)"
        return 1
    fi
    if cmp -s "$2" "$OUT_DIR/reg-cur.entries"; then
        return 0
    fi
    test_result_record FAIL "$1: register_config does not list what was configured"
    log_file_with_label "expected registers" "$2" 30
    log_file_with_label "listed registers" "$OUT_DIR/reg-cur.entries" 30
    log_file_with_label "register_config raw" "$OUT_DIR/reg-cur.txt" 40
    return 1
}

if ! memdump_reg_snapshot initial; then
    log_file_with_label "register_config" "$OUT_DIR/reg-initial.txt" 20
    test_result_finish FAIL "register_config is unreadable or malformed: $(cat "$OUT_DIR/reg-initial.bad" 2>/dev/null)"
fi
if [ "$(cat "$OUT_DIR/reg-initial.num")" = 0 ] && [ "$(cat "$OUT_DIR/reg-initial.ver")" = 0 ] && [ ! -s "$OUT_DIR/reg-initial.entries" ]; then
    log_info "CPUSS register dump is uninitialised since boot (core_reg_num=0 format_version=0), writing register_reset 1 to initialise it"
    CHANGED=1
    if ! memdump_reg_reset "$OUT_DIR/init-reset.err"; then
        test_result_finish FAIL "register_reset 1 was rejected on the uninitialised CPUSS register dump: $(cat "$OUT_DIR/init-reset.err" 2>/dev/null)"
    fi
    memdump_reg_snapshot initial || test_result_finish FAIL "register_config is unreadable after the initial register_reset"
fi
if [ "$(cat "$OUT_DIR/reg-initial.num")" != 1 ] || [ -s "$OUT_DIR/reg-initial.entries" ]; then
    log_file_with_label "initial register_config" "$OUT_DIR/reg-initial.txt" 30
    memdump_finish_skip_keep_fail "The CPUSS register dump is already configured (core_reg_num=$(cat "$OUT_DIR/reg-initial.num"), $(wc -l <"$OUT_DIR/reg-initial.entries" | tr -d ' ') registers), it was left unchanged"
fi
CHANGED=1

# 1. Defaults.
if [ "$(cat "$OUT_DIR/reg-initial.ver")" = 2 ] && [ "$(head -n 1 "$OUT_DIR/reg-initial.txt")" = "per-core registers:" ]; then
    test_result_record PASS "Default state: format_version 2, core_reg_num 1, empty list under 'per-core registers:'"
else
    test_result_record FAIL "Default state wrong: format_version=$(cat "$OUT_DIR/reg-initial.ver") first line='$(head -n 1 "$OUT_DIR/reg-initial.txt")'"
fi

# 2. Every command on the system register list, listed in order.
: >"$OUT_DIR/exp-sys.txt"
ok=1
add_expect() {
    # add_expect <request> <expected entry>
    if memdump_reg_add "$OUT_DIR/add.err" "$1"; then
        printf '%s\n' "$2" >>"$OUT_DIR/exp-sys.txt"
        log_info "register_config <- '$1' accepted, expect '$2'"
    else
        test_result_record FAIL "register_config rejected '$1': $(cat "$OUT_DIR/add.err")"
        ok=0
    fi
}
add_expect "1000 4 r 0" "s 0x1000 0x4 r"
add_expect "1004 8 r 0" "s 0x1004 0x8 r"
add_expect "1010 4" "s 0x1010 0x4 r"
add_expect "2000 deadbeef w 0" "s 0x2000 0xdeadbeef w"
add_expect "3000 10 R 0" "s 0x3000 0x10 R"
add_expect "0 5 d 0" "s 0x0 0x5 d"
if [ "$ok" -eq 1 ] && check_listing "system registers" "$OUT_DIR/exp-sys.txt"; then
    test_result_record PASS "register_config lists the 6 system registers (read word, read 8 bytes, default command, write, repeat read, delay) in order"
fi

# 3. Per-core register: capacity follows core_reg_num (default 1), listed first.
if memdump_reg_add "$OUT_DIR/pc.err" "4000 8 r 1"; then
    { printf 'p 0x4000 0x8 r\n'; cat "$OUT_DIR/exp-sys.txt"; } >"$OUT_DIR/exp-all.txt"
    if check_listing "per-core register" "$OUT_DIR/exp-all.txt"; then
        test_result_record PASS "A per-core register is listed before the system registers"
    fi
else
    test_result_record FAIL "register_config rejected the first per-core register: $(cat "$OUT_DIR/pc.err")"
    cp "$OUT_DIR/exp-sys.txt" "$OUT_DIR/exp-all.txt"
fi
if memdump_reg_add "$OUT_DIR/pc2.err" "4004 8 r 1"; then
    test_result_record FAIL "register_config accepted a second per-core register with core_reg_num 1"
elif memdump_errno_matches "$OUT_DIR/pc2.err" einval; then
    test_result_record PASS "A second per-core register is rejected with EINVAL while core_reg_num is 1 ($(cat "$OUT_DIR/pc2.err"))"
else
    test_result_record FAIL "A second per-core register was rejected with '$(cat "$OUT_DIR/pc2.err")', expected EINVAL"
fi

# 4. core_reg_num refuses a change while registers are configured.
if sysfs_attr_write "$MD_DEV/core_reg_num" 2 "$OUT_DIR/crn.err"; then
    test_result_record FAIL "core_reg_num accepted 2 while registers are configured"
elif memdump_errno_matches "$OUT_DIR/crn.err" eperm && [ "$(sysfs_attr_read "$MD_DEV/core_reg_num")" = 1 ]; then
    test_result_record PASS "core_reg_num is locked with EPERM while registers are configured and keeps 1"
else
    test_result_record FAIL "core_reg_num write while configured gave '$(cat "$OUT_DIR/crn.err")', value now '$(sysfs_attr_read "$MD_DEV/core_reg_num")', expected EPERM and 1"
fi

# 5. Rejected requests change nothing.
for case in \
    "unaligned-offset|1002 4 r 0|einval" \
    "zero-length|1000 0 r 0|einval" \
    "unaligned-length|1000 6 r 0|einval" \
    "unknown-command|1000 4 x 0|einval" \
    "unknown-command-percore|1000 4 x 1|einval" \
    "per-core-flag-2|1000 4 r 2|einval" \
    "one-value|1000|einval" \
    "not-a-number|zz yy|einval" \
    "repeat-too-large|1000 1000000 R 0|reject" \
    "delay-too-large|0 1000000 d 0|einval" \
    "region-overflow|1000 40000000 r 0|enomem"; do
    label=${case%%|*}
    rest=${case#*|}
    req=${rest%|*}
    want=${rest##*|}
    if memdump_reg_add "$OUT_DIR/neg-$label.err" "$req"; then
        test_result_record FAIL "register_config accepted the invalid request '$req' ($label)"
    elif [ "$want" = reject ] || memdump_errno_matches "$OUT_DIR/neg-$label.err" "$want"; then
        test_result_record PASS "register_config rejects '$req' ($label: $(cat "$OUT_DIR/neg-$label.err"))"
    else
        test_result_record FAIL "register_config rejected '$req' ($label) with '$(cat "$OUT_DIR/neg-$label.err")', expected $want"
    fi
done
check_listing "after rejected requests" "$OUT_DIR/exp-all.txt" &&
    test_result_record PASS "Rejected register_config requests left the list unchanged"

# 6. register_reset accepts only 1.
for v in 0 2 zz; do
    if sysfs_attr_write "$MD_DEV/register_reset" "$v" "$OUT_DIR/rr-$v.err"; then
        test_result_record FAIL "register_reset accepted '$v'"
    elif ! check_listing "register_reset $v" "$OUT_DIR/exp-all.txt"; then
        :
    else
        test_result_record PASS "register_reset rejects '$v' ($(cat "$OUT_DIR/rr-$v.err")) and keeps the list"
    fi
done
if memdump_reg_reset "$OUT_DIR/rr1.err"; then
    : >"$OUT_DIR/empty.txt"
    if check_listing "register_reset 1" "$OUT_DIR/empty.txt" && [ "$(cat "$OUT_DIR/reg-cur.num")" = 1 ] && [ "$(cat "$OUT_DIR/reg-cur.ver")" = 2 ]; then
        test_result_record PASS "register_reset 1 empties the list and restores core_reg_num 1, format_version 2"
    else
        test_result_record FAIL "register_reset 1 did not restore the defaults (core_reg_num=$(cat "$OUT_DIR/reg-cur.num") format_version=$(cat "$OUT_DIR/reg-cur.ver"))"
    fi
else
    test_result_record FAIL "register_reset rejected 1: $(cat "$OUT_DIR/rr1.err")"
fi

# 7. core_reg_num is parsed as hexadecimal and sets the per-core capacity.
if sysfs_attr_write "$MD_DEV/core_reg_num" a "$OUT_DIR/crn-hex.err" && [ "$(sysfs_attr_read "$MD_DEV/core_reg_num")" = 10 ]; then
    test_result_record PASS "core_reg_num takes hexadecimal: writing 'a' reads back 10"
else
    test_result_record FAIL "core_reg_num write 'a' gave '$(cat "$OUT_DIR/crn-hex.err")', reads '$(sysfs_attr_read "$MD_DEV/core_reg_num")', expected hex 0xa shown as 10"
fi
if sysfs_attr_write "$MD_DEV/core_reg_num" zz "$OUT_DIR/crn-bad.err"; then
    test_result_record FAIL "core_reg_num accepted 'zz'"
elif [ "$(sysfs_attr_read "$MD_DEV/core_reg_num")" = 10 ]; then
    test_result_record PASS "core_reg_num rejects 'zz' ($(cat "$OUT_DIR/crn-bad.err")) and keeps 10"
else
    test_result_record FAIL "core_reg_num changed to '$(sysfs_attr_read "$MD_DEV/core_reg_num")' after a rejected write"
fi
memdump_reg_reset "$OUT_DIR/rr.err" || true
sysfs_attr_write "$MD_DEV/core_reg_num" 3 "$OUT_DIR/crn3.err" || test_result_record FAIL "core_reg_num rejected 3: $(cat "$OUT_DIR/crn3.err")"
: >"$OUT_DIR/exp-pc3.txt"
ok=1
for i in 0 1 2; do
    if memdump_reg_add "$OUT_DIR/pc3.err" "$(printf '%x' "$((0x5000 + i * 4))") 8 r 1"; then
        printf 'p 0x%x 0x8 r\n' "$((0x5000 + i * 4))" >>"$OUT_DIR/exp-pc3.txt"
    else
        test_result_record FAIL "core_reg_num 3 rejected per-core register $((i + 1)): $(cat "$OUT_DIR/pc3.err")"
        ok=0
    fi
done
if memdump_reg_add "$OUT_DIR/pc3x.err" "5100 8 r 1"; then
    test_result_record FAIL "core_reg_num 3 accepted a fourth per-core register"
elif [ "$ok" -eq 1 ] && check_listing "core_reg_num 3" "$OUT_DIR/exp-pc3.txt"; then
    test_result_record PASS "core_reg_num 3 holds exactly 3 per-core registers and rejects the fourth ($(cat "$OUT_DIR/pc3x.err"))"
fi
memdump_reg_reset "$OUT_DIR/rr.err" || true

# 8. core_reg_num capacity: double until the region is exhausted, then values
# whose 32-bit index arithmetic wraps must not be accepted.
cap=1
sysfs_attr_write "$MD_DEV/core_reg_num" 1 "$OUT_DIR/cap.err" || true
tryv=2
cap_err=""
while [ "$tryv" -le 16777216 ]; do
    if sysfs_attr_write "$MD_DEV/core_reg_num" "$(printf '%x' "$tryv")" "$OUT_DIR/cap.err"; then
        cap=$tryv
        tryv=$((tryv * 2))
    else
        cap_err=$(cat "$OUT_DIR/cap.err")
        break
    fi
done
now=$(sysfs_attr_read "$MD_DEV/core_reg_num")
log_info "core_reg_num doubling: largest accepted power of two $cap, first rejection '$cap_err', value now $now"
if [ -z "$cap_err" ]; then
    test_result_record FAIL "core_reg_num accepted every power of two up to 16777216, the CPUSS region has no capacity bound"
elif ! memdump_errno_matches "$OUT_DIR/cap.err" enomem; then
    test_result_record FAIL "core_reg_num $tryv was rejected with '$cap_err', expected ENOMEM at the region limit"
elif [ "$now" != "$cap" ]; then
    test_result_record FAIL "core_reg_num is $now after a rejected write, expected the last accepted $cap"
else
    test_result_record PASS "core_reg_num is bounded by the region: $cap accepted, $tryv rejected with ENOMEM and the value kept"
fi
for v in 7fffffff 80000000 ffffffff 100000000; do
    memdump_reg_reset "$OUT_DIR/rr.err" || true
    if sysfs_attr_write "$MD_DEV/core_reg_num" "$v" "$OUT_DIR/wrap-$v.err"; then
        test_result_record FAIL "core_reg_num accepted 0x$v although the region only holds about $cap per-core registers: the driver computes 5 + 2 * value in 32 bits and the bound check wraps (reads back $(sysfs_attr_read "$MD_DEV/core_reg_num")), kernel#1743"
    else
        test_result_record PASS "core_reg_num rejects 0x$v ($(cat "$OUT_DIR/wrap-$v.err"))"
    fi
done
memdump_reg_reset "$OUT_DIR/rr.err" || true

# 9. System register region bound.
n=0
fill_err=""
fill_max=$FILL_LIMIT
[ "$fill_max" -gt 0 ] || fill_max=$((cap * 2 + 16))
[ "$FILL_LIMIT" -gt 0 ] || [ "$fill_max" -le 16384 ] || fill_max=16384
log_info "System register fill: at most $fill_max registers (per-core capacity $cap, --fill-limit $FILL_LIMIT)"
while [ "$n" -lt "$fill_max" ]; do
    if ! memdump_reg_add "$OUT_DIR/fill.err" "6000 4 r 0"; then
        fill_err=$(cat "$OUT_DIR/fill.err")
        break
    fi
    n=$((n + 1))
done
if [ -z "$fill_err" ] && [ "$fill_max" -lt $((cap * 2 + 16)) ]; then
    test_result_record SKIP "The system register list accepted $n registers up to the bound of $fill_max, below the per-core capacity $cap of this region; raise --fill-limit to reach the region end"
elif [ -z "$fill_err" ]; then
    test_result_record FAIL "The system register list accepted $n registers without reaching the end of its region (limit $fill_max, --fill-limit $FILL_LIMIT)"
elif [ "$n" -eq 0 ] || ! memdump_errno_matches "$OUT_DIR/fill.err" enomem; then
    test_result_record FAIL "The system register list stopped after $n registers with '$fill_err', expected ENOMEM at the region end"
else
    test_result_record PASS "The system register list holds $n registers, then register_config fails with '$fill_err'"
fi
if memdump_reg_reset "$OUT_DIR/rr.err" && memdump_reg_add "$OUT_DIR/after.err" "6000 4 r 0"; then
    test_result_record PASS "After register_reset the full region accepts registers again"
else
    test_result_record FAIL "register_reset did not make the full system register list usable: $(cat "$OUT_DIR/rr.err" "$OUT_DIR/after.err" 2>/dev/null | head -n 1)"
fi
memdump_reg_reset "$OUT_DIR/rr.err" || true

# 10. Offset 0 with a length above one word.
if memdump_reg_add "$OUT_DIR/off0.err" "0 8 r 0"; then
    printf 's 0x0 0x8 r\n' >"$OUT_DIR/exp-off0.txt"
    if memdump_reg_snapshot off0 && cmp -s "$OUT_DIR/exp-off0.txt" "$OUT_DIR/reg-off0.entries"; then
        test_result_record PASS "A read of 8 bytes at offset 0 is listed as configured"
    else
        test_result_record FAIL "register_config accepted '0 8 r' but lists $(tr '\n' ';' <"$OUT_DIR/reg-off0.entries" 2>/dev/null) instead of 's 0x0 0x8 r': a first word of 0 is both read-at-0 and the empty-slot marker, kernel#1743"
        log_file_with_label "register_config raw" "$OUT_DIR/reg-off0.txt" 20
    fi
else
    test_result_record PASS "register_config rejects offset 0 reads over one word ($(cat "$OUT_DIR/off0.err"))"
fi
cleanup || test_result_record FAIL "The CPUSS register list is not at its default after the test: $CLEANUP_ERR"

rc=0
memdump_kernel_faults "$LOG_MARK" run || rc=$?
case "$rc" in
    0) log_info "The kernel logged no memory dump fault during the test" ;;
    1) test_result_record FAIL "Configuring the CPUSS register dump faulted the kernel: $(head -n 1 "$OUT_DIR/kernel-faults-run.log")" ;;
    *) log_warn "Kernel log is unavailable, faults during the test were not checked" ;;
esac
test_result_finish
