#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Destructive reset suite: deploy the published OSTree commit of this build
# as a new default deployment, reboot into it, roll back to the original
# deployment, reboot again, and remove the extra deployment. It runs as
# --phase arm, then --phase verify after each of the two reboots (the
# controller's testkit.reboot.cycles layout); the state in --state-dir picks
# the step:
#   arm     pull the commit into the system repository by checksum (no ref is
#           written), "ostree admin deploy --retain", check the new default
#           deployment, then reboot
#   rearm   (first verify) require the new deployment to be booted with the
#           commit's checksum and version, "ostree admin set-default
#           <original>", then reboot
#   verify  (second verify) require the original deployment to be booted
#           again, then "ostree admin undeploy" the extra deployment and
#           require the deployment list of the arm phase back
# Every phase restores what it can when it cannot continue: a deployment the
# next boot would not use is undeployed at once, so the board always ends on
# its original deployment.

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Commit_Deploy_Rollback"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
PHASE=arm
STATE_DIR="$SCRIPT_DIR/state"
BUNDLE=""
REF=""
DELAY=15
FALLBACK_REBOOT=0
TIMEOUT_S=900
CYCLES=2
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# Sub-second polls, so short ostree steps are not padded to whole seconds.
export BOUNDED_TIMEOUT_POLL_INTERVAL=0.1

usage() {
    cat <<USAGE
Usage: $0 --phase arm|verify [--state-dir DIR] [--bundle FILE] [--ref NAME]
          [--delay S] [--fallback-reboot 0|1] [--timeout S] [--cycles 2]
  --phase            arm deploys and reboots; the first verify checks the new
                     deployment, rolls back and reboots; the second verify checks
                     the rollback and cleans up
  --state-dir        state shared by the phases, must survive a reboot (default $STATE_DIR)
  --bundle           arm: <image>-<machine>.rootfs.ostreecommit.tar.zst of the same build
  --ref              arm: ref to deploy when the bundle holds several
  --delay            seconds between the phase result and its reboot (default $DELAY)
  --fallback-reboot  1 reboots after an arm or first verify that did not pass, so a
                     job waiting for the next boot continues (default $FALLBACK_REBOOT,
                     the LAVA YAML passes 1)
  --timeout          deadline in seconds for each unpack, pull, deploy and undeploy (default $TIMEOUT_S)
  --cycles           resets the job provides after arm (testkit.reboot.cycles), must be 2
Run --phase arm, log in again after the reboot and run --phase verify, then
after the next reboot run --phase verify again.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--bundle|--ref|--delay|--fallback-reboot|--timeout|--cycles)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --bundle) BUNDLE=$2 ;;
                --ref) REF=$2 ;;
                --delay) DELAY=$2 ;;
                --fallback-reboot) FALLBACK_REBOOT=$2 ;;
                --timeout) TIMEOUT_S=$2 ;;
                --cycles) CYCLES=$2 ;;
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
STEP=$PHASE
if [ "$CYCLES" != 2 ]; then
    test_result_finish FAIL "--cycles must be 2 (deploy, then roll back), got '$CYCLES'"
fi
case "$DELAY" in
    ''|*[!0-9]*) test_result_finish FAIL "--delay must be an unsigned integer, got '$DELAY'" ;;
esac
case "$TIMEOUT_S" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive integer, got '$TIMEOUT_S'" ;;
esac
case "$FALLBACK_REBOOT" in
    0|1) ;;
    *) test_result_finish FAIL "--fallback-reboot must be 0 or 1, got '$FALLBACK_REBOOT'" ;;
esac
if [ -z "$STATE_DIR" ]; then
    test_result_finish FAIL "--state-dir is empty"
fi
STATE="$STATE_DIR/ostree-deploy"
WORK="$STATE/bundle"

# Set while this phase owns a deployment the next boot must not keep.
UNDEPLOY_NEW=0
REBOOT_PENDING=0
# Set when a reboot would boot or finalize a deployment another component owns.
NO_REBOOT=0

st() { ostree_state_get "$STATE" "$1"; }

