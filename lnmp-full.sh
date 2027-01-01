#!/usr/bin/env bash
# $0 [-s|--silent] [-n|--dry-run] (--full | <target>)
for lib in lib/*.sh; do
  source "$lib"
done
parse-args "$@"
if [ "$FULL" -eq 1 ]; then
  if [ ${#POSITIONAL_ARGS[@]} -ne 0 ]; then
    echo "Usage: $0 [-s|--silent] [-n|--dry-run] (--full | <target>)"
    exit 1
  fi
  REMOTE_TARGET=""
else
  if [ ${#POSITIONAL_ARGS[@]} -ne 1 ]; then
    echo "Usage: $0 [-s|--silent] [-n|--dry-run] (--full | <target>)"
    exit 1
  fi
  REMOTE_TARGET="${POSITIONAL_ARGS[0]}"
fi
resolve-config

if [ "$DRY_RUN" -eq 0 ]; then
  for CONF_FILE in "${CONF_FILES[@]}"; do
    # REMOTE_HOST is the ssh host: the config file name without .conf
    REMOTE_HOST="$(basename "${CONF_FILE%.conf}")"
    resolve-backup-dest "$REMOTE_HOST" "" "$CONF_FILE"

    if ! check-remote-command "$REMOTE_HOST" "rsync"; then
      echo "Error: rsync is not installed on $REMOTE_HOST." >&2
      exit 1
    fi
  done
fi

for CONF_FILE in "${CONF_FILES[@]}"; do
  # REMOTE_HOST is the ssh host: the config file name without .conf
  REMOTE_HOST="$(basename "${CONF_FILE%.conf}")"
  resolve-backup-dest "$REMOTE_HOST" "" "$CONF_FILE"

  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$BACKUP_DEST"
  fi

  echo "=== $CONF_FILE ==="
  # mapfile keeps a final line that has no trailing newline (read -r would drop it)
  mapfile -t CONF_LINES < "$CONF_FILE"
  for line in "${CONF_LINES[@]}"; do
    # trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" || "$line" =~ ^# ]]; then
      continue
    fi
    if [[ "$line" == "%om-ct" ]]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] would run %om-ct"
      else
        backup-om-ct
      fi
      continue
    fi
    if [[ "$line" == "%mariadb" ]]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] would run %mariadb"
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
        ssh-dump-mariadb
      else
        echo "mariadb backup skipped."
      fi
      continue
    fi
    if [[ "$line" == %* ]]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] would run $line"
        continue
      fi
    fi
    USE_SUDO=0
    if [[ "$line" == sudo\ * ]]; then
      USE_SUDO=1
      line="${line#sudo }"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "--- $REMOTE_HOST:$line ---"
      du-remote "$line" "$USE_SUDO"
      continue
    fi
    if ask "backup $line? [Y/n]"; then
      echo "Backing up $line..."
      mkdir -p "$BACKUP_DEST/$line"
      cp-remote "$line"
    else
      echo "$line skipped."
    fi
  done
done
