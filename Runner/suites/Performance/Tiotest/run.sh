#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

TESTNAME="Tiotest"
RES_FILE="./${TESTNAME}.res"

# ---------------- Defaults (env overrides; CLI can override further) ----------------
OUT_DIR="${OUT_DIR:-./tiotest_out}"

ITERATIONS="${ITERATIONS:-1}"
THREADS_LIST="${THREADS_LIST:-1 4}"

TIOTEST_DIR="${TIOTEST_DIR:-}"
USE_RAW="${USE_RAW:-0}"
OFFSET_MB="${OFFSET_MB:-}"
OFFSET_FIRST="${OFFSET_FIRST:-0}"

SEQ_BLOCK_SIZE="${SEQ_BLOCK_SIZE:-524288}"
SEQ_FILE_SIZE_MB="${SEQ_FILE_SIZE_MB:-1024}"

RND_BLOCK_SIZE="${RND_BLOCK_SIZE:-4096}"
RND_FILE_SIZE_MB="${RND_FILE_SIZE_MB:-1}"
RND_OPS="${RND_OPS:-12500}"

MODE_LIST="${MODE_LIST:-seqwr seqrd rndwr rndrd}"

HIDE_LATENCY="${HIDE_LATENCY:-1}"
TERSE="${TERSE:-0}"
SEQ_WRITE_PHASE="${SEQ_WRITE_PHASE:-0}"
SYNC_WRITES="${SYNC_WRITES:-0}"
CONSISTENCY="${CONSISTENCY:-0}"
INTEGRITY_CHECK="${INTEGRITY_CHECK:-1}"
INTEGRITY_FILE_MB="${INTEGRITY_FILE_MB:-64}"
DEBUG_LEVEL="${DEBUG_LEVEL:-}"

DROP_CACHES="${DROP_CACHES:-0}"
SET_PERF_GOV="${SET_PERF_GOV:-1}"
REQUIRE_NON_TMPFS="${REQUIRE_NON_TMPFS:-1}"

BASELINE_FILE="${BASELINE_FILE:-}"
ALLOWED_DEVIATION="${ALLOWED_DEVIATION:-0.10}"

STANDALONE="${STANDALONE:-0}"

TIOTEST_BIN="${TIOTEST_BIN:-tiotest}"

usage() {
  cat <<EOF
$TESTNAME

Runs tiotest sequential + random tests for one or more thread counts, for N iterations.

ENV (defaults shown):
  OUT_DIR=$OUT_DIR
  ITERATIONS=$ITERATIONS
  THREADS_LIST=$THREADS_LIST
  TIOTEST_BIN=$TIOTEST_BIN
  TIOTEST_DIR=${TIOTEST_DIR:-"(auto)"}
  USE_RAW=$USE_RAW
  OFFSET_MB=$OFFSET_MB
  OFFSET_FIRST=$OFFSET_FIRST
  MODE_LIST=$MODE_LIST
  SEQ_BLOCK_SIZE=$SEQ_BLOCK_SIZE
  SEQ_FILE_SIZE_MB=$SEQ_FILE_SIZE_MB
  RND_BLOCK_SIZE=$RND_BLOCK_SIZE
  RND_FILE_SIZE_MB=$RND_FILE_SIZE_MB
  RND_OPS=$RND_OPS
  HIDE_LATENCY=$HIDE_LATENCY
  TERSE=$TERSE
  SEQ_WRITE_PHASE=$SEQ_WRITE_PHASE
  SYNC_WRITES=$SYNC_WRITES
  CONSISTENCY=$CONSISTENCY
  INTEGRITY_CHECK=$INTEGRITY_CHECK
  INTEGRITY_FILE_MB=$INTEGRITY_FILE_MB
  DEBUG_LEVEL=$DEBUG_LEVEL
  DROP_CACHES=$DROP_CACHES
  SET_PERF_GOV=$SET_PERF_GOV
  REQUIRE_NON_TMPFS=$REQUIRE_NON_TMPFS
  BASELINE_FILE=$BASELINE_FILE
  ALLOWED_DEVIATION=$ALLOWED_DEVIATION
  STANDALONE=$STANDALONE

CLI options:
  --out-dir DIR
  --iterations N
  --threads-list "1 4 8"
  --tiotest-bin PATH
  --tiotest-dir DIR_OR_DEV  empty or unset: picked, see the README
  --use-raw 0|1
  --offset-mb N
  --offset-first 0|1
  --mode-list "seqwr seqrd rndwr rndrd"
  --seq-block BYTES
  --seq-file-mb MB
  --rnd-block BYTES
  --rnd-file-mb MB
  --rnd-ops N
  --hide-latency 0|1
  --terse 0|1
  --seq-write-phase 0|1
  --sync-writes 0|1
  --consistency 0|1
  --integrity-check 0|1     one sequential write+read pass with -c after the KPI runs
  --integrity-file-mb MB    file size per thread of that pass
  --debug-level N
  --drop-caches 0|1
  --set-perf-gov 0|1
  --require-non-tmpfs 0|1
  --baseline FILE
  --delta FLOAT
  --standalone 0|1
  -h, --help
EOF
}

