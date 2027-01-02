#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# FastRPC runtime layout helpers.
#
# Supports Yocto, Debian, Ubuntu, and RPM-based package layouts.
#
# Yocto/current:
# libs : /usr/local/lib
# test libs : /usr/local/lib/fastrpc_test
# skeletons : dynamically discovered below /usr/local/share/fastrpc_test
#
# Debian/Ubuntu:
# libs : /usr/lib/<multiarch>
# test libs : /usr/lib/<multiarch>/fastrpc_test
# skeletons : dynamically discovered below /usr/share/fastrpc_test
#
# RPM-based:
# libs : /usr/lib64
# test libs : /usr/lib64/fastrpc_test
# skeletons : dynamically discovered below /usr/share/fastrpc_test
#
# Optional environment overrides:
# FASTRPC_LIB_SYS_DIR
# FASTRPC_LIB_TEST_DIR
# FASTRPC_SKEL_BASE

# fastrpc_append_word_unique CURRENT NEW
# Append NEW to the space-separated CURRENT list when it is non-empty and absent.
# Inputs: two strings. Output: the resulting list on stdout.
# Returns: 0. Side effects: none.
fastrpc_append_word_unique() {
    current="$1"
    new="$2"

    [ -n "$new" ] || {
        printf '%s' "$current"
        return 0
    }

    for word in $current; do
        if [ "$word" = "$new" ]; then
            printf '%s' "$current"
            return 0
        fi
    done

    if [ -n "$current" ]; then
        printf '%s %s' "$current" "$new"
    else
        printf '%s' "$new"
    fi
}

# fastrpc_append_colon_dir CURRENT_PATH NEW_DIR
# Append an existing NEW_DIR to a colon-separated path without duplicates.
# Inputs: a path list and directory. Output: the resulting path on stdout.
# Returns: 0. Side effects: probes NEW_DIR with test -d only.
fastrpc_append_colon_dir() {
    current_path="$1"
    new_dir="$2"

    [ -n "$new_dir" ] || {
        printf '%s' "$current_path"
        return 0
    }

    [ -d "$new_dir" ] || {
        printf '%s' "$current_path"
        return 0
    }

    case ":$current_path:" in
        *":$new_dir:"*)
            printf '%s' "$current_path"
            ;;
        *)
            if [ -n "$current_path" ]; then
                printf '%s:%s' "$current_path" "$new_dir"
            else
                printf '%s' "$new_dir"
            fi
            ;;
    esac
}

# fastrpc_append_dsp_dir CURRENT_PATH NEW_DIR
# Append an existing NEW_DIR to a semicolon-separated FastRPC DSP search path.
# Inputs: a DSP path list and directory. Output: the resulting path on stdout.
# Returns: 0. Side effects: probes NEW_DIR with test -d only.
fastrpc_append_dsp_dir() {
    current_path="$1"
    new_dir="$2"

    [ -n "$new_dir" ] || {
        printf '%s' "$current_path"
        return 0
    }

    [ -d "$new_dir" ] || {
        printf '%s' "$current_path"
        return 0
    }

    case ";$current_path;" in
        *";$new_dir;"*)
            printf '%s' "$current_path"
            ;;
        *)
            if [ -n "$current_path" ]; then
                printf '%s;%s' "$current_path" "$new_dir"
            else
                printf '%s' "$new_dir"
            fi
            ;;
    esac
}

# fastrpc_merge_dsp_paths DISCOVERED_PATH EXISTING_PATH
# Prepend discovered directories while preserving existing FastRPC DSP search entries.
# Inputs: semicolon-separated discovered path and colon- or semicolon-separated existing path.
# Output: one deduplicated semicolon-separated path on stdout.
# Returns: 0. Side effects: probes each directory with test -d only.
fastrpc_merge_dsp_paths() {
    discovered_path="$1"
    existing_path="$2"
    merged_path=""

    for dsp_dir in $(
        printf '%s;%s' "$discovered_path" "$existing_path" |
            tr ':;' '  '
    ); do
        merged_path="$(fastrpc_append_dsp_dir "$merged_path" "$dsp_dir")"
    done

    printf '%s' "$merged_path"
}

# fastrpc_first_dir_with_file CANDIDATE_DIRS FILE_PATTERN
# Find the first space-separated candidate directory containing a matching file.
# Inputs: directory list and find-compatible basename pattern. Output: directory on stdout.
# Returns: 0 when found, 1 otherwise. Side effects: none.
fastrpc_first_dir_with_file() {
    candidate_dirs="$1"
    file_pattern="$2"

    for candidate_dir in $candidate_dirs; do
        [ -n "$candidate_dir" ] || continue

        if [ -d "$candidate_dir" ] &&
           find "$candidate_dir" -maxdepth 1 \( -type f -o -type l \) \
               -name "$file_pattern" -print -quit 2>/dev/null |
               grep -q .; then
            printf '%s\n' "$candidate_dir"
            return 0
        fi
    done

    return 1
}

# fastrpc_find_file_in_dirs CANDIDATE_DIRS FILE_PATTERN
# Find the first matching regular file or symlink directly below candidate directories.
# Inputs: space-separated directories and basename pattern. Output: file path on stdout.
# Returns: 0 when found, 1 otherwise. Side effects: none.
fastrpc_find_file_in_dirs() {
    candidate_dirs="$1"
    file_pattern="$2"

    for candidate_dir in $candidate_dirs; do
        [ -d "$candidate_dir" ] || continue

        candidate_file="$(
            find "$candidate_dir" -maxdepth 1 \( -type f -o -type l \) \
                -name "$file_pattern" -print -quit 2>/dev/null
        )"
        if [ -n "$candidate_file" ]; then
            printf '%s\n' "$candidate_file"
            return 0
        fi
    done

    return 1
}

# fastrpc_find_file_in_trees CANDIDATE_DIRS FILE_PATTERN
# Recursively find the first matching regular file or symlink in candidate trees.
# Inputs: space-separated tree roots and basename pattern. Output: file path on stdout.
# Returns: 0 when found, 1 otherwise. Side effects: none.
fastrpc_find_file_in_trees() {
    candidate_dirs="$1"
    file_pattern="$2"

    for candidate_dir in $candidate_dirs; do
        [ -d "$candidate_dir" ] || continue

        candidate_file="$(
            find "$candidate_dir" \( -type f -o -type l \) \
                -name "$file_pattern" -print -quit 2>/dev/null
        )"
        if [ -n "$candidate_file" ]; then
            printf '%s\n' "$candidate_file"
            return 0
        fi
    done

    return 1
}

# fastrpc_skeleton_dir_complete DIRECTORY
# Verify that one directory contains the complete FastRPC test skeleton set.
# Input: directory path. Output: none.
# Returns: 0 when all required skeletons are present, 1 otherwise. Side effects: read-only filesystem traversal.
fastrpc_skeleton_dir_complete() {
    skeleton_dir="$1"

    [ -d "$skeleton_dir" ] || return 1

    for skeleton_library in \
        libcalculator_skel.so \
        libhap_example_skel.so \
        libmultithreading_skel.so; do
        if ! find "$skeleton_dir" -maxdepth 1 \( -type f -o -type l \) \
            -name "${skeleton_library}*" -print -quit 2>/dev/null |
           grep -q .; then
            return 1
        fi
    done

    return 0
}

# fastrpc_find_skeleton_dirs SKELETON_BASES
# Discover unique directories containing the complete FastRPC DSP skeleton set.
# Input: space-separated tree roots. Output: semicolon-separated directories on stdout.
# Returns: 0. Side effects: none.
fastrpc_find_skeleton_dirs() {
    skeleton_bases="$1"
    skeleton_dirs=""

    for skeleton_base in $skeleton_bases; do
        [ -d "$skeleton_base" ] || continue

        while IFS= read -r skeleton_dir; do
            [ -n "$skeleton_dir" ] || continue
            fastrpc_skeleton_dir_complete "$skeleton_dir" || continue
            skeleton_dirs="$(fastrpc_append_dsp_dir "$skeleton_dirs" "$skeleton_dir")"
        done <<EOF
$(find "$skeleton_base" \( -type f -o -type l \) \
    \( -name 'libcalculator_skel.so*' -o -name 'libhap_example_skel.so*' -o -name 'libmultithreading_skel.so*' \) \
    -exec dirname {} \; 2>/dev/null | sort -u)
EOF
    done

    printf '%s\n' "$skeleton_dirs"
}

# fastrpc_detect_multiarch_triplet
# Detect the target multiarch triplet from image tools or the running architecture.
# Inputs: none. Output: triplet or an empty line on stdout.
# Returns: 0. Side effects: executes read-only compiler, package, and uname probes.
fastrpc_detect_multiarch_triplet() {
    triplet=""

    if command -v gcc >/dev/null 2>&1; then
        triplet="$(gcc -dumpmachine 2>/dev/null || true)"
    fi

    if [ -z "$triplet" ] && command -v dpkg-architecture >/dev/null 2>&1; then
        triplet="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || true)"
    fi

    if [ -z "$triplet" ]; then
        case "$(uname -m 2>/dev/null || true)" in
            aarch64|arm64)
                triplet="aarch64-linux-gnu"
                ;;
            armv7l|armv8l)
                triplet="arm-linux-gnueabihf"
                ;;
            x86_64)
                triplet="x86_64-linux-gnu"
                ;;
        esac
    fi

    printf '%s\n' "$triplet"
}

