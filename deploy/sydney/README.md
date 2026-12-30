# MLflow on the Sydney box (`insource-dev`, 139.99.145.82)

This is the self-hosted replacement for the Railway project `insource-mlflow-stack`. It serves
`https://mlflow.insourcedata.dev` and reuses the box's shared infrastructure:

| Piece | Where it comes from |
| --- | --- |
| Routing, TLS, password check | The box's Traefik (`/opt/traefik`), router `mlflow`, `basicauth` middleware |
| Artifact storage | offsite-logging's MinIO, bucket `mlflow`, user scoped to that bucket |
| Logs, alerts, uptime check | offsite-logging's Vector → Loki → Grafana, and its synthetics |
| Database | Its own `postgres:18.7` (offsite-logging's Postgres is still on 16) |
| Backups | Nightly at 02:30 UTC to `/srv/bulk/backups/mlflow` (the spinning disk) |

Railway still builds `mlflow/`, `caddy/` and `minio/` from `main`, so this folder changes none of
them. **Don't merge this branch until Railway is retired**, because a push to `main` can trigger
paid Railway redeploys.

## Before the first start
1. offsite-logging must be running with the `mlflow-backend` network. That network comes from
   the offsite-logging change that also adds the MLflow log source, alerts and uptime check.
2. Clone the repo and check out the branch on the box:
   `git clone https://github.com/insourcedata/insource-mlflow-stack ~/projects/mlflow && cd ~/projects/mlflow && git checkout feat/self-host-compose`
3. Write the secrets, in your own terminal:
   `bash deploy/sydney/load-secrets.sh`
4. Create the backup folder: `sudo mkdir -p /srv/bulk/backups/mlflow`
5. Create the bucket and its user in offsite-logging's MinIO. The admin login is passed for this
   run only:
   ```sh
   cd ~/projects/mlflow
   MINIO_ADMIN_USER="$(grep -m1 '^MINIO_ROOT_USER=' ~/projects/offsite-logging/.env | cut -d= -f2-)" \
   MINIO_ADMIN_PASSWORD="$(grep -m1 '^MINIO_ROOT_PASSWORD=' ~/projects/offsite-logging/.env | cut -d= -f2-)" \
   docker compose -p mlflow -f deploy/sydney/compose.yml --env-file .env --profile init run --rm init
   ```
   It ends with `init: ok`, and it fails if the new user can see any other bucket.

## Day to day
All commands run from `~/projects/mlflow`. `C="docker compose -p mlflow -f deploy/sydney/compose.yml --env-file .env"`.

- Start or update: `$C up -d --build`
- Status: `$C ps`. Logs: `$C logs -f mlflow` (also in Grafana, under the `mlflow` app label)
- Stop: `$C down`. **Never add `-v` unless you mean to delete the database.**
- Back up now: `$C exec backup backup.sh`. The last line is `event=mlflow_backup_success ...`.

## Restore from a backup
```sh
$C stop mlflow
$C exec -T postgres sh -c 'dropdb -U mlflow --if-exists mlflow_restore && createdb -U mlflow mlflow_restore'
$C exec -T postgres pg_restore -U mlflow -d mlflow_restore --no-owner --exit-on-error < /srv/bulk/backups/mlflow/pg/mlflow-<ts>.dump
# Check row counts in mlflow_restore. Then swap it in, or point DB_URL at it.
```
Artifacts: `mc mirror /srv/bulk/backups/mlflow/minio/mlflow <alias>/mlflow`, using the bucket user.

## Wipe back to empty (only before the data move)
`$C down -v`, then empty the bucket (`mc rm -r --force <alias>/mlflow`), then `$C up -d`.

## Known behaviour (tested 2026-12-30)
- **Python clients outside the box must set `MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false`.** For S3
  storage, MLflow 3.17 tells clients to download artifacts from presigned links. Those links point
  at the internal MinIO address, which outside callers can't reach, so a download hangs. Railway has
  the same issue, because its links point at `minio.railway.internal`. Uploads, traces and the UI
  were tested and work. The TypeScript SDK's downloads have not been tested.
- **MinIO images can no longer be pulled** from Docker Hub or quay.io. `minio/mc:RELEASE.2025-08-13T08-35-41Z`
  (used by `init`) only exists in the box's local image cache, which offsite-logging's MinIO relies on
  too. Don't run `docker image prune -a` on the box. The backup image uses Alpine's `rclone` instead.
- `BACKUP_HOST_DIR` overrides the backup folder (default `/srv/bulk/backups/mlflow`); it's only used for local tests.

## What changes at the switch from Railway
- Restore the Railway dump into this Postgres and copy the objects into bucket `mlflow` with the
  same keys. Stored artifact paths are relative, so the different bucket name doesn't matter.
- Serve `mlflow.insourcedata.ai` as well, until every app has moved:
  - add it to the router rule with `||`;
  - add it to `MLFLOW_ALLOWED_HOSTS` and `MLFLOW_CORS_ALLOWED_ORIGINS` in `.env`;
  - point its DNS record (DNS-only) at the box.
- The apps move to `.dev` with the new login, one at a time.
