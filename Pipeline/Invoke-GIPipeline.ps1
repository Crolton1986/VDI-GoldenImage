<#
.SYNOPSIS
  Golden image pipeline entry point (run on the management server, PowerShell 7 + VMware PowerCLI).
.DESCRIPTION
  -Stage All        new run: Preflight, Maintain, Snapshot, TestPush, Validate, then the approval gate
  -Stage <name>     re-run one stage of an existing run (-RunId, default: newest run)
  -Stage PostCheck  check production after the maintenance window (schedule this; safe to run repeatedly). Also runs the
                    snapshot cleanup when it is due and the time is inside Snapshots.CleanupWindow.
  -Stage Cleanup    snapshot cleanup only (lane 5); -Force runs it outside the window and when nothing is due
  -Stage Rollback   without -PoolName: every production pool back to the rollback snapshot N-1 (or -SnapshotName), and the
                    snapshot production leaves is tagged rolled back and kept. With -PoolName: that pool only
  -Stage Status     print the newest runs
  -FromStage <name> continue an existing run (-RunId) from that stage through Validate
  -FromStep <id>    with -FromStage Maintain or -Stage Maintain: resume Maintain at that sub-step (e.g. Pkg:Horizon;
                    DriftCheck restarts it). Only useful with GoldenImage.RevertOnFailure off: by default a failed
                    Maintain reverts the golden VM to its start snapshot, so the next attempt starts over.
  -StartSnapshot <name>  with -Stage All: start from this snapshot instead of the production snapshot
  -FixForwardFrom <run>  with -Stage All: the run failed on the test pool; start on its snapshot N and seal N.1
  -RedoFrom <run>        with -Stage All: the run failed on the test pool; abandon its snapshot and start over from production
  -ForceReinstall        reinstall the selected packages even when the installed version is current (passes -Force to the guest script)
  -FromRequest      run the request queued by the dashboard (state/<imageId>/run-request.json); used by the VDI-GI-Runner task
  -ImageId <id>     the golden image to work on. Without it: one image = that image; several images = All, PostCheck, Status
                    and -FromRequest go through every image in turn (paused images are skipped for All), other stages need -ImageId.
  Every invocation except Status holds state/pipeline.lock, so scheduled, CLI and dashboard runs never overlap.
.EXAMPLE
  PS> .\Invoke-GIPipeline.ps1 -FromStage TestPush -RunId 20261124-213005
.EXAMPLE
  PS> .\Invoke-GIPipeline.ps1 -FromStage Maintain -FromStep Pkg:Horizon -RunId 20261124-213005
.EXAMPLE
  PS> .\Invoke-GIPipeline.ps1 -Stage All
.EXAMPLE
  PS> .\Invoke-GIPipeline.ps1 -Stage Validate -RunId 20261124-213005
.EXAMPLE
  PS> .\Invoke-GIPipeline.ps1 -Stage Rollback -PoolName PRD-W11 -RunId 20261124-213005
