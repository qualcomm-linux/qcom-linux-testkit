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

TESTNAME="SoC_Infra_Interconnect_Dmesg_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# The kernel log is captured by scan_dmesg_errors into this directory. The
# retained snapshot and the access diagnostics are read from there.
KERNEL_DIR="./kernel"
LINES_FILE="./interconnect_lines.log"
KEY_CANDIDATES_FILE="./interconnect_key_candidates.log"
KEY_FILE="./interconnect_key_lines.log"
CANDIDATES_FILE="./interconnect_candidates.log"
IGNORE_RAW_FILE="./interconnect_ignore_raw.patterns"
IGNORE_FILE="./interconnect_ignore.patterns"
IGNORED_FILE="./interconnect_ignored.log"
ERRORS_FILE="./interconnect_errors.log"
REPLAY_LINES=50

# scan_dmesg_errors is used here to capture the log and report its access status.
# The verdict comes from the classifier below, so this module name is chosen to
# match no real driver and the scan adds no findings of its own.
CAPTURE_ONLY_MODULE='interconnect-dmesg-capture-only'

# Kernel log lines that belong to the interconnect, RPMh and CPU frequency
# drivers. Matched anywhere in the line, case-insensitively.
INTERCONNECT_REGEX='snoc|cnoc|qnoc|icc|rpmh|bcm|core-init|interconnect|cpufreq|cpu'

# The same words without the bare "cpu", which matches many unrelated lines. Only
# used to choose which lines are replayed in the job log as evidence. Module-list
# dumps ("Modules linked in") and other continuation lines, which have extra
# spaces after the timestamp, are left out of the replay as well, because module
# names such as icc_bwmon or btbcm contain the words.
KEY_REGEX='snoc|cnoc|qnoc|icc|rpmh|bcm|core-init|interconnect|cpufreq'

# Critical messages among those lines, matched case-insensitively. The last two
# alternatives are exact kernel messages. The BCM voter (bcm-voter.c) prints
# "Error sending AMC|WAKE|SLEEP RPMH requests (<errno>)" when an RPMh vote fails,
# for example -110 for a timeout, and qcom-cpufreq-hw.c prints "CPUFreq HW driver
# failed to register" when the driver cannot register with the cpufreq core.
# Neither contains a generic critical word, so they are listed on their own.
CRITICAL_REGEX='timed out|timeout|invalid resource|failed freq|update failed|failed to update|Error sending (AMC|WAKE|SLEEP) RPMH requests|CPUFreq HW driver failed to register'

# Known non-critical messages, one extended regular expression per line. A
# message that matches one of them is not an error, even if it contains a
# critical word. To ignore another message, add its regular expression here.
# - The WFx line is a CPU feature report that only contains the word "timeout".
# - A vote error with -517 (EPROBE_DEFER) means the provider asked for the probe
#   to be retried, which is a deferral and not a failed vote.
IGNORE_PATTERNS='
CPU[[:space:]]+features:[[:space:]]+detected:[[:space:]]+WFx[[:space:]]+with[[:space:]]+timeout[[:space:]]*$
Error[[:space:]]+sending[[:space:]]+(AMC|WAKE|SLEEP)[[:space:]]+RPMH[[:space:]]+requests[[:space:]]+\(-517\)[[:space:]]*$
'

# icc_fail <message>
# Ends the run with FAIL. Used when the classifier cannot produce a trustworthy
# result, so missing output is never read as a clean scan.
icc_fail() {
    test_result_finish "FAIL" "$TESTNAME FAIL: $1"
}

# icc_stage <stage> <output-file> <grep-arguments...>
# Runs one grep stage and writes its selection to <output-file>. grep exits 0 when
# it selects lines and 1 when it selects none, and both are valid answers of a
# filter. Any other status is a read, write or usage error, and the output must
# not then be taken for "nothing found", so it ends the run with FAIL. The output
# file is created first and checked afterwards, because a failed redirection also
# exits with 1.
icc_stage() {
    ics_stage="$1"
    ics_out="$2"
    shift 2
    if ! printf '' >"$ics_out"; then
        icc_fail "stage $ics_stage cannot create $ics_out in $(pwd)"
    fi
    grep "$@" >"$ics_out"
    ics_rc=$?
    case "$ics_rc" in
        0|1)
            ;;
        *)
            icc_fail "stage $ics_stage failed (grep rc=$ics_rc), $ics_out is not a valid result"
            ;;
    esac
    if [ ! -f "$ics_out" ]; then
        icc_fail "stage $ics_stage left no output file $ics_out"
    fi
}

# icc_count <stage> <file>
# Sets ICC_COUNT to the number of lines in <file>. A count of 0 is valid, a read
# error is not.
icc_count() {
    ICC_COUNT=$(grep -c '' "$2")
    icc_count_rc=$?
    case "$icc_count_rc" in
        0|1)
            ;;
        *)
            icc_fail "stage $1 cannot count the lines of $2 (grep rc=$icc_count_rc)"
            ;;
    esac
    case "$ICC_COUNT" in
        ''|*[!0-9]*)
            icc_fail "stage $1 got no line count for $2"
            ;;
    esac
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# The classifier only needs grep. The shared package recovery runs when the image
# allows it, and the test skips when grep is still missing.
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

