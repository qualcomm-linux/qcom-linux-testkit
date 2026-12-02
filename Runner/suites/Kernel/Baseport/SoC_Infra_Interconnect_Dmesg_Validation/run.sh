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

SNAPSHOT_FILE="./dmesg_snapshot.log"
ACCESS_FILE="./dmesg_access.log"
LINES_FILE="./interconnect_lines.log"
CANDIDATES_FILE="./interconnect_candidates.log"
IGNORE_FILE="./interconnect_ignore.patterns"
IGNORED_FILE="./interconnect_ignored.log"
ERRORS_FILE="./interconnect_errors.log"
KEY_FILE="./interconnect_key_lines.log"
REPLAY_LINES=50

# Kernel log lines that belong to the interconnect, RPMh and CPU frequency
# drivers. Matched anywhere in the line, case-insensitively.
INTERCONNECT_REGEX='snoc|cnoc|qnoc|icc|rpmh|bcm|core-init|interconnect|cpufreq|cpu'

# The same words without the bare "cpu", which matches many unrelated lines. Only
# used to choose which lines are replayed in the job log as evidence. Module-list
# dumps ("Modules linked in") and other continuation lines, which have extra
# spaces after the timestamp, are left out of the replay as well, because module
# names such as icc_bwmon or btbcm contain the words.
KEY_REGEX='snoc|cnoc|qnoc|icc|rpmh|bcm|core-init|interconnect|cpufreq'

# Critical messages among those lines, matched case-insensitively.
CRITICAL_REGEX='timed out|timeout|invalid resource|failed freq|update failed|failed to update'

# Known non-critical messages, one extended regular expression per line. A
# message that matches one of them is not an error, even if it contains a
# critical word. To ignore another message, add its regular expression here.
IGNORE_PATTERNS='
CPU[[:space:]]+features:[[:space:]]+detected:[[:space:]]+WFx[[:space:]]+with[[:space:]]+timeout[[:space:]]*$
'

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Never install packages on the target; skip when a base utility is missing.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

if ! printf '' >"$SNAPSHOT_FILE" || ! printf '' >"$ACCESS_FILE"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create the log files in $(pwd)"
fi

# The kernel log is an optional interface: dmesg can be missing or restricted.
# That is an environment condition, so it ends in a SKIP, not a FAIL.
capture_rc=127
if command -v dmesg >/dev/null 2>&1; then
    dmesg >"$SNAPSHOT_FILE" 2>"$ACCESS_FILE"
    capture_rc=$?
    # Some images return success with an empty redirected capture, so retry
    # through the shell, which then writes the file.
    if [ "$capture_rc" -eq 0 ] && [ ! -s "$SNAPSHOT_FILE" ]; then
        retry_output=$(dmesg 2>>"$ACCESS_FILE")
        capture_rc=$?
        if [ "$capture_rc" -eq 0 ] && [ -n "$retry_output" ]; then
            printf '%s\n' "$retry_output" >"$SNAPSHOT_FILE"
        fi
    fi
else
    printf 'dmesg: command not found\n' >>"$ACCESS_FILE"
fi
if [ ! -s "$SNAPSHOT_FILE" ]; then
    get_kernel_log >"$SNAPSHOT_FILE" 2>>"$ACCESS_FILE" || true
fi
if [ ! -s "$SNAPSHOT_FILE" ]; then
    log_file_with_label "DMESG-ACCESS" "$ACCESS_FILE" 12
    test_result_finish "SKIP" "$TESTNAME SKIP: the kernel log is not accessible or is empty (dmesg rc=$capture_rc, details in $ACCESS_FILE)"
fi
log_info "Kernel log captured: $(grep -c '' "$SNAPSHOT_FILE" 2>/dev/null || true) lines in $SNAPSHOT_FILE"

# Select the interconnect-related lines. The kernel log is a ring buffer, so an
# empty selection means the boot messages are gone and nothing can be judged.
grep -iE "$INTERCONNECT_REGEX" "$SNAPSHOT_FILE" >"$LINES_FILE" 2>/dev/null || true
lines_total=$(grep -c '' "$LINES_FILE" 2>/dev/null || true)
lines_total=${lines_total:-0}
log_info "Interconnect-related lines: $lines_total (artifact: $LINES_FILE)"
grep -iE "$KEY_REGEX" "$LINES_FILE" 2>/dev/null |
    grep -vE 'Modules linked in|^\[[^]]*\][[:space:]]{2,}' >"$KEY_FILE" 2>/dev/null || true
key_total=$(grep -c '' "$KEY_FILE" 2>/dev/null || true)
log_info "Lines with interconnect-specific words: ${key_total:-0} (artifact: $KEY_FILE)"
log_file_with_label "INTERCONNECT-DMESG" "$KEY_FILE" "$REPLAY_LINES"

if [ "$lines_total" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no interconnect-related line is left in the kernel log, the ring buffer may have wrapped"
fi

# Pick the lines that contain a critical word, then drop the known harmless ones.
grep -iE "$CRITICAL_REGEX" "$LINES_FILE" >"$CANDIDATES_FILE" 2>/dev/null || true
printf '%s\n' "$IGNORE_PATTERNS" | grep -v '^[[:space:]]*$' >"$IGNORE_FILE"
: >"$IGNORED_FILE"
if [ -s "$IGNORE_FILE" ]; then
    grep -iE -f "$IGNORE_FILE" "$CANDIDATES_FILE" >"$IGNORED_FILE" 2>/dev/null || true
    grep -ivE -f "$IGNORE_FILE" "$CANDIDATES_FILE" >"$ERRORS_FILE" 2>/dev/null || true
else
    cp "$CANDIDATES_FILE" "$ERRORS_FILE"
fi
[ -f "$ERRORS_FILE" ] || : >"$ERRORS_FILE"

while IFS= read -r ignored_line; do
    log_info "Ignoring known non-critical message: $ignored_line"
done <"$IGNORED_FILE"

if [ -s "$ERRORS_FILE" ]; then
    error_total=$(grep -c '' "$ERRORS_FILE" 2>/dev/null || true)
    while IFS= read -r error_line; do
        log_fail "Critical interconnect message: $error_line"
    done <"$ERRORS_FILE"
    test_result_record "FAIL" "${error_total:-some} critical interconnect/NOC kernel messages found (see $ERRORS_FILE)"
else
    ignored_total=$(grep -c '' "$IGNORED_FILE" 2>/dev/null || true)
    test_result_record "PASS" "No critical interconnect/NOC kernel messages in $lines_total lines (ignored known messages: ${ignored_total:-0})"
fi

test_result_finish
