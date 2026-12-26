#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Reboot_Consistency: phased reset suite. The arm phase records the
# FastRPC pass matrix (domain x PD, with subtest counts) and the DSP firmware
# identity, the target is rebooted (--phase trigger), and the verify phase in
# the next boot checks that the same matrix reproduces. Overlay build only.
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
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

SUITE_NAME="FastRPC_Reboot_Consistency"
TESTNAME="$SUITE_NAME"

PHASE="${PHASE:-auto}"
STATE_DIR="${STATE_DIR:-/var/tmp/$SUITE_NAME}"
CYCLES="${CYCLES:-3}"
BIN_DIR="${BIN_DIR:-/usr/bin}"
TIMEOUT="${TIMEOUT:-120}"
READY_TO="${READY_TO:-60}"
HEALTHCHECK_TIMEOUT="${HEALTHCHECK_TIMEOUT:-15}"
STATE_MAX_AGE="${STATE_MAX_AGE:-3600}"
REBOOT_CMD="${REBOOT_CMD:-}"
REBOOT_DELAY="${REBOOT_DELAY:-20}" # s between the trigger step returning and the reboot
FRRC_GRACE="${FRRC_GRACE:-120}" # s beyond REBOOT_DELAY that verify waits for a scheduled reboot
MAX_FIRST_SUCCESS="${MAX_FIRST_SUCCESS:-0}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [options]
  --phase arm|verify|trigger|auto
                      arm: record the baseline and mark a reboot as pending.
                      trigger: reboot the target when a reboot is pending.
                      verify: check the new boot against the baseline.
                      auto: verify when a fresh reboot is pending, else arm
                      (default: $PHASE)
  --state-dir DIR     Persistent state across reboots (default: $STATE_DIR)
  --cycles N          Reboot cycles, 1 to 100 (default: $CYCLES)
  --bin-dir DIR       Directory with fastrpc_test (default: $BIN_DIR)
  --timeout SEC       Timeout of each fastrpc_test run (default: $TIMEOUT)
  --ready-timeout SEC Wait for the domain set to settle (default: $READY_TO)
  --healthcheck-timeout SEC  fastrpc-healthcheck timeout (default: $HEALTHCHECK_TIMEOUT)
  --state-max-age SEC Age after which an unverified pending state is
                      discarded by --phase auto (default: $STATE_MAX_AGE)
  --reboot-delay SEC  Delay between the trigger step returning and the reboot,
                      0 to 3600 (default: $REBOOT_DELAY). A verify that runs
                      before the reboot waits for it, up to this delay + ${FRRC_GRACE}s
  --max-first-success SEC  KPI goal: FAIL when the first successful FastRPC
                      run of a boot comes later than SEC of uptime, 0 = report only
                      (default: $MAX_FIRST_SUCCESS)
  --result-name NAME  Testcase and result file name (default: $SUITE_NAME)
Standalone: run "--phase arm", then "--phase trigger", and after the boot
"--phase verify" (or just "--phase auto" each time) until the verdict of the
last cycle. Needs root and the Config 2/overlay FastRPC image.
USAGE
}

ARG_ERROR=""
require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) require_value "$1" $# || break; PHASE="$2"; shift 2 ;;
        --state-dir) require_value "$1" $# || break; STATE_DIR="$2"; shift 2 ;;
        --cycles) require_value "$1" $# || break; CYCLES="$2"; shift 2 ;;
        --bin-dir) require_value "$1" $# || break; BIN_DIR="$2"; shift 2 ;;
        --timeout) require_value "$1" $# || break; TIMEOUT="$2"; shift 2 ;;
        --ready-timeout) require_value "$1" $# || break; READY_TO="$2"; shift 2 ;;
        --healthcheck-timeout) require_value "$1" $# || break; HEALTHCHECK_TIMEOUT="$2"; shift 2 ;;
        --state-max-age) require_value "$1" $# || break; STATE_MAX_AGE="$2"; shift 2 ;;
        --reboot-delay) require_value "$1" $# || break; REBOOT_DELAY="$2"; shift 2 ;;
        --max-first-success) require_value "$1" $# || break; MAX_FIRST_SUCCESS="$2"; shift 2 ;;
        --result-name) require_value "$1" $# || break; TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

# --- helpers --------------------------------------------------------------