.NOTES
  Exit codes: 0 ok, 1 failed, 3 PostCheck not finished yet or pipeline busy (try again later).
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'Preflight', 'Maintain', 'Snapshot', 'TestPush', 'Validate', 'PostCheck', 'Cleanup', 'Rollback', 'Status')]
    [string] $Stage = 'All',
    [ValidatePattern('^\d{8}-\d{6}$')] [string] $RunId,
    [string] $ConfigPath,
    [string] $PoolName,
    [string] $SnapshotName,
    [switch] $ForceLogoff,
    [ValidateSet('Preflight', 'Maintain', 'Snapshot', 'TestPush', 'Validate')] [string] $FromStage,
    [ValidatePattern('^[A-Za-z]+(:[A-Za-z]+)?$')] [string] $FromStep,
    [switch] $FromRequest,
    [ValidatePattern('^[\w .:()+-]{1,80}$')] [string] $StartSnapshot,
    [switch] $ForceReinstall,
    [ValidatePattern('^\d{8}-\d{6}$')] [string] $FixForwardFrom,
    [ValidatePattern('^\d{8}-\d{6}$')] [string] $RedoFrom,
    [switch] $Force,
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')] [string] $ImageId
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'VDI-GIPipeline.psd1') -Force
$rootArgs = @{}; if ($ConfigPath) { $rootArgs.Path = $ConfigPath }
$rootConfig = Get-GIConfig @rootArgs
# The dashboard migrates a single-image config at startup; until then the legacy layout (state in the root folders) still works
$images = @(Get-GIImageEntries -Config $rootConfig)
if (-not $ImageId) {
    if ($images.Count -eq 1) { $ImageId = $images[0].Id }
    elseif ($images.Count -eq 0) { throw 'No golden images are configured.' }
    elseif ($Stage -in 'All', 'PostCheck', 'Cleanup', 'Status' -or $FromRequest) {
        # Several images: run each in turn in its own process so locks and state stay per image
        $worst = 0
        foreach ($img in $images) {
            if ($Stage -eq 'All' -and -not $FromRequest -and $img.Paused) { Write-Host "Skipping paused image '$($img.Id)'."; continue }
            $argList = @{}
            foreach ($k in $PSBoundParameters.Keys) { $argList[$k] = $PSBoundParameters[$k] }
            $argList.ImageId = $img.Id
            & $PSCommandPath @argList
            if ($LASTEXITCODE -gt $worst) { $worst = $LASTEXITCODE }
        }
        exit $worst
    }
    else { throw "More than one golden image is configured; pass -ImageId ($(($images | ForEach-Object { $_.Id }) -join ', '))." }
}
$config = Get-GIImageConfig -Config $rootConfig -ImageId $ImageId
if ($config.ImagePaused -and $Stage -eq 'All' -and -not $FromRequest -and -not $FromStage) { Write-Warning "Golden image '$ImageId' is paused."; exit 0 }

if ($Stage -eq 'Status') {
    Get-GIRunList -Config $config -Last 10 |
        Select-Object runId, goldenVm, status, currentStage, progress, updatedAt | Format-Table -AutoSize | Out-Host
    exit 0
}

$requestedBy = "$env:USERDOMAIN\$env:USERNAME"
if ($FromRequest -and -not (Get-GIPendingRunRequest -Config $config)) { Write-Host 'No queued request.'; exit 0 }

# Take the lock before consuming a queued request, so a busy pipeline leaves the request queued
$lockStage = if ($FromRequest) { 'Request' } elseif ($FromStage) { "From$FromStage" } else { $Stage }
try {
    Enter-GIPipelineLock -Config $config -Stage $lockStage -RunId $RunId -RequestedBy $requestedBy
} catch {
    Write-Warning $_.Exception.Message
    # Busy is normal for the hourly PostCheck while a long run is going; for anything else it's an error
    exit $(if ($Stage -eq 'PostCheck' -and -not $FromRequest) { 3 } else { 1 })
}

