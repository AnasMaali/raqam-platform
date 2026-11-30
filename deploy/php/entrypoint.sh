#!/bin/sh
# Every container of the back end (PHP-FPM, the queue worker, the scheduler, a deploy's raqam:install) starts here.
# The configuration and the routes are cached now, from this environment's settings, inside this container: never in
# the image, which holds no setting (deploy/backend.Dockerfile).
set -eu
cd /app

# The storage volume starts empty; these are the folders the platform writes to.
mkdir -p storage/app/public/media storage/app/private/media storage/framework/cache/data \
    storage/framework/sessions storage/framework/testing storage/logs

php artisan config:cache --no-interaction >/dev/null
php artisan route:cache --no-interaction >/dev/null

exec "$@"