frrc_boot_id() {
    if [ -r /proc/sys/kernel/random/boot_id ]; then
        tr -d '\n' </proc/sys/kernel/random/boot_id
    else
        printf 'unknown'
    fi
}

# frrc_state_get KEY: print the value of KEY from the state file
frrc_state_get() {
    [ -r "$STATE_DIR/state.env" ] || return 0
    sed -n "s/^$1=//p" "$STATE_DIR/state.env" | tail -n 1
}

# frrc_state_write CYCLES_DONE PENDING STATUS
frrc_state_write() {
    frrc_tmp="$STATE_DIR/state.env.tmp"
    {
        printf 'cycles_total=%s\n' "$CYCLES"
        printf 'cycles_done=%s\n' "$1"
        printf 'pending=%s\n' "$2"
        printf 'status=%s\n' "$3"
        printf 'boot_id=%s\n' "$(frrc_boot_id)"
        printf 'epoch=%s\n' "$(date +%s)"
    } >"$frrc_tmp" || return 1
    mv -f "$frrc_tmp" "$STATE_DIR/state.env"
}

# frrc_valid_count NAME VALUE MIN MAX
frrc_valid_count() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*) return 1 ;;
    esac
    [ "${#2}" -le 6 ] || return 1
    [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]
}

# frrc_reboot: request an orderly reboot, never returns success silently
frrc_reboot() {
    sync
    if [ -n "$REBOOT_CMD" ]; then
        # shellcheck disable=SC2086
        $REBOOT_CMD
    elif command -v systemctl >/dev/null 2>&1; then
        systemctl reboot || reboot || shutdown -r now
    else
        reboot || shutdown -r now
    fi
}

# frrc_identity OUT: DSP firmware identity of this boot, sorted. remoteproc
# names and firmware names, plus the socinfo image versions when exposed.
frrc_identity() {
    {
        for frrc_rp in /sys/class/remoteproc/remoteproc*; do
            [ -d "$frrc_rp" ] || continue
            frrc_n=$(cat "$frrc_rp/name" 2>/dev/null)
            frrc_f=$(cat "$frrc_rp/firmware" 2>/dev/null)
            printf 'rproc|%s|%s\n' "$frrc_n" "$frrc_f"
        done
        for frrc_si in /sys/kernel/debug/qcom_socinfo/*; do
            [ -d "$frrc_si" ] || continue
            printf 'socinfo|%s|%s|%s|%s\n' "${frrc_si##*/}" \
                "$(cat "$frrc_si/name" 2>/dev/null)" \
                "$(cat "$frrc_si/variant" 2>/dev/null)" \
                "$(cat "$frrc_si/oem" 2>/dev/null)"
        done
    } | sort >"$1"
}

# frrc_discover: runnable domain IDs, one per line, numeric only
frrc_discover() {
    resolve_domains_to_test 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -n
}

# frrc_settled_domains OUT: wait until two consecutive discoveries agree (and,
# when EXPECT_FILE is set, hold every expected domain), bounded by READY_TO
frrc_settled_domains() {
    frrc_start=$(get_monotonic_seconds)
    frrc_prev="-"
    while :; do
        frrc_cur=$(frrc_discover | tr '\n' ' ')
        frrc_ok=0
        if [ -n "$frrc_cur" ] && [ "$frrc_cur" = "$frrc_prev" ]; then
            frrc_ok=1
        fi
        if [ "$frrc_ok" -eq 1 ] && [ -n "${EXPECT_FILE:-}" ]; then
            for frrc_e in $(cut -d'|' -f1 "$EXPECT_FILE" | sort -un | tr '\n' ' '); do
                case " $frrc_cur " in
                    *" $frrc_e "*) ;;
                    *) frrc_ok=0 ;;
                esac
            done
        fi
        if [ "$frrc_ok" -eq 1 ]; then
            break
        fi
        if [ $(($(get_monotonic_seconds) - frrc_start)) -ge "$READY_TO" ]; then
            break
        fi
        frrc_prev="$frrc_cur"
        sleep 3
    done
    printf '%s\n' "$frrc_cur" | tr ' ' '\n' | grep -E '^[0-9]+$' >"$1"
    return 0
}

