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
. "$TOOLS/lib_pkg_provider.sh"
TESTNAME="CPU_Power_Domain_Residency_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

OBSERVE_SECONDS="30"
SETTLE_SECONDS="2"
POLL_SECONDS="30"
MAX_SECONDS=""
DOMAIN_ROOT=""
MIN_PERCENT=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Measure idle residency of runtime-discovered CPU power domains and their parents.
  --seconds <value>  Initial read-only observation interval in seconds
  --settle-seconds <value>  Quiet delay before the baseline, zero disables it
  --poll-seconds <value>  Quiet interval between additional samples, default 30
  --max-seconds <value>  Observation budget including sampling, default --seconds (no retries)
  --domain-root <value>  Optional pm_genpd directory, otherwise the mounted debugfs
  --min-percent <value>  Optional required aggregate idle-residency percentage per domain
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
            --seconds)
                OBSERVE_SECONDS="$2"
                ;;
            --settle-seconds)
                SETTLE_SECONDS="$2"
                ;;
            --poll-seconds)
                POLL_SECONDS="$2"
                ;;
            --max-seconds)
                MAX_SECONDS="$2"
                ;;
            --domain-root)
                DOMAIN_ROOT="$2"
                ;;
            --min-percent)
                MIN_PERCENT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"


if ! printf '%s\n' "$OBSERVE_SECONDS" | grep -Eq '^[1-9][0-9]{0,3}$'; then
    test_result_finish FAIL "--seconds must be a positive decimal integer of at most four digits"
fi
if ! printf '%s\n' "$SETTLE_SECONDS" | grep -Eq '^(0|[1-9][0-9]{0,3})$'; then
    test_result_finish FAIL "--settle-seconds must be zero or a positive decimal integer of at most four digits"
fi
if ! printf '%s\n' "$POLL_SECONDS" | grep -Eq '^[1-9][0-9]{0,3}$'; then
    test_result_finish FAIL "--poll-seconds must be a positive decimal integer of at most four digits"
fi
MAX_SECONDS=${MAX_SECONDS:-$OBSERVE_SECONDS}
if ! printf '%s\n' "$MAX_SECONDS" | grep -Eq '^[1-9][0-9]{0,3}$' || [ "$MAX_SECONDS" -lt "$OBSERVE_SECONDS" ]; then
    test_result_finish FAIL "--max-seconds must be a positive integer of at most four digits and at least --seconds"
fi
if [ -n "$MIN_PERCENT" ] && ! awk -v value="$MIN_PERCENT" 'BEGIN {exit !(value ~ /^[0-9]+([.][0-9]+)?$/ && value > 0 && value <= 100)}'; then
    test_result_finish FAIL "--min-percent must be greater than zero and at most 100"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies sleep cmp cp mv; then
    test_result_finish SKIP "Power-domain observation requires sleep, cmp, cp and mv, unavailable after permitted dependency recovery"
fi
cpu_hotplug_log_topology
for cpu_name in $(kernel_list_all_cpus); do
    (cpu_hotplug_log_cpu_topology_one "${cpu_name#cpu}")
done
if [ -z "$DOMAIN_ROOT" ]; then
    debug_mount=$(awk '$3 == "debugfs" {print $2; exit}' /proc/mounts)
    if [ -n "$debug_mount" ]; then
        DOMAIN_ROOT="$debug_mount/pm_genpd"
    fi
fi
if [ -z "$DOMAIN_ROOT" ] || [ ! -d "$DOMAIN_ROOT" ]; then
    test_result_finish SKIP "No readable pm_genpd debugfs, provision mounted kernel power-domain diagnostics"
fi
DOMAIN_ROOT=$(cd "$DOMAIN_ROOT" && pwd -P) || test_result_finish FAIL "Cannot resolve the selected domain root"
kernel_cpu_power_domains "$DOMAIN_ROOT" "$OUT_DIR/domains.list"
inventory_status=$?
if [ "$inventory_status" -eq 1 ]; then
    test_result_finish FAIL "Cannot retain the CPU power-domain inventory"
fi
if [ "$inventory_status" -eq 2 ]; then
    test_result_finish SKIP "No CPU-associated generic power domains, platform-coordinated idle may not expose this interface"
