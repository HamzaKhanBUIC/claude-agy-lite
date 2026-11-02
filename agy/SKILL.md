---
name: agy
description: Orchestrate Google Antigravity CLI (agy) workers running Gemini as sub-agents. Claude plans, writes briefs, runs workers in parallel, and verifies; Gemini 3.8 Flash does the bulk work. Use when a task has independent pieces that can run at once (separate files, modules, research questions), for bulk or mechanical work (boilerplate, test generation, migrations, docs), for repo-wide reading or research that would flood Claude's context, or for a second-model review. Also use when the user says agy, Antigravity, Gemini workers, sub-agents, delegate, offload, or /agy.
---

# Antigravity workers (agy)

You are the orchestrator. Gemini workers do the bulk work; you keep the judgement: the plan, the briefs, the interfaces between pieces, the hard 20%, and verification. Every worker result is unverified until you check it.

Launcher: `"$HOME\.claude\skills\agy\scripts\agyjob.ps1"` (PowerShell 7). Settings live in `config.json` next to this file.

## This machine: 8 GB laptop, 256 GB SSD

- At most **2 workers** at once (`maxParallel` 2). Each agy uses ~1.5 GB of commit memory on top of Claude Code and the browser; `run` queues the rest.
- Spend the slots well: one edit worker plus one read worker is usually the best mix. Do small edits yourself instead of queueing them.
- Every git worktree is a full checkout, and in Node projects it needs its own `npm install` (minutes and disk). For short tasks, run one edit worker at a time in the project folder (no `-Worktree`) and keep the second slot for read jobs. Use `-Worktree` when two writers really must run at once.
- `drop` each worktree as soon as it is applied, to keep the SSD free.
- If a job ends `oom`, ask the user to close browser tabs or the Antigravity IDE before rerunning.

## When to delegate

Delegate when the work is **well specified and independent**:
- 2+ pieces that touch different files or modules and can run at the same time
- bulk or mechanical edits: scaffolding, boilerplate, CRUD, test generation, migrations, docs
- reading a lot to answer a narrow question: repo surveys, log digests, dependency audits, web research
- an independent review of a diff or plan from a different model family

Do it yourself when:
- it is small (a worker costs ~20-40 s of startup plus your verification time)
- it needs this conversation's context or a judgement call by the user
- it is the critical, subtle part (security logic, tricky algorithms, architecture)
- it is irreversible: deploys, pushes, deleting data, sending anything. Workers never do these.

Measured by others: delegation saves Claude tokens most on research and large tasks, but each task takes longer on the clock. Win time with **parallelism**, not by delegating everything.

## Pick the model

| Tier (`-Model`) | Model | Use for |
|---|---|---|
| `fast` | gemini-3.8-flash-low | lookups, summaries, small edits, quick checks |
| `medium` | gemini-3.8-flash-medium | routine single-file work |
| `default` | gemini-3.8-flash-high | **most jobs**: features, tests, reviews, research |
| `deep` | gemini-4-argon-medium | multi-file design work, hard bugs, when Flash failed once |
| `max` | gemini-4-argon-high | rarely; the hardest delegated piece |

Raw ids from `agy models` also work. Run `agyjob.ps1 doctor` once per session: it checks sign-in, refreshes the model list and shows how many workers fit in memory.

## Isolation: never let two writers touch the same files

| Job | Mode | Where it runs |
|---|---|---|
| read, research, review, audit | `-Mode read` (agy plan mode + sandbox: no writes, no shell) | the project folder; any number in parallel |
| write, while you or another worker also write | `-Mode edit -Worktree` | its own git worktree on branch `agy/<id>` |
| write, nobody else writing | `-Mode edit` | the project folder directly |

`-Worktree` starts from the last commit, so **commit first** (ask the user if committing is theirs to decide) or the worker won't see uncommitted changes. Write jobs can run shell commands (the user's agy settings allow them), so put "do not push, deploy, or delete anything outside the task" in every write brief.

## Write the brief

The worker knows nothing about this conversation. Write the brief to a file (in your scratchpad) and pass `-PromptFile`. Keep it under ~25k chars; point at files instead of pasting them. Include:

1. **Goal**: one concrete, bounded outcome.
2. **Context**: stack, where to look (paths, entry points), the project's rules file (CLAUDE.md / AGENTS.md) if it has one.
3. **Scope**: files it may change; files it must not touch; interfaces it must keep (function signatures, API shapes) so parallel pieces fit together.
4. **Done means**: the exact check to run (test command, build, lint) and that it must pass.
5. **Limits**: no git push, no deploys, no new dependencies unless named, no secrets.
6. **Report**: results come back as JSON (status, summary, files_changed, commands_run, report, notes). Say what goes in `report` (findings table, answer, etc.) and ask it to put anything unverified in `notes`.

Never put secrets, tokens or credentials in a brief.

## Run workers

Run each worker with the **PowerShell tool and `run_in_background: true`**. You are notified when it exits, so don't poll and don't sleep. Launch independent workers in the same message so they run in parallel.

```powershell
& "$HOME\.claude\skills\agy\scripts\agyjob.ps1" run -Name auth-tests -Mode edit -Worktree -Model default -Dir "<project>" -PromptFile "<scratchpad>\brief-auth-tests.md"
```

From Bash: `pwsh -NoProfile -File "$HOME/.claude/skills/agy/scripts/agyjob.ps1" run ...`

Options: `-TimeoutSec` (default 900; raise for big jobs), `-AddDir <path>` (give the worker extra folders), `-NoFallback` (don't retry on the fallback model).

`run` waits for a free slot when `maxParallel` workers are already running or free memory is under `minFreeCommitGB` (each agy uses ~1.5 GB of commit memory). Queued jobs show `queued` in status. While workers run, do your own part of the plan: the interfaces, the hard piece, or the next briefs.

Other commands (all take an id or a unique prefix):

```powershell
agyjob.ps1 status            # recent jobs, running count, free memory, tokens today per model
agyjob.ps1 result <id>       # the compact result again; -Raw for agy's full JSON
agyjob.ps1 cancel <id>
agyjob.ps1 diff <id>         # worktree jobs: what changed (-Raw for the full diff)
agyjob.ps1 apply <id>        # worktree jobs: apply the changes onto the original working tree
agyjob.ps1 drop <id>         # worktree jobs: remove the worktree and branch
```

## Verify, then integrate

For every finished job:
1. Read the result. `state` must be `done` and the worker's `status` should be `done`; treat `partial`/`blocked` as unfinished.
2. Read-only jobs: check facts that matter against the code yourself. Workers produce plausible-but-wrong findings too.
3. Write jobs: `diff` it, read the changed files, run the project's real check (tests, typecheck, build) in the worktree. A job that "succeeded" but fails the check is not done.
4. Integrate: `apply` (then run the checks again on the main tree), then `drop`. If two worktrees conflict, apply one, re-check, then apply the other or fix by hand.
5. Tell the user what workers did, what you verified, and what you fixed.

To fix a worker's mistake, write a short follow-up brief that names the exact problem; or fix it yourself if that's quicker.

## When a job fails

| state | meaning | do |
|---|---|---|
| `quota` | the model ran out of quota (it already retried once on `fallbackModel`) | switch tier, or do it yourself |
| `timeout` | hit `-TimeoutSec`; partial edits may exist | check `diff`; rerun with a bigger timeout or split the task |
| `hung` | agy never returned; killed after timeout + grace | rerun once; if it repeats, run `doctor` |
| `oom` | Windows ran out of commit memory (error 1455) | lower `maxParallel` or ask the user to close apps; rerun |
| `no-slot` | waited `slotWaitSec` with no free slot | wait for running jobs, then rerun |
| `failed` | anything else | read `agy.log` and `stderr.txt` in the job folder |

Note: agy hides some quota errors by retrying until its timeout, so a `timeout` with no output may also be quota.

## /agy <task>

When the user invokes `/agy` with a task: plan it, split it into independent pieces, show the split in one short list (which piece goes to which tier, which you keep), then run the workers and verify as above. Ask before starting only if the split involves committing, a new dependency, or anything hard to undo.
