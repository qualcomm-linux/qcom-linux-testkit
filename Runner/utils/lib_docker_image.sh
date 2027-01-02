#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers of the Docker_Image_Lifecycle_* suites.
#
# Every suite works on scratch images it creates itself: a container is created
# from a local source image and committed as dil-test/img:<run>-<name> with the
# label dil.run=<run>. The scratch image has an image ID of its own and one tag,
# so save, rmi and load never touch an image the board needs, and rmi of a
# single-tag image used by a container is refused by the daemon as documented.
# Everything labelled with the run id is removed on exit.
#
# Requires functestlib.sh to be sourced first.
# shellcheck disable=SC2034 # globals are read by the suites that source this file

# Poll commands every 20 ms so that the timings of the KPI suite are not
# rounded to whole seconds; the deadline counts polls and stays in seconds.
BOUNDED_TIMEOUT_POLL_INTERVAL=${BOUNDED_TIMEOUT_POLL_INTERVAL:-0.02}
DIMG_PREFIX="dil-test"
DIMG_LABEL_KEY="dil.run"
DIMG_TIMEOUT=120
DIMG_OPT_IMAGE=""
DIMG_OPT_TAR=""
DIMG_OPT_WORK_DIR=""
DIMG_RUN_ID=""
DIMG_WORK=""
DIMG_SRC=""
DIMG_SRC_ID=""
DIMG_RUN_ARGS=""
DIMG_LOADED_SRC=""
DIMG_CMD_N=0
DIMG_OUT_TAG=""
DIMG_OUT=""
DIMG_RC=0
DIMG_MS=0
DIMG_TIMED_OUT=0
DIMG_NEW_TAG=""
DIMG_NEW_ID=""
DIMG_BG_PIDS=""
DIMG_LAYERS_FILE=""
DIMG_LAYER_COUNT=0
DIMG_DMESG_LINES=0
DIMG_FAULT_MODULES='overlay|ext4|f2fs|erofs|squashfs|dockerd|containerd|runc|veth'

# dimg_set_option <image|tar|workdir|timeout> <value>
# Set a common option of the suites.
dimg_set_option() {
    case "$1" in
        image) DIMG_OPT_IMAGE=$2 ;;
        tar) DIMG_OPT_TAR=$2 ;;
        workdir) DIMG_OPT_WORK_DIR=$2 ;;
        timeout) DIMG_TIMEOUT=$2 ;;
    esac
}

# dimg_set_out_tag <tag>
# Give a worker subshell its own command-output file names.
dimg_set_out_tag() {
    DIMG_OUT_TAG=$1
}

# dimg_tail_out [lines]
# Print the last lines of the last command output, prefixed, bounded.
dimg_tail_out() {
    [ -s "$DIMG_OUT" ] || return 0
    dto_n=$(wc -l <"$DIMG_OUT" 2>/dev/null | tr -d ' ')
    [ -n "$dto_n" ] || dto_n=0
    if [ "$dto_n" -gt "${1:-12}" ]; then
        log_info "  | ... output truncated, $dto_n lines, last ${1:-12} shown"
    fi
    tail -n "${1:-12}" "$DIMG_OUT" | tr -d '\r' | cut -c1-200 | while IFS= read -r dto_line; do
        log_info "  | $dto_line"
    done
}

# dimg_run <command> [args...]
# Run a command with the per-command deadline, capture stdout and stderr into
# $DIMG_OUT and print the command, status, duration and output tail. Sets
# DIMG_RC, DIMG_MS and DIMG_TIMED_OUT. Always returns 0, callers test DIMG_RC.
dimg_run() {
    DIMG_CMD_N=$((DIMG_CMD_N + 1))
    DIMG_OUT="$DIMG_WORK/cmd.${DIMG_OUT_TAG}${DIMG_CMD_N}.out"
    log_info "RUN: $* (deadline ${DIMG_TIMEOUT}s)"
    dr_t0=$(get_monotonic_ms)
    run_with_bounded_timeout "$DIMG_TIMEOUT" "$@" >"$DIMG_OUT" 2>&1
    DIMG_RC=$?
    DIMG_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
    DIMG_MS=$(($(get_monotonic_ms) - dr_t0))
    dr_note=""
    if [ "$DIMG_TIMED_OUT" -eq 1 ]; then
        dr_note=" TIMED OUT after ${DIMG_TIMEOUT}s"
    fi
    log_info "CMD: $* -> rc=$DIMG_RC in ${DIMG_MS} ms${dr_note}"
    dimg_tail_out 12
    return 0
}

# dimg_out_last
# Print the last non-empty line of the last command output (200 chars), the
# line that a FAIL or SKIP of that command quotes; "no output" when empty.
dimg_out_last() {
    dol_l=$(grep -v '^[[:space:]]*$' "$DIMG_OUT" 2>/dev/null | tail -n 1 | tr -d '\r' | cut -c1-200)
    printf '%s\n' "${dol_l:-no output}"
}

# dimg_out_has <ere>
# Succeed when the last command output matches the case-insensitive pattern.
dimg_out_has() {
    grep -Eiq "$1" "$DIMG_OUT" 2>/dev/null
}

# dimg_verdict <rc> <pass message> <fail message>
# Record PASS for rc 0, FAIL otherwise. Returns rc.
dimg_verdict() {
    if [ "$1" -eq 0 ]; then
        test_result_record PASS "$2"
        return 0
    fi
    test_result_record FAIL "$3"
    return 1
}

# dimg_abort <message>
# Record a FAIL that makes later steps meaningless and finish the suite.
dimg_abort() {
    test_result_record FAIL "$1"
    dimg_end
    test_result_finish
}