fi
log_file_with_label CPU-power-domains "$OUT_DIR/domains.list"
trap 'test_result_finish FAIL "Power-domain residency observation interrupted"' HUP INT TERM
if ! kernel_genpd_activity_snapshot "$OUT_DIR/context-before" "$DOMAIN_ROOT" "$OUT_DIR/domains.list"; then
    log_warn "Cannot retain optional pre-observation runtime-PM context, counter validation continues"
fi
log_info "Settling=$SETTLE_SECONDS seconds, initial observation=$OBSERVE_SECONDS seconds, polling=$POLL_SECONDS seconds, maximum observation=$MAX_SECONDS seconds, counter dumps follow sampling"
sleep "$SETTLE_SECONDS" || test_result_finish FAIL "Domain settling interval was interrupted"
phase=before
previous_dir="$OUT_DIR/before"
sample_number=0
capture_phases=before
topology_changed=0
observation_started=$(get_monotonic_seconds) || test_result_finish FAIL "Cannot start observation clock"
observation_deadline=$((observation_started + MAX_SECONDS))
sample_limit=$((1 + (MAX_SECONDS - OBSERVE_SECONDS + POLL_SECONDS - 1) / POLL_SECONDS))
while :; do
    phase_dir="$OUT_DIR/$phase"
    mkdir -p "$phase_dir" || test_result_finish FAIL "Cannot retain domain observation"
    cat /sys/devices/system/cpu/online >"$phase_dir/online.list" || test_result_finish FAIL "Cannot capture CPU online mask"
    index=0
    : >"$phase_dir/totals.tsv"
    while IFS= read -r name; do
        index=$((index + 1))
        domain="$DOMAIN_ROOT/$name"
        if [ "$phase" = after ] && ! awk -v id="$index" '$1==id {found=1} END {exit !found}' "$OUT_DIR/before/totals.tsv"; then
            continue
        fi
        if [ ! -r "$domain/total_idle_time" ] || [ ! -r "$domain/idle_states" ]; then
            if [ "$phase" = before ]; then
                test_result_record SKIP "Domain=$name lacks readable idle accounting, continuing other CPU domains"
            else
                test_result_record FAIL "Previously readable domain=$name lost its idle accounting"
            fi
            continue
        fi
        captured=1
        # Bracket each total read, before printing diagnostics or reading peers.
        # A phase-wide timestamp includes a different scan delay for every domain.
        if ! cat /proc/uptime >"$phase_dir/$index-read-start.log"; then
            captured=0
        fi
        if ! cp "$domain/total_idle_time" "$phase_dir/$index-total_idle_time.log"; then
            captured=0
        fi
        if ! cat /proc/uptime >"$phase_dir/$index-read-end.log"; then
            captured=0
        fi
        if [ "$captured" != 1 ]; then
            test_result_record FAIL "Cannot capture timed total_idle_time for domain=$name, inspect $phase_dir"
            continue
        fi
        if ! timing=$(awk '
            NF!=2 || $1 !~ /^[0-9]+([.][0-9]+)?$/ {bad=1}
            FILENAME==ARGV[1] {start=$1; starts++; next}
            {end=$1; ends++}
            END {
                if (bad || starts!=1 || ends!=1 || end<start) exit 1
                print start, end
            }
        ' "$phase_dir/$index-read-start.log" "$phase_dir/$index-read-end.log"); then
            test_result_record FAIL "Invalid uptime evidence around domain=$name counter read, inspect $phase_dir"
            continue
        fi
        # Retain evidence now, replay it only after both snapshots. Serial output
        # between counter reads adds CPU work and can disturb parent-domain idle.
        for attribute in idle_states devices sub_domains; do
            if ! cp "$domain/$attribute" "$phase_dir/$index-$attribute.log"; then
                test_result_record FAIL "Cannot retain $attribute for domain=$name"
                captured=0
            fi
        done
        [ "$captured" = 1 ] || continue
        if ! idle=$(awk 'NF==2 && $1 ~ /^[0-9]+$/ && $2=="ms" {count++; value=$1} END {if (NR!=1 || count!=1) exit 1; print value}' "$phase_dir/$index-total_idle_time.log"); then
            test_result_record FAIL "Domain=$name exposes malformed total_idle_time"
            continue
        fi
        if ! awk '
            NR==1 {
                # Vendor 6.18 uses a two-word time heading and DT state names.
                sub(/Time[[:space:]]+Spent\(ms\)/, "Time(ms)")
                columns=NF
                if ($1!="State" || $2!="Time(ms)" || $3!="Usage" || $4!="Rejected") bad=1
                if (NF!=4 && NF!=6 && NF!=7) bad=1
                if (NF>=6 && ($5!="Above" || $6!="Below")) bad=1
                if (NF==7 && $7!="S2idle") bad=1
                next
            }
            {
                if (NF!=columns || seen[$1]++) bad=1
                for (field=2; field<=NF; field++) if ($field !~ /^[0-9]+$/) bad=1
            }
            END {exit (bad || NR<2)}
        ' "$phase_dir/$index-idle_states.log"; then
            test_result_record FAIL "Domain=$name exposes malformed idle-state counters"
            continue
        fi
        printf '%s %s %s\n' "$index" "$idle" "$timing" >>"$phase_dir/totals.tsv"
    done <"$OUT_DIR/domains.list"
    # Keep the same per-sample fault gates, but do not drive the UART during
    # quiet observation. Save scanner output/status separately from verdicts.
    scan_dmesg_errors "$phase_dir/kernel" 'genpd|PM: genpd|psci|cpuidle' '' >"$phase_dir/kernel-scan.log" 2>&1 || true
    kernel_idle_classify_log "$phase_dir/kernel" >"$phase_dir/kernel-classification.log" 2>&1
    kernel_health=$?
    if [ "$phase" = before ]; then
        KERNEL_HEALTH_BEFORE="$kernel_health"
    fi
    if [ "$kernel_health" -eq 2 ]; then
        if [ "$phase" = after ] && [ "$KERNEL_HEALTH_BEFORE" -ne 2 ]; then
            test_result_record FAIL "Kernel health evidence became unavailable after observation"
        else
            test_result_record SKIP "Kernel health evidence is unavailable in phase=$phase, continuing independent domain accounting"
        fi
    fi
    if [ "$kernel_health" -eq 1 ]; then
        test_result_record FAIL "Power-domain faults are present, inspect $phase_dir/kernel"
    fi
    if [ "$phase" = before ]; then
        wait_seconds="$OBSERVE_SECONDS"
    else
        sample_number=$((sample_number + 1))
        capture_phases="$capture_phases after"
        # Check every adjacent sample, not just baseline-to-final. A later
        # increase must never conceal a transient reset, fault or hotplug.
        kernel_cpu_power_domains "$DOMAIN_ROOT" "$phase_dir/domains.list"
        inventory_status=$?
        if [ "$inventory_status" -eq 1 ]; then
            test_result_record FAIL "Cannot retain the current CPU power-domain inventory"
        fi
        if ! cmp -s "$OUT_DIR/domains.list" "$phase_dir/domains.list" ||
           ! cmp -s "$previous_dir/online.list" "$phase_dir/online.list"; then
            topology_changed=1
        fi
        all_covered=1
        index=0
        : >"$phase_dir/progress.log"
        while IFS= read -r name; do
            index=$((index + 1))
            if ! awk -v id="$index" '$1==id {found=1} END {exit !found}' "$phase_dir/totals.tsv"; then
                # Missing baseline accounting already records incomplete coverage.
                # Retrying cannot create a valid comparison for this invocation.
                continue
            fi
            for attribute in devices sub_domains; do
                if ! cmp -s "$previous_dir/$index-$attribute.log" "$phase_dir/$index-$attribute.log"; then
                    topology_changed=1
                fi
            done
            if ! kernel_genpd_state_deltas "$previous_dir/$index-idle_states.log" \
                "$phase_dir/$index-idle_states.log" >"$phase_dir/$index-step-deltas.log"; then
                test_result_record FAIL "Domain=$name idle counters regressed or its state inventory changed at sample=$sample_number"
            fi
            adjacent=$(kernel_genpd_residency_verdict "$index" "$previous_dir/totals.tsv" "$phase_dir/totals.tsv") ||
                adjacent="FAIL Cannot compare adjacent domain counters"
            case "$adjacent" in
                FAIL*)
                    test_result_record FAIL "Domain=$name sample=$sample_number ${adjacent#* }"
                    ;;
            esac
            cumulative=$(kernel_genpd_residency_verdict "$index" "$OUT_DIR/before/totals.tsv" "$phase_dir/totals.tsv" "$MIN_PERCENT") ||
                cumulative="FAIL Cannot compare cumulative domain counters"
            case "$cumulative" in
                PASS*)
                    progress=READY
                    ;;
                *)
                    progress=PENDING
                    all_covered=0
                    ;;
            esac
            printf 'Domain=%s %s %s\n' "$name" "$progress" "${cumulative#* }" >>"$phase_dir/progress.log"
        done <"$OUT_DIR/domains.list"
        if [ "$topology_changed" -eq 1 ] || [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ] ||
           [ "$all_covered" -eq 1 ] || [ "$MAX_SECONDS" -eq "$OBSERVE_SECONDS" ]; then
            break
        fi
        if [ "$sample_number" -ge "$sample_limit" ]; then
            log_info "Reached the bounded sample limit=$sample_limit, unresolved domains remain unvalidated"
            break
        fi
        wait_seconds="$POLL_SECONDS"
    fi
    if [ "$MAX_SECONDS" -gt "$OBSERVE_SECONDS" ]; then
        observation_now=$(get_monotonic_seconds) || test_result_finish FAIL "Cannot read observation clock"
        if [ "$observation_now" -lt "$observation_started" ]; then
            test_result_finish FAIL "Observation clock regressed"
        fi
        remaining_seconds=$((observation_deadline - observation_now))
        if [ "$phase" = after ] && [ "$remaining_seconds" -le 0 ]; then
            log_info "Observation deadline reached after $sample_number samples, unresolved domains remain unvalidated"
            break
        fi
        if [ "$remaining_seconds" -lt "$wait_seconds" ]; then
            wait_seconds="$remaining_seconds"
        fi
        if [ "$wait_seconds" -lt 0 ]; then
            wait_seconds=0
        fi
    fi
    if [ "$phase" = after ]; then
        retained_phase="poll-$sample_number"
        mv "$phase_dir" "$OUT_DIR/$retained_phase" || test_result_finish FAIL "Cannot retain polling evidence"
        previous_dir="$OUT_DIR/$retained_phase"
        capture_phases="${capture_phases% after} $retained_phase"
    fi
    sleep "$wait_seconds" || test_result_finish FAIL "Domain observation interval was interrupted"
    phase=after
