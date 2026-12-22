#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared GPIO helpers: gpiochip discovery through the gpio bus and runtime
# device tree, libgpiod command-line adapters, and a test-owned gpio-sim chip.
#
# Kernel interfaces (drivers/gpio/gpiolib.c, gpiolib-cdev.c, gpio-sim.c):
# - /sys/bus/gpio/devices/gpiochipN/of_node links the chip to its DT node.
# - /dev/gpiochipN is the character device used by libgpiod.
# - Lines outside the valid mask, such as gpio-reserved-ranges, and requested
#   lines are reported as used by the line-info ioctl.
# - gpio-sim chips are created under configfs gpio-sim and expose
#   sim_gpioN/{pull,value} sysfs attributes for each line.
#
# libgpiod v1 and v2 command lines differ. gpio_tool_probe selects the
# adapter from the installed tool's own help text, never from a version.
# Without the libgpiod tools it selects the bundled gpio_cdev.py client of
# the same character-device uAPI, run by python3.

# shellcheck disable=SC2034 # GPIO_* results are read by sourcing runners.
GPIO_TOOL_API=""
GPIO_TOOL_CONSUMER=""
GPIO_SIM_CONFIGFS=""
GPIO_SIM_DIR=""
GPIO_SIM_CHIP=""
GPIO_SIM_DEV=""
GPIO_SIM_HOG=""
GPIO_SIM_MODULE_LOADED=0
GPIO_SIM_CONFIGFS_MOUNTED=0
GPIO_REASON=""

# gpio_chip_list
# Print one line per registered gpiochip: "gpiochipN|<resolved DT node or ->".
# Returns 1 when the gpio bus exposes no chip.
gpio_chip_list() {
    gcl_found=0
    for gcl_dev in /sys/bus/gpio/devices/gpiochip*; do
        [ -e "$gcl_dev" ] || continue
        gcl_name=${gcl_dev##*/}
        case "$gcl_name" in
            gpiochip[0-9]*) ;;
            *) continue ;;
        esac
        gcl_node="-"
        if [ -e "$gcl_dev/of_node" ]; then
            gcl_node=$(readlink -f "$gcl_dev/of_node" 2>/dev/null || printf '%s\n' -)
        fi
        printf '%s|%s\n' "$gcl_name" "$gcl_node"
        gcl_found=1
    done
    [ "$gcl_found" -eq 1 ]
}

# gpio_chip_for_dt_node <chip-list-file> <resolved-node>
# Print the gpiochip names registered for a DT node, one per line.
gpio_chip_for_dt_node() {
    awk -F '|' -v n="$2" '$2 == n { print $1; f = 1 } END { exit !f }' "$1"
}

# gpio_chip_line_count <chip>
# Print the number of lines of a chip, from gpiodetect, the character-device
# client or gpiolib debugfs.
gpio_chip_line_count() {
    gclc_out=""
    if [ "$GPIO_TOOL_API" = cdev ]; then
        gclc_out=$(gpio_cdev detect 2>/dev/null || true)
    elif command -v gpiodetect >/dev/null 2>&1; then
        gclc_out=$(gpiodetect 2>/dev/null || true)
    fi
    if [ -n "$gclc_out" ]; then
        gclc=$(printf '%s\n' "$gclc_out" | awk -v c="$1" '
            $1 == c {
                for (i = 2; i <= NF; i++) {
                    if ($i ~ /^\([0-9]+$/) {
                        v = substr($i, 2)
                        print v
                        exit
                    }
                }
            }')
        if [ -n "$gclc" ]; then
            printf '%s\n' "$gclc"
            return 0
        fi
    fi
    for gclc_root in /sys/kernel/debug /debug; do
        [ -r "$gclc_root/gpio" ] || continue
        gclc=$(awk -v c="$1:" '$1 == c && $3 ~ /^GPIOs/ { print $2; exit }' "$gclc_root/gpio" 2>/dev/null)
        if [ -n "$gclc" ]; then
            printf '%s\n' "$gclc"
            return 0
        fi
    done
    return 1
}

# gpio_dt_u32_cells <node> <property>
# Print a DT property as decimal 32-bit big-endian cells, one per line.
gpio_dt_u32_cells() {
    gduc_hex=$(dt_property_hex "$1" "$2") || return 1
    printf '%s\n' "$gduc_hex" | awk '
        {
            n = length($0) / 8
            for (i = 0; i < n; i++) {
                cell = substr($0, i * 8 + 1, 8)
                v = 0
                for (j = 1; j <= 8; j++) {
                    v = v * 16 + index("0123456789abcdef", substr(cell, j, 1)) - 1
                }
                print v
            }
        }'
}

# gpio_dt_ranges_span <node>
# Print the highest GPIO offset + 1 declared by gpio-ranges entries of a node.
# Each entry is <pinctrl-phandle gpio-offset pin-offset count>.
# Returns 1 when the node has no gpio-ranges property.
gpio_dt_ranges_span() {
    gpio_dt_u32_cells "$1" gpio-ranges | awk '
        { c[NR % 4] = $1 }
        NR % 4 == 0 {
            end = c[2] + c[0]
            if (end > max) {
                max = end
            }
            seen = 1
        }
        END {
            if (!seen) {
                exit 1
            }
            print max
        }'
}

# gpio_dt_reserved_lines <node>
# Print the line offsets listed by gpio-reserved-ranges, one per line.
gpio_dt_reserved_lines() {
    gpio_dt_u32_cells "$1" gpio-reserved-ranges | awk '
        NR % 2 == 1 { start = $1 }
        NR % 2 == 0 {
            for (i = 0; i < $1; i++) {
                print start + i
            }
        }'
}

# gpio_cdev <command> [args...]
# Run the bundled GPIO character-device client, see Runner/utils/gpio_cdev.py.
gpio_cdev() {
    python3 "$TOOLS/gpio_cdev.py" "$@"
}

# gpio_tool_probe
# Select the line request adapter. Sets GPIO_TOOL_API to v2, v1 or v1-nobias
# for the libgpiod tools, or cdev for the bundled client when a libgpiod tool
# is missing, and GPIO_TOOL_CONSUMER to the consumer name the adapter's
# requests carry. Returns 1 and sets GPIO_REASON when neither is usable.
gpio_tool_probe() {
    GPIO_TOOL_API=""
    GPIO_TOOL_CONSUMER=""
    gtp_missing=""
    for gtp_cmd in gpiodetect gpioinfo gpioget gpioset gpiomon; do
        if ! command -v "$gtp_cmd" >/dev/null 2>&1; then
            gtp_missing=$gtp_cmd
            break
        fi
    done
    if [ -n "$gtp_missing" ]; then
        if command -v python3 >/dev/null 2>&1 && [ -r "$TOOLS/gpio_cdev.py" ] &&
           gpio_cdev probe >/dev/null 2>&1; then
            GPIO_TOOL_API=cdev
            GPIO_TOOL_CONSUMER=testkit-gpio-cdev
            log_info "libgpiod tool $gtp_missing is not installed, using the bundled character-device client $TOOLS/gpio_cdev.py"
            return 0
        fi
        GPIO_REASON="libgpiod tool $gtp_missing is not installed and the bundled client $TOOLS/gpio_cdev.py cannot run (needs python3 with fcntl), install libgpiod-tools (Yocto) or gpiod (Debian/Ubuntu), or python3"
        return 1
    fi
    GPIO_TOOL_CONSUMER=gpiomon
    gtp_help=$(gpioget --help 2>&1 || true)
    case "$gtp_help" in
        *--chip*)
            GPIO_TOOL_API=v2
            ;;
        *--bias*)
            GPIO_TOOL_API=v1
            ;;
        *active-low*)
            GPIO_TOOL_API=v1-nobias
            ;;
        *)
            GPIO_REASON="gpioget --help does not describe a supported libgpiod command line"
            return 1
            ;;
    esac
    return 0
}

# gpio_chips_detect <log-file>
# Write the adapter's chip listing, "gpiochipN [label] (N lines)", to
# <log-file>.
gpio_chips_detect() {
    if [ "$GPIO_TOOL_API" = cdev ]; then
        gpio_cdev detect >"$1" 2>&1
    else
        gpiodetect >"$1" 2>&1
    fi
}

# gpio_chip_info_dump <chip> <log-file>
# Write the adapter's line listing of a chip to <log-file> and print the
# number of lines it lists.
gpio_chip_info_dump() {
    case "$GPIO_TOOL_API" in
        v2) gpioinfo -c "$1" >"$2" 2>&1 ;;
        cdev) gpio_cdev info "$1" >"$2" 2>&1 ;;
        *) gpioinfo "$1" >"$2" 2>&1 ;;
    esac
    grep -Ec '^[[:space:]]*line[[:space:]]+[0-9]+:' "$2" || true
}

