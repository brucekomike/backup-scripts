#!/usr/bin/env bash
# %volumes contract, proved hermetically.
#
# Every case runs the real lnmp-full.sh against a stub ssh (tests/stub-ssh) that
# answers from a local directory tree, so the archives, the manifest and the exit
# code come from the shipping code path - no fleet host, no real store.
#
# The case that started this: `%volumes nextcloud-dat` (typo) on a host with five
# volumes printed one line, wrote no volumes.txt, archived nothing and exited 0.
# A filter that matches none of the host's volumes is a NAMED GAP, and it has to
# reach the 0/1/2 exit rule.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
FAILED_CASES=()

# --- per-case inputs (reset by new_case) ----------------------------------------
DESC="" CONF="" WANT_RC="" WANT_OUT="" WANT_ARCHIVES="" WANT_MANIFEST=""
NAMES="" NO_MP="" LS_RC=0 PLAIN_RC=0 SUDO_RC=0 EXCLUDE=""

new_case(){
  DESC=""; CONF=""; WANT_RC=""; WANT_OUT=""; WANT_ARCHIVES=""; WANT_MANIFEST=""
  NAMES=""; NO_MP=""; LS_RC=0; PLAIN_RC=0; SUDO_RC=0; EXCLUDE=""
}

report(){
  if [ "$1" = "ok" ]; then
    PASS=$((PASS+1))
    printf 'ok   %s\n' "$DESC"
  else
    FAIL=$((FAIL+1))
    FAILED_CASES+=("$DESC")
    printf 'FAIL %s\n' "$DESC"
    shift
    printf '     %s\n' "$@"
  fi
}

