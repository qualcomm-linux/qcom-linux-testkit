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

# Without init_env no shared helper exists, so write the verdict by hand and
# still exit zero, the LAVA publisher reads the result file.
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    echo "DMABUF_Heap_Kselftest FAIL" >"$SCRIPT_DIR/DMABUF_Heap_Kselftest.res"
    exit 0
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

TESTNAME="DMABUF_Heap_Kselftest"
RES_FILE="./$TESTNAME.res"
OUTPUT_FILE="./$TESTNAME.log"

DEFAULT_BINARY_PATH="/kselftest/dmabuf-heaps/dmabuf-heap"
DEFAULT_TIMEOUT=300
BINARY_PATH="$DEFAULT_BINARY_PATH"
TIMEOUT_SECS="$DEFAULT_TIMEOUT"
HEAP_DIR="/dev/dma_heap"
ARG_ERROR=""
SHOW_HELP=0

# usage
# Print the command-line help.
usage() {
    cat <<USAGE
Usage: ${0##*/} [OPTIONS] [BINARY_PATH]

Run the upstream DMA-BUF heap kselftest and judge its TAP output.

Options:
  -b, --binary-path <path>   Path to the dmabuf-heap test binary
                             (default: $DEFAULT_BINARY_PATH)
  -t, --timeout <seconds>    Bound for the test run (default: $DEFAULT_TIMEOUT)
  -h, --help                 Show this help and exit

A single positional argument is accepted as the binary path as well.

Examples:
  ${0##*/}
  ${0##*/} /custom/path/to/dmabuf-heap
  ${0##*/} --binary-path /custom/path/to/dmabuf-heap
USAGE
}

# parse_args [args...]
# Parse the command line. Errors are stored in ARG_ERROR and reported through
# the result file after initialization, so a bad option still yields a verdict.
parse_args() {
    positional_seen=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -b|--binary-path)
                if [ "$#" -lt 2 ]; then
                    ARG_ERROR="Missing value for $1"
                    return 1
                fi
                # An empty value keeps the default path.
                if [ -n "$2" ]; then
                    BINARY_PATH="$2"
                fi
                shift 2
                ;;
            -t|--timeout)
                if [ "$#" -lt 2 ]; then
                    ARG_ERROR="Missing value for $1"
                    return 1
                fi
                case "$2" in
                    ''|*[!0-9]*|0*)
                        ARG_ERROR="Invalid timeout: $2"
                        return 1
                        ;;
                esac
                TIMEOUT_SECS="$2"
                shift 2
                ;;
            -h|--help)
                SHOW_HELP=1
                return 0
                ;;
            --)
                shift
                break
                ;;
            -*)
                ARG_ERROR="Unknown option: $1"
                return 1
                ;;
            *)
                if [ "$positional_seen" -eq 1 ]; then
                    ARG_ERROR="Only one binary path may be given"
                    return 1
                fi
                positional_seen=1
                BINARY_PATH="$1"
                shift
                ;;
        esac
    done

    if [ "$#" -gt 0 ]; then
        if [ "$positional_seen" -eq 1 ] || [ "$#" -gt 1 ]; then
            ARG_ERROR="Only one binary path may be given"
            return 1
        fi
        BINARY_PATH="$1"
    fi
    return 0
}

# tap_total_field <key> <totals-line>
# Print the numeric value of "<key>:<n>" from a kselftest "# Totals:" line, or
# 0 when the key is absent.
tap_total_field() {
    key="$1"
    line="$2"

    printf '%s\n' "$line" | awk -v key="$key" '
    {
        for (i = 1; i <= NF; i++) {
            split($i, kv, ":")
            if (kv[1] == key && kv[2] ~ /^[0-9]+$/) {
                print kv[2]
                found = 1
                exit
            }
        }
    }
    END {
        if (!found) {
            print 0
        }
    }'
}

# tap_count_lines <file>
# Fallback when no totals line exists. Print "<pass> <fail> <skip>" from the
# TAP result lines. "ok ... # SKIP" lines count as skipped, not as passed.
tap_count_lines() {
    awk '
    /^ok / {
        if (toupper($0) ~ /# SKIP/) {
            skip++
        } else {
            pass++
        }
        next
    }
    /^not ok / {
        fail++
    }
    END {
        printf "%d %d %d\n", pass, fail, skip
    }' "$1"
}

parse_args "$@"
if [ "$SHOW_HELP" -eq 1 ]; then
    usage
    exit 0
