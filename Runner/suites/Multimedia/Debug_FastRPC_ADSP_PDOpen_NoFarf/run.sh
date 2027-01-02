#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Temporary debug experiment (not a product suite). PASS means the diagnosis
# was confirmed, not that the code under test passed.
#
# Hypothesis: on the Hamoa-family ADSP signed PD, a fastrpc_test PD open can
# return the DSP error AEE_EUNABLETOLOAD (0x80000406) with no <process>.farf
# file anywhere in the DSP search path, so the failure does not need the
# runtime FARF (adspmsgd) path. The experiment repeats the image fastrpc_test
# exactly as the PD session suites run it, with one variable per arm:
#   AN  ADSP signed PD (-d 0 -U 0), no .farf file (the suites' own command)
#   AF  ADSP signed PD (-d 0 -U 0), fastrpc_test.farf 0x1f prepended to the
#       DSP search paths (the earlier with-file path)
#   CN  CDSP signed PD (-d 3 -U 0), no .farf file (domain control)
#   LN  ADSP signed PD, no .farf file, run right after a burst of BURST
#       concurrent no-file ADSP signed clients (LB), the load the PD session
#       suites put on the ADSP before the Stability iteration that failed
# Every run prints one [DBG-RUN] line. A failed run also prints its client
# error lines, every host-library journal line of the process (file:line) and
# the FastRPC/remoteproc kernel lines of its window.

INVOCATION_CWD="$PWD"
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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"

TESTNAME="Debug_FastRPC_ADSP_PDOpen_NoFarf"
ROUNDS="${ROUNDS:-80}"
ARMS="${ARMS:-LN LN AN}"
BURST="${BURST:-4}"
BIN_DIR="${BIN_DIR:-/usr/bin}"
TIMEOUT="${TIMEOUT:-30}"
SETTLE="${SETTLE:-1}"
DEADLINE="${DEADLINE:-1500}"

while [ $# -gt 0 ]; do
    case "$1" in
        --rounds) ROUNDS="$2"; shift 2 ;;
        --arms) ARMS="$2"; shift 2 ;;
        --burst) BURST="$2"; shift 2 ;;
        --bin-dir) BIN_DIR="$2"; shift 2 ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --settle) SETTLE="$2"; shift 2 ;;
        --deadline) DEADLINE="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--rounds N] [--arms 'LN LN AN'] [--burst K] [--bin-dir DIR] [--timeout S] [--settle S] [--deadline S]"
            exit 0 ;;
        *) echo "[ERROR] Unknown argument: $1" >&2; exit 1 ;;
    esac
done

RES_FILE="$INVOCATION_CWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
log_info "------------------- Starting $TESTNAME (temporary debug experiment; PASS = diagnosis confirmed) -------------------"
log_info "Tunables: ROUNDS=$ROUNDS ARMS='$ARMS' BURST=$BURST BIN_DIR=$BIN_DIR TIMEOUT=$TIMEOUT SETTLE=$SETTLE DEADLINE=$DEADLINE"
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync || log_info "Clock not synchronized, durations use the monotonic clock"

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    test_result_finish SKIP "Root is required"
fi
if [ ! -x "$BIN_DIR/fastrpc_test" ]; then
    test_result_finish SKIP "fastrpc_test is unavailable, expected $BIN_DIR/fastrpc_test"
fi
if ! command -v journalctl >/dev/null 2>&1; then
    test_result_finish SKIP "journalctl is required to print the host library lines of a failed run"
fi

OUT_DIR=$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under CWD=$INVOCATION_CWD"
log_info "Diagnostics: $OUT_DIR"

fastrpc_setup_runtime_layout
# shellcheck disable=SC2034 # Consumed by lib_fastrpc.sh helpers.
RUN_BIN="$BIN_DIR/fastrpc_test"
if ! fastrpc_validate_runtime_artifacts; then
    test_result_finish SKIP "FastRPC test artifacts are incomplete: $FASTRPC_ARTIFACT_ERROR"
fi
for v in DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH LD_LIBRARY_PATH; do
    eval "log_info \"[DBG-ENV] $v=\${$v:-unset}\""
done

FARF_DIR="$OUT_DIR/farf-mask1f"
mkdir -p "$FARF_DIR" || test_result_finish FAIL "Cannot create $FARF_DIR"
printf '%s\n' 0x1f >"$FARF_DIR/fastrpc_test.farf"

