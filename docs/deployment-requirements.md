# Deployment requirements

Things the production image and server must provide. The application checks some of them at boot
(`ProductionChecks`) and warns about others on the panel's home.

## Mandatory before launch (not optional)

These two belong to deployment, but the site must not go live without them (decision 2026-10-25). Both are built; what
remains is setting them at deploy:

1. **Turnstile on the admin sign-in** (24.9), built. The sign-in page shows Cloudflare's widget (action `admin-login`);
   the server asks siteverify after the limits and before the account is looked at, and refuses unless Cloudflare says it
   was solved for that action on the panel's host. Any failure to ask Cloudflare refuses (fails closed). A refusal keeps
   the visitor on the page with a general message, counts against the limits like a wrong password, and is a
   `login_attempts` row (`turnstile`). One address writes at most its hourly limit of rows (30): once that is used up,
   nothing more is written. Cloudflare's script and frame are allowed in the content security policy of the sign-in
   page only; every other page keeps `frame-src 'none'`.
   - **Set at deploy:** a separate Turnstile widget for the panel, limited to the panel's host:
     `TURNSTILE_PANEL_SITE_KEY`, `TURNSTILE_PANEL_SECRET` (not the site's secret), `TURNSTILE_PANEL_HOSTNAMES` (the
     panel's host). Production refuses to start without them, with the site's secret, or with Cloudflare's test keys.
   - **Break glass:** `TURNSTILE_PANEL_OFF=1` lets the sign-in work without the widget (for example, Cloudflare's widget
     down). While it is set, `auth:panel-turnstile` (hourly) alerts the admins once a day by bell and e-mail, and the
     audit log records when it was set and taken off. Take it off as soon as it is no longer needed.
2. **Trusted proxies: Cloudflare's ranges and the local reverse proxy** (24.2), built. The chain is visitor -> Cloudflare ->
   Caddy -> PHP. `App\Http\Middleware\TrustedProxies` believes forwarding headers only from `TRUSTED_LOCAL_PROXIES`
   (Caddy's address or its docker network; empty = `127.0.0.1,::1`; never `*`, never wider than a /16 or an IPv6 /48:
   production refuses to start) and, with `TRUST_CLOUDFLARE=1` (the same switch as the site's), Cloudflare's ranges in
   `config/cloudflare.php`. The visitor is the rightmost address in X-Forwarded-For that is not one of those machines;
   CF-Connecting-IP is read only when the hop that reached Caddy is a Cloudflare edge, and dropped otherwise. IPv4
   written as IPv6 (`::ffff:`) is read as IPv4. The site's own server calls the API directly; its
   `X-Raqam-Visitor-Ip` counts only with the site token.
   - **Set at deploy:** `TRUST_CLOUDFLARE=1`. `TRUSTED_LOCAL_PROXIES` is set by `deploy/compose.yaml`: the edge server's
     and the environment's web server's fixed addresses. Both Caddys add the address they were reached from to
     X-Forwarded-For and keep X-Forwarded-Proto from the one before them only (the edge from Cloudflare's ranges, the
     web server from the edge): `deploy/edge/Caddyfile`, `deploy/web/Caddyfile`, checked end to end by
     `deploy/edge/test-edge.sh` ("The edge server", below).
   - **Cloudflare's lists:** `proxies:cloudflare-ranges` runs every Monday and alerts the admins in the bell when
     Cloudflare's published lists differ; it never changes a running server. To take a new list:
     `php artisan proxies:cloudflare-ranges --write` on a development machine, then a pull request and a deploy.
   - The origin refuses connections that do not come from Cloudflare (the edge server's client certificate and address
     checks, and the firewall: "The edge server", below), so its address cannot be used to skip the WAF.

Both are sign-in parts: they are built and tested step by step, and the launch checklist cannot be closed without them.
Both are built.

## The panel's theme: a Node stage in the image build

The admin panel's look (Raqam's colours, Alexandria, the logos) is a stylesheet built by Vite and Tailwind from
`backend/resources/css/filament/admin/theme.css` into `backend/public/build`, which is not committed. The image builds it
in a separate stage and copies only the result, so Node is never in the final image and production never runs a dev
server:

    FROM node:24-slim AS panel-theme
    WORKDIR /app
    COPY backend/package.json backend/package-lock.json ./
    RUN npm ci --no-fund && npm audit --omit=dev --audit-level=high
    COPY backend/vite.config.js ./
    COPY backend/resources ./resources
    # Filament's own styles are part of the theme: the Composer packages must be there before this step.
    COPY --from=composer-stage /app/vendor/filament ./vendor/filament
    COPY backend/app/Filament ./app/Filament
    COPY backend/app/Livewire ./app/Livewire
    RUN npm run build

    # in the final stage
    COPY --from=panel-theme /app/public/build ./public/build

Without `public/build/manifest.json` every page of the panel fails. CI builds it the same way before the tests.

## Image library (GD) with AVIF

The media library writes every picture as AVIF, WebP and JPEG. A development machine may report AVIF as
available while refusing to write it, so the application probes the encoder once per process.

The production Docker image must ship a PHP build whose GD extension is compiled with `libavif`
(`--with-avif`) and can actually encode. If it cannot, pictures are served as WebP and JPEG only and the
panel's home shows a warning. Verify in the built image:

    php -r 'var_dump(imageavif(imagecreatetruecolor(1, 1)));'

It must print `bool(true)` (and write the image to stdout).

## ffmpeg and ffprobe

Short uploaded videos (decision 8.11) are measured with `ffprobe` and rewritten without their metadata
(GPS position, device, time) by `ffmpeg` (package `ffmpeg`, which provides both). Without them an upload
is refused with a clear message; a video is never stored with its metadata. Both programs are started
with `-protocol_whitelist file` and the input forced to MP4, so a crafted file cannot make them read
other files or reach the network. The image must contain both binaries on `PATH`.

## Meilisearch v1.54.3

Search (decision 10) runs on Meilisearch **v1.54.3**, pinned: `search:create-key` refuses any other version.
The engine listens on the internal Docker network only and is started with a master key. That master key
stays with the engine: the application never holds it.

1. With the master key, create the application's key once: `php artisan search:create-key` asks for the
   master key (hidden) and prints a key that can only index and search the indexes starting with
   `MEILISEARCH_PREFIX`. It cannot create or read API keys, dumps or snapshots, or touch other indexes.
2. Set `MEILISEARCH_HOST`, `MEILISEARCH_KEY` (that key) and `MEILISEARCH_PREFIX`. Production refuses to
   start without them, and `search:setup` refuses to run with a key that can manage API keys.
3. At every deploy: `php artisan search:setup` (creates the indexes, applies the settings and synonyms).
   On the first deploy, follow it with `php artisan search:reindex`.

The scheduler runs `search:sync-due` every minute (a safety net for the indexing jobs) and
`search:reindex` every night at 03:30 (repairs any drift). A queue worker must run: indexing happens in
queued jobs after each save, so a save never waits for the engine. When the engine is down, visitors
are answered from PostgreSQL (pg_trgm) and the jobs retry.

## Redis persistence (statistics)

Visit counters (decision 22) stay in Redis up to an hour before `stats:flush` writes them to PostgreSQL. Run Redis
with `appendonly yes` (and its data on a volume), so a restart loses at most a second of counts. A transfer never
lowers a stored figure, whatever Redis lost. Never run `FLUSHALL`, and never point `REDIS_DB` (queues and counters)
at the cache database: `cache:clear` empties the cache database only.

## The website: its address and content security policy

The website sends a content security policy on every answer (`frontend/next.config.ts`; `frontend/README.md`, "Content
security policy"). It is written when the site is built, so the build must see the production settings.

- **`SITE_URL`** is the address visitors use, exactly: `https://raqam.example` or `https://www.raqam.example`, whichever
  is the real one, and the other one redirects to it with a 301 in Cloudflare. The forms take a request only when its
  Origin is this origin character for character, so the wrong one refuses every form (403). The build and the server
  refuse to start with a path, a closing slash or plain http.
- **`MEDIA_ORIGINS`**: the origins the platform's pictures and uploaded videos are served from (the media subdomain,
  e.g. `https://media.example.org`), separated by spaces or commas, each an origin only (scheme, host and port). When it
  is empty the API's own origin is used, which is wrong as soon as the site reaches the API on an internal address: every
  picture would then be blocked. Set it whenever the media are not served from the API's origin.
- **`MEDIA_ORIGINS` in the back end's `.env` too**, with the same value: the panel's content security policy
  (`App\Http\PanelContentPolicy`) lets pictures and videos come only from the back end itself and from these origins,
  so with the media on their own subdomain or on R2 and the value missing, the panel shows no picture. Its blocked loads
  are `[csp]` lines in the back end's log, as on the website.
- **The website's server listens on `0.0.0.0` or `localhost`** (`next start -H`, or `HOSTNAME` for the standalone
  server), never on one IP address such as `127.0.0.1`: the not-found page is a rewrite to the server itself under the
  name `localhost`, and a server bound to another name passes that rewrite on as an outside request, which fails (every
  address with nothing at it answers 500 after a long wait instead of 404).