# dimg_id_of <ref>
# Print the full image ID (sha256:...) of a local image. Return 0 when found,
# 1 when the daemon answered that no such image exists and 2 when the inspect
# itself failed or timed out (daemon not answering): never "absent". On 2 the
# first error lines (or the timeout) are logged to stderr, as callers capture
# stdout.
dimg_id_of() {
    dio_f=$(mktemp "$DIMG_WORK/id.XXXXXX") || return 2
    if ! run_with_bounded_timeout 30 docker image inspect --format '{{.Id}}' "$1" >"$dio_f" 2>"$dio_f.err"; then
        dio_rc=2
        if [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" -eq 0 ] && grep -Eiq 'no such image' "$dio_f.err"; then
            dio_rc=1
        else
            dimg_log_inspect_error "$1" "$dio_f.err"
        fi
        rm -f "$dio_f" "$dio_f.err"
        return "$dio_rc"
    fi
    dio_id=$(grep -E '^(sha256:)?[0-9a-f]{64}$' "$dio_f" | head -n 1 | tr -d '\r')
    if [ -z "$dio_id" ]; then
        log_warn "docker image inspect $1 exited 0 but printed no image ID: '$(head -n 1 "$dio_f" | tr -d '\r')'" >&2
        rm -f "$dio_f" "$dio_f.err"
        return 2
    fi
    rm -f "$dio_f" "$dio_f.err"
    printf '%s\n' "$dio_id"
}

# dimg_log_inspect_error <ref> <stderr-file>
# Log the first lines of a failed docker image inspect to stderr.
dimg_log_inspect_error() {
    if [ -s "$2" ]; then
        head -n 5 "$2" | while IFS= read -r dle_l; do
            log_warn "docker image inspect $1: $dle_l"
        done >&2
    else
        log_warn "docker image inspect $1 failed with no error output" >&2
    fi
}

# dimg_id_absent <ref>
# Succeed only when the daemon answered that the image does not exist.
dimg_id_absent() {
    dimg_id_of "$1" >/dev/null
    [ "$?" -eq 1 ]
}

# dimg_short_id <full id>
# Print the 12 hex digits `docker images` shows.
dimg_short_id() {
    dsi_hex=${1#sha256:}
    printf '%s\n' "$dsi_hex" | cut -c1-12
}

# dimg_refs_file <out-file> [docker images args...]
# Write "repo:tag id12" per line of `docker images --format`. Returns 1 when
# the command fails.
dimg_refs_file() {
    drf_out=$1
    shift
    run_with_bounded_timeout 60 docker images --format '{{.Repository}}:{{.Tag}} {{.ID}}' "$@" >"$drf_out" 2>/dev/null || return 1
    tr -d '\r' <"$drf_out" >"$drf_out.tmp" && mv "$drf_out.tmp" "$drf_out"
}

# dimg_listed <ref>
# Return 0 when `docker images` lists the repo:tag, 1 when it does not and 2
# when the query itself failed (daemon not answering): never "absent".
dimg_listed() {
    dl_f=$(mktemp "$DIMG_WORK/list.XXXXXX") || return 2
    if ! dimg_refs_file "$dl_f"; then
        rm -f "$dl_f"
        return 2
    fi
    awk -v r="$1" '$1 == r { found = 1 } END { exit !found }' "$dl_f"
    dl_rc=$?
    rm -f "$dl_f"
    return "$dl_rc"
}

# dimg_listed_word <ref>
# Print yes, no or query-failed for the dimg_listed result, for diagnostics.
dimg_listed_word() {
    dimg_listed "$1"
    case $? in
        0) echo yes ;;
        1) echo no ;;
        *) echo query-failed ;;
    esac
}

# dimg_absent <ref>
# Succeed only when `docker images` answered and does not list the repo:tag.
dimg_absent() {
    dimg_listed "$1"
    da_rc=$?
    [ "$da_rc" -eq 1 ]
}

# dimg_all_ids <out-file>
# Write the sorted unique full image IDs the daemon holds.
dimg_all_ids() {
    run_with_bounded_timeout 60 docker images -q --no-trunc >"$1.raw" 2>/dev/null || return 1
    tr -d '\r' <"$1.raw" | sort -u >"$1"
    rm -f "$1.raw"
}

