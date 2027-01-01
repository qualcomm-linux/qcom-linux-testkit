#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause# Common performance-related helpers for KPI-style tests.

# ---------------------------------------------------------------------------
# Logging fallback (avoid repeated command -v checks)
# If functestlib.sh is sourced, these are already defined and we do nothing.
# ---------------------------------------------------------------------------
: "${log_info:=:}"
: "${log_warn:=:}"
: "${log_error:=:}"
: "${log_fail:=:}"
: "${log_skip:=:}"
: "${log_pass:=:}"

# ---------------------------------------------------------------------------
# Generic timestamp + escaping
# ---------------------------------------------------------------------------

nowstamp() {
    date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%s
}

# Basic JSON string escaper (used by KPI tests)
esc() {
    # Escape backslash and double-quote
    printf '%s' "$1" | sed 's/\\/\\\\/g;s/"/\\"/g'
}

# perf_uint_in_range VALUE MIN MAX
# Validate decimal CLI limits before shell arithmetic, rejecting octal forms.
perf_uint_in_range() {
    case "$1" in
        ''|*[!0-9]*|0[0-9]*)
            return 1
            ;;
    esac
    awk -v value="$1" -v minimum="$2" -v maximum="$3" \
        'BEGIN { exit !(value >= minimum && value <= maximum) }'
}

# perf_allowed_cpus [REQUESTED-LIST]
# Print allowed online CPU IDs as CSV. Reject invalid or unavailable requests.
perf_allowed_cpus() (
    allowed=$(awk '/^Cpus_allowed_list:/ {print $2}' /proc/self/status)
    [ -n "$allowed" ] || return 1
    online=$(get_online_cpus)
    [ -n "$online" ] || return 1
    requested=${1:-$allowed}
    printf '%s\n' "$requested" | awk -F, '
        {
            for (i=1; i<=NF; i++) {
                if ($i !~ /^[0-9]+(-[0-9]+)?$/) exit 1
                n=split($i, bounds, "-")
                if (bounds[1]+0 > 1048575) exit 1
                if (n==2 && (bounds[2]+0 < bounds[1]+0 || bounds[2]+0 > 1048575)) exit 1
            }
        }' || return 1
    selected=""
    for index in $(expand_cpu_list "$requested" | sort -nu); do
        if ! cpu_in_list "$index" "$allowed" ||
           ! printf '%s\n' "$online" | grep -qx "$index"; then
            [ -z "${1:-}" ] && continue
            printf 'Requested CPU %s is outside the allowed online set\n' "$index" >&2
            return 1
        fi
        selected="${selected}${selected:+,}$index"
    done
    [ -n "$selected" ] || return 1
    printf '%s\n' "$selected"
)

# perf_available_memory_kb
# Print MemAvailable bounded by remaining memory in the current cgroup and its
# mounted ancestors. Read both v1 and v2 without changing controller state.
# Under vm.overcommit_memory=2 also bound it by CommitLimit - Committed_AS:
# __vm_enough_memory() (mm/util.c) then refuses a private writable mapping,
# and the copy a fork charges for it, beyond the commit limit, and a tmpfs or
# memfd page beyond it through shmem_acct_blocks() (mm/shmem.c).
perf_available_memory_kb() (
    available=$(awk '
        /^MemAvailable:/ {available=$2; found=1}
        /^MemFree:/ {free=$2}
        END {if (found) print available; else if (free != "") print free}
    ' /proc/meminfo)
    perf_uint_in_range "$available" 0 9007199254740991 || return 1
    locations=$(awk -F: '
        $1=="0" && $2=="" {print "v2 " $3}
        $2 ~ /(^|,)memory(,|$)/ {print "v1 " $3}
    ' /proc/self/cgroup) || return 1
    while read -r version relative; do
        [ -n "$version" ] || continue
        mount=$(awk -v version="$version" '
            {
                split($0, halves, " - ")
                split(halves[2], tail, " ")
                if ((version=="v2" && tail[1]=="cgroup2") ||
                    (version=="v1" && tail[1]=="cgroup" && tail[3] ~ /(^|,)memory(,|$)/)) {
                    print $4 " " $5
                    exit
                }
            }' /proc/self/mountinfo)
        [ -n "$mount" ] || continue
        root=${mount%% *}
        directory=${mount#* }
        root=$(printf '%b' "$root")
        directory=$(printf '%b' "$directory")
        boundary=$directory
        if [ "$root" != / ]; then
            case "$relative" in
                "$root")
                    relative=/
                    ;;
                "$root"/*)
                    relative=${relative#"$root"}
                    ;;
                *)
                    return 1
                    ;;
            esac
        fi
        case "$relative" in
            *'/../'*|*/..|*'/./'*)
                return 1
                ;;
        esac
        directory=${directory}${relative%/}
        [ -d "$directory" ] || return 1
        while :; do
            if [ "$version" = v2 ]; then
                limit_file=$directory/memory.max
                usage_file=$directory/memory.current
            else
                limit_file=$directory/memory.limit_in_bytes
                usage_file=$directory/memory.usage_in_bytes
            fi
            if [ -e "$limit_file" ]; then
                limit=$(cat "$limit_file") || return 1
                if [ "$limit" != max ]; then
                    usage=$(cat "$usage_file") || return 1
                    available=$(awk -v available="$available" -v limit="$limit" -v usage="$usage" '
                        BEGIN {
                            if (limit !~ /^[0-9]+$/ || usage !~ /^[0-9]+$/) exit 1
                            remaining=int((limit-usage)/1024)
                            if (remaining<0) remaining=0
                            printf "%.0f\n", (remaining<available ? remaining : available)
                        }') || return 1
                fi
            fi
            [ "$directory" = "$boundary" ] && break
            directory=${directory%/*}
        done
    done <<EOF
$locations
EOF
    if [ "$(cat /proc/sys/vm/overcommit_memory 2>/dev/null)" = 2 ]; then
        available=$(awk -v available="$available" '
            $1=="CommitLimit:" {limit=$2}
            $1=="Committed_AS:" {committed=$2}
            END {
                if (limit=="" || committed=="") exit 1
                headroom=limit-committed
                if (headroom<0) headroom=0
                printf "%.0f\n", (headroom<available ? headroom : available)
            }' /proc/meminfo) || return 1
    fi
    printf '%s\n' "$available"
)

# perf_memory_budget_mib AVAILABLE-KB PERCENT HEADROOM-MIB [CAP-MIB]
# Print a total positive workload budget, never raising a small result to a
# minimum. Return 1 when no MiB remains. Callers enforce tool-specific minima.
perf_memory_budget_mib() {
    awk -v available="$1" -v percent="$2" -v headroom="$3" -v cap="${4:-}" '
        BEGIN {
            budget=int(available*percent/100/1024)
            ceiling=int(available/1024)-headroom
            if (budget>ceiling) budget=ceiling
            if (cap!="" && budget>cap) budget=cap
            if (budget<1) exit 1
            printf "%.0f\n", budget
        }'
}

# memory_test_working_set_mib <percent> <headroom-mib> <max-mib> <min-mib> [size-mib]
# Size the working set of a CPU memory test from perf_available_memory_kb
# (MemAvailable bounded by the cgroup and, under vm.overcommit_memory=2, by
# the commit limit) and perf_memory_budget_mib (<percent> of it with
# <headroom-mib> left, at most <max-mib>).
# A given [size-mib] is used when it fits with <headroom-mib> beside it. Sets
# MEMORY_WS_AVAIL_KB, MEMORY_WS_SIZE_MIB, MEMORY_WS_SOURCE and, when it
# fails, MEMORY_WS_REASON. Returns 0 when the size fits, 1 when the automatic
# size is below <min-mib> (SKIP), 2 when [size-mib] plus <headroom-mib>
# exceeds the available memory (FAIL) and 3 when the memory state is
# unreadable (FAIL).
# shellcheck disable=SC2034 # MEMORY_WS_* are read by callers.
memory_test_working_set_mib() {
    MEMORY_WS_SIZE_MIB=0
    MEMORY_WS_SOURCE=""
    MEMORY_WS_REASON=""
    if ! MEMORY_WS_AVAIL_KB=$(perf_available_memory_kb); then
        MEMORY_WS_AVAIL_KB=""
        MEMORY_WS_REASON="cannot read MemAvailable, the cgroup memory limit or the commit limit (/proc/meminfo, /proc/self/cgroup)"
        return 3
    fi
    if [ -n "${5:-}" ]; then
        MEMORY_WS_SIZE_MIB=$5
        MEMORY_WS_SOURCE=cli
        if [ $((($5 + $2) * 1024)) -gt "$MEMORY_WS_AVAIL_KB" ]; then
            MEMORY_WS_REASON="--size-mib $5 plus $2 MiB headroom exceeds the $MEMORY_WS_AVAIL_KB kB that can be used safely; lower --size-mib"
            return 2
        fi
        return 0
    fi
    MEMORY_WS_SIZE_MIB=$(perf_memory_budget_mib "$MEMORY_WS_AVAIL_KB" "$1" "$2" "$3") || MEMORY_WS_SIZE_MIB=0
    MEMORY_WS_SOURCE="$1% of $MEMORY_WS_AVAIL_KB kB with $2 MiB left, at most $3 MiB"
    if [ "$MEMORY_WS_SIZE_MIB" -lt "$4" ]; then
        MEMORY_WS_REASON="only $MEMORY_WS_AVAIL_KB kB of memory can be used safely (MemAvailable, cgroup memory.max, overcommit), below $4 MiB plus $2 MiB headroom; free memory or lower --max-mib/--size-mib"
        return 1
    fi
    return 0
}

# perf_stress_scratch [DIRECTORY]
# Print an existing writable disk-backed directory. Do not select tmpfs or an
# overlay of unknown backing, create directories or modify unrelated files.
perf_stress_scratch() (
    if [ -n "${1:-}" ]; then
        candidate=$(CDPATH='' cd "$1" && pwd -P) || return 1
        [ -w "$candidate" ] || return 1
        case "$(perf_path_fstype "$candidate")" in
            ext2|ext3|ext4|xfs|btrfs|f2fs|vfat|exfat|ubifs)
                printf '%s\n' "$candidate"
                return 0
                ;;
        esac
        return 1
    fi
    selected=""
    selected_free=0
    while read -r point type options; do
        case "$type" in
            ext2|ext3|ext4|xfs|btrfs|f2fs|vfat|exfat|ubifs) ;;
            *)
                continue
                ;;
        esac
        case ",$options," in
            *,ro,*)
                continue
                ;;
        esac
        point=$(printf '%b' "$point")
        if [ ! -d "$point" ] || [ ! -w "$point" ]; then
            continue
        fi
        free=$(df -Pk "$point" | awk 'NR>1 && $4 ~ /^[0-9]+$/ {print $4; exit}')
        if perf_uint_in_range "$free" 1 9007199254740991 && [ "$free" -gt "$selected_free" ]; then
            selected=$point
            selected_free=$free
        fi
    done <<EOF
$(awk '{print $2, $3, $4}' /proc/mounts)
EOF
    [ -n "$selected" ] || return 1
    printf '%s\n' "$selected"
)

# perf_disk_budget_bytes DIRECTORY PERCENT [CAP-MIB]
# Print a scratch-file budget with free-space headroom, independent of workers.
perf_disk_budget_bytes() {
    df -Pk "$1" | awk -v percent="$2" -v cap="${3:-}" '
        NR>1 && $4 ~ /^[0-9]+$/ {
            free=$4*1024
            reserve=free/10
            if (reserve<67108864) reserve=67108864
            budget=int(free*percent/100)
            if (budget>free-reserve) budget=free-reserve
            if (cap!="" && budget>cap*1048576) budget=cap*1048576
            if (budget>=1048576) {printf "%.0f\n", budget; found=1}
        }
        END {if (!found) exit 1}'
}

# perf_run_stress_load DEADLINE DIRECTORY LOG COMMAND [ARG...]
# Combine the existing live-log/heartbeat runner with managed process-group
# cancellation. Callers retain the shared timeout cleanup callback ownership.
perf_run_stress_load() {
    prsl_deadline=$1
    prsl_directory=$2
    prsl_log=$3
    shift 3
    # shellcheck disable=SC2016  # The managed child expands its own arguments.
    run_with_managed_timeout "$prsl_deadline" "$prsl_directory" stress \
        sh -c '
            . "$1"
            . "$2"
            shift 2
            perf_run_cmd_with_progress "$@"
        ' sh "$TOOLS/functestlib.sh" "$TOOLS/lib_performance.sh" \
        "$prsl_directory" "$prsl_log" 30 "stress load" -- "$@"
}

# perf_stress_kernel_errors DIRECTORY START-UPTIME
# Capture through the shared scanner and retain only timestamped load-period
# faults. Return 0 for new faults, 1 for none, 2 for unavailable evidence.
# Matched lines are replayed on stdout as [KERNEL-FAULT], at most 40, so a FAIL
# can be judged from the console log alone.
perf_stress_kernel_errors() {
    scan_dmesg_errors "$1" '.*' '^$' >/dev/null 2>&1 || true
    [ "${DMESG_ACCESS_STATUS:-}" = available ] || return 2
    awk -v start="$2" '
        /^\[[ ]*[0-9]+\.[0-9]+\]/ {
            timestamped=1
            stamp=$0
            sub(/^\[[ ]*/, "", stamp)
            sub(/\].*/, "", stamp)
            selected=(stamp+0 >= start+0)
        }
        selected {print}
        END {if (!timestamped) exit 2}
    ' "$1/dmesg_snapshot.log" >"$1/dmesg_load.log" || return 2
    kernel_log_filter_faults "$1/dmesg_load.log" '.*' '^$' >"$1/dmesg_errors.log"
    grep -Ei 'soft lockup|hard LOCKUP|blocked for more than|rcu.*stall|Out of memory:|oom-kill:|invoked oom-killer|I/O error|EXT4-fs error|BTRFS.*(error|corrupt)|XFS.*[Cc]orrupt' \
        "$1/dmesg_load.log" >>"$1/dmesg_errors.log" || true
    [ -s "$1/dmesg_errors.log" ] || return 1
    log_warn "Kernel faults since uptime $2, $(awk 'END {print NR}' "$1/dmesg_errors.log") lines, artifact $1/dmesg_errors.log"
    # Kernel text can carry LAVA protocol records, keep the replay inert.
    sed 's/<LAVA_/< LAVA_/g' "$1/dmesg_errors.log" >"$1/dmesg_errors_console.log" &&
        log_file_with_label KERNEL-FAULT "$1/dmesg_errors_console.log" 40
    return 0
}

# ---------------------------------------------------------------------------
# CPU governor helpers
# ---------------------------------------------------------------------------

# Put all CPUs into performance governor, saving previous governor for restore.
# Uses SAVED_GOV_FILE (auto set if not provided).
set_performance_governor() {
    SAVED_GOV_FILE="${SAVED_GOV_FILE:-/tmp/perf_saved_governors.$$}"
    : >"$SAVED_GOV_FILE" 2>/dev/null || return 0

    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        [ -d "$c" ] || continue
        gov_file="$c/cpufreq/scaling_governor"
        [ -f "$gov_file" ] || continue

        cur_gov=$(cat "$gov_file" 2>/dev/null || echo "")
        # Record current governor
        printf '%s:%s\n' "$gov_file" "$cur_gov" >>"$SAVED_GOV_FILE" 2>/dev/null || true

        # Try to set performance, but do not fail test if it does not exist
        echo performance >"$gov_file" 2>/dev/null || true
    done

    log_info "CPU governors set to performance (saved in $SAVED_GOV_FILE)"
}

# Restore governors from the temp file created by set_performance_governor()
restore_governor() {
    if [ -z "${SAVED_GOV_FILE:-}" ]; then
        return 0
    fi
    if [ ! -f "$SAVED_GOV_FILE" ]; then
        return 0
    fi

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        gov_file=${line%%:*}
        old_gov=${line#*:}
        [ -f "$gov_file" ] || continue
        [ -n "$old_gov" ] || continue
        echo "$old_gov" >"$gov_file" 2>/dev/null || true
    done <"$SAVED_GOV_FILE"

    rm -f "$SAVED_GOV_FILE" 2>/dev/null || true

    log_info "Restored original CPU governors from saved state"
}

# ---------------------------------------------------------------------------
# Clocksource
# ---------------------------------------------------------------------------

# Capture the current clocksource into a text file.
# Usage: capture_clocksource /path/to/file
capture_clocksource() {
    out_file=$1
    [ -n "$out_file" ] || out_file="./clocksource.txt"

    if [ -r /sys/devices/system/clocksource/clocksource0/current_clocksource ]; then
        cs=$(cat /sys/devices/system/clocksource/clocksource0/current_clocksource 2>/dev/null || echo "unknown")
        {
            echo "timestamp=$(nowstamp)"
            echo "clocksource=$cs"
        } >"$out_file" 2>/dev/null || true

        log_info "Clocksource: $cs → $out_file"
    else
        log_warn "current_clocksource not available; skipping clocksource capture"
    fi
}

# ---------------------------------------------------------------------------
# Boot type tag
# ---------------------------------------------------------------------------

# Capture boot type tag (cold/warm/unknown) into a text file.
# Usage: capture_boot_type <tag> <file>
capture_boot_type() {
    tag=$1
    out_file=$2

    [ -n "$tag" ] || tag="unknown"
    [ -n "$out_file" ] || out_file="./boot_type.txt"

    {
        echo "timestamp=$(nowstamp)"
        echo "boot_type=$tag"
    } >"$out_file" 2>/dev/null || true

    log_info "Boot type tagged as '$tag' → $out_file"
}

# ---------------------------------------------------------------------------
# System services / “heavy” log producers
# ---------------------------------------------------------------------------

# Optionally disable heavy services for KPI runs.
# Usage: disable_heavy_services_if_requested <disable_getty_flag> <disable_sshd_flag>
# Flags are "1" to disable, anything else to leave alone.
disable_heavy_services_if_requested() {
    disable_getty=$1
    disable_sshd=$2

    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "systemctl not found; cannot apply getty/sshd KPI tweaks"
        return 0
    fi

    if [ "$disable_getty" = "1" ]; then
        systemctl disable serial-getty@ttyS0.service >/dev/null 2>&1 || true
        systemctl stop serial-getty@ttyS0.service >/dev/null 2>&1 || true
        log_info "Disabled serial-getty@ttyS0.service for KPI run"
    fi

    if [ "$disable_sshd" = "1" ]; then
        systemctl disable sshd.service >/dev/null 2>&1 || true
        systemctl stop sshd.service >/dev/null 2>&1 || true
        log_info "Disabled sshd.service for KPI run"
    fi
}

# ---------------------------------------------------------------------------
# Bootchart
# ---------------------------------------------------------------------------

# Check if systemd-bootchart is enabled via kernel cmdline.
# Returns 0 if init=/lib/systemd/systemd-bootchart is present.
bootchart_enabled() {
    if [ -r /proc/cmdline ]; then
        grep -qw 'init=/lib/systemd/systemd-bootchart' /proc/cmdline 2>/dev/null
        return $?
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Boot KPI helpers: systemd-analyze time parsing + UEFI loader times + networkd
# ---------------------------------------------------------------------------

# Convert a single duration token like "3.801s", "174ms", "2min" to seconds.
perf_time_token_to_sec() {
  token="$1"
  [ -n "$token" ] || { echo ""; return 0; }

  printf '%s\n' "$token" | awk '
    {
      v = $1
      if (v ~ /min/) {
        gsub(/[^0-9.]/, "", v)
        if (v == "") { print ""; exit }
        s = v * 60
      } else if (v ~ /ms$/) {
        gsub(/[^0-9.]/, "", v)
        if (v == "") { print ""; exit }
        s = v / 1000.0
      } else if (v ~ /s$/) {
        gsub(/[^0-9.]/, "", v)
        if (v == "") { print ""; exit }
        s = v
      } else {
        s = 0
      }
    }
    END {
      if (s > 0) {
        printf("%.3f\n", s)
      }
    }'
}

# Convert a segment like "2min 7.045s" or "187ms" to seconds.
perf_time_segment_to_sec() {
  seg="$1"
  [ -n "$seg" ] || { echo ""; return 0; }

  printf '%s\n' "$seg" | awk '
    {
      sec = 0
      for (i = 1; i <= NF; i++) {
        v = $i
        if (v ~ /min/) {
          gsub(/[^0-9.]/, "", v)
          if (v != "") sec += v * 60
        } else if (v ~ /ms$/) {
          gsub(/[^0-9.]/, "", v)
          if (v != "") sec += v / 1000.0
        } else if (v ~ /s$/) {
          gsub(/[^0-9.]/, "", v)
          if (v != "") sec += v
        }
      }
    }
    END {
      if (sec > 0) {
        printf("%.3f\n", sec)
      }
    }'
}

# Read UEFI loader times from efivars (if present)
# Sets:
# PERF_UEFI_INIT_SEC, PERF_UEFI_EXEC_SEC, PERF_UEFI_TOTAL_SEC
perf_read_uefi_loader_times() {
  base="/sys/firmware/efi/efivars"
  init_var="$base/LoaderTimeInitUSec-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
  exec_var="$base/LoaderTimeExecUSec-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"

  PERF_UEFI_INIT_SEC=""
  PERF_UEFI_EXEC_SEC=""
  PERF_UEFI_TOTAL_SEC=""

  if [ ! -r "$init_var" ] || [ ! -r "$exec_var" ]; then
    export PERF_UEFI_INIT_SEC PERF_UEFI_EXEC_SEC PERF_UEFI_TOTAL_SEC
    return 0
  fi

  init_us=$(tail -c 8 "$init_var" 2>/dev/null | od -An -t u8 2>/dev/null | awk '{print $1}')
  exec_us=$(tail -c 8 "$exec_var" 2>/dev/null | od -An -t u8 2>/dev/null | awk '{print $1}')

  if [ -n "$init_us" ] && [ -n "$exec_us" ]; then
    PERF_UEFI_INIT_SEC=$(printf '%s\n' "$init_us" | awk '{printf("%.3f", $1/1000000)}')
    PERF_UEFI_EXEC_SEC=$(printf '%s\n' "$exec_us" | awk '{printf("%.3f", $1/1000000)}')
    PERF_UEFI_TOTAL_SEC=$(printf '%s %s\n' "$PERF_UEFI_INIT_SEC" "$PERF_UEFI_EXEC_SEC" \
      | awk '{printf("%.3f", $1 + $2)}')
  fi

  export PERF_UEFI_INIT_SEC PERF_UEFI_EXEC_SEC PERF_UEFI_TOTAL_SEC
}

# Parse systemd-analyze time output + blame, and optionally exclude services.
#
# perf_parse_boot_times <analyze_time.txt> <blame.txt> <exclude_networkd_flag> <exclude_services_list>
#
# Sets:
# PERF_FIRMWARE_SEC
# PERF_LOADER_SEC
# PERF_KERNEL_SEC
# PERF_USERSPACE_SEC
# PERF_TOTAL_SEC
# PERF_NETWORKD_WAIT_ONLINE_SEC
# PERF_EXCLUDED_SERVICES_LIST
# PERF_EXCLUDED_SERVICES_SEC
# PERF_EXCLUDED_TOTAL_SEC
# PERF_USERSPACE_EFFECTIVE_SEC
# PERF_TOTAL_EFFECTIVE_SEC
perf_parse_boot_times() {
  at_file="$1"
  blame_file="$2"
  exclude_networkd="$3"
  exclude_services_raw="$4"

  PERF_FIRMWARE_SEC=""
  PERF_LOADER_SEC=""
  PERF_KERNEL_SEC=""
  PERF_USERSPACE_SEC=""
  PERF_TOTAL_SEC=""
  PERF_NETWORKD_WAIT_ONLINE_SEC=""
  PERF_EXCLUDED_SERVICES_LIST=""
  PERF_EXCLUDED_SERVICES_SEC=""
  PERF_EXCLUDED_TOTAL_SEC=""
  PERF_USERSPACE_EFFECTIVE_SEC=""
  PERF_TOTAL_EFFECTIVE_SEC=""

  if [ ! -f "$at_file" ]; then
    export PERF_FIRMWARE_SEC PERF_LOADER_SEC PERF_KERNEL_SEC PERF_USERSPACE_SEC PERF_TOTAL_SEC \
           PERF_NETWORKD_WAIT_ONLINE_SEC PERF_EXCLUDED_SERVICES_LIST PERF_EXCLUDED_SERVICES_SEC \
           PERF_EXCLUDED_TOTAL_SEC PERF_USERSPACE_EFFECTIVE_SEC PERF_TOTAL_EFFECTIVE_SEC
    return 0
  fi

  line=$(grep -m1 'Startup finished in' "$at_file" 2>/dev/null || true)
  if [ -z "$line" ]; then
    export PERF_FIRMWARE_SEC PERF_LOADER_SEC PERF_KERNEL_SEC PERF_USERSPACE_SEC PERF_TOTAL_SEC \
           PERF_NETWORKD_WAIT_ONLINE_SEC PERF_EXCLUDED_SERVICES_LIST PERF_EXCLUDED_SERVICES_SEC \
           PERF_EXCLUDED_TOTAL_SEC PERF_USERSPACE_EFFECTIVE_SEC PERF_TOTAL_EFFECTIVE_SEC
    return 0
  fi

  firmware_tok=$(printf '%s\n' "$line" \
    | sed -n 's/.*Startup finished in \([^ ]*\) (firmware).*/\1/p')
  loader_tok=$(printf '%s\n' "$line" \
    | sed -n 's/.*(firmware) + \([^ ]*\) (loader).*/\1/p')
  kernel_tok=$(printf '%s\n' "$line" \
    | sed -n 's/.*(loader) + \([^ ]*\) (kernel).*/\1/p')
  userspace_seg=$(printf '%s\n' "$line" \
    | sed -n 's/.*(kernel) + \(.*\) (userspace) =.*/\1/p')
  total_seg=$(printf '%s\n' "$line" \
    | sed -n 's/.*= \(.*\)$/\1/p')

  PERF_FIRMWARE_SEC=$(perf_time_token_to_sec "$firmware_tok")
  PERF_LOADER_SEC=$(perf_time_token_to_sec "$loader_tok")
  PERF_KERNEL_SEC=$(perf_time_token_to_sec "$kernel_tok")
  PERF_USERSPACE_SEC=$(perf_time_segment_to_sec "$userspace_seg")
  PERF_TOTAL_SEC=$(perf_time_segment_to_sec "$total_seg")

  # --- systemd-networkd-wait-online.service contribution ---
  if [ "$exclude_networkd" = "1" ] && [ -f "$blame_file" ]; then
    net_seg=$(grep 'systemd-networkd-wait-online.service' "$blame_file" 2>/dev/null \
      | head -n 1 | awk '{print $1, $2}')
    PERF_NETWORKD_WAIT_ONLINE_SEC=$(perf_time_segment_to_sec "$net_seg")
  fi

  # --- Generic exclude-services list (comma or space separated) ---
  EX_SVC_LIST=""
  EX_SVC_TOTAL_SEC=""
  if [ -n "$exclude_services_raw" ] && [ -f "$blame_file" ]; then
    services=$(printf '%s\n' "$exclude_services_raw" | tr ',' ' ')
    for svc in $services; do
      [ -n "$svc" ] || continue

      # Avoid double-counting networkd if user also passed it in the list.
      if [ "$exclude_networkd" = "1" ] && [ "$svc" = "systemd-networkd-wait-online.service" ]; then
        continue
      fi

      line_svc=$(grep " $svc\$" "$blame_file" 2>/dev/null | head -n 1)
      [ -n "$line_svc" ] || continue

      seg_svc=$(printf '%s\n' "$line_svc" | awk '{print $1, $2}')
      sec_svc=$(perf_time_segment_to_sec "$seg_svc")
      [ -n "$sec_svc" ] || continue

      if [ -n "$EX_SVC_LIST" ]; then
        EX_SVC_LIST="$EX_SVC_LIST,$svc"
      else
        EX_SVC_LIST="$svc"
      fi

      if [ -n "$EX_SVC_TOTAL_SEC" ]; then
        EX_SVC_TOTAL_SEC=$(printf '%s %s\n' "$EX_SVC_TOTAL_SEC" "$sec_svc" \
          | awk '{printf("%.3f", $1 + $2)}')
      else
        EX_SVC_TOTAL_SEC="$sec_svc"
      fi
    done
  fi

  PERF_EXCLUDED_SERVICES_LIST="$EX_SVC_LIST"
  PERF_EXCLUDED_SERVICES_SEC="$EX_SVC_TOTAL_SEC"

  # --- Aggregate excluded total (networkd + generic services) ---
  EXCL_TOTAL=""
  if [ "$exclude_networkd" = "1" ] && [ -n "$PERF_NETWORKD_WAIT_ONLINE_SEC" ]; then
    EXCL_TOTAL="$PERF_NETWORKD_WAIT_ONLINE_SEC"
  fi
  if [ -n "$PERF_EXCLUDED_SERVICES_SEC" ]; then
    if [ -n "$EXCL_TOTAL" ]; then
      EXCL_TOTAL=$(printf '%s %s\n' "$EXCL_TOTAL" "$PERF_EXCLUDED_SERVICES_SEC" \
        | awk '{printf("%.3f", $1 + $2)}')
    else
      EXCL_TOTAL="$PERF_EXCLUDED_SERVICES_SEC"
    fi
  fi
  PERF_EXCLUDED_TOTAL_SEC="$EXCL_TOTAL"

  PERF_USERSPACE_EFFECTIVE_SEC="$PERF_USERSPACE_SEC"
  PERF_TOTAL_EFFECTIVE_SEC="$PERF_TOTAL_SEC"

  if [ -n "$EXCL_TOTAL" ] && [ -n "$PERF_USERSPACE_SEC" ] && [ -n "$PERF_TOTAL_SEC" ]; then
    PERF_USERSPACE_EFFECTIVE_SEC=$(printf '%s %s\n' "$PERF_USERSPACE_SEC" "$EXCL_TOTAL" \
      | awk '{d = $1 - $2; if (d < 0) d = 0; printf("%.3f\n", d)}')
    PERF_TOTAL_EFFECTIVE_SEC=$(printf '%s %s\n' "$PERF_TOTAL_SEC" "$EXCL_TOTAL" \
      | awk '{d = $1 - $2; if (d < 0) d = 0; printf("%.3f\n", d)}')
  fi

  export PERF_FIRMWARE_SEC PERF_LOADER_SEC PERF_KERNEL_SEC PERF_USERSPACE_SEC PERF_TOTAL_SEC \
         PERF_NETWORKD_WAIT_ONLINE_SEC PERF_EXCLUDED_SERVICES_LIST PERF_EXCLUDED_SERVICES_SEC \
         PERF_EXCLUDED_TOTAL_SEC PERF_USERSPACE_EFFECTIVE_SEC PERF_TOTAL_EFFECTIVE_SEC
}

# ---------------------------------------------------------------------------
# Boot-complete detection (multi-user.target)
# ---------------------------------------------------------------------------

# Wait for multi-user.target up to <timeout> seconds.
# Usage: wait_for_multi_user_target <timeout_seconds>
wait_for_multi_user_target() {
    timeout="$1"

    if ! command -v systemctl >/dev/null 2>&1; then
        log_warn "systemctl not found; cannot verify multi-user.target boot-complete state"
        return 0
    fi

    i=0
    while [ "$i" -lt "$timeout" ]; do
        if systemctl is-active --quiet multi-user.target; then
            log_info "Boot complete: multi-user.target is active"
            return 0
        fi
        sleep 1
        i=$((i+1))
    done

    if systemctl is-active --quiet multi-user.target; then
        log_info "Boot complete: multi-user.target became active after timeout window"
    else
        log_warn "multi-user.target not active after ${timeout}s; continuing KPI collection anyway"
    fi
}

# ---------------------------------------------------------------------------
# Boot KPI loop helpers: state + systemd hook + KPI CSV / averages
# ---------------------------------------------------------------------------

# Internal helper for safe double-quote escaping
perf_kpi_escape_dq() {
    printf '%s' "$1" | sed 's/\\/\\\\/g;s/"/\\"/g'
}

# Write/refresh KPI loop state file.
perf_kpi_write_loop_state() {
    state_file=$1
    iter_total=$2
    iter_done=$3
    boot_type=$4
    disable_getty=$5
    disable_sshd=$6
    exclude_networkd=$7
    exclude_services=$8
    kpi_script=$9
    kpi_out_dir=${10}

    dir=$(dirname "$state_file")
    mkdir -p "$dir" 2>/dev/null || true

    {
        echo "KPI_LOOP_ITERATIONS_TOTAL=$iter_total"
        echo "KPI_LOOP_ITERATIONS_DONE=$iter_done"
        echo "KPI_LOOP_BOOT_TYPE=\"$(perf_kpi_escape_dq "$boot_type")\""
        echo "KPI_LOOP_DISABLE_GETTY=$disable_getty"
        echo "KPI_LOOP_DISABLE_SSHD=$disable_sshd"
        echo "KPI_LOOP_EXCLUDE_NETWORKD=$exclude_networkd"
        echo "KPI_LOOP_EXCLUDE_SERVICES=\"$(perf_kpi_escape_dq "$exclude_services")\""
        echo "KPI_LOOP_KPI_SCRIPT=\"$(perf_kpi_escape_dq "$kpi_script")\""
        echo "KPI_LOOP_KPI_OUT_DIR=\"$(perf_kpi_escape_dq "$kpi_out_dir")\""
    } >"$state_file" 2>/dev/null || true

    log_info "KPI loop state written to $state_file (done=$iter_done, total=$iter_total)"
}

# Load KPI loop state; exports KPI_LOOP_* vars if present.
perf_kpi_load_loop_state() {
    state_file=$1
    if [ ! -f "$state_file" ]; then
        return 1
    fi

    # shellcheck disable=SC1090
    . "$state_file"

    export KPI_LOOP_ITERATIONS_TOTAL KPI_LOOP_ITERATIONS_DONE KPI_LOOP_BOOT_TYPE \
           KPI_LOOP_DISABLE_GETTY KPI_LOOP_DISABLE_SSHD KPI_LOOP_EXCLUDE_NETWORKD \
           KPI_LOOP_EXCLUDE_SERVICES KPI_LOOP_KPI_SCRIPT KPI_LOOP_KPI_OUT_DIR

    log_info "Loaded KPI loop state from $state_file (done=${KPI_LOOP_ITERATIONS_DONE:-0}, total=${KPI_LOOP_ITERATIONS_TOTAL:-1})"
    return 0
}

# Install a systemd hook to run the KPI loop script at each boot.
perf_install_kpi_systemd_hook() {
    kpi_script=$1
    svc_name=$2

    if [ -z "$kpi_script" ] || [ -z "$svc_name" ]; then
        log_error "perf_install_kpi_systemd_hook: missing script or service name"
        return 1
    fi

    case "$svc_name" in
        *.service) svc_name=${svc_name%.service} ;;
        *.timer) svc_name=${svc_name%.timer} ;;
    esac

    script_dir=$(dirname "$kpi_script")
    unit_dir=/etc/systemd/system

    service_unit="$unit_dir/$svc_name.service"
    timer_unit="$unit_dir/$svc_name.timer"

    log_info "Installing KPI loop systemd units: $service_unit + $timer_unit"

    cat >"$service_unit" <<EOF
[Unit]
Description=Perf KPI auto-reboot loop
After=multi-user.target
Wants=multi-user.target

[Service]
Type=oneshot
ExecStart=$kpi_script
WorkingDirectory=$script_dir
User=root

# The script's own state file controls:
# - whether AUTO_REBOOT is active
# - when to stop the loop and remove hooks
EOF

    cat >"$timer_unit" <<EOF
[Unit]
Description=Run Perf KPI auto-reboot loop after boot has settled

[Timer]
OnBootSec=30s
Unit=$svc_name.service
Persistent=true

[Install]
WantedBy=timers.target
EOF

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload || true
        systemctl enable --now "$svc_name.timer" || true
    else
        log_warn "systemctl not found, KPI loop units created but not enabled"
    fi

    return 0
}

# Remove systemd hook and reload daemon.
perf_remove_kpi_systemd_hook() {
    svc_name=$1

    if [ -z "$svc_name" ]; then
        log_error "perf_remove_kpi_systemd_hook: missing service name"
        return 1
    fi

    case "$svc_name" in
        *.service) svc_name=${svc_name%.service} ;;
        *.timer) svc_name=${svc_name%.timer} ;;
    esac

    unit_dir=/etc/systemd/system
    service_unit="$unit_dir/$svc_name.service"
    timer_unit="$unit_dir/$svc_name.timer"

    log_info "Removing KPI loop systemd units: $service_unit + $timer_unit"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "$svc_name.timer" 2>/dev/null || true
        systemctl disable "$svc_name.service" 2>/dev/null || true
    fi

    rm -f "$timer_unit" "$service_unit" 2>/dev/null || true

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload || true
    fi

    return 0
}

# Wait for systemd-analyze time to report a finished boot
wait_analyze_ready() {
    out_file=$1
    jobs_file=$2
    max_wait=${3:-180}
    interval=${4:-5}

    [ -z "$max_wait" ] && max_wait=180
    [ -z "$interval" ] && interval=5

    elapsed=0

    while :; do
        if systemd-analyze time >"$out_file" 2>&1; then
            if grep -q "Bootup is not yet finished" "$out_file"; then
                log_warn "systemd-analyze: boot not finished yet (elapsed=${elapsed}s); capturing systemctl list-jobs → $jobs_file"
                systemctl list-jobs >"$jobs_file" 2>&1 || true

                if [ "$elapsed" -ge "$max_wait" ]; then
                    log_warn "systemd-analyze: boot STILL not finished after ${elapsed}s; keeping analyze_time.txt as-is (KPI times may be 'unknown')."
                    return 1
                fi
            else
                log_info "systemd-analyze: boot finished; analyze_time.txt captured after ${elapsed}s."
                return 0
            fi
        else
            rc=$?
            log_warn "systemd-analyze time failed with rc=$rc; see $out_file for details."
            return 2
        fi

        sleep "$interval" || break
        elapsed=$((elapsed + interval))
    done

    log_warn "systemd-analyze: exited wait loop without finished-boot output; see $out_file / $jobs_file."
    return 1
}

# ---------------------------------------------------------------------------
# KPI file parsing + CSV append + averaging
# ---------------------------------------------------------------------------

kpi_get_line_val() {
    key=$1
    file=$2
    sed -n "s/^ ${key} : //p" "$file" 2>/dev/null | head -n 1
}

kpi_get_num_from_line() {
    key=$1
    file=$2
    val=$(kpi_get_line_val "$key" "$file")
    printf '%s\n' "$val" | awk '{print $1}'
}

perf_kpi_extract_from_file() {
    file=$1

    PERF_KPI_BOOT_TYPE=$(kpi_get_line_val "boot_type" "$file")
    PERF_KPI_ITERATIONS_HINT=$(kpi_get_line_val "iterations" "$file")
    PERF_KPI_CLOCKSOURCE=$(kpi_get_line_val "clocksource" "$file")

    PERF_KPI_UEFI_TIME_SEC=$(kpi_get_num_from_line "uefi_time_sec" "$file")
    PERF_KPI_FIRMWARE_SEC=$(kpi_get_num_from_line "firmware_time_sec" "$file")
    PERF_KPI_BOOTLOADER_SEC=$(kpi_get_num_from_line "bootloader_time_sec" "$file")
    PERF_KPI_KERNEL_SEC=$(kpi_get_num_from_line "kernel_time_sec" "$file")
    PERF_KPI_USERSPACE_SEC=$(kpi_get_num_from_line "userspace_time_sec" "$file")
    PERF_KPI_USERSPACE_EFFECTIVE_SEC=$(kpi_get_num_from_line "userspace_effective_time_sec" "$file")
    PERF_KPI_BOOT_TOTAL_SEC=$(kpi_get_num_from_line "boot_total_sec" "$file")
    PERF_KPI_BOOT_TOTAL_EFFECTIVE_SEC=$(kpi_get_num_from_line "boot_total_effective_sec" "$file")

    export PERF_KPI_BOOT_TYPE PERF_KPI_ITERATIONS_HINT PERF_KPI_CLOCKSOURCE \
           PERF_KPI_UEFI_TIME_SEC PERF_KPI_FIRMWARE_SEC PERF_KPI_BOOTLOADER_SEC \
           PERF_KPI_KERNEL_SEC PERF_KPI_USERSPACE_SEC PERF_KPI_USERSPACE_EFFECTIVE_SEC \
           PERF_KPI_BOOT_TOTAL_SEC PERF_KPI_BOOT_TOTAL_EFFECTIVE_SEC
}

perf_kpi_append_csv_row() {
    csv=$1
    override_bt=$2

    bt=$override_bt
    [ -n "$bt" ] || bt=$PERF_KPI_BOOT_TYPE

    if [ ! -f "$csv" ]; then
        echo "timestamp,boot_type,iterations_hint,clocksource,uefi_time_sec,firmware_time_sec,bootloader_time_sec,kernel_time_sec,userspace_time_sec,userspace_effective_time_sec,boot_total_sec,boot_total_effective_sec" >"$csv"
    fi

    ts=$(nowstamp)
    echo "$ts,$bt,$PERF_KPI_ITERATIONS_HINT,$PERF_KPI_CLOCKSOURCE,$PERF_KPI_UEFI_TIME_SEC,$PERF_KPI_FIRMWARE_SEC,$PERF_KPI_BOOTLOADER_SEC,$PERF_KPI_KERNEL_SEC,$PERF_KPI_USERSPACE_SEC,$PERF_KPI_USERSPACE_EFFECTIVE_SEC,$PERF_KPI_BOOT_TOTAL_SEC,$PERF_KPI_BOOT_TOTAL_EFFECTIVE_SEC" >>"$csv" 2>/dev/null || true

    log_info "Appended KPI row to $csv (boot_type=$bt, total_sec=${PERF_KPI_BOOT_TOTAL_SEC:-unknown}, total_eff_sec=${PERF_KPI_BOOT_TOTAL_EFFECTIVE_SEC:-unknown})"
}

perf_kpi_compute_average() {
    csv=$1
    bt=$2
    window=$3
    summary_file=$4

    if [ ! -f "$csv" ]; then
        log_warn "perf_kpi_compute_average: CSV not found: $csv"
        return 1
    fi

    tmp_filtered="${csv}.filtered.$$"
    tmp_last="${csv}.last.$$"

    awk -F',' -v bt="$bt" '
        NR == 1 { next }
        $2 == bt { print }
    ' "$csv" >"$tmp_filtered" 2>/dev/null || true

    tail -n "$window" "$tmp_filtered" >"$tmp_last" 2>/dev/null || true

    if [ ! -s "$tmp_last" ]; then
        rm -f "$tmp_filtered" "$tmp_last" 2>/dev/null || true
        log_warn "perf_kpi_compute_average: no entries for boot_type=$bt"
        return 1
    fi

    awk -F',' -v bt="$bt" -v target="$window" '
      {
        n++;
        if ($5 ~ /^[0-9.]+$/) { uefi_sum += $5; uefi_n++ }
        if ($6 ~ /^[0-9.]+$/) { fw_sum += $6; fw_n++ }
        if ($7 ~ /^[0-9.]+$/) { bl_sum += $7; bl_n++ }
        if ($8 ~ /^[0-9.]+$/) { k_sum += $8; k_n++ }
        if ($9 ~ /^[0-9.]+$/) { us_sum += $9; us_n++ }
        if ($10 ~ /^[0-9.]+$/) { use_sum += $10; use_n++ }
        if ($11 ~ /^[0-9.]+$/) { tot_sum += $11; tot_n++ }
        if ($12 ~ /^[0-9.]+$/) { tote_sum += $12; tote_n++ }
      }
      END {
        if (n == 0) { exit 0 }

        if (uefi_n > 0) uefi_avg = uefi_sum / uefi_n; else uefi_avg = -1;
        if (fw_n > 0) fw_avg = fw_sum / fw_n; else fw_avg = -1;
        if (bl_n > 0) bl_avg = bl_sum / bl_n; else bl_avg = -1;
        if (k_n > 0) k_avg = k_sum / k_n; else k_avg = -1;
        if (us_n > 0) us_avg = us_sum / us_n; else us_avg = -1;
        if (use_n > 0) use_avg = use_sum / use_n; else use_avg = -1;
        if (tot_n > 0) tot_avg = tot_sum / tot_n; else tot_avg = -1;
        if (tote_n > 0) tote_avg = tote_sum / tote_n; else tote_avg = -1;

        out = summary_file
        printf("Boot KPI summary (last %d %s boot(s))\n", n, bt) > out
        printf(" entries_used : %d\n", n) >> out
        printf(" target_iterations : %d\n", target) >> out
        printf(" boot_type : %s\n", bt) >> out

        if (uefi_avg >= 0)
          printf(" avg_uefi_time_sec : %.3f\n", uefi_avg) >> out
        if (fw_avg >= 0)
          printf(" avg_firmware_time_sec : %.3f\n", fw_avg) >> out
        if (bl_avg >= 0)
          printf(" avg_bootloader_time_sec : %.3f\n", bl_avg) >> out
        if (k_avg >= 0)
          printf(" avg_kernel_time_sec : %.3f\n", k_avg) >> out
        if (us_avg >= 0)
          printf(" avg_userspace_time_sec : %.3f\n", us_avg) >> out
        if (use_avg >= 0)
          printf(" avg_userspace_effective_time_sec : %.3f\n", use_avg) >> out
        if (tot_avg >= 0)
          printf(" avg_boot_total_sec : %.3f\n", tot_avg) >> out
        if (tote_avg >= 0)
          printf(" avg_boot_total_effective_sec : %.3f\n", tote_avg) >> out
      }
    ' summary_file="$summary_file" "$tmp_last"

    rm -f "$tmp_filtered" "$tmp_last" 2>/dev/null || true

    if [ -f "$summary_file" ]; then
        log_info "perf_kpi_compute_average: summary written to $summary_file"
    fi
}

# ---------------------------------------------------------------------------
# Boot identity + reboot tracking helpers for KPI loops
# ---------------------------------------------------------------------------

perf_kpi_get_boot_identity() {
    PERF_KPI_BOOT_ID="unknown"
    PERF_KPI_UPTIME_SEC=""

    if [ -r /proc/sys/kernel/random/boot_id ]; then
        PERF_KPI_BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "unknown")
    fi

    if [ -r /proc/uptime ]; then
        PERF_KPI_UPTIME_SEC=$(awk '{printf("%.3f\n", $1)}' /proc/uptime 2>/dev/null || echo "")
    fi

    export PERF_KPI_BOOT_ID PERF_KPI_UPTIME_SEC
}

perf_kpi_reboot_state_load() {
    state_file=$1

    PERF_KPI_STATE_BOOT_ID=""
    PERF_KPI_STATE_UPTIME=""
    PERF_KPI_STATE_PENDING="0"
    PERF_KPI_STATE_ITER_DONE=""

    if [ -f "$state_file" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                boot_id) PERF_KPI_STATE_BOOT_ID=$v ;;
                uptime_sec) PERF_KPI_STATE_UPTIME=$v ;;
                pending_reboot) PERF_KPI_STATE_PENDING=$v ;;
                iterations_done) PERF_KPI_STATE_ITER_DONE=$v ;;
            esac
        done <"$state_file"
    fi

    export PERF_KPI_STATE_BOOT_ID PERF_KPI_STATE_UPTIME \
           PERF_KPI_STATE_PENDING PERF_KPI_STATE_ITER_DONE
}

perf_kpi_reboot_state_save() {
    state_file=$1
    boot_id=$2
    uptime=$3
    pending=$4
    iter_done=$5

    {
        echo "boot_id=$boot_id"
        echo "uptime_sec=$uptime"
        echo "pending_reboot=$pending"
        echo "iterations_done=$iter_done"
    } >"$state_file" 2>/dev/null || true
}

perf_kpi_request_reboot() {
    msg=$1

    log_info "Requesting reboot: $msg"

    sync || true

    if command -v systemctl >/dev/null 2>&1; then
        systemctl reboot || reboot || shutdown -r now || :
    else
        reboot || shutdown -r now || :
    fi

    sleep 5
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reboot || reboot || shutdown -r now || :
    else
        reboot || shutdown -r now || :
    fi
}

perf_kpi_check_previous_reboot() {
    state_file=$1

    perf_kpi_reboot_state_load "$state_file"
    perf_kpi_get_boot_identity

    if [ "$PERF_KPI_STATE_PENDING" != "1" ] || [ -z "$PERF_KPI_STATE_BOOT_ID" ]; then
        return 0
    fi

    if [ "$PERF_KPI_STATE_BOOT_ID" = "$PERF_KPI_BOOT_ID" ]; then
        log_warn "Previous reboot request did NOT change boot-id; re-issuing reboot now."
        log_warn "Previous boot_id=$PERF_KPI_STATE_BOOT_ID uptime=${PERF_KPI_STATE_UPTIME:-unknown}s; current uptime=${PERF_KPI_UPTIME_SEC:-unknown}s"
        perf_kpi_request_reboot "Retrying failed reboot for KPI loop"
        return 0
    fi

    log_info "Detected new boot after KPI reboot: old_boot_id=$PERF_KPI_STATE_BOOT_ID, new_boot_id=$PERF_KPI_BOOT_ID"
    log_info "Previous uptime at reboot request=${PERF_KPI_STATE_UPTIME:-unknown}s, current uptime=${PERF_KPI_UPTIME_SEC:-unknown}s"

    perf_kpi_reboot_state_save "$state_file" "$PERF_KPI_BOOT_ID" "$PERF_KPI_UPTIME_SEC" "0" "$PERF_KPI_STATE_ITER_DONE"
}

perf_avg_file() {
    f=$1
    [ -s "$f" ] || { echo ""; return 0; }

    awk '
      /^[0-9]+(\.[0-9]+)?$/ {sum+=$1; n++}
      END { if (n>0) printf("%.3f\n", sum/n); else print "" }
    ' "$f"
}

perf_pct_change_lower_better() {
    cur=$1
    base=$2
    if ! perf_is_number "$cur" || ! perf_is_number "$base"; then
        echo ""
        return 0
    fi
    awk -v c="$cur" -v b="$base" '
      BEGIN{
        if (b<=0) { print ""; exit }
        p=((c-b)/b)*100.0
        printf("%.2f\n", p)
      }'
}

perf_pct_change_higher_better() {
    cur=$1
    base=$2
    if ! perf_is_number "$cur" || ! perf_is_number "$base"; then
        echo ""
        return 0
    fi
    awk -v c="$cur" -v b="$base" '
      BEGIN{
        if (b<=0) { print ""; exit }
        p=((b-c)/b)*100.0
        printf("%.2f\n", p)
      }'
}

perf_metric_check() {
    name=$1
    cur=$2
    base=$3
    direction=$4
    delta=$5

    if [ -z "$base" ]; then
        log_warn "$name: baseline missing → skipping compare (current=$cur)"
        return 2
    fi

    if ! perf_is_number "$cur" || ! perf_is_number "$base"; then
        log_warn "$name: non-numeric compare (current=$cur baseline=$base) → skipping"
        return 2
    fi

    allowed_pct=$(printf '%s\n' "$delta" | awk '{printf("%.2f\n",$1*100.0)}')

    case "$direction" in
        lower) pct=$(perf_pct_change_lower_better "$cur" "$base") ;;
        higher) pct=$(perf_pct_change_higher_better "$cur" "$base") ;;
        *)
            log_warn "$name: unknown direction '$direction' → skipping"
            return 2
            ;;
    esac

    if [ -z "$pct" ]; then
        log_warn "$name: could not compute delta (current=$cur baseline=$base) → skipping"
        return 2
    fi

    pass=$(awk -v p="$pct" -v a="$allowed_pct" 'BEGIN{ if (p <= a) print 1; else print 0 }')
    if [ "$pass" = "1" ]; then
        log_info "$name: PASS current=$cur baseline=$base regression=${pct}% (allowed<=${allowed_pct}%)"
        return 0
    fi

    log_error "$name: FAIL current=$cur baseline=$base regression=${pct}% (allowed<=${allowed_pct}%)"
    return 1
}

perf_baseline_get() {
    key=$1
    file=$2
    [ -f "$file" ] || { echo ""; return 0; }
 
    awk -v k="$key" '
      {
        line=$0
        sub(/^[ \t]*/, "", line)
 
        # exact prefix match on key (string compare, not regex)
        kl = length(k)
        if (substr(line, 1, kl) != k) next
 
        rest = substr(line, kl + 1)
 
        # allow optional spaces then ":" or "=" then optional spaces
        if (rest ~ /^[ \t]*[=:][ \t]*/) {
          sub(/^[ \t]*[=:][ \t]*/, "", rest)
          sub(/\r$/, "", rest)
          print rest
          exit
        }
      }
    ' "$file" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Sysbench helpers (run + parse + average + optional CSV)
# ---------------------------------------------------------------------------
# Parse total time (sec) from sysbench 1.0+ output.
# Supports both:
#   "total time: 30.0009s"
#   "total time taken by event execution: 29.9943s"
perf_sysbench_parse_time_sec() {
    log_file=$1
    [ -f "$log_file" ] || { echo ""; return 0; }

    v=$(
        sed -n \
          -e 's/^[[:space:]]*total time taken by event execution:[[:space:]]*\([0-9.][0-9.]*\)s.*/\1/p' \
          -e 's/^[[:space:]]*total time:[[:space:]]*\([0-9.][0-9.]*\)s.*/\1/p' \
          "$log_file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

# Parse memory throughput (MB/sec) from sysbench memory output:
#   "... transferred (2486.38 MB/sec)"
# Also tolerates MiB/sec
perf_sysbench_parse_mem_mbps() {
    log_file=$1
    [ -f "$log_file" ] || { echo ""; return 0; }

    v=$(
        sed -n \
          -e 's/.*(\([0-9.][0-9.]*\)[[:space:]]*MB\/sec).*/\1/p' \
          -e 's/.*(\([0-9.][0-9.]*\)[[:space:]]*MiB\/sec).*/\1/p' \
	  -e 's/.*(\([0-9.][0-9.]*\)[[:space:]]*MB\/s).*/\1/p' \
	  -e 's/.*(\([0-9.][0-9.]*\)[[:space:]]*MiB\/s).*/\1/p' \
          "$log_file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

# Append a numeric value to a values file (one per line).
perf_values_append() {
    values_file=$1
    val=$2
    [ -n "$values_file" ] || return 0
    [ -n "$val" ] || return 0
    printf '%s\n' "$val" >>"$values_file" 2>/dev/null || true
}

# Compute average from values file. Prints avg or empty.
perf_values_avg() {
    values_file=$1
    [ -s "$values_file" ] || { echo ""; return 0; }

    awk '
      $1 ~ /^[0-9.]+$/ { s += $1; n++ }
      END { if (n > 0) printf("%.3f\n", s/n); }
    ' "$values_file" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Sysbench helpers
# ---------------------------------------------------------------------------
# Helper: extract "key=value" from a single line of space-separated kv tokens.
kv_get() {
  line=$1
  key=$2
  printf "%s\n" "$line" | awk -v k="$key" '
    {
      for (i=1; i<=NF; i++) {
        split($i, a, "=")
        if (a[1] == k) { print a[2]; exit }
      }
    }'
}

# helper: extract key=value tokens from perf_sysbench_gate_eval_line output (no function def)
kv() {
  line=$1
  key=$2

  printf "%s\n" "$line" | awk -v k="$key" '
    {
      for (i = 1; i <= NF; i++) {
        split($i, a, "=")
        if (a[1] == k) {
          print a[2]
          exit
        }
      }
    }'
}

run_sysbench_case() {
  label=$1
  out_log=$2
  shift 2

  log_info "Running $label → $out_log"
  log_info "CMD: $*"

  if command -v perf_run_cmd_tee >/dev/null 2>&1; then
    perf_run_cmd_tee "$out_log" "$@"
    return $?
  fi

  # fallback
  "$@" >"$out_log" 2>&1
  cat "$out_log"
  return $?
}

# Convert MiB/s -> MB/s (MB = MiB * 1.048576) to match baseline units
sysbench_mib_to_mb() {
  v=$1
  [ -z "$v" ] && { echo ""; return 0; }
 
  if command -v perf_f_mul >/dev/null 2>&1; then
    perf_f_mul "$v" "1.048576"
  else
    awk -v x="$v" 'BEGIN{printf "%.6f", x*1.048576}'
  fi
}

perf_sysbench_extract_total_time_sec() {
    f=$1
    [ -f "$f" ] || { echo ""; return 0; }

    v=$(grep -E 'total time taken by event execution:' "$f" 2>/dev/null \
        | head -n 1 | sed 's/.*: *//; s/[[:space:]]*s.*$//')
    if [ -z "$v" ]; then
        v=$(grep -E '^total time:' "$f" 2>/dev/null \
            | head -n 1 | sed 's/.*: *//; s/[[:space:]]*s.*$//')
    fi

    v=$(printf '%s\n' "$v" | awk '{print $1}')
    if perf_is_number "$v"; then
        printf '%.3f\n' "$v" 2>/dev/null || printf '%s\n' "$v"
    else
        echo ""
    fi
}

perf_sysbench_extract_memory_mbps() {
    f=$1
    [ -f "$f" ] || { echo ""; return 0; }

    line=$(grep -E 'transferred.*\([0-9.]+[[:space:]]*(MiB|MB)/(sec|s)\)' "$f" 2>/dev/null | head -n 1)
    if [ -z "$line" ]; then
        line=$(grep -E '\([0-9.]+[[:space:]]*(MiB|MB)/(sec|s)\)' "$f" 2>/dev/null | head -n 1)
    fi
    [ -n "$line" ] || { echo ""; return 0; }

    v=$(printf '%s\n' "$line" \
        | sed -n 's/.*(\([0-9.][0-9.]*\)[[:space:]]*\(MiB\|MB\)\/\(sec\|s\)).*/\1/p' \
        | head -n 1)

    if perf_is_number "$v"; then
        printf '%.3f\n' "$v" 2>/dev/null || printf '%s\n' "$v"
    else
        echo ""
    fi
}

perf_sysbench_cmd_prefix() {
    core_list=$1
    if [ -n "$core_list" ]; then
        printf 'taskset -c %s' "$core_list"
        return 0
    fi
    echo ""
}

perf_sysbench_run_to_log() {
    prefix=$1
    out_log=$2
    shift 2

    : >"$out_log" 2>/dev/null || true

    if [ -n "$prefix" ]; then
        # Intentionally word-split prefix (taskset -c ...)
        # shellcheck disable=SC2086
        set -- $prefix sysbench "$@" run
        "$@" >"$out_log" 2>&1
        return $?
    fi

    sysbench "$@" run >"$out_log" 2>&1
}

perf_sysbench_values_file() {
    outdir=$1
    tag=$2
    printf '%s/%s.values' "$outdir" "$tag"
}

perf_sysbench_print_iterations() {
    label=$1
    values_file=$2

    if [ ! -s "$values_file" ]; then
        log_warn "$label: no iteration values recorded"
        return 0
    fi

    i=1
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        log_info "$label: iteration $i = $v"
        i=$((i + 1))
    done <"$values_file"
}

perf_sysbench_run_n_and_avg_time() {
    name=$1
    outdir=$2
    tag=$3
    iterations=$4
    prefix=$5
    shift 5

    values_file=$(perf_sysbench_values_file "$outdir" "$tag")
    : >"$values_file" 2>/dev/null || true

    i=1
    while [ "$i" -le "$iterations" ]; do
        log_file="$outdir/${tag}_iter${i}.log"
        log_info "Running $name (iteration $i/$iterations) → $log_file"

        perf_sysbench_run_to_log "$prefix" "$log_file" "$@"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            log_warn "$name: sysbench exited rc=$rc (continuing; will evaluate parsed metrics)"
        fi

        t=$(perf_sysbench_extract_total_time_sec "$log_file")
        if [ -n "$t" ]; then
            echo "$t" >>"$values_file" 2>/dev/null || true
            log_info "$name: iteration $i time_sec=$t"
        else
            log_warn "$name: iteration $i could not parse time from $log_file"
        fi

        i=$((i + 1))
    done

    perf_avg_file "$values_file"
}

perf_sysbench_run_n_and_avg_mem_mbps() {
    name=$1
    outdir=$2
    tag=$3
    iterations=$4
    prefix=$5
    shift 5

    values_file=$(perf_sysbench_values_file "$outdir" "$tag")
    : >"$values_file" 2>/dev/null || true

    i=1
    while [ "$i" -le "$iterations" ]; do
        log_file="$outdir/${tag}_iter${i}.log"
        log_info "Running $name (iteration $i/$iterations) → $log_file"

        perf_sysbench_run_to_log "$prefix" "$log_file" "$@"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            log_warn "$name: sysbench exited rc=$rc (continuing; will evaluate parsed metrics)"
        fi

        mbps=$(perf_sysbench_extract_memory_mbps "$log_file")
        if [ -n "$mbps" ]; then
            echo "$mbps" >>"$values_file" 2>/dev/null || true
            log_info "$name: iteration $i mem_mbps=$mbps"
        else
            log_warn "$name: iteration $i could not parse mem MB/s from $log_file"
        fi

        i=$((i + 1))
    done

    perf_avg_file "$values_file"
}

# ---------------------------------------------------------------------------
# Optional CSV helpers (per-iteration + average)
# ---------------------------------------------------------------------------

perf_csv_init() {
    csv=$1
    [ -n "$csv" ] || return 0

    if [ ! -f "$csv" ]; then
        echo "timestamp,test,metric,unit,threads,iteration,value,core_list,seed,time_sec,extra" >"$csv"
        log_info "CSV created → $csv"
        log_info "CSV header: timestamp,test,metric,unit,threads,iteration,value,core_list,seed,time_sec,extra"
    fi
}

perf_csv_append_line() {
    csv=$1
    line=$2
    [ -n "$csv" ] || return 0
    [ -n "$line" ] || return 0

    echo "$line" >>"$csv" 2>/dev/null || true
    log_info "CSV: $line"
}

perf_sysbench_csv_append_values_and_avg() {
    csv=$1
    test=$2
    metric=$3
    unit=$4
    threads=$5
    values_file=$6
    avg=$7
    core_list=$8
    seed=$9
    time_sec=${10}
    extra=${11}

    [ -n "$csv" ] || return 0

    perf_csv_init "$csv"
    ts=$(nowstamp)

    if [ -s "$values_file" ]; then
        i=1
        while IFS= read -r v; do
            [ -n "$v" ] || continue
            line="$ts,$test,$metric,$unit,$threads,$i,$v,${core_list:-},${seed:-},${time_sec:-},\"$(esc "${extra:-}")\""
            perf_csv_append_line "$csv" "$line"
            i=$((i + 1))
        done <"$values_file"
    else
        line="$ts,$test,$metric,$unit,$threads,1,,${core_list:-},${seed:-},${time_sec:-},\"$(esc "${extra:-}")\""
        perf_csv_append_line "$csv" "$line"
    fi

    if [ -n "$avg" ]; then
        line="$ts,$test,$metric,$unit,$threads,avg,$avg,${core_list:-},${seed:-},${time_sec:-},\"$(esc "${extra:-}")\""
        perf_csv_append_line "$csv" "$line"
    else
        line="$ts,$test,$metric,$unit,$threads,avg,,${core_list:-},${seed:-},${time_sec:-},\"$(esc "${extra:-}")\""
        perf_csv_append_line "$csv" "$line"
    fi
}

# ---------------------------------------------------------------------------
# Final summary writer
# ---------------------------------------------------------------------------

perf_sysbench_write_final_summary() {
    summary_file=$1
    outdir=$2
    iterations=$3
    core_list=$4
    delta=$5
    cpu_tag=$6
    mem_tag=$7
    thr_tag=$8
    mtx_tag=$9
    cpu_avg=${10}
    mem_avg=${11}
    thr_avg=${12}
    mtx_avg=${13}

    cpu_vals=$(perf_sysbench_values_file "$outdir" "$cpu_tag")
    mem_vals=$(perf_sysbench_values_file "$outdir" "$mem_tag")
    thr_vals=$(perf_sysbench_values_file "$outdir" "$thr_tag")
    mtx_vals=$(perf_sysbench_values_file "$outdir" "$mtx_tag")

    {
        echo "Sysbench Summary"
        echo " timestamp : $(nowstamp)"
        echo " iterations : $iterations"
        echo " core_list : ${core_list:-none}"
        echo " delta_allowed : $delta"
        echo ""
        echo "CPU (time_sec, lower better)"
        if [ -s "$cpu_vals" ]; then
            i=1
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                echo " iteration_$i : $v"
                i=$((i + 1))
            done <"$cpu_vals"
        else
            echo " iteration_1 : "
        fi
        echo " avg : ${cpu_avg:-}"
        echo ""
        echo "Memory (MB/s, higher better)"
        if [ -s "$mem_vals" ]; then
            i=1
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                echo " iteration_$i : $v"
                i=$((i + 1))
            done <"$mem_vals"
        else
            echo " iteration_1 : "
        fi
        echo " avg : ${mem_avg:-}"
        echo ""
        echo "Threads (time_sec, lower better)"
        if [ -s "$thr_vals" ]; then
            i=1
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                echo " iteration_$i : $v"
                i=$((i + 1))
            done <"$thr_vals"
        else
            echo " iteration_1 : "
        fi
        echo " avg : ${thr_avg:-}"
        echo ""
        echo "Mutex (time_sec, lower better)"
        if [ -s "$mtx_vals" ]; then
            i=1
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                echo " iteration_$i : $v"
                i=$((i + 1))
            done <"$mtx_vals"
        else
            echo " iteration_1 : "
        fi
        echo " avg : ${mtx_avg:-}"
        echo ""
        echo "Logs in: $outdir"
    } >"$summary_file" 2>/dev/null || true

    log_info "Final summary written → $summary_file"
}

# -----------------------------------------------------------------------------
# Sysbench helpers: run with live console + file logging
# -----------------------------------------------------------------------------
perf_run_cmd_tee() {
    log_file=$1
    shift

    [ -n "$log_file" ] || return 1

    dir=$(dirname "$log_file")
    mkdir -p "$dir" 2>/dev/null || true

    fifo="${log_file}.fifo.$$"
    rm -f "$fifo" 2>/dev/null || true

    if ! mkfifo "$fifo" 2>/dev/null; then
        # Fallback: no fifo support → just log (no live console)
        "$@" >"$log_file" 2>&1
        return $?
    fi

    # Tee reads from FIFO and writes to both console + log file.
    tee "$log_file" <"$fifo" &
    tee_pid=$!

    # Run command, write both stdout+stderr into FIFO
    "$@" >"$fifo" 2>&1
    rc=$?

    # Wait for tee to finish draining FIFO
    wait "$tee_pid" 2>/dev/null || true
    rm -f "$fifo" 2>/dev/null || true

    return "$rc"
}

# -----------------------------------------------------------------------------
# Sysbench CSV append (consistent schema)
# Header: timestamp,test,threads,metric,iteration,value
# -----------------------------------------------------------------------------
perf_sysbench_csv_append() {
    csv=$1
    test=$2
    threads=$3
    metric=$4
    iteration=$5
    value=$6

    [ -n "$csv" ] || return 0
    [ -n "$value" ] || return 0

    dir=$(dirname "$csv")
    mkdir -p "$dir" 2>/dev/null || true

    if [ ! -f "$csv" ] || [ ! -s "$csv" ]; then
        echo "timestamp,test,threads,metric,iteration,value" >"$csv"
    fi

    if command -v nowstamp >/dev/null 2>&1; then
        ts=$(nowstamp)
    else
        ts=$(date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "unknown")
    fi

    echo "$ts,$test,$threads,$metric,$iteration,$value" >>"$csv" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Baseline file parsing helpers
# Format: key=value (spaces around '=' allowed), '#' comments allowed.
# -----------------------------------------------------------------------------
perf_baseline_get_value() {
    f=$1
    key=$2
 
    [ -n "$f" ] || return 0
    [ -f "$f" ] || return 0
    [ -n "$key" ] || return 0
 
    awk -v k="$key" '
        /^[[:space:]]*#/ {next}
        /^[[:space:]]*$/ {next}
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            pos = index(line, "=")
            if (pos <= 0) next
            kk = substr(line, 1, pos-1)
            vv = substr(line, pos+1)
            sub(/[[:space:]]+$/, "", kk)
            sub(/^[[:space:]]+/, "", vv)
            sub(/[[:space:]]+$/, "", vv)
            if (kk == k) { print vv; exit }
        }
    ' "$f" 2>/dev/null
}

# Construct the expected key used in sysbench_baseline.conf
# Example keys:
#   cpu_time_sec.t4=30.001
#   memory_mem_mbps.t4=7213.250
#   threads_time_sec.t4=30.000
#   mutex_time_sec.t4=0.241
perf_sysbench_baseline_key() {
    sb_case=$1
    metric=$2
    thr=$3
    printf "%s_%s.t%s" "$sb_case" "$metric" "$thr"
}

# -----------------------------------------------------------------------------
# Float helpers (POSIX) using awk
# -----------------------------------------------------------------------------
perf_f_add() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.6f", (a+0)+(b+0)}'; }
perf_f_sub() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.6f", (a+0)-(b+0)}'; }
perf_f_mul() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.6f", (a+0)*(b+0)}'; }
perf_f_div() { awk -v a="$1" -v b="$2" 'BEGIN{ if (b==0) exit 1; printf "%.6f",(a/b)}'; }
# pct = (num/den)*100, prints with 2 decimals; empty if invalid
perf_f_pct() {
    num=$1
    den=$2
    awk -v n="$num" -v d="$den" 'BEGIN{
        if ((d+0) == 0) exit 1
        printf "%.2f", ((n+0)/(d+0))*100.0
    }' 2>/dev/null || true
}

# Returns 0 if true, 1 if false
perf_f_ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !((a+0) >= (b+0))}'; }
perf_f_le() { awk -v a="$1" -v b="$2" 'BEGIN{exit !((a+0) <= (b+0))}'; }

# Metric direction:
# - time_sec: lower is better
perf_metric_direction() {
    m=$1
 
    # Lower is better only for explicit time metrics
    case "$m" in
        *time_sec*) echo "lower"; return 0 ;;
    esac
 
    # Everything else (mem_mbps, fileio_*_mbps, etc.) is higher-is-better
    echo "higher"
    return 0
}

# Get baseline value for a given key from key=value file.
# - Ignores blank lines and comments (# ...)
# - Accepts optional whitespace around '='
# Prints value (or empty string if not found).
perf_sysbench_baseline_get() {
    file=$1
    key=$2
 
    [ -f "$file" ] || { printf '%s' ""; return 0; }
    [ -n "$key" ] || { printf '%s' ""; return 0; }
 
    key_esc=$(perf_sed_escape_bre "$key")
 
    # Match "key = value" (value is first token-ish number)
    v=$(
        sed -n \
          -e 's/[[:space:]]*#.*$//' \
          -e '/^[[:space:]]*$/d' \
          -e "s/^[[:space:]]*${key_esc}[[:space:]]*=[[:space:]]*\\([0-9][0-9.]*\\).*$/\\1/p" \
          "$file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

# -----------------------------------------------------------------------------
# Baseline gating evaluation
#
# Inputs:
#   baseline_file, sb_case, threads, metric, avg_value, allowed_deviation
#
# Output via globals:
#   PERF_GATE_STATUS   = PASS|FAIL|NO_BASELINE|NO_AVG
#   PERF_GATE_BASELINE = baseline numeric
#   PERF_GATE_GOAL     = goal numeric
#   PERF_GATE_SCORE_PCT= score percent (higher is better)
#   PERF_GATE_OP       = ">=" or "<="
#
# Return:
#   0 PASS
#   1 FAIL
#   2 No baseline / cannot evaluate
# -----------------------------------------------------------------------------
perf_sysbench_gate_eval() {
    file=$1
    case_name=$2
    threads=$3
    metric=$4
    value=$5
    delta=$6
 
    PERF_GATE_KEY="${case_name}_${metric}.t${threads}"
    PERF_GATE_OP=""
    PERF_GATE_BASELINE=""
    PERF_GATE_GOAL=""
    PERF_GATE_SCORE_PCT=""
    PERF_GATE_STATUS="SKIP"
 
    # Export for external consumers (run.sh) → fixes SC2034
    export PERF_GATE_KEY PERF_GATE_OP PERF_GATE_BASELINE PERF_GATE_GOAL PERF_GATE_SCORE_PCT PERF_GATE_STATUS
 
    [ -f "$file" ] || return 2
    [ -n "$case_name" ] || return 2
    [ -n "$threads" ] || return 2
    [ -n "$metric" ] || return 2
    [ -n "$value" ] || return 2
    [ -n "$delta" ] || delta=0
 
    base=$(perf_sysbench_baseline_get "$file" "$PERF_GATE_KEY")
    [ -n "$base" ] || return 2
 
    PERF_GATE_BASELINE="$base"
    export PERF_GATE_BASELINE
 
    # Decide direction:
    # - Throughput (mem_mbps): higher is better
    # - time_sec: lower is better
    higher_is_better=0
    if [ "$metric" = "mem_mbps" ] || echo "$metric" | grep -q "mbps"; then
        higher_is_better=1
    fi
 
    if [ "$higher_is_better" -eq 1 ]; then
        PERF_GATE_OP=">="
        goal=$(awk -v b="$base" -v d="$delta" 'BEGIN{printf "%.6f", (b*(1-d))}')
        PERF_GATE_GOAL="$goal"
        score=$(awk -v b="$base" -v v="$value" 'BEGIN{ if (b==0) print ""; else printf "%.2f", (v/b*100) }')
        PERF_GATE_SCORE_PCT="$score"
        export PERF_GATE_OP PERF_GATE_GOAL PERF_GATE_SCORE_PCT
 
        pass=$(awk -v v="$value" -v g="$goal" 'BEGIN{print (v+0 >= g+0) ? 1 : 0}')
    else
        PERF_GATE_OP="<="
        goal=$(awk -v b="$base" -v d="$delta" 'BEGIN{printf "%.6f", (b*(1+d))}')
        PERF_GATE_GOAL="$goal"
        # score_pct: convert to "bigger is better" by using base/value
        score=$(awk -v b="$base" -v v="$value" 'BEGIN{ if (v==0) print ""; else printf "%.2f", (b/v*100) }')
        PERF_GATE_SCORE_PCT="$score"
        export PERF_GATE_OP PERF_GATE_GOAL PERF_GATE_SCORE_PCT
 
        pass=$(awk -v v="$value" -v g="$goal" 'BEGIN{print (v+0 <= g+0) ? 1 : 0}')
    fi
 
    if [ "$pass" -eq 1 ]; then
        PERF_GATE_STATUS="PASS"
        export PERF_GATE_STATUS
        return 0
    fi
 
    PERF_GATE_STATUS="FAIL"
    export PERF_GATE_STATUS
    return 1
}

# -----------------------------------------------------------------------------
# Optional sanity warning: epoch timestamps (RTC not set)
# -----------------------------------------------------------------------------
perf_clock_sanity_warn() {
    y=$(date "+%Y" 2>/dev/null || echo "")
    case "$y" in
      ""|*[!0-9]*) return 0 ;;
    esac
    if [ "$y" -lt 2000 ]; then
        if command -v log_warn >/dev/null 2>&1; then
            log_warn "System clock looks unset (year=$y). Timestamps in logs/CSV may be misleading."
        else
            echo "[WARN] System clock looks unset (year=$y). Timestamps in logs/CSV may be misleading." >&2
        fi
    fi
}

# -----------------------------------------------------------------------------
# Gate evaluation (no globals). Prints a single machine-parsable line:
#   status=<PASS|FAIL|NO_BASELINE|NO_AVG> baseline=<..> goal=<..> op=<>=|<=> score_pct=<..> key=<..>
#
# Return:
#   0 PASS
#   1 FAIL
#   2 cannot evaluate (no baseline or no avg)
# -----------------------------------------------------------------------------
perf_sysbench_gate_eval_line() {
    f=$1
    sb_case=$2
    thr=$3
    metric=$4
    avg=$5
    delta=$6
 
    if [ -z "$avg" ]; then
        echo "status=NO_AVG baseline=NA goal=NA op=NA score_pct=NA key=NA"
        return 2
    fi
 
    key=$(perf_sysbench_baseline_key "$sb_case" "$metric" "$thr")
    base=$(perf_baseline_get_value "$f" "$key")
    if [ -z "$base" ]; then
        echo "status=NO_BASELINE baseline=NA goal=NA op=NA score_pct=NA key=$key"
        return 2
    fi
 
    dir=$(perf_metric_direction "$metric")
 
    if [ "$dir" = "higher" ]; then
        one_minus=$(perf_f_sub "1.0" "$delta")
        goal=$(perf_f_mul "$base" "$one_minus")
        score=$(perf_f_pct "$avg" "$base")
        if perf_f_ge "$avg" "$goal"; then
            echo "status=PASS baseline=$base goal=$goal op=>= score_pct=${score:-NA} key=$key"
            return 0
        fi
        echo "status=FAIL baseline=$base goal=$goal op=>= score_pct=${score:-NA} key=$key"
        return 1
    fi
 
    # lower-is-better
    one_plus=$(perf_f_add "1.0" "$delta")
    goal=$(perf_f_mul "$base" "$one_plus")
    score=$(perf_f_pct "$base" "$avg")  # higher is better (baseline/avg)
    if perf_f_le "$avg" "$goal"; then
        echo "status=PASS baseline=$base goal=$goal op=<= score_pct=${score:-NA} key=$key"
        return 0
    fi
    echo "status=FAIL baseline=$base goal=$goal op=<= score_pct=${score:-NA} key=$key"
    return 1
}

# Warn when a path is on tmpfs/ramfs (fileio numbers will be meaningless for storage perf)
perf_fs_sanity_warn() {
    p=$1
    [ -n "$p" ] || return 0

    # Find fstype for the *longest matching* mountpoint in /proc/mounts
    fs=$(
        awk -v path="$p" '
          function is_prefix(mp, s) {
            if (mp == "/") return 1
            return (index(s, mp) == 1)
          }
          BEGIN { best_len = -1; best_fs = "" }
          {
            mp = $2
            f  = $3
            if (is_prefix(mp, path)) {
              l = length(mp)
              if (l > best_len) { best_len = l; best_fs = f }
            }
          }
          END { print best_fs }
        ' /proc/mounts 2>/dev/null
    )

    if [ "$fs" = "tmpfs" ] || [ "$fs" = "ramfs" ]; then
        log_warn "FILEIO safety: FILEIO_DIR=$p is on $fs. Results will reflect RAM/tmpfs, not storage."
        log_warn "FILEIO safety: choose ext4/xfs-backed path (example: /var/tmp/sysbench_fileio or under /)."
    fi
}

# Parse sysbench fileio throughput. sysbench prints:
#   read, MiB/s:  <num>
#   written, MiB/s: <num>
# Some builds show MB/s; handle both.
perf_sysbench_parse_fileio_read_mibps() {
    log_file=$1
    [ -f "$log_file" ] || { echo ""; return 0; }

    v=$(
        sed -n \
          -e 's/^[[:space:]]*read,[[:space:]]*MiB\/s:[[:space:]]*\([0-9.][0-9.]*\).*$/\1/p' \
          -e 's/^[[:space:]]*read,[[:space:]]*MB\/s:[[:space:]]*\([0-9.][0-9.]*\).*$/\1/p' \
          "$log_file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

perf_sysbench_parse_fileio_written_mibps() {
    log_file=$1
    [ -f "$log_file" ] || { echo ""; return 0; }

    v=$(
        sed -n \
          -e 's/^[[:space:]]*written,[[:space:]]*MiB\/s:[[:space:]]*\([0-9.][0-9.]*\).*$/\1/p' \
          -e 's/^[[:space:]]*written,[[:space:]]*MB\/s:[[:space:]]*\([0-9.][0-9.]*\).*$/\1/p' \
          "$log_file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

perf_mibps_to_gbps() {
    mibps=$1
    [ -n "$mibps" ] || { echo ""; return 0; }
    awk -v v="$mibps" 'BEGIN{printf "%.4f", (v/1024.0)}'
}

perf_sysbench_fileio_prepare() {
    dir=$1
    threads=$2
    seed=$3
    total=$4
    num=$5
    blksz=$6
    iomode=$7
    extra=$8
    out_log=$9
 
    [ -n "$dir" ] || return 1
    mkdir -p "$dir" 2>/dev/null || true
 
    (
        cd "$dir" 2>/dev/null || exit 1
 
        set -- sysbench --rand-seed="$seed" --threads="$threads" fileio \
          --file-total-size="$total" \
          --file-num="$num" \
          --file-block-size="$blksz" \
          --file-io-mode="$iomode" \
          --file-test-mode=seqwr
 
        if [ -n "$extra" ]; then
          # shellcheck disable=SC2086
          set -- "$@" $extra
        fi
 
        set -- "$@" prepare
        perf_run_cmd_tee "$out_log" "$@"
    )
}
 
perf_sysbench_fileio_cleanup() {
    dir=$1
    total=$2
    num=$3
    blksz=$4
    iomode=$5
    extra=$6
 
    [ -n "$dir" ] || return 0
 
    (
        cd "$dir" 2>/dev/null || exit 0
 
        set -- sysbench fileio \
          --file-total-size="$total" \
          --file-num="$num" \
          --file-block-size="$blksz" \
          --file-io-mode="$iomode" \
          --file-test-mode=seqwr
 
        if [ -n "$extra" ]; then
          # shellcheck disable=SC2086
          set -- "$@" $extra
        fi
 
        set -- "$@" cleanup
        "$@" >/dev/null 2>&1 || true
    )
    return 0
}
 
# Runs one fileio mode and prints one line of kv tokens:
#   mode=seqwr mibps=0.40 gbps=0.0004
perf_sysbench_fileio_run_mode() {
    dir=$1
    threads=$2
    seed=$3
    time=$4
    total=$5
    num=$6
    blksz=$7
    iomode=$8
    extra=$9
    mode=${10}
    out_log=${11}
 
    [ -n "$dir" ] || { echo ""; return 1; }
 
    (
        cd "$dir" 2>/dev/null || exit 1
 
        set -- sysbench --time="$time" --rand-seed="$seed" --threads="$threads" fileio \
          --file-total-size="$total" \
          --file-num="$num" \
          --file-block-size="$blksz" \
          --file-io-mode="$iomode" \
          --file-test-mode="$mode"
 
        if [ -n "$extra" ]; then
          # shellcheck disable=SC2086
          set -- "$@" $extra
        fi
 
        set -- "$@" run
        perf_run_cmd_tee "$out_log" "$@"
    ) || true
 
    case "$mode" in
      seqrd)
        r=$(perf_sysbench_parse_fileio_read_mibps "$out_log")
        g=$(perf_mibps_to_gbps "$r")
        printf 'mode=%s mibps=%s gbps=%s\n' "$mode" "${r:-}" "${g:-}"
        ;;
      seqwr|rndwr)
        w=$(perf_sysbench_parse_fileio_written_mibps "$out_log")
        printf 'mode=%s mibps=%s gbps=\n' "$mode" "${w:-}"
        ;;
      *)
        printf 'mode=%s mibps= gbps=\n' "$mode"
        ;;
    esac
    return 0
}

# Extract sysbench fileio throughput (MiB/s) for "read" or "written"
# Example lines:
#   Throughput:
#     read, MiB/s:                  4755.69
#     written, MiB/s:               3849.61
perf_sysbench_parse_fileio_mibps() {
    log_file=$1
    which=$2  # "read" or "written"

    [ -f "$log_file" ] || { printf '%s' ""; return 0; }
    [ -n "$which" ] || which="read"

    v=$(
        sed -n \
          -e "s/^[[:space:]]*$which,[[:space:]]*MiB\/s:[[:space:]]*\\([0-9][0-9.]*\\).*$/\\1/p" \
          "$log_file" 2>/dev/null | head -n 1
    )
    printf '%s' "$v"
}

# Return filesystem type of the mount backing a path (best-effort)
perf_path_fstype() {
    p=$1
    [ -n "$p" ] || { echo "unknown"; return 0; }

    # Normalize path
    case "$p" in
        /*) : ;;
        *) p="/$p" ;;
    esac

    # Pick the longest mountpoint prefix match from /proc/mounts
    awk -v P="$p" '
      function is_prefix(mp, path) {
        if (mp == "/") return 1
        return (index(path, mp "/") == 1 || path == mp)
      }
      {
        mp=$2; fs=$3
        if (is_prefix(mp, P)) {
          if (length(mp) > bestlen) { bestlen=length(mp); bestfs=fs; bestmp=mp }
        }
      }
      END {
        if (bestfs == "") bestfs="unknown"
        print bestfs
      }
    ' /proc/mounts 2>/dev/null
}

perf_is_tmpfs_path() {
    p=$1
    fs=$(perf_path_fstype "$p")
    case "$fs" in
        tmpfs|ramfs) return 0 ;;
    esac
    return 1
}

# Choose a writable directory that is NOT on tmpfs/ramfs.
# Echoes chosen dir (creates it).
perf_pick_fileio_dir() {
    # Candidates (prefer real disk)
    for d in \
        "/var/tmp/sysbench_fileio" \
        "/root/sysbench_fileio" \
        "/home/root/sysbench_fileio" \
        "/sysbench_fileio"
    do
        mkdir -p "$d" 2>/dev/null || continue
        if ! perf_is_tmpfs_path "$d"; then
            echo "$d"
            return 0
        fi
    done

    # Last resort (will be tmpfs on many systems)
    d="/tmp/sysbench_fileio"
    mkdir -p "$d" 2>/dev/null || true
    echo "$d"
    return 0
}

# Sysbench default threads is 1. Only pass --threads for non-1 to keep behavior consistent.
sysbench_threads_opt() {
  t=$1
  if [ -n "$t" ] && [ "$t" != "1" ]; then
    printf '%s' "--threads=$t"
  fi
}

# Treat placeholder baselines (__FILL_ME__) as "no baseline" (report-only, no gate fail).
perf_sysbench_gate_eval_line_safe() {
  f=$1
  sb_case=$2
  thr=$3
  metric=$4
  avg=$5
  delta=$6

  if [ -z "$avg" ]; then
    echo "status=NO_AVG baseline=NA goal=NA op=NA score_pct=NA key=NA"
    return 2
  fi

  if command -v perf_sysbench_baseline_key >/dev/null 2>&1 && command -v perf_baseline_get_value >/dev/null 2>&1; then
    key=$(perf_sysbench_baseline_key "$sb_case" "$metric" "$thr")
    base=$(perf_baseline_get_value "$f" "$key")
    if [ -z "$base" ] || [ "$base" = "__FILL_ME__" ]; then
      echo "status=NO_BASELINE baseline=NA goal=NA op=NA score_pct=NA key=$key"
      return 2
    fi
  fi

  perf_sysbench_gate_eval_line "$f" "$sb_case" "$thr" "$metric" "$avg" "$delta"
  return $?
}

###############################################################################
# Tiotest helpers (Storage_Tiotest)
###############################################################################
tiotest_is_tmpfs_path() {
  # Best-effort: detect if a path is on tmpfs
  # Usage: tiotest_is_tmpfs_path /path ; returns 0 if tmpfs, 1 otherwise
  p=$1
  [ -z "$p" ] && return 1
  if command -v df >/dev/null 2>&1; then
    # BusyBox df prints "Filesystem" and type may not be available.
    # Use /proc/mounts as primary.
    :
  fi
  if [ -r /proc/mounts ]; then
    # Find the mountpoint for p and check fstype
    # Simple heuristic: if any mount entry matches prefix and fstype=tmpfs
    mp=""
    while read -r _dev mnt fstype rest; do
      case "$p" in
        "$mnt"|"$mnt"/*)
          # pick longest matching mountpoint
          if [ -z "$mp" ] || [ "${#mnt}" -gt "${#mp}" ]; then
            mp="$mnt"
            mpfstype="$fstype"
          fi
          ;;
      esac
    done </proc/mounts
    [ "${mpfstype:-}" = "tmpfs" ] && return 0
  fi
  return 1
}

tiotest_drop_caches_best_effort() {
  # Avoid SC2015; best-effort only
  if command -v perf_drop_caches >/dev/null 2>&1; then
    perf_drop_caches 2>/dev/null || true
    return 0
  fi
  # fallback
  if [ -w /proc/sys/vm/drop_caches ]; then
    page_cache_drop >/dev/null 2>&1 || true
    return 0
  fi
  return 1
}

tiotest_extract_mbps() {
  # Extract MB/s rate from tiotest tables; returns the LAST matching row.
  # Args: <logfile> <label_regex>   (ex: "Write" or "Read")
  logf=$1
  lbl=$2
 
  awk -v lbl="$lbl" '
    BEGIN{v=""}
    /^[[:space:]]*\|/ && $0 ~ lbl {
      if (match($0, /[0-9]+(\.[0-9]+)?[[:space:]]*MB\/s/)) {
        s=substr($0, RSTART, RLENGTH)
        gsub(/[[:space:]]*MB\/s/, "", s)
        v=s
      }
    }
    END{
      if (v=="") exit 1
      print v
    }
  ' "$logf"
}

tiotest_extract_iops() {
  # Many tiotest builds print IOPS only for random rows; if absent returns empty.
  # Args: <logfile> <label_regex>
  logf=$1
  lbl=$2

  # Try to capture number in an "IOPS" column if present.
  # We do not assume fixed column count; instead grep a number near "IOPS".
  awk -v lbl="$lbl" '
    BEGIN{v=""}
    /^\|/ && $0 ~ lbl {
      # If line contains IOPS number, try to pick it.
      # Common format: "... | 11624 | ..."
      # We take the largest integer on the line as a heuristic.
      nmax=""
      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+$/) {
          if (nmax=="" || $i+0 > nmax+0) nmax=$i
        }
      }
      v=nmax
    }
    END{ print v }
  ' "$logf" 2>/dev/null
}

tiotest_extract_latency_block() {
  logf=$1
  item=$2   # "Write" / "Read" / "Random Write" / "Random Read"
 
  awk -v item="$item" '
    BEGIN { inblk=0; la=""; lm=""; p2=""; p10="" }
 
    /^Tiotest latency results/ { inblk=1; next }
    inblk==1 && /^`/ { inblk=0 }                  # end of ascii table (best-effort)
 
    # Match the latency row for the requested item
    inblk==1 && $0 ~ /^\|/ && $0 ~ ("|[[:space:]]*" item "[[:space:]]*\\|") {
      # Extract numbers that appear *after* the item label.
      # Latency rows look like:
      # | Write | 0.002 ms | 0.022 ms | 0.00000 | 0.00000 |
      # We collect numeric tokens only, ignoring "ms" and pipes.
      n=0
      for (i=1; i<=NF; i++) {
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
          n++
          if (n==1) la=$i
          else if (n==2) lm=$i
          else if (n==3) p2=$i
          else if (n==4) p10=$i
        }
      }
    }
 
    END {
      # Print only numeric fields; empty means "not found"
      printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10
    }
  ' "$logf" 2>/dev/null
}

tiotest_metrics_append() {
  mf=$1; mode=$2; thr=$3; mbps=$4; iops=$5; latavg=$6; latmax=$7; pct2=$8; pct10=$9
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$mode" "$thr" "${mbps:-}" "${iops:-}" "${latavg:-}" "${latmax:-}" "${pct2:-}" "${pct10:-}" >>"$mf"
}

# ---------------- perf helpers: normalize/validate numeric metrics ----------------
 
perf_norm_metric() {
  case "${1:-}" in
    ""|"unknown"|"UNKNOWN"|"NA"|"N/A"|"n/a") printf "%s" "NA" ;;
    *) printf "%s" "$1" ;;
  esac
}
 
perf_is_number() {
  # integer or decimal (e.g., 10, 10.5, 0.000)
  echo "${1:-}" | awk '
    $0 ~ /^[0-9]+([.][0-9]+)?$/ { exit 0 }
    { exit 1 }
  '
}
 
perf_append_if_number() {
  # $1=file $2=value
  if perf_is_number "${2:-}"; then
    perf_values_append "$1" "$2"
  fi
}

tiotest_build_common_args() {
  # Helper: build common flags list for tiotest
  # Echoes args; caller can use: set -- $(tiotest_build_common_args ...)
  # Args:
  # threads dir use_raw block_bytes file_mb rnd_ops hide_lat terse W S c debug offset_mb offset_first
  tt=$1; dir=$2; use_raw=$3
  bs=$4; fmb=$5; rops=$6
  hide_lat=$7; terse=$8; wphase=$9; syncw=${10}; cons=${11}; dbg=${12}
  offmb=${13}; ofirst=${14}

  args="-t $tt -d $dir -b $bs -f $fmb"
  if [ "$use_raw" = "1" ]; then
    args="$args -R"
    [ -n "$offmb" ] && args="$args -o $offmb"
    [ "$ofirst" = "1" ] && args="$args -O"
  fi
  [ -n "$rops" ] && args="$args -r $rops"
  [ "$hide_lat" = "1" ] && args="$args -L"
  [ "$terse" = "1" ] && args="$args -T"
  [ "$wphase" = "1" ] && args="$args -W"
  [ "$syncw" = "1" ] && args="$args -S"
  [ "$cons" = "1" ] && args="$args -c"
  [ -n "$dbg" ] && args="$args -D $dbg"

  echo "$args"
}

perf_tiotest_run_seq_pair() {
  # Run sequential Write+Read in ONE invocation and collect:
  #  - MB/s for Write and Read
  #  - IOPS (estimated from MB/s and block size)
  #  - Latency stats if present (avg/max/%>2s/%>10s), otherwise leave empty
  #
  # Args:
  # bin threads dir use_raw seq_block seq_file_mb hide_lat terse W S c debug offset_mb offset_first logf metrics
  bin=$1; tt=$2; dir=$3; use_raw=$4
  bs=$5; fmb=$6
  hide_lat=$7; terse=$8; wphase=$9; syncw=${10}; cons=${11}; dbg=${12}
  offmb=${13}; ofirst=${14}
  logf=${15}; metrics=${16}
 
  : >"$logf" 2>/dev/null || true
 
  common=$(tiotest_build_common_args "$tt" "$dir" "$use_raw" "$bs" "$fmb" "" \
    "$hide_lat" "$terse" "$wphase" "$syncw" "$cons" "$dbg" "$offmb" "$ofirst")
 
  log_info "RUN: $bin $common -k 1 -k 3"
  # shellcheck disable=SC2086
  "$bin" $common -k 1 -k 3 >>"$logf" 2>&1 || true
 
  # ---------------- MB/s ----------------
  seqwr_mbps=$(tiotest_extract_mbps "$logf" "Write" 2>/dev/null || true)
  seqrd_mbps=$(tiotest_extract_mbps "$logf" "Read" 2>/dev/null || true)
 
  # ---------------- IOPS estimate ----------------
  seqwr_iops=""
  seqrd_iops=""
  if [ -n "$bs" ] && [ "$bs" -gt 0 ] 2>/dev/null; then
    if [ -n "$seqwr_mbps" ]; then
      seqwr_iops=$(awk -v mbps="$seqwr_mbps" -v b="$bs" 'BEGIN{ if (b>0) printf "%.0f", (mbps*1024*1024)/b }' 2>/dev/null)
    fi
    if [ -n "$seqrd_mbps" ]; then
      seqrd_iops=$(awk -v mbps="$seqrd_mbps" -v b="$bs" 'BEGIN{ if (b>0) printf "%.0f", (mbps*1024*1024)/b }' 2>/dev/null)
    fi
  fi
 
  # ---------------- Latency (best-effort) ----------------
  # Strictly parse numeric columns from:
  # | Write | <avg> ms | <max> ms | <pct2> | <pct10> |
  # | Read  | <avg> ms | <max> ms | <pct2> | <pct10> |
  # Ensures we never output "Write"/"|" into metrics.tsv.
  seqwr_latavg=""; seqwr_latmax=""; seqwr_pct2=""; seqwr_pct10=""
  seqrd_latavg=""; seqrd_latmax=""; seqrd_pct2=""; seqrd_pct10=""
 
  row=$(awk '
    BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
    /^Tiotest latency results/ { inlat=1; next }
    inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Write[[:space:]]*\|/ {
      n=0
      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
          n++
          if (n==1) la=$i
          else if (n==2) lm=$i
          else if (n==3) p2=$i
          else if (n==4) p10=$i
        }
      }
    }
    END {
      if (la=="") exit 1
      printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10
    }
  ' "$logf" 2>/dev/null || true)
 
  if [ -n "$row" ]; then
    # split by tabs
    seqwr_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
    seqwr_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
    seqwr_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
    seqwr_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
  fi
 
  row=$(awk '
    BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
    /^Tiotest latency results/ { inlat=1; next }
    inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Read[[:space:]]*\|/ {
      n=0
      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
          n++
          if (n==1) la=$i
          else if (n==2) lm=$i
          else if (n==3) p2=$i
          else if (n==4) p10=$i
        }
      }
    }
    END {
      if (la=="") exit 1
      printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10
    }
  ' "$logf" 2>/dev/null || true)
 
  if [ -n "$row" ]; then
    seqrd_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
    seqrd_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
    seqrd_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
    seqrd_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
  fi
 
  # ---------------- Emit metrics (8 columns) ----------------
  tiotest_metrics_append "$metrics" "seqwr" "$tt" "$seqwr_mbps" "$seqwr_iops" \
    "$seqwr_latavg" "$seqwr_latmax" "$seqwr_pct2" "$seqwr_pct10"
 
  tiotest_metrics_append "$metrics" "seqrd" "$tt" "$seqrd_mbps" "$seqrd_iops" \
    "$seqrd_latavg" "$seqrd_latmax" "$seqrd_pct2" "$seqrd_pct10"
 
  if [ -z "$seqwr_mbps" ] && [ -z "$seqrd_mbps" ]; then
    return 1
  fi
  return 0
}

perf_tiotest_run_rnd_pair() {
  # Random pair runner with robust rndwr + rndrd capture and clean 8-column TSV emission.
  # Primary: run BOTH (Write+Read) using -k 1 -k 3 (matches your proven manual command).
  # Fallback: legacy probing if Read doesn't appear (some builds behave oddly / pid-file issues).
  #
  # Args:
  # bin threads dir use_raw rnd_block rnd_file_mb rnd_ops hide_lat terse W S c debug offset_mb offset_first logf metrics
  bin=$1; tt=$2; dir=$3; use_raw=$4
  bs=$5; fmb=$6; rops=$7
  hide_lat=$8; terse=$9; wphase=${10}; syncw=${11}; cons=${12}; dbg=${13}
  offmb=${14}; ofirst=${15}
  logf=${16}; metrics=${17}
 
  : >"$logf" 2>/dev/null || true
 
  common=$(tiotest_build_common_args "$tt" "$dir" "$use_raw" "$bs" "$fmb" "$rops" \
    "$hide_lat" "$terse" "$wphase" "$syncw" "$cons" "$dbg" "$offmb" "$ofirst")
 
  tmp_both="${logf}.rndboth.tmp"
  tmp_wr="${logf}.rndwr.tmp"
  tmp_rd="${logf}.rndrd.tmp"
  : >"$tmp_both" 2>/dev/null || true
  : >"$tmp_wr" 2>/dev/null || true
  : >"$tmp_rd" 2>/dev/null || true
 
  rndwr_mbps=""; rndwr_iops=""; rndwr_latavg=""; rndwr_latmax=""; rndwr_pct2=""; rndwr_pct10=""
  rndrd_mbps=""; rndrd_iops=""; rndrd_latavg=""; rndrd_latmax=""; rndrd_pct2=""; rndrd_pct10=""
 
  # ---------------- Primary: BOTH random write + random read ----------------
  log_info "RUN (rnd both): $bin $common -k 1 -k 3"
  # shellcheck disable=SC2086
  "$bin" $common -k 1 -k 3 >"$tmp_both" 2>&1 || true
  cat "$tmp_both" >>"$logf" 2>/dev/null || true
 
  rndwr_mbps=$(tiotest_extract_mbps "$tmp_both" "Write" 2>/dev/null || true)
  rndrd_mbps=$(tiotest_extract_mbps "$tmp_both" "Read" 2>/dev/null || true)
 
  # Latency parsing (best-effort): strict match "| Write |" and "| Read |"
  row=$(awk '
    BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
    /^Tiotest latency results/ { inlat=1; next }
    inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Write[[:space:]]*\|/ {
      n=0
      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
          n++
          if (n==1) la=$i
          else if (n==2) lm=$i
          else if (n==3) p2=$i
          else if (n==4) p10=$i
        }
      }
    }
    END {
      if (la=="") exit 1
      printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10
    }
  ' "$tmp_both" 2>/dev/null || true)
  if [ -n "$row" ]; then
    rndwr_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
    rndwr_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
    rndwr_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
    rndwr_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
  fi
 
  row=$(awk '
    BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
    /^Tiotest latency results/ { inlat=1; next }
    inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Read[[:space:]]*\|/ {
      n=0
      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
          n++
          if (n==1) la=$i
          else if (n==2) lm=$i
          else if (n==3) p2=$i
          else if (n==4) p10=$i
        }
      }
    }
    END {
      if (la=="") exit 1
      printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10
    }
  ' "$tmp_both" 2>/dev/null || true)
  if [ -n "$row" ]; then
    rndrd_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
    rndrd_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
    rndrd_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
    rndrd_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
  fi
 
  # If Read missing, fallback to legacy probing
  if [ -z "$rndrd_mbps" ]; then
    log_info "rndrd missing in primary run; falling back to legacy probing"
 
    # Phase 1: try to collect write
    log_info "RUN (rndwr fallback): $bin $common -k 0 -k 2 -k 3"
    # shellcheck disable=SC2086
    "$bin" $common -k 0 -k 2 -k 3 >"$tmp_wr" 2>&1 || true
    cat "$tmp_wr" >>"$logf" 2>/dev/null || true
    [ -z "$rndwr_mbps" ] && rndwr_mbps=$(tiotest_extract_mbps "$tmp_wr" "Write" 2>/dev/null || true)
 
    # Phase 2: prep + attempt read (best-effort)
    log_info "RUN (rndrd+prep fallback): $bin -t $tt -d $dir -b $bs -f $fmb -k 1 -k 2 -k 3 ; then $bin $common -k 0 -k 1 -k 2"
    "$bin" -t "$tt" -d "$dir" -b "$bs" -f "$fmb" -k 1 -k 2 -k 3 >>"$tmp_rd" 2>&1 || true
    # shellcheck disable=SC2086
    "$bin" $common -k 0 -k 1 -k 2 >>"$tmp_rd" 2>&1 || true
    cat "$tmp_rd" >>"$logf" 2>/dev/null || true
 
    [ -z "$rndwr_mbps" ] && rndwr_mbps=$(tiotest_extract_mbps "$tmp_rd" "Write" 2>/dev/null || true)
    rndrd_mbps=$(tiotest_extract_mbps "$tmp_rd" "Read" 2>/dev/null || true)
 
    # Latency from fallback read log (if any)
    if [ -z "$rndwr_latavg" ]; then
      row=$(awk '
        BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
        /^Tiotest latency results/ { inlat=1; next }
        inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Write[[:space:]]*\|/ {
          n=0
          for (i=1;i<=NF;i++){
            if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
              n++
              if (n==1) la=$i
              else if (n==2) lm=$i
              else if (n==3) p2=$i
              else if (n==4) p10=$i
            }
          }
        }
        END { if (la=="") exit 1; printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10 }
      ' "$tmp_rd" 2>/dev/null || true)
      if [ -n "$row" ]; then
        rndwr_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
        rndwr_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
        rndwr_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
        rndwr_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
      fi
    fi
 
    if [ -z "$rndrd_latavg" ]; then
      row=$(awk '
        BEGIN { inlat=0; la=""; lm=""; p2=""; p10="" }
        /^Tiotest latency results/ { inlat=1; next }
        inlat==1 && $0 ~ /^\|/ && $0 ~ /|[[:space:]]*Read[[:space:]]*\|/ {
          n=0
          for (i=1;i<=NF;i++){
            if ($i ~ /^[0-9]+(\.[0-9]+)?$/) {
              n++
              if (n==1) la=$i
              else if (n==2) lm=$i
              else if (n==3) p2=$i
              else if (n==4) p10=$i
            }
          }
        }
        END { if (la=="") exit 1; printf "%s\t%s\t%s\t%s\n", la, lm, p2, p10 }
      ' "$tmp_rd" 2>/dev/null || true)
      if [ -n "$row" ]; then
        rndrd_latavg=$(printf '%s' "$row" | awk -F'\t' '{print $1}')
        rndrd_latmax=$(printf '%s' "$row" | awk -F'\t' '{print $2}')
        rndrd_pct2=$(printf '%s' "$row" | awk -F'\t' '{print $3}')
        rndrd_pct10=$(printf '%s' "$row" | awk -F'\t' '{print $4}')
      fi
    fi
  fi
 
  # ---------------- IOPS estimation ----------------
  if [ -n "$bs" ] && [ "$bs" -gt 0 ] 2>/dev/null; then
    if [ -n "$rndwr_mbps" ]; then
      rndwr_iops=$(awk -v mbps="$rndwr_mbps" -v b="$bs" 'BEGIN{ if (b>0) printf "%.0f", (mbps*1024*1024)/b }' 2>/dev/null)
    fi
    if [ -n "$rndrd_mbps" ]; then
      rndrd_iops=$(awk -v mbps="$rndrd_mbps" -v b="$bs" 'BEGIN{ if (b>0) printf "%.0f", (mbps*1024*1024)/b }' 2>/dev/null)
    fi
  fi
 
  # ---------------- Emit metrics (8 columns) ----------------
  tiotest_metrics_append "$metrics" "rndwr" "$tt" "$rndwr_mbps" "$rndwr_iops" \
    "$rndwr_latavg" "$rndwr_latmax" "$rndwr_pct2" "$rndwr_pct10"
 
  tiotest_metrics_append "$metrics" "rndrd" "$tt" "$rndrd_mbps" "$rndrd_iops" \
    "$rndrd_latavg" "$rndrd_latmax" "$rndrd_pct2" "$rndrd_pct10"
 
  rm -f "$tmp_both" "$tmp_wr" "$tmp_rd" 2>/dev/null || true
 
  # Success if we got rndwr or rndrd
  [ -n "$rndwr_mbps" ] && return 0
  [ -n "$rndrd_mbps" ] && return 0
  return 1
}

# --- Tiotest baseline format support (suite=... threads=... metric=... baseline=... goal=... op=...) ---
perf_tiotest_baseline_lookup_kv() {
  f=$1; suite=$2; thr=$3; metric=$4
  # prints: "baseline op goal" or empty
  awk -v s="$suite" -v t="$thr" -v m="$metric" '
    {
      sv=""; tv=""; mv=""; b=""; g=""; o="";
      for (i=1; i<=NF; i++) {
        split($i, a, "=");
        if (a[1]=="suite") sv=a[2];
        else if (a[1]=="threads") tv=a[2];
        else if (a[1]=="metric") mv=a[2];
        else if (a[1]=="baseline") b=a[2];
        else if (a[1]=="goal") g=a[2];
        else if (a[1]=="op") o=a[2];
      }
      if (sv==s && tv==t && mv==m) {
        print b, o, g;
        exit;
      }
    }
  ' "$f"
}

perf_tiotest_baseline_prefix() {
  suite=$1
  thr=$2
  metric=$3
  echo "${suite}.${thr}.${metric}"
}

# Tiotest-specific gating wrapper.
# Purpose: isolate tiotest gating logic from sysbench helpers to avoid regressions.
# Contract: returns 0=PASS, 1=FAIL, 2=NO_BASELINE/NO_AVG style (same shape as sysbench wrapper).
perf_tiotest_gate_eval_line_safe() {
  f=$1
  suite=$2
  thr=$3
  metric=$4
  avg=$5
  delta=$6

  if [ -z "$avg" ]; then
    echo "status=NO_AVG baseline=NA goal=NA op=NA score_pct=NA key=NA"
    return 2
  fi

  prefix=$(perf_tiotest_baseline_prefix "$suite" "$thr" "$metric")

  base=$(perf_baseline_get_value "$f" "${prefix}.baseline")
  goal=$(perf_baseline_get_value "$f" "${prefix}.goal")
  op=$(perf_baseline_get_value "$f" "${prefix}.op")

  if [ -z "$base" ] || [ -z "$op" ] || [ "$base" = "__FILL_ME__" ]; then
    echo "status=NO_BASELINE baseline=NA goal=NA op=NA score_pct=NA key=${prefix}"
    return 2
  fi

  # If goal missing, derive from baseline and delta (best-effort).
  if [ -z "$goal" ] || [ "$goal" = "__FILL_ME__" ]; then
    # delta default to 0 if empty/non-numeric
    case "$delta" in
      ""|*[!0-9.]*)
        delta=0
        ;;
    esac

    case "$op" in
      ">="|">")
        goal=$(awk -v b="$base" -v d="$delta" 'BEGIN{ printf "%.6f", (b+0)*(1.0-(d+0)) }' 2>/dev/null)
        ;;
      "<="|"<")
        goal=$(awk -v b="$base" -v d="$delta" 'BEGIN{ printf "%.6f", (b+0)*(1.0+(d+0)) }' 2>/dev/null)
        ;;
      "="|"==")
        goal=$base
        ;;
      *)
        echo "status=BAD_OP baseline=$base goal=NA op=$op score_pct=NA key=${prefix}"
        return 2
        ;;
    esac
  fi

  if [ -z "$goal" ]; then
    echo "status=NO_BASELINE baseline=$base goal=NA op=$op score_pct=NA key=${prefix}"
    return 2
  fi

  score=$(awk -v a="$avg" -v b="$base" 'BEGIN{ if ((b+0)>0) printf "%.1f", ((a+0)/(b+0))*100; else print "NA" }' 2>/dev/null)

  fail=0
  case "$op" in
    ">=") awk -v a="$avg" -v g="$goal" 'BEGIN{exit ((a+0) >= (g+0))?0:1}' || fail=1 ;;
    "<=") awk -v a="$avg" -v g="$goal" 'BEGIN{exit ((a+0) <= (g+0))?0:1}' || fail=1 ;;
    ">")  awk -v a="$avg" -v g="$goal" 'BEGIN{exit ((a+0) >  (g+0))?0:1}' || fail=1 ;;
    "<")  awk -v a="$avg" -v g="$goal" 'BEGIN{exit ((a+0) <  (g+0))?0:1}' || fail=1 ;;
    "="|"==") awk -v a="$avg" -v g="$goal" 'BEGIN{exit ((a+0) == (g+0))?0:1}' || fail=1 ;;
    *)
      echo "status=BAD_OP baseline=$base goal=$goal op=$op score_pct=$score key=${prefix}"
      return 2
      ;;
  esac

  if [ "$fail" -eq 0 ]; then
    echo "status=PASS baseline=$base goal=$goal op=$op score_pct=$score key=${prefix}"
    return 0
  fi

  echo "status=FAIL baseline=$base goal=$goal op=$op score_pct=$score key=${prefix}"
  return 1
}

###############################################################################
# Geekbench / Performance reusable helpers for lib_performance.sh
###############################################################################
# -----------------------------------------------------------------------------
# Small local-safe helpers (do not depend on other libs)
# -----------------------------------------------------------------------------
perf_nowstamp_safe() {
  if command -v nowstamp >/dev/null 2>&1; then
    nowstamp
  else
    date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || date
  fi
}

perf_is_number_safe() {
  v=$1
  [ -n "$v" ] || return 1
  # Accept: 123 or 123.45
  case "$v" in
    *[!0-9.]*|"."|*.*.*) return 1 ;;
  esac
  w=$v
  if printf '%s' "$v" | grep -q '\.' 2>/dev/null; then
    w=$(printf '%s' "$v" | tr -d '.')
  fi
  [ -n "$w" ] || return 1
  case "$w" in *[!0-9]*) return 1 ;; esac
  return 0
}

perf_avg_file_safe() {
  file=$1
  [ -f "$file" ] || return 0
  awk '
    $0 ~ /^[0-9]+(\.[0-9]+)?$/ { n++; s+=$0 }
    END { if (n>0) printf "%.3f", s/n }
  ' "$file" 2>/dev/null
}

perf_csv_escape() {
  # Escape for putting inside "...", double quotes
  printf '%s' "$1" | sed 's/"/""/g'
}

# POSIX-safe: preserve rc without PIPESTATUS (no tee pipeline).
# If perf_run_cmd_tee exists, use it (it should already be POSIX-safe in your tree).
perf_run_cmd_tee_safe() {
  # perf_run_cmd_tee_safe LOGFILE -- cmd...
  logfile=$1
  shift
  if [ "${1:-}" = "--" ]; then
    shift
  fi

  : >"$logfile" 2>/dev/null || true

  if command -v perf_run_cmd_tee >/dev/null 2>&1; then
    perf_run_cmd_tee "$logfile" "$@"
    return $?
  fi

  # Fallback: capture output to logfile, then print logfile to console.
  if command -v stdbuf >/dev/null 2>&1; then
    stdbuf -oL -eL "$@" >"$logfile" 2>&1
    rc=$?
  else
    "$@" >"$logfile" 2>&1
    rc=$?
  fi

  cat "$logfile" 2>/dev/null || true
  return "$rc"
}

# -----------------------------------------------------------------------------
# Basic file + log helper
# -----------------------------------------------------------------------------

# perf_write_and_log FILE MESSAGE...
# Append message to file and also log_info to console
perf_write_and_log() {
  file=$1
  shift
  msg=$*
  [ -n "$file" ] || return 1
  printf "%s\n" "$msg" >>"$file" 2>/dev/null || true
  if command -v log_info >/dev/null 2>&1; then
    log_info "$msg"
  else
    printf "[INFO] %s\n" "$msg"
  fi
}

# -----------------------------------------------------------------------------
# Live progress runner
# -----------------------------------------------------------------------------

# perf_run_cmd_with_progress OUTDIR RUN_LOG HEARTBEAT_SECS LABEL -- CMD...
# - Streams raw command output to console
# - Writes raw output to RUN_LOG
# - Emits log_info progress + heartbeat lines while running
#
# Requires: mkfifo, sleep, awk (stdbuf optional)
perf_run_cmd_with_progress() {
  outdir=$1
  run_log=$2
  heartbeat_secs=$3
  label=$4
  shift 4
 
  mkdir -p "${outdir:-.}" 2>/dev/null || true
  : >"$run_log" 2>/dev/null || true
 
  case "${heartbeat_secs:-}" in
    ""|*[!0-9]*) heartbeat_secs=15 ;;
  esac
  if [ "$heartbeat_secs" -lt 1 ] 2>/dev/null; then
    heartbeat_secs=15
  fi
 
  if [ "${1:-}" != "--" ]; then
    log_warn "perf_run_cmd_with_progress: missing -- separator, falling back to tee"
    perf_run_cmd_tee_safe "$run_log" -- "$@"
    return $?
  fi
  shift
 
  tmpdir=$(mktemp -d "$outdir/.perftmp.XXXXXX" 2>/dev/null)
  if [ -z "${tmpdir:-}" ] || [ ! -d "$tmpdir" ]; then
    tmpdir=$(mktemp -d 2>/dev/null)
  fi
  if [ -z "${tmpdir:-}" ] || [ ! -d "$tmpdir" ]; then
    log_warn "perf_run_cmd_with_progress: mktemp failed, falling back to tee"
    perf_run_cmd_tee_safe "$run_log" -- "$@"
    return $?
  fi
 
  fifo="$tmpdir/fifo"
  status_file="$tmpdir/status"
  : >"$status_file" 2>/dev/null || true
 
  if ! mkfifo "$fifo" 2>/dev/null; then
    rm -rf "$tmpdir" 2>/dev/null || true
    log_warn "perf_run_cmd_with_progress: mkfifo failed, falling back to tee"
    perf_run_cmd_tee_safe "$run_log" -- "$@"
    return $?
  fi
 
  log_info "Progress, $label, started"
  log_info "Progress, command, $*"
  printf "%s\n" "$label, invoked, waiting for output" >"$status_file" 2>/dev/null || true
 
  if command -v stdbuf >/dev/null 2>&1; then
    (stdbuf -oL -eL "$@" >"$fifo" 2>&1) &
  else
    ("$@" >"$fifo" 2>&1) &
  fi
  pid=$!
 
  (
    while kill -0 "$pid" 2>/dev/null; do
      sleep "$heartbeat_secs" 2>/dev/null || break
      if kill -0 "$pid" 2>/dev/null; then
        s=$(cat "$status_file" 2>/dev/null)
        if [ -n "${s:-}" ]; then
          log_info "Progress, $s, still running"
        fi
      fi
    done
  ) &
  hbpid=$!
 
  mode=""
  sc=0
  mc=0
 
  while IFS= read -r line; do
    printf "%s\n" "$line"
    printf "%s\n" "$line" >>"$run_log" 2>/dev/null || true
 
    case "$line" in
      "Single-Core")
        mode="Single-Core"
        sc=0
        printf "%s\n" "$label, entered Single-Core" >"$status_file" 2>/dev/null || true
        log_info "Progress, $label, entered Single-Core"
        continue
        ;;
      "Multi-Core")
        mode="Multi-Core"
        mc=0
        printf "%s\n" "$label, entered Multi-Core" >"$status_file" 2>/dev/null || true
        log_info "Progress, $label, entered Multi-Core"
        continue
        ;;
      "Benchmark Summary")
        # Fix-1: stop workload tracking at summary to avoid
        # "Single-Core Score / Integer Score / Floating Point Score" being seen as workloads.
        mode=""
        printf "%s\n" "$label, entered Benchmark Summary" >"$status_file" 2>/dev/null || true
        log_info "Progress, $label, entered Benchmark Summary"
        continue
        ;;
      "System Information"|"CPU Information"|"Memory Information")
        # Defensive: these are not workloads; stop tracking.
        mode=""
        printf "%s\n" "$label, entered $line" >"$status_file" 2>/dev/null || true
        log_info "Progress, $label, entered $line"
        continue
        ;;
    esac
 
    if [ -n "$mode" ]; then
      name=$(
        printf "%s\n" "$line" |
          awk '
            function trim(s){ sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); return s }
            {
              first=0
              for(i=1;i<=NF;i++){
                if($i ~ /^[0-9]+$/){ first=i; break }
              }
              if(first<=1) exit 1
              out=""
              for(i=1;i<first;i++){
                out = (out=="" ? $i : out " " $i)
              }
              out=trim(out)
              # Extra safety (even though we clear mode at Benchmark Summary)
              if (out=="Single-Core Score" || out=="Multi-Core Score" ||
                  out=="Integer Score" || out=="Floating Point Score") exit 1
              print out
            }
          ' 2>/dev/null
      )
 
      if [ -n "${name:-}" ]; then
        if [ "$mode" = "Single-Core" ]; then
          sc=$((sc + 1))
          printf "%s\n" "$label, Single-Core, $sc, $name" >"$status_file" 2>/dev/null || true
          log_info "Progress, $label, Single-Core, $sc, $name"
        else
          mc=$((mc + 1))
          printf "%s\n" "$label, Multi-Core, $mc, $name" >"$status_file" 2>/dev/null || true
          log_info "Progress, $label, Multi-Core, $mc, $name"
        fi
      fi
    fi
  done <"$fifo"
 
  wait "$pid"
  rc=$?
 
  kill "$hbpid" 2>/dev/null || true
  wait "$hbpid" 2>/dev/null || true
 
  rm -rf "$tmpdir" 2>/dev/null || true
 
  if [ "$rc" -eq 0 ]; then
    log_info "Progress, $label, completed, rc, 0"
  else
    log_warn "Progress, $label, completed, rc, $rc"
  fi
 
  return "$rc"
}

# -----------------------------------------------------------------------------
# Parsers, summary + workloads
# -----------------------------------------------------------------------------
# perf_parse_geekbench_summary_scores LOGFILE
# Prints: single_total single_int single_fp multi_total multi_int multi_fp
# Prints: st|si|sf|mt|mi|mf
perf_parse_geekbench_summary_scores() {
  logfile=$1
  [ -n "$logfile" ] || return 1
  [ -f "$logfile" ] || return 1
 
  awk '
    function clean(line) {
      gsub(/\r/, "", line)
      # strip common ANSI CSI sequences (best effort)
      gsub(/\033\[[0-9;]*[A-Za-z]/, "", line)
      return line
    }
    function last_int(line, n,a,i,t) {
      n=split(line, a, /[[:space:]]+/)
      for (i=n; i>=1; i--) {
        t=a[i]
        gsub(/\033\[[0-9;]*[A-Za-z]/, "", t)
        if (t ~ /^[0-9]+$/) return t
      }
      return ""
    }
 
    BEGIN{
      in_summary=0
      cur=""
      st=""; si=""; sf=""
      mt=""; mi=""; mf=""
    }
 
    { $0 = clean($0) }
 
    # Start summary (allow indentation)
    /^[[:space:]]*Benchmark Summary[[:space:]]*$/ { in_summary=1; cur=""; next }
 
    in_summary==1 {
      # If a new big header begins, stop
      if ($0 ~ /^[[:space:]]*System Information[[:space:]]*$/) { in_summary=0; next }
      if ($0 ~ /^[[:space:]]*CPU Information[[:space:]]*$/) { in_summary=0; next }
      if ($0 ~ /^[[:space:]]*Memory Information[[:space:]]*$/) { in_summary=0; next }
 
      if (index($0, "Single-Core Score") > 0) {
        v = last_int($0)
        if (v != "") { st=v; cur="single" }
        next
      }
      if (index($0, "Multi-Core Score") > 0) {
        v = last_int($0)
        if (v != "") { mt=v; cur="multi" }
        next
      }
 
      if (index($0, "Integer Score") > 0) {
        v = last_int($0)
        if (v != "") {
          if (cur=="single" && si=="") si=v
          else if (cur=="multi" && mi=="") mi=v
        }
        next
      }
      if (index($0, "Floating Point Score") > 0) {
        v = last_int($0)
        if (v != "") {
          if (cur=="single" && sf=="") sf=v
          else if (cur=="multi" && mf=="") mf=v
        }
        next
      }
      next
    }
 
    END{
      if (st!="" || mt!="") {
        printf "%s|%s|%s|%s|%s|%s\n", st, si, sf, mt, mi, mf
      }
    }
  ' "$logfile" 2>/dev/null
}

# perf_append_geekbench_workloads_csv LOGFILE TIMESTAMP TESTNAME ITER CSVFILE
# Appends rows:
# timestamp,test,iter,core_mode,workload,score,throughput
perf_append_geekbench_workloads_csv() {
  logfile=$1
  ts=$2
  testname=$3
  iter=$4
  csvfile=$5

  [ -n "$logfile" ] || return 1
  [ -n "$ts" ] || return 1
  [ -n "$testname" ] || return 1
  [ -n "$iter" ] || return 1
  [ -n "$csvfile" ] || return 1

  awk -v ts="$ts" -v test="$testname" -v iter="$iter" '
    function trim(s){ sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); return s }
    BEGIN{ mode=""; }

    /^[[:space:]]*Benchmark Summary/ { exit }

    /^[[:space:]]*Single-Core[[:space:]]*$/ { mode="Single-Core"; next }
    /^[[:space:]]*Multi-Core[[:space:]]*$/ { mode="Multi-Core"; next }

    mode!="" {
      score=""; name=""; thr=""; first=0

      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+$/) { first=i; score=$i; break }
      }
      if (first==0) next

      for (i=1;i<first;i++){
        name = (name=="" ? $i : name " " $i)
      }
      name=trim(name)

      # Skip summary-style score names if they ever appear in section output
      if (name=="Single-Core Score" || name=="Multi-Core Score" ||
          name=="Integer Score" || name=="Floating Point Score") {
        next
      }

      for (i=first+1;i<=NF;i++){
        thr = (thr=="" ? $i : thr " " $i)
      }
      thr=trim(thr)

      gsub(/"/, "\"\"", name)
      gsub(/"/, "\"\"", thr)

      printf "%s,%s,%s,%s,\"%s\",%s,\"%s\"\n", ts, test, iter, mode, name, score, thr
    }
  ' "$logfile" >>"$csvfile" 2>/dev/null || true
}


# -----------------------------------------------------------------------------
# Geekbench “readable” CSV init helpers (2 files)
# -----------------------------------------------------------------------------
perf_geekbench_summary_csv_init() {
  csvfile=$1
  [ -n "$csvfile" ] || return 0
  if [ ! -f "$csvfile" ] || [ ! -s "$csvfile" ]; then
    printf '%s\n' "timestamp,test,iteration,single_total,single_integer,single_float,multi_total,multi_integer,multi_float" >"$csvfile" 2>/dev/null || true
  fi
  return 0
}

# perf_geekbench_workloads_csv_init FILE
perf_geekbench_workloads_csv_init() {
  csvfile=$1
  [ -n "$csvfile" ] || return 0
  if [ ! -f "$csvfile" ] || [ ! -s "$csvfile" ]; then
    printf '%s\n' "timestamp,test,iteration,core_mode,workload,score,throughput" >"$csvfile" 2>/dev/null || true
  fi
  return 0
}


perf_geekbench_write_iter_summary_txt() {
  st=$1; si=$2; sf=$3
  mt=$4; mi=$5; mf=$6
  outfile=$7
 
  [ -n "$outfile" ] || return 1
 
  : >"$outfile" 2>/dev/null || true
 
  if [ -n "${st:-}" ]; then
    echo "Benchmark Summary" >>"$outfile"
    echo "  Single-Core Score: ${st}" >>"$outfile"
    [ -n "${si:-}" ] && echo "    Integer Score: ${si}" >>"$outfile"
    [ -n "${sf:-}" ] && echo "    Floating Point Score: ${sf}" >>"$outfile"
    echo "" >>"$outfile"
  fi
 
  if [ -n "${mt:-}" ]; then
    echo "Benchmark Summary" >>"$outfile"
    echo "  Multi-Core Score: ${mt}" >>"$outfile"
    [ -n "${mi:-}" ] && echo "    Integer Score: ${mi}" >>"$outfile"
    [ -n "${mf:-}" ] && echo "    Floating Point Score: ${mf}" >>"$outfile"
    echo "" >>"$outfile"
  fi
 
  if [ -z "${st:-}" ] && [ -z "${mt:-}" ]; then
    echo "Benchmark Summary present but totals could not be parsed." >>"$outfile"
  fi
 
  return 0
}

# perf_geekbench_write_iter_subscores_txt LOGFILE OUTFILE
# Writes a readable list:
# Single-Core workloads:
# - Foo: 123
# Multi-Core workloads:
# - Bar: 456
perf_geekbench_write_iter_subscores_txt() {
  logfile=$1
  outfile=$2

  [ -n "$logfile" ] || return 1
  [ -n "$outfile" ] || return 1
  [ -f "$logfile" ] || return 1

  awk '
    function trim(s){ sub(/^[ \t]+/,"",s); sub(/[ \t]+$/,"",s); return s }
    BEGIN{ mode=""; printed_sc=0; printed_mc=0 }

    /^[[:space:]]*Benchmark Summary/ { exit }

    /^[[:space:]]*Single-Core[[:space:]]*$/ {
      mode="Single-Core"
      if (!printed_sc) { print "Single-Core workloads:"; printed_sc=1 }
      next
    }
    /^[[:space:]]*Multi-Core[[:space:]]*$/ {
      mode="Multi-Core"
      if (!printed_mc) { print ""; print "Multi-Core workloads:"; printed_mc=1 }
      next
    }

    mode!="" {
      score=""; name=""; first=0

      for (i=1;i<=NF;i++){
        if ($i ~ /^[0-9]+$/) { first=i; score=$i; break }
      }
      if (first==0) next

      for (i=1;i<first;i++){
        name = (name=="" ? $i : name " " $i)
      }
      name=trim(name)
      if (name=="") next

      # Skip summary score lines (defensive)
      if (name=="Single-Core Score" || name=="Multi-Core Score" ||
          name=="Integer Score" || name=="Floating Point Score") {
        next
      }

      print " - " name ": " score
    }
  ' "$logfile" >"$outfile" 2>/dev/null || true
}

# perf_geekbench_scores_to_vars SCORELINE
# Input: "st|si|sf|mt|mi|mf"
# Output: prints 6 lines "st=..", etc (for eval)
perf_geekbench_scores_to_vars() {
  s=$1
  [ -n "$s" ] || return 1
 
  # Split without relying on bash arrays
  st=$(printf '%s' "$s" | awk -F'|' '{print $1}')
  si=$(printf '%s' "$s" | awk -F'|' '{print $2}')
  sf=$(printf '%s' "$s" | awk -F'|' '{print $3}')
  mt=$(printf '%s' "$s" | awk -F'|' '{print $4}')
  mi=$(printf '%s' "$s" | awk -F'|' '{print $5}')
  mf=$(printf '%s' "$s" | awk -F'|' '{print $6}')
 
  # Quote values safely for eval. Values are numeric/empty, but keep it robust.
  printf "st='%s'\n" "$(printf '%s' "$st" | sed "s/'/'\\\\''/g")"
  printf "si='%s'\n" "$(printf '%s' "$si" | sed "s/'/'\\\\''/g")"
  printf "sf='%s'\n" "$(printf '%s' "$sf" | sed "s/'/'\\\\''/g")"
  printf "mt='%s'\n" "$(printf '%s' "$mt" | sed "s/'/'\\\\''/g")"
  printf "mi='%s'\n" "$(printf '%s' "$mi" | sed "s/'/'\\\\''/g")"
  printf "mf='%s'\n" "$(printf '%s' "$mf" | sed "s/'/'\\\\''/g")"
}

# perf_geekbench_has_benchmark_summary LOGFILE
# Returns 0 if "Benchmark Summary" header appears (allow indentation)
perf_geekbench_has_benchmark_summary() {
  f=$1
  [ -n "$f" ] || return 1
  [ -f "$f" ] || return 1
  grep -q '[[:space:]]*Benchmark Summary[[:space:]]*$' "$f" 2>/dev/null
}

# perf_geekbench_log_subscores_file FILE
# Prints file lines using log_info (if available), otherwise echo.
perf_geekbench_log_subscores_file() {
  f=$1
  [ -n "$f" ] || return 1
  [ -s "$f" ] || return 1

  if command -v log_info >/dev/null 2>&1; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log_info "$line"
    done <"$f"
  else
    cat "$f"
  fi
  return 0
}

# perf_geekbench_log_summary_scores ST SI SF MT MI MF
# Logs a "Benchmark Summary (this run)" block (single-only or multi-only)
perf_geekbench_log_summary_scores() {
  st=$1; si=$2; sf=$3
  mt=$4; mi=$5; mf=$6

  if command -v log_info >/dev/null 2>&1; then
    log_info "Geekbench summary (this run):"
    if [ -n "${st:-}" ] && perf_is_number_safe "$st"; then
      log_info " Single-Core Score : $st"
      if [ -n "${si:-}" ] && perf_is_number_safe "$si"; then log_info " Integer Score : $si"; fi
      if [ -n "${sf:-}" ] && perf_is_number_safe "$sf"; then log_info " FP Score : $sf"; fi
    fi
    if [ -n "${mt:-}" ] && perf_is_number_safe "$mt"; then
      log_info " Multi-Core Score : $mt"
      if [ -n "${mi:-}" ] && perf_is_number_safe "$mi"; then log_info " Integer Score : $mi"; fi
      if [ -n "${mf:-}" ] && perf_is_number_safe "$mf"; then log_info " FP Score : $mf"; fi
    fi
  else
    echo "Geekbench summary (this run):"
    [ -n "${st:-}" ] && echo " Single-Core Score : $st"
    [ -n "${si:-}" ] && echo " Integer Score : $si"
    [ -n "${sf:-}" ] && echo " FP Score : $sf"
    [ -n "${mt:-}" ] && echo " Multi-Core Score : $mt"
    [ -n "${mi:-}" ] && echo " Integer Score : $mi"
    [ -n "${mf:-}" ] && echo " FP Score : $mf"
  fi
  return 0
}
# -----------------------------------------------------------------------------
# Geekbench bin + unlock helpers
# -----------------------------------------------------------------------------
perf_geekbench_pick_bin() {
  # Optional override: can be a directory or a file or a command name
  # Backward compatible: if not given, uses $GEEKBENCH_BIN then PATH.
  spec=$1
 
  if [ -z "${spec:-}" ]; then
    spec=${GEEKBENCH_BIN:-}
  fi
 
  # If user provided a directory, pick executable inside it and fix +x
  if [ -n "${spec:-}" ] && [ -d "$spec" ]; then
    # try common names inside bundle
    for cand in "$spec/geekbench_aarch64" "$spec/geekbench" "$spec/geekbench6_aarch64" "$spec/geekbench6"; do
      if [ -f "$cand" ]; then
        if [ ! -x "$cand" ]; then
          chmod +x "$cand" 2>/dev/null || true
        fi
        # Also fix common wrapper scripts if present (best effort)
        for w in "$spec/run.sh" "$spec/Geekbench" "$spec/geekbench.sh"; do
          if [ -f "$w" ] && [ ! -x "$w" ]; then
            chmod +x "$w" 2>/dev/null || true
          fi
        done
        if [ -x "$cand" ]; then
          echo "$cand"
          return 0
        fi
      fi
    done
    echo ""
    return 1
  fi
 
  # If user provided a file path, chmod +x if needed
  if [ -n "${spec:-}" ] && [ -f "$spec" ]; then
    if [ ! -x "$spec" ]; then
      chmod +x "$spec" 2>/dev/null || true
    fi
    if [ -x "$spec" ]; then
      echo "$spec"
      return 0
    fi
    echo ""
    return 1
  fi
 
  # If user provided a command name present in PATH
  if [ -n "${spec:-}" ] && command -v "$spec" >/dev/null 2>&1; then
    p=$(command -v "$spec" 2>/dev/null)
    # best effort chmod if it is a file and not exec (rare)
    if [ -n "${p:-}" ] && [ -f "$p" ] && [ ! -x "$p" ]; then
      chmod +x "$p" 2>/dev/null || true
    fi
    if [ -n "${p:-}" ] && [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  fi
 
  # Default PATH lookup
  if command -v geekbench_aarch64 >/dev/null 2>&1; then
    p=$(command -v geekbench_aarch64 2>/dev/null)
    if [ -n "${p:-}" ] && [ -f "$p" ] && [ ! -x "$p" ]; then
      chmod +x "$p" 2>/dev/null || true
    fi
    if [ -n "${p:-}" ] && [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  fi
 
  if command -v geekbench >/dev/null 2>&1; then
    p=$(command -v geekbench 2>/dev/null)
    if [ -n "${p:-}" ] && [ -f "$p" ] && [ ! -x "$p" ]; then
      chmod +x "$p" 2>/dev/null || true
    fi
    if [ -n "${p:-}" ] && [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  fi
 
  echo ""
  return 1
}

# -----------------------------------------------------------------------------
# Geekbench bin resolver + chmod fix (reusable)
# -----------------------------------------------------------------------------
perf_geekbench_fix_exec_perms_dir() {
  d=$1
  [ -n "$d" ] || return 1
  [ -d "$d" ] || return 1
 
  # Best effort: known names in Geekbench bundles
  for f in \
    "$d/geekbench_aarch64" \
    "$d/geekbench" \
    "$d/Geekbench"* \
    "$d/geekbench"*; do
    [ -f "$f" ] || continue
    if [ ! -x "$f" ]; then
      chmod +x "$f" 2>/dev/null || true
    fi
  done
  return 0
}
 
# perf_geekbench_resolve_bin_and_fix_perms REQUESTED
# - REQUESTED can be: empty, command, file path, or directory path
# - Prints resolved executable path to stdout
perf_geekbench_resolve_bin_and_fix_perms() {
  req=$1
 
  # empty -> try PATH candidates
  if [ -z "${req:-}" ]; then
    if command -v geekbench_aarch64 >/dev/null 2>&1; then
      command -v geekbench_aarch64 2>/dev/null
      return 0
    fi
    if command -v geekbench >/dev/null 2>&1; then
      command -v geekbench 2>/dev/null
      return 0
    fi
    return 1
  fi
 
  # directory provided
  if [ -d "$req" ]; then
    perf_geekbench_fix_exec_perms_dir "$req" 2>/dev/null || true
 
    if [ -f "$req/geekbench_aarch64" ]; then
      [ -x "$req/geekbench_aarch64" ] || chmod +x "$req/geekbench_aarch64" 2>/dev/null || true
      echo "$req/geekbench_aarch64"
      return 0
    fi
    if [ -f "$req/geekbench" ]; then
      [ -x "$req/geekbench" ] || chmod +x "$req/geekbench" 2>/dev/null || true
      echo "$req/geekbench"
      return 0
    fi
 
    # last resort: pick first file matching geekbench*
    for f in "$req"/geekbench* "$req"/Geekbench*; do
      [ -f "$f" ] || continue
      [ -x "$f" ] || chmod +x "$f" 2>/dev/null || true
      echo "$f"
      return 0
    done
    return 1
  fi
 
  # file provided
  if [ -f "$req" ]; then
    [ -x "$req" ] || chmod +x "$req" 2>/dev/null || true
    echo "$req"
    return 0
  fi
 
  # command provided
  if command -v "$req" >/dev/null 2>&1; then
    p=$(command -v "$req" 2>/dev/null)
    [ -n "$p" ] || return 1
    echo "$p"
    return 0
  fi
 
  return 1
}

perf_geekbench_unlock_if_requested() {
  bin=$1
  email=$2
  key=$3
  logf=$4

  [ -n "$bin" ] || return 1
  [ -n "$email" ] || return 0
  [ -n "$key" ] || return 0
  [ -n "$logf" ] || logf="./geekbench_unlock.log"

  : >"$logf" 2>/dev/null || true
  if command -v log_info >/dev/null 2>&1; then
    log_info "Geekbench, unlock requested, log, $logf"
  fi

  perf_run_cmd_tee_safe "$logf" -- "$bin" --unlock "$email" "$key"
  rc=$?

  if [ "$rc" -eq 0 ]; then
    if command -v log_info >/dev/null 2>&1; then
      log_info "Geekbench, unlock done, rc, 0"
    fi
    return 0
  fi

  if grep -qi "already" "$logf" 2>/dev/null; then
    if command -v log_info >/dev/null 2>&1; then
      log_info "Geekbench, already unlocked, continuing"
    fi
    return 0
  fi

  if command -v log_warn >/dev/null 2>&1; then
    log_warn "Geekbench, unlock failed, rc, $rc, continuing"
  fi
  return 1
}

# -----------------------------------------------------------------------------
# Runner: run Geekbench N times and dump 2 readable CSVs (summary + workloads)
# Uses live progress streaming via perf_run_cmd_with_progress
# -----------------------------------------------------------------------------

# perf_geekbench_run_and_dump_csv BIN OUTDIR TESTNAME ITERS SUMMARY_CSV WORKLOADS_CSV HEARTBEAT_SECS -- GEEKBENCH_ARGS...
perf_geekbench_run_and_dump_csv() {
  bin=$1
  outdir=$2
  testname=$3
  iters=$4
  summary_csv=$5
  workloads_csv=$6
  heartbeat_secs=$7
  shift 7

  if [ "${1:-}" = "--" ]; then
    shift
  fi

  [ -n "$bin" ] || return 1
  [ -n "$outdir" ] || outdir="."
  [ -n "$testname" ] || testname="geekbench"
  case "${iters:-}" in ""|*[!0-9]*) iters=1 ;; esac
  [ "$iters" -lt 1 ] && iters=1

  mkdir -p "$outdir" 2>/dev/null || true
  perf_geekbench_summary_csv_init "$summary_csv"
  perf_geekbench_workloads_csv_init "$workloads_csv"

  vst="$outdir/${testname}_sum_single_total.values"
  vsi="$outdir/${testname}_sum_single_integer.values"
  vsf="$outdir/${testname}_sum_single_fp.values"
  vmt="$outdir/${testname}_sum_multi_total.values"
  vmi="$outdir/${testname}_sum_multi_integer.values"
  vmf="$outdir/${testname}_sum_multi_fp.values"
  : >"$vst" 2>/dev/null || true
  : >"$vsi" 2>/dev/null || true
  : >"$vsf" 2>/dev/null || true
  : >"$vmt" 2>/dev/null || true
  : >"$vmi" 2>/dev/null || true
  : >"$vmf" 2>/dev/null || true

  i=1
  while [ "$i" -le "$iters" ]; do
    ts=$(perf_nowstamp_safe)
    run_log="$outdir/${testname}_iter${i}.log"
    label="$testname, iter, $i, of, $iters"

    if command -v log_info >/dev/null 2>&1; then
      log_info "Geekbench, iteration, $i, of, $iters"
    fi

    perf_run_cmd_with_progress "$outdir" "$run_log" "$heartbeat_secs" "$label" -- "$bin" "$@"
    rc=$?

    if [ "$rc" -ne 0 ] && command -v log_warn >/dev/null 2>&1; then
      log_warn "Geekbench, iteration, $i, rc, $rc, continuing, parse"
    fi

    if grep -q '^Benchmark Summary' "$run_log" 2>/dev/null; then
      scores=$(perf_parse_geekbench_summary_scores "$run_log")
      st=$(printf '%s\n' "$scores" | awk '{print $1}')
      si=$(printf '%s\n' "$scores" | awk '{print $2}')
      sf=$(printf '%s\n' "$scores" | awk '{print $3}')
      mt=$(printf '%s\n' "$scores" | awk '{print $4}')
      mi=$(printf '%s\n' "$scores" | awk '{print $5}')
      mf=$(printf '%s\n' "$scores" | awk '{print $6}')

      echo "$ts,$testname,$i,$st,$si,$sf,$mt,$mi,$mf" >>"$summary_csv" 2>/dev/null || true
      perf_append_geekbench_workloads_csv "$run_log" "$ts" "$testname" "$i" "$workloads_csv"

      # POSIX-safe, ShellCheck-safe (no A&&B||true)
      if perf_is_number_safe "$st"; then
        printf '%s\n' "$st" >>"$vst" 2>/dev/null || true
      fi
      if perf_is_number_safe "$si"; then
        printf '%s\n' "$si" >>"$vsi" 2>/dev/null || true
      fi
      if perf_is_number_safe "$sf"; then
        printf '%s\n' "$sf" >>"$vsf" 2>/dev/null || true
      fi
      if perf_is_number_safe "$mt"; then
        printf '%s\n' "$mt" >>"$vmt" 2>/dev/null || true
      fi
      if perf_is_number_safe "$mi"; then
        printf '%s\n' "$mi" >>"$vmi" 2>/dev/null || true
      fi
      if perf_is_number_safe "$mf"; then
        printf '%s\n' "$mf" >>"$vmf" 2>/dev/null || true
      fi
    else
      if command -v log_info >/dev/null 2>&1; then
        log_info "Geekbench, no benchmark summary for iter, $i, mode like sysinfo or list is ok"
      fi
    fi

    i=$((i + 1))
  done

  ast=$(perf_avg_file_safe "$vst")
  asi=$(perf_avg_file_safe "$vsi")
  asf=$(perf_avg_file_safe "$vsf")
  amt=$(perf_avg_file_safe "$vmt")
  ami=$(perf_avg_file_safe "$vmi")
  amf=$(perf_avg_file_safe "$vmf")

  if [ -n "$ast" ] || [ -n "$amt" ]; then
    ts=$(perf_nowstamp_safe)
    echo "$ts,$testname,avg,$ast,$asi,$asf,$amt,$ami,$amf" >>"$summary_csv" 2>/dev/null || true
  fi

  if command -v log_info >/dev/null 2>&1; then
    log_info "Geekbench, csv, summary, $summary_csv"
    log_info "Geekbench, csv, workloads, $workloads_csv"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# ALL-metrics extraction (long-format CSV)
# -----------------------------------------------------------------------------

perf_geekbench_sanitize_key() {
  printf '%s' "$1" | tr ' ' '_' | tr -cd 'A-Za-z0-9._-'
}

# perf_geekbench_extract_metrics_from_text FILE
# Emits TSV: metric<TAB>value<TAB>unit<TAB>kind
perf_geekbench_extract_metrics_from_text() {
  file=$1
  [ -f "$file" ] || return 1

  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function join_name(a, start, end, s,i) {
      s=""
      for (i=start; i<=end; i++) {
        if (s=="") s=a[i]; else s=s" "a[i]
      }
      return s
    }
    function emit(metric, value, unit, kind) {
      if (unit=="") unit="NA"
      if (kind=="") kind="NA"
      printf "%s\t%s\t%s\t%s\n", metric, value, unit, kind
    }

    BEGIN { section=""; sum_mode="" }

    /^Single-Core[[:space:]]*$/ { section="single"; next }
    /^Multi-Core[[:space:]]*$/ { section="multi"; next }
    /^Benchmark Summary[[:space:]]*$/ { section="summary"; sum_mode=""; next }

    section=="summary" {
      line=$0
      if (match(line, /Single-Core Score[[:space:]]+[0-9]+/)) {
        sum_mode="single"
        v=line; sub(/.*Single-Core Score[[:space:]]+/, "", v); v=trim(v)
        emit("geekbench.summary.single.total_score", v, "score", "summary")
        next
      }
      if (match(line, /Multi-Core Score[[:space:]]+[0-9]+/)) {
        sum_mode="multi"
        v=line; sub(/.*Multi-Core Score[[:space:]]+/, "", v); v=trim(v)
        emit("geekbench.summary.multi.total_score", v, "score", "summary")
        next
      }
      if (sum_mode!="") {
        if (match(line, /Integer Score[[:space:]]+[0-9]+/)) {
          v=line; sub(/.*Integer Score[[:space:]]+/, "", v); v=trim(v)
          emit("geekbench.summary."sum_mode".integer_score", v, "score", "summary")
          next
        }
        if (match(line, /Floating Point Score[[:space:]]+[0-9]+/)) {
          v=line; sub(/.*Floating Point Score[[:space:]]+/, "", v); v=trim(v)
          emit("geekbench.summary."sum_mode".floating_point_score", v, "score", "summary")
          next
        }
      }
      next
    }

    (section=="single" || section=="multi") {
      line=trim($0)
      if (line=="") next
      if (line ~ /^Geekbench /) next
      if (line ~ /^System Information/ || line ~ /^CPU Information/ || line ~ /^Memory Information/) next
      if (line ~ /^Operating System/ || line ~ /^Kernel/ || line ~ /^Model/ || line ~ /^Motherboard/) next
      if (line ~ /^Name/ || line ~ /^Topology/ || line ~ /^Identifier/ || line ~ /^Base Frequency/) next
      if (line ~ /^Size/) next
      if (line ~ /^Benchmark Summary/) next

      n=split(line, a, /[[:space:]]+/)
      if (n < 4) next

      unit=a[n]
      thr=a[n-1]
      score=""
      score_i=0

      for (i=n-2; i>=1; i--) {
        if (a[i] ~ /^[0-9]+$/) { score=a[i]; score_i=i; break }
      }
      if (score=="") next

      name=join_name(a, 1, score_i-1)
      name=trim(name)
      if (name=="") next

      emit("geekbench."section".workload."name".score", score, "score", "workload")

      if (thr ~ /^[0-9]+(\.[0-9]+)?$/) {
        emit("geekbench."section".workload."name".throughput", thr, unit, "throughput")
      } else {
        emit("geekbench."section".workload."name".throughput", "", unit, "throughput")
      }
      next
    }
  ' "$file"
}

# Long CSV append: timestamp,test,metric,iteration,value,extra
perf_geekbench_csv_append() {
  csv=$1
  test=$2
  metric=$3
  iter=$4
  value=$5
  extra=$6

  [ -n "$csv" ] || return 0

  dir=$(dirname "$csv")
  mkdir -p "$dir" 2>/dev/null || true

  if [ ! -f "$csv" ] || [ ! -s "$csv" ]; then
    echo "timestamp,test,metric,iteration,value,extra" >"$csv"
  fi

  ts=$(perf_nowstamp_safe)

  mq=$(perf_csv_escape "$metric")
  eq=$(perf_csv_escape "${extra:-}")

  echo "$ts,$test,\"$mq\",$iter,$value,\"$eq\"" >>"$csv" 2>/dev/null || true
}

perf_geekbench_metric_seen_add() {
  listf=$1
  metric=$2
  [ -n "$listf" ] || return 0
  [ -n "$metric" ] || return 0
  if [ ! -f "$listf" ] || ! grep -qxF "$metric" "$listf" 2>/dev/null; then
    echo "$metric" >>"$listf" 2>/dev/null || true
  fi
}

perf_geekbench_values_file_for_metric() {
  outdir=$1
  metric=$2
  safe=$(perf_geekbench_sanitize_key "$metric")
  printf '%s/%s.values' "$outdir" "$safe"
}

perf_geekbench_append_if_number() {
  file=$1
  value=$2
  [ -n "$file" ] || return 0
  [ -n "$value" ] || return 0
  if perf_is_number_safe "$value"; then
    printf '%s\n' "$value" >>"$file" 2>/dev/null || true
  fi
}

# perf_geekbench_run_n_dump_all_metrics BIN OUTDIR TESTNAME ITERS LONGCSV EXTRA HEARTBEAT_SECS -- GEEKBENCH_ARGS...
# Prints: single_total_avg=... multi_total_avg=...
perf_geekbench_run_n_dump_all_metrics() {
  bin=$1
  outdir=$2
  testname=$3
  iters=$4
  csv=$5
  extra=$6
  heartbeat_secs=$7
  shift 7

  if [ "${1:-}" = "--" ]; then
    shift
  fi

  [ -n "$bin" ] || return 1
  [ -n "$outdir" ] || outdir="."
  [ -n "$testname" ] || testname="geekbench"
  case "${iters:-}" in ""|*[!0-9]*) iters=1 ;; esac
  [ "$iters" -lt 1 ] && iters=1

  mkdir -p "$outdir" 2>/dev/null || true

  metrics_list="$outdir/${testname}_metrics.list"
  : >"$metrics_list" 2>/dev/null || true

  single_vals="$outdir/${testname}_single_total.values"
  multi_vals="$outdir/${testname}_multi_total.values"
  : >"$single_vals" 2>/dev/null || true
  : >"$multi_vals" 2>/dev/null || true

  i=1
  while [ "$i" -le "$iters" ]; do
    run_log="$outdir/${testname}_iter${i}.log"
    txt_out="$outdir/${testname}_iter${i}.txt"
    met_out="$outdir/${testname}_iter${i}.metrics.tsv"
    label="$testname, metrics, iter, $i, of, $iters"

    if command -v log_info >/dev/null 2>&1; then
      log_info "Geekbench, iteration, $i, of, $iters, export-text, $txt_out"
    fi

    perf_run_cmd_with_progress "$outdir" "$run_log" "$heartbeat_secs" "$label" -- \
      "$bin" "$@" --export-text "$txt_out"
    rc=$?

    if [ "$rc" -ne 0 ] && command -v log_warn >/dev/null 2>&1; then
      log_warn "Geekbench, iter, $i, rc, $rc, continuing"
    fi

    src="$txt_out"
    if [ ! -f "$src" ]; then
      src="$run_log"
    fi

    : >"$met_out" 2>/dev/null || true
    perf_geekbench_extract_metrics_from_text "$src" >"$met_out" 2>/dev/null || true

    if [ ! -s "$met_out" ]; then
      if command -v log_warn >/dev/null 2>&1; then
        log_warn "Geekbench, iter, $i, no metrics extracted"
      fi
      i=$((i + 1))
      continue
    fi

    while IFS="$(printf '\t')" read -r metric value unit kind; do
      [ -n "$metric" ] || continue

      perf_geekbench_metric_seen_add "$metrics_list" "$metric"
      ex="$extra unit=${unit:-NA} kind=${kind:-NA}"
      perf_geekbench_csv_append "$csv" "$testname" "$metric" "$i" "${value:-}" "$ex"

      vf=$(perf_geekbench_values_file_for_metric "$outdir" "$metric")
      perf_geekbench_append_if_number "$vf" "$value"

      if [ "$metric" = "geekbench.summary.single.total_score" ]; then
        perf_geekbench_append_if_number "$single_vals" "$value"
      fi
      if [ "$metric" = "geekbench.summary.multi.total_score" ]; then
        perf_geekbench_append_if_number "$multi_vals" "$value"
      fi
    done <"$met_out"

    i=$((i + 1))
  done

  if [ -s "$metrics_list" ]; then
    while IFS= read -r metric; do
      [ -n "$metric" ] || continue
      vf=$(perf_geekbench_values_file_for_metric "$outdir" "$metric")
      avg=$(perf_avg_file_safe "$vf")
      if [ -n "$avg" ]; then
        perf_geekbench_csv_append "$csv" "$testname" "$metric" "avg" "$avg" "$extra kind=avg"
      fi
    done <"$metrics_list"
  fi

  single_total_avg=$(perf_avg_file_safe "$single_vals")
  multi_total_avg=$(perf_avg_file_safe "$multi_vals")

  printf "single_total_avg=%s multi_total_avg=%s\n" "${single_total_avg:-}" "${multi_total_avg:-}"
  return 0
}

# ---------------------------------------------------------------------------
# Boot KPI goal/gating helpers
# ---------------------------------------------------------------------------

perf_goal_file_get() {
    goal_file=$1
    metric=$2

    [ -n "$goal_file" ] || {
        echo ""
        return 0
    }

    [ -f "$goal_file" ] || {
        echo ""
        return 0
    }

    perf_baseline_get "$metric" "$goal_file"
}

perf_goal_inline_get() {
    goal_spec=$1
    metric=$2

    [ -n "$goal_spec" ] || {
        echo ""
        return 0
    }

    # Accept either:
    # --goal 35
    # --goal boot_total_effective_sec=35
    # --goal boot_total_effective_sec:35
    case "$goal_spec" in
        *=*|*:*)
            printf '%s\n' "$goal_spec" | tr ',' ' ' | tr ';' ' ' | awk -v k="$metric" '
              {
                for (i = 1; i <= NF; i++) {
                  token = $i
                  split(token, a, /[=:]/)
                  if (a[1] == k && a[2] != "") {
                    print a[2]
                    exit
                  }
                }
              }'
            ;;
        *)
            # Plain numeric goal applies to selected/default metric.
            printf '%s\n' "$goal_spec"
            ;;
    esac
}

perf_goal_resolve() {
    metric=$1
    goal_spec=$2
    goal_file=$3

    goal=""

    goal="$(perf_goal_inline_get "$goal_spec" "$metric")"
    if [ -z "$goal" ]; then
        goal="$(perf_goal_file_get "$goal_file" "$metric")"
    fi

    printf '%s\n' "$goal"
}

perf_goal_check_max_sec() {
    metric=$1
    current=$2
    goal=$3
    report_file=$4

    [ -n "$report_file" ] || report_file="/dev/null"

    {
        echo "metric=$metric"
        echo "current_sec=${current:-unknown}"
        echo "goal_sec=${goal:-unknown}"
        echo "direction=lower_or_equal"
    } >"$report_file" 2>/dev/null || true

    if ! perf_is_number "$goal"; then
        log_fail "Goal gating requested, but invalid/missing goal for $metric: ${goal:-<empty>}"
        echo "result=FAIL" >>"$report_file" 2>/dev/null || true
        echo "reason=invalid_or_missing_goal" >>"$report_file" 2>/dev/null || true
        return 1
    fi

    if ! perf_is_number "$current"; then
        log_fail "Goal gating requested, but current KPI is not numeric for $metric: ${current:-unknown}"
        echo "result=FAIL" >>"$report_file" 2>/dev/null || true
        echo "reason=invalid_or_missing_current_value" >>"$report_file" 2>/dev/null || true
        return 1
    fi

    pass="$(awk -v cur="$current" -v goal="$goal" 'BEGIN { if (cur <= goal) print 1; else print 0 }')"
    delta="$(awk -v cur="$current" -v goal="$goal" 'BEGIN { printf("%.3f", cur - goal) }')"

    echo "delta_sec=$delta" >>"$report_file" 2>/dev/null || true

    if [ "$pass" = "1" ]; then
        log_pass "Goal check PASS: $metric current=${current}s goal<=${goal}s"
        echo "result=PASS" >>"$report_file" 2>/dev/null || true
        return 0
    fi

    log_fail "Goal check FAIL: $metric current=${current}s goal<=${goal}s delta=${delta}s"
    echo "result=FAIL" >>"$report_file" 2>/dev/null || true
    return 1
}

perf_normalize_key() {
    printf '%s\n' "$1" |
        tr '[:upper:]' '[:lower:]' |
        sed 's/[^a-z0-9]/ /g; s/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'
}

perf_platform_probe_string() {
    platform_override="${1:-}"

    if [ -n "$platform_override" ]; then
        printf '%s\n' "$platform_override"
        return 0
    fi

    {
        cat /proc/device-tree/model 2>/dev/null
        cat /sys/devices/soc0/machine 2>/dev/null
        cat /sys/devices/soc0/family 2>/dev/null
        cat /sys/devices/soc0/soc_id 2>/dev/null
        uname -n 2>/dev/null
    } | tr '\000' '\n' | tr '\n' ' '
}

perf_alias_matches_platform() {
    alias_list="$1"
    platform_text="$2"
 
    platform_norm="$(perf_normalize_key "$platform_text")"
    [ -n "$platform_norm" ] || return 1
 
    alias_lines="$(printf '%s\n' "$alias_list" | tr ',' '\n')"
 
    while IFS= read -r alias; do
        alias_norm="$(perf_normalize_key "$alias")"
        [ -n "$alias_norm" ] || continue
 
        haystack=" $platform_norm "
        needle=" $alias_norm "
 
        case "$haystack" in
            *"$needle"*)
                return 0
                ;;
        esac
    done <<EOF
$alias_lines
EOF
 
    return 1
}

perf_goal_file_get_for_platform() {
    goal_file="$1"
    metric="$2"
    platform_override="$3"

    [ -f "$goal_file" ] || return 1

    platform_text="$(perf_platform_probe_string "$platform_override")"

    while read -r aliases file_metric goal_value tolerance_value _rest; do
        case "$aliases" in
            ""|\#*) continue ;;
        esac

        [ "$file_metric" = "$metric" ] || continue

        if perf_alias_matches_platform "$aliases" "$platform_text"; then
            printf '%s:%s:%s\n' "$goal_value" "${tolerance_value:-}" "$aliases"
            return 0
        fi
    done < "$goal_file"

    return 1
}

perf_goal_check_max_sec_with_tolerance() {
    metric="$1"
    current="$2"
    goal="$3"
    tolerance_percent="$4"
    report_file="$5"

    [ -n "$report_file" ] || report_file="/dev/null"
    [ -n "$tolerance_percent" ] || tolerance_percent=0

    {
        echo "metric=$metric"
        echo "current_sec=${current:-unknown}"
        echo "goal_sec=${goal:-unknown}"
        echo "tolerance_percent=$tolerance_percent"
        echo "direction=lower_or_equal_with_tolerance"
    } >"$report_file" 2>/dev/null || true

    if ! perf_is_number "$goal"; then
        log_fail "Goal gating requested, but invalid/missing goal for $metric: ${goal:-<empty>}"
        echo "result=FAIL" >>"$report_file" 2>/dev/null || true
        echo "reason=invalid_or_missing_goal" >>"$report_file" 2>/dev/null || true
        return 1
    fi

    if ! perf_is_number "$current"; then
        log_fail "Goal gating requested, but current KPI is not numeric for $metric: ${current:-unknown}"
        echo "result=FAIL" >>"$report_file" 2>/dev/null || true
        echo "reason=invalid_or_missing_current_value" >>"$report_file" 2>/dev/null || true
        return 1
    fi

    if ! perf_is_number "$tolerance_percent"; then
        log_fail "Invalid goal tolerance percent: $tolerance_percent"
        echo "result=FAIL" >>"$report_file" 2>/dev/null || true
        echo "reason=invalid_tolerance_percent" >>"$report_file" 2>/dev/null || true
        return 1
    fi

    allowed_max="$(awk -v goal="$goal" -v pct="$tolerance_percent" \
        'BEGIN { printf("%.3f", goal + ((goal * pct) / 100.0)) }')"

    delta="$(awk -v cur="$current" -v allowed="$allowed_max" \
        'BEGIN { printf("%.3f", cur - allowed) }')"

    pass="$(awk -v cur="$current" -v allowed="$allowed_max" \
        'BEGIN { if (cur <= allowed) print 1; else print 0 }')"

    {
        echo "allowed_max_sec=$allowed_max"
        echo "delta_from_allowed_sec=$delta"
    } >>"$report_file" 2>/dev/null || true

    if [ "$pass" = "1" ]; then
        log_pass "Goal check PASS: $metric current=${current}s goal=${goal}s tolerance=${tolerance_percent}% allowed<=${allowed_max}s"
        echo "result=PASS" >>"$report_file" 2>/dev/null || true
        return 0
    fi

    log_fail "Goal check FAIL: $metric current=${current}s goal=${goal}s tolerance=${tolerance_percent}% allowed<=${allowed_max}s delta=${delta}s"
    echo "result=FAIL" >>"$report_file" 2>/dev/null || true
    return 1
}

dump_debug_file() {
  title="$1"
  file_path="$2"
  max_lines="${3:-80}"

  [ -f "$file_path" ] || return 0

  log_info "===== ${title}: ${file_path} ====="

  awk -v max_lines="$max_lines" '
    NR <= max_lines {
      print
      next
    }
    NR == max_lines + 1 {
      print "... truncated after " max_lines " lines ..."
      exit
    }
  ' "$file_path" 2>/dev/null || true

  log_info "===== end ${title} ====="
}

# ---------------------------------------------------------------------------
# Memory map collection helpers
# ---------------------------------------------------------------------------

perf_mem_hex_bytes_to_dec() {
  hex="$1"

  [ -n "$hex" ] || {
    printf '\n'
    return 0
  }

  awk -v hex="$hex" '
    function hexval(c) {
      c = tolower(c)
      if (c >= "0" && c <= "9") return c + 0
      if (c == "a") return 10
      if (c == "b") return 11
      if (c == "c") return 12
      if (c == "d") return 13
      if (c == "e") return 14
      if (c == "f") return 15
      return 0
    }

    BEGIN {
      total = 0
      for (i = 1; i <= length(hex); i++) {
        total = (total * 16) + hexval(substr(hex, i, 1))
      }
      printf "%.0f\n", total
    }
  '
}

perf_mem_dt_u32_prop() {
  prop="$1"

  [ -r "$prop" ] || {
    printf '\n'
    return 0
  }

  hex="$(
    od -An -tx1 -N 4 -v "$prop" 2>/dev/null \
      | tr -d ' \n'
  )"

  perf_mem_hex_bytes_to_dec "$hex"
}

perf_mem_dt_cells_to_bytes() {
  file_path="$1"
  start_cell="$2"
  cell_count="$3"

  [ -r "$file_path" ] || {
    printf '\n'
    return 0
  }

  byte_skip=$((start_cell * 4))
  byte_count=$((cell_count * 4))

  hex="$(
    dd if="$file_path" bs=1 skip="$byte_skip" count="$byte_count" 2>/dev/null \
      | od -An -tx1 -v 2>/dev/null \
      | tr -d ' \n'
  )"

  perf_mem_hex_bytes_to_dec "$hex"
}

perf_mem_dt_reg_total_size_kb() {
  reg_file="$1"
  address_cells="$2"
  size_cells="$3"

  [ -r "$reg_file" ] || {
    printf '\n'
    return 0
  }

  case "$address_cells" in
    ''|*[!0-9]*) address_cells=2 ;;
  esac

  case "$size_cells" in
    ''|*[!0-9]*) size_cells=2 ;;
  esac

  tuple_cells=$((address_cells + size_cells))
  total_bytes="$(wc -c <"$reg_file" 2>/dev/null || echo 0)"
  total_cells=$((total_bytes / 4))

  if [ "$tuple_cells" -le 0 ] || [ "$total_cells" -le 0 ]; then
    printf '\n'
    return 0
  fi

  total="0"
  cell_index=0

  while [ "$cell_index" -lt "$total_cells" ]; do
    size_start=$((cell_index + address_cells))
    size_bytes="$(perf_mem_dt_cells_to_bytes "$reg_file" "$size_start" "$size_cells")"

    if [ -n "$size_bytes" ]; then
      total="$(
        awk -v a="$total" -v b="$size_bytes" '
          BEGIN { printf "%.0f\n", a + b }
        '
      )"
    fi

    cell_index=$((cell_index + tuple_cells))
  done

  awk -v bytes="$total" '
    BEGIN { printf "%.0f\n", bytes / 1024 }
  '
}

perf_mem_dt_size_prop_total_kb() {
  prop="$1"
  size_cells="$2"

  [ -r "$prop" ] || {
    printf '\n'
    return 0
  }

  case "$size_cells" in
    ''|*[!0-9]*) size_cells=2 ;;
  esac

  hex="$(
    od -An -tx1 -v "$prop" 2>/dev/null \
      | tr -d ' \n'
  )"

  [ -n "$hex" ] || {
    printf '\n'
    return 0
  }

  awk -v hex="$hex" -v size_cells="$size_cells" '
    function hexval(c) {
      c = tolower(c)
      if (c >= "0" && c <= "9") return c + 0
      if (c == "a") return 10
      if (c == "b") return 11
      if (c == "c") return 12
      if (c == "d") return 13
      if (c == "e") return 14
      if (c == "f") return 15
      return 0
    }

    function hex2dec(s, i, n, v) {
      n = 0
      for (i = 1; i <= length(s); i++) {
        v = hexval(substr(s, i, 1))
        n = (n * 16) + v
      }
      return n
    }

    BEGIN {
      chars = size_cells * 8
      if (length(hex) < chars) {
        exit
      }
      size_hex = substr(hex, 1, chars)
      size_bytes = hex2dec(size_hex)
      printf "%.0f\n", size_bytes / 1024
    }
  '
}

perf_mem_total_physical_kb_from_dt_memory() {
  base=""

  if [ -d /sys/firmware/devicetree/base ]; then
    base="/sys/firmware/devicetree/base"
  elif [ -d /proc/device-tree ]; then
    base="/proc/device-tree"
  fi

  [ -n "$base" ] || {
    printf '\n'
    return 0
  }

  address_cells="$(perf_mem_dt_u32_prop "$base/#address-cells")"
  size_cells="$(perf_mem_dt_u32_prop "$base/#size-cells")"

  [ -n "$address_cells" ] || address_cells=2
  [ -n "$size_cells" ] || size_cells=2

  total_kb="0"

  for mem_node in "$base"/memory "$base"/memory@*; do
    [ -d "$mem_node" ] || continue
    [ -r "$mem_node/reg" ] || continue

    node_kb="$(perf_mem_dt_reg_total_size_kb "$mem_node/reg" "$address_cells" "$size_cells")"

    if [ -n "$node_kb" ]; then
      total_kb="$(
        awk -v a="$total_kb" -v b="$node_kb" '
          BEGIN { printf "%.0f\n", a + b }
        '
      )"
    fi
  done

  if [ "$total_kb" = "0" ]; then
    printf '\n'
  else
    printf '%s\n' "$total_kb"
  fi
}

perf_mem_reserved_nhlos_kb_from_dt_mode() {
  out_dir="$1"
  mode="$2"
  base=""

  case "$mode" in
    all)
      detail_file="$out_dir/nhlos_reserved_memory_dt_all.tsv"
      ;;
    non_reusable)
      detail_file="$out_dir/nhlos_reserved_memory_dt_non_reusable.tsv"
      ;;
    *)
      detail_file="$out_dir/nhlos_reserved_memory_dt_all.tsv"
      mode="all"
      ;;
  esac

  if [ -d /sys/firmware/devicetree/base/reserved-memory ]; then
    base="/sys/firmware/devicetree/base/reserved-memory"
  elif [ -d /proc/device-tree/reserved-memory ]; then
    base="/proc/device-tree/reserved-memory"
  fi

  {
    printf 'node\tname\tsource\tsize_kb\tsize_mb\tno_map\treusable\tlinux_cma_default\tincluded\n'
  } >"$detail_file"

  [ -n "$base" ] || {
    printf '\n'
    return 0
  }

  address_cells="$(perf_mem_dt_u32_prop "$base/#address-cells")"
  size_cells="$(perf_mem_dt_u32_prop "$base/#size-cells")"

  [ -n "$address_cells" ] || address_cells=2
  [ -n "$size_cells" ] || size_cells=2

  total_kb="0"

  for node in "$base"/*; do
    [ -d "$node" ] || continue

    node_base="$(basename "$node")"

    if [ -r "$node/name" ]; then
      node_name="$(tr -d '\0' <"$node/name" 2>/dev/null)"
    else
      node_name="$node_base"
    fi

    if [ -e "$node/no-map" ]; then
      no_map="yes"
    else
      no_map="no"
    fi

    if [ -e "$node/reusable" ]; then
      reusable="yes"
    else
      reusable="no"
    fi

    if [ -e "$node/linux,cma-default" ]; then
      linux_cma_default="yes"
    else
      linux_cma_default="no"
    fi

    size_kb=""
    source=""

    if [ -r "$node/reg" ]; then
      size_kb="$(perf_mem_dt_reg_total_size_kb "$node/reg" "$address_cells" "$size_cells")"
      source="reg"
    elif [ -r "$node/size" ]; then
      size_kb="$(perf_mem_dt_size_prop_total_kb "$node/size" "$size_cells")"
      source="size"
    fi

    [ -n "$size_kb" ] || continue
    [ "$size_kb" != "0" ] || continue

    included="yes"
    if [ "$mode" = "non_reusable" ]; then
      if [ "$reusable" = "yes" ] || [ "$linux_cma_default" = "yes" ]; then
        included="no"
      fi
    fi

    size_mb="$(
      awk -v kb="$size_kb" '
        BEGIN { printf "%.2f\n", kb / 1024 }
      '
    )"

    if [ "$included" = "yes" ]; then
      total_kb="$(
        awk -v a="$total_kb" -v b="$size_kb" '
          BEGIN { printf "%.0f\n", a + b }
        '
      )"
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$node_base" "$node_name" "$source" "$size_kb" "$size_mb" \
      "$no_map" "$reusable" "$linux_cma_default" "$included" >>"$detail_file"
  done

  if [ "$total_kb" = "0" ]; then
    printf '\n'
  else
    printf '%s\n' "$total_kb"
  fi
}

perf_mem_reserved_nhlos_kb_from_dt() {
  perf_mem_reserved_nhlos_kb_from_dt_mode "$1" "all"
}

perf_mem_reserved_nhlos_non_reusable_kb_from_dt() {
  perf_mem_reserved_nhlos_kb_from_dt_mode "$1" "non_reusable"
}

perf_mem_dt_gap_nhlos_kb() {
  memtotal_kb="$1"
  total_physical_kb="$(perf_mem_total_physical_kb_from_dt_memory)"

  if [ -z "$total_physical_kb" ] || [ -z "$memtotal_kb" ]; then
    printf '\n'
    return 0
  fi

  awk -v total="$total_physical_kb" -v memtotal="$memtotal_kb" '
    BEGIN {
      v = total - memtotal
      if (v < 0) v = 0
      printf "%.0f\n", v
    }
  '
}

perf_mem_iomem_reserved_regions_all_kb() {
  iomem_file="$1"
  detail_file="$2"

  [ -r "$iomem_file" ] || {
    printf '\n'
    return 0
  }

  awk -v detail_file="$detail_file" '
    function hexval(c) {
      c = tolower(c)
      if (c >= "0" && c <= "9") return c + 0
      if (c == "a") return 10
      if (c == "b") return 11
      if (c == "c") return 12
      if (c == "d") return 13
      if (c == "e") return 14
      if (c == "f") return 15
      return 0
    }

    function hex2dec(s, i, n, v) {
      gsub(/^0x/, "", s)
      n = 0
      for (i = 1; i <= length(s); i++) {
        v = hexval(substr(s, i, 1))
        n = (n * 16) + v
      }
      return n
    }

    function add_top_range(s, e, name, is_system) {
      if (e < s) return

      all_count++
      all_starts[all_count] = s
      all_ends[all_count] = e
      all_names[all_count] = name
      all_system[all_count] = is_system

      /*
       * DDR span is inferred from top-level System RAM plus common Qualcomm
       * firmware/reserved labels. The final NHLOS is span - System RAM, so
       * unnamed holes/gaps are counted too.
       */
      lname = tolower(name)
      if (is_system == 1 || lname ~ /(reserved|nomap|no-map|modem|mpss|adsp|cdsp|gpdsp|wpss|slpi|spss|tz|hyp|pil|rmtfs|venus|vpu|video|camera|cam|ipa|gpu|gmu|qsee|secure|xbl|aop|smem|cpucp|memory)/) {
        if (have_span == 0) {
          span_start = s
          span_end = e
          have_span = 1
        } else {
          if (s < span_start) span_start = s
          if (e > span_end) span_end = e
        }
      }
    }

    BEGIN {
      printf "item\trange\tname\tstart_dec\tend_dec\tsize_kb\tsize_mb\tincluded\n" > detail_file
      have_span = 0
      all_count = 0
    }

    /*
     * Use only top-level /proc/iomem ranges. Child lines are indented and
     * would double count Kernel code/data under System RAM.
     */
    /^[0-9a-fA-F]+-[0-9a-fA-F]+[[:space:]]*:/ {
      split($1, range, "-")
      start = hex2dec(range[1])
      end = hex2dec(range[2])

      name = $0
      sub(/^[0-9a-fA-F]+-[0-9a-fA-F]+[[:space:]]*:[[:space:]]*/, "", name)

      is_system = 0
      if (tolower(name) == "system ram") {
        is_system = 1
      }

      add_top_range(start, end, name, is_system)
    }

    END {
      if (all_count == 0 || have_span == 0) {
        exit
      }

      sys_count = 0

      for (i = 1; i <= all_count; i++) {
        if (all_system[i] != 1) {
          continue
        }

        if (all_ends[i] < span_start || all_starts[i] > span_end) {
          continue
        }

        sys_count++
        sys_starts[sys_count] = all_starts[i]
        sys_ends[sys_count] = all_ends[i]
      }

      if (sys_count == 0) {
        exit
      }

      for (i = 1; i <= sys_count; i++) {
        for (j = i + 1; j <= sys_count; j++) {
          if (sys_starts[j] < sys_starts[i]) {
            ts = sys_starts[i]
            te = sys_ends[i]
            sys_starts[i] = sys_starts[j]
            sys_ends[i] = sys_ends[j]
            sys_starts[j] = ts
            sys_ends[j] = te
          }
        }
      }

      merged_count = 0

      for (i = 1; i <= sys_count; i++) {
        if (merged_count == 0) {
          merged_count = 1
          mstarts[merged_count] = sys_starts[i]
          mends[merged_count] = sys_ends[i]
          continue
        }

        if (sys_starts[i] <= mends[merged_count] + 1) {
          if (sys_ends[i] > mends[merged_count]) {
            mends[merged_count] = sys_ends[i]
          }
        } else {
          merged_count++
          mstarts[merged_count] = sys_starts[i]
          mends[merged_count] = sys_ends[i]
        }
      }

      system_bytes = 0
      for (i = 1; i <= merged_count; i++) {
        system_bytes += mends[i] - mstarts[i] + 1
      }

      span_bytes = span_end - span_start + 1
      nhlos_bytes = span_bytes - system_bytes

      if (nhlos_bytes < 0) {
        nhlos_bytes = 0
      }

      printf "DDR_SPAN\t%.0f-%.0f\tDDR span inferred from /proc/iomem\t%.0f\t%.0f\t%.0f\t%.2f\tyes\n", \
        span_start, span_end, span_start, span_end, span_bytes / 1024, span_bytes / 1024 / 1024 >> detail_file

      printf "SYSTEM_RAM_TOTAL\t-\tMerged top-level System RAM\t0\t0\t%.0f\t%.2f\tno\n", \
        system_bytes / 1024, system_bytes / 1024 / 1024 >> detail_file

      printf "NHLOS_ALL\t-\tDDR span minus System RAM, includes reserved regions and holes\t0\t0\t%.0f\t%.2f\tyes\n", \
        nhlos_bytes / 1024, nhlos_bytes / 1024 / 1024 >> detail_file

      for (i = 1; i <= all_count; i++) {
        if (all_ends[i] < span_start || all_starts[i] > span_end) {
          continue
        }

        size_bytes = all_ends[i] - all_starts[i] + 1
        included = "debug"

        if (all_system[i] == 1) {
          included = "system_ram"
        } else {
          included = "non_system_or_reserved"
        }

        printf "TOP_LEVEL_RANGE\t%.0f-%.0f\t%s\t%.0f\t%.0f\t%.0f\t%.2f\t%s\n", \
          all_starts[i], all_ends[i], all_names[i], all_starts[i], all_ends[i], \
          size_bytes / 1024, size_bytes / 1024 / 1024, included >> detail_file
      }

      printf "%.0f\n", nhlos_bytes / 1024
    }
  ' "$iomem_file" 2>/dev/null
}

perf_mem_nhlos_kb_from_iomem_patterns() {
  iomem_file="$1"

  [ -r "$iomem_file" ] || {
    printf '\n'
    return 0
  }

  awk '
    function hexval(c) {
      c = tolower(c)
      if (c >= "0" && c <= "9") return c + 0
      if (c == "a") return 10
      if (c == "b") return 11
      if (c == "c") return 12
      if (c == "d") return 13
      if (c == "e") return 14
      if (c == "f") return 15
      return 0
    }

    function hex2dec(s, i, n, v) {
      gsub(/^0x/, "", s)
      n = 0
      for (i = 1; i <= length(s); i++) {
        v = hexval(substr(s, i, 1))
        n = (n * 16) + v
      }
      return n
    }

    BEGIN {
      pattern = "modem|mpss|adsp|cdsp|gpdsp|wpss|slpi|spss|tz|hyp|pil|rmtfs|venus|vpu|video|camera|cam|ipa|gpu|gmu|qsee|secure"
    }

    tolower($0) ~ pattern && $1 ~ /^[0-9a-fA-F]+-[0-9a-fA-F]+$/ {
      split($1, range, "-")
      start = hex2dec(range[1])
      end = hex2dec(range[2])

      if (end >= start) {
        total += end - start + 1
      }
    }

    END {
      if (total > 0) {
        printf "%.0f\n", total / 1024
      }
    }
  ' "$iomem_file" 2>/dev/null
}

perf_mem_roundup_installed_kb() {
  memtotal_kb="$1"

  case "$memtotal_kb" in
    ''|*[!0-9.]*)
      printf '\n'
      return 0
      ;;
  esac

  awk -v kb="$memtotal_kb" '
    BEGIN {
      split("512 1024 1536 2048 3072 4096 6144 8192 12288 16384 24576 32768 49152 65536", sizes, " ")
      mb = kb / 1024

      for (i = 1; i <= length(sizes); i++) {
        if (mb <= sizes[i]) {
          printf "%.0f\n", sizes[i] * 1024
          exit
        }
      }

      printf "%.0f\n", mb * 1024
    }
  '
}

perf_mem_collect_file() {
  src="$1"
  dst="$2"

  if [ -r "$src" ]; then
    cat "$src" >"$dst" 2>/dev/null || true
  else
    printf 'missing or unreadable: %s\n' "$src" >"$dst"
  fi
}

perf_mem_collect_cmd() {
  dst="$1"
  shift

  "$@" >"$dst" 2>&1 || true
}

perf_mem_append_manifest() {
  out_dir="$1"
  name="$2"
  path="$3"

  if [ -e "$path" ]; then
    size="$(wc -c <"$path" 2>/dev/null || echo 0)"
    printf '%s\t%s\t%s\n' "$name" "$size" "$path" >>"$out_dir/manifest.tsv"
  fi
}

perf_mem_try_mount_debugfs() {
  mount_debugfs="$1"

  [ "$mount_debugfs" -eq 1 ] 2>/dev/null || return 0
  [ -d /sys/kernel/debug ] || return 0

  if grep -q ' debugfs /sys/kernel/debug ' /proc/mounts 2>/dev/null; then
    return 0
  fi

  mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
}

perf_mem_dump_process_mem_tsv() {
  out="$1"
  tmp="${out}.tmp"

  printf 'pid\tcomm\tuid\tpss_kb\trss_rollup_kb\tswap_pss_kb\tvmrss_kb\trssanon_kb\trssfile_kb\tshmem_kb\tvmdata_kb\tvmpte_kb\tvmswap_kb\tthreads\tcmdline\n' >"$tmp"

  for proc_dir in /proc/[0-9]*; do
    [ -d "$proc_dir" ] || continue

    pid="${proc_dir#/proc/}"
    [ -r "$proc_dir/status" ] || continue

    comm="$(cat "$proc_dir/comm" 2>/dev/null || echo unknown)"
    cmdline="$(tr '\0' ' ' <"$proc_dir/cmdline" 2>/dev/null | sed 's/[[:space:]]*$//')"
    [ -n "$cmdline" ] || cmdline="[$comm]"

    status_vals="$(
      awk '
        /^Uid:/ { uid=$2 }
        /^Threads:/ { threads=$2 }
        /^VmRSS:/ { vmrss=$2 }
        /^RssAnon:/ { rssanon=$2 }
        /^RssFile:/ { rssfile=$2 }
        /^RssShmem:/ { shmem=$2 }
        /^VmData:/ { vmdata=$2 }
        /^VmPTE:/ { vmpte=$2 }
        /^VmSwap:/ { vmswap=$2 }
        END {
          printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s",
            uid+0, vmrss+0, rssanon+0, rssfile+0,
            shmem+0, vmdata+0, vmpte+0, vmswap+0, threads+0
        }
      ' "$proc_dir/status" 2>/dev/null
    )"

    if [ -r "$proc_dir/smaps_rollup" ]; then
      rollup_vals="$(
        awk '
          /^Pss:/ { pss=$2 }
          /^Rss:/ { rss=$2 }
          /^SwapPss:/ { swappss=$2 }
          END {
            printf "%s\t%s\t%s", pss+0, rss+0, swappss+0
          }
        ' "$proc_dir/smaps_rollup" 2>/dev/null
      )"
    else
      rollup_vals="0 0 0"
    fi

    uid="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $1}')"
    vmrss="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $2}')"
    rssanon="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $3}')"
    rssfile="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $4}')"
    shmem="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $5}')"
    vmdata="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $6}')"
    vmpte="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $7}')"
    vmswap="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $8}')"
    threads="$(printf '%s\n' "$status_vals" | awk -F '\t' '{print $9}')"

    pss="$(printf '%s\n' "$rollup_vals" | awk -F '\t' '{print $1}')"
    rss_rollup="$(printf '%s\n' "$rollup_vals" | awk -F '\t' '{print $2}')"
    swap_pss="$(printf '%s\n' "$rollup_vals" | awk -F '\t' '{print $3}')"

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$pid" "$comm" "$uid" "$pss" "$rss_rollup" "$swap_pss" \
      "$vmrss" "$rssanon" "$rssfile" "$shmem" "$vmdata" "$vmpte" \
      "$vmswap" "$threads" "$cmdline" >>"$tmp"
  done

  {
    head -n 1 "$tmp"
    tail -n +2 "$tmp" 2>/dev/null | sort -k4,4nr
  } >"$out"

  rm -f "$tmp"
}

perf_mem_dump_process_top_pss() {
  in_file="$1"
  out_file="$2"
  count="$3"

  {
    printf 'Top %s processes by PSS\n' "$count"
    printf 'pid\tpss_kb\trss_kb\tswap_pss_kb\tcomm\tcmdline\n'
    awk -F '\t' 'NR > 1 {
      printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $4, $5, $6, $2, $15
    }' "$in_file" | head -n "$count"
  } >"$out_file"
}

perf_mem_dump_process_smaps_availability() {
  out="$1"
  total=0
  readable=0

  for proc_dir in /proc/[0-9]*; do
    [ -d "$proc_dir" ] || continue
    total=$((total + 1))

    if [ -r "$proc_dir/smaps_rollup" ]; then
      readable=$((readable + 1))
    fi
  done

  {
    echo "proc_count=$total"
    echo "smaps_rollup_readable=$readable"
  } >"$out"
}

perf_mem_dump_memory_summary() {
  out="$1"

  awk '
    /^MemTotal:/ { memtotal=$2 }
    /^MemFree:/ { memfree=$2 }
    /^MemAvailable:/ { memavailable=$2 }
    /^Buffers:/ { buffers=$2 }
    /^Cached:/ { cached=$2 }
    /^SwapCached:/ { swapcached=$2 }
    /^Active:/ { active=$2 }
    /^Inactive:/ { inactive=$2 }
    /^Shmem:/ { shmem=$2 }
    /^Slab:/ { slab=$2 }
    /^SReclaimable:/ { sreclaimable=$2 }
    /^SUnreclaim:/ { sunreclaim=$2 }
    /^KernelStack:/ { kernelstack=$2 }
    /^PageTables:/ { pagetables=$2 }
    /^VmallocUsed:/ { vmallocused=$2 }
    /^CmaTotal:/ { cmatotal=$2 }
    /^CmaFree:/ { cmafree=$2 }
    /^SwapTotal:/ { swaptotal=$2 }
    /^SwapFree:/ { swapfree=$2 }
    END {
      used = memtotal - memavailable
      filecache = cached + buffers + sreclaimable - shmem
      if (filecache < 0) filecache = 0

      printf "MemTotal_kB=%d\n", memtotal
      printf "MemFree_kB=%d\n", memfree
      printf "MemAvailable_kB=%d\n", memavailable
      printf "UsedApprox_kB=%d\n", used
      printf "Buffers_kB=%d\n", buffers
      printf "Cached_kB=%d\n", cached
      printf "FileCacheApprox_kB=%d\n", filecache
      printf "SwapCached_kB=%d\n", swapcached
      printf "Active_kB=%d\n", active
      printf "Inactive_kB=%d\n", inactive
      printf "Shmem_kB=%d\n", shmem
      printf "Slab_kB=%d\n", slab
      printf "SReclaimable_kB=%d\n", sreclaimable
      printf "SUnreclaim_kB=%d\n", sunreclaim
      printf "KernelStack_kB=%d\n", kernelstack
      printf "PageTables_kB=%d\n", pagetables
      printf "VmallocUsed_kB=%d\n", vmallocused
      printf "CmaTotal_kB=%d\n", cmatotal
      printf "CmaFree_kB=%d\n", cmafree
      printf "CmaUsed_kB=%d\n", cmatotal - cmafree
      printf "SwapTotal_kB=%d\n", swaptotal
      printf "SwapFree_kB=%d\n", swapfree
      printf "SwapUsed_kB=%d\n", swaptotal - swapfree
    }
  ' /proc/meminfo >"$out" 2>/dev/null || true
}

perf_mem_dump_reserved_memory_dt() {
  out="$1"
  base=""

  if [ -d /sys/firmware/devicetree/base/reserved-memory ]; then
    base="/sys/firmware/devicetree/base/reserved-memory"
  elif [ -d /proc/device-tree/reserved-memory ]; then
    base="/proc/device-tree/reserved-memory"
  fi

  {
    printf 'node\tname\tcompatible\tstatus\treg_hex\tsize_hex\tno_map\n'

    if [ -z "$base" ]; then
      return 0
    fi

    for node in "$base"/*; do
      [ -d "$node" ] || continue

      node_name="$(basename "$node")"

      if [ -r "$node/name" ]; then
        name="$(tr -d '\0' <"$node/name" 2>/dev/null)"
      else
        name="$node_name"
      fi

      if [ -r "$node/compatible" ]; then
        compatible="$(tr '\0' ',' <"$node/compatible" 2>/dev/null | sed 's/,$//')"
      else
        compatible=""
      fi

      if [ -r "$node/status" ]; then
        status="$(tr -d '\0' <"$node/status" 2>/dev/null)"
      else
        status=""
      fi

      if [ -r "$node/reg" ]; then
        reg_hex="$(od -An -tx1 -v "$node/reg" 2>/dev/null | tr -d ' \n')"
      else
        reg_hex=""
      fi

      if [ -r "$node/size" ]; then
        size_hex="$(od -An -tx1 -v "$node/size" 2>/dev/null | tr -d ' \n')"
      else
        size_hex=""
      fi

      if [ -e "$node/no-map" ]; then
        no_map="yes"
      else
        no_map="no"
      fi

      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$node_name" "$name" "$compatible" "$status" "$reg_hex" "$size_hex" "$no_map"
    done
  } >"$out" 2>/dev/null || true
}

perf_mem_dump_dmabuf_fd_owners() {
  out="$1"
  tmp="${out}.tmp"

  printf 'pid\tcomm\tfd\ttarget\n' >"$tmp"

  for fd in /proc/[0-9]*/fd/*; do
    [ -e "$fd" ] || continue

    target="$(readlink "$fd" 2>/dev/null || true)"

    case "$target" in
      *dmabuf*|*dma-buf*|*dma_buf*)
        proc_dir="$(dirname "$(dirname "$fd")")"
        pid="${proc_dir#/proc/}"
        comm="$(cat "$proc_dir/comm" 2>/dev/null || echo unknown)"
        fd_num="$(basename "$fd")"
        printf '%s\t%s\t%s\t%s\n' "$pid" "$comm" "$fd_num" "$target" >>"$tmp"
        ;;
    esac
  done

  sort -k1,1n "$tmp" >"$out" 2>/dev/null || cp "$tmp" "$out"
  rm -f "$tmp"
}

perf_mem_dump_dmabuf_summary() {
  out="$1"
  raw="$2"
  owners="$3"

  {
    echo "debugfs_dma_buf_bufinfo=$raw"

    if [ -s "$raw" ] && ! grep -q '^missing or unreadable:' "$raw" 2>/dev/null; then
      echo "bufinfo_available=yes"
      grep -E 'size|exp_name|name|pid|ino|count|refs' "$raw" 2>/dev/null | head -n 80 || true
    else
      echo "bufinfo_available=no"
    fi

    echo
    echo "dmabuf fd owner count:"

    if [ -s "$owners" ]; then
      awk -F '\t' 'NR > 1 { count[$2]++ } END { for (c in count) print count[c], c }' "$owners" \
        | sort -nr | head -n 20
    else
      echo "no dma-buf fd owners found from /proc/*/fd"
    fi
  } >"$out" 2>/dev/null || true
}

perf_mem_dump_zram_summary() {
  out="$1"

  {
    printf 'device\torig_data_size\tcompr_data_size\tmem_used_total\tmem_limit\tmem_used_max\tsame_pages\tpages_compacted\n'

    for stat in /sys/block/zram*/mm_stat; do
      [ -r "$stat" ] || continue
      dev="$(basename "$(dirname "$stat")")"

      awk -v dev="$dev" '{
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", dev, $1, $2, $3, $4, $5, $6, $7
      }' "$stat"
    done
  } >"$out" 2>/dev/null || true
}

perf_mem_dump_kgsl_summary() {
  out="$1"

  {
    echo "KGSL summary"

    if [ ! -d /sys/class/kgsl/kgsl ]; then
      echo "kgsl_available=no"
    else
      echo "kgsl_available=yes"

      for f in \
        /sys/class/kgsl/kgsl/page_alloc \
        /sys/class/kgsl/kgsl/vmalloc \
        /sys/class/kgsl/kgsl/mapped \
        /sys/class/kgsl/kgsl/mapped_max \
        /sys/class/kgsl/kgsl/mapped_memtype; do
        if [ -r "$f" ]; then
          echo
          echo "===== $f ====="
          cat "$f" 2>/dev/null || true
        fi
      done

      if [ -d /sys/class/kgsl/kgsl/proc ]; then
        echo
        echo "===== /sys/class/kgsl/kgsl/proc ====="
        ls -la /sys/class/kgsl/kgsl/proc 2>/dev/null || true

        for p in /sys/class/kgsl/kgsl/proc/*; do
          [ -d "$p" ] || continue

          echo
          echo "===== $p ====="

          for f in "$p"/*; do
            [ -r "$f" ] || continue
            printf '%s: ' "$(basename "$f")"
            cat "$f" 2>/dev/null || true
          done
        done
      fi
    fi
  } >"$out" 2>/dev/null || true
}

perf_mem_dump_console_file() {
  title="$1"
  file_path="$2"
  max_lines="${3:-80}"

  [ -f "$file_path" ] || return 0

  log_info "===== ${title}: ${file_path} ====="

  awk -v max_lines="$max_lines" '
    NR <= max_lines {
      print
      next
    }
    NR == max_lines + 1 {
      print "... truncated after " max_lines " lines ..."
      exit
    }
  ' "$file_path" 2>/dev/null || true

  log_info "===== end ${title} ====="
}

perf_mem_get_machine_name() {
  machine="unknown"

  if [ -r /proc/device-tree/model ]; then
    machine="$(tr -d '\0' </proc/device-tree/model 2>/dev/null)"
  elif [ -r /sys/firmware/devicetree/base/model ]; then
    machine="$(tr -d '\0' </sys/firmware/devicetree/base/model 2>/dev/null)"
  elif command -v hostname >/dev/null 2>&1; then
    machine="$(hostname 2>/dev/null || echo unknown)"
  fi

  [ -n "$machine" ] || machine="unknown"
  printf '%s\n' "$machine"
}

perf_mem_read_summary_kb() {
  file_path="$1"
  key="$2"

  awk -F '=' -v key="$key" '
    $1 == key {
      print $2
      found = 1
      exit
    }
    END {
      if (!found) print ""
    }
  ' "$file_path" 2>/dev/null
}

perf_mem_kb_to_mb() {
  kb="$1"

  case "$kb" in
    ''|*[!0-9.]*)
      printf 'unknown\n'
      return 0
      ;;
  esac

  awk -v kb="$kb" 'BEGIN { printf "%.2f\n", kb / 1024 }'
}

perf_mem_system_ram_kb_from_iomem() {
  iomem_file="$1"

  [ -r "$iomem_file" ] || {
    printf '\n'
    return 0
  }

  awk '
    function hexval(c) {
      c = tolower(c)
      if (c >= "0" && c <= "9") return c + 0
      if (c == "a") return 10
      if (c == "b") return 11
      if (c == "c") return 12
      if (c == "d") return 13
      if (c == "e") return 14
      if (c == "f") return 15
      return 0
    }

    function hex2dec(s, i, n, v) {
      gsub(/^0x/, "", s)
      n = 0
      for (i = 1; i <= length(s); i++) {
        v = hexval(substr(s, i, 1))
        n = (n * 16) + v
      }
      return n
    }

    /^[[:space:]]*[0-9a-fA-F]+-[0-9a-fA-F]+[[:space:]]*:[[:space:]]*System RAM([[:space:]]*)$/ {
      line = $0
      sub(/^[[:space:]]*/, "", line)
      split(line, parts, /[[:space:]]+/)
      split(parts[1], range, "-")

      start = hex2dec(range[1])
      end = hex2dec(range[2])

      if (end > start) {
        count++
        starts[count] = start
        ends[count] = end
      }
    }

    END {
      if (count == 0) {
        exit
      }

      for (i = 1; i <= count; i++) {
        for (j = i + 1; j <= count; j++) {
          if (starts[j] < starts[i]) {
            ts = starts[i]
            te = ends[i]
            starts[i] = starts[j]
            ends[i] = ends[j]
            starts[j] = ts
            ends[j] = te
          }
        }
      }

      merged_count = 0

      for (i = 1; i <= count; i++) {
        if (merged_count == 0) {
          merged_count = 1
          mstarts[merged_count] = starts[i]
          mends[merged_count] = ends[i]
          continue
        }

        if (starts[i] <= mends[merged_count] + 1) {
          if (ends[i] > mends[merged_count]) {
            mends[merged_count] = ends[i]
          }
        } else {
          merged_count++
          mstarts[merged_count] = starts[i]
          mends[merged_count] = ends[i]
        }
      }

      total_bytes = 0

      for (i = 1; i <= merged_count; i++) {
        total_bytes += mends[i] - mstarts[i] + 1
      }

      if (total_bytes <= 1024) {
        exit
      }

      printf "%.0f\n", total_bytes / 1024
    }
  ' "$iomem_file" 2>/dev/null
}

perf_mem_resolve_nhlos_kb() {
  out_dir="$1"
  memtotal_kb="$2"
 
  source_file="$out_dir/nhlos_source.txt"
  iomem_file="$out_dir/iomem.txt"
 
  nhlos_kb=""
  installed_kb=""
  systemram_kb=""
 
  installed_kb="$(perf_mem_roundup_installed_kb "$memtotal_kb")"
  systemram_kb="$(perf_mem_system_ram_kb_from_iomem "$iomem_file")"
 
  if [ -n "$installed_kb" ] && [ -n "$systemram_kb" ]; then
    nhlos_kb="$(
      awk -v installed="$installed_kb" -v linux="$systemram_kb" '
        BEGIN {
          v = installed - linux
          if (v < 0) {
            v = 0
          }
          printf "%.0f\n", v
        }
      '
    )"
    source="installed_total_ram_minus_iomem_system_ram"
  else
    nhlos_kb=""
    source="unavailable_iomem_system_ram"
    log_warn "Unable to calculate NHLOS: /proc/iomem System RAM is missing/restricted. Run as root."
  fi
 
  {
    echo "nhlos_source=$source"
    echo "formula=Installed Total RAM - Total Linux System RAM from /proc/iomem"
    echo "nhlos_kb=${nhlos_kb:-unknown}"
    echo "installed_total_ram_kb=${installed_kb:-unknown}"
    echo "systemram_kb=${systemram_kb:-unknown}"
    echo "memtotal_kb=${memtotal_kb:-unknown}"
  } >"$source_file"
 
  printf '%s\n' "$nhlos_kb"
}

perf_mem_write_component_summary() {
  out_dir="$1"

  summary_file="$out_dir/memory_component_summary.txt"
  machine="$(perf_mem_get_machine_name)"

  mem_summary="$out_dir/memory_summary.txt"
  iomem_file="$out_dir/iomem.txt"

  memtotal_kb="$(perf_mem_read_summary_kb "$mem_summary" "MemTotal_kB")"
  memavailable_kb="$(perf_mem_read_summary_kb "$mem_summary" "MemAvailable_kB")"
  slab_kb="$(perf_mem_read_summary_kb "$mem_summary" "Slab_kB")"
  pagetables_kb="$(perf_mem_read_summary_kb "$mem_summary" "PageTables_kB")"
  kernelstack_kb="$(perf_mem_read_summary_kb "$mem_summary" "KernelStack_kB")"
  vmalloc_kb="$(perf_mem_read_summary_kb "$mem_summary" "VmallocUsed_kB")"
  cmaused_kb="$(perf_mem_read_summary_kb "$mem_summary" "CmaUsed_kB")"
  swapused_kb="$(perf_mem_read_summary_kb "$mem_summary" "SwapUsed_kB")"

  systemram_kb="$(perf_mem_system_ram_kb_from_iomem "$iomem_file")"
  nhlos_kb="$(perf_mem_resolve_nhlos_kb "$out_dir" "$memtotal_kb")"

  total_physical_kb=""
  if [ -f "$out_dir/nhlos_source.txt" ]; then
    total_physical_kb="$(
      sed -n 's/^total_physical_kb=//p' "$out_dir/nhlos_source.txt" 2>/dev/null \
        | head -n 1
    )"
  fi

  if [ -n "$systemram_kb" ] && [ -n "$memtotal_kb" ]; then
    kernel_static_kb="$(
      awk -v linux="$systemram_kb" -v memtotal="$memtotal_kb" '
        BEGIN {
          v = linux - memtotal
          if (v < 0) v = 0
          printf "%.0f\n", v
        }
      '
    )"
  else
    kernel_static_kb=""
    log_warn "Unable to calculate Kernel Static: /proc/iomem System RAM is missing/restricted. Run as root."
  fi

  if [ -n "$memtotal_kb" ] && [ -n "$memavailable_kb" ]; then
    apps_framework_kb="$(
      awk -v memtotal="$memtotal_kb" -v free="$memavailable_kb" '
        BEGIN {
          v = memtotal - free
          if (v < 0) v = 0
          printf "%.0f\n", v
        }
      '
    )"
  else
    apps_framework_kb=""
  fi

  {
    printf '%s\n' "------------------------------------------------------------"
    printf '%-36s %s\n' "Mem Component (in MB)" "$machine"
    printf '%s\n' "------------------------------------------------------------"

    printf '%-36s %s\n' "NHLOS" "$(perf_mem_kb_to_mb "$nhlos_kb")"
    printf '%-36s %s\n' "Kernel Static" "$(perf_mem_kb_to_mb "$kernel_static_kb")"
    printf '%-36s %s\n' "Apps + Framework" "$(perf_mem_kb_to_mb "$apps_framework_kb")"
    printf '%-36s %s\n' "Free Mem" "$(perf_mem_kb_to_mb "$memavailable_kb")"

    printf '%s\n' "------------------------------------------------------------"
    printf '%-36s %s\n' "MemTotal" "$(perf_mem_kb_to_mb "$memtotal_kb")"
    printf '%-36s %s\n' "System RAM" "$(perf_mem_kb_to_mb "$systemram_kb")"

    if [ -n "$total_physical_kb" ] && [ "$total_physical_kb" != "unknown" ]; then
      printf '%-36s %s\n' "Total Physical" "$(perf_mem_kb_to_mb "$total_physical_kb")"
    fi

    printf '%-36s %s\n' "Slab" "$(perf_mem_kb_to_mb "$slab_kb")"
    printf '%-36s %s\n' "PageTables" "$(perf_mem_kb_to_mb "$pagetables_kb")"
    printf '%-36s %s\n' "KernelStack" "$(perf_mem_kb_to_mb "$kernelstack_kb")"
    printf '%-36s %s\n' "VmallocUsed" "$(perf_mem_kb_to_mb "$vmalloc_kb")"
    printf '%-36s %s\n' "CMA Used" "$(perf_mem_kb_to_mb "$cmaused_kb")"
    printf '%-36s %s\n' "Swap Used" "$(perf_mem_kb_to_mb "$swapused_kb")"
    printf '%s\n' "------------------------------------------------------------"
  } >"$summary_file"

  printf '%s\n' "$summary_file"
}

perf_mem_print_component_summary() {
  out_dir="$1"
  summary_file="$out_dir/memory_component_summary.txt"

  [ -f "$summary_file" ] || return 0

  printf '\n'
  cat "$summary_file"
  printf '\n'
}

perf_mem_collect_all() {
  out_dir="$1"
  delay_secs="$2"
  top_process_count="$3"
  mount_debugfs="$4"
  verbose="$5"

  mkdir -p "$out_dir" 2>/dev/null || {
    log_fail "Failed to create output directory: $out_dir"
    return 1
  }

  case "$delay_secs" in ''|*[!0-9]*) delay_secs=0 ;; esac
  case "$top_process_count" in ''|*[!0-9]*) top_process_count=20 ;; esac
  case "$mount_debugfs" in ''|*[!0-9]*) mount_debugfs=0 ;; esac
  case "$verbose" in ''|*[!0-9]*) verbose=0 ;; esac

  log_info "Output directory: $out_dir"
  log_info "Collect delay: ${delay_secs}s"
  log_info "Top process count: $top_process_count"

  if [ "$delay_secs" -gt 0 ]; then
    log_info "Waiting ${delay_secs}s before memory capture"
    sleep "$delay_secs"
  fi

  : >"$out_dir/manifest.tsv"

  log_info "Preparing optional debugfs access"
  perf_mem_try_mount_debugfs "$mount_debugfs"

  log_info "Collecting platform and boot context"

  perf_mem_collect_cmd "$out_dir/uname.txt" uname -a
  perf_mem_append_manifest "$out_dir" "uname" "$out_dir/uname.txt"

  perf_mem_collect_cmd "$out_dir/date.txt" date -u
  perf_mem_append_manifest "$out_dir" "date" "$out_dir/date.txt"

  perf_mem_collect_file /proc/version "$out_dir/proc_version.txt"
  perf_mem_append_manifest "$out_dir" "proc_version" "$out_dir/proc_version.txt"

  perf_mem_collect_file /proc/cmdline "$out_dir/cmdline.txt"
  perf_mem_append_manifest "$out_dir" "cmdline" "$out_dir/cmdline.txt"

  perf_mem_collect_file /proc/cpuinfo "$out_dir/cpuinfo.txt"
  perf_mem_append_manifest "$out_dir" "cpuinfo" "$out_dir/cpuinfo.txt"

  if [ -r /proc/config.gz ]; then
    zcat /proc/config.gz >"$out_dir/config.txt" 2>/dev/null || true
  else
    printf 'missing: /proc/config.gz\n' >"$out_dir/config.txt"
  fi
  perf_mem_append_manifest "$out_dir" "config" "$out_dir/config.txt"

  log_info "Collecting core /proc memory snapshots"

  perf_mem_collect_file /proc/meminfo "$out_dir/meminfo.txt"
  perf_mem_append_manifest "$out_dir" "meminfo" "$out_dir/meminfo.txt"

  perf_mem_collect_cmd "$out_dir/free.txt" free
  perf_mem_append_manifest "$out_dir" "free" "$out_dir/free.txt"

  perf_mem_collect_file /proc/vmstat "$out_dir/vmstat.txt"
  perf_mem_append_manifest "$out_dir" "vmstat" "$out_dir/vmstat.txt"

  perf_mem_collect_cmd "$out_dir/vmstat_cmd.txt" vmstat
  perf_mem_append_manifest "$out_dir" "vmstat_cmd" "$out_dir/vmstat_cmd.txt"

  perf_mem_collect_file /proc/zoneinfo "$out_dir/zoneinfo.txt"
  perf_mem_append_manifest "$out_dir" "zoneinfo" "$out_dir/zoneinfo.txt"

  perf_mem_collect_file /proc/pagetypeinfo "$out_dir/pagetypeinfo.txt"
  perf_mem_append_manifest "$out_dir" "pagetypeinfo" "$out_dir/pagetypeinfo.txt"

  perf_mem_collect_file /proc/buddyinfo "$out_dir/buddyinfo.txt"
  perf_mem_append_manifest "$out_dir" "buddyinfo" "$out_dir/buddyinfo.txt"

  perf_mem_collect_file /proc/slabinfo "$out_dir/slabinfo.txt"
  perf_mem_append_manifest "$out_dir" "slabinfo" "$out_dir/slabinfo.txt"

  perf_mem_collect_file /proc/vmallocinfo "$out_dir/vmallocinfo.txt"
  perf_mem_append_manifest "$out_dir" "vmallocinfo" "$out_dir/vmallocinfo.txt"

  perf_mem_collect_file /proc/modules "$out_dir/modules.txt"
  perf_mem_append_manifest "$out_dir" "modules" "$out_dir/modules.txt"

  perf_mem_collect_cmd "$out_dir/lsmod.txt" lsmod
  perf_mem_append_manifest "$out_dir" "lsmod" "$out_dir/lsmod.txt"

  perf_mem_collect_file /proc/iomem "$out_dir/iomem.txt"
  perf_mem_append_manifest "$out_dir" "iomem" "$out_dir/iomem.txt"

  perf_mem_collect_file /proc/uptime "$out_dir/uptime.txt"
  perf_mem_append_manifest "$out_dir" "uptime" "$out_dir/uptime.txt"

  perf_mem_collect_file /proc/sys/vm/swappiness "$out_dir/swappiness.txt"
  perf_mem_append_manifest "$out_dir" "swappiness" "$out_dir/swappiness.txt"

  perf_mem_collect_cmd "$out_dir/df.txt" df
  perf_mem_append_manifest "$out_dir" "df" "$out_dir/df.txt"

  perf_mem_collect_cmd "$out_dir/mount.txt" mount
  perf_mem_append_manifest "$out_dir" "mount" "$out_dir/mount.txt"

  perf_mem_collect_cmd "$out_dir/ps_A.txt" ps -A
  perf_mem_append_manifest "$out_dir" "ps_A" "$out_dir/ps_A.txt"

  perf_mem_collect_cmd "$out_dir/ps_eT.txt" ps -eT
  perf_mem_append_manifest "$out_dir" "ps_eT" "$out_dir/ps_eT.txt"

  log_info "Collecting optional debugfs and sysfs memory artifacts"

  perf_mem_collect_file /sys/kernel/debug/memblock/reserved "$out_dir/memblock_reserved.txt"
  perf_mem_append_manifest "$out_dir" "memblock_reserved" "$out_dir/memblock_reserved.txt"

  perf_mem_collect_file /sys/kernel/debug/tracing/buffer_total_size_kb "$out_dir/tracing_buffer_total_size_kb.txt"
  perf_mem_append_manifest "$out_dir" "tracing_buffer_total_size_kb" "$out_dir/tracing_buffer_total_size_kb.txt"

  perf_mem_collect_file /sys/kernel/debug/dma_buf/bufinfo "$out_dir/dma_buf_bufinfo.txt"
  perf_mem_append_manifest "$out_dir" "dma_buf_bufinfo" "$out_dir/dma_buf_bufinfo.txt"

  perf_mem_collect_file /sys/kernel/debug/ion/heaps/system "$out_dir/ion_heap_system.txt"
  perf_mem_append_manifest "$out_dir" "ion_heap_system" "$out_dir/ion_heap_system.txt"

  log_info "Generating memory summary"

  perf_mem_dump_memory_summary "$out_dir/memory_summary.txt"
  perf_mem_append_manifest "$out_dir" "memory_summary" "$out_dir/memory_summary.txt"

  perf_mem_dump_process_smaps_availability "$out_dir/process_smaps_availability.txt"
  perf_mem_append_manifest "$out_dir" "process_smaps_availability" "$out_dir/process_smaps_availability.txt"

  log_info "Scanning process memory from /proc/*/smaps_rollup"

  perf_mem_dump_process_mem_tsv "$out_dir/process_mem.tsv"
  perf_mem_append_manifest "$out_dir" "process_mem" "$out_dir/process_mem.tsv"

  perf_mem_dump_process_top_pss "$out_dir/process_mem.tsv" "$out_dir/process_top_pss.txt" "$top_process_count"
  perf_mem_append_manifest "$out_dir" "process_top_pss" "$out_dir/process_top_pss.txt"

  log_info "Generating reserved-memory, DMA-BUF, zram and KGSL summaries"

  perf_mem_dump_reserved_memory_dt "$out_dir/reserved_memory_dt.tsv"
  perf_mem_append_manifest "$out_dir" "reserved_memory_dt" "$out_dir/reserved_memory_dt.tsv"

  perf_mem_dump_dmabuf_fd_owners "$out_dir/dmabuf_fd_owners.tsv"
  perf_mem_append_manifest "$out_dir" "dmabuf_fd_owners" "$out_dir/dmabuf_fd_owners.tsv"

  perf_mem_dump_dmabuf_summary "$out_dir/dmabuf_summary.txt" "$out_dir/dma_buf_bufinfo.txt" "$out_dir/dmabuf_fd_owners.tsv"
  perf_mem_append_manifest "$out_dir" "dmabuf_summary" "$out_dir/dmabuf_summary.txt"

  perf_mem_dump_zram_summary "$out_dir/zram_summary.tsv"
  perf_mem_append_manifest "$out_dir" "zram_summary" "$out_dir/zram_summary.tsv"

  perf_mem_dump_kgsl_summary "$out_dir/kgsl_summary.txt"
  perf_mem_append_manifest "$out_dir" "kgsl_summary" "$out_dir/kgsl_summary.txt"

  {
    for state in /sys/devices/system/memory/memory*/state; do
      [ -r "$state" ] || continue
      printf '%s\t%s\n' "$state" "$(cat "$state" 2>/dev/null)"
    done
  } >"$out_dir/mem_bank_state.txt" 2>/dev/null || true
  perf_mem_append_manifest "$out_dir" "mem_bank_state" "$out_dir/mem_bank_state.txt"

  perf_mem_collect_cmd "$out_dir/dmesg.txt" dmesg
  perf_mem_append_manifest "$out_dir" "dmesg" "$out_dir/dmesg.txt"

  log_info "Generating final memory component summary"

  component_summary_file="$(perf_mem_write_component_summary "$out_dir")"
  perf_mem_append_manifest "$out_dir" "memory_component_summary" "$component_summary_file"

  if [ -f "$out_dir/nhlos_source.txt" ]; then
    perf_mem_append_manifest "$out_dir" "nhlos_source" "$out_dir/nhlos_source.txt"
  fi

  if [ -f "$out_dir/nhlos_iomem_reserved_regions_all.tsv" ]; then
    perf_mem_append_manifest "$out_dir" "nhlos_iomem_reserved_regions_all" "$out_dir/nhlos_iomem_reserved_regions_all.tsv"
  fi

  if [ -f "$out_dir/nhlos_reserved_memory_dt_all.tsv" ]; then
    perf_mem_append_manifest "$out_dir" "nhlos_reserved_memory_dt_all" "$out_dir/nhlos_reserved_memory_dt_all.tsv"
  fi

  if [ -f "$out_dir/nhlos_reserved_memory_dt_non_reusable.tsv" ]; then
    perf_mem_append_manifest "$out_dir" "nhlos_reserved_memory_dt_non_reusable" "$out_dir/nhlos_reserved_memory_dt_non_reusable.tsv"
  fi

  log_info "Collected memory artifacts:"
  perf_mem_dump_console_file "manifest" "$out_dir/manifest.tsv" 80

  log_info "Memory summary:"
  perf_mem_dump_console_file "memory summary" "$out_dir/memory_summary.txt" 80

  log_info "Top process memory summary:"
  perf_mem_dump_console_file "top processes by PSS" "$out_dir/process_top_pss.txt" 80

  log_info "DMA-BUF summary:"
  perf_mem_dump_console_file "dma-buf summary" "$out_dir/dmabuf_summary.txt" 80

  if [ "$verbose" -eq 1 ]; then
    perf_mem_dump_console_file "reserved memory from DT" "$out_dir/reserved_memory_dt.tsv" 120

    if [ -f "$out_dir/nhlos_iomem_reserved_regions_all.tsv" ]; then
      perf_mem_dump_console_file "NHLOS iomem non-System-RAM DDR ranges" "$out_dir/nhlos_iomem_reserved_regions_all.tsv" 160
    fi

    if [ -f "$out_dir/nhlos_reserved_memory_dt_all.tsv" ]; then
      perf_mem_dump_console_file "NHLOS DT reserved memory all" "$out_dir/nhlos_reserved_memory_dt_all.tsv" 160
    fi

    if [ -f "$out_dir/nhlos_reserved_memory_dt_non_reusable.tsv" ]; then
      perf_mem_dump_console_file "NHLOS DT non-reusable reserved memory" "$out_dir/nhlos_reserved_memory_dt_non_reusable.tsv" 160
    fi

    if [ -f "$out_dir/nhlos_source.txt" ]; then
      perf_mem_dump_console_file "NHLOS source" "$out_dir/nhlos_source.txt" 40
    fi

    perf_mem_dump_console_file "zram summary" "$out_dir/zram_summary.tsv" 80
    perf_mem_dump_console_file "KGSL summary" "$out_dir/kgsl_summary.txt" 120
  fi

  if [ ! -s "$out_dir/meminfo.txt" ]; then
    log_fail "Failed to collect /proc/meminfo"
    return 1
  fi

  log_info "Final memory component summary"
  perf_mem_print_component_summary "$out_dir"

  return 0
}


# cpufreq_cpu_root
# Print the CPU sysfs root holding cpuN/ and cpufreq/policyN/,
# CPUFREQ_SYS_CPU_ROOT when set (e.g. for a test fixture).
cpufreq_cpu_root() {
    printf '%s\n' "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"
}

# cpufreq_online_cpus
# Print online CPUs below cpufreq_cpu_root, one CPU index per line.
cpufreq_online_cpus() {
    coc_list=$(read_first_line "$(cpufreq_cpu_root)/online")
    if [ -n "$coc_list" ]; then
        expand_cpu_list "$coc_list"
    elif [ -z "${CPUFREQ_SYS_CPU_ROOT:-}" ]; then
        get_online_cpus
    fi
}

# cpufreq_policy_cpu <policy-path>
# Print one online CPU in this policy. Return 4 for an inactive policy and 1
# for malformed evidence. This helper does not change online/affinity state.
cpufreq_policy_cpu() (
    cpp_policy="$1"
    if [ -r "$cpp_policy/affected_cpus" ]; then
        cpp_members=$(cat "$cpp_policy/affected_cpus") || exit 1
    else
        cpp_members=$(cat "$cpp_policy/related_cpus") || exit 1
    fi
    cpp_online=$(cpufreq_online_cpus)
    [ -n "$cpp_online" ] || exit 1
    for cpp_cpu in $cpp_members; do
        is_unsigned_number "$cpp_cpu" || exit 1
        if printf '%s\n' "$cpp_online" | grep -qx "$cpp_cpu"; then
            printf '%s\n' "$cpp_cpu"
            exit 0
        fi
    done
    exit 4
)

# cpufreq_dt_expected_cpu
# Print the first devicetree CPU node declaring DVFS and the property found:
# an OPP table, a Qualcomm frequency domain, a performance domain or a "perf"
# power domain (e.g. SCMI performance domains). Such a CPU should have a
# CPUFreq policy. CPU nodes are matched by device_type, whatever their node
# name (cpu@0, cpu0@0...). Like the kernel's of_get_next_cpu_node(), only CPU
# nodes with a "fail" or "fail-*" status are excluded; "disabled" CPUs may be
# brought up later and still count. The devicetree root is CPUFREQ_DT_ROOT when
# set, else the runtime one. Read-only. Return 0 when found, 1 otherwise,
# including on non-devicetree systems.
cpufreq_dt_expected_cpu() {
    if [ -n "${CPUFREQ_DT_ROOT:-}" ]; then
        cdec_root="$CPUFREQ_DT_ROOT"
    else
        cdec_root=$(dt_runtime_root) || return 1
    fi
    [ -d "$cdec_root/cpus" ] || return 1
    for cdec_type_file in "$cdec_root"/cpus/*/device_type; do
        [ -r "$cdec_type_file" ] || continue
        cdec_node=${cdec_type_file%/*}
        [ "$(dt_property_text "$cdec_node" device_type 2>/dev/null)" = cpu ] || continue
        case "$(dt_property_text "$cdec_node" status 2>/dev/null)" in
            fail|fail-*)
                continue
                ;;
        esac
        for cdec_prop in operating-points-v2 operating-points qcom,freq-domain performance-domains; do
            if dt_node_has_property "$cdec_node" "$cdec_prop"; then
                printf '%s %s\n' "${cdec_node##*/}" "$cdec_prop"
                return 0
            fi
        done
        cdec_pd_names=$(dt_property_text "$cdec_node" power-domain-names 2>/dev/null) || continue
        case " $cdec_pd_names " in
            *" perf "*)
                printf '%s %s\n' "${cdec_node##*/}" "power-domain-names perf"
                return 0
                ;;
        esac
    done
    return 1
}

# cpufreq_write <attribute-path> <value>
# Write and verify a control. No stdout, return 1 on rejection/readback mismatch.
cpufreq_write() {
    printf '%s\n' "$2" >"$1" || return 1
    [ "$(cat "$1")" = "$2" ]
}

# cpufreq_set_limits <policy> <min-kHz> <max-kHz>
# Order writes to avoid min > max. No stdout, return 1 on failure.
cpufreq_set_limits() {
    if [ "$2" -gt "$(cat "$1/scaling_max_freq")" ]; then
        cpufreq_write "$1/scaling_max_freq" "$3" || return 1
        cpufreq_write "$1/scaling_min_freq" "$2"
    else
        cpufreq_write "$1/scaling_min_freq" "$2" || return 1
        cpufreq_write "$1/scaling_max_freq" "$3"
    fi
}

# cpufreq_restore_policy
# Restore the validation snapshot, including an initial userspace request.
# No stdout. Return nonzero when any original setting cannot be restored.
cpufreq_restore_policy() {
    cpufreq_restore_rc=0
    if [ "$cpufreq_changed" = 1 ]; then
        cpufreq_set_limits "$cpufreq_policy" "$cpufreq_min" "$cpufreq_max" || cpufreq_restore_rc=1
        cpufreq_write "$cpufreq_policy/scaling_governor" "$cpufreq_governor" || cpufreq_restore_rc=1
        if [ -n "$cpufreq_request" ]; then
            cpufreq_write "$cpufreq_policy/scaling_setspeed" "$cpufreq_request" || cpufreq_restore_rc=1
        fi
    fi
    return "$cpufreq_restore_rc"
}

# cpufreq_validate_policy <policy-path> <evidence-directory> [controls|load]
# Exercise supported controls within original limits. Logs go to stdout.
# Restore on exit/signals. Return 0/1/4 = PASS/FAIL/SKIP.
cpufreq_validate_policy() (
    cpufreq_policy=$1
    cpufreq_evidence=$2
    cpufreq_mode=${3:-controls}
    case "$cpufreq_mode" in
        controls|load)
            ;;
        *)
            exit 1
            ;;
    esac
    cpufreq_cpu=$(cpufreq_policy_cpu "$cpufreq_policy") || exit $?
    echo "policy=$cpufreq_policy online_cpu=$cpufreq_cpu mode=$cpufreq_mode"
    if [ "$cpufreq_mode" = load ]; then
        command -v taskset >/dev/null 2>&1 || exit 4
        # Choose any schedulable member, not necessarily the first online CPU.
        cpufreq_cpu=""
        cpufreq_members=$(cat "$cpufreq_policy/affected_cpus" 2>/dev/null || cat "$cpufreq_policy/related_cpus") || exit 1
        cpufreq_online=$(cpufreq_online_cpus)
        for cpufreq_member in $cpufreq_members; do
            is_unsigned_number "$cpufreq_member" || exit 1
            printf '%s\n' "$cpufreq_online" | grep -qx "$cpufreq_member" || continue
            if cpu_is_schedulable "$cpufreq_member"; then
                cpufreq_cpu="$cpufreq_member"
                break
            fi
        done
        [ -n "$cpufreq_cpu" ] || exit 4
    fi
    cpufreq_changed=0
    cpufreq_rc=0
    cpufreq_request=""
    cpufreq_exercised=0
    for cpufreq_attr in scaling_governor scaling_min_freq scaling_max_freq scaling_available_governors; do
        if [ ! -r "$cpufreq_policy/$cpufreq_attr" ]; then
            echo "Missing readable policy attribute $cpufreq_policy/$cpufreq_attr"
            exit 1
        fi
        cat "$cpufreq_policy/$cpufreq_attr" >"$cpufreq_evidence/$cpufreq_attr" || exit 1
    done
    cpufreq_min=$(cat "$cpufreq_evidence/scaling_min_freq")
    cpufreq_max=$(cat "$cpufreq_evidence/scaling_max_freq")
    cpufreq_governor=$(cat "$cpufreq_evidence/scaling_governor")
    cpufreq_governors=$(cat "$cpufreq_evidence/scaling_available_governors")
    if ! is_unsigned_number "$cpufreq_min" || ! is_unsigned_number "$cpufreq_max" ||
       [ "$cpufreq_min" -eq 0 ] || [ "$cpufreq_min" -gt "$cpufreq_max" ] ||
       [ -z "$cpufreq_governor" ] || [ -z "$cpufreq_governors" ]; then
        echo "Malformed policy snapshot at $cpufreq_policy"
        exit 1
    fi
    if [ "$cpufreq_governor" = userspace ]; then
        cpufreq_request=$(cat "$cpufreq_policy/scaling_setspeed") || exit 1
        is_unsigned_number "$cpufreq_request" || exit 1
    fi
    trap 'cpufreq_rc=$?
        trap - 0
        if ! cpufreq_restore_policy; then
            echo "Failed to restore $cpufreq_policy, saved state: $cpufreq_evidence" >&2
            cpufreq_rc=1
        fi
        exit "$cpufreq_rc"' 0
    trap 'exit 1' HUP INT TERM
    cpufreq_freqs=$(cat "$cpufreq_policy/scaling_available_frequencies" 2>/dev/null || true)
    case " $cpufreq_governors " in
        *" userspace "*)
            if [ -n "$cpufreq_freqs" ]; then
                cpufreq_selected=""
                for cpufreq_freq in $cpufreq_freqs; do
                    is_unsigned_number "$cpufreq_freq" && [ "$cpufreq_freq" -gt 0 ] || exit 1
                    [ "$cpufreq_freq" -ge "$cpufreq_min" ] || continue
                    [ "$cpufreq_freq" -le "$cpufreq_max" ] || continue
                    case " $cpufreq_selected " in
                        *" $cpufreq_freq "*)
                            continue
                            ;;
                    esac
                    cpufreq_selected="${cpufreq_selected:+$cpufreq_selected }$cpufreq_freq"
                done
                [ -n "$cpufreq_selected" ] || exit 4
                cpufreq_changed=1
                cpufreq_write "$cpufreq_policy/scaling_governor" userspace || exit 1
                for cpufreq_freq in $cpufreq_selected; do
                    cpufreq_set_limits "$cpufreq_policy" "$cpufreq_freq" "$cpufreq_freq" || exit 1
                    cpufreq_write "$cpufreq_policy/scaling_setspeed" "$cpufreq_freq" || exit 1
                    if [ "$cpufreq_mode" = load ]; then
                        run_pinned_cpu_workload "$cpufreq_cpu" 2 || exit 1
                    fi
                    cpufreq_attempt=0
                    while [ "$cpufreq_attempt" -lt 5 ]; do
                        cpufreq_seen=$(cat "$cpufreq_policy/scaling_cur_freq") || exit 1
                        is_unsigned_number "$cpufreq_seen" || exit 1
                        # Some drivers report measured rather than requested frequency.
                        if [ "$cpufreq_seen" -ge "$((cpufreq_freq * 95 / 100))" ] &&
                           [ "$cpufreq_seen" -le "$((cpufreq_freq * 105 / 100))" ]; then
                            break
                        fi
                        sleep 1
                        cpufreq_attempt=$((cpufreq_attempt + 1))
                    done
                    echo "requested_kHz=$cpufreq_freq observed_kHz=$cpufreq_seen"
                    if [ "$cpufreq_attempt" -ge 5 ]; then
                        echo "Requested frequency not observed, policy may be limited by driver/thermal constraints"
                        exit 1
                    fi
                    cpufreq_exercised=$((cpufreq_exercised + 1))
                done
                [ "$cpufreq_exercised" -gt 0 ] || exit 4
                echo "Validated $cpufreq_exercised frequency requests within original limits"
                exit 0
            fi
            ;;
    esac
    echo "Discrete userspace control unavailable, validating governor controls only"
    for cpufreq_target in $cpufreq_governors; do
        [ "$cpufreq_target" != "$cpufreq_governor" ] || continue
        [ "$cpufreq_target" != userspace ] || continue
        cpufreq_changed=1
        cpufreq_write "$cpufreq_policy/scaling_governor" "$cpufreq_target" || exit 1
        if [ "$cpufreq_mode" = load ]; then
            run_pinned_cpu_workload "$cpufreq_cpu" 2 || exit 1
            cpufreq_seen=$(cat "$cpufreq_policy/scaling_cur_freq") || exit 1
            is_unsigned_number "$cpufreq_seen" || exit 1
            [ "$cpufreq_seen" -gt 0 ] || exit 1
            echo "Governor workload observed_kHz=$cpufreq_seen, exact transition coverage is unavailable"
        fi
        echo "Governor transition validated: $cpufreq_governor -> $cpufreq_target"
        cpufreq_exercised=$((cpufreq_exercised + 1))
    done
    [ "$cpufreq_exercised" -gt 0 ] || exit 4
)

# cpufreq_khz_attr <policy-path> <attribute>
# Print a positive integer kHz attribute, return 1 otherwise.
cpufreq_khz_attr() {
    cka_val=$(cat "$1/$2" 2>/dev/null) || return 1
    is_unsigned_number "$cka_val" || return 1
    [ "$cka_val" -gt 0 ] || return 1
    printf '%s\n' "$cka_val"
}

# cpufreq_try_write <attribute-path> <value>
# Write that may be rejected, quietly. Return the write status.
cpufreq_try_write() {
    { printf '%s\n' "$2" >"$1"; } 2>/dev/null
}

# cpufreq_abi_check_policy <policy-path> <evidence-directory> <negative 0|1>
# Cross-check one policy's sysfs ABI (membership, limits, governor, table)
# and, when <negative> is 1, invalid writes. Return 0 PASS, 1 FAIL, 4 SKIP.
cpufreq_abi_check_policy() (
    cabi_policy=$1
    cabi_ev=$2
    cabi_neg=${3:-0}
    cabi_bad=0
    cabi_root=$(cpufreq_cpu_root)
    cabi_name=${cabi_policy##*/}
    cabi_note() {
        echo "ABI-FAIL $cabi_name: $1"
        cabi_bad=$((cabi_bad + 1))
    }
    [ -r "$cabi_policy/scaling_governor" ] || exit 4
    cabi_related=$(cat "$cabi_policy/related_cpus" 2>/dev/null)
    cabi_affected=$(cat "$cabi_policy/affected_cpus" 2>/dev/null)
    cabi_drv=$(cat "$cabi_policy/scaling_driver" 2>/dev/null)
    echo "policy=$cabi_name driver=${cabi_drv:-none} related=[$cabi_related] affected=[$cabi_affected]"
    [ -n "$cabi_related" ] || cabi_note "related_cpus empty"
    [ -n "$cabi_drv" ] || cabi_note "scaling_driver empty"
    for cabi_cpu in $cabi_affected; do
        case " $cabi_related " in
            *" $cabi_cpu "*) ;;
            *) cabi_note "affected cpu$cabi_cpu not in related_cpus" ;;
        esac
    done
    for cabi_cpu in $cabi_related; do
        is_unsigned_number "$cabi_cpu" || { cabi_note "non numeric CPU '$cabi_cpu'"; continue; }
        if [ "$(cat "$cabi_root/cpu$cabi_cpu/online" 2>/dev/null)" = 0 ]; then
            echo "cpu$cabi_cpu is offline, cpufreq link not expected, skipped"
            continue
        fi
        cabi_link=$(readlink -f "$cabi_root/cpu$cabi_cpu/cpufreq" 2>/dev/null)
        if [ -z "$cabi_link" ]; then
            cabi_note "cpu$cabi_cpu has no cpufreq link"
        elif [ "${cabi_link##*/}" != "$cabi_name" ]; then
            cabi_note "cpu$cabi_cpu cpufreq link resolves to ${cabi_link##*/}"
        fi
    done
    cabi_imin=$(cpufreq_khz_attr "$cabi_policy" cpuinfo_min_freq) || cabi_note "cpuinfo_min_freq invalid"
    cabi_imax=$(cpufreq_khz_attr "$cabi_policy" cpuinfo_max_freq) || cabi_note "cpuinfo_max_freq invalid"
    cabi_min=$(cpufreq_khz_attr "$cabi_policy" scaling_min_freq) || cabi_note "scaling_min_freq invalid"
    cabi_max=$(cpufreq_khz_attr "$cabi_policy" scaling_max_freq) || cabi_note "scaling_max_freq invalid"
    cabi_cur=$(cpufreq_khz_attr "$cabi_policy" scaling_cur_freq) || cabi_note "scaling_cur_freq invalid"
    cabi_gov=$(cat "$cabi_policy/scaling_governor")
    cabi_govs=$(cat "$cabi_policy/scaling_available_governors" 2>/dev/null)
    echo "cpuinfo=[$cabi_imin..$cabi_imax] scaling=[$cabi_min..$cabi_max] cur=$cabi_cur governor=$cabi_gov available=[$cabi_govs]"
    if [ -n "$cabi_imin" ] && [ -n "$cabi_imax" ] &&
       [ -n "$cabi_min" ] && [ -n "$cabi_max" ]; then
        [ "$cabi_imin" -le "$cabi_imax" ] || cabi_note "cpuinfo_min > cpuinfo_max"
        [ "$cabi_min" -le "$cabi_max" ] || cabi_note "scaling_min > scaling_max"
        [ "$cabi_min" -ge "$cabi_imin" ] || cabi_note "scaling_min below cpuinfo_min"
        [ "$cabi_max" -le "$cabi_imax" ] || cabi_note "scaling_max above cpuinfo_max"
        if [ -n "$cabi_cur" ]; then
            if [ "$cabi_cur" -lt "$((cabi_imin * 95 / 100))" ] ||
               [ "$cabi_cur" -gt "$((cabi_imax * 105 / 100))" ]; then
                cabi_note "scaling_cur_freq $cabi_cur outside cpuinfo range"
            fi
        fi
    fi
    case " $cabi_govs " in
        *" $cabi_gov "*) ;;
        *) cabi_note "governor '$cabi_gov' not in available governors" ;;
    esac
    if [ -r "$cabi_policy/scaling_available_frequencies" ]; then
        cabi_prev=0
        cabi_n=0
        cabi_flist=$(cat "$cabi_policy/scaling_available_frequencies")
        for cabi_f in $cabi_flist; do
            cabi_n=$((cabi_n + 1))
            if ! is_unsigned_number "$cabi_f" || [ "$cabi_f" -eq 0 ]; then
                cabi_note "frequency table entry '$cabi_f' invalid"
                continue
            fi
            [ -z "$cabi_imin" ] || [ "$cabi_f" -ge "$cabi_imin" ] || cabi_note "table $cabi_f below cpuinfo_min"
            [ -z "$cabi_imax" ] || [ "$cabi_f" -le "$cabi_imax" ] || cabi_note "table $cabi_f above cpuinfo_max"
            [ "$cabi_f" -ne "$cabi_prev" ] || cabi_note "duplicate table entry $cabi_f"
            cabi_prev=$cabi_f
        done
        [ "$cabi_n" -gt 0 ] || cabi_note "scaling_available_frequencies empty"
        echo "frequency table entries=$cabi_n"
    fi
    if [ "$cabi_neg" = 1 ] && [ "$cabi_bad" -eq 0 ]; then
        cabi_rc=0
        printf 'governor=%s min=%s max=%s\n' "$cabi_gov" "$cabi_min" "$cabi_max" >"$cabi_ev/original_state" || exit 1
        trap 'cabi_rc=$?
            trap - 0
            cpufreq_set_limits "$cabi_policy" "$cabi_min" "$cabi_max" || cabi_rc=1
            cpufreq_write "$cabi_policy/scaling_governor" "$cabi_gov" || cabi_rc=1
            exit "$cabi_rc"' 0
        trap 'exit 1' HUP INT TERM
        if cpufreq_try_write "$cabi_policy/scaling_governor" no_such_governor; then
            cabi_note "invalid governor name accepted"
        fi
        [ "$(cat "$cabi_policy/scaling_governor")" = "$cabi_gov" ] || cabi_note "governor changed by rejected write"
        if cpufreq_try_write "$cabi_policy/scaling_max_freq" notanumber; then
            cabi_note "non numeric scaling_max_freq accepted"
        fi
        [ "$(cat "$cabi_policy/scaling_max_freq")" = "$cabi_max" ] || cabi_note "scaling_max_freq changed by rejected write"
        # Out of range requests may be clamped or rejected, never inverted.
        cpufreq_try_write "$cabi_policy/scaling_max_freq" 1
        cabi_m1=$(cat "$cabi_policy/scaling_min_freq")
        cabi_x1=$(cat "$cabi_policy/scaling_max_freq")
        echo "after max=1 write: min=$cabi_m1 max=$cabi_x1"
        [ "$cabi_x1" -ge "$cabi_imin" ] || cabi_note "max=1 left scaling_max $cabi_x1 below cpuinfo_min"
        [ "$cabi_m1" -le "$cabi_x1" ] || cabi_note "max=1 inverted limits min=$cabi_m1 max=$cabi_x1"
        cpufreq_set_limits "$cabi_policy" "$cabi_min" "$cabi_max" || cabi_note "limits restore failed"
        cpufreq_try_write "$cabi_policy/scaling_min_freq" "$((cabi_imax * 2))"
        cabi_m2=$(cat "$cabi_policy/scaling_min_freq")
        cabi_x2=$(cat "$cabi_policy/scaling_max_freq")
        echo "after min=2*cpuinfo_max write: min=$cabi_m2 max=$cabi_x2"
        [ "$cabi_m2" -le "$cabi_imax" ] || cabi_note "min above cpuinfo_max accepted ($cabi_m2)"
        [ "$cabi_m2" -le "$cabi_x2" ] || cabi_note "inverted limits min=$cabi_m2 max=$cabi_x2"
        cpufreq_set_limits "$cabi_policy" "$cabi_min" "$cabi_max" || cabi_note "limits restore failed"
        [ "$(cat "$cabi_policy/scaling_min_freq")-$(cat "$cabi_policy/scaling_max_freq")" = "$cabi_min-$cabi_max" ] ||
            cabi_note "original limits not restored"
    fi
    [ "$cabi_bad" -eq 0 ]
)

# cpufreq_fd_count
# Print the number of open file descriptors of the current shell.
cpufreq_fd_count() {
    set -- "/proc/$$/fd"/*
    if [ -e "$1" ]; then
        echo "$#"
    else
        echo 0
    fi
}

# cpufreq_stress_policy <policy-path> <evidence-directory> <iterations>
# Cycle governors and pin table frequencies with readback per iteration,
# restoring state on exit. Return 0 PASS, 1 FAIL, 4 SKIP.
cpufreq_stress_policy() (
    csp_policy=$1
    csp_ev=$2
    csp_iters=$3
    csp_name=${csp_policy##*/}
    [ -r "$csp_policy/scaling_governor" ] || exit 4
    csp_gov=$(cat "$csp_policy/scaling_governor") || exit 1
    csp_govs=$(cat "$csp_policy/scaling_available_governors") || exit 1
    csp_min=$(cpufreq_khz_attr "$csp_policy" scaling_min_freq) || exit 1
    csp_max=$(cpufreq_khz_attr "$csp_policy" scaling_max_freq) || exit 1
    csp_members=$(cat "$csp_policy/related_cpus") || exit 1
    csp_freqs=""
    csp_flist=$(cat "$csp_policy/scaling_available_frequencies" 2>/dev/null || true)
    for csp_f in $csp_flist; do
        is_unsigned_number "$csp_f" || exit 1
        if [ "$csp_f" -lt "$csp_min" ] || [ "$csp_f" -gt "$csp_max" ]; then
            continue
        fi
        csp_freqs="${csp_freqs:+$csp_freqs
}$csp_f"
    done
    csp_targets=""
    for csp_g in $csp_govs; do
        [ "$csp_g" != userspace ] || continue
        csp_targets="$csp_targets $csp_g"
    done
    if [ -z "$csp_targets" ] && [ -z "$csp_freqs" ]; then
        echo "$csp_name: nothing to cycle (no governor besides userspace, no frequency table)"
        exit 4
    fi
    csp_rc=0
    printf 'governor=%s min=%s max=%s\n' "$csp_gov" "$csp_min" "$csp_max" >"$csp_ev/original_state" || exit 1
    trap 'csp_rc=$?
        trap - 0
        cpufreq_set_limits "$csp_policy" "$csp_min" "$csp_max" || csp_rc=1
        cpufreq_write "$csp_policy/scaling_governor" "$csp_gov" || csp_rc=1
        exit "$csp_rc"' 0
    trap 'exit 1' HUP INT TERM
    csp_nf=$(printf '%s\n' "$csp_freqs" | grep -c .)
    csp_fd0=$(cpufreq_fd_count)
    csp_mem0=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    echo "policy=$csp_name governors=[$csp_targets] freqs=$csp_nf iterations=$csp_iters fd0=$csp_fd0 memavail0_kB=$csp_mem0"
    echo "iter governor pin_kHz cur_kHz fds"
    csp_i=1
    while [ "$csp_i" -le "$csp_iters" ]; do
        csp_pin=""
        csp_g_used=$csp_gov
        for csp_g in $csp_targets; do
            cpufreq_write "$csp_policy/scaling_governor" "$csp_g" || {
                echo "FAIL iter=$csp_i: governor $csp_g not applied"
                exit 1
            }
            csp_g_used=$csp_g
        done
        if [ "$csp_nf" -gt 0 ]; then
            csp_k=$(( (csp_i - 1) % csp_nf + 1 ))
            csp_pin=$(printf '%s\n' "$csp_freqs" | sed -n "${csp_k}p")
            cpufreq_set_limits "$csp_policy" "$csp_pin" "$csp_pin" || {
                echo "FAIL iter=$csp_i: pin to $csp_pin kHz rejected or not read back"
                exit 1
            }
            csp_try=0
            csp_seen=0
            while [ "$csp_try" -lt 5 ]; do
                csp_seen=$(cat "$csp_policy/scaling_cur_freq") || exit 1
                is_unsigned_number "$csp_seen" || exit 1
                if [ "$csp_seen" -ge "$((csp_pin * 95 / 100))" ] &&
                   [ "$csp_seen" -le "$((csp_pin * 105 / 100))" ]; then
                    break
                fi
                sleep 1
                csp_try=$((csp_try + 1))
            done
            if [ "$csp_try" -ge 5 ]; then
                csp_hw=$(cat "$csp_policy/cpuinfo_cur_freq" 2>/dev/null || echo n/a)
                echo "evidence: scaling_cur_freq=$csp_seen cpuinfo_cur_freq=$csp_hw scaling_max_freq=$(cat "$csp_policy/scaling_max_freq" 2>/dev/null) cpuinfo_max_freq=$(cat "$csp_policy/cpuinfo_max_freq" 2>/dev/null)"
                if [ "$csp_seen" -gt 0 ] && [ "$csp_seen" -lt "$((csp_pin * 95 / 100))" ]; then
                    echo "FAIL iter=$csp_i: pinned $csp_pin kHz but cur_freq stayed $csp_seen, below the pin (hardware cap or throttling possible)"
                else
                    echo "FAIL iter=$csp_i: pinned $csp_pin kHz but cur_freq stayed $csp_seen, unrelated to the request"
                fi
                exit 1
            fi
            cpufreq_set_limits "$csp_policy" "$csp_min" "$csp_max" || {
                echo "FAIL iter=$csp_i: limits restore failed"
                exit 1
            }
        else
            csp_seen=$(cat "$csp_policy/scaling_cur_freq") || exit 1
        fi
        if [ "$(cat "$csp_policy/related_cpus")" != "$csp_members" ]; then
            echo "FAIL iter=$csp_i: policy membership changed"
            exit 1
        fi
        csp_fd=$(cpufreq_fd_count)
        echo "$csp_i $csp_g_used ${csp_pin:--} $csp_seen $csp_fd"
        if [ "$csp_fd" -gt "$((csp_fd0 + 4))" ]; then
            echo "FAIL iter=$csp_i: file descriptors grew from $csp_fd0 to $csp_fd"
            exit 1
        fi
        csp_i=$((csp_i + 1))
    done
    csp_mem1=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    echo "memavail1_kB=$csp_mem1"
    if [ -n "$csp_mem0" ] && [ -n "$csp_mem1" ] &&
       [ "$((csp_mem0 - csp_mem1))" -gt "${CPUFREQ_STRESS_MEM_KB:-20480}" ]; then
        echo "FAIL: MemAvailable fell $((csp_mem0 - csp_mem1)) kB over $csp_iters iterations"
        exit 1
    fi
    exit 0
)

# cpufreq_schedutil_attr <policy-path> <attribute>
# Print the path of the schedutil tunable <attribute> of a policy: the
# per-policy one (<policy>/schedutil/<attribute>), else the global one of a
# driver without CPUFREQ_HAVE_GOVERNOR_PER_POLICY
# (<policy>/../schedutil/<attribute>). The tunables exist only while
# schedutil governs the policy. Read-only. Returns 1, printing the
# per-policy path, when neither exists.
cpufreq_schedutil_attr() {
    if [ -e "$1/schedutil/$2" ] || [ ! -e "${1%/*}/schedutil/$2" ]; then
        printf '%s\n' "$1/schedutil/$2"
        [ -e "$1/schedutil/$2" ]
        return
    fi
    printf '%s\n' "${1%/*}/schedutil/$2"
}

# cpufreq_conc_worker <role> <policy-path> <result-file> <end-epoch> [hotplug-cpus] [go-file] [dwell-ms] [write-timeout-s] [limits-held]
# One client until <end-epoch>, roles gov, lim or rd, and in a hotplug run
# also hp (take [hotplug-cpus], space or comma separated, offline and back
# online, [dwell-ms] apart, default 100), rl (schedutil rate_limit_us
# writes) and st (cpufreq_stats reset and reads). With [hotplug-cpus] the
# policy is inactive whenever all its CPUs are offline, and the cpufreq core
# then answers every policy attribute with EBUSY (cpufreq.c show() and
# store()): such an answer is counted as busy instead of an error. The
# schedutil tunables directory of the rl role goes away whenever the
# governor exits, on a governor switch by a gov client or when the policy
# goes inactive (cpufreq_exit_governor() -> sugov_exit() ->
# gov_attr_set_put() drops its kobject): a write then fails with ENOENT
# (opened after the removal), ENODEV (kernfs, opened before it) or EACCES
# (the directory exists while its attribute is not yet created or already
# removed, and the O_CREAT open of the shell or dd finds no ->create in the
# kernfs directory: lookup_open() in fs/namei.c), counted as removed when
# running as root, and with EBUSY while the last policy detaches
# (governor_store() with usage_count 0), counted as busy; any other errno,
# or no accepted write at all, is an error. A hotplug write that does not
# return within [write-timeout-s] (default 20) is an error. The client
# starts once [go-file] exists, waiting up to 5 s for it, after reading the
# policy's limits. Writes "ops=<n> errors=<n> busy=<n> inactive=<n>
# start_cs=<cs> end_cs=<cs> max_hotplug_ms=<ms> removed=<n> first=<msg>"
# to the result file, inactive being the hp cycles that left the policy
# without an online CPU and the times /proc/uptime in 1/100 s.
# A non-empty [limits-held], the cpufreq cooling devices active when the
# run saved the policy, keeps the lim role from running: scaling_max_freq
# then reads their cap, not the user limit, so the limits must not be
# written. Return 0 clean, 1 error or no ops, 5 role not exercisable. An hp
# client brings its CPUs back online when it ends; nothing else is
# restored.
cpufreq_conc_worker() (
    ccw_role=$1
    ccw_policy=$2
    ccw_out=$3
    ccw_end=$4
    ccw_hp=$(printf '%s\n' "${5:-}" | tr ',' ' ')
    ccw_go=${6:-}
    ccw_dwell=${7:-100}
    ccw_wto=${8:-20}
    ccw_held=${9:-}
    ccw_errf="$ccw_out.err"
    ccw_ops=0
    ccw_err=0
    ccw_busy=0
    ccw_inactive=0
    ccw_removed=0
    ccw_uid=$(id -u 2>/dev/null || echo unknown)
    ccw_rl_ok=0
    ccw_maxms=0
    ccw_first=""
    ccw_imin=$(cpufreq_khz_attr "$ccw_policy" cpuinfo_min_freq) || exit 1
    ccw_imax=$(cpufreq_khz_attr "$ccw_policy" cpuinfo_max_freq) || exit 1
    ccw_max0=$(cpufreq_khz_attr "$ccw_policy" scaling_max_freq) || exit 1
    ccw_govs=$(cat "$ccw_policy/scaling_available_governors") || exit 1
    ccw_rel=$(cat "$ccw_policy/related_cpus") || exit 1
    ccw_flist=$(cat "$ccw_policy/scaling_available_frequencies" 2>/dev/null || true)
    ccw_pick=""
    for ccw_g in $ccw_govs; do
        [ "$ccw_g" != userspace ] || continue
        ccw_pick="$ccw_pick $ccw_g"
    done
    ccw_np=0
    for ccw_g in $ccw_pick; do ccw_np=$((ccw_np + 1)); done
    ccw_nf=0
    for ccw_f in $ccw_flist; do ccw_nf=$((ccw_nf + 1)); done
    ccw_skip=""
    case "$ccw_role" in
        gov) [ "$ccw_np" -ge 2 ] || ccw_skip="fewer than two non-userspace governors" ;;
        lim)
            if [ -n "$ccw_held" ]; then
                ccw_skip="cpufreq cooling $ccw_held held a cap when the policy was saved, its limits are not written"
            elif [ "$ccw_nf" -lt 2 ]; then
                ccw_skip="fewer than two table frequencies"
            fi
            ;;
        hp) [ -n "$ccw_hp" ] || ccw_skip="no hot-pluggable CPU of the policy" ;;
        rl) case " $ccw_govs " in *" schedutil "*) ;; *) ccw_skip="no schedutil governor" ;; esac ;;
        st) [ -d "$ccw_policy/stats" ] || ccw_skip="no cpufreq_stats (CONFIG_CPU_FREQ_STAT)" ;;
    esac
    if [ -n "$ccw_skip" ]; then
        echo "ops=0 errors=0 first=not exercised: $ccw_skip" >"$ccw_out"
        exit 5
    fi
    ccw_bad() {
        ccw_err=$((ccw_err + 1))
        [ -n "$ccw_first" ] || ccw_first=$1
    }
    # ccw_note <errno-text> <message>: an EBUSY answer while a hotplug client
    # may hold the policy inactive is busy, anything else an error.
    ccw_note() {
        if [ -n "$ccw_hp" ] && [ "$1" = "Device or resource busy" ]; then
            ccw_busy=$((ccw_busy + 1))
            return 0
        fi
        ccw_bad "$2${1:+ ($1)}"
    }
    # ccw_hotplug <0|1>: write all hotplug CPUs of the policy with
    # cpu_hotplug_timed_write_list; an offline refused with EBUSY is busy.
    ccw_hotplug() {
        ccw_rc=0
        ccw_line=$(cpu_hotplug_timed_write_list "$1" "$ccw_hp" "$ccw_out" "$ccw_wto") || ccw_rc=$?
        ccw_n=$(printf '%s\n' "$ccw_line" | sed -n 's/^writes=\([0-9]*\).*/\1/p')
        ccw_b=$(printf '%s\n' "$ccw_line" | sed -n 's/.* busy=\([0-9]*\).*/\1/p')
        ccw_ms=$(printf '%s\n' "$ccw_line" | sed -n 's/.* max_ms=\([0-9]*\).*/\1/p')
        ccw_ops=$((ccw_ops + ${ccw_n:-0}))
        ccw_busy=$((ccw_busy + ${ccw_b:-0}))
        [ "${ccw_ms:-0}" -le "$ccw_maxms" ] || ccw_maxms=$ccw_ms
        case "$ccw_rc" in
            0|3) ;;
            *) ccw_bad "$(printf '%s\n' "$ccw_line" | sed -n 's/.* failed=//p')" ;;
        esac
    }
    if [ "$ccw_role" = hp ]; then
        ccw_x=0
        trap 'ccw_x=$?
            trap - 0
            for ccw_c in $ccw_hp; do
                [ "$(cpu_hotplug_read_state "$ccw_c")" = 1 ] || cpu_hotplug_restore_best_effort "$ccw_c"
            done
            exit "$ccw_x"' 0
        trap 'exit 1' HUP INT TERM
    fi
    ccw_dwell_s=$(awk -v ms="$ccw_dwell" 'BEGIN { printf "%.3f", ms / 1000 }')
    if [ -n "$ccw_go" ]; then
        ccw_w=0
        while [ ! -e "$ccw_go" ] && [ "$ccw_w" -lt 100 ]; do
            sleep 0.05 2>/dev/null || sleep 1
            ccw_w=$((ccw_w + 1))
        done
    fi
    ccw_start=$(awk '{ printf "%d", $1 * 100 }' /proc/uptime 2>/dev/null)
    while [ "$(date +%s)" -lt "$ccw_end" ]; do
        case "$ccw_role" in
            gov)
                for ccw_g in $ccw_pick; do
                    # Two writers share the policy, so readback may show the
                    # other writer's value: only the write status is asserted.
                    sysfs_attr_write "$ccw_policy/scaling_governor" "$ccw_g" "$ccw_errf" ||
                        ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "governor $ccw_g write rejected"
                    ccw_ops=$((ccw_ops + 1))
                done
                ;;
            lim)
                for ccw_f in $ccw_flist; do
                    ccw_min=$(cat "$ccw_policy/scaling_min_freq" 2>/dev/null)
                    if ! is_unsigned_number "$ccw_min"; then
                        [ -z "$ccw_hp" ] || ccw_busy=$((ccw_busy + 1))
                        continue
                    fi
                    if [ "$ccw_f" -ge "$ccw_min" ] && [ "$ccw_f" -le "$ccw_max0" ]; then
                        sysfs_attr_write "$ccw_policy/scaling_max_freq" "$ccw_f" "$ccw_errf" ||
                            ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "scaling_max_freq=$ccw_f rejected"
                        ccw_ops=$((ccw_ops + 1))
                    fi
                done
                sysfs_attr_write "$ccw_policy/scaling_max_freq" "$ccw_max0" "$ccw_errf" ||
                    ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "scaling_max_freq restore rejected"
                ccw_ops=$((ccw_ops + 1))
                ;;
            rd)
                for ccw_a in scaling_cur_freq scaling_max_freq scaling_governor; do
                    ccw_ops=$((ccw_ops + 1))
                    if ! ccw_v=$(sysfs_attr_read_error "$ccw_policy/$ccw_a" "$ccw_errf"); then
                        ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "$ccw_a read failed"
                        continue
                    fi
                    case "$ccw_a" in
                        scaling_cur_freq)
                            if ! is_unsigned_number "$ccw_v" || [ "$ccw_v" -lt "$((ccw_imin * 95 / 100))" ] || [ "$ccw_v" -gt "$((ccw_imax * 105 / 100))" ]; then
                                ccw_bad "scaling_cur_freq read '$ccw_v' outside $ccw_imin..$ccw_imax"
                            fi
                            ;;
                        scaling_max_freq)
                            if ! is_unsigned_number "$ccw_v" || [ "$ccw_v" -lt "$ccw_imin" ] || [ "$ccw_v" -gt "$ccw_imax" ]; then
                                ccw_bad "scaling_max_freq read '$ccw_v' outside $ccw_imin..$ccw_imax"
                            fi
                            ;;
                        *)
                            case " $ccw_govs " in
                                *" $ccw_v "*) ;;
                                *) ccw_bad "scaling_governor read '$ccw_v' not an available governor" ;;
                            esac
                            ;;
                    esac
                done
                ;;
            hp)
                ccw_hotplug 0
                ccw_left=0
                for ccw_c in $ccw_rel; do
                    [ "$(cpu_hotplug_read_state "$ccw_c")" = 0 ] || ccw_left=1
                done
                [ "$ccw_left" -eq 1 ] || ccw_inactive=$((ccw_inactive + 1))
                sleep "$ccw_dwell_s" 2>/dev/null || sleep 1
                ccw_hotplug 1
                sleep "$ccw_dwell_s" 2>/dev/null || sleep 1
                ;;
            rl)
                for ccw_v in 0 500 2000 10000; do
                    ccw_ops=$((ccw_ops + 1))
                    ccw_rl=$(cpufreq_schedutil_attr "$ccw_policy" rate_limit_us) || :
                    if sysfs_attr_write "$ccw_rl" "$ccw_v" "$ccw_errf"; then
                        ccw_rl_ok=$((ccw_rl_ok + 1))
                        continue
                    fi
                    # The errno, not a later existence check: the governor
                    # may be back by then.
                    # EACCES for root is the O_CREAT open of an attribute
                    # missing from the tunables directory while the kobject
                    # is created or torn down; the post-restore readback
                    # still FAILs a tunable that stays unwritable.
                    case "$(cat "$ccw_errf" 2>/dev/null)" in
                        "No such file or directory" | "No such device") ccw_removed=$((ccw_removed + 1)) ;;
                        "Permission denied") if [ "$ccw_uid" = 0 ]; then ccw_removed=$((ccw_removed + 1)); else ccw_bad "rate_limit_us=$ccw_v rejected (Permission denied, not running as root)"; fi ;;
                        "Device or resource busy") ccw_busy=$((ccw_busy + 1)) ;;
                        *) ccw_bad "rate_limit_us=$ccw_v rejected ($(cat "$ccw_errf" 2>/dev/null))" ;;
                    esac
                done
                ;;
            st)
                ccw_ops=$((ccw_ops + 1))
                sysfs_attr_write "$ccw_policy/stats/reset" 1 "$ccw_errf" ||
                    ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "stats/reset write rejected"
                for ccw_a in total_trans time_in_state trans_table; do
                    ccw_ops=$((ccw_ops + 1))
                    if ! ccw_v=$(sysfs_attr_read_error "$ccw_policy/stats/$ccw_a" "$ccw_errf"); then
                        # trans_table fails with EFBIG once it exceeds a page.
                        [ "$ccw_a" = trans_table ] && [ "$(cat "$ccw_errf" 2>/dev/null)" = "File too large" ] && continue
                        ccw_note "$(cat "$ccw_errf" 2>/dev/null)" "stats/$ccw_a read failed"
                        continue
                    fi
                    if [ "$ccw_a" = total_trans ] && ! is_unsigned_number "$ccw_v"; then
                        ccw_bad "stats/total_trans read '$ccw_v', not a count"
                    fi
                done
                ;;
        esac
    done
    ccw_stop=$(awk '{ printf "%d", $1 * 100 }' /proc/uptime 2>/dev/null)
    if [ "$ccw_role" = rl ] && [ "$ccw_ops" -gt 0 ] && [ "$ccw_rl_ok" -eq 0 ]; then
        ccw_bad "no rate_limit_us write was accepted in $ccw_ops attempts ($ccw_removed with the tunable removed, $ccw_busy busy)"
    fi
    echo "ops=$ccw_ops errors=$ccw_err busy=$ccw_busy inactive=$ccw_inactive start_cs=${ccw_start:-0} end_cs=${ccw_stop:-0} max_hotplug_ms=$ccw_maxms removed=$ccw_removed first=$ccw_first" >"$ccw_out"
    if [ "$ccw_ops" -eq 0 ]; then
        echo "no operation completed before the end time" >>"$ccw_out"
        exit 1
    fi
    [ "$ccw_err" -eq 0 ]
)

# cpufreq_concurrency_run <evidence-directory> <duration-seconds> <loaders> [hotplug-dwell-ms] [write-timeout-s]
# Overlap per policy governor, limit and reader clients plus busy loops, wait
# for every PID and restore. The clients of a policy are the roles of
# CPUFREQ_CONC_ROLES (default "gov gov lim rd rd"), see cpufreq_conc_worker.
# They start together once all are running and stop at a shared deadline.
# [hotplug-dwell-ms] makes it a hotplug run: an hp role of a policy takes
# its online, hot-pluggable CPUs other than CPU0 (cpufreq_policy_hotplug_cpus,
# saved in <policy>.hp) offline and online with that dwell, and every client
# of that policy accepts the EBUSY of an inactive policy. Those CPUs are
# brought back online before the limits, the governor and a schedutil
# rate_limit_us saved before the run (<policy>.rl) are restored; a policy
# that runs schedutil after the restore but has no rate_limit_us, or does
# not read the saved value back, prints a FAIL line. When the roles have
# an rl client but no gov client, a policy not on schedutil is switched to
# it before the clients start, so the tunables the rl client writes exist;
# its saved governor is restored. Each
# policy is saved with cpufreq_policy_save in <evidence-directory>/save and
# restored with cpufreq_saved_policies_restore, which writes a limit back
# only while it reads a value the run left there. Before the clients start,
# the user maximum of each policy is set to cpuinfo_max_freq and checked
# with cpufreq_policy_saved_max_check, so a firmware cap held at the save is
# not restored as the user limit. A policy with an active cpufreq cooling
# device at the save gets no lim client and none of its limits is
# restored, only its governor, since its scaling_max_freq reads the
# cooling cap, not the user limit.
# Return 0 PASS, 1 FAIL, 4 SKIP (<2 governors).
cpufreq_concurrency_run() (
    ccr_ev=$1
    ccr_dur=$2
    ccr_loaders=$3
    ccr_dwell=${4:-}
    ccr_wto=${5:-20}
    ccr_list=""
    ccr_pids=""
    ccr_lpids=""
    ccr_bad=0
    ccr_k=0
    ccr_skipped=0
    for ccr_p in "$(cpufreq_cpu_root)"/cpufreq/policy*; do
        [ -d "$ccr_p" ] || continue
        [ -r "$ccr_p/scaling_governor" ] || continue
        ccr_g=$(cat "$ccr_p/scaling_available_governors") || exit 1
        ccr_n=0
        for ccr_x in $ccr_g; do
            [ "$ccr_x" = userspace ] || ccr_n=$((ccr_n + 1))
        done
        [ "$ccr_n" -ge 2 ] || continue
        ccr_name=${ccr_p##*/}
        cpufreq_policy_save "$ccr_p" "$ccr_ev/save/$ccr_name" >/dev/null || exit 1
        if [ -f "$ccr_ev/save/$ccr_name/cooling" ]; then
            # No lim client, and scaling_max_freq reads the cooling cap:
            # no limit is restored, only the governor.
            cpufreq_policy_written "$ccr_ev/save/$ccr_name" "" "" || exit 1
        else
            # Governor clients change the governor, lim clients the user
            # maximum, to a table frequency or back to the one they read
            # when they start; the run first sets it to cpuinfo_max_freq.
            cpufreq_policy_written "$ccr_ev/save/$ccr_name" "" \
                "$(cat "$ccr_p/scaling_max_freq") $(cat "$ccr_p/cpuinfo_max_freq") $(cat "$ccr_p/scaling_available_frequencies" 2>/dev/null)" || exit 1
        fi
        rm -f "$ccr_ev/$ccr_name.hp" "$ccr_ev/$ccr_name.rl"
        if [ -n "$ccr_dwell" ]; then
            cpufreq_policy_hotplug_cpus "$ccr_p" >"$ccr_ev/$ccr_name.hp" 2>/dev/null || [ "$?" -eq 1 ] || : >"$ccr_ev/$ccr_name.hp"
        fi
        ccr_list="$ccr_list $ccr_p"
    done
    [ -n "$ccr_list" ] || exit 4
    ccr_rc=0
    # ccr_online: bring back every CPU a hotplug client of the run owns.
    ccr_online() {
        for ccr_p in $ccr_list; do
            [ -s "$ccr_ev/${ccr_p##*/}.hp" ] || continue
            # shellcheck disable=SC2013 # One line of CPU numbers.
            for ccr_c in $(cat "$ccr_ev/${ccr_p##*/}.hp"); do
                [ "$(cpu_hotplug_read_state "$ccr_c")" = 1 ] || cpu_hotplug_restore_best_effort "$ccr_c"
                [ "$(cpu_hotplug_read_state "$ccr_c")" = 1 ] || {
                    echo "FAIL CPU$ccr_c could not be brought back online"
                    ccr_rc=1
                }
            done
        done
    }
    # ccr_restore: stop loaders and restore every policy to its saved state.
    ccr_restore() {
        for ccr_e in $ccr_pids; do
            kill "${ccr_e%%:*}" 2>/dev/null
            wait "${ccr_e%%:*}" 2>/dev/null
        done
        ccr_pids=""
        for ccr_lp in $ccr_lpids; do
            kill "$ccr_lp" 2>/dev/null
            wait "$ccr_lp" 2>/dev/null
        done
        ccr_lpids=""
        [ -z "$ccr_dwell" ] || ccr_online
        cpufreq_saved_policies_restore "$ccr_ev/save" || ccr_rc=1
        # A policy back on schedutil must have its tunables again, and the
        # saved rate_limit_us must read back once written (checked once,
        # the exit trap restores again).
        if [ -z "$ccr_rl_done" ]; then
            for ccr_p in $ccr_list; do
                [ -s "$ccr_ev/${ccr_p##*/}.rl" ] || continue
                [ "$(cat "$ccr_p/scaling_governor" 2>/dev/null)" = schedutil ] || continue
                ccr_v=$(cat "$ccr_ev/${ccr_p##*/}.rl")
                if ! ccr_rlp=$(cpufreq_schedutil_attr "$ccr_p" rate_limit_us); then
                    echo "FAIL ${ccr_p##*/} runs schedutil after the race but its tunables directory is gone ($ccr_rlp missing), rate_limit_us $ccr_v was not restored"
                    ccr_rc=1
                elif ! cpufreq_write "$ccr_rlp" "$ccr_v"; then
                    echo "FAIL ${ccr_p##*/} rate_limit_us $ccr_v could not be written back to $ccr_rlp (reads '$(cat "$ccr_rlp" 2>/dev/null)')"
                    ccr_rc=1
                fi
            done
        fi
        ccr_rl_done=1
    }
    ccr_rl_done=""
    trap 'ccr_restore; trap - 0; exit "$ccr_rc"' 0
    trap 'ccr_rc=1; exit 1' HUP INT TERM
    ccr_roles=${CPUFREQ_CONC_ROLES:-gov gov lim rd rd}
    case " $ccr_roles " in
        *" rl "*)
            for ccr_p in $ccr_list; do
                ccr_name=${ccr_p##*/}
                ccr_g=$(cat "$ccr_p/scaling_governor" 2>/dev/null)
                # Without a gov client nothing selects schedutil, and its
                # tunables exist only under it: select it for the rl client.
                # The saved governor is restored at the end.
                case " $ccr_roles :: $(cat "$ccr_p/scaling_available_governors") " in
                    *" gov "*) ;;
                    *" schedutil "*)
                        if [ "$ccr_g" != schedutil ]; then
                            if cpufreq_write "$ccr_p/scaling_governor" schedutil; then
                                echo "$ccr_name governor $ccr_g -> schedutil for the rl client, no gov client in the roles"
                            else
                                echo "FAIL $ccr_name schedutil could not be selected for the rl client (scaling_governor reads '$(cat "$ccr_p/scaling_governor" 2>/dev/null)')"
                                ccr_rc=1
                                exit 1
                            fi
                        fi
                        ;;
                esac
                cat "$(cpufreq_schedutil_attr "$ccr_p" rate_limit_us)" >"$ccr_ev/$ccr_name.rl" 2>/dev/null || rm -f "$ccr_ev/$ccr_name.rl"
            done
            ;;
    esac
    # A saved maximum below cpuinfo_max_freq that still holds with the user
    # limit at the top is a firmware cap, not the user limit: it must not
    # be restored as one.
    for ccr_p in $ccr_list; do
        ccr_name=${ccr_p##*/}
        [ ! -f "$ccr_ev/save/$ccr_name/cooling" ] || continue
        cpufreq_write "$ccr_p/scaling_max_freq" "$(cat "$ccr_p/cpuinfo_max_freq")" || {
            ccr_rc=1
            exit 1
        }
        cpufreq_policy_saved_max_check "$ccr_ev/save/$ccr_name" || true
    done
    ccr_go="$ccr_ev/go"
    rm -f "$ccr_go"
    ccr_end=$(( $(date +%s) + ccr_dur ))
    ccr_i=0
    while [ "$ccr_i" -lt "$ccr_loaders" ]; do
        ( while [ "$(date +%s)" -lt "$ccr_end" ]; do :; done ) &
        ccr_lpids="$ccr_lpids $!"
        ccr_i=$((ccr_i + 1))
    done
    ccr_hpdesc=""
    for ccr_p in $ccr_list; do
        [ -s "$ccr_ev/${ccr_p##*/}.hp" ] && ccr_hpdesc="$ccr_hpdesc ${ccr_p##*/}:$(tr ' ' ',' <"$ccr_ev/${ccr_p##*/}.hp")"
    done
    echo "concurrency policies=[$ccr_list ] duration=${ccr_dur}s loaders=$ccr_loaders${ccr_dwell:+ hotplug=[$ccr_hpdesc ] dwell_ms=$ccr_dwell write_timeout_s=$ccr_wto}"
    for ccr_p in $ccr_list; do
        ccr_name=${ccr_p##*/}
        ccr_hp=""
        [ -z "$ccr_dwell" ] || ccr_hp=$(cat "$ccr_ev/$ccr_name.hp" 2>/dev/null)
        for ccr_role in $ccr_roles; do
            ccr_k=$((ccr_k + 1))
            ccr_tag="$ccr_name.$ccr_role.$ccr_k"
            cpufreq_conc_worker "$ccr_role" "$ccr_p" "$ccr_ev/$ccr_tag.res" "$ccr_end" "$ccr_hp" "$ccr_go" "${ccr_dwell:-100}" "$ccr_wto" \
                "$(cat "$ccr_ev/save/$ccr_name/cooling" 2>/dev/null)" &
            ccr_pids="$ccr_pids $!:$ccr_tag"
        done
    done
    : >"$ccr_go"
    for ccr_e in $ccr_pids; do
        wait "${ccr_e%%:*}"
        ccr_wrc=$?
        ccr_tag=${ccr_e#*:}
        echo "client=$ccr_tag rc=$ccr_wrc $(cat "$ccr_ev/$ccr_tag.res" 2>/dev/null || echo 'no result file')"
        if [ "$ccr_wrc" -eq 5 ]; then
            ccr_skipped=$((ccr_skipped + 1))
        elif [ "$ccr_wrc" -ne 0 ]; then
            ccr_bad=$((ccr_bad + 1))
        fi
    done
    # Contention outcome: every policy still holds a valid governor.
    ccr_pids=""
    echo "roles_not_exercised=$ccr_skipped"
    [ -z "$ccr_dwell" ] || ccr_online
    for ccr_p in $ccr_list; do
        ccr_g=$(cat "$ccr_p/scaling_governor")
        ccr_av=$(cat "$ccr_p/scaling_available_governors")
        case " $ccr_av " in
            *" $ccr_g "*) echo "${ccr_p##*/} final governor=$ccr_g" ;;
            *) echo "FAIL ${ccr_p##*/}: final governor '$ccr_g' invalid"; ccr_bad=$((ccr_bad + 1)) ;;
        esac
    done
    ccr_restore
    echo "failed_clients=$ccr_bad restore_rc=$ccr_rc"
    [ "$ccr_bad" -eq 0 ] || ccr_rc=1
    exit "$ccr_rc"
)

# cpufreq_policy_lmh_irq_name <policy-path>
# Print the name of the Limits Management hardware (LMh) throttle interrupt
# that qcom-cpufreq-hw requests for the policy, "dcvsh-irq-<policy CPU>",
# when interrupt_action_total finds it for a CPU of the policy. With that
# interrupt the driver's ->get(), and so cpuinfo_cur_freq, reads the
# hardware's current vote, which LMh holds below the request while it
# throttles. Read-only. Returns 1 when the policy has no such interrupt.
cpufreq_policy_lmh_irq_name() {
    cplin_related=$(cat "$1/related_cpus" 2>/dev/null) || return 1
    for cplin_cpu in $cplin_related; do
        if interrupt_action_total "dcvsh-irq-$cplin_cpu" >/dev/null 2>&1; then
            printf 'dcvsh-irq-%s\n' "$cplin_cpu"
            return 0
        fi
    done
    return 1
}

# cpufreq_policy_cur_source <policy-path>
# Print the attribute that reports the policy's current frequency and what
# it reflects, as "<attribute> <measured> <evidence>", where <measured> is
# hw_vote when the value comes from the hardware or firmware and
# request_path when it is the request read back:
#   cpuinfo_cur_freq hw_vote lmh_current_vote(<irq>)  qcom-cpufreq-hw with
#                                       LMh: the hardware's current vote
#   cpuinfo_cur_freq request_path perf_state_readback(no_dcvsh_irq)
#                                       qcom-cpufreq-hw without LMh: the
#                                       requested LUT index read back
#   cpuinfo_cur_freq hw_vote driver_get(<driver>)  another driver's ->get()
#   scaling_cur_freq request_path <why cpuinfo_cur_freq is not usable>
# cpuinfo_cur_freq is root-only (0400) and reads "<unknown>" when ->get()
# returns 0. Reading it once here is the only side effect: when it differs
# from the frequency the core last set, the core resynchronizes to it.
cpufreq_policy_cur_source() {
    cpcs_drv=$(cat "$1/scaling_driver" 2>/dev/null)
    if [ ! -e "$1/cpuinfo_cur_freq" ]; then
        printf 'scaling_cur_freq request_path cpuinfo_cur_freq_absent(driver=%s)\n' "${cpcs_drv:-unknown}"
        return 0
    fi
    if ! cpcs_val=$(cat "$1/cpuinfo_cur_freq" 2>/dev/null); then
        printf 'scaling_cur_freq request_path cpuinfo_cur_freq_unreadable(uid=%s)\n' "$(id -u 2>/dev/null)"
        return 0
    fi
    if ! is_unsigned_number "$cpcs_val" || [ "$cpcs_val" -eq 0 ]; then
        printf 'scaling_cur_freq request_path cpuinfo_cur_freq_reads(%s)\n' "$(printf '%s' "$cpcs_val" | tr -c 'A-Za-z0-9<>' '_')"
        return 0
    fi
    case "$cpcs_drv" in
        qcom-cpufreq-hw)
            if cpcs_lmh=$(cpufreq_policy_lmh_irq_name "$1"); then
                printf 'cpuinfo_cur_freq hw_vote lmh_current_vote(%s)\n' "$cpcs_lmh"
            else
                printf 'cpuinfo_cur_freq request_path perf_state_readback(no_dcvsh_irq)\n'
            fi
            ;;
        *)
            printf 'cpuinfo_cur_freq hw_vote driver_get(%s)\n' "${cpcs_drv:-unknown}"
            ;;
    esac
}

# cpufreq_policy_cooling_devices <policy-path>
# Print the sysfs directory of every thermal cooling device of type
# "cpufreq-cpuN" for a CPU of the policy, one per line. cpufreq_cooling
# names its device after a CPU of the policy ("cpufreq-" and the CPU device
# name) and caps the policy through a freq QoS maximum request, which
# scaling_max_freq includes. The thermal class root is CPUFREQ_THERMAL_ROOT
# when set. Read-only. Returns 1 when the policy has none.
cpufreq_policy_cooling_devices() {
    cpcd_rel=$(cat "$1/related_cpus" 2>/dev/null)
    cpcd_rc=1
    for cpcd_dev in "${CPUFREQ_THERMAL_ROOT:-/sys/class/thermal}"/cooling_device*; do
        [ -r "$cpcd_dev/type" ] || continue
        cpcd_type=$(cat "$cpcd_dev/type" 2>/dev/null)
        case "$cpcd_type" in
            cpufreq-cpu*) ;;
            *) continue ;;
        esac
        case " $cpcd_rel " in
            *" ${cpcd_type#cpufreq-cpu} "*) ;;
            *) continue ;;
        esac
        printf '%s\n' "$cpcd_dev"
        cpcd_rc=0
    done
    return "$cpcd_rc"
}

# cpufreq_policy_cooling_active <policy-path>
# Print "<cooling_device>:<cur_state>/<max_state>", comma separated, for each
# cpufreq cooling device of the policy (cpufreq_policy_cooling_devices) whose
# cur_state is above 0. Each one holds a freq QoS cap on the policy, so
# scaling_max_freq can read below the user limit while it is active.
# Read-only. Returns 0 when one is active, 1 otherwise.
cpufreq_policy_cooling_active() {
    cpca_devs=$(cpufreq_policy_cooling_devices "$1") || return 1
    cpca_list=""
    while IFS= read -r cpca_dev; do
        cpca_cur=$(cat "$cpca_dev/cur_state" 2>/dev/null)
        if ! is_unsigned_number "$cpca_cur" || [ "$cpca_cur" -eq 0 ]; then
            continue
        fi
        cpca_list="${cpca_list:+$cpca_list,}${cpca_dev##*/}:$cpca_cur/$(cat "$cpca_dev/max_state" 2>/dev/null)"
    done <<EOF
$cpca_devs
EOF
    [ -n "$cpca_list" ] || return 1
    printf '%s\n' "$cpca_list"
}

# cpufreq_policy_cooling_cap_khz <policy-path>
# Print the kHz cap that the active cpufreq cooling devices of the policy
# (cpufreq_policy_cooling_active) hold on it: the lowest, over the devices,
# of the frequency <cur_state> entries below the top of the policy's
# frequency table, as cpufreq_cooling's get_state_freq indexes its table or
# energy model. The table is scaling_available_frequencies with
# scaling_boost_frequencies; when the boost entries change the result, the
# cap without them follows, space separated. Read-only. Returns 1 when no
# cooling device is active, the table is unreadable or a state lies beyond
# it.
cpufreq_policy_cooling_cap_khz() {
    cpcc_devs=$(cpufreq_policy_cooling_devices "$1") || return 1
    cpcc_avail=$(cat "$1/scaling_available_frequencies" 2>/dev/null) || return 1
    cpcc_boost=$(cat "$1/scaling_boost_frequencies" 2>/dev/null) || cpcc_boost=""
    cpcc_states=""
    while IFS= read -r cpcc_dev; do
        cpcc_cur=$(cat "$cpcc_dev/cur_state" 2>/dev/null)
        if ! is_unsigned_number "$cpcc_cur" || [ "$cpcc_cur" -eq 0 ]; then
            continue
        fi
        cpcc_states="$cpcc_states $cpcc_cur"
    done <<EOF
$cpcc_devs
EOF
    [ -n "$cpcc_states" ] || return 1
    cpcc_out=$(awk -v avail="$cpcc_avail" -v boost="$cpcc_boost" -v states="$cpcc_states" '
        function cap(list,   n, w, i, j, m, t, u, seen, k, s, lo, x) {
            n = split(list, w, " ")
            m = 0
            for (i = 1; i <= n; i++) {
                if (w[i] !~ /^[0-9]+$/ || (w[i] in seen)) continue
                seen[w[i]] = 1
                x = w[i] + 0
                for (j = m; j >= 1 && t[j] < x; j--) t[j + 1] = t[j]
                t[j + 1] = x
                m++
            }
            if (m == 0) return ""
            k = split(states, u, " ")
            lo = ""
            for (i = 1; i <= k; i++) {
                s = u[i] + 0
                if (s + 1 > m) return ""
                if (lo == "" || t[s + 1] < lo) lo = t[s + 1]
            }
            return lo
        }
        BEGIN {
            a = cap(avail " " boost)
            b = cap(avail)
            out = a
            if (b != "" && b != a) out = (out == "" ? b : out " " b)
            print out
        }')
    [ -n "$cpcc_out" ] || return 1
    printf '%s\n' "$cpcc_out"
}

# cpufreq_policy_request_held <policy-path> <requested-kHz>
# Print what holds a userspace request below <requested-kHz>: the active
# cpufreq cooling devices of the policy (cpufreq_policy_cooling_active),
# whose freq QoS maximum caps the policy, and scaling_max_freq when it
# reads below the request, as "cooling=<list> scaling_max_freq=<kHz>",
# either part omitted when it does not apply. LMh throttling does not
# change scaling_max_freq and is not reported here, see
# cpufreq_policy_cur_source. Read-only. Returns 0 when something holds the
# request, 1 otherwise.
cpufreq_policy_request_held() {
    cprh_held=""
    if cprh_cool=$(cpufreq_policy_cooling_active "$1"); then
        cprh_held="cooling=$cprh_cool"
    fi
    cprh_max=$(cat "$1/scaling_max_freq" 2>/dev/null) || cprh_max=""
    if is_unsigned_number "$cprh_max" && is_unsigned_number "$2" &&
        [ "$cprh_max" -lt "$2" ]; then
        cprh_held="${cprh_held:+$cprh_held }scaling_max_freq=$cprh_max"
    fi
    [ -n "$cprh_held" ] || return 1
    printf '%s\n' "$cprh_held"
}

# cpufreq_select_policies [<policy-names>]
# Print the CPUFreq policies to measure as one space-separated line: every
# policy under cpufreq_cpu_root with a readable scaling_governor, or the
# names in the space-separated <policy-names>, which must all be present.
# Returns 0 with the list, 1 with a FAIL reason and 4 with a SKIP reason on
# stdout: no policy while the devicetree declares DVFS, or a name that is
# not a policy, is a FAIL; no policy and no DVFS declaration is a SKIP.
cpufreq_select_policies() {
    csp_root=$(cpufreq_cpu_root)
    csp_all=""
    for csp_dir in "$csp_root"/cpufreq/policy*; do
        [ -r "$csp_dir/scaling_governor" ] || continue
        csp_all="$csp_all ${csp_dir##*/}"
    done
    if [ -z "$csp_all" ]; then
        if csp_dt=$(cpufreq_dt_expected_cpu); then
            printf 'No CPUFreq policy registered, but devicetree %s declares DVFS (%s), the cpufreq driver is missing or did not probe\n' "${csp_dt%% *}" "${csp_dt#* }"
            return 1
        fi
        printf 'No CPUFreq policy under %s/cpufreq and no devicetree DVFS declaration, CPUFreq is absent on this image\n' "$csp_root"
        return 4
    fi
    [ -n "${1:-}" ] || {
        printf '%s\n' "${csp_all# }"
        return 0
    }
    for csp_name in $1; do
        case " $csp_all " in
            *" $csp_name "*) ;;
            *)
                printf '%s is not a CPUFreq policy here (present:%s)\n' "$csp_name" "$csp_all"
                return 1
                ;;
        esac
    done
    printf '%s\n' "$1"
}

# cpufreq_policy_snapshot <policy-path> <evidence-directory>
# Save the policy's governor, userspace request and limits in the variables
# cpufreq_restore_policy_logged reads (cpufreq_policy, cpufreq_governor,
# cpufreq_request, cpufreq_min, cpufreq_max), clear cpufreq_changed and the
# record of written limits (cpufreq_written_min, cpufreq_written_max,
# cpufreq_limits_log, cpufreq_limits_targets), and keep
# <evidence-directory> for the restore's write errors. The caller sets
# cpufreq_changed=1 just before its first write, and records the limits it
# writes. scaling_max_freq reads policy->max, which includes every freq QoS
# maximum, a cpufreq cooling device's cap among them: a caller that writes
# the limits checks cpufreq_policy_cooling_active after the snapshot, since
# writing a capped snapshot back would keep the cap as a user limit. Print
# the snapshot as "governor=<g> min=<kHz> max=<kHz> setspeed=<kHz>|none".
# Returns 1 when an attribute is unreadable.
cpufreq_policy_snapshot() {
    cpufreq_policy=$1
    cpufreq_evidence_dir=$2
    cpufreq_changed=0
    cpufreq_written_min=""
    cpufreq_written_max=""
    cpufreq_limits_log=""
    cpufreq_limits_targets=""
    cpufreq_min=$(cat "$1/scaling_min_freq" 2>/dev/null) || return 1
    cpufreq_max=$(cat "$1/scaling_max_freq" 2>/dev/null) || return 1
    cpufreq_governor=$(cat "$1/scaling_governor" 2>/dev/null) || return 1
    cpufreq_request=""
    if [ "$cpufreq_governor" = userspace ]; then
        cpufreq_request=$(cat "$1/scaling_setspeed" 2>/dev/null) || return 1
    fi
    printf 'governor=%s min=%s max=%s setspeed=%s\n' "$cpufreq_governor" "$cpufreq_min" "$cpufreq_max" "${cpufreq_request:-none}"
}

# cpufreq_minmax_left_values <client-log> <targets>
# Print the kHz values that a "transition --method minmax" run of
# cpufreq_kpi_client.py logging to <client-log> may have left in
# scaling_min_freq or scaling_max_freq, space separated: the target and the
# limits read after the last request it logged, and the next of the
# space-separated <targets>, the request it may have been making when it
# stopped (the first target when it logged none).
cpufreq_minmax_left_values() {
    if [ ! -r "$1" ]; then
        printf '%s\n' "$2" | awk '{ print $1 }'
        return 0
    fi
    awk -v targets="$2" '
        $1 == "TRANS" {
            left = ""
            for (i = 2; i <= NF; i++) {
                p = index($i, "=")
                k = substr($i, 1, p - 1)
                if (k == "seq") seq = substr($i, p + 1) + 0
                if (k == "to" || k == "limit_min" || k == "limit_max") left = left " " substr($i, p + 1)
            }
        }
        END {
            n = split(targets, t, " ")
            if (seq + 1 <= n) left = left " " t[seq + 1]
            m = split(left, w, " ")
            out = ""
            sep = ""
            for (i = 1; i <= m; i++) {
                if (w[i] !~ /^[0-9]+$/ || (w[i] in seen)) continue
                seen[w[i]] = 1
                out = out sep w[i]
                sep = " "
            }
            print out
        }
    ' "$1"
}

# cpufreq_restore_limit <policy-path> <scaling_min_freq|scaling_max_freq> <original-kHz> <left-kHz>
# Write <original-kHz> back to a limit the caller wrote, only while it reads
# what the caller left there (<left-kHz>, space separated). The limit reads
# policy->min or policy->max, the aggregate of every freq QoS request, so a
# value the caller left can read lower than written. Two such readings count
# as the caller's, and every other reading is another writer's:
#   - the cap of the active cpufreq cooling devices
#     (cpufreq_policy_cooling_cap_khz) when the caller left a higher value;
#   - with a driver whose own freq QoS cap sysfs does not show
#     (cpufreq_policy_driver_cap_note), any value below one the caller left
#     other than <original-kHz>: a sysfs writer replaces the user request,
#     so the caller's request may still sit under that cap, and leaving it
#     would keep the policy pinned at the caller's value once the cap lifts.
# The write is read back for up to 1 s (sysfs_attr_wait_value), since
# policy->max follows it in the queued policy update. Print one line with
# the outcome. Returns 0 when restored or already at <original-kHz>; 2 when
# written but held at the cap of an active cooling device, which is named
# (or anywhere below <original-kHz> when that cap cannot be computed); 3 when the limit reads a value another writer set, which is left in
# place; 1 when the limit is unreadable, the write is rejected (the errno is
# shown) or it reads back anything else, with the caps and any driver cap
# that sysfs does not show. The write error goes to
# <cpufreq_evidence_dir>/restore-<attribute>.err.
cpufreq_restore_limit() {
    if ! crl_now=$(sysfs_attr_read "$1/$2"); then
        printf '%s is unreadable, not restored to %s kHz\n' "$2" "$3"
        return 1
    fi
    if [ "$crl_now" = "$3" ]; then
        printf '%s reads its original %s kHz\n' "$2" "$3"
        return 0
    fi
    crl_cool=$(cpufreq_policy_cooling_active "$1") || crl_cool=""
    crl_caps=""
    if [ -n "$crl_cool" ]; then
        crl_caps=$(cpufreq_policy_cooling_cap_khz "$1") || crl_caps=""
    fi
    crl_drv=$(cpufreq_policy_driver_cap_note "$1") || crl_drv=""
    crl_why=$(awk -v left="$4" -v now="$crl_now" -v orig="$3" -v caps="$crl_caps" -v drv="$crl_drv" 'BEGIN {
        n = split(left, w, " ")
        top = 0
        pin = 0
        for (i = 1; i <= n; i++) {
            if (w[i] == now) {
                print "left"
                exit
            }
            if (now ~ /^[0-9]+$/ && w[i] + 0 > now + 0) {
                top = 1
                if (w[i] != orig) pin = 1
            }
        }
        m = split(caps, c, " ")
        for (j = 1; j <= m; j++) if (top && c[j] == now) {
            print "cooling"
            exit
        }
        if (pin && drv != "") print "driver"
        else print "foreign"
    }')
    crl_list=$(printf '%s\n' "$4" | awk '{ $1 = $1; gsub(/ /, " or "); print }')
    case "$crl_why" in
        cooling) crl_from="$crl_now kHz, the cap of $crl_cool over the $crl_list kHz this run left" ;;
        driver) crl_from="$crl_now kHz, below the $crl_list kHz this run left (possibly a driver cap: $crl_drv)" ;;
        left) crl_from="$crl_now kHz" ;;
        *)
            crl_amb=""
            if [ -n "$crl_cool" ]; then
                crl_amb="; $crl_cool is active${crl_caps:+ with a cap of $crl_caps kHz} and does not explain the reading"
            fi
            printf '%s changed to %s kHz by another writer during the run (this run left %s kHz there), not overwritten with the original %s kHz%s; caps: %s\n' \
                "$2" "$crl_now" "$crl_list" "$3" "$crl_amb" "$(cpufreq_policy_cap_evidence "$1")"
            return 3
            ;;
    esac
    crl_err="${cpufreq_evidence_dir:-.}/restore-$2.err"
    if ! sysfs_attr_write "$1/$2" "$3" "$crl_err"; then
        printf '%s=%s kHz was rejected (%s), it still reads %s kHz\n' "$2" "$3" "$(cat "$crl_err" 2>/dev/null)" "$crl_now"
        return 1
    fi
    if crl_back=$(sysfs_attr_wait_value "$1/$2" "$3" 1000); then
        printf '%s restored to %s kHz from %s\n' "$2" "$3" "$crl_from"
        return 0
    fi
    crl_cool=$(cpufreq_policy_cooling_active "$1") || crl_cool=""
    if [ -n "$crl_cool" ] && is_unsigned_number "$crl_back" && [ "$crl_back" -lt "$3" ]; then
        crl_caps=$(cpufreq_policy_cooling_cap_khz "$1") || crl_caps=""
        case " $crl_caps " in
            "  " | *" $crl_back "*)
                printf '%s written back as %s kHz, held at %s kHz by %s (the cpufreq cooling freq QoS cap), so the original limit is in place\n' "$2" "$3" "$crl_back" "$crl_cool"
                return 2
                ;;
        esac
    fi
    printf '%s written back as %s kHz but reads %s kHz after 1 s, which no active cpufreq cooling cap explains%s; caps: %s\n' \
        "$2" "$3" "$crl_back" "${crl_drv:+ (possibly a driver cap: $crl_drv)}" "$(cpufreq_policy_cap_evidence "$1")"
    return 1
}

# cpufreq_restore_policy_logged
# Restore a cpufreq_policy_snapshot whose cpufreq_changed is 1: each limit
# the caller wrote, through cpufreq_restore_limit, then the governor and any
# userspace request; log the outcome and clear cpufreq_changed. The caller
# records what it may have left in each limit: space-separated kHz values in
# cpufreq_written_min and cpufreq_written_max, and with cpufreq_limits_log
# and cpufreq_limits_targets a minmax client run, whose
# cpufreq_minmax_left_values count for both limits. A limit without such a
# value is not written, so one the caller never wrote keeps its value. A
# limit another writer changed is left as it reads, and the outcomes and
# failures are collected in cpufreq_restore_note. A restore that fails, for
# example on a policy with no online CPU (EBUSY), is kept for
# cpufreq_restore_retry_pending. Returns 0 when restored, 3 when a limit
# was left to another writer, 1 when a setting could not be restored.
cpufreq_restore_policy_logged() {
    cpufreq_restore_note=""
    [ "${cpufreq_changed:-0}" = 1 ] || return 0
    crpl_name=${cpufreq_policy##*/}
    crpl_min=${cpufreq_written_min:-}
    crpl_max=${cpufreq_written_max:-}
    if [ -n "${cpufreq_limits_log:-}" ]; then
        crpl_left=$(cpufreq_minmax_left_values "$cpufreq_limits_log" "${cpufreq_limits_targets:-}")
        crpl_min="$crpl_min $crpl_left"
        crpl_max="$crpl_max $crpl_left"
    fi
    crpl_rc=0
    crpl_kept=""
    # Raise scaling_max_freq first when its original is above what it reads,
    # as cpufreq_set_limits orders the writes.
    crpl_order="scaling_min_freq scaling_max_freq"
    crpl_now_max=$(sysfs_attr_read "$cpufreq_policy/scaling_max_freq" 2>/dev/null)
    if is_unsigned_number "$crpl_now_max" && is_unsigned_number "$cpufreq_max" && [ "$cpufreq_max" -gt "$crpl_now_max" ]; then
        crpl_order="scaling_max_freq scaling_min_freq"
    fi
    for crpl_attr in $crpl_order; do
        if [ "$crpl_attr" = scaling_min_freq ]; then
            crpl_orig=$cpufreq_min
            crpl_left=$crpl_min
        else
            crpl_orig=$cpufreq_max
            crpl_left=$crpl_max
        fi
        [ -n "$(printf '%s' "$crpl_left" | tr -d ' ')" ] || continue
        crpl_lrc=0
        crpl_line=$(cpufreq_restore_limit "$cpufreq_policy" "$crpl_attr" "$crpl_orig" "$crpl_left") || crpl_lrc=$?
        case "$crpl_lrc" in
            0)
                log_info "[$crpl_name] $crpl_line"
                ;;
            2)
                log_warn "[$crpl_name] $crpl_line"
                ;;
            3)
                log_warn "[$crpl_name] $crpl_line"
                cpufreq_restore_note="${cpufreq_restore_note:+$cpufreq_restore_note; }$crpl_line"
                crpl_kept="${crpl_kept:+$crpl_kept and }$crpl_attr"
                [ "$crpl_rc" -eq 1 ] || crpl_rc=3
                ;;
            *)
                cpufreq_restore_note="${cpufreq_restore_note:+$cpufreq_restore_note; }$crpl_line"
                crpl_rc=1
                ;;
        esac
    done
    if ! cpufreq_write "$cpufreq_policy/scaling_governor" "$cpufreq_governor" 2>/dev/null; then
        cpufreq_restore_note="${cpufreq_restore_note:+$cpufreq_restore_note; }scaling_governor not restored to $cpufreq_governor, it reads '$(cat "$cpufreq_policy/scaling_governor" 2>&1)'"
        crpl_rc=1
    fi
    if [ -n "$cpufreq_request" ] && ! cpufreq_write "$cpufreq_policy/scaling_setspeed" "$cpufreq_request" 2>/dev/null; then
        cpufreq_restore_note="${cpufreq_restore_note:+$cpufreq_restore_note; }scaling_setspeed not restored to $cpufreq_request, it reads '$(cat "$cpufreq_policy/scaling_setspeed" 2>&1)'"
        crpl_rc=1
    fi
    cpufreq_changed=0
    if [ "$crpl_rc" -eq 1 ]; then
        if ! cpufreq_policy_cpu "$cpufreq_policy" >/dev/null 2>&1; then
            cpufreq_restore_note="$cpufreq_restore_note; $crpl_name has no online CPU, so its sysfs writes fail (EBUSY) and its user limits stay as this run left them while it is inactive, the restore is retried at the end of the run"
        fi
        log_fail "Could not restore $crpl_name to governor=$cpufreq_governor${cpufreq_request:+ setspeed=$cpufreq_request} limits=$cpufreq_min..$cpufreq_max: $cpufreq_restore_note"
        cpufreq_restore_pending="${cpufreq_restore_pending:+$cpufreq_restore_pending
}$cpufreq_policy|$cpufreq_governor|$cpufreq_request|$cpufreq_min|$cpufreq_max|$crpl_min|$crpl_max"
        return 1
    fi
    cpufreq_written_min=""
    cpufreq_written_max=""
    cpufreq_limits_log=""
    if [ -n "$crpl_kept" ]; then
        log_info "Restored $crpl_name governor=$cpufreq_governor${cpufreq_request:+ setspeed=$cpufreq_request}; $crpl_kept left to another writer"
    else
        log_info "Restored $crpl_name: governor=$cpufreq_governor${cpufreq_request:+ setspeed=$cpufreq_request}"
    fi
    return "$crpl_rc"
}

# cpufreq_restore_retry_pending
# Retry, once, every restore that cpufreq_restore_policy_logged could not
# complete, for example of a policy whose CPUs were offline and are back.
# Returns 1 when one still fails.
cpufreq_restore_retry_pending() {
    [ -n "${cpufreq_restore_pending:-}" ] || return 0
    crrp_list=$cpufreq_restore_pending
    cpufreq_restore_pending=""
    crrp_rc=0
    while IFS='|' read -r crrp_policy crrp_gov crrp_req crrp_min crrp_max crrp_wmin crrp_wmax; do
        [ -n "$crrp_policy" ] || continue
        log_info "Retrying the restore of ${crrp_policy##*/} at the end of the run"
        cpufreq_policy=$crrp_policy
        cpufreq_governor=$crrp_gov
        cpufreq_request=$crrp_req
        cpufreq_min=$crrp_min
        cpufreq_max=$crrp_max
        cpufreq_written_min=$crrp_wmin
        cpufreq_written_max=$crrp_wmax
        cpufreq_limits_log=""
        cpufreq_changed=1
        cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || crrp_rc=1
    done <<EOF
$crrp_list
EOF
    return "$crrp_rc"
}

# cpufreq_measurement_cleanup
# TEST_RESULT_CLEANUP callback for a suite that changes one policy at a time
# and measures it under run_with_bounded_timeout: stop the bounded command,
# restore the policy snapshot, then retry the restores that failed earlier.
# Returns 1 when a setting could not be restored.
cpufreq_measurement_cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    cmc_rc=0
    cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || cmc_rc=1
    cpufreq_restore_retry_pending || cmc_rc=1
    return "$cmc_rc"
}

# cpufreq_kernel_log_errors <mark> <evidence-directory>
# Save the kernel log since <mark> (kernel_log_mark) in
# <dir>/kernel-during-test.log and judge it: the fault blocks attributed to
# cpufreq (kernel_log_split_faults) and the cpufreq driver error lines are
# counted and saved in <dir>/kernel-cpufreq-errors.log; every other fault
# block is benign, saved in <dir>/kernel-cpufreq-other-faults.log and not counted.
# On stderr, so a caller that captures the result still shows it, the scan
# prints its parameters, each benign and counted line under a label naming
# its rule, and the collected/benign/counted summary. Prints the first
# counted line on stdout. Returns 0 when there is none, 1 when there are
# errors and 2 when the kernel log is unreadable.
cpufreq_kernel_log_errors() {
    ckle_mod='cpufreq|sugov|qcom_cpufreq|scmi_cpufreq|cpufreq_'
    ckle_err='(qcom-cpufreq-hw|cpufreq|scmi-cpufreq|cpufreq-dt)[^:]*: .*([Ff]ail|[Ee]rror|[Tt]imeout|[Ii]nvalid)'
    ckle_log="$2/kernel-during-test.log"
    if ! kernel_log_since "$1" "$ckle_log" 2>/dev/null; then
        log_warn "[CPUFREQ-KLOG] the kernel log since mark $1 could not be read, a clean window cannot be claimed" >&2
        return 2
    fi
    ckle_rc=0
    kernel_log_split_faults "$ckle_log" "$ckle_mod" "$2/kernel-cpufreq-fault-blocks.log" \
        "$2/kernel-cpufreq-other-faults.log" || ckle_rc=$?
    [ "$ckle_rc" -ne 2 ] || return 2
    grep -E -- "$ckle_err" "$ckle_log" >"$2/kernel-cpufreq-error-lines.log" 2>/dev/null || true
    cat "$2/kernel-cpufreq-fault-blocks.log" "$2/kernel-cpufreq-error-lines.log" \
        >"$2/kernel-cpufreq-errors.log" 2>/dev/null || return 2
    {
        kernel_log_scan_params CPUFREQ-KLOG "$ckle_log" "window: since mark $1 (${KERNEL_LOG_SINCE_STATUS:-unknown}); counted: fault blocks attributed to /$ckle_mod/ (CPUFREQ-KLOG-COUNTED-FAULT) and lines matching /$ckle_err/ (CPUFREQ-KLOG-COUNTED-ERROR); benign: every other fault block (CPUFREQ-KLOG-BENIGN)"
        log_file_with_label_escaped CPUFREQ-KLOG-BENIGN "$2/kernel-cpufreq-other-faults.log" 20
        log_file_with_label_escaped CPUFREQ-KLOG-COUNTED-FAULT "$2/kernel-cpufreq-fault-blocks.log" 40
        log_file_with_label_escaped CPUFREQ-KLOG-COUNTED-ERROR "$2/kernel-cpufreq-error-lines.log" 40
        kernel_log_scan_summary CPUFREQ-KLOG "$ckle_log" "$2/kernel-cpufreq-other-faults.log" "$2/kernel-cpufreq-errors.log"
    } >&2
    [ -s "$2/kernel-cpufreq-errors.log" ] || return 0
    head -n 1 "$2/kernel-cpufreq-errors.log"
    return 1
}

# cpufreq_policy_targets <policy-path>
# Print the frequencies a request can select on the policy, in kHz, ascending
# and unique, one per line: scaling_available_frequencies within the current
# scaling_min_freq..scaling_max_freq limits, or cpuinfo_min_freq and
# cpuinfo_max_freq within those limits for a driver without a frequency
# table. Boost frequencies are not listed there, so they are not selected.
# Returns 1 when the limits are unreadable, 2 when fewer than two
# frequencies remain (the list is still printed).
cpufreq_policy_targets() {
    cpt_min=$(cpufreq_khz_attr "$1" scaling_min_freq) || return 1
    cpt_max=$(cpufreq_khz_attr "$1" scaling_max_freq) || return 1
    if [ -r "$1/scaling_available_frequencies" ]; then
        cpt_list=$(cat "$1/scaling_available_frequencies" 2>/dev/null)
    else
        cpt_list="$(cpufreq_khz_attr "$1" cpuinfo_min_freq) $(cpufreq_khz_attr "$1" cpuinfo_max_freq)"
    fi
    cpt_out=$(printf '%s\n' "$cpt_list" | awk -v lo="$cpt_min" -v hi="$cpt_max" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+$/ && $i + 0 >= lo + 0 && $i + 0 <= hi + 0) print $i
            }
        }' | sort -n -u)
    [ -z "$cpt_out" ] || printf '%s\n' "$cpt_out"
    [ "$(printf '%s\n' "$cpt_out" | grep -c .)" -ge 2 ] || return 2
}

# cpufreq_policy_driver_cap_note <policy-path>
# Print a note when the policy's scaling_driver caps policy->max through a
# freq QoS maximum request of its own that sysfs does not show:
# scmi-cpufreq ("scmi") applies the firmware's performance limit
# notifications that way (limits_freq_req), so scaling_max_freq and
# scaling_min_freq can read below the user limits with no cooling device
# active. Read-only. Returns 1 for any other driver.
cpufreq_policy_driver_cap_note() {
    cpdc_drv=$(cat "$1/scaling_driver" 2>/dev/null) || return 1
    case "$cpdc_drv" in
        scmi)
            printf 'scaling_driver %s applies firmware performance limits as a freq QoS max request that sysfs does not show\n' "$cpdc_drv"
            ;;
        *) return 1 ;;
    esac
}

# cpufreq_policy_cap_evidence <policy-path>
# Print one line naming the limits that can hold the policy below
# cpuinfo_max_freq: "scaling_max=<kHz> cpuinfo_max=<kHz> cooling=<list>
# lmh_irq=<name>:<count>|none boost=<value> driver=<scaling_driver>", where
# <list> holds "<cooling_device>:<cur_state>/<max_state>" for each
# cpufreq_policy_cooling_devices entry, or "none", and the driver is
# followed by cpufreq_policy_driver_cap_note in parentheses when the driver
# has a cap of its own that sysfs does not show. Read-only, returns 0.
cpufreq_policy_cap_evidence() {
    cpce_cool=""
    cpce_devs=$(cpufreq_policy_cooling_devices "$1") || cpce_devs=""
    while IFS= read -r cpce_dev; do
        [ -n "$cpce_dev" ] || continue
        cpce_cool="${cpce_cool:+$cpce_cool,}${cpce_dev##*/}:$(cat "$cpce_dev/cur_state" 2>/dev/null)/$(cat "$cpce_dev/max_state" 2>/dev/null)"
    done <<EOF
$cpce_devs
EOF
    cpce_lmh=none
    if cpce_irq=$(cpufreq_policy_lmh_irq_name "$1"); then
        cpce_lmh="$cpce_irq:$(interrupt_action_total "$cpce_irq" 2>/dev/null || echo unreadable)"
    fi
    cpce_boost=$(cat "$1/boost" 2>/dev/null || cat "$(cpufreq_cpu_root)/cpufreq/boost" 2>/dev/null || echo n/a)
    cpce_drv=$(cat "$1/scaling_driver" 2>/dev/null) || cpce_drv=unreadable
    cpce_note=$(cpufreq_policy_driver_cap_note "$1") || cpce_note=""
    printf 'scaling_max=%s cpuinfo_max=%s cooling=%s lmh_irq=%s boost=%s driver=%s%s\n' \
        "$(cat "$1/scaling_max_freq" 2>/dev/null)" "$(cat "$1/cpuinfo_max_freq" 2>/dev/null)" \
        "${cpce_cool:-none}" "$cpce_lmh" "$cpce_boost" "${cpce_drv:-none}" "${cpce_note:+ ($cpce_note)}"
}

# cpufreq_stats_snapshot <policy-path> <output-file>
# Save the policy's cpufreq_stats counters: "uptime_cs <n>" (/proc/uptime in
# 1/100 s, the time_in_state unit), "total <n>" from total_trans, then
# "trans <from-kHz> <to-kHz> <count>" for every trans_table cell, or
# "trans_table unavailable" when it cannot be read (it fails with EFBIG
# once the table exceeds a page), and "time <kHz> <1/100 s>" for every
# time_in_state line, or "time_in_state unavailable". The last line,
# "total_after <n>", is total_trans read again right after trans_table, so
# a reader can tell the transitions made while the table was read
# (omitted when that second read fails). Returns 2 when the
# policy has no stats directory (CONFIG_CPU_FREQ_STAT unset), 1 when
# total_trans is unreadable or the output cannot be written.
cpufreq_stats_snapshot() {
    [ -d "$1/stats" ] || return 2
    css_up=$(awk '{ printf "%d", $1 * 100 }' /proc/uptime 2>/dev/null)
    css_total=$(cat "$1/stats/total_trans" 2>/dev/null) || return 1
    is_unsigned_number "$css_total" || return 1
    css_table=$(cat "$1/stats/trans_table" 2>/dev/null) || css_table=""
    css_total_after=$(cat "$1/stats/total_trans" 2>/dev/null) || css_total_after=""
    is_unsigned_number "$css_total_after" || css_total_after=""
    css_time=$(cat "$1/stats/time_in_state" 2>/dev/null) || css_time=""
    printf 'uptime_cs %s\ntotal %s\n' "${css_up:-unknown}" "$css_total" >"$2" || return 1
    if [ -n "$css_table" ]; then
        printf '%s\n' "$css_table" | awk '
            NR == 1 { next }
            NR == 2 {
                sub(/^[ \t]*:/, "")
                n = split($0, to, " ")
                next
            }
            {
                p = index($0, ":")
                if (!p) next
                from = substr($0, 1, p - 1) + 0
                c = split(substr($0, p + 1), cnt, " ")
                for (i = 1; i <= c && i <= n; i++) print "trans", from, to[i], cnt[i]
            }
        ' >>"$2" || return 1
    else
        printf 'trans_table unavailable\n' >>"$2" || return 1
    fi
    if [ -n "$css_time" ]; then
        printf '%s\n' "$css_time" | awk 'NF == 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { print "time", $1, $2 }' >>"$2" || return 1
    else
        printf 'time_in_state unavailable\n' >>"$2" || return 1
    fi
    [ -z "$css_total_after" ] || printf 'total_after %s\n' "$css_total_after" >>"$2" || return 1
}

# cpufreq_stats_transition_check <before> <after> <expected-file>
# Compare two cpufreq_stats_snapshot files with the transitions a caller
# made between them, one "<from-kHz> <to-kHz>" line per request that moved
# the frequency between two table frequencies, which is what
# cpufreq_stats_record_transition() counts. Nothing else may have changed
# the frequency in between, so the comparison is exact. Prints
# "total_delta=<n> expected=<n> cells=<checked|unavailable>
# time=<checked|unavailable> time_delta_cs=<n> elapsed_cs=<n>", then one
# "MISMATCH <reason>" line per inconsistency:
# - total_trans fell (stats reset) or did not grow by exactly the number of
#   expected transitions;
# - with trans_table in both snapshots, a cell did not grow by exactly the
#   number of times that transition was made (so an unrequested cell that
#   grew is reported), a requested transition has no cell, or the cells do
#   not add up to the total_trans growth;
# - with time_in_state in both, a frequency outside the expected
#   transitions gained time, a counter fell, or the time gained differs
#   from the elapsed time by more than the per-frequency rounding.
# Returns 0 when consistent, 1 on a mismatch, 3 for unreadable input.
cpufreq_stats_transition_check() {
    [ -r "$1" ] && [ -r "$2" ] && [ -r "$3" ] || return 3
    {
        echo '@B'
        cat "$1"
        echo '@A'
        cat "$2"
        echo '@E'
        cat "$3"
    } | awk '
        $1 == "@B" { s = 1; next }
        $1 == "@A" { s = 2; next }
        $1 == "@E" { s = 3; next }
        s == 1 && $1 == "uptime_cs" { ub_t = $2 }
        s == 2 && $1 == "uptime_cs" { ua_t = $2 }
        s == 1 && $1 == "total" { tb = $2 }
        s == 2 && $1 == "total" { ta = $2 }
        s == 1 && $1 == "trans_table" { nocell = 1 }
        s == 2 && $1 == "trans_table" { nocell = 1 }
        s == 1 && $1 == "time_in_state" { notime = 1 }
        s == 2 && $1 == "time_in_state" { notime = 1 }
        s == 1 && $1 == "trans" { cb[$2 " " $3] = $4; nb++ }
        s == 2 && $1 == "trans" { ca[$2 " " $3] = $4; na++ }
        s == 1 && $1 == "time" { tib[$2] = $3; ntb++ }
        s == 2 && $1 == "time" { tia[$2] = $3; nta++ }
        s == 3 && NF >= 2 { nexp++; want[$1 " " $2]++; seen[$1] = 1; seen[$2] = 1 }
        END {
            if (tb == "" || ta == "") exit 3
            d = ta - tb
            cells = (nb && na && !nocell) ? "checked" : "unavailable"
            timed = (ntb && nta && !notime && ub_t ~ /^[0-9]+$/ && ua_t ~ /^[0-9]+$/) ? "checked" : "unavailable"
            elapsed = ua_t - ub_t
            tsum = 0
            if (timed == "checked") for (f in tia) tsum += tia[f] - tib[f]
            printf "total_delta=%d expected=%d cells=%s time=%s time_delta_cs=%d elapsed_cs=%s\n", d, nexp + 0, cells, timed, tsum, (timed == "checked") ? elapsed : "n/a"
            bad = 0
            if (d < 0) {
                printf "MISMATCH total_trans fell from %d to %d, the stats were reset during the run\n", tb, ta
                bad = 1
            } else if (d != nexp) {
                printf "MISMATCH total_trans grew by %d but %d transitions between table frequencies were made\n", d, nexp
                bad = 1
            }
            if (cells == "checked") {
                sum = 0
                for (key in ca) {
                    dc = ca[key] - cb[key]
                    sum += dc
                    split(key, kk, " ")
                    if (dc < 0) {
                        printf "MISMATCH trans_table %s->%s fell from %d to %d\n", kk[1], kk[2], cb[key], ca[key]
                        bad = 1
                    } else if (dc != want[key] + 0) {
                        printf "MISMATCH trans_table %s->%s grew by %d but the transition was made %d times\n", kk[1], kk[2], dc, want[key] + 0
                        bad = 1
                    }
                }
                for (key in want) {
                    if (!(key in ca)) {
                        split(key, kk, " ")
                        printf "MISMATCH no trans_table cell %s->%s, a requested frequency is not in the stats table\n", kk[1], kk[2]
                        bad = 1
                    }
                }
                if (sum != d) {
                    printf "MISMATCH trans_table cells grew by %d in total but total_trans by %d\n", sum, d
                    bad = 1
                }
            }
            if (timed == "checked") {
                nst = 0
                for (f in tia) {
                    nst++
                    dt = tia[f] - tib[f]
                    if (dt < 0) {
                        printf "MISMATCH time_in_state %s fell from %d to %d\n", f, tib[f], tia[f]
                        bad = 1
                    } else if (dt > 0 && nexp && !(f in seen)) {
                        printf "MISMATCH time_in_state %s gained %d (1/100 s) but the run never selected %s kHz\n", f, dt, f
                        bad = 1
                    }
                }
                # Each frequency is rounded down to 1/100 s on its own, and
                # the two snapshots read uptime and time_in_state apart.
                tol = nst + 3 + int(elapsed / 50)
                if (tsum - elapsed > tol || elapsed - tsum > tol) {
                    printf "MISMATCH time_in_state grew by %d (1/100 s) over %d elapsed, tolerance %d\n", tsum, elapsed, tol
                    bad = 1
                }
            }
            exit bad
        }
    '
}

# ---------- CPU policy feedback and batch hotplug helpers ----------
# cpu_policy_limit_evidence <policy>
# Print one line with the policy's current scaling and cpuinfo frequency
# limits and governor, the evidence behind a rejected limit write. Read-only.
cpu_policy_limit_evidence() {
    printf 'policy=%s' "${1##*/}"
    for cple_attr in scaling_min_freq scaling_max_freq cpuinfo_min_freq cpuinfo_max_freq scaling_governor; do
        printf ' %s=%s' "$cple_attr" "$(cat "$1/$cple_attr" 2>/dev/null || printf unreadable)"
    done
    printf '\n'
}

# cpu_allowed_cpus
# Print, one per line, the runtime-online CPUs that the current process's
# Cpus_allowed_list permits. Returns 1 when the affinity list is unreadable.
cpu_allowed_cpus() (
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status)
    [ -n "$allowed" ] || exit 1
    cpu_list_common "$(get_online_cpus | tr '\n' ',')" "$allowed"
)

# cpu_set_frequency <policy> <frequency>
# Select an image-supported frequency with the userspace governor. The
# limits are first widened to the cpuinfo range through
# cpufreq_policy_set_range, unless $TEST_RUN_DIR/policies/<policy>/cooling
# exists: a cooling device held the policy's cap at the snapshot, so its
# limits are left alone. The limits written are recorded as "<min> <max>"
# (empty when none) in $TEST_RUN_DIR/policies/<policy>/changed before the
# first write, for cpufreq_restore_policy_logged.
# shellcheck disable=SC2016
cpu_set_frequency() {
    local saved="$TEST_RUN_DIR/policies/${1##*/}" low="" high=""
    if [ ! -f "$saved/cooling" ]; then
        low=$(cat "$1/cpuinfo_min_freq") || return 1
        high=$(cat "$1/cpuinfo_max_freq") || return 1
    fi
    # Register before the first write so partial changes are restored too.
    printf '%s %s\n' "$low" "$high" >"$saved/changed" || return 1
    test_run_command "set-${1##*/}-$2" sh -c '
        . "$1"
        . "${1%/*}/lib_performance.sh"
        if [ -n "$5" ] && ! cpufreq_policy_set_range "$2" "$5" "$4"; then
            printf "limit widening failed: requested min=%s max=%s\n" "$5" "$4"
            cpu_policy_limit_evidence "$2"
            exit 1
        fi
        if ! printf "userspace\n" >"$2/scaling_governor" ||
            ! printf "%s\n" "$3" >"$2/scaling_setspeed"; then
            printf "userspace selection failed: requested=%s setspeed=%s\n" "$3" \
                "$(cat "$2/scaling_setspeed" 2>/dev/null || printf unreadable)"
            cpu_policy_limit_evidence "$2"
            exit 1
        fi
    ' sh "$TOOLS/functestlib.sh" "$1" "$2" "$high" "$low"
}

# cpu_frequency_samples <policy> <cpu> <frequency> <label> <sample-count> <tolerance-percent> [attribute]
# Wait for two in-tolerance observations of <policy>/<attribute> (default
# scaling_cur_freq) with <cpu> busy, then read every requested measured
# sample. Bound settling and measurement by TEST_RUN_TIMEOUT, retain evidence
# and return 1 on invalid feedback without recording a testcase verdict.
# shellcheck disable=SC2016
cpu_frequency_samples() {
    local policy="$1" cpu="$2" requested="$3" label="$4" source failed=0
    local samples="$5" tolerance="$6"
    source="$policy/${7:-scaling_cur_freq}"
    if ! printf '%s' '' >"$TEST_RUN_DIR/$label-settling.log"; then
        log_error "Cannot retain CPUFreq settling evidence under $TEST_RUN_DIR"
        return 1
    fi
    if ! test_run_command --stdout-only "$label" taskset -c "$cpu" sh -c '
        . "$7"
        start=$(get_monotonic_seconds)
        settled=0
        while [ "$settled" -lt 2 ]; do
            busy=0
            while [ "$busy" -lt 10000 ]; do
                busy=$((busy + 1))
            done
            value=$(cat "$1") || exit 1
            elapsed=$(($(get_monotonic_seconds) - start))
            printf "elapsed=%ss requested=%s observed=%s provider=%s\n" \
                "$elapsed" "$3" "$value" "$1" >>"$6"
            if ! is_decimal_in_range "$value" 1 100000000; then
                printf "status=invalid-feedback\n" >>"$6"
                exit 1
            fi
            if [ "$elapsed" -ge "$5" ]; then
                printf "status=settling-deadline\n" >>"$6"
                exit 1
            fi
            if awk -v value="$value" -v target="$3" -v tolerance="$4" \
                "
                BEGIN {
                    difference = value - target
                    if (difference < 0) difference = -difference
                    exit difference * 100 > target * tolerance
                }
                "; then
                settled=$((settled + 1))
            else
                settled=0
            fi
            sleep 0.2
        done
        printf "status=settled consecutive=%s elapsed=%ss\n" "$settled" "$elapsed" >>"$6"
        sample=0
        while [ "$sample" -lt "$2" ]; do
            busy=0
            while [ "$busy" -lt 10000 ]; do
                busy=$((busy + 1))
            done
            cat "$1" || exit 1
            sleep 0.2
            sample=$((sample + 1))
        done
    ' sh "$source" "$samples" "$requested" "$tolerance" \
        "$TEST_RUN_TIMEOUT" "$TEST_RUN_DIR/$label-settling.log" "$TOOLS/functestlib.sh"; then
        log_file_with_label CPUFREQ-SETTLING "$TEST_RUN_DIR/$label-settling.log" 20
        log_error "$label feedback did not settle or complete within ${TEST_RUN_TIMEOUT}s, inspect $TEST_RUN_DIR/$label-settling.log and $TEST_RUN_DIR/$label.log"
        return 1
    fi
    log_file_with_label CPUFREQ-SETTLING "$TEST_RUN_DIR/$label-settling.log" 20
    if ! awk -v target="$requested" -v tolerance="$tolerance" \
        -v expected="$samples" '
        {
            count++
            if ($0 !~ /^[0-9]+$/ || $1 <= 0 || $1 > 100000000) bad = 1
            difference = $1 - target
            if (difference < 0) difference = -difference
            if (difference * 100 > target * tolerance) bad = 1
        }
        END { exit bad || count != expected }
    ' "$TEST_RUN_DIR/$label.log"; then
        failed=1
    fi
    if [ "$failed" -eq 0 ]; then
        log_info "$label repeated feedback within ${tolerance}% of $requested kHz, provider=${source##*/}"
    else
        log_error "$label frequency feedback differs from request=$requested kHz, provider=${source##*/}"
    fi
    return "$failed"
}

# cpu_runtime_ratio_deviation <low-ticks> <high-ticks> <low-kHz> <high-kHz>
# Print, in percent with two decimals, how far the runtime ratio of one
# pinned workload at the low and high frequency differs from the frequency
# ratio. Returns 1 for non-positive input.
cpu_runtime_ratio_deviation() {
    awk -v low="$1" -v high="$2" -v lo="$3" -v hi="$4" '
        BEGIN {
            if (low <= 0 || high <= 0 || lo <= 0 || hi <= 0) exit 1
            expected = hi / lo
            difference = low / high - expected
            if (difference < 0) difference = -difference
            printf "%.2f\n", difference * 100 / expected
        }'
}

# cpu_frequency_log_scaled <log> <min-kHz> <max-kHz>
# Return 0 when every line of <log> is a frequency within [min, max] and at
# least one is above <min-kHz>, so the governor scaled up.
cpu_frequency_log_scaled() {
    awk -v minimum="$2" -v maximum="$3" '
        /^[0-9]+$/ && $1 > minimum && $1 <= maximum { scaled = 1 }
        !/^[0-9]+$/ || $1 < minimum || $1 > maximum { bad = 1 }
        END { exit bad || !scaled }
    ' "$1"
}

# cpu_timed_loop <cpu> <iterations> <label>
# Measure a fixed pinned workload using monotonic procfs time, no Python needed.
# shellcheck disable=SC2016
cpu_timed_loop() {
    test_run_command --stdout-only "$3" taskset -c "$1" sh -c '
        start=$(awk "{print int(\$1 * 100)}" /proc/uptime)
        iteration=0
        while [ "$iteration" -lt "$1" ]; do
            iteration=$((iteration + 1))
        done
        end=$(awk "{print int(\$1 * 100)}" /proc/uptime)
        printf "%s\n" "$((end - start))"
    ' sh "$2"
}


# cpu_hotplug_restore
# Restore the CPUs recorded by cpu_hotplug_record_offlined_cpu through the
# shared cpu_hotplug_cleanup_registered, then require the initial online
# mask. test_run_cleanup stops owned load workers before calling it.
# On failure, log each recorded CPU's online state and both online masks.
cpu_hotplug_restore() {
    local cpu state failed=0
    cpu_hotplug_cleanup_registered || failed=1
    [ "$(get_online_cpus)" = "$TEST_RUN_INITIAL_CPUS" ] || failed=1
    if [ "$failed" -ne 0 ]; then
        for cpu in $CPU_HOTPLUG_OFFLINED_CPUS; do
            state=$(cpu_hotplug_read_state "$cpu")
            log_error "[HOTPLUG-RESTORE] CPU$cpu online=${state:-unreadable}"
        done
        log_error "[HOTPLUG-RESTORE] online=$(get_online_cpus | tr '\n' ' ')initial=$(printf '%s\n' "$TEST_RUN_INITIAL_CPUS" | tr '\n' ' ')"
    fi
    [ "$failed" -eq 0 ]
}

# cpu_hotplug_transition <cpu> <0|1> <label>
# Reuse bounded state writes and require sysfs plus scheduler-mask readback.
# shellcheck disable=SC2016
cpu_hotplug_transition() {
    local cpu="$1" state="$2" label="$3"
    if [ "$state" = 0 ]; then
        cpu_hotplug_record_offlined_cpu "$cpu"
    fi
    if ! test_run_command "$label" sh -c \
        '
            . "$1"
            cpu_hotplug_write_state "$2" "$3" "$4" "$5"
        ' \
        sh "$TOOLS/functestlib.sh" "$cpu" "$state" "$label" "$TEST_RUN_DIR"; then
        return 1
    fi
    [ "$(cpu_hotplug_read_state "$cpu")" = "$state" ] || return 1
    if [ "$state" = 1 ]; then
        cpu_hotplug_in_online_mask "$cpu" && cpu_is_schedulable "$cpu"
    else
        ! cpu_hotplug_in_online_mask "$cpu"
    fi
}

# cpu_hotplug_batch_offline <out-dir> <retries> <retry-delay> <cpu>...
# Take the CPUs offline one after another, keeping the earlier ones offline,
# through cpu_hotplug_try_offline_with_retry, so a transient EBUSY from
# cpu_down() is retried <retries> times <retry-delay> seconds apart. Each CPU
# is recorded with cpu_hotplug_record_offlined_cpu first, so cleanup restores
# it. An accepted request must read back offline in cpuN/online and the
# online mask. Prints "offline=<cpus> busy=<cpus> failed=<cpu|none>", where
# busy lists the CPUs left online after EBUSY persisted (its contract allows
# the caller to defer them). Request logs go to <out-dir>/cpuN-offline.log.
# Returns 0 when no request failed, 1 on a non-EBUSY failure or a readback
# mismatch, which stops the batch at that CPU. Each CPU is added to the
# cleanup registry first, so call it with a redirect, not in a command
# substitution, or the registry is lost with the subshell.
cpu_hotplug_batch_offline() {
    local out="$1" retries="$2" delay="$3" cpu status offline="" busy=""
    shift 3
    for cpu in "$@"; do
        cpu_hotplug_record_offlined_cpu "$cpu"
        status=0
        cpu_hotplug_try_offline_with_retry "$cpu" "$retries" "$delay" "$out" \
            >"$out/cpu$cpu-offline.log" 2>&1 || status=$?
        case "$status" in
            0)
                if [ "$(cpu_hotplug_read_state "$cpu")" != 0 ] || cpu_hotplug_in_online_mask "$cpu"; then
                    printf 'offline=%s busy=%s failed=%s\n' "${offline:-none}" "${busy:-none}" "$cpu"
                    return 1
                fi
                offline="${offline:+$offline,}$cpu"
                ;;
            2)
                busy="${busy:+$busy,}$cpu"
                ;;
            *)
                printf 'offline=%s busy=%s failed=%s\n' "${offline:-none}" "${busy:-none}" "$cpu"
                return 1
                ;;
        esac
    done
    printf 'offline=%s busy=%s failed=none\n' "${offline:-none}" "${busy:-none}"
}

# ---------- Saved CPUFreq policies ----------
# cpufreq_policy_save <policy-path> <save-directory>
# Save one policy for cpufreq_saved_policies_restore, so a suite can change
# several policies and restore all of them: <save-directory>/path, the
# cpufreq_policy_snapshot line in <save-directory>/original_state, the
# per-policy boost setting in <save-directory>/boost when the policy has
# one, and the active cpufreq cooling devices in <save-directory>/cooling.
# While a cooling device is active, scaling_max_freq reads its cap, not the
# user limit, so the caller must not write the limits of that policy. Print
# the snapshot line. Returns 1 when the policy is unreadable (an inactive
# policy answers EBUSY) or <save-directory> cannot be written.
cpufreq_policy_save() {
    mkdir -p "$2" || return 1
    rm -f "$2/changed" "$2/boost" "$2/cooling"
    printf '%s\n' "$1" >"$2/path" || return 1
    cpsv_line=$(cpufreq_policy_snapshot "$1" "$2") || return 1
    printf '%s\n' "$cpsv_line" >"$2/original_state" || return 1
    if [ -r "$1/boost" ]; then
        cat "$1/boost" >"$2/boost" 2>/dev/null || rm -f "$2/boost"
    fi
    if cpsv_cool=$(cpufreq_policy_cooling_active "$1"); then
        printf '%s\n' "$cpsv_cool" >"$2/cooling"
    fi
    printf '%s\n' "$cpsv_line"
}

# cpufreq_policy_written_read <save-directory>
# Set cpufreq_written_min and cpufreq_written_max from <save-directory>/changed:
# "<min-kHz-list>|<max-kHz-list>" as cpufreq_policy_written records it, or
# "<min-kHz> <max-kHz>" as cpu_set_frequency records it. Both are empty when
# nothing was recorded.
cpufreq_policy_written_read() {
    cpufreq_written_min=""
    cpufreq_written_max=""
    [ -f "$1/changed" ] || return 0
    if grep -q '|' "$1/changed" 2>/dev/null; then
        IFS='|' read -r cpufreq_written_min cpufreq_written_max <"$1/changed" || :
    else
        read -r cpufreq_written_min cpufreq_written_max <"$1/changed" || :
    fi
}

# cpufreq_policy_written <save-directory> <min-kHz-list> <max-kHz-list>
# Mark a policy saved with cpufreq_policy_save as changed and record, before
# the write, the scaling_min_freq and scaling_max_freq values the caller may
# leave there (space separated, empty for a limit it does not write), added
# to those recorded earlier. Call it with two empty lists before changing
# only the governor or boost. Returns 1 when the record cannot be written.
cpufreq_policy_written() {
    cpufreq_policy_written_read "$1"
    printf '%s|%s\n' "$cpufreq_written_min${2:+ $2}" "$cpufreq_written_max${3:+ $3}" >"$1/changed"
}

# cpufreq_policy_saved_max_check <save-directory>
# Call after writing cpuinfo_max_freq to scaling_max_freq of a policy saved
# with cpufreq_policy_save. With the user limit at the top and no active
# cpufreq cooling device, scaling_max_freq reads the lowest other freq QoS
# maximum, such as an SCMI firmware limit, which sysfs does not show. When
# it still reads the saved maximum after 1 s and that is below
# cpuinfo_max_freq, the saved maximum was that cap, not the user limit: it
# is replaced in original_state by cpuinfo_max_freq, the user limit
# consistent with the reading, the cap is saved in <save-directory>/max_cap,
# so cpufreq_saved_policies_restore neither writes the cap back as a user
# limit nor fails when the cap still holds, and a note is printed. Returns
# 0 when the saved maximum was replaced, 1 otherwise.
cpufreq_policy_saved_max_check() {
    cpsm_p=$(cat "$1/path" 2>/dev/null) || return 1
    ! cpufreq_policy_cooling_active "$cpsm_p" >/dev/null || return 1
    cpsm_state=$(cat "$1/original_state" 2>/dev/null) || return 1
    cpsm_saved=$(kv_get "$cpsm_state" max)
    cpsm_top=$(cat "$cpsm_p/cpuinfo_max_freq" 2>/dev/null) || return 1
    is_unsigned_number "$cpsm_saved" && is_unsigned_number "$cpsm_top" || return 1
    [ "$cpsm_saved" -lt "$cpsm_top" ] || return 1
    ! cpsm_now=$(sysfs_attr_wait_value "$cpsm_p/scaling_max_freq" "$cpsm_top" 1000) || return 1
    [ "$cpsm_now" = "$cpsm_saved" ] || return 1
    printf '%s\n' "$cpsm_state" | awk -v m="$cpsm_top" '{
        for (i = 1; i <= NF; i++) if ($i ~ /^max=/) $i = "max=" m
        print
    }' >"$1/original_state" || return 1
    printf '%s\n' "$cpsm_saved" >"$1/max_cap" || return 1
    printf '%s: scaling_max_freq still reads the saved %s kHz with the user limit at %s kHz and no cpufreq cooling device active, so another freq QoS cap held it%s; the user limit to restore is taken as %s kHz\n' \
        "${cpsm_p##*/}" "$cpsm_saved" "$cpsm_top" \
        "$(cpufreq_policy_driver_cap_note "$cpsm_p" | sed 's/^/ (/; s/$/)/')" "$cpsm_top"
}

# cpufreq_saved_max_restore <save-directory> <max-list>
# Restore scaling_max_freq of a policy whose saved maximum
# cpufreq_policy_saved_max_check replaced because a firmware cap held it
# (<save-directory>/max_cap): when it reads a value of <max-list>, the cap
# or a value below the cap that cpufreq_policy_driver_cap_note or an active
# cpufreq cooling device explains, the saved maximum (cpuinfo_max_freq) is
# written, and a readback held at the cap, or below it so explained, counts
# as restored, logged as a warning naming the cap.
# Another reading is left to its writer and logged. Returns 1 when the write
# is rejected or the readback is above the cap but not the saved maximum.
cpufreq_saved_max_restore() {
    csmr_p=$(cat "$1/path" 2>/dev/null) || return 1
    csmr_cap=$(cat "$1/max_cap" 2>/dev/null) || return 1
    csmr_want=$(kv_get "$(cat "$1/original_state" 2>/dev/null)" max)
    csmr_name=${csmr_p##*/}
    csmr_now=$(sysfs_attr_read "$csmr_p/scaling_max_freq" 2>/dev/null) || csmr_now=""
    csmr_drv=$(cpufreq_policy_driver_cap_note "$csmr_p" 2>/dev/null ||
        cpufreq_policy_cooling_active "$csmr_p" 2>/dev/null) || csmr_drv=""
    if [ "$csmr_now" = "$csmr_want" ]; then
        log_info "[$csmr_name] scaling_max_freq reads its original $csmr_want kHz"
        return 0
    fi
    case " $2 $csmr_cap " in
        *" $csmr_now "*) ;;
        *)
            if ! is_unsigned_number "$csmr_now" || [ "$csmr_now" -gt "$csmr_cap" ] || [ -z "$csmr_drv" ]; then
                log_warn "[$csmr_name] scaling_max_freq changed to ${csmr_now:-unreadable} kHz by another writer during the run, not overwritten with the original $csmr_want kHz; caps: $(cpufreq_policy_cap_evidence "$csmr_p")"
                return 0
            fi
            ;;
    esac
    if ! sysfs_attr_write "$csmr_p/scaling_max_freq" "$csmr_want" "$1/restore-scaling_max_freq.err"; then
        log_fail "[$csmr_name] scaling_max_freq=$csmr_want kHz was rejected ($(cat "$1/restore-scaling_max_freq.err" 2>/dev/null)), it reads $csmr_now kHz"
        return 1
    fi
    if csmr_back=$(sysfs_attr_wait_value "$csmr_p/scaling_max_freq" "$csmr_want" 1000); then
        log_info "[$csmr_name] scaling_max_freq restored to $csmr_want kHz from $csmr_now kHz, the firmware cap of $csmr_cap kHz seen at the start has lifted"
        return 0
    fi
    if is_unsigned_number "$csmr_back" && { [ "$csmr_back" = "$csmr_cap" ] || { [ "$csmr_back" -lt "$csmr_cap" ] && [ -n "$csmr_drv" ]; }; }; then
        log_warn "[$csmr_name] scaling_max_freq written back as $csmr_want kHz, held at $csmr_back kHz by the firmware cap of $csmr_cap kHz seen at the start${csmr_drv:+ ($csmr_drv)}, so the original user limit is in place"
        return 0
    fi
    log_fail "[$csmr_name] scaling_max_freq written back as $csmr_want kHz but reads $csmr_back kHz, above the firmware cap of $csmr_cap kHz seen at the start; caps: $(cpufreq_policy_cap_evidence "$csmr_p")"
    return 1
}

# cpufreq_saved_policies_restore <base-directory>
# Restore every policy saved under <base-directory>/* with
# cpufreq_policy_save and marked by cpufreq_policy_written or
# cpu_set_frequency (cpufreq_policy_written_read), through
# cpufreq_restore_policy_logged: first the saved per-policy boost, since
# with boost off the cpufreq core holds a freq QoS maximum at the highest
# base frequency (policy_set_boost(), boost_freq_req) and a boost
# frequency written back to scaling_max_freq would read that; then a limit
# is written back only while it reads a value the caller recorded, so a
# cooling or firmware cap present at the save is never written back as a
# user limit, then the governor and the userspace request. The maximum of a
# policy with a firmware cap found by cpufreq_policy_saved_max_check is
# restored first by cpufreq_saved_max_restore, which accepts a readback
# held by that cap. A restore that fails,
# for example while the policy has no online CPU, is retried once through
# cpufreq_restore_retry_pending. Returns 1 when something could not be
# restored.
# shellcheck disable=SC2034 # The cpufreq_* globals are read by the restore helpers.
cpufreq_saved_policies_restore() {
    cspr_rc=0
    for cspr_dir in "$1"/*; do
        [ -f "$cspr_dir/changed" ] || continue
        cspr_state=$(cat "$cspr_dir/original_state" 2>/dev/null)
        cpufreq_policy=$(cat "$cspr_dir/path" 2>/dev/null)
        cpufreq_evidence_dir=$cspr_dir
        cpufreq_governor=$(kv_get "$cspr_state" governor)
        cpufreq_min=$(kv_get "$cspr_state" min)
        cpufreq_max=$(kv_get "$cspr_state" max)
        cpufreq_request=$(kv_get "$cspr_state" setspeed)
        [ "$cpufreq_request" != none ] || cpufreq_request=""
        cpufreq_policy_written_read "$cspr_dir"
        if [ -f "$cspr_dir/boost" ]; then
            cspr_boost=$(cat "$cspr_dir/boost")
            if [ "$(cat "$cpufreq_policy/boost" 2>/dev/null)" != "$cspr_boost" ]; then
                if sysfs_attr_write "$cpufreq_policy/boost" "$cspr_boost" "$cspr_dir/restore-boost.err"; then
                    log_info "[${cpufreq_policy##*/}] boost restored to $cspr_boost before its limits"
                else
                    log_fail "Could not restore ${cpufreq_policy##*/} boost=$cspr_boost: $(cat "$cspr_dir/restore-boost.err" 2>/dev/null)"
                    cspr_rc=1
                fi
            fi
        fi
        if [ -s "$cspr_dir/max_cap" ] && [ -n "$(printf '%s' "$cpufreq_written_max" | tr -d ' ')" ]; then
            cpufreq_saved_max_restore "$cspr_dir" "$cpufreq_written_max" || cspr_rc=1
            cpufreq_written_max=""
        fi
        cpufreq_limits_log=""
        cpufreq_changed=1
        cpufreq_restore_policy_logged || [ "$?" -eq 3 ] || cspr_rc=1
        rm -f "$cspr_dir/changed"
    done
    cpufreq_restore_retry_pending || cspr_rc=1
    return "$cspr_rc"
}

# cpufreq_policy_state <policy-path>
# Print the DCVS state of a policy that a suite compares across an
# operation such as suspend: "governor=<g> min=<kHz> max=<kHz>
# setspeed=<kHz>|none boost=<0|1>|none cur=<kHz>", setspeed only under the
# userspace governor, boost only for a policy with a per-policy boost
# attribute, cur from scaling_cur_freq. Unreadable attributes read
# "unreadable". Read-only.
cpufreq_policy_state() {
    cpst_gov=$(cat "$1/scaling_governor" 2>/dev/null) || cpst_gov=unreadable
    cpst_speed=none
    [ "$cpst_gov" != userspace ] || cpst_speed=$(cat "$1/scaling_setspeed" 2>/dev/null) || cpst_speed=unreadable
    cpst_boost=none
    [ ! -e "$1/boost" ] || cpst_boost=$(cat "$1/boost" 2>/dev/null) || cpst_boost=unreadable
    printf 'governor=%s min=%s max=%s setspeed=%s boost=%s cur=%s\n' "$cpst_gov" \
        "$(cat "$1/scaling_min_freq" 2>/dev/null || printf unreadable)" \
        "$(cat "$1/scaling_max_freq" 2>/dev/null || printf unreadable)" \
        "$cpst_speed" "$cpst_boost" "$(cat "$1/scaling_cur_freq" 2>/dev/null || printf unreadable)"
}

# ---------- CPUFreq hotplug, stats and effective frequency helpers ----------
# cpufreq_policy_hotplug_cpus <policy-path>
# Print, space separated, the CPUs of the policy's related_cpus that are
# online and hot-pluggable (cpu_hotplug_capable_cpus), leaving out the boot
# CPU 0, which suites keep online (cpu_hotplug_without_boot_cpu). Returns 0
# when they are every CPU of the policy, so taking them offline leaves the
# policy inactive, 1 when some CPU of the policy stays online, and 2 when
# none can be taken offline or related_cpus is unreadable. Read-only.
cpufreq_policy_hotplug_cpus() {
    cphc_rel=$(cat "$1/related_cpus" 2>/dev/null) || return 2
    cphc_cap=$(cpu_hotplug_capable_cpus 2>/dev/null | tr '\n' ' ')
    cphc_out=""
    cphc_all=0
    for cphc_cpu in $cphc_rel; do
        case " $cphc_cap " in
            *" $cphc_cpu "*)
                if [ "$cphc_cpu" != 0 ]; then
                    cphc_out="${cphc_out:+$cphc_out }$cphc_cpu"
                    continue
                fi
                ;;
        esac
        cphc_all=1
    done
    [ -n "$cphc_out" ] || return 2
    printf '%s\n' "$cphc_out"
    return "$cphc_all"
}

# cpufreq_stats_table_total <snapshot>
# Check a cpufreq_stats_snapshot: total_trans must equal the sum of the
# trans_table cells, since cpufreq_stats_record_transition() counts every
# transition in both. The two are separate sysfs reads, so a governor that
# keeps changing the frequency (schedutil on a busy system) moves the
# counters between them; the snapshot's total_after, read right after the
# table, bounds that. Print "total=<n> table_sum=<n> total_after=<n|none>
# cells=<n>". Returns 0 when total_trans did not move during the read and
# equals the sum, 3 when it moved and the sum lies between the two reads
# (consistent, but only to within the transitions made meanwhile), 1 when
# the sum is outside them (or differs from an unmoved total) and 2 when the
# snapshot has no total or no trans_table (it fails with EFBIG beyond a
# page).
cpufreq_stats_table_total() {
    awk '
        $1 == "total" { total = $2; have = 1 }
        $1 == "total_after" { after = $2; moved = 1 }
        $1 == "trans" && NF == 4 { sum += $4; cells++ }
        $1 == "trans_table" && $2 == "unavailable" { gone = 1 }
        END {
            printf "total=%s table_sum=%d total_after=%s cells=%d\n", (have ? total : "none"), sum, (moved ? after : "none"), cells
            if (!have || gone || cells == 0) exit 2
            if (!moved || after + 0 == total + 0) exit (total + 0 != sum)
            if (after + 0 < total + 0) exit 1
            exit ((sum < total + 0 || sum > after + 0) ? 1 : 3)
        }' "$1" 2>/dev/null
}

# cpufreq_stats_monotonic <before-snapshot> <after-snapshot>
# Compare two cpufreq_stats_snapshot files of one policy with no reset in
# between: total_trans must not fall and the time_in_state of every
# frequency of <before-snapshot> must be listed after and not fall. Print
# "total <before>-><after> times=<n> ok" or the first regression. Returns 0
# when nothing fell, 1 on a regression and 2 when a snapshot lacks
# total_trans.
cpufreq_stats_monotonic() {
    awk '
        FNR == NR {
            if ($1 == "total") t0 = $2
            if ($1 == "time") { b[$2] = $3; nb++ }
            next
        }
        $1 == "total" { t1 = $2 }
        $1 == "time" { a[$2] = $3 }
        END {
            if (t0 == "" || t1 == "") { print "total_trans missing"; exit 2 }
            if (t1 + 0 < t0 + 0) { printf "total_trans fell %s->%s\n", t0, t1; exit 1 }
            for (f in b) {
                if (!(f in a)) { printf "time_in_state lost %s kHz (was %s)\n", f, b[f]; exit 1 }
                if (a[f] + 0 < b[f] + 0) { printf "time_in_state of %s kHz fell %s->%s\n", f, b[f], a[f]; exit 1 }
            }
            printf "total %s->%s times=%d ok\n", t0, t1, nb
        }' "$1" "$2" 2>/dev/null
}

# cpufreq_level_tolerance_pct <freq-kHz> <table-kHz>...
# Print the tolerance, in percent of <freq-kHz>, that accepts a reading one
# table level away: the larger gap to the next lower and next higher table
# frequency, at least 1. A frequency read back from hardware or firmware
# can land on a neighbouring level. Returns 1 for a non-numeric frequency.
cpufreq_level_tolerance_pct() {
    is_unsigned_number "$1" && [ "$1" -gt 0 ] || return 1
    cltp_f=$1
    shift
    printf '%s\n' "$@" | tr ' ' '\n' | awk -v f="$cltp_f" '
        $1 ~ /^[0-9]+$/ && $1 < f && $1 > lo { lo = $1 }
        $1 ~ /^[0-9]+$/ && $1 > f && (hi == "" || $1 < hi) { hi = $1 }
        END {
            gap = 0
            if (lo != "") gap = f - lo
            if (hi != "" && hi - f > gap) gap = hi - f
            pct = gap * 100 / f
            if (pct < 1) pct = 1
            printf "%.2f\n", pct
        }'
}

# cpufreq_known_defect_note <policy-path> [observed-kHz] [request-kHz]
# Print, with a leading space and in parentheses for a FAIL message, the
# open kernel issue or posted fix that matches a frequency not following a
# request on this SoC and driver (platform_identity_matches); nothing
# otherwise:
# - qualcomm-linux/kernel#1763, qcom-cpufreq-hw on QCM2290 (RB1), when the
#   highest reading [observed-kHz] is above cpuinfo_max_freq;
# - qualcomm-linux/kernel#1793, qcom-cpufreq-hw on QCS6490 (RB3 Gen 2),
#   when [observed-kHz] is above the request [request-kHz]
#   (scaling_cur_freq) but inside the cpuinfo range;
# - qcom-cpufreq-hw on any SoC, when [observed-kHz] is [request-kHz]
#   rounded down to a multiple of the 19.2 MHz XO: the GPLL0 row (300000
#   kHz) read back as its L value times XO (288000 kHz), recorded on
#   qualcomm-linux/kernel#1793, which the posted "cpufreq: qcom-cpufreq-hw:
#   report the GPLL0 row at its real frequency" (Message-Id
#   20261223-qcom-cpufreq-hw-fixes-v1-3-5ac11efbcc23@oss.qualcomm.com)
#   fixes for SM8250, SM8350 and SC7280;
# - qualcomm-linux/kernel#1764, scmi-cpufreq on SM8750, where requests are
#   not applied.
# Read-only.
cpufreq_known_defect_note() {
    ckdn_max=$(read_first_line "${1:-}/cpuinfo_max_freq" 2>/dev/null)
    is_unsigned_number "${2:-}" && is_unsigned_number "$ckdn_max" || ckdn_max=""
    case "$(read_first_line "${1:-}/scaling_driver" 2>/dev/null)" in
        qcom-cpufreq-hw)
            [ -n "$ckdn_max" ] || return 0
            if [ "$2" -gt "$ckdn_max" ]; then
                platform_identity_matches qcom,qcm2290 || return 0
                printf ' (qualcomm-linux/kernel#1763: on QCM2290/RB1 qcom-cpufreq-hw reports cpuinfo_cur_freq above cpuinfo_max_freq %s kHz)' "$ckdn_max"
            elif is_unsigned_number "${3:-}" && [ "$2" -gt "$3" ]; then
                platform_identity_matches qcom,qcs6490 || return 0
                printf ' (qualcomm-linux/kernel#1793: on QCS6490/RB3 Gen 2 qcom-cpufreq-hw (epss) cpuinfo_cur_freq reads above the request %s kHz)' "$3"
            elif is_unsigned_number "${3:-}" && [ "$2" -lt "$3" ] && [ $(($3 - $2)) -lt 19200 ] && [ $(($2 % 19200)) -eq 0 ]; then
                printf ' (qcom-cpufreq-hw reports the GPLL0 row %s kHz as its L value times the 19.2 MHz XO, %s kHz, recorded on qualcomm-linux/kernel#1793; fix posted upstream: "cpufreq: qcom-cpufreq-hw: report the GPLL0 row at its real frequency", Message-Id 20261223-qcom-cpufreq-hw-fixes-v1-3-5ac11efbcc23@oss.qualcomm.com)' "$3" "$2"
            fi
            ;;
        scmi*)
            platform_identity_matches qcom,sm8750 || return 0
            printf ' (qualcomm-linux/kernel#1764: scmi-cpufreq requests are not applied on SM8750)'
            ;;
    esac
}

# cpufreq_concurrency_overlap <concurrency-log> [policy]
# Summarize the client lines cpufreq_concurrency_run printed, over every
# client that ran (rc other than 5) or those of [policy]: print
# "clients=<n> overlap_cs=<cs> hp_cycles=<n> inactive=<n> busy=<n>
# max_hotplug_ms=<ms> removed=<n>", overlap_cs being the time all of them
# ran together (latest start to earliest end, 0 when they did not overlap),
# hp_cycles the hotplug writes of the hp clients, inactive the cycles that
# left a policy without an online CPU and removed the rate_limit_us writes
# that found the schedutil tunables gone. Returns 1 when no client ran.
cpufreq_concurrency_overlap() {
    awk -v pol="${2:-}" '
        /^client=/ {
            split($1, c, "=")
            if (pol != "" && index(c[2], pol ".") != 1) next
            split("", v)
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                v[kv[1]] = kv[2]
            }
            if (v["rc"] == 5 || v["start_cs"] == "") next
            n++
            if (v["start_cs"] + 0 > ms) ms = v["start_cs"] + 0
            if (me == "" || v["end_cs"] + 0 < me) me = v["end_cs"] + 0
            busy += v["busy"]
            inact += v["inactive"]
            rem += v["removed"]
            if (c[2] ~ /\.hp\./) hp += v["ops"]
            if (v["max_hotplug_ms"] + 0 > mh) mh = v["max_hotplug_ms"] + 0
        }
        END {
            if (!n) exit 1
            ov = me - ms
            if (ov < 0) ov = 0
            printf "clients=%d overlap_cs=%d hp_cycles=%d inactive=%d busy=%d max_hotplug_ms=%d removed=%d\n", n, ov, hp, inact, busy, mh, rem
        }' "$1"
}