# gpio_chip_line_infos <chip>
# Print normalized info for every line of a chip: "<offset> used=<0|1>
# direction=<input|output> active_low=<0|1> consumer=<name|->".
gpio_chip_line_infos() {
    case "$GPIO_TOOL_API" in
        cdev)
            gpio_cdev info "$1" 2>/dev/null | sed -n 's/^line \([0-9][0-9]*\): /\1 /p'
            return
            ;;
        v2) gcli_out=$(gpioinfo -c "$1" 2>/dev/null) || return 1 ;;
        *) gcli_out=$(gpioinfo "$1" 2>/dev/null) || return 1 ;;
    esac
    printf '%s\n' "$gcli_out" | awk -v api="$GPIO_TOOL_API" '
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (line !~ /^line[[:space:]]+[0-9]+:/) {
                next
            }
            o = line
            sub(/^line[[:space:]]+/, "", o)
            sub(/:.*/, "", o)
            used = 0
            consumer = "-"
            if (api == "v2") {
                if (match(line, /consumer=("[^"]*"|[^[:space:]]+)/)) {
                    used = 1
                    consumer = substr(line, RSTART + 9, RLENGTH - 9)
                }
            } else {
                # v1 prints every flag in one bracket, e.g. "[used pull-up]".
                if (line ~ /\[used[] ]/ || line ~ /[[:space:]]"[^"]*"[[:space:]]+(input|output)/) {
                    used = 1
                }
                if (match(line, /"[^"]*"[[:space:]]+(input|output)/)) {
                    consumer = substr(line, RSTART, RLENGTH)
                    sub(/[[:space:]]+(input|output)$/, "", consumer)
                } else if (line ~ /[[:space:]]kernel[[:space:]]/) {
                    used = 1
                    consumer = "kernel"
                }
            }
            gsub(/"/, "", consumer)
            dir = (line ~ /[[:space:]]output([[:space:]]|$)/) ? "output" : "input"
            al = (line ~ /active-low/) ? 1 : 0
            gsub(/[[:space:]]/, "_", consumer)
            printf "%d used=%d direction=%s active_low=%d consumer=%s\n", o, used, dir, al, consumer
        }'
}

# gpio_line_info <chip> <offset>
# Print normalized line info: "used=<0|1> direction=<input|output>
# active_low=<0|1> consumer=<name|->". Returns 1 when the line is not listed.
gpio_line_info() {
    if [ "$GPIO_TOOL_API" = cdev ]; then
        gli_out=$(gpio_cdev info "$1" "$2" 2>/dev/null) || return 1
        printf '%s\n' "${gli_out#line *: }"
        return 0
    fi
    gpio_chip_line_infos "$1" | awk -v off="$2" '
        $1 == off {
            sub(/^[0-9]+ /, "")
            print
            found = 1
            exit
        }
        END {
            exit !found
        }'
}

# gpio_line_info_field <info> <field>
# Print one field of gpio_line_info output.
gpio_line_info_field() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# gpio_get <chip> <offset> <active-low 0|1> [bias]
# Request the line as input, read it and release it. Prints 0 or 1, or the
# request error on stderr when it fails.
# bias is pull-up, pull-down or disabled; empty keeps the current setting.
gpio_get() {
    set -- "$1" "$2" "$3" "${4:-}"
    # libgpiod v1 spells the no-bias setting "disable".
    if [ "$4" = disabled ] && [ "$GPIO_TOOL_API" = v1 ]; then
        set -- "$1" "$2" "$3" disable
    fi
    gg_flags=""
    [ "$3" = 1 ] && gg_flags="-l"
    case "$GPIO_TOOL_API" in
        v2)
            # shellcheck disable=SC2086 # Optional flags are single words.
            gg_out=$(gpioget -c "$1" $gg_flags ${4:+-b "$4"} "$2" 2>&1) || { printf "%s\n" "$gg_out" >&2; return 1; }
            ;;
        v1)
            # shellcheck disable=SC2086 # Optional flags are single words.
            gg_out=$(gpioget $gg_flags ${4:+-B "$4"} "$1" "$2" 2>&1) || { printf "%s\n" "$gg_out" >&2; return 1; }
            ;;
        v1-nobias)
            [ -z "$4" ] || return 2
            # shellcheck disable=SC2086 # Optional flags are single words.
            gg_out=$(gpioget $gg_flags "$1" "$2" 2>&1) || { printf "%s\n" "$gg_out" >&2; return 1; }
            ;;
        cdev)
            # shellcheck disable=SC2086 # Optional flags are single words.
            gg_out=$(gpio_cdev get "$1" "$2" $gg_flags ${4:+-b "$4"} 2>&1) || { printf "%s\n" "$gg_out" >&2; return 1; }
            ;;
        *)
            return 1
            ;;
    esac
    case "$gg_out" in
        *=inactive*|0) printf '0\n' ;;
        *=active*|1) printf '1\n' ;;
        *) return 1 ;;
    esac
}

# gpio_wait_requested <pid> <chip> <offset> <info-pattern>
# Wait up to 2 s for a background request process to hold the line, that is
# for its line info to match the shell pattern. Returns 1 when the process
# exited or the line was not held in time.
gpio_wait_requested() {
    gwr_i=0
    while [ "$gwr_i" -lt 20 ]; do
        kill -0 "$1" 2>/dev/null || return 1
        gwr_info=$(gpio_line_info "$2" "$3" 2>/dev/null || true)
        # shellcheck disable=SC2254 # The pattern is a caller-supplied glob.
        case "$gwr_info" in
            $4) return 0 ;;
        esac
        sleep 0.1 2>/dev/null || sleep 1
        gwr_i=$((gwr_i + 1))
    done
    return 1
}

# gpio_hold_output <chip> <offset> <value> <active-low 0|1> <log-file>
# Start a background gpioset that holds the line driven to value until
# gpio_release_hold. Sets GPIO_HOLD_PID. Returns 1 if the request failed.
gpio_hold_output() {
    GPIO_HOLD_PID=""
    gho_flags=""
    [ "$4" = 1 ] && gho_flags="-l"
    case "$GPIO_TOOL_API" in
        v2)
            # shellcheck disable=SC2086 # Optional flags are single words.
            gpioset -c "$1" $gho_flags "$2=$3" >"$5" 2>&1 &
            ;;
        v1|v1-nobias)
            # shellcheck disable=SC2086 # Optional flags are single words.
            gpioset -m signal $gho_flags "$1" "$2=$3" >"$5" 2>&1 &
            ;;
        cdev)
            # shellcheck disable=SC2086 # Optional flags are single words.
            python3 "$TOOLS/gpio_cdev.py" set "$1" "$2" "$3" $gho_flags >"$5" 2>&1 &
            ;;
        *)
            return 1
            ;;
    esac
    GPIO_HOLD_PID=$!
    gpio_wait_requested "$GPIO_HOLD_PID" "$1" "$2" '*used=1*direction=output*' && return 0
    if ! kill -0 "$GPIO_HOLD_PID" 2>/dev/null; then
        wait "$GPIO_HOLD_PID" 2>/dev/null || true
        GPIO_HOLD_PID=""
    fi
    return 1
}

# gpio_hold_input <chip> <offset> <log-file>
# Hold the line requested as an input until gpio_stop_pid. The cdev client
# holds a plain input request. libgpiod has no input-holding tool, so gpiomon
# holds it with edge detection. Sets GPIO_HOLD_PID. Returns 1 when the request
# failed.
gpio_hold_input() {
    GPIO_HOLD_PID=""
    if [ "$GPIO_TOOL_API" != cdev ]; then
        gpio_monitor_start "$1" "$2" 1000000 "$3" || return 1
        GPIO_HOLD_PID=$GPIO_MON_PID
        GPIO_MON_PID=""
        return 0
    fi
    python3 "$TOOLS/gpio_cdev.py" hold "$1" "$2" >"$3" 2>&1 &
    GPIO_HOLD_PID=$!
    gpio_wait_requested "$GPIO_HOLD_PID" "$1" "$2" '*used=1*direction=input*' && return 0
    if ! kill -0 "$GPIO_HOLD_PID" 2>/dev/null; then
        wait "$GPIO_HOLD_PID" 2>/dev/null || true
        GPIO_HOLD_PID=""
    fi
    return 1
}

