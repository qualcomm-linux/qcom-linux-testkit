#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC content-protected-zone (CPZ) test helpers. Sourced by the
# FastRPC_CPZ_* suites after functestlib.sh and lib_fastrpc.sh.
# The helpers run the tool and report facts (exit status, wall time, status
# lines of the output, the kernel CPZ probe, the remoteproc state); each run.sh
# sequences the runs and decides PASS, FAIL or SKIP.
#
# The payload is the migrate_to_cpz FastRPC application with its stub and DSP
# skeleton, which no image ships: <top>/migrate_to_cpz,
# <top>/libmigrate_to_cpz.so and <top>/libmigrate_to_cpz_skel.so, or one
# <top>/hexagon_v<NN>/libmigrate_to_cpz_skel.so per Hexagon architecture. It
# comes from the path the user pushed to the target (--bin, the binary or its
# directory) or from the top directory of the CI-staged fastrpc-cpz.tar.gz
# (APP_FALLBACK_DIR, --app-dir). Nothing is downloaded here.

# shellcheck disable=SC2034 # CPZ_* settings and results are read by the run.sh files.
CPZ_PAYLOAD_FILE="fastrpc-cpz.tar.gz"
# The DSP or the FastRPC driver refusing the migration. 0x80000414 is
# DSP_AEE_EOFFSET (0x80000400) + AEE_EUNSUPPORTED (0x14).
CPZ_UNSUPPORTED_RE='cpz[^[:alnum:]]*(is )?(not supported|unsupported|not available)|content.protect[^[:cntrl:]]*(not supported|unsupported)|0x80000414'
CPZ_DEFAULT_SUCCESS_RE='(^|[^a-z])success(ful|fully)?([^a-z]|$)|^[[:space:]]*\[PASS\]'
# A failure reported next to a success line: a [FAIL] line, "unsuccessful", or
# a non-zero failure or error count.
CPZ_FAILURE_RE='^[[:space:]]*\[FAIL\]|unsuccess|(fail|failed|errors?)[^a-z0-9]*[:=][^a-z0-9]*[1-9]'
# The run never reached the migration: the loader could not resolve the stub,
# the binary rejected its arguments (a wrong --args template), or the FastRPC
# session or skeleton could not be opened. 0x80000406 is DSP_AEE_EOFFSET +
# AEE_EUNABLETOLOAD (0x006).
CPZ_SETUP_FAIL_RE='error while loading shared libraries|cannot open shared object file|^[[:space:]]*usage:|(unknown|invalid|unrecognized|illegal) option|(remote_handle(64)?_open|handle_open)[^[:cntrl:]]*(fail|error|0x)|0x80000406|(fail(ed)? to|unable to|cannot|could not) (load|open)'
# The DSP or the kernel refused the migration itself: the QuRT CPZ migration
# codes, DSP_AEE_EOFFSET + AEE_EQURTMIGRATESECURE (0x159) or
# AEE_EQURTWRITABLEMEM (0x155), or a refused secure-heap allocation (only
# clients migrating to CPZ use that heap). A CPZ_UNSUPPORTED_RE line counts too.
CPZ_REFUSAL_RE='0x80000559|0x80000555|secure[ _-]?(heap|memory|buffer)[^[:cntrl:]]*(fail|denied|refused|error|-12|enomem)|(fail(ed)?|denied|refused|unable|cannot|could not)[^[:cntrl:]]*secure[ _-]?(heap|memory|buffer)'

# cpz_defaults
# Set the options shared by the CPZ suites to their defaults. No environment
# variable is read; the CLI overrides them.
cpz_defaults() {
    CPZ_BIN=""
    CPZ_APP_DIR=""
    CPZ_SKEL_NAME="libmigrate_to_cpz_skel.so"
    CPZ_ARGS="-d @DOMAIN@ -U @PD@"
    CPZ_SUCCESS_RE=""
    CPZ_DOMAIN_NAME=""
    CPZ_PD_MODE="both"
    CPZ_TIMEOUT=120
}

# cpz_usage_common
# Print the options shared by the CPZ suites. Output: text on stdout.
cpz_usage_common() {
    cat <<EOF
  --bin <path>           migrate_to_cpz pushed to the target: the binary or the directory
                         holding it, its stub and DSP skeleton
  --app-dir <dir>        top directory of the CI-staged $CPZ_PAYLOAD_FILE (APP_FALLBACK_DIR),
                         used without --bin
  --skel-name <file>     DSP skeleton the binary loads (default libmigrate_to_cpz_skel.so)
  --args <template>      arguments, @DOMAIN@ and @PD@ are substituted (default "-d @DOMAIN@ -U @PD@")
  --success-regex <ere>  success line, case-insensitive (default: success or a [PASS] line)
  --domain-name <name>   one domain: adsp|cdsp|cdsp1|gdsp0|gdsp1 (default: discover)
  --pd-mode <both|signed-only|unsigned-only> (default both)
  --timeout <sec>        bound of one run (default 120)
EOF
}

