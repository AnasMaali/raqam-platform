# Deployment

How the platform runs on its server, and the manual procedure for a deploy. What the images and the server must
provide is in [deployment-requirements.md](deployment-requirements.md); this file is how `deploy/` provides it.

## One server, two environments

Production and staging run on the same server as two compose projects of the same file, `deploy/compose.yaml`:

```
                      Cloudflare
                          |
                    edge web server              one for both: TLS, the outside headers, which host goes where
              /                      \
   raqam-production-front        raqam-staging-front
     web  -> app (PHP-FPM)         web  -> app (PHP-FPM)
     site-a | site-b               site-a | site-b
   raqam-production-data         raqam-staging-data       (internal: no way out to the internet)
     postgres, redis,              postgres, redis,
     meilisearch                   meilisearch
     (+ app, worker, scheduler)    (+ app, worker, scheduler)
```

Each environment has, of its own:

| | production | staging |
|---|---|---|
| Compose project | `raqam-production` | `raqam-staging` |
| PostgreSQL | its own container and volume; database `raqam`, roles `raqam_owner` / `raqam_app` | its own; `raqam_staging`, `raqam_staging_owner` / `raqam_staging_app` |
| Redis | its own container and volume; keys under `raqam_production:` | its own; `raqam_staging:` |
| Meilisearch | its own container and volume; indexes `raqam_production_*` | its own; `raqam_staging_*` |
| Networks | `raqam-production-front` (172.30.10.0/24), `raqam-production-data`, `raqam-production-build` | `raqam-staging-front` (172.30.20.0/24), `raqam-staging-data`, `raqam-staging-build` |
| Volumes | `pgdata`, `redisdata`, `meilidata`, `storage` of the project | the same names in its own project |
| Secret files | `/srv/raqam/production/*.env` | `/srv/raqam/staging/*.env` |
| Memory | `deploy/environments/production.env` | smaller: `deploy/environments/staging.env` |

So staging cannot reach production's data even with every staging password in hand: there is no network between them,
and no shared engine. The cost is memory (three more engines), which staging keeps small. Staging can be stopped
whenever it is not in use (below) without touching production. The edge server is the one shared part: it is the only
thing that can listen on port 443 (below, "The edge server").

Inside an environment:

- **`app`**: PHP-FPM, the API and the panel. Health check: `/livez` over FastCGI (`deploy/php/livez.sh`).
- **`worker`**: `queue:work`, restarted fresh every hour; a stop waits for the job in hand (up to 330 s, the longest job
  is 300 s).
- **`scheduler`**: `schedule:work`.
- **`web`**: the environment's own web server (Caddy, `deploy/web/Caddyfile`): the back end's public files from the same
  release as the code, and everything else to PHP-FPM. The site's server reaches the API through it on the internal
  network (`API_BASE_URL=http://web:8080/api/v1`), never through the internet.
- **`site-a` / `site-b`**: the website, in two colours for a switch without downtime (below). Only one runs between
  deploys. Health check: `/api/livez`, which asks nothing of the API.
- **`postgres`, `redis`, `meilisearch`**: on the data network only, which has no way out.
- **`migrate`**: not a running service; a deploy runs it once, as the schema's owner.
- **`backup`**: not a running service either; the nightly backup and the monthly drill run it (`deploy/backup.sh`,
  `deploy/drill.sh`; deployment-requirements.md, "Backups and restoring"). It is on the data network and on its own
  `egress` network to R2, and reads the media folders only.

The edge server and the environment's web server have fixed addresses on the front network (`.2` and `.3`). PHP
believes forwarding headers from exactly these two (`TRUSTED_LOCAL_PROXIES`, set by the compose file) and from
Cloudflare's ranges (`TRUST_CLOUDFLARE=1`). The web server keeps X-Forwarded-For and X-Forwarded-Proto only from the
edge server; from anyone else it writes them itself.

## Memory

