#!/bin/bash
# Run one gate of nightly.yml before the publish.
#
# A gate that exits 75 names the bad packages in install-failed.txt. Each one
# goes back to its published .deb, and the other packages still go live. The
# last step of nightly.yml names the held packages and makes the run red.
#
# Usage: gate.sh COMMAND [ARGUMENT...]
set -uo pipefail
cd "$(dirname "$0")" || exit 1

rc=0
"$@" || rc=$?
# test_repo.sh does not probe a held package, so it names no package twice.
while [ $rc -eq 75 ]; do
  xargs python3 build.py --hold < install-failed.txt || exit 1
  rc=0
  ./test_repo.sh || rc=$?
done
exit $rc