# ---------------- CLI parsing ----------------
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;

    --out-dir) OUT_DIR=$2; shift 2 ;;
    --iterations) ITERATIONS=$2; shift 2 ;;
    --threads-list) THREADS_LIST=$2; shift 2 ;;
    --tiotest-bin) TIOTEST_BIN=$2; shift 2 ;;

    --tiotest-dir) TIOTEST_DIR=$2; shift 2 ;;
    --use-raw) USE_RAW=$2; shift 2 ;;
    --offset-mb) OFFSET_MB=$2; shift 2 ;;
    --offset-first) OFFSET_FIRST=$2; shift 2 ;;

    --mode-list) MODE_LIST=$2; shift 2 ;;

    --seq-block) SEQ_BLOCK_SIZE=$2; shift 2 ;;
    --seq-file-mb) SEQ_FILE_SIZE_MB=$2; shift 2 ;;
    --rnd-block) RND_BLOCK_SIZE=$2; shift 2 ;;
    --rnd-file-mb) RND_FILE_SIZE_MB=$2; shift 2 ;;
    --rnd-ops) RND_OPS=$2; shift 2 ;;

    --hide-latency) HIDE_LATENCY=$2; shift 2 ;;
    --terse) TERSE=$2; shift 2 ;;
    --seq-write-phase) SEQ_WRITE_PHASE=$2; shift 2 ;;
    --sync-writes) SYNC_WRITES=$2; shift 2 ;;
    --consistency) CONSISTENCY=$2; shift 2 ;;
    --integrity-check) INTEGRITY_CHECK=$2; shift 2 ;;
    --integrity-file-mb) INTEGRITY_FILE_MB=$2; shift 2 ;;
    --debug-level) DEBUG_LEVEL=$2; shift 2 ;;

    --drop-caches) DROP_CACHES=$2; shift 2 ;;
    --set-perf-gov) SET_PERF_GOV=$2; shift 2 ;;
    --require-non-tmpfs) REQUIRE_NON_TMPFS=$2; shift 2 ;;

    --baseline) BASELINE_FILE=$2; shift 2 ;;
    --delta) ALLOWED_DEVIATION=$2; shift 2 ;;
    --standalone) STANDALONE=$2; shift 2 ;;
    --) shift; break ;;
    -*)
      echo "[ERROR] Unknown option: $1" >&2
      usage
      exit 2
      ;;
    *)
      echo "[ERROR] Unexpected argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

# ---------------- locate and source init_env → functestlib.sh + lib_performance.sh ----------------
if [ "$STANDALONE" = "1" ]; then
  : "${TOOLS:=}"
else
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
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR). Use --standalone 1 to bypass." >&2
    exit 1
  fi

  if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
  fi
fi

if [ -z "${TOOLS:-}" ] || [ ! -f "$TOOLS/functestlib.sh" ] || [ ! -f "$TOOLS/lib_performance.sh" ]; then
  echo "[ERROR] Missing TOOLS/functestlib.sh or TOOLS/lib_performance.sh. (TOOLS=$TOOLS)" >&2
  exit 1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

: >"$RES_FILE"
mkdir -p "$OUT_DIR" 2>/dev/null || true

# Baseline gating is opt-in (--baseline FILE, YAML BASELINE_FILE): the
# example thresholds in tiotest_baseline.conf were met only on tmpfs, and no
# absolute rate holds across storage parts. Without a baseline the suite
# verifies that tiotest ran and its report parsed, and reports the rates.

# Space a file-system run needs: tiotest writes one file of the run's file
# size per thread and removes it when it exits, so the most threads times
# the largest file size, plus 32 MiB to spare (0 when a value is not a
# number).
tio_need_kb=$(awk -v tl="$THREADS_LIST" -v s="$SEQ_FILE_SIZE_MB" -v r="$RND_FILE_SIZE_MB" \
  -v i="$INTEGRITY_FILE_MB" -v ic="$INTEGRITY_CHECK" 'BEGIN {
    n = split(tl, a, " ")
    t = 0
    for (k = 1; k <= n; k++) if (a[k] ~ /^[0-9]+$/ && a[k] + 0 > t) t = a[k] + 0
    m = 0
    if (s ~ /^[0-9]+$/ && s + 0 > m) m = s + 0
    if (r ~ /^[0-9]+$/ && r + 0 > m) m = r + 0
    if (ic == "1" && i ~ /^[0-9]+$/ && i + 0 > m) m = i + 0
    if (t == 0 || m == 0) print 0
    else printf "%.0f\n", t * m * 1024 + 32768
  }')

