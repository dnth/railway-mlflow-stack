#!/bin/sh
# Start script for the Sydney box. Same steps as mlflow/startup.sh (which Railway still uses),
# except the artifact bucket and allowed hosts come from env instead of being hard-coded.
# Artifact URIs in the database are relative (mlflow-artifacts:/...), so a different bucket
# name here is safe: the restored objects keep their keys under the new bucket.
set -eu

: "${DB_URL:?DB_URL is required}"
: "${MLFLOW_ARTIFACTS_DESTINATION:?MLFLOW_ARTIFACTS_DESTINATION is required}"
: "${MLFLOW_ALLOWED_HOSTS:?MLFLOW_ALLOWED_HOSTS is required (no wildcard default here)}"
: "${MLFLOW_CORS_ALLOWED_ORIGINS:?MLFLOW_CORS_ALLOWED_ORIGINS is required}"

echo 'upgrading mlflow database schema...'
mlflow db upgrade "$DB_URL"

echo 'starting mlflow server...'
exec mlflow server \
    --backend-store-uri "$DB_URL" \
    --serve-artifacts \
    --artifacts-destination "$MLFLOW_ARTIFACTS_DESTINATION" \
    --allowed-hosts "$MLFLOW_ALLOWED_HOSTS" \
    --cors-allowed-origins "$MLFLOW_CORS_ALLOWED_ORIGINS" \
    --workers "${MLFLOW_WORKERS:-2}" \
    --host 0.0.0.0 \
    --port "${PORT:-5000}"
