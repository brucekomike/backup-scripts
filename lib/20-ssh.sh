# mariadb-dump on current installs, mysqldump on older ones
function remote-dump-bin(){
  local bin
  for bin in mariadb-dump mysqldump; do
    if check-remote-command "$REMOTE_HOST" "$bin"; then
      echo "$bin"
      return 0
    fi
  done
  return 1
}

# root@localhost authenticating with the unix_socket plugin needs no password,
# but it does need to be OS root - passwordless sudo is what makes that unattended
function mariadb-socket-available(){
  ssh "$REMOTE_HOST" "sudo -n true" >/dev/null 2>&1
}

# dumps over the unix socket when MARIADB_SOCKET=1, otherwise asks for the root password
function ssh-dump-mariadb(){
  local bin
  if ! bin="$(remote-dump-bin)"; then
    echo "Error: neither mariadb-dump nor mysqldump found on $REMOTE_HOST." >&2
    return 1
  fi

  if [ "${MARIADB_SOCKET:-0}" -eq 1 ]; then
    echo "dumping all databases as root over the unix socket..."
    # the redirect is done by the login shell, so mariadb.sql stays owned by the login user
    if ssh $REMOTE_HOST -C "sudo -n $bin --all-databases > mariadb.sql"; then
      fetch-mariadb-dump
      return 0
    fi
    # a failed dump leaves a truncated file that --ignore-existing would keep forever
    ssh $REMOTE_HOST "rm -f mariadb.sql"
    if [ "${SILENT:-0}" -eq 1 ]; then
      echo "Error: unix_socket dump failed and --silent cannot type the root password." >&2
      return 1
    fi
    echo "unix_socket dump failed, falling back to the root password." >&2
  fi

  ssh $REMOTE_HOST $SSH_TTY_FLAG -C "$bin -u root -p --all-databases > mariadb.sql"
  fetch-mariadb-dump
}

function fetch-mariadb-dump(){
  rsync -arz $RSYNC_RESUME_FLAG --stats --ignore-existing $REMOTE_HOST:mariadb.sql $BACKUP_DEST/
  ssh $REMOTE_HOST $SSH_TTY_FLAG -C "rm mariadb.sql"
}

# --- postgres ---------------------------------------------------------------------

# How to reach the docker daemon on $REMOTE_HOST. Some hosts have the login
# in the docker group; others do not, so fall back to passwordless sudo rather than
# losing that dump.
function remote-docker-cmd(){
  if ssh -n "$REMOTE_HOST" "docker ps -q" >/dev/null 2>&1; then
    echo "docker"
  elif ssh -n "$REMOTE_HOST" "sudo -n docker ps -q" >/dev/null 2>&1; then
    echo "sudo -n docker"
  else
    return 1
  fi
}

# pg_dumpall skips every database the role cannot read and still exits 0, so a
# non-superuser role has to be rejected instead of trusted.
function postgres-probe-superuser(){
  local psql_cmd="$1" answer
  answer="$(ssh -n "$REMOTE_HOST" "$psql_cmd --no-password -Atc 'select rolsuper from pg_roles where rolname=current_user'" 2>/dev/null | tr -d '[:space:]')"
  [ "$answer" = "t" ]
}

