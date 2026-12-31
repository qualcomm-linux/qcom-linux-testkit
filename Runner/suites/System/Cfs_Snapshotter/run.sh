#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Replace an earlier result, so that a bootstrap failure is not published as
# that result. test_result_init replaces this file.
if ! echo "Cfs_Snapshotter FAIL" >"./Cfs_Snapshotter.res"; then
    exit 1
fi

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

# busybox 1.38.0, multi-arch index. This copy of the Docker official image is
# used because some lab networks block Docker Hub.
DEFAULT_IMAGE="public.ecr.aws/docker/library/busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
IMAGE="$DEFAULT_IMAGE"
SERVICE_NAME="cfs-snapshotter"
CTR_CONTAINER="cfs-test"
PULL_SECONDS=300

# Set from the daemon's command line.
OCICFS_ROOT=""
CTR_ADDRESS=""

# What cleanup has to undo. Some flags are set before their command runs, so
# that a step that fails halfway is still cleaned up.
CTR_NAMESPACE=""
CTR_IMAGE_PULLED=0
CTR_CONTAINER_CREATED=0
MOUNT_DIR=""
OCICFS_PULL_STARTED=0
OCICFS_REF=""

# usage
# Print supported options to stdout. Returns 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --image REF  fully qualified image pinned by sha256 digest," \
        "               with /bin/sh and sleep" \
        "               (default: $DEFAULT_IMAGE)" \
        "  -h, --help   show this help and exit"
}

# parse_args [OPTIONS...]
# Apply CLI overrides. An empty --image value keeps the default image.
# Exits 2 on an invalid option or image reference, without logging either.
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
                log_error "Unknown option"
                usage
                exit 2
                ;;
        esac
    done
    if ! valid_image "$IMAGE"; then
        log_error "--image needs a fully qualified reference pinned by a sha256 digest"
        usage
        exit 2
    fi
}

# valid_image <ref>
# Succeed for a fully qualified reference pinned by a sha256 digest, such as
# registry.example.com/library/busybox@sha256:<64 hex digits>.
valid_image() {
    case "$1" in
        *[!A-Za-z0-9._:/@-]*|*@*@*|*@)
            return 1
            ;;
    esac
    vi_name="${1%@*}"
    vi_hex="${1#*@sha256:}"
    vi_host="${vi_name%%/*}"
    if [ "$vi_name" = "$1" ] || [ "${#vi_hex}" -ne 64 ] ||
       [ "$vi_host" = "$vi_name" ] || [ -z "${vi_name#*/}" ]; then
        return 1
    fi
    case "$vi_hex" in
        *[!0-9a-f]*)
            return 1
            ;;
    esac
    case "$vi_host" in
        *.*|*:*|localhost)
            return 0
            ;;
    esac
    return 1
}

# store_ref <ref>
# Print the reference ocicfs records for a valid image reference: the tag
# dropped and Docker Hub spelled index.docker.io/library/<name>.
store_ref() {
    sr_name="${1%@*}"
    case "${sr_name##*/}" in
        *:*)
            sr_name="${sr_name%:*}"
            ;;
    esac
    case "$sr_name" in
        docker.io/*/*|index.docker.io/*/*)
            sr_name="index.docker.io/${sr_name#*/}"
            ;;
        docker.io/*|index.docker.io/*)
            sr_name="index.docker.io/library/${sr_name#*/}"
            ;;
    esac
    printf '%s@%s\n' "$sr_name" "${1#*@}"
}

# flag_value <name> <default> [args...]
# Print the last value given to Go flag -<name> in args, or the default.
flag_value() {
    fv_name="$1"
    fv_value="$2"
    shift 2
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -"$fv_name"=*|--"$fv_name"=*)
                fv_value="${1#*=}"
                ;;
            -"$fv_name"|--"$fv_name")
                if [ "$#" -gt 1 ]; then
                    fv_value="$2"
                    shift
                fi
                ;;
        esac
        shift
    done
    printf '%s\n' "$fv_value"
}

# ref_listed <file>
# Succeed when the ocicfs ls output in file lists $OCICFS_REF.
ref_listed() {
    awk -v ref="$OCICFS_REF" '$1 == ref { found = 1 } END { exit !found }' "$1"
}

# is_mounted <dir>
# Succeed when dir is a mount point in this mount namespace.
is_mounted() {
    awk -v dir="$1" '$5 == dir { found = 1 } END { exit !found }' /proc/self/mountinfo
}

