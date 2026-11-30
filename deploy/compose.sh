#!/bin/sh
# docker compose for one environment: deploy/compose.sh <production|staging> <compose arguments…>
# Passes the environment's two files (deploy/compose.yaml). RAQAM_ENV_DIR in the shell takes the place of the one in
# the environment's file (a rehearsal on another machine).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
env=${1:?usage: deploy/compose.sh <production|staging> <compose arguments…>}
shift
case "$env" in production | staging) ;; *) echo "No environment called $env." >&2; exit 2 ;; esac
settings="$here/environments/$env.env"
dir=${RAQAM_ENV_DIR:-$(sed -n 's/^RAQAM_ENV_DIR=//p' "$settings")}
release="$dir/release.env"
[ -f "$release" ] || { echo "No $release yet: deploy/build.sh writes it." >&2; exit 2; }
exec docker compose -f "$here/compose.yaml" --env-file "$settings" --env-file "$release" "$@"
