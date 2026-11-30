#----------------[ Pipeline stages: Preflight, Maintain, Snapshot, TestPush, Validate ]----------------
# Each Invoke-GIStage* function does the work and returns @{ Message = ''; Data = @{} }.
# Invoke-GIStage wraps them with state transitions, logging and failure handling.

$script:GIGoodMachineStates      = @('AVAILABLE', 'CONNECTED', 'DISCONNECTED')
$script:GITransientMachineStates = @('PROVISIONING', 'CUSTOMIZING', 'DELETING', 'MAINTENANCE', 'WAITING_FOR_AGENT',
                                     'STARTUP', 'VALIDATING', 'PROVISIONED', 'IN_PROGRESS', 'ALREADY_USED_PENDING')
# Registry DisplayName patterns for in-guest version checks (keys match the manifest from VDI-GoldenImage.ps1)
$script:GIAgentDisplayNames = [ordered]@{
    VmTools    = 'VMware Tools'
    Horizon    = 'Horizon Agent'
    DEM        = 'Dynamic Environment Manager'
    AppVolumes = 'App Volumes Agent'
    FSLogix    = 'Microsoft FSLogix Apps'
}

function Get-GIConfigValue {
    # Reads a nested config value with a default, e.g. Get-GIConfigValue $Config 'GoldenImage.GuestWorkDir' 'C:\x'
    param([hashtable] $Config, [string] $Path, $Default)
    $cur = $Config
    foreach ($part in $Path.Split('.')) {
        if ($cur -is [System.Collections.IDictionary] -and $cur.Contains($part)) { $cur = $cur[$part] } else { return $Default }
    }
    if ($null -eq $cur -or ($cur -is [string] -and $cur -eq '')) { return $Default }
    return $cur
}

function Invoke-GIStage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] [string] $Stage,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    Assert-GIRunNotStopped -Config $Config -Run $Run
    $Run.status = 'Running'
    $Run.error = $null
    Set-GIStage -Config $Config -Run $Run -Stage $Stage -Status Running -Message ''
    Write-GILog -Config $Config -RunId $Run.runId -Message "Stage $Stage started"
    try {
        $out = & $Action
        $msg  = if ($out -is [hashtable] -and $out['Message']) { [string]$out.Message } else { '' }
        $data = if ($out -is [hashtable] -and $out['Data']) { $out['Data'] } else { $null }
        $params = @{ Config = $Config; Run = $Run; Stage = $Stage; Status = 'Succeeded'; Message = $msg }
        if ($data) { $params.Data = $data }
        Set-GIStage @params
        Set-GIProgress -Config $Config -Run $Run -Message ''
        Write-GILog -Config $Config -RunId $Run.runId -Message "Stage $Stage succeeded. $msg" -Level Success
    } catch {
        $err = "$Stage failed: $($_.Exception.Message)"
        Set-GIStage -Config $Config -Run $Run -Stage $Stage -Status Failed -Message $err
        if ($Stage -eq 'Validate' -and (Get-GIRunProp $Run 'testFailed')) {
            # Lane 3: waits for the operator to pick Fix forward or Redo
            $Run.status = 'TestFailed'
            Save-GIRun -Config $Config -Run $Run
        }
        Write-GILog -Config $Config -RunId $Run.runId -Message $err -Level Error
        throw
    }
}

#----- Connections -----

function Connect-GIServices {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [switch] $SkipAppVolumes)
    $vcCred = Get-GISecretCredential -Name $Config.vCenter.CredentialSecret
    Connect-VIServer -Server $Config.vCenter.Server -Credential $vcCred -ErrorAction Stop | Out-Null
    Connect-GIHorizon -Config $Config
    if (-not $SkipAppVolumes -and (Get-GIConfigValue $Config 'AppVolumes.Server' $null)) {
        Connect-GIAppVol -Config $Config
    }
}

function Disconnect-GIServices {
    [CmdletBinding()]
    param()
    Disconnect-GIHorizon
    $script:GIAppVol = $null
    try { Disconnect-VIServer -Server * -Confirm:$false -Force -ErrorAction Stop } catch { Write-Verbose "vCenter disconnect: $($_.Exception.Message)" }
}

#----- Guest helpers (VMware Tools guest operations, no WinRM needed) -----

function Invoke-GIGuestScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $VM,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [Parameter(Mandatory)] [string] $ScriptText
    )
    return Invoke-VMScript -VM $VM -GuestCredential $Credential -ScriptType Powershell -ScriptText $ScriptText -ErrorAction Stop
}

function Resolve-GIInstallerSourceDir {
    # GoldenImage.InstallerSourceDir as a full path, or '' when not set. Relative paths resolve from the Pipeline folder.
    param([Parameter(Mandatory)] [hashtable] $Config)
    $dir = [string](Get-GIConfigValue $Config 'GoldenImage.InstallerSourceDir' '')
    if (-not $dir.Trim()) { return '' }
    $dir = $dir.Trim()
    if (-not [System.IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $Config.Root $dir }
    return $dir
}

function Get-GIInstallerStatus {
    <#
    .SYNOPSIS
        One row per known package: whether it's selected and whether its installer is in the host folder.
        State: Found, Download (missing, guest script fetches it), Missing, NoFolder (no host folder set). Never throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config)
    $dir = Resolve-GIInstallerSourceDir -Config $Config
    $selected = @(Get-GIConfigValue $Config 'GoldenImage.Actions' @()) | ForEach-Object { [string]$_ }
    $folderError = $null
    $files = @()
    if ($dir) {
        try {
            if (Test-Path -LiteralPath $dir -PathType Container) { $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction Stop) }
            else { $folderError = "Folder '$dir' not found on the pipeline host." }
        } catch { $folderError = "Can't read '$dir': $($_.Exception.Message)" }
    }
    $rows = foreach ($action in $script:GIGuestPackages.Keys) {
        $pkg = $script:GIGuestPackages[$action]
        $match = $files | Where-Object { $_.Name -like $pkg.Mask } | Sort-Object LastWriteTime, Name | Select-Object -Last 1
        $state = if (-not $dir) { 'NoFolder' } elseif ($match) { 'Found' } elseif ($pkg.AutoDownload) { 'Download' } else { 'Missing' }
        $version = ''
        if ($match -and $match.Extension -eq '.exe') { try { $version = [string]$match.VersionInfo.FileVersion } catch { $version = '' } }
        [pscustomobject]@{
            Action = $action; Name = $pkg.Name; Mask = $pkg.Mask; AutoDownload = [bool]$pkg.AutoDownload
            Selected = ($selected -ccontains $action); State = $state
            File = $(if ($match) { $match.Name } else { '' }); Version = $version.Trim()
            SizeMB = $(if ($match) { [math]::Round($match.Length / 1MB, 1) } else { $null })
            Modified = $(if ($match) { $match.LastWriteTime } else { $null })
        }
    }
    return [pscustomobject]@{ Folder = $dir; FolderError = $folderError; Packages = @($rows) }
}

