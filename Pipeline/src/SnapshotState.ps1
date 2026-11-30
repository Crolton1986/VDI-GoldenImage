#----------------[ Golden image snapshot lifecycle: state, naming, drift, recovery, rollback, cleanup ]----------------
# Pools decide which snapshots live. Everything else gets merged.
#
#   Base (root, never removed) > Sealed N-1 (rollback) > Sealed N (prod) > running delta
#
# state/snapshots.json records the roles the pipeline gave each sealed snapshot:
#   prod        what production pools run (last promoted and post-checked)
#   rollback    the previous prod: production goes back here on a rollback (depth N-1)
#   testing     sealed by a run that hasn't reached production yet
#   rolledBack  snapshots production was rolled back from; kept for inspection until removed by hand
#   abandoned   testing snapshots given up on (redo, reject, replaced by a fix-forward child)
#   cleanupDue  set when production moves; the off-hours cleanup clears it
#
# Lanes (see docs/snapshot-lifecycle.webp):
#   1 perfect run   start on prod, patch, seal, snapshot N, test, promote, cleanup
#   2 fail early    collect guest logs, power off, revert to the start snapshot; nothing created or deleted
#   3 test fails    test pool back to prod first, then the operator picks fix forward (N.1 under N) or redo
#   4 prod rollback every production pool back to N-1 by image push; N tagged and kept; GI VM untouched
#   5 cleanup       off-hours, after pushes finished: keep in-use and role snapshots, delete the rest, consolidate

$script:GISealedSnapshotPatterns = @('*_sealed', '*_sealed-*', '*_sealed.*', '*_drift', '*_drift-*')
$script:GILegacySnapshotPatterns = @('GI-*', 'pre-maint-*')
$script:GIDriftEventTypes = @('VmPoweredOnEvent', 'VmReconfiguredEvent', 'VmGuestRebootEvent', 'VmResettingEvent')

#----- State file -----

function Get-GISnapshotStatePath {
    param([Parameter(Mandatory)] [hashtable] $Config)
    Join-Path $Config.Paths.State 'snapshots.json'
}

function Get-GIObjProp {
    # StrictMode-safe property read on a parsed JSON object or a hashtable
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } else { return $Default } }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $Default
}

function ConvertTo-GISnapshotRef {
    # Any object with id/name (and optionally runId) -> snapshot ref, or $null
    param($Object, $RunId = $null)
    if ($null -eq $Object) { return $null }
    $r = if ($RunId) { $RunId } else { Get-GIObjProp $Object 'runId' }
    New-GISnapshotRef (Get-GIObjProp $Object 'id') (Get-GIObjProp $Object 'name') $r
}

function New-GISnapshotRef {
    # { id; name; runId } or $null
    param($Id, $Name, $RunId)
    if (-not $Id -and -not $Name) { return $null }
    [pscustomobject]@{ id = [string]$Id; name = [string]$Name; runId = $(if ($RunId) { [string]$RunId } else { $null }) }
}

function Get-GISnapshotState {
    <#
    .SYNOPSIS
      Reads state/snapshots.json. The first read on an image that predates it seeds 'prod' from
      lastKnownGood.json and marks the rollback slot for seeding from the vCenter chain at the next cleanup.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config)
    $path = Get-GISnapshotStatePath -Config $Config
    $raw = if (Test-Path -LiteralPath $path) { Read-GIJsonFile -Path $path } else { $null }
    $get = { param($n, $d) if ($raw -and $raw.PSObject.Properties[$n]) { $raw.$n } else { $d } }
    $ref = { param($o) ConvertTo-GISnapshotRef $o }
    $state = [pscustomobject]@{
        schemaVersion     = 1
        prod              = & $ref (& $get 'prod' $null)
        rollback          = & $ref (& $get 'rollback' $null)
        testing           = & $ref (& $get 'testing' $null)
        rolledBack        = @(@(& $get 'rolledBack' @()) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ id = [string](Get-GIObjProp $_ 'id' ''); name = [string](Get-GIObjProp $_ 'name' ''); runId = [string](Get-GIObjProp $_ 'runId' ''); at = [string](Get-GIObjProp $_ 'at' '') } })
        abandoned         = @(@(& $get 'abandoned' @()) | Where-Object { $_ } | ForEach-Object { ConvertTo-GISnapshotRef $_ } | Where-Object { $_ })
        cleanupDue        = [bool](& $get 'cleanupDue' $false)
        cleanupDueSince   = & $get 'cleanupDueSince' $null
        seedRollback      = [bool](& $get 'seedRollback' $false)
        lastCleanup       = & $get 'lastCleanup' $null
    }
    if (-not $raw) {
        $lkgPath = Join-Path $Config.Paths.State 'lastKnownGood.json'
        if (Test-Path -LiteralPath $lkgPath) {
            $lkg = Read-GIJsonFile -Path $lkgPath
            $state.prod = New-GISnapshotRef (Get-GIObjProp $lkg 'snapshotId') (Get-GIObjProp $lkg 'snapshotName') (Get-GIObjProp $lkg 'runId')
            $state.seedRollback = [bool]$state.prod
        }
    }
    return $state
}

