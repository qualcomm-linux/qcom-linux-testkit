#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate where remote processor firmware is loaded: for every processor whose
# driver loads an MDT/MBN image into a reserved-memory carveout, apply the
# placement rules of the Qualcomm MDT loader to the image's program headers
# and the carveout from the device tree. Relocatable images must fit the
# carveout when moved to its start, fixed images must lie inside it, split
# images need every .bNN segment file, and PAS images need the hash segment
# that TrustZone authenticates. A running processor shows the image was
# authenticated and booted from that carveout, and the kernel log must show
# no loader rejection.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="Remoteproc_Firmware_Layout_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PROCESSORS=""
# The ELF and program headers of every Qualcomm image fit well inside this.
HEAD_BYTES=65536

usage() {
    cat <<EOF
Usage: $0 [--processors NAME[,NAME...]] [--help]

Checks the firmware placement of each remote processor that loads an MDT/MBN
image into a reserved-memory carveout. It is read-only.

  --processors  Remoteproc names (the sysfs name attribute) to check, default
                every such processor
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --processors)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--processors needs a comma-separated list of remoteproc names"
            PROCESSORS=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$PROCESSORS" in
    *[!A-Za-z0-9_,.-]*)
        test_result_finish FAIL "--processors must list remoteproc names separated by commas, got '$PROCESSORS'"
        ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk cat find grep head od readlink sed sort tr wc xargs; then
    test_result_finish SKIP "Image-provided utilities for firmware layout validation are unavailable (awk cat find grep head od readlink sed sort tr wc xargs)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

DT_ROOT=$(dt_runtime_root) ||
    test_result_finish SKIP "The runtime device tree is not exposed under /sys/firmware/devicetree or /proc/device-tree, so firmware carveouts cannot be read"
if ! list_remoteproc_instances "$OUT_DIR/remoteprocs.txt"; then
    test_result_finish SKIP "No remote processor is registered under /sys/class/remoteproc"
fi
dt_phandle_index "$OUT_DIR/phandles.txt"
rc=$?
case "$rc" in
    0) ;;
    1) test_result_finish SKIP "The runtime device tree has no phandles, so no memory-region carveout can be resolved" ;;
    *) test_result_finish FAIL "The runtime device tree has a phandle property that is not 4 bytes long, so carveouts cannot be resolved reliably" ;;
esac

if kernel_boot_log_capture "$OUT_DIR/boot.log"; then
    have_boot_log=1
elif [ -s "$OUT_DIR/boot.log" ]; then
    have_boot_log=1
    log_warn "The kernel log no longer reaches early boot, loader errors logged before it are not checked"
else
    have_boot_log=0
    log_warn "The kernel log is unavailable, loader errors are not checked"
fi

checked=0
: >"$OUT_DIR/unverified.txt"
while IFS='|' read -r rp_path rp_name rp_fw rp_state; do
    [ -n "$rp_path" ] || continue
    rp_id=${rp_path##*/}
    if [ -n "$PROCESSORS" ]; then
        case ",$PROCESSORS," in
            *",$rp_name,"*) ;;
            *) continue ;;
        esac
    fi
    label="$rp_id ($rp_name)"
    dev=$(readlink -f "$rp_path/device" 2>/dev/null) || dev=""
    node=""
    [ -n "$dev" ] && node=$(readlink -f "$dev/of_node" 2>/dev/null)
    if [ -z "$node" ] || [ ! -d "$node" ]; then
        log_info "$label has no device-tree node, not checked"
        continue
    fi
    pdev=${dev##*/}
    driver=""
    [ -e "$dev/driver" ] && driver=$(readlink -f "$dev/driver" 2>/dev/null) && driver=${driver##*/}
    # These drivers place the image with qcom_mdt_load() or
    # qcom_mdt_load_no_init() into the first memory-region; the PAS driver
    # also loads a DTB image into the second one.
    case "$driver" in
        qcom_q6v5_pas|qcom_q6v5_adsp|qcom-wcnss-pil|qcom-q6v5-wcss-pil) ;;
        *)
            log_info "$label is bound to driver ${driver:-none}, which does not load an MDT image into a carveout, not checked"
            continue
            ;;
    esac
    if [ "$rp_state" = "attached" ]; then
        log_info "$label is attached: its firmware was started before Linux, so the kernel loader did not place it"
        continue
    fi
    regions=$(dt_property_u32_cells "$node" memory-region 2>/dev/null) || regions=""
    if [ -z "$regions" ]; then
        test_result_record FAIL "$label is bound to $driver, which loads firmware into a memory-region carveout, but its device-tree node ${node#"$DT_ROOT"} has no memory-region"
        continue
    fi
    images="0 $rp_fw"
    if [ "$driver" = "qcom_q6v5_pas" ]; then
        # The PAS driver loads firmware-name[1] into memory-region[1] when
        # the SoC has a separate DTB image.
        dtb_fw=$(dt_property_text "$node" firmware-name 2>/dev/null | awk '{ print $2 }')
        region_count=$(printf '%s\n' "$regions" | awk '{ print NF }')
        if [ -n "$dtb_fw" ] && [ "$region_count" -ge 2 ]; then
            images="$images
