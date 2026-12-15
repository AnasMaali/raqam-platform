# The edge server in front of both environments (deploy/edge/Caddyfile), built from the repository's root:
#
#   deploy/build.sh production edge        (or: docker build -f deploy/edge.Dockerfile .)
#
# Nothing of an environment and nothing secret is in it: the host names and staging's password hash come from edge.env,
# the certificates from the server's tls/ folder (deploy/edge/compose.yaml).

ARG CADDY_IMAGE=caddy:2.11-alpine

# Throwaway files in the places of the real ones, only so that `caddy validate` loads the configuration the way it
# runs (certificate, key, client CA, password hash). None of them is in the image.
FROM ${CADDY_IMAGE} AS validate-files
RUN apk add --no-cache openssl \
    && mkdir /files && cd /files \
    && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=validate \
        -keyout origin.key -out origin.pem 2>/dev/null \
    && cp origin.pem origin-pull-ca.pem \
    && caddy hash-password --plaintext "$(openssl rand -hex 16)" > staging-hash

FROM ${CADDY_IMAGE} AS edge
# Alpine's security fixes, also those published after the base image (OS_UPDATES: deploy/build.sh, as above).
ARG OS_UPDATES
RUN apk upgrade --no-cache
COPY deploy/edge/Caddyfile deploy/edge/cloudflare-ranges.caddy /etc/caddy/
# A configuration that does not load fails the build: every directive, the certificate files and the hash are read as
# they are on the server.
RUN --mount=type=bind,from=validate-files,source=/files,target=/etc/raqam-edge/tls \
    RAQAM_PRODUCTION_SITE_HOST=raqam.example RAQAM_PRODUCTION_BACKEND_HOST=api.raqam.example \
    RAQAM_STAGING_SITE_HOST=staging.raqam.example RAQAM_STAGING_BACKEND_HOST=staging-api.raqam.example \
    RAQAM_STAGING_USER=validate RAQAM_STAGING_PASSWORD_HASH="$(cat /etc/raqam-edge/tls/staging-hash)" \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
# It listens on 8443 (deploy/edge/compose.yaml publishes it as 443), so the binary needs no capability; with one it
# would not start in a container without any (cap_drop ALL, no-new-privileges).
RUN setcap -r /usr/bin/caddy
ENV XDG_CONFIG_HOME=/tmp/caddy XDG_DATA_HOME=/tmp/caddy
USER 10443:10443
