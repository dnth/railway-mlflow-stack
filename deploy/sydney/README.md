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

The compose project is **`mlflow-sydney`**, not `mlflow`: the repo's root `docker-compose.yml`
(the Railway dev stack) uses `mlflow`, and a plain `docker compose up` in this checkout would
replace the real containers. Always use the wrapper `deploy/sydney/dc`, which passes the project
name, the file and `.env`.

## Before the first start
1. offsite-logging must be running with the `mlflow-backend` network. That network comes from
   the offsite-logging change that also adds the MLflow log source, alerts and uptime check.
2. Clone the repo and check out the branch on the box:
   `git clone https://github.com/insourcedata/insource-mlflow-stack ~/projects/mlflow && cd ~/projects/mlflow && git checkout feat/self-host-compose`
3. Write the secrets, in your own terminal: `bash deploy/sydney/load-secrets.sh`.
   It refuses to replace an existing `.env`.
4. Create the backup folder on the spinning disk, readable by its owner only, and mark it.
   The backup refuses to run without the marker, so an unmounted `/srv/bulk` can't send backups
   to the NVMe:
   `sudo install -d -m 0700 /srv/bulk/backups/mlflow && sudo touch /srv/bulk/backups/mlflow/.on-bulk-disk`
5. Create the database volume. It is external, so `down -v` can never delete it:
   `docker volume create mlflow-sydney-pgdata`
6. Create the bucket and its user in offsite-logging's MinIO. The admin login is passed for this
   run only. The `grep | cut` reads unquoted values; check by eye that offsite-logging's `.env`
   doesn't quote them:
   ```sh
   cd ~/projects/mlflow
   MINIO_ADMIN_USER="$(grep -m1 '^MINIO_ROOT_USER=' ~/projects/offsite-logging/.env | cut -d= -f2-)" \
   MINIO_ADMIN_PASSWORD="$(grep -m1 '^MINIO_ROOT_PASSWORD=' ~/projects/offsite-logging/.env | cut -d= -f2-)" \
   deploy/sydney/dc --profile init run --rm init
   ```
   It ends with `init: ok`. It fails unless the new user holds only the `mlflow-bucket-only`
   policy, is in no group, and gets `Access Denied` on `offsite-logging-prod`.

## Day to day
All commands run from `~/projects/mlflow`.

- Start or update: `deploy/sydney/dc up -d --build`
- Status: `deploy/sydney/dc ps`. Logs: `deploy/sydney/dc logs -f mlflow` (also in Grafana, under
  the `mlflow` app label)
- Stop: `deploy/sydney/dc down`
- Back up now, with the event line going to the container log and so to Grafana:
  `deploy/sydney/dc exec backup sh -c 'backup.sh >/proc/1/fd/1 2>&1'`
- Admin SQL: `deploy/sydney/dc exec postgres psql -U postgres -d mlflow`

## What a backup is
Each run is one **generation**, named by its UTC timestamp, and it is complete only once
`pg/mlflow-<ts>.manifest` exists. The manifest lists the dump, its sha256, and the live bucket's
object count and size at that time. Backups keep 14 days of generations.

- `pg/mlflow-<ts>.dump`: the full database. It's checked by size, and every block is decoded.
- `minio/mlflow/`: every object ever backed up. Objects deleted from the bucket stay here.
- `minio-replaced/<ts>/`: the previous copy of any object that run saw change.
- `last-ok`: the time and the dump name of the last complete generation.

## Restore the database from a backup
Restore into a fresh database, check it, then swap it in by renaming. Never point the stack at
another database name: the backup and the health check both use `mlflow`.
```sh
D=deploy/sydney/dc; DUMP=/srv/bulk/backups/mlflow/pg/mlflow-<ts>.dump   # a generation WITH a .manifest
sudo sha256sum "$DUMP"                                                  # must match the manifest
$D exec -T postgres sh -c 'dropdb -U postgres --if-exists mlflow_restore && createdb -U postgres -O mlflow mlflow_restore'
sudo cat "$DUMP" | $D exec -T postgres pg_restore -U mlflow -d mlflow_restore \
  --no-owner --no-privileges --single-transaction --exit-on-error
# Check row counts in mlflow_restore (experiments, traces, spans, prompts, secrets...).
$D stop mlflow backup
$D exec -T postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 <<'SQL'
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('mlflow','mlflow_restore') AND pid <> pg_backend_pid();
ALTER DATABASE mlflow RENAME TO mlflow_before_restore;
ALTER DATABASE mlflow_restore RENAME TO mlflow;
SQL
$D up -d
$D exec backup sh -c 'backup.sh >/proc/1/fd/1 2>&1'   # a fresh generation of the restored database
```
Keep `mlflow_before_restore` until you're sure, then `dropdb -U postgres mlflow_before_restore`.

