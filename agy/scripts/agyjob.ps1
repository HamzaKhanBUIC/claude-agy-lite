<#
.SYNOPSIS
  Run and track Antigravity CLI (agy) worker jobs for a Claude Code orchestrator.

.DESCRIPTION
  run     Run one worker to completion (blocking). Call it in the background and you are
          notified when it exits. Waits for a free slot when maxParallel or memory is hit.
  status  Table of recent jobs, running count, free memory and token totals.
  result  Print a finished job's result (-Raw for agy's full JSON).
  cancel  Kill a running job and its child processes.
  diff    Show changes a -Worktree job made.
  apply   Apply a -Worktree job's changes onto the original repo's working tree.
  drop    Remove a -Worktree job's worktree and branch.
  doctor  Check agy, sign-in, models and memory.

.EXAMPLE
  agyjob.ps1 run -Name api-tests -Mode edit -Worktree -PromptFile brief.md
.EXAMPLE
  agyjob.ps1 run -Name dep-audit -Mode read -Model fast -Prompt "List outdated deps in package.json"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory)]
    [ValidateSet('run', 'status', 'result', 'cancel', 'diff', 'apply', 'drop', 'doctor')]
    [string]$Command,
    [Parameter(Position = 1)][string]$Id,
    [string]$Name = 'job',
    [string]$Prompt,
    [string]$PromptFile,
    [ValidateSet('read', 'edit')][string]$Mode = 'read',
    [string]$Model,
    [string]$Dir = (Get-Location).Path,
    [switch]$Worktree,
    [int]$TimeoutSec,
    [string[]]$AddDir = @(),
    [switch]$NoFallback,
    [switch]$Raw,
    [switch]$All
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
$Config = Get-Content (Join-Path $Root 'config.json') -Raw | ConvertFrom-Json
$JobsDir = [Environment]::ExpandEnvironmentVariables($Config.jobsDir)
$SchemaPath = Join-Path $Root 'schema\result.schema.json'
New-Item -ItemType Directory -Force $JobsDir | Out-Null

# ---------- helpers ----------

function Get-FreeCommitGB { [math]::Round((Get-CimInstance Win32_OperatingSystem).FreeVirtualMemory / 1MB, 2) }

function Get-AgyPath {
    $cmd = Get-Command agy -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
    if (Test-Path $fallback) { return $fallback }
    throw 'agy not found. Install: irm https://antigravity.google/cli/install.ps1 | iex'
}

function Resolve-Model([string]$m) {
    if (-not $m) { $m = 'default' }
    $tier = $Config.models.PSObject.Properties[$m]
    if ($tier) { return $tier.Value }
    # agy silently ignores unknown --model values, so check ids against the cached `agy models` list.
    $cache = Join-Path $JobsDir 'models.txt'
    if ((Test-Path $cache) -and -not ((Get-Content $cache) -contains $m)) {
        throw "Unknown model '$m'. Tiers: $($Config.models.PSObject.Properties.Name -join ', '). Ids: $((Get-Content $cache) -join ', ')"
    }
    return $m
}

function Get-JobDir([string]$id) { Join-Path $JobsDir $id }

function Read-Meta([string]$id) { Get-Content (Join-Path (Get-JobDir $id) 'meta.json') -Raw | ConvertFrom-Json }

function Save-Meta($meta) {
    $meta | ConvertTo-Json -Depth 6 | Set-Content (Join-Path (Get-JobDir $meta.id) 'meta.json') -Encoding utf8
}

function Get-AllJobs {
    Get-ChildItem $JobsDir -Directory | Where-Object Name -ne 'wt' | ForEach-Object {
        $m = Join-Path $_.FullName 'meta.json'
        if (Test-Path $m) { Get-Content $m -Raw | ConvertFrom-Json }
    }
}

function Test-Alive($meta) {
    if (-not $meta.pid) { return $false }
    $p = Get-Process -Id $meta.pid -ErrorAction SilentlyContinue
    return [bool]($p -and $p.ProcessName -like 'agy*')
}

