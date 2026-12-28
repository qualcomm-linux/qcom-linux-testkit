#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Self-test for SoC_Infra_Interconnect_Dmesg_Validation. It runs the real run.sh
# against the sample kernel logs in this directory, through a stand-in dmesg and
# journalctl placed first in PATH, so the shared capture, the access gate and the
# classifier all run exactly as on a device. It reads no real kernel log and writes
# only inside a temporary directory.
#
# Each sample starts with a line "# EXPECT verdict=<PASS|FAIL|SKIP> errors=<n>
# ignored=<n> [escaped=1]". The line is removed before the sample is replayed.
# escaped=1 also checks that LAVA tokens are neutralized in the console output
# while the retained artifact keeps the raw line.
#
# Usage: ./check_fixtures.sh
# Exit status: 0 when every case behaves as expected, 1 otherwise.

FIX_DIR="$(cd "$(dirname "$0")" && pwd)" || exit 1
SUITE_DIR="$(dirname "$FIX_DIR")"
TESTNAME="SoC_Infra_Interconnect_Dmesg_Validation"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
BIN="$WORK/bin"
RUN="$WORK/run"
mkdir -p "$BIN" || exit 1

# Stand-in dmesg. FIXTURE_DMESG_MODE selects: log (print the sample and succeed),
# partial (print the sample, then fail) or denied (print nothing and fail).
cat >"$BIN/dmesg" <<'STUB'
#!/bin/sh
case "${FIXTURE_DMESG_MODE:-log}" in
    log)
        sed '/^# EXPECT /d' "$FIXTURE_LOG"
        ;;
    partial)
        sed '/^# EXPECT /d' "$FIXTURE_LOG"
        exit 1
        ;;
    denied)
        echo "dmesg: read kernel buffer failed: Operation not permitted" >&2
        exit 1
        ;;
esac
STUB

# Stand-in journalctl, so the fallback never reads the host journal. It prints
# FIXTURE_JOURNAL_LOG when that is set and fails otherwise.
cat >"$BIN/journalctl" <<'STUB'
#!/bin/sh
if [ -n "${FIXTURE_JOURNAL_LOG:-}" ]; then
    sed '/^# EXPECT /d' "$FIXTURE_JOURNAL_LOG"
    exit 0
fi
echo "journalctl: no access" >&2
exit 1
STUB
# Stand-in grep. It runs the real grep, except that it fails with status 2, as a
# read or write error would, when FIXTURE_GREP_FAIL_ON is set and appears in the
# arguments. This breaks one classifier stage at a time.
cat >"$BIN/grep" <<'STUB'
#!/bin/sh
if [ -n "${FIXTURE_GREP_FAIL_ON:-}" ]; then
    case "$*" in
        *"$FIXTURE_GREP_FAIL_ON"*)
            echo "grep: simulated read error" >&2
            exit 2
            ;;
    esac
fi
exec "$FIXTURE_REAL_GREP" "$@"
STUB
chmod +x "$BIN/dmesg" "$BIN/journalctl" "$BIN/grep" || exit 1

REAL_GREP="$(command -v grep)" || exit 1
TOTAL=0
FAILED=0
VERDICT=""
# Optional inputs of run_suite, reset after every use: GREP_FAIL_ON breaks the grep
# stage whose arguments contain the text, and PRECREATE_DIR makes a directory of
# that name in the run directory, so the artifact of the same name cannot be created.
GREP_FAIL_ON=""
PRECREATE_DIR=""

# run_suite <dmesg-mode> <sample> [journal-sample]
# Runs the suite in an empty directory and sets VERDICT from its result file.
run_suite() {
    rm -rf "$RUN"
    mkdir -p "$RUN" || exit 1
    if [ -n "$PRECREATE_DIR" ]; then
        mkdir "$RUN/$PRECREATE_DIR" || exit 1
    fi
    (
        cd "$RUN" || exit 1
        PATH="$BIN:$PATH" FIXTURE_DMESG_MODE="$1" FIXTURE_LOG="$2" FIXTURE_JOURNAL_LOG="${3:-}" \
            FIXTURE_REAL_GREP="$REAL_GREP" FIXTURE_GREP_FAIL_ON="$GREP_FAIL_ON" \
            sh "$SUITE_DIR/run.sh" >console.log 2>&1
    )
    VERDICT=$(awk '{ print $NF }' "$RUN/$TESTNAME.res" 2>/dev/null)
    GREP_FAIL_ON=""
    PRECREATE_DIR=""
}

# count_lines <file>: prints the number of lines, or "missing".
count_lines() {
    if [ -f "$1" ]; then
        grep -c '' "$1"
    else
        echo missing
    fi
}

# report <case> <problems>: an empty problem list is a pass.
report() {
    TOTAL=$((TOTAL + 1))
    if [ -z "$2" ]; then
        printf 'ok    %s\n' "$1"
    else
        printf 'FAIL  %s:%s\n' "$1" "$2"
        FAILED=$((FAILED + 1))
    fi
}

