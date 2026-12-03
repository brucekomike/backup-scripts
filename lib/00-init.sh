# shared init: arg parsing, env checks, config resolution, interactive/silent helpers

# parse [-s|--silent] [-n|--dry-run] from "$@"; sets SILENT, DRY_RUN, POSITIONAL_ARGS
# and mode flags; call at top of an entry script
function parse-args(){
  SILENT=0
  DRY_RUN=0
  POSITIONAL_ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -s) SILENT=1 ;;
      --silent) SILENT=1 ;;
      -n) DRY_RUN=1 ;;
      --dry-run) DRY_RUN=1 ;;
      *) POSITIONAL_ARGS+=("$1") ;;
    esac
    shift
  done

  # -P prompts to restart, which blocks unattended runs
  if [ "$SILENT" -eq 1 ]; then
    RSYNC_RESUME_FLAG="--partial"
    SSH_TTY_FLAG=""
  else
    RSYNC_RESUME_FLAG="-P"
    SSH_TTY_FLAG="-t"
  fi
  # -n asks rsync to report and transfer nothing. Dumps are gated on DRY_RUN at the
  # call sites, because rsync can be read-only while a dump still stages a file on
  # the far side.
  if [ "$DRY_RUN" -eq 1 ]; then
    RSYNC_DRY_FLAG="--dry-run"
  else
    RSYNC_DRY_FLAG=""
  fi
}

# The checkout that holds conf/ and lib/, resolved from this file's own location so
# it is the same whether the caller was launched from a shell, a worktree or cron.
function repo-root(){
  cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." 2>/dev/null && pwd
}

function check-command(){
  command -v "$1" >/dev/null 2>&1
}

function check-remote-command(){
  ssh "$1" "command -v \"$2\" >/dev/null 2>&1"
}

commandlist=(
  "rsync"
  "date"
  "nano"
  "mkdir"
  "ssh"
)

# one timestamp for the whole run, see resolve-backup-dest; override with
# RUN_DATE=YYYYMMDD to resume into an existing dated snapshot
RUN_DATE="${RUN_DATE:-$(date +%Y%m%d)}"

for cmd in "${commandlist[@]}"; do
  if ! check-command "$cmd"; then
    echo "Error: $cmd is not installed." >&2
    exit 1
  fi
done

# ask "prompt": returns success for yes, skips the prompt in silent mode
function ask(){
  local prompt="$1"
  local answer=""
  if [ "$SILENT" -eq 1 ]; then
    echo "$prompt (silent: yes)"
  else
    read -p "$prompt " answer </dev/tty
  fi
  if [[ "$answer" = "Y" || "$answer" = "y" || "$answer" = "" ]]; then
    return 0
  fi
  return 1
}

# ask-always "prompt": always prompts manually, even in silent mode
# (e.g. steps requiring manual password input)
function ask-always(){
  local prompt="$1"
  local answer=""
  read -p "$prompt " answer </dev/tty
  if [[ "$answer" = "Y" || "$answer" = "y" || "$answer" = "" ]]; then
    return 0
  fi
  return 1
}

# Sets BACKUP_ROOT, the store that holds every dated snapshot. It is absolute and it
# is the MAIN checkout's zz-backup, not the caller's: on 2026-11-20 a full 29 GB run
# landed inside an Orca worktree, which is disposable, and nothing said so.
# Override with BACKUP_ROOT=/path (e.g. a mounted store).
function resolve-backup-root(){
  if [ -n "${BACKUP_ROOT:-}" ]; then
    return 0
  fi
  local root main=""
  root="$(repo-root)"
  # the first entry of `git worktree list` is the main working tree, whatever
  # worktree the run happens to be launched from
  if check-command git; then
    main="$(git -C "$root" worktree list --porcelain 2>/dev/null \
      | sed -n -E 's/^worktree (.*)$/\1/p' | head -n1)"
  fi
  if [ -z "$main" ] || [ ! -d "$main" ]; then
    main="$root"
  fi
  BACKUP_ROOT="$main/zz-backup"
}

