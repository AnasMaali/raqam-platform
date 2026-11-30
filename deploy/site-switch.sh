#!/bin/bash
# Puts a website release built by deploy/build.sh in front of visitors without a moment of downtime:
#
#   deploy/site-switch.sh <production|staging> <commit tag>
#
# The site runs in two colours (deploy/compose.yaml: site-a, site-b); one serves. The new release starts in the other
# colour while the old one goes on serving; only when the new one answers its health check does release.env name it,
# and the old one is stopped. The edge server sends visitors to whichever colour is up. A release that never becomes
# healthy is stopped and the old one keeps serving.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
env=${1:?usage: deploy/site-switch.sh <production|staging> <tag>}
tag=${2:?usage: deploy/site-switch.sh <production|staging> <tag>}
settings="$here/environments/$env.env"
dir=${RAQAM_ENV_DIR:-$(sed -n 's/^RAQAM_ENV_DIR=//p' "$settings")}
release="$dir/release.env"
[ -f "$release" ] || { echo "No $release: deploy/release.sh puts the back end in service first." >&2; exit 2; }
docker image inspect "raqam-site:$tag" >/dev/null 2>&1 || { echo "No image raqam-site:$tag: deploy/build.sh $env site first." >&2; exit 2; }

live=$(sed -n 's/^COMPOSE_PROFILES=site-//p' "$release" | tail -n 1)
live=${live:-a}
next=$([ "$live" = a ] && echo b || echo a)
NEXT=$(echo "$next" | tr a-z A-Z)

previous=$(grep "^RAQAM_SITE_${NEXT}_TAG=" "$release" || true)
grep -v "^RAQAM_SITE_${NEXT}_TAG=" "$release" > "$release.new" || true
echo "RAQAM_SITE_${NEXT}_TAG=$tag" >> "$release.new"
mv "$release.new" "$release"

compose() { "$here/compose.sh" "$env" "$@"; }
if [ -n "$(compose ps -q "site-$live" 2>/dev/null)" ]; then
    echo "site-$live serves; starting $tag as site-$next."
else
    echo "No site serves yet; starting $tag as site-$next."
fi
if ! compose up -d --no-deps --wait --wait-timeout 180 "site-$next"; then
    echo "site-$next did not become healthy: it is stopped, site-$live goes on serving." >&2
    compose logs --tail 50 "site-$next" >&2 || true
    compose stop "site-$next" || true
    grep -v "^RAQAM_SITE_${NEXT}_TAG=" "$release" > "$release.new" || true
    [ -n "$previous" ] && echo "$previous" >> "$release.new"
    mv "$release.new" "$release"
    exit 1
fi

grep -v '^COMPOSE_PROFILES=' "$release" > "$release.new" || true
echo "COMPOSE_PROFILES=site-$next" >> "$release.new"
mv "$release.new" "$release"
# Requests the old colour is still answering get a moment to finish; the edge retries on the other colour.
compose stop --timeout 30 "site-$live"
compose rm -f "site-$live" >/dev/null 2>&1
echo "site-$next ($tag) serves on $env."