# dimg_manifest_check <tar> <repo:tag>
# Check a docker save archive: manifest.json present, the tag in RepoTags, a
# config file and at least one layer that the archive really contains. Writes
# the layer list to $DIMG_LAYERS_FILE and the count to DIMG_LAYER_COUNT.
dimg_manifest_check() {
    dmc_tar=$1
    dmc_tag=$2
    DIMG_LAYERS_FILE="$DIMG_WORK/layers.$$.${DIMG_OUT_TAG}$(basename "$dmc_tar").txt"
    DIMG_LAYER_COUNT=0
    dmc_list="$DIMG_WORK/tar.${DIMG_OUT_TAG}$(basename "$dmc_tar").list"
    if ! tar -tf "$dmc_tar" >"$dmc_list" 2>"$dmc_list.err"; then
        log_fail "tar cannot list $dmc_tar: $(head -n 2 "$dmc_list.err" | tr '\n' ' ')"
        return 1
    fi
    if ! grep -Eq '^(\./)?manifest\.json$' "$dmc_list"; then
        log_fail "$dmc_tar has no manifest.json, $(wc -l <"$dmc_list" | tr -d ' ') entries, first: $(head -n 5 "$dmc_list" | tr '\n' ' ')"
        return 1
    fi
    dmc_mf="$dmc_list.manifest"
    if ! tar -xOf "$dmc_tar" manifest.json >"$dmc_mf" 2>/dev/null || [ ! -s "$dmc_mf" ]; then
        log_fail "manifest.json of $dmc_tar cannot be extracted"
        return 1
    fi
    dmc_flat=$(tr -d '\n\r\t ' <"$dmc_mf")
    log_info "manifest.json: $(printf '%s' "$dmc_flat" | cut -c1-300)"
    if [ -n "$dmc_tag" ]; then
        case "$dmc_flat" in
            *"\"$dmc_tag\""*) ;;
            *)
                log_fail "RepoTags of $dmc_tar does not list $dmc_tag"
                return 1
                ;;
        esac
    fi
    dmc_cfg=$(printf '%s' "$dmc_flat" | sed -n 's/.*"Config":"\([^"]*\)".*/\1/p')
    if [ -z "$dmc_cfg" ] || ! grep -Fxq "$dmc_cfg" "$dmc_list"; then
        log_fail "config '$dmc_cfg' named by manifest.json is not in $dmc_tar"
        return 1
    fi
    printf '%s' "$dmc_flat" | sed -n 's/.*"Layers":\[\([^]]*\)\].*/\1/p' | tr ',' '\n' | tr -d '"' >"$DIMG_LAYERS_FILE"
    DIMG_LAYER_COUNT=$(grep -c . "$DIMG_LAYERS_FILE" 2>/dev/null)
    if [ -z "$DIMG_LAYER_COUNT" ] || [ "$DIMG_LAYER_COUNT" -lt 1 ]; then
        log_fail "manifest.json of $dmc_tar lists no layer"
        return 1
    fi
    while IFS= read -r dmc_layer; do
        if ! grep -Fxq "$dmc_layer" "$dmc_list"; then
            log_fail "layer $dmc_layer named by manifest.json is not in $dmc_tar"
            return 1
        fi
    done <"$DIMG_LAYERS_FILE"
    log_info "archive $dmc_tar: config=$dmc_cfg layers=$DIMG_LAYER_COUNT"
    return 0
}

# dimg_blob_hash_check <file> <hex> <what>
# Check that a content-addressed blob hashes to its name. Returns 0 when it
# matches, 1 when it differs, 2 when no sha256sum is available (logged).
dimg_blob_hash_check() {
    if ! command -v sha256sum >/dev/null 2>&1; then
        log_info "sha256sum not found, content hash of $3 not checked"
        return 2
    fi
    dbh_sum=$(sha256sum <"$1" | cut -d' ' -f1)
    if [ "$dbh_sum" != "$2" ]; then
        log_fail "$3 hashes to sha256:$dbh_sum, its name says sha256:$2"
        return 1
    fi
    log_info "$3 hashes to its name sha256:$2"
    return 0
}

# dimg_archive_id_check <tar> <image-id-hex> <config-entry>
# Prove that a docker save archive identifies the image ID. A store keyed by
# the config digest (graphdriver) names the config <hex>.json or
# blobs/sha256/<hex>. The containerd image store uses the digest of the image
# manifest or index as the image ID (moby daemon/containerd/image.go:
# image.ID(img.Target.Digest)), so the archive must then carry
# blobs/sha256/<hex>, hashing to <hex>, and that manifest, or a manifest the
# index lists, must name the config blob. Sets DIMG_ID_EVIDENCE.
dimg_archive_id_check() {
    dai_tar=$1
    dai_hex=$2
    dai_cfg=$3
    DIMG_ID_EVIDENCE=""
    case "$dai_cfg" in
        "$dai_hex.json"|"blobs/sha256/$dai_hex")
            DIMG_ID_EVIDENCE="config entry $dai_cfg is named by the image ID $dai_hex"
            return 0
            ;;
    esac
    dai_cfg_hex=${dai_cfg##*/}
    dai_cfg_hex=${dai_cfg_hex%.json}
    case "$dai_cfg_hex" in
        ""|*[!0-9a-f]*)
            DIMG_ID_EVIDENCE="config entry '$dai_cfg' of manifest.json is not a sha256 digest name"
            return 1
            ;;
    esac
    if [ "${#dai_cfg_hex}" -ne 64 ]; then
        DIMG_ID_EVIDENCE="config entry '$dai_cfg' of manifest.json is not a sha256 digest name"
        return 1
    fi
    log_info "config entry $dai_cfg is not the image ID $dai_hex, checking for a manifest or index blob with that digest (containerd image store)"
    dai_blob="$DIMG_WORK/idblob.${DIMG_OUT_TAG}$$"
    if ! tar -xOf "$dai_tar" "blobs/sha256/$dai_hex" >"$dai_blob" 2>/dev/null || [ ! -s "$dai_blob" ]; then
        DIMG_ID_EVIDENCE="config entry '$dai_cfg' is not the image ID $dai_hex and the archive has no blobs/sha256/$dai_hex manifest or index"
        return 1
    fi
    dimg_blob_hash_check "$dai_blob" "$dai_hex" "blobs/sha256/$dai_hex"
    dai_rc=$?
    if [ "$dai_rc" -eq 1 ]; then
        DIMG_ID_EVIDENCE="blobs/sha256/$dai_hex does not hash to the image ID"
        return 1
    fi
    dai_cfg_blob="$dai_blob.cfg"
    if tar -xOf "$dai_tar" "$dai_cfg" >"$dai_cfg_blob" 2>/dev/null && [ -s "$dai_cfg_blob" ]; then
        dimg_blob_hash_check "$dai_cfg_blob" "$dai_cfg_hex" "config $dai_cfg"
        dai_rc=$?
        if [ "$dai_rc" -eq 1 ]; then
            DIMG_ID_EVIDENCE="config $dai_cfg does not hash to its name"
            return 1
        fi
    fi
    dai_flat=$(tr -d '\n\r\t ' <"$dai_blob")
    log_info "blobs/sha256/$dai_hex: $(printf '%s' "$dai_flat" | cut -c1-300)"
    case "$dai_flat" in
        *'"config":{'*"\"sha256:$dai_cfg_hex\""*)
            DIMG_ID_EVIDENCE="image ID $dai_hex is the manifest digest and that manifest names config sha256:$dai_cfg_hex"
            return 0
            ;;
    esac
    case "$dai_flat" in
        *'"manifests":['*) ;;
        *)
            DIMG_ID_EVIDENCE="blobs/sha256/$dai_hex is neither a manifest naming config sha256:$dai_cfg_hex nor an index"
            return 1
            ;;
    esac
    for dai_child in $(printf '%s' "$dai_flat" | grep -o '"digest":"sha256:[0-9a-f]*"' | sed 's/.*sha256://; s/"$//'); do
        if tar -xOf "$dai_tar" "blobs/sha256/$dai_child" 2>/dev/null | tr -d '\n\r\t ' | grep -q "\"config\":{.*\"sha256:$dai_cfg_hex\""; then
            DIMG_ID_EVIDENCE="image ID $dai_hex is the index digest, its manifest sha256:$dai_child names config sha256:$dai_cfg_hex"
            return 0
        fi
    done
    DIMG_ID_EVIDENCE="index blobs/sha256/$dai_hex lists no manifest in the archive that names config sha256:$dai_cfg_hex"
    return 1
}

