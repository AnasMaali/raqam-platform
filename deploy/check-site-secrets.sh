#!/bin/bash
# Before a site is built (deploy/build.sh <env> site): the site's two shared secrets are the ones its environment uses.
#   - API_SITE_TOKEN (site.env): the running API is asked twice from the environment's build network, where its web
#     server is, as the build will ask it: once without the token, once with it. The token must get the site's request
#     limit (raqam.api.site_limit, X-RateLimit-Limit), higher than anyone else's. A wrong token builds a site that
#     works until visitors come: every page then shares the anonymous limit of one visitor.
#   - SITE_WEBHOOK_SECRET: the same in site.env as in backend.env, which signs the publish webhook. A wrong one leaves
#     every change waiting for the page cache to expire.
# Neither secret is printed, nor put on a command line: the token reaches curl through its standard input.
#
#   deploy/check-site-secrets.sh <environment directory> <build network>
set -uo pipefail

dir=${1:?usage: deploy/check-site-secrets.sh <environment directory> <build network>}
network=${2:?usage: deploy/check-site-secrets.sh <environment directory> <build network>}
CURL=curlimages/curl:8.17.0
URL=http://web:8080/api/v1/site

value() { sed -n "s/^$1=//p" "$2" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }

token=$(value API_SITE_TOKEN "$dir/site.env")
[ -n "$token" ] || { echo "API_SITE_TOKEN is empty in $dir/site.env." >&2; exit 2; }

# limit [token]: the X-RateLimit-Limit the API answers, with the token's header read from standard input.
limit() {
    local headers
    if [ -n "${1:-}" ]; then
        headers=$(printf 'X-Raqam-Site-Token: %s\n' "$1" | docker run -i --rm --network "$network" "$CURL" \
            -s -o /dev/null -D - --max-time 10 -H @- "$URL" 2>/dev/null)
    else
        headers=$(docker run --rm --network "$network" "$CURL" -s -o /dev/null -D - --max-time 10 "$URL" 2>/dev/null)
    fi
    tr -d '\r' <<<"$headers" | sed -n 's/^x-ratelimit-limit: *\([0-9][0-9]*\)$/\1/Ip' | tail -n 1
}

anonymous=$(limit)
site=$(limit "$token")
unset token
if [ -z "$anonymous" ] || [ -z "$site" ]; then
    echo "The API did not answer on $network ($URL): the site is built against the environment's running API." >&2
    exit 1
fi
if [ "$site" -le "$anonymous" ]; then
    echo "API_SITE_TOKEN in $dir/site.env does not get the site's request limit from the API ($site with it, $anonymous without):" >&2
    echo "it must be the API_SITE_TOKEN of backend.env that the running back end was started with." >&2
    exit 1
fi

site_secret=$(value SITE_WEBHOOK_SECRET "$dir/site.env")
backend_secret=$(value SITE_WEBHOOK_SECRET "$dir/backend.env")
if [ -z "$site_secret" ] || [ "$site_secret" != "$backend_secret" ]; then
    unset site_secret backend_secret
    echo "SITE_WEBHOOK_SECRET in $dir/site.env is empty or not the one in backend.env: the site would refuse the publish webhook." >&2
    exit 1
fi
unset site_secret backend_secret

echo "The site's token gets the site's request limit ($site, anyone else $anonymous); the webhook secrets match."
