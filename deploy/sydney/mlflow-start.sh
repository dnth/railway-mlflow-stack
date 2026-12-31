#!/bin/sh
# Start script for the Sydney box. Same steps as mlflow/startup.sh (which Railway still uses),
# except the artifact bucket and allowed hosts come from env instead of being hard-coded.
# Artifact URIs in the database are relative (mlflow-artifacts:/...), so a different bucket
# name here is safe: the restored objects keep their keys under the new bucket.
#
# The database URL holds a password, so it never goes on a command line (anyone on the host can
# read container argv with `ps`). The server reads MLFLOW_BACKEND_STORE_URI itself; the schema
# upgrade does what `mlflow db upgrade URL` does, with the URL read from the environment.
set -eu

: "${MLFLOW_BACKEND_STORE_URI:?MLFLOW_BACKEND_STORE_URI is required}"
: "${MLFLOW_ARTIFACTS_DESTINATION:?MLFLOW_ARTIFACTS_DESTINATION is required}"
: "${MLFLOW_ALLOWED_HOSTS:?MLFLOW_ALLOWED_HOSTS is required (no wildcard default here)}"
: "${MLFLOW_CORS_ALLOWED_ORIGINS:?MLFLOW_CORS_ALLOWED_ORIGINS is required}"

echo 'upgrading mlflow database schema...'
python - <<'PY'
import os
import mlflow.store.db.utils as u

engine = u.create_sqlalchemy_engine_with_retry(os.environ["MLFLOW_BACKEND_STORE_URI"])
if u._is_empty_database(engine):
    u._initialize_tables(engine)
else:
    u._upgrade_db(engine)
engine.dispose()
PY

echo 'starting mlflow server...'
exec mlflow server \
    --serve-artifacts \
    --artifacts-destination "$MLFLOW_ARTIFACTS_DESTINATION" \
    --allowed-hosts "$MLFLOW_ALLOWED_HOSTS" \
    --cors-allowed-origins "$MLFLOW_CORS_ALLOWED_ORIGINS" \
    --workers "${MLFLOW_WORKERS:-2}" \
    --host 0.0.0.0 \
    --port "${PORT:-5000}"
