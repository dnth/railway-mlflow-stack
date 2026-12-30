#!/bin/sh
# One-shot setup in offsite-logging's MinIO: the `mlflow` bucket, a policy that allows only that
# bucket, and the user MLflow and the backup job log in with. Safe to run again.
# The admin login is passed in for this run only and is never stored in this stack's .env.
set -eu

: "${MINIO_ADMIN_USER:?pass offsite-logging's MINIO_ROOT_USER for this run (see README)}"
: "${MINIO_ADMIN_PASSWORD:?pass offsite-logging's MINIO_ROOT_PASSWORD for this run (see README)}"
: "${MLFLOW_S3_ACCESS_KEY:?}"
: "${MLFLOW_S3_SECRET_KEY:?}"
BUCKET="${MLFLOW_S3_BUCKET:-mlflow}"
POLICY="mlflow-bucket-only"

i=0
until mc alias set shared http://minio:9000 "$MINIO_ADMIN_USER" "$MINIO_ADMIN_PASSWORD" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 10 ]; then
    echo "init: cannot log in to MinIO at http://minio:9000 (is offsite-logging up and on mlflow-backend?)" >&2
    exit 1
  fi
  sleep 3
done

mc mb --ignore-existing "shared/$BUCKET"

cat > /tmp/policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"],
      "Resource": ["arn:aws:s3:::${BUCKET}"] },
    { "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject",
                                    "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"],
      "Resource": ["arn:aws:s3:::${BUCKET}/*"] }
  ]
}
EOF
mc admin policy create shared "$POLICY" /tmp/policy.json
mc admin user add shared "$MLFLOW_S3_ACCESS_KEY" "$MLFLOW_S3_SECRET_KEY"
mc admin policy attach shared "$POLICY" --user "$MLFLOW_S3_ACCESS_KEY" 2>/dev/null || true

# Prove the scoped user works, and only on its bucket.
mc alias set mlflowuser http://minio:9000 "$MLFLOW_S3_ACCESS_KEY" "$MLFLOW_S3_SECRET_KEY" >/dev/null
mc ls "mlflowuser/$BUCKET" >/dev/null
if mc ls mlflowuser/offsite-logging-prod >/dev/null 2>&1; then
  echo "init: FAIL: the mlflow user can read offsite-logging-prod; policy is too broad" >&2
  exit 1
fi
echo "init: ok (bucket $BUCKET, policy $POLICY, user scoped to the bucket)"