# Pick TIOTEST_DIR when it is not set or empty (the YAML default): in file
# system mode the usual directory when it is on storage with room, else
# tiotest_fileio under the working directory when that is. On Yocto images
# /var/tmp links to the tmpfs /var/volatile/tmp (and /tmp is tmpfs on most
# images), so the KPIs would otherwise measure RAM.
TIOTEST_DIR_AUTO=0
tio_why=""
if [ -z "$TIOTEST_DIR" ]; then
  if [ "$USE_RAW" = "1" ]; then
    TIOTEST_DIR="/dev/sda"
  else
    TIOTEST_DIR_AUTO=1
    if [ -d /var/tmp ] && [ -w /var/tmp ]; then
      tio_default="/var/tmp/tiotest_fileio"
    else
      tio_default="/tmp/tiotest_fileio"
    fi
    if perf_storage_dir_pick "$tio_need_kb" "$tio_default" "$(pwd -P)/tiotest_fileio"; then
      TIOTEST_DIR=$PERF_STORAGE_DIR
      if [ "$TIOTEST_DIR" != "$tio_default" ]; then
        log_info "TIOTEST_DIR: $PERF_STORAGE_DIR_WHY, so using $TIOTEST_DIR on $(perf_path_fstype "$TIOTEST_DIR"): the KPIs measure storage (--tiotest-dir overrides)"
      fi
    else
      TIOTEST_DIR=$tio_default
      tio_why=$PERF_STORAGE_DIR_WHY
    fi
  fi
fi

if [ -n "$BASELINE_FILE" ] && [ ! -f "$BASELINE_FILE" ]; then
  log_warn "Baseline file set but not found: $BASELINE_FILE (will run report-only)"
  BASELINE_FILE=""
fi

# shellcheck disable=SC2317  # cleanup is invoked via trap
cleanup() {
  # tiotest unlinks its data files when it ends normally, but exits from
  # the worker thread on an I/O or -c error and leaves them. In the
  # directory it picked, the suite removes them (_tiotest_pidN.thrN, and
  # _N_tiotest.N from tiobench 0.3.3) and then the directory.
  if [ "$TIOTEST_DIR_AUTO" = "1" ]; then
    rm -f "$TIOTEST_DIR"/_tiotest_pid*.thr* "$TIOTEST_DIR"/_*_tiotest.* 2>/dev/null
    rmdir "$TIOTEST_DIR" 2>/dev/null || true
  fi
  restore_governor 2>/dev/null || true
}
trap cleanup EXIT

# Clock sanity
if command -v ensure_reasonable_clock >/dev/null 2>&1; then
  log_info "Ensuring system clock is reasonable before tiotest..."
  if ! ensure_reasonable_clock; then
    log_error "Clock is not reasonable; benchmark timestamps/gating may be invalid."
  fi
else
  log_info "ensure_reasonable_clock() not available, continuing."
fi

log_info "Tiotest runner starting"
log_info "OUTDIR=$OUT_DIR BASELINE=${BASELINE_FILE:-none} DELTA=$ALLOWED_DEVIATION ITERATIONS=$ITERATIONS"
log_info "THREADS_LIST=$THREADS_LIST MODE_LIST=$MODE_LIST"
log_info "TIOTEST_BIN=$TIOTEST_BIN USE_RAW=$USE_RAW TIOTEST_DIR=$TIOTEST_DIR offset_mb=${OFFSET_MB:-none} offset_first=$OFFSET_FIRST"
log_info "SEQ blk=$SEQ_BLOCK_SIZE file_mb=$SEQ_FILE_SIZE_MB RND blk=$RND_BLOCK_SIZE file_mb=$RND_FILE_SIZE_MB ops=$RND_OPS"
log_info "FLAGS hide_lat=$HIDE_LATENCY terse=$TERSE W=$SEQ_WRITE_PHASE S=$SYNC_WRITES c=$CONSISTENCY D=${DEBUG_LEVEL:-none}"
log_info "INTEGRITY check=$INTEGRITY_CHECK file_mb=$INTEGRITY_FILE_MB"
[ "$TERSE" = "1" ] && log_info "TERSE: tiotest -T prints write:/rwrite:/read:/rread: lines instead of the result table; rates and the row checks use those lines"
log_info "STABILITY drop_caches=$DROP_CACHES set_perf_gov=$SET_PERF_GOV require_non_tmpfs=$REQUIRE_NON_TMPFS"