function Save-GISnapshotState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $State)
    Write-GIJsonAtomic -Path (Get-GISnapshotStatePath -Config $Config) -InputObject $State
}

function Test-GISnapshotRefMatch {
    # True when a snapshot (Id/Name) is the one a state ref points at. Id wins; a name alone matches on name.
    param($Ref, [string] $Id, [string] $Name)
    if (-not $Ref) { return $false }
    if ($Ref.id -and $Id) { return ([string]$Ref.id -eq $Id) }
    return ($Ref.name -and [string]$Ref.name -eq $Name)
}

function Get-GISnapshotRoles {
    <#
    .SYNOPSIS
      Snapshot id/name -> reason it must be kept, from the state file. Used by retention and the dashboard.
    #>
    param([Parameter(Mandatory)] $State)
    $roles = [System.Collections.Generic.List[object]]::new()
    if ($State.prod)     { $roles.Add([pscustomobject]@{ Ref = $State.prod; Reason = 'Production snapshot' }) }
    if ($State.rollback) { $roles.Add([pscustomobject]@{ Ref = $State.rollback; Reason = 'Rollback point (N-1)' }) }
    if ($State.testing)  { $roles.Add([pscustomobject]@{ Ref = $State.testing; Reason = 'In testing' }) }
    foreach ($r in @($State.rolledBack)) { $roles.Add([pscustomobject]@{ Ref = $r; Reason = "Rolled back from production$(if ($r.at) { " on $(([datetime]$r.at).ToString('yyyy-MM-dd'))" }); kept for inspection" }) }
    return $roles.ToArray()
}

function Set-GITestingSnapshot {
    # Snapshot stage: the run's new sealed snapshot is now under test. A fix-forward run replaces its parent.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)
    $s = Get-GISnapshotState -Config $Config
    $new = ConvertTo-GISnapshotRef $Run.snapshot $Run.runId
    if (-not $new) { return }
    if ($s.testing -and -not (Test-GISnapshotRefMatch $s.testing $new.id $new.name)) {
        $s.abandoned = @($s.abandoned) + @($s.testing)
        $s.cleanupDue = $true
        if (-not $s.cleanupDueSince) { $s.cleanupDueSince = (Get-Date).ToString('o') }
    }
    $s.testing = $new
    Save-GISnapshotState -Config $Config -State $s
}

function Set-GIPromotedSnapshot {
    # PostCheck passed: prod moves to the run's snapshot, the old prod becomes the rollback point, cleanup is due.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)
    $s = Get-GISnapshotState -Config $Config
    $new = ConvertTo-GISnapshotRef (Get-GIObjProp $Run 'snapshot') $Run.runId
    if (-not $new) { return $s }
    if (-not (Test-GISnapshotRefMatch $s.prod $new.id $new.name)) { $s.rollback = $s.prod }
    $s.prod = $new
    if (Test-GISnapshotRefMatch $s.testing $new.id $new.name) { $s.testing = $null }
    $s.seedRollback = $false
    $s.cleanupDue = $true
    $s.cleanupDueSince = (Get-Date).ToString('o')
    Save-GISnapshotState -Config $Config -State $s
    return $s
}

function Set-GIAbandonedSnapshot {
    # Redo or reject: the testing snapshot is given up on and becomes a cleanup candidate.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [string] $RunId)
    $s = Get-GISnapshotState -Config $Config
    if (-not $s.testing) { return $s }
    if ($RunId -and $s.testing.runId -and $s.testing.runId -ne $RunId) { return $s }
    $s.abandoned = @($s.abandoned) + @($s.testing)
    $s.testing = $null
    $s.cleanupDue = $true
    if (-not $s.cleanupDueSince) { $s.cleanupDueSince = (Get-Date).ToString('o') }
    Save-GISnapshotState -Config $Config -State $s
    return $s
}

