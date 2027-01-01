#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the CoreSight remote ETM suites. A remote ETM is an ETM on a
# DSP or modem processor (ADSP, CDSP, MPSS) that the kernel enables through a
# QMI request to the remote processor and that streams into a TMC sink through
# the CoreSight funnels. The driver is the posted qcom,coresight-remote-etm
# series (binding Documentation/devicetree/bindings/arm/
# qcom,coresight-remote-etm.yaml, present on qcom-next). Source with
# functestlib.sh and coresight_common.sh already loaded.

CRE_COMPAT='qcom,coresight-remote-etm'
CRE_ROOT="${CRE_ROOT:-/sys/bus/coresight/devices}"
CORESIGHT_WRITE_LOG=1
export CORESIGHT_WRITE_LOG

# cre_dsp_of <text>
# Print the processor a remote ETM serves (adsp, cdsp, gpdsp, modem, wpss,
# slpi) from its DT label, node name or device name, "unknown" otherwise.
cre_dsp_of() {
    cdo_t=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$cdo_t" in
        *gpdsp*) printf 'gpdsp\n' ;;
        *adsp*|*lpass*) printf 'adsp\n' ;;
        *cdsp*) printf 'cdsp\n' ;;
        *modem*|*mpss*) printf 'modem\n' ;;
        *wpss*) printf 'wpss\n' ;;
        *slpi*) printf 'slpi\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

# cre_discover <sysfs-root> <out-file>
# Write "<device>|<processor>|<dt-node>" for every enabled
# qcom,coresight-remote-etm node, "-" as device when the node has no
# registered CoreSight device, then every registered *remote*etm* or
# *qmi*etm* device without a DT match. Return 1 when nothing was found.
cre_discover() {
    : >"$2" || return 1
    cd_nodes="${2}.nodes"
    dt_list_compatible_nodes "$CRE_COMPAT" fixed >"$cd_nodes" 2>/dev/null || : >"$cd_nodes"
    while IFS= read -r cd_node; do
        [ -n "$cd_node" ] || continue
        cd_dev=""
        cd_dev=$(coresight_device_for_dt_node "$1" "$cd_node") || cd_dev=""
        cd_label=$( (tr -d '\000' <"$cd_node/label") 2>/dev/null) || cd_label=""
        cd_name=${cd_dev##*/}
        printf '%s|%s|%s\n' "${cd_name:--}" "$(cre_dsp_of "$cd_label ${cd_node##*/} $cd_name")" "$cd_node" >>"$2"
    done <"$cd_nodes"
    for cd_dev in "$1"/*remote*etm* "$1"/*qmi*etm*; do
        [ -d "$cd_dev" ] || continue
        cd_name=${cd_dev##*/}
        grep -q "^$cd_name|" "$2" && continue
        printf '%s|%s|-\n' "$cd_name" "$(cre_dsp_of "$cd_name")" >>"$2"
    done
    [ -s "$2" ]
}

# cre_absent_reason <out-file>
# Print why no remote ETM device is usable. Return 0 for a SKIP (driver or
# node not in this image), 1 for a FAIL (enabled DT node and driver enabled
# in the kernel config, but no device registered).
cre_absent_reason() {
    car_cfg=""
    for car_sym in CORESIGHT_REMOTE_ETM CORESIGHT_QMI_ETM; do
        car_v=$(kernel_config_state "CONFIG_$car_sym" 2>/dev/null) || car_v=""
        car_cfg="$car_cfg CONFIG_$car_sym=${car_v:-unset}"
    done
    if [ -s "$1" ]; then
        case "$car_cfg" in
            *=y*|*=m*)
                printf 'The device tree has enabled %s nodes (%s) and the kernel config enables the driver (%s) but no remote ETM CoreSight device is registered under %s\n' \
                    "$CRE_COMPAT" "$(awk -F'|' '{ printf "%s ", $3 }' "$1")" "${car_cfg# }" "$CRE_ROOT"
                return 1
                ;;
        esac
        printf 'The device tree has enabled %s nodes but the remote ETM driver is not in this kernel (%s), it is a downstream/posted series (qcom,coresight-remote-etm binding only)\n' \
            "$CRE_COMPAT" "${car_cfg# }"
        return 0
    fi
    printf 'No enabled %s node in the live device tree and no remote ETM device under %s (%s): the remote ETM driver and its DT nodes are not in this image\n' \
        "$CRE_COMPAT" "$CRE_ROOT" "${car_cfg# }"
    return 0
}

