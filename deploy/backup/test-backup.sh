#!/bin/bash
# shellcheck disable=SC2034,SC2120  # variables read inside check's eval strings; backup takes no argument here
# The backups' checks (deploy/backup/raqam-backup and raqam-drill), against the real image:
#
#   deploy/backup/test-backup.sh <backup tag>
#
# A throwaway PostgreSQL 16 made the way an environment's is (deploy/postgres/init-raqam.sh: the owner role and the
# application's), the platform's schema loaded as the owner, some rows and media files; a stand-in for R2 (rclone's
# own S3 server); a throwaway age key. Then: what is uploaded is encrypted and only that; the drill restores it and
# passes, also with rows written all through the backup; it fails on a wrong key, a damaged dump, facts that differ, a
# media copy missing or not the file it was; media are sent once, and a file replaced or gone is moved aside; and the
# pruning keeps exactly the 7 days, 4 weeks and 6 months. Runs in CI (.github/workflows/backup.yml) and anywhere with
# Docker; it touches nothing but its own containers, volume and network.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tag=${1:?usage: deploy/backup/test-backup.sh <backup tag>}
image="raqam-backup:$tag"
docker image inspect "$image" >/dev/null 2>&1 || { echo "No image $image." >&2; exit 2; }

P=raqam-backuptest
NET=$P
DB=raqam_test OWNER=raqam_test_owner APP=raqam_test_app ENVNAME=testenv BUCKET=raqam-backups
RCLONE=rclone/rclone:1.75.1
work=$(mktemp -d)
chmod 755 "$work"
failures=0 passes=0 detail=
cleanup() {
    docker rm -f "$P-db" "$P-r2" "$P-writer" >/dev/null 2>&1
    docker volume rm "$P-storage" "$P-restore" >/dev/null 2>&1
    docker network rm "$NET" >/dev/null 2>&1
    docker run --rm -v "$work:/w" alpine:3.22 rm -rf /w/r2 >/dev/null 2>&1
    rm -rf "$work"
}
trap cleanup EXIT
cleanup_before() { docker rm -f "$P-db" "$P-r2" "$P-writer" >/dev/null 2>&1; docker volume rm "$P-storage" "$P-restore" >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; }
cleanup_before

ok() { passes=$((passes + 1)); echo "  ok    $1"; }
fail() { failures=$((failures + 1)); echo "  FAIL  $1${2:+ ($2)}"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else fail "$name" "$detail"; fi; detail=; }
is() { [ "$1" = "$2" ] || { detail="got '$1', wanted '$2'"; return 1; }; }

owner_password=$(openssl rand -hex 16)
key_id=$(openssl rand -hex 8) key_secret=$(openssl rand -hex 16)
sql() { docker exec -i "$P-db" psql -X -At -q -v ON_ERROR_STOP=1 -U "$OWNER" -d "$DB" "$@"; }
superuser() { docker exec -i "$P-db" psql -X -At -q -v ON_ERROR_STOP=1 -U postgres -d postgres "$@"; }

# What every run of the image gets: the database (as the owner), the stand-in R2, and the recipient.
run() { # run [docker run options…] -- <command…>
    local opts=()
    while [ "$1" != -- ]; do opts+=("$1"); shift; done
    shift
    docker run --rm --network "$NET" "${opts[@]}" \
        -e RAQAM_ENV="$ENVNAME" -e RAQAM_BACKUP_BUCKET="$BUCKET" -e RAQAM_BACKUP_AGE_RECIPIENT="$recipient" \
        -e PGHOST="$P-db" -e PGDATABASE="$DB" -e PGUSER="$OWNER" -e DB_PASSWORD="$owner_password" \
        -e RCLONE_CONFIG_BACKUP_TYPE=s3 -e RCLONE_CONFIG_BACKUP_PROVIDER=Other -e RCLONE_CONFIG_BACKUP_ENDPOINT="http://$P-r2:8080" \
        -e RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID="$key_id" -e RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY="$key_secret" \
        -e RCLONE_CONFIG_BACKUP_FORCE_PATH_STYLE=true \
        "$image" "$@"
}
backup() { run --mount "type=volume,src=$P-storage,dst=/media/local-public,readonly,volume-subpath=app/public/media" \
    --mount "type=volume,src=$P-storage,dst=/media/local-private,readonly,volume-subpath=app/private/media" -- raqam-backup "$@"; }
