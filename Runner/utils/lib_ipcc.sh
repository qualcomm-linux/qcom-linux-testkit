#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the Qualcomm IPCC (Inter-Processor Communication Controller).
#
# drivers/mailbox/qcom-ipcc.c registers a summary interrupt, an irq_domain
# whose hwirq is (client_id << 16) | signal_id, and a mailbox controller when
# DT clients reference it through "mboxes". Child interrupts are shown in
# /proc/interrupts with the chip name "ipcc" and in /sys/kernel/irq/<N>/.

# ipcc_dt_nodes
# Print enabled IPCC DT node directories. Returns 1 when none exists.
ipcc_dt_nodes() {
    dt_list_compatible_nodes '(^|[[:space:]])qcom,([[:alnum:]]+-)?ipcc([[:space:]]|$)' regex
}

# ipcc_bound_devices <nodes-file> <bindings-file>
# For every IPCC DT node listed in <nodes-file> (ipcc_dt_nodes output), find
# the platform device and its driver, and write
# "<dt-node>|<device-name>|<device-path>|<driver>" to <bindings-file>, with an
# empty device for a node without a platform device and driver "none" for an
# unbound device. Sets IPCC_BOUND_DEVICES to the names of the devices bound
# to qcom-ipcc and IPCC_UNBOUND_NODES to the others (the device name, or the
# DT node name without a device), both space separated. Run it in the
# calling shell, not in $(...), so the variables are kept.
# Returns 0 when every node is bound to qcom-ipcc, 1 when one is not or
# <nodes-file> lists none, and 3 when a file cannot be read or written.
# shellcheck disable=SC2034 # Results for callers.
ipcc_bound_devices() {
    IPCC_BOUND_DEVICES=""
    IPCC_UNBOUND_NODES=""
    [ -r "${1:-}" ] && [ -n "${2:-}" ] || return 3
    : >"$2" 2>/dev/null || return 3
    ibd_n=0
    while IFS= read -r ibd_node; do
        [ -n "$ibd_node" ] || continue
        ibd_n=$((ibd_n + 1))
        ibd_dev=$(find_platform_device_for_dt_node "$ibd_node" 2>/dev/null || true)
        ibd_drv=""
        [ -z "$ibd_dev" ] || ibd_drv=$(platform_device_driver_name "$ibd_dev" 2>/dev/null || true)
        if [ "$ibd_drv" = qcom-ipcc ]; then
            IPCC_BOUND_DEVICES="$IPCC_BOUND_DEVICES${IPCC_BOUND_DEVICES:+ }${ibd_dev##*/}"
        elif [ -n "$ibd_dev" ]; then
            IPCC_UNBOUND_NODES="$IPCC_UNBOUND_NODES${IPCC_UNBOUND_NODES:+ }${ibd_dev##*/}"
        else
            IPCC_UNBOUND_NODES="$IPCC_UNBOUND_NODES${IPCC_UNBOUND_NODES:+ }${ibd_node##*/}"
        fi
        printf '%s|%s|%s|%s\n' "$ibd_node" "${ibd_dev##*/}" "$ibd_dev" "${ibd_drv:-none}" >>"$2"
    done <"$1"
    [ "$ibd_n" -gt 0 ] && [ -z "$IPCC_UNBOUND_NODES" ]
}

# ipcc_bindings_lost <bindings-file>
# Print, space separated, the devices of an ipcc_bound_devices bindings file
# that were bound to qcom-ipcc and no longer are. Returns 1 when one is
# printed.
ipcc_bindings_lost() {
    ibl_out=""
    while IFS='|' read -r ibl_node ibl_name ibl_path ibl_drv; do
        [ "$ibl_drv" = qcom-ipcc ] || continue
        [ "$(platform_device_driver_name "$ibl_path" 2>/dev/null || true)" = qcom-ipcc ] && continue
        ibl_out="$ibl_out${ibl_out:+ }${ibl_name:-$ibl_node}"
    done <"$1"
    printf '%s\n' "$ibl_out"
    [ -z "$ibl_out" ]
}

# ipcc_summary_counts <device-name>...
# Print "<device-name>|<count>" per IPCC controller, with the count of its
# summary interrupt summed over CPUs: the action named after the controller
# device, as qcom_ipcc_probe() requests it on current kernels. The count is
# empty when /proc/interrupts has no such action (kernels that name it
# "ipcc_<n>").
ipcc_summary_counts() {
    for isc_dev in "$@"; do
        [ -n "$isc_dev" ] || continue
        printf '%s|%s\n' "$isc_dev" "$(interrupt_action_total "$isc_dev" 2>/dev/null || true)"
    done
}