if ($FromRequest) {
    try {
        $req = Read-GIRunRequest -Config $config
    } catch {
        Exit-GIPipelineLock -Config $config
        Write-Error "Queued request rejected: $($_.Exception.Message)" -ErrorAction Continue
        exit 1
    }
    if (-not $req) { Exit-GIPipelineLock -Config $config; Write-Host 'No queued request.'; exit 0 }
    $requestedBy = [string]$req.requestedBy
    switch ($req.action) {
        'All'       { $Stage = 'All' }
        'FromStage' { $FromStage = $req.stage; $RunId = $req.runId; if ($req.PSObject.Properties['step'] -and $req.step) { $FromStep = [string]$req.step } }
        'Stage'     { $Stage = $req.stage; $RunId = $req.runId; if ($req.PSObject.Properties['step'] -and $req.step) { $FromStep = [string]$req.step } }
        'PostCheck' { $Stage = 'PostCheck' }
        'Rollback'  { $Stage = 'Rollback'; $PoolName = [string]$req.pool; $SnapshotName = $req.snapshotName; $ForceLogoff = [bool]$req.forceLogoff }
    }
    $lockStage = if ($FromStage) { "From$FromStage" } else { $Stage }
    if ($req.PSObject.Properties['startSnapshot'] -and $req.startSnapshot) { $StartSnapshot = [string]$req.startSnapshot }
    if ($req.PSObject.Properties['fixForwardFrom'] -and $req.fixForwardFrom) { $FixForwardFrom = [string]$req.fixForwardFrom }
    if ($req.PSObject.Properties['redoFrom'] -and $req.redoFrom) { $RedoFrom = [string]$req.redoFrom }
    if ($req.PSObject.Properties['forceReinstall'] -and $req.forceReinstall) { $ForceReinstall = $true }
    Set-GIPipelineLockInfo -Config $config -Stage $lockStage -RunId $RunId -RequestedBy $requestedBy
    Write-Host "Running queued request $($req.id): $($req.action) from $requestedBy"
}
if ($FromStage -and -not $RunId) { Exit-GIPipelineLock -Config $config; throw '-FromStage needs -RunId.' }
if (($FixForwardFrom -or $RedoFrom) -and ($Stage -ne 'All' -or $FromStage)) { Exit-GIPipelineLock -Config $config; throw '-FixForwardFrom and -RedoFrom start a new run: use them with -Stage All.' }
if ($FixForwardFrom -and $RedoFrom) { Exit-GIPipelineLock -Config $config; throw 'Pick one of -FixForwardFrom and -RedoFrom.' }
if ($FixForwardFrom -and $StartSnapshot) { Exit-GIPipelineLock -Config $config; throw '-FixForwardFrom starts on that run''s snapshot; leave out -StartSnapshot.' }
if ($FromStep -and -not ($FromStage -eq 'Maintain' -or (-not $FromStage -and $Stage -eq 'Maintain'))) {
    Exit-GIPipelineLock -Config $config; throw '-FromStep only works with -FromStage Maintain or -Stage Maintain.'
}

function Resolve-Run {
    if ($RunId) { return Get-GIRun -Config $config -RunId $RunId }
    $latest = Get-GIRunList -Config $config -Last 1
    if (-not $latest) { throw 'No runs found; start one with -Stage All.' }
    return $latest
}

