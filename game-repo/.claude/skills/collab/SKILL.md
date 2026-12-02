---
name: collab
description: Hand work to a teammate's Claude through this repo's GitHub job queue, then follow it to a merged PR. Use when the user says to send, queue, delegate or hand off work to their teammate or "the worker", asks what the worker is doing or whether jobs are finished, wants to answer a blocked job, or invokes /collab.
---

# Collab job queue

Jobs are GitHub issues in this repo. A worker script on a teammate's PC picks up issues
labelled `job:ready`, runs a headless Claude on each one in its own worktree on branch
`job/<number>` (several jobs at once), opens a PR, and posts a report on the issue.

| Label | Meaning |
|---|---|
| `job:ready` | queued |
| `job:working` | a worker claimed it |
| `job:done` | finished; report + PR link on the issue |
| `job:blocked` | the worker asked a question (its report starts with `BLOCKED:`) |
| `job:failed` | the run broke (timeout, error); see the comment |
| `for:<worker>` | optional: only the worker with that name takes it |

You are the orchestrator. You plan, write jobs, review results and merge. The worker's Claude
starts cold and only sees the issue thread plus the repo, so the issue has to carry everything.

## 1. Split the work
- One job per piece of work that can be built and reviewed on its own. Jobs run in parallel
  on separate branches, so **two open jobs must not edit the same files**; if they would,
  make it one job, or queue the second only after the first is merged.
- A big job is fine: the worker orchestrates its own subagents inside it. Prefer one rich job
  over five tiny ones that all touch the same scripts.
- Tiny fixes the user is about to check in Studio anyway: do them here, not as a job.

## 2. Write the job
Write the body to a temp file, then create the issue:

```bash
gh label create job:ready --color 0E8A16 --force >/dev/null   # first time only
gh issue create --title "<short imperative title>" --label job:ready --body-file <file>
# add  --label for:<worker>  to route it to one worker
```

Body template (fill every section; say "none" rather than leaving one out):

```markdown
## Task
What to build or fix, and why (the player-facing goal).

## Done when
- Concrete, checkable outcomes (checks pass, a value, a behaviour in Play mode).

## Context
Files and folders to start from, related systems, links to earlier jobs/PRs.

## Decisions to honour
The user's choices, quoted, e.g. "cosmetic only, NO stat bonus".

## Out of scope
What not to touch.

Base: <branch to start from; leave empty for the default branch>
```

Tell the user the issue number(s) and link(s) you created.

## 3. Wait for results
Start one background wait for all the jobs you just queued (don't poll by hand):

```bash
bash .claude/skills/collab/wait-jobs.sh 12 13 14     # with run_in_background
```

It exits when none of them is `ready` or `working` and prints each status and report.
Meanwhile, `gh issue list --label job:working` shows what's running.

## 4. Act on the results
- **done**: read the report and the diff (`gh pr diff <pr>`, `gh pr checks <pr>`). Tell the
  user what changed and what the report says to check in Studio. Merge only when the user says
  so (`gh pr merge <pr> --squash --delete-branch`); merging closes the issue.
- **needs changes / blocked**: post the feedback or the answer as a comment on the **issue**
  (not the PR), then put it back in the queue. The worker continues on the same branch and
  reads the whole thread, so write only what's new:
  ```bash
  gh issue comment <n> --body-file <file>
  gh issue edit <n> --remove-label job:done --remove-label job:blocked --add-label job:ready
  ```
- **failed**: read the comment. A timeout or crash usually means the job was too big or
  unclear; tighten it and re-queue, or split it.
- If a question only the user can answer comes up, ask the user; don't guess.

## Cancel
Before it's claimed: `gh issue close <n>`. Once it's running, ask the user to tell the
teammate; the worker can't be cancelled from here.