# sets BACKUP_DEST for a config file: $BACKUP_ROOT/backup-<host>[-suffix]-YYYYMMDD
# configs inside conf/<group>/ get their own subfolder: $BACKUP_ROOT/<group>/backup-<host>...
# RUN_DATE is fixed when the library is sourced: computing it per config split one
# logical snapshot across two dated folders when a group run crossed midnight.
function resolve-backup-dest(){
  local host="$1"
  local suffix="${2:-}"
  local conf_file="${3:-}"
  local conf_dir="$(dirname "$conf_file")"
  local group=""
  resolve-backup-root
  if [[ "$(basename "$conf_dir")" != "conf" ]]; then
    group="$(basename "$conf_dir")/"
  fi
  BACKUP_DEST="$BACKUP_ROOT/${group}backup-${host}${suffix}-${RUN_DATE}"
}

# resolves CONF_FILES from one or more target names, in the order given:
#   conf/<target>.conf (single file) | conf/<target> (single file) | conf/<target>/ (group)
#   all -> every config in every group under conf/ (sorted by group), so one
#          invocation covers the whole fleet
# a bare name (no slash, no conf/ prefix) means:
#   - the group, if conf/<name>/ exists and no conf/*/  <name>.conf exists
#   - the single host, if exactly one group holds <name>.conf and conf/<name>/ does not
#   - an error and exit 2 if it is both, or if two groups hold that host: an ambiguous
#     target is resolved by the operator, never by branch order.
# duplicates are dropped, so `all group/` cannot pull one host twice.
# opens nano for a single new file in interactive mode
function resolve-config(){
  CONF_FILES=()
  local target conf_file found
  for target in "$@"; do
    found=()
    # Accept the path a user reads on screen or in a log, as well as the
    # group-qualified short form: "conf/group/host1.conf",
    # "conf/group/host1" and "group/host1" all name the same host.
    local rel="${target#conf/}"
    if [ "$target" = "all" ]; then
      while IFS= read -r conf_file; do
        found+=("$conf_file")
      # -H: conf is normally a symlink into the shared .nodes tree, and find's
      # default -P refuses to descend a symlink starting point (silently 0 configs).
      done < <(find -H conf -mindepth 2 -type f -name '*.conf' 2>/dev/null | sort)
    elif [[ -f "conf/$rel.conf" ]]; then
      found=("conf/$rel.conf")
    elif [[ -f "conf/$rel" ]]; then
      found=("conf/$rel")
    elif [[ -d "conf/$rel" ]]; then
      # Group vs host collision. A name can be both the conf/<name>/ group AND the
      # host conf/<name>/<name>.conf, and the two readings differ by the whole
      # group's blast radius. The group branch used to win purely because it is tested first, so
      # the command you type to remediate ONE host after a partial failure quietly
      # walked the whole cluster. Neither reading is safe to pick silently: the
      # group over-captures, the host under-captures. Refuse and print both, so the
      # operator spends one retyped command instead of a wrong snapshot. A trailing
      # slash or a conf/ prefix is an explicit group and stays untouched.
      if [[ "$target" != */* ]]; then
        local -a same_name=()
        while IFS= read -r conf_file; do
          same_name+=("$conf_file")
        done < <(find -H conf -mindepth 2 -maxdepth 2 -type f -name "$rel.conf" 2>/dev/null | sort)
        if [ ${#same_name[@]} -gt 0 ]; then
          local n_group
          n_group="$(find "conf/$rel" -type f -name '*.conf' 2>/dev/null | wc -l)"
          echo "Error: '$target' is both a group and a host name - refusing to guess." >&2
          echo "  as a group: $n_group configs under conf/$rel/ -> address it as '$target/' or 'conf/$rel'" >&2
          local short
          for conf_file in "${same_name[@]}"; do
            short="${conf_file#conf/}"; short="${short%.conf}"
            echo "  as a host: 1 config $conf_file -> address it as '$short'" >&2
          done
          echo "  a bare name matching both is never resolved, because silently taking the" >&2
          echo "  group is the wrong blast radius when you are fixing one host." >&2
          exit 2
        fi
      fi
      while IFS= read -r conf_file; do
        found+=("$conf_file")
      done < <(find "conf/$rel" -type f -name '*.conf' 2>/dev/null | sort)
    elif [[ "$rel" != */* ]]; then
      # A bare name with no group is what everyone types, and every config in
      # this fork lives inside a group, so it always used to fail with "no config
      # file or group found" - which made single-host remediation of one failed
      # path cost a whole 16-host group run. Resolve it only when exactly one
      # group has that host: guessing between two groups is not resolving.
      local -a matches=()
      while IFS= read -r conf_file; do
        matches+=("$conf_file")
      done < <(find -H conf -mindepth 2 -maxdepth 2 -type f -name "$rel.conf" 2>/dev/null | sort)
      if [ ${#matches[@]} -eq 1 ]; then
        local short="${matches[0]#conf/}"; short="${short%.conf}"
        echo "Resolved '$target' -> ${matches[0]} (group-qualified form: $short)"
        found=("${matches[0]}")
      elif [ ${#matches[@]} -gt 1 ]; then
        echo "Error: '$target' matches ${#matches[@]} configs in different groups - name the group:" >&2
        printf '  %s\n' "${matches[@]}" >&2
        CONF_FILES=()
        break
      fi
    fi
    if [ "${#found[@]}" -eq 0 ]; then
      CONF_FILES=()
      break
    fi
    CONF_FILES+=("${found[@]}")
  done

  if [ ${#CONF_FILES[@]} -gt 1 ]; then
    local -a unique=()
    local -A seen=()
    for conf_file in "${CONF_FILES[@]}"; do
      if [ -z "${seen[$conf_file]:-}" ]; then
        unique+=("$conf_file")
        seen["$conf_file"]=1
      fi
    done
    CONF_FILES=("${unique[@]}")
  fi

  if [ ${#CONF_FILES[@]} -eq 0 ]; then
    # the "create a config for me" flow only makes sense for exactly one host
    if [ "$SILENT" -eq 1 ] || [ "$#" -ne 1 ]; then
      echo "Error: no config file or group found for: $*" >&2
      echo "Available groups: $(find -H conf -mindepth 1 -maxdepth 1 -type d -printf '%f ' 2>/dev/null)" >&2
      # This produced no data from no host. Under lnmp-full.sh's contract that is
      # a 2, never a 1 - a 1 here reads as "a partial backup of something", and a
      # typo'd target name is how a scheduled run ends up backing up nothing.
      exit 2
    fi
    local conf_base="conf/$1"
    echo "# this is the configuration file for $1" > "$conf_base.conf"
    echo "# put the dirs that need to be backed up in the following format:" >> "$conf_base.conf"
    echo "# /var/www" >> "$conf_base.conf"
    echo "# /etc/nginx" >> "$conf_base.conf"
    echo "# single dir perline" >> "$conf_base.conf"
    echo "# sudo /root  -> pull a path the login user cannot read, with sudo -n rsync" >> "$conf_base.conf"
    echo "# %mariadb  -> trigger a mariadb dump for this host (passwordless unix_socket when sudo -n works)" >> "$conf_base.conf"
    echo "# %postgres [container] -> pg_dumpall on this host, role read from the container's own POSTGRES_USER" >> "$conf_base.conf"
    echo "# %volumes [name-glob...] -> archive each docker volume by streaming sudo tar out over ssh (no helper image); lib/.volume-exclude names what is never taken" >> "$conf_base.conf"
    echo "# %om-ct    -> run the om-ct backup steps for this host" >> "$conf_base.conf"
    echo "# close the editor to start the backup process" >> "$conf_base.conf"
    CONF_FILES=("$conf_base.conf")
  fi

  if [ "$SILENT" -eq 1 ]; then
    echo "Using ${#CONF_FILES[@]} config file(s): ${CONF_FILES[*]}"
  elif [ ${#CONF_FILES[@]} -gt 1 ]; then
    echo "Config group: ${#CONF_FILES[@]} config files:"
    printf '  %s\n' "${CONF_FILES[@]}"
    echo "Edit the conf files directly to modify the group."
  else
    nano "${CONF_FILES[0]}"
  fi
}
