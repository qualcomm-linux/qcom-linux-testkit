#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Arch_Timer_Rate_Accuracy: measure how fast the architected counter really
# runs, through CLOCK_MONOTONIC_RAW, against a clock path that does not go
# through CNTFRQ_EL0 or the DT clock-frequency (an RTC, else the kernel NTP
# frequency correction), and compare it with the rate the kernel registered
# from them.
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

TESTNAME="Arch_Timer_Rate_Accuracy"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
WINDOW=30
MAX_PPM=500
MAX_HALF_DIFF_PPM=50
RTC_REQ=auto

usage() {
    cat <<EOF2
Usage: $0 [--window S] [--max-ppm X] [--max-half-diff-ppm X] [--rtc DEV]

  --window S             Measurement window in seconds, 10 to 600
                         (default $WINDOW)
  --max-ppm X            Largest allowed counter rate error in ppm
                         (default $MAX_PPM)
  --max-half-diff-ppm X  Largest allowed rate difference between the two
                         halves of the window in ppm, on top of their edge
                         uncertainties (default $MAX_HALF_DIFF_PPM)
  --rtc DEV              RTC character device to measure against (default:
                         the unique hctosys RTC, else the sole or first
                         readable RTC). When DEV is absent or unreadable,
                         its sysfs since_epoch is used, else the test SKIPs.

CLOCK_MONOTONIC_RAW advances at the rate the kernel registered for the
arch counter. An RTC counts seconds through its own clock path, independent
of CNTFRQ_EL0 and the DT clock-frequency, though often derived from the same
crystal, so timing CLOCK_MONOTONIC_RAW against its second edges shows a
mis-programmed or misreported counter rate, not the crystal error. Without
an RTC the NTP frequency correction of a synchronized kernel is used; the
kernel clamps it to +/-500 ppm, and a correction at the clamp is a FAIL.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --window|--max-ppm|--max-half-diff-ppm|--rtc)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --window) WINDOW="$2" ;;
                    --max-ppm) MAX_PPM="$2" ;;
                    --max-half-diff-ppm) MAX_HALF_DIFF_PPM="$2" ;;
                    *) RTC_REQ="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$WINDOW" 10 600 || return 1
    decimal_greater_than "$MAX_PPM" 0 || return 1
    decimal_greater_than "$MAX_HALF_DIFF_PPM" 0 || return 1
    [ -n "$RTC_REQ" ] || return 1
}

# cleanup: stop a measurement still running when the suite is interrupted.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--window takes 10..600 s, --max-ppm and --max-half-diff-ppm a positive number)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
log_info "Selection: window=${WINDOW}s max_ppm=$MAX_PPM max_half_diff_ppm=$MAX_HALF_DIFF_PPM rtc=$RTC_REQ kernel=$(uname -r)"

case "$(uname -m 2>/dev/null)" in
    aarch64|arm64|armv8*|arm*) : ;;
    *) test_result_finish SKIP "not an ARM target ($(uname -m)); architected timer absent" ;;
esac
cur_cs="$(read_first_line /sys/devices/system/clocksource/clocksource0/current_clocksource)"
[ "$cur_cs" = arch_sys_counter ] ||
    test_result_finish FAIL "current clocksource is '${cur_cs:-unreadable}', not arch_sys_counter, so CLOCK_MONOTONIC_RAW does not measure the arch counter"
command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the counter rate measurement needs nanosecond CLOCK_MONOTONIC_RAW reads around RTC reads (image: python3 with ctypes)"

banner="$(arch_timer_banner || true)"
reg_hz="${banner%% *}"
[ -n "$reg_hz" ] || reg_hz="$(arch_timer_dt_rate_hz || true)"
log_info "registered counter rate: ${reg_hz:-unknown} Hz (kernel log '${banner:-none}', DT clock-frequency '$(arch_timer_dt_rate_hz || printf none)')"

# Independent clock path: an RTC, through /dev/rtcN or its sysfs since_epoch.
rtc_capture_inventory "$OUT_DIR/rtc_devices.tsv"
log_info "RTC discovery: usable=$RTC_USABLE_COUNT hctosys=$RTC_HCTOSYS_COUNT"
rtc_select_device "$RTC_REQ"
sel_rc=$?
rtc_dev=""
rtc_sysfs=""
if [ "$sel_rc" -eq 1 ]; then
    test_result_finish FAIL "--rtc '$RTC_REQ' does not resolve to a /dev/rtc* path; give an RTC character device such as /dev/rtc0"
