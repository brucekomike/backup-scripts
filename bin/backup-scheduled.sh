#!/usr/bin/env bash
# Unattended entry point for the scheduled cluster backup (cron has almost no
# environment of its own, so this builds the one the fleet needs and nothing else).
#
# $0 [--on YYYY-MM-DD] [-s|--silent] [-n|--dry-run] [target...]
#   --on  only run on this date; exit 0 on any other day. Lets a dated cron line
#         (cron has no year field) fire once instead of every year.
#   target defaults to "all" - every group under conf/, in sorted order.
#
# Exit status is lnmp-full.sh's, never tee's. 0 = every host ran and every denial
# was classified; 1 = documented partial (benign or already root-captured skips, a
# declined path, or an unreachable host - named in the log); 2 = hard failure (real
# gap, failed root capture, failed dump, non-permission rsync error, malformed conf,
# a directive the parser never consumed, or no host producing any data at all).
set -u
umask 027

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1
for lib in lib/*.sh; do
  # shellcheck source=/dev/null
  source "$lib"
done

RUN_ON=""
RUN_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --on)
      RUN_ON="${2:-}"
      shift 2
      ;;
    -s|--silent)
      shift
      ;;
    *)
      RUN_ARGS+=("$1")
      shift
      ;;
  esac
done
# -s is not optional here: without it lnmp-full.sh prompts per path and cron has no
# tty to answer on, so the job would block until it was killed.
if [ ${#RUN_ARGS[@]} -eq 0 ]; then
  RUN_ARGS=("all")
fi
RUN_ARGS=("-s" "${RUN_ARGS[@]}")

stamp(){ date '+%Y-%m-%d %H:%M:%S %z'; }

if [ -n "$RUN_ON" ]; then
  if ! [[ "$RUN_ON" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "$(stamp) ERROR: --on wants YYYY-MM-DD, got '$RUN_ON'." >&2
    exit 2
  fi
  if [ "$(date +%Y-%m-%d)" != "$RUN_ON" ]; then
    echo "$(stamp) today is not $RUN_ON - nothing to do."
    exit 0
  fi
fi

# cron starts a job with a minimal PATH and no session variables at all. TZ only
# labels the log: cron itself fires on the machine's local time, which is CST here.
export PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
export TZ="${TZ:-Asia/Shanghai}"
export HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"

# The fleet key is expected to be passphrase-free, so ssh-add on it needs no prompt
# at all. The failure that actually bites a scheduled run is an agent that is up but
# holds no identities. SSH_AUTH_SOCK is not exported to cron, so point it at whichever
# running agent actually has a key loaded - an empty agent still fails every auth with
# "Permission denied (publickey)", and 25 lines of "rsync not available" would be a
# very misleading log.
function usable-agent-socket(){
  local uid sock
  uid="$(id -u)"
  for sock in "${SSH_AUTH_SOCK:-}" "/run/user/$uid/gcr/ssh" \
              "/run/user/$uid/openssh_agent" "/run/user/$uid/.ssh/agent.socket"; do
    if [ -n "$sock" ] && [ -S "$sock" ] && SSH_AUTH_SOCK="$sock" ssh-add -l >/dev/null 2>&1; then
      printf '%s\n' "$sock"
      return 0
    fi
  done
  return 1
}
if SSH_AUTH_SOCK="$(usable-agent-socket)"; then
  export SSH_AUTH_SOCK
  echo "$(stamp) ssh agent: $SSH_AUTH_SOCK ($(ssh-add -l | grep -c . ) key(s))"
else
  echo "$(stamp) ERROR: no ssh agent with a loaded identity is reachable." >&2
  echo "  Fix: ssh-add <your fleet key> (a passphrase-free key needs no prompt)." >&2
  exit 1
fi

resolve-backup-root
LOG_DIR="$BACKUP_ROOT/logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/backup-$(date +%Y%m%d-%H%M%S).log"

# A 25 GB run can outlast its own slot; two overlapping runs against the same
# snapshot directory is how a backup starts lying about itself.
exec 9>"$LOG_DIR/backup.lock" || exit 1
if ! flock -n 9; then
  echo "$(stamp) ERROR: another backup still holds $LOG_DIR/backup.lock - this run is skipped." >&2
  exit 1
fi

echo "$(stamp) start: ./lnmp-full.sh ${RUN_ARGS[*]}"
echo "$(stamp) store: $BACKUP_ROOT (main checkout's zz-backup unless BACKUP_ROOT says otherwise)"
# PIPESTATUS, not $? - through a pipe $? is tee's status and tee never fails.
./lnmp-full.sh "${RUN_ARGS[@]}" 2>&1 | tee "$LOG"
rc="${PIPESTATUS[0]}"
echo "$(stamp) exit=$rc log=$LOG" | tee -a "$LOG"
exit "$rc"
