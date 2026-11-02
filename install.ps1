# Installs the agy skill for every Claude Code project by linking
# ~/.claude/skills/agy to this repo's agy folder (a junction, so edits here go live).
# -WithClaudeMd also adds a one-line "use agy workers" rule to ~/.claude/CLAUDE.md.
param([switch]$WithClaudeMd)
$ErrorActionPreference = 'Stop'
$src = Join-Path $PSScriptRoot 'agy'
$skills = Join-Path $HOME '.claude\skills'
$dst = Join-Path $skills 'agy'
New-Item -ItemType Directory -Force $skills | Out-Null

if (Test-Path $dst) {
    $item = Get-Item $dst -Force
    if ($item.LinkType -eq 'Junction' -and $item.Target -contains $src) { Write-Output "Already installed: $dst -> $src" }
    else { throw "$dst already exists and is not this repo's junction. Move it away first." }
} else {
    New-Item -ItemType Junction -Path $dst -Target $src | Out-Null
    Write-Output "Installed: $dst -> $src"
}

if ($WithClaudeMd) {
    $md = Join-Path $HOME '.claude\CLAUDE.md'
    $rule = '- Antigravity workers: for bulk, mechanical, research, or parallelizable work, use the `agy` skill to run Gemini 3.8 Flash workers, then verify their output. Keep small, subtle, or irreversible work yourself.'
    if ((Test-Path $md) -and (Select-String -Path $md -SimpleMatch 'Antigravity workers' -Quiet)) { Write-Output "CLAUDE.md already has the agy rule." }
    else { Add-Content -Path $md -Value $rule -Encoding utf8; Write-Output "Added the agy rule to $md" }
}

if (-not (Get-Command agy -ErrorAction SilentlyContinue)) {
    Write-Output 'agy not found. Install it: irm https://antigravity.google/cli/install.ps1 | iex   then run `agy` once to sign in.'
} else {
    & (Join-Path $src 'scripts\agyjob.ps1') doctor
}
