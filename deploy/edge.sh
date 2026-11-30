#!/bin/sh
# The edge server in front of both environments (deploy/edge/compose.yaml, docs/deployment.md "The edge server"):
#
#   deploy/edge.sh release <tag>          checks raqam-edge:<tag> with this server's own settings and certificates,
#                                         then puts it in service (a moment without the edge: both sites)
#   deploy/edge.sh <compose arguments…>   docker compose for the edge (ps, logs, restart, …)
#
# RAQAM_EDGE_DIR in the shell takes the place of /srv/raqam/edge (a rehearsal on another machine).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir=${RAQAM_EDGE_DIR:-/srv/raqam/edge}
release="$dir/release.env"
address() { sed -n 's/^RAQAM_EDGE_ADDRESS=//p' "$here/environments/$1.env" | tail -n 1; }
RAQAM_EDGE_DIR=$dir
RAQAM_PRODUCTION_EDGE_ADDRESS=$(address production)
RAQAM_STAGING_EDGE_ADDRESS=$(address staging)
export RAQAM_EDGE_DIR RAQAM_PRODUCTION_EDGE_ADDRESS RAQAM_STAGING_EDGE_ADDRESS
compose() { docker compose -f "$here/edge/compose.yaml" --env-file "$release" "$@"; }

for net in raqam-production-front raqam-staging-front; do
    docker network inspect "$net" >/dev/null 2>&1 || {
        echo "No network $net: start that environment once first (deploy/compose.sh <environment> up --no-start makes it)." >&2
        exit 2
    }
done

if [ "${1:-}" = release ]; then
    tag=${2:?usage: deploy/edge.sh release <tag>}
    docker image inspect "raqam-edge:$tag" >/dev/null 2>&1 || { echo "No image raqam-edge:$tag: deploy/build.sh production edge first." >&2; exit 2; }
    # The image's own build checked the configuration with throwaway files. This checks it with the real ones (the host
    # names, the certificate and its key, the client CA, staging's password hash) before the running edge is replaced:
    # a bad file stops here, and the edge in service goes on serving.
    docker run --rm --user 10443:10443 --read-only --tmpfs /tmp:uid=10443,gid=10443 --network none \
        --env-file "$dir/edge.env" -v "$dir/tls:/etc/raqam-edge/tls:ro" \
        "raqam-edge:$tag" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null \
        || { echo "raqam-edge:$tag does not load with $dir's settings and certificates: nothing was changed." >&2; exit 1; }
    touch "$release"
    grep -v '^RAQAM_EDGE_TAG=' "$release" > "$release.new" || true
    echo "RAQAM_EDGE_TAG=$tag" >> "$release.new"
    mv "$release.new" "$release"
    compose up -d --wait --wait-timeout 60
    echo "raqam-edge:$tag serves."
    exit 0
fi

[ -f "$release" ] || { echo "No $release yet: deploy/edge.sh release <tag> writes it." >&2; exit 2; }
exec docker compose -f "$here/edge/compose.yaml" --env-file "$release" "$@"
