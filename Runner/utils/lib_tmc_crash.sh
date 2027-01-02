#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the CoreSight TMC crash-data retention suites.
#
# Kernel contract (drivers/hwtracing/coresight/coresight-tmc-core.c, -etr.c):
# - the crash-data code is part of the TMC driver (CONFIG_CORESIGHT_LINK_AND_SINK_TMC),
#   there is no separate Kconfig option;
# - the TMC probe maps the reserved-memory regions named "tracedata" and
#   "metadata" in the TMC DT node's memory-region-names (tmc_get_reserved_region);
#   an ETR then offers "resrv" in buf_modes_available;
# - at panic the ETR saves its trace only in resrv mode (tmc_panic_sync_etr),
#   which AUTO never selects: it must be written to buf_mode_preferred;
# - /dev/crash_<tmc name> is registered at probe only when the metadata region
#   holds a valid record of a previous crash (is_tmc_crashdata_valid), so it
#   never exists on a boot that did not follow a retained crash.
# Every root is overridable for host fixtures.

TMCCRASH_ISSUE="qualcomm-linux/kernel#1779"
TMCCRASH_DT_ROOT="${TMCCRASH_DT_ROOT:-/proc/device-tree}"
TMCCRASH_DEV_DIR="${TMCCRASH_DEV_DIR:-/dev}"
TMCCRASH_CS_ROOT="${TMCCRASH_CS_ROOT:-/sys/bus/coresight/devices}"
TMCCRASH_KALLSYMS="${TMCCRASH_KALLSYMS:-/proc/kallsyms}"
TMCCRASH_SYSRQ_TRIGGER="${TMCCRASH_SYSRQ_TRIGGER:-/proc/sysrq-trigger}"
TMCCRASH_DOWNLOAD_MODE_FILE="${TMCCRASH_DOWNLOAD_MODE_FILE:-/sys/module/qcom_scm/parameters/download_mode}"
TMCCRASH_REBOOT_MODE_FILE="${TMCCRASH_REBOOT_MODE_FILE:-/sys/kernel/reboot/mode}"
TMCCRASH_BOOT_ID_FILE="${TMCCRASH_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

# tmccrash_nodes: print the crash_tmc character device paths, one per line.
tmccrash_nodes() {
    for tcn_p in "$TMCCRASH_DEV_DIR"/crash_tmc_*; do
        [ -e "$tcn_p" ] || continue
        printf '%s\n' "$tcn_p"
    done
}

# tmccrash_tmc_devices: print the bound TMC ETR/ETF devices on the CoreSight
# bus, one path per line.
tmccrash_tmc_devices() {
    for ttd_p in "$TMCCRASH_CS_ROOT"/tmc_etr* "$TMCCRASH_CS_ROOT"/tmc_etf*; do
        [ -e "$ttd_p" ] || continue
        printf '%s\n' "$ttd_p"
    done
}

# tmccrash_dt_tmc_nodes: print the enabled DT nodes whose compatible lists
# arm,coresight-tmc, one path per line.
tmccrash_dt_tmc_nodes() {
    [ -d "$TMCCRASH_DT_ROOT" ] || return 0
    find "$TMCCRASH_DT_ROOT" -maxdepth 6 -name compatible \
        -exec grep -l -a 'arm,coresight-tmc' {} + 2>/dev/null |
        while IFS= read -r tdn_c; do
            tdn_n=${tdn_c%/compatible}
            if [ -r "$tdn_n/status" ]; then
                case "$(tr -d '\000' <"$tdn_n/status" 2>/dev/null)" in
                    okay|ok) ;;
                    *) continue ;;
                esac
            fi
            printf '%s\n' "$tdn_n"
        done
}

