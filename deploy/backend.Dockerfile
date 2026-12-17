# The back end, built from the repository's root (docs/deployment.md):
#
#   docker build -f deploy/backend.Dockerfile --target app .   PHP-FPM: the API, the panel, the queue worker, the scheduler
#   docker build -f deploy/backend.Dockerfile --target web .   the environment's own web server in front of PHP-FPM
#
# Nothing secret goes into either image: settings come from the environment's files on the server when a container
# starts (deploy/compose.yaml), and the caches that hold them (config, routes) are written then, inside the container.

ARG PHP_IMAGE=php:8.4-fpm-trixie
ARG CADDY_IMAGE=caddy:2.11-alpine

# PHP with what the platform needs: PostgreSQL, Redis, GD with AVIF and WebP (docs/deployment-requirements.md, "Image
# library"), intl, zip (spreadsheets), bcmath, exif, pcntl (the queue worker's timeouts), OPcache; ffmpeg and ffprobe
# for short videos; cgi-fcgi for the health check (FPM speaks FastCGI, not HTTP).
FROM ${PHP_IMAGE} AS php-base
COPY --from=mlocati/php-extension-installer:2.9 /usr/bin/install-php-extensions /usr/local/bin/
RUN install-php-extensions pdo_pgsql redis gd intl zip bcmath exif pcntl opcache \
    && apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg libfcgi-bin \
    && rm -rf /var/lib/apt/lists/* \
    && php -r 'exit(function_exists("imageavif") && function_exists("imagewebp") ? 0 : 1);'
# The distribution's security fixes, also those published after the base image: OS_UPDATES is the build's day
# (deploy/build.sh), so the first build of a day installs them again instead of reusing an older layer.
ARG OS_UPDATES
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*

# The Composer packages, without the development ones. Scripts run in the last stage, once the whole application is there.
# The audit refuses the build on a High or a Critical advisory (or one without a severity), as CI does
# (.github/scripts/audit.sh); Low and Medium ones are printed in the build's log.
FROM php-base AS composer-stage
COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer
WORKDIR /app
COPY backend/composer.json backend/composer.lock ./
RUN composer install --no-dev --no-interaction --no-progress --prefer-dist --no-scripts --no-autoloader \
    && composer audit --no-dev --no-interaction --abandoned=report --ignore-severity=low --ignore-severity=medium
COPY backend/ ./
RUN composer dump-autoload --no-dev --optimize --no-scripts

# The panel's theme (docs/deployment-requirements.md, "The panel's theme"): only the result is copied, so Node is never
# in the final image.
FROM node:24-slim AS panel-theme
WORKDIR /app
COPY backend/package.json backend/package-lock.json ./
# High and Critical refuse the build, as in CI (.github/scripts/audit.sh).
RUN npm ci --no-fund && npm audit --omit=dev --audit-level=high
COPY backend/vite.config.js ./
COPY backend/resources ./resources
# Filament's own styles are part of the theme: the Composer packages must be there before this step.
COPY --from=composer-stage /app/vendor/filament ./vendor/filament
COPY backend/app/Filament ./app/Filament
COPY backend/app/Livewire ./app/Livewire
RUN npm run build

FROM php-base AS app
WORKDIR /app
# PHP's production settings (display_errors off), then the platform's own (expose_php off, limits, OPcache).
RUN cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"
COPY deploy/php/raqam.ini "$PHP_INI_DIR/conf.d/zz-raqam.ini"
COPY deploy/php/fpm-pool.conf /usr/local/etc/php-fpm.d/zz-raqam.conf
COPY deploy/php/entrypoint.sh deploy/php/livez.sh /usr/local/bin/
COPY --from=composer-stage /app /app
COPY --from=panel-theme /app/public/build /app/public/build
# Compiled views live in the image, beside the code they were compiled from, never on the storage volume: a volume keeps
# the views of an older release, and Blade would go on using them while they look newer than the code.
ENV VIEW_COMPILED_PATH=/app/var/views
# www-data's home (/var/www) is not its own; tinker and the like keep their history in HOME.
ENV HOME=/tmp
RUN mkdir -p var/views \
    && php artisan package:discover --ansi \
    && php artisan filament:assets \
    && php artisan view:cache \
    && test -f public/build/manifest.json \
    && ln -s ../storage/app/public public/storage \
    && rm -rf storage/logs/* storage/framework/cache/data/* storage/framework/sessions/* storage/framework/views/* \
       bootstrap/cache/config.php bootstrap/cache/routes-*.php \
    && chown -R www-data:www-data storage bootstrap/cache var \
    && chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/livez.sh
USER www-data
ENTRYPOINT ["entrypoint.sh"]
CMD ["php-fpm"]

# The environment's web server: the back end's public files (the panel's styles, scripts, fonts; the media while they
# stay on the local disk) and everything else to PHP-FPM. TLS, Cloudflare and the outside headers belong to the edge
# server in front of both environments (docs/deployment.md). Built with the PHP image of the same release, so the
# files always match the code.
FROM ${CADDY_IMAGE} AS web
COPY deploy/web/Caddyfile /etc/caddy/Caddyfile
# A Caddyfile that does not load fails the build (the addresses are the compose file's, given here only to check it).
RUN EDGE_ADDRESS=172.30.10.2 PHP_UPSTREAM=app:9000 caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
COPY --from=app /app/public /app/public
# Alpine's security fixes, also those published after the base image (OS_UPDATES: deploy/build.sh, as above).
ARG OS_UPDATES
RUN apk upgrade --no-cache
# It listens on 8080, so the binary needs no capability; with one it would not start in a container without any
# (deploy/compose.yaml: cap_drop ALL, no-new-privileges).
RUN setcap -r /usr/bin/caddy
ENV XDG_CONFIG_HOME=/tmp/caddy XDG_DATA_HOME=/tmp/caddy
USER nobody
