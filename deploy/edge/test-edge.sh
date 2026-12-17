#!/bin/bash
# The edge server's checks (deploy/edge/Caddyfile): the real image, started by deploy/edge.sh, with throwaway
# certificates, asked from a fake Cloudflare edge (an address in Cloudflare's ranges, showing the zone's client
# certificate) and from an address outside Cloudflare's ranges.
#
#   deploy/edge/test-edge.sh stubs <edge tag>
#       CI. Each environment's web server and site colours are small servers that answer with what they received, so
#       every header the edge passes on is checked exactly.
#   deploy/edge/test-edge.sh rehearsal <edge tag> <site tag>
#       A local rehearsal (docs/deployment.md), with both environments' back ends in service: the real chain
#       Cloudflare -> edge -> web -> PHP. PHP's view of the visitor is read from the API's request limit (one counter per
#       visitor address), the files the web server sends itself are checked, and production's site is switched to
#       <site tag> while visitors keep asking.
#
# Never on the server: it gives a Docker network one of Cloudflare's own ranges for its fake edge.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
deploy=$(cd "$here/.." && pwd)
mode=${1:?usage: deploy/edge/test-edge.sh <stubs|rehearsal> <edge tag> [site tag]}
tag=${2:?usage: deploy/edge/test-edge.sh <stubs|rehearsal> <edge tag> [site tag]}
site_tag=${3:-}
case "$mode" in
    stubs) ;;
    rehearsal) [ -n "$site_tag" ] || { echo "rehearsal: name the site tag to switch production to." >&2; exit 2; } ;;
    *) echo "Mode stubs or rehearsal, not $mode." >&2; exit 2 ;;
esac
if [ -d /srv/raqam ]; then
    echo "This looks like the server (/srv/raqam exists): the edge's checks run on a rehearsal or in CI only." >&2
    exit 2
fi
docker image inspect "raqam-edge:$tag" >/dev/null 2>&1 || { echo "No image raqam-edge:$tag." >&2; exit 2; }

CADDY=caddy:2.11-alpine
CURL=curlimages/curl:8.17.0
PRODUCTION_SITE=raqam.test
PRODUCTION_BACKEND=api.raqam.test
STAGING_SITE=staging.raqam.test
STAGING_BACKEND=staging-api.raqam.test
CLOUDFLARE_NET=103.21.244.0/28 # inside Cloudflare's 103.21.244.0/22
OUTSIDE_NET=198.51.100.0/28    # documentation addresses, outside Cloudflare's ranges
EDGE_CONTAINER=raqam-edge-edge-1

work=$(mktemp -d)
chmod 755 "$work"
made_networks=()
stubs=()
failures=0
passes=0

cleanup() {
    docker rm -f raqam-edgetest-cloudflare raqam-edgetest-outside raqam-edgetest-inside "${stubs[@]}" >/dev/null 2>&1
    RAQAM_EDGE_DIR="$work" "$deploy/edge.sh" down >/dev/null 2>&1
    for net in raqam-edgetest-cloudflare raqam-edgetest-outside "${made_networks[@]}"; do
        docker network rm "$net" >/dev/null 2>&1
    done
    rm -rf "$work"
}
trap cleanup EXIT

ok() { passes=$((passes + 1)); echo "  ok    $1"; }
fail() { failures=$((failures + 1)); echo "  FAIL  $1${2:+ ($2)}"; }
check() { # check <name> <command...>: passes when the command succeeds
    local name=$1; shift
    if "$@"; then ok "$name"; else fail "$name" "${detail:-}"; fi
    detail=
}

