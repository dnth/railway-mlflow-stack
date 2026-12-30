# Nightly MLflow backup: pg_dump (client 18, matching the server) plus a copy of the `mlflow`
# bucket, both onto /srv/bulk (the spinning disk) on the Sydney box.
# rclone (Alpine package) talks to MinIO over S3. MinIO's own images can no longer be pulled from
# Docker Hub or quay.io, so this image must not depend on them.
FROM postgres:18.7-alpine
RUN apk add --no-cache bash coreutils findutils rclone
COPY backup.sh /usr/local/bin/backup.sh
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/backup.sh /usr/local/bin/entrypoint.sh
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
