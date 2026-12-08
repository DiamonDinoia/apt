#!/bin/bash
# apt-get install for the test containers. It tells a sid transition apart from
# a defect in this repository.
#
# During a transition, Debian rebuilds a library under a new name. A Debian
# package that still depends on the old name then cannot be installed until
# Debian rebuilds that package too, which can take days. A package of this
# repository that depends on it fails to install, through no defect of its own.
#
# When the install fails, the packages apt could not satisfy come from its
# solver report. If each of them is a Debian package that Debian alone cannot
# install either, the script names them and exits 75. Any other failure exits 1,
# and so does a report the parser cannot read.
#
# Usage: apt_install.sh PKG...        (in a container, as root)
#        apt_install.sh --parse LOG   (prints the packages apt could not satisfy)
set -uo pipefail

# apt 3's solver ends its report on "N. X Depends Y" followed by this line.
parse() {
    grep -B1 'but none of the choices are installable' "$1" |
        sed -nE 's/^ *[0-9]+\. ([^ :]+)(:[^ ]+)? (Pre-?)?Depends .*/\1/p' | sort -u
}
if [ "${1:-}" = --parse ]; then parse "$2"; exit; fi

log=$(mktemp)
apt-get install -y --no-install-recommends "$@" >"$log" 2>&1
status=$?
cat "$log"
[ "$status" -eq 0 ] && exit 0

blockers=$(parse "$log")
[ -n "$blockers" ] || exit 1
# Debian alone: its own source file, no pins, and no cache built from the others.
debian=(-o Dir::Etc::SourceParts=/nonexistent
        -o Dir::Etc::SourceList=/etc/apt/sources.list.d/debian.sources
        -o Dir::Etc::PreferencesParts=/nonexistent
        -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=)
for p in $blockers; do
    mine=$(apt-cache policy "$p" | sed -n 's/^ *Candidate: //p')
    theirs=$(apt-cache "${debian[@]}" policy "$p" | sed -n 's/^ *Candidate: //p')
    # The candidate apt picked has to be Debian's, or the package is not Debian's.
    if [ -z "$theirs" ] || [ "$theirs" = '(none)' ] || [ "$mine" != "$theirs" ]; then
        exit 1
    fi
    if apt-get "${debian[@]}" -s install --no-install-recommends "$p" >/dev/null 2>&1; then
        exit 1
    fi
done
echo "BLOCKED  Debian sid cannot install $(echo $blockers) by itself"
exit 75
