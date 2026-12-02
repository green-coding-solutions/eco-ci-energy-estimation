#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/vars.sh"
read_vars

function create_json_file() {
    local file="$1"

    local run_id_enc=$(printf '%s\n' "${ECO_CI_RUN_ID}" | jq -Rr @uri)
    local workflow_id_enc=$(printf '%s\n' "${ECO_CI_WORKFLOW_ID}" | jq -Rr @uri)
    local branch_enc=$(printf '%s\n' "${ECO_CI_BRANCH}" | jq -Rr @uri)
    local repo_enc=$(printf '%s\n' "${ECO_CI_REPOSITORY}" | jq -Rr @uri)

    cat > "$file" << EOF
    {
        "repository": "${repo_enc}",
        "branch": "${branch_enc}",
        "workflow": "${workflow_id_enc}",
        "run_id": "${run_id_enc}",
        "steps" : []
    }
EOF

    # Remove all line breaks
    tr -d '\n' < "$file" > /tmp/eco-ci/temp-lap-data.json && mv /tmp/eco-ci/temp-lap-data.json "$file"
}

function add_to_json_file() {
    local file="$1"
    local label="$2"
    local cpu="$3"
    local energy="$4"
    local power="$5"
    local time="$6"

    # Values are passed with --arg, so jq escapes them. Labels can contain " or \ (e.g. on GitLab / Jenkins).
    # No `&&` here, so that a jq error fails the script under set -e instead of silently dropping the step
    jq --arg label "${label}" --arg cpu "${cpu}" --arg energy "${energy}" --arg power "${power}" --arg time "${time}" \
        '.steps += [{"label": $label, "cpu_avg_percent": $cpu, "energy_joules": $energy, "power_avg_watts": $power, "time": $time}]' \
        "$file" > /tmp/eco-ci/tmp.$$.json
    mv /tmp/eco-ci/tmp.$$.json "$file"

    # Remove all line breaks
    tr -d '\n' < "$file" > /tmp/eco-ci/temp-lap-data.json && mv /tmp/eco-ci/temp-lap-data.json "$file"

}

# Writes the total of the run. Format: run meta data and the TOTAL values as flat keys (no steps array)
function create_total_json_file() {
    local file="$1"
    local cpu="$2"
    local energy="$3"
    local power="$4"
    local time="$5"

    create_json_file "$file"

    jq -c --arg cpu "${cpu}" --arg energy "${energy}" --arg power "${power}" --arg time "${time}" \
        'del(.steps) + {"label": "TOTAL", "cpu_avg_percent": $cpu, "energy_joules": $energy, "power_avg_watts": $power, "time": $time}' \
        "$file" > /tmp/eco-ci/tmp.$$.json
    mv /tmp/eco-ci/tmp.$$.json "$file"
}

option="$1"
case $option in
  create_json_file)
    create_json_file "$2"
    ;;
  add_to_json_file)
    add_to_json_file "$2" "$3" "$4" "$5" "$6" "$7"
    ;;
esac
