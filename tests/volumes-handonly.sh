#!/usr/bin/env bash
# conf-vs-rule drift check for %volumes. Static: no ssh, no store, nothing run
# against the fleet.
#
# The class this pins: a conf told the operator that a live datadir "stays the
# fallback for a host that will not boot. Enable it by hand only in that case" —
# while the shipping %volumes line cold-copied that live datadir on every run of
# the directive. The claim lived in prose, the behaviour lived in
# code, and nothing connected the two, so they drifted in
# silence; a cold copy of a running PostgreSQL datadir is crash-consistent at best.
#
# The convention that makes the claim checkable: a conf declares a volume
# hand-only with a marker line
#
#     #HAND-ONLY <volume-name>
#
# (one per volume, exact name — globs belong in the rule, not the claim), and
# the volume-exclude rules (lib/.volume-exclude plus the conf/.volume-exclude site
# overlay) enforce it at run time. This suite
# pins the equivalence BOTH ways:
#   marker without rule   -> the conf promises the cold copy is never taken and
#                            %volumes takes it anyway: the drift, case 2;
#   rule without marker   -> the tool declines a volume no conf ever claimed, i.e.
#                            data quietly left scope without a stated owner intent:
#                            the same drift inverted, case 3;
#   malformed marker      -> a glob or an empty token would make the check vacuous,
#                            exactly the typo class tests/volumes-filter.sh pins.
# Case 2 is built with the rule file lacking the claimed name, so the suite
# fails on the pre-fix tree the same way case 1 of volumes-filter.sh fails on the
# pre-fix code.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
FAILED_CASES=()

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

# A docker volume name as docker itself allows it; deliberately NOT a glob —
# a marker must name one volume or the check proves nothing.
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'

# check_tree <conf-dir> <exclude-file>
# Prints one line per violation to stdout, returns 1 if there was any.
check_tree(){
  conf_dir="$1"
  excl_file="$2"
  local violations=0 line tok m g matched
  local -a markers=() globs=()

  while IFS= read -r line; do
    # grep -rn gives "file:lineno:text"; the token is the first word after the marker
    local file="${line%%:*}"
    tok="${line#*#HAND-ONLY}"
    tok="${tok#"${tok%%[![:space:]]*}"}"
    tok="${tok%%[[:space:]]*}"
    if ! [[ "$tok" =~ $NAME_RE ]]; then
      echo "malformed marker in $file: '#HAND-ONLY $tok' is not an exact volume name"
      violations=1
      continue
    fi
    markers+=("$tok")
  done < <(grep -rnE '^[[:space:]]*#HAND-ONLY([[:space:]]|$)' "$conf_dir" --include='*.conf' 2>/dev/null)

  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] && [[ "$line" != \#* ]] && globs+=("$line")
  done < "$excl_file"

  # forward: every claim needs a rule that actually enforces it
  for m in ${markers[@]+"${markers[@]}"}; do
    matched=0
    for g in ${globs[@]+"${globs[@]}"}; do
      # shellcheck disable=SC2053
      [[ "$m" == $g ]] && { matched=1; break; }
    done
    if [ "$matched" -eq 0 ]; then
      echo "drift: a conf claims '$m' hand-only but no lib glob excludes it - %volumes cold-copies it every run"
      violations=1
    fi
  done

  # reverse: every rule must be claimed by some conf, or the exclusion is an
  # owner decision nobody documented and data has left scope unexplained
  for g in ${globs[@]+"${globs[@]}"}; do
    matched=0
    for m in ${markers[@]+"${markers[@]}"}; do
      # shellcheck disable=SC2053
      [[ "$m" == $g ]] && { matched=1; break; }
    done
    if [ "$matched" -eq 0 ]; then
      echo "drift: lib glob '$g' excludes a volume no conf claims with #HAND-ONLY - an exclusion without a stated owner intent"
      violations=1
    fi
  done

  return "$violations"
}

# --- fixture helpers ---------------------------------------------------------------
DESC=""
want_pass(){
  DESC="$1"; shift
  local out rc
  out="$(check_tree "$1" "$2" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then report ok
  else report fail "expected clean, got: $out"; fi
}
want_fail(){
  DESC="$1"; local needle="$2" f="$3" e="$4"
  local out rc
  out="$(check_tree "$f" "$e" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF "$needle"; then
    report ok
  else
    report fail "expected failure containing /$needle/, got rc=$rc: $out"
  fi
}

mk_fixture(){
  # $1 = fixture dir; conf body on stdin; exclude globs as remaining args
  local dir="$1"; shift
  mkdir -p "$dir/conf/g"
  printf '%s\n' "$CONF_BODY" > "$dir/conf/g/host.conf"
  : > "$dir/exclude"
  local g
  for g in "$@"; do printf '%s\n' "$g" >> "$dir/exclude"; done
}

# 1. A claimed volume with a matching rule is consistent — the shape every conf
#    must be in after this commit.
fx="$(mktemp -d)"
CONF_BODY='# note
#HAND-ONLY some_live_datadir
%volumes'
mk_fixture "$fx" 'some_live_datadir'
want_pass "marker backed by its rule passes" "$fx/conf" "$fx/exclude"

# 2. The drift, reproduced: the conf claims hand-only, the rule file does not
#    carry the claimed name (as it was before this fix) — must fail.
fx2="$(mktemp -d)"
CONF_BODY='#SUDO /var/lib/docker/volumes
#   identity_app_postgres_data is the identity database. Enable it by hand
#   only in that case.
#HAND-ONLY identity_app_postgres_data
%volumes'
mk_fixture "$fx2" 'other_app_postgres_data'
want_fail "conf claims hand-only while no rule excludes it (the drift bug)" \
  "identity_app_postgres_data" "$fx2/conf" "$fx2/exclude"

# 3. The inversion: a rule nobody claims is data leaving scope without owner intent.
fx3="$(mktemp -d)"
CONF_BODY='%volumes'
mk_fixture "$fx3" 'someone_elses_volume'
want_fail "rule with no #HAND-ONLY marker in any conf" \
  "no conf claims" "$fx3/conf" "$fx3/exclude"

# 4. A globbed or empty marker would make the forward check vacuous.
fx4="$(mktemp -d)"
CONF_BODY='#HAND-ONLY someapp_*
#HAND-ONLY'
mk_fixture "$fx4" 'whatever'
want_fail "globbed/empty markers are refused" "not an exact volume name" "$fx4/conf" "$fx4/exclude"

rm -rf "$fx" "$fx2" "$fx3" "$fx4"

# 5. The shipped tree itself: every claim has a rule and every rule has a claim,
#    across BOTH rule files (the generic lib/.volume-exclude and the site overlay
#    conf/.volume-exclude, whose union the tool applies at run time).
fx5="$(mktemp -d)"
cat "$REPO/lib/.volume-exclude" > "$fx5/rules"
[ -f "$REPO/conf/.volume-exclude" ] && cat "$REPO/conf/.volume-exclude" >> "$fx5/rules"
want_pass "conf/ and the volume-exclude rules agree across the whole fleet" \
  "$REPO/conf" "$fx5/rules"
rm -rf "$fx5"

echo
echo "handonly: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || printf '  failed: %s\n' "${FAILED_CASES[@]}"
[ "$FAIL" -eq 0 ]
