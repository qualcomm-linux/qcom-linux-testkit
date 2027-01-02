#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the byte-cntr read session of /dev/tmc_etrN: a second open while a
# session is open is refused with EBUSY, irq_enabled cannot change during a
# session, a reader terminated by a signal releases the session, and repeated
# open/read/close cycles each get data without hanging.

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
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_byte_cntr.sh"

TESTNAME="ETR_Byte_Counter_Session_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CYCLES=5
BUFFER_SIZE=0x1000000
CYCLE_TIMEOUT=20

usage() {
    cat <<EOF
Usage: $0 [options]

  --cycles N         open/read/close cycles (default 5)
  --buffer-size V    ETR buffer size, at least 1 MiB (default 0x1000000)
  --cycle-timeout N  seconds a cycle may wait for data (default 20)
  --etr V            ETR device name (default the first ETR wired to the CTCU)
  --help             show this text
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --etr)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--etr needs a value"
            # shellcheck disable=SC2034 # Read by lib_byte_cntr.sh.
            BC_ETR_WANT=$2
            shift 2
            ;;
        --cycles)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycles needs a value"
            CYCLES=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --cycle-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--cycle-timeout needs a value"
            CYCLE_TIMEOUT=$2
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
bc_num --cycles "$CYCLES"
bc_size --buffer-size "$BUFFER_SIZE"
BUFFER_SIZE=$BC_SIZE_OUT
bc_num --cycle-timeout "$CYCLE_TIMEOUT"


if [ "$BUFFER_SIZE" -lt 1048576 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE is below 1 MiB, the driver starts no byte counter below it"
fi
bc_common_setup
ATTR="$BC_CTCU/irq_enabled$BC_PORT"
D="$BC_OUT/session"
mkdir -p "$D" || test_result_finish FAIL "Cannot create $D"
bc_trace_on "$BUFFER_SIZE" 1 "$D" || test_result_finish FAIL "The trace path through ${BC_ETR##*/} could not be enabled"
if ! bc_reader_start "$D/r1.bin" 60 "$D/r1.result"; then
    bc_trace_off || true
    test_result_finish FAIL "The first byte-cntr session on $BC_DEV was refused ($(cat "$D/r1.result" 2>/dev/null)) with irq_enabled$BC_PORT=1 and buffer_size $BUFFER_SIZE"
fi
test_result_record PASS "A byte-cntr session opened on $BC_DEV while the trace runs"

# Second open while the session is open.
log_info "[cmd] python3 $TOOLS/byte_cntr_client.py open $BC_DEV --hold 1"
python3 "$TOOLS/byte_cntr_client.py" open "$BC_DEV" --hold 1 >"$D/second.result" 2>&1
second=$(cat "$D/second.result")
log_info "second open: $second"
if [ "$(bc_kv "$second" open_err)" = EBUSY ]; then
    test_result_record PASS "A second open of $BC_DEV during a byte-cntr session is refused with EBUSY"
else
    test_result_record FAIL "A second open of $BC_DEV during a byte-cntr session returned open_err=$(bc_kv "$second" open_err) instead of EBUSY (tmc_read_prepare_byte_cntr), result: $second"
fi

# irq_enabled during the session.
if err=$(bc_try_write "$ATTR" 0); then
    test_result_record FAIL "irq_enabled$BC_PORT=0 was accepted while a byte-cntr session was open, value now $(cat "$ATTR" 2>/dev/null)"
else
    test_result_record PASS "irq_enabled$BC_PORT=0 is refused during the session ($err), value $(cat "$ATTR" 2>/dev/null)"
fi

# A reader killed by a signal releases the session.
kill -TERM "$BC_READER" 2>/dev/null
n=0
while kill -0 "$BC_READER" 2>/dev/null && [ "$n" -lt 20 ]; do
    bc_sleep 0.5
    n=$((n + 1))
done
if kill -0 "$BC_READER" 2>/dev/null; then
    kill -KILL "$BC_READER" 2>/dev/null || true
    wait "$BC_READER" 2>/dev/null || true
    BC_READER=""
    test_result_record FAIL "The byte-cntr reader did not terminate within 10 s of SIGTERM, it is stuck in the read"
else
    wait "$BC_READER" 2>/dev/null || true
    BC_READER=""
    test_result_record PASS "The byte-cntr reader terminated on SIGTERM"
fi

# Cycles: every open gets data within the bound.
i=1
while [ "$i" -le "$CYCLES" ]; do
    log_info "[cmd] python3 $TOOLS/byte_cntr_client.py read $BC_DEV --duration $CYCLE_TIMEOUT --max-bytes 65536 --out $D/cycle-$i.bin"
    python3 "$TOOLS/byte_cntr_client.py" read "$BC_DEV" --duration "$CYCLE_TIMEOUT" --max-bytes 65536 --out "$D/cycle-$i.bin" >"$D/cycle-$i.result" 2>&1
    res=$(cat "$D/cycle-$i.result")
    log_info "cycle $i/$CYCLES: $res"
    got=$(bc_kv "$res" bytes)
    if [ "$(bc_kv "$res" open_errno)" != 0 ]; then
        test_result_record FAIL "Cycle $i: the open after the previous session was closed returned $(bc_kv "$res" open_err), the session was not released"
        break
    elif [ "${got:-0}" -le 0 ]; then
        test_result_record FAIL "Cycle $i: no data within ${CYCLE_TIMEOUT}s although the trace is running, the reader froze or the buffer was never switched: $res"
        break
    fi
    i=$((i + 1))
done
if [ "$i" -gt "$CYCLES" ]; then
    test_result_record PASS "$CYCLES open/read/close cycles each opened and returned data"
fi

# The reader sees the end of the trace.
if bc_reader_start "$D/r2.bin" 60 "$D/r2.result"; then
    bc_sleep 2
    bc_trace_off || test_result_record FAIL "The trace path could not be disabled with a session open"
    n=0
    while kill -0 "$BC_READER" 2>/dev/null && [ "$n" -lt 40 ]; do
        bc_sleep 0.5
        n=$((n + 1))
    done
    if kill -0 "$BC_READER" 2>/dev/null; then
        kill -TERM "$BC_READER" 2>/dev/null || true
        bc_reader_wait
        test_result_record FAIL "The byte-cntr reader did not end within 20 s after the trace stopped: $(cat "$D/r2.result" 2>/dev/null)"
    else
        bc_reader_wait
        r2=$(cat "$D/r2.result")
        if [ "$(bc_kv "$r2" eof)" = 1 ]; then
            test_result_record PASS "The byte-cntr reader got end of file after the trace stopped: $r2"
        else
            test_result_record FAIL "The byte-cntr reader ended without end of file after the trace stopped: $r2"
        fi
    fi
else
    bc_trace_off || true
    test_result_record FAIL "The session after the SIGTERM-ed one could not be opened: $(cat "$D/r2.result" 2>/dev/null)"
fi
bc_kernel_check "session lifecycle"
test_result_finish
