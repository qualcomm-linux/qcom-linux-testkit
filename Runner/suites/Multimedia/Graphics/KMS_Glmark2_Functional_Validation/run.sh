#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Functional validation of glmark2-es2-drm on the msm KMS display, onscreen and --off-screen.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="KMS_Glmark2_Functional_Validation"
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
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    echo "$TESTNAME FAIL" >"$RES_FILE" 2>/dev/null || true
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_display.sh"
if [ -r "$TOOLS/lib_pkg_provider.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_pkg_provider.sh"
fi
if [ -r "$TOOLS/lib_module_reload.sh" ]; then
    # shellcheck disable=SC1090,SC1091
    . "$TOOLS/lib_module_reload.sh"
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_kms_glmark2.sh"

LC_ALL=C
export LC_ALL

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
TEST_RESULT_CLEANUP=kmsg_cleanup
export TEST_RESULT_CLEANUP
trap kmsg_on_signal HUP INT TERM

usage() {
    cat <<EOF2
Usage: ${0##*/} [options]

Stops Weston like KMSCube, runs the bounded scene list onscreen and --off-screen,
checks hardware renderer, per-scene FPS, numeric score, CRTC mode and kernel
faults, then restores Weston.

Common options:
  --duration SECONDS   Per-scene duration, default 5
  --scenes LIST        Comma-separated glmark2 scenes, default build,texture,shading,bump
  --timeout SECONDS    Per-run deadline, default auto (duration x scenes + 60)
  --binary NAME        glmark2 binary, default glmark2-es2-drm
  --variants LIST      onscreen, offscreen or both (comma separated), default both
  -h, --help           Show this help
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            kmsg_parse_opt "$@"
            kp_rc=$?
            if [ "$kp_rc" -eq 1 ]; then
                usage
                test_result_finish FAIL "unknown option: $1"
            elif [ "$kp_rc" -eq 2 ]; then
                usage
                test_result_finish FAIL "$KMSG_OPT_ERR"
            fi
            shift "$KMSG_OPT_SHIFT"
            continue
            ;;
    esac
    shift
done

if ! kmsg_validate_config; then
    test_result_finish FAIL "invalid configuration: $KMSG_CFG_ERR"
fi


case " $KMSG_VARIANTS " in
    *" onscreen "*) kp_need_conn=1 ;;
    *) kp_need_conn=0 ;;
esac
OUTDIR="$PWD/results/$TESTNAME"
rm -rf "$OUTDIR"
log_info "-------------------------------------------------------------------"
log_info "---------------- Starting $TESTNAME testcase ----------------"

kmsg_prepare "$TESTNAME" "$OUTDIR" "$kp_need_conn"
kmsg_display_acquire

for variant in $KMSG_VARIANTS; do
    log_info "=== variant: $variant ==="
    kmsg_exec "$variant" "$variant"
    kmsg_note_mode "$variant"
    if [ -n "$KMSG_FAIL" ]; then
        test_result_record FAIL "$variant: $KMSG_FAIL"
    else
        test_result_record PASS "$variant: renderer='$KMSG_RENDERER' score=$KMSG_SCORE scenes=$KMSG_SCENE_COUNT"
    fi
done

kmsg_record_mode_skips

if ! kmsg_display_release; then
    test_result_record FAIL "display runtime not restored: $KMSG_REL_MSG"
else
    test_result_record PASS "compositor restored and reachable (or was not running)"
fi

test_result_finish