# --- Throwaway certificates: the origin's (as Cloudflare's Origin CA would sign), the zone's client certificate for
# --- Authenticated Origin Pulls and the CA the edge trusts for it, and a client certificate from a CA it does not trust.
tls() {
    cd "$work" || exit 1
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=test-origin-ca \
        -keyout origin-ca.key -out origin-ca.pem 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=raqam.test \
        -keyout origin.key -out origin.csr 2>/dev/null
    printf 'subjectAltName=DNS:raqam.test,DNS:*.raqam.test\n' > origin.ext
    openssl x509 -req -in origin.csr -CA origin-ca.pem -CAkey origin-ca.key -CAcreateserial -days 2 \
        -extfile origin.ext -out origin.pem 2>/dev/null
    for ca in pull stranger; do
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=test-$ca-ca" \
            -keyout "$ca-ca.key" -out "$ca-ca.pem" 2>/dev/null
    done
    for client in cloudflare:pull stranger:stranger; do
        name=${client%%:*} ca=${client##*:}
        openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$name" \
            -keyout "$name.key" -out "$name.csr" 2>/dev/null
        printf 'extendedKeyUsage=clientAuth\n' > client.ext
        openssl x509 -req -in "$name.csr" -CA "$ca-ca.pem" -CAkey "$ca-ca.key" -CAcreateserial -days 2 \
            -extfile client.ext -out "$name.pem" 2>/dev/null
    done
    mkdir -p tls
    cp origin.pem origin.key tls/
    cp pull-ca.pem tls/origin-pull-ca.pem
    chmod 644 ./*.pem ./*.key tls/*
    chmod 755 tls
    cd - >/dev/null || exit 1
}

# --- The fake environments (stubs mode): the front networks as deploy/compose.yaml makes them, and on each a small
# --- server under every name the edge sends to. Each answers with what it received.
stub() { # stub <environment> <service> [port]
    local env=$1 service=$2 name="raqam-edgetest-stub-$1-$2"
    docker run -d --name "$name" --network "raqam-$env-front" --network-alias "$env-$service" \
        -e STUB="$env-$service" -v "$work/stub.Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY" >/dev/null
    stubs+=("$name")
}
fake_environments() {
    for env in production staging; do
        net="raqam-$env-front"
        if docker network inspect "$net" >/dev/null 2>&1; then
            echo "$net exists: stubs mode needs a machine without the environments (use rehearsal mode here)." >&2
            exit 2
        fi
        n=$([ "$env" = production ] && echo 10 || echo 20)
        docker network create --subnet "172.30.$n.0/24" --ip-range "172.30.$n.128/25" "$net" >/dev/null
        made_networks+=("$net")
    done
    cat > "$work/stub.Caddyfile" <<'EOF'
{
	admin off
	auto_https off
}
:8080, :3000 {
	header X-Powered-By stub
	header Via "1.1 stub"
	@livez path /api/livez
	respond @livez "ok" 200
	# Read the whole body before answering, as the site and PHP do (the edge's size limit shows only then).
	@body expression `{http.request.body} != "-"`
	respond @body `{"who":"{$STUB}","method":"{method}","host":"{host}","xff":"{header.X-Forwarded-For}","cf":"{header.CF-Connecting-IP}","proto":"{header.X-Forwarded-Proto}","token":"{header.X-Raqam-Site-Token}","visitor":"{header.X-Raqam-Visitor-Ip}","brevo":"{header.X-Raqam-Brevo-Token}","signature":"{header.X-Raqam-Signature}","authorization":"{header.Authorization}"}` 200
}
EOF
    chmod 644 "$work/stub.Caddyfile"
    for env in production staging; do
        stub "$env" web
        stub "$env" site-b
    done
}

# --- The edge, as deploy/edge.sh starts it, with test hosts, the throwaway certificates and a staging password.
start_edge() {
    staging_password=$(openssl rand -hex 16)
    hash=$(docker run --rm "$CADDY" caddy hash-password --plaintext "$staging_password")
    cat > "$work/edge.env" <<EOF
RAQAM_PRODUCTION_SITE_HOST=$PRODUCTION_SITE
RAQAM_PRODUCTION_BACKEND_HOST=$PRODUCTION_BACKEND
RAQAM_STAGING_SITE_HOST=$STAGING_SITE
RAQAM_STAGING_BACKEND_HOST=$STAGING_BACKEND
RAQAM_STAGING_USER=raqam
RAQAM_STAGING_PASSWORD_HASH='$hash'
EOF
    echo "RAQAM_EDGE_TAG=$tag" > "$work/release.env"
    chmod 644 "$work/edge.env" "$work/release.env"
    RAQAM_EDGE_DIR="$work" RAQAM_EDGE_PUBLISH=127.0.0.1: "$deploy/edge.sh" up -d --wait --wait-timeout 60 || {
        docker logs "$EDGE_CONTAINER" 2>&1 | tail -20
        echo "The edge did not start." >&2
        exit 1
    }
    docker network create --subnet "$CLOUDFLARE_NET" raqam-edgetest-cloudflare >/dev/null
    docker network create --subnet "$OUTSIDE_NET" raqam-edgetest-outside >/dev/null
    docker network connect --ip 103.21.244.2 raqam-edgetest-cloudflare "$EDGE_CONTAINER"
    docker network connect --ip 198.51.100.2 raqam-edgetest-outside "$EDGE_CONTAINER"
    docker run -d --name raqam-edgetest-cloudflare --network raqam-edgetest-cloudflare --ip 103.21.244.10 \
        -v "$work:/t:ro" --entrypoint sleep "$CURL" infinity >/dev/null
    docker run -d --name raqam-edgetest-outside --network raqam-edgetest-outside --ip 198.51.100.10 \
        -v "$work:/t:ro" --entrypoint sleep "$CURL" infinity >/dev/null
}

# req <from> <certificate> <host> <path> [curl arguments…]: one request to the edge, as Cloudflare makes it (Host and
# SNI the site's name, port 443 forwarded to the edge's 8443). Sets STATUS (000 when nothing came back), HEADERS, BODY.
req() {
    local from=$1 cert=$2 host=$3 path=$4; shift 4
    local auth=()
    [ "$cert" != none ] && auth=(--cert "/t/$cert.pem" --key "/t/$cert.key")
    local edge=198.51.100.2
    [ "$from" = cloudflare ] && edge=103.21.244.2
    STATUS=$(docker exec "raqam-edgetest-$from" curl -s --max-time 30 --cacert /t/origin-ca.pem "${auth[@]}" \
        --connect-to "$host:443:$edge:8443" -D /tmp/h -o /tmp/b -w '%{http_code}' "$@" "https://$host$path" 2>/dev/null)
    STATUS=${STATUS:-000}
    HEADERS=$(docker exec "raqam-edgetest-$from" cat /tmp/h 2>/dev/null | tr -d '\r')
    BODY=$(docker exec "raqam-edgetest-$from" cat /tmp/b 2>/dev/null)
    docker exec "raqam-edgetest-$from" rm -f /tmp/h /tmp/b
}
cf() { req cloudflare cloudflare "$@"; }
header() { printf '%s\n' "$HEADERS" | sed -n "s/^$1: *//Ip" | tail -n 1; }
has_header() { printf '%s\n' "$HEADERS" | grep -qi "^$1:"; }
field() { printf '%s' "$BODY" | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }
is() { [ "$1" = "$2" ] || { detail="got '$1', wanted '$2'"; return 1; }; }
# Answered from behind the edge: not refused by it (403, 405, 401 with its password prompt) and not failed (000, 5xx).
answered() {
    case "$STATUS" in 000 | 403 | 405 | 421 | 502 | 503 | 504) detail="got $STATUS"; return 1 ;; esac
    ! printf '%s\n' "$HEADERS" | grep -qi '^WWW-Authenticate: Basic' || { detail="the edge asked for the password"; return 1; }
}
asks_password() { [ "$STATUS" = 401 ] && printf '%s\n' "$HEADERS" | grep -qi '^WWW-Authenticate: Basic'; }
staging_auth() { echo "raqam:$staging_password"; }

# Every host, with what it needs to be let in (staging: its password).
hosts=("$PRODUCTION_SITE" "$PRODUCTION_BACKEND" "$STAGING_SITE" "$STAGING_BACKEND")
creds() { case "$1" in staging*) echo "-u $(staging_auth)" ;; esac; }