The server has 8 GB. Every container has a hard limit (`deploy/environments/<environment>.env`): it can never take
more, and one that reaches its limit is stopped alone, not the server. A limit is a ceiling, not a reservation: idle,
the whole of staging used about 380 MB of its 2144 MB in the rehearsal. What can still hurt is every container near
its limit at once. Three things keep that from taking the live site down:

- **Builds pause staging.** While `deploy/build.sh` builds, staging is stopped, except what a staging site build reads
  (its PostgreSQL, Redis, Meilisearch, PHP-FPM and web server). Whatever was running is started again when the build
  ends, whether it succeeded or not. So staging does not serve during a build; production always does. The back end's images are the same for both environments (nothing of an
  environment is in them), so a commit already built for one is not built again for the other.
- **The kernel stops the right thing first.** When memory runs out, it stops the process with the highest score: the
  builder (1000), then staging's containers (500), production's last (-500).
- **Swap** (deployment-requirements.md, "Swap"), so a short peak slows the server down instead of stopping anything.
  The builder has no swap of its own: at its limit, the build fails and nothing else is touched.

The sums of the limits, in MB (the edge server 128 more, and an environment's backup 256 while it runs, at night):

| Situation | Production | Staging | Builder | Sum |
|---|---|---|---|---|
| Both environments serving | 4256 | 2144 | | 6400 |
| Staging stopped (`deploy/compose.sh staging stop`) | 4256 | | | 4256 |
| A production build, or a staging back end build (staging paused) | 4256 | | 3072 | 7328 |
| A staging site build (staging keeps what the build reads) | 4256 | 1184 | 3072 | 8512 |
| A production site switch (two colours for a moment) | 5024 | 2144 | | 7168 |
| A staging site switch | 4256 | 2528 | | 6784 |

Only a staging site build passes 8 GB on paper, and only if every container sat at its limit while it ran. Swap and
the order above cover it: the build would be the one stopped. Each build prints the builder's peak (below), so the
figures can be checked on the server itself.

### PHP-FPM's workers (`RAQAM_FPM_MAX_CHILDREN`)

Each worker serves one request at a time; past them, requests wait in FPM's queue. Two limits, and the smaller wins:

- **CPUs:** `(CPUs − 2) × 2.5`. A busy worker uses about 0.4 of a CPU and spends the rest waiting for PostgreSQL and
  Redis (rehearsal, 10 workers all busy on article reads: 3.6 to 3.9 CPUs, about 36 reads a second, 0 errors). Two
  CPUs stay for PostgreSQL, the site and the rest. More workers than that only queue in the kernel instead of in FPM.
- **Memory:** `(RAQAM_APP_MEMORY − 256 MB) ÷ 16 MB`. 256 MB is room for one request at PHP's `memory_limit` (an
  image being re-encoded); 16 MB a busy worker with margin (measured: the whole container, 10 busy workers, peaked at
  117 MB, about 11 MB a worker with the shared cache).

On the server, from the checkout (production; staging keeps 3, it shares the CPUs with production):

```sh
awk -v c="$(nproc)" -v m="$(sed -n 's/^RAQAM_APP_MEMORY=\([0-9]*\)m$/\1/p' deploy/environments/production.env)" 'BEGIN { cpu = int((c - 2) * 2.5); mem = int((m - 256) / 16); n = cpu < mem ? cpu : mem; if (n < 2) n = 2; printf "%d CPUs: %d, %d MB: %d -> RAQAM_FPM_MAX_CHILDREN=%d\n", c, cpu, m, mem, n }'
```

An 8-CPU server with 768 MB gives 15 (CPUs 15, memory 32); a 4-CPU one, 5. Put the value in
`deploy/environments/production.env` and release. Then, at a busy hour: `deploy/compose.sh production logs app | grep -c
"max_children"` counts the times every worker was busy (FPM writes "server reached pm.max_children"), and `docker stats
--no-stream raqam-production-app-1` shows the CPUs PHP takes. Many such lines with CPUs to spare: one or two workers
more; PHP near `(CPUs − 2) × 100 %`: no more workers, the server needs CPUs.

## The edge server