function Sync-GIGuestInstallers {
    # Copies installer packages from a folder on the pipeline host into the guest's Install folder.
    # Files the guest already has with the same name and size are skipped, so large agents copy once.
    # Timestamps are carried over because VDI-GoldenImage.ps1 picks the newest file per mask by LastWriteTime.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $VM,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [Parameter(Mandatory)] [string] $SourceDir,
        [Parameter(Mandatory)] [string] $GuestDir
    )
    if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
        throw "Installer source folder '$SourceDir' not found on the pipeline host."
    }
    $files = @(Get-ChildItem -LiteralPath $SourceDir -File)
    if (-not $files.Count) { return [pscustomobject]@{ Copied = @(); Skipped = @() } }

    $listScript = "New-Item -ItemType Directory -Path '$GuestDir' -Force | Out-Null; " +
                  "@(Get-ChildItem -LiteralPath '$GuestDir' -File | ForEach-Object { @{ n = `$_.Name; l = `$_.Length } }) | ConvertTo-Json -Compress"
    $out = Invoke-GIGuestScript -VM $VM -Credential $Credential -ScriptText $listScript
    $existing = @{}
    $json = if ($out) { ([string]$out.ScriptOutput).Trim() } else { '' }
    if ($json) { foreach ($e in @($json | ConvertFrom-Json)) { if ($e.n) { $existing[[string]$e.n] = [int64]$e.l } } }

    $copied = @(); $skipped = @(); $stamps = @()
    foreach ($f in $files) {
        if ($existing.ContainsKey($f.Name) -and $existing[$f.Name] -eq $f.Length) { $skipped += $f.Name; continue }
        Copy-VMGuestFile -Source $f.FullName -Destination "$GuestDir\" -VM $VM -LocalToGuest -GuestCredential $Credential -Force -ErrorAction Stop
        $copied += $f.Name
        $stamps += "(Get-Item -LiteralPath '$GuestDir\$($f.Name -replace "'", "''")').LastWriteTimeUtc = [datetime]::new($($f.LastWriteTimeUtc.Ticks), 'Utc')"
    }
    if ($stamps.Count) { Invoke-GIGuestScript -VM $VM -Credential $Credential -ScriptText ($stamps -join '; ') | Out-Null }
    return [pscustomobject]@{ Copied = $copied; Skipped = $skipped }
}

function Wait-GIGuestReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $VM,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [int] $TimeoutMinutes = 20
    )
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    Wait-Tools -VM $VM -TimeoutSeconds ($TimeoutMinutes * 60) -ErrorAction Stop | Out-Null
    while ((Get-Date) -lt $deadline) {
        try { Invoke-GIGuestScript -VM $VM -Credential $Credential -ScriptText 'exit 0' | Out-Null; return } catch { Start-Sleep -Seconds 20 }
    }
    throw "Guest operations on '$($VM.Name)' not ready after $TimeoutMinutes minutes."
}

function Restart-GIGuest {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $VM, [Parameter(Mandatory)] [pscredential] $Credential)
    Restart-VMGuest -VM $VM -Confirm:$false -ErrorAction Stop | Out-Null
    Start-Sleep -Seconds 90   # let Tools go down before waiting for it to come back
    Wait-GIGuestReady -VM (Get-VM -Id $VM.Id) -Credential $Credential
}

function Invoke-GIGuestAction {
    <#
    .SYNOPSIS
      Runs VDI-GoldenImage.ps1 -Action <Action> -Unattended in the guest (synchronously) and returns its parsed result file.
    .DESCRIPTION
      Used for Manifest and Finalize. Long-running actions (updates, packages) run in the guest watcher instead.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $VM,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [Parameter(Mandatory)] [string] $Action
    )
    $script = $Config.GoldenImage.ScriptPathInGuest
    $work   = Get-GIConfigValue $Config 'GoldenImage.GuestWorkDir' 'C:\ProgramData\VDI\Pipeline'
    $res    = "$work\result-$Action.json"
    $text = @"