1 $dtb_fw"
        fi
    fi
    # Each image is logged once; the processor gets one result naming them.
    proc_fails=$TEST_RESULT_FAIL_COUNT
    proc_ok=""
    proc_carveouts=""
    while read -r region_idx fw_name; do
        [ -n "$fw_name" ] || continue
        work="$OUT_DIR/$rp_id-$region_idx"
        phandle=$(printf '%s\n' "$regions" | awk -v i="$((region_idx + 1))" '{ print $i }')
        if ! rnode=$(dt_phandle_node "$OUT_DIR/phandles.txt" "$phandle"); then
            test_result_record FAIL "$label memory-region entry $region_idx (phandle $phandle) does not resolve to a device-tree node, so the kernel cannot reserve a carveout for $fw_name"
            continue
        fi
        carve=$(dt_reg_ranges "$rnode" 2>/dev/null | head -n 1)
        if [ -z "$carve" ]; then
            printf '%s %s: carveout %s has no static reg\n' "$label" "$fw_name" "${rnode##*/}" >>"$OUT_DIR/unverified.txt"
            continue
        fi
        c_start=${carve% *}
        c_size=${carve#* }
        c_text="${rnode##*/} $(printf '0x%x-0x%x' "$c_start" "$((c_start + c_size - 1))")"
        if ! fw_path=$(find_image_firmware "$fw_name"); then
            printf '%s: %s is not under the image firmware paths\n' "$label" "$fw_name" >>"$OUT_DIR/unverified.txt"
            continue
        fi
        fw_size=$(firmware_read_head "$fw_path" "$HEAD_BYTES" "$work.head")
        rc=$?
        if [ "$rc" -ne 0 ]; then
            printf '%s: cannot read %s (rc=%s, rc=2 is a missing decompressor)\n' "$label" "$fw_path" "$rc" >>"$OUT_DIR/unverified.txt"
            continue
        fi
        elf32_program_headers "$work.head" "$fw_size" "$work.phdrs"
        rc=$?
        if [ "$rc" -eq 2 ]; then
            test_result_record FAIL "$label firmware $fw_path is not a valid ELF32 image for the Qualcomm MDT loader (bad magic, program header size, or header tables beyond its $fw_size bytes), so it cannot be loaded"
            continue
        elif [ "$rc" -ne 0 ]; then
            printf '%s: program headers of %s lie beyond its first %s bytes\n' "$label" "$fw_path" "$HEAD_BYTES" >>"$OUT_DIR/unverified.txt"
            continue
        fi
        qcom_mdt_layout "$work.phdrs" "$fw_size" "$c_start" "$c_size" >"$work.layout"
        rc=$?
        if [ "$rc" -eq 2 ]; then
            test_result_record FAIL "$label firmware $fw_path has no loadable segment (PT_LOAD, nonzero p_memsz and not the hash segment)"
            continue
        fi
        relocatable=$(awk '$1 == "relocatable" { print $2 }' "$work.layout")
        min=$(awk '$1 == "min" { print $2 }' "$work.layout")
        max=$(awk '$1 == "max" { print $2 }' "$work.layout")
        segs=$(awk '$1 == "segment"' "$work.layout" | wc -l | tr -d ' ')
        if [ "$rc" -gt 1 ] || [ "$segs" -eq 0 ] || [ -z "$min" ] || [ -z "$max" ]; then
            test_result_record FAIL "$label firmware $fw_path: the MDT layout of its program headers could not be computed (rc=$rc), see $work.layout"
            continue
        fi
        checked=$((checked + 1))
        problems=""
        if [ "$rc" -eq 1 ]; then
            problems=$(awk '$1 == "segment" && $7 != "ok" {
                    if ($7 == "outside") why = sprintf("would load at 0x%x outside the carveout", $6)
                    else why = "has p_filesz > p_memsz"
                    printf "%ssegment %d (p_paddr 0x%x, p_memsz %d, p_filesz %d) %s", sep, $2, $3, $4, $5, why
                    sep = "; "
                }' "$work.layout")
        fi
        if [ "$driver" = "qcom_q6v5_pas" ] || [ "$driver" = "qcom-wcnss-pil" ]; then
            # qcom_mdt_read_metadata() hands the ELF header and the hash
            # segment to TrustZone: header 0 must not be PT_LOAD and a later
            # header must be the hash segment.
            if [ "$(awk '$1 == "first_type" { print $2 }' "$work.layout")" = 1 ] ||
                [ "$(awk '$1 == "hash_segment" { print $2 }' "$work.layout")" = none ]; then
                problems="${problems:+$problems; }it has no hash segment after a non-PT_LOAD ELF header, so TrustZone cannot authenticate it"
            fi
        fi
        if [ "$(awk '$1 == "split" { print $2 }' "$work.layout")" = 1 ]; then
            # mdt_load_split_segment() replaces the last 3 characters of the
            # name with bNN for each segment that has file data.
            base=${fw_name%???}
            awk '$1 == "segment" && $5 > 0 { print $2, $5 }' "$work.layout" >"$work.split"
            while read -r seg filesz; do
                part="${base}$(printf 'b%02d' "$seg")"
                if ! part_path=$(find_image_firmware "$part"); then
                    problems="${problems:+$problems; }split segment $seg needs $part, which is not in the image"
                    continue
                fi
                case "$part_path" in
                    *.xz|*.zst) ;;
                    *)
                        part_size=$(wc -c <"$part_path" | tr -d ' ')
                        [ "$part_size" = "$filesz" ] ||
                            problems="${problems:+$problems; }$part_path has $part_size bytes, segment $seg needs $filesz"
                        ;;
                esac
            done <"$work.split"
        fi
        if [ "$have_boot_log" -eq 1 ]; then
            grep -F "$pdev" "$OUT_DIR/boot.log" |
                grep -E 'segment outside memory range|p_filesz > p_memsz|would be truncated|failed to load segment|error -?[0-9]+ (loading|reading firmware|initializing firmware|setting up firmware)|no hash segment found' \
                >"$work.loader-errors" || true
            if [ -s "$work.loader-errors" ]; then
                problems="${problems:+$problems; }the kernel log shows the loader rejected it: $(head -n 1 "$work.loader-errors" | sed 's/^\[[^]]*\] *//')"
                log_file_with_label LOADER "$work.loader-errors" 20
            fi
        fi
        if [ "$relocatable" = 1 ]; then
            placement=$(printf 'relocatable, linked at 0x%x-0x%x, placed at 0x%x-0x%x' "$min" "$((max - 1))" "$c_start" "$((c_start + max - min - 1))")
        else
            placement=$(printf 'fixed at 0x%x-0x%x' "$min" "$((max - 1))")
        fi
        if [ -n "$problems" ]; then
            test_result_record FAIL "$label $fw_name ($placement) cannot be loaded into carveout $c_text: $problems"
            continue
        fi
        seg_word=segments
        [ "$segs" -eq 1 ] && seg_word=segment
        printf '%s %s: %s %s, %s, carveout %s\n' "$label" "$fw_name" "$segs" "$seg_word" "$placement" "$c_text" >>"$OUT_DIR/checked.txt"
        log_info "$label $fw_name: $segs $seg_word, $placement, carveout $c_text"
        proc_ok="${proc_ok:+$proc_ok, }${fw_name##*/}"
        proc_carveouts="${proc_carveouts:+$proc_carveouts, }${rnode##*/}"
    done <<EOT
