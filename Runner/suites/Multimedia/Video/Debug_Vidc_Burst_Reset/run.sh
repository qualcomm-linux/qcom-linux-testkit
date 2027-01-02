#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Temporary debug experiment, not a product test. It grades one hypothesis
# about a SoC reset seen at a burst of V4L2 encoder session setups: PASS means
# this arm's outcome matched the hypothesis, never that the code under test
# passed. A SoC reset ends the job before the verdict line; the job itself
# (Incomplete with an XBL RamDump banner) is then the arm's outcome.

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_rf.sh"

TESTNAME="Debug_Vidc_Burst_Reset"
RES_FILE="$PWD/$TESTNAME.res"

ARM="B"
APP=""
APP_DIR=""
TRIALS=""
GAP_MS=""
SESSIONS=""
SETTLE_S="5"
CODEC="avc"
WIDTH=1280
HEIGHT=720
FRAMES=20
# shellcheck disable=SC2034 # TIMEOUT and MIN_PSNR are read by lib_video_rf.sh
TIMEOUT=300
# shellcheck disable=SC2034
MIN_PSNR=25

usage() {
    cat <<EOT
Usage: $0 [options]
Temporary debug experiment: one solo encode plus hardware decode, a gap, then a
burst of encoder session setups configured like the rotate/flip session probe.
  --arm A..F       A: the Video_V4L2_Encode_Rotate_Flip_Concurrency suite as built
                   B: gap 200 ms, 4 sessions, 5 trials
                   C: gap 3000 ms (the core power collapses first), 4 sessions, 5 trials
                   D: gap 200 ms, 32 sessions, 3 trials
                   E: as C with msm_vidc_debug bit 0x100 set (SW_PC_DELAY x4 = 6 s,
                      no extra prints), so the 3 s gap meets a powered core
                   F: as B, after the open-only instance probe (open until refused, close all)
  --trials <n> --gap-ms <ms> --sessions <n> --settle <s>  override the arm values
  --app <path> --app-dir <dir>  iris_v4l2_test, as the rotate/flip suites
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
    esac
    if [ "$#" -lt 2 ]; then
        echo "[ERROR] missing value for $1" >&2
        exit 1
    fi
    case "$1" in
        --arm) ARM="$2" ;;
        --trials) TRIALS="$2" ;;
        --gap-ms) GAP_MS="$2" ;;
        --sessions) SESSIONS="$2" ;;
        --settle) SETTLE_S="$2" ;;
        --app) APP="$2" ;;
        --app-dir) APP_DIR="$2" ;;
        *) echo "[ERROR] unknown option $1" >&2; exit 1 ;;
    esac
    shift 2
done

case "$ARM" in
    A) A_DESC="the rotate/flip concurrency suite as built" ;;
    B) A_TRIALS=5; A_GAP=200; A_N=4; A_PC=default; A_DESC="burst of 4 sessions 200 ms after a decode closed" ;;
    C) A_TRIALS=5; A_GAP=3000; A_N=4; A_PC=default; A_DESC="burst of 4 sessions 3000 ms after a decode closed, after a power collapse" ;;
    D) A_TRIALS=3; A_GAP=200; A_N=32; A_PC=default; A_DESC="burst of 32 sessions 200 ms after a decode closed" ;;
    E) A_TRIALS=5; A_GAP=3000; A_N=4; A_PC=long; A_DESC="burst of 4 sessions 3000 ms after a decode closed, power collapse delayed to 6 s" ;;
    F) A_TRIALS=5; A_GAP=200; A_N=4; A_PC=default; A_OPENCAP=1; A_DESC="as B after the open-only instance probe held and closed every instance, as the concurrency suite does first" ;;
    *) echo "[ERROR] --arm must be A, B, C, D, E or F, got $ARM" >&2; exit 1 ;;
esac
TRIALS=${TRIALS:-${A_TRIALS:-1}}
GAP_MS=${GAP_MS:-${A_GAP:-0}}
SESSIONS=${SESSIONS:-${A_N:-0}}
PC_MODE=${A_PC:-default}

test_result_init "${TESTNAME}_$ARM" "$RES_FILE" || exit 1