New-Item -ItemType Directory -Path '$work' -Force | Out-Null
Remove-Item '$res' -ErrorAction SilentlyContinue
& '$script' -Action $Action -Unattended -ResultFile '$res'
exit `$LASTEXITCODE
"@
    $r = Invoke-GIGuestScript -VM $VM -Credential $Credential -ScriptText $text
    $json = (Invoke-GIGuestScript -VM $VM -Credential $Credential -ScriptText "if(Test-Path '$res'){ Get-Content '$res' -Raw }").ScriptOutput
    $parsed = if ($json -and $json.Trim()) { $json | ConvertFrom-Json } else { $null }
    if ($r.ExitCode -ne 0) {
        $errs = if ($parsed -and $parsed.errors) { ($parsed.errors -join '; ') } else { ($r.ScriptOutput | Out-String).Trim() }
        throw "In-guest action '$Action' exited $($r.ExitCode): $errs"
    }
    return $parsed
}

#----- Stage: Preflight -----

function Invoke-GIStagePreflight {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)

    $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
    if ($vm.PowerState -ne 'PoweredOff') {
        throw "Golden VM '$($vm.Name)' is $($vm.PowerState). Someone may be working on it; power it off to let the pipeline run."
    }
    # Catch a missing installer now, not after Windows Update has run for ten minutes
    $inst = Get-GIInstallerStatus -Config $Config
    if ($inst.Folder) {
        if ($inst.FolderError) { throw "Installer folder problem: $($inst.FolderError) Fix it under Settings > Packages." }
        $missing = @($inst.Packages | Where-Object { $_.Selected -and $_.State -eq 'Missing' })
        if ($missing.Count) {
            $list = ($missing | ForEach-Object { "$($_.Name) ($($_.Mask))" }) -join ', '
            throw "Installer missing on host for: $list in $($inst.Folder). Add it or untick it under Settings > Packages."
        }
    }
    $img = Get-GIHorizonBaseImage -Config $Config

    # One sealed snapshot in flight at a time: a new run would revert the golden VM under it
    $st = Get-GISnapshotState -Config $Config
    $ff = [string](Get-GIRunOption -Run $Run -Name 'fixForwardFrom' -Default '')
    if ($st.testing -and $st.testing.runId -and $st.testing.runId -ne $Run.runId -and $ff -ne $st.testing.runId) {
        throw "Snapshot '$($st.testing.name)' from run $($st.testing.runId) hasn't reached production yet. Approve or reject it, or pick Fix forward or Redo on that run, before starting another."
    }

    # Say which snapshot this run starts from (the operator can choose another one with the Start snapshot option)
    $curSnap = @(Get-Snapshot -VM $vm -ErrorAction SilentlyContinue | Where-Object { $_.IsCurrent }) | Select-Object -First 1
    $wanted = [string](Get-GIRunOption -Run $Run -Name 'startSnapshot' -Default '')
    if ($curSnap) {
        Set-GIRunField -Run $Run -Name 'startSnapshot' -Value ([pscustomobject]@{ id = [string]$curSnap.Id; name = [string]$curSnap.Name })
        Save-GIRun -Config $Config -Run $Run
        Write-GILog -Config $Config -RunId $Run.runId -Message "Golden VM is on snapshot '$($curSnap.Name)'$(if ($wanted) { "; this run will start from '$wanted'" } else { '' })"
    }

    $poolNames = @($Config.Pools.Test.Name) + @($Config.Pools.Production | ForEach-Object { $_.Name })
    $pools = @{}
    foreach ($n in $poolNames) {
        $info = Get-GIPoolImageInfo -Pool (Get-GIHorizonPool -Name $n)
        if ($info.PendingSnapshotId) {
            throw "Pool '$n' already has a pending image push (state '$($info.PendingImageState)'). Wait for it or cancel it first."
        }
        $pools[$n] = $info.PoolId
    }
    @{ Message = "vCenter, Horizon and pools OK ($($poolNames.Count) pools)"; Data = @{ poolIds = $pools; baseVmId = $img.BaseVm.id } }
}

#----- Maintain sub-steps -----

function Get-GIMaintainStepPlan {
    # Ordered Maintain steps for this config. Resumable steps are skipped on resume when they already succeeded;
    # the others run on every attempt (power on, copy files) or depend on everything before them (reboot onward).
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, $Run = $null)
    $gi = $Config.GoldenImage
    $actions = @(@(Get-GIConfigValue $Config 'GoldenImage.Actions' @()) | Where-Object { $_ })
    $wuOn = [bool](Get-GIConfigValue $Config 'GoldenImage.WindowsUpdate.Enabled' $true)
    $hasInstallers = [bool](Resolve-GIInstallerSourceDir -Config $Config)
    $plan = [System.Collections.Generic.List[object]]::new()
    $add = { param($Id, $Label, $Resumable, $Applies = $true, $SkipReason = '') $plan.Add([pscustomobject]@{ Id = $Id; Label = $Label; Resumable = $Resumable; Applies = $Applies; SkipReason = $SkipReason }) }
    & $add 'DriftCheck' 'Check for changes since the last seal' $true
    & $add 'RevertToStart' 'Go to start snapshot' $true
    & $add 'PowerOn' 'Power on, wait for guest' $false
    & $add 'CopyScript' 'Copy guest script' $false ([bool](Get-GIConfigValue $Config 'GoldenImage.CopyScript' $true)) 'CopyScript is off'
    & $add 'CopyInstallers' 'Copy installers' $false $hasInstallers 'No installer folder set'
    & $add 'StartWatcher' 'Start guest watcher' $false
    & $add 'EnableUpdates' 'Enable updates (-Action Update)' $true
    & $add 'WindowsUpdate' 'Windows Update' $true $wuOn 'Windows Update is turned off'
    foreach ($a in $actions) {
        $name = if ($script:GIGuestPackages.Contains([string]$a)) { $script:GIGuestPackages[[string]$a].Name } else { [string]$a }
        & $add "Pkg:$a" "Install $name" $true
    }
    & $add 'Reboot' 'Reboot after installs' $false ($actions.Count -gt 0) 'No packages selected'
    & $add 'Manifest' 'Read installed versions' $false
    & $add 'CollectGuestLogs' 'Collect guest logs' $false
    & $add 'CleanupGuest' 'Clean up guest' $false
    & $add 'Finalize' "Finalize (-Action $($gi.FinalizeAction))" $false
    & $add 'PowerOff' 'Wait for power off' $false
    return $plan.ToArray()
}

function Get-GIVmRevertEvent {
    # Newest snapshot revert of the VM since $Since, or $null. Throws when vCenter events can't be read.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $VM, [Parameter(Mandatory)] [datetime] $Since)
    $ids = @('VirtualMachine.revertToSnapshot', 'VirtualMachine.revertToCurrentSnapshot')
    Get-VIEvent -Entity $VM -Start $Since -MaxSamples 2000 -ErrorAction Stop |
        Where-Object { $_.PSObject.Properties['Info'] -and $_.Info -and $ids -contains [string]$_.Info.DescriptionId } |
        Sort-Object CreatedTime | Select-Object -Last 1
}

function Invoke-GIMaintainStep {
    # Runs one Maintain step: Running -> Succeeded (message = last string the action returns) or Failed (rethrows).
    # Skipped steps and resumable steps that already succeeded are left alone.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    $step = Get-GIStep -Run $Run -Id $Id
    if (-not $step) { throw "Unknown Maintain step '$Id'." }
    if ($step.status -eq 'Skipped') { return }
    if ($step.status -eq 'Succeeded' -and $step.resumable) {
        Write-GILog -Config $Config -RunId $Run.runId -Message "Maintain step '$($step.label)' already done in an earlier attempt; skipping"
        return
    }
    Set-GIStep -Config $Config -Run $Run -Id $Id -Status Running -Message ''
    Write-GILog -Config $Config -RunId $Run.runId -Message "Maintain step '$($step.label)' started"
    try {
        $out = @(& $Action)
        $msg = [string](@($out | Where-Object { $_ -is [string] }) | Select-Object -Last 1)
        Set-GIStep -Config $Config -Run $Run -Id $Id -Status Succeeded -Message $msg
    } catch {
        Set-GIStep -Config $Config -Run $Run -Id $Id -Status Failed -Message $_.Exception.Message
        throw
    }
}

#----- Stage: Maintain -----

function Invoke-GIStageMaintain {
    <#
    .SYNOPSIS
      Lane 1 up to the seal: drift check, start snapshot (production by default), Windows Update, package installs,
      finalize and power off, as tracked sub-steps (run.stages.Maintain.steps). No pre-patch snapshot: the start
      snapshot is the revert point.
    .DESCRIPTION
      Lane 2: when a step fails, guest logs are pulled first, then (GoldenImage.RevertOnFailure, default on) the VM is
      powered off and reverted to the start snapshot, so the next attempt starts over. With RevertOnFailure off the VM
      is left as it is and a retry resumes at the first unfinished step; -FromStep picks the step ('DriftCheck' restarts
      everything). If the VM was reverted since the last attempt started, the earlier work is gone, so Maintain restarts.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run, [string] $FromStep = '')

    $gi   = $Config.GoldenImage
    $cred = Get-GISecretCredential -Name $gi.GuestCredentialSecret
    # Scriptblocks below run in a child scope, so shared state lives in this table
    $ctx  = @{ vm = (Get-VM -Name $gi.VmName -ErrorAction Stop); data = @{ warnings = @() }; reverted = $false; logsSkipped = $false
               logsCollectedOnFailure = $false; recovered = $false; touched = $false }

    # A revert since the earlier attempt started throws away its work: resume isn't safe
    $prev = @(Get-GIStepList -Run $Run)
    $resumeFrom = $FromStep
    $snapSteps = @('DriftCheck', 'RevertToStart')
    if ([bool](Get-GIRunProp $Run 'revertedOnFailure')) {
        # The last attempt failed and the VM went back to the start snapshot: its work is gone
        $resumeFrom = 'DriftCheck'
        Set-GIRunField -Run $Run -Name 'revertedOnFailure' -Value $false
    }
    $earliest = @($prev | Where-Object { $_.startedAt -and $_.id -notin $snapSteps } | ForEach-Object { [datetime]$_.startedAt } | Sort-Object) | Select-Object -First 1
    # Our own revert to the start snapshot isn't a reason to restart
    $ownRevert = @($prev | Where-Object { $_.id -eq 'RevertToStart' -and $_.status -eq 'Succeeded' -and $_.endedAt -and $_.message -like 'Reverted to*' }) | Select-Object -First 1
    if ($earliest -and $ownRevert) {
        $after = ([datetime]$ownRevert.endedAt).AddMinutes(1)
        if ($earliest -lt $after) { $earliest = $after }
    }
    if ($resumeFrom -ne 'DriftCheck' -and $earliest -and @($prev | Where-Object { $_.status -eq 'Succeeded' -and $_.resumable -and $_.id -notin $snapSteps }).Count) {
        try {
            $rev = Get-GIVmRevertEvent -VM $ctx.vm -Since $earliest
            if ($rev) {
                Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message "Golden VM was reverted to a snapshot at $($rev.CreatedTime) by $($rev.UserName); restarting Maintain from the beginning."
                $resumeFrom = 'DriftCheck'
                $ctx.reverted = $true
            }
        } catch {
            Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message "Couldn't read vCenter events to check for a snapshot revert ($($_.Exception.Message)); restarting Maintain from the beginning to be safe."
            $resumeFrom = 'DriftCheck'
        }
    }
    $plan = Get-GIMaintainStepPlan -Config $Config -Run $Run
    $startAt = Initialize-GIMaintainSteps -Config $Config -Run $Run -Plan $plan -ResumeFrom $resumeFrom
    if ($startAt) { Write-GILog -Config $Config -RunId $Run.runId -Message "Maintain resuming at step '$((Get-GIStep -Run $Run -Id $startAt).label)'" }
    # When any step fails, pull the guest logs while the guest is still on and untouched (best effort, never throws)
    # Started on a later step: the VM may already be past its start snapshot
    if ($startAt -and $startAt -notin $snapSteps) { $ctx.touched = $true }
    $collectOnFailure = {
        if ($ctx.logsCollectedOnFailure) { return }
        $ctx.logsCollectedOnFailure = $true
        $null = Invoke-GIGuestLogCollection -Config $Config -Run $Run -VM $ctx.vm -Credential $cred -Reason 'after a failure'
    }
    # Lane 2: logs first (the revert throws away the running delta and the guest install logs with it), then revert
    $recoverOnFailure = {
        & $collectOnFailure
        if ($ctx.recovered -or -not $ctx.touched) { return }
        $ctx.recovered = $true
        if (-not [bool](Get-GIConfigValue $Config 'GoldenImage.RevertOnFailure' $true)) {
            Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message 'GoldenImage.RevertOnFailure is off: golden VM left as it is for inspection; a retry resumes at the failed step.'
            return
        }
        $m = Invoke-GIMaintainFailureRecovery -Config $Config -Run $Run -VM $ctx.vm
        Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message "After the failure: $m"
    }
    $step = {
        param($Id, $Body)
        try { Invoke-GIMaintainStep -Config $Config -Run $Run -Id $Id -Action $Body }
        catch { if ($Id -notin 'CollectGuestLogs', 'CleanupGuest') { & $recoverOnFailure }; throw }
    }

    & $step 'DriftCheck' {
        # Lane 1 drift note: if the VM changed since it was put on its snapshot, keep that work in a snapshot first
        $ctx.vm = Get-VM -Id $ctx.vm.Id
        if ($ctx.vm.PowerState -ne 'PoweredOff') { throw "Golden VM is $($ctx.vm.PowerState); power it off so the pipeline can run." }
        $d = Get-GIVmDrift -VM $ctx.vm
        if (-not $d.Snapshot) { return 'The VM has no snapshot to compare with' }
        if (-not $d.Drift) { return "No changes since $($d.Snapshot.Name)" }
        $why = if ($d.Error) { "$($d.Error); assuming it changed" } else { "$(@($d.Events).Count) power-on or reconfigure event(s) since $($d.Snapshot.Name)" }
        $existing = @(Get-Snapshot -VM $ctx.vm -ErrorAction Stop | ForEach-Object { [string]$_.Name })
        $name = New-GISealedSnapshotName -Image $ctx.vm.Name -Existing $existing -Kind Drift
        $snap = New-Snapshot -VM $ctx.vm -Name $name -Description "Drift found by run $($Run.runId): $why" -Memory:$false -Quiesce:$false -Confirm:$false -ErrorAction Stop
        $warn = "Golden VM changed outside the pipeline since $($d.Snapshot.Name) ($why). Saved as $($snap.Name); this run builds on it unless a start snapshot was chosen."
        $ctx.data.warnings = @($ctx.data.warnings) + $warn
        $ctx.data.drift = [pscustomobject]@{ id = [string]$snap.Id; name = [string]$snap.Name; after = [string]$d.Snapshot.Name; reason = $why }
        Set-GIRunField -Run $Run -Name 'drift' -Value $ctx.data.drift
        Save-GIRun -Config $Config -Run $Run
        Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message $warn
        "Took $($snap.Name): $why"
    }

    & $step 'RevertToStart' {
        # Start snapshot: the operator's choice, else the drift snapshot just taken, else production (Sealed N-1)
        $want = [string](Get-GIRunOption -Run $Run -Name 'startSnapshot' -Default '')
        $ctx.vm = Get-VM -Id $ctx.vm.Id
        if ($ctx.vm.PowerState -ne 'PoweredOff') { throw "Golden VM is $($ctx.vm.PowerState); power it off before choosing the start snapshot." }
        $all = @(Get-Snapshot -VM $ctx.vm -ErrorAction Stop)
        $why = 'chosen for this run'
        if (-not $want) {
            $driftNow = Get-GIRunProp $Run 'drift'
            $st = Get-GISnapshotState -Config $Config
            if ($driftNow -and $driftNow.id) { $want = [string]$driftNow.id; $why = 'drift snapshot' }
            elseif ($st.prod) { $want = $(if ($st.prod.id -and @($all | Where-Object { [string]$_.Id -eq [string]$st.prod.id }).Count) { [string]$st.prod.id } else { [string]$st.prod.name }); $why = 'production snapshot' }
            else {
                $cur = @($all | Where-Object { $_.IsCurrent }) | Select-Object -First 1
                if (-not $cur) { return 'The VM has no snapshot: a failure in this run cannot be reverted' }
                $want = [string]$cur.Id; $why = 'no production snapshot recorded yet; using the current one'
            }
        }
        $hits = @($all | Where-Object { $_.Name -eq $want -or [string]$_.Id -eq $want })
        if ($hits.Count -eq 0) { throw "Start snapshot '$want' not found on $($ctx.vm.Name). Snapshots: $((@($all | ForEach-Object { $_.Name }) -join ', '))." }
        if ($hits.Count -gt 1) { throw "More than one snapshot on $($ctx.vm.Name) is named '$want'; rename one or use its id." }
        $target = $hits[0]
        if ($target.IsCurrent) { $msg = "Already on $($target.Name) ($why)" }
        else {
            Set-VM -VM $ctx.vm -Snapshot $target -Confirm:$false -ErrorAction Stop | Out-Null
            $ctx.vm = Get-VM -Id $ctx.vm.Id
            Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message "Reverted golden VM to '$($target.Name)' ($why)."
            $msg = "Reverted to $($target.Name) ($why)"
        }
        Set-GIRunField -Run $Run -Name 'startSnapshot' -Value ([pscustomobject]@{ id = [string]$target.Id; name = [string]$target.Name })
        Save-GIRun -Config $Config -Run $Run
        $msg
    }

    & $step 'PowerOn' {
        $ctx.touched = $true
        $ctx.vm = Get-VM -Id $ctx.vm.Id
        if ($ctx.vm.PowerState -ne 'PoweredOn') { $ctx.vm = Start-VM -VM $ctx.vm -Confirm:$false -ErrorAction Stop }
        Wait-GIGuestReady -VM $ctx.vm -Credential $cred
        'Guest ready'
    }

    & $step 'CopyScript' {
        $local = Join-Path (Split-Path $Config.Root -Parent) 'VDI-GoldenImage.ps1'
        if (-not (Test-Path $local)) { return "Not found on host: $local (using the copy already in the guest)" }
        $dir = Split-Path $gi.ScriptPathInGuest -Parent
        Invoke-GIGuestScript -VM $ctx.vm -Credential $cred -ScriptText "New-Item -ItemType Directory -Path '$dir' -Force | Out-Null" | Out-Null
        Copy-VMGuestFile -Source $local -Destination "$dir\" -VM $ctx.vm -LocalToGuest -GuestCredential $cred -Force -ErrorAction Stop
        # Environment values come from the Settings page (Guest script), never from files in the repo. The script
        # reads its overrides from '<script>.config' next to it, so write that file in the guest.
        # Flatten to plain strings: a nested array would join as the text 'System.String[]'
        $lines = @(Get-GIGuestScriptConfigLines -Config $Config | ForEach-Object { $_ } | ForEach-Object { [string]$_ })
        $badLines = @($lines | Where-Object { $_ -notmatch '^\w+\s*=' })
        if ($badLines.Count) { throw "Guest script settings produced lines the script can't read: $($badLines -join ' | ')" }
        $cfgPath = ($gi.ScriptPathInGuest -replace '\.ps1$', '.ps1.config')
        if ($lines.Count) {
            $text = ($lines -join "`r`n").Replace("'", "''")
            # No byte-order mark: Windows PowerShell's UTF8 encoding would put one in front of the first setting name
            Invoke-GIGuestScript -VM $ctx.vm -Credential $cred -ScriptText "[System.IO.File]::WriteAllText('$cfgPath', '$text', (New-Object System.Text.UTF8Encoding(`$false)))" | Out-Null
            Write-GILog -Config $Config -RunId $Run.runId -Message "Guest script settings written to ${cfgPath}: $($lines -join ' | ')"
            # Load the file once in the guest: a name or value the script rejects is reported now, not after an hour of installs
            $chk = Invoke-GIGuestScript -VM $ctx.vm -Credential $cred -ScriptText "& '$($gi.ScriptPathInGuest)' -Action Exit -Unattended"
            $bad = @(([string]$chk.ScriptOutput) -split "`r?`n" | Where-Object { $_ -match 'Config file problem' } | ForEach-Object { $_.Trim() })
            if ($bad.Count) { throw "The guest script rejected its settings file ($cfgPath): $($bad -join '; ')" }
            return "Copied script to $dir; wrote $($lines.Count) setting(s) to $(Split-Path $cfgPath -Leaf) and the script accepted them"
        }
        # Nothing set: remove a config left by an earlier run so the script's own defaults apply
        Invoke-GIGuestScript -VM $ctx.vm -Credential $cred -ScriptText "Remove-Item -LiteralPath '$cfgPath' -Force -ErrorAction SilentlyContinue" | Out-Null
        "Copied to $dir (no Guest script settings, so the script's built-in defaults apply)"
    }

    & $step 'CopyInstallers' {
        $installerSrc = Resolve-GIInstallerSourceDir -Config $Config
        $guestInstall = Join-Path (Split-Path $gi.ScriptPathInGuest -Parent) 'Install'
        $sync = Sync-GIGuestInstallers -VM $ctx.vm -Credential $cred -SourceDir $installerSrc -GuestDir $guestInstall
        $ctx.data.installers = [pscustomobject]@{ copied = @($sync.Copied); skipped = @($sync.Skipped) }
        Write-GILog -Config $Config -RunId $Run.runId -Message "Installers: copied=$(@($sync.Copied).Count) unchanged=$(@($sync.Skipped).Count) -> $guestInstall" -Level Info
        "$(@($sync.Copied).Count) copied, $(@($sync.Skipped).Count) unchanged"
    }

    $guestIds = @(Get-GIWatcherStepIds -Run $Run)
    if (-not $guestIds.Count) {
        Set-GIStep -Config $Config -Run $Run -Id 'StartWatcher' -Status Skipped -Message 'No guest steps'
    } else {
        # New attempt id per Maintain attempt; steps are reset when Maintain starts fresh or restarts before the watcher step
        $attemptId = [guid]::NewGuid().ToString()
        $fresh = (-not $startAt) -or ($resumeFrom -in $snapSteps)
        & $step 'StartWatcher' {
            $p = @{ Config = $Config; Run = $Run; VM = $ctx.vm; Credential = $cred; AttemptId = $attemptId }
            if ($fresh) { $p.ResetSteps = $true }
            $l = Start-GIGuestWatcher @p
            $old = Get-GIWatcherState -Run $Run
            Set-GIWatcherState -Config $Config -Run $Run -State @{
                logOffset = $(if ($fresh) { 0 } else { $old.logOffset }); launchId = $l.LaunchId; attemptId = $attemptId; bootTime = $l.BootTime; relaunches = 0 }
            "Watcher started for $($guestIds.Count) step(s)"
        }
        try { $done = @(Wait-GIGuestWatcher -Config $Config -Run $Run -VM $ctx.vm -Credential $cred -AttemptId $attemptId) }
        catch { & $recoverOnFailure; throw }
        $wuStep = $done | Where-Object { $_ -and $_.id -ceq 'WindowsUpdate' } | Select-Object -First 1
        if ($wuStep) {
            $passes = Get-GIWatcherProp (Get-GIWatcherProp $wuStep 'data') 'passes'
            if ($null -ne $passes) {
                $ctx.data.windowsUpdate = @($passes)
                $ctx.data.kbs = @(@($passes) | ForEach-Object { Get-GIWatcherProp $_ 'kbs' @() } | ForEach-Object { $_ } | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique)
            }
            $wuMsg = [string](Get-GIWatcherProp $wuStep 'message' '')
            if ($wuMsg -match 'still pending') {
                $warn = if ($wuMsg -match 'Updates still pending after \d+ passes\.') { $Matches[0] } else { $wuMsg }
                $ctx.data.warnings = @($ctx.data.warnings) + $warn
                Write-GILog -Config $Config -RunId $Run.runId -Message $warn -Level Warn
            }
        }
    }
    $ctx.data.actions = @(@(Get-GIStepList -Run $Run) | Where-Object { $_.id -like 'Pkg:*' -and $_.status -eq 'Succeeded' } | ForEach-Object { $_.id.Substring(4) })

    & $step 'Reboot' {
        Restart-GIGuest -VM $ctx.vm -Credential $cred
        'Guest back up'
    }

    & $step 'Manifest' {
        # 'Exit' action does nothing but still writes the result file with installed versions
        $manifestResult = Invoke-GIGuestAction -Config $Config -VM $ctx.vm -Credential $cred -Action 'Exit'
        $manifest = @{}
        if ($manifestResult -and $manifestResult.versions) {
            foreach ($p in $manifestResult.versions.PSObject.Properties) { if ($p.Value) { $manifest[$p.Name] = [string]$p.Value } }
        }
        $ctx.data.manifest = $manifest
        ($manifest.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Value)" }) -join ', '
    }

    & $step 'CollectGuestLogs' {
        # Never fails the run: an unreachable guest marks the step Skipped
        $r = Invoke-GIGuestLogCollection -Config $Config -Run $Run -VM $ctx.vm -Credential $cred -Reason 'end of Maintain'
        $ctx.logsSkipped = [bool]$r.Skipped
        $r.Message
    }
    if ($ctx.logsSkipped) { Set-GIStep -Config $Config -Run $Run -Id 'CollectGuestLogs' -Status Skipped -Message (Get-GIStep -Run $Run -Id 'CollectGuestLogs').message }

    & $step 'CleanupGuest' {
        Remove-GIGuestWatcher -Config $Config -Run $Run -VM $ctx.vm -Credential $cred
        'Guest watcher files removed'
    }

    & $step 'Finalize' {
        try {
            Invoke-GIGuestAction -Config $Config -VM $ctx.vm -Credential $cred -Action $gi.FinalizeAction | Out-Null
        } catch {
            # OSOT -shutdown can power the guest off before the guest operation returns.
            # That's success; any other failure (VM still running after 5 minutes) is real.
            $finalizeError = $_
            $wait = (Get-Date).AddMinutes(5)
            while ((Get-VM -Id $ctx.vm.Id).PowerState -ne 'PoweredOff' -and (Get-Date) -lt $wait) { Start-Sleep -Seconds 20 }
            if ((Get-VM -Id $ctx.vm.Id).PowerState -ne 'PoweredOff') { throw $finalizeError }
        }
        'Done'
    }

    & $step 'PowerOff' {
        $ctx.vm = Get-VM -Id $ctx.vm.Id
        if ($ctx.vm.PowerState -eq 'PoweredOn') {
            Set-GIStep -Config $Config -Run $Run -Id 'PowerOff' -Message 'Shutting down guest'
            Stop-VMGuest -VM $ctx.vm -Confirm:$false -ErrorAction Stop | Out-Null
        }
        $offTimeout = [int](Get-GIConfigValue $Config 'GoldenImage.PowerOffTimeoutMin' 90)
        $deadline = (Get-Date).AddMinutes($offTimeout)
        while ((Get-VM -Id $ctx.vm.Id).PowerState -ne 'PoweredOff') {
            if ((Get-Date) -gt $deadline) { throw "Golden VM did not power off within $offTimeout minutes after finalize." }
            Set-GIStep -Config $Config -Run $Run -Id 'PowerOff' -Message 'Waiting for golden VM to power off'
            Start-Sleep -Seconds 30
        }
        'Powered off'
    }
    @{ Message = "Updated and finalized ($(@($ctx.data.actions).Count) agent actions)"; Data = $ctx.data }
}