# dimg_probe_run <ref>
# Find how to start a container of <ref> that exits 0 and set DIMG_RUN_ARGS.
dimg_probe_run() {
    for dpr_cand in "" "true" "/bin/true" "sh -c true"; do
        # shellcheck disable=SC2086
        dimg_run docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$1" $dpr_cand
        if [ "$DIMG_RC" -eq 0 ]; then
            DIMG_RUN_ARGS=$dpr_cand
            log_info "Container command for $1: '${DIMG_RUN_ARGS:-<image default>}'"
            return 0
        fi
    done
    return 1
}

# dimg_have_cmd <ref> <command...>
# Succeed when `docker run --rm <ref> <command...>` exits 0.
dimg_have_cmd() {
    dhc_ref=$1
    shift
    dimg_run docker run --rm --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$dhc_ref" "$@"
    [ "$DIMG_RC" -eq 0 ]
}

# dimg_init_run
# Create the run id and the work directory for archives and command output:
# a new dil-work.* directory under --work-dir, default the invocation CWD.
# Return 1 with the reason logged when it cannot be created.
dimg_init_run() {
    DIMG_RUN_ID="$$-$(get_monotonic_ms)"
    dir_base=${DIMG_OPT_WORK_DIR:-$PWD}
    if [ ! -d "$dir_base" ] && ! mkdir -p "$dir_base" 2>/dev/null; then
        log_error "work directory base $dir_base does not exist and cannot be created, pass --work-dir DIR"
        return 1
    fi
    if [ ! -w "$dir_base" ]; then
        log_error "work directory base $dir_base is not writable, pass --work-dir DIR"
        return 1
    fi
    if ! DIMG_WORK=$(mktemp -d "$dir_base/dil-work.XXXXXX"); then
        DIMG_WORK=""
        log_error "cannot create a work directory under $dir_base, pass --work-dir DIR"
        return 1
    fi
    log_info "Run id $DIMG_RUN_ID, work directory $DIMG_WORK, per-command deadline ${DIMG_TIMEOUT}s"
}

# dimg_store_dirs <out-file>
# Write the directories that hold the image store, one per line: the docker
# root (DockerRootDir, else /var/lib/docker) and, when the daemon uses the
# containerd image store (driver overlayfs or cfs, or a DriverStatus naming an
# io.containerd.snapshotter), the containerd root ('root' of containerd
# config dump, else /var/lib/containerd) and, for the cfs driver, the cfs
# snapshotter and ocicfs roots. Return 1 when none exists, or when the
# containerd store is in use but its root cannot be found: the docker root
# alone does not hold the layers then.
dimg_store_dirs() {
    dsd_out=$1
    : >"$dsd_out"
    dsd_root=""
    dsd_rc=0
    if run_with_bounded_timeout 30 docker info --format '{{.DockerRootDir}}' >"$dsd_out.r" 2>/dev/null; then
        dsd_root=$(head -n 1 "$dsd_out.r" | tr -d '\r')
    fi
    [ -n "$dsd_root" ] && [ -d "$dsd_root" ] || dsd_root=/var/lib/docker
    if [ -d "$dsd_root" ]; then
        printf '%s\n' "$dsd_root" >>"$dsd_out"
    fi
    dsd_drv=""
    if run_with_bounded_timeout 30 docker info --format '{{.Driver}} {{json .DriverStatus}}' >"$dsd_out.d" 2>/dev/null; then
        dsd_drv=$(head -n 1 "$dsd_out.d" | tr -d '\r')
    fi
    case "$dsd_drv" in
        overlayfs|overlayfs\ *|cfs|cfs\ *|*io.containerd.snapshotter*)
            dsd_croot=""
            if command -v containerd >/dev/null 2>&1 &&
               run_with_bounded_timeout 30 containerd config dump >"$dsd_out.c" 2>/dev/null; then
                # containerd 2.x writes root = '...', 1.x root = "..."
                dsd_croot=$(awk -F"[\"']" '/^root[ \t]*=/ { print $2; exit }' "$dsd_out.c")
            fi
            [ -n "$dsd_croot" ] && [ -d "$dsd_croot" ] || dsd_croot=/var/lib/containerd
            if [ ! -d "$dsd_croot" ]; then
                log_warn "docker uses the containerd image store but no containerd root was found (config dump root or /var/lib/containerd), the docker root alone does not hold the layers"
                dsd_rc=1
            elif [ "$dsd_croot" != "$dsd_root" ]; then
                printf '%s\n' "$dsd_croot" >>"$dsd_out"
            fi
            case "$dsd_drv" in
                cfs|cfs\ *)
                    for dsd_c in /var/lib/containerd-cfs-grpc /var/lib/ocicfs; do
                        if [ -d "$dsd_c" ]; then
                            printf '%s\n' "$dsd_c" >>"$dsd_out"
                        fi
                    done
                    ;;
            esac
            ;;
    esac
    log_info "image store: driver '${dsd_drv:-unknown}', directories: $(tr '\n' ' ' <"$dsd_out")"
    rm -f "$dsd_out.r" "$dsd_out.d" "$dsd_out.c"
    [ -s "$dsd_out" ] || dsd_rc=1
    return "$dsd_rc"
}