# fastrpc_discover_runtime_layout
# Discover FastRPC system, test, and DSP skeleton library locations.
# Inputs: optional FASTRPC_* path overrides and healthcheck DSP path globals.
# Outputs: FASTRPC_*_CHECKED and FASTRPC_RESOLVED_* shell globals, no stdout contract.
# Returns: 0. Side effects: read-only filesystem traversal.
fastrpc_discover_runtime_layout() {
    FASTRPC_MULTIARCH_TRIPLET="$(fastrpc_detect_multiarch_triplet)"

    FASTRPC_LIB_SYS_DIRS_CHECKED=""
    FASTRPC_LIB_TEST_DIRS_CHECKED=""
    FASTRPC_SKEL_BASES_CHECKED=""

    # Explicit overrides first.
    [ -n "${FASTRPC_LIB_SYS_DIR:-}" ] &&
        FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "$FASTRPC_LIB_SYS_DIR")"

    [ -n "${FASTRPC_LIB_TEST_DIR:-}" ] &&
        FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "$FASTRPC_LIB_TEST_DIR")"

    [ -n "${FASTRPC_SKEL_BASE:-}" ] &&
        FASTRPC_SKEL_BASES_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_SKEL_BASES_CHECKED" "$FASTRPC_SKEL_BASE")"

    # Yocto/current layout.
    FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "/usr/local/lib")"
    FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "/usr/local/lib64")"
    FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "/usr/local/lib/fastrpc_test")"
    FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "/usr/local/lib64/fastrpc_test")"
    FASTRPC_SKEL_BASES_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_SKEL_BASES_CHECKED" "/usr/local/share/fastrpc_test")"

    # Debian/Ubuntu multiarch layout.
    if [ -n "$FASTRPC_MULTIARCH_TRIPLET" ]; then
        FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "/usr/lib/$FASTRPC_MULTIARCH_TRIPLET")"
        FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "/usr/lib/$FASTRPC_MULTIARCH_TRIPLET/fastrpc_test")"
    fi

    # Generic fallbacks.
    FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "/usr/lib")"
    FASTRPC_LIB_SYS_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_SYS_DIRS_CHECKED" "/usr/lib64")"
    FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "/usr/lib/fastrpc_test")"
    FASTRPC_LIB_TEST_DIRS_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_LIB_TEST_DIRS_CHECKED" "/usr/lib64/fastrpc_test")"
    FASTRPC_SKEL_BASES_CHECKED="$(fastrpc_append_word_unique "$FASTRPC_SKEL_BASES_CHECKED" "/usr/share/fastrpc_test")"

    FASTRPC_RESOLVED_LIB_SYS_DIR="$(
        fastrpc_first_dir_with_file "$FASTRPC_LIB_SYS_DIRS_CHECKED" 'lib*dsprpc.so*' || true
    )"
    FASTRPC_RESOLVED_LIB_SYS_PATH=""
    for library_dir in $FASTRPC_LIB_SYS_DIRS_CHECKED; do
        if find "$library_dir" -maxdepth 1 \( -type f -o -type l \) \
            -name 'lib*dsprpc.so*' -print -quit 2>/dev/null |
           grep -q .; then
            FASTRPC_RESOLVED_LIB_SYS_PATH="$(
                fastrpc_append_colon_dir "$FASTRPC_RESOLVED_LIB_SYS_PATH" "$library_dir"
            )"
        fi
    done

    FASTRPC_RESOLVED_LIB_TEST_PATH=""
    for test_library_dir in $FASTRPC_LIB_TEST_DIRS_CHECKED; do
        if find "$test_library_dir" -maxdepth 1 \( -type f -o -type l \) \
            \( -name 'libcalculator.so*' -o -name 'libhap_example.so*' -o -name 'libmultithreading.so*' \) \
            -print -quit 2>/dev/null | grep -q .; then
            FASTRPC_RESOLVED_LIB_TEST_PATH="$(
                fastrpc_append_colon_dir "$FASTRPC_RESOLVED_LIB_TEST_PATH" "$test_library_dir"
            )"
        fi
    done
    if [ -n "${FASTRPC_HEALTHCHECK_DSP_LIB_DIR:-}" ]; then
        FASTRPC_SKEL_BASES_CHECKED="$(
            fastrpc_append_word_unique \
                "$FASTRPC_SKEL_BASES_CHECKED" \
                "$FASTRPC_HEALTHCHECK_DSP_LIB_DIR"
        )"
    fi

    FASTRPC_RESOLVED_SKEL_PATH="$(fastrpc_find_skeleton_dirs "$FASTRPC_SKEL_BASES_CHECKED")"
}

# fastrpc_missing_test_libraries
# Identify required host test libraries absent from the discovered search directories.
# Inputs: FASTRPC_LIB_TEST_DIRS_CHECKED. Output: space-separated names on stdout.
# Returns: 0. Side effects: read-only filesystem traversal.
fastrpc_missing_test_libraries() {
    missing_libraries=""

    for test_library in libcalculator.so libhap_example.so libmultithreading.so; do
        found_library=0

        for test_dir in $FASTRPC_LIB_TEST_DIRS_CHECKED; do
            if find "$test_dir" -maxdepth 1 \( -type f -o -type l \) \
                -name "${test_library}*" -print -quit 2>/dev/null |
               grep -q .; then
                found_library=1
                break
            fi
        done

        if [ "$found_library" -eq 0 ]; then
            missing_libraries="$(fastrpc_append_word_unique "$missing_libraries" "$test_library")"
        fi
    done

    printf '%s\n' "$missing_libraries"
}

# fastrpc_missing_skeleton_libraries
# Identify required DSP skeleton libraries absent from the discovered search trees.
# Inputs: FASTRPC_SKEL_BASES_CHECKED. Output: space-separated names on stdout.
# Returns: 0. Side effects: read-only filesystem traversal.
fastrpc_missing_skeleton_libraries() {
    missing_skeletons=""

    for skeleton_library in \
        libcalculator_skel.so \
        libhap_example_skel.so \
        libmultithreading_skel.so; do
        found_skeleton=0

        for skeleton_base in $FASTRPC_SKEL_BASES_CHECKED; do
            if find "$skeleton_base" \( -type f -o -type l \) \
                -name "${skeleton_library}*" -print -quit 2>/dev/null |
               grep -q .; then
                found_skeleton=1
                break
            fi
        done

        if [ "$found_skeleton" -eq 0 ]; then
            missing_skeletons="$(
                fastrpc_append_word_unique "$missing_skeletons" "$skeleton_library"
            )"
        fi
    done

    printf '%s\n' "$missing_skeletons"
}

# fastrpc_domain_system_library_path DOMAIN_ID
# Resolve the runtime system library required by one FastRPC domain.
# Input: numeric domain ID and FASTRPC_LIB_SYS_DIRS_CHECKED. Output: path on stdout.
# Returns: 0 when found, 1 when absent, 2 for an unmapped domain. Side effects: read-only filesystem traversal.
fastrpc_domain_system_library_path() {
    selected_domain="$1"
    required_library="$(fastrpc_domain_field "$selected_domain" 7)"

    [ -n "$required_library" ] || return 2

    fastrpc_find_file_in_dirs \
        "$FASTRPC_LIB_SYS_DIRS_CHECKED" \
        "${required_library}*"
}

# fastrpc_validate_runtime_artifacts
# Validate the FastRPC binary's shared host-side test and skeleton dependencies.
# Inputs: RUN_BIN and discovered FASTRPC_* globals. Output: no stdout contract.
# Returns: 0 when usable, 1 otherwise, and sets FASTRPC_ARTIFACT_ERROR.
# Side effects: runs read-only find and optional ldd probes.
fastrpc_validate_runtime_artifacts() {
    FASTRPC_ARTIFACT_ERROR=""
    missing_test_libraries="$(fastrpc_missing_test_libraries)"
    missing_skeleton_libraries="$(fastrpc_missing_skeleton_libraries)"

    if [ -z "$FASTRPC_RESOLVED_LIB_SYS_DIR" ]; then
        FASTRPC_ARTIFACT_ERROR="no FastRPC system library was found"
    elif [ -n "$missing_test_libraries" ]; then
        FASTRPC_ARTIFACT_ERROR="missing test libraries: $missing_test_libraries"
    elif [ -n "$missing_skeleton_libraries" ]; then
        FASTRPC_ARTIFACT_ERROR="missing DSP skeleton libraries: $missing_skeleton_libraries"
    elif [ -z "$FASTRPC_RESOLVED_SKEL_PATH" ]; then
        FASTRPC_ARTIFACT_ERROR="no directory containing required DSP skeleton libraries was found"
    elif command -v ldd >/dev/null 2>&1 &&
         ldd "$RUN_BIN" 2>/dev/null | grep -q 'not found'; then
        FASTRPC_ARTIFACT_ERROR="fastrpc_test has unresolved host library dependencies"
    fi

    if [ -z "$FASTRPC_ARTIFACT_ERROR" ] && command -v ldd >/dev/null 2>&1; then
        for test_library in libcalculator.so libhap_example.so libmultithreading.so; do
            test_library_path="$(
                fastrpc_find_file_in_dirs \
                    "$FASTRPC_LIB_TEST_DIRS_CHECKED" \
                    "${test_library}*" || true
            )"

            if [ -n "$test_library_path" ] &&
               ldd "$test_library_path" 2>/dev/null | grep -q 'not found'; then
                FASTRPC_ARTIFACT_ERROR="$test_library has unresolved host library dependencies"
                break
            fi
        done
    fi

    [ -z "$FASTRPC_ARTIFACT_ERROR" ]
}

# fastrpc_export_runtime_env
# Build and export host and DSP library search paths from discovered directories.
# Inputs: FASTRPC_RESOLVED_* globals and existing library-path environment values.
# Outputs: exported LD_LIBRARY_PATH, DSP_LIBRARY_PATH, and DSP-specific *_LIBRARY_PATH variables.
# Returns: 0. Side effects: mutates the current shell environment.
fastrpc_export_runtime_env() {
    new_ld_library_path=""

    for resolved_dir in $(printf '%s' "$FASTRPC_RESOLVED_LIB_SYS_PATH" | tr ':' ' '); do
        new_ld_library_path="$(fastrpc_append_colon_dir "$new_ld_library_path" "$resolved_dir")"
    done

    for resolved_dir in $(printf '%s' "$FASTRPC_RESOLVED_LIB_TEST_PATH" | tr ':' ' '); do
        new_ld_library_path="$(fastrpc_append_colon_dir "$new_ld_library_path" "$resolved_dir")"
    done

    if [ -n "${LD_LIBRARY_PATH:-}" ]; then
        if [ -n "$new_ld_library_path" ]; then
            new_ld_library_path="${new_ld_library_path}:${LD_LIBRARY_PATH}"
        else
            new_ld_library_path="$LD_LIBRARY_PATH"
        fi
    fi

    if [ -n "$new_ld_library_path" ]; then
        export LD_LIBRARY_PATH="$new_ld_library_path"
    fi

    if [ -n "$FASTRPC_RESOLVED_SKEL_PATH" ]; then
        DSP_LIBRARY_PATH="$(
            fastrpc_merge_dsp_paths \
                "$FASTRPC_RESOLVED_SKEL_PATH" \
                "${DSP_LIBRARY_PATH:-}"
        )"
        ADSP_LIBRARY_PATH="$(
            fastrpc_merge_dsp_paths \
                "$FASTRPC_RESOLVED_SKEL_PATH" \
                "${ADSP_LIBRARY_PATH:-}"
        )"
        CDSP_LIBRARY_PATH="$(
            fastrpc_merge_dsp_paths \
                "$FASTRPC_RESOLVED_SKEL_PATH" \
                "${CDSP_LIBRARY_PATH:-}"
        )"
        SDSP_LIBRARY_PATH="$(
            fastrpc_merge_dsp_paths \
                "$FASTRPC_RESOLVED_SKEL_PATH" \
                "${SDSP_LIBRARY_PATH:-}"
        )"

        export DSP_LIBRARY_PATH
        export ADSP_LIBRARY_PATH
        export CDSP_LIBRARY_PATH
        export SDSP_LIBRARY_PATH
    fi
}

