<#
.SYNOPSIS
    Git worktree + GitHub PR lifecycle helper for worktree-autopilot (PowerShell 5.1+ / 7+).

.DESCRIPTION
    Subcommands:
      preflight [-BaseBranch <branch>]
      start     -Branch <branch> [-BaseBranch <branch>]
      sync      -WorktreePath <path> [-BaseBranch <branch>]
      finish    -Pr <number|url> -WorktreePath <path> -Branch <branch> [-BaseBranch <branch>] [-Force]
      abort     -WorktreePath <path> -Branch <branch> [-BaseBranch <branch>] [-Force]
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('preflight', 'start', 'sync', 'finish', 'abort')]
    [string]$Action,

    [string]$Branch,
    [string]$BaseBranch,
    [string]$Pr,
    [string]$WorktreePath,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

function Fail([string]$Message) {
    Write-Error $Message
    exit 1
}

function Invoke-Cmd {
    param(
        [string]$Exe,
        [string[]]$CmdArgs,
        [switch]$AllowFailure
    )
    if ($Exe -eq 'gh' -and -not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Fail "GitHub CLI ('gh') is not installed or not in PATH. Install it and run 'gh auth login'."
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @CmdArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    $lines = @($out | ForEach-Object { "$_" })
    $text = ($lines -join "`n").Trim()
    if (-not $AllowFailure -and $code -ne 0) {
        Fail "$Exe $($CmdArgs -join ' ') failed (exit $code):`n$text"
    }
    return [PSCustomObject]@{ ExitCode = $code; Output = $text; Lines = $lines }
}

function Invoke-Git([string[]]$GitArgs, [switch]$AllowFailure) {
    Invoke-Cmd -Exe 'git' -CmdArgs $GitArgs -AllowFailure:$AllowFailure
}

function Invoke-Gh([string[]]$GhArgs, [switch]$AllowFailure) {
    Invoke-Cmd -Exe 'gh' -CmdArgs $GhArgs -AllowFailure:$AllowFailure
}

function Normalize-PathStr([string]$PathValue) {
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
    try {
        $full = if (Test-Path -LiteralPath $PathValue) {
            (Resolve-Path -LiteralPath $PathValue).Path
        } else {
            [System.IO.Path]::GetFullPath($PathValue)
        }
        return [System.IO.Path]::GetFullPath($full).TrimEnd('\', '/')
    }
    catch {
        return $PathValue.TrimEnd('\', '/')
    }
}

function Get-PrimaryRepoRoot {
    $inside = Invoke-Git @('rev-parse', '--is-inside-work-tree') -AllowFailure
    if ($inside.ExitCode -ne 0 -or $inside.Output -ne 'true') {
        Fail "Current directory is not inside a Git repository."
    }
    $wtList = Invoke-Git @('worktree', 'list', '--porcelain')
    foreach ($line in $wtList.Lines) {
        if ($line -match '^worktree\s+(.+)$') { return (Normalize-PathStr $Matches[1]) }
    }
    return (Normalize-PathStr (Invoke-Git @('rev-parse', '--show-toplevel')).Output)
}

function Get-GitCommonDir([string]$MainRoot) {
    $raw = (Invoke-Git @('-C', $MainRoot, 'rev-parse', '--git-common-dir')).Output
    if ([System.IO.Path]::IsPathRooted($raw)) { return (Normalize-PathStr $raw) }
    return (Normalize-PathStr (Join-Path $MainRoot $raw))
}

function Get-WorktreeEntries([string]$MainRoot) {
    $res = Invoke-Git @('-C', $MainRoot, 'worktree', 'list', '--porcelain')
    $entries = @()
    $cur = $null
    foreach ($line in $res.Lines) {
        if ($line -match '^worktree\s+(.+)$') {
            if ($null -ne $cur) { $entries += $cur }
            $cur = [PSCustomObject]@{ Path = Normalize-PathStr $Matches[1]; Branch = '' }
        }
        elseif ($null -ne $cur -and $line -match '^branch\s+refs/heads/(.+)$') {
            $cur.Branch = $Matches[1]
        }
    }
    if ($null -ne $cur) { $entries += $cur }
    return $entries
}

function Resolve-BaseBranch([string]$MainRoot, [string]$Requested) {
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return $Requested }

    $sym = Invoke-Git @('-C', $MainRoot, 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -AllowFailure
    if ($sym.ExitCode -eq 0 -and $sym.Output -match '^origin/(.+)$') { return $Matches[1] }

    foreach ($cand in @('main', 'master')) {
        if ((Invoke-Git @('-C', $MainRoot, 'show-ref', '--verify', '--quiet', "refs/remotes/origin/$cand") -AllowFailure).ExitCode -eq 0) {
            return $cand
        }
    }

    Push-Location $MainRoot
    try {
        $ghDefault = Invoke-Gh @('repo', 'view', '--json', 'defaultBranchRef', '-q', '.defaultBranchRef.name') -AllowFailure
        if ($ghDefault.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($ghDefault.Output)) {
            return $ghDefault.Output
        }
    }
    finally { Pop-Location }

    return 'main'
}

function Ensure-WorktreesExcluded([string]$MainRoot) {
    if ((Invoke-Git @('-C', $MainRoot, 'check-ignore', '-q', '.worktrees/') -AllowFailure).ExitCode -eq 0) {
        return $false
    }
    $infoDir = Join-Path (Get-GitCommonDir $MainRoot) 'info'
    $excludeFile = Join-Path $infoDir 'exclude'
    if (-not (Test-Path -LiteralPath $infoDir)) { New-Item -ItemType Directory -Path $infoDir -Force | Out-Null }
    $existing = if (Test-Path -LiteralPath $excludeFile) { Get-Content -LiteralPath $excludeFile -ErrorAction SilentlyContinue } else { @() }
    if ($existing -notcontains '.worktrees/' -and $existing -notcontains '.worktrees') {
        Add-Content -LiteralPath $excludeFile -Value '.worktrees/'
        return $true
    }
    return $false
}

function Assert-Preflight([string]$RequestedBase) {
    $mainRoot = Get-PrimaryRepoRoot
    $origin = Invoke-Git @('-C', $mainRoot, 'remote', 'get-url', 'origin') -AllowFailure
    if ($origin.ExitCode -ne 0) { Fail "Git remote 'origin' is not configured in $mainRoot." }

    $auth = Invoke-Gh @('auth', 'status') -AllowFailure
    if ($auth.ExitCode -ne 0) { Fail "GitHub CLI is not authenticated. Run 'gh auth login' first.`n$($auth.Output)" }

    $base = Resolve-BaseBranch $mainRoot $RequestedBase
    $addedExclude = Ensure-WorktreesExcluded $mainRoot
    $currentBranch = (Invoke-Git @('-C', $mainRoot, 'branch', '--show-current')).Output
    $dirty = (Invoke-Git @('-C', $mainRoot, 'status', '--porcelain')).Output

    return [PSCustomObject]@{
        MainRoot         = $mainRoot
        OriginUrl        = $origin.Output
        BaseBranch       = $base
        AddedExcludeRule = $addedExclude
        PrimaryBranch    = $currentBranch
        PrimaryDirty     = (-not [string]::IsNullOrWhiteSpace($dirty))
    }
}

function Get-DirSlug([string]$BranchName) {
    $slug = (($BranchName -replace '[^a-zA-Z0-9._-]+', '-') -replace '-{2,}', '-').Trim('-', '.')
    if ([string]::IsNullOrWhiteSpace($slug)) { Fail "Could not derive directory slug from '$BranchName'." }
    return $slug
}

function Test-GitPathExists([string]$RepoPath, [string]$GitRelPath) {
    $p = (Invoke-Git @('-C', $RepoPath, 'rev-parse', '--git-path', $GitRelPath)).Output
    $full = if ([System.IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $RepoPath $p }
    return (Test-Path -LiteralPath $full)
}

function Sync-LocalBaseSafely([string]$MainRoot, [string]$TargetBase) {
    $baseEntry = (Get-WorktreeEntries $MainRoot) | Where-Object { $_.Branch -eq $TargetBase } | Select-Object -First 1
    if ($null -ne $baseEntry) {
        $dirty = (Invoke-Git @('-C', $baseEntry.Path, 'status', '--porcelain')).Output
        if ([string]::IsNullOrWhiteSpace($dirty)) {
            $ff = Invoke-Git @('-C', $baseEntry.Path, 'merge', '--ff-only', "origin/$TargetBase") -AllowFailure
            if ($ff.ExitCode -ne 0) {
                Write-Warning "Could not fast-forward '$TargetBase' in $($baseEntry.Path) (diverged); continuing from origin/$TargetBase."
            }
        }
        else {
            Write-Warning "Worktree $($baseEntry.Path) on '$TargetBase' has uncommitted changes; skipping fast-forward."
        }
    }
    else {
        $ffRef = Invoke-Git @('-C', $MainRoot, 'fetch', 'origin', "${TargetBase}:${TargetBase}") -AllowFailure
        if ($ffRef.ExitCode -ne 0) {
            Write-Warning "Could not fast-forward local ref '$TargetBase'; continuing from origin/$TargetBase."
        }
    }
}

function Remove-RegisteredWorktree([string]$MainRoot, [string]$NormWt, [switch]$CheckUnmerged, [string]$BaseForAhead, [switch]$AllowForce) {
    $matched = (Get-WorktreeEntries $MainRoot) | Where-Object { $_.Path -ieq $NormWt } | Select-Object -First 1
    if ($null -eq $matched) {
        if (Test-Path -LiteralPath $NormWt) {
            Fail "Path '$NormWt' exists on disk but is not a registered Git worktree. Refusing to delete."
        }
        return $false
    }
    if ((Test-Path -LiteralPath $NormWt) -and (-not $AllowForce)) {
        $wtDirty = (Invoke-Git @('-C', $NormWt, 'status', '--porcelain')).Output
        if (-not [string]::IsNullOrWhiteSpace($wtDirty)) {
            Fail "Worktree '$NormWt' has uncommitted/untracked files:`n$wtDirty`nInspect them first, or re-run with -Force if disposable."
        }
        if ($CheckUnmerged) {
            $ahead = Invoke-Git @('-C', $NormWt, 'rev-list', '--count', "origin/${BaseForAhead}..HEAD") -AllowFailure
            if ($ahead.ExitCode -eq 0 -and [int]$ahead.Output -gt 0) {
                Fail "Branch has $($ahead.Output) unmerged commit(s) ahead of origin/$BaseForAhead. Re-run with -Force to discard."
            }
        }
    }
    $argsList = @('-C', $MainRoot, 'worktree', 'remove')
    if ($AllowForce) { $argsList += '--force' }
    $argsList += $NormWt
    Invoke-Git $argsList | Out-Null
    return $true
}

switch ($Action) {
    'preflight' {
        $info = Assert-Preflight $BaseBranch
        Write-Output "MAIN_ROOT=$($info.MainRoot)"
        Write-Output "ORIGIN_URL=$($info.OriginUrl)"
        Write-Output "BASE_BRANCH=$($info.BaseBranch)"
        Write-Output "PRIMARY_BRANCH=$($info.PrimaryBranch)"
        Write-Output "PRIMARY_DIRTY=$($info.PrimaryDirty.ToString().ToLowerInvariant())"
        Write-Output "WORKTREES_EXCLUDED_ADDED=$($info.AddedExcludeRule.ToString().ToLowerInvariant())"
    }

    'start' {
        if ([string]::IsNullOrWhiteSpace($Branch)) { Fail "Missing required parameter: -Branch" }

        $info = Assert-Preflight $BaseBranch
        $mainRoot = $info.MainRoot
        $base = $info.BaseBranch

        if ((Invoke-Git @('check-ref-format', '--branch', $Branch) -AllowFailure).ExitCode -ne 0) {
            Fail "Invalid Git branch name: '$Branch'"
        }
        if ($Branch -eq $base) { Fail "Feature branch must not equal base branch ('$base')." }

        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null
        if ((Invoke-Git @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure).ExitCode -eq 0) {
            Fail "Local branch '$Branch' already exists. Choose a unique suffix or delete it first."
        }

        $worktreesRoot = Join-Path $mainRoot '.worktrees'
        $targetPath = Join-Path $worktreesRoot (Get-DirSlug $Branch)
        if (Test-Path -LiteralPath $targetPath) { Fail "Target worktree directory already exists: $targetPath" }

        Invoke-Git @('-C', $mainRoot, 'fetch', 'origin', $base) | Out-Null
        if ((Invoke-Git @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/remotes/origin/$base") -AllowFailure).ExitCode -ne 0) {
            Fail "Remote branch 'origin/$base' does not exist."
        }

        Sync-LocalBaseSafely $mainRoot $base
        if (-not (Test-Path -LiteralPath $worktreesRoot)) { New-Item -ItemType Directory -Path $worktreesRoot -Force | Out-Null }

        Invoke-Git @('-C', $mainRoot, 'worktree', 'add', '-b', $Branch, $targetPath, "origin/$base") | Out-Null
        $wtHead = (Invoke-Git @('-C', $targetPath, 'rev-parse', '--short', 'HEAD')).Output
        $wtBranch = (Invoke-Git @('-C', $targetPath, 'branch', '--show-current')).Output
        if ($wtBranch -ne $Branch) { Fail "Worktree verification failed: expected '$Branch', got '$wtBranch'." }

        Write-Output "MAIN_ROOT=$mainRoot"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BRANCH=$Branch"
        Write-Output "WORKTREE_PATH=$(Normalize-PathStr $targetPath)"
        Write-Output "BASE_COMMIT=$wtHead"
    }

    'sync' {
        if ([string]::IsNullOrWhiteSpace($WorktreePath)) { Fail "Missing required parameter: -WorktreePath" }

        $mainRoot = Get-PrimaryRepoRoot
        $base = Resolve-BaseBranch $mainRoot $BaseBranch
        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) { Fail "Refusing to rebase primary repo root ($mainRoot)." }

        $matched = (Get-WorktreeEntries $mainRoot) | Where-Object { $_.Path -ieq $normWt } | Select-Object -First 1
        if ($null -eq $matched) { Fail "Path '$normWt' is not a registered Git worktree." }

        if ((Test-GitPathExists $normWt 'rebase-merge') -or (Test-GitPathExists $normWt 'rebase-apply')) {
            Fail "Worktree '$normWt' already has a rebase in progress. Resolve and run 'git rebase --continue' or 'git rebase --abort'."
        }

        $dirty = (Invoke-Git @('-C', $normWt, 'status', '--porcelain')).Output
        if (-not [string]::IsNullOrWhiteSpace($dirty)) {
            Fail "Worktree '$normWt' has uncommitted changes. Commit or clean them before syncing:`n$dirty"
        }

        Invoke-Git @('-C', $mainRoot, 'fetch', 'origin', $base) | Out-Null
        $behind = [int](Invoke-Git @('-C', $normWt, 'rev-list', '--count', "HEAD..origin/$base")).Output
        if ($behind -eq 0) {
            Write-Output "SYNC_STATUS=UP_TO_DATE"
            Write-Output "BASE_BRANCH=$base"
            Write-Output "HEAD_COMMIT=$((Invoke-Git @('-C', $normWt, 'rev-parse', '--short', 'HEAD')).Output)"
            Write-Output "CONFLICT_FILES="
            exit 0
        }

        $rebase = Invoke-Git @('-C', $normWt, '-c', 'merge.conflictStyle=diff3', 'rebase', "origin/$base") -AllowFailure
        if ($rebase.ExitCode -eq 0) {
            Write-Output "SYNC_STATUS=REBASED"
            Write-Output "BASE_BRANCH=$base"
            Write-Output "HEAD_COMMIT=$((Invoke-Git @('-C', $normWt, 'rev-parse', '--short', 'HEAD')).Output)"
            Write-Output "CONFLICT_FILES="
            exit 0
        }

        if ((Test-GitPathExists $normWt 'rebase-merge') -or (Test-GitPathExists $normWt 'rebase-apply')) {
            $conflicts = @((Invoke-Git @('-C', $normWt, 'diff', '--name-only', '--diff-filter=U') -AllowFailure).Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            Write-Output "SYNC_STATUS=CONFLICT"
            Write-Output "BASE_BRANCH=$base"
            Write-Output "CONFLICT_COUNT=$($conflicts.Count)"
            Write-Output "CONFLICT_FILES=$($conflicts -join ';')"
            exit 2
        }

        Fail "git rebase origin/$base failed unexpectedly:`n$($rebase.Output)"
    }

    'finish' {
        if ([string]::IsNullOrWhiteSpace($Pr)) { Fail "Missing required parameter: -Pr" }
        if ([string]::IsNullOrWhiteSpace($WorktreePath)) { Fail "Missing required parameter: -WorktreePath" }
        if ([string]::IsNullOrWhiteSpace($Branch)) { Fail "Missing required parameter: -Branch" }

        $mainRoot = Get-PrimaryRepoRoot
        $base = Resolve-BaseBranch $mainRoot $BaseBranch
        if ($Branch -eq $base) { Fail "Refusing to delete base branch '$base'." }

        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) { Fail "Refusing to remove primary repo root ($mainRoot)." }

        Set-Location -LiteralPath $mainRoot

        $prInfo = (Invoke-Gh @('pr', 'view', $Pr, '--json', 'state,url,mergeCommit')).Output | ConvertFrom-Json
        if ($prInfo.state -ne 'MERGED') {
            Fail "PR '$Pr' is '$($prInfo.state)' (expected 'MERGED'). Refusing cleanup."
        }

        $worktreeRemoved = Remove-RegisteredWorktree -MainRoot $mainRoot -NormWt $normWt -AllowForce:$Force
        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localDeleted = $false
        if ((Invoke-Git @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure).ExitCode -eq 0) {
            Invoke-Git @('-C', $mainRoot, 'branch', '-D', $Branch) | Out-Null
            $localDeleted = $true
        }

        $remoteDeleted = $false
        $remoteRef = Invoke-Git @('-C', $mainRoot, 'ls-remote', '--heads', 'origin', $Branch) -AllowFailure
        if ($remoteRef.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($remoteRef.Output)) {
            if ((Invoke-Git @('-C', $mainRoot, 'push', 'origin', '--delete', $Branch) -AllowFailure).ExitCode -eq 0) {
                $remoteDeleted = $true
            }
        }

        Invoke-Git @('-C', $mainRoot, 'fetch', '--prune', 'origin') | Out-Null
        Invoke-Git @('-C', $mainRoot, 'fetch', 'origin', $base) | Out-Null

        $currentBranch = (Invoke-Git @('-C', $mainRoot, 'branch', '--show-current')).Output
        $mainDirty = (Invoke-Git @('-C', $mainRoot, 'status', '--porcelain')).Output
        $switchedToBase = $false
        $baseSynced = $false

        if ([string]::IsNullOrWhiteSpace($mainDirty)) {
            if ($currentBranch -ne $base) {
                if ((Invoke-Git @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$base") -AllowFailure).ExitCode -eq 0) {
                    Invoke-Git @('-C', $mainRoot, 'switch', $base) | Out-Null
                } else {
                    Invoke-Git @('-C', $mainRoot, 'switch', '-c', $base, '--track', "origin/$base") | Out-Null
                }
            }
            $switchedToBase = $true
            if ((Invoke-Git @('-C', $mainRoot, 'merge', '--ff-only', "origin/$base") -AllowFailure).ExitCode -eq 0) {
                $baseSynced = $true
            } else {
                Write-Warning "Switched to '$base' but could not fast-forward to origin/$base (local diverged)."
            }
        }
        elseif ($currentBranch -ne $base) {
            if ((Invoke-Git @('-C', $mainRoot, 'fetch', 'origin', "${base}:${base}") -AllowFailure).ExitCode -eq 0) {
                $baseSynced = $true
            }
            Write-Warning "Primary repo has uncommitted changes on '$currentBranch'. Updated local '$base' ref without switching."
        }
        else {
            Write-Warning "Primary repo is on '$base' with uncommitted changes. Fetched origin/$base without merging."
        }

        $activeBranch = (Invoke-Git @('-C', $mainRoot, 'branch', '--show-current')).Output
        $baseCommit = (Invoke-Git @('-C', $mainRoot, 'rev-parse', '--short', "refs/heads/$base") -AllowFailure).Output
        $mergeSha = if ($null -ne $prInfo.mergeCommit -and $prInfo.mergeCommit.oid) { $prInfo.mergeCommit.oid } else { '' }

        Write-Output "PR_STATE=MERGED"
        Write-Output "PR_URL=$($prInfo.url)"
        Write-Output "MERGE_COMMIT=$mergeSha"
        Write-Output "WORKTREE_REMOVED=$($worktreeRemoved.ToString().ToLowerInvariant())"
        Write-Output "LOCAL_BRANCH_DELETED=$($localDeleted.ToString().ToLowerInvariant())"
        Write-Output "REMOTE_BRANCH_DELETED=$($remoteDeleted.ToString().ToLowerInvariant())"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BASE_COMMIT=$baseCommit"
        Write-Output "BASE_SYNCED=$($baseSynced.ToString().ToLowerInvariant())"
        Write-Output "ACTIVE_BRANCH=$activeBranch"
        Write-Output "SWITCHED_TO_BASE=$($switchedToBase.ToString().ToLowerInvariant())"
    }

    'abort' {
        if ([string]::IsNullOrWhiteSpace($WorktreePath)) { Fail "Missing required parameter: -WorktreePath" }
        if ([string]::IsNullOrWhiteSpace($Branch)) { Fail "Missing required parameter: -Branch" }

        $mainRoot = Get-PrimaryRepoRoot
        $base = Resolve-BaseBranch $mainRoot $BaseBranch
        if ($Branch -eq $base) { Fail "Refusing to abort/delete base branch '$base'." }

        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) { Fail "Refusing to remove primary repo root ($mainRoot)." }

        Set-Location -LiteralPath $mainRoot
        Remove-RegisteredWorktree -MainRoot $mainRoot -NormWt $normWt -CheckUnmerged -BaseForAhead $base -AllowForce:$Force | Out-Null
        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        if ((Invoke-Git @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure).ExitCode -eq 0) {
            Invoke-Git @('-C', $mainRoot, 'branch', $(if ($Force) { '-D' } else { '-d' }), $Branch) | Out-Null
        }

        Write-Output "ABORTED=true"
        Write-Output "WORKTREE_REMOVED=$normWt"
        Write-Output "BRANCH_DELETED=$Branch"
    }
}
