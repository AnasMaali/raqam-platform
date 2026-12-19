#!/bin/bash
# The containers' hardening, read from the configuration compose would run (deploy/compose.yaml, both environments,
# every profile), with throwaway env files: nothing is started and no image is needed. CI (.github/workflows/edge.yml)
# and locally.
#   - every service: no new privileges, every capability dropped;
#   - the data services as their own users where their images allow it, and read-only root filesystems with tmpfs
#     where the program writes nothing else;
#   - the worker, the scheduler and the deploy's migrations without the secrets only web requests use;
#   - PostgreSQL's passwords file needed only for the first start (each configuration is read with it and without it).
#
#   deploy/test-compose.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

# Throwaway env files: every secret a recognisable dummy, so a value that reaches the wrong container is found.
REQUEST_ONLY="ADMIN_CODE_KEY API_SITE_TOKEN HEALTH_TOKEN TURNSTILE_SECRET_KEY TURNSTILE_PANEL_SECRET BREVO_WEBHOOK_TOKEN"
{
    echo "APP_KEY=base64:dummy-app-key"
    echo "DB_PASSWORD=dummy-app-db-password"
    echo "REDIS_PASSWORD=dummy-redis-password"
    echo "MEILISEARCH_KEY=dummy-meili-key"
    echo "TRACKING_HASH_KEY=dummy-tracking-key"
    echo "SITE_WEBHOOK_SECRET=dummy-webhook-secret"
    for name in $REQUEST_ONLY; do echo "$name=dummy-$name"; done
} > "$work/backend.env"
echo "DB_PASSWORD=dummy-owner-db-password" > "$work/owner.env"
echo "R2_SECRET=dummy-r2" > "$work/backup.env"
echo "API_SITE_TOKEN=dummy-site-token" > "$work/site.env"
echo "REDIS_PASSWORD=dummy-redis-password" > "$work/redis.env"
echo "MEILI_MASTER_KEY=dummy-master-key" > "$work/meilisearch.env"
printf 'RAQAM_BACKEND_TAG=test\nRAQAM_SITE_A_TAG=test\nRAQAM_SITE_B_TAG=test\n' > "$work/release.env"

for env in production staging; do
    for postgres_env in with without; do
        rm -f "$work/postgres.env"
        [ "$postgres_env" = with ] && echo "POSTGRES_PASSWORD=dummy-superuser" > "$work/postgres.env"
        if ! RAQAM_ENV_DIR="$work" docker compose -f "$here/compose.yaml" --env-file "$here/environments/$env.env" \
            --env-file "$work/release.env" --profile deploy --profile backup --profile site-a --profile site-b \
            config --format json > "$work/$env-$postgres_env.json" 2> "$work/error"; then
            echo "  FAIL  $env, $postgres_env postgres.env: compose refuses the configuration ($(head -c 300 "$work/error"))"
            failures=$((failures + 1))
            continue
        fi
        echo "$env ($postgres_env postgres.env)"
        python3 -I - "$work/$env-$postgres_env.json" "$REQUEST_ONLY" <<'PY' || failures=$((failures + 1))
import json, sys

config = json.load(open(sys.argv[1]))
request_only = sys.argv[2].split()
services = config["services"]
failed = []

def check(name, ok, detail=""):
    print(f"  {'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f" ({detail})"))
    if not ok:
        failed.append(name)

def tmpfs(service):
    return [t.split(":")[0] for t in services[service].get("tmpfs", [])]

for name, service in sorted(services.items()):
    check(f"{name}: no new privileges", "no-new-privileges:true" in service.get("security_opt", []), service.get("security_opt"))
    check(f"{name}: every capability dropped", service.get("cap_drop") == ["ALL"], service.get("cap_drop"))

check("postgres: runs as postgres, never root", services["postgres"].get("user") == "postgres", services["postgres"].get("user"))
check("redis: runs as redis, never root", services["redis"].get("user") == "redis", services["redis"].get("user"))
for name, paths in {"postgres": ["/var/run/postgresql", "/tmp"], "redis": ["/tmp"], "meilisearch": ["/tmp"], "web": ["/tmp"]}.items():
    check(f"{name}: read-only root filesystem", services[name].get("read_only") is True, services[name].get("read_only"))
    check(f"{name}: a tmpfs for {', '.join(paths)}", all(p in tmpfs(name) for p in paths), tmpfs(name))
command = " ".join(services["meilisearch"].get("command") or [])
check("meilisearch: its temporary files on its volume, not in memory", "TMPDIR=/meili_data/tmp" in command, command)

for name in ("worker", "scheduler", "migrate"):
    env = services[name].get("environment", {})
    leaked = [k for k in request_only if env.get(k)]
    check(f"{name}: none of the secrets only web requests use", not leaked, ", ".join(leaked))
    kept = [k for k in ("APP_KEY", "DB_PASSWORD", "REDIS_PASSWORD", "MEILISEARCH_KEY", "TRACKING_HASH_KEY", "SITE_WEBHOOK_SECRET") if not env.get(k)]
    check(f"{name}: still every secret it uses", not kept, ", ".join(kept))
env = services["app"].get("environment", {})
check("app: every secret web requests use", all(env.get(k) for k in request_only), [k for k in request_only if not env.get(k)])
for name, service in services.items():
    if name in ("app", "worker", "scheduler", "migrate"):
        continue
    env = service.get("environment", {})
    leaked = [k for k in ("APP_KEY",) + tuple(request_only) if k in env and name not in ("site-a", "site-b")]
    check(f"{name}: none of the back end's secrets", not leaked, ", ".join(leaked))

sys.exit(1 if failed else 0)
PY
    done
done

echo
[ "$failures" = 0 ] && echo "every check passed" || echo "$failures configuration(s) failed"
[ "$failures" = 0 ]
