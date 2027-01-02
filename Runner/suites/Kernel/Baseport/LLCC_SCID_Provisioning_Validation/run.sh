#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1091
. "$TOOLS/lib_llcc.sh"

TESTNAME="LLCC_SCID_Provisioning_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish "FAIL" "$TESTNAME interrupted by a signal"' HUP INT TERM

STRICT_IOMEM=1

usage() {
    cat <<USAGE
Usage: $0 [--strict-iomem 0|1] [--help]

  --strict-iomem N  1 (default): a register region of the LLCC node that
                    /proc/iomem does not list as claimed is a FAIL; 0 only
                    reports it.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --strict-iomem)
            [ "$#" -ge 2 ] || test_result_finish "FAIL" "$TESTNAME: --strict-iomem needs a value"
            STRICT_IOMEM="$2"
            shift 2
            ;;
        --help|-h)
            usage
            test_result_finish "SKIP" "$TESTNAME: usage printed"
            ;;
        *)
            usage
            test_result_finish "FAIL" "$TESTNAME: unknown option: $1"
            ;;
    esac
done
case "$STRICT_IOMEM" in
    0|1) ;;
    *) test_result_finish "FAIL" "$TESTNAME: --strict-iomem must be 0 or 1, got $STRICT_IOMEM" ;;
esac

log_info "Starting $TESTNAME (strict-iomem=$STRICT_IOMEM, Yocto base and overlay)"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies tr sed grep sort uniq cksum awk wc; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

nodes_file="$SCRIPT_DIR/llcc_nodes.log"
if ! llcc_discover_nodes "$nodes_file"; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no enabled qcom,*-llcc node in the runtime device tree (dt_list_compatible_nodes found none)"
fi

nodes=0
while IFS= read -r node; do
    [ -n "$node" ] || continue
    nodes=$((nodes + 1))
    log_info "[LLCC-NODE] $node compatible=$(dt_property_text "$node" compatible 2>/dev/null)"
    log_info "[LLCC-NODE] reg-names=$(llcc_reg_names "$node" 2>/dev/null | tr '\n' ' ')"

    if llcc_layout "$node"; then
        test_result_record "PASS" "LLCC register layout is complete: banks=$LLCC_BANKS broadcast=$LLCC_BCAST broadcast_and=$LLCC_BCAST_AND ($node)"
    else
        test_result_record "FAIL" "LLCC register layout is inconsistent: $LLCC_LAYOUT_REASON ($node)"
    fi

    if drv=$(llcc_bound_driver "$node"); then
        if [ "$drv" = "qcom-llcc" ]; then
            test_result_record "PASS" "LLCC node is bound to qcom-llcc, so the slice table was provisioned ($node)"
        else
            test_result_record "FAIL" "LLCC node is bound to $drv, expected qcom-llcc ($node)"
        fi
    else
        test_result_record "FAIL" "LLCC node has no bound platform driver: the slice table was not provisioned ($node)"
    fi

    if [ -r "$node/interrupt-names" ]; then
        in=$(tr '\000' ' ' <"$node/interrupt-names")
        bad=""
        for n in $in; do
            case "$n" in
                llcc-ecc|llcc-lcp-ecc) ;;
                *) bad="$bad $n" ;;
            esac
        done
        if [ -n "$bad" ]; then
            test_result_record "FAIL" "LLCC interrupt-names has entries outside the binding:$bad (have: $in)"
        else
            test_result_record "PASS" "LLCC interrupt-names match the binding: $in"
        fi
    else
        log_info "[LLCC-IRQ] no interrupt-names on $node: ECC reporting not wired, nothing to check"
    fi

    unclaimed="$SCRIPT_DIR/llcc_unclaimed_$nodes.log"
    llcc_iomem_unclaimed "$node" "$unclaimed"
    rc=$?
    case "$rc" in
        0) test_result_record "PASS" "every LLCC register region of $node is claimed in /proc/iomem" ;;
        1)
            log_info "[LLCC-IOMEM] unclaimed regions: $(tr '\n' ';' <"$unclaimed")"
            if [ "$STRICT_IOMEM" -eq 1 ]; then
                test_result_record "FAIL" "LLCC register regions not claimed in /proc/iomem: $(tr '\n' ';' <"$unclaimed") ($node)"
            else
                log_warn "LLCC register regions not claimed in /proc/iomem (strict-iomem=0): $(tr '\n' ';' <"$unclaimed")"
            fi
            ;;
        *) log_info "[LLCC-IOMEM] claim check not possible on $node (address translation failed or /proc/iomem hides addresses); not counted" ;;
    esac
done <"$nodes_file"

if [ "$nodes" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: LLCC node list is empty"
fi
log_info "LLCC provisioning totals: nodes=$nodes"

scan_dmesg_errors "$SCRIPT_DIR" "qcom-llcc|llcc" "EDAC device registered|polling mode|-517|EPROBE_DEFER|deferred probe" || true
if [ -s "$SCRIPT_DIR/dmesg_errors.log" ]; then
    log_info "[LLCC-DMESG] $(head -n 3 "$SCRIPT_DIR/dmesg_errors.log" | tr '\n' '|')"
    test_result_record "FAIL" "LLCC errors in the kernel log: $(head -n 1 "$SCRIPT_DIR/dmesg_errors.log")"
else
    log_info "[LLCC-DMESG] no LLCC error lines (collected=$(wc -l <"$SCRIPT_DIR/dmesg_snapshot.log" 2>/dev/null) counted=0)"
fi

test_result_finish
