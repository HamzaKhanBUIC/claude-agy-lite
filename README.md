# claude-agy-lite

Claude Code (Opus) as the orchestrator, Google Antigravity CLI (`agy`) workers on Gemini 3.8 Flash as sub-agents. Claude plans, writes briefs, runs workers, and verifies their output. This is the version tuned for an **8 GB RAM / 256 GB SSD Windows laptop**: at most 2 workers at once.

## 1. Install the tools (once)

Open **PowerShell** and run:

```powershell
winget install Microsoft.PowerShell
```
```powershell
winget install Git.Git
```
```powershell
winget install OpenJS.NodeJS.LTS
```
```powershell
npm install -g @anthropic-ai/claude-code
```
```powershell
irm https://antigravity.google/cli/install.ps1 | iex
```

Close and reopen the terminal so the new commands are on PATH. Then sign in to both, once each:

```powershell
claude
```
```powershell
agy
```

`agy` opens a browser for Google sign-in. Close the terminal once it shows you are signed in.

## 2. Give Windows enough virtual memory

Each agy worker uses about 1.5 GB of **commit memory** (RAM + page file). With 8 GB of RAM and the default page file, two workers plus Claude Code and a browser will crash with error 1455.

1. Press `Win + R`, type `SystemPropertiesPerformance`, press Enter.
2. **Advanced** tab, **Virtual memory**, **Change...**
3. Untick **Automatically manage**, pick `C:`, choose **Custom size**: initial `16384`, maximum `20480` (MB).
4. **Set**, **OK**, restart the laptop.

This uses about 16-20 GB of the SSD.

## 3. Install this setup

Clone the repository and run the installer (sign in with `gh auth login` first if using GitHub CLI):

```powershell
winget install GitHub.cli
```
```powershell
gh auth login
```
```powershell
gh repo clone HamzaKhanBUIC/claude-agy-lite "$HOME\claude-agy-lite"
```
```powershell
pwsh -File "$HOME\claude-agy-lite\install.ps1" -WithClaudeMd
```

The installer links `~/.claude/skills/agy` to this repo, adds a one-line rule to `~/.claude/CLAUDE.md` so Claude uses workers by default, and runs `doctor`. Check its output:
- every `tier ... [ok]`
- commit limit of 16 GB or more
- room for at least 1 worker

Restart Claude Code afterwards.

## 4. Smoke test

In any folder, start `claude` and type:

```
/agy have a fast read-only worker list the files in this folder and summarise what the project is
```

Claude should start a worker and report back with a `state=done` result. To see the job table yourself:

```powershell
& "$HOME\.claude\skills\agy\scripts\agyjob.ps1" status
```

## Hackathon-day checklist

1. Close Chrome tabs you don't need, the Antigravity IDE, Google Drive sync, and game launchers. Memory is the limit.
2. Run `doctor` and check there's room for 2 workers:
   ```powershell
   & "$HOME\.claude\skills\agy\scripts\agyjob.ps1" doctor
   ```
3. Create the project folder, `git init`, and commit once early. Worktree workers start from the last commit.
4. Tell Claude the goal and say "use agy workers". Claude splits the work. On this laptop that is usually 1 edit worker + 1 read worker at a time, with Claude doing the hard part itself.
5. Commit after each verified piece, so a bad worker run is easy to undo.

## How it is laid out

| Path | What |
|---|---|
| `agy/SKILL.md` | The rules Claude follows: when to delegate, model tiers, isolation, brief template, verification, failure handling |
| `agy/scripts/agyjob.ps1` | Launcher: `run`, `status`, `result`, `cancel`, `diff`, `apply`, `drop`, `doctor` |
| `agy/config.json` | `maxParallel`, memory guard, timeouts, model tiers, fallback model |
| `agy/schema/result.schema.json` | JSON shape every worker returns |
| `install.ps1` | Links the skill into `~/.claude/skills` |

Jobs, logs and worktrees go to `%LOCALAPPDATA%\agy-jobs\`.

## Model tiers

| Tier | Model | Used for |
|---|---|---|
| `fast` | gemini-3.8-flash-low | lookups, summaries, small edits |
| `medium` | gemini-3.8-flash-medium | routine single-file work |
| `default` | gemini-3.8-flash-high | most jobs |
| `deep` | gemini-4-argon-medium | hard bugs, multi-file design; also the fallback when Flash runs out of quota |
| `max` | gemini-4-argon-high | the hardest delegated piece |

## Troubleshooting

| Symptom | Fix |
|---|---|
| Job ends `oom` / "error 1455" | Not enough commit memory. Close apps, or raise the page file (step 2). |
| Job sits `queued` | A slot is busy or free memory is under `minFreeCommitGB`. It starts on its own when there is room. |
| `doctor` lists no models | agy is not signed in. Run `agy` once in a terminal. |
| Job ends `quota` | That model's quota is used up. It already retried on Argon; switch tier or let Claude do it. |
| Job ends `hung` | agy never returned and was killed. Rerun once; if it repeats, run `doctor`. |
| `-Worktree` error "no commits" | Commit once in the project first. |
| `install.ps1` says the skill already exists | Another copy of the skill is installed. Remove `~/.claude/skills/agy` first. |
