#!/usr/bin/env bash
# Adds what the `.ai` router needs at the switch to an existing ~/projects/mlflow/.env:
#   MLFLOW_LEGACY_BASIC_AUTH     bcrypt line for Railway's current caddy login
#   MLFLOW_ALLOWED_HOSTS         both names, plus the internal ones from compose.yml
#   MLFLOW_CORS_ALLOWED_ORIGINS  both origins
# Run it yourself on the box, in your own terminal (the password must not pass through an
# agent). Copy the login from Railway: insource-mlflow-stack > caddy > Variables >
# AUTH_USERNAME / AUTH_PASSWORD.
#
#   cd ~/projects/mlflow && bash deploy/sydney/add-legacy-login.sh
#
# Only the plain password is read; .env gets its bcrypt hash. Refuses if any of the three
# keys is already in .env. Remove them by hand when the last app has moved to .dev.
set -euo pipefail

ENV_FILE="${ENV_FILE:-$HOME/projects/mlflow/.env}"
[ -f "$ENV_FILE" ] || { echo "$ENV_FILE not found; run load-secrets.sh first" >&2; exit 1; }
for k in MLFLOW_LEGACY_BASIC_AUTH MLFLOW_ALLOWED_HOSTS MLFLOW_CORS_ALLOWED_ORIGINS; do
  if grep -q "^$k=" "$ENV_FILE"; then echo "$k is already in $ENV_FILE; not changing it" >&2; exit 1; fi
done

IFS= read -r -p "Railway caddy AUTH_USERNAME: " USER_ </dev/tty
IFS= read -r -s -p "Railway caddy AUTH_PASSWORD: " PASS_ </dev/tty; echo >&2
[ -n "$USER_" ] && [ -n "$PASS_" ] || { echo "empty value, aborting" >&2; exit 1; }
case "$USER_" in *:*|*"'"*) echo "username contains ':' or a quote; cannot use it" >&2; exit 1;; esac

# Password on stdin, so it never shows in `ps`.
HT=$(printf '%s\n' "$PASS_" | docker run --rm -i httpd:2.4-alpine htpasswd -niB "$USER_" | tr -d '\r\n')
unset PASS_
case "$HT" in "$USER_":\$2y\$*) ;; *) echo "htpasswd did not return a bcrypt line" >&2; exit 1;; esac
case "$HT" in *"'"*) echo "unexpected quote in bcrypt line" >&2; exit 1;; esac

umask 077
tmp=$(mktemp "$ENV_FILE.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat "$ENV_FILE" > "$tmp"
{
  echo "# Added by deploy/sydney/add-legacy-login.sh on $(date -u +%FT%TZ). Remove after the last app moves to .dev."
  echo "MLFLOW_LEGACY_BASIC_AUTH='$HT'"
  echo "MLFLOW_ALLOWED_HOSTS='mlflow.insourcedata.dev,mlflow.insourcedata.ai,mlflow:5000,localhost:*'"
  echo "MLFLOW_CORS_ALLOWED_ORIGINS='https://mlflow.insourcedata.dev,https://mlflow.insourcedata.ai'"
} >> "$tmp"
[ "$(grep -c "^[A-Z0-9_]*='.\+'$" "$tmp")" -eq "$(( $(grep -c "^[A-Z0-9_]*='.\+'$" "$ENV_FILE") + 3 ))" ] \
  || { echo "validation failed; .env not changed" >&2; exit 1; }
chmod 600 "$tmp"
mv -f "$tmp" "$ENV_FILE"
trap - EXIT
echo "Added the .ai login and both host lists to $ENV_FILE. Start with:" >/dev/tty
echo "  MLFLOW_EXTRA_COMPOSE=deploy/sydney/compose.legacy-ai.yml deploy/sydney/dc up -d" >/dev/tty
