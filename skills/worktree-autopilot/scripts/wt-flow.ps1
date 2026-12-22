<#
.SYNOPSIS
    Git worktree + GitHub PR lifecycle helper for worktree-autopilot (PowerShell 5.1+ / 7+).

.DESCRIPTION
    Subcommands:
      preflight [-BaseBranch <branch>]
      start     -Branch <branch> [-BaseBranch <branch>] [-CopyEnv] [-InitSubmodules]
      sync      -WorktreePath <path> [-BaseBranch <branch>]
      continue  -WorktreePath <path> [-BaseBranch <branch>]
      wait-ci   -Pr <number|url|branch> [-TimeoutSeconds <int>] [-PollSeconds <int>] [-InitialGraceSeconds <int>]
      finish    -Pr <number|url|branch> -WorktreePath <path> -Branch <branch> [-BaseBranch <branch>] [-SwitchToBase] [-Force]
      abort     -WorktreePath <path> -Branch <branch> [-BaseBranch <branch>] [-IncludeRemote] [-Force]
      cleanup   [-BaseBranch <branch>] [-SwitchToBase] [-Force]
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('preflight', 'start', 'sync', 'continue', 'wait-ci', 'finish', 'abort', 'cleanup')]
    [string]$Action,

    [string]$Branch,
    [string]$BaseBranch,
    [string]$Pr,
    [string]$WorktreePath,
    [switch]$CopyEnv,
    [switch]$InitSubmodules,
    [switch]$SwitchToBase,
    [switch]$IncludeRemote,
    [int]$TimeoutSeconds = 1800,
    [int]$PollSeconds = 10,
    [int]$InitialGraceSeconds = 20,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

# Prevent non-TTY hangs from interactive credential, SSH, editor, pager, or CLI prompts
# Note: Agent sandboxes often set GIT_EDITOR=false, which overrides '-c core.editor=true' and breaks 'git rebase --continue'!
$env:GIT_TERMINAL_PROMPT = '0'
$env:GH_PROMPT_DISABLED = '1'
$env:GIT_EDITOR = 'true'
$env:GIT_SEQUENCE_EDITOR = 'true'
$env:GIT_PAGER = 'cat'
$env:GH_PAGER = 'cat'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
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
        $raw = & $Exe @CmdArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }

    $stdoutLines = New-Object System.Collections.Generic.List[string]
    $stderrLines = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $stderrLines.Add("$($item.Exception.Message)")
        }
        else {
            $stdoutLines.Add("$item")
        }
    }

    $stdoutText = ($stdoutLines -join "`n").Trim()
    $stderrText = ($stderrLines -join "`n").Trim()
    $combinedText = (@($stdoutText, $stderrText) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"

    if (-not $AllowFailure -and $code -ne 0) {
        Fail "$Exe $($CmdArgs -join ' ') failed (exit $code):`n$combinedText"
    }

    return [PSCustomObject]@{
        ExitCode = $code
        Output   = $stdoutText
        Stderr   = $stderrText
        Combined = $combinedText
        Lines    = @($stdoutLines)
    }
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
        }
        else {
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

function Get-RepoMeta([string]$MainRoot) {
    $meta = [PSCustomObject]@{
        DefaultBranch        = ''
        RecommendedMerge     = 'squash'
        SquashMergeAllowed   = $true
        RebaseMergeAllowed   = $true
        MergeCommitAllowed   = $true
        DeleteBranchOnMerge  = $false
    }

    Push-Location -LiteralPath $MainRoot
    try {
        $res = Invoke-Gh @('repo', 'view', '--json', 'defaultBranchRef,squashMergeAllowed,rebaseMergeAllowed,mergeCommitAllowed,deleteBranchOnMerge') -AllowFailure
        if ($res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.Output)) {
            $obj = $res.Output | ConvertFrom-Json
            if ($null -ne $obj.defaultBranchRef -and $obj.defaultBranchRef.name) {
                $meta.DefaultBranch = [string]$obj.defaultBranchRef.name
            }
            if ($null -ne $obj.squashMergeAllowed) { $meta.SquashMergeAllowed = [bool]$obj.squashMergeAllowed }
            if ($null -ne $obj.rebaseMergeAllowed) { $meta.RebaseMergeAllowed = [bool]$obj.rebaseMergeAllowed }
            if ($null -ne $obj.mergeCommitAllowed) { $meta.MergeCommitAllowed = [bool]$obj.mergeCommitAllowed }
            if ($null -ne $obj.deleteBranchOnMerge) { $meta.DeleteBranchOnMerge = [bool]$obj.deleteBranchOnMerge }

            if ($meta.SquashMergeAllowed) { $meta.RecommendedMerge = 'squash' }
            elseif ($meta.RebaseMergeAllowed) { $meta.RecommendedMerge = 'rebase' }
            elseif ($meta.MergeCommitAllowed) { $meta.RecommendedMerge = 'merge' }
        }
    }
    catch {
        # Keep safe defaults if metadata query fails
    }
    finally {
        Pop-Location
    }

    return $meta
}

