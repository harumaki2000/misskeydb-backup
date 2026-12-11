#!/bin/bash
set -euo pipefail

#=================================================
# 設定（環境に合わせて埋める）
#=================================================
APP_NAME=""            # 例: misskey
BACKUP_DIR=""          # ローカルの保存先
REMOTE=""              # rcloneのリモート（例: gdrive:misskey_backups）
LOCK_FILE=""           # 例: /tmp/misskey-backup.lock
DOCKER_DIR=""          # docker-compose.ymlがあるディレクトリ
SERVICE_NAME=""        # PostgreSQLのサービス名
POSTGRES_USER=""       # PostgreSQLユーザー名
DB_NAME=""             # データベース名
DISCORD_WEBHOOK_URL="" # 空なら通知しない

KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6

#=================================================
# 引数
#=================================================
DRY_RUN=0
case "${1:-}" in
  --dry-run) DRY_RUN=1 ;;
  "") ;;
  *)
    echo "usage: $0 [--dry-run]" >&2
    exit 2
    ;;
esac

#=================================================
# ログ・通知
#=================================================
log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
err() { log "ERROR: $*" >&2; }

notify() {
  local msg="$1"
  [[ -n "$DISCORD_WEBHOOK_URL" ]] || return 0
  curl -s -H "Content-Type: application/json" \
    -d "{\"content\": \"${msg}\"}" \
    "$DISCORD_WEBHOOK_URL" >/dev/null || true
}

#=================================================
# 設定チェック
#=================================================
for var in APP_NAME BACKUP_DIR REMOTE LOCK_FILE DOCKER_DIR SERVICE_NAME POSTGRES_USER DB_NAME; do
  if [[ -z "${!var}" ]]; then
    err "設定が空です: $var"
    exit 1
  fi
done

#=================================================
# 種類判定（GFS: 1日=monthly、日曜=weekly、それ以外=daily）
#=================================================
timestamp="$(date +%Y%m%d-%H%M%S)"
dow="$(date +%u)"   # 1=月曜 ... 7=日曜
dom="$(date +%d)"   # 日（01-31）

if [[ "$dom" == "01" ]]; then
  kind="monthly"
elif [[ "$dow" == "7" ]]; then
  kind="weekly"
else
  kind="daily"
fi

file_name="${APP_NAME}-${kind}-${timestamp}.sql.gz"
tmp_file="${BACKUP_DIR}/.${file_name}.partial"
final_file="${BACKUP_DIR}/${file_name}"

#=================================================
# 後片付けと失敗通知
#=================================================
cleanup() {
  # 失敗・中断の時、一時ファイルが残らないようにする
  if [[ -n "${tmp_file:-}" ]]; then
    rm -f -- "$tmp_file"
  fi
}
trap cleanup EXIT
trap 'notify "❌ バックアップ失敗: ${file_name}"' ERR

#=================================================
# 世代管理（種類ごとに古いものを消す）
#=================================================
prune_kind() {
  local kind="$1" keep="$2"
  local -a files=()
  local count excess i f

  if (( keep < 1 )); then
    err "keep must be >= 1 (kind=$kind)"
    return 1
  fi

  shopt -s nullglob
  files=( "$BACKUP_DIR"/"$APP_NAME"-"$kind"-*.sql.gz )
  shopt -u nullglob

  count=${#files[@]}
  excess=$(( count - keep ))
  if (( excess <= 0 )); then
    return 0
  fi

  # ファイル名の日時順 = 古い順に並ぶ前提
  for (( i = 0; i < excess; i++ )); do
    f="${files[i]}"
    if [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] would delete: $f"
    else
      log "delete: $f"
      rm -- "$f"
    fi
  done
}

#=================================================
# リモート側の世代管理（rcloneで一覧→古いものを削除）
#=================================================
prune_remote_kind() {
  local kind="$1" keep="$2"
  local -a files=()
  local count excess i f

  if (( keep < 1 )); then
    err "keep must be >= 1 (kind=$kind)"
    return 1
  fi

  # リモートのファイル名一覧を古い順に並べる
  mapfile -t files < <(
    rclone lsf "$REMOTE" --files-only 2>/dev/null \
      | grep -E "^${APP_NAME}-${kind}-.*\.sql\.gz$" \
      | sort
  )

  count=${#files[@]}
  excess=$(( count - keep ))
  if (( excess <= 0 )); then
    return 0
  fi

  for (( i = 0; i < excess; i++ )); do
    f="${files[i]}"
    if [[ "$DRY_RUN" == "1" ]]; then
      log "[dry-run] would delete remote: ${REMOTE}/${f}"
    else
      log "delete remote: ${REMOTE}/${f}"
      rclone deletefile "${REMOTE}/${f}"
    fi
  done
}

#=================================================
# 本体
#=================================================
mkdir -p -- "$BACKUP_DIR"

# 二重起動防止
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "already running; skip"
  exit 0
fi

log "start: kind=$kind file=$file_name"

if [[ "$DRY_RUN" == "1" ]]; then
  log "[dry-run] dump/uploadは省略し、削除候補だけ表示します"
else
  notify "📌 バックアップ開始: ${file_name}"

  cd "$DOCKER_DIR"

  # ダンプは一時ファイルへ。成功してから完成品の名前に変える
  docker compose exec -T "$SERVICE_NAME" \
    pg_dump -U "$POSTGRES_USER" "$DB_NAME" | gzip > "$tmp_file"
  mv -- "$tmp_file" "$final_file"

  # Google Drive等へアップロード
  rclone copyto "$final_file" "${REMOTE}/${file_name}"
fi

prune_kind daily   "$KEEP_DAILY"
prune_kind weekly  "$KEEP_WEEKLY"
prune_kind monthly "$KEEP_MONTHLY"

prune_remote_kind daily   "$KEEP_DAILY"
prune_remote_kind weekly  "$KEEP_WEEKLY"
prune_remote_kind monthly "$KEEP_MONTHLY"

log "done: $final_file"
if [[ "$DRY_RUN" != "1" ]]; then
  notify "✅ バックアップ成功: ${file_name}"
fi
