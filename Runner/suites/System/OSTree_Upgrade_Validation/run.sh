#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Destructive reset suite: the board runs the FROM build, the suite applies
# the OSTree commit of a newer TO build (any pair: N-1 to N, a release to a
# later release) as an OTA update, reboots into it and proves the device runs
# the TO software with its configuration and data kept. With --rollback 1 it
# then rolls back to FROM, reboots and removes the TO deployment. Phases:
#   arm        (FROM) record the FROM state, write /etc and /var markers, pull
#              the TO commit by checksum, "ostree admin deploy --retain"
#              (--stage 1: staged, finalized at shutdown), reboot
#   upgraded   (first verify) TO booted with its checksum, version, os-release
#              and kernel; markers kept; systemd update units ran; the boot
#              entry blessed; no new failed unit; then (--rollback 1)
#              "ostree admin set-default <FROM>" and reboot
#   rolledback (second verify, --rollback 1) FROM booted again with its
#              version and markers, TO undeployed, deployment list restored
# Every phase restores what it can when it cannot continue.

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Upgrade_Validation"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
PHASE=arm
STATE_DIR="$SCRIPT_DIR/state"
BUNDLE=""
REF=""
FROM_BUILD=""
TO_BUILD=""
EXPECT_FROM_VERSION=""
EXPECT_TO_VERSION=""
ALLOW_DOWNGRADE=0
STAGE=0
ROLLBACK=1
CYCLES=2
DELAY=15
FALLBACK_REBOOT=0
TIMEOUT_S=900
SETTLE_S=180
MARK_ETC_DIR=/etc/testkit-upgrade
MARK_VAR_DIR=/var/lib/testkit-upgrade
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
export BOUNDED_TIMEOUT_POLL_INTERVAL=0.1

usage() {
    cat <<USAGE
Usage: $0 --phase arm|verify [--state-dir DIR] [--bundle FILE] [--ref NAME]
          [--from-build ID] [--to-build ID] [--expect-from-version V] [--expect-to-version V]
          [--allow-downgrade 0|1] [--stage 0|1] [--rollback 0|1] [--cycles N]
          [--delay S] [--fallback-reboot 0|1] [--timeout S] [--settle S]
  --phase                arm applies the update and reboots; verify checks the booted
                         TO build (then rolls back and reboots with --rollback 1), and the
                         next verify checks the rollback
  --state-dir            state shared by the phases; must be below /var, which every
                         deployment shares (default $STATE_DIR)
  --bundle               arm: <image>-<machine>.rootfs.ostreecommit.tar.zst of the TO build
  --ref                  arm: ref to deploy when the bundle holds several
  --from-build/--to-build  build identifiers printed with the versions (LAVA: producer runs)
  --expect-from-version  arm: FAIL unless the booted commit's version is V
  --expect-to-version    arm: FAIL unless the bundle commit's version is V
  --allow-downgrade      1 accepts a TO commit older than the booted one (default 0)
  --stage                1 deploys with "ostree admin deploy --stage" (finalized by
                         ostree-finalize-staged.service at shutdown) (default 0, as the
                         meta-updater OTA client deploys)
  --rollback             1 rolls back to FROM after the TO checks (default $ROLLBACK)
  --cycles               resets the job provides after arm: 2 with --rollback 1, else 1
  --delay                seconds between the phase result and its reboot (default $DELAY)
  --fallback-reboot      1 reboots after an arm or upgraded step that did not pass, so a
                         job waiting for the next boot continues (LAVA passes 1)
  --timeout              deadline in seconds for each unpack, pull, deploy and undeploy (default $TIMEOUT_S)
  --settle               seconds to wait for systemd to finish starting before the unit
                         checks (default $SETTLE_S)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--bundle|--ref|--from-build|--to-build|--expect-from-version|--expect-to-version|--allow-downgrade|--stage|--rollback|--cycles|--delay|--fallback-reboot|--timeout|--settle)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --bundle) BUNDLE=$2 ;;
                --ref) REF=$2 ;;
                --from-build) FROM_BUILD=$2 ;;
                --to-build) TO_BUILD=$2 ;;
                --expect-from-version) EXPECT_FROM_VERSION=$2 ;;
                --expect-to-version) EXPECT_TO_VERSION=$2 ;;
                --allow-downgrade) ALLOW_DOWNGRADE=$2 ;;
                --stage) STAGE=$2 ;;
                --rollback) ROLLBACK=$2 ;;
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
for opt in "allow-downgrade:$ALLOW_DOWNGRADE" "stage:$STAGE" "rollback:$ROLLBACK" "fallback-reboot:$FALLBACK_REBOOT"; do
    case "${opt#*:}" in
        0|1) ;;
        *) test_result_finish FAIL "--${opt%%:*} must be 0 or 1, got '${opt#*:}'" ;;
    esac
