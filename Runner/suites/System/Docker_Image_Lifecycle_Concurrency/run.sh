#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Lifecycle_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
OUT_DIR="$SCRIPT_DIR/results"

# Replace an earlier result, so that a bootstrap or option failure is not
# published as that result. test_result_init replaces this file.
if ! echo "$TESTNAME FAIL" >"$RES_FILE"; then
    exit 1
fi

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
# shellcheck disable=SC1091
. "$TOOLS/lib_docker_image.sh"

SUITE_OPT_SHIFT=0

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --image REF          local source image (default: first runnable local image, else" \
        "                       one built offline from the board's sh, true, cat, sleep)" \
        "  --image-tar FILE     docker save archive providing the source image (loaded when absent)" \
        "  --work-dir DIR       directory for the archives and command output (default: a new" \
        "                       dil-work.* directory under the current directory)" \
        "  --cmd-timeout SEC    deadline of every docker command (default: $DIMG_TIMEOUT)"
    suite_usage
    printf '%s\n' "  -h, --help           show this help and exit"
}

# opt_num <option> <value> <min> <max>
# Exit 2 unless <value> is an unsigned number in [min, max].
opt_num() {
    case "$2" in
        ''|*[!0-9]*)
            log_error "$1 needs a number, got '$2'"
            usage
            exit 2
            ;;
    esac
    if [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        log_error "$1 must be between $3 and $4, got '$2'"
        usage
        exit 2
    fi
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --image|--image-tar|--work-dir|--cmd-timeout)
                if [ "$#" -lt 2 ]; then
                    log_error "$1 needs a value"
                    usage
                    exit 2
                fi
                case "$1" in
                    --image) dimg_set_option image "$2" ;;
                    --image-tar) dimg_set_option tar "$2" ;;
                    --work-dir) dimg_set_option workdir "$2" ;;
                    --cmd-timeout)
                        opt_num "$1" "$2" 5 3600
                        dimg_set_option timeout "$2"
                        ;;
                esac
                shift 2
                ;;
            *)
                SUITE_OPT_SHIFT=0
                if suite_opt "$@" && [ "$SUITE_OPT_SHIFT" -gt 0 ]; then
                    shift "$SUITE_OPT_SHIFT"
                    continue
                fi
                log_error "Unknown or incomplete option: $1"
                usage
                exit 2
                ;;
        esac
    done
}


SUITE_DESC="overlapping docker save, rmi, load and run clients on separate images and on one shared archive"

CLIENTS=""
BG_LOAD=1

suite_usage() {
    printf '%s\n' \
        "  --clients N          overlapping docker clients per phase, 2-8 (default: detected, min(nproc, 4) with a floor of 2; an explicit value is limited to nproc)" \
        "  --bg-load 0|1        run a background file writer during the mixed phases (default: $BG_LOAD)"
}

suite_opt() {
    [ "$#" -ge 2 ] || return 1
    case "$1" in
        --clients)
            opt_num "$1" "$2" 2 8
            CLIENTS=$2
            ;;
        --bg-load)
            opt_num "$1" "$2" 0 1
            BG_LOAD=$2
            ;;
        *) return 1 ;;
    esac
    SUITE_OPT_SHIFT=2
}

# worker <phase> <index> <go-file> <action> [args...]
# Wait for the start barrier, then run one docker command. The exit status is
# the docker status. Start and end times go to files for the overlap check.
worker() {
    w_phase=$1
    w_i=$2
    w_go=$3
    shift 3
    dimg_set_out_tag "$w_phase.$w_i."
    while [ ! -e "$w_go" ]; do
        sleep 0.01 2>/dev/null || sleep 1
    done
    monotonic_ms_now
    echo "$MONOTONIC_MS" >"$DIMG_WORK/start.$w_phase.$w_i"
    dimg_run "$@"
    monotonic_ms_now
    echo "$MONOTONIC_MS" >"$DIMG_WORK/end.$w_phase.$w_i"
    exit "$DIMG_RC"
}

