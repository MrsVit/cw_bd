#!/bin/bash
set -euo pipefail
: "${APP_DB_PASSWORD:?APP_DB_PASSWORD must be set}"
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set}"
if [ "$APP_DB_PASSWORD" = "$POSTGRES_PASSWORD" ]; then
  echo 'Use different owner and API passwords' >&2; exit 1
fi
export PGPASSWORD="$POSTGRES_PASSWORD"
psql -X --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -v ON_ERROR_STOP=1 -v app_password="$APP_DB_PASSWORD" <<'SQL'
CREATE ROLE park_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD :'app_password';
REVOKE ALL ON DATABASE park FROM PUBLIC;
GRANT CONNECT ON DATABASE park TO park_app;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL
for file in 01_schema.sql 02_logic.sql 03_reports.sql 04_seed.sql 05_migration_outlet_description.sql 06_indexes.sql 07_grants.sql; do
  echo "Applying $file"
  psql -X --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" -v ON_ERROR_STOP=1 -f "/sql/$file"
done
echo 'Park schema, seed, migration and grants initialized.'