# fastrpc_log_runtime_layout
# Log discovered FastRPC paths and the resolved location of every required artifact.
# Inputs: discovered FASTRPC_* globals. Output: no machine-readable stdout contract.
# Returns: 0. Side effects: emits informational and warning log records.
fastrpc_log_runtime_layout() {
    log_info "FastRPC multiarch triplet: ${FASTRPC_MULTIARCH_TRIPLET:-<not detected>}"

    if [ -n "$FASTRPC_RESOLVED_LIB_SYS_PATH" ]; then
        log_info "FastRPC system library path: $FASTRPC_RESOLVED_LIB_SYS_PATH"
    else
        log_warn "No FastRPC system library dir found. Checked: $FASTRPC_LIB_SYS_DIRS_CHECKED"
    fi

    if [ -n "$FASTRPC_RESOLVED_LIB_TEST_PATH" ]; then
        log_info "FastRPC test library path: $FASTRPC_RESOLVED_LIB_TEST_PATH"
    else
        log_warn "No FastRPC test library dir found. Checked: $FASTRPC_LIB_TEST_DIRS_CHECKED"
    fi

    if [ -n "$FASTRPC_RESOLVED_SKEL_PATH" ]; then
        log_info "FastRPC skeleton path: $FASTRPC_RESOLVED_SKEL_PATH"
    else
        log_warn "No DSP skeleton dirs found. Checked bases: $FASTRPC_SKEL_BASES_CHECKED"
    fi

    runtime_libraries="$(
        fastrpc_domain_table | awk -F '|' '!seen[$7]++ {print $7}'
    )"
    for runtime_library in $runtime_libraries; do
        runtime_library_path="$(
            fastrpc_find_file_in_dirs \
                "$FASTRPC_LIB_SYS_DIRS_CHECKED" \
                "${runtime_library}*" || true
        )"
        log_info "[FASTRPC-ARTIFACT] type=runtime-library name=$runtime_library path=${runtime_library_path:-missing}"
    done

    for test_library in libcalculator.so libhap_example.so libmultithreading.so; do
        test_library_path="$(
            fastrpc_find_file_in_dirs \
                "$FASTRPC_LIB_TEST_DIRS_CHECKED" \
                "${test_library}*" || true
        )"
        log_info "[FASTRPC-ARTIFACT] type=test-library name=$test_library path=${test_library_path:-missing}"
    done

    for skeleton_library in \
        libcalculator_skel.so \
        libhap_example_skel.so \
        libmultithreading_skel.so; do
        skeleton_library_path="$(
            fastrpc_find_file_in_trees \
                "$FASTRPC_SKEL_BASES_CHECKED" \
                "${skeleton_library}*" || true
        )"
        log_info "[FASTRPC-ARTIFACT] type=dsp-skeleton name=$skeleton_library path=${skeleton_library_path:-missing}"
    done
}

# fastrpc_setup_runtime_layout
# Discover, report, and export the complete FastRPC runtime library layout.
# Inputs: optional FASTRPC_* path overrides. Output: discovered/exported globals.
# Returns: 0. Side effects: logs discovery and mutates library-path environment values.
fastrpc_setup_runtime_layout() {
    fastrpc_discover_runtime_layout
    fastrpc_log_runtime_layout
    fastrpc_export_runtime_env

    log_info "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}"
    [ -n "${DSP_LIBRARY_PATH:-}" ] && log_info "DSP_LIBRARY_PATH=${DSP_LIBRARY_PATH}"
    [ -n "${ADSP_LIBRARY_PATH:-}" ] && log_info "ADSP_LIBRARY_PATH=${ADSP_LIBRARY_PATH}"
    [ -n "${CDSP_LIBRARY_PATH:-}" ] && log_info "CDSP_LIBRARY_PATH=${CDSP_LIBRARY_PATH}"
    [ -n "${SDSP_LIBRARY_PATH:-}" ] && log_info "SDSP_LIBRARY_PATH=${SDSP_LIBRARY_PATH}"
}

# fastrpc_image_dsp_dirs DOMAIN_ID
# Print, space separated, the image directories that may hold the DSP
# libraries of a domain (its FastRPC shell and image skeletons), most specific
# first: the directory fastrpc-healthcheck reported, the DSP_LIBRARY_PATH that
# /usr/share/qcom/conf.d/*.yaml declares for this board's devicetree model
# (hexagon-dsp-binaries: machines: "<model>": DSP_LIBRARY_PATH: <rel>/dsp,
# holding one <dsp> directory per DSP), then the legacy locations.
# Returns: 0. Side effects: read-only file reads.
fastrpc_image_dsp_dirs() {
    fidd_name=$(domain_to_name "$1" | tr '[:upper:]' '[:lower:]')
    fidd_dirs=""
    fidd_conf=""
    if [ -r /sys/firmware/devicetree/base/model ] && [ -d /usr/share/qcom/conf.d ]; then
        fidd_model=$(tr -d '\000' </sys/firmware/devicetree/base/model 2>/dev/null)
        for fidd_yaml in /usr/share/qcom/conf.d/*.yaml; do
            [ -r "$fidd_yaml" ] || continue
            fidd_conf=$(awk -v model="$fidd_model" '
                function unq(v) {
                    sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
                    gsub(/^["\047]|["\047]$/, "", v)
                    return v
                }
                /^[ \t]*#/ { next }
                /DSP_LIBRARY_PATH[ \t]*:/ {
                    if (cur == model) {
                        v = $0; sub(/.*DSP_LIBRARY_PATH[ \t]*:/, "", v)
                        print unq(v); exit
                    }
                    next
                }
                /:[ \t]*$/ { k = $0; sub(/:[ \t]*$/, "", k); cur = unq(k) }' "$fidd_yaml" 2>/dev/null)
            [ -n "$fidd_conf" ] && break
        done
    fi
    fidd_dirs=$(fastrpc_append_word_unique "" "${FASTRPC_HEALTHCHECK_DSP_LIB_DIR:-}")
    if [ -n "$fidd_conf" ]; then
        # conf.d paths are relative to the QCOM base directory.
        case "$fidd_conf" in
            /*) ;;
            *) fidd_conf="/usr/share/qcom/$fidd_conf" ;;
        esac
        fidd_conf=${fidd_conf%/}
        fidd_dirs=$(fastrpc_append_word_unique "$fidd_dirs" "$fidd_conf/$fidd_name")
        fidd_dirs=$(fastrpc_append_word_unique "$fidd_dirs" "$fidd_conf")
    fi
    for fidd_dir in "/usr/lib/dsp/$fidd_name" /usr/lib/dsp "/usr/share/qcom/dsp/$fidd_name" \
        /usr/lib/rfsa/adsp /dsp; do
        fidd_dirs=$(fastrpc_append_word_unique "$fidd_dirs" "$fidd_dir")
    done
    printf '%s\n' "$fidd_dirs"
}

# fastrpc_hexagon_elf_arch FILE WORKDIR
# Read the Hexagon architecture recorded in the ELF header of a DSP image (a
# remoteproc firmware or a FastRPC shell): e_machine must be EM_QDSP6 (164) and
# the low byte of e_flags is the EF_HEXAGON_MACH value, 0x68 for v68, 0x75 for
# v75. .xz and .zst files are read through firmware_read_head; WORKDIR holds
# the copied header.
# Output: the architecture as v<NN> on stdout.
# Returns: 0 found, 1 unreadable, 2 not a little-endian 32-bit Hexagon ELF.
fastrpc_hexagon_elf_arch() {
    fhea_file="$1"
    fhea_head="$2/hexagon-elf-head.$$"
    firmware_read_head "$fhea_file" 64 "$fhea_head" >/dev/null || {
        rm -f "$fhea_head"
        return 1
    }
    fhea_arch=$(od -An -v -tu1 -N 40 "$fhea_head" 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) b[++n] = $i }
        END {
            if (n < 40 || b[1] != 127 || b[2] != 69 || b[3] != 76 || b[4] != 70) exit 2
            if (b[5] != 1 || b[6] != 1 || b[19] != 164 || b[20] != 0) exit 2
            if (b[37] == 0) exit 2
            printf "v%x\n", b[37]
        }')
    fhea_rc=$?
    rm -f "$fhea_head"
    [ "$fhea_rc" -eq 0 ] && [ -n "$fhea_arch" ] || return 2
    printf '%s\n' "$fhea_arch"
}

# fastrpc_dsp_arch DOMAIN_ID WORKDIR
# Find the Hexagon architecture of the DSP of a FastRPC domain from the ELF
# header of the image it runs, never from the board name: first the firmware
# file its remoteproc names (the sysfs firmware attribute, looked up with
# find_image_firmware), then the domain's FastRPC shell (fastrpc_shell_<id> or
# fastrpc_shell_unsigned_<id>) in fastrpc_image_dsp_dirs. No shell interface
# exposes the architecture the running DSP reports (FastRPC ARCH_VER), so the
# loaded image's header stands in for it.
# Sets FASTRPC_DSP_ARCH (v<NN> or empty), FASTRPC_DSP_ARCH_SOURCE ("ELF header
# of <file>") and FASTRPC_DSP_ARCH_REASON (every location tried when not found).
# Returns: 0 found, 1 not determinable.
fastrpc_dsp_arch() {
    fda_domain="$1"
    fda_work="$2"
    FASTRPC_DSP_ARCH=""
    FASTRPC_DSP_ARCH_SOURCE=""
    FASTRPC_DSP_ARCH_REASON=""
    fda_name=$(domain_to_name "$fda_domain" | tr '[:upper:]' '[:lower:]')

    fda_record=$(fastrpc_remoteproc_domain_state "$fda_domain" 2>/dev/null) || fda_record=""
    fda_fw=$(printf '%s\n' "$fda_record" | cut -d'|' -f3)
    if [ -n "$fda_fw" ]; then
        case "$fda_fw" in
            /*) fda_fw_path="$fda_fw" ;;
            *) fda_fw_path=$(find_image_firmware "$fda_fw" 2>/dev/null) || fda_fw_path="" ;;
        esac
        if [ -n "$fda_fw_path" ]; then
            if fda_arch=$(fastrpc_hexagon_elf_arch "$fda_fw_path" "$fda_work"); then
                FASTRPC_DSP_ARCH="$fda_arch"
                FASTRPC_DSP_ARCH_SOURCE="ELF header of $fda_fw_path"
                return 0
            fi
            FASTRPC_DSP_ARCH_REASON="firmware $fda_fw_path has no readable Hexagon ELF header"
        else
            FASTRPC_DSP_ARCH_REASON="firmware $fda_fw of the $fda_name remoteproc not found in the firmware search path"
        fi
    else
        FASTRPC_DSP_ARCH_REASON="no $fda_name remoteproc with a firmware attribute"
    fi

    fda_dirs=$(fastrpc_image_dsp_dirs "$fda_domain")
    for fda_shell in "fastrpc_shell_$fda_domain" "fastrpc_shell_unsigned_$fda_domain"; do
        fda_shell_path=$(fastrpc_find_file_in_dirs "$fda_dirs" "$fda_shell") || continue
        if fda_arch=$(fastrpc_hexagon_elf_arch "$fda_shell_path" "$fda_work"); then
            FASTRPC_DSP_ARCH="$fda_arch"
            FASTRPC_DSP_ARCH_SOURCE="ELF header of $fda_shell_path"
            return 0
        fi
    done
    FASTRPC_DSP_ARCH_REASON="$FASTRPC_DSP_ARCH_REASON; no readable fastrpc_shell_$fda_domain in $fda_dirs"
    return 1
}

# fastrpc_select_skel_dir APP_DIR SKEL_NAME DOMAIN_ID WORKDIR
# Select the directory holding the DSP skeleton SKEL_NAME for one domain. A
# payload built for one Hexagon architecture keeps the skeleton next to the
# application (APP_DIR/SKEL_NAME). A payload built for several keeps one
# APP_DIR/hexagon_v<NN>/SKEL_NAME per architecture, and the directory of the
# architecture fastrpc_dsp_arch finds for the domain is used. Without either,
# the image DSP library directories (fastrpc_image_dsp_dirs) are searched the
# same way.
# Sets FASTRPC_SKEL_DIR, FASTRPC_SKEL_ARCH (v<NN>, or "any" for a flat
# directory) and FASTRPC_SKEL_REASON, plus the FASTRPC_DSP_ARCH* globals.
# Returns: 0 selected, 1 the skeleton is absent everywhere, 2 only
# per-architecture skeletons exist and none matches the DSP architecture.
fastrpc_select_skel_dir() {
    fssd_app="$1"
    fssd_skel="$2"
    fssd_domain="$3"
    fssd_work="$4"
    FASTRPC_SKEL_DIR=""
    FASTRPC_SKEL_ARCH=""
    FASTRPC_SKEL_REASON=""
    fssd_name=$(domain_to_name "$fssd_domain" | tr '[:upper:]' '[:lower:]')
    fastrpc_dsp_arch "$fssd_domain" "$fssd_work" || true

    fssd_roots="$fssd_app"
    for fssd_root in $(fastrpc_image_dsp_dirs "$fssd_domain"); do
        fssd_roots=$(fastrpc_append_word_unique "$fssd_roots" "$fssd_root")
    done
    fssd_archs=""
    for fssd_root in $fssd_roots; do
        [ -d "$fssd_root" ] || continue
        if [ -n "$FASTRPC_DSP_ARCH" ] && [ -f "$fssd_root/hexagon_$FASTRPC_DSP_ARCH/$fssd_skel" ]; then
            FASTRPC_SKEL_DIR="$fssd_root/hexagon_$FASTRPC_DSP_ARCH"
            FASTRPC_SKEL_ARCH="$FASTRPC_DSP_ARCH"
            return 0
        fi
        if [ -f "$fssd_root/$fssd_skel" ]; then
            FASTRPC_SKEL_DIR="$fssd_root"
            FASTRPC_SKEL_ARCH=any
            return 0
        fi
        for fssd_sub in "$fssd_root"/hexagon_v*; do
            [ -f "$fssd_sub/$fssd_skel" ] || continue
            fssd_archs=$(fastrpc_append_word_unique "$fssd_archs" "${fssd_sub##*/hexagon_}")
        done
        # The application's own payload decides; the image is searched only
        # when the payload carries no skeleton at all.
        [ -n "$fssd_archs" ] && break
    done
    if [ -n "$fssd_archs" ]; then
        if [ -n "$FASTRPC_DSP_ARCH" ]; then
            FASTRPC_SKEL_REASON="$fssd_skel is built for $fssd_archs only, the $fssd_name DSP runs $FASTRPC_DSP_ARCH ($FASTRPC_DSP_ARCH_SOURCE)"
        else
            FASTRPC_SKEL_REASON="$fssd_skel is built per architecture ($fssd_archs) and the $fssd_name DSP architecture is unknown: $FASTRPC_DSP_ARCH_REASON"
        fi
        return 2
    fi
    FASTRPC_SKEL_REASON="$fssd_skel not found in $fssd_roots (flat or hexagon_v<NN>/)"
    return 1
}

