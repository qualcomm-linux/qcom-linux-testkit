#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Lifecycle_Validation"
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


SUITE_DESC="docker images, save, rmi, load, run and in-use rmi refusal on one image"

suite_usage() { :; }
suite_opt() { return 1; }

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create the scratch image from $DIMG_SRC"
    tag=$DIMG_NEW_TAG
    id=$DIMG_NEW_ID
    id12=$(dimg_short_id "$id")
    repo=${tag%:*}
    tver=${tag##*:}
    tarf="$DIMG_WORK/lifecycle.tar"
    cname="dil-$DIMG_RUN_ID-c"

    # Step 1: docker images lists repo:tag with the image ID.
    dimg_run docker images
    if awk -v r="$repo" -v t="$tver" -v i="$id12" 'index($0, r) && index($0, t) && index($0, i) { f = 1 } END { exit !f }' "$DIMG_OUT"; then
        test_result_record PASS "docker images lists $tag with image ID $id12"
    else
        test_result_record FAIL "docker images does not list $tag with ID $id12 on one line, see the table above"
    fi
    dimg_refs_file "$DIMG_WORK/refs"
    if grep -Fxq "$tag $id12" "$DIMG_WORK/refs"; then
        test_result_record PASS "docker images --format reports $tag $id12"
    else
        log_info "refs: $(grep -F "$repo" "$DIMG_WORK/refs" | tr '\n' ';')"
        test_result_record FAIL "docker images --format does not report '$tag $id12'"
    fi

    # Step 2: docker save produces a tar with manifest.json and the layers.
    dimg_run docker save -o "$tarf" "$tag"
    if [ "$DIMG_RC" -ne 0 ] || [ ! -s "$tarf" ]; then
        dimg_abort "docker save -o $tarf $tag failed: rc=$DIMG_RC, archive size $(wc -c <"$tarf" 2>/dev/null || echo missing)"
    fi
    log_info "Archive $tarf is $(wc -c <"$tarf" | tr -d ' ') bytes"
    if dimg_manifest_check "$tarf" "$tag"; then
        test_result_record PASS "archive holds manifest.json for $tag, its config and $DIMG_LAYER_COUNT layer(s)"
    else
        test_result_record FAIL "archive $tarf is not a valid docker image archive for $tag"
    fi

    # Step 3: docker rmi makes the image absent.
    dimg_run docker rmi "$tag"
    rmi_rc=$DIMG_RC
    if [ "$rmi_rc" -eq 0 ] && dimg_out_has '^Untagged:'; then
        test_result_record PASS "docker rmi $tag untagged and removed the image"
    else
        test_result_record FAIL "docker rmi $tag: rc=$rmi_rc, expected rc 0 with an Untagged: line"
    fi
    if dimg_absent "$tag"; then
        test_result_record PASS "$tag is absent from docker images after rmi"
    else
        test_result_record FAIL "$tag is still listed by docker images after rmi, or docker images failed"
    fi
    if dimg_id_absent "$id"; then
        test_result_record PASS "image ID $id is gone after rmi"
    else
        test_result_record FAIL "image ID $id still exists after rmi of its only tag, or docker image inspect failed"
    fi

    # Step 4: docker load restores the same image ID.
    dimg_run docker load -i "$tarf"
    load_rc=$DIMG_RC
    if [ "$load_rc" -eq 0 ] && dimg_out_has '^Loaded image'; then
        test_result_record PASS "docker load -i printed 'Loaded image' (rc 0)"
    else
        dimg_abort "docker load -i $tarf: rc=$load_rc, expected rc 0 with a 'Loaded image' line"
    fi
    new=$(dimg_id_of "$tag") || new=""
    if [ "$new" = "$id" ]; then
        test_result_record PASS "$tag was loaded back with the same image ID $id"
    else
        test_result_record FAIL "$tag has image ID '${new:-<absent>}' after load, expected $id"
    fi
    if dimg_listed "$tag"; then
        test_result_record PASS "$tag is listed again after load"
    else
        test_result_record FAIL "$tag is not listed by docker images after load"
    fi

    # Step 5: a container from the loaded image runs and exits 0.
    # shellcheck disable=SC2086
    dimg_run docker run --name "$cname" --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag" $DIMG_RUN_ARGS
    run_rc=$DIMG_RC
    dimg_run docker inspect --format '{{.State.ExitCode}} {{.Image}}' "$cname"
    st=$(head -n 1 "$DIMG_OUT" | tr -d '\r')
    if [ "$run_rc" -eq 0 ] && [ "${st%% *}" = "0" ] && [ "${st#* }" = "$id" ]; then
        test_result_record PASS "container from the loaded image exited 0 and records image $id"
    else
        test_result_record FAIL "container from the loaded image: run rc=$run_rc, inspect '$st', expected exit 0 and image $id"
    fi

    # Step 6: rmi of an image used by a container is refused without -f.
    dimg_run docker rmi "$tag"
    if [ "$DIMG_RC" -ne 0 ] && dimg_out_has 'container'; then
        test_result_record PASS "rmi of an image used by container $cname was refused (rc=$DIMG_RC) naming a container"
    else
        test_result_record FAIL "rmi of an image used by a container: rc=$DIMG_RC, expected a refusal naming the container"
    fi
    still=$(dimg_id_of "$tag") || still=""
    if [ "$still" = "$id" ] && dimg_listed "$tag"; then
        test_result_record PASS "refused rmi left $tag and its ID in place"
    else
        test_result_record FAIL "refused rmi changed the image: $tag has ID '${still:-<absent>}', expected $id"
    fi

    # Step 7: final cleanup, container first, then the image.
    dimg_run docker rm "$cname"
    dimg_run docker rmi "$tag"
    if [ "$DIMG_RC" -eq 0 ] && dimg_absent "$tag" && dimg_id_absent "$id"; then
        test_result_record PASS "final rmi removed $tag and image $id after the container was removed"
    else
        test_result_record FAIL "final rmi: rc=$DIMG_RC, image still present or listed, or the docker query failed"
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