# cpz_parse_common ARGC OPTION VALUE
# Consume one shared option. Returns 0 when consumed (the caller shifts 2),
# 1 for an option that is not shared, 2 when the value is missing.
cpz_parse_common() {
    case "$2" in
        --bin|--app-dir|--skel-name|--args|--success-regex|--domain-name|--pd-mode|--timeout)
            [ "$1" -ge 2 ] || return 2
            ;;
        *)
            return 1
            ;;
    esac
    case "$2" in
        --bin) CPZ_BIN="$3" ;;
        --app-dir) CPZ_APP_DIR="$3" ;;
        --skel-name) CPZ_SKEL_NAME="$3" ;;
        --args) CPZ_ARGS="$3" ;;
        --success-regex) CPZ_SUCCESS_RE="$3" ;;
        --domain-name) CPZ_DOMAIN_NAME="$3" ;;
        --pd-mode) CPZ_PD_MODE="$3" ;;
        --timeout) CPZ_TIMEOUT="$3" ;;
    esac
    return 0
}

# cpz_is_uint VALUE
# Returns 0 for a non-empty decimal number.
cpz_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# cpz_validate_common
# Check the shared options. Output: the reason on stdout when invalid.
# Returns 0 when valid.
cpz_validate_common() {
    # run_with_bounded_timeout refuses a leading zero, so 0 and 060 are invalid.
    if ! cpz_is_uint "$CPZ_TIMEOUT" || [ "${CPZ_TIMEOUT#0}" != "$CPZ_TIMEOUT" ]; then
        echo "--timeout must be a positive integer without leading zeros, got '$CPZ_TIMEOUT'"
        return 1
    fi
    case "$CPZ_PD_MODE" in
        both|signed-only|unsigned-only) ;;
        *) echo "--pd-mode must be both, signed-only or unsigned-only, got '$CPZ_PD_MODE'"; return 1 ;;
    esac
    case "$CPZ_SKEL_NAME" in
        ''|*/*) echo "--skel-name must be a file name, got '$CPZ_SKEL_NAME'"; return 1 ;;
    esac
    case "$CPZ_ARGS" in
        *@DOMAIN@*) ;;
        *) echo "--args must contain @DOMAIN@, got '$CPZ_ARGS'"; return 1 ;;
    esac
    return 0
}

# cpz_prepare_payload WORKDIR
# Resolve migrate_to_cpz through fastrpc_payload_prepare (--bin, then
# --app-dir). Ends the test with SKIP when no payload is provided and FAIL when
# the given one is unusable. Sets CPZ_BIN and CPZ_BIN_DIR.
cpz_prepare_payload() {
    fastrpc_payload_prepare migrate_to_cpz "" "" "$1" "$CPZ_BIN" "$CPZ_APP_DIR"
    case $? in
        0) ;;
        1) test_result_finish SKIP "$TESTNAME SKIP - migrate_to_cpz not provided ($FASTRPC_PAYLOAD_REASON): push it with its stub and skeleton and pass --bin (YAML CPZ_BIN), or stage $CPZ_PAYLOAD_FILE through APP_FALLBACK_DIR; no image ships the CPZ test" ;;
        2) test_result_finish FAIL "$TESTNAME FAIL - --bin: $FASTRPC_PAYLOAD_REASON" ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - migrate_to_cpz payload unusable: $FASTRPC_PAYLOAD_REASON" ;;
    esac
    CPZ_BIN="$FASTRPC_APP_BIN"
    CPZ_BIN_DIR="$FASTRPC_APP_DIR"
    log_info "[CPZ-PAYLOAD] binary=$CPZ_BIN source=$FASTRPC_APP_SOURCE skel=$CPZ_SKEL_NAME"
}

# cpz_targets WORKDIR
# Write "DOMAIN_ID PD SKEL_DIR" for every runnable domain and PD whose DSP has
# a skeleton in the payload to WORKDIR/targets.txt, and "DOMAIN reason" for
# each runnable domain without one to WORKDIR/noskel.txt. Reads the
# lib_fastrpc.sh selection globals (CLI_DOMAIN_NAME, PD_MODE, ...).
cpz_targets() {
    : >"$1/targets.txt"
    : >"$1/noskel.txt"
    for ct_d in $(resolve_domains_to_test); do
        ct_name=$(domain_to_name "$ct_d")
        if ! fastrpc_domain_endpoint_available "$ct_d"; then
            log_info "[CPZ-DISCOVERY] domain=$ct_name eligible=no reason=endpoint-absent"
            continue
        fi
        if ! fastrpc_domain_ready "$ct_d"; then
            log_info "[CPZ-DISCOVERY] domain=$ct_name eligible=no reason=not-ready"
            continue
        fi
        if ! fastrpc_select_skel_dir "$CPZ_BIN_DIR" "$CPZ_SKEL_NAME" "$ct_d" "$1"; then
            log_info "[CPZ-DISCOVERY] domain=$ct_name eligible=no reason=skeleton-unavailable detail='$FASTRPC_SKEL_REASON'"
            printf '%s %s\n' "$ct_name" "$FASTRPC_SKEL_REASON" >>"$1/noskel.txt"
            continue
        fi
        ct_pds=$(effective_pds_for_domain "$ct_d")
        log_info "[CPZ-DISCOVERY] domain=$ct_name id=$ct_d eligible=yes pds='$ct_pds' skel_dir=$FASTRPC_SKEL_DIR skel_arch=$FASTRPC_SKEL_ARCH dsp_arch=${FASTRPC_DSP_ARCH:-unknown} arch_source=${FASTRPC_DSP_ARCH_SOURCE:-none}"
        for ct_pd in $ct_pds; do
            printf '%s %s %s\n' "$ct_d" "$ct_pd" "$FASTRPC_SKEL_DIR" >>"$1/targets.txt"
        done
    done
}

# cpz_run DOMAIN PD SKEL_DIR OUTDIR
# Run migrate_to_cpz once, bounded by CPZ_TIMEOUT, from its own directory with
# its stub and the domain's skeleton on the search paths. Creates OUTDIR,
# writes OUTDIR/run.log and prints its tail. Sets CPZ_RC and CPZ_MS (wall
# time). Returns CPZ_RC.
cpz_run() {
    mkdir -p "$4"
    cr_args=$(printf '%s\n' "$CPZ_ARGS" | sed -e "s/@DOMAIN@/$1/g" -e "s/@PD@/$2/g")
    log_info "[CPZ-RUN] $CPZ_BIN $cr_args (timeout ${CPZ_TIMEOUT}s, skel_dir=$3)"
    cr_t0=$(get_monotonic_ms)
    # shellcheck disable=SC2086 # the argument template is word-split on purpose
    (
        fastrpc_payload_env "$CPZ_BIN_DIR" "$3"
        cd "$CPZ_BIN_DIR" || exit 127
        # 10 ms polls keep the timeout wrapper out of the measured wall time;
        # a stopped run.sh also stops the client.
        # shellcheck disable=SC2034 # read by run_with_bounded_timeout
        BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
        trap 'bounded_timeout_cancel >/dev/null 2>&1; exit 143' HUP INT TERM
        run_with_bounded_timeout "$CPZ_TIMEOUT" "$CPZ_BIN" $cr_args
    ) <"/dev/null" >"$4/run.log" 2>&1
    CPZ_RC=$?
    CPZ_MS=$(( $(get_monotonic_ms) - cr_t0 ))
    log_info "[CPZ-RUN] rc=$CPZ_RC elapsed_ms=$CPZ_MS log=$4/run.log, tail:"
    tail -n 25 "$4/run.log"
    return "$CPZ_RC"
}

# cpz_success_line LOG / cpz_failure_line LOG / cpz_unsupported_line LOG
# Print the first output line reporting success (CPZ_SUCCESS_RE, else the
# default), a failure (CPZ_FAILURE_RE) or a refused CPZ migration
# (CPZ_UNSUPPORTED_RE), cut to 200 characters; nothing when there is none.
cpz_success_line() {
    grep -Eim 1 -- "${CPZ_SUCCESS_RE:-$CPZ_DEFAULT_SUCCESS_RE}" "$1" 2>/dev/null | cut -c1-200
}

cpz_failure_line() {
    grep -Eim 1 -- "$CPZ_FAILURE_RE" "$1" 2>/dev/null | cut -c1-200
}

cpz_unsupported_line() {
    grep -Eim 1 -- "$CPZ_UNSUPPORTED_RE" "$1" 2>/dev/null | cut -c1-200
}

# cpz_setup_failure_line LOG / cpz_refusal_line LOG
# Print the first line showing the run never reached the migration (loader,
# argument or FastRPC open error, CPZ_SETUP_FAIL_RE), or the first line in
# which the DSP or kernel refused the migration (CPZ_UNSUPPORTED_RE or
# CPZ_REFUSAL_RE); nothing when there is none.
cpz_setup_failure_line() {
    # Matched with paths dropped; a line carrying a QuRT CPZ code
    # (0x80000559, 0x80000555) is a CPZ refusal, never a setup error.
    csf_n=$(sed -E 's#[^[:space:]]*/[^[:space:]]*##g' "$1" 2>/dev/null |
        grep -Ein -- "$CPZ_SETUP_FAIL_RE" | grep -Eiv '0x8000055[59]' | head -n 1 | cut -d ':' -f 1)
    [ -n "$csf_n" ] || return 0
    sed -n "${csf_n}p" "$1" | cut -c1-200
}

