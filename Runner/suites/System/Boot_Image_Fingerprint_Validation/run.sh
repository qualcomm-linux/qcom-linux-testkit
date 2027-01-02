#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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
TESTNAME="Boot_Image_Fingerprint_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

FINGERPRINT=""
KERNEL_FINGERPRINT=""
ROOTFS_FINGERPRINT=""
FIRMWARE_FINGERPRINT=""
ROOTFS_FILES="/etc/os-release /usr/lib/os-release /etc/issue /etc/build /etc/version"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Check that the running kernel, the rootfs and, where the firmware publishes
SMBIOS, the firmware belong to the build under test.
  --fingerprint <id>           Build ID expected in the kernel and the rootfs
  --kernel-fingerprint <id>    ID expected in /proc/version (default: --fingerprint)
  --rootfs-fingerprint <id>    ID expected in a rootfs identity file (default: --fingerprint)
  --rootfs-files "<paths>"     Files searched for the rootfs ID
                               (default: $ROOTFS_FILES)
  --firmware-fingerprint <id>  ID expected in the SMBIOS BIOS version (explicit only)
EOF
}

# parse_args <arguments>...
# Parse explicit values before reading any runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --fingerprint) FINGERPRINT="$2" ;;
            --kernel-fingerprint) KERNEL_FINGERPRINT="$2" ;;
            --rootfs-fingerprint) ROOTFS_FINGERPRINT="$2" ;;
            --rootfs-files) ROOTFS_FILES="$2" ;;
            --firmware-fingerprint) FIRMWARE_FINGERPRINT="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"
KERNEL_FINGERPRINT="${KERNEL_FINGERPRINT:-$FINGERPRINT}"
ROOTFS_FINGERPRINT="${ROOTFS_FINGERPRINT:-$FINGERPRINT}"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed uname; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed and uname"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

# ---------- Running kernel identity ----------
if ! cat /proc/version >"$OUT_DIR/proc-version.txt" 2>/dev/null || [ ! -s "$OUT_DIR/proc-version.txt" ]; then
    test_result_finish FAIL "/proc/version is unreadable, the running kernel cannot be identified"
fi
log_file_with_label "PROC-VERSION" "$OUT_DIR/proc-version.txt"
running_release=$(uname -r)
version_release=$(awk '$1 == "Linux" && $2 == "version" { print $3; exit }' "$OUT_DIR/proc-version.txt")
# meta-qcom appends -g<sha12> of the kernel source revision to the release
# (recipes-kernel/linux/linux-qcom-localversion.inc), other kernels may not.
kernel_source=$(printf '%s\n' "$running_release" | sed -n 's/.*-g\([0-9a-f]\{12,40\}\).*/\1/p')
log_info "Kernel release uname=$running_release proc_version=${version_release:-unparsed} source_revision=${kernel_source:-not-in-release}"
if [ -z "$version_release" ]; then
    test_result_record FAIL "/proc/version has no 'Linux version <release>' banner"
elif [ "$version_release" = "$running_release" ]; then
    test_result_record PASS "/proc/version and uname agree on the running kernel release $running_release"
else
    test_result_record FAIL "/proc/version release $version_release differs from uname -r $running_release"
fi

# ---------- Rootfs belongs to the running kernel ----------
# A rootfs built with another kernel ships another /lib/modules/<release>
# tree, the sign of a stale or mixed image.
modules_state=$(kernel_config_state CONFIG_MODULES 2>/dev/null || true)
modules_dir=""
for candidate in "/lib/modules/$running_release" "/usr/lib/modules/$running_release"; do
    if [ -d "$candidate" ]; then
        modules_dir="$candidate"
        break
    fi
done
available_trees=$(
    for tree in /lib/modules/* /usr/lib/modules/*; do
        [ -d "$tree" ] && printf '%s\n' "${tree##*/}"
    done | sort -u | tr '\n' ' ' | sed 's/ $//'
)
log_info "Module trees in the rootfs: ${available_trees:-none}, CONFIG_MODULES=${modules_state:-unreadable}"
if [ "$modules_state" = n ]; then
    log_info "The running kernel is built without module support, no module tree is expected"
elif [ -z "$modules_dir" ]; then
    test_result_record FAIL "The rootfs has no module tree for the running kernel $running_release (trees: ${available_trees:-none}), kernel and rootfs come from different builds"
elif [ ! -s "$modules_dir/modules.dep" ] && [ ! -s "$modules_dir/modules.dep.bin" ]; then
    test_result_record FAIL "$modules_dir has no modules.dep, the module tree of the running kernel was not installed by depmod"