done
if ! kernel_genpd_activity_snapshot "$OUT_DIR/context-after" "$DOMAIN_ROOT" "$OUT_DIR/domains.list"; then
    log_warn "Cannot retain optional post-observation runtime-PM context, counter validation continues"
fi
# These snapshots are outside the sampling loop. They provide leads, not proof
# of which device or QoS request prevented a transition during the whole window.
for phase in before after; do
    log_file_with_label "Runtime-PM context $phase" "$OUT_DIR/context-$phase/context.log"
    log_file_with_label "Activity $phase uptime" "$OUT_DIR/context-$phase/uptime.log"
    log_file_with_label "Activity $phase loadavg" "$OUT_DIR/context-$phase/loadavg.log"
    log_file_with_label "Activity $phase processes" "$OUT_DIR/context-$phase/processes.log"
done
if kernel_cpu_activity_deltas "$OUT_DIR/context-before/stat.log" "$OUT_DIR/context-after/stat.log" >"$OUT_DIR/cpu-activity.tsv"; then
    log_info "CPU activity columns: CPU status scheduler_idle_percent idle_ticks total_ticks reason, context window includes settling and sampling overhead"
    log_file_with_label CPU-activity "$OUT_DIR/cpu-activity.tsv"
fi
for activity in interrupts softirqs; do
    if kernel_irq_activity_deltas "$OUT_DIR/context-before/$activity.log" "$OUT_DIR/context-after/$activity.log" >"$OUT_DIR/$activity-deltas.log"; then
        log_file_with_label "Activity $activity deltas" "$OUT_DIR/$activity-deltas.log"
    else
        log_warn "Cannot compare optional $activity snapshots, raw evidence=$OUT_DIR/context-before and context-after"
    fi
