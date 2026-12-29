#!/bin/bash
# apt_install.sh --update tries again after a failed update. When each try fails,
# it disables the third-party sources that are down, and tells the next container.
# apt-get and sleep are stand-ins.
set -euo pipefail

root=$(dirname "$(dirname "$(realpath "$0")")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# An update fails while a source it reads is in $BAD, and for the first $FAILS calls.
cat > "$tmp/apt-get" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS"
[ "$(wc -l < "$CALLS")" -gt "$FAILS" ] || exit 100
one=$(sed -n 's/.*SourceList=\([^ ]*\).*/\1/p' <<<"$*")
for src in ${one:-"$SOURCES"/*.sources}; do
    [[ " $BAD " != *" $(basename "$src" .sources) "* ]] || exit 100
done
SH
ln -s /bin/true "$tmp/sleep"
chmod +x "$tmp/apt-get"

check() {  # LABEL FAILS BAD EXIT CALLS DISABLED [KEEP_DOWN]
    local rc=0 got
    [ -n "${7:-}" ] || rm -rf "$tmp/down"
    rm -rf "$tmp/sources"; mkdir -p "$tmp/sources" "$tmp/down"
    touch "$tmp"/sources/{brave,cursor,debian,diamondinoia}.sources
    : > "$tmp/calls"
    CALLS=$tmp/calls FAILS=$2 BAD=$3 SOURCES=$tmp/sources DOWN=$tmp/down PATH=$tmp:$PATH \
        "$root/apt_install.sh" --update >/dev/null 2>&1 || rc=$?
    got="$rc $(grep -c '^update -qq -o APT::Update::Error-Mode=any' "$tmp/calls")"
    got+=" $(cd "$tmp/sources" && ls | sed -n 's/\.sources\.disabled$//p' | xargs)"
    got+=" / $(ls "$tmp/down" | sed 's/\.sources$//' | xargs)"
    [ "$got" = "$4 $5 $6 / $6" ] ||
        { echo "FAIL  $1: got '$got', want '$4 $5 $6 / $6', calls:"; cat "$tmp/calls"; exit 1; }
    echo "ok    $1: exit $rc after $5 calls, disabled: ${6:-none}"
}
check "no fault" 0 "" 0 1 ""
check "a short fault" 1 "" 0 2 ""
check "one vendor is down" 0 cursor 0 8 cursor
check "the next container knows it" 0 cursor 0 1 cursor keep
check "two vendors are down" 0 "brave cursor" 0 8 "brave cursor"
check "Debian is down" 0 debian 1 8 ""
check "our own source is bad" 0 diamondinoia 1 8 ""
