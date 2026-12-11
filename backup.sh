#!/bin/bash
set -euo pipefail

# 設定
APP_NAME=""
BACKUP_DIR=""
REMOTE=""
LOCK_FILE=""
DOCKER_DIR=""
SERVICE_NAME=""
POSTGRES_USER=""
DB_NAME=""

KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6

timestamp="$(date +%Y%m%d-%H%M%S)"
today="$(date +%Y-%m-%d)"
dow="$(date +%u)"
dom="$(date +%d)"

if [[ "$dom" == "01" ]]; then
  kind="monthly"
elif [[ "$dow" == "7" ]]; then
  kind="weekly"
else
  kind="daily"
fi

file_name="${APP_NAME}-${kind}-${timestamp}.sql.gz"
tmp_file="${BACKUP_DIR}/.${file_name}.partial"

cleanup() {
  # 失敗・中断の時、一時ファイルが残らないようにする
  if [[ -n "${tmp_file:-}" ]]; then
    rm -f -- "$tmp_file"
  fi
}
trap cleanup EXIT

cd "${DOCKER_DIR}" || exit

mkdir -p -- "$BACKUP_DIR"

docker compose exec -T "$SERVICE_NAME" pg_dump -U "$POSTGRES_USER" "$DB_NAME" > "$tmp_file"

rclone copyto "${BACKUP_DIR}/${file_name}" "${REMOTE}/${file_name}"

prune_kind() {
  local kind="$1" keep="$2"
  local -a files=()
  local count excess i f

  if (( keep < 1 )); then
    echo "keep must be >= 1 (kind=$kind)" >&2
    return 1
  fi

  shopt -s nullglob
  files=( "$BACKUP_DIR"/"$APP_NAME"-"$kind"-*.sql.gz )

  count=${#files[@]}
  excess=$(( count - keep ))
  if (( excess <= 0 )); then
    return 0
  fi

  for (( i = 0; i < excess; i++ )); do
    f="${files[i]}"
    if [[ "$DRY_RUN" == "i" ]]; then
      echo "[dry-run] would delete: $f"
    else
      echo "delete: $f"
      rm -- "$f"
    fi
  done
}

prune_kind daily "$KEEP_DAILY"
prune_kind weekly "$KEEP_WEEKLY"
prune_kind monthly "$KEEP_MONTHLY"

DRY_RUN=0
case "${1:-}" in
  --dry-run) DRY_RUN=1 ;;
  "")
  *)
    echo "usage: $0 [--dry-run]" >&2
    exit 2 
    ;;
esac

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
err() { log "ERROR: $*" >&2; }

log "start: kind=$kind file=$file_name"
log "done: ${BACKUP_DIR}/${file_name}"

exec 0>"$LOCK_FILE"
if ! flock -n 9; then
  log "already running; skip"
  exit 0
fi 
