#!/usr/bin/env bash
# The weekly audit's issue (.github/workflows/audit.yml): one issue, labelled dependency-audit, holds the list the
# audits wrote to AUDIT_REPORT_FILE.
#
# - Something listed: the issue is opened (the first time) or its text replaced, and reopened if it was closed. When
#   the list differs from last week's, a comment says so: an edited text alone tells nobody.
# - Nothing listed: an open issue is closed with a comment; with none open, nothing happens.
# - DRY_RUN=yes: the text goes to this run's summary only.
#
# Needs GH_TOKEN (issues: write), AUDIT_REPORT_FILE and RUN_URL.
set -euo pipefail

label=dependency-audit
title="Dependency audit: known advisories"
report=${AUDIT_REPORT_FILE:?}
[ -f "$report" ] || { echo "No audit list at $report." >&2; exit 1; }

# The rows of the tables: one line per advisory. Their digest says whether the list changed since the last run.
rows=$(grep -E '^\| [a-z]+ \| ' "$report" | LC_ALL=C sort -u || true)
count=$(printf '%s' "$rows" | grep -c . || true)
digest=$(printf '%s' "$rows" | sha256sum | cut -c1-16)

body=$(mktemp)
{
  echo "Every advisory the weekly audit found, development tools included ([this run]($RUN_URL)). Pull requests fail only"
  echo "on High and Critical in what is shipped; everything else waits here for its fix."
  echo
  cat "$report"
  echo "<!-- digest: $digest -->"
} > "$body"

if [ "${DRY_RUN:-no}" = yes ]; then
  { echo "## The issue's text (dry run, $count advisories)"; echo; cat "$body"; } >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
  exit 0
fi

gh label create "$label" --color B60205 --description "Known advisories in the packages (weekly audit)" 2>/dev/null || true

# The issue: the open one first, else the newest closed one. "<number> <state> <digest of its list>", or nothing.
issues=$(mktemp)
gh issue list --label "$label" --state all --limit 20 --json number,state,body > "$issues"
found=$(node -e '
  const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8") || "[]");
  const issue = list.find((i) => i.state === "OPEN") ?? list[0];
  if (issue) console.log(`${issue.number} ${issue.state} ${(issue.body ?? "").match(/<!-- digest: ([0-9a-f]+) -->/)?.[1] ?? "none"}`);
' "$issues")
number=${found%% *}
rest=${found#* }
state=${rest%% *}
before=${rest#* }

if [ "$count" = 0 ]; then
  if [ -n "$found" ] && [ "$state" = OPEN ]; then
    gh issue comment "$number" --body "No known advisory left ([this run]($RUN_URL)). Closing."
    gh issue edit "$number" --body-file "$body"
    gh issue close "$number"
    echo "Issue #$number closed: nothing left."
  else
    echo "No known advisory; no open issue."
  fi
  exit 0
fi

if [ -z "$found" ]; then
  gh issue create --title "$title" --label "$label" --body-file "$body"
  exit 0
fi

gh issue edit "$number" --title "$title" --body-file "$body"
if [ "$state" != OPEN ]; then
  gh issue reopen "$number"
fi
if [ "$before" != "$digest" ]; then
  gh issue comment "$number" --body "The list changed: $count known $([ "$count" = 1 ] && echo advisory || echo advisories) now ([this run]($RUN_URL))."
fi
echo "Issue #$number updated: $count advisories."