done
for opt in "delay:$DELAY" "timeout:$TIMEOUT_S" "settle:$SETTLE_S"; do
    case "${opt#*:}" in
        ''|*[!0-9]*) test_result_finish FAIL "--${opt%%:*} must be an unsigned integer, got '${opt#*:}'" ;;
    esac
done
[ "$TIMEOUT_S" -gt 0 ] || test_result_finish FAIL "--timeout must be positive"
if [ "$CYCLES" != $((ROLLBACK + 1)) ]; then
    test_result_finish FAIL "--cycles must be $((ROLLBACK + 1)) with --rollback $ROLLBACK, got '$CYCLES'"
fi
if [ -z "$STATE_DIR" ]; then
    test_result_finish FAIL "--state-dir is empty"
fi
STATE="$STATE_DIR/ostree-upgrade"
WORK="$STATE/bundle"
FINAL_STEP=upgraded
[ "$ROLLBACK" -eq 1 ] && FINAL_STEP=rolledback

UNDEPLOY_NEW=0
REBOOT_PENDING=0
NO_REBOOT=0
CLEAN_MARKERS=0

st() { ostree_state_get "$STATE" "$1"; }
status_now() { ostree_snapshot "$RESULTS_DIR" "$1"; }

remove_markers() {
    rm -rf "$MARK_ETC_DIR" "$MARK_VAR_DIR"
    # The FROM deployment keeps its own /etc copy when TO stays booted.
    rm_os=$(st orig_os)
    rm_id=$(st orig_id)
    if [ -n "$rm_os" ] && [ -n "$rm_id" ] && [ -d "/ostree/deploy/$rm_os/deploy/$rm_id/etc" ]; then
        rm -rf "/ostree/deploy/$rm_os/deploy/$rm_id$MARK_ETC_DIR" 2>/dev/null || true
    fi
}