#----- Stage: Snapshot -----

function Invoke-GIStageSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)

    $manifest = @{}
    $m = $Run.stages.Maintain.data
    if ($m -and $m.PSObject.Properties['manifest'] -and $m.manifest) {
        foreach ($p in $m.manifest.PSObject.Properties) { $manifest[$p.Name] = $p.Value }
    }
    # Fix a pending consolidation (failed or manual delete) before stacking a new Baseline on top
    $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
    $cons = Invoke-GIGoldenConsolidation -Config $Config -VM $vm
    if (-not $cons.Ok) { throw "$($cons.Message). Consolidate the golden VM's disks in vCenter, then re-run." }
    if ($cons.Needed) { Write-GILog -Config $Config -RunId $Run.runId -Message "Golden VM needed disk consolidation before the snapshot: $($cons.Message)" -Level Warn }

    $minFree = [double](Get-GIConfigValue $Config 'Snapshots.MinFreeSpacePercent' 15)
    $space = Get-GIGoldenSpace -VM $vm
    $spaceWarn = @()
    if ($space) {
        foreach ($d in $space.Datastores | Where-Object { $null -ne $_.FreePercent -and $_.FreePercent -lt $minFree }) {
            $spaceWarn += "Datastore $($d.Name) has $($d.FreePercent)% free ($($d.FreeGB) GB), below $minFree%."
        }
    }
    foreach ($w in $spaceWarn) { Write-GILog -Config $Config -RunId $Run.runId -Message $w -Level Warn }

    $kbs = @()
    if ($m -and $m.PSObject.Properties['kbs'] -and $m.kbs) { $kbs = @($m.kbs | ForEach-Object { [string]$_ }) }
    $snap = New-GIGoldenSnapshot -Config $Config -Run $Run -Manifest $manifest -Kbs $kbs
    $Run.snapshot = $snap
    Save-GIRun -Config $Config -Run $Run
    Set-GITestingSnapshot -Config $Config -Run $Run

    # Preview only: snapshots are removed by the off-hours cleanup once production is on a new snapshot
    $life = Invoke-GISnapshotLifecycle -Config $Config -Run $Run -ReportOnly
    foreach ($w in $life.Warnings) { Write-GILog -Config $Config -RunId $Run.runId -Message $w -Level Warn }
    $removeList = @($life.Plan | Where-Object Action -eq 'Remove' | ForEach-Object Name)
    @{
        Message = "Created $($snap.name) ($($kbs.Count) KB(s)). Cleanup candidates now: $($removeList.Count)$(if ($removeList.Count) { " ($($removeList -join ', '))" }), chain depth $($life.ChainDepth)"
        Data    = @{ retentionMode = $life.Mode; candidates = $removeList; chain = $life.Chain; chainDepth = $life.ChainDepth; warnings = @($life.Warnings) + $spaceWarn; consolidation = $cons.Message }
    }
}