# gpio_monitor_start <chip> <offset> <events> <log-file>
# Start a background gpiomon waiting for the given number of edge events on
# both edges. Sets GPIO_MON_PID. Returns 1 when the request failed.
gpio_monitor_start() {
    GPIO_MON_PID=""
    case "$GPIO_TOOL_API" in
        v2) gpiomon -c "$1" -e both -n "$3" "$2" >"$4" 2>&1 & ;;
        v1|v1-nobias) gpiomon -r -f -n "$3" "$1" "$2" >"$4" 2>&1 & ;;
        cdev) python3 "$TOOLS/gpio_cdev.py" mon "$1" "$2" -n "$3" >"$4" 2>&1 & ;;
        *) return 1 ;;
    esac
    GPIO_MON_PID=$!
    gpio_wait_requested "$GPIO_MON_PID" "$1" "$2" '*used=1*' && return 0
    if ! kill -0 "$GPIO_MON_PID" 2>/dev/null; then
        wait "$GPIO_MON_PID" 2>/dev/null || true
        GPIO_MON_PID=""
    fi
    return 1
}

# gpio_count_events <log-file>
# Print the number of edge events recorded by gpiomon or the cdev client.
gpio_count_events() {
    # grep -c prints 0 and fails when nothing matches, print one count.
    gce_n=$(grep -Eci 'rising|falling' "$1" 2>/dev/null) || true
    printf '%s\n' "${gce_n:-0}"
}

# gpio_stop_pid <pid>
# Stop a background line request process and reap it. Safe on an empty pid.
# A process that survives SIGKILL for 2 s, typically blocked in the kernel
# releasing its line, is logged and left unreaped, so that the caller still
# finishes; returns 1 then.
gpio_stop_pid() {
    [ -n "$1" ] || return 0
    if kill -0 "$1" 2>/dev/null; then
        kill -TERM "$1" 2>/dev/null || true
        gsp_i=0
        while kill -0 "$1" 2>/dev/null && [ "$gsp_i" -lt 20 ]; do
            sleep 0.1 2>/dev/null || sleep 1
            gsp_i=$((gsp_i + 1))
        done
        kill -KILL "$1" 2>/dev/null || true
        gsp_i=0
        while kill -0 "$1" 2>/dev/null && [ "$gsp_i" -lt 20 ]; do
            sleep 0.1 2>/dev/null || sleep 1
            gsp_i=$((gsp_i + 1))
        done
        if kill -0 "$1" 2>/dev/null; then
            log_warn "Line request process $1 survived SIGKILL, it is blocked in the kernel and left unreaped"
            return 1
        fi
    fi
    wait "$1" 2>/dev/null || true
    return 0
}

# gpio_sim_create <name> <num-lines> [hog-offset hog-consumer]
# Create and bring up a test-owned gpio-sim chip with one bank, optionally
# with one line hogged as output-high by an in-kernel consumer. Sets
# GPIO_SIM_DIR, GPIO_SIM_CHIP (gpiochipN) and GPIO_SIM_DEV (gpio-sim.N).
# Returns 0 on success, 2 when gpio-sim is unavailable, 1 on failure.
# GPIO_REASON explains a non-zero return.
gpio_sim_create() {
    GPIO_REASON=""
    gsc_cfg=""
    gsc_cfg=$(awk '$3 == "configfs" { print $2; exit }' /proc/mounts 2>/dev/null)
    if [ -z "$gsc_cfg" ] && [ -d /sys/kernel/config ]; then
        if mount -t configfs none /sys/kernel/config 2>/dev/null; then
            GPIO_SIM_CONFIGFS_MOUNTED=1
            gsc_cfg=/sys/kernel/config
        fi
    fi
    if [ -z "$gsc_cfg" ]; then
        GPIO_REASON="configfs is not mounted and could not be mounted at /sys/kernel/config, gpio-sim needs CONFIG_CONFIGFS_FS"
        return 2
    fi
    if [ ! -d "$gsc_cfg/gpio-sim" ]; then
        if command -v modprobe >/dev/null 2>&1 && modprobe gpio-sim >/dev/null 2>&1; then
            GPIO_SIM_MODULE_LOADED=1
        fi
    fi
    if [ ! -d "$gsc_cfg/gpio-sim" ]; then
        GPIO_REASON="gpio-sim is unavailable ($gsc_cfg/gpio-sim missing and modprobe gpio-sim failed), enable CONFIG_GPIO_SIM or select a real line with --chip and --line"
        return 2
    fi
    GPIO_SIM_CONFIGFS=$gsc_cfg/gpio-sim
    GPIO_SIM_DIR=$GPIO_SIM_CONFIGFS/$1
    if ! mkdir "$GPIO_SIM_DIR" 2>/dev/null || ! mkdir "$GPIO_SIM_DIR/bank0" 2>/dev/null; then
        GPIO_REASON="Cannot create gpio-sim configfs groups under $GPIO_SIM_DIR"
        return 1
    fi
    GPIO_SIM_HOG=""
    if [ -n "${3:-}" ]; then
        GPIO_SIM_HOG=$3
        if ! mkdir "$GPIO_SIM_DIR/bank0/line$3" "$GPIO_SIM_DIR/bank0/line$3/hog" 2>/dev/null ||
           ! printf '%s\n' "$4" >"$GPIO_SIM_DIR/bank0/line$3/hog/name" 2>/dev/null ||
           ! printf 'output-high\n' >"$GPIO_SIM_DIR/bank0/line$3/hog/direction" 2>/dev/null; then
            GPIO_REASON="Cannot configure a gpio-sim hog on line $3"
            return 1
        fi
    fi
    if ! printf '%s\n' "$2" >"$GPIO_SIM_DIR/bank0/num_lines" 2>/dev/null ||
       ! printf '1\n' >"$GPIO_SIM_DIR/live" 2>/dev/null; then
        GPIO_REASON="Cannot bring up gpio-sim chip $1 with $2 lines"
        return 1
    fi
    GPIO_SIM_CHIP=$(cat "$GPIO_SIM_DIR/bank0/chip_name" 2>/dev/null || true)
    GPIO_SIM_DEV=$(cat "$GPIO_SIM_DIR/dev_name" 2>/dev/null || true)
    case "$GPIO_SIM_CHIP" in
        gpiochip[0-9]*) ;;
        *)
            GPIO_REASON="gpio-sim chip $1 is live but reports chip_name '$GPIO_SIM_CHIP'"
            return 1
            ;;
    esac
    return 0
}

# gpio_sim_line_attr <offset> <pull|value>
# Print the sysfs path of a gpio-sim line attribute.
gpio_sim_line_attr() {
    printf '/sys/devices/platform/%s/%s/sim_gpio%s/%s\n' "$GPIO_SIM_DEV" "$GPIO_SIM_CHIP" "$1" "$2"
}

# gpio_sim_set_pull <offset> <pull-up|pull-down>
# Change the simulated external pull, which drives the input value.
gpio_sim_set_pull() {
    printf '%s\n' "$2" >"$(gpio_sim_line_attr "$1" pull)" 2>/dev/null
}

# gpio_sim_value <offset>
# Print the simulated line value, including a value driven by user space.
gpio_sim_value() {
    cat "$(gpio_sim_line_attr "$1" value)" 2>/dev/null
}

# gpio_sim_remove
# Tear down the test-owned gpio-sim chip, the module and configfs mount this
# test added. Safe to call more than once. Returns 1 on incomplete removal.
gpio_sim_remove() {
    gsr_failed=0
    if [ -n "$GPIO_SIM_DIR" ] && [ -d "$GPIO_SIM_DIR" ]; then
        printf '0\n' >"$GPIO_SIM_DIR/live" 2>/dev/null || true
        for gsr_line in "$GPIO_SIM_DIR"/bank0/line*; do
            [ -d "$gsr_line" ] || continue
            [ -d "$gsr_line/hog" ] && rmdir "$gsr_line/hog" 2>/dev/null
            rmdir "$gsr_line" 2>/dev/null || true
        done
        rmdir "$GPIO_SIM_DIR/bank0" 2>/dev/null || true
        if ! rmdir "$GPIO_SIM_DIR" 2>/dev/null; then
            log_fail "Cannot remove test-owned gpio-sim group $GPIO_SIM_DIR"
            gsr_failed=1
        fi
    fi
    [ "$gsr_failed" -eq 0 ] && GPIO_SIM_DIR=""
    if [ "$gsr_failed" -eq 0 ] && [ "$GPIO_SIM_MODULE_LOADED" -eq 1 ]; then
        modprobe -r gpio-sim >/dev/null 2>&1 && GPIO_SIM_MODULE_LOADED=0
    fi
    if [ "$gsr_failed" -eq 0 ] && [ "$GPIO_SIM_CONFIGFS_MOUNTED" -eq 1 ]; then
        umount /sys/kernel/config 2>/dev/null && GPIO_SIM_CONFIGFS_MOUNTED=0
    fi
    return "$gsr_failed"
}

