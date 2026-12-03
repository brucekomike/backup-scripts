#!/usr/bin/env bash
# $0 [-s|--silent] [-n|--dry-run] <target> [<target>...]
# A target is conf/<name>.conf, conf/<name> or a conf/<name>/ group; "all" runs
# every group under conf/, in sorted order, as one snapshot.
#
# Exit codes - this is the contract, and it is deliberately not "0 or 1":
#   0  every host ran, every configured path transferred completely, and every
#      rsync permission denial was classified below.
#   1  documented partial: some hosts captured data and the run lost only things
#      that are named and accounted for - a denial already captured as root under
#      <dest>/sudo/, a denial benign by rule, a path the operator declined at the
#      prompt, or a host that was unreachable.
#   2  hard failure: NO host produced any data; or a real gap (a denied path no
#      root capture covers); or a failed root capture; or a failed dump; or a
#      %volumes filter that matched none of the host's volumes (0 archives from a
#      directive that parsed and ran is missing data, not a clean skip); or a
#      non-permission rsync error; or an rc=23 that reported no denial at all
#      (unattributed); or a malformed conf line; or a conf whose directives the
#      parser never consumed.
# An unreachable host is NEVER benign and never counted as coverage: nothing was
# captured there and nothing was classified. It holds the run at 1 when other
# hosts succeeded - one transient ssh reset must not zero an entire fleet run,
# which is what nearly happened on 2026-11-24 - and takes it to 2 when no host at
# all produced data.
# Never 0 on a partial run, never a bare 1 without the classified lists.
ENTRY_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# conf/ and lib/ are both read relative to the working directory, so pin it to this
# checkout - cron starts a job in $HOME, not here.
cd "$ENTRY_DIR" || exit 2
for lib in lib/*.sh; do
  source "$lib"
done
parse-args "$@"
if [ ${#POSITIONAL_ARGS[@]} -lt 1 ]; then
  echo "Usage: $0 [-s|--silent] [-n|--dry-run] <target> [<target>...]"
  echo "  target: a conf/ file, a conf/ group folder, or 'all' for every group"
  exit 2
fi
resolve-config "${POSITIONAL_ARGS[@]}"
resolve-backup-root
echo "Backup root: $BACKUP_ROOT"
echo "Snapshot date: $RUN_DATE"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "DRY RUN: rsync reports only, no dump is taken. The local snapshot folders are"
  echo "still created (rsync will not receive into a missing directory) - point"
  echo "BACKUP_ROOT somewhere disposable if that matters."
fi

FAILED_PATHS=()    # "host|conf-line|rsync-rc" plain sweeps that did not finish
HARD_FAILURES=()   # anything that forces exit 2
CAPTURED_SUDO=()   # "host|path" pulled with --rsync-path="sudo -n rsync"
DENIED_PATHS=()    # "host|conf-line|path" every (13) permission denial seen
UNREACHABLE_HOSTS=()  # dropped in pre-flight: no data there, no classification
HOSTS_RAN=0        # confs that got past pre-flight and were actually walked

# Directive consumption, across the whole run. A conf that lists a directive the
# parser never reached is the exact failure mode that made the 2026-11-24 re-run
# look greener than 2026-11-23 while capturing no database at all.
SUDO_PARSED=0;  SUDO_RUNS=0;  SUDO_SKIPPED=0
PG_PARSED=0;    PG_RAN=0;     PG_SKIPPED=0
MD_PARSED=0;    MD_RAN=0;     MD_SKIPPED=0
VOL_PARSED=0;   VOL_RAN=0;    VOL_SKIPPED=0
VOLUME_GAPS=()   # per-volume skips: unreadable, driver-less, or failed stream
DUMP_FAILURES=() # real gaps: a dump that did not land has no other coverage

# a conf line that needs root on the far side, e.g. "sudo /root".
# canonical form: lowercase "sudo", whitespace, absolute path. This is the ONE
# convention; "#SUDO /x" in the confs stays inert documentation on purpose.
function needs-sudo-line(){
  [[ "$1" =~ ^sudo[[:space:]]+/ ]]
}
# an ACTIVE line that only looks like the directive (uppercase SUDO, relative
# path, ...) would match nothing in the main loop: the run then looks clean
# while skipping exactly the paths the directive was there to capture. Fail
# the whole run instead of guessing.
function malformed-sudo-line(){
  local trimmed
  trimmed="${1#"${1%%[![:space:]]*}"}"
  [[ "$trimmed" =~ ^[Ss][Uu][Dd][Oo] ]] && ! needs-sudo-line "$trimmed"
}

function host-skipped(){
  local h
  for h in "${UNREACHABLE_HOSTS[@]}"; do
    [ "${h%% *}" = "$1" ] && return 0
  done
  return 1
}

# --- pre-flight -------------------------------------------------------------------
# Unattended runs drop the bad host and keep going: one machine that is down or has
# no rsync must not cost the whole fleet its snapshot. Interactive runs still stop,
# because there is a human here to fix it. Either way the host is named as a REAL
# GAP in the closing report - never as coverage - and the exit rule in the header
# decides between 1 and 2.
for CONF_FILE in "${CONF_FILES[@]}"; do
  # REMOTE_HOST is the ssh host: the config file name without .conf
  REMOTE_HOST="$(basename "${CONF_FILE%.conf}")"
  resolve-backup-dest "$REMOTE_HOST" "" "$CONF_FILE"

  if ! check-remote-command "$REMOTE_HOST" "rsync"; then
    if [ "$SILENT" -eq 1 ]; then
      echo "Warning: rsync not available on $REMOTE_HOST - skipping $CONF_FILE." >&2
      UNREACHABLE_HOSTS+=("$REMOTE_HOST (no rsync over ssh)")
      continue
    fi
    echo "Error: rsync is not installed on $REMOTE_HOST." >&2
    exit 2
  fi
  # fail here rather than halfway through a run that already cost minutes
  if grep -qE '^[[:space:]]*sudo[[:space:]]+/' "$CONF_FILE"; then
    if ! ssh "$REMOTE_HOST" "sudo -n true" >/dev/null 2>&1; then
      if [ "$SILENT" -eq 1 ]; then
        echo "Warning: no passwordless sudo on $REMOTE_HOST - skipping $CONF_FILE." >&2
        UNREACHABLE_HOSTS+=("$REMOTE_HOST (sudo paths, no passwordless sudo)")
        continue
      fi
      echo "Error: $CONF_FILE lists sudo paths but $REMOTE_HOST has no passwordless sudo." >&2
      exit 2
    fi
  fi
  while IFS= read -r line; do
    if malformed-sudo-line "$line"; then
      echo "Error: $CONF_FILE has a malformed sudo directive: '$line'" >&2
      echo "  only lowercase 'sudo /absolute/path' is consumed by the parser." >&2
      exit 2
    fi
  done < "$CONF_FILE"
done

# --- capture ----------------------------------------------------------------------
for CONF_FILE in "${CONF_FILES[@]}"; do
  REMOTE_HOST="$(basename "${CONF_FILE%.conf}")"
  if host-skipped "$REMOTE_HOST"; then
    echo "=== $CONF_FILE === SKIPPED (pre-flight failed) - nothing captured, nothing classified"
    continue
  fi
  HOSTS_RAN=$((HOSTS_RAN+1))
  resolve-backup-dest "$REMOTE_HOST" "" "$CONF_FILE"

  # rsync --dry-run still refuses to receive into a directory that does not exist,
  # so the local snapshot folders are created in a dry run too. Nothing from the
  # fleet lands in them.
  mkdir -p "$BACKUP_DEST"

  echo "=== $CONF_FILE -> $BACKUP_DEST ==="
  # mapfile keeps a final line that has no trailing newline (read -r would drop it)
  mapfile -t CONF_LINES < "$CONF_FILE"
  conf_sudo_parsed=0; conf_sudo_runs=0; conf_sudo_skipped=0; conf_sudo_failed=0
  conf_pg_parsed=0;   conf_pg_runs=0;   conf_pg_skipped=0;   conf_pg_failed=0
  conf_md_parsed=0;   conf_md_runs=0;   conf_md_skipped=0;   conf_md_failed=0
  conf_vol_parsed=0;  conf_vol_runs=0;  conf_vol_skipped=0
  for line in "${CONF_LINES[@]}"; do
    # trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" || "$line" =~ ^# ]]; then
      continue
    fi
    if [[ "$line" == "%om-ct" ]]; then
      # these steps run scripts on the far host, so a dry run must not touch them
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "DRY-RUN: would run the %om-ct steps on $REMOTE_HOST."
        continue
      fi
      backup-om-ct
      continue
    fi
    if [[ "$line" == "%mariadb" ]]; then
      conf_md_parsed=$((conf_md_parsed+1))
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "DRY-RUN: would dump mariadb on $REMOTE_HOST."
        conf_md_runs=$((conf_md_runs+1))
        continue
      fi
      # a unix_socket dump needs no password, so it can run unattended; the
      # password fallback always needs a human at the tty
      MARIADB_SOCKET=0
      asker="ask-always"
      prompt="backup mariadb on $REMOTE_HOST (needs the root password)? [Y/n]"
      if mariadb-socket-available; then
        MARIADB_SOCKET=1
        asker="ask"
        prompt="backup mariadb on $REMOTE_HOST via unix_socket? [Y/n]"
      fi
      if "$asker" "$prompt"; then
        # the dump and its fetch used to report nothing on failure
        if ssh-dump-mariadb; then
          conf_md_runs=$((conf_md_runs+1))
        else
          echo "FAILED: $REMOTE_HOST %mariadb (dump or fetch returned non-zero)" >&2
          conf_md_failed=$((conf_md_failed+1))
          DUMP_FAILURES+=("$REMOTE_HOST %mariadb: no mariadb dump landed")
        fi
      else
        echo "mariadb backup skipped."
        conf_md_skipped=$((conf_md_skipped+1))
      fi
      continue
    fi
    if [[ "$line" == "%postgres" || "$line" == "%postgres "* ]]; then
      pg_container="${line#%postgres}"
      pg_container="${pg_container#"${pg_container%%[![:space:]]*}"}"
      conf_pg_parsed=$((conf_pg_parsed+1))
      if ! ask "backup postgres ${pg_container:-cluster} on $REMOTE_HOST? [Y/n]"; then
        echo "postgres backup skipped."
        conf_pg_skipped=$((conf_pg_skipped+1))
        continue
      fi
      # ssh-dump-postgres gates itself on DRY_RUN: it prints what it would run and
      # stages nothing on the far host, because unlike %mariadb it pipes the dump
      # straight through ssh into the store.
      if ssh-dump-postgres "$pg_container"; then
        conf_pg_runs=$((conf_pg_runs+1))
      else
        # nothing else in the run covers a database: a cold datadir copy is not a
        # consistent dump, so a failed dump is a real gap, never a partial.
        echo "FAILED: $REMOTE_HOST %postgres ${pg_container:-<host cluster>}" >&2
        conf_pg_failed=$((conf_pg_failed+1))
        DUMP_FAILURES+=("$REMOTE_HOST %postgres ${pg_container:-host-cluster}: no consistent dump landed")
      fi
      continue
    fi
    if [[ "$line" == "%volumes" || "$line" == "%volumes "* ]]; then
      read -r _vol _filters <<< "$line"
      conf_vol_parsed=$((conf_vol_parsed+1))
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "DRY-RUN: would enumerate and stream docker volumes on $REMOTE_HOST${_filters:+ (filters: $_filters)}."
        conf_vol_runs=$((conf_vol_runs+1))
        continue
      fi
      if ask "backup docker volumes on $REMOTE_HOST? [Y/n]"; then
        # backup-docker-volumes names every volume it could not take (and every
        # filter that matched nothing) in VOLUME_GAPS itself. Only fall back to a
        # generic line when it failed without naming anything, so the report cannot
        # lose the gap - and so a filter that matched zero volumes is not described
        # as "one or more volumes not captured", which would hide the typo.
        vol_gaps_before=${#VOLUME_GAPS[@]}
        if ! backup-docker-volumes ${_filters:+$_filters}; then
          if [ "${#VOLUME_GAPS[@]}" -eq "$vol_gaps_before" ]; then
            DUMP_FAILURES+=("$REMOTE_HOST %volumes${_filters:+ $_filters}: the directive failed and named no volume (see the error above)")
          fi
        fi
        conf_vol_runs=$((conf_vol_runs+1))
      else
        echo "docker volumes backup skipped."
        conf_vol_skipped=$((conf_vol_skipped+1))
      fi
      continue
    fi
    if needs-sudo-line "$line"; then
      [[ "$line" =~ ^sudo[[:space:]]+(/.*)$ ]]
      folder="${BASH_REMATCH[1]}"
      conf_sudo_parsed=$((conf_sudo_parsed+1))
      if ask "backup $folder as root? [Y/n]"; then
        echo "Backing up $folder (sudo)..."
        if cp-remote-sudo "$folder"; then
          CAPTURED_SUDO+=("$REMOTE_HOST|$folder")
          conf_sudo_runs=$((conf_sudo_runs+1))
        else
          # a refused or broken sudo rule lands here as a non-zero rsync -
          # that is a hard failure, never a silently "documented" skip
          echo "FAILED: $REMOTE_HOST $folder (sudo rsync returned non-zero)" >&2
          conf_sudo_failed=$((conf_sudo_failed+1))
          HARD_FAILURES+=("$REMOTE_HOST sudo $folder: root capture failed")
        fi
      else
        echo "$folder skipped."
        conf_sudo_skipped=$((conf_sudo_skipped+1))
      fi
      continue
    fi
    if ask "backup $line? [Y/n]"; then
      echo "Backing up $line..."
      mkdir -p "$BACKUP_DEST/$line"
      # rsync reports a partial pull as exit 23, which used to vanish here: the
      # unreadable files were skipped and the run still looked successful.
      # keep rsync's stderr so every denial can be classified at the end.
      err_file="$(mktemp)"
      rc=0
      cp-remote "$line" 2>"$err_file" || rc=$?
      cat "$err_file" >&2
      while IFS= read -r denied; do
        DENIED_PATHS+=("$REMOTE_HOST|$line|$denied")
      done < <(sed -nE 's/.* (opendir|to open) "([^"]+)".*Permission denied \(13\).*/\2/p' "$err_file")
      rm -f "$err_file"
      if [ "$rc" -ne 0 ]; then
        echo "FAILED: $REMOTE_HOST $line (rsync returned $rc)" >&2
        FAILED_PATHS+=("$REMOTE_HOST|$line|$rc")
        if [ "$rc" -ne 23 ]; then
          HARD_FAILURES+=("$REMOTE_HOST $line: rsync rc=$rc (not a permission-skip)")
        fi
      fi
    else
      echo "$line skipped."
    fi
  done
  # Consumption proof, per directive family: parsed>0 with runs+skipped+failed==0
  # means the parser never reached those lines at all. A directive that ran and
  # FAILED is counted separately - it is already a real gap or a hard failure with
  # its own message, and reporting it as "never consumed" would blame the parser
  # for what was actually a remote failure. This check exists for the silent no-op:
  # a fleet's sudo lines were inert "#SUDO" comments matching nothing, and its
  # confs carried live-looking %postgres lines against a tool that had no postgres
  # code path at all.
  echo "$CONF_FILE: sudo parsed $conf_sudo_parsed/root $conf_sudo_runs/declined $conf_sudo_skipped/failed $conf_sudo_failed | postgres parsed $conf_pg_parsed/dumped $conf_pg_runs/declined $conf_pg_skipped/failed $conf_pg_failed | mariadb parsed $conf_md_parsed/dumped $conf_md_runs/declined $conf_md_skipped/failed $conf_md_failed | volumes parsed $conf_vol_parsed/ran $conf_vol_runs/declined $conf_vol_skipped"
  for fam in "sudo:$conf_sudo_parsed:$conf_sudo_runs:$conf_sudo_skipped:$conf_sudo_failed" \
             "postgres:$conf_pg_parsed:$conf_pg_runs:$conf_pg_skipped:$conf_pg_failed" \
             "mariadb:$conf_md_parsed:$conf_md_runs:$conf_md_skipped:$conf_md_failed" \
             "volumes:$conf_vol_parsed:$conf_vol_runs:$conf_vol_skipped:0"; do
    name="${fam%%:*}"; rest="${fam#*:}"
    p="${rest%%:*}"; rest="${rest#*:}"
    r="${rest%%:*}"; rest="${rest#*:}"
    k="${rest%%:*}"; fl="${rest##*:}"
    if [ "$p" -gt 0 ] && [ $((r + k + fl)) -eq 0 ]; then
      echo "Error: $CONF_FILE lists $p $name line(s) but none ran." >&2
      echo "  the directive is in the conf and the parser never consumed it." >&2
      exit 2
    fi
  done
  SUDO_PARSED=$((SUDO_PARSED + conf_sudo_parsed))
  SUDO_RUNS=$((SUDO_RUNS + conf_sudo_runs))
  SUDO_SKIPPED=$((SUDO_SKIPPED + conf_sudo_skipped))
  PG_PARSED=$((PG_PARSED + conf_pg_parsed))
  PG_RAN=$((PG_RAN + conf_pg_runs))
  PG_SKIPPED=$((PG_SKIPPED + conf_pg_skipped))
  MD_PARSED=$((MD_PARSED + conf_md_parsed))
  MD_RAN=$((MD_RAN + conf_md_runs))
  MD_SKIPPED=$((MD_SKIPPED + conf_md_skipped))
  VOL_PARSED=$((VOL_PARSED + conf_vol_parsed))
  VOL_RAN=$((VOL_RAN + conf_vol_runs))
  VOL_SKIPPED=$((VOL_SKIPPED + conf_vol_skipped))
