#----------------[ Golden image snapshot creation + retention ]----------------
# New snapshots: '<Snapshots.NamePrefix> yy.MM.dd.HHmm'. State roles and the lane overview live in SnapshotState.ps1.
#
# Retention (lane 5) only touches snapshots the pipeline manages: '<Snapshots.NamePrefix> *', and names this pipeline
# used before ('*_sealed*', '*_drift*', 'GI-*', 'pre-maint-*'). Anything else, including the root, is kept.
# A managed snapshot is kept when it is:
#   - used by any Horizon pool, or the target of a pending push (and, with ProtectAncestors, any parent of that target)
#   - the production snapshot, the rollback point (N-1), in testing, or tagged rolled back
#   - the current run's snapshot
# Everything else is removed. vSphere merges a removed snapshot's changes into its child, so the chain shrinks to
#   Base > N-1 (rollback) > N (prod)
# and nothing a pool uses changes.

function Get-GISnapshotPruneCandidates {
    <#
    .SYNOPSIS
      Pure decision logic. Input snapshots need Id, Name, Created, ParentId ($null for root).
      -Keep maps a snapshot id or name to the reason it stays. Returns Id, Name, Created, Action (Keep|Remove), Reason.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Snapshots,
        [hashtable] $Keep = @{},
        [AllowEmptyCollection()] [string[]] $PendingIds = @(),
        [AllowEmptyCollection()] [string[]] $PendingNames = @(),
        [bool] $ProtectAncestors = $true,
        [string[]] $ManagedPatterns = @('*_sealed', '*_sealed-*', '*_sealed.*', '*_drift', '*_drift-*', 'GI-*', 'pre-maint-*')
    )
    $isLike = { param($name, $patterns) foreach ($pt in $patterns) { if ($name -like $pt) { return $true } }; return $false }
    $byId = @{}
    foreach ($s in $Snapshots) { $byId[[string]$s.Id] = $s }

    $reasonFor = @{}
    foreach ($s in $Snapshots) {
        $id = [string]$s.Id
        if ($Keep.ContainsKey($id)) { $reasonFor[$id] = [string]$Keep[$id] }
        elseif ($s.Name -and $Keep.ContainsKey([string]$s.Name)) { $reasonFor[$id] = [string]$Keep[[string]$s.Name] }
        if ($PendingIds -contains $id -or $PendingNames -contains $s.Name) {
            $reasonFor[$id] = 'Pending push'
            if ($ProtectAncestors) {
                $seen = @{}; $cur = $s
                while ($cur -and $cur.ParentId -and -not $seen.ContainsKey([string]$cur.ParentId)) {
                    $p = [string]$cur.ParentId; $seen[$p] = $true
                    if (-not $reasonFor.ContainsKey($p)) { $reasonFor[$p] = 'Parent of a pending push' }
                    $cur = $byId[$p]
                }
            }
        }
    }

    foreach ($s in ($Snapshots | Sort-Object { [datetime]$_.Created })) {
        $id = [string]$s.Id
        $action = 'Keep'
        $reason = if (-not $s.ParentId) { 'Root snapshot (base)' }
                  elseif (-not (& $isLike $s.Name $ManagedPatterns)) { 'Not created by pipeline' }
                  elseif ($reasonFor.ContainsKey($id)) { $reasonFor[$id] }
                  else {
                      $action = 'Remove'
                      if ($s.Name -like 'pre-maint-*') { 'Safety snapshot from an earlier pipeline version' }
                      elseif ($s.Name -like '*_drift*') { 'Drift snapshot no pool uses' }
                      else { 'No pool uses it and it is not the rollback point' }
                  }
        [pscustomobject]@{ Id = $id; Name = $s.Name; Created = $s.Created; Action = $action; Reason = $reason }
    }
}

function Get-GISnapshotChainDepth {
    # Depth of the deepest snapshot (root = 1)
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Snapshots)
    $byId = @{}; foreach ($s in $Snapshots) { $byId[[string]$s.Id] = $s }
    $max = 0
    foreach ($s in $Snapshots) {
        $d = 1; $cur = $s; $guard = 0
        while ($cur.ParentId -and $byId.ContainsKey([string]$cur.ParentId) -and $guard -lt 1000) {
            $d++; $cur = $byId[[string]$cur.ParentId]; $guard++
        }
        if ($d -gt $max) { $max = $d }
    }
    return $max
}