# status_now <label>: admin status into status_<label>.txt, parsed and listed.
# STATUS_RC keeps the status exit code, so a failed read is never taken for
# an empty deployment list.
status_now() {
    ostree_run_status "$RESULTS_DIR/status_$1.txt" 60
    STATUS_RC=$?
    ostree_parse_status "$RESULTS_DIR/status_$1.txt"
    ostree_list_deployments "$RESULTS_DIR/status_$1.txt" >"$RESULTS_DIR/deployments_$1.txt"
    log_file_with_label "DEPLOYMENTS-$1" "$RESULTS_DIR/deployments_$1.txt"
}

# undeploy_new <label>: remove the deployment this test added when it is
# present and not booted. Returns 0 when it is gone afterwards.
undeploy_new() {
    un_id=$(st new_id)
    rm -f "$RESULTS_DIR/deployments_$1-after.txt"
    if [ -z "$un_id" ] && [ -n "$(st deploy_started)" ]; then
        # Interrupted between the deploy and recording its id: the new
        # deployment is the one of the staged commit the arm step did not list.
        status_now "$1-find"
        if [ "$STATUS_RC" -ne 0 ]; then
            log_fail "ostree admin status exited $STATUS_RC (timed out $OSTREE_TIMED_OUT): cannot find the deployment of $(st staged_csum) to undeploy"
            return 1
        fi
        un_orig=" $(st orig_ids) "
        un_csum=$(st staged_csum)
        un_id=$(cut -d'|' -f3 "$RESULTS_DIR/deployments_$1-find.txt" | while read -r un_d; do
            case "$un_orig" in
                *" $un_d "*) continue ;;
            esac
            if [ "${un_d%.*}" = "$un_csum" ]; then
                printf '%s\n' "$un_d"
                break
            fi
        done)
    fi
    [ -n "$un_id" ] || return 0
    status_now "$1-before"
    if [ "$STATUS_RC" -ne 0 ]; then
        log_fail "ostree admin status exited $STATUS_RC (timed out $OSTREE_TIMED_OUT): cannot tell whether $un_id is still deployed"
        return 1
    fi
    un_idx=$(ostree_deployment_index "$RESULTS_DIR/status_$1-before.txt" "$un_id")
    if [ -z "$un_idx" ]; then
        log_info "deployment $un_id is not present, nothing to undeploy"
        return 0
    fi
    if [ "$OSTREE_BOOTED_ID" = "$un_id" ]; then
        log_warn "deployment $un_id is booted and cannot be undeployed in this boot"
        return 1
    fi
    ostree_run "$RESULTS_DIR/undeploy_$1.txt" "$TIMEOUT_S" admin undeploy "$un_idx"
    un_rc=$OSTREE_RC
    status_now "$1-after"
    if [ "$STATUS_RC" -ne 0 ]; then
        log_fail "ostree admin status exited $STATUS_RC (timed out $OSTREE_TIMED_OUT) after ostree admin undeploy $un_idx: cannot tell whether $un_id is gone"
        return 1
    fi
    if [ -n "$(ostree_deployment_index "$RESULTS_DIR/status_$1-after.txt" "$un_id")" ]; then
        log_fail "deployment $un_id is still listed after ostree admin undeploy $un_idx (exit $un_rc)"
        return 1
    fi
    log_info "undeployed $un_id (index $un_idx)"
    return 0
}

