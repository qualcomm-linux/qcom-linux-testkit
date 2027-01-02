#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Check the ordering checker against planted violations, and that systemd-analyze rejects an unknown verb and option, reports an After= cycle in verify and fails on a missing unit file

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TESTNAME="Systemd_Boot_Order_Negative_Validation"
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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    echo "$TESTNAME FAIL" >"$RES_FILE"
    exit 0
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemd_boot.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

BOOT_TO="${BOOT_TO:-180}"
EVID="$SCRIPT_DIR/results/$TESTNAME"

usage() {
    cat <<USAGE
Usage: $0 [--boot-timeout S] [--help]

  --boot-timeout S  Bounded wait for is-system-running to report running or
                    degraded, 1 to 1800 (default $BOOT_TO, env BOOT_TO)

USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --boot-timeout)
            [ "$#" -ge 2 ] || sdb_usage_error "--boot-timeout needs a value"
            BOOT_TO="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            sdb_usage_error "unknown option: $1"
            ;;
    esac
done

if ! sdb_is_uint "$BOOT_TO" || [ "$BOOT_TO" -lt 1 ] || [ "$BOOT_TO" -gt 1800 ]; then
    sdb_usage_error "--boot-timeout must be 1 to 1800, got '$BOOT_TO'"
fi

on_signal() {
    test_result_record FAIL "interrupted"
    test_result_finish
}
trap on_signal HUP INT TERM

log_info "Starting $TESTNAME (boot-timeout=${BOOT_TO}s)"
ensure_reasonable_clock || log_warn "System clock is not plausible; the suite checks no wall-clock time"
wait_for_time_sync || log_info "System clock not synchronized; the suite checks no wall-clock time"
sdb_begin "$BOOT_TO" "$EVID"