# ipcc_summary_active <before-counts> <after-counts>
# Print, space separated, "<device-name>(+<delta>)" for every controller
# whose summary interrupt count rose between two ipcc_summary_counts files:
# the controllers that delivered child interrupts in between, because
# qcom_ipcc_irq_fn() dispatches them from the summary interrupt. Returns 0
# when one rose, 1 when every count was read and none rose, and 2 when none
# rose and a count is missing.
ipcc_summary_active() {
    awk -F '|' '
        FILENAME == ARGV[1] { if ($2 ~ /^[0-9]+$/) a[$1] = $2; else miss = 1; next }
        {
            if ($2 !~ /^[0-9]+$/ || !($1 in a)) { miss = 1; next }
            d = $2 - a[$1]
            if (d > 0) { o = o sep $1 "(+" d ")"; sep = " " }
        }
        END { print o; exit (o != "" ? 0 : (miss ? 2 : 1)) }' "$1" "$2"
}

# ipcc_irq_snapshot <proc-interrupts-file> <output-file>
# Write "irq|hwirq|total|name" per interrupt whose chip is "ipcc".
# Returns 0 when the file was parsed (it may hold no line), 1 on read failure.
ipcc_irq_snapshot() {
    [ -r "$1" ] || return 1
    awk '
        NR == 1 { ncpu = NF; next }
        {
            irq = $1; sub(/:$/, "", irq)
            if (irq !~ /^[0-9]+$/) next
            chip = ncpu + 2
            if ($chip != "ipcc") next
            hw = $(chip + 1)
            if (hw !~ /^[0-9]+$/) next
            total = 0
            for (i = 2; i <= ncpu + 1; i++) total += $i
            name = ""
            sep = ""
            for (i = chip + 3; i <= NF; i++) { name = name sep $i; sep = " " }
            printf "%s|%s|%s|%s\n", irq, hw, total, name
        }' "$1" >"$2"
}

# ipcc_total_count <snapshot-file>
# Print the sum of the per-interrupt counters.
ipcc_total_count() {
    awk -F '|' '{ t += $3 } END { printf "%d\n", t }' "$1"
}

# ipcc_snapshot_delta <before-snapshot> <after-snapshot> [action-name]
# Print the counter increase summed over the interrupts present in both
# ipcc_irq_snapshot files. With [action-name], only interrupts whose action
# name in <before-snapshot> equals it are counted, for example "glink-smem".
ipcc_snapshot_delta() {
    awk -F '|' -v want="${3:-}" '
        FILENAME == ARGV[1] { a[$1] = $3; n[$1] = $4; next }
        ($1 in a) && (want == "" || n[$1] == want) { d += $3 - a[$1] }
        END { printf "%d\n", d }' "$1" "$2"
}

# ipcc_snapshot_count <snapshot> [action-name]
# Print the number of interrupts in an ipcc_irq_snapshot file, limited to the
# action name when given.
ipcc_snapshot_count() {
    awk -F '|' -v want="${2:-}" '
        want == "" || $4 == want { n++ }
        END { printf "%d\n", n }' "$1"
}

# ipcc_snapshot_regressions <before-snapshot> <after-snapshot>
# Print, space separated, the irqs whose counter is lower in <after-snapshot>.
ipcc_snapshot_regressions() {
    awk -F '|' 'NR == FNR { a[$1] = $3; next } ($1 in a) && $3 < a[$1] { o = o sep $1; sep = " " }
        END { print o }' "$1" "$2"
}

# ipcc_snapshot_set_changes <before-snapshot> <after-snapshot>
# Print "added|irq|hwirq|total|name" for every requested interrupt found only
# in <after-snapshot> and "removed|irq|hwirq|total|name" for every one found
# only in <before-snapshot>, keyed by irq|hwirq and action name. Kernels
# before 6.12 keep a freed interrupt with a non-zero count in
# /proc/interrupts without an action name, so a line whose name was cleared
# is removed and one whose name was set is added. An irq number mapped to
# another hwirq, or requested by another action, is both. Returns 0 when the
# sets are equal, 1 when interrupts were only added and 2 when one was
# removed.
ipcc_snapshot_set_changes() {
    awk -F '|' '
        FILENAME == ARGV[1] { if ($4 != "") b[$1 "|" $2 "|" $4] = $0; next }
        $4 != "" {
            k = $1 "|" $2 "|" $4
            seen[k] = 1
            if (!(k in b)) { print "added|" $0; add = 1 }
        }
        END {
            for (k in b) if (!(k in seen)) { print "removed|" b[k]; rem = 1 }
            exit (rem ? 2 : (add ? 1 : 0))
        }' "$1" "$2"
}