perf_clock_sanity_warn 2>/dev/null || true

# ---------------- deps check ----------------
if ! check_dependencies awk sed grep date tee "$TIOTEST_BIN"; then
  log_skip "$TESTNAME SKIP - missing one or more dependencies: awk sed grep date tee $TIOTEST_BIN"
  echo "$TESTNAME SKIP" >"$RES_FILE"
  exit 0
fi

if [ "$SET_PERF_GOV" = "1" ]; then
  set_performance_governor 2>/dev/null || true
fi

# Path checks
if [ "$USE_RAW" = "1" ]; then
  if [ ! -b "$TIOTEST_DIR" ]; then
    log_skip "$TESTNAME SKIP - USE_RAW=1 but TIOTEST_DIR not a block device: $TIOTEST_DIR"
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
  fi
else
  if ! mkdir -p "$TIOTEST_DIR" 2>/dev/null; then
    log_skip "$TESTNAME SKIP - TIOTEST_DIR not creatable: $TIOTEST_DIR"
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
  fi
  if [ ! -w "$TIOTEST_DIR" ]; then
    log_skip "$TESTNAME SKIP - TIOTEST_DIR not writable: $TIOTEST_DIR"
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
  fi
  tio_fstype=$(perf_path_fstype "$TIOTEST_DIR")
  if [ "$REQUIRE_NON_TMPFS" = "1" ] && perf_is_tmpfs_path "$TIOTEST_DIR"; then
    if [ -n "$tio_why" ]; then
      log_skip "$TESTNAME SKIP - no storage-backed directory with $((tio_need_kb / 1024)) MiB for tiotest ($tio_why): use --tiotest-dir on a storage-backed path, a smaller --seq-file-mb or --threads-list, or --require-non-tmpfs 0"
    else
      log_skip "$TESTNAME SKIP - TIOTEST_DIR $TIOTEST_DIR is on $tio_fstype, not a storage file system: use --tiotest-dir on a storage-backed path, or --require-non-tmpfs 0"
    fi
    echo "$TESTNAME SKIP" >"$RES_FILE"
    exit 0
  fi
  if [ -n "$tio_why" ]; then
    log_warn "TIOTEST_DIR: no storage-backed directory with room for tiotest ($tio_why); using $TIOTEST_DIR on $tio_fstype"
  fi
  if tio_free_kb=$(dir_free_kb "$TIOTEST_DIR"); then
    log_info "TIOTEST_DIR=$TIOTEST_DIR fstype=$tio_fstype free=$((tio_free_kb / 1024)) MiB need=$((tio_need_kb / 1024)) MiB (most threads x largest file size, 32 MiB spare)"
    if [ "$tio_free_kb" -lt "$tio_need_kb" ]; then
      log_skip "$TESTNAME SKIP - TIOTEST_DIR $TIOTEST_DIR ($tio_fstype) has $((tio_free_kb / 1024)) MiB free, tiotest needs $((tio_need_kb / 1024)) MiB: use --tiotest-dir on a larger storage-backed file system, or a smaller --seq-file-mb or --threads-list"
      echo "$TESTNAME SKIP" >"$RES_FILE"
      exit 0
    fi
  else
    log_warn "TIOTEST_DIR=$TIOTEST_DIR fstype=$tio_fstype: free space unknown (df failed), need $((tio_need_kb / 1024)) MiB"
  fi
fi

suite_rc=0
gate_fail=0
tool_fail=0
tool_fail_reason=""

# tiotest_check_log <label> <log> [rows]
# Check one tiotest log for the failures tiotest prints before it exits
# (consistency check, I/O and open errors, thread start) and, with [rows],
# that those result rows have a nonzero rate. The KPI parsing ignores the
# errors and the exit status is not kept, so a run that stopped early could
# still leave a Write row behind.
tiotest_check_log() {
  tcl_label=$1
  tcl_log=$2
  perf_tiotest_verify_result "$tcl_log" "${3:-}" "$TIOTEST_DIR"
  tcl_rc=$?
  if [ "$tcl_rc" -eq 1 ]; then
    log_fail "$tcl_label: tiotest reported a failure: $PERF_TIOTEST_VERIFY_REASON (log tail below)"
    tail -n 40 "$tcl_log" >"$tcl_log.tail" 2>/dev/null || true
    log_file_with_label "tiotest $tcl_label" "$tcl_log.tail" 40
    tool_fail=$((tool_fail + 1))
    if [ -z "$tool_fail_reason" ]; then
      tool_fail_reason="$tcl_label: $PERF_TIOTEST_VERIFY_REASON"
    fi
    return 1
  fi
  if [ "$tcl_rc" -ne 0 ]; then
    log_warn "$tcl_label: $PERF_TIOTEST_VERIFY_REASON"
  fi
  return 0
}