# run_phase <phase> <n> <command template using %I% for the index>
# Start n workers on a barrier, wait for each, fill RC_<i> files and check the
# overlap of their intervals. Sets PHASE_FAILS to the count of non-zero exits
# and PHASE_OVERLAP to 1 when all intervals share a moment.
run_phase() {
    rp_phase=$1
    rp_n=$2
    shift 2
    rp_go="$DIMG_WORK/go.$rp_phase"
    rm -f "$rp_go"
    rp_pids=""
    rp_saved=$DIMG_BG_PIDS
    rp_i=1
    while [ "$rp_i" -le "$rp_n" ]; do
        (
            # Each worker runs the command for its index.
            phase_cmd "$rp_phase" "$rp_i" "$rp_go" "$@"
        ) >"$DIMG_WORK/wlog.$rp_phase.$rp_i" 2>&1 &
        rp_pids="$rp_pids $!"
        dimg_bg_add "$!"
        rp_i=$((rp_i + 1))
    done
    : >"$rp_go"
    rp_i=1
    PHASE_FAILS=0
    for rp_p in $rp_pids; do
        wait "$rp_p"
        rp_rc=$?
        echo "$rp_rc" >"$DIMG_WORK/rc.$rp_phase.$rp_i"
        if [ "$rp_rc" -ne 0 ]; then
            PHASE_FAILS=$((PHASE_FAILS + 1))
        fi
        rp_i=$((rp_i + 1))
    done
    DIMG_BG_PIDS=$rp_saved
    PHASE_OVERLAP=1
    rp_maxs=0
    rp_mine=999999999999
    rp_i=1
    while [ "$rp_i" -le "$rp_n" ]; do
        log_info "--- worker $rp_phase.$rp_i: rc=$(cat "$DIMG_WORK/rc.$rp_phase.$rp_i") start=$(cat "$DIMG_WORK/start.$rp_phase.$rp_i" 2>/dev/null) end=$(cat "$DIMG_WORK/end.$rp_phase.$rp_i" 2>/dev/null) ms"
        head -n 12 "$DIMG_WORK/wlog.$rp_phase.$rp_i" | while IFS= read -r rp_l; do
            log_info "    $rp_l"
        done
        rp_s=$(cat "$DIMG_WORK/start.$rp_phase.$rp_i" 2>/dev/null)
        rp_e=$(cat "$DIMG_WORK/end.$rp_phase.$rp_i" 2>/dev/null)
        if [ -z "$rp_s" ] || [ -z "$rp_e" ]; then
            PHASE_OVERLAP=0
        else
            [ "$rp_s" -le "$rp_maxs" ] || rp_maxs=$rp_s
            [ "$rp_e" -ge "$rp_mine" ] || rp_mine=$rp_e
        fi
        rp_i=$((rp_i + 1))
    done
    if [ "$PHASE_OVERLAP" -eq 1 ] && [ "$rp_maxs" -gt "$rp_mine" ]; then
        PHASE_OVERLAP=0
    fi
    log_info "Phase $rp_phase: $rp_n workers, $PHASE_FAILS non-zero exit(s), latest start $rp_maxs ms, earliest end $rp_mine ms, overlapped=$PHASE_OVERLAP"
}

# phase_cmd <phase> <index> <go> <kind> [arg]
# Map a phase kind to the worker command of client <index>.
phase_cmd() {
    pc_phase=$1
    pc_i=$2
    pc_go=$3
    pc_kind=$4
    pc_arg=${5:-}
    pc_tag=""
    pc_spare=""
    eval "pc_tag=\$TAG_$pc_i"
    case "$pc_kind" in
        save) worker "$pc_phase" "$pc_i" "$pc_go" docker save -o "$DIMG_WORK/c$pc_i.tar" "$pc_tag" ;;
        rmi) worker "$pc_phase" "$pc_i" "$pc_go" docker rmi "$pc_tag" ;;
        load) worker "$pc_phase" "$pc_i" "$pc_go" docker load -i "$DIMG_WORK/c$pc_i.tar" ;;
        loadshared) worker "$pc_phase" "$pc_i" "$pc_go" docker load -i "$DIMG_WORK/c1.tar" ;;
        run)
            # shellcheck disable=SC2086
            worker "$pc_phase" "$pc_i" "$pc_go" docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$pc_tag" $DIMG_RUN_ARGS
            ;;
        rmispare)
            eval "pc_spare=\$SPARE_$pc_i"
            worker "$pc_phase" "$pc_i" "$pc_go" docker rmi "$pc_spare"
            ;;
        rmione) worker "$pc_phase" "$pc_i" "$pc_go" docker rmi "$pc_arg" ;;
        *) exit 99 ;;
    esac
}