drill() { # drill <key file> [stamp]
    local key=$1; shift
    superuser -c "DROP DATABASE IF EXISTS ${DB}_drill" -c "CREATE DATABASE ${DB}_drill OWNER $OWNER TEMPLATE template0 ENCODING 'UTF8'"
    run -i -- raqam-drill "${DB}_drill" "$@" < "$key"
    local status=$?
    superuser -c "DROP DATABASE IF EXISTS ${DB}_drill"
    return $status
}
r2() { echo "$work/r2/$BUCKET/$ENVNAME"; }
newest() { find "$(r2)/db" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | tail -n 1; }

echo "Backups: $image"
docker network create "$NET" >/dev/null
# As deploy/compose.yaml starts an environment's: as postgres, without capabilities, on a read-only root with tmpfs for
# its socket and /tmp, so the first start (the roles, init-raqam.sh) is proved under the same limits.
docker run -d --name "$P-db" --network "$NET" -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" \
    --user postgres --cap-drop ALL --security-opt no-new-privileges:true --read-only \
    --tmpfs /var/run/postgresql:size=1m,mode=1777 --tmpfs /tmp:size=16m,mode=1777 \
    -e RAQAM_DB="$DB" -e RAQAM_DB_OWNER="$OWNER" -e RAQAM_DB_APP="$APP" \
    -e RAQAM_DB_OWNER_PASSWORD="$owner_password" -e RAQAM_DB_APP_PASSWORD="$(openssl rand -hex 16)" \
    -v "$root/deploy/postgres/init-raqam.sh:/docker-entrypoint-initdb.d/10-raqam.sh:ro" postgres:16-trixie >/dev/null
mkdir -p "$work/r2/$BUCKET"
docker run -d --name "$P-r2" --network "$NET" --user "$(id -u):$(id -g)" -v "$work/r2:/data" "$RCLONE" \
    serve s3 /data --addr :8080 --auth-key "$key_id,$key_secret" --dir-cache-time 100ms >/dev/null
# Over TCP: while it runs its init scripts, PostgreSQL's image answers on the socket only, and restarts after.
for _ in $(seq 1 90); do docker exec "$P-db" pg_isready -h 127.0.0.1 -U postgres -d "$DB" -q 2>/dev/null && break; sleep 1; done
sql < "$root/database/raqam_schema.sql" >/dev/null || { echo "The schema did not load." >&2; exit 1; }

docker run --rm --entrypoint age-keygen "$image" > "$work/key" 2>/dev/null
recipient=$(docker run --rm -i --entrypoint age-keygen "$image" -y < "$work/key")
docker run --rm --entrypoint age-keygen "$image" > "$work/other-key" 2>/dev/null

docker volume create "$P-storage" >/dev/null
# The storage volume as the back end's entrypoint leaves it (its folders www-data's), empty for now.
docker run --rm -v "$P-storage:/s" alpine:3.22 sh -c \
    'mkdir -p /s/app/public/media/2026/11 /s/app/private/media/2026/11 && chown -R 33:33 /s/app && chmod 700 /s/app/private'
# Launch day: the schema, the install's audit rows, and no tag, subscriber or media file yet.
sql -c "INSERT INTO audit_log (action, subject_table, subject_id) VALUES ('create', 'tags', 1)"
echo "A database just installed"
out=$( { backup && drill "$work/key"; } 2>&1); status=$?
check "backup and drill pass on it (no tag, subscriber or media yet)" is "$status" 0
[ "$status" = 0 ] || printf '%s\n' "$out" | tail -n 8
rm -rf "$work/r2/$BUCKET/$ENVNAME" 2>/dev/null || docker run --rm -v "$work:/w" alpine:3.22 rm -rf "/w/r2/$BUCKET/$ENVNAME"

