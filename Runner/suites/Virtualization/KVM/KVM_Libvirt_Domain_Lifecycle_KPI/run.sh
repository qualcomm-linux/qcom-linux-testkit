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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libvirt.sh"

TESTNAME="KVM_Libvirt_Domain_Lifecycle_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=lv_cleanup_all
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-128}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-30}"
HOLD_SEC="${HOLD_SEC:-0}"
SAMPLES="${SAMPLES:-5}"
WARMUP="${WARMUP:-1}"
MAX_DEFINE_MS="${MAX_DEFINE_MS:-0}"
MAX_START_MS="${MAX_START_MS:-0}"
MAX_DESTROY_MS="${MAX_DESTROY_MS:-0}"
MAX_UNDEFINE_MS="${MAX_UNDEFINE_MS:-0}"

usage() {
    cat <<EOF
Usage: $0 [options]
  --uri URI               libvirt connection (default $LV_URI)
  --kernel FILE           guest kernel image (default: image search paths)
  --rootfs FILE           guest rootfs: cpio/initrd or raw disk image
  --cmdline STRING        guest kernel command line
  --mem-mb N              guest memory in MiB (default $GUEST_MEM_MB)
  --vcpus N               guest vCPUs (default $GUEST_VCPUS)
  --running-timeout SEC   wait for state transitions (default $RUNNING_TIMEOUT)
  --hold-sec SEC          time a started guest must stay running (default $HOLD_SEC)
  --samples N              measured samples (default $SAMPLES)
  --warmup N               discarded warm-up cycles (default $WARMUP)
  --max-define-ms N        optional median goal, 0 = none (default $MAX_DEFINE_MS)
  --max-start-ms N         optional median goal, 0 = none (default $MAX_START_MS)
  --max-destroy-ms N       optional median goal, 0 = none (default $MAX_DESTROY_MS)
  --max-undefine-ms N      optional median goal, 0 = none (default $MAX_UNDEFINE_MS)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --samples)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--samples needs a numeric value"
            fi
            SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--warmup needs a numeric value"
            fi
            WARMUP="$2"
            shift 2
            ;;
        --max-define-ms)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--max-define-ms needs a numeric value"
            fi
            MAX_DEFINE_MS="$2"
            shift 2
            ;;
        --max-start-ms)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--max-start-ms needs a numeric value"
            fi
            MAX_START_MS="$2"
            shift 2
            ;;
        --max-destroy-ms)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--max-destroy-ms needs a numeric value"
            fi
            MAX_DESTROY_MS="$2"
            shift 2
            ;;
        --max-undefine-ms)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--max-undefine-ms needs a numeric value"
            fi
            MAX_UNDEFINE_MS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            lv_common_opt "$@"
            lv_opt_rc=$?
            if [ "$lv_opt_rc" -eq 0 ]; then
                shift "$LV_SHIFT"
                continue
            fi
            if [ "$lv_opt_rc" -eq 2 ]; then
                usage
                test_result_finish FAIL "missing or invalid value for option $1"
            fi
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_libvirt.sh.
LV_EVID="$RESULT_DIR"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

if [ "$SAMPLES" -lt 3 ]; then
    test_result_finish FAIL "--samples must be at least 3 for a median, got $SAMPLES"
fi
DOM=$(lv_new_name kpi)
lv_track "$DOM"
log_info "workload: define, start (to running), autostart, destroy, undefine of one direct-kernel guest, mem=${GUEST_MEM_MB}MiB vcpus=$GUEST_VCPUS; warmup=$WARMUP samples=$SAMPLES; loadavg=$(cut -d' ' -f1-3 /proc/loadavg)"
TSV="$RESULT_DIR/kpi_samples.tsv"
SUM="$RESULT_DIR/kpi_summary.tsv"
printf 'sample\tphase\tmetric\tms\n' >"$TSV"

# timed <metric> <command...>: milliseconds of one command; fails when it fails.
timed() {
    tm_metric="$1"
    shift
    tm_a=$(lv_now_ms)
    "$@" >"$RESULT_DIR/kpi_cmd.log" 2>&1
    tm_rc=$?
    tm_b=$(lv_now_ms)
    TM_MS=$((tm_b - tm_a))
    if [ "$tm_rc" -ne 0 ]; then
        KPI_ERR="$tm_metric failed rc=$tm_rc: $(head -n 1 "$RESULT_DIR/kpi_cmd.log")"
        return 1
    fi
    return 0
}

