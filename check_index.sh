#!/bin/bash
# Check of the published index, in a clean container per suite: apt can install
# and download each published package, apt chooses it by its name, and Debian
# wins a compiler name that it has. apt decides. The installation is a
# simulation, because the payload of a compiler comes in its postinst.
#
# Usage: ./check_index.sh [SUITE NAME-REGEX]
#        (default: every package on sid, the compilers on trixie)
# EXTRA=DIR adds the flat repository DIR with its apt preferences, for the
# controls.
#
# WARN: a dependency of a Debian or Juno package is missing, or Juno is down.
# Exit 1: a bad package. Exit 2: the check could not run.
set -uo pipefail

engine=$(command -v podman || command -v docker) || {
  echo "FAIL  no podman or docker; this check cannot run"; exit 2; }
root=$(cd "$(dirname "$0")" && pwd)

check() {             # SUITE NAME-REGEX
  echo "==> $1: $2"
  "$engine" run --rm -i -e DEBIAN_FRONTEND=noninteractive \
    -v "$root/apt_install.sh:/apt-install:ro" ${EXTRA:+-v "$EXTRA:/extra:ro"} \
    "debian:$1" bash -s "$2" <<'INNER'
set -uo pipefail
die() { echo "FAIL  $*"; exit 2; }
update() { /apt-install --update || die "apt-get update"; }
install() { apt-get -qq install -y --no-install-recommends "$@" </dev/null >/dev/null || die "install $*"; }
lists=/var/lib/apt/lists

rm /etc/apt/apt.conf.d/docker-gzip-indexes      # awk reads the lists below
# rar, unrar and hfsprogs are in non-free.
sed -i 's/^Components: main$/Components: main contrib non-free non-free-firmware/' \
    /etc/apt/sources.list.d/debian.sources
update
install ca-certificates
echo "deb [trusted=yes] https://github.com/DiamonDinoia/apt/releases/download/repo ./" \
    > /etc/apt/sources.list.d/first.list
update
install diamondinoia-apt diamondinoia-repo-juno
# Only Debian, this repository and Juno supply dependencies.
find /etc/apt/sources.list.d ! -name debian.sources ! -name diamondinoia.sources \
    ! -name '*juno*' -type f -delete
if [ -d /extra ]; then
    echo "deb [trusted=yes] file:/extra ./" > /etc/apt/sources.list.d/extra.list
    cp /extra/preferences /etc/apt/preferences.d/extra
fi
update

awk '/^Package:/{n=$2} /^Version:/{print n"="$2}' \
    $(ls $lists/*DiamonDinoia*_Packages $lists/_extra*_Packages 2>/dev/null) |
    grep -E "^($1)=" | sort > /tmp/all
[ -s /tmp/all ] || die "no published package matches $1"
cut -d= -f1 /tmp/all | sort -u > /tmp/names
names() { awk '/^Package:/{print $2}' "$@" | sort -u; }
names $lists/*debian*_Packages > /tmp/debian
names $lists/*DiamonDinoia*_Packages | sort -u - /tmp/names > /tmp/ours
export juno=$(ls $lists/*juno*_Packages 2>/dev/null)

one() {
    out=$({ apt-get -s install --no-install-recommends "$1" && apt-get -qq download "$1"; } 2>&1) && exit 0
    # apt names the end of the chain: "2. OWNER:amd64 Depends MISSING".
    read -r owner missing < <(grep -B 1 'none of the choices' <<<"$out" |
        sed -n 's/^ *[0-9]*\. \([^: ]*\):[^ ]* Depends \([^ ]*\).*/\1 \2/p')
    level=FAIL
    if [ -n "$owner" ]; then
        grep -qxF "$owner" /tmp/ours || level=WARN
        [ -n "$juno" ] || grep -qxF "$missing" /tmp/ours /tmp/debian || level=WARN
    fi
    echo "$level  ${1%%=*}: $(grep -E 'Depends|Breaks|Conflicts|^E: ' <<<"$out" | tail -n 1 |
        sed 's/^ *\([0-9]*\. \)\?//')"
}
export -f one
mkdir -m 777 /tmp/debs && cd /tmp/debs
xargs -P 4 -I{} bash -c 'one {}' < /tmp/all > /tmp/found || die "xargs"

grep -E '^(gcc|clang)-' /tmp/names | comm -12 - /tmp/debian > /tmp/both
[ -s /tmp/both ] || die "no compiler name is also in Debian: the precedence check is empty"
xargs apt-cache policy < /tmp/names |
    awk '/^[^ ]/{sub(/:$/, ""); n=$1} /^  Candidate:/{print n"="$2}' | sort |
    comm -12 - /tmp/all | cut -d= -f1 | sort > /tmp/chosen
comm -12 /tmp/both /tmp/chosen | sed 's/.*/FAIL  &: this repository shadows Debian/' >> /tmp/found
sort -u /tmp/debian /tmp/chosen | comm -23 /tmp/names - |
    sed 's/.*/FAIL  &: apt does not choose this repository/' >> /tmp/found

sort /tmp/found
bad=$(grep -c '^FAIL' /tmp/found)
echo "$(wc -l < /tmp/all) packages, $(wc -l < /tmp/both) names also in Debian, $bad bad"
[ "$bad" = 0 ]
INNER
}

if [[ $# -gt 0 ]]; then check "$1" "$2"; exit; fi
rc=0
check sid '.*' || rc=$?
check trixie '(gcc|clang)-.*' || rc=$?
exit $rc
