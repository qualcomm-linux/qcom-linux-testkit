#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Destructive reset suite: an OSTree deployment that fails its boot health
# check must be abandoned by the boot loader on its own. systemd-boot counts
# the boots of an entry ostree writes with sysroot.boot-counting-tries
# (ostree-<n>+<tries>.conf); systemd-bless-boot marks a boot good only once
# boot-complete.target is reached; when the tries are used up the entry is
# bad and systemd-boot boots the older deployment.
#   arm       deploy the booted commit again as a new default deployment
#             ("ostree admin deploy --retain", no bundle needed), install a
#             unit that boot-complete.target requires and that always fails
#             into the new deployment's /etc only, then reboot
#   verify    (each later boot) on the new deployment: the boot was counted
#             (LoaderBootCountPath), the entry counts down by one, the check
#             failed, boot-complete.target was not reached, the entry is not
#             blessed; reboot. On the first boot of the original deployment:
#             it came after exactly <tries> unhealthy boots, the new entry is
#             bad (+0-<tries>), the original entry is blessed; undeploy the
#             new deployment. Later verifies confirm the original stays booted.
# The job provides REBOOT_CYCLES resets after arm (testkit.reboot.cycles);
# it must be at least <tries> + 1. Every failure path makes the original
# deployment the default again and removes the failing check.

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Boot_Assessment_Fallback_Validation"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
PHASE=arm
STATE_DIR="$SCRIPT_DIR/state"
DELAY=15
FALLBACK_REBOOT=0
TIMEOUT_S=900
SETTLE_S=180
CYCLES=4
UNIT=testkit-boot-assessment-fail.service
# Overridable for the host fixture test only.
SYSROOT_DIR="${OSTREE_SYSROOT_DIR:-/sysroot}"
ETC_DIR="${OSTREE_ETC_DIR:-/etc}"
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
export BOUNDED_TIMEOUT_POLL_INTERVAL=0.1

usage() {
    cat <<USAGE
Usage: $0 --phase arm|verify [--state-dir DIR] [--cycles N] [--delay S]
          [--fallback-reboot 0|1] [--timeout S] [--settle S]
  --phase            arm deploys the unhealthy deployment and reboots; each verify
                     checks one boot and reboots until the last one
  --state-dir        state shared by the phases, must survive a reboot (default $STATE_DIR)
  --cycles           resets the job provides after arm (testkit.reboot.cycles),
                     at least sysroot.boot-counting-tries + 1 (default $CYCLES)
  --delay            seconds between the phase result and its reboot (default $DELAY)
  --fallback-reboot  1 reboots after a phase that did not pass, so a job waiting
                     for the next boot continues (default $FALLBACK_REBOOT, the
                     LAVA YAML passes 1)
  --timeout          deadline in seconds for each deploy and undeploy (default $TIMEOUT_S)
  --settle           seconds a verify waits for the boot to finish starting units
                     (systemctl is-system-running --wait, default $SETTLE_S)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--cycles|--delay|--fallback-reboot|--timeout|--settle)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --cycles) CYCLES=$2 ;;
                --delay) DELAY=$2 ;;
                --fallback-reboot) FALLBACK_REBOOT=$2 ;;
                --timeout) TIMEOUT_S=$2 ;;
                --settle) SETTLE_S=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "usage requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

case "$PHASE" in
    arm|verify) ;;
    *) test_result_finish FAIL "--phase must be arm or verify, got '$PHASE'" ;;
esac
for v in "$CYCLES" "$TIMEOUT_S" "$SETTLE_S"; do
    case "$v" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--cycles, --timeout and --settle take positive integers, got '$v'" ;;
    esac
done
case "$DELAY" in
    ''|*[!0-9]*) test_result_finish FAIL "--delay must be an unsigned integer, got '$DELAY'" ;;
esac
case "$FALLBACK_REBOOT" in
    0|1) ;;
    *) test_result_finish FAIL "--fallback-reboot must be 0 or 1, got '$FALLBACK_REBOOT'" ;;
esac
[ -n "$STATE_DIR" ] || test_result_finish FAIL "--state-dir is empty"
STATE="$STATE_DIR/ostree-boot-assessment"
STEP=$PHASE
LAST=0
UNDEPLOY_NEW=0
REBOOT_PENDING=0
NO_REBOOT=0

st() { ostree_state_get "$STATE" "$1"; }

