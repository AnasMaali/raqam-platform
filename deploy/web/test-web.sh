#!/bin/bash
# The checks of the environment's web server (deploy/web/Caddyfile) on the files it sends itself: the real configuration
# in the pinned Caddy image, over a throwaway public folder shaped like the back end's (the panel's built files, media
# on the local disk, hidden names). PHP is not started: what reaches PHP answers 502, so a 404 is this server's own.
# CI (.github/workflows/edge.yml) and locally.
#
#   deploy/web/test-web.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
deploy=$(cd "$here/.." && pwd)
CADDY=caddy:2.11-alpine
CURL=curlimages/curl:8.17.0
NET=raqam-webtest
WEB=raqam-webtest-web
HEX=0123456789abcdef0123456789abcdef01234567

work=$(mktemp -d)
chmod 755 "$work"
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

# The public folder: as the image has it (public/storage is the media's folder), with hidden names a deploy could leave.
pub=$work/public
mkdir -p "$pub/build/assets" "$pub/css/filament/filament" "$pub/storage/media/2026/12" "$pub/.well-known" "$pub/a/.git"
echo 'body{}' > "$pub/build/assets/theme-Bx3kP9aQ.css"
echo 'body{}' > "$pub/css/filament/filament/app.css"
for name in "$HEX.jpg" "${HEX}_md.webp" "${HEX}_xl.avif" "${HEX}_thumb.jpg" "${HEX}_og.webp" "$HEX.pdf" ".hidden.jpg"; do
    echo x > "$pub/storage/media/2026/12/$name"
done
echo '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$pub/storage/media/2026/12/$HEX.svg"
echo 'Contact: mailto:security@example.org' > "$pub/.well-known/security.txt"
echo '<IfModule mod_rewrite.c></IfModule>' > "$pub/.htaccess"
echo 'APP_KEY=not-a-secret' > "$pub/.env"
echo '[core]' > "$pub/a/.git/config"
chmod -R a+rX "$pub"

docker network create "$NET" >/dev/null
docker run -d --name "$WEB" --network "$NET" --network-alias web -e EDGE_ADDRESS=10.255.255.254 \
    -e PHP_UPSTREAM=127.0.0.1:9 -v "$deploy/web/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$pub:/app/public:ro" "$CADDY" >/dev/null
for _ in $(seq 1 50); do
    docker run --rm --network "$NET" "$CURL" -s -o /dev/null http://web:8080/build/assets/theme-Bx3kP9aQ.css 2>/dev/null && break
    sleep 0.2
done

# ask <path>: status line and headers of a GET (lower-cased names), as curl sends it.
ask() { docker run --rm --network "$NET" "$CURL" -s -o /dev/null -D - --path-as-is "http://web:8080$1" | tr -d '\r'; }
status() { sed -n '1s/^HTTP\/[0-9.]* \([0-9]*\).*/\1/p' <<<"$1"; }
header() { sed -n "s/^$2: *//Ip" <<<"$1" | tail -n 1; }

HSTS='max-age=31536000; includeSubDomains'
YEAR='public, max-age=31536000, immutable'
HOUR='public, max-age=3600'

echo "deploy/web/Caddyfile: headers of the files it sends itself"
for path in /build/assets/theme-Bx3kP9aQ.css /css/filament/filament/app.css "/storage/media/2026/12/$HEX.jpg" "/storage/media/2026/12/$HEX.svg"; do
    a=$(ask "$path")
    [ "$(status "$a")" = 200 ] && [ "$(header "$a" strict-transport-security)" = "$HSTS" ] \
        && [ "$(header "$a" x-content-type-options)" = nosniff ] \
        && ok "$path: 200, HSTS as PHP sends it, nosniff" || fail "$path: 200, HSTS as PHP sends it, nosniff" "$(head -c 300 <<<"$a")"
done
a=$(ask "/storage/media/2026/12/$HEX.svg")
case "$(header "$a" content-security-policy)" in
    sandbox*) ok "an SVG keeps its sandbox" ;;
    *) fail "an SVG keeps its sandbox" "$(header "$a" content-security-policy)" ;;
esac

echo "deploy/web/Caddyfile: how long a browser and Cloudflare keep a file"
for path in /build/assets/theme-Bx3kP9aQ.css "/storage/media/2026/12/$HEX.jpg" "/storage/media/2026/12/${HEX}_md.webp" \
    "/storage/media/2026/12/${HEX}_xl.avif" "/storage/media/2026/12/$HEX.pdf"; do
    a=$(ask "$path")
    [ "$(header "$a" cache-control)" = "$YEAR" ] && ok "$path: a year, immutable (never changes under its name)" \
        || fail "$path: a year, immutable" "cache-control: $(header "$a" cache-control)"
done
for path in "/storage/media/2026/12/${HEX}_thumb.jpg" "/storage/media/2026/12/${HEX}_og.webp"; do
    a=$(ask "$path")
    [ "$(header "$a" cache-control)" = "$HOUR" ] && ok "$path: an hour (cut again under its name when the focal point moves)" \
        || fail "$path: an hour" "cache-control: $(header "$a" cache-control)"
done
a=$(ask /css/filament/filament/app.css)
[ -z "$(header "$a" cache-control)" ] && ok "/css/filament/…: no long cache (its name does not change with its content)" \
    || fail "/css/filament/…: no long cache" "cache-control: $(header "$a" cache-control)"

echo "deploy/web/Caddyfile: hidden names"
for path in /.htaccess /.env /a/.git/config /%2eenv /storage/media/2026/12/.hidden.jpg /.git/HEAD /.user.ini; do
    a=$(ask "$path")
    [ "$(status "$a")" = 404 ] && ok "$path: 404, from this server" || fail "$path: 404, from this server" "$(head -n 1 <<<"$a")"
done
a=$(ask /.well-known/security.txt)
[ "$(status "$a")" = 200 ] && ok "/.well-known/security.txt: still served" || fail "/.well-known/security.txt: still served" "$(head -n 1 <<<"$a")"
a=$(ask /.well-known/change-password)
[ "$(status "$a")" = 502 ] && ok "/.well-known/… without a file: still handed to PHP" || fail "/.well-known/… without a file: still handed to PHP" "$(head -n 1 <<<"$a")"
a=$(ask /api/v1/site.json)
[ "$(status "$a")" = 502 ] && ok "a dot inside a name is not hidden: handed to PHP" || fail "a dot inside a name is not hidden" "$(head -n 1 <<<"$a")"

echo "deploy/backend.Dockerfile.dockerignore"
grep -qx 'backend/public/.htaccess' "$deploy/backend.Dockerfile.dockerignore" \
    && ok "Laravel's .htaccess (Apache rules Caddy never reads) stays out of the image" \
    || fail "Laravel's .htaccess stays out of the image"

echo
echo "$passes passed, $failures failed"
[ "$failures" = 0 ]