# gpio_debugfs_line_pull <chip> <offset>
# Print the pull of a line from the pin-controller debugfs format
# "gpioN : in low func0 2mA pull down" (pinctrl-msm): pull-up, pull-down,
# disabled for "no pull", or keeper. Returns 1 when debugfs is unreadable or
# the chip uses another format.
gpio_debugfs_line_pull() {
    for gdlp_root in /sys/kernel/debug /debug; do
        [ -r "$gdlp_root/gpio" ] || continue
        awk -v c="$1:" -v g="gpio$2" '
            $1 ~ /^gpiochip[0-9]+:$/ {
                inchip = ($1 == c)
                next
            }
            inchip {
                name = $1
                sub(/:$/, "", name)
                if (name != g) {
                    next
                }
                pull = ""
                for (i = 2; i <= NF; i++) {
                    if ($i ~ /^[0-9]+mA$/) {
                        for (j = i + 1; j <= NF && $j != "remote-owned"; j++) {
                            pull = pull (pull == "" ? "" : " ") $j
                        }
                        break
                    }
                }
                if (pull == "pull up") print "pull-up"
                else if (pull == "pull down") print "pull-down"
                else if (pull == "no pull") print "disabled"
                else if (pull == "keeper") print "keeper"
                else exit
                found = 1
                exit
            }
            END {
                exit !found
            }' "$gdlp_root/gpio" 2>/dev/null
        return $?
    done
    return 1
}

# gpio_debugfs_line_state <chip> <offset>
# Print "<in|out> <high|low>" for a line from the chip's pin-controller
# section of the gpiolib debugfs file, as parsed by gpio_debugfs_pin_states:
# pinctrl-msm " gpioN : out high func0 ..." for line N and
# pinctrl-spmi-gpio " gpioN : in high normal vin-0 ...", numbered from 1,
# for line N-1. Returns 1 when debugfs is unreadable or the chip does not
# list the line in one of these formats.
gpio_debugfs_line_state() {
    gdls_states=$(gpio_debugfs_pin_states "$1") || return 1
    printf '%s\n' "$gdls_states" | awk -v o="$2" '
        $1 == o {
            lvl = ($3 == 1) ? "high" : "low"
            print $2, lvl
            found = 1
            exit
        }
        END {
            exit !found
        }'
}

# gpio_lines_same_chip <line-file> [max]
# Print the "<chip> <offset> ..." lines of a gpio_find_safe_lines file that
# belong to the chip with the most lines, the first such chip on a tie, at
# most [max] of them when it is given and not 0. Lines of one chip share its
# gpio_device and pin-controller register path, so concurrent requests on
# them contend in the same driver. Returns 1 when the file has no line.
gpio_lines_same_chip() {
    awk -v max="${2:-0}" '
        NF >= 2 {
            if (!($1 in n)) {
                order[++chips] = $1
            }
            line[$1, ++n[$1]] = $0
        }
        END {
            best = ""
            for (i = 1; i <= chips; i++) {
                if (best == "" || n[order[i]] > n[best]) best = order[i]
            }
            if (best == "") {
                exit 1
            }
            k = n[best]
            if (max > 0 && k > max) k = max
            for (j = 1; j <= k; j++) print line[best, j]
        }' "$1"
}

# gpio_debugfs_idle_inputs <chip>
# Print the offsets of lines that the pin-controller debugfs format
# "gpioN : in low func0 2mA pull down" (pinctrl-msm) shows as inputs muxed
# to the GPIO function (func0), held by a pull-up or pull-down and not
# remote-owned, and read at the level of that pull, so nothing external
# drives them. On pinctrl-msm a request without bias flags leaves such a pin
# unchanged: gpiolib applies no bias, the driver only clears output enable,
# and the mux is already GPIO. Returns 1 when none is listed.
gpio_debugfs_idle_inputs() {
    for gdii_root in /sys/kernel/debug /debug; do
        [ -r "$gdii_root/gpio" ] || continue
        awk -v c="$1:" '
            $1 ~ /^gpiochip[0-9]+:$/ {
                inchip = ($1 == c)
                next
            }
            inchip && $1 ~ /^gpio[0-9]+:?$/ {
                i = ($2 == ":") ? 3 : 2
                if ($i != "in" || $(i + 2) != "func0" || $NF == "remote-owned") {
                    next
                }
                if ($(NF - 1) != "pull" || ($NF != "up" && $NF != "down")) {
                    next
                }
                if (($NF == "up") != ($(i + 1) == "high")) {
                    next
                }
                off = $1
                sub(/^gpio/, "", off)
                sub(/:$/, "", off)
                print off
                found = 1
            }
            END {
                exit !found
            }' "$gdii_root/gpio" 2>/dev/null
        return $?
    done
    return 1
}

# gpio_find_idle_input_lines <count> <chip-list-file> [edge-log]
# Print "<chip> <offset>..." for the first chip of a gpio_chip_list file with
# <count> unused lines from gpio_debugfs_idle_inputs. Only chips whose DT node
# is an interrupt-controller qualify, such as the SoC TLMM: they support edge
# requests, and pin controllers without interrupts, such as LPASS LPI, rewrite
# the pull on every input request. With an edge-log, each line must also
# accept a brief edge-detection request: gpiolib line info does not report a
# line whose interrupt a driver already claimed through the DT, and requesting
# that interrupt again fails with EBUSY. Rejected lines and the claiming
# driver are appended to the edge-log. Returns 1 when no chip has enough.
gpio_find_idle_input_lines() {
    while IFS='|' read -r gfil_chip gfil_node; do
        [ -c "/dev/$gfil_chip" ] || continue
        [ -e "$gfil_node/interrupt-controller" ] || continue
        gfil_cand=$(gpio_debugfs_idle_inputs "$gfil_chip" | tr '\n' ' ') || continue
        [ -n "$gfil_cand" ] || continue
        gfil_infos=$(gpio_chip_line_infos "$gfil_chip" || true)
        gfil_sel=""
        gfil_n=0
        for gfil_off in $gfil_cand; do
            if printf '%s\n' "$gfil_infos" | grep -q "^$gfil_off used=0 "; then
                if [ -n "$3" ] && ! gpio_line_edge_ok "$gfil_chip" "$gfil_off" "$3"; then
                    continue
                fi
                gfil_sel="$gfil_sel $gfil_off"
                gfil_n=$((gfil_n + 1))
                [ "$gfil_n" -ge "$1" ] && break
            fi
        done
        if [ "$gfil_n" -ge "$1" ]; then
            printf '%s%s\n' "$gfil_chip" "$gfil_sel"
            return 0
        fi
    done <"$2"
    return 1
}

# gpio_line_edge_ok <chip> <offset> <log-file>
# Request edge detection on the line and release it at once. On failure,
# append the request error and the driver that already owns the line's
# interrupt to the log file and return 1.
gpio_line_edge_ok() {
    gpio_monitor_start "$1" "$2" 1000000 "$3.probe"
    gleo_rc=$?
    gpio_stop_pid "$GPIO_MON_PID"
    GPIO_MON_PID=""
    if [ "$gleo_rc" -ne 0 ]; then
        gleo_owner=$(gpio_irq_conflict_owner "$3.probe")
        printf '%s:%s edge request refused: %s%s\n' "$1" "$2" \
            "$(tail -n 1 "$3.probe" 2>/dev/null)" \
            "${gleo_owner:+ (interrupt owned by $gleo_owner)}" >>"$3"
    fi
    rm -f "$3.probe"
    return "$gleo_rc"
}

# gpio_irq_conflict_owner <request-log>
# When the failed edge request in the log reports EBUSY, print the owner
# named by the latest kernel "genirq: Flags mismatch irq N. <flags>
# (<GPIO_TOOL_CONSUMER>) vs. <flags> (<owner>)" message, which __setup_irq
# logs when a line's interrupt is already requested with other trigger
# flags. Prints nothing otherwise.
gpio_irq_conflict_owner() {
    grep -qi busy "$1" 2>/dev/null || return 0
    dmesg 2>/dev/null | awk -v c="($GPIO_TOOL_CONSUMER)" '
        /genirq: Flags mismatch irq/ && index($0, c) {
            o = $NF
            gsub(/[()]/, "", o)
        }
        END {
            if (o != "") {
                print o
            }
        }'
}

# gpio_find_held_line <chip>
# Print "<offset> <consumer>" of a valid line of <chip> already requested
# by a named consumer. A request for it fails with EBUSY in gpiolib before
# the driver or the pin is touched. Lines outside the valid mask are skipped
# because pin-controller debugfs does not list them. Returns 1 when none.
gpio_find_held_line() {
    gfhl_valid=$(gpio_debugfs_line_offsets "$1" | tr '\n' ' ') || return 1
    gpio_chip_line_infos "$1" | awk -v valid=" $gfhl_valid" '
        $2 == "used=1" {
            c = $NF
            sub(/^consumer=/, "", c)
            if (c != "-" && c != "" && index(valid, " " $1 " ")) {
                print $1, c
                found = 1
                exit
            }
        }
        END {
            exit !found
        }'
}

