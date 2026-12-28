#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate CMA allocation accounting through the debugfs alloc/free controls:
# per area, for several sizes, used must grow by the allocated pages and return
# to the baseline after free, with the success counters moving. Also checks
# the negative, partial-free and over-free paths of mm/cma_debug.c.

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
. "$TOOLS/lib_cma.sh"

TESTNAME="CMA_Alloc_Accounting_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PAGES="${PAGES:-16}"
AREA=""

usage() {
    cat <<EOF2
Usage: $0 [--pages N] [--area NAME] [--help]
  --pages N    pages for the main alloc/free cycle (default 16, env PAGES)
  --area NAME  test only this CMA area (default: every area with an alloc file)
SKIP: no $CMA_DEBUGFS_DIR/<area>/alloc (kernel without CONFIG_CMA_DEBUGFS,
debugfs not mounted) or not root.
FAIL: used does not grow by the allocated pages, an alloc fails while
maxchunk has room, used does not return to its baseline after free, a
counter does not move, the kernel log shows new BUG/WARNING, or an area is
a reusable pool that its DT consumer hands to other VMs (qcom,vmids); such
an area is reported and never allocated, because that resets the SoC.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --pages)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--pages needs a value"
            PAGES="$2"
            shift 2
            ;;
        --area)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--area needs a value"
            AREA="$2"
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
if ! cma_ispos "$PAGES"; then
    test_result_finish FAIL "--pages '$PAGES' is not a positive number"
fi

trap 'cma_release_pending; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat diff; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, cat, diff) are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "debugfs=$CMA_DEBUGFS_DIR sysfs=$CMA_SYSFS_DIR vmstat=$CMA_VMSTAT pages=$PAGES area=${AREA:-all}"

areas=$(cma_list_areas)
if [ -z "$areas" ]; then
    test_result_finish SKIP "No $CMA_DEBUGFS_DIR/<area>/alloc: kernel built without CONFIG_CMA_DEBUGFS or debugfs not mounted (debug build required)"
fi
if [ -n "$AREA" ]; then
    case " $(echo "$areas" | tr '\n' ' ')" in
        *" $AREA "*) areas="$AREA" ;;
        *) test_result_finish SKIP "CMA area '$AREA' has no alloc file, available: $(echo "$areas" | tr '\n' ' ')" ;;
    esac
fi
if [ "$(id -u 2>/dev/null)" != "0" ] && [ -z "${CMA_ALLOW_NONROOT:-}" ]; then
    test_result_finish SKIP "debugfs alloc/free need root, running as uid $(id -u 2>/dev/null)"
fi
echo "CMA areas: $(echo "$areas" | tr '\n' ' ')"
cma_dmesg_mark "$OUT_DIR/dmesg_before.log"
tested=0

