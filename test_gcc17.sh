#!/bin/bash
# End-to-end check of the gcc-17 package in a clean container: it installs from
# the published repository (or from out/ with --local, the gate before publish)
# and the compiler it installs actually compiles.
# The distro-precedence behaviour this file used to verify here against a
# stand-in repository (handover on upgrade, pin-flip-to-600 control) moved to
# test_precedence.sh, which runs it against a locally built repository over
# three fixtures with exact remove/keep assertions. What remains unique here
# is the PUBLISHED path: the released bootstrap deb and its byte-pinned
# upgrade path, and the payload's compile battery — neither reproducible
# offline.
set -euo pipefail

engine=$(command -v podman || command -v docker) || {
    echo "FAIL  no podman or docker; this check cannot run"; exit 1; }
root=$(cd "$(dirname "$0")" && pwd)

# --local runs before publish, against out/ over file://. It is the testing
# migration of Debian: a gcc-17 nightly that fails here never goes live.
# Without it, the run checks the published repository after publish.
local=
mounts=(-v "$root/ldd_sweep.sh:/ldd-sweep:ro")
if [ "${1:-}" = --local ]; then
    local=1
    mounts+=(-v "$root/out:/repo:ro")
    boot=$(cd "$root/out" && ls diamondinoia-apt_*.deb) || boot=
    boot=${boot:+file:///repo/$boot}
else
    repo=${1:-DiamonDinoia/apt}
    boot=$(gh release view repo --repo "$repo" --json assets \
           -q '.assets[] | select(.name|startswith("diamondinoia-apt_")) | .url')
fi
[ -n "$boot" ] || { echo "FAIL  no bootstrap package to install"; exit 1; }
echo "bootstrap: $boot"

# The links come from the merged spec the build serves (S3: dump-spec; S5 owns
# this file's outcome), so the test cannot drift from the package: a tool the
# bundle drops is a tool missed here. Names and targets are read separately
# because the checks below need both and must not assume the one can be
# derived from the other.
IFS=$'\t' read -r links targets < <(python3 -c "
import json, subprocess
s = json.loads(subprocess.run(['python3', 'build.py', '--dump-spec'],
               capture_output=True, text=True, check=True).stdout)
links = s['bundles']['gcc-17']['links']
print(' '.join(links) + chr(9) + ' '.join(t.split('/')[-1] for t in links.values()))")

"$engine" run --rm -i "${mounts[@]}" \
    debian:sid bash -s "$boot" "$links" "$targets" "$local" <<'INNER'
set -euo pipefail
boot=$1
links=$2
targets=$3
local=$4
# Before publish, the source reads out/ instead of the release.
to_local() { [ -z "$local" ] || sed -i 's|^URIs: .*|URIs: file:///repo/|' "$1"; }
fail() { echo "FAIL  $*"; exit 1; }
ok()   { echo "  ok   $*"; }

export DEBIAN_FRONTEND=noninteractive
apt-get -qq update
# --no-install-recommends on purpose: dpkg-dev recommends build-essential, and
# letting that in would install libc6-dev behind the package's back, so the
# compile below would pass whether or not gcc-17 declares what it needs.
apt-get -qq install -y --no-install-recommends \
    curl ca-certificates dpkg-dev python3-minimal >/dev/null

echo "== bootstrap package installs the key, the source and the pin"
curl -fsSL "$boot" -o /tmp/boot.deb --retry 8 --retry-all-errors

# The route a user is on: an older bootstrap already installed, reached only by
# `apt upgrade`. Installing /tmp/boot.deb by path skips version comparison, so
# it cannot see a republished package that kept its version, which is exactly
# how a corrected pin once reached nobody. The stand-in for that older package
# is this one with the gcc-17 stanza taken out and the serial dropped to 0.
new_v=$(dpkg-deb -f /tmp/boot.deb Version)
dpkg-deb -R /tmp/boot.deb /tmp/stale
python3 - <<'STALE'
import re, pathlib
pin = pathlib.Path("/tmp/stale/etc/apt/preferences.d/diamondinoia")
# S3 note (S5 owns this file): the 100 stanza may be the compiler-namespace
# glob form (Package: gcc-* clang-*) instead of an enumerated gcc-17 stanza;
# the stale stand-in drops the whole 100 stanza either way.
pin.write_text(re.sub(r"\nPackage: [^\n]*\nPin: release l=diamondinoia\nPin-Priority: 100\n", "", pin.read_text()))
ctl = pathlib.Path("/tmp/stale/DEBIAN/control")
ctl.write_text(re.sub(r"^Version: 1\.\d+", "Version: 1.0", ctl.read_text(), flags=re.M))
STALE
to_local /tmp/stale/etc/apt/sources.list.d/diamondinoia.sources
dpkg-deb --build /tmp/stale /tmp/stale.deb >/dev/null
apt-get -qq install -y /tmp/stale.deb >/dev/null
apt-get -qq update

# Reproduce the reported failure first, or the upgrade below proves nothing:
# without the 100 stanza, the -1 catch-all vetoes the nightly. Debian sid ships
# its own gcc-17 since 17-20261212-1 (issue 13), so a candidate of "(none)"
# can no longer be the signal: the check reads the nightly's own priority.
# A simulated install cannot be the signal either: apt installs a -1 version
# when the request names it (gcc-17=VERSION), so only the policy table shows
# the veto. madison lists every version in the sources, a vetoed one included.
nightly=$(apt-cache madison gcc-17 | awk '$3 ~ /^17~trunk[0-9]{8}$/ {print $3; exit}')
[ -n "$nightly" ] || fail "no source lists a 17~trunkYYYYMMDD gcc-17"
prio() { apt-cache policy gcc-17 | awk -v v="$nightly" '$1 == v {print $2; exit}'; }
[ "$(prio)" = -1 ] ||
    fail "the stale pin should veto gcc-17 $nightly at -1, got '$(prio)'"
ok "control: the stale pin vetoes gcc-17 $nightly at -1"

apt-get -qq install -y --only-upgrade diamondinoia-apt >/dev/null
have=$(dpkg-query -W -f '${Version}' diamondinoia-apt)
[ "$have" = "$new_v" ] ||
    fail "apt upgrade left diamondinoia-apt at $have, not $new_v"
ok "apt upgrade moves the bootstrap 1.0 -> $new_v"
to_local /etc/apt/sources.list.d/diamondinoia.sources
apt-get -qq update
# Every check below reads a captured string rather than piping into `grep -q`.
# Under `pipefail` a `grep -q` that exits on the first match sends SIGPIPE to
# the producer, and the pipeline then reports 141 even though the match was
# found, which turns a pass into a failure.
# (S3 touch, S5 owns the file: the 100 stanza may name a gcc-*/clang-* glob —
# membership of gcc-17 is a glob match, not a stanza name.)
pin=$(cat /etc/apt/preferences.d/diamondinoia)
python3 - "$pin" <<'PIN' ||
import fnmatch, re, sys
m = re.search(r"Package: ([^\n]*)\nPin: release l=diamondinoia\nPin-Priority: 100",
              sys.argv[1])
sys.exit(0 if m and any(fnmatch.fnmatchcase("gcc-17", t) for t in m.group(1).split())
         else 1)
PIN
    fail "gcc-17 is not pinned at 100:$(printf '\n%s' "$pin")"
ok "pinned at 100"
apt-get -qq update

# The 100 pin defers to the distribution: Debian's gcc-17 is the candidate
# when sid ships one, the nightly only when it does not.
echo "== gcc-17 defers to Debian's own package, the nightly otherwise"
apt-cache policy gcc-17
[ "$(prio)" = 100 ] || fail "apt holds gcc-17 $nightly at '$(prio)', not 100"
ok "apt holds gcc-17 $nightly at 100"
cand=$(apt-cache policy gcc-17 | sed -n 's/^ *Candidate: //p')
debian=$(apt-cache madison gcc-17 | awk '$3 !~ /^17~trunk/ {print $3; exit}')
[ "$cand" = "${debian:-$nightly}" ] ||
    fail "candidate is '$cand', not '${debian:-$nightly}'"
ok "candidate is $cand"

echo "== install the nightly, with signature verification left on"
apt-get install -y gcc-17="$nightly"
# A symlink on PATH proves only that a name exists. Running each one proves
# the target behind it is present and can start, which is what catches a tool
# the payload dropped or one that cannot find its own runtime.
for c in gcc-17 $links; do
    command -v "$c" >/dev/null || fail "$c is not on PATH"
    "$c" --version >/dev/null 2>&1 || fail "$c is on PATH but exits non-zero"
done
ok "gcc-17 and all $(wc -w <<<"$links") linked tools run"

# Every executable the payload ships is either linked onto PATH or excluded for
# a stated reason, so a front end a future payload adds fails here instead of
# going unnoticed. Excluded: the bundled binutils and gprofng, which the driver
# finds itself and which Debian's gcc-13 through gcc-16 do not put on PATH
# either; the x86_64-linux-gnu-* aliases, which carry no version suffix in the
# payload, so linking them would invent a name no current Debian gcc-NN ships
# (gcc-12 shipped eight of them, gcc-13 onwards ship none); c++, which has no
# -NN spelling in Debian; go and gofmt, which cannot start; and gcobc, a shell
# shim that finds gcobol through $0, so a /usr/bin symlink makes it exec the
# absolute /usr/bin/gcobol and exit 127.
skip='^(x86_64-linux-gnu-.*|go|gofmt|c\+\+|gcobc|addr2line|ar|as|c\+\+filt|elfedit'
skip+='|gp-.*|gprof|gprofng.*|ld|ld\.bfd|nm|objcopy|objdump|ranlib|readelf'
skip+='|size|strings|strip)$'
linked=$(printf '%s\n' gcc $targets | sort)
present=$(for b in /opt/gcc-17/bin/*; do n=${b##*/}
              [[ $n =~ $skip ]] || printf '%s\n' "$n"; done | sort)
extra=$(comm -13 <(printf '%s\n' "$linked") <(printf '%s\n' "$present"))
[ -z "$extra" ] || fail "the payload ships tools that are neither linked nor
    excluded, so the build's link table is behind it:$(printf '\n  %s' $extra)"
ok "all $(wc -l <<<"$present") tools in the payload are linked or excluded"

# Control: a name the payload does not ship must come out of the same
# comparison, or an empty result above means only that the comparison is broken.
[ "$(comm -13 <(printf '%s\n' "$linked") \
              <(printf '%s\n' "$present" ; echo zz-new-frontend))" = zz-new-frontend ] ||
    fail "control: an unlinked tool did not show up, so the check above is blind"
ok "control: an unlinked tool is reported"

# A tool that starts is not a tool that links. libgcobol.so needs libxml2, which
# no --version call touches, so gcobol-17 died at link time in a container
# holding only what this package declares. The sweep therefore covers the whole
# payload: libexec holds the binaries gccgo invokes for cgo, and nothing on
# PATH would have shown them.
# ldd_sweep.sh states the model: a payload shared object resolves with its
# own directory first, as the documented -Wl,-rpath makes it.
missing=$(/ldd-sweep /opt/gcc-17) || fail "the ldd sweep did not finish"

# One class is accepted: go, gofmt and the binaries gccgo runs for cgo are
# built against the payload's own libgo with no rpath to it, and a trunk
# snapshot bumps that soname on its own schedule, so the pattern floats.
# None is linked onto PATH and cgo does not work. Everything else has to
# resolve against what this package declares.
other=$(grep -vP '\tlibgo\.so\.\d+$' <<<"$missing") || other=
[ -z "$other" ] || fail "unresolved shared libraries:"$'\n'"$(sed 's/^/  /' <<<"$other")"
ok "every payload object resolves apart from the Go helpers"

# Control: those Go helpers are permanently unresolvable, so a sweep that
# stops reporting them has stopped working. Only zero fails: the count and
# the soname move with the daily snapshot, the tripwire is the class going
# silent. It runs on the same find and the same loop as the check above,
# not on a separate call.
n=$(grep -cP '\tlibgo\.so\.\d+$' <<<"$missing") || n=0
[ "$n" -ge 1 ] ||
    fail "control: the sweep reports no Go helpers, so it can no longer see them"
ok "control: the sweep still reports $n unresolvable Go helpers"

echo "== the compiler reports the major the package is named for"
gcc-17 --version | sed -n 1p
dv=$(gcc-17 -dumpversion)
[[ $dv == 17.* ]] || fail "gcc-17 -dumpversion is $dv, not 17.x"
ok "-dumpversion is $(gcc-17 -dumpversion)"

echo "== it compiles and the program produces the right answer"
# The README's static route. std::to_string reaches __gcc_ltoa, which trunk
# 20261219 added to libgcc_s under GCC_17.0.0: with -static-libstdc++ alone the
# binary needs that node from sid's libgcc_s and does not start (issue 17).
cat > /tmp/t.cpp <<'CPP'
#include <cstdio>
#include <numeric>
#include <string>
#include <vector>
constexpr int sum(int n) { std::vector<int> v(n); std::iota(v.begin(), v.end(), 1);
                           return std::accumulate(v.begin(), v.end(), 0); }
static_assert(sum(100) == 5050, "constexpr vector is broken");
int main() { std::puts(std::to_string(long(sum(100))).c_str()); }
CPP
g++-17 -std=c++26 -O2 -o /tmp/t /tmp/t.cpp -static-libstdc++ -static-libgcc ||
    fail "g++-17 could not compile"
out=$(/tmp/t)
[ "$out" = 5050 ] || fail "program printed '$out', expected 5050"
ok "g++-17 -std=c++26 -static-libstdc++ -static-libgcc compiles and the binary prints 5050"

cat > /tmp/t.f90 <<'F90'
program p
  print '(I0)', sum([(i, i=1,100)])
end program p
F90
gfortran-17 -O2 -Wl,-rpath,/opt/gcc-17/lib64 -o /tmp/tf /tmp/t.f90 ||
    fail "gfortran-17 could not compile"
[ "$(/tmp/tf)" = 5050 ] || fail "fortran program printed '$(/tmp/tf)'"
ok "gfortran-17 with the documented -Wl,-rpath compiles and prints 5050"

# Every front end the payload ships that can compile a program today. gccrs
# refuses by design, "gccrs is not yet able to compile Rust code properly", and
# ga68 is left at the version check with it; both are still linked, so the loop
# above proves they start. Each language sums 1..100 so one expected string
# covers them all, and each links with the documented rpath because the runtime
# libraries live in the payload, not in Debian.
rp=-Wl,-rpath,/opt/gcc-17/lib64
mkdir -p /tmp/lang && cd /tmp/lang

cat > h.adb <<'ADA'
with Ada.Text_IO;
procedure H is
   S : Integer := 0;
begin
   for I in 1 .. 100 loop S := S + I; end loop;
   Ada.Text_IO.Put_Line (Integer'Image (S));
end H;
ADA
cat > h.d <<'D'
import std.stdio;
void main() { int s = 0; foreach (i; 1 .. 101) s += i; writeln(s); }
D
cat > h.mod <<'MOD'
MODULE h ;
FROM StrIO IMPORT WriteLn ;
FROM NumberIO IMPORT WriteCard ;
VAR s, i: CARDINAL ;
BEGIN
   s := 0 ;
   FOR i := 1 TO 100 DO s := s + i END ;
   WriteCard(s, 0) ; WriteLn
END h.
MOD
cat > h.go <<'GO'
package main
import "fmt"
func main() { s := 0; for i := 1; i <= 100; i++ { s += i }; fmt.Println(s) }
GO
cat > h.cob <<'COB'
       IDENTIFICATION DIVISION.
       PROGRAM-ID. H.
       DATA DIVISION.
       WORKING-STORAGE SECTION.
       01 S PIC 9(5) VALUE 0.
       01 I PIC 9(5).
       PROCEDURE DIVISION.
           PERFORM VARYING I FROM 1 BY 1 UNTIL I > 100
               COMPUTE S = S + I
           END-PERFORM
           DISPLAY S
           STOP RUN.
COB

# Ada is the odd one: gnatmake drives the whole chain, so the linker flag has
# to be passed through to it rather than given to a compiler driver.
gnatmake-17 -q h.adb -bargs -largs "$rp" || fail "gnatmake-17 could not build h.adb"
gdc-17    -o hd h.d   "$rp" || fail "gdc-17 could not compile h.d"
gm2-17    -o hm h.mod "$rp" || fail "gm2-17 could not compile h.mod"
gccgo-17  -o hg h.go  "$rp" || fail "gccgo-17 could not compile h.go"
gcobol-17 -o hc h.cob "$rp" || fail "gcobol-17 could not compile h.cob"

for pair in "./h Ada 5050" "./hd D 5050" "./hm Modula-2 5050" \
            "./hg Go 5050" "./hc COBOL 05050"; do
    set -- $pair
    out=$("$1" 2>&1 | tr -d ' ')
    [ "$out" = "$3" ] || fail "$2 printed '$out', expected '$3'"
done
ok "Ada, D, Modula-2, Go and COBOL each compile and print the sum"
cd /

# A symlink on PATH proves nothing about the tool behind it, so each one has
# to produce its own output from a real input.
cat > /tmp/cov.c <<'C'
#include <stdio.h>
int main(void) {
    int sum = 0;
    for (int i = 1; i <= 100; ++i)
        sum += i;
    printf("%d\n", sum);
    return 0;
}
C
cd /tmp
gcc-17 -O0 --coverage -o cov cov.c
[ "$(./cov)" = 5050 ] || fail "the instrumented program printed the wrong sum"
gcov-17 cov.gcno >/dev/null
cov=$(awk -F: '$2 + 0 == 5 { gsub(/ /, "", $1); print $1 }' /tmp/cov.c.gcov)
[ "$cov" = 100 ] ||
    fail "gcov-17 counted '$cov' executions of the loop body, expected 100"
ok "gcov-17 counts the loop body 100 times"

gcc-17 -O2 -flto -c -o /tmp/lto.o /tmp/cov.c
syms=$(lto-dump-17 -list /tmp/lto.o)
grep -w main <<<"$syms" >/dev/null ||
    fail "lto-dump-17 did not list main:$(printf '\n%s' "$syms")"
ok "lto-dump-17 lists main out of an LTO object"

echo "== control: a program that must not compile does not"
echo 'int main(){ return undefined_symbol_xyz(); }' > /tmp/bad.c
gcc-17 -Werror=implicit-function-declaration -o /tmp/bad /tmp/bad.c 2>/dev/null &&
    fail "the compiler accepted an undeclared function; earlier successes prove nothing"
ok "an invalid program is rejected, so the successes above are real"

echo
echo "ALLPASS"
INNER