# Rows for the probes and the counts, and three media files with their rows (one private, mode 600 like PHP's).
sql <<'SQL'
INSERT INTO tags (name_ar, slug) VALUES ('اقتصاد', 'اقتصاد'), ('أسواق', 'أسواق');
INSERT INTO subscribers (email, source_placement) VALUES ('reader@example.org', 'footer');
SQL
# Then the files written by PHP.
docker run --rm -i --user 33:33 -v "$P-storage:/s" alpine:3.22 sh -c '
    umask 022
    printf "<svg xmlns=\"http://www.w3.org/2000/svg\"><title>PLAINTEXT-MARKER-PUBLIC</title></svg>" > /s/app/public/media/2026/11/a1.svg
    printf "PLAINTEXT-MARKER-VARIANT" > /s/app/public/media/2026/11/a1-thumb.png
    umask 077; printf "%%PDF-1.4 PLAINTEXT-MARKER-PRIVATE" > /s/app/private/media/2026/11/p1.pdf'
sha_of() { docker run --rm -v "$P-storage:/s:ro" alpine:3.22 sha256sum "/s/$1" | cut -d' ' -f1; }
sql <<SQL
INSERT INTO media_assets (visibility, disk, path, original_name, mime_type, size_bytes, checksum_sha256, alt_text)
  VALUES ('public', 'local', '2026/11/a1.svg', 'a1.svg', 'image/svg+xml', 80, '$(sha_of app/public/media/2026/11/a1.svg)', 'شعار'),
         ('private', 'local', '2026/11/p1.pdf', 'p1.pdf', 'application/pdf', 33, '$(sha_of app/private/media/2026/11/p1.pdf)', NULL);
INSERT INTO media_variants (media_id, variant, format, width, height, path, size_bytes)
  SELECT id, 'thumb', 'png', 10, 10, '2026/11/a1-thumb.png', 24 FROM media_assets WHERE path = '2026/11/a1.svg';
SQL

echo "A backup"
out=$(backup 2>&1); status=$?
printf '%s\n' "$out" | sed 's/^/        /'
check "it succeeds" is "$status" 0
stamp=$(newest)
set_dir="$(r2)/db/$stamp"
check "one copy of the database, under the environment's name" eval '[ -s "$set_dir/raqam.dump.age" ] && [ -s "$set_dir/raqam.facts.age" ] && [ -s "$set_dir/raqam.dump.age.sha256" ]'
check "the dump is age-encrypted" eval 'head -c 21 "$set_dir/raqam.dump.age" | grep -q "^age-encryption.org/v1"'
check "… and holds nothing of a dump in clear (no PGDMP)" eval '! grep -q PGDMP "$set_dir/raqam.dump.age"'
check "the facts are encrypted" eval 'head -c 21 "$set_dir/raqam.facts.age" | grep -q "^age-encryption.org/v1" && ! grep -q "^schema " "$set_dir/raqam.facts.age"'
check "the checksum is the encrypted dump's" eval '(cd "$set_dir" && sha256sum --quiet -c raqam.dump.age.sha256)'
check "every media file is in the bucket, encrypted" eval '[ -s "$(r2)/media/current/local-public/2026/11/a1.svg.age" ] && [ -s "$(r2)/media/current/local-public/2026/11/a1-thumb.png.age" ] && [ -s "$(r2)/media/current/local-private/2026/11/p1.pdf.age" ]'
check "… and nothing of them in clear anywhere in the bucket" eval '! grep -rq "PLAINTEXT-MARKER" "$work/r2"'
check "no table's rows in clear anywhere in the bucket" eval '! grep -rq "reader@example.org" "$work/r2"'
check "the manifest lists the three files with their SHA-256" eval '[ "$(wc -l < "$(r2)/media/manifest.tsv")" = 3 ] && grep -q "$(sha_of app/private/media/2026/11/p1.pdf)" "$(r2)/media/manifest.tsv"'

