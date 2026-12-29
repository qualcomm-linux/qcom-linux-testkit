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
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Default_Governor_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "CPUFreq default governor check interrupted"' HUP INT TERM

EXPECTED="${EXPECTED:-}"
SETTLE="${SETTLE:-120}"

# usage
# Print supported invocation, no mutation.
usage() {
    echo "Usage: $0 [--expected GOVERNOR] [--settle SECONDS] [--help]"
    echo "  --expected  governor every policy must use (default: kernel config default)"
    echo "  --settle    wait until uptime reaches this many seconds (default 120)"
}

# parse_args <arguments...>
# Reject unsupported options and missing values before reading any state.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --expected)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "Option --expected needs a governor name"
                fi
                EXPECTED="$2"
                shift
                ;;
            --settle)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "Option --settle needs a number of seconds"
                fi
                SETTLE="$2"
                shift
                ;;
            *)
                test_result_finish FAIL "Unsupported CPUFreq default governor option: $1"
                ;;
        esac
        shift
    done
}
parse_args "$@"

case "$SETTLE" in
    ''|*[!0-9]*) test_result_finish FAIL "SETTLE must be a non-negative integer, got '$SETTLE'" ;;
esac
case "$EXPECTED" in
    *[!A-Za-z0-9_]*) test_result_finish FAIL "EXPECTED must be a governor name, got '$EXPECTED'" ;;
esac

UPTIME_FILE="${CPUFREQ_UPTIME_FILE:-/proc/uptime}"
PROC_ROOT="${CPUFREQ_PROC_ROOT:-/proc}"

# uptime_seconds
# Print whole seconds of uptime, empty when unreadable.
uptime_seconds() {
    uts_line=$(read_first_line "$UPTIME_FILE")
    uts_val=${uts_line%%[ .]*}
    case "$uts_val" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$uts_val"
}

# cfg_state <CONFIG_NAME>
# Print y, m or n. Return 2 when no kernel configuration source is readable.
# CPUFREQ_KCONFIG_FILE selects a plain config file instead (host tests).
cfg_state() {
    cs_name="$1"
    if [ -n "${CPUFREQ_KCONFIG_FILE:-}" ]; then
        [ -r "$CPUFREQ_KCONFIG_FILE" ] || return 2
        cs_line=$(grep -m 1 -E "^${cs_name}=" "$CPUFREQ_KCONFIG_FILE" 2>/dev/null || true)
        if [ -n "$cs_line" ]; then
            printf '%s\n' "${cs_line#*=}"
        else
            printf 'n\n'
        fi
        return 0
    fi
    kernel_config_source >/dev/null 2>&1 || return 2
    kernel_config_state "$cs_name" 2>/dev/null || printf 'n\n'
    return 0
}

# default_governor_from_config
# Print the lower-case governor chosen by CONFIG_CPU_FREQ_DEFAULT_GOV_*.
# Return 2 when the config is unreadable, 1 when no choice is recorded.
default_governor_from_config() {
    for dg_name in SCHEDUTIL PERFORMANCE POWERSAVE USERSPACE ONDEMAND CONSERVATIVE; do
        dg_state=$(cfg_state "CONFIG_CPU_FREQ_DEFAULT_GOV_$dg_name") || return 2
        if [ "$dg_state" = y ]; then
            printf '%s\n' "$dg_name" | tr '[:upper:]' '[:lower:]'
            return 0
        fi
    done
    return 1
}

# report_userspace_governor_services
# Log running processes known to change the cpufreq governor after boot.
report_userspace_governor_services() {
    rug_found=0
    for rug_comm in "$PROC_ROOT"/[0-9]*/comm; do
        [ -r "$rug_comm" ] || continue
        rug_name=$(read_first_line "$rug_comm")
        case "$rug_name" in
            power-profiles-*|tuned*|cpupower*|thermald|auto-cpufreq*|cpufreqd|ondemand*)
                log_info "Userspace service that may change the governor is running: $rug_name"
                rug_found=1
                ;;
        esac
    done
    [ "$rug_found" -eq 1 ] || log_info "No known governor-changing userspace service is running"
}

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create evidence directory $OUT_DIR"

ROOT=$(cpufreq_cpu_root)
policies=""
for p in "$ROOT"/cpufreq/policy*; do
    [ -d "$p" ] && policies="$policies $p"
done
if [ -z "$policies" ]; then
    test_result_finish SKIP "No cpufreq policy under $ROOT/cpufreq, cpufreq not registered on this image (CPUFreq_ABI_Integrity fails a DT DVFS CPU without policy)"
fi

# Settle: userspace governor services act after boot, so wait for uptime.
up=$(uptime_seconds) || test_result_finish FAIL "Cannot read uptime from $UPTIME_FILE"
log_info "Settle target ${SETTLE}s, uptime ${up}s"
while [ "$up" -lt "$SETTLE" ]; do
    sleep 1
    up=$(uptime_seconds) || test_result_finish FAIL "Cannot read uptime from $UPTIME_FILE"