done

# --- final report: every partial transfer is classified, nothing silently green ---

# a plain-sweep denial is "documented" when the same host's root capture
# covered that exact path or a parent/child of it
function covered-by-sudo(){
  local host="$1" path="$2" entry cap
  for entry in "${CAPTURED_SUDO[@]}"; do
    [ "${entry%%|*}" = "$host" ] || continue
    cap="${entry#*|}"
    if [ "$cap" = "$path" ] || [[ "$path" == "$cap"/* ]] || [[ "$cap" == "$path"/* ]]; then
      return 0
    fi
  done
  return 1
}

# denials that stay uncaptured ON PURPOSE, with the reason printed in the report.
# Generic rules live here; site-specific ones live in conf/.benign-paths
# (one `glob<TAB>reason` per line), never in this code.
function benign-reason(){
  case "$1" in
    */lost+found|*/lost+found/*)
      echo "ext4 lost+found, no user data"; return 0 ;;
    */.cache|*/.cache/*)
      echo "regenerable pip/package cache"; return 0 ;;
  esac
  local pat reason
  if [ -f conf/.benign-paths ]; then
    while IFS=$'\t' read -r pat reason; do
      [[ -z "$pat" || "$pat" == \#* ]] && continue
      # shellcheck disable=SC2053
      [[ "$1" == $pat ]] && { echo "${reason:-site-declared benign denial}"; return 0; }
    done < conf/.benign-paths
  fi
  return 1
}

DOCUMENTED=()
REAL_GAPS=()
declare -A DENIED_SEEN=()
for d in "${DENIED_PATHS[@]}"; do
  host="${d%%|*}"
  rest="${d#*|}"
  cline="${rest%%|*}"
  dpath="${rest#*|}"
  key="$host $dpath"
  [ -n "${DENIED_SEEN[$key]:-}" ] && continue
  DENIED_SEEN["$key"]=1
  if covered-by-sudo "$host" "$dpath"; then
    DOCUMENTED+=("$host $dpath (from $cline) - already captured as root under .../sudo$dpath")
  elif reason="$(benign-reason "$dpath")"; then
    DOCUMENTED+=("$host $dpath (from $cline) - benign: $reason")
  else
    REAL_GAPS+=("$host $dpath (plain sweep of $cline, no root capture covers it)")
  fi
done
# a dump that did not land has no other coverage in this run at all
if [ ${#DUMP_FAILURES[@]} -gt 0 ]; then
  REAL_GAPS+=("${DUMP_FAILURES[@]}")
fi
# a volume that was enumerated but not archived: the data exists on the host and
# is in no artifact, so it is a gap even though the run continued past it
if [ ${#VOLUME_GAPS[@]} -gt 0 ]; then
  REAL_GAPS+=("${VOLUME_GAPS[@]}")
fi
# a line that failed with rc=23 but reported no (13) denial is unattributed -
# e.g. an attribute/chown failure - and unattributed must never read as benign
for f in "${FAILED_PATHS[@]}"; do
  host="${f%%|*}"
  rest="${f#*|}"
  cline="${rest%%|*}"
  frc="${rest##*|}"
  [ "$frc" = "23" ] || continue
  has_denial=""
  for d in "${DENIED_PATHS[@]}"; do
    if [ "${d%%|*}" = "$host" ] && [[ "$d" == *"|$cline|"* ]]; then
      has_denial=1
      break
    fi
  done
  if [ -z "$has_denial" ]; then
    REAL_GAPS+=("$host $cline: rsync rc=23 with no permission denial reported (unattributed partial transfer)")
  fi
done

echo >&2
echo "=== backup report ===" >&2
echo "hosts: ${#CONF_FILES[@]} configured, $HOSTS_RAN walked, ${#UNREACHABLE_HOSTS[@]} unreachable" >&2
echo "sudo lines: parsed $SUDO_PARSED, captured as root $SUDO_RUNS, declined $SUDO_SKIPPED" >&2
echo "postgres lines: parsed $PG_PARSED, dumped $PG_RAN, declined $PG_SKIPPED" >&2
echo "mariadb lines: parsed $MD_PARSED, dumped $MD_RAN, declined $MD_SKIPPED" >&2
echo "volume lines: parsed $VOL_PARSED, ran $VOL_RAN, declined $VOL_SKIPPED" >&2
if [ "$DRY_RUN" -eq 1 ]; then
  echo "(dry run: the dumped/captured counts above are REPORTED actions - nothing was transferred)" >&2
fi
if [ ${#CAPTURED_SUDO[@]} -gt 0 ]; then
  printf '  root-captured: %s\n' "${CAPTURED_SUDO[@]}" | tr '|' ' ' >&2
fi
if [ ${#UNREACHABLE_HOSTS[@]} -gt 0 ]; then
  echo "unreachable hosts: a REAL GAP, never benign - nothing captured or classified there:" >&2
  printf '  %s\n' "${UNREACHABLE_HOSTS[@]}" >&2
fi
if [ ${#DOCUMENTED[@]} -gt 0 ]; then
  echo "documented partial: ${#DOCUMENTED[@]} denied path(s), every one accounted for:" >&2
  printf '  %s\n' "${DOCUMENTED[@]}" >&2
fi
if [ ${#HARD_FAILURES[@]} -gt 0 ]; then
  echo "hard failures: ${#HARD_FAILURES[@]}:" >&2
  printf '  %s\n' "${HARD_FAILURES[@]}" >&2
fi
if [ ${#REAL_GAPS[@]} -gt 0 ]; then
  echo "real gaps: ${#REAL_GAPS[@]}:" >&2
  printf '  %s\n' "${REAL_GAPS[@]}" >&2
fi

echo >&2
if [ "$HOSTS_RAN" -eq 0 ]; then
  echo "No host produced any data - not a backup." >&2
  echo "exit policy applied: 2 = no host captured data, or any hard failure / real gap." >&2
  exit 2
fi
if [ ${#HARD_FAILURES[@]} -gt 0 ] || [ ${#REAL_GAPS[@]} -gt 0 ]; then
  echo "These are real gaps/hard failures, not a completed backup." >&2
  echo "exit policy applied: 2 = no host captured data, or any hard failure / real gap." >&2
  exit 2
fi
if [ ${#UNREACHABLE_HOSTS[@]} -gt 0 ]; then
  echo "Partial fleet: the hosts named above were lost whole; every other host completed or is documented above." >&2
  echo "exit policy applied: 1 = some hosts succeeded and at least one was unreachable (named above as a real gap, not benign)." >&2
  exit 1
fi
if [ ${#DOCUMENTED[@]} -gt 0 ] || [ "$SUDO_SKIPPED" -gt 0 ] || [ "$PG_SKIPPED" -gt 0 ] || [ "$MD_SKIPPED" -gt 0 ]; then
  echo "Documented partial: complete except the benign/already-captured skips listed above." >&2
  echo "exit policy applied: 1 = every host ran, but a path is declined or only covered by the root capture." >&2
  exit 1
fi
if [ "$DRY_RUN" -eq 1 ]; then
  echo "Dry run finished with no unclassified denial. Read the per-path --stats blocks above before trusting it." >&2
  echo "exit policy applied: 0 = every host ran and every denial classified (dry run: nothing transferred)." >&2
  exit 0
fi
echo "Backup complete: every host ran, every configured path transferred, every denial classified." >&2
echo "Read the per-path --stats blocks above too: a zero exit code never proved a path arrived complete." >&2
echo "Snapshot: $BACKUP_ROOT"
