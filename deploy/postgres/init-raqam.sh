#!/bin/sh
# Runs once, when the environment's PostgreSQL starts on an empty volume (the official image's
# /docker-entrypoint-initdb.d). It makes the two roles of docs/deployment-requirements.md, "The database roles", and
# the database, owned by the owner role. The grants come later, after each deploy's migrations
# (database/roles/production-roles.sql).
#
# Names come from deploy/environments/<environment>.env (RAQAM_DB, RAQAM_DB_OWNER, RAQAM_DB_APP); the two passwords
# from the environment's postgres.env on the server (RAQAM_DB_OWNER_PASSWORD, RAQAM_DB_APP_PASSWORD). psql reads the
# passwords from its own environment (\getenv), so they are never on a command line.
set -eu
: "${RAQAM_DB:?}" "${RAQAM_DB_OWNER:?}" "${RAQAM_DB_APP:?}" "${RAQAM_DB_OWNER_PASSWORD:?}" "${RAQAM_DB_APP_PASSWORD:?}"

psql -v ON_ERROR_STOP=1 --no-psqlrc --username "$POSTGRES_USER" --dbname postgres \
    -v db="$RAQAM_DB" -v owner="$RAQAM_DB_OWNER" -v app="$RAQAM_DB_APP" <<'SQL'
\getenv owner_password RAQAM_DB_OWNER_PASSWORD
\getenv app_password RAQAM_DB_APP_PASSWORD
CREATE ROLE :"owner" LOGIN PASSWORD :'owner_password';
CREATE ROLE :"app" LOGIN PASSWORD :'app_password';
CREATE DATABASE :"db" OWNER :"owner" TEMPLATE template0 ENCODING 'UTF8';
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
SQL