# dimg_store_kb <dirs-file> <out-file>
# Write "<total kB> <dir>=<kB> ..." for the directories of <dirs-file>, each
# measured with a bounded du -skx. Return 1, with the unreadable directories
# in <out-file>, when any size cannot be read.
dimg_store_kb() {
    dsk_total=0
    dsk_parts=""
    dsk_rc=0
    while IFS= read -r dsk_d; do
        [ -n "$dsk_d" ] || continue
        dsk_v=""
        if run_with_bounded_timeout 60 du -skx "$dsk_d" >"$2.du" 2>/dev/null; then
            dsk_v=$(awk 'NR == 1 { print $1 }' "$2.du")
        fi
        case "$dsk_v" in
            ''|*[!0-9]*)
                dsk_parts="$dsk_parts $dsk_d=unreadable"
                dsk_rc=1
                ;;
            *)
                dsk_total=$((dsk_total + dsk_v))
                dsk_parts="$dsk_parts $dsk_d=$dsk_v"
                ;;
        esac
    done <"$1"
    rm -f "$2.du"
    printf '%s%s\n' "$dsk_total" "$dsk_parts" >"$2"
    return "$dsk_rc"
}

# dimg_require_docker
# SKIP when the CLI or the daemon is missing, print versions and storage setup.
dimg_require_docker() {
    for drd_tool in tar awk grep sed sort tr cut head tail wc mktemp; do
        if ! command -v "$drd_tool" >/dev/null 2>&1; then
            test_result_finish FAIL "required utility '$drd_tool' is missing on the DUT"
        fi
    done
    if ! command -v docker >/dev/null 2>&1; then
        test_result_finish SKIP "docker CLI not found on the DUT, the image lifecycle cannot be exercised"
    fi
    dimg_run docker version --format 'client={{.Client.Version}} server={{.Server.Version}} os/arch={{.Server.Os}}/{{.Server.Arch}}'
    if [ "$DIMG_RC" -ne 0 ]; then
        test_result_finish SKIP "docker daemon is not reachable (docker version rc=$DIMG_RC): $(dimg_out_last)"
    fi
    dimg_run docker info --format 'storage={{.Driver}} root={{.DockerRootDir}} images={{.Images}} containers={{.Containers}}'
}

# dimg_dmesg_tail [lines]
# Print the last kernel log lines, prefixed, bounded.
dimg_dmesg_tail() {
    dmesg 2>/dev/null | tail -n "${1:-20}" | cut -c1-200 | while IFS= read -r ddt_line; do
        log_info "  dmesg| $ddt_line"
    done
}

# dimg_find_tool <name>
# Print the first regular executable <name> in the system binary directories
# (command -v may name a shell builtin instead of a file).
dimg_find_tool() {
    for dft_d in /bin /usr/bin /sbin /usr/sbin; do
        if [ -f "$dft_d/$1" ] && [ -x "$dft_d/$1" ]; then
            printf '%s\n' "$dft_d/$1"
            return 0
        fi
    done
    return 1
}

# dimg_lib_deps <binary>
# Print the absolute paths of the shared objects <binary> loads, the program
# interpreter included, with ldd or else the dynamic loader's --list. Prints
# nothing for a static binary or a system without a dynamic loader.
dimg_lib_deps() {
    if command -v ldd >/dev/null 2>&1; then
        ldd "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }'
        return 0
    fi
    for dld_ld in /lib/ld-linux*.so.* /lib64/ld-linux*.so.* /usr/lib/ld-linux*.so.* /usr/lib64/ld-linux*.so.* /lib/ld-musl-*.so.*; do
        [ -x "$dld_ld" ] || continue
        "$dld_ld" --list "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }'
        return 0
    done
    return 0
}

# dimg_root_add <root> <path>
# Copy the file <path> resolves to into <root> at the same path.
dimg_root_add() {
    dra_dst="$1$2"
    [ -e "$dra_dst" ] && return 0
    mkdir -p "$(dirname "$dra_dst")" && cp -L "$2" "$dra_dst"
}

