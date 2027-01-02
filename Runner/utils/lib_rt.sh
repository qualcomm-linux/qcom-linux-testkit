#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_rt.sh - helpers for RT-tests wrappers

: "${log_info:=:}"
: "${log_warn:=:}"
: "${log_error:=:}"
: "${log_fail:=:}"
: "${log_skip:=:}"
: "${log_pass:=:}"

# shellcheck disable=SC2034
PERF_RT_BG_PID=""
# shellcheck disable=SC2034
PERF_RT_BG_NAME=""
# shellcheck disable=SC2034
PERF_RT_BG_CMD=""
PERF_RT_BG_KILL_TIMEOUT="${PERF_RT_BG_KILL_TIMEOUT:-3}"
PERF_RT_BG_KILL_SIGNAL="${PERF_RT_BG_KILL_SIGNAL:-KILL}"
PERF_RT_BG_LOGFILE="${PERF_RT_BG_LOGFILE:-}"

INTERRUPTED=0
export INTERRUPTED

RT_STREAM_TESTNAME="rt-tests"
export RT_STREAM_TESTNAME

RT_INTERRUPTED="${RT_INTERRUPTED:-0}"
export RT_INTERRUPTED

RT_CUR_TESTNAME="${RT_CUR_TESTNAME:-RTTest}"
RT_CUR_BIN_PID="${RT_CUR_BIN_PID:-}"
RT_CUR_TEE_PID="${RT_CUR_TEE_PID:-}"
RT_CUR_FIFO="${RT_CUR_FIFO:-}"

# shellcheck disable=SC2034
RT_HEARTBEAT_PID=""
export RT_HEARTBEAT_PID

# shellcheck disable=SC2034
RT_HEARTBEAT_INLINE=0
export RT_HEARTBEAT_INLINE

# shellcheck disable=SC2034
RT_HEARTBEAT_TTY=""
export RT_HEARTBEAT_TTY

PERF_RT_RETURN_CODE=""
export PERF_RT_RETURN_CODE

# shellcheck disable=SC2034
RT_RUN_TARGET_DURATION_SECS=""
export RT_RUN_TARGET_DURATION_SECS

# shellcheck disable=SC2034
RT_RUN_RC=1
# shellcheck disable=SC2034
RT_RUN_JSON_OK=0
# shellcheck disable=SC2034
RT_RUN_STDOUTLOG=""
# shellcheck disable=SC2034
RT_RUN_JSONFILE=""
export RT_RUN_RC RT_RUN_JSON_OK RT_RUN_STDOUTLOG RT_RUN_JSONFILE

# shellcheck disable=SC2034
RT_BASELINE_VALUE=""
# shellcheck disable=SC2034
RT_BASELINE_FAIL_COUNT=""
# shellcheck disable=SC2034
RT_BASELINE_FAIL_LIMIT=""
export RT_BASELINE_VALUE RT_BASELINE_FAIL_COUNT RT_BASELINE_FAIL_LIMIT

# ---------------------------------------------------------------------------
# rt_stream_init <testname> <outdir>
# Initialize generic streaming state for a wrapper.
# ---------------------------------------------------------------------------
rt_stream_init() {
  testname=$1
  outdir=$2

  RT_STREAM_TESTNAME="${testname:-rt-tests}"
  export RT_STREAM_TESTNAME

  INTERRUPTED=0
  export INTERRUPTED

  RT_STREAM_OUTDIR="${outdir:-/tmp}"
  export RT_STREAM_OUTDIR
}

# ---------------------------------------------------------------------------
# rt_stream_on_sigint
# Mark a streaming run as interrupted and log a partial-results message.
# ---------------------------------------------------------------------------
rt_stream_on_sigint() {
  INTERRUPTED=1
  export INTERRUPTED
  log_warn "${RT_STREAM_TESTNAME:-rt-tests}: Ctrl-C received, stopping test and reporting results collected so far..."
}

# ---------------------------------------------------------------------------
# rt_run_with_progress <name> <step_sec> <outfile> <cmd> [args...]
# Run a command in the background and log progress every step_sec seconds.
# ---------------------------------------------------------------------------
rt_run_with_progress() {
  name=$1
  step=$2
  outfile=$3
  shift 3

  [ -n "$name" ] || name="rt-test"
  case "$step" in ''|*[!0-9]*|0) step=5 ;; esac
  [ -n "$outfile" ] || outfile="/tmp/rt_run_with_progress.out"

  : >"$outfile" 2>/dev/null || true

  "$@" >"$outfile" 2>&1 &
  pid=$!

  case "$pid" in
    ''|*[!0-9]*)
      log_warn "$name: failed to start command (invalid pid='$pid')"
      return 1
      ;;
  esac

  elapsed=0
  while kill -0 "$pid" >/dev/null 2>&1; do
    sleep "$step"
    elapsed=$((elapsed + step))
    log_info "$name: running... ${elapsed}s elapsed"
  done

  wait "$pid"
  return $?
}

# ---------------------------------------------------------------------------
# rt_handle_int
# Interrupt handler for RT wrappers.
# Marks the run interrupted, clears inline heartbeat, and forwards SIGINT to
# the active child when one is known.
# ---------------------------------------------------------------------------
rt_handle_int() {
  RT_INTERRUPTED=1
  export RT_INTERRUPTED

  log_warn "${RT_CUR_TESTNAME:-RTTest}: Ctrl-C received; stopping test and reporting results collected so far..."

  rt_heartbeat_clear >/dev/null 2>&1 || true

  if [ -n "$RT_CUR_BIN_PID" ]; then
    kill -INT "$RT_CUR_BIN_PID" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# rt_cleanup_pipes
# Best-effort cleanup for FIFO/tee based streaming runs.
# ---------------------------------------------------------------------------
rt_cleanup_pipes() {
  if [ -n "$RT_CUR_TEE_PID" ]; then
    kill "$RT_CUR_TEE_PID" 2>/dev/null || true
  fi

  if [ -n "$RT_CUR_FIFO" ]; then
    rm -f "$RT_CUR_FIFO" 2>/dev/null || true
  fi

  RT_CUR_BIN_PID=""
  RT_CUR_TEE_PID=""
  RT_CUR_FIFO=""
}

# ---------------------------------------------------------------------------
# rt_stream_run_json <outfile> <cmd> [args...]
# Stream command output via FIFO into outfile while preserving return code.
# ---------------------------------------------------------------------------
rt_stream_run_json() {
  outfile=$1
  shift

  [ -n "$outfile" ] || return 1
  [ "$#" -gt 0 ] || return 1

  outdir=$(dirname "$outfile")
  mkdir -p "$outdir" 2>/dev/null || true

  fifo="${outfile}.fifo.$$"
  rm -f "$fifo" 2>/dev/null || true
  if ! mkfifo "$fifo"; then
    return 1
  fi

  RT_CUR_FIFO="$fifo"

  tee -a "$outfile" <"$fifo" &
  RT_CUR_TEE_PID=$!

  rt_exec_command "$@" >"$fifo" 2>&1 &
  RT_CUR_BIN_PID=$!

  wait "$RT_CUR_BIN_PID"
  rc=$?

  if [ -n "${RT_CUR_TEE_PID:-}" ]; then
    wait "$RT_CUR_TEE_PID" 2>/dev/null || true
  fi

  rm -f "$fifo" 2>/dev/null || true
  RT_CUR_FIFO=""
  RT_CUR_BIN_PID=""
  RT_CUR_TEE_PID=""

  return "$rc"
}

# rt_log_kernel_rt_status
# Log runtime RT flag, then kernel config if unavailable. Return 0 only when
# enabled, without using the release name as authoritative evidence.
rt_log_kernel_rt_status() {
    local rt_flag rt_config
    rt_flag=$(cat /sys/kernel/realtime 2>/dev/null || true)
    case "$rt_flag" in
        1)
            log_info "PREEMPT_RT enabled, /sys/kernel/realtime=1"
            return 0
            ;;
        0)
            log_warn "PREEMPT_RT inactive, /sys/kernel/realtime=0"
            return 1
            ;;
    esac
    rt_config=$(kernel_config_value CONFIG_PREEMPT_RT 2>/dev/null || true)
    if [ "$rt_config" = CONFIG_PREEMPT_RT=y ]; then
        log_info "CONFIG_PREEMPT_RT=y, runtime flag unavailable"
        return 0
    fi
    log_warn "PREEMPT_RT not confirmed, config=${rt_config:-unavailable}, uname=$(uname -r)"
    return 1
}

# rt_kernel_identity <out-file>
# Collect the PREEMPT_RT identity of the running kernel without trusting the
# release name. Sets RT_ID_CONFIG to the CONFIG_PREEMPT_RT state (y, n,
# absent or unavailable), RT_ID_UTS to 1 when uname -v carries the PREEMPT_RT
# tag that init/Makefile adds to UTS_VERSION, and RT_ID_SYSFS to the value of
# /sys/kernel/realtime, which only kernels with the out-of-tree RT patch set
# provide (absent otherwise). Writes the evidence to <out-file>.
rt_kernel_identity() {
    RT_ID_CONFIG=unavailable
    if kernel_config_source >/dev/null 2>&1; then
        RT_ID_CONFIG=$(kernel_config_state CONFIG_PREEMPT_RT 2>/dev/null) || RT_ID_CONFIG=absent
    fi
    rki_uts=$(uname -v 2>/dev/null || true)
    RT_ID_UTS=0
    case " $rki_uts " in
        *" PREEMPT_RT "*) RT_ID_UTS=1 ;;
    esac
    RT_ID_SYSFS=absent
    if [ -r /sys/kernel/realtime ]; then
        RT_ID_SYSFS=$(tr -d '[:space:]' </sys/kernel/realtime 2>/dev/null)
    fi
    {
        printf 'uname_r=%s\n' "$(uname -r 2>/dev/null)"
        printf 'uname_v=%s\n' "$rki_uts"
        printf 'CONFIG_PREEMPT_RT=%s\n' "$RT_ID_CONFIG"
        printf 'uts_preempt_rt=%s\n' "$RT_ID_UTS"
        printf 'sys_kernel_realtime=%s\n' "$RT_ID_SYSFS"
    } >"$1"
    # shellcheck disable=SC2034 # Consumed by the calling suite.
    RT_ID_UTS_TEXT="$rki_uts"
}

# rt_validate_cpu_masks
# Validate optional RT_CPUS/BG_CPUS against inherited allowed CPUs and ensure
# disjoint explicit masks. No affinity mutation, return 1 for invalid selection.
rt_validate_cpu_masks() {
    local rt_allowed rt_online rt_mask rt_cpu
    [ -n "${RT_CPUS:-}${BG_CPUS:-}" ] || return 0
    command -v taskset >/dev/null 2>&1 || return 1
    rt_allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status)
    [ -n "$rt_allowed" ] || return 1
    rt_online=$(read_first_line /sys/devices/system/cpu/online)
    [ -n "$rt_online" ] || return 1
    if [ -n "${BG_CPUS:-}" ] && [ -z "${BACKGROUND_CMD:-${PERF_RT_BG_CMD:-}}" ]; then
        log_fail "BG_CPUS requires a background command"
        return 1
    fi
    for rt_mask in "${RT_CPUS:-}" "${BG_CPUS:-}"; do
        [ -n "$rt_mask" ] || continue
        printf '%s\n' "$rt_mask" | grep -Eq '^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$' || return 1
        # Bound requested ranges by the runtime mask before any expansion.
        awk -v allowed="$rt_allowed" -v requested="$rt_mask" 'BEGIN {
            n=split(allowed, entries, ",")
            for (i=1; i<=n; i++) {
                k=split(entries[i], endpoints, "-")
                if (endpoints[k]+0 > maximum) maximum=endpoints[k]+0
            }
            n=split(requested, entries, ",")
            for (i=1; i<=n; i++) {
                k=split(entries[i], endpoints, "-")
                if (endpoints[1]+0 > endpoints[k]+0 || endpoints[k]+0 > maximum) exit 1
            }
        }' || return 1
        taskset -c "$rt_mask" sh -c 'true' >/dev/null 2>&1 || return 1
        for rt_cpu in $(expand_cpu_list "$rt_mask"); do
            cpu_in_list "$rt_cpu" "$rt_allowed" || return 1
            cpu_in_list "$rt_cpu" "$rt_online" || return 1
        done
    done
    if [ -n "${RT_CPUS:-}" ] && [ -n "${BG_CPUS:-}" ]; then
        for rt_cpu in $(expand_cpu_list "$RT_CPUS"); do
            if cpu_in_list "$rt_cpu" "$BG_CPUS"; then
                log_fail "RT_CPUS and BG_CPUS overlap at CPU$rt_cpu"
                return 1
            fi
        done
    fi
    log_info "CPU selection: allowed=$rt_allowed RT=${RT_CPUS:-inherited} load=${BG_CPUS:-inherited}"
}

# rt_exec_command <command> [args...]
# Exec the existing command directly unless RT_CPUS requests taskset. Reject
# native affinity flags that could override the requested envelope.
rt_exec_command() {
    if [ -n "${RT_CPUS:-}" ]; then
        for rt_arg in "$@"; do
            case "${RT_CUR_TESTNAME:-}:$rt_arg" in
                OSLat:-c*|OSLat:-C*)
                    echo "RT_CPUS conflicts with OSLat CPU option $rt_arg" >&2
                    return 1
                    ;;
            esac
            case "$rt_arg" in
                -a*|-S|--smp|--affinity*|--cpu-list*)
                    echo "RT_CPUS conflicts with native affinity option $rt_arg" >&2
                    return 1
                    ;;
            esac
        done
        exec taskset -c "$RT_CPUS" "$@"
    fi
    exec "$@"
}

# perf_rt_bg_check
# Require a requested load to remain running through the measurement interval.
# Latch failure for final reporting. No load is a no-op. Return 1 on lost load.
perf_rt_bg_check() {
    [ -n "${PERF_RT_BG_PID:-}" ] || return 0
    if [ -s "$PERF_RT_BG_STATE/status" ] || ! kill -0 "$PERF_RT_BG_PID" 2>/dev/null; then
        if [ "${PERF_RT_BG_FAILED:-0}" = 0 ]; then
            log_fail "Background workload ended before measurement completed, exit=$(cat "$PERF_RT_BG_STATE/status" 2>/dev/null || echo unknown), log=$PERF_RT_BG_LOGFILE"
        fi
        PERF_RT_BG_FAILED=1
        return 1
    fi
    return 0
}