else
    test_result_record PASS "The rootfs ships the module tree of the running kernel at $modules_dir"
fi

# ---------- Rootfs identity (os-release) ----------
os_release=""
for candidate in /etc/os-release /usr/lib/os-release; do
    if [ -r "$candidate" ] && [ -s "$candidate" ]; then
        os_release="$candidate"
        break
    fi
done
if [ -z "$os_release" ]; then
    test_result_record FAIL "Neither /etc/os-release nor /usr/lib/os-release is readable, the rootfs build cannot be identified"
else
    log_file_with_label "OS-RELEASE $os_release" "$os_release"
    os_id=$(sed -n 's/^ID=//p' "$os_release" | tr -d '"' | head -n 1)
    os_version=$(sed -n -e 's/^VERSION_ID=//p' -e 's/^VERSION=//p' -e 's/^BUILD_ID=//p' -e 's/^IMAGE_VERSION=//p' "$os_release" | tr -d '"' | head -n 1)
    if [ -n "$os_id" ] && [ -n "$os_version" ]; then
        test_result_record PASS "Rootfs identity in $os_release: ID=$os_id version=$os_version"
    else
        test_result_record FAIL "$os_release lacks ID or every version field (VERSION_ID, VERSION, BUILD_ID, IMAGE_VERSION)"
    fi
fi

# ---------- Firmware identity (SMBIOS) ----------
dmi_dir=/sys/class/dmi/id
bios_version=""
if [ -r "$dmi_dir/bios_version" ]; then
    bios_version=$(cat "$dmi_dir/bios_version" 2>/dev/null)
    log_info "SMBIOS firmware vendor=$(cat "$dmi_dir/bios_vendor" 2>/dev/null) version=$bios_version date=$(cat "$dmi_dir/bios_date" 2>/dev/null) board=$(cat "$dmi_dir/board_name" 2>/dev/null)"
else
    log_info "The firmware publishes no SMBIOS BIOS version ($dmi_dir/bios_version absent)"
fi

# ---------- Expected build IDs (job parameters) ----------
if [ -n "$KERNEL_FINGERPRINT" ]; then
    if grep -qF -- "$KERNEL_FINGERPRINT" "$OUT_DIR/proc-version.txt"; then
        test_result_record PASS "Expected kernel fingerprint $KERNEL_FINGERPRINT is in /proc/version"
    else
        test_result_record FAIL "Expected kernel fingerprint $KERNEL_FINGERPRINT is not in /proc/version, the board runs another kernel"
    fi
else
    log_info "No kernel fingerprint given, only the kernel and rootfs consistency is judged"
fi

if [ -n "$ROOTFS_FINGERPRINT" ]; then
    rootfs_found=""
    rootfs_checked=""
    for candidate in $ROOTFS_FILES; do
        [ -r "$candidate" ] || continue
        rootfs_checked="$rootfs_checked $candidate"
        if grep -qF -- "$ROOTFS_FINGERPRINT" "$candidate"; then
            rootfs_found="$candidate"
            break
        fi
    done
    if [ -n "$rootfs_found" ]; then
        test_result_record PASS "Expected rootfs fingerprint $ROOTFS_FINGERPRINT is in $rootfs_found"
    elif [ -z "$rootfs_checked" ]; then
        test_result_record FAIL "None of the rootfs identity files ($ROOTFS_FILES) is readable"
    else
        test_result_record FAIL "Expected rootfs fingerprint $ROOTFS_FINGERPRINT is in none of$rootfs_checked, the board runs another rootfs"
    fi
else
    log_info "No rootfs fingerprint given"
fi

if [ -n "$FIRMWARE_FINGERPRINT" ]; then
    if [ -z "$bios_version" ]; then
        test_result_record SKIP "Firmware fingerprint $FIRMWARE_FINGERPRINT not judged, this firmware publishes no SMBIOS BIOS version, check it on the boot console"
    else
        case "$bios_version" in
            *"$FIRMWARE_FINGERPRINT"*)
                test_result_record PASS "Expected firmware fingerprint $FIRMWARE_FINGERPRINT is in the SMBIOS BIOS version $bios_version"
                ;;
            *)
                test_result_record FAIL "Expected firmware fingerprint $FIRMWARE_FINGERPRINT is not in the SMBIOS BIOS version $bios_version, the board runs other firmware"
                ;;
        esac
    fi
fi

log_info "BOOT-IMAGE-IDENTITY kernel=$running_release kernel_source=${kernel_source:-none} os_id=${os_id:-none} os_version=${os_version:-none} bios_version=${bios_version:-none}"
test_result_finish