for area in $areas; do
    d="$CMA_DEBUGFS_DIR/$area"
    opb=$(cma_rd "$d/order_per_bit")
    cma_isnum "$opb" || opb=0
    gran=$((1 << opb))
    echo "area $area: count=$(cma_rd "$d/count") used=$(cma_rd "$d/used") maxchunk=$(cma_rd "$d/maxchunk") order_per_bit=$opb"
    if vm_ev=$(cma_area_vm_assigned "$area"); then
        echo "area $area: $vm_ev"
        test_result_record FAIL "$(cma_vm_assigned_reason "$area" "$vm_ev")"
        continue
    fi

    # 1. size sweep: one page, one bitmap granule, an odd size, the requested size
    ran=0
    for n in 1 "$gran" 7 "$PAGES"; do
        cma_cycle "$area" "$n"
        rc=$?
        case "$rc" in
            0) ran=1; test_result_record PASS "CMA area $area: $n page alloc/free accounted" ;;
            2) log_info "$CMA_CYCLE_MSG" ;;
            *) ran=1; echo "$CMA_CYCLE_MSG"; test_result_record FAIL "CMA accounting mismatch: $CMA_CYCLE_MSG" ;;
        esac
    done
    if [ "$ran" -eq 0 ]; then
        test_result_record SKIP "CMA area $area: no size could be tested, $CMA_CYCLE_MSG"
        continue
    fi
    tested=$((tested + 1))

    # 2. unparsable and oversize requests fail without touching the accounting
    if u0=$(cma_stable_used "$area"); then
        if cma_write "$d/alloc" "notanumber"; then
            test_result_record FAIL "CMA area $area: non-numeric write to alloc was accepted"
        else
            test_result_record PASS "CMA area $area: non-numeric write to alloc is rejected"
        fi
        cnt=$(cma_rd "$d/count")
        big=$((cnt + 1))
        if cma_write "$d/alloc" "$big"; then
            cma_write "$d/free" "$big"
            test_result_record FAIL "CMA area $area: alloc of $big pages exceeds the area ($cnt pages) but succeeded"
        else
            u1=$(cma_rd "$d/used")
            if [ "$u1" = "$u0" ]; then
                test_result_record PASS "CMA area $area: oversize alloc of $big pages fails, used stays $u0"
            else
                test_result_record FAIL "CMA area $area: failed oversize alloc changed used $u0 -> $u1"
            fi
        fi
        # 3. free with nothing owned by this test releases nothing
        cma_write "$d/free" 1
        u2=$(cma_rd "$d/used")
        if [ "$u2" = "$u0" ]; then
            test_result_record PASS "CMA area $area: free with no debugfs allocation leaves used at $u0"
        else
            test_result_record FAIL "CMA area $area: free with no debugfs allocation changed used $u0 -> $u2"
        fi
        # 4. partial free of one block: split when order_per_bit is 0, kept otherwise
        fc=$(cma_rd "$d/maxchunk")
        if cma_isnum "$fc" && [ "$fc" -ge $((8 * gran)) ]; then
            blk=$((8 * gran))
            part=$((3 * gran))
            if cma_write "$d/alloc" "$blk"; then
                cma_set_pending "$d" "$blk"
                ua=$(cma_rd "$d/used")
                cma_write "$d/free" "$part"
                up=$(cma_rd "$d/used")
                if [ "$opb" -eq 0 ]; then
                    want=$((ua - part))
                else
                    want=$ua
                fi
                if [ "$up" = "$want" ]; then
                    test_result_record PASS "CMA area $area: partial free of $part of $blk pages leaves used $up (order_per_bit=$opb)"
                else
                    test_result_record FAIL "CMA area $area: partial free of $part of $blk pages left used $up, expected $want (order_per_bit=$opb, before $ua)"
                fi
                # 5. over-free releases only what the block holds
                cma_write "$d/free" $((blk * 2))
                cma_clear_pending
                if cma_wait_used "$area" "$u0" 5; then
                    test_result_record PASS "CMA area $area: over-free releases only the owned block, used back to $u0"
                else
                    test_result_record FAIL "CMA area $area: used is $(cma_rd "$d/used") after over-free, baseline $u0"
                fi
            else
                log_info "CMA area $area: alloc of $blk pages failed, partial-free case not run"
            fi
        fi
        # 6. maxchunk never exceeds the free pages
        fp=$(cma_free_pages "$area")
        mc=$(cma_rd "$d/maxchunk")
        echo "area $area: free_pages=$fp maxchunk=$mc"
        if cma_isnum "$mc" && cma_isnum "$fp"; then
            if [ "$mc" -le "$fp" ]; then
                test_result_record PASS "CMA area $area: maxchunk $mc <= free pages $fp"
            else
                test_result_record FAIL "CMA area $area: maxchunk $mc exceeds free pages $fp"
            fi
        fi
    else
        test_result_record SKIP "CMA area $area: used keeps changing, negative and partial-free cases not run"
    fi
done

if [ "$tested" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No CMA area could be exercised: $CMA_CYCLE_MSG"
fi
faults=$(cma_dmesg_faults "$OUT_DIR/dmesg_before.log" "$OUT_DIR/dmesg_after.log")
if [ -n "$faults" ]; then
    echo "$faults"
    test_result_record FAIL "New kernel fault lines during CMA alloc/free, first: $(echo "$faults" | head -n 1)"
else
    test_result_record PASS "No new BUG/WARNING in the kernel log"
fi
test_result_finish
