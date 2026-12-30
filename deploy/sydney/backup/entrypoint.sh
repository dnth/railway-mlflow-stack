#!/bin/bash
# Runs backup.sh every day at 02:30 UTC. A simple sleep loop instead of cron, because cron
# strips the container environment (offsite-logging's pg-backup needs a load-env shim for that).
# Run once by hand with:  docker compose -p mlflow ... exec backup backup.sh
set -euo pipefail

: "${BACKUP_AT_UTC:=02:30}"

while true; do
  now=$(date -u +%s)
  next=$(date -u -d "today ${BACKUP_AT_UTC}" +%s)
  if [ "$next" -le "$now" ]; then
    next=$(date -u -d "tomorrow ${BACKUP_AT_UTC}" +%s)
  fi
  echo "[$(date -u +%FT%TZ)] next backup at $(date -u -d "@$next" +%FT%TZ)"
  sleep $(( next - now ))
  # A failed run is reported by backup.sh's own event line; keep the loop alive for tomorrow.
  timeout -k 30s 2h /usr/local/bin/backup.sh || true
done