# The no-file arms are valid only if no .farf exists in any directory the
# host library searches (the DSP search paths, the fastrpc_test arch dirs and
# the library defaults).
FARF_SCAN="$OUT_DIR/farf-scan.txt"
: >"$FARF_SCAN"
dirs_list=$(printf '%s;%s;%s;/usr/share/fastrpc_test;/usr/share/fastrpc_test/v68;/usr/share/fastrpc_test/v75;/usr/lib/rfsa/adsp;/usr/lib/dsp;/dsp;/vendor/dsp;/etc' \
    "${DSP_LIBRARY_PATH:-}" "${ADSP_LIBRARY_PATH:-}" "${CDSP_LIBRARY_PATH:-}" | tr ';' '\n' | awk 'NF && !seen[$0]++')
ndirs=0
for d in $dirs_list; do
    ndirs=$((ndirs + 1))
    [ -d "$d" ] || continue
    find "$d" -maxdepth 1 -name '*.farf' 2>/dev/null >>"$FARF_SCAN"
done
nfarf=$(awk 'END { print NR }' "$FARF_SCAN")
log_info "[DBG-FARF-SCAN] dirs=$ndirs ($(echo "$dirs_list" | tr '\n' ' ')) farf_files_found=$nfarf"
if [ "$nfarf" -gt 0 ]; then
    log_file_with_label_escaped DBG-FARF-SCAN "$FARF_SCAN" 20
    test_result_finish FAIL "diagnosis not testable: a .farf file already exists in a DSP search path, the no-file arms would not be no-file"
fi

for rp in /sys/class/remoteproc/remoteproc*; do
    [ -d "$rp" ] || continue
    log_info "[DBG-RPROC] $(basename "$rp") name=$(cat "$rp/name" 2>/dev/null) state=$(cat "$rp/state" 2>/dev/null) firmware=$(cat "$rp/firmware" 2>/dev/null)"
