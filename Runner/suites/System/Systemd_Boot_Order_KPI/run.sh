#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Measure boot milestones since userspace start (sysinit, basic, multi-user, default target), the tightest After= slack and median/min/max latency of systemd-analyze time, blame and critical-chain; goals are optional

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Systemd_Boot_Order_KPI"
RES_FILE="$SCRIPT_DIR/${TESTNAME}.res"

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$TESTNAME FAIL" >"$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemd_boot.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

BOOT_TO="${BOOT_TO:-180}"
SAMPLES="${SAMPLES:-7}"
WARMUP="${WARMUP:-1}"
GOAL_TARGET_MS="${GOAL_TARGET_MS:-0}"
GOAL_QUERY_MS="${GOAL_QUERY_MS:-0}"
EVID="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<USAGE
Usage: $0 [--boot-timeout S] [--samples N] [--warmup N] [--goal-target-ms N] [--goal-query-ms N] [--help]

  --boot-timeout S  Bounded wait for is-system-running to report running or
                    degraded, 1 to 1800 (default $BOOT_TO, env BOOT_TO)
  --samples         Latency samples per query (default $SAMPLES, env SAMPLES)
  --warmup          Discarded warm-up runs per query (default $WARMUP, env WARMUP)
  --goal-target-ms  Optional goal for the default target time in ms, 0 = none (default $GOAL_TARGET_MS, env GOAL_TARGET_MS)
  --goal-query-ms   Optional goal for the median query latency in ms, 0 = none (default $GOAL_QUERY_MS, env GOAL_QUERY_MS)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --boot-timeout)
            [ "$#" -ge 2 ] || sdb_usage_error "--boot-timeout needs a value"
            BOOT_TO="$2"
            shift 2
            ;;
        --samples)
            [ "$#" -ge 2 ] || sdb_usage_error "--samples needs a value"
            SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            [ "$#" -ge 2 ] || sdb_usage_error "--warmup needs a value"
            WARMUP="$2"
            shift 2
            ;;
        --goal-target-ms)
            [ "$#" -ge 2 ] || sdb_usage_error "--goal-target-ms needs a value"
            GOAL_TARGET_MS="$2"
            shift 2
            ;;
        --goal-query-ms)
            [ "$#" -ge 2 ] || sdb_usage_error "--goal-query-ms needs a value"
            GOAL_QUERY_MS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            sdb_usage_error "unknown option: $1"
            ;;
    esac
done

if ! sdb_is_uint "$BOOT_TO" || [ "$BOOT_TO" -lt 1 ] || [ "$BOOT_TO" -gt 1800 ]; then
    sdb_usage_error "--boot-timeout must be 1 to 1800, got '$BOOT_TO'"
fi
if ! sdb_is_uint "$SAMPLES" || [ "$SAMPLES" -lt 3 ] || [ "$SAMPLES" -gt 100 ]; then
    sdb_usage_error "--samples must be 3 to 100, got '$SAMPLES'"
fi
if ! sdb_is_uint "$WARMUP" || [ "$WARMUP" -lt 0 ] || [ "$WARMUP" -gt 10 ]; then
    sdb_usage_error "--warmup must be 0 to 10, got '$WARMUP'"
fi
if ! sdb_is_uint "$GOAL_TARGET_MS" || [ "$GOAL_TARGET_MS" -lt 0 ] || [ "$GOAL_TARGET_MS" -gt 3600000 ]; then
    sdb_usage_error "--goal-target-ms must be 0 to 3600000, got '$GOAL_TARGET_MS'"
fi
if ! sdb_is_uint "$GOAL_QUERY_MS" || [ "$GOAL_QUERY_MS" -lt 0 ] || [ "$GOAL_QUERY_MS" -gt 600000 ]; then
    sdb_usage_error "--goal-query-ms must be 0 to 600000, got '$GOAL_QUERY_MS'"
fi

on_signal() {
    test_result_record FAIL "interrupted"
    test_result_finish
}
trap on_signal HUP INT TERM

log_info "Starting $TESTNAME (boot-timeout=${BOOT_TO}s samples=$SAMPLES warmup=$WARMUP goal-target-ms=$GOAL_TARGET_MS goal-query-ms=$GOAL_QUERY_MS)"
# Query latency is taken from the monotonic clock, so an NTP step cannot land
# inside a sample; seed and sync the clock once anyway.
ensure_reasonable_clock || log_warn "System clock is not plausible; latency uses the monotonic clock"
wait_for_time_sync || log_info "System clock not synchronized; latency uses the monotonic clock"
sdb_begin "$BOOT_TO" "$EVID"

