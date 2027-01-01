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
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="CPU_Feature_Exposure"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_IDREGS="auto"
TEST_RUN_FEATURE_TABLE=""
TEST_RUN_EXPECTED=""

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Per-CPU EL0/KVM feature exposure, PAC key and guest controls, and vector consistency.
  --timeout <value> (default: 60)
  --idregs <auto|bundled|command> (default: auto, the image's idregs-arm64
            when installed, else the bundled python3 client)
  --feature-table <value> (default: unset)
  --expect <value> (default: unset)
  --help
EOF
}

# parse_args <arguments>...
# Reject malformed overrides before runtime discovery or state changes.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_record FAIL "Missing value for $1"
            test_result_finish
        fi
        case "$2" in
            --*)
                test_result_record FAIL "Missing value for $1 before option=$2"
                test_result_finish
                ;;
        esac
        case "$1" in
            --timeout)
                TEST_RUN_TIMEOUT="$2"
                ;;
            --idregs)
                TEST_RUN_IDREGS="$2"
                ;;
            --feature-table)
                TEST_RUN_FEATURE_TABLE="$2"
                ;;
            --expect)
                TEST_RUN_EXPECTED="$2"
                ;;
            *)
                test_result_record FAIL "Unknown option: $1"
                test_result_finish
                ;;
        esac
        shift 2
    done
    if ! {
        is_decimal_in_range "$TEST_RUN_TIMEOUT" 1 600
    }; then
        test_result_record FAIL "Invalid value for --timeout: $TEST_RUN_TIMEOUT"
        test_result_finish
    fi
    if ! {
        [ -z "$TEST_RUN_EXPECTED" ] || printf '%s\n' "$TEST_RUN_EXPECTED" | awk '/^(present|absent):FEAT_[A-Za-z0-9_]+(,(present|absent):FEAT_[A-Za-z0-9_]+)*$/ {ok=1} END {exit !ok}'
    }; then
        test_result_record FAIL "Invalid value for --expect: $TEST_RUN_EXPECTED"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync) so the log timestamps match the
# job; durations stay on the monotonic clock, which NTP cannot step.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "[OPTIONS] --idregs=$TEST_RUN_IDREGS"
log_info "[OPTIONS] --feature-table=$TEST_RUN_FEATURE_TABLE"

# ---------- Runtime validation ----------
decoder="$SCRIPT_DIR/cpu_feature_decode.awk"
case "$(uname -m)" in
    aarch64|arm64)
        ;;
    *)
        test_result_record SKIP "Arm64 feature validation is not applicable to $(uname -m)"
        test_run_finish
        ;;
esac
test_require_commands awk grep cat cut sed sort tr || test_run_finish
binary=""
case "$TEST_RUN_IDREGS" in
    bundled)
        ;;
    auto)
        binary=$(command -v idregs-arm64 2>/dev/null)
        ;;
    *)
        binary=$(command -v "$TEST_RUN_IDREGS" 2>/dev/null)
        if [ -z "$binary" ]; then
            test_result_record FAIL "Requested --idregs=$TEST_RUN_IDREGS is not an installed command, use auto or bundled for the bundled python3 client"
            test_run_finish
        fi
        ;;
