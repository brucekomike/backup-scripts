#!/usr/bin/env bash
# resolve-config addressing contract, proved on a fixture tree (no fleet, no conf/
# in this repo is touched).
#
# The bug: a bare name that is both a group and a host walked the whole group
# because the `-d conf/<rel>` branch is tested before the bare-name host fallback,
# and `conf/g1/g1.conf` is the host you meant when you are remediating one machine
# after a partial failure.
# The fix is a refusal that prints both addresses - never a silent pick.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
FAILED_CASES=()

FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/lib" "$FIX/bin" "$FIX/conf/g1" "$FIX/conf/g2" "$FIX/conf/cluster"
cp "$REPO/lib/00-init.sh" "$FIX/lib/00-init.sh"
cp "$SCRIPT_DIR/resolve-probe.sh" "$FIX/probe.sh"
chmod 755 "$FIX/probe.sh"
# nano is only reached on the interactive single-new-file path; stub it so this
# suite does not depend on an editor being installed.
printf '#!/usr/bin/env bash\nexit 0\n' > "$FIX/bin/nano"
chmod 755 "$FIX/bin/nano"

# g1: a group whose own name is also a host inside it  -> the collision
printf '/etc\n' > "$FIX/conf/g1/g1.conf"
printf '/etc\n' > "$FIX/conf/g1/solo.conf"
# g2: a plain group, no host named g2 anywhere
printf '/etc\n' > "$FIX/conf/g2/g2-host.conf"
# dup.conf exists in two groups -> ambiguous host, already refused before this change
printf '/etc\n' > "$FIX/conf/g1/dup.conf"
printf '/etc\n' > "$FIX/conf/g2/dup.conf"
# cluster: a group with no host sharing its name
printf '/etc\n' > "$FIX/conf/cluster/node-a.conf"
printf '/etc\n' > "$FIX/conf/cluster/node-b.conf"

DESC=""; WANT_RC=""; WANT_N=""; WANT_OUT=""; TARGETS=()
new_case(){ DESC=""; WANT_RC=""; WANT_N=""; WANT_OUT=""; TARGETS=(); WANT_EMPTY=""; }

run_case(){
  local outf="$FIX/.out.$$" errf="$FIX/.err.$$" out err rc ns combined
  ( cd "$FIX" && PATH="$FIX/bin:$PATH" bash probe.sh "$FIX" ${TARGETS[@]+"${TARGETS[@]}"} ) \
      >"$outf" 2>"$errf"
  rc=$?
  out="$(cat "$outf")"; err="$(cat "$errf")"; rm -f "$outf" "$errf"
  # resolve-config reports on stdout (resolutions) and stderr (errors); assertions
  # about the messages have to see both, but "resolved nothing" is about stdout only.
  combined="$out
$err"
  ns="$(printf '%s\n' "$out" | sed -n 's/^n=//p')"
  local problems=()
  [ -z "$WANT_RC" ] || [ "$rc" = "$WANT_RC" ] || problems+=("exit code: got $rc want $WANT_RC")
  if [ -n "$WANT_N" ]; then
    [ "${ns:-missing}" = "$WANT_N" ] || problems+=("resolved $ns configs, want $WANT_N")
  fi
  if [ -n "$WANT_OUT" ]; then
    printf '%s\n' "$combined" | grep -qE "$WANT_OUT" || problems+=("output has no match for /$WANT_OUT/")
  fi
  if [ -n "$WANT_EMPTY" ] && [ -n "$out" ]; then
    problems+=("expected no resolution on stdout, got: $(printf '%s' "$out" | head -1)")
  fi
  if [ ${#problems[@]} -eq 0 ]; then
    PASS=$((PASS+1)); printf 'ok   %s\n' "$DESC"
  else
    FAIL=$((FAIL+1)); FAILED_CASES+=("$DESC")
    printf 'FAIL %s\n' "$DESC"
    printf '     %s\n' "${problems[@]}"
    printf '%s\n' "$combined" | sed 's/^/     | /'
  fi
}

new_case
DESC="bare name that is both a group and a host is refused, both addresses printed"
TARGETS=(g1); WANT_RC=2; WANT_OUT='both a group and a host name'
run_case

new_case
DESC="that refusal names the group form and the host form"
TARGETS=(g1); WANT_RC=2; WANT_OUT='as a host: 1 config conf/g1/g1.conf -> address it as .g1/g1.'
run_case

new_case
DESC="the refusal resolves nothing (it exits before CONF_FILES is reported)"
TARGETS=(g1); WANT_RC=2; WANT_EMPTY=1
run_case

new_case
DESC="trailing slash is an explicit group (g1/)"
TARGETS=("g1/"); WANT_RC=0; WANT_N=3
run_case

new_case
DESC="conf/ prefix is an explicit group (conf/g1)"
TARGETS=("conf/g1"); WANT_RC=0; WANT_N=3
run_case

new_case
DESC="group-qualified name is the single host (g1/g1)"
TARGETS=("g1/g1"); WANT_RC=0; WANT_N=1
run_case

new_case
DESC="explicit file path still works (conf/g1/g1.conf)"
TARGETS=("conf/g1/g1.conf"); WANT_RC=0; WANT_N=1
run_case

new_case
DESC="bare host name with no group of that name resolves to 1 config"
TARGETS=(solo); WANT_RC=0; WANT_N=1
run_case

new_case
DESC="bare group name with no host of that name resolves to the group"
TARGETS=(cluster); WANT_RC=0; WANT_N=2
run_case

new_case
DESC="a host name living in two groups stays refused"
TARGETS=(dup); WANT_RC=2; WANT_OUT='matches [0-9]+ configs in different groups'
run_case

new_case
DESC="unknown target is exit 2, not a silent 0"
TARGETS=(nosuchhost); WANT_RC=2; WANT_OUT='no config file or group found'
run_case

new_case
DESC="all walks every group"
TARGETS=(all); WANT_RC=0; WANT_N=7
run_case

new_case
DESC="explicit host then group drops the duplicate"
TARGETS=("g1/g1" "cluster"); WANT_RC=0; WANT_N=3
run_case

# The shared-tree layout commits conf as a symlink (conf -> ../.nodes). find's
# default -P does not descend a symlink starting point, which resolved "all" to
# zero configs and exited 2; the -H at the find sites is what these cases pin.
mv "$FIX/conf" "$FIX/conf-real"
ln -s conf-real "$FIX/conf"

new_case
DESC="symlinked conf: all still walks every group"
TARGETS=(all); WANT_RC=0; WANT_N=7
run_case

new_case
DESC="symlinked conf: bare host name resolves through the link"
TARGETS=(solo); WANT_RC=0; WANT_N=1
run_case

new_case
DESC="symlinked conf: group/host collision still refused"
TARGETS=(g1); WANT_RC=2; WANT_OUT='both a group and a host name'
run_case

new_case
DESC="symlinked conf: unknown target lists the available groups"
TARGETS=(nosuchhost); WANT_RC=2; WANT_OUT='Available groups: .*cluster'
run_case

rm "$FIX/conf"
mv "$FIX/conf-real" "$FIX/conf"

echo
echo "resolve-config: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || printf '  failed: %s\n' "${FAILED_CASES[@]}"
[ "$FAIL" -eq 0 ]
