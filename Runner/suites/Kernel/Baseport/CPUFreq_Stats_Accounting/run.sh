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
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Stats_Accounting"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

POLICIES=""
ITERATIONS=2
METHOD=auto
TIMEOUT_MS=500
DWELL_MS=10
MAX_RUNTIME=300

usage() {
    cat <<USAGE
Usage: $0 [--policies "policyN ..."] [--iterations N] [--method auto|setspeed|minmax]
          [--timeout-ms N] [--dwell-ms N] [--max-runtime S] [--help]

  --policies LIST   CPUFreq policies to check, space separated names such as
                    "policy0 policy4" (default: every policy)
  --iterations N    Passes over every ordered pair of table frequencies,
                    1 to 10 (default $ITERATIONS)
  --method M        setspeed: userspace governor, scaling_setspeed, applied
                    synchronously. minmax: performance governor, both limits
                    pinned to the target, the larger first when raising, so
                    exactly one limit write moves the frequency. auto:
                    setspeed when the userspace governor is available, else
                    minmax (default $METHOD)
  --timeout-ms N    Fail a request, including the start request to the
                    lowest frequency, whose target scaling_cur_freq does not
                    report within N ms, 10 to 10000 (default $TIMEOUT_MS)
  --dwell-ms N      Time held at each target, 0 to 1000 (default $DWELL_MS)
  --max-runtime S   Bound for all requests, 30 to 3600 s (default $MAX_RUNTIME)
USAGE
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --policies|--iterations|--method|--timeout-ms|--dwell-ms|--max-runtime)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --iterations) ITERATIONS=$2 ;;
                    --method) METHOD=$2 ;;
                    --timeout-ms) TIMEOUT_MS=$2 ;;
                    --dwell-ms) DWELL_MS=$2 ;;
                    --max-runtime) MAX_RUNTIME=$2 ;;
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
}

# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cpufreq_measurement_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by a signal, policy restore attempted"' HUP INT TERM

parse_args "$@"
is_decimal_in_range "$ITERATIONS" 1 10 || test_result_finish FAIL "--iterations must be 1 to 10, got '$ITERATIONS'"
is_decimal_in_range "$TIMEOUT_MS" 10 10000 || test_result_finish FAIL "--timeout-ms must be 10 to 10000, got '$TIMEOUT_MS'"
[ "$DWELL_MS" = 0 ] || is_decimal_in_range "$DWELL_MS" 1 1000 || test_result_finish FAIL "--dwell-ms must be 0 to 1000, got '$DWELL_MS'"
is_decimal_in_range "$MAX_RUNTIME" 30 3600 || test_result_finish FAIL "--max-runtime must be 30 to 3600, got '$MAX_RUNTIME'"
case "$METHOD" in
    auto|setspeed|minmax) ;;
    *) test_result_finish FAIL "--method must be auto, setspeed or minmax, got '$METHOD'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cat wc sleep; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed sort tr cat wc sleep)"
fi
command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the requests are made and confirmed by Runner/utils/cpufreq_kpi_client.py (image: python3)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
log_info "Settings: iterations=$ITERATIONS method=$METHOD timeout_ms=$TIMEOUT_MS dwell_ms=$DWELL_MS max_runtime_s=$MAX_RUNTIME"
ROOT=$(cpufreq_cpu_root)
log_info "kernel=$(uname -r) model=$(tr -d '\000' </proc/device-tree/model 2>/dev/null) cpu_root=$ROOT"

select_rc=0
SELECTED=$(cpufreq_select_policies "$POLICIES") || select_rc=$?
case "$select_rc" in
    0) ;;
    4) test_result_finish SKIP "$SELECTED" ;;
    *) test_result_finish FAIL "--policies or CPUFreq registration: $SELECTED" ;;
