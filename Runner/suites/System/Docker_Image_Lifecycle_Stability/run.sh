#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Lifecycle_Stability"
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


SUITE_DESC="repeated save, rmi, load and run cycles with daemon and resource health checks"

ITERATIONS=10
DURATION=0
FD_GROWTH_MAX=32
SPACE_GROWTH_KB=65536
MEM_GROWTH_KB=65536

suite_usage() {
    printf '%s\n' \
        "  --iterations N       lifecycle cycles, 1-1000 (default: $ITERATIONS)" \
        "  --duration SEC       keep cycling until SEC seconds passed, 0 = ITERATIONS only (default: $DURATION)" \
        "  --fd-growth-max N    allowed growth of dockerd open files after the first cycle (default: $FD_GROWTH_MAX)" \
        "  --space-growth-kb N  allowed growth of the image store size after cycle 1, kB (default: $SPACE_GROWTH_KB)" \
        "  --mem-growth-kb N    allowed dockerd+containerd VmRSS growth after cycle 1, kB (default: $MEM_GROWTH_KB)"
}

suite_opt() {
    [ "$#" -ge 2 ] || return 1
    case "$1" in
        --iterations) opt_num "$1" "$2" 1 1000; ITERATIONS=$2 ;;
        --duration) opt_num "$1" "$2" 0 86400; DURATION=$2 ;;
        --fd-growth-max) opt_num "$1" "$2" 0 100000; FD_GROWTH_MAX=$2 ;;
        --space-growth-kb) opt_num "$1" "$2" 0 100000000; SPACE_GROWTH_KB=$2 ;;
        --mem-growth-kb) opt_num "$1" "$2" 0 100000000; MEM_GROWTH_KB=$2 ;;
        *) return 1 ;;
    esac
    SUITE_OPT_SHIFT=2
}

dockerd_pid() {
    if command -v pidof >/dev/null 2>&1; then
        pidof dockerd 2>/dev/null | awk '{ print $1 }'
    fi
}

fd_count() {
    if [ -z "$1" ] || [ ! -d "/proc/$1/fd" ]; then
        echo ""
        return 0
    fi
    find "/proc/$1/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '
}

daemon_rss_kb() {
    # Sum of VmRSS of dockerd and containerd (the daemons that own the image store).
    total=0
    seen=0
    for pn in dockerd containerd; do
        for pp in $(pidof "$pn" 2>/dev/null); do
            v=$(awk '/^VmRSS:/ { print $2 }' "/proc/$pp/status" 2>/dev/null)
            if [ -n "$v" ]; then
                total=$((total + v))
                seen=1
            fi
        done
    done
    if [ "$seen" -eq 1 ]; then
        echo "$total"
    else
        echo ""
    fi
}

mem_avail_kb() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}