function Resolve-BaseBranch([string]$MainRoot, [string]$Requested, $RepoMeta = $null) {
    if (-not [string]::IsNullOrWhiteSpace($Requested)) { return $Requested }

    $sym = Invoke-Git @('-C', $MainRoot, 'symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -AllowFailure
    if ($sym.ExitCode -eq 0 -and $sym.Output -match '^origin/(.+)$') { return $Matches[1] }

    foreach ($cand in @('main', 'master')) {
        if ((Invoke-Git @('-C', $MainRoot, 'show-ref', '--verify', '--quiet', "refs/remotes/origin/$cand") -AllowFailure).ExitCode -eq 0) {
            return $cand
        }
    }

    if ($null -ne $RepoMeta -and -not [string]::IsNullOrWhiteSpace($RepoMeta.DefaultBranch)) {
        return $RepoMeta.DefaultBranch
    }

    $fetchedMeta = Get-RepoMeta $MainRoot
    if (-not [string]::IsNullOrWhiteSpace($fetchedMeta.DefaultBranch)) {
        return $fetchedMeta.DefaultBranch
    }

    return 'main'
}

function Find-PrTemplate([string]$RootPath) {
    $candidates = @(
        '.github/pull_request_template.md',
        '.github/PULL_REQUEST_TEMPLATE.md',
        'docs/pull_request_template.md',
        'pull_request_template.md',
        'PULL_REQUEST_TEMPLATE.md'
    )
    foreach ($rel in $candidates) {
        $full = Join-Path $RootPath ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            return $rel
        }
    }
    $tplDir = Join-Path $RootPath ('.github' + [System.IO.Path]::DirectorySeparatorChar + 'PULL_REQUEST_TEMPLATE')
    if (Test-Path -LiteralPath $tplDir -PathType Container) {
        $first = Get-ChildItem -LiteralPath $tplDir -Filter '*.md' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $first) {
            return ".github/PULL_REQUEST_TEMPLATE/$($first.Name)"
        }
    }
    return ''
}

function Get-UntrackedEnvFiles([string]$MainRoot) {
    $found = New-Object System.Collections.Generic.List[string]
    $items = Get-ChildItem -LiteralPath $MainRoot -Force -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\.env(\..+)?$' -and $_.Name -notmatch '\.(example|sample|template|dist)$' }
    foreach ($file in @($items)) {
        $tracked = Invoke-Git @('-C', $MainRoot, 'ls-files', '--error-unmatch', $file.Name) -AllowFailure
        if ($tracked.ExitCode -ne 0) {
            $found.Add($file.Name)
        }
    }
    return @($found | Sort-Object)
}

function Test-HasWorkflows([string]$RootPath) {
    $wfDir = Join-Path $RootPath ('.github' + [System.IO.Path]::DirectorySeparatorChar + 'workflows')
    if (-not (Test-Path -LiteralPath $wfDir -PathType Container)) { return $false }
    $files = Get-ChildItem -LiteralPath $wfDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @('.yml', '.yaml') }
    return (@($files).Count -gt 0)
}

