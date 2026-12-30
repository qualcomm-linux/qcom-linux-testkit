#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="Ptest_Package_Negative_Validation"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

write_early_fail() {
    echo "$TEST_NAME FAIL" > "$RES_FILE"
    echo "[FAIL] $1" >&2
    exit 0
}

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
    write_early_fail "Could not find init_env, starting at $SCRIPT_DIR"
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_ptest.sh"

test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TEST_NAME interrupted by a signal"' HUP INT TERM

PACKAGE="ptest-fixture"
PTEST_ROOT="${PTEST_ROOT:-/usr/lib}"
OUT_DIR="$SCRIPT_DIR/results"
FIXTURE_TIMEOUT="3"

usage() {
    cat <<USAGE
Usage: $0 [options]
  --package NAME       package under test (default $PACKAGE)
  --ptest-root DIR     directory holding <package>/ptest (default $PTEST_ROOT)
  --out-dir DIR        evidence directory (default $OUT_DIR)
  --fixture-timeout N  runner timeout for the hanging fixture, seconds (default $FIXTURE_TIMEOUT)
  -h, --help          this text
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --package) [ $# -ge 2 ] || test_result_finish FAIL "--package needs a value"; PACKAGE="$2"; shift 2 ;;
        --ptest-root) [ $# -ge 2 ] || test_result_finish FAIL "--ptest-root needs a value"; PTEST_ROOT="$2"; shift 2 ;;
        --out-dir) [ $# -ge 2 ] || test_result_finish FAIL "--out-dir needs a value"; OUT_DIR="$2"; shift 2 ;;
        --fixture-timeout) [ $# -ge 2 ] || test_result_finish FAIL "--fixture-timeout needs a value"; FIXTURE_TIMEOUT="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done

if ! ptest_valid_name "$PACKAGE"; then
    test_result_finish FAIL "invalid --package value '$PACKAGE': use letters, digits and . _ + -"
fi
ptest_require_positive FIXTURE_TIMEOUT "$FIXTURE_TIMEOUT"

ptest_log_dir_init "$OUT_DIR" || test_result_finish FAIL "cannot create evidence directory $OUT_DIR"
log_info "Starting $TEST_NAME: package=$PACKAGE ptest-root=$PTEST_ROOT out=$OUT_DIR"
ptest_env_report
if ! command -v ptest-runner >/dev/null 2>&1; then
    test_result_finish SKIP "ptest-runner not found: this image installs no ptest packages (no qcom image adds ptest-runner or the ptest-pkgs image feature; OSTree/SOTA builds also opt the ptest distro feature out)"
fi

FX=""
neg_cleanup() {
    if [ -n "$FX" ] && [ -d "$FX" ]; then
        rm -rf "$FX"
    fi
    return 0
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=neg_cleanup
for base in "${TMPDIR:-/tmp}" "$OUT_DIR"; do
    FX=$(mktemp -d "$base/ptest-fixture.XXXXXX" 2>/dev/null) || continue
    printf '#!/bin/sh
exit 0
' >"$FX/probe" && chmod 755 "$FX/probe"
    if "$FX/probe" 2>/dev/null; then
        break
    fi
    log_info "fixture directory $FX is mounted noexec, trying the next location"
    rm -rf "$FX"
    FX=""
done
if [ -z "$FX" ]; then
    test_result_finish SKIP "no executable directory for the synthetic ptest fixtures (tried \${TMPDIR:-/tmp} and $OUT_DIR, all noexec or not writable)"
fi
log_info "Fixture directory: $FX"

mkfx() {
    mkdir -p "$FX/$1/ptest" || test_result_finish FAIL "cannot create fixture $1"
    printf '#!/bin/sh\n%s\n' "$2" >"$FX/$1/ptest/run-ptest"
    chmod 755 "$FX/$1/ptest/run-ptest"
}
mkfx fxpass 'echo "PASS: alpha"; echo "SKIP: beta"; exit 0'
mkfx fxfail 'echo "PASS: alpha"; echo "FAIL: gamma"; exit 1'
mkfx fxhang "echo \$\$ > $FX/hang.pid; echo 'PASS: before-hang'; exec sleep 120"

check_case() {
    cc_pkg="$1"
    cc_to="$2"
    cc_log="$OUT_DIR/neg_$cc_pkg.log"
    ptest_run "$cc_pkg" "$FX" "$cc_to" "$cc_log"
    ptest_parse "$cc_pkg" "$cc_log" "$OUT_DIR/neg_$cc_pkg.fails"
    log_info "case $cc_pkg: rc=$PT_RC begin=$PT_BEGIN end=$PT_END pass=$PT_PASS fail=$PT_FAIL skip=$PT_SKIP elapsed_ms=$PT_ELAPSED_MS"
    head -n 20 "$cc_log"
}

# 1. clean ptest: markers, one PASS, one SKIP, status 0
check_case fxpass 30
if [ "$PT_BEGIN" -eq 1 ] && [ "$PT_END" -eq 1 ] && [ "$PT_PASS" -eq 1 ] && [ "$PT_SKIP" -eq 1 ] && [ "$PT_FAIL" -eq 0 ] && [ "$PT_RC" -eq 0 ]; then
    test_result_record PASS "clean ptest: BEGIN/END, 1 PASS, 1 SKIP, rc 0"
else
    test_result_record FAIL "clean ptest was mis-reported (begin=$PT_BEGIN end=$PT_END pass=$PT_PASS skip=$PT_SKIP fail=$PT_FAIL rc=$PT_RC, expected 1/1/1/1/0/0)"
fi

# 2. failing ptest: the FAIL line is reported and the status is non-zero
check_case fxfail 30
ptest_classify_fails "$OUT_DIR/neg_fxfail.fails" ""
ptest_verdict fxfail "$PT_RC"
if [ "$PT_FAIL" -eq 1 ] && [ "$PT_RC" -ne 0 ] && [ "$PT_VERDICT" = FAIL ]; then
    test_result_record PASS "failing ptest: FAIL line counted, rc $PT_RC, verdict FAIL"
else
    test_result_record FAIL "failing ptest was mis-reported (fail=$PT_FAIL rc=$PT_RC verdict=$PT_VERDICT, expected 1, non-zero, FAIL)"
fi
ptest_classify_fails "$OUT_DIR/neg_fxfail.fails" "gamma"
if [ "$PT_KNOWN" -eq 1 ] && [ "$PT_UNEXPECTED" -eq 0 ]; then
    test_result_record PASS "expected-fail name 'gamma' is accepted as known"
else
    test_result_record FAIL "expected-fail matching broken (known=$PT_KNOWN unexpected=$PT_UNEXPECTED, expected 1/0)"
fi

# 3. hanging ptest: the runner timeout must end it, bounded, without PASS verdict
check_case fxhang "$FIXTURE_TIMEOUT"
ptest_verdict fxhang "$PT_RC"
LIMIT_MS=$(((FIXTURE_TIMEOUT + 30) * 1000))
if [ "$PT_VERDICT" = FAIL ] && [ "$PT_ELAPSED_MS" -lt "$LIMIT_MS" ]; then
    test_result_record PASS "hanging ptest ended in ${PT_ELAPSED_MS} ms (limit ${LIMIT_MS} ms) with verdict FAIL: $PT_REASON"
else
    test_result_record FAIL "hanging ptest: elapsed ${PT_ELAPSED_MS} ms (limit ${LIMIT_MS} ms), verdict=$PT_VERDICT rc=$PT_RC; the timeout did not stop it or it was reported as PASS"
fi
if [ -r "$FX/hang.pid" ]; then
    HP=$(cat "$FX/hang.pid")
    if [ -n "$HP" ] && kill -0 "$HP" 2>/dev/null; then
        log_warn "hanging fixture pid $HP still alive after the runner timeout, killing it"
        kill -9 "$HP" 2>/dev/null
    fi
fi

# 4. unknown package: not run, no BEGIN marker, no PASS line
check_case no_such_ptest 10
if [ "$PT_BEGIN" -eq 0 ] && [ "$PT_PASS" -eq 0 ]; then
    test_result_record PASS "unknown package: nothing was run (rc $PT_RC)"
else
    test_result_record FAIL "unknown package produced a run (begin=$PT_BEGIN pass=$PT_PASS rc=$PT_RC)"
fi
test_result_finish
