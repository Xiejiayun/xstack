<#
.SYNOPSIS
    Links local .agents/skills and .github/skills directories to the canonical root skills/ folder.
.DESCRIPTION
    Creates NTFS directory junctions on Windows (no Administrator or Developer Mode required)
    so OpenAI Codex, GitHub Copilot, and Antigravity can all discover skills from root skills/
    without duplicating files or relying on Git symlinks.
#>

[CmdletBinding()]
param(
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$skillsDir = Join-Path $repoRoot 'skills'

if (-not (Test-Path -LiteralPath $skillsDir -PathType Container)) {
    throw "Canonical skills directory not found: $skillsDir"
}

$targets = @(
    (Join-Path $repoRoot '.agents\skills'),
    (Join-Path $repoRoot '.github\skills')
)

foreach ($linkPath in $targets) {
    $parentDir = Split-Path -Path $linkPath -Parent
    if (-not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    if (Test-Path -LiteralPath $linkPath) {
        $item = Get-Item -LiteralPath $linkPath -Force
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            $currentTarget = ($item.Target | Select-Object -First 1)
            if ($currentTarget -and ([System.IO.Path]::GetFullPath($currentTarget).TrimEnd('\') -ieq [System.IO.Path]::GetFullPath($skillsDir).TrimEnd('\'))) {
                Write-Output "OK (already linked): $linkPath -> $skillsDir"
                continue
            }
            if ($Force) {
                [System.IO.Directory]::Delete($linkPath)
            }
            else {
                throw "Link '$linkPath' already points to '$currentTarget'. Re-run with -Force to replace it."
            }
        }
        else {
            throw "Path '$linkPath' already exists as a regular file or directory. Remove it manually before running this script."
        }
    }

    New-Item -ItemType Junction -Path $linkPath -Target $skillsDir | Out-Null
    Write-Output "Linked: $linkPath -> $skillsDir"
}