check_overlap() {
    if [ "$PHASE_OVERLAP" -eq 1 ]; then
        test_result_record PASS "$1: the $CLIENTS clients overlapped in time"
    else
        test_result_record FAIL "$1: the clients did not overlap in time, the phase proves nothing"
    fi
}

suite_main() {
    cpus=$(nproc 2>/dev/null || echo 1)
    case "$cpus" in ''|*[!0-9]*) cpus=1 ;; esac
    if [ -z "$CLIENTS" ]; then
        CLIENTS=$cpus
        [ "$CLIENTS" -gt 4 ] && CLIENTS=4
        [ "$CLIENTS" -lt 2 ] && CLIENTS=2
        clients_src="detected: min(nproc, 4), floor 2"
    else
        if [ "$CLIENTS" -gt "$cpus" ]; then
            CLIENTS=$cpus
        fi
        [ "$CLIENTS" -lt 2 ] && CLIENTS=2
        clients_src="--clients, limited to nproc, floor 2"
    fi
    log_info "Overlapping clients per phase: $CLIENTS ($clients_src; nproc=$cpus), background load: $BG_LOAD"

    t=""
    want=""
    tag1=""
    id1=""
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        dimg_make_scratch "w$i" || dimg_abort "cannot create scratch image w$i"
        eval "TAG_$i=\$DIMG_NEW_TAG"
        eval "ID_$i=\$DIMG_NEW_ID"
        dimg_make_scratch "s$i" || dimg_abort "cannot create spare image s$i"
        eval "SPARE_$i=\$DIMG_NEW_TAG"
        i=$((i + 1))
    done
    eval "tag1=\$TAG_1; id1=\$ID_1"

    # Phase 1: parallel save of N different images.
    run_phase save "$CLIENTS" save
    check_overlap "parallel save"
    ok=1
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        eval "t=\$TAG_$i"
        if [ ! -s "$DIMG_WORK/c$i.tar" ] || ! dimg_manifest_check "$DIMG_WORK/c$i.tar" "$t"; then
            ok=0
            log_info "archive of client $i is invalid"
        fi
        i=$((i + 1))
    done
    if [ "$PHASE_FAILS" -eq 0 ] && [ "$ok" -eq 1 ]; then
        test_result_record PASS "$CLIENTS parallel saves each produced a valid archive for its own tag"
    else
        test_result_record FAIL "parallel save: $PHASE_FAILS client(s) failed, archives valid=$ok"
    fi

    # Phase 2: parallel rmi of N different images.
    run_phase rmi "$CLIENTS" rmi
    check_overlap "parallel rmi"
    left=0
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        eval "t=\$TAG_$i"
        if ! dimg_absent "$t"; then
            left=$((left + 1))
        fi
        i=$((i + 1))
    done
    if [ "$PHASE_FAILS" -eq 0 ] && [ "$left" -eq 0 ]; then
        test_result_record PASS "$CLIENTS parallel rmi removed every image, none left listed"
    else
        test_result_record FAIL "parallel rmi: $PHASE_FAILS client(s) failed, $left tag(s) still listed"
    fi

    # Phase 3: parallel load of N archives.
    run_phase load "$CLIENTS" load
    check_overlap "parallel load"
    bad=0
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        eval "t=\$TAG_$i; want=\$ID_$i"
        got=$(dimg_id_of "$t") || got=""
        if [ "$got" != "$want" ]; then
            bad=$((bad + 1))
            log_info "client $i: $t has ID '${got:-<absent>}', expected $want"
        fi
        i=$((i + 1))
    done
    if [ "$PHASE_FAILS" -eq 0 ] && [ "$bad" -eq 0 ]; then
        test_result_record PASS "$CLIENTS parallel loads restored every tag with its own image ID"
    else
        test_result_record FAIL "parallel load: $PHASE_FAILS client(s) failed, $bad tag(s) with a wrong or missing ID"
    fi

    # Phase 4: the same archive loaded by all clients at once.
    run_phase shared "$CLIENTS" loadshared
    check_overlap "shared-archive load"
    dimg_refs_file "$DIMG_WORK/refs" --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID"
    n=$(grep -Fc "$tag1 " "$DIMG_WORK/refs")
    if [ "$PHASE_FAILS" -eq 0 ] && [ "$n" -eq 1 ] && [ "$(dimg_id_of "$tag1")" = "$id1" ]; then
        test_result_record PASS "$CLIENTS loads of one archive all succeeded, $tag1 is listed once with ID $id1"
    else
        test_result_record FAIL "shared archive load: $PHASE_FAILS client(s) failed, $tag1 listed $n time(s), ID '$(dimg_id_of "$tag1")'"
    fi

    # Phase 5: mixed, containers run while spare images are removed, under file writes.
    if [ "$BG_LOAD" -eq 1 ]; then
        (
            while :; do
                dd if=/dev/zero of="$DIMG_WORK/bg.dat" bs=1M count=16 2>/dev/null
                rm -f "$DIMG_WORK/bg.dat"
                sleep 0.2 2>/dev/null || sleep 1
            done
        ) &
        bgpid=$!
        dimg_bg_add "$bgpid"
        log_info "Background file writer pid $bgpid started in $DIMG_WORK"
    fi
    run_phase mixrun "$CLIENTS" run
    runfails=$PHASE_FAILS
    run_phase mixrm "$CLIENTS" rmispare
    kill "${bgpid:-0}" 2>/dev/null || true
    wait "${bgpid:-0}" 2>/dev/null || true
    DIMG_BG_PIDS=""
    left=0
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        eval "t=\$SPARE_$i"
        if ! dimg_absent "$t"; then
            left=$((left + 1))
        fi
        i=$((i + 1))
    done
    if [ "$runfails" -eq 0 ] && [ "$PHASE_FAILS" -eq 0 ] && [ "$left" -eq 0 ]; then
        test_result_record PASS "container runs and spare-image removals succeeded under background writes, no spare left"
    else
        test_result_record FAIL "mixed phase: $runfails run failure(s), $PHASE_FAILS rmi failure(s), $left spare(s) left"
    fi

    # Phase 6: contention, one stopped container holds image 1, all clients try rmi.
    holder="dil-$DIMG_RUN_ID-holder"
    # shellcheck disable=SC2086
    dimg_run docker create --name "$holder" --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag1" $DIMG_RUN_ARGS
    [ "$DIMG_RC" -eq 0 ] || dimg_abort "cannot create the holder container, rc=$DIMG_RC"
    run_phase contend "$CLIENTS" rmione "$tag1"
    if [ "$PHASE_FAILS" -eq "$CLIENTS" ] && [ "$(dimg_id_of "$tag1")" = "$id1" ]; then
        test_result_record PASS "all $CLIENTS concurrent rmi of an image held by a container were refused, the image stays"
    else
        test_result_record FAIL "contended rmi: $PHASE_FAILS of $CLIENTS refused, ID '$(dimg_id_of "$tag1")', expected all refused and ID $id1"
    fi
    dimg_run docker rm -f "$holder"
}

parse_args "$@"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'dimg_cleanup' EXIT
trap 'dimg_interrupted 1' HUP
trap 'dimg_interrupted 2' INT
trap 'dimg_interrupted 15' TERM

log_info "Starting $TESTNAME: $SUITE_DESC"
mkdir -p "$OUT_DIR"
dimg_begin
suite_main
dimg_end
test_result_finish