esac
[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "Requesting frequencies needs root to write scaling_governor/scaling_setspeed/scaling_min_freq (uid $(id -u))"
ONLINE=$(cpufreq_online_cpus | tr '\n' ',')
log_info "Policies checked: $SELECTED, online CPUs: ${ONLINE%,}"

mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
deadline=$(($(get_monotonic_seconds) + MAX_RUNTIME))
CLIENT="$TOOLS/cpufreq_kpi_client.py"
# Set by cpufreq_restore_policy_logged: what a restore left or failed.
cpufreq_restore_note=""
DTSUMMARY_AREA=""

for policy_name in $SELECTED; do
    [ -z "$DTSUMMARY_AREA" ] || dt_summary_end_area
    dt_summary_begin_area "$OUT_DIR" "$policy_name"
    policy="$ROOT/cpufreq/$policy_name"
    pdir="$OUT_DIR/$policy_name"
    mkdir -p "$pdir" || test_result_finish FAIL "Cannot create $pdir"
    related=$(cat "$policy/related_cpus" 2>/dev/null)
    governors=$(cat "$policy/scaling_available_governors" 2>/dev/null)
    log_info "[$policy_name] driver=$(cat "$policy/scaling_driver" 2>/dev/null) related=[$related] governor=$(cat "$policy/scaling_governor" 2>/dev/null) available=[$governors] scaling=$(cat "$policy/scaling_min_freq" 2>/dev/null)..$(cat "$policy/scaling_max_freq" 2>/dev/null)"
    if ! cpufreq_policy_cpu "$policy" >/dev/null; then
        test_result_record SKIP "$policy_name has no online CPU (related_cpus [$related], online ${ONLINE%,}), nothing to request"
        continue
    fi
    probe_rc=0
    cpufreq_stats_snapshot "$policy" "$pdir/stats_probe" || probe_rc=$?
    if [ "$probe_rc" -eq 2 ]; then
        test_result_record SKIP "$policy_name has no stats directory: cpufreq_stats is not built (CONFIG_CPU_FREQ_STAT unset)"
        continue
    fi
    if [ "$probe_rc" -ne 0 ]; then
        test_result_record FAIL "$policy_name stats/total_trans is unreadable or not a number: '$(cat "$policy/stats/total_trans" 2>&1)'"
        continue
    fi
    log_info "[$policy_name] stats present: $(grep -c '^trans ' "$pdir/stats_probe") trans_table cells, $(grep -c '^time ' "$pdir/stats_probe") time_in_state lines$(grep -q 'unavailable' "$pdir/stats_probe" && printf ', %s' "$(grep unavailable "$pdir/stats_probe" | tr '\n' ' ')")"

    targets_rc=0
    freqs=$(cpufreq_policy_targets "$policy") || targets_rc=$?
    if [ "$targets_rc" -eq 1 ]; then
        test_result_record FAIL "$policy_name scaling_min_freq/scaling_max_freq unreadable or not positive kHz"
        continue
    fi
    if [ "$targets_rc" -eq 2 ]; then
        test_result_record SKIP "$policy_name allows a single frequency (${freqs:-none}) within its scaling limits, no transition to count"
        continue
    fi

    # Request paths where nothing but the request moves the frequency.
    case " $governors " in
        *" userspace "*) has_userspace=1 ;;
        *) has_userspace=0 ;;
    esac
    case " $governors " in
        *" performance "*) has_performance=1 ;;
        *) has_performance=0 ;;
    esac
    method=$METHOD
    if [ "$method" = auto ]; then
        if [ "$has_userspace" -eq 1 ]; then
            method=setspeed
        elif [ "$has_performance" -eq 1 ]; then
            method=minmax
        else
            test_result_record SKIP "$policy_name has neither the userspace nor the performance governor ([$governors]), so no request path leaves the frequency to the requests alone"
            continue
        fi
    fi
    if [ "$method" = setspeed ] && [ "$has_userspace" -eq 0 ]; then
        test_result_record FAIL "$policy_name: --method setspeed needs the userspace governor, available governors are [$governors] (CONFIG_CPU_FREQ_GOV_USERSPACE)"
        continue
    fi
    if [ "$method" = minmax ] && [ "$has_performance" -eq 0 ]; then
        test_result_record FAIL "$policy_name: --method minmax needs the performance governor, available governors are [$governors]"
        continue
    fi
    governor=userspace
    [ "$method" = setspeed ] || governor=performance

    if ! cpufreq_policy_snapshot "$policy" "$pdir" >"$pdir/original_state"; then
        test_result_record FAIL "$policy_name governor or limits unreadable, the policy cannot be restored after the run"
        continue
    fi
    log_info "[$policy_name] original: $(cat "$pdir/original_state")"
    snap_max=$(kv_get "$(cat "$pdir/original_state")" max)
    # scaling_max_freq includes an active cooling device's cap: the
    # snapshot would not be the user limit, and restoring it would keep the
    # cap, so minmax does not write the limits then.
    if [ "$method" = minmax ] && cooling=$(cpufreq_policy_cooling_active "$policy"); then
        test_result_record SKIP "$policy_name: $cooling hold(s) a freq QoS cap on the policy (scaling_max_freq $snap_max kHz, caps: $(cpufreq_policy_cap_evidence "$policy")), so minmax would write that cap back as the user limit; not checked while the cooling device is active"
        continue
    fi
    poll_cpu=$(cpu_list_missing "${ONLINE%,}" "$(printf '%s' "$related" | tr ' ' ',')" | head -n 1 || true)
    # A limit that something else moves during the run (a cooling device,
    # a firmware limit notification) moves the frequency too: such a run is
    # repeated once, and a SKIP when the limits move again.
    attempt=1
    while :; do
        adir="$pdir/attempt$attempt"
        mkdir -p "$adir" || test_result_finish FAIL "Cannot create $adir"
        if [ "$attempt" -gt 1 ]; then
            # The repeat requests the frequencies the limits allow now.
            targets_rc=0
            freqs=$(cpufreq_policy_targets "$policy") || targets_rc=$?
            if [ "$targets_rc" -ne 0 ]; then
                test_result_record SKIP "$policy_name: after the limits changed, $(cat "$policy/scaling_min_freq" 2>/dev/null)..$(cat "$policy/scaling_max_freq" 2>/dev/null) kHz leaves fewer than two frequencies (${freqs:-none}) to request"
                break
            fi
        fi
        # Every ordered pair of table frequencies: from each frequency up to
        # every higher one and back, then on to the next frequency.
        sequence=$(printf '%s\n' "$freqs" | awk -v iters="$ITERATIONS" '
            { f[NR] = $1 }
            END {
                for (it = 1; it <= iters; it++)
                    for (i = 1; i <= NR; i++) {
                        for (j = i + 1; j <= NR; j++) printf " %s %s", f[j], f[i]
                        if (i < NR) printf " %s", f[i + 1]
                    }
                printf " %s\n", f[1]
            }')
        f_lo=$(printf '%s\n' "$freqs" | sed -n 1p)
        table_arg=$(printf '%s\n' "$freqs" | tr '\n' ' ')
        log_info "[$policy_name] attempt $attempt: method=$method governor=$governor table=${table_arg}requests=$(printf '%s\n' "$sequence" | wc -w | tr -d ' ')"
        remaining=$((deadline - $(get_monotonic_seconds)))
        if [ "$remaining" -le 5 ]; then
            test_result_record FAIL "$policy_name not checked: --max-runtime $MAX_RUNTIME s was used up"
            break
        fi
        # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
        cpufreq_changed=1
        if [ "$method" = minmax ]; then
            # The restore takes what each client left in the limits from
            # its log.
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_limits_log="$adir/start.log"
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_limits_targets=$f_lo
        fi
        if ! cpufreq_write "$policy/scaling_governor" "$governor"; then
            test_result_record FAIL "$policy_name: writing scaling_governor=$governor was rejected or not read back (reads '$(cat "$policy/scaling_governor" 2>/dev/null)')"
            cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || test_result_record FAIL "$policy_name restore failed: $cpufreq_restore_note"
            break
        fi
        # Start from a known table frequency, so the first counted move is
        # a requested one: with boost or an unreadable start the frequency
        # can be outside the table, and that first move is still counted.
        start_rc=0
        run_with_bounded_timeout 60 python3 "$CLIENT" --log "$adir/start.log" transition --policy "$policy" \
            --method "$method" --source scaling_cur_freq --targets "$f_lo" --warmup 1 --timeout-ms "$TIMEOUT_MS" \
            --dwell-ms 0 --budget-s 30 --table "$table_arg" 2>"$adir/start.err" || start_rc=$?
        if [ "$start_rc" -ne 0 ] || ! grep -q '^TRANS .* reached=1 ' "$adir/start.log"; then
            test_result_record FAIL "$policy_name: the start frequency $f_lo kHz was not reached (client exit $start_rc): $(grep '^TRANS ' "$adir/start.log" 2>/dev/null)$(head -n 1 "$adir/start.err" 2>/dev/null)"
            cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || test_result_record FAIL "$policy_name restore failed: $cpufreq_restore_note"
            break
        fi
        if [ "$method" = minmax ]; then
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_written_min=$(cpufreq_minmax_left_values "$adir/start.log" "$f_lo")
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_written_max=$cpufreq_written_min
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_limits_log="$adir/client.log"
            # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
            cpufreq_limits_targets=$sequence
        fi
        # The governor switch and the start request can leave queued work:
        # the baseline is taken after it settles, right before the
        # requests. Nothing between the snapshots reads cpuinfo_cur_freq,
        # whose mismatch resynchronization would add a transition; the
        # client reads only scaling_cur_freq.
        sleep 1
        caps_before=$(cpufreq_policy_cap_evidence "$policy")
        cur_before=$(cat "$policy/scaling_cur_freq" 2>/dev/null)
        base_min=$(cat "$policy/scaling_min_freq" 2>/dev/null)
        base_max=$(cat "$policy/scaling_max_freq" 2>/dev/null)
        if ! cpufreq_stats_snapshot "$policy" "$adir/stats_before"; then
            test_result_record FAIL "$policy_name stats unreadable for the baseline"
            cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || test_result_record FAIL "$policy_name restore failed: $cpufreq_restore_note"
            break
        fi
        log_info "[$policy_name] attempt $attempt baseline at ${cur_before:-unknown} kHz, limits $base_min..$base_max: $(head -n 2 "$adir/stats_before" | tr '\n' ' ')caps: $caps_before"
        client_rc=0
        run_with_bounded_timeout "$((remaining + 30))" python3 "$CLIENT" --log "$adir/client.log" transition --policy "$policy" \
            --method "$method" --source scaling_cur_freq --targets "$sequence" --warmup 0 --timeout-ms "$TIMEOUT_MS" \
            --dwell-ms "$DWELL_MS" ${poll_cpu:+--poll-cpu "$poll_cpu"} --budget-s "$remaining" \
            --table "$table_arg" 2>"$adir/client.err" || client_rc=$?
        after_rc=0
        cpufreq_stats_snapshot "$policy" "$adir/stats_after" || after_rc=$?
        caps_after=$(cpufreq_policy_cap_evidence "$policy")
        # Before the restore, which writes the limits back for minmax.
        post_max=$(cat "$policy/scaling_max_freq" 2>/dev/null)
        restore_rc=0
        cpufreq_restore_policy_logged || restore_rc=$?
        [ "$restore_rc" -ne 1 ] || test_result_record FAIL "$policy_name could not be restored: $cpufreq_restore_note"

        if [ "$client_rc" -ne 0 ]; then
            log_file_with_label "$policy_name-stderr" "$adir/client.err"
            test_result_record FAIL "$policy_name request client exited $client_rc: $(head -n 1 "$adir/client.err" 2>/dev/null)"
            break
        fi
        if [ "$restore_rc" -eq 3 ]; then
            test_result_record SKIP "$policy_name: another writer changed the limits during the minmax run and they were left as they read ($cpufreq_restore_note), so the transitions to count are unknown"
            break
        fi
        if [ "$after_rc" -ne 0 ]; then
            test_result_record FAIL "$policy_name stats unreadable after the requests"
            break
        fi
        # Columns: 1 seq, 2 from, 3 to, 4 dir, 5 span, 6 class, 7 kpi,
        # 8 write_us, 9 reach_us, 10 reached, 11 polls, 12 mismatched,
        # 13 last, 14 write_err, 15 read_err, 16 held, 17 cur_after,
        # 18 limit_min, 19 limit_max.
        kv_lines_tsv "$adir/client.log" TRANS seq from to dir span class kpi write_us reach_us reached polls mismatched last write_err read_err held cur_after limit_min limit_max >"$adir/samples.tsv"
        # A rejected request, a failed read or an unreadable limit is a
        # FAIL, never taken for moved limits.
        errored=$(awk -F '\t' '$14 != "-" || $15 != "-" || $18 !~ /^[0-9]+$/ || $19 !~ /^[0-9]+$/ { print "seq " $1 " " $2 "->" $3 " kHz: write_err=" $14 " read_err=" $15 " limits=" $18 ".." $19; exit }' "$adir/samples.tsv")
        if [ -n "$errored" ]; then
            log_file_with_label "$policy_name" "$adir/client.log"
            test_result_record FAIL "$policy_name: a request was not applied or its limits were unreadable ($errored), so the transitions to count are unknown; caps: $caps_after"
            break
        fi
        # The limits after each request: the baseline ones for setspeed,
        # the target itself for minmax. A moved limit also explains a
        # target that was not reached, so it is checked before that.
        moved=$(awk -F '\t' -v m="$method" -v lo="$base_min" -v hi="$base_max" '{
            wmin = (m == "minmax") ? $3 : lo
            wmax = (m == "minmax") ? $3 : hi
            if ($18 != wmin || $19 != wmax) {
                print "seq " $1 " to " $3 " kHz: limits " $18 ".." $19 " kHz, expected " wmin ".." wmax " kHz"
                exit
            }
        }' "$adir/samples.tsv")
        if [ -z "$moved" ] && [ "$method" = setspeed ] && [ "$post_max" != "$base_max" ]; then
            moved="scaling_max_freq read ${post_max:-unreadable} kHz after the run, $base_max kHz at the baseline"
        fi
        if [ -n "$moved" ]; then
            if [ "$attempt" -eq 1 ]; then
                log_warn "[$policy_name] limits changed during the run ($moved; caps before: $caps_before; after: $caps_after), repeating the policy once"
                attempt=2
                continue
            fi
            test_result_record SKIP "$policy_name: limits changed during the run again on the repeat ($moved; caps before: $caps_before; after: $caps_after), something other than the requests moves the frequency, so the transitions to count are unknown"
            break
        fi
        bad=$(awk -F '\t' '$10 != "1" { print "seq " $1 " " $2 "->" $3 " kHz: reached=" $10 " last=" $13 " held=" $16 " scaling_cur_freq=" $17; exit }' "$adir/samples.tsv")
        if [ -n "$bad" ]; then
            log_file_with_label "$policy_name" "$adir/client.log"
            test_result_record FAIL "$policy_name: a request was not applied ($bad), so the transitions to count are unknown; caps: $caps_after"
            break
        fi
        if grep -q 'truncated=1' "$adir/client.log"; then
            test_result_record FAIL "$policy_name: --max-runtime $MAX_RUNTIME s ended the requests early ($(grep '^TRANS-END' "$adir/client.log"))"
            break
        fi
        # cpufreq_stats_record_transition() counts a move between two
        # different table frequencies, the rows with a direction and a
        # known table span.
        awk -F '\t' '($4 == "up" || $4 == "down") && $6 != "unknown" { print $2, $3 }' "$adir/samples.tsv" >"$adir/expected_transitions"
        log_info "[$policy_name] $(wc -l <"$adir/samples.tsv" | tr -d ' ') requests applied from $f_lo kHz, $(wc -l <"$adir/expected_transitions" | tr -d ' ') transitions between table frequencies to count"
        check_rc=0
        cpufreq_stats_transition_check "$adir/stats_before" "$adir/stats_after" "$adir/expected_transitions" >"$adir/stats_check.txt" || check_rc=$?
        log_file_with_label "$policy_name-stats" "$adir/stats_check.txt"
        cap_note=""
        [ "$caps_before" = "$caps_after" ] || cap_note="; the caps changed during the run (before: $caps_before; after: $caps_after)"
        case "$check_rc" in
            0) test_result_record PASS "$policy_name cpufreq_stats match the requests exactly (method $method, attempt $attempt): $(head -n 1 "$adir/stats_check.txt")" ;;
            3) test_result_record FAIL "$policy_name cpufreq_stats snapshots unreadable" ;;
            *) test_result_record FAIL "$policy_name cpufreq_stats disagree with the transitions made: $(grep -m1 '^MISMATCH' "$adir/stats_check.txt") ($(head -n 1 "$adir/stats_check.txt"))$cap_note. Besides a stats defect, another process reading cpuinfo_cur_freq during the run causes this: each read that differs from policy->cur resynchronizes it, which is a counted transition" ;;
        esac
        break
    done
done

klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
case "$klog_rc" in
    0) ;;
    1) log_file_with_label_escaped CPUFREQ-KERNEL "$OUT_DIR/kernel-cpufreq-errors.log" 40
       test_result_record FAIL "The kernel logged cpufreq errors during the run: $klog" ;;
    *) log_warn "Kernel log unreadable, the cpufreq kernel error check was not done" ;;
esac
test_result_finish_units "$OUT_DIR" policy