function Resolve-JobId([string]$prefix) {
    if (-not $prefix) { throw 'Give a job id (a unique prefix is enough).' }
    $hits = @(Get-ChildItem $JobsDir -Directory | Where-Object { $_.Name -like "$prefix*" -and $_.Name -ne 'wt' })
    if ($hits.Count -eq 0) { throw "No job matching '$prefix'." }
    if ($hits.Count -gt 1) { throw "Ambiguous id '$prefix': $($hits.Name -join ', ')" }
    return $hits[0].Name
}

function Format-Result($meta) {
    $lines = @("[agy] $($meta.id)  state=$($meta.state)  model=$($meta.model)  mode=$($meta.mode)  $($meta.secs)s  tokens=$($meta.tokens)")
    if ($meta.worktree) { $lines += "worktree: $($meta.worktree)  (branch $($meta.branch))" }
    $resPath = Join-Path (Get-JobDir $meta.id) 'result.json'
    $res = $null
    if (Test-Path $resPath) { try { $res = Get-Content $resPath -Raw | ConvertFrom-Json } catch {} }
    $so = if ($res) { $res.structured_output } else { $null }
    if ($so) {
        $lines += "status: $($so.status)"
        $lines += "summary: $($so.summary)"
        if ($so.files_changed) { $lines += "files_changed: $($so.files_changed -join '; ')" }
        if ($so.commands_run) { $lines += "commands_run: $($so.commands_run -join '; ')" }
        if ($so.notes) { $lines += "notes: $($so.notes)" }
        if ($so.report) {
            $r = [string]$so.report
            if ($r.Length -gt $Config.maxReportChars) { $r = $r.Substring(0, $Config.maxReportChars) + "`n...[truncated; full text in $resPath]" }
            $lines += 'report:'; $lines += $r
        }
    } elseif ($res -and $res.response) {
        $r = [string]$res.response
        if ($r.Length -gt $Config.maxReportChars) { $r = $r.Substring(0, $Config.maxReportChars) + "`n...[truncated]" }
        $lines += 'response:'; $lines += $r
    }
    if ($meta.error) { $lines += "error: $($meta.error)" }
    $lines += "files: $(Get-JobDir $meta.id)"
    $lines -join "`n"
}

# ---------- run ----------

function Invoke-AgyAttempt($meta, [string]$modelId, [string]$cwd, [string]$jobDir, [System.Threading.Mutex]$slot) {
    $agyLog = Join-Path $jobDir 'agy.log'
    $agyArgs = @('-p', $meta.prompt, '--model', $modelId, '--output-format', 'json',
        '--print-timeout', "$($meta.timeoutSec)s", '--log-file', $agyLog, '--json-schema', $SchemaPath)
    if ($meta.mode -eq 'read') { $agyArgs += '--mode', 'plan', '--sandbox' } else { $agyArgs += '--mode', 'accept-edits' }
    foreach ($d in $meta.addDirs) { $agyArgs += '--add-dir', $d }

    $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-AgyPath))
    foreach ($a in $agyArgs) { $psi.ArgumentList.Add([string]$a) }
    $psi.WorkingDirectory = $cwd
    $psi.UseShellExecute = $false
    # agy blocks forever on an open stdin pipe, so redirect it and close it right away.
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Close()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $meta.pid = $proc.Id; $meta.state = 'running'; $meta.model = $modelId
    Save-Meta $meta

    # Hold the slot lock through start-up so the next job sees this one's memory use.
    if ($slot) {
        $proc.WaitForExit($Config.warmupSec * 1000) | Out-Null
        $slot.ReleaseMutex()
    }

    $hung = -not $proc.WaitForExit(($meta.timeoutSec + $Config.hangGraceSec) * 1000)
    if ($hung) { & taskkill /T /F /PID $proc.Id *> $null }
    # agy's engine child can hold stdout open after agy exits; don't wait on it forever.
    $out = if ($outTask.Wait(15000)) { $outTask.Result } else { '' }
    $err = if ($errTask.Wait(5000)) { $errTask.Result } else { '' }
    $secs = [math]::Round($sw.Elapsed.TotalSeconds)

    Set-Content (Join-Path $jobDir 'result.json') $out -Encoding utf8
    if ($err) { Set-Content (Join-Path $jobDir 'stderr.txt') $err -Encoding utf8 }

    $res = $null; try { $res = $out | ConvertFrom-Json } catch {}
    $logText = if (Test-Path $agyLog) { Get-Content $agyLog -Raw } else { '' }
    $evidence = "$err`n$logText"
    $state =
        if ($hung) { 'hung' }
        elseif ($res -and $res.status -eq 'SUCCESS') { 'done' }
        elseif ($evidence -match 'errno=1455|fatal error: out of memory') { 'oom' }
        elseif ($evidence -match '(?i)resource[_ ]exhausted|\b429\b|quota') { 'quota' }
        elseif ($secs -ge $meta.timeoutSec - 5) { 'timeout' }
        else { 'failed' }

    [pscustomobject]@{
        state = $state; secs = $secs; exit = $proc.ExitCode
        tokens = if ($res -and $res.usage) { [int]$res.usage.total_tokens } else { 0 }
        conversationId = if ($res) { $res.conversation_id } else { $null }
        agyStatus = if ($res) { $res.status } else { $null }
    }
}

