#!/bin/bash
# gate.sh holds the packages that a gate names, checks the repository again, and
# stops the publish for each other fault. The gates and python3 are stand-ins.
set -euo pipefail

here=$(dirname "$(realpath "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cp "$here/../gate.sh" "$tmp/"
# Each call of a gate takes the next word of its plan: an exit status, or the
# package that it names before it exits 75.
cat > "$tmp/gate" <<'SH'
#!/bin/bash
plan=$(basename "$0").plan
read -r now rest < "$plan"
[ -n "$now" ] || { echo "one call too many: $0" >> calls; exit 9; }
echo "$rest" > "$plan"
[[ $now =~ ^[0-9]+$ ]] && exit "$now"
echo "$now" > install-failed.txt
exit 75
SH
cat > "$tmp/bin/python3" <<'SH'
#!/bin/bash
echo "${*:2}" >> calls
exit "$HOLD"
SH
chmod +x "$tmp/gate" "$tmp/bin/python3"
cp "$tmp/gate" "$tmp/test_repo.sh"
cp "$tmp/gate" "$tmp/first.sh"

check() {  # LABEL EXIT HELD FIRST_PLAN REPO_PLAN [HOLD_EXIT]
    local rc=0 held
    echo "$4" > "$tmp/first.sh.plan"
    echo "$5" > "$tmp/test_repo.sh.plan"
    : > "$tmp/calls"
    : > "$tmp/install-failed.txt"
    HOLD=${6:-0} PATH=$tmp/bin:$PATH "$tmp/gate.sh" ./first.sh || rc=$?
    held=$(sed 's/^--hold //' "$tmp/calls" | xargs)
    [ "$rc $held" = "$2 $3" ] && [ -z "$(xargs < "$tmp/test_repo.sh.plan")" ] ||
        { echo "FAIL  $1: exit $rc, held '$held'"; exit 1; }
    echo "ok    $1: exit $rc, held '$held'"
}
check "a good gate" 0 "" 0 ""
check "a fault of the repository" 1 "" 1 ""
check "a bad package" 0 "zed" zed 0
check "a payload that stops during the gate" 0 "zed act" zed "act 0"
check "a repository that is bad after the hold" 1 "zed" zed 1
check "a published .deb that cannot come back" 1 "zed" zed "" 1

# test_repo.sh names the package of a dead payload and exits 75, but only when
# nothing else failed. These lines read the result of the probes.
sed -n '/^unreachable=/,/&& fail=1$/p; /&& \[ -n "$unreachable" \]/,$p' \
    "$here/../test_repo.sh" > "$tmp/end.sh"
[ "$(wc -l < "$tmp/end.sh")" -eq 5 ] || { echo "FAIL  the end of test_repo.sh changed"; exit 1; }
ends() {  # LABEL EXIT HELD FAIL PROBE_LINE...
    local rc=0 held
    printf '%s\n' "${@:5}" > "$tmp/probe-out"
    : > "$tmp/install-failed.txt"
    fail=$4 work=$tmp bash "$tmp/end.sh" || rc=$?
    held=$(xargs < "$tmp/install-failed.txt")
    [ "$rc $held" = "$2 $3" ] || { echo "FAIL  $1: exit $rc, held '$held'"; exit 1; }
    echo "ok    $1: exit $rc, held '$held'"
}
good="ok    act                payload 200 0123456789ab"
dead="FAIL  zed                payload unreachable: https://example.invalid/zed"
hash="FAIL  act                pinned hash is '', not a SHA-256"
ends "good payloads" 0 "" 0 "$good"
ends "a dead payload" 75 zed 0 "$good" "$dead"
ends "a dead payload and a bad hash" 1 "" 0 "$hash" "$dead"
ends "a dead payload in a bad repository" 1 "" 1 "$dead"
