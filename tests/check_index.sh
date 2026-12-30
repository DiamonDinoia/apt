#!/bin/bash
# check_index.sh turns red on each planted fault and on a selection that matches
# no package. It warns of a planted fault in the package of another publisher.
set -euo pipefail

root=$(dirname "$(dirname "$(realpath "$0")")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
plant() {             # NAME VERSION DEPENDS
    mkdir -p "$tmp/$1/DEBIAN"
    printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: control\nDepends: %s\nDescription: control\n' \
        "$@" > "$tmp/$1/DEBIAN/control"
    dpkg-deb --root-owner-group -b "$tmp/$1" "$tmp/$1.deb" >/dev/null
    { cat "$tmp/$1/DEBIAN/control"
      printf 'Filename: ./%s.deb\nSize: %s\nSHA256: %s\n\n' "$1" "$(stat -c %s "$tmp/$1.deb")" \
          "$(sha256sum "$tmp/$1.deb" | cut -d' ' -f1)"; } >> "$tmp/Packages"
}
plant planted-good 1 libc6
plant planted-missing 1 no-such-package
plant planted-gone 1 libc6
rm "$tmp/planted-gone.deb"
plant planted-unpinned 1 libc6
plant upstream 1 no-such-package            # not selected: the package of another publisher
plant planted-transition 1 upstream
for n in 14 15 16 17 18; do plant "gcc-$n" 99 libc6; done
printf 'Package: planted-unpinned\nPin: release *\nPin-Priority: -1\n' > "$tmp/preferences"
chmod 755 "$tmp"      # apt reads the repository as the user _apt

run() {               # LABEL EXIT REGEX WANTED-LINE...
    local label=$1 want=$2 regex=$3 rc=0 line
    shift 3
    EXTRA=$tmp "$root/check_index.sh" sid "$regex" > "$tmp/log" 2>&1 || rc=$?
    for line in "$@"; do
        grep -E "$line" "$tmp/log" >/dev/null || rc="$rc, no line '$line'"
    done
    ! grep 'planted-good' "$tmp/log" >/dev/null || rc="$rc, planted-good is bad"
    [ "$rc" = "$want" ] ||
        { echo "FAIL  $label: got '$rc', want '$want'"; cat "$tmp/log"; exit 1; }
    echo "ok    $label: exit $rc"
    grep -E '^(FAIL|WARN)|packages,' "$tmp/log" | sed 's/^/      /'
}
run "planted faults" 1 'planted-.*|gcc-1[4-8]' \
    '^FAIL  planted-missing: .*no-such-package' '^FAIL  planted-gone: ' \
    '^FAIL  planted-unpinned: apt does not choose' '^WARN  planted-transition: ' \
    '^FAIL  gcc-1[4-8]: this repository shadows Debian'
run "a transition only" 0 'planted-(good|transition)|clang-[0-9]+' '^WARN  planted-transition: '
run "an empty selection" 2 'no-such-name' '^FAIL  no published package matches'
