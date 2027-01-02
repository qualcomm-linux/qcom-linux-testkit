#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Full_Suite_Concurrency: the full test list of several domains and PDs, and several clients of one group, run at the same time.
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_fastrpc_fullsuite.sh"

TESTNAME="FastRPC_Full_Suite_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! ffs_parse_args "$@"; then
    ffs_usage
    test_result_finish FAIL "$TESTNAME invalid command line: $FFS_ARG_ERR"
fi
if [ "$FFS_ARG_HELP" -eq 1 ]; then
    echo "Usage: $0 [options]"
    ffs_usage
    test_result_finish SKIP "help requested, no test was run"
fi
cd "$SCRIPT_DIR" || test_result_finish FAIL "cannot enter $SCRIPT_DIR"

ffs_prepare "$TESTNAME"
FFS_CLIENTS_REQUESTED="$FFS_CLIENTS"
workers_dir="$FFS_OUT/workers"
mkdir -p "$workers_dir"
domains=""
FFS_PIDS=""
for combo in $FFS_COMBOS; do
    domains="$(append_unique "$domains" "${combo%%:*}")"
done
ngroups=0
for combo in $FFS_COMBOS; do
    ngroups=$((ngroups + 1))
done
if [ "$ngroups" -gt 16 ]; then
    test_result_finish FAIL "$ngroups domain and PD groups exceed the supported 16 simultaneous clients, reduce --domains"
fi
# Clients per group. auto: each domain gets its free FastRPC sessions (compute-cb
# sessions minus descriptors other processes hold, never below 0). With more
# free sessions than PD groups, one session is kept for system clients and the
# rest is split evenly over the groups; otherwise every free session is used,
# one client per group, with no reserve, and the remaining groups do not
# overlap. The run stays at or below the DUT capacity (oversubscription belongs
# to the session limit suites). A number given with --clients is used as is.
plan=""
domcap=""
domfree=""
for d in $domains; do
    gd=0
    dcombos=""
    for combo in $FFS_COMBOS; do
        if [ "${combo%%:*}" = "$d" ]; then
            gd=$((gd + 1))
            dcombos="$dcombos $combo"
        fi
    done
    dname="$(domain_to_name "$d")"
    take="$gd"
    if cap="$(ffs_domain_sessions "$d")"; then
        read -r sess busy ncb nbound <<EOF
$cap
EOF
        free=$((sess - busy))
        dup=""
        if [ "$d" = 0 ]; then
            dup=", +4 ADSP duplicate sessions"
        fi
        log_info "[FFS] capacity domain=$dname sessions=$sess (compute-cb devices=$ncb, bound to the driver=$nbound$dup, at most 14) held_by_other_processes=$busy free=$free groups=$gd"
        # Held descriptors can exceed the count (dup()ed fds): no free
        # session is then measured, never less.
        if [ "$free" -lt 0 ]; then
            free=0
        fi
    else
        free=""
        log_info "[FFS] capacity domain=$dname not readable (no compute-cb device labelled $(domain_to_endpoint_label "$d") under /sys/bus/platform/devices)"
    fi
    domfree="$domfree $d=${free:-unknown}"
    if [ "$FFS_CLIENTS" != auto ]; then
        per="$FFS_CLIENTS"
        src="cli"
    elif [ -z "$free" ]; then
        per=1
        src="auto, capacity unknown: 1 per group"
    elif [ "$free" -gt "$gd" ]; then
        spare=$((free - 1))
        per=$((spare / gd))
        src="auto, $free free - 1 reserved session (generic bound) over $gd group(s)"
    elif [ "$free" -ge 1 ]; then
        per=1
        take="$free"
        src="auto, $free free session(s) for $gd group(s), every free session used, no reserve"
    else
        per=1
        take=0
        src="auto, no free session"
    fi
    n=0
    for combo in $dcombos; do
        n=$((n + 1))
        if [ "$n" -le "$take" ]; then
            plan="$plan $combo=$per"
        else
            log_info "[FFS] not overlapped: $(ffs_combo_tag "$combo"), domain $dname has ${free:-0} free session(s) for $gd group(s); that group runs alone in FastRPC_Full_Suite_Validation"
        fi
    done
    log_info "[FFS] clients domain=$dname per_group=$per groups_overlapped=$take of $gd ($src)"