One Caddy for both environments (`deploy/edge/Caddyfile`, image `raqam-edge:<commit>`, its own compose project
`raqam-edge` in `deploy/edge/compose.yaml`, run through `deploy/edge.sh`). It is the only container that listens to the
outside: port 443, IPv4, TCP. It sits on both environments' front networks at their fixed `.2` address, and sends each
host to its environment:

| Host (edge.env) | Goes to |
|---|---|
| `RAQAM_PRODUCTION_SITE_HOST` | production's site colours, `site-a` then `site-b`, whichever is up |
| `RAQAM_PRODUCTION_BACKEND_HOST` | production's web server (the API, the panel, the webhooks, the media while local) |
| `RAQAM_STAGING_SITE_HOST` | staging's site colours, behind staging's password |
| `RAQAM_STAGING_BACKEND_HOST` | staging's web server, behind staging's password |

**Only Cloudflare reaches it.** Three locks, each enough on its own to refuse a machine that is not Cloudflare:

1. **TLS with Cloudflare's client certificate.** The edge shows the Cloudflare origin certificate (Cloudflare's SSL mode
   "Full (strict)") and requires the client certificate of the zone's Authenticated Origin Pulls. A connection without
   it, with another CA's, without a host name, or for a host the edge does not serve ends in the handshake. A request
   whose `Host` is not the name the connection was made for answers 421.
2. **Cloudflare's addresses.** A request from an address outside Cloudflare's ranges answers 403 and reaches nothing,
   whatever certificate it showed. The list is `deploy/edge/cloudflare-ranges.caddy`, the same as
   `backend/config/cloudflare.php` (`php artisan proxies:cloudflare-ranges --write` writes both; a test keeps them
   equal).
3. **The firewall** in front of the server (deployment-requirements.md, "The edge server").

So everything an environment receives came through Cloudflare. Cloudflare writes `CF-Connecting-IP` itself and adds
the visitor to `X-Forwarded-For`; the edge keeps both, adds the Cloudflare edge's address to `X-Forwarded-For` and sends
`X-Forwarded-Proto: https`. The environment's web server keeps them from the edge alone, PHP reads them
(`TrustedProxies`), and the site's server believes `CF-Connecting-IP` (`TRUST_CLOUDFLARE=1`).

