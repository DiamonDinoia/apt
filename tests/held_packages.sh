#!/bin/bash
# The last step of nightly.yml: a failed package makes the run red, and a
# nightly compiler does so only when its kept snapshot is over 7 days old. A failed
# mirror sync always makes it red.
set -euo pipefail

here=$(dirname "$(realpath "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$here/workflow_step.sh" "$here/../.github/workflows/nightly.yml" \
    "Fail on packages that kept their published version" > "$tmp/step.sh"
mkdir "$tmp/out"
day() { date -u -d "$1 days ago" +%Y%m%d; }
cat > "$tmp/out/Packages" <<INDEX
Package: gcc-17
Version: 17~trunk$(day 7)+b1

Package: clang-24
Version: 24~trunk$(day 8)

Package: zed
Version: 1.2
INDEX

check() {  # EXIT LINE_PREFIX FAILED_PACKAGE...
    local want=$1 line=$2 rc=0 out
    shift 2
    printf '%s\n' "$@" > "$tmp/failed-packages.txt"
    out=$(cd "$tmp" && MIRROR=${mirror:-success} bash -e step.sh) || rc=$?
    [ "$rc" -eq "$want" ] && grep -qF -- "$line" <<<"$out" ||
        { echo "FAIL  $*: exit $rc, expected $want with '$line': $out"; exit 1; }
    echo "ok    $*: exit $rc, $line"
}
check 0 "::warning::gcc-17 failed, the index keeps 17~trunk$(day 7)+b1" gcc-17
check 1 "FAIL  clang-24 failed, the index keeps 24~trunk$(day 8)" clang-24
check 1 "FAIL  zed failed, the index keeps 1.2" zed
check 1 "FAIL  gcc-18 failed, it was never published" gcc-18
check 1 "FAIL  zed failed" gcc-17 zed
mirror=failure check 1 "FAIL  the mirror sync failed" gcc-17
mirror=failure check 1 "FAIL  zed failed" zed
rm "$tmp/failed-packages.txt"
if (cd "$tmp" && MIRROR=failure bash -e step.sh); then
    echo "FAIL  a run with a failed mirror sync alone is green"; exit 1
fi
echo "ok    a run with a failed mirror sync alone is red"
(cd "$tmp" && MIRROR=success bash -e step.sh) || { echo "FAIL  a run without a failed package is red"; exit 1; }
echo "ok    a run without a failed package is green"
