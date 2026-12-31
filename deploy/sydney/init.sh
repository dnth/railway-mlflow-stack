#!/bin/bash
# One-shot setup in offsite-logging's MinIO: the `mlflow` bucket, a policy that allows only that
# bucket, and the user MLflow and the backup job log in with. Safe to run again.
# The admin login is passed in for this run only and is never stored in this stack's .env.
# Logins go to `mc alias set` on stdin, never on the command line. The one exception is
# `mc admin user add`, which only takes the new user's secret as an argument: that secret grants
# the mlflow bucket alone, and is on the command line for the second the call takes.
set -euo pipefail

: "${MINIO_ADMIN_USER:?pass offsite-logging's MINIO_ROOT_USER for this run (see README)}"
: "${MINIO_ADMIN_PASSWORD:?pass offsite-logging's MINIO_ROOT_PASSWORD for this run (see README)}"
: "${MLFLOW_S3_ACCESS_KEY:?}"
: "${MLFLOW_S3_SECRET_KEY:?}"
BUCKET="${MLFLOW_S3_BUCKET:-mlflow}"
FOREIGN_BUCKET="${FOREIGN_BUCKET:-offsite-logging-prod}"   # must exist; the user must NOT reach it
POLICY="mlflow-bucket-only"
URL=http://minio:9000

alias_set() { # alias_set NAME USER PASS
  printf '%s\n%s\n' "$2" "$3" | mc alias set "$1" "$URL" >/dev/null 2>&1
}

i=0
until alias_set shared "$MINIO_ADMIN_USER" "$MINIO_ADMIN_PASSWORD"; do
  i=$((i + 1))
  if [ "$i" -ge 10 ]; then
    echo "init: cannot log in to MinIO at $URL (is offsite-logging up and on mlflow-backend?)" >&2
    exit 1
  fi
  sleep 3
done
unset MINIO_ADMIN_PASSWORD

mc mb --ignore-existing "shared/$BUCKET"

cat > /tmp/policy.json <<JSON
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
JSON
mc admin policy create shared "$POLICY" /tmp/policy.json >/dev/null
mc admin user add shared "$MLFLOW_S3_ACCESS_KEY" "$MLFLOW_S3_SECRET_KEY" >/dev/null

info=$(mc admin user info shared "$MLFLOW_S3_ACCESS_KEY" --json)
case "$info" in
  *"\"policyName\":\"$POLICY\""*) ;;   # already attached by an earlier run
  *) mc admin policy attach shared "$POLICY" --user "$MLFLOW_S3_ACCESS_KEY" >/dev/null
     info=$(mc admin user info shared "$MLFLOW_S3_ACCESS_KEY" --json) ;;
esac
# The user must hold exactly this one policy and belong to no group (groups add policies).
case "$info" in
  *"\"policyName\":\"$POLICY\""*) ;;
  *) echo "init: FAIL: user does not have exactly policy $POLICY: $info" >&2; exit 1 ;;
esac
case "$info" in
  *memberOf*) echo "init: FAIL: user is in a group, which can grant more than $POLICY" >&2; exit 1 ;;
esac

# Prove the scoped user works on its bucket, and is refused (not merely erroring) elsewhere.
alias_set mlflowuser "$MLFLOW_S3_ACCESS_KEY" "$MLFLOW_S3_SECRET_KEY"
mc ls "mlflowuser/$BUCKET" >/dev/null
mc ls "shared/$FOREIGN_BUCKET" >/dev/null || { echo "init: FAIL: test bucket $FOREIGN_BUCKET does not exist" >&2; exit 1; }
out=$(mc ls "mlflowuser/$FOREIGN_BUCKET" 2>&1 || true)
case "$out" in
  *"Access Denied"*) ;;
  *) echo "init: FAIL: expected Access Denied on $FOREIGN_BUCKET, got: $out" >&2; exit 1 ;;
esac
echo "init: ok (bucket $BUCKET, policy $POLICY only, refused on $FOREIGN_BUCKET)"
