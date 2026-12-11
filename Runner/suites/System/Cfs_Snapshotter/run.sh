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

TESTNAME="Cfs_Snapshotter"
RES_FILE="./$TESTNAME.res"

# busybox 1.38.0, multi-arch index.
DEFAULT_IMAGE="docker.io/library/busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
IMAGE="$DEFAULT_IMAGE"
SERVICE_NAME="cfs-snapshotter"
CTR_NAMESPACE="cfs-test"
CTR_CONTAINER="cfs-test"
MOUNT_DIR="$PWD/rootfs"
PULL_SECONDS=300

# What cleanup has to undo. Some flags are set before their command runs, so
# that a step that fails halfway is still cleaned up.
CTR_NAMESPACE_USED=0
CTR_IMAGE_PULLED=0
CTR_CONTAINER_CREATED=0
MOUNT_DIR_CREATED=0
OCICFS_MOUNTED=0
OCICFS_REF_CREATED=""

# usage
# Print supported options to stdout. Returns 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --image REF  digest-pinned image with /bin/sh and sleep" \
        "               (default: $DEFAULT_IMAGE)" \
        "  -h, --help   show this help and exit"
}

# parse_args [OPTIONS...]
# Apply CLI overrides. An empty --image value keeps the default image.
# Exits 2 on an invalid option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --image)
                if [ "$#" -lt 2 ]; then
                    usage
                    exit 2
                fi
                if [ -n "$2" ]; then
                    IMAGE="$2"
                fi
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                usage
                exit 2
                ;;
        esac
    done
}

# run_logged <log-name> <seconds> <command> [args...]
# Run a command under a deadline with stdout and stderr in ./<log-name>.log,
# then replay the last 60 lines of that log, which keeps ctr's pull progress
# short. Returns the command status, or 124 when the deadline expired.
run_logged() {
    rl_name="$1"
    rl_log="$PWD/$1.log"
    rl_seconds="$2"
    shift 2
    run_with_bounded_timeout "$rl_seconds" "$@" >"$rl_log" 2>&1
    rl_status=$?
    if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
        log_warn "$* exceeded its ${rl_seconds}-second deadline"
        rl_status=124
    fi
    tail -n 60 "$rl_log" | while IFS= read -r rl_line || [ -n "$rl_line" ]; do
        log_info "[$rl_name] $rl_line"
    done
    return "$rl_status"
}

# fail_check <message>
# Record a failed check and finish the testcase, running cleanup.
fail_check() {
    test_result_record FAIL "$1"
    test_result_finish
}