restore() {
    rr=0
    if [ "$UNDEPLOY_NEW" -eq 1 ]; then
        UNDEPLOY_NEW=0
        if ! undeploy_new "restore-$STEP"; then
            rr=1
        fi
    fi
    rm -rf "$WORK" "$WORK.tar"
    return "$rr"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=restore

# phase_end <PASS|FAIL|SKIP> <message>
# Restore first, then (arm and rearm) schedule the reboot the next phase
# needs, so it can never interrupt the restoration, then publish the result.
phase_end() {
    pe_status=$1
    pe_msg=$2
    if [ -z "$pe_status" ]; then
        pe_status=PASS
        [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ] && pe_status=FAIL
    fi
    if ! restore; then
        test_result_record FAIL "restoring the original deployment failed"
        pe_status=FAIL
    fi
    ostree_state_set "$STATE" "${STEP}_result" "$pe_status" 2>/dev/null
    ostree_state_set "$STATE" "${STEP}_reason" "$pe_msg" 2>/dev/null
    if [ "$NO_REBOOT" -eq 1 ]; then
        log_warn "not rebooting: a pending, staged or finalization-locked deployment of another component would boot"
    elif [ "$STEP" != verify ] && { [ "$REBOOT_PENDING" -eq 1 ] || [ "$FALLBACK_REBOOT" -eq 1 ]; }; then
        if ! ostree_schedule_reboot "$DELAY" "$RESULTS_DIR/reboot_$STEP.log"; then
            test_result_finish FAIL "$pe_msg; and the reboot could not be scheduled (setsid and nohup are unavailable)"
        fi
    fi
    test_result_finish "$pe_status" "$pe_msg"
}

log_info "Starting $TEST_NAME phase $PHASE"
log_info "Host: $(uname -a 2>/dev/null)"
log_info "state_dir=$STATE_DIR bundle=${BUNDLE:-<none>} ref=${REF:-<only ref>} delay=${DELAY}s fallback_reboot=$FALLBACK_REBOOT timeout=${TIMEOUT_S}s"
log_info "boot_id: $(ostree_boot_id)"
if [ "$PHASE" = arm ]; then
    # A new run starts from scratch, earlier evidence would mislead the next phases.
    rm -rf "$STATE" "$RESULTS_DIR"
fi
if ! mkdir -p "$RESULTS_DIR" "$STATE"; then
    test_result_finish FAIL "cannot create $RESULTS_DIR or the state directory $STATE"
fi
# The first verify after arm is the rearm step, the next one the final verify.
if [ "$PHASE" = verify ] && [ -z "$(st rearm_result)" ]; then
    STEP=rearm
fi
log_info "phase $PHASE runs the $STEP step"
if ! ostree_prereq; then
    if [ ! -e "$OSTREE_BOOTED_FILE" ]; then
        phase_end SKIP "not an OSTree-booted system: $OSTREE_BOOTED_FILE is absent (only qcom-distro-catchall images boot OSTree)"
    fi
    phase_end SKIP "ostree command '$OSTREE_CMD' not found in PATH"
fi
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    phase_end FAIL "ostree admin deploy, set-default and undeploy need root"
fi
# Seed a sane wall clock and give time sync a bounded chance in every phase,
# so the three phases of one run share a timeline with the journal and the job.
ensure_reasonable_clock || log_warn "system clock is still before 2020; the phase timestamps cannot be correlated"
wait_for_time_sync || log_warn "system clock is not synchronized yet"
log_info "ostree binary: $OSTREE_BIN, $("$OSTREE_BIN" --version 2>/dev/null | sed -n "s/^ *Version: *//p")"
df -Pk /sysroot /boot 2>&1

status_now "$STEP"
if [ "$STATUS_RC" -ne 0 ] || [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
    phase_end FAIL "ostree admin status exited $STATUS_RC and lists $OSTREE_BOOTED_COUNT booted deployments, expected exit 0 and one"
fi
BOOT_ID=$(ostree_boot_id)

if [ "$PHASE" = arm ]; then
    OWNED=$(awk -F'|' '$4 ~ /pending|staged|locked/ { printf "%s%s (%s)", s, $3, $4; s = ", " }' "$RESULTS_DIR/deployments_arm.txt")
    if [ -n "$OWNED" ]; then
        NO_REBOOT=1
        ostree_state_set "$STATE" no_reboot 1
        phase_end SKIP "another component owns the deployment state: $OWNED; not rebooting, so a LAVA job ends at its next login wait"
    fi
    ORIG_ID="$OSTREE_BOOTED_ID"
    ORIG_OS="$OSTREE_BOOTED_OS"
    ORIG_VER="$OSTREE_BOOTED_VERSION"
    ORIG_IDS=$(cut -d'|' -f3 "$RESULTS_DIR/deployments_arm.txt" | tr '\n' ' ')
    ostree_state_set "$STATE" orig_id "$ORIG_ID"
    ostree_state_set "$STATE" orig_os "$ORIG_OS"
    ostree_state_set "$STATE" orig_version "$ORIG_VER"
    ostree_state_set "$STATE" orig_ids "$ORIG_IDS"
    ostree_state_set "$STATE" boot_arm "$BOOT_ID"
    log_info "original deployment $ORIG_OS $ORIG_ID version '$ORIG_VER', deployments: $ORIG_IDS"
    [ -n "$BUNDLE" ] || usage
    # The unpacked bundle and the pulled objects each hold about the content size.
    ostree_bundle_open "$BUNDLE" "$WORK" "$STATE" 65536 "$TIMEOUT_S" "$RESULTS_DIR/extract.log" "$REF"
    case $? in
        0) ;;
        2) phase_end FAIL "$OSTREE_BUNDLE_REASON on an OSTree image, which ships zstd with BUILD_OSTREE_REPO_TARBALL (sota.bbclass)" ;;
        *) phase_end FAIL "$OSTREE_BUNDLE_REASON" ;;
    esac
    B_CSUM="$OSTREE_BUNDLE_CSUM"
    ostree_commit_version "$WORK" "$B_CSUM" "$RESULTS_DIR/bundle_version.txt"
    B_VER="$OSTREE_COMMIT_VERSION"
    if [ "$OSTREE_RC" -ne 0 ] || [ -z "$B_VER" ]; then
        phase_end FAIL "bundle commit $B_CSUM cannot be read or has no version metadata (exit $OSTREE_RC)"
    fi
    ostree_state_set "$STATE" staged_ref "$OSTREE_BUNDLE_REF"
    ostree_state_set "$STATE" staged_csum "$B_CSUM"
    ostree_state_set "$STATE" staged_version "$B_VER"
    log_info "staged commit: ref $OSTREE_BUNDLE_REF -> $B_CSUM version '$B_VER'"
    if [ "$B_CSUM" = "$OSTREE_BOOTED_CSUM" ]; then
        log_info "the staged commit is the booted commit: the new deployment differs only by its serial (flash the overlay image to deploy a different commit)"
    fi
    # By checksum: the system repository gains no ref, so undeploy's cleanup prunes it again.
    ostree_run "$RESULTS_DIR/pull.txt" "$TIMEOUT_S" pull-local --repo="$OSTREE_REPO_DIR" --untrusted "$WORK" "$B_CSUM"
    if [ "$OSTREE_RC" -ne 0 ]; then
        phase_end FAIL "ostree pull-local of $B_CSUM into $OSTREE_REPO_DIR exited $OSTREE_RC (timed out $OSTREE_TIMED_OUT)"
    fi
    test_result_record PASS "commit $B_CSUM pulled into $OSTREE_REPO_DIR"
    rm -rf "$WORK"
    UNDEPLOY_NEW=1
    ostree_state_set "$STATE" deploy_started 1
    ostree_run "$RESULTS_DIR/deploy.txt" "$TIMEOUT_S" admin deploy --os="$ORIG_OS" --retain "$B_CSUM"
    DEPLOY_RC=$OSTREE_RC
    status_now arm-deployed
    NEW_LINE=$(head -n 1 "$RESULTS_DIR/deployments_arm-deployed.txt")
    NEW_ID=$(printf '%s\n' "$NEW_LINE" | cut -d'|' -f3)
    case " $ORIG_IDS " in
        *" $NEW_ID "*) NEW_ID="" ;;
    esac
    if [ -n "$NEW_ID" ]; then
        ostree_state_set "$STATE" new_id "$NEW_ID"
    fi
    if [ "$DEPLOY_RC" -ne 0 ]; then
        df -Pk /sysroot /boot 2>&1
        phase_end FAIL "ostree admin deploy --retain $B_CSUM exited $DEPLOY_RC"
    fi
    if [ "$STATUS_RC" -ne 0 ]; then
        phase_end FAIL "ostree admin status exited $STATUS_RC (timed out $OSTREE_TIMED_OUT) after ostree admin deploy --retain $B_CSUM exited 0: cannot check the new default deployment"
    fi
    if [ -z "$NEW_ID" ] || [ "${NEW_ID%.*}" != "$B_CSUM" ]; then
        phase_end FAIL "after ostree admin deploy the default deployment is '$NEW_LINE', expected a new deployment of $B_CSUM"
    fi
    if [ "$OSTREE_BOOTED_ID" != "$ORIG_ID" ]; then
        phase_end FAIL "the booted deployment changed to $OSTREE_BOOTED_ID without a reboot"
    fi
    for id in $ORIG_IDS; do
        if [ -z "$(ostree_deployment_index "$RESULTS_DIR/status_arm-deployed.txt" "$id")" ]; then
            phase_end FAIL "ostree admin deploy --retain removed deployment $id"
        fi
    done
    test_result_record PASS "new default deployment $NEW_ID of $B_CSUM, original $ORIG_ID retained"
    ls -l /boot/loader/entries 2>/dev/null
    UNDEPLOY_NEW=0
    REBOOT_PENDING=1
    phase_end PASS "deployed $NEW_ID as the default, rebooting in ${DELAY}s; run --phase verify after the next boot"