# wait_for_uplink <seconds>
# Wait until an interface has a usable IPv4 address, without changing the
# network configuration. Returns 1 if none has one by the deadline.
wait_for_uplink() {
    wu_waited=0
    while :; do
        check_network_status_rc
        if [ "$?" -ne 1 ]; then
            if [ "$wu_waited" -gt 0 ]; then
                log_info "Network uplink appeared after ${wu_waited}s"
            fi
            return 0
        fi
        if [ "$wu_waited" -ge "$1" ]; then
            return 1
        fi
        if [ "$wu_waited" -eq 0 ]; then
            log_info "Waiting up to ${1}s for a network uplink with IPv4"
        fi
        sleep 1
        wu_waited=$((wu_waited + 1))
    done
}

# replay_log <label> <file>
# Log the last 60 lines of a file, which keeps ctr's pull progress short.
# < and > are replaced, so that the output cannot form a LAVA signal.
replay_log() {
    tail -n 60 "$2" | tr '<>' '()' | while IFS= read -r rl_line || [ -n "$rl_line" ]; do
        log_info "[$1] $rl_line"
    done
}

# run_logged <log-name> <seconds> <command> [args...]
# Run a command under a deadline with stdout and stderr in ./<log-name>.log,
# then replay that log. Returns the command status, or 124 when the deadline
# expired.
run_logged() {
    rl_name="$1"
    rl_log="$PWD/$1.log"
    rl_seconds="$2"
    shift 2
    run_with_bounded_timeout "$rl_seconds" "$@" >"$rl_log" 2>&1
    rl_status=$?
    if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
        log_warn "$rl_name exceeded its ${rl_seconds}-second deadline"
        rl_status=124
    fi
    replay_log "$rl_name" "$rl_log"
    return "$rl_status"
}

# fail_check <message>
# Record a failed check and finish the testcase, running cleanup.
fail_check() {
    test_result_record FAIL "$1"
    # Errors inside the daemons show only in their journals.
    if command -v journalctl >/dev/null 2>&1; then
        run_logged journal 30 journalctl --no-pager -n 40 -u containerd -u "$SERVICE_NAME"
    fi
    test_result_finish
}