# ipcc_irq_change_describe <changes-file> <snapshot>...
# Read ipcc_snapshot_set_changes lines from <changes-file> and print one line
# per change, "<added|removed> irq=<irq> hwirq=<hwirq> client=<id>
# signal=<id> name=<name> client_peers=<names>". client_peers lists the names of the other ipcc
# interrupts in the given snapshots with the same IPCC client id (hwirq >> 16),
# for example smp2p-cdsp0 next to the glink-smem of the CDSP, so it names the
# remote processor that owns the interrupt, or "none".
ipcc_irq_change_describe() {
    iicd_changes=$1
    shift
    awk -F '|' '
        FILENAME != ARGV[ARGC - 1] {
            c = int($2 / 65536)
            if (!((c, $1) in seen)) { seen[c, $1] = 1; n[c]++; pirq[c, n[c]] = $1; pname[c, n[c]] = $4 }
            next
        }
        {
            c = int($3 / 65536)
            peers = ""
            for (i = 1; i <= n[c]; i++) {
                if (pirq[c, i] == $2 || index("," peers ",", "," pname[c, i] ",")) continue
                peers = (peers == "" ? pname[c, i] : peers "," pname[c, i])
            }
            printf "%s irq=%s hwirq=%s client=%d signal=%d name=%s client_peers=%s\n",
                $1, $2, $3, c, $3 % 65536, $5, (peers == "" ? "none" : peers)
        }' "$@" "$iicd_changes"
}

# ipcc_snapshot_irq_deltas <before-snapshot> <after-snapshot> [action-name]
# Print "irq|hwirq|delta|name" for every interrupt present in both snapshots,
# limited to the action name in <before-snapshot> when given, so an interrupt
# that was freed and kept without a name (kernels before 6.12) still shows
# its zero delta under its former name.
ipcc_snapshot_irq_deltas() {
    awk -F '|' -v want="${3:-}" '
        FILENAME == ARGV[1] { a[$1 "|" $2] = $3; n[$1 "|" $2] = $4; next }
        (($1 "|" $2) in a) && (want == "" || n[$1 "|" $2] == want) {
            printf "%s|%s|%d|%s\n", $1, $2, $3 - a[$1 "|" $2], n[$1 "|" $2]
        }' "$1" "$2"
}

# ipcc_irq_deltas_record <deltas-file> <tag> <ledger-file>
# Append "<tag>|<hwirq>|<delta>" to <ledger-file> for every interrupt of an
# ipcc_snapshot_irq_deltas file, with <tag> naming the measurement window,
# and print the "<hwirq>:<delta>" pairs of the window, comma separated.
ipcc_irq_deltas_record() {
    awk -F '|' -v tag="$2" -v ledger="$3" '
        {
            printf "%s|%s|%s\n", tag, $2, $3 >>ledger
            printf "%s%s:%s", sep, $2, $3
            sep = ","
        }
        END { printf "\n" }' "$1"
}

# ipcc_irq_deltas_by_edge <ledger-file> [edge-map-file]
# Summarize an ipcc_irq_deltas_record ledger per interrupt, on one line:
# "<label>=<total> silent <k>/<windows>[: <tags>]" entries, comma separated,
# where <tags> lists up to 8 windows in which the interrupt did not count.
# With a non-empty [edge-map-file] (ipcc_qrtr_edge_hwirqs) only its hwirqs are
# listed, labelled "<edge-device>(hwirq <hwirq>)", and one that never appeared
# in the ledger is "absent". Otherwise every ledger interrupt is listed as
# "hwirq <hwirq>(client <id>)".
ipcc_irq_deltas_by_edge() {
    awk -F '|' -v mf="${2:-}" '
        mf != "" && FILENAME == mf {
            if (!($1 in edge)) { edge[$1] = $2; order[++ne] = $1 }
            next
        }
        {
            if (!($1 in window)) { window[$1] = 1; nw++ }
            if (!($2 in total)) hw[++nh] = $2
            total[$2] += $3
            if ($3 == 0 && ++silent[$2] <= 8) tags[$2] = tags[$2] " " $1
        }
        END {
            nl = ne ? ne : nh
            for (i = 1; i <= nl; i++) {
                h = ne ? order[i] : hw[i]
                if (h in edge) label = edge[h] "(hwirq " h ")"
                else label = "hwirq " h "(client " int(h / 65536) ")"
                if (!(h in total)) {
                    s = label "=absent"
                } else {
                    s = label "=" total[h] " silent " silent[h] + 0 "/" nw
                    if (silent[h]) s = s ":" tags[h] (silent[h] > 8 ? " +" silent[h] - 8 " more" : "")
                }
                out = out sep s
                sep = ", "
            }
            print out
        }' ${2:+"$2"} "$1"
}