fi

ORIG_ID=$(st orig_id)
NEW_ID=$(st new_id)
B_CSUM=$(st staged_csum)
B_VER=$(st staged_version)
ARM_RESULT=$(st arm_result)
[ -n "$(st no_reboot)" ] && NO_REBOOT=1
if [ "$ARM_RESULT" = SKIP ]; then
    # Nothing was deployed, so there is nothing to check or restore.
    phase_end SKIP "the arm step skipped: $(st arm_reason)"
fi
if [ -z "$ORIG_ID" ]; then
    if [ -n "$ARM_RESULT" ]; then
        phase_end FAIL "the arm step ended $ARM_RESULT before recording the original deployment: $(st arm_reason)"
    fi
    phase_end FAIL "no arm phase state in $STATE: run --phase arm first"
fi
PREV_STEP=arm
[ "$STEP" = verify ] && PREV_STEP=rearm
PREV_BOOT=$(st "boot_$PREV_STEP")
ostree_state_set "$STATE" "boot_$STEP" "$BOOT_ID"
log_info "original $ORIG_ID, new ${NEW_ID:-<none>}, staged $B_CSUM '$B_VER', $PREV_STEP boot $PREV_BOOT, this boot $BOOT_ID"
if [ -n "$PREV_BOOT" ] && [ "$PREV_BOOT" = "$BOOT_ID" ]; then
    # Still on the original deployment after arm: remove the new pending one.
    [ "$STEP" = rearm ] && UNDEPLOY_NEW=1
    phase_end FAIL "the board did not reboot after the $PREV_STEP step (same boot_id $BOOT_ID)"