restore() {
    rr=0
    if [ "$UNDEPLOY_NEW" -eq 1 ]; then
        UNDEPLOY_NEW=0
        if ! ostree_undeploy_recorded "$STATE" "$RESULTS_DIR" "restore-$STEP" staged_csum "$TIMEOUT_S"; then
            rr=1
        fi
    fi
    return "$rr"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=restore

# phase_end <PASS|FAIL|SKIP|""> <message>: restore, reboot unless this is the
# last phase (or another component owns the next boot), publish.
phase_end() {
    pe_status=$1
    if ! restore; then
        test_result_record FAIL "removing the unhealthy deployment failed"
        pe_status=FAIL
    fi
    pe_reboot=0
    if [ "$NO_REBOOT" -eq 1 ]; then
        log_warn "not rebooting: a pending or staged deployment of another component would boot"
    elif [ "$LAST" -eq 0 ] && { [ "$REBOOT_PENDING" -eq 1 ] || [ "$FALLBACK_REBOOT" -eq 1 ]; }; then
        pe_reboot=1
    fi
    ostree_phase_finish "$STATE" "$STEP" "$pe_status" "$2" "$pe_reboot" "$DELAY" "$RESULTS_DIR/reboot_$STEP.log"
}

# boot_evidence <label>: the boot loader's view of this boot, for the console.
boot_evidence() {
    log_info "[$1] LoaderInfo='$(ostree_loader_var LoaderInfo)' LoaderEntrySelected='$(ostree_loader_var LoaderEntrySelected)' LoaderEntryDefault='$(ostree_loader_var LoaderEntryDefault)' LoaderBootCountPath='$(ostree_loader_var LoaderBootCountPath)'"
    log_info "[$1] entries in $OSTREE_BOOT_ENTRIES: $(entry_names)"
    for be_conf in /boot/loader/loader.conf /boot/efi/loader/loader.conf; do
        [ -r "$be_conf" ] && sed "s|^|  | $be_conf: |" "$be_conf"
    done
    if command -v bootctl >/dev/null 2>&1; then
        run_with_bounded_timeout 30 bootctl list --no-pager >"$RESULTS_DIR/bootctl_$1.txt" 2>&1
        log_file_tail_with_label "BOOTCTL-LIST-$1" "$RESULTS_DIR/bootctl_$1.txt" 60
    fi
}

# entry_names: the boot entry file names, space separated.
entry_names() {
    for en_f in "$OSTREE_BOOT_ENTRIES"/*.conf; do
        [ -f "$en_f" ] && printf '%s ' "${en_f##*/}"
    done
}

# unit_state <unit>: "ActiveState/Result" of a systemd unit.
unit_state() {
    us_a=$(systemctl show -p ActiveState --value "$1" 2>/dev/null)
    us_r=$(systemctl show -p Result --value "$1" 2>/dev/null)
    printf '%s/%s\n' "${us_a:-unknown}" "${us_r:-none}"
}

# settle: wait until systemd finished the boot transaction, so whether
# boot-complete.target was reached and the entry blessed is final.
settle() {
    run_with_bounded_timeout "$SETTLE_S" systemctl is-system-running --wait >"$RESULTS_DIR/running_$STEP.txt" 2>&1
    SYSTEM_STATE=$(tail -n 1 "$RESULTS_DIR/running_$STEP.txt")
    log_info "systemctl is-system-running --wait: '$SYSTEM_STATE' (bounded ${SETTLE_S}s, expired $BOUNDED_TIMEOUT_EXPIRED)"
    systemctl --failed --no-legend --no-pager 2>&1 | sed 's/^/  | failed unit: /'
}

# abort_to_original <reason>: the unhealthy deployment is booted and the test
# cannot go on: remove the failing check from this /etc and make the original
# deployment the default, so the next boot returns to it.
abort_to_original() {
    rm -f "$ETC_DIR/systemd/system/boot-complete.target.requires/$UNIT" "$ETC_DIR/systemd/system/$UNIT"
    ab_idx=$(ostree_deployment_index "$RESULTS_DIR/status_$STEP.txt" "$ORIG_ID")
    if [ -n "$ab_idx" ] && [ "$ab_idx" != 0 ]; then
        ostree_run "$RESULTS_DIR/set_default_$STEP.txt" "$TIMEOUT_S" admin set-default "$ab_idx" ||
            test_result_record FAIL "ostree admin set-default $ab_idx (original $ORIG_ID) exited $OSTREE_RC"
    fi
    [ -n "$(st aborted)" ] || ostree_state_set "$STATE" aborted "$1"
    test_result_record FAIL "$1"
    REBOOT_PENDING=1
    phase_end FAIL "$1; the original deployment $ORIG_ID is the default again"
}