# cleanup
# Remove what this run created: the container and its task, the image and
# the containerd namespace, the ocicfs mount and its directory, and the
# ocicfs reference if the pull created it. Each step runs once. Returns 1 if
# any step fails.
cleanup() {
    cleanup_failed=0

    if [ "$CTR_CONTAINER_CREATED" -eq 1 ]; then
        # The task may never have started, so a failure here is ignored.
        run_logged cleanup-task-rm 30 ctr -n "$CTR_NAMESPACE" task rm -f "$CTR_CONTAINER"
        if run_logged cleanup-container-rm 30 ctr -n "$CTR_NAMESPACE" container rm "$CTR_CONTAINER"; then
            CTR_CONTAINER_CREATED=0
        else
            log_fail "Could not remove container $CTR_CONTAINER"
            cleanup_failed=1
        fi
    fi

    if [ "$CTR_IMAGE_PULLED" -eq 1 ]; then
        if run_logged cleanup-image-rm 60 ctr -n "$CTR_NAMESPACE" image rm --sync "$IMAGE"; then
            CTR_IMAGE_PULLED=0
        else
            log_fail "Could not remove image $IMAGE from namespace $CTR_NAMESPACE"
            cleanup_failed=1
        fi
    fi

    if [ "$CTR_NAMESPACE_USED" -eq 1 ] && [ "$cleanup_failed" -eq 0 ]; then
        if run_logged cleanup-namespace-rm 30 ctr namespaces rm "$CTR_NAMESPACE"; then
            CTR_NAMESPACE_USED=0
        else
            log_fail "Could not remove containerd namespace $CTR_NAMESPACE"
            cleanup_failed=1
        fi
    fi

    if [ "$OCICFS_MOUNTED" -eq 1 ]; then
        if run_logged cleanup-unmount 60 ocicfs unmount "$MOUNT_DIR"; then
            OCICFS_MOUNTED=0
        else
            log_fail "Could not unmount $MOUNT_DIR"
            cleanup_failed=1
        fi
    fi

    if [ "$MOUNT_DIR_CREATED" -eq 1 ] && [ "$OCICFS_MOUNTED" -eq 0 ]; then
        if rmdir "$MOUNT_DIR"; then
            MOUNT_DIR_CREATED=0
        else
            log_fail "Could not remove $MOUNT_DIR"
            cleanup_failed=1
        fi
    fi

    if [ -n "$OCICFS_REF_CREATED" ]; then
        if run_logged cleanup-ocicfs-remove 60 ocicfs remove "$OCICFS_REF_CREATED"; then
            OCICFS_REF_CREATED=""
        else
            log_fail "Could not remove ocicfs reference $OCICFS_REF_CREATED"
            cleanup_failed=1
        fi
    fi

    return "$cleanup_failed"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
runner_install_bounded_timeout_cleanup

parse_args "$@"

log_info "Starting $TESTNAME test with image $IMAGE"

# ---------- Applicability ----------
if ! command -v containerd-cfs-grpc >/dev/null 2>&1; then
    test_result_finish SKIP "containerd-cfs-grpc is not installed; this image does not ship cfs-snapshotter"
fi

if ! systemd_service_is_applicable; then
    test_result_finish SKIP "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
fi

run_logged is-enabled 30 systemctl is-enabled "$SERVICE_NAME"
ENABLED_STATUS=$?
if [ "$ENABLED_STATUS" -eq 124 ]; then
    fail_check "systemctl is-enabled $SERVICE_NAME timed out"
fi
if [ "$ENABLED_STATUS" -ne 0 ]; then
    test_result_finish SKIP "$SERVICE_NAME service is not enabled on this image"
fi

for tool in ocicfs mkcomposefs ctr; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        fail_check "$SERVICE_NAME is enabled but $tool is not installed"
    fi
done

check_network_status_rc
if [ "$?" -eq 1 ]; then
    test_result_finish SKIP "No network uplink with IPv4; the test pulls $IMAGE from its registry"
fi

# A registry's TLS certificates are rejected while the clock is unset, so
# give time synchronization a bounded chance to finish.
if ! wait_for_time_sync 60; then
    log_warn "System clock is not synchronized; the registry's TLS certificates may be rejected"
fi

# ---------- 1. Daemon is running ----------
if ! run_logged is-active 30 systemctl is-active "$SERVICE_NAME"; then
    fail_check "$SERVICE_NAME service is enabled but not active"
fi
test_result_record PASS "$SERVICE_NAME service is active"

# ---------- 2. Prerequisites ----------
if ! run_logged check 60 containerd-cfs-grpc -check; then
    fail_check "containerd-cfs-grpc -check failed"
fi
test_result_record PASS "containerd-cfs-grpc -check passed"

# ---------- 3. Snapshotter registered ----------
if ! run_logged plugins 30 ctr plugins ls; then
    fail_check "ctr plugins ls failed"
fi
if ! awk '$1 == "io.containerd.snapshotter.v1" && $2 == "cfs" && $NF == "ok" { found = 1 } END { exit !found }' "$PWD/plugins.log"; then
    fail_check "containerd does not list the cfs snapshotter as ok"
fi
test_result_record PASS "containerd lists the cfs snapshotter as ok"

# ---------- 4. ocicfs pull ----------
if ! run_logged ocicfs-ls 30 ocicfs ls; then
    fail_check "ocicfs ls failed"
fi
log_info "Pulling $IMAGE with ocicfs"
run_with_bounded_timeout "$PULL_SECONDS" ocicfs pull "$IMAGE" >"$PWD/ocicfs-pull.out" 2>"$PWD/ocicfs-pull.log"
PULL_STATUS=$?
log_file_with_label "ocicfs-pull" "$PWD/ocicfs-pull.log"
log_file_with_label "ocicfs-pull" "$PWD/ocicfs-pull.out"
if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
    fail_check "ocicfs pull $IMAGE exceeded its ${PULL_SECONDS}-second deadline"
fi
if [ "$PULL_STATUS" -ne 0 ]; then
    fail_check "ocicfs pull $IMAGE failed"
fi
# The first field of the pull output is the reference the store records.
# Cleanup removes it only if it was not in the store before the pull.
PULLED_REF=$(awk 'NR == 1 { print $1 }' "$PWD/ocicfs-pull.out")
if [ -z "$PULLED_REF" ]; then
    fail_check "ocicfs pull printed no reference"
fi
if ! awk -v ref="$PULLED_REF" '$1 == ref { found = 1 } END { exit !found }' "$PWD/ocicfs-ls.log"; then
    OCICFS_REF_CREATED="$PULLED_REF"
fi
test_result_record PASS "ocicfs pulled $PULLED_REF"

# ---------- 5. ocicfs mount and read ----------
if [ ! -d "$MOUNT_DIR" ]; then
    if ! mkdir "$MOUNT_DIR"; then
        fail_check "Could not create $MOUNT_DIR"
    fi
    MOUNT_DIR_CREATED=1
fi
if ! run_logged ocicfs-mount 60 ocicfs mount "$IMAGE" "$MOUNT_DIR"; then
    fail_check "ocicfs mount $IMAGE failed"
fi
OCICFS_MOUNTED=1
if ! run_logged chroot 30 chroot "$MOUNT_DIR" /bin/sh -c 'echo cfs-snapshotter-ok' ||
   ! grep -qx 'cfs-snapshotter-ok' "$PWD/chroot.log"; then
    fail_check "Could not run /bin/sh from the ocicfs mount"
fi
if ! run_logged ocicfs-unmount 60 ocicfs unmount "$MOUNT_DIR"; then
    fail_check "ocicfs unmount failed"
fi
OCICFS_MOUNTED=0
test_result_record PASS "ocicfs mounted the image and ran /bin/sh from it"

# ---------- 6. Container on cfs ----------
CTR_NAMESPACE_USED=1
if ! run_logged ctr-pull "$PULL_SECONDS" ctr -n "$CTR_NAMESPACE" image pull --snapshotter cfs "$IMAGE"; then
    fail_check "ctr image pull --snapshotter cfs $IMAGE failed"
fi
CTR_IMAGE_PULLED=1
CTR_CONTAINER_CREATED=1
if ! run_logged ctr-run 60 ctr -n "$CTR_NAMESPACE" run -d --snapshotter cfs "$IMAGE" "$CTR_CONTAINER" sleep 300; then
    fail_check "Could not start a container on the cfs snapshotter"
fi
if ! run_logged ctr-task-ls 30 ctr -n "$CTR_NAMESPACE" task ls; then
    fail_check "ctr task ls failed"
fi
TASK_PID=$(awk -v name="$CTR_CONTAINER" '$1 == name && $3 == "RUNNING" { print $2 }' "$PWD/ctr-task-ls.log")
case "$TASK_PID" in
    ''|*[!0-9]*|0)
        fail_check "The container's task is not running"
        ;;