# cre_rproc_for_dsp <processor>
# Print the remoteproc sysfs path serving a processor name, 1 when none.
cre_rproc_for_dsp() {
    case "$1" in
        unknown|'') return 1 ;;
    esac
    for crd_p in /sys/class/remoteproc/remoteproc*; do
        [ -d "$crd_p" ] || continue
        crd_n=""
        crd_f=""
        [ -r "$crd_p/name" ] && IFS= read -r crd_n <"$crd_p/name"
        [ -r "$crd_p/firmware" ] && IFS= read -r crd_f <"$crd_p/firmware"
        case "$crd_n $crd_f" in
            *"$1"*)
                printf '%s\n' "$crd_p"
                return 0
                ;;
            *mpss*)
                if [ "$1" = modem ]; then
                    printf '%s\n' "$crd_p"
                    return 0
                fi
                ;;
        esac
    done
    return 1
}

# cre_select <out-dir> <processor-filter>
# Prepare a remote ETM suite: discover the remote ETMs, require root and write
# <out-dir>/targets.txt with "<device>|<processor>|<sink-dir>|<remoteproc>"
# for every instance of the filter (comma or space separated, default all).
# Finishes the test with SKIP when the driver or node is absent, FAIL when
# the driver is enabled but a node has no device. A remote ETM without a
# reachable sink is written with "-" as sink.
cre_select() {
    if [ ! -d "$CRE_ROOT" ]; then
        cs_reason=$(coresight_bus_absent_reason)
        case $? in
            1) test_result_finish FAIL "$cs_reason" ;;
            *) test_result_finish SKIP "$cs_reason" ;;
        esac
    fi
    cre_discover "$CRE_ROOT" "$1/remote-etm-all.txt" || :
    log_info "Remote ETM discovery (device|processor|dt-node): $(tr '\n' ';' <"$1/remote-etm-all.txt")"
    if ! awk -F'|' '$1 != "-" { f = 1 } END { exit !f }' "$1/remote-etm-all.txt"; then
        cs_reason=$(cre_absent_reason "$1/remote-etm-all.txt")
        case $? in
            1) test_result_finish FAIL "$cs_reason" ;;
            *) test_result_finish SKIP "$cs_reason" ;;
        esac
    fi
    if [ "$(id -u)" -ne 0 ]; then
        test_result_finish SKIP "Enabling the discovered remote ETMs needs root (running as uid $(id -u))"
    fi
    : >"$1/targets.txt"
    cs_filter=$(printf '%s' "$2" | tr ',' ' ')
    while IFS='|' read -r cs_dev cs_dsp cs_node; do
        if [ "$cs_dev" = - ]; then
            test_result_record FAIL "Remote ETM DT node ${cs_node##*/} ($cs_dsp) has no registered CoreSight device although other remote ETMs registered, the driver probe for it failed"
            continue
        fi
        if [ -n "$cs_filter" ]; then
            case " $cs_filter " in
                *" $cs_dsp "*|*" $cs_dev "*) ;;
                *) continue ;;
            esac
        fi
        cs_sink=$(coresight_find_sink "$CRE_ROOT/$cs_dev" /dev "") || cs_sink=-
        cs_rp=$(cre_rproc_for_dsp "$cs_dsp") || cs_rp=-
        printf '%s|%s|%s|%s\n' "$cs_dev" "$cs_dsp" "$cs_sink" "$cs_rp" >>"$1/targets.txt"
        log_info "[remote-etm] $cs_dev processor=$cs_dsp sink=${cs_sink##*/} remoteproc=${cs_rp##*/} state=$(get_remoteproc_state "$cs_rp" 2>/dev/null || printf '-') traceid-attr=$([ -r "$CRE_ROOT/$cs_dev/traceid" ] || [ -r "$CRE_ROOT/$cs_dev/mgmt/trctraceid" ] && printf yes || printf no)"
    done <"$1/remote-etm-all.txt"
    if [ ! -s "$1/targets.txt" ]; then
        test_result_finish_skip_unless_failed "No remote ETM matches --dsp '$2' (discovered: $(awk -F'|' '{ printf "%s(%s) ", $1, $2 }' "$1/remote-etm-all.txt"))"
    fi
}

