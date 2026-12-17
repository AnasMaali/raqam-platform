#!/bin/bash
# Builds the images of one environment on the server, from the commit checked out (docs/deployment.md):
#
#   deploy/build.sh <production|staging> backend   raqam-backend:<commit>, raqam-web:<commit> and raqam-backup:<commit>
#   deploy/build.sh <production|staging> site      raqam-site:<commit>, against the environment's running API
#   deploy/build.sh <production|staging> edge      raqam-edge:<commit>, the edge server in front of both (deploy/edge.sh)
#
# A build never starves what is live (docs/deployment.md, "Memory"):
# - it runs in a builder container of its own with a memory limit and a small share of the processors
#   (RAQAM_BUILD_MEMORY, RAQAM_BUILD_CPU_SHARES in deploy/environments/<environment>.env), and the kernel stops it
#   before anything live when memory runs out (its score: 1000);
# - staging is paused while it builds, except what a staging site build reads, and started again afterwards;
# - the images are only built here: nothing running changes until deploy/release.sh or deploy/site-switch.sh.
# The back end's images and the edge's hold nothing of an environment, so a commit built for one is not built again for
# the other.
# Each image is then searched for every secret of the environment (deploy/scan-image.sh). The time and the builder's
# peak memory are printed at the end.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
env=${1:?usage: deploy/build.sh <production|staging> <backend|site|edge>}
what=${2:?usage: deploy/build.sh <production|staging> <backend|site|edge>}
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

# A site is built with its environment's two shared secrets, checked against the running API before anything starts.
if [ "$what" = site ]; then
    "$here/check-site-secrets.sh" "$dir" "raqam-$env-build" || exit 1
fi

# The back end's images hold nothing of an environment: a commit built for one is not built again for the other.
built=no
[ "$what" = backend ] && docker image inspect "raqam-backend:$tag" "raqam-web:$tag" "raqam-backup:$tag" >/dev/null 2>&1 && built=yes
[ "$what" = edge ] && docker image inspect "raqam-edge:$tag" >/dev/null 2>&1 && built=yes

# Staging pauses (RAQAM_STAGING_ENV_DIR in the shell takes the place of its directory, as RAQAM_ENV_DIR does).
staging_dir=${RAQAM_STAGING_ENV_DIR:-$(sed -n 's/^RAQAM_ENV_DIR=//p' "$here/environments/staging.env")}
[ "$env" = staging ] && staging_dir=$dir
staging() { RAQAM_ENV_DIR="$staging_dir" "$here/compose.sh" staging "$@"; }
paused=()
resume_staging() {
    if [ "${#paused[@]}" -gt 0 ]; then
        echo "Starting staging's ${paused[*]} again."
        staging start "${paused[@]}" >/dev/null 2>&1 || echo "Staging did not start again: deploy/compose.sh staging up -d" >&2
    fi
}
stop_builder() { :; }
trap 'stop_builder; resume_staging' EXIT
# The edge's build installs no package and takes seconds: staging goes on.
if [ "$built" = no ] && [ "$what" != edge ] && [ -f "$staging_dir/release.env" ]; then
    keep=" "
    [ "$env/$what" = staging/site ] && keep=" postgres redis meilisearch app web "
    for service in $(staging ps --services --status running 2>/dev/null); do
        case "$keep" in *" $service "*) ;; *) paused+=("$service") ;; esac
    done
    if [ "${#paused[@]}" -gt 0 ]; then
        echo "Pausing staging's ${paused[*]} while this builds."
        staging stop "${paused[@]}" >/dev/null 2>&1
    fi
fi

# BuildKit in a container of its own, started for the build and stopped after it (its cache stays on a volume). The
# builds run npm ci and composer install, so code from hundreds of packages: BuildKit is the rootless one, never
# privileged. It runs as an unprivileged user, and each build step is root only inside a user namespace of its own,
# in its own process namespace (it cannot see BuildKit or another step). It needs Docker's seccomp filter off and an
# AppArmor profile that allows user namespaces (RAQAM_BUILD_APPARMOR; docs/deployment.md, "The builder"). Its limits and its OOM score are
# set when it starts: the steps take them from it, never a score set later.
# The back end's builder is one for both environments (its images are the same), so its cache is shared; it reaches
# only the internet. The site's builder also joins the environment's build network, where the web server is alone, so
# the build reads the API at http://web:8080 as the running site does, and cannot reach PHP-FPM, the data services or
# the other environment.
# The edge's image is built by the back end's builder: it needs the internet only.
builder=$([ "$what" = site ] && echo "raqam-$env-site-builder" || echo raqam-backend-builder)
buildkitd="$builder-buildkitd"
if [ "$built" = yes ]; then
    :