# dimg_build_offline_source
# The image ships no container image and boards have no uplink, so build a
# source image offline: the board's own sh, true, cat and sleep with their
# shared libraries in a root tree, imported with docker import as
# dil-src/rootfs:<run> (CMD /bin/true). Sets DIMG_OPT_IMAGE and
# DIMG_LOADED_SRC so that dimg_cleanup removes it. FAIL when the tree cannot
# be built or docker import fails, SKIP only when the board has no sh.
dimg_build_offline_source() {
    dbo_root="$DIMG_WORK/srcroot"
    dbo_tar="$DIMG_WORK/src.tar"
    dbo_ref="dil-src/rootfs:$DIMG_RUN_ID"
    dbo_libs="$DIMG_WORK/src.libs"
    if ! dimg_find_tool sh >/dev/null; then
        test_result_finish SKIP "no image source: no runnable local image, no --image or --image-tar given and no sh in /bin /usr/bin /sbin /usr/sbin to build one offline"
    fi
    mkdir -p "$dbo_root/bin" "$dbo_root/tmp" || test_result_finish FAIL "cannot create the offline source tree $dbo_root"
    chmod 1777 "$dbo_root/tmp"
    : >"$dbo_libs"
    dbo_from=""
    for dbo_t in sh true cat sleep; do
        if ! dbo_p=$(dimg_find_tool "$dbo_t"); then
            log_info "offline source: no $dbo_t binary in /bin /usr/bin /sbin /usr/sbin"
            continue
        fi
        dbo_real=$(readlink -f "$dbo_p" 2>/dev/null) || dbo_real=""
        if [ -z "$dbo_real" ] || [ ! -f "$dbo_real" ]; then
            dbo_real=$dbo_p
        fi
        dimg_root_add "$dbo_root" "$dbo_real" || test_result_finish FAIL "cannot copy $dbo_real into the offline source tree"
        if [ "$dbo_real" != "/bin/$dbo_t" ]; then
            ln -sf "$dbo_real" "$dbo_root/bin/$dbo_t" || test_result_finish FAIL "cannot link /bin/$dbo_t to $dbo_real in the offline source tree"
        fi
        dbo_from="$dbo_from $dbo_t=$dbo_real"
        dimg_lib_deps "$dbo_real" >>"$dbo_libs"
    done
    if [ ! -e "$dbo_root/bin/true" ]; then
        printf '#!/bin/sh\nexit 0\n' >"$dbo_root/bin/true" && chmod 0755 "$dbo_root/bin/true"
        dbo_from="$dbo_from true=<sh script>"
    fi
    sort -u "$dbo_libs" >"$dbo_libs.u"
    dbo_nlib=0
    dbo_dirs=""
    while IFS= read -r dbo_l; do
        [ -n "$dbo_l" ] || continue
        dimg_root_add "$dbo_root" "$dbo_l" || test_result_finish FAIL "cannot copy the library $dbo_l into the offline source tree"
        dbo_nlib=$((dbo_nlib + 1))
        dbo_d=$(dirname "$dbo_l")
        case ":$dbo_dirs:" in
            *":$dbo_d:"*) ;;
            *) dbo_dirs="${dbo_dirs:+$dbo_dirs:}$dbo_d" ;;
        esac
    done <"$dbo_libs.u"
    if ! tar -C "$dbo_root" -cf "$dbo_tar" . 2>"$dbo_tar.err"; then
        log_fail "tar: $(head -n 2 "$dbo_tar.err" | tr '\n' ' ')"
        test_result_finish FAIL "cannot pack the offline source tree $dbo_root"
    fi
    dbo_bytes=$(wc -c <"$dbo_tar" | tr -d ' ')
    log_info "Offline source tree from$dbo_from, $dbo_nlib libraries, library path ${dbo_dirs:-none}, tar $dbo_bytes bytes:"
    tar -tf "$dbo_tar" 2>/dev/null | head -n 60 | while IFS= read -r dbo_e; do
        log_info "  $dbo_e"
    done
    if [ -n "$dbo_dirs" ]; then
        dimg_run docker import -c 'CMD ["/bin/true"]' -c "ENV LD_LIBRARY_PATH=$dbo_dirs" "$dbo_tar" "$dbo_ref"
    else
        dimg_run docker import -c 'CMD ["/bin/true"]' "$dbo_tar" "$dbo_ref"
    fi
    if [ "$DIMG_RC" -ne 0 ]; then
        dimg_dmesg_tail 20
        test_result_finish FAIL "docker import of the offline source tree ($dbo_bytes bytes) failed with rc=$DIMG_RC: $(dimg_out_last)"
    fi
    DIMG_LOADED_SRC=$dbo_ref
    DIMG_OPT_IMAGE=$dbo_ref
    log_info "Image source: $dbo_ref built offline from the board's own binaries ($dbo_nlib libraries, $dbo_bytes bytes)"
}