# ipcc_irq_activity_update <active-file> <deltas-file> <tag> [judged-hwirqs-file]
# Track the interrupts that carry the caller's traffic, for a caller that
# requires them to keep advancing. With a non-empty [judged-hwirqs-file], one
# hwirq per line (ipcc_qrtr_edge_hwirqs of the edges the traffic goes to),
# only the listed interrupts are tracked and one is active once it advanced.
# Otherwise every interrupt of <deltas-file> is tracked and one is active
# after advancing in 2 consecutive updates, so a single count from other
# traffic, such as the channel handshake of a remote that is still booting,
# is not judged. <active-file> holds "irq|hwirq|name|<tag>|<streak>|<state>",
# <tag> (for example the iteration) of the first advance in the streak and
# <state> "active" or "pending". Print
# "irq=<irq> hwirq=<hwirq> client=<id> name=<name> counting_since=<tag>" for
# every active interrupt whose delta in <deltas-file>
# (ipcc_snapshot_irq_deltas) is 0. A pending interrupt with a zero delta is
# dropped. Returns 0 when none stopped, 1 when one stopped, 3 when
# <active-file> cannot be written.
ipcc_irq_activity_update() {
    [ -e "$1" ] || : >"$1" || return 3
    iiau_judged=""
    iiau_need=2
    if [ -s "${4:-}" ]; then
        iiau_judged=$4
        iiau_need=1
    fi
    awk -F '|' -v tag="$3" -v need="$iiau_need" -v jf="$iiau_judged" -v af="$1" -v out="$1.new" '
        jf != "" && FILENAME == jf { judged[$1] = 1; next }
        FILENAME == af { k = $1 "|" $2; line[k] = $0; since[k] = $4; streak[k] = $5; next }
        {
            if (jf != "" && !($2 in judged)) next
            k = $1 "|" $2
            seen[k] = 1
            if ($3 > 0) {
                st = streak[k] + 1
                sn = (k in since) ? since[k] : tag
                printf "%s|%s|%s|%s|%d|%s\n", $1, $2, $4, sn, st, (st >= need ? "active" : "pending") >out
            } else if (streak[k] >= need) {
                printf "irq=%s hwirq=%s client=%d name=%s counting_since=%s\n", $1, $2, int($2 / 65536), $4, since[k]
                print line[k] >out
                s = 1
            }
        }
        END {
            for (k in line) if (!(k in seen)) print line[k] >out
            printf "" >out
            exit (s ? 1 : 0)
        }' ${iiau_judged:+"$iiau_judged"} "$1" "$2"
    iiau_rc=$?
    [ "$iiau_rc" -le 1 ] && mv -f "$1.new" "$1" 2>/dev/null || return 3
    return "$iiau_rc"
}

# ipcc_irq_active_count <active-file>
# Print how many interrupts of an ipcc_irq_activity_update file are active.
ipcc_irq_active_count() {
    awk -F '|' '$6 == "active" { n++ } END { print n + 0 }' "$1"
}

# ipcc_qrtr_edge_hwirqs <endpoints-file> <nodes-file>
# Print "<hwirq>|<edge-device>" for every bound IPCRTR endpoint of an
# ipcc_qrtr_endpoints file whose GLINK edge raises its interrupt through one of
# the IPCC controllers in <nodes-file> (ipcc_dt_nodes output). The edge is the
# endpoint's parent device, created by qcom_glink_smem_register() on the
# glink-edge DT node, whose interrupt 0 (of_irq_get()) is the first
# interrupts-extended entry, or interrupts with the nearest interrupt-parent.
# The IPCC specifier is <client> <signal> <type>, and qcom_ipcc_domain_xlate()
# maps it to hwirq client << 16 | signal. Returns 0 when one is printed, 1 when
# no edge could be mapped.
ipcc_qrtr_edge_hwirqs() {
    iqeh_ph=""
    while IFS= read -r iqeh_node; do
        [ -n "$iqeh_node" ] || continue
        iqeh_v=$(dt_property_u32_cells "$iqeh_node" phandle 2>/dev/null) || continue
        iqeh_ph="$iqeh_ph $iqeh_v "
    done <"$2"
    iqeh_rc=1
    while IFS='|' read -r _ iqeh_path iqeh_drv; do
        # Only a bound IPCRTR channel is a QRTR node that DEL_CLIENT reaches.
        [ "$iqeh_drv" = qcom_smd_qrtr ] || continue
        iqeh_edge=${iqeh_path%/*}
        iqeh_of=$(readlink -f "$iqeh_edge/of_node" 2>/dev/null) || continue
        [ -d "$iqeh_of" ] || continue
        iqeh_parent=""
        if iqeh_cells=$(dt_property_u32_cells "$iqeh_of" interrupts-extended 2>/dev/null); then
            iqeh_parent=${iqeh_cells%% *}
            iqeh_spec=${iqeh_cells#* }
        elif iqeh_spec=$(dt_property_u32_cells "$iqeh_of" interrupts 2>/dev/null); then
            iqeh_dir=$iqeh_of
            while [ -n "$iqeh_dir" ] && [ "$iqeh_dir" != / ]; do
                iqeh_parent=$(dt_property_u32_cells "$iqeh_dir" interrupt-parent 2>/dev/null) && break
                iqeh_parent=""
                iqeh_dir=${iqeh_dir%/*}
            done
        fi
        case "$iqeh_ph" in
            *" $iqeh_parent "*) [ -n "$iqeh_parent" ] || continue ;;
            *) continue ;;
        esac
        # shellcheck disable=SC2086 # cell list
        set -- $iqeh_spec
        [ "$#" -ge 2 ] || continue
        printf '%s|%s\n' "$(($1 * 65536 + $2))" "${iqeh_edge##*/}"
        iqeh_rc=0
    done <"$1"
    return "$iqeh_rc"
}