# tmccrash_of_node <csdev>: print the DT node of a CoreSight TMC device (the
# of_node of its parent AMBA device). Returns 1 when it cannot be resolved.
tmccrash_of_node() {
    ton_r=$(readlink -f "$1" 2>/dev/null) || ton_r=$1
    [ -n "$ton_r" ] || ton_r=$1
    ton_o="${ton_r%/*}/of_node"
    [ -e "$ton_o" ] || return 1
    ton_t=$(readlink -f "$ton_o" 2>/dev/null) || ton_t=$ton_o
    printf '%s\n' "${ton_t:-$ton_o}"
}

# tmccrash_region_names <csdev>: print the memory-region-names of the TMC DT
# node on one line, space separated. Returns 1 when the property is absent.
tmccrash_region_names() {
    trn_o=$(tmccrash_of_node "$1") || return 1
    [ -r "$trn_o/memory-region-names" ] || return 1
    tr '\000' ' ' <"$trn_o/memory-region-names" 2>/dev/null | sed 's/ *$//'
    printf '\n'
}

# tmccrash_has_regions <csdev>: return 0 when the TMC DT node names both the
# tracedata and the metadata region.
tmccrash_has_regions() {
    thr_n=" $(tmccrash_region_names "$1" 2>/dev/null) "
    case "$thr_n" in *" tracedata "*) ;; *) return 1 ;; esac
    case "$thr_n" in *" metadata "*) ;; *) return 1 ;; esac
    return 0
}

