#!/bin/bash
# One MLflow backup run:
#   1. pg_dump -Fc into $BACKUP_DIR/pg/mlflow-<UTC timestamp>.dump (written to .partial first)
#   2. reject a dump that is too small or that pg_restore cannot list
#   3. copy new and changed objects of the `mlflow` bucket into $BACKUP_DIR/minio/<bucket>/
#   4. delete dumps older than $BACKUP_KEEP_DAYS and record last-ok
# Ends with exactly one line, `event=mlflow_backup_success ...` or
# `event=mlflow_backup_failure stage=... exit_code=...`. offsite-logging's Vector forwards these
# to Loki and its Grafana alerts fire on a failure or on a missing success.
set +x
set -euo pipefail

: "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}"
: "${MLFLOW_S3_ENDPOINT_URL:?}" "${MLFLOW_S3_ACCESS_KEY:?}" "${MLFLOW_S3_SECRET_KEY:?}"
BUCKET="${MLFLOW_S3_BUCKET:-mlflow}"
BACKUP_DIR="${BACKUP_DIR:-/backups}"
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
MIN_BYTES="${PG_BACKUP_MIN_BYTES:-4096}"

START=$(date -u +%s)
TS=$(date -u +%Y%m%dT%H%M%SZ)
STAGE="init"
DUMP="$BACKUP_DIR/pg/mlflow-$TS.dump"

log() { echo "[$(date -u +%FT%TZ)] $*"; }

finish() {
  local code=$?
  rm -f -- "$DUMP.partial"
  if [ "$code" -ne 0 ]; then
    echo "event=mlflow_backup_failure stage=${STAGE} exit_code=${code} duration_s=$(( $(date -u +%s) - START ))"
  fi
}
trap finish EXIT
trap 'exit 124' TERM

mkdir -p "$BACKUP_DIR/pg" "$BACKUP_DIR/minio"

STAGE="pg_dump"
log "dumping database $PGDATABASE"
pg_dump -Fc --no-owner --no-privileges -f "$DUMP.partial"

STAGE="verify_dump"
size=$(stat -c %s "$DUMP.partial")
if [ "$size" -lt "$MIN_BYTES" ]; then
  log "dump is only $size bytes (minimum $MIN_BYTES)"
  exit 3
fi
# List first, count second: a pipe into `grep -c ... || true` would hide a pg_restore failure.
toc=$(pg_restore --list "$DUMP.partial")
tables=$(grep -c ' TABLE DATA ' <<<"$toc" || true)
if [ "$tables" -lt 1 ]; then
  log "dump has no table data"
  exit 4
fi
mv -- "$DUMP.partial" "$DUMP"
log "dump ok: $size bytes, $tables tables with data"

STAGE="copy_bucket"
# rclone remote defined by env only (nothing written to disk).
export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_SRC_TYPE=s3 RCLONE_CONFIG_SRC_PROVIDER=Minio
export RCLONE_CONFIG_SRC_ENDPOINT="$MLFLOW_S3_ENDPOINT_URL"
export RCLONE_CONFIG_SRC_ACCESS_KEY_ID="$MLFLOW_S3_ACCESS_KEY"
export RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY="$MLFLOW_S3_SECRET_KEY"
# `copy`, not `sync`: a bucket emptied by mistake (or by a bad retention run) must not empty the
# backup copy on the next run. Deleted traces stay here; /srv/bulk has the room.
rclone copy --checksum --stats=0 "src:$BUCKET" "$BACKUP_DIR/minio/$BUCKET"
objects=$(find "$BACKUP_DIR/minio/$BUCKET" -type f | wc -l)

STAGE="prune"
find "$BACKUP_DIR/pg" -name 'mlflow-*.dump' -type f -mtime +"$KEEP_DAYS" -delete

STAGE="done"
date -u +%FT%TZ > "$BACKUP_DIR/last-ok"
echo "event=mlflow_backup_success dump=$(basename "$DUMP") dump_bytes=$size tables=$tables bucket_objects=$objects duration_s=$(( $(date -u +%s) - START ))"
