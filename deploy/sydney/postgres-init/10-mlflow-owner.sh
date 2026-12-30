#!/bin/bash
# Runs once, when the postgres volume is first created. MLflow gets its own login that owns the
# `mlflow` database but is not a superuser; the superuser (`postgres`) is for admin work only.
# The password is read inside psql with \getenv, so it never appears on a command line.
set -euo pipefail
: "${MLFLOW_DB_PASSWORD:?}"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'SQL'
\getenv pw MLFLOW_DB_PASSWORD
CREATE ROLE mlflow LOGIN PASSWORD :'pw';
CREATE DATABASE mlflow OWNER mlflow;
SQL
