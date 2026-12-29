#!/bin/bash
# End-to-end install of the built repository in a clean Debian sid container.
#
# test_repo.sh proves apt can read the index. This proves the packages work:
# the bootstrap package puts a usable source and key in place, apt verifies the
# signed index against that key, and every postinst downloads its payload, sees
# the hash match, and leaves the program on disk. A postinst that silently does
# nothing fails here and nowhere else. Passthrough packages are the named
# exception: the fork that builds them installs them in a container of its own.
#
# One container per package, never all of them at once. Installed together, a
# dependency one package declares satisfies another that forgot to, and the
# omission only surfaces on a user's machine. That is how the missing libc6-dev
# on gcc-17 survived a green run.
#
# Usage: ./test_install.sh [package ...]   (default: every package in the index)
#
# Exit 75: only packages failed, and install-failed.txt names them. Exit 1: a
# check of the repository itself failed.
#
# The repository must be signed, so a throwaway key is generated when GPG_KEY_ID
# is unset and the build is repeated with it.
set -uo pipefail

root=$(cd "$(dirname "$0")" && pwd)
repo=$root/out

engine=$(command -v podman || command -v docker) || {
  echo "FAIL  no podman or docker; this check cannot run"; exit 1; }

if [[ -z ${GPG_KEY_ID:-} ]]; then
  echo "==> GPG_KEY_ID unset, building with a throwaway key"
  gnupg=$(mktemp -d); chmod 700 "$gnupg"
  export GNUPGHOME=$gnupg
  gpg --batch --pinentry-mode loopback --passphrase '' \
      --quick-generate-key 'apt test <test@invalid>' rsa3072 sign never ||
    { echo "FAIL  key generation"; exit 1; }
  GPG_KEY_ID=$(gpg --list-secret-keys --with-colons | awk -F: '/^sec:/{print $5; exit}')
  export GPG_KEY_ID
  python3 "$root/build.py" >/dev/null || { echo "FAIL  build"; exit 1; }
fi

[[ -f $repo/InRelease ]] || { echo "FAIL  $repo is not signed"; exit 1; }

