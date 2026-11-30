#!/bin/bash
# The monthly restore drill of one environment (decision 24.18; docs/deployment-requirements.md, "Backups and
# restoring"):
#
#   deploy/drill.sh <production|staging> [stamp] [--keep]
#
# Asks for the backups' private key (hidden; from the password manager, never stored), makes a scratch database
# (<database>_drill, owned by the schema owner) in the environment's PostgreSQL, and runs raqam-drill in the backup
# service: the newest copy (or the one named) restored into it and checked. The scratch database is dropped at the end,
# whatever happened; nothing else of the environment is touched, and nothing is renamed. --keep (a real restore,
# docs/deployment-requirements.md, "Restoring") keeps it when every check passed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
env=${1:?usage: deploy/drill.sh <production|staging> [stamp] [--keep]}
shift
stamp='' keep=no
for arg in "$@"; do
    case "$arg" in --keep) keep=yes ;; *) stamp=$arg ;; esac
done
settings="$here/environments/$env.env"
[ -f "$settings" ] || { echo "No environment called $env." >&2; exit 2; }
setting() { sed -n "s/^$1=//p" "$settings" | tail -n 1; }
db=$(setting RAQAM_DB) owner=$(setting RAQAM_DB_OWNER)
scratch="${db}_drill"
compose() { "$here/compose.sh" "$env" "$@"; }

if [ -t 0 ]; then
    read -rsp "The backups' private key (AGE-SECRET-KEY-…): " key
    echo
else
    key=$(grep -m 1 '^AGE-SECRET-KEY-' || true)
fi
case "$key" in AGE-SECRET-KEY-*) ;; *) echo "That is not an age private key." >&2; exit 2 ;; esac

superuser() { compose exec -T postgres sh -c 'psql -X -q -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d postgres' ; }
drop() { echo "DROP DATABASE IF EXISTS \"$scratch\";" | superuser; }
trap drop EXIT
drop
printf 'CREATE DATABASE "%s" OWNER "%s" TEMPLATE template0 ENCODING %s;\nREVOKE ALL ON DATABASE "%s" FROM PUBLIC;\n' \
    "$scratch" "$owner" "'UTF8'" "$scratch" | superuser
printf '%s\n' "$key" | compose run --rm -T backup raqam-drill "$scratch" ${stamp:+"$stamp"}
if [ "$keep" = yes ]; then
    trap - EXIT
    echo "$scratch is kept: restored and checked. Docs: \"Restoring\", step 3."
fi