esac
cpus=$(get_online_cpus)
log_info "[CPU-FEATURES] online_cpus=$(printf '%s\n' "$cpus" | tr '\n' ' ')helper=${binary:-bundled $TOOLS/arm64_hardening_client.py}"
mark=$(kernel_log_mark) || mark=""
if [ -n "$binary" ]; then
    if ! test_run_command idregs "$binary" || ! grep -qx 'idregs 1' "$TEST_RUN_DIR/idregs.log"; then
        test_result_record FAIL "Installed idregs helper failed or lacks the supported v1 output contract"
        test_run_finish FAIL "CPU_Feature_Exposure could not complete, inspect artifacts=$TEST_RUN_DIR"
    fi
    if cpu_features_views "$TEST_RUN_DIR/idregs.log" "$cpus" 2>"$TEST_RUN_DIR/views.reason"; then
        # shellcheck disable=SC2034 # Required by test_run_finish.
        TEST_RUN_VALIDATED=1
        test_result_record PASS "Complete identical EL0 register view on runtime-online CPUs"
    else
        test_result_record FAIL "EL0 register views differ or omit an online CPU/register: $(head -n 1 "$TEST_RUN_DIR/views.reason")"
    fi
    if [ -e /dev/kvm ]; then
        kvm_check_device_node
        status=$?
        if [ "$status" = 0 ] && grep -Eq '^kvm ID_AA64[A-Za-z0-9_]+ 0x[0-9a-fA-F]{16}$' "$TEST_RUN_DIR/idregs.log"; then
            test_result_record PASS "Installed helper exercised KVM ID-register view"
        else
            test_result_record FAIL "Present KVM device could not supply a vCPU ID-register view"
        fi
    else
        test_result_record SKIP "KVM ID-register view is unavailable without /dev/kvm"
    fi
else
    # No image helper: read the kernel-emulated EL0 ID registers with MRS
    # through the bundled python3 ctypes client, the images ship no compiler.
    if ! hardening_native_ready "$TEST_RUN_DIR"; then
        test_result_record SKIP "No idregs-arm64 is installed and the bundled client cannot run: $HARDENING_REASON"
        test_run_finish
    fi
    log_info "[CPU-FEATURES] bundled client probe: $HARDENING_PROBE"
    test_run_command --stdout-only idregs python3 "$TOOLS/arm64_hardening_client.py" cpu-features \
        --workdir "$TEST_RUN_DIR" --cpus "$(printf '%s\n' "$cpus" | tr '\n' ' ')" --kvm /dev/kvm
    status=$?
    if ! grep -qx 'idregs 1' "$TEST_RUN_DIR/idregs.log"; then
        test_result_record FAIL "Bundled CPU feature client exited with status=$status before its output contract: $(tail -n 1 "$TEST_RUN_DIR/idregs.stderr.log" 2>/dev/null)"
        test_run_finish FAIL "CPU_Feature_Exposure could not complete, inspect artifacts=$TEST_RUN_DIR"
    fi
    visited=$(sed -n 's/^cpus visited=\([0-9,]*\) excluded=.*/\1/p' "$TEST_RUN_DIR/idregs.log" | tr ',' ' ')
    excluded=$(sed -n 's/^cpus visited=.* excluded=//p' "$TEST_RUN_DIR/idregs.log")
    if [ -n "$excluded" ] && [ "$excluded" != none ]; then
        log_warn "Online CPUs $excluded are outside this task's affinity mask, their EL0 view was not read"
    fi
    checks=0
    while read -r _ name result message; do
        case "$result" in
            PASS|FAIL|SKIP)
                ;;
            *)
                test_result_record FAIL "Bundled client printed malformed check=$name result=$result"
                continue
                ;;
        esac
        checks=$((checks + 1))
        test_result_record "$result" "EL0 $name: $message"
        if [ "$result" = PASS ]; then
            # shellcheck disable=SC2034 # Required by test_run_finish.
            TEST_RUN_VALIDATED=1
        fi
    done <<EOF
