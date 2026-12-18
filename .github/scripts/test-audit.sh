#!/usr/bin/env bash
# The dependency audit's gate (.github/scripts/audit.sh), on throwaway projects whose lock files name package versions
# with published advisories (the advisory databases are asked for real, as the audit steps ask them):
#
#   - Low and Medium advisories are listed in the job's summary and do not fail the job;
#   - a High or a Critical one fails it, and is listed as failing;
#   - an audit that gives no readable answer fails the job, whatever the tool's own exit status.
#
# Run from anywhere: .github/scripts/test-audit.sh (needs composer, npm and node).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

ok() { passed=$((passed + 1)); echo "ok   $1"; }
bad() { failed=$((failed + 1)); echo "FAIL $1"; }

# composer_project <dir> <name:version>...: a lock file holding exactly these packages.
composer_project() {
  local dir=$1 packages="" sep=""
  shift
  mkdir -p "$dir"
  for p in "$@"; do
    packages+="$sep{\"name\":\"${p%%:*}\",\"version\":\"${p#*:}\",\"type\":\"library\"}"
    sep=","
  done
  printf '{"name":"raqam/audit-check","version":"1.0.0","require":{}}\n' > "$dir/composer.json"
  printf '{"content-hash":"0","packages":[%s],"packages-dev":[],"aliases":[],"minimum-stability":"stable","stability-flags":{},"prefer-stable":true,"prefer-lowest":false,"platform":{},"platform-dev":{},"plugin-api-version":"2.6.0"}\n' "$packages" > "$dir/composer.lock"
}

# npm_project <dir> <name@version>...: a lock file holding exactly these packages.
npm_project() {
  local dir=$1 deps="" packages="" sep=""
  shift
  mkdir -p "$dir"
  for p in "$@"; do
    deps+="$sep\"${p%@*}\":\"${p##*@}\""
    packages+=",\"node_modules/${p%@*}\":{\"version\":\"${p##*@}\"}"
    sep=","
  done
  printf '{"name":"audit-check","version":"1.0.0","private":true,"dependencies":{%s}}\n' "$deps" > "$dir/package.json"
  printf '{"name":"audit-check","version":"1.0.0","lockfileVersion":3,"requires":true,"packages":{"":{"name":"audit-check","version":"1.0.0","dependencies":{%s}}%s}}\n' "$deps" "$packages" > "$dir/package-lock.json"
}

# run_gate <dir> <tool> <expected status> <what>: the gate's exit status, and its summary kept in <dir>/summary.md. The
# projects are lock files only: composer reads the lock (--locked), npm the lock without node_modules.
run_gate() {
  local dir=$1 tool=$2 expected=$3 what=$4 status lockonly=--locked
  [ "$tool" = npm ] && lockonly=--package-lock-only
  : > "$dir/summary.md"
  (cd "$dir" && GITHUB_STEP_SUMMARY="$dir/summary.md" "$here/audit.sh" "$tool" "$what" "$lockonly") > "$dir/out.log" 2>&1
  status=$?
  if [ "$status" = "$expected" ]; then ok "$what: exit $status"; else bad "$what: exit $status, expected $expected"; sed 's/^/     /' "$dir/out.log" | tail -20; fi
}

# summary_has <dir> <pattern> <what>
summary_has() {
  if grep -qE -- "$2" "$1/summary.md"; then ok "$3"; else bad "$3 (summary: $(tr '\n' ' ' < "$1/summary.md" | cut -c1-300))"; fi
}

# 1. Composer: two Low (phpdotenv 5.7.0) and two Medium (fpdi 2.6.10) advisories only.
composer_project "$work/c-low" vlucas/phpdotenv:v5.7.0 setasign/fpdi:v2.6.10
run_gate "$work/c-low" composer 0 "composer, Low and Medium only"
summary_has "$work/c-low" '\| low \| vlucas/phpdotenv \|.*\| no \|' "composer, a Low advisory is listed, not failing"
summary_has "$work/c-low" '\| medium \| setasign/fpdi \|.*\| no \|' "composer, a Medium advisory is listed, not failing"

# 2. Composer: the same plus laravel/framework 12.72.0 (two High).
composer_project "$work/c-high" vlucas/phpdotenv:v5.7.0 setasign/fpdi:v2.6.10 laravel/framework:v12.72.0
run_gate "$work/c-high" composer 1 "composer, a High among them"
summary_has "$work/c-high" '\| high \| laravel/framework \|.*\| yes \|' "composer, the High advisory is listed as failing"
summary_has "$work/c-high" '\| low \| vlucas/phpdotenv \|.*\| no \|' "composer, the Low advisory is still listed"

# 3. Composer: nothing known.
composer_project "$work/c-clean" vlucas/phpdotenv:v5.8.1
run_gate "$work/c-clean" composer 0 "composer, no advisory"
summary_has "$work/c-clean" 'No known advisory' "composer, a clean answer says so"

# 4. npm: one Low (minimatch 11.0.9) and one Moderate (semver 7.8.5) only.
npm_project "$work/n-low" minimatch@11.0.9 semver@7.8.5
run_gate "$work/n-low" npm 0 "npm, Low and Moderate only"
summary_has "$work/n-low" '\| low \| minimatch \|.*\| no \|' "npm, a Low advisory is listed, not failing"
summary_has "$work/n-low" '\| moderate \| semver \|.*\| no \|' "npm, a Moderate advisory is listed, not failing"

# 5. npm: the same plus ws 8.17.0 (High).
npm_project "$work/n-high" minimatch@11.0.9 semver@7.8.5 ws@8.17.0
run_gate "$work/n-high" npm 1 "npm, a High among them"
summary_has "$work/n-high" '\| high \| ws \|.*\| yes \|' "npm, the High advisory is listed as failing"

# 6. An audit that answers nothing readable fails the job, even when the tool itself exits 0.
mkdir -p "$work/fake-bin"
printf '#!/bin/sh\necho "Could not reach the advisory database"\nexit 0\n' > "$work/fake-bin/composer"
chmod +x "$work/fake-bin/composer"
composer_project "$work/c-broken" vlucas/phpdotenv:v5.8.1
PATH="$work/fake-bin:$PATH" run_gate "$work/c-broken" composer 2 "composer, no readable answer"

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
