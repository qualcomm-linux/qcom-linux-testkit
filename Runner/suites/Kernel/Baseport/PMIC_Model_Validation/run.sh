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

TESTNAME="PMIC_Model_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Optional inputs, normally passed from the LAVA yaml params:
#   PMIC_ALLOWED_MODELS    space or comma separated model names. When set, the
#                          primary pmic_model must be one of them.
#   SHOW_PMIC_IDENTIFIERS  1 prints the model names and revisions. The default
#                          0 keeps them out of the logs and the messages.
PMIC_ALLOWED_MODELS="${PMIC_ALLOWED_MODELS:-}"
SHOW_PMIC_IDENTIFIERS="${SHOW_PMIC_IDENTIFIERS:-0}"

# pmicv_shown <value>
# Prints the value only when identifiers are enabled.
pmicv_shown() {
    if [ "$SHOW_PMIC_IDENTIFIERS" = "1" ]; then
        printf '%s' "$1"
    else
        printf '%s' "<hidden>"
    fi
}

# pmicv_valid_token <text>
# A PMIC model name is one token of letters, digits, underscore, plus and minus.
pmicv_valid_token() {
    case "$1" in
        ''|*[!A-Za-z0-9_+-]*)
            return 1
            ;;
    esac
    return 0
}

# pmicv_valid_rev <text>
# A revision is <major>.<minor> with both parts unsigned integers.
pmicv_valid_rev() {
    case "$1" in
        *.*)
            ;;
        *)
            return 1
            ;;
    esac
    pvr_major=${1%%.*}
    pvr_minor=${1#*.}
    is_unsigned_number "$pvr_major" && is_unsigned_number "$pvr_minor"
}

# pmicv_unknown_entry <text>
# Returns 0 for "unknown (<n>)", which the kernel prints for a PMIC model number
# it has no name for.
pmicv_unknown_entry() {
    case "$1" in
        "unknown ("*")")
            pue_num=${1#"unknown ("}
            pue_num=${pue_num%")"}
            is_unsigned_number "$pue_num"
            return $?
            ;;
    esac
    return 1
}

# pmicv_parse_line <line>
# Parses one pmic_model_array line. Sets PMICV_NAME and PMICV_REV.
# Returns: 0 for "<name> <major>.<minor>", 1 for "unknown (<n>)", 2 otherwise.
pmicv_parse_line() {
    PMICV_NAME=""
    PMICV_REV=""
    if pmicv_unknown_entry "$1"; then
        return 1
    fi
    ppl_name=""
    ppl_rev=""
    ppl_extra=""
    read -r ppl_name ppl_rev ppl_extra <<EOF
$1
EOF
    pmicv_valid_token "$ppl_name" || return 2
    [ -z "$ppl_extra" ] || return 2
    pmicv_valid_rev "$ppl_rev" || return 2
    PMICV_NAME="$ppl_name"
    PMICV_REV="$ppl_rev"
    return 0
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Report a missing base utility here, up front. Package recovery is left to the
# shared provider, which honors TESTKIT_IMAGE_ONLY. socinfra_debugfs_root uses
# grep, and the allowed-model list is split with tr.
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat tr grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

case "$SHOW_PMIC_IDENTIFIERS" in
    0|1)
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: SHOW_PMIC_IDENTIFIERS must be 0 or 1"
        ;;
esac

# debugfs and the qcom_socinfo directory are optional: they need CONFIG_DEBUG_FS,
# a mount and a socinfo driver that exposes the PMIC files. Their absence is a SKIP.
if ! debugfs_root=$(socinfra_debugfs_root); then
    test_result_finish "SKIP" "$TESTNAME SKIP: debugfs is not mounted or not readable, so qcom_socinfo is unavailable (mount -t debugfs debugfs /sys/kernel/debug, run as root)"