function Ensure-WorktreesExcluded([string]$MainRoot) {
    if ((Invoke-Git @('-C', $MainRoot, 'check-ignore', '-q', '.worktrees/') -AllowFailure).ExitCode -eq 0) {
        return $false
    }
    $infoDir = Join-Path (Get-GitCommonDir $MainRoot) 'info'
    $excludeFile = Join-Path $infoDir 'exclude'
    if (-not (Test-Path -LiteralPath $infoDir)) { New-Item -ItemType Directory -Path $infoDir -Force | Out-Null }
    $existing = if (Test-Path -LiteralPath $excludeFile) { @(Get-Content -LiteralPath $excludeFile -ErrorAction SilentlyContinue) } else { @() }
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
    if ($auth.ExitCode -ne 0) { Fail "GitHub CLI is not authenticated. Run 'gh auth login' first.`n$($auth.Combined)" }

    $repoMeta = Get-RepoMeta $mainRoot
    $base = Resolve-BaseBranch $mainRoot $RequestedBase $repoMeta
    $addedExclude = Ensure-WorktreesExcluded $mainRoot
    $currentBranch = (Invoke-Git @('-C', $mainRoot, 'branch', '--show-current')).Output
    $dirty = (Invoke-Git @('-C', $mainRoot, 'status', '--porcelain')).Output

    return [PSCustomObject]@{
        MainRoot            = $mainRoot
        OriginUrl           = $origin.Output
        BaseBranch          = $base
        AddedExcludeRule    = $addedExclude
        PrimaryBranch       = $currentBranch
        PrimaryDirty        = (-not [string]::IsNullOrWhiteSpace($dirty))
        RepoMeta            = $repoMeta
        PrTemplate          = (Find-PrTemplate $mainRoot)
        EnvFiles            = @(Get-UntrackedEnvFiles $mainRoot)
        HasSubmodules       = (Test-Path -LiteralPath (Join-Path $mainRoot '.gitmodules') -PathType Leaf)
        HasWorkflows        = (Test-HasWorkflows $mainRoot)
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

function Stop-WorktreeLocks([string]$NormWt) {
    if (Test-Path -LiteralPath $NormWt -PathType Container) {
        Invoke-Git @('-C', $NormWt, 'fsmonitor--daemon', 'stop') -AllowFailure | Out-Null
    }
}

function Get-WorktreeHead([string]$Root, [string]$Path, [string]$Name) {
    $match = Get-WorktreeEntries $Root | Where-Object { $_.Path -ceq $Path -and $_.Branch -ceq $Name }
    if (-not $match -or -not (Test-Path -LiteralPath $Path -PathType Container)) {
        Fail "No registered worktree at '$Path' on branch '$Name'. Refusing cleanup."
    }
    return (Invoke-Git @('-C', $Path, 'rev-parse', '--verify', 'HEAD')).Output
}

function Remove-MatchingRemote([string]$Root, [string]$Name, [string]$Expected) {
    $ref = "refs/heads/$Name"
    $remote = Invoke-Git @('-C', $Root, 'ls-remote', '--heads', 'origin', $ref) -AllowFailure
    if ($remote.ExitCode -ne 0 -or -not $remote.Output) { return $false }
    if ($remote.Output -cne "$Expected`t$ref") {
        Write-Warning "Remote '$Name' has moved. Keeping it."
        return $false
    }
    $delete = Invoke-Git @('-C', $Root, 'push', "--force-with-lease=${ref}:$Expected", 'origin', ":$ref") -AllowFailure
    if ($delete.ExitCode -ne 0) { Write-Warning "Could not remove remote '$Name'. Check its current head." }
    return ($delete.ExitCode -eq 0)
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

    Stop-WorktreeLocks $NormWt

    $argsList = @('-C', $MainRoot, 'worktree', 'remove')
    if ($AllowForce) { $argsList += '--force' }
    $argsList += $NormWt

    $rem = Invoke-Git $argsList -AllowFailure
    if ($rem.ExitCode -ne 0) {
        Start-Sleep -Milliseconds 500
        Stop-WorktreeLocks $NormWt
        Invoke-Git $argsList | Out-Null
    }
    return $true
}

function Sync-PrimaryAfterMerge([string]$MainRoot, [string]$Base, [switch]$AllowSwitch) {
    Invoke-Git @('-C', $MainRoot, 'fetch', '--prune', 'origin') | Out-Null
    Invoke-Git @('-C', $MainRoot, 'fetch', 'origin', $Base) | Out-Null

    $currentBranch = (Invoke-Git @('-C', $MainRoot, 'branch', '--show-current')).Output
    $mainDirty = (Invoke-Git @('-C', $MainRoot, 'status', '--porcelain')).Output
    $switchedToBase = $false
    $baseSynced = $false

    if ($currentBranch -eq $Base) {
        if ([string]::IsNullOrWhiteSpace($mainDirty)) {
            if ((Invoke-Git @('-C', $MainRoot, 'merge', '--ff-only', "origin/$Base") -AllowFailure).ExitCode -eq 0) {
                $baseSynced = $true
            }
            else {
                Write-Warning "Primary repo is on '$Base' but could not fast-forward to origin/$Base (local diverged)."
            }
        }
        else {
            Write-Warning "Primary repo is on '$Base' with uncommitted changes. Fetched origin/$Base without merging."
        }
    }
    elseif ($AllowSwitch -and [string]::IsNullOrWhiteSpace($mainDirty)) {
        if ((Invoke-Git @('-C', $MainRoot, 'show-ref', '--verify', '--quiet', "refs/heads/$Base") -AllowFailure).ExitCode -eq 0) {
            Invoke-Git @('-C', $MainRoot, 'switch', $Base) | Out-Null
        }
        else {
            Invoke-Git @('-C', $MainRoot, 'switch', '-c', $Base, '--track', "origin/$Base") | Out-Null
        }
        $switchedToBase = $true
        if ((Invoke-Git @('-C', $MainRoot, 'merge', '--ff-only', "origin/$Base") -AllowFailure).ExitCode -eq 0) {
            $baseSynced = $true
        }
        else {
            Write-Warning "Switched to '$Base' but could not fast-forward to origin/$Base (local diverged)."
        }
    }
    else {
        # Strict non-disruption: preserve the user's checked-out branch in MAIN_ROOT and update local base ref in background
        if ((Invoke-Git @('-C', $MainRoot, 'fetch', 'origin', "${Base}:${Base}") -AllowFailure).ExitCode -eq 0) {
            $baseSynced = $true
        }
        else {
            Write-Warning "Could not fast-forward local '$Base' ref while preserving active branch '$currentBranch'."
        }
    }

    $activeBranch = (Invoke-Git @('-C', $MainRoot, 'branch', '--show-current')).Output
    $baseCommit = (Invoke-Git @('-C', $MainRoot, 'rev-parse', '--short', "refs/heads/$Base") -AllowFailure).Output
    if ([string]::IsNullOrWhiteSpace($baseCommit)) {
        $baseCommit = (Invoke-Git @('-C', $MainRoot, 'rev-parse', '--short', "refs/remotes/origin/$Base") -AllowFailure).Output
    }

    return [PSCustomObject]@{
        BaseSynced     = $baseSynced
        ActiveBranch   = $activeBranch
        SwitchedToBase = $switchedToBase
        BaseCommit     = $baseCommit
    }
}

function Extract-RunId([string]$Link) {
    if ($Link -match '/actions/runs/(\d+)') { return $Matches[1] }
    return ''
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
        Write-Output "RECOMMENDED_MERGE=$($info.RepoMeta.RecommendedMerge)"
        Write-Output "SQUASH_MERGE_ALLOWED=$($info.RepoMeta.SquashMergeAllowed.ToString().ToLowerInvariant())"
        Write-Output "REBASE_MERGE_ALLOWED=$($info.RepoMeta.RebaseMergeAllowed.ToString().ToLowerInvariant())"
        Write-Output "MERGE_COMMIT_ALLOWED=$($info.RepoMeta.MergeCommitAllowed.ToString().ToLowerInvariant())"
        Write-Output "HAS_WORKFLOWS=$($info.HasWorkflows.ToString().ToLowerInvariant())"
        Write-Output "PR_TEMPLATE=$($info.PrTemplate)"
        Write-Output "HAS_SUBMODULES=$($info.HasSubmodules.ToString().ToLowerInvariant())"
        Write-Output "ENV_FILES_IN_MAIN=$($info.EnvFiles -join ';')"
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

        Invoke-Git @('-C', $mainRoot, '-c', 'core.longpaths=true', 'worktree', 'add', '-b', $Branch, $targetPath, "origin/$base") | Out-Null
        $wtHead = (Invoke-Git @('-C', $targetPath, 'rev-parse', '--short', 'HEAD')).Output
        $wtBranch = (Invoke-Git @('-C', $targetPath, 'branch', '--show-current')).Output
        if ($wtBranch -ne $Branch) { Fail "Worktree verification failed: expected '$Branch', got '$wtBranch'." }

        $copiedEnv = New-Object System.Collections.Generic.List[string]
        if ($CopyEnv -and $info.EnvFiles.Count -gt 0) {
            foreach ($envName in $info.EnvFiles) {
                $srcEnv = Join-Path $mainRoot $envName
                $dstEnv = Join-Path $targetPath $envName
                if ((Test-Path -LiteralPath $srcEnv -PathType Leaf) -and -not (Test-Path -LiteralPath $dstEnv)) {
                    Copy-Item -LiteralPath $srcEnv -Destination $dstEnv -Force
                    $copiedEnv.Add($envName)
                }
            }
        }

        $hasSubmodulesWt = Test-Path -LiteralPath (Join-Path $targetPath '.gitmodules') -PathType Leaf
        $submodulesInitialized = $false
        if ($InitSubmodules -and $hasSubmodulesWt) {
            Invoke-Git @('-C', $targetPath, 'submodule', 'update', '--init', '--recursive') | Out-Null
            $submodulesInitialized = $true
        }

        Write-Output "MAIN_ROOT=$mainRoot"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BRANCH=$Branch"
        Write-Output "WORKTREE_PATH=$(Normalize-PathStr $targetPath)"
        Write-Output "BASE_COMMIT=$wtHead"
        Write-Output "RECOMMENDED_MERGE=$($info.RepoMeta.RecommendedMerge)"
        Write-Output "HAS_WORKFLOWS=$((Test-HasWorkflows $targetPath).ToString().ToLowerInvariant())"
        Write-Output "PR_TEMPLATE=$(Find-PrTemplate $targetPath)"
        Write-Output "HAS_SUBMODULES=$($hasSubmodulesWt.ToString().ToLowerInvariant())"
        Write-Output "SUBMODULES_INITIALIZED=$($submodulesInitialized.ToString().ToLowerInvariant())"
        Write-Output "ENV_FILES_IN_MAIN=$($info.EnvFiles -join ';')"
        Write-Output "ENV_FILES_COPIED=$($copiedEnv -join ';')"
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
            Fail "Worktree '$normWt' already has a rebase in progress. Resolve and run 'wt-flow continue' or 'git rebase --abort'."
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

        Fail "git rebase origin/$base failed unexpectedly:`n$($rebase.Combined)"
    }

    'continue' {
        if ([string]::IsNullOrWhiteSpace($WorktreePath)) { Fail "Missing required parameter: -WorktreePath" }

        $mainRoot = Get-PrimaryRepoRoot
        $base = Resolve-BaseBranch $mainRoot $BaseBranch
        $normWt = Normalize-PathStr $WorktreePath
        if ($normWt -ieq $mainRoot) { Fail "Refusing to run rebase --continue on primary repo root ($mainRoot)." }

        $matched = (Get-WorktreeEntries $mainRoot) | Where-Object { $_.Path -ieq $normWt } | Select-Object -First 1
        if ($null -eq $matched) { Fail "Path '$normWt' is not a registered Git worktree." }

        if (-not ((Test-GitPathExists $normWt 'rebase-merge') -or (Test-GitPathExists $normWt 'rebase-apply'))) {
            Fail "No rebase in progress in '$normWt'."
        }

        $unmerged = @((Invoke-Git @('-C', $normWt, 'diff', '--name-only', '--diff-filter=U') -AllowFailure).Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($unmerged.Count -gt 0) {
            Fail "Unstaged/unmerged files remain (`git add` resolved files first): $($unmerged -join ', ')"
        }

        $markerCheck = Invoke-Git @('-C', $normWt, 'diff', '--cached', '--check') -AllowFailure
        if ($markerCheck.ExitCode -ne 0 -and $markerCheck.Combined -match 'leftover conflict marker') {
            Fail "Leftover conflict markers detected in staged changes:`n$($markerCheck.Combined)"
        }

        $cont = Invoke-Git @('-C', $normWt, '-c', 'core.editor=true', '-c', 'merge.conflictStyle=diff3', 'rebase', '--continue') -AllowFailure
        if ($cont.ExitCode -eq 0) {
            Write-Output "SYNC_STATUS=REBASED"
            Write-Output "BASE_BRANCH=$base"
            Write-Output "HEAD_COMMIT=$((Invoke-Git @('-C', $normWt, 'rev-parse', '--short', 'HEAD')).Output)"
            Write-Output "CONFLICT_FILES="
            exit 0
        }

        if ((Test-GitPathExists $normWt 'rebase-merge') -or (Test-GitPathExists $normWt 'rebase-apply')) {
            $conflicts = @((Invoke-Git @('-C', $normWt, 'diff', '--name-only', '--diff-filter=U') -AllowFailure).Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($conflicts.Count -gt 0) {
                Write-Output "SYNC_STATUS=CONFLICT"
                Write-Output "BASE_BRANCH=$base"
                Write-Output "CONFLICT_COUNT=$($conflicts.Count)"
                Write-Output "CONFLICT_FILES=$($conflicts -join ';')"
                exit 2
            }
        }

        Fail "git rebase --continue failed unexpectedly:`n$($cont.Combined)"
    }

    'wait-ci' {
        if ([string]::IsNullOrWhiteSpace($Pr)) { Fail "Missing required parameter: -Pr" }
        if ($TimeoutSeconds -lt 0 -or $InitialGraceSeconds -lt 0 -or $PollSeconds -lt 1) {
            Fail "Timeout and grace must be nonnegative. Poll interval must be positive."
        }

        $mainRoot = Get-PrimaryRepoRoot
        $hasWorkflows = Test-HasWorkflows $mainRoot
        $start = Get-Date
        $deadline = $start.AddSeconds($TimeoutSeconds)
        $graceDeadline = $start.AddSeconds($(if ($hasWorkflows) { $InitialGraceSeconds } else { 5 }))

        Push-Location -LiteralPath $mainRoot
        try {
            while ($true) {
                $res = Invoke-Gh @('pr', 'checks', $Pr, '--json', 'bucket,name,link,workflow,state') -AllowFailure

                $noChecks = $res.ExitCode -eq 1 -and -not $res.Output -and
                    $res.Stderr -match '(?m)^no checks reported(?: on .*)?\r?$'
                if ($noChecks) {
                    $checks = @()
                }
                elseif ($res.Output.StartsWith('[') -and $res.ExitCode -in @(0, 1, 8)) {
                    $checks = @($res.Output | ConvertFrom-Json)
                }
                else {
                    Fail "gh pr checks '$Pr' failed (exit $($res.ExitCode)):`n$($res.Combined)"
                }
                if ($checks.Count -eq 0) {
                    if (-not $noChecks -and $res.ExitCode -ne 0) { Fail "No usable check results for '$Pr'." }
                    $now = Get-Date
                    if ($deadline -lt $graceDeadline -and $now -ge $deadline) {
                        Write-Output "CI_STATUS=TIMEOUT"
                        Write-Output "TOTAL_CHECKS=0"
                        Write-Output "PENDING_COUNT=0"
                        Write-Output "PENDING_CHECKS="
                        exit 4
                    }
                    if ($now -lt $graceDeadline) {
                        $until = if ($deadline -lt $graceDeadline) { $deadline } else { $graceDeadline }
                        $interval = [Math]::Min(3, $PollSeconds) * 1000.0
                        Start-Sleep -Milliseconds ([Math]::Ceiling([Math]::Min(($until - $now).TotalMilliseconds, $interval)))
                        continue
                    }
                    Write-Output "CI_STATUS=NO_CHECKS"
                    Write-Output "TOTAL_CHECKS=0"
                    Write-Output "PASSED_COUNT=0"
                    Write-Output "FAILED_COUNT=0"
                    Write-Output "FAILED_CHECKS="
                    Write-Output "FAILED_RUN_IDS="
                    exit 0
                }

                $pending = @($checks | Where-Object { $_.bucket -eq 'pending' })
                $failed = @($checks | Where-Object { $_.bucket -in @('fail', 'cancel') })
                $passed = @($checks | Where-Object { $_.bucket -in @('pass', 'skipping') })
                if ($pending.Count + $failed.Count + $passed.Count -ne $checks.Count -or
                    ($passed.Count -eq $checks.Count -and $res.ExitCode -ne 0)) {
                    Fail "Unexpected check status from gh. Refusing to report success."
                }

                if ($pending.Count -eq 0) {
                    if ($failed.Count -gt 0) {
                        $failedNames = @($failed | ForEach-Object { if ($_.workflow) { "$($_.workflow)/$($_.name)" } else { "$($_.name)" } })
                        $runIds = @($failed | ForEach-Object { Extract-RunId ([string]$_.link) } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
                        $links = @($failed | ForEach-Object { [string]$_.link } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
                        Write-Output "CI_STATUS=FAIL"
                        Write-Output "TOTAL_CHECKS=$($checks.Count)"
                        Write-Output "PASSED_COUNT=$($passed.Count)"
                        Write-Output "FAILED_COUNT=$($failed.Count)"
                        Write-Output "FAILED_CHECKS=$($failedNames -join ';')"
                        Write-Output "FAILED_RUN_IDS=$($runIds -join ';')"
                        Write-Output "FAILED_LINKS=$($links -join ';')"
                        exit 3
                    }

                    Write-Output "CI_STATUS=PASS"
                    Write-Output "TOTAL_CHECKS=$($checks.Count)"
                    Write-Output "PASSED_COUNT=$($passed.Count)"
                    Write-Output "FAILED_COUNT=0"
                    Write-Output "FAILED_CHECKS="
                    Write-Output "FAILED_RUN_IDS="
                    exit 0
                }

                $remaining = ($deadline - (Get-Date)).TotalMilliseconds
                if ($remaining -le 0) {
                    $pendingNames = @($pending | ForEach-Object { if ($_.workflow) { "$($_.workflow)/$($_.name)" } else { "$($_.name)" } })
                    Write-Output "CI_STATUS=TIMEOUT"
                    Write-Output "TOTAL_CHECKS=$($checks.Count)"
                    Write-Output "PENDING_COUNT=$($pending.Count)"
                    Write-Output "PENDING_CHECKS=$($pendingNames -join ';')"
                    exit 4
                }

                Start-Sleep -Milliseconds ([Math]::Ceiling([Math]::Min($remaining, $PollSeconds * 1000.0)))
            }
        }
        finally {
            Pop-Location
        }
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

        $head = Get-WorktreeHead $mainRoot $normWt $Branch
        $repoUrl = (Invoke-Gh @('repo', 'view', '--json', 'url', '-q', '.url')).Output
        $fields = 'state,url,headRefName,baseRefName,headRefOid,isCrossRepository,mergeCommit'
        $prInfo = (Invoke-Gh @('pr', 'view', $Pr, '--json', $fields)).Output | ConvertFrom-Json
        if ($prInfo.state -ne 'MERGED') {
            Fail "PR '$Pr' is '$($prInfo.state)' (expected 'MERGED'). Refusing cleanup."
        }
        if (-not $repoUrl -or -not $prInfo.url.StartsWith("$repoUrl/pull/", [StringComparison]::OrdinalIgnoreCase) -or
            $prInfo.isCrossRepository -ne $false -or $prInfo.baseRefName -cne $base -or
            $prInfo.headRefName -cne $Branch -or $prInfo.headRefOid -cne $head) {
            Fail "PR '$Pr' does not match this repository, base, branch and worktree head. Refusing cleanup."
        }

        $worktreeRemoved = Remove-RegisteredWorktree -MainRoot $mainRoot -NormWt $normWt -AllowForce:$Force
        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localDeleted = $false
        if ((Invoke-Git @('-C', $mainRoot, 'rev-parse', '--verify', "refs/heads/$Branch")).Output -ceq $head) {
            Invoke-Git @('-C', $mainRoot, 'branch', '-D', $Branch) | Out-Null
            $localDeleted = $true
        }

        $remoteDeleted = Remove-MatchingRemote $mainRoot $Branch $head

        $syncRes = Sync-PrimaryAfterMerge -MainRoot $mainRoot -Base $base -AllowSwitch:$SwitchToBase
        $mergeSha = if ($null -ne $prInfo.mergeCommit -and $prInfo.mergeCommit.oid) { $prInfo.mergeCommit.oid } else { '' }

        Write-Output "PR_STATE=MERGED"
        Write-Output "PR_URL=$($prInfo.url)"
        Write-Output "MERGE_COMMIT=$mergeSha"
        Write-Output "WORKTREE_REMOVED=$($worktreeRemoved.ToString().ToLowerInvariant())"
        Write-Output "LOCAL_BRANCH_DELETED=$($localDeleted.ToString().ToLowerInvariant())"
        Write-Output "REMOTE_BRANCH_DELETED=$($remoteDeleted.ToString().ToLowerInvariant())"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BASE_COMMIT=$($syncRes.BaseCommit)"
        Write-Output "BASE_SYNCED=$($syncRes.BaseSynced.ToString().ToLowerInvariant())"
        Write-Output "ACTIVE_BRANCH=$($syncRes.ActiveBranch)"
        Write-Output "SWITCHED_TO_BASE=$($syncRes.SwitchedToBase.ToString().ToLowerInvariant())"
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
        $head = Get-WorktreeHead $mainRoot $normWt $Branch
        Remove-RegisteredWorktree -MainRoot $mainRoot -NormWt $normWt -CheckUnmerged -BaseForAhead $base -AllowForce:$Force | Out-Null
        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null

        $localDeleted = $false
        if ((Invoke-Git @('-C', $mainRoot, 'rev-parse', '--verify', "refs/heads/$Branch")).Output -ceq $head) {
            Invoke-Git @('-C', $mainRoot, 'branch', $(if ($Force) { '-D' } else { '-d' }), $Branch) | Out-Null
            $localDeleted = $true
        }

        $prClosed = $false
        $remoteDeleted = $false
        if ($IncludeRemote) {
            $openPr = Invoke-Gh @('pr', 'list', '--head', $Branch, '--base', $base, '--state', 'open',
                '--json', 'number,headRefOid,isCrossRepository', '-q', '.[0] | select(.isCrossRepository == false) | [.number,.headRefOid] | @tsv') -AllowFailure
            if ($openPr.ExitCode -eq 0 -and $openPr.Output -cmatch "^([0-9]+)`t$head$") {
                if ((Invoke-Gh @('pr', 'close', $Matches[1]) -AllowFailure).ExitCode -eq 0) {
                    $prClosed = $true
                }
            }
            $remoteDeleted = Remove-MatchingRemote $mainRoot $Branch $head
        }

        Write-Output "ABORTED=true"
        Write-Output "WORKTREE_REMOVED=$normWt"
        Write-Output "BRANCH_DELETED=$Branch"
        Write-Output "LOCAL_BRANCH_DELETED=$($localDeleted.ToString().ToLowerInvariant())"
        Write-Output "REMOTE_BRANCH_DELETED=$($remoteDeleted.ToString().ToLowerInvariant())"
        Write-Output "PR_CLOSED=$($prClosed.ToString().ToLowerInvariant())"
    }

    'cleanup' {
        $info = Assert-Preflight $BaseBranch
        $mainRoot = $info.MainRoot
        $base = $info.BaseBranch
        $worktreesRoot = Normalize-PathStr (Join-Path $mainRoot '.worktrees')

        Set-Location -LiteralPath $mainRoot

        $entries = @(Get-WorktreeEntries $mainRoot)
        $cleanedBranches = New-Object System.Collections.Generic.List[string]
        $skippedEntries = New-Object System.Collections.Generic.List[string]

        foreach ($entry in $entries) {
            if ($entry.Path -ieq $mainRoot) { continue }
            if (-not $entry.Path.StartsWith($worktreesRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) { continue }
            if ([string]::IsNullOrWhiteSpace($entry.Branch) -or $entry.Branch -eq $base) {
                $skippedEntries.Add("$($entry.Path)(detached-or-base)")
                continue
            }

            $mergedPr = Invoke-Gh @('pr', 'list', '--head', $entry.Branch, '--base', $base, '--state', 'merged', '--limit', '1',
                '--json', 'headRefOid,isCrossRepository', '-q', '.[0] | select(.isCrossRepository == false) | .headRefOid') -AllowFailure
            if ($mergedPr.ExitCode -ne 0 -or -not $mergedPr.Output) {
                $skippedEntries.Add("$($entry.Branch)(not-merged)")
                continue
            }
            if (-not (Test-Path -LiteralPath $entry.Path -PathType Container) -or
                (Get-WorktreeHead $mainRoot $entry.Path $entry.Branch) -cne $mergedPr.Output) {
                $skippedEntries.Add("$($entry.Branch)(head-mismatch)")
                continue
            }

            if ((Test-Path -LiteralPath $entry.Path) -and (-not $Force)) {
                $wtDirty = (Invoke-Git @('-C', $entry.Path, 'status', '--porcelain')).Output
                if (-not [string]::IsNullOrWhiteSpace($wtDirty)) {
                    $skippedEntries.Add("$($entry.Branch)(dirty)")
                    continue
                }
            }

            Remove-RegisteredWorktree -MainRoot $mainRoot -NormWt $entry.Path -AllowForce:$Force | Out-Null
            $ref = "refs/heads/$($entry.Branch)"
            if ((Invoke-Git @('-C', $mainRoot, 'rev-parse', '--verify', $ref)).Output -ceq $mergedPr.Output) {
                Invoke-Git @('-C', $mainRoot, 'branch', '-D', $entry.Branch) | Out-Null
            }
            Remove-MatchingRemote $mainRoot $entry.Branch $mergedPr.Output | Out-Null
            $cleanedBranches.Add($entry.Branch)
        }

        Invoke-Git @('-C', $mainRoot, 'worktree', 'prune') | Out-Null
        $syncRes = Sync-PrimaryAfterMerge -MainRoot $mainRoot -Base $base -AllowSwitch:$SwitchToBase

        Write-Output "CLEANED_COUNT=$($cleanedBranches.Count)"
        Write-Output "CLEANED_BRANCHES=$($cleanedBranches -join ';')"
        Write-Output "SKIPPED=$($skippedEntries -join ';')"
        Write-Output "BASE_BRANCH=$base"
        Write-Output "BASE_COMMIT=$($syncRes.BaseCommit)"
        Write-Output "BASE_SYNCED=$($syncRes.BaseSynced.ToString().ToLowerInvariant())"
        Write-Output "ACTIVE_BRANCH=$($syncRes.ActiveBranch)"
    }
}
