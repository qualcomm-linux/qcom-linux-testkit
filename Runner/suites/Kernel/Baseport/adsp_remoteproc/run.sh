#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

INVOCATION_CWD="$PWD"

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

TESTNAME="adsp_remoteproc"
RES_FILE="./$TESTNAME.res"
FW="adsp"

test_path=$(find_test_case_by_name "$TESTNAME")
cd "$test_path" || exit 1

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "-----------------------------------------------------------------------------------------"
log_info "------------------- Starting $TESTNAME Testcase ----------------------------"
log_info "=== Test Initialization ==="

# --- Tunables (override via env) ----------------------------------------------
STOP_TO="${STOP_TO:-10}" # remoteproc stop timeout (s)
START_TO="${START_TO:-10}" # remoteproc start timeout (s)
BOOT_TO=10 # Passive boot-readiness deadline per instance (s)
POLL_I="${POLL_I:-1}" # state poll interval (s)
PRE_STOP_DELAY="${PRE_STOP_DELAY:-30}" # FIXED delay before stopping ADSP (seconds)
FATAL_ON_UNSUSPENDED="${FATAL_ON_UNSUSPENDED:-0}" # 1 = abort if audio not suspended/unsupported after delay
SSR_CYCLES="${SSR_CYCLES:-1}" # stop/start cycles per instance when SSR is enabled

# --- CLI ----------------------------------------------------------------------
# Default: do NOT do SSR (stop/start). Enable explicitly with --ssr or SSR=1
DO_SSR="${SSR:-0}"

