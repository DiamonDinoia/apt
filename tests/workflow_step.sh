#!/bin/bash
# Print the script of one step, so that a test runs what the workflow runs.
# Usage: workflow_step.sh WORKFLOW STEP_NAME
set -euo pipefail

script=$(awk -v name="$2" '
    /^      - name: /{ on = 0; step = ($0 == "      - name: " name) }
    on && sub(/^          /, "")
    step && /^        run: \|$/{ on = 1; step = 0 }' "$1")
[ -n "$script" ] || { echo "no step '$2' in $1" >&2; exit 1; }
printf '%s\n' "$script"
