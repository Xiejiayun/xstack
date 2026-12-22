<#
.SYNOPSIS
    End-to-end integration test suite for skills/worktree-autopilot/scripts/wt-flow.ps1
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$wtScript = Join-Path $repoRoot 'skills/worktree-autopilot/scripts/wt-flow.ps1'
$pwshExe = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $wtScript -PathType Leaf)) {
    throw "Script under test not found: $wtScript"
}

$tempBase = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-flow-ps1-test-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempBase -Force | Out-Null

function Assert-Eq([string]$Actual, [string]$Expected, [string]$Label, [string]$Diag = '') {
    if ($Actual -ne $Expected) {
        $extra = if ([string]::IsNullOrWhiteSpace($Diag)) { '' } else { "`nDiagnostics:`n$Diag" }
        throw "Assertion failed [$Label]: expected '$Expected', got '$Actual'$extra"
    }
}

function Exec-Git([string[]]$GitArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git @GitArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) {
        throw "git $($GitArgs -join ' ') failed (exit $code):`n$($out -join "`n")"
    }
}

function Parse-Kv([string[]]$Lines) {
    $map = @{}
    foreach ($line in @($Lines)) {
        if ($line -match '^([A-Z0-9_]+)=(.*)$') {
            $map[$Matches[1]] = $Matches[2]
        }
    }
    return $map
}

function Run-Wt([string]$WorkDir, [string[]]$ScriptArgs) {
    Push-Location -LiteralPath $WorkDir
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $wtScript @ScriptArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
        Pop-Location
    }
    $stdout = @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = @($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$($_.Exception.Message)" })
    return [PSCustomObject]@{
        ExitCode = $code
        Lines    = $stdout
        Stderr   = ($stderr -join "`n")
        Kv       = (Parse-Kv $stdout)
    }
}

