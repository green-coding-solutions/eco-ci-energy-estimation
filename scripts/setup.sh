#!/usr/bin/env bash
set -euo pipefail

# Import vars funtions.
# Other than in the other files we do NOT read the vars, bc we do not read them in this file
# Rather we must initialize them
source "$(dirname "$0")/vars.sh"

# PID of the running CPU utilization sampler. It is stopped by this PID and not by its path (pkill -f),
# which would also hit every other process whose command line contains the path
SAMPLER_PID_FILE='/tmp/eco-ci/cpu-util-sampler.pid'
# PID of the sampler if it was started by this process (see end_measurement)
SAMPLER_PID_STARTED_HERE=''

# takes argument machine_power_data = $1
function start_measurement {
    # stop a sampler that might still be running from a previous run before its PID file is deleted.
    # Done first, so that it is also stopped if the checks below fail
    end_measurement

    # Checked before the sampler is started, so that an invalid value does not leave it running
    if [[ "${14}" != 'constant' && "${14}" != 'location-based' ]]; then
        echo "Eco CI CO2 Calculation Method can only be constant or location based. You provided: ${14}" >&2
        exit 1
    fi

    # The grid intensity constant ends up unquoted in the JSON payload and in awk calculations.
    # A non-numeric value breaks the payload and silently results in 0 CO2. Checked before anything is started
    local number_regex='^[0-9]+([.][0-9]+)?$'
    if [[ "${14}" == 'constant' && ! "${15}" =~ $number_regex ]]; then
        echo "Eco CI CO2 grid intensity constant must be a number (e.g. 472 or 334.5). You provided: '${15}'" >&2
        exit 1
    fi

    if [[ -d /tmp/eco-ci ]]; then
      rm -rf /tmp/eco-ci
    fi
    mkdir -p "/tmp/eco-ci"

    initialize_vars

    # check if date returns a timestamp accurate to microseconds (16 digits)
    # if not probably coreutils are missing (that's the case with alpine)
    local microseconds=$(date "+%s%6N")
    if (( ${#microseconds} < 16 )); then
      echo "ERROR: Date has returned a timestamp that is not accurate to microseconds! You may need to install coreutils." >&2
      exit 1
    fi

    # start global timer
    date "+%s%6N" > /tmp/eco-ci/timer-total.txt
    cat /tmp/eco-ci/timer-total.txt
    lap_measurement

    # call init_variables
    add_var 'ECO_CI_MACHINE_POWER_DATA' "$1"
    cpu_vars "$1"

    add_var 'ECO_CI_RUN_ID' "$2"
    add_var 'ECO_CI_BRANCH' "$3"
    add_var 'ECO_CI_REPOSITORY' "$4"
    add_var 'ECO_CI_WORKFLOW_ID' "$5"
    add_var 'ECO_CI_WORKFLOW_NAME' "$6"
    add_var 'ECO_CI_COMMIT_HASH' "$7"
    add_var 'ECO_CI_SOURCE' "$8"
    add_var 'ECO_CI_SEND_DATA' "$9"
    add_var 'ECO_CI_FILTER_TYPE' "${10}"
    add_var 'ECO_CI_FILTER_PROJECT' "${11}"
    add_var 'ECO_CI_FILTER_MACHINE' "${12}"
    add_var 'ECO_CI_FILTER_TAGS' "${13}"
    add_var 'ECO_CI_CO2_CALCULATION_METHOD' "${14}"
    add_var 'ECO_CI_CO2_GRID_INTENSITY_CONSTANT' "${15}"
    add_var 'ECO_CI_CO2_GRID_INTENSITY_API_TOKEN' "${16}"
    add_var 'ECO_CI_GMT_API_TOKEN' "${17}"
    add_var 'ECO_CI_JSON_OUTPUT' "${18}"
    # The measurement payload is in the /v4 format since v6.0.0. Old copies of eco-ci-gitlab.yml (v5.x) and
    # user configurations still pass the /v3 endpoint, which rejects that payload. So upgrade it.
    # Only for our hosted API. Self-hosted GMT instances might not have the /v4 endpoint.
    # This can be removed once v5 is deprecated and its tags are moved to the deprecated commit (see MAINTAINERS.md).
    local endpoint_add="${19}"
    if [[ "$endpoint_add" == 'https://api.green-coding.io/v3/ci/measurement/add' ]]; then
        endpoint_add='https://api.green-coding.io/v4/ci/measurement/add'
        echo "Warning: The API endpoint ${19} is outdated. Using ${endpoint_add} instead. Please update your configuration." >&2
    fi
    add_var 'ECO_CI_API_ENDPOINT_ADD' "$endpoint_add"
    add_var 'ECO_CI_API_ENDPOINT_BADGE_GET' "${20}"
    add_var 'ECO_CI_DASHBOARD_URL' "${21}"
    add_var 'ECO_CI_JOB_ID' "${22}"

    add_var 'ECO_CI_VERSION' 'v7.0.0'

    read_vars # reload set vars

    touch /tmp/eco-ci/cpu-util-step.txt
    touch /tmp/eco-ci/cpu-util-total.txt
    touch /tmp/eco-ci/energy-step.txt
    touch /tmp/eco-ci/energy-total.txt
    touch /tmp/eco-ci/timer-step.txt

    if [[ "${ECO_CI_CO2_CALCULATION_METHOD}" == 'location-based' ]]; then
        source "$(dirname "$0")/misc.sh"
        get_geoip # will set $ECO_CI_GEO_CITY, $ECO_CI_GEO_LAT, $ECO_CI_GEO_LONG and $ECO_CI_GEO_IP
        read_vars # reload set vars
        get_carbon_intensity # will set $ECO_CI_CO2I
    else # constant (validated at the beginning)
        echo "Using constant for CO2 grid intensity: ${ECO_CI_CO2_GRID_INTENSITY_CONSTANT}"
        add_var 'ECO_CI_CO2I' "$ECO_CI_CO2_GRID_INTENSITY_CONSTANT"
        add_var 'ECO_CI_GEO_CITY' "CONSTANT"
    fi

    # Get OS name and CPU arch from the runner
    local os_name=$(uname -s || echo "unknown")
    local cpu_arch=$(uname -m || echo "unknown")

    add_var 'ECO_CI_OS_NAME' "$os_name"
    add_var 'ECO_CI_CPU_ARCH' "$cpu_arch"

    ## Everything from the beginning of the function until here is the overhead of the initialization (get_geoip etc.)
    ## It must only end up in the totals and not in the first step

    # Capture current cpu util file and trim trailing empty lines from the file to not run into read/write race condition later
    sed '/^[[:space:]]*$/d' /tmp/eco-ci/cpu-util-step.txt > /tmp/eco-ci/cpu-util-temp.txt

    if [[ $(wc -l < /tmp/eco-ci/cpu-util-temp.txt) -gt 0 ]]; then
        source "$(dirname "$0")/make_measurement.sh"
        make_inference # will populate /tmp/eco-ci/energy-step.txt
        cat /tmp/eco-ci/cpu-util-temp.txt >> /tmp/eco-ci/cpu-util-total.txt
        sed '/^[[:space:]]*$/d' /tmp/eco-ci/energy-step.txt >> /tmp/eco-ci/energy-total.txt
    fi
    # The time not covered by data points is backfilled into the totals by the first get-measurement

    # Reset the step timer and the CPU sampler, so that the first step starts now
    lap_measurement
}

function lap_measurement {
    # start step timer
    date "+%s%6N" > /tmp/eco-ci/timer-step.txt

    # start writing cpu utilization with actual sleep durations
    end_measurement
    if [[ $(uname) == "Darwin" ]]; then
        bash "$(dirname "$0")/cpu-utilization-macos.sh" > /tmp/eco-ci/cpu-util-step.txt 2> /dev/null < /dev/null &
    else
        bash "$(dirname "$0")/cpu-utilization-linux.sh" > /tmp/eco-ci/cpu-util-step.txt 2> /dev/null < /dev/null &
    fi
    SAMPLER_PID_STARTED_HERE=$!
    echo "$SAMPLER_PID_STARTED_HERE" > "$SAMPLER_PID_FILE"
}

function kill_tree() {
    for parent_pid in "$@"; do
        local child_pids=$(pgrep -P $parent_pid)
        kill -SIGTERM $parent_pid 2>/dev/null || true;
        for child_pid in $child_pids; do
            kill_tree $child_pid
        done
    done
}


function end_measurement {
    if [[ ! -f "$SAMPLER_PID_FILE" ]]; then
        return 0
    fi
    local pid=$(cat "$SAMPLER_PID_FILE")
    rm -f "$SAMPLER_PID_FILE"
    if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
        return 0
    fi

    # Only kill the PID if it still belongs to a sampler. If the sampler died, the PID might have been reused.
    # A sampler started by this process needs no check: the PID of a child that was not reaped cannot be reused.
    # And the check would fail if the child has not called exec yet, as it still has the command line of setup.sh
    # (start_measurement calls lap_measurement twice in quick succession)
    if [[ "$pid" != "$SAMPLER_PID_STARTED_HERE" ]]; then
        local cmdline sampler
        if [[ $(uname) == "Darwin" ]]; then
            sampler='cpu-utilization-macos.sh'
            cmdline=$(ps -p "$pid" -o command= 2>/dev/null || true)
        else
            sampler='cpu-utilization-linux.sh'
            cmdline=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true) # no ps -p in busybox (Alpine)
        fi
        # The sampler is started as: bash <dir>/<sampler>. Check the interpreter and the script argument
        if [[ "${cmdline%% *}" != *bash || "${cmdline} " != *"/${sampler} "* ]]; then
            return 0
        fi
    fi

    if [[ $(uname) == "Darwin" ]]; then
        kill_tree "$pid"
    else
        # Since we call sleep in the linux script we cannot kill_tree it. It might happen that
        # sleep is a running child process which is killed and then a race condition between killing the sleep
        # and effectively continueing the script and killing the parent to abort execution happens
        kill -SIGTERM "$pid" 2>/dev/null || true
    fi
}

option="$1"

# start_measurement needs the option name + 22 arguments (see the forwarding below)
if [[ "$option" == 'start_measurement' && $# -lt 23 ]]; then
    echo "Error: Insufficient arguments provided. Expected 23 (including the option name) but got $#. Listing supplied arguments:" >&2
    arg_index=0
    for arg in "$@"; do
      arg_index=$((arg_index+1))
      # Argument 17 is the grid intensity API token and 18 the GMT API token. Do not print secrets
      if [[ $arg_index -eq 17 || $arg_index -eq 18 ]] && [[ -n "$arg" ]]; then
        arg='***'
      fi
      echo "Argument ${arg_index}: $arg" >&2
    done
    exit 1
fi

case $option in
  start_measurement)
    start_measurement "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" "${13}" "${14}" "${15}" "${16}" "${17}" "${18}" "${19}" "${20}" "${21}" "${22}" "${23}"
    ;;
  lap_measurement)
    lap_measurement
    ;;
  end_measurement)
    end_measurement
    ;;
esac

