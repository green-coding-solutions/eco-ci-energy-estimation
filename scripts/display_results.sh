#!/usr/bin/env bash
set -euo pipefail

# Call the function to read and set the variables
source "$(dirname "$0")/vars.sh"
read_vars

# Returns the value of ECO_CI_MEASUREMENT_<number>_<field> via indirect expansion.
# Unlike `eval echo` this does not word split or glob expand the value (a label 'Lint *' stays as is)
function measurement_value {
    local var_name="ECO_CI_MEASUREMENT_${1}_${2}"
    printf '%s' "${!var_name}"
}

# List of metrics (name / value pairs). They are always written to metrics.txt and, for GitLab,
# also shown as the text table. An empty name marks a separator, which is only used in the text table.
metric_names=()
metric_values=()

function add_metric {
    metric_names+=("$1")
    metric_values+=("$2")
}

# Writes all metrics to metrics.txt in the format of the GitLab metrics report ("name:" value).
# GitLab parses metrics.txt with `line.gsub(/#.*$/, '').shellsplit`. A '#' cuts the line and leaves an
# unmatched quote, which makes GitLab reject the whole report. '"' and '\' also break the quoted name.
# So these characters are removed from the name in metrics.txt only.
function write_metrics_file {
    local metrics_file="$1"
    local i
    for i in "${!metric_names[@]}"; do
        if [[ -n "${metric_names[$i]}" ]]; then
            echo "\"$(echo "${metric_names[$i]}" | tr -d '#"\\'):\" ${metric_values[$i]}" >> "${metrics_file}"
        fi
    done
}