# fastrpc_payload_prepare ENTRY SKEL_NAME DOMAIN_ID WORKDIR EXPLICIT STAGED [IMAGE...]
# Locate an externally supplied FastRPC application and the DSP skeleton it
# loads, without downloading anything. ENTRY is the application relative to
# the payload top directory (calculator_plus/calculator_plus for an SDK example
# tree, migrate_to_cpz for a flat archive, sysMonApp for a standalone tool).
# EXPLICIT (the path the user pushed, a CLI option), STAGED (APP_FALLBACK_DIR)
# and the IMAGE candidates are tried in that order by test_resolve_payload.
# SKEL_NAME is the skeleton the application loads, or empty when the DSP side
# ships with the image. The skeleton directory is chosen for DOMAIN_ID by
# fastrpc_select_skel_dir; WORKDIR is a writable test-owned directory.
# Sets FASTRPC_APP_BIN and FASTRPC_APP_DIR (absolute), FASTRPC_APP_SOURCE
# (explicit, staged or image), FASTRPC_SKEL_DIR, FASTRPC_SKEL_ARCH, FASTRPC_DSP_ARCH,
# FASTRPC_DSP_ARCH_SOURCE and FASTRPC_PAYLOAD_REASON.
# Returns: 0 ready, 1 not provided anywhere, 2 the explicit path is unusable,
# 3 present but not executable, in a directory whose path holds whitespace, or
# its skeleton is missing or built for another DSP architecture.
# shellcheck disable=SC2034 # FASTRPC_APP_*, FASTRPC_SKEL_* and FASTRPC_PAYLOAD_REASON are read by the caller.
fastrpc_payload_prepare() {
    fpp_entry="$1"
    fpp_skel="$2"
    fpp_domain="$3"
    fpp_work="$4"
    fpp_explicit="${5:-}"
    fpp_staged="${6:-}"
    if [ "$#" -ge 6 ]; then
        shift 6
    else
        shift "$#"
    fi
    FASTRPC_APP_BIN=""
    FASTRPC_APP_DIR=""
    FASTRPC_APP_SOURCE=""
    FASTRPC_SKEL_DIR=""
    FASTRPC_SKEL_ARCH=""
    FASTRPC_DSP_ARCH=""
    FASTRPC_DSP_ARCH_SOURCE=""
    FASTRPC_PAYLOAD_REASON=""

    test_resolve_payload "$fpp_entry" "$fpp_explicit" "$fpp_staged" "$@"
    fpp_rc=$?
    if [ "$fpp_rc" -ne 0 ]; then
        FASTRPC_PAYLOAD_REASON="$TEST_PAYLOAD_REASON"
        return "$fpp_rc"
    fi
    FASTRPC_APP_SOURCE="$TEST_PAYLOAD_SOURCE"
    if ! FASTRPC_APP_BIN=$(test_resolve_executable "${fpp_entry##*/}" "$TEST_PAYLOAD_PATH" 2>/dev/null); then
        FASTRPC_APP_BIN=""
        FASTRPC_PAYLOAD_REASON="$TEST_PAYLOAD_PATH ($TEST_PAYLOAD_SOURCE) is not a usable executable"
        return 3
    fi
    # Absolute paths, so a relative user path keeps working after the caller
    # changes directory to run the application.
    if ! FASTRPC_APP_DIR=$(cd "$(dirname "$FASTRPC_APP_BIN")" 2>/dev/null && pwd -P); then
        FASTRPC_PAYLOAD_REASON="cannot enter the directory of $FASTRPC_APP_BIN"
        FASTRPC_APP_BIN=""
        FASTRPC_APP_DIR=""
        return 3
    fi
    case "$FASTRPC_APP_DIR" in
        *[[:space:]]*)
            FASTRPC_PAYLOAD_REASON="payload directory '$FASTRPC_APP_DIR' holds whitespace, which the per-domain skeleton and target lists cannot carry; move the payload to a path without spaces"
            FASTRPC_APP_BIN=""
            FASTRPC_APP_DIR=""
            return 3
            ;;
    esac
    FASTRPC_APP_BIN="$FASTRPC_APP_DIR/${FASTRPC_APP_BIN##*/}"
    [ -n "$fpp_skel" ] || return 0
    fastrpc_select_skel_dir "$FASTRPC_APP_DIR" "$fpp_skel" "$fpp_domain" "$fpp_work"
    fpp_rc=$?
    if [ "$fpp_rc" -ne 0 ]; then
        FASTRPC_PAYLOAD_REASON="$FASTRPC_SKEL_REASON"
        return 3
    fi
    return 0
}

# fastrpc_payload_env APP_DIR SKEL_DIR
# Export the search paths an application from fastrpc_payload_prepare needs:
# APP_DIR (its stub library) ahead of LD_LIBRARY_PATH, and SKEL_DIR (its DSP
# skeleton) ahead of DSP_LIBRARY_PATH, ADSP_LIBRARY_PATH, CDSP_LIBRARY_PATH and
# SDSP_LIBRARY_PATH. Call it in the subshell that runs one domain, so the
# skeleton of another architecture never precedes it.
# Returns: 0. Side effects: mutates the current shell environment.
fastrpc_payload_env() {
    if [ -n "$1" ]; then
        LD_LIBRARY_PATH="$1${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LD_LIBRARY_PATH
    fi
    [ -n "$2" ] || return 0
    DSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$2" "${DSP_LIBRARY_PATH:-}")
    ADSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$2" "${ADSP_LIBRARY_PATH:-}")
    CDSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$2" "${CDSP_LIBRARY_PATH:-}")
    SDSP_LIBRARY_PATH=$(fastrpc_merge_dsp_paths "$2" "${SDSP_LIBRARY_PATH:-}")
    export DSP_LIBRARY_PATH ADSP_LIBRARY_PATH CDSP_LIBRARY_PATH SDSP_LIBRARY_PATH
}

# Kernel modules whose fault blocks are attributed to a FastRPC client run.
# SMMU is left out: an arm-smmu "Unhandled context fault" line names only the
# IOMMU and the stream ID, not the client, so a fault of another master (GPU,
# display) cannot be told from a DSP one and must not fail a FastRPC run. SMMU
# context faults are therefore not judged; they stay in kernel-window.log.
FASTRPC_KERNEL_FAULT_MODULES='fastrpc|adsprpc|cdsprpc|remoteproc|rproc|q6v5|glink|rpmsg|qrtr'

