# The website, built from frontend/ against the environment's running API (docs/deployment.md; deploy/build.sh runs
# it). The build reads the platform's menus and pages, so it needs the site token: it comes in as a BuildKit secret,
# only for the one step that builds, and is never written to a layer. Before anything leaves the build stage, every
# file the image will hold is searched for the token's value, and the build fails if it is found.
#
#   docker buildx build -f deploy/site.Dockerfile --secret id=api_site_token,env=API_SITE_TOKEN \
#     --build-arg SITE_URL=… --build-arg MEDIA_ORIGINS=… --build-arg API_BASE_URL=… frontend

ARG NODE_IMAGE=node:24-trixie-slim

FROM ${NODE_IMAGE} AS deps
WORKDIR /app
COPY package.json package-lock.json ./
# High and Critical refuse the build, as in CI (.github/scripts/audit.sh); Low and Medium are printed in its log.
RUN npm ci --no-fund --no-audit && npm audit --omit=dev --audit-level=high

FROM deps AS build
# Read by next.config.ts when the site is built: the content security policy and the forms' origin are written then.
ARG SITE_URL
ARG MEDIA_ORIGINS
ARG API_BASE_URL
# The back end release in service (release.env): the pages built ahead are read from its API, so a new back end builds
# the site again even when the site's code is the same (BuildKit's cache does not look at the token or the API).
ARG RAQAM_API_RELEASE
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 RAQAM_STANDALONE=1 \
    SITE_URL=${SITE_URL} MEDIA_ORIGINS=${MEDIA_ORIGINS} API_BASE_URL=${API_BASE_URL} RAQAM_API_RELEASE=${RAQAM_API_RELEASE}
COPY . .
# The same /app as the final stage: next.config.ts names cache-handler.js by its full path.
RUN --mount=type=secret,id=api_site_token,env=API_SITE_TOKEN,required=true \
    test -n "$API_SITE_TOKEN" \
    && npm run build \
    && cp -r public .next/standalone/ \
    && mkdir -p .next/standalone/.next && cp -r .next/static .next/standalone/.next/ \
    && test -f .next/standalone/server.js && test -f .next/standalone/cache-handler.js \
    && if grep -rqF -- "$API_SITE_TOKEN" .next/standalone; then echo "The site token is in the build's files." >&2; exit 1; fi

FROM ${NODE_IMAGE} AS site
# The distribution's security fixes, also those published after the base image: OS_UPDATES is the build's day
# (deploy/build.sh), so the first build of a day installs them again instead of reusing an older layer. npm and corepack
# go: the server is `node server.js`, and npm's own packages would be code in the image that nothing runs.
ARG OS_UPDATES
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/* \
    && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
        /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack
WORKDIR /app
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1 HOSTNAME=0.0.0.0 PORT=3000
# Read only for the server (owned by root); it writes only to .next/cache, which is its own.
COPY --from=build /app/.next/standalone ./
RUN mkdir -p .next/cache && chown node:node .next/cache
USER node
EXPOSE 3000
CMD ["node", "server.js"]