#----- Stage: TestPush -----

function Wait-GIPoolPush {
    <#
    .SYNOPSIS
      Polls a pool until its current image is the expected snapshot and nothing is pending.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] [string] $PoolName,
        [Parameter(Mandatory)] [string] $ExpectedSnapshotId,
        [int] $TimeoutMinutes = 120,
        [int] $PollSeconds = 30
    )
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($true) {
        Assert-GIRunNotStopped -Config $Config -Run $Run
        $info = Get-GIPoolImageInfo -Pool (Get-GIHorizonPool -Name $PoolName)
        # Without these blocks every field reads $null and the loop could only end at the timeout
        if (-not $info.HasProvisioningData) { throw "Horizon returned no provisioning_settings/provisioning_status_data for pool '$PoolName'; cannot track the push." }
        $state = [string]$info.PendingImageState
        if ($state -match 'FAIL|ERROR') { throw "Push image on '$PoolName' failed (pending image state '$state'): $($info.PendingImageError)" }
        if (-not $info.PendingSnapshotId -and [string]$info.SnapshotId -eq $ExpectedSnapshotId) { return $info }
        if ((Get-Date) -gt $deadline) { throw "Push image on '$PoolName' not finished after $TimeoutMinutes minutes (state '$state')." }
        $pct = if ($info.PendingImageProgress) { " $($info.PendingImageProgress)%" } else { '' }
        Set-GIProgress -Config $Config -Run $Run -Message "Pushing image to ${PoolName}: $state$pct"
        Start-Sleep -Seconds $PollSeconds
    }
}