store_used_kb() {
    # Print the summed size in kB of the image store directories, nothing when
    # one of them cannot be measured; store.kb keeps the per-directory sizes.
    [ "$STORE_OK" -eq 1 ] || return 0
    if dimg_store_kb "$DIMG_WORK/store.dirs" "$DIMG_WORK/store.kb"; then
        sk_total=$(head -n 1 "$DIMG_WORK/store.kb")
        echo "${sk_total%% *}"
    fi
}

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create scratch image from $DIMG_SRC"
    tag=$DIMG_NEW_TAG
    id=$DIMG_NEW_ID
    tarf="$DIMG_WORK/cycle.tar"
    STORE_OK=1
    if ! dimg_store_dirs "$DIMG_WORK/store.dirs"; then
        STORE_OK=0
        log_info "the image store directories could not be determined (see above), the store size check is not part of the verdict"
    fi
    root=$(tr '\n' ' ' <"$DIMG_WORK/store.dirs")
    dpid=$(dockerd_pid)
    log_info "dockerd pid=${dpid:-unknown} image store: ${root:-none}, ITERATIONS=$ITERATIONS DURATION=$DURATION"
    printf '%s\n' "iter save_ms rmi_ms load_ms run_ms dockerd_fds mem_avail_kb store_used_kb labelled_images" >"$OUT_DIR/$TESTNAME.table"
    log_info "iter save_ms rmi_ms load_ms run_ms fds memavail_kb used_kb images"

    start=$(get_monotonic_seconds)
    it=0
    fd0=""
    mem0=$(mem_avail_kb)
    rss0=""
    rss=""
    used0=""
    fails=0
    while :; do
        it=$((it + 1))
        # shellcheck disable=SC2086
        {
            dimg_run docker save -o "$tarf" "$tag"
            save_ms=$DIMG_MS
            save_rc=$DIMG_RC
            dimg_run docker rmi "$tag"
            rmi_ms=$DIMG_MS
            rmi_rc=$DIMG_RC
            gone=0
            if dimg_absent "$tag"; then gone=1; fi
            dimg_run docker load -i "$tarf"
            load_ms=$DIMG_MS
            load_rc=$DIMG_RC
            dimg_run docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag" $DIMG_RUN_ARGS
            run_ms=$DIMG_MS
            run_rc=$DIMG_RC
        }
        got=$(dimg_id_of "$tag") || got=""
        dimg_refs_file "$DIMG_WORK/refs" --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID"
        nimg=$(grep -c . "$DIMG_WORK/refs")
        fds=$(fd_count "$dpid")
        mem=$(mem_avail_kb)
        rss=$(daemon_rss_kb)
        store_used_kb >"$DIMG_WORK/store.now"
        used=$(head -n 1 "$DIMG_WORK/store.now")
        sk_line=$(head -n 1 "$DIMG_WORK/store.kb" 2>/dev/null)
        [ "$it" -gt 1 ] || used0=$used
        log_info "$it $save_ms $rmi_ms $load_ms $run_ms ${fds:-na} ${mem:-na} ${used:-na} $nimg rss=${rss:-na} store:${sk_line#* }"
        printf '%s\n' "$it $save_ms $rmi_ms $load_ms $run_ms ${fds:-na} ${mem:-na} ${used:-na} $nimg rss=${rss:-na}" >>"$OUT_DIR/$TESTNAME.table"
        why=""
        [ "$save_rc" -eq 0 ] || why="$why save rc=$save_rc;"
        [ "$rmi_rc" -eq 0 ] || why="$why rmi rc=$rmi_rc;"
        [ "$gone" -eq 1 ] || why="$why tag still listed after rmi;"
        [ "$load_rc" -eq 0 ] || why="$why load rc=$load_rc;"
        [ "$run_rc" -eq 0 ] || why="$why run rc=$run_rc;"
        [ "$got" = "$id" ] || why="$why image ID '${got:-<absent>}' after load, expected $id;"
        [ "$nimg" -eq 1 ] || why="$why $nimg labelled image tag(s) listed, expected 1;"
        if [ -n "$dpid" ] && [ ! -d "/proc/$dpid" ]; then
            why="$why dockerd pid $dpid is gone;"
        fi
        if [ -n "$why" ]; then
            fails=$((fails + 1))
            test_result_record FAIL "cycle $it failed:$why"
            break
        fi
        [ -n "$fd0" ] || fd0=$fds
        [ -n "$rss0" ] || rss0=$rss
        if [ "$DURATION" -gt 0 ]; then
            elapsed=$(($(get_monotonic_seconds) - start))
            [ "$elapsed" -lt "$DURATION" ] || break
        elif [ "$it" -ge "$ITERATIONS" ]; then
            break
        fi
    done
    elapsed=$(($(get_monotonic_seconds) - start))
    if [ "$fails" -eq 0 ]; then
        test_result_record PASS "$it save/rmi/load/run cycles in ${elapsed}s kept ID $id and one listed tag every time"
    fi

    # Resource health across the run.
    if [ -n "$fd0" ] && [ -n "$fds" ]; then
        growth=$((fds - fd0))
        if [ "$growth" -le "$FD_GROWTH_MAX" ]; then
            test_result_record PASS "dockerd open files $fd0 after cycle 1, $fds after cycle $it (growth $growth, limit $FD_GROWTH_MAX)"
        else
            test_result_record FAIL "dockerd open files grew from $fd0 to $fds over $it cycles, limit $FD_GROWTH_MAX"
        fi
    else
        log_info "dockerd fd count unavailable (pid '${dpid:-none}'), not part of the verdict"
    fi
    if [ -n "$mem0" ] && [ -n "$mem" ]; then
        log_info "MemAvailable $mem0 kB at start, $mem kB at end (system-wide, informational, not part of the verdict)"
    fi
    if [ -n "$rss0" ] && [ -n "$rss" ]; then
        rgrow=$((rss - rss0))
        if [ "$rgrow" -le "$MEM_GROWTH_KB" ]; then
            test_result_record PASS "dockerd+containerd VmRSS $rss0 kB after cycle 1, $rss kB after cycle $it (growth $rgrow kB, limit $MEM_GROWTH_KB kB)"
        else
            test_result_record FAIL "dockerd+containerd VmRSS grew from $rss0 kB to $rss kB over $it cycles, limit $MEM_GROWTH_KB kB"
        fi
    else
        log_info "dockerd/containerd VmRSS unavailable, not part of the verdict"
    fi
    if [ -n "$used0" ] && [ -n "$used" ]; then
        grow=$((used - used0))
        if [ "$grow" -le "$SPACE_GROWTH_KB" ]; then
            test_result_record PASS "size of the image store ($root) went from $used0 kB after cycle 1 to $used kB after cycle $it (growth $grow kB, limit $SPACE_GROWTH_KB kB; $(head -n 1 "$DIMG_WORK/store.kb" | cut -d' ' -f2-))"
        else
            test_result_record FAIL "size of the image store ($root) grew by $grow kB from cycle 1 to cycle $it, limit $SPACE_GROWTH_KB kB (layers or content not freed; $(head -n 1 "$DIMG_WORK/store.kb" | cut -d' ' -f2-))"
        fi
    else
        log_info "image store size unavailable (after cycle 1: '${used0:-none}', last: '${used:-none}'), the store size check is not part of the verdict"
    fi
    dimg_run docker version --format '{{.Server.Version}}'
    if [ "$DIMG_RC" -eq 0 ]; then
        test_result_record PASS "docker daemon still answers after the run"
    else
        test_result_record FAIL "docker daemon does not answer after the run, rc=$DIMG_RC"
    fi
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