# perf_rt_bg_start <name> <command>
# Start an optional load in a private session. Retain status/log under CWD.
# Return 1 for invalid masks, missing setsid or failed startup. No package install.
perf_rt_bg_start() {
    if [ -n "${PERF_RT_BG_PID:-}" ]; then
        perf_rt_bg_stop || return 1
    fi
    PERF_RT_BG_NAME=${1:-rt-tests}
    PERF_RT_BG_CMD=${2:-}
    PERF_RT_BG_FAILED=0
    PERF_RT_BG_PID=""
    if ! rt_validate_cpu_masks; then
        log_fail "Invalid RT_CPUS/BG_CPUS or unavailable taskset"
        PERF_RT_BG_FAILED=1
        return 1
    fi
    [ -n "$PERF_RT_BG_CMD" ] || return 0
    if ! command -v setsid >/dev/null 2>&1; then
        log_fail "Requested background workload requires image-provided setsid for cleanup"
        PERF_RT_BG_FAILED=1
        return 1
    fi
    PERF_RT_BG_STATE=$(mktemp -d "$PWD/rt-background.XXXXXX") || return 1
    PERF_RT_BG_LOGFILE="$PERF_RT_BG_STATE/workload.log"
    log_info "$PERF_RT_BG_NAME: background log=$PERF_RT_BG_LOGFILE"
    # The session keeper survives command exit so descendants remain owned.
    # shellcheck disable=SC2016
    setsid sh -c '
        state=$1
        mask=$2
        cmd=$3
        trap "exit 0" TERM INT HUP
        printf "%s\n" "$$" >"$state/ready"
        if [ -n "$mask" ]; then
            taskset -c "$mask" sh -c "$cmd"
        else
            sh -c "$cmd"
        fi
        rc=$?
        printf "%s\n" "$rc" >"$state/status"
        while :; do
            sleep 1
        done
    ' sh "$PERF_RT_BG_STATE" "${BG_CPUS:-}" "$PERF_RT_BG_CMD" >"$PERF_RT_BG_LOGFILE" 2>&1 &
    PERF_RT_BG_PID=$!
    sleep 1
    if [ "$(cat "$PERF_RT_BG_STATE/ready" 2>/dev/null)" != "$PERF_RT_BG_PID" ]; then
        log_fail "Background session ownership could not be confirmed"
        PERF_RT_BG_FAILED=1
        perf_rt_bg_stop
        return 1
    fi
    if ! perf_rt_bg_check; then
        perf_rt_bg_stop
        return 1
    fi
    return 0
}

# perf_rt_bg_stop
# Latch premature completion and terminate only the owned session, including
# descendants. Keep logs/status for the verdict and repeated calls harmless.
perf_rt_bg_stop() {
    local rt_stop_pid rt_stop_tick
    [ -n "${PERF_RT_BG_PID:-}" ] || return 0
    perf_rt_bg_check || true
    rt_stop_pid=$PERF_RT_BG_PID
    case "$rt_stop_pid" in
        ''|*[!0-9]*|0|1)
            PERF_RT_BG_FAILED=1
            return 1
            ;;
    esac
    kill -s TERM -- "-$rt_stop_pid" 2>/dev/null || true
    rt_stop_tick=0
    while bounded_timeout_pid_running "$rt_stop_pid" 1 && [ "$rt_stop_tick" -lt 3 ]; do
        sleep 1
        rt_stop_tick=$((rt_stop_tick + 1))
    done
    kill -s KILL -- "-$rt_stop_pid" 2>/dev/null || true
    rt_stop_tick=0
    while bounded_timeout_pid_running "$rt_stop_pid" 1 && [ "$rt_stop_tick" -lt 3 ]; do
        sleep 1
        rt_stop_tick=$((rt_stop_tick + 1))
    done
    if ! bounded_timeout_pid_running "$rt_stop_pid"; then
        wait "$rt_stop_pid" 2>/dev/null || true
    fi
    if bounded_timeout_pid_running "$rt_stop_pid" 1; then
        PERF_RT_BG_FAILED=1
        log_fail "Background session PID=$rt_stop_pid remains active after bounded cleanup, log=$PERF_RT_BG_LOGFILE"
        return 1
    fi
    PERF_RT_BG_PID=""
    return 0
}

# ---------------------------------------------------------------------------
# rt_check_clock_sanity <testname>
# Best-effort clock sanity check.
# ---------------------------------------------------------------------------
rt_check_clock_sanity() {
  testname=$1
  [ -n "$testname" ] || testname="RTTest"

  log_info "Ensuring system clock is reasonable before $testname..."
  if command -v ensure_reasonable_clock >/dev/null 2>&1; then
    if ! ensure_reasonable_clock; then
      log_error "Clock is not reasonable; $testname results may be impacted."
      return 1
    fi
    return 0
  fi

  log_info "ensure_reasonable_clock() not available, continuing without clock sanity check."
  return 0
}

# ---------------------------------------------------------------------------
# rt_fmt_num <value>
# Normalize numeric values for KPI output.
# - Integers are emitted unchanged.
# - Floating-point values are rounded to 3 decimals.
# - Trailing zeros and trailing decimal point are removed.
# - Non-numeric input is returned as-is.
# ---------------------------------------------------------------------------
rt_fmt_num() {
  v=$1

  [ -n "$v" ] || {
    echo ""
    return 0
  }

  printf '%s\n' "$v" | awk '
    function trim(x) {
      sub(/0+$/, "", x)
      sub(/\.$/, "", x)
      return x
    }
    {
      if ($0 ~ /^-?[0-9]+$/) {
        print $0
        exit
      }
      if ($0 ~ /^-?[0-9]+(\.[0-9]+)?$/) {
        x=sprintf("%.3f", $0)
        print trim(x)
        exit
      }
      print $0
    }
  '
}

# ---------------------------------------------------------------------------
# rt_aggregate_iter_latencies <prefix> <iter_kpi_file>
# Aggregate iteration-prefixed latency KPI lines across all iterations.
# ---------------------------------------------------------------------------
rt_aggregate_iter_latencies() {
  prefix=$1
  infile=$2

  [ -n "$prefix" ] || return 1
  [ -n "$infile" ] || return 1
  [ -r "$infile" ] || return 1

  awk -v pfx="$prefix" '
    function isnum(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }

    BEGIN {
      min_min=""; min_max=""; min_sum=0; min_n=0
      avg_min=""; avg_max=""; avg_sum=0; avg_n=0
      max_min=""; max_max=""; max_sum=0; max_n=0
      worst_max=""; worst_tid=""
    }

    /^iteration-[0-9]+-t[0-9]+-(min|avg|max)-latency[[:space:]]+pass[[:space:]]+/ {
      key=$1
      sub(/^iteration-[0-9]+-/, "", key)

      tid=key
      sub(/-.*$/, "", tid)

      metric=key
      sub(/^t[0-9]+-/, "", metric)

      val=$3
      if (!isnum(val))
        next

      if (metric == "min-latency") {
        if (min_min == "" || (val + 0) < (min_min + 0))
          min_min=val
        if (min_max == "" || (val + 0) > (min_max + 0))
          min_max=val
        min_sum += (val + 0)
        min_n++
      } else if (metric == "avg-latency") {
        if (avg_min == "" || (val + 0) < (avg_min + 0))
          avg_min=val
        if (avg_max == "" || (val + 0) > (avg_max + 0))
          avg_max=val
        avg_sum += (val + 0)
        avg_n++
      } else if (metric == "max-latency") {
        if (max_min == "" || (val + 0) < (max_min + 0))
          max_min=val
        if (max_max == "" || (val + 0) > (max_max + 0))
          max_max=val
        max_sum += (val + 0)
        max_n++

        if (worst_max == "" || (val + 0) > (worst_max + 0)) {
          worst_max=val
          worst_tid=tid
        }
      }
    }

    END {
      if (min_n > 0) {
        printf "%s-all-min-latency-min pass %s us\n", pfx, min_min
        printf "%s-all-min-latency-mean pass %.6f us\n", pfx, (min_sum / min_n)
        printf "%s-all-min-latency-max pass %s us\n", pfx, min_max
      }
      if (avg_n > 0) {
        printf "%s-all-avg-latency-min pass %s us\n", pfx, avg_min
        printf "%s-all-avg-latency-mean pass %.6f us\n", pfx, (avg_sum / avg_n)
        printf "%s-all-avg-latency-max pass %s us\n", pfx, avg_max
      }
      if (max_n > 0) {
        printf "%s-all-max-latency-min pass %s us\n", pfx, max_min
        printf "%s-all-max-latency-mean pass %.6f us\n", pfx, (max_sum / max_n)
        printf "%s-all-max-latency-max pass %s us\n", pfx, max_max
      }
      if (worst_tid != "" && worst_max != "") {
        printf "%s-worst-thread-max-latency pass %s us\n", pfx, worst_max
        sub(/^t/, "", worst_tid)
        printf "%s-worst-thread-id pass %s id\n", pfx, worst_tid
      }
    }
  ' "$infile" 2>/dev/null | while IFS= read -r line; do
    kpi=$(printf '%s\n' "$line" | awk '{print $1}')
    stat=$(printf '%s\n' "$line" | awk '{print $2}')
    num=$(printf '%s\n' "$line" | awk '{print $3}')
    unit=$(printf '%s\n' "$line" | awk '{print $4}')

    if [ -n "$kpi" ] && [ "$stat" = "pass" ] && [ -n "$num" ] && [ -n "$unit" ]; then
      num2=$(rt_fmt_num "$num")
      printf '%s pass %s %s\n' "$kpi" "$num2" "$unit"
    else
      printf '%s\n' "$line"
    fi
  done
}

# ---------------------------------------------------------------------------
# rt_aggregate_iter_latencies_per_thread <prefix> <iter_kpi_file>
# Aggregate iteration-prefixed latency KPI lines per thread across iterations.
# ---------------------------------------------------------------------------
rt_aggregate_iter_latencies_per_thread() {
  prefix=$1
  infile=$2

  [ -n "$prefix" ] || return 1
  [ -n "$infile" ] || return 1
  [ -r "$infile" ] || return 1

  awk -v pfx="$prefix" '
    function isnum(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }

    /^iteration-[0-9]+-t[0-9]+-(min|avg|max)-latency[[:space:]]+pass[[:space:]]+/ {
      key=$1
      sub(/^iteration-[0-9]+-/, "", key)

      tid=key
      sub(/-.*$/, "", tid)

      metric=key
      sub(/^t[0-9]+-/, "", metric)

      val=$3
      if (!isnum(val))
        next

      idx=tid "|" metric

      if (!(idx in seen)) {
        seen[idx]=1
        minv[idx]=val
        maxv[idx]=val
        sumv[idx]=(val + 0)
        cntv[idx]=1
        order[++nidx]=idx
      } else {
        if ((val + 0) < (minv[idx] + 0))
          minv[idx]=val
        if ((val + 0) > (maxv[idx] + 0))
          maxv[idx]=val
        sumv[idx]+=(val + 0)
        cntv[idx]++
      }
    }

    END {
      for (i=1; i<=nidx; i++) {
        idx=order[i]
        split(idx, parts, /\|/)
        tid=parts[1]
        metric=parts[2]

        printf "%s-%s-%s-min pass %s us\n", pfx, tid, metric, minv[idx]
        printf "%s-%s-%s-mean pass %.6f us\n", pfx, tid, metric, (sumv[idx] / cntv[idx])
        printf "%s-%s-%s-max pass %s us\n", pfx, tid, metric, maxv[idx]
      }
    }
  ' "$infile" 2>/dev/null | while IFS= read -r line; do
    kpi=$(printf '%s\n' "$line" | awk '{print $1}')
    stat=$(printf '%s\n' "$line" | awk '{print $2}')
    num=$(printf '%s\n' "$line" | awk '{print $3}')
    unit=$(printf '%s\n' "$line" | awk '{print $4}')

    if [ -n "$kpi" ] && [ "$stat" = "pass" ] && [ -n "$num" ] && [ -n "$unit" ]; then
      num2=$(rt_fmt_num "$num")
      printf '%s pass %s %s\n' "$kpi" "$num2" "$unit"
    else
      printf '%s\n' "$line"
    fi
  done
}

# ---------------------------------------------------------------------------
# rt_require_duration_seconds <testname> <duration_string>
# Convert a wrapper duration string to integer seconds.
# Logs FAIL and returns 1 for invalid values.
# ---------------------------------------------------------------------------
rt_require_duration_seconds() {
  testname=$1
  duration_str=$2

  duration_secs=$(rt_duration_to_seconds "$duration_str" 2>/dev/null)

  case "$duration_secs" in
    ''|*[!0-9]*|0)
      log_fail "$testname: invalid duration '$duration_str'"
      return 1
      ;;
  esac

  printf '%s\n' "$duration_secs"
  return 0
}