# gpio_debugfs_line_offsets <chip>
# Print the offsets of the lines listed in the chip's pin-controller
# debugfs section. Returns 1 when debugfs is unreadable or lists none.
gpio_debugfs_line_offsets() {
    for gdlo_root in /sys/kernel/debug /debug; do
        [ -r "$gdlo_root/gpio" ] || continue
        awk -v c="$1:" '
            $1 ~ /^gpiochip[0-9]+:$/ {
                inchip = ($1 == c)
                next
            }
            inchip && $1 ~ /^gpio[0-9]+:?$/ {
                off = $1
                sub(/^gpio/, "", off)
                sub(/:$/, "", off)
                print off
                found = 1
            }
            END {
                exit !found
            }' "$gdlo_root/gpio" 2>/dev/null
        return $?
    done
    return 1
}

# gpio_cdev_select
# Select the bundled character-device client as the line request adapter,
# also when the libgpiod tools are installed. The concurrency, stability and
# KPI suites need its cycle, race, watch and kpi commands, which no libgpiod
# tool provides. Returns 1 and sets GPIO_REASON when it cannot run.
gpio_cdev_select() {
    if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$TOOLS/gpio_cdev.py" ] ||
       ! gpio_cdev probe >/dev/null 2>&1; then
        GPIO_REASON="The bundled GPIO character-device client $TOOLS/gpio_cdev.py cannot run, it needs python3 with fcntl in the image"
        return 1
    fi
    GPIO_TOOL_API=cdev
    GPIO_TOOL_CONSUMER=testkit-gpio-cdev
    return 0
}

# gpio_cdev_start <log-file> <command> [args...]
# Start the bundled client in the background with its output in <log-file>.
# Sets GPIO_CDEV_PID.
gpio_cdev_start() {
    gcs_log=$1
    shift
    python3 "$TOOLS/gpio_cdev.py" "$@" >"$gcs_log" 2>&1 &
    GPIO_CDEV_PID=$!
}

# gpio_cdev_bounded <seconds> <log-file> <command> [args...]
# Run the bundled client with stdin from /dev/null and its output in
# <log-file> through run_with_bounded_timeout_capture, polling every 20 ms
# (BOUNDED_TIMEOUT_POLL_INTERVAL) so that short calls in a loop keep their
# pace. While it runs, the client is BOUNDED_TIMEOUT_PID, which a cleanup
# callback stops with bounded_timeout_cancel. A client still running at the
# deadline, for example blocked in the kernel on a line release, has its
# process state and kernel stack saved in <log-file>.process and replayed to
# the console, is stopped with TERM, then KILL, and a "gpio_cdev: ..." line
# naming the deadline is appended to <log-file>.
# Returns the client's exit status, 124 when it was stopped at the deadline
# and 125 when it survived KILL or could not be started. A survivor,
# typically in an uninterruptible kernel wait, is left unreaped in
# GPIO_CDEV_PID so that the caller still finishes and publishes its result.
# The client is started as an executable rather than through
# gpio_cdev_start: a backgrounded shell function is a subshell, whose PID is
# not the client's, so TERM, KILL and the state capture would miss it.
gpio_cdev_bounded() {
    gcb_secs=$1
    gcb_log=$2
    shift 2
    gcb_poll=${BOUNDED_TIMEOUT_POLL_INTERVAL:-}
    BOUNDED_TIMEOUT_POLL_INTERVAL=0.02
    BOUNDED_TIMEOUT_EXPIRED=0
    GPIO_CDEV_PID=""
    run_with_bounded_timeout_capture "$gcb_secs" "$gcb_log.process" \
        python3 "$TOOLS/gpio_cdev.py" "$@" </dev/null >"$gcb_log" 2>&1
    gcb_rc=$?
    BOUNDED_TIMEOUT_POLL_INTERVAL=$gcb_poll
    if [ "$BOUNDED_TIMEOUT_EXPIRED" -ne 1 ]; then
        if [ "$gcb_rc" -eq 125 ] && [ ! -s "$gcb_log" ]; then
            printf 'gpio_cdev: %s was not started, the deadline %s is invalid or bounded command pid %s is still running\n' \
                "$1" "$gcb_secs" "${BOUNDED_TIMEOUT_PID:--}" >>"$gcb_log"
        fi
        return "$gcb_rc"
    fi
    if [ -n "${BOUNDED_TIMEOUT_PID:-}" ]; then
        GPIO_CDEV_PID=$BOUNDED_TIMEOUT_PID
        BOUNDED_TIMEOUT_PID=""
        printf 'gpio_cdev: %s did not finish within %s s and survived SIGKILL (pid %s), it is blocked in the kernel, process state in %s\n' \
            "$1" "$gcb_secs" "$GPIO_CDEV_PID" "$gcb_log.process" >>"$gcb_log"
    else
        printf 'gpio_cdev: %s did not finish within %s s and was stopped, process state in %s\n' \
            "$1" "$gcb_secs" "$gcb_log.process" >>"$gcb_log"
    fi
    bounded_timeout_log_wait_state "gpio_cdev $1" "$gcb_log.process"
    return "$gcb_rc"
}

# gpio_debugfs_pin_states <chip> [debugfs-gpio-file]
# Print "<offset> <in|out> <0|1> <gpio|other> <pull> <msm|spmi>" for each
# line of a chip
# described by its pin-controller section of the gpiolib debugfs file, or of
# a saved copy of it:
# - pinctrl-msm " gpioN : in high func0 2mA pull up [remote-owned]": offset
#   N; gpio for func0 on a pin that is not remote-owned; pull pull-up,
#   pull-down, disabled or keeper.
# - pinctrl-spmi-gpio " gpioN : in high normal vin-0 pull-up 30uA ...":
#   offset N-1, because PMIC GPIO numbers start at 1; gpio for the normal
#   function; pull pull-up for the 30 uA pull that a bias request selects,
#   pull-up-other for the other pull-up currents, pull-down or disabled.
#   Disabled pads ("---") and analog-pass pads are left out.
# Returns 1 when the file is unreadable or the chip has no such line.
gpio_debugfs_pin_states() {
    gdps_files="/sys/kernel/debug/gpio /debug/gpio"
    [ -n "${2:-}" ] && gdps_files=$2
    for gdps_file in $gdps_files; do
        [ -r "$gdps_file" ] || continue
        awk -v c="$1:" '
            $1 ~ /^gpiochip[0-9]+:$/ {
                inchip = ($1 == c)
                next
            }
            inchip && $1 ~ /^gpio[0-9]+:?$/ {
                off = $1
                sub(/^gpio/, "", off)
                sub(/:$/, "", off)
                i = ($2 == ":") ? 3 : 2
                if (($i != "in" && $i != "out") || ($(i + 1) != "high" && $(i + 1) != "low")) {
                    next
                }
                lvl = ($(i + 1) == "high") ? 1 : 0
                rest = ""
                for (j = i + 3; j <= NF; j++) {
                    rest = rest " " $j
                }
                if ($(i + 3) ~ /^[0-9]+mA$/) {
                    fn = ($(i + 2) == "func0" && $NF != "remote-owned") ? "gpio" : "other"
                    if (rest ~ / pull up/) pull = "pull-up"
                    else if (rest ~ / pull down/) pull = "pull-down"
                    else if (rest ~ / no pull/) pull = "disabled"
                    else if (rest ~ / keeper/) pull = "keeper"
                    else next
                    fmt = "msm"
                } else if ($(i + 3) ~ /^vin-[0-9]+$/) {
                    off = off - 1
                    fn = ($(i + 2) == "normal") ? "gpio" : "other"
                    if (rest ~ / pull-up 30uA /) pull = "pull-up"
                    else if (rest ~ / pull-up /) pull = "pull-up-other"
                    else if (rest ~ / pull-down /) pull = "pull-down"
                    else if (rest ~ / no pull /) pull = "disabled"
                    else next
                    fmt = "spmi"
                } else {
                    next
                }
                print off, $i, lvl, fn, pull, fmt
                found = 1
            }
            END {
                exit !found
            }' "$gdps_file" 2>/dev/null
        return $?
    done
    return 1
}