# cleanup
# Remove what this run created: the container and its task, the image and
# the containerd namespace, the ocicfs mount and its directory, and the
# ocicfs reference if the pull added it. Each step runs once. Returns 1 if
# any step fails.
cleanup() {
    cleanup_failed=0

    if [ "$CTR_CONTAINER_CREATED" -eq 1 ]; then
        # The task may never have started, so a failure here is ignored.
        run_logged cleanup-task-rm 30 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" task rm -f "$CTR_CONTAINER"
        # ctr run can fail before it creates the container.
        if run_logged cleanup-container-rm 30 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" container rm "$CTR_CONTAINER" ||
            grep -q 'not found' "$PWD/cleanup-container-rm.log"; then
            CTR_CONTAINER_CREATED=0
        else
            log_fail "Could not remove container $CTR_CONTAINER"
            cleanup_failed=1
        fi
    fi

    if [ "$CTR_IMAGE_PULLED" -eq 1 ]; then
        if run_logged cleanup-image-rm 60 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" image rm --sync "$IMAGE"; then
            CTR_IMAGE_PULLED=0
        else
            log_fail "Could not remove image $IMAGE from namespace $CTR_NAMESPACE"
            cleanup_failed=1
        fi
    fi

    # A pull cut off by its deadline leaves a lease that holds the blobs it
    # fetched, and the namespace cannot be removed while they remain.
    if [ -n "$CTR_NAMESPACE" ] && [ "$cleanup_failed" -eq 0 ]; then
        if run_logged cleanup-leases-ls 30 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" leases ls -q; then
            while IFS= read -r cl_lease; do
                if ! run_logged cleanup-lease-rm 60 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" leases rm --sync "$cl_lease" </dev/null; then
                    log_fail "Could not remove lease $cl_lease from namespace $CTR_NAMESPACE"
                    cleanup_failed=1
                fi
            done <"$PWD/cleanup-leases-ls.log"
        else
            log_fail "Could not list the leases of namespace $CTR_NAMESPACE"
            cleanup_failed=1
        fi
    fi

    if [ -n "$CTR_NAMESPACE" ] && [ "$cleanup_failed" -eq 0 ]; then
        if run_logged cleanup-namespace-rm 30 ctr --address "$CTR_ADDRESS" namespaces rm "$CTR_NAMESPACE"; then
            CTR_NAMESPACE=""
        else
            log_fail "Could not remove containerd namespace $CTR_NAMESPACE"
            cleanup_failed=1
        fi
    fi

    if [ -n "$MOUNT_DIR" ] && is_mounted "$MOUNT_DIR"; then
        if ! run_logged cleanup-unmount 60 ocicfs --root "$OCICFS_ROOT" unmount "$MOUNT_DIR"; then
            log_fail "Could not unmount $MOUNT_DIR"
            cleanup_failed=1
        fi
    fi
    if [ -n "$MOUNT_DIR" ] && ! is_mounted "$MOUNT_DIR"; then
        if rmdir "$MOUNT_DIR"; then
            MOUNT_DIR=""
        else
            log_fail "Could not remove $MOUNT_DIR"
            cleanup_failed=1
        fi
    fi

    # Remove the image's reference only if the pull added it. Other new
    # references belong to whoever else pulls into the store meanwhile.
    if [ "$OCICFS_PULL_STARTED" -eq 1 ]; then
        if ! run_logged cleanup-ocicfs-ls 30 ocicfs --root "$OCICFS_ROOT" ls; then
            log_fail "Could not list the ocicfs references"
            cleanup_failed=1
        elif ref_listed "$PWD/cleanup-ocicfs-ls.log" && ! ref_listed "$PWD/ocicfs-ls.log"; then
            if run_logged cleanup-ocicfs-remove 60 ocicfs --root "$OCICFS_ROOT" remove "$OCICFS_REF"; then
                OCICFS_PULL_STARTED=0
            else
                log_fail "Could not remove ocicfs reference $OCICFS_REF"
                cleanup_failed=1
            fi
        else
            OCICFS_PULL_STARTED=0
        fi
    fi

    return "$cleanup_failed"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
runner_install_bounded_timeout_cleanup

parse_args "$@"
OCICFS_REF=$(store_ref "$IMAGE")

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

# The test can start before an interface gets its address.
if ! wait_for_uplink 60; then
    for net_iface in $(get_ethernet_interfaces) $(get_wifi_interface); do
        net_log_iface_snapshot "$net_iface"
    done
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
# Check with the running daemon's flags, which also name the ocicfs store and
# the containerd socket that the remaining checks use.
if ! run_logged main-pid 30 systemctl show -p MainPID "$SERVICE_NAME"; then
    fail_check "systemctl show $SERVICE_NAME failed"
fi
DAEMON_PID=$(sed -n 's/^MainPID=//p' "$PWD/main-pid.log")
case "$DAEMON_PID" in
    ''|*[!0-9]*|0)
        fail_check "$SERVICE_NAME has no main process"
        ;;
esac
if ! tr '\0' '\n' <"/proc/$DAEMON_PID/cmdline" >"$PWD/daemon-cmdline.log"; then
    fail_check "Could not read the command line of $SERVICE_NAME"
fi
set --
while IFS= read -r arg; do
    set -- "$@" "$arg"
done <"$PWD/daemon-cmdline.log"
if [ "$#" -eq 0 ]; then
    fail_check "$SERVICE_NAME exited while its command line was read"
fi
shift
OCICFS_ROOT=$(flag_value ocicfs-root /var/lib/ocicfs "$@")
CTR_ADDRESS=$(flag_value containerd-address /run/containerd/containerd.sock "$@")
log_info "ocicfs store $OCICFS_ROOT, containerd socket $CTR_ADDRESS"
if ! run_logged check 60 containerd-cfs-grpc -check "$@"; then
    fail_check "containerd-cfs-grpc -check failed"
fi
test_result_record PASS "containerd-cfs-grpc -check passed"

# ---------- 3. Snapshotter registered ----------
if ! run_logged plugins 30 ctr --address "$CTR_ADDRESS" plugins ls; then
    fail_check "ctr plugins ls failed"
fi
if ! awk '$1 == "io.containerd.snapshotter.v1" && $2 == "cfs" && $NF == "ok" { found = 1 } END { exit !found }' "$PWD/plugins.log"; then
    fail_check "containerd does not list the cfs snapshotter as ok"