function Invoke-Run {
    if ($PromptFile) { $script:Prompt = Get-Content $PromptFile -Raw }
    if (-not $Prompt) { throw 'Give -Prompt or -PromptFile.' }
    if ($Prompt.Length -gt 30000) {
        throw "Brief is $($Prompt.Length) chars; Windows caps a command line near 32k. Put bulk context in a file in the workspace and point the brief at it."
    }
    $modelId = Resolve-Model $Model
    $timeout = if ($TimeoutSec) { $TimeoutSec } else { $Config.defaultTimeoutSec }
    $repoDir = (Resolve-Path $Dir).Path
    $slug = ($Name -replace '[^A-Za-z0-9-]', '-').ToLower()
    $id = '{0}-{1}-{2}' -f (Get-Date -Format 'MMdd-HHmmss'), $slug, (Get-Random -Maximum 0xFFFF).ToString('x4')
    $jobDir = Get-JobDir $id
    New-Item -ItemType Directory -Force $jobDir | Out-Null
    Set-Content (Join-Path $jobDir 'prompt.txt') $Prompt -Encoding utf8

    $cwd = $repoDir; $wt = $null; $branch = $null
    if ($Worktree) {
        $top = git -C $repoDir rev-parse --show-toplevel 2>$null
        if ($LASTEXITCODE) { throw "-Worktree needs a git repo; $repoDir is not one." }
        git -C $top rev-parse --verify HEAD *> $null
        if ($LASTEXITCODE) { throw 'The repo has no commits yet. Commit once before using -Worktree.' }
        $repoDir = (Resolve-Path $top).Path
        $wt = Join-Path $JobsDir "wt\$id"; $branch = "agy/$id"
        git -C $repoDir worktree add -q -b $branch $wt HEAD
        if ($LASTEXITCODE) { throw "git worktree add failed for $wt" }
        $cwd = $wt
    }

    $meta = [pscustomobject]@{
        id = $id; name = $Name; state = 'queued'; mode = $Mode; model = $modelId
        dir = $repoDir; cwd = $cwd; worktree = $wt; branch = $branch
        timeoutSec = $timeout; addDirs = @($AddDir | ForEach-Object { (Resolve-Path $_).Path })
        prompt = $Prompt; pid = $null; attempts = @(); tokens = 0; secs = 0
        started = (Get-Date).ToString('o'); finished = $null; conversationId = $null; error = $null
    }
    Save-Meta $meta

    # Wait for a slot: below maxParallel and enough free commit memory (each agy uses ~1.5 GB).
    $slot = [System.Threading.Mutex]::new($false, 'Local\agyjob-slot')
    $deadline = (Get-Date).AddSeconds($Config.slotWaitSec)
    $haveSlot = $false
    while (-not $haveSlot) {
        $locked = $false
        try { $locked = $slot.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $locked = $true }
        if ($locked) {
            $running = @(Get-AllJobs | Where-Object { $_.id -ne $id -and $_.state -eq 'running' -and (Test-Alive $_) }).Count
            $free = Get-FreeCommitGB
            if ($running -lt $Config.maxParallel -and $free -ge $Config.minFreeCommitGB) { $haveSlot = $true; break }
            $slot.ReleaseMutex()
        }
        if ((Get-Date) -gt $deadline) {
            $meta.state = 'no-slot'; $meta.error = "No slot after $($Config.slotWaitSec)s ($running running, $free GB free commit; need $($Config.minFreeCommitGB) GB)."
            Save-Meta $meta; Write-Output (Format-Result $meta); exit 3
        }
        Start-Sleep -Seconds 5
    }

    $models = @($modelId)
    if (-not $NoFallback -and $Config.fallbackModel -and $Config.fallbackModel -ne $modelId) { $models += $Config.fallbackModel }
    $totalTokens = 0; $totalSecs = 0; $final = $null
    for ($i = 0; $i -lt $models.Count; $i++) {
        $attempt = Invoke-AgyAttempt $meta $models[$i] $cwd $jobDir ($(if ($i -eq 0) { $slot } else { $null }))
        $totalTokens += $attempt.tokens; $totalSecs += $attempt.secs
        $meta.attempts += [pscustomobject]@{ model = $models[$i]; state = $attempt.state; secs = $attempt.secs; tokens = $attempt.tokens }
        $final = $attempt
        # Only fall back when the model looks out of quota; a real failure or a long
        # edit job that timed out mid-work should come back to the orchestrator as is.
        $retry = $attempt.state -eq 'quota' -or ($attempt.state -eq 'timeout' -and $meta.mode -eq 'read')
        if (-not $retry) { break }
    }

    $latest = Read-Meta $id   # cancel may have run meanwhile
    $meta.state = if ($latest.state -eq 'cancelled') { 'cancelled' } else { $final.state }
    $meta.tokens = $totalTokens; $meta.secs = $totalSecs; $meta.conversationId = $final.conversationId
    $meta.finished = (Get-Date).ToString('o')
    if ($meta.state -ne 'done') { $meta.error = "agy exit=$($final.exit) status=$($final.agyStatus); see agy.log / stderr.txt" }
    Save-Meta $meta
    Write-Output (Format-Result $meta)
    if ($meta.state -ne 'done') { exit 1 }
}