# Builds a throwaway checkout (scripts + lib + one conf) so lnmp-full.sh's own
# `cd "$ENTRY_DIR"` lands in the fixture, and the default zz-backup could never be
# reached even if BACKUP_ROOT were forgotten.
run_case(){
  local work store out rc archives manifest
  work="$(mktemp -d)"
  store="$work/store"
  cp "$REPO/lnmp-full.sh" "$work/lnmp-full.sh"
  cp -a "$REPO/lib" "$work/lib"
  mkdir -p "$work/bin" "$work/conf/vtest" "$work/host" "$store"
  cp "$SCRIPT_DIR/stub-ssh" "$work/bin/ssh"
  chmod 755 "$work/bin/ssh" "$work/lnmp-full.sh"
  printf '%s\n' "$CONF" > "$work/conf/vtest/vhost.conf"
  # per-case site exclusion overlay, exercised through the same conf/.volume-exclude
  # path the tool reads at run time
  [ -n "$EXCLUDE" ] && printf '%s\n' "$EXCLUDE" > "$work/conf/.volume-exclude"
  # one directory per "volume", with content so tar has members to list
  local v
  for v in $NAMES; do
    mkdir -p "$work/host/$v"
    printf 'payload for %s\n' "$v" > "$work/host/$v/file.txt"
  done

  out="$(PATH="$work/bin:$PATH" BACKUP_ROOT="$store" RUN_DATE=20260101 \
        STUB_HOST_ROOT="$work/host" STUB_VOLUME_NAMES="$NAMES" \
        STUB_NO_MOUNTPOINT="$NO_MP" STUB_LS_RC="$LS_RC" \
        STUB_DOCKER_PLAIN_RC="$PLAIN_RC" STUB_DOCKER_SUDO_RC="$SUDO_RC" \
        "$work/lnmp-full.sh" -s vhost 2>&1)"
  rc=$?

  archives="$(find "$store" -name '*.tar.gz' -type f 2>/dev/null | wc -l)"
  manifest="$(find "$store" -name volumes.txt -type f 2>/dev/null | head -1)"

  local problems=()
  [ "$rc" = "$WANT_RC" ] || problems+=("exit code: got $rc want $WANT_RC")
  if [ -n "$WANT_OUT" ]; then
    printf '%s\n' "$out" | grep -qE "$WANT_OUT" || problems+=("output has no match for /$WANT_OUT/")
  fi
  [ "$archives" = "$WANT_ARCHIVES" ] || problems+=("archives: got $archives want $WANT_ARCHIVES")
  case "$WANT_MANIFEST" in
    none) [ -z "$manifest" ] || problems+=("manifest exists at $manifest, wanted none") ;;
    "") ;;
    *)  [ -n "$manifest" ] || problems+=("no volumes.txt written")
        grep -qE "$WANT_MANIFEST" "$manifest" 2>/dev/null || problems+=("manifest lacks /$WANT_MANIFEST/") ;;
  esac

  if [ ${#problems[@]} -eq 0 ]; then
    report ok
  else
    report fail "${problems[@]}"
    printf '%s\n' "$out" | sed 's/^/     | /' | tail -14
  fi
  rm -rf "$work"
}

# --------------------------------------------------------------------------
# 1. The bug: a typo'd filter on a host that HAS volumes.
new_case
DESC="typo'd filter matching none of 3 volumes is a named gap (exit 2)"
CONF="%volumes nextcloud-dat"
NAMES="nextcloud_data b504c21f 3e99d1af"
WANT_RC=2
WANT_OUT='matched 0 of 3 volume'
WANT_ARCHIVES=0
WANT_MANIFEST='FILTER-MISS'
run_case

# 2. Same run with the spelling fixed - so the two differ by exit code, which is
#    the whole point: the gap must not be indistinguishable from success.
new_case
DESC="correct filter archives the volume and exits 0"
CONF="%volumes nextcloud_data"
NAMES="nextcloud_data b504c21f 3e99d1af"
WANT_RC=0
WANT_OUT='1 selected of 3 on the host, 1 archived'
WANT_ARCHIVES=1
WANT_MANIFEST='nextcloud_data[[:space:]]'
run_case

# 3. A glob that matches a family still works (filters are globs, not prefixes).
new_case
DESC="glob filter matches its family"
CONF="%volumes app_*"
NAMES="app_backend app_worker other_vol"
WANT_RC=0
WANT_OUT='2 selected of 3 on the host, 2 archived'
WANT_ARCHIVES=2
run_case

# 4. No filter: everything on the host is taken.
new_case
DESC="no filter archives every volume"
CONF="%volumes"
NAMES="v1 v2 v3"
WANT_RC=0
WANT_OUT='3 selected of 3 on the host, 3 archived'
WANT_ARCHIVES=3
run_case

# 5. Nothing requested, nothing there: a genuinely empty host stays clean.
new_case
DESC="no filter on a host with no volumes stays exit 0"
CONF="%volumes"
NAMES=""
WANT_RC=0
WANT_OUT='no docker volumes on vhost'
WANT_ARCHIVES=0
WANT_MANIFEST=none
run_case

# 6. A filter against a host with no volumes at all: the named data is nowhere,
#    which is still not a success.
new_case
DESC="filter on a host with no volumes is a named gap"
CONF="%volumes anything"
NAMES=""
WANT_RC=2
WANT_OUT='matched 0 of 0 volume'
WANT_ARCHIVES=0
run_case

# 7. A failed listing must never read as an empty host.
new_case
DESC="docker volume ls failure is a gap, not 'no volumes'"
CONF="%volumes"
NAMES="v1 v2"
LS_RC=255
WANT_RC=2
WANT_OUT='UNKNOWN volume set is not an EMPTY one'
WANT_ARCHIVES=0
run_case

# 8. A volume docker reports no Mountpoint for (non-local driver) stays per-volume.
new_case
DESC="volume with no Mountpoint is named and held at 2"
CONF="%volumes"
NAMES="v1 v2"
NO_MP="v2"
WANT_RC=2
WANT_OUT='no Mountpoint reported'
WANT_ARCHIVES=1
run_case

# 9. An exclusion rule is a documented decline, not a gap - but it must still be
#    visible in the manifest, including when it swallows the only match.
new_case
DESC="excluded-by-rule is recorded in the manifest, not silently dropped"
CONF="%volumes app_postgres_data"
NAMES="app_postgres_data v2"
EXCLUDE="app_postgres_data"
WANT_RC=0
WANT_OUT='1 excluded by rule'
WANT_ARCHIVES=0
WANT_MANIFEST='SKIP excluded-by-rule'
run_case

# 10. The sudo-docker path (a sudo-only host's shape) behaves identically.
new_case
DESC="sudo -n docker fallback still archives"
CONF="%volumes v1"
NAMES="v1 v2"
PLAIN_RC=1
WANT_RC=0
WANT_ARCHIVES=1
run_case

echo
echo "%volumes: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || printf '  failed: %s\n' "${FAILED_CASES[@]}"
[ "$FAIL" -eq 0 ]