# cre_target_gate <processor> <remoteproc-path> <sink>
# Return 4 and print the reason when a target cannot be traced: its processor
# is not running (a remote ETM cannot be enabled on a stopped DSP) or no
# readable sink is reachable. Return 1 with a reason when no sink is reachable
# although TMC character devices exist.
cre_target_gate() {
    if [ "$3" = - ]; then
        cg_devs=""
        for cg_d in /dev/tmc_et*; do
            [ -c "$cg_d" ] && cg_devs="$cg_devs $cg_d"
        done
        if [ -n "$cg_devs" ]; then
            printf 'no readable TMC sink is reachable through the output connections of the remote ETM although%s exist\n' "$cg_devs"
            return 1
        fi
        printf 'no TMC character device (/dev/tmc_et*) exists, nothing can be captured\n'
        return 4
    fi
    if [ "$2" != - ]; then
        cg_state=$(get_remoteproc_state "$2")
        case "$cg_state" in
            running|attached) ;;
            *)
                printf '%s (%s) is %s, not running, a remote ETM is only enabled on a running processor\n' "${2##*/}" "$1" "${cg_state:-unreadable}"
                return 4
                ;;
        esac
    fi
    return 0
}

# cre_idle_check
# Return 4 with the offender when any CoreSight source or sink is enabled.
cre_idle_check() {
    for ci_flag in "$CRE_ROOT"/*/enable_source "$CRE_ROOT"/*/enable_sink; do
        [ -e "$ci_flag" ] || continue
        if [ "$(cat "$ci_flag" 2>/dev/null)" != 0 ]; then
            printf 'Trace component already active: %s, existing tracing is left untouched\n' "$ci_flag"
            return 4
        fi
    done
    return 0
}

# cre_ids_remote <ids-file> <trace-id|->
# Print the data bytes attributed to the remote ETM: the bytes of its
# exported trace ID, or without one the bytes of every ID in the capture (only
# the remote source was enabled).
cre_ids_remote() {
    if [ "$2" != - ]; then
        coresight_id_bytes "$1" "$2"
    else
        awk '$1 != 0 { n += $2 } END { print n + 0 }' "$1"
    fi
}

# cre_capture_note <out-dir> <message>
# Print a cre_capture failure message and keep the first one in
# <out-dir>/fail-reason.txt, so the runners report the deciding line and not
# the restore lines logged after it.
cre_capture_note() {
    printf '%s\n' "$2"
    [ -s "$1/fail-reason.txt" ] || printf '%s\n' "$2" >"$1/fail-reason.txt" 2>/dev/null
}

# cre_capture_fail <out-dir> <message> [rc]
# cre_capture_note, then leave the cre_capture subshell with rc (default 1).
cre_capture_fail() {
    cre_capture_note "$1" "$2"
    exit "${3:-1}"
}

# cre_fail_reason <out-dir> <log>
# Print why a capture failed: the recorded fail-reason.txt, else the first
# failure line of <log> (Cannot, Could not, failed, busy, stuck, refused),
# else its last line that is not a [sysfs] write record.
cre_fail_reason() {
    if [ -s "$1/fail-reason.txt" ]; then
        head -n 1 "$1/fail-reason.txt"
        return 0
    fi
    cfr_l=$(grep -v -F '[sysfs]' "$2" 2>/dev/null | grep -i -E 'cannot|could not|failed|busy|stuck|refus|does not' | head -n 1)
    [ -n "$cfr_l" ] || cfr_l=$(grep -v -F '[sysfs]' "$2" 2>/dev/null | tail -n 1)
    printf '%s\n' "${cfr_l:-no reason logged in $2}"
}

