#!/usr/bin/env bash
# The dependency audit of one project, run from its folder by the workflows (backend.yml, frontend.yml, e2e.yml, the
# weekly audit.yml):
#
#   .github/scripts/audit.sh <composer|npm> <title> [the tool's own options, e.g. --no-dev or --omit=dev]
#
# A High or a Critical advisory fails the job; Low and Medium ones are listed in the job's summary and do not fail it,
# so a new minor advisory does not stop every pull request until its fix is out. The tools decide it themselves (the
# same options as deploy/backend.Dockerfile): composer with --ignore-severity=low --ignore-severity=medium (an advisory
# without a severity is not ignored: it fails), npm with --audit-level=high. Every advisory, failing or not, goes into
# the summary (.github/scripts/audit-report.mjs). An audit that gives no readable answer fails the job.
#
# AUDIT_GATE=off (the weekly audit): list everything, fail only when the audit gives no readable answer.
set -uo pipefail

tool=${1:?composer or npm} title=${2:?a title}
shift 2
here=$(cd "$(dirname "$0")" && pwd)
answer=$(mktemp)
trap 'rm -f "$answer"' EXIT

case "$tool" in
  composer)
    composer audit --no-interaction --abandoned=report --format=json \
      --ignore-severity=low --ignore-severity=medium "$@" > "$answer"
    status=$?
    ;;
  npm)
    npm audit --audit-level=high --json "$@" > "$answer"
    status=$?
    ;;
  *)
    echo "audit.sh: unknown tool $tool" >&2
    exit 2
    ;;
esac

node "$here/audit-report.mjs" "$tool" "$answer" "$title" high || exit 2

if [ "${AUDIT_GATE:-on}" = off ]; then
  exit 0
fi
exit "$status"
