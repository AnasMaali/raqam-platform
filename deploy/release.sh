#!/bin/bash
# Puts a back end release built by deploy/build.sh in service (docs/deployment.md, "Every deploy"):
#
#   deploy/release.sh <production|staging> <commit tag>
#
# 1. release.env names the new images;
# 2. the migrations and install commands run as the owner role (the compose service "migrate": php artisan raqam:install);
# 3. the application role's grants are applied again, as the owner (database/roles/production-roles.sql);
# 4. PHP-FPM, the queue worker, the scheduler and the web server start on the new images.
# The website is not touched: deploy/build.sh site, then deploy/site-switch.sh.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
env=${1:?usage: deploy/release.sh <production|staging> <tag>}
tag=${2:?usage: deploy/release.sh <production|staging> <tag>}
settings="$here/environments/$env.env"
setting() { sed -n "s/^$1=//p" "$settings" | tail -n 1; }
dir=${RAQAM_ENV_DIR:-$(setting RAQAM_ENV_DIR)}
release="$dir/release.env"

for image in "raqam-backend:$tag" "raqam-web:$tag"; do
    docker image inspect "$image" >/dev/null 2>&1 || { echo "No image $image: deploy/build.sh $env backend first." >&2; exit 2; }
done

# release.env: the back end's tag changes; the site's lines stay as they are.
touch "$release"
chmod 600 "$release"
grep -v '^RAQAM_BACKEND_TAG=' "$release" > "$release.new" || true
echo "RAQAM_BACKEND_TAG=$tag" >> "$release.new"
grep -q '^COMPOSE_PROFILES=' "$release.new" || echo "COMPOSE_PROFILES=site-a" >> "$release.new"
mv "$release.new" "$release"

compose() { "$here/compose.sh" "$env" "$@"; }
compose up -d --wait postgres redis meilisearch
compose run --rm migrate
compose exec -T postgres psql -X -q -v ON_ERROR_STOP=1 -U "$(setting RAQAM_DB_OWNER)" -d "$(setting RAQAM_DB)" \
    -v owner="$(setting RAQAM_DB_OWNER)" -v app="$(setting RAQAM_DB_APP)" -v db="$(setting RAQAM_DB)" \
    -f - < "$root/database/roles/production-roles.sql"
compose up -d --wait --no-deps app worker scheduler web
echo "Back end $tag is in service on $env."
