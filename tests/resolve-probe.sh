#!/usr/bin/env bash
# Prints what resolve-config resolves each argument to. Runs in a fixture repo so
# conf/ is the fixture's, and in its own process because resolve-config exits the
# shell on its refusal paths. $1 = fixture root, rest = targets.
set -u
cd "$1" || exit 90
shift
SILENT=1
# shellcheck source=/dev/null
source lib/00-init.sh
resolve-config "$@"
printf 'n=%s\n' "${#CONF_FILES[@]}"
printf 'file %s\n' "${CONF_FILES[@]}"