$(grep '^check ' "$TEST_RUN_DIR/idregs.log")
EOF
    if [ "$status" -ne 0 ] && ! grep -q '^check [^ ]* FAIL ' "$TEST_RUN_DIR/idregs.log"; then
        test_result_record FAIL "Bundled CPU feature client exited with status=$status: $(tail -n 1 "$TEST_RUN_DIR/idregs.stderr.log" 2>/dev/null)"
    fi
    if grep -q '^check emulation PASS ' "$TEST_RUN_DIR/idregs.log"; then
        if [ -n "$visited" ] && cpu_features_views "$TEST_RUN_DIR/idregs.log" "$visited" 2>"$TEST_RUN_DIR/views.reason"; then
            test_result_record PASS "Complete identical EL0 ID register view on CPUs $visited"
        else
            test_result_record FAIL "EL0 ID register views differ between CPUs or omit a CPU/register: $(head -n 1 "$TEST_RUN_DIR/views.reason" 2>/dev/null || printf 'no CPU visited'), el0 lines in $TEST_RUN_DIR/idregs.log"
        fi
    elif [ "$checks" -eq 0 ]; then
        test_result_record FAIL "Bundled CPU feature client printed no check result"
    fi
    if [ "$(hardening_kv "$HARDENING_PROBE" paca)" = 1 ]; then
        if test_run_command --stdout-only pac python3 "$TOOLS/arm64_hardening_client.py" pac-worker \
            --workdir "$TEST_RUN_DIR" --cpus "$visited" --passes 1 &&
            grep -q '^result ok ' "$TEST_RUN_DIR/pac.log"; then
            test_result_record PASS "PAC IA/GA signatures agree on CPUs $visited, forged pointer and corrupted return trap, fork inherits and PR_PAC_RESET_KEYS changes the keys"
        else
            test_result_record FAIL "PAC key validation failed: $(grep -m 1 '^FAIL' "$TEST_RUN_DIR/pac.log" || tail -n 1 "$TEST_RUN_DIR/pac.stderr.log")"
        fi
    fi
    log_info "[CPU-FEATURES] KVM guest PAC positive and negative controls need a guest payload, they run with an installed idregs-arm64 only"
fi
table="$TEST_RUN_FEATURE_TABLE"
if [ -z "$table" ]; then
    for table in ${binary:+"${binary%/*}/features.txt"} /usr/share/cpu-features/features.txt; do
        [ -s "$table" ] && break
    done
fi
if [ -s "$table" ]; then
    if ! awk -f "$decoder" "$table" "$TEST_RUN_DIR/idregs.log" \
        >"$TEST_RUN_DIR/features.tsv"; then
        test_result_record FAIL "Feature table is malformed or could not be decoded: $table"
        test_run_finish FAIL "CPU_Feature_Exposure could not complete, inspect artifacts=$TEST_RUN_DIR"
    fi
    for token in $(printf '%s\n' "$TEST_RUN_EXPECTED" | tr ',' ' '); do
        expected=${token%%:*}
        feature=${token#*:}
        actual=$(awk -v feature="$feature" '$1 == feature {print $2}' "$TEST_RUN_DIR/features.tsv")
        if [ "$actual" = "$expected" ]; then
            test_result_record PASS "Expected $feature=$expected"
        else
            test_result_record FAIL "Expected $feature=$expected, observed=${actual:-not-in-table}"
        fi
    done
elif [ -n "$TEST_RUN_EXPECTED" ] || [ -n "$TEST_RUN_FEATURE_TABLE" ]; then
    test_result_record FAIL "Requested feature validation lacks its readable image-provided feature table"
elif [ -n "$binary" ]; then
    test_result_record SKIP "Full feature decoding requires an image-provided Arm feature table, supply --feature-table"
else
    log_info "[CPU-FEATURES] No Arm feature table, --expect decoding is off; the HWCAP-mapped ID register fields were decoded above"
fi
if [ -n "$binary" ]; then
    if test_run_command pac "$binary" pac; then
        paca=$(awk '$2 == "hwcap" {print $4}' "$TEST_RUN_DIR/pac.log")
        pacg=$(awk '$2 == "hwcap" {print $6}' "$TEST_RUN_DIR/pac.log")
        if [ "$paca:$pacg" = 1:1 ]; then
            if cpu_features_validate_pac "$TEST_RUN_DIR/pac.log" "$cpus" 2>"$TEST_RUN_DIR/pac.reason"; then
                test_result_record PASS "Per-CPU PAC key roundtrips, wrong-modifier faults and key reset passed"
            else
                test_result_record FAIL "PAC output is incomplete or functional key validation failed: $(head -n 1 "$TEST_RUN_DIR/pac.reason")"
            fi
            if [ -e /dev/kvm ]; then
                if cpu_features_validate_kvm_pac "$TEST_RUN_DIR/pac.log" 2>"$TEST_RUN_DIR/kvm-pac.reason"; then
                    test_result_record PASS "PAC-enabled guest and PAC-disabled guest negative control passed"
                else
                    test_result_record FAIL "PAC guest controls failed or lack complete evidence: $(head -n 1 "$TEST_RUN_DIR/kvm-pac.reason")"
                fi
            else
                test_result_record SKIP "PAC guest controls require /dev/kvm"
            fi
        elif [ "$paca:$pacg" = 0:0 ]; then
            if grep -Eq '^pac cpu[0-9]+ AP[A-Z]+ sign .* ok$' "$TEST_RUN_DIR/pac.log"; then
                test_result_record FAIL "A CPU signs despite absent PAC HWCAPs"
            else
                test_result_record SKIP "PAC is not exposed by this system"
            fi
        elif [ "$paca:$pacg" = 1:0 ] || [ "$paca:$pacg" = 0:1 ]; then
            test_result_record SKIP "Installed all-key PAC helper cannot prove partial PAC feature support, paca=$paca pacg=$pacg"
        else
            test_result_record FAIL "PAC helper omitted valid HWCAP evidence"
        fi
    else
        test_result_record FAIL "PAC helper invocation failed"
    fi
    if test_run_command vectors "$binary" vec; then
        for feature in sve sve2 sme sme2; do
            instruction=""
            case "$feature" in
                sve)
                    instruction=rdvl
                    ;;
                sme)
                    instruction=rdsvl
                    ;;
            esac
            cpu_features_vector "$TEST_RUN_DIR/vectors.log" "$feature" "$instruction" "$cpus" "$TEST_RUN_DIR/features.tsv" \
                2>"$TEST_RUN_DIR/$feature.reason"
            status=$?
            case "$status" in
                0)
                    test_result_record PASS "$feature register, HWCAP and instruction exposure agrees"
                    ;;
                2)
                    test_result_record SKIP "$feature lacks a visible decoded ID-register field or feature table: $(head -n 1 "$TEST_RUN_DIR/$feature.reason")"
                    ;;
                *)
                    test_result_record FAIL "$feature register, HWCAP or per-CPU instruction exposure differs: $(head -n 1 "$TEST_RUN_DIR/$feature.reason")"
                    ;;
            esac
        done
    else
        test_result_record FAIL "Vector instruction helper failed"
    fi
