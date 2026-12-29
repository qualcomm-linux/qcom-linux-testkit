#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: /dev/ion, CONFIG_ION and libion mappings are absent; log dma-buf heaps.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_ion_absence.sh"

TESTNAME="ION_Legacy_Kernel_Interface_Absence"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) cat <<USAGE
Usage: $0 [--help]
USAGE
            exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

log_info "Kernel $(uname -r 2>/dev/null) machine $(uname -m 2>/dev/null)"
dev_hits="$(ion_dev_scan)"
if ion_config_text >/dev/null 2>&1; then
    cfg_state=ok
else
    cfg_state=unreadable
fi
cfg_hits="$(ion_config_scan)"
map_hits="$(ion_maps_scan)"
maps_readable="$(ion_maps_readable)"
log_info "/dev/ion: ${dev_hits:-absent}; /proc/config.gz: $cfg_state; readable maps: $maps_readable; mapping processes: $(printf '%s
' "$map_hits" | sed '/^$/d' | wc -l)"
ion_heap_log
if [ "$cfg_state" != "ok" ]; then
    log_info "CONFIG_ION not checked: /proc/config.gz unreadable or no decompressor"
    test_result_record SKIP "CONFIG_ION not checked: /proc/config.gz unreadable or no decompressor"
fi
if [ -n "$dev_hits" ]; then
    ion_log_hits "ion device" "$dev_hits"
    test_result_record FAIL "Legacy ION device node present: $dev_hits"
else
    test_result_record PASS "/dev/ion absent"
fi
if [ -n "$cfg_hits" ]; then
    ion_log_hits "ion config" "$cfg_hits"
    test_result_record FAIL "Kernel config enables ION: $(printf '%s\n' "$cfg_hits" | head -n 1)"
elif [ "$cfg_state" = "ok" ]; then
    test_result_record PASS "CONFIG_ION is not set"
fi
if [ -n "$map_hits" ]; then
    ion_log_hits "libion mapping" "$map_hits"
    test_result_record FAIL "A running process maps libion: $(printf '%s\n' "$map_hits" | head -n 1)"
elif [ "$maps_readable" -eq 0 ]; then
    test_result_record SKIP "libion mappings not checked: no readable /proc/<pid>/maps"
else
    test_result_record PASS "No process maps libion ($maps_readable maps files inspected)"
fi
test_result_finish