# fastrpc_kernel_window_check MARK DOMAIN_ID OUTDIR LABEL
# Judge the kernel log written since MARK (from kernel_log_mark) for one
# FastRPC client run: a fault block attributed to FastRPC, remoteproc or the
# DSP transport (kernel_fault_report with FASTRPC_KERNEL_FAULT_MODULES), and a
# crash, fatal error, recovery or context fault line of the DSP of DOMAIN_ID,
# matched as a whole word by its name, remoteproc instance or device. Faults of
# other subsystems are only reported by kernel_fault_report. Evidence goes to
# OUTDIR: kernel-window.log, kernel-faults.log and dsp-events.log.
# Output: the decisive reason on stdout when the window is not clean.
# Returns: 0 clean, 1 fault or DSP crash, 2 the window is unreadable and a
# clean result cannot be claimed.
fastrpc_kernel_window_check() {
    fkwc_win="$3/kernel-window.log"
    mkdir -p "$3" 2>/dev/null
    if [ -z "$1" ] || ! kernel_log_since "$1" "$fkwc_win"; then
        echo "kernel log window for $4 unreadable (no mark or dmesg unavailable), faults cannot be ruled out"
        return 2
    fi
    log_info "[FASTRPC-KLOG] $4: $(wc -l <"$fkwc_win" | tr -d ' ') kernel log line(s) in the window (${KERNEL_LOG_SINCE_STATUS:-unknown})" >&2
    fkwc_why=""
    kernel_fault_report "$fkwc_win" "$FASTRPC_KERNEL_FAULT_MODULES" "$3" "$4" >&2
    case $? in
        0) fkwc_why="kernel fault block attributed to FastRPC/remoteproc ($3/kernel-faults.log)" ;;
        2)
            echo "kernel log window for $4 unreadable, faults cannot be ruled out"
            return 2
            ;;
    esac
    fkwc_name=$(domain_to_name "$2" | tr '[:upper:]' '[:lower:]')
    fkwc_ids="$fkwc_name"
    fkwc_rp=$(fastrpc_remoteproc_domain_state "$2" 2>/dev/null | head -n 1 | cut -d '|' -f 2)
    if [ -n "$fkwc_rp" ]; then
        fkwc_ids="$fkwc_ids|${fkwc_rp##*/}"
        fkwc_dev=$(readlink -f "$fkwc_rp/device" 2>/dev/null)
        if [ -n "$fkwc_dev" ]; then
            fkwc_ids="$fkwc_ids|$(printf '%s' "${fkwc_dev##*/}" | sed 's/[.]/[.]/g')"
        fi
    fi
    # Whole identifiers only: cdsp must not match cdsp1, nor remoteproc1
    # remoteproc10.
    grep -Ei 'remoteproc|q6v5|fastrpc|adsprpc|cdsprpc' "$fkwc_win" 2>/dev/null |
        grep -Ei 'crash|fatal error|recover|watchdog bite|(context|translation) fault' |
        grep -Ei "(^|[^[:alnum:]_])($fkwc_ids)([^[:alnum:]_]|$)" >"$3/dsp-events.log" 2>/dev/null
    if [ -s "$3/dsp-events.log" ]; then
        log_file_with_label_escaped DSP-EVENT "$3/dsp-events.log" 20 >&2
        fkwc_line=$(head -n 1 "$3/dsp-events.log" | cut -c1-200)
        fkwc_crash="$fkwc_name DSP crash or recovery: $fkwc_line"
        if [ -n "$fkwc_why" ]; then
            fkwc_why="$fkwc_why, $fkwc_crash"
        else
            fkwc_why=$fkwc_crash
        fi
    fi
    [ -z "$fkwc_why" ] && return 0
    printf '%s\n' "$fkwc_why"
    return 1
}

# fastrpc_domain_session_count DOMAIN_ID
# Print how many FastRPC sessions the kernel can hand to clients of a domain:
# the qcom,fastrpc-compute-cb children of the devicetree qcom,fastrpc node
# labelled with the domain name. drivers/misc/fastrpc.c gives each client
# session one of them (at most FASTRPC_MAX_SESSIONS).
# Returns: 0 counted, 1 no fastrpc node with that label.
fastrpc_domain_session_count() {
    fdsc_name=$(domain_to_name "$1" | tr '[:upper:]' '[:lower:]')
    fdsc_out=$(find /proc/device-tree/ -maxdepth 8 -path '*fastrpc*' -name label 2>/dev/null |
        while read -r fdsc_label; do
            [ "$(tr -d '\000' <"$fdsc_label" 2>/dev/null)" = "$fdsc_name" ] || continue
            fdsc_node=${fdsc_label%/label}
            tr '\000' '\n' <"$fdsc_node/compatible" 2>/dev/null | grep -qx 'qcom,fastrpc' || continue
            fdsc_n=0
            for fdsc_cb in "$fdsc_node"/*/compatible; do
                tr '\000' '\n' <"$fdsc_cb" 2>/dev/null | grep -qx 'qcom,fastrpc-compute-cb' || continue
                fdsc_n=$((fdsc_n + 1))
            done
            echo "$fdsc_n"
            break
        done)
    [ -n "$fdsc_out" ] || return 1
    printf '%s\n' "$fdsc_out"
}

# fastrpc_daemon_pids: print the PIDs of the FastRPC daemons (adsprpcd,
# cdsprpcd, gdsprpcd, sdsprpcd, audiopd), one per line.
fastrpc_daemon_pids() {
    for fdp_f in /proc/[0-9]*/comm; do
        [ -r "$fdp_f" ] || continue
        fdp_c=$(cat "$fdp_f" 2>/dev/null)
        case "$fdp_c" in
            adsprpcd*|cdsprpcd*|gdsprpcd*|sdsprpcd*|audiopd*)
                fdp_p=${fdp_f#/proc/}
                echo "${fdp_p%%/*}"
                ;;
        esac
    done
}

# fastrpc_daemon_usage: print "<daemons> <fds> <threads>" summed over the
# FastRPC daemons, the processes that hold the DSP sessions between client
# runs, for leak checks against a warm-up baseline.
fastrpc_daemon_usage() {
    fdu_n=0
    fdu_fd=0
    fdu_th=0
    for fdu_p in $(fastrpc_daemon_pids); do
        [ -d "/proc/$fdu_p/fd" ] || continue
        fdu_a=$(find "/proc/$fdu_p/fd/" -maxdepth 1 -type l 2>/dev/null | wc -l | tr -d ' ')
        fdu_t=$(awk '/^Threads:/ { print $2 }' "/proc/$fdu_p/status" 2>/dev/null)
        fdu_n=$((fdu_n + 1))
        fdu_fd=$((fdu_fd + fdu_a))
        fdu_th=$((fdu_th + ${fdu_t:-0}))
    done
    echo "$fdu_n $fdu_fd $fdu_th"
}

# fastrpc_capture_qrtr_evidence <result-dir>
# Capture optional QRTR service topology alongside FastRPC artifacts without
# making QRTR a prerequisite for platforms whose FastRPC transport differs.
fastrpc_capture_qrtr_evidence() {
    fcqe_result_dir="${1:-}"
    fcqe_topology="$fcqe_result_dir/qrtr_topology.log"

    [ -n "$fcqe_result_dir" ] || return 3

    if ! command -v qrtr_capture_topology >/dev/null 2>&1; then
        log_info "QRTR topology helper is unavailable, continuing FastRPC validation"
        return 0
    fi

    log_info "FastRPC QRTR diagnostics: capturing bounded service topology timeout=${QRTR_LOOKUP_TIMEOUT:-10}s artifact=$fcqe_topology"
    qrtr_capture_topology "$fcqe_topology" "${QRTR_LOOKUP_TIMEOUT:-10}"
    fcqe_status=$?

    case "$fcqe_status" in
        0)
            log_info "Captured QRTR service topology for FastRPC diagnostics"
            log_file_with_label "qrtr-lookup" "$fcqe_topology"
            ;;
        2)
            log_info "QRTR runtime or qrtr-lookup is unavailable, continuing FastRPC validation"
            ;;
        *)
            log_warn "QRTR runtime is present but its bounded topology query failed, continuing the independent FastRPC test"
            log_file_with_label "qrtr-lookup" "$fcqe_topology"
            ;;
    esac

    return 0
}

# -------------------- FastRPC test orchestration helpers --------------------

# log_debug MESSAGE...
# Emit a diagnostic message only when VERBOSE is set to 1.
# Inputs: message arguments and VERBOSE. Output: no stdout contract.
# Returns: 0. Side effects: logs to stderr when enabled.
# shellcheck disable=SC2317
log_debug() {
    if [ "${VERBOSE:-0}" -eq 1 ]; then
        log_info "[debug] $*" >&2
    fi
}

# cmd_to_string ARG...
# Render command arguments as a readable shell-like string for diagnostic logging.
# Inputs: arbitrary command arguments. Output: one escaped string on stdout.
# Returns: 0. Side effects: none. The output is descriptive and must not be evaluated.
cmd_to_string() {
    out=""
    for a in "$@"; do
        case "$a" in
            *[!A-Za-z0-9._:/-]*|"")
                q=$(printf "%s" "$a" | sed "s/'/'\\\\''/g")
                out="$out '$q'"
                ;;
            *)
                out="$out $a"
                ;;
        esac
    done
    printf "%s" "$out"
}

# extract_test_summary_counts LOG_FILE
# Parse the final FastRPC test totals from a retained command log.
# Input: readable log path. Output: total:passed:failed:skipped on stdout.
# Returns: 0 and substitutes zero for missing or malformed fields. Side effects: none.
extract_test_summary_counts() {
    log_file="$1"

    total="$(sed -n 's/^[[:space:]]*Total tests run:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log_file" | tail -n 1)"
    passed="$(sed -n 's/^[[:space:]]*Passed:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log_file" | tail -n 1)"
    failed="$(sed -n 's/^[[:space:]]*Failed:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log_file" | tail -n 1)"
    skipped="$(sed -n 's/^[[:space:]]*Skipped:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log_file" | tail -n 1)"

    case "$total" in ''|*[!0-9]*) total=0 ;; esac
    case "$passed" in ''|*[!0-9]*) passed=0 ;; esac
    case "$failed" in ''|*[!0-9]*) failed=0 ;; esac
    case "$skipped" in ''|*[!0-9]*) skipped=0 ;; esac

    printf '%s:%s:%s:%s\n' "$total" "$passed" "$failed" "$skipped"
}

# fastrpc_log_reports_success LOG_FILE
# Check a retained fastrpc_test log for the marker of an overall success.
# Input: log path. Output: none.
# Returns: 0 when the log reports success, 1 otherwise. Side effects: none.
fastrpc_log_reports_success() {
    [ -r "$1" ] || return 1
    grep -F -q -e "All tests completed successfully" -e "All applicable tests PASSED" "$1"
}

# fastrpc_run_transaction BIN_DIR TIMEOUT LOG_FILE ARG...
# Run fastrpc_test once from BIN_DIR with ARG..., e.g. -d 0 -t linux -U 0 for
# the ADSP in a signed PD, bounded by TIMEOUT seconds. Needs lib_diag.sh and
# the runtime environment of fastrpc_setup_runtime_layout().
# Inputs: binary directory, positive timeout, log path and fastrpc_test
# arguments. Output: the fastrpc_test output in LOG_FILE.
# Returns: 0 when fastrpc_test exits 0 and reports success, 1 otherwise.
# Side effects: sets FASTRPC_TRANSACTION_RC to the exit status of fastrpc_test,
# 124 on timeout.
fastrpc_run_transaction() {
    frt_bin_dir="$1"
    frt_timeout="$2"
    frt_log="$3"
    shift 3

    (
        cd "$frt_bin_dir" || exit 127
        diag_run_with_timeout "$frt_timeout" ./fastrpc_test "$@"
    ) >"$frt_log" 2>&1
    FASTRPC_TRANSACTION_RC=$?
    [ "$FASTRPC_TRANSACTION_RC" -eq 0 ] || return 1
    fastrpc_log_reports_success "$frt_log"
}