# tmccrash_cells <node> <property> <default>: print the big-endian u32 value of
# a DT cell property of <node>, or <default> when it is absent.
tmccrash_cells() {
    tcc_h=""
    if [ -r "$1/$2" ]; then
        tcc_h=$(head -c 4 "$1/$2" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
    fi
    if [ "${#tcc_h}" -eq 8 ]; then
        printf '%s\n' "$((0x$tcc_h))"
    else
        printf '%s\n' "$3"
    fi
}

# tmccrash_region_node <csdev> <name>: print the reserved-memory node that the
# TMC DT node's memory-region entry <name> points to (memory-region-names index
# into the memory-region phandle list). Returns 1 when it cannot be resolved.
tmccrash_region_node() {
    trg_o=$(tmccrash_of_node "$1") || return 1
    trg_i=0
    trg_found=""
    for trg_w in $(tmccrash_region_names "$1" 2>/dev/null); do
        if [ "$trg_w" = "$2" ]; then
            trg_found=$trg_i
            break
        fi
        trg_i=$((trg_i + 1))
    done
    [ -n "$trg_found" ] && [ -r "$trg_o/memory-region" ] || return 1
    trg_h=$(od -An -tx1 -v "$trg_o/memory-region" 2>/dev/null | tr -d ' \n')
    trg_s=$((trg_found * 8 + 1))
    [ "${#trg_h}" -ge $((trg_s + 7)) ] || return 1
    trg_ph=$((0x$(printf '%s' "$trg_h" | cut -c"$trg_s"-$((trg_s + 7)))))
    for trg_r in "$TMCCRASH_DT_ROOT"/reserved-memory/*; do
        [ -d "$trg_r" ] || continue
        if [ "$(tmccrash_cells "$trg_r" phandle -1)" = "$trg_ph" ]; then
            printf '%s\n' "$trg_r"
            return 0
        fi
    done
    return 1
}

# tmccrash_region_size <node>: print "base size" (decimal) of a reserved-memory
# node. Uses the first reg entry with the parent #address-cells/#size-cells, or
# the size property of a dynamically placed node (base printed as dynamic).
# Prints nothing and returns 1 when neither can be decoded.
tmccrash_region_size() {
    tcs_par=${1%/*}
    tcs_ac=$(tmccrash_cells "$tcs_par" '#address-cells' 2)
    tcs_sc=$(tmccrash_cells "$tcs_par" '#size-cells' 2)
    if [ "$tcs_sc" -lt 1 ] || [ "$tcs_sc" -gt 2 ] || [ "$tcs_ac" -gt 2 ]; then
        return 1
    fi
    if [ -r "$1/reg" ]; then
        tcs_need=$(( (tcs_ac + tcs_sc) * 4 ))
        tcs_h=$(head -c "$tcs_need" "$1/reg" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
        if [ "${#tcs_h}" -eq $((tcs_need * 2)) ]; then
            tcs_b=0
            if [ "$tcs_ac" -ge 1 ]; then
                tcs_b=$(printf '%s' "$tcs_h" | cut -c1-$((tcs_ac * 8)))
            fi
            tcs_z=$(printf '%s' "$tcs_h" | cut -c$((tcs_ac * 8 + 1))-)
            printf '%s %s\n' "$((0x$tcs_b))" "$((0x$tcs_z))"
            return 0
        fi
    fi
    if [ -r "$1/size" ]; then
        tcs_h=$(head -c $((tcs_sc * 4)) "$1/size" 2>/dev/null | od -An -tx1 -v | tr -d ' \n')
        if [ "${#tcs_h}" -eq $((tcs_sc * 8)) ]; then
            printf 'dynamic %s\n' "$((0x$tcs_h))"
            return 0
        fi
    fi
    return 1
}

# tmccrash_crash_support: print the kallsyms evidence of the TMC crash-data
# code. Returns 0 when found, 1 when kallsyms is readable and lists TMC
# symbols but no crash-data one, 2 when it cannot be decided.
tmccrash_crash_support() {
    [ -r "$TMCCRASH_KALLSYMS" ] || return 2
    tcs_sym=$(grep -m 1 -w -E 'tmc_crashdata_open|tmc_crashdata_read' "$TMCCRASH_KALLSYMS" 2>/dev/null)
    if [ -n "$tcs_sym" ]; then
        printf '%s\n' "$tcs_sym"
        return 0
    fi
    grep -q -w -E 'tmc_enable_hw|tmc_flush_and_stop|tmc_wait_for_tmcready' "$TMCCRASH_KALLSYMS" 2>/dev/null && return 1
    return 2
}

# tmccrash_nonzero_bytes <file> <limit>: count the bytes of the first <limit>
# bytes that are neither 0x00 nor 0xff.
tmccrash_nonzero_bytes() {
    head -c "$2" "$1" 2>/dev/null | tr -d '\000\377' | wc -c | tr -d ' '
}

# tmccrash_report_prereqs: print the TMC inventory and classify it.
# Sets TMCCRASH_STATE and TMCCRASH_REASON (the deciding evidence):
#   absent            no enabled arm,coresight-tmc DT node and no TMC device
#   unbound           TMC DT nodes are enabled but no TMC device is bound
#   unsupported       kallsyms lists TMC code but no crash-data code
#   regions-missing   no TMC DT node names both tracedata and metadata
#   mapping-failed    an ETR names both regions but does not offer resrv
#   ready             TMCCRASH_SINK is a TMC device that can retain trace
# Also sets TMCCRASH_SINK and TMCCRASH_NODES. Returns 0.
# shellcheck disable=SC2034 # Results are consumed by the suites.
tmccrash_report_prereqs() {
    TMCCRASH_STATE=ready
    TMCCRASH_REASON=""
    TMCCRASH_SINK=""
    TMCCRASH_NODES=$(tmccrash_nodes | tr '\n' ' ')
    trp_dt=$(tmccrash_dt_tmc_nodes | tr '\n' ' ')
    trp_devs=$(tmccrash_tmc_devices)
    trp_sum=""
    trp_etr_nores=""
    trp_etf=""
    log_info "TMC DT nodes (enabled arm,coresight-tmc below $TMCCRASH_DT_ROOT): ${trp_dt:-none}"
    trp_devl=$(printf '%s' "$trp_devs" | tr '\n' ' ')
    log_info "TMC devices bound below $TMCCRASH_CS_ROOT: ${trp_devl:-none}"
    for trp_d in $trp_devs; do
        trp_n=${trp_d##*/}
        trp_o=$(tmccrash_of_node "$trp_d" 2>/dev/null) || trp_o="unresolved"
        trp_r=$(tmccrash_region_names "$trp_d" 2>/dev/null) || trp_r=""
        trp_m=""
        trp_p=""
        [ -r "$trp_d/buf_modes_available" ] && trp_m=$(tr -s ' \n' ' ' <"$trp_d/buf_modes_available" 2>/dev/null)
        [ -r "$trp_d/buf_mode_preferred" ] && trp_p=$(cat "$trp_d/buf_mode_preferred" 2>/dev/null)
        log_info "TMC $trp_n of_node=$trp_o memory-region-names='${trp_r:-absent}' buf_modes_available='${trp_m:-n/a}' buf_mode_preferred='${trp_p:-n/a}'"
        trp_sum="$trp_sum $trp_n:${trp_r:-no-memory-region-names}"
        tmccrash_has_regions "$trp_d" || continue
        for trp_k in tracedata metadata; do
            if trp_rn=$(tmccrash_region_node "$trp_d" "$trp_k"); then
                log_info "TMC $trp_n $trp_k region node $trp_rn: $(tmccrash_region_size "$trp_rn" || echo 'size not decodable')"
            else
                log_info "TMC $trp_n $trp_k region: memory-region phandle does not resolve below $TMCCRASH_DT_ROOT/reserved-memory"
            fi
        done
        case "$trp_n" in
            tmc_etr*)
                case " $trp_m " in
                    *" resrv "*) [ -n "$TMCCRASH_SINK" ] || TMCCRASH_SINK=$trp_d ;;
                    *) trp_etr_nores="$trp_etr_nores $trp_n" ;;
                esac
                ;;
            *) [ -n "$trp_etf" ] || trp_etf=$trp_d ;;
        esac
    done
    [ -n "$TMCCRASH_SINK" ] || TMCCRASH_SINK=$trp_etf
    trp_sup=$(tmccrash_crash_support)
    trp_sup_rc=$?
    log_info "TMC crash-data code in $TMCCRASH_KALLSYMS: ${trp_sup:-not found (rc $trp_sup_rc: 1 absent, 2 undecidable)}"
    log_info "crash_tmc device nodes: ${TMCCRASH_NODES:-none} (registered only on the boot after a retained crash)"
    if [ -z "$trp_devs" ]; then
        if [ -z "$trp_dt" ]; then
            TMCCRASH_STATE=absent
            TMCCRASH_REASON="no CoreSight TMC on this target: no enabled arm,coresight-tmc DT node below $TMCCRASH_DT_ROOT and no tmc_etr*/tmc_etf* below $TMCCRASH_CS_ROOT"
        else
            TMCCRASH_STATE=unbound
            TMCCRASH_REASON="TMC DT node(s) enabled ($trp_dt) but no tmc_etr*/tmc_etf* device is bound below $TMCCRASH_CS_ROOT: the TMC driver (CONFIG_CORESIGHT_LINK_AND_SINK_TMC) did not probe"
        fi
    elif [ "$trp_sup_rc" -eq 1 ]; then
        TMCCRASH_STATE=unsupported
        TMCCRASH_REASON="kernel $(uname -r 2>/dev/null) has no TMC crash-data code: $TMCCRASH_KALLSYMS lists the TMC driver but not tmc_crashdata_open/tmc_crashdata_read"
    elif [ -n "$TMCCRASH_SINK" ]; then
        TMCCRASH_STATE=ready
    elif [ -n "$trp_etr_nores" ]; then
        TMCCRASH_STATE=mapping-failed
        TMCCRASH_REASON="ETR(s)$trp_etr_nores name tracedata and metadata but buf_modes_available has no resrv: the driver did not map the tracedata region (tmc_get_reserved_region), see the TMC lines in dmesg"
    else
        TMCCRASH_STATE=regions-missing
        TMCCRASH_REASON="TMC driver bound but no TMC DT node names the tracedata and metadata regions in memory-region-names (${trp_sum# }), so trace cannot be retained across a crash, see $TMCCRASH_ISSUE"
    fi
    log_info "TMC crash-data state: $TMCCRASH_STATE${TMCCRASH_SINK:+ (sink $TMCCRASH_SINK)}${TMCCRASH_REASON:+: $TMCCRASH_REASON}"
    return 0
}