try {
    # 1. Create mock 'gh' CLI that ALSO emits stderr upgrade notices to verify stderr isolation!
    $mockBin = Join-Path $tempBase 'mock-bin'
    $stateDir = Join-Path $tempBase 'mock-state'
    New-Item -ItemType Directory -Path $mockBin -Force | Out-Null
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null

    $mockGhPs1 = Join-Path $mockBin 'mock-gh.ps1'
    @'
$stateDir = $env:MOCK_GH_STATE_DIR
[Console]::Error.WriteLine("A new release of gh is available: 2.60.0 -> 2.99.0")

$cmd = if ($args.Count -ge 2) { "$($args[0]) $($args[1])" } elseif ($args.Count -ge 1) { "$($args[0])" } else { "" }

switch ($cmd) {
    'auth status' {
        Write-Output "Logged in to github.com"
        exit 0
    }
    'repo view' {
        if ($args[3] -eq 'url') { Write-Output 'https://github.com/example/repo'; exit 0 }
        $mergeMode = if (Test-Path "$stateDir/merge_mode") { (Get-Content "$stateDir/merge_mode" -Raw).Trim() } else { "rebase" }
        $squash = if ($mergeMode -eq 'squash') { 'true' } else { 'false' }
        $rebase = if ($mergeMode -eq 'rebase') { 'true' } else { 'false' }
        Write-Output "{`"defaultBranchRef`":{`"name`":`"main`"},`"squashMergeAllowed`":$squash,`"rebaseMergeAllowed`":$rebase,`"mergeCommitAllowed`":true,`"deleteBranchOnMerge`":false}"
        exit 0
    }
    'pr view' {
        $prState = if (Test-Path "$stateDir/pr_state") { (Get-Content "$stateDir/pr_state" -Raw).Trim() } else { "MERGED" }
        @{
            state = $prState; url = 'https://github.com/example/repo/pull/42'
            headRefName = 'feat/alpha'; baseRefName = 'main'
            headRefOid = (Get-Content -Raw "$stateDir/pr_head").Trim()
            isCrossRepository = $false; mergeCommit = @{ oid = 'deadbeef12345678' }
        } | ConvertTo-Json -Compress
        exit 0
    }
    'pr checks' {
        $ciMode = if (Test-Path "$stateDir/ci_mode") { (Get-Content "$stateDir/ci_mode" -Raw).Trim() } else { "pass" }
        if ($ciMode -eq 'none') {
            [Console]::Error.WriteLine("no checks reported on the 'feat/test' branch")
            exit 1
        }
        elseif ($ciMode -eq 'unknown') {
            Write-Output '[{"bucket":"other","name":"build","workflow":"CI","link":""}]'
            exit 0
        }
        elseif ($ciMode -eq 'named_failure') {
            Write-Output '[{"bucket":"fail","name":"no checks reported","workflow":"CI","link":""}]'
            exit 1
        }
        elseif ($ciMode -eq 'pending') {
            Write-Output '[{"bucket":"pending","name":"build","workflow":"CI","link":""}]'
            exit 8
        }
        elseif ($ciMode -eq 'pending_then_pass') {
            Set-Content -Path "$stateDir/ci_mode" -Value "pass"
            Write-Output '[{"bucket":"pending","name":"build","workflow":"CI","link":"https://github.com/example/repo/actions/runs/777/job/1","state":"IN_PROGRESS"}]'
            exit 8
        }
        elseif ($ciMode -eq 'fail') {
            Write-Output '[{"bucket":"fail","name":"unit-test","workflow":"CI","link":"https://github.com/example/repo/actions/runs/987654/job/2","state":"FAILURE"}]'
            exit 1
        }
        else {
            Write-Output '[{"bucket":"pass","name":"unit-test","workflow":"CI","link":"https://github.com/example/repo/actions/runs/123456/job/1","state":"SUCCESS"}]'
            exit 0
        }
    }
    'pr list' {
        $headIdx = [Array]::IndexOf($args, '--head')
        $stateIdx = [Array]::IndexOf($args, '--state')
        $headBranch = if ($headIdx -ge 0 -and ($headIdx + 1) -lt $args.Count) { $args[$headIdx + 1] } else { '' }
        $reqState = if ($stateIdx -ge 0 -and ($stateIdx + 1) -lt $args.Count) { $args[$stateIdx + 1] } else { '' }

        if ($reqState -eq 'merged' -and $headBranch -in @('feat/stale-merged', 'feat/reused')) {
            git rev-parse origin/main
            exit 0
        }
        if ($reqState -eq 'open' -and $headBranch -eq 'feat/abort-me') {
            Write-Output "55`t$(git rev-parse origin/main)"
            exit 0
        }
        exit 0
    }
    'pr close' {
        Set-Content -Path "$stateDir/closed_pr" -Value "$($args[2])"
        exit 0
    }
    default {
        exit 0
    }
}
'@ | Set-Content -LiteralPath $mockGhPs1 -Encoding UTF8

    $isWin = ($env:OS -eq 'Windows_NT') -or ([System.Environment]::OSVersion.Platform -eq 'Win32NT')
    if ($isWin) {
        $ghCmd = Join-Path $mockBin 'gh.cmd'
        "@echo off`r`n`"$pwshExe`" -NoProfile -ExecutionPolicy Bypass -File `"$mockGhPs1`" %*`r`n" | Set-Content -LiteralPath $ghCmd -Encoding ASCII
    }
    else {
        $ghSh = Join-Path $mockBin 'gh'
        "#!/usr/bin/env bash`nexec `"$pwshExe`" -NoProfile -ExecutionPolicy Bypass -File `"$mockGhPs1`" `"`$@`"`n" | Set-Content -LiteralPath $ghSh -Encoding UTF8
        chmod +x $ghSh
    }

    $origPath = $env:PATH
    $env:PATH = "$mockBin$([System.IO.Path]::PathSeparator)$origPath"
    $env:MOCK_GH_STATE_DIR = $stateDir

    # 2. Initialize bare origin + primary repo + peer clone (to simulate upstream advances)
    $originBare = Join-Path $tempBase 'origin.git'
    $mainRepo = Join-Path $tempBase 'main-repo'
    $peerRepo = Join-Path $tempBase 'peer-repo'

    Exec-Git @('init', '--bare', '--initial-branch=main', $originBare)
    Exec-Git @('clone', $originBare, $mainRepo)
    Exec-Git @('-C', $mainRepo, 'config', 'user.name', 'Test Bot')
    Exec-Git @('-C', $mainRepo, 'config', 'user.email', 'bot@example.com')
    Exec-Git @('-C', $mainRepo, 'config', 'core.autocrlf', 'false')
    Exec-Git @('-C', $mainRepo, 'config', 'core.safecrlf', 'false')

    New-Item -ItemType Directory -Path (Join-Path $mainRepo '.github/workflows') -Force | Out-Null
    "name: CI" | Set-Content -LiteralPath (Join-Path $mainRepo '.github/workflows/ci.yml') -Encoding UTF8
    "## Summary" | Set-Content -LiteralPath (Join-Path $mainRepo '.github/pull_request_template.md') -Encoding UTF8
    "line1`nline2`nline3`n" | Set-Content -LiteralPath (Join-Path $mainRepo 'app.txt') -Encoding UTF8
    ".env*" | Set-Content -LiteralPath (Join-Path $mainRepo '.gitignore') -Encoding UTF8
    Exec-Git @('-C', $mainRepo, 'add', '-A')
    Exec-Git @('-C', $mainRepo, 'commit', '-m', 'chore: initial commit')
    Exec-Git @('-C', $mainRepo, 'push', '-u', 'origin', 'main')

    # Untracked .env in MAIN_ROOT + user switches to an active WIP branch in MAIN_ROOT
    "SECRET_TOKEN=abc123" | Set-Content -LiteralPath (Join-Path $mainRepo '.env.local') -Encoding UTF8
    Exec-Git @('-C', $mainRepo, 'checkout', '-b', 'feat/user-wip-branch')

    Exec-Git @('clone', $originBare, $peerRepo)
    Exec-Git @('-C', $peerRepo, 'config', 'user.name', 'Peer Dev')
    Exec-Git @('-C', $peerRepo, 'config', 'user.email', 'peer@example.com')
    Exec-Git @('-C', $peerRepo, 'config', 'core.autocrlf', 'false')
    Exec-Git @('-C', $peerRepo, 'config', 'core.safecrlf', 'false')

    # Test 1: Preflight (verifies stderr isolation, merge policy detection, PR template, workflows, env files)
    Write-Output "[1/6] Testing preflight..."
    $pre = Run-Wt $mainRepo @('preflight')
    Assert-Eq "$($pre.ExitCode)" "0" "preflight exit"
    Assert-Eq $pre.Kv['BASE_BRANCH'] "main" "preflight BASE_BRANCH"
    Assert-Eq $pre.Kv['PRIMARY_BRANCH'] "feat/user-wip-branch" "preflight PRIMARY_BRANCH"
    Assert-Eq $pre.Kv['RECOMMENDED_MERGE'] "rebase" "preflight RECOMMENDED_MERGE"
    Assert-Eq $pre.Kv['HAS_WORKFLOWS'] "true" "preflight HAS_WORKFLOWS"
    Assert-Eq $pre.Kv['PR_TEMPLATE'] ".github/pull_request_template.md" "preflight PR_TEMPLATE"
    Assert-Eq $pre.Kv['ENV_FILES_IN_MAIN'] ".env.local" "preflight ENV_FILES_IN_MAIN"

    # Test 2: Start with -CopyEnv
    Write-Output "[2/6] Testing start with -CopyEnv..."
    $st = Run-Wt $mainRepo @('start', '-Branch', 'feat/alpha', '-CopyEnv')
    Assert-Eq "$($st.ExitCode)" "0" "start exit" "$($st.Lines -join "`n")`n$($st.Stderr)"
    $wtAlpha = $st.Kv['WORKTREE_PATH']
    Assert-Eq $st.Kv['ENV_FILES_COPIED'] ".env.local" "start ENV_FILES_COPIED"
    Assert-Eq (Test-Path -LiteralPath (Join-Path $wtAlpha '.env.local')).ToString() "True" "copied .env.local exists"
    Exec-Git @('-C', $wtAlpha, 'config', 'user.name', 'WT Bot')
    Exec-Git @('-C', $wtAlpha, 'config', 'user.email', 'wt@example.com')
    Exec-Git @('-C', $wtAlpha, 'config', 'core.autocrlf', 'false')
    Exec-Git @('-C', $wtAlpha, 'config', 'core.safecrlf', 'false')

    # Test 3: Sync conflict (exit 2) + marker check rejection + continue (exit 0)
    Write-Output "[3/6] Testing sync conflict (exit 2) & continue..."
    "line1`nour-alpha-change`nline3`n" | Set-Content -LiteralPath (Join-Path $wtAlpha 'app.txt') -Encoding UTF8
    Exec-Git @('-C', $wtAlpha, 'add', 'app.txt')
    Exec-Git @('-C', $wtAlpha, 'commit', '-m', 'feat: alpha change')

    # Peer pushes conflicting change to origin/main
    "line1`nupstream-peer-change`nline3`n" | Set-Content -LiteralPath (Join-Path $peerRepo 'app.txt') -Encoding UTF8
    Exec-Git @('-C', $peerRepo, 'add', 'app.txt')
    Exec-Git @('-C', $peerRepo, 'commit', '-m', 'feat: peer change')
    Exec-Git @('-C', $peerRepo, 'push', 'origin', 'main')

    $sy = Run-Wt $mainRepo @('sync', '-WorktreePath', $wtAlpha)
    Assert-Eq "$($sy.ExitCode)" "2" "sync conflict exit code"
    Assert-Eq $sy.Kv['SYNC_STATUS'] "CONFLICT" "sync SYNC_STATUS"
    Assert-Eq $sy.Kv['CONFLICT_FILES'] "app.txt" "sync CONFLICT_FILES"

    # Verify diff3 marker '|||||||' is present
    $conflictContent = Get-Content -LiteralPath (Join-Path $wtAlpha 'app.txt') -Raw
    if ($conflictContent -notmatch '\|\|\|\|\|\|\|') {
        throw "Expected diff3 conflict marker '|||||||' in app.txt"
    }

    # Resolve conflict cleanly and run continue
    "line1`nupstream-peer-change`nour-alpha-change`nline3`n" | Set-Content -LiteralPath (Join-Path $wtAlpha 'app.txt') -Encoding UTF8
    Exec-Git @('-C', $wtAlpha, 'add', 'app.txt')
    $cont = Run-Wt $mainRepo @('continue', '-WorktreePath', $wtAlpha)
    Assert-Eq "$($cont.ExitCode)" "0" "continue exit code"
    Assert-Eq $cont.Kv['SYNC_STATUS'] "REBASED" "continue SYNC_STATUS"

    # Push branch and simulate merge on origin/main
    Exec-Git @('-C', $wtAlpha, 'push', '-u', 'origin', 'feat/alpha')

    # Test 4: wait-ci (pending -> pass, and fail exit 3)
    Write-Output "[4/6] Testing wait-ci polling..."
    Set-Content -Path "$stateDir/ci_mode" -Value "pending_then_pass"
    $ciPass = Run-Wt $mainRepo @('wait-ci', '-Pr', '42', '-PollSeconds', '1', '-InitialGraceSeconds', '2')
    Assert-Eq "$($ciPass.ExitCode)" "0" "wait-ci pass exit"
    Assert-Eq $ciPass.Kv['CI_STATUS'] "PASS" "wait-ci CI_STATUS=PASS"

    Set-Content -Path "$stateDir/ci_mode" -Value "fail"
    $ciFail = Run-Wt $mainRepo @('wait-ci', '-Pr', '42', '-PollSeconds', '1', '-InitialGraceSeconds', '2')
    Assert-Eq "$($ciFail.ExitCode)" "3" "wait-ci fail exit 3"
    Assert-Eq $ciFail.Kv['CI_STATUS'] "FAIL" "wait-ci CI_STATUS=FAIL"
    Assert-Eq $ciFail.Kv['FAILED_RUN_IDS'] "987654" "wait-ci FAILED_RUN_IDS"

    function Test-CiMode([string]$Mode, [int]$Expected, [int]$Grace) {
        Set-Content -LiteralPath "$stateDir/ci_mode" -Value $Mode
        $result = Run-Wt $mainRepo @('wait-ci', '-Pr', '42', '-TimeoutSeconds', '0', '-InitialGraceSeconds', "$Grace")
        Assert-Eq "$($result.ExitCode)" "$Expected" "wait-ci $Mode (grace $Grace)" $result.Stderr
        return $result.Kv
    }
    Test-CiMode 'unknown' 1 0 | Out-Null
    Assert-Eq (Test-CiMode 'named_failure' 3 0)['FAILED_CHECKS'] 'CI/no checks reported' "name is data"
    Assert-Eq (Test-CiMode 'pending' 4 0)['PENDING_CHECKS'] 'CI/build' "pending name"
    Assert-Eq (Test-CiMode 'none' 4 30)['CI_STATUS'] 'TIMEOUT' "timeout during registration"
    Assert-Eq (Test-CiMode 'none' 0 0)['CI_STATUS'] 'NO_CHECKS' "registration complete"

    # Test 5: finish (preserves active branch feat/user-wip-branch in MAIN_ROOT while updating local main ref!)
    Write-Output "[5/6] Testing finish non-disruptive branch preservation..."
    Set-Content -Path "$stateDir/pr_state" -Value "MERGED"
    # Remove untracked .env.local inside worktree or pass -Force (test -Force handling for copied .env.local)
    git -C $mainRepo rev-parse origin/main | Set-Content "$stateDir/pr_head"
    $wrongHead = Run-Wt $mainRepo @('finish', '-Pr', '42', '-WorktreePath', $wtAlpha, '-Branch', 'feat/alpha', '-Force')
    Assert-Eq "$($wrongHead.ExitCode)" "1" "finish rejects stale PR head"
    Assert-Eq (Test-Path -LiteralPath $wtAlpha).ToString() "True" "mismatched head preserved"
    git -C $wtAlpha rev-parse HEAD | Set-Content "$stateDir/pr_head"
    $fin = Run-Wt $mainRepo @('finish', '-Pr', '42', '-WorktreePath', $wtAlpha, '-Branch', 'feat/alpha', '-Force')
    Assert-Eq "$($fin.ExitCode)" "0" "finish exit"
    Assert-Eq $fin.Kv['PR_STATE'] "MERGED" "finish PR_STATE"
    Assert-Eq $fin.Kv['WORKTREE_REMOVED'] "true" "finish WORKTREE_REMOVED"
    Assert-Eq $fin.Kv['LOCAL_BRANCH_DELETED'] "true" "finish LOCAL_BRANCH_DELETED"
    Assert-Eq $fin.Kv['REMOTE_BRANCH_DELETED'] "true" "finish REMOTE_BRANCH_DELETED"
    Assert-Eq $fin.Kv['ACTIVE_BRANCH'] "feat/user-wip-branch" "finish preserved user active branch"
    Assert-Eq $fin.Kv['SWITCHED_TO_BASE'] "false" "finish did not switch user branch"
    Assert-Eq $fin.Kv['BASE_SYNCED'] "true" "finish synced local main ref in background"

    # Test 6: abort (-IncludeRemote) & cleanup (stale merged worktrees)
    Write-Output "[6/6] Testing abort (-IncludeRemote) & cleanup..."
    $stAbort = Run-Wt $mainRepo @('start', '-Branch', 'feat/abort-me')
    $wtAbort = $stAbort.Kv['WORKTREE_PATH']
    Exec-Git @('-C', $wtAbort, 'push', '-u', 'origin', 'feat/abort-me')
    $ab = Run-Wt $mainRepo @('abort', '-WorktreePath', $wtAbort, '-Branch', 'feat/abort-me', '-IncludeRemote')
    Assert-Eq "$($ab.ExitCode)" "0" "abort exit"
    Assert-Eq $ab.Kv['REMOTE_BRANCH_DELETED'] "true" "abort REMOTE_BRANCH_DELETED"
    Assert-Eq $ab.Kv['PR_CLOSED'] "true" "abort PR_CLOSED"

    $stStale = Run-Wt $mainRepo @('start', '-Branch', 'feat/stale-merged')
    $stKeep = Run-Wt $mainRepo @('start', '-Branch', 'feat/still-open')
    $wrongPath = Run-Wt $mainRepo @('abort', '-WorktreePath', $stKeep.Kv['WORKTREE_PATH'], '-Branch', 'feat/stale-merged', '-Force')
    Assert-Eq "$($wrongPath.ExitCode)" "1" "abort rejects a mismatched worktree and branch"
    $stReused = Run-Wt $mainRepo @('start', '-Branch', 'feat/reused')
    Exec-Git @('-C', $stReused.Kv['WORKTREE_PATH'], 'commit', '--allow-empty', '-m', 'work after the old PR')
    # Preserve a remote branch advanced by a peer since its local head was merged.
    Exec-Git @('-C', $stReused.Kv['WORKTREE_PATH'], 'push', 'origin', 'HEAD:refs/heads/feat/stale-merged')
    $cl = Run-Wt $mainRepo @('cleanup')
    Assert-Eq (git -C $originBare rev-parse refs/heads/feat/stale-merged) (git -C $stReused.Kv['WORKTREE_PATH'] rev-parse HEAD) "preserve advanced remote"
    Assert-Eq (Test-Path -LiteralPath $stReused.Kv['WORKTREE_PATH']).ToString() "True" "reused worktree kept"
    Assert-Eq "$($cl.ExitCode)" "0" "cleanup exit"
    Assert-Eq $cl.Kv['CLEANED_COUNT'] "1" "cleanup CLEANED_COUNT"
    Assert-Eq $cl.Kv['CLEANED_BRANCHES'] "feat/stale-merged" "cleanup CLEANED_BRANCHES"
    Assert-Eq (Test-Path -LiteralPath $stStale.Kv['WORKTREE_PATH']).ToString() "False" "stale worktree removed"
    Assert-Eq (Test-Path -LiteralPath $stKeep.Kv['WORKTREE_PATH']).ToString() "True" "open worktree kept"

    Write-Output "ALL PowerShell wt-flow tests passed!"
}
finally {
    if ($null -ne $origPath) { $env:PATH = $origPath }
    Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
}