summary="$OUT_DIR/tiotest_summary.txt"
metrics="$OUT_DIR/tiotest_metrics.tsv"
parse_fail=0
parse_fail_reason=""
# What the KPIs measure: the storage behind TIOTEST_DIR and, per thread
# count, whether the read-back can come from the page cache.
if [ "$USE_RAW" = "1" ]; then
  TIO_STORAGE="raw device $TIOTEST_DIR"
else
  mkdir -p "$TIOTEST_DIR" 2>/dev/null || true
  TIO_STORAGE="$TIOTEST_DIR $(perf_storage_device_desc "$TIOTEST_DIR")"
fi
log_info "STORAGE $TIO_STORAGE"
if [ -n "$BASELINE_FILE" ]; then
  log_info "Baseline gating on: $BASELINE_FILE (delta $ALLOWED_DEVIATION)"
else
  log_info "Baseline gating off (opt-in with --baseline FILE, for example $SCRIPT_DIR/tiotest_baseline.conf): the rates are reported as KPI rows, the verdict is that tiotest ran, verified its data and its report parsed"
fi
: >"$summary"
: >"$metrics"

ITER_LIST=$(awk -v n="$ITERATIONS" 'BEGIN{for (k=1;k<=n;k++) printf "%d ", k}')

# Determine if we need seq and/or rnd runs
NEED_SEQ=0
NEED_RND=0
for m in $MODE_LIST; do
  case "$m" in
    seqwr|seqrd) NEED_SEQ=1 ;;
    rndwr|rndrd) NEED_RND=1 ;;
  esac
done

# If latency is hidden, don't track/print latency fields (avoids "unknown")
WANT_LAT=1
if [ "$HIDE_LATENCY" = "1" ]; then
  WANT_LAT=0
fi

# Pre-create per-mode value files only for requested modes
for tt in $THREADS_LIST; do
  for mode in $MODE_LIST; do
    : >"$OUT_DIR/${mode}_mbps_t${tt}.values" 2>/dev/null || true
    : >"$OUT_DIR/${mode}_iops_t${tt}.values" 2>/dev/null || true
    if [ "$WANT_LAT" = "1" ]; then
      : >"$OUT_DIR/${mode}_latavg_t${tt}.values" 2>/dev/null || true
      : >"$OUT_DIR/${mode}_latmax_t${tt}.values" 2>/dev/null || true
      : >"$OUT_DIR/${mode}_pct2s_t${tt}.values" 2>/dev/null || true
      : >"$OUT_DIR/${mode}_pct10s_t${tt}.values" 2>/dev/null || true
    fi
  done
done

