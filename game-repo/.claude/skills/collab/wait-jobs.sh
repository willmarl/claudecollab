#!/usr/bin/env bash
# Waits until every listed job leaves job:ready / job:working, then prints each
# job's status and the worker's last report. Run it in the background:
#   bash .claude/skills/collab/wait-jobs.sh 12 13 14
set -uo pipefail
[ $# -gt 0 ] || { echo "usage: wait-jobs.sh ISSUE_NUMBER..."; exit 2; }
POLL_SECONDS=${POLL_SECONDS:-60}

status() {
  gh issue view "$1" --json labels,state --jq '
    ([.labels[].name | select(startswith("job:"))] | first // "no job label")
    + (if .state == "CLOSED" then " (closed)" else "" end)' 2>/dev/null
}

pending="$*"
while [ -n "$pending" ]; do
  next=""
  for n in $pending; do
    case "$(status "$n")" in
      job:ready*|job:working*|"") next="$next $n" ;; # "" = gh hiccup, ask again
    esac
  done
  pending=$(echo $next)
  [ -n "$pending" ] && sleep "$POLL_SECONDS"
done

for n in "$@"; do
  echo "=== #$n $(gh issue view "$n" --json title --jq .title): $(status "$n")"
  gh issue view "$n" --json comments --jq '
    [.comments[] | select(.body | contains("<!-- collab:end -->"))] | last | .body // "(no report)"' \
    | sed '/<!-- collab:end -->/d' | head -c 6000
  echo
done