# cre_capture <device> <sink-dir> <out-dir> <seconds> [activity-command]
# Enable the sink and the remote ETM, keep the processor busy for <seconds>
# (the activity command when given, otherwise only the processor's own
# execution), disable the source, read the sink and decode the formatter
# frames. Writes <out-dir>/trace.bin, ids.txt (trace-id bytes),
# remote-bytes.txt, traceid.txt ("-" when the source exports no trace ID) and
# timing-ns.txt with the enable and disable write latency in nanoseconds, each
# checked against /proc/uptime by clock_ns_interval and "-" when the wall
# clock stepped during that write. The activity command reads /dev/null.
# Owned controls are restored on every exit. Logs stdout. Return 0 captured,
# 1 failed, 4 when a component is busy.
cre_capture() (
    cc_name=$1
    cc_sink=$2
    cc_out=$3
    cc_secs=$4
    cc_act=${5:-}
    cc_src="$CRE_ROOT/$cc_name"
    rm -f "$cc_out/fail-reason.txt"
    cc_msg=$(cre_idle_check) || cre_capture_fail "$cc_out" "$cc_msg" 4
    cc_src_on=0
    cc_sink_on=0
    cc_rc=0
    trap 'cc_rc=$?
        trap - 0
        if [ "$cc_src_on" = 1 ]; then coresight_write "$cc_src/enable_source" 0 || { cre_capture_note "$cc_out" "Could not disable $cc_name on exit" >&2; cc_rc=1; }; fi
        if [ "$cc_sink_on" = 1 ]; then coresight_write "$cc_sink/enable_sink" 0 || { cre_capture_note "$cc_out" "Could not disable ${cc_sink##*/} on exit" >&2; cc_rc=1; }; fi
        exit "$cc_rc"' 0
    trap 'exit 1' HUP INT TERM
    cc_sink_on=1
    coresight_write "$cc_sink/enable_sink" 1 || cre_capture_fail "$cc_out" "Cannot enable sink ${cc_sink##*/}"
    cc_src_on=1
    read -r cc_u0 _ </proc/uptime 2>/dev/null || cc_u0=""
    cc_t0=$(get_clock_ns 2>/dev/null) || cc_t0=""
    if ! coresight_try_write "$cc_src/enable_source" 1 "$cc_out/enable.err"; then
        cc_src_on=0
        cre_capture_fail "$cc_out" "Cannot enable $cc_name into ${cc_sink##*/}: $(cat "$cc_out/enable.err" 2>/dev/null)"
    fi
    [ "$(cat "$cc_src/enable_source" 2>/dev/null)" = 1 ] || cre_capture_fail "$cc_out" "$cc_name enable_source reads '$(cat "$cc_src/enable_source" 2>/dev/null)', not 1, after enabling"
    cc_t1=$(get_clock_ns 2>/dev/null) || cc_t1=""
    read -r cc_u1 _ </proc/uptime 2>/dev/null || cc_u1=""
    cc_id=-
    cc_v=$(coresight_source_traceid "$cc_src") && cc_id=$cc_v
    printf '%s\n' "$cc_id" >"$cc_out/traceid.txt"
    echo "$cc_name enabled into ${cc_sink##*/}, remote trace ID $cc_id, running for ${cc_secs}s ${cc_act:+with activity: $cc_act}"
    cc_end=$(($(get_monotonic_seconds) + cc_secs))
    if [ -n "$cc_act" ]; then
        run_with_managed_timeout "$((cc_secs + 20))" "$cc_out" cre-activity sh -c "$cc_act" </dev/null >"$cc_out/activity.log" 2>&1 ||
            echo "Activity command exited nonzero, see tail: $(tail -n 3 "$cc_out/activity.log" 2>/dev/null | tr '\n' ';')"
    fi
    while [ "$(get_monotonic_seconds)" -lt "$cc_end" ]; do
        sleep 1
    done
    read -r cc_u2 _ </proc/uptime 2>/dev/null || cc_u2=""
    cc_t2=$(get_clock_ns 2>/dev/null) || cc_t2=""
    coresight_write "$cc_src/enable_source" 0 || cre_capture_fail "$cc_out" "Cannot disable $cc_name (reads $(cat "$cc_src/enable_source" 2>/dev/null)), the source is stuck"
    cc_src_on=0
    cc_t3=$(get_clock_ns 2>/dev/null) || cc_t3=""
    read -r cc_u3 _ </proc/uptime 2>/dev/null || cc_u3=""
    cc_en=$(clock_ns_interval "$cc_t0" "$cc_t1" "$cc_u0" "$cc_u1") || cc_en=-
    cc_dis=$(clock_ns_interval "$cc_t2" "$cc_t3" "$cc_u2" "$cc_u3") || cc_dis=-
    printf '%s %s\n' "$cc_en" "$cc_dis" >"$cc_out/timing-ns.txt"
    echo "Write latency (ns, '-' when the wall clock stepped during the write): enable $cc_en disable $cc_dis"
    run_with_managed_timeout 30 "$cc_out" cre-read cat "/dev/${cc_sink##*/}" >"$cc_out/trace.bin" || cre_capture_fail "$cc_out" "Reading /dev/${cc_sink##*/} failed"
    cc_bytes=$(wc -c <"$cc_out/trace.bin" | tr -d ' ')
    coresight_frame_decode "$cc_out/trace.bin" ids "" 4194304 >"$cc_out/ids.txt"
    cc_rb=$(cre_ids_remote "$cc_out/ids.txt" "$cc_id")
    printf '%s\n' "$cc_rb" >"$cc_out/remote-bytes.txt"
    echo "Read $cc_bytes bytes from ${cc_sink##*/}, trace IDs (id bytes): $(tr '\n' ';' <"$cc_out/ids.txt"), remote ETM bytes $cc_rb"
)