# A package that only a sid transition keeps from installing (apt_install.sh
# exits 75) is a warning, not a failure, when this build serves the bytes that
# are already published: those passed this test on an earlier night. New bytes
# have not, so for them the block stays a failure.
blocked() {           # $1: package name
  [[ -n ${published+x} ]] ||
    published=$(curl -fsSL --retry 8 https://github.com/DiamonDinoia/apt/releases/download/repo/Packages) ||
    published=
  local sha='/^Package: /{ n = $2 } n == p && /^SHA256: /{ print $2 }'
  local now; now=$(awk -v p="$1" "$sha" "$repo/Packages")
  if [[ -n $now && $now == "$(awk -v p="$1" "$sha" <<<"$published")" ]]; then
    echo "::warning::$1 is blocked by a Debian sid transition; the published deb is unchanged and stays"
  else
    echo "FAIL  $1 is blocked by a Debian sid transition and differs from the published deb"
    return 1
  fi
}
# Control: against a published index whose hash differs, a block is a failure.
first=$(awk '/^Package: /{ print $2; exit }' "$repo/Packages")
[[ -n $first ]] || { echo "FAIL  $repo/Packages names no package"; exit 1; }
if (published=$(printf 'Package: %s\nSHA256: 0\n' "$first"); blocked "$first" >/dev/null); then
  echo "FAIL  control: blocked() excused $first against a different published hash"; exit 1
fi
echo "ok    control: a blocked package with new bytes is a failure"

# Control: apt's report from the 2026-12-08 run, when sid could not install
# libonnxruntime1.23, has to name that package, or the guard excuses nothing.
got=$("$root/apt_install.sh" --parse "$root/tests/apt-sid-transition.log")
[[ $got == libonnxruntime1.23 ]] ||
  { echo "FAIL  apt_install.sh --parse read '$got' from the transition report"; exit 1; }
echo "ok    apt_install.sh --parse names libonnxruntime1.23 in the 2026-12-08 report"

# The merged spec is the single test interface: wrapper shapes and `with`,
# bundle markers (install == "bundle"), defer groups and repos all read here.
spec=$(mktemp)
down=$(mktemp -d)     # the third-party sources that are down (apt_install.sh)
trap 'rm -rf "$spec" "$down"; [ -n "${xserver:-}" ] && "$engine" rm -fv "$xserver" >/dev/null
      [ -n "${gnupg:-}" ] && rm -rf "$gnupg"' EXIT
python3 "$root/build.py" --dump-spec > "$spec"

if [[ $# -gt 0 ]]; then
  want="$*"
else
  # Default: every advertiseable package EXCEPT compiler bundles (heavy
  # payloads; S4/S5 own their container tests). A kept package's deb is the
  # old published copy whose pinned payload may be gone after an upstream
  # rename, so it is skipped here; the failure step after Publish reports it.
  want=$(python3 -c "import json, os
s = json.load(open('$spec'))
skip = set(open('$root/failed-packages.txt').read().split()) if os.path.exists('$root/failed-packages.txt') else set()
bundles = {n for n, b in s['bundles'].items() if b.get('install') == 'bundle'}
names = [l.split()[1] for l in open('$repo/Packages') if l.startswith('Package: ')]
print(' '.join(n for n in names if n != 'diamondinoia-apt' and n not in bundles and n not in skip))")
fi
# Passthrough packages need a different container than the wrapper flow. Their
# fork already proved the heavy install (a desktop stack's worth of Depends);
# what it cannot prove is the path a user takes through this repository: index,
# pin, apt's acquire of a '+'-name asset, and any source packages spec['with']
# names, installed the way a user would install them, which is also what makes
# juno-drivers' juno-info and check-battery Depends resolvable here. Each line
# is "pkg extra extra...".
mapfile -t passthrough < <(python3 -c "import json
s = json.load(open('$spec'))
for n, w in s['wrappers'].items():
    if w.get('install') == 'passthrough':
        print(n, ' '.join(w.get('with', [])))")
ptnames=
for line in "${passthrough[@]}"; do ptnames="$ptnames ${line%% *}"; done
wrappers=
for pkg in $want; do
  case "$ptnames " in *" $pkg "*) ;; *) wrappers="$wrappers $pkg" ;; esac
done
echo "==> installing:$wrappers"

# The source the bootstrap package installs points at GitHub, which does not yet
# hold this build. Only the URI is rewritten; Signed-By stays, so apt still
# verifies the index against the key the bootstrap package installed.
# Which packages defer to the distribution is a property of the merged spec:
# every catalog compiler bundle (emitted today or pending its mirror row —
# the pin covers the name either way) plus any wrapper marked defer_to_debian.
# The list must stay non-vacuous over compiler names, or the glob-stanza check
# in the container proves nothing.
defer=$(python3 -c "import json
s = json.load(open('$spec'))
out = [n for n, b in sorted(s['bundles'].items())
       if b.get('pin') == 'defer' and ' (trunk family)' not in n]
out += [n for n, w in s['wrappers'].items() if w.get('defer_to_debian')]
print(' '.join(out))")
defer_n=$(wc -w <<<"$defer")
case " $defer " in *gcc-*|*clang-*) ;; *) echo "FAIL  defer list lost its compiler names"; exit 1;; esac
if [ "$defer_n" -lt 9 ]; then
  echo "FAIL  defer list covers $defer_n names, expected >= 9 compiler names"; exit 1
fi

# apt names a list file after the URI, with '_' escaped as %5f and '/' turned
# into '_', and inserts dists/<suite> for anything that is not a flat
# repository. Naming every file a source must produce catches a source that
# quietly loses one of its suites, which llvm has five of; grepping for the
# host cannot tell one suite from five.
indices() {           # $1: one repo name, or empty for every carried source
    python3 -c "import json, re, sys
want = sys.argv[1]
out = []
for name, r in json.load(open('$spec'))['repos'].items():
    if not ((name == want) if want else not r.get('separate')):
        continue
    for uri in r['uris'].split():
        path = re.sub(r'^https?://', '', uri).rstrip('/')
        path = path.replace('_', '%5f').replace('/', '_')
        for suite in r['suites'].split():
            out.append(path + ('_InRelease' if suite == '/'
                               else f'_dists_{suite}_InRelease'))
print(' '.join(out))" "$1"
}

echo "==> repository checks"
"$engine" run --rm -i -e DEBIAN_FRONTEND=noninteractive -v "$repo:/repo:ro" -v "$root/apt_install.sh:/apt-install:ro" -v "$down:/down" -e "DEFER=$defer" -e "PT=$ptnames" \
    -e "INDICES=$(indices '')" debian:sid \
    bash -eo pipefail -s <<'SCRIPT'
rc=0
apt-get update -qq
apt-get install -y --no-install-recommends /repo/diamondinoia-apt_*.deb
apt-get install -y --no-install-recommends curl

test -s /etc/apt/keyrings/diamondinoia.gpg
grep '^Pin-Priority: 600' /etc/apt/preferences.d/diamondinoia >/dev/null

# Our own source names GitHub, which does not hold this build and whose index is
# signed by the published key rather than the one this build shipped. Pointing
# it at the local tree, exactly as the per-package containers do, puts it under
# the strict update below instead of leaving it a permanent warning.
sed -i 's|^URIs: .*|URIs: file:///repo/|' /etc/apt/sources.list.d/diamondinoia.sources

# The bootstrap also carries third-party sources. A key that no longer matches
# the repository signing it makes apt refuse that source, which then counts as
# down. The list file is the evidence that the source was fetched, not merely
# that the update as a whole survived.
/apt-install --update
for f in $INDICES; do
    if [ -s "/var/lib/apt/lists/$f" ]; then
        echo "ok    ${f%_InRelease} verifies against the shipped key"
    elif [ -n "$(ls /down)" ]; then
        echo "DOWN  no index at /var/lib/apt/lists/$f"
    else
        echo "FAIL  no index at /var/lib/apt/lists/$f"; rc=1
    fi
done

# Positive control for the loop above: a strict update has to reject a source
# whose key is noise, and accept it again with the real key. The source is our
# own, which no outage of a vendor reaches.
ours() {
    rm -f /var/lib/apt/lists/_repo_*
    apt-get update -qq -o APT::Update::Error-Mode=any -o APT::Get::List-Cleanup=0 \
        -o Dir::Etc::SourceList=/etc/apt/sources.list.d/diamondinoia.sources \
        -o Dir::Etc::SourceParts=/dev/null
}
cp /etc/apt/keyrings/diamondinoia.gpg /tmp/key.bak
head -c 64 /dev/urandom > /etc/apt/keyrings/diamondinoia.gpg
if ours >/dev/null 2>&1; then
    echo "FAIL  positive control: a corrupt key verified anyway"; rc=1
else
    echo "ok    positive control: a corrupt key is refused"
fi
cp /tmp/key.bak /etc/apt/keyrings/diamondinoia.gpg
ours

# A package that defers to the distribution has to sit in the 100 stanza. At
# 600 it outranks the archive and the handover never happens; named in neither
# list it drops to the -1 catch-all and stops being installable at all. The
# 100 stanza now covers the compiler namespace with globs (gcc-*, clang-*), so
# membership is a glob match, not a substring match. The post-publish test
# reads the same pin, but only after users could have it.
pin100=$(awk '/^Package: /{ p = substr($0, 10) }
              /^Pin-Priority: 100$/{ print p }' /etc/apt/preferences.d/diamondinoia)
for p in $DEFER; do
    hit=
    for tok in $pin100; do
        [[ $p == $tok ]] && { hit=1; break; }
    done
    [ -n "$hit" ] ||
        { echo "FAIL  $p defers to Debian but no 100-stanza token matches it"; exit 1; }
done
echo "ok    every defer name matches a 100-stanza token ($(wc -w <<<"$DEFER") names)"

# Positive control: the same reader applied to a pin file that puts those
# packages at 600 must come back empty, or the loop above proves nothing.
[ -z "$(awk '/^Package: /{ p = substr($0, 10) }
             /^Pin-Priority: 100$/{ print p }' <<<"Package: gcc-99 clang-99
Pin: release l=diamondinoia
Pin-Priority: 600")" ] ||
    { echo "FAIL  positive control: the reader found a 100 stanza in a 600 pin"; exit 1; }
echo "ok    positive control: a 600 pin yields no 100 stanza"
# Negative half of the control set: the glob reader must NOT match a name
# outside the compiler namespace, or containment is unverified.
for tok in $pin100; do
    [[ diamondinoia-apt == $tok ]] &&
        { echo "FAIL  positive control: the glob stanza swallows the bootstrap package"; exit 1; }
done
echo "ok    positive control: the glob stanza does not swallow other packages"

# A passthrough package competes on version alone, so it has to sit in the 500
# stanza and nowhere above it: at 600 it would shadow the original publisher,
# named in neither it would fall to the -1 catch-all and stop installing.
if [ -n "$PT" ]; then
    pin500=$(awk '/^Package: /{ p = substr($0, 10) }
                  /^Pin-Priority: 500$/{ print p }' /etc/apt/preferences.d/diamondinoia)
    pin600=$(awk '/^Package: /{ p = substr($0, 10) }
                  /^Pin-Priority: 600$/{ print p }' /etc/apt/preferences.d/diamondinoia)
    for p in $PT; do
        [[ " $pin500 " == *" $p "* ]] ||
            { echo "FAIL  $p is passthrough but not pinned at 500"; exit 1; }
        [[ " $pin600 " == *" $p "* ]] &&
            { echo "FAIL  $p is passthrough but also pinned at 600"; exit 1; }
    done
    echo "ok   $PT pinned at 500"
fi
# Positive control: a package whose pinned hash is wrong must refuse to install.
# Without it a passing run cannot be told apart from a postinst that checks
# nothing. The payload is local, so the control costs no download.
mkdir -p /tmp/bad/DEBIAN
cat > /tmp/bad/DEBIAN/postinst <<'CONTROL'
#!/bin/sh
set -e
[ "$1" = configure ] || exit 0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL 'file:///repo/Packages' -o "$tmp/payload" --retry 8 --retry-all-errors
echo '0000000000000000000000000000000000000000000000000000000000000000  '"$tmp/payload" | sha256sum -c - >/dev/null
CONTROL
chmod 755 /tmp/bad/DEBIAN/postinst
printf 'Package: hashcontrol\nVersion: 1\nArchitecture: all\nMaintainer: t <t@invalid>\nDescription: control\n' \
    > /tmp/bad/DEBIAN/control
dpkg-deb --build /tmp/bad /tmp/bad.deb >/dev/null
if dpkg -i /tmp/bad.deb >/dev/null 2>&1; then
    echo 'FAIL  positive control: a wrong hash installed anyway'; rc=1
else
    echo 'ok    positive control: wrong hash refused'
fi
# Control: a package of ours that names a dependency nobody ships is our defect,
# so the transition guard has to fail it rather than excuse it.
mkdir -p /tmp/blame/DEBIAN
printf 'Package: blamecontrol\nVersion: 1\nArchitecture: all\nDepends: no-such-package-control\nMaintainer: t <t@invalid>\nDescription: control\n' \
    > /tmp/blame/DEBIAN/control
dpkg-deb --build /tmp/blame /tmp/blame.deb >/dev/null
blame=0; /apt-install /tmp/blame.deb >/dev/null || blame=$?
if [ "$blame" -eq 1 ]; then
    echo 'ok    control: a missing dependency of our own is a failure, not a transition'
else
    echo "FAIL  control: a missing dependency of our own exited $blame, expected 1"; rc=1
fi
# Control: the guard has to excuse a real transition, end to end. A flat file
# repository stands in for Debian, with fakelib depending on a name it no longer
# ships, and replaces debian.sources, so the Debian-only view reads it. Nothing
# after this control uses Debian's sources.
mkdir -p /tmp/fake/lib/DEBIAN /tmp/trans/DEBIAN
printf 'Package: fakelib\nVersion: 1\nArchitecture: all\nDepends: gone-lib-control\nMaintainer: t <t@invalid>\nDescription: control\n' \
    > /tmp/fake/lib/DEBIAN/control
dpkg-deb --build /tmp/fake/lib /tmp/fake/fakelib.deb >/dev/null
{ dpkg-deb -f /tmp/fake/fakelib.deb
  echo "Filename: ./fakelib.deb"
  echo "Size: $(stat -c %s /tmp/fake/fakelib.deb)"
  echo "SHA256: $(sha256sum /tmp/fake/fakelib.deb | cut -d' ' -f1)"; } > /tmp/fake/Packages
printf 'Types: deb\nURIs: file:/tmp/fake/\nSuites: ./\nTrusted: yes\n' \
    > /etc/apt/sources.list.d/debian.sources
/apt-install --update
printf 'Package: transcontrol\nVersion: 1\nArchitecture: all\nDepends: fakelib\nMaintainer: t <t@invalid>\nDescription: control\n' \
    > /tmp/trans/DEBIAN/control
dpkg-deb --build /tmp/trans /tmp/trans.deb >/dev/null
trans=0; /apt-install /tmp/trans.deb >/dev/null || trans=$?
if [ "$trans" -eq 75 ]; then
    echo 'ok    control: a dependency Debian alone cannot install is a transition'
else
    echo "FAIL  control: a Debian-side transition exited $trans, expected 75"; rc=1
fi
exit $rc
SCRIPT
rc=$?
: > "$root/install-failed.txt"
# The published bootstrap already has these sources, so the new one waits.
for src in "$down"/*; do
  [ -e "$src" ] || continue
  echo "FAIL  apt cannot read ${src##*/}; the bootstrap keeps its published .deb"
  echo diamondinoia-apt > "$root/install-failed.txt"
done

# The X server for the window check below. It has its own container because xvfb
# installs Mesa, which hides a graphics driver that `depends` forgets. xev writes
# one MapNotify per opened window to the socket volume.
xserver=$("$engine" run -d --rm -v /tmp/.X11-unix -e DEBIAN_FRONTEND=noninteractive debian:sid bash -ec '
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends xvfb x11-utils
  chmod 1777 /tmp/.X11-unix
  Xvfb :7 -screen 0 1280x800x24 -ac -displayfd 1 | { read -r; echo "X server ready"
    exec stdbuf -oL xev -display :7 -root -event substructure > /tmp/.X11-unix/windows; }')
grep -m1 '^X server ready' < <("$engine" logs -f "$xserver" 2>&1) ||
  { echo "FAIL  no X server for the window check"; exit 1; }

for pkg in $wrappers; do
  echo "==> $pkg"

  # From the merged spec rather than from the postinst, so a link the build
  # drops fails here, before publication, instead of only in the post-publish
  # tests. Compiler bundles pass this reader just like wrappers.
  links=$(python3 -c "import json
s = json.load(open('$spec'))
w = s['wrappers'].get('$pkg') or s['bundles'].get('$pkg', {})
print(' '.join(w.get('links', {})))")
  "$engine" run --rm -i --volumes-from "$xserver" -e DEBIAN_FRONTEND=noninteractive -v "$repo:/repo:ro" -v "$root/apt_install.sh:/apt-install:ro" -v "$down:/down" \
      -e "WANT=$pkg" -e "LINKS=$links" \
      -e "INDICES=$(indices "${pkg#diamondinoia-repo-}")" debian:sid \
      bash -eo pipefail -s <<'SCRIPT'
apt-get update -qq
apt-get install -y --no-install-recommends /repo/diamondinoia-apt_*.deb
sed -i 's|^URIs: .*|URIs: file:///repo/|' /etc/apt/sources.list.d/diamondinoia.sources

/apt-install --update
/apt-install $WANT

# As a user, start $2 and wait $1 seconds for a new window.
opens_window() {
    local seen; seen=$(wc -l < /tmp/.X11-unix/windows)
    su -l user -c "DISPLAY=:7 ELECTRON_DISABLE_SANDBOX=1 $2" </dev/null >/tmp/start 2>&1 &
    timeout "$1" grep -m1 MapNotify >/dev/null \
        < <(tail -n "+$((seen + 1))" -f /tmp/.X11-unix/windows)
}

rc=0
for pkg in $WANT; do
    if ! dpkg-query -W -f '${Status}' "$pkg" | grep -F 'install ok installed' >/dev/null; then
        printf 'FAIL  %-18s not configured\n' "$pkg"; rc=1; continue
    fi
    # What the package claims to install is read back out of its own postinst,
    # so the check follows the package rather than guessing from its name.
    script=$(dpkg-deb -I /repo/"$pkg"_*.deb postinst 2>/dev/null) || script=
    bin=$(sed -n 's|^chmod 0755 /usr/bin/\(.*\)$|\1|p' <<<"$script")

    if [ -s "/var/lib/$pkg.files" ]; then
        # The strongest of the three: every file the upstream .deb carried has
        # to be on disk, names with spaces included.
        missing=0
        while IFS= read -r f; do [ -e "$f" ] || missing=$((missing + 1)); done < "/var/lib/$pkg.files"
        if [ "$missing" -gt 0 ]; then
            printf 'FAIL  %-18s %s of %s files in the manifest are absent\n' \
                "$pkg" "$missing" "$(wc -l < "/var/lib/$pkg.files")"
            rc=1; continue
        fi
        what="$(wc -l < "/var/lib/$pkg.files") files"
    elif [ -n "$bin" ]; then
        if [ ! -x "/usr/bin/$bin" ]; then
            printf 'FAIL  %-18s /usr/bin/%s absent\n' "$pkg" "$bin"; rc=1; continue
        fi
        # On disk is not enough: a library that `depends` forgets stops the start.
        if ! timeout 60 "/usr/bin/$bin" --version </dev/null >/tmp/version 2>&1; then
            printf 'FAIL  %-18s /usr/bin/%s --version: %s\n' "$pkg" "$bin" \
                "$(head -c 200 /tmp/version | tr '\n' ' ')"; rc=1; continue
        fi
        what="/usr/bin/$bin starts"
    elif src=$(dpkg -L "$pkg" | grep '^/etc/apt/sources.list.d/.*\.sources$'); then
        # A repository package installs no program, so the property to check is
        # that apt can fetch and verify the source it added with the key it
        # shipped. The list file proves this source was the one fetched rather
        # than the update merely succeeding on the others.
        key=$(sed -n 's|^Signed-By: ||p' "$src")
        if [ ! -s "$key" ]; then
            printf 'FAIL  %-18s Signed-By names %s, which is not there\n' "$pkg" "$key"
            rc=1; continue
        fi
        if ! /apt-install --update >/dev/null; then
            printf 'FAIL  %-18s apt-get update rejects the source it added\n' "$pkg"
            rc=1; continue
        fi
        for f in $INDICES; do
            [ -s "/var/lib/apt/lists/$f" ] && continue
            printf 'FAIL  %-18s no index at /var/lib/apt/lists/%s\n' "$pkg" "$f"
            rc=1
        done
        # Positive control: with the shipped key replaced by noise, the same
        # strict update has to reject this source. Only this source's index is
        # dropped, so apt refetches it and nothing else. Without the control a
        # green run cannot be told from a check that verifies nothing, which is
        # what a stale InRelease in the cache would give.
        cp "$key" /tmp/key.bak
        head -c 64 /dev/urandom > "$key"
        for f in $INDICES; do rm -f "/var/lib/apt/lists/$f"; done
        if apt-get update -qq -o APT::Update::Error-Mode=any >/dev/null 2>&1; then
            printf 'FAIL  %-18s positive control: a corrupt key verified anyway\n' "$pkg"
            rc=1
        fi
        cp /tmp/key.bak "$key"
        what="${INDICES%%_*} verified with $(basename "$key"), corrupt key refused"
    elif [ -d "/opt/$pkg" ]; then
        # A tree is only usable if the launcher symlink resolves into it.
        target=$(readlink -f "/usr/bin/$pkg" 2>/dev/null)
        case $target in
            /opt/$pkg/*) : ;;
            *) printf 'FAIL  %-18s /usr/bin/%s does not point into /opt/%s\n' \
                   "$pkg" "$pkg" "$pkg"; rc=1; continue ;;
        esac
        if [ ! -x "$target" ]; then
            printf 'FAIL  %-18s launcher %s is not executable\n' "$pkg" "$target"
            rc=1; continue
        fi
        # Root traverses any prefix; only the mode tells whether a user can.
        if (( (8#$(stat -c %a "/opt/$pkg") & 5) != 5 )); then
            printf 'FAIL  %-18s /opt/%s not world-enterable (mode %s)\n' \
                "$pkg" "$pkg" "$(stat -c %a "/opt/$pkg")"
            rc=1; continue
        fi
        # A library that is neither installed nor in the tree is one that
        # `depends` forgets. ldd exits 1 on a script, hence the `|| :`.
        lost=$(find "$target" "/opt/$pkg" -maxdepth 2 -type f -perm -u+x ! -name '*.so*' -exec ldd {} + 2>/dev/null |
            awk '/not found/{ print $1 }' | sort -u | while read -r l; do
                [ -n "$(find "/opt/$pkg" -name "$l" -print -quit)" ] || echo "$l"
            done) || :
        if [ -n "$lost" ]; then
            printf 'FAIL  %-18s libraries missing: %s\n' "$pkg" "$(tr '\n' ' ' <<<"$lost")"
            rc=1; continue
        fi
        what="$(du -sh "/opt/$pkg" | cut -f1) in /opt/$pkg -> ${target#/opt/$pkg/}"
    else
        printf 'FAIL  %-18s installed nothing\n' "$pkg"; rc=1; continue
    fi
    # Every link the package declares has to resolve to something that can run.
    for l in $LINKS; do
        t=$(readlink -f "/usr/bin/$l" 2>/dev/null) || t=
        if [ ! -x "$t" ]; then
            printf 'FAIL  %-18s link /usr/bin/%s resolves to nothing runnable\n' \
                "$pkg" "$l"; rc=1; continue 2
        fi
    done
    [ -z "$LINKS" ] || what="$what, $(wc -w <<<"$LINKS") links"

    # ldd does not show a library that the program opens at run time. Without
    # it a desktop program stops before its first window.
    entry=$(cat <(dpkg -L "$pkg") "/var/lib/$pkg.files" 2>/dev/null |
        grep -m1 '^/usr/share/applications/.*\.desktop$') || :
    if [ -n "$entry" ]; then
        useradd -m user
        # Every desktop login has these; galaxybudsclient does not create them.
        su -l user -c 'mkdir -p .config .local/share'
        if opens_window 2 true; then
            printf 'FAIL  %-18s control: `true` opened a window\n' "$pkg"; rc=1; continue
        fi
        if ! opens_window 120 "$(sed -n '/^Exec=/{ s/^Exec=//; s/ *%.*//; p; q }' "$entry")"; then
            printf 'FAIL  %-18s opens no window: %s\n' "$pkg" \
                "$(tail -c 400 /tmp/start | tr '\n' ' ')"; rc=1; continue
        fi
        what="$what, opens a window"
    fi

    printf 'ok    %-18s %s\n' "$pkg" "$what"
done

exit $rc
SCRIPT
  status=$?
  if [ $status -eq 0 ] || { [ $status -eq 75 ] && blocked "$pkg"; }; then continue; fi
  echo "$pkg" >> "$root/install-failed.txt"
done

# Each passthrough package gets the user path: the same bootstrap, the extras
# the toml asks for (the repository's own source package, which is also what
# makes Juno's juno-info resolvable), then the package itself by name.
for line in ${passthrough[@]+"${passthrough[@]}"}; do
  pkg=${line%% *}
  case " $want " in *" $pkg "*) ;; *) continue ;; esac
  extras=${line#"$pkg"}; extras=${extras# }
  echo "==> $pkg"
  "$engine" run --rm -i -e DEBIAN_FRONTEND=noninteractive -v "$repo:/repo:ro" -v "$root/apt_install.sh:/apt-install:ro" -v "$down:/down" \
      -e "WANT=$pkg" -e "EXTRAS=$extras" \
      debian:sid bash -eo pipefail -s <<'SCRIPT'
# Passthrough packages are hardware metapackages: half their Depends live in
# contrib/non-free/non-free-firmware, which a stock sid image does not enable.
sed -i 's/^Components: main$/Components: main contrib non-free non-free-firmware/' \
    /etc/apt/sources.list.d/debian.sources
apt-get update -qq
apt-get install -y --no-install-recommends /repo/diamondinoia-apt_*.deb
sed -i 's|^URIs: .*|URIs: file:///repo/|' /etc/apt/sources.list.d/diamondinoia.sources
/apt-install --update
for e in $EXTRAS; do
    apt-get install -y --no-install-recommends "$e"
    /apt-install --update
done
/apt-install "$WANT"

rc=0
dpkg-query -W -f '${Status}' "$WANT" | grep -F 'install ok installed' >/dev/null ||
    { echo "FAIL  $WANT not configured"; exit 1; }
files=0; missing=0
while IFS= read -r f; do
    [ -d "$f" ] && continue
    files=$((files + 1))
    [ -e "$f" ] || missing=$((missing + 1))
done < <(dpkg -L "$WANT")
[ "$files" -gt 0 ] && [ "$missing" -eq 0 ] ||
    { echo "FAIL  $WANT: $missing of $files files absent"; rc=1; }
[ "$rc" -eq 0 ] && echo "ok    $WANT installed the way a user installs it, $files files"
exit $rc
SCRIPT
  status=$?
  if [ $status -eq 0 ] || { [ $status -eq 75 ] && blocked "$pkg"; }; then continue; fi
  echo "$pkg" >> "$root/install-failed.txt"
done

[ "$rc" -ne 0 ] || [ ! -s "$root/install-failed.txt" ] || rc=75
echo "install_exit=$rc"
exit $rc