done
# At most 16 overlapping clients (generic bound): lower the largest group to fit (min 1).
while :; do
    total=0
    maxc=1
    for e in $plan; do
        total=$((total + ${e#*=}))
        if [ "${e#*=}" -gt "$maxc" ]; then
            maxc="${e#*=}"
        fi
    done
    if [ "$total" -le 16 ] || [ "$maxc" -le 1 ]; then
        break
    fi
    np=""
    done1=0
    for e in $plan; do
        if [ "$done1" -eq 0 ] && [ "${e#*=}" -eq "$maxc" ]; then
            np="$np ${e%=*}=$((maxc - 1))"
            done1=1
        else
            np="$np $e"
        fi
    done
    plan="$np"
done
# Every client, whatever its domain, also opens a short-lived session on the
# default domain CDSP (domain 3): libadsprpc queries DEFAULT_DOMAIN_ID
# capabilities (fastrpc_cap.c check_error_code_change_present,
# check_userspace_allocation_capability), and fastrpc_get_cap opens a device
# session for the query when the domain is not open yet. The default domain
# therefore serves all overlapping clients: lower the largest group (min 1),
# then leave groups out of the overlap (other domains first, from the end),
# until the total fits the CDSP free sessions minus one reserved session.
defbudget=""
for e in $domfree; do
    if [ "${e%%=*}" = 3 ] && [ "${e#*=}" != unknown ]; then
        defbudget="${e#*=}"
        if [ "$defbudget" -gt 1 ]; then
            defbudget=$((defbudget - 1))
        fi
    fi
done
if [ -n "$defbudget" ] && [ "$FFS_CLIENTS" = auto ]; then
    while :; do
        total=0
        maxc=1
        for e in $plan; do
            total=$((total + ${e#*=}))
            if [ "${e#*=}" -gt "$maxc" ]; then
                maxc="${e#*=}"
            fi
        done
        if [ "$total" -le "$defbudget" ] || [ "$maxc" -le 1 ]; then
            break
        fi
        np=""
        done1=0
        for e in $plan; do
            if [ "$done1" -eq 0 ] && [ "${e#*=}" -eq "$maxc" ]; then
                np="$np ${e%=*}=$((maxc - 1))"
                done1=1
            else
                np="$np $e"
            fi
        done
        plan="$np"
    done
    for pass in other default; do
        rev=""
        for e in $plan; do
            rev="$e $rev"
        done
        for e in $rev; do
            total=0
            for e2 in $plan; do
                total=$((total + ${e2#*=}))
            done
            [ "$total" -gt "$defbudget" ] || break
            combo="${e%=*}"
            if { [ "$pass" = other ] && [ "${combo%%:*}" != 3 ]; } || { [ "$pass" = default ] && [ "${combo%%:*}" = 3 ]; }; then
                np=""
                for e2 in $plan; do
                    [ "$e2" = "$e" ] || np="$np $e2"
                done
                plan="$np"
                log_info "[FFS] not overlapped: $(ffs_combo_tag "$combo"), every client also opens a short-lived CDSP session and CDSP has $defbudget session(s) for overlapping clients; that group runs alone in FastRPC_Full_Suite_Validation"
            fi
        done
    done
    log_info "[FFS] default domain budget: CDSP serves every overlapping client, $defbudget session(s) after the reserve"
fi
i=0
list=""
for e in $plan; do
    combo="${e%=*}"
    c=1
    while [ "$c" -le "${e#*=}" ]; do
        i=$((i + 1))
        list="$list $combo/$c"
        c=$((c + 1))
    done
done
log_info "[FFS] suite=$TESTNAME level=concurrency clients=$i (requested ${FFS_CLIENTS_REQUESTED} per group, max 16 overlapping), groups:$FFS_COMBOS plan:$plan"
for d in $domains; do
    dn=0
    for w in $list; do
        combo="${w%/*}"
        if [ "${combo%%:*}" = "$d" ]; then
            dn=$((dn + 1))
        fi
    done
    log_info "[FFS] effective overlap: domain=$d clients=$dn"
    # A session refusal is contention only when the clients that actually run
    # exceed the measured free sessions (explicit --clients) or the capacity is
    # unknown; within a known capacity it is a FAIL.
    dfree=unknown
    for e in $domfree; do
        if [ "${e%%=*}" = "$d" ]; then
            dfree="${e#*=}"
        fi
    done
    # The default domain CDSP also serves the short-lived session of every
    # client of the other domains (see the budget above).
    demand="$dn"
    if [ "$d" = 3 ]; then
        demand=$i
    fi
    excuse=0
    if [ "$dfree" = unknown ]; then
        excuse=1
    elif [ "$demand" -gt "$dfree" ]; then
        excuse=1
        log_warn "[FFS] domain=$(domain_to_name "$d"): $demand session(s) needed by the overlapping clients (--clients $FFS_CLIENTS) exceed the $dfree free session(s); session rejections are expected and re-run alone"
    fi
    domcap="$domcap $d=$dn/$dfree/$excuse"
done
if [ "$i" -lt 2 ]; then
    test_result_finish SKIP "only $i client would run (--clients $FFS_CLIENTS_REQUESTED, $ngroups domain and PD group), no overlap possible, use --clients 2 or more domains, or free FastRPC sessions"
fi
ffs_window_open
t0="$(ffs_now_ms)"
for w in $list; do
    combo="${w%/*}"
    c="${w##*/}"
    tag="$(ffs_combo_tag "$combo")_c$c"
    mkdir -p "$workers_dir/$tag"
    ffs_exec "${combo%%:*}" "${combo##*:}" "$workers_dir/$tag/fastrpc_test.log" "$workers_dir/$tag/rc" &
    FFS_PIDS="$FFS_PIDS $!"
    ffs_now_ms >"$workers_dir/$tag/start_ms"
    log_info "[FFS] started client=$tag pid=$! cmd=./$FFS_BIN_NAME -d ${combo%%:*} -t linux -U ${combo##*:}${FFS_ARCH:+ -a $FFS_ARCH} timeout=${FFS_TIMEOUT}s cwd=$FFS_RUN_DIR log=$workers_dir/$tag/fastrpc_test.log"
done
for pid in $FFS_PIDS; do
    wait "$pid"
done
FFS_PIDS=""
t1="$(ffs_now_ms)"
log_info "[FFS] all clients finished, wall time $((t1 - t0)) ms"
# shellcheck disable=SC2086 # domain ids are words
ffs_window_check concurrency "$FFS_OUT/concurrency" $domains
kern_rc="$?"
kern_reason="$FFS_KERN_REASON"
dmesg_delta="$FFS_OUT/concurrency/dmesg-delta.log"
nosess="$(grep -c 'No session available' "$dmesg_delta" 2>/dev/null)" || nosess=0
log_info "[FFS] kernel window: 'No session available' lines=$nosess (fastrpc_device_open returns -EBUSY when fastrpc_session_alloc finds no free compute-cb session)"
rejected=""
for w in $list; do
    combo="${w%/*}"
    c="${w##*/}"
    tag="$(ffs_combo_tag "$combo")_c$c"
    rcv="$(cat "$workers_dir/$tag/rc" 2>/dev/null)"
    ffs_judge "$tag" "${combo%%:*}" "$workers_dir/$tag/fastrpc_test.log" "${rcv:-1}"
    dom_clients=0
    for w2 in $list; do
        if [ "${w2%%:*}" = "${combo%%:*}" ]; then
            dom_clients=$((dom_clients + 1))
        fi
    done
    dcap=""
    for e in $domcap; do
        if [ "${e%%=*}" = "${combo%%:*}" ]; then
            dcap="${e#*=}"
        fi
    done
    refused=0
    if [ "$FFS_VERDICT" = FAIL ] && ffs_session_rejected "$workers_dir/$tag/fastrpc_test.log" "$dmesg_delta" "${combo%%:*}"; then
        refused=1
    fi
    if [ "$refused" -eq 1 ] && [ "${dcap##*/}" = 0 ]; then
        dfree="${dcap#*/}"
        ffs_record FAIL "$tag: FastRPC session refused within the measured capacity (domain $(domain_to_name "${combo%%:*}") ran ${dcap%%/*} client(s), ${dfree%/*} free session(s) before the start; client: ERROR 0x72 Unable to create FastRPC session, kernel: $(ffs_domain_rproc "${combo%%:*}") No session available)"
    elif [ "$refused" -eq 1 ] && [ "$dom_clients" -gt 1 ]; then
        log_info "[FFS] domain ${combo%%:*} had $dom_clients overlapping clients, plan above the free sessions or capacity unknown (${dcap})"
        log_info "[FFS] $tag was rejected by session exhaustion (client: ERROR 0x72 Unable to create FastRPC session, kernel: $(ffs_domain_rproc "${combo%%:*}") No session available), re-run alone below"
        : >"$workers_dir/$tag/rejected"
        rejected="$rejected $w"
    else
        ffs_record "$FFS_VERDICT" "$FFS_REASON"
    fi
    echo "$FFS_N_PASS $FFS_N_FAIL $FFS_N_SKIP" >"$workers_dir/$tag/counts"
done
# isolation: clients of one group see the same per-test outcomes.
for combo in $FFS_COMBOS; do
    first=""
    for w in $list; do
        [ "${w%/*}" = "$combo" ] || continue
        tag="$(ffs_combo_tag "$combo")_c${w##*/}"
        [ ! -e "$workers_dir/$tag/rejected" ] || continue
        sorted="$workers_dir/$tag/tests.sorted"
        sort "$workers_dir/$tag/fastrpc_test.log.tests" >"$sorted"
        if [ -z "$first" ]; then
            first="$sorted"
            continue
        fi
        if cmp -s "$first" "$sorted"; then
            test_result_record PASS "$tag: per-test outcomes equal the first client of the group"
        else
            log_info "[FFS] outcome diff for $tag:"
            diff "$first" "$sorted" | head -n 20
            test_result_record FAIL "$tag: per-test outcomes differ from the first client of the same group while running concurrently"
        fi
    done
done
# A client rejected for lack of a free session must pass when it runs alone:
# the sessions were released and the rejection was contention, not a defect.
for w in $rejected; do
    combo="${w%/*}"
    c="${w##*/}"
    tag="$(ffs_combo_tag "$combo")_c$c"
    ffs_run_group "$combo" "retry_c$c"
    if [ "$FFS_VERDICT" = PASS ]; then
        test_result_record PASS "$tag: rejected while $i clients overlapped (no free session), passed alone afterwards"
    else
        test_result_record FAIL "$tag: rejected while overlapping and still $FFS_VERDICT alone: $FFS_REASON"
    fi
done
FFS_VERDICT=PASS
FFS_REASON=""
FFS_KERN_REASON="$kern_reason"
ffs_apply_kernel concurrency "$kern_rc"
case "$FFS_VERDICT" in
    FAIL) test_result_record FAIL "$FFS_REASON" ;;
    SKIP) test_result_finish_skip_unless_failed "$FFS_REASON" ;;
    *) test_result_record PASS "no fault or DSP crash while $i clients overlapped, remoteproc running" ;;
esac
test_result_finish