fi
socinfo_dir="$debugfs_root/qcom_socinfo"
if [ ! -d "$socinfo_dir" ] || [ ! -r "$socinfo_dir" ] || [ ! -x "$socinfo_dir" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $socinfo_dir is not available, the kernel does not expose socinfo in debugfs"
fi
model_file="$socinfo_dir/pmic_model"
array_file="$socinfo_dir/pmic_model_array"
rev_file="$socinfo_dir/pmic_die_rev"
if [ ! -e "$model_file" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $model_file is not exposed by this socinfo version"
fi

# From here on the interface exists, so a missing or malformed value is a failure.
if ! pmic_model=$(cat "$model_file" 2>/dev/null); then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot read pmic_model"
fi
# The kernel prints "unknown (<n>)" when it has no name for a PMIC model number. For
# the primary PMIC that is a failure: the main PMIC must have a known model name.
if pmicv_unknown_entry "$pmic_model"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: pmic_model is unknown to the kernel, the primary PMIC has no model name"
fi
if ! pmicv_valid_token "$pmic_model"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: pmic_model is not a single model name"
fi
if [ "$SHOW_PMIC_IDENTIFIERS" = "1" ]; then
    log_info "pmic_model=$pmic_model"
fi

# The PMIC list is optional in older socinfo versions; when it exists it is checked.
pmic_total=0
pmic_unknown=0
pmic_bad=0
bad_lines=""
first_unknown=0
first_name=""
first_rev=""
array_present=0
if [ -e "$array_file" ]; then
    array_present=1
    if ! [ -r "$array_file" ]; then
        test_result_record "FAIL" "pmic_model_array exists but cannot be read"
    else
        line_no=0
        while IFS= read -r array_line || [ -n "$array_line" ]; do
            line_no=$((line_no + 1))
            pmicv_parse_line "$array_line"
            parse_rc=$?
            case "$parse_rc" in
                0)
                    pmic_total=$((pmic_total + 1))
                    # The first entry is the primary PMIC. Keep its name and
                    # revision for the comparison with pmic_model and pmic_die_rev.
                    if [ "$line_no" -eq 1 ]; then
                        first_name="$PMICV_NAME"
                        first_rev="$PMICV_REV"
                    fi
                    ;;
                1)
                    pmic_total=$((pmic_total + 1))
                    pmic_unknown=$((pmic_unknown + 1))
                    # The first entry is the primary PMIC, so it must have a known
                    # model. An unknown entry later in the list is only counted.
                    if [ "$line_no" -eq 1 ]; then
                        first_unknown=1
                    fi
                    ;;
                *)
                    pmic_bad=$((pmic_bad + 1))
                    bad_lines="$bad_lines $line_no"
                    ;;
            esac
        done <"$array_file"
        log_info "PMIC entries: total=$pmic_total unknown_to_kernel=$pmic_unknown malformed=$pmic_bad"
        if [ "$SHOW_PMIC_IDENTIFIERS" = "1" ]; then
            log_file_with_label "PMIC-MODEL-ARRAY" "$array_file"
        fi
        if [ "$first_unknown" -eq 1 ]; then
            test_result_record "FAIL" "the first entry of pmic_model_array is unknown to the kernel, the primary PMIC has no model name"
        fi
        if [ "$pmic_bad" -gt 0 ]; then
            test_result_record "FAIL" "pmic_model_array has $pmic_bad malformed line(s) (line numbers:$bad_lines)"
        fi
        if [ "$pmic_total" -eq 0 ] && [ "$pmic_bad" -eq 0 ]; then
            test_result_record "FAIL" "pmic_model_array is empty"
        fi
        if [ -n "$first_name" ] && [ "$first_name" != "$pmic_model" ]; then
            test_result_record "FAIL" "pmic_model $(pmicv_shown "$pmic_model") differs from the first entry $(pmicv_shown "$first_name") of pmic_model_array"
        fi
    fi
fi

# The die revision belongs to the primary PMIC, so it must equal, exactly, the
# revision of the first entry of pmic_model_array.
if [ -e "$rev_file" ]; then
    if ! die_rev=$(cat "$rev_file" 2>/dev/null); then
        test_result_record "FAIL" "pmic_die_rev exists but cannot be read"
    elif ! pmicv_valid_rev "$die_rev"; then
        test_result_record "FAIL" "pmic_die_rev is not a <major>.<minor> revision"
    else
        if [ "$SHOW_PMIC_IDENTIFIERS" = "1" ]; then
            log_info "pmic_die_rev=$die_rev"
        fi
        if [ -n "$first_rev" ] && [ "$die_rev" != "$first_rev" ]; then
            test_result_record "FAIL" "pmic_die_rev $(pmicv_shown "$die_rev") differs from the revision $(pmicv_shown "$first_rev") of the first entry of pmic_model_array"
        fi
    fi
fi

# Optional reference list, supplied by the job. Without it, this check is not made.
if [ -n "$PMIC_ALLOWED_MODELS" ]; then
    allowed_list=$(printf '%s' "$PMIC_ALLOWED_MODELS" | tr ',' ' ')
    allowed_valid=1
    allowed_match=0
    set -f
    for allowed_model in $allowed_list; do
        if ! pmicv_valid_token "$allowed_model"; then
            allowed_valid=0
            continue
        fi
        if [ "$allowed_model" = "$pmic_model" ]; then
            allowed_match=1
        fi
    done
    set +f
    if [ "$allowed_valid" -eq 0 ]; then
        test_result_record "FAIL" "PMIC_ALLOWED_MODELS has an entry that is not a model name"
    elif [ "$allowed_match" -eq 0 ]; then
        test_result_record "FAIL" "pmic_model $(pmicv_shown "$pmic_model") is not in PMIC_ALLOWED_MODELS"
    else
        log_info "pmic_model is in PMIC_ALLOWED_MODELS"
    fi
fi

if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    if [ "$array_present" -eq 1 ]; then
        test_result_record "PASS" "pmic_model, pmic_die_rev and pmic_model_array are well-formed and consistent ($pmic_total PMIC entries, $pmic_unknown unknown to this kernel)"
    else
        test_result_record "PASS" "pmic_model is well-formed (pmic_model_array is not exposed by this socinfo version)"
    fi
fi

test_result_finish