# frrc_measure DIR MATRIX: run fastrpc_test on every runnable domain x PD.
# MATRIX lines: domain_id|pd|status|total|passed|failed|skipped
frrc_measure() {
    frrc_dir="$1"
    frrc_out="$2"
    : >"$frrc_out"
    FRRC_FIRST_OK_UP=""
    frrc_settled_domains "$frrc_dir/domains.txt"
    log_info "Runnable domains: $(tr '\n' ' ' <"$frrc_dir/domains.txt")"
    for frrc_d in $(tr '\n' ' ' <"$frrc_dir/domains.txt"); do
        if ! fastrpc_domain_ready "$frrc_d"; then
            printf '%s|-|NOTREADY|0|0|0|0\n' "$frrc_d" >>"$frrc_out"
            continue
        fi
        frrc_pds=$(effective_pds_for_domain "$frrc_d")
        for frrc_pd in $frrc_pds; do
            frrc_log="$frrc_dir/fastrpc_test-d${frrc_d}-U${frrc_pd}.log"
            if fastrpc_run_transaction "$BIN_DIR" "$TIMEOUT" "$frrc_log" -d "$frrc_d" -t linux -U "$frrc_pd"; then
                frrc_st=PASS
            else
                frrc_st="FAIL"
            fi
            frrc_cnt=$(extract_test_summary_counts "$frrc_log")
            printf '%s|%s|%s|%s\n' "$frrc_d" "$frrc_pd" "$frrc_st" \
                "$(printf '%s' "$frrc_cnt" | tr ':' '|')" >>"$frrc_out"
            log_info "[FASTRPC-MATRIX] domain=$(domain_to_name "$frrc_d") pd=$frrc_pd status=$frrc_st rc=$FASTRPC_TRANSACTION_RC counts(total:passed:failed:skipped)=$frrc_cnt"
            if [ "$frrc_st" = PASS ] && [ -z "$FRRC_FIRST_OK_UP" ]; then
                FRRC_FIRST_OK_UP=$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)
            fi
            if [ "$frrc_st" != PASS ]; then
                log_file_with_label_escaped FASTRPC "$frrc_log" 60
            fi
        done
    done
}

# frrc_unavail MSG: a prerequisite is missing. SKIP in the arm phase. In the
# verify phase the baseline proved it present, so it is a regression: FAIL,
# and clear pending so no further reboot is triggered.
frrc_unavail() {
    if [ "$PHASE" = verify ]; then
        frrc_state_write "$done_before" 0 "failed-cycle-$cycle" || true
        test_result_finish FAIL "Cycle $cycle/$CYCLES: present at arm, absent after the reboot: $1"
    fi
    test_result_finish SKIP "$1"
}

# frrc_prepare: runtime layout, healthcheck capability. Finishes SKIP when
# the FastRPC prerequisites are absent.
frrc_prepare() {
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        frrc_unavail "Not root, FastRPC needs root access to the device nodes"
    fi
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr cut date mkdir cat; then
        test_result_finish SKIP "Image lacks the basic shell tools this suite needs"
    fi
    if [ ! -x "$BIN_DIR/fastrpc_test" ]; then
        frrc_unavail "fastrpc_test is unavailable, expected $BIN_DIR/fastrpc_test"
    fi
    # shellcheck disable=SC2034 # consumed by fastrpc_validate_runtime_artifacts
    RUN_BIN="$BIN_DIR/fastrpc_test"
    fastrpc_setup_runtime_layout >/dev/null
    FASTRPC_HEALTHCHECK_TSV=""
    frrc_hc="$OUT_DIR/fastrpc_healthcheck.log"
    fastrpc_capture_healthcheck "$frrc_hc" "$HEALTHCHECK_TIMEOUT"
    case $? in
        0)
            if fastrpc_parse_healthcheck "$frrc_hc" "$OUT_DIR/fastrpc_healthcheck.tsv"; then
                # shellcheck disable=SC2034 # consumed by lib_fastrpc.sh
                FASTRPC_HEALTHCHECK_TSV="$OUT_DIR/fastrpc_healthcheck.tsv"
                fastrpc_setup_runtime_layout >/dev/null
                log_info "Capability source: fastrpc-healthcheck"
            else
                log_warn "fastrpc-healthcheck output is malformed ($FASTRPC_HEALTHCHECK_PARSE_ERROR), using remoteproc and endpoint discovery"
            fi
            ;;
        2)
            log_info "Capability source: remoteproc and endpoint discovery (no fastrpc-healthcheck)"
            ;;
        *)
            log_warn "fastrpc-healthcheck failed, using remoteproc and endpoint discovery"
            ;;
    esac
    if ! fastrpc_validate_runtime_artifacts; then
        frrc_unavail "FastRPC runtime artifacts are incomplete: $FASTRPC_ARTIFACT_ERROR"
    fi
    # shellcheck disable=SC2034 # consumed by lib_fastrpc.sh
    DOMAIN_MODE="all-supported"
    # shellcheck disable=SC2034 # consumed by lib_fastrpc.sh
    PD_MODE="both"
    UNSIGNED_PD_FLAG=0
    CLI_DOMAIN=""
    CLI_DOMAIN_NAME=""
    export CLI_DOMAIN CLI_DOMAIN_NAME UNSIGNED_PD_FLAG
}