log_info "Starting $TEST_NAME phase $PHASE"
log_info "Host: $(uname -a 2>/dev/null)"
log_info "state_dir=$STATE_DIR cycles=$CYCLES delay=${DELAY}s fallback_reboot=$FALLBACK_REBOOT timeout=${TIMEOUT_S}s settle=${SETTLE_S}s"
if [ "$PHASE" = arm ]; then
    rm -rf "$STATE" "$RESULTS_DIR"
fi
if ! mkdir -p "$RESULTS_DIR" "$STATE"; then
    test_result_finish FAIL "cannot create $RESULTS_DIR or the state directory $STATE"
fi
if [ "$PHASE" = verify ]; then
    N=$(st verify_n)
    N=$(( ${N:-0} + 1 ))
    ostree_state_set "$STATE" verify_n "$N"
    STEP="verify$N"
    [ "$N" -ge "$CYCLES" ] && LAST=1
fi
BOOT_ID=$(ostree_boot_id)
log_info "phase $PHASE runs step $STEP (last=$LAST), boot_id $BOOT_ID"

if ! ostree_prereq; then
    if [ ! -e "$OSTREE_BOOTED_FILE" ]; then
        phase_end SKIP "not an OSTree-booted system: $OSTREE_BOOTED_FILE is absent (only qcom-distro-catchall images boot OSTree)"
    fi
    phase_end SKIP "ostree command '$OSTREE_CMD' not found in PATH"
fi
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    phase_end FAIL "ostree admin deploy, set-default and undeploy need root"
fi
if ! command -v systemctl >/dev/null 2>&1; then
    phase_end SKIP "systemd boot assessment needs systemd: systemctl is not in PATH"
