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

TESTNAME="CPUFreq_Transition_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

POLICIES=""
ITERATIONS=5
METHOD=auto
CEILING_US=20000
TIMEOUT_MS=500
DWELL_MS=20
MAX_RUNTIME=300

usage() {
    cat <<EOF
Usage: $0 [--policies "policyN ..."] [--iterations N] [--method auto|setspeed|minmax]
          [--ceiling-us N] [--timeout-ms N] [--dwell-ms N] [--max-runtime S] [--help]

  --policies LIST   CPUFreq policies to measure, space separated names such as
                    "policy0 policy4" (default: every policy)
  --iterations N    Request sequences per policy, 1 to 50 (default $ITERATIONS)
  --method M        setspeed: select the userspace governor and write
                    scaling_setspeed, a synchronous request. minmax: select
                    the performance governor and pin scaling_min_freq and
                    scaling_max_freq to the target (the larger limit first
                    when raising); the core applies limits through freq_qos
                    and a queued policy update, in which the performance
                    governor sets policy->max, so the time includes that
                    work, and the limits are restored afterwards. auto:
                    setspeed when the userspace governor is available, else
                    minmax when the performance governor is (default $METHOD)
  --ceiling-us N    Fail a policy whose slowest transition, from the request
                    write to the reported target, is above N us (default $CEILING_US)
  --timeout-ms N    Fail a request whose target is not reported within N ms,
                    10 to 10000 (default $TIMEOUT_MS)
  --dwell-ms N      Time held at each reached target, 0 to 1000 (default $DWELL_MS)
  --max-runtime S   Bound for all measurements, 30 to 3600 s (default $MAX_RUNTIME)
EOF
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --policies|--iterations|--method|--ceiling-us|--timeout-ms|--dwell-ms|--max-runtime)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --policies) POLICIES=$2 ;;
                    --iterations) ITERATIONS=$2 ;;
                    --method) METHOD=$2 ;;
                    --ceiling-us) CEILING_US=$2 ;;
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
is_decimal_in_range "$ITERATIONS" 1 50 || test_result_finish FAIL "--iterations must be 1 to 50, got '$ITERATIONS'"
is_decimal_in_range "$CEILING_US" 1 10000000 || test_result_finish FAIL "--ceiling-us must be 1 to 10000000, got '$CEILING_US'"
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
    test_result_finish SKIP "python3 is not available: the transition timing needs CLOCK_MONOTONIC reads in the same process as the request (image: python3), see Runner/utils/cpufreq_kpi_client.py"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
log_info "Settings: iterations=$ITERATIONS method=$METHOD ceiling_us=$CEILING_US timeout_ms=$TIMEOUT_MS dwell_ms=$DWELL_MS max_runtime_s=$MAX_RUNTIME"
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
log_info "Policies measured: $SELECTED, online CPUs: ${ONLINE%,}"

mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
deadline=$(($(get_monotonic_seconds) + MAX_RUNTIME))
SUMMARY="$OUT_DIR/transition_latency_kpi.tsv"
printf 'policy\tsource\tmeasured\tdirection\tclass\tsamples\tmin_us\tmedian_us\tmax_us\tp90_us\n' >"$SUMMARY"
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
    driver=$(cat "$policy/scaling_driver" 2>/dev/null)
    governors=$(cat "$policy/scaling_available_governors" 2>/dev/null)
    latency_ns=$(cat "$policy/cpuinfo_transition_latency" 2>/dev/null)
    log_info "[$policy_name] driver=${driver:-unknown} related=[$related] governor=$(cat "$policy/scaling_governor" 2>/dev/null) available=[$governors] cpuinfo=$(cat "$policy/cpuinfo_min_freq" 2>/dev/null)..$(cat "$policy/cpuinfo_max_freq" 2>/dev/null) scaling=$(cat "$policy/scaling_min_freq" 2>/dev/null)..$(cat "$policy/scaling_max_freq" 2>/dev/null) cpuinfo_transition_latency_ns=${latency_ns:-unreadable}"
    log_info "[$policy_name] caps: $(cpufreq_policy_cap_evidence "$policy")"
    if ! cpufreq_policy_cpu "$policy" >/dev/null; then
        test_result_record SKIP "$policy_name has no online CPU (related_cpus [$related], online ${ONLINE%,}), nothing to measure"
        continue
    fi

    targets_rc=0
    freqs=$(cpufreq_policy_targets "$policy") || targets_rc=$?
    if [ "$targets_rc" -eq 1 ]; then
        test_result_record FAIL "$policy_name scaling_min_freq/scaling_max_freq unreadable or not positive kHz"
        continue
    fi
    if [ "$targets_rc" -eq 2 ]; then
        test_result_record SKIP "$policy_name allows a single frequency (${freqs:-none}) within scaling limits $(cat "$policy/scaling_min_freq")..$(cat "$policy/scaling_max_freq") kHz, no transition to request"
        continue
    fi
    nfreq=$(printf '%s\n' "$freqs" | wc -l | tr -d ' ')
    log_info "[$policy_name] requestable kHz ($nfreq): $(printf '%s\n' "$freqs" | tr '\n' ' ')"

    # Request paths that leave the frequency to the requests: userspace
    # applies scaling_setspeed synchronously, and performance sets
    # policy->max in the policy update, where schedutil with fast switching
    # would wait for a scheduler event on the policy's CPUs.
    method=$METHOD
    case " $governors " in
        *" userspace "*) has_userspace=1 ;;
        *) has_userspace=0 ;;
    esac
    case " $governors " in
        *" performance "*) has_performance=1 ;;
        *) has_performance=0 ;;
    esac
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

    # "<attribute> <measured> <evidence>", measured is hw_vote or request_path.
    source_line=$(cpufreq_policy_cur_source "$policy")
    source_attr=${source_line%% *}
    source_rest=${source_line#* }
    measured=${source_rest%% *}
    source_evidence=${source_rest#* }
    log_info "[$policy_name] method=$method source=$source_attr measured=$measured ($source_evidence)"
    # What the source reads, from the driver, for the FAIL of a source
    # that reads above the request.
    case "$source_evidence" in
        perf_state_readback*)
            source_path="qcom-cpufreq-hw ->get() is qcom_cpufreq_get_freq(), the LUT entry of the reg_perf_state index"
            log_info "[$policy_name] qcom-cpufreq-hw without an LMh interrupt reads the requested perf-state index back in ->get(), so the latency is the request path (sysfs write, LUT index write, interconnect vote), not a hardware settle time"
            ;;
        lmh_current_vote*)
            source_path="qcom-cpufreq-hw ->get() is qcom_lmh_get_throttle_freq(), the reg_current_vote level times the XO rate"
            log_info "[$policy_name] qcom-cpufreq-hw with LMh reads the hardware's current vote; a vote held below a request that is still in place is LMh throttling, reported apart from the latency"
            ;;
        cpuinfo_cur_freq_*)
            source_path="scaling_cur_freq is policy->cur"
            log_info "[$policy_name] scaling_cur_freq is the core's policy->cur, set when the transition notifier completes, so the latency is the request path"
            ;;
        *)
            source_path="cpuinfo_cur_freq is the ${driver:-unknown} driver's ->get()"
            ;;
    esac
    lmh_irq=$(cpufreq_policy_lmh_irq_name "$policy" || true)

    # Request sequence per iteration: extreme pair, adjacent pairs at the
    # bottom, the middle and the top of the table, then back to the bottom.
    f_lo=$(printf '%s\n' "$freqs" | sed -n 1p)
    f_lo1=$(printf '%s\n' "$freqs" | sed -n 2p)
    f_hi=$(printf '%s\n' "$freqs" | sed -n "${nfreq}p")
    f_hi1=$(printf '%s\n' "$freqs" | sed -n "$((nfreq - 1))p")
    mid=$(((nfreq + 1) / 2))
    f_mid=$(printf '%s\n' "$freqs" | sed -n "${mid}p")
    f_mid1=$(printf '%s\n' "$freqs" | sed -n "$((mid + 1))p")
    sequence=""
    last=""
    it=1
    while [ "$it" -le "$ITERATIONS" ]; do
        for f in "$f_lo" "$f_hi" "$f_lo" "$f_lo1" "$f_lo" "$f_mid" "$f_mid1" "$f_mid" "$f_hi1" "$f_hi" "$f_hi1"; do
            [ "$f" != "$last" ] || continue
            sequence="$sequence $f"
            last=$f
        done
        it=$((it + 1))
    done
    [ "$f_lo" = "$last" ] || sequence="$sequence $f_lo"

    # Snapshot, so cleanup can restore it on any exit. minmax writes the
    # limits, setspeed leaves them alone.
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
        test_result_record SKIP "$policy_name: $cooling hold(s) a freq QoS cap on the policy (scaling_max_freq $snap_max kHz, caps: $(cpufreq_policy_cap_evidence "$policy")), so minmax would write that cap back as the user limit; not measured while the cooling device is active"
        continue
    fi

    # The policy CPUs' busy share before measuring, as context for the run.
    if cpu_stat_snapshot "$pdir/stat.before" && sleep 1 &&
        cpu_stat_snapshot "$pdir/stat.after" &&
        busy=$(cpu_busy_percent "$pdir/stat.before" "$pdir/stat.after"); then
        log_info "[$policy_name] busy % over 1 s before measuring (-1: no ticks, offline in the window): $(printf '%s\n' "$busy" | sed 's/^cpu//' | awk -v r=" $related " 'index(r, " " $1 " ") { printf "cpu%s=%s ", $1, $2 }')"
    fi
    # Where the poller runs. A hardware vote or firmware level is applied
    # and reported for an active frequency domain: with every CPU of the
    # policy idle, qcom-cpufreq-hw's domain state and an SCMI level can
    # wait for the next wakeup of a policy CPU, which times the idle wakeup
    # rather than the transition. So a measured=hw_vote policy is polled
    # from one of its own CPUs, whose busy poll keeps the domain active;
    # under setspeed or pinned limits the load does not move the request.
    # The request path is polled from outside the policy when another CPU
    # is online.
    if [ "$measured" = hw_vote ]; then
        poll_cpu=$(cpufreq_policy_cpu "$policy" 2>/dev/null || true)
        poll_where="inside the policy, keeping its domain active"
        [ -n "$poll_cpu" ] || poll_where="unpinned, no CPU of the policy was found"
    else
        poll_cpu=$(cpu_list_missing "${ONLINE%,}" "$(printf '%s' "$related" | tr ' ' ',')" | head -n 1 || true)
        poll_where="outside the policy"
    fi
    # qcom-cpufreq-hw with LMh reports the vote as lval * XO (19.2 MHz) in
    # qcom_lmh_get_throttle_freq(), while a LUT row sourced from the
    # alternate clock (src 0, cpu_hw_rate, e.g. 300000 kHz) is no multiple
    # of it: such a target reads one XO step off (288000 kHz). The client
    # keeps the tolerance below half the smallest table gap.
    tol_khz=1000
    case "$source_evidence" in
        lmh_current_vote*) tol_khz=19200 ;;
    esac
    lmh_before=none
    [ -z "$lmh_irq" ] || lmh_before=$(interrupt_action_total "$lmh_irq" 2>/dev/null || echo unreadable)
    # Only an LMh policy polled on cpuinfo_cur_freq reports the hardware
    # vote, so only there can a vote below an applied request be LMh.
    lmh_vote=0
    [ -z "$lmh_irq" ] || [ "$source_attr" != cpuinfo_cur_freq ] || lmh_vote=1

    remaining=$((deadline - $(get_monotonic_seconds)))
    if [ "$remaining" -le 5 ]; then
        test_result_record FAIL "$policy_name not measured: --max-runtime $MAX_RUNTIME s was used up by the previous policies"
        continue
    fi
    # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
    cpufreq_changed=1
    if [ "$method" = minmax ]; then
        # The restore takes what the client left in the limits from its log.
        # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
        cpufreq_limits_log="$pdir/client.log"
        # shellcheck disable=SC2034 # Read by cpufreq_restore_policy_logged.
        cpufreq_limits_targets=$sequence
    fi
    if ! cpufreq_write "$policy/scaling_governor" "$governor"; then
        test_result_record FAIL "$policy_name: writing scaling_governor=$governor was rejected or not read back (reads '$(cat "$policy/scaling_governor" 2>/dev/null)')"
        cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || test_result_record FAIL "$policy_name restore failed: $cpufreq_restore_note"
        continue
    fi
    # Baseline LMh evidence: a vote already below policy->cur. policy->cur
    # is read first, because the cpuinfo_cur_freq read resynchronizes it.
    base_cur=$(cat "$policy/scaling_cur_freq" 2>/dev/null)
    base_vote=none
    [ "$lmh_vote" -eq 0 ] || base_vote=$(cat "$policy/cpuinfo_cur_freq" 2>/dev/null)
    log_info "[$policy_name] requesting $(printf '%s\n' "$sequence" | wc -w | tr -d ' ') targets, poll CPU ${poll_cpu:-unpinned} ($poll_where), reach tolerance ${tol_khz} kHz, budget ${remaining}s, baseline scaling_cur_freq=${base_cur:-unreadable} vote=${base_vote:-unreadable}"
    client_rc=0
    # Records go to --log: a stdout redirection here would also capture the
    # signal trap's verdict lines, which run inside this call.
    run_with_bounded_timeout "$((remaining + 30))" python3 "$CLIENT" --log "$pdir/client.log" transition --policy "$policy" \
        --method "$method" --source "$source_attr" --targets "$sequence" --timeout-ms "$TIMEOUT_MS" \
        --dwell-ms "$DWELL_MS" ${poll_cpu:+--poll-cpu "$poll_cpu"} --budget-s "$remaining" --tolerance-khz "$tol_khz" \
        --table "$(printf '%s\n' "$freqs" | tr '\n' ' ')" \
        2>"$pdir/client.err" || client_rc=$?
    lmh_after=none
    [ -z "$lmh_irq" ] || lmh_after=$(interrupt_action_total "$lmh_irq" 2>/dev/null || echo unreadable)
    caps_after=$(cpufreq_policy_cap_evidence "$policy")
    restore_rc=0
    cpufreq_restore_policy_logged || restore_rc=$?
    [ "$restore_rc" -ne 1 ] || test_result_record FAIL "$policy_name could not be restored: $cpufreq_restore_note"
    log_file_with_label "$policy_name" "$pdir/client.log"

    if [ "$client_rc" -ne 0 ]; then
        log_file_with_label "$policy_name-stderr" "$pdir/client.err"
        test_result_record FAIL "$policy_name transition client exited $client_rc: $(head -n 1 "$pdir/client.err" 2>/dev/null)"
        continue
    fi
    if [ "$restore_rc" -eq 3 ]; then
        test_result_record SKIP "$policy_name: another writer changed the limits during the minmax run and they were left as they read ($cpufreq_restore_note), so the requests were not the only limit changes"
        continue
    fi
    # Columns: 1 seq, 2 from, 3 to, 4 dir, 5 span, 6 class, 7 kpi, 8 write_us,
    # 9 reach_us, 10 reached, 11 polls, 12 mismatched, 13 last, 14 write_err,
    # 15 read_err, 16 held, 17 cur_after, 18 limit_min, 19 limit_max.
    kv_lines_tsv "$pdir/client.log" TRANS seq from to dir span class kpi write_us reach_us reached polls mismatched last write_err read_err held cur_after limit_min limit_max >"$pdir/samples.tsv"
    write_err=$(awk -F '\t' '$14 != "-" { print "seq " $1 " " $2 "->" $3 " kHz: " $14; exit }' "$pdir/samples.tsv")
    if [ -n "$write_err" ]; then
        test_result_record FAIL "$policy_name: a frequency request was rejected ($write_err) by the $method method"
        continue
    fi
    read_err=$(awk -F '\t' '$15 != "-" { print "seq " $1 " " $2 "->" $3 " kHz: " $15 " after " $11 " polls"; exit }' "$pdir/samples.tsv")
    if [ -n "$read_err" ]; then
        test_result_record FAIL "$policy_name: reading $source_attr failed while polling ($read_err)"
        continue
    fi
    # LMh evidence for the policy: its dcvsh interrupt fired during the run,
    # or the vote was already below policy->cur at the baseline.
    lmh_evidence=""
    if [ "$lmh_vote" -eq 1 ]; then
        if is_unsigned_number "$lmh_before" && is_unsigned_number "$lmh_after" && [ "$lmh_after" -gt "$lmh_before" ]; then
            lmh_evidence="$lmh_irq fired $((lmh_after - lmh_before)) times during the run"
        elif is_unsigned_number "$base_vote" && is_unsigned_number "$base_cur" && [ $((base_vote + 1000)) -le "$base_cur" ]; then
            lmh_evidence="the vote $base_vote kHz was below policy->cur $base_cur kHz at the baseline"
        fi
    fi
    # Each unreached request is one of:
    # - capped: scaling_max_freq read below the target after it, a freq QoS
    #   or cooling limit, not LMh, and policy->cur (scaling_cur_freq) at
    #   that cap;
    # - throttled: with LMh evidence, the request still held, policy->cur
    #   (scaling_cur_freq) at the target and the vote below it;
    # - above: the request still held, policy->cur (scaling_cur_freq) at
    #   the target and the source reading at least the reach tolerance
    #   above it, a source that does not report the applied request (a
    #   failure, labelled apart);
    # - unreached: anything else, a failed transition.
    awk -F '\t' -v lmh="${lmh_evidence:+1}" -v tol="$tol_khz" '$10 == "0" {
        if ($19 ~ /^[0-9]+$/ && $19 + 1000 <= $3 + 0 && $17 ~ /^[0-9]+$/ && $17 - $19 < 1000 && $19 - $17 < 1000)
            kind = "capped"
        else if (lmh == "1" && $16 == "1" && $17 ~ /^[0-9]+$/ && ($17 - $3 < 1000 && $3 - $17 < 1000) && $13 ~ /^[0-9]+$/ && $13 + tol <= $3 + 0)
            kind = "throttled"
        else if ($16 == "1" && $17 ~ /^[0-9]+$/ && ($17 - $3 < 1000 && $3 - $17 < 1000) && $13 ~ /^[0-9]+$/ && $13 + 0 >= $3 + tol)
            kind = "above"
        else
            kind = "unreached"
        print kind "\t" $0
    }' "$pdir/samples.tsv" >"$pdir/unreached.tsv"
    throttled=$(grep -c '^throttled' "$pdir/unreached.tsv")
    capped=$(grep -c '^capped' "$pdir/unreached.tsv")
    above=$(grep -c '^above' "$pdir/unreached.tsv")
    unreached=$(grep -c '^unreached' "$pdir/unreached.tsv")
    # A reported frequency at least the reach tolerance above
    # cpuinfo_max_freq is no hardware response at all: name it, and list
    # every value read, so the failure is not read as a slow transition.
    reported=$(awk -F '\t' '$13 ~ /^[0-9]+$/ { n[$13]++ } END { for (v in n) printf "%s(%d) ", v, n[v] }' "$pdir/samples.tsv")
    cpuinfo_max=$(cat "$policy/cpuinfo_max_freq" 2>/dev/null)
    above_max=""
    if is_unsigned_number "$cpuinfo_max"; then
        above_max=$(awk -F '\t' -v m="$cpuinfo_max" -v tol="$tol_khz" '$13 ~ /^[0-9]+$/ && $13 >= m + tol { print $13; exit }' "$pdir/samples.tsv")
    fi
    if [ -n "$above_max" ]; then
        test_result_record FAIL "$policy_name: $source_attr read $above_max kHz, above cpuinfo_max_freq $cpuinfo_max kHz, so the driver's ->get() does not report the frequency the policy runs at (values read, kHz(count): $reported)"
        continue
    fi
    if [ "$above" -gt 0 ]; then
        first=$(awk -F '\t' '$1 == "above" { print "seq " $2 " " $3 "->" $4 " kHz read " $14 " kHz until the timeout while the request was held, scaling_cur_freq " $18 " kHz, limits " $19 ".." $20 " kHz"; exit }' "$pdir/unreached.tsv")
        test_result_record FAIL "$policy_name: $above request(s) read above the request on $source_attr (measured=$measured, source above request: $source_path), so the source does not report the applied request; this is neither LMh throttling (a vote below the request) nor a cap; first: $first; $unreached other unreached; caps after: $caps_after; values read, kHz(count): $reported"
        continue
    fi
    if [ "$unreached" -gt 0 ]; then
        first=$(awk -F '\t' '$1 == "unreached" { print "seq " $2 " " $3 "->" $4 " kHz still read " $14 " kHz after " $10 " us, " $12 " polls, request held=" $17 ", scaling_cur_freq " $18 " kHz, limits " $19 ".." $20 " kHz"; exit }' "$pdir/unreached.tsv")
        test_result_record FAIL "$policy_name: $unreached request(s) never reported their target on $source_attr (measured=$measured, $source_path) within --timeout-ms $TIMEOUT_MS, first: $first; LMh evidence: ${lmh_evidence:-none} (${lmh_irq:-no LMh irq} before/after $lmh_before/$lmh_after); caps after: $caps_after; values read, kHz(count): $reported"
        continue
    fi
    if grep -q 'truncated=1' "$pdir/client.log"; then
        test_result_record FAIL "$policy_name: the --max-runtime $MAX_RUNTIME s budget ended the sequence early ($(grep '^TRANS-END' "$pdir/client.log"))"
        continue
    fi
    if [ "$throttled" -gt 0 ]; then
        log_warn "[$policy_name] LMh throttled $throttled request(s): policy->cur reached the target and the request stayed in place, but the hardware vote read below it until --timeout-ms $TIMEOUT_MS; LMh evidence: $lmh_evidence; excluded from the latency KPI"
        awk -F '\t' '$1 == "throttled" { print "seq " $2 " requested " $4 " kHz, policy->cur " $18 " kHz, hardware vote " $14 " kHz" }' "$pdir/unreached.tsv" >"$pdir/throttled.txt"
        log_file_with_label "$policy_name-throttled" "$pdir/throttled.txt"
    fi
    if [ "$capped" -gt 0 ]; then
        log_warn "[$policy_name] $capped request(s) capped: scaling_max_freq read below the target (freq QoS or cooling limit, not LMh); excluded from the latency KPI. Caps after: $caps_after"
        awk -F '\t' '$1 == "capped" { print "seq " $2 " requested " $4 " kHz, scaling_max_freq " $20 " kHz, policy->cur " $18 " kHz, read " $14 " kHz" }' "$pdir/unreached.tsv" >"$pdir/capped.txt"
        log_file_with_label "$policy_name-capped" "$pdir/capped.txt"
    fi

    # kpi=0: the warm-up request, which moves from the governor's frequency.
    ceiling_bad=""
    unmeasured_fail=""
    unmeasured_skip=""
    for dir in up down; do
        if ! stats=$(tsv_column_summary "$pdir/samples.tsv" 9 7=1 10=1 4="$dir"); then
            # No measured transition in this direction is never a PASS: a
            # SKIP when every request in it was excluded with LMh or cap
            # evidence, else a FAIL.
            if awk -F '\t' -v d="$dir" '($1 == "throttled" || $1 == "capped") && $5 == d { f = 1 } END { exit !f }' "$pdir/unreached.tsv"; then
                unmeasured_skip="$unmeasured_skip $dir"
            else
                unmeasured_fail="$unmeasured_fail $dir"
            fi
            continue
        fi
        # shellcheck disable=SC2086 # Split "count min median max p90".
        set -- $stats
        printf '%s\t%s\t%s\t%s\tall\t%s\t%s\t%s\t%s\t%s\n' "$policy_name" "$source_attr" "$measured" "$dir" "$1" "$2" "$3" "$4" "$5" >>"$SUMMARY"
        log_info "[KPI] $policy_name source=$source_attr measured=$measured $dir samples=$1 min_us=$2 median_us=$3 p90_us=$5 max_us=$4 (ceiling $CEILING_US us)"
        if decimal_greater_than "$4" "$CEILING_US"; then
            ceiling_bad="$ceiling_bad $dir max ${4} us;"
        fi
        for class in extreme adjacent other; do
            stats=$(tsv_column_summary "$pdir/samples.tsv" 9 7=1 10=1 4="$dir" 6="$class") || continue
            # shellcheck disable=SC2086 # Split "count min median max p90".
            set -- $stats
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$policy_name" "$source_attr" "$measured" "$dir" "$class" "$1" "$2" "$3" "$4" "$5" >>"$SUMMARY"
            log_info "[KPI] $policy_name source=$source_attr measured=$measured $dir $class samples=$1 median_us=$3 p90_us=$5 max_us=$4"
        done
    done
    case "$latency_ns" in
        ''|0|4294967295) log_info "[$policy_name] cpuinfo_transition_latency=${latency_ns:-unreadable} ns: the driver (${driver:-unknown}) declares no transition latency, so schedutil rate-limits at its 1000 us default" ;;
        *) if all=$(tsv_column_summary "$pdir/samples.tsv" 9 7=1 10=1); then
               # shellcheck disable=SC2086 # Split "count min median max p90".
               set -- $all
               log_info "[$policy_name] declared cpuinfo_transition_latency=$latency_ns ns, measured median $3 us, max $4 us (report only)"
           fi ;;
    esac
    excluded_note=""
    [ "$throttled" -eq 0 ] || excluded_note=", $throttled LMh throttled excluded"
    [ "$capped" -eq 0 ] || excluded_note="$excluded_note, $capped capped excluded"
    if [ -n "$unmeasured_fail" ]; then
        test_result_record FAIL "$policy_name measured=$measured: no measured transition for:$unmeasured_fail, and no LMh or cap evidence explains it, see $pdir/client.log"
        continue
    fi
    if [ -n "$ceiling_bad" ]; then
        test_result_record FAIL "$policy_name measured=$measured transition latency above --ceiling-us $CEILING_US:$ceiling_bad method=$method source=$source_attr"
        continue
    fi
    if [ -n "$unmeasured_skip" ]; then
        test_result_record SKIP "$policy_name measured=$measured: no measured transition for:$unmeasured_skip, every request there was excluded$excluded_note; LMh evidence: ${lmh_evidence:-none}; caps after: $caps_after"
        continue
    fi
    all=$(tsv_column_summary "$pdir/samples.tsv" 9 7=1 10=1)
    # shellcheck disable=SC2086 # Split "count min median max p90".
    set -- $all
    test_result_record PASS "$policy_name measured=$measured: all $1 measured transitions, up and down, reported their target on $source_attr within --ceiling-us $CEILING_US (method $method, median $3 us, worst $4 us$excluded_note)"
done
[ -z "$DTSUMMARY_AREA" ] || dt_summary_end_area

log_info "Transition latency KPIs (us; median, p90 nearest rank; first request excluded as warm-up, LMh throttled and capped requests excluded):"
awk -F '\t' '{ printf "  %-10s %-16s %-12s %-5s %-9s %-8s %-10s %-10s %-10s %s\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, $10 }' "$SUMMARY"

klog_rc=0
klog=$(cpufreq_kernel_log_errors "$mark" "$OUT_DIR") || klog_rc=$?
case "$klog_rc" in
    0) ;;
    1) log_file_with_label_escaped CPUFREQ-KERNEL "$OUT_DIR/kernel-cpufreq-errors.log" 40
       test_result_record FAIL "The kernel logged cpufreq errors during the run: $klog" ;;
    *) log_warn "Kernel log unreadable, the cpufreq kernel error check was not done" ;;
esac
test_result_finish_units "$OUT_DIR" policy