function ConvertTo-GISnapshotInfo {
    # Maps PowerCLI VirtualMachineSnapshot objects to the shape the pure functions need
    param([Parameter(Mandatory, ValueFromPipeline)] $Snapshot)
    process {
        [pscustomobject]@{
            Id       = [string]$Snapshot.Id
            Name     = $Snapshot.Name
            Created  = $Snapshot.Created
            ParentId = if ($Snapshot.ParentSnapshotId) { [string]$Snapshot.ParentSnapshotId } else { $null }
            IsCurrent = [bool]($Snapshot.PSObject.Properties['IsCurrent'] -and $Snapshot.IsCurrent)
            Raw      = $Snapshot
        }
    }
}

function Get-GISnapshotNamePrefix {
    param([Parameter(Mandatory)] [hashtable] $Config)
    $p = [string](Get-GIConfigValue $Config 'Snapshots.NamePrefix' 'Baseline')
    if (-not $p.Trim()) { $p = 'Baseline' }
    return $p.Trim()
}

function New-GISnapshotName {
    # '<prefix> yy.MM.dd.HHmm'; '-2', '-3' when that name is already on the VM (two seals in one minute)
    param([Parameter(Mandatory)] [string] $Prefix, [AllowEmptyCollection()] [string[]] $Existing = @(), [datetime] $At = (Get-Date))
    $base = "$Prefix $($At.ToString('yy.MM.dd.HHmm'))"
    if ($Existing -notcontains $base) { return $base }
    for ($i = 2; ; $i++) { $n = "$base-$i"; if ($Existing -notcontains $n) { return $n } }
}

function New-GIGoldenSnapshot {
    <#
    .SYNOPSIS
      Snapshots the powered-off, sealed golden VM as '<Snapshots.NamePrefix> yy.MM.dd.HHmm' (default
      'Baseline 26.11.30.1405'), with the run id, installed KBs and version manifest in the description.
      Memory and quiesce off: small delta, clean push.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] $Run,
        [hashtable] $Manifest = @{},
        [AllowEmptyCollection()] [string[]] $Kbs = @()
    )
    $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
    if ($vm.PowerState -ne 'PoweredOff') {
        throw "Golden VM '$($vm.Name)' is $($vm.PowerState); it must be powered off (sealed) before the snapshot."
    }
    $existing = @(Get-Snapshot -VM $vm -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
    $note = ''
    if (Get-GIRunOption -Run $Run -Name 'fixForwardFrom' -Default '') {
        $start = Get-GIRunProp $Run 'startSnapshot'
        if ($start -and $start.name) { $note = "Fix forward of $($start.name)" }
    }
    $name = New-GISnapshotName -Prefix (Get-GISnapshotNamePrefix -Config $Config) -Existing $existing
    $desc = Format-GISnapshotDescription -RunId $Run.runId -Kbs $Kbs -Manifest $Manifest -Note $note

    if (-not $PSCmdlet.ShouldProcess($vm.Name, "Create snapshot $name")) { return }
    $snap = New-Snapshot -VM $vm -Name $name -Description $desc -Memory:$false -Quiesce:$false -Confirm:$false -ErrorAction Stop
    # A plain object, not the hashtable: a hashtable's own properties (Keys, Values, Count) would be read as component names downstream
    $mf = [ordered]@{}
    foreach ($k in $Manifest.Keys) { $mf[[string]$k] = [string]$Manifest[$k] }
    [pscustomobject]@{
        id        = [string]$snap.Id
        name      = $snap.Name
        createdAt = ([datetime]$snap.Created).ToString('o')
        manifest  = [pscustomobject]$mf
        kbs       = @($Kbs)
    }
}