fi
log_info "ostree binary: $OSTREE_BIN, $("$OSTREE_BIN" --version 2>/dev/null | sed -n "s/^ *Version: *//p"), systemd $(systemctl --version 2>/dev/null | head -n 1)"
ostree_snapshot "$RESULTS_DIR" "$STEP"
if [ "$OSTREE_RC" -ne 0 ] || [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
    phase_end FAIL "ostree admin status exited $OSTREE_RC and lists $OSTREE_BOOTED_COUNT booted deployments, expected exit 0 and one"
fi

if [ "$PHASE" = arm ]; then
    boot_evidence arm
    if ostree_deployments_flagged "$RESULTS_DIR/deployments_arm.txt" 'pending|staged'; then
        NO_REBOOT=1
        phase_end SKIP "another component owns the deployment state: a pending or staged deployment exists, see DEPLOYMENTS-arm"
    fi
    LOADER=$(ostree_loader_var LoaderInfo)
    case "$LOADER" in
        *systemd-boot*) ;;
        *) phase_end SKIP "boot counting fallback is a systemd-boot feature; LoaderInfo is '${LOADER:-unset}' (OSTREE_BOOTLOADER is systemd-boot only in meta-updater sota_qcom.bbclass)" ;;
    esac
    BC_LOAD=$(systemctl show -p LoadState --value boot-complete.target 2>/dev/null)
    if [ "$BC_LOAD" != loaded ]; then
        phase_end FAIL "boot-complete.target is '${BC_LOAD:-unknown}': systemd cannot assess boots, so an unhealthy deployment is never abandoned"
    fi
    TRIES=$(ostree_boot_counting_tries)
    log_info "sysroot.boot-counting-tries=$TRIES"
    if [ "$TRIES" -eq 0 ]; then
        phase_end FAIL "sysroot.boot-counting-tries is not set in $OSTREE_REPO_DIR: new boot entries are not counted, so an unhealthy deployment cannot fall back (meta-updater sota_qcom.bbclass sets 3)"
    fi
    if [ "$CYCLES" -lt $((TRIES + 1)) ]; then
        phase_end FAIL "--cycles $CYCLES cannot cover $TRIES counted boots and the fallback boot: set REBOOT_CYCLES to at least $((TRIES + 1))"
    fi
    ORIG_ID="$OSTREE_BOOTED_ID"
    ORIG_OS="$OSTREE_BOOTED_OS"
    ORIG_CSUM="$OSTREE_BOOTED_CSUM"
    ORIG_IDS=$(ostree_deployment_ids "$RESULTS_DIR/deployments_arm.txt")
    ORIG_ENTRY=$(ostree_boot_entry_for "$(ostree_karg_path)")
    for kv in "orig_id=$ORIG_ID" "orig_os=$ORIG_OS" "orig_ids=$ORIG_IDS" "orig_version=$OSTREE_BOOTED_VERSION" \
              "orig_entry=$ORIG_ENTRY" "staged_csum=$ORIG_CSUM" "tries=$TRIES" "boot_arm=$BOOT_ID" "new_boots=0"; do
        ostree_state_set "$STATE" "${kv%%=*}" "${kv#*=}"
    done
    log_info "original deployment $ORIG_OS $ORIG_ID, entry '${ORIG_ENTRY:-<none>}', deployments: $ORIG_IDS"
    case "$(ostree_boot_entry_counter "$ORIG_ENTRY")" in
        blessed) test_result_record PASS "the original entry $ORIG_ENTRY is blessed, a valid fallback target" ;;
        '') log_warn "no boot entry carries ostree=$(ostree_karg_path)" ;;
        *) log_warn "the original entry $ORIG_ENTRY is still counting: it was never blessed" ;;
    esac
    BEFORE=$(entry_names)
    UNDEPLOY_NEW=1
    ostree_state_set "$STATE" deploy_started 1
    ostree_deploy_retain "$RESULTS_DIR" arm-deployed "$ORIG_OS" "$ORIG_CSUM" "$TIMEOUT_S" "$ORIG_IDS"
    DEPLOY_RC=$?
    NEW_ID="$OSTREE_NEW_ID"
    [ -n "$NEW_ID" ] && ostree_state_set "$STATE" new_id "$NEW_ID"
    if [ "$DEPLOY_RC" -ne 0 ]; then
        phase_end FAIL "$OSTREE_DEPLOY_REASON"
    fi
    test_result_record PASS "new default deployment $NEW_ID of the booted commit, original $ORIG_ID retained"
    log_info "entries before the deploy: $BEFORE"
    NEW_ENTRY=""
    for e in $(entry_names); do
        case "$e" in
            *"+$TRIES.conf"|*"+$TRIES-0.conf") NEW_ENTRY=$e; break ;;
        esac
    done
    log_info "entries after the deploy: $(entry_names)"
    if [ -z "$NEW_ENTRY" ]; then
        phase_end FAIL "no entry in $OSTREE_BOOT_ENTRIES carries the fresh counter +$TRIES after the deploy, systemd-boot will not count the new deployment's boots"
    fi
    ostree_state_set "$STATE" new_stem "${NEW_ENTRY%%+*}"
    test_result_record PASS "the new deployment's entry $NEW_ENTRY carries $TRIES boot-counting tries"
    NEW_ETC="$SYSROOT_DIR/ostree/deploy/$ORIG_OS/deploy/$NEW_ID/etc"
    if [ ! -d "$NEW_ETC/systemd/system" ]; then
        phase_end FAIL "the new deployment's /etc ($NEW_ETC/systemd/system) does not exist"
    fi
    if ! mkdir -p "$NEW_ETC/systemd/system/boot-complete.target.requires" ||
       ! cat >"$NEW_ETC/systemd/system/$UNIT" <<UNITFILE
[Unit]
Description=testkit: boot health check that always fails ($TEST_NAME)
Before=boot-complete.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo "$TEST_NAME: failing the boot-complete health check on purpose"; exit 1'

[Install]
RequiredBy=boot-complete.target
UNITFILE
    then
        phase_end FAIL "cannot install $UNIT into $NEW_ETC"
    fi
    if ! ln -sf "../$UNIT" "$NEW_ETC/systemd/system/boot-complete.target.requires/$UNIT"; then
        phase_end FAIL "cannot make $UNIT required by boot-complete.target in $NEW_ETC"
    fi
    log_info "installed $NEW_ETC/systemd/system/$UNIT, boot-complete.target.requires/$UNIT -> $(readlink "$NEW_ETC/systemd/system/boot-complete.target.requires/$UNIT")"
    log_file_with_label "HEALTH-CHECK-UNIT" "$NEW_ETC/systemd/system/$UNIT"
    if [ -e "$ETC_DIR/systemd/system/$UNIT" ]; then
        phase_end FAIL "$UNIT appeared in the booted /etc too; the original deployment would fail its boot as well"
    fi
    test_result_record PASS "failing health check $UNIT installed in the new deployment's /etc only (required by boot-complete.target)"
    UNDEPLOY_NEW=0
    REBOOT_PENDING=1
    phase_end PASS "deployed $NEW_ID with a failing health check as the default, rebooting in ${DELAY}s"