# 1. checker self-test: the ordering checker must see a planted violation and
#    accept ordered tables, otherwise a PASS of the other suites proves nothing.
T="$EVID/selftest"
mkdir -p "$T"
# columns: id type after state InactiveExit ActiveEnter ActiveExit perpetual
# InactiveEnter NRestarts (a oneshot without RemainAfterExit never becomes
# active: ActiveEnter and ActiveExit stay 0 and InactiveEnter ends its job)
row() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" "${8:-0}" "${9:-0}"
}
{ row a.service simple - active 100 200 0; row b.service simple a.service active 300 400 0; } >"$T/ok.tsv"
{ row a.service simple - active 100 500 0; row b.service simple a.service active 300 400 0; } >"$T/bad.tsv"
{ row a.service simple - active 500 600 0; row b.service simple a.service active 300 400 0; } >"$T/late.tsv"
{ row a.service oneshot - inactive 100 0 0 350; row b.service simple a.service active 300 400 0; } >"$T/oneshot-bad.tsv"
{ row a.service oneshot - inactive 100 0 0 250; row b.service simple a.service active 300 400 0; } >"$T/oneshot-ok.tsv"
{ row a.service oneshot - activating 100 0 0 0; row b.service simple a.service active 300 400 0; } >"$T/oneshot-running.tsv"
{ row a.service simple - active 100 500 0 0 1; row b.service simple a.service active 300 400 0; } >"$T/restarted.tsv"
{ row a.service simple - inactive 0 0 0; row b.service simple a.service inactive 0 0 0; } >"$T/none.tsv"
: >"$T/empty.tsv"
st_fail=0
st_first=""
for case_ in ok:0 bad:1 late:0 oneshot-bad:1 oneshot-ok:0 oneshot-running:2 restarted:2 none:2 empty:2; do
    nm=${case_%%:*}
    want=${case_##*:}
    sdb_check_order "$T/$nm.tsv" "$T/$nm.rep"
    got=$?
    echo "[selftest] $nm: checker rc=$got expected=$want: $(grep -m 1 -E '^(VIOLATION|SUMMARY)' "$T/$nm.rep")"
    if [ "$got" -ne "$want" ]; then
        st_fail=$((st_fail + 1))
        [ -n "$st_first" ] || st_first="$nm rc=$got expected=$want"
    fi
done
if [ "$st_fail" -eq 0 ]; then
    test_result_record PASS "ordering checker accepts ordered, late and oneshot-complete tables, rejects planted and oneshot-overlap ones and counts no edge on a running oneshot, a restarted dependency or an empty table"
else
    test_result_record FAIL "ordering checker verdict differs from $st_fail planted fixture(s), first: $st_first"
fi

# 2. unknown verb and unknown option are rejected with a non-zero exit
sdb_run "$EVID/badverb.txt" systemd-analyze nosuchverb
rc=$?
echo "[badverb] systemd-analyze nosuchverb rc=$rc: $(head -n 1 "$EVID/badverb.txt")"
if [ "$rc" -ne 0 ]; then
    test_result_record PASS "unknown verb rejected (exit $rc)"
else
    test_result_record FAIL "systemd-analyze nosuchverb exited 0: $(head -n 2 "$EVID/badverb.txt" | tr '\n' ';')"
fi
sdb_run "$EVID/badopt.txt" systemd-analyze blame --nosuchoption
rc=$?
echo "[badopt] systemd-analyze blame --nosuchoption rc=$rc: $(head -n 1 "$EVID/badopt.txt")"
if [ "$rc" -ne 0 ]; then
    test_result_record PASS "unknown option rejected (exit $rc)"
else
    test_result_record FAIL "systemd-analyze blame --nosuchoption exited 0: $(head -n 2 "$EVID/badopt.txt" | tr '\n' ';')"
fi

# 3. verify fixtures: valid unit, ordering cycle, missing file
sdb_run "$EVID/help.txt" systemd-analyze --help
if ! grep -q 'verify' "$EVID/help.txt"; then
    # the verify assertions did not run: the earlier PASS records must not
    # publish PASS
    test_result_finish_skip_unless_failed "systemd-analyze has no verify verb on this image (--help lists no 'verify': $(head -n 1 "$EVID/help.txt"))"
fi
V=$(mktemp -d "$EVID/units.XXXXXX" 2>/dev/null) || V=""
if [ -z "$V" ] || [ ! -d "$V" ]; then
    test_result_record FAIL "cannot create a unit fixture directory under $EVID"
    test_result_finish
fi
cleanup() {
    rm -rf "$V"
}
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
TRUE_BIN=$(command -v true 2>/dev/null || echo /bin/true)
printf '[Service]\nType=oneshot\nExecStart=%s\n' "$TRUE_BIN" >"$V/sdbok.service"
printf '[Unit]\nAfter=sdbb.service\nWants=sdbb.service\n[Service]\nType=oneshot\nExecStart=%s\n' "$TRUE_BIN" >"$V/sdba.service"
printf '[Unit]\nAfter=sdba.service\nWants=sdba.service\n[Service]\nType=oneshot\nExecStart=%s\n' "$TRUE_BIN" >"$V/sdbb.service"
for f in "$V/sdbok.service" "$V/sdba.service" "$V/sdbb.service"; do
    echo "[fixture] $f:"
    sed 's/^/    /' "$f"
done

sdb_run "$EVID/verify-ok.txt" systemd-analyze verify "$V/sdbok.service"
rc=$?
echo "[verify-ok] rc=$rc: $(head -n 3 "$EVID/verify-ok.txt" | tr '\n' ';')"
# judge only lines naming the fixture unit: verify loads the default
# dependencies and may warn about unrelated units of the image
grep 'sdbok' "$EVID/verify-ok.txt" >"$EVID/verify-ok.own" 2>/dev/null
grep -v 'sdbok' "$EVID/verify-ok.txt" >"$EVID/verify-ok.foreign" 2>/dev/null
if [ -s "$EVID/verify-ok.foreign" ]; then
    echo "[verify-ok] ignored lines about other units (first 10):"
    head -n 10 "$EVID/verify-ok.foreign" | sed 's/^/    /'
fi
if [ ! -s "$EVID/verify-ok.own" ] && ! grep -qi 'ordering cycle' "$EVID/verify-ok.txt"; then
    test_result_record PASS "verify accepts a valid unit without own diagnostics or ordering cycle (exit $rc)"
else
    vok_cycle=$(grep -m 1 -i 'ordering cycle' "$EVID/verify-ok.txt")
    test_result_record FAIL "verify of a valid unit reported: ${vok_cycle:-$(head -n 3 "$EVID/verify-ok.own" | tr '\n' ';')} exit $rc"
fi

sdb_run "$EVID/verify-cycle.txt" systemd-analyze verify "$V/sdba.service"
rc=$?
echo "[verify-cycle] rc=$rc: $(head -n 4 "$EVID/verify-cycle.txt" | tr '\n' ';')"
if grep -qi 'ordering cycle' "$EVID/verify-cycle.txt"; then
    test_result_record PASS "verify reports the planted ordering cycle (exit $rc)"
else
    test_result_record FAIL "verify did not report the After= cycle sdba<->sdbb (exit $rc): $(head -n 4 "$EVID/verify-cycle.txt" | tr '\n' ';')"
fi

sdb_run "$EVID/verify-missing.txt" systemd-analyze verify "$V/nosuch.service"
rc=$?
echo "[verify-missing] rc=$rc: $(head -n 2 "$EVID/verify-missing.txt" | tr '\n' ';')"
if [ "$rc" -ne 0 ]; then
    test_result_record PASS "verify of a missing unit file fails (exit $rc)"
else
    test_result_record FAIL "verify of a missing unit file exited 0: $(head -n 2 "$EVID/verify-missing.txt" | tr '\n' ';')"
fi

test_result_finish
