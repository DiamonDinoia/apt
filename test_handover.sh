#!/bin/bash
# One real handover of a cross gcc, a native gcc and a clang, each in a clean sid
# container: the published package of this repository, then the Debian package of
# the same name. apt and dpkg decide.
set -uo pipefail

engine=$(command -v podman || command -v docker) || {
    echo "FAIL  no podman or docker; this check cannot run"; exit 1; }
root=$(cd "$(dirname "$0")" && pwd)

# N is the series. NEIGHBOUR is a Debian package with the command
# NEIGHBOUR-COMMAND, which our bundle can also have. DEPENDENT is a Debian package
# that needs Debian's own PACKAGE.
handover() {          # PACKAGE COMMAND NEIGHBOUR NEIGHBOUR-COMMAND DEPENDENT
"$engine" run --rm -i -e DEBIAN_FRONTEND=noninteractive \
    -v "$root/apt_install.sh:/apt-install:ro" debian:sid bash -s "$@" <<'INNER'
set -euo pipefail
p=$1
bad() { echo "FAIL  $p: $*"; exit 1; }
install() { apt-get -qq install -y --no-install-recommends "$@" </dev/null >/dev/null; }
origin() { apt-cache policy "$p" | awk '/^ \*\*\*/{getline; print $2}'; }
compiles() { echo 'int f(void){return 1;}' | "$c" -c -xc - -o /tmp/a.o; }

/apt-install --update
install ca-certificates
echo "deb [trusted=yes] https://github.com/DiamonDinoia/apt/releases/download/repo ./" \
    > /etc/apt/sources.list.d/first.list
/apt-install --update
install diamondinoia-apt
rm /etc/apt/sources.list.d/first.list
/apt-install --update

# The oldest series that both have, because the newest can be in a transition.
n=
for name in $(apt-cache search -n "^${p/N/[0-9]+}\$" | cut -d' ' -f1 | sort -V); do
    from=$(apt-cache madison "$name")
    [[ $from != *DiamonDinoia* || $from != *deb.debian.org* ]] ||
        { n=$(grep -oE '[0-9]+' <<<"$name" | head -n 1); break; }
done
[ -n "$n" ] || bad "no series is in this repository and in Debian"
set -- "${@/N/$n}"
p=$1 c=$2 neighbour=$3 command=$4 dependent=$5
ours=$(apt-cache madison "$p" | awk '/DiamonDinoia/{print $3; exit}')
cand=$(apt-cache policy "$p" | sed -n 's/^  Candidate: //p')
[ "$cand" != "$ours" ] || bad "ours shadows Debian"
install "$neighbour" || bad "Debian's $neighbour does not install"
install "$p=$ours" || bad "ours does not install"
[[ $(origin) == *DiamonDinoia* && $(readlink -e "/usr/bin/$c") == /opt/* ]] ||
    bad "ours is not in use after its install"
[[ $(readlink -e "/usr/bin/$command") != /opt/* ]] || bad "ours took a command of $neighbour"
compiles || bad "ours does not compile"
apt-get -s install "$dependent" | grep "^Inst $p .* Debian:" >/dev/null ||
    bad "Debian's $dependent does not replace ours"
apt-get -qq upgrade -y --with-new-pkgs </dev/null >/dev/null || bad "apt upgrade fails"
[[ $(origin) == *debian* && $(readlink -e "/usr/bin/$c") == /usr/* ]] ||
    bad "apt upgrade does not hand over to Debian"
compiles || bad "Debian's does not compile"
[ -z "$(dpkg --audit)" ] && ! compgen -G "/opt/$p*" >/dev/null ||
    bad "ours left files or a broken state"
echo "ok    $p $ours -> $(dpkg-query -W -f '${Version}' "$p")"
INNER
}

rc=0
t=arm-linux-gnueabihf
handover "gcc-N-$t" "$t-gcc-N" "cpp-N-$t" "$t-cpp-N" "g++-N-$t" || rc=1
handover gcc-N gcc-N cpp-N cpp-N g++-N || rc=1
handover clang-N clang-N clang-format-N clang-format-N clang-tools-N || rc=1
exit $rc