echo "The drill"
out=$(drill "$work/key" 2>&1); status=$?
printf '%s\n' "$out" | sed 's/^/        /'
check "it passes on the copy just made" is "$status" 0
check "… having opened the media" eval 'printf "%s" "$out" | grep -q "2 opened and checked"'
drill "$work/other-key" >/dev/null 2>&1
check "another key: it fails" is "$?" 1

echo "Rows written all through the backup"
docker run -d --name "$P-writer" --network "$NET" -e PGPASSWORD="$owner_password" postgres:16-trixie sh -c \
    "i=0; while true; do i=\$((i+1)); psql -X -q -h $P-db -U $OWNER -d $DB -c \"INSERT INTO tags (name_ar, slug) VALUES ('وسم \$i', 'وسم-\$i')\" >/dev/null 2>&1; done" >/dev/null
sleep 2
out=$(backup 2>&1); status=$?
docker rm -f "$P-writer" >/dev/null
check "the backup succeeds while rows are written" is "$status" 0
written=$(sql -c "SELECT count(*) FROM tags")
check "… rows were written meanwhile" eval '[ "$written" -gt 10 ]'
out=$(drill "$work/key" 2>&1); status=$?
check "the drill passes on it: dump and facts saw one moment" is "$status" 0
[ "$status" = 0 ] || printf '%s\n' "$out" | tail -n 12
stamp=$(newest); set_dir="$(r2)/db/$stamp"

echo "What the drill refuses"
cp "$set_dir/raqam.dump.age" "$work/dump.keep"
# One byte changed (never the same byte written back).
byte=$(od -An -tx1 -j200 -N1 "$set_dir/raqam.dump.age" | tr -d ' ')
printf "\\x$([ "$byte" = 78 ] && echo 79 || echo 78)" | dd of="$set_dir/raqam.dump.age" bs=1 seek=200 conv=notrunc 2>/dev/null
out=$(drill "$work/key" 2>&1); status=$?
check "a damaged dump: it fails on the checksum" eval '[ "$status" = 1 ] && printf "%s" "$out" | grep -q "does not match its checksum"'
cp "$work/dump.keep" "$set_dir/raqam.dump.age"
cp "$set_dir/raqam.facts.age" "$work/facts.keep"
docker run --rm -i --mount "type=bind,src=$set_dir,dst=/set,readonly" --entrypoint sh "$image" -c \
    "cat > /tmp/k; age -d -i /tmp/k /set/raqam.facts.age | sed 's/^public.subscribers|1|/public.subscribers|2|/' | age -r '$recipient' > /tmp/f && cat /tmp/f" \
    < "$work/key" > "$work/facts.changed"
cp "$work/facts.changed" "$set_dir/raqam.facts.age"
out=$(drill "$work/key" 2>&1); status=$?
check "facts that differ from what was restored: it fails" eval '[ "$status" = 1 ] && printf "%s" "$out" | grep -q "differs from its facts"'
cp "$work/facts.keep" "$set_dir/raqam.facts.age"
mv "$(r2)/media/current/local-private/2026/11/p1.pdf.age" "$work/p1.keep"
out=$(drill "$work/key" 2>&1); status=$?
check "a media copy missing from the bucket: it fails" eval '[ "$status" = 1 ] && printf "%s" "$out" | grep -q "no copy in the bucket"'
cp "$(r2)/media/current/local-public/2026/11/a1-thumb.png.age" "$(r2)/media/current/local-private/2026/11/p1.pdf.age"
out=$(drill "$work/key" 2>&1); status=$?
check "a media copy that is not the file the database recorded: it fails" eval '[ "$status" = 1 ] && printf "%s" "$out" | grep -q "not the file the database recorded"'
mv "$work/p1.keep" "$(r2)/media/current/local-private/2026/11/p1.pdf.age"
drill "$work/key" >/dev/null 2>&1
check "put back: it passes again" is "$?" 0