HB_PID=""
PRINTK_OLD=""
VIDC_PARAM=""
VIDC_OLD=""
burst_cleanup() {
    if [ -n "$HB_PID" ]; then
        kill "$HB_PID" 2>/dev/null || true
        HB_PID=""
    fi
    if [ -n "$VIDC_OLD" ] && [ -n "$VIDC_PARAM" ]; then
        log_info "restore $VIDC_PARAM=$VIDC_OLD"
        printf '%s\n' "$VIDC_OLD" >"$VIDC_PARAM" 2>/dev/null || true
        VIDC_OLD=""
    fi
    if [ -n "$PRINTK_OLD" ]; then
        log_info "restore /proc/sys/kernel/printk=$PRINTK_OLD"
        printf '%s\n' "$PRINTK_OLD" >/proc/sys/kernel/printk 2>/dev/null || true
        PRINTK_OLD=""
    fi
    return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=burst_cleanup
trap 'test_result_finish FAIL "interrupted by signal, arm $ARM did not complete"' HUP INT TERM

log_info "Temporary debug experiment $TESTNAME arm=$ARM ($A_DESC): trials=$TRIALS gap_ms=$GAP_MS sessions=$SESSIONS settle_s=$SETTLE_S pc_mode=$PC_MODE kernel=$(uname -r)"
log_info "DIAG reference: code under test (as built) FAILS on qcs9100-ride overlay: SoC reset (XBL RamDump) at the session probe, LAVA jobs 780491, 772096, 773854, 775517; this arm grades the burst-after-close hypothesis"

# printk 7 so every msm_vidc line (the driver prints all levels through
# pr_info) reaches the console before a hang.
PRINTK_OLD=$(tr -s '\t ' ' ' </proc/sys/kernel/printk 2>/dev/null || true)
if printf '7 4 1 7\n' >/proc/sys/kernel/printk 2>/dev/null; then
    log_info "printk: was [$PRINTK_OLD], now [$(tr -s '\t ' ' ' </proc/sys/kernel/printk)]"
else
    test_result_finish FAIL "cannot raise /proc/sys/kernel/printk to 7 (was [$PRINTK_OLD]): the experiment needs the msm_vidc console lines"
fi

for vp in /sys/module/*/parameters/msm_vidc_debug; do
    [ -r "$vp" ] && VIDC_PARAM="$vp" && break
done
FW_PARAM="${VIDC_PARAM%/msm_vidc_debug}/msm_fw_debug"
log_info "msm_vidc params: ${VIDC_PARAM:-none}=$(cat "$VIDC_PARAM" 2>/dev/null) ${FW_PARAM}=$(cat "$FW_PARAM" 2>/dev/null)"
if ! mountpoint -q /sys/kernel/debug 2>/dev/null; then
    mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
fi
dbg_list=""
for dbg_e in /sys/kernel/debug/msm_vidc/*; do
    [ -e "$dbg_e" ] && dbg_list="$dbg_list ${dbg_e##*/}"
done
log_info "debugfs msm_vidc:${dbg_list:- none}"
log_file_with_label "CORE-INFO" /sys/kernel/debug/msm_vidc/core/info 10

if ! vrf_prepare "$APP" "$APP_DIR"; then
    test_result_finish FAIL "experiment could not run: $VRF_WHY"
fi
VRF_NODE=$(vrf_find_node | awk '{ print $1 }')
if [ -z "$VRF_NODE" ]; then
    test_result_finish FAIL "experiment could not run: no encoder node answers QUERYCTRL for rotate/hflip/vflip"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
log_info "app=$VRF_APP node=$VRF_NODE artifacts=$OUT_DIR"

# a 1 s heartbeat bounds the hang time on the console
(
    while :; do
        printf '[HB] up=%s\n' "$(cut -d' ' -f1 /proc/uptime)"
        sleep 1
    done
) &
HB_PID=$!

if [ "$ARM" = A ]; then
    cc_dir="$SCRIPT_DIR/../Video_V4L2_Encode_Rotate_Flip_Concurrency"
    log_info "[run] cd $cc_dir && ./run.sh ${APP:+--app $APP} ${APP_DIR:+--app-dir $APP_DIR} --codecs 'avc hevc' --resolutions 1280x720 --frames 20 --mix '0:0:0 90:0:0 180:1:0 270:0:1' --min-psnr 25 --timeout 300"
    (
        cd "$cc_dir" || exit 1
        ./run.sh ${APP:+--app "$APP"} ${APP_DIR:+--app-dir "$APP_DIR"} --codecs "avc hevc" --resolutions 1280x720 \
            --frames 20 --mix "0:0:0 90:0:0 180:1:0 270:0:1" --min-psnr 25 --timeout 300
    ) || true
    cc_res=$(head -n 1 "$cc_dir/Video_V4L2_Encode_Rotate_Flip_Concurrency.res" 2>/dev/null)
    log "DIAG" "code under test (as built): did not reset on this boot, suite result [${cc_res:-none}]"
    test_result_finish FAIL "diagnosis not reproduced: the as-built concurrency suite ran to its end without a SoC reset on this boot"
