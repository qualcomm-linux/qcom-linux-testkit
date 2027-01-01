#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
TESTNAME="Docker_Image_Save_Load_Integrity"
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


SUITE_DESC="save/load integrity: archive layout, repeat saves, save by ID, pipe, multi-tag, round trip and file payload"

suite_usage() { :; }
suite_opt() { return 1; }

reload_check() {
    # reload_check <tar> <tag> <id> <what>: load and compare the ID.
    dimg_run docker load -i "$1"
    if [ "$DIMG_RC" -eq 0 ] && dimg_out_has '^Loaded image' && [ "$(dimg_id_of "$2")" = "$3" ]; then
        test_result_record PASS "$4: docker load restored $2 with ID $3"
    else
        test_result_record FAIL "$4: docker load rc=$DIMG_RC, $2 has ID '$(dimg_id_of "$2")', expected $3"
    fi
}

suite_main() {
    dimg_make_scratch a || dimg_abort "cannot create scratch image from $DIMG_SRC"
    tag=$DIMG_NEW_TAG
    id=$DIMG_NEW_ID
    hex=${id#sha256:}

    # 1: archive layout and config name.
    t1="$DIMG_WORK/save1.tar"
    dimg_run docker save -o "$t1" "$tag"
    [ "$DIMG_RC" -eq 0 ] || dimg_abort "docker save failed with rc=$DIMG_RC"
    if dimg_manifest_check "$t1" "$tag"; then
        test_result_record PASS "save by tag: manifest.json, RepoTags, config and $DIMG_LAYER_COUNT layer(s) are consistent"
    else
        test_result_record FAIL "save by tag: archive layout is inconsistent, see above"
    fi
    cp "$DIMG_LAYERS_FILE" "$DIMG_WORK/layers.first"
    cfg=$(tar -xOf "$t1" manifest.json 2>/dev/null | tr -d '\n\r\t ' | sed -n 's/.*"Config":"\([^"]*\)".*/\1/p')
    if dimg_archive_id_check "$t1" "$hex" "$cfg"; then
        test_result_record PASS "archive identifies the image: $DIMG_ID_EVIDENCE"
    else
        test_result_record FAIL "archive does not identify image ID $hex: $DIMG_ID_EVIDENCE"
    fi

    # 2: a second save names the same layers and config.
    t2="$DIMG_WORK/save2.tar"
    dimg_run docker save -o "$t2" "$tag"
    if [ "$DIMG_RC" -eq 0 ] && dimg_manifest_check "$t2" "$tag" && cmp -s "$DIMG_LAYERS_FILE" "$DIMG_WORK/layers.first"; then
        test_result_record PASS "a second save lists the same layers"
    else
        test_result_record FAIL "second save: rc=$DIMG_RC or layer list differs from the first save"
    fi

    # 3: save by ID, remove, load.
    t3="$DIMG_WORK/byid.tar"
    dimg_run docker save -o "$t3" "$id"
    save_rc=$DIMG_RC
    if [ "$save_rc" -ne 0 ] || [ ! -s "$t3" ]; then
        test_result_record FAIL "docker save by image ID $id failed: rc=$save_rc"
    else
        dimg_run docker rmi "$tag"
        dimg_run docker load -i "$t3"
        if [ "$DIMG_RC" -eq 0 ] && dimg_out_has '^Loaded image' && [ "$(dimg_id_of "$id")" = "$id" ]; then
            test_result_record PASS "archive saved by ID reloads the same image ID $id"
        else
            test_result_record FAIL "archive saved by ID: load rc=$DIMG_RC, image ID $id not present afterwards"
        fi
        dimg_run docker tag "$id" "$tag"
        if ! dimg_listed "$tag"; then
            dimg_abort "cannot restore tag $tag on $id"
        fi
    fi

    # 4: pipe save | load while the image exists.
    dimg_run sh -c "docker save \"\$1\" | docker load" sh "$tag"
    if [ "$DIMG_RC" -eq 0 ] && dimg_out_has '^Loaded image' && [ "$(dimg_id_of "$tag")" = "$id" ]; then
        test_result_record PASS "docker save | docker load through a pipe keeps $tag at ID $id"
    else
        test_result_record FAIL "docker save | docker load: rc=$DIMG_RC, ID of $tag is '$(dimg_id_of "$tag")', expected $id"
    fi

    # 5: one archive with two tags restores both tags.
    tag2="$DIMG_PREFIX/img:$DIMG_RUN_ID-a-second"
    dimg_run docker tag "$tag" "$tag2"
    t5="$DIMG_WORK/multi.tar"
    dimg_run docker save -o "$t5" "$tag" "$tag2"
    save_rc=$DIMG_RC
    mf=$(tar -xOf "$t5" manifest.json 2>/dev/null | tr -d '\n\r\t ')
    case "$mf" in
        *"\"$tag\""*"\"$tag2\""*|*"\"$tag2\""*"\"$tag\""*) tags_ok=0 ;;
        *) tags_ok=1 ;;
    esac
    if [ "$save_rc" -eq 0 ] && [ "$tags_ok" -eq 0 ]; then
        test_result_record PASS "a two-tag save lists both tags in RepoTags"
        dimg_run docker rmi "$tag" "$tag2"
        dimg_run docker load -i "$t5"
        if dimg_listed "$tag" && dimg_listed "$tag2" && [ "$(dimg_id_of "$tag")" = "$id" ] && [ "$(dimg_id_of "$tag2")" = "$id" ]; then
            test_result_record PASS "loading the two-tag archive restored both tags at ID $id"
        else
            test_result_record FAIL "two-tag archive: load rc=$DIMG_RC, tags restored: a-$(dimg_listed_word "$tag") b-$(dimg_listed_word "$tag2")"
        fi
    else
        log_info "manifest: $(printf '%s' "$mf" | cut -c1-300)"
        test_result_record FAIL "two-tag save: rc=$save_rc, RepoTags lacks $tag or $tag2"
    fi
    dimg_run docker rmi "$tag2"

    # 6: round trip, load then save again gives the same layers.
    dimg_run docker rmi "$tag"
    reload_check "$t1" "$tag" "$id" "round trip"
    t6="$DIMG_WORK/again.tar"
    dimg_run docker save -o "$t6" "$tag"
    if [ "$DIMG_RC" -eq 0 ] && dimg_manifest_check "$t6" "$tag" && cmp -s "$DIMG_LAYERS_FILE" "$DIMG_WORK/layers.first"; then
        test_result_record PASS "save after load lists the same layers as the first save"
    else
        test_result_record FAIL "save after load: rc=$DIMG_RC or its layers differ from the first save"
    fi

    # 7: file payload survives save, rmi and load.
    mtag="$DIMG_PREFIX/img:$DIMG_RUN_ID-marker"
    mark="dil-marker-$DIMG_RUN_ID"
    if dimg_have_cmd "$DIMG_SRC" sh -c 'echo x > /dil-probe && cat /dil-probe'; then
        dimg_run docker run --name "dil-$DIMG_RUN_ID-m" --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$DIMG_SRC" sh -c "echo $mark > /dil-marker"
        mk_rc=$DIMG_RC
        dimg_run docker commit -c "LABEL $DIMG_LABEL_KEY=$DIMG_RUN_ID" "dil-$DIMG_RUN_ID-m" "$mtag"
        if [ "$mk_rc" -eq 0 ] && [ "$DIMG_RC" -eq 0 ]; then
            mid=$(dimg_id_of "$mtag")
            t7="$DIMG_WORK/marker.tar"
            dimg_run docker save -o "$t7" "$mtag"
            dimg_run docker rmi "$mtag"
            dimg_run docker rm -f "dil-$DIMG_RUN_ID-m"
            dimg_run docker rmi "$mtag"
            dimg_run docker load -i "$t7"
            dimg_run docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$mtag" cat /dil-marker
            got=$(head -n 1 "$DIMG_OUT" | tr -d '\r')
            if [ "$got" = "$mark" ] && [ "$(dimg_id_of "$mtag")" = "$mid" ]; then
                test_result_record PASS "file written into a new layer reads back '$mark' after save, rmi and load, ID $mid unchanged"
            else
                test_result_record FAIL "file payload after reload: got '$got', expected '$mark'; ID '$(dimg_id_of "$mtag")' vs $mid"
            fi
        else
            test_result_record FAIL "cannot build the marker image: run rc=$mk_rc, commit rc=$DIMG_RC"
        fi
    else
        test_result_record SKIP "source image $DIMG_SRC has no sh and cat, the payload round trip is not run"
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