fi

# ---------------------------------------------------------------- verify
ORIG_ID=$(st orig_id)
NEW_ID=$(st new_id)
TRIES=$(st tries)
STEM=$(st new_stem)
NEW_BOOTS=$(st new_boots)
NEW_BOOTS=${NEW_BOOTS:-0}
PREV_BOOT=$(st boot_prev)
[ -n "$PREV_BOOT" ] || PREV_BOOT=$(st boot_arm)
ostree_state_set "$STATE" boot_prev "$BOOT_ID"
if [ "$(st arm_result)" = SKIP ]; then
    phase_end SKIP "the arm step skipped: $(st arm_reason)"
fi
if [ -z "$ORIG_ID" ] || [ -z "$STEM" ] || [ "$(st arm_result)" != PASS ]; then
    [ -n "$ORIG_ID" ] && [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ] && UNDEPLOY_NEW=1
    phase_end FAIL "the arm step did not pass ($(st arm_result): $(st arm_reason))"
fi
log_info "original $ORIG_ID, unhealthy $NEW_ID (entry ${STEM}*), tries $TRIES, unhealthy boots so far $NEW_BOOTS, previous boot $PREV_BOOT"
if [ "$PREV_BOOT" = "$BOOT_ID" ]; then
    [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ] && UNDEPLOY_NEW=1
    phase_end FAIL "the board did not reboot after the previous step (same boot_id $BOOT_ID)"
fi
settle
boot_evidence "$STEP"
ENTRY=$(ostree_boot_entry_by_stem "$STEM")
COUNTER=$(ostree_boot_entry_counter "$ENTRY")
COUNT_PATH=$(ostree_loader_var LoaderBootCountPath)
log_info "unhealthy entry now '${ENTRY:-<none>}' counter '$COUNTER'; $UNIT $(unit_state "$UNIT"); boot-complete.target $(unit_state boot-complete.target); systemd-bless-boot.service $(unit_state systemd-bless-boot.service)"