# ipcc_irq_settle <proc-interrupts-file> <output-snapshot> <timeout-s> <window-s>
# Wait until the ipcc interrupt set has settled before a caller takes it as a
# reference: two ipcc_irq_snapshot results <window-s> apart list the same
# irq|hwirq pairs and remoteproc_transitional_instances prints nothing, so no
# remote processor is crashed (or deleted, on kernels that report it). A
# remote processor registers its glink-smem interrupt when it starts
# (glink_subdev_start()) and frees it when it stops, and sysfs shows an
# auto-booted processor as offline while its firmware loads, so interrupts
# can still be added after this returns and a caller comparing snapshots over
# time must handle additions. Polls every <window-s> for at most <timeout-s>,
# 1 to 3600 and 1 to 60. Writes the last snapshot to <output-snapshot>, the
# one before it to <output-snapshot>.prev and one line per poll that was not
# settled to <output-snapshot>.log, with the elapsed seconds and the
# ipcc_snapshot_set_changes lines or the transitional instances.
# Sets IPCC_SETTLE_WAITED_S, IPCC_SETTLE_CHANGES (polls in which the set
# changed) and IPCC_SETTLE_RPROC (the last transitional instances, empty when
# none). Read-only. Returns 0 when settled, 1 when <timeout-s> passed first,
# and 3 for bad input, an unreadable <proc-interrupts-file> or an unwritable
# output file.
# shellcheck disable=SC2034 # Results for callers.
ipcc_irq_settle() {
    iis_proc=${1:-}
    iis_out=${2:-}
    iis_timeout=${3:-}
    iis_window=${4:-}
    [ -n "$iis_proc" ] && [ -n "$iis_out" ] || return 3
    is_unsigned_number "$iis_timeout" && [ "$iis_timeout" -ge 1 ] && [ "$iis_timeout" -le 3600 ] || return 3
    is_unsigned_number "$iis_window" && [ "$iis_window" -ge 1 ] && [ "$iis_window" -le 60 ] || return 3
    : >"$iis_out.log" 2>/dev/null || return 3
    IPCC_SETTLE_WAITED_S=0
    IPCC_SETTLE_CHANGES=0
    IPCC_SETTLE_RPROC=""
    iis_t0=$(get_monotonic_seconds)
    ipcc_irq_snapshot "$iis_proc" "$iis_out" 2>/dev/null || return 3
    iis_rc=1
    while :; do
        sleep "$iis_window"
        mv -f "$iis_out" "$iis_out.prev" 2>/dev/null || return 3
        ipcc_irq_snapshot "$iis_proc" "$iis_out" 2>/dev/null || return 3
        IPCC_SETTLE_WAITED_S=$(($(get_monotonic_seconds) - iis_t0))
        iis_settled=1
        if ! ipcc_snapshot_set_changes "$iis_out.prev" "$iis_out" >"$iis_out.cmp"; then
            iis_settled=0
            IPCC_SETTLE_CHANGES=$((IPCC_SETTLE_CHANGES + 1))
            sed "s/^/${IPCC_SETTLE_WAITED_S}s: /" "$iis_out.cmp" >>"$iis_out.log"
        fi
        rm -f "$iis_out.cmp"
        IPCC_SETTLE_RPROC=$(remoteproc_transitional_instances | tr '\n' ' ')
        IPCC_SETTLE_RPROC=${IPCC_SETTLE_RPROC% }
        if [ -n "$IPCC_SETTLE_RPROC" ]; then
            iis_settled=0
            printf '%ss: remoteproc transitional: %s\n' "$IPCC_SETTLE_WAITED_S" "$IPCC_SETTLE_RPROC" >>"$iis_out.log"
        fi
        if [ "$iis_settled" -eq 1 ]; then
            iis_rc=0
            break
        fi
        [ "$IPCC_SETTLE_WAITED_S" -ge "$iis_timeout" ] && break
    done
    return "$iis_rc"
}

# ipcc_kernel_log_regex <device-name>...
# Print a scan_dmesg_errors module regex limited to the IPCC driver and the
# given devices, for example "qcom-ipcc|ipcc|406000\.mailbox". Other mailbox
# controllers (CPUCP, SCMI transports) are not matched. A GLINK edge device,
# such as 32300000.remoteproc:glink-edge (ipcc_qrtr_edges), has no driver, so
# its messages start with the device name and are matched only when it is
# given.
ipcc_kernel_log_regex() {
    ikl_re="qcom-ipcc|ipcc"
    for ikl_dev in "$@"; do
        [ -n "$ikl_dev" ] || continue
        ikl_re="$ikl_re|$(printf '%s' "$ikl_dev" | sed 's/[.[\*^$+?(){}|]/\\&/g')"
    done
    printf '%s\n' "$ikl_re"
}

