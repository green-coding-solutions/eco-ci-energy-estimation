#!/usr/bin/env bash
set -euo pipefail

# Call the function to read and set the variables
source "$(dirname "$0")/vars.sh"
read_vars

# Removes trailing newlines and replaces inner newlines with spaces (e.g. values from multi-line YAML strings).
# Labels end up in table rows, metrics.txt lines and JSON, which all expect a single line
function single_line() {
    local value
    value="$(printf '%s' "$1")" # command substitution removes trailing newlines
    printf '%s' "${value//$'\n'/ }"
}

# Encodes a value as one JSON string. jq -R alone would encode every line as a separate string
function json_string() {
    single_line "$1" | jq -Rs .
}

# Writes a warning to the log and the step summary and appends it to the note of the lap (sent to the API)
function add_lap_warning() {
    echo "Warning - $1" >&2
    if [ -n "$GITHUB_STEP_SUMMARY" ]; then
        echo "⚠️ Warning - $1" >> $GITHUB_STEP_SUMMARY
    fi
    ECO_CI_STEP_NOTE="${ECO_CI_STEP_NOTE:+${ECO_CI_STEP_NOTE}. }$1"
}

function make_inference_single() {
    local utilization=$1
    local power_data_file_path="$(dirname "$0")/../machine-power-data/${ECO_CI_MACHINE_POWER_DATA}"

    if [[ -n "$BASH_VERSION" ]] && (( ${BASH_VERSION:0:1} >= 4 )); then
        source "${power_data_file_path}" # will set cloud_energy_hashmap
        echo ${cloud_energy_hashmap[$utilization]} # will be return
    else
        # stdout is the return value of this function. A message there ends up in the energy calculation
        echo 'Using legacy mode inference' >&2
        # The pattern contains a . and [ ] but this no problem as no other dot appears anywhere
        local power_value=$(awk -F "=" -v pattern="cloud_energy_hashmap\\\\[${utilization}\\\\]" ' $0 ~ pattern { print $2 }' "${power_data_file_path}")

        if [[ -z $power_value ]]; then
            echo "Could not match power value for utilization: '${utilization}'" >&2
            exit -1
        fi
        echo $power_value # will be return
    fi

}

function make_inference() {
    # First get values, in case any are unbound
    # this will set them to an empty string if they are missing entirely
    BASH_VERSION=${BASH_VERSION:-}
    GITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-}

    # clear energy file for step because we fill it later anew
    echo > /tmp/eco-ci/energy-step.txt

    local power_data_file_path="$(dirname "$0")/../machine-power-data/${ECO_CI_MACHINE_POWER_DATA}"
    local read_var_time
    local read_var_util

    # bash mode inference is slower in initi<al reading
    # but 100x faster in reading. The net gain is after ~ 5 measurements
    if [[ -n "$BASH_VERSION" ]] && (( ${BASH_VERSION:0:1} >= 4 )); then
        echo "Using bash mode inference"
        source "${power_data_file_path}" # will set cloud_energy_hashmap

        while read -r read_var_time read_var_util _; do # _ takes the steal and guest columns
            echo "${read_var_time} ${cloud_energy_hashmap[$read_var_util]}" | awk '{printf "%.9f\n", $1 * $2}' >> /tmp/eco-ci/energy-step.txt
        done < /tmp/eco-ci/cpu-util-temp.txt
    else
        echo 'Using legacy mode inference'
        local power_value
        while read -r read_var_time read_var_util _; do # _ takes the steal and guest columns
            # The pattern contains a . and [ ] but this no problem as no other dot appears anywhere

            power_value=$(awk -F "=" -v pattern="cloud_energy_hashmap\\\\[${read_var_util}\\\\]" ' $0 ~ pattern { print $2 }' "${power_data_file_path}")

            if [[ -z $power_value ]]; then
                echo "Could not match power value for utilization: '${read_var_util}'" >&2
                exit -1
            fi

            echo "${read_var_time} ${power_value}" | awk '{printf "%.9f\n", $1 * $2}' >> /tmp/eco-ci/energy-step.txt
        done < /tmp/eco-ci/cpu-util-temp.txt
    fi
}