frrc_show_matrix() {
    log_info "matrix (domain|pd|status|total|passed|failed|skipped) $1:"
    sed 's/^/    /' "$2"
}

# --- trigger phase: no result file, only the reboot ---------------------------
if [ -z "$ARG_ERROR" ] && [ "$PHASE" = trigger ]; then
    if [ "$(frrc_state_get pending)" != 1 ]; then
        log_info "No reboot is pending in $STATE_DIR, not rebooting"
        exit 0
    fi
    if ! frrc_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600; then
        log_error "--reboot-delay must be a decimal between 0 and 3600, got '$REBOOT_DELAY'"
        exit 1
    fi
    frrc_state_write "$(frrc_state_get cycles_done)" 1 "$(frrc_state_get status)" || exit 1
    # triggered=EPOCH tells a verify that runs before the reboot to wait for it
    printf 'triggered=%s\n' "$(date +%s)" >>"$STATE_DIR/state.env" || exit 1
    log_info "Rebooting the target, boot_id=$(frrc_boot_id) cycle=$(frrc_state_get cycles_done)/$(frrc_state_get cycles_total)"
    # Schedule the reboot in the background and return, so the test action
    # ends normally and the job's next (login) boot action waits for the
    # target. A foreground reboot left a single-definition job hanging until
    # the lava-test-shell timeout. The reboot outcome goes to reboot.log in
    # the state dir, which a verify that still sees the old boot prints.
    log_info "Reboot scheduled in ${REBOOT_DELAY}s (background), log $STATE_DIR/reboot.log"
    : >"$STATE_DIR/reboot.log"
    (
        trap '' HUP
        sleep "$REBOOT_DELAY"
        printf 'reboot requested at %s\n' "$(date +%s)"
        if frrc_reboot; then
            printf 'reboot command returned 0\n'
        else
            printf 'reboot command FAILED rc=%s\n' "$?"
        fi
    ) </dev/null >>"$STATE_DIR/reboot.log" 2>&1 &
    exit 0
fi

if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME"
    exit 1
fi
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "------------------- Starting $TESTNAME Testcase ----------------------------"
if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
case "$PHASE" in
    arm|verify|auto) ;;
    *) test_result_finish FAIL "Unsupported --phase $PHASE, use arm, verify, trigger or auto" ;;