- **Cloudflare features that rewrite pages must stay off** for the website's zone, or the policy blocks what they add:
  Rocket Loader, Email Address Obfuscation, the automatic Web Analytics beacon (Real User Monitoring), and Zaraz.
- **Rate limits in Cloudflare (WAF rules)** on `/api/csp-report` (anyone may send a report, and each one writes a line
  to the log) and on `/api/chat`. The routes check sizes and types, but not how often an address calls them.
- **Turnstile, checked by hand on staging** once with the real site key: the tests stand in for Turnstile's script, so
  only a real browser on staging shows that the widget draws, passes, and leaves no "Refused to…" line in the console
  (contact form and newsletter). The panel's sign-in runs Cloudflare's real widget with its test keys in the browser
  tests; on staging, sign in once with the panel's real keys.
- **Watch the reports after each deploy**: lines starting with `[csp]` in the website's log name the directive, the
  blocked address and the page (no query, no visitor data). A new kind of line after a deploy is a page that needs a
  source added to the policy, or something the policy is right to block.

## The web server in front

The outside scan of the QA environment (docs/qa/security.md) found what only the server in front of the back end and
the website can do. All of it is built: the edge server (`deploy/edge/Caddyfile`) and the environment's web server
(`deploy/web/Caddyfile`), checked by `deploy/edge/test-edge.sh` in CI and on a rehearsal (docs/deployment.md, "The
edge server"). Check it once more on staging, the way `backend/scripts/qa-outside.php` checks the QA environment.

- **PHP with its production ini** (`php.ini-production`, which turns `display_errors` off) and `expose_php = Off`, which
  that file leaves on (`deploy/php/raqam.ini`). The back end takes
  `X-Powered-By` off its own answers anyway (SecurityHeaders), but not off a PHP file the server would run by itself.
- **No `Server`** at all (`header -Server` on every outside host, its error answers included), and no `Via` or
  `X-Powered-By` naming the software.
- **Only GET, HEAD, POST and OPTIONS reach the website and the back end**; any other method answers 405 at the edge
  server, with `Allow` (CONNECT: 421 or 405, never passed on).
  The website's server cannot refuse them itself: Node refuses TRACE and TRACK before any of the site's code runs (a
  500 and a stack in the log), and a page answers any other method (PROPFIND) as if it were a GET.
- **The files the server sends itself carry the same headers as PHP's answers**: the back end's `public/` (the panel's
  `/css`, `/js`, `/fonts`, and `/storage/media/…` while media stay on the local disk) gets `X-Content-Type-Options:
  nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin` and `Content-Security-Policy:
  frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'` from the environment's web server.
  An SVG or a PDF there is sandboxed: `Content-Security-Policy: sandbox; default-src 'none'; img-src data:; style-src
  'unsafe-inline'; frame-ancestors 'none'`. PHP never sees these requests, so nothing in the application can add them.
  They also carry `Strict-Transport-Security: max-age=31536000; includeSubDomains`, as PHP's answers do.
- **How long a file is kept** (browsers and Cloudflare): `Cache-Control: public, max-age=31536000, immutable` on what
  never changes under its name: the panel's built files (`/build/assets/…`, a hash of the content in each name) and the
  media on the local disk (random names never reused: an original and its resized copies `_sm`, `_md`, `_lg`, `_xl`).
  The square and share crops (`_thumb`, `_og`) are cut again under the same name when an editor moves the focal point:
  `public, max-age=3600`. Filament's own files (`/css`, `/js`, `/fonts`) keep their names across versions: no long
  cache.
- **Hidden names are never served**: any part of a path starting with a dot answers 404 from the web server itself,
  before PHP (`.htaccess`, a stray `.env`, `.git`, `.user.ini`), except `/.well-known/`. Laravel's `public/.htaccess`
  (Apache rules Caddy never reads) is left out of the image. Checked by `deploy/web/test-web.sh` in CI.
- **The media on R2** (`MEDIA_DISK=r2`, production) are served by Cloudflare from their own subdomain (`R2_PUBLIC_URL`),
  never by these servers. The same rules are set there in Cloudflare, as a Response Header Transform Rule on that
  hostname: `X-Content-Type-Options: nosniff` on everything, and the sandbox policy above on paths ending in `.svg`,
  `.svgz` or `.pdf`. The cache lifetimes are the same as the web server's (above), in the same rule: `Cache-Control:
  public, max-age=31536000, immutable` on every file, except `public, max-age=3600` on names ending in `_thumb.<ext>` or
  `_og.<ext>` (the crops a new focal point cuts again under the same name).
- **HSTS on the back end**: PHP sends it on https requests (it sees https through the trusted proxies), and Cloudflare
  sends it on every answer (below, "Cloudflare's settings").

## The edge server

How it works is in docs/deployment.md, "The edge server". What it needs from Cloudflare and from the server:

### HTTPS: the Cloudflare origin certificate (decision)

The edge shows a **Cloudflare Origin CA certificate** for the zone and `*.zone`, made once in Cloudflare's dashboard
with the longest validity offered, and Cloudflare's SSL mode is **Full (strict)**. Not ACME (Let's Encrypt), because:

- Cloudflare checks it, and no browser trusts it: whoever finds the server's address cannot use it as a working https
  site, while a publicly trusted certificate would make it one.
- Nothing to renew every 60 to 90 days, so no renewal that can fail quietly on a server nobody watches. An ACME
  challenge would need port 80 open to the internet, or through Cloudflare, or the DNS one: a Cloudflare API token
  that can edit the zone's records kept on the server, and a Caddy built with a plugin.
- The cost: Cloudflare sends no warning before it expires, so its expiry date goes into the calendar; and the origin
  works behind Cloudflare only, which is the design (24.1, 24.2).

The certificate a visitor sees is Cloudflare's edge certificate, and SSL Labs' grade (A+, 24.16) is measured there.

**Authenticated Origin Pulls, zone-level, with the zone's own certificate.** Cloudflare's shared origin-pull
certificate is shown for every Cloudflare customer's zone, so it only proves "some Cloudflare zone": anyone could point
a zone of their own at the server's address and pass. A certificate of the zone's own proves it is this zone. Made once,
on a workstation, never on the server:

```sh
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Raqam origin pull CA" \
  -keyout origin-pull-ca.key -out origin-pull-ca.pem
openssl req -newkey rsa:2048 -nodes -subj "/CN=Raqam origin pull" -keyout origin-pull.key -out origin-pull.csr
printf 'extendedKeyUsage=clientAuth\n' > origin-pull.ext
openssl x509 -req -in origin-pull.csr -CA origin-pull-ca.pem -CAkey origin-pull-ca.key -CAcreateserial -days 3650 \
  -extfile origin-pull.ext -out origin-pull.pem
```

`origin-pull.pem` and `origin-pull.key` go to Cloudflare (SSL/TLS → Origin Server → Authenticated Origin Pulls →
Zone-level → Upload certificate), then zone-level pulls are switched on. `origin-pull-ca.pem` goes to the server. The
two keys go into the password manager, and every local copy is deleted. Switch the pulls on **before** the edge starts:
the edge refuses every connection without that certificate.

### The files

```sh
sudo install -d -m 700 -o 10443 -g 10443 /srv/raqam/edge/tls
# origin.pem, origin.key: the Origin CA certificate and its key, as Cloudflare shows them once
# origin-pull-ca.pem: from above
sudo chown 10443:10443 /srv/raqam/edge/tls/*
sudo chmod 600 /srv/raqam/edge/tls/*
```

uid 10443 is the edge's user inside its container, and nothing else's on the server. `edge.env` (from
`deploy/env-files/edge.env.example`) belongs to the deploy user, mode 600: compose reads it.

### Cloudflare's settings

- **DNS:** the four hosts are proxied (orange cloud) **A** records to the server's IPv4 address. No AAAA record: the
  edge is published on IPv4 only, and an IPv6 connection would reach it through Docker's proxy from Docker's own
  address, which the edge refuses (403).
- **SSL/TLS:** mode Full (strict); Always Use HTTPS on; minimum TLS version 1.2; TLS 1.3 on; HSTS on (max-age 12
  months, include subdomains; no preload until it is decided, it cannot be undone quickly).
- **Origin Server:** the Origin CA certificate (above) and zone-level Authenticated Origin Pulls (above).
- The redirect of the other site host to `SITE_URL`, the rate limits and the features that must stay off are in "The
  website: its address and content security policy" above; the media's headers in "The web server in front".
- **Bots and crawlers:** below, "Cloudflare and the crawlers".
- **The site's pages in Cloudflare's cache:** below, "Cloudflare's cache of the site's pages" (off until checked on
  staging).

### Cloudflare and the crawlers

Who may crawl the site is the platform's decision: search engines always, answer engines unless the panel turns them
off (`seo.answer_bots`), crawlers that train language models only when the panel turns them on (`seo.training_bots`;
the client's decision). `App\Seo\RobotsPolicy` holds it, the website writes it into `robots.txt`
(docs/seo/site-and-seo.md, "Answer engines"). Cloudflare's bot features must never decide it a second time: a crawler
that robots.txt lets in reaches the pages, and the robots.txt a crawler reads is the site's, unchanged. These settings
are the zone's, so staging shows what production will do.

- **Bot Fight Mode: off.** It challenges whatever looks automated, and no rule can make an exception to it (a WAF Skip
  does not apply to it).
- **Super Bot Fight Mode** (paid plans), if it is on: **Verified bots: Allow** (Googlebot, Bingbot, and the answer
  engines' crawlers that Cloudflare verifies). Cloudflare does not verify every crawler that robots.txt lets in, and
  the unverified ones fall under "Definitely automated" or "Likely automated": those two must not block or challenge
  the website's host (Allow, or a WAF Skip rule for that host). A Skip by user agent alone is not enough: any scraper
  can copy a crawler's name.
- **Block AI bots: off** ("Do not block"), and **AI Crawl Control** set crawler by crawler to the panel's policy, not to
  Cloudflare's defaults: the answer engines' crawlers (`App\Seo\CrawlerAgents::ANSWER`) Allow while `seo.answer_bots` is
  on, Block while it is off; the training crawlers (`CrawlerAgents::TRAINING`) Allow while `seo.training_bots` is on,
  Block while it is off. Cloudflare does not read the panel: a change of either setting is a change here too, by hand.
- **Managed robots.txt: off**, and any option that copies Cloudflare's crawler choices into robots.txt. With it,
  Cloudflare puts its own block (its content signals and `Disallow: /` for the crawlers it blocks) before the site's
  robots.txt, so crawlers would read rules the platform never wrote.
- **Crawler Hints: may stay on.** It tells IndexNow about pages Cloudflare's cache finds changed; the back end tells
  IndexNow itself when an item is published or changed (`App\Seo\IndexNow`), and the two do not conflict.
- **WAF custom rules and rate-limiting rules** on the website's host leave verified bots out: each one that blocks,
  challenges or counts requests reads `(<its condition>) and not cf.client.bot` (Cloudflare's verified-bot flag, on
  every plan). The rule on the panel's path (24.9) takes no exception: no crawler signs in.

**The check, on staging and again on production on launch day.** Run it on the server: its requests reach the site
through Cloudflare like a visitor's, and the site's own copy (below) is at hand.

```sh
host=<the site's host>
auth=            # staging: auth=<staging user> (curl asks for the password; robots.txt needs none)
check() {  # check <name> <user agent>
  curl -s -o /dev/null -w "$1 robots.txt %{http_code}\n" -A "$2" "https://$host/robots.txt"
  curl -s -o /dev/null -w "$1 page %{http_code}\n" -A "$2" ${auth:+-u "$auth"} "https://$host/"
  curl -s -A "$2" "https://$host/robots.txt" > "robots-$1.txt"
}
check google 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)'
check answer '<one name from App\Seo\CrawlerAgents::ANSWER>'
```

- Every line says **200**, and `robots-google.txt` and `robots-answer.txt` are **the site's own robots.txt,
  unchanged**. On staging that is the edge's two lines (`User-agent: *`, `Disallow: /`; `deploy/edge/Caddyfile`,
  `(staging)`), with nothing before them. On production, compare them with the copy the serving site colour gives on
  the server itself (`site-b` instead when that colour serves: `deploy/compose.sh production ps`):

  ```sh
  deploy/compose.sh production exec site-a node -e \
    "fetch('http://127.0.0.1:3000/robots.txt').then(r => r.text()).then(t => process.stdout.write(t))" > robots-site.txt
  diff robots-site.txt robots-google.txt && diff robots-site.txt robots-answer.txt
  ```

  Cloudflare keeps robots.txt for up to an hour (`max-age=3600`): after a change of the panel's crawler settings, purge
  `/robots.txt` in Cloudflare before comparing.
- A Googlebot user agent from an ordinary machine is not a verified bot: it shows what the rules that read the user
  agent do (AI Crawl Control, custom rules), not what the real Googlebot meets. The real crawlers are checked with the
  services' own tools (production only: staging has a password and noindex): Google Search Console, URL Inspection →
  Test live URL, on the home page and an article (fetched, and allowed by robots.txt); Bing Webmaster Tools, URL
  Inspection → Live URL, the same.
- In Cloudflare: **AI Crawl Control → Robots.txt** shows status 200 for each host; **AI Crawl Control → Crawlers** shows
  the actions above; **Security → Events** (or Analytics), filtered on verified bots and on the answer engines' user
  agents, shows no block and no challenge on the website's host.

### Cloudflare's cache of the site's pages (off until checked on staging)

Without a rule, Cloudflare keeps none of the site's pages: every visit reaches the server. At 30 visitors a second
the rehearsal's server answered everything, at 50 it did not (QA-11, finding 14). The site already says how long a
page may be kept by a shared cache: `Cache-Control: s-maxage=90` on the home page and the 404 page, `s-maxage=60` on
an article and `/news` from the visit that first renders them, and on the other lists and pages (some answer
`no-store` on that first visit only). `no-store` stays on what is rendered for every visit: the section pages
(`/podcast`, `/video`, … read their query), one video or playlist, the search, and everything under `/api/`. A Cache
Rule makes Cloudflare honour it; the back end then purges each changed page from Cloudflare's cache as soon as the site
has refreshed it.

**The rule** (the zone → Caching → Cache Rules → Create rule), one per environment:

- **Name:** `Site pages: the site's s-maxage`.
- **When incoming requests match** (custom filter expression), production:
  `(http.host eq "<production site host>" and not starts_with(http.request.uri.path, "/api/") and not http.request.uri.query contains "_rsc=")`
- **Cache eligibility:** Eligible for cache. **Edge TTL:** "Use cache-control header if present, bypass cache if not".
  **Browser TTL:** "Respect origin TTL". **Cache key:** unchanged (the query string stays in it: `?page=2` is another
  page). Nothing else.
- Why the two exclusions: `/api/` holds the site's forms, statistics and webhook; `?_rsc=` is the data the site's
  pages fetch when a visitor moves between them, kept under addresses whose `_rsc` value Next computes, which a purge
  by address cannot name. Only whole pages are kept, and every one of them can be purged.
- With `s-maxage`, Cloudflare never serves a stale copy: once it expires, the next visitor waits for the site
  (Cloudflare, "Revalidation"). The site's own `stale-while-revalidate` is for the site's cache, not Cloudflare's.

**Staging has a password** (basic auth at the edge), and a shared cache may keep an answer to a request that carried
a password when that answer has `s-maxage`, then give it to anyone. Staging's rule therefore takes only requests that
also carry a check header with a long random value (from the password manager, staging's own):
`(http.host eq "<staging site host>" and any(http.request.headers["x-raqam-cache-check"][*] eq "<value>") and not starts_with(http.request.uri.path, "/api/") and not http.request.uri.query contains "_rsc=")`.
A visitor without the header is never served from Cloudflare's cache and meets the password; a copy kept for a
checked request is served only to requests with the header.

**The purge.** The back end purges by URL, after each webhook the site has accepted (`App\Seo\EdgeCache`, the job
`PurgeEdgeCache`): the addresses the webhook names (a post: its address, the home page and its old addresses that now
redirect to it; a page, a service, the currencies: their own). At most 100 addresses a request, Cloudflare's limit
below Enterprise (Free: 800 addresses a second). A busy or unreachable Cloudflare is tried again; a refused token
raises an alert in the panel's bell. Not purged by address, so kept up to their `s-maxage` (60 to 90 s) after a change:
what is on every page (menus, ads, the site's settings), lists that show a changed post (a category, a tag, an
author), and the dashboard's "refresh the site". Settings, in each environment's `backend.env` (both, or nothing is
purged):

- `CLOUDFLARE_ZONE_ID`: the zone's id (the zone → Overview → API → Zone ID).
- `CLOUDFLARE_PURGE_TOKEN`: an API token (My Profile → API Tokens → Create Custom Token) with one permission, Zone →
  Cache Purge → Purge, on that zone only. One token per environment.

**Switching it on, staging first:**

1. Staging: set the two values in `backend.env` and `deploy/release.sh staging <tag>`; make staging's rule.
2. Twice: `curl -s -o /dev/null -D - -u '<user>:<password>' -H 'X-Raqam-Cache-Check: <value>' https://<staging site host>/`.
   The second answer carries `cf-cache-status: HIT` and an `age`. Without the header: no `HIT`; without the password:
   401.
3. Edit a published article in staging's panel and save. The same request on its address answers `cf-cache-status:
   MISS` within seconds, with the change; the panel's bell has no alert from the purge.
4. `curl -s -o /dev/null -D - -u … -H 'X-Raqam-Cache-Check: <value>' -H 'RSC: 1' 'https://<staging site host>/?_rsc=x'`,
   twice: never `HIT`.
5. Production: the two values in its `backend.env`, a release, production's rule; steps 2 to 4 without the password
   and the check header.

Taking it off: disable the rule (the purge alone does nothing harmful; empty the two values to stop it).

### The firewall

Only Cloudflare's addresses may open port 443, and nothing else is open but SSH (24.2, 24.3). **Docker publishes 443
with its own iptables rules, which ufw does not filter**: a ufw rule for 443 changes nothing. Use the hosting
provider's firewall (outside the server), or rules in Docker's `DOCKER-USER` chain. Check from a machine outside
Cloudflare: `curl -kv --max-time 10 https://<server address>/` must time out. Without the firewall the edge still
refuses (its handshake and its address check), but the firewall keeps the TLS handshake itself away from the world.


## Watching the platform: `/up` and `/livez`

Two addresses, for two different watchers (`App\Http\Controllers\HealthController`):

| | `/up` | `/livez` |
|---|---|---|
| For | the monitor outside the server (Uptime Kuma, decision 26) | the container's own health check (Docker) |
| Looks at | the database, Redis, the scheduler, the queue | nothing: PHP answers |
| Answers | 200, or 503 with which part fails | 200 `ok`, also during `php artisan down` |
| Who may ask | only with the token | anyone (it says nothing) |

### `/up`: the monitor outside, with its token

- **The token:** `HEALTH_TOKEN` in `.env`, at least 32 random characters (`openssl rand -hex 32`). Production refuses to
  start without it, or with a shorter one.
- **The monitor sends it** in the `X-Health-Token` header (Uptime Kuma: "Headers", as JSON). Never in the address:
  addresses end up in logs. The value is compared in constant time (`hash_equals`).
- **Without the header, or with a wrong value,** `/up` is the 404 of any page that does not exist. Nothing is looked
  at and no alert is raised, so `/up` cannot be used from outside to send the admins mail or to learn what is down.
  An empty `HEALTH_TOKEN` (outside production) means `/up` answers nobody.
- **The answer** is 200 when every part works and 503 when one does not, with which one:
  `{"status":"failing","checks":{"database":true,"redis":true,"scheduler":false,"queue":true}}`
  (`App\Panel\SystemWatch`, docs/qa/resilience.md). Nothing else is in it: no error, no address, no number.
- **The monitor asks every minute** and alerts on anything but 200. It is the one watcher that still sees a server
  where the scheduler and the queue worker have both stopped, or where PHP itself does not answer. `/up` also raises
  the admins' alert for what it finds.

### `/livez`: the container's health check

- **What it is:** PHP answers. No database, no Redis, no scheduler, no worker, no session; it answers during
  maintenance (`php artisan down`) too.
- **Why it is apart from `/up`:** a container that fails its health check is marked unhealthy, and whatever reads
  that (a restarter, a proxy, a deploy that waits for it) restarts it or stops sending it visitors. With `/up` there, a stopped queue worker or a Redis that does not answer would restart the web server, which is not
  what is broken, and would cut every visitor off for nothing. Those are for the monitor and the admins, not for a
  restart.
- **Only the PHP-FPM container** (`app`) has it. The queue worker and the scheduler serve no HTTP: they are kept running by
  their restart policy, and `/up` sees them.

PHP-FPM speaks FastCGI, not HTTP, so its container asks `/livez` over FastCGI (`deploy/php/livez.sh`, with `cgi-fcgi`):
healthy only for a 200 whose body is `ok`.

```yaml
# deploy/compose.yaml, the app service (PHP-FPM) only
healthcheck:
  test: ["CMD", "livez.sh"]
  interval: 30s
  timeout: 5s
  retries: 3
  start_period: 30s
```

### What must run beside the web server

- **The scheduler** runs `php artisan schedule:run` every minute; its `system:watch` task beats, and looks at the
  queue. `/up` counts the scheduler as stopped five minutes after the last beat.
- **At least one queue worker** (`php artisan queue:work`, kept running by the container's restart policy). A job still
  waiting after 10 minutes counts as a stopped queue.
- **Timeouts** (`.env`, defaults in the code): `REDIS_TIMEOUT` 1 s and `REDIS_READ_TIMEOUT` 2 s, `MAIL_TIMEOUT` 10 s.
  Without them a Redis or a mail server that does not answer holds each request for PHP's 60 s. The website gives up
  on the API after 5 s.

## Building the images

`deploy/build.sh` builds on the server (docs/deployment.md, "Building on the server") and prints, for each build, its
time and the builder's peak memory. Measured in the rehearsal: 8 processors, nothing else busy, the rootless builder
at its production limits (3 GB, no swap, a processor share of 128).

| Build | Time | Peak memory |
|---|---|---|
| Back end, empty cache (first build: base images downloaded, every package installed) | 430 s | 2.2 GB |
| Back end, a change in the code (cache warm) | 63 s | 0.75 GB |
| Back end, nothing of it changed | 17 s | 0.15 GB |
| Back end, a commit already built for the other environment | 0 s (not built again) | none |
| Site, empty cache | 124 s | 2.0 GB |
| Site, a new back end in service, the site's code the same | 51 s | 1.4 GB |
| Site, nothing changed | 6 s | none to speak of |

Rootless BuildKit (docs/deployment.md, "The builder") measured close to the privileged one it replaced: back end 427
to 475 s and 1.9 to 2.2 GB from an empty cache, site 113 to 148 s and 1.9 to 2.5 GB.

Putting a back end in service (`deploy/release.sh`: migrations, grants, restart) took 26 s, and a site switch 8 s.

- **The peak decides the limit.** 3 GB leaves about 500 MB above the highest peak measured. A build that reaches the
  limit fails (the builder has no swap); nothing else is touched. Raise `RAQAM_BUILD_MEMORY` only together with the
  sums in docs/deployment.md, "Memory".
- **On the server, take the figures again**: fewer processors make the time longer, and Next.js uses less memory with
  fewer workers. The first build of each kind on the server is the empty-cache one.
- **The cache** stays on the builder's volume between builds: one for the back end (both environments' builds share
  it), one per environment for the site. `docker volume rm raqam-backend-builder-buildkitd` (or a site's) empties it.

## Swap

The server must have swap: **4 GB** on the 8 GB server (2 GB at the least), with `vm.swappiness=10`, so the kernel
uses it only under pressure. The containers' limits add up to more than the memory in one situation (a staging site
build, docs/deployment.md, "Memory"), and without swap a peak there goes straight to the kernel's OOM killer. With
it, the server slows down for a moment instead. Check it with `swapon --show` and `cat /proc/sys/vm/swappiness`.

## The database roles

The platform signs in to PostgreSQL with a role that can only read and write rows. A second role owns the schema and
is used by the deploy alone. A bug or a stolen password in the application can then change data, but it cannot drop
or alter a table, switch a trigger off, or change the audit log.

| Role | Signs in from | Can |
|---|---|---|
| `raqam_owner` | the deploy only (`php artisan raqam:install`, which migrates) | everything on the schema it owns |
| `raqam_app` | the web server, the queue worker, the scheduler (`DB_USERNAME` in `.env`) | rows only (below) |

`raqam_app`:
- **Rows only.** It can SELECT, INSERT, UPDATE and DELETE on the tables. It has no TRUNCATE, REFERENCES or TRIGGER, no
  CREATE on the schema or the database, and owns nothing. So it cannot DROP or ALTER anything, cannot switch a trigger
  off, and cannot replace a function.
- **No right on any sequence.** Every id is an identity column, and an identity column needs none.
- **Written once:**
  - the audit log and its changes: rows are added, never updated. They are deleted only by `audit:prune`, and the
    database itself refuses any row younger than two years;
  - an invoice and its lines: no update or delete, except attaching the PDF once (the `pdf_media_id` column);
  - a booking's status history: added, never changed.
- **Read only:** the views and the materialized view. Laravel's `migrations` list belongs to the deploy.

Make the roles once, as a superuser:

```sql
CREATE ROLE raqam_owner LOGIN PASSWORD '<from the password manager>';
CREATE ROLE raqam_app   LOGIN PASSWORD '<another one>';
CREATE DATABASE raqam OWNER raqam_owner TEMPLATE template0 ENCODING 'UTF8';
```

Then, after every deploy's migrations, as `raqam_owner` (it is idempotent, and covers the tables a new migration made):

```sh
psql -v ON_ERROR_STOP=1 -v owner=raqam_owner -v app=raqam_app -v db=raqam -d raqam -f database/roles/production-roles.sql
```

`database/roles/check-roles.sh` tests all of this on a database of its own (CI's Database workflow runs it):
- it builds the schema as the owner and applies the grants;
- it then tries, as the application, everything the application must not do (DROP, ALTER, TRUNCATE, CREATE, DISABLE
  TRIGGER, GRANT, changing the audit log or an invoice) and everything it must do (a booking through its history,
  payment, refund, numbered invoice and PDF, the audit prune, the synonym lock, the view totals).

It was also run against a copy of the QA data, with the API and every scheduled command signed in as `raqam_app`:
- all 52 API endpoints answered;
- every command ran, `stats:flush` included, apart from the two outside fetches pointed at a closed port.

**The view totals.** In PostgreSQL 16 only a materialized view's owner can refresh it. So the schema has
`refresh_post_view_totals()`:
- it is owned by `raqam_owner` and runs as it (`SECURITY DEFINER`, with `search_path = pg_catalog, public`);
- it does only `REFRESH MATERIALIZED VIEW CONCURRENTLY public.post_view_totals`;
- PUBLIC may not run it, and `production-roles.sql` lets `raqam_app` run it.

`stats:flush` calls the function. `raqam_app` still cannot refresh the view itself, drop it, or replace the
function, and the check tests all three.

## PostgreSQL with ICU, and Arabic names in order

The names and titles that lists are ordered by carry ICU's Arabic collation on the column itself (`COLLATE
"ar-x-icu"`): authors, guests, organizations, users, cities, tags, services, pages, categories, playlists and ad
places. So «إبراهيم» comes before «أحمد», whatever locale the database was made with. Slugs, codes and e-mails
keep the database's own order.

- **ICU is required.** The PostgreSQL server must be built with ICU. The official `postgres:16` image is.
  `SELECT collname FROM pg_collation WHERE collname = 'ar-x-icu'` must return a row, or the migrations fail.
- **After an upgrade of the system's ICU library** (a new image or OS release), the order may change slightly:
  1. PostgreSQL warns that the collation's version does not match.
  2. Rebuild the indexes on those columns, then record the new version:
     ```sql
     REINDEX TABLE authors; REINDEX TABLE guests; REINDEX TABLE organizations; REINDEX TABLE users;
     REINDEX TABLE cities; REINDEX TABLE tags; REINDEX TABLE services; REINDEX TABLE pages;
     REINDEX TABLE categories; REINDEX TABLE playlists; REINDEX TABLE ad_placements;
     ALTER COLLATION "ar-x-icu" REFRESH VERSION;
     ```
  3. `SELECT collname FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid)` shows any collation
     still out of step.

## Backups and restoring

Decision 24.18:
- every day, an encrypted copy of the database and the media goes to Cloudflare R2;
- kept: the last 7 days, 4 weeks and 6 months;
- a restore is tried every month.

Built in `deploy/backup/` and its image `raqam-backup:<commit>`, built with the back end's (`deploy/build.sh <environment>
backend`). It holds PostgreSQL 16's client programs, age and rclone, and runs as the environment's `backup` service
(`deploy/compose.yaml`): on the data network, signed in as the schema's owner, the media folders read only, and its own
network out to R2. Checked by `deploy/backup/test-backup.sh` (CI: `.github/workflows/backup.yml`).

### Each environment's keys and bucket

Nothing is shared between production and staging: each environment has its own bucket, tokens and key, in
`<RAQAM_ENV_DIR>/backup.env` (`deploy/env-files/backup.env.example`).

- **The encryption key: age, a key pair.** The server holds only the public key (`RAQAM_BACKUP_AGE_RECIPIENT`): it can
  write a backup and never read one, so neither a stolen server nor a leaked bucket token opens a copy. Make the pair
  on a workstation (`age-keygen -o raqam-<environment>-backup.key`), put the public key (`age1…`) in `backup.env`, and
  the private key file in the password manager only. Losing the private key loses every backup made with it.
- **The bucket:** a private R2 bucket for the environment's backups alone, and a token for it alone ("Object Read &
  Write", limited to it). In R2, add a **bucket lock rule** on the prefix `<environment>/db/` with a retention of 8
  days: no one, the server included, can then delete or replace a copy of the last week (the pruning never removes
  anything younger than 8 days).
- **The media buckets** (`MEDIA_DISK=r2`) are read with a token of their own, "Object Read only", limited to them.
- **The monitor:** an Uptime Kuma "Push" monitor with a heartbeat a little over a day; its address is
  `RAQAM_BACKUP_HEARTBEAT_URL`. A night without a good backup raises its alert.

### Each backup

Every night, from cron, as the deploy user:

```
30 0 * * *  cd /srv/raqam/checkout && flock -n /tmp/raqam-backup-production.lock deploy/backup.sh production 2>&1 | logger -t raqam-backup
```

(00:30 UTC: before the nightly search reindex. Staging the same, at another minute, when it holds anything worth
keeping.) `deploy/backup.sh` runs `raqam-backup`:

1. **The database.** One session exports a snapshot and stays open. `pg_dump -Fc` reads that snapshot, and so does
   every query of its facts (`backend/scripts/check-restore.sh --facts`: the schema's checksum, every table's row count
   and checksum, every sequence). So the facts describe exactly what was dumped, while the scheduler goes on writing.
   A sequence moves on outside any snapshot, so the facts take the sequences from the dump itself. The dump is
   encrypted as it is written and is never on disk in clear; the facts are encrypted too; the encrypted dump's
   SHA-256 is written beside it. All three go to `<environment>/db/<YYYY-MM-DDTHHMMSSZ>/`.
2. **The media.** Every file of each media disk the environment has (the local folders, the R2 buckets), originals
   and their sizes, each encrypted on its own under `<environment>/media/current/<disk>-<visibility>/`. A file
   already there with the same size and time is not sent again. A file replaced, or gone from its disk, is moved to
   `media/removed/<day>/` first, never deleted at once. `media/manifest.tsv` lists each file's disk, path, size, time
   and SHA-256; it holds no content, so the server can read it the next night.
3. **The pruning.** Kept: the newest copy of the database of each of the last 7 days, 4 ISO weeks and 6 months that
   have one, and every copy younger than 8 days. A media file moved aside is kept 6 months, then removed.
   `deploy/backup.sh production prune --dry-run` shows what it would remove.

Not in the backup, on purpose:
- **Redis.** Caches and sessions. The visit counters wait there at most an hour; `appendonly yes` keeps them over a
  restart.
- **Meilisearch.** Its indexes are made again from the database.
- **The `.env` files.** Kept in the password manager, never with the backups.

Measured in the test (`deploy/backup/test-backup.sh`, the schema and a few rows): the backup took 7 s, the drill's restore
6 s. On the QA environment (44 MB, 2000 posts) the dump took 0.7 s (1.9 MB) and a restore 7.2 s.

### The monthly drill

```sh
deploy/drill.sh production            # asks for the private key (hidden)
deploy/drill.sh production 2026-11-30T003000Z   # a given copy
```

It makes a scratch database (`<database>_drill`, owned by the schema's owner) in the environment's PostgreSQL and runs
`raqam-drill` in the backup service:

1. fetches the newest copy (or the one named) and checks the encrypted dump against its SHA-256;
2. opens it with the private key, kept in memory only (`/dev/shm`);
3. restores it into the scratch database (`pg_restore --exit-on-error --no-owner`);
4. compares it with its facts: the same schema, the same rows of every table (count and checksum), the same sequences;
5. tries the schema's rules on it (`backend/scripts/restore-probes.sql`, rolled back) and the Arabic normaliser on
   every shared case (`database/tests/normalizer_cases.json`);
6. checks the media:
   - every file of the manifest has a copy in the bucket;
   - every picture and size the restored database names has a copy (current, or moved aside since);
   - a sample of the originals (20), opened, has the SHA-256 the database recorded at upload.

It prints the time and the size, and the scratch database is dropped at the end, whatever happened. A drill never
renames anything. Write down its last line each month.

### Restoring

Into a **new** database, never over the one in use, so a bad copy changes nothing:

1. **Stop the writers.** `php artisan down` on the API, then stop the scheduler and the queue worker
   (`deploy/compose.sh <environment> stop scheduler worker`). The website goes on serving the pages in its cache.
2. **Restore and check it.** `deploy/drill.sh <environment> [stamp] --keep`: the drill above, but the checked database
   `<database>_drill` is kept. Any failed check stops here.
3. **Switch.** With nothing connected, as PostgreSQL's superuser:
   ```sql
   ALTER DATABASE raqam RENAME TO raqam_before_<date>;
   ALTER DATABASE raqam_drill RENAME TO raqam;
   ```
   Then apply the grants as the owner (`database/roles/production-roles.sql`, docs above): the restore makes every
   object the owner's and gives the application nothing yet.
4. **The media.** For each disk, `raqam-restore-media <disk>-<visibility> /restore [<day of the copy>]` in the backup
   service, with the private key on standard input and a folder mounted at `/restore`:
   ```sh
   deploy/compose.sh production run --rm -T -v /srv/raqam/restore:/restore backup \
     raqam-restore-media local-public /restore 2026-11-30 < key
   ```
   Every file is checked against the manifest's SHA-256. With the copy's day, the files replaced or removed after it
   come back as they were then. Copy the folder into the storage volume (local disk) or upload it to the bucket (R2).
5. **Bring the rest in line with the restored data.**
   - `php artisan raqam:install` (safe to repeat).
   - `php artisan search:reindex`.
   - `php artisan cache:clear`: the cache database only, so the boards cached before the restore are not served.
6. **Start again.** Start the queue worker and the scheduler, then `php artisan up`.
   - Press «تحديث الموقع الآن» on the panel's home, so the website draws its pages from the restored data.
   - `/up` must answer 200 (with the monitor's token).
7. **Keep the old database.** Keep `raqam_before_<date>` until the restored site has been checked, then drop it.

## Error reports (Sentry)

The back end and the site's Node server send their unhandled errors to Sentry. There is no browser SDK; the build fails if
the browser bundle mentions Sentry.

- **Off without `SENTRY_DSN`.** Set it in the back end's and the site's environment, the project's DSN from Sentry's
  **EU region** (`https://…@o….ingest.de.sentry.io/…`). Any other DSN is ignored, and the back end refuses to start
  with one in production. `SENTRY_ENVIRONMENT` (production / staging) and `SENTRY_RELEASE` (the deployed commit) are
  optional.
- **Errors only.** There is no tracing, profiling, logs or metrics. Breadcrumbs only name the job or command that ran.
- **Cleaned before sending.** The back end uses `App\Support\ErrorReports`, the site `src/lib/server/error-reports.ts`.
  A report holds no user, cookies, headers, body, query string or frame variables. The panel's address becomes
  `[panel]`. Every secret in the configuration or environment, and key-like query parameters, become `[hidden]`.
  E-mail and IP addresses become `[email]` / `[ip]`.
- In Sentry's project settings, also keep **"Prevent storing of IP addresses"** and the default data scrubbers on.

