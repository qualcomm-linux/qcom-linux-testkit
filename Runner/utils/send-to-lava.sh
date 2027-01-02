#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Emit LAVA testcase signals from a result file.
#
# LAVA parses TESTCASE signals from the serial console. On noisy systems,
# asynchronous kernel printk messages can be interleaved into userspace stdout
# and corrupt the signal line, for example:
#
# <<<LAVA_SIGNAL_TESTCASE TEST_CASE_ID=OpenCV [ 192.9] qcom,... RESULT=PASS>>>
#
# LAVA's optional lava-signal: kmsg transport serializes protocol messages with
# kernel output. Honor its KMSG environment flag for testcase signals too.
# Without that flag this script minimizes stdout interleaving by:
# - validating/sanitizing result-file content before emitting signals
# - lowering kernel console_loglevel only for the tiny critical section where
# the LAVA signal line is printed, when /proc/sys/kernel/printk is writable
# - emitting each LAVA signal as one userspace printf operation
# - waiting briefly after quieting (a kernel record the console is already
#   writing finishes first) and after the printf (the signal leaves the
#   serial transmit buffer before kernel records may reach the console again)
# - restoring the exact original printk settings afterwards
# - removing the temporary signal buffer explicitly after emission
#
# Important: this does not suppress kernel logs during test execution. The
# printk loglevel is changed only around the LAVA signal printf, after the test
# has already completed and is reporting the result. Kernel messages generated
# during that short window remain available in the kernel ring buffer via dmesg.
#
# If /proc/sys/kernel/printk is not writable, the script does not change printk
# settings and falls back to the existing safe printf behavior. It intentionally
# does not use "dmesg -n" as a fallback because that cannot restore the exact
# original console loglevel.

RESULT_FILE="${1:-}"
STRICT=0
LEGACY_TESTCASE_ID=""
EXPECTED_TESTCASE_ID=""
INVALID_RESULTS=0
SIGNAL_FILE=""
PRINTK_SAVED=""
PRINTK_CHANGED=0

# parse_args
# Parse optional publication checks without changing legacy callers.
parse_args() {
    [ "$#" -gt 0 ] && shift
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --strict)
                STRICT=1
                shift
                ;;
            --legacy-testcase-id)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                    echo "[ERROR] --legacy-testcase-id requires a testcase name" >&2
                    return 1
                fi
                LEGACY_TESTCASE_ID="$2"
                shift 2
                ;;
            --expected-testcase-id)
                if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                    echo "[ERROR] --expected-testcase-id requires a testcase name" >&2
                    return 1
                fi
                EXPECTED_TESTCASE_ID="$2"
                STRICT=1
                shift 2
                ;;
            *)
                echo "[ERROR] Unknown publication option: $1" >&2
                return 1
                ;;
        esac
    done
}

parse_args "$@" || exit 1

valid_result() {
    case "$1" in
        PASS|FAIL|SKIP|UNKNOWN)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

sanitize_testcase_id() {
    # LAVA testcase IDs should be token-safe. Keep only characters that do not
    # interfere with signal parsing.
    printf '%s' "$1" | tr -dc '[:alnum:]_.:-'
}

save_and_quiet_kernel_console() {
    PRINTK_SAVED=""
    PRINTK_CHANGED=0

    # /proc/sys/kernel/printk format:
    # console_loglevel default_message_loglevel minimum_console_loglevel default_console_loglevel
    #
    # Set only console_loglevel to 1 while preserving the remaining fields.
    # This keeps only KERN_EMERG on the console during the LAVA signal printf.
    if [ -r /proc/sys/kernel/printk ] && [ -w /proc/sys/kernel/printk ]; then
        PRINTK_SAVED="$(cat /proc/sys/kernel/printk 2>/dev/null || true)"

        if [ -n "$PRINTK_SAVED" ]; then
            quiet_printk="$(
                printf '%s\n' "$PRINTK_SAVED" |
                awk 'NF >= 4 { $1 = 1; print }'
            )"

            if [ -n "$quiet_printk" ]; then
                if printf '%s\n' "$quiet_printk" > /proc/sys/kernel/printk 2>/dev/null; then
                    PRINTK_CHANGED=1
                fi
            fi
        fi
    fi

    return 0
}

# console_settle
# Give the serial console time to finish what it is writing. printf returns
# once the line is in the tty buffer, not when it has left the UART; a kernel
# record printed in that window splices the signal (seen with continuous DPU
# vblank-timeout logs). Only used while printk is quieted.
console_settle() {
    [ "$PRINTK_CHANGED" = "1" ] || return 0
    sleep 0.3 2>/dev/null || sleep 1
}

