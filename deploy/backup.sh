#!/bin/sh
# The daily backup of one environment (docs/deployment-requirements.md, "Backups and restoring"):
#
#   deploy/backup.sh <production|staging> [prune --dry-run …]
#
# Runs raqam-backup in the environment's backup service (deploy/compose.yaml): the database and the media to R2,
# encrypted, then the old copies pruned. On success it calls RAQAM_BACKUP_HEARTBEAT_URL when backup.env sets it (the
# monitor's push address), so a day without a backup raises the monitor's alert. Run it from cron, at night:
#
#   30 0 * * *  cd /srv/raqam/checkout && flock -n /tmp/raqam-backup.lock deploy/backup.sh production 2>&1 | logger -t raqam-backup
set -eu
here=$(cd "$(dirname "$0")" && pwd)
env=${1:?usage: deploy/backup.sh <production|staging> [prune --dry-run …]}
shift
settings="$here/environments/$env.env"
[ -f "$settings" ] || { echo "No environment called $env." >&2; exit 2; }
dir=${RAQAM_ENV_DIR:-$(sed -n 's/^RAQAM_ENV_DIR=//p' "$settings")}
[ -f "$dir/backup.env" ] || { echo "No $dir/backup.env (deploy/env-files/backup.env.example)." >&2; exit 2; }

"$here/compose.sh" "$env" run --rm backup raqam-backup "$@"

heartbeat=$(sed -n 's/^RAQAM_BACKUP_HEARTBEAT_URL=//p' "$dir/backup.env" | tail -n 1)
if [ $# -eq 0 ] && [ -n "$heartbeat" ]; then
    curl -fsS -m 10 --retry 3 -o /dev/null "$heartbeat" || echo "The backup is done, but the monitor did not take its heartbeat." >&2
fi