function Invoke-GIStageTestPush {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)
    if (-not $Run.snapshot) { throw 'Run has no snapshot; run the Snapshot stage first.' }

    $img  = Get-GIHorizonBaseImage -Config $Config -SnapshotName $Run.snapshot.name
    $test = $Config.Pools.Test
    $pool = Get-GIHorizonPool -Name $test.Name
    $policy = Get-GIConfigValue $Config 'Pools.Test.LogoffPolicy' 'FORCE_LOGOFF'

    Invoke-GIHorizonPushImage -PoolId $pool.id -ParentVmId $img.BaseVm.id -SnapshotId $img.Snapshot.id `
        -StartTime (Get-Date) -LogoffPolicy $policy -StopOnFirstError $true
    $timeout = [int](Get-GIConfigValue $Config 'Pools.PushTimeoutMin' 120)
    Wait-GIPoolPush -Config $Config -Run $Run -PoolName $test.Name -ExpectedSnapshotId ([string]$img.Snapshot.id) -TimeoutMinutes $timeout | Out-Null
    @{ Message = "Test pool '$($test.Name)' now on $($Run.snapshot.name)"; Data = @{ horizonSnapshotId = [string]$img.Snapshot.id; horizonBaseVmId = [string]$img.BaseVm.id } }
}

#----- Stage: Validate -----

function New-GICheck {
    param([string] $Category, [string] $Name, [string] $Target, [bool] $Passed, [string] $Detail)
    [pscustomobject]@{ category = $Category; name = $Name; target = $Target; passed = $Passed; detail = $Detail }
}

function Wait-GIPoolMachinesSettled {
    <#
    .SYNOPSIS
      Waits until every machine in the pool is in a good state. A machine in a non-transient bad state
      (AGENT_UNREACHABLE, ERROR, ...) gets Validation.StuckMachineGraceMin to recover on its own. With
      -AllowRecreate and Validation.AutoRecreateStuckMachines it is then deleted so the pool provisions a
      fresh one, up to Validation.MaxRecreateAttempts rounds. Each deletion is appended to -Actions.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        $Run,
        [Parameter(Mandatory)] [string] $PoolId,
        [Parameter(Mandatory)] [string] $PoolName,
        [int] $TimeoutMinutes = 60,
        [switch] $AllowRecreate,
        [System.Collections.Generic.List[string]] $Actions
    )
    $graceMin   = [double](Get-GIConfigValue $Config 'Validation.StuckMachineGraceMin' 0)
    $recreate   = $AllowRecreate -and [bool](Get-GIConfigValue $Config 'Validation.AutoRecreateStuckMachines' $false)
    $maxRounds  = [int](Get-GIConfigValue $Config 'Validation.MaxRecreateAttempts' 2)
    $rounds     = 0
    $stuckSince = @{}
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ($true) {
        Assert-GIRunNotStopped -Config $Config -Run $Run
        $machines = @(Get-GIHorizonPoolMachines -PoolId $PoolId)
        $busy  = @($machines | Where-Object { $script:GITransientMachineStates -contains $_.state })
        $stuck = @($machines | Where-Object { $script:GITransientMachineStates -notcontains $_.state -and $script:GIGoodMachineStates -notcontains $_.state })

        # Track how long each bad machine has been bad; a machine that recovers or is replaced drops out
        $now = Get-Date
        foreach ($k in @($stuckSince.Keys)) { if (-not ($stuck | Where-Object { $_.name -eq $k })) { $stuckSince.Remove($k) } }
        foreach ($m in $stuck) { if (-not $stuckSince.ContainsKey($m.name)) { $stuckSince[$m.name] = $now } }
        $expired = @($stuck | Where-Object { ($now - $stuckSince[$_.name]).TotalMinutes -ge $graceMin })

        if ($machines.Count -gt 0 -and $busy.Count -eq 0 -and $stuck.Count -eq 0) { return $machines }
        if ($machines.Count -gt 0 -and $busy.Count -eq 0 -and $expired.Count -eq $stuck.Count) {
            # Every bad machine has used up its grace period
            if (-not $recreate -or $rounds -ge $maxRounds) { return $machines }
            $ids = @($expired | ForEach-Object { if ($_.PSObject.Properties['id']) { [string]$_.id } } | Where-Object { $_ })
            if ($ids.Count -eq 0) { return $machines }
            $rounds++
            $desc = ($expired | ForEach-Object { "$($_.name) ($($_.state))" }) -join ', '
            if ($Run) { Write-GILog -Config $Config -RunId $Run.runId -Level Warn -Message "Deleting stuck machine(s) in '$PoolName' so Horizon recreates them (round $rounds of $maxRounds): $desc" }
            if ($null -ne $Actions) { $Actions.Add("Deleted stuck machine(s) for recreation, round ${rounds}: $desc") }
            Remove-GIHorizonMachines -MachineId $ids
            $stuckSince.Clear()
            $deadline = (Get-Date).AddMinutes($TimeoutMinutes)   # recreated clones get a full timeout
        }
        if ((Get-Date) -gt $deadline) { return $machines }
        if ($Run) { Set-GIProgress -Config $Config -Run $Run -Message "Waiting for $PoolName machines: $($busy.Count + $stuck.Count) of $($machines.Count) not ready" }
        Start-Sleep -Seconds 30
    }
}

function Test-GIPoolHealth {
    <#
    .SYNOPSIS
      Horizon (+ optional guest and App Volumes) checks for one pool. Returns check objects.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        $Run,
        [Parameter(Mandatory)] [string] $PoolName,
        [string] $ExpectedSnapshotId,
        [hashtable] $Manifest = @{},
        [switch] $IncludeGuest,
        [switch] $IncludeAppVolumes,
        [switch] $AllowRecreate
    )
    $checks = [System.Collections.Generic.List[object]]::new()
    $pool = Get-GIHorizonPool -Name $PoolName
    $info = Get-GIPoolImageInfo -Pool $pool

    if ($ExpectedSnapshotId) {
        $checks.Add((New-GICheck 'Horizon' 'PoolImage' $PoolName ([string]$info.SnapshotId -eq $ExpectedSnapshotId) "current snapshot id '$($info.SnapshotId)'"))
    }

    $timeout = [int](Get-GIConfigValue $Config 'Validation.MachineReadyTimeoutMin' 60)
    $recreated = [System.Collections.Generic.List[string]]::new()
    $machines = @(Wait-GIPoolMachinesSettled -Config $Config -Run $Run -PoolId $info.PoolId -PoolName $PoolName -TimeoutMinutes $timeout `
        -AllowRecreate:$AllowRecreate -Actions $recreated)
    foreach ($note in $recreated) { $checks.Add((New-GICheck 'Horizon' 'Recreated' $PoolName $true $note)) }
    $checks.Add((New-GICheck 'Horizon' 'MachineCount' $PoolName ($machines.Count -gt 0) "$($machines.Count) machine(s)"))
    foreach ($m in $machines) {
        $checks.Add((New-GICheck 'Horizon' 'MachineState' $m.name ($script:GIGoodMachineStates -contains $m.state) ([string]$m.state)))
    }
    $healthy = @($machines | Where-Object { $_.state -eq 'AVAILABLE' })

    if ($IncludeGuest) {
        $credName = Get-GIConfigValue $Config 'Validation.GuestCredentialSecret' $Config.GoldenImage.GuestCredentialSecret
        $cred = Get-GISecretCredential -Name $credName
        $count = [int](Get-GIConfigValue $Config 'Validation.GuestSampleCount' 2)
        $services = @(Get-GIConfigValue $Config 'Validation.RequiredServices' @())
        $namesJson = ($script:GIAgentDisplayNames | ConvertTo-Json -Compress).Replace("'", "''")
        $svcList = ($services | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ','
        $probe = @"
`$names = '$namesJson' | ConvertFrom-Json
`$svc = @{}; foreach(`$s in @($svcList)){ `$x = Get-Service -Name `$s -ErrorAction SilentlyContinue; `$svc[`$s] = if(`$x){ [string]`$x.Status } else { 'Missing' } }
`$keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
`$apps = Get-ItemProperty `$keys -ErrorAction SilentlyContinue
`$ver = @{}; foreach(`$p in `$names.PSObject.Properties){ `$a = @(`$apps | Where-Object { `$_.DisplayName -like "*`$(`$p.Value)*" }) | Select-Object -First 1; `$ver[`$p.Name] = if(`$a){ [string]`$a.DisplayVersion } else { `$null } }
`$av = @{ driver = 'Missing'; managers = @(); reachable = @{} }
`$d = Get-Service -Name 'svdriver' -ErrorAction SilentlyContinue; if(`$d){ `$av.driver = [string]`$d.Status }
`$rp = 'HKLM:\SYSTEM\CurrentControlSet\Services\svservice\Parameters'
if(Test-Path `$rp){
    `$pr = Get-ItemProperty `$rp -ErrorAction SilentlyContinue
    `$av.managers = @(`$pr.PSObject.Properties | Where-Object { `$_.Name -match '^Manager\d*`$' -and `$_.Value } | ForEach-Object { [string]`$_.Value })
}
foreach(`$mg in `$av.managers){
    `$h = (`$mg -replace '^[a-z]+://','' -split '[:/]')[0]; `$pt = 443
    if(`$mg -match ':(\d+)\s*`$'){ `$pt = [int]`$Matches[1] }
    try{ `$c = New-Object System.Net.Sockets.TcpClient; `$a = `$c.BeginConnect(`$h, `$pt, `$null, `$null); `$av.reachable[`$mg] = [bool](`$a.AsyncWaitHandle.WaitOne(5000) -and `$c.Connected); `$c.Close() }catch{ `$av.reachable[`$mg] = `$false }
}
@{ services = `$svc; versions = `$ver; av = `$av } | ConvertTo-Json -Compress -Depth 4
"@
        $avUserMode = [bool]($IncludeAppVolumes -and $script:GIAppVol -and (Get-GIConfigValue $Config 'AppVolumes.AssignmentMode' 'User') -ne 'Computer')
        $expectedMgrs = @(@(Get-GIConfigValue $Config 'GoldenImage.GuestScript.AppVolManager' @()) | Where-Object { $_ })
        # Looks are 30 s apart, so the window in minutes is also a count of attempts
        $maxLooks = [math]::Max(1, [int][math]::Ceiling([int](Get-GIConfigValue $Config 'Validation.AgentReadyTimeoutMin' 10) * 2))
        foreach ($m in ($healthy | Select-Object -First $count)) {
            # A machine can be AVAILABLE before guest operations work (vix error 1): wait for Tools and retry until the window ends
            $looks = 0
            $r = $null; $probeError = ''
            while ($true) {
                try {
                    $vm = Get-VM -Name $m.name -ErrorAction Stop
                    if (Get-Command -Name Wait-Tools -ErrorAction SilentlyContinue) { Wait-Tools -VM $vm -TimeoutSeconds 120 -ErrorAction Stop | Out-Null }
                    $out = (Invoke-GIGuestScript -VM $vm -Credential $cred -ScriptText $probe).ScriptOutput
                    $r = $out | ConvertFrom-Json
                    break
                } catch {
                    $probeError = $_.Exception.Message
                    if (++$looks -ge $maxLooks) { break }
                    if ($Run) { Set-GIProgress -Config $Config -Run $Run -Message "Waiting for guest operations on $($m.name)" }
                    Start-Sleep -Seconds 30
                }
            }
            if (-not $r) { $checks.Add((New-GICheck 'Guest' 'Probe' $m.name $false $probeError)); continue }
            try {
                foreach ($s in $services) {
                    $sp = if ($r.PSObject.Properties["services"] -and $r.services) { $r.services.PSObject.Properties[$s] }; $st = if ($sp) { [string]$sp.Value } else { "Missing" }
                    $checks.Add((New-GICheck 'Guest' "Service:$s" $m.name ($st -eq 'Running') $st))
                }
                foreach ($k in $Manifest.Keys) {
                    if (-not $script:GIAgentDisplayNames.Contains($k) -or -not $Manifest[$k]) { continue }
                    $vp = if ($r.PSObject.Properties["versions"] -and $r.versions) { $r.versions.PSObject.Properties[$k] }; $actual = if ($vp) { [string]$vp.Value } else { "" }
                    $checks.Add((New-GICheck 'Guest' "Version:$k" $m.name ($actual -eq [string]$Manifest[$k]) "expected $($Manifest[$k]), found $actual"))
                }
                if ($avUserMode -and -not $r.PSObject.Properties['av']) {
                    $checks.Add((New-GICheck 'AppVolumes' 'AgentDriver' $m.name $false 'the guest probe returned no App Volumes data'))
                } elseif ($avUserMode) {
                    # Packages attach at login, so check what the agent needs in order to attach, without a login
                    $drv = [string]$r.av.driver
                    $checks.Add((New-GICheck 'AppVolumes' 'AgentDriver' $m.name ($drv -eq 'Running') "svdriver $drv"))
                    $found = @(@($r.av.managers) | ForEach-Object { (([string]$_ -replace '^[a-z]+://', '') -split '[:/]')[0].ToLowerInvariant() })
                    $missingMgr = @($expectedMgrs | Where-Object { $found -notcontains ([string]$_).ToLowerInvariant() })
                    $cfgOk = ($found.Count -gt 0) -and ($missingMgr.Count -eq 0)
                    $cfgDetail = if ($cfgOk) { "Manager(s): $($found -join ', ')" } elseif ($found.Count -eq 0) { 'no Manager set in the agent registry' } else { "not set in the agent: $($missingMgr -join ', ')" }
                    $checks.Add((New-GICheck 'AppVolumes' 'ManagerConfig' $m.name $cfgOk $cfgDetail))
                    $unreach = @(@($r.av.reachable.PSObject.Properties) | Where-Object { -not $_.Value } | ForEach-Object { $_.Name })
                    $checks.Add((New-GICheck 'AppVolumes' 'ManagerReachable' $m.name (($found.Count -gt 0) -and ($unreach.Count -eq 0)) $(if ($unreach.Count) { "can't connect to $($unreach -join ', ')" } else { 'reachable from the guest' })))
                }
            } catch {
                $checks.Add((New-GICheck 'Guest' 'Probe' $m.name $false $_.Exception.Message))
            }
        }
        if (-not $healthy) { $checks.Add((New-GICheck 'Guest' 'Probe' $PoolName $false 'No AVAILABLE machine to probe')) }
    }

    if ($IncludeAppVolumes -and $script:GIAppVol) {
        # AVM response shapes vary by release; match each record's JSON text against the machine name
        # so the check doesn't depend on exact field names. Endpoints are set in config.
        try {
            # Computer-assigned packages attach at machine start; user-assigned ones attach at login, which an idle
            # test clone never does, so in User mode only the agent's registration is checked here.
            $computerMode = (Get-GIConfigValue $Config 'AppVolumes.AssignmentMode' 'User') -eq 'Computer'
            $packages = @(Get-GIConfigValue $Config 'AppVolumes.TestPackages' @())
            $avMaxLooks = [math]::Max(1, [int][math]::Ceiling([int](Get-GIConfigValue $Config 'Validation.AgentReadyTimeoutMin' 10) * 2))
            $avLooks = 0
            # The agent registers with the Manager a little after the machine turns AVAILABLE: look again until it shows or the window ends
            while ($true) {
                $online = @((Get-GIAppVolOnlineEntities -Config $Config).Entities)
                $onlineText = @($online | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 })
                $attachText = @()
                if ($computerMode -and $packages.Count) {
                    $attach = @(Get-GIAppVolCollection (Invoke-GIAppVolApi -Path (Get-GIAppVolEndpoint -Config $Config -Name Attachments)))
                    $attachText = @($attach | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 6 })
                }
                $pending = 0
                foreach ($m in $healthy) {
                    $short = [regex]::Escape(($m.name -split '\.')[0])
                    if (-not ($onlineText | Where-Object { $_ -match "(?i)\b$short\b" })) { $pending++; continue }
                    foreach ($pkg in $packages) {
                        if (-not $computerMode) { break }
                        $p = [regex]::Escape($pkg)
                        if (-not ($attachText | Where-Object { $_ -match "(?i)\b$short\b" -and $_ -match "(?i)$p" })) { $pending++ }
                    }
                }
                if ($pending -eq 0 -or ++$avLooks -ge $avMaxLooks) { break }
                if ($Run) { Set-GIProgress -Config $Config -Run $Run -Message 'Waiting for the App Volumes agent to register with the Manager' }
                Start-Sleep -Seconds 30
            }
            foreach ($m in $healthy) {
                $short = [regex]::Escape(($m.name -split '\.')[0])
                $isOnline = [bool]($onlineText | Where-Object { $_ -match "(?i)\b$short\b" })
                $checks.Add((New-GICheck 'AppVolumes' 'AgentOnline' $m.name $isOnline ($(if ($isOnline) { 'seen by App Volumes Manager' } else { 'not in online entities' }))))
                if (-not $computerMode) { continue }
                foreach ($pkg in $packages) {
                    $p = [regex]::Escape($pkg)
                    $hit = [bool]($attachText | Where-Object { $_ -match "(?i)\b$short\b" -and $_ -match "(?i)$p" })
                    $checks.Add((New-GICheck 'AppVolumes' "Attached:$pkg" $m.name $hit ($(if ($hit) { 'attached' } else { 'no attachment found' }))))
                }
            }
        } catch {
            $checks.Add((New-GICheck 'AppVolumes' 'Api' $PoolName $false $_.Exception.Message))
        }
    }
    return $checks.ToArray()
}