fi
test_result_record PASS "containerd lists the cfs snapshotter as ok"

# ---------- 4. ocicfs pull ----------
if ! run_logged ocicfs-ls 30 ocicfs --root "$OCICFS_ROOT" ls; then
    fail_check "ocicfs ls failed"
fi
log_info "Pulling $IMAGE with ocicfs"
OCICFS_PULL_STARTED=1
if ! run_logged ocicfs-pull "$PULL_SECONDS" ocicfs --root "$OCICFS_ROOT" pull "$IMAGE"; then
    fail_check "ocicfs pull $IMAGE failed"
fi
test_result_record PASS "ocicfs pulled $OCICFS_REF"

# ---------- 5. ocicfs mount and read ----------
if ! MOUNT_DIR=$(mktemp -d "$(pwd -P)/cfs-test.XXXXXX"); then
    MOUNT_DIR=""
    fail_check "Could not create a mount directory in $PWD"
fi
if ! run_logged ocicfs-mount 60 ocicfs --root "$OCICFS_ROOT" mount "$IMAGE" "$MOUNT_DIR"; then
    fail_check "ocicfs mount $IMAGE failed"
fi
if ! run_logged chroot 30 chroot "$MOUNT_DIR" /bin/sh -c 'echo cfs-snapshotter-ok' ||
   ! grep -qx 'cfs-snapshotter-ok' "$PWD/chroot.log"; then
    fail_check "Could not run /bin/sh from the ocicfs mount"
fi
if ! run_logged ocicfs-unmount 60 ocicfs --root "$OCICFS_ROOT" unmount "$MOUNT_DIR"; then
    fail_check "ocicfs unmount failed"
fi
test_result_record PASS "ocicfs mounted the image and ran /bin/sh from it"

# ---------- 6. Container on cfs ----------
# A namespace of its own, which create refuses if it exists, so that
# everything in it belongs to this run. Its name reuses the unique suffix of
# the mount directory.
CTR_NAMESPACE="cfs-test-${MOUNT_DIR##*.}"
run_logged ctr-namespace 30 ctr --address "$CTR_ADDRESS" namespaces create "$CTR_NAMESPACE"
case "$?" in
    0)
        ;;
    124)
        fail_check "Creating containerd namespace $CTR_NAMESPACE timed out"
        ;;
    *)
        CTR_NAMESPACE=""
        fail_check "Could not create a containerd namespace of this run"
        ;;
esac
CTR_IMAGE_PULLED=1
if ! run_logged ctr-pull "$PULL_SECONDS" ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" image pull --snapshotter cfs "$IMAGE"; then
    fail_check "ctr image pull --snapshotter cfs $IMAGE failed"
fi
CTR_CONTAINER_CREATED=1
if ! run_logged ctr-run 60 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" run -d --snapshotter cfs "$IMAGE" "$CTR_CONTAINER" sleep 300; then
    fail_check "Could not start a container on the cfs snapshotter"
fi
if ! run_logged ctr-task-ls 30 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" task ls; then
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
if ! run_logged ocicfs-version 30 ocicfs --root "$OCICFS_ROOT" version; then
    fail_check "ocicfs version failed"
fi
VERITY_STATE=$(sed -n 's/^verity: \([a-z]*\).*/\1/p' "$PWD/ocicfs-version.log")
if [ "$VERITY_STATE" != enabled ]; then
    test_result_record SKIP "ocicfs reports verity '${VERITY_STATE:-unknown}'; not checking the root overlay for verity=require"
else
    if ! cp "/proc/$TASK_PID/mountinfo" "$PWD/container-mountinfo.log"; then
        fail_check "Could not read the container's mountinfo"
    fi
    replay_log container-mountinfo "$PWD/container-mountinfo.log"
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

# ---------- 8. Container root is writable ----------
if ! run_logged ctr-write 30 ctr --address "$CTR_ADDRESS" -n "$CTR_NAMESPACE" task exec --exec-id cfs-write "$CTR_CONTAINER" \
        /bin/sh -c 'echo cfs-write-ok >/cfs-write-test && cat /cfs-write-test' ||
   ! grep -qx 'cfs-write-ok' "$PWD/ctr-write.log"; then
    fail_check "Could not write a file in the container's root and read it back"
fi
test_result_record PASS "The container wrote a file in its root and read it back"

log_info "Completed $TESTNAME test"
test_result_finish