fi

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

if [ -n "$ARG_ERROR" ]; then
    usage >&2
    test_result_finish "FAIL" "$TESTNAME FAIL: $ARG_ERROR"
fi

# Never install packages on the target. Every tool used below is listed here.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies grep awk tail; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

log_info "DMA-BUF heap kselftest binary: $BINARY_PATH"

if [ ! -f "$BINARY_PATH" ]; then
    log_skip "dmabuf-heap binary not found at: $BINARY_PATH"
    log_info "Pass the path with --binary-path <path> or as a positional argument"
    test_result_finish "SKIP" "$TESTNAME SKIP: dmabuf-heap binary not found at $BINARY_PATH"
fi

if [ ! -x "$BINARY_PATH" ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: dmabuf-heap binary is not executable: $BINARY_PATH"
fi

# Heap inventory, so the log shows which heaps the selftest can iterate.
if [ -d "$HEAP_DIR" ]; then
    for heap in "$HEAP_DIR"/*; do
        [ -e "$heap" ] || continue
        log_info "Heap device present: ${heap##*/}"
    done
else
    log_warn "$HEAP_DIR does not exist, the selftest is expected to report failures"
fi

if [ -z "$(kernel_config_source 2>/dev/null)" ]; then
    log_info "No readable kernel configuration, VGEM state unknown"
elif ! kernel_config_is_enabled CONFIG_DRM_VGEM; then
    log_info "CONFIG_DRM_VGEM is not enabled, the selftest skips its VGEM subtest"
fi

log_info "=== Running dmabuf-heap kselftest (timeout ${TIMEOUT_SECS}s) ==="
run_with_timeout_log "$TIMEOUT_SECS" "$OUTPUT_FILE" "$BINARY_PATH"
test_exit_code=$?

log_info "Test output ($OUTPUT_FILE):"
while IFS= read -r line; do
    log_info "$line"
done <"$OUTPUT_FILE"

if [ "$test_exit_code" -eq 124 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: dmabuf-heap did not finish within ${TIMEOUT_SECS}s"
fi

if ! grep -q "TAP version" "$OUTPUT_FILE"; then
    log_warn "Output does not appear to be in TAP format"
fi

# Parse the last totals line. When several appear, the last one is final.
totals_line=$(grep "# Totals:" "$OUTPUT_FILE" | tail -n 1)
totals_present=0
if [ -n "$totals_line" ]; then
    totals_present=1
    log_info "Test summary: $totals_line"
    pass_count=$(tap_total_field pass "$totals_line")
    fail_count=$(tap_total_field fail "$totals_line")
    skip_count=$(tap_total_field skip "$totals_line")
    error_count=$(tap_total_field error "$totals_line")
    # xfail and xpass are expected outcomes in kselftest and count as executed passes.
    xfail_count=$(tap_total_field xfail "$totals_line")
    xpass_count=$(tap_total_field xpass "$totals_line")
    pass_count=$((pass_count + xfail_count + xpass_count))
else
    log_warn "No '# Totals:' line found, counting TAP result lines instead"
    tap_counts=$(tap_count_lines "$OUTPUT_FILE")
    pass_count=${tap_counts%% *}
    tap_counts=${tap_counts#* }
    fail_count=${tap_counts%% *}
    skip_count=${tap_counts#* }
    error_count=0
fi

log_info "  Passed:  $pass_count"
log_info "  Failed:  $fail_count"
log_info "  Skipped: $skip_count"
log_info "  Errors:  $error_count"
log_info "  Exit code: $test_exit_code"

# TAP totals are authoritative. The exit code only decides when totals are absent.
if [ "$fail_count" -gt 0 ] || [ "$error_count" -gt 0 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: $fail_count failure(s), $error_count error(s)"
elif [ "$pass_count" -eq 0 ] && [ "$skip_count" -eq 0 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: no TAP test results were parsed"
elif [ "$pass_count" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: all $skip_count test(s) were skipped"
elif [ "$totals_present" -eq 0 ] && [ "$test_exit_code" -ne 0 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: no totals line and the binary exited with code $test_exit_code"
fi

if [ "$test_exit_code" -ne 0 ]; then
    log_warn "Binary exited with code $test_exit_code although the TAP totals report no failure"
fi
test_result_finish "PASS" "$TESTNAME PASS: $pass_count passed, $skip_count skipped"
