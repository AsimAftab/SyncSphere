#Requires -Version 5.1
<#
.SYNOPSIS
    Pre-publish verification suite for the SyncSphere monorepo.
.DESCRIPTION
    Runs typechecking, builds, unit/integration tests, and package publish dry-runs
    across both @syncsphere/node-idempotency (npm) and sync_sphere (pub.dev),
    then prints a consolidated pass/fail summary for morning publishing.
#>

$ErrorActionPreference = 'Continue'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$NodePkgDir = Join-Path $RepoRoot 'packages\node-idempotency'
$FlutterPkgDir = Join-Path $RepoRoot 'packages\flutter_sync_engine'

$Results = [System.Collections.Generic.List[PSCustomObject]]::new()

function Invoke-VerificationStep {
    param(
        [Parameter(Mandatory = $true)][string]$Package,
        [Parameter(Mandatory = $true)][string]$StepName,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][scriptblock]$Command
    )

    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Cyan
    Write-Host "[$Package] $StepName" -ForegroundColor Cyan
    Write-Host "  Directory : $WorkingDirectory" -ForegroundColor DarkGray
    Write-Host "================================================================================" -ForegroundColor Cyan

    $Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $Passed = $false
    $ExitCode = 1

    Push-Location $WorkingDirectory
    try {
        & $Command
        $ExitCode = $LASTEXITCODE
        if ($null -eq $ExitCode) {
            $ExitCode = 0
        }
        $Passed = ($ExitCode -eq 0)
    } catch {
        Write-Host "Exception during step '$StepName': $_" -ForegroundColor Red
        $Passed = $false
        $ExitCode = 1
    } finally {
        Pop-Location
        $Stopwatch.Stop()
    }

    $DurationSec = [Math]::Round($Stopwatch.Elapsed.TotalSeconds, 2)
    if ($Passed) {
        Write-Host "  -> PASS ($($DurationSec)s)" -ForegroundColor Green
    } else {
        Write-Host "  -> FAIL (Exit code: $ExitCode, $($DurationSec)s)" -ForegroundColor Red
    }

    $Results.Add([PSCustomObject]@{
        Package  = $Package
        Step     = $StepName
        Status   = if ($Passed) { 'PASS' } else { 'FAIL' }
        Duration = "$($DurationSec)s"
        Passed   = $Passed
    })
}

Write-Host "Starting SyncSphere Pre-Publish Verification Suite..." -ForegroundColor White

# 1. @syncsphere/node-idempotency checks
Invoke-VerificationStep -Package '@syncsphere/node-idempotency' -StepName 'npm run typecheck' -WorkingDirectory $NodePkgDir -Command {
    npm run typecheck
}

Invoke-VerificationStep -Package '@syncsphere/node-idempotency' -StepName 'npm run build' -WorkingDirectory $NodePkgDir -Command {
    npm run build
}

Invoke-VerificationStep -Package '@syncsphere/node-idempotency' -StepName 'npm test' -WorkingDirectory $NodePkgDir -Command {
    npm test
}

Invoke-VerificationStep -Package '@syncsphere/node-idempotency' -StepName 'npm pack --dry-run' -WorkingDirectory $NodePkgDir -Command {
    npm pack --dry-run
}

# 2. sync_sphere (Flutter) checks
Invoke-VerificationStep -Package 'sync_sphere' -StepName 'flutter analyze' -WorkingDirectory $FlutterPkgDir -Command {
    flutter analyze
}

Invoke-VerificationStep -Package 'sync_sphere' -StepName 'flutter test' -WorkingDirectory $FlutterPkgDir -Command {
    flutter test
}

Invoke-VerificationStep -Package 'sync_sphere' -StepName 'flutter pub publish --dry-run' -WorkingDirectory $FlutterPkgDir -Command {
    flutter pub publish --dry-run
}

# 3. Consolidated Summary
Write-Host ""
Write-Host "================================================================================" -ForegroundColor White
Write-Host "                     SYNCSPHERE PRE-PUBLISH SUMMARY                             " -ForegroundColor White
Write-Host "================================================================================" -ForegroundColor White

$Results | Select-Object Package, Step, Status, Duration | Format-Table -AutoSize

$FailedSteps = @($Results | Where-Object { -not $_.Passed })
if ($FailedSteps.Count -eq 0) {
    Write-Host "ALL $($Results.Count) VERIFICATION CHECKS PASSED! Ready for morning publish:" -ForegroundColor Green
    Write-Host "  1. cd `"$NodePkgDir`" && npm publish --access public" -ForegroundColor Gray
    Write-Host "  2. cd `"$FlutterPkgDir`" && flutter pub publish" -ForegroundColor Gray
    exit 0
} else {
    Write-Host "$($FailedSteps.Count) of $($Results.Count) verification check(s) FAILED. Fix issues before publishing." -ForegroundColor Red
    exit 1
}