for tt in $THREADS_LIST; do
  for it in $ITER_LIST; do
    if [ "$DROP_CACHES" = "1" ]; then
      tiotest_drop_caches_best_effort 2>/dev/null || true
    fi

    if [ "$NEED_SEQ" = "1" ]; then
      logf_seq="$OUT_DIR/tiotest_seq_t${tt}_iter${it}.log"
      if ! perf_tiotest_run_seq_pair \
        "$TIOTEST_BIN" "$tt" "$TIOTEST_DIR" "$USE_RAW" \
        "$SEQ_BLOCK_SIZE" "$SEQ_FILE_SIZE_MB" \
        "$HIDE_LATENCY" "$TERSE" "$SEQ_WRITE_PHASE" "$SYNC_WRITES" "$CONSISTENCY" "$DEBUG_LEVEL" \
        "$OFFSET_MB" "$OFFSET_FIRST" \
        "$logf_seq" "$metrics"
      then
        log_fail "tiotest: the seq report did not parse into Write/Read rates threads=$tt iter=$it (log tail below)"
        tail -n 40 "$logf_seq" >"$logf_seq.tail" 2>/dev/null || true
        log_file_with_label "tiotest seq threads=$tt iter=$it" "$logf_seq.tail" 40
        parse_fail=$((parse_fail + 1))
        [ -n "$parse_fail_reason" ] || parse_fail_reason="seq threads=$tt iter=$it"
      fi
      tiotest_check_log "seq threads=$tt iter=$it" "$logf_seq" "Write Read" || true
    fi

    if [ "$NEED_RND" = "1" ]; then
      logf_rnd="$OUT_DIR/tiotest_rnd_t${tt}_iter${it}.log"
      if ! perf_tiotest_run_rnd_pair \
        "$TIOTEST_BIN" "$tt" "$TIOTEST_DIR" "$USE_RAW" \
        "$RND_BLOCK_SIZE" "$RND_FILE_SIZE_MB" "$RND_OPS" \
        "$HIDE_LATENCY" "$TERSE" "$SEQ_WRITE_PHASE" "$SYNC_WRITES" "$CONSISTENCY" "$DEBUG_LEVEL" \
        "$OFFSET_MB" "$OFFSET_FIRST" \
        "$logf_rnd" "$metrics"
      then
        log_fail "tiotest: the rnd report did not parse into Random Write/Read rates threads=$tt iter=$it (log tail below)"
        tail -n 40 "$logf_rnd" >"$logf_rnd.tail" 2>/dev/null || true
        log_file_with_label "tiotest rnd threads=$tt iter=$it" "$logf_rnd.tail" 40
        parse_fail=$((parse_fail + 1))
        [ -n "$parse_fail_reason" ] || parse_fail_reason="rnd threads=$tt iter=$it"
      fi
      tiotest_check_log "rnd threads=$tt iter=$it" "$logf_rnd" "Random_Write Random_Read" || true
    fi

    # Emit per-mode ITER summary + append values
    for mode in $MODE_LIST; do
      mbps=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$3} END{print v}' "$metrics" 2>/dev/null)
      iops=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$4} END{print v}' "$metrics" 2>/dev/null)

      perf_append_if_number "$OUT_DIR/${mode}_mbps_t${tt}.values" "$mbps"
      perf_append_if_number "$OUT_DIR/${mode}_iops_t${tt}.values" "$iops"

      if [ "$WANT_LAT" = "1" ]; then
        lat_avg=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$5} END{print v}' "$metrics" 2>/dev/null)
        lat_max=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$6} END{print v}' "$metrics" 2>/dev/null)
        pct2=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$7} END{print v}' "$metrics" 2>/dev/null)
        pct10=$(awk -v m="$mode" -v t="$tt" '($1==m && $2==t){v=$8} END{print v}' "$metrics" 2>/dev/null)

        perf_append_if_number "$OUT_DIR/${mode}_latavg_t${tt}.values" "$lat_avg"
        perf_append_if_number "$OUT_DIR/${mode}_latmax_t${tt}.values" "$lat_max"
        perf_append_if_number "$OUT_DIR/${mode}_pct2s_t${tt}.values" "$pct2"
        perf_append_if_number "$OUT_DIR/${mode}_pct10s_t${tt}.values" "$pct10"

        log_info "ITER_SUMMARY threads=$tt iter=$it/$ITERATIONS mode=$mode mbps=$(perf_norm_metric "$mbps") iops=$(perf_norm_metric "$iops") lat_avg_ms=$(perf_norm_metric "$lat_avg") lat_max_ms=$(perf_norm_metric "$lat_max") pct_gt2s=$(perf_norm_metric "$pct2") pct_gt10s=$(perf_norm_metric "$pct10")"
      else
        log_info "ITER_SUMMARY threads=$tt iter=$it/$ITERATIONS mode=$mode mbps=$(perf_norm_metric "$mbps") iops=$(perf_norm_metric "$iops") lat=hidden"
      fi
    done
  done

  # -------- KPI rows per thread --------
  # tiotest reads each file right after writing it; the drop before each
  # iteration does not reach that read, so a dataset within MemAvailable is
  # read from the page cache.
  read_src=$(perf_read_cache_state "$(awk -v t="$tt" -v s="$SEQ_FILE_SIZE_MB" 'BEGIN { printf "%.0f\n", t * s * 1024 }')")
  read_src_rnd=$(perf_read_cache_state "$(awk -v t="$tt" -v s="$RND_FILE_SIZE_MB" 'BEGIN { printf "%.0f\n", t * s * 1024 }')")
  for mode in $MODE_LIST; do
    case "$mode" in
      seqrd) src=$read_src ;;
      rndrd) src=$read_src_rnd ;;
      *) src="write" ;;
    esac
    log_info "KPI tiotest threads=$tt mode=$mode avg_mbps=$(perf_norm_metric "$(perf_values_avg "$OUT_DIR/${mode}_mbps_t${tt}.values")") avg_iops=$(perf_norm_metric "$(perf_values_avg "$OUT_DIR/${mode}_iops_t${tt}.values")") iterations=$(grep -c . "$OUT_DIR/${mode}_mbps_t${tt}.values" 2>/dev/null) source=$src storage=$TIO_STORAGE"
  done

  # -------- Averages per thread --------
  {
    echo "Threads=$tt"
    for mode in $MODE_LIST; do
      a_mbps=$(perf_values_avg "$OUT_DIR/${mode}_mbps_t${tt}.values")
      a_iops=$(perf_values_avg "$OUT_DIR/${mode}_iops_t${tt}.values")

      echo " ${mode}_avg_mbps : $(perf_norm_metric "$a_mbps")"
      echo " ${mode}_avg_iops : $(perf_norm_metric "$a_iops")"

      if [ "$WANT_LAT" = "1" ]; then
        a_latavg=$(perf_values_avg "$OUT_DIR/${mode}_latavg_t${tt}.values")
        a_latmax=$(perf_values_avg "$OUT_DIR/${mode}_latmax_t${tt}.values")
        a_pct2=$(perf_values_avg "$OUT_DIR/${mode}_pct2s_t${tt}.values")
        a_pct10=$(perf_values_avg "$OUT_DIR/${mode}_pct10s_t${tt}.values")

        echo " ${mode}_avg_lat_avg_ms : $(perf_norm_metric "$a_latavg")"
        echo " ${mode}_avg_lat_max_ms : $(perf_norm_metric "$a_latmax")"
        echo " ${mode}_avg_pct_gt2s : $(perf_norm_metric "$a_pct2")"
        echo " ${mode}_avg_pct_gt10s : $(perf_norm_metric "$a_pct10")"
      fi
    done
  } >>"$summary"

  # -------- Baseline gating (if helper exists) --------
  if [ -n "$BASELINE_FILE" ] && command -v perf_tiotest_gate_eval_line_safe >/dev/null 2>&1; then
    for mode in $MODE_LIST; do
      a_mbps=$(perf_values_avg "$OUT_DIR/${mode}_mbps_t${tt}.values")
      a_iops=$(perf_values_avg "$OUT_DIR/${mode}_iops_t${tt}.values")

      if [ -n "$a_mbps" ]; then
        line=$(perf_tiotest_gate_eval_line_safe "$BASELINE_FILE" "tiotest" "$tt" "${mode}_mbps" "$a_mbps" "$ALLOWED_DEVIATION")
        rc=$?
        base=$(kv "$line" "baseline"); goal=$(kv "$line" "goal"); op=$(kv "$line" "op"); score=$(kv "$line" "score_pct"); status=$(kv "$line" "status")
        log_info "GATE tiotest ${mode}_mbps threads=$tt avg=$a_mbps baseline=${base:-NA} goal=${op}${goal:-NA} delta=$ALLOWED_DEVIATION score_pct=${score:-NA} status=${status:-NA}"
        echo " gate_${mode}_mbps : status=${status:-NA} baseline=${base:-NA} goal=${op}${goal:-NA} score_pct=${score:-NA} delta=$ALLOWED_DEVIATION" >>"$summary"
        [ "$rc" -eq 1 ] && gate_fail=1
      fi

      case "$mode" in
        rndwr|rndrd)
          if [ -n "$a_iops" ]; then
            line=$(perf_tiotest_gate_eval_line_safe "$BASELINE_FILE" "tiotest" "$tt" "${mode}_iops" "$a_iops" "$ALLOWED_DEVIATION")
            rc=$?
            base=$(kv "$line" "baseline"); goal=$(kv "$line" "goal"); op=$(kv "$line" "op"); score=$(kv "$line" "score_pct"); status=$(kv "$line" "status")
            log_info "GATE tiotest ${mode}_iops threads=$tt avg=$a_iops baseline=${base:-NA} goal=${op}${goal:-NA} delta=$ALLOWED_DEVIATION score_pct=${score:-NA} status=${status:-NA}"
            echo " gate_${mode}_iops : status=${status:-NA} baseline=${base:-NA} goal=${op}${goal:-NA} score_pct=${score:-NA} delta=$ALLOWED_DEVIATION" >>"$summary"
            [ "$rc" -eq 1 ] && gate_fail=1
          fi
          ;;
      esac
    done
  fi

  echo >>"$summary"