echo "Edge raqam-edge:$tag, $mode mode"
tls
[ "$mode" = stubs ] && fake_environments
start_edge

echo "Only Cloudflare reaches it"
for host in "${hosts[@]}"; do
    # shellcheck disable=SC2046
    cf "$host" /api/livez $(creds "$host")
    check "$host: Cloudflare with the zone's client certificate gets an answer" answered
done
req cloudflare none "$PRODUCTION_SITE" /
check "no client certificate: the handshake ends, nothing is answered" is "$STATUS" 000
req cloudflare stranger "$PRODUCTION_SITE" /
check "a client certificate from another CA: the handshake ends" is "$STATUS" 000
STATUS=$(docker exec raqam-edgetest-cloudflare curl -s --max-time 10 -k --cert /t/cloudflare.pem --key /t/cloudflare.key \
    -o /dev/null -w '%{http_code}' https://103.21.244.2:8443/ 2>/dev/null)
check "no host name (an address only): nothing is answered" is "${STATUS:-000}" 000
STATUS=$(docker exec raqam-edgetest-cloudflare curl -s --max-time 10 -k --cert /t/cloudflare.pem --key /t/cloudflare.key \
    --connect-to elsewhere.example:443:103.21.244.2:8443 -o /dev/null -w '%{http_code}' https://elsewhere.example/ 2>/dev/null)
check "a host the edge does not serve: nothing is answered" is "${STATUS:-000}" 000
for host in "${hosts[@]}"; do
    req outside cloudflare "$host" / -H 'CF-Connecting-IP: 203.0.113.66' -H 'X-Forwarded-For: 203.0.113.66'
    check "$host: from outside Cloudflare's addresses, even with the client certificate: 403" is "$STATUS" 403
    check "$host: … and nothing behind the edge answered it" eval '! printf %s "$BODY" | grep -q "\"who\""'
done
STATUS=$(docker exec raqam-edgetest-cloudflare curl -s --max-time 10 --cacert /t/origin-ca.pem --cert /t/cloudflare.pem \
    --key /t/cloudflare.key --http1.1 -H 'Host: elsewhere.example' --connect-to "$PRODUCTION_SITE:443:103.21.244.2:8443" \
    -o /dev/null -w '%{http_code}' "https://$PRODUCTION_SITE/" 2>/dev/null)
check "a Host that is not the name the connection was made for: 421" is "$STATUS" 421

echo "Methods"
for host in "${hosts[@]}"; do
    for method in TRACE TRACK PROPFIND PUT PATCH DELETE; do
        # shellcheck disable=SC2046
        cf "$host" /api/livez -X "$method" $(creds "$host")
        check "$host: $method answers 405" is "$STATUS" 405
    done
    check "$host: … and names the allowed methods" is "$(header Allow)" "GET, HEAD, POST, OPTIONS"
    # CONNECT names a host to tunnel to, not a page: refused before any route (421, or 405; 400 from Caddy 2.11's HTTP/2
    # server, which turns away a CONNECT that names a path before Caddy sees it), never passed on.
    # shellcheck disable=SC2046
    cf "$host" /api/livez -X CONNECT $(creds "$host")
    check "$host: CONNECT is refused and never passed on" eval '[ "$STATUS" = 421 ] || [ "$STATUS" = 405 ] || [ "$STATUS" = 400 ]'
done
for method in GET HEAD POST OPTIONS; do
    flag=(-X "$method")
    [ "$method" = HEAD ] && flag=(-I)
    cf "$PRODUCTION_BACKEND" /api/livez "${flag[@]}"
    check "$method passes" answered
done

echo "Headers"
for host in "${hosts[@]}"; do
    # shellcheck disable=SC2046
    cf "$host" / $(creds "$host")
    check "$host: no Server" eval '! has_header Server'
    check "$host: no Via" eval '! has_header Via'
    check "$host: no X-Powered-By" eval '! has_header X-Powered-By'
    check "$host: no Alt-Svc (no HTTP/3)" eval '! has_header Alt-Svc'
done
cf "$PRODUCTION_SITE" / -o /dev/null --http2
check "HTTP/2 to Cloudflare" eval 'printf "%s" "$HEADERS" | head -n 1 | grep -q "^HTTP/2"'

echo "Staging: a password and noindex"
for host in "$STAGING_SITE" "$STAGING_BACKEND"; do
    cf "$host" /
    check "$host: 401 without the password" asks_password
    check "$host: … with noindex" is "$(header X-Robots-Tag)" "noindex, nofollow"
    check "$host: … and no Server" eval '! has_header Server'
    cf "$host" / -u raqam:wrong
    check "$host: 401 with a wrong password" asks_password
    cf "$host" / -u "$(staging_auth)"
    check "$host: in with the password" answered
    check "$host: … still noindex" is "$(header X-Robots-Tag)" "noindex, nofollow"
    cf "$host" /robots.txt
    check "$host: robots.txt without the password, refusing everything" eval '[ "$STATUS" = 200 ] && printf "%s" "$BODY" | grep -q "^Disallow: /$"'
done
cf "$STAGING_SITE" /api/revalidate -X POST -H 'X-Raqam-Signature: sig' -H 'X-Raqam-Timestamp: 1'
check "staging site: the back end's signed webhook (POST /api/revalidate) passes without the password" answered
cf "$STAGING_SITE" /api/revalidate
check "staging site: GET /api/revalidate does not" asks_password
for host in "$PRODUCTION_SITE" "$PRODUCTION_BACKEND"; do
    cf "$host" /
    check "$host: no noindex in production" eval '! has_header X-Robots-Tag'
    check "$host: no password in production" eval '! asks_password'
done

echo "Request sizes"
docker exec raqam-edgetest-cloudflare sh -c 'head -c 1100000 /dev/zero > /tmp/1m; head -c 52500000 /dev/zero > /tmp/50m'
# From the site's own page (its Origin), or the real site refuses the form before it reads the body.
cf "$PRODUCTION_SITE" /api/contact -X POST -H "Origin: https://$PRODUCTION_SITE" -H "Content-Type: application/json" --data-binary @/tmp/1m
check "site: a body over 1 MB answers 413" is "$STATUS" 413
cf "$PRODUCTION_BACKEND" /api/v1/contact -X POST --data-binary @/tmp/50m
check "back end: a body over 50 MB answers 413" is "$STATUS" 413
cf "$PRODUCTION_SITE" /api/contact -X POST -H "Origin: https://$PRODUCTION_SITE" -H "Content-Type: application/json" --data-binary 'x=1'
check "site: a small body passes" eval 'answered && [ "$STATUS" != 413 ]'

if [ "$mode" = stubs ]; then
    echo "What reaches the environments"
    cf "$PRODUCTION_BACKEND" /x -H 'CF-Connecting-IP: 203.0.113.7' -H 'X-Forwarded-For: 6.6.6.6, 203.0.113.7' \
        -H 'X-Forwarded-Proto: https' -H 'X-Raqam-Site-Token: stolen' -H 'X-Raqam-Visitor-Ip: 6.6.6.6' \
        -H 'X-Raqam-Brevo-Token: brevo'
    check "back end: reached its own web server" is "$(field who)" production-web
    check "back end: X-Forwarded-For keeps what Cloudflare wrote and adds the Cloudflare edge's address" \
        is "$(field xff)" "6.6.6.6, 203.0.113.7, 103.21.244.10"
    check "back end: CF-Connecting-IP as Cloudflare wrote it" is "$(field cf)" 203.0.113.7
    check "back end: X-Forwarded-Proto https" is "$(field proto)" https
    check "back end: the Host as Cloudflare sent it" is "$(field host)" "$PRODUCTION_BACKEND"
    check "back end: the site token never comes from outside" is "$(field token)" ""
    check "back end: nor the visitor's address the site names" is "$(field visitor)" ""
    check "back end: Brevo's webhook token passes" is "$(field brevo)" brevo
    cf "$PRODUCTION_SITE" /x -H 'CF-Connecting-IP: 203.0.113.8' -H 'X-Forwarded-For: 203.0.113.8' -H 'X-Raqam-Signature: sig'
    check "site: reached a colour" is "$(field who)" production-site-b
    check "site: X-Forwarded-For is Cloudflare's visitor and edge" is "$(field xff)" "203.0.113.8, 103.21.244.10"
    check "site: CF-Connecting-IP passes" is "$(field cf)" 203.0.113.8
    check "site: the webhook's signature passes" is "$(field signature)" sig
    cf "$STAGING_SITE" /x -u "$(staging_auth)"
    check "staging: reached staging's site" is "$(field who)" staging-site-b
    cf "$STAGING_BACKEND" /x -u "$(staging_auth)"
    check "staging: reached staging's web server" is "$(field who)" staging-web

    echo "Site colours"
    stub production site-a
    for _ in $(seq 1 40); do
        cf "$PRODUCTION_SITE" /x
        [ "$(field who)" = production-site-a ] && break
        sleep 0.5
    done
    check "a colour that comes up healthy is used (site-a first)" is "$(field who)" production-site-a
    # Visitors keep asking (GET and POST) while site-a stops: every request must be answered by the other colour.
    docker exec -d raqam-edgetest-cloudflare sh -c "i=0; : > /tmp/codes; while [ \$i -lt 150 ]; do
        m=GET; [ \$((i % 3)) = 0 ] && m=POST
        curl -s --max-time 30 --cacert /t/origin-ca.pem --cert /t/cloudflare.pem --key /t/cloudflare.key \
          --connect-to $PRODUCTION_SITE:443:103.21.244.2:8443 -X \$m -o /dev/null -w '%{http_code}\n' https://$PRODUCTION_SITE/x >> /tmp/codes
        i=\$((i + 1)); done; touch /tmp/done"
    sleep 1
    docker stop -t 10 raqam-edgetest-stub-production-site-a >/dev/null
    for _ in $(seq 1 120); do docker exec raqam-edgetest-cloudflare test -f /tmp/done && break; sleep 0.5; done
    codes=$(docker exec raqam-edgetest-cloudflare cat /tmp/codes)
    detail="$(printf '%s\n' "$codes" | sort | uniq -c | tr '\n' ' ')"
    check "site-a stopped under load: all 150 requests answered 200" eval '[ "$(printf "%s\n" "$codes" | grep -c "^200$")" = 150 ]'
    cf "$PRODUCTION_SITE" /x
    check "… by site-b afterwards" is "$(field who)" production-site-b
    # An overloaded colour answers late, never not at all. The only colour is frozen for 20 s: its connections are
    # accepted and wait, as on a server whose every worker is busy (and whose health page waits with the rest). A
    # request a second meanwhile: each must get the colour's answer once it moves again, none an empty 502/503 from the
    # edge having taken the only colour out.
    docker exec -d raqam-edgetest-cloudflare sh -c ": > /tmp/slow; i=0; while [ \$i -lt 30 ]; do
        curl -s --max-time 90 --cacert /t/origin-ca.pem --cert /t/cloudflare.pem --key /t/cloudflare.key \
          --connect-to $PRODUCTION_SITE:443:103.21.244.2:8443 -o /dev/null -w '%{http_code}\n' https://$PRODUCTION_SITE/x >> /tmp/slow &
        sleep 1; i=\$((i + 1)); done; wait; touch /tmp/slow-done"
    sleep 2
    docker pause raqam-edgetest-stub-production-site-b >/dev/null
    sleep 20
    docker unpause raqam-edgetest-stub-production-site-b >/dev/null
    for _ in $(seq 1 180); do docker exec raqam-edgetest-cloudflare test -f /tmp/slow-done && break; sleep 0.5; done
    codes=$(docker exec raqam-edgetest-cloudflare cat /tmp/slow)
    detail="$(printf '%s\n' "$codes" | sort | uniq -c | tr '\n' ' ')"
    check "the only colour frozen for 20 s: all 30 requests answered 200 once it moves again" \
        eval '[ "$(printf "%s\n" "$codes" | grep -c "^200$")" = 30 ]'
    # A busy site's server stops taking new connections, and past its queue of waiting ones the kernel drops the next:
    # the edge's connection times out and, as with no colour, answers an empty 502. So the edge opens at most 128
    # connections to a colour and keeps any request past them waiting for one. Here the colour takes 160 waiting
    # connections and is frozen while 250 requests come at once: every one must be answered once it moves again.
    docker rm -f raqam-edgetest-stub-production-site-b >/dev/null
    docker run -d --name raqam-edgetest-stub-production-site-b --network raqam-production-front \
        --network-alias production-site-b --sysctl net.core.somaxconn=160 -e STUB=production-site-b \
        -v "$work/stub.Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY" >/dev/null
    for _ in $(seq 1 40); do cf "$PRODUCTION_SITE" /x; [ "$STATUS" = 200 ] && break; sleep 0.5; done
    docker pause raqam-edgetest-stub-production-site-b >/dev/null
    docker exec -d raqam-edgetest-cloudflare sh -c ": > /tmp/many; seq 1 250 | sed 's|.*|url = \"https://$PRODUCTION_SITE/x\"\\noutput = \"/dev/null\"|' > /tmp/many.urls;
        curl -s --parallel --parallel-immediate --parallel-max 250 --http1.1 --max-time 90 --cacert /t/origin-ca.pem \
          --cert /t/cloudflare.pem --key /t/cloudflare.key --connect-to $PRODUCTION_SITE:443:103.21.244.2:8443 \
          -K /tmp/many.urls -w '%{http_code}\n' >> /tmp/many; touch /tmp/many-done"
    sleep 20
    docker unpause raqam-edgetest-stub-production-site-b >/dev/null
    for _ in $(seq 1 180); do docker exec raqam-edgetest-cloudflare test -f /tmp/many-done && break; sleep 0.5; done
    codes=$(docker exec raqam-edgetest-cloudflare cat /tmp/many)
    detail="$(printf '%s\n' "$codes" | sort | uniq -c | tr '\n' ' ')"
    check "250 requests at once while the only colour is frozen, past its connection queue: all answered 200" \
        eval '[ "$(printf "%s\n" "$codes" | grep -c "^200$")" = 250 ]'
else
    : "${RAQAM_PRODUCTION_ENV_DIR:?set RAQAM_PRODUCTION_ENV_DIR to the production directory of the rehearsal}"
    echo "The real chain: Cloudflare -> edge -> web -> PHP"
    # PHP counts the API's requests per visitor address (120 a minute): two requests counted together came, for PHP,
    # from the same visitor. Fresh addresses each run, so no counter is left from an earlier one.
    v1="203.0.113.$((RANDOM % 120 + 1))" v2="203.0.113.$((RANDOM % 120 + 130))"
    remaining() { header X-Ratelimit-Remaining; }
    cf "$PRODUCTION_BACKEND" /api/v1/site -H "CF-Connecting-IP: $v1" -H "X-Forwarded-For: $v1"
    first=$(remaining)
    check "the API answers through the chain" is "$STATUS" 200
    check "… with a fresh counter for a new visitor" is "$first" 119
    check "… and HSTS: PHP saw https" eval 'has_header Strict-Transport-Security'
    cf "$PRODUCTION_BACKEND" /api/v1/site -H "CF-Connecting-IP: $v1" -H "X-Forwarded-For: 6.6.6.6, $v1"
    check "the same visitor with a forged address before it in X-Forwarded-For: the same counter" is "$(remaining)" 118
    cf "$PRODUCTION_BACKEND" /api/v1/site -H "CF-Connecting-IP: $v2" -H "X-Forwarded-For: $v1, $v2"
    check "another visitor (Cloudflare's CF-Connecting-IP): a counter of its own" is "$(remaining)" 119
    # Inside the front network, beside the site's server: the web server keeps forwarding headers only from the edge.
    docker run -d --name raqam-edgetest-inside --network raqam-production-front --entrypoint sleep "$CURL" infinity >/dev/null
    inside() {
        docker exec raqam-edgetest-inside curl -s --max-time 20 -D - -o /dev/null -H "CF-Connecting-IP: $1" \
            -H "X-Forwarded-For: $1" http://production-web:8080/api/v1/site | tr -d '\r' | sed -n 's/^x-ratelimit-remaining: *//Ip'
    }
    a=$(inside "203.0.113.$((RANDOM % 250 + 1))")
    b=$(inside "203.0.113.$((RANDOM % 250 + 1))")
    check "from the front network with forged CF-Connecting-IP and X-Forwarded-For: counted as the sender itself" is "$b" "$((a - 1))"

    echo "The files the web server sends itself"
    asset=$(docker exec raqam-production-web-1 sh -c 'cd /app/public && ls css/filament/filament/*.css | head -n 1')
    cf "$PRODUCTION_BACKEND" "/$asset"
    check "a panel stylesheet: 200" is "$STATUS" 200
    check "… nosniff" is "$(header X-Content-Type-Options)" nosniff
    check "… X-Frame-Options DENY" is "$(header X-Frame-Options)" DENY
    check "… Referrer-Policy" is "$(header Referrer-Policy)" strict-origin-when-cross-origin
    check "… frame-ancestors 'none'" eval 'header Content-Security-Policy | grep -q "frame-ancestors '"'"'none'"'"'"'
    RAQAM_ENV_DIR="$RAQAM_PRODUCTION_ENV_DIR" "$deploy/compose.sh" production exec -T app sh -c \
        'printf "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>" > storage/app/public/media/edge-test.svg; printf "%%PDF-1.4" > storage/app/public/media/edge-test.pdf'
    for file in edge-test.svg edge-test.pdf; do
        cf "$PRODUCTION_BACKEND" "/storage/media/$file"
        check "a local media $file: 200" is "$STATUS" 200
        check "… sandboxed (CSP sandbox)" eval 'header Content-Security-Policy | grep -q "sandbox"'
        check "… nosniff" is "$(header X-Content-Type-Options)" nosniff
    done
    RAQAM_ENV_DIR="$RAQAM_PRODUCTION_ENV_DIR" "$deploy/compose.sh" production exec -T app rm -f \
        storage/app/public/media/edge-test.svg storage/app/public/media/edge-test.pdf

    echo "A site switch while visitors ask (deploy/site-switch.sh production $site_tag)"
    docker exec -d raqam-edgetest-cloudflare sh -c "i=0; : > /tmp/codes; while [ ! -f /tmp/stop ]; do
        m=GET; [ \$((i % 5)) = 0 ] && m=HEAD
        curl -s --max-time 30 --cacert /t/origin-ca.pem --cert /t/cloudflare.pem --key /t/cloudflare.key \
          --connect-to $PRODUCTION_SITE:443:103.21.244.2:8443 -X \$m -o /dev/null -w '%{http_code}\n' https://$PRODUCTION_SITE/api/livez >> /tmp/codes
        i=\$((i + 1)); done; touch /tmp/done"
    RAQAM_ENV_DIR="$RAQAM_PRODUCTION_ENV_DIR" "$deploy/site-switch.sh" production "$site_tag"
    sleep 3
    docker exec raqam-edgetest-cloudflare touch /tmp/stop
    for _ in $(seq 1 60); do docker exec raqam-edgetest-cloudflare test -f /tmp/done && break; sleep 0.5; done
    codes=$(docker exec raqam-edgetest-cloudflare cat /tmp/codes)
    total=$(printf '%s\n' "$codes" | grep -c .)
    detail="$(printf '%s\n' "$codes" | sort | uniq -c | tr '\n' ' ')"
    check "every one of the $total requests during the switch answered 200" eval '[ "$(printf "%s\n" "$codes" | grep -c "^200$")" = "$total" ] && [ "$total" -gt 20 ]'
fi

echo "The edge keeps no visitor's address"
edge_log=$(docker logs "$EDGE_CONTAINER" 2>&1)
detail=$(printf '%s\n' "$edge_log" | grep -oE '(103\.21\.244\.10|198\.51\.100\.10|203\.0\.113\.[0-9]+)' | sort -u | tr '\n' ' ')
check "its log names none of the addresses that asked (Cloudflare's, the outsider's, the visitors')" \
    eval '! printf "%s\n" "$edge_log" | grep -qE "103\.21\.244\.10|198\.51\.100\.10|203\.0\.113\."'

echo
echo "$passes passed, $failures failed."
[ "$failures" = 0 ]