esac
frrc_valid_count --cycles "$CYCLES" 1 100 || test_result_finish FAIL "--cycles must be a decimal between 1 and 100"
frrc_valid_count --timeout "$TIMEOUT" 1 86400 || test_result_finish FAIL "--timeout must be a decimal between 1 and 86400"
frrc_valid_count --ready-timeout "$READY_TO" 0 3600 || test_result_finish FAIL "--ready-timeout must be a decimal between 0 and 3600"
frrc_valid_count --healthcheck-timeout "$HEALTHCHECK_TIMEOUT" 1 3600 || test_result_finish FAIL "--healthcheck-timeout must be a decimal between 1 and 3600"
frrc_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600 || test_result_finish FAIL "--reboot-delay must be a decimal between 0 and 3600"
frrc_valid_count --max-first-success "$MAX_FIRST_SUCCESS" 0 86400 || test_result_finish FAIL "--max-first-success must be a decimal between 0 and 86400"
frrc_valid_count --state-max-age "$STATE_MAX_AGE" 1 31536000 || test_result_finish FAIL "--state-max-age must be a decimal between 1 and 31536000"
case "$STATE_DIR" in
    /*) ;;
    *) STATE_DIR="$(pwd)/$STATE_DIR" ;;
esac
mkdir -p "$STATE_DIR" || test_result_finish FAIL "Cannot create --state-dir $STATE_DIR"

# auto: verify a fresh pending reboot, otherwise start a new run
if [ "$PHASE" = auto ]; then
    PHASE=arm
    case "$(frrc_state_get status)" in
        failed-*|no-new-boot)
            st_epoch=$(frrc_state_get epoch)
            case "$st_epoch" in
                ''|*[!0-9]*) st_epoch=0 ;;
            esac
            if [ $(($(date +%s) - st_epoch)) -le "$STATE_MAX_AGE" ]; then
                test_result_finish SKIP "An earlier cycle ended with $(frrc_state_get status) in $STATE_DIR, not re-arming, use --phase arm to start again"
            fi
            ;;
    esac
    if [ "$(frrc_state_get pending)" = 1 ]; then
        st_epoch=$(frrc_state_get epoch)
        now=$(date +%s)
        case "$st_epoch" in
            ''|*[!0-9]*) st_epoch=0 ;;
        esac
        if [ $((now - st_epoch)) -le "$STATE_MAX_AGE" ]; then
            PHASE=verify
        else
            log_warn "Discarding a pending state older than ${STATE_MAX_AGE}s, arming a new run"
        fi
    fi
fi
log_info "Tunables: PHASE=$PHASE STATE_DIR=$STATE_DIR CYCLES=$CYCLES BIN_DIR=$BIN_DIR TIMEOUT=$TIMEOUT READY_TO=$READY_TO boot_id=$(frrc_boot_id)"

OUT_DIR=$(test_create_run_directory "$(pwd)/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under $(pwd)/results"

# --- arm ------------------------------------------------------------------------
if [ "$PHASE" = arm ]; then
    rm -f "$STATE_DIR/kpi.tsv" "$STATE_DIR/baseline.matrix" "$STATE_DIR/baseline.identity" "$STATE_DIR/state.env"
    frrc_prepare
    frrc_measure "$OUT_DIR" "$STATE_DIR/baseline.matrix"
    frrc_identity "$STATE_DIR/baseline.identity"
    frrc_show_matrix "baseline" "$STATE_DIR/baseline.matrix"
    log_file_with_label IDENTITY "$STATE_DIR/baseline.identity" 40
    if [ ! -s "$STATE_DIR/baseline.matrix" ]; then
        test_result_finish SKIP "No runnable FastRPC domain with a supported PD was found, nothing to compare after a reboot"
    fi
    if grep -v '|PASS|' "$STATE_DIR/baseline.matrix" >"$OUT_DIR/baseline-failures.txt"; then
        log_file_with_label BASELINE-FAILURES "$OUT_DIR/baseline-failures.txt"
        test_result_finish FAIL "The baseline already has failing domain/PD combinations, a reboot comparison needs an all-passing baseline"
    fi
    if awk -F'|' '$4 + 0 == 0 { bad = 1 } END { exit !bad }' "$STATE_DIR/baseline.matrix"; then
        log_warn "fastrpc_test printed no subtest summary for some runs, their counts compare as 0"
    fi
    frrc_state_write 0 1 armed || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
    test_result_finish PASS "Armed: $(wc -l <"$STATE_DIR/baseline.matrix" | tr -d ' ') domain/PD combinations pass, $CYCLES reboot cycle(s) to verify, run --phase trigger now"
fi

# --- verify ---------------------------------------------------------------------
if [ ! -s "$STATE_DIR/baseline.matrix" ] || [ -z "$(frrc_state_get cycles_total)" ]; then
    test_result_finish SKIP "No armed baseline in $STATE_DIR, the arm phase did not run"
fi
if [ "$(frrc_state_get pending)" != 1 ]; then
    test_result_finish SKIP "No reboot is pending in $STATE_DIR (status $(frrc_state_get status)), run --phase arm to start again"
fi
CYCLES=$(frrc_state_get cycles_total)
done_before=$(frrc_state_get cycles_done)
cycle=$((done_before + 1))
old_boot=$(frrc_state_get boot_id)
new_boot=$(frrc_boot_id)
log_info "Verify cycle $cycle/$CYCLES: previous boot_id=$old_boot current boot_id=$new_boot"

if [ "$old_boot" = "$new_boot" ]; then
    # A reboot scheduled by the trigger step may not have happened yet: wait
    # for it instead of judging the old boot.
    trig=$(frrc_state_get triggered)
    case "$trig" in
        ''|*[!0-9]*) trig="" ;;
    esac
    if [ -n "$trig" ]; then
        deadline=$((trig + REBOOT_DELAY + FRRC_GRACE))
        log_info "Reboot not yet happened (boot_id unchanged), waiting until epoch $deadline (triggered $trig, delay ${REBOOT_DELAY}s + grace ${FRRC_GRACE}s)"
        while [ "$(date +%s)" -lt "$deadline" ] && [ "$(frrc_boot_id)" = "$old_boot" ]; do
            sleep 2
        done
        new_boot=$(frrc_boot_id)
        if [ "$old_boot" = "$new_boot" ]; then
            log_file_with_label REBOOT-LOG "$STATE_DIR/reboot.log" 20
        fi
    fi
fi
if [ "$old_boot" = "$new_boot" ]; then
    frrc_state_write "$done_before" 1 "no-new-boot" || true
    test_result_finish FAIL "Cycle $cycle/$CYCLES: boot_id $new_boot did not change, the target did not reboot"
fi

frrc_fail() {
    frrc_state_write "$done_before" 0 "failed-cycle-$cycle" || true
    test_result_record FAIL "$1"
}

# the kernel log of this boot, then the fault gate
dmesg >"$OUT_DIR/dmesg-boot.log" 2>&1 || true
frrc_prepare
EXPECT_FILE="$STATE_DIR/baseline.matrix"
frrc_measure "$OUT_DIR" "$OUT_DIR/current.matrix"
frrc_identity "$OUT_DIR/current.identity"
frrc_show_matrix "after reboot $cycle/$CYCLES" "$OUT_DIR/current.matrix"
log_info "baseline matrix:"
sed 's/^/    /' "$STATE_DIR/baseline.matrix"

vfail=0
# 1. same runnable-domain set
cut -d'|' -f1 "$STATE_DIR/baseline.matrix" | sort -un >"$OUT_DIR/base-domains.txt"
cut -d'|' -f1 "$OUT_DIR/current.matrix" | sort -un >"$OUT_DIR/cur-domains.txt"
for d in $(tr '\n' ' ' <"$OUT_DIR/base-domains.txt"); do
    if ! grep -qx "$d" "$OUT_DIR/cur-domains.txt"; then
        frrc_fail "Cycle $cycle/$CYCLES: domain $(domain_to_name "$d") was runnable before the reboot and is not after it, waited ${READY_TO}s"
        vfail=1
    fi
done
for d in $(tr '\n' ' ' <"$OUT_DIR/cur-domains.txt"); do
    if ! grep -qx "$d" "$OUT_DIR/base-domains.txt"; then
        frrc_fail "Cycle $cycle/$CYCLES: domain $(domain_to_name "$d") is runnable after the reboot but was not in the baseline"
        vfail=1
    fi
done
# 2. same domain x PD matrix, all passing, same subtest counts
while IFS='|' read -r d pd _ total passed failed skipped; do
    cur=$(grep "^$d|$pd|" "$OUT_DIR/current.matrix" | head -n 1)
    if [ -z "$cur" ]; then
        frrc_fail "Cycle $cycle/$CYCLES: $(domain_to_name "$d") PD $pd was tested before the reboot and not after it"
        vfail=1
        continue
    fi
    IFS='|' read -r _ _ cst ctotal cpassed cfailed cskipped <<FRRC_ROW
$cur
FRRC_ROW
    if [ "$cst" != PASS ]; then
        frrc_fail "Cycle $cycle/$CYCLES: $(domain_to_name "$d") PD $pd passed before the reboot and is $cst after it (failed=$cfailed, see $OUT_DIR/fastrpc_test-d${d}-U${pd}.log)"
        vfail=1
    elif [ "$ctotal" != "$total" ] || [ "$cpassed" != "$passed" ] || [ "$cfailed" != "$failed" ] || [ "$cskipped" != "$skipped" ]; then
        frrc_fail "Cycle $cycle/$CYCLES: $(domain_to_name "$d") PD $pd subtest counts changed: before total=$total passed=$passed failed=$failed skipped=$skipped, after total=$ctotal passed=$cpassed failed=$cfailed skipped=$cskipped"
        vfail=1
    else
        test_result_record PASS "Cycle $cycle/$CYCLES: $(domain_to_name "$d") PD $pd reproduces the baseline (total=$total passed=$passed)"
    fi
done <"$STATE_DIR/baseline.matrix"
# 3. same firmware identity
if ! diff "$STATE_DIR/baseline.identity" "$OUT_DIR/current.identity" >"$OUT_DIR/identity.diff" 2>&1; then
    log_file_with_label IDENTITY-DIFF "$OUT_DIR/identity.diff" 40
    frrc_fail "Cycle $cycle/$CYCLES: DSP firmware identity changed across the reboot (remoteproc firmware or socinfo image versions), diff above and in $OUT_DIR/identity.diff"
    vfail=1
else
    test_result_record PASS "Cycle $cycle/$CYCLES: DSP firmware identity is unchanged ($(wc -l <"$STATE_DIR/baseline.identity" | tr -d ' ') entries)"
fi
# 3b. KPI: uptime at the first successful FastRPC run of this boot. This is an
# upper bound on boot-to-FastRPC time, it includes the login and test start.
case "$FRRC_FIRST_OK_UP" in
    ''|*[!0-9]*)
        log_info "[FASTRPC-KPI] cycle=$cycle first_success_uptime=none (no passing run)"
        ;;
    *)
        printf '%s\t%s\n' "$cycle" "$FRRC_FIRST_OK_UP" >>"$STATE_DIR/kpi.tsv"
        log_info "[FASTRPC-KPI] cycle=$cycle first_success_uptime=${FRRC_FIRST_OK_UP}s goal=${MAX_FIRST_SUCCESS}s (0 = none)"
        if [ "$MAX_FIRST_SUCCESS" -gt 0 ] && [ "$FRRC_FIRST_OK_UP" -gt "$MAX_FIRST_SUCCESS" ]; then
            frrc_fail "Cycle $cycle/$CYCLES: first successful FastRPC run at ${FRRC_FIRST_OK_UP}s of uptime, later than the ${MAX_FIRST_SUCCESS}s goal"
            vfail=1
        fi
        ;;
esac
# 4. kernel faults of the FastRPC and DSP paths in this boot
dmesg >"$OUT_DIR/dmesg-after.log" 2>&1 || true
kernel_fault_report "$OUT_DIR/dmesg-after.log" 'fastrpc|remoteproc|qcom_q6v5|qcom_pas|adsp|cdsp|rpmsg|qcom_apr|apr_bus' "$OUT_DIR" "the FastRPC reboot cycle $cycle"
case $? in
    0)
        frrc_fail "Cycle $cycle/$CYCLES: kernel faults on the FastRPC or DSP paths in the new boot, see the KERNEL-FAULT block above"
        vfail=1
        ;;
    1)
        test_result_record PASS "Cycle $cycle/$CYCLES: no FastRPC or DSP kernel fault in the new boot"
        ;;
    *)
        frrc_fail "Cycle $cycle/$CYCLES: the kernel log of the new boot is unreadable, no fault verdict possible"
        vfail=1
        ;;
esac

if [ "$vfail" -ne 0 ]; then
    test_result_finish FAIL "Cycle $cycle/$CYCLES did not reproduce the baseline"
fi
if [ "$cycle" -lt "$CYCLES" ]; then
    frrc_state_write "$cycle" 1 "verified-$cycle" || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
    test_result_finish PASS "Cycle $cycle/$CYCLES reproduces the baseline, run --phase trigger for the next reboot"
fi
if [ -s "$STATE_DIR/kpi.tsv" ]; then
    sort -k2,2n "$STATE_DIR/kpi.tsv" | awk -F'\t' '{ v[NR] = $2 } END {
        printf "[FASTRPC-KPI] first_success_uptime_s samples=%d min=%d median=%d max=%d\n", NR, v[1], v[int((NR + 1) / 2)], v[NR] }'
    cp "$STATE_DIR/kpi.tsv" "$OUT_DIR/kpi.tsv"
    log_file_with_label KPI-TABLE "$OUT_DIR/kpi.tsv" 100
fi
frrc_state_write "$cycle" 0 "done" || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
test_result_finish PASS "All $CYCLES reboot cycles reproduced the baseline matrix and firmware identity"
