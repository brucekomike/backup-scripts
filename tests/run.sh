#!/usr/bin/env bash
# One command for all three suites. Hermetic: no fleet host, no real store.
# Needs the repo's own command list (ssh, rsync, date, mkdir, tar, gzip) present;
# nano is stubbed by tests/resolve-config.sh, so an editor is not required.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0
for suite in volumes-filter volumes-handonly resolve-config; do
  echo "=== tests/$suite.sh ==="
  bash "$SCRIPT_DIR/$suite.sh" || rc=1
  echo
done
if [ "$rc" -eq 0 ]; then
  echo "all suites passed"
else
  echo "at least one suite failed" >&2
fi
exit "$rc"