if [ "$OSTREE_BOOTED_ID" = "$NEW_ID" ]; then
    NEW_BOOTS=$((NEW_BOOTS + 1))
    ostree_state_set "$STATE" new_boots "$NEW_BOOTS"
    if [ -n "$(st fallback_boot)" ]; then
        abort_to_original "the unhealthy deployment $NEW_ID was booted again after systemd-boot had fallen back"
    fi
    if [ "$NEW_BOOTS" -gt "$TRIES" ]; then
        abort_to_original "systemd-boot booted the unhealthy entry $NEW_BOOTS times, more than its $TRIES tries"
    fi
    test_result_record PASS "unhealthy boot $NEW_BOOTS of $TRIES: the new deployment $NEW_ID is booted"
    if [ -n "$(st aborted)" ]; then
        abort_to_original "the original deployment was made the default after an earlier failure, but $NEW_ID booted again: $(st aborted)"
    fi
    case "$COUNT_PATH" in
        *"$STEM"*) test_result_record PASS "systemd-boot counted this boot (LoaderBootCountPath $COUNT_PATH)" ;;
        *) test_result_record FAIL "systemd-boot did not count this boot: LoaderBootCountPath is '${COUNT_PATH:-unset}'" ;;
    esac
    WANT="$((TRIES - NEW_BOOTS)) $NEW_BOOTS"
    case "$COUNTER" in
        blessed) abort_to_original "the unhealthy entry was blessed ($ENTRY): the failed required health check did not stop systemd-bless-boot" ;;
        "$WANT") test_result_record PASS "the entry counts down: $ENTRY (left done = $WANT)" ;;
        *) test_result_record FAIL "entry '${ENTRY:-<none>}' counter '$COUNTER', expected left done '$WANT' after $NEW_BOOTS counted boots" ;;
    esac
    case "$(unit_state "$UNIT")" in
        failed/*) test_result_record PASS "the health check $UNIT failed as installed" ;;
        *) test_result_record FAIL "the health check $UNIT is $(unit_state "$UNIT"), expected failed: the test did not make this boot unhealthy" ;;
    esac
    case "$(unit_state boot-complete.target)" in
        active/*) test_result_record FAIL "boot-complete.target is active although its required $UNIT failed" ;;
        *) test_result_record PASS "boot-complete.target was not reached ($(unit_state boot-complete.target))" ;;
    esac
    if [ "$LAST" -eq 1 ]; then
        abort_to_original "no fallback within $CYCLES boots: the unhealthy deployment is still booted"
    fi
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        abort_to_original "unhealthy boot $NEW_BOOTS was not assessed as expected"
    fi
    REBOOT_PENDING=1
    phase_end PASS "unhealthy boot $NEW_BOOTS of $TRIES assessed and not blessed, rebooting in ${DELAY}s"
fi

if [ "$OSTREE_BOOTED_ID" != "$ORIG_ID" ]; then
    phase_end FAIL "booted deployment $OSTREE_BOOTED_ID is neither the original $ORIG_ID nor the unhealthy $NEW_ID"
fi

# The original deployment is booted.
if [ -n "$(st fallback_boot)" ]; then
    test_result_record PASS "the original deployment $ORIG_ID stays booted after the fallback (boot $N)"
elif [ -n "$(st aborted)" ]; then
    test_result_record FAIL "an earlier step aborted the run: $(st aborted)"
else
    ostree_state_set "$STATE" fallback_boot "$N"
    if [ "$NEW_BOOTS" -eq 0 ]; then
        test_result_record FAIL "the first boot after the deploy booted the original deployment, not the new default $NEW_ID"
    elif [ "$NEW_BOOTS" -lt "$TRIES" ]; then
        test_result_record FAIL "systemd-boot fell back after $NEW_BOOTS unhealthy boots, before the $TRIES tries were used up"
    else
        test_result_record PASS "systemd-boot fell back to the original deployment $ORIG_ID by itself after $NEW_BOOTS unhealthy boots of $NEW_ID"
    fi
    case "$COUNTER" in
        "0 $TRIES") test_result_record PASS "the unhealthy entry is bad: $ENTRY" ;;
        *) test_result_record FAIL "the unhealthy entry is '${ENTRY:-<none>}' (counter '$COUNTER'), expected +0-$TRIES" ;;
    esac
    ORIG_ENTRY=$(ostree_boot_entry_for "$(ostree_karg_path)")
    case "$(ostree_boot_entry_counter "$ORIG_ENTRY")" in
        blessed) test_result_record PASS "the original entry $ORIG_ENTRY is blessed" ;;
        *) test_result_record FAIL "the original entry is '${ORIG_ENTRY:-<none>}', expected a blessed entry" ;;
    esac
    if [ "$OSTREE_BOOTED_VERSION" = "$(st orig_version)" ]; then
        test_result_record PASS "booted version '$OSTREE_BOOTED_VERSION' is the original one"
    else
        test_result_record FAIL "booted version '$OSTREE_BOOTED_VERSION', the original deployment had '$(st orig_version)'"
    fi
fi
if [ -e "$ETC_DIR/systemd/system/$UNIT" ]; then
    test_result_record FAIL "the failing health check is in the original deployment's /etc"
fi
if [ -n "$(ostree_deployment_index "$RESULTS_DIR/status_$STEP.txt" "$NEW_ID")" ]; then
    if ostree_undeploy_recorded "$STATE" "$RESULTS_DIR" "$STEP" staged_csum "$TIMEOUT_S"; then
        test_result_record PASS "the unhealthy deployment $NEW_ID is removed"
    else
        test_result_record FAIL "the unhealthy deployment $NEW_ID could not be removed"
    fi
    LEFT=$(ostree_deployment_ids "$RESULTS_DIR/deployments_$STEP-after.txt")
    if [ "$LEFT" = "$(st orig_ids)" ]; then
        test_result_record PASS "the deployment list is the original one: $LEFT"
    else
        test_result_record FAIL "deployments are '$LEFT', the arm phase had '$(st orig_ids)'"
    fi
fi
if [ "$LAST" -eq 1 ]; then
    i=1
    while [ "$i" -lt "$N" ]; do
        if [ "$(st "verify${i}_result")" = FAIL ]; then
            test_result_record FAIL "boot $i did not pass: $(st "verify${i}_reason")"
        fi
        i=$((i + 1))
    done
    if [ -z "$(st fallback_boot)" ] || [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        phase_end FAIL "the unhealthy deployment was not abandoned as required"
    fi
    rm -rf "$STATE"
    phase_end PASS "an unhealthy deployment was abandoned after $TRIES counted boots and the original deployment is booted"
fi
REBOOT_PENDING=1
if [ -n "$(st aborted)" ]; then
    phase_end FAIL "aborted earlier ($(st aborted)); the original deployment is booted (boot $N of $CYCLES), rebooting in ${DELAY}s"
fi
phase_end "" "the original deployment is booted (boot $N of $CYCLES), rebooting in ${DELAY}s"
