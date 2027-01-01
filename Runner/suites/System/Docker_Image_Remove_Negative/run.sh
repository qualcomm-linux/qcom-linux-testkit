#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Remove_Negative"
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


SUITE_DESC="image remove, load and save error paths: missing, invalid, in-use, multi-tag and corrupt inputs"

suite_usage() { :; }
suite_opt() { return 1; }

ids_unchanged() {
    # ids_unchanged <before-file> <what>
    if ! dimg_all_ids "$DIMG_WORK/ids.after"; then
        test_result_record FAIL "$2: docker images -q failed, the image-ID comparison did not run"
        return 1
    fi
    if cmp -s "$1" "$DIMG_WORK/ids.after"; then
        test_result_record PASS "$2: the set of image IDs is unchanged"
    else
        test_result_record FAIL "$2: image IDs changed: $(diff "$1" "$DIMG_WORK/ids.after" | head -n 4 | tr '\n' ';')"
    fi
}

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create scratch image from $DIMG_SRC"
    tag=$DIMG_NEW_TAG
    id=$DIMG_NEW_ID
    tarf="$DIMG_WORK/good.tar"
    dimg_run docker save -o "$tarf" "$tag"
    [ "$DIMG_RC" -eq 0 ] || dimg_abort "docker save of the scratch image failed with rc=$DIMG_RC"
    tsize=$(wc -c <"$tarf" | tr -d ' ')
    dimg_all_ids "$DIMG_WORK/ids.base" || dimg_abort "cannot list image IDs"

    # rmi of images that do not exist.
    dimg_run docker rmi "$DIMG_PREFIX/none:$DIMG_RUN_ID"
    if [ "$DIMG_RC" -ne 0 ] && dimg_out_has 'no such image'; then
        test_result_record PASS "rmi of a missing image fails with 'No such image' (rc=$DIMG_RC)"
    else
        test_result_record FAIL "rmi of a missing image: rc=$DIMG_RC, expected a failure saying 'No such image'"
    fi
    dimg_run docker rmi "$DIMG_PREFIX/UPPER:bad"
    if [ "$DIMG_TIMED_OUT" -eq 0 ] && [ "$DIMG_RC" -ne 0 ]; then
        test_result_record PASS "rmi of an invalid reference (upper-case repository) fails cleanly (rc=$DIMG_RC)"
    else
        test_result_record FAIL "rmi of an invalid reference: rc=$DIMG_RC timeout=$DIMG_TIMED_OUT, expected a clean non-zero exit"
    fi
    dimg_run docker rmi "sha256:$(printf '%064d' 0)"
    if [ "$DIMG_TIMED_OUT" -eq 0 ] && [ "$DIMG_RC" -ne 0 ]; then
        test_result_record PASS "rmi of an unknown image ID fails cleanly (rc=$DIMG_RC)"
    else
        test_result_record FAIL "rmi of an unknown image ID: rc=$DIMG_RC, expected a non-zero exit"
    fi

    # in use by a stopped container.
    cname="dil-$DIMG_RUN_ID-stopped"
    # shellcheck disable=SC2086
    dimg_run docker create --name "$cname" --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag" $DIMG_RUN_ARGS
    [ "$DIMG_RC" -eq 0 ] || dimg_abort "cannot create a container from $tag, rc=$DIMG_RC"
    dimg_run docker rmi "$tag"
    if [ "$DIMG_RC" -ne 0 ] && dimg_out_has 'container' && [ "$(dimg_id_of "$tag")" = "$id" ]; then
        test_result_record PASS "rmi of an image used by a stopped container is refused and the image stays"
    else
        test_result_record FAIL "rmi with a stopped container: rc=$DIMG_RC, ID '$(dimg_id_of "$tag")', expected a refusal naming the container and ID $id kept"
    fi
    dimg_run docker image rm "$tag"
    if [ "$DIMG_RC" -ne 0 ] && [ "$(dimg_id_of "$tag")" = "$id" ]; then
        test_result_record PASS "docker image rm is refused the same way"
    else
        test_result_record FAIL "docker image rm with a stopped container: rc=$DIMG_RC, expected a refusal"
    fi
    dimg_run docker rmi -f "$tag"
    if [ "$DIMG_RC" -eq 0 ] && dimg_absent "$tag" && dimg_container_exists "$cname"; then
        test_result_record PASS "rmi -f removed $tag, the stopped container $cname still exists"
    else
        test_result_record FAIL "rmi -f with a stopped container: rc=$DIMG_RC, expected the tag removed and the container kept"
    fi
    dimg_run docker rm -f "$cname"

    # in use by a running container, when the image can sleep.
    dimg_run docker load -i "$tarf"
    if dimg_have_cmd "$tag" sleep 0; then
        rname="dil-$DIMG_RUN_ID-running"
        dimg_run docker run -d --name "$rname" --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$tag" sleep 600
        if [ "$DIMG_RC" -eq 0 ]; then
            dimg_run docker rmi "$tag"
            if [ "$DIMG_RC" -ne 0 ] && [ "$(dimg_id_of "$tag")" = "$id" ]; then
                test_result_record PASS "rmi of an image used by a running container is refused"
            else
                test_result_record FAIL "rmi with a running container: rc=$DIMG_RC, expected a refusal and the image kept"
            fi
            dimg_run docker rmi -f "$tag"
            log_info "rmi -f with a running container: rc=$DIMG_RC (informational, the daemon version decides)"
            dimg_run docker rm -f "$rname"
        else
            test_result_record FAIL "cannot start a running container from $tag: rc=$DIMG_RC"
        fi
    else
        test_result_record SKIP "source image has no sleep command, the running-container refusal is not run"
    fi
    dimg_run docker rmi -f "$tag"
    dimg_run docker load -i "$tarf"
    if [ "$(dimg_id_of "$tag")" != "$id" ]; then
        dimg_abort "cannot restore $tag at ID $id after the container cases"
    fi

    # two tags: by ID refused, by tag untag only.
    tag2="$DIMG_PREFIX/img:$DIMG_RUN_ID-a-second"
    dimg_run docker tag "$tag" "$tag2"
    dimg_run docker rmi "$id"
    if [ "$DIMG_RC" -ne 0 ] && dimg_listed "$tag" && dimg_listed "$tag2"; then
        test_result_record PASS "rmi by ID of an image with two tags is refused, both tags remain"
    else
        test_result_record FAIL "rmi by ID with two tags: rc=$DIMG_RC, expected a refusal and both tags kept"
    fi
    dimg_run docker rmi "$tag2"
    if [ "$DIMG_RC" -eq 0 ] && dimg_absent "$tag2" && dimg_listed "$tag" && [ "$(dimg_id_of "$tag")" = "$id" ]; then
        test_result_record PASS "rmi of one of two tags only untags it, the other tag keeps ID $id"
    else
        test_result_record FAIL "rmi of one of two tags: rc=$DIMG_RC, expected only that tag removed"
    fi

    # load of bad input.
    dimg_all_ids "$DIMG_WORK/ids.base" || test_result_record FAIL "docker images -q failed, the image-ID baseline before the bad-input loads was not taken"
    garbage="$DIMG_WORK/garbage.tar"
    head -c 8192 /dev/urandom >"$garbage" 2>/dev/null || dd if=/dev/zero of="$garbage" bs=1024 count=8 2>/dev/null
    dimg_run docker load -i "$garbage"
    if [ "$DIMG_TIMED_OUT" -eq 0 ] && [ "$DIMG_RC" -ne 0 ]; then
        test_result_record PASS "docker load of a random file fails (rc=$DIMG_RC)"
    else
        test_result_record FAIL "docker load of a random file: rc=$DIMG_RC timeout=$DIMG_TIMED_OUT, expected a non-zero exit"
    fi
    ids_unchanged "$DIMG_WORK/ids.base" "after loading a random file"
    : >"$DIMG_WORK/empty.tar"
    dimg_run docker load -i "$DIMG_WORK/empty.tar"
    if [ "$DIMG_TIMED_OUT" -eq 0 ] && [ "$DIMG_RC" -ne 0 ]; then
        test_result_record PASS "docker load of an empty file fails (rc=$DIMG_RC)"
    else
        test_result_record FAIL "docker load of an empty file: rc=$DIMG_RC timeout=$DIMG_TIMED_OUT, expected a non-zero exit"
    fi
    ids_unchanged "$DIMG_WORK/ids.base" "after loading an empty file"
    dimg_run docker load -i "$DIMG_WORK/does-not-exist.tar"
    if [ "$DIMG_RC" -ne 0 ] && dimg_out_has 'no such file|not found|cannot|open'; then
        test_result_record PASS "docker load of a missing file fails and names the problem (rc=$DIMG_RC)"
    else
        test_result_record FAIL "docker load of a missing file: rc=$DIMG_RC, expected a failure naming the file"
    fi

    # truncated archive of a removed image must not bring it back.
    if [ "$tsize" -ge 65536 ]; then
        half="$DIMG_WORK/half.tar"
        head -c $((tsize / 2)) "$tarf" >"$half"
        dimg_run docker rmi "$tag"
        dimg_all_ids "$DIMG_WORK/ids.base" || test_result_record FAIL "docker images -q failed, the image-ID baseline before the truncated load was not taken"
        dimg_run docker load -i "$half"
        if [ "$DIMG_RC" -ne 0 ] && dimg_absent "$tag"; then
            test_result_record PASS "a half-size archive is rejected (rc=$DIMG_RC) and $tag does not reappear"
        else
            test_result_record FAIL "half-size archive: load rc=$DIMG_RC, $tag listed=$(dimg_listed_word "$tag"), expected a rejection"
        fi
        ids_unchanged "$DIMG_WORK/ids.base" "after loading a truncated archive"
        dimg_run docker load -i "$tarf"
    else
        test_result_record SKIP "archive is only $tsize bytes, a truncation at half size is not decisive"
    fi

    # save error paths.
    dimg_run docker save -o "$DIMG_WORK/missing.tar" "$DIMG_PREFIX/none:$DIMG_RUN_ID"
    if [ "$DIMG_RC" -ne 0 ]; then
        test_result_record PASS "docker save of a missing image fails (rc=$DIMG_RC), archive size $(wc -c <"$DIMG_WORK/missing.tar" 2>/dev/null || echo absent)"
    else
        test_result_record FAIL "docker save of a missing image returned rc 0"
    fi
    dimg_run docker save -o "/proc/dil-$DIMG_RUN_ID.tar" "$tag"
    if [ "$DIMG_RC" -ne 0 ] && [ "$DIMG_TIMED_OUT" -eq 0 ]; then
        test_result_record PASS "docker save to an unwritable path fails cleanly (rc=$DIMG_RC)"
    else
        test_result_record FAIL "docker save to an unwritable path: rc=$DIMG_RC timeout=$DIMG_TIMED_OUT"
    fi
    if [ "$(dimg_id_of "$tag")" = "$id" ]; then
        test_result_record PASS "$tag is intact after the failed saves and loads"
    else
        test_result_record FAIL "$tag changed during the error cases: ID '$(dimg_id_of "$tag")', expected $id"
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