# ---------- other commands ----------

function Show-Status {
    $jobs = @(Get-AllJobs | Sort-Object started -Descending)
    foreach ($j in $jobs) { if ($j.state -eq 'running' -and -not (Test-Alive $j)) { $j.state = 'lost' } }
    $shown = if ($All) { $jobs } else { $jobs | Select-Object -First 15 }
    $shown | Format-Table -AutoSize @(
        @{ n = 'id'; e = { $_.id } }, @{ n = 'state'; e = { $_.state } }, @{ n = 'mode'; e = { $_.mode } },
        @{ n = 'model'; e = { $_.model } }, @{ n = 'secs'; e = { $_.secs } }, @{ n = 'tokens'; e = { $_.tokens } },
        @{ n = 'where'; e = { if ($_.worktree) { "wt:$($_.branch)" } else { $_.cwd } } }
    ) | Out-String -Width 220 | Write-Output
    $running = @($jobs | Where-Object state -eq 'running').Count
    Write-Output ("running {0}/{1} | free commit {2} GB (need {3} GB per new worker)" -f $running, $Config.maxParallel, (Get-FreeCommitGB), $Config.minFreeCommitGB)
    $today = (Get-Date).Date
    $byModel = $jobs | Where-Object { ([datetime]$_.started).Date -eq $today } | Group-Object model
    foreach ($g in $byModel) { Write-Output ("today {0}: {1} jobs, {2:N0} tokens" -f $g.Name, $g.Count, ($g.Group | Measure-Object tokens -Sum).Sum) }
}

