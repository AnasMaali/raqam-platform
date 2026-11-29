#!/bin/sh
# The PHP-FPM container's health check: asks the platform's /livez over FastCGI (FPM has no HTTP of its own). /livez
# looks at nothing but PHP itself (docs/deployment-requirements.md, "/livez"), so a stopped database or queue never
# marks this container unhealthy. Exit 0 only for a 200 whose body is "ok".
set -u
answer=$(SCRIPT_NAME=/index.php SCRIPT_FILENAME=/app/public/index.php DOCUMENT_ROOT=/app/public \
    REQUEST_METHOD=GET REQUEST_URI=/livez QUERY_STRING= SERVER_NAME=localhost SERVER_PORT=80 \
    REMOTE_ADDR=127.0.0.1 SERVER_PROTOCOL=HTTP/1.1 \
    cgi-fcgi -bind -connect 127.0.0.1:9000 2>/dev/null) || exit 1
# FPM leaves the Status line out for a 200, or writes "Status: 200 OK".
status=$(printf '%s\n' "$answer" | tr -d '\r' | grep -i '^Status:' | head -n 1)
case "$status" in "" | "Status: 200"*) ;; *) exit 1 ;; esac
[ "$(printf '%s' "$answer" | tr -d '\r' | tail -n 1)" = "ok" ]