function Get-GISnapshotUsage {
    <#
    .SYNOPSIS
      Which golden VM snapshots Horizon pools use. Horizon reports its own snapshot ids; they are mapped
      to names via /external/v1/base-snapshots. Returns @{ Current; Pending; Unresolved }, where
      Unresolved lists pools on the golden VM whose snapshot id no longer maps to a snapshot.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config)

    $img = Get-GIHorizonBaseImage -Config $Config
    $idToName = @{}
    foreach ($s in $img.AllSnapshots) { $idToName[[string]$s.id] = $s.name }

    $current    = [System.Collections.Generic.HashSet[string]]::new()
    $pending    = [System.Collections.Generic.HashSet[string]]::new()
    $unresolved = [System.Collections.Generic.List[string]]::new()
    foreach ($pool in (Get-GIHorizonPools)) {
        $info = Get-GIPoolImageInfo -Pool $pool
        if ($info.ParentVmId -and $info.ParentVmId -eq $img.BaseVm.id -and $info.SnapshotId) {
            if ($idToName.ContainsKey([string]$info.SnapshotId)) { [void]$current.Add($idToName[[string]$info.SnapshotId]) }
            else { $unresolved.Add([string]$info.Name) }
        }
        if ($info.PendingParentVmId -and $info.PendingParentVmId -eq $img.BaseVm.id -and $info.PendingSnapshotId) {
            if ($idToName.ContainsKey([string]$info.PendingSnapshotId)) { [void]$pending.Add($idToName[[string]$info.PendingSnapshotId]) }
            else { $unresolved.Add("$($info.Name) (pending)") }
        }
    }
    return @{ Current = @($current); Pending = @($pending); Unresolved = @($unresolved) }
}

function Get-GIProtectedSnapshotNames {
    # Snapshot names on the golden VM that Horizon pools use now or have a push pending for.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [hashtable] $Config)
    $u = Get-GISnapshotUsage -Config $Config
    return @(@($u.Current) + @($u.Pending) | Select-Object -Unique)
}

function Get-GIGoldenSpace {
    # Used space of the golden VM and free space on its datastores. Informational: $null on failure.
    param([Parameter(Mandatory)] $VM)
    try {
        $v = Get-VM -Id $VM.Id -ErrorAction Stop
        $ds = @(Get-Datastore -RelatedObject $v -ErrorAction Stop | ForEach-Object {
            $cap = [double]$_.CapacityGB
            [pscustomobject]@{
                Name        = $_.Name
                FreeGB      = [math]::Round([double]$_.FreeSpaceGB, 1)
                CapacityGB  = [math]::Round($cap, 1)
                FreePercent = if ($cap -gt 0) { [math]::Round(100 * [double]$_.FreeSpaceGB / $cap, 1) } else { $null }
            }
        })
        return [pscustomobject]@{ UsedGB = [math]::Round([double]$v.UsedSpaceGB, 1); Datastores = $ds }
    } catch {
        Write-Verbose "Space lookup failed: $($_.Exception.Message)"
        return $null
    }
}

function Invoke-GIGoldenConsolidation {
    <#
    .SYNOPSIS
      Consolidates the golden VM's disks when vCenter flags it (Runtime.ConsolidationNeeded).
      Returns @{ Needed; Ok; Message }. Never throws.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $VM)
    try {
        $v = Get-VM -Id $VM.Id -ErrorAction Stop
        if (-not $v.ExtensionData.Runtime.ConsolidationNeeded) {
            return [pscustomobject]@{ Needed = $false; Ok = $true; Message = 'No consolidation needed' }
        }
        if (-not $PSCmdlet.ShouldProcess($v.Name, 'Consolidate disks')) {
            return [pscustomobject]@{ Needed = $true; Ok = $false; Message = 'Consolidation needed (skipped: WhatIf)' }
        }
        $timeout = [int](Get-GIConfigValue $Config 'Snapshots.ConsolidateTimeoutMin' 60)
        $deadline = (Get-Date).AddMinutes($timeout)
        $taskRef = $v.ExtensionData.ConsolidateVMDisks_Task()
        while ($true) {
            $info = (Get-View -Id $taskRef -Property Info -ErrorAction Stop).Info
            $state = [string]$info.State
            if ($state -eq 'success') { break }
            if ($state -eq 'error') {
                $msg = if ($info.Error -and $info.Error.LocalizedMessage) { $info.Error.LocalizedMessage } else { 'unknown error' }
                return [pscustomobject]@{ Needed = $true; Ok = $false; Message = "Disk consolidation failed: $msg" }
            }
            if ((Get-Date) -gt $deadline) {
                return [pscustomobject]@{ Needed = $true; Ok = $false; Message = "Disk consolidation did not finish within $timeout minutes" }
            }
            Start-Sleep -Seconds 10
        }
        $after = Get-VM -Id $VM.Id -ErrorAction Stop
        if ($after.ExtensionData.Runtime.ConsolidationNeeded) {
            return [pscustomobject]@{ Needed = $true; Ok = $false; Message = 'Disk consolidation finished but vCenter still flags the VM as needing consolidation' }
        }
        return [pscustomobject]@{ Needed = $true; Ok = $true; Message = 'Disks consolidated' }
    } catch {
        return [pscustomobject]@{ Needed = $true; Ok = $false; Message = "Disk consolidation check failed: $($_.Exception.Message)" }
    }
}

