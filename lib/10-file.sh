# $1 = absolute remote path; returns rsync's exit status so callers can fail loudly
function cp-remote(){
  local folder="$1"
  rsync -arzPh $RSYNC_RESUME_FLAG $RSYNC_DRY_FLAG --stats --exclude-from=lib/.rsync-exclude $REMOTE_HOST:$folder/ $BACKUP_DEST/$folder
}
# Root-elevated pull for paths the login user cannot read. A plain cp-remote loses
# those silently (rsync exits 23 and the sender just skips them), and the copies
# land under $BACKUP_DEST/sudo so a restore can tell privileged from ordinary files.
# Files cannot use the trailing-slash form, so the two cases differ.
function cp-remote-sudo(){
  local folder="$1"
  if ssh $REMOTE_HOST "test -d '$folder'"; then
    mkdir -p "$BACKUP_DEST/sudo$folder"
    rsync -arzPh $RSYNC_RESUME_FLAG $RSYNC_DRY_FLAG --stats --rsync-path="sudo -n rsync" --exclude-from=lib/.rsync-exclude $REMOTE_HOST:$folder/ $BACKUP_DEST/sudo$folder
  else
    mkdir -p "$BACKUP_DEST/sudo$(dirname "$folder")"
    rsync -arzPh $RSYNC_RESUME_FLAG $RSYNC_DRY_FLAG --stats --rsync-path="sudo -n rsync" $REMOTE_HOST:$folder $BACKUP_DEST/sudo$(dirname "$folder")/
  fi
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
  rsync -arPh --stats --exclude-from=lib/.rsync-exclude $src_folder/ $dest_folder/
}