#----- Naming -----

function New-GISealedSnapshotName {
    <#
    .SYNOPSIS
      '<image>_<yyyy-MM>_sealed'. A second fresh seal in the same month gets '-2', '-3'.
      A fix-forward seal is a child of the snapshot it fixes: '<parent>.1', '.2' (the parent's own '.N' is dropped).
      Kind 'Drift' gives '<image>_<yyyy-MM-dd>_drift'.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Image,
        [AllowEmptyCollection()] [string[]] $Existing = @(),
        [string] $FixForwardOf = '',
        [ValidateSet('Sealed', 'Drift')] [string] $Kind = 'Sealed',
        [datetime] $At = (Get-Date)
    )
    $img = ($Image.Trim() -replace '[^\w.-]', '-')
    if ($FixForwardOf) {
        $base = $FixForwardOf -replace '\.\d+$', ''
        for ($i = 1; ; $i++) { $n = "$base.$i"; if ($Existing -notcontains $n) { return $n } }
    }
    $base = if ($Kind -eq 'Drift') { "${img}_$($At.ToString('yyyy-MM-dd'))_drift" } else { "${img}_$($At.ToString('yyyy-MM'))_sealed" }
    if ($Existing -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { $n = "$base-$i"; if ($Existing -notcontains $n) { return $n } }
}

function Get-GIManagedSnapshotPatterns {
    # Names retention may remove: sealed and drift snapshots, plus the legacy names of earlier versions.
    param([Parameter(Mandatory)] [hashtable] $Config)
    $legacyPrefix = [string](Get-GIConfigValue $Config 'Snapshots.NamePrefix' 'Baseline')
    $legacy = @($script:GILegacySnapshotPatterns)
    if ($legacyPrefix.Trim()) { $legacy += "$($legacyPrefix.Trim()) *" }
    return @(@($script:GISealedSnapshotPatterns) + $legacy | Select-Object -Unique)
}

function Format-GISnapshotDescription {
    # 'Run <id>. KBs: KB1, KB2. Manifest: {...}' trimmed to vCenter's 4000 characters (KBs first, so they survive)
    param([Parameter(Mandatory)] [string] $RunId, [AllowEmptyCollection()] [string[]] $Kbs = @(), [hashtable] $Manifest = @{}, [string] $Note = '')
    $kbText = if (@($Kbs).Count) { (@($Kbs) | Select-Object -Unique) -join ', ' } else { 'none' }
    $d = "Run $RunId. $(if ($Note) { "$Note. " })KBs: $kbText. Manifest: $($Manifest | ConvertTo-Json -Compress)"
    if ($d.Length -gt 4000) { $d = $d.Substring(0, 3997) + '...' }
    return $d
}

#----- Drift (lane 1: the VM changed since its snapshot) -----

function Test-GIDriftEvent {
    param([Parameter(Mandatory)] $VIEvent)
    $names = @($VIEvent.PSObject.TypeNames | ForEach-Object { ($_ -split '\.')[-1] })
    if ($VIEvent.PSObject.Properties['EventTypeId'] -and $VIEvent.EventTypeId) { $names += ([string]$VIEvent.EventTypeId -split '\.')[-1] }
    return [bool]($names | Where-Object { $script:GIDriftEventTypes -contains $_ })
}

function Get-GIVmDrift {
    <#
    .SYNOPSIS
      Did the VM change since it was last put on its current snapshot? Looks for power-on and reconfigure events after
      max(snapshot created, last revert). Returns @{ Drift; Snapshot; Events; Error }. Unreadable events count as drift:
      a spare snapshot is cheap, lost manual work isn't.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $VM)
    $cur = @(Get-Snapshot -VM $VM -ErrorAction SilentlyContinue | Where-Object { $_.IsCurrent }) | Select-Object -First 1
    if (-not $cur) { return [pscustomobject]@{ Drift = $false; Snapshot = $null; Events = @(); Error = 'The VM has no snapshot' } }
    $since = [datetime]$cur.Created
    try {
        $rev = Get-GIVmRevertEvent -VM $VM -Since $since
        if ($rev -and [datetime]$rev.CreatedTime -gt $since) { $since = [datetime]$rev.CreatedTime }
        $ev = @(Get-VIEvent -Entity $VM -Start $since.AddSeconds(1) -MaxSamples 2000 -ErrorAction Stop | Where-Object { Test-GIDriftEvent $_ })
    } catch {
        return [pscustomobject]@{ Drift = $true; Snapshot = $cur; Events = @(); Error = "Couldn't read vCenter events ($($_.Exception.Message))" }
    }
    [pscustomobject]@{ Drift = ($ev.Count -gt 0); Snapshot = $cur; Events = $ev; Error = $null }
}

#----- Lane 2: revert on a failed Maintain -----

function Invoke-GIMaintainFailureRecovery {
    <#
    .SYNOPSIS
      After a Maintain failure (guest logs already collected): power the VM off, revert to the run's start snapshot.
      Nothing is created or deleted, so pools and the rollback point never see the failed run. Never throws;
      returns a message for the log.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run, [Parameter(Mandatory)] $VM)
    $start = Get-GIRunProp $Run 'startSnapshot'
    if (-not $start -or -not $start.id) { return 'Not reverted: this run has no start snapshot recorded' }
    try {
        $v = Get-VM -Id $VM.Id -ErrorAction Stop
        if ($v.PowerState -ne 'PoweredOff') {
            try { Stop-VMGuest -VM $v -Confirm:$false -ErrorAction Stop | Out-Null } catch { Write-Verbose "Guest shutdown: $($_.Exception.Message)" }
            $deadline = (Get-Date).AddMinutes([int](Get-GIConfigValue $Config 'GoldenImage.FailureShutdownTimeoutMin' 5))
            while ((Get-VM -Id $VM.Id).PowerState -ne 'PoweredOff' -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 15 }
            if ((Get-VM -Id $VM.Id).PowerState -ne 'PoweredOff') { Stop-VM -VM (Get-VM -Id $VM.Id) -Kill -Confirm:$false -ErrorAction Stop | Out-Null }
        }
        $snap = @(Get-Snapshot -VM (Get-VM -Id $VM.Id) -ErrorAction Stop | Where-Object { [string]$_.Id -eq [string]$start.id }) | Select-Object -First 1
        if (-not $snap) { return "Not reverted: start snapshot '$($start.name)' is gone" }
        Set-VM -VM (Get-VM -Id $VM.Id) -Snapshot $snap -Confirm:$false -ErrorAction Stop | Out-Null
        Set-GIRunField -Run $Run -Name 'revertedOnFailure' -Value $true
        Save-GIRun -Config $Config -Run $Run
        return "Powered off and reverted golden VM to '$($start.name)'"
    } catch {
        return "Revert to '$($start.name)' failed: $($_.Exception.Message). Revert the golden VM by hand before the next run."
    }
}

