#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Lifecycle_KPI"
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


SUITE_DESC="timing of docker save, rmi, load and container start for one image, median, min and max"

SAMPLES=7
WARMUP=1
MAX_SAVE_MS=""
MAX_RMI_MS=""
MAX_LOAD_MS=""
MAX_RUN_MS=""
MIN_SAVE_MBPS=""
MIN_LOAD_MBPS=""

suite_usage() {
    printf '%s\n' \
        "  --samples N          measured cycles, 3-200 (default: $SAMPLES)" \
        "  --warmup N           discarded cycles before measuring, 0-20 (default: $WARMUP)" \
        "  --max-save-ms N      optional goal: median docker save time" \
        "  --max-rmi-ms N       optional goal: median docker rmi time" \
        "  --max-load-ms N      optional goal: median docker load time" \
        "  --max-run-ms N       optional goal: median docker run --rm time of the exit-0 container" \
        "  --min-save-mbps N    optional goal: median save throughput in MB/s" \
        "  --min-load-mbps N    optional goal: median load throughput in MB/s"
}

suite_opt() {
    [ "$#" -ge 2 ] || return 1
    case "$1" in
        --samples) opt_num "$1" "$2" 3 200; SAMPLES=$2 ;;
        --warmup) opt_num "$1" "$2" 0 20; WARMUP=$2 ;;
        --max-save-ms) opt_num "$1" "$2" 1 100000000; MAX_SAVE_MS=$2 ;;
        --max-rmi-ms) opt_num "$1" "$2" 1 100000000; MAX_RMI_MS=$2 ;;
        --max-load-ms) opt_num "$1" "$2" 1 100000000; MAX_LOAD_MS=$2 ;;
        --max-run-ms) opt_num "$1" "$2" 1 100000000; MAX_RUN_MS=$2 ;;
        --min-save-mbps) opt_num "$1" "$2" 1 100000; MIN_SAVE_MBPS=$2 ;;
        --min-load-mbps) opt_num "$1" "$2" 1 100000; MIN_LOAD_MBPS=$2 ;;
        *) return 1 ;;
    esac
    SUITE_OPT_SHIFT=2
}

# summary <metric> <file> <unit>
# Print and return "median" in SUMMARY_MED, log count/min/median/max.
summary() {
    s_line=$(numeric_min_median_max "$2") || s_line=""
    if [ -z "$s_line" ]; then
        SUMMARY_MED=""
        return 1
    fi
    read -r s_n s_min s_med s_max <<EOF
$s_line
EOF
    SUMMARY_MED=$s_med
    log_info "KPI $1: n=$s_n min=$s_min median=$s_med max=$s_max $3"
    printf '%s,%s,%s,%s,%s,%s\n' "$1" "$s_n" "$s_min" "$s_med" "$s_max" "$3" >>"$OUT_DIR/$TESTNAME.csv"
}

# goal_max <metric> <median> <limit>
goal_max() {
    [ -n "$3" ] || return 0
    if awk -v m="$2" -v l="$3" 'BEGIN { exit !(m <= l) }'; then
        test_result_record PASS "$1 median $2 is within the goal $3"
    else
        test_result_record FAIL "$1 median $2 misses the goal of at most $3"
    fi
}