# tmccrash_state_get <state-file> <key>: print the value of <key>.
tmccrash_state_get() {
    [ -f "$1" ] || return 1
    sed -n "s/^$2=//p" "$1" | head -n 1
}

# tmccrash_resolve_phase <phase> <state-file>: print arm or verify. auto
# verifies when the state file holds an arm record (armed or aborted).
tmccrash_resolve_phase() {
    case "$1" in
        arm|verify) printf '%s\n' "$1"; return 0 ;;
    esac
    if [ -n "$(tmccrash_state_get "$2" ARMED)" ]; then
        printf 'verify\n'
    else
        printf 'arm\n'
    fi
}

# tmccrash_find_dev <glob> <attr>: print the first CoreSight device matching
# <glob> below TMCCRASH_CS_ROOT that has <attr>.
tmccrash_find_dev() {
    for tfd_p in "$TMCCRASH_CS_ROOT"/$1; do
        [ -e "$tfd_p/$2" ] || continue
        printf '%s\n' "$tfd_p"
        return 0
    done
    return 1
}

# tmccrash_detach <command>: run the sh <command> in the background, detached
# from the caller's session (setsid when installed, else an ignored-HUP
# subshell), so it survives the test shell returning.
tmccrash_detach() {
    if command -v setsid >/dev/null 2>&1; then
        log_info "cmd: setsid sh -c '$1' (background)"
        setsid sh -c "$1" >/dev/null 2>&1 </dev/null &
    else
        log_info "cmd: sh -c '$1' (background subshell ignoring HUP; setsid is not installed)"
        (trap '' HUP; sh -c "$1" >/dev/null 2>&1 </dev/null &)
    fi
}