To restore artifacts, copy them back into the bucket with the bucket user, using `--overwrite`
so wrong copies get replaced:
`mc mirror --overwrite /srv/bulk/backups/mlflow/minio/mlflow <alias>/mlflow`. If you need an
object as it was before it changed, take its older copy from `minio-replaced/<ts>/`.

## Wipe back to empty (only before the data move)
`deploy/sydney/dc down`, then `docker volume rm mlflow-sydney-pgdata && docker volume create mlflow-sydney-pgdata`,
then empty the bucket (`mc rm -r --force <alias>/mlflow`), then `deploy/sydney/dc up -d`.

## Known behaviour (tested 2026-12-30)
- **Python clients outside the box must set `MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false`.** For S3
  storage, MLflow 3.17 tells clients to download artifacts from presigned links. Those links point
  at the internal MinIO address, which outside callers can't reach, so a download hangs. Railway has
  the same issue, because its links point at `minio.railway.internal`. Uploads, traces and the UI
  were tested and work. The TypeScript SDK's downloads have not been tested.
- **MinIO images can no longer be pulled** from Docker Hub or quay.io. `minio/mc:RELEASE.2025-08-13T08-35-41Z`
  (used by `init`) only exists in the box's local image cache, which offsite-logging's MinIO relies on
  too. Don't run `docker image prune -a` on the box. The backup image uses Alpine's `rclone` instead.
- No password goes on a command line, with one exception. `mc admin user add` only takes the
  bucket user's secret as an argument, so it is visible for the second that call takes during `init`.
- `BACKUP_HOST_DIR` overrides the backup folder (default `/srv/bulk/backups/mlflow`); it's only used for local tests.

## The switch from Railway
The order matters: nothing may write to Railway after the final dump, or that write is lost.
1. **Pre-copy the objects** while Railway still runs, into bucket `mlflow` with the same keys.
   Stored artifact paths are relative, so the different bucket name doesn't matter.
2. **Freeze writes.** Stop every app that writes traces (kcc-prod dashboard, worker-ai and
   onboarder; kcc-staging worker-ai; the chatbot backends; agent-service; cxs-insightaccess web).
   Then stop Railway's `caddy` service, so that nothing reaches Railway, cached DNS included.
3. **Final copy.** Take the final dump from Railway without the judge job history (agreed with
   dnth, 2026-12-30: the tables stay, empty; `job_locks` is the only table that references `jobs`):
   `pg_dump -Fc --exclude-table-data=jobs --exclude-table-data=job_locks`. That cuts it from
   3.9 GB to about 0.5 GB. Then copy the objects again (only new and changed ones move).
4. **Restore into a clean database.** Follow the restore steps above into `mlflow_restore`, then
   swap it in. Don't restore over the schema the empty stack created. Check the counts against
   the Railway inventory (43 workspaces including the 14 `tenant-*` ones, 113 experiments,
   20,179 traces…; `jobs` and `job_locks` are empty). Leave every judge sample rate at 0. Open one
   stored gateway secret in the UI, which proves the KEK matches. Open a few old traces and their
   artifacts. Then delete the three unused demo prompts in client-insightaccess
   (`mlflow-demo.prompts.code-reviewer`, `customer-support`, `document-summarizer`) through the
   MLflow client, so their versions and aliases go with them. Keep the `default` workspace.
5. **Serve `.ai` with the old login**, so apps not moved yet keep working:
   - add the Railway caddy login's bcrypt line to `.env` as `MLFLOW_LEGACY_BASIC_AUTH`;
   - set the full lists in `.env` (they replace the defaults in `compose.yml`, so keep those too):
     `MLFLOW_ALLOWED_HOSTS='mlflow.insourcedata.dev,mlflow.insourcedata.ai,mlflow:5000,localhost:*'`
     and `MLFLOW_CORS_ALLOWED_ORIGINS='https://mlflow.insourcedata.dev,https://mlflow.insourcedata.ai'`;
   - `MLFLOW_EXTRA_COMPOSE=deploy/sydney/compose.legacy-ai.yml deploy/sydney/dc up -d`;
   - point the `.ai` DNS record (DNS-only, not proxied) at the box.
6. Start the apps again. Leave Railway stopped but not deleted for about a week, as the rollback.
7. Move the apps to `.dev` with the new login, one at a time. When the last one has moved, drop
   the `.ai` router, the `.ai` hosts and `MLFLOW_LEGACY_BASIC_AUTH`.
