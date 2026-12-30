#!/bin/bash
# One MLflow backup run. A run is a "generation" and is only complete once its manifest exists:
#   1. check the backup folder is really on the spinning disk (marker file .on-bulk-disk)
#   2. pg_dump -Fc into pg/mlflow-<ts>.dump.partial; reject it if too small or if pg_restore
#      cannot decode every block of it
#   3. copy new and changed objects of the bucket into minio/<bucket>/. A changed object's
#      previous copy moves to minio-replaced/<ts>/ instead of being lost. Nothing is ever deleted
#      from minio/<bucket>/ (`copy`, not `sync`), so an emptied bucket can't empty the backup.
#   4. rename the dump, write pg/mlflow-<ts>.manifest (dump sha256, live bucket counts), then
#      delete generations older than $BACKUP_KEEP_DAYS
# Ends with exactly one line, `event=mlflow_backup_success ...` or
# `event=mlflow_backup_failure stage=... exit_code=...`. offsite-logging's Vector forwards these
# to Loki and its Grafana alerts fire on a failure or on a missing success.
set +x
set -euo pipefail
# Dumps and objects hold trace data and the encrypted gateway keys: owner-only, always.
umask 077

START=$(date -u +%s)
TS=$(date -u +%Y%m%dT%H%M%SZ)
STAGE="init"
BACKUP_DIR="${BACKUP_DIR:-/backups}"
DUMP="$BACKUP_DIR/pg/mlflow-$TS.dump"

log() { echo "[$(date -u +%FT%TZ)] $*"; }
finish() {
  local code=$?
  rm -f -- "$DUMP.partial"
  if [ "$code" -ne 0 ]; then
    echo "event=mlflow_backup_failure stage=${STAGE} exit_code=${code} duration_s=$(( $(date -u +%s) - START ))"
  fi
}
# Installed before anything can fail, so every failure reports itself.
trap finish EXIT
trap 'exit 124' TERM

STAGE="config"
: "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${PGDATABASE:?}"
: "${MLFLOW_S3_ENDPOINT_URL:?}" "${MLFLOW_S3_ACCESS_KEY:?}" "${MLFLOW_S3_SECRET_KEY:?}"
BUCKET="${MLFLOW_S3_BUCKET:-mlflow}"
KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
MIN_BYTES="${PG_BACKUP_MIN_BYTES:-4096}"

STAGE="check_disk"
# Created by hand on /srv/bulk at setup (README). If /srv/bulk were not mounted, the folder
# would be empty and the backup would land on the live NVMe instead: refuse.
if [ ! -f "$BACKUP_DIR/.on-bulk-disk" ]; then
  log "$BACKUP_DIR/.on-bulk-disk missing: is /srv/bulk mounted?"
  exit 2
fi

STAGE="lock"
exec 9>"$BACKUP_DIR/.lock"
if ! flock -n 9; then
  log "another backup run holds the lock"
  exit 5
fi
mkdir -p "$BACKUP_DIR/pg" "$BACKUP_DIR/minio" "$BACKUP_DIR/minio-replaced"
# Tighten folders that already existed before this umask (e.g. created by hand).
chmod 700 "$BACKUP_DIR" "$BACKUP_DIR/pg" "$BACKUP_DIR/minio" "$BACKUP_DIR/minio-replaced"
# Leftovers of a run that was killed outright (no trap ran). Safe: we hold the lock.
find "$BACKUP_DIR/pg" -name '*.partial' -type f -delete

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
# --list reads only the table of contents; this decodes every data block.
pg_restore -f /dev/null "$DUMP.partial"

STAGE="copy_bucket"
# rclone remote defined by env only (nothing written to disk).
export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_SRC_TYPE=s3 RCLONE_CONFIG_SRC_PROVIDER=Minio
export RCLONE_CONFIG_SRC_ENDPOINT="$MLFLOW_S3_ENDPOINT_URL"
export RCLONE_CONFIG_SRC_ACCESS_KEY_ID="$MLFLOW_S3_ACCESS_KEY"
export RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY="$MLFLOW_S3_SECRET_KEY"
# Size + modification time decide what changed. (Not --checksum: multipart uploads have no MD5
# ETag, so rclone would fall back to size only and miss a same-size overwrite.)
rclone copy --stats=0 --backup-dir "$BACKUP_DIR/minio-replaced/$TS" \
  "src:$BUCKET" "$BACKUP_DIR/minio/$BUCKET"
# Count the live bucket, not the backup folder (which keeps deleted objects): a sudden drop here
# is what shows a bucket emptied by mistake.
sz=$(rclone size --json "src:$BUCKET")
src_objects=$(sed -n 's/.*"count":\([0-9]*\).*/\1/p' <<<"$sz")
src_bytes=$(sed -n 's/.*"bytes":\([0-9]*\).*/\1/p' <<<"$sz")
: "${src_objects:?could not read bucket size}" "${src_bytes:?could not read bucket size}"

STAGE="publish"
sha=$(sha256sum "$DUMP.partial" | cut -d' ' -f1)
mv -- "$DUMP.partial" "$DUMP"
cat > "$BACKUP_DIR/pg/mlflow-$TS.manifest" <<MANIFEST
generation=$TS
dump=$(basename "$DUMP")
dump_sha256=$sha
dump_bytes=$size
tables=$tables
bucket=$BUCKET
bucket_objects=$src_objects
bucket_bytes=$src_bytes
replaced_dir=minio-replaced/$TS
MANIFEST

STAGE="prune"
# -mtime +N matches files at least N+1 whole days old, so N = KEEP_DAYS - 1 keeps KEEP_DAYS days.
find "$BACKUP_DIR/pg" -name 'mlflow-*' -type f -mtime +"$((KEEP_DAYS - 1))" -delete
find "$BACKUP_DIR/minio-replaced" -mindepth 1 -maxdepth 1 -type d -mtime +"$((KEEP_DAYS - 1))" -exec rm -rf -- {} +
find "$BACKUP_DIR/minio-replaced" -mindepth 1 -maxdepth 1 -type d -empty -delete

STAGE="done"
printf '%s %s\n' "$(date -u +%FT%TZ)" "$(basename "$DUMP")" > "$BACKUP_DIR/last-ok"
echo "event=mlflow_backup_success dump=$(basename "$DUMP") dump_bytes=$size tables=$tables bucket_objects=$src_objects bucket_bytes=$src_bytes duration_s=$(( $(date -u +%s) - START ))"
