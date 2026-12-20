#!/bin/bash
# The ldd sweep of a payload tree, shared by test_gcc17.sh and
# test_compilers.sh. It prints one "relpath<TAB>need" line for each need the
# loader cannot supply. A need is a soname, or soname@VERSION when the library
# is there but lacks a symbol version node, or !ldd... when the loader failed.
#
# A shared object of the payload is part of its runtime. Programs that the
# bundle builds load that runtime as one set, from its own directory: the
# bundled ld writes the -Wl,-rpath as DT_RPATH, and DT_RPATH also covers the
# dependencies of the libraries. So a shared object resolves with its own
# directory first. Debian's runtime cannot replace a sibling: gcc trunk 20261219
# added GCC_17.0.0 to libgcc_s, and sid's libgcc-s1 16.2 does not have it
# (issue 17). An executable resolves from its own RPATH and the system only.
#
# Usage: ldd_sweep.sh PREFIX   (in a container; exits 1 if the sweep is cut short)
set -uo pipefail

parse() {   # ldd output on stdin; one need per line
    sed -nE -e 's/^\s*(\S+) => not found$/\1/p' \
            -e "s/^[^:]+: (\S*\/)?([^/ ]+): version \`([^']+)' not found .*/\2@\3/p"
}

# Control, on each run: real ldd output for both line shapes (gcc-17 trunk
# 20261219 on sid) has to give exactly these two needs, or the parser is blind.
got=$(parse <<'LDD'
/opt/gcc-17/lib64/libasan.so.8.0.0: /usr/lib/x86_64-linux-gnu/libgcc_s.so.1: version `GCC_17.0.0' not found (required by /opt/gcc-17/lib64/libasan.so.8.0.0)
	libgcc_s.so.1 => /usr/lib/x86_64-linux-gnu/libgcc_s.so.1 (0x00007f32be1c1000)
	libgo.so.26 => not found
	libc.so.6 => /usr/lib/x86_64-linux-gnu/libc.so.6 (0x00007fdcfb792000)
LDD
)
[ "$got" = $'libgcc_s.so.1@GCC_17.0.0\nlibgo.so.26' ] ||
    { echo "ldd_sweep: control: the parser read '$got'" >&2; exit 1; }

# ldd exits 1 with "\tnot a dynamic executable" when ld.so --verify refuses the
# file: a script, a static object or a target-arch object, which dpkg-shlibdeps
# skips too. Any other failure is the loader's. A truncated dependency makes ldd
# exit 1 and print nothing (debian:sid, 2026-12-19), so the status decides.
failed() {  # $1: ldd status, stdin: its stderr; prints one need or nothing
    local err; err=$(cat)
    [ "$1" -eq 0 ] || [ "$err" = $'\tnot a dynamic executable' ] ||
        echo "!ldd exit $1${err:+: ${err%%$'\n'*}}"
}
# Control, one arm per outcome.
got=$(failed 0 </dev/null; failed 1 <<<$'\tnot a dynamic executable'
      failed 1 </dev/null; failed 1 <<<'ldd: error: you do not have read permission for x')
[ "$got" = $'!ldd exit 1\n!ldd exit 1: ldd: error: you do not have read permission for x' ] ||
    { echo "ldd_sweep: control: the failure check read '$got'" >&2; exit 1; }

prefix=$1
out=$(mktemp)
err=$(mktemp)
total=$(find "$prefix" -type f \( -perm -u+x -o -name '*.so*' \) -printf x | wc -c)
seen=0
# ldd gets dead stdin, so it cannot read the find stream. seen == total then
# makes a cut-short loop loud.
while IFS= read -r -d '' f; do
    seen=$((seen + 1))
    case ${f##*/} in
        *.so | *.so.*) r=$(LD_LIBRARY_PATH=${f%/*} ldd "$f" </dev/null 2>"$err") ;;
        *)             r=$(ldd "$f" </dev/null 2>"$err") ;;
    esac
    rc=$?
    { parse <<<"$r"; failed "$rc" <"$err"; } | sed "s|^|${f#"$prefix"/}\t|" >>"$out"
done < <(find "$prefix" -type f \( -perm -u+x -o -name '*.so*' \) -print0)
sort -u "$out"
rm -f "$out" "$err"
# A sweep that saw nothing proves nothing: find itself can fail to start.
[ "$total" -gt 0 ] && [ "$seen" -eq "$total" ] ||
    { echo "ldd_sweep: covered $seen of $total paths under $prefix" >&2; exit 1; }