**What it refuses or takes off**, for every host:
- any method but GET, HEAD, POST and OPTIONS: 405 with `Allow` (the account routes' PUT, PATCH and DELETE are called by
  the site's server on the internal network, never through the edge);
- a body over 1 MB to the site, or over 48 MiB to the back end (PHP's `post_max_size`): 413;
- `Server`, `Via` and `X-Powered-By` on every answer, the edge's own and its errors included; no HTTP/3, so no
  `Alt-Svc`;
- on the back ends' hosts, the headers only the site's server may send (`X-Raqam-Site-Token`, `X-Raqam-Visitor-Ip`,
  `X-Raqam-Visitor-Ua`): the token is worth nothing from outside even if it leaked.

**Staging** answers `X-Robots-Tag: noindex, nofollow` on everything, a `robots.txt` that refuses every crawler, and asks
for staging's password (basic auth) before anything else. The one request that passes without it is the back end's
signed webhook to its site (`POST /api/revalidate`).

**The site's colours.** The edge sends visitors to the first colour it can reach. A request that cannot reach one
tries the other for up to 10 s: any method when the connection failed, and a GET also when the answer broke off. A
colour whose connection failed is left aside for 2 s, then tried again. The edge asks no health page on a timer: an
overloaded server answers it late, with every other request, and taking the only colour out for that would turn slow
answers into an empty 503 for every visitor, cached pages included (at 50 visitors a second in the rehearsal: QA-11,
finding 14). So a slow site stays in service, and only a colour that cannot be reached leaves. The edge also opens
at most 128 connections to a colour: a request past them waits at the edge for one to come free, instead of being
one more connection that the busy site's server would not take (its queue holds 511; past that the kernel drops the
connection and the edge would answer an empty 502). An overloaded site answers late, never empty. A new colour is
put in service by `deploy/site-switch.sh` once its own health check passes; it needs nothing from the edge. The back end's web server is restarted by every
release: a request that cannot reach it waits up to 10 s.

**No access log.** The edge writes only its own start, stop and errors. Visitors' addresses are in Cloudflare's logs
and, as HMACs, in the platform's tables; none is kept on the server.

### The edge's files on the server

```
/srv/raqam/edge/            mode 700, owned by the deploy user
  edge.env                  the four host names and staging's password hash (deploy/env-files/edge.env.example), mode 600
  release.env               the edge's image in service (written by deploy/edge.sh)
  tls/                      mode 700, owned by uid 10443 (the edge's user, nobody else on the server)
    origin.pem, origin.key  the Cloudflare origin certificate and its key (mode 600)
    origin-pull-ca.pem      the CA of the zone's client certificate (Authenticated Origin Pulls)
```

How each file is made is in deployment-requirements.md, "The edge server". `edge.env` is read by compose; the `tls/`
files by the edge alone (uid 10443, read only).

### Starting it, and a new edge

Both environments' front networks must exist (each environment's first start makes its own; `deploy/compose.sh
staging up --no-start` makes staging's without starting it). Then, from the checkout:

```sh
deploy/build.sh production edge        # raqam-edge:<commit>; the build fails if the configuration does not load
deploy/edge.sh release <tag>           # loads it with this server's edge.env and tls/ first, then replaces the edge
```

`deploy/edge.sh release` checks the image with the server's real settings and certificates before it touches the
running edge: a wrong host name, certificate or hash stops there, and the edge in service goes on. Replacing the edge
leaves both sites unanswered for about a second (Cloudflare answers 502 meanwhile), so it is done only when
`deploy/edge/` changes, not at every deploy. `deploy/edge.sh ps`, `deploy/edge.sh logs --tail 50` look at it.

### Its checks

`deploy/edge/test-edge.sh` runs the real image with throwaway certificates and asks it from a fake Cloudflare edge (an
address in Cloudflare's ranges, with the zone's client certificate) and from an address outside them. Never on the
server: it gives a Docker network one of Cloudflare's ranges.

- `deploy/edge/test-edge.sh stubs <tag>` (CI, `.github/workflows/edge.yml`): both environments are small servers that
  answer with what they received, so every header the edge passes on is checked to the character; one colour is
  stopped while 150 requests (GET and POST) are asked, and all must answer 200.
- `RAQAM_PRODUCTION_ENV_DIR=… deploy/edge/test-edge.sh rehearsal <tag> <site tag>` (a local rehearsal with both
  environments' back ends in service): the real chain Cloudflare -> edge -> web -> PHP. PHP's view of the visitor is
  read from the API's request limit, which counts per visitor address: a forged address before the visitor's in
  `X-Forwarded-For` keeps the same counter, another visitor gets its own, and a container on the front network forging
  `CF-Connecting-IP` and `X-Forwarded-For` is counted as itself. The files the web server sends itself are checked, and
  production's site is switched to `<site tag>` while visitors keep asking: every request must answer 200.

## What is on the server

```
/srv/raqam/
  checkout/                  the repository, at the commit being deployed
  production/                mode 700, owned by the deploy user
    backend.env              the back end's settings and secrets
    owner.env                the schema owner's password (migrations only)
    site.env                 the website's settings and the site token
    postgres.env             PostgreSQL's superuser and the two roles' passwords: the first start only ("The containers")
    redis.env                Redis's password
    meilisearch.env          Meilisearch's master key
    backup.env               the backups' bucket, tokens and public key (deploy/env-files/backup.env.example)
    release.env              the images in service (written by the scripts; nothing secret)
  staging/                   the same files, with other values
  edge/                      the edge server's settings and certificates (above, "The edge server")
```

Every secret file is mode 600. Their names are in `deploy/env-files/*.example`. The values come from the password
manager, and every environment has its own: no password, key or token is shared between production and staging.

No secret is in the repository, in `deploy/compose.yaml` or in any image. The containers read the files when they start.
The back end caches its configuration and routes then, inside the container. `deploy/build.sh` checks every image it
builds with `deploy/scan-image.sh`: every layer and the image's configuration are searched for every secret value in
the environment's files, and the build fails if one is found.

## The containers

Every container runs with `no-new-privileges` and without any capability (`cap_drop: ALL`); none is privileged. What
each one holds besides (`deploy/compose.yaml`; checked by `deploy/test-compose.sh` in CI):

| Service | Runs as | Root filesystem | Secrets |
|---|---|---|---|
| `postgres` | `postgres` | read only; tmpfs for its socket folder and `/tmp` | none once the roles exist (below) |
| `redis` | `redis` | read only; tmpfs `/tmp` | its password |
| `meilisearch` | root of its own container, without capabilities (its image has no other user, its volume is root's) | read only; tmpfs `/tmp`, its temporary indexing files on its volume | its master key |
| `web` | `nobody` | read only; tmpfs `/tmp` | none |
| `app` | `www-data` | writable: it caches its configuration and routes at start, and PHP writes uploads to `/tmp` (up to the upload limit, too large for memory) | `backend.env` |
| `worker`, `scheduler`, `migrate` | `www-data` | writable, as `app` | `backend.env` less the secrets only web requests use: `ADMIN_CODE_KEY`, `API_SITE_TOKEN`, `HEALTH_TOKEN`, `TURNSTILE_SECRET_KEY`, `TURNSTILE_PANEL_SECRET`, `BREVO_WEBHOOK_TOKEN` (blanked in `deploy/compose.yaml`; the back end asks for them only where it serves requests) |
| `site-a`, `site-b` | `node` | writable: the image optimiser keeps its pictures in `.next/cache` | `site.env` |
| `backup` | `www-data` | the image's | `owner.env`, `backup.env` |

- **`postgres.env` is for the first start.** It makes the superuser and the two roles on an empty volume. Once the
  environment has started once, move the file off the server (into the password manager) and recreate the container:
  `deploy/compose.sh <environment> up -d postgres`. It then holds no password at all (`docker inspect` shows none);
  compose reads the file only when it is there. The roles' passwords stay in `backend.env` and `owner.env`. Put the
  file back only to start PostgreSQL on an empty volume again.
- **A Redis volume made before Redis ran as `redis`** (a rehearsal, never a new server: a new volume takes the image's
  ownership) holds root's files, which `redis` cannot write. Give them to it once, Redis stopped:
  `docker run --rm -v <project>_redisdata:/data redis:8.2-alpine chown -R redis:redis /data`.

## The images

| Image | Built from | Holds |
|---|---|---|
| `raqam-backend:<commit>` | `deploy/backend.Dockerfile`, target `app` | PHP 8.4-FPM with production settings, the extensions (GD with AVIF, PostgreSQL, Redis, intl, zip, …), ffmpeg/ffprobe, the code, the Composer packages without the development ones, the panel's theme, the compiled views. Runs as `www-data`. |
| `raqam-web:<commit>` | the same file, target `web` | Caddy and the back end's `public/` of the same commit. Runs as `nobody`. |
| `raqam-site:<commit>` | `deploy/site.Dockerfile` | Node 24 and the site's standalone server. Runs as `node`. |
| `raqam-backup:<commit>` | `deploy/backup.Dockerfile`, built with the back end's | PostgreSQL 16's client programs, age, rclone, the backup and drill scripts and the back end's restore checks of the same commit. Runs as `www-data` (the media's owner). |

The tag is the commit (12 characters), so a release can always be found again. `deploy/build.sh` refuses a checkout
with changes.

### Building on the server

```sh
deploy/build.sh production backend
deploy/build.sh production site
```

- **A build never starves the live site.** It runs in BuildKit's own container (below), started for the build and
  stopped after it, with a memory limit (`RAQAM_BUILD_MEMORY`, no swap), a low share of the processors
  (`RAQAM_BUILD_CPU_SHARES`, 128 against the containers' 1024) and the highest OOM score (1000). Every step of the build
  takes all three. Staging pauses meanwhile ("Memory" above). The images are only built: nothing running changes.
- **One back end build serves both environments.** The back end's images hold nothing of an environment, so they
  share one builder and its cache, and a commit already built for one is not built again for the other. That builder
  takes its limits from the environment whose build first made it (both files have the same).
- **The site is built against the environment's running API.** The build reads the menus and pages from it at
  `http://web:8080`, as the running site does. Build
  the back end and put it in service first. A new back end in service always builds the site again, even with the
  same site code (BuildKit's cache would otherwise keep pages read from the older API).
- **The site token** goes into the site's build as a BuildKit secret, for the one step that builds. It is never in a
  layer. Before anything leaves that step, every file of the build is searched for it, and then the whole image is
  searched again (`scan-image.sh`).
- **The site's secrets are checked first** (`deploy/check-site-secrets.sh`), before staging pauses or the builder
  starts. The running API is asked from the build network without the token and with it: the token must get the
  site's request limit (3000 a minute), not a visitor's (120). A wrong token would build a site that works until
  visitors come, all of its pages then sharing one visitor's limit. `SITE_WEBHOOK_SECRET` must be the same in
  `site.env` and `backend.env`, or the site refuses every publish webhook. Neither value is printed or put on a command
  line. Its own checks: `deploy/test-site-secrets.sh` (CI, in the edge workflow).
- Each build prints its time and the builder's peak memory. Measured figures are in
  [deployment-requirements.md](deployment-requirements.md#building-the-images).

### The builder

A build runs `npm ci` and `composer install`: code from hundreds of packages, install scripts included. One compromised
package must not become root on the server, beside the database and the secret files. So:

- **Rootless BuildKit, never privileged** (`moby/buildkit:v0.35.1-rootless`, pinned; `docker buildx` with the
  `remote` driver). BuildKit runs as an unprivileged user (uid 1000). Each step of a build is root only inside a user
  namespace of its own (uid 1000 outside it), in its own process namespace: it cannot see BuildKit or another step.
- **What it needs, and nothing more:** Docker's seccomp filter off (`seccomp=unconfined`: without it the user
  namespace cannot be made) and an AppArmor profile that allows user namespaces (`RAQAM_BUILD_APPARMOR`,
  `unconfined` by default, as BuildKit's documentation says). No `--privileged`, no added capability, no device, no
  host path but its cache volume. `build.sh` refuses to build with a builder that is privileged or whose OOM score is
  not 1000.
- **Its network.** The back end's builder is on Docker's default network: the internet (packages, base images),
  nothing of the platform. The site's builder also joins the environment's `build` network, an internal one where the
  web server is alone. Checked in the rehearsal, from inside a build step: the web server answers; PHP-FPM (by name
  and by address), the site, the edge's address, the environment's PostgreSQL and those of the other environment do
  not.

**On the server, once, before the first build** (the rehearsal ran on Docker Desktop, which has no AppArmor):

```sh
sysctl user.max_user_namespaces                       # more than 0
sysctl kernel.apparmor_restrict_unprivileged_userns   # Ubuntu 23.10 and later: 1 by default
docker run --rm --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
  --entrypoint rootlesskit moby/buildkit:v0.35.1-rootless sh -c 'id -u' && echo "rootless builds: ok"
```

If the last command prints `ok`, builds work as they are. If it fails with `operation not permitted` and
`kernel.apparmor_restrict_unprivileged_userns` is 1, Ubuntu's AppArmor is refusing user namespaces to unconfined
programs. The narrow fix is an AppArmor profile for the builder that allows them (`userns,`), loaded on the server and
named in `RAQAM_BUILD_APPARMOR`. The wide one, setting that sysctl to 0, allows them to every program on the server.
That is a decision for the server's setup, made there with the command above as the test. `build.sh` stops with an
error if BuildKit cannot start, so a wrong setting never builds anything.

## First start of an environment

The edge server comes after the first environment's networks exist (step 3 makes them) and before anything is
reachable from outside: "The edge server", above.

1. Put the checkout at `/srv/raqam/checkout`. Make `/srv/raqam/<environment>/` (mode 700) and its secret files from
   `deploy/env-files/*.example` (mode 600). Leave `MEILISEARCH_KEY` empty for now.
2. Build the back end: `deploy/build.sh <environment> backend`. It prints the tag.
3. Start the data services and create the search key. With PostgreSQL's volume empty, its first start makes the two
   roles and the database (`deploy/postgres/init-raqam.sh`).
   ```sh
   echo "RAQAM_BACKEND_TAG=<tag>" > /srv/raqam/<environment>/release.env
   echo "COMPOSE_PROFILES=site-a" >> /srv/raqam/<environment>/release.env
   deploy/compose.sh <environment> up -d --wait postgres redis meilisearch
   deploy/compose.sh <environment> run --rm -e APP_ENV=local -it app php artisan search:create-key
   ```
   The command asks for the master key (hidden) and prints the scoped key once. Put it in `backend.env` as
   `MEILISEARCH_KEY`. `APP_ENV=local` is for this one command only: production refuses to start without the key it is
   about to make. The roles exist now: move `postgres.env` off the server and recreate PostgreSQL ("The containers").
4. Put the back end in service: `deploy/release.sh <environment> <tag>`. It migrates, applies the grants, and starts the
   back end (below). Then index everything once:
   `deploy/compose.sh <environment> exec app php artisan search:reindex`.
5. Make the first admin: `deploy/compose.sh <environment> exec -it app php artisan admin:create`.
6. Build the site and put it in service: `deploy/build.sh <environment> site`, then
   `deploy/site-switch.sh <environment> <tag>`.
7. Backups (deployment-requirements.md, "Backups and restoring"): make the environment's bucket, tokens and age key
   pair, and `backup.env` from `deploy/env-files/backup.env.example` (mode 600). Run `deploy/backup.sh <environment>`
   once, then `deploy/drill.sh <environment>` once with the private key, and only then add the cron line.

## Every deploy

On the server, from `/srv/raqam/checkout`:

```sh
git fetch && git checkout <commit>
deploy/build.sh production backend        # prints the tag; nothing running changes
deploy/release.sh production <tag>        # migrations as the owner, grants, back end restarted
deploy/build.sh production site           # against the new API
deploy/site-switch.sh production <tag>    # the new site starts; once healthy it serves and the old one stops
```

`deploy/release.sh`:
1. writes the tag into `release.env`;
2. runs `php artisan raqam:install` once in the `migrate` service, signed in as the owner role (`owner.env`): the
   migrations, the install commands, `search:setup`;
3. applies `database/roles/production-roles.sql` as the owner (idempotent: it covers the tables a new migration made);
4. starts PHP-FPM, the worker, the scheduler and the web server on the new images, and waits for their health checks.

`deploy/site-switch.sh` starts the new release in the colour that is not serving, while the old one goes on serving. Only
once the new one answers its health check does `release.env` name it, and the old one is stopped. A release that does
not become healthy within three minutes is stopped instead, and the old one keeps serving. The edge server sends
visitors to whichever colour is up.

Deploy staging first, the same way, and check it there. The edge server is built and replaced only when
`deploy/edge/` changes ("The edge server", above).

**Going back** to an earlier release: `deploy/release.sh <environment> <older tag>` and `deploy/site-switch.sh
<environment> <older tag>`, if those images are still on the server. A migration is not undone this way. Before the
first production deploy a migration may still be regenerated; after it, a schema change is a new migration that the
older code must also accept.

## Staging, stopped and started

```sh
deploy/compose.sh staging stop      # everything of staging; production does not notice
deploy/compose.sh staging up -d --wait
```

Stopping keeps every volume. `down` would remove the containers and networks but keep the volumes. `down -v` would also
remove staging's data, and is never needed.

## Looking at an environment

```sh
deploy/compose.sh production ps
deploy/compose.sh production logs --tail 100 app worker
deploy/compose.sh production exec app php artisan about
```

The containers log to Docker's `local` driver: at most 5 files of 10 MB for each container.
