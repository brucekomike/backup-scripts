#!/usr/bin/env bash
# Installs (or removes) the cron entry that runs bin/backup-scheduled.sh.
#
# $0 (--once YYYY-MM-DD HH:MM | --daily HH:MM | --remove) [--print] [target...]
#   --once   fire at HH:MM on that date only. cron has no year field, so the line
#            repeats every year and backup-scheduled.sh's --on guard is what makes
#            it a single run.
#   --daily  fire at HH:MM every day (the guard is left off).
#   --remove drop the managed block, keep everything else in the crontab.
#   --print  show what would be written; change nothing.
#   target   what to back up (default: all).
#
# Only the block between the two marker lines is ever touched, and the crontab that
# existed before a change is copied into the backup store first.
set -u

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1
# shellcheck source=/dev/null
source lib/00-init.sh

MODE=""
ON_DATE=""
CLOCK=""
PRINT_ONLY=0
TARGETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --once)   MODE="once";  ON_DATE="${2:-}"; CLOCK="${3:-}"; shift 3 ;;
    --daily)  MODE="daily"; CLOCK="${2:-}"; shift 2 ;;
    --remove) MODE="remove"; shift ;;
    --print)  PRINT_ONLY=1; shift ;;
    *)        TARGETS+=("$1"); shift ;;
  esac
done
if [ ${#TARGETS[@]} -eq 0 ]; then
  TARGETS=("all")
fi
[ "$MODE" = "remove" ] || [ -n "$MODE" ] || {
  echo "Usage: $0 (--once YYYY-MM-DD HH:MM | --daily HH:MM | --remove) [--print] [target...]" >&2
  exit 2
}

BLOCK_BEGIN="# >>> backup-scripts cluster backup (managed by bin/install-cron.sh) >>>"
BLOCK_END="# <<< backup-scripts cluster backup <<<"

WRAPPER="$SCRIPT_DIR/backup-scheduled.sh"
[ -x "$WRAPPER" ] || { echo "Error: $WRAPPER is not executable." >&2; exit 1; }

MIN=""; HOUR=""; DOM="*"; MON="*"; DOW="*"; GUARD=()
if [ "$MODE" != "remove" ]; then
  if ! [[ "$CLOCK" =~ ^([0-9]{1,2}):([0-9]{2})$ ]]; then
    echo "Error: time must be HH:MM, got '${CLOCK:-<empty>}'." >&2
    exit 2
  fi
  HOUR="${BASH_REMATCH[1]}"; MIN="${BASH_REMATCH[2]}"
  if [ "$HOUR" -gt 23 ] 2>/dev/null || [ "$MIN" -gt 59 ] 2>/dev/null; then
    echo "Error: '$CLOCK' is not a clock time." >&2
    exit 2
  fi
  HOUR=$((10#$HOUR)); MIN=$((10#$MIN))
fi
if [ "$MODE" = "once" ]; then
  if ! [[ "$ON_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "Error: --once wants YYYY-MM-DD, got '$ON_DATE'." >&2
    exit 2
  fi
  DOM="$(date -d "$ON_DATE" +%d | sed 's/^0//')"
  MON="$(date -d "$ON_DATE" +%m | sed 's/^0//')"
  GUARD=(--on "$ON_DATE")
fi

resolve-backup-root
LOG_DIR="$BACKUP_ROOT/logs"
WHEN_DESC=""
if [ "$MODE" = "once" ]; then
  WHEN_DESC="$ON_DATE $CLOCK local"
elif [ "$MODE" = "daily" ]; then
  WHEN_DESC="daily at $CLOCK local"
fi

NEW_BLOCK=""
if [ "$MODE" != "remove" ]; then
  NEW_BLOCK="$BLOCK_BEGIN
# $WHEN_DESC. cron fires on the machine's local zone (Asia/Shanghai, CST +0800,
# no DST), so the clock here is the clock on the wall.
# The job only runs while the laptop is awake: cron does not replay missed entries
# and anacron is inactive on this box.
# Log: $LOG_DIR/ (per-run file plus cron.out for anything the wrapper itself prints)
MAILTO=\"\"
$MIN $HOUR $DOM $MON $DOW \"$WRAPPER\" ${GUARD[*]+${GUARD[*]}} ${TARGETS[*]} >> \"$LOG_DIR/cron.out\" 2>&1
$BLOCK_END"
fi

CURRENT="$(crontab -l 2>/dev/null || true)"
# drop only our own block, so hand-written entries survive an install
KEEP="$(printf '%s\n' "$CURRENT" | awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" \
  'index($0,b){skip=1} !skip{print} index($0,e){skip=0}')"
NEW_CRONTAB="$KEEP"
if [ -n "$NEW_BLOCK" ]; then
  if [ -n "$KEEP" ]; then
    NEW_CRONTAB="$KEEP
$NEW_BLOCK"
  else
    NEW_CRONTAB="$NEW_BLOCK"
  fi
fi

if [ "$PRINT_ONLY" -eq 1 ]; then
  echo "--- crontab as it would be after this run ---"
  printf '%s\n' "$NEW_CRONTAB"
  exit 0
fi

if [ -n "$CURRENT" ]; then
  mkdir -p "$LOG_DIR"
  BAK="$LOG_DIR/crontab.before-$(date +%Y%m%d-%H%M%S)"
  printf '%s\n' "$CURRENT" > "$BAK"
  echo "Previous crontab saved to $BAK"
fi

printf '%s\n' "$NEW_CRONTAB" | crontab - || { echo "Error: crontab rejected the entry." >&2; exit 1; }

# Read it back: an exit code from crontab says the file parsed, not that the entry
# that will actually fire is the one that was meant to go in.
BACK="$(crontab -l 2>/dev/null || true)"
if [ "$MODE" = "remove" ]; then
  if printf '%s\n' "$BACK" | grep -qF "$BLOCK_BEGIN"; then
    echo "Error: the managed block is still in the crontab." >&2
    exit 1
  fi
  echo "Removed the managed block."
else
  EXPECTED_JOB="$MIN $HOUR $DOM $MON $DOW \"$WRAPPER\" ${GUARD[*]+${GUARD[*]}} ${TARGETS[*]} >> \"$LOG_DIR/cron.out\" 2>&1"
  if ! printf '%s\n' "$BACK" | grep -qxF "$EXPECTED_JOB"; then
    echo "Error: the crontab does not contain the job line that was written:" >&2
    printf '  %s\n' "$EXPECTED_JOB" >&2
    exit 1
  fi
  echo "Installed: $EXPECTED_JOB"
  if [ "$MODE" = "once" ]; then
    NEXT_EPOCH="$(date -d "$ON_DATE $CLOCK" +%s 2>/dev/null || true)"
    if [ -z "$NEXT_EPOCH" ]; then
      echo "Error: cannot resolve '$ON_DATE $CLOCK' as a time." >&2
      exit 1
    fi
    if [ "$NEXT_EPOCH" -le "$(date +%s)" ]; then
      echo "WARNING: $ON_DATE $CLOCK is already in the past - this entry will not fire." >&2
      exit 1
    fi
    echo "Fires at: $(date -d "@$NEXT_EPOCH" '+%F %T %z') (in $(( (NEXT_EPOCH - $(date +%s)) / 60 )) min)"
  fi
fi
echo "Verify any time with: crontab -l"