done
log_info "Uptime ${up}s reached settle ${SETTLE}s"

cfg_default=""
cfg_rc=0
cfg_default=$(default_governor_from_config) || cfg_rc=$?
case "$cfg_rc" in
    0) log_info "Kernel config default governor: $cfg_default" ;;
    1) log_warn "Kernel config records no CONFIG_CPU_FREQ_DEFAULT_GOV_* choice" ;;
    *) log_warn "Kernel config is not readable (no /proc/config.gz or /boot config)" ;;
esac

expected_src="parameter"
if [ -z "$EXPECTED" ]; then
    if [ -z "$cfg_default" ]; then
        test_result_finish SKIP "EXPECTED unset and kernel config default governor unavailable (rc=$cfg_rc), pass --expected or expose /proc/config.gz"
    fi
    EXPECTED="$cfg_default"
    expected_src="kernel config"
fi
EXPECTED=$(printf '%s' "$EXPECTED" | tr '[:upper:]' '[:lower:]')
EXP_UP=$(printf '%s' "$EXPECTED" | tr '[:lower:]' '[:upper:]')
log_info "Expected governor: $EXPECTED (from $expected_src)"
if [ "$EXPECTED" = walt ]; then
    log_info "walt is a downstream governor, absent from upstream kernels"
fi

dmesg 2>/dev/null | grep -i 'cpufreq.*governor\|governor.*cpufreq' | sed -n '1,5p' | while IFS= read -r l; do
    log_info "boot log: $l"
done
report_userspace_governor_services

# Expected governor must be built in.
gov_cfg=$(cfg_state "CONFIG_CPU_FREQ_GOV_$EXP_UP") || gov_cfg=unknown
log_info "CONFIG_CPU_FREQ_GOV_$EXP_UP=$gov_cfg"
case "$gov_cfg" in
    y) test_result_record PASS "Expected governor $EXPECTED is built in (CONFIG_CPU_FREQ_GOV_$EXP_UP=y)" ;;
    unknown) log_warn "Cannot verify CONFIG_CPU_FREQ_GOV_$EXP_UP, kernel config unreadable" ;;
    *) test_result_record FAIL "Expected governor $EXPECTED is not built in (CONFIG_CPU_FREQ_GOV_$EXP_UP=$gov_cfg)" ;;
esac

if [ -n "$cfg_default" ] && [ "$cfg_default" != "$EXPECTED" ]; then
    log_info "EXPECTED $EXPECTED differs from kernel config default $cfg_default"
fi

printf '%s\n' "policy cpus governor available" >"$OUT_DIR/policies.txt"
for p in $policies; do
    name=${p##*/}
    gov=$(read_first_line "$p/scaling_governor")
    avail=$(read_first_line "$p/scaling_available_governors")
    related=$(read_first_line "$p/related_cpus")
    printf '%s [%s] %s {%s}\n' "$name" "$related" "$gov" "$avail" | tee -a "$OUT_DIR/policies.txt"
    if [ -z "$gov" ]; then
        test_result_record FAIL "$name has no readable scaling_governor"
        continue
    fi
    if [ -z "$avail" ]; then
        test_result_record FAIL "$name has no readable scaling_available_governors"
        continue
    fi
    in_avail=0
    for g in $avail; do
        if [ "$g" = "$EXPECTED" ]; then in_avail=1; fi
    done
    if [ "$in_avail" -eq 0 ]; then
        test_result_record FAIL "$name: expected governor $EXPECTED not in scaling_available_governors ($avail)"
        continue
    fi
    if [ "$gov" != "$EXPECTED" ]; then
        if [ -n "$cfg_default" ] && [ "$gov" != "$cfg_default" ]; then
            hint="changed from kernel default $cfg_default after boot"
        else
            hint="kernel default is $cfg_default"
        fi
        test_result_record FAIL "$name uses governor $gov, expected $EXPECTED ($hint)"
        continue
    fi
    # Every CPU of the policy must report the same governor.
    if [ -z "$related" ]; then
        test_result_record FAIL "$name has no readable related_cpus"
        continue
    fi
    group_bad=""
    for c in $related; do
        cg=$(read_first_line "$ROOT/cpu$c/cpufreq/scaling_governor")
        if [ -n "$cg" ] && [ "$cg" != "$gov" ]; then
            group_bad="$group_bad cpu$c=$cg"
        fi
    done
    if [ -n "$group_bad" ]; then
        test_result_record FAIL "$name related_cpus [$related] disagree with $gov:$group_bad"
    else
        test_result_record PASS "$name uses $EXPECTED, available, related_cpus [$related] agree"
    fi
done

test_result_finish