esac
test_result_record PASS "Container runs on the cfs snapshotter, task pid $TASK_PID"

# ---------- 7. fs-verity enforced ----------
if ! run_logged ocicfs-version 30 ocicfs version; then
    fail_check "ocicfs version failed"
fi
VERITY_STATE=$(sed -n 's/^verity: \([a-z]*\).*/\1/p' "$PWD/ocicfs-version.log")
if [ "$VERITY_STATE" != enabled ]; then
    test_result_record SKIP "ocicfs reports verity '${VERITY_STATE:-unknown}'; not checking the root overlay for verity=require"
else
    if ! cp "/proc/$TASK_PID/mountinfo" "$PWD/container-mountinfo.log"; then
        fail_check "Could not read the container's mountinfo"
    fi
    log_file_with_label "container-mountinfo" "$PWD/container-mountinfo.log"
    # Fields after the " - " separator: fstype, source, super options.
    if ! awk '
        $5 == "/" {
            for (i = 7; i <= NF; i++) {
                if ($i == "-") {
                    break
                }
            }
            if ($(i + 1) == "overlay" && ("," $(i + 3) ",") ~ /,verity=require,/) {
                found = 1
            }
        }
        END {
            exit !found
        }
    ' "$PWD/container-mountinfo.log"; then
        fail_check "The container's root is not an overlay mounted with verity=require"
    fi
    test_result_record PASS "The container's root overlay is mounted with verity=require"
fi

log_info "Completed $TESTNAME test"
test_result_finish
