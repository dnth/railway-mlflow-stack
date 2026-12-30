#!/usr/bin/env bash
# Writes ~/projects/mlflow/.env for the Sydney stack. Run it yourself on the box, in your own
# terminal: values typed here never pass through an agent, a log or the repo.
#
#   cd ~/projects/mlflow && bash deploy/sydney/load-secrets.sh
#
# Asks for (copy from the Railway dashboard, insource-mlflow-stack > mlflow > Variables):
#   MLFLOW_CRYPTO_KEK_PASSPHRASE  must be byte-identical: it decrypts the 24 stored gateway keys
#   MLFLOW_GATEWAY_URI
#   JUDGE_OPENROUTER_API_KEY
# Generates: the new MLflow login (shown once, for you to store), the Postgres password, and the
# MinIO access key/secret for the bucket-only user.
set -euo pipefail

ENV_FILE="${ENV_FILE:-$HOME/projects/mlflow/.env}"
if [ -e "$ENV_FILE" ] && [ "${1:-}" != "--force" ]; then
  echo "$ENV_FILE already exists. Re-run with --force to replace it." >&2
  exit 1
fi

ask_secret() { # ask_secret VAR "prompt"
  local v
  read -r -s -p "$2: " v </dev/tty; echo >&2
  if [ -z "$v" ]; then echo "empty value for $1, aborting" >&2; exit 1; fi
  printf -v "$1" '%s' "$v"
}
gen() { head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
# Single-quote for .env: compose then takes the value literally (no $ interpolation), which
# matters for the bcrypt hash. Refuse values that contain a single quote or a newline.
q() {
  case "$1" in *"'"*|*$'\n'*) echo "a value contains a quote or newline; cannot write it safely" >&2; exit 1;; esac
  printf "'%s'" "$1"
}

ask_secret KEK "MLFLOW_CRYPTO_KEK_PASSPHRASE (from Railway)"
ask_secret GATEWAY "MLFLOW_GATEWAY_URI (from Railway)"
ask_secret OPENROUTER "JUDGE_OPENROUTER_API_KEY (from Railway)"
read -r -p "New MLflow login username [mlflow]: " AUTH_USER </dev/tty
AUTH_USER="${AUTH_USER:-mlflow}"

AUTH_PASS=$(gen 40)
PG_PASS=$(gen 40)
S3_KEY="mlflow-$(gen 12)"
S3_SECRET=$(gen 40)

# bcrypt line for Traefik basicauth. The password goes in on stdin, not argv, so it never shows
# in `ps`. httpd:alpine is only used for its htpasswd binary.
HTPASSWD=$(printf '%s\n' "$AUTH_PASS" | docker run --rm -i httpd:2.4-alpine htpasswd -niB "$AUTH_USER" | tr -d '\r\n')
case "$HTPASSWD" in "$AUTH_USER":\$2y\$*) ;; *) echo "htpasswd did not return a bcrypt line" >&2; exit 1;; esac

umask 077
mkdir -p "$(dirname "$ENV_FILE")"
tmp=$(mktemp "$ENV_FILE.XXXXXX")
{
  echo "# Written by deploy/sydney/load-secrets.sh on $(date -u +%FT%TZ). Mode 600; never commit."
  echo "POSTGRES_PASSWORD=$(q "$PG_PASS")"
  echo "MLFLOW_S3_ACCESS_KEY=$(q "$S3_KEY")"
  echo "MLFLOW_S3_SECRET_KEY=$(q "$S3_SECRET")"
  echo "MLFLOW_CRYPTO_KEK_PASSPHRASE=$(q "$KEK")"
  echo "MLFLOW_GATEWAY_URI=$(q "$GATEWAY")"
  echo "JUDGE_OPENROUTER_API_KEY=$(q "$OPENROUTER")"
  echo "MLFLOW_BASIC_AUTH=$(q "$HTPASSWD")"
} > "$tmp"
chmod 600 "$tmp"
mv -f "$tmp" "$ENV_FILE"

cat >/dev/tty <<EOF

Wrote $ENV_FILE (mode 600).

New MLflow login. Store it in your password manager now; it is not shown again:
  username: $AUTH_USER
  password: $AUTH_PASS

The apps get this login only when they move to mlflow.insourcedata.dev (Phase 4).
EOF