done

# ---------------- Data integrity pass ----------------
# The KPI runs do not use -c by default. One sequential write+read run with
# -c fills each thread's block with random bytes once and keeps its CRC;
# tiotest then compares the CRC of every block it reads back and stops with
# "consistency check failed at offset N" on a mismatch. It runs after the KPI
# runs so their numbers are unchanged.
if [ "$INTEGRITY_CHECK" = "1" ] && [ "$CONSISTENCY" = "1" ]; then
  log_info "Integrity pass not needed: the KPI runs already used -c"
elif [ "$INTEGRITY_CHECK" = "1" ]; then
  int_tt=""
  for t in $THREADS_LIST; do int_tt=$t; done
  [ -n "$int_tt" ] || int_tt=1
  int_log="$OUT_DIR/tiotest_integrity.log"
  : >"$int_log" 2>/dev/null || true
  # In raw mode thread i writes at i x (offset + file size) on the device,
  # so the pass stays inside the region the sequential KPI runs already
  # use: at most --seq-file-mb per thread.
  int_mb=$INTEGRITY_FILE_MB
  if [ "$USE_RAW" = "1" ] && [ "$SEQ_FILE_SIZE_MB" -lt "$int_mb" ] 2>/dev/null; then
    int_mb=$SEQ_FILE_SIZE_MB
    log_info "Integrity pass: raw mode, file size bounded to --seq-file-mb $SEQ_FILE_SIZE_MB MB per thread (asked for $INTEGRITY_FILE_MB)"
  fi
  int_args=$(tiotest_build_common_args "$int_tt" "$TIOTEST_DIR" "$USE_RAW" "$SEQ_BLOCK_SIZE" "$int_mb" "" \
    1 0 0 0 1 "" "$OFFSET_MB" "$OFFSET_FIRST")
  # As root, -F drops the page cache before each test, so the read-back
  # check reads from the device (tiotest flush_caches() needs root and a
  # writable /proc/sys/vm/drop_caches, and the test stops before any I/O
  # when the flush fails). The file is opened for appending, which writes
  # nothing, because BusyBox "test -w" is always true for root, also on a
  # read-only /proc/sys. tiobench 0.3.3, which meta-oe ships, has no -F
  # and exits on it, so it is added only when "tiotest -h" lists it.
  int_flush="no (needs root)"
  if [ "$(id -u 2>/dev/null)" = "0" ]; then
    if ! (: >>/proc/sys/vm/drop_caches) 2>/dev/null; then
      int_flush="no (drop_caches not writable)"
    elif "$TIOTEST_BIN" -h 2>&1 | grep -Eq '^[[:space:]]*-F([[:space:]]|$)'; then
      int_args="$int_args -F"
      int_flush=yes
    else
      int_flush="no (this tiotest has no -F)"
    fi
  fi
  log_info "Integrity pass: threads=$int_tt file_mb=$int_mb block=$SEQ_BLOCK_SIZE cache_flush=$int_flush"
  log_info "RUN: $TIOTEST_BIN $int_args -k 1 -k 3"
  # shellcheck disable=SC2086
  "$TIOTEST_BIN" $int_args -k 1 -k 3 >>"$int_log" 2>&1
  int_rc=$?
  # perf_tiotest_verify_result reads this line.
  echo "# tiotest exit status: $int_rc" >>"$int_log"
  int_wr=$(tiotest_extract_mbps "$int_log" "Write" 2>/dev/null || true)
  int_rd=$(tiotest_extract_mbps "$int_log" "Read" 2>/dev/null || true)
  log_info "Integrity pass: rc=$int_rc write_mbps=${int_wr:-missing} read_mbps=${int_rd:-missing}"
  # Both rows must be there with a nonzero rate, else not every block was
  # written and read back; a nonzero exit fails it too.
  if tiotest_check_log "integrity" "$int_log" "Write Read"; then
    log_info "Integrity pass: every block read back matched its CRC"
  fi
  echo "integrity : rc=$int_rc write_mbps=${int_wr:-missing} read_mbps=${int_rd:-missing}" >>"$summary"