# ---------------------------------------------------------------------------
# perf_parse_rt_tests_json <testname> <json_file>
# Parse rt-tests style JSON output and emit KPI lines.
# ---------------------------------------------------------------------------
perf_parse_rt_tests_json() {
  testname=$1
  jsonfile=$2

  [ -n "$testname" ] || return 1
  [ -n "$jsonfile" ] || return 1
  [ -r "$jsonfile" ] || return 1

  rt_json_get_top_num() {
    key=$1
    awk -v k="$key" '
      {
        s=$0
        while (match(s, "\"" k "\"[[:space:]]*:[[:space:]]*\"?-?[0-9]+(\\.[0-9]+)?\"?")) {
          m=substr(s, RSTART, RLENGTH)
          sub(/.*:[[:space:]]*\"?/, "", m)
          sub(/\"?$/, "", m)
          print m
          exit
        }
      }
    ' "$jsonfile" 2>/dev/null | head -n 1
  }

  printed=0

  thread_lines=$(
    awk '
      function brace_delta(s, t,o,c) {
        t=s; o=gsub(/\{/, "", t)
        t=s; c=gsub(/\}/, "", t)
        return (o - c)
      }

      function extract_tid(line, t) {
        t=line
        sub(/^[[:space:]]*"/, "", t)
        sub(/".*$/, "", t)
        return t
      }

      function extract_num(line, m) {
        if (match(line, /:[[:space:]]*-?[0-9]+(\.[0-9]+)?/)) {
          m=substr(line, RSTART, RLENGTH)
          sub(/^:[[:space:]]*/, "", m)
          gsub(/[[:space:]]/, "", m)
          return m
        }
        return ""
      }

      BEGIN {
        in_thread=0
        thread_depth=0
        in_tid=0
        tid=""
        tid_depth=0
        in_recv=0
        recv_depth=0
        min=""
        avg=""
        max=""
      }

      {
        line=$0
        gsub(/\r/, "", line)

        if (!in_thread) {
          if (match(line, /"thread"[[:space:]]*:[[:space:]]*\{/)) {
            in_thread=1
            s=substr(line, RSTART)
            b=index(s, "{")
            if (b > 0) {
              chunk=substr(s, b)
              thread_depth = brace_delta(chunk)
            } else {
              thread_depth = 1
            }
          }
          next
        }

        thread_depth += brace_delta(line)

        if (!in_tid && match(line, /^[[:space:]]*"[0-9][0-9]*"[[:space:]]*:[[:space:]]*\{/)) {
          tid = extract_tid(line)
          min=""; avg=""; max=""
          in_tid=1

          s3=line
          b3=index(s3, "{")
          if (b3 > 0) {
            chunk3=substr(s3, b3)
            tid_depth = brace_delta(chunk3)
          } else {
            tid_depth = 1
          }

          in_recv=0
          recv_depth=0
          next
        }

        if (in_tid) {
          tid_depth += brace_delta(line)

          if (!in_recv && match(line, /"receiver"[[:space:]]*:[[:space:]]*\{/)) {
            in_recv=1
            s2=substr(line, RSTART)
            b2=index(s2, "{")
            if (b2 > 0) {
              chunk2=substr(s2, b2)
              recv_depth = brace_delta(chunk2)
            } else {
              recv_depth = 1
            }
            next
          }

          if (in_recv) {
            if (min=="" && line ~ /"min"[[:space:]]*:/) { n=extract_num(line); if (n!="") min=n }
            else if (avg=="" && line ~ /"avg"[[:space:]]*:/) { n=extract_num(line); if (n!="") avg=n }
            else if (max=="" && line ~ /"max"[[:space:]]*:/) { n=extract_num(line); if (n!="") max=n }

            recv_depth += brace_delta(line)
            if (recv_depth <= 0) {
              in_recv=0
              recv_depth=0
            }
          } else {
            if (min=="" && line ~ /^[[:space:]]*"min"[[:space:]]*:/) { n=extract_num(line); if (n!="") min=n }
            else if (avg=="" && line ~ /^[[:space:]]*"avg"[[:space:]]*:/) { n=extract_num(line); if (n!="") avg=n }
            else if (max=="" && line ~ /^[[:space:]]*"max"[[:space:]]*:/) { n=extract_num(line); if (n!="") max=n }
          }

          if (tid_depth <= 0) {
            if (tid != "") {
              if (min != "") printf "t%s-min-latency pass %s us\n", tid, min
              if (avg != "") printf "t%s-avg-latency pass %s us\n", tid, avg
              if (max != "") printf "t%s-max-latency pass %s us\n", tid, max
            }
            in_tid=0
            tid=""
            tid_depth=0
            in_recv=0
            recv_depth=0
            min=""; avg=""; max=""
          }
        }

        if (thread_depth <= 0) {
          exit
        }
      }
    ' "$jsonfile" 2>/dev/null
  )

  if [ -n "$thread_lines" ]; then
    printf '%s\n' "$thread_lines"
    printed=1
  fi

  if [ "$printed" -ne 1 ] 2>/dev/null; then
    one=$(
      tr '\n' ' ' <"$jsonfile" 2>/dev/null | awk '
        function getnum(s, key, m) {
          if (match(s, "\"" key "\"[[:space:]]*:[[:space:]]*\"?-?[0-9]+(\\.[0-9]+)?\"?")) {
            m=substr(s, RSTART, RLENGTH)
            sub(/.*:[[:space:]]*\"?/, "", m)
            sub(/\"?$/, "", m)
            return m
          }
          return ""
        }
        {
          s=$0
          min=getnum(s, "min")
          avg=getnum(s, "avg")
          max=getnum(s, "max")
          if (min!="" || avg!="" || max!="") {
            print "0|" min "|" avg "|" max
            exit
          }
        }
      ' 2>/dev/null
    )

    if [ -n "$one" ]; then
      tid=$(printf '%s' "$one" | awk -F'|' '{print $1}')
      min=$(printf '%s' "$one" | awk -F'|' '{print $2}')
      avg=$(printf '%s' "$one" | awk -F'|' '{print $3}')
      max=$(printf '%s' "$one" | awk -F'|' '{print $4}')
      [ -n "$min" ] && echo "t${tid}-min-latency pass ${min} us"
      [ -n "$avg" ] && echo "t${tid}-avg-latency pass ${avg} us"
      [ -n "$max" ] && echo "t${tid}-max-latency pass ${max} us"
    fi
  fi

  inv=$(rt_json_get_top_num inversion)
  [ -n "$inv" ] && echo "inversion pass ${inv} count"

  rc=$(rt_json_get_top_num return_code)
  [ -n "$rc" ] || rc=$(rt_json_get_top_num return)

  PERF_RT_RETURN_CODE="${rc:-}"
  export PERF_RT_RETURN_CODE

  case "$rc" in
    0|0.0)
      echo "${testname}-ok pass 1 ok"
      echo "${testname}-rc pass 0 rc"
      echo "$testname pass"
      ;;
    *)
      echo "${testname}-ok pass 0 ok"
      if [ -n "$rc" ]; then
        echo "${testname}-rc pass ${rc} rc"
      else
        echo "${testname}-rc pass -1 rc"
      fi
      echo "$testname fail"
      ;;
  esac

  return 0
}

# ---------------------------------------------------------------------------
# rt_require_common_tools <tool> [tool...]
# Check that all requested tools are available.
# ---------------------------------------------------------------------------
rt_require_common_tools() {
  if command -v check_dependencies >/dev/null 2>&1; then
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies "$@"; then
      return 1
    fi
    return 0
  fi

  for rt_tool in "$@"; do
    if ! command -v "$rt_tool" >/dev/null 2>&1; then
      return 1
    fi
  done

  return 0
}

# ---------------------------------------------------------------------------
# rt_require_json_helpers
# Ensure the JSON parser and latency aggregate helpers exist.
# ---------------------------------------------------------------------------
rt_require_json_helpers() {
  if ! command -v perf_parse_rt_tests_json >/dev/null 2>&1; then
    log_skip "RT helper missing: perf_parse_rt_tests_json"
    return 1
  fi

  if ! command -v rt_aggregate_iter_latencies >/dev/null 2>&1; then
    log_skip "RT helper missing: rt_aggregate_iter_latencies"
    return 1
  fi

  if ! command -v rt_aggregate_iter_latencies_per_thread >/dev/null 2>&1; then
    log_skip "RT helper missing: rt_aggregate_iter_latencies_per_thread"
    return 1
  fi

  return 0
}

# ---------------------------------------------------------------------------
# rt_require_stream_helpers
# Ensure streaming helper exists.
# ---------------------------------------------------------------------------
rt_require_stream_helpers() {
  if ! command -v rt_stream_run_json >/dev/null 2>&1; then
    log_skip "RT helper missing: rt_stream_run_json"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# rt_normalize_common_params
# Normalize common wrapper environment variables to safe defaults.
# ---------------------------------------------------------------------------
rt_normalize_common_params() {
  case "${INTERVAL:-}" in ''|*[!0-9]*) INTERVAL=1000 ;; esac
  case "${STEP:-}" in ''|*[!0-9]*) STEP=500 ;; esac
  case "${THREADS:-}" in ''|*[!0-9]*) THREADS=1 ;; esac
  case "${ITERATIONS:-}" in ''|*[!0-9]*|0) ITERATIONS=1 ;; esac
  case "${PROGRESS_EVERY:-}" in ''|*[!0-9]*|0) PROGRESS_EVERY=1 ;; esac
  case "${HEARTBEAT_SEC:-}" in ''|*[!0-9]*|0) HEARTBEAT_SEC=10 ;; esac
  case "${USER_BASELINE:-}" in '' ) ;; *[!0-9.]* ) USER_BASELINE="" ;; esac

  if [ "$THREADS" -eq 0 ] 2>/dev/null; then
    if command -v nproc >/dev/null 2>&1; then
      THREADS=$(nproc 2>/dev/null || echo 0)
    else
      THREADS=0
    fi
    case "$THREADS" in ''|*[!0-9]*|0) THREADS=1 ;; esac
  fi

  export INTERVAL STEP THREADS ITERATIONS PROGRESS_EVERY HEARTBEAT_SEC USER_BASELINE
  return 0
}

# ---------------------------------------------------------------------------
# rt_resolve_binary <binary-name> <explicit-path>
# Resolve a binary path either from an explicit path or PATH lookup.
# ---------------------------------------------------------------------------
rt_resolve_binary() {
  bin_name=$1
  explicit_bin=$2

  if [ -n "$explicit_bin" ]; then
    if [ -x "$explicit_bin" ]; then
      printf '%s\n' "$explicit_bin"
      return 0
    fi
    return 1
  fi

  if command -v "$bin_name" >/dev/null 2>&1; then
    resolved_bin=$(command -v "$bin_name" 2>/dev/null || echo "")
    if [ -n "$resolved_bin" ] && [ -x "$resolved_bin" ]; then
      printf '%s\n' "$resolved_bin"
      return 0
    fi
  fi

  return 1
}

# ---------------------------------------------------------------------------
# rt_prepare_output_layout <outdir> <result_txt> [extra files...]
# Create output directories and truncate result/log files.
# ---------------------------------------------------------------------------
rt_prepare_output_layout() {
  rt_out_dir=$1
  rt_result_txt=$2
  shift 2

  if [ -n "$rt_out_dir" ]; then
    mkdir -p "$rt_out_dir" 2>/dev/null || true
  fi

  if [ -n "$rt_result_txt" ]; then
    mkdir -p "$(dirname "$rt_result_txt")" 2>/dev/null || true
    : >"$rt_result_txt" 2>/dev/null || true
  fi

  while [ "$#" -gt 0 ]; do
    rt_file=$1
    shift
    if [ -n "$rt_file" ]; then
      mkdir -p "$(dirname "$rt_file")" 2>/dev/null || true
      : >"$rt_file" 2>/dev/null || true
    fi
  done

  return 0
}

# ---------------------------------------------------------------------------
# rt_log_common_runtime_env <testname> <binary-path>
# Emit common environment and runtime metadata for debugging.
# ---------------------------------------------------------------------------
rt_log_common_runtime_env() {
  testname=$1
  rt_bin=$2

  [ -n "$testname" ] || testname="RTTest"

  if command -v rt_log_kernel_rt_status >/dev/null 2>&1; then
    rt_log_kernel_rt_status || true
  fi

  log_info "$testname: uname -a: $(uname -a 2>/dev/null || echo n/a)"
  log_info "$testname: sched_rt_runtime_us=$(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null || echo n/a)"
  log_info "$testname: sched_rt_period_us=$(cat /proc/sys/kernel/sched_rt_period_us 2>/dev/null || echo n/a)"

  rt_memlock_line=$(awk '
    $1=="Max" && $2=="locked" && $3=="memory" {
      soft=$4; hard=$5; unit=$6
      if (soft=="" || hard=="") print "n/a"
      else printf("%s/%s %s\n", soft, hard, unit)
      exit
    }
  ' /proc/self/limits 2>/dev/null)

  [ -n "$rt_memlock_line" ] || rt_memlock_line="n/a"
  log_info "$testname: memlock(soft/hard)=$rt_memlock_line"

  if command -v nproc >/dev/null 2>&1; then
    log_info "$testname: nproc=$(nproc 2>/dev/null || echo n/a)"
  else
    log_info "$testname: nproc=n/a"
  fi

  log_info "$testname: cpu_online=$(cat /sys/devices/system/cpu/online 2>/dev/null || echo n/a)"
  for rt_policy in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$rt_policy" ] || continue
    log_info "${rt_policy##*/}: governor=$(cat "$rt_policy/scaling_governor" 2>/dev/null || echo unavailable) min=$(cat "$rt_policy/scaling_min_freq" 2>/dev/null || echo unavailable) max=$(cat "$rt_policy/scaling_max_freq" 2>/dev/null || echo unavailable)"
  done
  for rt_setting in /sys/devices/system/clocksource/clocksource0/current_clocksource /proc/sys/kernel/timer_migration /sys/devices/system/cpu/cpuidle/current_driver /sys/devices/system/cpu/cpuidle/current_governor_ro; do
    [ -r "$rt_setting" ] || continue
    log_info "$rt_setting=$(cat "$rt_setting")"
  done

  if [ -n "$rt_bin" ]; then
    log_info "$testname: BIN=$rt_bin"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# rt_start_heartbeat <testname> <heartbeat-sec>
# Start background heartbeat progress reporting.
# Prefer writing inline progress to /dev/tty when available.
# Otherwise stay silent and rely on the final completion line.
# ---------------------------------------------------------------------------
rt_start_heartbeat() {
  testname=$1
  heartbeat_sec=$2

  [ -n "$testname" ] || testname="RTTest"
  case "$heartbeat_sec" in ''|*[!0-9]*|0) heartbeat_sec=10 ;; esac

  rt_stop_heartbeat >/dev/null 2>&1 || true

  RT_HEARTBEAT_INLINE=0
  RT_HEARTBEAT_TTY=""
  if [ -c /dev/tty ] && [ -w /dev/tty ]; then
    RT_HEARTBEAT_INLINE=1
    RT_HEARTBEAT_TTY="/dev/tty"
  fi
  export RT_HEARTBEAT_INLINE RT_HEARTBEAT_TTY

  (
    elapsed=0
    while :; do
      sleep "$heartbeat_sec"
      elapsed=$((elapsed + heartbeat_sec))

      if [ "${RT_HEARTBEAT_INLINE:-0}" -eq 1 ] 2>/dev/null && [ -n "${RT_HEARTBEAT_TTY:-}" ]; then
        printf '\r[INFO] %s: elapsed %ss' "$testname" "$elapsed" >"$RT_HEARTBEAT_TTY"
      fi
    done
  ) &
  RT_HEARTBEAT_PID=$!
  export RT_HEARTBEAT_PID
  return 0
}

# ---------------------------------------------------------------------------
# rt_stop_heartbeat
# Stop heartbeat progress reporting.
# ---------------------------------------------------------------------------
rt_stop_heartbeat() {
  if [ -n "${RT_HEARTBEAT_PID:-}" ]; then
    kill "$RT_HEARTBEAT_PID" 2>/dev/null || true
    wait "$RT_HEARTBEAT_PID" 2>/dev/null || true
  fi
 
  if [ "${RT_HEARTBEAT_INLINE:-0}" -eq 1 ] 2>/dev/null && [ -n "${RT_HEARTBEAT_TTY:-}" ]; then
    printf '\n' >"$RT_HEARTBEAT_TTY"
  fi
 
  RT_HEARTBEAT_PID=""
  RT_HEARTBEAT_INLINE=0
  RT_HEARTBEAT_TTY=""
  export RT_HEARTBEAT_PID RT_HEARTBEAT_INLINE RT_HEARTBEAT_TTY
  return 0
}

# ---------------------------------------------------------------------------
# rt_heartbeat_render <testname> <elapsed-sec>
# Render a single-line elapsed timer to /dev/tty when available.
# ---------------------------------------------------------------------------
rt_heartbeat_render() {
  testname=$1
  elapsed=$2

  if [ -c /dev/tty ] && [ -w /dev/tty ]; then
    printf '\r[INFO] %s: elapsed %ss' "$testname" "$elapsed" > /dev/tty
  fi
}

# ---------------------------------------------------------------------------
# rt_heartbeat_clear
# Clear the single-line elapsed timer from /dev/tty when available.
# ---------------------------------------------------------------------------
rt_heartbeat_clear() {
  if [ -c /dev/tty ] && [ -w /dev/tty ]; then
    printf '\n' > /dev/tty
  fi
}

# ---------------------------------------------------------------------------
# rt_run_and_capture <testname> <heartbeat-sec> <stdoutlog> <cmd> [args...]
# Run a command, capture stdout/stderr to stdoutlog, and preserve exit status.
# ---------------------------------------------------------------------------
rt_run_and_capture() {
  testname=$1
  heartbeat_sec=$2
  stdoutlog=$3
  shift 3

  RT_RUN_RC=1
  RT_RUN_STDOUTLOG="$stdoutlog"
  export RT_RUN_RC RT_RUN_STDOUTLOG

  [ -n "$testname" ] || testname="RTTest"
  case "$heartbeat_sec" in
    ''|*[!0-9]*|0)
      heartbeat_sec=10
      ;;
  esac
  [ -n "$stdoutlog" ] || return 1
  [ "$#" -gt 0 ] || return 1

  mkdir -p "$(dirname "$stdoutlog")" 2>/dev/null || true
  : >"$stdoutlog" 2>/dev/null || true

  RT_CUR_TESTNAME="$testname"
  export RT_CUR_TESTNAME

  start_ts=$(rt_now_seconds)

  rt_exec_command "$@" >"$stdoutlog" 2>&1 &
  run_pid=$!
  RT_CUR_BIN_PID="$run_pid"
  export RT_CUR_BIN_PID

  case "$run_pid" in
    ''|*[!0-9]*)
      log_fail "$testname: failed to start test binary"
      RT_RUN_RC=1
      RT_CUR_BIN_PID=""
      export RT_RUN_RC RT_CUR_BIN_PID
      return 1
      ;;
  esac

  while kill -0 "$run_pid" 2>/dev/null; do
    perf_rt_bg_check || true
    sleep "$heartbeat_sec"
    if kill -0 "$run_pid" 2>/dev/null; then
      now_ts=$(rt_now_seconds)
      if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$now_ts" -ge "$start_ts" ] 2>/dev/null; then
        elapsed=$((now_ts - start_ts))
        rt_heartbeat_render "$testname" "$elapsed"
      fi
    fi
  done

  wait "$run_pid"
  RT_RUN_RC=$?
  export RT_RUN_RC

  end_ts=$(rt_now_seconds)
  rt_heartbeat_clear

  RT_CUR_BIN_PID=""
  export RT_CUR_BIN_PID

  if [ -n "${RT_RUN_TARGET_DURATION_SECS:-}" ]; then
    log_info "$testname: completed requested duration ${RT_RUN_TARGET_DURATION_SECS}s"

    if [ "${VERBOSE:-0}" -eq 1 ] 2>/dev/null && \
       [ "$start_ts" -gt 0 ] 2>/dev/null && \
       [ "$end_ts" -ge "$start_ts" ] 2>/dev/null; then
      elapsed=$((end_ts - start_ts))
      log_info "$testname: actual elapsed ${elapsed}s"
    fi
  else
    if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$end_ts" -ge "$start_ts" ] 2>/dev/null; then
      elapsed=$((end_ts - start_ts))
      log_info "$testname: completed after ${elapsed}s"
    fi
  fi

  if [ "$RT_RUN_RC" -ne 0 ] 2>/dev/null; then
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# rt_run_json_iteration <testname> <heartbeat-sec> <stdoutlog> <jsonfile> <cmd> [args...]
# Runs a single RT test iteration directly, emits heartbeat progress while the
# binary is alive, and exports:
# RT_RUN_RC
# RT_RUN_JSON_OK
# RT_RUN_STDOUTLOG
# RT_RUN_JSONFILE
# Supports Ctrl-C via rt_handle_int().
# ---------------------------------------------------------------------------
rt_run_json_iteration() {
  testname=$1
  heartbeat_sec=$2
  stdoutlog=$3
  jsonfile=$4
  shift 4

  RT_RUN_RC=1
  RT_RUN_JSON_OK=0
  RT_RUN_STDOUTLOG="$stdoutlog"
  RT_RUN_JSONFILE="$jsonfile"
  export RT_RUN_RC RT_RUN_JSON_OK RT_RUN_STDOUTLOG RT_RUN_JSONFILE

  [ -n "$testname" ] || testname="RTTest"

  case "$heartbeat_sec" in
    ''|*[!0-9]*|0)
      heartbeat_sec=10
      ;;
  esac

  [ -n "$stdoutlog" ] || return 1
  [ -n "$jsonfile" ] || return 1
  rm -f "$jsonfile" || return 1
  [ "$#" -gt 0 ] || return 1

  mkdir -p "$(dirname "$stdoutlog")" 2>/dev/null || true
  mkdir -p "$(dirname "$jsonfile")" 2>/dev/null || true
  : >"$stdoutlog" 2>/dev/null || true

  RT_CUR_TESTNAME="$testname"
  export RT_CUR_TESTNAME

  start_ts=$(rt_now_seconds)

  rt_exec_command "$@" >"$stdoutlog" 2>&1 &
  run_pid=$!
  RT_CUR_BIN_PID="$run_pid"
  export RT_CUR_BIN_PID

  case "$run_pid" in
    ''|*[!0-9]*)
      log_fail "$testname: failed to start test binary"
      RT_RUN_RC=1
      RT_CUR_BIN_PID=""
      export RT_RUN_RC RT_CUR_BIN_PID
      return 1
      ;;
  esac

  while kill -0 "$run_pid" 2>/dev/null; do
    perf_rt_bg_check || true
    sleep "$heartbeat_sec"
    if kill -0 "$run_pid" 2>/dev/null; then
      now_ts=$(rt_now_seconds)
      if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$now_ts" -ge "$start_ts" ] 2>/dev/null; then
        elapsed=$((now_ts - start_ts))
        rt_heartbeat_render "$testname" "$elapsed"
      fi
    fi
  done

  wait "$run_pid"
  RT_RUN_RC=$?
  export RT_RUN_RC

  end_ts=$(rt_now_seconds)
  rt_heartbeat_clear

  RT_CUR_BIN_PID=""
  export RT_CUR_BIN_PID

  if [ -n "${RT_RUN_TARGET_DURATION_SECS:-}" ]; then
    log_info "$testname: completed requested duration ${RT_RUN_TARGET_DURATION_SECS}s"

    if [ "${VERBOSE:-0}" -eq 1 ] 2>/dev/null && \
       [ "$start_ts" -gt 0 ] 2>/dev/null && \
       [ "$end_ts" -ge "$start_ts" ] 2>/dev/null; then
      elapsed=$((end_ts - start_ts))
      log_info "$testname: actual elapsed ${elapsed}s"
    fi
  else
    if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$end_ts" -ge "$start_ts" ] 2>/dev/null; then
      elapsed=$((end_ts - start_ts))
      log_info "$testname: completed after ${elapsed}s"
    fi
  fi

  if [ -r "$jsonfile" ]; then
    RT_RUN_JSON_OK=1
  else
    RT_RUN_JSON_OK=0
  fi
  export RT_RUN_JSON_OK

  if [ "$RT_RUN_RC" -ne 0 ] 2>/dev/null; then
    return 1
  fi

  if [ "$RT_RUN_JSON_OK" -ne 1 ] 2>/dev/null; then
    return 1
  fi

  return 0
}