# fastrpc_invocation_domain_unsupported_reason LOG_FILE DOMAIN_ID
# Detect output proving that the installed test payload cannot represent a selected FastRPC domain.
# Inputs: retained invocation log and numeric domain ID. Output: a stable reason token on stdout.
# Returns: 0 when client-side domain support is absent, 1 otherwise. Side effects: none.
fastrpc_invocation_domain_unsupported_reason() {
    invocation_log="$1"
    invocation_domain="$2"

    [ -r "$invocation_log" ] || return 1

    case "$invocation_domain" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac

    if grep -Eiq \
        "unable to get domain struct[[:space:]]+$invocation_domain([^[:digit:]]|$)" \
        "$invocation_log"; then
        printf '%s\n' "test-client-domain-table-missing"
        return 0
    fi

    if grep -Eiq \
        "domain([[:space:]]+id)?[[:space:]:=]+$invocation_domain([^[:digit:]]|$).*(unsupported|not supported|invalid)" \
        "$invocation_log"; then
        printf '%s\n' "test-client-domain-unsupported"
        return 0
    fi

    if grep -Eiq \
        "(unsupported|not supported|invalid).*domain([[:space:]]+id)?[[:space:]:=]+$invocation_domain([^[:digit:]]|$)" \
        "$invocation_log"; then
        printf '%s\n' "test-client-domain-unsupported"
        return 0
    fi

    return 1
}

# log_dsp_remoteproc_status
# Log runtime remoteproc state for every FastRPC firmware alias in the domain table.
# Inputs: runtime DT and remoteproc sysfs through shared helpers. Output: no stdout contract.
# Returns: 0. Side effects: emits informational logs only.
log_dsp_remoteproc_status() {
    fw_list="$(fastrpc_domain_table | awk -F '|' '{print $5}')"
    any=0

    for fw in $fw_list; do
        if dt_has_remoteproc_fw "$fw" || [ -n "$(get_remoteproc_by_firmware "$fw" "" all 2>/dev/null || true)" ]; then
            entries="$(get_remoteproc_by_firmware "$fw" "" all 2>/dev/null)" || entries=""

            if [ -n "$entries" ]; then
                any=1

                while IFS='|' read -r rpath rstate rfirm rname; do
                    [ -n "$rpath" ] || continue
                    inst="$(basename "$rpath")"
                    log_info "rproc.$fw: $inst path=$rpath state=$rstate fw=$rfirm name=$rname"
                done <<__RPROC__
$entries
__RPROC__
            fi
        fi
    done

    [ "$any" -eq 0 ] && log_info "rproc: no *dsp remoteproc entries detected via DT"
}

# fastrpc_domain_table
# Emit the protocol-defined FastRPC domain metadata used by discovery and policy.
# Fields: ID, name, endpoint, URI suffix, firmware aliases, PD modes, runtime library.
# Inputs: none. Output: pipe-separated domain rows on stdout.
# Returns: 0. Side effects: none.
fastrpc_domain_table() {
    cat <<'EOF'
0|ADSP|adsp|adsp|adsp|0|libadsprpc.so
1|MDSP|mdsp|mdsp|mdsp|0|libmdsprpc.so
2|SDSP|sdsp|sdsp|sdsp slpi|0|libsdsprpc.so
3|CDSP|cdsp|cdsp|cdsp cdsp0|0 1|libcdsprpc.so
4|CDSP1|cdsp1|cdsp1|cdsp1|0 1|libcdsprpc.so
5|GDSP0|gdsp0|gdsp0|gdsp0 gpdsp0|0 1|libcdsprpc.so
6|GDSP1|gdsp1|gdsp1|gdsp1 gpdsp1|0 1|libcdsprpc.so
EOF
}

# fastrpc_domain_field DOMAIN_ID FIELD_NUMBER
# Read one field from the FastRPC domain table for a numeric domain identifier.
# Inputs: domain ID and one-based field number. Output: matching field on stdout.
# Returns: awk status, normally 0 even when no row matches. Side effects: none.
fastrpc_domain_field() {
    requested_domain="$1"
    requested_field="$2"

    fastrpc_domain_table | awk -F '|' -v domain="$requested_domain" -v field="$requested_field" '
        $1 == domain {
            print $field
            exit
        }
    '
}

# name_to_domain DOMAIN_NAME
# Map a case-insensitive public domain name or supported alias to its numeric ID.
# Input: one domain name. Output: numeric domain ID on stdout when recognized.
# Returns: awk status, normally 0 even when unmapped. Side effects: none.
name_to_domain() {
    requested_name="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"

    fastrpc_domain_table | awk -F '|' -v requested="$requested_name" '
        {
            alias_count = split($5, aliases, " ")
            for (alias_number = 1; alias_number <= alias_count; alias_number++) {
                if (requested == aliases[alias_number]) {
                    print $1
                    exit
                }
            }
        }
    '
}

# domain_to_name DOMAIN_ID
# Map a numeric FastRPC domain identifier to its public display name.
# Input: numeric domain ID. Output: domain name or UNKNOWN on stdout.
# Returns: 0. Side effects: none.
domain_to_name() {
    domain_name="$(fastrpc_domain_field "$1" 2)"
    printf '%s\n' "${domain_name:-UNKNOWN}"
}

# domain_to_endpoint_label DOMAIN_ID
# Return the device-node label associated with a FastRPC domain.
# Input: numeric domain ID. Output: endpoint label or an empty line on stdout.
# Returns: the domain-table lookup status. Side effects: none.
domain_to_endpoint_label() {
    fastrpc_domain_field "$1" 3
}

# append_unique CURRENT NEW
# Append NEW to a space-separated list when it is not already present.
# Inputs: current list and new word. Output: resulting list on stdout.
# Returns: 0. Side effects: none.
append_unique() {
    current="$1"
    new="$2"

    for word in $current; do
        [ "$word" = "$new" ] && {
            printf "%s" "$current"
            return
        }
    done

    [ -n "$current" ] && printf "%s %s" "$current" "$new" || printf "%s" "$new"
}

# fastrpc_capture_healthcheck LOG_FILE TIMEOUT_SECONDS
# Run the image-provided FastRPC healthcheck under the shared bounded runner.
# Inputs: retained log path, positive timeout, and optional FASTRPC_HEALTHCHECK_BIN.
# Output: no stdout contract. Returns: 0 on success, 1 on execution failure, 2 if absent.
# Side effects: truncates LOG_FILE and emits healthcheck diagnostic logs.
fastrpc_capture_healthcheck() {
    healthcheck_log="$1"
    healthcheck_timeout="$2"
    healthcheck_bin="${FASTRPC_HEALTHCHECK_BIN:-}"

    if [ -z "$healthcheck_bin" ]; then
        healthcheck_bin="$(command -v fastrpc-healthcheck 2>/dev/null || true)"
    fi

    if [ -z "$healthcheck_bin" ] && [ -x "${BIN_DIR:-/usr/bin}/fastrpc-healthcheck" ]; then
        healthcheck_bin="${BIN_DIR:-/usr/bin}/fastrpc-healthcheck"
    fi

    [ -n "$healthcheck_bin" ] || return 2

    : >"$healthcheck_log"
    log_info "[FASTRPC-HEALTHCHECK] command=$healthcheck_bin timeout=${healthcheck_timeout}s artifact=$healthcheck_log"

    diag_run_with_timeout "$healthcheck_timeout" "$healthcheck_bin" >"$healthcheck_log" 2>&1
    healthcheck_rc=$?

    if [ "$healthcheck_rc" -eq 0 ]; then
        return 0
    fi

    log_warn "[FASTRPC-HEALTHCHECK] command failed rc=$healthcheck_rc artifact=$healthcheck_log"
    return 1
}