# Start from empty artifacts, so no file of an earlier run stays beside this result.
rm -rf "$KERNEL_DIR"
for icc_artifact in "$LINES_FILE" "$KEY_CANDIDATES_FILE" "$KEY_FILE" "$CANDIDATES_FILE" \
    "$IGNORE_RAW_FILE" "$IGNORE_FILE" "$IGNORED_FILE" "$ERRORS_FILE"; do
    if ! printf '' >"$icc_artifact"; then
        test_result_finish "FAIL" "$TESTNAME FAIL: cannot create the log files in $(pwd)"
    fi
done

# The kernel log is an optional interface: dmesg can be missing or restricted.
# That is an environment condition, so it ends in a SKIP, not a FAIL. The shared
# capture also tries journalctl and rejects a capture whose command failed, so an
# incomplete log is never classified as a clean one.
export KERNEL_LOG_JOURNAL_FALLBACK=1
scan_dmesg_errors "$KERNEL_DIR" "$CAPTURE_ONLY_MODULE" || true
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: the kernel log is not accessible or is empty (status=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}, details in ${DMESG_ACCESS_LOG:-$KERNEL_DIR/dmesg_access.log})"
fi
SNAPSHOT_FILE="$DMESG_SNAPSHOT"
icc_count capture "$SNAPSHOT_FILE"
log_info "Kernel log captured: $ICC_COUNT lines in $SNAPSHOT_FILE (provider=${DMESG_ACCESS_PROVIDER:-unknown})"

# Select the interconnect-related lines. The kernel log is a ring buffer, so an
# empty selection means the boot messages are gone and nothing can be judged.
icc_stage lines "$LINES_FILE" -iE "$INTERCONNECT_REGEX" "$SNAPSHOT_FILE"
icc_count lines "$LINES_FILE"
lines_total=$ICC_COUNT
log_info "Interconnect-related lines: $lines_total (artifact: $LINES_FILE)"

# The replay lines go through two stages with a file between them, so a failure of
# the first grep is not hidden by the status of the second.
icc_stage key-words "$KEY_CANDIDATES_FILE" -iE "$KEY_REGEX" "$LINES_FILE"
icc_stage key-continuation "$KEY_FILE" -vE 'Modules linked in|^\[[^]]*\][[:space:]]{2,}' "$KEY_CANDIDATES_FILE"
icc_count key-lines "$KEY_FILE"
log_info "Lines with interconnect-specific words: $ICC_COUNT (artifact: $KEY_FILE)"
# The replay is a displayed copy: log_file_with_label neutralizes LAVA tokens in it
# and leaves the artifact as captured.
log_file_with_label "INTERCONNECT-DMESG" "$KEY_FILE" "$REPLAY_LINES"

if [ "$lines_total" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no interconnect-related line is left in the kernel log, the ring buffer may have wrapped"
fi

# Pick the lines that contain a critical word, then drop the known harmless ones.
icc_stage critical "$CANDIDATES_FILE" -iE "$CRITICAL_REGEX" "$LINES_FILE"
if ! printf '%s\n' "$IGNORE_PATTERNS" >"$IGNORE_RAW_FILE"; then
    icc_fail "cannot write $IGNORE_RAW_FILE in $(pwd)"
fi
icc_stage ignore-list "$IGNORE_FILE" -v '^[[:space:]]*$' "$IGNORE_RAW_FILE"
if [ -s "$IGNORE_FILE" ]; then
    icc_stage ignored "$IGNORED_FILE" -iE -f "$IGNORE_FILE" "$CANDIDATES_FILE"
    icc_stage errors "$ERRORS_FILE" -ivE -f "$IGNORE_FILE" "$CANDIDATES_FILE"
else
    icc_stage errors "$ERRORS_FILE" -e '' "$CANDIDATES_FILE"
fi

# Every candidate is either ignored or an error. A difference means one of the
# stages did not produce what it should, which must not become a PASS.
icc_count candidates "$CANDIDATES_FILE"
candidates_total=$ICC_COUNT
icc_count ignored "$IGNORED_FILE"
ignored_total=$ICC_COUNT
icc_count errors "$ERRORS_FILE"
error_total=$ICC_COUNT
if [ "$((ignored_total + error_total))" -ne "$candidates_total" ]; then
    icc_fail "classifier output is inconsistent (candidates=$candidates_total ignored=$ignored_total errors=$error_total)"
fi

# These loops display kernel-log text directly, so they neutralize LAVA tokens the
# same way. The artifacts are not changed.
while IFS= read -r ignored_line || [ -n "$ignored_line" ]; do
    lava_escape_text "$ignored_line"
    log_info "Ignoring known non-critical message: $LAVA_ESCAPED_TEXT"
done <"$IGNORED_FILE"

if [ "$error_total" -gt 0 ]; then
    while IFS= read -r error_line || [ -n "$error_line" ]; do
        lava_escape_text "$error_line"
        log_fail "Critical interconnect message: $LAVA_ESCAPED_TEXT"
    done <"$ERRORS_FILE"
    test_result_record "FAIL" "$error_total critical interconnect/NOC kernel messages found (see $ERRORS_FILE)"
else
    test_result_record "PASS" "No critical interconnect/NOC kernel messages in $lines_total lines (ignored known messages: $ignored_total)"
fi

rm -f "$IGNORE_RAW_FILE"
test_result_finish
