#!/bin/bash
# test_compilers.sh --new selects the compilers that are not published yet, and
# each fault after that holds back these compilers only (exit 75).
# curl and podman are stand-ins, so the test needs no network and no container.
set -euo pipefail

here=$(dirname "$(realpath "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tree/out"
cp "$here"/../*.{sh,py,json,toml} "$tmp/tree/"
touch "$tmp/tree/out/InRelease"
cat > "$tmp/bin/curl" <<'SH'
#!/bin/bash
[ -n "$PUBLISHED" ] || exit 22
printf '%s' "$PUBLISHED"
SH
cat > "$tmp/bin/podman" <<'SH'
#!/bin/bash
case $1 in
    pull) [ "$PULL" -eq 0 ] && touch "$TMPDIR/pulled" ;;
    image) [ -e "$TMPDIR/pulled" ] && echo digest ;;
    run) cat > /dev/null ;;
esac
SH
chmod +x "$tmp"/bin/*
index() { while [ $# -gt 0 ]; do printf 'Package: %s\nVersion: %s\n\n' "$1" "$2"; shift 2; done; }

check() {  # LABEL EXIT HELD PULL_EXIT PUBLISHED_INDEX TEXT_IN_LOG
    local rc=0 held
    rm -f "$tmp/pulled"
    : > "$tmp/tree/install-failed.txt"
    GPG_KEY_ID=none PULL=$4 PUBLISHED=$5 PATH=$tmp/bin:$PATH TMPDIR=$tmp \
        "$tmp/tree/test_compilers.sh" --new > "$tmp/log" 2>&1 || rc=$?
    held=$(xargs < "$tmp/tree/install-failed.txt")
    [ "$rc" -eq "$2" ] && [ "$held" = "$3" ] && grep -q "$6" "$tmp/log" ||
        { echo "FAIL  $1: exit $rc, held '$held'"; tail -20 "$tmp/log"; exit 1; }
    echo "ok    $1: exit $rc, held '$held'"
}
index gcc-14 2 gcc-15 2 zed 2 > "$tmp/tree/out/Packages"
check "nothing new" 0 "" 0 "$(index gcc-14 2 gcc-15 2 zed 1)" "published yet: none"
check "a container without a result" 75 gcc-15 0 "$(index gcc-14 2 gcc-15 1 zed 1)" \
    "gcc-15/sid: no out/report"
check "no image" 75 gcc-15 1 "$(index gcc-14 2 gcc-15 1 zed 1)" "published yet: gcc-15"
check "no published index" 75 "gcc-14 gcc-15" 0 "" "cannot read the published index"
echo > "$tmp/tree/out/Packages"
check "an empty build" 1 "" 0 "$(index gcc-14 2)" "."