function Invoke-GIStageValidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)

    $manifest = @{}
    if ($Run.snapshot -and $Run.snapshot.manifest) {
        foreach ($p in $Run.snapshot.manifest.PSObject.Properties) { $manifest[$p.Name] = $p.Value }
    }
    $expected = $null
    $tp = $Run.stages.TestPush.data
    if ($tp -and $tp.PSObject.Properties['horizonSnapshotId']) { $expected = [string]$tp.horizonSnapshotId }

    $checks = @(Test-GIPoolHealth -Config $Config -Run $Run -PoolName $Config.Pools.Test.Name -ExpectedSnapshotId $expected `
        -Manifest $manifest -IncludeGuest -IncludeAppVolumes -AllowRecreate)
    $failed = @($checks | Where-Object { -not $_.passed })
    $Run.validation = [pscustomobject]@{ passed = ($checks.Count -gt 0 -and $failed.Count -eq 0); checks = $checks }
    Save-GIRun -Config $Config -Run $Run

    if ($failed.Count) {
        # Lane 3: move the test pool off N before anything else; N itself is kept for fix forward
        try { $back = Invoke-GITestPoolRevert -Config $Config -Run $Run }
        catch { $back = "Pushing the test pool back failed: $($_.Exception.Message)" }
        Write-GILog -Config $Config -RunId $Run.runId -Message $back -Level Warn
        Set-GIRunField -Run $Run -Name 'testFailed' -Value ([pscustomobject]@{ at = (Get-Date).ToString('o'); testPool = $back; resolution = $null })
        Save-GIRun -Config $Config -Run $Run
    }

    if ($failed.Count) {
        $first = ($failed | Select-Object -First 3 | ForEach-Object { "$($_.category)/$($_.name) on $($_.target): $($_.detail)" }) -join '; '
        throw "$($failed.Count) of $($checks.Count) checks failed. $first"
    }
    @{ Message = "All $($checks.Count) checks passed" }
}
