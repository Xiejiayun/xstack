<#
.SYNOPSIS
    Multi-provider image generation & editing helper for imagegen (PowerShell 5.1+ / 7+).

.DESCRIPTION
    Subcommands:
      preflight [-Provider <auto|aerial|openai-compatible|gemini>] [-BaseUrl <url>] [-ConfigDir <dir>] [-Model <id>]
      generate  -Prompt <text> [-PromptFile <path>] [-Out <path>] [-Provider <p>] [-Model <id>]
                [-Size <WxH|auto>] [-Quality <low|medium|high|auto>] [-Background <transparent|opaque|auto>]
                [-OutputFormat <png|webp|jpeg>] [-OutputCompression <1..100>] [-N <1..10>]
                [-BaseUrl <url>] [-ConfigDir <dir>] [-TimeoutSeconds <int>] [-Force]
      edit      -Image <path[,path2]> [-Mask <mask.png>] -Prompt <text> [-PromptFile <path>] [-Out <path>]
                [-Provider <p>] [-Model <id>] [-Size <WxH|auto>] [-Quality <low|medium|high|auto>]
                [-Background <transparent|opaque|auto>] [-OutputFormat <png|webp|jpeg>]
                [-OutputCompression <1..100>] [-N <1..10>] [-BaseUrl <url>] [-ConfigDir <dir>]
                [-TimeoutSeconds <int>] [-Force]
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action,

    [string]$Provider,
    [string]$Prompt,
    [string]$PromptFile,
    [string[]]$Image,
    [string]$Mask,
    [string]$Out,
    [string]$Model,
    [string]$Size,
    [string]$Quality,
    [string]$Background,
    [string]$OutputFormat,
    # Preserve the original token for strict integer validation in the shared CLI.
    [string]$OutputCompression,
    [string]$N,
    [string]$BaseUrl,
    [string]$ConfigDir,
    [string]$TimeoutSeconds,
    [switch]$Force,
    [switch]$Help,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

function Fail-WithCode([int]$Code, [string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
    exit $Code
}

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
    Fail-WithCode 1 "Node.js ('node' >= 20) is not installed or not in PATH."
}

$mjsScript = Join-Path $PSScriptRoot 'imagegen.mjs'
if (-not (Test-Path -LiteralPath $mjsScript -PathType Leaf)) {
    Fail-WithCode 1 "Core script not found: $mjsScript"
}

$cliArgs = New-Object System.Collections.Generic.List[string]

if ($Help) {
    $cliArgs.Add('--help')
}
else {
    if (-not [string]::IsNullOrWhiteSpace($Action)) {
        $cliArgs.Add($Action)
    }
    if (-not [string]::IsNullOrWhiteSpace($Provider)) {
        $cliArgs.Add("--provider=$Provider")
    }
    if (-not [string]::IsNullOrWhiteSpace($Prompt)) {
        # Pass bound values as a single argument, even for text like "--force".
        $cliArgs.Add("--prompt=$Prompt")
    }
    if (-not [string]::IsNullOrWhiteSpace($PromptFile)) {
        $cliArgs.Add("--prompt-file=$PromptFile")
    }
    if ($null -ne $Image) {
        foreach ($img in $Image) {
            if (-not [string]::IsNullOrWhiteSpace($img)) {
                $cliArgs.Add("--image=$img")
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($Mask)) {
        $cliArgs.Add("--mask=$Mask")
    }
    if (-not [string]::IsNullOrWhiteSpace($Out)) {
        $cliArgs.Add("--out=$Out")
    }
    if (-not [string]::IsNullOrWhiteSpace($Model)) {
        $cliArgs.Add("--model=$Model")
    }
    if (-not [string]::IsNullOrWhiteSpace($Size)) {
        $cliArgs.Add("--size=$Size")
    }
    if (-not [string]::IsNullOrWhiteSpace($Quality)) {
        $cliArgs.Add("--quality=$Quality")
    }
    if (-not [string]::IsNullOrWhiteSpace($Background)) {
        $cliArgs.Add("--background=$Background")
    }
    if (-not [string]::IsNullOrWhiteSpace($OutputFormat)) {
        $cliArgs.Add("--output-format=$OutputFormat")
    }
    if ($PSBoundParameters.ContainsKey('OutputCompression')) {
        $cliArgs.Add('--output-compression')
        $cliArgs.Add("$OutputCompression")
    }
    if ($PSBoundParameters.ContainsKey('N')) {
        $cliArgs.Add('--n')
        $cliArgs.Add("$N")
    }
    if (-not [string]::IsNullOrWhiteSpace($BaseUrl)) {
        $cliArgs.Add("--base-url=$BaseUrl")
    }
    if (-not [string]::IsNullOrWhiteSpace($ConfigDir)) {
        $cliArgs.Add("--config-dir=$ConfigDir")
    }
    if ($PSBoundParameters.ContainsKey('TimeoutSeconds')) {
        $cliArgs.Add('--timeout')
        $cliArgs.Add("$TimeoutSeconds")
    }
    if ($Force) {
        $cliArgs.Add('--force')
    }
    if ($null -ne $RemainingArgs) {
        foreach ($extra in $RemainingArgs) {
            $cliArgs.Add($extra)
        }
    }
}

$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $raw = & $nodeCmd.Source $mjsScript @($cliArgs.ToArray()) 2>&1
    $exitCode = $LASTEXITCODE
}
finally {
    $ErrorActionPreference = $prevEap
}

foreach ($item in @($raw)) {
    if ($null -eq $item) { continue }
    if ($item -is [System.Management.Automation.ErrorRecord]) {
        [Console]::Error.WriteLine("$($item.Exception.Message)")
    }
    else {
        Write-Output "$item"
    }
}

exit $exitCode
