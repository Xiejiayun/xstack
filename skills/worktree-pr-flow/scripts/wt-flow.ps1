<#
.SYNOPSIS
    Cross-platform Git worktree + GitHub PR lifecycle helper for the worktree-pr-flow skill (PowerShell).

.DESCRIPTION
    Subcommands:
      preflight [-BaseBranch <branch>]
      start     -Branch <branch> [-BaseBranch <branch>]
      finish    -Pr <number|url> -WorktreePath <path> -Branch <branch> [-BaseBranch <branch>] [-Force]
      abort     -WorktreePath <path> -Branch <branch> [-Force]
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('preflight', 'start', 'finish', 'abort')]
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

function Fail {
    param([string]$Message)
    Write-Error $Message
    exit 1
}

function Invoke-Git {
    param(
        [string[]]$GitArgs,
        [switch]$AllowFailure
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & git @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    if (-not $AllowFailure -and $code -ne 0) {
        Fail "git $($GitArgs -join ' ') failed (exit $code):`n$text"
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = $text.Trim()
        Lines    = @($output | ForEach-Object { "$_" })
    }
}

function Invoke-Gh {
    param(
        [string[]]$GhArgs,
        [switch]$AllowFailure
    )
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Fail "GitHub CLI ('gh') is not installed or not in PATH. Install it from https://cli.github.com/ and run 'gh auth login'."
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & gh @GhArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    if (-not $AllowFailure -and $code -ne 0) {
        Fail "gh $($GhArgs -join ' ') failed (exit $code):`n$text"
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = $text.Trim()
        Lines    = @($output | ForEach-Object { "$_" })
    }
}

function Normalize-PathStr {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return '' }
    try {
        if (Test-Path -LiteralPath $PathValue) {
            return [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $PathValue).Path).TrimEnd('\', '/')
        }
        return [System.IO.Path]::GetFullPath($PathValue).TrimEnd('\', '/')
    }
    catch {
        return $PathValue.TrimEnd('\', '/')
    }
}

function Get-PrimaryRepoRoot {
    $inside = Invoke-Git -GitArgs @('rev-parse', '--is-inside-work-tree') -AllowFailure
    if ($inside.ExitCode -ne 0 -or $inside.Output -ne 'true') {
        Fail "Current directory is not inside a Git repository."
    }

    $wtList = Invoke-Git -GitArgs @('worktree', 'list', '--porcelain')
    foreach ($line in $wtList.Lines) {
        if ($line -match '^worktree\s+(.+)$') {
            return (Normalize-PathStr $Matches[1])
        }
    }

    $top = Invoke-Git -GitArgs @('rev-parse', '--show-toplevel')
    return (Normalize-PathStr $top.Output)
}

function Get-GitCommonDir {
    param([string]$MainRoot)
    $res = Invoke-Git -GitArgs @('-C', $MainRoot, 'rev-parse', '--git-common-dir')
    $raw = $res.Output
    if ([System.IO.Path]::IsPathRooted($raw)) {
        return (Normalize-PathStr $raw)
    }
    return (Normalize-PathStr (Join-Path $MainRoot $raw))
}

function Get-WorktreeEntries {
    param([string]$MainRoot)
    $res = Invoke-Git -GitArgs @('-C', $MainRoot, 'worktree', 'list', '--porcelain')
    $entries = @()
    $current = $null
    foreach ($line in $res.Lines) {
        if ($line -match '^worktree\s+(.+)$') {
            if ($null -ne $current) { $entries += $current }
            $current = [PSCustomObject]@{
                Path   = Normalize-PathStr $Matches[1]
                Branch = ''
            }
        }
        elseif ($null -ne $current -and $line -match '^branch\s+refs/heads/(.+)$') {
            $current.Branch = $Matches[1]
        }
    }
    if ($null -ne $current) { $entries += $current }
    return $entries
}

function Resolve-BaseBranch {
    param(
        [string]$MainRoot,
        [string]$Requested
    )
    if (-not [string]::IsNullOrWhiteSpace($Requested)) {
        return $Requested
    }

    $sym = Invoke-Git -GitArgs @('-C', $MainRoot, 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -AllowFailure
    if ($sym.ExitCode -eq 0 -and $sym.Output -match '^origin/(.+)$') {
        return $Matches[1]
    }

    $hasMain = Invoke-Git -GitArgs @('-C', $MainRoot, 'show-ref', '--verify', '--quiet', 'refs/remotes/origin/main') -AllowFailure
    if ($hasMain.ExitCode -eq 0) { return 'main' }

    $hasMaster = Invoke-Git -GitArgs @('-C', $MainRoot, 'show-ref', '--verify', '--quiet', 'refs/remotes/origin/master') -AllowFailure
    if ($hasMaster.ExitCode -eq 0) { return 'master' }

    Push-Location $MainRoot
    try {
        $ghDefault = Invoke-Gh -GhArgs @('repo', 'view', '--json', 'defaultBranchRef', '-q', '.defaultBranchRef.name') -AllowFailure
        if ($ghDefault.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($ghDefault.Output)) {
            return $ghDefault.Output
        }
    }
    finally {
        Pop-Location
    }

    return 'main'
}

function Ensure-WorktreesExcluded {
    param([string]$MainRoot)
    $check = Invoke-Git -GitArgs @('-C', $MainRoot, 'check-ignore', '-q', '.worktrees/') -AllowFailure
    if ($check.ExitCode -eq 0) {
        return $false
    }

    $commonDir = Get-GitCommonDir -MainRoot $MainRoot
    $infoDir = Join-Path $commonDir 'info'
    $excludeFile = Join-Path $infoDir 'exclude'
    if (-not (Test-Path -LiteralPath $infoDir)) {
        New-Item -ItemType Directory -Path $infoDir -Force | Out-Null
    }
    $existing = @()
    if (Test-Path -LiteralPath $excludeFile) {
        $existing = Get-Content -LiteralPath $excludeFile -ErrorAction SilentlyContinue
    }
    if ($existing -notcontains '.worktrees/' -and $existing -notcontains '.worktrees') {
        Add-Content -LiteralPath $excludeFile -Value '.worktrees/'
        return $true
    }
    return $false
}

function Assert-Preflight {
    param([string]$RequestedBase)

    $mainRoot = Get-PrimaryRepoRoot

    $origin = Invoke-Git -GitArgs @('-C', $mainRoot, 'remote', 'get-url', 'origin') -AllowFailure
    if ($origin.ExitCode -ne 0) {
        Fail "Git remote 'origin' is not configured in $mainRoot."
    }

    $auth = Invoke-Gh -GhArgs @('auth', 'status') -AllowFailure
    if ($auth.ExitCode -ne 0) {
        Fail "GitHub CLI is not authenticated. Run 'gh auth login' first.`n$($auth.Output)"
    }

    $base = Resolve-BaseBranch -MainRoot $mainRoot -Requested $RequestedBase
    $addedExclude = Ensure-WorktreesExcluded -MainRoot $mainRoot
    $currentBranch = (Invoke-Git -GitArgs @('-C', $mainRoot, 'branch', '--show-current')).Output
    $dirty = (Invoke-Git -GitArgs @('-C', $mainRoot, 'status', '--porcelain')).Output

    return [PSCustomObject]@{
        MainRoot            = $mainRoot
        OriginUrl           = $origin.Output
        BaseBranch          = $base
        AddedExcludeRule    = $addedExclude
        PrimaryBranch       = $currentBranch
        PrimaryDirty        = (-not [string]::IsNullOrWhiteSpace($dirty))
    }
}

function Get-DirSlug {
    param([string]$BranchName)
    $slug = $BranchName -replace '[^a-zA-Z0-9._-]+', '-'
    $slug = $slug -replace '-{2,}', '-'
    $slug = $slug.Trim('-', '.')
    if ([string]::IsNullOrWhiteSpace($slug)) {
        Fail "Could not derive a valid directory name from branch '$BranchName'."
    }
    return $slug
}

function Sync-LocalBaseSafely {
    param(
        [string]$MainRoot,
        [string]$TargetBase
    )
    $entries = Get-WorktreeEntries -MainRoot $MainRoot
    $baseEntry = $entries | Where-Object { $_.Branch -eq $TargetBase } | Select-Object -First 1

    if ($null -ne $baseEntry) {
        $dirty = (Invoke-Git -GitArgs @('-C', $baseEntry.Path, 'status', '--porcelain')).Output
        if ([string]::IsNullOrWhiteSpace($dirty)) {
            $ff = Invoke-Git -GitArgs @('-C', $baseEntry.Path, 'merge', '--ff-only', "origin/$TargetBase") -AllowFailure
            if ($ff.ExitCode -ne 0) {
                Write-Warning "Could not fast-forward '$TargetBase' in $($baseEntry.Path) (diverged from origin/$TargetBase); basing new worktree directly on origin/$TargetBase."
            }
        }
        else {
            Write-Warning "Worktree $($baseEntry.Path) on '$TargetBase' has uncommitted changes; skipping fast-forward to protect local edits."
        }
    }
    else {
        $ffRef = Invoke-Git -GitArgs @('-C', $MainRoot, 'fetch', 'origin', "${TargetBase}:${TargetBase}") -AllowFailure
        if ($ffRef.ExitCode -ne 0) {
            Write-Warning "Could not fast-forward local ref '$TargetBase' to origin/$TargetBase; basing new worktree directly on origin/$TargetBase."
        }
    }
}

switch ($Action) {
    'preflight' {
        $info = Assert-Preflight -RequestedBase $BaseBranch
        Write-Output "MAIN_ROOT=$($info.MainRoot)"
        Write-Output "ORIGIN_URL=$($info.OriginUrl)"
        Write-Output "BASE_BRANCH=$($info.BaseBranch)"
        Write-Output "PRIMARY_BRANCH=$($info.PrimaryBranch)"
        Write-Output "PRIMARY_DIRTY=$($info.PrimaryDirty.ToString().ToLowerInvariant())"
        Write-Output "WORKTREES_EXCLUDED_ADDED=$($info.AddedExcludeRule.ToString().ToLowerInvariant())"
    }

    'start' {
        if ([string]::IsNullOrWhiteSpace($Branch)) {
            Fail "Missing required parameter: -Branch"
        }

        $info = Assert-Preflight -RequestedBase $BaseBranch
        $mainRoot = $info.MainRoot
        $base = $info.BaseBranch

        $validRef = Invoke-Git -GitArgs @('check-ref-format', '--branch', $Branch) -AllowFailure
        if ($validRef.ExitCode -ne 0) {
            Fail "Invalid Git branch name: '$Branch'"
        }
        if ($Branch -eq $base) {
            Fail "Feature branch name must not equal the base branch ('$base')."
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localExists = Invoke-Git -GitArgs @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure
        if ($localExists.ExitCode -eq 0) {
            Fail "Local branch '$Branch' already exists. Choose a different branch name or delete the old branch first."
        }

        $dirSlug = Get-DirSlug -BranchName $Branch
        $worktreesRoot = Join-Path $mainRoot '.worktrees'
        $targetPath = Join-Path $worktreesRoot $dirSlug
        if (Test-Path -LiteralPath $targetPath) {
            Fail "Target worktree directory already exists: $targetPath"
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'fetch', 'origin', $base) | Out-Null
        $remoteBaseExists = Invoke-Git -GitArgs @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/remotes/origin/$base") -AllowFailure
        if ($remoteBaseExists.ExitCode -ne 0) {
            Fail "Remote branch 'origin/$base' does not exist."
        }

        Sync-LocalBaseSafely -MainRoot $mainRoot -TargetBase $base

        if (-not (Test-Path -LiteralPath $worktreesRoot)) {
            New-Item -ItemType Directory -Path $worktreesRoot -Force | Out-Null
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'worktree', 'add', '-b', $Branch, $targetPath, "origin/$base") | Out-Null

        $wtHead = (Invoke-Git -GitArgs @('-C', $targetPath, 'rev-parse', '--short', 'HEAD')).Output
        $wtBranch = (Invoke-Git -GitArgs @('-C', $targetPath, 'branch', '--show-current')).Output
        if ($wtBranch -ne $Branch) {
            Fail "Worktree verification failed: expected branch '$Branch', got '$wtBranch'."
        }

        Write-Output "MAIN_ROOT=$mainRoot"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BRANCH=$Branch"
        Write-Output "WORKTREE_PATH=$(Normalize-PathStr $targetPath)"
        Write-Output "BASE_COMMIT=$wtHead"
    }

    'finish' {
        if ([string]::IsNullOrWhiteSpace($Pr)) { Fail "Missing required parameter: -Pr" }
        if ([string]::IsNullOrWhiteSpace($WorktreePath)) { Fail "Missing required parameter: -WorktreePath" }
        if ([string]::IsNullOrWhiteSpace($Branch)) { Fail "Missing required parameter: -Branch" }

        $mainRoot = Get-PrimaryRepoRoot
        $base = Resolve-BaseBranch -MainRoot $mainRoot -Requested $BaseBranch
        if ($Branch -eq $base) {
            Fail "Refusing to delete base branch '$base'."
        }

        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) {
            Fail "Refusing to remove the primary repository root ($mainRoot)."
        }

        Set-Location -LiteralPath $mainRoot

        $prJson = (Invoke-Gh -GhArgs @('pr', 'view', $Pr, '--json', 'state,url,mergeCommit')).Output
        $prInfo = $prJson | ConvertFrom-Json
        if ($prInfo.state -ne 'MERGED') {
            Fail "PR '$Pr' is in state '$($prInfo.state)' (expected 'MERGED'). Refusing to clean up worktree and branch."
        }

        $entries = Get-WorktreeEntries -MainRoot $mainRoot
        $matchedWt = $entries | Where-Object { $_.Path -ieq $normWt } | Select-Object -First 1

        $worktreeRemoved = $false
        if ($null -ne $matchedWt) {
            if ((Test-Path -LiteralPath $normWt) -and (-not $Force)) {
                $wtDirty = (Invoke-Git -GitArgs @('-C', $normWt, 'status', '--porcelain')).Output
                if (-not [string]::IsNullOrWhiteSpace($wtDirty)) {
                    Fail "Worktree '$normWt' has uncommitted/untracked files:`n$wtDirty`nInspect them first, or re-run with -Force if they are disposable build artifacts."
                }
            }

            $removeArgs = @('-C', $mainRoot, 'worktree', 'remove')
            if ($Force) { $removeArgs += '--force' }
            $removeArgs += $normWt
            Invoke-Git -GitArgs $removeArgs | Out-Null
            $worktreeRemoved = $true
        }
        elseif (Test-Path -LiteralPath $normWt) {
            Fail "Path '$normWt' exists on disk but is not a registered Git worktree. Refusing to delete arbitrary directory."
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localBranchDeleted = $false
        $localExists = Invoke-Git -GitArgs @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure
        if ($localExists.ExitCode -eq 0) {
            Invoke-Git -GitArgs @('-C', $mainRoot, 'branch', '-D', $Branch) | Out-Null
            $localBranchDeleted = $true
        }

        $remoteBranchDeleted = $false
        $remoteRef = Invoke-Git -GitArgs @('-C', $mainRoot, 'ls-remote', '--heads', 'origin', $Branch) -AllowFailure
        if ($remoteRef.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($remoteRef.Output)) {
            $delRemote = Invoke-Git -GitArgs @('-C', $mainRoot, 'push', 'origin', '--delete', $Branch) -AllowFailure
            if ($delRemote.ExitCode -eq 0) {
                $remoteBranchDeleted = $true
            }
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'fetch', '--prune', 'origin') | Out-Null
        Invoke-Git -GitArgs @('-C', $mainRoot, 'fetch', 'origin', $base) | Out-Null

        $currentBranch = (Invoke-Git -GitArgs @('-C', $mainRoot, 'branch', '--show-current')).Output
        $mainDirty = (Invoke-Git -GitArgs @('-C', $mainRoot, 'status', '--porcelain')).Output
        $switchedToBase = $false
        $baseSynced = $false

        if ([string]::IsNullOrWhiteSpace($mainDirty)) {
            if ($currentBranch -ne $base) {
                $baseLocal = Invoke-Git -GitArgs @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$base") -AllowFailure
                if ($baseLocal.ExitCode -eq 0) {
                    Invoke-Git -GitArgs @('-C', $mainRoot, 'switch', $base) | Out-Null
                }
                else {
                    Invoke-Git -GitArgs @('-C', $mainRoot, 'switch', '-c', $base, '--track', "origin/$base") | Out-Null
                }
            }
            $switchedToBase = $true
            $ff = Invoke-Git -GitArgs @('-C', $mainRoot, 'merge', '--ff-only', "origin/$base") -AllowFailure
            if ($ff.ExitCode -eq 0) {
                $baseSynced = $true
            }
            else {
                Write-Warning "Switched to '$base' but could not fast-forward to origin/$base (local branch may have diverged)."
            }
        }
        else {
            if ($currentBranch -ne $base) {
                $ffRef = Invoke-Git -GitArgs @('-C', $mainRoot, 'fetch', 'origin', "${base}:${base}") -AllowFailure
                if ($ffRef.ExitCode -eq 0) { $baseSynced = $true }
                Write-Warning "Primary repo has uncommitted changes on '$currentBranch'. Updated local '$base' ref without switching branches to protect your in-progress work."
            }
            else {
                Write-Warning "Primary repo is on '$base' with uncommitted changes. Fetched origin/$base without merging to protect your local edits."
            }
        }

        $activeBranch = (Invoke-Git -GitArgs @('-C', $mainRoot, 'branch', '--show-current')).Output
        $baseCommit = (Invoke-Git -GitArgs @('-C', $mainRoot, 'rev-parse', '--short', "refs/heads/$base") -AllowFailure).Output
        $mergeSha = if ($null -ne $prInfo.mergeCommit -and $prInfo.mergeCommit.oid) { $prInfo.mergeCommit.oid } else { '' }

        Write-Output "PR_STATE=MERGED"
        Write-Output "PR_URL=$($prInfo.url)"
        Write-Output "MERGE_COMMIT=$mergeSha"
        Write-Output "WORKTREE_REMOVED=$($worktreeRemoved.ToString().ToLowerInvariant())"
        Write-Output "LOCAL_BRANCH_DELETED=$($localBranchDeleted.ToString().ToLowerInvariant())"
        Write-Output "REMOTE_BRANCH_DELETED=$($remoteBranchDeleted.ToString().ToLowerInvariant())"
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
        $base = Resolve-BaseBranch -MainRoot $mainRoot -Requested $BaseBranch
        if ($Branch -eq $base) {
            Fail "Refusing to abort/delete base branch '$base'."
        }

        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) {
            Fail "Refusing to remove the primary repository root ($mainRoot)."
        }

        Set-Location -LiteralPath $mainRoot

        $entries = Get-WorktreeEntries -MainRoot $mainRoot
        $matchedWt = $entries | Where-Object { $_.Path -ieq $normWt } | Select-Object -First 1

        if ($null -ne $matchedWt) {
            if ((Test-Path -LiteralPath $normWt) -and (-not $Force)) {
                $wtDirty = (Invoke-Git -GitArgs @('-C', $normWt, 'status', '--porcelain')).Output
                if (-not [string]::IsNullOrWhiteSpace($wtDirty)) {
                    Fail "Worktree '$normWt' has uncommitted changes. Re-run with -Force to discard them:`n$wtDirty"
                }
                $ahead = Invoke-Git -GitArgs @('-C', $normWt, 'rev-list', '--count', "origin/${base}..HEAD") -AllowFailure
                if ($ahead.ExitCode -eq 0 -and [int]$ahead.Output -gt 0) {
                    Fail "Branch '$Branch' has $($ahead.Output) unmerged commit(s) ahead of origin/$base. Re-run with -Force to discard them."
                }
            }

            $removeArgs = @('-C', $mainRoot, 'worktree', 'remove')
            if ($Force) { $removeArgs += '--force' }
            $removeArgs += $normWt
            Invoke-Git -GitArgs $removeArgs | Out-Null
        }
        elseif (Test-Path -LiteralPath $normWt) {
            Fail "Path '$normWt' exists on disk but is not a registered Git worktree."
        }

        Invoke-Git -GitArgs @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localExists = Invoke-Git -GitArgs @('-C', $mainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Branch") -AllowFailure
        if ($localExists.ExitCode -eq 0) {
            $delFlag = if ($Force) { '-D' } else { '-d' }
            Invoke-Git -GitArgs @('-C', $mainRoot, 'branch', $delFlag, $Branch) | Out-Null
        }

        Write-Output "ABORTED=true"
        Write-Output "WORKTREE_REMOVED=$normWt"
        Write-Output "BRANCH_DELETED=$Branch"
    }
}