# %postgres [container]: stream a whole-cluster pg_dumpall into the snapshot.
# The role always comes from the container's own POSTGRES_USER, never from a literal:
# hosts run whatever role their image created, and `-U postgres` fails on any image
# that did not create it with `role "postgres" does not exist`. With no container the
# dump targets the host cluster as the postgres OS user.
# Unlike %mariadb this stages nothing on the production host - the dump is piped
# through ssh straight into the store.
function ssh-dump-postgres(){
  local container="${1:-}"
  local label role exec_cmd psql_cmd dump_cmd out tmp marker tail_bytes bytes
  # pg_dumpall's own final line, verified across PG 12, 15 and 17. It is NOT
  # pg_dump's "-- PostgreSQL database dump complete":
  # pg_dumpall embeds one of those per database, so matching that string passes on a
  # dump truncated inside its last database.
  marker="-- PostgreSQL database cluster dump complete"

  if [ -n "$container" ]; then
    label="$container"
    if ! exec_cmd="$(remote-docker-cmd)"; then
      echo "Error: cannot run docker on $REMOTE_HOST, with or without sudo -n." >&2
      return 1
    fi
    role="$(ssh -n "$REMOTE_HOST" "$exec_cmd exec $container printenv POSTGRES_USER" 2>/dev/null | tr -d '[:space:]')"
    # the role is interpolated into a remote command line, so it must look like one
    if ! [[ "$role" =~ ^[A-Za-z0-9_-]+$ ]]; then
      echo "Error: container $container on $REMOTE_HOST gave no usable POSTGRES_USER." >&2
      return 1
    fi
    psql_cmd="$exec_cmd exec $container psql -U $role -d postgres"
    dump_cmd="$exec_cmd exec $container pg_dumpall --no-password -U $role"
  else
    label="host-cluster"
    role="postgres (OS peer)"
    psql_cmd="cd / && sudo -n -u postgres psql"
    dump_cmd="cd / && sudo -n -u postgres pg_dumpall --no-password"
  fi

  if ! postgres-probe-superuser "$psql_cmd"; then
    echo "Error: $REMOTE_HOST/$label: role '$role' is not a superuser, so pg_dumpall would silently omit databases." >&2
    return 1
  fi

  out="$BACKUP_DEST/postgres/${label}-pgall.sql"
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    echo "DRY-RUN: would run: ssh $REMOTE_HOST \"$dump_cmd\" > $out"
    return 0
  fi

  echo "dumping postgres '$label' on $REMOTE_HOST as $role..."
  mkdir -p "$(dirname "$out")"
  tmp="$out.part"
  if ! ssh "$REMOTE_HOST" -C "$dump_cmd" > "$tmp"; then
    rm -f "$tmp"
    echo "Error: pg_dumpall failed on $REMOTE_HOST ($label); nothing kept." >&2
    return 1
  fi
  # A truncated dump is worse than a missing one: it restores cleanly and quietly
  # loses everything after the cut, so check the bytes the dump ends with.
  bytes="$(stat -c %s "$tmp" 2>/dev/null || echo 0)"
  tail_bytes="$(tail -c 200 "$tmp")"
  if [ "$bytes" -lt 100 ] || [[ "$tail_bytes" != *"$marker"* ]]; then
    rm -f "$tmp"
    echo "Error: dump of $label on $REMOTE_HOST ended without its completion marker; discarded $bytes bytes." >&2
    return 1
  fi
  mv "$tmp" "$out"
  echo "OK: ${bytes} bytes -> $out"
}

function backup-om-ct(){
  if ask "backup ct configs? [Y/n]"; then
    ssh $SSH_TTY_FLAG "$REMOTE_HOST" "./om-ct/bin/back-configs.sh"
  else
    echo "ct configs backup skipped."
  fi

  if ask "download config backups? [Y/n]"; then
    mkdir -p "$BACKUP_DEST"
    rsync -arz $RSYNC_RESUME_FLAG --stats --ignore-existing $REMOTE_HOST:back-configs $BACKUP_DEST/
  else
    echo "download config backups skipped."
  fi

  if ask "backup ct volumes? [Y/n]"; then
    ssh $SSH_TTY_FLAG "$REMOTE_HOST" "./om-ct/bin/back-volumes.sh"
  else
    echo "ct volumes backup skipped."
  fi

  if ask "download volume backups? [Y/n]"; then
    mkdir -p "$BACKUP_DEST"
    rsync -arz $RSYNC_RESUME_FLAG --stats --ignore-existing $REMOTE_HOST:back-volumes $BACKUP_DEST/
  else
    echo "download volume backups skipped."
  fi

  if ask "purge backups? [Y/n]"; then
    ssh $REMOTE_HOST "rm -rf back-configs back-volumes"
  else
    echo "purge backups skipped."
  fi
}
# --- docker volumes ---------------------------------------------------------------