#----- Lane 3: test pool fails -----

function Invoke-GITestPoolRevert {
    <#
    .SYNOPSIS
      Pushes the test pool back to the production snapshot, so testers aren't left on a broken image.
      Never touches a snapshot a pool points at. Returns a message; throws only when the push itself fails.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $Run)
    $s = Get-GISnapshotState -Config $Config
    if (-not $s.prod) { return 'Test pool left on the new snapshot: no production snapshot is recorded yet' }
    $test = [string]$Config.Pools.Test.Name
    $img  = Get-GIHorizonBaseImage -Config $Config -SnapshotName $s.prod.name
    $pool = Get-GIHorizonPool -Name $test
    $info = Get-GIPoolImageInfo -Pool $pool
    if ([string]$info.SnapshotId -eq [string]$img.Snapshot.id -and -not $info.PendingSnapshotId) { return "Test pool '$test' is already on $($s.prod.name)" }
    if ($info.PendingSnapshotId) { Stop-GIHorizonPushImage -PoolId $pool.id }
    Set-GIProgress -Config $Config -Run $Run -Message "Pushing test pool back to $($s.prod.name)"
    Invoke-GIHorizonPushImage -PoolId $pool.id -ParentVmId $img.BaseVm.id -SnapshotId $img.Snapshot.id -StartTime (Get-Date) -LogoffPolicy 'FORCE_LOGOFF' -StopOnFirstError $true
    $timeout = [int](Get-GIConfigValue $Config 'Pools.PushTimeoutMin' 120)
    Wait-GIPoolPush -Config $Config -Run $Run -PoolName $test -ExpectedSnapshotId ([string]$img.Snapshot.id) -TimeoutMinutes $timeout | Out-Null
    return "Test pool '$test' pushed back to $($s.prod.name)"
}