restore() {
    rr=0
    if [ "$UNDEPLOY_NEW" -eq 1 ]; then
        UNDEPLOY_NEW=0
        ostree_undeploy_recorded "$STATE" "$RESULTS_DIR" "restore-$STEP" to_csum "$TIMEOUT_S" || rr=1
    fi
    if [ "$CLEAN_MARKERS" -eq 1 ]; then
        CLEAN_MARKERS=0
        remove_markers
    fi
    rm -rf "$WORK" "$WORK.tar"
    return "$rr"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=restore

# phase_end <PASS|FAIL|SKIP|""> <message>: restore, then reboot unless this
# is the final step, then publish ("" derives PASS or FAIL from the records).
phase_end() {
    pe_status=$1
    if ! restore; then
        test_result_record FAIL "restoring the deployments failed"
        pe_status=FAIL
    fi
    pe_reboot=0
    if [ "$NO_REBOOT" -eq 1 ]; then
        log_warn "not rebooting: a pending or staged deployment of another component would boot"
    elif [ "$STEP" != "$FINAL_STEP" ] && { [ "$REBOOT_PENDING" -eq 1 ] || [ "$FALLBACK_REBOOT" -eq 1 ]; }; then
        pe_reboot=1
    fi
    ostree_phase_finish "$STATE" "$STEP" "$pe_status" "$2" "$pe_reboot" "$DELAY" "$RESULTS_DIR/reboot_$STEP.log"
}

log_info "Starting $TEST_NAME phase $PHASE"
log_info "Host: $(uname -a 2>/dev/null)"
log_info "state_dir=$STATE_DIR bundle=${BUNDLE:-<none>} ref=${REF:-<only ref>} from_build=${FROM_BUILD:-?} to_build=${TO_BUILD:-?} stage=$STAGE rollback=$ROLLBACK cycles=$CYCLES allow_downgrade=$ALLOW_DOWNGRADE delay=${DELAY}s fallback_reboot=$FALLBACK_REBOOT timeout=${TIMEOUT_S}s"
log_info "boot_id: $(ostree_boot_id)"
if [ "$PHASE" = arm ]; then
    rm -rf "$STATE" "$RESULTS_DIR"
fi
if ! mkdir -p "$RESULTS_DIR" "$STATE"; then
    test_result_finish FAIL "cannot create $RESULTS_DIR or the state directory $STATE"
fi
STEP=$PHASE
if [ "$PHASE" = verify ]; then
    STEP=upgraded
    [ -n "$(st upgraded_result)" ] && STEP=rolledback
fi
log_info "phase $PHASE runs the $STEP step"
if ! ostree_prereq; then
    if [ ! -e "$OSTREE_BOOTED_FILE" ]; then
        phase_end SKIP "not an OSTree-booted system: $OSTREE_BOOTED_FILE is absent (only qcom-distro-catchall images boot OSTree)"
    fi
    phase_end FAIL "the system boots OSTree ($OSTREE_BOOTED_FILE is present) but the ostree command '$OSTREE_CMD' is not in PATH: an OSTree image must ship the ostree CLI for updates"
fi
if [ "$(id -u 2>/dev/null)" != 0 ]; then
    phase_end FAIL "ostree admin deploy, set-default and undeploy need root"
fi
log_info "ostree binary: $OSTREE_BIN, $("$OSTREE_BIN" --version 2>/dev/null | sed -n "s/^ *Version: *//p")"
df -Pk /sysroot /boot /var 2>&1
# The ostree and systemd waits below are bounded on the monotonic clock; seed
# a sane wall clock and give time sync a bounded chance first, so an NTP step
# does not land in the middle of this phase.
ensure_reasonable_clock || log_warn "system clock is still before 2020; the waits stay monotonic"
wait_for_time_sync || log_warn "system clock is not synchronized yet; the waits stay monotonic"

status_now "$STEP"
if [ "$OSTREE_RC" -ne 0 ] || [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
    phase_end FAIL "ostree admin status exited $OSTREE_RC and lists $OSTREE_BOOTED_COUNT booted deployments, expected exit 0 and one"
fi
BOOT_ID=$(ostree_boot_id)
KARG=$(ostree_karg_path)
ENTRY=$(ostree_boot_entry_for "$KARG")
log_info "ostree=$KARG, boot entry ${ENTRY:-<none below $OSTREE_BOOT_ENTRIES>}"
ls -l "$OSTREE_BOOT_ENTRIES" 2>&1

if [ "$PHASE" = arm ]; then
    if ostree_deployments_flagged "$RESULTS_DIR/deployments_arm.txt" 'pending|staged'; then
        NO_REBOOT=1
        ostree_state_set "$STATE" no_reboot 1
        phase_end SKIP "another component owns the deployment state: a pending or staged deployment exists, see DEPLOYMENTS-arm; not rebooting"
    fi
    STATE_REAL=$(CDPATH='' cd -P "$STATE" && pwd)
    case "$STATE_REAL" in
        /var/*|/sysroot/ostree/deploy/*/var/*) ;;
        *) phase_end FAIL "--state-dir resolves to $STATE_REAL, which is inside the FROM deployment; the TO deployment cannot read it (use a directory below /var)" ;;
    esac
    ORIG_ID="$OSTREE_BOOTED_ID"
    ORIG_OS="$OSTREE_BOOTED_OS"
    ORIG_VER="$OSTREE_BOOTED_VERSION"
    ORIG_IDS=$(ostree_deployment_ids "$RESULTS_DIR/deployments_arm.txt")
    for kv in "orig_id=$ORIG_ID" "orig_os=$ORIG_OS" "orig_version=$ORIG_VER" "orig_ids=$ORIG_IDS" \
        "boot_arm=$BOOT_ID" "from_kernel=$(uname -r)" "from_entry=$ENTRY" \
        "from_version_id=$(ostree_os_release_field VERSION_ID)" "from_build_id=$(ostree_os_release_field BUILD_ID)"; do
        ostree_state_set "$STATE" "${kv%%=*}" "${kv#*=}"
    done
    log_info "FROM ${FROM_BUILD:-build}: $ORIG_OS $ORIG_ID version '$ORIG_VER', os-release VERSION_ID '$(st from_version_id)' BUILD_ID '$(st from_build_id)', kernel $(st from_kernel), deployments: $ORIG_IDS"
    if [ -n "$EXPECT_FROM_VERSION" ] && [ "$ORIG_VER" != "$EXPECT_FROM_VERSION" ]; then
        phase_end FAIL "the booted FROM commit has version '$ORIG_VER', --expect-from-version is '$EXPECT_FROM_VERSION' (wrong image flashed)"
    fi
    systemd_wait_running "$SETTLE_S"
    if systemd_failed_units "$STATE/failed_from.txt"; then
        log_file_with_label "FAILED-UNITS-FROM" "$STATE/failed_from.txt"
    else
        rm -f "$STATE/failed_from.txt"
        log_info "no failed-unit inventory (systemctl unavailable or it did not answer)"
    fi
    ostree_state_set "$STATE" boot_tries "$(ostree_boot_counting_tries)"
    ostree_state_set "$STATE" stage "$STAGE"
    [ -n "$BUNDLE" ] || phase_end FAIL "no TO commit bundle given: pass --bundle (LAVA: the controller stages the TO build's bundle of the flashed image as UPGRADE_OSTREE_BASE or UPGRADE_OSTREE_PROPRIETARY)"
    ostree_bundle_open "$BUNDLE" "$WORK" "$STATE" 65536 "$TIMEOUT_S" "$RESULTS_DIR/extract.log" "$REF"
    case $? in
        0) ;;
        2) phase_end FAIL "$OSTREE_BUNDLE_REASON on an OSTree image, which ships zstd with BUILD_OSTREE_REPO_TARBALL (sota.bbclass)" ;;
        *) phase_end FAIL "$OSTREE_BUNDLE_REASON" ;;
    esac
    TO_CSUM="$OSTREE_BUNDLE_CSUM"
    ostree_commit_version "$WORK" "$TO_CSUM" "$RESULTS_DIR/to_version.txt"
    TO_VER="$OSTREE_COMMIT_VERSION"
    if [ "$OSTREE_RC" -ne 0 ] || [ -z "$TO_VER" ]; then
        phase_end FAIL "TO commit $TO_CSUM cannot be read or has no version metadata (exit $OSTREE_RC)"
    fi
    ostree_state_set "$STATE" to_csum "$TO_CSUM"
    ostree_state_set "$STATE" to_version "$TO_VER"
    log_info "TO ${TO_BUILD:-build}: ref $OSTREE_BUNDLE_REF -> $TO_CSUM version '$TO_VER'"
    if [ "$TO_CSUM" = "$OSTREE_BOOTED_CSUM" ]; then
        phase_end FAIL "FROM and TO are the same commit $TO_CSUM: the update input must be a different build than the flashed one"
    fi
    if [ -n "$EXPECT_TO_VERSION" ] && [ "$TO_VER" != "$EXPECT_TO_VERSION" ]; then
        phase_end FAIL "the TO commit has version '$TO_VER', --expect-to-version is '$EXPECT_TO_VERSION' (wrong bundle staged)"
    fi
    ostree_commit_date "$OSTREE_REPO_DIR" "$OSTREE_BOOTED_CSUM" "$RESULTS_DIR/from_show.txt"
    FROM_DATE="$OSTREE_COMMIT_DATE"
    ostree_commit_date "$WORK" "$TO_CSUM" "$RESULTS_DIR/to_show.txt"
    TO_DATE="$OSTREE_COMMIT_DATE"
    log_info "commit dates: FROM '$FROM_DATE', TO '$TO_DATE'"
    if [ -n "$FROM_DATE" ] && [ -n "$TO_DATE" ] && [ "$ALLOW_DOWNGRADE" -eq 0 ] && expr "$TO_DATE" \< "$FROM_DATE" >/dev/null; then
        phase_end FAIL "the TO commit ($TO_DATE) is older than the booted FROM commit ($FROM_DATE): a downgrade, pass --allow-downgrade 1 to test it"
    fi
    if ! ostree_commit_cat "$WORK" "$TO_CSUM" /usr/lib/os-release "$STATE/to_os_release"; then
        phase_end FAIL "the TO commit has no /usr/lib/os-release (ostree cat exit $OSTREE_RC)"
    fi
    log_file_with_label "TO-OS-RELEASE" "$STATE/to_os_release"
    if ! ostree_commit_kernels "$WORK" "$TO_CSUM" "$STATE/to_kernels" || [ -z "$OSTREE_COMMIT_KERNELS" ]; then
        phase_end FAIL "the TO commit lists no kernel below /usr/lib/modules (ostree ls exit $OSTREE_RC)"
    fi
    log_info "TO kernels: $OSTREE_COMMIT_KERNELS"
    # /etc is merged three way into the new deployment, /var is shared: both
    # must keep what the user wrote on FROM (ostree tests deploy-etcmerge, deploy-var).
    TOKEN="$BOOT_ID-$$"
    ostree_state_set "$STATE" token "$TOKEN"
    CLEAN_MARKERS=1
    if ! mkdir -p "$MARK_ETC_DIR" "$MARK_VAR_DIR" || ! chmod 0700 "$MARK_ETC_DIR" \
        || ! printf '%s\n' "$TOKEN" >"$MARK_ETC_DIR/marker" || ! printf '%s\n' "$TOKEN" >"$MARK_VAR_DIR/marker"; then
        phase_end FAIL "cannot write the markers $MARK_ETC_DIR/marker and $MARK_VAR_DIR/marker"
    fi
    test_result_record PASS "markers written: $MARK_ETC_DIR (mode 0700) and $MARK_VAR_DIR"
    ostree_run "$RESULTS_DIR/pull.txt" "$TIMEOUT_S" pull-local --repo="$OSTREE_REPO_DIR" --untrusted "$WORK" "$TO_CSUM"
    if [ "$OSTREE_RC" -ne 0 ]; then
        phase_end FAIL "ostree pull-local of $TO_CSUM into $OSTREE_REPO_DIR exited $OSTREE_RC (timed out $OSTREE_TIMED_OUT)"
    fi
    test_result_record PASS "TO commit $TO_CSUM pulled into $OSTREE_REPO_DIR"
    rm -rf "$WORK"
    UNDEPLOY_NEW=1
    ostree_state_set "$STATE" deploy_started 1
    DEPLOY_FLAG=""
    [ "$STAGE" -eq 1 ] && DEPLOY_FLAG=--stage
    ostree_deploy_retain "$RESULTS_DIR" arm-deployed "$ORIG_OS" "$TO_CSUM" "$TIMEOUT_S" "$ORIG_IDS" $DEPLOY_FLAG
    DEPLOY_RC=$?
    NEW_ID="$OSTREE_NEW_ID"
    [ -n "$NEW_ID" ] && ostree_state_set "$STATE" new_id "$NEW_ID"
    if [ "$DEPLOY_RC" -ne 0 ]; then
        [ "$DEPLOY_RC" -eq 1 ] && df -Pk /sysroot /boot 2>&1
        phase_end FAIL "$OSTREE_DEPLOY_REASON"
    fi
    NEW_FLAGS=$(head -n 1 "$RESULTS_DIR/deployments_arm-deployed.txt" | cut -d'|' -f4)
    if [ "$STAGE" -eq 1 ]; then
        case ",$NEW_FLAGS," in
            *,staged,*) test_result_record PASS "TO deployment $NEW_ID is staged" ;;
            *) phase_end FAIL "ostree admin deploy --stage left $NEW_ID with flags '$NEW_FLAGS', expected staged" ;;
        esac
        FIN=$(systemctl show -p ActiveState --value ostree-finalize-staged.service 2>/dev/null)
        if [ "$FIN" != active ]; then
            phase_end FAIL "ostree-finalize-staged.service is '${FIN:-absent}', the staged TO deployment would not be finalized at shutdown"
        fi
        test_result_record PASS "ostree-finalize-staged.service is active and finalizes $NEW_ID at shutdown"
    else
        TRIES=$(st boot_tries)
        N_DEPS=$(wc -l <"$RESULTS_DIR/deployments_arm-deployed.txt" | tr -d ' ')
        if [ "$TRIES" -gt 0 ] && [ -d "$OSTREE_BOOT_ENTRIES" ]; then
            if [ -f "$OSTREE_BOOT_ENTRIES/ostree-$N_DEPS+$TRIES.conf" ]; then
                test_result_record PASS "TO boot entry ostree-$N_DEPS+$TRIES.conf carries the boot-counting tries ($TRIES)"
            else
                phase_end FAIL "sysroot.boot-counting-tries is $TRIES but ostree-$N_DEPS+$TRIES.conf is missing in $OSTREE_BOOT_ENTRIES, a failed TO boot would not fall back"
            fi
        else
            log_info "boot counting not configured (tries '$TRIES') or no $OSTREE_BOOT_ENTRIES, the entry check does not apply"
        fi
    fi
    test_result_record PASS "TO deployment $NEW_ID is the default, FROM $ORIG_ID retained"
    UNDEPLOY_NEW=0
    CLEAN_MARKERS=0
    REBOOT_PENDING=1
    phase_end PASS "TO deployment $NEW_ID deployed as the default, rebooting in ${DELAY}s; run --phase verify after the next boot"
fi

ORIG_ID=$(st orig_id)
NEW_ID=$(st new_id)
TO_CSUM=$(st to_csum)
TO_VER=$(st to_version)
TOKEN=$(st token)
ARM_RESULT=$(st arm_result)
[ -n "$(st no_reboot)" ] && NO_REBOOT=1
if [ "$ARM_RESULT" = SKIP ]; then
    phase_end SKIP "the arm step skipped: $(st arm_reason)"
fi
if [ -z "$ORIG_ID" ]; then
    if [ -n "$ARM_RESULT" ]; then
        phase_end FAIL "the arm step ended $ARM_RESULT before recording the FROM deployment: $(st arm_reason)"
    fi
    phase_end FAIL "no arm phase state in $STATE: run --phase arm first"
fi
PREV_STEP=arm
[ "$STEP" = rolledback ] && PREV_STEP=upgraded
PREV_BOOT=$(st "boot_$PREV_STEP")
ostree_state_set "$STATE" "boot_$STEP" "$BOOT_ID"
log_info "FROM $ORIG_ID, TO ${NEW_ID:-<none>} $TO_CSUM '$TO_VER', $PREV_STEP boot $PREV_BOOT, this boot $BOOT_ID"
if [ -n "$PREV_BOOT" ] && [ "$PREV_BOOT" = "$BOOT_ID" ]; then
    [ "$STEP" = upgraded ] && UNDEPLOY_NEW=1 && CLEAN_MARKERS=1
    phase_end FAIL "the board did not reboot after the $PREV_STEP step (same boot_id $BOOT_ID)"
fi
systemd_wait_running "$SETTLE_S"

if [ "$STEP" = upgraded ]; then
    if [ "$ARM_RESULT" != PASS ]; then
        CLEAN_MARKERS=1
        phase_end FAIL "the arm step did not pass ($ARM_RESULT: $(st arm_reason)), nothing was deployed to check"
    fi
    if [ "$OSTREE_BOOTED_ID" != "$NEW_ID" ] && [ "$OSTREE_BOOTED_CSUM" != "$TO_CSUM" ]; then
        if [ "$(st boot_tries)" -gt 0 ] 2>/dev/null && [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ]; then
            log_warn "FROM is booted although TO was the default: systemd-boot falls back after the boot-counting tries are used up, see the console log for the TO boot attempts"
        fi
        if [ "$(st stage)" = 1 ]; then
            journalctl -b -1 -u ostree-finalize-staged.service --no-pager 2>&1 | tail -n 40
        fi
        UNDEPLOY_NEW=1
        CLEAN_MARKERS=1
        phase_end FAIL "the reboot booted $OSTREE_BOOTED_ID, expected the TO deployment ${NEW_ID:-of $TO_CSUM}"
    fi
    test_result_record PASS "the TO deployment $OSTREE_BOOTED_ID is booted"
    if [ "$OSTREE_BOOTED_ID" != "$NEW_ID" ]; then
        # Same TO commit, another serial: track the deployment that booted.
        log_info "booted TO deployment $OSTREE_BOOTED_ID, the arm step recorded $NEW_ID"
        NEW_ID="$OSTREE_BOOTED_ID"
        ostree_state_set "$STATE" new_id "$NEW_ID"
    fi
    if [ "$OSTREE_BOOTED_CSUM" != "$TO_CSUM" ] || [ "$OSTREE_BOOTED_VERSION" != "$TO_VER" ]; then
        test_result_record FAIL "booted checksum $OSTREE_BOOTED_CSUM version '$OSTREE_BOOTED_VERSION', the TO commit is $TO_CSUM '$TO_VER'"
    else
        test_result_record PASS "booted checksum and version are the TO commit's: $TO_CSUM '$TO_VER' (FROM was '$(st orig_version)')"
    fi
    OSR_BAD=""
    for key in VERSION_ID VERSION BUILD_ID; do
        want=$(ostree_os_release_field "$key" "$STATE/to_os_release")
        [ -n "$want" ] || continue
        have=$(ostree_os_release_field "$key")
        [ "$have" = "$want" ] || OSR_BAD="$OSR_BAD $key='$have' (TO commit '$want')"
    done
    if [ -n "$OSR_BAD" ]; then
        test_result_record FAIL "$OSTREE_OS_RELEASE is not the TO commit's:$OSR_BAD"
    else
        test_result_record PASS "$OSTREE_OS_RELEASE matches the TO commit: VERSION_ID '$(ostree_os_release_field VERSION_ID)' BUILD_ID '$(ostree_os_release_field BUILD_ID)' (FROM VERSION_ID '$(st from_version_id)' BUILD_ID '$(st from_build_id)')"
    fi
    KREL=$(uname -r)
    if grep -qxF "$KREL" "$STATE/to_kernels" && [ -d "/usr/lib/modules/$KREL" ]; then
        test_result_record PASS "running kernel $KREL is the TO commit's (FROM ran $(st from_kernel))"
    else
        test_result_record FAIL "running kernel $KREL is not one of the TO commit's kernels: $(tr '\n' ' ' <"$STATE/to_kernels")"
    fi
    if [ "$(cat "$MARK_ETC_DIR/marker" 2>/dev/null)" = "$TOKEN" ]; then
        test_result_record PASS "/etc merge kept $MARK_ETC_DIR/marker written on FROM"
        MODE=$(stat -c %a "$MARK_ETC_DIR" 2>/dev/null)
        if [ "$MODE" = 700 ]; then
            test_result_record PASS "/etc merge kept the mode 0700 of $MARK_ETC_DIR"
        else
            test_result_record FAIL "$MARK_ETC_DIR has mode '$MODE' on TO, it was 0700 on FROM"
        fi
    else
        test_result_record FAIL "$MARK_ETC_DIR/marker written on FROM is missing or changed on TO: the /etc merge lost a local change"
    fi
    if [ "$(cat "$MARK_VAR_DIR/marker" 2>/dev/null)" = "$TOKEN" ]; then
        test_result_record PASS "shared /var kept $MARK_VAR_DIR/marker"
    else
        test_result_record FAIL "$MARK_VAR_DIR/marker written on FROM is missing or changed on TO: /var is not shared"
    fi
    # ostree removes /etc/.updated and /var/.updated in a new deployment, so
    # the ConditionNeedsUpdate units run on its first boot (ostree test
    # admin-upgrade-systemd-update); systemd-update-done.service writes them back.
    UPD=$(systemctl show -p ActiveState --value systemd-update-done.service 2>/dev/null)
    if [ -z "$UPD" ] || [ "$(systemctl show -p LoadState --value systemd-update-done.service 2>/dev/null)" = not-found ]; then
        log_info "systemd-update-done.service is not installed, the update-stamp check does not apply"
    elif [ "$UPD" = active ] && [ -e /etc/.updated ] && [ -e /var/.updated ]; then
        test_result_record PASS "first TO boot ran the update units: systemd-update-done.service active, /etc/.updated and /var/.updated written"
    else
        test_result_record FAIL "systemd-update-done.service is '$UPD' and /etc/.updated or /var/.updated is missing on the first TO boot"
    fi
    # Boot counting: the TO entry must be blessed once the boot completed.
    if [ "$(st boot_tries)" -gt 0 ] 2>/dev/null && [ -d "$OSTREE_BOOT_ENTRIES" ]; then
        waited=0
        ENTRY=$(ostree_boot_entry_for "$KARG")
        while [ "$waited" -lt 120 ]; do
            case "$ENTRY" in
                *+*) ;;
                *) break ;;
            esac
            sleep 5
            waited=$((waited + 5))
            ENTRY=$(ostree_boot_entry_for "$KARG")
        done
        BLESS=$(systemctl show -p ActiveState --value systemd-bless-boot.service 2>/dev/null)
        case "$ENTRY" in
            '') test_result_record FAIL "no boot entry in $OSTREE_BOOT_ENTRIES carries ostree=$KARG" ;;
            *+*) test_result_record FAIL "TO boot entry $ENTRY is still counting tries after ${waited}s (systemd-bless-boot.service '$BLESS'): the boot was not marked good" ;;
            *) test_result_record PASS "TO boot entry $ENTRY is blessed (systemd-bless-boot.service '$BLESS')" ;;
        esac
    fi
    if [ -f "$STATE/failed_from.txt" ]; then
        if systemd_failed_units "$RESULTS_DIR/failed_to.txt"; then
            NEW_FAILED=$(awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !seen[$0]' "$STATE/failed_from.txt" "$RESULTS_DIR/failed_to.txt" | tr '\n' ' ')
            if [ -n "$NEW_FAILED" ]; then
                for unit in $NEW_FAILED; do
                    journalctl -b -u "$unit" -n 20 --no-pager 2>&1
                done
                test_result_record FAIL "units failed on TO that did not fail on FROM: $NEW_FAILED"
            else
                test_result_record PASS "no unit failed on TO that did not fail on FROM (systemd ${SYSTEMD_STATE:-unknown})"
            fi
        else
            test_result_record FAIL "the failed-unit inventory worked on FROM but not on TO"
        fi
    fi
    ls -l "$OSTREE_BOOT_ENTRIES" 2>&1
    if [ "$ROLLBACK" -eq 0 ]; then
        CLEAN_MARKERS=1
        phase_end "" "TO ${TO_BUILD:-build} '$TO_VER' runs after the OSTree update from FROM ${FROM_BUILD:-build} '$(st orig_version)'"
    fi
    IDX=$(ostree_deployment_index "$RESULTS_DIR/status_upgraded.txt" "$ORIG_ID")
    if [ -z "$IDX" ]; then
        CLEAN_MARKERS=1
        phase_end FAIL "the FROM deployment $ORIG_ID is no longer listed, it cannot be rolled back to"
    fi
    ostree_run "$RESULTS_DIR/set_default.txt" "$TIMEOUT_S" admin set-default "$IDX"
    SET_RC=$OSTREE_RC
    status_now upgraded-rolled-back
    FIRST=$(head -n 1 "$RESULTS_DIR/deployments_upgraded-rolled-back.txt" | cut -d'|' -f3)
    if [ "$SET_RC" -ne 0 ] || [ "$FIRST" != "$ORIG_ID" ]; then
        CLEAN_MARKERS=1
        phase_end FAIL "ostree admin set-default $IDX exited $SET_RC and the default deployment is '$FIRST', expected $ORIG_ID"
    fi
    test_result_record PASS "rollback armed: FROM $ORIG_ID is the default deployment again"
    REBOOT_PENDING=1
    phase_end "" "TO '$TO_VER' checked, rolling back to FROM '$(st orig_version)', rebooting in ${DELAY}s; run --phase verify again after the next boot"
fi

# rolledback
CLEAN_MARKERS=1
if [ "$OSTREE_BOOTED_ID" = "$ORIG_ID" ]; then
    test_result_record PASS "the FROM deployment $ORIG_ID is booted again after the rollback"
    if [ "$OSTREE_BOOTED_VERSION" != "$(st orig_version)" ]; then
        test_result_record FAIL "booted version '$OSTREE_BOOTED_VERSION', FROM had '$(st orig_version)'"
    fi
    if [ "$(uname -r)" != "$(st from_kernel)" ]; then
        test_result_record FAIL "running kernel $(uname -r), FROM ran $(st from_kernel)"
    fi
    if [ "$(cat "$MARK_ETC_DIR/marker" 2>/dev/null)" = "$TOKEN" ] && [ "$(cat "$MARK_VAR_DIR/marker" 2>/dev/null)" = "$TOKEN" ]; then
        test_result_record PASS "FROM still has its /etc marker and the shared /var marker"
    else
        test_result_record FAIL "after the rollback the /etc or /var marker is missing or changed"
    fi
else
    test_result_record FAIL "the reboot after the rollback booted $OSTREE_BOOTED_ID, expected FROM $ORIG_ID"
    IDX=$(ostree_deployment_index "$RESULTS_DIR/status_rolledback.txt" "$ORIG_ID")
    if [ -n "$IDX" ] && [ "$IDX" != 0 ]; then
        ostree_run "$RESULTS_DIR/set_default_final.txt" "$TIMEOUT_S" admin set-default "$IDX"
    fi
fi
if [ "$OSTREE_BOOTED_ID" != "$NEW_ID" ]; then
    if ostree_undeploy_recorded "$STATE" "$RESULTS_DIR" rolledback to_csum "$TIMEOUT_S"; then
        test_result_record PASS "the TO deployment ${NEW_ID:-<none>} is removed"
    else
        test_result_record FAIL "the TO deployment $NEW_ID could not be removed"
    fi
    LEFT=$(ostree_deployment_ids "$RESULTS_DIR/deployments_rolledback-after.txt")
    [ -n "$LEFT" ] || LEFT=$(ostree_deployment_ids "$RESULTS_DIR/deployments_rolledback.txt")
    if [ "$LEFT" = "$(st orig_ids)" ]; then
        test_result_record PASS "the deployment list is the FROM one: $LEFT"
    else
        test_result_record FAIL "deployments are '$LEFT', the arm phase had '$(st orig_ids)'"
    fi
fi
for earlier in arm upgraded; do
    if [ "$(st "${earlier}_result")" != PASS ]; then
        test_result_record FAIL "the $earlier step did not pass: $(st "${earlier}_reason")"
    fi
done
phase_end "" "OSTree update FROM ${FROM_BUILD:-build} '$(st orig_version)' to TO ${TO_BUILD:-build} '$TO_VER' and rollback checked"