# IPCC traffic generator: QRTR client lifecycle over GLINK.
#
# qcom_glink_smem requests its edge interrupt as "glink-smem". On IPCC SoCs that
# interrupt is an ipcc child, and its handler runs qcom_glink_native_rx(). A
# QRTR control lookup binds an ephemeral port (qrtr_autobind() in
# qrtr_sendmsg()), and closing the socket makes qrtr_port_remove() broadcast
# QRTR_TYPE_DEL_CLIENT to every remote node. net/qrtr/smd.c transmits it with
# rpmsg_send() on the IPCRTR GLINK channel, and __qcom_glink_send() marks a
# remote RX intent in use or requests a new one. The remote returns intents
# with RX_DONE, and answers intent requests, through the glink-smem interrupt.
# The lookup itself is answered by the in-kernel name service and only reads
# its table. DEL_CLIENT for an exiting port is what every QRTR client sends at
# exit, so no remote state is changed.

# shellcheck disable=SC2034 # Read by the IPCC suites.
IPCC_GLINK_IRQ_NAME=glink-smem
# Seconds past the 10 s wait of qcom_glink_request_intent().
IPCC_GLINK_INTENT_WAIT_S=11
# Kernel log scope of the drivers that carry the generator traffic, added to
# ipcc_kernel_log_regex of the controllers and GLINK edges by the suites that
# run it.
# shellcheck disable=SC2034 # Read by the IPCC suites.
IPCC_GENERATOR_LOG_REGEX="qcom_glink|glink|qrtr"

# ipcc_qrtr_endpoints <output-file> [rpmsg-devices-dir]
# Write "device|sysfs-path|driver" for every rpmsg IPCRTR channel. GLINK creates
# the device only when the remote opens the channel, and net/qrtr/smd.c binds
# it as qcom_smd_qrtr. driver is "none" for an unbound device.
# Returns 0 when every IPCRTR device is bound to qcom_smd_qrtr, 1 when there is
# no IPCRTR device, and 2 when one exists that is not bound to qcom_smd_qrtr.
ipcc_qrtr_endpoints() {
    iqe_out="$1"
    iqe_dir="${2:-/sys/bus/rpmsg/devices}"
    iqe_rc=1
    : >"$iqe_out" || return 1
    for iqe_dev in "$iqe_dir"/*; do
        [ -r "$iqe_dev/name" ] || continue
        [ "$(cat "$iqe_dev/name" 2>/dev/null)" = IPCRTR ] || continue
        iqe_drv=$(platform_device_driver_name "$iqe_dev" || true)
        printf '%s|%s|%s\n' "$(basename "$iqe_dev")" "$(readlink -f "$iqe_dev")" "${iqe_drv:-none}" >>"$iqe_out"
        if [ "$iqe_drv" != qcom_smd_qrtr ]; then
            iqe_rc=2
        elif [ "$iqe_rc" -eq 1 ]; then
            iqe_rc=0
        fi
    done
    return "$iqe_rc"
}

# ipcc_qrtr_edges <endpoints-file>
# Print the GLINK edge names of the listed IPCRTR channels, space separated.
# The rpmsg device is named "<edge>.IPCRTR.<src>.<dst>" after its GLINK edge.
ipcc_qrtr_edges() {
    awk -F '|' '{ e = $1; sub(/\.IPCRTR\..*$/, "", e); o = o sep e; sep = " " } END { print o }' "$1"
}

# ipcc_glink_stall_evidence <endpoints-file> [kernel-log-mark] [progress-file] [lookup-log]
# Print one line of evidence for a GLINK edge that stopped answering: the
# IPCRTR edges, the remoteproc states and the number of qcom_glink "intent
# request timed out" kernel messages (qcom_glink_request_intent()), with the
# GLINK edge device that logged each. With [kernel-log-mark] (kernel_log_mark)
# only the messages logged after the mark are counted, otherwise every one
# retained since boot. The kernel log read is saved as
# <endpoints-file>.kernel.log.
# qcom_glink_request_intent() waits 10 s, uninterruptibly, before it logs the
# timeout, longer than a lookup is allowed to run. With [progress-file]
# (ipcc_qrtr_drive), the log is read IPCC_GLINK_INTENT_WAIT_S seconds after
# the last completed lookup it records, at most that long from now and that
# long from now when it records none, so a close that blocked after that
# lookup has logged its timeout. With [lookup-log], the [TIMEOUT] line of the
# lookup that failed, or else the first line of the log, is added.
ipcc_glink_stall_evidence() {
    igse_waited=""
    if [ -n "${3:-}" ]; then
        igse_last=$(tail -n 1 "$3" 2>/dev/null || true)
        read -r igse_now _ </proc/uptime || igse_now=0
        igse_waited=$(awk -v l="$igse_last" -v n="$igse_now" -v w="$IPCC_GLINK_INTENT_WAIT_S" 'BEGIN {
            r = (l ~ /^[0-9]+(\.[0-9]+)?$/) ? l + w - n : w
            if (r > w) r = w
            print (r > 0) ? int(r + 0.999) : 0
        }')
        [ "$igse_waited" -eq 0 ] || sleep "$igse_waited"
    fi
    igse_log="$1.kernel.log"
    igse_scope="since test start"
    if [ -z "${2:-}" ] || ! kernel_log_since "$2" "$igse_log" 2>/dev/null; then
        igse_scope="since boot"
        kernel_log_since 0 "$igse_log" 2>/dev/null ||
            get_kernel_log >"$igse_log" 2>/dev/null || : >"$igse_log"
    fi
    igse_timeouts=$(grep -c 'intent request timed out' "$igse_log" 2>/dev/null || true)
    igse_edges=$(kernel_log_device_message_counts "$igse_log" 'intent request timed out' 2>/dev/null |
        awk '{ printf "%s%s=%s", sep, $1, $2; sep = " " }')
    igse_lookup=""
    if [ -n "${4:-}" ]; then
        igse_lookup=$(awk '/^\[TIMEOUT\]/ { print; t = 1; exit } NR == 1 { f = $0 } END { if (!t && NR) print f }' "$4" 2>/dev/null)
        igse_lookup=", ${4##*/}: \"${igse_lookup:-<empty>}\""
    fi
    printf 'edges=[%s] remoteprocs=[%s] intent_request_timeouts=%s %s%s%s%s\n' \
        "$(ipcc_qrtr_edges "$1")" "$(remoteproc_state_summary)" "${igse_timeouts:-0}" \
        "$igse_scope" "${igse_edges:+ on [$igse_edges]}" \
        "${igse_waited:+ (read ${igse_waited}s later, past the 10 s intent request wait)}" "$igse_lookup"
}