fi
# Faults are judged only when attributed to the code under test.
if [ -z "$mark" ] || ! kernel_log_since "$mark" "$TEST_RUN_DIR/kernel.log" 2>/dev/null; then
    test_result_record SKIP "The kernel log is unreadable, no kernel fault verdict for the feature checks"
else
    scan_status=0
    hardening_scan_kernel_faults "$TEST_RUN_DIR/kernel.log" "$TEST_RUN_DIR/kernel-faults.log" \
        "$TEST_RUN_DIR/kernel-other.log" || scan_status=$?
    kernel_scan_report feature-checks "$TEST_RUN_DIR/kernel.log" "$TEST_RUN_DIR/kernel-faults.log" "$TEST_RUN_DIR/kernel-other.log" \
        "feature=fault block on the BTI, FPAC, signal frame, pointer authentication, futex, cpufeature or CPU bring-up path, unhandled python3 exception, or capability conflict (hardening_scan_kernel_faults)" \
        "unattributed=fault block of another path" "feature:" "unattributed:"
    if [ "$scan_status" -eq 0 ]; then
        test_result_record FAIL "The kernel logged CPU feature, trap or capability faults during the checks: $(kernel_scan_first "$TEST_RUN_DIR/kernel-faults.log"), artifact=$TEST_RUN_DIR/kernel-faults.log"
    else
        if [ -s "$TEST_RUN_DIR/kernel-other.log" ]; then
            log_warn "Kernel faults outside the CPU feature and trap paths are not attributed to this test, artifact=$TEST_RUN_DIR/kernel-other.log"
        fi
        test_result_record PASS "No kernel fault attributed to CPU feature, trap or capability code during the checks"
    fi
fi
if [ "$(get_online_cpus)" != "$cpus" ]; then
    test_result_record FAIL "Online CPU population changed during feature validation, rerun on a stable system"
fi
test_run_finish
