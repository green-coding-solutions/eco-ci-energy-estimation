#!/usr/bin/env bash
# by Paul Colby (http://colby.id.au), no rights reserved ;)
# Modified to have no integer rounding by Green Coding Solutions, no rights reserved :)

# Reads the aggregated cpu line of /proc/stat into the array CPU
# Fields: user nice system idle iowait irq softirq steal guest guest_nice
function read_cpu_stat() {
    CPU=($(sed -n 's/^cpu\s//p' /proc/stat))
}

# Take a baseline before the first interval. Otherwise the first line would be
# the average CPU utilization since boot and not the one of the last second
read_cpu_stat
PREV_CPU=("${CPU[@]}")
TIME_BEFORE=$(date +%s%N)

while true; do
    sleep 1

    read_cpu_stat
    TIME_AFTER=$(date +%s%N)

    # Only the first 7 fields are used:
    # - idle and iowait are idle time. During iowait the CPU does nothing but wait for IO to complete (same as psutil and htop)
    # - user, nice, system, irq and softirq are busy time
    # - steal (time the hypervisor ran other VMs) is left out entirely. The VM was frozen in that time,
    #   so the utilization is calculated only for the time it actually ran
    # - guest and guest_nice are already included in user and nice
    # Counters can decrease (e.g. iowait, see the kernel proc docs). Negative deltas of single fields are set to 0
    # like top does, so the utilization always stays in 0-100, for which the power data has entries.
    # See https://github.com/thlorenz/procps/blob/faa41f864a599854ceafa4ea634b29a6924bbbe6/deps/procps/top/top.c#L5017
    # and https://github.com/giampaolo/psutil/issues/1210
    DIFF_BUSY=0
    DIFF_IDLE=0
    for i in 0 1 2 3 4 5 6; do
        DIFF=$((CPU[i]-PREV_CPU[i]))
        if (( DIFF < 0 )); then
            DIFF=0
        fi
        if (( i == 3 || i == 4 )); then
            DIFF_IDLE=$((DIFF_IDLE+DIFF))
        else
            DIFF_BUSY=$((DIFF_BUSY+DIFF))
        fi
    done

    DIFF_USAGE=$(echo "${DIFF_BUSY} ${DIFF_IDLE}" | awk '{printf "%.2f", (($1 + $2) > 0 ? (( 1000 * $1 / ($1 + $2)) / 10) : 0) }')
    echo $(echo "${TIME_AFTER} ${TIME_BEFORE}" | awk '{printf "%.9f", ($1 - $2) / 1000000000 }') "$DIFF_USAGE"

    # Remember the CPU times and the time for the next check.
    # The intervals are contiguous, so the duration matches the window the utilization was computed for
    PREV_CPU=("${CPU[@]}")
    TIME_BEFORE="$TIME_AFTER"

done