usage() {
    echo "Usage: $0 [--boot-to SEC] [--ssr] [--ssr-cycles N] [--pre-stop-delay SEC] [--fatal-on-unsuspended] [--stop-to SEC] [--start-to SEC] [--poll-i SEC]" >&2
    echo " --boot-to SEC Passive boot-readiness timeout (default: $BOOT_TO, 0 samples immediately)" >&2
    echo " --ssr Perform ADSP stop/start (SSR). Default: OFF" >&2
    echo " --ssr-cycles N Stop/start cycles per instance with --ssr (default: $SSR_CYCLES)" >&2
    echo " --pre-stop-delay SEC Delay before stop when --ssr is used (default: $PRE_STOP_DELAY)" >&2
    echo " --fatal-on-unsuspended Abort if audio not suspended/unsupported after delay (only meaningful with --ssr)" >&2
    echo " --stop-to SEC Stop timeout (default: $STOP_TO)" >&2
    echo " --start-to SEC Start timeout (default: $START_TO)" >&2
    echo " --poll-i SEC Poll interval (default: $POLL_I)" >&2
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --boot-to)
                if [ $# -lt 2 ]; then
                    test_result_finish FAIL "Missing value for --boot-to"
                fi
                BOOT_TO="$2"
                shift 2
                ;;
            --ssr)
                DO_SSR=1
                shift
                ;;
            --ssr-cycles)
                if [ $# -lt 2 ]; then
                    log_fail "Missing value for --ssr-cycles"
                    usage
                    test_result_finish FAIL "Invalid or incomplete argument, see usage"
                fi
                SSR_CYCLES="$2"
                shift 2
                ;;
            --pre-stop-delay)
                if [ $# -lt 2 ]; then
                    log_fail "Missing value for --pre-stop-delay"
                    usage
                    test_result_finish FAIL "Invalid or incomplete argument, see usage"
                fi
                PRE_STOP_DELAY="$2"
                shift 2
                ;;
            --fatal-on-unsuspended)
                FATAL_ON_UNSUSPENDED=1
                shift
                ;;
            --stop-to)
                if [ $# -lt 2 ]; then
                    log_fail "Missing value for --stop-to"
                    usage
                    test_result_finish FAIL "Invalid or incomplete argument, see usage"
                fi
                STOP_TO="$2"
                shift 2
                ;;
            --start-to)
                if [ $# -lt 2 ]; then
                    log_fail "Missing value for --start-to"
                    usage
                    test_result_finish FAIL "Invalid or incomplete argument, see usage"
                fi
                START_TO="$2"
                shift 2
                ;;
            --poll-i)
                if [ $# -lt 2 ]; then
                    log_fail "Missing value for --poll-i"
                    usage
                    test_result_finish FAIL "Invalid or incomplete argument, see usage"
                fi
                POLL_I="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_warn "Unknown argument: $1"
                usage
                test_result_finish FAIL "Invalid or incomplete argument, see usage"
                ;;
        esac
    done
    case "$DO_SSR" in
        0|1)
            ;;
        *)
            test_result_finish FAIL "SSR must be 0 or 1"
            ;;
    esac
    case "$SSR_CYCLES" in
        ''|*[!0-9]*|0|0[0-9]*)
            test_result_finish FAIL "--ssr-cycles requires a positive decimal count without leading zeros"
            ;;
    esac
    if [ "${#SSR_CYCLES}" -gt 4 ] || [ "$SSR_CYCLES" -gt 1000 ]; then
        test_result_finish FAIL "--ssr-cycles must not exceed 1000"
    fi
    for ssr_seconds in "$STOP_TO" "$START_TO"; do
        case "$ssr_seconds" in
            ''|*[!0-9]*|0|0[0-9]*)
                test_result_finish FAIL "SSR timeouts require positive decimal seconds without leading zeros"
                ;;
        esac
        if [ "${#ssr_seconds}" -gt 5 ] || [ "$ssr_seconds" -gt 86400 ]; then
            test_result_finish FAIL "SSR timeouts must not exceed 86400 seconds"
        fi
    done
    case "$BOOT_TO" in
        ''|*[!0-9]*|0[0-9]*)
            test_result_finish FAIL "--boot-to requires whole decimal seconds without leading zeros"
            ;;
    esac
    if [ "${#BOOT_TO}" -gt 5 ] || [ "$BOOT_TO" -gt 86400 ]; then
        test_result_finish FAIL "--boot-to must not exceed 86400 seconds"
    fi
    case "$PRE_STOP_DELAY" in
        ''|*[!0-9]*|0[0-9]*)
            test_result_finish FAIL "--pre-stop-delay requires whole decimal seconds without leading zeros"
            ;;
    esac
    if [ "${#PRE_STOP_DELAY}" -gt 5 ] || [ "$PRE_STOP_DELAY" -gt 86400 ]; then
        test_result_finish FAIL "--pre-stop-delay must not exceed 86400 seconds"
    fi
    case "$FATAL_ON_UNSUSPENDED" in
        0|1)
            ;;
        *)
            test_result_finish FAIL "FATAL_ON_UNSUSPENDED must be 0 or 1"
            ;;
    esac
    if ! command -v awk >/dev/null 2>&1; then
        test_result_finish SKIP "DSP poll validation requires image-provided awk"
    fi
    if ! awk -v poll="$POLL_I" 'BEGIN {
        exit !(length(poll) <= 16 && poll ~ /^[0-9]+([.][0-9]+)?$/ && poll > 0 && poll <= 86400)
    }'; then
        test_result_finish FAIL "--poll-i requires positive decimal seconds up to 86400"
    fi
}

parse_args "$@"

log_info "Tunables: BOOT_TO=$BOOT_TO STOP_TO=$STOP_TO START_TO=$START_TO POLL_I=$POLL_I PRE_STOP_DELAY=$PRE_STOP_DELAY FATAL_ON_UNSUSPENDED=$FATAL_ON_UNSUSPENDED"
log_info "SSR control: DO_SSR=$DO_SSR (0=no stop/start, 1=do stop/start) SSR_CYCLES=$SSR_CYCLES"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sleep readlink basename mkdir mktemp date grep sed wc tr cat cp find rm; then
    test_result_finish SKIP "DSP readiness requires image-provided shell and sysfs diagnostic tools"