# ipcc_qrtr_edges_silent <deltas-file> <edge-map-file>
# Print, space separated, "<edge-device>(hwirq <hwirq>)" for every IPCRTR
# edge of an ipcc_qrtr_edge_hwirqs file whose interrupt did not count in an
# ipcc_snapshot_irq_deltas file. An edge whose interrupt is missing from
# <deltas-file> is not printed. Returns 0 when one is printed, 1 otherwise.
ipcc_qrtr_edges_silent() {
    awk -F '|' '
        FILENAME == ARGV[1] { d[$2] = $3; next }
        ($1 in d) && d[$1] == 0 { o = o sep $2 "(hwirq " $1 ")"; sep = " " }
        END { if (o != "") print o; exit (o == "") }' "$1" "$2"
}

# ipcc_qrtr_drive <count> <work-dir> [timeout-seconds] [progress-file] [stop-file]
# Run <count> QRTR lookups, each one a client open, lookup and close. The first
# goes through qrtr_capture_topology, which selects the image qrtr-lookup or the
# bundled AF_QIPCRTR client and validates its output. The others run back to
# back in one loop bounded by <count> x (timeout + 2) seconds, in its own
# session when setsid exists, so that a hung lookup is stopped with the loop.
# The loop stops at the first failed lookup and <work-dir>/lookup.log keeps the
# last output, followed by the [TIMEOUT] line when the bound expired. The loop
# writes its pid to <work-dir>/lookup.log.pid while it runs.
# Sets IPCC_DRIVE_OK to the number of completed lookups. When [progress-file]
# is given, the /proc/uptime seconds are appended to it as one line after
# every completed lookup, so that a caller can count lookups while the loop is
# still running and find the longest interval between completed ones
# (values_longest_gap). With [stop-file], the loop also ends, successfully,
# before the next lookup once the file exists, so that a caller can run one
# large <count> as continuous traffic and stop it (ipcc_qrtr_drive_stop).
# Returns 0 when all completed or the stop file ended the loop, 1 when one
# failed or timed out, 2 when QRTR or both lookup providers are unavailable,
# 3 for invalid arguments.
ipcc_qrtr_drive() {
    iqd_count="$1"
    iqd_dir="$2"
    iqd_timeout="${3:-5}"
    iqd_progress="${4:-}"
    iqd_stop="${5:-}"
    # shellcheck disable=SC2034 # Result for callers.
    IPCC_DRIVE_OK=0
    case "$iqd_count" in ''|*[!0-9]*|0) return 3 ;; esac
    case "$iqd_timeout" in ''|*[!0-9]*|0) return 3 ;; esac
    [ -n "$iqd_dir" ] || return 3
    mkdir -p "$iqd_dir" || return 1
    iqd_log="$iqd_dir/lookup.log"
    qrtr_capture_topology "$iqd_log" "$iqd_timeout"
    iqd_rc=$?
    case "$iqd_rc" in
        0) ;;
        2) return 2 ;;
        3) return 3 ;;
        *) return 1 ;;
    esac
    IPCC_DRIVE_OK=1
    if [ -n "$iqd_progress" ]; then
        read -r iqd_up _ </proc/uptime || iqd_up=0
        echo "$iqd_up" >>"$iqd_progress"
    fi
    [ "$iqd_count" -gt 1 ] || return 0

    iqd_rest=$((iqd_count - 1))
    rm -f "$iqd_log.done" "$iqd_log.err"
    iqd_session_saved="${MANAGED_TIMEOUT_USE_SESSION:-0}"
    MANAGED_TIMEOUT_USE_SESSION=0
    command -v setsid >/dev/null 2>&1 && MANAGED_TIMEOUT_USE_SESSION=1
    if [ "$QRTR_LOOKUP_PROVIDER" = "native-qrtr-lookup" ]; then
        set -- "$QRTR_LOOKUP_COMMAND"
    else
        set -- python3 "$QRTR_LOOKUP_COMMAND" --timeout "$iqd_timeout"
    fi
    # shellcheck disable=SC2016 # The loop expands its own positional arguments.
    run_with_timeout "$((iqd_rest * (iqd_timeout + 2)))" sh -c '
        n=$1; out=$2; progress=$3; stop=$4; shift 4; i=0
        echo "$$" >"$out.pid"
        trap '\''rm -f "$out.pid"'\'' 0
        while [ "$i" -lt "$n" ]; do
            [ -n "$stop" ] && [ -e "$stop" ] && break
            "$@" >"$out" 2>&1 || exit 1
            i=$((i + 1))
            echo "$i" >"$out.done"
            if [ -n "$progress" ]; then
                read -r up _ </proc/uptime || up=0
                echo "$up" >>"$progress"
            fi
        done
    ' ipcc-qrtr-drive "$iqd_rest" "$iqd_log" "$iqd_progress" "$iqd_stop" "$@" 2>"$iqd_log.err"
    iqd_rc=$?
    MANAGED_TIMEOUT_USE_SESSION="$iqd_session_saved"
    [ -s "$iqd_log.err" ] && cat "$iqd_log.err" >>"$iqd_log"
    iqd_done=$(cat "$iqd_log.done" 2>/dev/null || echo 0)
    case "$iqd_done" in ''|*[!0-9]*) iqd_done=0 ;; esac
    # shellcheck disable=SC2034 # Result for callers.
    IPCC_DRIVE_OK=$((1 + iqd_done))
    [ "$iqd_rc" -eq 0 ] || return 1
    awk 'NR == 1 && $1 == "Service" && $2 == "Version" { ok = 1 } END { exit !ok }' "$iqd_log" || return 1
    return 0
}