# %volumes [name-or-glob ...]: capture named docker VOLUMES, generically, with no
# helper image and nothing staged on the production host.
#
# Why not the om-ct reference implementation's `docker run -v vol:/source:ro alpine
# tar czf`: it needs an image, and a fleet may have no way to get one — no node
# carries registry credentials and there may be no Docker Hub egress at all. Reaching
# the data through the filesystem instead removes the image, the container, the
# /root staging directory and the double-gzip from the design.
#
# Every volume is read through `sudo -n tar`, never through an unprivileged test:
# /var/lib/docker/volumes is mode 711, so `[ -d <mountpoint> ]` as the login user
# answers "absent" for volumes that hold 25 GB. All fleet hosts have passwordless
# sudo, so the privilege is available; the probe has to be privileged too or the
# run reports a host as empty when it is only unreadable.
# One line per volume name on $REMOTE_HOST. Returns non-zero when the LISTING
# failed, which is a different claim from "this host has no volumes" - conflating
# the two is half of how a run used to look green while capturing nothing.
function docker-volume-names(){
  local exec_cmd="$1" out
  if ! out="$(ssh -n "$REMOTE_HOST" "$exec_cmd volume ls -q" 2>/dev/null)"; then
    return 1
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# The mountpoint docker reports for one volume; empty output means docker reports
# none. inspect is the only thing that knows a non-default graph root, so the path
# is never assembled from $DockerRootDir/volumes/<name>/_data.
function docker-volume-mountpoint(){
  local exec_cmd="$1" name="$2" mp
  if ! mp="$(ssh -n "$REMOTE_HOST" "$exec_cmd volume inspect -f '{{.Mountpoint}}' '$name'" 2>/dev/null)"; then
    return 1
  fi
  [ -n "$mp" ] && [ "$mp" != "<no value>" ] || mp=""
  printf '%s\n' "$mp"
}

# Returns 0 with the archive verified by reading it back, non-zero otherwise.
function volume-archive-fetch(){
  local name="$1" mp="$2" out="$3"
  local tmp="$out.part" bytes members
  # -n is load-bearing: without it ssh inherits this loop's stdin and swallows the
  # remaining volumes, so a two-volume host comes back "1 listed, 1 archived" and
  # reads as clean while silently dropping the rest.
  if ! ssh -n "$REMOTE_HOST" -C "sudo -n tar -C '$mp' -czf - ." > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    echo "Error: $REMOTE_HOST volume '$name': tar over ssh returned non-zero." >&2
    return 1
  fi
  bytes="$(stat -c %s "$tmp" 2>/dev/null || echo 0)"
  # An exit code here would say nothing: gzip truncates silently and tar can emit
  # an empty-but-valid stream for a directory it could not read. So the artifact
  # is opened and counted.
  if ! gzip -t "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    echo "Error: $REMOTE_HOST volume '$name': archive failed gzip integrity test ($bytes B discarded)." >&2
    return 1
  fi
  members="$(tar -tzf "$tmp" 2>/dev/null | wc -l)"
  if [ "$members" -lt 1 ]; then
    rm -f "$tmp"
    echo "Error: $REMOTE_HOST volume '$name': archive lists no members ($bytes B discarded)." >&2
    return 1
  fi
  mv "$tmp" "$out"
  printf '%s\t%s\t%s\n' "$name" "$bytes" "$members"
}

# %volumes driver. Appends each uncaptured volume to the VOLUME_GAPS array
# declared by lnmp-full.sh (this file is sourced into that shell), so a volume
# that was listed but not archived is reported by name in the closing report and
# pushes the run to exit 2. Returns non-zero if any requested volume was lost -
# including the case where a filter matched none of the host's volumes, which used
# to return 0 with no archives and no manifest at all.
#
# Deliberately NOT a `set -e` loop over `docker volume ls -q`: in the om-ct
# reference, one volume that disappears between the listing and the `docker run`
# aborts the whole script, and because its workdir is removed by an EXIT trap the
# volumes that already succeeded are destroyed with it - a partial failure there
# loses everything, not just the one volume. Here every failure is per-volume.
function backup-docker-volumes(){
  local filters=("$@")
  local dest="$BACKUP_DEST/docker-volumes"
  local manifest="$dest/volumes.txt"
  local pairs="" name mp line bytes members e exec_cmd listing n f keep shown shown_n
  local total=0 host_total=0 ok=0 failed=0 skipped_excluded=0
  local -a names=() matched=() excludes=()
  # union of the shipped generic rules and the site overlay in the conf tree
  local ef
  for ef in lib/.volume-exclude conf/.volume-exclude; do
    if [ -f "$ef" ]; then
      while IFS= read -r e; do
        e="${e#"${e%%[![:space:]]*}"}"; e="${e%"${e##*[![:space:]]}"}"
        [ -z "$e" ] || [[ "$e" == \#* ]] || excludes+=("$e")
      done < "$ef"
    fi
  done

  if ! exec_cmd="$(remote-docker-cmd)"; then
    echo "Error: cannot run docker on $REMOTE_HOST, with or without sudo -n." >&2
    VOLUME_GAPS+=("$REMOTE_HOST %volumes${filters:+ ${filters[*]}}: docker unusable, the host's volumes were never listed")
    return 1
  fi
  if ! listing="$(docker-volume-names "$exec_cmd")"; then
    echo "Error: $REMOTE_HOST %volumes: docker volume ls failed - an UNKNOWN volume set is not an EMPTY one." >&2
    VOLUME_GAPS+=("$REMOTE_HOST %volumes${filters:+ ${filters[*]}}: volume listing failed, nothing was enumerated")
    return 1
  fi
  while IFS= read -r n; do
    [ -n "$n" ] && names+=("$n")
  done <<< "$listing"
  host_total=${#names[@]}

  # Filters are GLOBS against the volume name, not prefixes: an exact name matches
  # itself and a user who wants a family writes "app_*". Prefix matching would
  # silently widen one name into everything sharing it, and a method that grabs
  # extra 25 GB volumes on a guess is worse than one that grabs too few and reports
  # which ones it left - as long as "too few" is actually reported, which is what
  # the zero-match case below exists to guarantee.
  if [ ${#filters[@]} -gt 0 ]; then
    for n in ${names[@]+"${names[@]}"}; do
      keep=0
      for f in "${filters[@]}"; do
        # shellcheck disable=SC2053
        [[ "$n" == $f ]] && { keep=1; break; }
      done
      [ "$keep" -eq 1 ] && matched+=("$n")
    done
    if [ ${#matched[@]} -eq 0 ]; then
      # The silent-green case this function used to return 0 on: the directive
      # parsed and ran, so the consumption proof cannot see it, yet zero archives
      # and (previously) no manifest at all were produced. Requested data that is
      # in no artifact is a named gap, exactly like a volume that failed its
      # integrity check - it just needs the host's own names printed too, or the
      # operator has nothing to correct the typo with.
      echo "GAP: $REMOTE_HOST %volumes ${filters[*]}: matched 0 of $host_total volume(s) on this host - nothing archived." >&2
      if [ "$host_total" -gt 0 ]; then
        shown=""; shown_n=0
        for n in "${names[@]}"; do
          shown_n=$((shown_n+1))
          [ "$shown_n" -gt 8 ] && continue
          shown="$shown${shown:+ }$n"
        done
        [ "$host_total" -gt 8 ] && shown="$shown (+$((host_total-8)) more)"
        echo "  this host's volumes: $shown" >&2
      else
        echo "  this host reports no docker volumes at all." >&2
      fi
      mkdir -p "$dest"
      printf '%s\t%s\t%s\t%s\n' 'FILTER-MISS' '-' '-' \
        "GAP: filter(s) '${filters[*]}' matched 0 of $host_total volumes on $REMOTE_HOST" > "$manifest"
      VOLUME_GAPS+=("$REMOTE_HOST %volumes ${filters[*]}: matched 0 of $host_total volumes - the named data is in no artifact")
      return 1
    fi
  else
    matched=(${names[@]+"${names[@]}"})
  fi

  if [ "$host_total" -eq 0 ]; then
    echo "no docker volumes on $REMOTE_HOST"
    return 0
  fi

  pairs=""
  for n in "${matched[@]}"; do
    mp="$(docker-volume-mountpoint "$exec_cmd" "$n")" || mp=""
    pairs+="$n"$'\t'"$mp"$'\n'
  done

  mkdir -p "$dest"
  : > "$manifest"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    name="${line%%	*}"
    mp="${line#*	}"
    total=$((total+1))
    for e in ${excludes[@]+"${excludes[@]}"}; do
      # shellcheck disable=SC2053
      if [[ "$name" == $e ]]; then
        echo "EXCLUDED volume '$name' on $REMOTE_HOST (volume-exclude rule: $e)"
        printf '%s\t-\t-\tSKIP excluded-by-rule %s\n' "$name" "$e" >> "$manifest"
        skipped_excluded=$((skipped_excluded+1))
        continue 2
      fi
    done
    if [ -z "$mp" ]; then
      echo "SKIPPED volume '$name' on $REMOTE_HOST: docker reports no Mountpoint (non-local driver or a container-backed volume) - tar has no path to read." >&2
      VOLUME_GAPS+=("$REMOTE_HOST volume $name: no Mountpoint reported, not captured")
      failed=$((failed+1))
      printf '%s\t-\t-\tSKIP no-mountpoint\n' "$name" >> "$manifest"
      continue
    fi
    echo "  volume $name <- $mp"
    if read -r _n bytes members < <(volume-archive-fetch "$name" "$mp" "$dest/$name.tar.gz"); then
      ok=$((ok+1))
      printf '%s\t%s\t%s\t%s\n' "$name" "$bytes" "$members" "$mp" >> "$manifest"
      echo "  OK $name: $bytes B, $members members"
    else
      failed=$((failed+1))
      VOLUME_GAPS+=("$REMOTE_HOST volume $name ($mp): archive failed integrity check, discarded")
      printf '%s\t-\t-\tFAIL %s\n' "$name" "$mp" >> "$manifest"
    fi
  done <<< "$pairs"

  echo "docker volumes on $REMOTE_HOST: $total selected of $host_total on the host, $ok archived, $skipped_excluded excluded by rule, $failed not captured (manifest $manifest)"
  [ "$failed" -eq 0 ]
}