#----- Lane 4: production rollback -----

function Invoke-GIRollbackProduction {
    <#
    .SYNOPSIS
      Pushes every production pool back to the rollback snapshot (N-1), together. Tags the snapshot they were on as
      rolled back (state + vCenter description) so cleanup keeps it. The golden VM is not touched.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [string] $SnapshotName,
        [datetime] $StartTime = (Get-Date),
        [switch] $ForceLogoff,
        [string] $RunId
    )
    $s = Get-GISnapshotState -Config $Config
    if (-not $SnapshotName) {
        if (-not $s.rollback) { throw 'No rollback snapshot is recorded for this image (N-1); pass -SnapshotName.' }
        $SnapshotName = $s.rollback.name
    }
    $img = Get-GIHorizonBaseImage -Config $Config -SnapshotName $SnapshotName
    $policy = if ($ForceLogoff) { 'FORCE_LOGOFF' } else { 'WAIT_FOR_LOGOFF' }
    $names = @($Config.Pools.Production | ForEach-Object { [string]$_.Name })
    if (-not $PSCmdlet.ShouldProcess(($names -join ', '), "Roll back to $SnapshotName ($policy) at $StartTime")) { return }

    $pools = foreach ($n in $names) { Get-GIHorizonPool -Name $n }
    foreach ($p in $pools) {
        $info = Get-GIPoolImageInfo -Pool $p
        if ($info.PendingSnapshotId) { Stop-GIHorizonPushImage -PoolId $p.id }
    }
    $done = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $pools) {
        Invoke-GIHorizonPushImage -PoolId $p.id -ParentVmId $img.BaseVm.id -SnapshotId $img.Snapshot.id -StartTime $StartTime -LogoffPolicy $policy
        $done.Add([string]$p.name)
    }

    # Tag the snapshot production left; it stays until removed by hand
    $from = $s.prod
    if ($from -and -not (Test-GISnapshotRefMatch $from ([string]$img.Snapshot.id) $SnapshotName) -and $from.name -ne $SnapshotName) {
        $at = Get-Date
        $s.rolledBack = @($s.rolledBack) + @([pscustomobject]@{ id = $from.id; name = $from.name; runId = $from.runId; at = $at.ToString('o') })
        try {
            $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
            $snap = @(Get-Snapshot -VM $vm -ErrorAction Stop | Where-Object { [string]$_.Id -eq [string]$from.id -or $_.Name -eq $from.name }) | Select-Object -First 1
            if ($snap -and [string]$snap.Description -notmatch '^\[ROLLED BACK') {
                $desc = "[ROLLED BACK $($at.ToString('yyyy-MM-dd'))] $($snap.Description)"
                if ($desc.Length -gt 4000) { $desc = $desc.Substring(0, 4000) }
                Set-Snapshot -Snapshot $snap -Description $desc -Confirm:$false -ErrorAction Stop | Out-Null
            }
        } catch { Write-Verbose "Tagging $($from.name) in vCenter failed: $($_.Exception.Message)" }
        $newProd = if ($s.rollback -and $s.rollback.name -eq $SnapshotName) { $s.rollback } else { New-GISnapshotRef ([string]$img.Snapshot.id) $SnapshotName $null }
        $s.prod = $newProd
        $s.rollback = $null
        Save-GISnapshotState -Config $Config -State $s
        if (-not $RunId -and $from.runId) { $RunId = $from.runId }
    }
    if ($RunId) {
        try {
            $run = Get-GIRun -Config $Config -RunId $RunId
            $run.status = 'RolledBack'
            $run.progress = "Production rolled back to $SnapshotName"
            Save-GIRun -Config $Config -Run $run
            Write-GILog -Config $Config -RunId $RunId -Message "Rolled back production pools ($($done -join ', ')) to $SnapshotName; $(if ($from) { "$($from.name) is tagged rolled back and kept" })" -Level Warn
        } catch { Write-Verbose "Run $RunId not updated: $($_.Exception.Message)" }
    }
    [pscustomobject]@{ Pools = $done.ToArray(); SnapshotName = $SnapshotName; RolledBackFrom = $(if ($from) { $from.name }); StartTime = $StartTime; LogoffPolicy = $policy }
}