# tmccrash_schedule_reboot <delay-s>: reboot the target <delay-s> seconds
# later, in the background, so the caller can publish its result first.
tmccrash_schedule_reboot() {
    sync
    tmccrash_detach "sleep $1; sync; reboot || reboot -f"
}

# tmccrash_arm_abort <state-file> <status> <reason> <reboot-delay-s>: record
# an arm that ends without a crash and reboot the target anyway, so the reset
# the phased layout waits for happens and the verify phase reports <reason>.
tmccrash_arm_abort() {
    {
        echo "ARMED=0"
        echo "ARM_RESULT=$2"
        echo "ARM_REASON=$3"
    } >"$1" 2>/dev/null || log_warn "cannot record the arm outcome in $1"
    sync
    log_info "arm ends without a crash ($2: $3); rebooting so the verify phase reports it"
    tmccrash_schedule_reboot "$4"
}

# tmccrash_arm_undo: disable the trace path and restore every mode the arm
# changed. Used when the arm fails before the panic is scheduled.
tmccrash_arm_undo() {
    [ -n "${TMCCRASH_ARM_SOURCE:-}" ] && printf '0' >"$TMCCRASH_ARM_SOURCE/enable_source" 2>/dev/null
    [ -n "${TMCCRASH_ARM_SINK:-}" ] && printf '0' >"$TMCCRASH_ARM_SINK/enable_sink" 2>/dev/null
    if [ -n "${TMCCRASH_ARM_SAVED_PREF:-}" ] && [ -n "${TMCCRASH_ARM_SINK:-}" ]; then
        printf '%s' "$TMCCRASH_ARM_SAVED_PREF" >"$TMCCRASH_ARM_SINK/buf_mode_preferred" 2>/dev/null ||
            log_warn "could not restore buf_mode_preferred to '$TMCCRASH_ARM_SAVED_PREF'"
    fi
    if [ -n "${TMCCRASH_ARM_SAVED_DL:-}" ] && [ -w "$TMCCRASH_DOWNLOAD_MODE_FILE" ]; then
        printf '%s' "$TMCCRASH_ARM_SAVED_DL" >"$TMCCRASH_DOWNLOAD_MODE_FILE" 2>/dev/null ||
            log_warn "could not restore download_mode to '$TMCCRASH_ARM_SAVED_DL'"
    fi
    if [ -n "${TMCCRASH_ARM_SAVED_RB:-}" ] && [ -w "$TMCCRASH_REBOOT_MODE_FILE" ]; then
        printf '%s' "$TMCCRASH_ARM_SAVED_RB" >"$TMCCRASH_REBOOT_MODE_FILE" 2>/dev/null ||
            log_warn "could not restore reboot mode to '$TMCCRASH_ARM_SAVED_RB'"
    fi
    return 0
}