echo "Media: sent once, kept aside when replaced or gone"
out=$(backup 2>&1)
check "nothing unchanged is sent again" eval 'printf "%s" "$out" | grep -q "media: 0 sent, 3 already there, 0 moved"'
sha_v1=$(sha_of app/private/media/2026/11/p1.pdf)
docker run --rm --user 33:33 -v "$P-storage:/s" alpine:3.22 sh -c \
    'sleep 1; printf "%%PDF-1.4 PLAINTEXT-MARKER-PRIVATE v2" > /s/app/private/media/2026/11/p1.pdf; rm /s/app/public/media/2026/11/a1-thumb.png'
sql -c "UPDATE media_assets SET checksum_sha256 = '$(sha_of app/private/media/2026/11/p1.pdf)', size_bytes = 36 WHERE path = '2026/11/p1.pdf'"
out=$(backup 2>&1)
today=$(date -u +%Y-%m-%d)
check "a replaced file is sent again and its older copy moved aside" eval 'printf "%s" "$out" | grep -q "media: 1 sent, 1 already there, 2 moved" && [ -s "$(r2)/media/removed/$today/local-private/2026/11/p1.pdf.age" ]'
check "a file gone from its disk is moved aside, not deleted" eval '[ -s "$(r2)/media/removed/$today/local-public/2026/11/a1-thumb.png.age" ] && [ ! -e "$(r2)/media/current/local-public/2026/11/a1-thumb.png.age" ]'
check "the manifest no longer lists it" is "$(wc -l < "$(r2)/media/manifest.tsv" | tr -d ' ')" 2
out=$(drill "$work/key" 2>&1); status=$?
check "the drill passes: the database still names the variant, and its copy is in removed/" is "$status" 0

echo "The media back (raqam-restore-media)"
docker volume create "$P-restore" >/dev/null
docker run --rm -v "$P-restore:/r" alpine:3.22 sh -c 'mkdir -p /r/now /r/then && chown -R 33:33 /r'
restore() { run -i -v "$P-restore:/r" -- raqam-restore-media "$@" < "$work/key"; }
restored_sha() { docker run --rm -v "$P-restore:/r:ro" alpine:3.22 sha256sum "/r/$1" 2>/dev/null | cut -d' ' -f1; }
out=$(restore local-private /r/now 2>&1); status=$?
check "the private disk as the latest backup has it" eval '[ "$status" = 0 ] && printf "%s" "$out" | grep -q "1 files opened"'
check "… each file the one the manifest recorded" is "$(restored_sha now/2026/11/p1.pdf)" "$(sha_of app/private/media/2026/11/p1.pdf)"
yesterday=$(date -u -d "$today - 1 day" +%Y-%m-%d)
out=$(restore local-private /r/then "$yesterday" 2>&1); status=$?
check "as of yesterday: the file replaced today comes back as it was" is "$(restored_sha then/2026/11/p1.pdf)" "$sha_v1"
out=$(restore local-public /r/then "$yesterday" 2>&1); status=$?
check "as of yesterday: the file gone today comes back too" eval '[ "$status" = 0 ] && [ -n "$(restored_sha then/2026/11/a1-thumb.png)" ]'
out=$(restore local-public /r/now 2>&1)
out=$(restore local-public /r/now 2>&1); status=$?
check "nothing is written over: a second run leaves what is there" eval '[ "$status" = 0 ] && printf "%s" "$out" | grep -q "0 files opened into /r/now, 1 already there"'
mv "$(r2)/media/current/local-public/2026/11/a1.svg.age" "$work/a1.keep"
cp "$(r2)/media/removed/$today/local-private/2026/11/p1.pdf.age" "$(r2)/media/current/local-public/2026/11/a1.svg.age"
docker run --rm -v "$P-restore:/r" alpine:3.22 rm -rf /r/now/2026
out=$(restore local-public /r/now 2>&1); status=$?
check "a copy that is not the file the manifest recorded: refused, and not left behind" eval '[ "$status" = 1 ] && [ -z "$(restored_sha now/2026/11/a1.svg)" ] && [ -z "$(restored_sha now/2026/11/a1.svg.part)" ]'
mv "$work/a1.keep" "$(r2)/media/current/local-public/2026/11/a1.svg.age"
out=$(run -i -v "$P-restore:/r" -- raqam-restore-media local-public /r/now < /dev/null 2>&1)
check "standard input that is not a key: refused" eval 'printf "%s" "$out" | grep -q "not an age private key"'