# gpio_pinmux_claimed <chip>
# Print "<offset> pinmux_<owner>" for every pin of the pin controller that
# registered <chip> whose mux a device claimed through a pinctrl state, from
# the pinctrl core debugfs file pinctrl/<device>[-<name>]/pinmux-pins
# (pinmux_pins_show):
# - strict controllers (pinctrl-msm): "pin N (GPIO_N): device <owner> ...",
#   "pin N (GPIO_N): GPIO <owner>" or "pin N (GPIO_N): UNCLAIMED";
# - other controllers (pinctrl-spmi-gpio): "pin N (gpioK): <owner> <gpio>",
#   an unclaimed mux reading "(MUX UNCLAIMED)".
# The offset is the pin number N: pinctrl-msm maps its pins 1:1 to its lines
# (gpio-ranges = <&tlmm 0 0 ngpios>) and pinctrl-spmi-gpio adds the range
# 0..npins-1 to its own chip, whose pins are named from gpio1. A pin claimed
# by the controller itself is a pinctrl hog of its own default state, also a
# board configuration. Pins requested only as GPIOs ("GPIO <owner>") are
# reported used by line info instead. Returns 1 when the file is unreadable.
gpio_pinmux_claimed() {
    gpc_dev=$(gpio_chip_driver "$1") || return 1
    gpc_dev=${gpc_dev%% *}
    for gpc_root in /sys/kernel/debug /debug; do
        for gpc_file in "$gpc_root/pinctrl/$gpc_dev/pinmux-pins" "$gpc_root/pinctrl/$gpc_dev"-*/pinmux-pins; do
            [ -r "$gpc_file" ] || continue
            awk '
                $1 == "pin" && $2 ~ /^[0-9]+$/ && $3 ~ /^\(.*\):$/ {
                    if ($4 == "UNCLAIMED" || $4 == "GPIO" || $4 == "(MUX") {
                        next
                    }
                    owner = ($4 == "device") ? $5 : $4
                    print $2, "pinmux_" owner
                }' "$gpc_file" 2>/dev/null
            return 0
        done
    done
    return 1
}

# gpio_chip_board_refs <chip> <dt-node> <first> <output-file>
# Write "<offset> <reason>" to <output-file> for every line of <chip> that
# the board uses even when no driver requests it: gpio_cdev dtrefs (pin
# configuration states, gpio-hog, gpio-line-names, gpio, gpios, *-gpio,
# *-gpios and interrupt references of enabled nodes) and gpio_pinmux_claimed
# (pins a device claimed at run time). Returns 1 and sets GPIO_REASON when
# the DT references cannot be read, so that the caller excludes the chip
# rather than trusting an empty list. Call it directly, not in a command
# substitution, so that GPIO_REASON reaches the caller.
gpio_chip_board_refs() {
    if ! gpio_cdev dtrefs "$2" --first "$3" >"$4" 2>"$4.err"; then
        GPIO_REASON="gpio_cdev dtrefs $2 failed: $(tail -n 1 "$4.err" 2>/dev/null)"
        rm -f "$4.err"
        return 1
    fi
    rm -f "$4.err"
    gpio_pinmux_claimed "$1" >>"$4" || true
    return 0
}

# gpio_line_board_use <chip> <offset> <output-file>
# Write the board uses of one line to <output-file>, one "<reason>" per line
# as gpio_chip_board_refs gives them, for example
# "pin_state_pcie1-wake-n-state" or "reset-gpios_of_/soc@0/pcie@1c08000".
# A chip without a DT node is checked through gpio_pinmux_claimed only.
# Returns 0 when the board uses the line, 1 when nothing names it and 2 with
# GPIO_REASON set when its board use cannot be determined. Call it directly,
# not in a command substitution, so that GPIO_REASON reaches the caller.
gpio_line_board_use() {
    glbu_node=$(gpio_chip_list | awk -F '|' -v c="$1" '$1 == c { print $2; exit }')
    glbu_first=0
    gpio_debugfs_pin_states "$1" | awk '$6 == "spmi" { f = 1 } END { exit !f }' && glbu_first=1
    : >"$3"
    if [ -n "$glbu_node" ] && [ "$glbu_node" != - ]; then
        gpio_chip_board_refs "$1" "$glbu_node" "$glbu_first" "$3.refs" || {
            rm -f "$3.refs"
            return 2
        }
    else
        gpio_pinmux_claimed "$1" >"$3.refs" || true
    fi
    awk -v o="$2" '$1 == o { print $2 }' "$3.refs" >"$3"
    rm -f "$3.refs"
    [ -s "$3" ]
}