# tmccrash_arm <state-file> <activity-s>: on a ready target (run
# tmccrash_report_prereqs first) select resrv on an ETR sink, enable the sink
# and a trace source, generate activity, set download_mode off and reboot mode
# warm, and write the arm record. Returns 1 with TMCCRASH_REASON set when a step
# fails; the caller then runs tmccrash_arm_undo. The panic is not scheduled.
# shellcheck disable=SC2034 # TMCCRASH_REASON is consumed by the suites.
tmccrash_arm() {
    TMCCRASH_ARM_SINK=$TMCCRASH_SINK
    TMCCRASH_ARM_SOURCE=""
    TMCCRASH_ARM_SAVED_PREF=""
    TMCCRASH_ARM_SAVED_DL=""
    TMCCRASH_ARM_SAVED_RB=""
    tar_name=${TMCCRASH_ARM_SINK##*/}
    tar_node="$TMCCRASH_DEV_DIR/crash_$tar_name"
    if [ ! -w "$TMCCRASH_SYSRQ_TRIGGER" ]; then
        TMCCRASH_REASON="$TMCCRASH_SYSRQ_TRIGGER is not writable, cannot trigger the panic"
        return 1
    fi
    case "$tar_name" in
        tmc_etr*)
            TMCCRASH_ARM_SAVED_PREF=$(cat "$TMCCRASH_ARM_SINK/buf_mode_preferred" 2>/dev/null)
            log_info "cmd: echo resrv > $TMCCRASH_ARM_SINK/buf_mode_preferred (was '$TMCCRASH_ARM_SAVED_PREF'; the panic sync saves only a resrv buffer)"
            if ! printf 'resrv' >"$TMCCRASH_ARM_SINK/buf_mode_preferred" 2>/dev/null; then
                TMCCRASH_REASON="writing resrv to $TMCCRASH_ARM_SINK/buf_mode_preferred failed although buf_modes_available offers it"
                return 1
            fi
            tar_p=$(cat "$TMCCRASH_ARM_SINK/buf_mode_preferred" 2>/dev/null)
            if [ "$tar_p" != resrv ]; then
                TMCCRASH_REASON="$TMCCRASH_ARM_SINK/buf_mode_preferred reads '$tar_p' after writing resrv"
                return 1
            fi
            ;;
    esac
    TMCCRASH_ARM_SOURCE=$(tmccrash_find_dev "etm*" enable_source) ||
        TMCCRASH_ARM_SOURCE=$(tmccrash_find_dev "ete*" enable_source) ||
        TMCCRASH_ARM_SOURCE=$(tmccrash_find_dev "stm*" enable_source) || TMCCRASH_ARM_SOURCE=""
    if [ -z "$TMCCRASH_ARM_SOURCE" ]; then
        TMCCRASH_REASON="no trace source (etm*/ete*/stm*) with enable_source below $TMCCRASH_CS_ROOT"
        return 1
    fi
    log_info "sink=$TMCCRASH_ARM_SINK source=$TMCCRASH_ARM_SOURCE expected node after the crash: $tar_node"
    log_info "cmd: echo 1 > $TMCCRASH_ARM_SINK/enable_sink; echo 1 > $TMCCRASH_ARM_SOURCE/enable_source"
    if ! printf '1' >"$TMCCRASH_ARM_SINK/enable_sink" 2>/dev/null; then
        TMCCRASH_REASON="cannot enable sink $TMCCRASH_ARM_SINK"
        return 1
    fi
    if ! printf '1' >"$TMCCRASH_ARM_SOURCE/enable_source" 2>/dev/null; then
        TMCCRASH_REASON="cannot enable source $TMCCRASH_ARM_SOURCE"
        return 1
    fi
    log_info "busy loop ${2}s to generate trace"
    tar_end=$(( $(get_monotonic_seconds) + $2 ))
    while [ "$(get_monotonic_seconds)" -lt "$tar_end" ]; do :; done

    TMCCRASH_ARM_SAVED_DL=$(cat "$TMCCRASH_DOWNLOAD_MODE_FILE" 2>/dev/null)
    TMCCRASH_ARM_SAVED_RB=$(cat "$TMCCRASH_REBOOT_MODE_FILE" 2>/dev/null)
    log_info "download_mode='$TMCCRASH_ARM_SAVED_DL' reboot_mode='$TMCCRASH_ARM_SAVED_RB' before arming"
    if [ -w "$TMCCRASH_DOWNLOAD_MODE_FILE" ]; then
        printf 'off' >"$TMCCRASH_DOWNLOAD_MODE_FILE" 2>/dev/null || log_warn "cannot set download_mode off"
    fi
    if [ -w "$TMCCRASH_REBOOT_MODE_FILE" ]; then
        printf 'warm' >"$TMCCRASH_REBOOT_MODE_FILE" 2>/dev/null || log_warn "cannot set reboot mode warm"
    fi
    printf '1' >/proc/sys/kernel/sysrq 2>/dev/null
    tar_pre=""
    if [ -e "$tar_node" ]; then
        tar_pre=$(head -c 1048576 "$tar_node" 2>/dev/null | cksum | tr ' ' '-')
        log_info "$tar_node exists before the crash (record of an earlier crash), checksum $tar_pre"
    fi
    if ! {
        echo "ARMED=1"
        echo "BOOT_ID=$(cat "$TMCCRASH_BOOT_ID_FILE" 2>/dev/null)"
        echo "SINK=$TMCCRASH_ARM_SINK"
        echo "SOURCE=$TMCCRASH_ARM_SOURCE"
        echo "NODE=$tar_node"
        echo "PRE_SUM=$tar_pre"
    } >"$1"; then
        TMCCRASH_REASON="cannot write the arm record $1"
        return 1
    fi
    sync
    log_info "arm record $1:"
    cat "$1"
    return 0
}