done
log_info "[DBG-BOOT] uptime_s=$(awk '{print $1}' /proc/uptime) fastrpc_debug_src=$(basename "$(echo /usr/src/debug/fastrpc/*)") kernel=$(uname -r)"
ndpu=$(dmesg 2>/dev/null | grep -c -E 'dpu error|vblank timeout')
log_info "[DBG-BOOT] dpu_error_lines_in_ring=$ndpu"

# arm_params ARM: sets ARM_DOM, ARM_PD, ARM_FILE (yes/no), ARM_BURST
arm_params() {
    ARM_BURST=0
    case "$1" in
        LN) ARM_DOM=0; ARM_PD=0; ARM_FILE=no; ARM_BURST=$BURST ;;
        AN) ARM_DOM=0; ARM_PD=0; ARM_FILE=no ;;
        AF) ARM_DOM=0; ARM_PD=0; ARM_FILE=yes ;;
        CN) ARM_DOM=3; ARM_PD=0; ARM_FILE=no ;;
        *) return 1 ;;
    esac
    return 0
}

for a in $ARMS; do
    arm_params "$a" || test_result_finish FAIL "Unknown arm $a (use AN AF CN LN)"
    eval "RUNS_$a=0; FAILS_$a=0; HANGS_$a=0; E406_$a=0; FOUND_$a=0"
done
LB_RUNS=0; LB_FAILS=0; LB_406=0
case "$BURST" in ''|*[!0-9]*) test_result_finish FAIL "invalid --burst: $BURST" ;; esac

# run_client DIR: one no-file ADSP signed fastrpc_test, client.log and rc in DIR
run_client() {
    fastrpc_run_transaction "$BIN_DIR" "$TIMEOUT" "$1/client.log" -d 0 -t linux -U 0
    echo "$FASTRPC_TRANSACTION_RC" >"$1/rc"
}

log_info "[DBG-SCAN] source=journalctl _COMM=fastrpc_test after a per-run cursor, all lines kept; host lines printed on a failed run='/src/<file>.c:<line>:' or 'adsprpc:.*(error|fail)' (cap 400); farf evidence='Found .*\\.farf'; kernel window=dmesg since a per-run mark, lines matching 'fastrpc|remoteproc|adsp|smmu|glink|rpmsg' (dpu lines dropped, rule: display flood, not FastRPC)"

T0=$(get_monotonic_seconds)
r=1
total=0
stopped=0
nfarms=$(echo "$ARMS" | awk '{print NF}')
while [ "$r" -le "$ROUNDS" ]; do
    shift_by=$(( (r - 1) % nfarms ))
    order=$(echo "$ARMS" | awk -v s="$shift_by" '{for (i = 0; i < NF; i++) printf "%s ", $(((i + s) % NF) + 1)}')
    for a in $order; do
        if [ $(($(get_monotonic_seconds) - T0)) -ge "$DEADLINE" ]; then
            log_warn "[DBG] ${DEADLINE}s budget used, stopping before round $r arm $a"
            stopped=1
            break
        fi
        arm_params "$a"
        total=$((total + 1))
        run_dir="$OUT_DIR/r$r-$a"
        mkdir -p "$run_dir"
        cursor=$(journalctl --no-pager -o cat -n 1 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p')
        kmark="$(kernel_log_mark 2>/dev/null)" || kmark=""
        if [ "$ARM_FILE" = yes ]; then
            log_info "[DBG-CMD] round=$r arm=$a: (cd $BIN_DIR && DSP_LIBRARY_PATH='$FARF_DIR;$DSP_LIBRARY_PATH' ADSP_LIBRARY_PATH='$FARF_DIR;$ADSP_LIBRARY_PATH' CDSP_LIBRARY_PATH='$FARF_DIR;$CDSP_LIBRARY_PATH' ./fastrpc_test -d $ARM_DOM -t linux -U $ARM_PD) bound ${TIMEOUT}s"
        else
            log_info "[DBG-CMD] round=$r arm=$a: (cd $BIN_DIR && ./fastrpc_test -d $ARM_DOM -t linux -U $ARM_PD) bound ${TIMEOUT}s"
        fi
        burst_fail=""
        if [ "$ARM_BURST" -gt 0 ]; then
            log_info "[DBG-CMD] round=$r arm=$a: burst of $ARM_BURST concurrent (cd $BIN_DIR && ./fastrpc_test -d 0 -t linux -U 0), then the serial run"
            bpids=""
            k=1
            while [ "$k" -le "$ARM_BURST" ]; do
                mkdir -p "$run_dir/b$k"
                run_client "$run_dir/b$k" &
                bpids="$bpids $!"
                k=$((k + 1))
            done
            for bp in $bpids; do
                wait "$bp" 2>/dev/null || :
            done
            k=1
            while [ "$k" -le "$ARM_BURST" ]; do
                brc=$(cat "$run_dir/b$k/rc" 2>/dev/null || echo 255)
                LB_RUNS=$((LB_RUNS + 1))
                if [ "$brc" -ne 0 ] || ! fastrpc_log_reports_success "$run_dir/b$k/client.log"; then
                    LB_FAILS=$((LB_FAILS + 1))
                    grep -q '0x80000406' "$run_dir/b$k/client.log" && LB_406=$((LB_406 + 1))
                    burst_fail="$burst_fail b$k"
                fi
                k=$((k + 1))
            done
        fi
        t_ms=$(get_monotonic_ms)
        (
            if [ "$ARM_FILE" = yes ]; then
                for v in DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH; do
                    eval "cur=\${$v:-}"
                    if [ -n "$cur" ]; then
                        eval "$v=\"\$FARF_DIR;\$cur\""
                    else
                        eval "$v=\"\$FARF_DIR\""
                    fi
                    # shellcheck disable=SC2163
                    export "$v"
                done
            fi
            fastrpc_run_transaction "$BIN_DIR" "$TIMEOUT" "$run_dir/client.log" -d "$ARM_DOM" -t linux -U "$ARM_PD"
            echo "$FASTRPC_TRANSACTION_RC" >"$run_dir/rc"
        )
        rc=$(cat "$run_dir/rc" 2>/dev/null || echo 255)
        t_ms=$(($(get_monotonic_ms) - t_ms))
        sleep "$SETTLE"
        if [ -n "$cursor" ]; then
            journalctl --no-pager -o short-monotonic --after-cursor="$cursor" _COMM=fastrpc_test >"$run_dir/journal.log" 2>/dev/null || :
        else
            journalctl --no-pager -o short-monotonic -b _COMM=fastrpc_test 2>/dev/null | tail -n 2000 >"$run_dir/journal.log"
        fi
        if [ "$rc" -eq 0 ] && fastrpc_log_reports_success "$run_dir/client.log"; then
            res=PASS
        elif [ "$rc" -eq 124 ]; then
            res=HANG
        else
            res=FAIL
        fi
        nfound=$(grep -c -E 'Found [^ ]*\.farf' "$run_dir/journal.log")
        njl=$(awk 'END { print NR }' "$run_dir/journal.log")
        fails=$(grep -o -E '\[FAIL\] [^ ]+ \(error code: 0x[0-9a-fA-F]+\)' "$run_dir/client.log" | sed 's/\[FAIL\] //; s/ (error code: /(/' | tr '\n' ' ')
        selerr=$(grep -o -E 'Error occurred with selector [A-Z_]+ \(id: [0-9]+\)' "$run_dir/client.log" | sed 's/Error occurred with selector //; s/ (id: /#/; s/)//' | tr '\n' ',')
        n406=$(grep -c '0x80000406' "$run_dir/client.log")
        log_info "[DBG-RUN] round=$r arm=$a dom=$ARM_DOM pd=$ARM_PD file=$ARM_FILE rc=$rc result=$res ms=$t_ms fails='${fails:-none}' failed_selectors='${selerr:-none}' e406_lines=$n406 journal_lines=$njl farf_found_lines=$nfound burst=$ARM_BURST burst_failed='${burst_fail:-none}'"
        eval "RUNS_$a=\$((RUNS_$a + 1))"
        [ "$nfound" -gt 0 ] && eval "FOUND_$a=\$((FOUND_$a + 1))"
        for bk in $burst_fail; do
            log_info "[DBG-FAILRUN] round=$r arm=$a burst client $bk failed: client lines follow"
            log_file_with_label_escaped "DBG-CLIENT r$r-$a-$bk" "$run_dir/$bk/client.log" 200
        done
        if [ "$res" != PASS ] || [ -n "$burst_fail" ]; then
            [ "$res" != PASS ] || res=PASS_BURST_FAILED
        fi
        if [ "$res" = PASS_BURST_FAILED ]; then
            log_info "[DBG-FAILRUN] round=$r arm=$a serial run passed after a failed burst client"
        fi
        if [ "$res" != PASS ]; then
            [ "$res" = PASS_BURST_FAILED ] || eval "FAILS_$a=\$((FAILS_$a + 1))"
            [ "$res" = HANG ] && eval "HANGS_$a=\$((HANGS_$a + 1))"
            [ "$res" != PASS_BURST_FAILED ] && [ "$n406" -gt 0 ] && eval "E406_$a=\$((E406_$a + 1))"
            log_info "[DBG-FAILRUN] round=$r arm=$a result=$res: client lines, host journal (with pids) and kernel window follow"
            log_file_with_label_escaped "DBG-CLIENT r$r-$a" "$run_dir/client.log" 200
            grep -E '/src/[a-z_0-9]+\.c:[0-9]+:|adsprpc:.*([Ee]rror|ERROR|fail)' "$run_dir/journal.log" |
                sed -E 's#^.*fastrpc_test\[([0-9]+)\]: .*/src/#[\1] src/#; s#^.*fastrpc_test\[([0-9]+)\]: #[\1] #' >"$run_dir/journal.host"
            log_info "[DBG-JOURNAL r$r-$a] $(awk 'END { print NR }' "$run_dir/journal.host") host lines of $njl fastrpc_test journal lines (all printed, cap 400)"
            log_file_with_label_escaped "DBG-JOURNAL r$r-$a" "$run_dir/journal.host" 400
            if [ -n "$kmark" ] && kernel_log_since "$kmark" "$run_dir/kernel-window.log"; then
                grep -i -E 'fastrpc|remoteproc|adsp|smmu|glink|rpmsg' "$run_dir/kernel-window.log" |
                    grep -v -E 'dpu error|vblank timeout' >"$run_dir/kernel.fastrpc" || :
                log_info "[DBG-KERNEL r$r-$a] window=${KERNEL_LOG_SINCE_STATUS:-mark} lines=$(awk 'END { print NR }' "$run_dir/kernel-window.log") fastrpc_lines=$(awk 'END { print NR }' "$run_dir/kernel.fastrpc")"
                log_file_with_label_escaped "DBG-KERNEL r$r-$a" "$run_dir/kernel.fastrpc" 60
            else
                log_warn "[DBG-KERNEL r$r-$a] kernel log window unavailable"
            fi
        fi
    done
    [ "$stopped" -eq 0 ] || break
    r=$((r + 1))
done

log_info "[DBG-END] uptime_s=$(awk '{print $1}' /proc/uptime) runs=$total"

# Verdict on the hypothesis (not on the code under test).
# Confirmed: an AN run (no file, no 'Found ... .farf' line) fails with 0x80000406.
# Refuted: 0 of the AN runs fail while AF fails (the file is needed).
# Not tested: no run failed in any arm.
an_runs=0; an_fails=0; an_406=0; an_found=0; af_runs=0; af_fails=0; af_406=0; all_fails=0
ln_runs=0; ln_fails=0; ln_406=0; ln_found=0
seen_arms=""
for a in $ARMS; do
    case " $seen_arms " in *" $a "*) continue ;; esac
    seen_arms="$seen_arms $a"
    arm_params "$a"
    n=0; f=0; h=0; e=0; fd=0
    eval "n=\$RUNS_$a; f=\$FAILS_$a; h=\$HANGS_$a; e=\$E406_$a; fd=\$FOUND_$a"
    all_fails=$((all_fails + f))
    log_info "[DBG-ARM] arm=$a dom=$ARM_DOM pd=$ARM_PD file=$ARM_FILE runs=$n failed=$f hangs=$h failed_0x80000406=$e runs_with_farf_found_line=$fd"
    log_info "[DIAG] control arm $a (dom=$ARM_DOM pd=$ARM_PD file=$ARM_FILE): $f of $n runs failed ($e with 0x80000406, $h hangs); $fd runs logged 'Found ... .farf'"
    case "$a" in
        AN) an_runs=$n; an_fails=$f; an_406=$e; an_found=$fd ;;
        AF) af_runs=$n; af_fails=$f; af_406=$e ;;
        LN) ln_runs=$n; ln_fails=$f; ln_406=$e; ln_found=$fd ;;
    esac
