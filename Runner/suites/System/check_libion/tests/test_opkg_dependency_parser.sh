#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
set -eu

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
SUITE_DIR="$(
    cd "$SCRIPT_DIR/.." || exit 1
    pwd
)"
FIXTURE_DIR="$SCRIPT_DIR/fixtures"
ACTUAL_FILE=$(mktemp "${TMPDIR:-/tmp}/check-libion-dependencies.XXXXXX") || exit 1
trap 'rm -f "$ACTUAL_FILE"' 0

awk -f "$SUITE_DIR/opkg_status_dependencies.awk" \
    "$FIXTURE_DIR/opkg-depends-version-epoch.status" >"$ACTUAL_FILE"
diff -u "$FIXTURE_DIR/opkg-depends-version-epoch.expected" "$ACTUAL_FILE"

if ! grep -qiE \
    '(^|[^[:alnum:]_.+-])libion([[:alnum:]_.+-]*)([^[:alnum:]_.+-]|$)' \
    "$ACTUAL_FILE"; then
    echo "[FAIL] Version-epoch fixture did not retain the libion dependency" >&2
    exit 1
fi

echo "[PASS] opkg Depends parser preserves version epochs and following dependencies"
