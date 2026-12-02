# claudecollab

Two people, two Claude subscriptions, one shared GitHub repo. One person's Claude plans the
work and posts it as GitHub issues. A small script on the other person's PC picks the issues up
and runs a headless Claude on each one, several at a time. Each job ends as a PR plus a report
on the issue. Everything about a job (the ask, questions, feedback, results) stays in one issue
thread, so nothing gets lost in a chat.

```
 you + your Claude                    GitHub (shared private repo)               friend's PC
 ─────────────────                    ────────────────────────────               ───────────
 /collab: write job ──gh issue create──▶ issue #12  [job:ready]
                                                    ◀── every 60 s ─── collab-worker.sh
                                        [job:working] ◀── claim ───────┤
                                                                       ├─ worktree job/12
                                                                       │   claude -p (+ subagents)
                                        PR "…(job #12)" ◀── push ──────┤
                                        report comment, [job:done] ◀───┘
 wait-jobs.sh (background) ─────────────▶ sees job:done → your Claude reviews, you merge
```

- **Parallel:** up to `MAX_JOBS` jobs run at once, each in its own git worktree and branch,
  and each job's Claude can start its own subagents.
- **No idle cost:** while waiting, the worker only calls the GitHub API. Claude starts only
  when there's a job.
- **Follow-ups:** comment on the issue and set it back to `job:ready`. The worker continues
  on the same branch with the whole thread as context.
- **Either direction:** both of you can run a worker and both can orchestrate. A
  `for:<worker-name>` label sends a job to one specific worker.
- **Windows:** it runs in Git Bash, which comes with Git for Windows. Double-click
  `start-worker.cmd` to start it.

## What's in here

| Path | Goes where | What it is |
|---|---|---|
| `worker/` | the worker PC, anywhere (not inside the game repo) | the watcher script, its settings, the Windows launcher |
| `game-repo/.claude/skills/collab/` | the game repo, committed | the `/collab` skill your Claude uses to post jobs, wait and review |
| `game-repo/.github/ISSUE_TEMPLATE/claude-job.md` | the game repo, committed | a "Claude job" form, so a person can queue jobs on github.com too |

## Setup

### 1. The game repo (once, either of you)
Copy everything inside `game-repo/` into the root of the game repo, and add this line to the
game repo's `.gitattributes` (create the file if needed), so Windows checkouts don't break the
script:
```
*.sh text eol=lf
```
Commit and push. Both of you now have `/collab` in Claude Code inside the game repo.
The first time the worker starts, it creates the `job:*` labels.

### 2. The worker PC (your friend's Windows PC, or any PC)
Needs: [Git for Windows](https://git-scm.com/download/win),
[GitHub CLI](https://cli.github.com) (`winget install GitHub.cli`), Claude Code, and a clone of
the game repo.

1. Sign in, once:
   ```
   gh auth login
   claude
   ```
   Use your own GitHub and Claude accounts. Inside `claude`, run `/login` if it asks.
   For a worker that runs for days, `claude setup-token` gives a long-lived sign-in.
2. Put this `worker/` folder somewhere outside the game repo, e.g. `C:\collab\worker`.
3. Copy `worker.env.example` to `worker.env` and set `REPO_DIR`, `TRUSTED` (the GitHub
   usernames allowed to post jobs) and `WORKER_NAME`.
4. Optional: write `extra-prompt.md` next to it with house rules for every job, e.g.
   "Run `lune run tools/check` until it passes and `rojo build` each project."
   It's better to put rules like this in the game repo's `CLAUDE.md`, which jobs read too.
5. Double-click `start-worker.cmd` (Linux/macOS: `./collab-worker.sh`). Leave the window open.
   Set Windows not to sleep while it runs.

Do a test run first: queue a small job (for example "add a comment at the top of README") and
watch it go from `job:ready` to `job:working` to `job:done`.

### 3. The orchestrator (you)
Needs `gh` signed in and Claude Code in the game repo. Then just say what you want, e.g.
*"/collab send these three features to the worker"*. Your Claude writes the issues, waits in
the background and tells you when the reports and PRs are in. You merge.

Logs for each job are in `worker/logs/job-<n>.out` / `.err` on the worker PC.

## What jobs can and can't do
- Jobs can edit anything that's a file in the repo: Luau through Rojo, configs, docs, tests,
  scripts. They can also run your checks and builds (`lune`, `rojo build`).
- A headless job can't drive Roblox Studio. Each report lists what to check in Studio. If a
  job needs Studio, the person who has it open does that part.
- Jobs running at the same time must not edit the same files. `/collab` splits work with this
  in mind, but if you post jobs by hand, keep it in mind too.
- A job a worker has already started can't be cancelled from GitHub. The person at the worker
  PC closes the window. When the worker starts again, it puts unfinished jobs back in the
  queue.

## Safety and accounts
- Anything written in a job issue becomes instructions that Claude runs on the worker PC with
  `PERMISSION_MODE=auto`. Keep the repo private and keep `TRUSTED` limited to the two of you.
  Issues from anyone else are ignored.
- Each person uses only their own Claude login and their own `gh` login. Never share sign-ins
  or tokens, and never put one in the repo or its secrets.
- This is built for a project you both work on, where the friend chooses to have their Claude
  take on its jobs. Using it to run one person's unrelated work on the other person's
  subscription is what Anthropic's terms forbid ("make your Account available to anyone
  else").