fi

log_info "Final summary written → $summary"
log_info "----- TIOTEST SUMMARY (stdout) -----"
cat "$summary" || true
log_info "----- END SUMMARY -----"

if [ "$tool_fail" -ne 0 ]; then
  log_fail "$TESTNAME FAIL - tiotest reported a failure in $tool_fail run(s), first: $tool_fail_reason"
  echo "$TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi
if [ "$parse_fail" -ne 0 ]; then
  log_fail "$TESTNAME FAIL - the tiotest report did not parse into rates in $parse_fail run(s), first: $parse_fail_reason"
  echo "$TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

# latency strict check applies only when we actually collected latency
if [ "$HIDE_LATENCY" != "1" ]; then
  if command -v perf_tiotest_latency_strict_check >/dev/null 2>&1; then
    if ! perf_tiotest_latency_strict_check "$summary"; then
      log_fail "$TESTNAME FAIL - latency threshold breach"
      echo "$TESTNAME FAIL" >"$RES_FILE"
      exit 1
    fi
  fi
fi

if [ -n "$BASELINE_FILE" ] && [ "$gate_fail" -ne 0 ]; then
  log_fail "$TESTNAME FAIL - one or more KPIs did not meet baseline thresholds"
  echo "$TESTNAME FAIL" >"$RES_FILE"
  exit 1
fi

if [ -n "$BASELINE_FILE" ]; then
  log_pass "$TESTNAME PASS - tiotest ran without errors, its report parsed and every KPI met $BASELINE_FILE"
else
  log_pass "$TESTNAME PASS - tiotest ran without errors and its report parsed; the rates are in the KPI rows above (no baseline gating)"
fi
echo "$TESTNAME PASS" >"$RES_FILE"
exit "$suite_rc"