echo "Pruning: the last 7 days, 4 weeks and 6 months"
rm -rf "$(r2)/db" "$(r2)/media/removed"
d=2026-04-01
while [[ "$d" < 2026-12-01 ]]; do
    mkdir -p "$(r2)/db/${d}T010000Z" && : > "$(r2)/db/${d}T010000Z/raqam.dump.age"
    d=$(date -u -d "$d + 1 day" +%Y-%m-%d)
done
for extra in 2026-11-30T130000Z 2026-11-20T130000Z; do mkdir -p "$(r2)/db/$extra" && : > "$(r2)/db/$extra/raqam.dump.age"; done
for day in 2026-05-01 2026-06-15; do mkdir -p "$(r2)/media/removed/$day/local-public" && : > "$(r2)/media/removed/$day/local-public/x.age"; done
all=$(find "$(r2)/db" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
removed=$(run -- raqam-backup prune --today 2026-11-30 --dry-run | sed -n 's|^would remove db/||p' | sort)
kept=$(comm -23 <(printf '%s\n' "$all") <(printf '%s\n' "$removed") | tr '\n' ' ')
expected="2026-06-30T010000Z 2026-07-31T010000Z 2026-08-31T010000Z 2026-09-30T010000Z 2026-10-31T010000Z 2026-11-15T010000Z 2026-11-22T010000Z 2026-11-23T010000Z 2026-11-24T010000Z 2026-11-25T010000Z 2026-11-26T010000Z 2026-11-27T010000Z 2026-11-28T010000Z 2026-11-29T010000Z 2026-11-30T010000Z 2026-11-30T130000Z "
check "kept: the newest of 7 days, 4 ISO weeks and 6 months, and everything younger than 8 days" is "$kept" "$expected"
media_removed=$(run -- raqam-backup prune --today 2026-11-30 --dry-run | sed -n 's|^would remove media/removed/||p' | tr '\n' ' ')
check "a media file gone more than 6 months ago is removed; one gone 5.5 months ago is kept" is "$media_removed" "2026-05-01 "
run -- raqam-backup prune --today 2026-11-30 >/dev/null 2>&1
left=$(find "$(r2)/db" -mindepth 1 -maxdepth 1 -type d | wc -l)
check "the pruning itself removes them (16 copies left)" is "$left" 16
# Backups that stopped 15 days ago: nothing is young any more, and the 7 days, 4 weeks and 6 months still hold.
rm -rf "$(r2)/db"
d=2026-04-01
while [[ "$d" < 2026-11-16 ]]; do
    mkdir -p "$(r2)/db/${d}T010000Z" && : > "$(r2)/db/${d}T010000Z/raqam.dump.age"
    d=$(date -u -d "$d + 1 day" +%Y-%m-%d)
done
all=$(find "$(r2)/db" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
removed=$(run -- raqam-backup prune --today 2026-11-30 --dry-run | sed -n 's|^would remove db/||p' | sort)
kept=$(comm -23 <(printf '%s\n' "$all") <(printf '%s\n' "$removed") | tr '\n' ' ')
expected="2026-06-30T010000Z 2026-07-31T010000Z 2026-08-31T010000Z 2026-09-30T010000Z 2026-10-25T010000Z 2026-10-31T010000Z 2026-11-01T010000Z 2026-11-08T010000Z 2026-11-09T010000Z 2026-11-10T010000Z 2026-11-11T010000Z 2026-11-12T010000Z 2026-11-13T010000Z 2026-11-14T010000Z 2026-11-15T010000Z "
check "backups stopped 15 days ago: still the newest of their last 7 days, 4 weeks and 6 months" is "$kept" "$expected"

echo
echo "$passes passed, $failures failed."
[ "$failures" = 0 ]