# fastrpc_parse_healthcheck LOG_FILE TSV_FILE
# Parse and validate the healthcheck DSP capability table and advertised DSP library path.
# Inputs: raw healthcheck log and destination TSV path. Output: no stdout contract.
# Returns: 0 for a complete unambiguous table, 1 for malformed or missing domain rows.
# Side effects: atomically replaces TSV_FILE with six fields: domain, state,
# signed PD, unsigned PD, normalized support, and support reason. Sets
# FASTRPC_HEALTHCHECK_DSP_LIB_DIR and FASTRPC_HEALTHCHECK_PARSE_ERROR.
fastrpc_parse_healthcheck() {
    healthcheck_log="$1"
    healthcheck_tsv="$2"
    healthcheck_tsv_temp="${healthcheck_tsv}.tmp.$$"
    healthcheck_parse_error="${healthcheck_tsv}.parse-error.$$"
    FASTRPC_HEALTHCHECK_PARSE_ERROR=""

    FASTRPC_HEALTHCHECK_DSP_LIB_DIR="$(
        sed -n 's/^[[:space:]]*DSP dynamic libs path[[:space:]]*:[[:space:]]*//p' \
            "$healthcheck_log" | tail -n 1
    )"
    FASTRPC_HEALTHCHECK_SYSTEM_HEAP="$(
        sed -n 's/^[[:space:]]*System heap[[:space:]]*->[[:space:]]*//p' \
            "$healthcheck_log" | tail -n 1 | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
    )"
    case "$FASTRPC_HEALTHCHECK_SYSTEM_HEAP" in
        available|unavailable)
            :
            ;;
        *)
            FASTRPC_HEALTHCHECK_SYSTEM_HEAP="unknown"
            ;;
    esac

    if awk -v error_file="$healthcheck_parse_error" '
        function fail_parse(reason) {
            print reason > error_file
            parse_failed = 1
            exit 1
        }
        function canonical_domain(raw, upper) {
            upper = toupper(raw)
            if (upper == "GPDSP0") {
                return "GDSP0"
            }
            if (upper == "GPDSP1") {
                return "GDSP1"
            }
            if (upper ~ /^(ADSP|MDSP|SDSP|CDSP|CDSP1|GDSP0|GDSP1)$/) {
                return upper
            }
            return ""
        }
        function yes_or_no(value) {
            return value == "yes" || value == "no"
        }
        function joined_fields(first_column, text, column_number) {
            text = $first_column
            for (column_number = first_column + 1; column_number <= NF; column_number++) {
                text = text " " $column_number
            }
            return text
        }
        BEGIN {
            OFS = "\t"
            in_table = 0
            parsed_rows = 0
        }
        $1 == "DSP" && $2 == "State" && $3 == "SignedPD" {
            if (NF < 6 || $4 !~ /^UnsignedPD/ || $5 != "FastRPC" || $6 != "Support") {
                fail_parse("DSP capability table header is malformed")
            }
            in_table = 1
            next
        }
        in_table && $1 ~ /^-+$/ {
            next
        }
        in_table {
            canonical = canonical_domain($1)
            if (canonical != "") {
                if (NF < 5) {
                    fail_parse("recognized domain row " canonical " has " NF " fields, expected at least 5")
                }

                state = tolower($2)
                signed_pd = tolower($3)
                unsigned_pd = tolower($4)
                support_text = joined_fields(5)
                support_token = tolower($5)
                support = ""
                reason = "-"

                if (state != "online" && state != "offline") {
                    fail_parse("domain " canonical " has invalid state " $2)
                }
                if (!yes_or_no(signed_pd)) {
                    fail_parse("domain " canonical " has invalid SignedPD value " $3)
                }
                if (!yes_or_no(unsigned_pd)) {
                    fail_parse("domain " canonical " has invalid UnsignedPD value " $4)
                }
                if (state == "offline") {
                    if (support_text != "-") {
                        fail_parse("offline domain " canonical " has invalid FastRPC support value " support_text)
                    }
                    support = "no"
                    reason = "DSP offline"
                } else if (tolower(support_text) == "yes") {
                    support = "yes"
                } else if (support_token == "no") {
                    support = "no"
                    reason = support_text
                    sub(/^[^[:space:]]+[[:space:]]*/, "", reason)

                    if (reason == "") {
                        reason = "unspecified"
                    } else {
                        if (reason !~ /^\(.*\)$/) {
                            fail_parse("domain " canonical " has malformed FastRPC support reason " support_text)
                        }
                        sub(/^\(/, "", reason)
                        sub(/\)$/, "", reason)
                        if (reason == "") {
                            fail_parse("domain " canonical " has an empty FastRPC support reason")
                        }
                    }
                } else {
                    fail_parse("domain " canonical " has invalid FastRPC support value " support_text)
                }
                if (seen[canonical]++) {
                    fail_parse("domain " canonical " is listed more than once")
                }

                print canonical, state, signed_pd, unsigned_pd, support, reason
                parsed_rows++
            }
        }
        END {
            if (parse_failed) {
                exit 1
            }
            if (parsed_rows == 0) {
                print "no valid DSP capability rows were found" > error_file
                exit 1
            }
        }
    ' "$healthcheck_log" >"$healthcheck_tsv_temp"; then
        if mv -f "$healthcheck_tsv_temp" "$healthcheck_tsv"; then
            rm -f "$healthcheck_parse_error"
            return 0
        fi

        FASTRPC_HEALTHCHECK_PARSE_ERROR="could not publish normalized healthcheck table"
        rm -f "$healthcheck_tsv" "$healthcheck_tsv_temp" "$healthcheck_parse_error"
        return 1
    fi

    if [ -r "$healthcheck_parse_error" ]; then
        IFS= read -r FASTRPC_HEALTHCHECK_PARSE_ERROR <"$healthcheck_parse_error"
    fi
    FASTRPC_HEALTHCHECK_PARSE_ERROR="${FASTRPC_HEALTHCHECK_PARSE_ERROR:-healthcheck table parsing failed}"
    rm -f "$healthcheck_tsv" "$healthcheck_tsv_temp" "$healthcheck_parse_error"
    return 1
}

# fastrpc_healthcheck_record DOMAIN_ID
# Select the parsed healthcheck row for a domain, accepting public GDSP aliases.
# Input: numeric domain ID and FASTRPC_HEALTHCHECK_TSV. Output: one six-field TSV row on stdout.
# Returns: awk status, normally 0 even when no row matches. Side effects: none.
fastrpc_healthcheck_record() {
    domain_id="$1"
    healthcheck_name="$(fastrpc_domain_field "$domain_id" 2)"

    case "$healthcheck_name" in
        GDSP0) healthcheck_pattern='GDSP0|GPDSP0' ;;
        GDSP1) healthcheck_pattern='GDSP1|GPDSP1' ;;
        *) healthcheck_pattern="$healthcheck_name" ;;
    esac

    awk -F '\t' -v names="$healthcheck_pattern" '
        BEGIN {
            count = split(names, accepted, "|")
        }
        {
            for (item = 1; item <= count; item++) {
                if ($1 == accepted[item]) {
                    print
                    exit
                }
            }
        }
    ' "${FASTRPC_HEALTHCHECK_TSV:-/dev/null}"
}

# fastrpc_log_healthcheck_records
# Log every parsed FastRPC domain capability record for live CI evidence.
# Input: FASTRPC_HEALTHCHECK_TSV. Output: no machine-readable stdout contract.
# Returns: 0. Side effects: emits informational logs.
fastrpc_log_healthcheck_records() {
    while IFS="$(printf '\t')" read -r \
        hc_name hc_state hc_signed hc_unsigned hc_support hc_reason; do
        [ -n "$hc_name" ] || continue
        log_info "[FASTRPC-CAPABILITY] domain=$hc_name state=$hc_state signed_pd=$hc_signed unsigned_pd=$hc_unsigned support=$hc_support support_reason=$hc_reason source=fastrpc-healthcheck artifact=$FASTRPC_HEALTHCHECK_TSV"
    done <"$FASTRPC_HEALTHCHECK_TSV"
}

# fastrpc_healthcheck_supported_domains
# Select online, FastRPC-supported domain IDs from the parsed healthcheck table.
# Input: FASTRPC_HEALTHCHECK_TSV. Output: one numeric domain ID per stdout line.
# Returns: 0. Side effects: logs exclusion and mapping diagnostics to stderr.
fastrpc_healthcheck_supported_domains() {
    while IFS="$(printf '\t')" read -r \
        hc_name hc_state hc_signed hc_unsigned hc_support hc_reason; do
        if [ "$hc_state" != "online" ]; then
            log_info "[FASTRPC-DISCOVERY] domain=$hc_name eligible=no reason=healthcheck-state-$hc_state support_reason=$hc_reason artifact=$FASTRPC_HEALTHCHECK_TSV" >&2
            continue
        fi

        if [ "$hc_support" != "yes" ]; then
            log_info "[FASTRPC-DISCOVERY] domain=$hc_name eligible=no reason=healthcheck-support-$hc_support support_reason=$hc_reason artifact=$FASTRPC_HEALTHCHECK_TSV" >&2
            continue
        fi

        hc_domain="$(name_to_domain "$hc_name")"
        if [ -n "$hc_domain" ]; then
            printf '%s\n' "$hc_domain"
        else
            log_warn "[FASTRPC-DISCOVERY] domain=$hc_name eligible=no reason=unmapped-healthcheck-domain" >&2
        fi
    done <"$FASTRPC_HEALTHCHECK_TSV"
}

# fastrpc_healthcheck_domain_ready DOMAIN_ID
# Enforce that an explicitly selected domain is listed, online, and supported.
# Input: numeric domain ID and FASTRPC_HEALTHCHECK_TSV. Output: no stdout contract.
# Returns: 0 when ready, 1 when unhealthy, 2 when unlisted.
# Side effects: emits failure diagnostics.
fastrpc_healthcheck_domain_ready() {
    healthcheck_record="$(fastrpc_healthcheck_record "$1")"
    if [ -z "$healthcheck_record" ]; then
        log_fail "[FASTRPC-CAPABILITY] domain=$(domain_to_name "$1") expected=healthcheck-record observed=not-listed artifact=$FASTRPC_HEALTHCHECK_TSV"
        return 2
    fi

    IFS="$(printf '\t')" read -r \
        hc_name hc_state hc_signed hc_unsigned hc_support hc_reason <<EOF
$healthcheck_record
EOF

    if [ "$hc_state" != "online" ] || [ "$hc_support" != "yes" ]; then
        log_fail "[FASTRPC-CAPABILITY] domain=$hc_name expected=online-and-supported observed_state=$hc_state observed_support=$hc_support support_reason=$hc_reason artifact=$FASTRPC_HEALTHCHECK_TSV"
        return 1
    fi

    return 0
}

# fastrpc_remoteproc_identity_domain NAME FIRMWARE
# Map one remoteproc name and firmware path to a FastRPC domain using whole identity tokens.
# Inputs: remoteproc name and firmware path. Output: numeric domain ID on stdout when recognized.
# Returns: 0 when mapped, 1 otherwise. Side effects: none.
fastrpc_remoteproc_identity_domain() {
    remoteproc_name="$1"
    remoteproc_firmware="$2"
    remoteproc_firmware_name="$(basename "$remoteproc_firmware" 2>/dev/null || true)"
    identity_tokens="$(
        printf '%s\n%s\n' "$remoteproc_name" "$remoteproc_firmware_name" |
            tr '[:upper:]' '[:lower:]' |
            tr -cs '[:alnum:]' '\n'
    )"

    mapped_domains=""
    for identity_token in $identity_tokens; do
        identity_domain="$(name_to_domain "$identity_token")"
        if [ -n "$identity_domain" ]; then
            mapped_domains="$(fastrpc_append_word_unique "$mapped_domains" "$identity_domain")"
        fi
    done

    case "$mapped_domains" in
        "")
            return 1
            ;;
        *" "*)
            return 1
            ;;
        *)
            printf '%s\n' "$mapped_domains"
            return 0
            ;;
    esac
}

# fastrpc_remoteproc_state_up STATE
# True when a remoteproc sysfs state means the DSP runs: "running" after
# Linux booted it, or "attached" when Linux attached to a DSP the boot
# firmware had already started (remoteproc_sysfs.c rproc_state_string;
# qcom_q6v5_pas early_boot DSPs start DETACHED and are attached).
fastrpc_remoteproc_state_up() {
    case "$1" in
        running|attached) return 0 ;;
    esac
    return 1
}

# fastrpc_remoteproc_domain_state DOMAIN_ID
# Resolve an exact-domain running remoteproc record, retaining the first exact non-running match for diagnostics.
# Input: numeric domain ID. Output: state|path|firmware|name on stdout.
# Returns: 0 when found, 2 otherwise. Side effects: read-only shared-helper probes.
fastrpc_remoteproc_domain_state() {
    domain_id="$1"
    domain_aliases="$(fastrpc_domain_field "$domain_id" 5)"
    fallback_record=""

    for domain_alias in $domain_aliases; do
        remoteproc_entries="$(
            get_remoteproc_by_firmware "$domain_alias" "" all 2>/dev/null || true
        )"
        [ -n "$remoteproc_entries" ] || continue

        while IFS='|' read -r remoteproc_path remoteproc_state remoteproc_firmware remoteproc_name; do
            [ -n "$remoteproc_path" ] || continue
            remoteproc_domain="$(
                fastrpc_remoteproc_identity_domain \
                    "$remoteproc_name" \
                    "$remoteproc_firmware" || true
            )"

            if [ "$remoteproc_domain" != "$domain_id" ]; then
                log_debug "remoteproc: requested=$(domain_to_name "$domain_id") rejected_path=$remoteproc_path mapped_domain=${remoteproc_domain:-unmapped} firmware=$remoteproc_firmware name=$remoteproc_name"
                continue
            fi

            remoteproc_record="${remoteproc_state}|${remoteproc_path}|${remoteproc_firmware}|${remoteproc_name}"

            if fastrpc_remoteproc_state_up "$remoteproc_state"; then
                printf '%s\n' "$remoteproc_record"
                return 0
            fi

            if [ -z "$fallback_record" ]; then
                fallback_record="$remoteproc_record"
            fi
        done <<EOF
