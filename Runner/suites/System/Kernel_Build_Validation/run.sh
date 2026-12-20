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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
TESTNAME="Kernel_Build_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXPECTED_RELEASE=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate that the running kernel matches the rootfs module tree and, optionally, a deployment release.
  --expected-release <value>  Optional exact expected uname -r value
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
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
            --expected-release)
                EXPECTED_RELEASE="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed, tr and uname"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if ! uname -r >"$OUT_DIR/kernel-release.log"; then
    test_result_finish FAIL "Cannot read the running kernel release"
fi
release=$(cat "$OUT_DIR/kernel-release.log")
if [ -z "$release" ]; then
    test_result_finish FAIL "The running kernel release is empty"
fi
log_info "Running kernel release=$release, expected=${EXPECTED_RELEASE:-not supplied}"

# The rootfs module tree is produced by the same kernel build. A loaded module
# without a tree for the running release, or a tree that depmod never indexed,
# means the kernel and rootfs were deployed from different builds.
module_check=""
if [ ! -r /proc/modules ]; then
    log_info "Module tree check not applicable: /proc/modules is absent (CONFIG_MODULES disabled)"
else
    loaded=$(awk 'END { print NR }' /proc/modules)
    ls -1 /lib/modules /usr/lib/modules >"$OUT_DIR/module-trees.log" 2>&1 || true
    log_file_with_label "MODULE-TREES" "$OUT_DIR/module-trees.log"
    if tree=$(kernel_module_tree_dir "$release"); then
        if [ ! -s "$tree/modules.dep" ] && [ ! -s "$tree/modules.builtin" ]; then
            test_result_record FAIL "Module tree=$tree for release=$release has neither modules.dep nor modules.builtin, run depmod in the image build"
            module_check=fail
        else
            log_info "Rootfs module tree=$tree matches release=$release, loaded modules=$loaded"
            module_check=pass
        fi
    elif [ "$loaded" -gt 0 ]; then
        test_result_record FAIL "$loaded modules are loaded but the rootfs has no module tree for release=$release, deploy the kernel and rootfs from the same build"
        module_check=fail
    else
        log_info "No module tree for release=$release and no loaded modules, module consistency not checked"
    fi
fi

if [ -n "$EXPECTED_RELEASE" ]; then
    if [ "$release" = "$EXPECTED_RELEASE" ]; then
        test_result_record PASS "Running kernel release matches expected=$EXPECTED_RELEASE"
    else
        test_result_record FAIL "Running kernel release=$release differs from expected=$EXPECTED_RELEASE"
    fi
elif [ "$module_check" = pass ]; then
    test_result_record PASS "Running kernel release=$release matches the rootfs module tree, no deployment expectation was supplied"
elif [ "$module_check" != fail ]; then
    test_result_finish SKIP "Running kernel release=$release has no independent expectation or module tree, provide --expected-release from the kernel build metadata"
fi

test_result_finish