# gpio_find_safe_lines <max-per-chip> <chip-list-file> <log-file>
# Print "<chip> <offset> <level> <bias>" for up to <max-per-chip> lines of
# every chip in a gpio_chip_list file that a test can request, reconfigure
# and drive at their resting level without changing what is on the pin:
# - the chip's DT node is an interrupt-controller, such as the SoC TLMM or
#   a PMIC GPIO block, so its input requests leave the pull alone (pin
#   controllers without interrupts, such as LPASS LPI, rewrite it);
# - gpio_debugfs_pin_states shows the line as an input muxed to the GPIO
#   function, resting at the level of its pull-up or pull-down, so nothing
#   external drives it;
# - line info reports it unused;
# - gpio_chip_board_refs does not list it: the board DT neither names it in
#   a pin configuration state of the chip, hogs it, names it in
#   gpio-line-names nor references it from an enabled node (gpio, gpios,
#   *-gpio, *-gpios, interrupts), and no device claimed its pin mux, because
#   such a line is connected even when no driver requests it, such as a
#   PCIe WAKE# input;
# - it accepts an edge-detection request, so no driver has requested its
#   interrupt. gpiolib refuses an output request on such a line with EIO.
# <bias> is the bias that holds the level (pull-up or pull-down), or - for
# PMIC pull-up currents that a bias request would change. Every chip, its
# selection and the reason it has none are appended to <log-file>. Returns 1
# when no chip has a line.
gpio_find_safe_lines() {
    gfsl_found=1
    while IFS='|' read -r gfsl_chip gfsl_node; do
        if [ ! -c "/dev/$gfsl_chip" ]; then
            printf '%s: excluded, no /dev/%s character device\n' "$gfsl_chip" "$gfsl_chip" >>"$3"
            continue
        fi
        if [ ! -e "$gfsl_node/interrupt-controller" ]; then
            printf '%s: excluded, DT node %s is not an interrupt-controller\n' "$gfsl_chip" "$gfsl_node" >>"$3"
            continue
        fi
        gfsl_states=$(gpio_debugfs_pin_states "$gfsl_chip") || {
            printf '%s: excluded, its pin state is not in a pinctrl-msm or pinctrl-spmi-gpio debugfs format\n' "$gfsl_chip" >>"$3"
            continue
        }
        gfsl_free=$(gpio_chip_line_infos "$gfsl_chip" | awk '$2 == "used=0" { printf "%s ", $1 }')
        gfsl_first=0
        printf '%s\n' "$gfsl_states" | awk '$6 == "spmi" { f = 1 } END { exit !f }' && gfsl_first=1
        if ! gpio_chip_board_refs "$gfsl_chip" "$gfsl_node" "$gfsl_first" "$3.refs"; then
            rm -f "$3.refs"
            printf '%s: excluded, the lines the board uses cannot be determined: %s\n' "$gfsl_chip" "$GPIO_REASON" >>"$3"
            continue
        fi
        gfsl_dt=$(cat "$3.refs")
        rm -f "$3.refs"
        gfsl_conn=$(printf '%s\n' "$gfsl_dt" | awk 'NF { printf "%s ", $1 }')
        gfsl_cand=$(printf '%s\n' "$gfsl_states" | awk -v free=" $gfsl_free" -v conn=" $gfsl_conn" '
            $2 == "in" && $4 == "gpio" && index(free, " " $1 " ") && !index(conn, " " $1 " ") {
                if (($5 == "pull-up" || $5 == "pull-up-other") && $3 == 1) print $1
                else if ($5 == "pull-down" && $3 == 0) print $1
            }' | tr '\n' ' ')
        if [ -n "$gfsl_dt" ]; then
            gfsl_uniq=$(printf '%s\n' "$gfsl_dt" | awk 'NF && !seen[$1]++')
            printf '%s: %s lines configured, referenced, hogged, named or claimed by the board are left out: %s\n' "$gfsl_chip" \
                "$(printf '%s\n' "$gfsl_uniq" | grep -c .)" "$(printf '%s\n' "$gfsl_uniq" | head -n 8 | tr '\n' ' ')" >>"$3"
            # Idle-looking inputs that only the board references exclude,
            # such as a pulled-up WAKE# input, with the reference.
            gfsl_idle=$(printf '%s\n' "$gfsl_states" | awk -v free=" $gfsl_free" '
                $2 == "in" && $4 == "gpio" && index(free, " " $1 " ") &&
                ((($5 == "pull-up" || $5 == "pull-up-other") && $3 == 1) || ($5 == "pull-down" && $3 == 0)) {
                    printf "%s ", $1
                }')
            gfsl_idle=$(printf '%s\n' "$gfsl_uniq" | awk -v idle=" $gfsl_idle" 'index(idle, " " $1 " ") { printf "%s ", $0 }')
            [ -n "$gfsl_idle" ] &&
                printf '%s: unused inputs resting at their pull that the board uses are left out: %s\n' "$gfsl_chip" "$gfsl_idle" >>"$3"
        fi
        if [ -z "$gfsl_cand" ]; then
            printf '%s: excluded, no unused GPIO-function input that the board leaves unconnected rests at its pull level\n' "$gfsl_chip" >>"$3"
            continue
        fi
        # shellcheck disable=SC2086 # Offsets are single words.
        gfsl_probe=$(gpio_cdev edgeprobe "$gfsl_chip" $gfsl_cand --max "$1" 2>&1)
        gfsl_ok=$(printf '%s\n' "$gfsl_probe" | awk '$2 == "ok" { printf "%s ", $1 }')
        gfsl_refused=$(printf '%s\n' "$gfsl_probe" | awk '$2 != "ok" && $1 ~ /^[0-9]+$/ { printf "%s:%s ", $1, $2 }')
        if [ -z "$gfsl_ok" ]; then
            printf '%s: excluded, every candidate refused edge detection (%s)\n' "$gfsl_chip" "${gfsl_refused:-$gfsl_probe}" >>"$3"
            continue
        fi
        printf '%s: selected %s%s\n' "$gfsl_chip" "$gfsl_ok" "${gfsl_refused:+(edge request refused: $gfsl_refused)}" >>"$3"
        printf '%s\n' "$gfsl_states" | awk -v chip="$gfsl_chip" -v ok=" $gfsl_ok" '
            index(ok, " " $1 " ") {
                bias = ($5 == "pull-up" || $5 == "pull-down") ? $5 : "-"
                print chip, $1, $3, bias
            }'
        gfsl_found=0
    done <"$2"
    return "$gfsl_found"
}

# gpio_chip_driver <chip>
# Print "<device> <driver>" of the device that registered a gpiochip.
# Returns 1 when the chip is gone or its device has no bound driver.
gpio_chip_driver() {
    gcd_dev=$(readlink -f "/sys/bus/gpio/devices/$1" 2>/dev/null) || return 1
    [ -d "$gcd_dev" ] || return 1
    gcd_dev=${gcd_dev%/*}
    [ -e "$gcd_dev/driver" ] || return 1
    gcd_drv=$(readlink -f "$gcd_dev/driver" 2>/dev/null) || return 1
    printf '%s %s\n' "${gcd_dev##*/}" "${gcd_drv##*/}"
}

# gpio_workers_overlap [--min-percent P] <log-file>...
# Print "<latest start ns> <earliest end ns> <shortest run us> <overlap us>"
# from the "start N" and "end N" lines of concurrent gpio_cdev workers, the
# overlap being the time all of them ran at once and the shortest run that
# of the quickest worker. Returns 1 when a log has no start or end, or the
# workers did not all run at the same time, and 2 when they overlapped for
# less than P percent of the shortest run, so that one worker finished
# before the others got going.
gpio_workers_overlap() {
    gwo_min=0
    if [ "${1:-}" = --min-percent ]; then
        gwo_min=$2
        shift 2
    fi
    awk -v minpct="$gwo_min" '
        FNR == 1 {
            files++
        }
        $1 == "start" && $2 ~ /^[0-9]+$/ {
            starts++
            s[FILENAME] = $2
            if (!seen_s || $2 > max_s) max_s = $2
            seen_s = 1
        }
        $1 == "end" && $2 ~ /^[0-9]+$/ {
            ends++
            e[FILENAME] = $2
            if (!seen_e || $2 < min_e) min_e = $2
            seen_e = 1
        }
        END {
            if (!files || starts != files || ends != files) {
                exit 1
            }
            shortest = -1
            for (f in s) {
                if ((f in e) && (shortest < 0 || e[f] - s[f] < shortest)) shortest = e[f] - s[f]
            }
            ov = min_e - max_s
            printf "%.0f %.0f %.1f %.1f\n", max_s, min_e, shortest / 1000, ov / 1000
            if (!(min_e > max_s)) {
                exit 1
            }
            exit (minpct > 0 && ov * 100 < minpct * shortest) ? 2 : 0
        }' "$@"
}

# gpio_irq_count <label>
# Print the number of /proc/interrupts entries whose action name is <label>,
# such as the consumer of character-device edge requests.
gpio_irq_count() {
    awk -v l="$1" '$NF == l { n++ } END { print n + 0 }' /proc/interrupts 2>/dev/null || printf '0\n'
}

# gpio_scan_kernel_faults <kernel-log> <output-file>
# Write the gpiolib, pin-controller, PMIC GPIO and interrupt messages of a
# kernel log window to <output-file>, matched on their message prefixes,
# followed by the fault reports (BUG, Oops, WARNING) that
# kernel_log_filter_faults attributes to GPIO code through their header or
# stack, and by the hang reports of the hung-task detector ("INFO: task ...
# blocked for more than N seconds"), the lockup watchdogs ("soft lockup",
# "hard LOCKUP") and RCU ("detected stalls") whose header or stack names GPIO
# code, such as a line release blocked in free_irq. Each hang report is
# written as its header and the first GPIO frame. Faults of unrelated
# drivers in the same window do not match. Returns 0 when such lines were
# found.
gpio_scan_kernel_faults() {
    gsk_re='gpio|pinctrl|msm_gpio|pmic_gpio|linereq|lineevent|edge_irq'
    {
        grep -E 'gpio-[0-9]+ \(|gpiochip[0-9]+:|gpiolib|pinctrl|msm_gpio|spmi-gpio|spmi spmi-[0-9]+:|genirq:|irq [0-9]+: nobody cared' "$1" 2>/dev/null |
            grep -v 'Modules linked in'
        kernel_log_filter_faults "$1" "$gsk_re" 2>/dev/null
        awk -v re="$gsk_re" '
            function flush() {
                if (hdr != "" && hit != "") {
                    print hdr
                    if (hit != hdr) print hit
                }
                hdr = ""
                hit = ""
                n = 0
                trace = 0
            }
            /INFO: task .* blocked for more than|soft lockup|hard LOCKUP|rcu: .*detected stall|rcu_[a-z]+ detected stall/ {
                flush()
                hdr = $0
                if (tolower($0) ~ re) hit = $0
                next
            }
            # Another fault report, or the end of the first call trace,
            # closes the hang report.
            /(BUG:|WARNING:|Oops|Unable to handle|Kernel panic)/ {
                flush()
                next
            }
            hdr != "" {
                if (++n > 256) {
                    flush()
                    next
                }
                if ($0 ~ /Call [Tt]race:/) {
                    trace = 1
                } else if ($0 ~ /\+0x/) {
                    if (hit == "" && tolower($0) ~ re) hit = $0
                } else if (trace && $0 !~ /<\/?TASK>/) {
                    flush()
                }
            }
            END {
                flush()
            }' "$1" 2>/dev/null
    } >"$2"
    [ -s "$2" ]
}

# gpio_log_hang_kernel_faults <kernel-log-mark> <output-dir> <label>
# After a client call that blocked in the kernel, save the kernel log since
# <kernel-log-mark> as <output-dir>/kernel-during-test.log, scan it with
# gpio_scan_kernel_faults into <output-dir>/kernel-faults.log and log the
# first two matches as "Kernel log during the <label>: ...". It reads only
# the kernel log, because line requests, line info and releases could block
# the same way. Returns 0 when it logged matches.
gpio_log_hang_kernel_faults() {
    if kernel_log_since "$1" "$2/kernel-during-test.log" &&
       gpio_scan_kernel_faults "$2/kernel-during-test.log" "$2/kernel-faults.log"; then
        log_fail "Kernel log during the $3: $(head -n 2 "$2/kernel-faults.log" | tr '\n' ' ')"
        return 0
    fi
    return 1
}

# gpio_cdev_wait_ready <timeout-seconds> <log-file>...
# Wait until every gpio_cdev worker started with --go has logged "ready",
# that is holds its request or is about to make it. Returns 1 when a worker
# logged a client error or the timeout passed first.
gpio_cdev_wait_ready() {
    gcwr_deadline=$(($(get_monotonic_seconds) + $1))
    shift
    while :; do
        gcwr_pending=0
        for gcwr_log in "$@"; do
            grep -q '^gpio_cdev: ' "$gcwr_log" 2>/dev/null && return 1
            grep -q '^ready$' "$gcwr_log" 2>/dev/null || gcwr_pending=1
        done
        [ "$gcwr_pending" -eq 0 ] && return 0
        [ "$(get_monotonic_seconds)" -ge "$gcwr_deadline" ] && return 1
        sleep 0.1 2>/dev/null || sleep 1
    done
}

# gpio_safe_lines_from_list <chip:offset[,chip:offset...]> <log-file> [allow-board-lines]
# Print "<chip> <offset> <level> <bias>" for user-selected lines, after the
# same pin-state, line-info, board-use (gpio_line_board_use) and
# edge-request checks as gpio_find_safe_lines, except the
# interrupt-controller check. A line that the board uses, or whose board use
# cannot be determined, is refused unless [allow-board-lines] is 1, in which
# case the selection log notes the use. Returns 1 and sets GPIO_REASON for
# the first line that fails a check, 2 for the first line refused because of
# its board use.
gpio_safe_lines_from_list() {
    for gsll_spec in $(printf '%s\n' "$1" | tr ',' ' '); do
        gsll_chip=${gsll_spec%%:*}
        gsll_off=${gsll_spec#*:}
        case "$gsll_chip:$gsll_off" in
            gpiochip[0-9]*:[0-9]*) ;;
            *)
                GPIO_REASON="Line '$gsll_spec' is not gpiochipN:OFFSET"
                return 1
                ;;
        esac
        case "$gsll_off" in
            *[!0-9]*)
                GPIO_REASON="Line '$gsll_spec' is not gpiochipN:OFFSET"
                return 1
                ;;
        esac
        gsll_state=$(gpio_debugfs_pin_states "$gsll_chip" | awk -v o="$gsll_off" '$1 == o') || gsll_state=""
        case "$(printf '%s\n' "$gsll_state" | awk '{ print $2, $3, $4, $5 }')" in
            "in 1 gpio pull-up"|"in 1 gpio pull-up-other"|"in 0 gpio pull-down") ;;
            *)
                GPIO_REASON="Line $gsll_spec is not a GPIO-function input resting at its pull level in pin-controller debugfs (${gsll_state:-no pinctrl-msm or pinctrl-spmi-gpio state})"
                return 1
                ;;
        esac
        gpio_line_board_use "$gsll_chip" "$gsll_off" "$2.use"
        gsll_rc=$?
        gsll_use=$(tr '\n' ' ' <"$2.use" 2>/dev/null)
        rm -f "$2.use"
        case $gsll_rc in
            0)
                if [ "${3:-0}" != 1 ]; then
                    GPIO_REASON="Line $gsll_spec is used by the board (${gsll_use% }), select a line that no DT node, pin state, gpio-hog, line name or device claims"
                    return 2
                fi
                printf '%s: %s is used by the board (%s), selected anyway as allowed\n' "$gsll_chip" "$gsll_off" "${gsll_use% }" >>"$2"
                ;;
            2)
                if [ "${3:-0}" != 1 ]; then
                    GPIO_REASON="Line $gsll_spec: the lines the board uses on $gsll_chip cannot be determined, $GPIO_REASON"
                    return 2
                fi
                printf '%s: the board use of %s cannot be determined (%s), selected anyway as allowed\n' "$gsll_chip" "$gsll_off" "$GPIO_REASON" >>"$2"
                ;;
        esac
        gsll_info=$(gpio_line_info "$gsll_chip" "$gsll_off" 2>/dev/null || true)
        case "$gsll_info" in
            *used=0*) ;;
            *)
                GPIO_REASON="Line $gsll_spec is in use or not listed: ${gsll_info:-no line info}"
                return 1
                ;;
        esac
        gsll_probe=$(gpio_cdev edgeprobe "$gsll_chip" "$gsll_off" 2>&1)
        if [ "$gsll_probe" != "$gsll_off ok" ]; then
            GPIO_REASON="Line $gsll_spec refused edge detection ($gsll_probe), a driver may own its interrupt"
            return 1
        fi
        printf '%s: selected %s (user selection)\n' "$gsll_chip" "$gsll_off" >>"$2"
        printf '%s\n' "$gsll_state" | awk -v chip="$gsll_chip" '{
            bias = ($5 == "pull-up" || $5 == "pull-down") ? $5 : "-"
            print chip, $1, $3, bias
        }'
    done
}