elif ! docker container inspect "$buildkitd" >/dev/null 2>&1; then
    flags=()
    [ "$what" = site ] && flags=(--allow-insecure-entitlement network.host)
    docker run -d --name "$buildkitd" --restart no \
        --security-opt seccomp=unconfined --security-opt "apparmor=$(setting RAQAM_BUILD_APPARMOR)" \
        --memory "$(setting RAQAM_BUILD_MEMORY)" --memory-swap "$(setting RAQAM_BUILD_MEMORY)" \
        --cpu-shares "$(setting RAQAM_BUILD_CPU_SHARES)" --oom-score-adj 1000 \
        -v "$buildkitd:/home/user/.local/share/buildkit" \
        moby/buildkit:v0.35.1-rootless "${flags[@]}" >/dev/null
    [ "$what" = site ] && docker network connect "raqam-$env-build" "$buildkitd"
else
    docker start "$buildkitd" >/dev/null
fi
if [ "$built" = no ]; then
    stop_builder() { docker stop "$buildkitd" >/dev/null 2>&1 || true; }
    docker buildx inspect "$builder" >/dev/null 2>&1 \
        || docker buildx create --name "$builder" --driver remote "docker-container://$buildkitd" >/dev/null
    docker buildx inspect --bootstrap "$builder" >/dev/null
    # Never privileged; first to go when memory runs out (production's containers are -500, staging's 500).
    [ "$(docker inspect -f '{{.HostConfig.Privileged}}' "$buildkitd")" = false ] \
        || { echo "The builder must not be privileged." >&2; exit 1; }
    [ "$(docker exec "$buildkitd" cat /proc/1/oom_score_adj)" = 1000 ] \
        || { echo "The builder's OOM score is not 1000." >&2; exit 1; }
fi

# The day of the build: each image's distribution packages are upgraded on the first build of a day, instead of the
# layer that installed them being reused for as long as the base image does not change (security fixes come out
# between base images).
os_updates=$(date -u +%Y-%m-%d)
started=$(date +%s)
case "$what" in
    backend)
        if [ "$built" = yes ]; then
            echo "raqam-backend:$tag, raqam-web:$tag and raqam-backup:$tag are already built (the same images serve both environments)."
        else
            for target in app web; do
                image=$([ "$target" = app ] && echo raqam-backend || echo raqam-web)
                docker buildx build --builder "$builder" --load --progress plain \
                    --build-arg OS_UPDATES="$os_updates" \
                    -f "$here/backend.Dockerfile" --target "$target" -t "$image:$tag" "$root"
            done
            # The backups' image goes with the back end's: its restore checks are the back end's scripts of this commit.
            docker buildx build --builder "$builder" --load --progress plain \
                --build-arg OS_UPDATES="$os_updates" \
                -f "$here/backup.Dockerfile" -t "raqam-backup:$tag" "$root"
        fi
        images=("raqam-backend:$tag" "raqam-web:$tag" "raqam-backup:$tag")
        ;;
    site)
        site_env="$dir/site.env"
        value() { sed -n "s/^$1=//p" "$site_env" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }
        API_SITE_TOKEN=$(value API_SITE_TOKEN)
        export API_SITE_TOKEN
        docker buildx build --builder "$builder" --load --progress plain \
            --build-arg OS_UPDATES="$os_updates" \
            --network host --allow network.host \
            --secret id=api_site_token,env=API_SITE_TOKEN \
            --build-arg SITE_URL="$(value SITE_URL)" \
            --build-arg MEDIA_ORIGINS="$(value MEDIA_ORIGINS)" \
            --build-arg API_BASE_URL=http://web:8080/api/v1 \
            --build-arg RAQAM_API_RELEASE="$(sed -n 's/^RAQAM_BACKEND_TAG=//p' "$dir/release.env" 2>/dev/null | tail -n 1)" \
            -f "$here/site.Dockerfile" -t "raqam-site:$tag" "$root/frontend"
        unset API_SITE_TOKEN
        images=("raqam-site:$tag")
        ;;
    edge)
        if [ "$built" = yes ]; then
            echo "raqam-edge:$tag is already built (one image for both environments)."
        else
            # The build fails when the configuration does not load (caddy validate, deploy/edge.Dockerfile).
            docker buildx build --builder "$builder" --load --progress plain \
                --build-arg OS_UPDATES="$os_updates" \
                -f "$here/edge.Dockerfile" -t "raqam-edge:$tag" "$root"
        fi
        images=("raqam-edge:$tag")
        ;;
    *) echo "Build backend, site or edge, not $what." >&2; exit 2 ;;
esac
seconds=$(( $(date +%s) - started ))
peak=0
[ "$built" = no ] && peak=$(docker exec "$buildkitd" cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0)
stop_builder

for image in "${images[@]}"; do
    "$here/scan-image.sh" "$image" "$dir"/*.env
done

if [ "$built" = no ]; then
    echo "Built ${images[*]} in ${seconds}s; the builder's peak memory: $(( peak / 1048576 )) MiB (limit $(setting RAQAM_BUILD_MEMORY))."
fi
