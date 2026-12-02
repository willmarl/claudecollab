#!/usr/bin/env bash
# collab-worker: watches a GitHub repo's issues for jobs and runs each one with
# headless Claude Code in its own git worktree, several at a time.
#
# Linux/macOS: ./collab-worker.sh
# Windows:     double-click start-worker.cmd (runs this in Git Bash)
#
# Settings live in worker.env next to this file (copy worker.env.example).
# While idle it only calls the GitHub API, so it spends no Claude tokens.

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# Strip CRs so a worker.env saved by Notepad still works.
[ -f "$HERE/worker.env" ] && . <(tr -d '\r' < "$HERE/worker.env")

: "${REPO_DIR:?Set REPO_DIR in worker.env (path to your clone of the game repo)}"
: "${TRUSTED:?Set TRUSTED in worker.env (GitHub usernames allowed to post jobs)}"
WORKER_NAME=${WORKER_NAME:-$(hostname)}
MAX_JOBS=${MAX_JOBS:-2}
POLL_SECONDS=${POLL_SECONDS:-60}
JOB_TIMEOUT=${JOB_TIMEOUT:-4h}
MODEL=${MODEL:-opus}
EFFORT=${EFFORT:-high}
PERMISSION_MODE=${PERMISSION_MODE:-auto}
LIMIT_PAUSE_MINUTES=${LIMIT_PAUSE_MINUTES:-30}
CLAUDE_BIN=${CLAUDE_BIN:-claude}
REPO_DIR=$(cd "$REPO_DIR" && pwd) || exit 1
JOBS_DIR=${JOBS_DIR:-$(dirname "$REPO_DIR")/$(basename "$REPO_DIR")-jobs}
LOG_DIR=${LOG_DIR:-$HERE/logs}
EXTRA_PROMPT_FILE=${EXTRA_PROMPT_FILE:-$HERE/extra-prompt.md}
PAUSE_FILE=$LOG_DIR/.paused-until

# Without this, claude -p stops still-running subagents 10 minutes after the
# main agent's last turn and still exits 0.
export CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0
export GH_PROMPT_DISABLED=1

mkdir -p "$JOBS_DIR" "$LOG_DIR"
cd "$REPO_DIR" || exit 1

log() { echo "[$(date '+%H:%M:%S')] $*"; }

# "alice, Bob" -> ["alice","bob"] for jq
TRUSTED_JSON=$(echo "$TRUSTED" | tr 'A-Z' 'a-z' | tr -d ' ' | sed 's/,*$//; s/,/","/g; s/^/["/; s/$/"]/')

CLAIM_MARK="<!-- collab:claim worker="
END_MARK="<!-- collab:end -->"