# ---------------------------------------------------------------------------
# rt_run_streaming_iteration <testname> <heartbeat-sec> <stdoutlog> <jsonfile> <cmd> [args...]
# Run a JSON-producing test iteration with live streamed output.
# ---------------------------------------------------------------------------
rt_run_streaming_iteration() {
  testname=$1
  heartbeat_sec=$2
  stdoutlog=$3
  jsonfile=$4
  shift 4

  RT_RUN_RC=1
  RT_RUN_JSON_OK=0
  RT_RUN_STDOUTLOG="$stdoutlog"
  RT_RUN_JSONFILE="$jsonfile"
  export RT_RUN_RC RT_RUN_JSON_OK RT_RUN_STDOUTLOG RT_RUN_JSONFILE

  [ -n "$testname" ] || testname="RTTest"
  case "$heartbeat_sec" in ''|*[!0-9]*|0) heartbeat_sec=10 ;; esac
  [ -n "$stdoutlog" ] || return 1
  [ -n "$jsonfile" ] || return 1
  rm -f "$jsonfile" || return 1
  [ "$#" -gt 0 ] || return 1

  mkdir -p "$(dirname "$stdoutlog")" 2>/dev/null || true
  mkdir -p "$(dirname "$jsonfile")" 2>/dev/null || true
  : >"$stdoutlog" 2>/dev/null || true

  RT_CUR_TESTNAME="$testname"
  export RT_CUR_TESTNAME

  rt_stream_run_json "$stdoutlog" "$@" &
  run_pid=$!

  case "$run_pid" in
    ''|*[!0-9]*)
      log_fail "$testname: failed to start streaming test helper"
      return 1
      ;;
  esac

  start_ts=$(rt_now_seconds)

  rt_start_heartbeat "$testname" "$heartbeat_sec"
  while kill -0 "$run_pid" 2>/dev/null; do
    perf_rt_bg_check || true
    sleep 1
  done

  wait "$run_pid"
  RT_RUN_RC=$?
  export RT_RUN_RC
  end_ts=$(rt_now_seconds)
  rt_stop_heartbeat

  if [ "$start_ts" -gt 0 ] 2>/dev/null && [ "$end_ts" -ge "$start_ts" ] 2>/dev/null; then
    elapsed=$((end_ts - start_ts))
    log_info "$testname: completed after ${elapsed}s"
  fi

  if [ -r "$jsonfile" ]; then
    RT_RUN_JSON_OK=1
  else
    RT_RUN_JSON_OK=0
  fi
  export RT_RUN_JSON_OK

  if [ "$RT_RUN_RC" -ne 0 ] 2>/dev/null; then
    return 1
  fi
  if [ "$RT_RUN_JSON_OK" -ne 1 ] 2>/dev/null; then
    return 1
  fi
  return 0
}

rt_run_json_iteration_streaming() {
  rt_run_streaming_iteration "$@"
}

# ---------------------------------------------------------------------------
# rt_log_iteration_progress <testname> <iter-num> <total-iters> <progress-every> [label]
# Emit controlled iteration progress logs.
# ---------------------------------------------------------------------------
rt_log_iteration_progress() {
  testname=$1
  iter_num=$2
  total_iters=$3
  progress_every=$4
  label=${5:-starting}

  [ -n "$testname" ] || testname="RTTest"
  case "$iter_num" in ''|*[!0-9]*) return 0 ;; esac
  case "$total_iters" in ''|*[!0-9]*|0) total_iters=1 ;; esac
  case "$progress_every" in ''|*[!0-9]*|0) progress_every=1 ;; esac

  if [ "$iter_num" -eq 1 ] 2>/dev/null || [ "$iter_num" -eq "$total_iters" ] 2>/dev/null; then
    log_info "$testname: iteration $iter_num/$total_iters $label"
    return 0
  fi

  rem=$((iter_num % progress_every))
  if [ "$rem" -eq 0 ] 2>/dev/null; then
    log_info "$testname: iteration $iter_num/$total_iters $label"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# rt_append_iteration_kpi <iter-num> <tmp_one> <iter_kpi> <result_txt>
# Prefix parsed KPI lines with iteration-N- and append them to iter_kpi/result.
# ---------------------------------------------------------------------------
rt_append_iteration_kpi() {
  iter_num=$1
  tmp_one=$2
  iter_kpi=$3
  result_txt=$4

  [ -n "$iter_num" ] || return 1
  [ -r "$tmp_one" ] || return 1
  [ -n "$iter_kpi" ] || return 1
  [ -n "$result_txt" ] || return 1

  awk -v p="iteration-${iter_num}-" 'NF { print p $0 }' "$tmp_one" >>"$iter_kpi" 2>/dev/null || return 1
  awk -v p="iteration-${iter_num}-" 'NF { print p $0 }' "$tmp_one" >>"$result_txt" 2>/dev/null || return 1
  return 0
}

# ---------------------------------------------------------------------------
# rt_parse_and_append_iteration_kpi <prefix> <jsonfile> <tmp_one> <iter_kpi> <result_txt> <iter-num>
# Parse a JSON file using perf_parse_rt_tests_json() and store iteration-tagged KPI lines.
# ---------------------------------------------------------------------------
rt_parse_and_append_iteration_kpi() {
  prefix=$1
  jsonfile=$2
  tmp_one=$3
  iter_kpi=$4
  result_txt=$5
  iter_num=$6

  [ -n "$prefix" ] || return 1
  [ -r "$jsonfile" ] || return 1
  [ -n "$tmp_one" ] || return 1
  [ -n "$iter_kpi" ] || return 1
  [ -n "$result_txt" ] || return 1
  [ -n "$iter_num" ] || return 1

  : >"$tmp_one" 2>/dev/null || true
  if ! perf_parse_rt_tests_json "$prefix" "$jsonfile" >"$tmp_one" 2>/dev/null; then
    return 1
  fi

  rt_append_iteration_kpi "$iter_num" "$tmp_one" "$iter_kpi" "$result_txt"
}

# ---------------------------------------------------------------------------
# rt_kpi_file_has_fail <prefix> <kpi-file>
# Return success if the KPI file contains a fail line for the prefix.
# ---------------------------------------------------------------------------
rt_kpi_file_has_fail() {
  prefix=$1
  kpi_file=$2
  [ -n "$prefix" ] || return 1
  [ -r "$kpi_file" ] || return 1
  grep -Eq "^iteration-[0-9]+-${prefix}[[:space:]]+fail$|^${prefix}[[:space:]]+fail$" "$kpi_file" 2>/dev/null
}

# ---------------------------------------------------------------------------
# rt_emit_kpi_block <testname> <title> <file>
# Print a KPI block through rt_print_kpi_block() if available, otherwise via log_info.
# ---------------------------------------------------------------------------
rt_emit_kpi_block() {
  testname=$1
  title=$2
  file=$3

  [ -n "$file" ] || return 0
  [ -s "$file" ] || return 0

  if command -v rt_print_kpi_block >/dev/null 2>&1; then
    rt_print_kpi_block "$testname" "$title" "$file"
    return 0
  fi

  log_info "$testname: ---------------- ${title} ----------------"
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      log_info "$testname: $line"
    fi
  done <"$file"
  log_info "$testname: ------------------------------------------------------"
  return 0
}

# ---------------------------------------------------------------------------
# rt_emit_aggregate_kpi <testname> <prefix> <iter_kpi> <agg_kpi> <result_txt>
# Aggregate per-iteration latencies across all threads and iterations.
# ---------------------------------------------------------------------------
rt_emit_aggregate_kpi() {
  testname=$1
  prefix=$2
  iter_kpi=$3
  agg_kpi=$4
  result_txt=$5

  : >"$agg_kpi" 2>/dev/null || true

  if rt_aggregate_iter_latencies "$prefix" "$iter_kpi" >"$agg_kpi" 2>/dev/null; then
    if [ -s "$agg_kpi" ]; then
      cat "$agg_kpi" >>"$result_txt" 2>/dev/null || true
      rt_emit_kpi_block "$testname" "aggregate results" "$agg_kpi"
    fi
    return 0
  fi

  log_warn "$testname: aggregate KPI generation failed (rt_aggregate_iter_latencies)"
  return 1
}

# ---------------------------------------------------------------------------
# rt_emit_thread_aggregate_kpi <testname> <prefix> <iter_kpi> <thread_agg_kpi> <result_txt>
# Aggregate per-thread latencies across iterations.
# ---------------------------------------------------------------------------
rt_emit_thread_aggregate_kpi() {
  testname=$1
  prefix=$2
  iter_kpi=$3
  thread_agg_kpi=$4
  result_txt=$5

  : >"$thread_agg_kpi" 2>/dev/null || true

  if rt_aggregate_iter_latencies_per_thread "$prefix" "$iter_kpi" >"$thread_agg_kpi" 2>/dev/null; then
    if [ -s "$thread_agg_kpi" ]; then
      cat "$thread_agg_kpi" >>"$result_txt" 2>/dev/null || true
      rt_emit_kpi_block "$testname" "per-thread aggregate results" "$thread_agg_kpi"
    fi
    return 0
  fi

  log_warn "$testname: per-thread aggregate KPI generation failed (rt_aggregate_iter_latencies_per_thread)"
  return 1
}

