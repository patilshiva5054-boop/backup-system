#!/usr/bin/env bash
set -euo pipefail

# backup.sh — Automated Backup System
# Usage examples:
#   ./backup.sh [--dry-run] <source-dir>
#   ./backup.sh --list
#   ./backup.sh --restore <backup-file> --to <dest-dir>

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/backup.config"
LOCK_FILE="/tmp/backup.lock"

# -------------------- helpers --------------------
die() { echo "ERROR: $*" >&2; cleanup_exit 1; }
debug() { if [[ "${DEBUG:-false}" == "true" ]]; then echo "DEBUG: $*"; fi }

cleanup_exit() {
  rm -f "$LOCK_FILE" >/dev/null 2>&1 || true
  exit "${1:-0}"
}

timestamp_now() { date '+%Y-%m-%d_%H-%M-%S'; }

# -------------------- load config --------------------
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Config file missing: $CONFIG_FILE" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# normalize BACKUP_DESTINATION path
mkdir -p "$BACKUP_DESTINATION"/{daily,weekly,monthly,restore,reports}
touch "$BACKUP_DESTINATION/$LOG_FILE"

log() {
  local level="$1"; shift
  local msg="$*"
  local ts
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  echo "[$ts] $level: $msg" | tee -a "$BACKUP_DESTINATION/$LOG_FILE"
}

# -------------------- CLI parsing --------------------
DRYRUN=false
MODE="backup"

# handle --dry-run anywhere as first flag
if [[ "${1:-}" == "--dry-run" ]]; then
  DRYRUN=true
  shift
fi

if [[ "${1:-}" == "--list" ]]; then
  MODE="list"
elif [[ "${1:-}" == "--restore" ]]; then
  MODE="restore"
fi

# prevent multiple concurrent runs
if [[ -e "$LOCK_FILE" ]]; then
  die "Another backup process is running (lock file: $LOCK_FILE)"
fi
trap 'cleanup_exit 1' INT TERM
touch "$LOCK_FILE"

# -------------------- utility funcs --------------------
make_excludes_args() {
  local csv="$1"
  IFS=',' read -ra parts <<< "$csv"
  local args=()
  for p in "${parts[@]}"; do
    p_trimmed="$(echo "$p" | xargs)"
    [[ -n "$p_trimmed" ]] && args+=("--exclude=$p_trimmed")
  done
  echo "${args[@]}"
}

list_backups() {
  echo "Backups under: $BACKUP_DESTINATION"
  find "$BACKUP_DESTINATION" -maxdepth 2 -type f -name 'backup-*.tar.gz' -printf '%p %k KB %TY-%Tm-%Td %TH:%TM:%TS\n' | sort
}

check_disk_space() {
  # returns 0 if OK, non-zero if insufficient
  local avail_kb
  avail_kb=$(df -k --output=avail "$BACKUP_DESTINATION" | tail -n1 | tr -d '[:space:]' || echo 0)
  debug "Avail KB: $avail_kb, MIN_FREE_KB: $MIN_FREE_KB"
  if (( avail_kb < MIN_FREE_KB )); then
    return 1
  fi
  return 0
}

# -------------------- core functions --------------------
create_backup() {
  local SRC="$1"
  if [[ ! -d "$SRC" ]]; then
    die "Source folder not found: $SRC"
  fi

  local TS; TS=$(timestamp_now)
  local BASENAME="backup-${TS}.tar.gz"
  local DEST="$BACKUP_DESTINATION/daily/$BASENAME"
  local excludes; excludes=$(make_excludes_args "$EXCLUDE_PATTERNS")

  if [[ "$DRYRUN" == true ]]; then
    log "DRYRUN" "Would create backup of $SRC -> $DEST (excludes: $EXCLUDE_PATTERNS)"
    return 0
  fi

  if ! check_disk_space; then
    die "Not enough disk space available in $BACKUP_DESTINATION"
  fi

  log "INFO" "Starting backup: $SRC -> $DEST"
  # create archive (tar includes contents of SRC, not parent dir)
  tar -C "$SRC" -czf "$DEST" $excludes . 2>>"$BACKUP_DESTINATION/$LOG_FILE" || die "tar failed"

  # checksum
  sha256sum "$DEST" > "$DEST.sha256"

  log "SUCCESS" "Backup created: $DEST"
  verify_backup "$DEST"

  # mark weekly/monthly copies when appropriate
  mark_weekly_monthly "$DEST"
}

verify_backup() {
  local FILE="$1"
  log "INFO" "Verifying checksum for $(basename "$FILE")"
  if sha256sum -c "$FILE.sha256" >>"$BACKUP_DESTINATION/$LOG_FILE" 2>&1; then
    log "INFO" "Checksum OK: $(basename "$FILE")"
  else
    log "ERROR" "Checksum verification FAILED for $(basename "$FILE")"
  fi

  # quick archive sanity test (list)
  if tar -tzf "$FILE" >/dev/null 2>>"$BACKUP_DESTINATION/$LOG_FILE"; then
    log "INFO" "Archive integrity test passed: $(basename "$FILE")"
  else
    log "ERROR" "Archive integrity test FAILED: $(basename "$FILE")"
  fi
}