function Get-GISnapshotChainText {
    # 'Master > Baseline 26.11.20.1249 > Baseline 26.11.24.0131' for the deepest branch
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Snapshots)
    if (-not $Snapshots.Count) { return '(no snapshots)' }
    $byId = @{}; foreach ($s in $Snapshots) { $byId[[string]$s.Id] = $s }
    $best = @()
    foreach ($s in $Snapshots) {
        $path = [System.Collections.Generic.List[string]]::new(); $cur = $s; $guard = 0
        while ($cur -and $guard -lt 1000) { $path.Insert(0, $cur.Name); $cur = if ($cur.ParentId) { $byId[[string]$cur.ParentId] }; $guard++ }
        if ($path.Count -gt $best.Count) { $best = $path.ToArray() }
    }
    return ($best -join ' > ')
}

function Get-GISnapshotKeepMap {
    <#
    .SYNOPSIS
      id/name -> reason for every snapshot retention must keep: pool usage, state roles, the given run's snapshot.
    #>
    param([Parameter(Mandatory)] $State, [AllowEmptyCollection()] [string[]] $InUseNames = @(), $Run = $null)
    $keep = @{}
    foreach ($n in $InUseNames) { if ($n) { $keep[$n] = 'In use by a pool' } }
    foreach ($r in (Get-GISnapshotRoles -State $State)) {
        if ($r.Ref.id -and -not $keep.ContainsKey([string]$r.Ref.id)) { $keep[[string]$r.Ref.id] = $r.Reason }
        if ($r.Ref.name -and -not $keep.ContainsKey([string]$r.Ref.name)) { $keep[[string]$r.Ref.name] = $r.Reason }
    }
    if ($Run -and $Run.PSObject.Properties['snapshot'] -and $Run.snapshot -and $Run.snapshot.id -and $Run.status -notin 'Failed', 'Rejected', 'TestFailed') {
        if (-not $keep.ContainsKey([string]$Run.snapshot.id)) { $keep[[string]$Run.snapshot.id] = 'Current run' }
    }
    return $keep
}

function Update-GIRollbackSeed {
    # Images that predate the state file: the rollback point is prod's parent when the pipeline made it.
    param([Parameter(Mandatory)] [hashtable] $Config, [Parameter(Mandatory)] $State, [AllowEmptyCollection()] [object[]] $Snapshots)
    if (-not $State.seedRollback -or -not $State.prod) { return $State }
    # Walk up from prod past safety and drift snapshots to the previous seal; never the root
    $byId = @{}; foreach ($x in $Snapshots) { $byId[[string]$x.Id] = $x }
    $prod = $Snapshots | Where-Object { [string]$_.Id -eq [string]$State.prod.id -or $_.Name -eq $State.prod.name } | Select-Object -First 1
    $seals = @(Get-GIManagedSnapshotPatterns -Config $Config | Where-Object { $_ -notlike 'pre-maint-*' -and $_ -notlike '*_drift*' })
    $cur = if ($prod -and $prod.ParentId) { $byId[[string]$prod.ParentId] } else { $null }
    $guard = 0
    while ($cur -and $cur.ParentId -and $guard -lt 1000) {
        if (@($seals | Where-Object { $cur.Name -like $_ }).Count) { $State.rollback = New-GISnapshotRef $cur.Id $cur.Name $null; break }
        if ($cur.Name -notlike 'pre-maint-*' -and $cur.Name -notlike '*_drift*') { break }
        $cur = $byId[[string]$cur.ParentId]; $guard++
    }
    $State.seedRollback = $false
    Save-GISnapshotState -Config $Config -State $State
    return $State
}