KPI_TSV="$EVID/kpi.tsv"
: >"$KPI_TSV"
kpi() {
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$KPI_TSV"
    echo "[kpi] $1 = $2 $3"
}

sdb_default_target "$EVID"
sdb_prop "$EVID" UserspaceTimestampMonotonic
US0=$SDB_PROP
sdb_is_uint "$US0" || US0=0
log_info "Workload: image default boot, default target ${DEFAULT_TARGET:-unknown}, userspace start ${US0}us"
log_info "Build: $(uname -r 2>/dev/null); samples=$SAMPLES warmup=$WARMUP"

if ! sdb_take "$EVID" kpi; then
    test_result_record FAIL "systemctl list-units/show produced no unit timestamps"
    test_result_finish
fi
sdb_judge_order "ordering during KPI capture"

# the default target is usually one of the standard ones: measure it once
SEEN_TARGETS=" "
for t in sysinit.target basic.target multi-user.target graphical.target "$DEFAULT_TARGET"; do
    [ -n "$t" ] || continue
    case "$SEEN_TARGETS" in
        *" $t "*) continue ;;
    esac
    SEEN_TARGETS="$SEEN_TARGETS$t "
    a=$(sdb_unit_field "$SDB_TABLE" "$t" 6)
    if sdb_is_uint "$a" && [ "$a" -gt 0 ]; then
        ms=$(awk -v a="$a" -v u="$US0" 'BEGIN { printf "%.1f", (a - u) / 1000 }')
        kpi "${t}_since_userspace" "$ms" ms
    fi
done
def_ms=$(awk -F '\t' -v t="$DEFAULT_TARGET" -v u="$US0" '$1 == t && $6 > 0 { printf "%.1f", ($6 - u) / 1000 }' "$SDB_TABLE")

