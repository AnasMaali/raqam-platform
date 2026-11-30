#!/bin/bash
# Fails when an image holds any secret of the environment, in any of its layers or its configuration:
#
#   deploy/scan-image.sh <image> <env file>…
#
# The secrets are the values in the env files whose names say so (…KEY, …SECRET, …TOKEN, …PASSWORD, …DSN), at least
# 12 characters long; public keys by design (…SITE_KEY) are left out. Every layer is unpacked and searched, so a file
# that a later layer deletes is still found. The values are written to a private temporary file for grep and never
# printed.
set -euo pipefail

image=${1:?usage: deploy/scan-image.sh <image> <env file>…}
shift

work=$(mktemp -d "${TMPDIR:-/var/tmp}/raqam-scan.XXXXXX")
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

: > "$work/patterns"
for file in "$@"; do
    [ -f "$file" ] || continue
    sed -n -E 's/^([A-Z0-9_]*(KEY|SECRET|TOKEN|PASSWORD|DSN)[A-Z0-9_]*)=(.*)$/\1 \3/p' "$file" | while read -r name value; do
        case "$name" in *SITE_KEY) continue ;; esac
        value=${value#\"}; value=${value%\"}; value=${value#\'}; value=${value%\'}
        [ "${#value}" -ge 12 ] && printf '%s\n' "$value" >> "$work/patterns"
    done
done
count=$(wc -l < "$work/patterns")
if [ "$count" -eq 0 ]; then
    echo "$image: no secret to look for in $*." >&2
    exit 2
fi

mkdir "$work/image"
docker image save "$image" | tar -x -C "$work/image"
found=0
while IFS= read -r -d '' blob; do
    case "$(head -c 4 "$blob" | od -An -tx1 | tr -d ' \n')" in
        1f8b*) reader=(gzip -dc) ;;
        28b52ffd) reader=(zstd -dc) ;;
        *) reader=(cat) ;;
    esac
    if "${reader[@]}" "$blob" | grep -aqFf "$work/patterns"; then
        echo "$image: a secret of the environment is in ${blob#"$work/image/"}." >&2
        found=1
    fi
done < <(find "$work/image" -type f -print0)

[ "$found" -eq 0 ] || exit 1
echo "$image: none of the environment's $count secrets is in its layers or its configuration."