$images
EOT
    if [ -n "$proc_ok" ] && [ "$TEST_RESULT_FAIL_COUNT" -eq "$proc_fails" ]; then
        case "$proc_ok" in
            *", "*) verb=fit what="the images were" ;;
            *) verb=fits what="the image was" ;;
        esac
        case "$rp_state" in
            running) booted="the processor is running, so $what authenticated and booted from there" ;;
            *) booted="the processor is $rp_state, so a boot from there is not shown" ;;
        esac
        test_result_record PASS "$label: $proc_ok $verb $proc_carveouts; $booted"
    fi
done <"$OUT_DIR/remoteprocs.txt"

unverified=$(wc -l <"$OUT_DIR/unverified.txt" | tr -d ' ')
if [ "$unverified" -gt 0 ]; then
    log_warn "$unverified firmware images were not checked, see unverified.txt"
    log_file_with_label UNVERIFIED "$OUT_DIR/unverified.txt"
fi
if [ "$checked" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    if [ "$unverified" -gt 0 ]; then
        test_result_finish SKIP "No carveout-loaded firmware image could be read: $(head -n 1 "$OUT_DIR/unverified.txt")"
    fi
    test_result_finish SKIP "No running or offline remote processor loads an MDT image into a carveout${PROCESSORS:+ among $PROCESSORS}"
fi
test_result_finish