$run = $null
$exit = 0
try {
    if ($Stage -eq 'Rollback') {
        Connect-GIServices -Config $config -SkipAppVolumes
        $r = if ($PoolName) { Invoke-GIRollback -Config $config -PoolName $PoolName -SnapshotName $SnapshotName -ForceLogoff:$ForceLogoff -RunId $RunId }
             else { Invoke-GIRollbackProduction -Config $config -SnapshotName $SnapshotName -ForceLogoff:$ForceLogoff -RunId $RunId }
        $r | Format-List | Out-Host
    }
    elseif ($Stage -eq 'Cleanup') {
        Connect-GIServices -Config $config -SkipAppVolumes
        $c = Invoke-GISnapshotCleanup -Config $config -Force:$Force
        Write-Host $(if ($c.Ran) { $c.Message } else { "Snapshot cleanup not run: $($c.Reason)" })
        if ($c.Ran -and @($c.Attention).Count) { $exit = 1 }
    }
    elseif ($Stage -eq 'PostCheck') {
        # Check every Scheduled run (normally one); PostCheck sends its own reports
        $scheduled = @(Get-GIRunList -Config $config | Where-Object status -eq 'Scheduled')
        if ($RunId) { $scheduled = @(Resolve-Run) }
        if (-not $scheduled) {
            Write-Host 'No scheduled runs to check.'
        } else {
            Connect-GIServices -Config $config -SkipAppVolumes
            foreach ($r in $scheduled) {
                if (-not (Invoke-GIStagePostCheck -Config $config -Run $r)) { $exit = 3 }
            }
        }
        # The hourly PostCheck task also carries the off-hours snapshot cleanup (lane 5)
        if ((Get-GISnapshotState -Config $config).cleanupDue) {
            if (-not $scheduled) { Connect-GIServices -Config $config -SkipAppVolumes }
            $c = Invoke-GISnapshotCleanup -Config $config
            Write-Host $(if ($c.Ran) { $c.Message } else { "Snapshot cleanup not run yet: $($c.Reason)" })
        }
    }
    else {
        $all = @('Preflight', 'Maintain', 'Snapshot', 'TestPush', 'Validate')
        $stages = if ($FromStage) { $all[$all.IndexOf($FromStage)..($all.Count - 1)] }
                  elseif ($Stage -eq 'All') { $all }
                  else { @($Stage) }
        $run = if ($Stage -eq 'All' -and -not $FromStage) { New-GIRun -Config $config } else { Resolve-Run }
        if ($run.status -in 'Scheduled', 'Completed', 'RolledBack') { throw "Run $($run.runId) is $($run.status); start a new run instead." }
        if ($run.status -eq 'TestFailed') {
            # Retry of a test failure: only TestPush or Validate, and only while no fix forward or redo has followed it
            $tf = Get-GIRunProp $run 'testFailed'
            if ($tf -and (Get-GIObjProp $tf 'resolution' $null)) { throw "Run $($run.runId) was already followed up by run $((Get-GIObjProp $tf 'resolution' $null).runId)." }
            if (@($stages | Where-Object { $_ -notin 'TestPush', 'Validate' }).Count) { throw "Run $($run.runId) failed on the test pool; retry it from TestPush or Validate, or start a fix forward or redo." }
            Set-GIRunField -Run $run -Name 'testFailed' -Value $null
        }
        $run.goldenVm = $config.GoldenImage.VmName
        $optArgs = @{ Config = $config; Run = $run }
        if ($StartSnapshot) { $optArgs.StartSnapshot = $StartSnapshot }
        if ($ForceReinstall) { $optArgs.ForceReinstall = $true }
        if ($optArgs.Count -gt 2) { Set-GIRunOptions @optArgs }
        if ($FixForwardFrom) { Initialize-GIFollowUpRun -Config $config -Run $run -FromRunId $FixForwardFrom -Action FixForward }
        if ($RedoFrom) { Initialize-GIFollowUpRun -Config $config -Run $run -FromRunId $RedoFrom -Action Redo }
        Update-GIPipelineLock -Config $config -RunId $run.runId
        Remove-Item -LiteralPath (Get-GIStopFlagPath -Config $config -RunId $run.runId) -Force -ErrorAction SilentlyContinue
        Write-GILog -Config $config -RunId $run.runId -Message "Pipeline $lockStage started by $requestedBy (stages: $($stages -join ', '))"
        Connect-GIServices -Config $config -SkipAppVolumes:($stages -notcontains 'Validate')

        foreach ($s in $stages) {
            # Literal scriptblock stays bound to this script's scope ($config/$run); closure captures $s
            $stageArgs = @{ Config = $config; Run = $run }
            if ($s -eq 'Maintain' -and $FromStep) { $stageArgs.FromStep = $FromStep }
            $action = { & "Invoke-GIStage$s" @stageArgs }.GetNewClosure()
            Invoke-GIStage -Config $config -Run $run -Stage $s -Action $action
        }
        if ($stages -contains 'Validate') { $run = Enter-GIApprovalGate -Config $config -Run $run }
    }
} catch {
    $exit = 1
    # Failures outside a stage (e.g. connecting to vCenter) still mark the run failed
    if ($run -and $run.status -notin 'Failed', 'Rejected', 'Completed', 'RolledBack', 'TestFailed') {
        $run.status = 'Failed'
        $run.error = $_.Exception.Message
        Save-GIRun -Config $config -Run $run
    }
    Write-Error $_ -ErrorAction Continue
} finally {
    Exit-GIPipelineLock -Config $config
    Disconnect-GIServices
    if ($run) {
        Save-GIReport -Config $config -Run $run | Out-Null
        # Approve-GIRun sends its own report for auto-promotion
        if ($run.status -ne 'Scheduled') { Send-GIReport -Config $config -Run $run }
    }
}
exit $exit