# dimg_select_source
# Choose the local image the scratch images are committed from: --image,
# the images of --image-tar (loaded when absent), the first runnable local
# image, else an image built offline from the board's own binaries (see
# dimg_build_offline_source). Sets DIMG_SRC, DIMG_SRC_ID, DIMG_RUN_ARGS.
dimg_select_source() {
    dss_before="$DIMG_WORK/ids.before"
    dss_before_ok=1
    if ! dimg_all_ids "$dss_before"; then
        dss_before_ok=0
        : >"$dss_before"
    fi
    if [ -n "$DIMG_OPT_TAR" ]; then
        if [ ! -s "$DIMG_OPT_TAR" ]; then
            test_result_finish SKIP "image source --image-tar $DIMG_OPT_TAR is missing or empty"
        fi
        dimg_run docker load -i "$DIMG_OPT_TAR"
        if [ "$DIMG_RC" -ne 0 ]; then
            test_result_finish FAIL "docker load -i $DIMG_OPT_TAR failed with rc=$DIMG_RC"
        fi
        dss_ref=$(sed -n 's/^Loaded image: //p' "$DIMG_OUT" | head -n 1 | tr -d '\r ')
        if [ -z "$dss_ref" ]; then
            dss_ref=$(sed -n 's/^Loaded image ID: //p' "$DIMG_OUT" | head -n 1 | tr -d '\r ')
        fi
        if [ -z "$dss_ref" ]; then
            test_result_finish FAIL "docker load -i $DIMG_OPT_TAR printed no 'Loaded image' line"
        fi
        dss_id=$(dimg_id_of "$dss_ref") || dss_id=""
        if [ "$dss_before_ok" -ne 1 ]; then
            log_warn "docker images -q failed before the load, $dss_ref is kept at exit because it may have been on the board already"
        elif [ -n "$dss_id" ] && ! grep -Fxq "$dss_id" "$dss_before"; then
            DIMG_LOADED_SRC=$dss_ref
        fi
        DIMG_OPT_IMAGE=$dss_ref
    fi
    if [ -n "$DIMG_OPT_IMAGE" ]; then
        dss_id=""
        dimg_id_of "$DIMG_OPT_IMAGE" >"$DIMG_WORK/src.id"
        case $? in
            0)
                dss_id=$(cat "$DIMG_WORK/src.id")
                ;;
            1)
                test_result_finish SKIP "image source $DIMG_OPT_IMAGE is not present locally and the board has no network to pull it"
                ;;
            *)
                test_result_finish FAIL "docker image inspect $DIMG_OPT_IMAGE failed or timed out, see the output above"
                ;;
        esac
        rm -f "$DIMG_WORK/src.id"
        if ! dimg_probe_run "$DIMG_OPT_IMAGE"; then
            test_result_finish SKIP "no container command of $DIMG_OPT_IMAGE exits 0 (tried the default, true, /bin/true, sh -c true)"
        fi
        DIMG_SRC=$DIMG_OPT_IMAGE
    else
        dss_cands="$DIMG_WORK/cands"
        dimg_refs_file "$dss_cands" || : >"$dss_cands"
        log_info "Local images considered as the source:"
        head -n 20 "$dss_cands" | while IFS= read -r dss_l; do
            log_info "  $dss_l"
        done
        dss_tried=0
        awk -v p="$DIMG_PREFIX/" '$1 !~ /<none>/ && index($1, p) != 1 { print $1 }' "$dss_cands" >"$dss_cands.refs"
        while IFS= read -r dss_c; do
            [ "$dss_tried" -lt 5 ] || break
            dss_tried=$((dss_tried + 1))
            if dimg_probe_run "$dss_c"; then
                DIMG_SRC=$dss_c
                break
            fi
        done <"$dss_cands.refs"
        if [ -z "$DIMG_SRC" ]; then
            log_info "No runnable local image ($dss_tried tried) and no --image or --image-tar given, building the source offline"
            dimg_build_offline_source
            if ! dimg_probe_run "$DIMG_OPT_IMAGE"; then
                dimg_dmesg_tail 20
                test_result_finish FAIL "image $DIMG_OPT_IMAGE imported from the board's own binaries does not run: no container command (default, true, /bin/true, sh -c true) exits 0, see the docker run output above"
            fi
            DIMG_SRC=$DIMG_OPT_IMAGE
        fi
    fi
    DIMG_SRC_ID=$(dimg_id_of "$DIMG_SRC") || DIMG_SRC_ID=""
    dss_size=$(docker image inspect --format '{{.Size}}' "$DIMG_SRC" 2>/dev/null | head -n 1)
    dss_avail=$(df -Pk "$DIMG_WORK" 2>/dev/null | awk 'NR == 2 { print $4 }')
    log_info "Image source: $DIMG_SRC id=$DIMG_SRC_ID size=${dss_size:-?} bytes, loaded for this run: ${DIMG_LOADED_SRC:-no}, free in work dir: ${dss_avail:-?} kB"
    case "$dss_size:$dss_avail" in
        *[!0-9:]*|:*|*:) ;;
        *)
            if [ $((dss_size * 3 / 1024)) -gt "$dss_avail" ]; then
                test_result_finish SKIP "work directory $DIMG_WORK has $dss_avail kB free, less than three archives of the $dss_size byte source image"
            fi
            ;;
    esac
}

# dimg_make_scratch <name>
# Commit a scratch image dil-test/img:<run>-<name> with its own image ID from
# a container of the source. Sets DIMG_NEW_TAG and DIMG_NEW_ID. Returns 1 on error.
dimg_make_scratch() {
    dms_tag="$DIMG_PREFIX/img:$DIMG_RUN_ID-$1"
    # shellcheck disable=SC2086
    dimg_run docker create --label "$DIMG_LABEL_KEY=$DIMG_RUN_ID" "$DIMG_SRC" $DIMG_RUN_ARGS
    [ "$DIMG_RC" -eq 0 ] || return 1
    dms_cid=$(grep -E '^[0-9a-f]{64}$' "$DIMG_OUT" | tail -n 1)
    [ -n "$dms_cid" ] || return 1
    dimg_run docker commit -c "LABEL $DIMG_LABEL_KEY=$DIMG_RUN_ID" -c "LABEL dil.n=$1" "$dms_cid" "$dms_tag"
    dms_rc=$DIMG_RC
    dimg_run docker rm -f "$dms_cid"
    [ "$dms_rc" -eq 0 ] || return 1
    DIMG_NEW_TAG=$dms_tag
    DIMG_NEW_ID=$(dimg_id_of "$dms_tag") || return 1
    log_info "Scratch image $DIMG_NEW_TAG id=$DIMG_NEW_ID"
}

# dimg_begin
# Common start of every suite: a seeded clock so that the console timestamps
# can be matched with the job, work directory, docker prerequisites, source.
dimg_begin() {
    ensure_reasonable_clock || log_warn "system clock still before 2020 ($(date '+%F %T')), console timestamps cannot be matched with the job; durations use the monotonic clock"
    wait_for_time_sync || log_info "continuing without a synchronized clock; durations use the monotonic clock"
    log_info "Clock: $(date '+%F %T %Z')"
    dimg_init_run || test_result_finish FAIL "cannot create a work directory under ${DIMG_OPT_WORK_DIR:-$PWD} (see the error above), pass --work-dir DIR on a writable filesystem"
    dimg_require_docker
    dimg_select_source
    dimg_kernel_begin
}

