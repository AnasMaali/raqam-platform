#!/bin/bash
# The checks of deploy/check-site-secrets.sh, which deploy/build.sh runs before it builds a site: against a stand-in for
# the environment's web server on a network of its own (it answers the API's request limit as the platform does: 3000
# for the site's token, 120 for anyone else), with throwaway env files. CI (.github/workflows/edge.yml) and locally.
#
#   deploy/test-site-secrets.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
CADDY=caddy:2.11-alpine
NET=raqam-sitesecrets-test
WEB=raqam-sitesecrets-web
GOOD_TOKEN=good-token-$RANDOM$RANDOM-not-a-secret
OTHER_TOKEN=other-token-$RANDOM$RANDOM-not-a-secret
SECRET=webhook-secret-$RANDOM$RANDOM-not-a-secret
OTHER_SECRET=webhook-other-$RANDOM$RANDOM-not-a-secret

work=$(mktemp -d)
failures=0
passes=0
cleanup() {
    docker rm -f "$WEB" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    rm -rf "$work"
}
trap cleanup EXIT
ok() { passes=$((passes + 1)); echo "  ok    $1"; }
fail() { failures=$((failures + 1)); echo "  FAIL  $1${2:+ ($2)}"; }

# The stand-in: GET /api/v1/site, with the platform's limit header for the token it was started with.
cat > "$work/Caddyfile" <<'CADDY'
{
    admin off
    auto_https off
}
:8080 {
    @site {
        path /api/v1/site
        header X-Raqam-Site-Token {$GOOD_TOKEN}
    }
    handle @site {
        header X-RateLimit-Limit 3000
        respond "{}" 200
    }
    handle /api/v1/site {
        header X-RateLimit-Limit 120
        respond "{}" 200
    }
    respond 404
}
CADDY
chmod 644 "$work/Caddyfile"
docker network create "$NET" >/dev/null
docker run -d --name "$WEB" --network "$NET" --network-alias web -e GOOD_TOKEN="$GOOD_TOKEN" \
    -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY" >/dev/null
for _ in $(seq 1 50); do
    docker run --rm --network "$NET" curlimages/curl:8.17.0 -sf -o /dev/null http://web:8080/api/v1/site 2>/dev/null && break
    sleep 0.2
done

# Every docker command the check runs is written down, so a secret on a command line is found.
mkdir -p "$work/bin"
real_docker=$(command -v docker)
cat > "$work/bin/docker" <<SHIM
#!/bin/bash
printf '%s\n' "\$*" >> "$work/docker-commands"
exec "$real_docker" "\$@"
SHIM
chmod 755 "$work/bin/docker"

# envs <site token> <site's webhook secret> <back end's webhook secret>: a throwaway environment directory.
envs() {
    rm -rf "$work/env"
    mkdir -p "$work/env"
    printf 'SITE_URL=https://raqam.test\nAPI_SITE_TOKEN=%s\nSITE_WEBHOOK_SECRET="%s"\n' "$1" "$2" > "$work/env/site.env"
    printf 'APP_ENV=production\nSITE_WEBHOOK_SECRET=%s\nAPI_SITE_TOKEN=%s\n' "$3" "$GOOD_TOKEN" > "$work/env/backend.env"
}
# run <name> <expected exit> <expected words>: runs the check on the throwaway environment.
run() {
    local name=$1 want=$2 words=$3 out status
    : > "$work/docker-commands"
    out=$(PATH="$work/bin:$PATH" "$here/check-site-secrets.sh" "$work/env" "$NET" 2>&1)
    status=$?
    if [ "$status" != "$want" ]; then fail "$name" "exit $status, expected $want: $out"; return; fi
    if [ -n "$words" ] && ! grep -qF -- "$words" <<<"$out"; then fail "$name" "no \"$words\" in: $out"; return; fi
    if grep -qF -e "$GOOD_TOKEN" -e "$OTHER_TOKEN" -e "$SECRET" -e "$OTHER_SECRET" <<<"$out"; then
        fail "$name" "a secret was printed"; return
    fi
    if grep -qF -e "$GOOD_TOKEN" -e "$OTHER_TOKEN" -e "$SECRET" -e "$OTHER_SECRET" "$work/docker-commands"; then
        fail "$name" "a secret was on a docker command line"; return
    fi
    ok "$name"
}

echo "deploy/check-site-secrets.sh"
envs "$GOOD_TOKEN" "$SECRET" "$SECRET"
run "the site's token gets the site's limit and both webhook secrets match: the build goes on" 0 "3000"
[ -s "$work/docker-commands" ] || fail "the check asked the API through docker" "no docker command was run"

envs "$OTHER_TOKEN" "$SECRET" "$SECRET"
run "a token the API does not know (the anonymous limit) is refused" 1 "does not get the site's request limit"

envs "" "$SECRET" "$SECRET"
run "an empty token is refused" 2 "API_SITE_TOKEN is empty"

envs "$GOOD_TOKEN" "$SECRET" "$OTHER_SECRET"
run "a webhook secret that differs from the back end's is refused, neither printed" 1 "SITE_WEBHOOK_SECRET"

envs "$GOOD_TOKEN" "" "$SECRET"
run "an empty webhook secret is refused" 1 "SITE_WEBHOOK_SECRET"

envs "$GOOD_TOKEN" "" ""
run "an empty webhook secret is refused, even where the back end's is empty too" 1 "SITE_WEBHOOK_SECRET"

envs "$GOOD_TOKEN" "$SECRET" "$SECRET"
docker stop "$WEB" >/dev/null
run "an API that does not answer is refused (the site is built against the running API)" 1 "did not answer"

echo
echo "$passes passed, $failures failed"
[ "$failures" = 0 ]