function make_measurement() {
    local label
    label="$(single_line "$1")"

    # First get values, in case any are unbound
    # this will set them to an empty string if they are missing entirely
    ECO_CI_MODEL_NAME=${ECO_CI_MODEL_NAME:-}
    ECO_CI_MEASUREMENT_COUNT=${ECO_CI_MEASUREMENT_COUNT:-}
    ECO_CI_WORKFLOW_ID=${ECO_CI_WORKFLOW_ID:-}
    ECO_CI_STEP_NOTE=''
    GITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-}


    # capture time - Note that we need 64 bit here!
    local step_time_us=$(($(date "+%s%6N") - $(cat /tmp/eco-ci/timer-step.txt)))

    # Capture current cpu util file and trim trailing empty lines from the file to not run into read/write race condition later
    sed '/^[[:space:]]*$/d' /tmp/eco-ci/cpu-util-step.txt > /tmp/eco-ci/cpu-util-temp.txt

    # check wc -l of cpu-util is greater than 0
    local captured_datapoints=$(wc -l < /tmp/eco-ci/cpu-util-temp.txt)
    local current_step_captured_duration=$(awk '{sum+=$1} END {printf "%.9f", sum}' /tmp/eco-ci/cpu-util-temp.txt)

    # Steal and guest time of the data points of this lap (3rd and 4th column, only written by the Linux sampler).
    # Time weighted average and maximum of a single data point, in %
    local steal_avg steal_max guest_avg guest_max
    read steal_avg steal_max guest_avg guest_max <<< "$(awk 'NF >= 4 { t += $1; s += $1 * $3; g += $1 * $4; if ($3 > ms) ms = $3; if ($4 > mg) mg = $4 }
        END { printf "%.2f %.2f %.2f %.2f", (t > 0 ? s / t : 0), ms, (t > 0 ? g / t : 0), mg }' /tmp/eco-ci/cpu-util-temp.txt)"

    # calculate step times now. not earlier. to make all calculations after all capturing
    read step_time_s step_time_s_int step_time_difference <<<  $(echo "$step_time_us 1000000 $current_step_captured_duration" | awk '{printf "%.2f %d %.9f", $1 / $2, int($1 / $2), ($1 / $2) - $3}')

    # A lap without data points (usually because it was shorter than the sampling interval of 1 s, but also if the sampler
    # stalled) is not skipped, which would drop its label and count its time in the next lap. It is estimated with the
    # last known CPU utilization of the run instead, if that value is a valid number. Otherwise the lap is skipped as before.
    # A data point with a duration of 0 is added, so that the backfill below fills the whole lap with this utilization
    if [[ $captured_datapoints -eq 0 && -s /tmp/eco-ci/cpu-util-total.txt ]]; then
        local last_known_utilization=''
        local utilization_regex='^[0-9]+([.][0-9]+)?$'
        read _ last_known_utilization _ <<< "$(tail -n 1 /tmp/eco-ci/cpu-util-total.txt)" || true
        if [[ "$last_known_utilization" =~ $utilization_regex ]]; then
            echo "0 ${last_known_utilization}" > /tmp/eco-ci/cpu-util-temp.txt
            captured_datapoints=1
            ECO_CI_STEP_NOTE="No data points in this lap (e.g. shorter than the sampling interval of 1 s). Estimated with the last known CPU utilization of ${last_known_utilization} %"
            echo "Warning - ${ECO_CI_STEP_NOTE}" >&2
            if [ -n "$GITHUB_STEP_SUMMARY" ]; then
                echo "⚠️ Warning - ${ECO_CI_STEP_NOTE}" >> $GITHUB_STEP_SUMMARY
            fi
        fi
    fi

    if [[ $captured_datapoints -gt 0 ]]; then
        if [[ $captured_datapoints -lt $(($step_time_s_int - 1)) ]]; then # one datapoint might be missing due to the fact that we need to wait for one tick
            local missing_note="Missing data points. Expected ${step_time_s_int} (-1) but got ${captured_datapoints} - Data will be backfilled"
            echo "Warning - " $missing_note  >&2
            [ -n "$GITHUB_STEP_SUMMARY" ] && echo "⚠️ Warning - $missing_note" >> $GITHUB_STEP_SUMMARY
            # keep an estimation note set above, so that the API can tell that the lap was estimated
            ECO_CI_STEP_NOTE="${ECO_CI_STEP_NOTE:+${ECO_CI_STEP_NOTE}. }${missing_note}"
        fi

        # The sampler writes the values with 2 decimals, so any detected time is at least 0.01
        if [[ "$steal_max" != '0.00' ]]; then
            add_lap_warning "Steal time detected: avg. ${steal_avg} %, max. ${steal_max} % of the CPU time. The hypervisor gave this time to other VMs, it is not part of the CPU utilization"
        fi
        if [[ "$guest_max" != '0.00' ]]; then
            add_lap_warning "Guest time detected: avg. ${guest_avg} %, max. ${guest_max} % of the CPU time. This machine runs VMs, their CPU time is part of the CPU utilization"
        fi

        # now we are backfilling data. this happens in any case as due to the low sampling rate of 1 seconds we will have
        # up to 0.99s of missing data. We backfill by replicating the last line of cpu-util-temp with the same value for the missing amount of time
        read _ last_line_cpu_tmp_utilization _ <<< "$(tail -n 1 /tmp/eco-ci/cpu-util-temp.txt)"
        echo "${step_time_difference} ${last_line_cpu_tmp_utilization}" >> /tmp/eco-ci/cpu-util-temp.txt
        echo 'Backfilling ' $step_time_difference 's in step with ' $last_line_cpu_tmp_utilization

        make_inference # will populate /tmp/eco-ci/energy-step.txt

        if [[ -z $ECO_CI_MEASUREMENT_COUNT ]]; then
            ECO_CI_MEASUREMENT_COUNT=1
            add_var 'ECO_CI_MEASUREMENT_COUNT' $ECO_CI_MEASUREMENT_COUNT
        else
            ECO_CI_MEASUREMENT_COUNT=$((ECO_CI_MEASUREMENT_COUNT+1))
            add_var 'ECO_CI_MEASUREMENT_COUNT' $ECO_CI_MEASUREMENT_COUNT
        fi

        if [[ -z $label ]]; then
            label="Measurement #${ECO_CI_MEASUREMENT_COUNT}"
        fi


        local cpu_avg=$(awk '{ weighted_total += ($1 * $2); total_time += $1 } END { print weighted_total/total_time }' /tmp/eco-ci/cpu-util-temp.txt)
        local step_energy=$(awk '{sum+=$1} END {printf "%.9f", sum}' /tmp/eco-ci/energy-step.txt)
        local power_avg=$(echo "$step_energy $step_time_s" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0) }')

        add_var "ECO_CI_MEASUREMENT_${ECO_CI_MEASUREMENT_COUNT}_LABEL" "$label"
        add_var "ECO_CI_MEASUREMENT_${ECO_CI_MEASUREMENT_COUNT}_CPU_AVG" "$cpu_avg"
        add_var "ECO_CI_MEASUREMENT_${ECO_CI_MEASUREMENT_COUNT}_ENERGY" "$step_energy"
        add_var "ECO_CI_MEASUREMENT_${ECO_CI_MEASUREMENT_COUNT}_POWER_AVG" "$power_avg"
        add_var "ECO_CI_MEASUREMENT_${ECO_CI_MEASUREMENT_COUNT}_TIME" "$step_time_s"

        if [[ "$ECO_CI_SEND_DATA" == 'true' ]]; then
            echo "Sending data to ${ECO_CI_API_ENDPOINT_ADD}"

            source "$(dirname "$0")/misc.sh"
            get_energy_co2 "$step_energy"
            get_embodied_co2 "$step_time_s"
            read_vars # reload set vars

            # CO2 API might have failed or not set, so we only calculate total if it worked
            ECO_CI_CO2EQ_EMBODIED=${ECO_CI_CO2EQ_EMBODIED:-}  # Default to an empty string if unset
            ECO_CI_CO2EQ_ENERGY=${ECO_CI_CO2EQ_ENERGY:-}      # Default to an empty string if unset

            # Operational and embodied carbon are sent separately, as they can be available independently
            # (embodied needs only machine data, operational needs a carbon intensity)
            local operational_carbon_ug='null'
            local embodied_carbon_ug='null'

            if [ -n "$ECO_CI_CO2EQ_ENERGY" ]; then
                operational_carbon_ug=$(echo "${ECO_CI_CO2EQ_ENERGY} 1000000" | awk '{printf "%d", $1 * $2 }')
            fi
            if [ -n "$ECO_CI_CO2EQ_EMBODIED" ]; then
                embodied_carbon_ug=$(echo "${ECO_CI_CO2EQ_EMBODIED} 1000000" | awk '{printf "%d", $1 * $2 }')
            fi

            # The API only accepts an integer carbon intensity. A decimal value (e.g. a constant of 334.5) would make it
            # reject the whole measurement. It is rounded only here, the CO2 calculations use the exact value
            local carbon_intensity_g='null'
            if [ -n "${ECO_CI_CO2I:-}" ]; then
                carbon_intensity_g=$(echo "${ECO_CI_CO2I}" | awk '{printf "%d", $1 + 0.5}') # rounds half up
            fi

            local energy_uj=$(echo "${step_energy} 1000000" | awk '{printf "%d", $1 * $2}' | cut -d '.' -f 1)

            # Split before encoding: replacing the commas in an already encoded string breaks on escaped characters
            # Empty or whitespace-only tags (e.g. from a trailing comma) are dropped: the API rejects the whole measurement for them
            local tags_as_json_list='[]'
            if [[ "$ECO_CI_FILTER_TAGS" != '' ]]; then # prevent sending [""] array if empty
              tags_as_json_list=$(single_line "${ECO_CI_FILTER_TAGS}" | jq -Rsc 'split(",") | map(select(test("[^[:space:]]")))')
            fi


            # All strings are encoded with json_string, as they can contain " or \ (e.g. a branch name, which git allows to contain ")
            local curl_response=$(curl -w "%{http_code}" -X POST "${ECO_CI_API_ENDPOINT_ADD}" \
                -H 'Content-Type: application/json' \
                -H "X-Authentication: ${ECO_CI_GMT_API_TOKEN}" \
                -d "{
                \"energy_uj\":${energy_uj},
                \"cpu\": $(json_string "${ECO_CI_MODEL_NAME}"),
                \"commit_hash\": $(json_string "${ECO_CI_COMMIT_HASH}"),
                \"repo\": $(json_string "${ECO_CI_REPOSITORY}"),
                \"branch\": $(json_string "${ECO_CI_BRANCH}"),
                \"workflow_id\": $(json_string "${ECO_CI_WORKFLOW_ID}"),
                \"run_id\": $(json_string "${ECO_CI_RUN_ID}"),
                \"label\": $(json_string "${label}"),
                \"source\": $(json_string "${ECO_CI_SOURCE}"),
                \"cpu_util_avg\":${cpu_avg},
                \"duration_us\":${step_time_us},
                \"workflow_name\": $(json_string "${ECO_CI_WORKFLOW_NAME}"),
                \"filter_type\": $(json_string "${ECO_CI_FILTER_TYPE}"),
                \"filter_project\": $(json_string "${ECO_CI_FILTER_PROJECT}") ,
                \"filter_machine\": $(json_string "${ECO_CI_FILTER_MACHINE}"),
                \"filter_tags\":${tags_as_json_list},
                \"lat\": $(json_string "${ECO_CI_GEO_LAT:-}"),
                \"lon\": $(json_string "${ECO_CI_GEO_LON:-}"),
                \"city\": $(json_string "${ECO_CI_GEO_CITY:-}"),
                \"ip\": $(json_string "${ECO_CI_GEO_IP:-}"),
                \"carbon_intensity_g\":${carbon_intensity_g},
                \"operational_carbon_ug\":${operational_carbon_ug},
                \"embodied_carbon_ug\":${embodied_carbon_ug},
                \"os_name\": $(json_string "${ECO_CI_OS_NAME:-a}"),
                \"cpu_arch\": $(json_string "${ECO_CI_CPU_ARCH:-b}"),
                \"job_id\": $(json_string "${ECO_CI_JOB_ID:-c}"),
                \"version\": $(json_string "${ECO_CI_VERSION:-c}"),
                \"note\":  $(json_string "${ECO_CI_STEP_NOTE}")
            }" 2>&1 || true)

            local http_code=$(echo "$curl_response" | tail -n 1)

            if [[ "$http_code" != "202" ]]; then
                echo "Error! - Could not send data to GMT API: $curl_response" >&2
                [ -n "$GITHUB_STEP_SUMMARY" ] && echo "❌ Error! - Could not send data to GMT API: $curl_response" >> $GITHUB_STEP_SUMMARY
            fi

        fi

        if [[ ${ECO_CI_JSON_OUTPUT} == 'true' ]]; then
            local lap_data_file='/tmp/eco-ci/lap-data.json'
            echo 'Create JSON lap-data.json file'
            source "$(dirname "$0")/json.sh"
            if [[ ! -f "${lap_data_file}" ]]; then
                create_json_file "${lap_data_file}"
            fi
            add_to_json_file "${lap_data_file}" "${label}" "${cpu_avg}" "${step_energy}" "${power_avg}" "${step_time_s}"
        fi

        # merge all current data to the totals file. This means we will include the overhead since we do it AFTER this processing block
        # this block may well take longer than one second, as we also have API requests in there and thus cpu-uti-step might have accumulated
        # more rows than when we captured it earlier
        sed '/^[[:space:]]*$/d' /tmp/eco-ci/cpu-util-temp.txt >> /tmp/eco-ci/cpu-util-total.txt # we must take util-tmp here, as this is already backfilled
        sed '/^[[:space:]]*$/d' /tmp/eco-ci/energy-step.txt >> /tmp/eco-ci/energy-total.txt # energy-step is also already backfilled, so overhead is now only our code

        local step_time_total_us=$(($(date "+%s%6N") - $(cat /tmp/eco-ci/timer-total.txt)))
        local step_time_total_s=$(echo "$step_time_total_us 1000000" | awk '{printf "%.9f", $1 / $2}')
        local all_steps_captured_duration=$(awk '{sum+=$1} END {printf "%.9f", sum}' /tmp/eco-ci/cpu-util-total.txt)

        # calculate step times now. not earlier. to make all calculations after all capturing
        local overhead_step_time_difference=$(echo "${step_time_total_s} ${all_steps_captured_duration}" | awk '{printf "%.9f", $1 - $2}')

        local last_line_cpu_total_utilization
        read _ last_line_cpu_total_utilization _ <<< "$(tail -n 1 /tmp/eco-ci/cpu-util-total.txt)"
        echo "${overhead_step_time_difference} ${last_line_cpu_total_utilization}" >> /tmp/eco-ci/cpu-util-total.txt
        echo 'Backfilling ' $overhead_step_time_difference 's in cpu-util-total with ' $last_line_cpu_total_utilization

        local extrapolated_energy_total=$(make_inference_single $last_line_cpu_total_utilization)
        echo "${overhead_step_time_difference} ${extrapolated_energy_total}" | awk '{printf "%.9f\n", $1 * $2}' >> /tmp/eco-ci/energy-total.txt
        echo 'Backfilling ' $overhead_step_time_difference 's in energy-total with ' $extrapolated_energy_total

        # Reset the step timers, so we do not capture the overhead per step
        # we want to only caputure the overhead in the totals
        source "$(dirname "$0")/setup.sh" lap_measurement

    else
        # Only happens if no CPU utilization is known at all yet (first lap right after a short start-measurement)
        echo "Warning - Skipping measurement '${label}' as no data was collected yet. Its time is counted in the next measurement" >&2
        # if instead of &&: as last command of the function a false test would return 1 and fail the step under set -e
        if [ -n "$GITHUB_STEP_SUMMARY" ]; then
            echo "⚠️ Warning - Skipping measurement '${label}' as no data was collected yet. Its time is counted in the next measurement" >> $GITHUB_STEP_SUMMARY
        fi
    fi
 }


option="$1"
case $option in
  make_inference)
    make_inference
    ;;
  make_measurement)
    make_measurement "$2"
    ;;
esac