restore_backup() {
  local BACKUP_FILE="$1"; local DEST="$2"
  if [[ "$DRYRUN" == true ]]; then
    log "DRYRUN" "Would extract $BACKUP_FILE to $DEST"
    return 0
  fi
  if [[ ! -f "$BACKUP_FILE" ]]; then
    die "Backup file not found: $BACKUP_FILE"
  fi
  mkdir -p "$DEST"
  log "INFO" "Restoring $BACKUP_FILE -> $DEST"
  tar -xzf "$BACKUP_FILE" -C "$DEST" 2>>"$BACKUP_DESTINATION/$LOG_FILE" || die "Restore failed"
  log "SUCCESS" "Restore completed: $BACKUP_FILE -> $DEST"
}

mark_weekly_monthly() {
  local daily_file="$1"
  # weekly: mark on Sunday (weekday 7)
  if [[ "$(date +%u)" == "7" ]]; then
    cp -p "$daily_file" "$BACKUP_DESTINATION/weekly/$(basename "$daily_file")"
    cp -p "$daily_file.sha256" "$BACKUP_DESTINATION/weekly/$(basename "$daily_file.sha256")"
    log "INFO" "Marked weekly backup: $(basename "$daily_file")"
  fi
  # monthly: 1st day
  if [[ "$(date +%d)" == "01" ]]; then
    cp -p "$daily_file" "$BACKUP_DESTINATION/monthly/$(basename "$daily_file")"
    cp -p "$daily_file.sha256" "$BACKUP_DESTINATION/monthly/$(basename "$daily_file.sha256")"
    log "INFO" "Marked monthly backup: $(basename "$daily_file")"
  fi
}

cleanup_dir_keep() {
  local dir="$1"; local keep="$2"
  # protect against glob failing
  mapfile -t files < <(ls -1t "$dir"/backup-*.tar.gz 2>/dev/null || true)
  local total=${#files[@]}
  if (( total > keep )); then
    for ((i=keep;i<total;i++)); do
      local f="${files[$i]}"
      if [[ "$DRYRUN" == true ]]; then
        log "DRYRUN" "Would delete $f"
      else
        rm -f "$f" "$f.sha256"
        log "INFO" "Deleted old backup: $f"
      fi
    done
  fi
}

cleanup_old_backups() {
  log "INFO" "Running cleanup (daily=$DAILY_KEEP weekly=$WEEKLY_KEEP monthly=$MONTHLY_KEEP)"
  cleanup_dir_keep "$BACKUP_DESTINATION/daily" "$DAILY_KEEP"
  cleanup_dir_keep "$BACKUP_DESTINATION/weekly" "$WEEKLY_KEEP"
  cleanup_dir_keep "$BACKUP_DESTINATION/monthly" "$MONTHLY_KEEP"
  log "INFO" "Cleanup finished"
}

send_email_simulated() {
  local subject="$1" body="$2"
  if [[ -z "${EMAIL_NOTIFICATION:-}" ]]; then
    return 0
  fi
  {
    echo "To: $EMAIL_NOTIFICATION"
    echo "Subject: $subject"
    echo
    echo "$body"
  } > "$BACKUP_DESTINATION/reports/email.txt"
  log "INFO" "Simulated email written to reports/email.txt"
}

# -------------------- main flow --------------------
case "$MODE" in
  list)
    list_backups
    cleanup_exit 0
    ;;
  restore)
    # expected args: --restore <file> --to <dest>
    if [[ "${1:-}" != "--restore" ]]; then
      # support call that passed --dry-run first; shift handled earlier; read rest from args
      true
    fi
    # find the provided backup file and dest (support both positions)
    # simple parse: look for first arg that's a file and next is --to
    if [[ "${1:-}" == "--restore" ]]; then
      BACKUP_ARG="$2"
      if [[ "${3:-}" != "--to" || -z "${4:-}" ]]; then
        die "Usage: $0 --restore <backup-file> --to <dest-dir>"
      fi
      RESTORE_TO="$4"
    else
      # fallback parse from remaining args
      BACKUP_ARG="$2"
      RESTORE_TO="${4:-$BACKUP_DESTINATION/restore}"
    fi
    restore_backup "$BACKUP_ARG" "$RESTORE_TO"
    cleanup_exit 0
    ;;
  backup)
    if [[ -z "${1:-}" ]]; then
      die "Usage: $0 [--dry-run] <source-dir>"
    fi
    SRC="$1"
    if [[ "$DRYRUN" == true ]]; then log "INFO" "Running in DRY-RUN mode"; fi
    create_backup "$SRC"
    cleanup_old_backups
    send_email_simulated "Backup completed" "Backup for $SRC completed."
    log "INFO" "Backup job finished"
    cleanup_exit 0
    ;;
  *)
    die "Unknown mode: $MODE"
    ;;
esac