fi

if [ "$STEP" = rearm ]; then
    if [ "$(st arm_result)" != PASS ]; then
        phase_end FAIL "the arm step did not pass ($(st arm_result): $(st arm_reason)), nothing was deployed to check"
    fi
    if [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ]; then
        ls -l /boot/loader/entries 2>/dev/null
        UNDEPLOY_NEW=1
        phase_end FAIL "the reboot booted the original deployment $ORIG_ID, not the new default $NEW_ID"
    fi
    if [ "$OSTREE_BOOTED_ID" != "$NEW_ID" ]; then
        phase_end FAIL "the reboot booted $OSTREE_BOOTED_ID, expected the new deployment $NEW_ID"
    fi
    test_result_record PASS "the new deployment $NEW_ID is booted"
    if [ "$OSTREE_BOOTED_CSUM" != "$B_CSUM" ] || [ "$OSTREE_BOOTED_VERSION" != "$B_VER" ]; then
        test_result_record FAIL "booted checksum $OSTREE_BOOTED_CSUM version '$OSTREE_BOOTED_VERSION', the staged commit is $B_CSUM '$B_VER'"
    else
        test_result_record PASS "booted checksum and version equal the staged commit: $B_CSUM '$B_VER'"
    fi
    IDX=$(ostree_deployment_index "$RESULTS_DIR/status_rearm.txt" "$ORIG_ID")
    if [ -z "$IDX" ]; then
        phase_end FAIL "the original deployment $ORIG_ID is no longer listed, it cannot be rolled back to"
    fi
    ostree_run "$RESULTS_DIR/set_default.txt" "$TIMEOUT_S" admin set-default "$IDX"
    SET_RC=$OSTREE_RC
    status_now rearm-rolled-back
    FIRST=$(head -n 1 "$RESULTS_DIR/deployments_rearm-rolled-back.txt" | cut -d'|' -f3)
    if [ "$SET_RC" -eq 0 ] && [ "$STATUS_RC" -ne 0 ]; then
        phase_end FAIL "ostree admin status exited $STATUS_RC (timed out $OSTREE_TIMED_OUT) after ostree admin set-default $IDX exited 0: cannot check the default deployment"
    fi
    if [ "$SET_RC" -ne 0 ] || [ "$FIRST" != "$ORIG_ID" ]; then
        phase_end FAIL "ostree admin set-default $IDX exited $SET_RC and the default deployment is '$FIRST', expected $ORIG_ID"
    fi
    test_result_record PASS "rolled back: $ORIG_ID is the default deployment again"
    REBOOT_PENDING=1
    phase_end "" "rolled back to $ORIG_ID, rebooting in ${DELAY}s; run --phase verify again after the next boot"