fi

if [ "$PC_MODE" = long ]; then
    if [ -z "$VIDC_PARAM" ] || [ ! -w "$VIDC_PARAM" ]; then
        test_result_finish FAIL "arm E could not run: msm_vidc_debug module parameter not writable (${VIDC_PARAM:-absent})"
    fi
    VIDC_OLD=$(cat "$VIDC_PARAM")
    vidc_new=$(printf '0x%x' $((VIDC_OLD | 0x100)))
    printf '%s\n' "$vidc_new" >"$VIDC_PARAM" || test_result_finish FAIL "arm E could not run: write $vidc_new to $VIDC_PARAM failed"
    log_info "arm E: $VIDC_PARAM $VIDC_OLD -> $(cat "$VIDC_PARAM") (VIDC_ENCODER bit, no print uses it; msm_vidc_debug.c multiplies SW_PC_DELAY 1500 ms and HW_RESPONSE_TIMEOUT by 4)"
fi

if ! vc_in=$(vrf_input "$WIDTH" "$HEIGHT" "$FRAMES"); then
    test_result_finish FAIL "experiment could not run: cannot generate the ${WIDTH}x${HEIGHT} input"
fi
if [ "${A_OPENCAP:-0}" -eq 1 ]; then
    log_info "[run] open-only instance probe of $VRF_NODE (video_m2m_open_cap), as the concurrency suite runs before its pin case"
    video_m2m_open_cap "$VRF_NODE" "$OUT_DIR/opencap.log" || true
    log_file_with_label OPENCAP "$OUT_DIR/opencap.log" 5
