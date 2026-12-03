#!/usr/bin/env bash
# by Paul Colby (http://colby.id.au), no rights reserved ;)
# Modified to have no integer rounding by Green Coding Solutions, no rights reserved :)

# Sets TOTAL and IDLE from the aggregated cpu line in /proc/stat
function read_cpu_stat() {
    CPU=($(sed -n 's/^cpu\s//p' /proc/stat))
    IDLE=${CPU[3]} # Just the idle CPU time.
    TOTAL=0
    for VALUE in "${CPU[@]:0:8}"; do
        TOTAL=$((TOTAL+VALUE))
    done
}

# Take a baseline before the first interval. Otherwise the first line would be
# the average CPU utilization since boot and not the one of the last second
read_cpu_stat
PREV_TOTAL="$TOTAL"
PREV_IDLE="$IDLE"
TIME_BEFORE=$(date +%s%N)

while true; do
    sleep 1

    read_cpu_stat
    TIME_AFTER=$(date +%s%N)
    DIFF_IDLE=$((IDLE-PREV_IDLE))
    DIFF_TOTAL=$((TOTAL-PREV_TOTAL))
    DIFF_USAGE=$(echo "${DIFF_TOTAL} ${DIFF_IDLE} ${DIFF_TOTAL}" | awk '{printf "%.2f", ($3 > 0 ? (( 1000 * ($1 - $2) / $3) / 10) : 0) }')
    # The iowait counter in /proc/stat can decrease (see the kernel proc docs), which makes the value negative.
    # Negative values have no entry in the power data and would fail the measurement
    if [[ "$DIFF_USAGE" == -* ]]; then
        DIFF_USAGE='0.00'
    fi
    echo $(echo "${TIME_AFTER} ${TIME_BEFORE}" | awk '{printf "%.9f", ($1 - $2) / 1000000000 }') "$DIFF_USAGE"

    # Remember the total and idle CPU times and the time for the next check.
    # The intervals are contiguous, so the duration matches the window the utilization was computed for
    PREV_TOTAL="$TOTAL"
    PREV_IDLE="$IDLE"
    TIME_BEFORE="$TIME_AFTER"

done