#----- Lane 5: off-hours cleanup -----

function Test-GIInTimeWindow {
    # Is $At inside 'HH:mm'-'HH:mm'? Handles windows across midnight (22:00-04:00).
    param([Parameter(Mandatory)] [string] $Start, [Parameter(Mandatory)] [string] $End, [datetime] $At = (Get-Date))
    $s = [timespan]::Parse($Start); $e = [timespan]::Parse($End); $t = $At.TimeOfDay
    if ($s -eq $e) { return $true }
    if ($s -lt $e) { return ($t -ge $s -and $t -lt $e) }
    return ($t -ge $s -or $t -lt $e)
}

function Get-GICleanupGate {
    <#
    .SYNOPSIS
      Should the cleanup run now? Returns @{ Run; Reason }. Needs cleanupDue (or -Force), the cleanup window, and no pool
      with a pending push or machines still provisioning: a merge during a push slows both and can fail the push.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config, [switch] $Force, [datetime] $At = (Get-Date))
    $s = Get-GISnapshotState -Config $Config
    if (-not $s.cleanupDue -and -not $Force) { return [pscustomobject]@{ Run = $false; Reason = 'No cleanup due' } }
    $win = Get-GIConfigValue $Config 'Snapshots.CleanupWindow' @{ Start = '01:00'; End = '05:00' }
    if (-not $Force -and -not (Test-GIInTimeWindow -Start ([string]$win.Start) -End ([string]$win.End) -At $At)) {
        return [pscustomobject]@{ Run = $false; Reason = "Outside the cleanup window ($($win.Start)-$($win.End))" }
    }
    foreach ($n in (Get-GIConfigPoolNames -Config $Config)) {
        $info = Get-GIPoolImageInfo -Pool (Get-GIHorizonPool -Name $n)
        if ($info.PendingSnapshotId) { return [pscustomobject]@{ Run = $false; Reason = "Pool '$n' has a push in progress" } }
        $busy = @(Get-GIHorizonPoolMachines -PoolId $info.PoolId | Where-Object { $script:GITransientMachineStates -contains $_.state })
        if ($busy.Count) { return [pscustomobject]@{ Run = $false; Reason = "Pool '$n' has $($busy.Count) machine(s) still provisioning" } }
    }
    [pscustomobject]@{ Run = $true; Reason = 'Due' }
}

function Invoke-GISnapshotCleanup {
    <#
    .SYNOPSIS
      Lane 5. When the gate allows: delete every pipeline snapshot that no pool uses and that has no role (prod, rollback,
      testing, rolled back), one at a time with consolidation, then confirm vCenter no longer flags consolidation.
      Records the result on the production run and the state file; emails the report when something needs attention.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [hashtable] $Config, [switch] $Force)
    $gate = Get-GICleanupGate -Config $Config -Force:$Force
    if (-not $gate.Run) { return [pscustomobject]@{ Ran = $false; Reason = $gate.Reason } }

    $s = Get-GISnapshotState -Config $Config
    $run = $null
    if ($s.prod -and $s.prod.runId) { try { $run = Get-GIRun -Config $Config -RunId $s.prod.runId } catch { $run = $null } }

    $life = Invoke-GISnapshotLifecycle -Config $Config -Run $run
    $rec = ConvertTo-GIRetentionRecord -Result $life
    $attention = [System.Collections.Generic.List[string]]::new()
    foreach ($e in $life.Errors) { $attention.Add($e) }

    # Confirm 'consolidation needed' is clear; one more pass if not, then alert
    try {
        $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
        if ($vm.ExtensionData.Runtime.ConsolidationNeeded) {
            $c = Invoke-GIGoldenConsolidation -Config $Config -VM $vm
            if (-not $c.Ok) { $attention.Add("vCenter still flags the golden VM as needing consolidation: $($c.Message)") }
        }
    } catch { $attention.Add("Couldn't check consolidation: $($_.Exception.Message)") }

    $s = Get-GISnapshotState -Config $Config
    $removedNames = @($life.Removed)
    $s.abandoned = @($s.abandoned | Where-Object { $_ -and $removedNames -notcontains $_.name })
    $s.lastCleanup = [pscustomobject]@{ at = (Get-Date).ToString('o'); mode = $life.Mode; removed = $removedNames; chain = $life.Chain; attention = @($attention) }
    if ($life.Mode -eq 'Prune' -and -not $attention.Count) { $s.cleanupDue = $false; $s.cleanupDueSince = $null }
    if ($life.Mode -eq 'ReportOnly') { $s.cleanupDue = $false; $s.cleanupDueSince = $null }
    Save-GISnapshotState -Config $Config -State $s

    $msg = "Snapshot cleanup $($life.Mode): removed $($removedNames.Count)$(if ($removedNames.Count) { " ($($removedNames -join ', '))" }). Chain: $($life.Chain)"
    if ($null -ne $rec.freedGb) { $msg += ". Freed $($rec.freedGb) GB" }
    if ($run) {
        Write-GILog -Config $Config -RunId $run.runId -Message $msg -Level $(if ($attention.Count) { 'Warn' } else { 'Info' })
        foreach ($w in $life.Warnings) { Write-GILog -Config $Config -RunId $run.runId -Message $w -Level Warn }
        foreach ($a in $attention) { Write-GILog -Config $Config -RunId $run.runId -Message $a -Level Error }
        if ($attention.Count) { $rec.errors = @($attention) }
        Set-GIRunField -Run $run -Name 'retention' -Value $rec
        Save-GIRun -Config $Config -Run $run
        Save-GIReport -Config $Config -Run $run | Out-Null
        if ($attention.Count) { Send-GIReport -Config $Config -Run $run -Subject "[VDI Pipeline] $($Config.GoldenImage.VmName): snapshot cleanup needs attention" }
    }
    [pscustomobject]@{ Ran = $true; Reason = $gate.Reason; Mode = $life.Mode; Removed = $removedNames; Chain = $life.Chain; Attention = @($attention); Message = $msg }
}