done
log_info "[DBG-ARM] arm=LB (burst clients, dom=0 pd=0 file=no) runs=$LB_RUNS failed=$LB_FAILS failed_0x80000406=$LB_406"
log_info "[DIAG] control arm LB (concurrent no-file ADSP signed burst clients): $LB_FAILS of $LB_RUNS runs failed ($LB_406 with 0x80000406)"
all_fails=$((all_fails + LB_FAILS))
load_406=$((ln_406 + LB_406))
load_runs=$((ln_runs + LB_RUNS))

if [ "$all_fails" -gt 0 ]; then
    log_info "[DIAG] code under test (as built): FAILS — $all_fails fastrpc_test runs failed; no-file after load $ln_fails of $ln_runs serial ($ln_406 with 0x80000406) and $LB_FAILS of $LB_RUNS burst clients ($LB_406), no-file idle $an_fails of $an_runs ($an_406), with fastrpc_test.farf $af_fails of $af_runs ($af_406)"
else
    log_info "[DIAG] code under test (as built): no failure reproduced in $total runs"
fi

if [ "$an_found" -gt 0 ] || [ "$ln_found" -gt 0 ]; then
    test_result_record FAIL "diagnosis not testable: $((an_found + ln_found)) no-file ADSP runs logged 'Found ... .farf', so the no-file arms were not no-file"
