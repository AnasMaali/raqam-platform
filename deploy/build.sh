#!/bin/bash
# Builds the images of one environment on the server, from the commit checked out (docs/deployment.md):
#
#   deploy/build.sh <production|staging> backend   raqam-backend:<commit> and raqam-web:<commit>
#   deploy/build.sh <production|staging> site      raqam-site:<commit>, against the environment's running API
#
# A build never starves what is live: it runs in a builder container of its own with a memory limit and a small share
# of the processors (RAQAM_BUILD_MEMORY, RAQAM_BUILD_CPU_SHARES in deploy/environments/<environment>.env), and the
# images are only built here: nothing running changes until deploy/release.sh or deploy/site-switch.sh. Each image is
# then searched for every secret of the environment (deploy/scan-image.sh). The time and the builder's peak memory are
# printed at the end.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
env=${1:?usage: deploy/build.sh <production|staging> <backend|site>}
what=${2:?usage: deploy/build.sh <production|staging> <backend|site>}
settings="$here/environments/$env.env"
[ -f "$settings" ] || { echo "No environment called $env." >&2; exit 2; }
setting() { sed -n "s/^$1=//p" "$settings" | tail -n 1; }
dir=${RAQAM_ENV_DIR:-$(setting RAQAM_ENV_DIR)}

# The commit is the tag; a build from changed files would be a release nobody can find again.
if [ -n "$(git -C "$root" status --porcelain)" ] && [ "${RAQAM_ALLOW_DIRTY:-}" != 1 ]; then
    echo "The checkout has changes: commit them, or build from a clean checkout." >&2
    exit 2
fi
tag=$(git -C "$root" rev-parse --short=12 HEAD)

# One builder per environment and kind: the site's sits on the environment's front network, so the build reaches the
# API at the address the running site uses (http://web:8080).
builder="raqam-$env-$what-builder"
if ! docker buildx inspect "$builder" >/dev/null 2>&1; then
    opts="memory=$(setting RAQAM_BUILD_MEMORY),memory-swap=$(setting RAQAM_BUILD_MEMORY),cpu-shares=$(setting RAQAM_BUILD_CPU_SHARES)"
    flags=()
    if [ "$what" = site ]; then
        opts="$opts,network=raqam-$env-front"
        flags=(--buildkitd-flags '--allow-insecure-entitlement network.host')
    fi
    docker buildx create --name "$builder" --driver docker-container --driver-opt "$opts" "${flags[@]}" >/dev/null
fi
docker buildx inspect --bootstrap "$builder" >/dev/null
buildkitd="buildx_buildkit_${builder}0"
# The peak is counted from here (cgroup v2: writing to memory.peak starts it again, Linux 6.12 and later).
docker exec "$buildkitd" sh -c 'echo 0 > /sys/fs/cgroup/memory.peak' 2>/dev/null || true

started=$(date +%s)
case "$what" in
    backend)
        for target in app web; do
            image=$([ "$target" = app ] && echo raqam-backend || echo raqam-web)
            docker buildx build --builder "$builder" --load --progress plain \
                -f "$here/backend.Dockerfile" --target "$target" -t "$image:$tag" "$root"
        done
        images=("raqam-backend:$tag" "raqam-web:$tag")
        ;;
    site)
        site_env="$dir/site.env"
        value() { sed -n "s/^$1=//p" "$site_env" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }
        API_SITE_TOKEN=$(value API_SITE_TOKEN)
        [ -n "$API_SITE_TOKEN" ] || { echo "API_SITE_TOKEN is empty in $site_env." >&2; exit 2; }
        export API_SITE_TOKEN
        docker buildx build --builder "$builder" --load --progress plain \
            --network host --allow network.host \
            --secret id=api_site_token,env=API_SITE_TOKEN \
            --build-arg SITE_URL="$(value SITE_URL)" \
            --build-arg MEDIA_ORIGINS="$(value MEDIA_ORIGINS)" \
            --build-arg API_BASE_URL=http://web:8080/api/v1 \
            -f "$here/site.Dockerfile" -t "raqam-site:$tag" "$root/frontend"
        unset API_SITE_TOKEN
        images=("raqam-site:$tag")
        ;;
    *) echo "Build backend or site, not $what." >&2; exit 2 ;;
esac
seconds=$(( $(date +%s) - started ))
peak=$(docker exec "$buildkitd" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0)

for image in "${images[@]}"; do
    "$here/scan-image.sh" "$image" "$dir"/*.env
done

echo "Built ${images[*]} in ${seconds}s; the builder's peak memory: $(( peak / 1048576 )) MiB (limit $(setting RAQAM_BUILD_MEMORY))."
