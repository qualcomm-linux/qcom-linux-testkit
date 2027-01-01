# Lock_Futex_Stability

Repeats the futex mutual exclusion run of
Lock_Futex_Mutual_Exclusion_Validation and the file lock run of
Lock_File_Locks_Validation for `--iterations` rounds (default 10). Each round
gets one verdict line: every check of both clients passes, no `/proc/locks`
entry refers to the round's files after it (no lock outlives its holders),
and the round's kernel log window carries no lock fault. The suite passes
when every round is clean.

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

## Usage

    ./run.sh [--iterations N] [--workers N|auto] [--mutex-iterations M]
             [--file-iterations M] [--wait-bound-ms MS] [--round-timeout S]