for sample in "$FIX_DIR"/*.log; do
    name="${sample##*/}"
    expect=$(sed -n 's/^# EXPECT //p' "$sample" | sed -n '1p')
    want_verdict=$(printf '%s\n' "$expect" | sed -n 's/.*verdict=\([A-Z]*\).*/\1/p')
    want_errors=$(printf '%s\n' "$expect" | sed -n 's/.*errors=\([0-9]*\).*/\1/p')
    want_ignored=$(printf '%s\n' "$expect" | sed -n 's/.*ignored=\([0-9]*\).*/\1/p')
    want_escaped=0
    case "$expect" in
        *escaped=1*)
            want_escaped=1
            ;;
    esac

    run_suite log "$sample"
    problems=""
    [ "$VERDICT" = "$want_verdict" ] || problems="$problems verdict=${VERDICT:-none} (expected $want_verdict)"
    got_errors=$(count_lines "$RUN/interconnect_errors.log")
    [ "$got_errors" = "$want_errors" ] || problems="$problems errors=$got_errors (expected $want_errors)"
    got_ignored=$(count_lines "$RUN/interconnect_ignored.log")
    [ "$got_ignored" = "$want_ignored" ] || problems="$problems ignored=$got_ignored (expected $want_ignored)"
    if [ "$want_escaped" -eq 1 ]; then
        # The shared helper log_file_with_label_escaped turns "<LAVA_" into "< LAVA_".
        # The raw form is the one LAVA parses, the escaped form still shows the text.
        if grep -q '<LAVA_' "$RUN/console.log"; then
            problems="$problems a raw LAVA token reached the console"
        fi
        grep -q '< LAVA_SIGNAL' "$RUN/console.log" || problems="$problems no escaped token in the console"
        grep -q 'LAVA_SIGNAL' "$RUN/interconnect_lines.log" || problems="$problems the artifact lost the raw line"
    fi
    report "$name" "$problems"
done

# Access cases. A capture that failed must never be classified, whatever it holds.
run_suite partial "$FIX_DIR/pass_clean.log"
problems=""
[ "$VERDICT" = "SKIP" ] || problems=" verdict=${VERDICT:-none} (expected SKIP, a failed dmesg must not give PASS)"
report "access: dmesg fails after a clean partial log" "$problems"

run_suite partial "$FIX_DIR/fail_bcm_amc_vote.log"
problems=""
[ "$VERDICT" = "SKIP" ] || problems=" verdict=${VERDICT:-none} (expected SKIP, the capture is incomplete)"
report "access: dmesg fails after a partial log with an error" "$problems"

run_suite denied "$FIX_DIR/pass_clean.log"
problems=""
[ "$VERDICT" = "SKIP" ] || problems=" verdict=${VERDICT:-none} (expected SKIP)"
grep -q 'not accessible' "$RUN/console.log" || problems="$problems the SKIP reason was not reported"
report "access: dmesg denied and no journal" "$problems"

run_suite denied "$FIX_DIR/pass_clean.log" "$FIX_DIR/fail_bcm_amc_vote.log"
problems=""
[ "$VERDICT" = "FAIL" ] || problems=" verdict=${VERDICT:-none} (expected FAIL through the journalctl fallback)"
report "access: dmesg denied, journal fallback holds an error" "$problems"

run_suite denied "$FIX_DIR/pass_clean.log" "$FIX_DIR/pass_clean.log"
problems=""
[ "$VERDICT" = "PASS" ] || problems=" verdict=${VERDICT:-none} (expected PASS through the journalctl fallback)"
report "access: dmesg denied, journal fallback is clean" "$problems"

# Classifier stage failures. A grep status of 1 means "no match" and is fine, any
# other failure must end in FAIL, so a stage that could not run is never read as a
# clean scan.
GREP_FAIL_ON='timed out'
run_suite log "$FIX_DIR/fail_existing_patterns.log"
problems=""
[ "$VERDICT" = "FAIL" ] || problems=" verdict=${VERDICT:-none} (expected FAIL, an error line must not be hidden by a failed stage)"
grep -q 'stage critical failed' "$RUN/console.log" || problems="$problems the failed stage was not named"
report "stage: the critical filter fails" "$problems"

GREP_FAIL_ON='cpufreq '
run_suite log "$FIX_DIR/pass_clean.log"
problems=""
[ "$VERDICT" = "FAIL" ] || problems=" verdict=${VERDICT:-none} (expected FAIL, the replay stage must not be hidden by a pipeline)"
grep -q 'stage key-words failed' "$RUN/console.log" || problems="$problems the failed stage was not named"
report "stage: the replay filter fails" "$problems"

GREP_FAIL_ON='-v ^[[:space:]]*$'
run_suite log "$FIX_DIR/fail_existing_patterns.log"
problems=""
[ "$VERDICT" = "FAIL" ] || problems=" verdict=${VERDICT:-none} (expected FAIL, a failed ignore list must not become a PASS)"
grep -q 'stage ignore-list failed' "$RUN/console.log" || problems="$problems the failed stage was not named"
report "stage: the ignore-list filter fails" "$problems"

PRECREATE_DIR='interconnect_candidates.log'
run_suite log "$FIX_DIR/fail_existing_patterns.log"
problems=""
[ "$VERDICT" = "FAIL" ] || problems=" verdict=${VERDICT:-none} (expected FAIL, an artifact that cannot be created must not become a PASS)"
report "stage: an artifact cannot be created" "$problems"

printf 'self-test: %s cases, %s failed\n' "$TOTAL" "$FAILED"
[ "$FAILED" -eq 0 ]