# cre_clock_prepare
# Seed the wall clock before the first log line (LAVA boards boot at 1970 or
# the build date) and wait, bounded, for time sync once, then print it.
# Durations stay on the monotonic helpers: the clock can still step later.
cre_clock_prepare() {
    ensure_reasonable_clock || log_warn "The system clock could not be seeded, log timestamps can be off until NTP syncs"
    wait_for_time_sync || log_warn "The clock is not synchronized yet, a later NTP step can move log timestamps"
    log_info "Wall clock: $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null), uptime $(cut -d' ' -f1 /proc/uptime 2>/dev/null)s"
}

# Counting rules of coresight_kernel_faults, printed with every scan.
CRE_FAULT_RULES="fault blocks from modules coresight|tmc_|etm4|etm_|ete_|stm_|tpdm|tpda|tnoc|ctcu|funnel|replicator; lines 'coresight <device>: ...' with Error|Fail|Timeout|Unable"

# cre_kernel_check <mark> <out-dir> <what>
# Scan the kernel log since <mark> for CoreSight driver faults. Prints the
# scan parameters, every counted line (KERNEL-FAULT) and every line dropped
# as a known issue (KNOWN-ISSUE) with its rule, and a summary.
# CRE_FAULT_FIRST holds the first counted line. Returns 1 when a line was
# counted, 0 when clean, and 0 with a "not evaluated" warning when the
# kernel log is unreadable (no clean verdict is claimed).
cre_kernel_check() {
    CRE_FAULT_FIRST=""
    if ! kernel_log_since "$1" "$2/kernel-during-test.log"; then
        log_warn "Kernel fault scan during $3 not evaluated: the kernel log (dmesg) is unreadable, mark $1"
        return 0
    fi
    ckc_lines=$(wc -l <"$2/kernel-during-test.log" 2>/dev/null | tr -d ' ')
    log_info "Kernel fault scan during $3: source=dmesg window=since mark $1 (${KERNEL_LOG_SINCE_STATUS:-unknown}) lines=${ckc_lines:-0} counted: $CRE_FAULT_RULES; known issue (not counted): '$CORESIGHT_KNOWN_FAULT_REGEX' ($CORESIGHT_KNOWN_FAULT_ISSUE)"
    ckc_rc=0
    if coresight_kernel_faults "$2/kernel-during-test.log" "$2/kernel-cs-faults.log" "$2/kernel-known-issues.log"; then
        ckc_rc=1
    fi
    ckc_counted=$(grep -c . "$2/kernel-cs-faults.log" 2>/dev/null) || ckc_counted=0
    ckc_known=$(grep -c . "$2/kernel-known-issues.log" 2>/dev/null) || ckc_known=0
    if [ "$ckc_known" -gt 0 ]; then
        log_info "Lines dropped as the known issue $CORESIGHT_KNOWN_FAULT_ISSUE (rule '$CORESIGHT_KNOWN_FAULT_REGEX'):"
        log_file_with_label_escaped KNOWN-ISSUE "$2/kernel-known-issues.log" 20
    fi
    if [ "$ckc_rc" -eq 1 ]; then
        log_info "Counted lines (rule: $CRE_FAULT_RULES):"
        log_file_with_label_escaped KERNEL-FAULT "$2/kernel-cs-faults.log" 40
        CRE_FAULT_FIRST=$(grep -m 1 . "$2/kernel-cs-faults.log" 2>/dev/null | cut -c1-200)
    fi
    log_info "Kernel fault scan summary during $3: collected=$((ckc_counted + ckc_known)) known-issue (not counted)=$ckc_known counted=$ckc_counted${CRE_FAULT_FIRST:+, first counted: $CRE_FAULT_FIRST}"
    return "$ckc_rc"
}

# cre_set_buffer <sink-dir> <bytes> <restore-file>
# Size an ETR sink's buffer for quick decoding, recording the old value in
# <restore-file> for coresight_etr_restore_buffers. Return 0 for any other
# sink (a fixed-size ETF) and 1 when an ETR rejects the size.
cre_set_buffer() {
    [ -e "$1/buf_modes_available" ] || return 0
    coresight_etr_set_buffer "$1" "$2" "$3"
}