emit() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$TM_MS" >>"$TSV"
    printf '  sample %-3s %-7s %-14s %s ms\n' "$1" "$2" "$3" "$TM_MS"
}

total=$((WARMUP + SAMPLES))
n=1
KPI_ERR=""
while [ "$n" -le "$total" ]; do
    if [ "$n" -le "$WARMUP" ]; then
        phase=warmup
    else
        phase=measure
    fi
    uu=$(lv_uuid)
    lv_write_xml "$RESULT_DIR/$DOM.xml" "$DOM" "$uu"
    if ! timed define lv_virsh define "$RESULT_DIR/$DOM.xml"; then break; fi
    emit "$n" "$phase" define_ms
    if ! timed start lv_virsh start "$DOM"; then break; fi
    emit "$n" "$phase" start_ms
    if [ "$(lv_state "$DOM")" != running ]; then
        KPI_ERR="domain not running right after start returned (state=$(lv_state "$DOM"))"
        break
    fi
    if ! timed dominfo lv_virsh dominfo "$DOM"; then break; fi
    emit "$n" "$phase" dominfo_ms
    if ! timed autostart lv_virsh autostart "$DOM"; then break; fi
    emit "$n" "$phase" autostart_ms
    lv_virsh autostart --disable "$DOM" >/dev/null 2>&1
    if ! timed destroy lv_virsh destroy "$DOM"; then break; fi
    emit "$n" "$phase" destroy_ms
    if [ "$(lv_state "$DOM")" != "shut off" ]; then
        KPI_ERR="domain not shut off right after destroy returned (state=$(lv_state "$DOM"))"
        break
    fi
    if ! timed undefine lv_virsh undefine "$DOM"; then break; fi
    emit "$n" "$phase" undefine_ms
    n=$((n + 1))
done

if [ -n "$KPI_ERR" ]; then
    test_result_finish FAIL "KPI measurement invalid at sample $n: $KPI_ERR"
fi

printf 'metric\tcount\tmedian_ms\tmin_ms\tmax_ms\tgoal_ms\tverdict\n' >"$SUM"
echo "metric          n   median(ms)  min(ms)  max(ms)  goal(ms)"
for metric in define_ms start_ms dominfo_ms autostart_ms destroy_ms undefine_ms; do
    awk -F'\t' -v m="$metric" '$2 == "measure" && $3 == m {print $4}' "$TSV" >"$RESULT_DIR/$metric.vals"
    stats_line=$(lv_stats "$RESULT_DIR/$metric.vals")
    read -r cnt med mn mx <<STATS
$stats_line
STATS
    case "$metric" in
        define_ms) goal="$MAX_DEFINE_MS" ;;
        start_ms) goal="$MAX_START_MS" ;;
        destroy_ms) goal="$MAX_DESTROY_MS" ;;
        undefine_ms) goal="$MAX_UNDEFINE_MS" ;;
        *) goal=0 ;;
    esac
    verdict=measured
    printf '%-15s %-3s %-11s %-8s %-8s %s\n' "$metric" "$cnt" "$med" "$mn" "$mx" "$goal"
    if [ "$cnt" -ne "$SAMPLES" ]; then
        test_result_record FAIL "$metric collected $cnt of $SAMPLES samples"
        verdict=invalid
    elif [ "$goal" -gt 0 ] && [ "$med" -gt "$goal" ]; then
        test_result_record FAIL "$metric median ${med} ms exceeds goal ${goal} ms (min $mn max $mx)"
        verdict=fail
    else
        test_result_record PASS "$metric median ${med} ms min ${mn} max ${mx} over $cnt samples (goal ${goal} ms, 0 = none)"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$metric" "$cnt" "$med" "$mn" "$mx" "$goal" "$verdict" >>"$SUM"
done
log_info "KPI tables: $SUM and $TSV (build: $(uname -r), timing is virsh process round trip, 10 ms clock)"
test_result_finish