done
# Replay captured evidence even when topology changed or a counter was invalid.
for phase in $capture_phases; do
    log_file_with_label "$phase kernel scan" "$OUT_DIR/$phase/kernel-scan.log"
    log_file_with_label "$phase kernel classification" "$OUT_DIR/$phase/kernel-classification.log"
    index=0
    while IFS= read -r name; do
        index=$((index + 1))
        for attribute in total_idle_time read-start read-end idle_states devices sub_domains; do
            capture="$OUT_DIR/$phase/$index-$attribute.log"
            if [ -f "$capture" ]; then
                log_file_with_label "$phase domain=$name $attribute" "$capture"
            fi
        done
    done <"$OUT_DIR/domains.list"
    if [ -f "$OUT_DIR/$phase/progress.log" ]; then
        log_file_with_label "$phase cumulative residency" "$OUT_DIR/$phase/progress.log"
    fi
done
log_info "Completed $sample_number observation samples, retained evidence=$OUT_DIR"
if [ "$topology_changed" -eq 1 ]; then
    test_result_record SKIP "CPU or power-domain topology changed during observation, rerun without competing hotplug or driver changes"
    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
        test_result_finish SKIP "A stable topology is required for residency comparison"
    fi
    test_result_finish
fi
index=0
: >"$OUT_DIR/no-residency.list"
while IFS= read -r name; do
    index=$((index + 1))
    if ! awk -v id="$index" '$1==id {found=1} END {exit !found}' "$OUT_DIR/after/totals.tsv"; then
        continue
    fi
    attachments_stable=1
    for attribute in devices sub_domains; do
        if ! cmp -s "$OUT_DIR/before/$index-$attribute.log" "$OUT_DIR/after/$index-$attribute.log"; then
            attachments_stable=0
        fi
    done
    if [ "$attachments_stable" != 1 ]; then
        test_result_record SKIP "Domain=$name attachments changed, rerun on a stable topology"
        continue
    fi
    if ! kernel_genpd_state_deltas "$OUT_DIR/before/$index-idle_states.log" "$OUT_DIR/after/$index-idle_states.log" >"$OUT_DIR/$index-state-deltas.log"; then
        test_result_record FAIL "Domain=$name idle counters regressed or its state inventory changed"
        continue
    fi
    log_file_with_label "domain=$name state deltas" "$OUT_DIR/$index-state-deltas.log"
    # Optional kernel diagnostics describe the state after sampling, not a
    # synchronized residency measurement. Their absence must not gate coverage.
    for attribute in status idle_states_desc; do
        if [ -r "$DOMAIN_ROOT/$name/$attribute" ]; then
            capture="$OUT_DIR/$index-post-$attribute.log"
            if cp "$DOMAIN_ROOT/$name/$attribute" "$capture"; then
                log_file_with_label "post-sampling domain=$name $attribute" "$capture"
            else
                log_warn "Cannot retain optional $attribute for domain=$name, continuing counter validation"
            fi
        fi
    done
    verdict=$(kernel_genpd_residency_verdict "$index" "$OUT_DIR/before/totals.tsv" "$OUT_DIR/after/totals.tsv" "$MIN_PERCENT") ||
        verdict="FAIL Cannot compare retained domain counters"
    case "$verdict" in
        *" idle_delta_ms=0 "*)
            printf '%s\n' "$name" >>"$OUT_DIR/no-residency.list"
            ;;
    esac
    test_result_record "${verdict%% *}" "Domain=$name ${verdict#* }, no arbitrary deepest-state requirement"
done <"$OUT_DIR/domains.list"

if [ -s "$OUT_DIR/no-residency.list" ]; then
    log_file_with_label "Domains without observed residency" "$OUT_DIR/no-residency.list"
    log_warn "Zero residency is not proof of unsupported hardware or a firmware fault, compare state-entry/rejection deltas and attached devices above"
    log_info "Observation budget=$MAX_SECONDS seconds, compare context-before and context-after runtime-PM/QoS and CPU activity. Active attachments are investigation leads, not a proven cause"
    log_info "This invocation cannot distinguish an image policy from background activity without a controlled comparison, retain the exact build and repeat on a quiet target without changing test parameters"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_SKIP_COUNT" -gt 0 ]; then
    test_result_finish SKIP "Partial CPU power-domain validation, passed=$TEST_RESULT_PASS_COUNT skipped=$TEST_RESULT_SKIP_COUNT, see per-domain and kernel-health reasons above"
fi
test_result_finish