# tmccrash_schedule_panic <delay-s>: trigger a sysrq panic <delay-s> seconds
# later, in the background, so the caller can publish its result first.
tmccrash_schedule_panic() {
    tmccrash_detach "sleep $1; sync; echo c >$TMCCRASH_SYSRQ_TRIGGER"
}

# tmccrash_verify_crash <state-file>: after the reboot, check that the arm ran,
# the armed panic reset the target and the armed sink's crash node exists.
# Returns 0 with TMCCRASH_NODE set, or 1 with TMCCRASH_VERIFY_STATUS (SKIP or
# FAIL) and TMCCRASH_REASON set. Prints the TMC crash lines of this boot.
# shellcheck disable=SC2034 # Results are consumed by the suites.
tmccrash_verify_crash() {
    TMCCRASH_VERIFY_STATUS=FAIL
    TMCCRASH_NODE=""
    tvc_armed=$(tmccrash_state_get "$1" ARMED)
    if [ "$tvc_armed" != 1 ]; then
        tvc_ar=$(tmccrash_state_get "$1" ARM_RESULT)
        case "$tvc_ar" in
            SKIP|FAIL)
                TMCCRASH_VERIFY_STATUS=$tvc_ar
                TMCCRASH_REASON="arm phase ended without a crash: $(tmccrash_state_get "$1" ARM_REASON)"
                ;;
            *) TMCCRASH_REASON="no arm record in $1: the arm phase never ran or its state was lost" ;;
        esac
        return 1
    fi
    tvc_old=$(tmccrash_state_get "$1" BOOT_ID)
    tvc_cur=$(cat "$TMCCRASH_BOOT_ID_FILE" 2>/dev/null)
    log_info "boot id armed=$tvc_old now=$tvc_cur"
    if [ -z "$tvc_old" ] || [ -z "$tvc_cur" ]; then
        TMCCRASH_REASON="boot id unreadable (armed='$tvc_old' now='$tvc_cur')"
        return 1
    fi
    if [ "$tvc_old" = "$tvc_cur" ]; then
        TMCCRASH_REASON="boot id unchanged ($tvc_cur): the panic did not reset the target (verify ran too early or the panic was not delivered)"
        return 1
    fi
    log_info "TMC crash-data lines of this boot (pattern 'crash tracedata|crash metadata|Reserved trace buffer|Metadata memory'):"
    get_kernel_log 2>/dev/null | grep -i -E 'crash tracedata|crash metadata|Reserved trace buffer|Metadata memory|crashdata' | head -n 20
    tvc_node=$(tmccrash_state_get "$1" NODE)
    if [ -z "$tvc_node" ] || [ ! -e "$tvc_node" ]; then
        TMCCRASH_REASON="no ${tvc_node:-crash node} after the armed panic (sink $(tmccrash_state_get "$1" SINK)): the driver found no valid crash record (is_tmc_crashdata_valid), nodes present: $(tmccrash_nodes | tr '\n' ' ')"
        return 1
    fi
    TMCCRASH_NODE=$tvc_node
    return 0
}

