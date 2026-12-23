#!/bin/bash
# The notify-failure jobs put RESULT: in the issue text. It must come from
# needs, not from a literal such as "failed".
set -euo pipefail

check() { # workflow dir
    local lines bad
    lines=$(grep -E '^[[:space:]]*RESULT:' "$1"/*.yml) ||
        { echo "no RESULT: line in $1/*.yml"; return 1; }
    bad=$(grep -vE 'RESULT:[[:space:]]*\$\{\{.*needs\.' <<<"$lines") &&
        { echo "RESULT: does not read needs.:"; echo "$bad"; return 1; }
    echo "ok    $(wc -l <<<"$lines") RESULT: lines in $1 read needs."
}

# Positive controls: one planted defect per clause.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/literal" "$tmp/none"
# shellcheck disable=SC2016  # the ${{ }} is literal YAML
printf '  RESULT: ${{ needs.a.result }}\n  RESULT: failed\n' > "$tmp/literal/w.yml"
printf 'on: push\n' > "$tmp/none/w.yml"
for defect in "literal:does not read needs" "none:no RESULT: line"; do
    out=$(check "$tmp/${defect%%:*}") &&
        { echo "FAIL  positive control: accepted the ${defect%%:*} case"; exit 1; }
    [[ $out == *"${defect#*:}"* ]] ||
        { echo "FAIL  positive control: ${defect%%:*} case, wrong reason: $out"; exit 1; }
    echo "ok    positive control: the ${defect%%:*} case is refused"
done

check "$(dirname "$0")/../.github/workflows"
