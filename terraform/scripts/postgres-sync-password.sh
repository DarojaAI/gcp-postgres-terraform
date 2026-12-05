#!/bin/bash
# Keeps the PostgreSQL role password equal to the latest Secret Manager version.
# Installed to /usr/local/sbin by postgres_init.sh; run by postgres-sync-password.timer.
# Never receives the password from Terraform. The plaintext is held in a shell variable
# and in the environment of one psql login probe only; the server only ever sees a
# SCRAM verifier (computed here), so it cannot reach postgres logs.
# Not a Terraform template: plain `$`.
set -euo pipefail
# One run at a time: the 30 s timer, the init script (initial sync and health check) and a manual
# run can overlap. A second run waits up to 2 minutes for the first instead of racing it
# (two concurrent ALTER ROLE or secret reads are harmless but noisy); it then proceeds.
exec 9> /run/postgres-sync-password.lock
flock -w 120 9 || { echo "postgres-sync-password: another run still holds the lock after 120s" >&2; exit 1; }
# shellcheck disable=SC1091
source /etc/postgres-password-sync.env

token="$(curl -fsS -H 'Metadata-Flavor: Google' \
  'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["access_token"])')"
pw="$(curl -fsS -H "Authorization: Bearer $token" \
  "https://secretmanager.googleapis.com/v1/$DB_PASSWORD_SECRET_ID/versions/latest:access" \
  | python3 -c 'import sys,json,base64;sys.stdout.write(base64.b64decode(json.load(sys.stdin)["payload"]["data"]).decode())')"
unset token
[[ -n "$pw" ]] || { echo "postgres-sync-password: latest secret version is empty; refusing" >&2; exit 1; }

as_postgres() { sudo -u postgres psql -p "$POSTGRES_PORT" -X -q -v ON_ERROR_STOP=1 "$@"; }

login_ok() {
  PGPASSWORD="$pw" PGCONNECT_TIMEOUT=5 psql -h 127.0.0.1 -p "$POSTGRES_PORT" \
    -U "$DB_USER" -d "$DB_NAME" -Atqc 'select 1' >/dev/null 2>&1
}

# Role not created yet (first boot, before the init step): nothing to sync, timer retries.
if [[ "$(as_postgres -Atc "select 1 from pg_roles where rolname = '${DB_USER//\'/\'\'}'" 2>/dev/null || true)" != "1" ]]; then
  echo "postgres-sync-password: role does not exist yet; nothing to do"
  exit 0
fi

if login_ok; then
  exit 0
fi

echo "postgres-sync-password: role $DB_USER does not accept the latest secret version; updating role"
{
  # Belt and braces: even though only a verifier is sent, keep this session out of the logs.
  echo "SET log_statement = 'none'; SET log_min_duration_statement = -1; SET log_duration = off; SET log_min_error_statement = 'panic';"
  printf '%s' "$pw" | python3 /usr/local/sbin/pg-scram-verifier.py --alter-role "$DB_USER"
} | as_postgres -f -

# Prove it: the role must now authenticate with the Secret Manager value (see 6bbbc3c).
if ! login_ok; then
  echo "postgres-sync-password: role still rejects the secret after update" >&2
  exit 1
fi
echo "postgres-sync-password: role $DB_USER now matches the latest secret version"
