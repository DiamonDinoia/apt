#!/bin/bash
# The Publish step of nightly.yml, run against a fake gh: the debs go up before
# the index that names them, InRelease goes last, and an old deb is deleted only
# after that. A package tree that a failed build left in out/ does not stop it.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/out"
index="KEY.gpg Packages Packages.gz Release Release.gpg InRelease"
for f in a_2_amd64.deb z_1_all.deb $index; do : > "$tmp/out/$f"; done
# The release holds a_1 and an old InRelease; it reports no digests, so the
# step uploads every file.
cat > "$tmp/bin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *'.name + '*) ;;
  *'.assets[].name'*) printf '%s\n' a_1_amd64.deb InRelease ;;
  'release upload '*) echo "upload ${4##*/}" >> "$LOG" ;;
  'release delete-asset '*) echo "delete $4" >> "$LOG" ;;
esac
GH
chmod +x "$tmp/bin/gh"
want=$(printf 'upload %s\n' a_2_amd64.deb z_1_all.deb $index; echo "delete a_1_amd64.deb")

check() { # workflow file
    awk '/^      - name: /{ on = 0 }
         on && sub(/^          /, "")
         /^      - name: Publish$/{ step = 1 }
         step && /^        run: \|$/{ on = 1; step = 0 }' "$1" > "$tmp/step.sh"
    [ -s "$tmp/step.sh" ] || { echo "no Publish step in $1"; return 1; }
    : > "$tmp/log"
    (cd "$tmp" && PATH=$tmp/bin:$PATH LOG=$tmp/log RELEASE_TAG=repo bash step.sh) \
        > "$tmp/step.log" 2>&1 || { cat "$tmp/step.log"; return 1; }
    diff <(echo "$want") "$tmp/log"
}

# Positive control: the alphabetical loop puts InRelease before the debs.
yml=$(dirname "$0")/../.github/workflows/nightly.yml
sed 's|for f in out/.*; do|for f in out/*; do|' "$yml" > "$tmp/old.yml"
cmp -s "$yml" "$tmp/old.yml" && { echo "FAIL  positive control: no loop to replace"; exit 1; }
check "$tmp/old.yml" > "$tmp/diff" &&
    { echo "FAIL  positive control: accepted the alphabetical order"; exit 1; }
grep -q '^[<>] upload InRelease' "$tmp/diff" ||
    { echo "FAIL  positive control: wrong reason:"; cat "$tmp/diff"; exit 1; }
echo "ok    positive control: the alphabetical order is refused"

mkdir "$tmp/out/b-tree"
check "$tmp/old.yml" > "$tmp/diff" &&
    { echo "FAIL  positive control: the out/* loop accepted a directory"; exit 1; }
grep -q 'b-tree: Is a directory' "$tmp/diff" ||
    { echo "FAIL  positive control: wrong reason:"; cat "$tmp/diff"; exit 1; }
echo "ok    positive control: a leftover tree stops the out/* loop"

check "$yml" || { echo "FAIL  the Publish step order"; exit 1; }
echo "ok    Publish: debs, then the index with InRelease last, then deletes"