# tightest ordering slack: how long after its dependency finished a unit began
slack=$(awk -F '\t' '
    function fin(u) { if (aem[u] > 0) return aem[u]; if (ty[u] == "oneshot" && ien[u] >= iex[u] && ien[u] > 0) return ien[u]; return 0 }
    { id[NR] = $1; ty[$1] = $2; af[$1] = $3; iex[$1] = $5 + 0; aem[$1] = $6 + 0; ien[$1] = $9 + 0; nrs[$1] = $10 + 0; n = NR }
    END {
        min = ""
        for (r = 1; r <= n; r++) {
            u = id[r]; if (iex[u] <= 0) continue
            m = split(af[u], d, " ")
            for (k = 1; k <= m; k++) {
                x = d[k]
                if (!(x in iex) || iex[x] <= 0 || iex[x] > iex[u] || fin(x) == 0 || nrs[x] > 0) continue
                s = iex[u] - fin(x)
                if (min == "" || s < min) { min = s; who = u " after " x }
            }
        }
        if (min != "") printf "%.3f %s\n", min / 1000, who
    }' "$SDB_TABLE")
if [ -n "$slack" ]; then
    echo "[slack] tightest edge: $slack"
    kpi min_ordering_slack "${slack%% *}" ms
else
    test_result_record FAIL "no ordering edge to measure slack: $(grep -m 1 '^SUMMARY' "$SDB_ORDER_REPORT")"
fi

# The monotonic clock has 10 ms resolution, so each sample times back-to-back
# runs until the window reaches LAT_WINDOW_MS (at most LAT_MAX_RUNS runs) and
# reports the mean per run: the error per run is then under 10 ms / runs.
LAT_WINDOW_MS=200
LAT_MAX_RUNS=100
MEDIAN=0
measure() {
    mname=$1
    shift
    mbin=$(command -v "$1" 2>/dev/null) || mbin=$1
    shift
    set -- "$mbin" "$@"
    echo "[cmd] $(shell_quote_argv "$@") >$(shell_quote_argv "$EVID/lat-$mname.out") 2>&1 ($WARMUP warm-up run(s), then $SAMPLES sample(s), each repeated until a ${LAT_WINDOW_MS} ms window or $LAT_MAX_RUNS runs)"
    w=0
    while [ "$w" -lt "$WARMUP" ]; do
        "$@" >"$EVID/lat-$mname.out" 2>&1
        w=$((w + 1))
    done
    : >"$EVID/lat-$mname.txt"
    n=0
    bad=0
    bad_first=""
    while [ "$n" -lt "$SAMPLES" ]; do
        n=$((n + 1))
        r=$(monotonic_time_runs "$LAT_WINDOW_MS" "$LAT_MAX_RUNS" "$EVID/lat-$mname.out" "$@")
        r_rc=$?
        r_win=$(echo "$r" | awk '{ print $3 }')
        echo "[latency] $mname sample $n: $(echo "$r" | awk '{ printf "%s ms per run, %s run(s) in %s ms, resolution +/-%.2f ms, failed runs %s", $1, $2, $3, ($2 > 0 ? 10 / $2 : 10), $4 }')"
        if [ "$r_rc" -ne 0 ]; then
            bad=$((bad + 1))
            echo "[latency] $mname sample $n: first failed run output:"
            sed 's/^/    /' "$EVID/lat-$mname.out.failed" | head -n 10
            if [ -z "$bad_first" ]; then
                bad_first="sample $n exit $(echo "$r" | awk '{ print $5 }'): $(head -n 2 "$EVID/lat-$mname.out.failed" | tr '\n' ';')"
            fi
            continue
        fi
        if [ "${r_win:-0}" -lt "$LAT_WINDOW_MS" ]; then
            echo "[latency] $mname sample $n: window under ${LAT_WINDOW_MS} ms after $LAT_MAX_RUNS runs, mean per run kept with the printed resolution"
        fi
        echo "$r" | awk '{ print $1 }' >>"$EVID/lat-$mname.txt"
    done
    echo "[latency] $mname per-run ms: $(tr '\n' ' ' <"$EVID/lat-$mname.txt" 2>/dev/null)failed samples=$bad"
    if [ "$bad" -ne 0 ]; then
        test_result_record FAIL "$mname: $bad of $SAMPLES sample(s) had a failed run, first: $bad_first"
        return 1
    fi
    # "<count> <min> <median> <max>"
    if ! stats=$(numeric_min_median_max "$EVID/lat-$mname.txt"); then
        test_result_record FAIL "$mname: no latency sample recorded in $EVID/lat-$mname.txt"
        return 1
    fi
    kpi "${mname}_min" "$(echo "$stats" | awk '{ print $2 }')" ms
    MEDIAN=$(echo "$stats" | awk '{ print $3 }')
    kpi "${mname}_median" "$MEDIAN" ms
    kpi "${mname}_max" "$(echo "$stats" | awk '{ print $4 }')" ms
    return 0
}

for q in "analyze_time:time" "analyze_blame:blame" "analyze_critical_chain:critical-chain"; do
    mname=${q%%:*}
    verb=${q#*:}
    if measure "$mname" systemd-analyze "$verb" --no-pager; then
        if [ "$GOAL_QUERY_MS" -gt 0 ] && awk -v v="$MEDIAN" -v g="$GOAL_QUERY_MS" 'BEGIN { exit !(v > g) }'; then
            test_result_record FAIL "$mname median ${MEDIAN}ms exceeds goal ${GOAL_QUERY_MS}ms"
        fi
    fi
done

echo "[table] metric value unit"
sed 's/\t/  /g' "$KPI_TSV"
cp "$KPI_TSV" "$SCRIPT_DIR/results/${TESTNAME}-kpi.tsv" 2>/dev/null || true

if [ -z "$DEFAULT_TARGET" ]; then
    test_result_record FAIL "systemctl get-default gave no default target ($(head -n 1 "$EVID/get-default.txt" 2>/dev/null)), the default-target milestone cannot be measured"
elif [ -z "$def_ms" ]; then
    test_result_record FAIL "no ActiveEnter timestamp for the default target $DEFAULT_TARGET"
elif [ "$GOAL_TARGET_MS" -gt 0 ] && awk -v v="$def_ms" -v g="$GOAL_TARGET_MS" 'BEGIN { exit !(v > g) }'; then
    test_result_record FAIL "default target reached at ${def_ms}ms, goal ${GOAL_TARGET_MS}ms"
else
    test_result_record PASS "KPI measurement completed ($(awk 'END { print NR }' "$KPI_TSV") metrics), default target at ${def_ms}ms"
fi

test_result_finish