goal_min() {
    [ -n "$3" ] || return 0
    if awk -v m="$2" -v l="$3" 'BEGIN { exit !(m >= l) }'; then
        test_result_record PASS "$1 median $2 meets the goal $3"
    else
        test_result_record FAIL "$1 median $2 misses the goal of at least $3"
    fi
}

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create scratch image from $DIMG_SRC"
    tag=$DIMG_NEW_TAG
    id=$DIMG_NEW_ID
    tarf="$DIMG_WORK/kpi.tar"
    size=$(docker image inspect --format '{{.Size}}' "$tag" 2>/dev/null | head -n 1)
    log_info "KPI workload: image $tag (source $DIMG_SRC), image size ${size:-?} bytes, warmup $WARMUP, samples $SAMPLES, os: $(awk -F= '$1 == "PRETTY_NAME" { gsub(/"/, "", $2); print $2 }' /etc/os-release 2>/dev/null), storage: $(run_with_bounded_timeout 30 docker info --format '{{.Driver}}' 2>/dev/null)"
    : >"$OUT_DIR/$TESTNAME.csv"
    printf '%s\n' "metric,n,min,median,max,unit" >"$OUT_DIR/$TESTNAME.csv"
    : >"$DIMG_WORK/k.save"
    : >"$DIMG_WORK/k.rmi"
    : >"$DIMG_WORK/k.load"
    : >"$DIMG_WORK/k.run"
    : >"$DIMG_WORK/k.savembps"
    : >"$DIMG_WORK/k.loadmbps"
    total=$((WARMUP + SAMPLES))
    i=0
    log_info "sample save_ms rmi_ms load_ms run_ms tar_bytes"
    while [ "$i" -lt "$total" ]; do
        i=$((i + 1))
        dimg_run docker save -o "$tarf" "$tag"
        save_ms=$DIMG_MS
        [ "$DIMG_RC" -eq 0 ] || dimg_abort "sample $i: docker save rc=$DIMG_RC, the measurement is invalid"
        tbytes=$(wc -c <"$tarf" | tr -d ' ')
        dimg_manifest_check "$tarf" "$tag" || dimg_abort "sample $i: the archive is not valid, the measurement is invalid"
        dimg_run docker rmi "$tag"
        rmi_ms=$DIMG_MS
        [ "$DIMG_RC" -eq 0 ] || dimg_abort "sample $i: docker rmi rc=$DIMG_RC, the measurement is invalid"
        dimg_run docker load -i "$tarf"
        load_ms=$DIMG_MS
        [ "$DIMG_RC" -eq 0 ] || dimg_abort "sample $i: docker load rc=$DIMG_RC, the measurement is invalid"
        got=$(dimg_id_of "$tag") || got=""
        [ "$got" = "$id" ] || dimg_abort "sample $i: loaded ID '${got:-<absent>}' differs from $id, the measurement is invalid"
        # shellcheck disable=SC2086
        dimg_run docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag" $DIMG_RUN_ARGS
        run_ms=$DIMG_MS
        [ "$DIMG_RC" -eq 0 ] || dimg_abort "sample $i: container run rc=$DIMG_RC, the measurement is invalid"
        tag_note=""
        if [ "$i" -le "$WARMUP" ]; then
            tag_note=" (warm-up, discarded)"
        else
            echo "$save_ms" >>"$DIMG_WORK/k.save"
            echo "$rmi_ms" >>"$DIMG_WORK/k.rmi"
            echo "$load_ms" >>"$DIMG_WORK/k.load"
            echo "$run_ms" >>"$DIMG_WORK/k.run"
            awk -v b="$tbytes" -v m="$save_ms" 'BEGIN { if (m > 0) printf "%.3f\n", b / 1000 / m }' >>"$DIMG_WORK/k.savembps"
            awk -v b="$tbytes" -v m="$load_ms" 'BEGIN { if (m > 0) printf "%.3f\n", b / 1000 / m }' >>"$DIMG_WORK/k.loadmbps"
        fi
        log_info "$i $save_ms $rmi_ms $load_ms $run_ms $tbytes$tag_note"
    done
    summary save "$DIMG_WORK/k.save" ms || dimg_abort "no save sample was recorded"
    save_med=$SUMMARY_MED
    summary rmi "$DIMG_WORK/k.rmi" ms || dimg_abort "no rmi sample was recorded"
    rmi_med=$SUMMARY_MED
    summary load "$DIMG_WORK/k.load" ms || dimg_abort "no load sample was recorded"
    load_med=$SUMMARY_MED
    summary run "$DIMG_WORK/k.run" ms || dimg_abort "no run sample was recorded"
    run_med=$SUMMARY_MED
    summary save_throughput "$DIMG_WORK/k.savembps" MB/s || log_info "save throughput not computed (sub-millisecond save)"
    smbps=$SUMMARY_MED
    summary load_throughput "$DIMG_WORK/k.loadmbps" MB/s || log_info "load throughput not computed (sub-millisecond load)"
    lmbps=$SUMMARY_MED
    test_result_record PASS "measured $SAMPLES verified cycles: save median $save_med ms, rmi $rmi_med ms, load $load_med ms, run $run_med ms (table $OUT_DIR/$TESTNAME.csv)"
    goal_max save_ms "$save_med" "$MAX_SAVE_MS"
    goal_max rmi_ms "$rmi_med" "$MAX_RMI_MS"
    goal_max load_ms "$load_med" "$MAX_LOAD_MS"
    goal_max run_ms "$run_med" "$MAX_RUN_MS"
    if [ -n "$MIN_SAVE_MBPS" ]; then
        if [ -n "$smbps" ]; then
            goal_min save_mbps "$smbps" "$MIN_SAVE_MBPS"
        else
            test_result_record FAIL "--min-save-mbps was given but no throughput could be measured"
        fi
    fi
    if [ -n "$MIN_LOAD_MBPS" ]; then
        if [ -n "$lmbps" ]; then
            goal_min load_mbps "$lmbps" "$MIN_LOAD_MBPS"
        else
            test_result_record FAIL "--min-load-mbps was given but no throughput could be measured"
        fi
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