#----- Lane 3 decisions: fix forward or redo -----

function Resolve-GITestFailedRun {
    # The run a fix forward or redo follows: it must have failed on the test pool and not be resolved yet.
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] [string] $RunId)
    $src = Get-GIRun -Config $Config -RunId $RunId
    if ($src.status -ne 'TestFailed') { throw "Run $RunId is '$($src.status)'; fix forward and redo only follow a run that failed on the test pool." }
    $tf = Get-GIRunProp $src 'testFailed'
    if ($tf -and $tf.PSObject.Properties['resolution'] -and $tf.resolution) { throw "Run $RunId was already followed up ($($tf.resolution.action) in run $($tf.resolution.runId))." }
    if (-not $src.snapshot -or -not $src.snapshot.name) { throw "Run $RunId has no snapshot to fix forward from." }
    return $src
}

function Initialize-GIFollowUpRun {
    <#
    .SYNOPSIS
      Lane 3. Ties a new run to a test-failed run before its stages start.
      FixForward: the new run starts on that run's snapshot N and seals N.1 under it; N stays in testing until N.1 replaces it.
      Redo: N is abandoned (cleanup removes it) and the new run starts from production (N-1) as a normal lane 1 run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] [string] $FromRunId,
        [Parameter(Mandatory)] [ValidateSet('FixForward', 'Redo')] [string] $Action
    )
    $src = Resolve-GITestFailedRun -Config $Config -RunId $FromRunId
    if ($Action -eq 'FixForward') {
        Set-GIRunOptions -Config $Config -Run $Run -StartSnapshot ([string]$src.snapshot.name) -FixForwardFrom $FromRunId
    } else {
        $null = Set-GIAbandonedSnapshot -Config $Config -RunId $FromRunId
    }
    $tf = Get-GIRunProp $src 'testFailed'
    if (-not $tf) { $tf = [pscustomobject]@{ at = $null; testPool = $null; resolution = $null } }
    Add-Member -InputObject $tf -NotePropertyName resolution -NotePropertyValue ([pscustomobject]@{ action = $Action; runId = $Run.runId; at = (Get-Date).ToString('o') }) -Force
    Set-GIRunField -Run $src -Name 'testFailed' -Value $tf
    $src.progress = if ($Action -eq 'FixForward') { "Fix forward in run $($Run.runId)" } else { "Redone in run $($Run.runId)" }
    Save-GIRun -Config $Config -Run $src
    Write-GILog -Config $Config -RunId $Run.runId -Message "$(if ($Action -eq 'FixForward') { "Fix forward from $($src.snapshot.name) (run $FromRunId)" } else { "Redo of run $FromRunId from production; $($src.snapshot.name) is abandoned" })"
}