fi
# the last codec activity before the burst is a hardware decode, as the pin
# case of the concurrency suite
# shellcheck disable=SC2034 # read by vrf_decode
VRF_FFMPEG=""
CLIENT="$SCRIPT_DIR/vidc_burst_client.py"
RESUME_RE='__setup_ucregion_memory_map_iris3: skip device region programming'
resumes_all=""
survived=0
t=1
while [ "$t" -le "$TRIALS" ]; do
    tag="solo_t$t"
    vrf_write_cfg "$OUT_DIR/$tag.json" "$CODEC" HIGH "$WIDTH" "$HEIGHT" "$FRAMES" "$vc_in" "$OUT_DIR/$tag.bit" 90 0 0
    log_info "[trial $t/$TRIALS] [run] $VRF_APP --config $OUT_DIR/$tag.json --loglevel 15"
    if ! vrf_encode "$OUT_DIR/$tag.json" "$OUT_DIR/$tag.log"; then
        log_file_tail_with_label "ENC-$tag" "$OUT_DIR/$tag.log" 30
        test_result_finish FAIL "experiment could not run: solo encode of trial $t failed, see ENC-$tag lines"
    fi
    # the window starts before the decode: a resume at the burst shows as a
    # firmware boot line after the decode closed
    mark=$(kernel_log_mark) || mark=""
    log_info "[trial $t/$TRIALS] [run] hardware decode of $OUT_DIR/$tag.bit with $VRF_APP"
    if ! vrf_decode "$CODEC" "$OUT_DIR/$tag.bit" "$HEIGHT" "$WIDTH" "$FRAMES" "$OUT_DIR/$tag.nv12"; then
        log_file_tail_with_label "DEC-$tag" "$OUT_DIR/$tag.nv12.decode.log" 30
        test_result_finish FAIL "experiment could not run: solo decode of trial $t failed, see DEC-$tag lines"
    fi
    solo_end=$(cut -d' ' -f1 /proc/uptime)
    start_at=$(awk -v a="$solo_end" -v g="$GAP_MS" 'BEGIN { printf "%.3f\n", a + g / 1000 }')
    log_info "[trial $t/$TRIALS] decode closed at up=$solo_end; burst at up=$start_at (gap ${GAP_MS} ms)"
    log_info "[trial $t/$TRIALS] [run] $VRF_PY -u $CLIENT $TOOLS $VRF_NODE $CODEC $WIDTH $HEIGHT $SESSIONS $start_at"
    # printed through tee as the client writes them, so a reset leaves the
    # last stage entered on the console
    cl_rc=0
    { run_with_timeout 90 "$VRF_PY" -u "$CLIENT" "$TOOLS" "$VRF_NODE" "$CODEC" "$WIDTH" "$HEIGHT" "$SESSIONS" "$start_at" 2>&1 ||
        echo "CLIENT-EXIT rc=$?"; } | tee "$OUT_DIR/burst_t$t.log"
    cl_rc=$(sed -n 's/^CLIENT-EXIT rc=//p' "$OUT_DIR/burst_t$t.log" | tail -n 1)
    cl_rc=${cl_rc:-0}
    sesscap=$(grep '^SESSCAP ' "$OUT_DIR/burst_t$t.log" | tail -n 1)
    resumes=-1
    vidc_n=-1
    if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/burst_t$t.kernel.log"; then
        resumes=$(grep -c "$RESUME_RE" "$OUT_DIR/burst_t$t.kernel.log") || resumes=0
        grep 'msm_vidc' "$OUT_DIR/burst_t$t.kernel.log" | head -n 30 >"$OUT_DIR/burst_t$t.vidc" || true
        vidc_n=$(grep -c 'msm_vidc' "$OUT_DIR/burst_t$t.kernel.log") || vidc_n=0
        log_info "[KSCAN t$t] source=dmesg window=decode start..burst end status=${KERNEL_LOG_SINCE_STATUS:-?} lines=$(wc -l <"$OUT_DIR/burst_t$t.kernel.log") rule_resume=/$RESUME_RE/ resumes=$resumes msm_vidc_lines=$vidc_n (first 30 below)"
        log_file_with_label "KVIDC-t$t" "$OUT_DIR/burst_t$t.vidc" 30
    else
        log_info "[KSCAN t$t] kernel log window unavailable (mark=[${mark}])"
    fi
    log_info "[TRIAL] arm=$ARM t=$t gap_ms=$GAP_MS n=$SESSIONS client_rc=$cl_rc resumes_in_window=$resumes msm_vidc_lines=$vidc_n result=[${sesscap:-no SESSCAP line}]"
    resumes_all="$resumes_all $resumes"
    survived=$((survived + 1))
    if [ "$t" -lt "$TRIALS" ]; then
        log_info "[trial $t/$TRIALS] settle ${SETTLE_S} s before the next solo session"
        sleep "$SETTLE_S"
    fi
    t=$((t + 1))
done

log "DIAG" "arm $ARM ($A_DESC): survived $survived/$TRIALS trials without a SoC reset, firmware boots (resumes) per close-to-burst window:$resumes_all"
# Preconditions per trial: B and D must not see a power collapse inside the
# gap, C must see one (a resume at the burst) and E must not.
pre_met=0
for r in $resumes_all; do
    case "$ARM:$r" in
        C:0|C:-1|[BDEF]:-1) ;;
        [BDEF]:0) pre_met=$((pre_met + 1)) ;;
        C:*) pre_met=$((pre_met + 1)) ;;
    esac
done
log "DIAG" "arm $ARM: $pre_met/$TRIALS trials met the power-collapse precondition (C: a resume in the window, B/D/E/F: none)"
if [ "$pre_met" -eq 0 ]; then
    test_result_finish FAIL "arm $ARM precondition not met in any trial: resumes per window [$resumes_all ] (C needs >=1, B/D/E/F need 0), the arm did not test its condition"
fi
case "$ARM" in
    B|D|F)
        test_result_finish FAIL "diagnosis refuted for arm $ARM: $survived bursts ($pre_met met the precondition) of $SESSIONS session setups ${GAP_MS} ms after a decode closed did not reset the SoC"
        ;;
    C|E)
        test_result_finish PASS "diagnosis consistent for arm $ARM: $survived bursts ($pre_met met the precondition) ${GAP_MS} ms after a decode closed (pc_mode=$PC_MODE) did not reset, as the burst-within-1.5s-of-close hypothesis predicts"
        ;;
esac