# tmccrash_run_arm <state-file> <activity-s> <delay-s> <regions-missing-status>:
# the arm phase shared by the phased suites. Classifies the target, arms the
# ready sink and schedules the panic, or records why it cannot and schedules a
# plain reboot, so the target resets in both cases. Sets TMCCRASH_ARM_STATUS
# (PASS, SKIP or FAIL) and TMCCRASH_REASON for the caller's arm result, and
# TMCCRASH_ARM_TRIGGERED=1 once a reset is scheduled. <regions-missing-status>
# is the status of a target whose DT lacks the regions.
# shellcheck disable=SC2034 # Results are consumed by the suites.
tmccrash_run_arm() {
    TMCCRASH_ARM_TRIGGERED=0
    rm -f "$1"
    tmccrash_report_prereqs
    case "$TMCCRASH_STATE" in
        ready) TMCCRASH_ARM_STATUS=PASS ;;
        absent|unsupported) TMCCRASH_ARM_STATUS=SKIP ;;
        regions-missing) TMCCRASH_ARM_STATUS=$4 ;;
        *) TMCCRASH_ARM_STATUS=FAIL ;;
    esac
    if [ "$TMCCRASH_ARM_STATUS" = PASS ] && ! tmccrash_arm "$1" "$2"; then
        TMCCRASH_ARM_STATUS=FAIL
    fi
    if [ "$TMCCRASH_ARM_STATUS" != PASS ]; then
        tmccrash_arm_undo
        tmccrash_arm_abort "$1" "$TMCCRASH_ARM_STATUS" "$TMCCRASH_REASON" "$3"
        TMCCRASH_ARM_TRIGGERED=1
        TMCCRASH_REASON="$TMCCRASH_REASON; no crash triggered, target reboots in ${3}s"
        return 0
    fi
    tmccrash_schedule_panic "$3"
    TMCCRASH_ARM_TRIGGERED=1
    TMCCRASH_REASON="armed sink $TMCCRASH_ARM_SINK with source $TMCCRASH_ARM_SOURCE, target panics in ${3}s; run --phase verify after it boots"
    return 0
}