elif [ "$sel_rc" -eq 0 ]; then
    rtc_dev="$SELECTED_RTC"
    log_info "RTC selected: $rtc_dev ($SELECTED_RTC_SOURCE)"
elif [ "$RTC_REQ" != auto ]; then
    # A well-formed /dev/rtcN that is absent or unreadable: the same RTC
    # through sysfs, else SKIP as RTC_Validation does.
    req_real="$(readlink -f "$RTC_REQ" 2>/dev/null || true)"
    req_real="${req_real:-$RTC_REQ}"
    req_sysfs="/sys/class/rtc/${req_real##*/}/since_epoch"
    req_epoch="$(rtc_read_value "$req_sysfs" "")"
    if is_unsigned_number "$req_epoch"; then
        rtc_sysfs="$req_sysfs"
        log_info "RTC selected: $rtc_sysfs (--rtc $RTC_REQ is absent or unreadable, using the same RTC through sysfs, since_epoch=$req_epoch)"
    else
        test_result_finish SKIP "--rtc $RTC_REQ is absent or unreadable (resolves to $req_real) and $req_sysfs gives no time ('${req_epoch:-unreadable}'); choose a readable RTC listed in $OUT_DIR/rtc_devices.tsv, or leave --rtc unset for automatic selection"
    fi
elif [ -n "$RTC_FIRST_USABLE" ]; then
    rtc_dev="$RTC_FIRST_USABLE"
    log_info "RTC selected: $rtc_dev (first readable of $RTC_USABLE_COUNT, any RTC is a clock path independent of CNTFRQ_EL0)"
fi
if [ -z "$rtc_sysfs" ]; then
    for d in /sys/class/rtc/rtc*; do
        [ -r "$d/since_epoch" ] || continue
        if [ -z "$rtc_dev" ] || [ "${d##*/}" = "${rtc_dev##*/}" ]; then
            rtc_sysfs="$d/since_epoch"
            [ -n "$rtc_dev" ] || log_info "RTC selected: $rtc_sysfs (no readable /dev/rtcN, using sysfs)"
            break
        fi
    done
fi
rtc_name="${rtc_dev:-$rtc_sysfs}"
rtc_drv=""
if [ -n "$rtc_name" ]; then
    rtc_base="${rtc_dev##*/}"
    [ -n "$rtc_base" ] || rtc_base="$(basename "$(dirname "$rtc_sysfs")")"
    rtc_drv="$(awk -F '\t' -v r="$rtc_base" '$1 == r { print $7 }' "$OUT_DIR/rtc_devices.tsv")"
fi

RATE_OUT="$OUT_DIR/rate.txt"
if [ -n "$rtc_name" ]; then
    set -- rate --window "$WINDOW"
    [ -z "$rtc_dev" ] || set -- "$@" --rtc "$rtc_dev"
    [ -z "$rtc_sysfs" ] || set -- "$@" --sysfs "$rtc_sysfs"
    log_info "Measuring CLOCK_MONOTONIC_RAW against $rtc_name (driver ${rtc_drv:-unknown}) second edges over ${WINDOW}s"
    run_with_bounded_timeout $((WINDOW + 30)) python3 "$TOOLS/arch_timer_client.py" "$@" >"$RATE_OUT" 2>"$OUT_DIR/rate.err"
    rate_rc=$?
    src="RTC $rtc_name (${rtc_drv:-unknown driver})"
else
    log_info "No RTC class device is readable, trying the kernel NTP frequency correction"
    python3 "$TOOLS/arch_timer_client.py" rate --ntp >"$RATE_OUT" 2>"$OUT_DIR/rate.err"
    rate_rc=$?
    src="kernel NTP frequency correction"
fi
log_file_with_label RATE "$RATE_OUT"
log_file_tail_with_label RATE-ERR "$OUT_DIR/rate.err" 5
line="$(grep '^RATE ' "$RATE_OUT" | head -n 1)"

if [ -z "$rtc_name" ] && [ "$rate_rc" -eq 2 ]; then
    test_result_finish SKIP "no independent clock: no readable RTC (/sys/class/rtc is empty or unreadable) and the kernel NTP state is unsynchronized ($line); enable the PMIC RTC in the DT or synchronize NTP"