cpz_refusal_line() {
    # Paths and words naming the test binary or its libraries (the payload
    # directory fastrpc-cpz/, migrate_to_cpz, libmigrate_to_cpz_skel.so) are
    # dropped first, so a path or a banner naming the tool is no evidence.
    cml_n=$(sed -E -e 's#[^[:space:]]*/[^[:space:]]*##g' -e 's/[^[:space:]:]*migrate_to_cpz[^[:space:]:]*//g' "$1" 2>/dev/null |
        grep -Ein -e "$CPZ_UNSUPPORTED_RE" -e "$CPZ_REFUSAL_RE" | head -n 1 | cut -d ':' -f 1)
    [ -n "$cml_n" ] || return 0
    sed -n "${cml_n}p" "$1" | cut -c1-200
}

# cpz_kernel_probe OUTDIR
# Look for the CPZ migration path in the running FastRPC driver: kernel
# symbols of the fastrpc driver (built in, fastrpc_*, or the [fastrpc] module)
# whose name holds cpz or migrat, from /proc/kallsyms. The qcom-next
# drivers/misc/fastrpc.c has none: its ioctl switch has no CPZ request, only
# the secure device node and FASTRPC_ATTR_SECUREMAP mappings. The symbols
# checked go to OUTDIR/kallsyms-fastrpc.txt.
# Sets CPZ_PROBE to present, absent or unknown (no readable kallsyms or no
# fastrpc symbol in it) and CPZ_PROBE_EVIDENCE to the deciding fact.
cpz_kernel_probe() {
    ckp_out="$1/kallsyms-fastrpc.txt"
    if [ ! -r /proc/kallsyms ]; then
        CPZ_PROBE=unknown
        CPZ_PROBE_EVIDENCE="/proc/kallsyms not readable (CONFIG_KALLSYMS off?), the driver's CPZ support cannot be probed"
        return 0
    fi
    awk '$3 ~ /^fastrpc/ || $4 == "[fastrpc]" { print $3, $4 }' /proc/kallsyms >"$ckp_out" 2>/dev/null
    ckp_n=$(wc -l <"$ckp_out" | tr -d ' ')
    if [ "${ckp_n:-0}" -eq 0 ]; then
        CPZ_PROBE=unknown
        CPZ_PROBE_EVIDENCE="no fastrpc driver symbol in /proc/kallsyms, the driver's CPZ support cannot be probed"
        return 0
    fi
    ckp_hit=$(grep -Ei 'cpz|migrat' "$ckp_out" | head -n 5 | tr '\n' ' ')
    if [ -n "$ckp_hit" ]; then
        CPZ_PROBE=present
        CPZ_PROBE_EVIDENCE="fastrpc driver symbol(s) $ckp_hit in /proc/kallsyms"
    else
        CPZ_PROBE=absent
        CPZ_PROBE_EVIDENCE="none of the $ckp_n fastrpc driver symbols in /proc/kallsyms matches cpz|migrat ($ckp_out); the qcom-next drivers/misc/fastrpc.c has no CPZ migration request"
    fi
    return 0
}

