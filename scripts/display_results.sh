#!/usr/bin/env bash
set -euo pipefail

# Call the function to read and set the variables
source "$(dirname "$0")/vars.sh"
read_vars

# Writes one metric line to the job output and to the GitLab metrics report.
# GitLab parses metrics.txt with `line.gsub(/#.*$/, '').shellsplit`. A '#' cuts the line and leaves an
# unmatched quote, which makes GitLab reject the whole report. '"' and '\' also break the quoted name.
# So these characters are removed from the name in metrics.txt only.
function write_gitlab_metric {
    local output_file="$1"
    local metrics_file="$2"
    local name="$3"
    local value="$4"
    echo "\"${name}:\" ${value}" | tee -a "${output_file}"
    echo "\"$(echo "${name}" | tr -d '#"\\'):\" ${value}" >> "${metrics_file}"
}

function display_results {
    local display_table="$1"
    local display_badge="$2"
    local display_unit="${3:-J}"
    local energy_unit_label energy_divisor energy_precision
    case "${display_unit}" in
        'Wh')  energy_unit_label='Wh';  energy_divisor=3600;    energy_precision=4 ;;
        'kWh') energy_unit_label='kWh'; energy_divisor=3600000; energy_precision=7 ;;
        *)     energy_unit_label='J';   energy_divisor=1;       energy_precision=2 ;;
    esac

    # First get values, in case any are unbound
    # this will set them to an empty string if they are missing entirely
    GITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-}

	# Output files
	local tmp_dir='/tmp/eco-ci'
	local output="${tmp_dir}/output.txt"
    local output_pr="${tmp_dir}/output-pr.txt"
    local gitlab_metrics_file="${tmp_dir}/metrics.txt" # only available in gitlab instances

    if [[ $(wc -l < /tmp/eco-ci/energy-total.txt) -eq 0 ]]; then
        echo 'Could not display table as no measurement data was present!' >&2
        [ -n "$GITHUB_STEP_SUMMARY" ] && echo '❌ Could not display table as no measurement data was present!' >> $GITHUB_STEP_SUMMARY
        return 1
    fi

    local total_energy_with_overhead=$(awk '{sum+=$1} END {print sum}' /tmp/eco-ci/energy-total.txt)
    local total_time_us_with_overhead=$(($(date "+%s%6N") - $(cat /tmp/eco-ci/timer-total.txt)))
    local total_time_s_with_overhead=$(echo "${total_time_us_with_overhead} 1000000" | awk '{printf "%.2f", $1 / $2}')


    local total_energy=0
    local total_time_s=0
    local total_cpu_avg_weighted=0

    for (( i=1; i<=$ECO_CI_MEASUREMENT_COUNT; i++ )); do
        total_energy=$(eval echo \$ECO_CI_MEASUREMENT_${i}_ENERGY $total_energy | awk '{printf "%.2f", $1 + $2}')
        total_time_s=$(eval echo \$ECO_CI_MEASUREMENT_${i}_TIME $total_time_s | awk '{printf "%.2f", $1 + $2}')
        total_cpu_avg_weighted=$(eval echo \$ECO_CI_MEASUREMENT_${i}_CPU_AVG \$ECO_CI_MEASUREMENT_${i}_TIME $total_cpu_avg_weighted | awk '{printf "%.2f", ($1 * $2) + $3}')
    done

    # Needed for the table and for the JSON output, so computed independently of display_table
    local total_power_avg=$(echo "${total_energy} ${total_time_s}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0) }')
    local cpu_avg_weighted=$(echo "${total_cpu_avg_weighted} ${total_time_s}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0) }')

    if [[ "${display_table}" == 'true' ]]; then
        ## Used for the main output display for github (step summary) / gitlab (artifacts)

        if [[ "$ECO_CI_SOURCE" != 'gitlab' ]]; then
                echo "Eco CI Output [RUN-ID: ${ECO_CI_RUN_ID}]: " >> $output_pr
                echo '<table>' | tee -a $output $output_pr
                echo "<tr><th>Label</th><th>🖥 avg. CPU utilization [%]</th><th>🔋 Total Energy [${energy_unit_label}]</th><th>🔌 avg. Power [Watts]</th><th>Duration [Seconds]</th></tr>" | tee -a $output $output_pr
                echo '<tr><td colspan="5" style="text-align:center"></td></tr>' | tee -a $output $output_pr
        fi

        # we iterate here again, although we iterated above over the same data structure already
        # This is for better code structuring as otherwise we had to multiple time check for display_table and
        # construct the table with a lot of guard clauses
        for (( i=1; i<=$ECO_CI_MEASUREMENT_COUNT; i++ )); do
            local raw_energy_i=$(eval echo \$ECO_CI_MEASUREMENT_${i}_ENERGY)
            local display_energy_i=$(echo "${raw_energy_i} ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')
            if [[ "$ECO_CI_SOURCE" == 'gitlab' ]]; then
                    # CI_JOB_NAME is a set variable by GitLab
                    local metric_prefix="${CI_JOB_NAME}: Label: $(eval echo \$ECO_CI_MEASUREMENT_${i}_LABEL)"
                    write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${metric_prefix}: Energy Used [${energy_unit_label}]" "${display_energy_i}"
                    write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${metric_prefix}: Avg. CPU Utilization" "$(eval echo \$ECO_CI_MEASUREMENT_${i}_CPU_AVG)"
                    write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${metric_prefix}: Avg. Power [Watts]" "$(eval echo \$ECO_CI_MEASUREMENT_${i}_POWER_AVG)"
                    write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${metric_prefix}: Duration [seconds]" "$(eval echo \$ECO_CI_MEASUREMENT_${i}_TIME)"
                    echo "----------------" >> $output
            else
                echo "<tr><td>$(eval echo \$ECO_CI_MEASUREMENT_${i}_LABEL)</td><td>$(eval echo \$ECO_CI_MEASUREMENT_${i}_CPU_AVG)</td><td>${display_energy_i}</td><td>$(eval echo \$ECO_CI_MEASUREMENT_${i}_POWER_AVG)</td><td>$(eval echo \$ECO_CI_MEASUREMENT_${i}_TIME)</td></tr>" | tee -a $output $output_pr
            fi
        done

        local eco_ci_total_energy_overhead=$(echo "${total_energy_with_overhead} ${total_energy}" | awk '{printf "%.2f", $1 - $2}')
        local eco_ci_total_time_s_overhead=$(echo "${total_time_s_with_overhead} ${total_time_s}" | awk '{printf "%.2f", $1 - $2}')
        local eco_ci_total_power_overhead=$(echo "${eco_ci_total_energy_overhead} ${eco_ci_total_time_s_overhead}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0)}')

        local display_total_energy=$(echo "${total_energy} ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')
        local display_eco_ci_energy_overhead=$(echo "${eco_ci_total_energy_overhead} ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')

        if [[ "$ECO_CI_SOURCE" == 'gitlab' ]]; then
            # CI_JOB_NAME is a set variable by GitLab
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Energy [${energy_unit_label}]" "${display_total_energy}"
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Avg. CPU Utilization" "${cpu_avg_weighted}"
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Avg. Power [Watts]" "${total_power_avg}"
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Duration [seconds]" "${total_time_s}"
            echo "----------------" >> $output
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Overhead from Eco CI - Energy [${energy_unit_label}]" "${display_eco_ci_energy_overhead}"
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Overhead from Eco CI - Avg. Power [Watts]" "${eco_ci_total_power_overhead}"
            write_gitlab_metric "${output}" "${gitlab_metrics_file}" "${CI_JOB_NAME}: Overhead from Eco CI - Duration [seconds]" "${eco_ci_total_time_s_overhead}"

        else
            echo '<tr><td colspan="5" style="text-align:center"></td></tr>' | tee -a $output $output_pr
            echo "<tr><td>Total Run</td><td>${cpu_avg_weighted}</td><td>${display_total_energy}</td><td>${total_power_avg}</td><td>${total_time_s}</td></tr>" | tee -a $output $output_pr
            echo '<tr><td colspan="5" style="text-align:center"></td></tr>' | tee -a $output $output_pr
            echo "<tr><td>Additional overhead from Eco CI</td><td>N/A</td><td>${display_eco_ci_energy_overhead}</td><td>${eco_ci_total_power_overhead}</td><td>${eco_ci_total_time_s_overhead}</td></tr>" | tee -a $output $output_pr
            echo '</table>' | tee -a $output $output_pr
            echo '' | tee -a $output $output_pr
        fi
    fi

    local repo_enc=$( echo "${ECO_CI_REPOSITORY}" | jq -Rr @uri)
    local branch_enc=$( echo "${ECO_CI_BRANCH}" | jq -Rr @uri)

    if [[ "$ECO_CI_SOURCE" == 'gitlab' && "${ECO_CI_SEND_DATA}" == 'true' ]]; then
        # GitLab annotations report (artifacts:reports:annotations). Shows a link to the dashboard on the job page.
        # The dashboard only has data if it was sent, so the file is only written then.
        jq -n --arg url "${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID}" \
            '{eco_ci: [{external_link: {label: "Eco CI Energy and CO2 Dashboard", url: $url}}]}' > "${tmp_dir}/annotations.json"
    fi

    source "$(dirname "$0")/misc.sh"
    get_energy_co2 "$total_energy"
    get_embodied_co2 "$total_time_s"
    read_vars # reload set vars

    # CO2 API might have failed or not set, so we only calculate total if it worked
    ECO_CI_CO2EQ_EMBODIED=${ECO_CI_CO2EQ_EMBODIED:-}  # Default to an empty string if unset
    ECO_CI_CO2EQ_ENERGY=${ECO_CI_CO2EQ_ENERGY:-}      # Default to an empty string if unset
    ECO_CI_GEO_IP=${ECO_CI_GEO_IP:-}      # Default to an empty string if unset
    ECO_CI_GEO_CITY=${ECO_CI_GEO_CITY:-}      # Default to an empty string if unset
    ECO_CI_GEO_LAT=${ECO_CI_GEO_LAT:-}      # Default to an empty string if unset
    ECO_CI_GEO_LON=${ECO_CI_GEO_LON:-}      # Default to an empty string if unset

    if [ -n "$ECO_CI_CO2EQ_EMBODIED" ] && [ -n "$ECO_CI_CO2EQ_ENERGY" ]; then # We only check for co2 as if this is set the others should be set too
        ECO_CI_CO2EQ=$(echo "$ECO_CI_CO2EQ_EMBODIED $ECO_CI_CO2EQ_ENERGY" | awk '{printf "%.9f", $1 + $2}')

        echo '🌳 CO2 Data:' | tee -a $output $output_pr
        echo "City: <b>${ECO_CI_GEO_CITY}</b>, Lat: <b>${ECO_CI_GEO_LAT}</b>, Lon: <b>${ECO_CI_GEO_LON}</b>" | tee -a $output $output_pr
        echo "IP: <b>${ECO_CI_GEO_IP}</b>" | tee -a $output $output_pr
        echo "CO₂ from energy is: ${ECO_CI_CO2EQ_ENERGY} g" | tee -a $output $output_pr
        echo "CO₂ from manufacturing (embodied carbon) is: ${ECO_CI_CO2EQ_EMBODIED} g" | tee -a $output $output_pr
        echo "<a href='https://www.electricitymaps.com/methodology#carbon-intensity-and-emission-factors' target=_blank rel=noopener>Carbon Intensity</a> for this location: <b>${ECO_CI_CO2I} gCO₂eq/kWh</b>" | tee -a $output $output_pr
        printf "<a href='https://sci-guide.greensoftware.foundation/'  target=_blank rel=noopener>SCI</a>: <b>%.6f gCO₂eq / pipeline run</b> emitted\n" "${ECO_CI_CO2EQ}" | tee -a $output $output_pr

        if [[ "${ECO_CI_SEND_DATA}" == 'true' && "${display_badge}" == 'true' ]]; then
            local random_number=$((RANDOM % 1000000000 + 1))
            echo "<hr>" | tee -a $output $output_pr
            echo "Total cost of whole PR so far: <br><br>" | tee -a $output $output_pr
            echo "<a href='${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID}'><img src='${ECO_CI_API_ENDPOINT_BADGE_GET}?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID}&mode=totals&metric=energy#${random_number}'></a>" | tee -a $output $output_pr
            echo "<a href='${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID}'><img src='${ECO_CI_API_ENDPOINT_BADGE_GET}?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID}&mode=totals&metric=carbon#${random_number}'></a>" | tee -a $output $output_pr
        fi
    else
        echo '❌ CO2 Data:' | tee -a $output $output_pr
        echo 'Error in retrieving values. Please see the detailed logs for the exact error messages!' | tee -a $output $output_pr
    fi

    if [[ "${ECO_CI_SEND_DATA}" == 'true' && "${display_badge}" == 'true' ]]; then
        echo -e "\nBadges for your README.md - See: [GMT CI Dashboard](${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${ECO_CI_WORKFLOW_ID})" >> $output
    fi

    if [[ "${ECO_CI_JSON_OUTPUT}" == 'true' ]]; then
        echo 'Create JSON total-data.json file'
        source "$(dirname "$0")/json.sh"
        create_total_json_file "${tmp_dir}/total-data.json" "${cpu_avg_weighted}" "${total_energy}" "${total_power_avg}" "${total_time_s}"
    fi
}

option="$1"
case $option in
  display_results)
    display_results "$2" "$3" "${4:-J}"
    ;;
esac