# gpio_lines_interleave <line-file>
# Print the "<chip> <offset> ..." lines of a gpio_find_safe_lines file in
# round-robin chip order, so that the first N lines span as many chips as
# possible.
gpio_lines_interleave() {
    awk '
        {
            if (!($1 in n)) {
                order[++chips] = $1
            }
            line[$1, ++n[$1]] = $0
            if (n[$1] > max) max = n[$1]
        }
        END {
            for (i = 1; i <= max; i++) {
                for (c = 1; c <= chips; c++) {
                    if (i <= n[order[c]]) print line[order[c], i]
                }
            }
        }' "$1"
}

# gpio_lines_pin_states <line-file> [debugfs-gpio-file]
# Print "<chip> <offset> <in|out> <func> <pull>" for every line of a
# gpio_find_safe_lines file from pin-controller debugfs or a saved copy of
# it, without the input level, which follows the board. Lines without a
# state print "<chip> <offset> unreadable".
gpio_lines_pin_states() {
    while read -r glps_chip glps_off _glps_rest; do
        glps_state=$(gpio_debugfs_pin_states "$glps_chip" "${2:-}" | awk -v o="$glps_off" '$1 == o { print $2, $4, $5; exit }')
        printf '%s %s %s\n' "$glps_chip" "$glps_off" "${glps_state:-unreadable}"
    done <"$1"
}

# gpio_debugfs_snapshot <file>
# Save the gpiolib debugfs file once, so that several lines are compared
# from one read. Returns 1 when debugfs is unreadable.
gpio_debugfs_snapshot() {
    for gds_file in /sys/kernel/debug/gpio /debug/gpio; do
        [ -r "$gds_file" ] || continue
        cat "$gds_file" >"$1" 2>/dev/null
        return $?
    done
    return 1
}

# gpio_kpi_rows <log-file> <chip> <driver> <line>
# Print one tab-separated row "<chip> <driver> <line> <operation> <samples>
# <median_us> <min_us> <max_us>" per "kpi" line of gpio_cdev kpi or watch
# output.
gpio_kpi_rows() {
    awk -v chip="$2" -v drv="$3" -v line="$4" '
        $1 == "kpi" {
            for (k in v) delete v[k]
            for (i = 3; i <= NF; i++) {
                split($i, kv, "=")
                v[kv[1]] = kv[2]
            }
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", chip, drv, line, $2, v["samples"], v["median_us"], v["min_us"], v["max_us"]
        }' "$1"
}

# gpio_kpi_check <kpi-tsv> <chip> <line> <operation>:<max-us>...
# Judge the medians of one line in a gpio_kpi_rows table and print one line
# per violation:
# - a ceiling: the median of <operation> is above <max-us>. An empty
#   <max-us> or an operation that was not measured is not judged;
# - the floor: the median of request, reconfigure or output_request is
#   below that line's ioctl_floor median. These ioctls allocate or
#   reconfigure the request in the pin controller, well above the
#   GPIO_GET_CHIPINFO_IOCTL round trip (at least 2 us on Qualcomm boards),
#   so a lower value means the sample did not time the operation. Value get
#   and set stay within 1 us of the floor on fast TLMM controllers and are
#   not judged against it.
# Returns 1 when a violation was printed.
gpio_kpi_check() {
    gkc_tsv=$1
    gkc_chip=$2
    gkc_line=$3
    shift 3
    awk -F '\t' -v c="$gkc_chip" -v l="$gkc_line" -v specs="$*" '
        $1 == c && $3 == l && $6 ~ /^[0-9.]+$/ {
            med[$4] = $6
        }
        END {
            bad = 0
            n = split(specs, sp, " ")
            for (i = 1; i <= n; i++) {
                op = sp[i]
                lim = op
                sub(/:.*/, "", op)
                sub(/^[^:]*:/, "", lim)
                if (lim == "" || !(op in med)) continue
                if (med[op] + 0 > lim + 0) {
                    printf "%s median %s us exceeds the ceiling of %s us\n", op, med[op], lim
                    bad = 1
                }
            }
            if ("ioctl_floor" in med) {
                split("request reconfigure output_request", fl, " ")
                for (i = 1; i <= 3; i++) {
                    if ((fl[i] in med) && med[fl[i]] + 0 < med["ioctl_floor"] + 0) {
                        printf "%s median %s us is below the ioctl floor of %s us, the sample did not time the operation\n", fl[i], med[fl[i]], med["ioctl_floor"]
                        bad = 1
                    }
                }
            }
            exit bad
        }' "$gkc_tsv"
}