fi
if [ "$rate_rc" -eq 124 ]; then
    test_result_finish FAIL "the rate measurement against $src did not finish within $((WINDOW + 30))s"
fi
if [ "$rate_rc" -ne 0 ] || [ -z "$line" ]; then
    rate_detail="$(system_resource_field "$line" detail)"
    rate_err="$(read_last_line "$OUT_DIR/rate.err")"
    test_result_finish FAIL "the rate measurement against $src failed (rc=$rate_rc)${rate_detail:+: $rate_detail}${rate_err:+: $rate_err}"
fi

ppm="$(system_resource_field "$line" ppm)"
unc="$(system_resource_field "$line" unc_ppm)"
log_info "KPI counter_rate_error_ppm=$ppm uncertainty_ppm=$unc source=$(system_resource_field "$line" source)"
if [ -n "$reg_hz" ]; then
    log_info "KPI measured_counter_hz=$(awk -v h="$reg_hz" -v p="$ppm" 'BEGIN { printf "%.0f", h * (1 + p / 1e6) }') registered_hz=$reg_hz"
fi
if [ "$(system_resource_field "$line" ntp_sync)" = 1 ]; then
    log_warn "NTP is synchronized: the kernel may write the RTC every 11 minutes, which can move an RTC edge inside the window"
fi
log_info "mono_vs_raw_ppm=$(system_resource_field "$line" mono_vs_raw_ppm) (NTP correction applied to CLOCK_MONOTONIC, informational)"

# kernel/time/ntp.c clamps the correction to +/-MAXFREQ (500 ppm), so a
# correction at the clamp no longer measures the counter error.
if [ "$(system_resource_field "$line" saturated)" = 1 ]; then
    test_result_finish FAIL "the kernel NTP frequency correction is ${ppm} ppm, saturated at the +/-$(system_resource_field "$line" limit_ppm) ppm kernel limit, so the counter rate may be off by more: the registered ${reg_hz:-counter} Hz rate (CNTFRQ_EL0 or DT clock-frequency) is likely not the real counter frequency"
fi

if awk -v u="$unc" -v m="$MAX_PPM" 'BEGIN { exit !(u > m) }'; then
    test_result_finish SKIP "the edge timing uncertainty ${unc} ppm of $src exceeds --max-ppm $MAX_PPM, so the rate cannot be judged; use a longer --window"
fi
if awk -v p="$ppm" -v u="$unc" -v m="$MAX_PPM" 'BEGIN { if (p < 0) p = -p; exit !(p - u <= m) }'; then
    test_result_record PASS "the arch counter runs ${ppm} ppm (+/-${unc}) against $src, within +/-$MAX_PPM ppm of the registered ${reg_hz:-counter} Hz rate"
else
    test_result_record FAIL "the arch counter runs ${ppm} ppm (+/-${unc}) against $src, beyond +/-$MAX_PPM ppm: the registered ${reg_hz:-counter} Hz rate (CNTFRQ_EL0 or DT clock-frequency) is not the real counter frequency"
fi

# Both halves of the window must agree: a counter that stalls, jumps or
# changes speed shows a different rate in one half. Healthy boards differ
# by a few ppm, so this has its own limit rather than --max-ppm: a 10 ms
# stall in a 15 s half is about 667 ppm.
first="$(system_resource_field "$line" first_ppm)"
if [ -n "$first" ]; then
    second="$(system_resource_field "$line" second_ppm)"
    lim="$(awk -v m="$MAX_HALF_DIFF_PPM" -v a="$(system_resource_field "$line" first_unc_ppm)" -v b="$(system_resource_field "$line" second_unc_ppm)" 'BEGIN { printf "%.2f", m + a + b }')"
    if awk -v a="$first" -v b="$second" -v l="$lim" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= l) }'; then
        test_result_record PASS "the rate is uniform across the window: first half ${first} ppm, second half ${second} ppm (allowed difference $lim ppm: --max-half-diff-ppm $MAX_HALF_DIFF_PPM plus both uncertainties)"
    else
        test_result_record FAIL "the rate changed within the window: first half ${first} ppm, second half ${second} ppm, difference beyond $lim ppm (--max-half-diff-ppm $MAX_HALF_DIFF_PPM plus both uncertainties): counter stall or jump, or the RTC was written during the run"
    fi
fi
test_result_finish
