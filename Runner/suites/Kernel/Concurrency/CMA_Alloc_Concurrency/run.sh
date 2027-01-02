#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Several clients write the debugfs alloc control of one CMA area at once and
# the accounting must equal the sum of the successful allocations.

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

TESTNAME="CMA_Alloc_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS="${WORKERS:-4}"
PAGES="${PAGES:-16}"
AREA=""
CMA_HELD=0
CMA_AREA_DIR=""

usage() {
    cat <<EOF2
Usage: $0 [--workers N] [--pages N] [--area NAME] [--help]
  --workers N  parallel clients (default 4, env WORKERS, capped at 16)
  --pages N    pages per client (default 16, env PAGES)
  --area NAME  CMA area (default: the first area with an alloc file and room)
Phase 1: every client allocates; all must succeed, used grows by the sum.
Phase 2: clients ask for more than half of the free pages; exactly one may
succeed and the failures must not leak pages.
Both phases free concurrently and used must return to the baseline.
Areas whose pool a DT consumer hands to other VMs (qcom,vmids) are never
selected, because allocating from them resets the SoC; naming one with
--area is a FAIL.
SKIP: no CMA debugfs alloc interface, not root, or no area with room.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a value"
            WORKERS="$2"
            shift 2
            ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! cma_ispos "$WORKERS" || [ "$WORKERS" -lt 2 ]; then
    test_result_finish FAIL "--workers '$WORKERS' must be a number >= 2"
fi
if ! cma_ispos "$PAGES"; then
    test_result_finish FAIL "--pages '$PAGES' is not a positive number"
fi
[ "$WORKERS" -le 16 ] || WORKERS=16

cma_conc_cleanup() {
    if [ "$CMA_HELD" -gt 0 ] && [ -n "$CMA_AREA_DIR" ]; then
        cma_write "$CMA_AREA_DIR/free" "$CMA_HELD"
        log_info "cleanup: freed $CMA_HELD pages of $CMA_AREA_DIR"
    fi
    CMA_HELD=0
}
trap 'cma_conc_cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat diff; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, cat, diff) are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "debugfs=$CMA_DEBUGFS_DIR workers=$WORKERS pages=$PAGES area=${AREA:-auto}"

areas=$(cma_list_areas)
[ -n "$areas" ] || test_result_finish SKIP "No $CMA_DEBUGFS_DIR/<area>/alloc: kernel built without CONFIG_CMA_DEBUGFS or debugfs not mounted (debug build required)"
if [ "$(id -u 2>/dev/null)" != "0" ] && [ -z "${CMA_ALLOW_NONROOT:-}" ]; then
    test_result_finish SKIP "debugfs alloc/free need root, running as uid $(id -u 2>/dev/null)"
fi
if [ -n "$AREA" ]; then
    areas="$AREA"
fi
pick=""
need=$((WORKERS * PAGES))
for a in $areas; do
    [ -e "$CMA_DEBUGFS_DIR/$a/alloc" ] || continue
    if vm_ev=$(cma_area_vm_assigned "$a"); then
        echo "area $a: $vm_ev"
        if [ -n "$AREA" ]; then
            test_result_finish FAIL "$(cma_vm_assigned_reason "$a" "$vm_ev")"
        fi
        log_warn "area $a: not selected, its pool is hyp-assigned to other VMs (allocating from it resets the SoC)"
        continue
    fi
    mc=$(cma_rd "$CMA_DEBUGFS_DIR/$a/maxchunk")
    fp=$(cma_free_pages "$a")
    echo "area $a: free_pages=$fp maxchunk=$mc need=$need"
    if cma_isnum "$mc" && cma_isnum "$fp" && [ "$fp" -ge "$need" ] && [ "$mc" -ge "$need" ]; then
        pick="$a"
        break
    fi
done
[ -n "$pick" ] || test_result_finish SKIP "No CMA area has $need contiguous free pages ($WORKERS clients x $PAGES pages)"
area="$pick"
d="$CMA_DEBUGFS_DIR/$area"
CMA_AREA_DIR="$d"
opb=$(cma_rd "$d/order_per_bit")
cma_isnum "$opb" || opb=0
u0=$(cma_stable_used "$area") || test_result_finish SKIP "CMA area $area: used keeps changing, another client owns it"
echo "selected area=$area baseline used=$u0 order_per_bit=$opb"
cma_dmesg_mark "$OUT_DIR/dmesg_before.log"
v0=$(cma_vm_counter cma_alloc_success)

# run_phase <label> <pages>: start WORKERS writers together, count successes in PH_OK.
run_phase() {
    ph_label="$1"
    ph_n="$2"
    ph_i=0
    while [ "$ph_i" -lt "$WORKERS" ]; do
        rm -f "${OUT_DIR:?}/${ph_label:?}.w$ph_i"
        ph_i=$((ph_i + 1))
    done
    : >"$OUT_DIR/$ph_label.go"
    ph_i=0
    ph_pids=""
    while [ "$ph_i" -lt "$WORKERS" ]; do
        (
            while [ -e "$OUT_DIR/$ph_label.go" ]; do :; done
            if cma_write "$d/alloc" "$ph_n"; then
                echo ok >"$OUT_DIR/$ph_label.w$ph_i"
            else
                echo fail >"$OUT_DIR/$ph_label.w$ph_i"
            fi
        ) &
        ph_pids="$ph_pids $!"
        ph_i=$((ph_i + 1))
    done
    rm -f "${OUT_DIR:?}/${ph_label:?}.go"
    for ph_p in $ph_pids; do
        wait "$ph_p"
    done
    PH_OK=0
    ph_i=0
    while [ "$ph_i" -lt "$WORKERS" ]; do
        ph_r=$(cat "$OUT_DIR/$ph_label.w$ph_i" 2>/dev/null)
        echo "$ph_label worker $ph_i: ${ph_r:-no-result}"
        [ "$ph_r" = "ok" ] && PH_OK=$((PH_OK + 1))
        ph_i=$((ph_i + 1))
    done
}

# release_phase <ok-count> <pages>: free the successful blocks from parallel writers.
release_phase() {
    rp_i=0
    rp_pids=""
    while [ "$rp_i" -lt "$1" ]; do
        cma_write "$d/free" "$2" &
        rp_pids="$rp_pids $!"
        rp_i=$((rp_i + 1))
    done
    for rp_p in $rp_pids; do
        wait "$rp_p"
    done
    CMA_HELD=0
}

# Phase 1: everything fits
run_phase fit "$PAGES"
CMA_HELD=$((PH_OK * PAGES))
u1=$(cma_rd "$d/used")
echo "phase fit: ok=$PH_OK/$WORKERS used $u0 -> $u1"
if [ "$PH_OK" -ne "$WORKERS" ]; then
    test_result_record FAIL "$((WORKERS - PH_OK)) of $WORKERS concurrent allocs of $PAGES pages failed although $need contiguous pages were free in $area"
fi
want_lo=$((u0 + PH_OK * PAGES))
want_hi=$((u0 + PH_OK * $(cma_round_up "$PAGES" "$opb")))
if cma_isnum "$u1" && { [ "$u1" -eq "$want_lo" ] || [ "$u1" -eq "$want_hi" ]; }; then
    test_result_record PASS "CMA area $area: $PH_OK concurrent allocs of $PAGES pages grew used $u0 -> $u1"
else
    test_result_record FAIL "CMA area $area: used is $u1 after $PH_OK concurrent allocs of $PAGES pages, expected $want_lo (or $want_hi)"
fi
release_phase "$PH_OK" "$PAGES"
if cma_wait_used "$area" "$u0" 5; then
    test_result_record PASS "CMA area $area: concurrent free returned used to $u0"
else
    test_result_record FAIL "CMA area $area: used is $(cma_rd "$d/used") after concurrent free, baseline $u0"
fi

# Phase 2: oversubscription, each client asks for more than half of what is free
fp=$(cma_free_pages "$area")
mc=$(cma_rd "$d/maxchunk")
if cma_isnum "$fp" && cma_isnum "$mc"; then
    big=$((fp / 2 + 1))
else
    big=0
fi
if [ "$big" -ge 1 ] && [ "$big" -le "$mc" ]; then
    run_phase over "$big"
    CMA_HELD=$((PH_OK * big))
    u2=$(cma_rd "$d/used")
    echo "phase over: pages=$big free=$fp ok=$PH_OK/$WORKERS used $u0 -> $u2"
    if [ "$PH_OK" -gt 1 ]; then
        test_result_record FAIL "$PH_OK concurrent allocs of $big pages succeeded in $area with only $fp pages free"
    elif [ "$PH_OK" -eq 0 ]; then
        test_result_record FAIL "No concurrent alloc of $big pages succeeded although $mc pages were contiguous and free"
    else
        test_result_record PASS "CMA area $area: exactly one of $WORKERS clients got $big of $fp free pages, the others failed"
    fi
    if [ "$u2" != "$((u0 + PH_OK * big))" ] && [ "$u2" != "$((u0 + PH_OK * $(cma_round_up "$big" "$opb")))" ]; then
        test_result_record FAIL "CMA area $area: used $u2 after $PH_OK successful allocs of $big pages, baseline $u0 (failed allocs leaked pages)"
    fi
    release_phase "$PH_OK" "$big"
    if cma_wait_used "$area" "$u0" 5; then
        test_result_record PASS "CMA area $area: used back to $u0 after the oversubscribed phase"
    else
        test_result_record FAIL "CMA area $area: used is $(cma_rd "$d/used") after the oversubscribed phase, baseline $u0"
    fi
else
    log_info "oversubscription phase not run (free=$fp maxchunk=$mc)"
fi

v1=$(cma_vm_counter cma_alloc_success)
echo "vmstat cma_alloc_success ${v0:-na} -> ${v1:-na}"
if cma_isnum "$v0" && cma_isnum "$v1" && [ "$v1" -lt $((v0 + WORKERS)) ]; then
    test_result_record FAIL "cma_alloc_success grew by $((v1 - v0)) for at least $WORKERS successful allocations"
fi
faults=$(cma_dmesg_faults "$OUT_DIR/dmesg_before.log" "$OUT_DIR/dmesg_after.log")
if [ -n "$faults" ]; then
    echo "$faults"
    test_result_record FAIL "New kernel fault lines during concurrent CMA alloc, first: $(echo "$faults" | head -n 1)"
else
    test_result_record PASS "No new BUG/WARNING in the kernel log"
fi
test_result_finish