# ---------------------------------------------------------------------------
# rt_append_named_metric <name> <value> <unit> <out_file>
# Append a single KPI line to a file.
# ---------------------------------------------------------------------------
rt_append_named_metric() {
  name=$1
  value=$2
  unit=$3
  out_file=$4

  [ -n "$name" ] || return 1
  [ -n "$value" ] || return 1
  [ -n "$out_file" ] || return 1

  if [ -n "$unit" ]; then
    echo "$name pass $value $unit" >>"$out_file" 2>/dev/null || return 1
  else
    echo "$name pass $value" >>"$out_file" 2>/dev/null || return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# rt_emit_pass_fail_result <testname> <res_file> <result_txt> <out_dir> <overall_fail>
# Emit final PASS/FAIL result and update the .res file.
# ---------------------------------------------------------------------------
rt_emit_pass_fail_result() (
    test_result_init "$1" "$2" || exit 1
    if [ "$5" -eq 0 ] && [ "${PERF_RT_BG_FAILED:-0}" -eq 0 ]; then
        test_result_record PASS "$1 measurement and requested workload completed"
    else
        test_result_record FAIL "$1 measurement or requested workload failed, see $3 and $4"
    fi
    test_result_finish
)

# ---------------------------------------------------------------------------
# rt_emit_interrupt_aware_result <testname> <res_file> <result_txt> <out_dir> <interrupted> <overall_fail>
# Emit SKIP for user interrupt only when no failure was recorded. Otherwise
# preserve the measurement/background failure through normal result emission.
# ---------------------------------------------------------------------------
rt_emit_interrupt_aware_result() {
  testname=$1
  res_file=$2
  result_txt=$3
  out_dir=$4
  interrupted=$5
  overall_fail=$6

  [ -n "$testname" ] || testname="RTTest"
  [ -n "$res_file" ] || return 1

  if [ "$interrupted" -eq 1 ] && [ "$overall_fail" -eq 0 ] && [ "${PERF_RT_BG_FAILED:-0}" -eq 0 ]; then
    log_skip "$testname: SKIP (interrupted by user, partial results kept in $result_txt)"
    (
      test_result_init "$testname" "$res_file" || exit 1
      test_result_record SKIP "$testname interrupted, partial evidence in $result_txt"
      test_result_finish
    )
    return 0
  fi

  rt_emit_pass_fail_result "$testname" "$res_file" "$result_txt" "$out_dir" "$overall_fail"
}

# ---------------------------------------------------------------------------
# rt_extract_numeric_samples_from_log <logfile> <token> <out_file>
# Extract numeric samples from a logfile where the numeric value follows token.
# ---------------------------------------------------------------------------
rt_extract_numeric_samples_from_log() {
  logfile=$1
  token=$2
  out_file=$3

  [ -r "$logfile" ] || return 1
  [ -n "$token" ] || return 1
  [ -n "$out_file" ] || return 1

  : >"$out_file" 2>/dev/null || true

  awk -v tok="$token" '
    function isnum(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }
    {
      for (i=1; i<=NF; i++) {
        if ($i == tok) {
          v=$(i+1)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
          if (isnum(v)) print v
        } else if ($i ~ ("^" tok "[0-9]")) {
          v=$i
          sub("^" tok, "", v)
          if (isnum(v)) print v
        }
      }
    }
  ' "$logfile" >"$out_file" 2>/dev/null

  [ -s "$out_file" ]
}

# ---------------------------------------------------------------------------
# rt_emit_numeric_summary <metric_prefix> <values_file> <unit> <result_txt> [testname] [parsed_file]
# Compute min/mean/max from a file of numeric values and append KPI lines.
# ---------------------------------------------------------------------------
rt_emit_numeric_summary() {
  metric_prefix=$1
  values_file=$2
  unit=$3
  result_txt=$4
  testname=$5
  parsed_file=$6

  [ -n "$metric_prefix" ] || return 1
  [ -r "$values_file" ] || return 1
  [ -n "$result_txt" ] || return 1

  summary=$(awk '
    BEGIN { min=""; max=""; sum=0; n=0 }
    /^[0-9]+(\.[0-9]+)?$/ {
      v=$1+0
      if (min=="" || v<min) min=v
      if (max=="" || v>max) max=v
      sum+=v
      n++
    }
    END {
      if (n>0) printf("%s|%.6f|%s|%d\n", min, sum/n, max, n)
    }
  ' "$values_file" 2>/dev/null)

  [ -n "$summary" ] || return 1

  s_min=$(printf '%s' "$summary" | awk -F'|' '{print $1}')
  s_mean=$(printf '%s' "$summary" | awk -F'|' '{print $2}')
  s_max=$(printf '%s' "$summary" | awk -F'|' '{print $3}')

  rt_append_named_metric "${metric_prefix}-min" "$(rt_fmt_num "$s_min")" "$unit" "$result_txt" || return 1
  rt_append_named_metric "${metric_prefix}-mean" "$(rt_fmt_num "$s_mean")" "$unit" "$result_txt" || return 1
  rt_append_named_metric "${metric_prefix}-max" "$(rt_fmt_num "$s_max")" "$unit" "$result_txt" || return 1

  if [ -n "$parsed_file" ]; then
    rt_append_named_metric "${metric_prefix}-min" "$(rt_fmt_num "$s_min")" "$unit" "$parsed_file" || true
    rt_append_named_metric "${metric_prefix}-mean" "$(rt_fmt_num "$s_mean")" "$unit" "$parsed_file" || true
    rt_append_named_metric "${metric_prefix}-max" "$(rt_fmt_num "$s_max")" "$unit" "$parsed_file" || true
  fi

  if [ -n "$testname" ]; then
    log_info "$testname: ${metric_prefix}-min pass $(rt_fmt_num "$s_min") $unit"
    log_info "$testname: ${metric_prefix}-mean pass $(rt_fmt_num "$s_mean") $unit"
    log_info "$testname: ${metric_prefix}-max pass $(rt_fmt_num "$s_max") $unit"
  fi

  return 0
}

# ---------------------------------------------------------------------------
# rt_emit_numeric_summary_from_log <metric_prefix> <logfile> <token> <unit> <result_txt> [testname] [parsed_file]
# Extract numeric samples from a log and emit min/mean/max KPI lines.
# ---------------------------------------------------------------------------
rt_emit_numeric_summary_from_log() {
  metric_prefix=$1
  logfile=$2
  token=$3
  unit=$4
  result_txt=$5
  testname=$6
  parsed_file=$7

  values_file="${result_txt}.values.$$"
  if ! rt_extract_numeric_samples_from_log "$logfile" "$token" "$values_file"; then
    rm -f "$values_file" 2>/dev/null || true
    return 1
  fi

  rc=0
  rt_emit_numeric_summary "$metric_prefix" "$values_file" "$unit" "$result_txt" "$testname" "$parsed_file" || rc=1
  rm -f "$values_file" 2>/dev/null || true
  return "$rc"
}

# ---------------------------------------------------------------------------
# rt_emit_worst_sample_from_log <metric_name> <logfile> <token> <unit> <parsed_file> <result_txt> [testname]
# Find the worst sample from a tokenized numeric log stream and emit it as KPI.
# ---------------------------------------------------------------------------
rt_emit_worst_sample_from_log() {
  metric_name=$1
  logfile=$2
  token=$3
  unit=$4
  parsed_file=$5
  result_txt=$6
  testname=$7

  [ -n "$metric_name" ] || return 1
  [ -r "$logfile" ] || return 1
  [ -n "$token" ] || return 1
  [ -n "$result_txt" ] || return 1

  worst_line=$(
    awk -v tok="$token" '
      function isnum(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }
      {
        for (i=1; i<=NF; i++) {
          if ($i == tok) {
            v=$(i+1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (isnum(v)) {
              if (max=="" || (v+0) > (max+0)) { max=v; line=$0 }
            }
          } else if ($i ~ ("^" tok "[0-9]")) {
            v=$i
            sub("^" tok, "", v)
            if (isnum(v)) {
              if (max=="" || (v+0) > (max+0)) { max=v; line=$0 }
            }
          }
        }
      }
      END { if (line!="") print line }
    ' "$logfile" 2>/dev/null
  )

  [ -n "$worst_line" ] || return 1

  worst_value=$(printf '%s\n' "$worst_line" | awk -v tok="$token" '
    function isnum(x) { return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }
    {
      for (i=1; i<=NF; i++) {
        if ($i == tok) {
          v=$(i+1)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
          if (isnum(v)) { print v; exit }
        } else if ($i ~ ("^" tok "[0-9]")) {
          v=$i
          sub("^" tok, "", v)
          if (isnum(v)) { print v; exit }
        }
      }
    }
  ' 2>/dev/null)

  [ -n "$worst_value" ] || return 1

  rt_append_named_metric "$metric_name" "$worst_value" "$unit" "$result_txt" || return 1
  if [ -n "$parsed_file" ]; then
    rt_append_named_metric "$metric_name" "$worst_value" "$unit" "$parsed_file" || true
  fi

  if [ -n "$testname" ]; then
    log_info "$testname: worst-sample $worst_line"
  fi

  return 0
}

# ---------------------------------------------------------------------------
# rt_parse_token_numeric_samples <metric_prefix> <logfile> <token> <unit>
# Parse tokenized numeric samples from a plain text log and emit KPI lines.
# ---------------------------------------------------------------------------
rt_parse_token_numeric_samples() {
  metric_prefix=$1
  logfile=$2
  token=$3
  unit=$4

  [ -n "$metric_prefix" ] || return 1
  [ -r "$logfile" ] || return 1
  [ -n "$token" ] || return 1

  values_file="${TMPDIR:-/tmp}/rt_samples.$$"
  if ! rt_extract_numeric_samples_from_log "$logfile" "$token" "$values_file"; then
    rm -f "$values_file" 2>/dev/null || true
    return 1
  fi

  summary=$(awk '
    BEGIN { min=""; max=""; sum=0; n=0 }
    /^[0-9]+(\.[0-9]+)?$/ {
      v=$1+0
      if (min=="" || v<min) min=v
      if (max=="" || v>max) max=v
      sum+=v
      n++
    }
    END {
      if (n>0) printf("%s|%.6f|%s\n", min, sum/n, max)
    }
  ' "$values_file" 2>/dev/null)

  rm -f "$values_file" 2>/dev/null || true
  [ -n "$summary" ] || return 1

  s_min=$(printf '%s' "$summary" | awk -F'|' '{print $1}')
  s_mean=$(printf '%s' "$summary" | awk -F'|' '{print $2}')
  s_max=$(printf '%s' "$summary" | awk -F'|' '{print $3}')

  printf '%s-min pass %s %s\n' "$metric_prefix" "$(rt_fmt_num "$s_min")" "$unit"
  printf '%s-mean pass %s %s\n' "$metric_prefix" "$(rt_fmt_num "$s_mean")" "$unit"
  printf '%s-max pass %s %s\n' "$metric_prefix" "$(rt_fmt_num "$s_max")" "$unit"
  return 0
}

# ---------------------------------------------------------------------------
# rt_majority_fail_limit <iterations>
# Return majority fail threshold for N iterations.
# ---------------------------------------------------------------------------
rt_majority_fail_limit() {
  iterations=$1
  case "$iterations" in ''|*[!0-9]*|0) iterations=1 ;; esac
  printf '%s\n' $(((iterations + 1) / 2))
  return 0
}

# ---------------------------------------------------------------------------
# rt_collect_named_metric_values <result_txt> <metric_name> <output_file>
# Extract numeric values for iteration-tagged KPI lines containing metric_name.
# ---------------------------------------------------------------------------
rt_collect_named_metric_values() {
  result_txt=$1
  metric_name=$2
  output_file=$3

  [ -r "$result_txt" ] || return 1
  [ -n "$metric_name" ] || return 1
  [ -n "$output_file" ] || return 1

  mkdir -p "$(dirname "$output_file")" 2>/dev/null || true
  : >"$output_file" 2>/dev/null || true

  awk -v metric="$metric_name" '
    /^iteration-/ {
      if (index($1, metric) > 0 && NF >= 3) {
        print $(NF - 1)
      }
    }
  ' "$result_txt" >"$output_file" 2>/dev/null

  [ -s "$output_file" ]
}

rt_collect_max_latency_values() {
  rt_collect_named_metric_values "$1" "max-latency" "$2"
}

# ---------------------------------------------------------------------------
# rt_evaluate_majority_threshold_gate <testname> <iterations> <values_file> <gate_kpi> <result_txt> <user_baseline> <metric_label> <unit>
# Evaluate a majority-based threshold gate against a set of numeric values.
# ---------------------------------------------------------------------------
rt_evaluate_majority_threshold_gate() {
  testname=$1
  iterations=$2
  values_file=$3
  gate_kpi=$4
  result_txt=$5
  user_baseline=$6
  metric_label=$7
  unit=$8

  RT_BASELINE_VALUE=""
  RT_BASELINE_FAIL_COUNT=""
  RT_BASELINE_FAIL_LIMIT=""
  export RT_BASELINE_VALUE RT_BASELINE_FAIL_COUNT RT_BASELINE_FAIL_LIMIT

  [ -n "$testname" ] || testname="RTTest"
  [ -r "$values_file" ] || return 1
  [ -n "$gate_kpi" ] || return 1
  [ -n "$result_txt" ] || return 1
  [ -n "$metric_label" ] || metric_label="baseline"

  if [ ! -s "$values_file" ]; then
    log_warn "$testname: no metric values found for threshold comparison"
    return 1
  fi

  if [ -n "$user_baseline" ]; then
    baseline_value="$user_baseline"
    log_info "$testname: using user-provided baseline: $baseline_value"
  else
    baseline_value=$(sort -n "$values_file" | head -n 1)
    log_info "$testname: using derived baseline (minimum observed value): $baseline_value"
  fi

  fail_count=$(awk -v b="$baseline_value" '
    BEGIN { c=0 }
    {
      if (($1 + 0) > (b + 0)) c++
    }
    END { print c }
  ' "$values_file")

  fail_limit=$(rt_majority_fail_limit "$iterations")

  RT_BASELINE_VALUE="$baseline_value"
  RT_BASELINE_FAIL_COUNT="$fail_count"
  RT_BASELINE_FAIL_LIMIT="$fail_limit"
  export RT_BASELINE_VALUE RT_BASELINE_FAIL_COUNT RT_BASELINE_FAIL_LIMIT

  : >"$gate_kpi" 2>/dev/null || true
  rt_append_named_metric "${metric_label}-baseline" "$baseline_value" "$unit" "$gate_kpi" || true
  rt_append_named_metric "${metric_label}-fail-limit" "$fail_limit" "count" "$gate_kpi" || true
  rt_append_named_metric "${metric_label}-fail-count" "$fail_count" "count" "$gate_kpi" || true

  cat "$gate_kpi" >>"$result_txt" 2>/dev/null || true
  rt_emit_kpi_block "$testname" "baseline comparison results" "$gate_kpi"

  if [ "$fail_count" -ge "$fail_limit" ] 2>/dev/null; then
    return 1
  fi
  return 0
}

rt_evaluate_baseline_gate() {
  rt_evaluate_majority_threshold_gate "$1" "$2" "$3" "$4" "$5" "$6" "baseline" "us"
}

# ---------------------------------------------------------------------------
# rt_now_seconds
# Return monotonic uptime seconds when available.
# This avoids elapsed-time jumps when wall clock is corrected by NTP/RTC.
# Delegates to get_monotonic_seconds() from functestlib.sh, which every
# consumer sources first.
# ---------------------------------------------------------------------------
rt_now_seconds() {
  get_monotonic_seconds
}

# ---------------------------------------------------------------------------
# rt_duration_to_seconds <duration>
# Convert compact duration strings like 90, 5m, 1h, 1m30s to integer seconds.
# ---------------------------------------------------------------------------
rt_duration_to_seconds() {
  dur=$1
  dur=$(printf '%s' "$dur" | tr -d '[:space:]' 2>/dev/null)

  [ -n "$dur" ] || {
    echo 0
    return 0
  }

  case "$dur" in
    *[!0-9]*) ;;
    *) echo "$dur"; return 0 ;;
  esac

  printf '%s' "$dur" | awk '
    function add(v,u) {
      if (u=="s") t += v
      else if (u=="m") t += v*60
      else if (u=="h") t += v*3600
      else if (u=="d") t += v*86400
      else ok = 0
    }
    BEGIN { t=0; ok=1 }
    {
      s=$0
      while (match(s, /^[0-9]+[smhd]/)) {
        v = substr(s, 1, RLENGTH-1) + 0
        u = substr(s, RLENGTH, 1)
        add(v,u)
        s = substr(s, RLENGTH+1)
      }
      if (s != "") ok = 0
      if (ok && t >= 0) print int(t)
      else print 0
    }
  ' 2>/dev/null
}

# ---------------------------------------------------------------------------
# Latency measurement under PREEMPT_RT, shared by the RT_Latency_* suites.
# ---------------------------------------------------------------------------

# Scheduler faults that PREEMPT_RT latency runs must not produce, by their
# kernel message text: RT bandwidth throttling (kernel/sched/rt.c), atomic
# context bugs (kernel/sched/core.c, lib/smp_processor_id.c), RCU stalls,
# soft and hard lockups, hung tasks, workqueue lockups, hrtimer interrupt
# overruns (kernel/time/hrtimer.c) and OOM kills caused by the load.
# shellcheck disable=SC2034 # Consumed by the RT_Latency_* suites.
RT_KERNEL_FAULT_REGEX='sched: RT throttling activated|BUG: (sleeping function called from invalid context|scheduling while atomic|using (smp_processor_id\(\)|__this_cpu_[a-z_]+\(\)) in preemptible)|rcu: INFO: rcu_[a-z]+ (self-)?detected stall|watchdog: BUG: soft lockup|Watchdog detected hard LOCKUP|INFO: task .* blocked for more than [0-9]+ seconds|BUG: workqueue lockup|hrtimer: interrupt took [0-9]+ ns|Out of memory: Killed process'

# rt_preempt_rt_gate <evidence-file>
# Return 0 when rt_kernel_identity finds PREEMPT_RT through the kernel
# configuration, the UTS_VERSION tag or /sys/kernel/realtime. Otherwise set
# RT_GATE_REASON to the evidence and the image to boot, and return 1.
# shellcheck disable=SC2034 # Sets results consumed by the calling suite.
rt_preempt_rt_gate() {
    rt_kernel_identity "$1"
    RT_GATE_REASON=""
    if [ "$RT_ID_CONFIG" = "y" ] || [ "$RT_ID_UTS" -eq 1 ] || [ "$RT_ID_SYSFS" = "1" ]; then
        return 0
    fi
    RT_GATE_REASON="The running kernel is not PREEMPT_RT (CONFIG_PREEMPT_RT=$RT_ID_CONFIG, uname -v '$RT_ID_UTS_TEXT', /sys/kernel/realtime=$RT_ID_SYSFS), boot a PREEMPT_RT kernel such as the meta-qcom linux-qcom-rt or linux-qcom-next-rt build"
    return 1
}

# rt_latency_engine_select <auto|cyclictest|python> [cyclictest-path]
# Choose the timer latency engine: cyclictest from rt-tests, or the bundled
# Runner/utils/rt_timer_latency.py when cyclictest is absent (auto) or
# requested (python). Sets RT_LAT_ENGINE, RT_LAT_BIN and RT_LAT_ENGINE_INFO.
# Returns 0 when selected, 1 when auto found no engine (SKIP) and 2 when the
# requested engine or binary cannot run (FAIL). RT_LAT_ENGINE_REASON says why.
# shellcheck disable=SC2034 # Sets results consumed by the calling suite.
rt_latency_engine_select() {
    rles_mode=${1:-auto}
    rles_path=${2:-}
    RT_LAT_ENGINE=""
    RT_LAT_BIN=""
    RT_LAT_ENGINE_INFO=""
    RT_LAT_ENGINE_REASON=""
    case "$rles_mode" in
        auto|cyclictest)
            if RT_LAT_BIN=$(rt_resolve_binary cyclictest "$rles_path"); then
                RT_LAT_ENGINE=cyclictest
                RT_LAT_ENGINE_INFO=$("$RT_LAT_BIN" --help 2>&1 | sed -n '1p')
                return 0
            fi
            if [ -n "$rles_path" ] || [ "$rles_mode" = cyclictest ]; then
                RT_LAT_ENGINE_REASON="cyclictest '${rles_path:-cyclictest}' was requested but is not an executable file or not in PATH, install rt-tests or pass an executable --cyclictest path"
                return 2
            fi
            ;;
        python)
            ;;
        *)
            RT_LAT_ENGINE_REASON="unsupported latency engine '$rles_mode', use auto, cyclictest or python"
            return 2
            ;;
    esac
    if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$TOOLS/rt_timer_latency.py" ]; then
        RT_LAT_ENGINE_REASON="neither cyclictest (rt-tests) nor python3 with the bundled $TOOLS/rt_timer_latency.py is available, add rt-tests or python3 to the image"
        [ "$rles_mode" = python ] && return 2
        return 1
    fi
    if ! rles_probe=$(python3 "$TOOLS/rt_timer_latency.py" probe 2>&1); then
        RT_LAT_ENGINE_REASON="cyclictest (rt-tests) is not installed and the bundled rt_timer_latency.py cannot run SCHED_FIFO threads: $rles_probe"
        return 2
    fi
    RT_LAT_ENGINE=python
    RT_LAT_BIN=$(command -v python3)
    RT_LAT_ENGINE_INFO="rt_timer_latency.py on $("$RT_LAT_BIN" --version 2>&1)"
    return 0
}

