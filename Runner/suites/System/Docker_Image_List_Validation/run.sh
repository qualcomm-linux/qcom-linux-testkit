#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_List_Validation"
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


SUITE_DESC="docker images listing: columns, formats, filters, aliases and multiple tags of one ID"

suite_usage() { :; }
suite_opt() { return 1; }

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create scratch image a from $DIMG_SRC"
    ta=$DIMG_NEW_TAG
    ia=$DIMG_NEW_ID
    dimg_make_scratch b || dimg_abort "cannot create scratch image b from $DIMG_SRC"
    tb=$DIMG_NEW_TAG
    ib=$DIMG_NEW_ID
    tc="$DIMG_PREFIX/img:$DIMG_RUN_ID-a-second"
    dimg_run docker tag "$ta" "$tc"
    [ "$DIMG_RC" -eq 0 ] || dimg_abort "docker tag $ta $tc failed with rc=$DIMG_RC"
    a12=$(dimg_short_id "$ia")
    b12=$(dimg_short_id "$ib")
    log_info "Images: a=$ta ($a12) a2=$tc ($a12) b=$tb ($b12)"

    if [ "$ia" != "$ib" ]; then
        test_result_record PASS "the two scratch images have different IDs"
    else
        test_result_record FAIL "scratch images a and b share image ID $ia"
    fi

    dimg_run docker images
    plain_rc=$DIMG_RC
    if [ "$plain_rc" -eq 0 ] && [ -s "$DIMG_OUT" ] && grep -Fq "$a12" "$DIMG_OUT" && grep -Fq "$b12" "$DIMG_OUT"; then
        test_result_record PASS "docker images table contains both image IDs"
    else
        test_result_record FAIL "docker images: rc=$plain_rc, table lacks $a12 or $b12"
    fi
    cp "$DIMG_OUT" "$DIMG_WORK/plain.txt"

    dimg_refs_file "$DIMG_WORK/refs" || dimg_abort "docker images --format failed"
    head -n 30 "$DIMG_WORK/refs" | while IFS= read -r l; do log_info "  ref: $l"; done
    if grep -Fxq "$ta $a12" "$DIMG_WORK/refs" && grep -Fxq "$tc $a12" "$DIMG_WORK/refs"; then
        test_result_record PASS "both tags of image a list ID $a12"
    else
        test_result_record FAIL "tags $ta and $tc do not both list ID $a12 in docker images --format"
    fi
    if grep -Fxq "$tb $b12" "$DIMG_WORK/refs"; then
        test_result_record PASS "$tb lists its own ID $b12"
    else
        test_result_record FAIL "$tb does not list ID $b12 in docker images --format"
    fi
    dups=$(sort "$DIMG_WORK/refs" | uniq -d | wc -l | tr -d ' ')
    if [ "$dups" -eq 0 ]; then
        test_result_record PASS "docker images lists no repo:tag line twice"
    else
        test_result_record FAIL "$dups duplicated repo:tag line(s) in docker images"
    fi

    dimg_run docker image ls
    if [ "$DIMG_RC" -eq 0 ]; then
        run_with_bounded_timeout 60 docker image ls --format '{{.Repository}}:{{.Tag}} {{.ID}}' >"$DIMG_WORK/refs.ls.raw" 2>/dev/null
        # Images created in the same second have no defined order, so the
        # two listings are compared as sets.
        tr -d '\r' <"$DIMG_WORK/refs.ls.raw" | sort >"$DIMG_WORK/refs.ls"
        sort "$DIMG_WORK/refs" >"$DIMG_WORK/refs.sorted"
        if cmp -s "$DIMG_WORK/refs.sorted" "$DIMG_WORK/refs.ls"; then
            test_result_record PASS "docker image ls lists exactly what docker images lists ($(wc -l <"$DIMG_WORK/refs.ls" | tr -d ' ') repo:tag lines)"
        else
            test_result_record FAIL "docker image ls and docker images differ: only in docker images: $(grep -Fxv -f "$DIMG_WORK/refs.ls" "$DIMG_WORK/refs.sorted" | head -n 4 | tr '\n' ';') only in docker image ls: $(grep -Fxv -f "$DIMG_WORK/refs.sorted" "$DIMG_WORK/refs.ls" | head -n 4 | tr '\n' ';')"
        fi
    else
        test_result_record FAIL "docker image ls failed with rc=$DIMG_RC"
    fi

    dimg_run docker images --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}'
    if grep -Fxq "$ta $ia" "$DIMG_OUT" && grep -Fxq "$tb $ib" "$DIMG_OUT"; then
        test_result_record PASS "--no-trunc prints the full IDs $ia and $ib that docker image inspect reports"
    else
        test_result_record FAIL "--no-trunc IDs differ from docker image inspect: expected '$ta $ia' and '$tb $ib'"
    fi

    dimg_run docker images -q
    q_rc=$DIMG_RC
    if [ "$q_rc" -eq 0 ] && grep -Fxq "$a12" "$DIMG_OUT" && grep -Fxq "$b12" "$DIMG_OUT" &&
       ! grep -Evq '^[0-9a-f]{12}$' "$DIMG_OUT"; then
        test_result_record PASS "docker images -q prints only 12-digit IDs, including $a12 and $b12"
    else
        test_result_record FAIL "docker images -q: rc=$q_rc, expected only 12-digit IDs including $a12 and $b12"
    fi
    dimg_run docker images -q --no-trunc
    if [ "$DIMG_RC" -eq 0 ] && grep -Fxq "$ia" "$DIMG_OUT" && grep -Fxq "$ib" "$DIMG_OUT"; then
        test_result_record PASS "docker images -q --no-trunc prints $ia and $ib"
    else
        test_result_record FAIL "docker images -q --no-trunc does not print both full IDs"
    fi

    dimg_refs_file "$DIMG_WORK/f.run" --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID"
    n=$(grep -c . "$DIMG_WORK/f.run")
    if [ "$n" -eq 3 ] && ! grep -v "^$DIMG_PREFIX/img:$DIMG_RUN_ID" "$DIMG_WORK/f.run" | grep -q .; then
        test_result_record PASS "filter label=$DIMG_LABEL_KEY returns exactly the 3 scratch tags"
    else
        log_info "filter result: $(tr '\n' ';' <"$DIMG_WORK/f.run")"
        test_result_record FAIL "filter label=$DIMG_LABEL_KEY returned $n entries, expected the 3 scratch tags"
    fi
    dimg_refs_file "$DIMG_WORK/f.n" --filter "label=dil.n=a" --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID"
    n=$(grep -c . "$DIMG_WORK/f.n")
    if [ "$n" -eq 2 ] && grep -Fxq "$ta $a12" "$DIMG_WORK/f.n" && grep -Fxq "$tc $a12" "$DIMG_WORK/f.n"; then
        test_result_record PASS "filter label=dil.n=a returns the two tags of image a only"
    else
        log_info "filter result: $(tr '\n' ';' <"$DIMG_WORK/f.n")"
        test_result_record FAIL "filter label=dil.n=a returned $n entries, expected the two tags of image a"
    fi
    dimg_refs_file "$DIMG_WORK/f.ref" --filter "reference=$DIMG_PREFIX/img:$DIMG_RUN_ID-*"
    n=$(grep -c . "$DIMG_WORK/f.ref")
    if [ "$n" -eq 3 ]; then
        test_result_record PASS "filter reference=$DIMG_PREFIX/img:$DIMG_RUN_ID-* returns the 3 scratch tags"
    else
        log_info "filter result: $(tr '\n' ';' <"$DIMG_WORK/f.ref")"
        test_result_record FAIL "filter reference returned $n entries, expected 3"
    fi
    if ! dimg_refs_file "$DIMG_WORK/f.dangling" --filter dangling=true; then
        test_result_record FAIL "docker images --filter dangling=true failed, the dangling check did not run"
    elif grep -Fq "$DIMG_RUN_ID" "$DIMG_WORK/f.dangling"; then
        test_result_record FAIL "a tagged scratch image is listed as dangling"
    else
        test_result_record PASS "no tagged scratch image is listed as dangling"
    fi

    dimg_run docker image inspect --format '{{.Size}}' "$ta"
    size=$(head -n 1 "$DIMG_OUT" | tr -d '\r')
    case "$size" in
        ''|*[!0-9]*|0) test_result_record FAIL "docker image inspect reports size '$size' for $ta, expected bytes > 0" ;;
        *) test_result_record PASS "image a has a non-zero size of $size bytes" ;;
    esac

    # Removing one tag of an image only untags: the other tag and ID stay.
    dimg_run docker rmi "$tc"
    if [ "$DIMG_RC" -eq 0 ] && dimg_out_has '^Untagged:' && ! dimg_out_has '^Deleted:' &&
       dimg_absent "$tc" && dimg_listed "$ta" && [ "$(dimg_id_of "$ta")" = "$ia" ]; then
        test_result_record PASS "rmi of the second tag untagged it only, $ta and ID $a12 remain listed"
    else
        test_result_record FAIL "rmi $tc: rc=$DIMG_RC, expected Untagged without Deleted and $ta still listed"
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
