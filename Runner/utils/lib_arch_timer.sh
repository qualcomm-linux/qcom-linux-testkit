#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers shared by the Arch_Timer_* suites. Expects PROC_INTR to name the
# interrupts file (default /proc/interrupts).

# uptime_cs: print /proc/uptime in 1/100 s.
uptime_cs() {
    awk '{ printf "%d\n", $1 * 100 + 0.5 }' /proc/uptime 2>/dev/null
}

# timer_counts: print "<cpu> <count>" per CPU summed over arch timer lines.
timer_counts() {
    PROC_INTR="${PROC_INTR:-/proc/interrupts}"
    awk '
    NR == 1 { for (i = 1; i <= NF; i++) name[i] = $i; n = NF; next }
    tolower($0) ~ /arch_timer|arch timer|arch_mem_timer/ {
        for (i = 1; i <= n; i++) {
            v = $(i + 1)
            if (v ~ /^[0-9]+$/) sum[name[i]] += v
        }
    }
    END { for (c in sum) print tolower(c), sum[c] }' "$PROC_INTR" 2>/dev/null
}

# count_for <file> <cpuN>: print the count of one CPU from a timer_counts file.
count_for() {
    awk -v c="$2" '$1 == c { print $2 }' "$1"
}


# at_online_cpus <sysfs-online-string>: print online CPU numbers, space separated.
at_online_cpus() {
    awk -v r="$1" 'BEGIN{n=split(r,a,","); for(i=1;i<=n;i++){m=split(a[i],b,"-"); if(m==2){for(j=b[1];j<=b[2];j++)printf "%d ",j}else printf "%d ",b[1]}}'
}