function Get-WorktreeMeta {
    $meta = Read-Meta (Resolve-JobId $Id)
    if (-not $meta.worktree) { throw "Job $($meta.id) did not run in a worktree." }
    if (-not (Test-Path $meta.worktree)) { throw "Worktree $($meta.worktree) is gone (already dropped?)." }
    $meta
}

switch ($Command) {
    'run' { Invoke-Run }
    'status' { Show-Status }
    'result' {
        $jid = Resolve-JobId $Id
        if ($Raw) { Get-Content (Join-Path (Get-JobDir $jid) 'result.json') -Raw } else { Format-Result (Read-Meta $jid) }
    }
    'cancel' {
        $meta = Read-Meta (Resolve-JobId $Id)
        if (Test-Alive $meta) { & taskkill /T /F /PID $meta.pid *> $null }
        $meta.state = 'cancelled'; Save-Meta $meta
        Write-Output "cancelled $($meta.id)"
    }
    'diff' {
        $meta = Get-WorktreeMeta
        git -C $meta.worktree add -A -N   # intent-to-add so new files show in the diff
        git -C $meta.worktree status --short
        git -C $meta.worktree --no-pager diff HEAD --stat
        if ($Raw) { git -C $meta.worktree --no-pager diff HEAD }
    }
    'apply' {
        $meta = Get-WorktreeMeta
        $patch = Join-Path (Get-JobDir $meta.id) 'changes.patch'
        git -C $meta.worktree add -A
        git -C $meta.worktree diff --cached --binary HEAD --output=$patch
        if ((Get-Item $patch).Length -eq 0) { Write-Output 'No changes to apply.'; return }
        git -C $meta.dir apply --whitespace=nowarn $patch
        if ($LASTEXITCODE) { throw "Patch did not apply cleanly onto $($meta.dir). It is saved at $patch; merge branch $($meta.branch) by hand." }
        Write-Output "Applied $($meta.id) onto $($meta.dir). Review with: git -C `"$($meta.dir)`" diff"
    }
    'drop' {
        $meta = Get-WorktreeMeta
        git -C $meta.dir worktree remove --force $meta.worktree
        git -C $meta.dir branch -D $meta.branch *> $null
        Write-Output "Dropped worktree and branch $($meta.branch)"
    }
    'doctor' {
        $agy = Get-AgyPath
        Write-Output "agy: $agy ($(& $agy --version 2>&1 | Select-Object -First 1))"
        $models = & $agy models 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -match "^\S+\t" } | ForEach-Object { ($_ -split "`t")[0] }
        if ($models) { $models | Set-Content (Join-Path $JobsDir 'models.txt'); Write-Output "models: $($models -join ', ')" }
        else { Write-Output 'models: none listed (not signed in? run `agy` once in a terminal)' }
        foreach ($p in $Config.models.PSObject.Properties) {
            $ok = if ($models -contains $p.Value) { 'ok' } else { 'MISSING' }
            Write-Output ("tier {0,-8} -> {1} [{2}]" -f $p.Name, $p.Value, $ok)
        }
        $os = Get-CimInstance Win32_OperatingSystem
        Write-Output ("RAM {0:N1} GB, commit limit (RAM + page file) {1:N1} GB; 16 GB+ recommended on an 8 GB machine" -f ($os.TotalVisibleMemorySize / 1MB), ($os.TotalVirtualMemorySize / 1MB))
        $free = Get-FreeCommitGB
        $fits = [math]::Floor($free / $Config.minFreeCommitGB)
        Write-Output "free commit memory: $free GB -> room for about $fits worker(s) now (maxParallel $($Config.maxParallel))"
        Write-Output "jobs dir: $JobsDir"
    }
}
