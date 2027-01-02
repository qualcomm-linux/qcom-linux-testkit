#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# --- Logging helpers ---
log() {
    level=$1
    shift
    echo "[$level] $(date '+%Y-%m-%d %H:%M:%S') - $*"
}
log_info()  { log "INFO"  "$@"; }
log_pass()  { log "PASS"  "$@"; }
log_fail()  { log "FAIL"  "$@"; }
log_error() { log "ERROR" "$@"; }
log_skip()  { log "SKIP"  "$@"; }
log_warn()  { log "WARN"  "$@"; }

# get_version_from_output <log-file> [label]
# Print the major.minor version from the first Version: line in a tool's
# version output. Diagnostics go to stderr so callers can capture stdout.
get_version_from_output() {
    if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
        printf '%s\n' "[ERROR] get_version_from_output requires a log file and optional label" >&2
        return 2
    fi

    gvfo_log="$1"
    gvfo_label=version
    if [ "$#" -eq 2 ]; then
        gvfo_label="$2"
        if [ -z "$gvfo_label" ]; then
            gvfo_label=version
        fi
    fi

    if [ ! -r "$gvfo_log" ]; then
        printf '%s\n' "[ERROR] $gvfo_label output is not readable: $gvfo_log" >&2
        return 1
    fi

    gvfo_version=$(awk '
        /^[[:space:]]*Version:[[:space:]]*/ {
            value = $0
            sub(/^[^:]*:[[:space:]]*/, "", value)
            if (match(value, /[0-9]+([.][0-9]+)+/)) {
                version = substr(value, RSTART, RLENGTH)
                split(version, parts, /[.]/)
                print parts[1] "." parts[2]
                exit
            }
        }
    ' "$gvfo_log")

    if [ -z "$gvfo_version" ]; then
        printf '%s\n' "[ERROR] Could not parse a major.minor version from $gvfo_label output: $gvfo_log" >&2
        return 1
    fi

    printf '%s\n' "$gvfo_version"
}

# version_at_least <version> <minimum>
# Compare dotted numeric versions component by component. Missing trailing
# components are treated as zero (for example, 2.4 equals 2.4.0).
version_at_least() {
    if [ "$#" -ne 2 ]; then
        return 2
    fi

    printf '%s\n%s\n' "$1" "$2" | awk '
        NR == 1 {
            actual_version = $0
            if (actual_version !~ /^[0-9]+([.][0-9]+)*$/) {
                invalid = 1
                next
            }
            actual_count = split(actual_version, actual, /[.]/)
            next
        }
        NR == 2 {
            minimum_version = $0
            if (minimum_version !~ /^[0-9]+([.][0-9]+)*$/) {
                invalid = 1
                next
            }
            minimum_count = split(minimum_version, minimum, /[.]/)
        }
        END {
            if (invalid || NR != 2) {
                exit 2
            }

            count = actual_count > minimum_count ? actual_count : minimum_count
            for (i = 1; i <= count; i++) {
                actual_part = (i <= actual_count) ? actual[i] : "0"
                minimum_part = (i <= minimum_count) ? minimum[i] : "0"
                sub(/^0+/, "", actual_part)
                sub(/^0+/, "", minimum_part)
                if (actual_part == "") actual_part = "0"
                if (minimum_part == "") minimum_part = "0"

                if (length(actual_part) > length(minimum_part)) exit 0
                if (length(actual_part) < length(minimum_part)) exit 1
                if (("x" actual_part) > ("x" minimum_part)) exit 0
                if (("x" actual_part) < ("x" minimum_part)) exit 1
            }

            exit 0
        }
    '
}
# test_result_valid_name <value>
# Check that a testcase id or result file-name fragment is a single safe token.
# The value ends up both in a file name and in a LAVA signal line, so a path
# separator, whitespace or a newline has to be rejected rather than sanitized:
# an empty id loses the reported result, a newline can emit an extra one, and a
# path-like value leaves no result file behind.
# Inputs: the value to check. Output: no stdout contract.
# Returns: 0 for a valid token, 1 otherwise. Side effects: none.
test_result_valid_name() {
    case "$1" in
        ""|*[!A-Za-z0-9_.:-]*)
            return 1
            ;;
    esac

    return 0
}

# test_create_run_directory <base-directory>
# Create a unique run directory below the base and print its absolute path.
# A timestamp alone is only second-resolution, so two invocations started in
# the same second would otherwise share one directory and overwrite each
# other's evidence.
# Inputs: the base directory. Output: the absolute run directory on stdout.
# Returns: 0 on success, 1 when the directory cannot be created.
test_create_run_directory() {
    mkdir -p "$1" || return 1
    tcrd_base="$(CDPATH='' cd "$1" && pwd -P)" || return 1
    tcrd_run="$(mktemp -d "$tcrd_base/run-$(date -u +%Y%m%d-%H%M%S).XXXXXX")" || return 1
    printf '%s\n' "$tcrd_run"
}

# test_resolve_executable <command-name> <optional-explicit-file>
# Resolve an external command without installing packages. Only an explicit,
# readable nonempty regular file may have its owner execute bit repaired.
# Output: selected absolute path on stdout, diagnostics on stderr.
# Returns: 0 when usable, 1 when discovery is absent, 2 for an invalid override.
# Side effects: chmod u+x on the explicit file only when execution is missing.
test_resolve_executable() {
    tre_name=$1
    tre_explicit=${2:-}
    if [ -n "$tre_explicit" ]; then
        tre_path=$tre_explicit
        if [ ! -f "$tre_path" ]; then
            tre_path=$(command -v "$tre_explicit" 2>/dev/null || true)
        fi
        if [ ! -f "$tre_path" ] || [ ! -r "$tre_path" ] || [ ! -s "$tre_path" ]; then
            log_error "Invalid executable override=$tre_explicit, provide a readable nonempty regular file" >&2
            return 2
        fi
        if [ ! -x "$tre_path" ]; then
            if ! chmod u+x "$tre_path" || [ ! -x "$tre_path" ]; then
                log_error "Cannot make executable override=$tre_explicit usable, check ownership and mount permissions" >&2
                return 2
            fi
        fi
    else
        tre_path=$(command -v "$tre_name" 2>/dev/null || true)
        if [ ! -f "$tre_path" ] || [ ! -r "$tre_path" ] || [ ! -s "$tre_path" ] || [ ! -x "$tre_path" ]; then
            return 1
        fi
    fi
    case "$tre_path" in
        /*)
            ;;
        *)
            tre_path="$PWD/$tre_path"
            ;;
    esac
    printf '%s\n' "$tre_path"
    return 0
}

# test_result_init <test-name> <result-file>
# Initializes shared testcase result state and removes any stale result file.
test_result_init() {
    TEST_RESULT_NAME="$1"
    TEST_RESULT_FILE="$2"
    TEST_RESULT_PASS_COUNT=0
    TEST_RESULT_FAIL_COUNT=0
    TEST_RESULT_SKIP_COUNT=0
    TEST_RESULT_FIRST_FAIL=""
    TEST_RESULT_FIRST_SKIP=""
    TEST_RESULT_INITIALIZED=0
    TEST_RESULT_FINALIZED=0
    TEST_RESULT_FINAL_STATUS=""
    TEST_RESULT_CLEANUP_DONE=0

    if [ -z "$TEST_RESULT_NAME" ] || [ -z "$TEST_RESULT_FILE" ]; then
        log_error "test_result_init requires a test name and result file"
        return 3
    fi

    if ! test_result_valid_name "$TEST_RESULT_NAME"; then
        log_error "test_result_init rejected the testcase name: $TEST_RESULT_NAME"
        return 3
    fi

    if [ "${TEST_RESULT_FILE_PREPARED:-0}" -eq 1 ] &&
       [ -f "$TEST_RESULT_FILE" ] &&
       [ ! -L "$TEST_RESULT_FILE" ]; then
        if ! : >"$TEST_RESULT_FILE"; then
            return 1
        fi
    else
        if ! rm -f "$TEST_RESULT_FILE"; then
            return 1
        fi
    fi
    TEST_RESULT_INITIALIZED=1
}

# test_result_record <PASS|FAIL|SKIP> <message>
# Logs one subcheck and updates the shared result counters. The first FAIL and
# the first SKIP message are kept, so the final verdict line can repeat why the
# test failed or skipped.
test_result_record() {
    test_result_status="$1"
    test_result_message="$2"

    case "$test_result_status" in
        PASS)
            log_pass "$test_result_message"
            TEST_RESULT_PASS_COUNT=$((TEST_RESULT_PASS_COUNT + 1))
            ;;
        FAIL)
            log_fail "$test_result_message"
            TEST_RESULT_FAIL_COUNT=$((TEST_RESULT_FAIL_COUNT + 1))
            if [ -z "${TEST_RESULT_FIRST_FAIL:-}" ]; then
                TEST_RESULT_FIRST_FAIL="$test_result_message"
            fi
            ;;
        SKIP)
            log_skip "$test_result_message"
            TEST_RESULT_SKIP_COUNT=$((TEST_RESULT_SKIP_COUNT + 1))
            if [ -z "${TEST_RESULT_FIRST_SKIP:-}" ]; then
                TEST_RESULT_FIRST_SKIP="$test_result_message"
            fi
            ;;
        *)
            log_error "Unsupported testcase result status: $test_result_status"
            return 3
            ;;
    esac
}

# test_result_default_message <PASS|FAIL|SKIP>
# Print the default final verdict line: the counters and, for FAIL and SKIP,
# the first recorded FAIL or SKIP reason with the number of further ones, so
# the console shows why the test did not pass next to its result. A FAIL or
# SKIP without any recorded reason says so instead of printing only counters.
# Inputs: the final status. Output: one line on stdout. Returns: 0.
# Side effects: none.
test_result_default_message() {
    trdm_counts="passed=${TEST_RESULT_PASS_COUNT:-0} failed=${TEST_RESULT_FAIL_COUNT:-0} skipped=${TEST_RESULT_SKIP_COUNT:-0}"
    trdm_reason=""
    trdm_count=0
    case "$1" in
        FAIL)
            trdm_reason="${TEST_RESULT_FIRST_FAIL:-}"
            trdm_count="${TEST_RESULT_FAIL_COUNT:-0}"
            ;;
        SKIP)
            trdm_reason="${TEST_RESULT_FIRST_SKIP:-}"
            trdm_count="${TEST_RESULT_SKIP_COUNT:-0}"
            ;;
    esac

    if [ -z "$trdm_reason" ] && { [ "$1" = FAIL ] || [ "$1" = SKIP ]; }; then
        printf '%s %s: no %s reason recorded (%s)\n' "${TEST_RESULT_NAME:-test}" \
            "$1" "$1" "$trdm_counts"
    elif [ -z "$trdm_reason" ]; then
        printf '%s %s: %s\n' "${TEST_RESULT_NAME:-test}" "$1" "$trdm_counts"
    elif [ "$trdm_count" -gt 1 ]; then
        printf '%s %s: %s (and %s more; %s)\n' "${TEST_RESULT_NAME:-test}" "$1" \
            "$trdm_reason" "$((trdm_count - 1))" "$trdm_counts"
    else
        printf '%s %s: %s (%s)\n' "${TEST_RESULT_NAME:-test}" "$1" \
            "$trdm_reason" "$trdm_counts"
    fi
    return 0
}

# test_result_finalize [PASS|FAIL|SKIP] [message]
# Write the final result without exiting, for signal and cleanup handlers.
# Runs TEST_RESULT_CLEANUP once first; when it fails the result is FAIL, with
# the caller's FAIL message or else the first recorded FAIL reason.
test_result_finalize() {
    if [ -n "${TEST_RESULT_CLEANUP:-}" ] &&
       [ "${TEST_RESULT_CLEANUP_DONE:-0}" -ne 1 ]; then
        TEST_RESULT_CLEANUP_DONE=1
        if ! "$TEST_RESULT_CLEANUP"; then
            test_result_record FAIL "Test-owned state restoration failed"
            # A requested PASS/SKIP must not replace cleanup failure. Keep a
            # caller's FAIL reason. Otherwise the default line repeats the
            # first recorded FAIL, so a test FAIL found before cleanup stays
            # the reason and the restoration failure, logged just above,
            # counts among the "more"; alone, it becomes the reason.
            if [ "${1:-}" = FAIL ] && [ -n "${2:-}" ]; then
                set -- FAIL "$2"
            else
                set -- FAIL ""
            fi
        fi
    fi
    test_result_status="${1:-}"
    test_result_message="${2:-}"

    if [ -z "$test_result_status" ]; then
        if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
            test_result_status="FAIL"
        elif [ "$TEST_RESULT_PASS_COUNT" -gt 0 ]; then
            test_result_status="PASS"
        else
            test_result_status="SKIP"
        fi
    fi

    case "$test_result_status" in
        PASS|FAIL|SKIP)
            ;;
        *)
            log_error "Unsupported final testcase result status: $test_result_status"
            test_result_status="FAIL"
            ;;
    esac

    if [ -z "$test_result_message" ]; then
        test_result_message="$(test_result_default_message "$test_result_status")"
    fi

    case "$test_result_status" in
        PASS)
            log_pass "$test_result_message"
            ;;
        FAIL)
            log_fail "$test_result_message"
            ;;
        SKIP)
            log_skip "$test_result_message"
            ;;
    esac

    if ! printf '%s %s\n' "$TEST_RESULT_NAME" "$test_result_status" >"$TEST_RESULT_FILE"; then
        log_error "Could not write testcase result file: $TEST_RESULT_FILE"
        TEST_RESULT_FINALIZED=0
        return 1
    fi
    TEST_RESULT_FINALIZED=1
    TEST_RESULT_FINAL_STATUS="$test_result_status"
    return 0
}

# test_result_finish [PASS|FAIL|SKIP] [message]
# Writes the final result and exits successfully for LAVA result processing.
# Without an explicit status, failures take precedence, then passes, then skip.
test_result_finish() {
    test_result_finalize "$@" || exit 1
    exit 0
}

# test_result_finish_unavailable <required 0|1> <reason>
# Finish with SKIP for an absent optional capability, or with FAIL when the
# caller's --required 1 policy makes that capability mandatory.
test_result_finish_unavailable() {
    if [ "$1" = 1 ]; then
        test_result_finish FAIL "$2"
    fi
    test_result_finish SKIP "$2"
}

# test_result_finish_skip_unless_failed <reason>
# Finish a test whose central check did not run. Inventory PASS records made
# before it must not turn the result into PASS, so finish with SKIP and
# <reason>, or with FAIL when a FAIL was recorded.
test_result_finish_skip_unless_failed() {
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
        test_result_finish FAIL
    fi
    test_result_finish SKIP "$1"
}

# --- Kernel Log Collection ---
get_kernel_log() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b
    elif command -v dmesg >/dev/null 2>&1; then
        dmesg
    elif [ -f /var/log/kern.log ]; then
        cat /var/log/kern.log
    else
        log_warn "No kernel log source found"
        return 1
    fi
}

# Locate a kernel module file by name.
# Supports uncompressed and commonly compressed module formats.
# Optional second argument running forbids fallback to another kernel tree.
find_kernel_module() {
    module_name="$1"
    kver=$(uname -r)

    module_path=""

    if [ -d "/lib/modules/$kver" ]; then
        module_path=$(
            find "/lib/modules/$kver" -type f \
                \( -name "${module_name}.ko" \
                -o -name "${module_name}.ko.xz" \
                -o -name "${module_name}.ko.gz" \
                -o -name "${module_name}.ko.zst" \) \
                2>/dev/null |
            head -n 1
        )
    fi

    if [ "${2:-all}" != running ] && [ -z "$module_path" ] && [ -d /lib/modules ]; then
        log_warn "Module $module_name not found under /lib/modules/$kver, searching all module trees" >&2
        module_path=$(
            find /lib/modules -type f \
                \( -name "${module_name}.ko" \
                -o -name "${module_name}.ko.xz" \
                -o -name "${module_name}.ko.gz" \
                -o -name "${module_name}.ko.zst" \) \
                2>/dev/null |
            head -n 1
        )

        if [ -n "$module_path" ]; then
            found_version=${module_path#/lib/modules/}
            found_version=${found_version%%/*}
            if [ "$found_version" != "$kver" ]; then
                log_warn "Found $module_name under kernel $found_version, running kernel is $kver" >&2
            fi
        fi
    fi

    printf '%s\n' "$module_path"
}

# Check if a kernel module is currently loaded
is_module_loaded() {
    module_name="$1"

    if [ -r /proc/modules ]; then
        awk -v target="$module_name" '
            $1 == target {
                found = 1
                exit
            }
            END {
                exit !found
            }
        ' /proc/modules
        return $?
    fi

    if command -v lsmod >/dev/null 2>&1; then
        lsmod 2>/dev/null |
        awk -v target="$module_name" '
            $1 == target {
                found = 1
                exit
            }
            END {
                exit !found
            }
        '
        return $?
    fi

    return 1
}

# load_kernel_module <path-to-ko> [params...]
# 1) If already loaded, no-op
# 2) Try insmod <ko> [params]
# 3) If that fails, try modprobe <modname> [params]
load_kernel_module() {
    module_path="$1"
    shift
    params="$*"
    module_file=$(basename "$module_path")
    module_name=${module_file%%.ko*}
    insmod_bin=$(command -v insmod 2>/dev/null || true)
    modprobe_bin=$(command -v modprobe 2>/dev/null || true)

    if is_module_loaded "$module_name"; then
        log_info "Module $module_name is already loaded"
        return 0
    fi

    if [ -z "$module_path" ] || [ ! -f "$module_path" ]; then
        log_error "Module file not found: $module_path"
    elif [ -n "$insmod_bin" ]; then
        log_info "Loading module via insmod: $module_path${params:+ $params}"
        if "$insmod_bin" "$module_path" "$@" 2>insmod_err.log; then
            log_info "Module $module_name loaded successfully via insmod"
            return 0
        fi
        log_warn "insmod failed: $(cat insmod_err.log)"
    else
        log_warn "insmod is not available, trying modprobe"
    fi

    if [ -z "$modprobe_bin" ]; then
        log_error "modprobe is not available for module $module_name"
        return 1
    fi

    log_info "Loading module via modprobe: $module_name${params:+ $params}"
    if "$modprobe_bin" "$module_name" "$@" 2>modprobe_err.log; then
        log_info "Module $module_name loaded successfully via modprobe"
        return 0
    fi

    log_error "modprobe failed: $(cat modprobe_err.log)"
    return 1
}

# kernel_module_builtin <module>
# Return 0 when modules.builtin of the running kernel lists <module>,
# treating - and _ in the name as equivalent.
kernel_module_builtin() {
    kmb_list="/lib/modules/$(uname -r)/modules.builtin"
    [ -r "$kmb_list" ] || return 1
    kmb_pat=$(printf '%s\n' "$1" | sed 's/[-_]/[-_]/g')
    grep -Eq "/${kmb_pat}\.ko(\.[^./]+)?$" "$kmb_list"
}

# kernel_module_ensure_loaded <module> <config-state> <log-file>
# Make a driver module available before checking a device binding.
# <config-state> is the kernel_config_state value (y, m, n or unknown).
# Returns 0 when the driver is built in, already loaded or loaded now, 2 when
# it is disabled or the running kernel has no module file, and 1 when
# modprobe is unavailable or fails, with its output in <log-file>. Sets
# KERNEL_MODULE_LOADED=1 only when this call loaded the module, so the caller
# can unload it again, and KERNEL_MODULE_REASON when it returns 1 or 2.
# shellcheck disable=SC2034 # Results are read by the caller.
kernel_module_ensure_loaded() {
    KERNEL_MODULE_LOADED=0
    KERNEL_MODULE_REASON=""
    case "$2" in
        y) return 0 ;;
        n)
            KERNEL_MODULE_REASON="the kernel configuration disables $1"
            return 2
            ;;
    esac
    kernel_module_builtin "$1" && return 0
    is_module_loaded "$1" && return 0
    if [ -z "$(find_kernel_module "$1" running 2>/dev/null)" ]; then
        KERNEL_MODULE_REASON="the image has no $1 module for kernel $(uname -r)"
        return 2
    fi
    if ! command -v modprobe >/dev/null 2>&1; then
        KERNEL_MODULE_REASON="modprobe is unavailable to load $1"
        return 1
    fi
    if modprobe "$1" >"$3" 2>&1; then
        KERNEL_MODULE_LOADED=1
        return 0
    fi
    KERNEL_MODULE_REASON="modprobe $1 failed: $(head -n 1 "$3" 2>/dev/null)"
    return 1
}

# Remove a kernel module by name with optional forced removal
unload_kernel_module() {
    module_name="$1"
    force="$2"
    rmmod_bin=$(command -v rmmod 2>/dev/null || true)
    modprobe_bin=$(command -v modprobe 2>/dev/null || true)

    if ! is_module_loaded "$module_name"; then
        log_info "Module $module_name is not loaded, skipping unload"
        return 0
    fi

    log_info "Attempting to remove module: $module_name"
    if [ -n "$rmmod_bin" ]; then
        if "$rmmod_bin" "$module_name" 2>rmmod_err.log; then
            log_info "Module $module_name removed via rmmod"
            return 0
        fi
        log_warn "rmmod failed: $(cat rmmod_err.log)"
    else
        log_warn "rmmod is not available, trying modprobe -r"
    fi

    if [ -n "$modprobe_bin" ]; then
        log_info "Trying modprobe -r for module $module_name"
        if "$modprobe_bin" -r "$module_name" 2>modprobe_err.log; then
            log_info "Module $module_name removed via modprobe"
            return 0
        fi
        log_warn "modprobe -r failed: $(cat modprobe_err.log)"
    else
        log_warn "modprobe is not available for module removal"
    fi

    if [ "$force" = "true" ] && [ -n "$rmmod_bin" ]; then
        log_warn "Trying forced rmmod: $module_name"
        if "$rmmod_bin" -f "$module_name" 2>>rmmod_err.log; then
            log_info "Module $module_name force removed"
            return 0
        fi
        log_error "Forced rmmod failed: $(cat rmmod_err.log)"
        return 1
    fi

    log_error "Unable to unload module: $module_name"
    return 1
}

# --- Dependency check ---
check_dependencies() {
    if [ "${TESTKIT_IMAGE_ONLY:-0}" = 1 ]; then
        CHECK_DEPS_RECOVER=0
    fi
    # Support both:
    # check_dependencies date awk sed
    # check_dependencies "$deps" where deps="date awk sed"
    # Set CHECK_DEPS_RECOVER=0 for image-validation suites that must never
    # install packages while running on the target.
    if [ "$#" -eq 1 ]; then
        # Split the single string into args
        # shellcheck disable=SC2086
        set -- $1
    fi
 
    missing=0
    missing_cmds=""
 
    if [ -n "${TOOLS:-}" ] && [ -f "$TOOLS/lib_pkg_provider.sh" ]; then
        # shellcheck disable=SC1091
        . "$TOOLS/lib_pkg_provider.sh"
    fi
 
    for cmd in "$@"; do
        [ -n "$cmd" ] || continue
 
        if command -v "$cmd" >/dev/null 2>&1; then
            continue
        fi
 
        if [ "${CHECK_DEPS_RECOVER:-1}" = "1" ] &&
           command -v pkg_check_dependencies_recover_enabled >/dev/null 2>&1; then
            if pkg_check_dependencies_recover_enabled; then
                if pkg_ensure_command "$cmd"; then
                    if command -v "$cmd" >/dev/null 2>&1; then
                        continue
                    fi
                fi
            fi
        fi
 
        log_warn "Required command '$cmd' not found in PATH."
        missing=1
        missing_cmds="$missing_cmds $cmd"
    done
 
    if [ "$missing" -ne 0 ]; then
        testname="${TESTNAME:-UnknownTest}"
        log_skip "$testname SKIP missing dependencies$missing_cmds"
        if [ -n "${TESTNAME:-}" ]; then
            echo "$TESTNAME SKIP" > "./$TESTNAME.res" 2>/dev/null || true
        fi
 
        # Preserve existing escape hatch for callers that expect return code.
        if [ "${CHECK_DEPS_NO_EXIT:-0}" = "1" ]; then
            return 1
        fi
 
        exit 0
    fi
 
    return 0
}



# Return the first matching interrupt line with usable fields.
get_first_interrupt_line_by_name() {
    irq_name="$1"

    get_interrupt_line_by_name "$irq_name" | awk 'NF > 2 { print; exit }'
}

# Return the /proc/interrupts field number for a CPU counter.
#
# Header fields:
# CPU0 CPU1 CPU2 ...
#
# Interrupt line fields:
# IRQ: count0 count1 count2 ...
#
# Therefore the data field is header field + 1.
get_interrupt_cpu_field() {
    cpu_index="$1"

    awk -v target="CPU${cpu_index}" '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i == target) {
                    print i + 1
                    exit
                }
            }
        }
    ' /proc/interrupts 2>/dev/null
}

# Extract only CPU counter fields from an interrupt line.
#
# Keep this helper name because existing irq-style tests already call it.
# This is a library API and may be called only from external run.sh files.
# shellcheck disable=SC2317
extract_interrupt_cpu_counts() {
    interrupt_line="$1"

    awk -v input_line="$interrupt_line" '
        BEGIN {
            gsub(/^[[:space:]]+/, "", input_line)
            split(input_line, vals, /[[:space:]]+/)
        }
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^CPU[0-9]+$/) {
                    field = i + 1
                    if (vals[field] ~ /^[0-9]+$/) {
                        print vals[field]
                    }
                }
            }
            exit
        }
    ' /proc/interrupts 2>/dev/null
}

# Count extracted interrupt CPU counters.
#
# Keep this helper name because existing irq-style tests already call it.
# This is a library API and may be called only from external run.sh files.
# shellcheck disable=SC2317
count_interrupt_cpu_counts() {
    interrupt_values="$1"

    printf '%s\n' "$interrupt_values" |
    awk 'NF { count++ } END { print count + 0 }'
}

# Return one interrupt count for one CPU.
get_interrupt_cpu_count() {
    irq_name="$1"
    cpu_index="$2"

    irq_field="$(get_interrupt_cpu_field "$cpu_index")"
    irq_line="$(get_first_interrupt_line_by_name "$irq_name")"

    if [ -z "$irq_field" ] || [ -z "$irq_line" ]; then
        return 1
    fi

    printf '%s\n' "$irq_line" | awk -v field="$irq_field" '{ print $field }'
}

# Compute interrupt counter delta.
#
# Prints:
# final - initial
# -1 if final < initial, usually indicating hotplug/reset/race
interrupt_counter_delta() {
    initial_count="$1"
    final_count="$2"

    awk -v initial="$initial_count" -v final="$final_count" '
        BEGIN {
            if (final >= initial) {
                print final - initial
            } else {
                print -1
            }
        }
    '
}

# interrupt_action_total <action-name> [chip]
# Print the sum of every per-CPU count in /proc/interrupts over all lines whose
# action list names <action-name> exactly. Action names can contain spaces,
# such as "q6v5 ready", and one line can list several actions separated by
# commas. With [chip], only lines whose chip column equals it are counted;
# SMP2P prints the name of its own device there, such as smp2p-adsp, which
# tells the interrupts of different remote processors apart. Returns 1 when
# /proc/interrupts is unreadable, 2 when no line names the action and 3 for
# an empty name. PROC_INTERRUPTS_FILE replaces /proc/interrupts when set, for
# a test fixture.
interrupt_action_total() {
    [ -n "$1" ] || return 3
    iat_file=${PROC_INTERRUPTS_FILE:-/proc/interrupts}
    [ -r "$iat_file" ] || return 1
    awk -v want="$1" -v chip="${2:-}" '
        NR == 1 { ncpu = NF; next }
        {
            if (chip != "") {
                onchip = 0
                for (i = ncpu + 2; i <= NF; i++) if ($i == chip) { onchip = 1; break }
                if (!onchip) next
            }
            line = $0
            rest = line
            hit = 0
            while ((pos = index(rest, want)) > 0) {
                before = pos > 1 ? substr(rest, pos - 1, 1) : ""
                after = substr(rest, pos + length(want), 1)
                if ((before == " " || before == "," || before == "\t") &&
                    (after == "" || after == ",")) {
                    hit = 1
                    break
                }
                rest = substr(rest, pos + length(want))
            }
            if (!hit) next
            lines++
            for (i = 2; i <= ncpu + 1 && i <= NF; i++) {
                if ($i !~ /^[0-9]+$/) break
                total += $i
            }
        }
        END {
            if (!lines) exit 2
            print total + 0
        }
    ' "$iat_file"
}

# Compare per-CPU interrupt counters from two /proc/interrupts lines.
#
# Arguments:
# $1 - initial interrupt line
# $2 - final interrupt line
#
# Return:
# 0 - all parsed per-CPU counters incremented
# 1 - fatal parse/count mismatch
# 2 - counters parsed, but one or more CPUs did not increment yet
#
# Sets globals for callers:
# INTERRUPT_COMPARE_CPU_COUNT
# INTERRUPT_COMPARE_INITIAL_VALUES
# INTERRUPT_COMPARE_FINAL_VALUES
# shellcheck disable=SC2317
interrupt_cpu_counts_incremented() {
    initial_line="$1"
    final_line="$2"

    INTERRUPT_COMPARE_INITIAL_VALUES="$(extract_interrupt_cpu_counts "$initial_line")"
    INTERRUPT_COMPARE_FINAL_VALUES="$(extract_interrupt_cpu_counts "$final_line")"

    initial_cpu_count="$(count_interrupt_cpu_counts "$INTERRUPT_COMPARE_INITIAL_VALUES")"
    final_cpu_count="$(count_interrupt_cpu_counts "$INTERRUPT_COMPARE_FINAL_VALUES")"

    # Export result to caller, used by Interrupts/run.sh after this helper returns.
    # shellcheck disable=SC2034
    INTERRUPT_COMPARE_CPU_COUNT="$initial_cpu_count"

    if [ "$initial_cpu_count" -eq 0 ] || [ "$final_cpu_count" -eq 0 ]; then
        log_fail "No per-CPU interrupt counters could be parsed from /proc/interrupts"
        return 1
    fi

    if [ "$initial_cpu_count" -ne "$final_cpu_count" ]; then
        log_fail "Mismatch in parsed CPU interrupt counters: initial=${initial_cpu_count} final=${final_cpu_count}"
        return 1
    fi

    cpu_index=0
    while [ "$cpu_index" -lt "$initial_cpu_count" ]; do
        initial_value="$(printf '%s\n' "$INTERRUPT_COMPARE_INITIAL_VALUES" | sed -n "$((cpu_index + 1))p")"
        final_value="$(printf '%s\n' "$INTERRUPT_COMPARE_FINAL_VALUES" | sed -n "$((cpu_index + 1))p")"

        if [ "$initial_value" -ge "$final_value" ]; then
            return 2
        fi

        cpu_index=$((cpu_index + 1))
    done

    return 0
}

# Poll a named interrupt until all per-CPU counters increment.
#
# Arguments:
# $1 - interrupt name/pattern, for example arch_timer
# $2 - timeout seconds
# $3 - poll interval seconds
#
# Return:
# 0 - interrupt counters incremented on all CPUs
# 1 - fatal error / timeout
#
# Sets globals for callers:
# INTERRUPT_WAIT_INITIAL_LINE
# INTERRUPT_WAIT_FINAL_LINE
# INTERRUPT_WAIT_IRQ_ID
# INTERRUPT_WAIT_ELAPSED_S
# INTERRUPT_COMPARE_CPU_COUNT
# INTERRUPT_COMPARE_INITIAL_VALUES
# INTERRUPT_COMPARE_FINAL_VALUES
# shellcheck disable=SC2317
wait_for_interrupt_cpu_count_increment() {
    irq_name="$1"
    timeout_s="$2"
    poll_interval_s="$3"

    if ! is_unsigned_number "$timeout_s"; then
        log_warn "Invalid interrupt wait timeout '${timeout_s}', using 30"
        timeout_s=30
    fi

    if ! is_unsigned_number "$poll_interval_s"; then
        log_warn "Invalid interrupt poll interval '${poll_interval_s}', using 2"
        poll_interval_s=2
    fi

    if [ "$poll_interval_s" -eq 0 ]; then
        log_warn "Interrupt poll interval cannot be 0, using 1"
        poll_interval_s=1
    fi

    INTERRUPT_WAIT_INITIAL_LINE="$(get_first_interrupt_line_by_name "$irq_name")"
    INTERRUPT_WAIT_FINAL_LINE=""
    INTERRUPT_WAIT_IRQ_ID=""
    INTERRUPT_WAIT_ELAPSED_S=0

    if [ -z "$INTERRUPT_WAIT_INITIAL_LINE" ]; then
        log_fail "Could not find interrupt line matching '${irq_name}' in /proc/interrupts"
        return 1
    fi

    INTERRUPT_WAIT_IRQ_ID="$(printf '%s\n' "$INTERRUPT_WAIT_INITIAL_LINE" | awk '{ print $1 }')"

    log_info "Initial interrupt line for '${irq_name}':"
    log_info "$INTERRUPT_WAIT_INITIAL_LINE"
    log_info "Polling '${irq_name}' interrupt counters, timeout=${timeout_s}s interval=${poll_interval_s}s"

    waited=0

    while [ "$waited" -le "$timeout_s" ]; do
        current_line="$(get_interrupt_line_by_name "$irq_name" | awk -v irq="$INTERRUPT_WAIT_IRQ_ID" '$1 == irq { print; exit }')"

        if [ -n "$current_line" ]; then
            INTERRUPT_WAIT_FINAL_LINE="$current_line"

            interrupt_cpu_counts_incremented "$INTERRUPT_WAIT_INITIAL_LINE" "$INTERRUPT_WAIT_FINAL_LINE"
            compare_rc=$?

            case "$compare_rc" in
                0)
                    INTERRUPT_WAIT_ELAPSED_S="$waited"
                    log_info "Final interrupt line for '${irq_name}' after ${waited}s:"
                    log_info "$INTERRUPT_WAIT_FINAL_LINE"
                    return 0
                    ;;
                1)
                    INTERRUPT_WAIT_ELAPSED_S="$waited"
                    return 1
                    ;;
                2)
                    :
                    ;;
            esac
        else
            log_warn "Interrupt line '${irq_name}' with IRQ ${INTERRUPT_WAIT_IRQ_ID} not found while polling"
        fi

        if [ "$waited" -ge "$timeout_s" ]; then
            break
        fi

        sleep "$poll_interval_s"
        waited=$((waited + poll_interval_s))
    done

    # Export result to caller, used by Interrupts/run.sh after this helper returns.
    # shellcheck disable=SC2034
    INTERRUPT_WAIT_ELAPSED_S="$waited"

    if [ -n "$INTERRUPT_WAIT_FINAL_LINE" ]; then
        log_info "Last interrupt line for '${irq_name}' after timeout:"
        log_info "$INTERRUPT_WAIT_FINAL_LINE"
    fi

    log_fail "Interrupt counters for '${irq_name}' did not increment on all CPUs within ${timeout_s}s"
    return 1
}

# Run bounded workload pinned to one CPU.
#
# This intentionally starts:
# 1. a busy loop
# 2. a sleep/wakeup loop
#
# Return:
# 0 - workload was launched and stopped
# 1 - invalid input or workload could not be launched
# 2 - taskset is missing
run_pinned_cpu_workload() (
    rpcw_cpu="$1"
    rpcw_seconds="$2"
    command -v taskset >/dev/null 2>&1 || exit 2
    is_unsigned_number "$rpcw_cpu" || exit 1
    is_unsigned_number "$rpcw_seconds" || exit 1
    [ "$rpcw_seconds" -gt 0 ] || exit 1
    taskset -c "$rpcw_cpu" sh -c 'true' >/dev/null 2>&1 || exit 1
    rpcw_busy=""
    rpcw_timer=""
    rpcw_pid=""
    rpcw_status=0
    trap 'rpcw_status=$?
        trap - 0
        for rpcw_pid in "$rpcw_busy" "$rpcw_timer"; do
            [ -n "$rpcw_pid" ] || continue
            kill "$rpcw_pid" 2>/dev/null || true
            wait "$rpcw_pid" 2>/dev/null || true
        done
        exit "$rpcw_status"' 0
    trap 'exit 1' HUP INT TERM
    # The loop ends by itself shortly after the timer, even if this shell is
    # killed before its trap can stop it.
    pinned_busy_loop_start "$rpcw_cpu" "$((rpcw_seconds + 5))" || exit 1
    rpcw_busy=$PINNED_BUSY_LOOP_PID
    # A pinned timer wakeup exercises tickless CPUs too, without relying on idle ticks.
    taskset -c "$rpcw_cpu" sleep "$rpcw_seconds" >/dev/null 2>&1 &
    rpcw_timer=$!
    wait "$rpcw_timer" || exit 1
    rpcw_timer=""
    kill -0 "$rpcw_busy" 2>/dev/null || exit 1
)

# pinned_busy_loop_start <cpu> <seconds>
# Start a background shell loop pinned to <cpu> that keeps it busy for at most
# <seconds> of /proc/uptime time and set PINNED_BUSY_LOOP_PID to its pid, for
# the caller to kill and wait for. The loop checks its own deadline with the
# read builtin, so it ends even when the caller is killed before its cleanup
# can stop it. Returns 2 when taskset is missing, 1 for bad arguments.
# shellcheck disable=SC2317
pinned_busy_loop_start() {
    PINNED_BUSY_LOOP_PID=""
    command -v taskset >/dev/null 2>&1 || return 2
    is_unsigned_number "$1" && is_unsigned_number "$2" || return 1
    read -r pbls_up _ </proc/uptime || return 1
    # shellcheck disable=SC2016 # The loop variables belong to the child shell.
    taskset -c "$1" sh -c '
        while read -r up _ </proc/uptime && [ "${up%.*}" -lt "$1" ]; do
            i=0
            while [ "$i" -lt 2000 ]; do i=$((i + 1)); done
        done' sh "$((${pbls_up%.*} + $2))" >/dev/null 2>&1 &
    PINNED_BUSY_LOOP_PID=$!
}

# interrupt_cpu_count_advance <irq-name> <cpu> <baseline> <timeout-seconds>
# Wait until the <irq-name> count of <cpu> in /proc/interrupts is above
# <baseline>, running 100 ms sleeps pinned to <cpu> so that its local timer
# has to fire, at most <timeout-seconds> of monotonic time. Prints the last
# count read (empty when the CPU has no column). Returns 0 once the count
# advanced, 1 when it did not, 2 when taskset is missing.
# shellcheck disable=SC2317
interrupt_cpu_count_advance() {
    command -v taskset >/dev/null 2>&1 || return 2
    icca_end=$(($(get_monotonic_seconds) + $4))
    icca_now=""
    while :; do
        icca_now=$(get_interrupt_cpu_count "$1" "$2" 2>/dev/null || true)
        if is_unsigned_number "$icca_now" && is_unsigned_number "$3" && [ "$icca_now" -gt "$3" ]; then
            printf '%s\n' "$icca_now"
            return 0
        fi
        [ "$(get_monotonic_seconds)" -lt "$icca_end" ] || break
        taskset -c "$2" sleep 0.1 >/dev/null 2>&1 || sleep 1
    done
    printf '%s\n' "$icca_now"
    return 1
}

# Log CPU topology and timer/tick diagnostics.
#
# Diagnostic only. Never fail based on nohz_full/isolated here.
log_cpu_irq_diagnostics() {
    irq_name="$1"

    cpu_online_raw="$(read_first_line /sys/devices/system/cpu/online)"
    cpu_possible_raw="$(read_first_line /sys/devices/system/cpu/possible)"
    cpu_isolated_raw="$(read_first_line /sys/devices/system/cpu/isolated)"
    cpu_nohz_raw="$(read_first_line /sys/devices/system/cpu/nohz_full)"

    log_info "CPU online list: ${cpu_online_raw:-<unavailable>}"
    log_info "CPU possible list: ${cpu_possible_raw:-<unavailable>}"
    log_info "CPU isolated list: ${cpu_isolated_raw:-<none>}"
    log_info "CPU nohz_full list: ${cpu_nohz_raw:-<none>}"

    if [ -r /proc/self/status ]; then
        cpu_affinity="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status | head -n 1)"
        log_info "Current process Cpus_allowed_list: ${cpu_affinity:-<unavailable>}"
    fi

    log_info "Detected interrupt lines matching '${irq_name}':"
    get_interrupt_line_by_name "$irq_name" |
    while IFS= read -r irq_line || [ -n "$irq_line" ]; do
        [ -n "$irq_line" ] || continue
        log_info "$irq_line"
    done
}

# Actively validate that a named per-CPU interrupt increments while each
# online/schedulable CPU is executing pinned workload.
#
# Arguments:
# $1 - interrupt name/pattern, for example arch_timer
# $2 - workload seconds
# $3 - retries
# $4 - skip isolated CPUs: 1=yes, 0=no
#
# Sets summary globals:
# IRQ_ACTIVE_TESTED
# IRQ_ACTIVE_PASSED
# IRQ_ACTIVE_FAILED
# IRQ_ACTIVE_SKIPPED
# IRQ_ACTIVE_SKIP_REASON
#
# Return:
# 0 - all tested CPUs passed
# 1 - interrupt missing, malformed evidence, exhausted budget, or a tested CPU failed
# 2 - unsupported environment, taskset missing or no eligible CPUs
# Optional fifth argument bounds elapsed workload time, auto scales with CPU count.
# Zero preserves legacy callers without a total budget.
validate_per_cpu_interrupt_active() {
    irq_name="$1"
    workload_seconds="$2"
    retries="$3"
    skip_isolated="$4"
    irq_budget="${5:-0}"
    [ "$irq_budget" = auto ] || is_unsigned_number "$irq_budget" || return 1
    irq_started=$(get_monotonic_seconds) || return 1

    IRQ_ACTIVE_TESTED=0
    IRQ_ACTIVE_PASSED=0
    IRQ_ACTIVE_FAILED=0
    IRQ_ACTIVE_SKIPPED=0
    IRQ_ACTIVE_SKIP_REASON=""

    if [ -z "$irq_name" ]; then
        log_fail "Interrupt name is empty"
        return 1
    fi

    if ! is_unsigned_number "$workload_seconds"; then
        workload_seconds=5
    fi

    if ! is_unsigned_number "$retries"; then
        retries=2
    fi

    case "$skip_isolated" in
        0|1)
            ;;
        *)
            skip_isolated=1
            ;;
    esac

    if ! command -v taskset >/dev/null 2>&1; then
        IRQ_ACTIVE_SKIP_REASON="taskset command is not available"
        log_skip "$IRQ_ACTIVE_SKIP_REASON; active per-CPU interrupt validation is unsupported"
        return 2
    fi

    if [ ! -r /proc/interrupts ]; then
        log_fail "/proc/interrupts is not readable"
        return 1
    fi

    log_cpu_irq_diagnostics "$irq_name"

    active_irq_line="$(get_first_interrupt_line_by_name "$irq_name")"
    if [ -z "$active_irq_line" ]; then
        log_fail "$irq_name interrupt line not found in /proc/interrupts"
        return 1
    fi

    online_cpus="$(get_online_cpus)"
    if [ -z "$online_cpus" ]; then
        log_fail "No online CPUs detected"
        return 1
    fi

    if [ "$irq_budget" = auto ]; then
        irq_cpu_count=$(printf '%s\n' "$online_cpus" | awk '{ count += NF } END { print count+0 }')
        irq_budget=$((irq_cpu_count * retries * (workload_seconds + 2) + 10))
    fi
    log_info "Active interrupt workload budget: ${irq_budget}s"
    log_info "Online CPUs selected for active interrupt validation:"
    printf '%s\n' "$online_cpus" |
    while IFS= read -r cpu_index || [ -n "$cpu_index" ]; do
        [ -n "$cpu_index" ] || continue
        log_info "CPU$cpu_index"
    done

    isolated_cpus="$(read_first_line /sys/devices/system/cpu/isolated)"
    nohz_full_cpus="$(read_first_line /sys/devices/system/cpu/nohz_full)"

    for cpu_index in $online_cpus; do
        log_info "Testing CPU$cpu_index '$irq_name' increment under pinned workload"

        if [ "$skip_isolated" -eq 1 ] && cpu_in_list "$cpu_index" "$isolated_cpus"; then
            log_skip "CPU$cpu_index is isolated; skipping active interrupt validation"
            IRQ_ACTIVE_SKIPPED=$((IRQ_ACTIVE_SKIPPED + 1))
            continue
        fi

        if cpu_in_list "$cpu_index" "$nohz_full_cpus"; then
            log_warn "CPU$cpu_index is listed in nohz_full; passive idle-tick assumptions are invalid"
        fi

        irq_field="$(get_interrupt_cpu_field "$cpu_index")"
        if [ -z "$irq_field" ]; then
            log_skip "CPU$cpu_index has no matching /proc/interrupts CPU column; skipping"
            IRQ_ACTIVE_SKIPPED=$((IRQ_ACTIVE_SKIPPED + 1))
            continue
        fi

        cpu_is_schedulable "$cpu_index"
        sched_rc=$?

        if [ "$sched_rc" -eq 2 ]; then
            IRQ_ACTIVE_SKIP_REASON="taskset command is not available"
            log_skip "$IRQ_ACTIVE_SKIP_REASON; active per-CPU interrupt validation is unsupported"
            return 2
        fi

        if [ "$sched_rc" -ne 0 ]; then
            log_skip "CPU$cpu_index is not schedulable with taskset; skipping"
            IRQ_ACTIVE_SKIPPED=$((IRQ_ACTIVE_SKIPPED + 1))
            continue
        fi

        IRQ_ACTIVE_TESTED=$((IRQ_ACTIVE_TESTED + 1))
        attempt=1
        cpu_pass=0

        while [ "$attempt" -le "$retries" ]; do
            if [ "$irq_budget" -gt 0 ]; then
                irq_now=$(get_monotonic_seconds) || return 1
                if [ "$((irq_now - irq_started + workload_seconds))" -gt "$irq_budget" ]; then
                    log_fail "Active interrupt validation exceeded its ${irq_budget}s budget"
                    return 1
                fi
            fi
            initial_count="$(get_interrupt_cpu_count "$irq_name" "$cpu_index")"

            if ! is_unsigned_number "$initial_count"; then
                log_fail "CPU$cpu_index attempt $attempt: could not read numeric initial '$irq_name' count"
                break
            fi

            log_info "CPU$cpu_index attempt $attempt: initial count=$initial_count"

            run_pinned_cpu_workload "$cpu_index" "$workload_seconds"
            workload_rc=$?

            if [ "$workload_rc" -eq 2 ]; then
                IRQ_ACTIVE_SKIP_REASON="taskset command is not available"
                log_skip "$IRQ_ACTIVE_SKIP_REASON; active per-CPU interrupt validation is unsupported"
                return 2
            fi

            if [ "$workload_rc" -ne 0 ]; then
                log_fail "CPU$cpu_index attempt $attempt: failed to run pinned workload"
                break
            fi

            final_count="$(get_interrupt_cpu_count "$irq_name" "$cpu_index")"

            if ! is_unsigned_number "$final_count"; then
                log_fail "CPU$cpu_index attempt $attempt: could not read numeric final '$irq_name' count"
                break
            fi

            irq_delta="$(interrupt_counter_delta "$initial_count" "$final_count")"

            log_info "CPU$cpu_index attempt $attempt: final count=$final_count delta=$irq_delta"

            if awk -v delta="$irq_delta" 'BEGIN { exit !(delta > 0) }'; then
                log_pass "CPU$cpu_index: '$irq_name' incremented under pinned workload"
                cpu_pass=1
                break
            fi

            if [ "$irq_delta" = "-1" ]; then
                log_warn "CPU$cpu_index: '$irq_name' count decreased, possible CPU hotplug/reset during test"
            else
                log_warn "CPU$cpu_index: '$irq_name' did not increment on attempt $attempt"
            fi

            attempt=$((attempt + 1))

            if [ "$attempt" -le "$retries" ]; then
                sleep 1
            fi
        done

        if [ "$cpu_pass" -eq 1 ]; then
            IRQ_ACTIVE_PASSED=$((IRQ_ACTIVE_PASSED + 1))
        else
            log_fail "CPU$cpu_index: '$irq_name' did not increment after $retries attempt(s)"
            IRQ_ACTIVE_FAILED=$((IRQ_ACTIVE_FAILED + 1))
        fi
    done

    log_info "IRQ_ACTIVE_SUMMARY: tested=$IRQ_ACTIVE_TESTED passed=$IRQ_ACTIVE_PASSED failed=$IRQ_ACTIVE_FAILED skipped=$IRQ_ACTIVE_SKIPPED"

    if [ "$IRQ_ACTIVE_TESTED" -eq 0 ]; then
        IRQ_ACTIVE_SKIP_REASON="No online CPUs were eligible for active validation"
        log_skip "$IRQ_ACTIVE_SKIP_REASON"
        return 2
    fi

    if [ "$IRQ_ACTIVE_FAILED" -eq 0 ]; then
        return 0
    fi

    return 1
}

# --- Test case directory lookup ---
# A name can also be a path relative to the suites directory, for example
# Multimedia/GSTreamer/AI_ML, which selects exactly that suite.
find_test_case_by_name() {
    test_name=$1
    base_dir="${__RUNNER_SUITES_DIR:-$ROOT_DIR/suites}"
    case "$test_name" in
        */../*|../*|*/..|..)
            # Never leave the suites directory.
            echo ""
            return 0
            ;;
        */*)
            test_name=${test_name#./}
            testpath="$base_dir/${test_name#Runner/suites/}"
            [ -d "$testpath" ] || testpath=""
            echo "$testpath"
            return 0
            ;;
    esac
    # Only search under the SUITES directory! A category directory can share a
    # suite's name (AI_ML and Multimedia/GSTreamer/AI_ML), so the first match
    # that holds a run.sh wins, else the first match as before.
    testpath=$(find "$base_dir" -type d -iname "$test_name" 2>/dev/null | {
        first_dir=""
        while IFS= read -r found_dir; do
            [ -n "$first_dir" ] || first_dir="$found_dir"
            if [ -f "$found_dir/run.sh" ]; then
                printf '%s\n' "$found_dir"
                exit 0
            fi
        done
        printf '%s\n' "$first_dir"
    })
    echo "$testpath"
}

find_test_case_bin_by_name() {
    test_name=$1
    base_dir="${__RUNNER_UTILS_BIN_DIR:-$ROOT_DIR/common}"
    find "$base_dir" -type f -iname "$test_name" -print -quit 2>/dev/null
}

find_test_case_script_by_name() {
    test_name=$1
    base_dir="${__RUNNER_UTILS_BIN_DIR:-$ROOT_DIR/common}"
    find "$base_dir" -type d -iname "$test_name" -print -quit 2>/dev/null
}

# Check each given kernel config in /proc/config.gz.
# Supported inputs:
# CONFIG_FOO
# passes when CONFIG_FOO is enabled as y or m
# CONFIG_BAR=y
# CONFIG_BAZ=m
# passes only when the exact expected value matches
# Logs PASS or FAIL for each config and returns 0 on success, 1 on first mismatch.

kernel_config_source() {
    kcs_kver="$(uname -r 2>/dev/null)"

    if [ -r /proc/config.gz ]; then
        kcs_gz_format=""

        if command -v gzip >/dev/null 2>&1; then
            # Canonical integrity check: confirms the archive actually
            # decompresses, not just that the path is readable.
            if gzip -t /proc/config.gz >/dev/null 2>&1; then
                # Integrity alone only proves the archive decompresses;
                # it does not prove the payload is a kernel configuration.
                # Also require at least one recognizable CONFIG_...= or
                # # CONFIG_... is not set record before accepting this
                # source.
                if gzip -dc /proc/config.gz 2>/dev/null |
                    grep -m 1 -qE '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)'; then
                    kcs_gz_format="gz-gzip"
                fi
            fi
        elif command -v zgrep >/dev/null 2>&1; then
            # No gzip binary available to run "gzip -t" with; fall back to a
            # lightweight decompression probe using zgrep itself.
            if zgrep -m 1 -qE '^CONFIG_' /proc/config.gz 2>/dev/null; then
                kcs_gz_format="gz-zgrep"
            fi
        fi

        if [ -n "$kcs_gz_format" ]; then
            printf '%s|%s\n' "/proc/config.gz" "$kcs_gz_format"
            return 0
        fi
    fi

    for kcs_cand in \
        "/boot/config-${kcs_kver}" \
        "/lib/modules/${kcs_kver}/build/.config" \
        "/usr/src/linux-headers-${kcs_kver}/.config"
    do
        if [ -n "$kcs_kver" ] && [ -r "$kcs_cand" ]; then

            if grep -m 1 -qE '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)' "$kcs_cand" 2>/dev/null; then
                printf '%s|%s\n' "$kcs_cand" "plain"
                return 0
            fi
        fi
    done

    return 1
}

check_kernel_config() {
    cfgs=$1
    kver="$(uname -r 2>/dev/null)"

    cfg_info="$(kernel_config_source 2>/dev/null)"
    if [ -z "$cfg_info" ]; then
        log_fail "No readable/usable kernel config source found (checked /proc/config.gz [must pass decompression validation], /boot/config-${kver:-<unknown>}, /lib/modules/${kver:-<unknown>}/build/.config, /usr/src/linux-headers-${kver:-<unknown>}/.config)"
        return 1
    fi

    cfg_source="${cfg_info%%|*}"
    cfg_format="${cfg_info#*|}"

    if command -v detect_platform >/dev/null 2>&1; then
        detect_platform >/dev/null 2>&1 || true
    fi
    cfg_os_family="${PLATFORM_OS_FAMILY:-unknown}"

    if [ -n "${PLATFORM_OS_NAME:-}" ]; then
        log_info "Using kernel config source: $cfg_source (OS: $PLATFORM_OS_NAME, family: $cfg_os_family)"
    else
        log_info "Using kernel config source: $cfg_source (family: $cfg_os_family)"
    fi

    for cfg in $cfgs; do
        [ -n "$cfg" ] || continue

        case "$cfg" in
            *=*)
                pattern="^${cfg}$"
                pass_msg="Kernel config matches expected value, $cfg"
                fail_msg="Kernel config does not match expected value, required $cfg"
                ;;
            *)
                pattern="^${cfg}=(y|m)$"
                pass_msg="Kernel config $cfg is enabled"
                fail_msg="Kernel config $cfg is missing or not enabled"
                ;;
        esac

        cfg_matched=0

        case "$cfg_format" in
            gz-gzip)
                gzip -dc "$cfg_source" 2>/dev/null | grep -qE "$pattern" && cfg_matched=1
                ;;
            gz-zgrep)
                zgrep -qE "$pattern" "$cfg_source" 2>/dev/null && cfg_matched=1
                ;;
            *)
                grep -qE "$pattern" "$cfg_source" 2>/dev/null && cfg_matched=1
                ;;
        esac

        if [ "$cfg_matched" -eq 1 ]; then
            log_pass "$pass_msg"
        else
            log_fail "$fail_msg"
            return 1
        fi
    done

    return 0
}

###############################################################################
# kernel_config_value <CONFIG_NAME>
# Prints CONFIG_NAME=value from the running kernel configuration, including
# CONFIG_NAME=n for an explicitly disabled option. Returns 0 when found, 1
# when unavailable or absent, and 3 when the name is omitted.
#
# Uses kernel_config_source() for source discovery, the same shared helper
# used by check_kernel_config(), so precedence and decompressor handling
# cannot drift between the two.
###############################################################################
kernel_config_value() {
    config_name="$1"
    [ -n "$config_name" ] || return 3

    kcv_info="$(kernel_config_source 2>/dev/null)"
    [ -n "$kcv_info" ] || return 1

    kcv_source="${kcv_info%%|*}"
    kcv_format="${kcv_info#*|}"


    case "$kcv_format" in
        gz-gzip)
            kcv_line=$(gzip -dc "$kcv_source" 2>/dev/null | grep -m 1 -E "^${config_name}=" || true)
            kcv_disabled=$(gzip -dc "$kcv_source" 2>/dev/null | grep -m 1 -E "^# ${config_name} is not set$" || true)
            ;;
        gz-zgrep)
            kcv_line=$(zgrep -m 1 -E "^${config_name}=" "$kcv_source" 2>/dev/null || true)
            kcv_disabled=$(zgrep -m 1 -E "^# ${config_name} is not set$" "$kcv_source" 2>/dev/null || true)
            ;;
        *)
            kcv_line=$(grep -m 1 -E "^${config_name}=" "$kcv_source" 2>/dev/null || true)
            kcv_disabled=$(grep -m 1 -E "^# ${config_name} is not set$" "$kcv_source" 2>/dev/null || true)
            ;;
    esac

    if [ -n "$kcv_line" ]; then
        printf '%s\n' "$kcv_line"
        return 0
    fi

    if [ -n "$kcv_disabled" ]; then
        printf '%s=n\n' "$config_name"
        return 0
    fi

    return 1
}

# kaslr_check_runtime <evidence-directory>
# Check current-boot KASLR activation using shared config and kernel-log capture.
# Emits diagnostic logs and sets KASLR_REASON for the caller. Do not use command
# substitution, stdout contains logs rather than a machine-readable result.
# Returns 0 for activation, 1 for explicit disable, 2 for unavailable proof,
# or 3 for an artifact/parser failure. Retains evidence below the supplied path.
# shellcheck disable=SC2034 # KASLR_REASON is consumed by the suite runner.
kaslr_check_runtime() {
    kaslr_dir="$1"
    KASLR_REASON="Cannot retain KASLR evidence under $kaslr_dir"
    mkdir -p "$kaslr_dir" || return 3
    kaslr_config=$(kernel_config_value CONFIG_RANDOMIZE_BASE || true)
    kaslr_config_source=$(kernel_config_source || true)
    kaslr_cmdline="unknown"
    if [ -r /proc/cmdline ]; then
        kaslr_cmdline=$(cat /proc/cmdline 2>/dev/null) || kaslr_cmdline="unknown"
    fi
    kaslr_symbol=$(awk '$3 == "_stext" || $3 == "stext" {print $1; exit}' \
        /proc/kallsyms 2>/dev/null || true)
    kaslr_kptr=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null || true)
    {
        printf 'kernel=%s\n' "$(uname -r)"
        printf 'config=%s source=%s\n' "${kaslr_config:-unknown}" \
            "${kaslr_config_source:-unavailable}"
        printf 'cmdline=%s\n' "$kaslr_cmdline"
        printf 'text_symbol=%s kptr_restrict=%s (diagnostic only)\n' \
            "${kaslr_symbol:-unavailable}" "${kaslr_kptr:-unknown}"
    } >"$kaslr_dir/kaslr_runtime.log" || return 3
    log_file_with_label KASLR "$kaslr_dir/kaslr_runtime.log"

    # Capture before any verdict so disabled and inconclusive runs retain logs.
    scan_dmesg_errors "$kaslr_dir" 'kaslr|randomiz|Kernel Offset' '' || true
    : >"$kaslr_dir/kaslr_boot_evidence.log" || return 3
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ]; then
        # Strip only kernel timestamps or the shared current-boot journal prefix.
        # Exact message matching avoids treating KPTI or quoted messages as proof.
        if ! awk '
            {
                sub(/^\[journal\][[:space:]]*/, "")
                sub(/^\[[[:space:]]*[0-9]+([.][0-9]+)?\][[:space:]]*/, "")
                sub(/^\[[[:space:]]*[TC][[:space:]]*[0-9]+\][[:space:]]*/, "")
                if ($0 ~ /KASLR|Kernel Offset:/) {
                    print
                }
            }
        ' "$kaslr_dir/dmesg_snapshot.log" \
            >"$kaslr_dir/kaslr_boot_evidence.log"; then
            KASLR_REASON="Cannot parse the captured KASLR boot log, see $kaslr_dir"
            return 3
        fi
    fi
    log_file_with_label KASLR-BOOT "$kaslr_dir/kaslr_boot_evidence.log"

    printf '%s\n' "$kaslr_cmdline" |
        grep -Eq '(^|[[:space:]])nokaslr([[:space:]]|$)'
    kaslr_cmdline_rc=$?
    case "$kaslr_cmdline_rc" in
        0)
            KASLR_REASON="Boot command line disables KASLR, remove nokaslr and reboot"
            return 1
            ;;
        1)
            ;;
        *)
            KASLR_REASON="Cannot evaluate the KASLR boot command line, see $kaslr_dir"
            return 3
            ;;
    esac
    if [ "$kaslr_config" = CONFIG_RANDOMIZE_BASE=n ]; then
        KASLR_REASON="Running kernel disables CONFIG_RANDOMIZE_BASE, use a KASLR-enabled kernel"
        return 1
    fi
    grep -Eq '^(KASLR:?[[:space:]]+disabled([[:space:]].*)?|Kernel Offset:[[:space:]]+disabled)[[:space:]]*$' \
        "$kaslr_dir/kaslr_boot_evidence.log"
    kaslr_disabled_rc=$?
    case "$kaslr_disabled_rc" in
        0)
            KASLR_REASON="Current-boot log reports KASLR disabled, check the bootloader seed and boot arguments"
            return 1
            ;;
        1)
            ;;
        *)
            KASLR_REASON="Cannot evaluate captured KASLR disable evidence, see $kaslr_dir"
            return 3
            ;;
    esac
    grep -Eq '^KASLR:?[[:space:]]+enabled[[:space:]]*$' "$kaslr_dir/kaslr_boot_evidence.log"
    kaslr_enabled_rc=$?
    case "$kaslr_enabled_rc" in
        0)
            KASLR_REASON="Current-boot kernel message confirms KASLR activation, cross-boot randomness was not tested"
            return 0
            ;;
        1)
            ;;
        *)
            KASLR_REASON="Cannot evaluate captured KASLR activation evidence, see $kaslr_dir"
            return 3
            ;;
    esac
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
        KASLR_REASON="KASLR activation cannot be verified because the current-boot kernel log is unavailable, check $kaslr_dir/dmesg_access.log and kernel-log access"
    else
        KASLR_REASON="Current-boot KASLR activation message is absent, retain the early boot log or use a kernel that reports activation, config and symbol addresses alone are insufficient"
    fi
    return 2
}

check_dt_nodes() {
    node_paths="$1"
    log_info "$node_paths"
    found=false
    for node in $node_paths; do
        log_info "$node"
        if [ -d "$node" ] || [ -f "$node" ]; then
            log_pass "Device tree node exists: $node"
            found=true
        fi
    done
 
    if [ "$found" = true ]; then
        return 0
    else
        log_fail "Device tree node(s) missing: $node_paths"
        return 1
    fi
}

check_driver_loaded() {
    drivers="$1"
    for driver in $drivers; do
        if [ -z "$driver" ]; then
            log_fail "No driver/module name provided to check_driver_loaded"
            return 1
        fi
        if grep -qw "$driver" /proc/modules || lsmod | awk '{print $1}' | grep -qw "$driver"; then
            log_pass "Driver/module '$driver' is loaded"
            return 0
        else
            log_fail "Driver/module '$driver' is not loaded"
            return 1
        fi
    done
}

# --- Optional: POSIX-safe repo root detector ---
detect_runner_root() {
    path=$1
    while [ "$path" != "/" ]; do
        if [ -d "$path/suites" ]; then
            echo "$path"
            return
        fi
        path=$(dirname "$path")
    done
    echo ""
}

# ----------------------------
# Additional Utility Functions
# ----------------------------
# get_network_uplink_ipv4 [interface]
# Print "interface IPv4" for a routed or connected physical/WiFi interface.
# Use image-provided ifconfig and sysfs when ip is absent.
# Return 1 when unavailable. Read-only, with no diagnostics on stdout.
get_network_uplink_ipv4() (
    net_uplink_selected="${1:-}"
    net_uplink_route=""
    if command -v ip >/dev/null 2>&1; then
        net_uplink_addresses="$(ip -o -4 addr show scope global up 2>/dev/null | awk '
            {
                sub(/@.*/, "", $2)
                split($4, address, "/")
                print $2, address[1]
            }
        ')"
        net_uplink_route="$(ip -4 route get "${NET_PROBE_ROUTE_IP:-1.1.1.1}" 2>/dev/null | awk '
            NR == 1 {
                for (field = 1; field < NF; field++) {
                    if ($field == "dev") device = $(field + 1)
                    if ($field == "src") source = $(field + 1)
                }
                if (device != "" && source != "") print device, source
            }
        ')"
    elif command -v ifconfig >/dev/null 2>&1; then
        net_uplink_addresses="$(
            for net_uplink_node in /sys/class/net/*; do
                [ -e "$net_uplink_node" ] || continue
                net_uplink_name=${net_uplink_node##*/}
                is_interface_up "$net_uplink_name" || continue
                net_uplink_address=$(get_ip_address "$net_uplink_name")
                [ -n "$net_uplink_address" ] || continue
                printf '%s %s\n' "$net_uplink_name" "$net_uplink_address"
            done
        )"
    else
        return 1
    fi

    # Prefer the route, then allow LAN-only access on real interfaces. An
    # isolated Docker/virtual bridge address must not bypass WiFi recovery.
    while read -r net_uplink_iface net_uplink_ip; do
        [ -n "$net_uplink_iface" ] || continue
        if [ -n "$net_uplink_selected" ] &&
           [ "$net_uplink_iface" != "$net_uplink_selected" ]; then
            continue
        fi
        case "$net_uplink_ip" in
            ''|0.*|127.*|169.254.*)
                continue
                ;;
        esac
        if ! printf '%s\n' "$net_uplink_addresses" |
            grep -Fxq -- "$net_uplink_iface $net_uplink_ip"; then
            continue
        fi
        if [ -r "/sys/class/net/$net_uplink_iface/carrier" ] &&
           [ "$(cat "/sys/class/net/$net_uplink_iface/carrier" 2>/dev/null)" != 1 ]; then
            continue
        fi
        if [ "$net_uplink_iface $net_uplink_ip" != "$net_uplink_route" ] &&
           [ ! -e "/sys/class/net/$net_uplink_iface/device" ] &&
           [ ! -d "/sys/class/net/$net_uplink_iface/wireless" ] &&
           [ ! -e "/sys/class/net/$net_uplink_iface/phy80211" ]; then
            continue
        fi
        printf '%s %s\n' "$net_uplink_iface" "$net_uplink_ip"
        return 0
    done <<EOF
$net_uplink_route
$net_uplink_addresses
EOF
    return 1
)

# check_network_status [interface]
# Log interface/address and probe status, returning 0 reachable, 2 unverified,
# or 1 without a usable interface. Does not change network configuration.
check_network_status() (
    echo "[INFO] Checking network connectivity..."
    if ! net_status_uplink="$(get_network_uplink_ipv4 "${1:-}")"; then
        echo "[WARN] No connected uplink with a usable IPv4 address found"
        return 1
    fi
    echo "[INFO] Network interface: ${net_status_uplink%% *}, IPv4: ${net_status_uplink#* }"
    if check_network_status_rc "${net_status_uplink%% *}"; then
        echo "[PASS] Network reachability probe passed"
        return 0
    else
        net_status_rc=$?
    fi
    if [ "$net_status_rc" -eq 2 ]; then
        echo "[WARN] Interface has IPv4, endpoint access still needs verification"
    else
        echo "[WARN] Network interface lost its usable IPv4 address or link"
    fi
    return "$net_status_rc"
)

# --- Make sure system time is sane (TLS needs a sane clock) ---
ensure_reasonable_clock() {
    now="$(date +%s 2>/dev/null || echo 0)"
    cutoff="$(date -d '2020-01-01 UTC' +%s 2>/dev/null || echo 1577836800)"
    [ -z "$cutoff" ] && cutoff=1577836800
 
    [ "$now" -ge "$cutoff" ] 2>/dev/null && return 0
 
    log_warn "System clock looks invalid (epoch=$now). Trying local time sources (no network)..."
 
    # Optional diagnostics file (caller may set this, e.g. CLOCK_DIAG_FILE="$OUT_DIR/clock_diag.txt")
    diag_file="${CLOCK_DIAG_FILE:-}"
 
    # ---- Diagnostics (only when invalid clock) ----
    if [ -n "$diag_file" ]; then
        {
            echo "==== CLOCK DIAGNOSTICS ===="
            echo "timestamp=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
            echo "epoch_now=$now cutoff=$cutoff"
            echo
        } >>"$diag_file" 2>/dev/null || true
    fi
 
    # Log minimal summaries to stdout; write full outputs to diag file.
    # date summary
    date_out="$(date 2>&1 || true)"
    if [ -n "$diag_file" ]; then
        {
            echo "---- date ----"
            echo "$date_out"
            echo
        } >>"$diag_file" 2>/dev/null || true
    fi
    log_info "date: $(printf '%s' "$date_out" | head -n 1)"
 
    # timedatectl summaries + full dump
    if command -v timedatectl >/dev/null 2>&1; then
        td_status="$(timedatectl status 2>&1 || true)"
        if [ -n "$diag_file" ]; then
            {
                echo "---- timedatectl status ----"
                echo "$td_status"
                echo
            } >>"$diag_file" 2>/dev/null || true
        fi
 
        # minimal, stable-ish summaries
        td_local="$(printf '%s\n' "$td_status" | sed -n 's/^[[:space:]]*Local time:[[:space:]]*//p' | head -n 1)"
        td_sync="$(printf '%s\n' "$td_status" | sed -n 's/^[[:space:]]*System clock synchronized:[[:space:]]*//p' | head -n 1)"
        td_ntp="$(printf '%s\n' "$td_status" | sed -n 's/^[[:space:]]*NTP service:[[:space:]]*//p' | head -n 1)"
        td_rtc="$(printf '%s\n' "$td_status" | sed -n 's/^[[:space:]]*RTC time:[[:space:]]*//p' | head -n 1)"
 
        [ -n "$td_local" ] && log_info "timedatectl: Local time: $td_local"
        [ -n "$td_rtc" ] && log_info "timedatectl: RTC time: $td_rtc"
        [ -n "$td_sync" ] && log_info "timedatectl: System clock synchronized: $td_sync"
        [ -n "$td_ntp" ] && log_info "timedatectl: NTP service: $td_ntp"
 
        td_show="$(timedatectl show-timesync --all 2>&1 || true)"
        if [ -n "$diag_file" ]; then
            {
                echo "---- timedatectl show-timesync --all ----"
                echo "$td_show"
                echo
            } >>"$diag_file" 2>/dev/null || true
        fi
 
        td_server="$(printf '%s\n' "$td_show" | sed -n 's/^ServerName=//p' | head -n 1)"
        td_addr="$(printf '%s\n' "$td_show" | sed -n 's/^ServerAddress=//p' | head -n 1)"
        td_sysntp="$(printf '%s\n' "$td_show" | sed -n 's/^SystemNTPServers=//p' | head -n 1)"
        td_fallback="$(printf '%s\n' "$td_show" | sed -n 's/^FallbackNTPServers=//p' | head -n 1)"
 
        if [ -n "$td_server" ] || [ -n "$td_addr" ]; then
            log_info "timesync: server=${td_server:-NA} addr=${td_addr:-NA}"
        fi
        if [ -n "$td_sysntp" ]; then
            # Keep it short
            short_sysntp="$(printf '%s' "$td_sysntp" | awk '{print $1" "$2" "$3" "$4}')"
            log_info "timesync: SystemNTPServers: ${short_sysntp:-NA}"
        elif [ -n "$td_fallback" ]; then
            short_fb="$(printf '%s' "$td_fallback" | awk '{print $1" "$2" "$3" "$4}')"
            log_info "timesync: FallbackNTPServers: ${short_fb:-NA}"
        fi
 
        td_ts="$(timedatectl timesync-status 2>&1 || true)"
        if [ -n "$diag_file" ]; then
            {
                echo "---- timedatectl timesync-status ----"
                echo "$td_ts"
                echo
            } >>"$diag_file" 2>/dev/null || true
        fi
 
        td_pkt="$(printf '%s\n' "$td_ts" | sed -n 's/^[[:space:]]*Packet count:[[:space:]]*//p' | head -n 1)"
        td_srvline="$(printf '%s\n' "$td_ts" | sed -n 's/^[[:space:]]*Server:[[:space:]]*//p' | head -n 1)"
        [ -n "$td_srvline" ] && log_info "timesync-status: Server: $td_srvline"
        [ -n "$td_pkt" ] && log_info "timesync-status: Packet count: $td_pkt"
    else
        log_info "timedatectl: not available"
        if [ -n "$diag_file" ]; then
            echo "timedatectl: not available" >>"$diag_file" 2>/dev/null || true
        fi
    fi
 
    # systemctl status summaries + full dump
    if command -v systemctl >/dev/null 2>&1; then
        sdts="$(systemctl status systemd-timesyncd --no-pager --full 2>&1 || true)"
        if [ -n "$diag_file" ]; then
            {
                echo "---- systemctl status systemd-timesyncd ----"
                echo "$sdts"
                echo
            } >>"$diag_file" 2>/dev/null || true
        fi
 
        sd_active="$(printf '%s\n' "$sdts" | sed -n 's/^[[:space:]]*Active:[[:space:]]*//p' | head -n 1)"
        sd_pid="$(printf '%s\n' "$sdts" | sed -n 's/^[[:space:]]*Main PID:[[:space:]]*//p' | head -n 1)"
        [ -n "$sd_active" ] && log_info "systemd-timesyncd: Active: $sd_active"
        [ -n "$sd_pid" ] && log_info "systemd-timesyncd: Main PID: $sd_pid"
    else
        log_info "systemctl: not available"
        if [ -n "$diag_file" ]; then
            echo "systemctl: not available" >>"$diag_file" 2>/dev/null || true
        fi
    fi
 
    # 1) Try RTC (if it is sane)
    if command -v hwclock >/dev/null 2>&1 && [ -e /dev/rtc0 ]; then
        hwclock -s 2>/dev/null || true
        now="$(date +%s 2>/dev/null || echo 0)"
        if [ "$now" -ge "$cutoff" ] 2>/dev/null; then
            log_pass "Clock restored from RTC."
            return 0
        fi
 
        if [ -r /sys/class/rtc/rtc0/since_epoch ]; then
            rtc_epoch="$(tr -cd 0-9 < /sys/class/rtc/rtc0/since_epoch 2>/dev/null)"
            if [ -n "$rtc_epoch" ]; then
                log_info "rtc0: since_epoch=$rtc_epoch"
                if [ -n "$diag_file" ]; then
                    echo "rtc0: since_epoch=$rtc_epoch" >>"$diag_file" 2>/dev/null || true
                fi
            fi
            if [ -n "$rtc_epoch" ] && [ "$rtc_epoch" -ge "$cutoff" ] 2>/dev/null; then
                if date -d "@$rtc_epoch" >/dev/null 2>&1; then
                    date -s "@$rtc_epoch" >/dev/null 2>&1 || true
                fi
                now="$(date +%s 2>/dev/null || echo 0)"
                if [ "$now" -ge "$cutoff" ] 2>/dev/null; then
                    log_pass "Clock restored from rtc0 since_epoch."
                    return 0
                fi
            fi
        fi
    else
        log_info "RTC: hwclock or /dev/rtc0 not available"
        if [ -n "$diag_file" ]; then
            echo "RTC: hwclock or /dev/rtc0 not available" >>"$diag_file" 2>/dev/null || true
        fi
    fi
 
    # 2) Try kernel build timestamp from /proc/version or uname -v
    kb="$(uname -v 2>/dev/null || cat /proc/version 2>/dev/null || true)"
    if [ -n "$diag_file" ]; then
        {
            echo "---- kernel version string ----"
            echo "$kb"
            echo
        } >>"$diag_file" 2>/dev/null || true
    fi
 
    kb_date="$(printf '%s\n' "$kb" | sed -n \
        's/.*\([A-Z][a-z][a-z] [A-Z][a-z][a-z] [ 0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] [A-Z][A-Za-z0-9+:-]* [0-9][0-9][0-9][0-9]\).*/\1/p' \
        | head -n 1)"
 
    if [ -n "$kb_date" ]; then
        log_info "kernel-build-time: parsed='$kb_date'"
        kb_epoch="$(date -d "$kb_date" +%s 2>/dev/null || echo 0)"
        if [ "$kb_epoch" -ge "$cutoff" ] 2>/dev/null; then
            date -s "$kb_date" >/dev/null 2>&1 || true
            now="$(date +%s 2>/dev/null || echo 0)"
            if [ "$now" -ge "$cutoff" ] 2>/dev/null; then
                log_pass "Clock seeded from kernel build time: $kb_date"
                return 0
            fi
        fi
    else
        log_info "kernel-build-time: could not parse from uname -v / /proc/version"
    fi
 
    log_warn "Clock still invalid; continuing (timestamps may be epoch)."
    return 1
}

###############################################################################
# RTC class device inventory and selection
###############################################################################

# rtc_read_value <path> [fallback]
# Prints one whitespace-trimmed sysfs value. Diagnostics are intentionally not
# written to stdout because callers use command substitution.
rtc_read_value() {
    rtc_value_path="$1"
    rtc_value_fallback="${2:-unavailable}"

    if [ -r "$rtc_value_path" ]; then
        tr -d '\r\n' <"$rtc_value_path" 2>/dev/null || \
            printf '%s\n' "$rtc_value_fallback"
    else
        printf '%s\n' "$rtc_value_fallback"
    fi
}

# rtc_capture_inventory <artifact>
# Records every Linux RTC class device and its runtime relationships. Sets
# selection counters used by rtc_select_device (RTC_USABLE_COUNT,
# RTC_HCTOSYS_COUNT, RTC_ONLY_USABLE, RTC_ONLY_HCTOSYS) and RTC_FIRST_USABLE,
# the first readable RTC character device, and returns success.
rtc_capture_inventory() {
    rtc_inventory_file="$1"
    RTC_USABLE_COUNT=0
    RTC_HCTOSYS_COUNT=0
    RTC_ONLY_USABLE=""
    RTC_ONLY_HCTOSYS=""
    RTC_FIRST_USABLE=""

    printf 'rtc\tdevnode\tcharacter\treadable\thctosys\tname\tdriver\twakeup\tirq\tsince_epoch\n' \
        >"$rtc_inventory_file"

    for rtc_class_dir in /sys/class/rtc/rtc*; do
        [ -d "$rtc_class_dir" ] || continue
        rtc_class_name=$(basename "$rtc_class_dir")
        rtc_devnode="/dev/$rtc_class_name"
        rtc_character=0
        rtc_readable=0
        rtc_hctosys=$(rtc_read_value "$rtc_class_dir/hctosys" 0)
        rtc_name=$(rtc_read_value "$rtc_class_dir/name")
        rtc_since_epoch=$(rtc_read_value "$rtc_class_dir/since_epoch")
        rtc_device_dir=$(readlink -f "$rtc_class_dir/device" 2>/dev/null || true)
        rtc_driver="unbound"
        rtc_wakeup="unavailable"
        rtc_irq="unavailable"

        [ -c "$rtc_devnode" ] && rtc_character=1
        [ -r "$rtc_devnode" ] && rtc_readable=1

        if [ -n "$rtc_device_dir" ]; then
            rtc_driver_path=$(readlink -f "$rtc_device_dir/driver" 2>/dev/null || true)
            if [ -n "$rtc_driver_path" ]; then
                rtc_driver=$(basename "$rtc_driver_path")
            fi
            rtc_wakeup=$(rtc_read_value "$rtc_device_dir/power/wakeup")
            rtc_irq=$(rtc_read_value "$rtc_device_dir/irq")
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$rtc_class_name" \
            "$rtc_devnode" \
            "$rtc_character" \
            "$rtc_readable" \
            "$rtc_hctosys" \
            "$rtc_name" \
            "$rtc_driver" \
            "$rtc_wakeup" \
            "$rtc_irq" \
            "$rtc_since_epoch" \
            >>"$rtc_inventory_file"

        log_info "[RTC-DEVICE] rtc=$rtc_class_name devnode=$rtc_devnode character=$rtc_character readable=$rtc_readable hctosys=$rtc_hctosys name=$rtc_name driver=$rtc_driver wakeup=$rtc_wakeup irq=$rtc_irq since_epoch=$rtc_since_epoch"

        if [ "$rtc_character" -eq 1 ] && [ "$rtc_readable" -eq 1 ]; then
            RTC_USABLE_COUNT=$((RTC_USABLE_COUNT + 1))
            RTC_ONLY_USABLE="$rtc_devnode"
            [ -n "$RTC_FIRST_USABLE" ] || RTC_FIRST_USABLE="$rtc_devnode"
            if [ "$rtc_hctosys" = "1" ]; then
                RTC_HCTOSYS_COUNT=$((RTC_HCTOSYS_COUNT + 1))
                RTC_ONLY_HCTOSYS="$rtc_devnode"
            fi
        fi
    done
}

# rtc_select_device <device|auto>
# Selects an explicit RTC, the unique hctosys RTC, or the sole usable RTC from
# the counters rtc_capture_inventory set, and sets SELECTED_RTC and
# SELECTED_RTC_SOURCE. Returns 0 on selection, 1 for an invalid explicit path
# (an empty argument is one), and 2 when automatic selection is not
# applicable or is ambiguous.
# shellcheck disable=SC2034 # SELECTED_RTC* are this helper's output.
rtc_select_device() {
    rtc_requested="${1-}"
    if [ "$rtc_requested" != "auto" ]; then
        rtc_explicit_real=$(readlink -f "$rtc_requested" 2>/dev/null || true)
        case "$rtc_explicit_real" in
            /dev/rtc*)
                ;;
            *)
                return 1
                ;;
        esac
        if [ ! -c "$rtc_explicit_real" ] || [ ! -r "$rtc_explicit_real" ]; then
            return 2
        fi
        SELECTED_RTC="$rtc_explicit_real"
        SELECTED_RTC_SOURCE="explicit"
        return 0
    fi

    if [ "$RTC_HCTOSYS_COUNT" -eq 1 ]; then
        SELECTED_RTC="$RTC_ONLY_HCTOSYS"
        SELECTED_RTC_SOURCE="unique-hctosys"
        return 0
    fi

    if [ "$RTC_USABLE_COUNT" -eq 1 ]; then
        SELECTED_RTC="$RTC_ONLY_USABLE"
        SELECTED_RTC_SOURCE="sole-usable-device"
        return 0
    fi

    return 2
}

###############################################################################
# Monotonic time and wall-clock step helpers
#
# Boards without a valid RTC boot at the epoch and get stepped to real time
# once NTP reaches them. A step landing inside a measurement invalidates
# every wall-clock interval taken across it.
###############################################################################

# Print whole seconds from a monotonic source, falling back to the wall clock.
get_monotonic_seconds() {
    gms_value=""

    if [ -r /proc/uptime ]; then
        gms_value="$(awk '{ printf "%d", $1 }' /proc/uptime 2>/dev/null)"
    fi

    if ! is_unsigned_number "$gms_value"; then
        gms_value="$(date +%s 2>/dev/null)"
    fi

    if ! is_unsigned_number "$gms_value"; then
        gms_value=0
    fi

    printf '%s\n' "$gms_value"
}

# time_budget_fits <start-s> <budget-s> <longest-step-s>
# Run-time guard for loops that must publish a verdict before an external
# timeout. Print the seconds used since <start-s> (a get_monotonic_seconds
# reading) and return 0 when another step as long as <longest-step-s> still
# ends before <budget-s> seconds of run time, 1 when it could not.
time_budget_fits() {
    tbf_used=$(($(get_monotonic_seconds) - $1))
    printf '%s\n' "$tbf_used"
    [ $((tbf_used + $3)) -lt "$2" ]
}

# get_monotonic_ms
# Print milliseconds since boot from /proc/uptime, which has 10 ms
# resolution, falling back to get_monotonic_seconds multiplied by 1000.
get_monotonic_ms() {
    gmm_value=""
    if [ -r /proc/uptime ]; then
        gmm_value=$(awk '{ printf "%.0f", $1 * 1000 }' /proc/uptime 2>/dev/null)
    fi
    if ! is_unsigned_number "$gmm_value"; then
        gmm_value=$(($(get_monotonic_seconds) * 1000))
    fi
    printf '%s\n' "$gmm_value"
}

# monotonic_ms_now
# Set MONOTONIC_MS to the milliseconds since boot from /proc/uptime (10 ms
# resolution) with shell builtins only, so a sampling loop can timestamp each
# sample without starting a process. Call it directly, not in a command
# substitution. Falls back to get_monotonic_ms when /proc/uptime is unreadable.
# shellcheck disable=SC2034 # MONOTONIC_MS is read by the caller.
monotonic_ms_now() {
    mmn_up=""
    { read -r mmn_up _ </proc/uptime; } 2>/dev/null || mmn_up=""
    case "$mmn_up" in
        *.[0-9][0-9])
            mmn_sec=${mmn_up%.*}
            mmn_cs=${mmn_up#*.}
            case "$mmn_sec" in
                ''|*[!0-9]*)
                    MONOTONIC_MS=$(get_monotonic_ms)
                    return 0
                    ;;
            esac
            # Strip a leading zero, 08 and 09 are not octal-safe.
            mmn_cs=${mmn_cs#0}
            MONOTONIC_MS=$((mmn_sec * 1000 + ${mmn_cs:-0} * 10))
            ;;
        *)
            MONOTONIC_MS=$(get_monotonic_ms)
            ;;
    esac
    return 0
}

# monotonic_time_runs <min-window-ms> <max-runs> <out-file> <cmd> [arg...]
# Time <cmd> on the monotonic clock, which has 10 ms resolution: run it back
# to back, stdout and stderr of the last run to <out-file>, until the window
# reaches <min-window-ms> or <max-runs> runs are done, and print
# "<ms-per-run> <runs> <window-ms> <failed-runs> <first-failed-rc>" with
# ms-per-run to 0.001 ms (first-failed-rc is 0 without a failed run). The
# output of the first failed run is kept in <out-file>.failed.
# The clock is read with monotonic_ms_now, so no extra process runs inside
# the window. The error per run is at most 10 ms divided by <runs>, so a
# window of 200 ms keeps it within 5 %. An NTP step of the wall clock cannot
# land in the window. Returns 0 when every run exited 0, 1 otherwise.
monotonic_time_runs() {
    mtr_min=$1
    mtr_max=$2
    mtr_out=$3
    shift 3
    mtr_runs=0
    mtr_bad=0
    mtr_rc1=0
    mtr_win=0
    rm -f "$mtr_out.failed"
    monotonic_ms_now
    mtr_t0=$MONOTONIC_MS
    while [ "$mtr_runs" -lt "$mtr_max" ]; do
        "$@" >"$mtr_out" 2>&1
        mtr_rc=$?
        if [ "$mtr_rc" -ne 0 ]; then
            mtr_bad=$((mtr_bad + 1))
            if [ "$mtr_bad" -eq 1 ]; then
                mtr_rc1=$mtr_rc
                cp "$mtr_out" "$mtr_out.failed" 2>/dev/null || true
            fi
        fi
        mtr_runs=$((mtr_runs + 1))
        monotonic_ms_now
        mtr_win=$((MONOTONIC_MS - mtr_t0))
        [ "$mtr_win" -lt "$mtr_min" ] || break
    done
    awk -v w="$mtr_win" -v r="$mtr_runs" -v b="$mtr_bad" -v c="$mtr_rc1" \
        'BEGIN { printf "%.3f %d %d %d %d\n", (r > 0 ? w / r : 0), r, w, b, c }'
    [ "$mtr_bad" -eq 0 ]
}

# get_clock_ns
# Print the current time in nanoseconds for short throughput measurements.
# Uses date +%s%N when it gives nanoseconds, otherwise /proc/uptime with
# centisecond resolution. Callers compare two readings from the same run.
get_clock_ns() {
    gcn_value=$(date +%s%N 2>/dev/null || true)
    case "$gcn_value" in
        ''|*[!0-9]*)
            gcn_value=$(awk '{ printf "%.0f", $1 * 1000000000 }' /proc/uptime 2>/dev/null || true)
            ;;
    esac
    case "$gcn_value" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac
    printf '%s\n' "$gcn_value"
}

# clock_ns_interval <start-ns> <end-ns> <start-uptime> <end-uptime>
# Print the nanoseconds between two get_clock_ns readings, given the
# /proc/uptime seconds read next to each of them. Return 1 when the two
# intervals differ by more than 0.5 s, for example after an NTP step of the
# wall clock, so a short measurement is discarded instead of reported skewed.
clock_ns_interval() {
    awk -v s="$1" -v e="$2" -v us="$3" -v ue="$4" 'BEGIN {
        if (s !~ /^[0-9]+$/ || e !~ /^[0-9]+$/) exit 1
        if (us !~ /^[0-9]+(\.[0-9]+)?$/ || ue !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        d = e - s
        u = (ue - us) * 1000000000
        if (d < 0 || d - u > 500000000 || u - d > 500000000) exit 1
        printf "%.0f\n", d
    }'
}

# Print how far the wall clock moved beyond the monotonic duration of an
# interval, in either direction. Malformed input reports 0, no step detected.
#
# Usage:
#   clock_step_seconds MONO_START REAL_START MONO_END REAL_END
clock_step_seconds() {
    css_mono_start="$1"
    css_real_start="$2"
    css_mono_end="$3"
    css_real_end="$4"
    css_step=0

    for css_value in \
        "$css_mono_start" \
        "$css_real_start" \
        "$css_mono_end" \
        "$css_real_end"; do
        if ! is_unsigned_number "$css_value"; then
            printf '%s\n' 0
            return 0
        fi
    done

    css_step=$(((css_real_end - css_real_start) - (css_mono_end - css_mono_start)))

    if [ "$css_step" -lt 0 ]; then
        css_step=$((0 - css_step))
    fi

    printf '%s\n' "$css_step"
}

# Report whether the system clock is synchronized to a time source.
#
# Return:
#   0 - synchronized
#   1 - not synchronized, or no way to tell
clock_is_synchronized() {
    cis_value=""

    if command -v timedatectl >/dev/null 2>&1; then
        cis_value="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"

        if [ -z "$cis_value" ]; then
            cis_value="$(
                timedatectl status 2>/dev/null |
                    sed -n 's/^[[:space:]]*System clock synchronized:[[:space:]]*//p' |
                    head -n 1
            )"
        fi

        case "$cis_value" in
            yes|true|1)
                return 0
                ;;
            no|false|0)
                return 1
                ;;
        esac
    fi

    # Covers images without timedatectl.
    [ -e /run/systemd/timesync/synchronized ] && return 0

    return 1
}

# Report whether a time synchronization service is enabled or running.
# timedatectl alone is not enough: it exists on every systemd image, even
# ones with no synchronization service configured.
#
# Return:
#   0 - a time synchronization service is enabled or running
#   1 - none detected
time_sync_service_active() {
    # NTP enabled per timedated; covers systemd-timesyncd and daemons such
    # as chronyd that register through ntp-units.d.
    if command -v timedatectl >/dev/null 2>&1; then
        tssa_value="$(timedatectl show -p NTP --value 2>/dev/null)"

        if [ -z "$tssa_value" ]; then
            tssa_value="$(
                timedatectl status 2>/dev/null |
                    sed -n 's/^[[:space:]]*NTP service:[[:space:]]*//p' |
                    head -n 1
            )"
        fi

        case "$tssa_value" in
            yes|true|1|active)
                return 0
                ;;
        esac
    fi

    # Runtime directory created by a running systemd-timesyncd.
    [ -d /run/systemd/timesync ] && return 0

    # Daemons running without timedated integration.
    if command -v pidof >/dev/null 2>&1; then
        for tssa_daemon in systemd-timesyncd chronyd ntpd; do
            if pidof "$tssa_daemon" >/dev/null 2>&1; then
                return 0
            fi
        done
    fi

    return 1
}

# Wait, bounded, for the system clock to synchronize, so a correction cannot
# land mid-measurement. Skipped when no time source exists, so boards without
# one do not stall on every run.
#
# Usage:
#   wait_for_time_sync [TIMEOUT_SECONDS]
#
# TIMEOUT_SECONDS defaults to TIME_SYNC_WAIT, then 20. 0 disables the wait.
#
# Return:
#   0 - clock is synchronized
#   1 - still unsynchronized at the timeout, or no time source exists
wait_for_time_sync() {
    wfts_timeout="${1:-${TIME_SYNC_WAIT:-20}}"
    wfts_waited=0

    if ! is_unsigned_number "$wfts_timeout"; then
        wfts_timeout=20
    fi

    if clock_is_synchronized; then
        log_info "System clock is already synchronized"
        return 0
    fi

    if ! time_sync_service_active; then
        log_info "No active time synchronization service detected, not waiting"
        return 1
    fi

    if [ "$wfts_timeout" -le 0 ]; then
        return 1
    fi

    log_info "Waiting up to ${wfts_timeout}s for the system clock to synchronize"

    while [ "$wfts_waited" -lt "$wfts_timeout" ]; do
        sleep 1
        wfts_waited=$((wfts_waited + 1))

        if clock_is_synchronized; then
            log_info "System clock synchronized after ${wfts_waited}s"
            return 0
        fi
    done

    log_warn "System clock did not synchronize within ${wfts_timeout}s; a later correction may disturb timing-sensitive measurements"
    return 1
}

# ensure_tar_extractor <artifact-directory> <package-set> [gzip|tar]
# Probe tar support, optionally gzip, without requiring an external gzip binary.
# Recover the complete caller-selected set through the provider only if needed.
# Artifacts remain in the caller's CWD workspace. Log diagnostics, return 0 ready
# or 1 unavailable. Package policy and permissions remain owned by the provider.
ensure_tar_extractor() (
    egte_dir="$1"
    egte_set="$2"
    egte_mode="${3:-gzip}"
    if [ -z "$egte_dir" ] || [ ! -d "$egte_dir" ] || [ ! -w "$egte_dir" ] ||
       [ -z "$egte_set" ]; then
        log_error "Archive extraction requires a writable artifact directory and a package set"
        return 1
    fi
    egte_probe="$(mktemp "$egte_dir/archive-extract-probe.XXXXXX")" || return 1
    egte_log="$egte_probe.log"
    trap 'rm -f "$egte_probe"' EXIT

    case "$egte_mode" in
        gzip)
            # Gzip-compressed 1024 zero bytes, two end-of-archive tar blocks.
            printf '\037\213\010\000\000\000\000\000\002\377\143\140\030\005\243\140\024\214\124\000\000\056\257\265\357\000\004\000\000' >"$egte_probe" || return 1
            egte_flags=-tzf
            ;;
        tar)
            # Other archive formats must not gain an external gzip requirement.
            printf '%1024s' '' | tr ' ' '\000' >"$egte_probe" || return 1
            egte_flags=-tf
            ;;
        *)
            log_error "Unsupported archive capability probe: $egte_mode"
            return 1
            ;;
    esac
    for egte_phase in initial recovered; do
        if command -v tar >/dev/null 2>&1; then
            if run_with_managed_timeout 10 "$egte_dir" archive-extract \
                tar "$egte_flags" "$egte_probe" >"$egte_log" 2>&1; then
                log_info "Archive extraction tools are ready"
                return 0
            fi
        else
            printf '%s\n' 'tar: command not found' >"$egte_log"
        fi
        log_warn "Archive extraction capability is unavailable, diagnostics: $egte_log"
        log_file_with_label ARCHIVE-EXTRACT-TOOLS "$egte_log" 20
        if [ "$egte_phase" = recovered ]; then
            break
        fi
        if ! command -v pkg_ensure_host_distro_package_set_present >/dev/null 2>&1; then
            break
        fi
        log_info "Checking mapped $egte_set package recovery before fetching clips"
        egte_rc=0
        pkg_ensure_host_distro_package_set_present "$egte_set" || egte_rc=$?
        if [ "$egte_rc" -ne 0 ]; then
            if [ "$egte_rc" -eq 2 ]; then
                log_warn "This OS uses image-provided archive extraction tools"
            else
                log_error "Archive extraction package recovery failed or is disabled"
            fi
            break
        fi
    done
    log_error "Clips require working $egte_mode archive extraction, provision tar and any required compression support. Diagnostics: $egte_log"
    return 1
)

# If the tar file already exists,then function exit. Otherwise function to check the network connectivity and it will download tar from internet.
extract_tar_from_url() {
    url="$1"
    outdir="${LOG_DIR:-.}"
    mkdir -p "$outdir" 2>/dev/null || true
 
    case "$url" in
        /*)
            tarfile="$url"
            ;;
        file://*)
            tarfile="${url#file://}"
            ;;
        *)
            tarfile="$outdir/$(basename "$url")"
            ;;
    esac
    markfile="${tarfile}.extracted"
    skip_sentinel="${outdir}/.asset_fetch_skipped"
 
    # If a previous run already marked "assets unavailable", honor it and SKIP.
    if [ -f "$skip_sentinel" ]; then
        log_info "Previous run marked assets unavailable on this system (${skip_sentinel}); skipping download."
        return 2
    fi
 
    tar_already_extracted() {
        tf="$1"
        od="$2"
        if [ -f "${tf}.extracted" ]; then
            return 0
        fi
        tmp_list="${od}/.tar_ls.$$"
        if tar -tf "$tf" 2>/dev/null | head -n 20 > "$tmp_list"; then
            total=0
            present=0
            while IFS= read -r ent; do
                [ -z "$ent" ] && continue
                total=$((total + 1))
                ent="${ent%/}"
                if [ -e "$od/$ent" ] || [ -e "$od/$(basename "$ent")" ]; then
                    present=$((present + 1))
                fi
            done < "$tmp_list"
            rm -f "$tmp_list" 2>/dev/null || true
            if [ "$present" -ge 3 ]; then
                return 0
            fi
            if [ "$total" -gt 0 ] && [ $((present * 100 / total)) -ge 50 ]; then
                return 0
            fi
        fi
        return 1
    }
 
    if command -v check_tar_file >/dev/null 2>&1; then
        check_tar_file "$url"
        status=$?
    else
        if [ -f "$tarfile" ]; then
            if tar_already_extracted "$tarfile" "$outdir"; then
                status=0
            else
                status=2
            fi
        else
            status=1
        fi
    fi
 
    ensure_reasonable_clock || {
        log_warn "Proceeding in limited-network mode."
        limited_net=1
    }
 
    is_busybox_wget() {
        if command -v wget >/dev/null 2>&1; then
            if wget --help 2>&1 | head -n 1 | grep -qi busybox; then
                return 0
            fi
        fi
        return 1
    }
 
    tls_capable_fetcher_available() {
        scheme_https=0
        case "$url" in
            https://*)
                scheme_https=1
                ;;
        esac
        if [ "$scheme_https" -eq 0 ]; then
            return 0
        fi
        if command -v curl >/dev/null 2>&1; then
            if curl -V 2>/dev/null | grep -qiE 'ssl|tls'; then
                return 0
            fi
        fi
        if command -v aria2c >/dev/null 2>&1; then
            return 0
        fi
        if command -v wget >/dev/null 2>&1; then
            if ! is_busybox_wget; then
                return 0
            fi
            if command -v openssl >/dev/null 2>&1; then
                return 0
            fi
        fi
        return 1
    }
 
    try_download() {
        src="$1"
        dst="$2"
        part="${dst}.part.$$"
        ca=""
 
        for cand in \
            /etc/ssl/certs/ca-certificates.crt \
            /etc/ssl/cert.pem \
            /system/etc/security/cacerts/ca-certificates.crt
        do
            if [ -r "$cand" ]; then
                ca="$cand"
                break
            fi
        done
 
        if command -v curl >/dev/null 2>&1; then
            if [ -n "$ca" ]; then
                curl -4 -L --fail --retry 3 --retry-delay 2 --connect-timeout 10 \
                     -o "$part" --cacert "$ca" "$src"
            else
                curl -4 -L --fail --retry 3 --retry-delay 2 --connect-timeout 10 \
                     -o "$part" "$src"
            fi
            rc=$?
            if [ $rc -eq 0 ]; then
                mv -f "$part" "$dst" 2>/dev/null || true
                return 0
            fi
            rm -f "$part" 2>/dev/null || true
            case "$rc" in
                60|35|22)
                    return 60
                    ;;
            esac
        fi
 
        if command -v aria2c >/dev/null 2>&1; then
            aria2c -x4 -s4 -m3 --connect-timeout=10 \
                   -o "$(basename "$part")" --dir="$(dirname "$part")" "$src"
            rc=$?
            if [ $rc -eq 0 ]; then
                mv -f "$part" "$dst" 2>/dev/null || true
                return 0
            fi
            rm -f "$part" 2>/dev/null || true
        fi
 
        if command -v wget >/dev/null 2>&1; then
            if is_busybox_wget; then
                wget -O "$part" -T 15 "$src"
                rc=$?
                if [ $rc -ne 0 ]; then
                    log_warn "BusyBox wget failed (rc=$rc); final attempt with --no-check-certificate."
                    wget -O "$part" -T 15 --no-check-certificate "$src"
                    rc=$?
                fi
                if [ $rc -eq 0 ]; then
                    mv -f "$part" "$dst" 2>/dev/null || true
                    return 0
                fi
                rm -f "$part" 2>/dev/null || true
                return 60
            else
                if [ -n "$ca" ]; then
                    wget -4 --timeout=15 --tries=3 --ca-certificate="$ca" -O "$part" "$src"
                    rc=$?
                else
                    wget -4 --timeout=15 --tries=3 -O "$part" "$src"
                    rc=$?
                fi
                if [ $rc -ne 0 ]; then
                    log_warn "wget failed (rc=$rc); final attempt with --no-check-certificate."
                    wget -4 --timeout=15 --tries=1 --no-check-certificate -O "$part" "$src"
                    rc=$?
                fi
                if [ $rc -eq 0 ]; then
                    mv -f "$part" "$dst" 2>/dev/null || true
                    return 0
                fi
                rm -f "$part" 2>/dev/null || true
                if [ $rc -eq 5 ]; then
                    return 60
                fi
                return $rc
            fi
        fi
 
        return 127
    }
 
    if [ "$status" -eq 0 ]; then
        log_info "Already extracted. Skipping download."
        return 0
    fi
 
    if [ "$status" -eq 2 ]; then
        log_info "File exists and is valid, but not yet extracted. Proceeding to extract."
    else
        case "$url" in
            /*|file://*)
                if [ ! -f "$tarfile" ]; then
                    log_fail "Local tar file not found: $tarfile"
                    return 1
                fi
                ;;
            *)
                if [ ! -f "$tarfile" ] || [ ! -s "$tarfile" ]; then
                    prestage_dirs=""
                    if [ -n "${ASSET_DIR:-}" ]; then prestage_dirs="$prestage_dirs $ASSET_DIR"; fi
                    if [ -n "${VIDEO_ASSET_DIR:-}" ]; then prestage_dirs="$prestage_dirs $VIDEO_ASSET_DIR"; fi
                    if [ -n "${AUDIO_ASSET_DIR:-}" ]; then prestage_dirs="$prestage_dirs $AUDIO_ASSET_DIR"; fi
                    prestage_dirs="$prestage_dirs . $outdir ${ROOT_DIR:-} ${ROOT_DIR:-}/cache /var/Runner /var/Runner/cache"
 
                    for d in $prestage_dirs; do
                        if [ -d "$d" ] && [ -f "$d/$(basename "$tarfile")" ]; then
                            log_info "Using pre-staged tarball: $d/$(basename "$tarfile")"
                            cp -f "$d/$(basename "$tarfile")" "$tarfile" 2>/dev/null || true
                            break
                        fi
                    done
 
                    if [ ! -s "$tarfile" ]; then
                        for top in /mnt /media; do
                            if [ -d "$top" ]; then
                                for d in "$top"/*; do
                                    if [ -d "$d" ] && [ -f "$d/$(basename "$tarfile")" ]; then
                                        log_info "Using pre-staged tarball: $d/$(basename "$tarfile")"
                                        cp -f "$d/$(basename "$tarfile")" "$tarfile" 2>/dev/null || true
                                        break 2
                                    fi
                                done
                            fi
                        done
                    fi
                fi
 
                if [ ! -s "$tarfile" ]; then
                    if [ -n "$limited_net" ]; then
                        log_warn "Limited network, cannot fetch media bundle. Marking SKIP for callers."
                        : > "$skip_sentinel" 2>/dev/null || true
                        return 2
                    fi
 
                    if ! tls_capable_fetcher_available; then
                        log_warn "No TLS-capable downloader available on this minimal build, cannot fetch: $url"
                        log_warn "Pre-stage $(basename "$url") locally or use a file:// URL."
                        : > "$skip_sentinel" 2>/dev/null || true
                        return 2
                    fi
 
                    log_info "Downloading $url -> $tarfile"
                    try_download "$url" "$tarfile"
                    rc=$?
                    if [ "$rc" -ne 0 ]; then
                        if [ $rc -eq 60 ]; then
                            log_warn "TLS/handshake problem while downloading (cert/clock/firewall or minimal wget). Marking SKIP."
                            : > "$skip_sentinel" 2>/dev/null || true
                            return 2
                        fi
                        log_fail "Failed to download $(basename "$url")"
                        return 1
                    fi
                fi
                ;;
        esac
    fi
 
    log_info "Extracting $(basename "$tarfile")..."
    if tar -xvf "$tarfile"; then
        : > "$markfile" 2>/dev/null || true
    # Clear the minimal/offline sentinel only if it exists (SC2015-safe)
        if [ -f "$skip_sentinel" ]; then
            rm -f "$skip_sentinel" 2>/dev/null || true
        fi
 
        first_entry="$(tar -tf "$tarfile" 2>/dev/null | head -n 1 | sed 's#/$##')"
        if [ -n "$first_entry" ]; then
            if [ -e "$first_entry" ] || [ -e "$outdir/$first_entry" ]; then
                log_pass "Files extracted successfully ($(basename "$first_entry") present)."
                return 0
            fi
        fi
        log_warn "Extraction finished but couldn't verify entries. Assuming success."
        return 0
    fi
 
    log_fail "Failed to extract $(basename "$tarfile")"
    return 1
}


# Function to check if a tar file exists
check_tar_file() {
    url="$1"
    outdir="${LOG_DIR:-.}"
    mkdir -p "$outdir" 2>/dev/null || true
 
    case "$url" in
        /*)       tarfile="$url" ;;
        file://*) tarfile="${url#file://}" ;;
        *)        tarfile="$outdir/$(basename "$url")" ;;
    esac
    markfile="${tarfile}.extracted"
 
    # 1) Existence & basic validity
    if [ ! -f "$tarfile" ]; then
        log_info "File $(basename "$tarfile") does not exist in $outdir."
        return 1
    fi
    if [ ! -s "$tarfile" ]; then
        log_warn "File $(basename "$tarfile") exists but is empty."
        return 1
    fi
    if ! tar -tf "$tarfile" >/dev/null 2>&1; then
        log_warn "File $(basename "$tarfile") is not a valid tar archive."
        return 1
    fi
 
    # 2) Already extracted? (marker first)
    if [ -f "$markfile" ]; then
        log_pass "$(basename "$tarfile") has already been extracted (marker present)."
        return 0
    fi
 
    # 3) Heuristic: check multiple entries from the tar exist on disk
    tmp_list="${outdir}/.tar_ls.$$"
    if tar -tf "$tarfile" 2>/dev/null | head -n 20 >"$tmp_list"; then
        total=0; present=0
        while IFS= read -r ent; do
            [ -z "$ent" ] && continue
            total=$((total + 1))
            ent="${ent%/}"
            # check exact relative path and also basename (covers archives with a top-level dir)
            if [ -e "$outdir/$ent" ] || [ -e "$outdir/$(basename "$ent")" ]; then
                present=$((present + 1))
            fi
        done < "$tmp_list"
        rm -f "$tmp_list" 2>/dev/null || true
 
        # If we find a reasonable portion of entries, assume it's extracted
        if [ "$present" -ge 3 ] || { [ "$total" -gt 0 ] && [ $((present * 100 / total)) -ge 50 ]; }; then
            log_pass "$(basename "$tarfile") already extracted ($present/$total entries found)."
            return 0
        fi
    fi
 
    # 4) Exists and valid, but not yet extracted
    log_info "$(basename "$tarfile") exists and is valid, but not yet extracted."
    return 2
}

# Return space-separated PIDs for 'weston' (BusyBox friendly).
weston_pids() {
    pids=""
    if command -v pgrep >/dev/null 2>&1; then
        pids="$(pgrep -x weston 2>/dev/null || true)"
    fi
    if [ -z "$pids" ]; then
        pids="$(ps -eo pid,comm 2>/dev/null | awk '$2=="weston"{print $1}')"
    fi
    echo "$pids"
}

# Is Weston running
weston_is_running() {
    [ -n "$(weston_pids)" ]
}

# Stop all Weston processes, also stop socket activation and instances
weston_stop() {
    if command -v systemctl >/dev/null 2>&1; then
        log_info "Stopping Weston, stopping weston.socket to prevent auto restart"
        systemctl stop weston.socket >/dev/null 2>&1 || true

        log_info "Stopping Weston, stopping weston.service"
        systemctl stop weston.service >/dev/null 2>&1 || true

        log_info "Stopping Weston, stopping weston@root.service if present"
        systemctl stop weston@root.service >/dev/null 2>&1 || true

        # Stop any active weston@*.service instances
        units="$(systemctl list-units 'weston@*.service' --no-legend --no-pager 2>/dev/null | awk '{print $1}')"
        if [ -n "$units" ]; then
            for u in $units; do
                log_info "Stopping Weston, stopping instance unit $u"
                systemctl stop "$u" >/dev/null 2>&1 || true
            done
        fi
    fi

    if ! weston_is_running; then
        log_info "Weston is not running."
        # Still cleanup stale sockets (prevents false positives elsewhere)
        weston_cleanup_stale_sockets
        return 0
    fi

    log_info "Stopping Weston..."

    # First try graceful
    if command -v pkill >/dev/null 2>&1; then
        log_info "Stopping Weston processes"
        pkill -TERM -x weston >/dev/null 2>&1 || true
    elif command -v killall >/dev/null 2>&1; then
        killall weston >/dev/null 2>&1 || true
    else
        # Last resort: kill by PID list
        for p in $(weston_pids); do
            kill "$p" >/dev/null 2>&1 || true
        done
    fi

    i=1
    while [ "$i" -le 10 ]; do
        log_info "Waiting for Weston to stop, attempt $i of 10"
        if ! weston_is_running; then
            weston_cleanup_stale_sockets
            log_info "Weston stopped successfully"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    log_warn "Weston still running after grace period, sending SIGKILL"

    if command -v pkill >/dev/null 2>&1; then
        pkill -KILL -x weston >/dev/null 2>&1 || true
    else
        for p in $(weston_pids); do
            kill -9 "$p" >/dev/null 2>&1 || true
        done
    fi

    i=1
    while [ "$i" -le 5 ]; do
        log_info "Waiting for Weston to stop after SIGKILL, attempt $i of 5"
        if ! weston_is_running; then
            weston_cleanup_stale_sockets
            log_info "Weston stopped successfully"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    log_error "Failed to stop Weston completely"
    # Still attempt cleanup to avoid future false positives
    weston_cleanup_stale_sockets
    return 1
}

# Start weston with correct env if not running.
# Optional $1 selects the direct-start log, existing callers keep the default.
weston_start() {
    ws_start_log="${1:-/tmp/weston.self.log}"
    if weston_is_running; then
        log_info "Weston already running"
        return 0
    fi

    # If stale sockets exist from previous crash/kill, remove them first
    weston_cleanup_stale_sockets

    if command -v systemctl >/dev/null 2>&1; then
        log_info "Attempting to start Weston, enabling weston.socket if available"
        systemctl start weston.socket >/dev/null 2>&1 || true
        sleep 1

        log_info "Attempting to start Weston via weston.service"
        systemctl start weston.service >/dev/null 2>&1 || true
        sleep 1
        if weston_is_running; then
            log_info "Weston started via weston.service"
            return 0
        fi

        log_info "Attempting to start Weston via weston@root.service"
        systemctl start weston@root.service >/dev/null 2>&1 || true
        sleep 1
        if weston_is_running; then
            log_info "Weston started via weston@root.service"
            return 0
        fi

        # Try one enabled weston@ instance if any exists
        enabled_unit="$(systemctl list-unit-files 'weston@*.service' --no-legend --no-pager 2>/dev/null | awk '$2=="enabled"{print $1; exit}')"
        if [ -n "$enabled_unit" ]; then
            log_info "Attempting to start Weston via enabled instance $enabled_unit"
            systemctl start "$enabled_unit" >/dev/null 2>&1 || true
            sleep 1
            if weston_is_running; then
                log_info "Weston started via instance $enabled_unit"
                return 0
            fi
        fi

        log_warn "systemd start did not bring Weston up, trying direct spawn"
    fi

    # Minimal-friendly direct spawn
    ensure_xdg_runtime_dir

    if ! command -v weston >/dev/null 2>&1; then
        log_fail "weston binary not found in PATH"
        return 1
    fi

    log_info "Spawning Weston directly, log file is $ws_start_log"
    if [ -n "${1:-}" ]; then
        ( nohup weston --log="$ws_start_log" >"$ws_start_log.launch" 2>&1 & ) || true
    else
        ( nohup weston --log="$ws_start_log" >/dev/null 2>&1 & ) || true
    fi

    tries=0
    while [ "$tries" -lt 8 ]; do
        if weston_is_running; then
            log_info "Weston is now running, PID list is $(weston_pids)"
            return 0
        fi
        if [ -n "$(find_wayland_sockets 2>/dev/null | head -n 1)" ]; then
            log_info "Wayland socket appeared after spawn"
            return 0
        fi
        sleep 1
        tries=$((tries + 1))
    done

    if [ -f "$ws_start_log" ]; then
        log_warn "Weston spawn failed, last log lines follow"
        tail -n 20 "$ws_start_log" 2>/dev/null | sed 's/^/[weston.log] /' || true
    else
        log_warn "Weston spawn failed, no log file present"
    fi
    if [ -n "${1:-}" ] && [ -f "$ws_start_log.launch" ]; then
        tail -n 20 "$ws_start_log.launch" 2>/dev/null | sed 's/^/[weston-launch] /' || true
    fi
    return 1
}

overlay_start_weston_drm() {
    # Pick the first matching EGL vendor JSON without using ls|head (ShellCheck SC2012)
    EGL_JSON=""
    for f in /usr/share/glvnd/egl_vendor.d/*EGL_adreno.json; do
        if [ -f "$f" ]; then
            EGL_JSON="$f"
            break
        fi
    done
 
    if [ -n "$EGL_JSON" ]; then
        export __EGL_VENDOR_LIBRARY_FILENAMES="$EGL_JSON"
        log_info "Overlay EGL: using vendor JSON: $EGL_JSON"
    fi
 
    RUNTIME_DIR="/dev/socket/weston"
    if ! mkdir -p "$RUNTIME_DIR"; then
        log_warn "Failed to create runtime dir $RUNTIME_DIR; falling back to /run/user/0"
        RUNTIME_DIR="/run/user/0"
        mkdir -p "$RUNTIME_DIR" || true
    fi
    chmod 700 "$RUNTIME_DIR" 2>/dev/null || true
 
    XDG_RUNTIME_DIR="$RUNTIME_DIR"
    export XDG_RUNTIME_DIR
 
    # Do NOT force a specific WAYLAND_DISPLAY; let Weston decide.
    unset WAYLAND_DISPLAY
 
    log_dir=${1:-$PWD}
    WESTON_LOG="$log_dir/weston.log"
    log_info "Overlay Weston start: XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR (WAYLAND_DISPLAY=<auto>)"
    log_info "Weston log: $WESTON_LOG"
 
    # Start Weston in the background; we intentionally do not track the PID
    # here to avoid killing it while clients are still using the socket.
    weston --continue-without-input --idle-time=0 --log="$WESTON_LOG" \
        >/dev/null 2>&1 &
 
    # Best-effort check: see if ANY wayland-* socket appears, but do not kill Weston.
    i=0
    sock_found=""
    while [ "$i" -lt 10 ]; do
        for candidate in "$XDG_RUNTIME_DIR"/wayland-*; do
            [ -S "$candidate" ] || continue
            sock_found="$candidate"
            break
        done
        [ -n "$sock_found" ] && break
        sleep 1
        i=$((i + 1))
    done
 
    if [ -n "$sock_found" ]; then
        log_info "Overlay Weston created Wayland socket at $sock_found"
        # Caller can discover/adopt env via discover_wayland_socket_anywhere + adopt_wayland_env_from_socket.
        return 0
    fi
 
    log_warn "Overlay Weston did not create a Wayland socket under $XDG_RUNTIME_DIR (see $WESTON_LOG)"
    return 1
}
# Choose a socket (or try to start), adopt env, and echo chosen path.
wayland_choose_or_start() {
    wayland_debug_snapshot "pre-choose"
    sock="$(wayland_pick_socket || true)"
    if [ -z "$sock" ]; then
        log_info "No Wayland socket found; attempting to start Weston…"
        weston_start "" || log_warn "weston_start() did not succeed."
        # Re-scan a few times
        n=0
        while [ $n -lt 5 ] && [ -z "$sock" ]; do
            sock="$(wayland_pick_socket || true)"
            [ -n "$sock" ] && break
            sleep 1
            n=$((n+1))
        done
    fi
    if [ -n "$sock" ]; then
        adopt_wayland_env_from_socket "$sock"
        wayland_debug_snapshot "post-choose"
        echo "$sock"
        return 0
    fi
    wayland_debug_snapshot "no-socket"
    return 1
}
# Ensure we have a writable XDG_RUNTIME_DIR for the current user.
# Prefers /run/user/<uid>, falls back to /tmp/xdg-runtime-<uid>.
ensure_xdg_runtime_dir() {
    uid="$(id -u 2>/dev/null || echo 0)"
    cand="/run/user/$uid"

    if [ ! -d "$cand" ]; then
        mkdir -p "$cand" 2>/dev/null || cand="/tmp/xdg-runtime-$uid"
    fi

    mkdir -p "$cand" 2>/dev/null || true
    chmod 700 "$cand" 2>/dev/null || true
    export XDG_RUNTIME_DIR="$cand"

    log_info "XDG_RUNTIME_DIR ensured: $XDG_RUNTIME_DIR"
}

# Choose newest socket (by mtime); logs candidates for debugging.
wayland_pick_socket() {
    best=""
    best_mtime=0

    log_info "Wayland sockets found (candidate list):"
    for s in $(find_wayland_sockets | sort -u); do
        mt="$(stat -c %Y "$s" 2>/dev/null || echo 0)"
        log_info "  - $s (mtime=$mt)"
        if [ "$mt" -gt "$best_mtime" ]; then
            best="$s"
            best_mtime="$mt"
        fi
    done

    if [ -n "$best" ]; then
        log_info "Picked Wayland socket (newest): $best"
        echo "$best"
        return 0
    fi
    return 1
}

# ---- Wayland/Weston helpers -----------------------
# Return first Wayland socket under a base dir (prints path or fails).
find_wayland_socket_in() {
    base="$1"
    [ -d "$base" ] || return 1
    for s in "$base"/wayland-*; do
        [ -S "$s" ] || continue
        printf '%s\n' "$s"
        return 0
    done
    return 1
}

# Best-effort discovery of a usable Wayland socket anywhere.
discover_wayland_socket_anywhere() {
    # Prefer an already-configured, valid env
    if [ -n "$XDG_RUNTIME_DIR" ] && [ -n "$WAYLAND_DISPLAY" ] &&
       [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
        printf '%s\n' "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
        return 0
    fi

    uid="$(id -u 2>/dev/null || echo 0)"
    bases=""

    # If caller set XDG_RUNTIME_DIR, keep it as highest priority
    if [ -n "$XDG_RUNTIME_DIR" ]; then
        bases="$bases $XDG_RUNTIME_DIR"
    fi

    # Common locations on Linux/Android
    bases="$bases /dev/socket/weston /run/user/$uid /tmp/wayland-$uid /dev/shm"

    for b in $bases; do
        [ -d "$b" ] || continue
        if s="$(find_wayland_socket_in "$b" 2>/dev/null)"; then
            [ -n "$s" ] || continue
            printf '%s\n' "$s"
            return 0
        fi
    done

    # Fallback: scan all /run/user/* (handles Weston running as a different UID,
    # e.g. weston user with UID 1000 while tests run as root).
    for d in /run/user/*; do
        [ -d "$d" ] || continue
        if s="$(find_wayland_socket_in "$d" 2>/dev/null)"; then
            [ -n "$s" ] || continue
            printf '%s\n' "$s"
            return 0
        fi
    done

    return 1
}

# Adopt env from a Wayland socket path like /run/user/0/wayland-0
# Sets XDG_RUNTIME_DIR and WAYLAND_DISPLAY. Returns 0 on success.
adopt_wayland_env_from_socket() {
    s="$1"
    if [ -z "$s" ] || [ ! -S "$s" ]; then
        log_warn "adopt_wayland_env_from_socket: invalid socket: ${s:-<empty>}"
        return 1
    fi

    dir="$(dirname "$s")"
    name="$(basename "$s")"

    if [ -z "$dir" ] || [ -z "$name" ]; then
        log_warn "adopt_wayland_env_from_socket: could not derive env from '$s'"
        return 1
    fi

    XDG_RUNTIME_DIR="$dir"
    WAYLAND_DISPLAY="$name"
    export XDG_RUNTIME_DIR WAYLAND_DISPLAY

    # Best-effort perms fix for minimal systems (ignore errors)
    chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

    log_info "Adopting Wayland environment from socket: $s"
    log_info "Adopted Wayland env: XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR WAYLAND_DISPLAY=$WAYLAND_DISPLAY"
    log_info "Reproduce with:"
    log_info " export XDG_RUNTIME_DIR='$XDG_RUNTIME_DIR'"
    log_info " export WAYLAND_DISPLAY='$WAYLAND_DISPLAY'"
}

# Try to connect to Wayland. Returns 0 on OK.
wayland_can_connect() {
    if command -v weston-info >/dev/null 2>&1; then
        weston-info >/dev/null 2>&1
        return $?
    fi
    # fallback: quick client probe
    ( env -i XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" WAYLAND_DISPLAY="$WAYLAND_DISPLAY" true ) >/dev/null 2>&1
    return $?
}

# Ensure a Weston socket exists; if not, stop+start Weston and adopt helper socket.
weston_pick_env_or_start() {
    ctx="${1:-weston_pick_env_or_start}"
    sock=""
 
    # Honor WESTON_LOG_DIR for any Weston logs that helpers might write
    log_dir="${WESTON_LOG_DIR:-/tmp}"
    log_info "$ctx: Weston logs (if any) will be under: $log_dir"
 
    # 0) If env already points to a valid socket, keep it.
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -n "${WAYLAND_DISPLAY:-}" ] \
       && [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
        log_info "$ctx: Using existing Wayland env: $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
        return 0
    fi
 
    # 1) Try to discover any existing Wayland socket first.
    if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
        sock="$(discover_wayland_socket_anywhere 2>/dev/null | head -n 1)"
    elif command -v find_wayland_socket_in >/dev/null 2>&1; then
        uid="$(id -u 2>/dev/null || echo 0)"
        bases=""
        [ -n "${XDG_RUNTIME_DIR:-}" ] && bases="$bases $XDG_RUNTIME_DIR"
        bases="$bases /run/user/$uid /dev/socket/weston /tmp/wayland-$uid"
        for b in $bases; do
            [ -z "$b" ] && continue
            if s="$(find_wayland_socket_in "$b" 2>/dev/null || true)"; then
                if [ -n "$s" ]; then
                    sock="$s"
                    break
                fi
            fi
        done
    fi
 
    if [ -n "$sock" ]; then
        if adopt_wayland_env_from_socket "$sock"; then
            log_info "$ctx: Selected existing Wayland socket: $sock"
            return 0
        fi
        log_warn "$ctx: Failed to adopt env from existing socket: $sock"
        return 1
    fi
 
    # 2) No socket found → restart Weston and wait for a new one.
    if weston_is_running; then
        log_info "$ctx: Weston is running but no socket found; stopping..."
        weston_stop
        i=0
        while weston_is_running && [ "$i" -lt 5 ]; do
            i=$((i + 1))
            sleep 1
        done
    fi
 
    uid="$(id -u 2>/dev/null || echo 0)"
 
    # Ensure XDG_RUNTIME_DIR before starting Weston (manual mkdir, no external helpers).
    if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
        if mkdir -p "/run/user/$uid" 2>/dev/null; then
            chmod 700 "/run/user/$uid" 2>/dev/null || true
            XDG_RUNTIME_DIR="/run/user/$uid"
        elif mkdir -p "/dev/socket/weston" 2>/dev/null; then
            chmod 700 "/dev/socket/weston" 2>/dev/null || true
            XDG_RUNTIME_DIR="/dev/socket/weston"
        fi
        export XDG_RUNTIME_DIR
        log_info "$ctx: XDG_RUNTIME_DIR set to '$XDG_RUNTIME_DIR' before starting Weston"
    else
        mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null || true
        chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
        log_info "$ctx: Using existing XDG_RUNTIME_DIR='$XDG_RUNTIME_DIR' before starting Weston"
    fi
 
    # Never pre-set WAYLAND_DISPLAY; let Weston choose.
    unset WAYLAND_DISPLAY
 
    log_info "$ctx: Starting Weston..."
    weston_start ""
 
    # 3) Wait up to ~10 seconds for any Wayland socket to appear.
    i=0
    sock=""
    while [ "$i" -lt 10 ]; do
        if command -v discover_wayland_socket_anywhere >/dev/null 2>&1; then
            sock="$(discover_wayland_socket_anywhere 2>/dev/null | head -n 1)"
        elif [ -n "${XDG_RUNTIME_DIR:-}" ] && command -v find_wayland_socket_in >/devnull 2>&1; then
            sock="$(find_wayland_socket_in "$XDG_RUNTIME_DIR" 2>/dev/null || true)"
        fi
        if [ -n "$sock" ]; then
            break
        fi
        sleep 1
        i=$((i + 1))
    done
 
    if [ -z "$sock" ]; then
        log_fail "$ctx: Could not find Wayland socket after starting Weston."
        return 1
    fi
 
    if ! adopt_wayland_env_from_socket "$sock"; then
        log_fail "$ctx: Failed to adopt env from socket: $sock"
        return 1
    fi
 
    log_info "$ctx: Weston started; socket: $sock"
    return 0
}

# Find candidate Wayland sockets in common locations.
# Prints absolute socket paths, one per line, most-preferred first.
find_wayland_sockets() {
    uid="$(id -u 2>/dev/null || echo 0)"
 
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -n "${WAYLAND_DISPLAY:-}" ] &&
       [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
        echo "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
    fi
 
    # Current uid
    for f in "/run/user/$uid/wayland-0" "/run/user/$uid/wayland-1" "/run/user/$uid/wayland-2"; do
        [ -S "$f" ] && echo "$f"
    done
    for f in /run/user/"$uid"/wayland-*; do
        [ -S "$f" ] && echo "$f"
    done 2>/dev/null
 
    # Any other user under /run/user (covers weston as uid 100, 1000, etc.)
    for d in /run/user/*; do
        [ -d "$d" ] || continue
        [ "$d" = "/run/user/$uid" ] && continue  # skip current uid, already handled above
        for f in "$d"/wayland-*; do
            [ -S "$f" ] && echo "$f"
        done
    done 2>/dev/null
 
    for f in /dev/socket/weston/wayland-*; do
        [ -S "$f" ] && echo "$f"
    done 2>/dev/null
 
    for f in /tmp/wayland-*; do
        [ -S "$f" ] && echo "$f"
    done 2>/dev/null
}

# Ensure XDG_RUNTIME_DIR has owner=current-user and mode 0700.
# Returns 0 if OK (or fixed), non-zero if still not compliant.
ensure_wayland_runtime_dir_perms() {
  dir="$1"
  [ -n "$dir" ] && [ -d "$dir" ] || return 1

  cur_uid="$(id -u 2>/dev/null || echo 0)"
  cur_gid="$(id -g 2>/dev/null || echo 0)"

  # Best-effort fixups first (don’t error if chown/chmod fail)
  chown "$cur_uid:$cur_gid" "$dir" 2>/dev/null || true
  chmod 0700 "$dir" 2>/dev/null || true

  # Verify using stat (GNU first, then BSD). If stat is unavailable,
  # we can’t verify—assume OK to avoid SC2012 (ls) usage.
  if command -v stat >/dev/null 2>&1; then
    # Mode: GNU: %a ; BSD: %Lp
    mode="$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir" 2>/dev/null || echo '')"
    # Owner uid: GNU: %u ; BSD: %u
    uid="$(stat -c '%u' "$dir" 2>/dev/null || stat -f '%u' "$dir" 2>/dev/null || echo '')"

    [ "$mode" = "700" ] && [ "$uid" = "$cur_uid" ] && return 0
    return 1
  fi

  # No stat available: directory exists and we attempted to fix perms/owner.
  # Treat as success so clients can try; avoids SC2012 warnings.
  return 0
}

# Quick Wayland handshake check.
# Prefers `wayland-info` with a short timeout; otherwise validates socket presence.
# Also enforces/fixes XDG_RUNTIME_DIR permissions so clients won’t reject it.
wayland_connection_ok() {
    sock=""
 
    # Sanity-check the socket path first.
    if [ -z "$XDG_RUNTIME_DIR" ] || [ -z "$WAYLAND_DISPLAY" ]; then
        log_warn "wayland_connection_ok: XDG_RUNTIME_DIR or WAYLAND_DISPLAY not set"
    else
        sock="$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
        if [ ! -S "$sock" ]; then
            log_warn "wayland_connection_ok: no Wayland socket at $sock"
            return 1
        fi
        log_info "wayland_connection_ok: using socket $sock"
    fi
 
    if command -v wayland-info >/dev/null 2>&1; then
        log_info "Probing Wayland with: wayland-info"
        wayland-info >/dev/null 2>&1
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        # Accept common “killed by timeout/signal” cases as OK (best-effort probe)
        [ "$rc" -eq 143 ] && return 0
        [ "$rc" -eq 124 ] && return 0
        return 1
    fi
 
    if command -v weston-info >/dev/null 2>&1; then
        log_info "Probing Wayland with: weston-info"
        weston-info >/dev/null 2>&1
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        [ "$rc" -eq 143 ] && return 0
        [ "$rc" -eq 124 ] && return 0
        return 1
    fi
 
    if command -v weston-simple-egl >/dev/null 2>&1; then
        log_info "Probing Wayland by briefly starting weston-simple-egl"
        (
            weston-simple-egl >/dev/null 2>&1 &
            echo "$!" >"/tmp/.wsegl.$$"
        )
        pid="$(cat "/tmp/.wsegl.$$" 2>/dev/null || echo '')"
        rm -f "/tmp/.wsegl.$$" 2>/dev/null || true
 
        i=0
        while [ "$i" -lt 2 ]; do
            sleep 1
            i=$((i + 1))
        done
 
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
        fi
        # If it started at all, consider the connection OK (best effort).
        return 0
    fi
 
    # Last resort: trust socket existence alone.
    if [ -n "$sock" ] && [ -S "$sock" ]; then
        log_info "No probe tools present; accepting socket existence as OK."
        return 0
    fi
 
    return 1
}
# Very verbose snapshot for debugging (processes, sockets, env, perms).
wayland_debug_snapshot() {
    label="$1"
    [ -n "$label" ] || label="snapshot"
    log_info "----- Wayland/Weston debug snapshot: $label -----"
 
    # Processes
    wpids="$(weston_pids)"
    if [ -n "$wpids" ]; then
        log_info "weston PIDs: $wpids"
        for p in $wpids; do
            if command -v ps >/dev/null 2>&1; then
                ps -o pid,user,group,cmd -p "$p" 2>/dev/null | sed 's/^/[ps] /' || true
            fi
            if [ -r "/proc/$p/cmdline" ]; then
                tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | sed 's/^/[cmdline] /' || true
            fi
        done
    else
        log_info "weston PIDs: (none)"
    fi
 
    # Sockets (meta) — use stat instead of ls (SC2012)
    for s in $(find_wayland_sockets | sort -u); do
        log_info "socket: $s"
        stat -c '[stat] %n -> owner=%U:%G mode=%A size=%s mtime=%y' "$s" 2>/dev/null || true
    done
 
    # Current env
    log_info "Env now: XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-<unset>} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-<unset>}"
    if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
        stat -c '[stat] %n -> owner=%U:%G mode=%A size=%s mtime=%y' "$XDG_RUNTIME_DIR" 2>/dev/null || true
    fi
 
    log_info "Suggested export (current env):"
    log_info "  export XDG_RUNTIME_DIR='${XDG_RUNTIME_DIR:-}'"
    log_info "  export WAYLAND_DISPLAY='${WAYLAND_DISPLAY:-}'"
 
    log_info "----- End snapshot: $label -----"
}

# Print concise metadata for a path (portable).
# Prefers stat(1) (GNU or BSD); falls back to ls(1) only if needed.
# Usage: print_path_meta "/some/path"
print_path_meta() {
  p=$1
  if [ -z "$p" ]; then
    return 1
  fi
  # GNU stat
  if stat -c '%A %U %G %a %n' "$p" >/dev/null 2>&1; then
    stat -c '%A %U %G %a %n' "$p"
    return 0
  fi
  # BSD/Mac stat
  if stat -f '%Sp %Su %Sg %OLp %N' "$p" >/dev/null 2>&1; then
    stat -f '%Sp %Su %Sg %OLp %N' "$p"
    return 0
  fi
  # shellcheck disable=SC2012
  ls -ld -- "$p" 2>/dev/null
}

###############################################################################
# DRM / Display helpers (portable, minimal-build friendly)
###############################################################################
# Best-effort: return current mode for a DRM connector using debugfs state.
# Input : full connector name like "card0-HDMI-A-1"
# Output: "1920x1080@60.00" (or "1920x1080@60") or "-" if unknown/unavailable
display_connector_cur_mode() {
    full="$1"
    [ -n "$full" ] || { echo "-"; return; }
 
    card="${full%%-*}"    # card0
    con="${full#*-}"      # HDMI-A-1
    idx="${card#card}"    # 0
 
    state="/sys/kernel/debug/dri/${idx}/state"
 
    # debugfs may not be mounted; best-effort mount (ignore failures)
    if [ ! -r "$state" ] && [ -r /proc/mounts ] && command -v mount >/dev/null 2>&1; then
        if ! grep -q " /sys/kernel/debug " /proc/mounts 2>/dev/null; then
            mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
        fi
    fi
 
    [ -r "$state" ] || { echo "-"; return; }
 
    awk -v CON="$con" '
    BEGIN { crtc=""; in_conn=0; in_crtc=0; mode=""; vr=""; active="" }
 
    # Connector block -> capture bound CRTC id
    $0 ~ /^connector/ {
        in_conn=0
        if ($0 ~ CON) in_conn=1
    }
    in_conn && $0 ~ /crtc/ {
        if (match($0, /[0-9]+/, m)) crtc=m[0]
    }
    in_conn && $0 ~ /^$/ { in_conn=0 }
 
    # CRTC block -> capture active + mode + refresh
    crtc != "" && $0 ~ /^crtc/ {
        in_crtc=0
        if ($0 ~ ("crtc " crtc)) in_crtc=1
    }
    in_crtc && $0 ~ /active/ {
        if ($0 ~ /(yes|true|1)/) active="1"
    }
    in_crtc && $0 ~ /mode/ {
        if (match($0, /[0-9]+x[0-9]+/, m)) mode=m[0]
    }
    in_crtc && ($0 ~ /vrefresh/ || $0 ~ /refresh/) {
        if (match($0, /[0-9]+(\.[0-9]+)?/, m)) vr=m[0]
    }
    in_crtc && $0 ~ /^$/ { in_crtc=0 }
 
    END {
        if (crtc == "" || mode == "" || active != "1") { print "-"; exit }
        if (vr != "") print mode "@" vr
        else print mode
    }' "$state" 2>/dev/null || echo "-"
}

# Echo lines: "<name>\t<status>\t<type>\t<modes>\t<first_mode>"
# Example: "card0-HDMI-A-1 connected HDMI-A 9 1920x1080"
display_list_connectors() {
    found=0
    for d in /sys/class/drm/*-*; do
        [ -e "$d" ] || continue
        [ -f "$d/status" ] || continue
        name="$(basename "$d")"
        status="$(tr -d '\r\n' <"$d/status" 2>/dev/null)"
 
        # enabled (best-effort; may not exist on some kernels)
        enabled="unknown"
        if [ -f "$d/enabled" ]; then
            enabled="$(tr -d '\r\n' <"$d/enabled" 2>/dev/null)"
            [ -z "$enabled" ] && enabled="unknown"
        fi
 
        # Derive connector type from name: cardX-<TYPE>-N
        typ="$(printf '%s' "$name" \
            | sed -n 's/^card[0-9]\+-\([A-Za-z0-9+]\+\(-[A-Za-z0-9+]\+\)*\)-[0-9]\+/\1/p')"
        [ -z "$typ" ] && typ="unknown"
 
        # Modes
        modes_file="$d/modes"
        if [ -f "$modes_file" ]; then
            mc="$(wc -l <"$modes_file" 2>/dev/null | tr -d '[:space:]')"
            [ -z "$mc" ] && mc=0
            fm="$(head -n 1 "$modes_file" 2>/dev/null | tr -d '\r\n')"
            [ -z "$fm" ] && fm="<none>"
        else
            mc=0
            fm="<none>"
        fi
 
        # Current mode (best-effort via debugfs helper)
        cur="$(display_connector_cur_mode "$name")"
        [ -z "$cur" ] && cur="-"
 
        # NOTE: 7 columns: name status enabled typ mc fm cur
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$status" "$enabled" "$typ" "$mc" "$fm" "$cur"
        found=1
    done
    [ "$found" -eq 1 ] || return 1
    return 0
}
# Return 0 if any connector is connected; else 1
display_any_attached() {
    for d in /sys/class/drm/*-*; do
        [ -f "$d/status" ] || continue
        st="$(tr -d '\r\n' <"$d/status" 2>/dev/null)"
        if [ "$st" = "connected" ]; then
            return 0
        fi
    done
    return 1
}

# Print one compact human line summarizing connected outputs
display_connected_summary() {
    have=0
    line=""
    # shellcheck disable=SC2039
    while IFS="$(printf '\t')" read -r name status typ mc fm; do
        [ "$status" = "connected" ] || continue
        have=1
        if [ -n "$fm" ]; then
            seg="${name}(${typ},${fm})"
        else
            seg="${name}(${typ})"
        fi
        if [ -z "$line" ]; then line="$seg"; else line="$line, $seg"; fi
    done <<EOF
$(display_list_connectors 2>/dev/null || true)
EOF
    if [ "$have" -eq 1 ]; then
        echo "$line"
        return 0
    fi
    echo "none"
    return 1
}

# Best-effort "primary" guess: first connected with a mode; else first connected; echoes name
display_primary_guess() {
    best=""
    # Prefer one with modes
    # shellcheck disable=SC2039
    while IFS="$(printf '\t')" read -r name status typ mc fm; do
        [ "$status" = "connected" ] || continue
        if [ -n "$fm" ]; then echo "$name"; return 0; fi
        [ -z "$best" ] && best="$name"
    done <<EOF
$(display_list_connectors 2>/dev/null || true)
EOF
    [ -n "$best" ] && { echo "$best"; return 0; }
    return 1
}

# Optional enrichment via weston-info (if available)
# Prints lines: "weston: <output_name> model=<model> make=<make> phys=<WxH>mm"
display_weston_outputs() {
    if ! command -v weston-info >/dev/null 2>&1; then
        return 0
    fi
    # Very light parse; tolerate different locales
    weston-info 2>/dev/null \
    | awk '
        $1=="output" && $2~/^[0-9]+:$/ {out=$2; sub(":","",out)}
        /make:/ {make=$2}
        /model:/ {model=$2}
        /physical size:/ {w=$3; h=$5; sub("mm","",h)}
        /scale:/ {
          if (out!="") {
            printf("weston: %s make=%s model=%s phys=%sx%sm\n", out, make, model, w, h);
            out=""; make=""; model=""; w=""; h="";
          }
        }
    '
    return 0
}

# One-stop debug snapshot
display_debug_snapshot() {
    ctx="$1"
    [ -z "$ctx" ] && ctx="display-snapshot"
    log_info "----- Display snapshot: $ctx -----"
 
    have=0
    while IFS="$(printf '\t')" read -r name status enabled typ mc fm cur; do
        [ -n "$name" ] || continue
        have=1
        [ -z "$fm" ] && fm="<none>"
        [ -z "$cur" ] && cur="-"
        log_info "DRM: ${name} status=${status} enabled=${enabled} type=${typ} modes=${mc} first=${fm} cur=${cur}"
    done <<EOF
$(display_list_connectors 2>/dev/null || true)
EOF
    [ "$have" -eq 1 ] || log_warn "No DRM connectors in /sys/class/drm."
 
    log_info "----- End display snapshot: $ctx -----"
}

# Returns true (0) if interface is administratively and physically up
is_interface_up() {
    iface="$1"
    if [ -f "/sys/class/net/$iface/operstate" ]; then
        [ "$(cat "/sys/class/net/$iface/operstate")" = "up" ]
    elif command -v ip >/dev/null 2>&1; then
        ip link show "$iface" 2>/dev/null | grep -qw "state UP"
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig "$iface" 2>/dev/null | grep -qw "UP"
    else
        return 1
    fi
}

# Returns true (0) if physical link/carrier is detected (cable plugged in)
is_link_up() {
    iface="$1"
    [ -f "/sys/class/net/$iface/carrier" ] && [ "$(cat "/sys/class/net/$iface/carrier")" = "1" ]
}

# Returns true (0) if interface is Ethernet type (type 1 in sysfs)
is_ethernet_interface() {
    iface="$1"
    [ -f "/sys/class/net/$iface/type" ] && [ "$(cat "/sys/class/net/$iface/type")" = "1" ]
}

# Get all Ethernet interfaces (excluding common virtual types)
get_ethernet_interfaces() {
    for path in /sys/class/net/*; do
        iface=$(basename "$path")
        case "$iface" in
            lo|docker*|br-*|veth*|virbr*|tap*|tun*|wl*) continue ;;
        esac
        if is_ethernet_interface "$iface"; then
            echo "$iface"
        fi
    done
}

# Bring up interface with retries (down before up).
bringup_interface() {
    iface="$1"; retries="${2:-3}"; sleep_sec="${3:-2}"; i=0
    while [ $i -lt "$retries" ]; do
        if command -v ip >/dev/null 2>&1; then
            ip link set "$iface" down
            sleep 1
            ip link set "$iface" up
            sleep "$sleep_sec"
            ip link show "$iface" | grep -q "state UP" && return 0
        elif command -v ifconfig >/dev/null 2>&1; then
            ifconfig "$iface" down
            sleep 1
            ifconfig "$iface" up
            sleep "$sleep_sec"
            ifconfig "$iface" | grep -q "UP" && return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# Wait for a valid IPv4 address on the given interface, up to a timeout (default 30s)
wait_for_ip_address() {
    iface="$1"
    timeout="${2:-30}"
    elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        ip_addr=$(get_ip_address "$iface")
        if [ -n "$ip_addr" ]; then
            if echo "$ip_addr" | grep -q '^169\.254'; then
                echo "$ip_addr"
                return 2
            fi
            echo "$ip_addr"
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

# net_interface_admin_state <interface>
# Print up/down from IFF_UP, not carrier or operstate. No network changes.
# Return 1 for unavailable or malformed flags.
net_interface_admin_state() (
    nias_flags=$(cat "/sys/class/net/$1/flags" 2>/dev/null) || return 1
    case "$nias_flags" in
        0x*)
            nias_digits=${nias_flags#0x}
            case "$nias_digits" in
                ''|*[!0-9a-fA-F]*)
                    return 1
                    ;;
            esac
            ;;
        *)
            return 1
            ;;
    esac
    if [ "$((nias_flags & 1))" -eq 1 ]; then
        printf '%s\n' up
    else
        printf '%s\n' down
    fi
)

# net_restore_interface_admin <interface> <up|down>
# Restore the selected interface's original administrative state and verify it.
# Diagnostics go to stderr. Return 1 if restoration is incomplete.
net_restore_interface_admin() (
    nria_iface="$1"
    nria_state="$2"
    case "$nria_state" in
        up|down)
            ;;
        *)
            return 1
            ;;
    esac
    [ "$(net_interface_admin_state "$nria_iface")" = "$nria_state" ] && return 0
    run_with_managed_timeout 5 "$PWD" net-restore ip link set dev "$nria_iface" "$nria_state" >&2 || return 1
    [ "$(net_interface_admin_state "$nria_iface")" = "$nria_state" ]
)

# radio_snapshot_rfkill <type> <file>
# Save index, canonical device identity and soft block state for this radio type.
# Missing optional rfkill sysfs produces an empty snapshot. Return 1 on I/O error.
radio_snapshot_rfkill() (
    rsr_type="$1"
    rsr_file="$2"
    : >"$rsr_file" || return 1
    for rsr_node in /sys/class/rfkill/rfkill*; do
        [ -r "$rsr_node/type" ] || continue
        [ "$(cat "$rsr_node/type")" = "$rsr_type" ] || continue
        rsr_soft=$(cat "$rsr_node/soft") || return 1
        rsr_device=$(readlink -f "$rsr_node/device") || return 1
        case "$rsr_soft" in
            0|1)
                printf '%s|%s|%s|%s\n' "$rsr_node" "$rsr_type" "$rsr_device" "$rsr_soft" >>"$rsr_file" || return 1
                ;;
            *)
                return 1
                ;;
        esac
    done
)

# radio_restore_rfkill <snapshot-file>
# Restore only recorded soft states whose runtime device identity still matches.
# Never changes hard blocks or newly registered radios. Return 1 on mismatch/error.
radio_restore_rfkill() (
    [ -r "$1" ] || return 1
    rrr_failed=0
    while IFS='|' read -r rrr_node rrr_type rrr_device rrr_soft; do
        [ -n "$rrr_node" ] || continue
        if [ "$(cat "$rrr_node/type" 2>/dev/null)" != "$rrr_type" ] ||
           [ "$(readlink -f "$rrr_node/device")" != "$rrr_device" ]; then
            log_fail "Radio identity changed before restoration: $rrr_node" >&2
            rrr_failed=1
            continue
        fi
        if [ "$(cat "$rrr_node/soft" 2>/dev/null)" != "$rrr_soft" ]; then
            printf '%s\n' "$rrr_soft" >"$rrr_node/soft" || rrr_failed=1
        fi
        [ "$(cat "$rrr_node/soft" 2>/dev/null)" = "$rrr_soft" ] || rrr_failed=1
    done <"$1"
    [ "$rrr_failed" -eq 0 ]
)

# Get the IPv4 address for a given interface.
get_ip_address() {
    iface="$1"
    if command -v ip >/dev/null 2>&1; then
        ip -4 -o addr show "$iface" | awk '{print $4}' | cut -d/ -f1 | head -n1
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig "$iface" 2>/dev/null | awk '
            $1 == "inet" {
                sub(/^addr:/, "", $2)
                print $2
                exit
            }
        '
    fi
}

# Run a command with a timeout (in seconds)
run_with_timeout() (
    rwt_seconds="$1"
    shift
    # Legacy callers include sleep-compatible seconds suffixes.
    rwt_seconds=${rwt_seconds%s}
    case "$rwt_seconds" in
        ''|*[!0-9]*|0*)
            return 125
            ;;
    esac
    [ "${#rwt_seconds}" -le 9 ] || return 125
    trap 'managed_timeout_cancel_bounded 2 >&2 || true' 0
    trap 'exit 125' HUP INT TERM
    run_with_managed_timeout "$rwt_seconds" "$PWD" command "$@"
)

# Purpose: Opt-in managed timeout runner with explicit watcher lifecycle cleanup.
#
# Keeps command status, stdin and optional session behavior unchanged.
# Both session and direct-PID cancellation use bounded polling.
#
# Usage:
#   run_with_managed_timeout TIMEOUT_SECS TEMP_DIR LABEL COMMAND [ARG...]
#
# Arguments:
#   TIMEOUT_SECS - positive integer to enable timeout enforcement. Empty, zero,
#                  or non-numeric values run COMMAND directly without a watcher.
#   TEMP_DIR     - directory for temporary watcher PID and timeout marker files;
#                  CWD is used when empty.
#   LABEL        - caller-provided label for temp-file names. Callers should use
#                  a simple filename-safe value.
#   COMMAND...   - command and arguments to execute.
#
# Optional caller-provided hook:
#   MANAGED_TIMEOUT_USE_SESSION=1 requires setsid and terminates the owned
#   session on timeout/completion. Default 0 preserves existing callers.
#   MANAGED_TIMEOUT_PRE_EXEC_HOOK - function/command invoked in the child command
#                                   and watcher before they do work.
#
# State exposed while the command is running, for caller cleanup traps:
#   MANAGED_TIMEOUT_CMD_PID
#   MANAGED_TIMEOUT_WATCHER_PID
#   MANAGED_TIMEOUT_WATCHER_SLEEP_PID
#   MANAGED_TIMEOUT_SLEEP_PID_FILE
#   MANAGED_TIMEOUT_MARKER_FILE
#   MANAGED_TIMEOUT_EXPIRED - 1 only when this invocation reached its deadline
#
# Return:
#   COMMAND status on normal completion; 124 when this helper's watcher expires.
run_with_managed_timeout() {
    # shellcheck disable=SC2034 # Public deadline evidence, distinct from client exit 124.
    MANAGED_TIMEOUT_EXPIRED=0
    mt_timeout_secs="$1"
    mt_temp_dir="$2"
    mt_label="$3"
    shift 3
    mt_command_display="$*"
    mt_use_session=${MANAGED_TIMEOUT_USE_SESSION:-0}
    if [ "$mt_use_session" = 1 ] && ! command -v setsid >/dev/null 2>&1; then
        echo "setsid is required for managed session cleanup" >&2
        return 125
    fi
    mt_pre_exec_hook="${MANAGED_TIMEOUT_PRE_EXEC_HOOK:-}"

    mt_run_pre_exec_hook() {
        [ -n "$mt_pre_exec_hook" ] || return 0
        "$mt_pre_exec_hook"
    }

    MANAGED_TIMEOUT_CMD_PID=""
    MANAGED_TIMEOUT_WATCHER_PID=""
    MANAGED_TIMEOUT_WATCHER_SLEEP_PID=""
    MANAGED_TIMEOUT_SLEEP_PID_FILE=""
    MANAGED_TIMEOUT_MARKER_FILE=""

    case "$mt_timeout_secs" in
        ''|*[!0-9]*|0)
            (
                mt_run_pre_exec_hook
                exec "$@"
            )
            return $?
            ;;
    esac

    [ -n "$mt_temp_dir" ] || mt_temp_dir="$PWD"
    [ -n "$mt_label" ] || mt_label="managed-timeout"

    {
        (
            mt_run_pre_exec_hook
            if [ "$mt_use_session" = 1 ]; then
                exec setsid "$@"
            fi
            mt_command=$(command -v "$1") || exit 127
            case "$mt_command" in
                */*)
                    exec "$@"
                    ;;
                *)
                    "$@"
                    ;;
            esac
        ) <&3 3<&- &
        mt_cmd_pid=$!
    } 3<&0
    # shellcheck disable=SC2034  # Exposed for caller cleanup traps while command is running.
    MANAGED_TIMEOUT_CMD_PID="$mt_cmd_pid"

    mt_sleep_pid_file="$mt_temp_dir/.${mt_label}.timeout-sleep.$$.$mt_cmd_pid"
    mt_timeout_marker_file="$mt_temp_dir/.${mt_label}.timeout-expired.$$.$mt_cmd_pid"
    # shellcheck disable=SC2034  # Exposed for caller cleanup traps while command is running.
    MANAGED_TIMEOUT_SLEEP_PID_FILE="$mt_sleep_pid_file"
    # shellcheck disable=SC2034  # Exposed for caller cleanup traps while command is running.
    MANAGED_TIMEOUT_MARKER_FILE="$mt_timeout_marker_file"

    (
        mt_run_pre_exec_hook
        sleep "$mt_timeout_secs" &
        mt_sleep_pid=$!
        printf '%s\n' "$mt_sleep_pid" >"$mt_sleep_pid_file" 2>/dev/null || true
        trap 'kill "$mt_sleep_pid" >/dev/null 2>&1 || true; wait "$mt_sleep_pid" 2>/dev/null || true; rm -f "$mt_sleep_pid_file" 2>/dev/null || true; exit 0' INT TERM
        wait "$mt_sleep_pid" 2>/dev/null
        mt_sleep_rc=$?
        trap - INT TERM
        rm -f "$mt_sleep_pid_file" 2>/dev/null || true
        if [ "$mt_sleep_rc" -eq 0 ]; then
            printf 'timeout after %ss: %s\n' "$mt_timeout_secs" "$mt_command_display" >"$mt_timeout_marker_file" 2>/dev/null || true
            echo "[TIMEOUT] command exceeded ${mt_timeout_secs}s: $mt_command_display" >&2
            if [ "$mt_use_session" = 1 ]; then
                kill -s TERM -- "-$mt_cmd_pid" >/dev/null 2>&1 || true
                sleep 2
                kill -s KILL -- "-$mt_cmd_pid" >/dev/null 2>&1 || true
            else
                kill "$mt_cmd_pid" >/dev/null 2>&1 || true
                sleep 2
                kill -KILL "$mt_cmd_pid" >/dev/null 2>&1 || true
            fi
        fi
    ) &
    mt_watcher_pid=$!
    # shellcheck disable=SC2034  # Exposed for caller cleanup traps while command is running.
    MANAGED_TIMEOUT_WATCHER_PID="$mt_watcher_pid"

    mt_status=0
    while bounded_timeout_pid_running "$mt_cmd_pid"; do
        if [ -r "$mt_timeout_marker_file" ]; then
            MANAGED_TIMEOUT_EXPIRED=1
            mt_status=124
            break
        fi
        if ! bounded_timeout_pid_running "$mt_watcher_pid"; then
            echo "[ERROR] timeout watcher exited before the owned command" >&2
            mt_status=125
            break
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    if ! bounded_timeout_pid_running "$mt_cmd_pid"; then
        wait "$mt_cmd_pid" 2>/dev/null
        mt_command_status=$?
        if [ "$mt_status" -eq 0 ]; then
            mt_status=$mt_command_status
        fi
    fi
    if [ -r "$mt_timeout_marker_file" ]; then
        # shellcheck disable=SC2034 # Must survive marker removal during cleanup.
        MANAGED_TIMEOUT_EXPIRED=1
        mt_status=124
    fi
    if ! managed_timeout_cancel_bounded 2; then
        echo "[ERROR] owned command session remains active after cleanup" >&2
        if [ "$mt_status" -eq 0 ]; then
            mt_status=125
        fi
    fi
    return "$mt_status"
}

# managed_timeout_cancel_bounded [grace_secs]
#
# Bounded TERM→KILL cancellation for a run_with_managed_timeout child.
# Safe to call from a signal trap even when the watcher has already been
# killed by a process-group signal.
#
# Improvements over a plain kill+wait:
#   - grace_secs is validated as a positive integer (default: 5)
#   - The watcher's sleep subprocess is stopped first via MANAGED_TIMEOUT_*
#     state so it cannot race and send SIGKILL after we have already handled
#     the command
#   - Both the watcher and the command use bounded poll loops after SIGTERM
#     and after SIGKILL, because even SIGKILL can be delayed for tasks
#     blocked in kernel I/O
#   - All PID and file state is cleared after cleanup so repeated trap
#     invocations cannot act on stale values
#   - MANAGED_TIMEOUT_USE_SESSION=1 cancels the private command group and
#     retains its leader PID while any active group member survives
#
# Arguments:
#   grace_secs  positive integer seconds to wait after SIGTERM before
#               escalating to SIGKILL (default: 5)
managed_timeout_cancel_bounded() {
    mtcb_grace="${1:-5}"
    case "$mtcb_grace" in
        ''|*[!0-9]*|0) mtcb_grace=5 ;;
    esac

    mtcb_cmd_pid="${MANAGED_TIMEOUT_CMD_PID:-}"
    mtcb_watcher_pid="${MANAGED_TIMEOUT_WATCHER_PID:-}"
    mtcb_sleep_pid="${MANAGED_TIMEOUT_WATCHER_SLEEP_PID:-}"
    mtcb_sleep_pid_file="${MANAGED_TIMEOUT_SLEEP_PID_FILE:-}"
    mtcb_marker_file="${MANAGED_TIMEOUT_MARKER_FILE:-}"
    mtcb_use_session="${MANAGED_TIMEOUT_USE_SESSION:-0}"
    mtcb_cmd_target="$mtcb_cmd_pid"
    if [ "$mtcb_use_session" = 1 ] && [ -n "$mtcb_cmd_pid" ]; then
        mtcb_cmd_target="-$mtcb_cmd_pid"
    fi

    # Stop the watcher's sleep subprocess first so it cannot race and send
    # SIGKILL to the command after we have already handled it.
    if [ -z "$mtcb_sleep_pid" ] && [ -n "$mtcb_sleep_pid_file" ] && [ -r "$mtcb_sleep_pid_file" ]; then
        mtcb_sleep_pid="$(cat "$mtcb_sleep_pid_file" 2>/dev/null || true)"
    fi
    if [ -n "$mtcb_sleep_pid" ]; then
        kill "$mtcb_sleep_pid" 2>/dev/null || true
    fi

    # Kill the watcher with a bounded wait.
    if [ -n "$mtcb_watcher_pid" ]; then
        kill "$mtcb_watcher_pid" 2>/dev/null || true
        mtcb_i=0
        while [ "$mtcb_i" -lt "$mtcb_grace" ] && kill -0 "$mtcb_watcher_pid" 2>/dev/null; do
            sleep 1; mtcb_i=$((mtcb_i + 1))
        done
        kill -KILL "$mtcb_watcher_pid" 2>/dev/null || true
        mtcb_i=0
        while [ "$mtcb_i" -lt 3 ] && kill -0 "$mtcb_watcher_pid" 2>/dev/null; do
            sleep 1; mtcb_i=$((mtcb_i + 1))
        done
        # Only reap if the process has already exited; an unconditional wait
        # can block indefinitely when the child is stuck in kernel I/O.
        if ! kill -0 "$mtcb_watcher_pid" 2>/dev/null; then
            wait "$mtcb_watcher_pid" 2>/dev/null || true
        fi
    fi

    # Kill the command with a bounded wait after both SIGTERM and SIGKILL.
    if [ -n "$mtcb_cmd_pid" ]; then
        kill -s TERM -- "$mtcb_cmd_target" 2>/dev/null || true
        mtcb_i=0
        while [ "$mtcb_i" -lt "$mtcb_grace" ] && bounded_timeout_pid_running "$mtcb_cmd_pid" "$mtcb_use_session"; do
            sleep 1
            mtcb_i=$((mtcb_i + 1))
        done
        kill -s KILL -- "$mtcb_cmd_target" 2>/dev/null || true
        # Bound the wait after SIGKILL: tasks in kernel I/O can still delay exit.
        mtcb_i=0
        while [ "$mtcb_i" -lt 3 ] && bounded_timeout_pid_running "$mtcb_cmd_pid" "$mtcb_use_session"; do
            sleep 1
            mtcb_i=$((mtcb_i + 1))
        done
        # Only reap if the process has already exited; an unconditional wait
        # can block indefinitely when the child is stuck in kernel I/O.
        if ! bounded_timeout_pid_running "$mtcb_cmd_pid"; then
            wait "$mtcb_cmd_pid" 2>/dev/null || true
        fi
    fi

    # Remove temp files left by the watcher.
    if [ -n "$mtcb_sleep_pid_file" ]; then
        rm -f "$mtcb_sleep_pid_file" 2>/dev/null || true
    fi
    if [ -n "$mtcb_marker_file" ]; then
        rm -f "$mtcb_marker_file" 2>/dev/null || true
    fi

    # Always clear the one-shot sleep/file state.
    MANAGED_TIMEOUT_WATCHER_SLEEP_PID=""
    MANAGED_TIMEOUT_SLEEP_PID_FILE=""
    MANAGED_TIMEOUT_MARKER_FILE=""

    # Determine cleanup status and selectively clear PID globals.
    # Retain any surviving PID in its global so that a subsequent invocation
    # (e.g. the EXIT trap running after a signal trap) detects it and does not
    # treat DRM ownership as released.
    mtcb_rc=0
    if [ -n "$mtcb_cmd_pid" ] && bounded_timeout_pid_running "$mtcb_cmd_pid" "$mtcb_use_session"; then
        mtcb_rc=1
    else
        MANAGED_TIMEOUT_CMD_PID=""
    fi
    if [ -n "$mtcb_watcher_pid" ] && kill -0 "$mtcb_watcher_pid" 2>/dev/null; then
        mtcb_rc=1
    else
        MANAGED_TIMEOUT_WATCHER_PID=""
    fi

    return "$mtcb_rc"
}

# bounded_timeout_pid_running PID [group]
# Check an owned child, or its private process group when group=1.
# Exited Linux zombies are ready to reap and do not retain active ownership.
bounded_timeout_pid_running() {
    if [ "${2:-0}" = 1 ]; then
        local btp_stat btp_line btp_tail btp_state btp_group btp_group_found=0
        case "$1" in
            ''|*[!0-9]*|0|1)
                return 1
                ;;
        esac
        kill -s 0 -- "-$1" 2>/dev/null || return 1
        for btp_stat in /proc/[0-9]*/stat; do
            [ -r "$btp_stat" ] || continue
            IFS= read -r btp_line <"$btp_stat" || continue
            # comm can contain spaces and parentheses, parse after its last ).
            btp_tail=${btp_line##*) }
            btp_state=${btp_tail%% *}
            btp_tail=${btp_tail#* }
            btp_tail=${btp_tail#* }
            btp_group=${btp_tail%% *}
            if [ "$btp_group" = "$1" ]; then
                btp_group_found=1
                case "$btp_state" in
                    Z|X)
                        continue
                        ;;
                    *)
                        return 0
                        ;;
                esac
            fi
        done
        if [ "$btp_group_found" = 0 ]; then
            # A signallable group with unreadable procfs is still owned.
            kill -s 0 -- "-$1" 2>/dev/null
            return $?
        fi
        return 1
    fi
    kill -0 "$1" 2>/dev/null || return 1
    # Read the state in a child process. A bash read loop that stops early
    # leaves the rest of the file in the read builtin's buffer when the
    # process exits meanwhile and the buffer cannot be seeked back, and the
    # next read builtin in this shell, from any file, returns that leftover.
    btp_status=$(sed -n 's/^State:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null)
    case "$btp_status" in
        Z*|X*)
            return 1
            ;;
    esac
    return 0
}

# bounded_timeout_cancel
# Stop only the child owned by run_with_bounded_timeout, TERM then KILL.
# Allow two seconds per signal. Never wait for a still-running child.
# Return 1 and retain BOUNDED_TIMEOUT_PID if the child survives cleanup.
bounded_timeout_cancel() {
    [ -n "${BOUNDED_TIMEOUT_PID:-}" ] || return 0
    for btc_signal in TERM KILL; do
        if bounded_timeout_pid_running "$BOUNDED_TIMEOUT_PID"; then
            kill -"$btc_signal" "$BOUNDED_TIMEOUT_PID" 2>/dev/null || true
        fi
        btc_waited=0
        while bounded_timeout_pid_running "$BOUNDED_TIMEOUT_PID" &&
              [ "$btc_waited" -lt 2 ]; do
            sleep 1
            btc_waited=$((btc_waited + 1))
        done
        if ! bounded_timeout_pid_running "$BOUNDED_TIMEOUT_PID"; then
            wait "$BOUNDED_TIMEOUT_PID" 2>/dev/null || true
            BOUNDED_TIMEOUT_PID=""
            return 0
        fi
    done
    printf '[ERROR] child pid=%s survived TERM/KILL, inspect its kernel wait state before restoring services\n' \
        "$BOUNDED_TIMEOUT_PID" >&2
    return 1
}

# run_with_bounded_timeout SECONDS COMMAND [ARG...]
# Opt-in deadline for a single executable, without an unbounded wait after KILL.
# Preserve stdin and the process group. The command must not daemonize or spawn
# workers requiring group cleanup. Call directly, not in command substitution.
# Callers must invoke bounded_timeout_cancel from their exit/signal cleanup
# before restoring resources. Existing managed-timeout consumers are unchanged.
# Return command status, 124 on expiry, or 125 on invalid input/cleanup failure.
# BOUNDED_TIMEOUT_PID remains set when cleanup fails. Poll at one-second intervals,
# or every BOUNDED_TIMEOUT_POLL_INTERVAL seconds when it is set to a fraction
# from 0.001 to 0.999 (for example 0.02), so that a short command in a loop
# is not held for a whole second. Any other value, a sleep without fractional
# support or a deadline over 999999 s keeps one-second polls. The deadline
# counts polls, so time spent between them only extends it.
# BOUNDED_TIMEOUT_EXPIRED distinguishes our deadline from a command exiting 124.
run_with_bounded_timeout() {
    BOUNDED_TIMEOUT_EXPIRED=0
    rbt_seconds="${1:-}"
    case "$rbt_seconds" in
        ''|*[!0-9]*|0*)
            return 125
            ;;
    esac
    [ "${#rbt_seconds}" -le 9 ] || return 125
    shift
    [ "$#" -gt 0 ] || return 125
    # Do not lose ownership of a previous child that could not be stopped.
    [ -z "${BOUNDED_TIMEOUT_PID:-}" ] || return 125
    rbt_sleep=1
    rbt_polls=$rbt_seconds
    case "${BOUNDED_TIMEOUT_POLL_INTERVAL:-}" in
        0.[0-9]|0.[0-9][0-9]|0.[0-9][0-9][0-9])
            rbt_ms=${BOUNDED_TIMEOUT_POLL_INTERVAL#0.}
            while [ "${#rbt_ms}" -lt 3 ]; do
                rbt_ms="${rbt_ms}0"
            done
            # The leading 1 keeps "020" from being read as octal.
            rbt_ms=$((1$rbt_ms - 1000))
            if [ -z "${rbt_fraction_ok:-}" ]; then
                # BusyBox without FEATURE_FLOAT_SLEEP rejects a fraction.
                rbt_fraction_ok=0
                sleep 0.001 2>/dev/null && rbt_fraction_ok=1
            fi
            if [ "$rbt_ms" -gt 0 ] && [ "$rbt_fraction_ok" = 1 ] &&
               [ "${#rbt_seconds}" -le 6 ]; then
                rbt_sleep=$BOUNDED_TIMEOUT_POLL_INTERVAL
                rbt_polls=$(((rbt_seconds * 1000 + rbt_ms - 1) / rbt_ms))
            fi
            ;;
    esac
    # POSIX asynchronous lists may replace stdin with /dev/null before applying
    # child redirections. Save it in the parent, then restore the caller's fd 3.
    {
        "$@" <&3 3<&- &
        BOUNDED_TIMEOUT_PID=$!
    } 3<&0
    rbt_elapsed=0
    while bounded_timeout_pid_running "$BOUNDED_TIMEOUT_PID"; do
        if [ "$rbt_elapsed" -ge "$rbt_polls" ]; then
            # shellcheck disable=SC2034  # Public result consumed by the caller.
            BOUNDED_TIMEOUT_EXPIRED=1
            printf '[TIMEOUT] command exceeded %ss, pid=%s: %s\n' \
                "$rbt_seconds" "$BOUNDED_TIMEOUT_PID" "$*" >&2
            if [ -n "${BOUNDED_TIMEOUT_DIAGNOSTIC_FILE:-}" ]; then
                if ! bounded_timeout_capture_process_state \
                    "$BOUNDED_TIMEOUT_PID" \
                    "$BOUNDED_TIMEOUT_DIAGNOSTIC_FILE"; then
                    printf '[WARN] process state capture incomplete, artifact=%s\n' \
                        "$BOUNDED_TIMEOUT_DIAGNOSTIC_FILE" >&2
                fi
            fi
            bounded_timeout_cancel || return 125
            return 124
        fi
        sleep "$rbt_sleep"
        rbt_elapsed=$((rbt_elapsed + 1))
    done
    wait "$BOUNDED_TIMEOUT_PID"
    rbt_status=$?
    BOUNDED_TIMEOUT_PID=""
    return "$rbt_status"
}

# bounded_timeout_capture_process_state PID FILE
# Retain Linux process status, wait state, syscall, stack, mappings and fdinfo.
# The single awk reader has a two-second deadline plus bounded cancellation.
# Stdout: none. Return 0 for a completed snapshot, 1 for unavailable evidence.
# Side effects: replace FILE. Capture cannot overwrite the caller's PID state.
bounded_timeout_capture_process_state() {
    [ "$#" -eq 2 ] || return 1
    btps_pid="$1"
    btps_file="$2"
    case "$btps_pid" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac
    printf 'Process state before termination, pid=%s\n' "$btps_pid" \
        >"$btps_file" || return 1
    if ! command -v awk >/dev/null 2>&1; then
        printf 'Process reader unavailable, awk is not installed\n' >>"$btps_file"
        return 1
    fi

    set --
    for btps_path in \
        /proc/version \
        /etc/os-release \
        "/proc/$btps_pid/status" \
        "/proc/$btps_pid/stat" \
        "/proc/$btps_pid/wchan" \
        "/proc/$btps_pid/syscall" \
        "/proc/$btps_pid/stack" \
        "/proc/$btps_pid/maps" \
        /proc/"$btps_pid"/fdinfo/*; do
        if [ -r "$btps_path" ]; then
            set -- "$@" "$btps_path"
        else
            printf 'Process evidence unavailable: %s\n' "$btps_path" >>"$btps_file"
        fi
    done
    if [ "$#" -eq 0 ]; then
        printf 'Process may have exited before capture, or procfs is unavailable\n' \
            >>"$btps_file"
        return 1
    fi

    (
        # Isolate ownership and disable capture recursion for the reader.
        # shellcheck disable=SC2030 # This diagnostic-reader subshell intentionally clears only its private timeout PID.
        BOUNDED_TIMEOUT_PID=""
        # shellcheck disable=SC2030  # Reader isolation is intentional, parent state must survive.
        BOUNDED_TIMEOUT_DIAGNOSTIC_FILE=""
        run_with_bounded_timeout 2 awk '
            BEGIN {
                for (entry = 1; entry < ARGC; entry++) {
                    path = ARGV[entry]
                    printf "\n--- %s ---\n", path
                    lines = 0
                    while ((status = (getline line < path)) > 0) {
                        lines++
                        if (lines > 160) {
                            print "Remaining lines omitted"
                            break
                        }
                        print line
                    }
                    if (status < 0) {
                        print "Process evidence unavailable or access restricted"
                    }
                    close(path)
                }
                exit 0
            }
        ' "$@"
        btps_reader_rc=$?
        if [ -n "${BOUNDED_TIMEOUT_PID:-}" ]; then
            printf 'Diagnostic reader still present after cancellation, pid=%s\n' \
                "$BOUNDED_TIMEOUT_PID" >&2
        fi
        exit "$btps_reader_rc"
    ) >>"$btps_file" 2>&1
    btps_capture_rc=$?
    printf '[INFO] pre-termination process state retained in %s\n' "$btps_file" >&2
    [ "$btps_capture_rc" -eq 0 ]
}

# run_with_bounded_timeout_capture SECONDS FILE COMMAND [ARG...]
# Opt into a bounded process snapshot before the owned command is terminated.
# Stdout: command output. Returns the same status as run_with_bounded_timeout.
# Side effects: reset FILE and retain timeout evidence there. Unavailable
# diagnostics do not change execution status. Existing caller state is restored.
run_with_bounded_timeout_capture() {
    [ "$#" -ge 3 ] || return 125
    rbtc_seconds="$1"
    rbtc_file="$2"
    [ -n "$rbtc_file" ] || return 125
    shift 2
    # shellcheck disable=SC2031  # Reader subshell must not change this caller state.
    rbtc_previous_file="${BOUNDED_TIMEOUT_DIAGNOSTIC_FILE:-}"
    BOUNDED_TIMEOUT_DIAGNOSTIC_FILE="$rbtc_file"
    if ! printf '%s' "" >"$rbtc_file"; then
        printf '[WARN] process diagnostic file unavailable: %s\n' "$rbtc_file" >&2
        BOUNDED_TIMEOUT_DIAGNOSTIC_FILE=""
    fi
    run_with_bounded_timeout "$rbtc_seconds" "$@"
    rbtc_status=$?
    BOUNDED_TIMEOUT_DIAGNOSTIC_FILE="$rbtc_previous_file"
    return "$rbtc_status"
}

# bounded_timeout_log_wait_state LABEL FILE
# Replay where a timed out command was waiting, from the process state retained
# in FILE by run_with_bounded_timeout_capture(): its State line, wchan, syscall
# and kernel stack, e.g. to name the driver blocking a sysfs write in a console
# log. The lines are kept in FILE.wait and replayed with LAVA records escaped.
# Returns: 0. A missing or empty FILE replays nothing.
bounded_timeout_log_wait_state() {
    btlws_label="$1"
    btlws_file="$2"

    [ -s "$btlws_file" ] || return 0
    awk '
        /^--- / {
            keep = ($0 ~ /\/(wchan|syscall|stack) ---$/)
            if (keep) {
                print
            }
            next
        }
        keep || /^State:/ {
            print
        }
    ' "$btlws_file" >"$btlws_file.wait" 2>/dev/null || return 0
    log_file_with_label_escaped "$btlws_label" "$btlws_file.wait" 80
}

# Purpose: Run a command with a timeout and capture stdout and stderr.
# Arguments:
#   $1 - Timeout in seconds.
#   $2 - Destination log-file path.
#   $3... - Command and arguments to execute.
# Side effects:
#   Creates or replaces the destination log with command stdout and stderr.
# Returns:
#   The command status returned by run_with_timeout(), including a nonzero
#   status when the command fails or is terminated after the timeout.
run_with_timeout_log() {
    rwtl_timeout="$1"
    rwtl_log_file="$2"
    shift 2

    run_with_timeout "$rwtl_timeout" "$@" > "$rwtl_log_file" 2>&1
}

# Purpose: Replay a bounded number of lines from a file through the common
# information logger.
# Arguments:
#   $1 - Label prepended to each logged line.
#   $2 - Log-file path to replay.
#   $3 - Optional maximum lines. Empty or zero preserves the historical full
#        replay behavior.
# Output:
#   Sends each readable input line through log_info().
# Returns:
#   0 after replaying the file. An unreadable file is treated as empty.
log_file_with_label() {
    lfwl_label="$1"
    lfwl_file="$2"
    lfwl_max_lines="${3:-0}"
    lfwl_total=0
    lfwl_emitted=0

    [ -r "$lfwl_file" ] || return 0
    case "$lfwl_max_lines" in
        ''|*[!0-9]*)
            lfwl_max_lines=0
            ;;
    esac

    lfwl_total=$(wc -l <"$lfwl_file" 2>/dev/null | tr -d '[:space:]')
    case "$lfwl_total" in
        ''|*[!0-9]*)
            lfwl_total=0
            ;;
    esac

    while IFS= read -r lfwl_line || [ -n "$lfwl_line" ]; do
        if [ "$lfwl_max_lines" -gt 0 ] &&
           [ "$lfwl_emitted" -ge "$lfwl_max_lines" ]; then
            break
        fi
        log_info "[$lfwl_label] $lfwl_line"
        lfwl_emitted=$((lfwl_emitted + 1))
    done < "$lfwl_file"

    if [ "$lfwl_max_lines" -gt 0 ] &&
       [ "$lfwl_total" -gt "$lfwl_emitted" ]; then
        log_info "[$lfwl_label] omitted=$((lfwl_total - lfwl_emitted)) total=$lfwl_total artifact=$lfwl_file"
    fi

    return 0
}

# log_file_tail_with_label <label> <file> <max-lines>
# Replay the last <max-lines> lines of <file> through log_info() like
# log_file_with_label(), for captured stderr whose final lines name the
# error. A note with the omitted count comes first when lines are left out.
# Returns 0; an unreadable file is treated as empty.
# shellcheck disable=SC2317
log_file_tail_with_label() {
    [ -r "$2" ] || return 0
    lftwl_max="$3"
    case "$lftwl_max" in
        ''|*[!0-9]*|0) log_file_with_label "$1" "$2"; return 0 ;;
    esac
    lftwl_total=$(awk 'END { print NR }' "$2" 2>/dev/null)
    case "$lftwl_total" in ''|*[!0-9]*) lftwl_total=0 ;; esac
    if [ "$lftwl_total" -gt "$lftwl_max" ]; then
        log_info "[$1] omitted=$((lftwl_total - lftwl_max)) first lines of total=$lftwl_total artifact=$2"
    fi
    tail -n "$lftwl_max" "$2" 2>/dev/null | while IFS= read -r lftwl_line || [ -n "$lftwl_line" ]; do
        log_info "[$1] $lftwl_line"
    done
    return 0
}

# log_file_with_label_escaped LABEL FILE [MAX_LINES]
# Replay a file like log_file_with_label(), for captured output such as kernel
# logs or test tool output. LAVA acts on its protocol records, e.g.
# <LAVA_SIGNAL_TESTCASE ...>, anywhere in the console output, so a space is
# inserted after the "<" of every "<LAVA_" in the replayed lines, and a
# captured record is not acted on again. FILE itself is left unchanged.
# Returns: 0 after replaying the file. An unreadable file is treated as empty.
log_file_with_label_escaped() {
    lfwle_label="$1"
    lfwle_file="$2"
    lfwle_max_lines="${3:-0}"

    [ -r "$lfwle_file" ] || return 0
    case "$lfwle_max_lines" in
        ''|*[!0-9]*)
            lfwle_max_lines=0
            ;;
    esac

    lfwle_total=$(awk 'END { print NR }' "$lfwle_file" 2>/dev/null)
    case "$lfwle_total" in
        ''|*[!0-9]*)
            lfwle_total=0
            ;;
    esac

    awk -v max="$lfwle_max_lines" '
        max > 0 && NR > max {
            exit
        }
        {
            gsub(/<LAVA_/, "< LAVA_")
            print
        }
    ' "$lfwle_file" 2>/dev/null | while IFS= read -r lfwle_line; do
        log_info "[$lfwle_label] $lfwle_line"
    done

    if [ "$lfwle_max_lines" -gt 0 ] &&
       [ "$lfwle_total" -gt "$lfwle_max_lines" ]; then
        log_info "[$lfwle_label] omitted=$((lfwle_total - lfwle_max_lines)) total=$lfwle_total artifact=$lfwle_file"
    fi

    return 0
}

# shell_quote_argv <arg>...
# Print the arguments as one command line that a POSIX shell reads back as the
# same argv: an argument made only of safe characters is printed as is, any
# other one (empty, whitespace, quotes, glob, #, ~ or $) in single quotes with
# each embedded quote written as '\''. Use it to print a launch before it runs.
shell_quote_argv() {
    sqa_line=""
    for sqa_arg in "$@"; do
        case "$sqa_arg" in
            ''|*[!A-Za-z0-9_./:=,+@%-]*)
                sqa_arg="'$(printf '%s' "$sqa_arg" | sed "s/'/'\\\\''/g")'"
                ;;
        esac
        sqa_line="$sqa_line${sqa_line:+ }$sqa_arg"
    done
    printf '%s\n' "$sqa_line"
}

# Only apply a timeout if TIMEOUT is set; prefer `timeout`; avoid functestlib here
runWithTimeoutIfSet() {
  # Normalize TIMEOUT: treat empty or non-numeric as 0
  t="${TIMEOUT:-}"
  case "$t" in
    ''|*[!0-9]*)
      t=0
      ;;
  esac
 
  if [ "$t" -gt 0 ] && command -v run_with_timeout >/dev/null 2>&1; then
    # Correct signature: run_with_timeout <seconds> <cmd> [args...]
    run_with_timeout "$t" "$@"
  else
    # No timeout -> run command directly
    "$@"
  fi
}

# DHCP client logic (dhclient and udhcpc with timeouts)
run_dhcp_client() {
    iface="$1"
    timeout="${2:-10}"
    ip_addr=""
    log_info "Attempting DHCP on $iface (timeout ${timeout}s)..."
    if command -v dhclient >/dev/null 2>&1; then
        log_info "Trying dhclient for $iface"
        run_with_timeout "$timeout" dhclient "$iface"
        ip_addr=$(wait_for_ip_address "$iface" 5)
        if [ -n "$ip_addr" ]; then
            echo "$ip_addr"
            return 0
        fi
    fi
    if command -v udhcpc >/dev/null 2>&1; then
        log_info "Trying udhcpc for $iface"
        run_with_timeout "$timeout" udhcpc -i "$iface" -T 3 -t 3
        ip_addr=$(wait_for_ip_address "$iface" 5)
        if [ -n "$ip_addr" ]; then
            echo "$ip_addr"
            return 0
        fi
    fi
    log_warn "DHCP failed for $iface"
    return 1
}

# Safely run DHCP client without disrupting existing config
try_dhcp_client_safe() {
    iface=$1
    timeout=${2:-10}
 
    [ -n "$iface" ] || return 1
 
    # Debug breadcrumb: track which path we took
    dhcp_path="unknown"
    dhcp_note=""
 
    # Ensure interface is up (best-effort)
    ip link set "$iface" up >/dev/null 2>&1 || true
 
    # If link is down/no cable, don't try DHCP
    if command -v is_link_up >/dev/null 2>&1; then
        if ! is_link_up "$iface"; then
            log_warn "$iface link is down; skipping DHCP"
            return 1
        fi
    elif command -v ethIsLinkUp >/dev/null 2>&1; then
        if ! ethIsLinkUp "$iface"; then
            log_warn "$iface link is down; skipping DHCP"
            return 1
        fi
    fi
 
    current_ip=$(get_ip_address "$iface")
    if [ -n "$current_ip" ] && ! echo "$current_ip" | grep -q '^169\.254'; then
        dhcp_path="skip_existing_ip"
        log_info "$iface DHCP path: ${dhcp_path} (ip=${current_ip})"
        log_info "$iface already has valid IP: $current_ip. Skipping DHCP."
        return 0
    fi
 
    # If NetworkManager/systemd-networkd is active, avoid fighting it:
    # just wait for IP to appear.
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet NetworkManager 2>/dev/null \
           || systemctl is-active --quiet systemd-networkd 2>/dev/null; then
            dhcp_path="systemd_nm_wait"
            log_info "$iface DHCP path: ${dhcp_path} (timeout=${timeout}s)"
            log_info "Network manager detected; waiting up to ${timeout}s for IP on $iface..."
            i=0
            while [ "$i" -lt "$timeout" ]; do
                current_ip=$(get_ip_address "$iface")
                if [ -n "$current_ip" ] && ! echo "$current_ip" | grep -q '^169\.254'; then
                    log_info "$iface obtained IP via network manager: $current_ip"
                    log_info "$iface DHCP path: ${dhcp_path} success (ip=${current_ip})"
                    return 0
                fi
                i=$((i + 1))
                sleep 1
            done
            log_warn "$iface did not obtain a valid IP within ${timeout}s"
            log_warn "$iface DHCP path: ${dhcp_path} failed (no valid IP within ${timeout}s)"
            return 1
        fi
    fi
 
    # Minimal/kernel-only builds might not have udhcpc. Try other clients first if needed.
    if ! command -v udhcpc >/dev/null 2>&1; then
        log_warn "udhcpc not found (kernel/minimal build). Trying fallback DHCP clients..."
        dhcp_path="fallback_clients"
        log_info "$iface DHCP path: ${dhcp_path} (trying dhclient/dhcpcd)"
 
        if command -v dhclient >/dev/null 2>&1; then
            dhcp_note="dhclient"
            log_info "$iface DHCP path: ${dhcp_path}/${dhcp_note} (timeout=${timeout}s)"
            # Best-effort: try bounded dhclient
            if command -v run_with_timeout >/dev/null 2>&1; then
                run_with_timeout "${timeout}s" dhclient -1 -v "$iface" >/dev/null 2>&1 || true
            else
                dhclient -1 -v "$iface" >/dev/null 2>&1 || true
            fi
 
            current_ip=$(get_ip_address "$iface")
            if [ -n "$current_ip" ] && ! echo "$current_ip" | grep -q '^169\.254'; then
                log_info "$iface DHCP path: ${dhcp_path}/${dhcp_note} success (ip=${current_ip})"
                return 0
            fi
        fi
 
        if command -v dhcpcd >/dev/null 2>&1; then
            dhcp_note="dhcpcd"
            log_info "$iface DHCP path: ${dhcp_path}/${dhcp_note} (timeout=${timeout}s)"
            # dhcpcd: try a bounded attempt and then stop
            if command -v run_with_timeout >/dev/null 2>&1; then
                run_with_timeout "${timeout}s" dhcpcd -4 -t "$timeout" "$iface" >/dev/null 2>&1 || true
            else
                dhcpcd -4 -t "$timeout" "$iface" >/dev/null 2>&1 || true
            fi
            # Avoid leaving daemon running if it spawned
            dhcpcd -k "$iface" >/dev/null 2>&1 || true
 
            current_ip=$(get_ip_address "$iface")
            if [ -n "$current_ip" ] && ! echo "$current_ip" | grep -q '^169\.254'; then
                log_info "$iface DHCP path: ${dhcp_path}/${dhcp_note} success (ip=${current_ip})"
                return 0
            fi
        fi
 
        log_warn "$iface DHCP path: ${dhcp_path} failed (no client succeeded)"
        return 1
    fi
 
    # Safe udhcpc script:
    # - Avoid aggressive flushes
    # - Remove only link-local (169.254/16) if present
    # - Apply lease IP/route
    safe_dhcp_script=$(mktemp /tmp/udhcpc-safe-"$iface".XXXXXX 2>/dev/null || echo "/tmp/udhcpc-safe-$iface-$$.sh")
    cat <<'EOF' > "$safe_dhcp_script"
#!/bin/sh
# udhcpc env: interface ip subnet mask router dns ...
mask_to_prefix() {
    m="$1"
    case "$m" in
        *.*.*.*)
            echo "$m" | awk -F. '
            function bits8(n,  b) {
                b=0
                while (n>0) { b += (n%2); n=int(n/2) }
                return b
            }
            {
                p=0
                for (i=1; i<=4; i++) {
                    n=$i+0
                    # count bits set in each octet (valid for contiguous netmasks)
                    if      (n==255) p+=8
                    else if (n==254) p+=7
                    else if (n==252) p+=6
                    else if (n==248) p+=5
                    else if (n==240) p+=4
                    else if (n==224) p+=3
                    else if (n==192) p+=2
                    else if (n==128) p+=1
                    else if (n==0)   p+=0
                    else { p="" ; break }
                }
                if (p!="") print p
            }'
            ;;
        *)
            case "$m" in
                ''|*[!0-9]*) echo "" ;;
                *) echo "$m" ;;
            esac
            ;;
    esac
}
 
case "$1" in
    bound|renew)
        # Drop link-local if present
        ip -4 addr show dev "$interface" 2>/dev/null | awk '/inet 169\.254\./{print $2}' \
        | while IFS= read -r cidr; do
            [ -n "$cidr" ] || continue
            ip addr del "$cidr" dev "$interface" >/dev/null 2>&1 || true
        done
 
        # Add/replace address (best-effort)
        if [ -n "$ip" ]; then
            pfx=""
            if [ -n "$mask" ]; then
                pfx=$(mask_to_prefix "$mask" 2>/dev/null)
            fi
            if [ -n "$pfx" ]; then
                ip addr replace "$ip/$pfx" dev "$interface" >/dev/null 2>&1 || true
            else
                ip addr add "$ip" dev "$interface" >/dev/null 2>&1 || true
            fi
        fi
 
        # Default route
        if [ -n "$router" ]; then
            ip route replace default via "$router" dev "$interface" >/dev/null 2>&1 || true
        fi
        exit 0
        ;;
    deconfig)
        # Do nothing (avoid flushing)
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
    chmod +x "$safe_dhcp_script"
 
    dhcp_path="udhcpc_safe_script"
    log_info "$iface DHCP path: ${dhcp_path} (timeout=${timeout}s)"
    log_info "Attempting DHCP on $iface (udhcpc) for up to ${timeout}s..."
    if command -v run_with_timeout >/dev/null 2>&1; then
        run_with_timeout "${timeout}s" udhcpc -i "$iface" -n -q -s "$safe_dhcp_script" >/dev/null 2>&1 || true
    else
        # Best-effort bounded retries if run_with_timeout isn't available
        udhcpc -i "$iface" -n -q -t 3 -T 3 -s "$safe_dhcp_script" >/dev/null 2>&1 || true
    fi
 
    rm -f "$safe_dhcp_script" >/dev/null 2>&1 || true
 
    # Verify outcome
    current_ip=$(get_ip_address "$iface")
    if [ -n "$current_ip" ] && ! echo "$current_ip" | grep -q '^169\.254'; then
        log_info "$iface obtained IP after DHCP: $current_ip"
        log_info "$iface DHCP path: ${dhcp_path} success (ip=${current_ip})"
        return 0
    fi
 
    log_warn "$iface still has no valid IP after DHCP attempt"
    log_warn "$iface DHCP path: ${dhcp_path} failed (no valid IP after attempt)"
    return 1
}

ethLinkDetected() {
    iface=$1
    [ -n "$iface" ] || return 1

    command -v ethtool >/dev/null 2>&1 || return 1
    # Prints: yes/no (or nothing on parse failure)
    ethtool "$iface" 2>/dev/null \
        | awk -F': ' '/^[[:space:]]*Link detected:/ {print $2; exit 0}'
}

ethIsLinkUp() {
    iface=$1
    carrier=""
    st=""
    ld=""
 
    [ -n "$iface" ] || return 1
 
    # 1) If carrier says 1, we are good.
    # Some drivers return EINVAL while MAC/PHY attach is broken or incomplete.
    # Suppress stderr to avoid noisy LAVA stdout.
    if [ -r "/sys/class/net/$iface/carrier" ]; then
        carrier="$(cat "/sys/class/net/$iface/carrier" 2>/dev/null || true)"
        [ "$carrier" = "1" ] && return 0
    fi
 
    # 2) If helper exists and says up, accept it.
    if command -v is_link_up >/dev/null 2>&1; then
        is_link_up "$iface" >/dev/null 2>&1 && return 0
    fi
 
    # 3) operstate can sometimes reflect link sooner than carrier.
    if [ -r "/sys/class/net/$iface/operstate" ]; then
        st="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || true)"
        [ "$st" = "up" ] && return 0
    fi
 
    # 4) ip link LOWER_UP is a useful physical-link signal.
    if command -v ip >/dev/null 2>&1; then
        ip link show "$iface" 2>/dev/null | grep -qw "LOWER_UP" && return 0
    fi
 
    # 5) Last resort: ethtool parse.
    if command -v ethtool >/dev/null 2>&1; then
        ld="$(ethtool "$iface" 2>/dev/null |
            awk -F': ' '/^[[:space:]]*Link detected:/ {print $2; exit 0}' || true)"
        [ "$ld" = "yes" ] && return 0
    fi
 
    return 1
}

ethWaitLinkUp() {
    iface=$1
    timeout_s=$2
    i=0
 
    [ -n "$iface" ] || return 1
    [ -n "$timeout_s" ] || timeout_s=5
 
    while [ "$i" -lt "$timeout_s" ]; do
        if ethIsLinkUp "$iface"; then
            return 0
        fi
        i=$((i + 1))
        sleep 1
    done
 
    return 1
}

ethGetLinkSpeedMbps() {
    iface=$1
    sp=""

    [ -n "$iface" ] || return 1

    # Only meaningful when link is up
    if ! ethIsLinkUp "$iface"; then
        return 1
    fi

    # Prefer sysfs (but can be -1 even when link is up)
    if [ -r "/sys/class/net/$iface/speed" ]; then
        sp=$(cat "/sys/class/net/$iface/speed" 2>/dev/null || true)
        case "$sp" in ""|-1|*[!0-9]*) sp="" ;; esac
        if [ -n "$sp" ] && [ "$sp" -gt 0 ] 2>/dev/null; then
            printf '%s\n' "$sp"
            return 0
        fi
    fi

    # Fallback: ethtool parse ("100Mb/s", "2500Mb/s", etc.)
    if command -v ethtool >/dev/null 2>&1; then
        sp=$(ethtool "$iface" 2>/dev/null \
            | awk -F': ' '/^[[:space:]]*Speed:/ {print $2; exit 0}')
        sp=$(printf '%s\n' "$sp" | sed -n 's/^\([0-9][0-9]*\)Mb\/s.*/\1/p')
        case "$sp" in ""|*[!0-9]*) sp="" ;; esac
        if [ -n "$sp" ]; then
            printf '%s\n' "$sp"
            return 0
        fi
    fi

    return 1
}

ethRestartAutoneg() {
    iface=$1
    [ -n "$iface" ] || return 1
    command -v ethtool >/dev/null 2>&1 || return 1

    # Restart autoneg/link training (if supported by driver)
    ethtool -r "$iface" >/dev/null 2>&1 || return 1
    return 0
}

ethForceSpeedMbps() {
    iface=$1
    mbps=$2
 
    [ -n "$iface" ] || return 1
    command -v ethtool >/dev/null 2>&1 || return 1
    case "$mbps" in ""|*[!0-9]*) return 1 ;; esac
 
    ethtool -s "$iface" speed "$mbps" duplex full autoneg off >/dev/null 2>&1 || return 1
    return 0
}

ethEnableAutoneg() {
    iface=$1

    [ -n "$iface" ] || return 1
    command -v ethtool >/dev/null 2>&1 || return 1

    ethtool -s "$iface" autoneg on >/dev/null 2>&1 || return 1
    return 0
}

ethSupportsSpeedMbps() {
    iface=$1
    mbps=$2
 
    [ -n "$iface" ] || return 1
    case "$mbps" in ""|*[!0-9]*) return 1 ;; esac
    command -v ethtool >/dev/null 2>&1 || return 1
 
    ethtool "$iface" 2>/dev/null | grep -Eq "[[:space:]]${mbps}baseT/Full|[[:space:]]${mbps}baseT1/Full|[[:space:]]${mbps}baseX/Full"
}

# Returns: on/off/unknown (best-effort)
ethGetAutonegState() {
    iface=$1
    [ -n "$iface" ] || return 1
    command -v ethtool >/dev/null 2>&1 || { echo "unknown"; return 0; }

    st=$(ethtool "$iface" 2>/dev/null | awk -F': ' '/^[[:space:]]*Auto-negotiation:/ {print $2; exit 0}' || true)
    case "$st" in
        on|off) echo "$st" ;;
        *) echo "unknown" ;;
    esac
    return 0
}

# Heuristic: decide force order for 100M-only/locked ports
# Echoes a space-separated list like: "1000 100" or "100 1000"
ethPickForceOrder() {
    iface=$1
    [ -n "$iface" ] || { echo "1000 100"; return 0; }
    command -v ethtool >/dev/null 2>&1 || { echo "1000 100"; return 0; }

    # Pull supported/advertised modes blocks (best-effort)
    modes=$(ethtool "$iface" 2>/dev/null | awk '
        BEGIN{cap=0}
        /^[[:space:]]*Supported link modes:/ {cap=1; print; next}
        /^[[:space:]]*Advertised link modes:/ {cap=1; print; next}
        cap==1 && /^[[:space:]]+[0-9]/ {print; next}
        cap==1 && /^[^[:space:]]/ {cap=0}
    ' || true)

    # Default
    order="1000 100"

    # If we see no gig/2.5g/10g capability mentioned at all, prefer trying 100 first.
    if [ -n "$modes" ]; then
        if ! printf '%s\n' "$modes" | grep -Eq '1000baseT|2500baseT|5000baseT|10000baseT'; then
            order="100 1000"
        fi
    fi

    echo "$order"
    return 0
}

ethEnsureLinkUpWithFallback() {
    iface=$1
    timeout_s=$2
    [ -n "$iface" ] || return 1
    [ -n "$timeout_s" ] || timeout_s=5
    init_autoneg=$(ethGetAutonegState "$iface" 2>/dev/null || echo "unknown")
    
    # Bring interface up using existing helper (admin-up)
    if command -v bringup_interface >/dev/null 2>&1; then
        bringup_interface "$iface" 3 2 >/dev/null 2>&1 || true
    else
        ip link set "$iface" up >/dev/null 2>&1 || true
        sleep 1
    fi
 
    # Let PHY settle a bit after admin-up
    sleep 1
 
    # 1) Wait for normal autoneg link
    if ethWaitLinkUp "$iface" "$timeout_s"; then
        return 0
    fi
 
    # If no ethtool, we cannot do fallback forcing
    command -v ethtool >/dev/null 2>&1 || return 1
 
    # 2) Try restarting autoneg once
    if ethRestartAutoneg "$iface"; then
        # Give retrain a moment before polling
        sleep 1
        if ethWaitLinkUp "$iface" "$timeout_s"; then
            return 0
        fi
    fi
 
    # 3) Force speeds (smart order: may try 100 first for 100M-only setups)
    force_order=$(ethPickForceOrder "$iface" 2>/dev/null || echo "1000 100")
    for sp in $force_order; do
        if ethForceSpeedMbps "$iface" "$sp"; then
            # After forcing speed, some PHYs need a short settle window
            sleep 1
 
            # Best-effort retrain
            ethtool -r "$iface" >/dev/null 2>&1 || true
            sleep 1
 
            if ethWaitLinkUp "$iface" "$timeout_s"; then
                # IMPORTANT: Do NOT restore autoneg here.
                # If we had to force speed (autoneg off), keeping it avoids regression
                # on 100M-only / locked ports (your exact case).
                return 0
            fi
        fi
    done
 
    # Bring-up failed:
    # If autoneg was originally on, restore it (best-effort) so we don't leave user in forced mode.
    if [ "$init_autoneg" = "on" ]; then
        ethEnableAutoneg "$iface" >/dev/null 2>&1 || true
    fi
    return 1
}
###############################################################################
# get_remoteproc_by_firmware <short-fw-name> [outfile] [all]
# - If outfile is given: append *all* matches as "<path>|<state>|<firmware>|<name>"
#   (one per line) and return 0 if at least one match.
# - If no outfile: print the *first* match to stdout and return 0.
# - Returns 1 if nothing matched, 3 if misuse (no fw argument).
###############################################################################
get_remoteproc_by_firmware() {
    fw="$1"
    out="$2"      # optional: filepath to append results
    list_all="$3" # set to "all" to continue past first match 

    [ -n "$fw" ] || return 3 # misuse if no firmware provided

    found=0
    for p in /sys/class/remoteproc/remoteproc*; do
        [ -d "$p" ] || continue

        # read name, firmware, state
        name=""
        [ -r "$p/name" ]     && IFS= read -r name     <"$p/name"
        firmware=""
        [ -r "$p/firmware" ] && IFS= read -r firmware <"$p/firmware"
        state="unknown"
        [ -r "$p/state" ]    && IFS= read -r state    <"$p/state"

        case "$name $firmware" in
            *"$fw"*)
                line="${p}|${state}|${firmware}|${name}"
                if [ -n "$out" ]; then
                    printf '%s\n' "$line" >>"$out"
                    found=1
                    continue
                fi

                # print to stdout and possibly stop
                printf '%s\n' "$line"
                found=1
                [ "$list_all" = "all" ] || return 0
                ;;
        esac
    done

    # if we appended to a file, success if found>=1
    if [ "$found" -eq 1 ]; then
        return 0
    else
        return 1
    fi
}

# ------------------------------------------------------------------------------
# dt_has_remoteproc_fw <fw-short>
#   Return:
#     0 = DT describes this remoteproc firmware
#     1 = DT does not describe it
#     2 = unknown: no runtime DT, or it could not be scanned
#     3 = misuse (no argument)
# ------------------------------------------------------------------------------
dt_has_remoteproc_fw() (
    dtfw_name="${1:-}"
    [ -n "$dtfw_name" ] || return 3
    dtfw_root=$(dt_runtime_root) || return 2
    dtfw_files=$(mktemp "$PWD/.remoteproc-dt.XXXXXX") || return 2
    trap 'rm -f "$dtfw_files"' 0
    find "$dtfw_root" -type d >"$dtfw_files" || return 2
    while IFS= read -r dtfw_node; do
        dtfw_text="${dtfw_node##*/}"
        for dtfw_property in firmware-name qcom,firmware-name; do
            dtfw_value=$(dt_property_text "$dtfw_node" "$dtfw_property" 2>/dev/null || true)
            dtfw_text="$dtfw_text $dtfw_value"
        done
        if printf '%s\n' "$dtfw_text" | awk -v wanted="$dtfw_name" '
            BEGIN { pattern="(^|[^[:alnum:]])" tolower(wanted) "([^[:alnum:]]|$)" }
            tolower($0) ~ pattern { found=1 }
            END { exit !found }
        '; then
            dt_node_enabled "$dtfw_node" || continue
            return 0
        fi
    done <"$dtfw_files"
    return 1
)

###############################################################################
# dt_graph_unconnected_ports <node>
# Print the OF graph ports of a DT node, "port" or "port@N" under the node or
# its ports child, whose endpoints carry no remote-endpoint, one per line.
# Returns 1 when every port is connected or the node has no graph port.
dt_graph_unconnected_ports() {
    dgup_found=1
    for dgup_port in "$1"/port "$1"/port@* "$1"/ports/port "$1"/ports/port@*; do
        [ -d "$dgup_port" ] || continue
        dgup_linked=0
        for dgup_ep in "$dgup_port"/endpoint*; do
            [ -s "$dgup_ep/remote-endpoint" ] && dgup_linked=1
        done
        if [ "$dgup_linked" -eq 0 ]; then
            printf '%s\n' "${dgup_port##*/}"
            dgup_found=0
        fi
    done
    return "$dgup_found"
}

# dt_graph_port_connected <node> <port>
# Return 0 when the OF graph port <port> ("port@2" for example) of a DT node,
# directly under the node or under its ports child, has an endpoint whose
# remote-endpoint resolves to an enabled device, as of_graph_get_remote_node()
# requires: the remote endpoint's port parent, above a "ports" node when there
# is one, must be available. Return 1 otherwise.
dt_graph_port_connected() {
    for dgpc_ep in "$1/$2"/endpoint* "$1/ports/$2"/endpoint*; do
        [ -s "$dgpc_ep/remote-endpoint" ] || continue
        dgpc_phandle=$(dt_property_hex "$dgpc_ep" remote-endpoint) || continue
        dgpc_remote=$(dt_phandle_node "$dgpc_phandle") || continue
        dgpc_dev=${dgpc_remote%/*}
        dgpc_dev=${dgpc_dev%/*}
        [ "${dgpc_dev##*/}" = ports ] && dgpc_dev=${dgpc_dev%/*}
        dt_node_enabled "$dgpc_dev" && return 0
    done
    return 1
}
# dt_list_compatible_nodes <compatible-pattern> [fixed|regex]
# Prints one enabled device-tree node directory per line from both standard DT
# roots. The default mode performs a fixed substring match. Returns 0 when at
# least one node is found, 1 when none are found, and 3 for invalid arguments.
###############################################################################
dt_list_compatible_nodes() {
    dtlc_pattern="$1"
    dtlc_mode="${2:-fixed}"
    [ -n "$dtlc_pattern" ] || return 3
    case "$dtlc_mode" in
        fixed|regex)
            ;;
        *)
            return 3
            ;;
    esac

    dtlc_found=0
    if [ -r "${DT_COMPATIBLE_INDEX:-}" ]; then
        if [ "$dtlc_mode" = "regex" ]; then
            awk -F '|' -v pattern="$dtlc_pattern" '$2 ~ pattern { print $1; found=1 } END { exit !found }' "$DT_COMPATIBLE_INDEX"
        else
            awk -F '|' -v pattern="$dtlc_pattern" 'index($2, pattern) { print $1; found=1 } END { exit !found }' "$DT_COMPATIBLE_INDEX"
        fi
        return $?
    fi
    dtlc_previous_root=""
    for dtlc_root in /proc/device-tree /sys/firmware/devicetree/base; do
        [ -d "$dtlc_root" ] || continue
        dtlc_resolved_root=$(readlink -f "$dtlc_root" 2>/dev/null || true)
        [ -n "$dtlc_resolved_root" ] || dtlc_resolved_root="$dtlc_root"
        [ "$dtlc_resolved_root" = "$dtlc_previous_root" ] && continue
        dtlc_previous_root="$dtlc_resolved_root"

        dtlc_matches_file=$(mktemp "$PWD/.dt-compatible.XXXXXX") || return 1
        if [ "$dtlc_mode" = "regex" ]; then
            find "$dtlc_resolved_root" -type f -name compatible 2>/dev/null >"$dtlc_matches_file"
        else
            grep -r -l -a -F "$dtlc_pattern" "$dtlc_resolved_root" 2>/dev/null >"$dtlc_matches_file" || true
        fi

        while IFS= read -r dtlc_compatible_file; do
            [ "$(basename "$dtlc_compatible_file")" = "compatible" ] || continue
            dtlc_node_dir=$(dirname "$dtlc_compatible_file")
            dt_node_enabled "$dtlc_node_dir" || continue
            if [ "$dtlc_mode" = "regex" ]; then
                dtlc_text=$(dt_property_text "$dtlc_node_dir" compatible 2>/dev/null || true)
                printf '%s\n' "$dtlc_text" | grep -Eq "$dtlc_pattern" || continue
            fi
            readlink -f "$dtlc_node_dir" 2>/dev/null || printf '%s\n' "$dtlc_node_dir"
            dtlc_found=1
        done <"$dtlc_matches_file"
        rm -f "$dtlc_matches_file"
    done

    [ "$dtlc_found" -eq 1 ]
}

# dt_list_disabled_compatible_nodes <compatible>
# Prints one runtime device-tree node directory per line for nodes listing the
# exact <compatible> string that their own or an ancestor's status disables.
# Returns 0 when at least one is found, 1 when none are found, and 3 for a
# missing argument.
dt_list_disabled_compatible_nodes() {
    [ -n "$1" ] || return 3
    dtld_root=$(dt_runtime_root) || return 1
    # Read each compatible as text: BusyBox grep -a stops at the NUL between
    # strings, so a content search misses a compatible that is not listed first.
    dtld_nodes=$(find "$dtld_root" -type f -name compatible 2>/dev/null |
        while IFS= read -r dtld_file; do
            dtld_node=${dtld_file%/compatible}
            case " $(dt_property_text "$dtld_node" compatible 2>/dev/null) " in
                *" $1 "*) ;;
                *) continue ;;
            esac
            dt_node_enabled "$dtld_node" || printf '%s\n' "$dtld_node"
        done)
    [ -n "$dtld_nodes" ] || return 1
    printf '%s\n' "$dtld_nodes"
}

###############################################################################
# dt_compatible_node_status <dt-root> <extended-regex>
# Prints "<node-dir>|<status>" for every device-tree node below <dt-root>
# with a compatible entry that matches <extended-regex>, whether or not the
# node is enabled. <status> is okay when the node and all its ancestors are
# available, otherwise the first other status value found walking up, such
# as disabled or fail. Returns 0 when a node matches, 1 when none does and 3
# for missing arguments.
###############################################################################
dt_compatible_node_status() {
    [ -d "${1:-}" ] && [ -n "${2:-}" ] || return 3
    dcns_root=$(readlink -f "$1") || return 3
    dcns_found=1
    dcns_files=$(find "$dcns_root" -type f -name compatible 2>/dev/null | sort)
    while IFS= read -r dcns_file; do
        [ -n "$dcns_file" ] || continue
        dcns_node=${dcns_file%/compatible}
        tr '\000' '\n' <"$dcns_file" 2>/dev/null | grep -Eq -- "$2" || continue
        dcns_status=okay
        dcns_dir=$dcns_node
        while :; do
            dcns_value=$(dt_property_text "$dcns_dir" status 2>/dev/null || true)
            case "$dcns_value" in
                ''|okay|ok)
                    ;;
                *)
                    dcns_status=$dcns_value
                    break
                    ;;
            esac
            [ "$dcns_dir" = "$dcns_root" ] && break
            dcns_dir=${dcns_dir%/*}
            case "$dcns_dir" in
                "$dcns_root"|"$dcns_root"/*)
                    ;;
                *)
                    break
                    ;;
            esac
        done
        printf '%s|%s\n' "$dcns_node" "$dcns_status"
        dcns_found=0
    done <<DCNS_FILES
$dcns_files
DCNS_FILES
    return "$dcns_found"
}

###############################################################################
# dt_build_runtime_indexes <dt-root> <result-dir>
# Builds reusable enabled-compatible, provider-property, and platform-device
# indexes. The files are retained with the suite artifacts for diagnosis.
###############################################################################
dt_build_runtime_indexes() {
    dbri_root="$1"
    dbri_result_dir="$2"
    dbri_compatible_file="$dbri_result_dir/dt_compatible_index.log"
    dbri_property_file="$dbri_result_dir/dt_property_index.log"
    dbri_platform_file="$dbri_result_dir/platform_device_index.log"
    [ -d "$dbri_root" ] && [ -n "$dbri_result_dir" ] || return 3

    : >"$dbri_compatible_file"
    : >"$dbri_property_file"
    : >"$dbri_platform_file"

    find "$dbri_root" -type f \( \
        -name compatible -o \
        -name numa-node-id -o \
        -name interrupt-controller -o \
        -name '#clock-cells' -o \
        -name '#reset-cells' -o \
        -name regulator-name -o \
        -name '#power-domain-cells' -o \
        -name '#cooling-cells' -o \
        -name '#mbox-cells' -o \
        -name '#interconnect-cells' \
    \) 2>/dev/null |
    while IFS= read -r dbri_path; do
        dbri_node=$(dirname "$dbri_path")
        dt_node_enabled "$dbri_node" || continue
        dbri_property=$(basename "$dbri_path")
        if [ "$dbri_property" = "compatible" ]; then
            dbri_text=$(dt_property_text "$dbri_node" compatible 2>/dev/null || true)
            [ -n "$dbri_text" ] || continue
            printf '%s|%s\n' "$dbri_node" "$dbri_text" >>"$dbri_compatible_file"
        else
            printf '%s|%s\n' "$dbri_property" "$dbri_node" >>"$dbri_property_file"
        fi
    done

    for dbri_of_node in /sys/bus/platform/devices/*/of_node; do
        [ -e "$dbri_of_node" ] || continue
        dbri_node=$(readlink -f "$dbri_of_node" 2>/dev/null || true)
        [ -n "$dbri_node" ] || continue
        dbri_device=$(dirname "$dbri_of_node")
        printf '%s|%s\n' "$dbri_node" "$dbri_device" >>"$dbri_platform_file"
    done

    DT_COMPATIBLE_INDEX="$dbri_compatible_file"
    DT_PROPERTY_INDEX="$dbri_property_file"
    DT_PLATFORM_DEVICE_INDEX="$dbri_platform_file"
    export DT_COMPATIBLE_INDEX DT_PROPERTY_INDEX DT_PLATFORM_DEVICE_INDEX
    log_info "Runtime DT indexes: compatible=$(wc -l <"$dbri_compatible_file" | tr -d '[:space:]') property=$(wc -l <"$dbri_property_file" | tr -d '[:space:]') platform=$(wc -l <"$dbri_platform_file" | tr -d '[:space:]')"
}

###############################################################################
# dt_hw_capability_parse_args [--area <list>] [--list-areas] [--help]
# Validates suite area selection and stores the comma-separated selection in
# DTRHC_AREAS. Returns 2 after printing informational output.
###############################################################################
dt_hw_capability_parse_args() {
    DTRHC_AREAS="all"
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --area)
                shift
                [ "$#" -gt 0 ] || return 3
                DTRHC_AREAS="$1"
                ;;
            --list-areas)
                printf '%s\n' "identity boot cpu-memory interrupts fabric storage usb pcie network multimedia remoteproc security health"
                return 2
                ;;
            --help|-h)
                printf '%s\n' "Usage: ./run.sh [--area all|identity,boot,cpu-memory,interrupts,fabric,storage,usb,pcie,network,multimedia,remoteproc,security,health] [--list-areas]"
                return 2
                ;;
            *)
                return 3
                ;;
        esac
        shift
    done
    DTRHC_AREAS=$(printf '%s' "$DTRHC_AREAS" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    [ -n "$DTRHC_AREAS" ] || return 3
    dthc_remaining=$DTRHC_AREAS
    while [ -n "$dthc_remaining" ]; do
        dthc_area=${dthc_remaining%%,*}
        case "$dthc_area" in
            all|identity|boot|cpu-memory|interrupts|fabric|storage|usb|pcie|network|multimedia|remoteproc|security|health)
                ;;
            *)
                return 3
                ;;
        esac
        [ "$dthc_remaining" = "$dthc_area" ] && break
        dthc_remaining=${dthc_remaining#*,}
    done
    export DTRHC_AREAS
}

# dt_hw_capability_area_enabled <area>
# Returns success when all areas or the supplied area was selected.
dt_hw_capability_area_enabled() {
    dthcae_area="$1"
    case ",${DTRHC_AREAS:-all}," in
        *,all,*|*,$dthcae_area,*)
            return 0
            ;;
    esac
    return 1
}

# dt_summary_begin_area <result-dir> <area-label>
# Snapshots shared result counters before one validation area runs.
dt_summary_begin_area() {
    DTSUMMARY_RESULT_DIR="$1"
    DTSUMMARY_AREA="$2"
    DTSUMMARY_PASS_BEFORE=$TEST_RESULT_PASS_COUNT
    DTSUMMARY_FAIL_BEFORE=$TEST_RESULT_FAIL_COUNT
    DTSUMMARY_SKIP_BEFORE=$TEST_RESULT_SKIP_COUNT
    [ -n "$DTSUMMARY_RESULT_DIR" ] && [ -n "$DTSUMMARY_AREA" ] || return 3
}

# dt_summary_end_area
# Appends the selected area's result delta to the retained summary artifact.
dt_summary_end_area() {
    dtsummary_file="$DTSUMMARY_RESULT_DIR/dt_area_summary.tsv"
    dtsummary_pass=$((TEST_RESULT_PASS_COUNT - DTSUMMARY_PASS_BEFORE))
    dtsummary_fail=$((TEST_RESULT_FAIL_COUNT - DTSUMMARY_FAIL_BEFORE))
    dtsummary_skip=$((TEST_RESULT_SKIP_COUNT - DTSUMMARY_SKIP_BEFORE))
    if [ "$dtsummary_fail" -gt 0 ]; then
        dtsummary_result="FAIL"
    elif [ "$dtsummary_pass" -gt 0 ]; then
        dtsummary_result="PASS"
    else
        dtsummary_result="SKIP"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$DTSUMMARY_AREA" "$dtsummary_result" "$dtsummary_pass" "$dtsummary_fail" "$dtsummary_skip" >>"$dtsummary_file"
}

# dt_summary_print <result-dir>
# Prints a compact area-level summary from the retained TSV artifact.
dt_summary_print() {
    dtsummary_file="$1/dt_area_summary.tsv"
    [ -r "$dtsummary_file" ] || return 1
    log_info "Device Tree Capability Summary"
    printf '%-26s %-6s %5s %5s %5s\n' "Area" "Result" "Pass" "Fail" "Skip"
    dtsummary_tab=$(printf '\t')
    while IFS="$dtsummary_tab" read -r dtsummary_area dtsummary_result dtsummary_pass dtsummary_fail dtsummary_skip; do
        printf '%-26s %-6s %5s %5s %5s\n' "$dtsummary_area" "$dtsummary_result" "$dtsummary_pass" "$dtsummary_fail" "$dtsummary_skip"
    done <"$dtsummary_file"
}

# test_result_finish_units <result-dir> <unit-noun>
# Finish like test_result_finish without a status, for a test that recorded
# each unit it checks (a policy, a device) between dt_summary_begin_area and
# dt_summary_end_area with <result-dir>. Log one "<unit> <result>
# passed=<n> failed=<n> skipped=<n>" line per unit. When the result is PASS
# while some units only skipped, the PASS line names them with the first
# SKIP reason, so a passing unit does not hide one that was not checked.
# Exits as test_result_finish does.
test_result_finish_units() {
    trfu_file="$1/dt_area_summary.tsv"
    [ -r "$trfu_file" ] || test_result_finish
    log_info "Result per $2:"
    awk -F '\t' '{ printf "  %-12s %-5s passed=%s failed=%s skipped=%s\n", $1, $2, $3, $4, $5 }' "$trfu_file"
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] && [ "${TEST_RESULT_PASS_COUNT:-0}" -gt 0 ]; then
        trfu_skipped=$(awk -F '\t' '$2 == "SKIP" { printf "%s%s", sep, $1; sep = " " }' "$trfu_file")
        if [ -n "$trfu_skipped" ]; then
            trfu_passed=$(awk -F '\t' '$2 == "PASS" { printf "%s%s", sep, $1; sep = " " }' "$trfu_file")
            test_result_finish PASS "${TEST_RESULT_NAME:-test} PASS for $2 $trfu_passed; not checked ($2 SKIP): $trfu_skipped, first reason: ${TEST_RESULT_FIRST_SKIP:-none recorded} (passed=$TEST_RESULT_PASS_COUNT failed=0 skipped=${TEST_RESULT_SKIP_COUNT:-0})"
        fi
    fi
    test_result_finish
}

# dt_list_qcom_icc_provider_nodes
# Prints enabled Qualcomm DT nodes exposing #interconnect-cells, excluding the
# virtual IPA providers intentionally ignored by the ICC core. Returns 0 when
# found, otherwise 1.
dt_list_qcom_icc_provider_nodes() {
    qiccp_providers_file=$(mktemp "${TMPDIR:-/tmp}/qcom-icc-providers.XXXXXX") || {
        return 1
    }
    : >"$qiccp_providers_file"

    qiccp_previous_root=""
    for qiccp_root in /proc/device-tree /sys/firmware/devicetree/base; do
        [ -d "$qiccp_root" ] || continue
        qiccp_resolved_root=$(readlink -f "$qiccp_root" 2>/dev/null || true)
        [ -n "$qiccp_resolved_root" ] || qiccp_resolved_root="$qiccp_root"
        [ "$qiccp_resolved_root" = "$qiccp_previous_root" ] && continue
        qiccp_previous_root="$qiccp_resolved_root"

        find "$qiccp_resolved_root" -type f -name '#interconnect-cells' 2>/dev/null |
        while IFS= read -r qiccp_cells_file; do
            qiccp_node_dir=$(dirname "$qiccp_cells_file")
            qiccp_status=$(dt_property_text "$qiccp_node_dir" status 2>/dev/null || true)
            case "$qiccp_status" in
                disabled|fail|failed)
                    continue
                    ;;
            esac
            qiccp_compatible=$(dt_property_text "$qiccp_node_dir" compatible 2>/dev/null || true)
            case " $qiccp_compatible " in
                *" qcom,sc7180-ipa-virt "*|\
                *" qcom,sc8180x-ipa-virt "*|\
                *" qcom,sdx55-ipa-virt "*|\
                *" qcom,sm8150-ipa-virt "*|\
                *" qcom,sm8250-ipa-virt "*)
                    continue
                    ;;
            esac
            if printf '%s\n' "$qiccp_compatible" | grep -Eq '(^|[[:space:]])qcom,'; then
                readlink -f "$qiccp_node_dir" 2>/dev/null || printf '%s\n' "$qiccp_node_dir"
            fi
        done >>"$qiccp_providers_file"
    done

    sort -u "$qiccp_providers_file"
    if [ -s "$qiccp_providers_file" ]; then
        qiccp_result=0
    else
        qiccp_result=1
    fi

    rm -f "$qiccp_providers_file"
    return "$qiccp_result"
}

# find_platform_device_for_dt_node <node-dir>
# Prints the platform-device directory whose of_node link resolves to the DT
# node. Returns 0 when matched, 1 when unmatched, and 3 when omitted.
find_platform_device_for_dt_node() {
    fpdd_node_dir="$1"
    [ -n "$fpdd_node_dir" ] || return 3

    fpdd_target_node=$(readlink -f "$fpdd_node_dir" 2>/dev/null || true)
    [ -n "$fpdd_target_node" ] || fpdd_target_node="$fpdd_node_dir"

    if [ -r "${DT_PLATFORM_DEVICE_INDEX:-}" ]; then
        fpdd_index_device=$(awk -F '|' -v node="$fpdd_target_node" '$1 == node { print $2; exit }' "$DT_PLATFORM_DEVICE_INDEX")
        if [ -n "$fpdd_index_device" ]; then
            printf '%s\n' "$fpdd_index_device"
            return 0
        fi
        return 1
    fi

    for fpdd_of_node_link in /sys/bus/platform/devices/*/of_node; do
        [ -e "$fpdd_of_node_link" ] || continue
        fpdd_device_node=$(readlink -f "$fpdd_of_node_link" 2>/dev/null || true)
        if [ "$fpdd_device_node" = "$fpdd_target_node" ]; then
            dirname "$fpdd_of_node_link"
            return 0
        fi
    done

    return 1
}

# find_device_for_dt_node <dt-node-dir>
# Prints the device directories, on any bus, whose of_node link resolves to
# the DT node, bound devices first. A node can back more than one device, such
# as a platform device and its genpd or child device. Returns 1 when no device
# was created for the node and 3 when the node is omitted.
find_device_for_dt_node() {
    [ -n "${1:-}" ] || return 3
    fdfd_target=$(readlink -f "$1" 2>/dev/null || true)
    [ -n "$fdfd_target" ] || fdfd_target="$1"
    fdfd_bound=""
    fdfd_unbound=""
    for fdfd_link in /sys/bus/*/devices/*/of_node; do
        [ -e "$fdfd_link" ] || continue
        [ "$(readlink -f "$fdfd_link" 2>/dev/null)" = "$fdfd_target" ] || continue
        fdfd_dev=$(dirname "$fdfd_link")
        if [ -e "$fdfd_dev/driver" ]; then
            fdfd_bound="$fdfd_bound$fdfd_dev
"
        else
            fdfd_unbound="$fdfd_unbound$fdfd_dev
"
        fi
    done
    fdfd_all=$(printf '%s%s' "$fdfd_bound" "$fdfd_unbound" | awk 'NF && !seen[$0]++')
    [ -n "$fdfd_all" ] || return 1
    printf '%s\n' "$fdfd_all"
}

# platform_device_driver_name <platform-device-dir>
# Prints the bound platform-driver name. Returns 0 when bound, 1 when unbound,
# and 3 when the device directory is omitted.
platform_device_driver_name() {
    pddn_device_dir="$1"
    [ -n "$pddn_device_dir" ] || return 3
    [ -L "$pddn_device_dir/driver" ] || return 1

    pddn_driver_path=$(readlink -f "$pddn_device_dir/driver" 2>/dev/null || true)
    [ -n "$pddn_driver_path" ] || return 1
    [ -d "$pddn_driver_path" ] || return 1
    basename "$pddn_driver_path"
}

# device_sync_state_blockers <device-dir>
# Print one "<consumer> link=<status> driver=<driver|none>[ sync_state_only]
# dev=<consumer-dir>" line for every device link of the supplier
# <device-dir> (its consumer:* entries) that is not active. The driver core
# calls a supplier's sync_state() only when all its managed consumer links
# are active, that is when every consumer has bound
# (fw_devlink_dev_sync_state), so these consumers keep state_synced at 0. A
# sync_state_only link is marked "sync_state_only"; <consumer-dir> is the
# consumer's sysfs device directory, "-" when unresolved. Returns 1 when
# every consumer link is active or the device has none.
device_sync_state_blockers() {
    dssb_found=1
    for dssb_link in "$1"/consumer:*; do
        [ -e "$dssb_link" ] || continue
        dssb_status=$(cat "$dssb_link/status" 2>/dev/null || printf 'unknown')
        [ "$dssb_status" != active ] || continue
        dssb_cons=$(readlink -f "$dssb_link/consumer" 2>/dev/null || true)
        dssb_name=${dssb_link##*/consumer:}
        dssb_name=${dssb_name#*:}
        dssb_drv=none
        if [ -n "$dssb_cons" ] && [ -L "$dssb_cons/driver" ]; then
            dssb_drv=$(readlink -f "$dssb_cons/driver" 2>/dev/null)
            dssb_drv=${dssb_drv##*/}
        fi
        dssb_only=""
        [ "$(cat "$dssb_link/sync_state_only" 2>/dev/null)" != 1 ] || dssb_only=" sync_state_only"
        printf '%s link=%s driver=%s%s dev=%s\n' "$dssb_name" "$dssb_status" "$dssb_drv" "$dssb_only" "${dssb_cons:--}"
        dssb_found=0
    done
    return "$dssb_found"
}

# device_driver_availability <device-dir> <control-device-dir> [modules-dir]
# Tell whether the running image has a driver for the device <device-dir>,
# from its modalias resolved through the image's module alias database with
# kernel_modules_for_modalias (modprobe -R). That also resolves built-in
# drivers only when the kernel lists their aliases in modules.builtin.modinfo
# and depmod has indexed it (modules.builtin.alias.bin), so a missing match
# counts only when both hold: the bound device <control-device-dir> must
# resolve, and either its own driver is built-in (no loadable module behind
# it) or [modules-dir] (default /lib/modules/<uname -r>) holds alias entries
# in modules.builtin.modinfo and the depmod index of them. Prints the module
# candidates for 0 and the device's modalias for 1. Returns 0 when a driver
# matches, 1 when none matches although built-in and module aliases are
# proven to resolve, 2 when it cannot be told (no modalias, no modprobe -R,
# the control did not resolve or the built-in aliases are not proven), 3 for
# invalid input.
device_driver_availability() {
    [ -d "${1:-}" ] && [ -d "${2:-}" ] || return 3
    dda_moddir=${3:-/lib/modules/$(uname -r 2>/dev/null)}
    dda_alias=$(cat "$1/modalias" 2>/dev/null) || return 2
    [ -n "$dda_alias" ] || return 2
    dda_mods=$(kernel_modules_for_modalias "$dda_alias")
    case $? in
        0)
            printf '%s\n' "$dda_mods"
            return 0
            ;;
        1) ;;
        *) return 2 ;;
    esac
    dda_ctl=$(cat "$2/modalias" 2>/dev/null) || return 2
    kernel_modules_for_modalias "$dda_ctl" >/dev/null || return 2
    # A loadable module has an initstate; a built-in driver has none, or no
    # module link at all.
    if [ -L "$2/driver" ] && [ ! -e "$2/driver/module/initstate" ]; then
        :
    elif [ -r "$dda_moddir/modules.builtin.modinfo" ] &&
         [ -e "$dda_moddir/modules.builtin.alias.bin" ] &&
         tr '\0' '\n' <"$dda_moddir/modules.builtin.modinfo" | grep -q '^[^=]*\.alias='; then
        :
    else
        return 2
    fi
    printf '%s\n' "$dda_alias"
    return 1
}

# device_unbound_reason <device-dir> <kernel-log> <control-device-dir> [devices-deferred-file] [modules-dir]
# Tell why the device <device-dir> has no driver bound. Prints one
# "<class> <detail>" line:
#   bound <driver>            it is bound after all;
#   deferred <entry>          its devices_deferred entry ([devices-deferred-file],
#                             default /sys/kernel/debug/devices_deferred);
#   probe-failed <lines>      the last two probe failure lines of <kernel-log>
#                             that name it, ";"-joined;
#   driver-not-bound <mods>   no probe failure was logged although the image
#                             has a driver for it (device_driver_availability);
#   no-driver <modalias>      the image has no built-in or module driver for it;
#   unknown <why>             the image's driver for it cannot be resolved.
# <control-device-dir> is a bound device whose modalias resolves, see
# device_driver_availability. Returns 0, or 3 for invalid input.
device_unbound_reason() {
    [ -d "${1:-}" ] || return 3
    dur_name=${1%/}
    dur_name=${dur_name##*/}
    if [ -L "$1/driver" ]; then
        dur_drv=$(readlink -f "$1/driver" 2>/dev/null)
        printf 'bound %s\n' "${dur_drv##*/}"
        return 0
    fi
    dur_def=$(grep -F "$dur_name" "${4:-/sys/kernel/debug/devices_deferred}" 2>/dev/null | head -n 1 | tr '\t' ' ')
    if [ -n "$dur_def" ]; then
        printf 'deferred %s\n' "$dur_def"
        return 0
    fi
    dur_why=$(grep -F "$dur_name" "${2:-/dev/null}" 2>/dev/null |
        grep -E 'probe.*fail|failed with error|error -[A-Z0-9]+|deferred|timed.out' |
        tail -n 2 | sed 's/^\[[^]]*\] *//' | tr '\n' ';')
    if [ -n "$dur_why" ]; then
        printf 'probe-failed %s\n' "$dur_why"
        return 0
    fi
    dur_found=$(device_driver_availability "$1" "${3:-}" ${5:+"$5"})
    case $? in
        0) printf 'driver-not-bound %s\n' "$(printf '%s\n' "$dur_found" | tr '\n' ' ' | sed 's/ $//')" ;;
        1) printf 'no-driver %s\n' "$dur_found" ;;
        *) printf 'unknown %s\n' "no modalias, no modprobe -R alias database, or built-in driver aliases not proven to resolve" ;;
    esac
    return 0
}

# device_node_holders <device-path>...
# Print "<pid>(<comm>)" for every process with an open file descriptor on
# one of the device paths, space-separated, such as systemd holding
# /dev/watchdog0 for RuntimeWatchdogSec. Parses one "ls -l" listing of all
# /proc/<pid>/fd directories ("<dir>:" headers and "<fd> -> <target>"
# lines, the same in GNU and BusyBox ls). The caller's own descriptor and
# the copies its subshells inherit are listed too, so call it with the
# device closed to find other holders. Without root only the caller's own
# processes are visible. Returns 1 when no holder is found.
# shellcheck disable=SC2317,SC2012 # ls lists fd symlinks: their names are numbers.
device_node_holders() {
    dnh_pids=$(ls -l /proc/[0-9]*/fd 2>/dev/null | awk -v want=" $* " '
        /^\/proc\/[0-9]+\/fd:$/ { split($0, p, "/"); pid = p[3]; next }
        pid != "" && index($0, " -> ") {
            target = substr($0, index($0, " -> ") + 4)
            if (index(want, " " target " ") && !seen[pid]++) print pid
        }')
    dnh_out=""
    for dnh_pid in $dnh_pids; do
        dnh_comm=$(cat "/proc/$dnh_pid/comm" 2>/dev/null) || dnh_comm="?"
        dnh_out="${dnh_out:+$dnh_out }$dnh_pid($dnh_comm)"
    done
    [ -n "$dnh_out" ] || return 1
    printf '%s\n' "$dnh_out"
}

# iommu_validate_runtime_devices <result-directory> [all|registered]
# Validate enabled DT DMA contexts against their exact runtime bus devices.
# Container parents need no group when the DT assigns DMA to child contexts.
# Default to all enabled DT contexts. Registered scope checks only contexts
# with a runtime bus device, whose parent can consume other DT children.
# Driver links are diagnostic, require actual group and reverse membership.
# Retain DT, device, driver and group evidence. Diagnostics go to stderr.
# Return 0 for complete attachment, 1 for broken attachment/discovery, 2 when
# DT context evidence is unavailable, and 3 for invalid input. No state changes.
iommu_validate_runtime_devices() (
    ivrd_out="$1"
    [ -n "$ivrd_out" ] || exit 3
    ivrd_scope="${2:-all}"
    case "$ivrd_scope" in
        all|registered)
            ;;
        *)
            exit 3
            ;;
    esac
    mkdir -p "$ivrd_out" || exit 1
    ivrd_index="$ivrd_out/iommu_platform_index.tsv"
    ivrd_candidates="$ivrd_out/iommu_device_candidates.tsv"
    ivrd_nodes="$ivrd_out/iommu_dt_nodes.log"
    ivrd_inventory="$ivrd_out/iommu_contexts.tsv"
    ivrd_groups="$ivrd_out/iommu_group_members.tsv"
    : >"$ivrd_index" || exit 1
    : >"$ivrd_inventory" || exit 1
    : >"$ivrd_groups" || exit 1
    for ivrd_group_dir in /sys/kernel/iommu_groups/*; do
        [ -d "$ivrd_group_dir" ] || continue
        for ivrd_member in "$ivrd_group_dir"/devices/*; do
            [ -e "$ivrd_member" ] || continue
            ivrd_member_device=$(readlink -f "$ivrd_member") || exit 1
            printf '%s|%s\n' "${ivrd_group_dir##*/}" "$ivrd_member_device" \
                >>"$ivrd_groups" || exit 1
        done
    done
    ivrd_root=$(dt_runtime_root) || exit 2
    # The generic provider index does not include iommus. Collect it once here.
    if DT_PROPERTY_INDEX="" dt_list_enabled_property_nodes "$ivrd_root" iommus >"$ivrd_nodes"; then
        :
    else
        ivrd_rc=$?
        [ "$ivrd_rc" -eq 1 ] && exit 2
        exit 1
    fi
    # Auxiliary devices can share the consumer's DT link. Rank attached devices
    # first, then bound devices, so a proxy cannot hide the actual DMA consumer.
    # No bus-name filter is needed for AMBA or other image-provided consumers.
    for ivrd_link in /sys/bus/*/devices/*/of_node; do
        [ -e "$ivrd_link" ] || continue
        ivrd_node=$(readlink -f "$ivrd_link") || exit 1
        ivrd_device=$(readlink -f "${ivrd_link%/of_node}") || exit 1
        ivrd_priority=2
        if [ -e "$ivrd_device/iommu_group" ]; then
            ivrd_priority=0
        elif [ -L "$ivrd_device/driver" ]; then
            ivrd_priority=1
        fi
        printf '%s|%s|%s\n' "$ivrd_priority" "$ivrd_node" "$ivrd_device" >>"$ivrd_index"
    done
    sort "$ivrd_index" >"$ivrd_candidates" || exit 1
    # Preserve the two-column cache consumed by the shared exact-DT lookup.
    awk -F '|' '{ print $2 "|" $3 }' "$ivrd_candidates" >"$ivrd_index" || exit 1
    ivrd_count=0
    ivrd_failed=0
    while IFS= read -r ivrd_node; do
        [ -n "$ivrd_node" ] || continue
        ivrd_parent="$ivrd_node"
        ivrd_enabled=1
        while [ "$ivrd_parent" != "$ivrd_root" ]; do
            if ! dt_node_enabled "$ivrd_parent"; then
                ivrd_enabled=0
                break
            fi
            ivrd_parent=${ivrd_parent%/*}
        done
        [ "$ivrd_enabled" -eq 1 ] || continue
        ivrd_device=$(DT_PLATFORM_DEVICE_INDEX="$ivrd_index" find_platform_device_for_dt_node "$ivrd_node") || ivrd_device=""
        if [ "$ivrd_scope" = registered ] && [ -z "$ivrd_device" ]; then
            continue
        fi
        ivrd_count=$((ivrd_count + 1))
        ivrd_driver="unbound"
        ivrd_group="missing"
        ivrd_status="FAIL"
        if [ -n "$ivrd_device" ]; then
            ivrd_driver=$(platform_device_driver_name "$ivrd_device") || ivrd_driver="unbound"
            if [ -e "$ivrd_device/iommu_group" ]; then
                ivrd_group=$(readlink -f "$ivrd_device/iommu_group") || exit 1
                ivrd_group_id=${ivrd_group##*/}
                if [ -d "$ivrd_group" ] &&
                   [ "$ivrd_group" = "$(readlink -f "/sys/kernel/iommu_groups/$ivrd_group_id")" ] &&
                   grep -Fx "$ivrd_group_id|$ivrd_device" "$ivrd_groups" >/dev/null; then
                    ivrd_status="PASS"
                fi
            fi
        fi
        ivrd_iommus=$(dt_property_hex "$ivrd_node" iommus) || ivrd_iommus="unreadable"
        if [ -z "$ivrd_iommus" ] || [ "$ivrd_iommus" = "unreadable" ] ||
           [ "$((${#ivrd_iommus} % 8))" -ne 0 ]; then
            ivrd_status="FAIL"
        fi
        printf '%s|%s|%s|%s|%s|%s\n' "$ivrd_node" \
            "${ivrd_device:-missing}" "$ivrd_driver" "$ivrd_group" \
            "$ivrd_iommus" "$ivrd_status" >>"$ivrd_inventory"
        if [ "$ivrd_status" = "FAIL" ]; then
            ivrd_failed=$((ivrd_failed + 1))
            printf '%s\n' "IOMMU context is not attached: DT=$ivrd_node device=${ivrd_device:-missing} driver=$ivrd_driver group=$ivrd_group. Check the DT supplier, driver binding and image modules." >&2
        fi
    done <"$ivrd_nodes"
    printf '%s\n' "IOMMU runtime contexts: checked=$ivrd_count failed=$ivrd_failed artifact=$ivrd_inventory" >&2
    [ "$ivrd_failed" -eq 0 ] || exit 1
    [ "$ivrd_count" -gt 0 ] || exit 2
)

# iommu_device_group <device-dir>
# Print "<group-id> <domain-type>" for the IOMMU group of a sysfs device. The
# type comes from /sys/kernel/iommu_groups/<id>/type (DMA, DMA-FQ, identity,
# blocked, unmanaged), or is "unknown" when the kernel does not report it.
# Returns 0 with a group, 1 when the device has no IOMMU group, 3 for bad input.
iommu_device_group() {
    [ -d "${1:-}" ] || return 3
    [ -e "$1/iommu_group" ] || return 1
    idg_group=$(readlink -f "$1/iommu_group") || return 1
    [ -d "$idg_group" ] || return 1
    idg_type=$(cat "$idg_group/type" 2>/dev/null || true)
    printf '%s %s\n' "${idg_group##*/}" "${idg_type:-unknown}"
}

# iommu_dt_provider_nodes
# Print the enabled runtime DT nodes that declare #iommu-cells, which every
# IOMMU provider binding (arm,smmu-v2/v3, qcom,*-smmu-500, qcom,msm-iommu and
# others) requires. Disabled nodes and nodes below disabled parents are left
# out. Returns 0 when a node is printed, 1 when none is declared or the target
# has no device tree, and 2 for a discovery error.
iommu_dt_provider_nodes() {
    idpn_root=$(dt_runtime_root) || return 1
    DT_PROPERTY_INDEX="" dt_list_enabled_property_nodes "$idpn_root" '#iommu-cells'
    idpn_rc=$?
    [ "$idpn_rc" -eq 3 ] && return 2
    return "$idpn_rc"
}

# iommu_class_units
# Print "<unit>|<driver>|<device>" for every IOMMU unit registered under
# /sys/class/iommu: the unit name (arm-smmu registers smmu.<address>), the
# driver bound to the IOMMU device that registered it, or "unbound", and that
# device's resolved sysfs path. iommu_device_sysfs_add() makes the IOMMU
# device the parent of the unit. Returns 0 when a unit is printed, 1 when none
# is registered.
iommu_class_units() {
    icu_found=1
    for icu_unit in /sys/class/iommu/*; do
        [ -e "$icu_unit" ] || continue
        icu_device=""
        [ -L "$icu_unit/device" ] && icu_device=$(readlink -f "$icu_unit/device" 2>/dev/null)
        icu_driver="unbound"
        if [ -n "$icu_device" ]; then
            icu_driver=$(platform_device_driver_name "$icu_device") || icu_driver="unbound"
        fi
        printf '%s|%s|%s\n' "${icu_unit##*/}" "$icu_driver" "${icu_device:-missing}"
        icu_found=0
    done
    return "$icu_found"
}

# iommu_device_unit <device-dir>
# Check the link pair iommu_device_link() creates for a device that an IOMMU
# driver manages: <device>/iommu points at its unit under /sys/class/iommu,
# and the unit's devices/<device name> points back at the device. Print the
# unit name when the iommu link resolves. Returns 0 for a complete pair, 1
# when the device has no iommu link, 2 when the link does not resolve to a
# registered unit or the unit does not link back, and 3 for bad input.
iommu_device_unit() {
    [ -d "${1:-}" ] || return 3
    [ -L "$1/iommu" ] || return 1
    idu_device=$(readlink -f "$1" 2>/dev/null) || return 3
    idu_unit_dir=$(readlink -f "$1/iommu" 2>/dev/null) || return 2
    [ -d "$idu_unit_dir" ] || return 2
    idu_unit=${idu_unit_dir##*/}
    printf '%s\n' "$idu_unit"
    [ -e "/sys/class/iommu/$idu_unit" ] || return 2
    [ "$(readlink -f "/sys/class/iommu/$idu_unit" 2>/dev/null)" = "$idu_unit_dir" ] || return 2
    [ -L "$idu_unit_dir/devices/${idu_device##*/}" ] || return 2
    [ "$(readlink -f "$idu_unit_dir/devices/${idu_device##*/}" 2>/dev/null)" = "$idu_device" ] || return 2
    return 0
}

# iommu_group_lists_device <group-dir> <device-dir>
# Returns 0 when a member link under <group-dir>/devices resolves to the
# device, 1 when none does, and 3 for bad input.
iommu_group_lists_device() {
    [ -d "${1:-}" ] && [ -d "${2:-}" ] || return 3
    igld_device=$(readlink -f "$2" 2>/dev/null) || return 3
    for igld_member in "$1"/devices/*; do
        [ -e "$igld_member" ] || continue
        [ "$(readlink -f "$igld_member" 2>/dev/null)" = "$igld_device" ] && return 0
    done
    return 1
}

# iommu_group_resv_regions_check <group-dir> [msi-required 0|1]
# Validate <group-dir>/reserved_regions against the kernel format
# "0x%016llx 0x%016llx <type>\n" (iommu_group_show_resv_regions): two
# 18-character lower-case hex fields with an inclusive end not below the
# start, a type of direct, direct-relaxable, reserved or msi, entries in
# ascending start order and no overlap between entries of the same type,
# which iommu_insert_resv_region() merges. With msi-required 1 an msi entry
# must cover the software MSI window 0x8000000-0x80fffff that arm-smmu and
# arm-smmu-v3 reserve for every master. Prints one line per problem.
# Returns 0 when valid, 1 when a problem is printed, 3 for bad input.
iommu_group_resv_regions_check() {
    [ -d "${1:-}" ] || return 3
    case "${2:-0}" in
        0|1) ;;
        *) return 3 ;;
    esac
    if [ ! -r "$1/reserved_regions" ]; then
        printf 'reserved_regions is missing or unreadable\n'
        return 1
    fi
    awk -v msi="${2:-0}" '
        {
            n++
            if ($0 !~ /^0x[0-9a-f]+ 0x[0-9a-f]+ [a-z-]+$/ || length($1) != 18 || length($2) != 18) {
                printf "line %d malformed: \047%s\047\n", NR, $0
                bad = 1
                next
            }
            s = "x" substr($1, 3)
            e = "x" substr($2, 3)
            t = $3
            if (t != "direct" && t != "direct-relaxable" && t != "reserved" && t != "msi") {
                printf "line %d has unknown type \047%s\047\n", NR, t
                bad = 1
            }
            if (s > e) {
                printf "line %d start %s is above end %s\n", NR, $1, $2
                bad = 1
            }
            if (prev != "" && s < prev) {
                printf "line %d start %s is below the previous start, entries are not sorted\n", NR, $1
                bad = 1
            }
            prev = s
            if ((t in last_end) && s <= last_end[t]) {
                printf "line %d overlaps the previous %s entry ending at 0x%s\n", NR, t, substr(last_end[t], 2)
                bad = 1
            }
            if (!(t in last_end) || e > last_end[t]) last_end[t] = e
            if (t == "msi" && s <= "x0000000008000000" && e >= "x00000000080fffff") msi_ok = 1
        }
        END {
            if (msi == 1 && n == 0) {
                print "no entries, the IOMMU driver software MSI window is missing"
                bad = 1
            } else if (msi == 1 && !msi_ok) {
                print "no msi entry covers the software MSI window 0x0000000008000000-0x00000000080fffff"
                bad = 1
            }
            exit bad
        }
    ' "$1/reserved_regions"
}

# iommu_group_state_snapshot
# Print one tab-separated line per IOMMU group member with the state that the
# /sys/kernel/iommu_groups ABI exposes: group id, member name, group type,
# the member's iommu_group backlink, its iommu unit and the group's
# reserved_regions joined with ";". Unreadable values print as <unreadable>
# and missing links as <none>. Read-only, and the output is stable while the
# IOMMU configuration does not change, so two snapshots can be compared
# directly.
iommu_group_state_snapshot() {
    for igss_group in /sys/kernel/iommu_groups/*; do
        [ -d "$igss_group" ] || continue
        igss_type=""
        IFS= read -r igss_type 2>/dev/null <"$igss_group/type" || igss_type="<unreadable>"
        igss_resv="<unreadable>"
        if [ -r "$igss_group/reserved_regions" ]; then
            igss_resv=""
            while IFS= read -r igss_line; do
                igss_resv="$igss_resv${igss_resv:+;}$igss_line"
            done <"$igss_group/reserved_regions"
        fi
        for igss_member in "$igss_group"/devices/*; do
            [ -e "$igss_member" ] || continue
            igss_back="<none>"
            [ -L "$igss_member/iommu_group" ] && igss_back=$(readlink -f "$igss_member/iommu_group" 2>/dev/null)
            igss_unit="<none>"
            if [ -L "$igss_member/iommu" ]; then
                igss_unit=$(readlink -f "$igss_member/iommu" 2>/dev/null)
                igss_unit=${igss_unit##*/}
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${igss_group##*/}" "${igss_member##*/}" \
                "${igss_type:-<empty>}" "${igss_back:-<unresolved>}" "${igss_unit:-<unresolved>}" "$igss_resv"
        done
    done
}

# iommu_group_member_devices
# Print "<group-id>\t<member>\t<device-path>" for every IOMMU group member,
# with the member link resolved to its sysfs device path, or <unresolved>.
# A caller keeps it next to an iommu_group_state_snapshot reference to name
# the device and its owner, for example with device_remoteproc_owner, after
# the member has gone. Read-only.
iommu_group_member_devices() {
    for igmd_member in /sys/kernel/iommu_groups/*/devices/*; do
        [ -e "$igmd_member" ] || continue
        igmd_group=${igmd_member%/devices/*}
        igmd_path=$(readlink -f "$igmd_member" 2>/dev/null)
        printf '%s\t%s\t%s\n' "${igmd_group##*/}" "${igmd_member##*/}" "${igmd_path:-<unresolved>}"
    done
}

# iommu_group_state_compare <reference-snapshot> <current-snapshot>
# Classify the differences between two iommu_group_state_snapshot files,
# keyed by group id and member, one tab-separated line each:
#   added    <group> <member> new-group|reference-group
#   removed  <group> <member>
#   changed  <group> <member> <attribute> <reference value> <current value>
# where <attribute> is type, iommu_group, iommu or reserved_regions, and an
# empty value prints as <empty> so that every field stays non-empty. A
# member of a group id absent from the reference is in a new group, one of a
# group id already present joined that group. removed and changed lines
# follow the reference order, added lines the current order.
# Returns 0 for identical state, 1 when members were only added, 2 when a
# reference member was removed or changed, and 3 for an unreadable file.
iommu_group_state_compare() {
    [ -r "${1:-}" ] && [ -r "${2:-}" ] || return 3
    awk -F '\t' '
        BEGIN { name[3] = "type"; name[4] = "iommu_group"; name[5] = "iommu"; name[6] = "reserved_regions" }
        NR == FNR && FILENAME == ARGV[1] {
            if ($0 == "") next
            k = $1 "\t" $2
            ref[k] = $0
            order[++nref] = k
            rgroup[$1] = 1
            next
        }
        $0 != "" {
            k = $1 "\t" $2
            cur[k] = $0
            if (!(k in ref)) {
                added[++nadd] = $1 "\t" $2 "\t" (($1 in rgroup) ? "reference-group" : "new-group")
            }
        }
        END {
            bad = 0
            for (i = 1; i <= nref; i++) {
                k = order[i]
                if (!(k in cur)) {
                    printf "removed\t%s\n", k
                    bad = 1
                } else if (cur[k] != ref[k]) {
                    split(ref[k], o, "\t")
                    split(cur[k], c, "\t")
                    for (f = 3; f <= 6; f++) {
                        # An empty value prints as <empty>: adjacent tabs
                        # would merge when a caller reads the line with IFS.
                        if (o[f] != c[f]) printf "changed\t%s\t%s\t%s\t%s\n", k, name[f], (o[f] == "" ? "<empty>" : o[f]), (c[f] == "" ? "<empty>" : c[f])
                    }
                    bad = 1
                }
            }
            for (i = 1; i <= nadd; i++) printf "added\t%s\n", added[i]
            if (bad) exit 2
            exit (nadd > 0)
        }
    ' "$1" "$2"
}

# iommu_group_change_describe <member-devices-file>
# Read iommu_group_state_compare lines on stdin and print one sentence per
# line that names the member, its group and the change. The device path
# comes from <member-devices-file>, iommu_group_member_devices output that
# covers the reference and any added members, and a device below a remote
# processor also names that processor and its current state through
# device_remoteproc_owner, so a member removed by a crash or restart shows
# the processor state. Read-only.
iommu_group_change_describe() {
    igcd_tab=$(printf '\t')
    while IFS="$igcd_tab" read -r igcd_kind igcd_group igcd_member igcd_a igcd_b igcd_c; do
        [ -n "$igcd_kind" ] || continue
        igcd_dev=""
        [ -r "${1:-}" ] && igcd_dev=$(awk -F '\t' -v g="$igcd_group" -v m="$igcd_member" \
            '$1 == g && $2 == m { print $3; exit }' "$1")
        igcd_where="device ${igcd_dev:-<unknown>}"
        if igcd_owner=$(device_remoteproc_owner "$igcd_dev"); then
            # "<remoteprocN> <name> <state>"
            igcd_rest=${igcd_owner#* }
            igcd_where="$igcd_where, below ${igcd_owner%% *} ${igcd_rest% *} in state ${igcd_rest##* }"
        fi
        case "$igcd_kind" in
            added)
                if [ "$igcd_a" = new-group ]; then
                    printf '%s appeared in new IOMMU group %s (%s)\n' "$igcd_member" "$igcd_group" "$igcd_where"
                else
                    printf '%s joined IOMMU group %s (%s)\n' "$igcd_member" "$igcd_group" "$igcd_where"
                fi
                ;;
            removed)
                printf '%s left IOMMU group %s (%s)\n' "$igcd_member" "$igcd_group" "$igcd_where"
                ;;
            changed)
                printf 'IOMMU group %s member %s: %s changed from %s to %s\n' "$igcd_group" "$igcd_member" "$igcd_a" "'$igcd_b'" "'$igcd_c'"
                ;;
            *)
                printf '%s\n' "$igcd_kind $igcd_group $igcd_member"
                ;;
        esac
    done
}

# iommu_group_state_settle <output-file> <timeout-s> <window-s>
# Wait until the IOMMU group state has settled before a caller takes it as
# a reference: two iommu_group_state_snapshot results <window-s> apart are
# identical and remoteproc_transitional_instances prints nothing, so no
# remote processor is crashed (or deleted, on kernels that report it). This
# avoids taking a reference while groups are still being created or
# removed. It cannot wait for devices that a remote processor creates
# later, such as FastRPC context banks probed when the DSP opens its
# channel, so a caller comparing snapshots over time must still handle
# members added after the reference. Polls every <window-s>
# for at most <timeout-s>, 1 to 3600 and 1 to 60. Writes the last snapshot to
# <output-file>, the one before it to <output-file>.prev, every member seen
# during the wait as iommu_group_member_devices lines to
# <output-file>.devices, so a member removed during the wait can still be
# named, and one line per poll that was not settled to <output-file>.log,
# with the elapsed seconds and the iommu_group_state_compare lines or the
# transitional instances.
# Sets IOMMU_SETTLE_WAITED_S, IOMMU_SETTLE_CHANGES (polls in which the state
# changed) and IOMMU_SETTLE_RPROC (the last transitional instances, empty
# when none). Read-only. Returns 0 when settled, 1 when <timeout-s> passed
# first, and 3 for bad input or an unwritable output file.
# shellcheck disable=SC2034
iommu_group_state_settle() {
    igst_out=${1:-}
    igst_timeout=${2:-}
    igst_window=${3:-}
    [ -n "$igst_out" ] || return 3
    is_unsigned_number "$igst_timeout" && [ "$igst_timeout" -ge 1 ] && [ "$igst_timeout" -le 3600 ] || return 3
    is_unsigned_number "$igst_window" && [ "$igst_window" -ge 1 ] && [ "$igst_window" -le 60 ] || return 3
    : >"$igst_out.log" 2>/dev/null || return 3
    : >"$igst_out.devices" 2>/dev/null || return 3
    IOMMU_SETTLE_WAITED_S=0
    IOMMU_SETTLE_CHANGES=0
    IOMMU_SETTLE_RPROC=""
    igst_t0=$(get_monotonic_seconds)
    iommu_group_state_snapshot >"$igst_out" 2>/dev/null || return 3
    iommu_group_member_devices >>"$igst_out.devices"
    igst_rc=1
    while :; do
        sleep "$igst_window"
        mv -f "$igst_out" "$igst_out.prev" 2>/dev/null || return 3
        iommu_group_state_snapshot >"$igst_out" 2>/dev/null || return 3
        iommu_group_member_devices >>"$igst_out.devices"
        IOMMU_SETTLE_WAITED_S=$(($(get_monotonic_seconds) - igst_t0))
        igst_settled=1
        if ! iommu_group_state_compare "$igst_out.prev" "$igst_out" >"$igst_out.cmp"; then
            igst_settled=0
            IOMMU_SETTLE_CHANGES=$((IOMMU_SETTLE_CHANGES + 1))
            sed "s/^/${IOMMU_SETTLE_WAITED_S}s: /" "$igst_out.cmp" >>"$igst_out.log"
        fi
        rm -f "$igst_out.cmp"
        IOMMU_SETTLE_RPROC=$(remoteproc_transitional_instances | tr '\n' ' ')
        IOMMU_SETTLE_RPROC=${IOMMU_SETTLE_RPROC% }
        if [ -n "$IOMMU_SETTLE_RPROC" ]; then
            igst_settled=0
            printf '%ss: remoteproc transitional: %s\n' "$IOMMU_SETTLE_WAITED_S" "$IOMMU_SETTLE_RPROC" >>"$igst_out.log"
        fi
        if [ "$igst_settled" -eq 1 ]; then
            igst_rc=0
            break
        fi
        [ "$IOMMU_SETTLE_WAITED_S" -ge "$igst_timeout" ] && break
    done
    sort -u "$igst_out.devices" >"$igst_out.devices.tmp" 2>/dev/null &&
        mv -f "$igst_out.devices.tmp" "$igst_out.devices"
    return "$igst_rc"
}

# iommu_block_device_candidates
# Print "<device-node>|<sysfs-block-dir>|<dma-device-dir>|<group-id>|<driver>"
# for every whole, non-virtual block device of at least 64 MiB whose DMA
# controller (the nearest sysfs ancestor with an iommu_group link, such as a
# UFS, SDHCI or NVMe controller) is in an IOMMU group, so reads from it are
# device DMA through that group. <driver> is the controller's bound driver
# or "unbound". Readability is left to the caller's probe read, for example
# block_read_load_start, so a caller can fall back to the next candidate.
# Read-only. Returns 0 when a candidate is printed, 1 when none is.
iommu_block_device_candidates() {
    ibdc_found=1
    for ibdc_block in /sys/class/block/*; do
        [ -e "$ibdc_block/partition" ] && continue
        ibdc_sys=$(readlink -f "$ibdc_block" 2>/dev/null) || continue
        case "$ibdc_sys" in
            */virtual/*) continue ;;
        esac
        ibdc_node="/dev/${ibdc_block##*/}"
        [ -b "$ibdc_node" ] || continue
        ibdc_size=$(cat "$ibdc_sys/size" 2>/dev/null)
        is_unsigned_number "$ibdc_size" || continue
        [ "$ibdc_size" -ge 131072 ] || continue
        ibdc_dir=${ibdc_sys%/*}
        while [ -n "$ibdc_dir" ] && [ "$ibdc_dir" != /sys ]; do
            if [ -L "$ibdc_dir/iommu_group" ]; then
                ibdc_group=$(readlink -f "$ibdc_dir/iommu_group" 2>/dev/null) || break
                ibdc_driver=$(platform_device_driver_name "$ibdc_dir") || ibdc_driver="unbound"
                printf '%s|%s|%s|%s|%s\n' "$ibdc_node" "$ibdc_sys" "$ibdc_dir" "${ibdc_group##*/}" "$ibdc_driver"
                ibdc_found=0
                break
            fi
            ibdc_dir=${ibdc_dir%/*}
        done
    done
    return "$ibdc_found"
}

# iommu_dt_stream_ids <dt-node>
# Print "<stream-id> <mask>" as 0x-prefixed 32-bit hex for each iommus entry
# of a runtime DT node. Each entry's length comes from the provider's
# #iommu-cells, found through its phandle; a one-cell specifier prints mask
# 0x00000000. Returns 0 when at least one entry is printed, 1 when the node has
# no iommus or an entry's provider or length cannot be resolved, 3 for bad input.
iommu_dt_stream_ids() {
    [ -d "${1:-}" ] || return 3
    idsi_hex=$(dt_property_hex "$1" iommus) || return 1
    [ -n "$idsi_hex" ] || return 1
    idsi_root=$(dt_runtime_root) || return 1
    # IOMMU providers sit near the DT root, a bounded depth keeps this cheap.
    idsi_providers=$(find "$idsi_root" -maxdepth 3 -name '#iommu-cells' 2>/dev/null |
        while IFS= read -r idsi_file; do
            idsi_node=${idsi_file%/*}
            idsi_phandle=$(dt_property_hex "$idsi_node" phandle) || continue
            idsi_cells=$(dt_property_hex "$idsi_node" '#iommu-cells') || continue
            printf '%s %d\n' "$idsi_phandle" "0x$idsi_cells"
        done)
    [ -n "$idsi_providers" ] || return 1
    printf '%s\n' "$idsi_hex" | awk -v providers="$idsi_providers" '
        BEGIN {
            n = split(providers, line, "\n")
            for (i = 1; i <= n; i++) {
                split(line[i], f, " ")
                cells[f[1]] = f[2] + 0
            }
        }
        {
            len = length($0)
            if (len == 0 || len % 8) exit 1
            pos = 1
            found = 0
            while (pos <= len) {
                ph = substr($0, pos, 8)
                pos += 8
                if (!(ph in cells)) exit 1
                c = cells[ph]
                if (c < 1 || pos + 8 * c - 1 > len) exit 1
                mask = (c >= 2) ? substr($0, pos + 8, 8) : "00000000"
                printf "0x%s 0x%s\n", substr($0, pos, 8), mask
                pos += 8 * c
                found = 1
            }
            exit !found
        }
    '
}

# smmu_context_fault_lines <kernel-log-file> [<stream-id> <mask>]
# Print the arm-smmu context fault lines ("Unhandled context fault" and the
# matching "FSR = ..., SID=" line) in a saved kernel log. With a stream ID,
# print only faults whose reported cbfrsynra/SID (bits 15:0) matches it under
# the mask. Returns 0 when a line is printed, 1 when none, 3 for bad input.
smmu_context_fault_lines() {
    [ -r "${1:-}" ] || return 3
    scfl_found=1
    scfl_lines=$(grep -E 'Unhandled context fault|FSR *= .*SID=0x' "$1" 2>/dev/null) || return 1
    scfl_tmp=$(printf '%s\n' "$scfl_lines" | awk '
        {
            v = ""
            if (match($0, /cbfrsynra=0x[0-9a-fA-F]+/)) {
                v = substr($0, RSTART + 10, RLENGTH - 10)
            } else if (match($0, /SID=0x[0-9a-fA-F]+/)) {
                v = substr($0, RSTART + 4, RLENGTH - 4)
            }
            print (v == "" ? "-" : v) "|" $0
        }')
    while IFS= read -r scfl_entry; do
        [ -n "$scfl_entry" ] || continue
        scfl_value=${scfl_entry%%|*}
        if [ -n "${2:-}" ]; then
            [ "$scfl_value" != "-" ] || continue
            [ $(( (scfl_value ^ $2) & ~${3:-0} & 0xffff )) -eq 0 ] || continue
        fi
        printf '%s\n' "${scfl_entry#*|}"
        scfl_found=0
    done <<EOF
$scfl_tmp
EOF
    return "$scfl_found"
}

# smmu_kernel_fault_lines <kernel-log-file> [<exclude-file>...]
# Print the IOMMU fault and hang reports in a saved kernel log that the
# generic scan_dmesg_errors wording misses, from lines logged by an smmu or
# iommu device: arm-smmu context faults ("Unhandled context fault", the
# "FSR = ..., SID=" line), global faults ("Blocked unknown Stream ID",
# "Unexpected global fault" and the "GFSR" line), TLB sync and ATOS
# timeouts, arm-smmu-v3 events, global errors, Service Failure Mode and
# queue overflows, and qcom_iommu TLB sync timeouts. Lines present verbatim
# in an exclude file, such as a baseline capture taken before the operation
# or errors already reported, are left out, and each line prints once.
# Returns 0 when a line is printed, 1 when none is, and 3 for an unreadable
# log or exclude file.
smmu_kernel_fault_lines() {
    [ -r "${1:-}" ] || return 3
    skfl_log=$1
    shift
    for skfl_file in "$@"; do
        [ -r "$skfl_file" ] || return 3
    done
    grep -E -- '(smmu|iommu)[^:]*:.*(Unhandled context fault|FSR *= .*SID=0x|Blocked unknown Stream ID|Unexpected global fault|GFSR 0x|TLB sync timed out|timeout waiting for TLB SYNC|iova to phys timed out|translation fault!|event 0x[0-9a-f]+ received|unexpected global error reported|Service Failure Mode|CMDQ timeout|EVTQ overflow|(EVTQ|PRIQ) write aborted)' "$skfl_log" |
        SKFL_EXCLUDE_FILES=$(printf '%s\n' "$@") awk '
            BEGIN {
                n = split(ENVIRON["SKFL_EXCLUDE_FILES"], file, "\n")
                for (i = 1; i <= n; i++) {
                    if (file[i] == "") continue
                    while ((getline line < file[i]) > 0) skip[line] = 1
                    close(file[i])
                }
            }
            !($0 in skip) && !seen[$0]++ { print; found = 1 }
            END { exit !found }
        '
}

# kernel_modules_for_modalias <modalias>
# Prints kernel module candidates resolved from the running image's alias
# database. Returns 0 when candidates are found, 1 when no alias matches, 2
# when alias resolution is unavailable, and 3 for an empty modalias.
kernel_modules_for_modalias() {
    kmfm_modalias="$1"
    [ -n "$kmfm_modalias" ] || return 3
    command -v modprobe >/dev/null 2>&1 || return 2

    kmfm_modules=$(modprobe -R "$kmfm_modalias" 2>/dev/null | awk 'NF && !seen[$0]++')
    [ -n "$kmfm_modules" ] || return 1
    printf '%s\n' "$kmfm_modules"
}

# kernel_module_runtime_origin <module-name>
# Prints builtin, loaded, or the module file reported by the running image.
# Returns 1 when the optional runtime metadata is unavailable.
kernel_module_runtime_origin() {
    kmro_module="$1"
    [ -n "$kmro_module" ] || return 3

    if command -v modinfo >/dev/null 2>&1; then
        kmro_filename=$(modinfo -F filename "$kmro_module" 2>/dev/null || true)
        case "$kmro_filename" in
            '(builtin)')
                printf '%s\n' "builtin"
                return 0
                ;;
            '')
                ;;
            *)
                printf '%s\n' "module:$kmro_filename"
                return 0
                ;;
        esac
    fi

    if is_module_loaded "$kmro_module"; then
        printf '%s\n' "loaded"
        return 0
    fi
    kmro_sysname=$(printf '%s' "$kmro_module" | tr '-' '_')
    if [ -d "/sys/module/$kmro_sysname" ]; then
        printf '%s\n' "builtin"
        return 0
    fi

    return 1
}

# interconnect_debugfs_dir
# Prints the ICC debugfs directory when its graph and summary are readable.
# Returns 0 when available, otherwise 1.
interconnect_debugfs_dir() {
    for iccd_debug_root in /sys/kernel/debug /debug; do
        iccd_candidate="$iccd_debug_root/interconnect"
        if [ -r "$iccd_candidate/interconnect_summary" ] &&
           [ -r "$iccd_candidate/interconnect_graph" ]; then
            printf '%s\n' "$iccd_candidate"
            return 0
        fi
    done

    return 1
}

# interconnect_summary_consumer_rows <summary-file> <consumer-ere>
# Print "<consumer> <node> <avg-kBps> <peak-kBps>" for every interconnect
# request whose consumer device name fully matches the extended regular
# expression <consumer-ere>, from one interconnect_summary snapshot. The core
# prints node lines from column 0 as "<node> <avg> <peak>" and the requests on
# that node indented as "<device> <tag> <avg> <peak>", so a path request is
# listed once per node of its path. Escape dots in device names ("90b6400\.pmu").
# Returns 0 when a request matches, 1 when none does, 3 for an unreadable
# summary or an empty expression.
interconnect_summary_consumer_rows() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    # ENVIRON keeps the expression as written, -v would expand its escapes.
    ISCR_WANT="^(${2})\$" awk '
        BEGIN {
            want = ENVIRON["ISCR_WANT"]
        }
        /^[^[:space:]]/ {
            node = (NF == 3) ? $1 : ""
            next
        }
        node != "" && NF == 4 && $1 ~ want &&
        $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            print $1, node, $3, $4
            found = 1
        }
        END {
            exit !found
        }
    ' "$1"
}

# interconnect_summary_consumer_peaks <summary-file> <consumer-ere>
# Print "<consumer> <peak-kBps>" once per matching consumer, the highest peak
# among its interconnect_summary_consumer_rows. One path request carries the
# same vote on every node of that path, so for a single-path consumer such as
# a BWMON device this is its current vote. Returns as
# interconnect_summary_consumer_rows.
interconnect_summary_consumer_peaks() {
    iscp_rows=$(interconnect_summary_consumer_rows "$@") || return $?
    printf '%s\n' "$iscp_rows" | awk '
        !($1 in peak) {
            order[++n] = $1
            peak[$1] = $4
        }
        $4 + 0 > peak[$1] + 0 {
            peak[$1] = $4
        }
        END {
            for (i = 1; i <= n; i++) {
                print order[i], peak[order[i]]
            }
        }
    '
}

# interconnect_summary_node_peaks <summary-file> <consumer-ere>
# Print "<node> <peak-kBps>" for every interconnect node that carries a request
# from a consumer whose device name fully matches <consumer-ere>, with the
# node's aggregated peak from its node line, in summary order. The aggregate
# is what the provider programs, so comparing it with the consumer peaks of
# interconnect_summary_consumer_rows shows whether a vote was dropped.
# Returns 0 when a node is printed, 1 when none is, 3 for an unreadable
# summary or an empty expression.
interconnect_summary_node_peaks() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    ISNP_WANT="^(${2})\$" awk '
        BEGIN {
            want = ENVIRON["ISNP_WANT"]
        }
        /^[^[:space:]]/ {
            node = ""
            if (NF == 3 && $3 ~ /^[0-9]+$/) {
                node = $1
                node_peak = $3
            }
            next
        }
        node != "" && NF == 4 && $1 ~ want && !(node in seen) {
            seen[node] = 1
            print node, node_peak
            found = 1
        }
        END {
            exit !found
        }
    ' "$1"
}

# devfreq_devices_by_governor <governor>
# Print each /sys/class/devfreq device directory whose governor reads
# <governor>, one per line. The class root is DEVFREQ_CLASS_ROOT when set
# (e.g. for a test fixture). Returns 0 when one is found, 1 when none is,
# 3 for an empty governor name.
devfreq_devices_by_governor() {
    [ -n "${1:-}" ] || return 3
    ddbg_found=1
    for ddbg_dev in "${DEVFREQ_CLASS_ROOT:-/sys/class/devfreq}"/*; do
        [ -r "$ddbg_dev/governor" ] || continue
        [ "$(read_first_line "$ddbg_dev/governor")" = "$1" ] || continue
        printf '%s\n' "$ddbg_dev"
        ddbg_found=0
    done
    return "$ddbg_found"
}

# devfreq_max_available_freq <devfreq-dir>
# Print the highest frequency in the device's available_frequencies, the top
# operating point it can report. Returns 1 when the list is unreadable or empty.
devfreq_max_available_freq() {
    [ -r "${1:-}/available_frequencies" ] || return 1
    tr ' ' '\n' <"$1/available_frequencies" 2>/dev/null | awk '
        $1 ~ /^[0-9]+$/ && (!found || $1 + 0 > max + 0) {
            max = $1
            found = 1
        }
        END {
            if (!found) {
                exit 1
            }
            print max
        }
    '
}

# devfreq_trans_stat_parse <trans_stat-file>
# Parse a devfreq trans_stat table and print "<field> <value>" lines:
# "freqs <f1> ..." (the header frequencies), "rows <n>" (table rows),
# "row_freqs <f1> ..." (row frequencies in order), "current <freq>" (the row
# marked '*', the last frequency devfreq set, or "none"), "marked <n>" (rows
# marked '*'), "total <n>" (the "Total transition" line, or "none"),
# "trans_sum <n>" (the sum of the table counts), "diag_sum <n>" (counts from
# a frequency to itself), "time_ms <n>" (the sum of the time(ms) column) and
# "header_ok <0|1>", 1 when the header lists the row frequencies. The kernel
# prints every header frequency as %10lu, so frequencies of 10 digits (1 GHz
# and above in Hz) run together and header_ok reads 0; the rows, whose
# frequency ends at ":", still parse. Returns 0 when parsed, 1 when the file
# is unreadable or empty (trans_stat reads empty when devfreq cannot update
# the statistics, e.g. when its last frequency is not in the table), 2 when
# the table is malformed and 3 when it reads "Not Supported.".
devfreq_trans_stat_parse() {
    [ -r "${1:-}" ] || return 1
    dtsp_text=$(cat "$1" 2>/dev/null) || return 1
    [ -n "$dtsp_text" ] || return 1
    case "$dtsp_text" in
        "Not Supported."*) return 3 ;;
    esac
    printf '%s\n' "$dtsp_text" | awk '
        NR == 1 {
            if ($0 !~ /From[ ]*:[ ]*To/) {
                bad = 1
            }
            next
        }
        NR == 2 {
            if ($1 != ":" || $NF != "time(ms)") {
                bad = 1
            }
            for (i = 2; i < NF; i++) {
                freqs = freqs " " $i
                nfreq++
            }
            next
        }
        /^Total transition : [0-9]+$/ {
            total = $NF
            next
        }
        /^[* ] *[0-9]+:/ {
            mark = substr($0, 1, 1)
            line = substr($0, 2)
            freq = line
            sub(/:.*/, "", freq)
            gsub(/ /, "", freq)
            sub(/^[^:]*:/, "", line)
            n = split(line, f, " ")
            if (rows > 0 && n != cols) {
                bad = 1
            }
            cols = n
            rows++
            row_freqs = row_freqs " " freq
            if (mark == "*") {
                marked++
                current = freq
            }
            for (i = 1; i < n; i++) {
                trans_sum += f[i]
                if (i == rows) {
                    diag_sum += f[i]
                }
            }
            time_ms += f[n]
            next
        }
        NF > 0 {
            bad = 1
        }
        END {
            printf "freqs%s\nrows %d\nrow_freqs%s\ncurrent %s\nmarked %d\n", freqs, rows, row_freqs, (current == "" ? "none" : current), marked
            printf "total %s\ntrans_sum %d\ndiag_sum %d\ntime_ms %d\n", (total == "" ? "none" : total), trans_sum, diag_sum, time_ms
            printf "header_ok %d\n", (freqs == row_freqs)
            if (bad || rows == 0 || cols != rows + 1) {
                exit 2
            }
        }
    '
}

# devfreq_trans_stat_field <parsed> <field>
# Print the value of <field> from devfreq_trans_stat_parse output <parsed>.
# Returns 1 when the field is absent.
devfreq_trans_stat_field() {
    printf '%s\n' "$1" | awk -v k="$2" '
        $1 == k {
            sub(/^[^ ]+ ?/, "")
            print
            found = 1
            exit
        }
        END {
            exit !found
        }
    '
}

# ---------------------------------------------------------------------------
# SoC Infra helpers
# ---------------------------------------------------------------------------

# socinfra_debugfs_root
# Prints the mounted debugfs root (/sys/kernel/debug or /debug).
# Returns: 0 when found, 1 when debugfs is not mounted or not readable.
socinfra_debugfs_root() {
    for sdr_root in /sys/kernel/debug /debug; do
        if [ -d "$sdr_root" ] && [ -r "$sdr_root" ] &&
           grep -q " $sdr_root debugfs " /proc/mounts 2>/dev/null; then
            printf '%s\n' "$sdr_root"
            return 0
        fi
    done
    return 1
}

# socinfo_require_driver
# Establish that the Qualcomm socinfo driver applies and is bound. The smem
# driver registers the "qcom-socinfo" platform device (drivers/soc/qcom/smem.c),
# and drivers/soc/qcom/socinfo.c binds to it and registers the soc device.
# A modular driver is loaded when needed; SOCINFO_MODULE_LOADED=1 then records
# that this call loaded it. Sets SOCINFO_REASON and SOCINFO_PLATFORM_DEVICE.
# Returns: 0 bound, 2 not applicable (no enabled qcom,smem DT node), 1 failure.
# shellcheck disable=SC2034 # SOCINFO_* results are read by the socinfo runners.
socinfo_require_driver() {
    SOCINFO_REASON=""
    SOCINFO_PLATFORM_DEVICE="/sys/bus/platform/devices/qcom-socinfo"
    SOCINFO_MODULE_LOADED=${SOCINFO_MODULE_LOADED:-0}
    if ! srd_smem=$(dt_list_compatible_nodes 'qcom,smem' fixed 2>/dev/null | head -n 1) ||
       [ -z "$srd_smem" ]; then
        SOCINFO_REASON="No enabled qcom,smem node in the runtime device tree, the Qualcomm socinfo interface does not apply"
        return 2
    fi
    log_info "[socinfo] smem DT node: $srd_smem"
    srd_cfg=$(kernel_config_state CONFIG_QCOM_SOCINFO 2>/dev/null || printf '%s\n' unknown)
    log_info "[socinfo] CONFIG_QCOM_SOCINFO=$srd_cfg"
    if [ ! -e "$SOCINFO_PLATFORM_DEVICE" ]; then
        SOCINFO_REASON="The qcom-socinfo platform device is missing although qcom,smem is enabled, the smem driver did not probe or did not register socinfo (check CONFIG_QCOM_SMEM and smem probe errors)"
        return 1
    fi
    if ! srd_drv=$(platform_device_driver_name "$SOCINFO_PLATFORM_DEVICE"); then
        case "$srd_cfg" in
            m|unknown)
                if command -v modprobe >/dev/null 2>&1 && modprobe socinfo >/dev/null 2>&1; then
                    SOCINFO_MODULE_LOADED=1
                    log_info "[socinfo] Loaded the socinfo module"
                fi
                ;;
        esac
        if ! srd_drv=$(platform_device_driver_name "$SOCINFO_PLATFORM_DEVICE"); then
            case "$srd_cfg" in
                y) SOCINFO_REASON="CONFIG_QCOM_SOCINFO=y but qcom-socinfo is not bound to a driver, check the kernel log for socinfo probe errors" ;;
                m) SOCINFO_REASON="CONFIG_QCOM_SOCINFO=m but the socinfo module could not be loaded or did not bind, install the matching kernel modules" ;;
                unknown) SOCINFO_REASON="qcom-socinfo is not bound and modprobe socinfo failed, the kernel config is unreadable" ;;
                *) SOCINFO_REASON="Qualcomm smem is present but CONFIG_QCOM_SOCINFO=$srd_cfg, enable CONFIG_QCOM_SOCINFO to expose the SoC identity" ;;
            esac
            return 1
        fi
    fi
    if [ "$srd_drv" != "qcom-socinfo" ]; then
        SOCINFO_REASON="qcom-socinfo is bound to an unexpected driver: $srd_drv"
        return 1
    fi
    return 0
}

# socinfo_driver_rebind [driver-dir] [qcom_socinfo-debugfs-dir]
# Unbind the qcom-socinfo platform device from its driver and bind it again,
# which runs qcom_socinfo_remove() and qcom_socinfo_probe(): probe reads the
# SMEM socinfo item again and registers a new soc device. The Snapdragon soc
# device must disappear after the unbind, with [qcom_socinfo-debugfs-dir]
# when given, and both must be registered again after the bind. <driver-dir>
# defaults to /sys/bus/platform/drivers/qcom-socinfo. Sets SOCINFO_SOC_DIR to
# the new soc device, SOCINFO_REBIND_PENDING to 1 while this call left the
# device unbound and SOCINFO_REASON on failure. Returns 0 on success, 1 on
# failure.
# shellcheck disable=SC2034 # SOCINFO_* results are read by the socinfo runners.
socinfo_driver_rebind() {
    sdr_drv=${1:-/sys/bus/platform/drivers/qcom-socinfo}
    sdr_dbg=${2:-}
    SOCINFO_REASON=""
    SOCINFO_SOC_DIR=""
    if ! printf 'qcom-socinfo\n' >"$sdr_drv/unbind" 2>/dev/null; then
        SOCINFO_REASON="unbinding qcom-socinfo through $sdr_drv/unbind failed"
        return 1
    fi
    SOCINFO_REBIND_PENDING=1
    if socinfo_find_soc_device /sys/bus/soc/devices >/dev/null; then
        SOCINFO_REASON="the Snapdragon soc device remained after unbinding qcom-socinfo"
        return 1
    fi
    if [ -n "$sdr_dbg" ] && [ -e "$sdr_dbg" ]; then
        SOCINFO_REASON="$sdr_dbg remained after unbinding qcom-socinfo"
        return 1
    fi
    if ! printf 'qcom-socinfo\n' >"$sdr_drv/bind" 2>/dev/null; then
        SOCINFO_REASON="rebinding qcom-socinfo through $sdr_drv/bind failed"
        return 1
    fi
    SOCINFO_REBIND_PENDING=0
    if ! SOCINFO_SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices); then
        SOCINFO_REASON="no Snapdragon soc device was registered after rebinding qcom-socinfo"
        return 1
    fi
    if [ -n "$sdr_dbg" ] && [ ! -d "$sdr_dbg" ]; then
        SOCINFO_REASON="$sdr_dbg was not created again after rebinding qcom-socinfo"
        return 1
    fi
    return 0
}

# socinfo_driver_restore [driver-dir]
# Cleanup for tests that rebind qcom-socinfo: bind the platform device again
# when socinfo_driver_rebind left it unbound (SOCINFO_REBIND_PENDING=1), and
# unload the socinfo module only when socinfo_require_driver loaded it
# (SOCINFO_MODULE_LOADED=1) and the device is bound again. Returns 1 when
# the device could not be bound again.
socinfo_driver_restore() {
    sdre_drv=${1:-/sys/bus/platform/drivers/qcom-socinfo}
    if [ "${SOCINFO_REBIND_PENDING:-0}" -eq 1 ]; then
        if printf 'qcom-socinfo\n' >"$sdre_drv/bind" 2>/dev/null ||
           [ -L "${SOCINFO_PLATFORM_DEVICE:-/sys/bus/platform/devices/qcom-socinfo}/driver" ]; then
            SOCINFO_REBIND_PENDING=0
        else
            log_fail "Could not bind qcom-socinfo to its driver again"
            return 1
        fi
    fi
    if [ "${SOCINFO_MODULE_LOADED:-0}" -eq 1 ]; then
        SOCINFO_MODULE_LOADED=0
        modprobe -r socinfo >/dev/null 2>&1 || log_warn "The socinfo module loaded by this test could not be unloaded"
    fi
    return 0
}

# socinfo_find_soc_device <soc-bus-devices-dir>
# Print the soc device directory registered by the Qualcomm socinfo driver,
# identified by the family string that socinfo.c sets ("Snapdragon"). Other
# soc devices, such as the Arm SMCCC SOC_ID one ("jep106:..."), are ignored.
# Returns 1 when no such device exists.
socinfo_find_soc_device() {
    for sfsd_dev in "$1"/soc*; do
        [ -r "$sfsd_dev/family" ] || continue
        sfsd_family=$(cat "$sfsd_dev/family" 2>/dev/null || true)
        if [ "$sfsd_family" = "Snapdragon" ]; then
            readlink -f "$sfsd_dev" 2>/dev/null || printf '%s\n' "$sfsd_dev"
            return 0
        fi
    done
    return 1
}

# socinfo_read_value <file>
# Print the single-line value of a sysfs or debugfs attribute.
# Returns 1 when the file is unreadable, empty or has more than one line.
socinfo_read_value() {
    [ -r "$1" ] || return 1
    srv_val=$(cat "$1" 2>/dev/null) || return 1
    [ -n "$srv_val" ] || return 1
    case "$srv_val" in
        *"
"*) return 1 ;;
    esac
    printf '%s\n' "$srv_val"
}

# socinfo_format_version <qcom_socinfo-debugfs-dir>
# Print the socinfo format as "MAJOR MINOR" from info_fmt, which socinfo.c
# exposes with debugfs_create_x32 as 0x%08x (major in the upper 16 bits).
# Returns 1 when info_fmt is unreadable or malformed.
socinfo_format_version() {
    sfv_raw=$(socinfo_read_value "$1/info_fmt") || return 1
    case "$sfv_raw" in
        0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
        *) return 1 ;;
    esac
    sfv_hex=${sfv_raw#0x}
    sfv_major=$(printf '%s\n' "$sfv_hex" | cut -c1-4)
    sfv_minor=$(printf '%s\n' "$sfv_hex" | cut -c5-8)
    printf '%d %d\n' "0x$sfv_major" "0x$sfv_minor"
}

# socinfo_expected_debugfs_files <major> <minor>
# Print the debugfs entries socinfo_debugfs_init() creates for a format,
# following its version switch in drivers/soc/qcom/socinfo.c (formats 0.1 to
# 0.23). pmic_model_array is omitted because its creation also depends on the
# SMEM item size. Returns 2 for a format that switch does not handle, in which
# case the driver creates only info_fmt and the image version directories.
socinfo_expected_debugfs_files() {
    [ "$1" -eq 0 ] || return 2
    [ "$2" -ge 1 ] && [ "$2" -le 23 ] || return 2
    sedf_min=$2
    [ "$sedf_min" -ge 20 ] && printf '%s\n' raw_package_type
    [ "$sedf_min" -ge 19 ] && printf '%s\n' num_func_clusters boot_cluster boot_core
    [ "$sedf_min" -ge 17 ] && printf '%s\n' oem_variant
    [ "$sedf_min" -ge 16 ] && printf '%s\n' feature_code pcode
    [ "$sedf_min" -ge 15 ] && printf '%s\n' nmodem_supported
    [ "$sedf_min" -ge 14 ] && printf '%s\n' num_clusters ncluster_array_offset num_subset_parts nsubset_parts_array_offset
    [ "$sedf_min" -ge 13 ] && printf '%s\n' nproduct_id chip_id
    [ "$sedf_min" -ge 12 ] && printf '%s\n' chip_family raw_device_family raw_device_number
    [ "$sedf_min" -ge 9 ] && printf '%s\n' foundry_id
    [ "$sedf_min" -ge 7 ] && printf '%s\n' pmic_model pmic_die_rev
    [ "$sedf_min" -ge 6 ] && printf '%s\n' hardware_platform_subtype
    [ "$sedf_min" -ge 5 ] && printf '%s\n' accessory_chip
    [ "$sedf_min" -ge 4 ] && printf '%s\n' platform_version
    [ "$sedf_min" -ge 3 ] && printf '%s\n' hardware_platform
    [ "$sedf_min" -ge 2 ] && printf '%s\n' raw_version
    printf '%s\n' build_id
    return 0
}

# socinfo_debugfs_value_kind <entry>
# Print how socinfo.c formats a debugfs entry: hex for debugfs_create_x32
# entries, u32 for debugfs_create_u32 entries and text for seq_file entries.
socinfo_debugfs_value_kind() {
    case "$1" in
        info_fmt|chip_family|raw_device_family|raw_device_number) printf '%s\n' hex ;;
        build_id|chip_id|pmic_model|pmic_die_rev|pmic_model_array) printf '%s\n' text ;;
        *) printf '%s\n' u32 ;;
    esac
}

# socinfo_live_smem_entries <path-list-file> <qcom_socinfo-debugfs-dir>
# Print on one line, space separated, the top-level debugfs entries of a path list that
# socinfo.c reads from SMEM on every read: the seq_file entries (build_id,
# chip_id, pmic_model, pmic_die_rev, pmic_model_array) show the SMEM item
# itself. The soc device attributes and the u32/x32 entries are copies taken
# at probe. Prints nothing without a debugfs directory.
socinfo_live_smem_entries() {
    [ -n "${2:-}" ] && [ -r "${1:-}" ] || return 0
    slse_out=""
    while IFS= read -r slse_file; do
        case "$slse_file" in
            "$2"/*) slse_name=${slse_file#"$2"/} ;;
            *) continue ;;
        esac
        case "$slse_name" in
            */*) continue ;;
        esac
        [ "$(socinfo_debugfs_value_kind "$slse_name")" = text ] && slse_out="$slse_out $slse_name"
    done <"$1"
    [ -z "$slse_out" ] || printf '%s\n' "${slse_out# }"
    return 0
}

# socinfo_value_well_formed <hex|u32|text> <value>
# Return 0 when a value matches its socinfo.c output format: 0x%08x for hex,
# a decimal not above 4294967295 for u32, printable characters for text.
socinfo_value_well_formed() {
    case "$1" in
        hex)
            case "$2" in
                0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) return 0 ;;
            esac
            return 1
            ;;
        u32)
            is_unsigned_number "$2" || return 1
            [ "${#2}" -le 10 ] || return 1
            awk -v v="$2" 'BEGIN { exit !(v + 0 <= 4294967295) }'
            ;;
        text)
            [ -n "$2" ] || return 1
            ! printf '%s' "$2" | LC_ALL=C grep -q '[^[:print:]]'
            ;;
        *)
            return 1
            ;;
    esac
}

# socinfo_dt_msm_ids <dt-root>
# Print every 32-bit cell of the root qcom,msm-id property, one decimal value
# per line. Bootloaders use it to pick a DTB for the SoC id. Returns 1 when
# the property is absent or not a whole number of cells.
socinfo_dt_msm_ids() {
    [ -r "$1/qcom,msm-id" ] || return 1
    od -An -v -tu1 "$1/qcom,msm-id" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            if (n == 0 || n % 4) exit 1
            for (i = 0; i < n; i += 4) printf "%d\n", ((b[i] * 256 + b[i + 1]) * 256 + b[i + 2]) * 256 + b[i + 3]
        }
    '
}

# socinfo_attribute_files <soc-device-dir> [qcom_socinfo-debugfs-dir]
# Print every readable regular file of the socinfo soc device (family,
# machine, soc_id, revision, serial_number, uevent) and, when a debugfs
# directory is given, of qcom_socinfo and its image version directories,
# one path per line. Directories and symlinks such as subsystem are skipped.
socinfo_attribute_files() {
    for saf_file in "$1"/*; do
        [ -f "$saf_file" ] && [ ! -L "$saf_file" ] && [ -r "$saf_file" ] && printf '%s\n' "$saf_file"
    done
    [ -n "${2:-}" ] && [ -d "$2" ] || return 0
    for saf_file in "$2"/* "$2"/*/*; do
        [ -f "$saf_file" ] && [ -r "$saf_file" ] && printf '%s\n' "$saf_file"
    done
    return 0
}

# socinfo_attribute_snapshot <path-list-file> [soc-device-dir]
# Read every file listed in <path-list-file> once, each with its own open,
# and print "<path><TAB><value>". Paths below [soc-device-dir] are printed as
# "soc/<name>", so snapshots compare equal when a rebind registers the soc
# device under another socN index. Newlines inside a value
# (pmic_model_array) are printed as '|', and an unreadable file prints
# "<read-error>".
socinfo_attribute_snapshot() {
    sas_soc=${2:-}
    while IFS= read -r sas_file; do
        [ -n "$sas_file" ] || continue
        sas_key=$sas_file
        if [ -n "$sas_soc" ]; then
            case "$sas_file" in
                "$sas_soc"/*) sas_key="soc/${sas_file#"$sas_soc"/}" ;;
            esac
        fi
        if sas_val=$(cat "$sas_file" 2>/dev/null); then
            case "$sas_val" in
                *"
"*)
                    sas_val=$(printf '%s' "$sas_val" | tr '\n' '|')
                    ;;
            esac
        else
            sas_val="<read-error>"
        fi
        printf '%s\t%s\n' "$sas_key" "$sas_val"
    done <"$1"
}

# socinfo_snapshot_mismatches <reference-snapshot> <samples-file> [debugfs-dir]
# Compare snapshots written by socinfo_attribute_snapshot against a reference.
# <samples-file> holds one or more snapshots, each starting with a line
# "#sample <id>". Prints one line per difference:
#   "<kind><TAB><sample-id><TAB><path><TAB><value>"
# where kind is "image" for files below an image version directory of
# <debugfs-dir> (SMEM_IMAGE_VERSION_TABLE, written by the remote images
# themselves), "fixed" for every other attribute, and "missing" when a sample
# lacks reference paths (the value field then holds the count). Also prints
# "samples<TAB><count>" as the last line. Returns 1 when a file is unreadable.
socinfo_snapshot_mismatches() {
    [ -r "$1" ] && [ -r "$2" ] || return 1
    awk -F '\t' -v ref="$1" -v dbg="${3:-}" '
        function kind(p,    rest) {
            if (dbg != "" && substr(p, 1, length(dbg) + 1) == dbg "/") {
                rest = substr(p, length(dbg) + 2)
                if (rest ~ /\//) {
                    return "image"
                }
            }
            return "fixed"
        }
        function close_sample() {
            if (sample != "" && seen < nref) {
                printf "missing\t%s\t-\t%d\n", sample, nref - seen
            }
        }
        BEGIN {
            while ((getline line < ref) > 0) {
                t = index(line, "\t")
                if (t == 0) {
                    continue
                }
                rv[substr(line, 1, t - 1)] = substr(line, t + 1)
                nref++
            }
        }
        /^#sample / {
            close_sample()
            sample = substr($0, 9)
            seen = 0
            count++
            next
        }
        {
            t = index($0, "\t")
            if (t == 0) {
                next
            }
            p = substr($0, 1, t - 1)
            v = substr($0, t + 1)
            if (p in rv) {
                seen++
                if (rv[p] != v) {
                    printf "%s\t%s\t%s\t%s\n", kind(p), sample, p, v
                }
            } else {
                printf "%s\t%s\t%s\t%s\n", kind(p), sample, p, v
            }
        }
        END {
            close_sample()
            printf "samples\t%d\n", count
        }
    ' "$2"
}

# debugfs_root_mount_owned
# Print a mounted debugfs root. When none is mounted, mount debugfs on
# /sys/kernel/debug and set DEBUGFS_MOUNTED_BY_TEST=1 so the caller's cleanup
# can call debugfs_release_owned_mount. Returns 1 when debugfs is unavailable.
# Call without command substitution to keep the ownership flag, the root is
# returned in DEBUGFS_ROOT.
# shellcheck disable=SC2317
debugfs_root_mount_owned() {
    DEBUGFS_ROOT=""
    if DEBUGFS_ROOT=$(socinfra_debugfs_root); then
        return 0
    fi
    [ -d /sys/kernel/debug ] || return 1
    command -v mount >/dev/null 2>&1 || return 1
    mount -t debugfs debugfs /sys/kernel/debug >/dev/null 2>&1 || return 1
    # shellcheck disable=SC2034 # Read by debugfs_release_owned_mount.
    DEBUGFS_MOUNTED_BY_TEST=1
    # shellcheck disable=SC2034 # Read by the caller.
    DEBUGFS_ROOT=/sys/kernel/debug
    return 0
}

# debugfs_release_owned_mount
# Unmount debugfs only when debugfs_root_mount_owned mounted it.
# Returns 1 when the owned mount could not be removed.
# shellcheck disable=SC2317
debugfs_release_owned_mount() {
    [ "${DEBUGFS_MOUNTED_BY_TEST:-0}" -eq 1 ] || return 0
    umount /sys/kernel/debug 2>/dev/null || return 1
    DEBUGFS_MOUNTED_BY_TEST=0
    return 0
}

# arch_timer_rate_hz
# Print the Arm generic timer frequency in Hz. Uses the clock-frequency of the
# arm,armv8-timer (or arm,armv7-timer) DT node when firmware sets one, else the
# rate of the kernel boot line in any form arch_timer_banner parses. Returns 1
# when neither is available.
# shellcheck disable=SC2317
arch_timer_rate_hz() {
    arch_timer_dt_rate_hz || arch_timer_banner_rate_hz ""
}

# arch_timer_dt_rate_hz
# Print the clock-frequency property of the enabled arm,armv8-timer (or
# arm,armv7-timer) DT node in Hz. drivers/clocksource/arm_arch_timer.c uses it
# instead of CNTFRQ_EL0 when it is present. Returns 1 when no timer node has a
# nonzero 32-bit clock-frequency.
# shellcheck disable=SC2317
arch_timer_dt_rate_hz() {
    for atdr_compat in arm,armv8-timer arm,armv7-timer; do
        atdr_node=$(dt_list_compatible_nodes "$atdr_compat" 2>/dev/null | head -n 1)
        [ -n "$atdr_node" ] || continue
        atdr_hex=$(dt_property_hex "$atdr_node" clock-frequency 2>/dev/null) || return 1
        [ "${#atdr_hex}" -eq 8 ] && [ "$((0x$atdr_hex))" -gt 0 ] || return 1
        printf '%s\n' "$((0x$atdr_hex))"
        return 0
    done
    return 1
}

# arch_timer_banner [kernel-log]
# Print "<rate-Hz> <interrupt>" from the boot line arch_timer_banner() logs.
# Kernels print one of these forms:
#   arch_timer: cp15 timer running at 19.20MHz (virt).
#   arch_timer: cp15 timer(s) running at 19.20MHz (virt).
#   arch_timer: cp15 and mmio timer(s) running at 19.20MHz (virt/virt).
# The rate is the arch_timer_rate the kernel registered for the clocksource
# and clockevents, with the 10 kHz resolution of the line; the interrupt is
# the cp15 timer PPI it chose (virt, phys, hyp-phys, hyp-virt or sec-phys,
# the part before "/" in the combined form). Reads [kernel-log]; without it,
# the boot's kernel log from get_kernel_log (journalctl -k -b first, which
# keeps the boot line after it has rotated out of the dmesg ring buffer),
# then dmesg, and the first match wins. Returns 1 when the line is not in
# the log.
# shellcheck disable=SC2317
arch_timer_banner() {
    if [ -n "${1:-}" ]; then
        cat "$1" 2>/dev/null
    else
        get_kernel_log 2>/dev/null
        if command -v dmesg >/dev/null 2>&1; then
            dmesg 2>/dev/null
        fi
    fi | sed -n 's/.*arch_timer: cp15\( and mmio\)\{0,1\} timer\((s)\)\{0,1\} running at \([0-9][0-9]*\.[0-9]*\)MHz *(\([a-z-]*\)[a-z/-]*).*/\3 \4/p' |
        awk 'NR == 1 { printf "%.0f %s\n", $1 * 1000000, $2; found = 1 } END { exit !found }'
}

# arch_timer_banner_rate_hz [kernel-log]
# Print only the rate of arch_timer_banner, in Hz. Returns 1 without the line.
# shellcheck disable=SC2317
arch_timer_banner_rate_hz() {
    atbr_line=$(arch_timer_banner "${1:-}") || return 1
    printf '%s\n' "${atbr_line%% *}"
}

# timer_list_tick_device <cpu> [timer-list-file]
# Print "device=<name> set_next_event=<fn> event_handler=<fn> tick_mode=<n>"
# for the per-CPU tick device of <cpu> in /proc/timer_list (or the given
# file), as kernel/time/timer_list.c print_tickdevice() writes it. A CPU
# without a device prints device=<NULL>. Returns 1 when the file is
# unreadable or lists no tick device for <cpu>, for example an offline CPU.
# shellcheck disable=SC2317
timer_list_tick_device() {
    awk -v cpu="$1" '
        /^Tick Device: mode:/ { mode = $NF; next }
        /^Per CPU device: / { inside = ($NF == cpu); if (inside) { found = 1; tmode = mode }; next }
        /^Broadcast device/ { inside = 0; next }
        !inside { next }
        /^Clock Event Device: / { dev = $0; sub(/^Clock Event Device: /, "", dev); next }
        $1 == "set_next_event:" { sne = $2; next }
        $1 == "event_handler:" { eh = $2; next }
        END {
            if (!found) exit 1
            printf "device=%s set_next_event=%s event_handler=%s tick_mode=%s\n",
                (dev == "" ? "<NULL>" : dev), (sne == "" ? "-" : sne), (eh == "" ? "-" : eh), tmode
        }' "${2:-/proc/timer_list}" 2>/dev/null
}

# cyclictest_histogram_summary <cyclictest-output>
# Summarize the single-thread histogram cyclictest -h <max-us> prints and
# print "samples=N min_us=N avg_us=N p50_us=N p90_us=N p99_us=N p999_us=N
# max_us=N overflows=N early=0|1 p99_over=0|1 p999_over=0|1". "# Total:"
# counts only the in-range buckets, so the samples and the percentile ranks
# include the overflows. A percentile that falls among them reads as the
# histogram size (the first bucket past the last one) and sets its _over
# flag, since its real value is only known to be at least that. cyclictest
# prints the latencies
# unsigned, so a minimum above 2^62 is a wakeup before the expiry (early=1).
# Returns 1 when the output has no histogram total.
# shellcheck disable=SC2317
cyclictest_histogram_summary() {
    awk '
        /^[0-9]+[ \t]+[0-9]+[ \t]*$/ { b[$1 + 0] = $2 + 0; if ($1 + 0 > top) top = $1 + 0; next }
        /^# Total:/ { total = $3 + 0; seen = 1 }
        /^# Min Latencies:/ { min = $4 }
        /^# Avg Latencies:/ { avg = $4 + 0 }
        /^# Max Latencies:/ { max = $4 + 0 }
        /^# Histogram Overflows:/ { over = $4 + 0 }
        function pct(f,   need, acc, i) {
            need = f * (total + over)
            acc = 0
            for (i = 0; i <= top; i++) {
                acc += b[i]
                if (acc >= need) return i
            }
            return -1
        }
        function show(v) { return v < 0 ? top + 1 : v }
        END {
            if (!seen || total <= 0) exit 1
            early = (length(min) > 18 || min + 0 > 4611686018427387904) ? 1 : 0
            p50 = pct(0.5); p90 = pct(0.9); p99 = pct(0.99); p999 = pct(0.999)
            printf "samples=%d min_us=%s avg_us=%d p50_us=%d p90_us=%d p99_us=%d p999_us=%d max_us=%d overflows=%d early=%d p99_over=%d p999_over=%d\n",
                total + over, (early ? "-1" : min + 0), avg, show(p50), show(p90), show(p99), show(p999), max, over, early, (p99 < 0), (p999 < 0)
        }' "$1"
}

# socinfra_check_clk_rates <debugfs_root> <clock_name_prefix> <report_file>
# Reads <debugfs_root>/clk/<prefix>*/clk_rate and checks that every file holds
# exactly one non-negative integer. The content is validated as read, so a value
# with embedded whitespace such as "12 34" is rejected and not merged into 1234.
# One line per clock is written to <report_file>: "<clock> <value>", or
# "<clock> NOT_INTEGER(<value>)" / "<clock> READ_ERROR" for a bad clock.
# Sets SOCINFRA_CLK_TOTAL and SOCINFRA_CLK_BAD.
# Returns: 0 all values are integers, 1 at least one value is not an integer or
# cannot be read, 2 no clock matched the prefix.
socinfra_check_clk_rates() {
    SOCINFRA_CLK_TOTAL=0
    SOCINFRA_CLK_BAD=0
    : >"$3"
    for scr_file in "$1/clk/$2"*/clk_rate; do
        [ -e "$scr_file" ] || continue
        scr_name=$(basename "$(dirname "$scr_file")")
        SOCINFRA_CLK_TOTAL=$((SOCINFRA_CLK_TOTAL + 1))
        # Command substitution drops only the trailing newline of the value.
        if ! scr_val=$(cat "$scr_file" 2>/dev/null); then
            SOCINFRA_CLK_BAD=$((SOCINFRA_CLK_BAD + 1))
            printf '%s READ_ERROR\n' "$scr_name" >>"$3"
        elif is_unsigned_number "$scr_val"; then
            printf '%s %s\n' "$scr_name" "$scr_val" >>"$3"
        else
            SOCINFRA_CLK_BAD=$((SOCINFRA_CLK_BAD + 1))
            # Keep the report to one line per clock, whatever the file held.
            scr_shown=$(printf '%s' "$scr_val" | tr -c '[:print:]' '?')
            printf '%s NOT_INTEGER(%s)\n' "$scr_name" "$scr_shown" >>"$3"
        fi
    done
    [ "$SOCINFRA_CLK_TOTAL" -gt 0 ] || return 2
    [ "$SOCINFRA_CLK_BAD" -eq 0 ]
}


###############################################################################
# dt_node_has_property <node-dir> <property>
# Returns 0 if the exact DT property file exists, otherwise 1.  The function
# does not interpret property values.
###############################################################################
dt_node_has_property() {
    node_dir="$1"
    property="$2"
    [ -n "$node_dir" ] && [ -n "$property" ] || return 3
    [ -e "$node_dir/$property" ]
}

###############################################################################
# dt_property_hex <node-dir> <property>
# Prints the exact device-tree property bytes as one lowercase hexadecimal
# string. Returns 0 when the property is readable, 1 when absent or unreadable,
# and 3 when either argument is omitted.
###############################################################################
dt_property_hex() {
    node_dir="$1"
    property="$2"
    [ -n "$node_dir" ] && [ -n "$property" ] || return 3
    [ -r "$node_dir/$property" ] || return 1
    od -An -v -tx1 "$node_dir/$property" 2>/dev/null | tr -d ' \n'
}

###############################################################################
# dt_property_text <node-dir> <property>
# Prints NUL-separated text values from a device-tree property as one
# space-separated, printable line. Returns 0 for a readable property, 1 when
# absent or unreadable, and 3 when either argument is omitted.
###############################################################################
dt_property_text() {
    node_dir="$1"
    property="$2"
    [ -n "$node_dir" ] && [ -n "$property" ] || return 3
    [ -r "$node_dir/$property" ] || return 1
    tr '\000' ' ' <"$node_dir/$property" | tr -cd '\040-\176\n' | sed 's/[[:space:]]*$//'
}

###############################################################################
# dt_property_string_at <node-dir> <property> <index>
# Prints entry <index> (from 0) of a NUL-separated device-tree string list,
# such as power-domain-names. Returns 0 when printed, 1 when the property is
# absent, unreadable or has no such entry, and 3 for an invalid argument.
###############################################################################
dt_property_string_at() {
    [ -n "${1:-}" ] && [ -n "${2:-}" ] && is_unsigned_number "${3:-}" || return 3
    [ -r "$1/$2" ] || return 1
    dtpsa_value=$(tr '\000' '\n' <"$1/$2" | sed -n "$(($3 + 1))p")
    [ -n "$dtpsa_value" ] || return 1
    printf '%s\n' "$dtpsa_value"
}

###############################################################################
# dt_property_u32_cells <node-dir> <property>
# Prints the big-endian 32-bit cells of a device-tree property as decimal
# values on one space-separated line; an empty property prints an empty line.
# Returns 0 when readable, 1 when absent or unreadable, 2 when the length is
# not a whole number of cells and 3 when an argument is omitted.
###############################################################################
dt_property_u32_cells() {
    [ -n "$1" ] && [ -n "$2" ] || return 3
    dtpuc_hex=$(dt_property_hex "$1" "$2") || return 1
    printf '%s\n' "$dtpuc_hex" | awk '
        function hexval(h,   i, v) {
            v = 0
            for (i = 1; i <= length(h); i++)
                v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
            return v
        }
        {
            if (length($0) % 8) exit 2
            out = ""
            sep = ""
            for (i = 1; i <= length($0); i += 8) {
                out = out sep sprintf("%.0f", hexval(substr($0, i, 8)))
                sep = " "
            }
            print out
        }
    '
}

###############################################################################
# dt_property_number <node-dir> <property>
# Prints a property of one or more big-endian cells (such as a reserved-memory
# size or alignment) as one decimal number, exact below 2^53. Returns as
# dt_property_u32_cells, and 2 for an empty property.
###############################################################################
dt_property_number() {
    dtpn_cells=$(dt_property_u32_cells "$1" "$2") || return $?
    [ -n "$dtpn_cells" ] || return 2
    printf '%s\n' "$dtpn_cells" | awk '{ v = 0; for (i = 1; i <= NF; i++) v = v * 4294967296 + $i; printf "%.0f\n", v }'
}

###############################################################################
# dt_phandle_node <phandle-hex> [search-dir...]
# Print the runtime device-tree node whose phandle property equals
# <phandle-hex>, as dt_property_hex prints it (for example 000000a5). Each
# search directory and then the runtime root are scanned three levels deep
# first, so a table beside its consumer or at the top level is found without
# walking the whole tree; the deeper levels of the root are scanned last.
# Returns 0 when found, 1 when not found or the tree is unavailable, 3 for
# empty input.
###############################################################################
dt_phandle_node() {
    [ -n "${1:-}" ] || return 3
    dtphn_want=$1
    shift
    dtphn_root=$(dt_runtime_root) || return 1
    # Shallow passes first, then the rest of the tree as the last pass.
    for dtphn_dir in "$@" "$dtphn_root" deep; do
        if [ "$dtphn_dir" = deep ]; then
            dtphn_files=$(find "$dtphn_root" -mindepth 4 -name phandle -type f 2>/dev/null)
        else
            [ -d "$dtphn_dir" ] || continue
            dtphn_files=$(find "$dtphn_dir" -maxdepth 3 -name phandle -type f 2>/dev/null)
        fi
        for dtphn_file in $dtphn_files; do
            if [ "$(dt_property_hex "${dtphn_file%/*}" phandle 2>/dev/null)" = "$dtphn_want" ]; then
                printf '%s\n' "${dtphn_file%/*}"
                return 0
            fi
        done
    done
    return 1
}

###############################################################################
# dt_reserved_memory_consumers <reserved-memory-node-dir>
# Print the enabled runtime device-tree nodes whose memory-region property
# lists the phandle of <reserved-memory-node-dir>, one per line. Returns 0
# when a consumer is printed, 1 when there is none or the node has no
# phandle, 2 when the tree cannot be searched and 3 for a missing node.
###############################################################################
dt_reserved_memory_consumers() {
    [ -d "${1:-}" ] || return 3
    dtrmc_want=$(dt_property_hex "$1" phandle) || return 1
    [ "${#dtrmc_want}" -eq 8 ] || return 1
    dtrmc_root=$(dt_runtime_root) || return 2
    dtrmc_rc=0
    dtrmc_nodes=$(DT_PROPERTY_INDEX="" dt_list_enabled_property_nodes "$dtrmc_root" memory-region) || dtrmc_rc=$?
    if [ "$dtrmc_rc" -eq 1 ]; then
        return 1
    elif [ "$dtrmc_rc" -ne 0 ]; then
        return 2
    fi
    dtrmc_found=1
    while IFS= read -r dtrmc_node; do
        [ -n "$dtrmc_node" ] || continue
        dtrmc_cells=$(dt_property_hex "$dtrmc_node" memory-region) || continue
        if printf '%s\n' "$dtrmc_cells" | awk -v want="$dtrmc_want" '
            { for (i = 1; i + 7 <= length($0); i += 8) if (substr($0, i, 8) == want) hit = 1 }
            END { exit !hit }'; then
            printf '%s\n' "$dtrmc_node"
            dtrmc_found=0
        fi
    done <<EOF
$dtrmc_nodes
EOF
    return "$dtrmc_found"
}

###############################################################################
# dt_opp_table_peaks <consumer-node>
# Resolve the operating-points-v2 table of a device-tree node and print one
# line per OPP that has opp-peak-kBps: "<opp-hz or 0> <peak-kBps cell>...",
# one peak cell per interconnect path, sorted by frequency and then by the
# first peak. A bandwidth-only table (such as a BWMON one) prints 0 for the
# frequency. Returns 0 when an OPP is printed, 1 when the node has no table,
# the phandle does not resolve or no OPP carries opp-peak-kBps, 3 for a
# missing node.
###############################################################################
dt_opp_table_peaks() {
    [ -d "${1:-}" ] || return 3
    dtop_phandle=$(dt_property_hex "$1" operating-points-v2) || return 1
    [ "${#dtop_phandle}" -eq 8 ] || return 1
    dtop_table=$(dt_phandle_node "$dtop_phandle" "$1" "${1%/*}") || return 1
    dtop_out=$(
        for dtop_opp in "$dtop_table"/*; do
            [ -r "$dtop_opp/opp-peak-kBps" ] || continue
            dtop_cells=$(dt_property_u32_cells "$dtop_opp" opp-peak-kBps) || continue
            [ -n "$dtop_cells" ] || continue
            dtop_hz=$(dt_property_number "$dtop_opp" opp-hz 2>/dev/null) || dtop_hz=0
            printf '%s %s\n' "$dtop_hz" "$dtop_cells"
        done | sort -n -k1,1 -k2,2
    )
    [ -n "$dtop_out" ] || return 1
    printf '%s\n' "$dtop_out"
}

###############################################################################
# dt_reg_cells <node-dir>
# Prints "<address-cells> <size-cells>" used to decode the node's reg, the
# way of_n_addr_cells() and of_n_size_cells() resolve them: the nearest
# ancestor that defines the property, else 1. Returns 3 for a missing node.
###############################################################################
dt_reg_cells() {
    [ -d "$1" ] || return 3
    drc_root=$(dt_runtime_root) || return 1
    drc_dir=$(readlink -f "$1" 2>/dev/null || printf '%s\n' "$1")
    drc_na=""
    drc_ns=""
    while [ "$drc_dir" != "$drc_root" ] && [ "${#drc_dir}" -gt "${#drc_root}" ]; do
        drc_dir=${drc_dir%/*}
        if [ -z "$drc_na" ] && [ -r "$drc_dir/#address-cells" ]; then
            drc_na=$(dt_property_u32_cells "$drc_dir" '#address-cells' | awk '{ print $1 }')
        fi
        if [ -z "$drc_ns" ] && [ -r "$drc_dir/#size-cells" ]; then
            drc_ns=$(dt_property_u32_cells "$drc_dir" '#size-cells' | awk '{ print $1 }')
        fi
        [ -n "$drc_na" ] && [ -n "$drc_ns" ] && break
    done
    printf '%s %s\n' "${drc_na:-1}" "${drc_ns:-1}"
}

###############################################################################
# dt_reg_ranges <node-dir> [property]
# Decodes an address/size list property (default reg; alloc-ranges and
# similar use the same layout) with the node's dt_reg_cells and prints one
# "<start> <size>" line per entry in decimal. Values are exact below 2^53,
# which covers the physical address space of current arm64 SoCs. Returns 1
# when the property is absent, 2 when its length does not match the cell
# counts and 3 for a missing node.
###############################################################################
dt_reg_ranges() {
    drr_cells=$(dt_reg_cells "$1") || return $?
    drr_vals=$(dt_property_u32_cells "$1" "${2:-reg}") || return $?
    printf '%s\n' "$drr_vals" | awk -v na="${drr_cells% *}" -v ns="${drr_cells#* }" '
        {
            n = split($0, c, " ")
            t = na + ns
            if (t < 1 || n % t) exit 2
            for (i = 1; i <= n; i += t) {
                a = 0
                for (j = 0; j < na; j++) a = a * 4294967296 + c[i + j]
                z = 0
                for (j = 0; j < ns; j++) z = z * 4294967296 + c[i + na + j]
                printf "%.0f %.0f\n", a, z
            }
        }
    '
}

###############################################################################
# dt_translate_reg_ranges <node-dir>
# Prints each reg entry of a node translated to a CPU physical address as
# "<start> <size>" in decimal, walking the parent ranges like the kernel's
# default bus translator. Returns 1 when a level cannot be translated (no
# ranges, no matching range, or a PCI or ISA bus that needs its own
# translator), 2 for malformed properties and 3 for a missing node.
###############################################################################
dt_translate_reg_ranges() {
    [ -d "$1" ] || return 3
    dtrr_root=$(dt_runtime_root) || return 1
    dtrr_child=$(readlink -f "$1" 2>/dev/null || printf '%s\n' "$1")
    dtrr_cur=$(dt_reg_ranges "$dtrr_child") || return $?
    while :; do
        dtrr_bus=${dtrr_child%/*}
        [ "$dtrr_bus" = "$dtrr_root" ] && break
        [ "${#dtrr_bus}" -gt "${#dtrr_root}" ] || return 1
        case " $(dt_property_text "$dtrr_bus" device_type 2>/dev/null) " in
            *" pci "*|*" pciex "*|*" isa "*) return 1 ;;
        esac
        [ -e "$dtrr_bus/ranges" ] || return 1
        dtrr_ranges=$(dt_property_u32_cells "$dtrr_bus" ranges) || return 2
        if [ -n "$dtrr_ranges" ]; then
            dtrr_cna=$(dt_reg_cells "$dtrr_child")
            dtrr_pna=$(dt_reg_cells "$dtrr_bus")
            dtrr_cur=$(printf '%s\n' "$dtrr_cur" | awk -v r="$dtrr_ranges" \
                -v na="${dtrr_cna% *}" -v ns="${dtrr_cna#* }" -v pna="${dtrr_pna% *}" '
                BEGIN {
                    n = split(r, c, " ")
                    t = na + pna + ns
                    if (t < 1 || n % t) exit 2
                    k = 0
                    for (i = 1; i <= n; i += t) {
                        cp = 0; pp = 0; sz = 0
                        for (j = 0; j < na; j++) cp = cp * 4294967296 + c[i + j]
                        for (j = 0; j < pna; j++) pp = pp * 4294967296 + c[i + na + j]
                        for (j = 0; j < ns; j++) sz = sz * 4294967296 + c[i + na + pna + j]
                        k++; rc[k] = cp; rp[k] = pp; rs[k] = sz
                    }
                }
                {
                    hit = 0
                    for (i = 1; i <= k; i++) {
                        if ($1 >= rc[i] && $1 < rc[i] + rs[i]) {
                            printf "%.0f %s\n", $1 - rc[i] + rp[i], $2
                            hit = 1
                            break
                        }
                    }
                    if (!hit) exit 1
                }
            ') || return $?
        fi
        dtrr_child=$dtrr_bus
    done
    printf '%s\n' "$dtrr_cur"
}

###############################################################################
# dt_child_named_reg_ranges <node-dir> <reg-name>
# Prints, one "address size" pair per line, the CPU-translated reg entry named
# <reg-name> in each enabled direct child of <node-dir>. Some drivers map
# their child nodes' registers under the parent device, for example the
# multi-bus SPMI PMIC arbiter, which maps every bus's "cnfg" and "intr" reg.
# Returns 0 when at least one entry was printed, 1 when none was found and 3
# when an argument is omitted or the node is missing.
###############################################################################
dt_child_named_reg_ranges() {
    [ -d "$1" ] && [ -n "$2" ] || return 3
    dcnr_found=1
    for dcnr_child in "$1"/*; do
        [ -r "$dcnr_child/reg-names" ] || continue
        dt_node_enabled "$dcnr_child" || continue
        dcnr_idx=$(dt_property_text "$dcnr_child" reg-names 2>/dev/null |
            awk -v n="$2" '{ for (i = 1; i <= NF; i++) if ($i == n) { print i; exit } }')
        [ -n "$dcnr_idx" ] || continue
        dcnr_range=$(dt_translate_reg_ranges "$dcnr_child" 2>/dev/null | awk -v i="$dcnr_idx" 'NR == i') || continue
        [ -n "$dcnr_range" ] || continue
        printf '%s\n' "$dcnr_range"
        dcnr_found=0
    done
    return "$dcnr_found"
}

###############################################################################
# dt_runtime_root
# Prints the resolved runtime device-tree root, preferring sysfs over procfs.
###############################################################################
dt_runtime_root() {
    dtrr_candidate=""

    for dtrr_candidate in /sys/firmware/devicetree/base /proc/device-tree; do
        [ -d "$dtrr_candidate" ] || continue
        dtrr_resolved=$(readlink -f "$dtrr_candidate" 2>/dev/null || true)
        if [ -n "$dtrr_resolved" ] && [ -d "$dtrr_resolved" ]; then
            printf '%s\n' "$dtrr_resolved"
        else
            printf '%s\n' "$dtrr_candidate"
        fi
        return 0
    done

    return 1
}

###############################################################################
# dt_node_enabled <node-directory>
# Returns success only for available nodes and ancestors, resolving symlinks.
###############################################################################
dt_node_enabled() (
    dtne_node_dir="${1:-}"
    [ -d "$dtne_node_dir" ] || return 3
    dtne_node_dir=$(readlink -f "$dtne_node_dir") || return 3
    while [ "$dtne_node_dir" != / ]; do
        dtne_status=$(dt_property_text "$dtne_node_dir" status 2>/dev/null || true)
        case "$dtne_status" in
            ''|okay|ok)
                ;;
            *)
                return 1
                ;;
        esac
        dtne_node_dir=${dtne_node_dir%/*}
        [ -n "$dtne_node_dir" ] || break
    done
    return 0
)

###############################################################################
# dt_count_enabled_cpu_nodes <dt-root>
# Prints the number of enabled CPU nodes described by the supplied DT root.
###############################################################################
dt_count_enabled_cpu_nodes() {
    dtcec_root="$1"
    dtcec_count=0
    [ -d "$dtcec_root/cpus" ] || {
        printf '%s\n' 0
        return 1
    }

    for dtcec_type_file in "$dtcec_root"/cpus/*/device_type; do
        [ -r "$dtcec_type_file" ] || continue
        dtcec_type=$(tr -d '\000[:space:]' <"$dtcec_type_file" 2>/dev/null)
        [ "$dtcec_type" = "cpu" ] || continue
        dtcec_node=$(dirname "$dtcec_type_file")
        dt_node_enabled "$dtcec_node" || continue
        dtcec_count=$((dtcec_count + 1))
    done

    printf '%s\n' "$dtcec_count"
    [ "$dtcec_count" -gt 0 ]
}

###############################################################################
# dt_count_kernel_cpu_nodes
# Prints the number of CPU directories exposed by the running kernel.
###############################################################################
dt_count_kernel_cpu_nodes() {
    find /sys/devices/system/cpu -maxdepth 1 -type d -name 'cpu[0-9]*' 2>/dev/null |
        wc -l |
        tr -d '[:space:]'
}

###############################################################################
# dt_list_enabled_memory_nodes <dt-root>
# Prints enabled memory nodes directly below the supplied DT root.
###############################################################################
dt_list_enabled_memory_nodes() {
    dtlem_root="$1"
    dtlem_found=0
    [ -d "$dtlem_root" ] || return 3

    for dtlem_node in "$dtlem_root"/memory@* "$dtlem_root"/memory; do
        [ -d "$dtlem_node" ] || continue
        dt_node_enabled "$dtlem_node" || continue
        printf '%s\n' "$dtlem_node"
        dtlem_found=1
    done

    [ "$dtlem_found" -eq 1 ]
}

###############################################################################
# dt_list_enabled_reserved_memory_nodes <dt-root>
# Prints enabled reserved-memory child nodes from the supplied DT root.
###############################################################################
dt_list_enabled_reserved_memory_nodes() {
    dtlrm_root="$1"
    dtlrm_found=0
    dtlrm_reserved_root="$dtlrm_root/reserved-memory"
    [ -d "$dtlrm_reserved_root" ] || return 1

    for dtlrm_node in "$dtlrm_reserved_root"/*; do
        [ -d "$dtlrm_node" ] || continue
        dt_node_enabled "$dtlrm_node" || continue
        printf '%s\n' "$dtlrm_node"
        dtlrm_found=1
    done

    [ "$dtlrm_found" -eq 1 ]
}

###############################################################################
# dt_profile_id <dt-root>
# Prints a stable profile identifier derived from the first root compatible.
###############################################################################
dt_profile_id() {
    dtpi_root="$1"
    dtpi_first_compatible=""
    [ -d "$dtpi_root" ] || return 3

    if [ -r "$dtpi_root/compatible" ]; then
        dtpi_first_compatible=$(tr '\000' '\n' <"$dtpi_root/compatible" 2>/dev/null | sed -n '1p')
    fi
    [ -n "$dtpi_first_compatible" ] || return 1

    printf '%s\n' "$dtpi_first_compatible" |
        tr '[:upper:]' '[:lower:]' |
        tr ',.-' '___' |
        tr -cd '[:alnum:]_'
}

###############################################################################
# dt_list_enabled_property_nodes <dt-root> <property>
# Prints enabled DT node directories that expose the exact property name.
# Return 0 for matches, 1 for none, 2 for discovery errors, 3 for invalid input.
# Discovery uses no temporary files and does not depend on TMPDIR.
###############################################################################
dt_list_enabled_property_nodes() {
    dtlep_root="$1"
    dtlep_property="$2"
    [ -d "$dtlep_root" ] && [ -n "$dtlep_property" ] || return 3

    if [ -r "${DT_PROPERTY_INDEX:-}" ]; then
        awk -F '|' -v property="$dtlep_property" '$1 == property { print $2; found=1 } END { exit !found }' "$DT_PROPERTY_INDEX"
        return $?
    fi

    dtlep_root=$(CDPATH='' cd "$dtlep_root" && pwd -P) || return 2
    dtlep_files=$(find "$dtlep_root" -type f -name "$dtlep_property") || return 2
    dtlep_nodes=$(
        while IFS= read -r dtlep_property_file; do
            [ -n "$dtlep_property_file" ] || continue
            dtlep_node=${dtlep_property_file%/*}
            dt_node_enabled "$dtlep_node" || continue
            printf '%s\n' "$dtlep_node"
        done <<EOF
$dtlep_files
EOF
    ) || return 2
    [ -n "$dtlep_nodes" ] || return 1
    printf '%s\n' "$dtlep_nodes" | sort -u || return 2
}

###############################################################################
# dt_validate_property_provider <dt-root> <label> <property> <result-dir>
# Records enabled provider nodes and optional platform-driver binding evidence.
###############################################################################
dt_validate_property_provider() {
    dtvpp_root="$1"
    dtvpp_label="$2"
    dtvpp_property="$3"
    dtvpp_result_dir="$4"
    dtvpp_node_file="$dtvpp_result_dir/${dtvpp_label}_providers.log"
    dtvpp_count=0
    dtvpp_no_device_count=0
    dtvpp_unbound_count=0

    [ -d "$dtvpp_root" ] && [ -n "$dtvpp_label" ] &&
        [ -n "$dtvpp_property" ] && [ -n "$dtvpp_result_dir" ] || return 3
    : >"$dtvpp_node_file"

    if ! dt_list_enabled_property_nodes "$dtvpp_root" "$dtvpp_property" >"$dtvpp_node_file"; then
        test_result_record "SKIP" "$dtvpp_label provider property is not present in the runtime device tree"
        return 0
    fi

    while IFS= read -r dtvpp_node_dir; do
        [ -n "$dtvpp_node_dir" ] || continue
        dtvpp_count=$((dtvpp_count + 1))
        dtvpp_compatible=$(dt_property_text "$dtvpp_node_dir" compatible 2>/dev/null || printf '%s\n' unknown)
        log_info "[$dtvpp_label-DT] node=$dtvpp_node_dir compatible=$dtvpp_compatible"
        test_result_record "PASS" "$dtvpp_label provider exposes $dtvpp_property: ${dtvpp_node_dir##*/}"

        if dtvpp_device_dir=$(find_platform_device_for_dt_node "$dtvpp_node_dir"); then
            dtvpp_device_name=$(basename "$dtvpp_device_dir")
            if dtvpp_driver_name=$(platform_device_driver_name "$dtvpp_device_dir"); then
                test_result_record "PASS" "$dtvpp_label provider is bound: device=$dtvpp_device_name driver=$dtvpp_driver_name"
            else
                dtvpp_unbound_count=$((dtvpp_unbound_count + 1))
                log_info "$dtvpp_label provider platform device is not bound: $dtvpp_device_name"
            fi
        else
            dtvpp_no_device_count=$((dtvpp_no_device_count + 1))
            log_info "$dtvpp_label provider has no platform-device representation: ${dtvpp_node_dir##*/}"
        fi
    done <"$dtvpp_node_file"

    log_info "$dtvpp_label provider totals: discovered=$dtvpp_count"
    if [ "$dtvpp_no_device_count" -gt 0 ] || [ "$dtvpp_unbound_count" -gt 0 ]; then
        test_result_record "SKIP" "$dtvpp_label provider runtime binding is not exposed for $((dtvpp_no_device_count + dtvpp_unbound_count)) framework provider nodes"
    fi
}

###############################################################################
# dt_validate_runtime_path <label> <path-pattern>
# Records PASS when a runtime sysfs or device path pattern has an existing match.
###############################################################################
dt_validate_runtime_path() {
    dtvrp_label="$1"
    dtvrp_pattern="$2"
    dtvrp_match=""

    [ -n "$dtvrp_label" ] && [ -n "$dtvrp_pattern" ] || return 3

    for dtvrp_candidate in $dtvrp_pattern; do
        [ -e "$dtvrp_candidate" ] || continue
        dtvrp_match="$dtvrp_candidate"
        break
    done

    if [ -n "$dtvrp_match" ]; then
        test_result_record "PASS" "$dtvrp_label runtime evidence is present: $dtvrp_match"
    else
        test_result_record "SKIP" "$dtvrp_label runtime evidence is not exposed"
    fi
}

###############################################################################
# dt_validate_network_runtime <label>
# Records runtime network evidence only for a non-loopback, non-virtual
# interface, avoiding container bridges such as docker0.
###############################################################################
dt_validate_network_runtime() {
    dtvnr_label="$1"
    [ -n "$dtvnr_label" ] || return 3

    for dtvnr_path in /sys/class/net/*; do
        [ -d "$dtvnr_path" ] || continue
        dtvnr_name=${dtvnr_path##*/}
        [ "$dtvnr_name" = "lo" ] && continue
        dtvnr_resolved=$(readlink -f "$dtvnr_path" 2>/dev/null || true)
        case "$dtvnr_resolved" in
            /sys/devices/virtual/*|"")
                continue
                ;;
        esac
        test_result_record "PASS" "$dtvnr_label runtime evidence is present: $dtvnr_path"
        return 0
    done

    test_result_record "SKIP" "$dtvnr_label runtime evidence is not exposed"
}

# usb_role_switch_host [evidence-file]
# Return 0 when a USB role switch under /sys/class/usb_role reports host.
# Appends "<role-file>=<role>" for every switch to the optional evidence file.
usb_role_switch_host() {
    ursh_host=1
    for ursh_file in /sys/class/usb_role/*/role; do
        [ -r "$ursh_file" ] || continue
        ursh_role=$(sysfs_attr_read "$ursh_file" || true)
        if [ -n "${1:-}" ]; then
            printf '%s=%s\n' "$ursh_file" "$ursh_role" >>"$1"
        fi
        [ "$ursh_role" = host ] && ursh_host=0
    done
    return "$ursh_host"
}

###############################################################################
# dt_validate_usb_host_runtime
# Records host-controller evidence or reports the current USB role when host
# mode is inactive, distinguishing a missing fixture from a missing driver.
###############################################################################
dt_validate_usb_host_runtime() {
    for dtvuhr_host in /sys/bus/usb/devices/usb*; do
        [ -d "$dtvuhr_host" ] || continue
        test_result_record "PASS" "USB host controller runtime evidence is present: $dtvuhr_host"
        return 0
    done

    for dtvuhr_role in /sys/class/usb_role/*/role /sys/class/typec/*/data_role; do
        [ -r "$dtvuhr_role" ] || continue
        dtvuhr_value=$(tr -d '[:space:]' <"$dtvuhr_role" 2>/dev/null)
        [ -n "$dtvuhr_value" ] || continue
        test_result_record "SKIP" "USB host controller is not active, current role=$dtvuhr_value"
        return 0
    done

    test_result_record "SKIP" "USB host controller runtime evidence is not exposed"
}

###############################################################################
# i2c_client_is_camera_sensor <DT-node-directory>
# Recognize a camera/sensor node with compatible/reg properties and a linked
# serial-video endpoint. Uses runtime DT structure, not board, bus, address or
# sensor-model lists. Returns 0 for this camera-sensor structure, 1 otherwise.
# Produces no stdout and does not establish physical presence or probe health.
i2c_client_is_camera_sensor() {
    icics_node=$(readlink -f "$1" 2>/dev/null) || return 1
    [ -d "$icics_node" ] || return 1
    case "${icics_node##*/}" in
        camera@*|sensor@*)
            ;;
        *)
            return 1
            ;;
    esac
    dt_node_enabled "$icics_node" || return 1
    [ -s "$icics_node/compatible" ] && [ -s "$icics_node/reg" ] || return 1

    for icics_endpoint in \
        "$icics_node"/port/endpoint* \
        "$icics_node"/port@*/endpoint* \
        "$icics_node"/ports/port/endpoint* \
        "$icics_node"/ports/port@*/endpoint*; do
        [ -d "$icics_endpoint" ] || continue
        [ -s "$icics_endpoint/remote-endpoint" ] || continue
        [ -s "$icics_endpoint/data-lanes" ] || continue
        return 0
    done
    return 1
}

###############################################################################
# i2c_collect_runtime_inventory <result-dir> [required|optional-camera] [legacy|topology]
# Correlates enabled Qualcomm I2C controllers with runtime adapters and clients.
# Default required policy fails unbound DT clients. optional-camera records
# structurally identified unbound camera sensors separately for caller SKIPs.
# Outputs inventory artifacts and I2C_RUNTIME_* counters, including
# I2C_RUNTIME_OPTIONAL_CAMERA_COUNT and i2c_optional_camera_clients.tsv.
# Returns 0 for healthy applicable hardware, 1 for inconsistent runtime state,
# 2 when I2C is not exposed, and 3 for invalid arguments.
# topology additionally requires lib_bus.sh and validates per-controller and
# DT child relationships for GENI, QUP and CCI. The default API is unchanged.
###############################################################################
i2c_collect_runtime_inventory() {
    icri_result_dir="$1"
    icri_client_policy="${2:-required}"
    icri_topology_policy="${3:-legacy}"
    I2C_RUNTIME_CONTROLLER_COUNT=0
    I2C_RUNTIME_ADAPTER_COUNT=0
    I2C_RUNTIME_CLIENT_COUNT=0
    I2C_RUNTIME_BOUND_CLIENT_COUNT=0
    I2C_RUNTIME_WAITING_CLIENT_COUNT=0
    I2C_RUNTIME_REGISTERED_DRIVER_COUNT=0
    I2C_RUNTIME_OPTIONAL_CAMERA_COUNT=0
    I2C_RUNTIME_FAILURE_REASON=""
    icri_controller_unbound=0
    icri_declared_client_unbound=0
    icri_seen_adapters=""
    icri_unbound_clients=""
    icri_waiting_clients=""
    icri_controller_pattern='qcom,(geni-i2c|i2c-geni)'
    case "$icri_topology_policy" in
        legacy)
            ;;
        topology)
            command -v i2c_validate_topology >/dev/null 2>&1 || return 3
            icri_controller_pattern='qcom,(geni-i2c|i2c-geni|i2c-qup[^ ,]*|[^ ,]*-cci)( |$)'
            ;;
        *)
            return 3
            ;;
    esac

    [ -n "$icri_result_dir" ] || return 3
    case "$icri_client_policy" in
        required|optional-camera)
            ;;
        *)
            return 3
            ;;
    esac
    mkdir -p "$icri_result_dir" || return 1
    : >"$icri_result_dir/i2c_controllers.tsv"
    : >"$icri_result_dir/i2c_adapters.tsv"
    : >"$icri_result_dir/i2c_clients.tsv"
    : >"$icri_result_dir/i2c_optional_camera_clients.tsv"
    : >"$icri_result_dir/i2c_registered_drivers.log"

    for icri_driver_path in /sys/bus/i2c/drivers/*; do
        [ -d "$icri_driver_path" ] || continue
        I2C_RUNTIME_REGISTERED_DRIVER_COUNT=$((I2C_RUNTIME_REGISTERED_DRIVER_COUNT + 1))
        basename "$icri_driver_path" >>"$icri_result_dir/i2c_registered_drivers.log"
    done
    log_info "I2C driver registry: registered=$I2C_RUNTIME_REGISTERED_DRIVER_COUNT artifact=$icri_result_dir/i2c_registered_drivers.log"

    log_info "I2C validation: correlating enabled Qualcomm controllers, adapters, clients, and bound drivers"

    if dt_runtime_root >/dev/null 2>&1; then
        if dt_list_compatible_nodes \
            "$icri_controller_pattern" \
            regex >"$icri_result_dir/i2c_controller_nodes.log"; then
            while IFS= read -r icri_node; do
                [ -n "$icri_node" ] || continue
                if [ "$icri_topology_policy" = topology ]; then
                    i2c_dt_path_enabled "$icri_node" || continue
                fi
                I2C_RUNTIME_CONTROLLER_COUNT=$((I2C_RUNTIME_CONTROLLER_COUNT + 1))
                icri_compatible=$(dt_property_text "$icri_node" compatible 2>/dev/null || true)
                icri_device=""
                icri_driver=""

                if icri_device=$(find_platform_device_for_dt_node "$icri_node" 2>/dev/null); then
                    icri_driver=$(platform_device_driver_name "$icri_device" 2>/dev/null || true)
                fi

                printf '%s\tcompatible=%s\tdevice=%s\tdriver=%s\n' \
                    "$icri_node" \
                    "${icri_compatible:-unknown}" \
                    "${icri_device##*/}" \
                    "${icri_driver:-unbound}" >>"$icri_result_dir/i2c_controllers.tsv"
                log_info "[I2C-CONTROLLER] node=$icri_node device=${icri_device##*/} driver=${icri_driver:-unbound}"

                if [ -z "$icri_device" ] || [ -z "$icri_driver" ]; then
                    icri_controller_unbound=$((icri_controller_unbound + 1))
                fi
            done <"$icri_result_dir/i2c_controller_nodes.log"
        fi
    fi

    for icri_adapter in \
        /sys/class/i2c-adapter/i2c-* \
        /sys/bus/i2c/devices/i2c-*; do
        [ -d "$icri_adapter" ] || continue
        icri_adapter_id=${icri_adapter##*/}
        case " $icri_seen_adapters " in
            *" $icri_adapter_id "*)
                continue
                ;;
        esac
        icri_seen_adapters="$icri_seen_adapters $icri_adapter_id"
        I2C_RUNTIME_ADAPTER_COUNT=$((I2C_RUNTIME_ADAPTER_COUNT + 1))
        icri_adapter_name=$(cat "$icri_adapter/name" 2>/dev/null || true)
        icri_adapter_path=$(readlink -f "$icri_adapter/device" 2>/dev/null || true)
        icri_adapter_driver=$(platform_device_driver_name "$icri_adapter/device" 2>/dev/null || true)
        icri_devnode="absent"
        [ -c "/dev/$icri_adapter_id" ] && icri_devnode="present"

        printf '%s\tname=%s\tdriver=%s\tdevnode=%s\tpath=%s\n' \
            "$icri_adapter_id" \
            "${icri_adapter_name:-unknown}" \
            "${icri_adapter_driver:-framework-or-unexposed}" \
            "$icri_devnode" \
            "${icri_adapter_path:-unknown}" >>"$icri_result_dir/i2c_adapters.tsv"
        log_info "[I2C-ADAPTER] adapter=$icri_adapter_id name=${icri_adapter_name:-unknown} driver=${icri_adapter_driver:-framework-or-unexposed} devnode=$icri_devnode"
    done

    for icri_client in /sys/bus/i2c/devices/[0-9]*-[0-9a-fA-F]*; do
        [ -d "$icri_client" ] || continue
        I2C_RUNTIME_CLIENT_COUNT=$((I2C_RUNTIME_CLIENT_COUNT + 1))
        icri_client_name=$(cat "$icri_client/name" 2>/dev/null || true)
        icri_client_driver=$(platform_device_driver_name "$icri_client" 2>/dev/null || true)
        icri_client_of_node=$(readlink -f "$icri_client/of_node" 2>/dev/null || true)
        icri_client_modalias=$(cat "$icri_client/modalias" 2>/dev/null || true)
        icri_client_waiting=$(cat "$icri_client/waiting_for_supplier" 2>/dev/null || true)
        icri_client_modules=""
        icri_client_module_state=""
        icri_client_dt_status=""
        icri_client_dt_children=0
        icri_client_resources=""
        icri_client_channels=0
        icri_client_classification=required
        if [ -n "$icri_client_modalias" ] &&
           icri_client_module_lines=$(kernel_modules_for_modalias "$icri_client_modalias" 2>/dev/null); then
            icri_client_modules=$(printf '%s\n' "$icri_client_module_lines" | tr '\n' ',' | sed 's/,$//')
            for icri_client_module in $icri_client_module_lines; do
                icri_client_origin=$(kernel_module_runtime_origin "$icri_client_module" 2>/dev/null || true)
                [ -n "$icri_client_origin" ] || icri_client_origin="alias-resolved"
                if [ -n "$icri_client_module_state" ]; then
                    icri_client_module_state="$icri_client_module_state,$icri_client_module=$icri_client_origin"
                else
                    icri_client_module_state="$icri_client_module=$icri_client_origin"
                fi
            done
        fi
        if [ -n "$icri_client_of_node" ]; then
            icri_client_dt_status=$(dt_property_text "$icri_client_of_node" status 2>/dev/null || true)
            [ -n "$icri_client_dt_status" ] || icri_client_dt_status="okay-default"
            icri_client_dt_children=$(
                find "$icri_client_of_node" -mindepth 1 -maxdepth 1 -type d 2>/dev/null |
                    wc -l |
                    tr -d '[:space:]'
            )
            for icri_client_property in \
                vdd-supply reset-gpios resets clocks power-domains; do
                [ -e "$icri_client_of_node/$icri_client_property" ] || continue
                if [ -n "$icri_client_resources" ]; then
                    icri_client_resources="$icri_client_resources,$icri_client_property"
                else
                    icri_client_resources="$icri_client_property"
                fi
            done
        fi
        [ -n "$icri_client_resources" ] || icri_client_resources="none-exposed"
        for icri_client_channel in "$icri_client"/channel-*; do
            [ -L "$icri_client_channel" ] || continue
            icri_client_channels=$((icri_client_channels + 1))
        done

        if [ -n "$icri_client_driver" ]; then
            I2C_RUNTIME_BOUND_CLIENT_COUNT=$((I2C_RUNTIME_BOUND_CLIENT_COUNT + 1))
        elif [ -n "$icri_client_of_node" ]; then
            if [ "$icri_client_policy" = "optional-camera" ] &&
               i2c_client_is_camera_sensor "$icri_client_of_node"; then
                icri_client_classification=optional-camera
                I2C_RUNTIME_OPTIONAL_CAMERA_COUNT=$((I2C_RUNTIME_OPTIONAL_CAMERA_COUNT + 1))
                printf '%s\t%s\t%s\n' \
                    "${icri_client##*/}" "${icri_client_name:-unknown}" \
                    "$icri_client_of_node" >>"$icri_result_dir/i2c_optional_camera_clients.tsv"
            else
                icri_declared_client_unbound=$((icri_declared_client_unbound + 1))
                icri_unbound_clients="$icri_unbound_clients ${icri_client##*/}(${icri_client_name:-unknown})"
                case "$icri_client_waiting" in
                    1|Y|y|yes|true)
                        I2C_RUNTIME_WAITING_CLIENT_COUNT=$((I2C_RUNTIME_WAITING_CLIENT_COUNT + 1))
                        icri_waiting_clients="$icri_waiting_clients ${icri_client##*/}(${icri_client_name:-unknown})"
                        ;;
                esac
            fi
            log_warn "[I2C-UNBOUND] client=${icri_client##*/} name=${icri_client_name:-unknown} classification=$icri_client_classification dt_status=$icri_client_dt_status waiting_for_supplier=${icri_client_waiting:-unexposed} module_state=${icri_client_module_state:-unresolved} dt_children=$icri_client_dt_children runtime_channels=$icri_client_channels resources=$icri_client_resources"
        fi

        printf '%s\tname=%s\tdriver=%s\tmodalias=%s\tmodule_candidates=%s\tmodule_state=%s\twaiting_for_supplier=%s\tdt_status=%s\tdt_children=%s\truntime_channels=%s\tresources=%s\tof_node=%s\tclassification=%s\n' \
            "${icri_client##*/}" \
            "${icri_client_name:-unknown}" \
            "${icri_client_driver:-unbound}" \
            "${icri_client_modalias:-unexposed}" \
            "${icri_client_modules:-unresolved}" \
            "${icri_client_module_state:-unresolved}" \
            "${icri_client_waiting:-unexposed}" \
            "${icri_client_dt_status:-unknown}" \
            "$icri_client_dt_children" \
            "$icri_client_channels" \
            "$icri_client_resources" \
            "${icri_client_of_node:-none}" \
            "$icri_client_classification" >>"$icri_result_dir/i2c_clients.tsv"
        log_info "[I2C-CLIENT] client=${icri_client##*/} name=${icri_client_name:-unknown} driver=${icri_client_driver:-unbound} modalias=${icri_client_modalias:-unexposed} module_candidates=${icri_client_modules:-unresolved} waiting_for_supplier=${icri_client_waiting:-unexposed} of_node=${icri_client_of_node:-none}"
    done

    log_info "I2C runtime summary: controllers=$I2C_RUNTIME_CONTROLLER_COUNT adapters=$I2C_RUNTIME_ADAPTER_COUNT clients=$I2C_RUNTIME_CLIENT_COUNT bound_clients=$I2C_RUNTIME_BOUND_CLIENT_COUNT optional_camera_unbound=$I2C_RUNTIME_OPTIONAL_CAMERA_COUNT waiting_for_supplier=$I2C_RUNTIME_WAITING_CLIENT_COUNT artifact=$icri_result_dir/i2c_adapters.tsv"

    if [ "$I2C_RUNTIME_CONTROLLER_COUNT" -eq 0 ] &&
       [ "$I2C_RUNTIME_ADAPTER_COUNT" -eq 0 ]; then
        return 2
    fi

    if [ "$I2C_RUNTIME_CONTROLLER_COUNT" -gt 0 ] &&
       [ "$I2C_RUNTIME_ADAPTER_COUNT" -eq 0 ] &&
       [ "$icri_topology_policy" = legacy ]; then
        I2C_RUNTIME_FAILURE_REASON="enabled Qualcomm I2C controllers expose no runtime adapters"
    elif [ "$icri_controller_unbound" -gt 0 ]; then
        I2C_RUNTIME_FAILURE_REASON="$icri_controller_unbound enabled Qualcomm I2C controller(s) have no bound platform driver"
    elif [ "$I2C_RUNTIME_WAITING_CLIENT_COUNT" -gt 0 ]; then
        I2C_RUNTIME_FAILURE_REASON="$I2C_RUNTIME_WAITING_CLIENT_COUNT DT-declared I2C client(s) are waiting for unresolved suppliers:${icri_waiting_clients}"
    elif [ "$icri_declared_client_unbound" -gt 0 ]; then
        I2C_RUNTIME_FAILURE_REASON="$icri_declared_client_unbound DT-declared I2C client(s) are unbound:${icri_unbound_clients}"
    fi

    if [ "$icri_topology_policy" = topology ]; then
        if ! i2c_validate_topology "$icri_result_dir" "$icri_client_policy"; then
            I2C_RUNTIME_FAILURE_REASON="${I2C_RUNTIME_FAILURE_REASON:+$I2C_RUNTIME_FAILURE_REASON. }I2C controller, adapter or DT client relationships are incomplete, inspect i2c_topology.tsv"
            return 1
        fi
    fi
    [ -z "$I2C_RUNTIME_FAILURE_REASON" ] || return 1
    return 0
}

###############################################################################
# I2C client kernel-log diagnostics.
###############################################################################

# i2c_collect_client_dmesg RESULT_DIR [clients|drivers]
# Filter the existing dmesg_snapshot.log using identities in i2c_clients.tsv.
# Optional drivers scope also uses i2c_controllers.tsv for controller identities.
# Inputs: artifacts produced by i2c_collect_runtime_inventory and
# scan_dmesg_errors in RESULT_DIR. No kernel read or hardware operation occurs.
# Output: replaces i2c_client_dmesg.log (or i2c_driver_dmesg.log for drivers),
# preserving matching lines verbatim.
# Returns: 0 after filtering, including no matches, 1 for unavailable evidence
# or an output/filter error. This diagnostic does not classify test results.
i2c_collect_client_dmesg() {
    iccd_result_dir="$1"
    iccd_inventory="$iccd_result_dir/i2c_clients.tsv"
    iccd_snapshot="$iccd_result_dir/dmesg_snapshot.log"
    iccd_output="$iccd_result_dir/i2c_client_dmesg.log"
    iccd_scope="${2:-clients}"
    case "$iccd_scope" in
        clients)
            ;;
        drivers)
            iccd_output="$iccd_result_dir/i2c_driver_dmesg.log"
            ;;
        *)
            return 1
            ;;
    esac

    : >"$iccd_output" || return 1
    [ -r "$iccd_inventory" ] || return 1
    [ -s "$iccd_snapshot" ] || return 1
    set -- "$iccd_inventory"
    if [ "$iccd_scope" = drivers ]; then
        [ -r "$iccd_result_dir/i2c_controllers.tsv" ] || return 1
        set -- "$@" "$iccd_result_dir/i2c_controllers.tsv"
        if [ -r "$iccd_result_dir/i2c_adapters.tsv" ]; then
            set -- "$@" "$iccd_result_dir/i2c_adapters.tsv"
        fi
    fi

    # Match whole whitespace-delimited identities, not regexes from sysfs.
    # Driver/module spellings can differ only by hyphens and underscores.
    # Client addresses also catch probe messages whose driver name differs
    # from both the DT client name and the module name.
    awk '
        FILENAME != ARGV[ARGC - 1] {
            count = split($0, fields, "\t")
            if (fields[1] ~ /^i2c-[0-9]+$/) {
                identities[fields[1]] = 1
                next
            }
            if (fields[1] ~ /^[0-9]+-[0-9a-fA-F]+$/) {
                identities[fields[1]] = 1
            } else if (fields[1] !~ /^\//) {
                next
            }
            for (field = 2; field <= count; field++) {
                separator = index(fields[field], "=")
                key = substr(fields[field], 1, separator - 1)
                if (key != "name" && key != "driver" &&
                    key != "module_candidates" && key != "device") {
                    continue
                }
                value = substr(fields[field], separator + 1)
                values = split(value, names, ",")
                for (item = 1; item <= values; item++) {
                    name = names[item]
                    if (name == "" || name == "unbound" ||
                        name == "unresolved" || name == "unknown") {
                        continue
                    }
                    gsub(/_/, "-", name)
                    identities[name] = 1
                }
            }
            next
        }
        {
            for (field = 1; field <= NF; field++) {
                token = $field
                sub(/:$/, "", token)
                gsub(/_/, "-", token)
                if (token in identities) {
                    print
                    break
                }
            }
        }
    ' "$@" "$iccd_snapshot" >"$iccd_output" || return 1
    return 0
}

# i2c_collect_driver_errors RESULT_DIR
# Collect explicit failures from all discovered I2C controller/client drivers,
# including optional cameras and drivers that later bind successfully. Reuses
# the retained kernel snapshot, without reading dmesg or changing hardware.
# Output: replaces i2c_driver_dmesg.log and i2c_driver_errors.log, no stdout.
# Returns: 0 when failures exist, 1 when clean, 2 when evidence is unavailable,
# 3 when collection/filtering fails. Ordinary dummy-regulator and successful
# initialization messages are retained as context but are not error evidence.
i2c_collect_driver_errors() {
    icde_result_dir="$1"
    icde_errors="$icde_result_dir/i2c_driver_errors.log"
    : >"$icde_errors" || return 3
    [ -s "$icde_result_dir/dmesg_snapshot.log" ] || return 2
    i2c_collect_client_dmesg "$icde_result_dir" drivers || return 3

    awk '
        {
            message = tolower($0)
            gsub(/(^|[^[:alnum:]_])(no|0)[[:space:]]+errors?([^[:alnum:]_]|$)/, " ", message)
            gsub(/(^|[^[:alnum:]_])errors?[=:][[:space:]]*0([^[:alnum:]_]|$)/, " ", message)
            gsub(/(^|[^[:alnum:]_])(timeouts?|nacks?|overruns?)[=:][[:space:]]*0([^[:alnum:]_]|$)/, " ", message)
            if (message ~ /(^|[^[:alnum:]_])(error|errors|failed|failure|failures)([^[:alnum:]_]|$)/ ||
                message ~ /(^|[^[:alnum:]_])(timeout|nack|overrun)([^[:alnum:]_]|$)/ ||
                message ~ /timed out|unknown symbol|unable to (probe|read|load|initialize)/ ||
                message ~ /bus proto err|bus arbitration lost|illegal cmd|unknown i2c err/ ||
                message ~ /words read = .*words expected =|not enough clocks in dt|[rt]x channel not available/) {
                print
            }
        }
    ' "$icde_result_dir/i2c_driver_dmesg.log" >"$icde_errors" || return 3
    [ -s "$icde_errors" ] || return 1
    return 0
}

###############################################################################
# I2C userspace-tool validation helpers.
###############################################################################
# i2c_tools_select_adapter
# Prints the unique exposed I2C character adapter number.
i2c_tools_select_adapter() {
    itsa_dev_root="${I2C_DEV_ROOT:-/dev}"
    itsa_selected=""
    itsa_count=0

    for itsa_devnode in "$itsa_dev_root"/i2c-*; do
        [ -c "$itsa_devnode" ] || continue
        itsa_bus=${itsa_devnode##*-}
        case "$itsa_bus" in
            ''|*[!0-9]*)
                continue
                ;;
        esac
        itsa_selected=$itsa_bus
        itsa_count=$((itsa_count + 1))
    done

    [ "$itsa_count" -gt 0 ] || return 2
    [ "$itsa_count" -eq 1 ] || return 1
    printf '%s\n' "$itsa_selected"
}

# i2c_tools_adapter_number <adapter>
# Normalizes BUS or /dev/i2c-BUS and verifies that its character device exists.
i2c_tools_adapter_number() {
    itan_adapter="$1"
    itan_dev_root="${I2C_DEV_ROOT:-/dev}"

    case "$itan_adapter" in
        "$itan_dev_root"/i2c-*)
            itan_bus=${itan_adapter##*-}
            ;;
        /dev/i2c-*)
            itan_bus=${itan_adapter##*-}
            ;;
        *)
            itan_bus=$itan_adapter
            ;;
    esac

    case "$itan_bus" in
        ''|*[!0-9]*)
            return 3
            ;;
    esac

    [ -c "$itan_dev_root/i2c-$itan_bus" ] || return 2
    printf '%s\n' "$itan_bus"
}

# i2c_tools_value_decimal <value>
# Converts a validated decimal or hexadecimal i2c-tools argument to decimal.
i2c_tools_value_decimal() {
    itvd_value="$1"

    case "$itvd_value" in
        0x[0-9a-fA-F]*)
            itvd_digits=${itvd_value#0x}
            case "$itvd_digits" in
                ''|*[!0-9a-fA-F]*)
                    return 3
                    ;;
            esac
            ;;
        ''|*[!0-9]*)
            return 3
            ;;
    esac

    printf '%d\n' "$itvd_value" 2>/dev/null
}

# i2c_tools_value_in_range <value> <minimum> <maximum>
# Validates a decimal or hexadecimal value against inclusive decimal bounds.
i2c_tools_value_in_range() {
    itvir_value="$1"
    itvir_minimum="$2"
    itvir_maximum="$3"
    itvir_decimal=$(i2c_tools_value_decimal "$itvir_value") || return 3

    [ "$itvir_decimal" -ge "$itvir_minimum" ] 2>/dev/null &&
        [ "$itvir_decimal" -le "$itvir_maximum" ] 2>/dev/null
}

# i2c_tools_validate_adapters <result-dir> <timeout-seconds>
# Lists adapters and queries each exposed character adapter's functionality.
i2c_tools_validate_adapters() {
    itva_result_dir="$1"
    itva_timeout="$2"
    itva_dev_root="${I2C_DEV_ROOT:-/dev}"
    I2C_TOOLS_CAPABILITY_COUNT=0
    I2C_TOOLS_CAPABILITY_FAILURES=0

    [ -n "$itva_result_dir" ] || return 3
    case "$itva_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac
    command -v i2cdetect >/dev/null 2>&1 || return 2
    mkdir -p "$itva_result_dir" || return 1

    if ! run_with_timeout_log \
        "$itva_timeout" \
        "$itva_result_dir/i2cdetect_list.log" \
        i2cdetect -l; then
        log_file_with_label "I2C-TOOLS-LIST" "$itva_result_dir/i2cdetect_list.log"
        log_fail "[I2C-TOOLS] expected=adapter-list observed=command-failed-or-timeout artifact=$itva_result_dir/i2cdetect_list.log"
        return 1
    fi
    if [ ! -s "$itva_result_dir/i2cdetect_list.log" ]; then
        log_fail "[I2C-TOOLS] expected=nonempty-adapter-list observed=empty artifact=$itva_result_dir/i2cdetect_list.log"
        return 1
    fi
    log_file_with_label "I2C-TOOLS-LIST" "$itva_result_dir/i2cdetect_list.log"

    for itva_devnode in "$itva_dev_root"/i2c-*; do
        [ -c "$itva_devnode" ] || continue
        itva_bus=${itva_devnode##*-}
        case "$itva_bus" in
            ''|*[!0-9]*)
                continue
                ;;
        esac
        I2C_TOOLS_CAPABILITY_COUNT=$((I2C_TOOLS_CAPABILITY_COUNT + 1))
        itva_log="$itva_result_dir/i2cdetect_functionality_${itva_bus}.log"
        if run_with_timeout_log "$itva_timeout" "$itva_log" i2cdetect -F "$itva_bus" &&
           grep -Eq 'I2C|SMBus' "$itva_log"; then
            log_info "[I2C-TOOLS] adapter=i2c-$itva_bus functionality=readable artifact=$itva_log"
        else
            I2C_TOOLS_CAPABILITY_FAILURES=$((I2C_TOOLS_CAPABILITY_FAILURES + 1))
            log_file_with_label "I2C-TOOLS-F$itva_bus" "$itva_log"
            log_fail "[I2C-TOOLS] adapter=i2c-$itva_bus expected=readable-functionality observed=command-failed-or-timeout artifact=$itva_log"
        fi
    done

    [ "$I2C_TOOLS_CAPABILITY_COUNT" -gt 0 ] || return 2
    [ "$I2C_TOOLS_CAPABILITY_FAILURES" -eq 0 ]
}

# i2c_tools_scan_adapter <adapter> <quick|read> <timeout-seconds> <result-dir>
# Runs an explicitly requested address scan and retains the complete matrix.
i2c_tools_scan_adapter() {
    itsa_adapter="$1"
    itsa_mode="$2"
    itsa_timeout="$3"
    itsa_result_dir="$4"

    [ -n "$itsa_result_dir" ] || return 3
    case "$itsa_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac
    case "$itsa_mode" in
        quick|read)
            ;;
        *)
            return 3
            ;;
    esac
    command -v i2cdetect >/dev/null 2>&1 || return 2
    itsa_bus=$(i2c_tools_adapter_number "$itsa_adapter") || return $?
    mkdir -p "$itsa_result_dir" || return 1
    itsa_log="$itsa_result_dir/i2cdetect_scan_${itsa_bus}_${itsa_mode}.log"

    set -- i2cdetect -y "$itsa_bus"
    if [ "$itsa_mode" = "read" ]; then
        set -- i2cdetect -r -y "$itsa_bus"
    fi
    if ! run_with_timeout_log "$itsa_timeout" "$itsa_log" "$@"; then
        log_file_with_label "I2C-SCAN" "$itsa_log"
        log_fail "[I2C-SCAN] adapter=i2c-$itsa_bus mode=$itsa_mode expected=completed-scan observed=command-failed-or-timeout artifact=$itsa_log"
        return 1
    fi
    if ! grep -Eq '(^|[[:space:]])0[[:space:]]+1[[:space:]]+2' "$itsa_log"; then
        log_file_with_label "I2C-SCAN" "$itsa_log"
        log_fail "[I2C-SCAN] adapter=i2c-$itsa_bus mode=$itsa_mode expected=address-matrix observed=malformed-output artifact=$itsa_log"
        return 1
    fi

    log_file_with_label "I2C-SCAN" "$itsa_log"
    log_info "[I2C-SCAN] adapter=i2c-$itsa_bus mode=$itsa_mode state=completed artifact=$itsa_log"
    return 0
}

# i2c_tools_read_register <adapter> <address> <register> <b|w> <timeout> <result-dir> [expected] [mask]
# Reads one explicitly selected register and optionally validates masked data.
i2c_tools_read_register() {
    itrr_adapter="$1"
    itrr_address="$2"
    itrr_register="$3"
    itrr_mode="$4"
    itrr_timeout="$5"
    itrr_result_dir="$6"
    itrr_expected="${7:-}"
    itrr_mask="${8:-}"
    I2C_TOOLS_LAST_READ=""

    [ -n "$itrr_result_dir" ] || return 3
    case "$itrr_mode" in
        b|w)
            ;;
        *)
            return 3
            ;;
    esac
    case "$itrr_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac
    i2c_tools_value_in_range "$itrr_address" 3 119 || return 3
    i2c_tools_value_in_range "$itrr_register" 0 255 || return 3
    if [ -n "$itrr_expected" ]; then
        if [ "$itrr_mode" = "w" ]; then
            i2c_tools_value_in_range "$itrr_expected" 0 65535 || return 3
        else
            i2c_tools_value_in_range "$itrr_expected" 0 255 || return 3
        fi
    fi
    if [ -n "$itrr_mask" ]; then
        if [ "$itrr_mode" = "w" ]; then
            i2c_tools_value_in_range "$itrr_mask" 0 65535 || return 3
        else
            i2c_tools_value_in_range "$itrr_mask" 0 255 || return 3
        fi
    fi
    command -v i2cget >/dev/null 2>&1 || return 2
    itrr_bus=$(i2c_tools_adapter_number "$itrr_adapter") || return $?
    mkdir -p "$itrr_result_dir" || return 1
    itrr_log="$itrr_result_dir/i2cget_${itrr_bus}_${itrr_address}_${itrr_register}_${itrr_mode}.log"

    if ! run_with_timeout_log \
        "$itrr_timeout" \
        "$itrr_log" \
        i2cget -y "$itrr_bus" "$itrr_address" "$itrr_register" "$itrr_mode"; then
        log_file_with_label "I2C-READ" "$itrr_log"
        log_fail "[I2C-READ] adapter=i2c-$itrr_bus address=$itrr_address register=$itrr_register mode=$itrr_mode expected=successful-read observed=command-failed-or-timeout artifact=$itrr_log"
        return 1
    fi

    I2C_TOOLS_LAST_READ=$(awk '/^0x[0-9a-fA-F]+$/ { value=$0 } END { print value }' "$itrr_log")
    i2c_tools_value_decimal "$I2C_TOOLS_LAST_READ" >/dev/null || {
        log_file_with_label "I2C-READ" "$itrr_log"
        log_fail "[I2C-READ] adapter=i2c-$itrr_bus address=$itrr_address register=$itrr_register expected=numeric-value observed=${I2C_TOOLS_LAST_READ:-missing} artifact=$itrr_log"
        return 1
    }

    if [ -n "$itrr_expected" ]; then
        itrr_actual_decimal=$(i2c_tools_value_decimal "$I2C_TOOLS_LAST_READ") || return 1
        itrr_expected_decimal=$(i2c_tools_value_decimal "$itrr_expected") || return 3
        if [ -n "$itrr_mask" ]; then
            itrr_mask_decimal=$(i2c_tools_value_decimal "$itrr_mask") || return 3
        elif [ "$itrr_mode" = "w" ]; then
            itrr_mask_decimal=65535
        else
            itrr_mask_decimal=255
        fi
        if [ $((itrr_actual_decimal & itrr_mask_decimal)) -ne $((itrr_expected_decimal & itrr_mask_decimal)) ]; then
            log_fail "[I2C-READ] adapter=i2c-$itrr_bus address=$itrr_address register=$itrr_register mask=$itrr_mask_decimal expected=$itrr_expected observed=$I2C_TOOLS_LAST_READ artifact=$itrr_log"
            return 1
        fi
    fi

    log_info "[I2C-READ] adapter=i2c-$itrr_bus address=$itrr_address register=$itrr_register mode=$itrr_mode value=$I2C_TOOLS_LAST_READ artifact=$itrr_log"
    return 0
}

I2C_TOOLS_RESTORE_PENDING=0
I2C_TOOLS_RESTORE_ADAPTER=""
I2C_TOOLS_RESTORE_ADDRESS=""
I2C_TOOLS_RESTORE_REGISTER=""
I2C_TOOLS_RESTORE_VALUE=""
I2C_TOOLS_RESTORE_MODE=""
I2C_TOOLS_RESTORE_TIMEOUT=""
I2C_TOOLS_RESTORE_RESULT_DIR=""

# i2c_tools_restore_pending_write
# Restores the original register value after an interrupted transactional write.
i2c_tools_restore_pending_write() {
    [ "$I2C_TOOLS_RESTORE_PENDING" -eq 1 ] || return 0
    if ! i2c_tools_write_register_value \
        "$I2C_TOOLS_RESTORE_ADAPTER" \
        "$I2C_TOOLS_RESTORE_ADDRESS" \
        "$I2C_TOOLS_RESTORE_REGISTER" \
        "$I2C_TOOLS_RESTORE_VALUE" \
        "$I2C_TOOLS_RESTORE_MODE" \
        "$I2C_TOOLS_RESTORE_TIMEOUT" \
        "$I2C_TOOLS_RESTORE_RESULT_DIR/i2cset_emergency_restore.log"; then
        return 1
    fi
    if ! i2c_tools_read_register \
        "$I2C_TOOLS_RESTORE_ADAPTER" \
        "$I2C_TOOLS_RESTORE_ADDRESS" \
        "$I2C_TOOLS_RESTORE_REGISTER" \
        "$I2C_TOOLS_RESTORE_MODE" \
        "$I2C_TOOLS_RESTORE_TIMEOUT" \
        "$I2C_TOOLS_RESTORE_RESULT_DIR" \
        "$I2C_TOOLS_RESTORE_VALUE"; then
        return 1
    fi
    I2C_TOOLS_RESTORE_PENDING=0
    return 0
}

# i2c_tools_write_register_value <adapter> <address> <register> <value> <b|w> <timeout> <log>
# Writes one validated register value for transactional helper use.
i2c_tools_write_register_value() {
    itwrv_adapter="$1"
    itwrv_address="$2"
    itwrv_register="$3"
    itwrv_value="$4"
    itwrv_mode="$5"
    itwrv_timeout="$6"
    itwrv_log="$7"

    case "$itwrv_mode" in
        b|w)
            ;;
        *)
            return 3
            ;;
    esac
    case "$itwrv_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac
    i2c_tools_value_in_range "$itwrv_address" 3 119 || return 3
    i2c_tools_value_in_range "$itwrv_register" 0 255 || return 3
    if [ "$itwrv_mode" = "w" ]; then
        i2c_tools_value_in_range "$itwrv_value" 0 65535 || return 3
    else
        i2c_tools_value_in_range "$itwrv_value" 0 255 || return 3
    fi
    command -v i2cset >/dev/null 2>&1 || return 2
    itwrv_bus=$(i2c_tools_adapter_number "$itwrv_adapter") || return $?

    run_with_timeout_log \
        "$itwrv_timeout" \
        "$itwrv_log" \
        i2cset -y "$itwrv_bus" "$itwrv_address" "$itwrv_register" "$itwrv_value" "$itwrv_mode"
}

# i2c_tools_write_restore_register <adapter> <address> <register> <value> <b|w> <timeout> <result-dir>
# Writes, reads back, restores, and verifies one explicitly selected register.
i2c_tools_write_restore_register() {
    itwrr_adapter="$1"
    itwrr_address="$2"
    itwrr_register="$3"
    itwrr_value="$4"
    itwrr_mode="$5"
    itwrr_timeout="$6"
    itwrr_result_dir="$7"

    [ -n "$itwrr_result_dir" ] || return 3
    command -v i2cget >/dev/null 2>&1 || return 2
    command -v i2cset >/dev/null 2>&1 || return 2
    mkdir -p "$itwrr_result_dir" || return 1

    i2c_tools_read_register \
        "$itwrr_adapter" "$itwrr_address" "$itwrr_register" \
        "$itwrr_mode" "$itwrr_timeout" "$itwrr_result_dir"
    itwrr_read_status=$?
    [ "$itwrr_read_status" -eq 0 ] || return "$itwrr_read_status"
    itwrr_original=$I2C_TOOLS_LAST_READ
    itwrr_original_decimal=$(i2c_tools_value_decimal "$itwrr_original") || return 1
    itwrr_requested_decimal=$(i2c_tools_value_decimal "$itwrr_value") || return 3
    if [ "$itwrr_original_decimal" -eq "$itwrr_requested_decimal" ]; then
        log_fail "[I2C-WRITE] address=$itwrr_address register=$itwrr_register expected=different-test-value observed=request-equals-original-$itwrr_original"
        return 3
    fi

    I2C_TOOLS_RESTORE_PENDING=1
    I2C_TOOLS_RESTORE_ADAPTER=$itwrr_adapter
    I2C_TOOLS_RESTORE_ADDRESS=$itwrr_address
    I2C_TOOLS_RESTORE_REGISTER=$itwrr_register
    I2C_TOOLS_RESTORE_VALUE=$itwrr_original
    I2C_TOOLS_RESTORE_MODE=$itwrr_mode
    I2C_TOOLS_RESTORE_TIMEOUT=$itwrr_timeout
    I2C_TOOLS_RESTORE_RESULT_DIR=$itwrr_result_dir

    itwrr_write_log="$itwrr_result_dir/i2cset_test_write.log"
    if ! i2c_tools_write_register_value \
        "$itwrr_adapter" "$itwrr_address" "$itwrr_register" \
        "$itwrr_value" "$itwrr_mode" "$itwrr_timeout" "$itwrr_write_log"; then
        log_file_with_label "I2C-WRITE" "$itwrr_write_log"
        if i2c_tools_restore_pending_write; then
            log_info "[I2C-RESTORE] original value restored after test-write failure"
        else
            log_fail "[I2C-RESTORE] expected=$itwrr_original observed=emergency-restore-failed"
        fi
        return 1
    fi

    if ! i2c_tools_read_register \
        "$itwrr_adapter" "$itwrr_address" "$itwrr_register" \
        "$itwrr_mode" "$itwrr_timeout" "$itwrr_result_dir" \
        "$itwrr_value"; then
        if i2c_tools_restore_pending_write; then
            log_info "[I2C-RESTORE] original value restored after read-back failure"
        else
            log_fail "[I2C-RESTORE] expected=$itwrr_original observed=emergency-restore-failed"
        fi
        return 1
    fi

    itwrr_restore_log="$itwrr_result_dir/i2cset_restore.log"
    if ! i2c_tools_write_register_value \
        "$itwrr_adapter" "$itwrr_address" "$itwrr_register" \
        "$itwrr_original" "$itwrr_mode" "$itwrr_timeout" "$itwrr_restore_log"; then
        log_file_with_label "I2C-RESTORE" "$itwrr_restore_log"
        log_fail "[I2C-RESTORE] address=$itwrr_address register=$itwrr_register expected=$itwrr_original observed=restore-write-failed artifact=$itwrr_restore_log"
        return 1
    fi
    if ! i2c_tools_read_register \
        "$itwrr_adapter" "$itwrr_address" "$itwrr_register" \
        "$itwrr_mode" "$itwrr_timeout" "$itwrr_result_dir" \
        "$itwrr_original"; then
        log_fail "[I2C-RESTORE] address=$itwrr_address register=$itwrr_register expected=$itwrr_original observed=restore-verification-failed"
        return 1
    fi

    I2C_TOOLS_RESTORE_PENDING=0
    log_info "[I2C-WRITE] adapter=$itwrr_adapter address=$itwrr_address register=$itwrr_register test_value=$itwrr_value original=$itwrr_original state=write-readback-restored"
    return 0
}

###############################################################################
# i2c_run_legacy_test <result-dir> <adapter> <timeout-seconds>
# Runs the image-provided i2c-msm-test compatibility path and verifies both its
# status and transfer markers. Returns 0 for success, 1 for a failed transfer,
# 2 when the tool is absent, 3 for invalid arguments, and 4 without an adapter.
###############################################################################
i2c_run_legacy_test() {
    irlt_result_dir="$1"
    irlt_requested_adapter="$2"
    irlt_timeout="$3"
    I2C_LEGACY_SELECTED_ADAPTER=""

    [ -n "$irlt_result_dir" ] && [ -n "$irlt_requested_adapter" ] || return 3
    case "$irlt_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac

    command -v i2c-msm-test >/dev/null 2>&1 || return 2

    case "$irlt_requested_adapter" in
        auto)
            for irlt_devnode in /dev/i2c-*; do
                [ -c "$irlt_devnode" ] || continue
                I2C_LEGACY_SELECTED_ADAPTER="$irlt_devnode"
                break
            done
            ;;
        /dev/i2c-*)
            I2C_LEGACY_SELECTED_ADAPTER="$irlt_requested_adapter"
            ;;
        *)
            I2C_LEGACY_SELECTED_ADAPTER="/dev/i2c-$irlt_requested_adapter"
            ;;
    esac

    [ -n "$I2C_LEGACY_SELECTED_ADAPTER" ] &&
        [ -c "$I2C_LEGACY_SELECTED_ADAPTER" ] || return 4

    log_info "I2C functional target: adapter=$I2C_LEGACY_SELECTED_ADAPTER command=i2c-msm-test timeout=${irlt_timeout}s"
    if ! run_with_timeout_log \
        "$irlt_timeout" \
        "$irlt_result_dir/i2c_msm_test.log" \
        i2c-msm-test -v -D "$I2C_LEGACY_SELECTED_ADAPTER" -l; then
        log_file_with_label "I2C-LEGACY" "$irlt_result_dir/i2c_msm_test.log"
        return 1
    fi

    if ! grep -q 'Reading' "$irlt_result_dir/i2c_msm_test.log" ||
       ! grep -q 'ret:1' "$irlt_result_dir/i2c_msm_test.log"; then
        log_file_with_label "I2C-LEGACY" "$irlt_result_dir/i2c_msm_test.log"
        return 1
    fi

    return 0
}

###############################################################################
# pcie_collect_runtime_health <result-dir>
# Captures PCI device link, MSI, driver, and runtime-power evidence without
# changing link or power state. Returns 0 when inventory is readable, 1 when
# malformed, 2 when PCI is absent, and 3 for invalid arguments.
###############################################################################
pcie_collect_runtime_health() {
    pcrh_result_dir="$1"
    PCIE_RUNTIME_DEVICE_COUNT=0
    PCIE_RUNTIME_BOUND_COUNT=0
    PCIE_RUNTIME_LINK_COUNT=0
    PCIE_RUNTIME_MSI_DEVICE_COUNT=0
    PCIE_RUNTIME_POWER_COUNT=0
    PCIE_RUNTIME_INACTIVE_PORT_COUNT=0
    PCIE_RUNTIME_FAILURE_REASON=""
    pcrh_invalid_link_count=0

    [ -n "$pcrh_result_dir" ] || return 3
    mkdir -p "$pcrh_result_dir" || return 1
    : >"$pcrh_result_dir/pcie_runtime.tsv"

    log_info "PCIe runtime validation: collecting driver, link, MSI, and runtime-power evidence"

    for pcrh_device in /sys/bus/pci/devices/*; do
        [ -d "$pcrh_device" ] || continue
        PCIE_RUNTIME_DEVICE_COUNT=$((PCIE_RUNTIME_DEVICE_COUNT + 1))
        pcrh_vendor=$(cat "$pcrh_device/vendor" 2>/dev/null || true)
        pcrh_device_id=$(cat "$pcrh_device/device" 2>/dev/null || true)
        pcrh_class=$(cat "$pcrh_device/class" 2>/dev/null || true)
        if ! printf '%s\n' "$pcrh_vendor" "$pcrh_device_id" "$pcrh_class" | awk '
            NR <= 2 { if (length($0) != 6 || $0 !~ /^0x[[:xdigit:]]+$/) bad=1 }
            NR == 3 { if (length($0) != 8 || $0 !~ /^0x[[:xdigit:]]+$/) bad=1 }
            END { exit bad }
        '; then
            pcrh_invalid_link_count=$((pcrh_invalid_link_count + 1))
            log_fail "Malformed PCI identity attributes: $pcrh_device"
        fi
        pcrh_driver=$(platform_device_driver_name "$pcrh_device" 2>/dev/null || true)
        if [ -n "$pcrh_driver" ]; then
            PCIE_RUNTIME_BOUND_COUNT=$((PCIE_RUNTIME_BOUND_COUNT + 1))
        fi
        pcrh_current_speed=$(cat "$pcrh_device/current_link_speed" 2>/dev/null || true)
        pcrh_max_speed=$(cat "$pcrh_device/max_link_speed" 2>/dev/null || true)
        pcrh_current_width=$(cat "$pcrh_device/current_link_width" 2>/dev/null || true)
        pcrh_max_width=$(cat "$pcrh_device/max_link_width" 2>/dev/null || true)
        pcrh_runtime_status=$(cat "$pcrh_device/power/runtime_status" 2>/dev/null || true)
        pcrh_msi_count=0
        pcrh_link_state="unexposed"

        if [ -d "$pcrh_device/msi_irqs" ]; then
            pcrh_msi_count=$(find "$pcrh_device/msi_irqs" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d '[:space:]')
        fi
        case "$pcrh_msi_count" in
            ''|*[!0-9]*)
                pcrh_msi_count=0
                ;;
        esac
        if [ "$pcrh_msi_count" -gt 0 ]; then
            PCIE_RUNTIME_MSI_DEVICE_COUNT=$((PCIE_RUNTIME_MSI_DEVICE_COUNT + 1))
        fi

        if [ -e "$pcrh_device/current_link_width" ]; then
            case "$pcrh_current_width" in
                ''|*[!0-9]*)
                    pcrh_invalid_link_count=$((pcrh_invalid_link_count + 1))
                    log_fail "Malformed negotiated PCIe width: $pcrh_device"
                    ;;
            esac
        fi
        if [ -n "$pcrh_current_speed" ] || [ -n "$pcrh_current_width" ]; then
            PCIE_RUNTIME_LINK_COUNT=$((PCIE_RUNTIME_LINK_COUNT + 1))
            pcrh_link_state="up"
            case "$pcrh_current_width" in
                0|0x|0X)
                    case "$pcrh_class" in
                        0x0604*|0604*)
                            pcrh_link_state="inactive-bridge-port"
                            PCIE_RUNTIME_INACTIVE_PORT_COUNT=$((PCIE_RUNTIME_INACTIVE_PORT_COUNT + 1))
                            ;;
                        *)
                            pcrh_link_state="invalid-zero-width"
                            pcrh_invalid_link_count=$((pcrh_invalid_link_count + 1))
                            ;;
                    esac
                    ;;
            esac
        fi
        [ -n "$pcrh_runtime_status" ] && PCIE_RUNTIME_POWER_COUNT=$((PCIE_RUNTIME_POWER_COUNT + 1))

        printf '%s\tvendor=%s\tdevice=%s\tclass=%s\tdriver=%s\tcurrent_speed=%s\tmax_speed=%s\tcurrent_width=%s\tmax_width=%s\tlink_state=%s\tmsi_irqs=%s\truntime_status=%s\n' \
            "${pcrh_device##*/}" \
            "${pcrh_vendor:-unknown}" \
            "${pcrh_device_id:-unknown}" \
            "${pcrh_class:-unknown}" \
            "${pcrh_driver:-unbound}" \
            "${pcrh_current_speed:-unexposed}" \
            "${pcrh_max_speed:-unexposed}" \
            "${pcrh_current_width:-unexposed}" \
            "${pcrh_max_width:-unexposed}" \
            "$pcrh_link_state" \
            "$pcrh_msi_count" \
            "${pcrh_runtime_status:-unexposed}" >>"$pcrh_result_dir/pcie_runtime.tsv"
        log_info "[PCIE] bdf=${pcrh_device##*/} id=${pcrh_vendor:-unknown}:${pcrh_device_id:-unknown} class=${pcrh_class:-unknown} driver=${pcrh_driver:-unbound} link=${pcrh_current_speed:-unexposed}/x${pcrh_current_width:-unexposed} link_state=$pcrh_link_state max=${pcrh_max_speed:-unexposed}/x${pcrh_max_width:-unexposed} msi_irqs=$pcrh_msi_count runtime_status=${pcrh_runtime_status:-unexposed}"
    done

    if [ "$PCIE_RUNTIME_DEVICE_COUNT" -eq 0 ]; then
        return 2
    fi

    if [ "$pcrh_invalid_link_count" -gt 0 ]; then
        # Exported result for suite orchestration after this helper returns.
        # shellcheck disable=SC2034
        PCIE_RUNTIME_FAILURE_REASON="$pcrh_invalid_link_count PCIe device(s) have malformed identity/link evidence or invalid endpoint width"
        return 1
    fi

    log_info "PCIe runtime summary: devices=$PCIE_RUNTIME_DEVICE_COUNT links=$PCIE_RUNTIME_LINK_COUNT inactive_bridge_ports=$PCIE_RUNTIME_INACTIVE_PORT_COUNT msi_devices=$PCIE_RUNTIME_MSI_DEVICE_COUNT power_nodes=$PCIE_RUNTIME_POWER_COUNT artifact=$pcrh_result_dir/pcie_runtime.tsv"
    return 0
}

###############################################################################
# pcie_classify_kernel_errors <result-dir>
# Separate a verified empty host's no-device message from captured PCI faults.
# Reuses sysfs/DT helpers and one captured log, no hardware state is changed.
# Returns 0 for faults, 1 for clean/advisory-only, 2 for unavailable evidence.
###############################################################################
pcie_classify_kernel_errors() (
    pcke_dir="$1"
    : >"$pcke_dir/pcie_fatal_errors.log" || return 2
    : >"$pcke_dir/pcie_empty_ports.log" || return 2
    [ -s "$pcke_dir/dmesg_snapshot.log" ] || return 2
    [ -r "$pcke_dir/dmesg_errors.log" ] || return 2

    while IFS= read -r pcke_line || [ -n "$pcke_line" ]; do
        pcke_empty=0
        case "$pcke_line" in
            *": Device not found")
                pcke_text=$(printf '%s\n' "$pcke_line" | sed -E 's/^(\[[^]]*\][[:space:]]*)*//')
                pcke_id=${pcke_text%: Device not found}
                pcke_driver=${pcke_id%% *}
                pcke_id=${pcke_id#* }
                case "$pcke_id" in
                    ''|*[![:alnum:]._-]*)
                        printf '%s\n' "$pcke_line" >>"$pcke_dir/pcie_fatal_errors.log" || return 2
                        continue
                        ;;
                esac
                pcke_host=$(readlink -f "/sys/bus/platform/devices/$pcke_id" 2>/dev/null || true)
                pcke_bound=$(platform_device_driver_name "$pcke_host" 2>/dev/null || true)
                pcke_host_dt=$(readlink -f "$pcke_host/of_node" 2>/dev/null || true)
                pcke_bridges=0
                pcke_endpoints=0
                pcke_port_dt=""
                if [ -n "$pcke_host" ] && [ "$pcke_bound" = "$pcke_driver" ] &&
                   dt_node_enabled "$pcke_host_dt"; then
                    for pcke_device in /sys/bus/pci/devices/*; do
                        [ -d "$pcke_device" ] || continue
                        pcke_path=$(readlink -f "$pcke_device") || return 2
                        case "$pcke_path" in
                            "$pcke_host"/*)
                                ;;
                            *)
                                continue
                                ;;
                        esac
                        pcke_class=$(cat "$pcke_device/class" 2>/dev/null || true)
                        case "$pcke_class" in
                            0x0604*)
                                pcke_bridges=$((pcke_bridges + 1))
                                pcke_port_dt=$(readlink -f "$pcke_device/of_node" 2>/dev/null || true)
                                ;;
                            *)
                                pcke_endpoints=$((pcke_endpoints + 1))
                                ;;
                        esac
                    done
                    # A registered root port alone does not require a cable or
                    # endpoint. Enabled descendants declare expected hardware.
                    pcke_related=0
                    case "$pcke_port_dt" in
                        "$pcke_host_dt"/*)
                            pcke_related=1
                            ;;
                    esac
                    if [ "$pcke_bridges" -eq 1 ] && [ "$pcke_endpoints" -eq 0 ] &&
                       [ "$pcke_related" -eq 1 ] && dt_node_enabled "$pcke_port_dt"; then
                        pcke_declarations=$(find "$pcke_port_dt" -mindepth 1 \( -name reg -o -name compatible \) -type f) || return 2
                        pcke_expected=0
                        while IFS= read -r pcke_property; do
                            [ -n "$pcke_property" ] || continue
                            pcke_node=${pcke_property%/*}
                            [ "$pcke_node" != "$pcke_port_dt" ] || continue
                            if dt_node_enabled "$pcke_node"; then
                                pcke_expected=1
                                break
                            fi
                        done <<PCIE_DECLARATIONS
$pcke_declarations
PCIE_DECLARATIONS
                        if [ "$pcke_expected" -eq 0 ]; then
                            pcke_empty=1
                        fi
                    fi
                fi
                ;;
        esac
        if [ "$pcke_empty" -eq 1 ]; then
            printf '%s\n' "$pcke_line" >>"$pcke_dir/pcie_empty_ports.log" || return 2
        else
            printf '%s\n' "$pcke_line" >>"$pcke_dir/pcie_fatal_errors.log" || return 2
        fi
    done <"$pcke_dir/dmesg_errors.log"
    if [ -s "$pcke_dir/pcie_empty_ports.log" ]; then
        log_warn "PCIe host has a registered root port without an enumerated or DT-declared downstream device"
        log_file_with_label PCIE-EMPTY "$pcke_dir/pcie_empty_ports.log"
    fi
    [ -s "$pcke_dir/pcie_fatal_errors.log" ]
)

###############################################################################
# usb_collect_host_inventory <result-dir>
# Captures USB root hubs, connected devices, interfaces, speeds, drivers, and
# runtime-power state. Returns 0 for host runtime, 1 for malformed host state,
# 2 when host mode is inactive, and 3 for invalid arguments.
###############################################################################
usb_collect_host_inventory() {
    uchi_result_dir="$1"
    USB_RUNTIME_ROOT_HUB_COUNT=0
    USB_RUNTIME_DEVICE_COUNT=0
    USB_RUNTIME_INTERFACE_COUNT=0
    USB_RUNTIME_BOUND_INTERFACE_COUNT=0
    USB_RUNTIME_FAILURE_REASON=""

    [ -n "$uchi_result_dir" ] || return 3
    mkdir -p "$uchi_result_dir" || return 1
    : >"$uchi_result_dir/usb_host_runtime.tsv"

    log_info "USB host validation: collecting root-hub, device, interface, speed, driver, and runtime-power evidence"

    for uchi_hub in /sys/bus/usb/devices/usb*; do
        [ -d "$uchi_hub" ] || continue
        USB_RUNTIME_ROOT_HUB_COUNT=$((USB_RUNTIME_ROOT_HUB_COUNT + 1))
        for uchi_attr in idVendor idProduct bDeviceClass; do
            uchi_value=$(cat "$uchi_hub/$uchi_attr" 2>/dev/null || true)
            if ! printf '%s\n' "$uchi_value" | grep -Eq '^[[:xdigit:]]+$'; then
                USB_RUNTIME_FAILURE_REASON="malformed root-hub identity attribute $uchi_attr"
                log_fail "$USB_RUNTIME_FAILURE_REASON: $uchi_hub"
                return 1
            fi
        done
        uchi_speed=$(cat "$uchi_hub/speed" 2>/dev/null || true)
        uchi_runtime=$(cat "$uchi_hub/power/runtime_status" 2>/dev/null || true)
        uchi_path=$(readlink -f "$uchi_hub" 2>/dev/null || true)
        printf 'root-hub\t%s\tspeed=%s\truntime_status=%s\tpath=%s\n' \
            "${uchi_hub##*/}" \
            "${uchi_speed:-unknown}" \
            "${uchi_runtime:-unexposed}" \
            "${uchi_path:-unknown}" >>"$uchi_result_dir/usb_host_runtime.tsv"
        log_info "[USB-ROOT] hub=${uchi_hub##*/} speed=${uchi_speed:-unknown} runtime_status=${uchi_runtime:-unexposed} path=${uchi_path:-unknown}"
    done

    if [ "$USB_RUNTIME_ROOT_HUB_COUNT" -eq 0 ]; then
        for uchi_role in /sys/class/usb_role/*/role /sys/class/typec/*/data_role; do
            [ -r "$uchi_role" ] || continue
            uchi_role_value=$(tr -d '[:space:]' <"$uchi_role" 2>/dev/null)
            [ -n "$uchi_role_value" ] || continue
            case "$uchi_role_value" in
                host|"[host]device"|"device[host]")
                    USB_RUNTIME_FAILURE_REASON="host role is active but no root hub is exposed"
                    log_fail "$USB_RUNTIME_FAILURE_REASON: $uchi_role"
                    return 1
                    ;;
                device|peripheral|none)
                    log_info "USB host mode is inactive: role_node=$uchi_role role=$uchi_role_value"
                    return 2
                    ;;
            esac
        done
        # Exported result for suite orchestration after this helper returns.
        # shellcheck disable=SC2034
        USB_RUNTIME_FAILURE_REASON="no USB root hubs are exposed and no inactive device role could be confirmed"
        return 1
    fi

    for uchi_device in /sys/bus/usb/devices/*-*; do
        [ -d "$uchi_device" ] || continue
        case "${uchi_device##*/}" in
            *:*)
                continue
                ;;
        esac
        [ -r "$uchi_device/idVendor" ] || continue

        USB_RUNTIME_DEVICE_COUNT=$((USB_RUNTIME_DEVICE_COUNT + 1))
        uchi_vendor=$(cat "$uchi_device/idVendor" 2>/dev/null || true)
        uchi_product_id=$(cat "$uchi_device/idProduct" 2>/dev/null || true)
        uchi_product=$(tr -d '\000' <"$uchi_device/product" 2>/dev/null || true)
        uchi_speed=$(cat "$uchi_device/speed" 2>/dev/null || true)
        uchi_runtime=$(cat "$uchi_device/power/runtime_status" 2>/dev/null || true)
        log_info "[USB-DEVICE] device=${uchi_device##*/} id=${uchi_vendor:-unknown}:${uchi_product_id:-unknown} product=${uchi_product:-unknown} speed_mbps=${uchi_speed:-unknown} runtime_status=${uchi_runtime:-unexposed}"

        for uchi_interface in "$uchi_device":*; do
            [ -d "$uchi_interface" ] || continue
            [ -r "$uchi_interface/bInterfaceClass" ] || continue
            USB_RUNTIME_INTERFACE_COUNT=$((USB_RUNTIME_INTERFACE_COUNT + 1))
            uchi_class=$(cat "$uchi_interface/bInterfaceClass" 2>/dev/null || true)
            uchi_driver=$(platform_device_driver_name "$uchi_interface" 2>/dev/null || true)
            [ -n "$uchi_driver" ] && USB_RUNTIME_BOUND_INTERFACE_COUNT=$((USB_RUNTIME_BOUND_INTERFACE_COUNT + 1))
            printf 'interface\t%s\tclass=%s\tdriver=%s\tparent=%s\n' \
                "${uchi_interface##*/}" \
                "${uchi_class:-unknown}" \
                "${uchi_driver:-unbound}" \
                "${uchi_device##*/}" >>"$uchi_result_dir/usb_host_runtime.tsv"
            log_info "[USB-INTERFACE] interface=${uchi_interface##*/} class=${uchi_class:-unknown} driver=${uchi_driver:-unbound}"
        done
    done

    log_info "USB host summary: root_hubs=$USB_RUNTIME_ROOT_HUB_COUNT devices=$USB_RUNTIME_DEVICE_COUNT interfaces=$USB_RUNTIME_INTERFACE_COUNT bound_interfaces=$USB_RUNTIME_BOUND_INTERFACE_COUNT artifact=$uchi_result_dir/usb_host_runtime.tsv"
    return 0
}

###############################################################################
# usb_validate_hid_runtime <result-dir>
# Validates binding for connected USB HID class interfaces. Returns 0 when all
# discovered interfaces are bound, 1 when any is unbound, 2 when absent, and 3
# for invalid arguments.
###############################################################################
usb_validate_hid_runtime() {
    uvhr_result_dir="$1"
    USB_HID_INTERFACE_COUNT=0
    USB_HID_BOUND_COUNT=0
    USB_HID_UNBOUND_COUNT=0

    [ -n "$uvhr_result_dir" ] || return 3
    mkdir -p "$uvhr_result_dir" || return 1
    : >"$uvhr_result_dir/usb_hid_runtime.tsv"

    log_info "USB HID validation: checking class interfaces and kernel-driver binding"

    for uvhr_class_file in /sys/bus/usb/devices/*:*/bInterfaceClass; do
        [ -r "$uvhr_class_file" ] || continue
        [ "$(cat "$uvhr_class_file" 2>/dev/null)" = "03" ] || continue

        uvhr_interface=$(dirname "$uvhr_class_file")
        uvhr_interface_name=${uvhr_interface##*/}
        uvhr_device_name=${uvhr_interface_name%%:*}
        uvhr_device="/sys/bus/usb/devices/$uvhr_device_name"
        uvhr_driver=$(platform_device_driver_name "$uvhr_interface" 2>/dev/null || true)
        uvhr_vendor=$(cat "$uvhr_device/idVendor" 2>/dev/null || true)
        uvhr_product_id=$(cat "$uvhr_device/idProduct" 2>/dev/null || true)
        uvhr_product=$(tr -d '\000' <"$uvhr_device/product" 2>/dev/null || true)
        USB_HID_INTERFACE_COUNT=$((USB_HID_INTERFACE_COUNT + 1))

        if [ -n "$uvhr_driver" ]; then
            USB_HID_BOUND_COUNT=$((USB_HID_BOUND_COUNT + 1))
        else
            USB_HID_UNBOUND_COUNT=$((USB_HID_UNBOUND_COUNT + 1))
        fi

        printf '%s\tdevice=%s\tid=%s:%s\tproduct=%s\tdriver=%s\n' \
            "$uvhr_interface_name" \
            "$uvhr_device_name" \
            "${uvhr_vendor:-unknown}" \
            "${uvhr_product_id:-unknown}" \
            "${uvhr_product:-unknown}" \
            "${uvhr_driver:-unbound}" >>"$uvhr_result_dir/usb_hid_runtime.tsv"
        log_info "[USB-HID] interface=$uvhr_interface_name device=$uvhr_device_name id=${uvhr_vendor:-unknown}:${uvhr_product_id:-unknown} product=${uvhr_product:-unknown} driver=${uvhr_driver:-unbound}"
    done

    [ "$USB_HID_INTERFACE_COUNT" -gt 0 ] || return 2
    [ "$USB_HID_UNBOUND_COUNT" -eq 0 ] || return 1
    return 0
}

###############################################################################
# usb_validate_mass_storage_runtime <result-dir> <read-verify> <wait-seconds>
# Validates USB mass-storage binding and block nodes, then optionally performs
# a non-destructive 512-byte read. Returns 0 for healthy devices, 1 for a
# runtime failure, 2 when no fixture is present, and 3 for invalid arguments.
###############################################################################
usb_validate_mass_storage_runtime() {
    uvms_result_dir="$1"
    uvms_read_verify="$2"
    uvms_wait_seconds="$3"
    USB_MSD_DEVICE_COUNT=0
    USB_MSD_FAILURE_COUNT=0

    [ -n "$uvms_result_dir" ] || return 3
    case "$uvms_read_verify" in
        0|1)
            ;;
        *)
            return 3
            ;;
    esac
    case "$uvms_wait_seconds" in
        ''|*[!0-9]*)
            return 3
            ;;
    esac

    mkdir -p "$uvms_result_dir" || return 1
    : >"$uvms_result_dir/usb_msd_runtime.tsv"
    uvms_device_file="$uvms_result_dir/usb_msd_devices.list"
    : >"$uvms_device_file"

    log_info "USB mass-storage validation: checking class binding, block-device creation, and optional read access"

    for uvms_class_file in /sys/bus/usb/devices/*:*/bInterfaceClass; do
        [ -r "$uvms_class_file" ] || continue
        [ "$(cat "$uvms_class_file" 2>/dev/null)" = "08" ] || continue
        uvms_interface_name=$(basename "$(dirname "$uvms_class_file")")
        uvms_device_name=${uvms_interface_name%%:*}
        if ! grep -Fqx "$uvms_device_name" "$uvms_device_file"; then
            printf '%s\n' "$uvms_device_name" >>"$uvms_device_file"
        fi
    done

    while IFS= read -r uvms_device_name; do
        [ -n "$uvms_device_name" ] || continue
        USB_MSD_DEVICE_COUNT=$((USB_MSD_DEVICE_COUNT + 1))
        uvms_device="/sys/bus/usb/devices/$uvms_device_name"
        uvms_vendor=$(cat "$uvms_device/idVendor" 2>/dev/null || true)
        uvms_product_id=$(cat "$uvms_device/idProduct" 2>/dev/null || true)
        uvms_product=$(tr -d '\000' <"$uvms_device/product" 2>/dev/null || true)
        uvms_driver=""
        uvms_block_list=""

        for uvms_interface in "$uvms_device":*; do
            [ -d "$uvms_interface" ] || continue
            [ "$(cat "$uvms_interface/bInterfaceClass" 2>/dev/null)" = "08" ] || continue
            uvms_driver=$(platform_device_driver_name "$uvms_interface" 2>/dev/null || true)

            if [ -z "$uvms_driver" ]; then
                break
            fi

            uvms_waited=0
            while [ "$uvms_waited" -le "$uvms_wait_seconds" ]; do
                uvms_block_list="$({
                    for uvms_block_path in \
                        "$uvms_interface"/host*/target*/*/block/* \
                        "$uvms_interface"/host*/target*/*/*/block/* \
                        "$uvms_interface"/host*/target*/block/*; do
                        [ -e "$uvms_block_path" ] || continue
                        basename "$uvms_block_path"
                    done
                } | sort -u)"
                [ -n "$uvms_block_list" ] && break
                [ "$uvms_waited" -eq "$uvms_wait_seconds" ] && break
                sleep 1
                uvms_waited=$((uvms_waited + 1))
            done
            break
        done

        printf '%s\tid=%s:%s\tproduct=%s\tdriver=%s\tblocks=%s\n' \
            "$uvms_device_name" \
            "${uvms_vendor:-unknown}" \
            "${uvms_product_id:-unknown}" \
            "${uvms_product:-unknown}" \
            "${uvms_driver:-unbound}" \
            "${uvms_block_list:-none}" >>"$uvms_result_dir/usb_msd_runtime.tsv"
        log_info "[USB-MSD] device=$uvms_device_name id=${uvms_vendor:-unknown}:${uvms_product_id:-unknown} product=${uvms_product:-unknown} driver=${uvms_driver:-unbound} blocks=${uvms_block_list:-none}"

        if [ -z "$uvms_driver" ]; then
            USB_MSD_FAILURE_COUNT=$((USB_MSD_FAILURE_COUNT + 1))
            log_warn "USB mass-storage interface is unbound: device=$uvms_device_name"
            continue
        fi

        if [ -z "$uvms_block_list" ]; then
            USB_MSD_FAILURE_COUNT=$((USB_MSD_FAILURE_COUNT + 1))
            log_warn "USB mass-storage device has no block device after ${uvms_wait_seconds}s: device=$uvms_device_name driver=$uvms_driver"
            continue
        fi

        if [ "$uvms_read_verify" -eq 1 ]; then
            for uvms_block in $uvms_block_list; do
                if [ ! -b "/dev/$uvms_block" ]; then
                    USB_MSD_FAILURE_COUNT=$((USB_MSD_FAILURE_COUNT + 1))
                    log_warn "USB mass-storage block node is missing: /dev/$uvms_block"
                    continue
                fi

                log_info "USB mass-storage read validation: device=/dev/$uvms_block bytes=512"
                if ! dd \
                    if="/dev/$uvms_block" \
                    of=/dev/null \
                    bs=512 \
                    count=1 >"$uvms_result_dir/read_${uvms_block}.log" 2>&1; then
                    USB_MSD_FAILURE_COUNT=$((USB_MSD_FAILURE_COUNT + 1))
                    log_file_with_label "USB-MSD-READ" "$uvms_result_dir/read_${uvms_block}.log"
                fi
            done
        fi
    done <"$uvms_device_file"

    [ "$USB_MSD_DEVICE_COUNT" -gt 0 ] || return 2
    [ "$USB_MSD_FAILURE_COUNT" -eq 0 ] || return 1
    return 0
}

###############################################################################
# dt_validate_pmic_glink_ucsi <result-dir>
# Validates the Qualcomm PMIC GLINK parent, UCSI auxiliary driver, and Type-C
# runtime exposure only when an enabled PMIC GLINK DT node declares support.
###############################################################################
dt_validate_pmic_glink_ucsi() {
    dtvpgu_result_dir="$1"
    dtvpgu_nodes_file="$dtvpgu_result_dir/pmic_glink_nodes.log"
    dtvpgu_parent_count=0
    dtvpgu_aux_count=0
    dtvpgu_typec_count=0
    dtvpgu_role_invalid_count=0

    [ -n "$dtvpgu_result_dir" ] || return 3
    : >"$dtvpgu_nodes_file"

    log_info "PMIC GLINK/UCSI validation: checking enabled DT parents, auxiliary binding, Type-C ports, and role state"

    if ! dt_list_compatible_nodes \
        '(^|[[:space:]])qcom,([^[:space:]]+-)?pmic-glink([[:space:]]|$)' \
        regex >"$dtvpgu_nodes_file"; then
        test_result_record "SKIP" "Qualcomm PMIC GLINK UCSI capability is not enabled in the runtime device tree"
        return 0
    fi

    while IFS= read -r dtvpgu_node; do
        [ -n "$dtvpgu_node" ] || continue
        dtvpgu_parent_count=$((dtvpgu_parent_count + 1))
        dtvpgu_compatible="$(dt_property_text "$dtvpgu_node" compatible 2>/dev/null || true)"
        log_info "[PMIC-GLINK-DT] node=$dtvpgu_node compatible=${dtvpgu_compatible:-unknown}"

        if dtvpgu_device="$(find_platform_device_for_dt_node "$dtvpgu_node" 2>/dev/null)" &&
           dtvpgu_driver="$(platform_device_driver_name "$dtvpgu_device" 2>/dev/null)"; then
            test_result_record "PASS" "PMIC GLINK parent is bound: device=$(basename "$dtvpgu_device") driver=$dtvpgu_driver"
        else
            test_result_record "FAIL" "Enabled PMIC GLINK node has no bound runtime platform driver: ${dtvpgu_node##*/}"
        fi
    done <"$dtvpgu_nodes_file"

    for dtvpgu_aux in /sys/bus/auxiliary/devices/pmic_glink.ucsi.*; do
        [ -d "$dtvpgu_aux" ] || continue
        dtvpgu_aux_count=$((dtvpgu_aux_count + 1))
        if [ -L "$dtvpgu_aux/driver" ]; then
            dtvpgu_aux_driver="$(basename "$(readlink -f "$dtvpgu_aux/driver" 2>/dev/null)" 2>/dev/null || true)"
            log_info "[PMIC-GLINK-UCSI] auxiliary=${dtvpgu_aux##*/} driver=${dtvpgu_aux_driver:-unknown}"
            case "$dtvpgu_aux_driver" in
                *pmic_glink_ucsi)
                    test_result_record "PASS" "PMIC GLINK UCSI auxiliary device is bound: device=${dtvpgu_aux##*/} driver=$dtvpgu_aux_driver"
                    ;;
                *)
                    test_result_record "FAIL" "PMIC GLINK UCSI auxiliary device has unexpected driver: device=${dtvpgu_aux##*/} driver=${dtvpgu_aux_driver:-unknown}"
                    ;;
            esac
        else
            log_info "[PMIC-GLINK-UCSI] auxiliary=${dtvpgu_aux##*/} driver=unbound"
            test_result_record "FAIL" "PMIC GLINK UCSI auxiliary device is present but unbound: ${dtvpgu_aux##*/}"
        fi
    done

    if [ "$dtvpgu_aux_count" -eq 0 ]; then
        test_result_record "FAIL" "PMIC GLINK is declared but no UCSI auxiliary device is exposed"
    elif [ "$dtvpgu_aux_count" -lt "$dtvpgu_parent_count" ]; then
        test_result_record "FAIL" "Only $dtvpgu_aux_count UCSI auxiliary device(s) are exposed for $dtvpgu_parent_count PMIC GLINK parent(s)"
    fi

    : >"$dtvpgu_result_dir/typec_ports.log"
    for dtvpgu_port in /sys/class/typec/port*; do
        [ -d "$dtvpgu_port" ] || continue
        case "${dtvpgu_port##*/}" in
            *-partner*)
                continue
                ;;
        esac
        dtvpgu_port_path="$(readlink -f "$dtvpgu_port" 2>/dev/null || true)"
        case "$dtvpgu_port_path" in
            *pmic_glink.ucsi.*)
                ;;
            *)
                continue
                ;;
        esac

        dtvpgu_typec_count=$((dtvpgu_typec_count + 1))
        dtvpgu_power_role="$(cat "$dtvpgu_port/power_role" 2>/dev/null || true)"
        dtvpgu_data_role="$(cat "$dtvpgu_port/data_role" 2>/dev/null || true)"
        printf '%s\tpower_role=%s\tdata_role=%s\tpath=%s\n' \
            "${dtvpgu_port##*/}" \
            "${dtvpgu_power_role:-unknown}" \
            "${dtvpgu_data_role:-unknown}" \
            "${dtvpgu_port_path:-unknown}" >>"$dtvpgu_result_dir/typec_ports.log"
        log_info "[PMIC-GLINK-UCSI] port=${dtvpgu_port##*/} power_role=${dtvpgu_power_role:-unknown} data_role=${dtvpgu_data_role:-unknown}"

        case "$dtvpgu_power_role" in
            source|sink|*'[source]'*|*'[sink]'*)
                ;;
            *)
                dtvpgu_role_invalid_count=$((dtvpgu_role_invalid_count + 1))
                continue
                ;;
        esac
        case "$dtvpgu_data_role" in
            host|device|*'[host]'*|*'[device]'*)
                ;;
            *)
                dtvpgu_role_invalid_count=$((dtvpgu_role_invalid_count + 1))
                ;;
        esac
    done

    if [ "$dtvpgu_typec_count" -eq 0 ]; then
        test_result_record "FAIL" "PMIC GLINK UCSI is declared but no UCSI-backed Type-C ports are exposed"
    elif [ "$dtvpgu_role_invalid_count" -gt 0 ]; then
        test_result_record "FAIL" "PMIC GLINK UCSI has $dtvpgu_role_invalid_count Type-C port(s) with unreadable or invalid role state"
    else
        test_result_record "PASS" "PMIC GLINK UCSI exposes $dtvpgu_typec_count Type-C port(s) with valid power and data roles"
    fi
}

###############################################################################
# dt_validate_thermal_runtime <dt-root> <result-dir>
# Validates readable and plausible thermal-zone data when thermal zones are
# declared. Cooling devices are required only when a cooling provider exists.
###############################################################################
dt_validate_thermal_runtime() {
    dtvtr_root="$1"
    dtvtr_result_dir="$2"
    dtvtr_zone_file="$dtvtr_result_dir/thermal_zones.log"
    dtvtr_cooling_file="$dtvtr_result_dir/cooling_devices.log"
    dtvtr_zone_count=0
    dtvtr_readable_count=0
    dtvtr_unreadable_count=0
    dtvtr_invalid_count=0
    dtvtr_cooling_count=0
    dtvtr_cooling_invalid_count=0
    dtvtr_declared_count=0

    [ -d "$dtvtr_root" ] && [ -n "$dtvtr_result_dir" ] || return 3

    log_info "Thermal validation: checking enabled DT thermal zones, runtime temperatures, and cooling-device state"

    if [ ! -d "$dtvtr_root/thermal-zones" ]; then
        test_result_record "SKIP" "Runtime device tree does not declare thermal zones"
        return 0
    fi

    for dtvtr_declared in "$dtvtr_root/thermal-zones"/*; do
        [ -d "$dtvtr_declared" ] || continue
        dt_node_enabled "$dtvtr_declared" || continue
        dtvtr_declared_count=$((dtvtr_declared_count + 1))
    done

    if [ "$dtvtr_declared_count" -eq 0 ]; then
        test_result_record "SKIP" "Runtime device tree has no enabled thermal zones"
        return 0
    fi

    : >"$dtvtr_zone_file"
    for dtvtr_zone in /sys/class/thermal/thermal_zone*; do
        [ -d "$dtvtr_zone" ] || continue
        dtvtr_zone_count=$((dtvtr_zone_count + 1))
        dtvtr_type="$(cat "$dtvtr_zone/type" 2>/dev/null || true)"
        dtvtr_temp="$(cat "$dtvtr_zone/temp" 2>/dev/null || true)"
        printf '%s\ttype=%s\ttemp_mC=%s\n' \
            "${dtvtr_zone##*/}" \
            "${dtvtr_type:-unknown}" \
            "${dtvtr_temp:-unreadable}" >>"$dtvtr_zone_file"
        log_info "[THERMAL] zone=${dtvtr_zone##*/} type=${dtvtr_type:-unknown} temp_mC=${dtvtr_temp:-unreadable}"

        if [ -z "$dtvtr_type" ]; then
            dtvtr_invalid_count=$((dtvtr_invalid_count + 1))
            continue
        fi

        if [ -z "$dtvtr_temp" ]; then
            dtvtr_unreadable_count=$((dtvtr_unreadable_count + 1))
            continue
        fi

        case "$dtvtr_temp" in
            -*)
                dtvtr_temp_digits=${dtvtr_temp#-}
                ;;
            *)
                dtvtr_temp_digits=$dtvtr_temp
                ;;
        esac

        case "$dtvtr_temp_digits" in
            ''|*[!0-9]*)
                dtvtr_invalid_count=$((dtvtr_invalid_count + 1))
                ;;
            *)
                if [ "$dtvtr_temp" -lt -100000 ] || [ "$dtvtr_temp" -gt 250000 ]; then
                    dtvtr_invalid_count=$((dtvtr_invalid_count + 1))
                else
                    dtvtr_readable_count=$((dtvtr_readable_count + 1))
                fi
                ;;
        esac
    done

    if [ "$dtvtr_zone_count" -eq 0 ]; then
        test_result_record "FAIL" "Thermal zones are declared but no runtime thermal zones are exposed"
    elif [ "$dtvtr_invalid_count" -gt 0 ]; then
        test_result_record "FAIL" "Thermal runtime has $dtvtr_invalid_count malformed or implausible zone(s) out of $dtvtr_zone_count"
    elif [ "$dtvtr_readable_count" -eq 0 ]; then
        test_result_record "FAIL" "Thermal zones are exposed but none currently provide a readable temperature"
    else
        test_result_record "PASS" "Thermal runtime exposes $dtvtr_readable_count readable zone(s) with plausible temperatures"
        if [ "$dtvtr_unreadable_count" -gt 0 ]; then
            test_result_record "SKIP" "$dtvtr_unreadable_count optional or aggregate thermal zone(s) do not currently expose temperature data"
        fi
    fi

    : >"$dtvtr_cooling_file"
    for dtvtr_cooling in /sys/class/thermal/cooling_device*; do
        [ -d "$dtvtr_cooling" ] || continue
        dtvtr_cooling_count=$((dtvtr_cooling_count + 1))
        dtvtr_cooling_type="$(cat "$dtvtr_cooling/type" 2>/dev/null || true)"
        dtvtr_cooling_state="$(cat "$dtvtr_cooling/cur_state" 2>/dev/null || true)"
        dtvtr_cooling_max="$(cat "$dtvtr_cooling/max_state" 2>/dev/null || true)"
        printf '%s\ttype=%s\tstate=%s\tmax_state=%s\n' \
            "${dtvtr_cooling##*/}" \
            "${dtvtr_cooling_type:-unknown}" \
            "${dtvtr_cooling_state:-unknown}" \
            "${dtvtr_cooling_max:-unknown}" >>"$dtvtr_cooling_file"
        log_info "[THERMAL] cooling=${dtvtr_cooling##*/} type=${dtvtr_cooling_type:-unknown} state=${dtvtr_cooling_state:-unknown} max_state=${dtvtr_cooling_max:-unknown}"

        dtvtr_cooling_valid=1
        case "$dtvtr_cooling_state" in
            ''|*[!0-9]*)
                dtvtr_cooling_valid=0
                ;;
        esac
        case "$dtvtr_cooling_max" in
            ''|*[!0-9]*)
                dtvtr_cooling_valid=0
                ;;
        esac

        if [ "$dtvtr_cooling_valid" -eq 0 ] ||
           [ "$dtvtr_cooling_state" -gt "$dtvtr_cooling_max" ]; then
            dtvtr_cooling_invalid_count=$((dtvtr_cooling_invalid_count + 1))
        fi
    done

    if dt_list_enabled_property_nodes "$dtvtr_root" '#cooling-cells' >/dev/null 2>&1; then
        if [ "$dtvtr_cooling_count" -gt 0 ]; then
            if [ "$dtvtr_cooling_invalid_count" -eq 0 ]; then
                test_result_record "PASS" "Thermal runtime exposes $dtvtr_cooling_count valid cooling device(s)"
            else
                test_result_record "FAIL" "Thermal runtime has $dtvtr_cooling_invalid_count malformed cooling device(s) out of $dtvtr_cooling_count"
            fi
        else
            test_result_record "FAIL" "Cooling providers are declared but no runtime cooling devices are exposed"
        fi
    else
        test_result_record "SKIP" "Runtime device tree does not declare a cooling-device provider"
    fi
}

###############################################################################
# dt_capture_power_runtime <result-dir>
# Retains optional regulator and generic power-domain debugfs summaries. Their
# absence is not a failure because production images may disable debugfs.
###############################################################################
dt_capture_power_runtime() {
    dtcpr_result_dir="$1"
    dtcpr_regulator="/sys/kernel/debug/regulator/regulator_summary"
    dtcpr_genpd="/sys/kernel/debug/pm_genpd/pm_genpd_summary"

    [ -n "$dtcpr_result_dir" ] || return 3

    log_info "Power evidence validation: checking optional regulator and generic power-domain debugfs summaries"

    if [ -r "$dtcpr_regulator" ]; then
        if cp "$dtcpr_regulator" "$dtcpr_result_dir/regulator_summary.log"; then
            dtcpr_regulator_lines=$(wc -l <"$dtcpr_result_dir/regulator_summary.log" | tr -d '[:space:]')
            log_info "[POWER] regulator_summary source=$dtcpr_regulator lines=${dtcpr_regulator_lines:-0} artifact=$dtcpr_result_dir/regulator_summary.log"
            test_result_record "PASS" "Regulator runtime summary was captured"
        else
            test_result_record "FAIL" "Regulator runtime summary is readable but could not be captured"
        fi
    else
        test_result_record "SKIP" "Regulator debugfs summary is not exposed"
    fi

    if [ -r "$dtcpr_genpd" ]; then
        if cp "$dtcpr_genpd" "$dtcpr_result_dir/power_domain_summary.log"; then
            dtcpr_genpd_lines=$(wc -l <"$dtcpr_result_dir/power_domain_summary.log" | tr -d '[:space:]')
            log_info "[POWER] power_domain_summary source=$dtcpr_genpd lines=${dtcpr_genpd_lines:-0} artifact=$dtcpr_result_dir/power_domain_summary.log"
            test_result_record "PASS" "Generic power-domain runtime summary was captured"
        else
            test_result_record "FAIL" "Generic power-domain summary is readable but could not be captured"
        fi
    else
        test_result_record "SKIP" "Generic power-domain debugfs summary is not exposed"
    fi
}

###############################################################################
# dt_validate_tee_runtime <result-dir>
# Distinguishes declared OP-TEE from a generic TEE device, which is commonly
# the Qualcomm TEE flow on platforms without an OP-TEE DT node.
###############################################################################
dt_validate_tee_runtime() {
    dtvtr_result_dir="$1"
    [ -n "$dtvtr_result_dir" ] || return 3

    if dt_list_compatible_nodes '(^|[[:space:]])linaro,optee-tz([[:space:]]|$)' regex >/dev/null; then
        dt_validate_node_inventory "OP-TEE" '(^|[[:space:]])linaro,optee-tz([[:space:]]|$)' "$dtvtr_result_dir"
        dt_validate_runtime_path "OP-TEE device" '/dev/tee*'
        return 0
    fi

    for dtvtr_tee in /dev/tee*; do
        [ -e "$dtvtr_tee" ] || continue
        test_result_record "PASS" "TEE device runtime evidence is present: $dtvtr_tee"
        test_result_record "SKIP" "OP-TEE is not declared in the runtime device tree, Qualcomm TEE flow is likely"
        return 0
    done

    test_result_record "SKIP" "OP-TEE is not declared and no TEE device runtime evidence is exposed"
}

###############################################################################
# dt_validate_node_inventory <label> <compatible-regex> <result-dir>
# Records enabled matching DT nodes without assuming a platform-device binding.
###############################################################################
dt_validate_node_inventory() {
    dtvni_label="$1"
    dtvni_regex="$2"
    dtvni_result_dir="$3"
    dtvni_node_file="$dtvni_result_dir/${dtvni_label}_nodes.log"
    dtvni_count=0

    [ -n "$dtvni_label" ] && [ -n "$dtvni_regex" ] && [ -n "$dtvni_result_dir" ] || return 3
    : >"$dtvni_node_file"

    if ! dt_list_compatible_nodes "$dtvni_regex" regex >"$dtvni_node_file"; then
        test_result_record "SKIP" "$dtvni_label capability is not enabled in the runtime device tree"
        return 0
    fi

    while IFS= read -r dtvni_node_dir; do
        [ -n "$dtvni_node_dir" ] || continue
        dtvni_count=$((dtvni_count + 1))
        dtvni_compatible=$(dt_property_text "$dtvni_node_dir" compatible 2>/dev/null || printf '%s\n' unknown)
        log_info "[$dtvni_label-DT] node=$dtvni_node_dir compatible=$dtvni_compatible"
        test_result_record "PASS" "$dtvni_label capability is enabled: ${dtvni_node_dir##*/}"

        if dtvni_device_dir=$(find_platform_device_for_dt_node "$dtvni_node_dir"); then
            dtvni_device_name=$(basename "$dtvni_device_dir")
            if dtvni_driver_name=$(platform_device_driver_name "$dtvni_device_dir"); then
                test_result_record "PASS" "$dtvni_label platform device is bound: device=$dtvni_device_name driver=$dtvni_driver_name"
            else
                test_result_record "SKIP" "$dtvni_label platform device is not bound: $dtvni_device_name"
            fi
        else
            test_result_record "SKIP" "$dtvni_label capability has no platform-device representation: ${dtvni_node_dir##*/}"
        fi
    done <"$dtvni_node_file"

    log_info "$dtvni_label capability totals: discovered=$dtvni_count"
}

###############################################################################
# dt_validate_platform_capability <label> <compatible-regex> <result-dir>
# Records structural and platform-driver checks for enabled matching controllers.
###############################################################################
dt_validate_platform_capability() {
    dtvpc_label="$1"
    dtvpc_regex="$2"
    dtvpc_result_dir="$3"
    dtvpc_node_file="$dtvpc_result_dir/${dtvpc_label}_nodes.log"
    dtvpc_count=0

    [ -n "$dtvpc_label" ] && [ -n "$dtvpc_regex" ] && [ -n "$dtvpc_result_dir" ] || return 3
    : >"$dtvpc_node_file"

    if ! dt_list_compatible_nodes "$dtvpc_regex" regex >"$dtvpc_node_file"; then
        test_result_record "SKIP" "$dtvpc_label capability is not enabled in the runtime device tree"
        return 0
    fi

    while IFS= read -r dtvpc_node_dir; do
        [ -n "$dtvpc_node_dir" ] || continue
        dtvpc_count=$((dtvpc_count + 1))
        dtvpc_compatible=$(dt_property_text "$dtvpc_node_dir" compatible 2>/dev/null || printf '%s\n' unknown)
        log_info "[$dtvpc_label-DT] node=$dtvpc_node_dir compatible=$dtvpc_compatible"

        if dt_node_has_property "$dtvpc_node_dir" reg; then
            test_result_record "PASS" "$dtvpc_label controller exposes reg property: ${dtvpc_node_dir##*/}"
        else
            test_result_record "FAIL" "$dtvpc_label controller lacks reg property: ${dtvpc_node_dir##*/}"
        fi

        if ! dtvpc_device_dir=$(find_platform_device_for_dt_node "$dtvpc_node_dir"); then
            test_result_record "FAIL" "$dtvpc_label controller has no runtime platform device: ${dtvpc_node_dir##*/}"
            continue
        fi

        dtvpc_device_name=$(basename "$dtvpc_device_dir")
        if dtvpc_driver_name=$(platform_device_driver_name "$dtvpc_device_dir"); then
            test_result_record "PASS" "$dtvpc_label controller is bound: device=$dtvpc_device_name driver=$dtvpc_driver_name"
        else
            test_result_record "FAIL" "$dtvpc_label controller platform device is unbound: $dtvpc_device_name"
        fi
    done <"$dtvpc_node_file"

    log_info "$dtvpc_label capability totals: discovered=$dtvpc_count"
}

###############################################################################
# dt_validate_remoteproc_inventory <result-dir>
# Records enabled Qualcomm remoteproc DT nodes and exposed runtime instances.
###############################################################################
dt_validate_remoteproc_inventory() {
    dvri_result_dir="$1"
    dvri_node_file="$dvri_result_dir/remoteproc_nodes.log"
    dvri_runtime_file="$dvri_result_dir/remoteproc_runtime.log"
    dvri_node_count=0
    dvri_runtime_count=0

    [ -n "$dvri_result_dir" ] || return 3
    : >"$dvri_node_file"
    : >"$dvri_runtime_file"

    if ! dt_list_compatible_nodes 'qcom,.*(adsp|cdsp|gpdsp|mpss|wpss|remoteproc)' regex >"$dvri_node_file"; then
        test_result_record "SKIP" "No enabled Qualcomm remoteproc nodes were discovered"
        return 0
    fi

    while IFS= read -r dvri_node_dir; do
        [ -n "$dvri_node_dir" ] || continue
        dvri_node_count=$((dvri_node_count + 1))
        dvri_compatible=$(dt_property_text "$dvri_node_dir" compatible 2>/dev/null || printf '%s\n' unknown)
        log_info "[REMOTEPROC-DT] node=$dvri_node_dir compatible=$dvri_compatible"

        if dt_node_has_property "$dvri_node_dir" memory-region; then
            test_result_record "PASS" "Remoteproc node exposes memory-region: ${dvri_node_dir##*/}"
        else
            test_result_record "SKIP" "Remoteproc node does not expose an optional memory-region: ${dvri_node_dir##*/}"
        fi

        dvri_firmware=$(dt_property_text "$dvri_node_dir" firmware-name 2>/dev/null || true)
        if [ -n "$dvri_firmware" ]; then
            log_info "[REMOTEPROC-DT] firmware-name=$dvri_firmware"
            if find_image_firmware "$dvri_firmware" >/dev/null 2>&1; then
                test_result_record "PASS" "Remoteproc firmware is provisioned: $dvri_firmware"
            else
                test_result_record "SKIP" "Remoteproc firmware is not provisioned in the image: $dvri_firmware"
            fi
        else
            test_result_record "SKIP" "Remoteproc node does not expose an optional firmware-name: ${dvri_node_dir##*/}"
        fi
    done <"$dvri_node_file"

    if list_remoteproc_instances "$dvri_runtime_file"; then
        while IFS= read -r dvri_entry; do
            [ -n "$dvri_entry" ] || continue
            dvri_runtime_count=$((dvri_runtime_count + 1))
            log_info "[REMOTEPROC-RUNTIME] $dvri_entry"
        done <"$dvri_runtime_file"
        test_result_record "PASS" "Remoteproc runtime inventory is available: dt_nodes=$dvri_node_count runtime_instances=$dvri_runtime_count"
    else
        test_result_record "SKIP" "Remoteproc DT nodes are present but no runtime remoteproc instance is exposed"
    fi
}

###############################################################################
# dt_validate_runtime_hardware_capabilities <dt-root> <result-dir>
# Records baseline DT, controller binding, remoteproc, and kernel-health checks.
###############################################################################
dt_validate_runtime_hardware_capabilities() {
    dtrhc_root="$1"
    dtrhc_result_dir="$2"
    dtrhc_compatible=""
    dtrhc_model=""
    dtrhc_profile_id=""
    dtrhc_stdout_path=""
    dtrhc_stdout_target=""
    dtrhc_bootargs=""
    dtrhc_dt_cpu_count=0
    dtrhc_kernel_cpu_count=0
    dtrhc_memory_file="$dtrhc_result_dir/memory_nodes.log"
    dtrhc_reserved_file="$dtrhc_result_dir/reserved_memory_nodes.log"

    [ -d "$dtrhc_root" ] && [ -n "$dtrhc_result_dir" ] || return 3
    mkdir -p "$dtrhc_result_dir" || return 1
    : >"$dtrhc_result_dir/dt_area_summary.tsv"
    dt_build_runtime_indexes "$dtrhc_root" "$dtrhc_result_dir" || return 1

    dtrhc_compatible=$(dt_property_text "$dtrhc_root" compatible 2>/dev/null || true)
    dtrhc_model=$(dt_property_text "$dtrhc_root" model 2>/dev/null || true)
    log_info "Runtime device-tree root: $dtrhc_root"

    if dt_hw_capability_area_enabled "health"; then
        scan_dmesg_errors \
            "$dtrhc_result_dir" \
            'of|device.tree|devicetree|qcom.*(smmu|pcie|ufs|sdhci|dwc3|usb|ethqos|dpu|mdss)|pmic.gl|ucsi|thermal|tsens|rpmh|regulator|power.domain' \
            '-517|EPROBE_DEFER|deferred probe|dummy regulator|supply [^ ]+ not found' || true
        log_info "Captured DT and controller kernel-health snapshot"
    fi

    if dt_hw_capability_area_enabled "identity"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Identity"
    if [ -z "$dtrhc_compatible" ]; then
        test_result_record "FAIL" "Runtime device tree does not expose a readable compatible property"
    else
        log_info "Runtime device-tree compatible: $dtrhc_compatible"
        test_result_record "PASS" "Runtime device tree exposes compatible identity"
        dtrhc_profile_id=$(dt_profile_id "$dtrhc_root" 2>/dev/null || true)
        if [ -n "$dtrhc_profile_id" ]; then
            log_info "Selected runtime DT profile: $dtrhc_profile_id"
            test_result_record "PASS" "Runtime device-tree profile was selected from the first compatible string"
        else
            test_result_record "SKIP" "Runtime device-tree profile could not be derived from compatible"
        fi
        case "$dtrhc_compatible" in
            *qcom,*|*qcom.*)
                test_result_record "PASS" "Runtime device tree identifies a Qualcomm platform"
                ;;
            *)
                test_result_record "SKIP" "Runtime device tree has no Qualcomm compatible string"
                ;;
        esac
    fi

    if dt_node_has_property "$dtrhc_root" '#address-cells' &&
       dt_node_has_property "$dtrhc_root" '#size-cells'; then
        test_result_record "PASS" "Runtime device tree exposes root address and size cell properties"
    else
        test_result_record "FAIL" "Runtime device tree lacks root address or size cell properties"
    fi

    if [ -n "$dtrhc_model" ]; then
        log_info "Runtime device-tree model: $dtrhc_model"
        test_result_record "PASS" "Runtime device tree exposes model information"
    else
        test_result_record "SKIP" "Runtime device tree does not expose an optional model property"
    fi
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "boot"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Boot handoff"
    if [ -d "$dtrhc_root/chosen" ]; then
        dtrhc_stdout_path=$(dt_property_text "$dtrhc_root/chosen" stdout-path 2>/dev/null || true)
        dtrhc_bootargs=$(dt_property_text "$dtrhc_root/chosen" bootargs 2>/dev/null || true)
        if [ -n "$dtrhc_stdout_path" ] || [ -n "$dtrhc_bootargs" ]; then
            log_info "Chosen node: stdout-path=${dtrhc_stdout_path:-unset} bootargs=${dtrhc_bootargs:-unset}"
            test_result_record "PASS" "Runtime device tree exposes chosen boot handoff data"

            if [ -n "$dtrhc_stdout_path" ]; then
                dtrhc_stdout_target=${dtrhc_stdout_path%%:*}
                case "$dtrhc_stdout_target" in
                    /*)
                        dtrhc_stdout_target="$dtrhc_root$dtrhc_stdout_target"
                        ;;
                    *)
                        if [ -r "$dtrhc_root/aliases/$dtrhc_stdout_target" ]; then
                            dtrhc_stdout_target=$(tr -d '\000' <"$dtrhc_root/aliases/$dtrhc_stdout_target" 2>/dev/null)
                            dtrhc_stdout_target="$dtrhc_root$dtrhc_stdout_target"
                        else
                            dtrhc_stdout_target=""
                        fi
                        ;;
                esac

                if [ -n "$dtrhc_stdout_target" ] && [ -d "$dtrhc_stdout_target" ]; then
                    test_result_record "PASS" "Chosen stdout-path resolves to a runtime DT node"
                else
                    test_result_record "FAIL" "Chosen stdout-path does not resolve to a runtime DT node"
                fi
            fi
        else
            test_result_record "SKIP" "Chosen node has no stdout-path or bootargs property"
        fi
    else
        test_result_record "SKIP" "Runtime device tree does not expose an optional chosen node"
    fi
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "cpu-memory"; then
        dt_summary_begin_area "$dtrhc_result_dir" "CPU and memory"
    dtrhc_dt_cpu_count=$(dt_count_enabled_cpu_nodes "$dtrhc_root" || true)
    dtrhc_kernel_cpu_count=$(dt_count_kernel_cpu_nodes)
    if [ "${dtrhc_dt_cpu_count:-0}" -le 0 ] 2>/dev/null; then
        test_result_record "FAIL" "Runtime device tree exposes no enabled CPU nodes"
    elif [ "${dtrhc_kernel_cpu_count:-0}" -le 0 ] 2>/dev/null; then
        test_result_record "FAIL" "Running kernel exposes no CPU directories"
    else
        log_info "CPU topology: dt_enabled=$dtrhc_dt_cpu_count kernel_exposed=$dtrhc_kernel_cpu_count"
        if [ "$dtrhc_dt_cpu_count" -lt "$dtrhc_kernel_cpu_count" ]; then
            test_result_record "FAIL" "Kernel exposes more CPUs than the runtime device tree describes"
        else
            test_result_record "PASS" "Runtime device-tree CPU topology covers all kernel CPUs"
        fi
    fi

    : >"$dtrhc_memory_file"
    if dt_list_enabled_memory_nodes "$dtrhc_root" >"$dtrhc_memory_file"; then
        while IFS= read -r dtrhc_memory_node; do
            [ -n "$dtrhc_memory_node" ] || continue
            if dt_node_has_property "$dtrhc_memory_node" reg; then
                test_result_record "PASS" "Memory node exposes reg property: ${dtrhc_memory_node##*/}"
            else
                test_result_record "FAIL" "Memory node lacks reg property: ${dtrhc_memory_node##*/}"
            fi
        done <"$dtrhc_memory_file"
    else
        test_result_record "FAIL" "Runtime device tree exposes no enabled memory node"
    fi

    : >"$dtrhc_reserved_file"
    if dt_list_enabled_reserved_memory_nodes "$dtrhc_root" >"$dtrhc_reserved_file"; then
        while IFS= read -r dtrhc_reserved_node; do
            [ -n "$dtrhc_reserved_node" ] || continue
            if dt_node_has_property "$dtrhc_reserved_node" reg ||
               dt_node_has_property "$dtrhc_reserved_node" size; then
                test_result_record "PASS" "Reserved-memory node has size or reg data: ${dtrhc_reserved_node##*/}"
            else
                test_result_record "FAIL" "Reserved-memory node lacks size and reg data: ${dtrhc_reserved_node##*/}"
            fi
        done <"$dtrhc_reserved_file"
    elif [ -d "$dtrhc_root/reserved-memory" ]; then
        test_result_record "SKIP" "Reserved-memory root has no enabled child nodes"
    else
        test_result_record "SKIP" "Runtime device tree does not expose optional reserved-memory nodes"
    fi
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "interrupts"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Interrupts"
    dt_validate_property_provider "$dtrhc_root" "NUMA" "numa-node-id" "$dtrhc_result_dir"

    if [ -r /proc/interrupts ]; then
        test_result_record "PASS" "Kernel interrupt table is readable"
    else
        test_result_record "FAIL" "Kernel interrupt table is not readable"
    fi

    dt_validate_property_provider "$dtrhc_root" "Interrupt controller" "interrupt-controller" "$dtrhc_result_dir"
    dt_validate_node_inventory "GIC" 'arm,.*gic' "$dtrhc_result_dir"
    dt_validate_node_inventory "PDC" 'qcom,.*pdc' "$dtrhc_result_dir"
    dt_validate_platform_capability "GPIO" 'qcom,.*(gpio|tlmm)' "$dtrhc_result_dir"
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "fabric"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Core SoC fabric"
    dt_validate_property_provider "$dtrhc_root" "Clock" "#clock-cells" "$dtrhc_result_dir"
    dt_validate_property_provider "$dtrhc_root" "Reset" "#reset-cells" "$dtrhc_result_dir"
    dt_validate_property_provider "$dtrhc_root" "Regulator" "regulator-name" "$dtrhc_result_dir"
    dt_validate_property_provider "$dtrhc_root" "Power domain" "#power-domain-cells" "$dtrhc_result_dir"
    dt_validate_property_provider "$dtrhc_root" "Mailbox" "#mbox-cells" "$dtrhc_result_dir"
    dt_validate_property_provider "$dtrhc_root" "Interconnect" "#interconnect-cells" "$dtrhc_result_dir"
    dt_validate_node_inventory "RPMh" 'qcom,.*rpmh' "$dtrhc_result_dir"
    dt_validate_platform_capability "LLCC" 'qcom,.*llcc' "$dtrhc_result_dir"
    dt_validate_platform_capability "SMMU" 'qcom,.*smmu-500' "$dtrhc_result_dir"
    dt_capture_power_runtime "$dtrhc_result_dir"
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "usb"; then
        dt_summary_begin_area "$dtrhc_result_dir" "USB"
    dt_validate_platform_capability "USB" 'qcom,.*(dwc3|usb)' "$dtrhc_result_dir"
    dt_validate_usb_host_runtime
    dt_validate_pmic_glink_ucsi "$dtrhc_result_dir"
    dt_validate_runtime_path "USB gadget controller" '/sys/class/udc/*'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "pcie"; then
        dt_summary_begin_area "$dtrhc_result_dir" "PCIe"
    dt_validate_platform_capability "PCIe" 'qcom,.*pcie' "$dtrhc_result_dir"
    dt_validate_runtime_path "PCIe endpoint" '/sys/bus/pci/devices/*'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "storage"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Storage"
    dt_validate_platform_capability "Storage" 'qcom,.*(ufs|sdhci|spi)' "$dtrhc_result_dir"
    dt_validate_node_inventory "SPI NOR" 'jedec,spi-nor' "$dtrhc_result_dir"
    dt_validate_runtime_path "NVMe controller" '/sys/class/nvme/nvme*'
    dt_validate_runtime_path "MTD storage" '/sys/class/mtd/mtd*'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "network"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Networking"
    dt_validate_platform_capability "Ethernet" 'qcom,.*(ethqos|emac)' "$dtrhc_result_dir"
    dt_validate_network_runtime "Network interface"
    dt_validate_node_inventory "WiFi" 'qcom,.*(wlan|wifi)' "$dtrhc_result_dir"
    dt_validate_node_inventory "Bluetooth" 'qcom,.*(bluetooth|wcn.*-bt)' "$dtrhc_result_dir"
    dt_validate_runtime_path "Bluetooth HCI" '/sys/class/bluetooth/hci*'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "multimedia"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Display and multimedia"
    dt_validate_platform_capability "Display" 'qcom,.*(dpu|mdss)' "$dtrhc_result_dir"
    dt_validate_platform_capability "GPU" 'qcom,.*(adreno|gpu)' "$dtrhc_result_dir"
    dt_validate_node_inventory "Audio" 'qcom,.*(audio|lpass)' "$dtrhc_result_dir"
    dt_validate_node_inventory "Camera" 'qcom,.*(camss|camera)' "$dtrhc_result_dir"
    dt_validate_runtime_path "DRM device" '/sys/class/drm/card*'
    dt_validate_runtime_path "ALSA card" '/sys/class/sound/card*'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "remoteproc"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Remote processors"
    dt_validate_remoteproc_inventory "$dtrhc_result_dir"
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "security"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Security and virtualization"
    dt_validate_tee_runtime "$dtrhc_result_dir"
    dt_validate_node_inventory "SCM" 'qcom,.*scm' "$dtrhc_result_dir"
    dt_validate_node_inventory "TPM" '.*tpm' "$dtrhc_result_dir"
    dt_validate_runtime_path "TPM device" '/dev/tpm*'
    dt_validate_node_inventory "KVM EL2" 'qcom,.*el2' "$dtrhc_result_dir"
    dt_validate_runtime_path "KVM device" '/dev/kvm'
        dt_summary_end_area
    fi

    if dt_hw_capability_area_enabled "health"; then
        dt_summary_begin_area "$dtrhc_result_dir" "Kernel health"
    dt_validate_thermal_runtime "$dtrhc_root" "$dtrhc_result_dir"
    if [ -s "$dtrhc_result_dir/dmesg_errors.log" ]; then
        test_result_record "FAIL" "Relevant DT or hardware-controller errors were found in the captured kernel log"
    else
        test_result_record "PASS" "No relevant DT or hardware-controller errors were found in the captured kernel log"
    fi
        dt_summary_end_area
    fi

    dt_summary_print "$dtrhc_result_dir"

    return 0
}

###############################################################################
# list_remoteproc_instances [outfile]
# Prints or appends '<path>|<name>|<firmware>|<state>' for every runtime
# remoteproc. Returns 0 if one or more instances exist, otherwise 1.
###############################################################################
list_remoteproc_instances() {
    outfile="$1"
    found=0
    for remoteproc_path in /sys/class/remoteproc/remoteproc*; do
        [ -d "$remoteproc_path" ] || continue
        remoteproc_name=""
        remoteproc_firmware=""
        remoteproc_state="unknown"
        [ -r "$remoteproc_path/name" ] && IFS= read -r remoteproc_name <"$remoteproc_path/name"
        [ -r "$remoteproc_path/firmware" ] && IFS= read -r remoteproc_firmware <"$remoteproc_path/firmware"
        [ -r "$remoteproc_path/state" ] && IFS= read -r remoteproc_state <"$remoteproc_path/state"
        if [ -n "$outfile" ]; then
            printf '%s|%s|%s|%s\n' "$remoteproc_path" "$remoteproc_name" "$remoteproc_firmware" "$remoteproc_state" >>"$outfile"
        else
            printf '%s|%s|%s|%s\n' "$remoteproc_path" "$remoteproc_name" "$remoteproc_firmware" "$remoteproc_state"
        fi
        found=1
    done
    [ "$found" -eq 1 ]
}

# remoteproc_running_count <list-file>
# Print how many list_remoteproc_instances rows are in the running or
# attached state.
remoteproc_running_count() {
    awk -F '|' '$4 == "running" || $4 == "attached" { n++ } END { print n + 0 }' "$1"
}

# remoteproc_state_changes <list-before> <list-after>
# Compare two list_remoteproc_instances files, keyed by sysfs path, and
# print on one line, space separated, "<name>=<before>-><after>" for every
# instance whose state changed, "<name>=<none>-><state>" for one that was
# registered and "<name>=<state>-><gone>" for one that was removed, for
# example "cdsp=offline->running". Prints "none" and returns 1 when nothing
# changed. Read-only.
remoteproc_state_changes() {
    awk -F '|' '
        function rname(path, name) {
            if (name == "") { name = path; sub(".*/", "", name) }
            return name
        }
        FILENAME == ARGV[1] { st[$1] = $4; nm[$1] = $2; next }
        {
            seen[$1] = 1
            if (!($1 in st)) { o = o sep rname($1, $2) "=<none>->" $4; sep = " " }
            else if (st[$1] != $4) { o = o sep rname($1, $2) "=" st[$1] "->" $4; sep = " " }
        }
        END {
            for (p in st) if (!(p in seen)) { o = o sep rname(p, nm[p]) "=" st[p] "-><gone>"; sep = " " }
            print (o == "" ? "none" : o)
            exit (o == "" ? 1 : 0)
        }' "$1" "$2"
}

###############################################################################
# find_image_firmware <firmware-name>
# Prints the first matching image-provided firmware path under custom, update,
# running-kernel or standard roots, accepting uncompressed, .xz, and .zst files.
# Returns 0 on a match, 1 when no asset is exposed, and 3 when no name is
# supplied.
###############################################################################
find_image_firmware() {
    firmware_name="$1"
    firmware_release=$(uname -r 2>/dev/null || true)
    [ -n "$firmware_name" ] || return 3

    firmware_custom_root=""
    if [ -r /sys/module/firmware_class/parameters/path ]; then
        IFS= read -r firmware_custom_root </sys/module/firmware_class/parameters/path || true
    fi
    for firmware_root in \
        "$firmware_custom_root" \
        "/lib/firmware/updates/$firmware_release" \
        "/usr/lib/firmware/updates/$firmware_release" \
        /lib/firmware/updates \
        /usr/lib/firmware/updates \
        "/lib/firmware/$firmware_release" \
        "/usr/lib/firmware/$firmware_release" \
        /lib/firmware \
        /usr/lib/firmware; do
        [ -n "$firmware_release" ] || {
            case "$firmware_root" in
                /lib/firmware/|/usr/lib/firmware/)
                    continue
                    ;;
            esac
        }
        [ -d "$firmware_root" ] || continue
        for firmware_path in \
            "$firmware_root/$firmware_name" \
            "$firmware_root/$firmware_name.xz" \
            "$firmware_root/$firmware_name.zst"; do
            if [ -f "$firmware_path" ]; then
                printf '%s\n' "$firmware_path"
                return 0
            fi
        done
    done
    return 1
}

###############################################################################
# firmware_read_head <firmware-path> <bytes> <output-file>
# Copies the first <bytes> bytes of an image firmware file to <output-file>,
# decompressing .xz and .zst files as the firmware loader does, and prints the
# full uncompressed size in bytes. Returns 0 on success, 1 when the file
# cannot be read, 2 when the needed decompressor is missing and 3 for invalid
# arguments.
###############################################################################
firmware_read_head() {
    [ -n "$1" ] && [ -n "$3" ] || return 3
    case "$2" in
        ''|*[!0-9]*|0) return 3 ;;
    esac
    [ -r "$1" ] || return 1
    case "$1" in
        *.xz) frh_tool=xz ;;
        *.zst) frh_tool=zstd ;;
        *) frh_tool="" ;;
    esac
    if [ -z "$frh_tool" ]; then
        head -c "$2" "$1" >"$3" 2>/dev/null || return 1
        frh_size=$(wc -c <"$1" | tr -d ' ')
    else
        command -v "$frh_tool" >/dev/null 2>&1 || return 2
        "$frh_tool" -dc "$1" 2>/dev/null | head -c "$2" >"$3"
        frh_size=$("$frh_tool" -dc "$1" 2>/dev/null | wc -c | tr -d ' ')
    fi
    [ -s "$3" ] && [ -n "$frh_size" ] || return 1
    printf '%s\n' "$frh_size"
}

###############################################################################
# elf32_program_headers <file-head> <full-size> <output-file>
# Validates an ELF32 header the way the Qualcomm MDT loader does
# (mdt_header_valid(): ELF magic, 32-byte program headers, and program and
# section header tables inside the full file) and writes one line per program
# header: "<index> <type> <offset> <vaddr> <paddr> <filesz> <memsz> <flags>",
# decimal, little-endian as the loader reads them. <file-head> holds the first
# bytes of the file and <full-size> is its whole length. Returns 0 on success,
# 1 when <file-head> is too short to hold the program header table, 2 for a
# header the loader rejects and 3 for invalid arguments.
###############################################################################
elf32_program_headers() {
    [ -r "$1" ] && [ -n "$3" ] || return 3
    case "$2" in
        ''|*[!0-9]*) return 3 ;;
    esac
    eph_have=$(wc -c <"$1" | tr -d ' ')
    [ "$2" -ge 52 ] && [ "$eph_have" -ge 52 ] || return 2
    od -An -v -tu1 "$1" | awk -v full="$2" -v have="$eph_have" '
        function u(o, n,   i, v) {
            v = 0
            for (i = n - 1; i >= 0; i--) v = v * 256 + b[o + i + 1]
            return v
        }
        { for (i = 1; i <= NF; i++) b[++k] = $i }
        END {
            if (b[1] != 127 || b[2] != 69 || b[3] != 76 || b[4] != 70) exit 2
            phoff = u(28, 4); shoff = u(32, 4)
            phentsize = u(42, 2); phnum = u(44, 2)
            shentsize = u(46, 2); shnum = u(48, 2)
            if (phentsize != 32 || phoff + phnum * 32 > full) exit 2
            if ((shentsize || shnum) && (shentsize != 40 || shoff + shnum * 40 > full)) exit 2
            if (phoff + phnum * 32 > have) exit 1
            for (p = 0; p < phnum; p++) {
                o = phoff + p * 32
                printf "%d %.0f %.0f %.0f %.0f %.0f %.0f %.0f\n", p, u(o, 4), u(o + 4, 4),
                    u(o + 8, 4), u(o + 12, 4), u(o + 16, 4), u(o + 20, 4), u(o + 24, 4)
            }
        }
    ' >"$3"
}

###############################################################################
# qcom_mdt_layout <program-headers> <file-size> <carveout-start> <carveout-size>
# Applies the placement rules of qcom_mdt_load_no_init() to program headers
# written by elf32_program_headers and prints the result:
#   relocatable 0|1        any loadable segment has QCOM_MDT_RELOCATABLE
#   min <addr>             lowest loadable p_paddr
#   max <addr>             end of the highest loadable segment, 4 KiB aligned
#   reloc_base <addr>      min for relocatable images, else the carveout start
#   hash_segment <index>   first segment after the ELF header with the hash
#                          type, or "none"
#   first_type <type>      p_type of program header 0
#   split 0|1              segment data lies beyond the file, so the loader
#                          reads .bNN files
#   segment <index> <paddr> <memsz> <filesz> <load-address> ok|outside|filesz
# A segment is loadable when it is PT_LOAD, not the hash segment and has a
# nonzero p_memsz. Its load address is the carveout start plus the offset of
# p_paddr from reloc_base. "outside" means the segment does not fit in the
# carveout and "filesz" that p_filesz exceeds p_memsz; the kernel refuses to
# load both. All values are decimal. Returns 0 when every loadable segment can
# be loaded, 1 when one cannot, 2 when there is no loadable segment and 3 for
# invalid arguments.
###############################################################################
qcom_mdt_layout() {
    [ -r "$1" ] || return 3
    case "$2$3$4" in
        ''|*[!0-9]*) return 3 ;;
    esac
    awk -v fsize="$2" -v cstart="$3" -v csize="$4" '
        function mdt_type(f) { return int(f / 16777216) % 8 }
        {
            n++
            idx[n] = $1; type[n] = $2; off[n] = $3; paddr[n] = $5
            filesz[n] = $6; memsz[n] = $7; flags[n] = $8
        }
        END {
            reloc = 0; min = -1; max = 0; hash = "none"; is_split = 0; loadable = 0
            for (i = 1; i <= n; i++) {
                if (idx[i] > 0 && hash == "none" && mdt_type(flags[i]) == 2) hash = idx[i]
                if (filesz[i] > 0 && (off[i] > fsize || off[i] + filesz[i] > fsize)) is_split = 1
                load[i] = type[i] == 1 && mdt_type(flags[i]) != 2 && memsz[i] > 0
                if (!load[i]) continue
                loadable++
                if (int(flags[i] / 134217728) % 2) reloc = 1
                if (min < 0 || paddr[i] < min) min = paddr[i]
                top = paddr[i] + memsz[i]
                top = int((top + 4095) / 4096) * 4096
                if (top > max) max = top
            }
            if (!loadable) exit 2
            base = reloc ? min : cstart
            printf "relocatable %d\nmin %.0f\nmax %.0f\nreloc_base %.0f\n", reloc, min, max, base
            printf "hash_segment %s\nfirst_type %.0f\nsplit %d\n", hash, n ? type[1] : -1, is_split
            bad = 0
            for (i = 1; i <= n; i++) {
                if (!load[i]) continue
                o = paddr[i] - base
                verdict = "ok"
                if (o < 0 || o + memsz[i] > csize) verdict = "outside"
                else if (filesz[i] > memsz[i]) verdict = "filesz"
                if (verdict != "ok") bad = 1
                printf "segment %d %.0f %.0f %.0f %.0f %s\n", idx[i], paddr[i], memsz[i], filesz[i], cstart + o, verdict
            }
            exit bad
        }
    ' "$1"
}

###############################################################################
# smp2p_runtime_devices
# Prints bound platform-device names owned by the qcom_smp2p driver. Returns 0
# if at least one device is bound, otherwise 1.
###############################################################################
smp2p_runtime_devices() {
    driver_dir="/sys/bus/platform/drivers/qcom_smp2p"
    [ -d "$driver_dir" ] || return 1
    found=0
    for device_link in "$driver_dir"/*; do
        [ -e "$device_link" ] || continue
        case "$(basename "$device_link")" in
            bind|unbind|uevent|module)
                continue
                ;;
        esac
        basename "$(readlink -f "$device_link")"
        found=1
    done
    [ "$found" -eq 1 ]
}

###############################################################################
# smp2p_tracepoints_available
# Prints available upstream SMP2P tracepoint names from tracefs. Returns 0 if
# at least one event is exposed, otherwise 1. It only inspects tracefs and
# never enables tracing or changes the tracing buffer.
###############################################################################
smp2p_tracepoints_available() {
    trace_root=""
    trace_system=""
    # trace-smp2p.h names the trace system qcom_smp2p.
    for candidate in /sys/kernel/tracing /sys/kernel/debug/tracing; do
        for trace_system in qcom_smp2p smp2p; do
            if [ -d "$candidate/events/$trace_system" ]; then
                trace_root="$candidate"
                break 2
            fi
        done
    done
    [ -n "$trace_root" ] || return 1

    found=0
    for tracepoint in smp2p_negotiate smp2p_ssr_ack smp2p_notify_in smp2p_update_bits; do
        if [ -d "$trace_root/events/$trace_system/$tracepoint" ]; then
            printf '%s\n' "$tracepoint"
            found=1
        fi
    done
    [ "$found" -eq 1 ]
}

###############################################################################
# tracefs_root
# Prints the tracefs mount point that has an events directory, preferring
# /sys/kernel/tracing over the debugfs alias. When /sys/kernel/tracing exists
# but tracefs is not mounted there, mounts it. Returns 1 when tracefs is
# unavailable.
###############################################################################
tracefs_root() {
    for tfr_candidate in /sys/kernel/tracing /sys/kernel/debug/tracing; do
        if [ -d "$tfr_candidate/events" ]; then
            printf '%s\n' "$tfr_candidate"
            return 0
        fi
    done
    [ -d /sys/kernel/tracing ] || return 1
    mount -t tracefs nodev /sys/kernel/tracing 2>/dev/null || return 1
    [ -d /sys/kernel/tracing/events ] || return 1
    printf '%s\n' /sys/kernel/tracing
}

###############################################################################
# tracefs_instance_create <name>
# Creates a private trace instance with its own ring buffer and event
# switches, so a test records events without touching the global trace buffer
# or another tool's instance. Prints the instance directory. Returns 1 when
# tracefs has no instances directory, the name is taken or mkdir fails, and 3
# when the name is omitted.
###############################################################################
tracefs_instance_create() {
    [ -n "${1:-}" ] || return 3
    tic_root=$(tracefs_root) || return 1
    [ -d "$tic_root/instances" ] || return 1
    [ ! -e "$tic_root/instances/$1" ] || return 1
    mkdir "$tic_root/instances/$1" 2>/dev/null || return 1
    printf '%s\n' "$tic_root/instances/$1"
}

###############################################################################
# tracefs_instance_enable_events <instance-dir> <system/event>...
# Enables each event in the instance. On failure prints the first event that
# is missing or cannot be enabled and returns 1.
###############################################################################
tracefs_instance_enable_events() {
    ties_dir=$1
    shift
    for ties_event in "$@"; do
        if [ ! -w "$ties_dir/events/$ties_event/enable" ] ||
            ! printf '1\n' >"$ties_dir/events/$ties_event/enable" 2>/dev/null; then
            printf '%s\n' "$ties_event"
            return 1
        fi
    done
    return 0
}

###############################################################################
# tracefs_instance_remove <instance-dir>
# Stops tracing, disables every event of the instance and removes it. Returns
# 0 when the instance is gone, 1 when it remains.
###############################################################################
tracefs_instance_remove() {
    [ -d "${1:-}" ] || return 0
    printf '0\n' >"$1/tracing_on" 2>/dev/null || true
    printf '0\n' >"$1/events/enable" 2>/dev/null || true
    rmdir "$1" 2>/dev/null || [ ! -d "$1" ]
}

###############################################################################
# tracefs_instance_overruns <instance-dir>
# Prints the number of events the instance's per-CPU ring buffers dropped.
# Returns 1 when no per-CPU stats are readable.
###############################################################################
tracefs_instance_overruns() {
    tio_found=1
    tio_total=0
    for tio_stats in "$1"/per_cpu/cpu*/stats; do
        [ -r "$tio_stats" ] || continue
        tio_found=0
        tio_n=$(awk '$1 == "overrun:" { print $2; exit }' "$tio_stats")
        tio_total=$((tio_total + ${tio_n:-0}))
    done
    [ "$tio_found" -eq 0 ] || return 1
    printf '%s\n' "$tio_total"
}

###############################################################################
# qcom_scm_device
# Prints the device directory bound to the qcom_scm platform driver. Returns 1
# when no device is bound.
###############################################################################
qcom_scm_device() {
    for qsd_link in /sys/bus/platform/drivers/qcom_scm/*; do
        [ -L "$qsd_link" ] || continue
        [ -e "$qsd_link/of_node" ] || continue
        readlink -f "$qsd_link"
        return 0
    done
    return 1
}

###############################################################################
# qcom_scm_trace_calls <trace-file>
# Summarizes the qcom_scm tracepoints in a text trace, one record per line:
#   CALL <cpu> <smc_id> <owner> <svc>:<cmd> <ret> <status> <fast|std>
#     a completed call (scm_smc_done): ret is the kernel's call result and
#     status the firmware's result register (res_to_callee), 0 or its hex
#     value; fast is an atomic call, which does not take qcom_scm_lock
#   PENDING <smc_id> <owner> <svc>:<cmd>
#     a request (scm_smc_request) whose task logged no later scm_smc_done for
#     that smc_id
#   UNRESUMED <smc_call_ctx>
#     a scm_waitq_sleep with no later scm_waitq_resume for its call context
#   WAITQ <sleeps> <resumes> <resume-requests> <get-wq-ctx-requests>
#   OVERLAP <max-in-flight> <overlapped> <first-seconds|->
#           <owner/svc:cmd,...|-> <std-overlapped> <std-max-in-flight>
#     concurrency with an atomic call among the calls in flight: the most
#     calls in flight at once, the number of calls that started while another
#     was in flight, and when the first one started with the calls then in
#     flight (owner in decimal: 2 SIP, 48 QSEECOM, 50 QTEE); every caller
#     counts, so a QTEE invocation (qcom_scm_qtee_invoke_smc(), owner 50,
#     svc 0x06) overlaps an atomic call like a QSEECOM call (owner 48) does;
#     then the standard calls that started while only standard calls
#     were in flight, and the most of them at once. qcom_scm_lock serializes
#     standard calls, but scm_smc_done is traced after the unlock, so the next
#     caller's request can come first: standard-only overlap is the lock
#     handoff, not concurrent calls
#   OPPORTUNITY <atomic-requests> <span-seconds> <busy-seconds>
#     the atomic requests made between the first standard request and the
#     last standard done, the length of that span and the time in it with a
#     standard call in flight; atomic calls landing at random in the span
#     would overlap atomic-requests * busy / span times
# The smc_id is the SMCCC function ID: bit 31 set for a fast call, owner in
# bits 29:24, the Qualcomm service in bits 15:8 and the command in bits 7:0;
# svc and cmd are printed as two hex digits. A call is in flight from its
# first scm_smc_request to the scm_smc_done that the same task logs for the
# same smc_id (qcom_scm-smc.c traces both in __scm_smc_call() context), so a
# request repeated for EBUSY is the same call. A request whose smc_id is 1
# (QCOM_SCM_INTERRUPTED) resumes an interrupted call, and two waitqueue
# service 0x24 requests are continuations without a done record of their own:
# WAITQ_RESUME (cmd 0x02) resumes a call that slept, and WAITQ_GET_WQ_CTX
# (cmd 0x03) is sent from the "qcom-scm" interrupt thread. None of them is a
# new call. WAITQ_GET_INFO (cmd 0x04), which qcom_scm makes at probe, is an
# ordinary atomic call and is counted like any other. Returns 1 when the file
# is unreadable.
###############################################################################
qcom_scm_trace_calls() {
    [ -r "${1:-}" ] || return 1
    awk '
        function hex(s,    i, d, v) {
            s = tolower(s)
            sub(/^0x/, "", s)
            v = 0
            for (i = 1; i <= length(s); i++) {
                d = index("0123456789abcdef", substr(s, i, 1)) - 1
                if (d < 0)
                    return -1
                v = v * 16 + d
            }
            return v
        }
        function field(name,    m) {
            if (!match($0, name "[-0-9a-fA-Fx]+"))
                return ""
            m = substr($0, RSTART + length(name), RLENGTH - length(name))
            return m
        }
        function fn(id,    v) {
            v = hex(id)
            return sprintf("%d %02x:%02x", int(v / 16777216) % 64, int(v / 256) % 256, v % 256)
        }
        function ownsvccmd(id,    v) {
            v = hex(id)
            return sprintf("%d/%02x:%02x", int(v / 16777216) % 64, int(v / 256) % 256, v % 256)
        }
        {
            # ftrace pads the CPU to three digits; strip the zeros as text,
            # busybox awk reads "010" + 0 as octal.
            cpu = ""
            if (match($0, /\[[0-9]+\]/)) {
                cpu = substr($0, RSTART + 1, RLENGTH - 2)
                sub(/^0+/, "", cpu)
                if (cpu == "")
                    cpu = "0"
            }
            # "<comm>-<pid> [cpu]": the task that issued the call.
            task = "-"
            if (match($0, /-[0-9]+ +\[[0-9]+\]/)) {
                task = substr($0, RSTART + 1, RLENGTH - 1)
                sub(/ .*/, "", task)
            }
            ts = "-"
            if (match($0, / [0-9]+\.[0-9]+: /))
                ts = substr($0, RSTART + 1, RLENGTH - 3)
        }
        / scm_smc_request: / {
            id = field("smc_id:")
            if (id == "")
                next
            v = hex(id)
            if (v == 1)
                next
            # WAITQ_RESUME and WAITQ_GET_WQ_CTX continue a parked call;
            # WAITQ_GET_INFO (cmd 0x04) is a call of its own.
            if (int(v / 256) % 256 == 36 && v % 256 == 2) {
                wq_resume_req++
                next
            }
            if (int(v / 256) % 256 == 36 && v % 256 == 3) {
                wq_ctx_req++
                next
            }
            k = task SUBSEP id
            if (k in open)
                next
            open[k] = id
            inflight++
            if (v >= 2147483648) {
                fast_open++
                fast_req[++fast_reqs] = ts + 0
            } else {
                if (std_open == 0)
                    std_from = ts + 0
                if (std_first == "")
                    std_first = ts + 0
                std_open++
            }
            if (fast_open == 0) {
                if (inflight >= 2) {
                    std_overlapped++
                    if (inflight > std_max)
                        std_max = inflight
                }
                next
            }
            if (inflight > max_inflight)
                max_inflight = inflight
            if (inflight >= 2) {
                overlapped++
                if (first_ts == "") {
                    first_ts = ts
                    first_set = ""
                    for (o in open) {
                        sep = (first_set == "") ? "" : ","
                        first_set = first_set sep ownsvccmd(open[o])
                    }
                }
            }
            next
        }
        / scm_smc_done: / {
            id = field("smc_id:")
            if (id == "")
                next
            k = task SUBSEP id
            if (k in open) {
                delete open[k]
                inflight--
                if (hex(id) >= 2147483648)
                    fast_open--
                else {
                    std_open--
                    if (std_open == 0) {
                        std_busy += ts - std_from
                        std_last = ts + 0
                    }
                }
            }
            st = tolower(field("res_to_callee:"))
            rest = st
            sub(/^0x0*/, "", rest)
            if (rest == "")
                st = "0"
            printf "CALL %s %s %s %d %s %s\n", cpu, id, fn(id), field("ret:"), st, (hex(id) >= 2147483648 ? "fast" : "std")
            next
        }
        / scm_waitq_sleep: / {
            sleeps++
            sleep_at[field("smc_call_ctx:")] = NR
            next
        }
        / scm_waitq_resume: / {
            resumes++
            resume_at[field("smc_call_ctx:")] = NR
            next
        }
        END {
            for (k in open)
                printf "PENDING %s %s\n", open[k], fn(open[k])
            for (c in sleep_at)
                if (!(c in resume_at) || resume_at[c] < sleep_at[c])
                    printf "UNRESUMED %s\n", c
            printf "WAITQ %d %d %d %d\n", sleeps, resumes, wq_resume_req, wq_ctx_req
            printf "OVERLAP %d %d %s %s %d %d\n", max_inflight, overlapped, (first_ts == "" ? "-" : first_ts), (first_set == "" ? "-" : first_set), std_overlapped, std_max
            in_span = 0
            if (std_last != "")
                for (i = 1; i <= fast_reqs; i++)
                    if (fast_req[i] >= std_first && fast_req[i] <= std_last)
                        in_span++
            printf "OPPORTUNITY %d %.6f %.6f\n", in_span, (std_last == "" ? 0 : std_last - std_first), std_busy
        }
    ' "$1"
}

###############################################################################
# qcom_scm_download_mode_rewrite
# Writes the current qcom_scm download_mode back unchanged. The driver then
# reprograms the boot firmware's download mode through SCM calls, so this is a
# userspace trigger for SCM calls that leaves the crash dump policy as it was.
# Prints the mode. Returns 1 when the parameter is missing, unreadable or
# rejects the write, and 2 when it reads back changed.
###############################################################################
qcom_scm_download_mode_rewrite() {
    qsdr_param="${QCOM_SCM_PARAM_DIR:-/sys/module/qcom_scm/parameters}/download_mode"
    qsdr_mode=$(cat "$qsdr_param" 2>/dev/null) || return 1
    case "$qsdr_mode" in
        ''|unknown*) return 1 ;;
    esac
    printf '%s\n' "$qsdr_mode" >"$qsdr_param" 2>/dev/null || return 1
    [ "$(cat "$qsdr_param" 2>/dev/null)" = "$qsdr_mode" ] || return 2
    printf '%s\n' "$qsdr_mode"
}

###############################################################################
# qcom_scm_download_mode_calls <scm-dt-node>
# Prints, one "svc:cmd" per line in two-digit hex, the SCM calls every
# download_mode write makes in qcom_scm_set_download_mode(): an IO read and an
# IO write of the TCSR register that qcom,dload-mode names, otherwise the
# availability query for the boot service's set-download-mode call.
###############################################################################
qcom_scm_download_mode_calls() {
    if [ -e "${1:-}/qcom,dload-mode" ]; then
        printf '05:01\n05:02\n'
    else
        printf '06:01\n'
    fi
}

###############################################################################
# qcom_scm_log_errors <kernel-log> <output-file>
# Saves the qcom_scm, QSEECOM and uefisecapp error lines of <kernel-log>, such
# as probe failures, failed or unavailable download mode setting and call
# timeouts, to <output-file>. A uefisecapp client whose probe fails with -16
# lost the efivars registration to another provider (EFI runtime services or
# the other TrustZone uefisecapp), which still serves EFI variables; those
# lines go to <output-file>.efivars-busy instead. Returns 0 when it found an
# error and 1 otherwise.
###############################################################################
qcom_scm_log_errors() {
    grep -iE 'qcom_scm|qcom-scm|qseecom|qcuefi|uefisecapp' "$1" 2>/dev/null |
        grep -iE 'fail|error|err:|unable|invalid|timeout|no available mechanism' >"$2.all" || true
    grep -iE 'uefisecapp.*failed with error -16' "$2.all" >"$2.efivars-busy" || true
    grep -viE 'uefisecapp.*failed with error -16' "$2.all" >"$2" || true
    rm -f "$2.all"
    [ -s "$2" ]
}

###############################################################################
# qcom_uefisecapp_efivar [qtee]
# Prints an EFI variable file whose reads go to the TrustZone uefisecapp, for
# SCM calls on the uefisecapp path. Without an argument only the QSEECOM
# client counts; with "qtee" the QTEE client qcom-tee-uefisecapp counts too,
# whose reads are QTEE object invocations (qcom_scm_qtee_invoke_smc(), owner
# TRUSTED_OS 50, svc 0x06). The variable is not read here, so a failing read
# stays visible to the caller. Returns:
#   0  qcom_qseecom_uefisecapp is bound, the variable path is printed
#   1  no uefisecapp client serves efivarfs and none is waiting for it (no
#      client device or no driver); without "qtee" also when the QTEE client
#      qcom-tee-uefisecapp serves efivarfs
#   2  a uefisecapp client is bound but efivarfs lists no variable
#   3  a TrustZone uefisecapp client device exists, qcom_qseecom.uefisecapp.N
#      on the auxiliary bus or the QTEE service qtee-svc-<UEFISECAPP_UUID> on
#      the tee bus, and its driver is registered but bound neither: the probe
#      failed, normally efivars_register() -EBUSY (-16) because the EFI runtime
#      services registered efivars first, so efivarfs is served by them
#   4  with "qtee": qcom-tee-uefisecapp is bound, the variable path is printed
###############################################################################
qcom_uefisecapp_efivar() {
    qve_found=1
    # Bound devices are links with a subsystem; the module link has none.
    for qve_link in /sys/bus/auxiliary/drivers/qcom_qseecom_uefisecapp/*; do
        if [ -L "$qve_link" ] && [ -e "$qve_link/subsystem" ]; then
            qve_found=0
            break
        fi
    done
    if [ "$qve_found" -ne 0 ]; then
        # qcom_qseecom names its client KBUILD_MODNAME.uefisecapp.<id>;
        # qcomtee names its service qtee-svc-%pUb of the uefisecapp UUID.
        qve_rc=1
        for qve_dev in /sys/bus/auxiliary/devices/qcom_qseecom.uefisecapp.* \
            /sys/bus/tee/devices/qtee-svc-01f95dcd-2d7e-58be-a143-8132a172db7d; do
            [ -e "$qve_dev" ] || continue
            if [ -e "$qve_dev/driver" ]; then
                # Only the QTEE client can be bound here; it owns efivarfs,
                # not the EFI runtime services.
                [ "${1:-}" = qtee ] || return 1
                qve_found=4
                break
            fi
            case "$qve_dev" in
                /sys/bus/auxiliary/*) qve_drv=/sys/bus/auxiliary/drivers/qcom_qseecom_uefisecapp ;;
                *) qve_drv=/sys/bus/tee/drivers/qcom-tee-uefisecapp ;;
            esac
            [ ! -d "$qve_drv" ] || qve_rc=3
        done
        [ "$qve_found" -eq 4 ] || return "$qve_rc"
    fi
    for qve_var in /sys/firmware/efi/efivars/*; do
        [ -f "$qve_var" ] || continue
        printf '%s\n' "$qve_var"
        return "$qve_found"
    done
    return 2
}

###############################################################################
# qcom_qtee_bound
# Returns 0 when the qcomtee driver is bound to the "qcomtee" platform device
# that qcom_scm registers once QTEE answers its smcinvoke probe call
# (qcom_scm_qtee_init()), so QTEE object invocations from the tee device are
# SCM calls made through qcom_scm_qtee_invoke_smc() and
# qcom_scm_qtee_callback_response() (owner TRUSTED_OS 50, svc 0x06).
###############################################################################
qcom_qtee_bound() {
    [ -e /sys/bus/platform/drivers/qcomtee/qcomtee ]
}

# remoteproc_for_dt_node <dt-node-dir>
# Prints the /sys/class/remoteproc entry registered by the device that was
# probed from <dt-node-dir>. Returns 1 when no remote processor belongs to
# the node and 3 when the argument is omitted.
remoteproc_for_dt_node() {
    [ -n "${1:-}" ] || return 3
    rfdn_want=$(readlink -f "$1" 2>/dev/null) || return 1
    for rfdn_path in /sys/class/remoteproc/remoteproc*; do
        [ -e "$rfdn_path/device/of_node" ] || continue
        rfdn_node=$(readlink -f "$rfdn_path/device/of_node" 2>/dev/null) || continue
        [ "$rfdn_node" = "$rfdn_want" ] || continue
        printf '%s\n' "$rfdn_path"
        return 0
    done
    return 1
}

# remoteproc_boot_attempted <kernel-log> <remoteprocN>
# Succeeds when the kernel log shows the remoteproc core starting the given
# processor ("powering up" or "Booting fw image"), either at registration for
# auto-booted processors or when started later. A processor whose driver does
# not auto-boot it and that nothing has started has no such line. Returns 1
# without a boot attempt and 3 for an unreadable log or missing argument.
remoteproc_boot_attempted() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    grep -Eq -- "remoteproc $2: (powering up |Booting fw image )" "$1"
}

# smp2p_trace_summary <trace-file> <smp2p-device>
# Count the qcom_smp2p trace events of one SMP2P device in an ftrace buffer
# dump and print "notify_in=<n> rising=<n> falling=<n> ssr_ack=<n>
# update_bits=<n> out_changed=<n>". notify_in counts inbound notifications,
# rising and falling those in which a changed bit was set or cleared by the
# remote processor, ssr_ack the restart acknowledgements and out_changed the
# outbound updates that changed a bit, such as the q6v5 stop request.
# Returns 1 when the file is unreadable.
smp2p_trace_summary() {
    [ -r "$1" ] || return 1
    awk -v dev="$2" '
        function hex(s,    i, c, v) {
            sub(/^0x/, "", s)
            v = 0
            for (i = 1; i <= length(s); i++) {
                c = index("0123456789abcdef", tolower(substr(s, i, 1)))
                if (c == 0) break
                v = v * 16 + c - 1
            }
            return v
        }
        function anybit(a, b,    i) {
            for (i = 0; i < 32; i++) {
                if (a % 2 && b % 2) return 1
                a = int(a / 2)
                b = int(b / 2)
            }
            return 0
        }
        {
            where = index($0, " " dev ": ")
            if (!where) next
        }
        / smp2p_notify_in: / {
            notify++
            st = ""; val = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^status:/) st = substr($i, 8)
                if ($i ~ /^val:/) val = substr($i, 5)
            }
            s = hex(st)
            v = hex(val)
            if (s > 0 && anybit(s, v)) rise++
            if (s > 0 && anybit(s, 4294967295 - v)) fall++
            next
        }
        / smp2p_ssr_ack: / { ack++; next }
        / smp2p_update_bits: / {
            upd++
            o = ""; nv = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^orig:/) o = substr($i, 6)
                if ($i ~ /^new:/) nv = substr($i, 5)
            }
            if (hex(o) != hex(nv)) changed++
        }
        END {
            printf "notify_in=%d rising=%d falling=%d ssr_ack=%d update_bits=%d out_changed=%d\n",
                notify, rise, fall, ack, upd, changed
        }
    ' "$1"
}

# Find the remoteproc path for a given firmware substring (e.g., "adsp", "cdsp", "gdsp").
# Logic:
#   - grep -n over /sys/class/remoteproc/remoteproc*/firmware (one line per remoteproc)
#   - Take the first matching line number (1-based)
#   - Subtract 1 → remoteproc index → /sys/class/remoteproc/remoteproc${idx}
get_remoteproc_path_by_firmware() {
    name=$1
 
    [ -n "$name" ] || return 1
    [ -d /sys/class/remoteproc ] || return 1
 
    for fw in /sys/class/remoteproc/remoteproc*/firmware; do
        # Skip if glob didn't match any file
        [ -f "$fw" ] || continue
 
        # Read first line from firmware file without using cat
        if IFS= read -r fwname <"$fw"; then
            case "$fwname" in
                *"$name"*)
                    # Map firmware file back to its remoteproc directory
                    dir=${fw%/firmware}
                    if [ -d "$dir" ]; then
                        printf '%s\n' "$dir"
                        return 0
                    fi
                    ;;
            esac
        fi
    done
 
    return 1
}

# Get remoteproc state
get_remoteproc_state() {
    rp="$1"
    [ -z "$rp" ] && { printf '\n'; return 1; }
 
    case "$rp" in
        /sys/*) rpath="$rp" ;;
        *)      rpath="/sys/class/remoteproc/$rp" ;;
    esac
 
    state_file="$rpath/state"
    if [ -r "$state_file" ]; then
        IFS= read -r state < "$state_file" || state=""
        printf '%s\n' "$state"
        return 0
    fi
    printf '\n'
    return 1
}

# wait_remoteproc_state <sysfs-path> <desired_state> <timeout_s> <poll_interval_s>
wait_remoteproc_state() {
    rp="$1"; want="$2"; to=${3:-10}; poll=${4:-1}
 
    case "$rp" in
        /sys/*) rpath="$rp" ;;
        *)      rpath="/sys/class/remoteproc/$rp" ;;
    esac
 
    # Boot time, not the wall clock: an NTP step during the wait (boards
    # without an RTC boot at the epoch) must not end or extend it.
    start_ts=$(get_monotonic_seconds)
    while :; do
        cur=$(get_remoteproc_state "$rpath")
        [ "$cur" = "$want" ] && return 0
 
        now_ts=$(get_monotonic_seconds)
        [ $((now_ts - start_ts)) -ge "$to" ] && {
            log_info "Waiting for state='$want' timed out (got='$cur')..."
            return 1
        }
        sleep "$poll"
    done
}

# wait_remoteproc_boot_ready <sysfs-path> <timeout-s> <poll-s> <output-dir> [discovery-state]
# Passively wait for a discovered processor to run, retaining observed crashes.
# Inputs: live sysfs, bounded decimal seconds and a dedicated artifact directory.
# Output: state transitions and kernel evidence on stderr, artifacts in output-dir.
# Returns: 0 for running without observed crash evidence, 1 for failed readiness,
# 2 for invalid input or unavailable diagnostics storage. No start/stop writes.
# Subshell scope protects callers from globals used by existing shared helpers.
wait_remoteproc_boot_ready() (
    br_path="$1"
    br_timeout="$2"
    br_poll="$3"
    br_out="$4"
    br_discovery="${5:-unknown}"

    case "$br_timeout" in
        ''|*[!0-9]*|0[0-9]*)
            log_error "Boot-readiness seconds must be decimal integers without leading zeros"
            return 2
            ;;
    esac
    if [ "${#br_timeout}" -gt 5 ] || [ "$br_timeout" -gt 86400 ]; then
        log_error "Boot-readiness seconds must not exceed 86400"
        return 2
    fi
    if ! awk -v poll="$br_poll" 'BEGIN {
        exit !(length(poll) <= 16 && poll ~ /^[0-9]+([.][0-9]+)?$/ && poll > 0 && poll <= 86400)
    }'; then
        log_error "Boot-readiness poll interval must be positive decimal seconds up to 86400"
        return 2
    fi
    if ! mkdir -p "$br_out" || ! : >"$br_out/readiness.log"; then
        log_error "Cannot write DSP boot-readiness diagnostics: $br_out"
        return 2
    fi

    br_id="$(basename "$br_path")"
    br_controller=""
    if [ -e "$br_path/device" ]; then
        br_controller="$(readlink -f "$br_path/device" 2>/dev/null || true)"
    fi
    if [ -z "$br_controller" ]; then
        br_resolved="$(readlink -f "$br_path" 2>/dev/null || true)"
        case "$br_resolved" in
            */remoteproc/remoteproc*)
                br_controller="${br_resolved%/remoteproc/*}"
                ;;
        esac
    fi
    br_controller="${br_controller##*/}"
    br_start="$(get_monotonic_seconds)"
    br_initial="$(get_remoteproc_state "$br_path")" || br_initial="unknown"
    br_initial="${br_initial:-unknown}"
    br_state="$br_initial"
    br_last="$br_initial"
    br_crashed=0
    br_reason="deadline-expired"
    br_access="unknown"
    case "$br_discovery" in
        crashed)
            br_crashed=1
            ;;
    esac
    case "$br_initial" in
        crashed)
            br_crashed=1
            ;;
    esac
    printf 'instance=%s controller=%s discovery=%s initial=%s deadline=%ss poll=%ss\n' \
        "$br_id" "${br_controller:-unknown}" "$br_discovery" "$br_initial" \
        "$br_timeout" "$br_poll" >>"$br_out/readiness.log"

    # Capture boot history before waiting so recovery or ring-buffer turnover
    # cannot erase evidence already available at entry.
    scan_dmesg_errors "$br_out/initial" 'remoteproc|qcom.*pas|qcom_q6v5' 'not a crash|non-fatal' || true
    br_access="$DMESG_ACCESS_STATUS"
    while :; do
        br_state="$(get_remoteproc_state "$br_path")" || br_state="unknown"
        br_state="${br_state:-unknown}"
        br_now="$(get_monotonic_seconds)"
        br_elapsed=$((br_now - br_start))
        if [ "$br_state" != "$br_last" ]; then
            printf 'transition=%s->%s elapsed=%ss\n' \
                "$br_last" "$br_state" "$br_elapsed" >>"$br_out/readiness.log"
            br_last="$br_state"
        fi
        case "$br_state" in
            crashed)
                br_crashed=1
                ;;
            running)
                br_reason="ready"
                break
                ;;
            unknown)
                br_reason="state-unreadable"
                break
                ;;
        esac
        if [ "$br_elapsed" -ge "$br_timeout" ]; then
            break
        fi
        br_sleep="$(awk -v remaining="$((br_timeout - br_elapsed))" -v poll="$br_poll" '
            BEGIN { print poll < remaining ? poll : remaining }
        ')"
        if ! sleep "$br_sleep"; then
            br_reason="poll-sleep-failed"
            break
        fi
    done

    set -- "$br_out/initial/dmesg_snapshot.log"
    br_error_files="$br_out/initial/dmesg_errors.log"
    if [ "$br_state" != "$br_initial" ] || [ "$br_reason" != "ready" ]; then
        scan_dmesg_errors "$br_out/final" 'remoteproc|qcom.*pas|qcom_q6v5' 'not a crash|non-fatal' || true
        br_access="$br_access/$DMESG_ACCESS_STATUS"
        set -- "$@" "$br_out/final/dmesg_snapshot.log"
        br_error_files="$br_error_files
$br_out/final/dmesg_errors.log"
    fi
    # Match literal, whole runtime identities, not SoC addresses or sibling IDs.
    # Fatal reason lines can be tagged with the platform controller rather than
    # the remoteproc class name, so both sysfs-derived identities are checked.
    if ! awk -v instance="$br_id" -v controller="$br_controller" '
        function tagged(line, token, offset, part, pos, before, after) {
            if (token == "") return 0
            offset = 1
            while (offset <= length(line)) {
                part = substr(line, offset)
                pos = index(part, token)
                if (!pos) return 0
                pos += offset - 1
                before = pos > 1 ? substr(line, pos - 1, 1) : ""
                after = substr(line, pos + length(token), 1)
                if (before !~ /[[:alnum:]_.-]/ && after !~ /[[:alnum:]_.-]/) return 1
                offset = pos + length(token)
            }
            return 0
        }
        {
            line = tolower($0)
            if (line ~ /not a crash|non-fatal|nonfatal/) next
            if (!tagged($0, instance) && !tagged($0, controller)) next
            if (line ~ /(^|[^[:alnum:]_-])fatal([^[:alnum:]_-]|$)|crashed|crash detected|detected.*crash|handling crash|watchdog (bite|received|interrupt)|panic|oops/) {
                print
            }
        }
    ' "$@" >"$br_out/fatal_errors.log"; then
        br_reason="kernel-evidence-read-failed"
    fi
    while IFS= read -r br_error_file; do
        [ -r "$br_error_file" ] || continue
        kernel_log_filter_instance_faults "$br_error_file" 'remoteproc|qcom.*pas|qcom_q6v5' \
            'remoteproc[0-9]+' "$br_id" >"$br_out/fault_blocks.log" || {
            br_reason="kernel-evidence-read-failed"
            break
        }
        cat "$br_out/fault_blocks.log" >>"$br_out/fatal_errors.log" || br_reason="kernel-evidence-read-failed"
    done <<DSP_ERROR_FILES
$br_error_files
DSP_ERROR_FILES
    if [ -s "$br_out/fatal_errors.log" ]; then
        br_crashed=1
    fi
    br_elapsed=$(($(get_monotonic_seconds) - br_start))
    br_outcome="FAIL"
    br_class="startup-not-ready"
    if [ "$br_crashed" -eq 1 ]; then
        br_class="crash-not-recovered"
        if [ "$br_state" = "running" ]; then
            br_class="crash-recovered"
        fi
    elif [ "$br_reason" = "ready" ]; then
        br_outcome="PASS"
        br_class="already-running"
        if [ "$br_access" != available ] && [ "$br_access" != available/available ]; then
            br_class="running-health-unverified"
        elif [ "$br_initial" != "running" ]; then
            br_class="startup-delay"
        fi
    fi
    printf 'final=%s elapsed=%ss classification=%s reason=%s crash_observed=%s kernel_access=%s result=%s\n' \
        "$br_state" "$br_elapsed" "$br_class" "$br_reason" "$br_crashed" \
        "$br_access" "$br_outcome" >>"$br_out/readiness.log"
    if [ -r "$br_path/trace" ]; then
        cp "$br_path/trace" "$br_out/trace.log" 2>/dev/null || true
    fi
    log_file_with_label DSP-BOOT "$br_out/readiness.log"
    if [ -s "$br_out/fatal_errors.log" ]; then
        log_file_with_label_escaped DSP-FATAL "$br_out/fatal_errors.log"
    fi
    if [ "$br_access" != "available" ] && [ "$br_access" != "available/available" ]; then
        log_warn "$br_id: kernel crash history is incomplete, provide readable boot kernel logs"
    fi
    [ "$br_outcome" = "PASS" ]
) >&2

# remoteproc_restore_running <path> <timeout> <poll>
# Restore an instance that the caller explicitly stopped from running state.
# Return 1 on incomplete restoration, never restart an unowned processor.
remoteproc_restore_running() (
    rrr_path="$1"
    [ "$(get_remoteproc_state "$rrr_path")" = running ] && return 0
    start_remoteproc "$rrr_path" "$2" "$3"
)

# remoteproc_state_summary
# Print one line of name=state pairs for every remoteproc instance, for
# example "adsp=running cdsp=running", or "none" without an instance.
remoteproc_state_summary() {
    rss_line=""
    for rss_path in /sys/class/remoteproc/remoteproc*; do
        [ -d "$rss_path" ] || continue
        rss_name=""
        [ -r "$rss_path/name" ] && IFS= read -r rss_name <"$rss_path/name"
        rss_line="$rss_line ${rss_name:-${rss_path##*/}}=$(get_remoteproc_state "$rss_path")"
    done
    rss_line=${rss_line# }
    printf '%s\n' "${rss_line:-none}"
}

# remoteproc_transitional_instances
# Print "<name>=<state>" for every remoteproc instance whose state is
# transitional: crashed (recovery is pending or running), deleted (the
# instance is being unregistered, on kernels that report it), or an empty,
# unreadable or unknown state. offline, running, suspended, attached and
# detached are settled. The kernel also reports offline while the firmware
# of an auto-booted processor loads, which sysfs cannot tell apart from a
# stopped processor, and creates some devices only after running, so a
# caller that needs the devices a processor creates must handle them
# appearing later. Built on list_remoteproc_instances, run in a pipeline so
# its globals stay in a subshell. Read-only. Returns 0 when an instance is
# printed, 1 when none is.
remoteproc_transitional_instances() {
    list_remoteproc_instances "" | awk -F '|' '
        $4 !~ /^(offline|running|suspended|attached|detached)$/ {
            n = $2
            if (n == "") { n = $1; sub(".*/", "", n) }
            print n "=" ($4 == "" ? "<unreadable>" : $4)
            found = 1
        }
        END { exit !found }
    '
}

# device_remoteproc_owner <device-sysfs-path>
# For a device created below a remote processor, such as a glink edge,
# FastRPC context bank or GPR service, print "<remoteprocN> <name> <state>"
# of the nearest remoteproc instance in the path. The path is only parsed,
# so it may belong to a device that no longer exists. <name> and <state>
# print as <gone> when the instance is no longer registered. Read-only.
# Returns 0 when printed, 1 when the path is not below a remoteproc instance.
device_remoteproc_owner() {
    dro_rest=${1:-}
    dro_id=""
    while :; do
        case "$dro_rest" in
            */remoteproc/remoteproc[0-9]*) ;;
            *) break ;;
        esac
        dro_rest=${dro_rest#*/remoteproc/}
        dro_id=${dro_rest%%/*}
    done
    case "$dro_id" in
        remoteproc[0-9]*) ;;
        *) return 1 ;;
    esac
    dro_name="<gone>"
    dro_state="<gone>"
    if [ -d "/sys/class/remoteproc/$dro_id" ]; then
        dro_name=""
        dro_state=""
        [ -r "/sys/class/remoteproc/$dro_id/name" ] && IFS= read -r dro_name <"/sys/class/remoteproc/$dro_id/name"
        [ -r "/sys/class/remoteproc/$dro_id/state" ] && IFS= read -r dro_state <"/sys/class/remoteproc/$dro_id/state"
    fi
    printf '%s %s %s\n' "$dro_id" "${dro_name:-<unreadable>}" "${dro_state:-<unreadable>}"
}

# stop_remoteproc PATH [TIMEOUT] [POLL]
# Stop a remote processor and wait until it is offline.
# Returns: 0 once offline, 1 otherwise, with a warning when it is still running,
# as the kernel only stops a remote processor on the release of its last
# reference.
stop_remoteproc() {
    rproc_path="$1"
    rproc_timeout="${2:-6}"
    rproc_poll="${3:-1}"
 
    # Resolve to a real sysfs dir if only a name was given
    case "$rproc_path" in
        /sys/*) path="$rproc_path" ;;
        remoteproc*) path="/sys/class/remoteproc/$rproc_path" ;;
        *) path="$rproc_path" ;;  # last resort, assume caller passed full path
    esac
 
    statef="$path/state"
    if [ ! -w "$statef" ]; then
        log_warn "stop_remoteproc: state file not found/writable: $statef"
        return 1
    fi
 
    rproc_evidence=$(mktemp "$PWD/remoteproc-stop.XXXXXX") || return 1
    # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
    if ! run_with_bounded_timeout_capture "$rproc_timeout" "$rproc_evidence" \
        sh -c 'printf "%s\n" "$2" >"$1"' sh "$statef" stop; then
        bounded_timeout_log_wait_state REMOTEPROC-STOP "$rproc_evidence"
        return 1
    fi
    if wait_remoteproc_state "$path" offline "$rproc_timeout" "$rproc_poll"; then
        return 0
    fi
    if [ "$(get_remoteproc_state "$path")" = running ]; then
        log_warn "stop_remoteproc: $path is still running: another user holds it," \
            "e.g. after a \"start\" was written to it while it was already running"
    fi
    return 1
}
 
# Start remoteproc
start_remoteproc() {
    rproc_path="$1"
    rproc_timeout="${2:-6}"
    rproc_poll="${3:-1}"
 
    case "$rproc_path" in
        /sys/*) path="$rproc_path" ;;
        remoteproc*) path="/sys/class/remoteproc/$rproc_path" ;;
        *) path="$rproc_path" ;;
    esac
 
    statef="$path/state"
    if [ ! -w "$statef" ]; then
        log_warn "start_remoteproc: state file not found/writable: $statef"
        return 1
    fi
 
    rproc_evidence=$(mktemp "$PWD/remoteproc-start.XXXXXX") || return 1
    # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
    if ! run_with_bounded_timeout_capture "$rproc_timeout" "$rproc_evidence" \
        sh -c 'printf "%s\n" "$2" >"$1"' sh "$statef" start; then
        bounded_timeout_log_wait_state REMOTEPROC-START "$rproc_evidence"
        return 1
    fi
    wait_remoteproc_state "$path" running "$rproc_timeout" "$rproc_poll"
}

# remoteproc_debugfs_path <remoteproc-sysfs-path>
# Print <debugfs>/remoteproc/<instance> for a remoteproc when debugfs is
# mounted and the kernel created that directory. Does not mount debugfs.
# Returns 0 when found, 1 otherwise.
remoteproc_debugfs_path() {
    rdp_root=$(socinfra_debugfs_root) || return 1
    rdp_dir="$rdp_root/remoteproc/${1##*/}"
    [ -d "$rdp_dir" ] || return 1
    printf '%s\n' "$rdp_dir"
}

# remoteproc_parent_device <remoteproc-sysfs-path>
# Print the name of the platform device that owns a remoteproc, which is the
# device the remoteproc drivers and qcom_sysmon log against. Returns 1 when
# the device link is missing.
remoteproc_parent_device() {
    [ -e "$1/device" ] || return 1
    rpd_target=$(readlink -f "$1/device" 2>/dev/null) || return 1
    [ -n "$rpd_target" ] || return 1
    printf '%s\n' "${rpd_target##*/}"
}

# remoteproc_smp2p_device <remoteproc-sysfs-path>
# Print the name of the qcom_smp2p device that carries the remote processor's
# q6v5 interrupts, found through the device link that fw_devlink creates from
# the processor's interrupts-extended. /proc/interrupts shows this name in
# the chip column of each SMP2P interrupt. Returns 1 when no single SMP2P
# supplier is linked, for example with fw_devlink=off.
remoteproc_smp2p_device() {
    rsd_parent=$(readlink -f "$1/device" 2>/dev/null) || return 1
    [ -d "$rsd_parent" ] || return 1
    rsd_found=""
    for rsd_link in "$rsd_parent"/supplier:*; do
        [ -e "$rsd_link" ] || continue
        rsd_name=${rsd_link##*/supplier:}
        rsd_name=${rsd_name#*:}
        rsd_driver=$(readlink -f "/sys/bus/platform/devices/$rsd_name/driver" 2>/dev/null) || continue
        [ "${rsd_driver##*/}" = qcom_smp2p ] || continue
        [ -z "$rsd_found" ] || return 1
        rsd_found=$rsd_name
    done
    [ -n "$rsd_found" ] || return 1
    printf '%s\n' "$rsd_found"
}

# remoteproc_policy <remoteproc-sysfs-path> <recovery|coredump>
# Print the recovery policy (enabled or disabled) or the coredump policy
# (disabled, enabled or inline) from sysfs, falling back to debugfs on kernels
# without the sysfs attribute. Returns 1 when neither is readable and 3 for
# an unknown policy name.
remoteproc_policy() {
    case "$2" in
        recovery|coredump) ;;
        *) return 3 ;;
    esac
    rpol_file="$1/$2"
    if [ ! -r "$rpol_file" ]; then
        rpol_dir=$(remoteproc_debugfs_path "$1") || return 1
        rpol_file="$rpol_dir/$2"
        [ -r "$rpol_file" ] || return 1
    fi
    rpol_value=$(sed -n '1{s/[[:space:]]//g;p;}' "$rpol_file" 2>/dev/null)
    [ -n "$rpol_value" ] || return 1
    printf '%s\n' "$rpol_value"
}

# remoteproc_inject_crash <remoteproc-sysfs-path> [type]
# Report a synthetic crash through the debugfs crash control, which calls
# rproc_report_crash() and so runs the kernel crash handler and automatic
# recovery. type is the enum rproc_crash_type value: 0 MMU fault, 1 watchdog
# (default) or 2 fatal error. It does not raise a firmware interrupt.
# Returns 0 when written, 1 when the write failed and 2 when the control is
# unavailable.
remoteproc_inject_crash() {
    ric_dir=$(remoteproc_debugfs_path "$1") || return 2
    [ -e "$ric_dir/crash" ] || return 2
    ( printf '%s\n' "${2:-1}" >"$ric_dir/crash" ) 2>/dev/null
}

# remoteproc_name_selected <comma-list> <name>
# Return 0 when <name> is in the comma-separated <comma-list>, or, with an
# empty list, for every processor except modem, whose restart takes down the
# cellular stack and so must be named explicitly. Returns 1 otherwise.
remoteproc_name_selected() {
    if [ -z "$1" ]; then
        [ "$2" != modem ]
        return
    fi
    case ",$1," in
        *",$2,"*) return 0 ;;
    esac
    return 1
}

# remoteproc_crash_recover <remoteproc-sysfs-path> <timeout-seconds> <kernel-log-file>
# Report a watchdog crash through remoteproc_inject_crash and wait for the
# kernel's automatic recovery of that instance: after a kernel log mark,
# "handling crash #N in <name>" followed by "remote processor <name> is now
# up" on the same remoteproc device, with the sysfs state back to running.
# The callers check remoteproc_policy first, a disabled recovery policy is
# never changed. The kernel log from the injection on is saved to
# <kernel-log-file>. Sets REMOTEPROC_RECOVERY_SECONDS.
# Returns 0 when recovered, 1 when not recovered within the timeout, 2 when
# the crash control is unavailable and 3 for invalid input, a failed crash
# write or an unreadable kernel log, so that recovery cannot be attributed.
# shellcheck disable=SC2034 # REMOTEPROC_RECOVERY_SECONDS is read by callers.
remoteproc_crash_recover() {
    rcr_path=$1
    rcr_timeout=$2
    rcr_log=$3
    REMOTEPROC_RECOVERY_SECONDS=-
    case "$rcr_timeout" in
        ''|*[!0-9]*|0*) return 3 ;;
    esac
    rcr_name=""
    [ -r "$rcr_path/name" ] && IFS= read -r rcr_name <"$rcr_path/name"
    [ -n "$rcr_name" ] || return 3
    rcr_mark=$(kernel_log_mark) || return 3
    rcr_begin=$(get_monotonic_seconds)
    remoteproc_inject_crash "$rcr_path" 1
    rcr_rc=$?
    case "$rcr_rc" in
        0) ;;
        2) return 2 ;;
        *) return 3 ;;
    esac
    while :; do
        kernel_log_since "$rcr_mark" "$rcr_log" || return 3
        rcr_elapsed=$(($(get_monotonic_seconds) - rcr_begin))
        # remoteproc_core.c logs both lines against the rproc device.
        if [ "$(get_remoteproc_state "$rcr_path")" = running ] &&
           awk -v inst=" ${rcr_path##*/}: " -v name="$rcr_name" '
               { sub(/\r$/, "") }
               index($0, inst "handling crash #") && substr($0, length($0) - length(name) - 3) == " in " name { crashed = 1 }
               crashed && index($0, inst "remote processor " name " is now up") { up = 1 }
               END { exit !up }
           ' "$rcr_log"; then
            REMOTEPROC_RECOVERY_SECONDS=$rcr_elapsed
            return 0
        fi
        [ "$rcr_elapsed" -lt "$rcr_timeout" ] || return 1
        sleep 1
    done
}

# remoteproc_crash_restartable <remoteproc-sysfs-path>
# Check, without changing anything, that a debugfs crash report on the
# processor is followed by the kernel's automatic recovery: the recovery
# policy is enabled, the coredump policy is not inline (an inline dump waits
# for a reader before recovering) and the debugfs crash control exists. Sets
# REMOTEPROC_CRASH_POLICY to "recovery=<v> coredump=<v> crash_control=<path>"
# for the caller's log or SKIP reason. Returns 0 when usable, 1 otherwise.
# shellcheck disable=SC2034 # REMOTEPROC_CRASH_POLICY is read by the caller.
remoteproc_crash_restartable() {
    rcrs_recovery=$(remoteproc_policy "$1" recovery 2>/dev/null) || rcrs_recovery=unknown
    rcrs_coredump=$(remoteproc_policy "$1" coredump 2>/dev/null) || rcrs_coredump=unknown
    rcrs_debugfs=$(remoteproc_debugfs_path "$1" 2>/dev/null) || rcrs_debugfs=""
    REMOTEPROC_CRASH_POLICY="recovery=$rcrs_recovery coredump=$rcrs_coredump crash_control=${rcrs_debugfs:-absent}/crash"
    [ "$rcrs_recovery" = enabled ] && [ "$rcrs_coredump" != inline ] &&
        [ -n "$rcrs_debugfs" ] && [ -e "$rcrs_debugfs/crash" ]
}

# remoteproc_select_restartable <processors> <targets-file> <rejected-file>
# Select the remote processors that a test may stop and start, without
# changing anything. <processors> is a comma-separated list of remoteproc
# names; empty selects every processor except modem, whose restart drops the
# cellular stack. A processor qualifies when it is running, its state control
# is writable and it has a parent platform device. Writes
# "<sysfs-path><TAB><name><TAB><device>" per selected processor to
# <targets-file>, and "<name><TAB><reason>" per processor that was named in
# <processors> but does not qualify, or is not a remoteproc at all, to
# <rejected-file>. Prints the number of running remoteprocs. Returns 0 when
# a processor was selected, 1 when none was and 3 for invalid arguments.
remoteproc_select_restartable() {
    rsr_list=$1
    rsr_targets=$2
    rsr_rejected=$3
    [ -n "$rsr_targets" ] && [ -n "$rsr_rejected" ] || return 3
    case "$rsr_list" in
        *[!A-Za-z0-9_,-]*) return 3 ;;
    esac
    : >"$rsr_targets" || return 3
    : >"$rsr_rejected" || return 3
    rsr_running=0
    rsr_all=""
    for rsr_path in /sys/class/remoteproc/remoteproc*; do
        [ -d "$rsr_path" ] || continue
        rsr_name=""
        [ -r "$rsr_path/name" ] && IFS= read -r rsr_name <"$rsr_path/name"
        [ -n "$rsr_name" ] || continue
        rsr_all="$rsr_all,$rsr_name"
        rsr_state=$(get_remoteproc_state "$rsr_path")
        [ "$rsr_state" = running ] && rsr_running=$((rsr_running + 1))
        remoteproc_name_selected "$rsr_list" "$rsr_name" || continue
        rsr_device=$(remoteproc_parent_device "$rsr_path" 2>/dev/null) || rsr_device=""
        rsr_reason=""
        if [ "$rsr_state" != running ]; then
            rsr_reason="is ${rsr_state:-unreadable}, not running; only a processor that Linux booted and that runs now is restarted"
        elif [ ! -w "$rsr_path/state" ]; then
            rsr_reason="has no writable state control at $rsr_path/state"
        elif [ -z "$rsr_device" ]; then
            rsr_reason="has no parent device, so its kernel messages cannot be attributed"
        fi
        if [ -n "$rsr_reason" ]; then
            [ -z "$rsr_list" ] || printf '%s\t%s\n' "$rsr_name" "$rsr_reason" >>"$rsr_rejected"
            continue
        fi
        printf '%s\t%s\t%s\n' "$rsr_path" "$rsr_name" "$rsr_device" >>"$rsr_targets"
    done
    if [ -n "$rsr_list" ]; then
        for rsr_name in $(printf '%s\n' "$rsr_list" | tr ',' ' '); do
            case "$rsr_all," in
                *",$rsr_name,"*) ;;
                *) printf '%s\tis not a remoteproc on this target (remoteprocs: %s)\n' \
                    "$rsr_name" "${rsr_all#,}" >>"$rsr_rejected" ;;
            esac
        done
    fi
    printf '%s\n' "$rsr_running"
    [ -s "$rsr_targets" ]
}

# remoteproc_linux_boot_failures <processors> <out-file>
# Find the remote processors that Linux powered up in this boot and that do
# not run now, without changing anything. <processors> is a comma-separated
# list of remoteproc names; empty checks every processor except modem, as
# remoteproc_select_restartable does. For a processor that is not running the
# kernel log decides (remoteproc_core.c): rproc_boot() logs "powering up
# <name>", rproc_boot_recovery() logs "recovering <name>" and rproc_stop()
# logs "stopped remote processor <name>", for a shutdown and inside a
# recovery alike. A stop that follows "recovering <name>" belongs to the
# recovery; any other stop is a shutdown. When the last event is a power-up,
# a recovery or "is now up", Linux booted the processor and nobody shut it
# down, so an offline or crashed state now is a failed boot or recovery,
# never an inapplicable target. A processor whose last event is a shutdown,
# or that this log never shows powered up (no auto-boot, attached or
# firmware-managed), is not counted. Prints the scan
# parameters, each collected line with the rule that counted it or treated it
# as benign, and the summary. Writes "<name><TAB><state><TAB><deciding line>"
# per counted processor to <out-file> and sets REMOTEPROC_BOOT_FAILURE_REASON
# to a one-line reason naming each counted processor, its state and the
# deciding kernel line, for the caller's FAIL. A processor without any event
# while the log lost the boot (KERNEL_LOG_SINCE_STATUS not exact) is neither
# benign nor counted: it is logged as undetermined, named in
# REMOTEPROC_BOOT_SCAN_NOTE for the caller's SKIP reason and listed, one name
# per line, in <out-file>.undetermined. Returns 0 when a processor was
# counted, 1 when none was and 3 for invalid arguments or an unreadable log.
# shellcheck disable=SC2034 # REMOTEPROC_BOOT_FAILURE_REASON is read by the caller.
remoteproc_linux_boot_failures() {
    rlbf_list=$1
    rlbf_out=$2
    REMOTEPROC_BOOT_FAILURE_REASON=""
    REMOTEPROC_BOOT_SCAN_NOTE=""
    [ -n "$rlbf_out" ] || return 3
    case "$rlbf_list" in
        *[!A-Za-z0-9_,-]*) return 3 ;;
    esac
    : >"$rlbf_out" || return 3
    : >"$rlbf_out.undetermined" || return 3
    rlbf_log="$rlbf_out.kernel.log"
    kernel_log_since 0 "$rlbf_log" || {
        log_warn "[REMOTEPROC-BOOT-SCAN] the kernel log is unavailable, boot failures cannot be told apart from stopped processors"
        return 3
    }
    log_info "[REMOTEPROC-BOOT-SCAN] source=dmesg (whole boot, window=$KERNEL_LOG_SINCE_STATUS) lines=$(awk 'END { print NR }' "$rlbf_log") processors=${rlbf_list:-all but modem} rules: counted=the last event of the processor is 'powering up', 'recovering' or 'is now up' while it is not running; benign=the last event is a shutdown ('stopped remote processor' outside a recovery), or no power-up line"
    rlbf_collected=0
    rlbf_benign=0
    rlbf_counted=0
    rlbf_undetermined=""
    for rlbf_path in /sys/class/remoteproc/remoteproc*; do
        [ -d "$rlbf_path" ] || continue
        rlbf_name=""
        [ -r "$rlbf_path/name" ] && IFS= read -r rlbf_name <"$rlbf_path/name"
        [ -n "$rlbf_name" ] || continue
        remoteproc_name_selected "$rlbf_list" "$rlbf_name" || continue
        rlbf_state=$(get_remoteproc_state "$rlbf_path")
        [ "$rlbf_state" = running ] && continue
        # "<kind><TAB><line>" of the last event; the name is matched as the
        # last word (or before "is now up"), so that cdsp does not match cdsp1.
        rlbf_last=$(awk -v name="$rlbf_name" '
            { sub(/\r$/, "") }
            $NF == name && /: powering up [^ ]+$/ { kind = "up-request"; last = $0; rec = 0; next }
            $NF == name && /: recovering [^ ]+$/ { kind = "recovery"; last = $0; rec = 1; next }
            / remote processor [^ ]+ is now up$/ && $(NF - 3) == name { kind = "up"; last = $0; rec = 0; next }
            $NF == name && /: stopped remote processor [^ ]+$/ {
                if (!rec) { kind = "shutdown"; last = $0 }
                next
            }
            END { if (last != "") printf "%s\t%s\n", kind, last }
        ' "$rlbf_log")
        rlbf_kind=${rlbf_last%%"$(printf '\t')"*}
        rlbf_last=${rlbf_last#*"$(printf '\t')"}
        case "$rlbf_kind" in
            up-request|recovery|up)
                rlbf_collected=$((rlbf_collected + 1))
                rlbf_counted=$((rlbf_counted + 1))
                printf '%s\t%s\t%s\n' "$rlbf_name" "${rlbf_state:-unreadable}" "$rlbf_last" >>"$rlbf_out"
                log_info "[REMOTEPROC-BOOT-SCAN] counted processor=$rlbf_name state=${rlbf_state:-unreadable} rule=booted-by-linux-not-shut-down (last event: $rlbf_kind): $rlbf_last"
                awk -v name="$rlbf_name" '{ sub(/\r$/, "") } index($0, "remoteproc") && (index($0, " in " name ":") || index($0, " in " name " ") || $NF == name)' \
                    "$rlbf_log" | tail -n 8 >"$rlbf_out.$rlbf_name.log" 2>/dev/null || true
                log_file_with_label_escaped "REMOTEPROC-BOOT-SCAN $rlbf_name" "$rlbf_out.$rlbf_name.log" 8
                ;;
            '')
                if [ "$KERNEL_LOG_SINCE_STATUS" = exact ]; then
                    rlbf_benign=$((rlbf_benign + 1))
                    log_info "[REMOTEPROC-BOOT-SCAN] benign processor=$rlbf_name state=${rlbf_state:-unreadable} rule=never-powered-up-by-linux: no 'powering up $rlbf_name' line in the whole boot log"
                else
                    rlbf_undetermined="$rlbf_undetermined,$rlbf_name"
                    printf '%s\n' "$rlbf_name" >>"$rlbf_out.undetermined"
                    log_warn "[REMOTEPROC-BOOT-SCAN] undetermined processor=$rlbf_name state=${rlbf_state:-unreadable}: no event line, and the kernel log no longer holds the boot (window=$KERNEL_LOG_SINCE_STATUS)"
                fi
                ;;
            *)
                rlbf_collected=$((rlbf_collected + 1))
                rlbf_benign=$((rlbf_benign + 1))
                log_info "[REMOTEPROC-BOOT-SCAN] benign processor=$rlbf_name state=${rlbf_state:-unreadable} rule=shut-down-after-boot: $rlbf_last"
                ;;
        esac
    done
    log_info "[REMOTEPROC-BOOT-SCAN] summary collected=$rlbf_collected benign=$rlbf_benign counted=$rlbf_counted undetermined=${rlbf_undetermined#,}"
    REMOTEPROC_BOOT_SCAN_NOTE=""
    [ -z "$rlbf_undetermined" ] ||
        REMOTEPROC_BOOT_SCAN_NOTE="; whether Linux booted ${rlbf_undetermined#,} is undetermined, the kernel log no longer holds the boot"
    REMOTEPROC_BOOT_FAILURE_REASON=$(awk -F '\t' '
        { printf "%s%s is %s although Linux booted it in this boot and never shut it down (last kernel line: %s)", sep, $1, $2, $3; sep = "; " }
    ' "$rlbf_out")
    [ "$rlbf_counted" -gt 0 ]
}

# remoteproc_record_boot_failures <processors> <out-file>
# Record one FAIL (test_result_record) for every processor that
# remoteproc_linux_boot_failures counts, so that a suite goes on with the
# processors that run while its verdict keeps each failed boot or recovery.
# <processors> and <out-file> are those of remoteproc_linux_boot_failures;
# the counted names are in the first column of <out-file>, for the caller to
# leave out of its SKIP records. Returns 0 when a FAIL was recorded, else 1.
remoteproc_record_boot_failures() {
    remoteproc_linux_boot_failures "$1" "$2" || return 1
    while IFS="$(printf '\t')" read -r rrbf_name rrbf_state rrbf_line; do
        test_result_record FAIL "$rrbf_name is $rrbf_state although Linux booted it in this boot and never shut it down (last kernel line: $rrbf_line)"
    done <"$2"
    return 0
}

# remoteproc_listed_in <name> <file>
# Return 0 when <name> is the first tab-separated field of a line of <file>.
remoteproc_listed_in() {
    [ -r "$2" ] || return 1
    awk -F '\t' -v n="$1" '$1 == n { f = 1 } END { exit !f }' "$2"
}

# remoteproc_rpmsg_channels <remoteproc-sysfs-path>
# Print the name of every RPMsg channel device of a remote processor, one per
# line and sorted, for example "fastrpcglink-apps-dsp" or "IPCRTR". The GLINK
# and SMD edges of qcom_common.c are registered as children of the remoteproc
# device, so their channel devices go away when it stops and come back once
# its firmware opens them again. Prints nothing without a channel. Returns 1
# when the remoteproc path cannot be resolved.
remoteproc_rpmsg_channels() {
    rrc_root=$(readlink -f "$1" 2>/dev/null) || return 1
    [ -d "$rrc_root" ] || return 1
    for rrc_dev in /sys/bus/rpmsg/devices/*; do
        [ -e "$rrc_dev" ] || continue
        rrc_real=$(readlink -f "$rrc_dev" 2>/dev/null) || continue
        case "$rrc_real" in
            "$rrc_root"/*) ;;
            *) continue ;;
        esac
        rrc_name=""
        [ -r "$rrc_real/name" ] && IFS= read -r rrc_name <"$rrc_real/name"
        printf '%s\n' "${rrc_name:-${rrc_real##*/}}"
    done | sort
}

# remoteproc_wait_rpmsg_channels <remoteproc-sysfs-path> <expected-file> <timeout-seconds> [current-file]
# Poll every 100 ms until the remote processor has at least the RPMsg
# channels listed in <expected-file>, as remoteproc_rpmsg_channels printed
# them, or the timeout passes. Writes the last listing to [current-file]
# when given. Sets REMOTEPROC_RPMSG_WAIT_END_MS to get_monotonic_ms when they
# were all present. Returns 0 when present, 1 at the timeout and 3 for
# invalid arguments.
# shellcheck disable=SC2034 # The variables set here are read by the caller.
remoteproc_wait_rpmsg_channels() {
    rwrc_current=${4:-$2.current}
    REMOTEPROC_RPMSG_WAIT_END_MS=""
    case "$3" in
        ''|*[!0-9]*) return 3 ;;
    esac
    [ -r "$2" ] || return 3
    rwrc_deadline=$(($(get_monotonic_ms) + $3 * 1000))
    while :; do
        remoteproc_rpmsg_channels "$1" >"$rwrc_current" 2>/dev/null || : >"$rwrc_current"
        rwrc_now=$(get_monotonic_ms)
        # Each expected line, counted with repeats, must be listed again.
        if awk 'FILENAME == ARGV[1] { want[$0]++; next } { have[$0]++ }
                END { for (n in want) if (have[n] < want[n]) exit 1 }' "$2" "$rwrc_current"; then
            REMOTEPROC_RPMSG_WAIT_END_MS=$rwrc_now
            return 0
        fi
        [ "$rwrc_now" -lt "$rwrc_deadline" ] || return 1
        sleep 0.1 2>/dev/null || sleep 1
    done
}

# remoteproc_state_write <remoteproc-sysfs-path> <stop|start> <want-state> <timeout-seconds> <evidence-file>
# Write <stop|start> to the state control of a remote processor and wait
# until the state reads <want-state>, polling every 50 ms so that the time
# is measured to that resolution: run_with_bounded_timeout polls once a
# second. The write is synchronous in the kernel; one still blocked at the
# timeout leaves its process state in <evidence-file>, replayed in the log
# with the given step label, and is stopped like a bounded_timeout child.
# Sets REMOTEPROC_WRITE_MS to the milliseconds from the write until
# <want-state>. Returns 0 on <want-state>, 1 when the write failed or the
# state did not follow, 124 at the timeout and 125 when the write could not
# be stopped or another bounded child is still owned.
# shellcheck disable=SC2034 # The variables set here are read by the caller.
remoteproc_state_write() {
    REMOTEPROC_WRITE_MS=-
    # shellcheck disable=SC2031 # Only the diagnostic reader subshell clears it.
    [ -z "${BOUNDED_TIMEOUT_PID:-}" ] || return 125
    rsw_begin=$(get_monotonic_ms)
    rsw_deadline=$((rsw_begin + $4 * 1000))
    # The writer leaves its status in a file: polling it does not read
    # /proc/<pid>/status, whose read fails once the writer exits.
    rm -f "$5.rc"
    (
        printf '%s\n' "$2" >"$1/state" 2>"$5.write"
        printf '%s\n' "$?" >"$5.rc"
    ) &
    BOUNDED_TIMEOUT_PID=$!
    while [ ! -s "$5.rc" ]; do
        if [ "$(get_monotonic_ms)" -ge "$rsw_deadline" ]; then
            BOUNDED_TIMEOUT_EXPIRED=1
            log_warn "Writing $2 to $1/state did not return within $4s"
            bounded_timeout_capture_process_state "$BOUNDED_TIMEOUT_PID" "$5" || true
            bounded_timeout_log_wait_state "REMOTEPROC-$2" "$5"
            bounded_timeout_cancel || return 125
            return 124
        fi
        sleep 0.05 2>/dev/null || sleep 1
    done
    wait "$BOUNDED_TIMEOUT_PID" 2>/dev/null
    BOUNDED_TIMEOUT_PID=""
    rsw_rc=1
    IFS= read -r rsw_rc <"$5.rc" || rsw_rc=1
    if [ "$rsw_rc" != 0 ]; then
        log_warn "Writing $2 to $1/state failed: $(cat "$5.write" 2>/dev/null)"
        return 1
    fi
    while :; do
        rsw_now=$(get_monotonic_ms)
        if [ "$(get_remoteproc_state "$1")" = "$3" ]; then
            REMOTEPROC_WRITE_MS=$((rsw_now - rsw_begin))
            return 0
        fi
        if [ "$rsw_now" -ge "$rsw_deadline" ]; then
            log_warn "$1 is $(get_remoteproc_state "$1") instead of $3 after writing $2, another user may hold it"
            remoteproc_log_state_writers
            return 1
        fi
        sleep 0.05 2>/dev/null || sleep 1
    done
}

# remoteproc_log_state_writers
# Print every udev rule line of the image that writes a remoteproc state
# attribute (ATTR{state}="start"). Such a rule calls rproc_boot() on top of
# the kernel's own boot, so a later stop only drops the extra reference and
# the processor keeps running. Diagnostic only; always returns 0.
remoteproc_log_state_writers() {
    rlsw_found=0
    for rlsw_dir in /etc/udev/rules.d /run/udev/rules.d /usr/lib/udev/rules.d /lib/udev/rules.d; do
        [ -d "$rlsw_dir" ] || continue
        for rlsw_rule in "$rlsw_dir"/*.rules; do
            [ -r "$rlsw_rule" ] || continue
            while IFS= read -r rlsw_line; do
                [ -n "$rlsw_line" ] || continue
                log_info "[REMOTEPROC-STATE-WRITER] $rlsw_rule: $rlsw_line"
                rlsw_found=1
            done <<EOF_RLSW
$(grep -n 'remoteproc' "$rlsw_rule" 2>/dev/null | grep 'ATTR{state}="' || true)
EOF_RLSW
        done
    done
    [ "$rlsw_found" = 1 ] || log_info "[REMOTEPROC-STATE-WRITER] no udev rule writes a remoteproc state attribute"
    return 0
}

# remoteproc_restart <remoteproc-sysfs-path> <stop-start|crash> <timeout-seconds> <evidence-dir>
# Restart a running remote processor and wait until it runs again.
# stop-start writes stop and then start to the sysfs state control, the
# graceful shutdown that sysmon acknowledges; each write is bounded by the
# timeout and a hung write keeps its kernel stack in <evidence-dir>. crash
# reports a watchdog crash through remoteproc_inject_crash and polls the state
# every 50 ms until the kernel's automatic recovery left running and returned
# to it. Sets these get_monotonic_ms based values (milliseconds):
#   REMOTEPROC_RESTART_BEGIN_MS  when the stop or the crash was requested
#   REMOTEPROC_RESTART_UP_REQUEST_MS  when the start was requested, the crash
#                                report time in crash mode
#   REMOTEPROC_STOP_MS, REMOTEPROC_START_MS  duration of each write until
#                                offline and running, "-" in crash mode
#   REMOTEPROC_RESTART_MS        request until running again
# and REMOTEPROC_RESTART_STEP to the step that failed: stop, start, inject or
# recover. Returns 0 when running again, 1 when a step failed, 2 when the
# crash control is unavailable and 3 for invalid arguments.
# shellcheck disable=SC2034 # The variables set here are read by the caller.
remoteproc_restart() {
    rrs_path=$1
    rrs_mode=$2
    rrs_timeout=$3
    rrs_dir=$4
    REMOTEPROC_STOP_MS=-
    REMOTEPROC_START_MS=-
    REMOTEPROC_RESTART_MS=-
    REMOTEPROC_RESTART_STEP=""
    case "$rrs_timeout" in
        ''|*[!0-9]*|0) return 3 ;;
    esac
    [ -d "$rrs_dir" ] || return 3
    # The launch line, printed before the clock starts: the rerunnable writes.
    case "$rrs_mode" in
        stop-start)
            log_info "[REMOTEPROC-RESTART] run: echo stop >$rrs_path/state (until offline, bound ${rrs_timeout}s); echo start >$rrs_path/state (until running, bound ${rrs_timeout}s)"
            ;;
        crash)
            log_info "[REMOTEPROC-RESTART] run: echo 1 >$(remoteproc_debugfs_path "$rrs_path" 2>/dev/null || printf '<debugfs>')/crash (watchdog crash report); poll $rrs_path/state every 50 ms until it leaves and returns to running (bound ${rrs_timeout}s)"
            ;;
    esac
    REMOTEPROC_RESTART_BEGIN_MS=$(get_monotonic_ms)
    REMOTEPROC_RESTART_UP_REQUEST_MS=$REMOTEPROC_RESTART_BEGIN_MS
    case "$rrs_mode" in
        stop-start)
            if ! remoteproc_state_write "$rrs_path" stop offline "$rrs_timeout" "$rrs_dir/stop-write.state"; then
                REMOTEPROC_RESTART_STEP=stop
                return 1
            fi
            REMOTEPROC_STOP_MS=$REMOTEPROC_WRITE_MS
            REMOTEPROC_RESTART_UP_REQUEST_MS=$(get_monotonic_ms)
            if ! remoteproc_state_write "$rrs_path" start running "$rrs_timeout" "$rrs_dir/start-write.state"; then
                REMOTEPROC_RESTART_STEP=start
                return 1
            fi
            REMOTEPROC_START_MS=$REMOTEPROC_WRITE_MS
            rrs_end=$(get_monotonic_ms)
            ;;
        crash)
            remoteproc_inject_crash "$rrs_path" 1
            rrs_rc=$?
            if [ "$rrs_rc" -ne 0 ]; then
                REMOTEPROC_RESTART_STEP=inject
                [ "$rrs_rc" -eq 2 ] && return 2
                return 1
            fi
            rrs_deadline=$((REMOTEPROC_RESTART_BEGIN_MS + rrs_timeout * 1000))
            rrs_down=0
            while :; do
                rrs_state=$(get_remoteproc_state "$rrs_path")
                rrs_end=$(get_monotonic_ms)
                if [ "$rrs_state" != running ]; then
                    rrs_down=1
                elif [ "$rrs_down" -eq 1 ]; then
                    break
                fi
                if [ "$rrs_end" -ge "$rrs_deadline" ]; then
                    REMOTEPROC_RESTART_STEP=recover
                    return 1
                fi
                sleep 0.05 2>/dev/null || sleep 1
            done
            ;;
        *)
            return 3
            ;;
    esac
    REMOTEPROC_RESTART_MS=$((rrs_end - REMOTEPROC_RESTART_BEGIN_MS))
    return 0
}

# remoteproc_q6v5_irq_snapshot <remoteproc-sysfs-path> <output-file>
# Save the q6v5 interrupt totals of a processor as "<action> <count> [chip]"
# lines: wdog and fatal over every processor, and ready, handover and stop
# counted only on the processor's own SMP2P device (remoteproc_smp2p_device),
# or over every processor when that device cannot be found. An action that no
# line names is saved as "none". Returns 1 when the file cannot be written.
remoteproc_q6v5_irq_snapshot() {
    rqis_smp2p=$(remoteproc_smp2p_device "$1" 2>/dev/null) || rqis_smp2p=""
    : >"$2" || return 1
    for rqis_action in wdog fatal ready handover stop; do
        case "$rqis_action" in
            wdog|fatal) rqis_chip="" ;;
            *) rqis_chip=$rqis_smp2p ;;
        esac
        rqis_count=$(interrupt_action_total "q6v5 $rqis_action" "$rqis_chip" 2>/dev/null) ||
            rqis_count=none
        printf '%s %s %s\n' "$rqis_action" "$rqis_count" "$rqis_chip" >>"$2"
    done
}

# remoteproc_q6v5_irq_deltas <before-file>
# Print "<action>_delta=<n>" for every action of a remoteproc_q6v5_irq_snapshot
# file that had a count, comparing it with the current /proc/interrupts, on
# one line. Returns 1 when the file is unreadable.
remoteproc_q6v5_irq_deltas() {
    [ -r "$1" ] || return 1
    rqid_line=""
    while read -r rqid_action rqid_before rqid_chip; do
        [ "$rqid_before" != none ] || continue
        rqid_after=$(interrupt_action_total "q6v5 $rqid_action" "$rqid_chip" 2>/dev/null) ||
            rqid_after=$rqid_before
        rqid_line="$rqid_line ${rqid_action}_delta=$((rqid_after - rqid_before))"
    done <"$1"
    printf '%s\n' "${rqid_line# }"
}

# remoteproc_restart_problems <kernel-log> <name> <stop-start|crash> <irq-before-file> [fault-regex]
# Check the kernel log and the q6v5 interrupts of one remoteproc_restart of
# processor <name>, and set REMOTEPROC_RESTART_PROBLEMS to the space-separated
# problems found, empty when there is none:
#   no-boot-log            no "remote processor <name> is now up"
#   no-crash-handling-log  crash mode without "handling crash #N in <name>"
#   sysmon-errors          a qcom_sysmon request or event failed
#   stop-handshake-errors  a q6v5 driver logged "timed out on wait" (the
#                          remote never acknowledged the SMP2P stop request
#                          of qcom_q6v5_request_stop), "port failed halt" or
#                          "failed to shutdown[ dtb]: <err>"
#   kernel-fault           a fault block (BUG, WARNING, Oops, lockup, hung
#                          task, ...) in the restart window. <kernel-log>
#                          holds only that window, and a restart reaches every
#                          client driver of the processor (audio, sensors,
#                          WLAN, charger), so by default every block counts;
#                          [fault-regex] narrows the attribution
#   unexpected-wdog-irq, unexpected-fatal-irq  stop-start mode only, as
#                          neither path makes the firmware raise them
#   no-ready-irq           the processor's SMP2P ready interrupt did not fire
# Also sets REMOTEPROC_IRQ_DELTAS (remoteproc_q6v5_irq_deltas) and
# REMOTEPROC_KERNEL_BOOT_MS, the printk time from "powering up <name>", or
# from "handling crash #" in crash mode, to "is now up", "-" when either line
# is missing. Writes the lines that name <name> as a whole word to
# <kernel-log>.processor, the sysmon error lines to <kernel-log>.sysmon, the
# stop handshake errors to <kernel-log>.stop and the fault blocks to
# <kernel-log>.faults, and REMOTEPROC_RESTART_EVIDENCE to the deciding line or
# value of the first problem ("rule=<problem>: <kernel line>" for the log
# rules), for the caller's FAIL line. Returns 0 without a problem, else 1.
# shellcheck disable=SC2034 # The variables set here are read by the caller.
remoteproc_restart_problems() {
    rrp_log=$1
    rrp_name=$2
    rrp_modules=${5:-.}
    REMOTEPROC_RESTART_PROBLEMS=""
    REMOTEPROC_RESTART_EVIDENCE=""
    REMOTEPROC_KERNEL_BOOT_MS=-
    REMOTEPROC_IRQ_DELTAS=""
    # remoteproc_core.c logs these as "<driver> <device>: ... <name>". The
    # name must be a whole word, so that cdsp does not match cdsp1.
    awk -v name="$rrp_name" '
        { sub(/\r$/, ""); for (i = 1; i <= NF; i++) if ($i == name) { print; next } }
    ' "$rrp_log" >"$rrp_log.processor" 2>/dev/null || : >"$rrp_log.processor"
    if [ "$3" = crash ]; then
        rrp_from=$(kernel_log_line_uptime_ms "$rrp_log.processor" "handling crash #") || rrp_from=""
        grep -q "handling crash #[0-9]* in $rrp_name\$" "$rrp_log.processor" ||
            REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS no-crash-handling-log"
    else
        rrp_from=$(kernel_log_line_uptime_ms "$rrp_log.processor" "powering up $rrp_name") || rrp_from=""
    fi
    if grep -qF "remote processor $rrp_name is now up" "$rrp_log.processor"; then
        rrp_up=$(kernel_log_line_uptime_ms "$rrp_log.processor" "remote processor $rrp_name is now up" "${rrp_from:-0}") ||
            rrp_up=""
        [ -n "$rrp_from" ] && [ -n "$rrp_up" ] && REMOTEPROC_KERNEL_BOOT_MS=$((rrp_up - rrp_from))
    else
        REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS no-boot-log"
    fi
    grep -E 'failed to send sysmon event|timeout waiting for sysmon ack|unexpected response to sysmon|send sysmon shutdown request failed|timeout waiting for shutdown ack|failed to send shutdown request|timeout waiting for shutdown response|shutdown request rejected|failed to send subsystem event|timeout waiting for subsystem event response|subsystem event rejected|timeout waiting for ssctl service' \
        "$rrp_log" >"$rrp_log.sysmon" 2>/dev/null &&
        REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS sysmon-errors"
    # qcom_q6v5_pas.c, _adsp.c, _mss.c, _wcss.c and qcom_wcnss.c log these
    # when the stop handshake or the TrustZone shutdown failed, and the stop
    # still completes, so the state alone does not show it.
    grep -E ': (timed out on wait|port failed halt|failed to shutdown( dtb)?: -?[0-9]+)'"$(printf '\r')"'?$' \
        "$rrp_log" >"$rrp_log.stop" 2>/dev/null &&
        REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS stop-handshake-errors"
    kernel_log_filter_faults "$rrp_log" "$rrp_modules" >"$rrp_log.faults" 2>/dev/null || true
    [ -s "$rrp_log.faults" ] && REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS kernel-fault"
    REMOTEPROC_IRQ_DELTAS=$(remoteproc_q6v5_irq_deltas "$4" 2>/dev/null || true)
    if [ "$3" != crash ]; then
        for rrp_action in wdog fatal; do
            rrp_delta=$(system_resource_field "$REMOTEPROC_IRQ_DELTAS" "${rrp_action}_delta")
            [ -n "$rrp_delta" ] && [ "$rrp_delta" -ne 0 ] &&
                REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS unexpected-$rrp_action-irq"
        done
    fi
    rrp_delta=$(system_resource_field "$REMOTEPROC_IRQ_DELTAS" ready_delta)
    [ -n "$rrp_delta" ] && [ "$rrp_delta" -lt 1 ] &&
        REMOTEPROC_RESTART_PROBLEMS="$REMOTEPROC_RESTART_PROBLEMS no-ready-irq"
    REMOTEPROC_RESTART_PROBLEMS=${REMOTEPROC_RESTART_PROBLEMS# }
    # The scan's parameters, each counted line with its rule, and the summary.
    # No rule drops a line as benign: the window holds only this restart.
    rrp_lines=$(awk 'END { print NR }' "$rrp_log" 2>/dev/null) || rrp_lines=0
    rrp_own=$(awk 'END { print NR }' "$rrp_log.processor" 2>/dev/null) || rrp_own=0
    log_info "[REMOTEPROC-KLOG-SCAN] processor=$rrp_name mode=$3 source=$rrp_log (kernel log of this restart, window=${KERNEL_LOG_SINCE_STATUS:-unknown}) lines=$rrp_lines processor_lines=$rrp_own fault_modules=$rrp_modules rules: sysmon-errors (qcom_sysmon request or event failures), stop-handshake-errors (q6v5 'timed out on wait', 'port failed halt', 'failed to shutdown'), kernel-fault (kernel_log_filter_faults blocks); benign rules: none"
    : >"$rrp_log.counted" 2>/dev/null || true
    for rrp_rule in sysmon:sysmon-errors stop:stop-handshake-errors faults:kernel-fault; do
        [ -s "$rrp_log.${rrp_rule%%:*}" ] || continue
        awk -v rule="${rrp_rule#*:}" '{ sub(/\r$/, ""); print "rule=" rule ": " $0 }' \
            "$rrp_log.${rrp_rule%%:*}" >>"$rrp_log.counted" 2>/dev/null || true
    done
    rrp_counted=$(awk 'END { print NR }' "$rrp_log.counted" 2>/dev/null) || rrp_counted=0
    log_file_with_label_escaped "REMOTEPROC-KLOG-SCAN counted" "$rrp_log.counted" 30
    # The deciding evidence of the first problem, for the caller's FAIL line.
    for rrp_problem in $REMOTEPROC_RESTART_PROBLEMS; do
        case "$rrp_problem" in
            sysmon-errors|stop-handshake-errors|kernel-fault)
                REMOTEPROC_RESTART_EVIDENCE=$(grep -m 1 "^rule=$rrp_problem: " "$rrp_log.counted" | sed 's/<LAVA_/< LAVA_/g')
                ;;
            no-boot-log)
                REMOTEPROC_RESTART_EVIDENCE="no 'remote processor $rrp_name is now up' line in the $rrp_lines-line restart window"
                ;;
            no-crash-handling-log)
                REMOTEPROC_RESTART_EVIDENCE="no 'handling crash #N in $rrp_name' line in the $rrp_lines-line restart window"
                ;;
            unexpected-wdog-irq|unexpected-fatal-irq|no-ready-irq)
                rrp_action=${rrp_problem#unexpected-}
                rrp_action=${rrp_action#no-}
                rrp_action=${rrp_action%-irq}
                REMOTEPROC_RESTART_EVIDENCE="q6v5 ${rrp_action}_delta=$(system_resource_field "$REMOTEPROC_IRQ_DELTAS" "${rrp_action}_delta")"
                ;;
        esac
        [ -z "$REMOTEPROC_RESTART_EVIDENCE" ] || break
    done
    log_info "[REMOTEPROC-KLOG-SCAN] summary processor=$rrp_name collected=$rrp_lines benign=0 counted=$rrp_counted boot_log=$(grep -qF "remote processor $rrp_name is now up" "$rrp_log.processor" && printf yes || printf no) kernel_boot_ms=$REMOTEPROC_KERNEL_BOOT_MS irq={$REMOTEPROC_IRQ_DELTAS} problems=${REMOTEPROC_RESTART_PROBLEMS:-none}"
    [ -z "$REMOTEPROC_RESTART_PROBLEMS" ]
}

# Validate remoteproc running state with retries and logging
validate_remoteproc_running() {
    fw_name="$1"
    log_file="${2:-/dev/null}"
    max_wait_secs="${3:-10}"
    delay_per_try_secs="${4:-1}"

    rproc_path=$(get_remoteproc_path_by_firmware "$fw_name")
    if [ -z "$rproc_path" ]; then
        echo "[ERROR] Remoteproc for '$fw_name' not found" >> "$log_file"
        {
            echo "---- Last 20 remoteproc dmesg logs ----"
            scan_dmesg_errors "$PWD/remoteproc-validation" remoteproc "" || true
            tail -n 20 "$PWD/remoteproc-validation/dmesg_errors.log"
            echo "----------------------------------------"
        } >> "$log_file"
        return 1
    fi

    total_waited=0
    while [ "$total_waited" -lt "$max_wait_secs" ]; do
        state=$(get_remoteproc_state "$rproc_path")
        if [ "$state" = "running" ]; then
            return 0
        fi
        sleep "$delay_per_try_secs"
        total_waited=$((total_waited + delay_per_try_secs))
    done

    echo "[ERROR] $fw_name remoteproc did not reach 'running' state within ${max_wait_secs}s (last state: $state)" >> "$log_file"
    {
        echo "---- Last 20 remoteproc dmesg logs ----"
        scan_dmesg_errors "$PWD/remoteproc-validation" remoteproc "" || true
        tail -n 20 "$PWD/remoteproc-validation/dmesg_errors.log"
        echo "----------------------------------------"
    } >> "$log_file"
    return 1
}

# acquire_test_lock <testname>
acquire_test_lock() {
    lockfile="/var/lock/$1.lock"
    exec 9>"$lockfile"
    if ! flock -n 9; then
        log_warn "Could not acquire lock on $lockfile → SKIP"
        echo "$1 SKIP" > "./$1.res"
        exit 0
    fi
    log_info "Acquired lock on $lockfile"
}

# release_test_lock
release_test_lock() {
    flock -u 9
    log_info "Released lock"
}

# summary_report <testname> <mode> <stop_time_s> <start_time_s> <rpmsg_result>
# Appends a machine‐readable summary line to the test log
summary_report() {
    test="$1"
    mode="$2"
    stop_t="$3"
    start_t="$4"
    rp="$5"
    log_info "Summary for ${test}: mode=${mode} stop_time_s=${stop_t} start_time_s=${start_t} rpmsg=${rp}"
}

# dump_rproc_logs <sysfs-path> <label>
# Captures debug trace + filtered dmesg into a timestamped log
dump_rproc_logs() (
    rpath="$1"
    label="$2"
    base=${rpath##*/}
    logfile="$PWD/rproc_${base}_${label}_$(date +%Y%m%d_%H%M%S).log"
    log_info "Dumping $base [$label] to $logfile"
    : >"$logfile" || return 1
    if [ -r "$rpath/trace" ]; then
        cat "$rpath/trace" >>"$logfile"
    fi
    # Callers may provide a snapshot already captured for this operation.
    snapshot="${3:-}"
    if [ -z "$snapshot" ]; then
        scan_dmesg_errors "${logfile}.kernel" 'remoteproc|qcom.*pas|qcom_q6v5' 'not a crash|non-fatal' || true
        snapshot="${logfile}.kernel/dmesg_snapshot.log"
    fi
    if [ -r "$snapshot" ]; then
        grep -Fi "$base" "$snapshot" >>"$logfile" || true
    fi
)

# find_rpmsg_ctrl_for <short-name>
# e.g. find_rpmsg_ctrl_for adsp
find_rpmsg_ctrl_for() (
    rpc_family="$1"
    rpc_entries=$(get_remoteproc_by_firmware "$rpc_family" "" all) || return 1
    # shellcheck disable=SC2034 # Inventory columns retained for its public format.
    while IFS='|' read -r rpc_path rpc_state rpc_firmware rpc_name; do
        if rpc_sys=$(find_rpmsg_ctrl_for_rproc "$rpc_path"); then
            rpc_dev="/dev/${rpc_sys##*/}"
            [ -c "$rpc_dev" ] || continue
            printf '%s\n' "$rpc_dev"
            return 0
        fi
    done <<RPMSG_INSTANCES
$rpc_entries
RPMSG_INSTANCES
    return 1
)

# Given a remoteproc *absolute* path (e.g. /sys/class/remoteproc/remoteproc2),
# return the FIRST matching /sys/class/rpmsg/rpmsg_ctrlN path.
find_rpmsg_ctrl_for_rproc() (
    rpc_root=$(readlink -f "$1") || return 1
    [ -d "$rpc_root" ] || return 1
    for rpc_ctrl in /sys/class/rpmsg/rpmsg_ctrl*; do
        [ -e "$rpc_ctrl" ] || continue
        rpc_device=$(readlink -f "$rpc_ctrl/device") || continue
        case "$rpc_device" in
            "$rpc_root"/*)
                printf '%s\n' "$rpc_ctrl"
                return 0
                ;;
        esac
    done
    return 1
)

# remoteproc_ipc_edge_channels <remoteproc-sysfs-path> <outfile>
# Finds the GLINK or SMD edge that the Qualcomm remoteproc drivers register
# below the remote processor's device while it runs, named
# "<platform-device>:glink-edge" or "remoteprocN:smd-edge", and prints the
# edge name. Writes "<edge> <channel>" to <outfile> for each rpmsg channel on
# that edge. The transports only create a channel device once the remote side
# opens the channel, so the list shows which channels the remote firmware
# brought up. The per-edge control devices rpmsg_chrdev, rpmsg_ctrl and
# rpmsg_ns are left out. Returns 0 with at least one channel, 1 when no edge
# is registered, 2 when the edge has no channel and 3 for bad arguments.
remoteproc_ipc_edge_channels() {
    [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 3
    : >"$2" || return 3
    riec_dir=$(readlink -f "$1" 2>/dev/null) || return 1
    riec_edge=""
    for riec_candidate in "$riec_dir"/*:glink-edge "$riec_dir"/*:smd-edge; do
        [ -d "$riec_candidate" ] || continue
        riec_edge=$riec_candidate
        break
    done
    [ -n "$riec_edge" ] || return 1
    riec_name=${riec_edge##*/}
    for riec_channel in "$riec_edge/$riec_name".*; do
        [ -d "$riec_channel" ] || continue
        # Device names are <edge>.<channel>.<src>.<dst>.
        riec_id=${riec_channel##*/}
        riec_id=${riec_id#"$riec_name".}
        riec_id=${riec_id%.*.*}
        case "$riec_id" in
            ''|rpmsg_chrdev|rpmsg_ctrl|rpmsg_ns)
                continue
                ;;
        esac
        printf '%s %s\n' "$riec_name" "$riec_id" >>"$2" || return 3
    done
    printf '%s\n' "$riec_name"
    [ -s "$2" ] || return 2
}

###############################################################################
# remoteproc_log_failure_evidence <remoteproc-path> <out-dir> [kernel-log]
# Records and replays to stdout the evidence behind a remote processor
# failure: its state, recovery setting and the devices registered under it,
# and the lines of <kernel-log> that name its platform device or the
# remoteproc instance. Always returns 0, so it never changes the verdict.
###############################################################################
remoteproc_log_failure_evidence() {
    [ -d "$1" ] && [ -n "$2" ] || return 0
    mkdir -p "$2" 2>/dev/null || return 0
    rlfe_children=""
    for rlfe_child in "$1"/*; do
        [ -d "$rlfe_child" ] || continue
        rlfe_children="${rlfe_children:+$rlfe_children }${rlfe_child##*/}"
    done
    {
        printf 'state=%s\n' "$(cat "$1/state" 2>/dev/null || printf unreadable)"
        printf 'recovery=%s\n' "$(cat "$1/recovery" 2>/dev/null || printf unreadable)"
        printf 'children=%s\n' "${rlfe_children:-none}"
    } >"$2/remoteproc-sysfs.txt"
    log_file_with_label REMOTEPROC-SYSFS "$2/remoteproc-sysfs.txt"
    [ -n "${3:-}" ] && [ -r "$3" ] || return 0
    rlfe_dev=$(readlink -f "$1/device" 2>/dev/null) || rlfe_dev=""
    grep -F -e "${1##*/}:" ${rlfe_dev:+-e "${rlfe_dev##*/}"} "$3" >"$2/remoteproc-kernel.log" 2>/dev/null || true
    if [ -s "$2/remoteproc-kernel.log" ]; then
        log_file_with_label REMOTEPROC-KLOG "$2/remoteproc-kernel.log" 20
    fi
    return 0
}

# rpmsg_validate_echo <remoteproc-path> <output-directory>
# Run an explicitly configured image client against an existing named echo
# endpoint owned by this instance. Stdout is diagnostic, logs stay in CWD.
# RPMSG_ECHO_CLIENT must accept the endpoint path as its sole argument and
# validate the configured echo protocol. No endpoint is created or probed blindly.
# Returns 0 for validated echo, 2 for absent optional assets, 1 for execution failure.
rpmsg_validate_echo() (
    rve_path=$(readlink -f "$1") || return 1
    rve_out="$2"
    [ -n "${RPMSG_ECHO_CLIENT:-}" ] && [ -n "${RPMSG_ECHO_SERVICE:-}" ] || return 2
    rve_client=$(command -v "$RPMSG_ECHO_CLIENT") || return 2
    mkdir -p "$rve_out" || return 1
    for rve_endpoint in /sys/class/rpmsg/rpmsg[0-9]*; do
        [ -r "$rve_endpoint/name" ] || continue
        [ "$(cat "$rve_endpoint/name")" = "$RPMSG_ECHO_SERVICE" ] || continue
        rve_device=$(readlink -f "$rve_endpoint/device") || continue
        case "$rve_device" in
            "$rve_path"/*)
                rve_node="/dev/${rve_endpoint##*/}"
                [ -c "$rve_node" ] || return 1
                run_with_bounded_timeout_capture 10 "$rve_out/process.log" \
                    "$rve_client" "$rve_node" >"$rve_out/echo.log" 2>&1
                rve_rc=$?
                log_file_with_label RPMSG "$rve_out/echo.log"
                [ "$rve_rc" -eq 0 ]
                return $?
                ;;
        esac
    done
    return 2
)

# Ensure /dev node exists for a sysfs rpmsg item (ctrl or data). Echo /dev/… path.
rpmsg_sys_to_dev() {
    sys="$1"
    dev="/dev/$(basename "$sys")"
    if [ ! -e "$dev" ]; then
        [ -r "$sys/dev" ] || return 1
        IFS=: read -r maj min < "$sys/dev" || return 1
        mknod "$dev" c "$maj" "$min" 2>/dev/null || return 1
        chmod 600 "$dev" 2>/dev/null
    fi
    printf '%s\n' "$dev"
}

# Find existing rpmsg data endpoints that belong to this remoteproc path.
# Echo all matching /dev/rpmsgN (one per line). Return 0 if any, 1 if none.
find_rpmsg_data_for_rproc() {
    rproc_path=$(readlink -f "$1") || return 1
    [ -d "$rproc_path" ] || return 1
    found=0
    for d in /sys/class/rpmsg/rpmsg[0-9]*; do
        [ -e "$d" ] || continue
        devlink=$(readlink -f "$d/device" 2>/dev/null) || continue
        case "$devlink" in
            "$rproc_path"/*)
                if node=$(rpmsg_sys_to_dev "$d"); then
                    printf '%s\n' "$node"
                    found=1
                fi
                ;;
        esac
    done
    [ "$found" -eq 1 ]
}

# Create a new endpoint via ctrl/create (no hardcoded name: we pick the first free)
# If firmware doesn't expose ping service, this may still not respond; we just create.
# Returns /dev/rpmsgN or empty on failure.
rpmsg_create_ep_generic() {
    ctrl_sys="$1"
    name="${2:-gen-test}"   # generic endpoint name
    src="${3:-0}"
    dst="${4:-0}"
 
    create_file="$(readlink -f "$ctrl_sys")/create"
    [ -w "$create_file" ] || return 1
 
    # Request endpoint creation
    printf '%s %s %s\n' "$name" "$src" "$dst" >"$create_file" 2>/dev/null || return 1
 
    # Pick the newest rpmsg* sysfs node without using 'ls -t' (SC2012)
    new_sys=$(
        find -L /sys/class/rpmsg -maxdepth 1 -type l -name 'rpmsg[0-9]*' \
            -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk 'NR==1{print $2}'
    )
 
    [ -n "$new_sys" ] || return 1
 
    rpmsg_sys_to_dev "$new_sys"
}

# Try to exercise the channel by write-read loopback.
# Without protocol knowledge, we can only do a heuristic:
# write "PING\n", read back; if anything comes, treat as success.
rpmsg_try_echo() {
    node="$1"
    # write
    printf 'PING\n' >"$node" 2>/dev/null || return 1
    # read (2s timeout if available)
    if command -v timeout >/dev/null 2>&1; then
        reply=$(timeout 2 cat "$node" 2>/dev/null)
    else
        reply=$(dd if="$node" bs=256 count=1 2>/dev/null)
    fi
    [ -n "$reply" ] || return 1
    return 0
}

# Clean up WiFi test environment (reusable for other tests)
wifi_cleanup() {
    iface="$1"
    log_info "Cleaning up WiFi test environment..."
    killall -q wpa_supplicant 2>/dev/null
    rm -f /tmp/wpa_supplicant.conf nmcli.log wpa.log
    if [ -n "$iface" ]; then
        ip link set "$iface" down 2>/dev/null || ifconfig "$iface" down 2>/dev/null
    fi
}

# Extract credentials from args/env/file
get_wifi_credentials() {
    ssid="$1"
    pass="$2"
    if [ -z "$ssid" ] || [ -z "$pass" ]; then
        ssid="${SSID:-$ssid}"
        pass="${PASSWORD:-$pass}"
    fi
    if [ -z "$ssid" ] || [ -z "$pass" ]; then
        if [ -f "./ssid_list.txt" ]; then
            read -r ssid pass _ < ./ssid_list.txt
        fi
    fi
    ssid=$(echo "$ssid" | xargs)
    pass=$(echo "$pass" | xargs)
    if [ -z "$ssid" ] || [ -z "$pass" ]; then
        return 1
    fi
    printf '%s %s\n' "$ssid" "$pass"
    return 0
}

# POSIX-compliant: Retry a shell command up to N times with delay
retry_command() {
    cmd="$1"
    retries="$2"
    delay="$3"
    i=1
    while [ "$i" -le "$retries" ]; do
        if eval "$cmd"; then
            return 0
        fi
        log_warn "Attempt $i/$retries failed: $cmd"
        i=$((i + 1))
        sleep "$delay"
    done
    return 1
}

# Connect to Wi-Fi using nmcli, with fallback when key-mgmt is required
wifi_connect_nmcli() {
    iface="$1"
    ssid="$2"
    pass="$3"

    if ! command -v nmcli >/dev/null 2>&1; then
        return 1
    fi

    log_info "Trying to connect using nmcli..."
    mkdir -p "${LOG_DIR:-.}" 2>/dev/null || true
    nm_log="${LOG_DIR:-.}/nmcli_${iface}_$(printf '%s' "$ssid" | tr ' /' '__').log"

    # First try the simple connect path (what you already had)
    if [ -n "$pass" ]; then
        retry_command "nmcli dev wifi connect \"$ssid\" password \"$pass\" ifname \"$iface\" 2>&1 | tee \"$nm_log\"" 3 3
    else
        retry_command "nmcli dev wifi connect \"$ssid\" ifname \"$iface\" 2>&1 | tee \"$nm_log\"" 3 3
    fi
    rc=$?
    [ $rc -eq 0 ] && return 0

    # Look for the specific error and fall back to creating a connection profile
    if grep -qi '802-11-wireless-security\.key-mgmt.*missing' "$nm_log"; then
        log_warn "nmcli connect complained about missing key-mgmt; creating an explicit connection profile..."

        nmcli -t -f WIFI nm status >/dev/null 2>&1 || nmcli r wifi on >/dev/null 2>&1 || true
        nmcli dev set "$iface" managed yes >/dev/null 2>&1 || true
        nmcli dev disconnect "$iface" >/dev/null 2>&1 || true
        nmcli dev wifi rescan >/dev/null 2>&1 || true

        con_name="$ssid"
        # If a connection with the same name exists, drop it to avoid conflicts
        if nmcli -t -f NAME con show 2>/dev/null | grep -Fxq "$con_name"; then
            nmcli con delete "$con_name" >/dev/null 2>&1 || true
        fi

        if [ -n "$pass" ]; then
            # Try WPA2 PSK first (most common)
            if nmcli con add type wifi ifname "$iface" con-name "$con_name" ssid "$ssid" \
                   wifi-sec.key-mgmt wpa-psk wifi-sec.psk "$pass" >>"$nm_log" 2>&1; then
                if nmcli con up "$con_name" ifname "$iface" >>"$nm_log" 2>&1; then
                    log_pass "Connected to $ssid via explicit profile (wpa-psk)."
                    return 0
                fi
            fi

            # If that failed, try WPA3-Personal (SAE), some APs require it
            log_warn "Profile up failed; trying WPA3 (sae) profile..."
            nmcli con delete "$con_name" >/dev/null 2>&1 || true
            if nmcli con add type wifi ifname "$iface" con-name "$con_name" ssid "$ssid" \
                   wifi-sec.key-mgmt sae wifi-sec.psk "$pass" >>"$nm_log" 2>&1; then
                if nmcli con up "$con_name" ifname "$iface" >>"$nm_log" 2>&1; then
                    log_pass "Connected to $ssid via explicit profile (sae)."
                    return 0
                fi
            fi
        else
            # Open network (no passphrase)
            if nmcli con add type wifi ifname "$iface" con-name "$con_name" ssid "$ssid" \
                   wifi-sec.key-mgmt none >>"$nm_log" 2>&1; then
                if nmcli con up "$con_name" ifname "$iface" >>"$nm_log" 2>&1; then
                    log_pass "Connected to open network $ssid."
                    return 0
                fi
            fi
        fi

        log_fail "Failed to connect to $ssid even after explicit key-mgmt profile. See $nm_log"
        return 1
    fi

    # Different error — just bubble up the original failure
    log_fail "nmcli failed to connect to $ssid. See $nm_log"
    return $rc
}

# Connect using wpa_supplicant+udhcpc with retries (returns 0 on success)
wifi_connect_wpa_supplicant() {
    iface="$1"
    ssid="$2"
    pass="$3"
    if command -v wpa_supplicant >/dev/null 2>&1 && command -v udhcpc >/dev/null 2>&1; then
        log_info "Falling back to wpa_supplicant + udhcpc"
        WPA_CONF="/tmp/wpa_supplicant.conf"
        {
            echo "ctrl_interface=/var/run/wpa_supplicant"
            echo "network={"
            echo " ssid=\"$ssid\""
            echo " key_mgmt=WPA-PSK"
            echo " pairwise=CCMP TKIP"
            echo " group=CCMP TKIP"
            echo " psk=\"$pass\""
            echo "}"
        } > "$WPA_CONF"
        killall -q wpa_supplicant 2>/dev/null
        retry_command "wpa_supplicant -B -i \"$iface\" -D nl80211 -c \"$WPA_CONF\" 2>&1 | tee wpa.log" 3 2
        sleep 4
        udhcpc -i "$iface" >/dev/null 2>&1
        sleep 2
        return 0
    fi
    log_error "Neither nmcli nor wpa_supplicant+udhcpc available"
    return 1
}

# Get IPv4 address (returns IP or empty)
wifi_get_ip() {
    iface="$1"
    ip=""
    if command -v ifconfig >/dev/null 2>&1; then
        ip=$(ifconfig "$iface" 2>/dev/null | awk '/inet / {print $2; exit}')
    fi
    if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
        ip=$(ip addr show "$iface" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1)
    fi
    echo "$ip"
}

# Log+exit helpers with optional cleanup
log_pass_exit() {
    # Usage: log_pass_exit "$TESTNAME" "Message" cleanup_func arg
    TESTNAME="$1"
    MSG="$2"
    CLEANUP_FUNC="$3"
    CLEANUP_ARG="$4"
    log_pass "$MSG"
    echo "$TESTNAME PASS" > "./$TESTNAME.res"
    if [ -n "$CLEANUP_FUNC" ] && command -v "$CLEANUP_FUNC" >/dev/null 2>&1; then
        "$CLEANUP_FUNC" "$CLEANUP_ARG"
    fi
    exit 0
}

log_fail_exit() {
    # Usage: log_fail_exit "$TESTNAME" "Message" cleanup_func arg
    TESTNAME="$1"
    MSG="$2"
    CLEANUP_FUNC="$3"
    CLEANUP_ARG="$4"
    log_fail "$MSG"
    echo "$TESTNAME FAIL" > "./$TESTNAME.res"
    if [ -n "$CLEANUP_FUNC" ] && command -v "$CLEANUP_FUNC" >/dev/null 2>&1; then
        "$CLEANUP_FUNC" "$CLEANUP_ARG"
    fi
    exit 1
}

log_skip_exit() {
    # Usage: log_skip_exit "$TESTNAME" "Message" cleanup_func arg
    TESTNAME="$1"
    MSG="$2"
    CLEANUP_FUNC="$3"
    CLEANUP_ARG="$4"
    log_skip "$MSG"
    echo "$TESTNAME SKIP" > "./$TESTNAME.res"
    if [ -n "$CLEANUP_FUNC" ] && command -v "$CLEANUP_FUNC" >/dev/null 2>&1; then
        "$CLEANUP_FUNC" "$CLEANUP_ARG"
    fi
    exit 0
}

# Robust systemd service check: returns 0 if networkd up, 0 if systemd missing, 1 if error
check_systemd_services() {
    # If systemd not present, pass for minimal or kernel-only builds
    if ! command -v systemctl >/dev/null 2>&1; then
        log_info "systemd/systemctl not found (kernel/minimal build). Skipping service checks."
        return 0
    fi
    for service in "$@"; do
        if systemctl is-enabled "$service" >/dev/null 2>&1; then
            if ! systemctl is-active --quiet "$service"; then
                log_warn "$service not running. Retrying start..."
                retry_command "systemctl start $service" 3 2
                if ! systemctl is-active --quiet "$service"; then
                    log_fail "$service failed to start after 3 retries."
                    return 1
                else
                    log_pass "$service started after retry."
                fi
            fi
        else
            log_warn "$service not enabled or not found."
        fi
    done
    return 0
}

# Check whether a systemd service/unit exists on the target.
systemd_service_exists() {
    svc="$1"

    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    systemctl cat "$svc" >/dev/null 2>&1
}

# Print the first existing systemd service/unit from the supplied candidates.
systemd_service_first_existing() {
    for svc in "$@"; do
        [ -n "$svc" ] || continue

        if systemd_service_exists "$svc"; then
            printf '%s\n' "$svc"
            return 0
        fi
    done

    return 1
}

# Check whether a systemd service/unit is currently active.
systemd_service_is_active() {
    svc="$1"

    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    systemctl is-active --quiet "$svc"
}

# Check whether a systemd-specific testcase applies to the current DUT.
# Set SYSTEMD_SERVICE_APPLICABILITY_REASON on failure so callers can report a
# useful SKIP instead of marking non-systemd images as broken.
# shellcheck disable=SC2034 # Public reason consumed by systemd suite runners after this helper returns.
systemd_service_is_applicable() {
    if ! command -v systemctl >/dev/null 2>&1; then
        SYSTEMD_SERVICE_APPLICABILITY_REASON="systemctl is not installed on the DUT"
        return 1
    fi

    if [ ! -r /proc/1/comm ]; then
        SYSTEMD_SERVICE_APPLICABILITY_REASON="cannot identify PID 1; systemd service checks are not applicable"
        return 1
    fi

    ssi_pid1_name=$(cat /proc/1/comm 2>/dev/null)
    if [ "$ssi_pid1_name" != systemd ]; then
        SYSTEMD_SERVICE_APPLICABILITY_REASON="PID 1 is '${ssi_pid1_name:-unknown}', not systemd"
        return 1
    fi

    SYSTEMD_SERVICE_APPLICABILITY_REASON=""
    return 0
}

# systemd_service_show <unit> <output-file> <timeout-seconds> [systemctl args...]
# Query structured unit properties with the shared bounded timeout helper.
# Callers inspect SYSTEMD_SERVICE_SHOW_STATUS,
# SYSTEMD_SERVICE_SHOW_TIMED_OUT, and the parsed SYSTEMD_SERVICE_* state
# variables. The systemctl exit status and timeout state remain distinct.
# shellcheck disable=SC2034 # SYSTEMD_SERVICE_* values are this sourced helper's public outputs, consumed by suite runners.
systemd_service_show() {
    [ "$#" -ge 3 ] || return 125

    sss_unit="$1"
    sss_output="$2"
    sss_timeout="$3"
    shift 3

    if [ "$#" -eq 0 ]; then
        set -- --property=LoadState --property=ActiveState --property=SubState
    fi

    SYSTEMD_SERVICE_SHOW_STATUS=125
    SYSTEMD_SERVICE_SHOW_TIMED_OUT=0
    SYSTEMD_SERVICE_LOAD_STATE=""
    SYSTEMD_SERVICE_ACTIVE_STATE=""
    SYSTEMD_SERVICE_SUB_STATE=""
    SYSTEMD_SERVICE_CONDITION_RESULT=""
    SYSTEMD_SERVICE_CONDITION_TIMESTAMP_MONOTONIC=""
    SYSTEMD_SERVICE_CONDITIONS=""
    SYSTEMD_SERVICE_FRAGMENT_PATH=""

    if ! command -v systemctl >/dev/null 2>&1 ||
       ! command -v run_with_bounded_timeout >/dev/null 2>&1; then
        SYSTEMD_SERVICE_SHOW_STATUS=127
        return 127
    fi

    if ! : > "$sss_output"; then
        SYSTEMD_SERVICE_SHOW_STATUS=125
        return 125
    fi

    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout "$sss_timeout" systemctl show "$sss_unit" "$@" \
        --no-pager > "$sss_output" 2>&1
    SYSTEMD_SERVICE_SHOW_STATUS=$?
    SYSTEMD_SERVICE_SHOW_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
    SYSTEMD_SERVICE_LOAD_STATE=$(sed -n 's/^LoadState=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_ACTIVE_STATE=$(sed -n 's/^ActiveState=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_SUB_STATE=$(sed -n 's/^SubState=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_CONDITION_RESULT=$(sed -n 's/^ConditionResult=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_CONDITION_TIMESTAMP_MONOTONIC=$(sed -n 's/^ConditionTimestampMonotonic=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_CONDITIONS=$(sed -n 's/^Conditions=//p' "$sss_output" | head -n 1)
    SYSTEMD_SERVICE_FRAGMENT_PATH=$(sed -n 's/^FragmentPath=//p' "$sss_output" | head -n 1)
    return "$SYSTEMD_SERVICE_SHOW_STATUS"
}

# Install bounded child cleanup without discarding init_env's stdout capture
# cleanup. The runner's EXIT handler cancels any active bounded query, then
# delegates to the stdout handler when capture is enabled.
runner_bounded_timeout_cleanup() {
    rbtc_status=$?
    trap - EXIT HUP INT TERM
    trap '' HUP INT TERM

    rbtc_signal=0
    case "$rbtc_status" in
        129|130|143) rbtc_signal=1 ;;
    esac

    rbtc_cleanup_failed=0
    # shellcheck disable=SC2031 # This EXIT trap reads the PID owned by direct parent-shell timeout calls.
    if [ -n "${BOUNDED_TIMEOUT_PID:-}" ] && ! bounded_timeout_cancel; then
        rbtc_cleanup_failed=1
    fi

    if [ "${TEST_RESULT_INITIALIZED:-0}" -eq 1 ]; then
        if [ "$rbtc_signal" -eq 1 ]; then
            if [ "${TEST_RESULT_FINAL_STATUS:-}" != FAIL ]; then
                test_result_record FAIL "Runner interrupted by signal (exit status $rbtc_status)"
            fi
            test_result_finalize FAIL "Runner interrupted by signal (exit status $rbtc_status)" || true
        elif [ "$rbtc_cleanup_failed" -eq 1 ]; then
            if [ "${TEST_RESULT_FINAL_STATUS:-}" != FAIL ]; then
                test_result_record FAIL "Bounded child cleanup failed"
            fi
            test_result_finalize FAIL "Bounded child cleanup failed" || true
            rbtc_status=1
        elif [ "$rbtc_status" -ne 0 ] &&
             [ "${TEST_RESULT_FINALIZED:-0}" -ne 1 ]; then
            test_result_record FAIL "Runner exited before finalizing the testcase (status $rbtc_status)"
            test_result_finalize FAIL "Runner exited before finalizing the testcase (status $rbtc_status)" || true
        fi
    fi

    if [ "${__RUN_STDOUT_ACTIVE:-0}" -eq 1 ] &&
       command -v _runner_stdout_cleanup >/dev/null 2>&1; then
        _runner_stdout_cleanup "$rbtc_status"
    fi

    exit "$rbtc_status"
}

runner_install_bounded_timeout_cleanup() {
    trap 'runner_bounded_timeout_cleanup' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# Start a systemd service/unit quietly.
systemd_service_start_safe() {
    svc="$1"

    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    systemctl start "$svc" >/dev/null 2>&1
}

# Stop a systemd service/unit quietly.
systemd_service_stop_safe() {
    svc="$1"

    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    systemctl stop "$svc" >/dev/null 2>&1
}

# Log status-only output for a systemd service/unit to the given logfile.
systemd_service_status_log() {
    label="$1"
    logfile="$2"
    svc="$3"

    if ! command -v systemctl >/dev/null 2>&1; then
        return 1
    fi

    {
        echo "===== $label ====="
        systemctl --no-pager --full --lines=0 status "$svc" 2>&1
        echo "=============================="
    } | tee -a "$logfile"
}

# Log stdout journal entries for a systemd service/unit since a given timestamp.
systemd_service_stdout_since() {
    label="$1"
    logfile="$2"
    since_ts="$3"
    svc="$4"

    if ! command -v journalctl >/dev/null 2>&1; then
        return 1
    fi

    {
        echo "===== $label ====="
        journalctl --no-pager -q \
            _SYSTEMD_UNIT="$svc" \
            _TRANSPORT=stdout \
            --since "$since_ts" 2>&1
        echo "=============================="
    } | tee -a "$logfile"
}

# systemd_bus_error_kind <error-text>
# Classify a busctl or dbus-send error for the systemd_manager_property
# helpers. Prints "transport" when no answer came from the manager (bus
# connect error, timeout, no reply), "unknown" for an unknown property or
# interface, "refused" when the manager or the bus policy rejected the call
# (read-only property, access denied or not permitted, invalid argument),
# otherwise "other". Only D-Bus error names and messages are matched, not
# bare words that a property name such as DefaultTimeoutStartUSec contains.
# shellcheck disable=SC2317
systemd_bus_error_kind() {
    case "$1" in
        *"Failed to connect"*|*"Failed to open connection"*|*"timed out"*|*"Timed out"*|\
        *.Error.Timeout*|*NoReply*|*"No reply"*|*"Did not receive a reply"*|*ServiceUnknown*|\
        *"Connection refused"*|*"Transport endpoint"*|*Disconnected*|*"Broken pipe"*)
            echo transport ;;
        *UnknownProperty*|*"Unknown property"*|*UnknownInterface*|*"Unknown interface"*|\
        *UnknownObject*|*UnknownMethod*)
            echo unknown ;;
        *PropertyReadOnly*|*"not writable"*|*read-only*|*AccessDenied*|*"Access denied"*|\
        *InvalidArgs*|*"Invalid argument"*|*NotSupported*|*"not permitted"*|\
        *"Rejected send message"*)
            echo refused ;;
        *)
            echo other ;;
    esac
}

# systemd_manager_property_get <property>
# Read one property of the systemd manager (org.freedesktop.systemd1.Manager
# on the system bus) through busctl, else dbus-send, each bounded to 10 s.
# systemctl has no verb for manager properties, and "systemctl show" prints
# time spans rather than raw values. Sets SYSTEMD_BUS_TOOL to the tool used
# and SYSTEMD_PROPERTY_VALUE to the value without its type, such as
# 30000000 for RuntimeWatchdogUSec; single-word values only (numbers,
# booleans, names). On failure SYSTEMD_BUS_ERROR holds the tool output.
# Returns 0; 1 when the call failed (bus connect error, timeout, no or an
# unparsable answer); 2 when neither busctl nor dbus-send is installed; 3
# when the manager has no such property.
# shellcheck disable=SC2317,SC2034 # The SYSTEMD_* values are output for the caller.
systemd_manager_property_get() {
    SYSTEMD_PROPERTY_VALUE=""
    SYSTEMD_BUS_ERROR=""
    if command -v busctl >/dev/null 2>&1; then
        SYSTEMD_BUS_TOOL=busctl
        smpg_out=$(busctl --timeout=10 get-property org.freedesktop.systemd1 \
            /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager "$1" 2>&1)
        smpg_rc=$?
    elif command -v dbus-send >/dev/null 2>&1; then
        SYSTEMD_BUS_TOOL=dbus-send
        smpg_out=$(dbus-send --system --print-reply=literal --reply-timeout=10000 \
            --dest=org.freedesktop.systemd1 /org/freedesktop/systemd1 \
            org.freedesktop.DBus.Properties.Get \
            string:org.freedesktop.systemd1.Manager "string:$1" 2>&1)
        smpg_rc=$?
    else
        SYSTEMD_BUS_TOOL=""
        SYSTEMD_BUS_ERROR="neither busctl nor dbus-send is installed"
        return 2
    fi
    if [ "$smpg_rc" -ne 0 ]; then
        SYSTEMD_BUS_ERROR="$SYSTEMD_BUS_TOOL get $1 failed (rc=$smpg_rc): $(printf '%s' "$smpg_out" | tr '\n' ' ')"
        [ "$(systemd_bus_error_kind "$smpg_out")" != unknown ] || return 3
        return 1
    fi
    # busctl prints "t 30000000", dbus-send "variant uint64 30000000".
    smpg_val=$(printf '%s\n' "$smpg_out" | awk 'NF { v = $NF } END { gsub(/"/, "", v); print v }')
    if [ -z "$smpg_val" ]; then
        SYSTEMD_BUS_ERROR="$SYSTEMD_BUS_TOOL get $1 returned no value: $(printf '%s' "$smpg_out" | tr '\n' ' ')"
        return 1
    fi
    SYSTEMD_PROPERTY_VALUE=$smpg_val
    return 0
}

# systemd_manager_property_set <property> <signature> <value>
# Set one writable systemd manager property through busctl, else dbus-send,
# as systemd_manager_property_get reads it. <signature> is t, u, x, i, b or
# s. On failure SYSTEMD_BUS_ERROR holds the tool output. Returns 0; 1 when
# the call failed without an answer from the manager (bus connect error,
# timeout) or for an unclassified error, so the value may or may not have
# changed; 2 when neither tool is installed or the signature is
# unsupported; 3 when the manager refused it (read-only property on an
# older systemd, unknown property, access denied, invalid argument).
# shellcheck disable=SC2317,SC2034 # The SYSTEMD_* values are output for the caller.
systemd_manager_property_set() {
    SYSTEMD_BUS_ERROR=""
    case "$2" in
        t) smps_type=uint64 ;;
        u) smps_type=uint32 ;;
        x) smps_type=int64 ;;
        i) smps_type=int32 ;;
        b) smps_type=boolean ;;
        s) smps_type=string ;;
        *)
            SYSTEMD_BUS_ERROR="unsupported D-Bus signature '$2'"
            return 2
            ;;
    esac
    if command -v busctl >/dev/null 2>&1; then
        SYSTEMD_BUS_TOOL=busctl
        smps_out=$(busctl --timeout=10 set-property org.freedesktop.systemd1 \
            /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager "$1" "$2" "$3" 2>&1)
        smps_rc=$?
    elif command -v dbus-send >/dev/null 2>&1; then
        SYSTEMD_BUS_TOOL=dbus-send
        smps_out=$(dbus-send --system --print-reply --reply-timeout=10000 \
            --dest=org.freedesktop.systemd1 /org/freedesktop/systemd1 \
            org.freedesktop.DBus.Properties.Set \
            string:org.freedesktop.systemd1.Manager "string:$1" "variant:$smps_type:$3" 2>&1)
        smps_rc=$?
    else
        SYSTEMD_BUS_TOOL=""
        SYSTEMD_BUS_ERROR="neither busctl nor dbus-send is installed"
        return 2
    fi
    if [ "$smps_rc" -ne 0 ]; then
        SYSTEMD_BUS_ERROR="$SYSTEMD_BUS_TOOL set $1=$3 failed (rc=$smps_rc): $(printf '%s' "$smps_out" | tr '\n' ' ')"
        case "$(systemd_bus_error_kind "$smps_out")" in
            refused|unknown) return 3 ;;
        esac
        return 1
    fi
    return 0
}

# Ensure udhcpc default.script exists, create if missing
ensure_udhcpc_script() {
    udhcpc_dir="/usr/share/udhcpc"
    udhcpc_script="$udhcpc_dir/default.script"
    udhcpc_backup="$udhcpc_script.bak"

    if [ ! -d "$udhcpc_dir" ]; then
        mkdir -p "$udhcpc_dir" || return 1
    fi

    # Backup if script already exists and is not a backup yet
    if [ -f "$udhcpc_script" ] && [ ! -f "$udhcpc_backup" ]; then
        cp "$udhcpc_script" "$udhcpc_backup"
    fi

    if [ ! -x "$udhcpc_script" ]; then
        cat > "$udhcpc_script" <<'EOF'
#!/bin/sh
case "$1" in
    deconfig)
        ip addr flush dev "$interface"
        ;;
    renew|bound)
        echo "[INFO] Configuring $interface with IP: $ip/$subnet"
        ip addr flush dev "$interface"
        ip addr add "$ip/$subnet" dev "$interface"
        ip link set "$interface" up
        if [ -n "$router" ]; then
            ip route del default dev "$interface" 2>/dev/null
            ip route add default via "$router" dev "$interface"
        fi
echo "[INFO] Setting DNS to 8.8.8.8"
echo "nameserver 8.8.8.8" > /etc/resolv.conf
        ;;
esac
exit 0
EOF
        chmod +x "$udhcpc_script"
    fi

    echo "$udhcpc_script"
}

# Resotre back the default.script
restore_udhcpc_script() {
    udhcpc_dir="/usr/share/udhcpc"
    udhcpc_script="$udhcpc_dir/default.script"
    udhcpc_backup="$udhcpc_script.bak"

    if [ -f "$udhcpc_backup" ]; then
        mv -f "$udhcpc_backup" "$udhcpc_script"
        echo "[INFO] Restored original udhcpc default.script"
    fi
}

# Bring an interface up or down using available tools
# Usage: bring_interface_up_down <iface> <up|down>
bring_interface_up_down() {
    iface="$1"
    state="$2"
    if command -v ip >/dev/null 2>&1; then
        ip link set "$iface" "$state"
    elif command -v ifconfig >/dev/null 2>&1; then
        if [ "$state" = "up" ]; then
            ifconfig "$iface" up
        else
            ifconfig "$iface" down
        fi
    else
        log_error "No ip or ifconfig tools found to bring $iface $state"
        return 1
    fi
}

is_valid_ipv4() {
    ip="$1"
    [ -n "$ip" ] || return 1
    echo "$ip" | grep -q '^169\.254' && return 1
    return 0
}

iface_link_up() {
    iface="$1"
    [ -n "$iface" ] || return 1

    # Prefer functestlib helpers if present
    if command -v ethIsLinkUp >/dev/null 2>&1; then
        ethIsLinkUp "$iface"
        return $?
    fi
    if command -v is_link_up >/dev/null 2>&1; then
        is_link_up "$iface"
        return $?
    fi

    # Fallback to carrier
    [ -r "/sys/class/net/$iface/carrier" ] || return 1
    [ "$(cat "/sys/class/net/$iface/carrier" 2>/dev/null)" = "1" ]
}

run_ping_check() {
    iface="$1"

    i=1
    while [ "$i" -le "$PING_RETRIES" ]; do
        log_info "Ping attempt $i/$PING_RETRIES: ping -I $iface -c $PING_COUNT -W $PING_WAIT_S $PING_TARGET"
        ping_out="$(ping -I "$iface" -c "$PING_COUNT" -W "$PING_WAIT_S" "$PING_TARGET" 2>&1)"
        ping_rc=$?

        printf '%s\n' "$ping_out" | while IFS= read -r l; do
            [ -n "$l" ] && log_info "[ping:$iface] $l"
        done

        if [ "$ping_rc" -eq 0 ]; then
            return 0
        fi

        log_warn "Ping failed for $iface (rc=$ping_rc) (attempt $i/$PING_RETRIES)"
        i=$((i + 1))
        sleep 2
    done

    return 1
}

wifi_write_wpa_conf() {
    iface="$1"
    ssid="$2"
    pass="$3"
    conf_file="/tmp/wpa_supplicant_${iface}.conf"
    {
        echo "ctrl_interface=/var/run/wpa_supplicant"
        echo "network={"
        echo " ssid=\"$ssid\""
        echo " key_mgmt=WPA-PSK"
        echo " pairwise=CCMP TKIP"
        echo " group=CCMP TKIP"
        echo " psk=\"$pass\""
        echo "}"
    } > "$conf_file"
    echo "$conf_file"
}

# Find the first available WiFi interface (wl* or wlan0), using 'ip' or 'ifconfig'.
# Prints the interface name, or returns non-zero if not found.
# Discover the most likely WiFi netdev using override, iw, sysfs markers,
# nmcli, and legacy name-based fallbacks while preserving existing behavior.
get_wifi_interface() {
    WIFI_IF=""

    if [ -n "${WIFI_IFACE:-}" ]; then
        if command -v ip >/dev/null 2>&1; then
            if ip link show "$WIFI_IFACE" >/dev/null 2>&1; then
                printf '%s\n' "$WIFI_IFACE"
                return 0
            fi
        fi
    fi

    if command -v iw >/dev/null 2>&1; then
        WIFI_IF="$(iw dev 2>/dev/null | awk '
            $1 == "Interface" && $2 !~ /^p2p-dev-/ {
                print $2
                exit
            }
        ')"
        if [ -n "$WIFI_IF" ]; then
            printf '%s\n' "$WIFI_IF"
            return 0
        fi
    fi

    for n in /sys/class/net/*; do
        [ -e "$n" ] || continue
        WIFI_IF="$(basename "$n")"

        if [ "$WIFI_IF" = "lo" ]; then
            continue
        fi

        if [ -d "$n/wireless" ] || [ -e "$n/phy80211" ]; then
            printf '%s\n' "$WIFI_IF"
            return 0
        fi
    done

    if command -v nmcli >/dev/null 2>&1; then
        WIFI_IF="$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null | awk -F: '
            $2 == "wifi" {
                print $1
                exit
            }
        ')"
        if [ -n "$WIFI_IF" ]; then
            printf '%s\n' "$WIFI_IF"
            return 0
        fi
    fi

    if command -v ip >/dev/null 2>&1; then
        WIFI_IF="$(ip -o link show 2>/dev/null | awk -F': ' '
            $2 ~ /^wlan[0-9]+$/ { print $2; exit }
            $2 ~ /^wl[[:alnum:]_.-]*$/ { print $2; exit }
            $2 ~ /^ath[[:alnum:]_.-]*$/ { print $2; exit }
        ')"
        if [ -n "$WIFI_IF" ]; then
            printf '%s\n' "$WIFI_IF"
            return 0
        fi

        if ip link show wlan0 >/dev/null 2>&1; then
            printf '%s\n' "wlan0"
            return 0
        fi
    fi

    return 1
}

# Auto-detect eMMC block device (non-removable, not UFS)
detect_emmc_partition_block() {
    if command -v lsblk >/dev/null 2>&1 && command -v udevadm >/dev/null 2>&1; then
        for part in $(lsblk -lnpo NAME,TYPE | awk '$2 == "part" {print $1}'); do
            if udevadm info --query=all --name="$part" 2>/dev/null | grep -qi "mmcblk"; then
                echo "$part"
                return 0
            fi
        done
    fi

    for part in /dev/mmcblk*p[0-9]*; do
        [ -e "$part" ] || continue
        if command -v udevadm >/dev/null 2>&1 && udevadm info --query=all --name="$part" | grep -qi "mmcblk"; then
            echo "$part"
            return 0
        fi
    done
    return 1
}

# Auto-detect UFS block device (via udev vendor info or path hint)
# storage_is_ufs <sysfs-block-path>
# Follow the block device ancestry to a bound UFS host, without udevadm.
storage_is_ufs() (
    storage_node=$(readlink -f "$1") || return 1
    while [ -n "$storage_node" ] && [ "$storage_node" != / ]; do
        storage_driver=$(readlink -f "$storage_node/driver" 2>/dev/null) || storage_driver=""
        case "${storage_driver##*/}" in
            ufshcd*|ufs-qcom)
                return 0
                ;;
        esac
        storage_node=${storage_node%/*}
    done
    return 1
)

# detect_ufs_partition_block
# Print one runtime UFS block device. Whole devices are safe for read-only I/O.
detect_ufs_partition_block() {
    for ufs_block in /sys/class/block/*; do
        [ -e "$ufs_block" ] || continue
        if storage_is_ufs "$ufs_block" && [ -b "/dev/${ufs_block##*/}" ]; then
            printf '/dev/%s\n' "${ufs_block##*/}"
            return 0
        fi
    done
    return 1
}

# storage_path_is_ufs <directory>
# Check the deepest mount containing the resolved directory. Unknown, overlay,
# tmpfs and stacked devices are deliberately not accepted as writable UFS proof.
storage_path_is_ufs() (
    storage_path=$(cd "$1" && pwd -P) || return 1
    storage_dev=$(awk -v target="$storage_path" '
        function decode(s) {
            gsub(/\\040/, " ", s)
            gsub(/\\011/, "\t", s)
            gsub(/\\134/, "\\", s)
            return s
        }
        {
            mountpoint=decode($5)
            if (mountpoint == "/" || target == mountpoint ||
                index(target, mountpoint "/") == 1) {
                if (length(mountpoint) >= longest) {
                    longest=length(mountpoint)
                    device=$3
                }
            }
        }
        END {print device}
    ' /proc/self/mountinfo) || return 1
    [ -n "$storage_dev" ] && storage_is_ufs "/sys/dev/block/$storage_dev"
)

# file_sha256 <path> [offset] [length]
# Print the SHA-256 digest of <path>, or of [length] bytes from byte [offset],
# through sha256sum, or python3 hashlib on an image without sha256sum. A
# range is read with tail -c and head -c, so a short file gives the digest of
# fewer bytes and the caller's comparison fails. Returns 1 when no digest tool
# is available or the file cannot be read.
# shellcheck disable=SC2317
file_sha256() {
    [ -r "$1" ] || return 1
    fsh_off=${2:-0}
    fsh_len=${3:-}
    if command -v sha256sum >/dev/null 2>&1; then
        if [ "$fsh_off" -eq 0 ] && [ -z "$fsh_len" ]; then
            fsh_out=$(sha256sum <"$1") || return 1
        elif [ -z "$fsh_len" ]; then
            fsh_out=$(tail -c "+$((fsh_off + 1))" "$1" | sha256sum) || return 1
        else
            fsh_out=$(tail -c "+$((fsh_off + 1))" "$1" | head -c "$fsh_len" | sha256sum) || return 1
        fi
    elif command -v python3 >/dev/null 2>&1; then
        fsh_out=$(python3 -c '
import hashlib, sys
path, off, length = sys.argv[1], int(sys.argv[2]), sys.argv[3]
left = int(length) if length else None
digest = hashlib.sha256()
with open(path, "rb") as handle:
    handle.seek(off)
    while left is None or left > 0:
        data = handle.read(1048576 if left is None else min(1048576, left))
        if not data:
            break
        digest.update(data)
        if left is not None:
            left -= len(data)
print(digest.hexdigest())
' "$1" "$fsh_off" "$fsh_len") || return 1
    else
        return 1
    fi
    fsh_out=${fsh_out%% *}
    case "$fsh_out" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    printf '%s\n' "$fsh_out"
}

# page_cache_drop
# Write dirty data back with sync, then drop the clean page cache, dentries
# and inodes by writing 3 to /proc/sys/vm/drop_caches (drop_caches_sysctl_handler
# in fs/drop_caches.c), so later reads of files on every file system reach
# their block devices. The file is writable by root only. Sets
# PAGE_CACHE_DROP_STATUS to "dropped" or to the reason the cache was not
# dropped. Returns 1 when it was not dropped.
# shellcheck disable=SC2034,SC2317 # PAGE_CACHE_DROP_STATUS is read by callers.
page_cache_drop() {
    sync
    if [ ! -w /proc/sys/vm/drop_caches ]; then
        PAGE_CACHE_DROP_STATUS="not dropped: /proc/sys/vm/drop_caches is not writable by uid $(id -u 2>/dev/null) (needs root)"
        return 1
    fi
    if ! pcd_err=$( { printf '3\n' >/proc/sys/vm/drop_caches; } 2>&1 ); then
        PAGE_CACHE_DROP_STATUS="not dropped: writing /proc/sys/vm/drop_caches failed: ${pcd_err##*: }"
        return 1
    fi
    PAGE_CACHE_DROP_STATUS=dropped
    return 0
}

# block_device_stack <name>
# Print <name> (a /sys/class/block entry such as dm-0, sda9 or mmcblk0p5),
# then every block device below it, one per line, without repeats: the whole
# disk of each partition and, recursively, the slaves of each stacked device
# (device mapper, md; a loop device is not resolved to the disk that holds
# its backing file), so a fault or I/O error on the physical disk
# under a dm-verity, dm-crypt or LVM volume can be attributed to it.
# Returns 1 when <name> is not in /sys/class/block.
# shellcheck disable=SC2317
block_device_stack() {
    [ -n "${1:-}" ] && [ -e "/sys/class/block/$1" ] || return 1
    bds_todo=$1
    bds_seen=" "
    while [ -n "$bds_todo" ]; do
        bds_cur=${bds_todo%% *}
        if [ "$bds_cur" = "$bds_todo" ]; then
            bds_todo=""
        else
            bds_todo=${bds_todo#* }
        fi
        case "$bds_seen" in
            *" $bds_cur "*) continue ;;
        esac
        bds_seen="$bds_seen$bds_cur "
        printf '%s\n' "$bds_cur"
        bds_sys=/sys/class/block/$bds_cur
        if [ -e "$bds_sys/partition" ]; then
            bds_parent=$(readlink -f "$bds_sys/.." 2>/dev/null)
            [ -n "$bds_parent" ] && [ -e "$bds_parent/dev" ] &&
                bds_todo="$bds_todo ${bds_parent##*/}"
        fi
        for bds_slave in "$bds_sys"/slaves/*; do
            [ -e "$bds_slave" ] && bds_todo="$bds_todo ${bds_slave##*/}"
        done
        bds_todo=${bds_todo# }
    done
    return 0
}

# block_device_kind <name>
# Print the kind of the /sys/class/block device <name>: ufs, mmc, usb, nvme,
# virtual (device mapper, loop, zram and other devices without a bus parent)
# or other.
# shellcheck disable=SC2317
block_device_kind() {
    bdk_sys=$(readlink -f "/sys/class/block/$1" 2>/dev/null)
    if storage_is_ufs "/sys/class/block/$1"; then
        printf 'ufs\n'
        return 0
    fi
    case "$bdk_sys" in
        /sys/devices/virtual/*) printf 'virtual\n' ;;
        */mmc_host/*) printf 'mmc\n' ;;
        */usb[0-9]*) printf 'usb\n' ;;
        */nvme/*) printf 'nvme\n' ;;
        *) printf 'other\n' ;;
    esac
}

# block_device_iostats <name>
# Print queue/iostats (1 or 0) of the request queue behind the
# /sys/class/block device <name>, the whole disk for a partition. With 0,
# requests are not accounted (no RQF_IO_STAT), so the stat counters that
# block_device_read_sectors reads do not move. Returns 1 when unreadable.
# shellcheck disable=SC2317
block_device_iostats() {
    bdi_sys=/sys/class/block/${1:-}
    [ -e "$bdi_sys/partition" ] && bdi_sys=$bdi_sys/..
    bdi_v=$(cat "$bdi_sys/queue/iostats" 2>/dev/null) || return 1
    case "$bdi_v" in
        0|1) printf '%s\n' "$bdi_v" ;;
        *) return 1 ;;
    esac
}

# storage_target_describe <dir>
# Log the storage that holds <dir> and set STORAGE_FS_TYPE (path_fs_type),
# STORAGE_BLOCK (the partition, path_block_device), STORAGE_DISK (its whole
# disk), STORAGE_STACK (block_device_stack of STORAGE_BLOCK, space separated),
# STORAGE_PHYS_DISKS (the whole disks of that stack that are not virtual),
# STORAGE_BLOCK_KIND (block_device_kind of the first physical disk, so a
# dm-verity root on UFS reports ufs; virtual when the stack has no physical
# disk; none without a block device), STORAGE_BLOCK_SYSFS and
# STORAGE_MOUNT_LINE (the /proc/mounts entry).
# Returns 1, with the reason in STORAGE_TARGET_REASON, when <dir> is on
# tmpfs, ramfs, overlay or squashfs, or no block device holds it, so file
# I/O there would not reach a storage device.
# shellcheck disable=SC2034,SC2317 # STORAGE_* are read by callers.
storage_target_describe() {
    STORAGE_TARGET_REASON=""
    STORAGE_FS_TYPE=$(path_fs_type "$1") || STORAGE_FS_TYPE=unknown
    STORAGE_BLOCK=$(path_block_device "$1") || STORAGE_BLOCK=""
    STORAGE_DISK=""
    STORAGE_STACK=""
    STORAGE_PHYS_DISKS=""
    STORAGE_BLOCK_KIND=none
    STORAGE_BLOCK_SYSFS=""
    std_path=$(CDPATH='' cd "$1" 2>/dev/null && pwd -P) || std_path=$1
    # The longest matching mount point, as path_fs_type picks it.
    STORAGE_MOUNT_LINE=$(awk -v p="$std_path" '
        {
            mp = $2
            gsub(/\\040/, " ", mp)
            if (mp == "/" || p == mp || index(p, mp "/") == 1) {
                if (length(mp) >= best) { best = length(mp); line = $0 }
            }
        }
        END { print line }
    ' /proc/mounts 2>/dev/null)
    if [ -n "$STORAGE_BLOCK" ]; then
        STORAGE_BLOCK_SYSFS=$(readlink -f "/sys/class/block/$STORAGE_BLOCK" 2>/dev/null)
        std_disk=$(readlink -f "/sys/class/block/$STORAGE_BLOCK/.." 2>/dev/null)
        if [ -n "$std_disk" ] && [ -e "$std_disk/dev" ]; then
            STORAGE_DISK=${std_disk##*/}
        else
            STORAGE_DISK=$STORAGE_BLOCK
        fi
        STORAGE_STACK=$(block_device_stack "$STORAGE_BLOCK" | tr '\n' ' ')
        STORAGE_STACK=${STORAGE_STACK% }
        [ -n "$STORAGE_STACK" ] || STORAGE_STACK=$STORAGE_BLOCK
        for std_dev in $STORAGE_STACK; do
            [ -e "/sys/class/block/$std_dev/partition" ] && continue
            std_stacked=0
            for std_slave in "/sys/class/block/$std_dev/slaves"/*; do
                [ -e "$std_slave" ] && std_stacked=1
            done
            [ "$std_stacked" -eq 1 ] && continue
            std_kind=$(block_device_kind "$std_dev")
            [ "$std_kind" = virtual ] && continue
            STORAGE_PHYS_DISKS="${STORAGE_PHYS_DISKS:+$STORAGE_PHYS_DISKS }$std_dev"
            [ "$STORAGE_BLOCK_KIND" = none ] && STORAGE_BLOCK_KIND=$std_kind
        done
        [ "$STORAGE_BLOCK_KIND" = none ] && STORAGE_BLOCK_KIND=$(block_device_kind "$STORAGE_BLOCK")
    fi
    log_info "Storage target: dir=$std_path fs=$STORAGE_FS_TYPE block=${STORAGE_BLOCK:-none} disk=${STORAGE_DISK:-none} stack=[${STORAGE_STACK:-none}] physical=[${STORAGE_PHYS_DISKS:-none}] kind=$STORAGE_BLOCK_KIND sysfs=${STORAGE_BLOCK_SYSFS:-none} mount=[$STORAGE_MOUNT_LINE]"
    case "$STORAGE_FS_TYPE" in
        tmpfs|ramfs|overlay|squashfs|unknown)
            STORAGE_TARGET_REASON="$std_path is on $STORAGE_FS_TYPE, not a writable file system on a storage device"
            return 1
            ;;
    esac
    if [ -z "$STORAGE_BLOCK" ]; then
        STORAGE_TARGET_REASON="no block device holds $std_path ($STORAGE_FS_TYPE)"
        return 1
    fi
    return 0
}

# file_write_pattern <path> <seed> <bytes> <log> <timeout-s> [append]
# Write <bytes> bytes to <path> (appending with "append"), make them durable
# and set FILE_WRITE_SHA256 to the SHA-256 of the bytes written, computed
# from the data handed to write(), not read back. With python3, the bundled
# storage_integrity_client.py writes the seeded pattern and fsyncs the file
# and its directory. Without it, /dev/urandom is copied through tee into the
# file and sha256sum, then sync runs. FILE_WRITE_METHOD names the path taken
# (client or urandom) and <log> keeps its output. Returns 1 when the write
# failed or timed out, with the reason in FILE_WRITE_REASON.
# shellcheck disable=SC2034,SC2317 # FILE_WRITE_* are read by callers.
file_write_pattern() {
    FILE_WRITE_SHA256=""
    FILE_WRITE_REASON=""
    fwp_dir=$(dirname "$4")
    if command -v python3 >/dev/null 2>&1 && [ -r "$TOOLS/storage_integrity_client.py" ]; then
        FILE_WRITE_METHOD=client
        fwp_append=""
        [ "${6:-}" = append ] && fwp_append=--append
        run_with_managed_timeout "$5" "$fwp_dir" storage-write python3 \
            "$TOOLS/storage_integrity_client.py" write --path "$1" --seed "$2" --size "$3" \
            ${fwp_append:+"$fwp_append"} >"$4" 2>&1
        fwp_rc=$?
        FILE_WRITE_SHA256=$(sed -n 's/^WRITE .* sha256=\([0-9a-f]*\).*/\1/p' "$4")
    elif command -v sha256sum >/dev/null 2>&1; then
        FILE_WRITE_METHOD=urandom
        fwp_before=0
        if [ "${6:-}" = append ] && [ -f "$1" ]; then
            fwp_before=$(wc -c <"$1" | tr -d ' ')
        fi
        # The pipeline status is sha256sum's, so tee reports its own status
        # and the size written is checked below: a short or failed write
        # (ENOSPC, EIO) is a write failure, not a later data mismatch.
        # shellcheck disable=SC2016 # The child shell expands its own arguments.
        run_with_managed_timeout "$5" "$fwp_dir" storage-write sh -c '
            { head -c "$1" /dev/urandom; } | {
                if [ "$3" = append ]; then tee -a "$2"; else tee "$2"; fi
                echo "tee rc=$?" >&2
            } | sha256sum
        ' sh "$3" "$1" "${6:-}" >"$4" 2>&1
        fwp_rc=$?
        sync
        FILE_WRITE_SHA256=$(awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 { print $1; exit }' "$4")
        fwp_size=""
        if grep -q '^tee rc=0$' "$4" && [ -f "$1" ]; then
            fwp_size=$(wc -c <"$1" 2>/dev/null | tr -d ' ')
        fi
        if ! grep -q '^tee rc=0$' "$4"; then
            [ "$fwp_rc" -ne 0 ] || fwp_rc=1
        elif [ "${fwp_size:-0}" != $((fwp_before + $3)) ]; then
            printf 'size after write: %s, expected %s\n' "${fwp_size:-unreadable}" "$((fwp_before + $3))" >>"$4"
            [ "$fwp_rc" -ne 0 ] || fwp_rc=1
        fi
    else
        FILE_WRITE_METHOD=none
        FILE_WRITE_REASON="neither python3 nor sha256sum is available to write and digest the file"
        return 1
    fi
    if [ "$fwp_rc" -ne 0 ] || [ -z "$FILE_WRITE_SHA256" ]; then
        FILE_WRITE_REASON="write of $3 bytes to $1 failed (rc=$fwp_rc$([ "$fwp_rc" -eq 124 ] && printf ', timed out after %ss' "$5")): $(grep -vE '^[0-9a-f]{64} ' "$4" 2>/dev/null | tail -n 3 | tr '\n' ' ')"
        return 1
    fi
    return 0
}

# file_sha256_direct <path> <log> <timeout-s>
# Read <path> with O_DIRECT, bypassing the page cache, and set
# FILE_DIRECT_SHA256 to its SHA-256. Uses the bundled
# storage_integrity_client.py with a page-aligned buffer, else
# "dd iflag=direct" piped to sha256sum. <log> keeps the output.
# Returns 0 with the digest, 1 when the read failed (FILE_DIRECT_REASON), 3
# when O_DIRECT is not available: the file system rejects it with EINVAL
# (do_dentry_open without FMODE_CAN_ODIRECT) or no tool can request it.
# shellcheck disable=SC2034,SC2317 # FILE_DIRECT_* are read by callers.
file_sha256_direct() {
    FILE_DIRECT_SHA256=""
    FILE_DIRECT_REASON=""
    fsd_dir=$(dirname "$2")
    if command -v python3 >/dev/null 2>&1 && [ -r "$TOOLS/storage_integrity_client.py" ]; then
        run_with_managed_timeout "$3" "$fsd_dir" storage-direct python3 \
            "$TOOLS/storage_integrity_client.py" hash --path "$1" --direct >"$2" 2>&1
        fsd_rc=$?
        if [ "$fsd_rc" -eq 3 ]; then
            FILE_DIRECT_REASON=$(grep -m 1 '^UNSUPPORTED ' "$2")
            return 3
        fi
        FILE_DIRECT_SHA256=$(sed -n 's/^HASH .* sha256=\([0-9a-f]*\).*/\1/p' "$2")
    elif command -v sha256sum >/dev/null 2>&1; then
        if ! dd if="$1" of=/dev/null bs=4096 count=1 iflag=direct >"$2" 2>&1; then
            # Only a rejected O_DIRECT open (EINVAL) or a dd without the
            # direct flag means unsupported; an I/O error is a failure.
            if grep -qiE 'Invalid argument|invalid (input )?flag|unknown (operand|flag|iflag)|bad iflag|iflag' "$2" &&
               ! grep -qiE 'Input/output error|No space|Read-only|No such file|Permission denied' "$2"; then
                FILE_DIRECT_REASON="dd iflag=direct is not available: $(tail -n 1 "$2")"
                return 3
            fi
            FILE_DIRECT_REASON="O_DIRECT read of $1 failed: $(tail -n 1 "$2")"
            return 1
        fi
        # shellcheck disable=SC2016 # The child shell expands its own arguments.
        run_with_managed_timeout "$3" "$fsd_dir" storage-direct sh -c \
            'dd if="$1" bs=1048576 iflag=direct 2>"$2" | sha256sum' sh "$1" "$2.dd" >"$2" 2>&1
        fsd_rc=$?
        cat "$2.dd" >>"$2" 2>/dev/null
        if grep -q '^dd: ' "$2.dd" 2>/dev/null; then
            fsd_rc=1
        fi
        FILE_DIRECT_SHA256=$(awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 { print $1; exit }' "$2")
    else
        FILE_DIRECT_REASON="neither python3 nor sha256sum is available for an O_DIRECT read"
        return 3
    fi
    if [ "$fsd_rc" -ne 0 ] || [ -z "$FILE_DIRECT_SHA256" ]; then
        FILE_DIRECT_REASON="O_DIRECT read of $1 failed (rc=$fsd_rc): $(tail -n 2 "$2" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    return 0
}

# file_page_cache_drop <log> <file...>
# Make the next reads of the existing <file>s reach their device: drop the
# whole page cache with page_cache_drop (root), else fdatasync each file and
# drop its pages with POSIX_FADV_DONTNEED through the bundled client. Sets
# FILE_CACHE_DROP_MODE to drop_caches, fadvise or none, and logs which one
# was used and why. <log> keeps the client output. Returns 1 when neither
# could run, so later reads may be served from memory.
# shellcheck disable=SC2034,SC2317 # FILE_CACHE_DROP_MODE is read by callers.
file_page_cache_drop() {
    fpcd_log=$1
    shift
    if page_cache_drop; then
        FILE_CACHE_DROP_MODE=drop_caches
        return 0
    fi
    if command -v python3 >/dev/null 2>&1 && [ -r "$TOOLS/storage_integrity_client.py" ]; then
        fpcd_n=$#
        while [ "$fpcd_n" -gt 0 ]; do
            [ -f "$1" ] && set -- "$@" --path "$1"
            shift
            fpcd_n=$((fpcd_n - 1))
        done
        if [ "$#" -gt 0 ] &&
           python3 "$TOOLS/storage_integrity_client.py" evict "$@" >"$fpcd_log" 2>&1; then
            FILE_CACHE_DROP_MODE=fadvise
            log_info "Page cache $PAGE_CACHE_DROP_STATUS; dropped the files' pages with POSIX_FADV_DONTNEED instead"
            return 0
        fi
        log_file_with_label EVICT "$fpcd_log"
    fi
    FILE_CACHE_DROP_MODE=none
    log_warn "Page cache $PAGE_CACHE_DROP_STATUS and no per-file eviction was possible: reads may be served from memory"
    return 1
}

# Kernel code on the file write, writeback, read and block I/O paths, for
# kernel_fault_report in storage_kernel_log_check, which matches it anywhere
# in a fault header or stack line, case-insensitively. Each name is anchored
# to a whole symbol (optional leading underscores, then a prefix family such
# as ext4_* or one exact function), or to a source path in the header, so
# symbols of other drivers that merely contain "wb_" or "truncate_", such as
# dpu_encoder_phys_wb_* or shmem_truncate_range, are not attributed.
STORAGE_FAULT_MODULES='(^|[^[:alnum:]_])_*((ext4|jbd2|f2fs|btrfs|xfs|iomap|blk|blkdev|bio|scsi|sd|ufshcd|ufs_qcom|sdhci|sdhci_msm|cqhci|mmc|mmc_blk)_[[:alnum:]_]*|submit_bio[[:alnum:]_]*|generic_perform_write|vfs_fsync_range|vfs_fsync|do_fsync|wb_workfn|wb_writeback|wb_do_writeback|writeback_sb_inodes|writeback_inodes_wb|writeback_single_inode|do_writepages|truncate_inode_pages|truncate_inode_pages_range|truncate_pagecache|filemap_read|filemap_write_and_wait_range|filemap_fdatawrite_wbc|filemap_fdatawrite_range|filemap_fdatawrite|file_write_and_wait_range|invalidate_mapping_pages|drop_pagecache_sb)([^[:alnum:]_]|$)|(^|[[:space:]])(fs/(ext4|jbd2|f2fs|btrfs|xfs|iomap)|block|drivers/(ufs|mmc|scsi))/'
# Block layer and file system error messages.
STORAGE_ERROR_ERE='I/O error|critical (medium|target|space allocation|nexus|transport) error|EXT4-fs (error|warning)|EXT4-fs.*(corrupt|checksum)|JBD2: .*(error|abort)|Aborting journal|F2FS-fs.*(error|inconsistent|corrupt|Need to run fsck)|BTRFS (error|critical)|BTRFS.*csum failed|XFS.*([Cc]orrupt|metadata I/O error)|Remounting filesystem read-only'
# Storage host messages with an error word, which may concern another device.
STORAGE_HOST_ERROR_ERE='(ufshcd|ufs-qcom|ufs_qcom|sdhci|mmc[0-9]+:|mmcblk[0-9]+|scsi |sd [0-9]).*([Ee]rr|[Ff]ail|[Tt]imeout|[Aa]bort|CRC|reset)'

# storage_kernel_log_check <mark> <out-dir> <block-name> [what]
# Check the kernel log written since kernel_log_mark printed <mark> for
# storage faults and errors of <block-name> (for example sda9 or mmcblk0p5,
# as path_block_device prints it). Fault blocks on the file system and block
# paths (STORAGE_FAULT_MODULES) and STORAGE_ERROR_ERE lines that name the
# partition, its disk or a device below it (block_device_stack, for example
# the UFS disk under a dm-verity root) count. Other block or file system errors and storage
# host error messages are logged as a warning and do not count, because they
# can concern another device. Lines are selected with
# kernel_log_select_lines. Evidence goes to <out-dir>: kernel-window.log,
# kernel-faults.log, storage-error-lines.log, storage-errors.log and
# storage-other-errors.log, and the counted lines are replayed on stdout.
# Returns 0 when something counted, 1 for a clean window and 2 when the
# kernel log cannot be read.
# shellcheck disable=SC2317
storage_kernel_log_check() {
    sklc_what=${4:-the storage test}
    kernel_log_since "$1" "$2/kernel-window.log" 2>/dev/null || return 2
    [ "$KERNEL_LOG_SINCE_STATUS" = exact ] ||
        log_warn "Kernel log window start is $KERNEL_LOG_SINCE_STATUS, the whole retained log was checked"
    sklc_found=1
    kernel_fault_report "$2/kernel-window.log" "$STORAGE_FAULT_MODULES" "$2" "$sklc_what"
    case $? in
        0) sklc_found=0 ;;
        2) return 2 ;;
    esac
    sklc_names=$3
    if [ -n "$3" ] && sklc_stack=$(block_device_stack "$3"); then
        sklc_names=$(printf '%s\n' "$sklc_stack" | tr '\n' '|')
        sklc_names=${sklc_names%|}
    fi
    sklc_dev="(^|[^[:alnum:]_])(${sklc_names:-no-block-device})([^[:alnum:]_]|\$)"
    kernel_log_select_lines "$2/kernel-window.log" "$STORAGE_ERROR_ERE" >"$2/storage-error-lines.log"
    grep -E -- "$sklc_dev" "$2/storage-error-lines.log" >"$2/storage-errors.log"
    {
        grep -vE -- "$sklc_dev" "$2/storage-error-lines.log"
        kernel_log_select_lines "$2/kernel-window.log" "$STORAGE_HOST_ERROR_ERE" "$2/storage-error-lines.log"
    } >"$2/storage-other-errors.log"
    if [ -s "$2/storage-other-errors.log" ]; then
        log_warn "Storage messages not naming ${sklc_names:-the device} were logged during $sklc_what and are not counted, see $2/storage-other-errors.log"
        log_file_with_label_escaped STORAGE-OTHER "$2/storage-other-errors.log" 20
    fi
    if [ -s "$2/storage-errors.log" ]; then
        log_file_with_label_escaped STORAGE-ERROR "$2/storage-errors.log" 40
        sklc_found=0
    fi
    return "$sklc_found"
}

# rng_restore_selection
# Restore only the RNG selection changed by this test and report failure.
rng_restore_selection() {
    [ "${RNG_CHANGED:-0}" = 1 ] || return 0
    if ! printf '%s\n' "$RNG_PREVIOUS" >"$RNG_CURRENT_PATH" ||
       [ "$(cat "$RNG_CURRENT_PATH")" != "$RNG_PREVIOUS" ]; then
        log_fail "Failed to restore RNG selection to $RNG_PREVIOUS"
        return 1
    fi
    RNG_CHANGED=0
    log_info "Restored RNG selection: $RNG_PREVIOUS"
}

# rng_cleanup
# Cancel test-owned work before restoring RNG state on normal or signal exit.
rng_cleanup() {
    managed_timeout_cancel_bounded 2
    if ! rng_restore_selection; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
}

# Extended regex for the first line of a kernel fault block, as
# kernel_log_filter_faults starts one, for counting and quoting blocks.
KERNEL_FAULT_HEADER_ERE='(BUG:|WARNING:|Oops[: -]|Internal error:|Kernel panic|kernel BUG at|Unable to handle|Unhandled fault|invalid opcode:|watchdog: BUG:|.*detected hard LOCKUP|rcu: INFO:|rcu:.*detected stall|INFO: rcu_.*detected stall|INFO: task .* blocked for more than|SError Interrupt|UBSAN:|refcount_t:|.*: Unhandled context fault:)'

# kernel_log_is_module_list <text>
# Return 0 when <text> holds only what print_modules() prints after
# "Modules linked in:": module names with optional taint or state flags in
# parentheses, "Unloaded tainted modules:" entries "name(flags):count" and
# one final "[last unloaded: name(flags)]". Module names use underscores, so
# most other messages ("usb 1-1: ...", "qcom-pcie ...: ...") and stack frames
# ("func+0x10/0x20") are rejected. A line of plain words can still pass, which
# is harmless: an accepted line never attributes a block.
kernel_log_is_module_list() (
    set -f
    klml_state=module
    klml_seen=0
    for klml_tok in $1; do
        case "$klml_state:$klml_tok" in
            module:\[last) klml_state=last; continue ;;
            last:unloaded:) klml_state=lastname; continue ;;
            lastname:*\]) klml_tok=${klml_tok%]}; klml_state=last_done ;;
            module:modules:) klml_seen=1; continue ;;
            module:*) ;;
            *) exit 1 ;;
        esac
        klml_name=${klml_tok%%[(]*}
        klml_rest=${klml_tok#"$klml_name"}
        case "$klml_name" in
            ''|*[!A-Za-z0-9_]*) exit 1 ;;
        esac
        case "$klml_rest" in
            '') ;;
            \(*\)|\(*\):*)
                klml_flags=${klml_rest#\(}
                klml_flags=${klml_flags%%\)*}
                klml_count=${klml_rest#*\)}
                case "$klml_flags" in
                    *[!A-Z+-]*) exit 1 ;;
                esac
                case "$klml_count" in
                    '') ;;
                    :*[!0-9]*|:) exit 1 ;;
                    :*) ;;
                    *) exit 1 ;;
                esac
                ;;
            *) exit 1 ;;
        esac
        klml_seen=1
    done
    [ "$klml_seen" -eq 1 ] && { [ "$klml_state" = module ] || [ "$klml_state" = last_done ]; }
)

# kernel_log_filter_faults SNAPSHOT MODULE_REGEX [EXCLUDE_REGEX] [OTHER_OUT] [TASK_REGEX] [HEADS_OUT]
# Print retained kernel fault blocks attributed to the selected module through
# their header, stack symbols or Workqueue work function. Ignore unrelated
# module lists and later logs. A block starts at an oops, BUG, WARNING, panic,
# kernel abort or SError, soft or hard lockup, RCU stall, hung task, UBSAN or
# refcount report, or SMMU context fault. The outcome of an open fault on the
# same thread joins its block: a panic, the Oops after an abort or BUG line, the
# WARNING after a refcount_t report. Wrapped module lists, a UBSAN description
# and the stalled CPU's NMI backtrace of an RCU stall or hard lockup stay in the
# block; lockdep lock lists and other CPUs' backtraces are kept as evidence but
# never attribute it. When OTHER_OUT is given, every other fault block that
# EXCLUDE_REGEX does not drop is appended to it, block by block, so callers can
# report unrelated faults without counting them.
# When TASK_REGEX is given, a block is also attributed when the task that
# raised it matches TASK_REGEX as a whole, so a caller can count the faults of
# its own processes: <name> of a hung task header "INFO: task <name>:<pid>
# blocked", or the "Comm: <name>" of the block's CPU line when no stack frame
# shows interrupt or softirq context. A CPU stall or lockup report, which the
# timer interrupt prints, still counts through hard interrupt frames, but not
# through softirq frames.
# When HEADS_OUT is given, the first line of every printed block is appended to
# it, one line per block, so a caller can count blocks: a joined outcome line
# or a header word inside a block never opens one.
# Accept optional timestamp/thread prefixes, preserving the original evidence.
# Use image-provided shell and grep, without reading the kernel or changing state.
kernel_log_filter_faults() (
    kff_snapshot="$1"
    kff_module="$2"
    kff_exclude="${3:-}"
    kff_other="${4:-}"
    kff_task="${5:-}"
    kff_heads="${6:-}"
    [ -r "$kff_snapshot" ] || exit 1
    kff_block=""
    kff_matched=0
    kff_taskhit=0
    kff_irq=0
    kff_thread=""
    kff_count=0
    kff_kind=""
    kff_modwrap=0
    kff_noattr=0

    while IFS= read -r kff_raw || [ -n "$kff_raw" ]; do
        kff_text="$kff_raw"
        kff_line_thread=""
        while :; do
            kff_text=${kff_text#"${kff_text%%[![:space:]]*}"}
            case "$kff_text" in
                \[*\]*)
                    kff_prefix=${kff_text%%]*}
                    kff_prefix=${kff_prefix#\[}
                    kff_prefix=${kff_prefix#"${kff_prefix%%[![:space:]]*}"}
                    case "$kff_prefix" in
                        T[0-9]*|C[0-9]*)
                            kff_line_thread="$kff_prefix"
                            ;;
                    esac
                    kff_text=${kff_text#*]}
                    ;;
                *)
                    break
                    ;;
            esac
        done
        kff_header=0
        kff_frame=0
        kff_context=0
        kff_join=0
        case "$kff_text" in
            BUG:*|WARNING:*|Oops:*|Oops\ -*|Internal\ error:*|Kernel\ panic*|kernel\ BUG\ at*|\
            Unable\ to\ handle*|Unhandled\ fault*|invalid\ opcode:*|\
            watchdog:\ BUG:*|*detected\ hard\ LOCKUP*|\
            rcu:\ INFO:*|rcu:*detected\ stall*|INFO:\ rcu_*detected\ stall*|\
            INFO:\ task\ *blocked\ for\ more\ than*|\
            SError\ Interrupt*|UBSAN:*|refcount_t:*|*:\ Unhandled\ context\ fault:*)
                kff_header=1
                # The outcome of an open fault on the same thread belongs to it:
                # the panic after any fault, the Oops after its abort or BUG
                # line, the WARNING after a refcount_t report. The joined line
                # can attribute the block like a stack frame.
                case "$kff_kind:$kff_text" in
                    ?*:Kernel\ panic*|Unable\ to\ handle*:Internal\ error:*|\
                    kernel\ BUG\ at*:Internal\ error:*|refcount_t:*:WARNING:*)
                        kff_join=1
                        ;;
                esac
                if [ "$kff_join" -eq 1 ] && [ -n "$kff_block" ] &&
                   { [ -z "$kff_thread" ] || [ -z "$kff_line_thread" ] ||
                     [ "$kff_thread" = "$kff_line_thread" ]; }; then
                    kff_header=0
                    kff_frame=1
                fi
                ;;
            Workqueue:*)
                # Names the work function: attribution like a stack frame.
                kff_frame=1
                ;;
            *+0x*|*+0X*|pc\ :*|lr\ :*|PC\ is\ at*|LR\ is\ at*)
                kff_frame=1
                ;;
            Call\ trace:*|Call\ Trace:*)
                kff_context=1
                ;;
            in_atomic\(\):*|preempt_count:*|RCU\ nest\ depth:*|\
            Preemption\ disabled\ at:*|CPU:*|Hardware\ name:*|\
            Tainted:*|Not\ tainted*|Stopper:*|Read\ of\ size*|Write\ of\ size*|\
            Modules\ linked\ in:*|pstate:*|sp\ :*|x[0-9]*|r[0-9]*|\
            Mem\ abort\ info:*|Data\ abort\ info:*|ESR\ =*|EC\ =*|SET\ =*|FSC\ =*|\
            EA\ =*|ISV\ =*|ISS\ =*|CM\ =*|GCS\ =*|user\ pgtable:*|swapper\ pgtable:*|\
            user\ address*|pgd=*|\
            Code:*|---\[\ end\ trace*|---\[\ end\ Kernel\ panic*|note:*|\
            Kernel\ Offset:*|PHYS_OFFSET:*|CPU\ features:*|Memory\ Limit:*|\
            SMP:\ stopping*|irq\ event\ stamp:*|hardirqs\ last*|softirqs\ last*|\
            task:*|\"echo\ 0*|INFO:\ task\ *is\ blocked\ on*|\
            INFO:\ lockdep*|Showing\ all\ locks*|*lock*held\ by*|\
            rcu:*|\(detected\ by*|Task\ dump\ for*|Sending\ NMI*|NMI\ backtrace*|\
            Exception\ stack*|'<TASK>'|'</TASK>')
                kff_context=1
                ;;
        esac
        # The stalled CPU of an RCU stall or hard lockup prints its own
        # backtrace under its own caller prefix: follow that CPU.
        if [ -n "$kff_block" ] && [ "$kff_header" -eq 0 ]; then
            case "$kff_kind:$kff_text" in
                rcu:*:NMI\ backtrace\ for\ cpu*|INFO:\ rcu_*:NMI\ backtrace\ for\ cpu*|\
                *LOCKUP*:NMI\ backtrace\ for\ cpu*)
                    kff_thread="$kff_line_thread"
                    ;;
            esac
        fi
        # A new fault closes the current block. Other interleaved task output
        # cannot attribute its module or stack to the current fault.
        if [ "$kff_header" -eq 0 ] && [ -n "$kff_block" ] && [ -n "$kff_thread" ] &&
           [ -n "$kff_line_thread" ] && [ "$kff_thread" != "$kff_line_thread" ]; then
            continue
        fi
        if [ -n "$kff_block" ] && [ "$kff_header" -eq 0 ]; then
            # A wrapped module list continues on lines of module names until
            # the next part of the report: the CPU line, the register or stack
            # dump, "Preemption disabled at:" or the irq event stamp lines.
            # Any other line printed inside the list, such as another task's
            # message without a caller prefix, is neither evidence nor the end
            # of the block, and its symbols cannot attribute the block.
            if [ "$kff_modwrap" -eq 1 ]; then
                case "$kff_text" in
                    CPU:*|Hardware\ name:*|pc\ :*|PC\ is\ at*|Call\ trace:*|\
                    Call\ Trace:*|CR2:*|---\[\ end\ trace*|\
                    Preemption\ disabled\ at:*|irq\ event\ stamp:*|\
                    hardirqs\ last*|softirqs\ last*|Sending\ NMI*)
                        kff_modwrap=0
                        ;;
                    *)
                        if [ "$kff_join" -eq 1 ]; then
                            kff_modwrap=0
                        elif kernel_log_is_module_list "$kff_text"; then
                            kff_frame=0
                            kff_context=1
                        else
                            continue
                        fi
                        ;;
                esac
            fi
            # A UBSAN or refcount_t report describes the error on the line
            # after its header.
            if [ "$kff_frame" -eq 0 ] && [ "$kff_context" -eq 0 ] &&
               [ "$kff_count" -eq 1 ]; then
                case "$kff_kind" in
                    UBSAN:*|refcount_t:*) kff_context=1 ;;
                esac
            fi
            case "$kff_text" in
                Modules\ linked\ in:*) kff_modwrap=1 ;;
            esac
            # Lock lists and other CPUs' backtraces name the code that other
            # tasks run: keep them as evidence, never attribute.
            case "$kff_kind:$kff_text" in
                rcu:*:Sending\ NMI*|INFO:\ rcu_*:Sending\ NMI*|*LOCKUP*:Sending\ NMI*|\
                rcu:*:NMI\ backtrace\ for\ cpu*|INFO:\ rcu_*:NMI\ backtrace\ for\ cpu*|\
                *LOCKUP*:NMI\ backtrace\ for\ cpu*)
                    ;;
                *:Showing\ all\ locks*|*:Sending\ NMI*|*:NMI\ backtrace*)
                    kff_noattr=1
                    ;;
            esac
            if [ "$kff_noattr" -eq 1 ] && [ "$kff_frame" -eq 1 ]; then
                kff_frame=0
                kff_context=1
            fi
        fi
        if [ -n "$kff_block" ] &&
           { [ "$kff_header" -eq 1 ] ||
             { [ "$kff_frame" -eq 0 ] && [ "$kff_context" -eq 0 ]; }; }; then
            if [ "$kff_taskhit" -eq 1 ] && [ "$kff_irq" -eq 0 ]; then
                kff_matched=1
            fi
            if [ "$kff_matched" -eq 1 ]; then
                printf '%s\n' "$kff_block"
                [ -z "$kff_heads" ] || printf '%s\n' "${kff_block%%
*}" >>"$kff_heads"
            elif [ -n "$kff_other" ]; then
                printf '%s\n' "$kff_block" >>"$kff_other"
            fi
            kff_block=""
            kff_matched=0
            kff_taskhit=0
            kff_irq=0
            kff_thread=""
            kff_count=0
            kff_kind=""
            kff_modwrap=0
            kff_noattr=0
        fi
        if [ "$kff_header" -eq 1 ]; then
            if [ -n "$kff_exclude" ] &&
               printf '%s\n' "$kff_raw" | grep -qiE -- "$kff_exclude"; then
                continue
            fi
            kff_block="$kff_raw"
            if printf '%s\n' "$kff_raw" | grep -qiE -- "$kff_module"; then
                kff_matched=1
            fi
            if [ -n "$kff_task" ] && [ "$kff_matched" -eq 0 ]; then
                case "$kff_text" in
                    INFO:\ task\ *:*\ blocked\ for\ more\ than*)
                        kff_comm=${kff_text#INFO: task }
                        kff_comm=${kff_comm%% blocked for more than*}
                        if printf '%s\n' "${kff_comm%:*}" | grep -qE -- "^($kff_task)\$"; then
                            kff_matched=1
                        fi
                        ;;
                esac
            fi
            kff_thread="$kff_line_thread"
            kff_count=1
            kff_kind="$kff_text"
        elif [ -n "$kff_block" ]; then
            kff_keep=0
            if [ "$kff_count" -lt 128 ]; then
                kff_keep=1
            fi
            if [ "$kff_frame" -eq 1 ] && [ "$kff_matched" -eq 0 ] &&
               printf '%s\n' "$kff_raw" | grep -qiE -- "$kff_module"; then
                kff_matched=1
                kff_keep=1
            fi
            # The task on the block's own CPU line, never on the CPU lines
            # of lock lists or other CPUs' backtraces. A fault raised in
            # interrupt context names the task it interrupted, so a block
            # with an interrupt or softirq frame is not attributed this way.
            # A CPU stall or lockup report keeps it through hard interrupt
            # frames only: the timer interrupt prints those by design, about
            # the task that held the CPU. A softirq frame in such a report
            # means the CPU was stuck in softirq work, not in the task.
            if [ -n "$kff_task" ] && [ "$kff_matched" -eq 0 ]; then
                case "$kff_text" in
                    CPU:*\ Comm:\ *)
                        kff_comm=${kff_text#* Comm: }
                        if [ "$kff_noattr" -eq 0 ] &&
                           printf '%s\n' "${kff_comm%% *}" | grep -qE -- "^($kff_task)\$"; then
                            kff_taskhit=1
                            kff_keep=1
                        fi
                        ;;
                    *handle_softirqs+0x*|*__do_softirq+0x*|'<SOFTIRQ>')
                        kff_irq=1
                        ;;
                    *_64_irq+0x*|*_64_fiq+0x*|*irq_exit*+0x*|*handle_irq*+0x*|\
                    *call_on_irq_stack+0x*|*do_interrupt_handler+0x*|'<IRQ>'|'<NMI>')
                        case "$kff_kind" in
                            rcu:*|INFO:\ rcu_*|watchdog:\ BUG:*|*LOCKUP*) ;;
                            *) kff_irq=1 ;;
                        esac
                        ;;
                esac
            fi
            # Bound retained context, still inspect every later stack symbol
            # and retain the one that proves attribution. Full input is saved.
            if [ "$kff_keep" -eq 1 ]; then
                kff_block="$kff_block
$kff_raw"
            fi
            kff_count=$((kff_count + 1))
        fi
    done <"$kff_snapshot"
    if [ "$kff_taskhit" -eq 1 ] && [ "$kff_irq" -eq 0 ]; then
        kff_matched=1
    fi
    if [ -n "$kff_block" ] && [ "$kff_matched" -eq 1 ]; then
        printf '%s\n' "$kff_block"
        [ -z "$kff_heads" ] || printf '%s\n' "${kff_block%%
*}" >>"$kff_heads"
    elif [ -n "$kff_block" ] && [ -n "$kff_other" ]; then
        printf '%s\n' "$kff_block" >>"$kff_other"
    fi
    exit 0
)

# kernel_log_split_faults <kernel-log> <module-regex> <attributed-out> <other-out> [exclude-regex] [task-regex]
# Split the fault blocks of <kernel-log> (kernel_log_filter_faults) block by
# block: those attributed to <module-regex> through their header, stack symbols
# or work function, or to [task-regex] through the task that raised them, go
# to <attributed-out>, every other fault block to
# <other-out>. A suite fails on faults in the paths it exercises and reports the
# rest without counting them. Both outputs are truncated first. Returns 0 when
# an attributed fault was found, 1 when none was, 2 when the log is unreadable
# or an output cannot be written.
# shellcheck disable=SC2317
kernel_log_split_faults() {
    # A redirection error on ":" would exit a POSIX shell, printf only fails.
    printf '' 2>/dev/null >"$3" || return 2
    printf '' 2>/dev/null >"$4" || return 2
    [ -r "$1" ] || return 2
    kernel_log_filter_faults "$1" "$2" "${5:-}" "$4" "${6:-}" >"$3" 2>/dev/null || return 2
    [ -s "$3" ] && return 0
    return 1
}

# kernel_fault_report <kernel-log> <module-regex> <out-dir> [what] [exclude-regex] [task-regex]
# Split the fault blocks of <kernel-log> into <out-dir>/kernel-faults.log
# (attributed to <module-regex>, or raised by a [task-regex] task) and
# <out-dir>/kernel-other-faults.log with
# kernel_log_split_faults, and log both: attributed blocks as KERNEL-FAULT lines
# for the caller's FAIL, other blocks as a warning with their fault-line count
# and first header, never counted. [what] names the exercised path in the messages.
# Returns 0 when an attributed fault was found, 1 when none was, 2 when the log
# is unreadable, so a clean result cannot be claimed.
# shellcheck disable=SC2317
kernel_fault_report() {
    kfr_what=${4:-the test}
    kernel_log_split_faults "$1" "$2" "$3/kernel-faults.log" "$3/kernel-other-faults.log" "${5:-}" "${6:-}"
    kfr_rc=$?
    if [ "$kfr_rc" -eq 2 ]; then
        log_warn "Kernel fault blocks during $kfr_what could not be checked: $1 is unreadable"
        return 2
    fi
    if [ -s "$3/kernel-other-faults.log" ]; then
        kfr_n=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$3/kernel-other-faults.log" 2>/dev/null) || kfr_n=0
        kfr_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$3/kernel-other-faults.log" 2>/dev/null | cut -c1-200)
        log_warn "Kernel faults outside the paths of $kfr_what were logged and are not counted ($kfr_n fault header line(s)), first: $kfr_first, see $3/kernel-other-faults.log"
        log_file_with_label_escaped KERNEL-OTHER-FAULT "$3/kernel-other-faults.log" 20
    fi
    if [ "$kfr_rc" -eq 0 ]; then
        log_file_with_label_escaped KERNEL-FAULT "$3/kernel-faults.log" 60
        return 0
    fi
    log_info "No kernel fault was attributed to $kfr_what"
    return 1
}

# kernel_log_filter_instance_faults <snapshot> <module-regex> <identity-regex> <selected-id>
# Reuse captured fault blocks, excluding only blocks explicitly owned by siblings.
# Unassigned driver faults remain visible. No new kernel read occurs.
kernel_log_filter_instance_faults() (
    klif_blocks=$(kernel_log_filter_faults "$1" "$2") || return 1
    printf '%s\n' "$klif_blocks" | awk -v identity="$3" -v selected="$4" -v headers="^$KERNEL_FAULT_HEADER_ERE" '
        function emit() {
            if (block != "" && (!named || matched)) print block
            block=""; named=0; matched=0
        }
        {
            text=$0
            sub(/^[[:space:]]*/, "", text)
            while (text ~ /^\[[^]]*\]/) {
                sub(/^\[[^]]*\][[:space:]]*/, "", text)
            }
            if (text ~ headers) emit()
            if ($0 == "" && block == "") next
            # BusyBox awk parses "block (" as a function call.
            if (block == "") block = $0; else block = block "\n" $0
            rest=$0
            while (match(rest, identity)) {
                id=substr(rest, RSTART, RLENGTH)
                named=1
                if (id == selected) matched=1
                rest=substr(rest, RSTART+RLENGTH)
            }
        }
        END { emit() }
    '
)

# probe_classify_kernel_failures <result-directory>
# Classify one retained probe snapshot, preserving genuine kernel fault blocks.
# Reuse the connectivity/BT lookup contracts only with observed runtime readiness.
# Source lib_connectivity.sh and lib_bluetooth.sh first. No kernel read, package
# operation, radio mutation or service startup occurs. All artifacts stay in the
# supplied CWD run directory. Return 0 for faults, 1 for clean, 2 for unavailable
# evidence or classification failure. Raw snapshot/scanner files remain intact.
probe_classify_kernel_failures() (
    pckf_dir="$1"
    pckf_snapshot="$pckf_dir/dmesg_snapshot.log"
    pckf_pending="$pckf_dir/probe_remaining.log"
    pckf_filtered="$pckf_dir/probe_filtered.log"
    pckf_warnings="$pckf_dir/probe_warnings.log"
    pckf_failures="$pckf_dir/probe_failures.log"
    for pckf_file in probe_candidates.log probe_remaining.log probe_filtered.log \
        probe_warnings.log probe_failures.log probe_fault_blocks.log \
        wifi_regulatory_warnings.log probe_bt_adapters.list probe_runtime.tsv; do
        : >"$pckf_dir/$pckf_file" || return 2
    done
    [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ] || return 2
    [ -s "$pckf_snapshot" ] && [ -r "$pckf_snapshot" ] || return 2
    command -v wifi_filter_regulatory_warnings >/dev/null 2>&1 || return 2
    command -v bt_firmware_fallback_pattern >/dev/null 2>&1 || return 2

    # Faults stay independent of optional lookup classification. A later bound
    # driver or success marker cannot erase a BUG, oops or fault stack.
    kernel_log_filter_faults "$pckf_snapshot" '.*' \
        >"$pckf_dir/probe_fault_blocks.log" || return 2
    pckf_pattern='(failed to (probe|instantiate)|'\
'probe of .* failed|probe with driver .* failed|deferred probe timeout, ignoring dependency|'\
'Direct firmware load .* failed|tplg firmware loading .* failed|ASoC error|'\
'unprobe failed|failed to remove .* driver|component bind error|component unbind error|'\
'Driver .* failed|cannot register device driver|register_component error|'\
'sound: ASoC: failed|load_firmware failed|request_firmware failed|device_add failed|'\
'platform device_add failed|Cannot register component|bind failed|'\
'lookup_component error|failed to add machine driver|QCA Failed to request file|'\
'cfg80211:.*regulatory[.]db.*(failed|malformed|invalid)|cfg80211: failed to load regulatory[.]db)'
    grep -Ei "$pckf_pattern" "$pckf_snapshot" >"$pckf_dir/probe_candidates.log"
    pckf_status=$?
    case "$pckf_status" in
        0|1)
            ;;
        *)
            return 2
            ;;
    esac
    wifi_filter_regulatory_warnings "$pckf_dir/probe_candidates.log" \
        "$pckf_dir/wifi_regulatory_warnings.log" >"$pckf_pending" || return 2
    if [ -s "$pckf_dir/wifi_regulatory_warnings.log" ]; then
        pckf_phy=""
        for pckf_path in /sys/class/ieee80211/*; do
            [ -d "$pckf_path/device" ] || continue
            if pckf_driver=$(platform_device_driver_name "$pckf_path/device"); then
                pckf_phy=${pckf_path##*/}
                break
            fi
        done
        if [ -n "$pckf_phy" ]; then
            cat "$pckf_dir/wifi_regulatory_warnings.log" >>"$pckf_warnings" || return 2
            printf 'regulatory|optional-global-lookup|phy=%s|driver=%s\n' \
                "$pckf_phy" "$pckf_driver" >>"$pckf_dir/probe_runtime.tsv" || return 2
        else
            cat "$pckf_dir/wifi_regulatory_warnings.log" >>"$pckf_pending" || return 2
            printf '%s\n' 'regulatory|lookup-failed|no-bound-wireless-PHY' \
                >>"$pckf_dir/probe_runtime.tsv" || return 2
        fi
    fi
    awk '
        {
            text=tolower($0)
            sub(/^[[:space:]]*/, "", text)
            while (text ~ /^\[[^]]*\]/) sub(/^\[[^]]*\][[:space:]]*/, "", text)
            if (text ~ /^bluetooth[ :]+hci[0-9]+:/) {
                sub(/^bluetooth[ :]+/, "", text)
                sub(/:.*/, "", text)
                print text
            }
        }
    ' "$pckf_pending" >"$pckf_dir/probe_bt_adapters.list" || return 2
    sort -u "$pckf_dir/probe_bt_adapters.list" >"$pckf_filtered" || return 2
    cp "$pckf_filtered" "$pckf_dir/probe_bt_adapters.list" || return 2
    while IFS= read -r pckf_adapter; do
        pckf_fallback=$(bt_firmware_fallback_pattern "$pckf_adapter") || return 2
        [ "$pckf_fallback" != 'a^' ] || continue
        grep -Eiq "^[[:space:]]*(\[[^]]+\][[:space:]]*)*bluetooth[ :]+$pckf_adapter:.*($pckf_fallback)" "$pckf_pending"
        pckf_status=$?
        case "$pckf_status" in
            0)
                ;;
            1)
                continue
                ;;
            *)
                return 2
                ;;
        esac
        # Query only adapters named by a candidate lookup. Missing optional
        # BlueZ/hciconfig or failed readiness leaves the lookup as a failure.
        if ! bt_adapter_is_usable "$pckf_adapter" \
            >"$pckf_dir/$pckf_adapter-readiness.log" 2>&1; then
            printf '%s|lookup-failed|QCA-UART-runtime-not-ready\n' \
                "$pckf_adapter" >>"$pckf_dir/probe_runtime.tsv" || return 2
            continue
        fi
        awk -v adapter="$pckf_adapter" -v fallback="$pckf_fallback" -v warnings="$pckf_warnings" '
            {
                text=tolower($0)
                sub(/^[[:space:]]*/, "", text)
                while (text ~ /^\[[^]]*\]/) sub(/^\[[^]]*\][[:space:]]*/, "", text)
                if (text ~ ("^bluetooth[ :]+" adapter ":") &&
                    text ~ tolower(fallback)) {
                    print $0 >> warnings
                } else {
                    print
                }
            }
        ' "$pckf_pending" >"$pckf_filtered" || return 2
        cp "$pckf_filtered" "$pckf_pending" || return 2
        printf '%s|QCA-UART-ROM-lookup-fallback|runtime-ready|patched-firmware-unverified\n' \
            "$pckf_adapter" >>"$pckf_dir/probe_runtime.tsv" || return 2
    done <"$pckf_dir/probe_bt_adapters.list"
    cat "$pckf_pending" "$pckf_dir/probe_fault_blocks.log" >"$pckf_failures" || return 2
    [ -s "$pckf_failures" ] && return 0
    return 1
)

# kernel_log_scan_annotate <label> <rule-kind> <file> <max> <rules-ere> [first-line] [last-line]
# Print lines [first-line] (default 1) to [last-line] (default the end) of
# <file> through log_info as
# "[<label>] <rule-kind>='<rule>' <line>", where <rule> is the first top-level
# alternative of <rules-ere> the line matches (case-insensitive), or the whole
# ERE when no single alternative does. A <rule-kind> ending in "?" is
# optional: a line no alternative matches is printed bare (fault stack lines).
# The "header" kind matches like kernel_log_filter_faults opens a block: after
# the leading "[...]" prefixes, anchored and case-sensitive.
# An empty <rule-kind> prints every line bare. At most <max> lines are printed
# (0 prints all), then "[<label>] N more in <file>".
# "<LAVA_" is escaped as in log_file_with_label_escaped. Annotation only: the
# caller's grep decides which lines are in <file>. Returns 0.
# shellcheck disable=SC2317
kernel_log_scan_annotate() {
    [ -r "$3" ] || return 0
    klsa_max="$4"
    case "$klsa_max" in ''|*[!0-9]*) klsa_max=50 ;; esac
    KLSA_RULES="$5" awk -v label="$1" -v kind="$2" -v max="$klsa_max" \
        -v first="${6:-1}" -v last="${7:-0}" -v file="$3" '
        # Split an ERE at its top-level "|", keeping groups and brackets whole.
        function split_alts(re, out,    n, i, c, depth, inbr, cur) {
            n = 0; depth = 0; inbr = 0; cur = ""
            for (i = 1; i <= length(re); i++) {
                c = substr(re, i, 1)
                if (c == "\\" && i < length(re)) {
                    cur = cur c substr(re, i + 1, 1); i++; continue
                }
                if (inbr) {
                    if (c == "]" && substr(cur, length(cur), 1) != "[" &&
                        substr(cur, length(cur) - 1, 2) != "[^") inbr = 0
                } else if (c == "[") {
                    inbr = 1
                } else if (c == "(") {
                    depth++
                } else if (c == ")") {
                    depth--
                } else if (c == "|" && depth == 0) {
                    out[++n] = cur; cur = ""; continue
                }
                cur = cur c
            }
            out[++n] = cur
            return n
        }
        BEGIN {
            rules = ENVIRON["KLSA_RULES"]
            optional = 0
            if (kind ~ /\?$/) { optional = 1; kind = substr(kind, 1, length(kind) - 1) }
            anchored = (kind == "header")
            n = (kind == "") ? 0 : split_alts(rules, alt)
            for (i = 1; i <= n; i++) {
                low[i] = tolower(alt[i])
                if (alt[i] != "") anc[i] = "^(" alt[i] ")"
            }
            total = 0
        }
        NR < first { next }
        last > 0 && NR > last { exit }
        {
            total++
            if (max > 0 && total > max) next
            line = $0
            gsub(/<LAVA_/, "< LAVA_", line)
            if (kind == "") { printf "[%s] %s\n", label, line; next }
            rule = ""
            if (anchored) {
                t = $0
                while (match(t, /^[[:space:]]*\[[^]]*\]/)) t = substr(t, RLENGTH + 1)
                sub(/^[[:space:]]+/, "", t)
                for (i = 1; i <= n; i++) {
                    if (alt[i] != "" && t ~ anc[i]) { rule = alt[i]; break }
                }
            } else {
                t = tolower($0)
                for (i = 1; i <= n; i++) {
                    if (low[i] != "" && t ~ low[i]) { rule = alt[i]; break }
                }
            }
            if (rule == "" && optional) { printf "[%s] %s\n", label, line; next }
            if (rule == "") rule = rules
            printf "[%s] %s=\047%s\047 %s\n", label, kind, rule, line
        }
        END {
            if (max > 0 && total > max) printf "[%s] %d more in %s\n", label, total - max, file
        }
    ' "$3" 2>/dev/null | while IFS= read -r klsa_line || [ -n "$klsa_line" ]; do
        log_info "$klsa_line"
    done
    return 0
}

# scan_dmesg_errors OUTPUT_DIR MODULE_REGEX [EXCLUDE_REGEX] [FAULT_REGEX]
# Capture the kernel log once and report non-benign errors for selected modules.
# Inputs: retained output directory, extended module regex, and optional exclusion
# regex. Optional FAULT_REGEX selects fault headers and stack symbols, defaulting
# to MODULE_REGEX. Set KERNEL_LOG_JOURNAL_FALLBACK=1 to permit journalctl fallback.
# Outputs: retained snapshot, filtered errors, access diagnostics, timestamped
# history, dmesg_benign.log (module error lines EXCLUDE_REGEX dropped),
# dmesg_fault_heads.log (the first line of each fault block), and
# exported DMESG_ACCESS_STATUS, DMESG_ACCESS_RC, DMESG_ACCESS_PROVIDER,
# DMESG_ACCESS_LOG, DMESG_FIRST_ERROR (the first counted line, else the first
# fault line, "<LAVA_" escaped; empty when clean) and DMESG_ERROR_COUNT (counted module error
# lines plus fault blocks).
# Console: [DMESG-SCAN] parameters, each benign line with the exclude rule that
# dropped it ([DMESG-BENIGN]), each counted line with the error pattern it
# matched ([DMESG-ERROR]), each fault-block line ([DMESG-FAULT]) and a
# [DMESG-SCAN] summary with the verdict, clean scans included. Each class is
# bounded by DMESG_SCAN_PRINT_MAX (default 50, 0 = no bound), then "N more in
# <file>". Fault header lines name the KERNEL_FAULT_HEADER_ERE alternative they
# start with. All of
# it is log_info output on stdout: never call this in a command substitution.
# Returns: 0 when matching errors are found and 1 for a clean or unavailable
# capture. Callers must inspect DMESG_ACCESS_STATUS to distinguish those cases.
# Side effects: replaces kernel-log artifacts below OUTPUT_DIR and emits logs.
scan_dmesg_errors() {
    prefix="$1"
    module_regex="$2"   # e.g. 'qcom_camss|camss|isp'
    exclude_regex="${3:-"dummy regulator|supply [^ ]+ not found|using dummy regulator"}"
    sde_fault_regex="${4:-$module_regex}"

    mkdir -p "$prefix"

    DMESG_SNAPSHOT="$prefix/dmesg_snapshot.log"
    DMESG_ERRORS="$prefix/dmesg_errors.log"
    DMESG_ACCESS_LOG="$prefix/dmesg_access.log"
    DMESG_JOURNAL_RAW="$prefix/journalctl_kernel.log"
    DATE_STAMP=$(date +%Y%m%d-%H%M%S)
    DMESG_HISTORY="$prefix/dmesg_errors_$DATE_STAMP.log"
    DMESG_BENIGN="$prefix/dmesg_benign.log"
    DMESG_FAULT_HEADS="$prefix/dmesg_fault_heads.log"
    DMESG_FIRST_ERROR=""
    DMESG_ERROR_COUNT=0
    export DMESG_FIRST_ERROR DMESG_ERROR_COUNT
    sde_print_max="${DMESG_SCAN_PRINT_MAX:-50}"
    case "$sde_print_max" in ''|*[!0-9]*) sde_print_max=50 ;; esac

    # Error patterns (edit as needed for your test coverage)
    err_patterns='Unknown symbol|probe failed|fail(ed)?|error|timed out|not found|invalid|corrupt|abort|panic|oops|unhandled|can.t (start|init|open|allocate|find|register)'

    DMESG_ACCESS_STATUS="unknown"
    DMESG_ACCESS_RC="unknown"
    DMESG_ACCESS_PROVIDER="none"
    export DMESG_ACCESS_STATUS DMESG_ACCESS_RC DMESG_ACCESS_PROVIDER
    export DMESG_ACCESS_LOG

    rm -f \
        "$DMESG_SNAPSHOT" \
        "$DMESG_ERRORS" \
        "$DMESG_ACCESS_LOG" \
        "$DMESG_JOURNAL_RAW" \
        "$DMESG_BENIGN" \
        "$DMESG_FAULT_HEADS"
    : >"$DMESG_SNAPSHOT"
    : >"$DMESG_BENIGN"
    : >"$DMESG_FAULT_HEADS"
    : >"$DMESG_ERRORS"
    : >"$DMESG_ACCESS_LOG"

    sde_dmesg_command=$(command -v dmesg 2>/dev/null || true)
    if [ -n "$sde_dmesg_command" ]; then
        "$sde_dmesg_command" >"$DMESG_SNAPSHOT" 2>"$DMESG_ACCESS_LOG"
        DMESG_ACCESS_RC=$?
        DMESG_ACCESS_PROVIDER="dmesg"
    else
        DMESG_ACCESS_RC=127
        DMESG_ACCESS_PROVIDER="dmesg"
        printf 'provider=dmesg status=command-not-found rc=127\n' \
            >>"$DMESG_ACCESS_LOG"
    fi

    sde_snapshot_bytes=$(wc -c <"$DMESG_SNAPSHOT" 2>/dev/null | tr -d '[:space:]')
    {
        printf 'capture=direct rc=%s command=%s snapshot_bytes=%s uid=%s\n' \
            "$DMESG_ACCESS_RC" \
            "${sde_dmesg_command:-not-found}" \
            "${sde_snapshot_bytes:-0}" \
            "$(id -u 2>/dev/null || printf 'unknown')"
        if [ -r /proc/sys/kernel/dmesg_restrict ]; then
            printf 'dmesg_restrict=%s\n' \
                "$(cat /proc/sys/kernel/dmesg_restrict 2>/dev/null)"
        fi
        if [ -r /proc/self/status ]; then
            grep '^CapEff:' /proc/self/status 2>/dev/null || true
        fi
    } >>"$DMESG_ACCESS_LOG"

    # A few target images have returned success with no redirected output even
    # though an interactive dmesg invocation is readable. Retry through command
    # substitution so the shell, rather than dmesg, writes the retained file.
    if [ "$DMESG_ACCESS_RC" -eq 0 ] && [ ! -s "$DMESG_SNAPSHOT" ]; then
        sde_retry_output=$("$sde_dmesg_command" 2>>"$DMESG_ACCESS_LOG")
        sde_retry_rc=$?
        if [ "$sde_retry_rc" -eq 0 ] && [ -n "$sde_retry_output" ]; then
            printf '%s\n' "$sde_retry_output" >"$DMESG_SNAPSHOT"
        fi
        sde_retry_bytes=$(wc -c <"$DMESG_SNAPSHOT" 2>/dev/null | tr -d '[:space:]')
        printf 'capture=shell-buffer-retry rc=%s snapshot_bytes=%s\n' \
            "$sde_retry_rc" \
            "${sde_retry_bytes:-0}" >>"$DMESG_ACCESS_LOG"
        DMESG_ACCESS_RC=$sde_retry_rc
    fi

    if [ "$DMESG_ACCESS_RC" -ne 0 ] || [ ! -s "$DMESG_SNAPSHOT" ]; then
        : >"$DMESG_SNAPSHOT"
        if [ "${KERNEL_LOG_JOURNAL_FALLBACK:-0}" = "1" ] &&
           command -v journalctl >/dev/null 2>&1; then
            sde_journal_command=$(command -v journalctl 2>/dev/null || true)
            journalctl -k -b --no-pager -o cat \
                >"$DMESG_JOURNAL_RAW" 2>>"$DMESG_ACCESS_LOG"
            sde_journal_rc=$?
            sde_journal_bytes=$(wc -c <"$DMESG_JOURNAL_RAW" 2>/dev/null | tr -d '[:space:]')
            printf 'provider=journalctl rc=%s snapshot_bytes=%s command=%s\n' \
                "$sde_journal_rc" \
                "${sde_journal_bytes:-0}" \
                "${sde_journal_command:-not-found}" >>"$DMESG_ACCESS_LOG"
            DMESG_ACCESS_RC=$sde_journal_rc
            DMESG_ACCESS_PROVIDER="journalctl"
            if [ "$sde_journal_rc" -eq 0 ] && [ -s "$DMESG_JOURNAL_RAW" ]; then
                sed 's/^/[journal] /' \
                    "$DMESG_JOURNAL_RAW" >"$DMESG_SNAPSHOT"
                DMESG_ACCESS_RC=0
            fi
        elif [ "${KERNEL_LOG_JOURNAL_FALLBACK:-0}" = "1" ]; then
            DMESG_ACCESS_RC=127
            DMESG_ACCESS_PROVIDER="journalctl"
            printf 'provider=journalctl status=command-not-found rc=127\n' \
                >>"$DMESG_ACCESS_LOG"
        else
            printf 'provider=journalctl status=disabled\n' \
                >>"$DMESG_ACCESS_LOG"
        fi
    fi

    if [ ! -s "$DMESG_SNAPSHOT" ]; then
        DMESG_ACCESS_STATUS="unavailable"
        export DMESG_ACCESS_STATUS DMESG_ACCESS_RC DMESG_ACCESS_PROVIDER
        cp "$DMESG_ERRORS" "$DMESG_HISTORY"
        log_warn "[DMESG-ACCESS] status=$DMESG_ACCESS_STATUS provider=$DMESG_ACCESS_PROVIDER rc=$DMESG_ACCESS_RC snapshot_bytes=0 artifact=$DMESG_ACCESS_LOG"
        log_file_with_label "DMESG-ACCESS" "$DMESG_ACCESS_LOG" 12
        log_info "[DMESG-SCAN] summary: provider=$DMESG_ACCESS_PROVIDER lines_read=0 module_regex='$module_regex' verdict=unavailable (no kernel log could be read, see $DMESG_ACCESS_LOG)"
        return 1
    fi
    DMESG_ACCESS_STATUS="available"
    export DMESG_ACCESS_STATUS DMESG_ACCESS_RC DMESG_ACCESS_PROVIDER
    if [ "${KERNEL_LOG_JOURNAL_FALLBACK:-0}" = "1" ]; then
        log_info "[DMESG-ACCESS] status=$DMESG_ACCESS_STATUS provider=$DMESG_ACCESS_PROVIDER snapshot_bytes=$(wc -c <"$DMESG_SNAPSHOT" | tr -d '[:space:]') artifact=$DMESG_ACCESS_LOG"
    fi

    sde_lines_read=$(awk 'END { print NR }' "$DMESG_SNAPSHOT" 2>/dev/null)
    if [ "$DMESG_ACCESS_PROVIDER" = "dmesg" ]; then
        sde_window="dmesg ring buffer"
    else
        sde_window="journalctl -k -b"
    fi
    log_info "[DMESG-SCAN] provider=$DMESG_ACCESS_PROVIDER window='$sde_window' lines_read=${sde_lines_read:-0} snapshot=$DMESG_SNAPSHOT print_max=$sde_print_max per class (DMESG_SCAN_PRINT_MAX, default 50, 0 = no bound)"
    log_info "[DMESG-SCAN] module_regex='$module_regex' (line prefix up to the first colon)"
    log_info "[DMESG-SCAN] error_patterns='$err_patterns' (after the module prefix, case-insensitive)"
    log_info "[DMESG-SCAN] benign_regex='$exclude_regex' (a module error line matching it is dropped)"
    log_info "[DMESG-SCAN] fault_regex='$sde_fault_regex' (fault blocks: kernel_log_filter_faults, the module in a header or stack symbol)"
    log_info "[DMESG-SCAN] fault_header_regex='$KERNEL_FAULT_HEADER_ERE' (a fault block starts at a line beginning with one of these, after the [...] prefixes)"

    # 1. Match lines with correct module and error pattern
    # 2. Exclude lines with harmless patterns (using dummy regulator etc)
    grep -iE "^(\[[^]]+\][[:space:]]*)*($module_regex)([[:space:]][^:]*)?:.*($err_patterns)" "$DMESG_SNAPSHOT" \
        | grep -vEi -- "$exclude_regex" > "$DMESG_ERRORS" || true
    # The same candidates, kept where the exclusion dropped them, so each
    # benign line is printed with its rule. Annotation only, no verdict.
    grep -iE "^(\[[^]]+\][[:space:]]*)*($module_regex)([[:space:]][^:]*)?:.*($err_patterns)" "$DMESG_SNAPSHOT" \
        | grep -Ei -- "$exclude_regex" > "$DMESG_BENIGN" || true
    sde_counted=$(awk 'END { print NR }' "$DMESG_ERRORS" 2>/dev/null)
    sde_benign=$(awk 'END { print NR }' "$DMESG_BENIGN" 2>/dev/null)
    kernel_log_filter_faults "$DMESG_SNAPSHOT" "$sde_fault_regex" "$exclude_regex" \
        "" "" "$DMESG_FAULT_HEADS" >>"$DMESG_ERRORS"

    cp "$DMESG_ERRORS" "$DMESG_HISTORY"

    sde_total=$(awk 'END { print NR }' "$DMESG_ERRORS" 2>/dev/null)
    sde_fault_lines=$(( ${sde_total:-0} - ${sde_counted:-0} ))
    sde_fault_blocks=0
    if [ "$sde_fault_lines" -gt 0 ]; then
        # The filter owns the block boundaries: one heads line per block.
        sde_fault_blocks=$(awk 'END { print NR }' "$DMESG_FAULT_HEADS" 2>/dev/null)
        case "$sde_fault_blocks" in ''|*[!0-9]*|0) sde_fault_blocks=1 ;; esac
    fi
    DMESG_ERROR_COUNT=$(( ${sde_counted:-0} + sde_fault_blocks ))
    # Escaped like log_file_with_label_escaped: callers print it in a FAIL.
    DMESG_FIRST_ERROR=$(sed -n '1{s/<LAVA_/< LAVA_/g;p;q;}' "$DMESG_ERRORS" 2>/dev/null | cut -c1-300)
    export DMESG_FIRST_ERROR DMESG_ERROR_COUNT

    kernel_log_scan_annotate DMESG-BENIGN rule "$DMESG_BENIGN" "$sde_print_max" "$exclude_regex"
    if [ "${sde_counted:-0}" -gt 0 ]; then
        kernel_log_scan_annotate DMESG-ERROR pattern "$DMESG_ERRORS" "$sde_print_max" "$err_patterns" 1 "$sde_counted"
    fi
    if [ "$sde_fault_lines" -gt 0 ]; then
        sde_headers=${KERNEL_FAULT_HEADER_ERE#\(}
        sde_headers=${sde_headers%\)}
        kernel_log_scan_annotate DMESG-FAULT 'header?' "$DMESG_ERRORS" "$sde_print_max" "$sde_headers" "$(( ${sde_counted:-0} + 1 ))"
    fi
    sde_verdict=clean
    [ -s "$DMESG_ERRORS" ] && sde_verdict=errors
    log_info "[DMESG-SCAN] summary: collected=$(( ${sde_counted:-0} + ${sde_benign:-0} )) benign=${sde_benign:-0} counted=${sde_counted:-0} faults=$sde_fault_blocks (fault_lines=$sde_fault_lines) errors=$DMESG_ERRORS benign_log=$DMESG_BENIGN fault_heads=$DMESG_FAULT_HEADS history=$DMESG_HISTORY verdict=$sde_verdict"

    if [ -s "$DMESG_ERRORS" ]; then
        if [ "$DMESG_ACCESS_PROVIDER" = "dmesg" ]; then
            log_info "dmesg scan: found non-benign module errors in $DMESG_ERRORS (history: $DMESG_HISTORY)"
        else
            log_info "Kernel-log scan found non-benign module errors in $DMESG_ERRORS (history: $DMESG_HISTORY)"
        fi
        log_info "[DMESG-SCAN] first counted: $DMESG_FIRST_ERROR"
        return 0
    fi
    if [ "$DMESG_ACCESS_PROVIDER" = "dmesg" ]; then
        log_info "No relevant, non-benign errors for modules [$module_regex] in recent dmesg."
    else
        log_info "No relevant, non-benign errors for modules [$module_regex] in the captured kernel log."
    fi
    return 1
}

# kernel_fault_scan BASELINE_SNAPSHOT SNAPSHOT OUTPUT
# Report kernel-wide fault signatures logged after a baseline kernel-log capture.
# Inputs: two dmesg_snapshot.log files written by scan_dmesg_errors, BASELINE
# taken before the operation under test and SNAPSHOT after it, and an output
# path. SNAPSHOT lines newer than the last timestamped BASELINE line are matched
# against faults that drivers do not tag with their own name: oopses, BUG and
# WARNING splats, panics, lockups, RCU stalls, lockdep and refcount reports,
# KASAN reports, SErrors, SMMU context faults and remote processor NoC errors.
# Outputs: matching lines in OUTPUT.
# Returns: 0 when faults are found, 1 when none are, and 2 when no fault is
# found but the evidence is unavailable: a snapshot is unreadable or carries no
# printk timestamps, or SNAPSHOT does not overlap BASELINE, so lines logged in
# between may be missing.
kernel_fault_scan() {
    kfs_base="$1"
    kfs_snap="$2"
    kfs_out="$3"

    if [ ! -r "$kfs_base" ] || [ ! -r "$kfs_snap" ]; then
        return 2
    fi
    if ! : >"$kfs_out"; then
        return 2
    fi
    if ! awk -v base="$kfs_base" '
        function stamp(line) {
            if (match(line, /^\[[[:space:]]*[0-9]+\.[0-9]+\]/)) {
                return substr(line, 2, RLENGTH - 2) + 0
            }
            return -1
        }
        BEGIN {
            last = -1
            while ((getline line < base) > 0) {
                t = stamp(line)
                if (t >= 0) {
                    last = t
                }
            }
            if (last < 0) {
                exit 2
            }
            first = -1
            newest = -1
        }
        {
            t = stamp($0)
            if (t >= 0) {
                if (first < 0) {
                    first = t
                }
                newest = t
            }
            if (t <= last) {
                next
            }
            if ($0 ~ /Internal error: |Unable to handle kernel |Kernel panic - |BUG: |WARNING: CPU: [0-9]+ PID: |soft lockup - |hard LOCKUP|rcu: .*(stall|self-detected)|possible (circular|recursive) locking|refcount_t: |KASAN: |SError Interrupt|Unhandled context fault|NOC ERROR/) {
                print
                found = 1
            }
        }
        END {
            # Without a fault, SNAPSHOT must still hold the last BASELINE
            # line, or the kernel log was cleared or wrapped in between
            if (!found && (last < 0 || first < 0 || first > last || newest < last)) {
                exit 2
            }
        }
    ' "$kfs_snap" >"$kfs_out"; then
        return 2
    fi
    if [ -s "$kfs_out" ]; then
        return 0
    fi
    return 1
}

# wait_for_path <path> [timeout_sec]
wait_for_path() {
    _p="$1"; _t="${2:-3}"
    i=0
    while [ "$i" -lt "$_t" ]; do
        [ -e "$_p" ] && return 0
        sleep 1
        i=$((i+1))
    done
    return 1
}

# ---------------------------------------------------------------------
# Ultra-light DT matchers (no indexing; BusyBox-safe; O(first hit))
# ---------------------------------------------------------------------
DT_ROOT="/proc/device-tree"

# Print matches for EVERY pattern given; return 0 if any matched, else 1.
# Output format (unchanged):
#  - node name match:      "<pattern>: ./path/to/node"
#  - compatible file match:"<pattern>: ./path/to/compatible:vendor,chip[,...]"
dt_confirm_node_or_compatible_all() {
    LC_ALL=C
    any=0

    for pattern in "$@"; do
        pl=$(printf '%s' "$pattern" | tr '[:upper:]' '[:lower:]')

        # -------- Pass 1: node name strict match (^pat(@|$)) in .../name files --------
        # BusyBox grep: -r (recursive), -s (quiet errors), -i (CI), -a (treat binary as text),
        # -E (ERE), -l (print file names), -m1 (stop after first match).
        name_file="$(grep -r -s -i -a -E -l -m1 "^${pl}(@|$)" "$DT_ROOT" 2>/dev/null | grep '/name$' -m1 || true)"
        if [ -n "$name_file" ]; then
            rel="${name_file#"$DT_ROOT"/}"
            rel="${rel%/name}"
            log_info "[DTFIND] Node name strict match: /$rel (pattern: $pattern)"
            printf '%s: ./%s\n' "$pattern" "$rel"
            any=1
            continue
        fi

        # -------- Pass 2: compatible matches --------
        # Heuristic:
        #   - If pattern has a comma (e.g. "sony,imx577"), treat it as a full vendor:part token.
        #     We just need the first compatible file that contains that exact substring.
        #   - Else (e.g. "isp", "cam", "camss"), treat as IP family:
        #       token == pat    OR  token ends with -pat   OR  token prefix pat
        #     We still find a small candidate set via grep and vet tokens precisely.
        case "$pattern" in *,*)
            # label as chip (the part after the last comma) to avoid "swapped" look
            chip_label="${pattern##*,}"
            comp_file="$(grep -r -s -i -a -F -l -m1 -- "$pattern" "$DT_ROOT" 2>/dev/null | grep '/compatible$' -m1 || true)"
            if [ -n "$comp_file" ]; then
                comp_print="$(tr '\0' ' ' <"$comp_file" 2>/dev/null)"
                comp_csv="$(tr '\0' ',' <"$comp_file" 2>/dev/null)"; comp_csv="${comp_csv%,}"
                rel="${comp_file#"$DT_ROOT"/}"
                log_info "[DTFIND] Compatible strict match: /$rel (${comp_print}) (pattern: $pattern)"
                # Label by chip (e.g., "imx577: ./…:sony,imx577")
                printf '%s: ./%s:%s\n' "$chip_label" "$rel" "$comp_csv"
                any=1
                continue
            fi
            ;;
        *)
            cand_list="$(grep -r -s -i -a -F -l -- "$pattern" "$DT_ROOT" 2>/dev/null | grep '/compatible$' | head -n 64 || true)"
            if [ -n "$cand_list" ]; then
                for comp_file in $cand_list; do
                    hit=0
                    while IFS= read -r tok; do
                        tokl=$(printf '%s' "$tok" | tr '[:upper:]' '[:lower:]')
                        case "$tokl" in
                            "$pl"|*-"$pl"|"$pl"*) hit=1; break ;;
                        esac
                    done <<EOF
$(tr '\0' '\n' <"$comp_file" 2>/dev/null)
EOF
                    if [ "$hit" -eq 1 ]; then
                        comp_print="$(tr '\0' ' ' <"$comp_file" 2>/dev/null)"
                        comp_csv="$(tr '\0' ',' <"$comp_file" 2>/dev/null)"; comp_csv="${comp_csv%,}"
                        rel="${comp_file#"$DT_ROOT"/}"
                        log_info "[DTFIND] Compatible strict match: /$rel (${comp_print}) (pattern: $pattern)"
                        # Label stays as the generic pattern (isp/cam/camss)
                        printf '%s: ./%s:%s\n' "$pattern" "$rel" "$comp_csv"
                        any=1
                        break
                    fi
                done
            fi
            ;;
        esac
        # if neither pass matched, we stay silent for this pattern
    done

    [ "$any" -eq 1 ]
}

# Back-compat: single-pattern wrapper
dt_confirm_node_or_compatible() {
    dt_confirm_node_or_compatible_all "$@"
}

###############################################################################
# Qualcomm MinkIPC package preparation
###############################################################################

# Ensure the MinkIPC runtime and public test clients on Debian and Ubuntu.
# Yocto, CentOS, and other images continue using image-provided components.
#
# qli-staging currently publishes the MinkIPC packages in its trixie suite.
# The package-provider library performs all source setup, network handling,
# package installation, and post-install verification.
minkipc_prepare_test_packages() {
    mptp_os_id="unknown"

    if command -v pkg_detect_os_id >/dev/null 2>&1; then
        mptp_os_id=$(pkg_detect_os_id 2>/dev/null || printf '%s\n' unknown)
    elif [ -r /etc/os-release ]; then
        mptp_os_id=$(
            sed -n 's/^ID=//p' /etc/os-release 2>/dev/null |
                sed -n '1p' |
                sed 's/^"//; s/"$//' |
                tr '[:upper:]' '[:lower:]'
        )
    fi

    [ -n "$mptp_os_id" ] || mptp_os_id="unknown"

    case "$mptp_os_id" in
        debian|ubuntu)
            ;;
        qcom-distro|poky|openembedded|oe)
            log_info "Native image detected, MinkIPC package preparation is not required"
            return 0
            ;;
        centos|rhel|fedora)
            log_info "RPM image detected, using image-provided MinkIPC components"
            return 0
            ;;
        *)
            log_info "MinkIPC package preparation is not enabled for os=$mptp_os_id"
            return 0
            ;;
    esac

    for mptp_helper in \
        pkg_provider_init \
        pkg_active_provider \
        pkg_ensure_required_package_set_present; do
        if ! command -v "$mptp_helper" >/dev/null 2>&1; then
            log_fail "Required MinkIPC package helper is unavailable: $mptp_helper"
            return 1
        fi
    done

    pkg_provider_init || return 1

    mptp_provider=$(pkg_active_provider 2>/dev/null || printf '%s\n' check)
    if [ "$mptp_provider" != "apt" ]; then
        log_fail "MinkIPC package preparation requires apt on os=$mptp_os_id, provider=$mptp_provider"
        return 1
    fi

    mptp_old_source="${PKG_APT_DEBUSINE_SOURCE-__unset__}"
    mptp_old_suite="${PKG_APT_DEBUSINE_SUITE-__unset__}"
    mptp_old_upgrade="${PKG_PACKAGE_SET_UPGRADE-__unset__}"

    PKG_APT_DEBUSINE_SOURCE="qli-staging"
    PKG_APT_DEBUSINE_SUITE="trixie"
    PKG_PACKAGE_SET_UPGRADE=0

    if [ "$mptp_old_source" != "$PKG_APT_DEBUSINE_SOURCE" ] ||
       [ "$mptp_old_suite" != "$PKG_APT_DEBUSINE_SUITE" ]; then
        rm -f "${PKG_APT_UPDATED_MARK:-/tmp/qcom_testkit_apt_updated}" \
            2>/dev/null || true
    fi

    log_info "Preparing MinkIPC packages, os=$mptp_os_id source=$PKG_APT_DEBUSINE_SOURCE suite=$PKG_APT_DEBUSINE_SUITE"

    pkg_ensure_required_package_set_present minkipc
    mptp_rc=$?

    case "$mptp_old_source" in
        __unset__)
            unset PKG_APT_DEBUSINE_SOURCE
            ;;
        *)
            PKG_APT_DEBUSINE_SOURCE="$mptp_old_source"
            ;;
    esac

    case "$mptp_old_suite" in
        __unset__)
            unset PKG_APT_DEBUSINE_SUITE
            ;;
        *)
            PKG_APT_DEBUSINE_SUITE="$mptp_old_suite"
            ;;
    esac

    case "$mptp_old_upgrade" in
        __unset__)
            unset PKG_PACKAGE_SET_UPGRADE
            ;;
        *)
            PKG_PACKAGE_SET_UPGRADE="$mptp_old_upgrade"
            ;;
    esac

    if [ "$mptp_rc" -ne 0 ]; then
        log_fail "Failed to prepare the MinkIPC package set on os=$mptp_os_id"
        return 1
    fi

    log_pass "MinkIPC package set is ready on os=$mptp_os_id"
    return 0
}

###############################################################################
# minkipc_smcinvoke_client_path [path]
# Prints the MinkIPC smcinvoke_client to run. A non-empty path must itself be
# executable, it is not replaced by another copy. Otherwise PATH is searched,
# then the directories the MinkIPC packages install it in. Returns 1 when no
# executable smcinvoke_client is found.
###############################################################################
minkipc_smcinvoke_client_path() {
    if [ -n "${1:-}" ]; then
        [ -f "$1" ] && [ -x "$1" ] || return 1
        printf '%s\n' "$1"
        return 0
    fi
    mscp_path=$(command -v smcinvoke_client 2>/dev/null) || mscp_path=""
    case "$mscp_path" in
        /*)
            if [ -x "$mscp_path" ]; then
                printf '%s\n' "$mscp_path"
                return 0
            fi
            ;;
    esac
    for mscp_path in /usr/bin/smcinvoke_client /usr/sbin/smcinvoke_client \
        /usr/local/bin/smcinvoke_client /usr/lib/minkipc/smcinvoke_client \
        /usr/libexec/minkipc/smcinvoke_client; do
        if [ -f "$mscp_path" ] && [ -x "$mscp_path" ]; then
            printf '%s\n' "$mscp_path"
            return 0
        fi
    done
    return 1
}

# qrtr_runtime_present
# Reports whether the running kernel exposes QRTR transport evidence. Installed
# tools or modules that are not loaded are not treated as hardware evidence.
qrtr_runtime_present() {
    if [ -d /sys/bus/qrtr ] || [ -r /proc/net/qrtr ] || [ -d /sys/module/qrtr ]; then
        return 0
    fi

    if is_module_loaded qrtr; then
        return 0
    fi

    return 1
}

# qrtr_capture_topology <output-file> [timeout-seconds]
# Runs one bounded, read-only QRTR control lookup and validates its tabular
# header. The image-provided qrtr-lookup is preferred, with the bundled public
# AF_QIPCRTR client as a fallback. Returns 0 for a valid snapshot, 1 for a
# broken query, 2 when QRTR or both providers are unavailable, and 3 for
# invalid arguments.
qrtr_capture_topology() {
    qct_output_file="$1"
    qct_timeout="${2:-${QRTR_LOOKUP_TIMEOUT:-10}}"
    qct_lookup_bin="${QRTR_LOOKUP_BIN:-qrtr-lookup}"
    qct_fallback_bin="${QRTR_LOOKUP_FALLBACK_BIN:-$TOOLS/qrtr_lookup.py}"
    QRTR_LOOKUP_PROVIDER="none"
    QRTR_LOOKUP_COMMAND=""

    [ -n "$qct_output_file" ] || return 3
    case "$qct_timeout" in
        ''|*[!0-9]*|0)
            return 3
            ;;
    esac

    qrtr_runtime_present || return 2
    if command -v "$qct_lookup_bin" >/dev/null 2>&1; then
        QRTR_LOOKUP_PROVIDER="native-qrtr-lookup"
        QRTR_LOOKUP_COMMAND=$(command -v "$qct_lookup_bin")
    elif command -v python3 >/dev/null 2>&1 && [ -r "$qct_fallback_bin" ]; then
        QRTR_LOOKUP_PROVIDER="bundled-python-af-qipcrtr"
        QRTR_LOOKUP_COMMAND="$qct_fallback_bin"
    else
        export QRTR_LOOKUP_PROVIDER QRTR_LOOKUP_COMMAND
        return 2
    fi
    export QRTR_LOOKUP_PROVIDER QRTR_LOOKUP_COMMAND

    qct_output_dir=$(dirname "$qct_output_file")
    mkdir -p "$qct_output_dir" || return 1
    rm -f "$qct_output_file"

    if [ "$QRTR_LOOKUP_PROVIDER" = "native-qrtr-lookup" ]; then
        if ! run_with_timeout_log \
            "$qct_timeout" \
            "$qct_output_file" \
            "$QRTR_LOOKUP_COMMAND"; then
            return 1
        fi
    else
        if ! run_with_timeout_log \
            "$((qct_timeout + 2))" \
            "$qct_output_file" \
            python3 "$QRTR_LOOKUP_COMMAND" --timeout "$qct_timeout"; then
            return 1
        fi
    fi

    if ! awk '
        NR == 1 && $1 == "Service" && $2 == "Version" &&
            $3 == "Instance" && $4 == "Node" && $5 == "Port" {
            valid=1
        }
        END { exit !valid }
    ' "$qct_output_file"; then
        return 1
    fi

    return 0
}

# qrtr_topology_has_service <topology-file> <service> [version] [instance]
# Matches a qrtr-lookup row. Empty version or instance arguments act as
# wildcards, allowing each consumer to enforce only its documented contract.
qrtr_topology_has_service() {
    qths_file="$1"
    qths_service="$2"
    qths_version="${3:-}"
    qths_instance="${4:-}"

    [ -r "$qths_file" ] && [ -n "$qths_service" ] || return 3

    awk \
        -v service="$qths_service" \
        -v version="$qths_version" \
        -v instance="$qths_instance" '
        NR > 1 && $1 == service &&
            (version == "" || $2 == version) &&
            (instance == "" || $3 == instance) {
            found=1
        }
        END { exit !found }
    ' "$qths_file"
}

###############################################################################
# Qualcomm RMTFS runtime helpers
###############################################################################

# Read CONFIG_QCOM_RMTFS_MEM from the running-kernel configuration.
# Prints y, m, n, or unknown.
rmtfs_kernel_config_value() {
    rmtfs_config_line=""

    if [ -r /proc/config.gz ]; then
        if command -v zgrep >/dev/null 2>&1; then
            rmtfs_config_line=$(
                zgrep -E '^CONFIG_QCOM_RMTFS_MEM=(y|m)$|^# CONFIG_QCOM_RMTFS_MEM is not set$' /proc/config.gz \
                    2>/dev/null |
                head -n 1
            )
        elif command -v gzip >/dev/null 2>&1; then
            rmtfs_config_line=$(
                gzip -dc /proc/config.gz 2>/dev/null |
                grep -E '^CONFIG_QCOM_RMTFS_MEM=(y|m)$|^# CONFIG_QCOM_RMTFS_MEM is not set$' |
                head -n 1
            )
        fi
    elif [ -r "/boot/config-$(uname -r)" ]; then
        rmtfs_config_line=$(
            grep -E '^CONFIG_QCOM_RMTFS_MEM=(y|m)$|^# CONFIG_QCOM_RMTFS_MEM is not set$' \
                "/boot/config-$(uname -r)" 2>/dev/null |
            head -n 1
        )
    fi

    case "$rmtfs_config_line" in
        *=y)
            printf '%s\n' y
            ;;
        *=m)
            printf '%s\n' m
            ;;
        '# CONFIG_QCOM_RMTFS_MEM is not set')
            printf '%s\n' n
            ;;
        *)
            printf '%s\n' unknown
            ;;
    esac
}

# Find an exact NUL-separated compatible token without relying on recursive
# grep binary-file behavior, which varies between GNU and BusyBox grep.
rmtfs_find_dt_compatible_file() {
    rmtfs_search_root="$1"
    rmtfs_compatible_token="$2"

    find "$rmtfs_search_root" -type f -name compatible 2>/dev/null |
    while IFS= read -r rmtfs_compatible_file; do
        if tr '\000' '\n' < "$rmtfs_compatible_file" 2>/dev/null |
           grep -F -x -q "$rmtfs_compatible_token"; then
            printf '%s\n' "$rmtfs_compatible_file"
            break
        fi
    done
}

# Check both Linux runtime device-tree locations for the RMTFS compatible.
rmtfs_dt_present() {
    rmtfs_dt_root_seen=0

    for rmtfs_dt_root in \
        /proc/device-tree \
        /sys/firmware/devicetree/base
    do
        if [ ! -d "$rmtfs_dt_root" ]; then
            continue
        fi

        rmtfs_dt_root_seen=1
        rmtfs_compatible_file=$(
            rmtfs_find_dt_compatible_file \
                "$rmtfs_dt_root" \
                "qcom,rmtfs-mem"
        )
        if [ -n "$rmtfs_compatible_file" ]; then
            rmtfs_compatible_node=$(dirname "$rmtfs_compatible_file")
            log_info "RMTFS device-tree compatible found: $rmtfs_compatible_node"
            return 0
        fi
    done

    if [ "$rmtfs_dt_root_seen" -eq 1 ]; then
        log_info "RMTFS compatible qcom,rmtfs-mem was not found in the runtime device tree"
    else
        log_info "Runtime device-tree paths are not available"
    fi

    return 1
}

rmtfs_find_mainline_device() {
    for rmtfs_device in /dev/qcom_rmtfs_mem*; do
        if [ -e "$rmtfs_device" ]; then
            printf '%s\n' "$rmtfs_device"
            return 0
        fi
    done

    return 1
}

rmtfs_find_uio_device() {
    for rmtfs_device in /dev/qcom_rmtfs_uio*; do
        if [ -e "$rmtfs_device" ]; then
            printf '%s\n' "$rmtfs_device"
            return 0
        fi
    done

    for rmtfs_uio_name in /sys/class/uio/uio*/name; do
        if [ ! -r "$rmtfs_uio_name" ]; then
            continue
        fi

        if grep -qi '^rmtfs$' "$rmtfs_uio_name"; then
            rmtfs_uio_dir=$(dirname "$rmtfs_uio_name")
            printf '/dev/%s\n' "$(basename "$rmtfs_uio_dir")"
            return 0
        fi
    done

    return 1
}

rmtfs_process_running() {
    get_pid "$1" >/dev/null 2>&1
}

rmtfs_wait_for_process() {
    rmtfs_wait_name="$1"
    rmtfs_wait_timeout="${2:-5}"
    rmtfs_wait_count=0

    while [ "$rmtfs_wait_count" -lt "$rmtfs_wait_timeout" ]; do
        if rmtfs_process_running "$rmtfs_wait_name"; then
            return 0
        fi

        sleep 1
        rmtfs_wait_count=$((rmtfs_wait_count + 1))
    done

    return 1
}

rmtfs_wait_for_process_exit() {
    rmtfs_wait_name="$1"
    rmtfs_wait_timeout="${2:-5}"
    rmtfs_wait_count=0

    while [ "$rmtfs_wait_count" -lt "$rmtfs_wait_timeout" ]; do
        if ! rmtfs_process_running "$rmtfs_wait_name"; then
            return 0
        fi

        sleep 1
        rmtfs_wait_count=$((rmtfs_wait_count + 1))
    done

    return 1
}

rmtfs_wait_for_mainline_device() {
    rmtfs_wait_timeout="${1:-5}"
    rmtfs_wait_count=0

    while [ "$rmtfs_wait_count" -lt "$rmtfs_wait_timeout" ]; do
        if rmtfs_find_mainline_device >/dev/null 2>&1; then
            return 0
        fi

        sleep 1
        rmtfs_wait_count=$((rmtfs_wait_count + 1))
    done

    return 1
}

rmtfs_service_was_active() {
    rmtfs_service_query="$1"

    case " $RMTFS_INITIAL_ACTIVE_UNITS " in
        *" $rmtfs_service_query "*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

rmtfs_get_active_service_unit() {
    for rmtfs_service_unit in rmtfs rmtfs-dir; do
        if systemd_service_exists "$rmtfs_service_unit" && \
           systemd_service_is_active "$rmtfs_service_unit"; then
            printf '%s\n' "$rmtfs_service_unit"
            return 0
        fi
    done

    return 1
}

# Record a daemon or service that appeared after the initial snapshot.
rmtfs_record_runtime_activation() {
    if [ "${RMTFS_RUNTIME_ACTIVATION_EXPECTED:-0}" -ne 1 ] || \
       [ "${RMTFS_DAEMON_WAS_RUNNING:-0}" -ne 0 ] || \
       ! rmtfs_process_running rmtfs; then
        return 0
    fi

    if [ "${RMTFS_DAEMON_STARTED_BY_TEST:-0}" -eq 0 ]; then
        RMTFS_DAEMON_STARTED_BY_TEST=1
        log_info "RMTFS runtime activation detected after the initial snapshot"
    fi

    rmtfs_started_unit=$(rmtfs_get_active_service_unit 2>/dev/null || true)
    if [ -n "$rmtfs_started_unit" ] && \
       ! rmtfs_service_was_active "$rmtfs_started_unit" && \
       [ "${RMTFS_SYSTEMD_STARTED_BY_TEST:-}" != "$rmtfs_started_unit" ]; then
        RMTFS_SYSTEMD_STARTED_BY_TEST="$rmtfs_started_unit"
        log_info "RMTFS service activation recorded for cleanup: $rmtfs_started_unit"
    fi
}

rmtfs_runtime_reset_state() {
    RMTFS_MODULE_NAME="rmtfs_mem"
    RMTFS_MODULE_PATH=""
    RMTFS_MODULE_WAS_LOADED=0
    RMTFS_MODULE_LOADED_BY_TEST=0
    RMTFS_MODULE_LOAD_ATTEMPTED=0
    RMTFS_MODULE_LOAD_FAILED=0
    RMTFS_CONFIG_VALUE="unknown"
    RMTFS_DT_PRESENT=0
    RMTFS_MAINLINE_DEVICE=""
    RMTFS_UIO_DEVICE=""
    RMTFS_MAINLINE_APPLICABLE=0
    RMTFS_LEGACY_APPLICABLE=0
    RMTFS_DAEMON_WAS_RUNNING=0
    RMTFS_DAEMON_STARTED_BY_TEST=0
    RMTFS_RUNTIME_ACTIVATION_EXPECTED=0
    RMTFS_INITIAL_ACTIVE_UNITS=""
    RMTFS_SYSTEMD_STARTED_BY_TEST=""
    RMTFS_SYSV_STARTED_BY_TEST=""
    RMTFS_RUNTIME_PREPARED=0
}

# Snapshot RMTFS state and load rmtfs_mem only on applicable DT platforms.
# Return values:
# 0 - RMTFS is applicable and the runtime snapshot was prepared
# 1 - preparation failed
# 2 - RMTFS is not applicable on this runtime device tree
# State variables assigned here are consumed by the sourced RMTFS suites.
# shellcheck disable=SC2034
rmtfs_runtime_prepare() {
    rmtfs_output_dir="${1:-.}"
    rmtfs_runtime_reset_state

    mkdir -p "$rmtfs_output_dir" 2>/dev/null || return 1

    RMTFS_CONFIG_VALUE=$(rmtfs_kernel_config_value)
    if [ "$RMTFS_CONFIG_VALUE" = "unknown" ]; then
        log_info "CONFIG_QCOM_RMTFS_MEM value is unavailable"
    else
        log_info "Kernel configuration reports CONFIG_QCOM_RMTFS_MEM=$RMTFS_CONFIG_VALUE"
    fi

    rmtfs_module_lookup=$(
        find_kernel_module "$RMTFS_MODULE_NAME" 2>&1
    )
    printf '%s\n' "$rmtfs_module_lookup" > \
        "$rmtfs_output_dir/rmtfs_module_lookup.log"
    RMTFS_MODULE_PATH=$(
        printf '%s\n' "$rmtfs_module_lookup" |
        awk '/^\// { print; exit }'
    )

    if [ -n "$RMTFS_MODULE_PATH" ]; then
        case "$RMTFS_MODULE_PATH" in
            "/lib/modules/$(uname -r)/"*)
                log_info "RMTFS module file found: $RMTFS_MODULE_PATH"
                ;;
            *)
                log_warn "Ignoring RMTFS module from a different kernel tree: $RMTFS_MODULE_PATH"
                RMTFS_MODULE_PATH=""
                ;;
        esac
    else
        log_info "RMTFS module file was not found for kernel $(uname -r)"
    fi

    if is_module_loaded "$RMTFS_MODULE_NAME"; then
        RMTFS_MODULE_WAS_LOADED=1
        log_info "RMTFS module snapshot: $RMTFS_MODULE_NAME was already loaded"
    else
        log_info "RMTFS module snapshot: $RMTFS_MODULE_NAME was not loaded"
    fi

    if rmtfs_process_running rmtfs; then
        RMTFS_DAEMON_WAS_RUNNING=1
        RMTFS_MAINLINE_APPLICABLE=1
        log_info "RMTFS daemon snapshot: rmtfs was already running"
    fi

    for rmtfs_service_unit in rmtfs rmtfs-dir; do
        if systemd_service_exists "$rmtfs_service_unit" && \
           systemd_service_is_active "$rmtfs_service_unit"; then
            RMTFS_INITIAL_ACTIVE_UNITS="${RMTFS_INITIAL_ACTIVE_UNITS} ${rmtfs_service_unit}"
            RMTFS_DAEMON_WAS_RUNNING=1
            RMTFS_MAINLINE_APPLICABLE=1
            log_info "RMTFS service snapshot: $rmtfs_service_unit was already active"
        fi
    done

    if rmtfs_dt_present; then
        RMTFS_DT_PRESENT=1
        RMTFS_MAINLINE_APPLICABLE=1
    fi

    RMTFS_MAINLINE_DEVICE=$(rmtfs_find_mainline_device 2>/dev/null || true)
    if [ -n "$RMTFS_MAINLINE_DEVICE" ]; then
        RMTFS_MAINLINE_APPLICABLE=1
        log_info "RMTFS shared-memory device found: $RMTFS_MAINLINE_DEVICE"
    fi

    RMTFS_UIO_DEVICE=$(rmtfs_find_uio_device 2>/dev/null || true)
    if [ -n "$RMTFS_UIO_DEVICE" ]; then
        RMTFS_MAINLINE_APPLICABLE=1
        log_info "RMTFS UIO shared-memory device found: $RMTFS_UIO_DEVICE"
    fi

    if is_module_loaded "$RMTFS_MODULE_NAME"; then
        RMTFS_MAINLINE_APPLICABLE=1
    fi

    if is_module_loaded msm_sharedmem || rmtfs_process_running rmt_storage; then
        RMTFS_LEGACY_APPLICABLE=1
    fi

    if [ "$RMTFS_MAINLINE_APPLICABLE" -eq 0 ] && \
       [ "$RMTFS_LEGACY_APPLICABLE" -eq 0 ]; then
        log_info "RMTFS kernel support alone is not an applicability signal without runtime DT or device evidence"
        RMTFS_RUNTIME_PREPARED=0
        return 2
    fi

    if [ "$RMTFS_DT_PRESENT" -eq 1 ] && \
       [ "$RMTFS_MODULE_WAS_LOADED" -eq 0 ] && \
       [ "$RMTFS_CONFIG_VALUE" != "y" ] && \
       [ "$RMTFS_CONFIG_VALUE" != "n" ]; then
        if [ -n "$RMTFS_MODULE_PATH" ]; then
            RMTFS_MODULE_LOAD_ATTEMPTED=1
            log_info "Loading $RMTFS_MODULE_NAME for applicable RMTFS device-tree hardware"

            if is_module_loaded "$RMTFS_MODULE_NAME"; then
                RMTFS_MODULE_WAS_LOADED=1
                log_info "RMTFS module became loaded after the initial snapshot and will be preserved"
            elif load_kernel_module "$RMTFS_MODULE_PATH"; then
                if is_module_loaded "$RMTFS_MODULE_NAME"; then
                    RMTFS_MODULE_LOADED_BY_TEST=1
                    RMTFS_RUNTIME_ACTIVATION_EXPECTED=1
                    log_pass "RMTFS module loaded by the test: $RMTFS_MODULE_NAME"
                else
                    RMTFS_MODULE_LOAD_FAILED=1
                    log_fail "RMTFS module load returned success but $RMTFS_MODULE_NAME is not listed as loaded"
                fi
            else
                RMTFS_MODULE_LOAD_FAILED=1
                log_fail "Unable to load RMTFS module: $RMTFS_MODULE_PATH"
            fi
        elif [ "$RMTFS_CONFIG_VALUE" = "m" ]; then
            RMTFS_MODULE_LOAD_ATTEMPTED=1
            RMTFS_MODULE_LOAD_FAILED=1
            log_fail "RMTFS DT hardware is present but the configured $RMTFS_MODULE_NAME module file was not found"
        else
            log_info "No loadable $RMTFS_MODULE_NAME module was found, checking the active shared-memory backend"
        fi
    fi

    if [ "$RMTFS_MODULE_LOADED_BY_TEST" -eq 1 ]; then
        rmtfs_wait_for_mainline_device 5 || true
    fi

    rmtfs_record_runtime_activation

    RMTFS_MAINLINE_DEVICE=$(rmtfs_find_mainline_device 2>/dev/null || true)
    RMTFS_UIO_DEVICE=$(rmtfs_find_uio_device 2>/dev/null || true)

    if [ "$RMTFS_MODULE_LOADED_BY_TEST" -eq 1 ] && \
       [ -z "$RMTFS_MAINLINE_DEVICE" ]; then
        log_warn "The RMTFS module loaded, but no /dev/qcom_rmtfs_mem device appeared"
    fi

    RMTFS_RUNTIME_PREPARED=1
    return 0
}

# Start the image-provided RMTFS service when it is not already running.
# Cleanup restores the initial service state.
rmtfs_start_service_if_available() {
    if rmtfs_process_running rmtfs; then
        rmtfs_record_runtime_activation
        return 0
    fi

    rmtfs_wait_for_process rmtfs 3 || true
    if rmtfs_process_running rmtfs; then
        rmtfs_record_runtime_activation
        return 0
    fi

    if [ -n "${RMTFS_MAINLINE_DEVICE:-}" ]; then
        rmtfs_service_candidates="rmtfs rmtfs-dir"
    else
        rmtfs_service_candidates="rmtfs-dir rmtfs"
    fi
    rmtfs_systemd_service_found=0

    for rmtfs_service_candidate in $rmtfs_service_candidates; do
        if ! systemd_service_exists "$rmtfs_service_candidate"; then
            continue
        fi

        rmtfs_systemd_service_found=1
        log_info "Starting image-provided RMTFS service: $rmtfs_service_candidate"
        RMTFS_RUNTIME_ACTIVATION_EXPECTED=1
        if systemd_service_start_safe "$rmtfs_service_candidate"; then
            if ! rmtfs_service_was_active "$rmtfs_service_candidate"; then
                RMTFS_SYSTEMD_STARTED_BY_TEST="$rmtfs_service_candidate"
            fi

            if rmtfs_wait_for_process rmtfs 5; then
                rmtfs_record_runtime_activation
                log_pass "RMTFS service started for functional validation: $rmtfs_service_candidate"
                return 0
            fi
        fi

        if systemd_service_is_active "$rmtfs_service_candidate" && \
           ! rmtfs_service_was_active "$rmtfs_service_candidate"; then
            RMTFS_SYSTEMD_STARTED_BY_TEST="$rmtfs_service_candidate"
        fi
        log_warn "RMTFS service did not become active: $rmtfs_service_candidate"

        if [ "${RMTFS_SYSTEMD_STARTED_BY_TEST:-}" = "$rmtfs_service_candidate" ]; then
            log_info "Stopping unsuccessful RMTFS service attempt: $rmtfs_service_candidate"
            if ! systemd_service_stop_safe "$rmtfs_service_candidate"; then
                log_warn "Unable to stop unsuccessful RMTFS service attempt: $rmtfs_service_candidate"
                return 1
            fi
            RMTFS_SYSTEMD_STARTED_BY_TEST=""
        fi
    done

    rmtfs_init_script="/etc/init.d/rmtfs"
    if [ -x "$rmtfs_init_script" ]; then
        log_info "Starting image-provided RMTFS SysV service: $rmtfs_init_script"
        RMTFS_RUNTIME_ACTIVATION_EXPECTED=1
        if "$rmtfs_init_script" start >/dev/null 2>&1; then
            RMTFS_SYSV_STARTED_BY_TEST="$rmtfs_init_script"

            if rmtfs_wait_for_process rmtfs 5; then
                rmtfs_record_runtime_activation
                log_pass "RMTFS SysV service started for functional validation: $rmtfs_init_script"
                return 0
            fi
        fi

        log_warn "RMTFS SysV service did not become active: $rmtfs_init_script"
        return 1
    fi

    if [ "$rmtfs_systemd_service_found" -eq 0 ]; then
        log_info "No image-provided RMTFS service definition was found"
    else
        log_warn "No image-provided RMTFS service started successfully"
    fi
    return 1
}

rmtfs_daemon_cmdline_readable() {
    rmtfs_daemon_pid=$(get_pid rmtfs 2>/dev/null || true)
    if [ -z "$rmtfs_daemon_pid" ] || \
       [ ! -r "/proc/$rmtfs_daemon_pid/cmdline" ]; then
        return 1
    fi

    return 0
}

rmtfs_daemon_uses_partitions() {
    rmtfs_daemon_pid=$(get_pid rmtfs 2>/dev/null || true)
    if [ -z "$rmtfs_daemon_pid" ] || \
       [ ! -r "/proc/$rmtfs_daemon_pid/cmdline" ]; then
        return 1
    fi

    tr '\0' '\n' < "/proc/$rmtfs_daemon_pid/cmdline" 2>/dev/null |
    grep -qE -- '^-[^-]*P'
}

# Restore service and module state captured by rmtfs_runtime_prepare().
rmtfs_runtime_cleanup() {
    rmtfs_cleanup_rc=0

    if [ "${RMTFS_RUNTIME_PREPARED:-0}" -ne 1 ]; then
        return 0
    fi

    if [ "${RMTFS_DAEMON_WAS_RUNNING:-0}" -eq 0 ]; then
        rmtfs_record_runtime_activation

        if [ -n "${RMTFS_SYSTEMD_STARTED_BY_TEST:-}" ] && \
           systemd_service_is_active "$RMTFS_SYSTEMD_STARTED_BY_TEST"; then
            log_info "Restoring RMTFS service snapshot by stopping $RMTFS_SYSTEMD_STARTED_BY_TEST"
            if ! systemd_service_stop_safe "$RMTFS_SYSTEMD_STARTED_BY_TEST"; then
                log_warn "Unable to stop RMTFS service activated during the test: $RMTFS_SYSTEMD_STARTED_BY_TEST"
                rmtfs_cleanup_rc=1
            fi
        fi

        if [ -n "${RMTFS_SYSV_STARTED_BY_TEST:-}" ]; then
            log_info "Restoring RMTFS SysV service snapshot"
            if ! "$RMTFS_SYSV_STARTED_BY_TEST" stop >/dev/null 2>&1; then
                log_warn "Unable to stop RMTFS SysV service started during the test"
                rmtfs_cleanup_rc=1
            fi
            RMTFS_SYSV_STARTED_BY_TEST=""
        fi

        if rmtfs_process_running rmtfs && \
           [ "${RMTFS_DAEMON_STARTED_BY_TEST:-0}" -eq 1 ]; then
            rmtfs_started_pid=$(get_pid rmtfs 2>/dev/null || true)
            if [ -n "$rmtfs_started_pid" ]; then
                log_info "Stopping the rmtfs process that appeared during the test: PID $rmtfs_started_pid"
                if ! kill_process "$rmtfs_started_pid"; then
                    rmtfs_cleanup_rc=1
                fi
            fi
        fi

        if ! rmtfs_wait_for_process_exit rmtfs 5; then
            log_warn "The rmtfs daemon is still running after service cleanup"
            rmtfs_cleanup_rc=1
        fi
    fi

    if [ "${RMTFS_MODULE_LOADED_BY_TEST:-0}" -eq 1 ]; then
        log_info "Removing RMTFS module loaded by this test: $RMTFS_MODULE_NAME"
        if unload_kernel_module "$RMTFS_MODULE_NAME" false; then
            RMTFS_MODULE_LOADED_BY_TEST=0
            log_pass "RMTFS module state restored to initially unloaded"
        else
            log_fail "Unable to remove RMTFS module loaded by this test"
            rmtfs_cleanup_rc=1
        fi
    else
        log_info "RMTFS module cleanup: module was not loaded by this test"
    fi

    return "$rmtfs_cleanup_rc"
}

# Detects and returns the first available media node (e.g., /dev/media0).
# Returns failure if no media nodes are present.
detect_media_node() {
    for node in /dev/media[0-9]*; do
        if [ -c "$node" ]; then
            printf '%s\n' "$node"
            return 0
        fi
    done
    return 1
}

# Runs the Python pipeline parser with a topology file to emit camera blocks.
# Returns structured per-pipeline output for further processing.
run_camera_pipeline_parser() {
    # Input: path to topo file (e.g., /tmp/cam_topo.txt)
    # Output: emits parse output to stdout
    TOPO_FILE="$1"

    if [ ! -f "$TOPO_FILE" ]; then
        log_error "Topology file $TOPO_FILE not found"
        return 1
    fi

PYTHON_SCRIPT="$TOOLS/camera/parse_media_topology.py"
    if [ ! -x "$PYTHON_SCRIPT" ]; then
        log_error "Camera pipeline parser script not found at $PYTHON_SCRIPT"
        return 1
    fi

    log_info "Invoking camera pipeline parser with $TOPO_FILE"
    python3 "$PYTHON_SCRIPT" "$TOPO_FILE"
}

# Shortcut to detect a media node, dump topology, and run the parser on it.
# Intended for quick standalone camera pipeline detection.
get_camera_pipeline_blocks() {
    TOPO_FILE="/tmp/parse_topo.$$"
    MEDIA_NODE=$(detect_media_node)
    if [ -z "$MEDIA_NODE" ]; then
        echo "[ERROR] Failed to detect media node" >&2
        return 1
    fi
    media-ctl -p -d "$MEDIA_NODE" >"$TOPO_FILE" 2>/dev/null
    PARSE_SCRIPT="${TOOLS}/camera/parse_media_topology.py"
    if [ ! -f "$PARSE_SCRIPT" ]; then
        echo "[ERROR] Python script $PARSE_SCRIPT not found" >&2
        rm -f "$TOPO_FILE"
        return 1
    fi
    python3 "$PARSE_SCRIPT" "$TOPO_FILE"
    ret=$?
    rm -f "$TOPO_FILE"
    return "$ret"
}

# Parses a single pipeline block file into shell variables and lists.
# Each key-value line sets up variables for media-ctl or yavta operations.
parse_pipeline_block() {
    block_file="$1"

    # Unset and export all variables that will be assigned
    unset SENSOR VIDEO FMT YAVTA_DEV YAVTA_FMT YAVTA_W YAVTA_H
    unset MEDIA_CTL_V_LIST MEDIA_CTL_L_LIST
    unset YAVTA_CTRL_PRE_LIST YAVTA_CTRL_LIST YAVTA_CTRL_POST_LIST

    export SENSOR VIDEO FMT YAVTA_DEV YAVTA_FMT YAVTA_W YAVTA_H
    export MEDIA_CTL_V_LIST MEDIA_CTL_L_LIST
    export YAVTA_CTRL_PRE_LIST YAVTA_CTRL_LIST YAVTA_CTRL_POST_LIST

    while IFS= read -r bline || [ -n "$bline" ]; do
        key=$(printf "%s" "$bline" | awk -F':' '{print $1}')
        val=$(printf "%s" "$bline" | sed 's/^[^:]*://')
        case "$key" in
            SENSOR) SENSOR=$val ;;
            VIDEO) VIDEO=$val ;;
            YAVTA_DEV) YAVTA_DEV=$val ;;
            YAVTA_W) YAVTA_W=$val ;;
            YAVTA_H) YAVTA_H=$val ;;
            YAVTA_FMT) YAVTA_FMT=$val ;;
            MEDIA_CTL_V) MEDIA_CTL_V_LIST="$MEDIA_CTL_V_LIST
$val" ;;
            MEDIA_CTL_L) MEDIA_CTL_L_LIST="$MEDIA_CTL_L_LIST
$val" ;;
            YAVTA_CTRL_PRE) YAVTA_CTRL_PRE_LIST="$YAVTA_CTRL_PRE_LIST
$val" ;;
            YAVTA_CTRL) YAVTA_CTRL_LIST="$YAVTA_CTRL_LIST
$val" ;;
            YAVTA_CTRL_POST) YAVTA_CTRL_POST_LIST="$YAVTA_CTRL_POST_LIST
$val" ;;
        esac
    done < "$block_file"

    # Fallback: if VIDEO is not emitted, use YAVTA_DEV
    if [ -z "$VIDEO" ] && [ -n "$YAVTA_DEV" ]; then
        VIDEO="$YAVTA_DEV"
    fi
}

# Applies media configuration (format and links) using media-ctl from parsed pipeline block.
# Mirrors manual flow:
#  - Global reset (prefer 'reset', fallback to -r)
#  - Pads use MBUS code (never '*P'); if USER_FORMAT ends with P, strip P for pads
#  - Strip any 'field:*' tokens from -V lines
#  - Apply ONLY these 2 links:
#      csiphy*:1 -> csid*:0
#      csid*:1   -> *rdi*:0
#  - Small settle before capture
configure_pipeline_block() {
    MEDIA_NODE="$1"
    USER_FORMAT="$2"
 
    # Reset graph
    if ! media-ctl -d "$MEDIA_NODE" reset >/dev/null 2>&1; then
        media-ctl -d "$MEDIA_NODE" -r >/dev/null 2>&1 || true
    fi
 
    # Apply pad formats (MBUS, never *P). Also strip 'field:*'.
    printf "%s\n" "$MEDIA_CTL_V_LIST" | while IFS= read -r vline || [ -n "$vline" ]; do
        [ -z "$vline" ] && continue
 
        curfmt="$(printf "%s" "$vline" | sed -n 's/.*fmt:\([^/]*\)\/.*/\1/p')"
        newfmt="$curfmt"
 
        if [ -n "$USER_FORMAT" ]; then
            case "$USER_FORMAT" in
                *P) newfmt="${USER_FORMAT%P}" ;;
                 *) newfmt="$USER_FORMAT" ;;
            esac
        else
            case "$curfmt" in
                *P) newfmt="${curfmt%P}" ;;
                 *) newfmt="$curfmt" ;;
            esac
        fi
 
        vline_new="$(printf "%s" "$vline" | sed -E "s/fmt:[^/]+/fmt:${newfmt}/")"
        vline_new="$(printf "%s" "$vline_new" | sed -E 's/ field:[^]]*//g')"
 
        if [ -n "$YAVTA_W" ] && [ -n "$YAVTA_H" ]; then
            vline_new="$(printf "%s" "$vline_new" \
                | sed -E "s/(fmt:[^/]+\/)[0-9]+x[0-9]+/\1${YAVTA_W}x${YAVTA_H}/")"
        fi
 
        media-ctl -d "$MEDIA_NODE" -V "$vline_new" >/dev/null 2>&1
    done
 
    # Apply ONLY the two links (no fragile case patterns; avoids ShellCheck parse issues).
    printf "%s\n" "$MEDIA_CTL_L_LIST" | while IFS= read -r lline || [ -n "$lline" ]; do
        [ -z "$lline" ] && continue
        sline="$(printf "%s" "$lline" | tr -d '"')"
        if [ "${sline#*csiphy*:1->*csid*:0*}" != "$sline" ]; then
            media-ctl -d "$MEDIA_NODE" -l "$lline" >/dev/null 2>&1
        elif [ "${sline#*csid*:1->*rdi*:0*}" != "$sline" ]; then
            media-ctl -d "$MEDIA_NODE" -l "$lline" >/dev/null 2>&1
        else
            : # ignore others
        fi
    done
 
    sleep 0.15
}
 
# Executes yavta capture with the same semantics as your manual call.
# Return codes:
#   0: PASS (>=1 frame captured)
#   1: FAIL (capture error)
#   2: SKIP (unsupported format)
#   3: SKIP (missing data)
execute_capture_block() {
    FRAMES="$1"
    FORMAT="$2"

    [ -z "$YAVTA_DEV" ] && return 3
    [ -z "$FORMAT" ] && return 3
    [ -z "$YAVTA_W" ] && return 3
    [ -z "$YAVTA_H" ] && return 3

    # Build args as separate, quoted tokens (fixes SC2086 safely)
    SFLAG="-s"
    SRES="${YAVTA_W}x${YAVTA_H}"

    CAPS="$(v4l2-ctl -D -d "$YAVTA_DEV" 2>/dev/null || true)"
    BFLAG="-B"
    if printf '%s\n' "$CAPS" | grep -qi 'MPlane'; then
        BMODE="capture-mplane"
    else
        BMODE="capture"
    fi

    sleep 0.12

    do_capture_once() {
        # $1 = mode (capture|capture-mplane)
        yavta "$BFLAG" "$1" -c -I -n "$FRAMES" -f "$FORMAT" "$SFLAG" "$SRES" \
              -F "$YAVTA_DEV" --capture="$FRAMES" --file='frame-#.bin' 2>&1
        return $?
    }

    OUT="$(do_capture_once "$BMODE")"; RET=$?
    if [ $RET -eq 0 ] && echo "$OUT" | grep -q "Captured [1-9][0-9]* frames"; then
        return 0
    fi
    echo "$OUT" | grep -qi "Unsupported video format" && return 2

    sleep 0.10
    OUT="$(do_capture_once "$BMODE")"; RET=$?
    if [ $RET -eq 0 ] && echo "$OUT" | grep -q "Captured [1-9][0-9]* frames"; then
        return 0
    fi
    echo "$OUT" | grep -qi "Unsupported video format" && return 2

    # Plane flip
    case "$BMODE" in
        capture) FLIPMODE="capture-mplane" ;;
        *)       FLIPMODE="capture" ;;
    esac
    OUT="$(do_capture_once "$FLIPMODE")"; RET=$?
    if [ $RET -eq 0 ] && echo "$OUT" | grep -q "Captured [1-9][0-9]* frames"; then
        return 0
    fi
    echo "$OUT" | grep -qi "Unsupported video format" && return 2

    # Try P<->non-P sibling of FORMAT
    case "$FORMAT" in *P) ALT="${FORMAT%P}" ;; *) ALT="${FORMAT}P" ;; esac
    FORMAT="$ALT"
    OUT="$(do_capture_once "$BMODE")"; RET=$?
    if [ $RET -eq 0 ] && echo "$OUT" | grep -q "Captured [1-9][0-9]* frames"; then
        return 0
    fi
    echo "$OUT" | grep -qi "Unsupported video format" && return 2

    OUT="$(do_capture_once "$FLIPMODE")"; RET=$?
    if [ $RET -eq 0 ] && echo "$OUT" | grep -q "Captured [1-9][0-9]* frames"; then
        return 0
    fi
    echo "$OUT" | grep -qi "Unsupported video format" && return 2

    return 1
}

print_planned_commands() {
    media_node="$1"
    pixfmt="$2"
 
    # Pads should use MBUS code (strip trailing 'P' if present)
    padfmt="$(printf '%s' "$pixfmt" | sed 's/P$//')"
 
    log_info "[CI] Planned sequence:"
    log_info " media-ctl -d $media_node --reset"
 
    # Pad formats: show MBUS (non-P) on -V lines
    if [ -n "$MEDIA_CTL_V_LIST" ]; then
        printf '%s\n' "$MEDIA_CTL_V_LIST" | while IFS= read -r vline; do
            [ -z "$vline" ] && continue
            vline_out="$(printf '%s' "$vline" | sed -E "s/fmt:[^/]+\/([0-9]+x[0-9]+)/fmt:${padfmt}\/\1/g")"
            log_info " media-ctl -d $media_node -V '$vline_out'"
        done
    fi
 
    # Links unchanged
    if [ -n "$MEDIA_CTL_L_LIST" ]; then
        printf '%s\n' "$MEDIA_CTL_L_LIST" | while IFS= read -r lline; do
            [ -z "$lline" ] && continue
            log_info " media-ctl -d $media_node -l '$lline'"
        done
    fi
 
    # Any pre/post yavta register writes (unchanged)
    if [ -n "$YAVTA_CTRL_PRE_LIST" ]; then
        printf '%s\n' "$YAVTA_CTRL_PRE_LIST" | while IFS= read -r ctrl; do
            [ -z "$ctrl" ] && continue
            dev="$(printf '%s' "$ctrl" | awk '{print $1}')"
            reg="$(printf '%s' "$ctrl" | awk '{print $2}')"
            val="$(printf '%s' "$ctrl" | awk '{print $3}')"
            [ -n "$dev" ] && [ -n "$reg" ] && [ -n "$val" ] && \
              log_info " yavta --no-query -w '$reg $val' $dev"
        done
    fi
 
    size_arg=""
    if [ -n "$YAVTA_W" ] && [ -n "$YAVTA_H" ]; then
        size_arg="-s ${YAVTA_W}x${YAVTA_H}"
    fi
    if [ -n "$YAVTA_DEV" ]; then
        # Show pixel format (SRGGB10P) only on the video node
        log_info " yavta -B capture-mplane -c -I -n $FRAMES -f $pixfmt $size_arg -F $YAVTA_DEV --capture=$FRAMES --file='frame-#.bin'"
    fi
 
    if [ -n "$YAVTA_CTRL_POST_LIST" ]; then
        printf '%s\n' "$YAVTA_CTRL_POST_LIST" | while IFS= read -r ctrl; do
            [ -z "$ctrl" ] && continue
            dev="$(printf '%s' "$ctrl" | awk '{print $1}')"
            reg="$(printf '%s' "$ctrl" | awk '{print $2}')"
            val="$(printf '%s' "$ctrl" | awk '{print $3}')"
            [ -n "$dev" ] && [ -n "$reg" ] && [ -n "$val" ] && \
              log_info " yavta --no-query -w '$reg $val' $dev"
        done
    fi
}

log_soc_info() {
    m=""; s=""; pv=""
    [ -r /sys/devices/soc0/machine ] && m="$(cat /sys/devices/soc0/machine 2>/dev/null)"
    [ -r /sys/devices/soc0/soc_id ] && s="$(cat /sys/devices/soc0/soc_id 2>/dev/null)"
    [ -r /sys/devices/soc0/platform_version ] && pv="$(cat /sys/devices/soc0/platform_version 2>/dev/null)"
    [ -n "$m" ] && log_info "SoC.machine: $m"
    [ -n "$s" ] && log_info "SoC.soc_id: $s"
    [ -n "$pv" ] && log_info "SoC.platform_version: $pv"
}

###############################################################################
# Platform detection (SoC / Target / Machine / OS) — POSIX, no sourcing files
# Sets & exports:
#   PLATFORM_KERNEL, PLATFORM_ARCH, PLATFORM_UNAME_S, PLATFORM_HOSTNAME
#   PLATFORM_SOC_MACHINE, PLATFORM_SOC_ID, PLATFORM_SOC_FAMILY
#   PLATFORM_DT_MODEL, PLATFORM_DT_COMPAT
#   PLATFORM_OS_LIKE, PLATFORM_OS_NAME
#   PLATFORM_OS_ID (lowercased /etc/os-release ID, e.g. ubuntu/debian/poky)
#   PLATFORM_OS_FAMILY (normalized: ubuntu | debian | yocto | unknown)
#   PLATFORM_TARGET, PLATFORM_MACHINE
###############################################################################
detect_platform() {
    # --- Basic uname/host ---
    PLATFORM_KERNEL="$(uname -r 2>/dev/null)"
    PLATFORM_ARCH="$(uname -m 2>/dev/null)"
    PLATFORM_UNAME_S="$(uname -s 2>/dev/null)"
    PLATFORM_HOSTNAME="$(hostname 2>/dev/null)"
 
    # --- soc0 details ---
    if [ -r /sys/devices/soc0/machine ]; then
        PLATFORM_SOC_MACHINE="$(cat /sys/devices/soc0/machine 2>/dev/null)"
    else
        PLATFORM_SOC_MACHINE=""
    fi
 
    if [ -r /sys/devices/soc0/soc_id ]; then
        PLATFORM_SOC_ID="$(cat /sys/devices/soc0/soc_id 2>/dev/null)"
    else
        PLATFORM_SOC_ID=""
    fi
 
    if [ -r /sys/devices/soc0/family ]; then
        PLATFORM_SOC_FAMILY="$(cat /sys/devices/soc0/family 2>/dev/null)"
    else
        PLATFORM_SOC_FAMILY=""
    fi
 
    # --- Root device-tree identity, never a child peripheral's compatible ---
    PLATFORM_DT_MODEL=""
    PLATFORM_DT_COMPAT=""
    if dp_dt_root=$(dt_runtime_root); then
        PLATFORM_DT_MODEL="$(dt_property_text "$dp_dt_root" model 2>/dev/null | head -n 1)"
        PLATFORM_DT_COMPAT="$(dt_property_text "$dp_dt_root" compatible 2>/dev/null || true)"
    fi
 
    # --- OS (parse, do not source /etc/os-release) ---
    PLATFORM_OS_ID=""
    PLATFORM_OS_LIKE=""
    PLATFORM_OS_NAME=""
    PLATFORM_OS_FAMILY="unknown"
    _os_cpe_name=""
    if [ -r /etc/os-release ]; then
        PLATFORM_OS_ID="$(
            awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null |
                tr '[:upper:]' '[:lower:]'
        )"
        PLATFORM_OS_LIKE="$(
            awk -F= '$1=="ID_LIKE"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null
        )"
        if [ -z "$PLATFORM_OS_LIKE" ]; then
            PLATFORM_OS_LIKE="$(
                awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null
            )"
        fi
        PLATFORM_OS_NAME="$(
            awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null
        )"
        _os_cpe_name="$(
            awk -F= '$1=="CPE_NAME"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null |
                tr '[:upper:]' '[:lower:]'
        )"
    fi

    _os_like_lc="$(printf '%s' "$PLATFORM_OS_LIKE" | tr '[:upper:]' '[:lower:]')"
    case "$PLATFORM_OS_ID" in
        ubuntu)
            PLATFORM_OS_FAMILY="ubuntu"
            ;;
        debian)
            PLATFORM_OS_FAMILY="debian"
            ;;
        poky)
            PLATFORM_OS_FAMILY="yocto"
            ;;
        *)
            case "$_os_like_lc" in
                *ubuntu*)
                    # Ubuntu derivatives commonly report ID_LIKE="ubuntu debian"
                    # (both tokens present). Check for the Ubuntu token before
                    # the Debian fallback below so these are classified as
                    # ubuntu, not debian, keeping Ubuntu-compatible package
                    # policy accurate.
                    PLATFORM_OS_FAMILY="ubuntu"
                    ;;
                *debian*)
                    # Debian derivatives other than Ubuntu (e.g. Raspbian, Devuan).
                    PLATFORM_OS_FAMILY="debian"
                    ;;
                *poky*)
                    PLATFORM_OS_FAMILY="yocto"
                    ;;
                *)
                    case "$_os_cpe_name" in
                        *openembedded*)
                            # Covers qcom-distro and other Yocto/OpenEmbedded
                            # builds that set neither ID=poky nor ID_LIKE.
                            PLATFORM_OS_FAMILY="yocto"
                            ;;
                    esac
                    ;;
            esac
            ;;
    esac
 
    # --- Target guess (mutually-exclusive; generic names only) ---
    lc_compat="$(printf '%s %s' "$PLATFORM_DT_MODEL" "$PLATFORM_DT_COMPAT" \
                 | tr '[:upper:]' '[:lower:]')"
 
    case "$lc_compat" in
        # Kodiak: qcs6490 / RB3 Gen2
        *qcs6490*|*kodiak*|*rb3gen2*|*rb3-gen2*|*rb3*gen2*)
            PLATFORM_TARGET="Kodiak"
            ;;
        # LeMans family: qcs9100, qcs9075, SA8775P, IQ-9075-EVK (accept 'lemand' too)
        *qcs9100*|*qcs9075*|*lemans*|*lemand*|*sa8775p*|*iq-9075-evk*)
            PLATFORM_TARGET="LeMans"
            ;;
        # Monaco: qcs8300
        *qcs8300*|*monaco*)
            PLATFORM_TARGET="Monaco"
            ;;
        # Agatti: QRB2210 RB1 Core Kit
        *qrb2210*|*agatti*|*rb1-core-kit*)
            PLATFORM_TARGET="Agatti"
            ;;
        # Talos: QCS615 ADP Air
        *qcs615*|*talos*|*adp-air*)
            PLATFORM_TARGET="Talos"
            ;;
        *)
            PLATFORM_TARGET="unknown"
            ;;
    esac
 
    # --- Human-friendly machine name ---
    if [ -n "$PLATFORM_DT_MODEL" ]; then
        PLATFORM_MACHINE="$PLATFORM_DT_MODEL"
    else
        if [ -n "$PLATFORM_SOC_MACHINE" ]; then
            PLATFORM_MACHINE="$PLATFORM_SOC_MACHINE"
        else
            PLATFORM_MACHINE="$PLATFORM_HOSTNAME"
        fi
    fi
 
    # Export for callers (and to silence SC2034 in this file)
    export \
      PLATFORM_KERNEL PLATFORM_ARCH PLATFORM_UNAME_S PLATFORM_HOSTNAME \
      PLATFORM_SOC_MACHINE PLATFORM_SOC_ID PLATFORM_SOC_FAMILY \
      PLATFORM_DT_MODEL PLATFORM_DT_COMPAT PLATFORM_OS_LIKE PLATFORM_OS_NAME \
      PLATFORM_OS_ID PLATFORM_OS_FAMILY \
      PLATFORM_TARGET PLATFORM_MACHINE
 
    return 0
}

# -----------------------------------------------------------------------------
# platform_runtime_identity
#
# Prints a lowercased, space-joined identity string built from all available
# platform evidence (soc0 sysfs, device-tree model/compatible, and any vars
# already exported by detect_platform). Callers treat an empty result as
# "no match" rather than falling back to a name heuristic.
# This is the single source of truth for board identity shared by audio,
# video, and any other subsystem library.
# -----------------------------------------------------------------------------
platform_runtime_identity() {
    pri_identity="${PLATFORM_MACHINE:-} ${PLATFORM_TARGET:-}"
    pri_identity="$pri_identity ${PLATFORM_SOC_MACHINE:-}"
    pri_identity="$pri_identity ${PLATFORM_DT_MODEL:-}"
    pri_identity="$pri_identity ${PLATFORM_DT_COMPAT:-}"

    for pri_dtf in \
        /proc/device-tree/model \
        /proc/device-tree/compatible \
        /sys/firmware/devicetree/base/model \
        /sys/firmware/devicetree/base/compatible
    do
        if [ -r "$pri_dtf" ]; then
            pri_dtv="$(tr '\000' ' ' <"$pri_dtf" 2>/dev/null || true)"
            pri_identity="$pri_identity $pri_dtv"
        fi
    done

    printf '%s\n' "$pri_identity" | tr '[:upper:]' '[:lower:]'
}

# -----------------------------------------------------------------------------
# platform_identity_matches <substr>
#
# Returns 0 when <substr> (case-insensitive) appears anywhere in the runtime
# platform identity string produced by platform_runtime_identity().
# Returns 1 when there is no match or the identity string is empty.
# -----------------------------------------------------------------------------
platform_identity_matches() {
    pim_tok="$1"
    [ -n "$pim_tok" ] || return 1

    pim_identity="$(platform_runtime_identity)"
    pim_tok_l="$(printf '%s' "$pim_tok" | tr '[:upper:]' '[:lower:]')"

    case "$pim_identity" in
        *"$pim_tok_l"*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# -----------------------------------------------------------------------------
# platform_soc_codename
#
# Prints the Qualcomm SoC codename used by distro package names (kodiak,
# lemans, monaco, talos, hamoa, purwa, glymur), derived from the runtime
# platform identity (root DT model/compatible and soc0 machine). Prints
# "unknown" and returns 1 when the identity matches none of them.
# -----------------------------------------------------------------------------
platform_soc_codename() {
    psc_identity="$(platform_runtime_identity)"

    # Each entry is the codename followed by the SoC and board tokens that
    # identify it. X1P64100 is a Hamoa part, only X1P42100 is Purwa.
    for psc_entry in \
        'lemans|qcs9100|qcs9075|sa8775p|iq-9075' \
        'monaco|qcs8300|qcs8275|iq-8275' \
        'kodiak|qcs6490|qcm6490|rb3gen2' \
        'talos|qcs615|sm6150|iq-615' \
        'purwa|x1p42100|iq-x5121' \
        'hamoa|x1e80100|x1e78100|x1e001de|x1p64100|iq-x7181' \
        'glymur'
    do
        psc_name="${psc_entry%%|*}"
        if printf '%s\n' "$psc_identity" | grep -Eq "$psc_entry"; then
            printf '%s\n' "$psc_name"
            return 0
        fi
    done

    printf '%s\n' "unknown"
    return 1
}

# ---------- minimal root / FS helpers (Yocto-safe, no underscores) ----------
isroot() { uid="$(id -u 2>/dev/null || echo 1)"; [ "$uid" -eq 0 ]; }

iswritabledir() { d="$1"; [ -d "$d" ] && [ -w "$d" ]; }

# file_create_error <file>
# Create or truncate <file> the way a shell redirect does, which also fails on
# a filesystem the kernel remounted read-only after an I/O error, where
# "test -w" on the directory can still pass. A redirect that fails runs
# nothing, so call this before a command whose stderr or result goes to
# <file>, to tell an evidence directory that cannot be written from a failed
# command. Prints nothing and returns 0 when <file> could be created, else
# prints the shell's error text (e.g. "Read-only file system") and returns 1.
# shellcheck disable=SC2317
file_create_error() {
    if fce_err=$( { : >"$1"; } 2>&1 ); then
        return 0
    fi
    printf '%s\n' "${fce_err##*: }"
    return 1
}

mountpointfor() {
  p="$1"
  awk -v p="$p" '
    BEGIN{best="/"; bestlen=1}
    {
      mp=$2
      if (index(p, mp)==1 && length(mp)>bestlen) { best=mp; bestlen=length(mp) }
    }
    END{print best}
  ' /proc/mounts 2>/dev/null
}

# path_fs_type <path> [mounts-file]
# Print the type of the filesystem that holds <path>, after resolving
# symbolic links in its existing directories, such as tmpfs for a /var/log
# that links into a RAM-backed /var/volatile. The last [mounts-file] (default
# /proc/mounts) entry of the longest matching mount point wins, so a mount
# stacked over another one is reported. Returns 1 when the path or the mount
# table cannot be read.
path_fs_type() {
    [ -n "$1" ] || return 1
    if [ -d "$1" ]; then
        pft_path=$(CDPATH='' cd "$1" 2>/dev/null && pwd -P) || return 1
    else
        pft_dir=$(CDPATH='' cd "$(dirname "$1")" 2>/dev/null && pwd -P) || return 1
        pft_path="${pft_dir%/}/${1##*/}"
    fi
    awk -v p="$pft_path" '
        {
            mp = $2
            gsub(/\\040/, " ", mp)
            if (mp == "/" || p == mp || index(p, mp "/") == 1) {
                if (length(mp) >= best) { best = length(mp); fs = $3 }
            }
        }
        END { if (fs == "") exit 1; print fs }
    ' "${2:-/proc/mounts}" 2>/dev/null
}

tryremountrw() {
  path="$1"
  mp="$(mountpointfor "$path")"
  [ -n "$mp" ] || mp="/"
  if mount -o remount,rw "$mp" 2>/dev/null; then
    printf '%s\n' "$mp"
    return 0
  fi
  return 1
}

# ---------------- DSP autolink (generic, sudo-free, no underscores) ----------------
# Env:
#   FASTRPC_DSP_AUTOLINK=yes|no    (default: yes)
#   FASTRPC_DSP_SRC=/path/to/dsp   (force a source dir)
#   FASTRPC_AUTOREMOUNT=yes|no     (default: no)  allow remount rw if needed
#   FASTRPC_AUTOREMOUNT_RO=yes|no  (default: yes) remount ro after linking
ensure_usr_lib_dsp_symlinks() {
  [ "${FASTRPC_DSP_AUTOLINK:-yes}" = "yes" ] || { log_info "DSP autolink disabled"; return 0; }
 
  dsptgt="/usr/lib/dsp"
 
  # If already populated, skip
  if [ -d "$dsptgt" ]; then
    if find "$dsptgt" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
      log_info "$dsptgt already populated, skipping DSP autolink"
      return 0
    fi
  fi
 
  # Choose source: explicit env wins, else discover
  if [ -n "${FASTRPC_DSP_SRC:-}" ] && [ -d "$FASTRPC_DSP_SRC" ]; then
    dspsrc="$FASTRPC_DSP_SRC"
  else
    # Best-effort platform hints (detect_platform may exist in functestlib)
    if command -v detect_platform >/dev/null 2>&1; then detect_platform >/dev/null 2>&1 || true; fi
    hintstr="$(printf '%s %s %s %s' \
      "${PLATFORM_SOC_ID:-}" "${PLATFORM_DT_MODEL:-}" "${PLATFORM_DT_COMPAT:-}" "${PLATFORM_TARGET:-}" \
      | tr '[:upper:]' '[:lower:]')"
 
    candidateslist="$(find /usr/share/qcom -maxdepth 6 -type d -name dsp 2>/dev/null | sort)"
    best=""; bestscore=-1; bestcount=-1
    IFS='
'
    for d in $candidateslist; do
      [ -d "$d" ] || continue
      if ! find "$d" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
        continue
      fi
      score=0
      pathlc="$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')"
      for tok in $hintstr; do
        [ -n "$tok" ] || continue
        case "$pathlc" in *"$tok"*) score=$((score+1));; esac
      done
      cnt="$(find "$d" -mindepth 1 -maxdepth 1 -printf '.' 2>/dev/null | wc -c | tr -d ' ')"
      if [ "$score" -gt "$bestscore" ] || { [ "$score" -eq "$bestscore" ] && [ "$cnt" -gt "$bestcount" ]; }; then
        best="$d"; bestscore="$score"; bestcount="$cnt"
      fi
    done
    unset IFS
    dspsrc="$best"
  fi
 
  if [ -z "$dspsrc" ]; then
    log_warn "No DSP skeleton source found under /usr/share/qcom, skipping autolink."
    return 0
  fi
 
  # Must be root on Yocto (no sudo). If not root, skip safely.
  if ! isroot; then
    log_warn "Not root; cannot write to $dsptgt on Yocto (no sudo). Skipping DSP autolink."
    return 0
  fi
 
  # Ensure target dir exists; handle read-only rootfs if requested
  remounted=""
  mountpt=""
  if ! mkdir -p "$dsptgt" 2>/dev/null; then
    if [ "${FASTRPC_AUTOREMOUNT:-no}" = "yes" ]; then
      mountpt="$(tryremountrw "$dsptgt")" || {
        log_warn "Rootfs read-only and remount failed, skipping DSP autolink."
        return 0
      }
      remounted="yes"
      if ! mkdir -p "$dsptgt" 2>/dev/null; then
        log_warn "mkdir -p $dsptgt still failed after remount, skipping."
        if [ -n "$mountpt" ] && [ "${FASTRPC_AUTOREMOUNT_RO:-yes}" = "yes" ]; then
          mount -o remount,ro "$mountpt" 2>/dev/null || true
        fi
        return 0
      fi
    else
      log_warn "Rootfs likely read-only. Set FASTRPC_AUTOREMOUNT=yes to remount rw automatically."
      return 0
    fi
  fi
 
  # If something appeared meanwhile, stop (idempotent)
  if find "$dsptgt" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
    log_info "$dsptgt now contains entries, not linking from $dspsrc"
    if [ -n "$remounted" ] && [ -n "$mountpt" ] && [ "${FASTRPC_AUTOREMOUNT_RO:-yes}" = "yes" ]; then
      mount -o remount,ro "$mountpt" 2>/dev/null || true
    fi
    return 0
  fi
 
  # Link both files and directories; don't clobber existing names
  log_info "Linking DSP artifacts from: $dspsrc → $dsptgt"
  linked=0
  for f in "$dspsrc"/*; do
    [ -e "$f" ] || continue
    base="$(basename "$f")"
    if [ ! -e "$dsptgt/$base" ]; then
      if ln -s "$f" "$dsptgt/$base" 2>/dev/null; then
        linked=$((linked+1))
      else
        log_warn "ln -s failed: $f"
      fi
    fi
  done
 
  # Final visibility + sanity
  if find "$dsptgt" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then
    log_info "DSP autolink complete ($linked link(s))"
    find "$dsptgt" \
      -mindepth 1 \
      -maxdepth 1 \
      -printf '%M %u %g %6s %TY-%Tm-%Td %TH:%TM %p\n' 2>/dev/null \
      | sed 's/^/[INFO] /' \
      || true
  else
    log_warn "DSP autolink finished but $dsptgt is still empty, source may contain only nested content or FS is RO."
  fi
 
  # Optionally restore read-only
  if [ -n "$remounted" ] && [ -n "$mountpt" ] && [ "${FASTRPC_AUTOREMOUNT_RO:-yes}" = "yes" ]; then
    mount -o remount,ro "$mountpt" 2>/dev/null || true
  fi
}

# --- Ensure rootfs has minimum size (defaults to 2GiB) -----------------------
# Usage: ensure_rootfs_min_size [min_gib]
# - Checks / size (df -P /) in KiB. If < min, runs resize2fs on the rootfs device.
# - Logs to $LOG_DIR/resize2fs.log if LOG_DIR is set, else /tmp/resize2fs.log.
ensure_rootfs_min_size() {
    min_gib="${1:-2}"
    min_kb=$((min_gib*1024*1024))

    total_kb="$(df -P / 2>/dev/null | awk 'NR==2{print $2}')"
    [ -n "$total_kb" ] || { log_warn "df check failed; skipping resize."; return 0; }

    if [ "$total_kb" -ge "$min_kb" ] 2>/dev/null; then
        log_info "Rootfs size OK (>=${min_gib}GiB)."
        return 0
    fi

    # Pick root device: prefer by-partlabel/rootfs, else actual source of /
    root_dev="/dev/disk/by-partlabel/rootfs"
    if [ ! -e "$root_dev" ]; then
        if command -v findmnt >/dev/null 2>&1; then
            root_dev="$(findmnt -n -o SOURCE / 2>/dev/null | head -n1)"
        else
            root_dev="$(awk '$2=="/"{print $1; exit}' /proc/mounts 2>/dev/null)"
        fi
    fi

    # Detect filesystem type robustly
    fstype=""
    if command -v blkid >/dev/null 2>&1; then
        fstype="$(blkid -o value -s TYPE "$root_dev" 2>/dev/null | head -n1)"
        case "$fstype" in
            *TYPE=*)
                fstype="$(printf '%s' "$fstype" | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')"
                ;;
        esac
        if [ -z "$fstype" ] && command -v lsblk >/dev/null 2>&1; then
            fstype="$(lsblk -no FSTYPE "$root_dev" 2>/dev/null | head -n1)"
        fi
        if [ -z "$fstype" ]; then
            fstype="$(blkid "$root_dev" 2>/dev/null | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')"
        fi
        case "$fstype" in
            ext2|ext3|ext4) : ;;
            *)
                log_warn "Rootfs type '${fstype:-unknown}' not ext*, skipping resize."
                return 0
                ;;
        esac
    fi

    log_dir="${LOG_DIR:-/tmp}"
    mkdir -p "$log_dir" 2>/dev/null || true

    if command -v resize2fs >/dev/null 2>&1; then
        mib="$(printf '%s\n' "$total_kb" | awk '{printf "%d",$1/1024}')"
        log_info "Rootfs <${min_gib}GiB (${mib} MiB). Resizing filesystem on $root_dev ..."
        if resize2fs "$root_dev" >>"$log_dir/resize2fs.log" 2>&1; then
            log_pass "resize2fs completed on $root_dev (see $log_dir/resize2fs.log)."
        else
            log_warn "resize2fs failed on $root_dev (see $log_dir/resize2fs.log)."
        fi
    else
        log_warn "resize2fs not available; skipping resize."
    fi
    return 0
}
# check_network_status_rc [interface]
# Silent, read-only probe, returning 0 reachable, 2 IP/reachability unverified,
# or 1 without a usable uplink. Bind the probe to the discovered interface.
# Env overrides:
#   NET_PROBE_ROUTE_IP=1.1.1.1
#   NET_PING_HOST=8.8.8.8
check_network_status_rc() (
    net_ping_host="${NET_PING_HOST:-8.8.8.8}"
    net_probe_uplink="$(get_network_uplink_ipv4 "${1:-}")" || return 1
    net_probe_iface="${net_probe_uplink%% *}"
    if command -v ping >/dev/null 2>&1; then
        if ping -I "$net_probe_iface" -c 1 -W 2 "$net_ping_host" >/dev/null 2>&1 \
           || ping -I "$net_probe_iface" -c 1 -w 2 "$net_ping_host" >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 2
)

# ---- Interface snapshot (INFO log only) ----
net_log_iface_snapshot() {
    net_ifc="$1"
    [ -n "$net_ifc" ] || { unset net_ifc; return 0; }

    net_admin="DOWN"
    net_oper="unknown"
    net_carrier="0"
    net_ip="none"

    if command -v ip >/dev/null 2>&1 && ip -o link show "$net_ifc" >/dev/null 2>&1; then
        if ip -o link show "$net_ifc" | awk -F'[<>]' '{print $2}' | grep -qw UP; then
            net_admin="UP"
        fi
    elif command -v ifconfig >/dev/null 2>&1; then
        if ifconfig "$net_ifc" 2>/dev/null | grep -qw UP; then
            net_admin="UP"
        fi
    fi
    [ -r "/sys/class/net/$net_ifc/operstate" ] && net_oper="$(cat "/sys/class/net/$net_ifc/operstate" 2>/dev/null)"
    [ -r "/sys/class/net/$net_ifc/carrier"   ] && net_carrier="$(cat "/sys/class/net/$net_ifc/carrier"   2>/dev/null)"

    if command -v get_ip_address >/dev/null 2>&1; then
        net_ip="$(get_ip_address "$net_ifc" 2>/dev/null)"
        [ -n "$net_ip" ] || net_ip="none"
    fi

    log_info "[NET] ${net_ifc}: admin=${net_admin} oper=${net_oper} carrier=${net_carrier} ip=${net_ip}"

    unset net_ifc net_admin net_oper net_carrier net_ip
}

# ---- Bring the system online if possible (0 OK, 2 IP/no-internet, 1 no IP) ----
ensure_network_online() {
    check_network_status_rc; net_rc=$?
    case "$net_rc" in
        0)
            ensure_reasonable_clock || log_warn "Proceeding in limited-network mode."
            unset net_rc
            return 0
            ;;
        2)
            log_info "[NET] A valid IP address is already assigned, preserving the existing network configuration"
            log_info "[NET] The generic reachability probe was inconclusive, endpoint-specific validation will continue"
            ensure_reasonable_clock || log_warn "Proceeding in limited-network mode."
            unset net_rc
            return 2
            ;;
    esac

    net_nmcli_available=0
    if command -v nmcli >/dev/null 2>&1 &&
       nmcli general status >/dev/null 2>&1; then
        net_nmcli_available=1
        log_info "[NET] NetworkManager is available through nmcli"
    elif command -v systemd_service_is_active >/dev/null 2>&1; then
        if systemd_service_is_active NetworkManager; then
            log_info "[NET] NetworkManager service is active"
        elif systemd_service_is_active systemd-networkd; then
            log_info "[NET] systemd-networkd service is active"
        elif systemd_service_is_active connman; then
            log_info "[NET] ConnMan service is active"
        elif command -v check_systemd_services >/dev/null 2>&1; then
            check_systemd_services NetworkManager systemd-networkd connman || true
        fi
    fi

    net_had_any_ip=0

    # -------- Ethernet pass --------
    net_ifaces=""
    if command -v get_ethernet_interfaces >/dev/null 2>&1; then
        net_ifaces="$(get_ethernet_interfaces 2>/dev/null)"
    fi

    for net_ifc in $net_ifaces; do
        net_log_iface_snapshot "$net_ifc"

        if command -v is_link_up >/dev/null 2>&1; then
            if ! is_link_up "$net_ifc"; then
                log_info "[NET] ${net_ifc}: link=down, skipping DHCP"
                continue
            fi
        fi

        if [ "$net_nmcli_available" -eq 1 ]; then
            log_info "[NET] ${net_ifc}: requesting an existing NetworkManager connection"
            run_with_timeout 15 \
                nmcli device connect "$net_ifc" >/dev/null 2>&1 || true
        else
            log_info "[NET] ${net_ifc}: bringing up and requesting DHCP..."
            if command -v bringup_interface >/dev/null 2>&1; then
                bringup_interface "$net_ifc" 2 2 || true
            fi

            if command -v run_dhcp_client >/dev/null 2>&1; then
                run_dhcp_client "$net_ifc" 10 >/dev/null 2>&1 || true
            elif command -v try_dhcp_client_safe >/dev/null 2>&1; then
                try_dhcp_client_safe "$net_ifc" 8 || true
            fi
        fi

        net_log_iface_snapshot "$net_ifc"

        check_network_status_rc "$net_ifc"
        net_rc=$?
        case "$net_rc" in
            0)
                log_pass "[NET] ${net_ifc}: internet reachable"
                ensure_reasonable_clock || log_warn "Proceeding in limited-network mode."
                unset net_ifaces net_ifc net_rc net_had_any_ip net_nmcli_available
                return 0
                ;;
            2)
                log_warn "[NET] ${net_ifc}: IP assigned but internet not reachable"
                log_warn "[NET] Preserving the existing interface state for endpoint-specific validation"
                unset net_ifaces net_ifc net_rc net_had_any_ip net_nmcli_available
                return 2
                ;;
            1)
                log_info "[NET] ${net_ifc}: still no IP after DHCP attempt"
                ;;
        esac
    done

    # -------- Wi-Fi pass (with bounded retry) --------
    net_wifi=""
    if command -v get_wifi_interface >/dev/null 2>&1; then
        net_wifi="$(get_wifi_interface 2>/dev/null || echo "")"
    fi
    if [ -n "$net_wifi" ]; then
        net_log_iface_snapshot "$net_wifi"
        if [ "$net_nmcli_available" -eq 1 ]; then
            log_info "[NET] ${net_wifi}: using the existing NetworkManager configuration"
        else
            log_info "[NET] ${net_wifi}: bringing up Wi-Fi..."
            if command -v bringup_interface >/dev/null 2>&1; then
                bringup_interface "$net_wifi" 2 2 || true
            fi
        fi

        net_creds=""
        if command -v get_wifi_credentials >/dev/null 2>&1; then
            net_creds="$(get_wifi_credentials "" "" 2>/dev/null || true)"
        fi

        # ---- New: retry knobs (env-overridable) ----
        wifi_max_attempts="${NET_WIFI_RETRIES:-2}"
        wifi_retry_delay="${NET_WIFI_RETRY_DELAY:-5}"
        if [ -z "$wifi_max_attempts" ] || [ "$wifi_max_attempts" -lt 1 ] 2>/dev/null; then
            wifi_max_attempts=1
        fi
        if [ -z "$wifi_retry_delay" ] || [ "$wifi_retry_delay" -lt 0 ] 2>/dev/null; then
            wifi_retry_delay=0
        fi

        wifi_attempt=1
        while [ "$wifi_attempt" -le "$wifi_max_attempts" ]; do
            if [ "$wifi_max_attempts" -gt 1 ]; then
                log_info "[NET] ${net_wifi}: Wi-Fi attempt ${wifi_attempt}/${wifi_max_attempts}"
            fi

            if [ -n "$net_creds" ]; then
                net_ssid="$(printf '%s\n' "$net_creds" | awk '{print $1}')"
                net_pass="$(printf '%s\n' "$net_creds" | awk '{print $2}')"
                log_info "[NET] ${net_wifi}: trying nmcli for SSID='${net_ssid}'"
                if command -v wifi_connect_nmcli >/dev/null 2>&1; then
                    wifi_connect_nmcli "$net_wifi" "$net_ssid" "$net_pass" || true
                fi

                # If nmcli brought us up, do NOT fall back to wpa_supplicant
                check_network_status_rc "$net_wifi"
                net_rc=$?
                if [ "$net_rc" -eq 1 ]; then
                    log_info "[NET] ${net_wifi}: falling back to wpa_supplicant + DHCP"
                    if command -v wifi_connect_wpa_supplicant >/dev/null 2>&1; then
                        wifi_connect_wpa_supplicant "$net_wifi" "$net_ssid" "$net_pass" || true
                    fi
                    if command -v run_dhcp_client >/dev/null 2>&1; then
                        run_dhcp_client "$net_wifi" 10 >/dev/null 2>&1 || true
                    fi
                fi
            else
                if [ "$net_nmcli_available" -eq 1 ]; then
                    log_info "[NET] ${net_wifi}: no credentials provided, requesting a saved NetworkManager connection"
                    run_with_timeout 15 \
                        nmcli device connect "$net_wifi" >/dev/null 2>&1 || true
                else
                    log_info "[NET] ${net_wifi}: no credentials provided, DHCP only"
                    if command -v run_dhcp_client >/dev/null 2>&1; then
                        run_dhcp_client "$net_wifi" 10 >/dev/null 2>&1 || true
                    fi
                fi
            fi

            net_log_iface_snapshot "$net_wifi"
            check_network_status_rc "$net_wifi"
            net_rc=$?
            case "$net_rc" in
                0)
                    log_pass "[NET] ${net_wifi}: internet reachable"
                    ensure_reasonable_clock || log_warn "Proceeding in limited-network mode."
                    unset net_wifi net_ifaces net_ifc net_rc net_had_any_ip net_creds net_ssid net_pass wifi_attempt wifi_max_attempts wifi_retry_delay net_nmcli_available
                    return 0
                    ;;
                2)
                    log_warn "[NET] ${net_wifi}: IP assigned but internet not reachable"
                    log_warn "[NET] Preserving the existing interface state for endpoint-specific validation"
                    unset net_wifi net_ifaces net_ifc net_rc net_had_any_ip net_creds net_ssid net_pass wifi_attempt wifi_max_attempts wifi_retry_delay net_nmcli_available
                    return 2
                    ;;
                1)
                    log_info "[NET] ${net_wifi}: still no IP after connect/DHCP attempt"
                    ;;
            esac

            # If not last attempt, cooldown + cleanup before retry
            if [ "$wifi_attempt" -lt "$wifi_max_attempts" ]; then
                if [ "$net_nmcli_available" -eq 1 ]; then
                    log_info "[NET] ${net_wifi}: preserving NetworkManager state before retry"
                else
                    if command -v wifi_cleanup >/dev/null 2>&1; then
                        wifi_cleanup "$net_wifi" || true
                    fi
                    if command -v bringup_interface >/dev/null 2>&1; then
                        bringup_interface "$net_wifi" 2 2 || true
                    fi
                fi
                if [ "$wifi_retry_delay" -gt 0 ] 2>/dev/null; then
                    log_info "[NET] ${net_wifi}: retrying in ${wifi_retry_delay}s"
                    sleep "$wifi_retry_delay"
                fi
            fi

            wifi_attempt=$((wifi_attempt + 1))
        done
    fi

    # -------- DHCP/route/DNS fixup (udhcpc script) --------
    net_script_path=""
    if command -v ensure_udhcpc_script >/dev/null 2>&1; then
        net_script_path="$(ensure_udhcpc_script 2>/dev/null || echo "")"
    fi
    if [ -n "$net_script_path" ] &&
       [ "$net_nmcli_available" -ne 1 ]; then
        log_info "[NET] udhcpc default.script present, refreshing leases"
        for net_ifc in $net_ifaces $net_wifi; do
            [ -n "$net_ifc" ] || continue
            if command -v run_dhcp_client >/dev/null 2>&1; then
                run_dhcp_client "$net_ifc" 8 >/dev/null 2>&1 || true
            fi
        done
        check_network_status_rc; net_rc=$?
        case "$net_rc" in
            0)
                log_pass "[NET] connectivity restored after udhcpc fixup"
                ensure_reasonable_clock || log_warn "Proceeding in limited-network mode."
                unset net_script_path net_ifaces net_wifi net_ifc net_rc net_had_any_ip net_nmcli_available
                return 0
                ;;
            2)
                log_warn "[NET] IP present but still no internet after udhcpc fixup"
                net_had_any_ip=1
                ;;
        esac
    fi

    if [ "$net_had_any_ip" -eq 1 ] 2>/dev/null; then
        unset net_script_path net_ifaces net_wifi net_ifc net_rc net_had_any_ip net_nmcli_available
        return 2
    fi
    unset net_script_path net_ifaces net_wifi net_ifc net_rc net_had_any_ip net_nmcli_available
    return 1
}

# Return the first numeric token found in input (helps when tools return multi-PID / noisy output)
sanitize_pid() {
    # Return first numeric token from input (single PID) or empty
    printf '%s' "$1" \
      | tr -d '\r' \
      | tr -c '0-9 \n' ' ' \
      | awk '{print $1; exit}'
}

get_pids_by_name() {
    name="$1"
 
    if [ -z "$name" ]; then
        return 1
    fi
 
    # Print one PID per line (sanitized), for all processes whose basename matches $name
    ps -ef 2>/dev/null | awk -v n="$name" '
        NR==1 { next }
        {
            cmd=$8
            sub(".*/", "", cmd)
            if (cmd == n) { print $2 }
        }' | while IFS= read -r p; do
            p_clean=$(sanitize_pid "$p")
            if [ -n "$p_clean" ]; then
                printf '%s\n' "$p_clean"
            fi
        done
}
 
# get_one_pid_by_name <name> [all]
#
# Without 'all': prints the lowest (oldest) matching PID, returns 1 if none found.
# With 'all':    prints all matching PIDs space-separated, returns 1 if none found.
#
# Note: /proc/<pid>/comm is truncated to 15 chars by the kernel.
get_one_pid_by_name() {
    gopn_name="$1"
    gopn_mode="${2:-}"
    gopn_pids=""
    gopn_first_pid=""
 
    for gopn_d in /proc/[0-9]*; do
        [ -r "$gopn_d/comm" ] || continue
        gopn_comm=$(tr -d '\r\n' <"$gopn_d/comm" 2>/dev/null)
        [ "$gopn_comm" = "$gopn_name" ] || continue
 
        gopn_pid=${gopn_d#/proc/}
        gopn_pid=$(sanitize_pid "$gopn_pid")
        [ -n "$gopn_pid" ] || continue
 
        if [ -z "$gopn_first_pid" ] || [ "$gopn_pid" -lt "$gopn_first_pid" ]; then
            gopn_first_pid="$gopn_pid"
        fi
 
        if [ -z "$gopn_pids" ]; then
            gopn_pids="$gopn_pid"
        else
            gopn_pids="$gopn_pids $gopn_pid"
        fi
    done
 
    [ -n "$gopn_pids" ] || return 1
 
    if [ "$gopn_mode" = "all" ]; then
        printf '%s\n' "$gopn_pids"
    else
        printf '%s\n' "$gopn_first_pid"
    fi
}

# Wait until PID is alive (kill -0 succeeds) or timeout seconds elapse.
wait_pid_alive() {
    pid="$1"
    timeout="${2:-10}"
 
    pid=$(sanitize_pid "$pid")
    case "$pid" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac
 
    i=0
    while [ "$i" -lt "$timeout" ]; do
        if kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# Kill process for the given PID
kill_process() {
    PID="$1"
    KILL_TERM_GRACE="${KILL_TERM_GRACE:-5}"
    KILL_KILL_GRACE="${KILL_KILL_GRACE:-5}"
    SELF_PID="$$"
 
    case "$PID" in
        ''|*[!0-9]*)
            log_warn "Refusing to kill non-numeric PID '$PID'"
            return 1
            ;;
    esac
 
    # Safety checks
    if [ "$PID" -eq 1 ] || [ "$PID" -eq "$SELF_PID" ]; then
        log_warn "Refusing to kill PID $PID (init or self)"
        return 1
    fi
 
    if ! kill -0 "$PID" 2>/dev/null; then
        log_info "Process $PID not running"
        return 0
    fi
 
    log_info "Sending SIGTERM to PID $PID"
    kill -TERM "$PID" 2>/dev/null
    sleep "$KILL_TERM_GRACE"
 
    if kill -0 "$PID" 2>/dev/null; then
        log_info "Sending SIGKILL to PID $PID"
        kill -KILL "$PID" 2>/dev/null
        sleep "$KILL_KILL_GRACE"
    fi
 
    if kill -0 "$PID" 2>/dev/null; then
        log_warn "Failed to kill process $PID"
        return 1
    fi
 
    log_info "Process $PID terminated successfully"
    return 0
}

# device_node_users <device-node>
# Print "<pid> <comm>" for every process that holds <device-node> open, found
# through the /proc/<pid>/fd links, without fuser or lsof. Processes whose fd
# directory is unreadable are not seen, so run as root for a complete answer.
# Returns 0 when a user was found, 1 when none and 2 when <device-node> is
# not a character or block device.
device_node_users() (
    target=$(readlink -f "$1") || exit 2
    [ -c "$target" ] || [ -b "$target" ] || exit 2
    found=1
    for fd in /proc/[0-9]*/fd/*; do
        [ "$(readlink "$fd" 2>/dev/null)" = "$target" ] || continue
        pid=${fd#/proc/}
        pid=${pid%%/*}
        comm=$(cat "/proc/$pid/comm" 2>/dev/null) || comm=unknown
        printf '%s %s\n' "$pid" "$comm"
        found=0
    done
    exit "$found"
)

# device_genpd_consumers <device-dir> [genpd-bus-devices-dir]
# Print the sysfs directory of every virtual device that the PM domain core
# registered for <device-dir> because its driver attached several PM domains
# (dev_pm_domain_attach_by_id, _by_name or dev_pm_domain_attach_list). Each
# one is named "genpd:<index>:<device name>" on the genpd bus
# (genpd_dev_pm_attach_by_id), and its runtime PM, not that of <device-dir>,
# gates its domain. A candidate whose of_node differs from the one of
# <device-dir> is ignored. The bus directory defaults to
# /sys/bus/genpd/devices. Returns 0 when one was found, 1 when none and 2
# when <device-dir> is not a directory.
device_genpd_consumers() (
    [ -d "${1:-}" ] || exit 2
    name=${1%/}
    name=${name##*/}
    bus=${2:-/sys/bus/genpd/devices}
    of=""
    if [ -e "$1/of_node" ]; then
        of=$(readlink -f "$1/of_node" 2>/dev/null) || of=""
    fi
    found=1
    for dev in "$bus"/genpd:*:"$name"; do
        [ -d "$dev" ] || continue
        index=${dev##*/genpd:}
        index=${index%:"$name"}
        case "$index" in
            ''|*[!0-9]*)
                continue
                ;;
        esac
        if [ -n "$of" ] && [ -e "$dev/of_node" ] &&
           [ "$(readlink -f "$dev/of_node" 2>/dev/null)" != "$of" ]; then
            continue
        fi
        path=$(cd "$dev" && pwd -P) || continue
        printf '%s\n' "$path"
        found=0
    done
    exit "$found"
)

# device_link_exists <consumer-dir> <supplier-dir>
# Return 0 when the driver core lists a device link from <consumer-dir> to
# <supplier-dir>, that is <consumer-dir>/supplier:<bus>:<name> exists
# (devlink_add_symlinks), where <bus> is the subsystem of <supplier-dir>.
# Returns 1 when there is no such link and 2 when a directory is missing.
device_link_exists() {
    [ -d "${1:-}" ] && [ -d "${2:-}" ] || return 2
    dle_bus=""
    if [ -e "$2/subsystem" ]; then
        dle_bus=$(readlink -f "$2/subsystem" 2>/dev/null) || dle_bus=""
        dle_bus=${dle_bus##*/}
    fi
    dle_name=${2%/}
    dle_name=${dle_name##*/}
    [ -e "$1/supplier:$dle_bus:$dle_name" ] || [ -L "$1/supplier:$dle_bus:$dle_name" ]
}

# device_runtime_status_wait <state> <timeout-seconds> <log-file> <device-dir>...
# Poll power/runtime_status of every <device-dir> about once a second until
# all of them report <state> in the same poll, without changing PM policy.
# Every reading is appended to <log-file> as "<elapsed> <status> <device>".
# The states active, suspended, suspending and resuming are waited on.
# Output: the elapsed seconds on success. Otherwise "<device> <status>" for
# the device that ended the wait, or for every device not in <state> when
# the timeout expired.
# Returns 0 when all reached <state>, 1 on timeout, 2 when a status is
# unreadable, 3 when a device reports "unsupported" (runtime PM disabled)
# and 4 for any other state, such as "error".
device_runtime_status_wait() (
    want=$1
    limit=$2
    log=$3
    shift 3
    [ "$#" -gt 0 ] || exit 2
    started=$(get_monotonic_seconds)
    while :; do
        pending=""
        for dev in "$@"; do
            if ! state=$(cat "$dev/power/runtime_status" 2>/dev/null); then
                printf '%s unreadable\n' "$dev"
                exit 2
            fi
            elapsed=$(($(get_monotonic_seconds) - started))
            printf '%s %s %s\n' "$elapsed" "$state" "$dev" >>"$log"
            case "$state" in
                "$want")
                    ;;
                active|suspended|suspending|resuming)
                    pending="$pending$dev $state
"
                    ;;
                unsupported)
                    printf '%s %s\n' "$dev" "$state"
                    exit 3
                    ;;
                *)
                    printf '%s %s\n' "$dev" "${state:-empty}"
                    exit 4
                    ;;
            esac
        done
        if [ -z "$pending" ]; then
            printf '%s\n' "$elapsed"
            exit 0
        fi
        if [ "$elapsed" -ge "$limit" ]; then
            printf '%s' "$pending"
            exit 1
        fi
        sleep 1
    done
)

# device_runtime_active_snapshot <output-file> <device-dir>...
# Write "<device> <ms>" with power/runtime_active_time of every device, or
# "<device> unavailable" when it cannot be read as a number.
# Returns 0 when every value was read, 1 otherwise or when <output-file>
# cannot be written.
device_runtime_active_snapshot() (
    out=$1
    shift
    : >"$out" || exit 1
    rc=0
    for dev in "$@"; do
        ms=$(kernel_attribute_value "$dev/power/runtime_active_time")
        if ! is_unsigned_number "$ms"; then
            ms=unavailable
            rc=1
        fi
        printf '%s %s\n' "$dev" "$ms" >>"$out" || exit 1
    done
    exit "$rc"
)

# device_runtime_active_advanced <before-snapshot> <after-snapshot>
# Compare two device_runtime_active_snapshot files and print
# "<device> before=<ms> after=<ms> advanced|not-advanced" for every device
# of <before-snapshot>. A device absent from <after-snapshot> or a value
# that is not a number counts as not advanced.
# Returns 0 when every device advanced, 1 otherwise and 2 when a file is
# unreadable or <before-snapshot> is empty.
device_runtime_active_advanced() {
    [ -r "$1" ] && [ -r "$2" ] && [ -s "$1" ] || return 2
    awk '
        FILENAME == ARGV[1] { order[++n] = $1; before[$1] = $2; next }
        { after[$1] = $2 }
        END {
            bad = 0
            for (i = 1; i <= n; i++) {
                dev = order[i]
                b = before[dev]
                a = (dev in after) ? after[dev] : "unavailable"
                ok = (b ~ /^[0-9]+$/ && a ~ /^[0-9]+$/ && a + 0 > b + 0)
                printf "%s before=%s after=%s %s\n", dev, b, a, ok ? "advanced" : "not-advanced"
                if (!ok)
                    bad = 1
            }
            exit bad
        }
    ' "$1" "$2"
}

# genpd_summary_device_domains <summary-file> <device>...
# Print "<domain> <status> <device-name> <runtime-status>" for every given
# device, a name or a sysfs path, attached to a PM domain in a copy of
# /sys/kernel/debug/pm_genpd/pm_genpd_summary (genpd summary_show). Kernels
# name an attached device by its kobject path or by its dev_name, so the
# last path components are matched. A domain status is "on" or
# "off-<state index>". Returns 0 when a device was found, 1 when none and 2
# when <summary-file> is unreadable.
genpd_summary_device_domains() {
    [ -r "$1" ] || return 2
    gsdd_file=$1
    shift
    awk -v names="$*" '
        BEGIN {
            count = split(names, list, " ")
            for (i = 1; i <= count; i++) {
                sub(/.*\//, "", list[i])
                want[list[i]] = 1
            }
        }
        /^-+$/ { body = 1; next }
        !body { next }
        /^[^[:space:]]/ { domain = $1; status = $2; next }
        domain != "" {
            name = $1
            sub(/.*\//, "", name)
            if (name in want) {
                printf "%s %s %s %s\n", domain, status, name, ($2 == "" ? "unknown" : $2)
                found = 1
            }
        }
        END { exit !found }
    ' "$gsdd_file"
}

# genpd_summary_domain_block <summary-file> <domain>
# Print the lines of <domain> in a copy of pm_genpd_summary: its state line,
# its child domains and every attached device with its runtime status, so
# the holders of a domain that stays on are visible. Returns 0 when the
# domain was found, 1 when not and 2 when <summary-file> is unreadable.
genpd_summary_domain_block() {
    [ -r "$1" ] || return 2
    awk -v domain="$2" '
        /^-+$/ { body = 1; next }
        !body { next }
        /^[^[:space:]]/ { inside = ($1 == domain); if (inside) found = 1 }
        inside && NF { print }
        END { exit !found }
    ' "$1"
}

# is_process_running <name>
#
# Checks whether a process with the given <name> is currently running.
#
# Behavior:
#  - Returns 0 if at least one matching process exists; returns 1 otherwise.
#  - Logs a clear status line:
#       "Process '<name>' is running."  OR  "Process '<name>' is not running."
#  - Uses get_one_pid_by_name "<name>" all to gather *all* matching PIDs.
#  - If multiple instances exist, logs the PID list as a summary.
is_process_running() {
    ipr_name="$1"
 
    ipr_pids=$(get_one_pid_by_name "$ipr_name" all 2>/dev/null) || {
        log_info "Process '$ipr_name' is not running."
        return 1
    }
 
    log_info "Process '$ipr_name' is running."
 
    # Extra summary only if multiple instances exist
    case "$ipr_pids" in
        *" "*)
            log_info "Process '$ipr_name' instances: $ipr_pids"
            ;;
    esac
 
    # Always print PID -> cmdline/comm for CI debug (single or multiple)
    # ShellCheck-safe iteration: split spaces to newlines.
    printf '%s\n' "$ipr_pids" | tr ' ' '\n' | while IFS= read -r ipr_pid; do
        ipr_pid=$(sanitize_pid "$ipr_pid")
        [ -n "$ipr_pid" ] || continue
 
        # PID may have exited between collection and inspection
        if [ ! -d "/proc/$ipr_pid" ]; then
            log_info "Process '$ipr_name' PID $ipr_pid is no longer present in /proc"
            continue
        fi
 
        ipr_cmd=""
        if [ -r "/proc/$ipr_pid/cmdline" ]; then
            ipr_cmd=$(tr '\000' ' ' <"/proc/$ipr_pid/cmdline" 2>/dev/null)
        fi
 
        if [ -n "$ipr_cmd" ]; then
            log_info "Process '$ipr_name' PID $ipr_pid cmdline: $ipr_cmd"
        else
            ipr_comm=""
            if [ -r "/proc/$ipr_pid/comm" ]; then
                ipr_comm=$(tr -d '\r\n' <"/proc/$ipr_pid/comm" 2>/dev/null)
            fi
            log_info "Process '$ipr_name' PID $ipr_pid comm: ${ipr_comm:-unknown}"
        fi
    done
 
    return 0
}

get_pid() {
    if [ -z "$1" ]; then
        log_info "Usage: get_pid <process_name>"
        return 1
    fi

    process_name="$1"
    pid=""

    # Prefer pgrep if available (fast + clean)
    if command -v pgrep >/dev/null 2>&1; then
        pid=$(pgrep -x "$process_name" 2>/dev/null | awk 'NR==1 {print; exit}')
    fi

    # POSIX fallback: ps
    if [ -z "$pid" ]; then
        pid=$(ps -e 2>/dev/null | awk -v name="$process_name" '$NF == name { print $1; exit }')
    fi

    if [ -n "$pid" ]; then
        printf '%s\n' "$pid"
        return 0
    fi

    log_info "Process '$process_name' not found."
    return 1
}

# Returns the size of the given file in bytes using stat, with fallbacks for portability across systems.
# Prints 0 and returns failure if the file does not exist or the size cannot be determined reliably.
file_size_bytes() {
  file_path="$1"
  size=""

  [ -f "$file_path" ] || {
    printf '%s\n' "0"
    return 1
  }

  # Prefer GNU stat first.
  size="$(stat -c %s "$file_path" 2>/dev/null || true)"
  case "$size" in
    ''|*[!0-9]*)
      size=""
      ;;
  esac

  # Fall back to BSD stat only if GNU form did not work.
  if [ -z "$size" ]; then
    size="$(stat -f %z "$file_path" 2>/dev/null || true)"
    case "$size" in
      ''|*[!0-9]*)
        size=""
        ;;
    esac
  fi

  # Final portable fallback.
  if [ -z "$size" ]; then
    size="$(wc -c <"$file_path" 2>/dev/null | awk '{print $1}')"
    case "$size" in
      ''|*[!0-9]*)
        size=""
        ;;
    esac
  fi

  if [ -z "$size" ]; then
    printf '%s\n' "0"
    return 1
  fi

  printf '%s\n' "$size"
  return 0
}

# Return the first /proc/interrupts line matching the given pattern.
# Prints the full line and returns 0 on success, 1 if no match is found.
get_interrupt_line_by_name() {
    pattern="$1"
    [ -n "$pattern" ] || return 1
    grep "$pattern" /proc/interrupts 2>/dev/null | head -n 1
}

# Extract only numeric per-CPU interrupt counters from a /proc/interrupts line.
# Prints one counter per line, stopping at the first non-numeric token after the IRQ field.
extract_interrupt_cpu_counts() {
    printf '%s\n' "$1" | awk '
        {
            seen_irq = 0
            for (i = 1; i <= NF; i++) {
                if (seen_irq == 0) {
                    if ($i ~ /:$/) {
                        seen_irq = 1
                    }
                    continue
                }
                if ($i ~ /^[0-9]+$/) {
                    print $i
                } else {
                    break
                }
            }
        }
    '
}

# Count extracted per-CPU interrupt counters.
# Prints the count as a decimal integer.
count_interrupt_cpu_counts() {
    printf '%s\n' "$1" | awk 'NF { c++ } END { print c + 0 }'
}

# ---------------------------------------------------------------------------
# Partition / mount validation helpers
# ---------------------------------------------------------------------------

# Check whether a mountpoint exists in /proc/mounts.
partition_mount_exists() {
    part_path="$1"

    [ -n "$part_path" ] || return 1
    [ -r /proc/mounts ] || return 1

    awk -v p="$part_path" '
        $2 == p { found=1; exit }
        END { exit(found ? 0 : 1) }
    ' /proc/mounts 2>/dev/null
}

# Print the mount source for a mountpoint.
partition_get_mount_source() {
    part_path="$1"

    [ -n "$part_path" ] || return 1
    [ -r /proc/mounts ] || return 1

    awk -v p="$part_path" '
        $2 == p { print $1; exit }
    ' /proc/mounts 2>/dev/null
}

# Print the filesystem type for a mountpoint.
partition_get_mount_fstype() {
    part_path="$1"

    [ -n "$part_path" ] || return 1
    [ -r /proc/mounts ] || return 1

    awk -v p="$part_path" '
        $2 == p { print $3; exit }
    ' /proc/mounts 2>/dev/null
}

# Print the mount options for a mountpoint.
partition_get_mount_options() {
    part_path="$1"

    [ -n "$part_path" ] || return 1
    [ -r /proc/mounts ] || return 1

    awk -v p="$part_path" '
        $2 == p { print $4; exit }
    ' /proc/mounts 2>/dev/null
}

# Log platform details using existing helpers where available.
partition_log_platform_details() {
    log_info "----- Partition platform details -----"

    if command -v detect_platform >/dev/null 2>&1; then
        detect_platform >/dev/null 2>&1 || true
    fi

    if [ -n "${PLATFORM_MACHINE:-}" ]; then
        log_info "Platform machine: ${PLATFORM_MACHINE}"
    fi
    if [ -n "${PLATFORM_TARGET:-}" ]; then
        log_info "Platform target: ${PLATFORM_TARGET}"
    fi
    if [ -n "${PLATFORM_OS_NAME:-}" ]; then
        log_info "Platform OS: ${PLATFORM_OS_NAME}"
    fi
    if [ -n "${PLATFORM_KERNEL:-}" ]; then
        log_info "Platform kernel: ${PLATFORM_KERNEL}"
    else
        log_info "Platform kernel: $(uname -r 2>/dev/null)"
    fi
    if [ -n "${PLATFORM_ARCH:-}" ]; then
        log_info "Platform arch: ${PLATFORM_ARCH}"
    else
        log_info "Platform arch: $(uname -m 2>/dev/null)"
    fi

    if command -v log_soc_info >/dev/null 2>&1; then
        log_soc_info || true
    fi

    log_info "----- End partition platform details -----"
}

# Log mount/storage inventory for post-boot debug visibility.
partition_log_mount_inventory() {
    log_info "----- Partition / mount inventory -----"

    if command -v findmnt >/dev/null 2>&1; then
        log_info "findmnt output:"
        findmnt -R / 2>/dev/null | while IFS= read -r line; do
            [ -n "$line" ] && log_info "[findmnt] $line"
        done
    else
        log_warn "findmnt not available"
    fi

    if [ -r /proc/mounts ]; then
        log_info "/proc/mounts output:"
        while IFS= read -r line; do
            [ -n "$line" ] && log_info "[mounts] $line"
        done < /proc/mounts
    else
        log_warn "/proc/mounts not readable"
    fi

    if command -v lsblk >/dev/null 2>&1; then
        log_info "lsblk output:"
        lsblk -o NAME,TYPE,FSTYPE,SIZE,MOUNTPOINT,PARTLABEL,UUID 2>/dev/null | while IFS= read -r line; do
            [ -n "$line" ] && log_info "[lsblk] $line"
        done
    else
        log_warn "lsblk not available"
    fi

    if command -v blkid >/dev/null 2>&1; then
        log_info "blkid output:"
        blkid 2>/dev/null | while IFS= read -r line; do
            [ -n "$line" ] && log_info "[blkid] $line"
        done
    else
        log_warn "blkid not available"
    fi

    log_info "----- End partition / mount inventory -----"
}

# Log failed mount/fs related systemd units. Return 1 if any are failed.
partition_systemd_mount_failures() {
    part_found_failed=0

    if ! command -v systemctl >/dev/null 2>&1; then
        log_info "systemctl not available; skipping failed mount/fs unit scan"
        return 0
    fi

    systemctl --failed --no-legend --plain 2>/dev/null | while IFS= read -r line; do
        unit_name=$(printf '%s\n' "$line" | awk '{print $1}')
        [ -n "$unit_name" ] || continue

        case "$unit_name" in
            *.mount|systemd-fsck*|local-fs.target|local-fs-pre.target)
                log_warn "Failed systemd mount/fs unit: $line"
                printf '%s\n' "$unit_name"
                ;;
        esac
    done > /tmp/partition_failed_units.$$ 2>/dev/null

    if [ -s /tmp/partition_failed_units.$$ ]; then
        part_found_failed=1
    fi
    rm -f /tmp/partition_failed_units.$$ 2>/dev/null || true

    if [ "$part_found_failed" -eq 1 ]; then
        return 1
    fi

    return 0
}

# Check overall systemd readiness.
# Args:
# $1 = allow_degraded (0/1, default 0)
partition_systemd_is_ready() {
    part_allow_degraded="${1:-0}"
    part_state=""

    if ! command -v systemctl >/dev/null 2>&1; then
        log_info "systemctl not available; skipping systemd readiness check"
        return 0
    fi

    part_state="$(systemctl is-system-running 2>/dev/null || true)"
    [ -n "$part_state" ] || part_state="unknown"

    case "$part_state" in
        running)
            log_info "systemd state: $part_state"
            return 0
            ;;
        degraded)
            if [ "$part_allow_degraded" = "1" ]; then
                log_warn "systemd state: $part_state (accepted)"
                return 0
            fi
            log_fail "systemd state: $part_state"
            return 1
            ;;
        *)
            log_fail "systemd state: $part_state"
            return 1
            ;;
    esac
}

# Validate the system is boot-ready enough for partition checks.
# Args:
# $1 = allow_degraded (0/1, default 0)
# $2 = require_boot_ready (0/1, default 1)
# $3 = require_systemd (0/1, default 0)
partition_check_boot_ready() {
    part_allow_degraded="${1:-0}"
    part_require_boot_ready="${2:-1}"
    part_require_systemd="${3:-0}"

    log_info "----- Boot readiness check -----"

    if ! command -v systemctl >/dev/null 2>&1; then
        if [ "$part_require_systemd" = "1" ]; then
            log_fail "systemctl not available but systemd readiness is required"
            return 1
        fi
        log_info "systemctl not available; boot readiness check skipped"
        return 0
    fi

    if ! partition_systemd_is_ready "$part_allow_degraded"; then
        return 1
    fi

    if command -v systemd_service_exists >/dev/null 2>&1; then
        if systemd_service_exists local-fs.target; then
            if command -v systemd_service_is_active >/dev/null 2>&1; then
                if ! systemd_service_is_active local-fs.target; then
                    log_fail "local-fs.target is not active"
                    return 1
                fi
                log_info "local-fs.target is active"
            fi
        fi
    fi

    if [ "$part_require_boot_ready" = "1" ]; then
        if systemctl list-jobs --no-legend 2>/dev/null | grep -q '\.mount'; then
            log_warn "Pending systemd mount jobs are still present"
        fi
    fi

    if ! partition_systemd_mount_failures; then
        log_fail "One or more mount/fs-related systemd units are failed"
        return 1
    fi

    log_info "----- End boot readiness check -----"
    return 0
}

# Trigger an autofs mountpoint by touching the path in a non-destructive way.
partition_trigger_autofs() {
    part_path="$1"

    [ -n "$part_path" ] || return 1

    log_info "Triggering autofs path: $part_path"

    if [ ! -e "$part_path" ]; then
        log_fail "Autofs trigger path does not exist: $part_path"
        return 1
    fi

    if [ -d "$part_path" ]; then
        ls "$part_path" >/dev/null 2>&1 || true
        stat "$part_path" >/dev/null 2>&1 || true
    else
        stat "$part_path" >/dev/null 2>&1 || true
    fi

    if [ ! -r "$part_path" ] && [ ! -x "$part_path" ] && [ ! -d "$part_path" ]; then
        log_fail "Autofs trigger path is not accessible: $part_path"
        return 1
    fi

    sleep 1
    return 0
}

# Non-destructive RW probe for a mountpoint.
partition_check_rw() {
    part_path="$1"
    part_testfile=""
    part_now=""

    [ -n "$part_path" ] || return 1
    [ -d "$part_path" ] || {
        log_fail "RW probe path is not a directory: $part_path"
        return 1
    }

    part_now="$(date +%s 2>/dev/null || echo 0)"
    part_testfile="$part_path/.partition_rw_test_${part_now}_$$"

    if ! ( umask 077 && printf 'partition-rw-test\n' > "$part_testfile" ); then
        log_fail "RW probe write failed at $part_path"
        return 1
    fi

    sync >/dev/null 2>&1 || true

    if [ ! -f "$part_testfile" ]; then
        log_fail "RW probe file was not created at $part_path"
        return 1
    fi

    if ! rm -f "$part_testfile" 2>/dev/null; then
        log_fail "RW probe cleanup failed at $part_path"
        return 1
    fi

    log_info "RW probe passed at $part_path"
    return 0
}

# Validate a single mount entry.
# Args:
# $1 = path
# $2 = expected fs regex (ex: ext4|erofs|autofs|vfat)
# $3 = rw required (0/1)
# $4 = autofs trigger (0/1)
partition_validate_mount() {
    part_path="$1"
    part_expected_fs="$2"
    part_rw_required="${3:-0}"
    part_autofs_trigger="${4:-0}"

    part_src_before=""
    part_fs_before=""
    part_opts_before=""
    part_src_after=""
    part_fs_after=""
    part_opts_after=""
    part_fs_ok=0

    [ -n "$part_path" ] || {
        log_fail "partition_validate_mount: empty mount path"
        return 1
    }

    if ! partition_mount_exists "$part_path"; then
        log_fail "Required mountpoint is missing: $part_path"
        return 1
    fi

    part_src_before="$(partition_get_mount_source "$part_path" 2>/dev/null)"
    part_fs_before="$(partition_get_mount_fstype "$part_path" 2>/dev/null)"
    part_opts_before="$(partition_get_mount_options "$part_path" 2>/dev/null)"

    log_info "Mount before validation: path=$part_path source=${part_src_before:-unknown} fstype=${part_fs_before:-unknown} opts=${part_opts_before:-unknown}"

    if [ "$part_autofs_trigger" = "1" ] || [ "$part_fs_before" = "autofs" ]; then
        if ! partition_trigger_autofs "$part_path"; then
            log_fail "Autofs trigger failed for $part_path"
            return 1
        fi
    fi

    part_src_after="$(partition_get_mount_source "$part_path" 2>/dev/null)"
    part_fs_after="$(partition_get_mount_fstype "$part_path" 2>/dev/null)"
    part_opts_after="$(partition_get_mount_options "$part_path" 2>/dev/null)"

    log_info "Mount after validation: path=$part_path source=${part_src_after:-unknown} fstype=${part_fs_after:-unknown} opts=${part_opts_after:-unknown}"

    if [ -n "$part_expected_fs" ]; then
        if printf '%s\n' "$part_fs_before" | grep -Eq "^(${part_expected_fs})$"; then
            part_fs_ok=1
        fi
        if printf '%s\n' "$part_fs_after" | grep -Eq "^(${part_expected_fs})$"; then
            part_fs_ok=1
        fi

        if [ "$part_fs_ok" -ne 1 ]; then
            log_fail "Filesystem type mismatch for $part_path: expected=(${part_expected_fs}) actual_before=${part_fs_before:-unknown} actual_after=${part_fs_after:-unknown}"
            return 1
        fi
    fi

    if [ "$part_rw_required" = "1" ]; then
        if ! printf '%s\n' "$part_opts_after" | grep -Eq '(^|,)rw(,|$)'; then
            if ! printf '%s\n' "$part_opts_before" | grep -Eq '(^|,)rw(,|$)'; then
                log_fail "Mountpoint is not RW as required: $part_path"
                return 1
            fi
        fi

        if ! partition_check_rw "$part_path"; then
            return 1
        fi
    fi

    log_pass "Mount validation passed: $part_path"
    return 0
}

# Validate a semicolon-separated mount matrix.
# Entry format:
# /path:fs1,fs2:rw_required:autofs_trigger
# Example:
# /efi:autofs,vfat:0:1;/var/lib/tee:ext4:1:0
partition_validate_mount_matrix() {
    part_matrix="$1"
    part_fail_count=0
    part_entry=""
    part_path=""
    part_expected=""
    part_rw_required=""
    part_autofs_trigger=""
    oldifs="$IFS"

    if [ -z "$part_matrix" ]; then
        log_fail "partition_validate_mount_matrix: empty mount matrix"
        return 1
    fi

    IFS=';'
    for part_entry in $part_matrix; do
        [ -n "$part_entry" ] || continue

        part_path="$(printf '%s\n' "$part_entry" | awk -F: '{print $1}')"
        part_expected="$(printf '%s\n' "$part_entry" | awk -F: '{print $2}')"
        part_rw_required="$(printf '%s\n' "$part_entry" | awk -F: '{print $3}')"
        part_autofs_trigger="$(printf '%s\n' "$part_entry" | awk -F: '{print $4}')"

        [ -n "$part_path" ] || continue

        if [ -z "$part_rw_required" ]; then
            part_rw_required="0"
        fi
        if [ -z "$part_autofs_trigger" ]; then
            part_autofs_trigger="0"
        fi

        part_expected="$(printf '%s\n' "$part_expected" | tr ',' '|')"

        log_info "Validating mount matrix entry: path=$part_path expected_fs=${part_expected:-<any>} rw_required=$part_rw_required autofs_trigger=$part_autofs_trigger"

        if ! partition_validate_mount "$part_path" "$part_expected" "$part_rw_required" "$part_autofs_trigger"; then
            part_fail_count=$((part_fail_count + 1))
        fi
    done
    IFS="$oldifs"

    if [ "$part_fail_count" -ne 0 ]; then
        log_fail "Partition mount matrix validation failed for $part_fail_count entry(s)"
        return 1
    fi

    log_pass "Partition mount matrix validation passed"
    return 0
}

# Scan mount/storage related dmesg using existing scan_dmesg_errors().
# Returns 0 when clean, 1 when relevant errors are found.
partition_scan_mount_dmesg() {
    part_log_dir="$1"

    if [ -z "$part_log_dir" ]; then
        part_log_dir="."
    fi

    mkdir -p "$part_log_dir" 2>/dev/null || true

    if ! command -v scan_dmesg_errors >/dev/null 2>&1; then
        log_warn "scan_dmesg_errors not available; skipping partition dmesg scan"
        return 0
    fi

    log_info "Scanning dmesg for mount/storage/filesystem issues"

    if scan_dmesg_errors \
        "$part_log_dir" \
        "EXT4-fs .*|F2FS-fs .*|BTRFS .*|XFS .*|VFS.*|systemd-fsck.*|erofs.*" \
        "dummy regulator|supply [^ ]+ not found|using dummy regulator"
    then
        log_fail "Relevant mount/storage/filesystem dmesg errors were found"
        return 1
    fi

    log_info "No relevant mount/storage/filesystem dmesg errors were found"
    return 0
}

# Log the current mount inventory in a CI-friendly format.
# Prefers findmnt, falls back to /proc/mounts, then mount(8).
partition_log_current_mounts() {
    log_info "----- Current mount inventory -----"

    if command -v findmnt >/dev/null 2>&1; then
        findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | \
        while IFS= read -r line; do
            if [ -n "$line" ]; then
                log_info "[mount] $line"
            fi
        done
        log_info "----- End current mount inventory -----"
        return 0
    fi

    if [ -r /proc/mounts ]; then
        while IFS= read -r line; do
            if [ -n "$line" ]; then
                log_info "[mount] $line"
            fi
        done < /proc/mounts
        log_info "----- End current mount inventory -----"
        return 0
    fi

    if command -v mount >/dev/null 2>&1; then
        mount 2>/dev/null | while IFS= read -r line; do
            if [ -n "$line" ]; then
                log_info "[mount] $line"
            fi
        done
        log_info "----- End current mount inventory -----"
        return 0
    fi

    log_warn "Unable to log current mount inventory"
    log_info "----- End current mount inventory -----"
    return 1
}

# Log block device and partition inventory for post-boot validation.
# Uses lsblk for topology and blkid for filesystem metadata.
partition_log_block_devices() {
    log_info "----- Block device inventory -----"

    if command -v lsblk >/dev/null 2>&1; then
        lsblk -o NAME,TYPE,FSTYPE,SIZE,MOUNTPOINT,LABEL,PARTLABEL,UUID 2>/dev/null | \
        while IFS= read -r line; do
            if [ -n "$line" ]; then
                log_info "[lsblk] $line"
            fi
        done
    else
        log_warn "lsblk not available for block device inventory"
    fi

    if command -v blkid >/dev/null 2>&1; then
        blkid 2>/dev/null | while IFS= read -r line; do
            if [ -n "$line" ]; then
                log_info "[blkid] $line"
            fi
        done
    else
        log_warn "blkid not available for block device inventory"
    fi

    log_info "----- End block device inventory -----"
    return 0
}

###############################################################################
# CPU hotplug validation helpers
###############################################################################
# Return 0 if the input is an unsigned decimal number.
# shellcheck disable=SC2317
is_unsigned_number() {
    value="$1"

    case "$value" in
        ''|*[!0-9]*)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# is_decimal_in_range <value> <min> <max>
# Return 0 when <value> is a decimal integer without leading zeros from <min>
# to <max>, otherwise 1. Values longer than nine digits are rejected before
# any arithmetic, so long input cannot overflow the shell comparison.
is_decimal_in_range() {
    case "$1" in
        ''|*[!0-9]*|0?*) return 1 ;;
    esac
    [ "${#1}" -le 9 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# sysfs_attr_read <file>
# Print a sysfs attribute value with all whitespace removed. Returns 1 when
# the attribute is missing or unreadable.
sysfs_attr_read() {
    sar_value=$(cat "$1" 2>/dev/null) || return 1
    printf '%s\n' "$sar_value" | tr -d '[:space:]'
}

# sysfs_attr_read_error <file> <error-file>
# Read a sysfs attribute like sysfs_attr_read. On failure <error-file> holds
# the kernel's errno string (such as "Invalid argument") without the
# command prefix, so a test can check why the read was refused; it is empty
# on success.
sysfs_attr_read_error() {
    if sare_value=$(cat "$1" 2>"$2"); then
        : >"$2"
        printf '%s\n' "$sare_value" | tr -d '[:space:]'
        return 0
    fi
    sare_err=$(sed '$!d; s/.*: //' "$2" 2>/dev/null)
    printf '%s\n' "$sare_err" >"$2"
    return 1
}

# sysfs_attr_write <file> <value> <error-file>
# Write one value to a sysfs attribute. Returns the write status. On failure
# <error-file> holds the kernel's errno string (such as "Invalid argument")
# without the shell's script, line and printf prefix; it is empty on success.
sysfs_attr_write() {
    if saw_err=$( (printf '%s\n' "$2" >"$1") 2>&1); then
        : >"$3"
        return 0
    fi
    printf '%s\n' "$saw_err" | sed '$!d; s/.*: //' >"$3"
    return 1
}

# sysfs_attr_write_logged <file> <value> <error-file>
# sysfs_attr_write that logs the write to stderr with its status, the
# kernel's errno string and the value read back, so a console log alone
# shows each step. Returns the write status.
sysfs_attr_write_logged() {
    sawl_rc=0
    sysfs_attr_write "$1" "$2" "$3" || sawl_rc=1
    sawl_back=$(sysfs_attr_read_error "$1" "$3.read") || sawl_back="unreadable ($(cat "$3.read" 2>/dev/null))"
    rm -f "$3.read"
    if [ "$sawl_rc" -eq 0 ]; then
        log_info "[sysfs] $1 <- $2: ok, reads back $sawl_back" >&2
    else
        log_info "[sysfs] $1 <- $2: refused ($(cat "$3" 2>/dev/null)), reads back $sawl_back" >&2
    fi
    return "$sawl_rc"
}

# sysfs_attr_read_logged <file> <error-file>
# sysfs_attr_read_error that also logs the value or the refusal to stderr.
sysfs_attr_read_logged() {
    if sarl_v=$(sysfs_attr_read_error "$1" "$2"); then
        log_info "[sysfs] $1 reads $sarl_v" >&2
        printf '%s\n' "$sarl_v"
        return 0
    fi
    log_info "[sysfs] $1 read refused ($(cat "$2" 2>/dev/null))" >&2
    return 1
}

# sysfs_attr_write_verify <file> <value> <error-file> [settle-seconds]
# Write a value, wait <settle-seconds> (default 1) and print the value read
# back. Returns 0 when it reads back <value>, 1 when the write fails and 2
# when the write succeeds but reads back something else.
sysfs_attr_write_verify() {
    sysfs_attr_write "$1" "$2" "$3" || return 1
    sleep "${4:-1}"
    sawv_value=$(sysfs_attr_read "$1" || printf 'unreadable\n')
    printf '%s\n' "$sawv_value"
    [ "$sawv_value" = "$2" ] || return 2
}

# sysfs_attr_wait_value <file> <value> <timeout-ms>
# Read a sysfs attribute until it reads <value> or <timeout-ms> passed, for
# an attribute that follows a write asynchronously, and print the last value
# read ("unreadable" when it cannot be read). Polls every 0.1 s, or every
# second once the shell's sleep rejects a fractional argument (BusyBox
# without float sleep). Returns 0 when it reads <value>, 2 otherwise.
sysfs_attr_wait_value() {
    sawval_left=$3
    sawval_step=100
    while :; do
        sawval_value=$(sysfs_attr_read "$1" || printf 'unreadable\n')
        if [ "$sawval_value" = "$2" ]; then
            printf '%s\n' "$sawval_value"
            return 0
        fi
        [ "$sawval_left" -gt 0 ] || break
        if [ "$sawval_step" -ne 100 ] || ! sleep 0.1 2>/dev/null; then
            sawval_step=1000
            sleep 1
        fi
        sawval_left=$((sawval_left - sawval_step))
    done
    printf '%s\n' "$sawval_value"
    return 2
}

# Read the first line from a sysfs/procfs file.
# shellcheck disable=SC2317
read_first_line() {
    file="$1"

    if [ -r "$file" ]; then
        sed -n '1p' "$file" 2>/dev/null
    fi
}

# read_last_line <file>
# Print the last non-blank line of <file>, for example the final error a
# tool wrote to its captured stderr. Prints nothing for an unreadable or
# blank file.
# shellcheck disable=SC2317
read_last_line() {
    [ -r "$1" ] || return 0
    awk 'NF { last = $0 } END { if (last != "") print last }' "$1" 2>/dev/null
}

# online_cpu_count
# Print the number of online CPUs listed by get_online_cpus, else of
# /proc/cpuinfo processors, and 1 when neither is readable.
online_cpu_count() {
    occ_n=$(get_online_cpus 2>/dev/null | wc -l | tr -d ' ')
    case "$occ_n" in
        ''|0) occ_n=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true) ;;
    esac
    case "$occ_n" in
        ''|*[!0-9]*|0) occ_n=1 ;;
    esac
    printf '%s\n' "$occ_n"
}

# Expand Linux CPU list format.
#
# Input examples:
# 0-7
# 0,2-3,5
#
# Output:
# one CPU index per line
# shellcheck disable=SC2317
expand_cpu_list() {
    list="$1"

    printf '%s\n' "$list" | tr ',' '\n' |
    while IFS= read -r range || [ -n "$range" ]; do
        [ -n "$range" ] || continue

        case "$range" in
            *-*)
                start="${range%-*}"
                end="${range#*-}"

                if ! is_unsigned_number "$start" || ! is_unsigned_number "$end"; then
                    continue
                fi

                cpu="$start"
                while [ "$cpu" -le "$end" ]; do
                    printf '%s\n' "$cpu"
                    cpu=$((cpu + 1))
                done
                ;;
            *)
                if is_unsigned_number "$range"; then
                    printf '%s\n' "$range"
                fi
                ;;
        esac
    done
}

# Return 0 if a CPU is listed in a Linux CPU list.
# shellcheck disable=SC2317
cpu_in_list() {
    cpu="$1"
    list="$2"

    [ -n "$list" ] || return 1

    expand_cpu_list "$list" | grep -qx "$cpu"
}

# cpu_list_missing <cpu-list> <reference-cpu-list>
# Print, one per line, the CPUs of a Linux CPU list (comma or newline
# separated) that the reference list does not contain. Returns 0 when every
# CPU is contained, 1 otherwise.
# shellcheck disable=SC2317
cpu_list_missing() {
    clm_ref=$(expand_cpu_list "$2")
    clm_missing=$(expand_cpu_list "$1" | while IFS= read -r clm_cpu; do
        printf '%s\n' "$clm_ref" | grep -qx "$clm_cpu" || printf '%s\n' "$clm_cpu"
    done)
    [ -n "$clm_missing" ] || return 0
    printf '%s\n' "$clm_missing"
    return 1
}

# cpu_list_common <cpu-list> <cpu-list>
# Print, one per line, the CPUs present in both Linux CPU lists.
# shellcheck disable=SC2317
cpu_list_common() {
    clc_b=$(expand_cpu_list "$2")
    expand_cpu_list "$1" | while IFS= read -r clc_cpu; do
        if printf '%s\n' "$clc_b" | grep -qx "$clc_cpu"; then
            printf '%s\n' "$clc_cpu"
        fi
    done
}

# kernel_isolation_expected_cpus <cpu-list> [boot-cpu]
# Print, one per line, the CPUs that isolcpus= or nohz_full= with <cpu-list>
# takes out of housekeeping on arm64: the list without the boot CPU (default
# 0, the logical boot CPU). housekeeping_setup() (kernel/sched/isolation.c)
# runs as a __setup handler from start_kernel(), before smp_prepare_cpus()
# marks the secondary CPUs present, so a list that holds the boot CPU leaves
# no present housekeeping CPU and the kernel keeps the boot CPU, warning
# "using boot CPU". For nohz_full, tick_nohz_init() also clears the boot CPU
# with CONFIG_PM_SLEEP_SMP ("NO_HZ: Clearing <cpu> from nohz_full range").
# shellcheck disable=SC2317
kernel_isolation_expected_cpus() {
    expand_cpu_list "$1" | grep -vx "${2:-0}" || true
}

# cpu_mask_to_list <hex-mask>
# Print, one per line in ascending order, the CPUs set in a kernel hexadecimal
# CPU mask such as /proc/irq/default_smp_affinity ("7f", "1,00000000").
# Returns 1 for an empty mask or one with a non-hexadecimal character.
# shellcheck disable=SC2317
cpu_mask_to_list() {
    printf '%s\n' "$1" | tr -d ',[:space:]' | awk '
        { hex = hex tolower($0) }
        END {
            if (hex == "" || hex ~ /[^0-9a-f]/) exit 1
            n = length(hex)
            for (i = n; i >= 1; i--) {
                v = index("0123456789abcdef", substr(hex, i, 1)) - 1
                for (b = 0; b < 4; b++) {
                    if (v % 2) print (n - i) * 4 + b
                    v = int(v / 2)
                }
            }
        }'
}

# percpu_kthread_missing <name-regex> <cpu-list> <comm-file>
# Print, one per line, the CPUs of <cpu-list> that have no per-CPU kernel
# thread named "<name-regex>/<cpu>" in <comm-file>, a list of task command
# names such as /proc/[0-9]*/comm. Returns 0 when every CPU has its thread.
# shellcheck disable=SC2317
percpu_kthread_missing() {
    pkm_missing=$(expand_cpu_list "$2" | while IFS= read -r pkm_cpu; do
        grep -Eqx "($1)/$pkm_cpu" "$3" 2>/dev/null || printf '%s\n' "$pkm_cpu"
    done)
    [ -n "$pkm_missing" ] || return 0
    printf '%s\n' "$pkm_missing"
    return 1
}

# irq_thread_inventory <comm-file> <interrupts-file>
# For every numbered row of <interrupts-file>, a copy of /proc/interrupts,
# print "<irq><TAB>threaded|unthreaded<TAB><actions>", threaded when
# <comm-file> (task command names such as /proc/[0-9]*/comm) has an
# "irq/<irq>-<name>" handler thread. <actions> is the full action name
# column, such as "q6v5 fatal" or "ufshcd, foo", or "-" for a row without
# one: show_interrupts() prints the per-CPU counts (one per CPUn header
# column), the chip, the hwirq, Level or Edge and an optional "-<flow>"
# name before it. Forced threading gives every handler a thread except
# IRQF_NO_THREAD, IRQF_PERCPU and IRQF_ONESHOT ones
# (irq_setup_forced_threading), and a handler nested in its parent
# interrupt's thread (SMP2P, PMIC and GPIO expander children) never gets
# one (__setup_irq), while any kernel threads handlers requested with
# request_threaded_irq(). This is an inventory, not proof of forced
# threading. Returns 1 when <interrupts-file> has no numbered row.
# shellcheck disable=SC2317
irq_thread_inventory() {
    awk -v comm="$1" '
        FILENAME == comm {
            if ($0 ~ /^irq\/[0-9]+-/) {
                n = $0
                sub(/^irq\//, "", n)
                sub(/-.*/, "", n)
                threaded[n] = 1
            }
            next
        }
        !header_seen {
            header_seen = 1
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^CPU[0-9]+$/) ncpu++
            }
            if (ncpu) next
        }
        $1 ~ /^[0-9]+:$/ {
            irq = $1
            sub(/:$/, "", irq)
            # Skip the per-CPU counts, then the chip, hwirq, trigger and
            # flow-handler columns that precede the action names.
            i = 2
            if (ncpu) {
                i += ncpu
            } else {
                while (i <= NF && $i ~ /^[0-9]+$/) i++
            }
            i++
            if (i <= NF && $i ~ /^[0-9]+$/) i++
            if (i <= NF && ($i == "Level" || $i == "Edge")) i++
            if (i <= NF && $i ~ /^-/) i++
            actions = ""
            gap = ""
            for (; i <= NF; i++) {
                actions = actions gap $i
                gap = " "
            }
            printf "%s\t%s\t%s\n", irq, ((irq in threaded) ? "threaded" : "unthreaded"),
                (actions == "" ? "-" : actions)
            rows++
        }
        END {
            exit !rows
        }
    ' "$1" "$2"
}

# irq_thread_inventory_summary <inventory-file> [max-listed]
# Summarise irq_thread_inventory output on one line: "<threaded> of <rows>
# numbered interrupts have an irq/<n>-<name> thread; without one:
# <irq>(<actions>) ...", listing at most [max-listed] (default 20)
# unthreaded rows followed by "and N more". Returns 1 when the file has no
# row.
# shellcheck disable=SC2317
irq_thread_inventory_summary() {
    awk -F '\t' -v max="${2:-20}" '
        NF >= 2 {
            rows++
            if ($2 == "threaded") {
                threaded++
            } else if (++n <= max) {
                list = list sep $1 "(" $3 ")"
                sep = " "
            }
        }
        END {
            if (!rows) exit 1
            printf "%d of %d numbered interrupts have an irq/<n>-<name> thread", threaded, rows
            if (n) printf "; without one: %s%s", list, (n > max) ? " and " (n - max) " more" : ""
            printf "\n"
        }
    ' "$1"
}

# Return online CPUs, one CPU index per line.
# shellcheck disable=SC2317
get_online_cpus() {
    online="$(read_first_line /sys/devices/system/cpu/online)"

    if [ -n "$online" ]; then
        expand_cpu_list "$online"
        return 0
    fi

    awk '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^CPU[0-9]+$/) {
                    cpu = $i
                    sub(/^CPU/, "", cpu)
                    print cpu
                }
            }
        }
    ' /proc/interrupts 2>/dev/null
}

# Return 0 if taskset can schedule a trivial task on the CPU.
#
# Return:
# 0 - CPU is schedulable
# 1 - taskset exists, but CPU is not schedulable
# 2 - taskset is missing
# shellcheck disable=SC2317
cpu_is_schedulable() {
    cpu="$1"

    if ! command -v taskset >/dev/null 2>&1; then
        log_warn "taskset command is not available; cannot verify CPU$cpu schedulability"
        return 2
    fi

    if taskset -c "$cpu" sh -c 'true' >/dev/null 2>&1; then
        return 0
    fi

    return 1
}

# cpuidle_hold_shallow <cpu> <restore-file>
# Disable every cpuidle state of <cpu> deeper than state0 (WFI), so the CPU
# and its cluster stay powered, for example while tracing it. Each previous
# disable value is recorded in <restore-file> before it is changed, for
# cpuidle_restore. Return 0 when deeper states are now disabled, 2 when the
# CPU exposes no deeper state, 1 when a state could not be read or disabled.
cpuidle_hold_shallow() {
    ch_cpu=$1
    ch_file=$2
    : >"$ch_file" || return 1
    ch_rc=2
    for ch_state in /sys/devices/system/cpu/cpu"$ch_cpu"/cpuidle/state*; do
        [ -e "$ch_state/disable" ] || continue
        [ "${ch_state##*/}" = state0 ] && continue
        ch_old=$(cat "$ch_state/disable" 2>/dev/null) || return 1
        printf '%s %s\n' "$ch_state/disable" "$ch_old" >>"$ch_file" || return 1
        if [ "$ch_old" != 1 ]; then
            printf '1\n' 2>/dev/null >"$ch_state/disable" || return 1
        fi
        ch_rc=0
    done
    return "$ch_rc"
}

# cpuidle_restore <restore-file>
# Write back the disable values recorded by cpuidle_hold_shallow. A missing
# or empty file restores nothing. Return 1 when a value could not be written.
cpuidle_restore() {
    cr_rc=0
    [ -s "$1" ] || return 0
    while read -r cr_attr cr_value; do
        [ -n "$cr_attr" ] || continue
        printf '%s\n' "$cr_value" 2>/dev/null >"$cr_attr" || cr_rc=1
    done <"$1"
    return "$cr_rc"
}

# cpuidle_hold_shallow_online <restore-file>
# Hold every online CPU out of its cpuidle states deeper than WFI, as
# cpuidle_hold_shallow does for one CPU, so no CPU PM notifier runs while
# trace flows through shared links and sinks. Every previous disable value is
# recorded in <restore-file> for cpuidle_release. Return 0 when at least one
# CPU was held, 2 when no online CPU exposes a deeper state, 1 when a state
# could not be read or disabled (the states already changed stay recorded).
cpuidle_hold_shallow_online() {
    cho_file=$1
    : >"$cho_file" || return 1
    cho_rc=2
    for cho_cpu in $(get_online_cpus); do
        cpuidle_hold_shallow "$cho_cpu" "$cho_file.cpu"
        cho_one=$?
        cat "$cho_file.cpu" >>"$cho_file" 2>/dev/null || cho_one=1
        case "$cho_one" in
            0) [ "$cho_rc" -eq 1 ] || cho_rc=0 ;;
            2) ;;
            *) cho_rc=1 ;;
        esac
    done
    rm -f "$cho_file.cpu"
    return "$cho_rc"
}

# cpuidle_state_report <restore-file>
# Print one line per CPU recorded by cpuidle_hold_shallow or
# cpuidle_hold_shallow_online: "cpu<N>: <state>:<name> disable=<now>
# before=<recorded>, ..." with the current and the recorded disable value of
# every state.
cpuidle_state_report() {
    [ -s "$1" ] || return 0
    while read -r csr_attr csr_old; do
        [ -n "$csr_attr" ] || continue
        csr_state=${csr_attr%/disable}
        csr_cpu=${csr_attr#*/cpu/cpu}
        csr_cpu=${csr_cpu%%/*}
        csr_name=$(cat "$csr_state/name" 2>/dev/null) || csr_name=unknown
        csr_now=$(cat "$csr_attr" 2>/dev/null) || csr_now=unreadable
        printf 'cpu%s %s:%s disable=%s before=%s\n' "$csr_cpu" "${csr_state##*/}" "$csr_name" "$csr_now" "$csr_old"
    done <"$1" | awk '
        !($1 in row) { order[++n] = $1; row[$1] = "" }
        { key = $1; $1 = ""; row[key] = row[key] (row[key] == "" ? "" : ", ") substr($0, 2) }
        END { for (i = 1; i <= n; i++) print order[i] ": " row[order[i]] }
    '
}

# cpuidle_release <restore-file> [report-file]
# Restore the states recorded in <restore-file> and empty it, so a second
# call, for example from an EXIT trap after the normal path, does nothing.
# With [report-file], the restored states are written there in the
# cpuidle_state_report format. Return 1 when a value could not be written;
# the file is then kept for another attempt.
cpuidle_release() {
    [ -s "$1" ] || return 0
    cpuidle_restore "$1" || return 1
    [ -z "${2:-}" ] || cpuidle_state_report "$1" >"$2"
    : >"$1"
}

# Return CPU online control path.
# shellcheck disable=SC2317
cpu_hotplug_control_file() {
    cpu_index="$1"

    printf '%s\n' "/sys/devices/system/cpu/cpu${cpu_index}/online"
}

# Return 0 if CPU appears in current online CPU mask.
# shellcheck disable=SC2317
cpu_hotplug_in_online_mask() {
    cpu_index="$1"
    online_raw="$(read_first_line /sys/devices/system/cpu/online)"

    cpu_in_list "$cpu_index" "$online_raw"
}

# Read cpuX/online state.
# shellcheck disable=SC2317
cpu_hotplug_read_state() {
    cpu_index="$1"
    online_file="$(cpu_hotplug_control_file "$cpu_index")"

    read_first_line "$online_file"
}

# Write cpuX/online state and save stderr to out_dir.
#
# Arguments:
# $1 - CPU index
# $2 - state: 0 or 1
# $3 - action tag
# $4 - output directory
# Returns 0 for an accepted write, 1 for a rejected or timed-out write (its
# error text on stdout), 2 when the error file cannot be created in out_dir
# and the write was not made (the reason on stdout).
# shellcheck disable=SC2317
cpu_hotplug_write_state() {
    cpu_index="$1"
    cpu_state="$2"
    action_tag="$3"
    out_dir="$4"
    online_file="$(cpu_hotplug_control_file "$cpu_index")"
    err_file="$out_dir/hotplug_cpu${cpu_index}_${action_tag}.err"

    rm -f "$err_file" 2>/dev/null
    # The redirect below would fail before the write is made, which would
    # read as a rejected request.
    if ! cpu_evid_err=$(file_create_error "$err_file"); then
        printf 'the evidence directory %s is not writable (%s)\n' "$out_dir" "${cpu_evid_err:-unknown error}"
        return 2
    fi

    cpu_write_timeout=6
    if [ "$cpu_state" = 0 ] && [ -n "${CPU_HOTPLUG_DEADLINE:-}" ]; then
        cpu_remaining=$((CPU_HOTPLUG_DEADLINE - $(get_monotonic_seconds)))
        [ "$cpu_remaining" -gt 0 ] || return 1
        if [ "$cpu_write_timeout" -gt "$cpu_remaining" ]; then
            cpu_write_timeout="$cpu_remaining"
        fi
    fi
    # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
    if run_with_bounded_timeout_capture "$cpu_write_timeout" "${err_file}.process" \
        sh -c 'printf "%s\n" "$2" >"$1"' sh "$online_file" "$cpu_state" 2>"$err_file"; then
        return 0
    fi

    if [ -s "$err_file" ]; then
        cat "$err_file"
    fi

    return 1
}

# Save and print a small dmesg tail for hotplug evidence.
#
# Arguments:
# $1 - CPU index
# $2 - tag
# $3 - output directory
# shellcheck disable=SC2317
cpu_hotplug_log_dmesg_tail() {
    cpu_log_dir="$3/cpu$1-$2"
    scan_dmesg_errors "$cpu_log_dir" 'smp|cpuhp|hotplug|CPU[0-9]+' 'not a crash|non-fatal' || true
    log_file_with_label CPU-HOTPLUG "$cpu_log_dir/dmesg_errors.log"
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
        log_warn "Hotplug kernel health is unverified, see $cpu_log_dir/dmesg_access.log"
    fi
}

# Reset registered offlined CPU list.
# shellcheck disable=SC2317
cpu_hotplug_reset_registry() {
    CPU_HOTPLUG_OFFLINED_CPUS=""
}

# Record a CPU that was successfully offlined so cleanup can restore it.
# shellcheck disable=SC2317
cpu_hotplug_record_offlined_cpu() {
    cpu_index="$1"

    for saved_cpu in $CPU_HOTPLUG_OFFLINED_CPUS; do
        if [ "$saved_cpu" = "$cpu_index" ]; then
            return 0
        fi
    done

    CPU_HOTPLUG_OFFLINED_CPUS="${CPU_HOTPLUG_OFFLINED_CPUS} ${cpu_index}"
}

# Restore one CPU online, best effort.
# shellcheck disable=SC2317
cpu_hotplug_restore_best_effort() {
    cpu_index="$1"
    online_file="$(cpu_hotplug_control_file "$cpu_index")"

    if [ -w "$online_file" ]; then
        # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
        if ! run_with_bounded_timeout 6 sh -c 'printf "1\n" >"$1"' sh "$online_file" 2>/dev/null; then
            :
        fi
    fi
}

# Restore all CPUs recorded by cpu_hotplug_record_offlined_cpu().
# shellcheck disable=SC2317
cpu_hotplug_cleanup_registered() {
    cpu_cleanup_failed=0
    for cpu_index in $CPU_HOTPLUG_OFFLINED_CPUS; do
        cpu_state="$(cpu_hotplug_read_state "$cpu_index")"

        if [ "$cpu_state" = "0" ]; then
            log_warn "Cleanup: CPU$cpu_index is still offline, restoring online"
            cpu_hotplug_restore_best_effort "$cpu_index"
        fi
        if [ "$(cpu_hotplug_read_state "$cpu_index")" != 1 ]; then
            log_fail "Cleanup could not restore CPU$cpu_index online"
            cpu_cleanup_failed=1
        fi
    done
    [ "$cpu_cleanup_failed" -eq 0 ]
}

# Try to offline a CPU with retry handling.
#
# Arguments:
# $1 - CPU index
# $2 - retry count
# $3 - retry delay seconds
# $4 - output directory
#
# Return:
# 0 - offline request accepted
# 1 - offline failed with a non-EBUSY error, the run deadline was reached, or
#     the request was not made because the evidence directory is not
#     writable (logged with log_fail)
# 2 - offline returned EBUSY after retries; caller may defer and retry later
# shellcheck disable=SC2317
cpu_hotplug_try_offline_with_retry() {
    cpu_index="$1"
    retries="$2"
    retry_delay="$3"
    out_dir="$4"
    attempt=1
 
    while [ "$attempt" -le "$retries" ]; do
        if [ -n "${CPU_HOTPLUG_DEADLINE:-}" ] &&
           [ "$(get_monotonic_seconds)" -ge "$CPU_HOTPLUG_DEADLINE" ]; then
            log_fail "CPU hotplug deadline reached before another offline request"
            return 1
        fi
        log_info "CPU$cpu_index offline attempt $attempt/$retries"
 
        offline_output="$(cpu_hotplug_write_state "$cpu_index" 0 "offline_attempt${attempt}" "$out_dir" 2>&1)"
        offline_rc=$?
 
        if [ "$offline_rc" -eq 0 ]; then
            log_info "CPU$cpu_index offline request accepted on attempt $attempt"
            return 0
        fi
        if [ "$offline_rc" -eq 2 ]; then
            log_fail "CPU$cpu_index offline request not made: $offline_output"
            return 1
        fi
 
        log_warn "CPU$cpu_index offline attempt $attempt failed: ${offline_output:-<no stderr>}"
 
        if printf '%s\n' "$offline_output" | grep -qi 'Device or resource busy'; then
            log_warn "CPU$cpu_index offline returned EBUSY"
            cpu_hotplug_log_dmesg_tail "$cpu_index" "offline_ebusy_attempt${attempt}" "$out_dir"
        else
            log_fail "CPU$cpu_index offline failed with non-EBUSY error"
            cpu_hotplug_log_dmesg_tail "$cpu_index" "offline_error_attempt${attempt}" "$out_dir"
            return 1
        fi
 
        attempt=$((attempt + 1))
 
        if [ "$attempt" -le "$retries" ]; then
            log_info "Waiting ${retry_delay}s before retrying CPU$cpu_index offline"
            cpu_retry_sleep="$retry_delay"
            if [ -n "${CPU_HOTPLUG_DEADLINE:-}" ]; then
                cpu_remaining=$((CPU_HOTPLUG_DEADLINE - $(get_monotonic_seconds)))
                [ "$cpu_remaining" -gt 0 ] || return 1
                if [ "$cpu_retry_sleep" -gt "$cpu_remaining" ]; then
                    cpu_retry_sleep="$cpu_remaining"
                fi
            fi
            sleep "$cpu_retry_sleep"
        fi
    done
 
    log_warn "CPU$cpu_index offline returned EBUSY after $retries attempts; caller may defer retry"
    return 2
}

# Validate offline/online hotplug flow for one CPU.
#
# Arguments:
# $1 - CPU index
# $2 - pass name: primary, deferred-1, etc.
# $3 - retry count
# $4 - retry delay seconds
# $5 - restore delay seconds
# $6 - output directory
#
# Return:
# 0 - CPU hotplug validation passed
# 1 - hard failure
# 2 - persistent EBUSY; caller may defer/retry later
# 3 - skipped/not applicable
# shellcheck disable=SC2317
cpu_hotplug_validate_cpu_once() {
    cpu_index="$1"
    pass_name="${2:-primary}"
    retries="$3"
    retry_delay="$4"
    restore_delay="$5"
    out_dir="$6"

    log_info "----- Testing CPU$cpu_index ($pass_name pass) -----"

    if ! cpu_hotplug_in_online_mask "$cpu_index"; then
        if [ "$pass_name" = "primary" ]; then
            log_skip "CPU$cpu_index is not present in the current online CPU mask"
            skipped=$((skipped + 1))
            return 3
        fi

        log_fail "CPU$cpu_index is not online during deferred retry"
        failed=$((failed + 1))
        return 1
    fi

    online_file="$(cpu_hotplug_control_file "$cpu_index")"

    if [ ! -e "$online_file" ]; then
        if [ "$pass_name" = "primary" ]; then
            log_skip "CPU$cpu_index has no online control file; not hotplug-controllable on this platform"
            skipped=$((skipped + 1))
            return 3
        fi

        log_fail "CPU$cpu_index lost online control file during deferred retry"
        failed=$((failed + 1))
        return 1
    fi

    if [ ! -w "$online_file" ]; then
        if [ "$pass_name" = "primary" ]; then
            log_skip "CPU$cpu_index online control file is not writable; not hotplug-controllable in this environment"
            skipped=$((skipped + 1))
            return 3
        fi

        log_fail "CPU$cpu_index online control file is not writable during deferred retry"
        failed=$((failed + 1))
        return 1
    fi

    if [ "$pass_name" = "primary" ]; then
        controllable=$((controllable + 1))
    fi

    cpu_is_schedulable "$cpu_index"
    sched_rc=$?

    if [ "$sched_rc" -eq 2 ]; then
        log_fail "taskset is not available during CPU$cpu_index schedulability check"
        failed=$((failed + 1))
        return 1
    fi

    if [ "$sched_rc" -ne 0 ]; then
        log_fail "CPU$cpu_index is not schedulable before hotplug"
        failed=$((failed + 1))
        return 1
    fi

    # Register before the write, timeout or interruption can leave it offline.
    cpu_hotplug_record_offlined_cpu "$cpu_index"
    cpu_hotplug_try_offline_with_retry "$cpu_index" "$retries" "$retry_delay" "$out_dir"
    offline_rc=$?

    if [ "$offline_rc" -eq 2 ]; then
        log_warn "CPU$cpu_index still returned EBUSY during $pass_name pass"
        return 2
    fi

    if [ "$offline_rc" -ne 0 ]; then
        log_fail "CPU$cpu_index failed to offline after retry handling"
        failed=$((failed + 1))
        return 1
    fi

    tested=$((tested + 1))

    cpu_restore_sleep="$restore_delay"
    if [ -n "${CPU_HOTPLUG_DEADLINE:-}" ]; then
        cpu_remaining=$((CPU_HOTPLUG_DEADLINE - $(get_monotonic_seconds)))
        if [ "$cpu_remaining" -le 0 ]; then
            cpu_restore_sleep=0
        elif [ "$cpu_restore_sleep" -gt "$cpu_remaining" ]; then
            cpu_restore_sleep="$cpu_remaining"
        fi
    fi
    sleep "$cpu_restore_sleep"

    cpu_state="$(cpu_hotplug_read_state "$cpu_index")"

    if [ "$cpu_state" != "0" ]; then
        log_fail "CPU$cpu_index online state is '${cpu_state:-<empty>}' after offline request, expected 0"
        failed=$((failed + 1))
        cpu_hotplug_restore_best_effort "$cpu_index"
        return 1
    fi

    if cpu_hotplug_in_online_mask "$cpu_index"; then
        log_fail "CPU$cpu_index still appears in online mask after offline request"
        failed=$((failed + 1))
        cpu_hotplug_restore_best_effort "$cpu_index"
        return 1
    fi

    if cpu_is_schedulable "$cpu_index"; then
        log_fail "CPU$cpu_index is still schedulable after being offlined"
        failed=$((failed + 1))
        cpu_hotplug_restore_best_effort "$cpu_index"
        return 1
    fi

    log_pass "CPU$cpu_index successfully offlined"

    log_info "Attempting to online CPU$cpu_index"
    online_output="$(cpu_hotplug_write_state "$cpu_index" 1 "online" "$out_dir" 2>&1)"
    online_rc=$?

    if [ "$online_rc" -ne 0 ]; then
        log_fail "CPU$cpu_index failed to online rc=$online_rc output=${online_output:-<none>}"
        cpu_hotplug_log_dmesg_tail "$cpu_index" "online_error" "$out_dir"
        failed=$((failed + 1))
        return 1
    fi

    cpu_restore_sleep="$restore_delay"
    if [ -n "${CPU_HOTPLUG_DEADLINE:-}" ]; then
        cpu_remaining=$((CPU_HOTPLUG_DEADLINE - $(get_monotonic_seconds)))
        if [ "$cpu_remaining" -le 0 ]; then
            cpu_restore_sleep=0
        elif [ "$cpu_restore_sleep" -gt "$cpu_remaining" ]; then
            cpu_restore_sleep="$cpu_remaining"
        fi
    fi
    sleep "$cpu_restore_sleep"

    cpu_state="$(cpu_hotplug_read_state "$cpu_index")"

    if [ "$cpu_state" != "1" ]; then
        log_fail "CPU$cpu_index online state is '${cpu_state:-<empty>}' after online request, expected 1"
        failed=$((failed + 1))
        return 1
    fi

    if ! cpu_hotplug_in_online_mask "$cpu_index"; then
        log_fail "CPU$cpu_index not present in online mask after online request"
        failed=$((failed + 1))
        return 1
    fi

    if ! cpu_is_schedulable "$cpu_index"; then
        log_fail "CPU$cpu_index is not schedulable after online request"
        failed=$((failed + 1))
        return 1
    fi

    log_pass "CPU$cpu_index successfully restored online"
    passed=$((passed + 1))
    return 0
}

# Log topology details for one CPU.
# shellcheck disable=SC2317
cpu_hotplug_log_cpu_topology_one() {
    cpu_index="$1"
    cpu_dir="/sys/devices/system/cpu/cpu${cpu_index}"
    online_file="$(cpu_hotplug_control_file "$cpu_index")"

    package_id="$(read_first_line "$cpu_dir/topology/physical_package_id")"
    cluster_id="$(read_first_line "$cpu_dir/topology/cluster_id")"
    core_id="$(read_first_line "$cpu_dir/topology/core_id")"
    thread_siblings="$(read_first_line "$cpu_dir/topology/thread_siblings_list")"
    core_siblings="$(read_first_line "$cpu_dir/topology/core_siblings_list")"
    capacity="$(read_first_line "$cpu_dir/cpu_capacity")"
    max_freq="$(read_first_line "$cpu_dir/cpufreq/cpuinfo_max_freq")"

    hotplug_control="no"
    writable="no"

    if [ -e "$online_file" ]; then
        hotplug_control="yes"
    fi

    if [ -w "$online_file" ]; then
        writable="yes"
    fi

    log_info "CPU$cpu_index topology: hotplug_control=$hotplug_control writable=$writable package=${package_id:-NA} cluster=${cluster_id:-NA} core=${core_id:-NA} capacity=${capacity:-NA} max_freq=${max_freq:-NA} thread_siblings=${thread_siblings:-NA} core_siblings=${core_siblings:-NA}"
}

# Log global CPU topology and affinity diagnostics.
# shellcheck disable=SC2317
cpu_hotplug_log_topology() {
    online_raw="$(read_first_line /sys/devices/system/cpu/online)"
    possible_raw="$(read_first_line /sys/devices/system/cpu/possible)"
    present_raw="$(read_first_line /sys/devices/system/cpu/present)"
    isolated_raw="$(read_first_line /sys/devices/system/cpu/isolated)"
    nohz_raw="$(read_first_line /sys/devices/system/cpu/nohz_full)"

    log_info "CPU online list: ${online_raw:-<unavailable>}"
    log_info "CPU possible list: ${possible_raw:-<unavailable>}"
    log_info "CPU present list: ${present_raw:-<unavailable>}"
    log_info "CPU isolated list: ${isolated_raw:-<none>}"
    log_info "CPU nohz_full list: ${nohz_raw:-<none>}"

    if [ -r /proc/self/status ]; then
        affinity="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status | head -n 1)"
        log_info "Current process Cpus_allowed_list: ${affinity:-<unavailable>}"
    fi
}

# cpu_hotplug_capable_cpus
# Print, one per line, the online CPUs whose cpuN/online control exists and is
# writable, i.e. the kernel marked them hot-pluggable (arm64 hides the control
# when the enable method cannot disable the CPU, for example a CPU hosting a
# resident Trusted OS). Returns 1 when no online CPU is hot-pluggable.
# shellcheck disable=SC2317
cpu_hotplug_capable_cpus() {
    chcc_found=1
    for chcc_cpu in $(get_online_cpus); do
        if [ -w "$(cpu_hotplug_control_file "$chcc_cpu")" ]; then
            printf '%s\n' "$chcc_cpu"
            chcc_found=0
        fi
    done
    return "$chcc_found"
}

# cpu_hotplug_boot_cpu_last <cpu>...
# Print the CPUs space separated in the given order, with the boot CPU moved
# to the end. Logical CPU 0 is the boot CPU (arm64 smp_setup_processor_id()
# maps the booting core to it). Cycling it last keeps a boot CPU that fails
# to come back from ending a pass before the other CPUs were cycled.
# Returns 0.
# shellcheck disable=SC2317
cpu_hotplug_boot_cpu_last() {
    chbl_rest=""
    chbl_boot=""
    for chbl_cpu in "$@"; do
        if [ "$chbl_cpu" = 0 ]; then
            chbl_boot=0
        else
            chbl_rest="${chbl_rest:+$chbl_rest }$chbl_cpu"
        fi
    done
    printf '%s\n' "$chbl_rest${chbl_boot:+${chbl_rest:+ }$chbl_boot}"
}

# cpu_hotplug_without_boot_cpu <cpu>...
# Print the CPUs space separated in the given order without the boot CPU
# (logical CPU 0), for a suite that leaves it out unless selected. Returns 0
# when the boot CPU was in the list, 1 when it was not.
# shellcheck disable=SC2317
cpu_hotplug_without_boot_cpu() {
    chwb_rest=""
    chwb_found=1
    for chwb_cpu in "$@"; do
        if [ "$chwb_cpu" = 0 ]; then
            chwb_found=0
        else
            chwb_rest="${chwb_rest:+$chwb_rest }$chwb_cpu"
        fi
    done
    printf '%s\n' "$chwb_rest"
    return "$chwb_found"
}

# cpu_hotplug_boot_cpu_lost [cpu]...
# Print why the run left the system degraded and return 0 when the boot CPU
# (logical CPU 0) has an online control that reads 0. Call it after restoring
# the CPUs, with the CPUs the run cycled: a boot CPU the run did not cycle
# was not lost by it. Returns 1 when the boot CPU is online, not
# hot-pluggable, or not among the given CPUs.
# shellcheck disable=SC2317
cpu_hotplug_boot_cpu_lost() {
    if [ "$#" -gt 0 ]; then
        case " $* " in
            *" 0 "*) ;;
            *) return 1 ;;
        esac
    fi
    [ -e "$(cpu_hotplug_control_file 0)" ] || return 1
    [ "$(cpu_hotplug_read_state 0)" = 0 ] || return 1
    printf 'the boot CPU0 is still offline, it stays offline until reboot and later tests in this boot run without it\n'
}

# cpu_hotplug_boot_cpu_offline_note <online-cpu-list>
# Print a note and return 0 when the boot CPU (logical CPU 0) has an online
# control but is not in <online-cpu-list>, the online mask at the start of a
# run: an earlier test of this boot left it offline, and this run cannot
# cycle it. Returns 1 otherwise.
# shellcheck disable=SC2317
cpu_hotplug_boot_cpu_offline_note() {
    [ -e "$(cpu_hotplug_control_file 0)" ] || return 1
    ! expand_cpu_list "$1" | grep -qx 0 || return 1
    printf 'the boot CPU0 is offline before the run (online CPUs %s): it was taken offline earlier in this boot, and this run does not cycle it\n' "$1"
}

# cpu_hotplug_timed_write <cpu> <0|1> <result-file> <timeout-seconds> [control-file]
# Write the CPU online control in a bounded child shell that reads the clock
# right before and after the write, so the 1 s polling of the timeout helper
# does not enter the measurement. [control-file] replaces cpuN/online, used to
# calibrate the clock and shell overhead against a regular file.
# Stdout: elapsed nanoseconds. Stderr: the write error text.
# Returns: 0 for an accepted write, 1 for a rejected write or a missing
# nanosecond clock, 2 when <result-file>.err cannot be created (the
# evidence directory is not writable) and the write was not made, 124 when
# the write did not return within the timeout.
# Side effects: replaces <result-file> and <result-file>.err/.process.
# shellcheck disable=SC2317
cpu_hotplug_timed_write() {
    chtw_file="${5:-$(cpu_hotplug_control_file "$1")}"
    chtw_result="$3"
    rm -f "$chtw_result" "$chtw_result.err"
    if ! chtw_evid=$(file_create_error "$chtw_result.err"); then
        printf 'the evidence directory %s is not writable (%s), the write of %s to %s was not made\n' "$(dirname "$chtw_result")" "${chtw_evid:-unknown error}" "$2" "$chtw_file" >&2
        return 2
    fi
    # shellcheck disable=SC2016 # Positional arguments belong to the child shell.
    run_with_bounded_timeout_capture "$4" "$chtw_result.process" sh -c '
        t0=$(date +%s%N)
        printf "%s\n" "$2" >"$1"
        rc=$?
        t1=$(date +%s%N)
        printf "%s %s %s\n" "$rc" "$t0" "$t1" >"$3"
    ' sh "$chtw_file" "$2" "$chtw_result" 2>"$chtw_result.err"
    chtw_status=$?
    if [ "$chtw_status" -eq 124 ]; then
        {
            printf 'the write of %s to %s did not return within %s s\n' "$2" "$chtw_file" "$4"
            bounded_timeout_log_wait_state "CPU$1-online-write" "$chtw_result.process"
        } >&2
        return 124
    fi
    chtw_line=$(cat "$chtw_result" 2>/dev/null)
    # shellcheck disable=SC2086 # Split "rc t0 t1".
    set -- $chtw_line
    case "${1:-}:${2:-}:${3:-}" in
        0:*[!0-9:]*|0::*|0:*:)
            printf 'no nanosecond clock (date +%%s%%N gave "%s")\n' "$chtw_line" >&2
            return 1
            ;;
        0:*)
            awk -v s="$2" -v e="$3" 'BEGIN { printf "%.0f\n", e - s }'
            return 0
            ;;
    esac
    cat "$chtw_result.err" >&2
    return 1
}

# cpu_run_pinned_probe <cpu>
# Run a short task with its affinity restricted to <cpu> and print the CPU the
# task was running on, from field 39 of its own /proc/self/stat. Returns 0 when
# the task ran on <cpu>, 1 when it ran elsewhere or could not be started, and
# 2 when taskset is missing.
# shellcheck disable=SC2317
cpu_run_pinned_probe() {
    command -v taskset >/dev/null 2>&1 || return 2
    # shellcheck disable=SC2016 # $39 is an awk field of the pinned task's stat.
    crpp_ran=$(taskset -c "$1" awk '{ print $39 }' /proc/self/stat 2>/dev/null) || return 1
    printf '%s\n' "${crpp_ran:-none}"
    [ "$crpp_ran" = "$1" ]
}

# cpu_hotplug_cycle_once <cpu> <write-dir>
# Take a CPU offline and back online and check both states: cpuN/online, the
# online mask, that a pinned task cannot run on the offline CPU and runs on it
# again once online, and that its CPUFreq policy drops it from affected_cpus
# while offline, and that MIDR_EL1 reads the same once the CPU is back (the
# identification the kernel's errata and feature checks rely on). Offline
# retries EBUSY 3 times, 1 s apart. The caller records
# the CPU with cpu_hotplug_record_offlined_cpu first, so its cleanup restores
# it, because this helper is usually run in a command substitution.
# Stdout: the failure reason. Returns 0 when every check passed, 1 otherwise.
# Side effects: request logs under <write-dir>, CPU left online on success.
# shellcheck disable=SC2317
cpu_hotplug_cycle_once() {
    chco_cpu="$1"
    chco_dir="$2"
    chco_log="$chco_dir/cpu$chco_cpu-offline.log"
    chco_pol=$(readlink -f "/sys/devices/system/cpu/cpu$chco_cpu/cpufreq" 2>/dev/null || true)
    chco_midr=$(cpu_midr_el1 "$chco_cpu" || true)
    if ! chco_evid=$(file_create_error "$chco_log"); then
        printf 'offline request not made: the evidence directory %s is not writable (%s)\n' "$chco_dir" "${chco_evid:-unknown error}"
        return 1
    fi
    if ! cpu_hotplug_try_offline_with_retry "$chco_cpu" 3 1 "$chco_dir" >"$chco_log" 2>&1; then
        printf 'offline request failed: %s\n' "$(grep -E 'FAIL|WARN' "$chco_log" | tail -n 1 | sed 's/^.*\] *//')"
        return 1
    fi
    chco_state=$(cpu_hotplug_read_state "$chco_cpu")
    if [ "$chco_state" != 0 ]; then
        printf 'cpu%s/online reads "%s" after offline\n' "$chco_cpu" "$chco_state"
        return 1
    fi
    if cpu_hotplug_in_online_mask "$chco_cpu"; then
        printf 'still in the online mask after offline\n'
        return 1
    fi
    if cpu_run_pinned_probe "$chco_cpu" >/dev/null; then
        printf 'a task pinned to the offline CPU still ran on it\n'
        return 1
    fi
    if [ -n "$chco_pol" ] && [ -r "$chco_pol/affected_cpus" ]; then
        chco_aff=$(read_first_line "$chco_pol/affected_cpus")
        case " $chco_aff " in
            *" $chco_cpu "*)
                printf 'CPUFreq %s still lists the offline CPU in affected_cpus (%s)\n' "${chco_pol##*/}" "$chco_aff"
                return 1
                ;;
        esac
    fi
    chco_out=$(cpu_hotplug_write_state "$chco_cpu" 1 online "$chco_dir" 2>&1)
    case $? in
        0) ;;
        2)
            printf 'online request not made: %s\n' "$chco_out"
            return 1
            ;;
        *)
            printf 'online request failed: %s\n' "${chco_out:-no error text}"
            return 1
            ;;
    esac
    chco_state=$(cpu_hotplug_read_state "$chco_cpu")
    if [ "$chco_state" != 1 ]; then
        printf 'cpu%s/online reads "%s" after online\n' "$chco_cpu" "$chco_state"
        return 1
    fi
    if ! cpu_hotplug_in_online_mask "$chco_cpu"; then
        printf 'missing from the online mask after online\n'
        return 1
    fi
    if ! chco_ran=$(cpu_run_pinned_probe "$chco_cpu"); then
        printf 'a task pinned to the restored CPU ran on CPU%s, scheduling did not resume on it\n' "${chco_ran:-none}"
        return 1
    fi
    if [ -n "$chco_midr" ]; then
        chco_midr_now=$(cpu_midr_el1 "$chco_cpu" || printf 'unreadable\n')
        if [ "$chco_midr_now" != "$chco_midr" ]; then
            printf 'MIDR_EL1 reads %s after online but %s before offline, the CPU came back with different identification\n' "$chco_midr_now" "$chco_midr"
            return 1
        fi
    fi
    return 0
}

# cpufreq_cpu_policy_state <cpu>
# Print one line describing the CPUFreq policy of <cpu>:
# "policy=<name> governor=<g> min=<kHz> max=<kHz> hw_min=<kHz> hw_max=<kHz> affected=<cpus>"
# with affected CPUs joined by commas. Returns 2 when the CPU has no policy.
# shellcheck disable=SC2317
cpufreq_cpu_policy_state() {
    ccps_dir="/sys/devices/system/cpu/cpu$1/cpufreq"
    [ -d "$ccps_dir" ] || return 2
    ccps_policy=$(readlink -f "$ccps_dir" 2>/dev/null || printf '%s\n' "$ccps_dir")
    printf 'policy=%s governor=%s min=%s max=%s hw_min=%s hw_max=%s affected=%s\n' \
        "${ccps_policy##*/}" \
        "$(read_first_line "$ccps_dir/scaling_governor")" \
        "$(read_first_line "$ccps_dir/scaling_min_freq")" \
        "$(read_first_line "$ccps_dir/scaling_max_freq")" \
        "$(read_first_line "$ccps_dir/cpuinfo_min_freq")" \
        "$(read_first_line "$ccps_dir/cpuinfo_max_freq")" \
        "$(read_first_line "$ccps_dir/affected_cpus" | tr ' ' ',')"
}

# task_is_kthread <pid>
# Returns 0 when <pid> is a kernel thread (PF_KTHREAD in /proc/<pid>/stat), 1
# when it is a userspace task and 2 when the pid no longer exists.
task_is_kthread() {
    [ -r "/proc/${1:-x}/stat" ] || return 2
    tik_flags=$(awk '{ s = $0; sub(/.*\) /, "", s); n = split(s, a, " "); if (n >= 7) print a[7] }' "/proc/$1/stat" 2>/dev/null)
    [ -n "$tik_flags" ] || return 2
    [ $((tik_flags / 2097152 % 2)) -eq 1 ]
}

# tracefs_sched_cpu_summary <trace-file> <cpu-list> [<marker-prefix>]
# Summarise the sched_switch, sched_wakeup and sched_wakeup_new events of the
# CPUs in <cpu-list> (comma separated) and the power:cpu_frequency and
# cpu_frequency_limits events with a cpu_id in it. A sched_switch counts for
# the CPU it ran on, a wakeup for its target_cpu. "<marker-prefix> <phase>"
# trace_marker lines split the trace into phases; events before the first
# marker belong to phase "start" and a phase named "end" stops the summary.
# Runtime is the time between a task's switch-in and the next switch on that
# CPU; a task already running when a phase starts is counted from the phase
# start. Prints tab separated records:
#   P <phase> <duration-us>
#   S <phase> <switch-ins> <wakeups> <runtime-us> <rt-runtime-us> <dl-runtime-us>
#   R <phase> <pid> <runtime-us> <switch-ins> <prio> <comm>
#   W <phase> <pid> <wakeups> <prio> <top-waker> <comm>
#   L <phase> <us-before-phase-end> <pid> <prio> <comm>   (last task switched in)
#   F <phase> <seconds> <event> <fields>
# prio is the kernel priority: below 0 deadline, 0-99 RT, 100 and above CFS.
tracefs_sched_cpu_summary() {
    [ -r "${1:-}" ] || return 1
    awk -v cpus=",$2," -v mark="${3:-memlat_mark}" '
        function field(s, key,   i, r) {
            i = index(s, key)
            if (!i) return ""
            r = substr(s, i + length(key))
            sub(/ .*/, "", r)
            return r
        }
        function between(s, a, b,   i, j, r) {
            i = index(s, a)
            if (!i) return ""
            r = substr(s, i + length(a))
            j = index(r, b)
            return j ? substr(r, 1, j - 1) : r
        }
        function close_all(t,   c) {
            for (c in cur) {
                if (cur[c] != 0) {
                    rt[ph SUBSEP cur[c]] += (t - st[c]) * 1000000
                    seen[ph SUBSEP cur[c]] = 1
                }
                st[c] = t
            }
        }
        BEGIN { ph = "start"; t0 = "" }
        {
            if (!match($0, / [0-9]+\.[0-9]+: /)) next
            t = substr($0, RSTART + 1, RLENGTH - 3) + 0
            rest = substr($0, RSTART + RLENGTH)
            if (t0 == "") { t0 = t; pstart = t }
            ev = rest
            sub(/:.*/, "", ev)
            pre = substr($0, 1, RSTART - 1)
            cpu = ""
            if (match(pre, /\[[0-9]+\]/)) {
                cpu = substr(pre, RSTART + 1, RLENGTH - 2) + 0
                pre = substr(pre, 1, RSTART - 1)
            }
            sub(/^ +/, "", pre)
            sub(/ +$/, "", pre)
            waker = pre
            sub(/-[0-9]+$/, "", waker)
            if (ev == "tracing_mark_write" || ev == "print") {
                m = rest
                sub(/^[^:]*: */, "", m)
                if (index(m, mark " ") != 1) next
                np = substr(m, length(mark) + 2)
                sub(/[ \t].*/, "", np)
                close_all(t)
                dur[ph] += (t - pstart) * 1000000
                lastgap[ph] = (lastt[ph] != "") ? (t - lastt[ph]) * 1000000 : -1
                if (!(ph in order)) { order[ph] = ++nph; names[nph] = ph }
                if (np == "end") { done = 1; exit }
                ph = np
                pstart = t
                next
            }
            if (ev == "sched_switch") {
                if (!index(cpus, "," cpu ",")) next
                pp = field(rest, " prev_pid=") + 0
                nc = between(rest, "next_comm=", " next_pid=")
                npid = field(rest, " next_pid=") + 0
                npr = field(rest, " next_prio=") + 0
                if (!(cpu in cur)) {
                    cur[cpu] = pp
                    st[cpu] = pstart
                    if (pp != 0) {
                        comm[pp] = between(rest, "prev_comm=", " prev_pid=")
                        prio[pp] = field(rest, " prev_prio=") + 0
                    }
                }
                if (cur[cpu] != 0) {
                    rt[ph SUBSEP cur[cpu]] += (t - st[cpu]) * 1000000
                    seen[ph SUBSEP cur[cpu]] = 1
                }
                cur[cpu] = npid
                st[cpu] = t
                if (npid != 0) {
                    sw[ph SUBSEP npid]++
                    nsw[ph]++
                    comm[npid] = nc
                    prio[npid] = npr
                    seen[ph SUBSEP npid] = 1
                    lastt[ph] = t
                    lastp[ph] = npid
                }
                next
            }
            if (ev == "sched_wakeup" || ev == "sched_wakeup_new") {
                tc = field(rest, " target_cpu=") + 0
                if (!index(cpus, "," tc ",")) next
                wp = field(rest, " pid=") + 0
                comm[wp] = between(rest, "comm=", " pid=")
                prio[wp] = field(rest, " prio=") + 0
                wk[ph SUBSEP wp]++
                nwk[ph]++
                seen[ph SUBSEP wp] = 1
                wb[ph SUBSEP wp SUBSEP waker]++
                next
            }
            if (ev == "cpu_frequency" || ev == "cpu_frequency_limits") {
                c = field(rest, " cpu_id=")
                if (!index(cpus, "," c ",")) next
                f = rest
                sub(/^[^:]*: */, "", f)
                printf "F\t%s\t%.6f\t%s\t%s\n", ph, t, ev, f
            }
        }
        END {
            if (!done && t0 != "") {
                close_all(t)
                dur[ph] += (t - pstart) * 1000000
                lastgap[ph] = (lastt[ph] != "") ? (t - lastt[ph]) * 1000000 : -1
                if (!(ph in order)) { order[ph] = ++nph; names[nph] = ph }
            }
            for (k in wb) {
                split(k, a, SUBSEP)
                if (wb[k] > best[a[1] SUBSEP a[2]]) {
                    best[a[1] SUBSEP a[2]] = wb[k]
                    bestn[a[1] SUBSEP a[2]] = a[3]
                }
            }
            for (k in seen) {
                split(k, a, SUBSEP)
                p = a[1]
                id = a[2]
                if (rt[k] > 0 || sw[k] > 0) {
                    printf "R\t%s\t%s\t%d\t%d\t%d\t%s\n", p, id, rt[k] + 0.5, sw[k], prio[id], comm[id]
                    tot[p] += rt[k]
                    if (prio[id] < 0) dl[p] += rt[k]
                    else if (prio[id] < 100) rtt[p] += rt[k]
                }
                if (wk[k] > 0)
                    printf "W\t%s\t%s\t%d\t%d\t%s\t%s\n", p, id, wk[k], prio[id], bestn[k], comm[id]
            }
            for (i = 1; i <= nph; i++) {
                p = names[i]
                printf "P\t%s\t%d\n", p, dur[p] + 0.5
                printf "S\t%s\t%d\t%d\t%d\t%d\t%d\n", p, nsw[p], nwk[p], tot[p] + 0.5, rtt[p] + 0.5, dl[p] + 0.5
                if (lastgap[p] >= 0)
                    printf "L\t%s\t%d\t%s\t%d\t%s\n", p, lastgap[p] + 0.5, lastp[p], prio[lastp[p]], comm[lastp[p]]
            }
        }
    ' "$1"
}

# sched_debug_cpu_util <cpu-list>
# Print one line per CPU of <cpu-list> (comma separated) from the scheduler's
# debugfs dump: "cpuN nr_running R curr_pid P cfs_util_avg U cfs_util_est E
# rt_nr_running T dl_nr_running D cfs_runnable_avg A cfs_h_nr_runnable H
# cfs_h_nr_queued Q cfs_removed_runnable_avg X". The root cfs_rq is used;
# schedutil reads max(util_avg, runnable_avg, util_est) of it. Returns 1 when
# sched/debug is not readable (no debugfs or CONFIG_SCHED_DEBUG).
sched_debug_cpu_util() {
    sdcu_file=""
    for sdcu_try in /sys/kernel/debug/sched/debug /proc/sched_debug; do
        if [ -r "$sdcu_try" ]; then
            sdcu_file=$sdcu_try
            break
        fi
    done
    [ -n "$sdcu_file" ] || return 1
    awk -v cpus=",$1," '
        function val(   v) { v = $0; sub(/^[^:]*: */, "", v); return v }
        /^cpu#[0-9]+/ { c = $0; sub(/^cpu#/, "", c); sub(/[^0-9].*/, "", c); sec = "rq"; next }
        /^cfs_rq\[[0-9]+\]:\/?$/ { sec = "cfs"; next }
        /^cfs_rq\[/ { sec = "cfs-child"; next }
        /^rt_rq\[[0-9]+\]:\/?$/ { sec = "rt"; next }
        /^rt_rq\[/ { sec = "rt-child"; next }
        /^dl_rq\[/ { sec = "dl"; next }
        /^runnable tasks:/ { sec = "tasks"; next }
        c == "" || !index(cpus, "," c ",") { next }
        sec == "rq" && $1 == ".nr_running" { nr[c] = val() }
        sec == "rq" && $1 == ".curr->pid" { cp[c] = val() }
        sec == "cfs" && $1 == ".util_avg" { ua[c] = val() }
        sec == "cfs" && $1 == ".util_est" { ue[c] = val() }
        sec == "cfs" && $1 == ".runnable_avg" { ra[c] = val() }
        sec == "cfs" && $1 == ".h_nr_runnable" { hr[c] = val() }
        sec == "cfs" && $1 == ".h_nr_queued" { hq[c] = val() }
        sec == "cfs" && $1 == ".removed.runnable_avg" { xr[c] = val() }
        sec == "rt" && $1 == ".rt_nr_running" { rr[c] = val() }
        sec == "dl" && $1 == ".dl_nr_running" { dr[c] = val() }
        { seen[c] = 1 }
        END {
            n = split(substr(cpus, 2, length(cpus) - 2), l, ",")
            for (i = 1; i <= n; i++) {
                k = l[i]
                if (!(k in seen)) continue
                printf "cpu%s nr_running %s curr_pid %s cfs_util_avg %s cfs_util_est %s rt_nr_running %s dl_nr_running %s cfs_runnable_avg %s cfs_h_nr_runnable %s cfs_h_nr_queued %s cfs_removed_runnable_avg %s\n",
                    k, nr[k] "", cp[k] "", ua[k] "", ue[k] "", rr[k] "", dr[k] "", ra[k] "", hr[k] "", hq[k] "", xr[k] ""
            }
        }
    ' "$sdcu_file"
}

# cpufreq_policies_cap_min <state-file>
# Cap scaling_max_freq of every CPUFreq policy at its cpuinfo_min_freq, so the
# CPUs and any bandwidth vote tied to their OPPs drop to the lowest level. The
# original limits are recorded in <state-file> ("<policy-dir> <kHz>" lines)
# the first time; later calls keep them. Undo with
# cpufreq_policies_restore_max. The CPU sysfs root is CPUFREQ_SYS_CPU_ROOT
# when set (e.g. for a test fixture). Return 2 when there is no policy, 1 when
# a limit cannot be read or written.
cpufreq_policies_cap_min() {
    cpcm_found=0
    [ -s "$1" ] || : >"$1" || return 1
    for cpcm_p in "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"/cpufreq/policy[0-9]*; do
        [ -r "$cpcm_p/scaling_max_freq" ] || continue
        cpcm_found=1
        cpcm_min=$(read_first_line "$cpcm_p/cpuinfo_min_freq")
        is_unsigned_number "$cpcm_min" || return 1
        if ! grep -q "^$cpcm_p " "$1" 2>/dev/null; then
            cpcm_max=$(read_first_line "$cpcm_p/scaling_max_freq")
            is_unsigned_number "$cpcm_max" || return 1
            printf '%s %s\n' "$cpcm_p" "$cpcm_max" >>"$1" || return 1
        fi
        printf '%s\n' "$cpcm_min" >"$cpcm_p/scaling_max_freq" 2>/dev/null || return 1
        [ "$(read_first_line "$cpcm_p/scaling_max_freq")" -le "$cpcm_min" ] 2>/dev/null || return 1
    done
    [ "$cpcm_found" -eq 1 ] || return 2
    return 0
}

# cpufreq_policies_restore_max <state-file>
# Write back the scaling_max_freq values cpufreq_policies_cap_min recorded.
# The state file is kept, so caps can be applied again. scaling_max_freq reads
# back the effective limit, which a thermal cap may hold lower, so only the
# write is checked. Return 1 when a value cannot be written, 0 when there is
# nothing to restore.
cpufreq_policies_restore_max() {
    [ -s "$1" ] || return 0
    cprm_rc=0
    while read -r cprm_p cprm_max; do
        [ -n "$cprm_p" ] || continue
        printf '%s\n' "$cprm_max" >"$cprm_p/scaling_max_freq" 2>/dev/null || cprm_rc=1
    done <"$1"
    return "$cprm_rc"
}

# cpufreq_policy_set_range <policy-dir> <min-kHz> <max-kHz>
# Set scaling_min_freq and scaling_max_freq of one CPUFreq policy in an order
# the kernel accepts from any current range: the minimum first drops to
# cpuinfo_min_freq, then the maximum and the minimum are written. Equal
# values pin the policy at one frequency. Returns 1 when a write fails.
cpufreq_policy_set_range() {
    [ -w "${1:-}/scaling_min_freq" ] && [ -w "$1/scaling_max_freq" ] || return 1
    cpsr_floor=$(read_first_line "$1/cpuinfo_min_freq")
    if [ -n "$cpsr_floor" ]; then
        printf '%s\n' "$cpsr_floor" >"$1/scaling_min_freq" 2>/dev/null || return 1
    fi
    printf '%s\n' "$3" >"$1/scaling_max_freq" 2>/dev/null || return 1
    printf '%s\n' "$2" >"$1/scaling_min_freq" 2>/dev/null || return 1
}

# cpufreq_policy_spread_freqs <policy-dir> <count>
# Print up to <count> frequencies (kHz) of the policy's
# scaling_available_frequencies, ascending, spread evenly and always including
# the lowest and the highest. scaling_boost_frequencies count only while boost
# is enabled (the policy's or the global cpufreq boost file reads 1): with
# boost off the kernel leaves them out of cpuinfo_max_freq and clamps a
# scaling_max_freq write to the highest non-boost frequency. Returns 1 when
# the policy lists no frequency.
cpufreq_policy_spread_freqs() {
    cpsf_boost=""
    if [ "$(read_first_line "${1:-}/boost" 2>/dev/null)" = 1 ] ||
       [ "$(read_first_line /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)" = 1 ]; then
        cpsf_boost="$1/scaling_boost_frequencies"
    fi
    cat "${1:-}/scaling_available_frequencies" ${cpsf_boost:+"$cpsf_boost"} 2>/dev/null |
        tr ' ' '\n' | awk '$1 ~ /^[0-9]+$/' | sort -n -u | awk -v want="${2:-8}" '
            {
                f[++n] = $1
            }
            END {
                if (n == 0) {
                    exit 1
                }
                if (want < 2 || n <= want) {
                    for (i = 1; i <= n; i++) {
                        print f[i]
                    }
                    exit 0
                }
                last = 0
                for (k = 0; k < want; k++) {
                    i = 1 + int(k * (n - 1) / (want - 1) + 0.5)
                    if (i != last) {
                        print f[i]
                    }
                    last = i
                }
            }
        '
}

# cpufreq_limit_churn_start <state-file> <period-ms> <seconds> <log-file>
# Start one background process that alternates cpufreq_policies_cap_min and
# cpufreq_policies_restore_max on every CPUFreq policy each <period-ms> until a
# monotonic deadline <seconds> away, so CPU DVFS, and the interconnect votes
# that qcom-cpufreq-hw ties to the CPU OPPs, keep changing while a test runs.
# The limits end restored, also when the process is stopped with TERM. Writes
# "toggles=<n> failures=<n>" to <log-file> when it exits, and exits 1 when a
# limit could not be written. Sets CPUFREQ_CHURN_PID. Call it directly, not in
# a command substitution. Returns 2 when there is no CPUFreq policy, 3 for
# invalid input.
# shellcheck disable=SC2034 # CPUFREQ_CHURN_PID is read by the calling suite.
cpufreq_limit_churn_start() {
    CPUFREQ_CHURN_PID=""
    is_unsigned_number "${2:-}" && is_unsigned_number "${3:-}" && [ -n "${4:-}" ] || return 3
    [ "$2" -gt 0 ] || return 3
    set -- "$1" "$(awk -v ms="$2" 'BEGIN { printf "%.3f", ms / 1000 }')" "$3" "$4"
    for clcs_p in "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"/cpufreq/policy[0-9]*; do
        [ -w "$clcs_p/scaling_max_freq" ] && break
        clcs_p=""
    done
    [ -n "$clcs_p" ] || return 2
    (
        clcc_toggles=0
        clcc_fail=0
        trap 'cpufreq_policies_restore_max "$1" || clcc_fail=$((clcc_fail + 1)); printf "toggles=%s failures=%s\n" "$clcc_toggles" "$clcc_fail" >"$4"; exit $((clcc_fail > 0))' TERM
        clcc_end=$(($(get_monotonic_seconds) + $3))
        while [ "$(get_monotonic_seconds)" -lt "$clcc_end" ]; do
            cpufreq_policies_cap_min "$1" >/dev/null 2>&1 || clcc_fail=$((clcc_fail + 1))
            sleep "$2" 2>/dev/null || sleep 1
            cpufreq_policies_restore_max "$1" >/dev/null 2>&1 || clcc_fail=$((clcc_fail + 1))
            sleep "$2" 2>/dev/null || sleep 1
            clcc_toggles=$((clcc_toggles + 1))
        done
        printf 'toggles=%s failures=%s\n' "$clcc_toggles" "$clcc_fail" >"$4"
        [ "$clcc_fail" -eq 0 ]
    ) >/dev/null 2>&1 &
    CPUFREQ_CHURN_PID=$!
    return 0
}

# cpuidle_cpu_state_signature <cpu>
# Print the cpuidle states of <cpu> as "<name>:<disable>" words in state order
# on one line. Returns 2 when the CPU has no cpuidle states.
# shellcheck disable=SC2317
cpuidle_cpu_state_signature() {
    ccss_out=""
    for ccss_dir in /sys/devices/system/cpu/cpu"$1"/cpuidle/state[0-9]*; do
        [ -d "$ccss_dir" ] || continue
        ccss_out="$ccss_out $(read_first_line "$ccss_dir/name"):$(read_first_line "$ccss_dir/disable")"
    done
    [ -n "$ccss_out" ] || return 2
    printf '%s\n' "${ccss_out# }"
}

# cpuidle_cpu_usage_total <cpu>
# Print the sum of the usage counters of every cpuidle state of <cpu>.
# Returns 2 when the CPU has no cpuidle states.
# shellcheck disable=SC2317
cpuidle_cpu_usage_total() {
    set -- /sys/devices/system/cpu/cpu"$1"/cpuidle/state[0-9]*/usage
    [ -r "$1" ] || return 2
    cat "$@" 2>/dev/null | awk '{ s += $1 } END { printf "%.0f\n", s }'
}

# cpu_cluster_key <cpu>
# Print the cluster a CPU belongs to: "cluster<id>" from a set
# topology/cluster_id, else the CPUFreq policy name, else "package<id>", else "unknown".
# shellcheck disable=SC2317
cpu_cluster_key() {
    cck_dir="/sys/devices/system/cpu/cpu$1"
    cck_id=$(read_first_line "$cck_dir/topology/cluster_id")
    # An unset cluster_id reads -1, or 65535 on kernels printing it unsigned.
    if is_unsigned_number "$cck_id" && [ "$cck_id" != 65535 ]; then
        printf 'cluster%s\n' "$cck_id"
        return 0
    fi
    if [ -d "$cck_dir/cpufreq" ]; then
        cck_policy=$(readlink -f "$cck_dir/cpufreq" 2>/dev/null || true)
        if [ -n "$cck_policy" ]; then
            printf '%s\n' "${cck_policy##*/}"
            return 0
        fi
    fi
    cck_id=$(read_first_line "$cck_dir/topology/physical_package_id")
    if is_unsigned_number "$cck_id"; then
        printf 'package%s\n' "$cck_id"
        return 0
    fi
    printf 'unknown\n'
}

# cpu_hotplug_scan_kernel_faults <kernel-log> <output-file> [other-faults-file]
# Save to <output-file> the CPU hotplug, PSCI and cpuidle failure messages of
# arm64 smp.c and psci.c, kernel/cpu.c and cpuidle-psci.c, lockup, stall and
# hung task reports, and the BUG/WARNING/Oops blocks whose header or stack
# names the hotplug, idle or CPU bring-up path (kernel_log_filter_faults).
# Fault headers in <kernel-log> without such attribution, for example a
# driver warning raised from its own worker, go to [other-faults-file] so
# the caller can report them without blaming hotplug.
# Returns 0 when <output-file> is not empty, 1 when the log is clean.
# shellcheck disable=SC2317
cpu_hotplug_scan_kernel_faults() {
    chskf_stack=$(cpu_hotplug_fault_stack_ere)
    grep -E "$(cpu_hotplug_fault_signature_ere)" "$1" >"$2" 2>/dev/null
    kernel_log_filter_faults "$1" "$chskf_stack" >>"$2" 2>/dev/null || true
    if [ -n "${3:-}" ]; then
        grep -E "$(cpu_hotplug_fault_header_ere)" "$1" 2>/dev/null |
            grep -vxF -f "$2" >"$3" 2>/dev/null || true
    fi
    [ -s "$2" ]
}

# cpu_hotplug_fault_signature_ere
# Print the extended regex of the one-line hotplug, PSCI, cpuidle, lockup,
# stall and hung-task reports cpu_hotplug_scan_kernel_faults counts.
cpu_hotplug_fault_signature_ere() {
    printf '%s\n' 'CPU[0-9]+: failed to (boot|come online)|failed to boot CPU[0-9]+|CPU[0-9]+: failed in unknown state|CPU[0-9]+: died during early boot|may not have shut down cleanly|CPU[0-9]+: is stuck in kernel|CPU[0-9]+: will not boot|CPU[0-9]+ failed to report (dead|alive) state|Failed to offline CPU|CPU [0-9]+ (UP|DOWN) state .* failed|failed to PSCI idle|CPUidle PSCI: .*[Ff]ailed|Error taking CPU[0-9]+ (up|down)|blocked for more than|soft lockup|hard LOCKUP|rcu: INFO: .*stall|detected stalls? on CPUs|self-detected stall|workqueue lockup'
}

# cpu_hotplug_fault_stack_ere
# Print the extended regex of the stack frames that attribute a BUG/WARNING/
# Oops block to the hotplug, idle or CPU bring-up path.
cpu_hotplug_fault_stack_ere() {
    printf '%s\n' 'cpuhp|_cpu_(up|down)|cpu_(up|down|die)|cpu_startup_entry|takedown_cpu|secondary_start_kernel|__secondary_switched|do_idle|cpuidle|psci|smpboot|sched_cpu_|migration_cpu|multi_cpu_stop|stop_machine|tick_nohz|tick_cpu_dying|hrtimers_(prepare|dead|cpu)|timers_(prepare|dead)_cpu|rcutree_|rcu_report_dead|workqueue_(online|offline)_cpu|irq_migrate|irq_affinity_online|ct_(idle|kernel)_'
}

# cpu_hotplug_fault_header_ere
# Print the extended regex of the fault headers reported as other faults when
# their block is not attributed to hotplug.
cpu_hotplug_fault_header_ere() {
    printf '%s\n' 'BUG:|WARNING:|Oops|Internal error:|Unable to handle kernel|Kernel panic|kernel BUG at'
}

# cpu_hotplug_kernel_fault_report <label> <source> <collected> <faults> [other] [ignored] [ignore-ere] [extra-name] [extra-ere]
# Print a cpu_hotplug_scan_kernel_faults run for the console: its parameters
# (<source> names where <collected> came from and its window, then the
# signature, stack, header and optional ignore and extra patterns), each
# line of [ignored] as benign by --ignore, each line of [other] as benign
# because its stack is outside the hotplug and idle paths, each line of
# <faults> with the rule that counted it (signature, <extra-name> for a line
# matching <extra-ere>, else a fault block with a hotplug or idle stack
# frame), and "collected=N benign=N counted=N". At most 40 lines per class
# are printed; the counts cover all. Output: log lines. Returns 0.
cpu_hotplug_kernel_fault_report() {
    chkfr_label=$1
    chkfr_src=$2
    chkfr_all=$3
    chkfr_faults=$4
    chkfr_other=${5:-}
    chkfr_ign=${6:-}
    chkfr_ign_ere=${7:-}
    chkfr_xname=${8:-}
    chkfr_xere=${9:-}
    chkfr_sig=$(cpu_hotplug_fault_signature_ere)
    chkfr_n_all=$(wc -l <"$chkfr_all" 2>/dev/null | tr -d '[:space:]')
    chkfr_n_cnt=$(wc -l <"$chkfr_faults" 2>/dev/null | tr -d '[:space:]')
    chkfr_n_ign=0
    chkfr_n_oth=0
    [ -n "$chkfr_ign" ] && [ -r "$chkfr_ign" ] && chkfr_n_ign=$(wc -l <"$chkfr_ign" | tr -d '[:space:]')
    [ -n "$chkfr_other" ] && [ -r "$chkfr_other" ] && chkfr_n_oth=$(wc -l <"$chkfr_other" | tr -d '[:space:]')
    log_info "[$chkfr_label] scan source: $chkfr_src, ${chkfr_n_all:-0} lines collected"
    log_info "[$chkfr_label] counted rule signature: $chkfr_sig"
    log_info "[$chkfr_label] counted rule hotplug/idle stack (BUG/WARNING/Oops block with a frame matching): $(cpu_hotplug_fault_stack_ere)"
    [ -z "$chkfr_xere" ] || log_info "[$chkfr_label] counted rule $chkfr_xname: $chkfr_xere"
    log_info "[$chkfr_label] benign rule other-stack (not counted): $(cpu_hotplug_fault_header_ere) without a hotplug/idle frame"
    log_info "[$chkfr_label] benign rule --ignore: ${chkfr_ign_ere:-<none>}"
    chkfr_tmp="$chkfr_faults.report"
    : >"$chkfr_tmp" 2>/dev/null || return 0
    if [ "$chkfr_n_ign" -gt 0 ]; then
        head -n 40 "$chkfr_ign" | sed 's/^/benign (--ignore): /' >>"$chkfr_tmp"
    fi
    if [ "$chkfr_n_oth" -gt 0 ]; then
        head -n 40 "$chkfr_other" | sed 's/^/benign (other-stack, not counted): /' >>"$chkfr_tmp"
    fi
    head -n 40 "$chkfr_faults" 2>/dev/null | while IFS= read -r chkfr_line; do
        if printf '%s\n' "$chkfr_line" | grep -Eq -- "$chkfr_sig"; then
            chkfr_rule=signature
        elif [ -n "$chkfr_xere" ] && printf '%s\n' "$chkfr_line" | grep -Eq -- "$chkfr_xere"; then
            chkfr_rule=$chkfr_xname
        else
            chkfr_rule="hotplug/idle stack"
        fi
        printf 'counted (%s): %s\n' "$chkfr_rule" "$chkfr_line"
    done >>"$chkfr_tmp"
    [ -s "$chkfr_tmp" ] && log_file_with_label_escaped "$chkfr_label" "$chkfr_tmp" 130
    log_info "[$chkfr_label] summary: collected=${chkfr_n_all:-0} benign=$((chkfr_n_ign + chkfr_n_oth)) (--ignore=$chkfr_n_ign other-stack=$chkfr_n_oth) counted=${chkfr_n_cnt:-0}"
    return 0
}

# numeric_min_median_max <file>
# Print "<count> <min> <median> <max>" for the numbers in <file>, one per line,
# with three decimals. Returns 1 when the file has no number.
# shellcheck disable=SC2317
numeric_min_median_max() {
    grep -E '^[0-9]+(\.[0-9]+)?$' "$1" 2>/dev/null | sort -n | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) exit 1
            if (NR % 2) med = v[(NR + 1) / 2]
            else med = (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%d %.3f %.3f %.3f\n", NR, v[1], med, v[NR]
        }'
}

# numeric_min_median_max_censored <file>
# Like numeric_min_median_max for lines that are a number or a right-censored
# ">number" (the true value is above it, e.g. an event that did not happen
# within a window). Censored values rank above every plain value, ordered by
# their bound. Prints "<count> <min> <median> <max>"; a value that is, or
# that averages, a censored one is printed with a ">" prefix and is a lower
# bound. Returns 1 when the file holds no value.
numeric_min_median_max_censored() {
    grep -E '^>?[0-9]+(\.[0-9]+)?$' "$1" 2>/dev/null | awk '
        { c = (substr($1, 1, 1) == ">"); v = c ? substr($1, 2) + 0 : $1 + 0; printf "%d %s\n", c, v }
    ' | sort -k1,1n -k2,2n | awk '
        { c[NR] = $1; v[NR] = $2 }
        function show(x, cen) { return sprintf("%s%.3f", cen ? ">" : "", x) }
        END {
            if (NR == 0) exit 1
            if (NR % 2) {
                m = (NR + 1) / 2
                med = show(v[m], c[m])
            } else {
                m = NR / 2
                med = show((v[m] + v[m + 1]) / 2, c[m] || c[m + 1])
            }
            printf "%d %s %s %s\n", NR, show(v[1], c[1]), med, show(v[NR], c[NR])
        }'
}

# proc_fd_count <pid>
# Print the number of open file descriptors of process <pid>. Returns 1 with
# no output when /proc/<pid>/fd cannot be listed (no such process, not
# permitted, hardened /proc), so a failed read is never counted as 0.
proc_fd_count() {
    pfc_list=$(ls -1 "/proc/$1/fd" 2>/dev/null) || return 1
    printf '%s\n' "$pfc_list" | awk 'NF { n++ } END { print n + 0 }'
}

# proc_fd_top_targets <pid> <n>
# Print the <n> most frequent targets of the open descriptors of process
# <pid> as "<count> <target>;" entries on one line, for a descriptor leak
# report. Prints nothing when /proc/<pid>/fd cannot be listed.
proc_fd_top_targets() {
    for pftt_f in /proc/"$1"/fd/*; do
        readlink "$pftt_f" 2>/dev/null
    done | sort | uniq -c | sort -rn | head -n "$2" | sed 's/^ *//' | tr '\n' ';'
}

# tsv_group_summary <tsv-file> <value-column> <key-column>...
# For a tab-separated file with a header row, print one line per distinct
# combination of the key columns: "<keys> rows=N <value-name> min=X avg=Y
# max=Z" over the rows whose value column is numeric. Columns are 1-based.
# Used to put a per-iteration table on the console in a few lines.
tsv_group_summary() {
    tgs_file=$1
    tgs_val=$2
    shift 2
    awk -F '\t' -v v="$tgs_val" -v keys="$*" '
        BEGIN { nk = split(keys, kc, " ") }
        NR == 1 { vname = $v; next }
        $v ~ /^[0-9]+(\.[0-9]+)?$/ {
            k = ""
            for (i = 1; i <= nk; i++) k = k (i > 1 ? " " : "") $kc[i]
            n[k]++
            s[k] += $v
            if (!(k in mn) || $v + 0 < mn[k]) mn[k] = $v + 0
            if ($v + 0 > mx[k]) mx[k] = $v + 0
        }
        END { for (k in n) printf "%s rows=%d %s min=%s avg=%.1f max=%s\n", k, n[k], vname, mn[k], s[k] / n[k], mx[k] }
    ' "$tgs_file" | sort
}

# ns_delta_ms <nanoseconds> [subtract-nanoseconds]
# Print <nanoseconds> minus the optional offset, in milliseconds with three
# decimals, clamped at 0. Returns 1 for a non-numeric input.
# shellcheck disable=SC2317
ns_delta_ms() {
    awk -v n="$1" -v o="${2:-0}" 'BEGIN {
        if (n !~ /^[0-9]+$/ || o !~ /^[0-9]+$/) exit 1
        d = n - o
        if (d < 0) d = 0
        printf "%.3f\n", d / 1000000
    }'
}


# rng_validate_entropy <source> <blocks> <maximum-failures> <out-dir> <read-seconds> <statistics-seconds>
# Require complete entropy and statistics from the selected source. No fallback.
rng_validate_entropy() (
    trap 'managed_timeout_cancel_bounded 2' 0
    trap 'exit 1' HUP INT TERM
    rng_source="$1"
    rng_blocks="$2"
    rng_max_failures="$3"
    rng_output="$4"
    rng_read_seconds="$5"
    rng_statistics_seconds="$6"
    rng_bytes=$((4 + rng_blocks * 2500))
    if run_with_managed_timeout "$rng_read_seconds" "$rng_output" entropy \
        head -c "$rng_bytes" "$rng_source" >"$rng_output/entropy.bin" 2>"$rng_output/read.log"; then
        rng_read_rc=0
    else
        rng_read_rc=$?
    fi
    rng_actual=$(wc -c <"$rng_output/entropy.bin")
    log_info "RNG read: source=$rng_source bytes=$rng_actual expected=$rng_bytes exit_status=$rng_read_rc"
    if [ "$rng_read_rc" -ne 0 ] || [ "$rng_actual" -ne "$rng_bytes" ]; then
        cat "$rng_output/read.log"
        return 1
    fi
    # shellcheck disable=SC2016 # Expand child positional arguments after launch.
    run_with_managed_timeout "$rng_statistics_seconds" "$rng_output" statistics \
        sh -c 'exec rngtest -c "$2" <"$1"' sh "$rng_output/entropy.bin" "$rng_blocks" \
        >"$rng_output/rngtest.log" 2>&1
    rng_status=$?
    cat "$rng_output/rngtest.log"
    rng_failures=$(awk '/^rngtest: FIPS 140-2 failures:/ {print $NF; exit}' "$rng_output/rngtest.log")
    rng_successes=$(awk '/^rngtest: FIPS 140-2 successes:/ {print $NF; exit}' "$rng_output/rngtest.log")
    case "$rng_failures:$rng_successes" in
        *[!0-9:]*|:*|*:)
            log_fail "RNG statistics are missing or malformed"
            return 1
            ;;
    esac
    if [ "$rng_status" -gt 1 ] || [ $((rng_failures + rng_successes)) -ne "$rng_blocks" ] ||
       [ "$rng_failures" -gt "$rng_max_failures" ]; then
        log_fail "RNG statistics incomplete or above threshold: successes=$rng_successes failures=$rng_failures exit_status=$rng_status"
        return 1
    fi
)

# kernel_attribute_value <path>
# Print a trimmed first line. Propagate read_first_line failure.
# An existing empty file is a successful empty read.
# shellcheck disable=SC2317
kernel_attribute_value() {
    kav_path="$1"
    kav_raw=$(read_first_line "$kav_path")
    kav_rc=$?
    [ "$kav_rc" -eq 0 ] || return "$kav_rc"
    printf '%s\n' "$kav_raw" | tr -d '\r' | sed 's/[[:space:]]*$//'
}

# Return 0 for a decimal integer, including a leading minus.
# shellcheck disable=SC2317
is_signed_number() {
    isn_value="$1"

    case "$isn_value" in
        -)
            return 1
            ;;
        -*)
            isn_value="${isn_value#-}"
            ;;
    esac
    is_unsigned_number "$isn_value"
}

# kernel_record_attribute <label> <path> [unsigned|signed|1]
# Record SKIP when the node is absent, FAIL when a present node cannot be
# read or has the wrong numeric form, and PASS for a successful read.
# shellcheck disable=SC2317
kernel_record_attribute() {
    kra_label="$1"
    kra_path="$2"
    kra_kind="${3:-}"

    if [ ! -e "$kra_path" ]; then
        test_result_record SKIP "$kra_label missing: $kra_path"
        return 2
    fi
    if [ ! -r "$kra_path" ]; then
        test_result_record FAIL "$kra_label not readable: $kra_path"
        return 1
    fi
    kra_val=$(kernel_attribute_value "$kra_path") || {
        test_result_record FAIL "$kra_label read failed: $kra_path"
        return 1
    }
    case "$kra_kind" in
        unsigned|1)
            if ! is_unsigned_number "$kra_val"; then
                test_result_record FAIL "$kra_label not an unsigned integer: $kra_path='$kra_val'"
                return 1
            fi
            ;;
        signed)
            if ! is_signed_number "$kra_val"; then
                test_result_record FAIL "$kra_label not an integer: $kra_path='$kra_val'"
                return 1
            fi
            ;;
    esac
    test_result_record PASS "$kra_label ok: $kra_path='$kra_val'"
    return 0
}

# kernel_config_state <CONFIG_NAME>
# Print y, m, n, or another configured value. Return the status of
# kernel_config_value so a missing config file is not reported as disabled.
# shellcheck disable=SC2317
kernel_config_state() {
    kcs_line=$(kernel_config_value "$1") || return $?
    printf '%s\n' "${kcs_line#*=}"
}

# kernel_isolcpus_split <isolcpus-value>
# Split an isolcpus= value such as "nohz,domain,2-3" into its housekeeping
# flags and CPU list. Prints "<flags>|<cpu-list>", with flags comma separated
# and empty when none were given (the kernel then isolates the domain).
# shellcheck disable=SC2317
kernel_isolcpus_split() {
    kis_list="$1"
    kis_flags=""
    while :; do
        case "$kis_list" in
            [a-z_]*,*)
                kis_flags="$kis_flags${kis_flags:+,}${kis_list%%,*}"
                kis_list=${kis_list#*,}
                ;;
            *)
                break
                ;;
        esac
    done
    printf '%s|%s\n' "$kis_flags" "$kis_list"
}

# kernel_config_is_enabled <CONFIG_NAME>
# Return 0 for y or m. Return 1 when the option is disabled or its state
# cannot be read. Callers that must distinguish those cases use
# kernel_config_state.
# shellcheck disable=SC2317
kernel_config_is_enabled() {
    kcie_state=$(kernel_config_state "$1") || return 1
    case "$kcie_state" in
        y|m)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# memdump_spr_config_entries <spr_config-file>
# Print one "<cpu> <spr>" line per SPR the Memory Dump V2 driver collects, in
# list order, from a saved msm_mem_dump spr_config. The driver prints a
# "spr data for CPU[<n>] below:" header for each CPU with an SPR dump region,
# followed by one decimal SPR value per line. Returns 1 when the file is
# unreadable or has no CPU header.
# shellcheck disable=SC2317
memdump_spr_config_entries() {
    [ -r "$1" ] || return 1
    awk '
        /^spr data for CPU\[[0-9]+\] below:/ {
            cpu = $0
            sub(/^spr data for CPU\[/, "", cpu)
            sub(/\].*/, "", cpu)
            headers++
            next
        }
        cpu != "" && /^-?[0-9]+$/ { print cpu, $0 }
        END { exit headers ? 0 : 1 }
    ' "$1"
}

# memdump_spr_format_versions <sprs_format_version-file>
# Print one "<cpu> <version>" line per CPU with an SPR dump region from a
# saved msm_mem_dump sprs_format_version. Returns 1 when no CPU is listed.
# shellcheck disable=SC2317
memdump_spr_format_versions() {
    [ -r "$1" ] || return 1
    awk '
        /^SPR data format version for cpu[0-9]+ is -?[0-9]+$/ {
            cpu = $6
            sub(/^cpu/, "", cpu)
            print cpu, $8
            n++
        }
        END { exit n ? 0 : 1 }
    ' "$1"
}

# kernel_page_size
# Print the kernel base page size in bytes, from getconf or, when getconf is
# absent as on BusyBox images, from the KernelPageSize of this shell's mappings.
# Returns 1 when neither source gives a positive value.
# shellcheck disable=SC2317
kernel_page_size() {
    kps=$(getconf PAGESIZE 2>/dev/null || true)
    case "$kps" in
        ''|*[!0-9]*|0)
            kps=$(awk '$1 == "KernelPageSize:" && $2 > 0 { print $2 * 1024; exit }' /proc/self/smaps 2>/dev/null || true)
            ;;
    esac
    case "$kps" in
        ''|*[!0-9]*|0)
            return 1
            ;;
    esac
    printf '%s\n' "$kps"
}

# proc_stat_field <stat-file> <field-number>
# Print field N (1-based, as numbered in proc(5)) of a saved /proc/<pid>/stat
# line. The command name is skipped at its last ')' so names with spaces or
# parentheses cannot shift the fields. Returns 1 when the field is absent.
# shellcheck disable=SC2317
proc_stat_field() {
    awk -v n="$2" '
        NR == 1 {
            p = 0
            for (i = length($0); i > 0; i--) {
                if (substr($0, i, 1) == ")") {
                    p = i
                    break
                }
            }
            if (p == 0 || n < 3) {
                exit 1
            }
            c = split(substr($0, p + 2), f, " ")
            if (n - 2 > c) {
                exit 1
            }
            print f[n - 2]
            found = 1
        }
        END {
            exit !found
        }
    ' "$1"
}

# path_executable_file <name>
# Print the first executable regular file named <name> in a PATH directory,
# bypassing shell builtins and applets that command -v would report. Returns
# 1 when PATH has none.
path_executable_file() {
    pef_path=$(printf '%s\n' "$PATH" | tr ':' '\n' | while IFS= read -r pef_dir; do
        if [ -n "$pef_dir" ] && [ -f "$pef_dir/$1" ] && [ -x "$pef_dir/$1" ]; then
            printf '%s\n' "$pef_dir/$1"
            break
        fi
    done)
    [ -n "$pef_path" ] || return 1
    printf '%s\n' "$pef_path"
}

# elf_file_type <path>
# Print the ELF object type of a file: exec (ET_EXEC), dyn (ET_DYN, PIE or
# shared object) or other. Only little-endian files are decoded. Returns 1
# when the file is not a readable little-endian ELF file.
# shellcheck disable=SC2317
elf_file_type() {
    eft_magic=$(od -An -tx1 -N6 "$1" 2>/dev/null | tr -d ' \n')
    case "$eft_magic" in
        7f454c46??01) ;;
        *) return 1 ;;
    esac
    eft_type=$(od -An -tx1 -j16 -N2 "$1" 2>/dev/null | tr -d ' \n')
    case "$eft_type" in
        0200) printf 'exec\n' ;;
        0300) printf 'dyn\n' ;;
        *) printf 'other\n' ;;
    esac
}

# values_varying_bits
# Read unsigned decimal values below 2^53 from stdin, one per line, and print
# "<distinct-values> <varying-bit-positions> <lowest-varying-bit>": the number
# of distinct values, the number of bit positions that are not identical in
# all values, and the lowest such position (0-based, -1 when none varies).
# shellcheck disable=SC2317
values_varying_bits() {
    awk '
        $1 ~ /^[0-9]+$/ {
            n++
            v[n] = $1 + 0
            if (!($1 in seen)) {
                seen[$1] = 1
                d++
            }
        }
        END {
            bits = 0
            low = -1
            pw = 1
            for (k = 0; k < 53; k++) {
                first = -1
                for (i = 1; i <= n; i++) {
                    b = int(v[i] / pw) % 2
                    if (first < 0) {
                        first = b
                    } else if (b != first) {
                        bits++
                        if (low < 0) {
                            low = k
                        }
                        break
                    }
                }
                pw *= 2
            }
            printf "%d %d %d\n", d, bits, low
        }
    '
}

# hex_to_decimal
# Convert hexadecimal values below 2^53 from stdin to decimal, one per line.
# shellcheck disable=SC2317
hex_to_decimal() {
    awk '
        {
            h = tolower($1)
            sub(/^0x/, "", h)
            if (h !~ /^[0-9a-f]+$/) {
                next
            }
            v = 0
            for (i = 1; i <= length(h); i++) {
                v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
            }
            printf "%.0f\n", v
        }
    '
}

# values_entropy_estimate
# Read unsigned decimal values below 2^53 from stdin, one per line, and print
# "<n> <distinct> <varying-bits> <lowest-varying-bit> <bit-entropy> <pairs> <collision-entropy> <bound>":
#   bit-entropy        sum over bit positions of the binary entropy of the
#                      observed ones fraction, in bits (an estimate of the
#                      randomized width that also drops for biased bits);
#   pairs              number of sample pairs with equal values;
#   collision-entropy  log2(n*(n-1)/2 / pairs), the Renyi order-2 estimate;
#   bound              1 when no pair collided, the collision entropy is then
#                      only the lower bound log2(n*(n-1)/2) the sample count
#                      can show.
# Returns 1 when fewer than two values were read.
# shellcheck disable=SC2317
values_entropy_estimate() {
    awk '
        $1 ~ /^[0-9]+$/ {
            n++
            v[n] = $1 + 0
            c[$1]++
        }
        END {
            if (n < 2) {
                exit 1
            }
            d = 0
            pairs = 0
            for (k in c) {
                d++
                pairs += c[k] * (c[k] - 1) / 2
            }
            bits = 0
            low = -1
            h = 0
            pw = 1
            for (k = 0; k < 53; k++) {
                ones = 0
                for (i = 1; i <= n; i++) {
                    ones += int(v[i] / pw) % 2
                }
                if (ones > 0 && ones < n) {
                    p = ones / n
                    h += -(p * log(p) + (1 - p) * log(1 - p)) / log(2)
                    bits++
                    if (low < 0) {
                        low = k
                    }
                }
                pw *= 2
            }
            all = n * (n - 1) / 2
            bound = 0
            if (pairs > 0) {
                h2 = log(all / pairs) / log(2)
            } else {
                h2 = log(all) / log(2)
                bound = 1
            }
            printf "%d %d %d %d %.2f %d %.2f %d\n", n, d, bits, low, h, pairs, h2, bound
        }
    '
}

# values_uniform_bounds <samples> <bits>
# Print "<expected-pairs> <allowed-pairs> <min-bit-entropy>" for <samples>
# values drawn uniformly from 2^<bits> values:
#   expected-pairs   n*(n-1)/2 / 2^bits, the expected number of equal pairs;
#   allowed-pairs    the smallest k with P(pairs > k) below 1e-6 under the
#                    Poisson approximation (normal approximation above 50);
#   min-bit-entropy  the lowest values_entropy_estimate bit-entropy a uniform
#                    source gives: <bits> less three times the expected
#                    small-sample deficit bits/(2n ln 2), less one bit.
# shellcheck disable=SC2317
values_uniform_bounds() {
    awk -v n="$1" -v b="$2" 'BEGIN {
        lam = n * (n - 1) / 2 / (2 ^ b)
        if (lam > 50) {
            k = int(lam + 5 * sqrt(lam) + 1)
        } else {
            p = exp(-lam)
            cdf = p
            k = 0
            while (1 - cdf > 1e-6 && k < 10000) {
                k++
                p = p * lam / k
                cdf += p
            }
        }
        floor = b - 3 * b / (2 * n * log(2)) - 1
        if (floor < 0) {
            floor = 0
        }
        printf "%.6f %d %.2f\n", lam, k, floor
    }'
}

# lines_equal_pairs
# Print the number of pairs of equal lines read from stdin.
# shellcheck disable=SC2317
lines_equal_pairs() {
    awk '{ c[$0]++ } END { p = 0; for (k in c) p += c[k] * (c[k] - 1) / 2; printf "%d\n", p }'
}

# elf_max_load_align <path>
# Print the largest power-of-two p_align of the PT_LOAD program headers of a
# little-endian ELF file, in bytes, as maximum_alignment() in fs/binfmt_elf.c
# computes it before page alignment. Prints 0 when no PT_LOAD header has a
# power-of-two alignment. Returns 1 when the file is not a readable
# little-endian ELF file or its program headers are beyond the first 64 KiB.
# shellcheck disable=SC2317
elf_max_load_align() {
    od -An -v -tu1 -N 65536 "$1" 2>/dev/null | awk '
        function num(off, len,    r, i) {
            r = 0
            for (i = len - 1; i >= 0; i--) {
                r = r * 256 + b[off + i]
            }
            return r
        }
        { for (i = 1; i <= NF; i++) b[n++] = $i }
        END {
            if (n < 52 || b[0] != 127 || b[1] != 69 || b[2] != 76 || b[3] != 70 || b[5] != 1) {
                exit 1
            }
            if (b[4] == 2) {
                phoff = num(32, 8); entsz = num(54, 2); phnum = num(56, 2); aoff = 48; alen = 8
            } else if (b[4] == 1) {
                phoff = num(28, 4); entsz = num(42, 2); phnum = num(44, 2); aoff = 28; alen = 4
            } else {
                exit 1
            }
            if (entsz < aoff + alen || phoff + phnum * entsz > n) {
                exit 1
            }
            best = 0
            for (i = 0; i < phnum; i++) {
                base = phoff + i * entsz
                if (num(base, 4) != 1) {
                    continue
                }
                a = num(base + aoff, alen)
                p = 1
                while (p < a) {
                    p *= 2
                }
                if (a > 0 && p == a && a > best) {
                    best = a
                }
            }
            printf "%.0f\n", best
        }
    '
}

# aslr_sample_layouts <program> <prefix> <count> [wrapper...]
# Execute <program> /proc/self/stat /proc/self/maps <count> times, optionally
# through a wrapper command such as "setarch aarch64 -R" or "taskset -c 2",
# and save each process's own stat line and maps in <prefix>-<i>.txt.
# <program> must be a real executable started with execve, not a builtin.
# Returns 1 on the first execution that fails, its stderr is <prefix>-<i>.err.
# shellcheck disable=SC2317
aslr_sample_layouts() {
    asl_prog=$1
    asl_prefix=$2
    asl_count=$3
    shift 3
    asl_i=1
    while [ "$asl_i" -le "$asl_count" ]; do
        ( exec "$@" "$asl_prog" /proc/self/stat /proc/self/maps ) >"$asl_prefix-$asl_i.txt" 2>"$asl_prefix-$asl_i.err" || return 1
        asl_i=$((asl_i + 1))
    done
    return 0
}

# aslr_layout_table <prefix> <count>
# Parse the files written by aslr_sample_layouts in one pass and print one
# line per sample: "<i> <pid> <cpu> <stack> <code> <brk-offset> <vdso> <lib> <lib-path>"
# with decimal addresses: stack is startstack (stat field 28), code is
# start_code (26), brk-offset is start_brk (47) less end_data (46), which
# isolates the arch_randomize_brk() offset from the PIE load bias, vdso is
# the [vdso] start and lib the lowest shared object mapping (the mmap base
# region). An absent value is "-". cpu is the CPU the process last ran on
# (field 39).
# shellcheck disable=SC2317
aslr_layout_table() {
    alt_i=1
    while [ "$alt_i" -le "$2" ]; do
        [ -r "$1-$alt_i.txt" ] || return 1
        alt_i=$((alt_i + 1))
    done
    alt_i=1
    while [ "$alt_i" -le "$2" ]; do
        cat "$1-$alt_i.txt"
        printf '#end\n'
        alt_i=$((alt_i + 1))
    done | awk '
        function hex(h,    i, r) {
            h = tolower(h)
            r = 0
            for (i = 1; i <= length(h); i++) {
                r = r * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
            }
            return r
        }
        function flush() {
            printf "%d %s %s %s %s %s %s %s %s\n", s, pid, cpu, stk, code, brk, vdso, lib, lpath
        }
        BEGIN { s = 1; first = 1 }
        /^#end$/ {
            flush()
            s++
            first = 1
            next
        }
        first {
            first = 0
            pid = "-"; cpu = "-"; stk = "-"; code = "-"; brk = "-"; vdso = "-"; lib = "-"; lpath = "-"
            p = 0
            for (i = length($0); i > 0; i--) {
                if (substr($0, i, 1) == ")") {
                    p = i
                    break
                }
            }
            if (p == 0) {
                next
            }
            pid = $1
            c = split(substr($0, p + 2), f, " ")
            if (c >= 45) {
                code = f[24]
                stk = f[26]
                cpu = f[37]
                if (f[45] >= f[44]) {
                    brk = sprintf("%.0f", f[45] - f[44])
                }
            }
            next
        }
        $6 == "[vdso]" && vdso == "-" {
            split($1, a, "-")
            vdso = sprintf("%.0f", hex(a[1]))
            next
        }
        lib == "-" && $6 ~ /\/(ld-|ld\.so|lib)[^\/]*\.so/ {
            split($1, a, "-")
            lib = sprintf("%.0f", hex(a[1]))
            lpath = $6
        }
    '
}

# aslr_expected_region_bits <stack|brk|vdso|code|lib> <compat 0|1> <page-shift> <mmap-rnd-bits> [alignment-bytes]
# Print the randomization width in bits that the arm64 kernel applies to a
# region of a freshly executed process:
#   stack  STACK_RND_MASK pages (randomize_stack_top() in mm/util.c) plus the
#          sub-page offset of arch_align_stack() in 16-byte steps: 26 bits for
#          64-bit tasks and 19 for compat tasks with any page size;
#   brk    randomize_page(brk, SZ_1G), or SZ_32M for compat (arch_randomize_brk()):
#          30 or 25 bits less the page shift;
#   vdso   placed through get_unmapped_area() below the mmap base, so the
#          mmap_rnd_bits of arch_mmap_rnd() (64-bit tasks only);
#   code   ELF_ET_DYN_BASE + arch_mmap_rnd() masked to the largest PT_LOAD
#          p_align (load_elf_binary()), and lib, mapped below the mmap base by
#          the loader with the object alignment: mmap_rnd_bits less the bits
#          between the page shift and the alignment.
# <mmap-rnd-bits> may be empty for stack and brk. Returns 1 for other
# architectures, compat vDSO, unknown regions and a missing mmap-rnd-bits.
# shellcheck disable=SC2317
aslr_expected_region_bits() {
    case "$(uname -m 2>/dev/null)" in
        aarch64|arm64) ;;
        *) return 1 ;;
    esac
    aerb_align=${5:-0}
    aerb_abits=0
    aerb_p=1
    while [ "$aerb_p" -lt "$aerb_align" ] && [ "$aerb_abits" -lt 40 ]; do
        aerb_p=$((aerb_p * 2))
        aerb_abits=$((aerb_abits + 1))
    done
    aerb_abits=$((aerb_abits - $3))
    [ "$aerb_abits" -lt 0 ] && aerb_abits=0
    case "$1" in
        stack)
            if [ "$2" -eq 1 ]; then printf '19\n'; else printf '26\n'; fi
            ;;
        brk)
            if [ "$2" -eq 1 ]; then printf '%d\n' $((25 - $3)); else printf '%d\n' $((30 - $3)); fi
            ;;
        vdso)
            [ "$2" -eq 0 ] && is_unsigned_number "$4" || return 1
            printf '%d\n' "$4"
            ;;
        code|lib)
            is_unsigned_number "$4" || return 1
            printf '%d\n' $(($4 - aerb_abits))
            ;;
        *)
            return 1
            ;;
    esac
}

# aslr_sampling_context
# Establish what userspace ASLR sampling needs and set:
#   ASLR_LEVEL         kernel.randomize_va_space (0, 1 or 2);
#   ASLR_PROGRAM       the cat executable in PATH, run once per sample;
#   ASLR_PROGRAM_REAL  its resolved path, ASLR_PROGRAM_TYPE its ELF type
#                      (exec, dyn, other or unknown);
#   ASLR_COMPAT        1 for a 32-bit program, which uses compat bits;
#   ASLR_RND_FILE and ASLR_RND_BITS  the vm.mmap_rnd_bits (or compat) sysctl
#                      file and value, ASLR_RND_BITS empty when unreadable;
#   ASLR_PAGE_SHIFT    from KernelPageSize in /proc/self/smaps, or empty;
#   ASLR_CODE_ALIGN    largest PT_LOAD p_align of the program, 0 if unknown.
# Returns 1 with ASLR_REASON set when randomize_va_space is unreadable, 2
# when no cat executable is in PATH.
# shellcheck disable=SC2317,SC2034
aslr_sampling_context() {
    ASLR_REASON=""
    ASLR_LEVEL=$(cat /proc/sys/kernel/randomize_va_space 2>/dev/null || true)
    case "$ASLR_LEVEL" in
        0|1|2) ;;
        *)
            ASLR_REASON="Cannot read kernel.randomize_va_space (got '$ASLR_LEVEL')"
            return 1
            ;;
    esac
    if ! ASLR_PROGRAM=$(path_executable_file cat); then
        ASLR_REASON="No cat executable is in PATH to sample fresh process layouts"
        return 2
    fi
    ASLR_PROGRAM_REAL=$(readlink -f "$ASLR_PROGRAM" 2>/dev/null || printf '%s\n' "$ASLR_PROGRAM")
    ASLR_PROGRAM_TYPE=$(elf_file_type "$ASLR_PROGRAM_REAL" || printf 'unknown\n')
    ASLR_COMPAT=0
    ASLR_RND_FILE=/proc/sys/vm/mmap_rnd_bits
    if [ "$(od -An -tx1 -j4 -N1 "$ASLR_PROGRAM_REAL" 2>/dev/null | tr -d ' \n')" = 01 ]; then
        ASLR_COMPAT=1
        [ -e /proc/sys/vm/mmap_rnd_compat_bits ] && ASLR_RND_FILE=/proc/sys/vm/mmap_rnd_compat_bits
    fi
    ASLR_RND_BITS=$(cat "$ASLR_RND_FILE" 2>/dev/null || true)
    is_unsigned_number "$ASLR_RND_BITS" || ASLR_RND_BITS=""
    case "$(awk '/^KernelPageSize:/ { print $2; exit }' /proc/self/smaps 2>/dev/null)" in
        4) ASLR_PAGE_SHIFT=12 ;;
        16) ASLR_PAGE_SHIFT=14 ;;
        64) ASLR_PAGE_SHIFT=16 ;;
        *) ASLR_PAGE_SHIFT="" ;;
    esac
    ASLR_CODE_ALIGN=$(elf_max_load_align "$ASLR_PROGRAM_REAL" 2>/dev/null || printf '0\n')
    return 0
}

# aslr_table_regions <layout-table>
# Print the regions an aslr_layout_table output can be judged on, from its
# first row: stack, vdso and lib when present, code only for an ET_DYN (PIE)
# program and brk only at randomize_va_space 2. Uses aslr_sampling_context.
# shellcheck disable=SC2317
aslr_table_regions() {
    awk -v pie="$([ "${ASLR_PROGRAM_TYPE:-}" = dyn ] && echo 1)" -v lvl="${ASLR_LEVEL:-0}" '
        NR == 1 {
            if ($4 != "-") printf "stack "
            if ($7 != "-") printf "vdso "
            if (pie == 1 && $5 != "-") printf "code "
            if ($8 != "-") printf "lib "
            if (lvl == 2 && $6 != "-") printf "brk "
            printf "\n"
            exit
        }
    ' "$1"
}

# aslr_region_column <stack|code|brk|vdso|lib>
# Print the aslr_layout_table column that holds a region's value.
# shellcheck disable=SC2317
aslr_region_column() {
    case "$1" in
        stack) printf '4\n' ;;
        code) printf '5\n' ;;
        brk) printf '6\n' ;;
        vdso) printf '7\n' ;;
        lib) printf '8\n' ;;
        *) return 1 ;;
    esac
}

# aslr_region_stats <layout-table> <region>
# Print the statistics of one region over every row of an aslr_layout_table
# output (one or more concatenated tables), as
#   "<n> <distinct> <varying-bits> <lowest-bit> <bit-entropy> <pairs> <collision-entropy> <bound> <expected-bits> <expected-pairs> <allowed-pairs> <min-bit-entropy>"
# The first eight fields come from values_entropy_estimate. expected-bits is
# aslr_expected_region_bits for this kernel and program, with the code
# alignment from ASLR_CODE_ALIGN and the lib alignment from the mapped
# object's PT_LOAD headers; the last three fields are "-" when it is unknown,
# otherwise values_uniform_bounds for n samples of that width.
# Returns 1 when a row lacks the region or fewer than two rows exist.
# shellcheck disable=SC2317
aslr_region_stats() {
    ars_col=$(aslr_region_column "$2") || return 1
    ars_vals=$(awk -v c="$ars_col" '{ print $c }' "$1")
    printf '%s\n' "$ars_vals" | grep -q '^-$' && return 1
    ars_est=$(printf '%s\n' "$ars_vals" | values_entropy_estimate) || return 1
    ars_n=${ars_est%% *}
    ars_align=0
    case "$2" in
        code) ars_align=${ASLR_CODE_ALIGN:-0} ;;
        lib)
            ars_path=$(awk 'NR == 1 { print $9 }' "$1")
            ars_align=$(elf_max_load_align "$ars_path" 2>/dev/null || printf '0\n')
            ;;
    esac
    if [ -n "${ASLR_PAGE_SHIFT:-}" ] &&
       ars_exp=$(aslr_expected_region_bits "$2" "${ASLR_COMPAT:-0}" "$ASLR_PAGE_SHIFT" "${ASLR_RND_BITS:-}" "$ars_align"); then
        printf '%s %s %s\n' "$ars_est" "$ars_exp" "$(values_uniform_bounds "$ars_n" "$ars_exp")"
    else
        printf '%s - - - -\n' "$ars_est"
    fi
}

# kernel_count_lines
# Count non-empty lines on stdin.
# shellcheck disable=SC2317
kernel_count_lines() {
    awk 'NF { n++ } END { print n + 0 }'
}

# kernel_cpumask_valid <mask>
# Return 0 for a nonempty comma-separated hexadecimal cpumask. Width is not
# fixed, and offline CPU bits are allowed. Empty and non-hex masks fail.
# shellcheck disable=SC2317
kernel_cpumask_valid() {
    kcm_mask="$1"
    [ -n "$kcm_mask" ] || return 1
    printf '%s\n' "$kcm_mask" | tr ',' '\n' |
        while IFS= read -r kcm_part || [ -n "$kcm_part" ]; do
            [ -n "$kcm_part" ] || exit 1
            case "$kcm_part" in
                *[!0-9a-fA-F]*)
                    exit 1
                    ;;
            esac
        done
}

# kernel_cpu_list_valid <list>
# Return 0 only for a nonempty Linux CPU list whose every entry is numeric.
# shellcheck disable=SC2317
kernel_cpu_list_valid() {
    kcl_list="$1"
    [ -n "$kcl_list" ] || return 1
    printf '%s\n' "$kcl_list" | tr ',' '\n' |
        while IFS= read -r kcl_part || [ -n "$kcl_part" ]; do
            [ -n "$kcl_part" ] || exit 1
            case "$kcl_part" in
                *-*)
                    kcl_start="${kcl_part%-*}"
                    kcl_end="${kcl_part#*-}"
                    is_unsigned_number "$kcl_start" || exit 1
                    is_unsigned_number "$kcl_end" || exit 1
                    [ "$kcl_start" -le "$kcl_end" ] || exit 1
                    ;;
                *)
                    is_unsigned_number "$kcl_part" || exit 1
                    ;;
            esac
        done
}

# kernel_idle_classify_log <capture-directory>
# Classify an existing scan_dmesg_errors capture for residency observation.
# Preserve raw evidence, separating the unused boot PC-mode rejection from
# blocking errors only with a later successful OSI setup and active PSCI driver.
# Return 0 for no blocking errors, 1 for errors, 2 for unavailable evidence.
kernel_idle_classify_log() (
    kicl_dir="$1"
    [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ] || exit 2
    [ -s "$kicl_dir/dmesg_snapshot.log" ] || exit 2
    [ -r "$kicl_dir/dmesg_errors.log" ] || exit 2
    kicl_driver=$(kernel_attribute_value /sys/devices/system/cpu/cpuidle/current_driver) || kicl_driver=unknown
    printf '%s\n' "$kicl_driver" >"$kicl_dir/idle_driver.log" || exit 2
    : >"$kicl_dir/idle_warnings.log" || exit 2
    : >"$kicl_dir/idle_errors.log" || exit 2

    # psci_1_0_init() attempts PC mode without aborting initialization on error.
    # psci_cpuidle_domain_probe() announces OSI only after SET_SUSPEND_MODE
    # succeeds. Do not excuse an OSI rejection, a later PC rejection, repeated
    # mode failures, or a fault block just because OSI once initialized.
    if ! awk -v driver="$kicl_driver" \
        -v warnings="$kicl_dir/idle_warnings.log" \
        -v errors="$kicl_dir/idle_errors.log" '
        function message(line) {
            sub(/^([[][^]]+[]][[:space:]]*)+/, "", line)
            return line
        }
        FILENAME==ARGV[1] {
            text=message($0)
            if (text=="psci: OSI mode supported.") supported=FNR
            if (text=="psci: [Firmware Bug]: failed to set PC mode: -3") {
                denied=FNR
                denied_line=$0
                denied_count++
                supported_before=(supported>0 && supported<denied)
            }
            if (text ~ /^psci: .*failed to set .* mode:/) failures++
            if (text ~ /^CPUidle PSCI: Initialized CPU PM domain topology using .* mode$/) {
                initialized=FNR
                osi=(text=="CPUidle PSCI: Initialized CPU PM domain topology using OSI mode")
            }
            next
        }
        {
            if (driver=="psci_idle" && supported_before && denied_count==1 &&
                failures==1 && initialized>denied && osi && $0==denied_line) {
                print >warnings
            } else {
                print >errors
            }
        }
    ' "$kicl_dir/dmesg_snapshot.log" "$kicl_dir/dmesg_errors.log"; then
        exit 2
    fi
    log_info "CPU idle driver=$kicl_driver, retained kernel evidence=$kicl_dir"
    if [ -s "$kicl_dir/idle_warnings.log" ]; then
        log_file_with_label CPU-idle-firmware-warning "$kicl_dir/idle_warnings.log"
        log_warn "Boot PC-mode request was denied, later OSI initialization succeeded with the PSCI driver active. Residency is validated separately, this does not certify PC-mode firmware support"
    fi
    if [ -s "$kicl_dir/idle_errors.log" ]; then
        log_file_with_label CPU-idle-errors "$kicl_dir/idle_errors.log"
        exit 1
    fi
    exit 0
)

# kernel_cpu_power_domains <pm-genpd-root> <output-file>
# Retain CPU-attached domains and all parents discovered through sub_domains.
# Return 0 for a nonempty inventory, 2 for none, 1 for an I/O error. No stdout.
kernel_cpu_power_domains() (
    kpd_root="$1"
    kpd_output="$2"
    : >"$kpd_output" || exit 1
    for kpd_domain in "$kpd_root"/*; do
        [ -d "$kpd_domain" ] || continue
        if [ -r "$kpd_domain/devices" ] && grep -Eq '(^|[/:])cpu[0-9]+$' "$kpd_domain/devices"; then
            printf '%s\n' "${kpd_domain##*/}" >>"$kpd_output" || exit 1
        fi
    done
    kpd_added=1
    while [ "$kpd_added" -eq 1 ]; do
        kpd_added=0
        for kpd_domain in "$kpd_root"/*; do
            [ -r "$kpd_domain/sub_domains" ] || continue
            if grep -Fxq "${kpd_domain##*/}" "$kpd_output"; then
                continue
            fi
            while IFS= read -r kpd_child; do
                if grep -Fxq "$kpd_child" "$kpd_output"; then
                    printf '%s\n' "${kpd_domain##*/}" >>"$kpd_output" || exit 1
                    kpd_added=1
                    break
                fi
            done <"$kpd_domain/sub_domains"
        done
    done
    [ -s "$kpd_output" ] || exit 2
)

# kernel_genpd_state_deltas <before-idle-states> <after-idle-states>
# Compare validated debugfs tables, printing per-state entry/rejection deltas.
# Return 1 on changed inventory/schema or any regressed accounting counter.
kernel_genpd_state_deltas() {
    awk '
        FNR==1 {next}
        FILENAME==ARGV[1] {
            columns[$1]=NF
            for (field=2; field<=NF; field++) baseline[$1,field]=$field
            next
        }
        {
            if (!($1 in columns) || NF!=columns[$1]) bad=1
            for (field=2; field<=NF; field++)
                if ($field<baseline[$1,field]) bad=1
            seen[$1]=1
            printf "state=%s usage_delta=%.0f rejected_delta=%.0f\n",$1,$3-baseline[$1,3],$4-baseline[$1,4]
        }
        END {for (state in columns) if (!(state in seen)) bad=1; exit bad}
    ' "$1" "$2"
}

# kernel_genpd_residency_verdict <id> <before-totals> <after-totals> [minimum]
# Read validated rows: id total_idle_ms read_start_seconds read_end_seconds.
# Print one PASS/FAIL/SKIP and reason, including read/rounding uncertainty.
# Without a minimum, FAIL denotes invalid accounting, not absent residency.
# Return awk I/O status, the caller owns result publication and retry policy.
kernel_genpd_residency_verdict() {
    awk -v id="$1" -v minimum="${4:-}" '
        $1!=id {next}
        FILENAME==ARGV[1] {start=$2; read_start=$3; read_end=$4; starts++; next}
        {
            ends++
            shortest=($3-read_end)*1000-10
            longest=($4-read_start)*1000+10
            delta=$2-start
        }
        END {
            if (starts!=1 || ends!=1 || shortest<=0 || longest<shortest) {
                print "FAIL Invalid per-domain observation interval, inspect retained read timestamps"
                exit
            }
            if (delta<0) {
                print "FAIL total_idle_time regressed, inspect retained counters"
                exit
            }
            if (delta-1>longest+0.000001) {
                printf "FAIL idle_delta_ms=%.0f exceeds maximum_elapsed_ms=%.3f, inspect counter accounting",delta,longest
                exit
            }
            low=100*(delta>0 ? delta-1 : 0)/longest
            high=100*(delta+1)/shortest
            reason="residency advanced"
            if (minimum!="" && (delta==0 || high<minimum)) {
                state="FAIL"
                reason="residency below requested minimum"
            } else if (minimum!="" && low<minimum) {
                state="SKIP"
                reason="minimum overlaps timing uncertainty, use a longer observation budget"
            } else if (delta>0) state="PASS"
            else {
                state="SKIP"
                reason="no residency observed, inspect idle policy and attached-device activity"
            }
            printf "%s measured_idle_percent=%.3f (lower bound) upper_bound_percent=%.3f idle_delta_ms=%.0f elapsed_ms=[%.3f,%.3f], %s",state,low,high,delta,shortest,longest,reason
        }
    ' "$2" "$3"
}

# kernel_cpu_activity_deltas <before-proc-stat> <after-proc-stat>
# Print CPU-id, status, scheduler-idle-percent, idle-ticks, total-ticks, reason.
# Compare the first eight accounting fields, excluding duplicated guest time.
# I/O wait may decrease on Linux, report an unusable window rather than clamp it.
# Per-CPU FAIL denotes malformed/regressed evidence, SKIP denotes no valid window.
# Return awk I/O status, no policy changes or result publication.
kernel_cpu_activity_deltas() {
    awk '
        $1 !~ /^cpu[0-9]+$/ {next}
        {
            phase=(FILENAME==ARGV[1] ? 1 : 2)
            id=substr($1,4)
            cpus[id]=1
            if (seen[phase,id]++ || NF<9) bad[id]=1
            for (field=2; field<=9; field++) {
                if ($field !~ /^[0-9]+$/) bad[id]=1
                value[phase,id,field]=$field
            }
        }
        END {
            for (id in cpus) {
                state="PASS"; reason="scheduler-accounting"; total=0; idle=0
                if (!seen[1,id] || !seen[2,id]) {
                    state="SKIP"; reason="CPU-inventory-changed"
                } else {
                    for (field=2; field<=9; field++) {
                        delta=value[2,id,field]-value[1,id,field]
                        if (delta<0) {
                            if (field==6) {state="SKIP"; reason="iowait-decreased"}
                            else bad[id]=1
                        }
                        total+=delta
                        if (field==5) idle=delta
                    }
                    if (total<=0) {state="SKIP"; reason="accounting-did-not-advance"}
                }
                if (bad[id]) {state="FAIL"; reason="malformed-or-regressed-CPU-accounting"}
                percent=(state=="PASS" ? sprintf("%.6f",100*idle/total) : "unavailable")
                printf "%s %s %s %.0f %.0f %s\n",id,state,percent,idle,total,reason
            }
        }
    ' "$1" "$2"
}

# kernel_irq_activity_deltas <before-interrupts> <after-interrupts>
# Print changed IRQ/softirq counters with CPU identities and raw counter pairs.
# Optional diagnostic only, inventory/read/format changes are reported as unknown.
# No result publication or runtime mutation, return awk I/O status.
kernel_irq_activity_deltas() {
    awk '
        FNR==1 {
            phase=(FILENAME==ARGV[1] ? 1 : 2)
            columns[phase]=NF
            for (field=1; field<=NF; field++) {
                if ($field !~ /^CPU[0-9]+$/) bad=1
                if (seen_cpu[phase,$field]++) bad=1
                cpu[phase,field]=$field
            }
            next
        }
        {
            # Architecture footers need not have one counter per CPU.
            # Retain these raw, do not assign a global counter to a CPU or
            # discard useful per-CPU IRQ evidence because of an unknown row.
            if ($1 !~ /:$/ || NF<columns[phase]+1 || $1 ~ /^(Err|ERR|MIS):$/) {
                printf "Unparsed interrupt row phase=%d: %s\n",phase,$0
                unparsed=1
                next
            }
            label=$1
            if (rows[phase,label]++) bad=1
            for (field=1; field<=columns[phase]; field++) {
                if ($(field+1) !~ /^[0-9]+$/) {bad=1; continue}
                key=label SUBSEP cpu[phase,field]
                values[phase,key]=$(field+1)
                keys[key]=1
                present[phase,key]=1
            }
            if (phase==2) {
                description[label]=""
                for (field=columns[phase]+2; field<=NF; field++)
                    description[label]=description[label] " " $field
            }
        }
        END {
            if (bad || !columns[1] || !columns[2]) {
                print "Interrupt activity unavailable, missing or malformed snapshots"
                exit
            }
            changes=0
            for (key in keys) {
                split(key,parts,SUBSEP)
                if (!present[1,key] || !present[2,key]) {
                    printf "IRQ=%s CPU=%s inventory changed, delta unavailable\n",parts[1],parts[2]
                    changes++
                } else {
                    delta=values[2,key]-values[1,key]
                    if (delta!=0) {
                        printf "IRQ=%s %s before=%.0f after=%.0f delta=%.0f%s%s\n", \
                            parts[1],parts[2],values[1,key],values[2,key],delta, \
                            (delta<0 ? " counter-regressed" : ""),description[parts[1]]
                        changes++
                    }
                }
            }
            if (!changes) print "No changed parsed per-CPU interrupt counters in the captured context window"
            if (unparsed) print "Unparsed rows are retained above, no per-CPU delta is asserted for them"
        }
    ' "$1" "$2"
}

# kernel_genpd_activity_snapshot <output-directory> <pm-genpd-root> <domains-file>
# Retain read-only activity and runtime-PM context outside the quiet measurement.
# Resolve attachment names through sysfs buses, or legacy /devices paths.
# Optional unavailable data is explicit in context.log and never implies health.
# No stdout, returns 1 only when the retained context cannot be written.
kernel_genpd_activity_snapshot() (
    kgas_output="$1"
    kgas_root="$2"
    kgas_domains="$3"
    mkdir -p "$kgas_output" || exit 1
    exec >"$kgas_output/context.log" || exit 1
    printf 'Diagnostic snapshot, not synchronized with residency reads\n'
    uname -a
    printf 'Kernel command line: '
    cat /proc/cmdline 2>/dev/null || printf 'unavailable\n'
    for kgas_file in /proc/uptime /proc/stat /proc/interrupts /proc/softirqs /proc/loadavg; do
        kgas_name=${kgas_file##*/}
        if cat "$kgas_file" >"$kgas_output/$kgas_name.log" 2>/dev/null; then
            printf 'Captured %s in %s\n' "$kgas_file" "$kgas_output/$kgas_name.log"
        else
            printf 'Unavailable %s\n' "$kgas_file"
        fi
    done
    if command -v ps >/dev/null 2>&1; then
        if ! ps -e -o pid,comm,time >"$kgas_output/processes.log" 2>"$kgas_output/processes-error.log"; then
            ps >"$kgas_output/processes.log" 2>>"$kgas_output/processes-error.log" || printf 'Process snapshot unavailable\n'
        fi
    else
        printf 'Process snapshot unavailable, ps not installed\n'
    fi
    for kgas_file in /sys/devices/system/cpu/cpuidle/current_driver \
        /sys/devices/system/cpu/cpuidle/current_governor_ro \
        /sys/devices/system/cpu/cpu[0-9]*/power/pm_qos_resume_latency_us \
        /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state[0-9]*/disable; do
        [ -e "$kgas_file" ] || continue
        kgas_value=$(kernel_attribute_value "$kgas_file") || kgas_value=unavailable
        [ -n "$kgas_value" ] || kgas_value=unavailable
        printf '%s=%s\n' "$kgas_file" "$kgas_value"
    done
    while IFS= read -r kgas_domain; do
        printf '\nDomain=%s\n' "$kgas_domain"
        for kgas_attribute in status idle_states_desc; do
            printf '%s:\n' "$kgas_attribute"
            cat "$kgas_root/$kgas_domain/$kgas_attribute" 2>/dev/null || printf 'unavailable\n'
        done
        if [ ! -r "$kgas_root/$kgas_domain/devices" ]; then
            printf 'Attached-device inventory unavailable\n'
            continue
        fi
        while IFS= read -r kgas_device; do
            kgas_found=0
            case "$kgas_device" in
                /devices/*)
                    kgas_pattern="/sys$kgas_device"
                    ;;
                ''|*/*)
                    printf 'Unresolved attachment=%s\n' "$kgas_device"
                    continue
                    ;;
                *)
                    kgas_pattern=""
                    ;;
            esac
            for kgas_candidate in ${kgas_pattern:+"$kgas_pattern"} /sys/bus/*/devices/"$kgas_device"; do
                [ -d "$kgas_candidate" ] || continue
                kgas_path=$(cd "$kgas_candidate" && pwd -P) || continue
                kgas_found=1
                printf 'Attachment=%s path=%s\n' "$kgas_device" "$kgas_path"
                for kgas_link in driver of_node; do
                    kgas_value=$(cd "$kgas_path/$kgas_link" 2>/dev/null && pwd -P) || kgas_value=unavailable
                    printf '%s=%s\n' "$kgas_link" "$kgas_value"
                done
                for kgas_attribute in control runtime_status runtime_usage autosuspend_delay_ms \
                    runtime_active_time runtime_suspended_time \
                    pm_qos_resume_latency_us pm_qos_latency_tolerance_us pm_qos_no_power_off; do
                    kgas_value=$(kernel_attribute_value "$kgas_path/power/$kgas_attribute") || kgas_value=unavailable
                    [ -n "$kgas_value" ] || kgas_value=unavailable
                    printf '%s=%s\n' "$kgas_attribute" "$kgas_value"
                done
            done
            if [ "$kgas_found" -eq 0 ]; then
                printf 'Unresolved attachment=%s, runtime-PM state unknown\n' "$kgas_device"
            fi
        done <"$kgas_root/$kgas_domain/devices"
    done <"$kgas_domains"
)

# kernel_cpuidle_snapshot <output-file>
# Capture enabled and disabled state counters for the online CPU mask.
# Columns: CPU, state, disabled, usage, time_us, rejected (- if unavailable).
# Return 0 for a complete snapshot, 2 for no states, 1 for invalid/read errors.
# No policy changes or kernel-log reads are performed.
kernel_cpuidle_snapshot() (
    kcs_output="$1"
    kcs_online=$(cat /sys/devices/system/cpu/online 2>/dev/null) || exit 1
    kernel_cpu_list_valid "$kcs_online" || exit 1
    : >"$kcs_output" || exit 1
    for kcs_cpu in $(expand_cpu_list "$kcs_online"); do
        for kcs_state in /sys/devices/system/cpu/cpu"$kcs_cpu"/cpuidle/state[0-9]*; do
            [ -d "$kcs_state" ] || continue
            kcs_disabled=0
            if [ -e "$kcs_state/disable" ]; then
                kcs_disabled=$(kernel_attribute_value "$kcs_state/disable") || exit 1
            fi
            case "$kcs_disabled" in
                0|1)
                    ;;
                *)
                    exit 1
                    ;;
            esac
            kcs_usage=$(kernel_attribute_value "$kcs_state/usage") || exit 1
            kcs_time=$(kernel_attribute_value "$kcs_state/time") || exit 1
            is_unsigned_number "$kcs_usage" && is_unsigned_number "$kcs_time" || exit 1
            kcs_rejected=-
            if [ -e "$kcs_state/rejected" ]; then
                kcs_rejected=$(kernel_attribute_value "$kcs_state/rejected") || exit 1
                is_unsigned_number "$kcs_rejected" || exit 1
            fi
            printf '%s %s %s %s %s %s\n' "$kcs_cpu" "${kcs_state##*/}" \
                "$kcs_disabled" "$kcs_usage" "$kcs_time" "$kcs_rejected" >>"$kcs_output" || exit 1
        done
    done
    [ -s "$kcs_output" ] || exit 2
)

# kernel_list_all_cpus
# Print cpuN for every CPU directory, including CPUs that are offline.
# shellcheck disable=SC2317
kernel_list_all_cpus() {
    for klc_dir in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$klc_dir" ] || continue
        klc_base="${klc_dir##*/}"
        case "$klc_base" in
            cpu*[!0-9]*)
                continue
                ;;
        esac
        printf '%s\n' "$klc_base"
    done
}

# file_written_this_boot <path>
# Return success when a file was written during the current boot.
# A "# boot_id=<id>" line in the file is authoritative when the kernel boot
# ID is available, otherwise the file modification time is compared with the
# boot time from /proc/stat.
# Return: 0 when written during this boot, 1 when it predates this boot or
# cannot be dated.
file_written_this_boot() {
    fwtb_path="$1"
    fwtb_boot_id=""
    fwtb_file_boot_id=""

    [ -f "$fwtb_path" ] || return 1

    if [ -r /proc/sys/kernel/random/boot_id ]; then
        fwtb_boot_id="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
    fi

    fwtb_file_boot_id="$(sed -n 's/^#[[:space:]]*boot_id=//p' "$fwtb_path" 2>/dev/null | sed -n '1p')"

    if [ -n "$fwtb_boot_id" ] && [ -n "$fwtb_file_boot_id" ]; then
        [ "$fwtb_boot_id" = "$fwtb_file_boot_id" ]
        return $?
    fi

    fwtb_btime="$(awk '$1 == "btime" { print $2 }' /proc/stat 2>/dev/null || true)"
    fwtb_mtime="$(stat -c %Y "$fwtb_path" 2>/dev/null || true)"

    case "$fwtb_btime:$fwtb_mtime" in
        *[!0-9:]*|:*|*:)
            return 1
            ;;
    esac

    [ "$fwtb_mtime" -ge "$fwtb_btime" ]
}

# kernel_cmdline_param <name>
# Print the value of the last <name>=<value> on the kernel command line, or an
# empty line for a bare <name> flag. Returns 0 when the parameter is present,
# 1 when it is absent and 2 when /proc/cmdline is unreadable.
# shellcheck disable=SC2317
kernel_cmdline_param() {
    [ -r /proc/cmdline ] || return 2
    awk -v name="$1" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i == name) {
                    value = ""
                    found = 1
                } else if (index($i, name "=") == 1) {
                    value = substr($i, length(name) + 2)
                    found = 1
                }
            }
        }
        END {
            if (!found) {
                exit 1
            }
            print value
        }
    ' /proc/cmdline
}

# kernel_boot_log_capture <output-file> [printk]
# Save the kernel log of the current boot with "[seconds.fraction]" leading
# timestamps and set KERNEL_BOOT_LOG_SOURCE to the source used.
# Default mode: prefers journalctl -k -b -o short-monotonic, which keeps early
# boot after the dmesg ring buffer wraps, then dmesg. short-monotonic prints
# when journald received each message, not its printk time, so use this mode
# only for message content.
# "printk" mode: the timestamps are the kernel printk times. Prefers dmesg
# when its boot banner is timestamped, then the journal's
# _SOURCE_BOOTTIME_TIMESTAMP (or the older _SOURCE_MONOTONIC_TIMESTAMP) of
# each kernel record, which journald copies from /dev/kmsg. Use this mode to
# measure intervals between boot messages.
# Returns 0 when the saved log reaches the boot banner, 2 when it is
# unavailable or no longer covers early boot.
# shellcheck disable=SC2317,SC2034 # KERNEL_BOOT_LOG_SOURCE is read by the caller.
kernel_boot_log_capture() {
    KERNEL_BOOT_LOG_SOURCE=none
    : >"$1" 2>/dev/null || return 2
    kblc_banner='Booting Linux on physical CPU|Linux version '
    if [ "${2:-}" = "printk" ]; then
        kblc_stamped="^\\[ *[0-9]+\\.[0-9]+\\] .*($kblc_banner)"
        if command -v dmesg >/dev/null 2>&1; then
            dmesg >"$1" 2>/dev/null || : >"$1"
            if grep -Eq "$kblc_stamped" "$1" 2>/dev/null; then
                KERNEL_BOOT_LOG_SOURCE=dmesg
                return 0
            fi
        fi
        command -v journalctl >/dev/null 2>&1 || return 2
        for kblc_fields in \
            --output-fields=_SOURCE_BOOTTIME_TIMESTAMP,_SOURCE_MONOTONIC_TIMESTAMP,MESSAGE ""; do
            # shellcheck disable=SC2086 # empty kblc_fields drops the option
            journalctl -k -b -o export --no-pager $kblc_fields 2>/dev/null |
                awk '
                    function flush(t, n) {
                        if (have_msg) {
                            t = (boot != "") ? boot : mono
                            if (t ~ /^[0-9]+$/) {
                                n = length(t)
                                if (n < 7) {
                                    t = substr("0000000", 1, 7 - n) t
                                    n = 7
                                }
                                printf "[%5s.%s] %s\n", substr(t, 1, n - 6), substr(t, n - 5), msg
                            } else {
                                print msg
                            }
                        }
                        boot = ""
                        mono = ""
                        msg = ""
                        have_msg = 0
                    }
                    $0 == "" { flush(); next }
                    index($0, "_SOURCE_BOOTTIME_TIMESTAMP=") == 1 { boot = substr($0, 28); next }
                    index($0, "_SOURCE_MONOTONIC_TIMESTAMP=") == 1 { mono = substr($0, 29); next }
                    index($0, "MESSAGE=") == 1 { msg = substr($0, 9); have_msg = 1; next }
                    END { flush() }
                ' >"$1" 2>/dev/null || : >"$1"
            if grep -Eq "$kblc_stamped" "$1" 2>/dev/null; then
                KERNEL_BOOT_LOG_SOURCE=journal-printk
                return 0
            fi
        done
        return 2
    fi
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b -o short-monotonic --no-pager >"$1" 2>/dev/null || : >"$1"
        KERNEL_BOOT_LOG_SOURCE=journal-receive
    fi
    if ! grep -Eq "$kblc_banner" "$1" 2>/dev/null && command -v dmesg >/dev/null 2>&1; then
        dmesg >"$1" 2>/dev/null || : >"$1"
        KERNEL_BOOT_LOG_SOURCE=dmesg
    fi
    grep -Eq "$kblc_banner" "$1" 2>/dev/null || return 2
    return 0
}

# kernel_log_first_seconds <log-file> <extended-regex>
# Print the leading "[seconds.fraction]" timestamp of the first line matching
# the regex. Returns 1 when no line matches or that line has no timestamp.
# shellcheck disable=SC2317
kernel_log_first_seconds() {
    awk -v re="$2" '
        $0 ~ re {
            if (match($0, /^\[ *[0-9]+\.[0-9]+\]/)) {
                t = substr($0, RSTART + 1, RLENGTH - 2)
                gsub(/ /, "", t)
                print t
                found = 1
            }
            exit
        }
        END { exit !found }
    ' "$1" 2>/dev/null
}

# kernel_seconds_delta_ms <start-seconds> <end-seconds>
# Print end minus start in milliseconds with three decimals. Returns 1 for a
# non-numeric value or a negative interval.
# shellcheck disable=SC2317
kernel_seconds_delta_ms() {
    awk -v s="$1" -v e="$2" 'BEGIN {
        if (s !~ /^[0-9]+(\.[0-9]+)?$/ || e !~ /^[0-9]+(\.[0-9]+)?$/ || e < s) {
            exit 1
        }
        printf "%.3f\n", (e - s) * 1000
    }'
}

# decimal_greater_than <a> <b>
# Return 0 when the decimal number a is greater than b, 1 otherwise or when
# either value is not a non-negative decimal number.
# shellcheck disable=SC2317
decimal_greater_than() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        if (a !~ /^[0-9]+(\.[0-9]+)?$/ || b !~ /^[0-9]+(\.[0-9]+)?$/) {
            exit 1
        }
        exit !(a + 0 > b + 0)
    }'
}

# arm64_boot_log_cpus <boot-log>
# Print "<cpu> <mpidr> <midr> <seconds>" for the boot CPU ("Booting Linux on
# physical CPU", logical CPU 0) and every "CPU<n>: Booted secondary processor"
# line from arch/arm64, in log order. MPIDR has no leading zeros, MIDR is
# 0x%08x, both lowercase. <seconds> is "-" for a line without a timestamp.
# Returns 1 when the log has none of these lines.
# shellcheck disable=SC2317
arm64_boot_log_cpus() {
    awk '
        function stamp(t) {
            if (match($0, /^\[ *[0-9]+\.[0-9]+\]/)) {
                t = substr($0, RSTART + 1, RLENGTH - 2)
                gsub(/ /, "", t)
                return t
            }
            return "-"
        }
        function hexnorm(v, pad) {
            v = tolower(v)
            sub(/^0x/, "", v)
            sub(/^0+/, "", v)
            if (v == "") {
                v = "0"
            }
            while (length(v) < pad) {
                v = "0" v
            }
            return "0x" v
        }
        function emit(cpu, rest, f, n) {
            gsub(/[][]/, " ", rest)
            n = split(rest, f, " ")
            if (n < 2) {
                return
            }
            print cpu, hexnorm(f[1], 0), hexnorm(f[2], 8), stamp()
            found = 1
        }
        /Booting Linux on physical CPU 0x[0-9a-fA-F]+ \[0x[0-9a-fA-F]+\]/ {
            emit(0, substr($0, index($0, "physical CPU ") + 13))
            next
        }
        match($0, /CPU[0-9]+: Booted secondary processor 0x[0-9a-fA-F]+ \[0x[0-9a-fA-F]+\]/) {
            line = substr($0, RSTART, RLENGTH)
            cpu = substr(line, 4, index(line, ":") - 4)
            emit(cpu, substr(line, index(line, "processor ") + 10))
        }
        END { exit !found }
    ' "$1" 2>/dev/null
}

# dt_cpu_node_hwid <cpu-node-dir>
# Print the CPU node reg (the MPIDR hardware ID) as lowercase hex without
# leading zeros, the form arm64_boot_log_cpus uses. Returns 1 without reg.
# shellcheck disable=SC2317
dt_cpu_node_hwid() {
    dcnh_hex=$(dt_property_hex "$1" reg) || return 1
    [ -n "$dcnh_hex" ] || return 1
    dcnh_hex=$(printf '%s\n' "$dcnh_hex" | tr 'A-F' 'a-f' | sed 's/^0*//')
    printf '0x%s\n' "${dcnh_hex:-0}"
}

# cpu_midr_el1 <cpu-number>
# Print the low 32 bits of /sys/devices/system/cpu/cpu<N>/regs/identification/
# midr_el1 as 0x%08x, the MIDR form of the arm64 boot messages. Returns 1 when
# the register file is unavailable (it exists only for online CPUs).
# shellcheck disable=SC2317
cpu_midr_el1() {
    cme_value=$(cat "/sys/devices/system/cpu/cpu$1/regs/identification/midr_el1" 2>/dev/null) || return 1
    cme_value=$(printf '%s\n' "$cme_value" | tr -d '[:space:]' | tr 'A-F' 'a-f')
    cme_value=${cme_value#0x}
    case "$cme_value" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    while [ "${#cme_value}" -lt 8 ]; do
        cme_value="0$cme_value"
    done
    printf '0x%s\n' "$(printf '%s\n' "$cme_value" | sed 's/.*\(........\)$/\1/')"
}

# watchdog_provider_node <sysfs-dir>
# Print the character device for a watchdog provider that has a readable
# identity. Return 1 when identity or the character device is missing.
# shellcheck disable=SC2317
watchdog_provider_node() {
    wpn_dir="$1"
    wpn_name="${wpn_dir##*/}"
    [ -d "$wpn_dir" ] || return 1
    wpn_identity=$(kernel_attribute_value "$wpn_dir/identity") || return 1
    [ -n "$wpn_identity" ] || return 1
    if [ -c "/dev/$wpn_name" ]; then
        printf '%s\n' "/dev/$wpn_name"
        return 0
    fi
    if [ "$wpn_name" = "watchdog0" ] && [ -c /dev/watchdog ]; then
        printf '%s\n' "/dev/watchdog"
        return 0
    fi
    return 1
}

# WATCHDOG_KERNEL_LOG_REGEX
# Kernel log module and fault regex of the watchdog core and the Qualcomm
# watchdog drivers (qcom-wdt, sbsa_gwdt, gunyah_wdt), for scan_dmesg_errors
# and kernel_log_record_new_errors in the watchdog suites.
# shellcheck disable=SC2034 # Read by the watchdog suites.
WATCHDOG_KERNEL_LOG_REGEX='watchdog|wdt|qcom_wdt|apps_wdt|sbsa-gwdt|gunyah-wdt|gunyah_wdt'

# watchdog_sysfs_dirs
# Print registered /sys/class/watchdog/watchdogN directories.
# shellcheck disable=SC2317
watchdog_sysfs_dirs() {
    [ -d /sys/class/watchdog ] || return 1
    for wsd_dir in /sys/class/watchdog/watchdog[0-9]*; do
        [ -d "$wsd_dir" ] || continue
        printf '%s\n' "$wsd_dir"
    done
}

# watchdog_invariant_attrs <sysfs-dir>
# Print on one line the watchdog class attributes that the watchdog core
# never changes on its own: "id=<identity> nw=<nowayout> min=<min_timeout>
# max=<max_timeout> bs=<bootstatus> opt=<options> fw=<fw_version>". The
# driver sets all but nowayout at registration. nowayout changes only when
# something writes 1 to it, and it can then not go back to 0. An attribute
# that cannot be read prints an empty value. timeout, state, timeleft and
# status are left out because they change with use: userspace owning the
# device (systemd, a watchdog daemon) may start it or retune the timeout.
# Check those with watchdog_mutable_attrs_valid instead of comparing them.
# shellcheck disable=SC2317
watchdog_invariant_attrs() {
    wia_dir="$1"
    wia_out=""
    for wia_pair in id:identity nw:nowayout min:min_timeout max:max_timeout bs:bootstatus opt:options fw:fw_version; do
        wia_value=$(kernel_attribute_value "$wia_dir/${wia_pair#*:}") || wia_value=""
        wia_out="${wia_out:+$wia_out }${wia_pair%%:*}=$wia_value"
    done
    printf '%s\n' "$wia_out"
}

# watchdog_hex_value <value>
# Return 0 when <value> is a "0x"-prefixed hexadecimal number of at most
# eight digits, the format of the watchdog options and status attributes.
# shellcheck disable=SC2317
watchdog_hex_value() {
    case "$1" in
        0x*) whv_digits="${1#0x}" ;;
        *) return 1 ;;
    esac
    case "$whv_digits" in
        ''|*[!0-9a-fA-F]*) return 1 ;;
    esac
    [ "${#whv_digits}" -le 8 ]
}

# watchdog_mutable_attrs_valid <sysfs-dir>
# Check the watchdog attributes that change with use, all of which the
# watchdog core exposes with CONFIG_WATCHDOG_SYSFS: state is active or
# inactive; timeout is a positive number within min_timeout and a non-zero
# max_timeout (max_timeout is 0 for drivers that use max_hw_heartbeat_ms,
# such as sbsa_gwdt), min_timeout and max_timeout are numbers and min_timeout
# is not above a non-zero max_timeout; status is hexadecimal; and timeleft,
# which kernels before the core computed it hid without a driver
# get_timeleft, is a number not above timeout when present. Reading status
# and timeleft takes the watchdog lock and calls into the driver.
# Sets WATCHDOG_MUTABLE_VALUES to the values checked ("timeout=<n>
# state=<s> timeleft=<n> status=<hex>") and WATCHDOG_ATTR_REASON to the
# "; "-separated violations, empty when valid.
# Returns 0 when every attribute is valid, otherwise 1.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_MUTABLE_VALUES is output for the caller.
watchdog_mutable_attrs_valid() {
    wmav_dir="$1"
    wmav_reason=""
    wmav_timeout=$(kernel_attribute_value "$wmav_dir/timeout") || wmav_timeout=""
    wmav_state=$(kernel_attribute_value "$wmav_dir/state") || wmav_state=""
    wmav_status=$(kernel_attribute_value "$wmav_dir/status") || wmav_status=""
    wmav_timeleft=""
    if [ -e "$wmav_dir/timeleft" ]; then
        wmav_timeleft=$(kernel_attribute_value "$wmav_dir/timeleft") || wmav_timeleft=""
    fi
    WATCHDOG_MUTABLE_VALUES="timeout=$wmav_timeout state=$wmav_state timeleft=$wmav_timeleft status=$wmav_status"
    case "$wmav_state" in
        active|inactive) ;;
        *) wmav_reason="state='$wmav_state' not active or inactive" ;;
    esac
    watchdog_hex_value "$wmav_status" ||
        wmav_reason="${wmav_reason:+$wmav_reason; }status='$wmav_status' missing or not hexadecimal"
    wmav_min=$(kernel_attribute_value "$wmav_dir/min_timeout") || wmav_min=""
    wmav_max=$(kernel_attribute_value "$wmav_dir/max_timeout") || wmav_max=""
    is_unsigned_number "$wmav_min" ||
        wmav_reason="${wmav_reason:+$wmav_reason; }min_timeout='$wmav_min' missing or not a number"
    is_unsigned_number "$wmav_max" ||
        wmav_reason="${wmav_reason:+$wmav_reason; }max_timeout='$wmav_max' missing or not a number"
    if is_unsigned_number "$wmav_min" && is_unsigned_number "$wmav_max" &&
       [ "$wmav_max" -gt 0 ] && [ "$wmav_min" -gt "$wmav_max" ]; then
        wmav_reason="${wmav_reason:+$wmav_reason; }min_timeout=$wmav_min above max_timeout=$wmav_max"
    fi
    if ! is_unsigned_number "$wmav_timeout" || [ "$wmav_timeout" -eq 0 ]; then
        WATCHDOG_ATTR_REASON="${wmav_reason:+$wmav_reason; }timeout='$wmav_timeout' missing or not a positive number"
        return 1
    fi
    if is_unsigned_number "$wmav_min" && [ "$wmav_timeout" -lt "$wmav_min" ]; then
        wmav_reason="${wmav_reason:+$wmav_reason; }timeout=$wmav_timeout below min_timeout=$wmav_min"
    fi
    if is_unsigned_number "$wmav_max" && [ "$wmav_max" -gt 0 ] && [ "$wmav_timeout" -gt "$wmav_max" ]; then
        wmav_reason="${wmav_reason:+$wmav_reason; }timeout=$wmav_timeout above max_timeout=$wmav_max"
    fi
    if [ -e "$wmav_dir/timeleft" ]; then
        if ! is_unsigned_number "$wmav_timeleft"; then
            wmav_reason="${wmav_reason:+$wmav_reason; }timeleft='$wmav_timeleft' not a number"
        elif [ "$wmav_timeleft" -gt "$wmav_timeout" ]; then
            wmav_reason="${wmav_reason:+$wmav_reason; }timeleft=$wmav_timeleft above timeout=$wmav_timeout"
        fi
    fi
    WATCHDOG_ATTR_REASON="$wmav_reason"
    [ -z "$WATCHDOG_ATTR_REASON" ]
}

# watchdog_sysfs_attrs_valid <sysfs-dir>
# Check the watchdog class sysfs contract of one provider without opening the
# device. A directory without identity, state and timeout means the kernel
# lacks CONFIG_WATCHDOG_SYSFS, reported with its kernel_config_state value.
# Otherwise: the watchdog_mutable_attrs_valid checks hold; identity is
# non-empty; nowayout is 0 or 1; fw_version is a number; options is
# hexadecimal and has WDIOF_KEEPALIVEPING (0x8000) and WDIOF_MAGICCLOSE
# (0x0100); bootstatus is a number whose bits are all in options; and
# pretimeout is present exactly when options has WDIOF_PRETIMEOUT (0x0200)
# or the kernel has CONFIG_WATCHDOG_HRTIMER_PRETIMEOUT (watchdog_have_pretimeout),
# with a value of 0 (disabled) or below timeout. Presence without the option
# bit is not judged when the kernel config cannot be read.
# Sets WATCHDOG_MUTABLE_VALUES and WATCHDOG_ATTR_REASON like that helper.
# Returns 0 when every attribute is valid, otherwise 1.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_MUTABLE_VALUES is output for the caller.
watchdog_sysfs_attrs_valid() {
    wsav_dir="$1"
    if [ ! -e "$wsav_dir/identity" ] && [ ! -e "$wsav_dir/state" ] && [ ! -e "$wsav_dir/timeout" ]; then
        wsav_cfg=$(kernel_config_state CONFIG_WATCHDOG_SYSFS 2>/dev/null) || wsav_cfg="unset or kernel config unreadable"
        WATCHDOG_MUTABLE_VALUES=""
        if [ "$wsav_cfg" = y ]; then
            WATCHDOG_ATTR_REASON="no watchdog class attributes in $wsav_dir although CONFIG_WATCHDOG_SYSFS=y"
        else
            WATCHDOG_ATTR_REASON="no watchdog class attributes in $wsav_dir: CONFIG_WATCHDOG_SYSFS not enabled (CONFIG_WATCHDOG_SYSFS=$wsav_cfg)"
        fi
        return 1
    fi
    watchdog_mutable_attrs_valid "$wsav_dir"
    wsav_reason="$WATCHDOG_ATTR_REASON"
    wsav_identity=$(kernel_attribute_value "$wsav_dir/identity") || wsav_identity=""
    wsav_nowayout=$(kernel_attribute_value "$wsav_dir/nowayout") || wsav_nowayout=""
    wsav_bootstatus=$(kernel_attribute_value "$wsav_dir/bootstatus") || wsav_bootstatus=""
    wsav_options=$(kernel_attribute_value "$wsav_dir/options") || wsav_options=""
    wsav_fw=$(kernel_attribute_value "$wsav_dir/fw_version") || wsav_fw=""
    [ -n "$wsav_identity" ] || wsav_reason="${wsav_reason:+$wsav_reason; }identity empty or unreadable"
    case "$wsav_nowayout" in
        0|1) ;;
        *) wsav_reason="${wsav_reason:+$wsav_reason; }nowayout='$wsav_nowayout' not 0 or 1" ;;
    esac
    is_signed_number "$wsav_fw" ||
        wsav_reason="${wsav_reason:+$wsav_reason; }fw_version='$wsav_fw' missing or not a number"
    is_unsigned_number "$wsav_bootstatus" ||
        wsav_reason="${wsav_reason:+$wsav_reason; }bootstatus='$wsav_bootstatus' missing or not a non-negative number"
    wsav_opt=""
    if watchdog_hex_value "$wsav_options"; then
        wsav_opt=$((wsav_options))
        [ $((wsav_opt & 0x8000)) -ne 0 ] ||
            wsav_reason="${wsav_reason:+$wsav_reason; }options=$wsav_options lacks WDIOF_KEEPALIVEPING (0x8000)"
        [ $((wsav_opt & 0x0100)) -ne 0 ] ||
            wsav_reason="${wsav_reason:+$wsav_reason; }options=$wsav_options lacks WDIOF_MAGICCLOSE (0x0100)"
        if is_unsigned_number "$wsav_bootstatus" && [ "${#wsav_bootstatus}" -le 9 ] &&
           [ $((wsav_bootstatus & ~wsav_opt)) -ne 0 ]; then
            wsav_reason="${wsav_reason:+$wsav_reason; }bootstatus=$wsav_bootstatus has bits $(printf '0x%x' $((wsav_bootstatus & ~wsav_opt))) that options=$wsav_options does not declare"
        fi
    else
        wsav_reason="${wsav_reason:+$wsav_reason; }options='$wsav_options' missing or not hexadecimal"
    fi
    wsav_pt_want=""
    if [ -n "$wsav_opt" ] && [ $((wsav_opt & 0x0200)) -ne 0 ]; then
        wsav_pt_want=present
    elif wsav_hr=$(kernel_config_state CONFIG_WATCHDOG_HRTIMER_PRETIMEOUT 2>/dev/null); then
        case "$wsav_hr" in
            y) wsav_pt_want=present ;;
            *) [ -n "$wsav_opt" ] && wsav_pt_want=absent ;;
        esac
    elif [ -n "$wsav_opt" ] && kernel_config_source >/dev/null 2>&1; then
        # A readable config without the option means it is not set.
        wsav_pt_want=absent
    fi
    if [ -e "$wsav_dir/pretimeout" ]; then
        [ "$wsav_pt_want" = absent ] &&
            wsav_reason="${wsav_reason:+$wsav_reason; }pretimeout present although options=$wsav_options lacks WDIOF_PRETIMEOUT and CONFIG_WATCHDOG_HRTIMER_PRETIMEOUT is not set"
        wsav_pt=$(kernel_attribute_value "$wsav_dir/pretimeout") || wsav_pt=""
        wsav_to=$(kernel_attribute_value "$wsav_dir/timeout") || wsav_to=""
        if ! is_unsigned_number "$wsav_pt"; then
            wsav_reason="${wsav_reason:+$wsav_reason; }pretimeout='$wsav_pt' not a number"
        elif [ "$wsav_pt" -gt 0 ] && is_unsigned_number "$wsav_to" && [ "$wsav_pt" -ge "$wsav_to" ]; then
            wsav_reason="${wsav_reason:+$wsav_reason; }pretimeout=$wsav_pt not below timeout=$wsav_to"
        fi
    elif [ "$wsav_pt_want" = present ]; then
        wsav_reason="${wsav_reason:+$wsav_reason; }pretimeout missing although the watchdog supports a pretimeout (options=$wsav_options)"
    fi
    WATCHDOG_ATTR_REASON="$wsav_reason"
    [ -z "$WATCHDOG_ATTR_REASON" ]
}

# watchdog_dt_provider_nodes
# Print one line per enabled device-tree node that a watchdog driver binds:
# "<node> compatible='<list>' device=<platform-device|none>
# driver=<name|unbound>". The compatibles are those of qcom-wdt
# (qcom,kpss-wdt, qcom,kpss-timer, qcom,scss-timer and
# qcom,apss-wdt-ipq5332/ipq5424/ipq9574) and sbsa_gwdt (arm,sbsa-gwdt).
# dt_node_enabled leaves out disabled nodes and those with status "reserved",
# which the hypervisor owns. Gunyah then offers its watchdog through
# qcom_scm as the gunyah-wdt platform device, without a DT node.
# Returns 1 when no such node is enabled.
# shellcheck disable=SC2317
watchdog_dt_provider_nodes() {
    wdpn_nodes=$(dt_list_compatible_nodes '(^| )(qcom,kpss-wdt|qcom,kpss-timer|qcom,scss-timer|qcom,apss-wdt-ipq(5332|5424|9574)|arm,sbsa-gwdt)( |$)' regex 2>/dev/null | sort -u)
    [ -n "$wdpn_nodes" ] || return 1
    for wdpn_node in $wdpn_nodes; do
        wdpn_compat=$(dt_property_text "$wdpn_node" compatible 2>/dev/null || true)
        wdpn_dev=$(find_platform_device_for_dt_node "$wdpn_node" 2>/dev/null) || wdpn_dev=""
        wdpn_drv=unbound
        if [ -n "$wdpn_dev" ]; then
            wdpn_drv=$(platform_device_driver_name "$wdpn_dev" 2>/dev/null) || wdpn_drv=unbound
        fi
        printf "%s compatible='%s' device=%s driver=%s\n" "$wdpn_node" "$wdpn_compat" "${wdpn_dev:-none}" "$wdpn_drv"
    done
}

# watchdog_dt_node_driver <provider-line>
# Print "<module> <config-symbol>" of the driver that binds the node of a
# watchdog_dt_provider_nodes line: sbsa_gwdt (CONFIG_ARM_SBSA_WATCHDOG) for
# arm,sbsa-gwdt, otherwise qcom_wdt (CONFIG_QCOM_WDT).
# shellcheck disable=SC2317
watchdog_dt_node_driver() {
    case "$1" in
        *"compatible='"*"arm,sbsa-gwdt"*) printf '%s\n' "sbsa_gwdt CONFIG_ARM_SBSA_WATCHDOG" ;;
        *) printf '%s\n' "qcom_wdt CONFIG_QCOM_WDT" ;;
    esac
}

# watchdog_finish_unregistered <output-dir>
# Finish a watchdog test that found no /sys/class/watchdog entry. SKIP when
# there is no runtime device tree (dt_runtime_root), because watchdog
# presence cannot be derived, and when the device tree enables no watchdog
# node (watchdog_dt_provider_nodes): no watchdog is described and the
# hypervisor offers none. Otherwise FAIL, naming each enabled node with its
# compatibles and driver binding and, per driver, the reason it registered no
# watchdog: from kernel_config_state and kernel_module_ensure_loaded the
# configuration disables it, the image has no module for it or modprobe
# failed; it was not autoloaded, when loading it now registers a watchdog
# (watchdog_sysfs_dirs is checked again); or the driver is built in or
# loaded and its probe failed, with the kernel_log_probe_error message. A
# module loaded here stays loaded: qcom_wdt and sbsa_gwdt only keep a
# watchdog running that firmware already started, they never start one.
# The module origin (kernel_module_runtime_origin) is logged.
# shellcheck disable=SC2317
watchdog_finish_unregistered() {
    wfu_out="$1"
    if ! wfu_root=$(dt_runtime_root); then
        test_result_finish SKIP "No watchdog registered under /sys/class/watchdog and no runtime device tree; watchdog presence cannot be derived"
    fi
    if ! wfu_nodes=$(watchdog_dt_provider_nodes); then
        test_result_finish SKIP "No watchdog registered under /sys/class/watchdog, and the device tree at $wfu_root enables no qcom,kpss-wdt, qcom,kpss-timer, qcom,scss-timer, qcom,apss-wdt-ipq* or arm,sbsa-gwdt node (hypervisor-reserved nodes are excluded)"
    fi
    wfu_mark=$(kernel_log_mark 2>/dev/null || printf '0\n')
    wfu_drivers=""
    wfu_devices=""
    # One "<module>:<config-symbol>" word per driver, from watchdog_dt_node_driver.
    while IFS= read -r wfu_line; do
        log_info "Enabled DT watchdog node: $wfu_line"
        wfu_drv=$(watchdog_dt_node_driver "$wfu_line" | tr ' ' ':')
        case " $wfu_drivers " in
            *" $wfu_drv "*) ;;
            *) wfu_drivers="${wfu_drivers:+$wfu_drivers }$wfu_drv" ;;
        esac
        wfu_dev=${wfu_line#* device=}
        wfu_dev=${wfu_dev%% *}
        [ "$wfu_dev" = none ] || wfu_devices="${wfu_devices:+$wfu_devices|}${wfu_dev##*/}"
    done <<EOF
$wfu_nodes
EOF
    wfu_reasons=""
    for wfu_drv in $wfu_drivers; do
        wfu_mod=${wfu_drv%%:*}
        wfu_sym=${wfu_drv#*:}
        # The driver logs as qcom_wdt or sbsa-gwdt: match - and _ alike.
        wfu_re=$(printf '%s\n' "$wfu_mod" | sed 's/[-_]/[-_]/g')
        wfu_cfg=$(kernel_config_state "$wfu_sym" 2>/dev/null) || wfu_cfg=unknown
        if ! wfu_origin=$(kernel_module_runtime_origin "$wfu_mod" 2>/dev/null); then
            wfu_origin=unknown
            [ "$wfu_cfg" != y ] || wfu_origin=builtin
        fi
        log_info "Watchdog driver $wfu_mod: $wfu_sym=$wfu_cfg origin=$wfu_origin"
        # Returns 2 for a disabled driver or a missing module, 1 for a
        # modprobe failure, with the reason in KERNEL_MODULE_REASON.
        if ! kernel_module_ensure_loaded "$wfu_mod" "$wfu_cfg" "$wfu_out/modprobe-$wfu_mod.log"; then
            wfu_reasons="${wfu_reasons:+$wfu_reasons; }$wfu_mod: $KERNEL_MODULE_REASON ($wfu_sym=$wfu_cfg)"
            continue
        fi
        if [ "$KERNEL_MODULE_LOADED" -eq 1 ]; then
            sleep 1
            wfu_now=$(watchdog_sysfs_dirs | tr '\n' ' ')
            if [ -n "$wfu_now" ]; then
                log_info "Loading $wfu_mod registered: $wfu_now"
                wfu_reasons="${wfu_reasons:+$wfu_reasons; }$wfu_mod not autoloaded: it was not loaded at boot, loading it now registered ${wfu_now% } ($wfu_sym=$wfu_cfg)"
                continue
            fi
            wfu_state="loaded now ($wfu_sym=$wfu_cfg)"
        else
            wfu_state="$wfu_origin ($wfu_sym=$wfu_cfg)"
        fi
        if wfu_msg=$(kernel_log_probe_error "$wfu_mark" "$wfu_re${wfu_devices:+|$wfu_devices}" "$wfu_out"); then
            wfu_reasons="${wfu_reasons:+$wfu_reasons; }$wfu_mod $wfu_state did not register a watchdog, probe error: $wfu_msg"
        else
            wfu_reasons="${wfu_reasons:+$wfu_reasons; }$wfu_mod $wfu_state did not register a watchdog and logged no probe error"
        fi
    done
    test_result_finish FAIL "No watchdog registered under /sys/class/watchdog although the device tree enables $(printf '%s\n' "$wfu_nodes" | tr '\n' ';' | sed 's/;$//'): $wfu_reasons"
}

# watchdog_timeleft_sample <sysfs-dir> <seconds> <output>
# Read timeleft and state of one watchdog once per second, <seconds> + 1
# times, writing "<second> <timeleft> <state>" lines to <output>. Prints
# "samples=<n> min=<n> max=<n> rises=<n> zeros=<n> unreadable=<n>": rises
# counts samples above the one before, which a ping causes, and zeros the
# samples at 0. Returns 1 when timeleft is absent or <output> cannot be
# written.
# shellcheck disable=SC2317
watchdog_timeleft_sample() {
    [ -e "$1/timeleft" ] || return 1
    : >"$3" || return 1
    wts_i=0
    while [ "$wts_i" -le "$2" ]; do
        [ "$wts_i" -eq 0 ] || sleep 1
        wts_tl=$(kernel_attribute_value "$1/timeleft") || wts_tl=""
        wts_st=$(kernel_attribute_value "$1/state") || wts_st=""
        printf '%s %s %s\n' "$wts_i" "${wts_tl:-unreadable}" "${wts_st:-unreadable}" >>"$3"
        wts_i=$((wts_i + 1))
    done
    awk '
        $2 !~ /^[0-9]+$/ { bad++; next }
        {
            n++
            v = $2 + 0
            if (n == 1 || v < mn) mn = v
            if (n == 1 || v > mx) mx = v
            if (n > 1 && v > prev) rises++
            if (v == 0) zeros++
            prev = v
        }
        END { printf "samples=%d min=%d max=%d rises=%d zeros=%d unreadable=%d\n", n, mn, mx, rises, zeros, bad }
    ' "$3"
}

# watchdog_timeleft_kept_alive <summary>
# Judge a watchdog_timeleft_sample summary of an active watchdog over at
# least two ping intervals: return 0 when every sample was readable, none
# was 0 and timeleft rose at least once, which a ping causes. Otherwise 1.
# shellcheck disable=SC2317
watchdog_timeleft_kept_alive() {
    printf '%s\n' "$1" | awk '
        {
            for (f = 1; f <= NF; f++) if (split($f, kv, "=") == 2) v[kv[1]] = kv[2]
        }
        END {
            ok = (v["samples"] + 0 > 1 && v["unreadable"] == "0" && v["zeros"] == "0" && v["rises"] + 0 > 0)
            exit !ok
        }'
}

# watchdog_dev_open <char-device> <error-file>
# Open a watchdog character device for writing on file descriptor 3. The
# open starts (arms) the watchdog: keep it fed with watchdog_dev_ping and
# always end with watchdog_dev_magic_close, also from signal and exit traps.
# "command exec" keeps a non-interactive shell alive when the open fails.
# Commands started while it is open inherit descriptor 3; the watchdog is
# released when the last copy closes. Returns 0 when open, otherwise 1 with
# the errno text in <error-file>, such as "Device or resource busy" (glibc)
# or "Resource busy" (musl) while another process (systemd
# RuntimeWatchdogSec) holds the device.
# shellcheck disable=SC2317
watchdog_dev_open() {
    if [ "${WATCHDOG_DEV_OPEN:-0}" = 1 ]; then
        printf 'descriptor 3 already holds an open watchdog\n' >"$2"
        return 1
    fi
    if [ ! -c "$1" ]; then
        printf '%s is not a character device\n' "$1" >"$2"
        return 1
    fi
    if { command exec 3>"$1"; } 2>"$2"; then
        WATCHDOG_DEV_OPEN=1
        : >"$2"
        return 0
    fi
    wdo_err=$(sed '$!d; s/.*: //' "$2")
    printf '%s\n' "${wdo_err:-open failed}" >"$2"
    return 1
}

# watchdog_dev_ping
# Send one keepalive to the watchdog open on descriptor 3. Any write pings
# (watchdog_write), and a byte other than V withdraws an earlier magic
# character. Returns 1 when no watchdog is open, else the write status.
# shellcheck disable=SC2317
watchdog_dev_ping() {
    [ "${WATCHDOG_DEV_OPEN:-0}" = 1 ] || return 1
    printf '.' >&3
}

# watchdog_dev_magic_close
# Write the magic character V to the watchdog open on descriptor 3 and close
# it, so that watchdog_release stops a watchdog whose options have
# WDIOF_MAGICCLOSE unless nowayout is set. Does nothing when no watchdog is
# open, so signal and exit traps can always call it. Returns the status of
# the V write.
# shellcheck disable=SC2317
watchdog_dev_magic_close() {
    [ "${WATCHDOG_DEV_OPEN:-0}" = 1 ] || return 0
    printf 'V' >&3 2>/dev/null
    wdmc_rc=$?
    exec 3>&-
    WATCHDOG_DEV_OPEN=0
    return "$wdmc_rc"
}

# watchdog_keepalive_preflight <sysfs-dir> <interval>
# Decide whether a watchdog may be armed and fed every <interval> seconds.
# Sets WATCHDOG_NODE (watchdog_provider_node), WATCHDOG_TIMEOUT,
# WATCHDOG_PRETIMEOUT (0 without the attribute) and WATCHDOG_STAGE, the
# seconds from a keepalive to the first expiry stage: timeout - pretimeout,
# because qcom-wdt barks pretimeout seconds before the bite and the default
# pretimeout governor panics. Returns 0 when it may be armed; 1 when it is
# broken (no character device, or watchdog_sysfs_attrs_valid fails); 2 when
# arming it is unsafe: nowayout=1, so the magic close cannot stop it, or a
# stage shorter than three keepalive intervals. WATCHDOG_PREFLIGHT_REASON
# says why for 1 and 2.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_* values are output for the caller.
watchdog_keepalive_preflight() {
    wkp_name="${1##*/}"
    WATCHDOG_PREFLIGHT_REASON=""
    WATCHDOG_PRETIMEOUT=0
    if ! WATCHDOG_NODE=$(watchdog_provider_node "$1"); then
        WATCHDOG_PREFLIGHT_REASON="no character device /dev/$wkp_name for the registered watchdog, or its identity is unreadable"
        return 1
    fi
    if ! watchdog_sysfs_attrs_valid "$1"; then
        WATCHDOG_PREFLIGHT_REASON="sysfs attributes invalid: $WATCHDOG_ATTR_REASON"
        return 1
    fi
    WATCHDOG_TIMEOUT=$(kernel_attribute_value "$1/timeout")
    if [ -e "$1/pretimeout" ]; then
        WATCHDOG_PRETIMEOUT=$(kernel_attribute_value "$1/pretimeout")
    fi
    WATCHDOG_STAGE=$((WATCHDOG_TIMEOUT - WATCHDOG_PRETIMEOUT))
    if [ "$(kernel_attribute_value "$1/nowayout")" = 1 ]; then
        WATCHDOG_PREFLIGHT_REASON="nowayout=1, a magic close cannot stop it once armed"
        return 2
    fi
    if [ $(($2 * 3)) -gt "$WATCHDOG_STAGE" ]; then
        WATCHDOG_PREFLIGHT_REASON="timeout=$WATCHDOG_TIMEOUT - pretimeout=$WATCHDOG_PRETIMEOUT leaves ${WATCHDOG_STAGE}s to the first expiry stage, shorter than three keepalive intervals of ${2}s"
        return 2
    fi
    return 0
}

# watchdog_dev_keepalive <sysfs-dir> <pings> <interval>
# Feed the watchdog open on descriptor 3 (watchdog_dev_open) <pings> times,
# every <interval> seconds, logging timeleft before and after each
# keepalive and the state. Each keepalive must leave the state active and,
# when the timeleft attribute exists, find timeleft readable and above 0,
# then raise it to at most timeout. Sets WATCHDOG_KEEPALIVE_DONE to the
# keepalives sent, WATCHDOG_KEEPALIVE_MIN to the lowest timeleft read
# before a keepalive (empty without timeleft) and WATCHDOG_KEEPALIVE_REASON
# on failure. Returns 0 when every keepalive passed, else 1 at the first
# failure; the caller still sends the magic close.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_KEEPALIVE_* values are output for the caller.
watchdog_dev_keepalive() {
    wdk_name="${1##*/}"
    wdk_timeout=$(kernel_attribute_value "$1/timeout") || wdk_timeout=""
    WATCHDOG_KEEPALIVE_DONE=0
    WATCHDOG_KEEPALIVE_MIN=""
    WATCHDOG_KEEPALIVE_REASON=""
    wdk_p=1
    while [ "$wdk_p" -le "$2" ]; do
        sleep "$3"
        wdk_before=$(kernel_attribute_value "$1/timeleft" 2>/dev/null) || wdk_before=""
        if ! watchdog_dev_ping; then
            WATCHDOG_KEEPALIVE_REASON="keepalive write $wdk_p failed"
            return 1
        fi
        WATCHDOG_KEEPALIVE_DONE=$wdk_p
        wdk_after=$(kernel_attribute_value "$1/timeleft" 2>/dev/null) || wdk_after=""
        wdk_state=$(kernel_attribute_value "$1/state") || wdk_state=""
        log_info "$wdk_name ping $wdk_p: timeleft before=$wdk_before after=$wdk_after state=$wdk_state"
        if [ "$wdk_state" != active ]; then
            WATCHDOG_KEEPALIVE_REASON="state='$wdk_state' after keepalive $wdk_p, expected active"
            return 1
        fi
        if [ -e "$1/timeleft" ]; then
            if ! is_unsigned_number "$wdk_before" || ! is_unsigned_number "$wdk_after"; then
                WATCHDOG_KEEPALIVE_REASON="timeleft unreadable around keepalive $wdk_p: before='$wdk_before' after='$wdk_after'"
                return 1
            fi
            if [ -z "$WATCHDOG_KEEPALIVE_MIN" ] || [ "$wdk_before" -lt "$WATCHDOG_KEEPALIVE_MIN" ]; then
                WATCHDOG_KEEPALIVE_MIN=$wdk_before
            fi
            if [ "$wdk_before" -eq 0 ] || [ "$wdk_after" -le "$wdk_before" ] ||
               { is_unsigned_number "$wdk_timeout" && [ "$wdk_after" -gt "$wdk_timeout" ]; }; then
                WATCHDOG_KEEPALIVE_REASON="keepalive $wdk_p: timeleft before=$wdk_before after=$wdk_after with timeout=$wdk_timeout, expected above 0 before, a rise after, and at most the timeout"
                return 1
            fi
        fi
        wdk_p=$((wdk_p + 1))
    done
    return 0
}

# watchdog_dev_holders <watchdog-name> <char-device>
# Print the device_node_holders of a watchdog character device. For
# watchdog0 the legacy /dev/watchdog node, which the watchdog core creates
# for the first watchdog only, is included, so a holder of /dev/watchdog is
# not attributed to another watchdog. Returns 1 when no holder is found.
# shellcheck disable=SC2317
watchdog_dev_holders() {
    if [ "$1" = watchdog0 ]; then
        device_node_holders "$2" /dev/watchdog
    else
        device_node_holders "$2"
    fi
}

# watchdog_systemd_release <sysfs-dir> <char-device> <evidence-prefix>
# Hand PID 1's hold on a watchdog to the caller, for a test that must open
# the device itself. Applies only when the sole holder (watchdog_dev_holders)
# is 1(systemd), its RuntimeWatchdogSec runtime watchdog, and nowayout is 0:
# with nowayout=1 the close would leave the watchdog running and unfed.
# Saves the manager property RuntimeWatchdogUSec, logs "systemctl show -p
# RuntimeWatchdogUSec" and sets the property to 0, so that systemd disarms
# the watchdog (WDIOS_DISABLECARD and the magic close) and closes it, then
# waits up to 10 s for no holder. Register watchdog_systemd_restore in the
# cleanup (TEST_RESULT_CLEANUP) and EXIT trap first: WATCHDOG_SYSTEMD_RELEASED
# is 1 from just before the set until the restore. Sets
# WATCHDOG_SYSTEMD_REASON, and WATCHDOG_SYSTEMD_SAVED, _DIR, _NODE and
# _EVIDENCE for the restore. Returns 0 when released; 2 when the hand-off
# does not apply and nothing changed: other or invisible holders,
# nowayout=1, RuntimeWatchdogUSec unknown, not a count or 0, neither
# busctl nor dbus-send, or a set the manager refused that reads back
# unchanged (not writable); 1 when the hand-off was attempted and failed:
# a bus call without an answer (connect error, timeout) or another bus
# error, with the tool output in the reason, the property changed but the
# device stayed held, or timeout or pretimeout changed, so the keepalive
# cadence the caller checked no longer applies. Restore after 1; it does
# nothing when the property is known to be unchanged.
# shellcheck disable=SC2317,SC2034 # The WATCHDOG_SYSTEMD_* values are output for the caller.
watchdog_systemd_release() {
    wsr_name="${1##*/}"
    WATCHDOG_SYSTEMD_REASON=""
    wsr_holders=$(watchdog_dev_holders "$wsr_name" "$2" 2>/dev/null) || wsr_holders=""
    if [ "$wsr_holders" != "1(systemd)" ]; then
        WATCHDOG_SYSTEMD_REASON="the holder is not PID 1 systemd alone (holders: ${wsr_holders:-not visible}), so RuntimeWatchdogUSec cannot release it"
        return 2
    fi
    wsr_nowayout=$(kernel_attribute_value "$1/nowayout" 2>/dev/null) || wsr_nowayout=""
    if [ "$wsr_nowayout" != 0 ]; then
        WATCHDOG_SYSTEMD_REASON="nowayout=${wsr_nowayout:-unreadable}: once systemd closes it the watchdog keeps running with nobody feeding it"
        return 2
    fi
    systemd_manager_property_get RuntimeWatchdogUSec
    case $? in
        0) ;;
        2)
            WATCHDOG_SYSTEMD_REASON="RuntimeWatchdogUSec cannot be set: neither busctl nor dbus-send is installed, and systemctl has no verb for manager properties"
            return 2
            ;;
        3)
            WATCHDOG_SYSTEMD_REASON="this systemd has no manager property RuntimeWatchdogUSec: $SYSTEMD_BUS_ERROR"
            return 2
            ;;
        *)
            WATCHDOG_SYSTEMD_REASON="reading RuntimeWatchdogUSec over the system bus failed: $SYSTEMD_BUS_ERROR"
            return 1
            ;;
    esac
    wsr_saved=$SYSTEMD_PROPERTY_VALUE
    case "$wsr_saved" in
        0)
            WATCHDOG_SYSTEMD_REASON="RuntimeWatchdogUSec is already 0, so the PID 1 hold is not its runtime watchdog"
            return 2
            ;;
        *[!0-9]*)
            WATCHDOG_SYSTEMD_REASON="RuntimeWatchdogUSec='$wsr_saved' is not a microsecond count"
            return 2
            ;;
    esac
    wsr_show="systemctl unavailable"
    if command -v systemctl >/dev/null 2>&1; then
        wsr_show=$(systemctl show -p RuntimeWatchdogUSec 2>&1 | tr '\n' ' ' | sed 's/ *$//')
    fi
    wsr_timeout=$(kernel_attribute_value "$1/timeout" 2>/dev/null) || wsr_timeout=""
    wsr_pre=$(kernel_attribute_value "$1/pretimeout" 2>/dev/null) || wsr_pre=""
    WATCHDOG_SYSTEMD_SAVED=$wsr_saved
    WATCHDOG_SYSTEMD_DIR=$1
    WATCHDOG_SYSTEMD_NODE=$2
    WATCHDOG_SYSTEMD_EVIDENCE=$3
    log_info "$wsr_name: held by 1(systemd) with RuntimeWatchdogUSec=$wsr_saved ($wsr_show), timeout=$wsr_timeout pretimeout=${wsr_pre:-none}; setting it to 0 through $SYSTEMD_BUS_TOOL so that systemd disarms and closes $2"
    WATCHDOG_SYSTEMD_RELEASED=1
    systemd_manager_property_set RuntimeWatchdogUSec t 0
    wsr_rc=$?
    if [ "$wsr_rc" -ne 0 ]; then
        wsr_err=$SYSTEMD_BUS_ERROR
        wsr_back="unreadable"
        if systemd_manager_property_get RuntimeWatchdogUSec; then
            wsr_back=$SYSTEMD_PROPERTY_VALUE
        fi
        # A read-back equal to the saved value proves nothing changed, so
        # there is nothing to restore.
        [ "$wsr_back" != "$wsr_saved" ] || WATCHDOG_SYSTEMD_RELEASED=0
        if [ "$wsr_rc" -eq 3 ] && [ "$wsr_back" = "$wsr_saved" ]; then
            WATCHDOG_SYSTEMD_REASON="RuntimeWatchdogUSec is not writable: $wsr_err"
            return 2
        fi
        WATCHDOG_SYSTEMD_REASON="setting RuntimeWatchdogUSec=0 over the system bus failed, the value read back is '$wsr_back': $wsr_err"
        return 1
    fi
    wsr_i=0
    while wsr_now=$(watchdog_dev_holders "$wsr_name" "$2" 2>/dev/null); do
        if [ "$wsr_i" -ge 10 ]; then
            WATCHDOG_SYSTEMD_REASON="systemd accepted RuntimeWatchdogUSec=0 but $2 is still held after ${wsr_i}s (holders: $wsr_now)"
            return 1
        fi
        sleep 1
        wsr_i=$((wsr_i + 1))
    done
    wsr_timeout2=$(kernel_attribute_value "$1/timeout" 2>/dev/null) || wsr_timeout2=""
    wsr_pre2=$(kernel_attribute_value "$1/pretimeout" 2>/dev/null) || wsr_pre2=""
    wsr_state=$(kernel_attribute_value "$1/state" 2>/dev/null) || wsr_state=""
    if [ "$wsr_timeout2" != "$wsr_timeout" ] || [ "$wsr_pre2" != "$wsr_pre" ]; then
        WATCHDOG_SYSTEMD_REASON="timeout/pretimeout changed from $wsr_timeout/${wsr_pre:-none} to $wsr_timeout2/${wsr_pre2:-none} when systemd released $2, so the keepalive cadence checked before no longer applies"
        return 1
    fi
    WATCHDOG_SYSTEMD_REASON="systemd released $2 within ${wsr_i}s (RuntimeWatchdogUSec $wsr_saved -> 0, state=$wsr_state timeout=$wsr_timeout2)"
    log_info "$wsr_name: $WATCHDOG_SYSTEMD_REASON"
    return 0
}

# watchdog_systemd_restore
# Hand a watchdog released by watchdog_systemd_release back to systemd. Does
# nothing and returns 0 unless WATCHDOG_SYSTEMD_RELEASED=1, so cleanup and
# EXIT traps can always call it. Close the test's own descriptor first
# (watchdog_dev_magic_close), else systemd cannot reopen the device. Sets
# RuntimeWatchdogUSec to USEC_INFINITY, which drops the runtime override and
# returns to the configured value, and sets the saved value itself when the
# read-back differs. Clears WATCHDOG_SYSTEMD_RELEASED after that attempt.
# Then requires, within timeout/2 + 5 s and at least 10 s (systemd
# rate-limits reopening), PID 1 alone holding the device and state active,
# and, when the timeleft attribute exists, watchdog_timeleft_kept_alive over
# timeout/2 + 3 s sampled to <evidence>-systemd-timeleft.txt, since systemd
# pings every quarter to half of timeout - pretimeout. Sets
# WATCHDOG_SYSTEMD_REASON. Returns 0 when systemd holds and feeds it again.
# Otherwise records FAIL with the manual recovery command, because the
# system watchdog may stay disarmed, and returns 1.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_SYSTEMD_REASON is output for the caller.
watchdog_systemd_restore() {
    [ "${WATCHDOG_SYSTEMD_RELEASED:-0}" = 1 ] || return 0
    wsrs_dir=$WATCHDOG_SYSTEMD_DIR
    wsrs_node=$WATCHDOG_SYSTEMD_NODE
    wsrs_name="${wsrs_dir##*/}"
    wsrs_saved=$WATCHDOG_SYSTEMD_SAVED
    wsrs_err=""
    if systemd_manager_property_set RuntimeWatchdogUSec t 18446744073709551615 &&
       systemd_manager_property_get RuntimeWatchdogUSec &&
       [ "$SYSTEMD_PROPERTY_VALUE" = "$wsrs_saved" ]; then
        wsrs_how="the configured RuntimeWatchdogUSec=$wsrs_saved (runtime override dropped)"
    elif systemd_manager_property_set RuntimeWatchdogUSec t "$wsrs_saved"; then
        wsrs_how="RuntimeWatchdogUSec=$wsrs_saved set as a runtime override"
    else
        wsrs_err="setting RuntimeWatchdogUSec back to $wsrs_saved failed: $SYSTEMD_BUS_ERROR"
    fi
    WATCHDOG_SYSTEMD_RELEASED=0
    wsrs_timeout=$(kernel_attribute_value "$wsrs_dir/timeout" 2>/dev/null) || wsrs_timeout=""
    is_unsigned_number "$wsrs_timeout" || wsrs_timeout=0
    wsrs_wait=$((wsrs_timeout / 2 + 5))
    [ "$wsrs_wait" -ge 10 ] || wsrs_wait=10
    wsrs_holders=""
    wsrs_i=0
    while [ -z "$wsrs_err" ]; do
        wsrs_holders=$(watchdog_dev_holders "$wsrs_name" "$wsrs_node" 2>/dev/null) || wsrs_holders=""
        [ "$wsrs_holders" != "1(systemd)" ] || break
        if [ "$wsrs_i" -ge "$wsrs_wait" ]; then
            wsrs_err="PID 1 systemd did not hold $wsrs_node alone within ${wsrs_wait}s after $wsrs_how (holders: ${wsrs_holders:-none})"
            break
        fi
        sleep 1
        wsrs_i=$((wsrs_i + 1))
    done
    if [ -z "$wsrs_err" ]; then
        wsrs_state=$(kernel_attribute_value "$wsrs_dir/state" 2>/dev/null) || wsrs_state=""
        [ "$wsrs_state" = active ] ||
            wsrs_err="systemd holds $wsrs_node again but state='$wsrs_state', expected active"
    fi
    wsrs_fed="timeleft not reported, the systemd keepalive is not sampled"
    if [ -z "$wsrs_err" ] && [ -e "$wsrs_dir/timeleft" ]; then
        wsrs_win=$((wsrs_timeout / 2 + 3))
        wsrs_sum=$(watchdog_timeleft_sample "$wsrs_dir" "$wsrs_win" "$WATCHDOG_SYSTEMD_EVIDENCE-systemd-timeleft.txt") || wsrs_sum=""
        log_info "$wsrs_name systemd keepalive timeleft second:value: $(awk '{ printf "%s%s:%s", sep, $1, $2; sep = " " }' "$WATCHDOG_SYSTEMD_EVIDENCE-systemd-timeleft.txt" 2>/dev/null)"
        if watchdog_timeleft_kept_alive "$wsrs_sum"; then
            wsrs_fed="timeleft kept alive over ${wsrs_win}s: $wsrs_sum"
        else
            wsrs_err="systemd holds $wsrs_node again but did not keep it fed over ${wsrs_win}s: ${wsrs_sum:-timeleft unreadable}, see $WATCHDOG_SYSTEMD_EVIDENCE-systemd-timeleft.txt"
        fi
    fi
    if [ -n "$wsrs_err" ]; then
        WATCHDOG_SYSTEMD_REASON=$wsrs_err
        test_result_record FAIL "SAFETY: $wsrs_name was not handed back to systemd: $wsrs_err. The system watchdog may stay disarmed until reboot: run 'busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t $wsrs_saved' or reboot the board"
        return 1
    fi
    WATCHDOG_SYSTEMD_REASON="systemd holds $wsrs_node again within ${wsrs_i}s with $wsrs_how, state active, $wsrs_fed"
    log_info "$wsrs_name: $WATCHDOG_SYSTEMD_REASON"
    return 0
}

# watchdog_dev_acquire <sysfs-dir> <char-device> <evidence-prefix> <release-systemd 0|1>
# Open a watchdog on descriptor 3 (watchdog_dev_open), with the open error
# in <evidence-prefix>-open.err. When it is busy and <release-systemd> is 1,
# hand PID 1's hold over with watchdog_systemd_release and open it again.
# The caller ends with watchdog_dev_magic_close, then
# watchdog_systemd_restore, and has watchdog_dev_cleanup in its cleanup and
# EXIT trap. Sets WATCHDOG_ACQUIRE_REASON. Returns 0 when open
# (WATCHDOG_SYSTEMD_RELEASED=1 after a hand-off); 2 when another process
# holds it and the hand-off was not requested or does not apply, the reason
# says which; 1 when the open failed otherwise or the hand-off failed, after
# handing the device back to systemd.
# shellcheck disable=SC2317,SC2034 # WATCHDOG_ACQUIRE_REASON is output for the caller.
watchdog_dev_acquire() {
    WATCHDOG_ACQUIRE_REASON=""
    watchdog_dev_open "$2" "$3-open.err" && return 0
    wda_err=$(cat "$3-open.err" 2>/dev/null) || wda_err=""
    case "$wda_err" in
        *[Bb]usy*) ;;
        *)
            WATCHDOG_ACQUIRE_REASON="opening $2 failed: ${wda_err:-unknown error}"
            return 1
            ;;
    esac
    wda_holders=$(watchdog_dev_holders "${1##*/}" "$2" 2>/dev/null) || wda_holders="not visible"
    wda_held="$2 is held open by another process ($wda_err, holders: $wda_holders; for example systemd RuntimeWatchdogSec)"
    if [ "$4" != 1 ]; then
        WATCHDOG_ACQUIRE_REASON="$wda_held and the systemd hand-off was not requested"
        return 2
    fi
    watchdog_systemd_release "$1" "$2" "$3"
    case $? in
        0) ;;
        2)
            WATCHDOG_ACQUIRE_REASON="$wda_held and the systemd hand-off does not apply: $WATCHDOG_SYSTEMD_REASON"
            return 2
            ;;
        *)
            WATCHDOG_ACQUIRE_REASON="$wda_held and the systemd hand-off failed: $WATCHDOG_SYSTEMD_REASON"
            watchdog_systemd_restore || true
            return 1
            ;;
    esac
    if watchdog_dev_open "$2" "$3-open.err"; then
        return 0
    fi
    WATCHDOG_ACQUIRE_REASON="opening $2 failed after systemd released it: $(cat "$3-open.err" 2>/dev/null)"
    watchdog_systemd_restore || true
    return 1
}

# watchdog_dev_cleanup
# Cleanup for suites that arm a watchdog, for TEST_RESULT_CLEANUP and the
# EXIT trap: watchdog_dev_magic_close, then watchdog_systemd_restore.
# Returns 1 when the restore failed, which it records as FAIL.
# shellcheck disable=SC2317
watchdog_dev_cleanup() {
    watchdog_dev_magic_close
    watchdog_systemd_restore
}

# kernel_capture_evidence <output-root> [module-regex] [exclude-regex]
# Capture one kernel log with scan_dmesg_errors.
# Return 1 when the evidence directory cannot be created.
# Return 2 when the log is unavailable. That is not a clean snapshot.
# Return 0 when DMESG_ACCESS_STATUS is available.
# shellcheck disable=SC2317
kernel_capture_evidence() {
    kce_root="$1"
    kce_mod="${2:-.}"
    kce_excl="${3:-dummy regulator|supply [^ ]+ not found|using dummy regulator}"

    KERNEL_EVIDENCE_DIR=$(test_create_run_directory "$kce_root") || return 1
    export KERNEL_LOG_JOURNAL_FALLBACK=1
    scan_dmesg_errors "$KERNEL_EVIDENCE_DIR/kernel" "$kce_mod" "$kce_excl" || true
    KERNEL_DMESG_SNAPSHOT="$KERNEL_EVIDENCE_DIR/kernel/dmesg_snapshot.log"
    KERNEL_DMESG_ERRORS="$KERNEL_EVIDENCE_DIR/kernel/dmesg_errors.log"
    export KERNEL_EVIDENCE_DIR KERNEL_DMESG_SNAPSHOT KERNEL_DMESG_ERRORS
    log_info "Evidence: $KERNEL_EVIDENCE_DIR"
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
        test_result_record SKIP "kernel log evidence unavailable status=${DMESG_ACCESS_STATUS:-unavailable} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}"
        return 2
    fi
    return 0
}

# kernel_log_mark
# Start a kernel log window for kernel_log_since. Writes a unique marker line
# to /dev/kmsg and prints its token, so the window stays exact after the ring
# buffer fills. Without a writable /dev/kmsg, prints the current kernel log
# line count instead. Returns 1 when dmesg is unavailable or unreadable.
# shellcheck disable=SC2317
kernel_log_mark() {
    command -v dmesg >/dev/null 2>&1 || return 1
    klm_up=$(awk '{ print $1 }' /proc/uptime 2>/dev/null || true)
    klm_token="testkit-log-mark-$$-$(date +%s 2>/dev/null || true)-${klm_up:-0}"
    # The group keeps a failed /dev/kmsg open quiet in BusyBox ash too, which
    # reports a redirection error before applying a later 2>/dev/null.
    if [ -w /dev/kmsg ] && { printf '%s\n' "$klm_token" >/dev/kmsg; } 2>/dev/null &&
       dmesg 2>/dev/null | grep -qF "$klm_token"; then
        printf '%s\n' "$klm_token"
        return 0
    fi
    klm_out=$(dmesg 2>/dev/null) || return 1
    printf '%s\n' "$klm_out" | awk 'END { print NR }'
}

# kernel_log_since <mark> <output-file> [snapshot] [end-mark]
# Save kernel log lines logged after kernel_log_mark printed <mark>. For a
# marker token, saves the lines after it, or the whole log when the marker has
# already left the ring buffer, because every retained line is then newer.
# For a numeric mark, saves the lines after that count, which is approximate
# once the ring buffer has wrapped. A mark starting with "[" is a whole
# kernel log line, as kernel_log_window_mark prints it, and the window starts
# after that line. [snapshot] is a saved kernel log to read instead of
# running dmesg. [end-mark], a later mark of the same kind, ends the window
# before the line holding that token, after that line, or after that many
# lines, so consecutive windows do not overlap.
# Sets KERNEL_LOG_SINCE_STATUS to "exact" when the window start is known: the
# marker token or line was found, or for a numeric mark the log still holds
# the boot banner, so no line has left the ring buffer. It is "lost" when the
# marker token or line has left the ring buffer and "approximate" for a
# numeric mark after the ring buffer wrapped. Returns 1 when the kernel log is unavailable or the
# output cannot be written.
# shellcheck disable=SC2317,SC2034 # KERNEL_LOG_SINCE_STATUS is read by callers.
kernel_log_since() {
    KERNEL_LOG_SINCE_STATUS=unavailable
    if [ -n "${3:-}" ]; then
        kls_out=$(cat "$3" 2>/dev/null) || return 1
    else
        command -v dmesg >/dev/null 2>&1 || return 1
        kls_out=$(dmesg 2>/dev/null) || return 1
    fi
    printf '%s\n' "$kls_out" | awk -v m="${1:-0}" -v e="${4:-}" '
        BEGIN {
            numeric = (m ~ /^[0-9]+$/)
            whole = (m ~ /^\[/)
            end_numeric = (e ~ /^[0-9]+$/)
            end_whole = (e ~ /^\[/)
        }
        { line[NR] = $0 }
        NR <= 5 && /Booting Linux on physical CPU|Linux version / { boot = 1 }
        !numeric && (whole ? $0 == m : index($0, m)) { start = NR + 1 }
        e != "" && !end_numeric && !stop && (end_whole ? $0 == e : index($0, e)) {
            stop = end_whole ? NR : NR - 1
            # An empty window: the end line is the start line.
            if (!stop) stop = -1
        }
        END {
            status = 0
            if (numeric) {
                start = (NR >= m) ? m + 1 : 1
                if (!boot) {
                    status = 4
                }
            } else if (!start) {
                start = 1
                status = 3
            }
            last = NR
            if (end_numeric && e + 0 < last) {
                last = e + 0
            } else if (stop) {
                last = (stop < 0) ? 0 : stop
            }
            for (i = start; i <= last; i++) {
                print line[i]
            }
            exit status
        }
    ' >"$2"
    case $? in
        0)
            KERNEL_LOG_SINCE_STATUS=exact
            ;;
        3)
            KERNEL_LOG_SINCE_STATUS=lost
            ;;
        4)
            KERNEL_LOG_SINCE_STATUS=approximate
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# kernel_log_probe_error <mark> <extended-regex> <output-dir>
# Print the kernel message explaining why a driver did not bind: the first
# line matching <extended-regex> logged after kernel_log_mark printed <mark>,
# else, for a driver that probed at boot, the last matching error or failure
# line of the whole retained log. Saves the logs it read as kernel-probe.log
# and kernel-boot.log in <output-dir>. Returns 1 when no message is found.
kernel_log_probe_error() {
    klpe_msg=""
    if kernel_log_since "$1" "$3/kernel-probe.log" 2>/dev/null; then
        klpe_msg=$(grep -E "$2" "$3/kernel-probe.log" | head -n 1)
    fi
    if [ -z "$klpe_msg" ] && kernel_log_since 0 "$3/kernel-boot.log" 2>/dev/null; then
        klpe_msg=$(grep -E "$2" "$3/kernel-boot.log" | grep -iE 'error|fail' | tail -n 1)
    fi
    [ -n "$klpe_msg" ] || return 1
    printf '%s\n' "$klpe_msg"
}

# kernel_log_device_pattern <device-name> <message-ere>
# Print an extended regex, for kernel_log_probe_error or grep -E, that
# matches a kernel message of the device named <device-name> whose text
# matches <message-ere>. dev_printk prefixes every message with
# "<driver-or-bus> <device-name>: ", so the name is matched whole after that
# word with its ERE metacharacters escaped: "2-0008" does not match
# "12-0008" and "c440000.spmi" does not match "c440000xspmi". The older
# driver core form "<driver>: probe of <device-name> failed" also matches.
# Both are anchored at the start of the message, after the line prefix of
# dmesg ("<6>", "[    1.234567]", "[    T1]") or of the journal ("Dec 23
# 10:00:00 host kernel: "), so a message of another device that mentions
# the name in its text does not match.
kernel_log_device_pattern() {
    kldp_name=$(printf '%s\n' "$1" | sed 's/[][\\.*^$+?(){}|]/\\&/g')
    kldp_pre='^(<[0-9]+>)?(\[[^]]*\] *)*(([^ ]+ +){2,4}kernel: (\[[^]]*\] *)*)?'
    printf '%s[^ ]* %s: .*(%s)|%s[^ ]+: probe of %s failed\n' \
        "$kldp_pre" "$kldp_name" "$2" "$kldp_pre" "$kldp_name"
}

# kernel_blocked_tasks <output-file>
# Record every task in uninterruptible sleep (state D) with its pid, comm,
# wchan and, when readable, its kernel stack, to locate a stalled kernel
# operation such as a remoteproc recovery. Reads procfs only.
# Returns 0 when a blocked task was found, 1 when none, 2 when <output-file>
# cannot be written.
kernel_blocked_tasks() {
    : >"$1" 2>/dev/null || return 2
    kbt_found=1
    for kbt_dir in /proc/[0-9]*; do
        kbt_state=$(sed -n 's/^State:[[:space:]]*\([A-Z]\).*/\1/p' "$kbt_dir/status" 2>/dev/null) || continue
        [ "$kbt_state" = D ] || continue
        kbt_found=0
        {
            printf 'pid=%s comm=%s wchan=%s\n' "${kbt_dir#/proc/}" \
                "$(cat "$kbt_dir/comm" 2>/dev/null)" "$(cat "$kbt_dir/wchan" 2>/dev/null)"
            sed 's/^/    /' "$kbt_dir/stack" 2>/dev/null
        } >>"$1"
    done
    return "$kbt_found"
}

# kernel_log_window_faults <mark> <output-file> <fault-module-regex> [error-regex]
# Save the kernel log logged since kernel_log_mark printed <mark> to
# <output-file>, then write to <output-file>.faults the fault blocks
# attributed to <fault-module-regex> through kernel_log_filter_faults and the
# lines matching the optional extended <error-regex>.
# Returns 0 when anything was found, 1 for a clean window and 2 when the
# kernel log cannot be read, so a clean window cannot be claimed.
kernel_log_window_faults() {
    kernel_log_since "$1" "$2" 2>/dev/null || return 2
    kernel_log_filter_faults "$2" "$3" >"$2.faults" 2>/dev/null || return 2
    if [ -n "${4:-}" ]; then
        grep -E -- "$4" "$2" >>"$2.faults" 2>/dev/null || true
    fi
    [ -s "$2.faults" ]
}

# kernel_log_window_report <window-log> <module-regex> <out-dir> <label> [task-regex] [exclude-regex]
# Annotated fault scan of a kernel log window saved by kernel_log_since.
# kernel_log_split_faults sorts the fault blocks (oops, BUG, WARNING, panic,
# abort, lockup, RCU stall, hung task, refcount, SMMU fault) into those
# attributed to <module-regex> or raised by a [task-regex] task, which are
# counted, and the other owners' blocks, which are not. Every window line is
# printed once with its class, in this precedence: [<label>-FAULT] counted,
# [<label>-OTHER] another owner's fault block, not counted, and
# [<label>-BENIGN] outside any fault block. Each class prints at most
# KERNEL_SCAN_PRINT_MAX lines (default 50) and says how many more are in the
# retained file. The [<label>-SCAN] lines print the parameters first and the
# collected, counted, other and benign numbers last. Sets KERNEL_SCAN_COUNTED
# and KERNEL_SCAN_FIRST (the first counted line) for the caller's verdict.
# Returns 0 when a line was counted, 1 for a clean window and 2 when the window
# cannot be read or the outputs cannot be written, so no clean result is claimed.
# shellcheck disable=SC2034 # KERNEL_SCAN_COUNTED and KERNEL_SCAN_FIRST are read by callers.
kernel_log_window_report() {
    klwr_log=$1
    klwr_mod=$2
    klwr_dir=$3
    klwr_tag=$4
    klwr_task=${5:-}
    klwr_excl=${6:-}
    klwr_max=${KERNEL_SCAN_PRINT_MAX:-50}
    case "$klwr_max" in
        ''|*[!0-9]*) klwr_max=50 ;;
    esac
    KERNEL_SCAN_COUNTED=0
    KERNEL_SCAN_FIRST=""
    klwr_lines=$(awk 'END { print NR }' "$klwr_log" 2>/dev/null)
    echo "[$klwr_tag-SCAN] source=$klwr_log lines=${klwr_lines:-unreadable} window=${KERNEL_LOG_SINCE_STATUS:-unknown}"
    echo "[$klwr_tag-SCAN] counted: fault blocks attributed to module /$klwr_mod/${klwr_task:+ or raised by task /$klwr_task/}; other: remaining fault blocks, not counted; benign: lines outside any fault block; exclude=/${klwr_excl}/ print-max=$klwr_max"
    mkdir -p "$klwr_dir" 2>/dev/null
    kernel_log_split_faults "$klwr_log" "$klwr_mod" "$klwr_dir/kernel-faults.log" \
        "$klwr_dir/kernel-other-faults.log" "$klwr_excl" "$klwr_task"
    if [ "$?" -eq 2 ]; then
        echo "[$klwr_tag-SCAN] window $klwr_log is unreadable or $klwr_dir is not writable: no clean result"
        return 2
    fi
    klwr_rule="fault block attributed to /$klwr_mod/${klwr_task:+ or raised by task /$klwr_task/}"
    # The rule text holds regexes: pass it through ENVIRON, since awk -v
    # would process their backslashes as escapes.
    KLWR_RULE=$klwr_rule awk -v tag="$klwr_tag" -v max="$klwr_max" \
        -v fdir="$klwr_dir" -v counts="$klwr_dir/scan-counts" '
        FILENAME == ARGV[1] { counted[$0] = 1; next }
        FILENAME == ARGV[2] { other[$0] = 1; next }
        {
            if ($0 in counted) {
                c = "FAULT"; rule = ENVIRON["KLWR_RULE"]
            } else if ($0 in other) {
                c = "OTHER"; rule = "fault block of another owner, not counted"
            } else {
                c = "BENIGN"; rule = "outside any fault block"
            }
            n[c]++
            if (n[c] <= max) print "[" tag "-" c "] (" rule ") " $0
        }
        END {
            split("FAULT OTHER BENIGN", k, " ")
            for (i = 1; i <= 3; i++)
                if (n[k[i]] > max)
                    print "[" tag "-" k[i] "] " n[k[i]] - max " more line(s) not printed, see " fdir
            printf "%d %d %d\n", n["FAULT"], n["OTHER"], n["BENIGN"] > counts
        }' "$klwr_dir/kernel-faults.log" "$klwr_dir/kernel-other-faults.log" "$klwr_log"
    klwr_f=0
    klwr_o=0
    klwr_b=0
    read -r klwr_f klwr_o klwr_b <"$klwr_dir/scan-counts" 2>/dev/null || true
    KERNEL_SCAN_COUNTED=${klwr_f:-0}
    KERNEL_SCAN_FIRST=$(head -n 1 "$klwr_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)
    echo "[$klwr_tag-SCAN] summary: collected=$((klwr_f + klwr_o + klwr_b)) counted=$klwr_f other=$klwr_o benign=$klwr_b artifacts=$klwr_dir${KERNEL_SCAN_FIRST:+ first counted: $KERNEL_SCAN_FIRST}"
    [ "$KERNEL_SCAN_COUNTED" -gt 0 ] && return 0
    return 1
}

# kernel_log_unseen_errors <log-file> <error-regex> <baseline-log> <output-file>
# Write to <output-file> the <log-file> lines matching <error-regex> whose
# message, without the kernel timestamp, does not appear among the
# <error-regex> lines of <baseline-log>. A message that a driver already logs
# in a baseline window is then not attributed to a later operation, while a
# new one is. Returns 0 when such lines exist, 1 when none, 2 when a log is
# unreadable or the output cannot be written.
kernel_log_unseen_errors() {
    [ -r "$1" ] && [ -r "$3" ] || return 2
    { grep -E -- "$2" "$3" || true; } 2>/dev/null |
        sed 's/^[[:space:]]*\[[^]]*\][[:space:]]*//' >"$4.seen" || return 2
    { grep -E -- "$2" "$1" || true; } 2>/dev/null |
        awk -v seen="$4.seen" '
            BEGIN { while ((getline line < seen) > 0) known[line] = 1 }
            {
                message = $0
                sub(/^[[:space:]]*\[[^]]*\][[:space:]]*/, "", message)
                if (!(message in known)) print
            }
        ' >"$4" || return 2
    [ -s "$4" ]
}

# kernel_log_has_pattern <extended-regex>
# Return 0 on a match, 1 when the available log has no match, and 2 when
# the kernel log was not captured.
# shellcheck disable=SC2317
kernel_log_has_pattern() {
    [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ] || return 2
    [ -r "${KERNEL_DMESG_SNAPSHOT:-}" ] || return 2
    grep -Eiq "$1" "$KERNEL_DMESG_SNAPSHOT"
}

# kmemleak_clear [debugfs-root]
# Mark every object kmemleak currently reports as already seen, so a later
# kmemleak_report lists only leaks from the operation in between. Returns 1
# when /sys/kernel/debug/kmemleak (or <debugfs-root>/kmemleak) is not
# writable, for example without CONFIG_DEBUG_KMEMLEAK or with kmemleak off.
# shellcheck disable=SC2317
kmemleak_clear() {
    kmc_file=${1:-/sys/kernel/debug}/kmemleak
    [ -w "$kmc_file" ] || return 1
    printf 'clear\n' >>"$kmc_file" 2>/dev/null
}

# kmemleak_report <output> <extended-regex> [debugfs-root]
# Run a synchronous kmemleak scan and write to <output> every reported
# unreferenced object whose record (header, hex dump and backtrace) matches
# <extended-regex>, records separated by a blank line. Objects younger than
# the kmemleak minimum age (5 s) are not reported yet. Returns 0 when a
# matching object was written, 1 when none was, 2 when kmemleak is
# unavailable or the scan could not run. Commands are written in append
# mode, which the kmemleak file accepts like any write.
# shellcheck disable=SC2317
kmemleak_report() {
    kmr_file=${3:-/sys/kernel/debug}/kmemleak
    [ -w "$kmr_file" ] && [ -r "$kmr_file" ] || return 2
    printf 'scan\n' >>"$kmr_file" 2>/dev/null || return 2
    : >"$1" || return 2
    awk -v re="$2" -v out="$1" '
        function flush() {
            if (rec != "" && rec ~ re) {
                printf "%s\n\n", rec >> out
                found = 1
            }
            rec = ""
        }
        /^unreferenced object/ { flush() }
        { rec = (rec == "" ? $0 : rec "\n" $0) }
        END {
            flush()
            exit !found
        }
    ' "$kmr_file"
}

# system_resource_snapshot
# Print one line of system-wide resource counters for stability tests:
# "mem_available_kb=N slab_kb=N sunreclaim_kb=N file_handles=N tasks=N
# kernel_kb=N pcp_kb=N".
# file_handles is the allocated file count of /proc/sys/fs/file-nr, which
# grows with every leaked kernel file object such as an unreleased anonymous
# inode, and tasks the scheduling entity count of /proc/loadavg.
# kernel_kb is the memory the kernel holds for itself: MemTotal less MemFree,
# Buffers, Cached (page cache and Shmem), AnonPages, reclaimable kernel
# memory (KReclaimable, or SReclaimable on kernels without it) and the free
# pages parked on the per-CPU page lists (the pageset "count" values of
# /proc/zoneinfo, which MemFree leaves out and which grow and shrink by tens
# of MB with fork and exit churn). It covers unreclaimable slab, kernel
# stacks, page tables, vmalloc and pages drivers allocate directly, and unlike
# mem_available_kb it does not move with page cache or process memory.
# pcp_kb is the per-CPU list total that was subtracted. An unreadable counter
# prints -1.
# shellcheck disable=SC2317
system_resource_snapshot() {
    srs_page_kb=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
    srs_pcp=$(awk -v pk="$srs_page_kb" '$1 == "count:" { n += $2 } END { print n * pk }' /proc/zoneinfo 2>/dev/null)
    srs_mem=$(awk -v pcp="${srs_pcp:-0}" '
        $1 == "MemAvailable:" { a = $2 }
        $1 == "Slab:" { s = $2 }
        $1 == "SUnreclaim:" { u = $2 }
        { m = $1; sub(/:$/, "", m); v[m] = $2 }
        END {
            r = ("KReclaimable" in v) ? v["KReclaimable"] : v["SReclaimable"]
            k = -1
            if (("MemTotal" in v) && ("MemFree" in v) && ("Cached" in v) && ("AnonPages" in v) && r != "")
                k = v["MemTotal"] - v["MemFree"] - v["Buffers"] - v["Cached"] - v["AnonPages"] - r - pcp
            printf "%s %s %s %s\n", (a == "" ? -1 : a), (s == "" ? -1 : s), (u == "" ? -1 : u), k
        }' /proc/meminfo 2>/dev/null)
    [ -n "$srs_mem" ] || srs_mem="-1 -1 -1 -1"
    srs_files=$(awk '{ print $1; exit }' /proc/sys/fs/file-nr 2>/dev/null)
    srs_tasks=$(awk '{ n = $4; sub(/.*\//, "", n); print n; exit }' /proc/loadavg 2>/dev/null)
    # shellcheck disable=SC2086 # Four numeric words.
    set -- $srs_mem
    printf 'mem_available_kb=%s slab_kb=%s sunreclaim_kb=%s file_handles=%s tasks=%s kernel_kb=%s pcp_kb=%s\n' \
        "$1" "$2" "$3" "${srs_files:--1}" "${srs_tasks:--1}" "$4" "${srs_pcp:--1}"
}

# sockets_in_use_median [samples] [interval-seconds]
# Print the median of [samples] (default 3) readings of "sockets: used" from
# /proc/net/sockstat, taken [interval-seconds] (default 1) apart. The counter
# holds the live user sockets of the network namespace, so it stays raised
# when a closed socket is leaked. Returns 1 when it cannot be read.
# shellcheck disable=SC2317
sockets_in_use_median() {
    siu_n="${1:-3}"
    siu_gap="${2:-1}"
    siu_i=0
    siu_vals=""
    while [ "$siu_i" -lt "$siu_n" ]; do
        [ "$siu_i" -eq 0 ] || sleep "$siu_gap"
        siu_v=$(awk '$1 == "sockets:" && $2 == "used" { print $3; exit }' /proc/net/sockstat 2>/dev/null)
        is_unsigned_number "$siu_v" || return 1
        siu_vals="$siu_vals$siu_v
"
        siu_i=$((siu_i + 1))
    done
    printf '%s' "$siu_vals" | sort -n | awk '{ v[NR] = $1 } END { if (NR) print v[int((NR + 1) / 2)] }'
}

# system_resource_field <snapshot> <field>
# Print one counter of a system_resource_snapshot line.
# shellcheck disable=SC2317
system_resource_field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# numeric_sample_summary <file>
# Print "<count> <median> <min> <max>" of the numeric lines of <file>, one
# value per line, for KPI tables. The median of an even count is the mean of
# the two middle values. Non-numeric lines are ignored. Returns 1 when the
# file has no numeric value.
# shellcheck disable=SC2317
numeric_sample_summary() {
    sort -n "$1" 2>/dev/null | awk '
        $1 ~ /^-?[0-9]+([.][0-9]+)?$/ {
            v[n++] = $1 + 0
        }
        END {
            if (!n) {
                exit 1
            }
            if (n % 2) {
                m = v[int(n / 2)]
            } else {
                m = (v[n / 2 - 1] + v[n / 2]) / 2
            }
            printf "%d %s %s %s\n", n, num(m), num(v[0]), num(v[n - 1])
        }
        function num(x) {
            return (x == int(x)) ? sprintf("%d", x) : sprintf("%.3f", x)
        }'
}

# wait_pids_bounded <timeout-seconds> <status-file> <pid>...
# Wait for background children of this shell to exit, at most
# <timeout-seconds> of monotonic time in total, then stop the remaining
# ones with TERM and KILL. Writes "<pid> <exit status>" per pid to <status-file>, 124 for a pid
# stopped at the deadline. Call it directly, not in a command substitution,
# so that the children are reaped by their own shell. Returns 1 when a pid
# had to be stopped.
# shellcheck disable=SC2317
wait_pids_bounded() {
    wpb_deadline=$(($(get_monotonic_seconds) + $1))
    wpb_status=$2
    shift 2
    : >"$wpb_status"
    wpb_late=""
    while :; do
        wpb_running=""
        for wpb_pid in "$@"; do
            kill -0 "$wpb_pid" 2>/dev/null && wpb_running="$wpb_running $wpb_pid"
        done
        [ -n "$wpb_running" ] || break
        if [ "$(get_monotonic_seconds)" -ge "$wpb_deadline" ]; then
            wpb_late=$wpb_running
            for wpb_pid in $wpb_running; do
                kill -TERM "$wpb_pid" 2>/dev/null || true
            done
            sleep 1
            for wpb_pid in $wpb_running; do
                kill -KILL "$wpb_pid" 2>/dev/null || true
            done
            break
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    for wpb_pid in "$@"; do
        wait "$wpb_pid" 2>/dev/null
        wpb_rc=$?
        case " $wpb_late " in
            *" $wpb_pid "*) wpb_rc=124 ;;
        esac
        printf '%s %s\n' "$wpb_pid" "$wpb_rc" >>"$wpb_status"
    done
    [ -z "$wpb_late" ]
}

# values_summary_stats [<percentile>...]
# Read numbers from stdin, one per line, and print "<count> <min> <median> <max>"
# with two decimals for the statistics. The median of an even count is the
# mean of the two middle values. Each <percentile> (1 to 100) appends its
# nearest-rank value, sample ceil(p * n / 100) of the n sorted samples, so it
# is a measured value: "values_summary_stats 90" prints
# "<count> <min> <median> <max> <p90>". Returns 1 when no number was read.
# shellcheck disable=SC2317
values_summary_stats() {
    vss_sorted=$(awk '$1 ~ /^-?[0-9]+(\.[0-9]+)?$/ { print $1 }' | sort -n)
    [ -n "$vss_sorted" ] || return 1
    printf '%s\n' "$vss_sorted" | awk -v pcts="$*" '
        { v[NR] = $1 }
        END {
            if (NR % 2) {
                m = v[(NR + 1) / 2]
            } else {
                m = (v[NR / 2] + v[NR / 2 + 1]) / 2
            }
            printf "%d %.2f %.2f %.2f", NR, v[1], m, v[NR]
            np = split(pcts, p, " ")
            for (j = 1; j <= np; j++) {
                r = int((NR * p[j] + 99) / 100)
                if (r < 1) r = 1
                if (r > NR) r = NR
                printf " %.2f", v[r]
            }
            printf "\n"
        }
    '
}

# kv_lines_tsv <file> <tag> <key>...
# Print one tab-separated row per line of <file> whose first word is <tag>,
# with the values of the listed keys taken from its "key=value" words, in
# the order given, and "-" for a key the line lacks. For tool output such as
# "TRANS seq=1 to=300000 ...". Returns 1 when the file is unreadable.
# shellcheck disable=SC2317
kv_lines_tsv() {
    [ -r "$1" ] || return 1
    klt_file=$1
    klt_tag=$2
    shift 2
    awk -v tag="$klt_tag" -v keys="$*" '
        BEGIN { nk = split(keys, k, " ") }
        $1 == tag {
            split("", have)
            for (i = 2; i <= NF; i++) {
                p = index($i, "=")
                if (p > 1) have[substr($i, 1, p - 1)] = substr($i, p + 1)
            }
            row = ""
            for (j = 1; j <= nk; j++) {
                val = (k[j] in have) ? have[k[j]] : "-"
                sep = (j > 1) ? "\t" : ""
                row = row sep val
            }
            print row
        }
    ' "$klt_file"
}

# tsv_column_summary <tsv-file> <value-column> [<column>=<value>...]
# Summarize the numbers in <value-column> (1-based) of the rows of a
# tab-separated file that match every <column>=<value> filter, printed as
# "values_summary_stats 90" does ("<count> <min> <median> <max> <p90>").
# Filter values cannot contain spaces. Header rows and "-" cells are skipped
# as non-numeric. Returns 1 when no matching row holds a number.
# shellcheck disable=SC2317
tsv_column_summary() {
    [ -r "$1" ] || return 1
    tcs_file=$1
    tcs_col=$2
    shift 2
    awk -F '\t' -v col="$tcs_col" -v filt="$*" '
        BEGIN { nf = split(filt, f, " ") }
        {
            for (j = 1; j <= nf; j++) {
                p = index(f[j], "=")
                if ($(substr(f[j], 1, p - 1) + 0) != substr(f[j], p + 1)) next
            }
            print $col
        }
    ' "$tcs_file" | values_summary_stats 90
}

# counter_rate_per_second <delta> <start-seconds> <end-seconds>
# Print <delta> divided by the elapsed time with two decimals, for counter
# deltas sampled between two /proc/uptime readings. Prints 0.00 for a
# non-positive interval. Returns 3 for a non-numeric argument.
# shellcheck disable=SC2317
counter_rate_per_second() {
    awk -v d="$1" -v t0="$2" -v t1="$3" 'BEGIN {
        if (d !~ /^-?[0-9]+(\.[0-9]+)?$/ || t0 !~ /^[0-9]+(\.[0-9]+)?$/ || t1 !~ /^[0-9]+(\.[0-9]+)?$/) exit 3
        printf "%.2f\n", (t1 > t0) ? d / (t1 - t0) : 0
    }'
}

# values_longest_gap [end]
# Read increasing timestamps in seconds from stdin, one per line, such as
# /proc/uptime readings, and print the longest interval between consecutive
# ones with two decimals, counting the interval from the last one to [end]
# when given. Returns 1 when fewer than two points are available.
# shellcheck disable=SC2317
values_longest_gap() {
    awk -v end="${1:-}" '
        $1 ~ /^[0-9]+(\.[0-9]+)?$/ {
            if (n++ && $1 - last > g) g = $1 - last
            last = $1
        }
        END {
            if (n && end ~ /^[0-9]+(\.[0-9]+)?$/) {
                if (end - last > g) g = end - last
                n++
            }
            if (n < 2) exit 1
            printf "%.2f\n", g
        }'
}

# keyed_samples_rise <file> <idle-phase> <load-phase> <key> [top]
# Decide whether the value of <key> rose from <idle-phase> to <load-phase>,
# reading "<phase> <key> <value> [...]" sample lines (fields after the value,
# such as a timestamp, are ignored). Prints
#   "<verdict> <idle-count> <idle-median> <idle-p90> <idle-max>
#    <load-count> <load-median> <load-max>"
# where the medians are the lower middle sample, so always a sampled level, and
# idle-p90 is the nearest-rank 90th percentile (sample ceil(0.9 * n) of n):
# the maximum for fewer than ten idle samples, the second highest for 10 to 19,
# so callers should take at least 10 idle samples. The verdict is:
#   at-top  [top] is given and the idle median is at or above it: the signal
#           already sat at its ceiling while idle, so it could not rise.
#   raised  the load median is above the idle p90, or [top] is given and the
#           load median is at or above it while the idle median is below it.
#   flat    otherwise.
# Rule, for votes and frequencies that follow a measured load:
# - A load statistic (median) is compared with an idle upper percentile
#   (p90), never with the idle minimum: half the load samples must sit above
#   almost every idle sample. From 10 idle samples p90 ignores the single
#   highest one, so one idle transient does not hide a real rise below [top].
# - A signal that ignores the load and repeats its idle noise rarely passes.
#   For 9 load samples drawn from the idle distribution, simulated: 1.5% for
#   15 idle samples (p90 is the 14th), 1.6% for 20 (the 18th), 1.5% for 9
#   (the maximum) and 16% for 3. 15 idle samples keep the 9-sample noise rate
#   and ignore one transient.
# - Dense idle sampling catches transient peaks at the top level, which a
#   saturated load cannot exceed. A load median at [top] with an idle median
#   below it is therefore a rise, and only an idle median at [top] is at-top.
# Without [top] (empty or "-") only the strict comparison applies. Returns 1
# when either phase has no numeric sample for <key>, 3 for invalid input.
keyed_samples_rise() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] && [ -n "${4:-}" ] || return 3
    ksr_top=${5:-}
    [ "$ksr_top" != "-" ] || ksr_top=""
    [ -z "$ksr_top" ] || is_unsigned_number "$ksr_top" || return 3
    awk -v iph="$2" -v lph="$3" -v key="$4" -v top="$ksr_top" '
        # sorted_at(a, c, r): sort a[1..c] in place, return the r-th smallest.
        function sorted_at(a, c, r,    i, j, x) {
            for (i = 2; i <= c; i++) {
                x = a[i]
                for (j = i - 1; j >= 1 && a[j] > x; j--) a[j + 1] = a[j]
                a[j + 1] = x
            }
            return a[r]
        }
        $2 == key && NF >= 3 && $3 ~ /^[0-9]+$/ {
            if ($1 == iph) iv[++ic] = $3 + 0
            else if ($1 == lph) lv[++lc] = $3 + 0
        }
        END {
            if (!ic || !lc) exit 1
            imed = sorted_at(iv, ic, int((ic + 1) / 2))
            imax = iv[ic]
            ip90 = iv[int((ic * 9 + 9) / 10)]
            lmed = sorted_at(lv, lc, int((lc + 1) / 2))
            lmax = lv[lc]
            if (top != "" && imed >= top + 0) verdict = "at-top"
            else if (lmed > ip90) verdict = "raised"
            else if (top != "" && lmed >= top + 0) verdict = "raised"
            else verdict = "flat"
            printf "%s %d %.0f %.0f %.0f %d %.0f %.0f\n", verdict, ic, imed, ip90, imax, lc, lmed, lmax
        }
    ' "$1"
}

# keyed_samples_series <file> <phase> <key>
# Print the numeric values of <key> in <phase> from "<phase> <key> <value>
# [...]" sample lines on one line, in sampling order, with a run of N equal
# consecutive values written as "<value>xN", so a log shows how a vote moved
# over the window (a load that comes and goes shows as alternating runs).
# Returns 1 when <phase> has no numeric sample for <key>, 3 for invalid input.
keyed_samples_series() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 3
    awk -v ph="$2" -v key="$3" '
        function put_run() {
            if (!n) return
            # busybox awk reads "name (" as a call, so no ( ) concatenation.
            out = out sep prev
            if (n > 1) out = out "x" n
            sep = " "
        }
        $1 == ph && $2 == key && NF >= 3 && $3 ~ /^[0-9]+$/ {
            v = $3 + 0
            if (n && v == prev) { n++; next }
            put_run()
            prev = v
            n = 1
            c++
        }
        END {
            if (!c) exit 1
            put_run()
            print out
        }
    ' "$1"
}

# meminfo_kb <field>
# Print one /proc/meminfo value in kB, for example meminfo_kb MemAvailable.
# Returns 1 when the field is missing or not a number.
# shellcheck disable=SC2317
meminfo_kb() {
    mik_v=$(awk -v f="$1:" '$1 == f { print $2; exit }' /proc/meminfo 2>/dev/null)
    is_unsigned_number "$mik_v" || return 1
    printf '%s\n' "$mik_v"
}

# dir_free_kb <dir>
# Print the free space in kB of the file system that holds <dir>, as df
# reports it to unprivileged users. Returns 1 when df fails or prints no
# number.
# shellcheck disable=SC2317
dir_free_kb() {
    dfk_v=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }')
    is_unsigned_number "$dfk_v" || return 1
    printf '%s\n' "$dfk_v"
}

# keyed_samples_stats <file> <phase> [from-ms] [to-ms]
# Read "<phase> <key> <value> <ms>" sample lines and print
# "<key> <count> <min> <median> <max>" for every key sampled in <phase>, in
# first-seen order, using only samples whose timestamp lies in
# [from-ms, to-ms] when those bounds are given. The median of an even count is
# the lower middle value, so it is always a sampled level. Returns 1 when no
# sample matches, 3 for an unreadable file.
keyed_samples_stats() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    awk -v phase="$2" -v from="${3:-}" -v to="${4:-}" '
        $1 == phase && NF >= 4 && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            if (from != "" && $4 + 0 < from + 0) next
            if (to != "" && $4 + 0 > to + 0) next
            if (!($2 in cnt)) order[++n] = $2
            cnt[$2]++
            val[$2, cnt[$2]] = $3
        }
        END {
            for (i = 1; i <= n; i++) {
                k = order[i]
                c = cnt[k]
                for (a = 1; a <= c; a++) v[a] = val[k, a] + 0
                for (a = 2; a <= c; a++) {
                    x = v[a]
                    for (b = a - 1; b >= 1 && v[b] > x; b--) v[b + 1] = v[b]
                    v[b + 1] = x
                }
                printf "%s %d %.0f %.0f %.0f\n", k, c, v[1], v[int((c + 1) / 2)], v[c]
            }
            exit !n
        }
    ' "$1"
}

# keyed_samples_first_crossing <file> <phase> <key> <ge|le> <threshold> [from-ms]
# Print the timestamp of the first "<phase> <key> <value> <ms>" sample, at or
# after [from-ms], whose value is greater than or equal to (ge) or less than or
# equal to (le) <threshold>. Returns 1 when no sample crosses, 3 for invalid
# input.
keyed_samples_first_crossing() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 3
    case "${4:-}" in
        ge|le) ;;
        *) return 3 ;;
    esac
    is_unsigned_number "${5:-}" || return 3
    awk -v phase="$2" -v key="$3" -v op="$4" -v thr="$5" -v from="${6:-}" '
        $1 == phase && $2 == key && NF >= 4 && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            if (from != "" && $4 + 0 < from + 0) next
            if ((op == "ge" && $3 + 0 >= thr + 0) || (op == "le" && $3 + 0 <= thr + 0)) {
                print $4
                found = 1
                exit
            }
        }
        END {
            exit !found
        }
    ' "$1"
}

# keyed_samples_changes <file> <phase> <key> [max]
# Print the value changes of <key> in <phase> of a "<phase> <key> <value> <ms>"
# sample file as one line of "<ms>:<old>-><new>" words, the first value as
# "<ms>:<value>", so a log shows when a signal rose and fell. At most [max]
# changes (default 12) are listed, then "+<n> more". Returns 1 when the key has
# no sample in <phase>, 3 for an unreadable file.
keyed_samples_changes() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 3
    awk -v phase="$2" -v key="$3" -v max="${4:-12}" '
        $1 == phase && $2 == key && NF >= 4 && $3 ~ /^[0-9]+$/ {
            if (!n++) {
                out = $4 ":" $3
            } else if ($3 != last) {
                if (++c <= max) out = out " " $4 ":" last "->" $3
            }
            last = $3
        }
        END {
            if (!n) exit 1
            if (c > max) out = out " +" (c - max) " more"
            print out
        }
    ' "$1"
}

# keyed_samples_longest_run <file> <phase> <key>
# Print "<samples> <span-ms> <value> <start-ms>" for the longest run of
# unchanged values of <key> in <phase> of a "<phase> <key> <value> <ms>"
# sample file, by span and then by sample count, so a caller can tell a
# value that was held for a while from one that kept changing. Returns 1
# when the key has no sample in <phase>, 3 for an unreadable file.
keyed_samples_longest_run() {
    [ -r "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 3
    awk -v phase="$2" -v key="$3" '
        function close_run() {
            if (rn && (t1 - t0 > bs || (t1 - t0 == bs && rn > bn))) {
                bn = rn
                bs = t1 - t0
                bv = rv
                bt = t0
            }
        }
        $1 == phase && $2 == key && NF >= 4 && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            if (!rn || $3 != rv) {
                close_run()
                rn = 0
                rv = $3
                t0 = $4 + 0
            }
            rn++
            t1 = $4 + 0
            n++
        }
        END {
            if (!n) exit 1
            close_run()
            printf "%d %.0f %s %.0f\n", bn, bs, bv, bt
        }
    ' "$1"
}

# cpu_cache_largest_kib
# Print "<KiB> L<level>" for the largest cache any CPU lists in
# /sys/devices/system/cpu/cpu*/cache/index*, normally the last-level CPU cache
# (shared L2 or L3). A memory-side system cache (Qualcomm LLCC) is not listed
# there. Returns 1 when no cache size is readable.
cpu_cache_largest_kib() {
    for cclk_dir in /sys/devices/system/cpu/cpu[0-9]*/cache/index[0-9]*; do
        [ -r "$cclk_dir/size" ] || continue
        printf '%s %s\n' "$(cat "$cclk_dir/size" 2>/dev/null)" "$(cat "$cclk_dir/level" 2>/dev/null)"
    done | awk '
        {
            v = $1
            mult = 1
            if (v ~ /[Mm]$/) mult = 1024
            else if (v ~ /[Gg]$/) mult = 1048576
            sub(/[KkMmGg]$/, "", v)
            if (v !~ /^[0-9]+$/) next
            kib = v * mult
            if (kib > best) {
                best = kib
                lvl = $2
            }
        }
        END {
            if (!best) exit 1
            printf "%d L%s\n", best, lvl
        }
    '
}

# memory_load_size_mib <workers> <max-MiB>
# Print a per-worker buffer size in MiB for <workers> memory load workers: at
# most <max-MiB>, so that all buffers together stay within a quarter of
# MemAvailable, and at least 4. A size below twice the largest CPU cache
# (cpu_cache_largest_kib) would let the loop run from the cache instead of
# memory, so it is raised to that floor, also above <max-MiB>, while all
# buffers still fit in half of MemAvailable. Prints <max-MiB> when MemAvailable is not readable. Returns 3
# for non-numeric input.
memory_load_size_mib() {
    is_unsigned_number "${1:-}" && is_unsigned_number "${2:-}" || return 3
    [ "$1" -gt 0 ] || return 3
    mlsm_kb=$(awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null)
    if ! is_unsigned_number "$mlsm_kb"; then
        printf '%s\n' "$2"
        return 0
    fi
    mlsm_size=$((mlsm_kb / 1024 / 4 / $1))
    [ "$mlsm_size" -le "$2" ] || mlsm_size=$2
    [ "$mlsm_size" -ge 4 ] || mlsm_size=4
    mlsm_cache=$(cpu_cache_largest_kib 2>/dev/null | awk '{ print $1 }')
    if is_unsigned_number "$mlsm_cache"; then
        mlsm_floor=$(((mlsm_cache * 2 + 1023) / 1024))
        if [ "$mlsm_size" -lt "$mlsm_floor" ] && [ $((mlsm_floor * $1 * 1024)) -le $((mlsm_kb / 2)) ]; then
            mlsm_size=$mlsm_floor
        fi
    fi
    printf '%s\n' "$mlsm_size"
}

# process_descendants <pid> [pid...]
# Print "<pid> <starttime>" for every descendant of the given PIDs (children,
# grandchildren and so on) from one /proc/<pid>/stat scan, the start time in
# clock ticks since boot so a caller can tell a reused PID apart. The command
# name may contain spaces, so the fields are read after its closing ")".
# Returns 1 when no given PID has a descendant.
process_descendants() {
    [ "$#" -gt 0 ] || return 1
    for pd_root in "$@"; do
        is_unsigned_number "$pd_root" || return 1
    done
    for pd_stat in /proc/[0-9]*/stat; do
        { read -r pd_line <"$pd_stat"; } 2>/dev/null || continue
        pd_pid=${pd_line%% *}
        pd_rest=${pd_line##*) }
        printf '%s %s\n' "$pd_pid" "$pd_rest"
    done | awk -v roots="$*" '
        {
            parent[$1] = $3
            start[$1] = $21
        }
        END {
            changed = 1
            nr = split(roots, r, " ")
            for (i = 1; i <= nr; i++) {
                want[r[i]] = 1
                root[r[i]] = 1
            }
            while (changed) {
                changed = 0
                for (p in parent) {
                    if (!(p in want) && (parent[p] in want)) {
                        want[p] = 1
                        changed = 1
                    }
                }
            }
            for (p in want) {
                if (!(p in root)) {
                    print p, start[p]
                    found = 1
                }
            }
            exit !found
        }
    '
}

# process_kill_saved <signal> <saved-list>
# Send <signal> to every "<pid> <starttime>" line of <saved-list> (from
# process_descendants) whose process still has that start time, so processes
# that outlived their parent are stopped without hitting a reused PID.
process_kill_saved() {
    pks_signal=$1
    printf '%s\n' "$2" | while read -r pks_pid pks_start; do
        [ -n "$pks_pid" ] || continue
        { read -r pks_line <"/proc/$pks_pid/stat"; } 2>/dev/null || continue
        # shellcheck disable=SC2086 # The stat fields after the command name.
        set -- ${pks_line##*) }
        [ "${20:-}" = "$pks_start" ] || continue
        kill "-$pks_signal" "$pks_pid" 2>/dev/null || true
    done
}

# process_saved_alive <saved-list>
# Print the number of "<pid> <starttime>" lines of <saved-list> (from
# process_descendants) whose process still runs with that start time.
process_saved_alive() {
    psa_n=0
    psa_list=$(printf '%s\n' "$1" | while read -r psa_pid psa_start; do
        [ -n "$psa_pid" ] || continue
        { read -r psa_line <"/proc/$psa_pid/stat"; } 2>/dev/null || continue
        # shellcheck disable=SC2086 # The stat fields after the command name.
        set -- ${psa_line##*) }
        [ "${20:-}" = "$psa_start" ] && printf '%s\n' "$psa_pid"
    done)
    [ -z "$psa_list" ] || psa_n=$(printf '%s\n' "$psa_list" | awk 'END { print NR }')
    printf '%s\n' "$psa_n"
}

# memory_load_workers_start <bandwidth|latency|chase> <seconds> <workers> <size-MiB> <dir> [cpu-list]
# Start <workers> background memory load workers. Each repeats one run of an
# image-provided tool on a <size-MiB> buffer until a monotonic deadline
# <seconds> away, so the load lasts the whole window however fast one run is.
# Worker i is pinned with taskset, when it is available, to the i-th CPU of
# [cpu-list] (CPU numbers separated by spaces or commas), or without a list
# to the i-th online CPU, modulo the count, so every CPU cluster carries load.
#   bandwidth: lmbench "bw_mem <size>m rd", else dd copying <size> MiB blocks
#              from /dev/zero to /dev/null.
#   latency:   lmbench "lat_mem_rd -t <size>M 16", a dependent-load pointer
#              chase, else the bandwidth tools.
#   chase:     a pointer chase over the whole buffer from its first access:
#              stress-ng randlist (a randomly ordered linked list walked and
#              verified, --verify) when it is available, else lmbench
#              lat_mem_rd. lat_mem_rd sweeps from small, cache-resident sizes
#              up to <size>, so its load is not steady. No bandwidth fallback.
# Every lmbench start calibrates its timer with CPU-only loops (about half a
# second, longer than the memory phase of one run) unless ENOUGH, TIMING_O
# and LOOP_O are set, which leaves a gap in the traffic on every run that a
# bandwidth monitor sees as idle. The workers export ENOUGH (default
# MEMORY_LOAD_LMBENCH_ENOUGH, 100000 us per timed interval), TIMING_O=0 and
# LOOP_O=0 when the caller did not set them, so the memory stays loaded.
# Sets MEMORY_LOAD_PIDS, MEMORY_LOAD_DIR and MEMORY_LOAD_TOOL (the tool, with
# "pinned" or "unpinned", and the lmbench interval). Worker i writes the tool output to
# <dir>/memory-load-<i>.log and "<i> <cpu>" (the CPU "-" when unpinned) to
# <dir>/memory-load-workers.txt. Call it directly, not in a command substitution,
# and reap with memory_load_workers_stop. Returns 0 when the workers started,
# 1 when no tool is available, 3 for invalid input.
# shellcheck disable=SC2034 # MEMORY_LOAD_TOOL is read by the calling suite.
memory_load_workers_start() {
    MEMORY_LOAD_PIDS=""
    MEMORY_LOAD_TOOL=""
    MEMORY_LOAD_DIR=$5
    case "${1:-}" in
        bandwidth|latency|chase)
            ;;
        *)
            return 3
            ;;
    esac
    is_unsigned_number "${2:-}" && is_unsigned_number "${3:-}" && is_unsigned_number "${4:-}" || return 3
    [ "$2" -gt 0 ] && [ "$3" -gt 0 ] && [ "$4" -gt 0 ] && [ -d "${5:-}" ] || return 3

    mlws_tool=""
    if [ "$1" = chase ]; then
        if command -v stress-ng >/dev/null 2>&1 &&
           stress-ng --randlist 1 --randlist-items 64 --randlist-size 64 --timeout 1 >/dev/null 2>&1; then
            mlws_tool=stress-ng-randlist
        elif command -v lat_mem_rd >/dev/null 2>&1; then
            mlws_tool=lat_mem_rd
        else
            return 1
        fi
    elif [ "$1" = latency ] && command -v lat_mem_rd >/dev/null 2>&1; then
        mlws_tool=lat_mem_rd
    elif command -v bw_mem >/dev/null 2>&1; then
        mlws_tool=bw_mem
    elif command -v dd >/dev/null 2>&1; then
        mlws_tool="dd"
    else
        return 1
    fi

    mlws_seconds=$2
    mlws_size=$4
    # A randlist item is 64 data bytes plus its link and allocator overhead.
    mlws_items=$((mlws_size * 1024 * 1024 / 128))
    if [ -n "${6:-}" ]; then
        mlws_cpus=$(printf '%s\n' "$6" | tr ',' ' ')
    else
        mlws_cpus=$(get_online_cpus 2>/dev/null | tr '\n' ' ')
    fi
    mlws_pin=unpinned
    if [ -n "$mlws_cpus" ] && command -v taskset >/dev/null 2>&1; then
        mlws_pin=pinned
    fi
    MEMORY_LOAD_TOOL="$mlws_tool $mlws_pin"
    mlws_enough=""
    case "$mlws_tool" in
        bw_mem|lat_mem_rd)
            mlws_enough=${ENOUGH:-${MEMORY_LOAD_LMBENCH_ENOUGH:-100000}}
            MEMORY_LOAD_TOOL="$MEMORY_LOAD_TOOL ENOUGH=${mlws_enough}us"
            ;;
    esac

    # memory_load_workers_stop creates the stop file before it signals.
    mlws_stop="$MEMORY_LOAD_DIR/memory-load.stop"
    rm -f "$mlws_stop"
    : >"$MEMORY_LOAD_DIR/memory-load-workers.txt"
    mlws_i=0
    while [ "$mlws_i" -lt "$3" ]; do
        mlws_cpu=""
        if [ "$mlws_pin" = pinned ]; then
            # shellcheck disable=SC2086 # One word per online CPU.
            mlws_cpu=$(printf '%s\n' $mlws_cpus | awk -v i="$mlws_i" '{ c[NR - 1] = $1 } END { print c[i % NR] }')
        fi
        printf '%s %s\n' "$mlws_i" "${mlws_cpu:--}" >>"$MEMORY_LOAD_DIR/memory-load-workers.txt"
        (
            mlww_child=""
            mlww_tree=""
            if [ -n "${mlws_enough:-}" ]; then
                ENOUGH=$mlws_enough
                TIMING_O=${TIMING_O:-0}
                LOOP_O=${LOOP_O:-0}
                export ENOUGH TIMING_O LOOP_O
            fi
            # lmbench forks its benchmark processes, so stop the whole tree;
            # memory_load_workers_stop already signalled it when the stop
            # file exists.
            trap 'if [ -n "$mlww_child" ]; then [ -e "$mlws_stop" ] || mlww_tree=$(process_descendants "$mlww_child" || true); kill "$mlww_child" 2>/dev/null; process_kill_saved TERM "$mlww_tree"; fi; exit 0' TERM
            mlww_end=$(($(get_monotonic_seconds) + mlws_seconds))
            while [ ! -e "$mlws_stop" ] && [ "$(get_monotonic_seconds)" -lt "$mlww_end" ]; do
                case "$mlws_tool" in
                    stress-ng-randlist)
                        set -- stress-ng --randlist 1 --randlist-items "$mlws_items" --randlist-size 64 \
                            --verify --timeout "$mlws_seconds" --metrics-brief
                        ;;
                    lat_mem_rd)
                        set -- lat_mem_rd -t "${mlws_size}M" 16
                        ;;
                    bw_mem)
                        set -- bw_mem "${mlws_size}m" rd
                        ;;
                    *)
                        set -- dd if=/dev/zero of=/dev/null bs="${mlws_size}M" count=16
                        ;;
                esac
                [ -z "$mlws_cpu" ] || set -- taskset -c "$mlws_cpu" "$@"
                "$@" &
                mlww_child=$!
                wait "$mlww_child"
                mlww_rc=$?
                mlww_child=""
                # A status above 128 is the TERM sent by memory_load_workers_stop.
                [ "$mlww_rc" -eq 0 ] || [ "$mlww_rc" -gt 128 ] || exit 1
            done
            exit 0
        ) >"$MEMORY_LOAD_DIR/memory-load-$mlws_i.log" 2>&1 &
        MEMORY_LOAD_PIDS="$MEMORY_LOAD_PIDS $!"
        mlws_i=$((mlws_i + 1))
    done
    return 0
}

# memory_load_workers_stop [status-file]
# Stop the workers memory_load_workers_start left running, with their current
# tool run and every process it forked (lmbench benchmp children that would
# otherwise keep loading memory after their parent is gone), and reap them
# through wait_pids_bounded. One /proc scan saves the whole tree after the
# stop file tells the workers not to start another run, so the load ends
# within one signal round trip. The forked processes get TERM, up to 2 s to exit
# and then KILL; MEMORY_LOAD_LEFTOVER is set to the number still running after
# the TERM wait. Writes "<pid> <status>" lines to [status-file] (default
# <dir>/memory-load-status.txt): 0 for a worker that reached its deadline or
# was stopped, 1 for one whose tool run failed, 124 for one that had to be
# killed. Sets MEMORY_LOAD_FAILED to the number of workers with status 1.
# Returns 1 when a tool run failed.
memory_load_workers_stop() {
    MEMORY_LOAD_FAILED=0
    MEMORY_LOAD_LEFTOVER=0
    [ -n "${MEMORY_LOAD_PIDS:-}" ] || return 0
    mlwt_status=${1:-$MEMORY_LOAD_DIR/memory-load-status.txt}
    : >"$MEMORY_LOAD_DIR/memory-load.stop"
    # shellcheck disable=SC2086 # One word per PID.
    mlwt_tree=$(process_descendants $MEMORY_LOAD_PIDS || true)
    process_kill_saved TERM "$mlwt_tree"
    for mlwt_pid in $MEMORY_LOAD_PIDS; do
        kill -TERM "$mlwt_pid" 2>/dev/null || true
    done
    # shellcheck disable=SC2086 # One word per PID.
    wait_pids_bounded 10 "$mlwt_status" $MEMORY_LOAD_PIDS || true
    mlwt_i=0
    while [ "$mlwt_i" -lt 40 ]; do
        MEMORY_LOAD_LEFTOVER=$(process_saved_alive "$mlwt_tree")
        [ "$MEMORY_LOAD_LEFTOVER" -gt 0 ] || break
        sleep 0.05 2>/dev/null || sleep 1
        mlwt_i=$((mlwt_i + 1))
    done
    [ "$MEMORY_LOAD_LEFTOVER" -eq 0 ] || process_kill_saved KILL "$mlwt_tree"
    MEMORY_LOAD_PIDS=""
    MEMORY_LOAD_FAILED=$(awk '$2 == 1 { n++ } END { print n + 0 }' "$mlwt_status" 2>/dev/null)
    [ "${MEMORY_LOAD_FAILED:-0}" -eq 0 ]
}

# memory_load_throughput [dir]
# Print "runs=<n> MBps=<min>/<median>/<max> aggregate_MBps=<sum> idle=<n>"
# for the lmbench bw_mem runs the last memory_load_workers_start workers
# logged in [dir] (default MEMORY_LOAD_DIR), from the "<size-MB> <MB/s>" lines
# bw_mem reports: the per-run rates, the sum of every worker's median rate
# (the bandwidth the workers drew together) and the number of workers that
# finished no run, so a suite can show the load was really applied when a
# monitor did not react. Returns 1 when no run reported a rate (another tool,
# or no run finished).
memory_load_throughput() {
    mlth_dir=${1:-${MEMORY_LOAD_DIR:-}}
    [ -r "$mlth_dir/memory-load-workers.txt" ] || return 1
    # Only the logs of the last start: a smaller run leaves older logs behind.
    while read -r mlth_w _; do
        mlth_log="$mlth_dir/memory-load-$mlth_w.log"
        [ -r "$mlth_log" ] || continue
        awk -v w="$mlth_w" '
            NF == 2 && $1 ~ /^[0-9]+(\.[0-9]+)?$/ && $2 ~ /^[0-9]+(\.[0-9]+)?$/ { print w, $2; n++ }
            END { if (!n) print w, "-" }
        ' "$mlth_log"
    done <"$mlth_dir/memory-load-workers.txt" | awk '
        function med(arr, c,    a, b, x) {
            for (a = 2; a <= c; a++) {
                x = arr[a]
                for (b = a - 1; b >= 1 && arr[b] > x; b--) arr[b + 1] = arr[b]
                arr[b + 1] = x
            }
            return (c % 2) ? arr[(c + 1) / 2] : (arr[c / 2] + arr[c / 2 + 1]) / 2
        }
        $2 == "-" { idle++; next }
        {
            all[++n] = $2 + 0
            if (!($1 in cnt)) wl[++nw] = $1
            cnt[$1]++
            v[$1, cnt[$1]] = $2 + 0
        }
        END {
            if (!n) exit 1
            for (i = 1; i <= nw; i++) {
                k = wl[i]
                split("", tmp)
                for (j = 1; j <= cnt[k]; j++) tmp[j] = v[k, j]
                sum += med(tmp, cnt[k])
            }
            m = med(all, n)
            printf "runs=%d MBps=%.0f/%.0f/%.0f aggregate_MBps=%.0f idle=%d\n", n, all[1], m, all[n], sum, idle + 0
        }'
}

# memory_load_worker_rates [dir]
# Print one "<i>@cpu<cpu>:<runs>x<median-MBps>" word per worker of the last
# memory_load_workers_start, from <dir>/memory-load-workers.txt and the bw_mem
# rates in its logs, "<i>@cpu<cpu>:0" for a worker that finished no run, so a
# log shows which CPU did not load memory. Returns 1 without a worker list.
memory_load_worker_rates() {
    mlwr_dir=${1:-${MEMORY_LOAD_DIR:-}}
    [ -r "$mlwr_dir/memory-load-workers.txt" ] || return 1
    while read -r mlwr_i mlwr_cpu; do
        [ -n "$mlwr_i" ] || continue
        awk -v w="$mlwr_i" -v c="$mlwr_cpu" '
            NF == 2 && $1 ~ /^[0-9]+(\.[0-9]+)?$/ && $2 ~ /^[0-9]+(\.[0-9]+)?$/ { v[++n] = $2 + 0 }
            END {
                if (!n) {
                    printf "%s@cpu%s:0\n", w, c
                    exit
                }
                for (a = 2; a <= n; a++) {
                    x = v[a]
                    for (b = a - 1; b >= 1 && v[b] > x; b--) v[b + 1] = v[b]
                    v[b + 1] = x
                }
                printf "%s@cpu%s:%dx%.0f\n", w, c, n, (n % 2) ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2
            }
        ' "$mlwr_dir/memory-load-$mlwr_i.log" 2>/dev/null || printf '%s@cpu%s:?\n' "$mlwr_i" "$mlwr_cpu"
    done <"$mlwr_dir/memory-load-workers.txt" | tr '\n' ' ' | sed 's/ $//'
    printf '\n'
}

# memory_load_plan <workers> <size-MiB> [cpu-list]
# Print one line describing a memory load before it starts: the worker count,
# the CPUs they are pinned to ([cpu-list] or all online CPUs), the buffer size
# against the largest CPU cache, and MemAvailable, for the console log.
memory_load_plan() {
    mlp_cpus=${3:-$(get_online_cpus 2>/dev/null | tr '\n' ' ')}
    mlp_cache=$(cpu_cache_largest_kib 2>/dev/null || printf 'unknown')
    mlp_avail=$(awk '/^MemAvailable:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo 2>/dev/null)
    printf '%s worker(s) on CPUs %s, %s MiB buffer each (largest CPU cache %s KiB), MemAvailable %s MiB\n' \
        "$1" "$(printf '%s\n' "$mlp_cpus" | tr ',' ' ' | awk '{ $1 = $1; print }')" "$2" "$mlp_cache" "${mlp_avail:-?}"
}

# memory_pressure_stall_us
# Print the cumulative "some" and "full" memory stall times in microseconds
# from /proc/pressure/memory (PSI) as "<some> <full>", so a suite can show how
# long tasks waited on memory reclaim during a window. Returns 1 when PSI is
# unavailable (CONFIG_PSI, psi=0).
memory_pressure_stall_us() {
    awk '
        $1 == "some" || $1 == "full" {
            for (i = 2; i <= NF; i++) if ($i ~ /^total=/) t[$1] = substr($i, 7)
        }
        END {
            if (t["some"] == "") exit 1
            printf "%s %s\n", t["some"], (t["full"] == "" ? 0 : t["full"])
        }
    ' /proc/pressure/memory 2>/dev/null
}

# memory_pattern_client_run <seconds> <log> <client-arg...>
# Run the bundled memory_pattern_client.py with python3 -I through
# run_with_managed_timeout, in its own session when setsid is installed, so
# the deadline and managed_timeout_cancel_bounded in the caller's cleanup
# also stop the fork child of its copy-on-write step. Its output goes to
# <log> and is replayed as [MPC] lines. The client gets a deadline 30 s
# shorter than <seconds> (at least half of it) to report the phase it
# reached, the managed timeout ends it at <seconds>. Sets MPC_RESULT to its
# last MPC-RESULT line (or the last log line), MPC_MISMATCH to its first
# MPC-MISMATCH line, and MPC_VERDICT to PASS, FAIL, SKIP (size refused,
# python3 missing) or NA (the variant is not enabled in this kernel, or
# anon-thp got no huge page), with MPC_REASON for the caller's result line.
# Returns the client status: 0 PASS, 1 data or RSS FAIL, 2 error, 3 refused,
# 4 not applicable, 124 deadline, 126 client missing from the checkout and
# 127 python3 missing. When the client reports that it could not rename
# itself, its task name is added to MEMORY_TEST_TASK_ERE.
# shellcheck disable=SC2034 # MPC_* and MANAGED_TIMEOUT_USE_SESSION are read elsewhere.
memory_pattern_client_run() {
    MPC_RESULT=""
    MPC_MISMATCH=""
    MPC_VERDICT=FAIL
    MPC_REASON=""
    mpcr_seconds=$1
    mpcr_log=$2
    shift 2
    mpcr_client="$TOOLS/memory_pattern_client.py"
    if ! command -v python3 >/dev/null 2>&1; then
        MPC_VERDICT=SKIP
        MPC_REASON="python3 is not installed; the bundled client $mpcr_client needs it (image: python3)"
        return 127
    fi
    if [ ! -r "$mpcr_client" ]; then
        MPC_REASON="the bundled client $mpcr_client is missing from the checkout"
        return 126
    fi
    mpcr_deadline=$((mpcr_seconds - 30))
    [ "$mpcr_deadline" -ge $((mpcr_seconds / 2)) ] || mpcr_deadline=$((mpcr_seconds / 2))
    [ "$mpcr_deadline" -ge 1 ] || mpcr_deadline=1
    MANAGED_TIMEOUT_USE_SESSION=0
    if command -v setsid >/dev/null 2>&1; then
        MANAGED_TIMEOUT_USE_SESSION=1
    fi
    mpcr_dir=$(dirname "$mpcr_log")
    run_with_managed_timeout "$mpcr_seconds" "$mpcr_dir" mpc \
        python3 -I "$mpcr_client" "$@" --deadline-s "$mpcr_deadline" >"$mpcr_log" 2>&1
    mpcr_rc=$?
    log_file_with_label_escaped MPC "$mpcr_log" 60
    # The client names itself "memory_pattern"; when the kernel refused, its
    # faults carry the interpreter's name, which the health check must know.
    mpcr_comm=$(sed -n 's/^MPC-START .* comm=\([^ ]*\).*/\1/p' "$mpcr_log" 2>/dev/null | head -n 1)
    case "$mpcr_comm" in
        ''|memory_pattern|memory_pattern_) ;;
        *[!A-Za-z0-9._-]*) ;;
        *)
            mpcr_comm_ere=$(printf '%s\n' "$mpcr_comm" | sed 's/[.]/\\./g')
            case "|$MEMORY_TEST_TASK_ERE|" in
                *"|$mpcr_comm_ere|"*) ;;
                *) MEMORY_TEST_TASK_ERE="$MEMORY_TEST_TASK_ERE|$mpcr_comm_ere" ;;
            esac
            ;;
    esac
    MPC_RESULT=$(grep '^MPC-RESULT ' "$mpcr_log" 2>/dev/null | tail -n 1)
    MPC_MISMATCH=$(grep -m 1 '^MPC-MISMATCH ' "$mpcr_log" 2>/dev/null)
    [ -n "$MPC_RESULT" ] || MPC_RESULT=$(read_last_line "$mpcr_log")
    case "$mpcr_rc" in
        0)
            MPC_VERDICT=PASS
            MPC_REASON="$MPC_RESULT"
            ;;
        1)
            MPC_REASON="verification failed: $MPC_RESULT${MPC_MISMATCH:+ $MPC_MISMATCH} (log $mpcr_log)"
            ;;
        3)
            MPC_VERDICT=SKIP
            MPC_REASON="the client refused the size: $MPC_RESULT"
            ;;
        4)
            MPC_VERDICT=NA
            MPC_REASON="not applicable here: $MPC_RESULT"
            ;;
        124)
            MPC_REASON="did not finish within $mpcr_seconds s: ${MPC_RESULT:-killed at the deadline}"
            ;;
        *)
            MPC_REASON="client error rc=$mpcr_rc: $MPC_RESULT (log $mpcr_log)"
            ;;
    esac
    return "$mpcr_rc"
}

# edac_counters_snapshot <output-file>
# Write one "<path> <value>" line for every readable EDAC error counter: the
# ce_count and ue_count of each memory controller
# (/sys/devices/system/edac/mc/mc<N>/) and of each EDAC device instance, such
# as the Qualcomm LLCC banks (/sys/devices/system/edac/qcom-llcc/<instance>/).
# Per-block counters below an instance are left out, because the instance
# total already counts them. Returns 0 when a counter was read, 1 when the
# target exposes none and 2 when <output-file> cannot be written.
edac_counters_snapshot() {
    : >"$1" 2>/dev/null || return 2
    ecs_found=1
    for ecs_file in /sys/devices/system/edac/*/*/ce_count /sys/devices/system/edac/*/*/ue_count; do
        [ -r "$ecs_file" ] || continue
        ecs_value=$(tr -d '[:space:]' <"$ecs_file" 2>/dev/null)
        is_unsigned_number "$ecs_value" || continue
        printf '%s %s\n' "$ecs_file" "$ecs_value" >>"$1" || return 2
        ecs_found=0
    done
    return "$ecs_found"
}

# edac_counters_new_errors <before> <after> <output-file>
# Compare two edac_counters_snapshot files. Writes "<path> <before> <after>"
# to <output-file> for every counter that grew, a counter missing from
# <before> counting from 0, and "<path> <before>" to <output-file>.gone for
# every counter of <before> that <after> no longer has, such as the counters
# of an EDAC device removed or unbound during the test. Sets EDAC_NEW_CE and
# EDAC_NEW_UE to the total growth of the ce_count and ue_count counters and
# EDAC_GONE to the number of counters gone. Returns 0 when a counter grew, 1
# when none did and 2 when a snapshot is unreadable or an output cannot be
# written.
# shellcheck disable=SC2034 # EDAC_NEW_CE, EDAC_NEW_UE and EDAC_GONE are read by callers.
edac_counters_new_errors() {
    EDAC_NEW_CE=0
    EDAC_NEW_UE=0
    EDAC_GONE=0
    [ -r "$1" ] && [ -r "$2" ] || return 2
    : >"$3" 2>/dev/null || return 2
    : >"$3.gone" 2>/dev/null || return 2
    ecne_sum=$(awk -v out="$3" -v gone="$3.gone" '
        FILENAME == ARGV[1] { seen[$1] = $2; next }
        {
            now[$1] = 1
            old = ($1 in seen) ? seen[$1] : 0
            if ($2 + 0 > old + 0) {
                printf "%s %s %s\n", $1, old, $2 > out
                if ($1 ~ /\/ue_count$/) ue += $2 - old
                else ce += $2 - old
            }
        }
        END {
            for (path in seen) {
                if (!(path in now)) {
                    printf "%s %s\n", path, seen[path] > gone
                    lost++
                }
            }
            printf "%d %d %d\n", ce, ue, lost
        }
    ' "$1" "$2") || return 2
    EDAC_NEW_CE=${ecne_sum%% *}
    ecne_sum=${ecne_sum#* }
    EDAC_NEW_UE=${ecne_sum%% *}
    EDAC_GONE=${ecne_sum#* }
    [ "$EDAC_NEW_CE" -gt 0 ] || [ "$EDAC_NEW_UE" -gt 0 ]
}

# Tasks of a CPU memory test, as an extended regex for the task-regex of
# kernel_log_split_faults, matched against a whole task name (comm, at most
# 15 characters): the bundled client, which names itself "memory_pattern"
# (memory_pattern_client_run adds the interpreter's name when it could not),
# memtester and the suite runner. System Python daemons are not test tasks.
# A caller running another tool adds its name before memory_test_health_check.
# shellcheck disable=SC2034 # Read by memory_test_health_check and callers.
MEMORY_TEST_TASK_ERE='memory_pattern_?|memtester|run\.sh'
# The mm kernel threads a memory test drives: page reclaim, THP collapse,
# compaction, KSM merging and the OOM reaper.
# shellcheck disable=SC2034 # Read by memory_test_health_check and callers.
MEMORY_TEST_KTHREAD_ERE='kswapd[0-9:]*|khugepaged|kcompactd[0-9]*|ksmd|oom_reaper'
# Fault blocks raised in mm code, as the module-regex of
# kernel_log_split_faults, whatever task raised them: a WARNING or BUG header
# in mm/ ("WARNING: ... at mm/memory.c:<line>", "kernel BUG at
# mm/huge_memory.c:<line>!"), mm per-CPU work ("Workqueue: mm_percpu_wq
# vmstat_update"), or an Oops whose faulting pc is an mm function. Only the
# "pc :" line names the faulting function: generic page fault, page cache and
# allocator frames further down the stack appear in every driver fault taken
# on a user mapping and in every hung task waiting for I/O, so they are left
# out on purpose.
# shellcheck disable=SC2034 # Read by memory_test_health_check and callers.
MEMORY_TEST_FAULT_ERE=' at mm/|Workqueue: mm_percpu_wq |pc : (zap_|unmap_|copy_page|wp_page|do_anonymous_page|do_swap_page|shmem_|folio_|__?handle_mm_fault|rmqueue|__free_pages|free_pcppages_bulk|get_page_from_freelist|migrate_|compact_|isolate_|rmap_|try_to_unmap|refresh_cpu_vm_stats|lru_add)[a-z_]*\+'
# Kernel log lines that fail a memory test wherever they are raised:
# uncorrectable EDAC/ECC reports ("EDAC MC0: 1 UE ..." from edac_mc,
# "EDAC DEVICE0: UE: ..." from edac_device), memory failure handling, and page
# state and RSS accounting corruption. OOM reports are judged by
# memory_test_kernel_errors.
# shellcheck disable=SC2034 # Read by memory test suites.
MEMORY_TEST_ERROR_ERE='EDAC [^:]*: ([0-9]+ )?UE|EDAC .*[Uu]ncorrect|[Uu]ncorrect(able|ed) (ECC|memory|error)|Memory failure:|BUG: Bad page (state|map)|Bad rss-counter state|non-zero pgtables_bytes'

# memory_test_kernel_errors <kernel-log> <errors-out> <notes-out>
# Write the kernel log lines that fail a CPU memory test to <errors-out>:
# MEMORY_TEST_ERROR_ERE lines, and the OOM reports of a global OOM
# (constraint=CONSTRAINT_NONE, "Out of memory:"), of an OOM invoked by or
# killing a MEMORY_TEST_TASK_ERE task, and of a memcg OOM in the memcg that
# holds the caller's cgroup or that kills a task in it. Lines reported without
# failing go to <notes-out>: the OOM of another cgroup, such as a service
# reaching its own MemoryMax=, corrected EDAC/ECC errors and page allocation
# failures. Returns 0 when an error line was found, 1 when none was and 2
# when <kernel-log> is unreadable or an output cannot be written.
memory_test_kernel_errors() {
    [ -r "$1" ] || return 2
    : >"$2" 2>/dev/null || return 2
    : >"$3" 2>/dev/null || return 2
    grep -E -- "$MEMORY_TEST_ERROR_ERE" "$1" >>"$2" 2>/dev/null
    mtke_cgroup=$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' /proc/self/cgroup 2>/dev/null)
    awk -v tasks="^($MEMORY_TEST_TASK_ERE)\$" -v cgroup="$mtke_cgroup" '
        function own(name) { return name ~ tasks }
        # The memcg that ran out holds the caller: its cgroup or an ancestor.
        function holds(path) {
            return cgroup != "" && cgroup != "/" && path != "" && path != "/" &&
                (cgroup == path || index(cgroup, path "/") == 1)
        }
        # The killed task runs in the caller cgroup or below it.
        function inside(path) {
            return cgroup != "" && cgroup != "/" && (path == cgroup || index(path, cgroup "/") == 1)
        }
        function field(name) {
            if (!match($0, "[,:]" name "=[^,]*")) return ""
            return substr($0, RSTART + length(name) + 2, RLENGTH - length(name) - 2)
        }
        /invoked oom-killer/ {
            name = $0
            sub(/ invoked oom-killer.*/, "", name)
            sub(/.*[][[:space:]]/, "", name)
            print (own(name) ? "F " : "N ") $0
            next
        }
        /oom-kill:/ {
            hit = ($0 ~ /constraint=CONSTRAINT_NONE/) || own(field("task")) ||
                holds(field("oom_memcg")) || inside(field("task_memcg"))
            print (hit ? "F " : "N ") $0
            next
        }
        /Memory cgroup out of memory:/ {
            name = $0
            sub(/^[^(]*\(/, "", name)
            sub(/\).*/, "", name)
            print (own(name) ? "F " : "N ") $0
            next
        }
        /Out of memory/ { print "F " $0 }
    ' "$1" >"$2.oom" 2>/dev/null || return 2
    sed -n 's/^F //p' "$2.oom" >>"$2"
    sed -n 's/^N //p' "$2.oom" >>"$3"
    rm -f "$2.oom"
    grep -E 'EDAC [^:]*: ([0-9]+ )?CE|[Cc]orrected (ECC|memory|error)|[^n][Cc]orrectable (ECC|memory|error)|page allocation failure' \
        "$1" 2>/dev/null | grep -vE -- "$MEMORY_TEST_ERROR_ERE" >>"$3"
    [ -s "$2" ]
}

# memory_test_health_check <mark> <edac-before> <output-dir>
# Check the kernel side of a CPU memory test after it ran. The kernel log
# since kernel_log_mark printed <mark> is saved to
# <output-dir>/kernel-window.log. It covers the whole system, so
# kernel_fault_report counts a fault block only when it is raised in mm code
# (MEMORY_TEST_FAULT_ERE) or by a MEMORY_TEST_TASK_ERE task or
# MEMORY_TEST_KTHREAD_ERE thread; every other block is printed as a
# [KERNEL-OTHER-FAULT] warning and not counted, such as a GPU WARNING raised
# through the page fault path of a compositor or a journal writer hung in
# filemap_fault(). memory_test_kernel_errors adds the failing error and OOM
# lines, replayed as [MEM-KERNEL-FAULT] lines, and the notes, replayed as
# [MEM-KERNEL-NOTE] lines. When <edac-before> is an edac_counters_snapshot
# taken before the test, a second snapshot is compared with it: a new
# uncorrectable error fails, new corrected errors and counters gone since are
# reported. Sets MEMORY_HEALTH_RESULT to PASS or FAIL, or to SKIP when neither
# the kernel log nor an EDAC counter could be read, and MEMORY_HEALTH_DETAIL
# to the reason for the caller's result line. Returns 0 for PASS, 1 for FAIL
# and 2 for SKIP.
# shellcheck disable=SC2034 # MEMORY_HEALTH_* are read by callers.
memory_test_health_check() {
    MEMORY_HEALTH_RESULT=PASS
    MEMORY_HEALTH_DETAIL=""
    mthc_log="$3/kernel-window.log"
    mthc_klog=2
    if kernel_log_since "$1" "$mthc_log" 2>/dev/null; then
        kernel_fault_report "$mthc_log" "$MEMORY_TEST_FAULT_ERE" "$3" \
            "the memory test (its tasks, the mm kernel threads and mm code)" "" \
            "$MEMORY_TEST_TASK_ERE|$MEMORY_TEST_KTHREAD_ERE"
        mthc_blocks=$?
        memory_test_kernel_errors "$mthc_log" "$3/kernel-memory-errors.log" "$3/kernel-memory-notes.log"
        mthc_lines=$?
        log_file_with_label_escaped MEM-KERNEL-NOTE "$3/kernel-memory-notes.log" 10
        if [ "$mthc_blocks" -eq 2 ] || [ "$mthc_lines" -eq 2 ]; then
            mthc_klog=2
        elif [ "$mthc_blocks" -eq 0 ] || [ "$mthc_lines" -eq 0 ]; then
            mthc_klog=0
        else
            mthc_klog=1
        fi
    fi
    case "$mthc_klog" in
        0)
            log_file_with_label_escaped MEM-KERNEL-FAULT "$3/kernel-memory-errors.log" 40
            mthc_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$3/kernel-faults.log" 2>/dev/null)
            [ -n "$mthc_first" ] || mthc_first=$(head -n 1 "$3/kernel-memory-errors.log")
            mthc_first=$(printf '%s\n' "$mthc_first" | cut -c1-240 | sed 's/<LAVA_/< LAVA_/g')
            MEMORY_HEALTH_RESULT=FAIL
            MEMORY_HEALTH_DETAIL="kernel logged memory faults during the test: $mthc_first (artifacts $3/kernel-faults.log, $3/kernel-memory-errors.log)"
            ;;
        1)
            MEMORY_HEALTH_DETAIL="no fault in mm code or in the test's tasks, uncorrectable EDAC/ECC error, bad page, bad RSS counter or OOM of the test in the kernel log during the test"
            ;;
        *)
            MEMORY_HEALTH_DETAIL="kernel log unreadable, faults during the test were not checked"
            ;;
    esac
    mthc_edac=unavailable
    if [ -s "${2:-}" ]; then
        edac_counters_snapshot "$3/edac-after.txt"
        if [ "$?" -le 1 ]; then
            edac_counters_new_errors "$2" "$3/edac-after.txt" "$3/edac-new.txt"
            log_file_with_label EDAC-NEW "$3/edac-new.txt" 20
            mthc_edac="ce+$EDAC_NEW_CE ue+$EDAC_NEW_UE over $(awk 'END { print NR }' "$2") counters"
            if [ "${EDAC_GONE:-0}" -gt 0 ]; then
                log_warn "$EDAC_GONE EDAC counter(s) disappeared during the test (EDAC device removed or unbound), see $3/edac-new.txt.gone"
                log_file_with_label EDAC-GONE "$3/edac-new.txt.gone" 20
                mthc_edac="$mthc_edac, $EDAC_GONE gone"
            fi
            if [ "$EDAC_NEW_UE" -gt 0 ]; then
                MEMORY_HEALTH_RESULT=FAIL
                MEMORY_HEALTH_DETAIL="$EDAC_NEW_UE new uncorrectable EDAC error(s) during the test, see $3/edac-new.txt; $MEMORY_HEALTH_DETAIL"
            elif [ "$EDAC_NEW_CE" -gt 0 ]; then
                log_warn "$EDAC_NEW_CE new corrected EDAC error(s) during the test, see $3/edac-new.txt"
            fi
        fi
    fi
    MEMORY_HEALTH_DETAIL="$MEMORY_HEALTH_DETAIL; EDAC counters: $mthc_edac"
    if [ "$MEMORY_HEALTH_RESULT" = PASS ] && [ "$mthc_klog" -eq 2 ] && [ "$mthc_edac" = unavailable ]; then
        MEMORY_HEALTH_RESULT=SKIP
        return 2
    fi
    [ "$MEMORY_HEALTH_RESULT" = PASS ]
}

# memtester_run <seconds> <log-file> <size-mib> [failure-lines]
# Run "memtester <size-mib>M 1" through run_with_managed_timeout, its stdout
# and stderr to <log-file>. MEMTESTER_TEST_MASK is unset in the calling
# shell, so every test of the build runs. memtester prints one FAILURE line
# per mismatching word, so a stuck data line over a large buffer would write
# millions of lines: when setsid is installed, the run goes through a filter
# in its own session that keeps the first [failure-lines] (default 64)
# FAILURE lines, ends the log with "MEMTESTER-FAILURE-LINES-DROPPED <n>" and
# records the exit status as "MEMTESTER-EXIT <rc>"; without setsid, memtester
# runs directly and the log is trimmed the same way afterwards. Sets
# MEMTESTER_RC to memtester's exit status, 124 when the bound ended it, 125
# when the status was lost. Returns MEMTESTER_RC.
# shellcheck disable=SC2034 # MEMTESTER_RC and MANAGED_TIMEOUT_USE_SESSION are read elsewhere.
memtester_run() {
    MEMTESTER_RC=""
    unset MEMTESTER_TEST_MASK
    mtr_dir=$(dirname "$2")
    mtr_cap=${4:-64}
    # Keep the first <cap> FAILURE lines and the stdout text before a dropped
    # one, which can hold the name of the test that failed.
    # shellcheck disable=SC2016 # An awk program, expanded by awk.
    mtr_awk='
        /^MEMTESTER-EXIT / { print; fflush(); next }
        /FAILURE/ {
            n = split($0, parts, "FAILURE") - 1
            if (kept >= cap) {
                dropped += n
                pre = substr($0, 1, index($0, "FAILURE") - 1)
                if (pre ~ /[^[:space:]]/) print pre
                next
            }
            kept += n
        }
        { print; fflush() }
        END { if (dropped > 0) printf "MEMTESTER-FAILURE-LINES-DROPPED %d (the first %d kept)\n", dropped, cap }
    '
    if command -v setsid >/dev/null 2>&1; then
        MANAGED_TIMEOUT_USE_SESSION=1
        # shellcheck disable=SC2016 # Expanded by the inner shell.
        run_with_managed_timeout "$1" "$mtr_dir" memtester sh -c '
            { memtester "${1}M" 1 2>&1; printf "\nMEMTESTER-EXIT %s\n" "$?"; } | awk -v cap="$2" "$3"
        ' sh "$3" "$mtr_cap" "$mtr_awk" >"$2" 2>&1
        MEMTESTER_RC=$?
        if [ "$MEMTESTER_RC" -ne 124 ]; then
            MEMTESTER_RC=$(sed -n 's/^MEMTESTER-EXIT \([0-9]*\)$/\1/p' "$2" | tail -n 1)
            [ -n "$MEMTESTER_RC" ] || MEMTESTER_RC=125
        fi
    else
        MANAGED_TIMEOUT_USE_SESSION=0
        run_with_managed_timeout "$1" "$mtr_dir" memtester memtester "${3}M" 1 >"$2" 2>&1
        MEMTESTER_RC=$?
        awk -v cap="$mtr_cap" "$mtr_awk" "$2" >"$2.trim" 2>/dev/null && mv "$2.trim" "$2"
    fi
    return "$MEMTESTER_RC"
}

# memtester_log_verdict <log-file> [summary-file] [required-tests]
# Summarise a memtester run. memtester prints the requested size ("want <N>MB
# (<bytes> bytes)") and the size it allocated and locked ("got  <N>MB
# (<bytes> bytes)", the last such line): it shrinks the buffer page by page
# when malloc fails, and when mlock fails with ENOMEM or EAGAIN (RLIMIT_MEMLOCK
# below the size without CAP_IPC_LOCK); with EPERM it tests the full size
# unlocked. It then prints every test name and, after a progress display drawn
# with backspaces, "ok" when the test passed; a mismatch prints "FAILURE: ..."
# on stderr; a finished run ends with "Done.". Prints "tests=<n> ok=<n>
# failures=<n> done=<0|1> lock=<state> want_bytes=<n> tested_bytes=<n>" and,
# when a mismatch was reported, a line "first_failure=<text>", and when a
# test named in [required-tests] ("|"-separated names) did not pass, a line
# "missing=<name>, <name>". FAILURE lines dropped by memtester_run count. With
# [summary-file], writes there one "<test name>: ok|not ok" line per test and
# the FAILURE lines, without the progress display. Returns 1 when a FAILURE
# line was printed or a test did not end with "ok" (whatever the size), 2
# when the log holds no finished run (killed, or memtester did not start), 3
# when a finished run passed on fewer bytes than requested, 4 when it passed
# on the full size without a required test, and 0 otherwise.
memtester_log_verdict() {
    [ -r "$1" ] || return 2
    if [ -n "${2:-}" ]; then
        : >"$2" 2>/dev/null || return 2
    fi
    tr -d '\b' <"$1" | awk -v summary="${2:-}" -v required="${3:-}" '
        /^MEMTESTER-FAILURE-LINES-DROPPED [0-9]+/ { failures += $2; next }
        /FAILURE/ {
            n = split($0, parts, "FAILURE")
            failures += n - 1
            text = substr($0, index($0, "FAILURE"))
            gsub(/[[:cntrl:]]/, "", text)
            if (first == "") first = text
            if (summary != "") print text > summary
        }
        /^want [0-9]+MB \([0-9]+ bytes\)/ {
            s = $0; sub(/^want [0-9]+MB \(/, "", s); sub(/ bytes.*/, "", s); want = s
        }
        /^got +[0-9]+MB \([0-9]+ bytes\)/ {
            s = $0; sub(/^got +[0-9]+MB \(/, "", s); sub(/ bytes.*/, "", s); got = s
        }
        /trying mlock/ {
            lock = ($0 ~ /locked\./) ? "locked" : "unlocked"
        }
        /^Loop [0-9]+/ { inloop = 1; next }
        /^Done\./ { done = 1 }
        inloop && /^  [A-Za-z0-9][A-Za-z0-9 -]*:/ {
            tests++
            line = $0
            sub(/[[:space:]]+$/, "", line)
            name = substr(line, 3, index(line, ":") - 3)
            sub(/[[:space:]]+$/, "", name)
            passed = (line ~ /ok$/)
            if (passed) { ok++; good[name] = 1 }
            if (summary != "") print substr(line, 1, index(line, ":")) " " (passed ? "ok" : "not ok") > summary
        }
        END {
            printf "tests=%d ok=%d failures=%d done=%d lock=%s want_bytes=%s tested_bytes=%s\n", tests, ok, failures, done, (lock == "" ? "unknown" : lock), (want == "" ? "unknown" : want), (got == "" ? "unknown" : got)
            if (first != "") printf "first_failure=%s\n", first
            missing = ""
            n = split(required, names, "|")
            for (i = 1; i <= n; i++)
                if (names[i] != "" && !(names[i] in good)) {
                    sep = (missing == "") ? "" : ", "
                    missing = missing sep names[i]
                }
            if (missing != "") printf "missing=%s\n", missing
            if (failures > 0 || (done && ok < tests)) exit 1
            if (!done || tests == 0) exit 2
            if (want == "" || got == "" || got + 0 < want + 0) exit 3
            if (missing != "") exit 4
            exit 0
        }
    '
}

# file_read_batch_ns <file> <count> [<expected-first-line>]
# Read <file> <count> times in one awk process. Each read opens the file,
# reads it to the end through buffered getline (one read() of the contents
# and one at end of file, as any reader does) and closes it, so the batch
# times the kernel open, read and release path rather than the one-byte
# read() calls of the shell read builtin. Sets FILE_READ_BATCH_NS to the
# elapsed nanoseconds from get_clock_ns around the awk process and
# FILE_READ_LAST_VALUE to the first line of the last read, empty when that
# read failed. With <expected-first-line>, FILE_READ_MISMATCHES counts the
# reads whose first line differs from it as a string, failed reads
# included, otherwise it is empty. A count of 0 measures the clock and awk
# start-up overhead alone, for subtraction. Call it directly, not in a
# command substitution, so the variables reach the caller. Returns 1 when
# the clock is unavailable.
# shellcheck disable=SC2317,SC2034
file_read_batch_ns() {
    FILE_READ_BATCH_NS=""
    FILE_READ_LAST_VALUE=""
    FILE_READ_MISMATCHES=""
    frb_check=0
    [ "$#" -ge 3 ] && frb_check=1
    frb_out=$(
        get_clock_ns || exit 1
        FRB_WANT=${3:-} awk -v f="$1" -v n="$2" -v chk="$frb_check" '
            BEGIN {
                want = ENVIRON["FRB_WANT"] ""
                v = ""
                bad = 0
                for (i = 0; i < n; i++) {
                    first = 1
                    v = ""
                    while ((getline line < f) > 0) {
                        if (first) {
                            v = line
                            first = 0
                        }
                    }
                    close(f)
                    if (chk && (v "") != want) bad++
                }
                print v
                print bad
            }
        ' </dev/null
        get_clock_ns || exit 1
    ) || return 1
    frb_t0=$(printf '%s\n' "$frb_out" | sed -n 1p)
    frb_t1=$(printf '%s\n' "$frb_out" | sed -n '$p')
    is_unsigned_number "$frb_t0" && is_unsigned_number "$frb_t1" || return 1
    FILE_READ_LAST_VALUE=$(printf '%s\n' "$frb_out" | sed -n 2p)
    [ "$frb_check" -eq 1 ] && FILE_READ_MISMATCHES=$(printf '%s\n' "$frb_out" | sed -n 3p)
    FILE_READ_BATCH_NS=$((frb_t1 - frb_t0))
}

# clock_ns_resolution
# Print "ns" when date +%s%N gives nanoseconds, so get_clock_ns is precise,
# or "cs" when get_clock_ns falls back to /proc/uptime (10 ms resolution).
# shellcheck disable=SC2317
clock_ns_resolution() {
    cnr_value=$(date +%s%N 2>/dev/null || true)
    case "$cnr_value" in
        ''|*[!0-9]*) printf 'cs\n' ;;
        *) printf 'ns\n' ;;
    esac
}

# system_resource_growth <before> <after> <max-file-handles> <max-tasks> <max-slab-kB> <max-kernel-kB> [<max-sunreclaim-kB>]
# Compare two system_resource_snapshot lines and print one line per counter
# whose growth exceeds its limit, as "<counter> <before> -> <after> (limit +<n>)".
# File handles, tasks, slab_kb and kernel_kb are judged against their
# limits. An empty or "-" limit leaves that counter unjudged, for a caller
# that only reports it. sunreclaim_kb is judged only when the optional
# seventh limit is given. MemAvailable is not judged: it also falls when
# page cache or unrelated processes grow. A judged counter unreadable in
# either snapshot is reported as "<counter> unreadable".
# Returns 1 when anything was printed.
# shellcheck disable=SC2317
system_resource_growth() {
    printf '%s\n%s\n' "$1" "$2" | awk -v lfh="$3" -v lth="$4" -v lsl="$5" -v lkm="$6" -v lsu="${7:-}" '
        {
            for (f = 1; f <= NF; f++) {
                if (split($f, kv, "=") == 2) v[NR, kv[1]] = kv[2]
            }
        }
        END {
            split("file_handles tasks slab_kb kernel_kb sunreclaim_kb", name, " ")
            lim[1] = lfh; lim[2] = lth; lim[3] = lsl; lim[4] = lkm; lim[5] = lsu
            bad = 0
            for (i = 1; i <= 5; i++) {
                # An empty or "-" limit reports the counter without judging it.
                if (lim[i] == "" || lim[i] == "-") continue
                b = v[1, name[i]]; a = v[2, name[i]]
                if (b !~ /^[0-9]+$/ || a !~ /^[0-9]+$/) {
                    printf "%s unreadable\n", name[i]
                    bad = 1
                    continue
                }
                if (a - b > lim[i] + 0) {
                    printf "%s %s -> %s (limit +%s)\n", name[i], b, a, lim[i]
                    bad = 1
                }
            }
            exit bad
        }
    '
}

# system_resource_summary <before> <after>
# Print "file_handles A -> B, tasks A -> B, slab_kb A -> B, kernel_kb A -> B"
# from two system_resource_snapshot lines, the counters system_resource_growth
# judges.
# shellcheck disable=SC2317
system_resource_summary() {
    srsu_out=""
    for srsu_f in file_handles tasks slab_kb kernel_kb; do
        srsu_out="$srsu_out${srsu_out:+, }$srsu_f $(system_resource_field "$1" "$srsu_f") -> $(system_resource_field "$2" "$srsu_f")"
    done
    printf '%s\n' "$srsu_out"
}

# system_resource_slope <counter> <series-file>
# Fit a kB counter of system_resource_snapshot lines, such as sunreclaim_kb,
# against a work count by least squares and print "<bytes per count>
# <samples> <count span>". <series-file> holds one "<count> <snapshot>" line
# per sample, for example the line cycles done when the snapshot was taken.
# A slope judges steady growth over many samples, which a comparison of two
# snapshots cannot separate from the noise of other kernel users. Samples
# whose counter is unreadable are skipped. Returns 1 when fewer than 3
# samples remain or their counts do not differ.
# shellcheck disable=SC2317
system_resource_slope() {
    awk -v c="$1" '
        $1 ~ /^[0-9]+$/ {
            for (f = 2; f <= NF; f++) {
                if (split($f, kv, "=") == 2 && kv[1] == c && kv[2] ~ /^[0-9]+$/) {
                    n++
                    x[n] = $1
                    y[n] = kv[2] * 1024
                    sx += x[n]
                    sy += y[n]
                    break
                }
            }
        }
        END {
            if (n < 3) exit 1
            mx = sx / n
            my = sy / n
            for (i = 1; i <= n; i++) {
                sxx += (x[i] - mx) * (x[i] - mx)
                sxy += (x[i] - mx) * (y[i] - my)
            }
            if (sxx <= 0) exit 1
            lo = x[1]; hi = x[1]
            for (i = 2; i <= n; i++) {
                if (x[i] < lo) lo = x[i]
                if (x[i] > hi) hi = x[i]
            }
            printf "%.1f %d %d\n", sxy / sxx, n, hi - lo
        }' "$2"
}

# system_resource_series_from <series-file> <from-count> <out-file>
# Select the part of a series of "<count> <system_resource_snapshot>" lines,
# in increasing count, that starts at the last sample taken at or before
# <from-count>, for example the second half of a stability run. Writes that
# sample and every later one to <out-file> and prints the start sample.
# Lines whose count is not a number, such as "end", are ignored. Returns 1
# when no sample is at or before <from-count>.
# shellcheck disable=SC2317
system_resource_series_from() {
    awk -v from="$2" -v out="$3" '
        $1 ~ /^[0-9]+$/ { n++; c[n] = $1; line[n] = $0 }
        END {
            s = 0
            for (i = 1; i <= n; i++) if (c[i] + 0 <= from + 0) s = i
            printf "" > out
            if (!s) exit 1
            for (i = s; i <= n; i++) print line[i] > out
            print line[s]
        }' "$1"
}

# system_resource_step_rate <counter> <series-file>
# Print "<median> <trimmed mean> <intervals> <count span>" for a kB counter
# of a "<count> <system_resource_snapshot>" series, such as sunreclaim_kb,
# in bytes per count. The median is taken over consecutive samples of the
# counter increment divided by the count increment. The trimmed mean is the
# growth per count of all intervals but the one with the largest rate. A
# single step of another kernel user changes one interval and neither
# statistic, while a leak raises the median when it shows in most
# intervals and the trimmed mean when it shows in more than one. A second
# step of another kernel user does enter the trimmed mean. Samples with an
# unreadable counter (not an unsigned number, such as -1) are skipped and
# do not count as intervals. Returns 1 when fewer than 2 intervals remain.
# shellcheck disable=SC2317
system_resource_step_rate() {
    awk -v c="$1" '
        $1 ~ /^[0-9]+$/ {
            for (f = 2; f <= NF; f++) {
                if (split($f, kv, "=") == 2 && kv[1] == c) {
                    if (kv[2] !~ /^[0-9]+$/) break
                    if (have && $1 > px) {
                        n++
                        dy[n] = (kv[2] - py) * 1024
                        dx[n] = $1 - px
                        r[n] = dy[n] / dx[n]
                        sy += dy[n]
                        span += dx[n]
                    }
                    if (!have || $1 > px) {
                        px = $1
                        py = kv[2]
                    }
                    have = 1
                    break
                }
            }
        }
        END {
            if (n < 2) exit 1
            top = 1
            for (i = 2; i <= n; i++) if (r[i] > r[top]) top = i
            trim = (sy - dy[top]) / (span - dx[top])
            for (i = 1; i <= n; i++) s[i] = r[i]
            for (i = 2; i <= n; i++) {
                v = s[i]
                for (j = i - 1; j >= 1 && s[j] > v; j--) s[j + 1] = s[j]
                s[j + 1] = v
            }
            m = (n % 2) ? s[(n + 1) / 2] : (s[n / 2] + s[n / 2 + 1]) / 2
            printf "%.1f %.1f %d %d\n", m, trim, n, span
        }' "$2"
}

# system_resource_trend_growth <counter> <series-file> <limit-kB> [unit]
# Judge the trend of a kB counter of a "<count> <system_resource_snapshot>"
# series, such as kernel_kb or sunreclaim_kb sampled after every cycle of a
# stability test. The median and the trimmed mean of its increments per
# count (system_resource_step_rate) are scaled over the count span of the
# series, and the growth is steady when both exceed <limit-kB>. A single
# low or high sample changes at most two increments, one up and one down,
# and raises neither statistic, while a leak in every count raises both.
# Prints "median <m> and trimmed mean <t> kB per <unit>, <M> and <T> kB over
# <span> <unit>s (<n> increments)", [unit] defaulting to "count", such as
# "cycle" or "iteration". Returns 0 within the limit, 1 for steady
# growth, 2 when fewer than 2 increments are readable and 3 for an invalid
# limit.
# shellcheck disable=SC2317
system_resource_trend_growth() {
    is_unsigned_number "${3:-}" || return 3
    srtg_rate=$(system_resource_step_rate "$1" "$2") || return 2
    printf '%s\n' "$srtg_rate" | awk -v l="$3" -v u="${4:-count}" '
        {
            m = $1 * $4 / 1024
            t = $2 * $4 / 1024
            printf "median %.0f and trimmed mean %.0f kB per %s, %.0f and %.0f kB over %d %ss (%d increments)\n", $1 / 1024, $2 / 1024, u, m, t, $4, u, $3
            exit (m > l + 0 && t > l + 0) ? 1 : 0
        }'
}

# system_resource_series_count_rate <series-file>
# Print the counts per second, with three decimals, of a "<count>
# <system_resource_snapshot> mono_ms=<get_monotonic_ms>" series, from its
# first to its last numbered sample with a mono_ms field, for example
# iterations per second to turn a system_resource_step_rate per count into
# a rate per second. Returns 1 when fewer than two such samples exist or no
# time passed between them.
# shellcheck disable=SC2317
system_resource_series_count_rate() {
    awk '
        $1 ~ /^[0-9]+$/ {
            for (f = 2; f <= NF; f++) {
                if ($f ~ /^mono_ms=[0-9]+$/) {
                    ms = substr($f, 9) + 0
                    if (!n++) { c0 = $1; m0 = ms }
                    c1 = $1
                    m1 = ms
                    break
                }
            }
        }
        END {
            if (n < 2 || m1 <= m0) exit 1
            printf "%.3f\n", (c1 - c0) * 1000 / (m1 - m0)
        }' "$1"
}

# system_resource_series_field <series-file> <counter>
# Print one counter of a "<count> <system_resource_snapshot>" series on one
# line, as "<count>:<value>" pairs, for the console log of a stability run.
# shellcheck disable=SC2317
system_resource_series_field() {
    awk -v c="$2" '
        $1 ~ /^[0-9]+$/ {
            for (f = 2; f <= NF; f++) {
                if (split($f, kv, "=") == 2 && kv[1] == c) {
                    out = out sep $1 ":" kv[2]
                    sep = " "
                    break
                }
            }
        }
        END { print out }' "$1"
}

# cpu_load_start <cpu>...
# Start one busy-loop process per listed CPU, pinned with taskset when it is
# available, and append the PIDs to CPU_LOAD_PIDS. Stop them with
# cpu_load_stop. Returns 1 when a loop could not be started.
# shellcheck disable=SC2317
cpu_load_start() {
    for cls_cpu in "$@"; do
        if command -v taskset >/dev/null 2>&1; then
            taskset -c "$cls_cpu" sh -c 'while :; do :; done' >/dev/null 2>&1 &
        else
            sh -c 'while :; do :; done' >/dev/null 2>&1 &
        fi
        CPU_LOAD_PIDS="${CPU_LOAD_PIDS:-} $!"
    done
    for cls_pid in $CPU_LOAD_PIDS; do
        kill -0 "$cls_pid" 2>/dev/null || return 1
    done
    return 0
}

# cpu_load_stop
# Stop and reap every process started by cpu_load_start. Safe to call twice.
# shellcheck disable=SC2317
cpu_load_stop() {
    for cls_pid in ${CPU_LOAD_PIDS:-}; do
        kill "$cls_pid" 2>/dev/null || true
        wait "$cls_pid" 2>/dev/null || true
    done
    CPU_LOAD_PIDS=""
}

# block_read_load_start <device-node> <sysfs-block-dir>
# Start one background reader that keeps the device's DMA path busy until
# block_read_load_stop: after a 1 MiB probe read, dd reads 4 MiB at offsets
# stepping through the whole device, with iflag=direct when dd supports it so
# that every read is a device transfer rather than a page cache hit. The
# reader exits when a read fails, so block_read_load_verify sees it stopped.
# Read-only. Sets
# BLOCK_READ_LOAD_MODE to direct or buffered and appends the PID to
# BLOCK_READ_LOAD_PIDS. Returns 1 when the device cannot be read or is
# smaller than 64 MiB, and 3 for bad input.
# shellcheck disable=SC2317,SC2034
block_read_load_start() {
    [ -b "${1:-}" ] && [ -d "${2:-}" ] || return 3
    brls_sectors=$(cat "$2/size" 2>/dev/null)
    is_unsigned_number "$brls_sectors" || return 1
    brls_span=$((brls_sectors / 2048 - 4))
    [ "$brls_span" -ge 60 ] || return 1
    if dd if="$1" of=/dev/null bs=1M count=1 iflag=direct >/dev/null 2>&1; then
        BLOCK_READ_LOAD_MODE=direct
        brls_flag=iflag=direct
    elif dd if="$1" of=/dev/null bs=1M count=1 >/dev/null 2>&1; then
        BLOCK_READ_LOAD_MODE=buffered
        brls_flag=""
    else
        return 1
    fi
    (
        brls_offset=0
        while :; do
            # shellcheck disable=SC2086 # Empty or one dd operand.
            dd if="$1" of=/dev/null bs=1M count=4 skip="$brls_offset" $brls_flag >/dev/null 2>&1 || exit 1
            brls_offset=$(( (brls_offset + 4) % brls_span ))
        done
    ) &
    BLOCK_READ_LOAD_PIDS="${BLOCK_READ_LOAD_PIDS:-} $!"
    return 0
}

# block_read_load_stop
# Stop and reap every reader started by block_read_load_start. Safe to call
# twice.
# shellcheck disable=SC2317
block_read_load_stop() {
    for brlp_pid in ${BLOCK_READ_LOAD_PIDS:-}; do
        kill "$brlp_pid" 2>/dev/null || true
        wait "$brlp_pid" 2>/dev/null || true
    done
    BLOCK_READ_LOAD_PIDS=""
}

# block_device_read_sectors <sysfs-block-dir>
# Print the sectors read counter (third field of <sysfs-block-dir>/stat).
# Returns 1 when it is unreadable.
# shellcheck disable=SC2317
block_device_read_sectors() {
    bdrs_value=$(awk '{ print $3; exit }' "${1:-}/stat" 2>/dev/null)
    is_unsigned_number "$bdrs_value" || return 1
    printf '%s\n' "$bdrs_value"
}

# block_read_load_verify <sysfs-block-dir> <sectors-before> [min-MiB]
# Check, while the load still runs, that the readers started by
# block_read_load_start are alive and that the device read counter grew by
# at least <min-MiB> (default 8, two loop reads) since <sectors-before>, a
# block_device_read_sectors value taken after block_read_load_start
# returned, so the probe read is not counted. Sets BLOCK_READ_LOAD_READ_MIB.
# Returns 0 when both hold, 1 when no reader is running, 2 when the counter
# grew less, and 3 when the counter is unreadable or the input is invalid.
# shellcheck disable=SC2317,SC2034
block_read_load_verify() {
    BLOCK_READ_LOAD_READ_MIB=""
    is_unsigned_number "${2:-}" || return 3
    brlv_min=${3:-8}
    is_unsigned_number "$brlv_min" || return 3
    brlv_after=$(block_device_read_sectors "${1:-}") || return 3
    BLOCK_READ_LOAD_READ_MIB=$(( (brlv_after - $2) / 2048 ))
    [ -n "${BLOCK_READ_LOAD_PIDS:-}" ] || return 1
    for brlv_pid in $BLOCK_READ_LOAD_PIDS; do
        kill -0 "$brlv_pid" 2>/dev/null || return 1
    done
    [ $((brlv_after - $2)) -ge $((brlv_min * 2048)) ] || return 2
    return 0
}

# text_file_diff <old-file> <new-file>
# Print the differences between two text files with diff when the image has
# it, otherwise the lines only in <old-file> prefixed "< " and the lines only
# in <new-file> prefixed "> ", so a caller always has evidence to log.
# shellcheck disable=SC2317
text_file_diff() {
    if command -v diff >/dev/null 2>&1; then
        diff "$1" "$2"
        return 0
    fi
    awk 'FNR == NR { old[$0]++; next } { new[$0]++; if (!(($0) in old)) print "> " $0 }
        END { for (l in old) if (!(l in new)) print "< " l }' "$1" "$2"
    return 0
}

# worker_barrier_create <fifo-path>
# Create a start barrier for background workers: a FIFO that this shell keeps
# open read-write on file descriptor 9, so workers never block opening it.
# Workers call worker_barrier_wait and stay blocked until
# worker_barrier_release writes one line per worker, which starts them
# together. Returns 1 when the FIFO cannot be created or opened.
# shellcheck disable=SC2317
worker_barrier_create() {
    rm -f "$1" 2>/dev/null
    mkfifo "$1" 2>/dev/null || return 1
    exec 9<>"$1" || return 1
    WORKER_BARRIER_FIFO=$1
}

# worker_barrier_wait
# Block a worker until worker_barrier_release starts it.
# shellcheck disable=SC2317,SC2034
worker_barrier_wait() {
    IFS= read -r wbw_go <"$WORKER_BARRIER_FIFO"
}

# worker_barrier_release <count>
# Start <count> workers waiting in worker_barrier_wait.
# shellcheck disable=SC2317
worker_barrier_release() {
    wbr_i=0
    wbr_lines=""
    while [ "$wbr_i" -lt "$1" ]; do
        wbr_lines="$wbr_lines
"
        wbr_i=$((wbr_i + 1))
    done
    printf '%s' "$wbr_lines" >&9
}

# worker_barrier_close
# Close and remove the barrier FIFO. Safe to call twice.
# shellcheck disable=SC2317
worker_barrier_close() {
    [ -n "${WORKER_BARRIER_FIFO:-}" ] || return 0
    exec 9>&-
    rm -f "$WORKER_BARRIER_FIFO" 2>/dev/null
    WORKER_BARRIER_FIFO=""
}

# worker_time_window <time-file>...
# Read "<start> <end>" in seconds (for example /proc/uptime values) from the
# first line of every worker time file and print
#   "<workers> <last-start> <first-end> <common-window> <min-runtime> <max-runtime> <start-spread>"
# with two decimals. common-window is first-end less last-start, the time
# during which every worker was running (0 or less when some workers never
# ran together), and start-spread is the latest less the earliest start.
# Returns 1 when no file is given or a file is unreadable or has no numeric
# start and end.
# shellcheck disable=SC2317
worker_time_window() {
    [ "$#" -gt 0 ] || return 1
    for wtw_file in "$@"; do
        [ -r "$wtw_file" ] || return 1
    done
    awk -v want="$#" '
        FNR == 1 {
            files++
            if ($1 !~ /^[0-9]+(\.[0-9]+)?$/ || $2 !~ /^[0-9]+(\.[0-9]+)?$/) {
                bad = 1
                next
            }
            s = $1 + 0
            e = $2 + 0
            if (files == 1 || s > ls) ls = s
            if (files == 1 || s < fs) fs = s
            if (files == 1 || e < fe) fe = e
            if (files == 1 || e - s < mind) mind = e - s
            if (files == 1 || e - s > maxd) maxd = e - s
        }
        END {
            if (bad || files != want) exit 1
            printf "%d %.2f %.2f %.2f %.2f %.2f %.2f\n", files, ls, fe, fe - ls, mind, maxd, ls - fs
        }
    ' "$@"
}

# kernel_log_new_errors <before-dir> <after-dir> <module-regex> <output> [fault-regex]
# Report kernel errors logged since a baseline. <before-dir> holds a
# scan_dmesg_errors capture taken before the operation with the same module
# and fault regexes. This captures <after-dir> and writes to <output> the
# module error lines and the fault splats attributed to <fault-regex> (default
# <module-regex>) through their header or stack symbols that are not in the
# baseline. Splats from unrelated subsystems are not reported.
# Returns: 0 new errors found, 1 clean, 2 the kernel log is unavailable, so a
# clean result cannot be claimed.
# shellcheck disable=SC2317
kernel_log_new_errors() {
    scan_dmesg_errors "$2" "$3" "" "${5:-$3}" >/dev/null 2>&1 || true
    [ "${DMESG_ACCESS_STATUS:-unavailable}" = available ] || return 2
    : >"$4" || return 2
    if [ -s "$1/dmesg_errors.log" ]; then
        grep -vxFf "$1/dmesg_errors.log" "$2/dmesg_errors.log" >>"$4" 2>/dev/null || true
    else
        cat "$2/dmesg_errors.log" >>"$4" 2>/dev/null || true
    fi
    [ -s "$4" ] && return 0
    return 1
}

# kernel_log_record_new_errors <before-dir> <after-dir> <module-regex> <output> <label> [line-regex] [fault-regex]
# Record the kernel log verdict of a test step with test_result_record,
# using kernel_log_new_errors against the scan_dmesg_errors baseline in
# <before-dir>: FAIL with the first new error and the new error lines in the
# console log, PASS when none was logged, or WARN and SKIP when the kernel
# log is unavailable, because a clean log cannot be claimed. <label> names
# the step, as in "during <label>". Lines matching [line-regex] that were
# logged since the baseline also FAIL, for messages the error patterns do
# not match, such as a pr_crit without "error"; pass "" to skip it while
# giving [fault-regex], which is forwarded to kernel_log_new_errors to
# attribute fault splats (default <module-regex>). Returns the
# kernel_log_new_errors status: 0 new errors, 1 clean, 2 unavailable.
# shellcheck disable=SC2317
kernel_log_record_new_errors() {
    kernel_log_new_errors "$1" "$2" "$3" "$4" "${7:-$3}"
    klrne_rc=$?
    if [ "$klrne_rc" -ne 2 ] && [ -n "${6:-}" ] &&
       kernel_log_select_lines "$2/dmesg_snapshot.log" "$6" "$1/dmesg_snapshot.log" >>"$4"; then
        klrne_rc=0
    fi
    case "$klrne_rc" in
        0)
            log_file_with_label "kernel" "$4" 20
            test_result_record FAIL "New kernel errors during $5: $(head -n 1 "$4")"
            ;;
        1)
            test_result_record PASS "No new kernel errors or faults were logged during $5"
            ;;
        *)
            log_warn "Kernel log unavailable after $5: DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown} provider=${DMESG_ACCESS_PROVIDER:-none} rc=${DMESG_ACCESS_RC:-unknown}, see $2/dmesg_access.log"
            test_result_record SKIP "The kernel log is unavailable (DMESG_ACCESS_STATUS=${DMESG_ACCESS_STATUS:-unknown}), new kernel errors during $5 cannot be checked"
            ;;
    esac
    return "$klrne_rc"
}

# kernel_log_device_message_counts <log-file> <message>
# Print "<device> <count>" for every device that logged <message> exactly,
# as dev_printk() writes it: "<driver> <device>: <message>", after optional
# "[...]" timestamp or caller prefixes. A device without a driver, bus or
# class, such as a qcom_glink edge, has an empty driver string, which leaves
# one more blank before "<device>: <message>". Prints nothing when none did.
# Returns 1 when the log is unreadable.
kernel_log_device_message_counts() {
    [ -r "$1" ] || return 1
    awk -v want="$2" '
        {
            text = $0
            match(text, /^[[:space:]]*/)
            gap = RLENGTH
            text = substr(text, RLENGTH + 1)
            prefixed = 0
            while (text ~ /^\[[^]]*\]/) {
                sub(/^\[[^]]*\]/, "", text)
                match(text, /^[[:space:]]*/)
                gap = RLENGTH
                text = substr(text, RLENGTH + 1)
                prefixed = 1
            }
            split(text, word, " ")
            # printk separates a prefix from the message with one blank.
            if (gap > prefixed && word[1] ~ /.:$/) {
                device = substr(word[1], 1, length(word[1]) - 1)
                message = substr(text, length(word[1]) + 2)
            } else if (word[2] ~ /:$/) {
                device = substr(word[2], 1, length(word[2]) - 1)
                message = substr(text, length(word[1]) + length(word[2]) + 3)
            } else {
                next
            }
            sub(/[[:space:]]+$/, "", message)
            if (message == want) count[device]++
        }
        END { for (device in count) print device, count[device] }
    ' "$1" | sort
}

# kernel_log_select_lines <log-file> <extended-regex> [exclude-file]
# Print the lines of <log-file> that match <extended-regex>, leaving out the
# lines that <exclude-file> holds verbatim, for example the fault blocks a
# caller already replayed. Returns 0 when a line was printed, otherwise 1.
kernel_log_select_lines() {
    [ -r "$1" ] || return 1
    if [ -n "${3:-}" ] && [ -s "$3" ]; then
        grep -E -- "$2" "$1" | grep -vxF -f "$3"
    else
        grep -E -- "$2" "$1"
    fi
}

# coredump_log_backtrace <pid> <label> [dir] [wait-seconds]
# Print the systemd-coredump record of a process that exited in the current
# boot to stdout: its signal, executable, unit and storage, then the stack of
# the crashing thread. Early-boot PIDs repeat across boots, so only the newest
# record of <pid> in this boot is used. The stack comes from `coredumpctl info`
# when systemd-coredump symbolizes it, else from gdb through
# `coredumpctl debug`. The full record is kept in
# <dir>/<label>_coredump_<pid>.log, the gdb output in
# <dir>/<label>_gdb_bt_<pid>.log and its commands in
# <dir>/<label>_gdb_bt_<pid>.gdb. systemd-coredump stores the record after
# the crash, so it is awaited for up to <wait-seconds> (default 10); each
# lookup gets the time left, at least 5 s.
# Returns 0 when a stack was printed, otherwise 1, after logging which tool or
# record was missing.
coredump_log_backtrace() {
    cdb_pid="$1"
    cdb_tag=$(printf '%s' "${2:-process}" | tr -c 'A-Za-z0-9_.-' '_')
    cdb_dir="${3:-$PWD}"
    cdb_wait="${4:-10}"
    cdb_frames=0
    cdb_exe=""
    cdb_boot=""
    cdb_deadline=0
    cdb_left=0

    case "$cdb_pid" in
        ''|*[!0-9]*)
            log_warn "[coredump] invalid PID '$cdb_pid', no coredump looked up"
            return 1
            ;;
    esac
    case "$cdb_wait" in
        ''|*[!0-9]*) cdb_wait=10 ;;
    esac
    if ! command -v coredumpctl >/dev/null 2>&1; then
        log_warn "[coredump] coredumpctl is unavailable, no backtrace for PID $cdb_pid (kernel.core_pattern: $(cat /proc/sys/kernel/core_pattern 2>/dev/null || echo unknown))"
        return 1
    fi

    cdb_boot=$(tr -d '-' </proc/sys/kernel/random/boot_id 2>/dev/null)
    cdb_info="$cdb_dir/${cdb_tag}_coredump_${cdb_pid}.log"
    cdb_deadline=$(( $(get_monotonic_seconds) + cdb_wait ))
    while :; do
        cdb_left=$(( cdb_deadline - $(get_monotonic_seconds) ))
        [ "$cdb_left" -ge 5 ] || cdb_left=5
        [ "$cdb_left" -le 30 ] || cdb_left=30
        if run_with_timeout "$cdb_left" coredumpctl --no-pager -1 info \
            ${cdb_boot:+"_BOOT_ID=$cdb_boot"} "$cdb_pid" >"$cdb_info" 2>&1 &&
            grep -q '^[[:space:]]*Signal:' "$cdb_info"; then
            break
        fi
        if [ "$(get_monotonic_seconds)" -ge "$cdb_deadline" ]; then
            log_warn "[coredump] no coredump record for PID $cdb_pid in this boot after ${cdb_wait}s: $(tail -n 1 "$cdb_info" 2>/dev/null)"
            return 1
        fi
        sleep 1
    done

    log_info "----- Coredump of PID $cdb_pid, full record in $cdb_info -----"
    awk '
        /^[[:space:]]*(PID|Signal|Command Line|Executable|Unit|Storage|Size on Disk):/ {
            sub(/^[[:space:]]+/, ""); print "[coredump] " $0; next
        }
        /Stack trace of thread/ {
            threads++
            if (threads == 1) { stack = 1; sub(/^[[:space:]]+/, ""); print "[backtrace] " $0 }
            else stack = 0
            next
        }
        stack && /^[[:space:]]*#[0-9]+/ {
            if (frames < 64) { sub(/^[[:space:]]+/, ""); print "[backtrace] " $0 }
            frames++
            next
        }
        stack && /^[[:space:]]*$/ { stack = 0 }
        END {
            if (frames > 64) print "[backtrace] ... " frames - 64 " more frames in the record"
            if (threads > 1) print "[backtrace] " threads - 1 " other thread stack(s) in the record"
        }
    ' "$cdb_info" | while IFS= read -r line; do
        log_info "$line"
    done
    cdb_frames=$(grep -c '^[[:space:]]*#[0-9]' "$cdb_info" 2>/dev/null) || cdb_frames=0
    if [ "$cdb_frames" -gt 0 ]; then
        log_info "----- End coredump -----"
        return 0
    fi

    cdb_exe=$(sed -n 's/^[[:space:]]*Executable:[[:space:]]*//p' "$cdb_info" | head -n 1)
    if ! command -v gdb >/dev/null 2>&1; then
        log_warn "[backtrace] the coredump record has no stack trace (systemd-coredump without elfutils) and gdb is unavailable, run 'coredumpctl debug $cdb_pid' on the target"
        log_info "----- End coredump -----"
        return 1
    fi
    # External storage reads "(present)"; Storage=journal keeps the core in the journal.
    if ! grep -Eq '^[[:space:]]*Storage:.*([(]present[)]|journal)' "$cdb_info"; then
        log_warn "[backtrace] the core file of PID $cdb_pid is not stored, gdb cannot produce a stack"
        log_info "----- End coredump -----"
        return 1
    fi

    cdb_gdb="$cdb_dir/${cdb_tag}_gdb_bt_${cdb_pid}.log"
    cdb_cmds="$cdb_dir/${cdb_tag}_gdb_bt_${cdb_pid}.gdb"
    # coredumpctl re-splits -A and drops backslashes and quotes, so the gdb
    # commands go in a file whose path needs neither.
    case "$cdb_cmds" in
        *[!A-Za-z0-9_./-]*)
            log_warn "[backtrace] artifact path $cdb_cmds needs quoting, gdb was not run; run 'coredumpctl debug $cdb_pid' on the target"
            log_info "----- End coredump -----"
            return 1
            ;;
    esac
    if ! printf '%s\n' 'set pagination off' 'echo @@BT\n' 'bt 64' 'echo @@PC\n' \
        'info registers pc' 'echo @@ALL\n' 'thread apply all bt 16' >"$cdb_cmds" 2>/dev/null; then
        log_warn "[backtrace] cannot write $cdb_cmds, gdb was not run"
        log_info "----- End coredump -----"
        return 1
    fi
    run_with_timeout 120 coredumpctl --no-pager -1 debug --debugger=gdb \
        -A "-batch -nx -x $cdb_cmds" \
        ${cdb_boot:+"_BOOT_ID=$cdb_boot"} "$cdb_pid" </dev/null >"$cdb_gdb" 2>&1
    log_info "[backtrace] gdb stack of ${cdb_exe:-PID $cdb_pid}, full output in $cdb_gdb"
    awk '
        /^@@BT$/ { part = "bt"; next }
        /^@@PC$/ { part = "pc"; next }
        /^@@ALL$/ { exit }
        /^Program terminated/ { print "[backtrace] " $0; next }
        part == "bt" && /^#[0-9]+[[:space:]]/ { print "[backtrace] " $0; next }
        part == "pc" && /^pc[[:space:]]/ { print "[backtrace] " $0 }
    ' "$cdb_gdb" | while IFS= read -r line; do
        log_info "$line"
    done
    cdb_frames=$(awk '/^@@BT$/ { on = 1; next } /^@@(PC|ALL)$/ { on = 0 } on && /^#[0-9]+[[:space:]]/ { n++ } END { print n + 0 }' "$cdb_gdb")
    log_info "----- End coredump -----"
    if [ "$cdb_frames" -gt 0 ]; then
        return 0
    fi
    log_warn "[backtrace] gdb printed no stack frames for PID $cdb_pid: $(tail -n 1 "$cdb_gdb" 2>/dev/null)"
    return 1
}

# kernel_dynamic_debug_control
# Print the writable dynamic debug control file: /proc/dynamic_debug/control
# or <debugfs>/dynamic_debug/control. Returns 1 when neither is usable.
kernel_dynamic_debug_control() {
    for kddc_file in /proc/dynamic_debug/control \
        "$(socinfra_debugfs_root 2>/dev/null || true)/dynamic_debug/control"; do
        case "$kddc_file" in
            /dynamic_debug/control) continue ;;
        esac
        if [ -r "$kddc_file" ] && [ -w "$kddc_file" ]; then
            printf '%s\n' "$kddc_file"
            return 0
        fi
    done
    return 1
}

# kernel_dynamic_debug_enable <source-file> <saved-state-file>
# Turn on printing (+p) for every dynamic debug site in <source-file>, a base
# name such as qcom_sysmon.c, saving each site's line and whether it already
# printed, for kernel_dynamic_debug_restore. Returns 0 when the sites were
# enabled, 1 when the write failed and 2 when dynamic debug or the file's
# sites are unavailable, for example when its module is not loaded.
kernel_dynamic_debug_enable() {
    kdde_control=$(kernel_dynamic_debug_control) || return 2
    awk -v want="$1" '
        {
            split($1, loc, ":")
            n = split(loc[1], parts, "/")
            if (parts[n] != want || loc[2] !~ /^[0-9]+$/) next
            flags = ""
            for (i = 2; i <= NF; i++) {
                if (substr($i, 1, 1) == "=") { flags = substr($i, 2); break }
            }
            print loc[2], (index(flags, "p") ? "p" : "_")
        }
    ' "$kdde_control" >"$2" 2>/dev/null || return 1
    [ -s "$2" ] || return 2
    ( printf 'file %s +p\n' "$1" >"$kdde_control" ) 2>/dev/null || return 1
    return 0
}

# kernel_dynamic_debug_restore <source-file> <saved-state-file>
# Remove +p again from the sites of <source-file> that did not print before
# kernel_dynamic_debug_enable. Returns 0 when restored or nothing was saved,
# 1 when a write failed.
kernel_dynamic_debug_restore() {
    [ -s "$2" ] || return 0
    kddr_control=$(kernel_dynamic_debug_control) || return 1
    kddr_rc=0
    while read -r kddr_line kddr_flag; do
        [ "$kddr_flag" = "_" ] || continue
        ( printf 'file %s line %s -p\n' "$1" "$kddr_line" >"$kddr_control" ) 2>/dev/null || kddr_rc=1
    done <"$2"
    return "$kddr_rc"
}

# cpu_stat_snapshot <out-file>
# Save the per-CPU time counters of /proc/stat (cpuN user nice system idle
# iowait irq softirq steal ...) for a later cpu_busy_percent comparison.
# Returns 1 when /proc/stat has no per-CPU line or the file cannot be written.
# shellcheck disable=SC2317
cpu_stat_snapshot() {
    grep '^cpu[0-9]' /proc/stat >"$1" 2>/dev/null && [ -s "$1" ]
}

# cpu_busy_percent <before-snapshot> <after-snapshot>
# Print "cpuN busy-percent" for every CPU present in both snapshots: the share
# of the interval not spent in idle or iowait. A CPU without elapsed ticks
# (offline in between) prints -1. Returns 1 when no CPU matched.
# shellcheck disable=SC2317
cpu_busy_percent() {
    awk '
        NR == FNR {
            t = 0
            for (i = 2; i <= NF; i++) t += $i
            total[$1] = t
            idle[$1] = $5 + $6
            next
        }
        ($1 in total) {
            t = 0
            for (i = 2; i <= NF; i++) t += $i
            dt = t - total[$1]
            di = ($5 + $6) - idle[$1]
            if (dt <= 0) {
                printf "%s -1\n", $1
            } else {
                printf "%s %.1f\n", $1, 100 * (dt - di) / dt
            }
            found = 1
        }
        END { exit !found }
    ' "$1" "$2"
}

# thread_count_outside_sessions [session-id...]
# Print the number of threads whose process does not belong to one of the
# given sessions, so a leak check can ignore a workload that keeps spawning
# and reaping workers. Processes that exit during the scan are skipped.
# Returns 1 when /proc could not be read.
# shellcheck disable=SC2317
thread_count_outside_sessions() {
    tcos_sids=" $* "
    cat /proc/[0-9]*/stat 2>/dev/null | awk -v sids="$tcos_sids" '
        {
            line = $0
            sub(/^.*\) /, "", line)
            n = split(line, f, " ")
            if (n < 18) next
            seen = 1
            if (index(sids, " " f[4] " ")) next
            total += f[18]
        }
        END {
            if (!seen) exit 1
            print total + 0
        }
    '
}

# path_block_device <path>
# Print the kernel name of the block device holding <path> (for example
# sda9 or mmcblk0p5), the name ext4 and other filesystems use in their
# kernel messages ("EXT4-fs (sda9): ..."). Uses the longest mount point of
# /proc/self/mountinfo that holds the resolved path and its major:minor in
# /sys/dev/block. Returns 1 when the path or its device cannot be resolved,
# for example on tmpfs or overlay mounts, which have no block device.
# shellcheck disable=SC2317
path_block_device() {
    pbd_path=$(CDPATH='' cd "$1" 2>/dev/null && pwd -P) || return 1
    pbd_majmin=$(awk -v target="$pbd_path" '
        function decode(s) {
            gsub(/\\040/, " ", s)
            gsub(/\\011/, "\t", s)
            gsub(/\\134/, "\\", s)
            return s
        }
        {
            mp = decode($5)
            if (mp == "/" || target == mp || index(target, mp "/") == 1) {
                if (length(mp) >= longest) { longest = length(mp); dev = $3 }
            }
        }
        END { if (dev == "") exit 1; print dev }
    ' /proc/self/mountinfo 2>/dev/null) || return 1
    pbd_sys=$(readlink -f "/sys/dev/block/$pbd_majmin" 2>/dev/null) || return 1
    [ -n "$pbd_sys" ] && [ -e "$pbd_sys" ] || return 1
    printf '%s\n' "${pbd_sys##*/}"
}

# kernel_log_line_uptime_ms <log-file> <fixed-text> [after-ms]
# Print the timestamp in milliseconds of the first line of <log-file> that
# contains <fixed-text> and is stamped at or after [after-ms], read from the
# "[ seconds.micro]" prefix that printk adds with CONFIG_PRINTK_TIME. The
# stamp counts from boot like /proc/uptime. Returns 1 when no stamped line
# matches.
# shellcheck disable=SC2317
kernel_log_line_uptime_ms() {
    [ -r "$1" ] || return 1
    awk -v want="$2" -v after="${3:-0}" '
        index($0, want) {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (line !~ /^\[[[:space:]]*[0-9]+\.[0-9]+\]/) next
            sub(/^\[[[:space:]]*/, "", line)
            sub(/\].*/, "", line)
            ms = int(line * 1000 + 0.5)
            if (ms < after + 0) next
            print ms
            found = 1
            exit
        }
        END { exit !found }
    ' "$1"
}

# system_resource_settled_snapshot <samples> <interval-seconds>
# Print a system_resource_snapshot line whose counters are the minimum of
# <samples> snapshots taken <interval-seconds> apart, so that short-lived
# file handles and tasks, such as the clients reconnecting right after a
# remote processor restart, do not count, while a leak stays in every
# snapshot. An unreadable counter prints -1.
# shellcheck disable=SC2317
system_resource_settled_snapshot() {
    srss_n=0
    srss_all=""
    while [ "$srss_n" -lt "$1" ]; do
        [ "$srss_n" -gt 0 ] && sleep "$2"
        srss_all="$srss_all$(system_resource_snapshot)
"
        srss_n=$((srss_n + 1))
    done
    printf '%s' "$srss_all" | awk '
        {
            for (i = 1; i <= NF; i++) {
                split($i, kv, "=")
                if (!(kv[1] in v)) { order[++n] = kv[1]; v[kv[1]] = kv[2] }
                else if (kv[2] + 0 >= 0 && (v[kv[1]] + 0 < 0 || kv[2] + 0 < v[kv[1]] + 0)) v[kv[1]] = kv[2]
            }
        }
        END {
            for (i = 1; i <= n; i++) printf "%s%s=%s", (i > 1 ? " " : ""), order[i], v[order[i]]
            printf "\n"
        }'
}

# process_fd_counts <file>
# Write one "<pid> <comm> <open-fds>" line per process to <file>, to tell
# which process holds the file handles that system_resource_snapshot counts.
# Returns 0.
# shellcheck disable=SC2317
process_fd_counts() {
    : >"$1"
    for pfc_dir in /proc/[0-9]*; do
        [ -d "$pfc_dir/fd" ] || continue
        pfc_comm=""
        [ -r "$pfc_dir/comm" ] && pfc_comm=$(cat "$pfc_dir/comm" 2>/dev/null)
        pfc_n=0
        for pfc_fd in "$pfc_dir"/fd/*; do
            [ -e "$pfc_fd" ] || [ -L "$pfc_fd" ] || continue
            pfc_n=$((pfc_n + 1))
        done
        printf '%s %s %s\n' "${pfc_dir#/proc/}" "${pfc_comm:-?}" "$pfc_n" >>"$1"
    done
    return 0
}

# process_fd_growth <before-file> <after-file> [count]
# Print the [count] (default 10) processes whose open file descriptors grew
# most between two process_fd_counts files, as "<comm>[<pid>] <before> ->
# <after>", new processes counting from 0, and a last line with the summed
# growth of the processes of <after-file>. Returns 0.
# shellcheck disable=SC2317
process_fd_growth() {
    awk -v max="${3:-10}" '
        FILENAME == ARGV[1] { before[$1 " " $2] = $3; next }
        {
            key = $1 " " $2
            d = $3 - (key in before ? before[key] : 0)
            total += d
            if (d > 0) printf "%d %s[%s] %d -> %d\n", d, $2, $1, (key in before ? before[key] : 0), $3
        }
        END { printf "%d total\n", total }
    ' "$1" "$2" | sort -rn | awk -v max="${3:-10}" '
        $2 == "total" { total = $1; next }
        n < max { sub(/^[0-9]+ /, ""); print; n++ }
        END { printf "total process fd growth: %d\n", total }
    '
    return 0
}

# file_wait_lines_above <file> <count> <timeout-seconds>
# Wait until <file> has more than <count> lines, as when a background client
# appends one line per completed request. Prints the last line count seen.
# Returns 0 when the count grew, 1 at the timeout. Uses the monotonic clock.
# shellcheck disable=SC2317
file_wait_lines_above() {
    fwl_end=$(( $(get_monotonic_seconds) + $3 ))
    while :; do
        fwl_n=0
        [ -r "$1" ] && fwl_n=$(wc -l <"$1" | tr -d ' ')
        if [ "$fwl_n" -gt "$2" ]; then
            printf '%s\n' "$fwl_n"
            return 0
        fi
        if [ "$(get_monotonic_seconds)" -ge "$fwl_end" ]; then
            printf '%s\n' "$fwl_n"
            return 1
        fi
        sleep 0.2 2>/dev/null || sleep 1
    done
}