restore_kernel_console() {
    if [ "$PRINTK_CHANGED" = "1" ] &&
       [ -n "$PRINTK_SAVED" ] &&
       [ -w /proc/sys/kernel/printk ]; then
        printf '%s\n' "$PRINTK_SAVED" > /proc/sys/kernel/printk 2>/dev/null || true
    fi

    PRINTK_SAVED=""
    PRINTK_CHANGED=0
}

cleanup() {
    restore_kernel_console
    if [ -n "$SIGNAL_FILE" ]; then
        rm -f "$SIGNAL_FILE"
    fi
}

trap cleanup EXIT HUP INT TERM


if [ -z "$RESULT_FILE" ]; then
    echo "[WARNING] Result file argument missing" >&2
    [ "$STRICT" -eq 1 ] && exit 1
    exit 0
fi

# Keep the publication buffer under the invocation CWD, with no shared PID name.
SIGNAL_FILE=$(mktemp "$PWD/lava-signals.XXXXXX") || exit 1

# Collect validated signals in a buffer first.
#
# Expected result-file formats:
# <testcase> <result>
# <testcase> ... <result>
#
# The first field is testcase id and the last field is result.
if [ -f "$RESULT_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        # Result files are token-based:
        # first token = testcase id
        # last token = result
        #
        # Intentional word splitting is used here to parse token fields.
        set -f
        # shellcheck disable=SC2086
        set -- $line
        set +f

        [ "$#" -gt 0 ] || continue

        case "$1" in
            \#*)
                continue
                ;;
        esac

        if [ "$#" -eq 1 ] && [ -n "$LEGACY_TESTCASE_ID" ]; then
            set -- "$LEGACY_TESTCASE_ID" "$1"
        fi

        if [ "$#" -lt 2 ]; then
            echo "[WARNING] Ignoring malformed result line: $line" >&2
            INVALID_RESULTS=1
            continue
        fi

        testcase="$1"

        result=""
        for token in "$@"; do
            result="$token"
        done

        result="$(printf '%s' "$result" | tr '[:lower:]' '[:upper:]')"
        testcase_clean="$(sanitize_testcase_id "$testcase")"

        if [ -z "$testcase_clean" ]; then
            echo "[WARNING] Ignoring result line with invalid testcase id: $line" >&2
            INVALID_RESULTS=1
            continue
        fi

        if [ "$STRICT" -eq 1 ]; then
            if [ "$#" -ne 2 ] || [ "$testcase_clean" != "$testcase" ] ||
               [ "$result" = UNKNOWN ] ||
               { [ -n "$EXPECTED_TESTCASE_ID" ] && [ "$testcase" != "$EXPECTED_TESTCASE_ID" ]; }; then
                echo "[WARNING] Invalid strict result: $line" >&2
                INVALID_RESULTS=1
                continue
            fi
        fi

        if valid_result "$result"; then
            printf '<<<LAVA_SIGNAL_TESTCASE TEST_CASE_ID=%s RESULT=%s>>>\n' \
                "$testcase_clean" "$result" >> "$SIGNAL_FILE"
        else
            echo "[WARNING] Ignoring result line with invalid result: $line" >&2
            INVALID_RESULTS=1
        fi
    done < "$RESULT_FILE"
else
    echo "[WARNING] Result file missing: $RESULT_FILE" >&2
fi

if [ "$STRICT" -eq 1 ] &&
   { [ "$INVALID_RESULTS" -ne 0 ] || [ ! -s "$SIGNAL_FILE" ]; }; then
    echo "[ERROR] No complete valid result set to publish from $RESULT_FILE" >&2
    exit 1
fi

# Emit signals with the smallest possible critical section.
#
# Kernel console quieting is applied only around the individual printf (with a
# short settle before and after it) and restored afterwards. Test execution logs remain visible; only asynchronous
# printk injection into the LAVA protocol line is avoided.
if [ -s "$SIGNAL_FILE" ]; then
    while IFS= read -r signal_line || [ -n "$signal_line" ]; do
        [ -n "$signal_line" ] || continue

        if [ -n "${KMSG:-}" ]; then
            # Match lava-common-functions, including the priority that keeps
            # protocol records visible at a reduced console loglevel. Do not
            # echo another signal to stdout, LAVA would count it twice.
            if ! printf '<0>%s\n' "$signal_line" > /dev/kmsg; then
                echo "[ERROR] LAVA kmsg publication failed, result retained in $RESULT_FILE" >&2
                exit 1
            fi
        else
            save_and_quiet_kernel_console
            console_settle
            if ! printf '\n%s\n\n' "$signal_line"; then
                echo "[ERROR] LAVA stdout publication failed, result retained in $RESULT_FILE" >&2
                exit 1
            fi
            console_settle
            restore_kernel_console
        fi
    done < "$SIGNAL_FILE"
fi

# Explicit cleanup after signal emission. The trap remains as backup for early
# exits or interruptions.
rm -f "$SIGNAL_FILE"
