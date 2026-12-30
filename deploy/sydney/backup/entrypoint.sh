#!/bin/bash
# Runs backup.sh every day at 02:30 UTC. A simple sleep loop instead of cron, because cron
# strips the container environment (offsite-logging's pg-backup needs a load-env shim for that).
# Run once by hand, with the event line going to the container log (and so to Grafana):
#   docker compose -p mlflow-sydney ... exec backup sh -c 'backup.sh >/proc/1/fd/1 2>&1'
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
  rc=0
  timeout -k 30s 2h /usr/local/bin/backup.sh || rc=$?
  # backup.sh reports its own failures, including a timeout (its TERM trap). Only a hard kill
  # (after the 30s grace) skips its trap, so report that one here.
  if [ "$rc" -eq 137 ]; then
    echo "event=mlflow_backup_failure stage=killed exit_code=137 duration_s=7230"
  fi
done