# Worker name from the claim comment of the current round (the first claim
# after the last end marker), or empty if nobody has claimed this round.
current_claimer() {
  gh issue view "$1" --json comments --jq '
    (.comments | map(.body)) as $b
    | ([range(0; $b | length) | select($b[.] | contains("<!-- collab:end -->"))] | last // -1) as $e
    | [range($e + 1; $b | length) | select($b[.] | contains("<!-- collab:claim worker=")) | $b[.]]
    | first // ""' | sed -n 's/.*<!-- collab:claim worker=\([^ ]*\) -->.*/\1/p'
}

set_status() { # issue, new label
  gh issue edit "$1" --remove-label job:ready --remove-label job:working \
    --remove-label job:done --remove-label job:blocked --remove-label job:failed \
    --add-label "$2" >/dev/null 2>&1 \
  || gh issue edit "$1" --add-label "$2" >/dev/null
}

comment() { # issue, body (stdin)
  gh issue comment "$1" --body-file - >/dev/null
}

ensure_labels() {
  gh label create job:ready   --color 0E8A16 --description "Queued for a worker" --force >/dev/null
  gh label create job:working --color FBCA04 --description "A worker is on it" --force >/dev/null
  gh label create job:done    --color 5319E7 --description "Finished; see the PR/report" --force >/dev/null
  gh label create job:blocked --color D93F0B --description "Worker needs an answer" --force >/dev/null
  gh label create job:failed  --color B60205 --description "Run failed; see the comment" --force >/dev/null
}

# Ready issues by trusted authors, oldest first, that are unrouted or routed
# to this worker with a for:<name> label.
ready_jobs() {
  gh issue list --state open --label job:ready --limit 50 \
    --json number,author,labels,createdAt --jq "
    sort_by(.createdAt) | .[]
    | select(.author.login | ascii_downcase | IN($TRUSTED_JSON[]))
    | select([.labels[].name | select(startswith(\"for:\"))] as \$f
             | (\$f | length) == 0 or (\"for:$WORKER_NAME\" | IN(\$f[])))
    | .number"
}

# Re-queue jobs this worker had claimed when it last stopped.
recover_stale() {
  local n
  for n in $(gh issue list --state open --label job:working --limit 50 --json number --jq '.[].number'); do
    if [ "$(current_claimer "$n")" = "$WORKER_NAME" ]; then
      log "#$n was left running when this worker stopped; putting it back in the queue"
      printf '%s\n%s restarted before finishing this, so it went back in the queue.\n' \
        "$END_MARK" "$WORKER_NAME" | comment "$n"
      set_status "$n" job:ready
    fi
  done
}

claim() {
  local n=$1
  gh issue edit "$n" --remove-label job:ready --add-label job:working >/dev/null || return 1
  printf '%s%s -->\n🔧 **%s** picked this up at %s.\n' \
    "$CLAIM_MARK" "$WORKER_NAME" "$WORKER_NAME" "$(date '+%Y-%m-%d %H:%M %Z')" | comment "$n"
  sleep 5 # let a competing worker's claim land, then the first claim wins
  [ "$(current_claimer "$n")" = "$WORKER_NAME" ]
}

base_branch() { # issue body on stdin; "Base: <branch>" line, else the repo default
  local b
  b=$(sed -n 's/^[*_ ]*[Bb]ase[*_ ]*:[*_ ]*`\{0,1\}\([A-Za-z0-9._\/-]*\).*/\1/p' | head -1)
  if [ -z "$b" ]; then
    b=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
  fi
  echo "${b:-main}"
}

build_prompt() { # issue, branch
  local n=$1 branch=$2
  cat <<EOF
You are a worker Claude picking up job #$n from your team's GitHub job queue.
The job thread is below. Later comments are follow-ups or feedback and override earlier text.

<job>
$(gh issue view "$n" --json title,body,comments --jq '
  "# " + .title + "\n\n" + .body + "\n"
  + ([.comments[] | select(.body | contains("<!-- collab:claim ") | not)
      | "\n--- comment by " + .author.login + ":\n" + .body] | join("\n"))')
</job>

How to work:
- You are in a git worktree on branch $branch. Work only here. Follow the repo's CLAUDE.md.
- If this round has independent parts, be the orchestrator: read the shared context once, then
  start parallel subagents in ONE message (forks with worktree isolation where available),
  each owning named files so no two edit the same file. Merge their work into this worktree.
  Don't end your turn while a subagent is still running.
- Run the repo's checks and builds if it has them, and fix what fails.
- Commit your work on $branch, adding files by name. Don't push, open PRs or touch other
  branches; the runner pushes $branch and opens the PR after you finish.
- Never launch Roblox Studio or other GUI apps. List what needs checking in Studio instead.
- If you can't go on without an answer, make your reply start with "BLOCKED:" then the question.
- Your final reply is posted on the issue as the report: what changed (files), how you
  verified it, what to check in Studio, and any open questions.
EOF
  if [ -f "$EXTRA_PROMPT_FILE" ]; then echo; cat "$EXTRA_PROMPT_FILE"; fi
}

push_branch() { # worktree, branch
  local i
  for i in 1 2 3; do
    git -C "$1" push -q --force-with-lease -u origin "$2" 2>&1 && return 0
    sleep $((i * 5))
  done
  return 1
}

# Runs in the background, one per job. The worktree already exists.
run_job() {
  local n=$1 branch=$2 wt=$3 base=$4 start=$5
  local out="$LOG_DIR/job-$n.out" err="$LOG_DIR/job-$n.err" code report status pr ahead
  log "#$n running in $wt"

  ( cd "$wt" && build_prompt "$n" "$branch" | timeout "$JOB_TIMEOUT" "$CLAUDE_BIN" -p \
      --model "$MODEL" --effort "$EFFORT" --permission-mode "$PERMISSION_MODE" >"$out" 2>"$err" )
  code=$?
  report=$(head -c 60000 "$out")

  # Commit anything the agent left uncommitted so it isn't lost.
  if [ -n "$(git -C "$wt" status --porcelain)" ]; then
    git -C "$wt" add -A && git -C "$wt" commit -qm "job #$n: uncommitted changes left by the worker"
  fi
  ahead=$(git -C "$wt" rev-list --count "$start..HEAD" 2>/dev/null || echo 0)
  if [ "$ahead" -gt 0 ] && ! push_branch "$wt" "$branch"; then
    report="$report

⚠️ The push of \`$branch\` failed; the work is still in \`$wt\` on $WORKER_NAME."
  fi

  if grep -qiE "hit your .*limit|usage limit reached" "$out" "$err"; then
    echo $(( $(date +%s) + LIMIT_PAUSE_MINUTES * 60 )) > "$PAUSE_FILE"
    log "#$n hit the usage limit; re-queued, pausing $LIMIT_PAUSE_MINUTES min"
    printf '%s\n⏸️ %s hit its Claude usage limit, so this went back in the queue. Any work so far is on `%s`.\n' \
      "$END_MARK" "$WORKER_NAME" "$branch" | comment "$n"
    set_status "$n" job:ready
    return
  fi

  if [ "$code" -eq 124 ]; then
    status=job:failed; report="⏱️ Timed out after $JOB_TIMEOUT.

$report"
  elif grep -q "stopping them" "$out" "$err"; then
    status=job:failed; report="⚠️ Subagents were cut off before they finished.

$report"
  elif [ "$code" -ne 0 ]; then
    status=job:failed; report="❌ claude exited with code $code.

$report
\`\`\`
$(tail -c 3000 "$err")
\`\`\`"
  elif printf '%s' "$report" | grep -q '^BLOCKED:'; then
    status=job:blocked
  else
    status=job:done
  fi

  pr=""
  if [ "$ahead" -gt 0 ] || git -C "$wt" ls-remote -q --exit-code --heads origin "$branch" >/dev/null 2>&1; then
    pr=$(gh pr list --head "$branch" --state open --json url --jq '.[0].url // ""')
    if [ -z "$pr" ] && [ "$status" = job:done ]; then
      pr=$(printf 'Closes #%s\n\n%s\n' "$n" "$report" | gh pr create --head "$branch" --base "$base" \
        --title "$(gh issue view "$n" --json title --jq .title) (job #$n)" --body-file - 2>/dev/null | tail -1)
    fi
  fi

  {
    echo "$END_MARK"
    echo "**$WORKER_NAME** finished: \`$status\`${pr:+ · PR: $pr}"
    echo
    echo "$report"
  } | comment "$n"
  set_status "$n" "$status"
  log "#$n -> $status ${pr}"

  if [ "$status" = job:done ]; then
    git -C "$REPO_DIR" worktree remove --force "$wt" >/dev/null 2>&1
  fi
}

declare -A RUNNING=() # pid -> issue number

cleanup() {
  log "stopping; ${#RUNNING[@]} running job(s) will be re-queued on the next start"
  local pid
  for pid in "${!RUNNING[@]}"; do kill "$pid" 2>/dev/null; done
  exit 0
}
trap cleanup INT TERM

command -v gh >/dev/null || { echo "gh (GitHub CLI) is not installed"; exit 1; }
command -v "$CLAUDE_BIN" >/dev/null || { echo "claude not found; set CLAUDE_BIN in worker.env"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh is not signed in; run: gh auth login"; exit 1; }

ensure_labels
recover_stale
log "$WORKER_NAME watching $(gh repo view --json nameWithOwner --jq .nameWithOwner) (up to $MAX_JOBS jobs, poll ${POLL_SECONDS}s, Ctrl+C to stop)"

while true; do
  for pid in "${!RUNNING[@]}"; do
    kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; unset "RUNNING[$pid]"; }
  done

  if [ -f "$PAUSE_FILE" ] && [ "$(date +%s)" -lt "$(cat "$PAUSE_FILE")" ]; then
    sleep "$POLL_SECONDS"; continue
  fi

  free=$((MAX_JOBS - ${#RUNNING[@]}))
  if [ "$free" -gt 0 ]; then
    for n in $(ready_jobs 2>/dev/null); do
      [ "$free" -gt 0 ] || break
      case " ${RUNNING[*]-} " in *" $n "*) continue ;; esac
      claim "$n" || { log "#$n was claimed by another worker"; continue; }

      # Set up the worktree here, one at a time, so parallel git commands don't
      # fight over the repo's lock files.
      branch="job/$n"; wt="$JOBS_DIR/$n"
      base=$(gh issue view "$n" --json body --jq .body | base_branch)
      git fetch -q --prune origin
      if git rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null; then
        start="origin/$branch" # a follow-up round continues the same branch
      else
        start="origin/$base"
      fi
      git worktree remove --force "$wt" >/dev/null 2>&1; rm -rf "$wt"; git worktree prune
      if ! git worktree add -q -B "$branch" "$wt" "$start" 2>"$LOG_DIR/job-$n.err"; then
        { echo "$END_MARK"; echo "❌ **$WORKER_NAME** couldn't create a worktree from \`$start\`:"
          echo '```'; cat "$LOG_DIR/job-$n.err"; echo '```'; } | comment "$n"
        set_status "$n" job:failed
        continue
      fi
      start=$(git -C "$wt" rev-parse HEAD)

      run_job "$n" "$branch" "$wt" "$base" "$start" &
      RUNNING[$!]=$n
      free=$((free - 1))
    done
  fi
  sleep "$POLL_SECONDS"
done