# dimg_kernel_begin / dimg_kernel_end
# Bracket the run: faults in the kernel log written meanwhile, attributed to
# the storage and container paths, FAIL the suite.
dimg_kernel_begin() {
    DIMG_DMESG_LINES=-1
    if dmesg >"$DIMG_WORK/dmesg.before" 2>/dev/null; then
        DIMG_DMESG_LINES=$(wc -l <"$DIMG_WORK/dmesg.before" | tr -d ' ')
    fi
}

dimg_kernel_end() {
    [ "${DIMG_KERNEL_CHECKED:-0}" -eq 0 ] || return 0
    DIMG_KERNEL_CHECKED=1
    if [ "$DIMG_DMESG_LINES" -lt 0 ] || ! dmesg >"$DIMG_WORK/dmesg.after" 2>/dev/null; then
        log_warn "kernel log unreadable, the kernel fault check is not part of this verdict"
        return 0
    fi
    dke_n=$(wc -l <"$DIMG_WORK/dmesg.after" | tr -d ' ')
    if [ "$dke_n" -lt "$DIMG_DMESG_LINES" ]; then
        log_warn "kernel log wrapped during the run, the kernel fault check is not part of this verdict"
        return 0
    fi
    tail -n "+$((DIMG_DMESG_LINES + 1))" "$DIMG_WORK/dmesg.after" >"$DIMG_WORK/kernel-during.log"
    dke_new=$((dke_n - DIMG_DMESG_LINES))
    log_info "Kernel fault scan: source dmesg, window lines $((DIMG_DMESG_LINES + 1))-$dke_n ($dke_new new lines since the suite started), fault headers: $KERNEL_FAULT_HEADER_ERE, counted when attributed to: $DIMG_FAULT_MODULES"
    mkdir -p "$OUT_DIR"
    kernel_fault_report "$DIMG_WORK/kernel-during.log" "$DIMG_FAULT_MODULES" "$OUT_DIR" "the docker image path"
    dke_rc=$?
    dke_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null) || dke_counted=0
    dke_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-other-faults.log" 2>/dev/null) || dke_other=0
    log_info "Kernel fault scan summary: $dke_new lines collected, $dke_other fault header(s) outside the image path not counted, $dke_counted fault header(s) counted"
    if [ "$dke_rc" -eq 0 ]; then
        dke_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null | cut -c1-200)
        test_result_record FAIL "kernel fault attributed to overlay, filesystem, docker or container code during the run, first counted line: ${dke_first:-see the KERNEL-FAULT lines above}"
    elif [ "$dke_rc" -eq 1 ]; then
        test_result_record PASS "no kernel fault attributed to the image storage path ($dke_n kernel log lines, $((dke_n - DIMG_DMESG_LINES)) new)"
    fi
}

dimg_end() {
    dimg_kernel_end
}

# dimg_bg_add <pid> / dimg_bg_stop
# Track background workers so that the exit trap stops them.
dimg_bg_add() {
    DIMG_BG_PIDS="$DIMG_BG_PIDS $1"
}

dimg_bg_stop() {
    for dbs_p in $DIMG_BG_PIDS; do
        kill "$dbs_p" 2>/dev/null || true
        wait "$dbs_p" 2>/dev/null || true
    done
    DIMG_BG_PIDS=""
}

# dimg_cleanup
# Exit trap: stop workers, remove labelled containers and images and the
# source image when this run loaded it, delete the work directory. Keeps the
# exit status. Missing objects count as already clean.
dimg_cleanup() {
    dc_status=$?
    trap - EXIT
    trap '' HUP INT TERM
    dimg_bg_stop
    if ! bounded_timeout_cancel; then
        dc_status=1
    elif command -v docker >/dev/null 2>&1 && [ -n "$DIMG_RUN_ID" ] && [ -n "$DIMG_WORK" ]; then
        dc_f="$DIMG_WORK/cleanup.list"
        if run_with_bounded_timeout 60 docker ps -aq --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID" >"$dc_f" 2>/dev/null; then
            while IFS= read -r dc_c; do
                [ -n "$dc_c" ] || continue
                run_with_bounded_timeout 60 docker rm -f "$dc_c" >/dev/null 2>&1 || true
            done <"$dc_f"
        fi
        if run_with_bounded_timeout 60 docker images -q --no-trunc --filter "label=$DIMG_LABEL_KEY=$DIMG_RUN_ID" >"$dc_f" 2>/dev/null; then
            sort -u "$dc_f" >"$dc_f.ids"
            while IFS= read -r dc_i; do
                [ -n "$dc_i" ] || continue
                run_with_bounded_timeout 60 docker rmi -f "$dc_i" >/dev/null 2>&1 || true
            done <"$dc_f.ids"
        fi
        if [ -n "$DIMG_LOADED_SRC" ]; then
            run_with_bounded_timeout 60 docker rmi -f "$DIMG_LOADED_SRC" >/dev/null 2>&1 || true
        fi
    fi
    if [ -n "$DIMG_WORK" ]; then
        rm -rf "$DIMG_WORK"
    fi
    if [ "${__RUN_STDOUT_ACTIVE:-0}" -eq 1 ]; then
        _runner_stdout_cleanup "$dc_status"
    fi
    exit "$dc_status"
}

# dimg_interrupted <signal number>
# Signal trap: publish a FAIL for an interrupted run.
dimg_interrupted() {
    trap '' HUP INT TERM
    test_result_finish FAIL "interrupted by signal $1"
}

# dimg_container_exists <name>
# Succeed when the container named <name> exists.
dimg_container_exists() {
    run_with_bounded_timeout 30 docker inspect --format '{{.Id}}' "$1" >/dev/null 2>&1
}

# dimg_median <file>
# Print the median of the numbers of <file>, empty when none.
dimg_median() {
    numeric_min_median_max "$1" | awk '{ print $3 }'
}