$remoteproc_entries
EOF
    done

    if [ -n "$fallback_record" ]; then
        printf '%s\n' "$fallback_record"
        return 0
    fi

    return 2
}

# fastrpc_dt_has_domain_remoteproc DOMAIN_ID
# Tell whether the runtime device tree enables a remoteproc for a FastRPC
# domain, matching any of its firmware aliases, e.g. cdsp or cdsp0 for CDSP.
# Input: numeric domain ID. Output: none.
# Returns: 0 when one is enabled, 1 when none is, 2 when the device tree could
# not be scanned, 3 for an unknown domain. Side effects: read-only DT probes.
fastrpc_dt_has_domain_remoteproc() {
    fdhdr_aliases="$(fastrpc_domain_field "$1" 5)"
    [ -n "$fdhdr_aliases" ] || return 3
    fdhdr_rc=1
    for fdhdr_alias in $fdhdr_aliases; do
        dt_has_remoteproc_fw "$fdhdr_alias"
        case $? in
            0)
                return 0
                ;;
            1)
                ;;
            *)
                fdhdr_rc=2
                ;;
        esac
    done
    return "$fdhdr_rc"
}

# fastrpc_domain_ready DOMAIN_ID
# Validate domain readiness from parsed healthcheck data or remoteproc fallback evidence.
# Input: numeric domain ID and optional FASTRPC_HEALTHCHECK_TSV. Output: no stdout contract.
# Returns: 0 when ready, 1 when unhealthy, 2 when runtime evidence is absent.
# Side effects: emits failure diagnostics.
fastrpc_domain_ready() {
    domain_id="$1"

    if [ -s "${FASTRPC_HEALTHCHECK_TSV:-}" ]; then
        fastrpc_healthcheck_domain_ready "$domain_id"
        return $?
    fi

    remoteproc_record="$(fastrpc_remoteproc_domain_state "$domain_id")"
    if [ -z "$remoteproc_record" ]; then
        log_fail "[FASTRPC-CAPABILITY] domain=$(domain_to_name "$domain_id") expected=runtime-remoteproc observed=not-found"
        return 2
    fi

    IFS='|' read -r remoteproc_state remoteproc_path remoteproc_firmware remoteproc_name <<EOF
$remoteproc_record
EOF

    if ! fastrpc_remoteproc_state_up "$remoteproc_state"; then
        log_fail "[FASTRPC-CAPABILITY] domain=$(domain_to_name "$domain_id") expected=remoteproc-running-or-attached observed=$remoteproc_state path=$remoteproc_path firmware=$remoteproc_firmware name=$remoteproc_name"
        return 1
    fi

    return 0
}

# discover_supported_domains
# Dynamically select runnable FastRPC domains from healthcheck or runtime fallback data.
# Inputs: healthcheck globals, DT, remoteproc, and FastRPC endpoint devices.
# Output: one numeric domain ID per stdout line. Returns: 0.
# Side effects: emits discovery and exclusion diagnostics to stderr.
discover_supported_domains() {
    echo "[INFO] $(date '+%Y-%m-%d %H:%M:%S') - discover_supported_domains: helper-backed discovery active" >&2

    if [ -s "${FASTRPC_HEALTHCHECK_TSV:-}" ]; then
        fastrpc_healthcheck_supported_domains
        return
    fi

    for fw in $(fastrpc_domain_table | awk -F '|' '{print $5}'); do
        entries="$(get_remoteproc_by_firmware "$fw" "" all 2>/dev/null || true)"

        if [ -n "$entries" ]; then
            while IFS='|' read -r rpath rstate rfirm rname; do
                d="$(fastrpc_remoteproc_identity_domain "$rname" "$rfirm" || true)"

                if [ -n "$d" ]; then
                    if ! fastrpc_remoteproc_state_up "$rstate"; then
                        log_info "[FASTRPC-DISCOVERY] domain=$(domain_to_name "$d") eligible=no reason=remoteproc-state-$rstate" >&2
                    else
                        if fastrpc_domain_endpoint_available "$d"; then
                            printf '%s\n' "$d"
                            log_debug "discover: fw=$fw rname=$rname rfirm=$rfirm domain=$d state=$rstate"
                        else
                            label="$(domain_to_endpoint_label "$d")"
                            log_info "[FASTRPC-DISCOVERY] domain=$(domain_to_name "$d") eligible=no reason=endpoint-absent expected=/dev/fastrpc-${label}[-secure]" >&2
                        fi
                    fi
                else
                    log_debug "discover: fw=$fw rname=$rname rfirm=$rfirm domain=<unmapped-or-ambiguous>"
                fi
            done <<EOF
$entries
EOF
        elif dt_has_remoteproc_fw "$fw"; then
            d="$(name_to_domain "$fw")"

            if [ -n "$d" ]; then
                if ! fastrpc_domain_endpoint_available "$d"; then
                    label="$(domain_to_endpoint_label "$d")"
                    log_warn "$(domain_to_name "$d"): skipped (/dev/fastrpc-${label}[-secure] absent)" >&2
                else
                    printf '%s\n' "$d"
                    log_debug "discover: fw=$fw dt-only domain=$d"
                fi
            fi
        else
            log_debug "discover: fw=$fw not present"
        fi
    done
}

# resolve_domains_to_test
# Apply CLI, environment, and dynamic-discovery precedence to the domain selection.
# Inputs: CLI_DOMAIN*, DOMAIN_MODE, FASTRPC_DOMAIN*, and runtime discovery.
# Output: unique space-separated valid domain IDs on stdout. Returns: 0.
# Side effects: logs invalid entries and verbose diagnostics.
resolve_domains_to_test() {
    resolved=""

    if [ -n "$CLI_DOMAIN_NAME" ]; then
        resolved="$(name_to_domain "$CLI_DOMAIN_NAME")"
        if [ -z "$resolved" ]; then
            log_warn "Invalid CLI domain name '$CLI_DOMAIN_NAME'" >&2
        fi
    elif [ -n "$CLI_DOMAIN" ]; then
        if [ -n "$(fastrpc_domain_field "$CLI_DOMAIN" 2)" ]; then
            resolved="$CLI_DOMAIN"
        else
            log_warn "Invalid CLI domain '$CLI_DOMAIN'" >&2
        fi
    elif [ -n "${FASTRPC_DOMAIN_NAME:-}" ]; then
        resolved="$(name_to_domain "$FASTRPC_DOMAIN_NAME")"
        if [ -z "$resolved" ]; then
            log_warn "Invalid FASTRPC_DOMAIN_NAME '$FASTRPC_DOMAIN_NAME'" >&2
        fi
    elif [ -n "${FASTRPC_DOMAIN:-}" ]; then
        if [ -n "$(fastrpc_domain_field "$FASTRPC_DOMAIN" 2)" ]; then
            resolved="$FASTRPC_DOMAIN"
        else
            log_warn "Invalid FASTRPC_DOMAIN '$FASTRPC_DOMAIN'" >&2
        fi
    elif [ "$DOMAIN_MODE" = "single" ]; then
        resolved=""
    else
        resolved="$(discover_supported_domains)"
    fi

    log_debug "resolve: raw domains='$resolved'"

    valid=""
    for d in $resolved; do
        if [ -n "$(fastrpc_domain_field "$d" 2)" ]; then
            case " $valid " in
                *" $d "*)
                    :
                    ;;
                *)
                    if [ -n "$valid" ]; then
                        valid="${valid} ${d}"
                    else
                        valid="$d"
                    fi
                    ;;
            esac
        else
            log_warn "Ignoring invalid domain '$d'" >&2
        fi
    done

    printf '%s' "$valid"
}

# domain_supported_pds DOMAIN_ID
# Return signed and unsigned protection-domain modes supported by one DSP domain.
# Input: numeric domain ID and optional healthcheck table. Output: space-separated 0/1 values.
# Returns: 0. Side effects: none.
domain_supported_pds() {
    domain_id="$1"

    if [ -s "${FASTRPC_HEALTHCHECK_TSV:-}" ]; then
        healthcheck_record="$(fastrpc_healthcheck_record "$domain_id")"

        if [ -n "$healthcheck_record" ]; then
            IFS="$(printf '\t')" read -r \
                hc_name hc_state hc_signed hc_unsigned hc_support hc_reason <<EOF
$healthcheck_record
EOF
            supported_pds=""
            [ "$hc_signed" = "yes" ] && supported_pds="0"
            if [ "$hc_unsigned" = "yes" ]; then
                supported_pds="$(fastrpc_append_word_unique "$supported_pds" 1)"
            fi
            printf '%s' "$supported_pds"
            return
        fi
    fi

    fastrpc_domain_field "$domain_id" 6
}

# requested_pds
# Resolve requested protection-domain modes from compatibility and policy settings.
# Inputs: UNSIGNED_PD_FLAG, FASTRPC_UNSIGNED_PD, and PD_MODE.
# Output: space-separated 0/1 values on stdout. Returns: 0. Side effects: none.
requested_pds() {
    [ "$UNSIGNED_PD_FLAG" -eq 1 ] && {
        printf "%s" "1"
        return
    }

    [ "${FASTRPC_UNSIGNED_PD:-0}" -eq 1 ] && {
        printf "%s" "1"
        return
    }

    case "$PD_MODE" in
        signed-only) printf "%s" "0" ;;
        unsigned-only) printf "%s" "1" ;;
        both) printf "%s" "0 1" ;;
    esac
}

# effective_pds_for_domain DOMAIN_ID
# Intersect requested protection-domain modes with those supported by the domain.
# Input: numeric domain ID and current PD policy globals. Output: 0/1 values on stdout.
# Returns: 0. Side effects: none.
effective_pds_for_domain() {
    domain="$1"
    requested="$(requested_pds)"
    supported="$(domain_supported_pds "$domain")"
    effective=""

    for req in $requested; do
        for sup in $supported; do
            [ "$req" = "$sup" ] && effective="$(append_unique "$effective" "$req")"
        done
    done

    printf "%s" "$effective"
}

# fastrpc_domain_endpoint_available DOMAIN_ID
# Check whether a normal or secure character device exists for a FastRPC domain.
# Input: numeric domain ID. Output: none.
# Returns: 0 when an endpoint exists, 1 otherwise. Side effects: none.
fastrpc_domain_endpoint_available() {
    label="$(domain_to_endpoint_label "$1")"
    [ -n "$label" ] || return 1
    [ -c "/dev/fastrpc-${label}" ] || [ -c "/dev/fastrpc-${label}-secure" ]
}
