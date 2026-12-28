#!/bin/bash
# apt_install.sh --update tries again after a failed update, passes its options
# on, and fails when each try fails. apt-get and sleep are stand-ins.
set -euo pipefail

root=$(dirname "$(dirname "$(realpath "$0")")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/apt-get" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS"
[ "$(wc -l < "$CALLS")" -gt "$BAD" ]
SH
ln -s /bin/true "$tmp/sleep"
chmod +x "$tmp/apt-get"

check() {  # FAILED_UPDATES EXIT CALLS
    local rc=0
    : > "$tmp/calls"
    CALLS=$tmp/calls BAD=$1 PATH=$tmp:$PATH "$root/apt_install.sh" --update -o A=b 2>/dev/null || rc=$?
    [ "$rc $(grep -cx 'update -qq -o A=b' "$tmp/calls")" = "$2 $3" ] ||
        { echo "FAIL  $1 failed updates: exit $rc, calls:"; cat "$tmp/calls"; exit 1; }
    echo "ok    $1 failed updates: exit $rc after $3 calls"
}
check 0 0 1
check 1 0 2
check 99 1 5