elif [ "$ln_runs" -gt 0 ]; then
    # Hypothesis of this round: the no-file 0x80000406 needs concurrent ADSP load.
    if [ "$load_406" -gt 0 ] && [ "$an_406" -eq 0 ]; then
        test_result_record PASS "diagnosis confirmed: no-file ADSP signed PD opens failed with 0x80000406 under concurrent load ($ln_406 of $ln_runs serial runs after a burst, $LB_406 of $LB_RUNS burst clients) and 0 of $an_runs idle runs"
    elif [ "$load_406" -gt 0 ]; then
        test_result_record FAIL "diagnosis refuted: no-file 0x80000406 also without load ($an_406 of $an_runs idle runs; $load_406 of $load_runs under load)"
    else
        test_result_record FAIL "diagnosis refuted: 0 of $load_runs no-file ADSP signed runs under concurrent load and 0 of $an_runs idle runs failed with 0x80000406"
    fi
elif [ "$an_406" -gt 0 ]; then
    test_result_record PASS "diagnosis confirmed: the ADSP signed PD open failed with 0x80000406 without any .farf file in $an_406 of $an_runs runs (with the file: $af_406 of $af_runs), so the failure does not need the runtime FARF path"
elif [ "$af_406" -gt 0 ]; then
    test_result_record FAIL "diagnosis refuted: 0 of $an_runs ADSP signed no-file runs failed with 0x80000406 while $af_406 of $af_runs with fastrpc_test.farf did"
else
    test_result_record FAIL "diagnosis not tested: no 0x80000406 in $an_runs no-file and $af_runs with-file ADSP runs ($all_fails failures of any kind in $total runs)"
fi
test_result_finish
