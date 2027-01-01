function _rsync-exclude-args(){
  RSYNC_EXCLUDE_ARGS=("--exclude-from=lib/.rsync-exclude")
  local ws_exclude="conf/.rsync-exclude"
  if [ -f "$ws_exclude" ]; then
    RSYNC_EXCLUDE_ARGS+=("--exclude-from=$ws_exclude")
  fi
  if [ -n "${CONF_FILE:-}" ]; then
    local group_exclude="$(dirname "$CONF_FILE")/.rsync-exclude"
    if [ -f "$group_exclude" ] && [ "$group_exclude" != "$ws_exclude" ]; then
      RSYNC_EXCLUDE_ARGS+=("--exclude-from=$group_exclude")
    fi
    local host_exclude="${CONF_FILE%.conf}.exclude"
    if [ -f "$host_exclude" ]; then
      RSYNC_EXCLUDE_ARGS+=("--exclude-from=$host_exclude")
    fi
  fi
}

# $0 <folder> [use_sudo:0|1] — print depth-1 sizes for dry-run inspection
function du-remote(){
  local folder="$1"
  local use_sudo="${2:-0}"
  local prefix=""
  if [ "$use_sudo" -eq 1 ]; then
    prefix="sudo -n "
  fi
  local qfolder
  printf -v qfolder '%q' "$folder"
  ssh -o BatchMode=yes -o ConnectTimeout=6 "$REMOTE_HOST" \
    "if ${prefix}test -e $qfolder; then ${prefix}du -xh --max-depth=1 $qfolder 2>/dev/null | sort -hr; else echo '  (missing: $folder)'; fi" \
    | sed 's/^/  /'
}

# $0 <folder>
function cp-remote(){
  local folder="$1"
  _rsync-exclude-args
  rsync -arzPh $RSYNC_RESUME_FLAG --stats "${RSYNC_EXCLUDE_ARGS[@]}" "$REMOTE_HOST:$folder/" "$BACKUP_DEST/$folder"
}
function cp-sftp(){
  local folder="$1"
  sftp $REMOTE_HOST <<EOF
  cd $folder/..
  get $(basename $folder) $BACKUP_DEST/$folder
  quit
EOF
}
function cp-local(){
  local src_folder="$1"
  local dest_folder="$2"
  _rsync-exclude-args
  rsync -arPh --stats "${RSYNC_EXCLUDE_ARGS[@]}" "$src_folder/" "$dest_folder/"
}