function Invoke-GISnapshotLifecycle {
    <#
    .SYNOPSIS
      Applies retention to the golden VM's snapshots. Report-only unless Config.Snapshots.Prune is $true and -ReportOnly
      is not set. Fails closed: if pool usage can't be read from Horizon, or a push is pending, nothing is removed.
      Removes one snapshot at a time (oldest first), consolidates disks after each, and stops on the first consolidation
      failure or pool whose snapshot no longer resolves.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        $Run,
        [switch] $ReportOnly
    )
    $cfg = $Config.Snapshots
    if (-not $cfg) { $cfg = @{} }
    $protectAncestors = if ($cfg.ContainsKey('ProtectAncestors')) { [bool]$cfg['ProtectAncestors'] } else { $true }
    $prune = [bool]$cfg['Prune'] -and -not $ReportOnly
    $warnings = [System.Collections.Generic.List[string]]::new()
    $errors   = [System.Collections.Generic.List[string]]::new()

    $vm = Get-VM -Name $Config.GoldenImage.VmName -ErrorAction Stop
    $snaps = @(Get-Snapshot -VM $vm -ErrorAction Stop | ConvertTo-GISnapshotInfo)

    $inUse = @()
    $pendingNames = @()
    $unresolvedBefore = @()
    $usageKnown = $true
    try {
        $usage = Get-GISnapshotUsage -Config $Config
        $inUse = @($usage.Current)
        $pendingNames = @($usage.Pending)
        $unresolvedBefore = @($usage.Unresolved)
    } catch {
        $usageKnown = $false
        $warnings.Add("Could not read pool snapshot usage from Horizon ($($_.Exception.Message)); pruning disabled for this run.")
    }
    $state = Update-GIRollbackSeed -Config $Config -State (Get-GISnapshotState -Config $Config) -Snapshots $snaps
    $keep = Get-GISnapshotKeepMap -State $state -InUseNames $inUse -Run $Run

    $plan = @(Get-GISnapshotPruneCandidates -Snapshots $snaps -Keep $keep -PendingNames $pendingNames `
        -ProtectAncestors $protectAncestors -ManagedPatterns (Get-GIManagedSnapshotPatterns -Config $Config))

    $depth = Get-GISnapshotChainDepth -Snapshots $snaps
    $maxDepth = if ($cfg['MaxChainDepth']) { [int]$cfg['MaxChainDepth'] } else { 10 }
    if ($depth -gt $maxDepth) {
        $warnings.Add("Snapshot chain depth $depth exceeds $maxDepth. Plan a new golden image generation (full clone of the VM without snapshots) and repoint pools to it.")
    }

    $canDelete = $prune -and $usageKnown
    if ($canDelete -and $pendingNames.Count) {
        $warnings.Add("A push is pending for $($pendingNames -join ', '); no snapshots removed this time.")
        $canDelete = $false
    }

    $removed = [System.Collections.Generic.List[string]]::new()
    $consolidation = [System.Collections.Generic.List[string]]::new()
    $toRemove = @($plan | Where-Object Action -eq 'Remove')
    $spaceBefore = $null
    $spaceAfter = $null
    if ($canDelete -and $toRemove.Count) {
        $spaceBefore = Get-GIGoldenSpace -VM $vm
        foreach ($p in $toRemove) {
            $raw = ($snaps | Where-Object Id -eq $p.Id).Raw
            if (-not $PSCmdlet.ShouldProcess("$($vm.Name)/$($p.Name)", 'Remove snapshot')) { continue }
            try {
                # No -RemoveChildren: only this snapshot goes; its changes merge into its child
                Remove-Snapshot -Snapshot $raw -Confirm:$false -ErrorAction Stop
                $removed.Add($p.Name)
            } catch {
                $errors.Add("Failed to remove snapshot '$($p.Name)': $($_.Exception.Message). Stopped removing snapshots.")
                break
            }
            $c = Invoke-GIGoldenConsolidation -Config $Config -VM $vm
            if ($c.Needed) { $consolidation.Add("$($p.Name): $($c.Message)") }
            if (-not $c.Ok) { $errors.Add("$($c.Message) after removing '$($p.Name)'. Stopped removing snapshots; consolidate the VM in vCenter."); break }
            try {
                $now = Get-GISnapshotUsage -Config $Config
                $broken = @($now.Unresolved | Where-Object { $_ -notin $unresolvedBefore })
                if ($broken.Count) {
                    $errors.Add("After removing '$($p.Name)', Horizon can no longer resolve the image snapshot for: $($broken -join ', '). Stopped removing snapshots.")
                    break
                }
            } catch {
                $errors.Add("Could not re-check Horizon after removing '$($p.Name)' ($($_.Exception.Message)). Stopped removing snapshots.")
                break
            }
        }
        $spaceAfter = Get-GIGoldenSpace -VM $vm
    }

    # Remaining chain: removed snapshots merge into their child, so re-parent past them
    $removedIds = @($plan | Where-Object { $_.Name -in $removed } | ForEach-Object Id)
    $byId = @{}; foreach ($s in $snaps) { $byId[[string]$s.Id] = $s }
    $remaining = @($snaps | Where-Object { [string]$_.Id -notin $removedIds } | ForEach-Object {
        $parent = $_.ParentId; $guard = 0
        while ($parent -and [string]$parent -in $removedIds -and $guard -lt 1000) { $parent = $byId[[string]$parent].ParentId; $guard++ }
        [pscustomobject]@{ Id = $_.Id; Name = $_.Name; Created = $_.Created; ParentId = $parent }
    })
    [pscustomobject]@{
        Mode          = if ($canDelete) { 'Prune' } else { 'ReportOnly' }
        ChainDepth    = $depth
        Plan          = $plan
        Removed       = @($removed)
        Consolidation = @($consolidation)
        SpaceBefore   = $spaceBefore
        SpaceAfter    = $spaceAfter
        Chain         = Get-GISnapshotChainText -Snapshots $remaining
        Warnings      = @($warnings)
        Errors        = @($errors)
    }
}

function ConvertTo-GIRetentionRecord {
    # Flattens a lifecycle result into what the run JSON and report store
    param([Parameter(Mandatory)] $Result)
    $freed = $null
    if ($Result.SpaceBefore -and $Result.SpaceAfter) { $freed = [math]::Round($Result.SpaceBefore.UsedGB - $Result.SpaceAfter.UsedGB, 1) }
    $ds = if ($Result.SpaceAfter) { $Result.SpaceAfter.Datastores } elseif ($Result.SpaceBefore) { $Result.SpaceBefore.Datastores }
    [pscustomobject]@{
        at            = (Get-Date).ToString('o')
        mode          = $Result.Mode
        chain         = $Result.Chain
        removed       = @($Result.Removed)
        candidates    = @($Result.Plan | Where-Object Action -eq 'Remove' | ForEach-Object Name)
        consolidation = @($Result.Consolidation)
        usedGbBefore  = if ($Result.SpaceBefore) { $Result.SpaceBefore.UsedGB }
        usedGbAfter   = if ($Result.SpaceAfter) { $Result.SpaceAfter.UsedGB }
        freedGb       = $freed
        datastores    = @($ds | ForEach-Object { "$($_.Name): $($_.FreeGB) GB free of $($_.CapacityGB) GB ($($_.FreePercent)%)" })
        warnings      = @($Result.Warnings)
        errors        = @($Result.Errors)
    }
}