# cpz_rproc_state DOMAIN
# Print the remoteproc state of the domain, "unknown" when none is found.
cpz_rproc_state() {
    crs_rec=$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null | head -n 1)
    printf '%s\n' "$crs_rec" | cut -d '|' -f 1 | sed 's/^$/unknown/'
}

# cpz_bin_procs
# Print how many processes run the CPZ test binary (leak check, not a
# system-wide count which other components change).
cpz_bin_procs() {
    cbp_name=$(basename "${CPZ_BIN:-none}" | cut -c1-15)
    cbp_n=0
    for cbp_c in /proc/[0-9]*/comm; do
        [ -r "$cbp_c" ] || continue
        cbp_v=$(cat "$cbp_c" 2>/dev/null)
        [ "$cbp_v" = "$cbp_name" ] && cbp_n=$((cbp_n + 1))
    done
    printf '%s\n' "$cbp_n"
}

# cpz_mem_available_kb
# Print MemAvailable in kB, 0 when unreadable.
cpz_mem_available_kb() {
    awk '/^MemAvailable:/ {print $2; f=1} END {if (!f) print 0}' /proc/meminfo
}

# cpz_stats FILE
# Print "min median max" of the numbers in FILE, one per line.
# Returns 1 when FILE holds no number.
cpz_stats() {
    sort -n "$1" | awk '{ a[NR] = $1 } END {
        if (NR == 0) exit 1
        m = (NR % 2) ? a[(NR + 1) / 2] : int((a[NR / 2] + a[NR / 2 + 1]) / 2)
        print a[1], m, a[NR]
    }'
}