# ipcc_qrtr_drive_stop <work-dir> <stop-file> <grace-seconds> <pid>
# Stop a background generator, <pid>, that runs ipcc_qrtr_drive with
# <work-dir> and <stop-file>: create <stop-file>, so that the lookup loop ends
# after the lookup in progress, and wait up to <grace-seconds> for <pid>. A
# client close can wait 10 s per GLINK edge for an intent. A <pid> still
# running then is stopped with TERM and KILL, and so is the lookup loop
# session recorded in <work-dir>/lookup.log.pid, once its command line shows
# it is still that loop. Returns 0 when <pid> ended in time, 1 when it had to
# be stopped.
ipcc_qrtr_drive_stop() {
    : >"$2" 2>/dev/null || true
    wait_pids_bounded "$3" "$1/stop.status" "$4" && return 0
    iqds_pid=$(cat "$1/lookup.log.pid" 2>/dev/null || true)
    case "$iqds_pid" in ''|*[!0-9]*) return 1 ;; esac
    if tr '\0' ' ' <"/proc/$iqds_pid/cmdline" 2>/dev/null | grep -q ' ipcc-qrtr-drive '; then
        kill -TERM -- "-$iqds_pid" 2>/dev/null || kill -TERM "$iqds_pid" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$iqds_pid" 2>/dev/null || kill -KILL "$iqds_pid" 2>/dev/null || true
    fi
    return 1
}

# ipcc_qrtr_lookup_nodes <lookup-output>
# Print the distinct QRTR node ids listed by a lookup, space separated.
ipcc_qrtr_lookup_nodes() {
    awk 'NR > 1 && $4 ~ /^[0-9]+$/ && !($4 in s) { s[$4] = 1; o = o sep $4; sep = " " }
        END { print o }' "$1"
}