fi

# verify
if [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ]; then
    test_result_record PASS "the original deployment $ORIG_ID is booted again after the rollback"
    ORIG_VER=$(st orig_version)
    if [ "$OSTREE_BOOTED_VERSION" != "$ORIG_VER" ]; then
        test_result_record FAIL "booted version '$OSTREE_BOOTED_VERSION', the original deployment had '$ORIG_VER'"
    fi
else
    test_result_record FAIL "the reboot after the rollback booted $OSTREE_BOOTED_ID, expected the original $ORIG_ID"
    IDX=$(ostree_deployment_index "$RESULTS_DIR/status_verify.txt" "$ORIG_ID")
    if [ -n "$IDX" ] && [ "$IDX" != 0 ]; then
        # Best effort: the next boot returns to the original deployment.
        ostree_run "$RESULTS_DIR/set_default_verify.txt" "$TIMEOUT_S" admin set-default "$IDX"
    fi
fi
if [ "$OSTREE_BOOTED_ID" != "$NEW_ID" ]; then
    if undeploy_new verify; then
        test_result_record PASS "the extra deployment ${NEW_ID:-<none>} is removed"
    else
        test_result_record FAIL "the extra deployment $NEW_ID could not be removed"
    fi
    LEFT=$(cut -d'|' -f3 "$RESULTS_DIR/deployments_verify-after.txt" 2>/dev/null | tr '\n' ' ')
    [ -n "$LEFT" ] || LEFT=$(cut -d'|' -f3 "$RESULTS_DIR/deployments_verify.txt" | tr '\n' ' ')
    if [ "$LEFT" = "$(st orig_ids)" ]; then
        test_result_record PASS "the deployment list is the original one: $LEFT"
    else
        test_result_record FAIL "deployments are '$LEFT', the arm phase had '$(st orig_ids)'"
    fi
fi
if [ -n "$B_CSUM" ] && [ "$B_CSUM" != "${ORIG_ID%.*}" ]; then
    # Informational: undeploy's cleanup prunes the commit unless a ref still
    # reaches it, e.g. as the parent of the flashed commit in the build repository.
    if ostree_run "$RESULTS_DIR/show_after.txt" 60 show --repo="$OSTREE_REPO_DIR" "$B_CSUM"; then
        log_info "commit $B_CSUM is still in $OSTREE_REPO_DIR after the cleanup"
    else
        log_info "commit $B_CSUM was pruned from $OSTREE_REPO_DIR"
    fi
fi
for earlier in arm rearm; do
    if [ "$(st "${earlier}_result")" != PASS ]; then
        test_result_record FAIL "the $earlier step did not pass: $(st "${earlier}_reason")"
    fi
done
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    rm -rf "$STATE"
fi
test_result_finish