# Writes all metrics as text table to the job output. This is the table format used for GitLab.
function write_metrics_text_table {
    local output_file="$1"
    local i
    for i in "${!metric_names[@]}"; do
        if [[ -n "${metric_names[$i]}" ]]; then
            echo "\"${metric_names[$i]}:\" ${metric_values[$i]}" | tee -a "${output_file}"
        else
            echo "----------------" >> "${output_file}"
        fi
    done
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
    local metrics_file="${tmp_dir}/metrics.txt" # GitLab metrics report format. GitLab uses it as artifact

    # energy-total.txt can also contain only the initialization overhead, so check the measurement count
    if [[ ${ECO_CI_MEASUREMENT_COUNT:-0} -eq 0 ]]; then
        echo 'Could not display table as no measurement data was present!' >&2
        [ -n "$GITHUB_STEP_SUMMARY" ] && echo '❌ Could not display table as no measurement data was present!' >> $GITHUB_STEP_SUMMARY
        return 1
    fi

    local total_energy_with_overhead=$(awk '{sum+=$1} END {printf "%.9f", sum}' /tmp/eco-ci/energy-total.txt)
    local total_time_us_with_overhead=$(($(date "+%s%6N") - $(cat /tmp/eco-ci/timer-total.txt)))
    local total_time_s_with_overhead=$(echo "${total_time_us_with_overhead} 1000000" | awk '{printf "%.2f", $1 / $2}')


    local total_energy=0
    local total_time_s=0
    local total_cpu_avg_weighted=0

    for (( i=1; i<=$ECO_CI_MEASUREMENT_COUNT; i++ )); do
        total_energy=$(echo "$(measurement_value ${i} ENERGY) $total_energy" | awk '{printf "%.2f", $1 + $2}')
        total_time_s=$(echo "$(measurement_value ${i} TIME) $total_time_s" | awk '{printf "%.2f", $1 + $2}')
        total_cpu_avg_weighted=$(echo "$(measurement_value ${i} CPU_AVG) $(measurement_value ${i} TIME) $total_cpu_avg_weighted" | awk '{printf "%.2f", ($1 * $2) + $3}')
    done

    local total_power_avg=$(echo "${total_energy} ${total_time_s}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0) }')
    local cpu_avg_weighted=$(echo "${total_cpu_avg_weighted} ${total_time_s}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0) }')

    local eco_ci_total_energy_overhead=$(echo "${total_energy_with_overhead} ${total_energy}" | awk '{printf "%.2f", $1 - $2}')
    local eco_ci_total_time_s_overhead=$(echo "${total_time_s_with_overhead} ${total_time_s}" | awk '{printf "%.2f", $1 - $2}')
    local eco_ci_total_power_overhead=$(echo "${eco_ci_total_energy_overhead} ${eco_ci_total_time_s_overhead}" | awk '{printf "%.2f", ($2 > 0 ? $1 / $2 : 0)}')

    local display_total_energy=$(echo "${total_energy} ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')
    local display_eco_ci_energy_overhead=$(echo "${eco_ci_total_energy_overhead} ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')

    ## Metrics: always written to metrics.txt, for every source
    # CI_JOB_NAME is set by GitLab, GITHUB_JOB by GitHub
    local metrics_job_name="${CI_JOB_NAME:-${GITHUB_JOB:-Eco CI}}"
    for (( i=1; i<=$ECO_CI_MEASUREMENT_COUNT; i++ )); do
        local display_energy_i=$(echo "$(measurement_value ${i} ENERGY) ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')
        local metric_prefix="${metrics_job_name}: Label: $(measurement_value ${i} LABEL)"
        add_metric "${metric_prefix}: Energy Used [${energy_unit_label}]" "${display_energy_i}"
        add_metric "${metric_prefix}: Avg. CPU Utilization" "$(measurement_value ${i} CPU_AVG)"
        add_metric "${metric_prefix}: Avg. Power [Watts]" "$(measurement_value ${i} POWER_AVG)"
        add_metric "${metric_prefix}: Duration [seconds]" "$(measurement_value ${i} TIME)"
        add_metric '' '' # separator
    done
    add_metric "${metrics_job_name}: Energy [${energy_unit_label}]" "${display_total_energy}"
    add_metric "${metrics_job_name}: Avg. CPU Utilization" "${cpu_avg_weighted}"
    add_metric "${metrics_job_name}: Avg. Power [Watts]" "${total_power_avg}"
    add_metric "${metrics_job_name}: Duration [seconds]" "${total_time_s}"
    add_metric '' '' # separator
    add_metric "${metrics_job_name}: Overhead from Eco CI - Energy [${energy_unit_label}]" "${display_eco_ci_energy_overhead}"
    add_metric "${metrics_job_name}: Overhead from Eco CI - Avg. Power [Watts]" "${eco_ci_total_power_overhead}"
    add_metric "${metrics_job_name}: Overhead from Eco CI - Duration [seconds]" "${eco_ci_total_time_s_overhead}"

    write_metrics_file "${metrics_file}"

    ## Table: only if display_table is on. GitLab gets the metrics as text, all others an HTML table
    if [[ "${display_table}" == 'true' ]]; then
        if [[ "$ECO_CI_SOURCE" == 'gitlab' ]]; then
            write_metrics_text_table "${output}"
        else
            echo "Eco CI Output [RUN-ID: ${ECO_CI_RUN_ID}]: " >> $output_pr
            echo '<table>' | tee -a $output $output_pr
            echo "<tr><th>Label</th><th>🖥 avg. CPU utilization [%]</th><th>🔋 Total Energy [${energy_unit_label}]</th><th>🔌 avg. Power [Watts]</th><th>Duration [Seconds]</th></tr>" | tee -a $output $output_pr
            echo '<tr><td colspan="5" style="text-align:center"></td></tr>' | tee -a $output $output_pr

            for (( i=1; i<=$ECO_CI_MEASUREMENT_COUNT; i++ )); do
                local display_energy_i=$(echo "$(measurement_value ${i} ENERGY) ${energy_divisor}" | awk -v prec="${energy_precision}" '{printf "%.*f", prec, $1 / $2}')
                echo "<tr><td>$(measurement_value ${i} LABEL)</td><td>$(measurement_value ${i} CPU_AVG)</td><td>${display_energy_i}</td><td>$(measurement_value ${i} POWER_AVG)</td><td>$(measurement_value ${i} TIME)</td></tr>" | tee -a $output $output_pr
            done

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
    # Not always a plain ID: Jenkins passes the job URL (e.g. https://jenkins/job/my%20job/)
    local workflow_enc=$( echo "${ECO_CI_WORKFLOW_ID}" | jq -Rr @uri)

    if [[ "$ECO_CI_SOURCE" == 'gitlab' && "${ECO_CI_SEND_DATA}" == 'true' ]]; then
        # GitLab annotations report (artifacts:reports:annotations). Shows a link to the dashboard on the job page.
        # The dashboard only has data if it was sent, so the file is only written then.
        jq -n --arg url "${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc}" \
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
        # Formatted with awk, as the bash printf builtin parses numbers with the locale (e.g. de_DE expects 0,5) and fails
        local display_co2eq=$(echo "${ECO_CI_CO2EQ}" | awk '{printf "%.6f", $1}')
        echo "<a href='https://sci-guide.greensoftware.foundation/'  target=_blank rel=noopener>SCI</a>: <b>${display_co2eq} gCO₂eq / pipeline run</b> emitted" | tee -a $output $output_pr

        if [[ "${ECO_CI_SEND_DATA}" == 'true' && "${display_badge}" == 'true' ]]; then
            local random_number=$((RANDOM % 1000000000 + 1))
            echo "<hr>" | tee -a $output $output_pr
            echo "Total cost of whole PR so far: <br><br>" | tee -a $output $output_pr
            echo "<a href='${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc}'><img src='${ECO_CI_API_ENDPOINT_BADGE_GET}?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc}&mode=totals&metric=energy#${random_number}'></a>" | tee -a $output $output_pr
            echo "<a href='${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc}'><img src='${ECO_CI_API_ENDPOINT_BADGE_GET}?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc}&mode=totals&metric=carbon#${random_number}'></a>" | tee -a $output $output_pr
        fi
    else
        echo '❌ CO2 Data:' | tee -a $output $output_pr
        echo 'Error in retrieving values. Please see the detailed logs for the exact error messages!' | tee -a $output $output_pr
    fi

    if [[ "${ECO_CI_SEND_DATA}" == 'true' && "${display_badge}" == 'true' ]]; then
        echo -e "\nBadges for your README.md - See: [GMT CI Dashboard](${ECO_CI_DASHBOARD_URL}/ci.html?repo=${repo_enc}&branch=${branch_enc}&workflow=${workflow_enc})" >> $output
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