# rt_sched_tasks <pid>
# Print "tid policy rt_priority cpu comm" for every thread of <pid> and of its
# direct child processes, from /proc/<pid>/task/<tid>/stat fields 39-41.
# Policy 1 is SCHED_FIFO and 2 SCHED_RR. Prints nothing when <pid> is gone.
rt_sched_tasks() {
    rstk_groups=$1
    for rstk_stat in /proc/[0-9]*/stat; do
        { IFS= read -r rstk_line <"$rstk_stat"; } 2>/dev/null || continue
        rstk_tail=${rstk_line##*) }
        rstk_tail=${rstk_tail#* }
        if [ "${rstk_tail%% *}" = "$1" ]; then
            rstk_kid=${rstk_stat#/proc/}
            rstk_groups="$rstk_groups ${rstk_kid%/stat}"
        fi
    done
    for rstk_group in $rstk_groups; do
        for rstk_stat in /proc/"$rstk_group"/task/[0-9]*/stat; do
            { IFS= read -r rstk_line <"$rstk_stat"; } 2>/dev/null || continue
            rstk_tid=${rstk_stat%/stat}
            rstk_tid=${rstk_tid##*/}
            rstk_comm=${rstk_line#*(}
            rstk_comm=${rstk_comm%)*}
            printf '%s\n' "${rstk_line##*) }" | awk -v tid="$rstk_tid" -v comm="$rstk_comm" '
                { printf "%s %s %s %s %s\n", tid, $39, $38, $37, comm }'
        done
    done
}

# rt_latency_json_summary <json-file> <out-dir> <histogram-us>
# Parse the cyclictest --json layout, which rt_timer_latency.py also writes
# (rt-tests write_stats: per thread a histogram of 1 us buckets, cycles, min,
# max, avg, cpu). Writes into <out-dir>:
#   threads.tsv  thread cpu cycles min avg max overflow
#   cpus.tsv     cpu threads cycles min avg max p50 p99 p999 overflow, then
#                an "all" row. Percentiles at or above <histogram-us> print
#                <histogram-us>, the histogram range, see the overflow column.
#   hist.tsv     bucket_us count over all threads
# Sets RT_LAT_JSON_RC, RT_LAT_THREADS, RT_LAT_MIN, RT_LAT_AVG, RT_LAT_MAX,
# RT_LAT_P50, RT_LAT_P99, RT_LAT_P999, RT_LAT_OVERFLOW and RT_LAT_CYCLES from
# the "all" row. Returns 1 when the file has no thread statistics.
# shellcheck disable=SC2034 # Sets results consumed by the calling suite.
rt_latency_json_summary() {
    [ -s "$1" ] || return 1
    awk -v outdir="$2" -v hmax="$3" '
        function val(s) {
            sub(/^[^:]*:[[:space:]]*/, "", s)
            gsub(/[",[:space:]]/, "", s)
            return s
        }
        function pct(key, q, n, b, cum, want) {
            want = q * n
            cum = 0
            for (b = 0; b <= maxb; b++) {
                cum += h[key, b]
                if (cum >= want) return b
            }
            return hmax
        }
        function emit(key, label) {
            printf "%s %d %d %d %.2f %d %d %d %d %d\n", label, cthreads[key], ccyc[key],
                cmin[key], (ccyc[key] ? csum[key] / ccyc[key] : 0), cmax[key],
                pct(key, 0.5, ccyc[key]), pct(key, 0.99, ccyc[key]),
                pct(key, 0.999, ccyc[key]), coflow[key] >> (outdir "/cpus.tsv")
        }
        function account(key) {
            cthreads[key]++
            ccyc[key] += cyc
            csum[key] += avg * cyc
            if (!(key in cmin) || mn < cmin[key]) cmin[key] = mn
            if (mx > cmax[key]) cmax[key] = mx
            coflow[key] += cyc - hsum
            for (i = 1; i <= nb; i++) h[key, tb[i]] += tc[i]
        }
        BEGIN {
            printf "# thread cpu cycles min avg max overflow\n" > (outdir "/threads.tsv")
            printf "# cpu threads cycles min avg max p50 p99 p999 overflow (us)\n" > (outdir "/cpus.tsv")
            printf "# bucket_us count\n" > (outdir "/hist.tsv")
            rc = -1
            maxb = 0
        }
        !in_thread && /"return_code"[[:space:]]*:/ { rc = val($0) }
        !in_thread && /"thread"[[:space:]]*:[[:space:]]*\{/ { in_thread = 1; next }
        in_thread && !in_t && /^[[:space:]]*"[0-9]+"[[:space:]]*:[[:space:]]*\{/ {
            in_t = 1
            tid = $0
            sub(/^[[:space:]]*"/, "", tid)
            sub(/".*$/, "", tid)
            nb = 0; hsum = 0; cyc = ""; mn = ""; mx = ""; avg = ""; cpu = ""
            next
        }
        in_t && /"histogram"[[:space:]]*:[[:space:]]*\{/ {
            if ($0 !~ /\}/) in_h = 1
            next
        }
        in_h {
            if ($0 ~ /^[[:space:]]*\}/) { in_h = 0; next }
            b = $0
            sub(/^[[:space:]]*"/, "", b)
            sub(/".*$/, "", b)
            nb++
            tb[nb] = b + 0
            tc[nb] = val($0) + 0
            hsum += tc[nb]
            if (tb[nb] > maxb) maxb = tb[nb]
            next
        }
        in_t && /"cycles"[[:space:]]*:/ { cyc = val($0) + 0; next }
        in_t && /"min"[[:space:]]*:/ { mn = val($0) + 0; next }
        in_t && /"max"[[:space:]]*:/ { mx = val($0) + 0; next }
        in_t && /"avg"[[:space:]]*:/ { avg = val($0) + 0; next }
        in_t && /"cpu"[[:space:]]*:/ { cpu = val($0); next }
        in_t && /^[[:space:]]*\}/ {
            in_t = 0
            if (cyc == "" || mx == "" || cpu == "") next
            printf "%s %s %d %d %.2f %d %d\n", tid, cpu, cyc, mn, avg, mx, cyc - hsum >> (outdir "/threads.tsv")
            if (!(cpu in seen)) { seen[cpu] = 1; order[++ncpu] = cpu }
            account(cpu)
            account("all")
            nthreads++
            next
        }
        in_thread && !in_t && /^[[:space:]]*\}/ { in_thread = 0 }
        END {
            if (nthreads == 0) exit 1
            for (i = 1; i <= ncpu; i++) emit(order[i], order[i])
            emit("all", "all")
            for (b = 0; b <= maxb; b++)
                if (h["all", b]) printf "%d %d\n", b, h["all", b] >> (outdir "/hist.tsv")
            printf "rc=%s\n", rc > (outdir "/summary.env")
        }
    ' "$1" || return 1
    RT_LAT_JSON_RC=$(sed -n 's/^rc=//p' "$2/summary.env")
    read -r rljs_label RT_LAT_THREADS RT_LAT_CYCLES RT_LAT_MIN RT_LAT_AVG RT_LAT_MAX \
        RT_LAT_P50 RT_LAT_P99 RT_LAT_P999 RT_LAT_OVERFLOW <<EOT
$(grep '^all ' "$2/cpus.tsv")
EOT
    [ "${rljs_label:-}" = all ]
}

# rt_latency_hist_ranges <hist.tsv> <overflow-count> <histogram-us>
# Print a one-line histogram summary in microsecond ranges, for example
# "0-9us=99812 10-19us=180 ... >=500us=0 overflow(>=1000us)=0".
rt_latency_hist_ranges() {
    awk -v of="$2" -v hmax="$3" '
        /^#/ { next }
        {
            if ($1 < 10) r[1] += $2
            else if ($1 < 20) r[2] += $2
            else if ($1 < 50) r[3] += $2
            else if ($1 < 100) r[4] += $2
            else if ($1 < 200) r[5] += $2
            else if ($1 < 500) r[6] += $2
            else r[7] += $2
        }
        END {
            printf "0-9us=%d 10-19us=%d 20-49us=%d 50-99us=%d 100-199us=%d 200-499us=%d >=500us=%d overflow(>=%dus)=%d\n",
                r[1], r[2], r[3], r[4], r[5], r[6], r[7], hmax, of
        }
    ' "$1"
}

# rt_latency_measure <out-dir> <cpu-list> <threads-per-cpu> <priority> <interval-us> <duration-s> <histogram-us>
# Run one measurement with the engine of rt_latency_engine_select:
# threads-per-cpu SCHED_FIFO threads per listed CPU in round-robin order,
# priorities spread down from <priority>, absolute <interval-us> wakeups for
# <duration-s>, memory locked and /dev/cpu_dma_latency held at 0. A few
# seconds in, the measurement tasks are recorded in sched.tsv. The run is
# bounded at duration + 60 s. Writes command.txt, stdout.log, latency.json,
# sched.tsv and the rt_latency_json_summary files into <out-dir>.
# Sets RT_LAT_RC (engine exit status, 124 after the bound), RT_LAT_EXPECTED
# (thread count), RT_LAT_FIFO_TASKS and the rt_latency_json_summary values.
# Returns 0 when the engine exited 0 and its statistics parsed, 1 otherwise.
# shellcheck disable=SC2034 # Sets results consumed by the calling suite.
rt_latency_measure() {
    rlm_dir=$1
    rlm_dur=$6
    rlm_hist=$7
    RT_LAT_RC=1
    RT_LAT_FIFO_TASKS=0
    mkdir -p "$rlm_dir" || return 1
    rm -f "$rlm_dir/latency.json" "$rlm_dir/threads.tsv" "$rlm_dir/cpus.tsv" \
        "$rlm_dir/hist.tsv" "$rlm_dir/sched.tsv" "$rlm_dir/summary.env"
    RT_LAT_EXPECTED=$(( $(expand_cpu_list "$2" | wc -l) * $3 ))
    case "$RT_LAT_ENGINE" in
        cyclictest)
            # cyclictest 2.11 defaults to CLOCK_REALTIME; an NTP or RTC
            # step during a sample then ends it early and corrupts the
            # latency. "-c monotonic" also parses as 0 (monotonic) on
            # older releases.
            set -- "$RT_LAT_BIN" -m -q -c monotonic -p "$4" --priospread -i "$5" -D "$6" -h "$7" \
                --histfile="$rlm_dir/histogram.txt" -a "$2" -t "$RT_LAT_EXPECTED" \
                --json="$rlm_dir/latency.json"
            ;;
        python)
            set -- "$RT_LAT_BIN" "$TOOLS/rt_timer_latency.py" run --cpus "$2" \
                --threads-per-cpu "$3" --priority "$4" --interval-us "$5" \
                --duration "$6" --histogram "$7" --json "$rlm_dir/latency.json"
            ;;
        *)
            echo "rt_latency_measure: no latency engine selected" >&2
            return 1
            ;;
    esac
    printf '%s\n' "$*" >"$rlm_dir/command.txt"
    # A private session lets rt_latency_cancel stop every measurement
    # process, the bundled engine forks one per thread.
    rlm_group=0
    if command -v setsid >/dev/null 2>&1; then
        rlm_group=1
        setsid "$@" >"$rlm_dir/stdout.log" 2>&1 &
    else
        "$@" >"$rlm_dir/stdout.log" 2>&1 &
    fi
    rlm_pid=$!
    RT_LAT_PID=$rlm_pid
    RT_LAT_GROUP=$rlm_group
    rlm_start=$(get_monotonic_seconds)
    if [ "$rlm_dur" -ge 8 ]; then
        sleep 3
    else
        sleep 1
    fi
    rt_sched_tasks "$rlm_pid" >"$rlm_dir/sched.tsv"
    RT_LAT_FIFO_TASKS=$(awk '$2 == 1' "$rlm_dir/sched.tsv" | wc -l | tr -d '[:space:]')
    rlm_deadline=$((rlm_start + rlm_dur + 60))
    while bounded_timeout_pid_running "$rlm_pid" &&
          [ "$(get_monotonic_seconds)" -lt "$rlm_deadline" ]; do
        sleep 1
    done
    if bounded_timeout_pid_running "$rlm_pid"; then
        echo "rt_latency_measure: $RT_LAT_ENGINE did not finish within $((rlm_dur + 60)) s, stopping it" >&2
        rt_latency_cancel
        RT_LAT_RC=124
        return 1
    fi
    wait "$rlm_pid"
    RT_LAT_RC=$?
    RT_LAT_PID=""
    if [ "$rlm_group" -eq 1 ] && bounded_timeout_pid_running "$rlm_pid" 1; then
        echo "rt_latency_measure: measurement processes outlived $RT_LAT_ENGINE, stopping them" >&2
        RT_LAT_PID=$rlm_pid
        rt_latency_cancel
        RT_LAT_RC=125
        return 1
    fi
    rt_latency_json_summary "$rlm_dir/latency.json" "$rlm_dir" "$rlm_hist" || return 1
    [ "$RT_LAT_RC" -eq 0 ]
}

# rt_latency_cancel
# Stop a measurement that rt_latency_measure left running (RT_LAT_PID), with
# its whole session when it has one, TERM then KILL, and reap it. Used by
# suite cleanup on signals. Returns 1 when a process survives.
rt_latency_cancel() {
    [ -n "${RT_LAT_PID:-}" ] || return 0
    rlc_target=$RT_LAT_PID
    [ "${RT_LAT_GROUP:-0}" -eq 1 ] && rlc_target="-$RT_LAT_PID"
    kill -s TERM -- "$rlc_target" 2>/dev/null || true
    rlc_tick=0
    while bounded_timeout_pid_running "$RT_LAT_PID" "${RT_LAT_GROUP:-0}" && [ "$rlc_tick" -lt 3 ]; do
        sleep 1
        rlc_tick=$((rlc_tick + 1))
    done
    kill -s KILL -- "$rlc_target" 2>/dev/null || true
    sleep 1
    wait "$RT_LAT_PID" 2>/dev/null || true
    if bounded_timeout_pid_running "$RT_LAT_PID" "${RT_LAT_GROUP:-0}"; then
        echo "rt_latency_cancel: measurement $RT_LAT_PID survived TERM and KILL" >&2
        return 1
    fi
    RT_LAT_PID=""
    return 0
}

# rt_latency_starved_threads <threads.tsv> <expected-cycles> <min-percent>
# Print "thread cpu cycles" for every measurement thread that completed fewer
# than <min-percent> of <expected-cycles> wakeups, so it did not get the CPU
# for its periods. Returns 0 when at least one thread is short, 1 otherwise.
rt_latency_starved_threads() {
    awk -v want="$2" -v pct="$3" '
        /^#/ { next }
        $3 * 100 < want * pct { print $1, $2, $3; short = 1 }
        END { exit !short }
    ' "$1"
}

# rt_latency_fifo_cpu_mismatch <sched.tsv> <cpu-list> <threads-per-cpu>
# Compare where the SCHED_FIFO measurement tasks of an rt_sched_tasks
# snapshot last ran (/proc stat field 39) with their pinning: exactly
# <threads-per-cpu> on every CPU of <cpu-list> and none elsewhere. Prints
# "CPUn ran k SCHED_FIFO measurement tasks, expected m" per mismatch.
# Returns 0 when one differs, 1 when the placement matches.
rt_latency_fifo_cpu_mismatch() {
    rlfcm_cpus=$(expand_cpu_list "$2" | tr '\n' ' ')
    awk -v cpus="$rlfcm_cpus" -v tpc="$3" '
        BEGIN { n = split(cpus, c, " "); for (i = 1; i <= n; i++) want[c[i]] = tpc }
        $2 == 1 { got[$4]++ }
        END {
            for (cpu in got) if (!(cpu in want)) { printf "CPU%s ran %d SCHED_FIFO measurement tasks, expected 0\n", cpu, got[cpu]; bad = 1 }
            for (i = 1; i <= n; i++) if (got[c[i]] + 0 != tpc) { printf "CPU%s ran %d SCHED_FIFO measurement tasks, expected %d\n", c[i], got[c[i]], tpc; bad = 1 }
            exit !bad
        }
    ' "$1"
}

# rt_kernel_fault_window <mark> <out-file>
# Save the kernel log since kernel_log_mark printed <mark> to <out-file> and
# print its RT_KERNEL_FAULT_REGEX lines. Returns 0 when faults were found,
# 1 for a clean window and 2 when the kernel log is unavailable.
rt_kernel_fault_window() {
    [ -n "$1" ] || return 2
    kernel_log_since "$1" "$2" || return 2
    grep -E "$RT_KERNEL_FAULT_REGEX" "$2"
    case $? in
        0) return 0 ;;
        1) return 1 ;;
    esac
    return 2
}

# rt_workload_start <state-root> <name> <command> [args...]
# Start one background load component in a private session, owned through a
# keeper shell as in perf_rt_bg_start: <command> runs as sh -c with [args...]
# as its positional parameters. Log, exit status and session id are kept in
# <state-root>/<name>. Returns 1 when setsid is missing or the state
# directory cannot be created. rt_workload_confirm checks the startup.
rt_workload_start() {
    rws_root=$1
    rws_name=$2
    rws_dir="$rws_root/$rws_name"
    shift 2
    command -v setsid >/dev/null 2>&1 || {
        echo "rt_workload_start: image-provided setsid is required to own load $rws_name" >&2
        return 1
    }
    mkdir -p "$rws_dir" || return 1
    rm -f "$rws_dir/ready" "$rws_dir/status" "$rws_dir/progress" "$rws_root/stopping"
    # shellcheck disable=SC2016
    setsid sh -c '
        state=$1
        cmd=$2
        shift 2
        trap "exit 0" TERM INT HUP
        printf "%s\n" "$$" >"$state/ready"
        sh -c "$cmd" sh "$@"
        printf "%s\n" "$?" >"$state/status"
        while :; do
            sleep 1
        done
    ' sh "$rws_dir" "$@" >"$rws_dir/log" 2>&1 &
    rws_pid=$!
    printf '%s\n' "$rws_pid" >"$rws_dir/pid"
    printf '%s\n' "$rws_name" >>"$rws_root/components"
    return 0
}

# rt_workload_confirm <state-root>
# One second after rt_workload_start, confirm that every component owns its
# session and has not exited. Returns 1 with the failures on stderr.
rt_workload_confirm() {
    rwcf_rc=0
    [ -r "$1/components" ] || return 1
    sleep 1
    while IFS= read -r rwcf_name; do
        rwcf_dir="$1/$rwcf_name"
        if [ "$(cat "$rwcf_dir/ready" 2>/dev/null)" != "$(cat "$rwcf_dir/pid" 2>/dev/null)" ]; then
            echo "rt_workload_confirm: session of load $rwcf_name was not confirmed, see $rwcf_dir/log" >&2
            rwcf_rc=1
        elif [ -s "$rwcf_dir/status" ]; then
            echo "rt_workload_confirm: load $rwcf_name exited at once with status $(cat "$rwcf_dir/status"), see $rwcf_dir/log" >&2
            rwcf_rc=1
        fi
    done <"$1/components"
    return "$rwcf_rc"
}

# rt_workload_check <state-root>
# Print "name(exit=N)" for every component started by rt_workload_start that
# has ended. Returns 0 when every component still runs, 1 otherwise.
rt_workload_check() {
    rwc_rc=0
    [ -r "$1/components" ] || return 0
    while IFS= read -r rwc_name; do
        rwc_pid=$(cat "$1/$rwc_name/pid" 2>/dev/null)
        if [ -s "$1/$rwc_name/status" ]; then
            printf '%s(exit=%s)\n' "$rwc_name" "$(cat "$1/$rwc_name/status")"
            rwc_rc=1
        elif ! bounded_timeout_pid_running "$rwc_pid" 1; then
            printf '%s(exit=gone)\n' "$rwc_name"
            rwc_rc=1
        fi
    done <"$1/components"
    return "$rwc_rc"
}

# rt_workload_sessions <state-root>
# Print the session id of every confirmed load component, one per line.
rt_workload_sessions() {
    [ -r "$1/components" ] || return 1
    while IFS= read -r rwss_name; do
        rwss_pid=$(cat "$1/$rwss_name/pid" 2>/dev/null)
        [ -n "$rwss_pid" ] && [ "$(cat "$1/$rwss_name/ready" 2>/dev/null)" = "$rwss_pid" ] &&
            printf '%s\n' "$rwss_pid"
    done <"$1/components"
    return 0
}

# rt_workload_progress <state-root> <name>
# Print the iteration count a load loop wrote to its progress file, 0 when
# it has written none.
rt_workload_progress() {
    rwp_value=$(cat "$1/$2/progress" 2>/dev/null)
    case "$rwp_value" in
        ''|*[!0-9]*) rwp_value=0 ;;
    esac
    printf '%s\n' "$rwp_value"
}

# rt_workload_stop <state-root>
# Terminate every component session with TERM, then KILL, each with a
# bounded wait, and reap it, in reverse start order so that a client stops
# before the server it talks to. <state-root>/stopping is created before the
# first TERM; rt_load_cmd_loop does not count failures once it exists.
# Removes test-owned scratch files. Returns 1 and keeps the component list
# when a session survives.
rt_workload_stop() {
    rwst_rc=0
    [ -r "$1/components" ] || return 0
    : >"$1/stopping"
    rwst_list=$(awk '{ a[NR] = $0 } END { for (i = NR; i > 0; i--) print a[i] }' "$1/components")
    for rwst_name in $rwst_list; do
        rwst_pid=$(cat "$1/$rwst_name/pid" 2>/dev/null)
        case "$rwst_pid" in
            ''|*[!0-9]*|0|1) continue ;;
        esac
        kill -s TERM -- "-$rwst_pid" 2>/dev/null || true
        rwst_tick=0
        while bounded_timeout_pid_running "$rwst_pid" 1 && [ "$rwst_tick" -lt 3 ]; do
            sleep 1
            rwst_tick=$((rwst_tick + 1))
        done
        kill -s KILL -- "-$rwst_pid" 2>/dev/null || true
        rwst_tick=0
        while bounded_timeout_pid_running "$rwst_pid" 1 && [ "$rwst_tick" -lt 3 ]; do
            sleep 1
            rwst_tick=$((rwst_tick + 1))
        done
        if bounded_timeout_pid_running "$rwst_pid" 1; then
            echo "rt_workload_stop: load $rwst_name session $rwst_pid survived TERM and KILL" >&2
            rwst_rc=1
        else
            wait "$rwst_pid" 2>/dev/null || true
        fi
        rm -f "$1/$rwst_name/io.bin"
    done
    [ "$rwst_rc" -eq 0 ] && rm -f "$1/components"
    return "$rwst_rc"
}

# rt_load_deadline_reached <end-uptime>
# Return 0 once /proc/uptime has reached <end-uptime> whole seconds. Uses the
# read builtin so busy loops do not spawn a process per check.
rt_load_deadline_reached() {
    read -r rldr_up </proc/uptime || return 0
    [ "${rldr_up%%.*}" -ge "$1" ]
}

# rt_load_cpu_loop <end-uptime> [cpu]
# Busy loop in the shell until <end-uptime>, pinned to [cpu] with taskset
# when given. Used as a SCHED_OTHER CPU hog.
rt_load_cpu_loop() {
    if [ -n "${2:-}" ]; then
        taskset -pc "$2" "$$" >/dev/null || return 1
    fi
    while ! rt_load_deadline_reached "$1"; do
        rlcl_i=0
        while [ "$rlcl_i" -lt 20000 ]; do
            rlcl_i=$((rlcl_i + 1))
        done
    done
}

# rt_load_mem_loop <end-uptime> <buffer-mb> <progress-file>
# Until <end-uptime>, fill a <buffer-mb> MiB buffer from /dev/zero four times
# per pass with dd, so every pass writes 4 x <buffer-mb> MiB of DRAM, and
# count the passes in <progress-file>. Returns 1 when dd fails.
rt_load_mem_loop() {
    rlml_n=0
    while ! rt_load_deadline_reached "$1"; do
        dd if=/dev/zero of=/dev/null bs=$(($2 * 1048576)) count=4 2>/dev/null || return 1
        rlml_n=$((rlml_n + 1))
        printf '%s\n' "$rlml_n" >"$3"
    done
}

# rt_load_io_loop <end-uptime> <dir> <file-mb> <progress-file>
# Until <end-uptime>, write <file-mb> MiB to <dir>/io.bin with fsync, read it
# back and remove it, counting the passes in <progress-file>. Returns 1 when
# a write or read fails.
rt_load_io_loop() {
    rlil_n=0
    while ! rt_load_deadline_reached "$1"; do
        dd if=/dev/zero of="$2/io.bin" bs=1048576 count="$3" conv=fsync 2>/dev/null || return 1
        dd if="$2/io.bin" of=/dev/null bs=1048576 2>/dev/null || return 1
        rm -f "$2/io.bin"
        rlil_n=$((rlil_n + 1))
        printf '%s\n' "$rlil_n" >"$4"
    done
}

# rt_load_cmd_loop <end-uptime> <progress-file> <command> [args...]
# Until <end-uptime>, run <command> repeatedly and count its successful runs
# in <progress-file>. A failed run is retried after one second. The output of
# the last run is kept in run.log next to <progress-file>. A run that exits
# 1 to 128 is a tool failure: it is counted in "failures", and one line with
# its exit status and last output lines is appended to "failures.log" in the
# same directory.
# iperf3 refusing a client with "the server is busy" (the loopback server
# runs one test at a time), runs ended by a signal and runs that fail once
# rt_workload_stop has created <state-root>/stopping (for example an iperf3
# client whose server was stopped first: "the server has terminated") are
# not counted.
rt_load_cmd_loop() {
    rlcm_end=$1
    rlcm_progress=$2
    rlcm_dir=${rlcm_progress%/*}
    shift 2
    rlcm_n=0
    rlcm_bad=0
    rm -f "$rlcm_dir/failures" "$rlcm_dir/failures.log"
    while ! rt_load_deadline_reached "$rlcm_end"; do
        "$@" >"$rlcm_dir/run.log" 2>&1
        rlcm_rc=$?
        if [ "$rlcm_rc" -eq 0 ]; then
            rlcm_n=$((rlcm_n + 1))
            printf '%s\n' "$rlcm_n" >"$rlcm_progress"
            continue
        fi
        if [ "$rlcm_rc" -le 128 ] && [ ! -e "${rlcm_dir%/*}/stopping" ] &&
            ! grep -q -e 'the server is busy' -e 'interrupt - ' "$rlcm_dir/run.log"; then
            rlcm_bad=$((rlcm_bad + 1))
            printf '%s\n' "$rlcm_bad" >"$rlcm_dir/failures"
            printf '%s exited %s after %s successful run(s): %s\n' "$1" "$rlcm_rc" "$rlcm_n" \
                "$(tail -n 3 "$rlcm_dir/run.log" | tr '\n' ' ')" >>"$rlcm_dir/failures.log"
        fi
        sleep 1
    done
}

# rt_mixed_load_start <state-root> <cpu-list> <end-uptime> <mem-mb> <io-mb>
# Start the realistic background load of the RT latency suites in owned
# sessions (rt_workload_start): one SCHED_OTHER busy loop per listed CPU,
# pinned with taskset when available; DRAM traffic (stress-ng --vm when
# installed, else dd passes over a <mem-mb> MiB buffer); storage writes with
# fsync and reads of an <io-mb> MiB file under <state-root>; a TCP stream over
# 127.0.0.1 when iperf3 is installed; and hackbench scheduler messaging when
# rt-tests provides it. Prints one "name: description" line per component.
# Sets RT_LOAD_SKIPPED to the components the image cannot provide. Returns 1
# when a component cannot start (rt_workload_confirm).
rt_mixed_load_start() {
    rmls_root=$1
    rmls_end=$3
    rmls_lib="$TOOLS/lib_rt.sh"
    RT_LOAD_SKIPPED=""
    mkdir -p "$rmls_root" || return 1
    : >"$rmls_root/progress-components" || return 1
    rmls_pin=1
    command -v taskset >/dev/null 2>&1 || rmls_pin=0
    for rmls_cpu in $(expand_cpu_list "$2"); do
        if [ "$rmls_pin" -eq 1 ]; then
            # shellcheck disable=SC2016
            rt_workload_start "$rmls_root" "cpu$rmls_cpu" '. "$1" && rt_load_cpu_loop "$2" "$3"' \
                "$rmls_lib" "$rmls_end" "$rmls_cpu" || return 1
            printf 'cpu%s: busy loop pinned to CPU%s\n' "$rmls_cpu" "$rmls_cpu"
        else
            # shellcheck disable=SC2016
            rt_workload_start "$rmls_root" "cpu$rmls_cpu" '. "$1" && rt_load_cpu_loop "$2"' \
                "$rmls_lib" "$rmls_end" || return 1
            printf 'cpu%s: busy loop, unpinned (no taskset)\n' "$rmls_cpu"
        fi
    done
    rmls_secs=$((rmls_end - $(get_monotonic_seconds)))
    if command -v stress-ng >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        rt_workload_start "$rmls_root" mem 'exec stress-ng --vm 1 --vm-bytes "$1"M --timeout "$2"s --verify --metrics-brief' \
            "$4" "$rmls_secs" || return 1
        printf 'stress-ng\n' >"$rmls_root/mem/tool"
        printf 'mem: stress-ng --vm 1 --vm-bytes %sM --verify\n' "$4"
    else
        # shellcheck disable=SC2016
        rt_workload_start "$rmls_root" mem '. "$1" && rt_load_mem_loop "$2" "$3" "$4"' \
            "$rmls_lib" "$rmls_end" "$4" "$rmls_root/mem/progress" || return 1
        printf 'dd\n' >"$rmls_root/mem/tool"
        printf 'mem\n' >>"$rmls_root/progress-components"
        printf 'mem: dd passes over a %s MiB buffer (no stress-ng)\n' "$4"
    fi
    # shellcheck disable=SC2016
    rt_workload_start "$rmls_root" io '. "$1" && rt_load_io_loop "$2" "$3" "$4" "$5"' \
        "$rmls_lib" "$rmls_end" "$rmls_root/io" "$5" "$rmls_root/io/progress" || return 1
    printf 'io\n' >>"$rmls_root/progress-components"
    printf 'io: %s MiB write with fsync and read back in %s\n' "$5" "$rmls_root/io"
    if command -v iperf3 >/dev/null 2>&1; then
        rmls_port=$((20000 + $$ % 10000))
        # shellcheck disable=SC2016
        if rt_workload_start "$rmls_root" net-server 'exec iperf3 -s -B 127.0.0.1 -p "$1"' "$rmls_port"; then
            sleep 1
            # shellcheck disable=SC2016
            rt_workload_start "$rmls_root" net-client \
                '. "$1" && rt_load_cmd_loop "$2" "$3" iperf3 -c 127.0.0.1 -p "$4" -t 5' \
                "$rmls_lib" "$rmls_end" "$rmls_root/net-client/progress" "$rmls_port" || return 1
            printf 'net-client\n' >>"$rmls_root/progress-components"
            printf 'net: iperf3 TCP stream over 127.0.0.1:%s\n' "$rmls_port"
        else
            return 1
        fi
    else
        RT_LOAD_SKIPPED="${RT_LOAD_SKIPPED:+$RT_LOAD_SKIPPED, }network loopback (iperf3 not installed)"
    fi
    if command -v hackbench >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        rt_workload_start "$rmls_root" sched '. "$1" && rt_load_cmd_loop "$2" "$3" hackbench -g 2 -l 200' \
            "$rmls_lib" "$rmls_end" "$rmls_root/sched/progress" || return 1
        printf 'sched\n' >>"$rmls_root/progress-components"
        printf 'sched: hackbench -g 2 -l 200 messaging\n'
    else
        RT_LOAD_SKIPPED="${RT_LOAD_SKIPPED:+$RT_LOAD_SKIPPED, }scheduler messaging (hackbench not installed)"
    fi
    rt_workload_confirm "$rmls_root"
}

# rt_mixed_load_verify <state-root>
# After rt_workload_stop, check what the load tools of rt_mixed_load_start
# reported. The stress-ng --vm log goes through stress_ng_verify_result: a
# "fail:" line (stress-vm.c reports bit errors with pr_fail) is a failure;
# when the session was stopped before stress-ng ended, the summary of that
# cut-short run is not judged. The iperf3 and hackbench loops report their
# counted failures (rt_load_cmd_loop). Prints one line per component, sets
# RT_LOAD_VERIFY_REASON and returns 1 when a tool reported a failure.
rt_mixed_load_verify() {
    RT_LOAD_VERIFY_REASON=""
    rmlv_rc=0
    if [ "$(cat "$1/mem/tool" 2>/dev/null)" = stress-ng ]; then
        rmlv_mode=""
        [ -s "$1/mem/status" ] || rmlv_mode=--stopped
        stress_ng_verify_result $rmlv_mode "$1/mem/log" vm >"$1/mem/verify"
        rmlv_vrc=$?
        while IFS= read -r rmlv_line; do
            printf 'mem: %s\n' "$rmlv_line"
        done <"$1/mem/verify"
        if [ "$rmlv_vrc" -eq 1 ]; then
            RT_LOAD_VERIFY_REASON="mem: stress-ng --vm reported a failure: $STRESS_NG_VERIFY_REASON, see $1/mem/log"
            rmlv_rc=1
        fi
    fi
    for rmlv_name in net-client sched; do
        [ -d "$1/$rmlv_name" ] || continue
        rmlv_bad=$(cat "$1/$rmlv_name/failures" 2>/dev/null)
        case "$rmlv_bad" in
            ''|*[!0-9]*) rmlv_bad=0 ;;
        esac
        printf '%s: %s successful run(s), %s failed run(s)\n' "$rmlv_name" \
            "$(rt_workload_progress "$1" "$rmlv_name")" "$rmlv_bad"
        [ "$rmlv_bad" -gt 0 ] || continue
        rmlv_first=$(sed -n '1p' "$1/$rmlv_name/failures.log")
        printf '%s: first failure: %s\n' "$rmlv_name" "$rmlv_first"
        RT_LOAD_VERIFY_REASON="${RT_LOAD_VERIFY_REASON:+$RT_LOAD_VERIFY_REASON; }$rmlv_name: $rmlv_bad failed run(s), first: ${rmlv_first% }, see $1/$rmlv_name/failures.log"
        rmlv_rc=1
    done
    return "$rmlv_rc"
}

# rt_mixed_load_progress <state-root>
# Print "name=count" for every rt_mixed_load_start component that counts its
# passes (dd memory passes, storage passes, iperf3 runs, hackbench runs), on
# one line, in start order.
rt_mixed_load_progress() {
    rmlp_out=""
    while IFS= read -r rmlp_name; do
        rmlp_out="$rmlp_out $rmlp_name=$(rt_workload_progress "$1" "$rmlp_name")"
    done <"$1/progress-components"
    printf '%s\n' "${rmlp_out# }"
}

# rt_mixed_load_stalled <before> <after>
# Compare two rt_mixed_load_progress lines and print the components whose
# count did not increase. Returns 0 when one stalled, 1 when all advanced.
rt_mixed_load_stalled() {
    printf '%s\n%s\n' "$1" "$2" | awk '
        NR == 1 { for (i = 1; i <= NF; i++) { split($i, kv, "="); b[kv[1]] = kv[2] + 0 } next }
        { for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[2] + 0 <= b[kv[1]]) { print kv[1]; s = 1 } } }
        END { exit !s }
    '
}

# rt_latency_cpu_selection [cpu-list]
# Print the measurement CPU list: [cpu-list] when every CPU in it is online
# and allowed to this process, else all online CPUs allowed to this process.
# Returns 1 with the reason on stderr for a malformed or unusable list.
rt_latency_cpu_selection() {
    rlcs_online=$(read_first_line /sys/devices/system/cpu/online)
    rlcs_allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status)
    if [ -z "$rlcs_online" ] || [ -z "$rlcs_allowed" ]; then
        echo "online CPUs (/sys/devices/system/cpu/online) or Cpus_allowed_list are unreadable" >&2
        return 1
    fi
    rlcs_usable=$(cpu_list_common "$rlcs_online" "$rlcs_allowed" | tr '\n' ',' | sed 's/,$//')
    if [ -z "${1:-}" ]; then
        printf '%s\n' "$rlcs_usable"
        return 0
    fi
    if ! kernel_cpu_list_valid "$1"; then
        echo "'$1' is not a CPU list such as 0-3,6" >&2
        return 1
    fi
    if ! rlcs_missing=$(cpu_list_missing "$1" "$rlcs_usable"); then
        echo "CPU $(printf '%s\n' "$rlcs_missing" | tr '\n' ' ')of '$1' is offline or not allowed (online=$rlcs_online allowed=$rlcs_allowed)" >&2
        return 1
    fi
    printf '%s\n' "$1"
}

# rt_latency_provenance <out-file> <testname>
# Log the RT runtime environment (rt_log_common_runtime_env) and write the
# build and measurement provenance as key=value lines to <out-file>: kernel
# release and version, latency engine, command line, online, isolated and
# nohz_full CPUs, clocksource and RT bandwidth settings.
rt_latency_provenance() {
    rt_log_common_runtime_env "$2" "$RT_LAT_BIN"
    {
        printf 'kernel_release=%s\n' "$(uname -r 2>/dev/null)"
        printf 'kernel_version=%s\n' "$(uname -v 2>/dev/null)"
        printf 'engine=%s\n' "$RT_LAT_ENGINE"
        printf 'engine_binary=%s\n' "$RT_LAT_BIN"
        printf 'engine_info=%s\n' "$RT_LAT_ENGINE_INFO"
        printf 'cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null)"
        for rlp_file in online isolated nohz_full; do
            printf 'cpu_%s=%s\n' "$rlp_file" "$(read_first_line "/sys/devices/system/cpu/$rlp_file")"
        done
        printf 'clocksource=%s\n' "$(read_first_line /sys/devices/system/clocksource/clocksource0/current_clocksource)"
        printf 'sched_rt_runtime_us=%s\n' "$(read_first_line /proc/sys/kernel/sched_rt_runtime_us)"
        printf 'sched_rt_period_us=%s\n' "$(read_first_line /proc/sys/kernel/sched_rt_period_us)"
        printf 'CONFIG_RT_GROUP_SCHED=%s\n' "$(kernel_config_state CONFIG_RT_GROUP_SCHED 2>/dev/null || printf 'unknown')"
    } >"$1"
    log_info "$2: engine=$RT_LAT_ENGINE ($RT_LAT_ENGINE_INFO) isolated=$(read_first_line /sys/devices/system/cpu/isolated) nohz_full=$(read_first_line /sys/devices/system/cpu/nohz_full)"
}