fi
OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create DSP diagnostics under CWD=$INVOCATION_CWD"
log_info "DSP diagnostics: $OUT_DIR"

SSR_OWNED_PATH=""

# cleanup_ssr
# Restore only the running instance stopped by this explicit SSR invocation.
cleanup_ssr() {
    if [ -n "$SSR_OWNED_PATH" ]; then
        if remoteproc_restore_running "$SSR_OWNED_PATH" "$START_TO" "$POLL_I"; then
            SSR_OWNED_PATH=""
        else
            log_fail "DSP state restoration failed: $SSR_OWNED_PATH"
            return 1
        fi
    fi
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup_ssr
trap cleanup_ssr 0
trap 'test_result_finish FAIL "DSP validation interrupted"' HUP INT TERM


# --- Audio readiness snapshot (no hardcoding, no long wait) -------------------
# Discovers a bound snd*/snd-soc* driver, logs module once, collects nodes to check.
# Sets globals:
# CHECK_NODES="list of .../power/runtime_status files"
# AUDIO_PM_SNAPSHOT_OK=1/0 (current sample)
discover_audio_stack_and_snapshot() {
    DRIVERS_BASE="/sys/bus/platform/drivers"
    log_info "Validating audio stack readiness before ADSP test..."
    log_info "Scanning for platform audio driver (module -> bound -> suspend snapshot)..."

    platform_drv=""
    platform_mod=""
    for drvdir in "$DRIVERS_BASE"/snd-* "$DRIVERS_BASE"/snd-soc-*; do
        [ -d "$drvdir" ] || continue
        [ -L "$drvdir/sound" ] || continue
        platform_drv="$(basename "$drvdir")"
        if [ -L "$drvdir/module" ]; then
            platform_mod="$(basename "$(readlink -f "$drvdir/module")")"
        else
            platform_mod=""
        fi
        break
    done

    CHECK_NODES=""
    if [ -z "$platform_drv" ]; then
        log_warn "No suitable platform audio driver found (module+bound), skipping suspend snapshot"
        AUDIO_PM_SNAPSHOT_OK=0
        return 0
    fi

    if [ -n "$platform_mod" ]; then
        if check_driver_loaded "$platform_mod" >/dev/null 2>&1; then
            log_pass "Driver/module '$platform_mod' is loaded"
        elif [ -d "/sys/module/$platform_mod" ]; then
            log_info "Module '$platform_mod' appears built-in"
        else
            log_warn "Module '$platform_mod' not present, proceeding (driver bound)"
        fi
    else
        log_info "No 'module' symlink for $platform_drv; assuming built-in/platform driver"
    fi

    log_info "Using bound audio driver: $platform_drv${platform_mod:+ (module: $platform_mod)}"
    TARGET_PATH=$(readlink -f "$DRIVERS_BASE/$platform_drv/sound" 2>/dev/null || true)

    # 1) Platform sound root + immediate children (collect runtime_status files)
    if [ -d "$TARGET_PATH" ]; then
        rt_nodes_list="$(mktemp "$OUT_DIR/instances.XXXXXX")"
        find "$TARGET_PATH" -maxdepth 2 -type f -path "*/power/runtime_status" \
            -exec printf '%s\n' {} \; 2>/dev/null >"$rt_nodes_list"
        while IFS= read -r f; do
            [ -n "$f" ] && CHECK_NODES="$CHECK_NODES $f"
        done <"$rt_nodes_list"
        rm -f "$rt_nodes_list"
    fi

    # 2) ALSA cards
    for f in /sys/class/sound/card*/device/power/runtime_status; do
        [ -f "$f" ] && CHECK_NODES="$CHECK_NODES $f"
    done

    # 3) SoundWire slaves
    for f in /sys/bus/soundwire/devices/*/power/runtime_status; do
        [ -f "$f" ] && CHECK_NODES="$CHECK_NODES $f"
    done

    if [ -z "$CHECK_NODES" ]; then
        log_warn "No runtime_status nodes found, audio PM snapshot is unverified"
        AUDIO_PM_SNAPSHOT_OK=0
        return 0
    fi

    # Single snapshot: OK if all nodes are 'suspended' or 'unsupported'
    AUDIO_PM_SNAPSHOT_OK=1
    for n in $CHECK_NODES; do
        st="$(cat "$n" 2>/dev/null || echo "unknown")"
        case "$st" in
            suspended|unsupported) : ;;
            *) AUDIO_PM_SNAPSHOT_OK=0 ;;
        esac
        [ "$AUDIO_PM_SNAPSHOT_OK" -eq 0 ] && break
    done

    if [ "$AUDIO_PM_SNAPSHOT_OK" -eq 1 ]; then
        log_info "Audio PM snapshot: OK (suspended/unsupported)"
    else
        log_warn "Audio PM snapshot: not fully suspended, proceeding to fixed pre-stop delay"
    fi
}

# Re-check after fixed delay (if gating is enabled)
audio_pm_snapshot_ok() {
    if [ -z "$CHECK_NODES" ]; then
        printf "%s\n" 0
        return 0
    fi
    # Re-sample the same CHECK_NODES set; if empty, treat as OK.
    if [ -z "$CHECK_NODES" ]; then
        echo "1"
        return
    fi
    for n in $CHECK_NODES; do
        st="$(cat "$n" 2>/dev/null || echo "unknown")"
        case "$st" in suspended|unsupported) : ;; *) echo "0"; return ;; esac
    done
    echo "1"
}

discover_audio_stack_and_snapshot

# --- Check DT presence for ADSP -----------------------------------------------
entries=$(get_remoteproc_by_firmware "$FW" "" all) || entries=""
if [ -z "$entries" ]; then
    dt_has_remoteproc_fw "$FW"
    case $? in
        0)
            ;;
        1)
            log_skip "$TESTNAME SKIP – $FW not described in DT"
            log_info "Writing to file $RES_FILE"
            test_result_finish SKIP
            ;;
        *)
            test_result_finish FAIL "No $FW remoteproc found, and the runtime DT could not be scanned to tell whether one is enabled"
            ;;
    esac
fi
log_info "DT indicates $FW is present"

# --- Enumerate ADSP remoteproc entries ----------------------------------------
if [ -z "$entries" ]; then
    log_fail "$FW present in DT but no /sys/class/remoteproc entry found"
    log_info "Writing to file $RES_FILE"
    test_result_finish FAIL
fi

count_instances="$(printf '%s\n' "$entries" | wc -l)"
log_info "Found $count_instances $FW instance(s)"

inst_fail=0
RESULT_LINES=""

# --- Iterate each instance via here-doc ---------------------------------------
while IFS='|' read -r rpath rstate rfirm rname; do
    [ -n "$rpath" ] || continue
    inst_id="$(basename "$rpath")"
    log_info "---- $inst_id: path=$rpath state=$rstate firmware=$rfirm name=$rname ----"

    boot_res="PASS"
    stop_res="NA"
    start_res="NA"
    ping_res="SKIPPED"

    if wait_remoteproc_boot_ready "$rpath" "$BOOT_TO" "$POLL_I" "$OUT_DIR/$inst_id/boot" "$rstate"; then
        test_result_record PASS "$inst_id: boot readiness passed"
    else
        test_result_record FAIL "$inst_id: boot readiness failed, see $OUT_DIR/$inst_id/boot/readiness.log and fatal_errors.log"
        boot_res="FAIL"
        inst_fail=$((inst_fail + 1))
        RESULT_LINES="$RESULT_LINES $inst_id: boot=$boot_res, stop=$stop_res, start=$start_res, ping=$ping_res"
        cleanup_ssr || test_result_finish FAIL "DSP restoration failed"
        continue
    fi

    if [ "$DO_SSR" -eq 1 ]; then
        cycle=1
        while [ "$cycle" -le "$SSR_CYCLES" ]; do
            # Single-cycle runs keep the historical artifact layout
            cycle_dir="$OUT_DIR/$inst_id"
            if [ "$SSR_CYCLES" -gt 1 ]; then
                cycle_dir="$OUT_DIR/$inst_id/cycle$cycle"
                log_info "$inst_id: SSR cycle $cycle/$SSR_CYCLES"
            fi
            # ---- Fixed pre-stop delay (always wait PRE_STOP_DELAY seconds) -----------
            log_info "$inst_id: waiting ${PRE_STOP_DELAY}s before remoteproc stop (fixed delay)"
            [ "$PRE_STOP_DELAY" -gt 0 ] && sleep "$PRE_STOP_DELAY"

            # Optional gating: after the fixed delay, ensure PM is OK before stopping
            if [ "$FATAL_ON_UNSUSPENDED" -eq 1 ]; then
                if [ "$(audio_pm_snapshot_ok)" -ne 1 ]; then
                    log_fail "Audio not in suspended/unsupported state after ${PRE_STOP_DELAY}s (FATAL_ON_UNSUSPENDED=1), aborting before stop"
                    log_info "Writing to file $RES_FILE"
                    test_result_finish FAIL
                fi
            fi

            # Helpful dmesg snapshots
            scan_dmesg_errors "$cycle_dir/before-stop" "remoteproc|qcom.*pas|qcom_q6v5" "not a crash|non-fatal" || true
            (
                cd "$OUT_DIR" || exit 1
                dump_rproc_logs "$rpath" before-stop "$cycle_dir/before-stop/dmesg_snapshot.log"
            )

            # ---- Stop ADSP -----------------------------------------------------------
            t0="$(date +%s)"
            log_info "$inst_id: stopping"
            SSR_OWNED_PATH="$rpath"
            if stop_remoteproc "$rpath" "$STOP_TO" "$POLL_I"; then
                t1="$(date +%s)"
                log_pass "$inst_id: stop PASS ($((t1 - t0))s)"
                stop_res="PASS"
            else
                (
                    cd "$OUT_DIR" || exit 1
                    dump_rproc_logs "$rpath" after-stop-fail
                )
                log_fail "$inst_id: stop FAIL"
                test_result_record FAIL "$inst_id: SSR cycle $cycle/$SSR_CYCLES: stop failed"
                stop_res="FAIL"
                inst_fail=$((inst_fail + 1))
                RESULT_LINES="$RESULT_LINES $inst_id: boot=$boot_res, stop=$stop_res, start=$start_res, ping=$ping_res"
                cleanup_ssr || test_result_finish FAIL "DSP restoration failed"
                continue 2
            fi

            (
                cd "$OUT_DIR" || exit 1
                dump_rproc_logs "$rpath" after-stop
            )
            (
                cd "$OUT_DIR" || exit 1
                dump_rproc_logs "$rpath" before-start
            )

            # ---- Start ADSP ----------------------------------------------------------
            t2="$(date +%s)"
            log_info "$inst_id: starting"
            if start_remoteproc "$rpath" "$START_TO" "$POLL_I"; then
                t3="$(date +%s)"
                log_pass "$inst_id: start PASS ($((t3 - t2))s)"
                start_res="PASS"
                SSR_OWNED_PATH=""
                if ! wait_remoteproc_boot_ready "$rpath" "$START_TO" "$POLL_I" "$cycle_dir/restart-health" running; then
                    start_res="FAIL"
                    inst_fail=$((inst_fail + 1))
                    test_result_record FAIL "$inst_id: fatal or incomplete post-restart health"
                fi
            else
                (
                    cd "$OUT_DIR" || exit 1
                    dump_rproc_logs "$rpath" after-start-fail
                )
                log_fail "$inst_id: start FAIL"
                test_result_record FAIL "$inst_id: SSR cycle $cycle/$SSR_CYCLES: start failed"
                start_res="FAIL"
                inst_fail=$((inst_fail + 1))
                RESULT_LINES="$RESULT_LINES $inst_id: boot=$boot_res, stop=$stop_res, start=$start_res, ping=$ping_res"
                cleanup_ssr || test_result_finish FAIL "DSP restoration failed"
                continue 2
            fi

            (
                cd "$OUT_DIR" || exit 1
                dump_rproc_logs "$rpath" after-start
            )

            # ---- Kernel health after the restart --------------------------------
            scan_dmesg_errors "$cycle_dir/after-start" "remoteproc|qcom.*pas|qcom_q6v5" "not a crash|non-fatal" || true
            kernel_fault_scan "$cycle_dir/before-stop/dmesg_snapshot.log" \
                "$cycle_dir/after-start/dmesg_snapshot.log" \
                "$cycle_dir/kernel_faults.log"
            kfs_rc=$?
            case "$kfs_rc" in
                0)
                    log_file_with_label_escaped KERNEL-FAULT "$cycle_dir/kernel_faults.log"
                    test_result_record FAIL "$inst_id: kernel faults during SSR cycle $cycle, see $cycle_dir/kernel_faults.log"
                    if [ "$start_res" != "FAIL" ]; then
                        start_res="FAIL"
                        inst_fail=$((inst_fail + 1))
                    fi
                    ;;
                1)
                    log_pass "$inst_id: no kernel faults during SSR cycle $cycle"
                    ;;
                *)
                    test_result_record FAIL "$inst_id: kernel fault scan unavailable for SSR cycle $cycle, provide readable timestamped kernel logs, see $cycle_dir"
                    if [ "$start_res" != "FAIL" ]; then
                        start_res="FAIL"
                        inst_fail=$((inst_fail + 1))
                    fi
                    ;;
            esac
            if [ "$start_res" = "FAIL" ]; then
                break
            fi
            test_result_record PASS "$inst_id: SSR cycle $cycle/$SSR_CYCLES: stop $((t1 - t0))s, start $((t3 - t2))s"
            cycle=$((cycle + 1))
        done
    else
        log_info "$inst_id: SSR disabled (--ssr not set). Skipping stop/start."
        stop_res="SKIPPED"
        start_res="SKIPPED"
    fi

    # ---- Optional RPMsg sanity ping -----------------------------------------
    rpmsg_validate_echo "$rpath" "$OUT_DIR/$inst_id/rpmsg"
    ping_rc=$?
    case "$ping_rc" in
        0)
            ping_res="PASS"
            test_result_record PASS "$inst_id: configured RPMsg echo validated"
            ;;
        2)
            ping_res="SKIPPED"
            test_result_record SKIP "$inst_id: optional named RPMsg echo service/client unavailable"
            ;;
        *)
            ping_res="FAIL"
            inst_fail=$((inst_fail + 1))
            test_result_record FAIL "$inst_id: RPMsg echo execution failed"
            ;;
    esac

    RESULT_LINES="$RESULT_LINES $inst_id: boot=$boot_res, stop=$stop_res, start=$start_res, ping=$ping_res"
done <<__RPROC_LIST__
$entries
__RPROC_LIST__

# --- Summary ------------------------------------------------------------------
log_info "Instance results:$RESULT_LINES"

if [ "$inst_fail" -gt 0 ]; then
    log_fail "One or more $FW instance(s) failed ($inst_fail/$count_instances)"
    log_info "Writing to file $RES_FILE"
    test_result_finish FAIL
fi

log_pass "All $count_instances $FW instance(s) passed"
log_info "Writing to file $RES_FILE"
test_result_finish PASS
