BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'VDI-GIPipeline.psd1') -Force
    function New-Snap($Id, $Name, $DaysAgo, $ParentId) {
        [pscustomobject]@{ Id = $Id; Name = $Name; Created = (Get-Date).AddDays(-$DaysAgo); ParentId = $ParentId }
    }
}

Describe 'Get-GISnapshotPruneCandidates' {
    BeforeEach {
        # Base (root) > N-2 > N-1 > N, a drift snapshot and a manual one off N-2, an old pre-maint
        $chain = @(
            (New-Snap 'r'  'Baseline'                   90 $null)
            (New-Snap 'a'  'W11_2026-09_sealed'         60 'r')
            (New-Snap 'p'  'pre-maint-20261001-010000'  50 'a')
            (New-Snap 'b'  'W11_2026-10_sealed'         30 'p')
            (New-Snap 'c'  'W11_2026-11_sealed'         1  'b')
            (New-Snap 'd'  'W11_2026-09-20_drift'       55 'a')
            (New-Snap 'm'  'Before driver test'         54 'a')
        )
    }

    It 'never removes the root, even with a managed name' {
        $s = @((New-Snap 'r' 'W11_2026-01_sealed' 90 $null), (New-Snap 'x' 'W11_2026-02_sealed' 1 'r'))
        $r = Get-GISnapshotPruneCandidates -Snapshots $s
        ($r | Where-Object Id -eq 'r').Action | Should -Be 'Keep'
        ($r | Where-Object Id -eq 'r').Reason | Should -Be 'Root snapshot (base)'
    }

    It 'never removes a snapshot the pipeline did not create' {
        $r = Get-GISnapshotPruneCandidates -Snapshots $chain
        ($r | Where-Object Id -eq 'm').Action | Should -Be 'Keep'
        ($r | Where-Object Id -eq 'm').Reason | Should -Be 'Not created by pipeline'
    }

    It 'keeps what -Keep names, by id or by name, with its reason' {
        $r = Get-GISnapshotPruneCandidates -Snapshots $chain -Keep @{ 'c' = 'Production snapshot'; 'W11_2026-10_sealed' = 'Rollback point (N-1)' }
        ($r | Where-Object Id -eq 'c').Reason | Should -Be 'Production snapshot'
        ($r | Where-Object Id -eq 'b').Reason | Should -Be 'Rollback point (N-1)'
        @($r | Where-Object Action -eq 'Remove' | ForEach-Object Id) | Sort-Object | Should -Be @('a', 'd', 'p')
    }

    It 'explains each removal' {
        $r = Get-GISnapshotPruneCandidates -Snapshots $chain -Keep @{ 'c' = 'x'; 'b' = 'y' }
        ($r | Where-Object Id -eq 'p').Reason | Should -Match 'earlier pipeline version'
        ($r | Where-Object Id -eq 'd').Reason | Should -Match 'Drift'
        ($r | Where-Object Id -eq 'a').Reason | Should -Match 'not the rollback point'
    }

    It 'keeps a pending push and, with ProtectAncestors, every parent of it' {
        $r = Get-GISnapshotPruneCandidates -Snapshots $chain -PendingNames @('W11_2026-11_sealed')
        @($r | Where-Object Action -eq 'Remove' | ForEach-Object Id) | Should -Be @('d')
        ($r | Where-Object Id -eq 'a').Reason | Should -Be 'Parent of a pending push'
        $r2 = Get-GISnapshotPruneCandidates -Snapshots $chain -PendingNames @('W11_2026-11_sealed') -ProtectAncestors $false
        @($r2 | Where-Object Action -eq 'Remove' | ForEach-Object Id) | Sort-Object | Should -Be @('a', 'b', 'd', 'p')
    }

    It 'handles legacy Baseline names when the caller passes their pattern' {
        $s = @((New-Snap 'r' 'Master' 90 $null), (New-Snap 'o' 'Baseline 26.11.11.1340' 9 'r'), (New-Snap 'n' 'Baseline 26.11.24.0131' 1 'o'))
        $r = Get-GISnapshotPruneCandidates -Snapshots $s -Keep @{ n = 'Production snapshot' } -ManagedPatterns @('Baseline *')
        @($r | Where-Object Action -eq 'Remove' | ForEach-Object Name) | Should -Be @('Baseline 26.11.11.1340')
    }

    It 'handles an empty snapshot list' {
        @(Get-GISnapshotPruneCandidates -Snapshots @()) | Should -BeNullOrEmpty
    }

    It 'survives a parent cycle without hanging' {
        $s = @((New-Snap 'x' 'W11_2026-01_sealed' 2 'y'), (New-Snap 'y' 'W11_2026-02_sealed' 1 'x'))
        $r = Get-GISnapshotPruneCandidates -Snapshots $s -PendingNames @('W11_2026-02_sealed')
        @($r).Count | Should -Be 2
    }
}

Describe 'New-GISealedSnapshotName' {
    It 'names a seal image_yyyy-MM_sealed' {
        New-GISealedSnapshotName -Image 'W11-JWTest' -At ([datetime]'2026-11-30 08:47') | Should -Be 'W11-JWTest_2026-11_sealed'
    }
    It 'adds -2, -3 for another seal in the same month' {
        New-GISealedSnapshotName -Image 'W11' -At ([datetime]'2026-11-30') -Existing @('W11_2026-11_sealed') | Should -Be 'W11_2026-11_sealed-2'
        New-GISealedSnapshotName -Image 'W11' -At ([datetime]'2026-11-30') -Existing @('W11_2026-11_sealed', 'W11_2026-11_sealed-2') | Should -Be 'W11_2026-11_sealed-3'
    }
    It 'names a fix forward N.1 under its parent, then N.2' {
        New-GISealedSnapshotName -Image 'W11' -FixForwardOf 'W11_2026-11_sealed' | Should -Be 'W11_2026-11_sealed.1'
        New-GISealedSnapshotName -Image 'W11' -FixForwardOf 'W11_2026-11_sealed.1' -Existing @('W11_2026-11_sealed.1') | Should -Be 'W11_2026-11_sealed.2'
    }
    It 'names a drift snapshot by day' {
        New-GISealedSnapshotName -Image 'W11' -Kind Drift -At ([datetime]'2026-11-30') | Should -Be 'W11_2026-11-30_drift'
    }
    It 'replaces characters vCenter names should not carry' {
        New-GISealedSnapshotName -Image 'W11 GI/01' -At ([datetime]'2026-11-01') | Should -Be 'W11-GI-01_2026-11_sealed'
    }
}

Describe 'Format-GISnapshotDescription' {
    It 'puts run id and KBs before the manifest and stays within 4000 characters' {
        $d = Format-GISnapshotDescription -RunId '20261130-084725' -Kbs @('KB5050001', 'KB5050002', 'KB5050001') -Manifest @{ Horizon = '2512.0.0' }
        $d | Should -BeLike 'Run 20261130-084725. KBs: KB5050001, KB5050002. Manifest: *Horizon*'
        $big = @{}; 1..400 | ForEach-Object { $big["k$_"] = 'x' * 20 }
        (Format-GISnapshotDescription -RunId 'r' -Kbs @('KB1') -Manifest $big).Length | Should -BeLessOrEqual 4000
    }
    It 'says none when no update was installed' {
        Format-GISnapshotDescription -RunId 'r' | Should -BeLike '*KBs: none.*'
    }
}

Describe 'Get-GISnapshotChainDepth' {
    It 'measures the deepest chain' {
        $s = @((New-Snap 'a' 'GI-a' 3 $null), (New-Snap 'b' 'GI-b' 2 'a'), (New-Snap 'c' 'GI-c' 1 'b'), (New-Snap 'd' 'GI-d' 1 'a'))
        Get-GISnapshotChainDepth -Snapshots $s | Should -Be 3
    }
}

Describe 'Invoke-GISnapshotLifecycle (lane 5 rules on the diagram chains)' {
    BeforeEach {
        InModuleScope VDI-GIPipeline {
            function script:Get-VM { param($Name, $Id) }
            function script:Get-Snapshot { param($VM) }
            function script:Remove-Snapshot { param($Snapshot, [switch]$Confirm) }
            function script:Get-View { param($Id, $Property) }
            function script:Get-Datastore { param($RelatedObject) }
        }
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:cfg = @{
            Root = $root
            Paths = @{ State = (Join-Path $root 'state'); Reports = (Join-Path $root 'reports'); Logs = (Join-Path $root 'logs') }
            GoldenImage = @{ VmName = 'W11' }
            Snapshots = @{ NamePrefix = 'Baseline'; MaxChainDepth = 10; Prune = $true; ProtectAncestors = $true }
        }
        New-Item -ItemType Directory -Path $cfg.Paths.State -Force | Out-Null
        $global:GISnapCtx = @{ Removed = [System.Collections.Generic.List[string]]::new(); Consolidations = 0; NeedConsolidation = $false; ConsolidateState = 'success'; UsedGB = 300
            Snaps = @(
                [pscustomobject]@{ Id = 'r';  Name = 'Baseline';            Created = (Get-Date).AddDays(-90); ParentSnapshotId = $null }
                [pscustomobject]@{ Id = 'n2'; Name = 'W11_2026-09_sealed';  Created = (Get-Date).AddDays(-60); ParentSnapshotId = 'r' }
                [pscustomobject]@{ Id = 'n1'; Name = 'W11_2026-10_sealed';  Created = (Get-Date).AddDays(-30); ParentSnapshotId = 'n2' }
                [pscustomobject]@{ Id = 'n';  Name = 'W11_2026-11_sealed';  Created = (Get-Date).AddDays(-1);  ParentSnapshotId = 'n1' }
            )
            Usage = @{ Current = @(); Pending = @(); Unresolved = @() } }
        Mock -ModuleName VDI-GIPipeline Get-VM {
            $ed = [pscustomobject]@{ Runtime = [pscustomobject]@{ ConsolidationNeeded = $global:GISnapCtx.NeedConsolidation } }
            $ed | Add-Member -MemberType ScriptMethod -Name ConsolidateVMDisks_Task -Value {
                $global:GISnapCtx.Consolidations++
                if ($global:GISnapCtx.ConsolidateState -eq 'success') { $global:GISnapCtx.NeedConsolidation = $false }
                'task-1'
            }
            [pscustomobject]@{ Name = 'W11'; Id = 'vm-1'; UsedSpaceGB = $global:GISnapCtx.UsedGB; ExtensionData = $ed }
        }
        Mock -ModuleName VDI-GIPipeline Get-View { [pscustomobject]@{ Info = [pscustomobject]@{ State = $global:GISnapCtx.ConsolidateState; Error = [pscustomobject]@{ LocalizedMessage = 'disk locked' } } } }
        Mock -ModuleName VDI-GIPipeline Get-Datastore { [pscustomobject]@{ Name = 'ds1'; FreeSpaceGB = 400; CapacityGB = 1000 } }
        Mock -ModuleName VDI-GIPipeline Start-Sleep { }
        Mock -ModuleName VDI-GIPipeline Get-Snapshot { $global:GISnapCtx.Snaps }
        Mock -ModuleName VDI-GIPipeline Remove-Snapshot {
            $global:GISnapCtx.Removed.Add($Snapshot.Name)
            $global:GISnapCtx.UsedGB -= 50
            $global:GISnapCtx.NeedConsolidation = $true
        }
        Mock -ModuleName VDI-GIPipeline Get-GISnapshotUsage { $global:GISnapCtx.Usage }
        function script:Set-State($Prod, $Rollback, $Testing, $RolledBack = @()) {
            $ref = { param($n) if ($n) { [pscustomobject]@{ id = ($global:GISnapCtx.Snaps | Where-Object Name -eq $n).Id; name = $n; runId = $null } } }
            $st = Get-GISnapshotState -Config $cfg
            $st.prod = & $ref $Prod; $st.rollback = & $ref $Rollback; $st.testing = & $ref $Testing
            $st.rolledBack = @($RolledBack | ForEach-Object { [pscustomobject]@{ id = ($global:GISnapCtx.Snaps | Where-Object Name -eq $_).Id; name = $_; runId = 'x'; at = (Get-Date).ToString('o') } })
            Save-GISnapshotState -Config $cfg -State $st
        }
    }
    AfterEach { Remove-Variable GISnapCtx -Scope Global -ErrorAction SilentlyContinue }

    It 'during testing: three sealed snapshots, nothing removed' {
        Set-State -Prod 'W11_2026-10_sealed' -Rollback 'W11_2026-09_sealed' -Testing 'W11_2026-11_sealed'
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-10_sealed', 'W11_2026-11_sealed'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        @($r.Removed) | Should -BeNullOrEmpty
        ($r.Plan | Where-Object Id -eq 'n2').Reason | Should -Be 'Rollback point (N-1)'
    }

    It 'after promote: N-2 is deleted and merged, leaving Base > N-1 > N' {
        Set-State -Prod 'W11_2026-11_sealed' -Rollback 'W11_2026-10_sealed' -Testing $null
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-11_sealed'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Mode | Should -Be 'Prune'
        $r.Removed | Should -Be @('W11_2026-09_sealed')
        $global:GISnapCtx.Consolidations | Should -Be 1
        $r.Chain | Should -Be 'Baseline > W11_2026-10_sealed > W11_2026-11_sealed'
        (ConvertTo-GIRetentionRecord -Result $r).freedGb | Should -Be 50
        $r.Errors.Count | Should -Be 0
    }

    It 'after a production rollback: N stays, tagged rolled back' {
        Set-State -Prod 'W11_2026-10_sealed' -Rollback $null -Testing $null -RolledBack @('W11_2026-11_sealed')
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-10_sealed'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Removed | Should -Be @('W11_2026-09_sealed')
        ($r.Plan | Where-Object Id -eq 'n').Reason | Should -Match 'Rolled back'
    }

    It 'seeds the rollback point from the chain on an image that predates the state file' {
        $global:GISnapCtx.Snaps = @(
            [pscustomobject]@{ Id = 'm';  Name = 'Master';                 Created = (Get-Date).AddDays(-90); ParentSnapshotId = $null }
            [pscustomobject]@{ Id = 'b1'; Name = 'Baseline 26.11.11.1340'; Created = (Get-Date).AddDays(-13); ParentSnapshotId = 'm' }
            [pscustomobject]@{ Id = 'b2'; Name = 'Baseline 26.11.20.1249'; Created = (Get-Date).AddDays(-4);  ParentSnapshotId = 'b1' }
            [pscustomobject]@{ Id = 'p3'; Name = 'pre-maint-20261124-010000'; Created = (Get-Date).AddDays(-1); ParentSnapshotId = 'b2' }
            [pscustomobject]@{ Id = 'b3'; Name = 'Baseline 26.11.24.0131'; Created = (Get-Date);              ParentSnapshotId = 'p3' }
        )
        @{ snapshotId = 'b3'; snapshotName = 'Baseline 26.11.24.0131'; runId = '20261124-010000' } | ConvertTo-Json | Set-Content (Join-Path $cfg.Paths.State 'lastKnownGood.json')
        $global:GISnapCtx.Usage = @{ Current = @('Baseline 26.11.24.0131'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        (Get-GISnapshotState -Config $cfg).rollback.name | Should -Be 'Baseline 26.11.20.1249' -Because 'the walk skips the pre-maint between them'
        $r.Removed | Should -Be @('Baseline 26.11.11.1340', 'pre-maint-20261124-010000')
        $r.Chain | Should -Be 'Master > Baseline 26.11.20.1249 > Baseline 26.11.24.0131'
    }

    It 'seeds the rollback point as the sealed parent of prod' {
        @{ snapshotId = 'n'; snapshotName = 'W11_2026-11_sealed'; runId = 'x' } | ConvertTo-Json | Set-Content (Join-Path $cfg.Paths.State 'lastKnownGood.json')
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-11_sealed'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        (Get-GISnapshotState -Config $cfg).rollback.name | Should -Be 'W11_2026-10_sealed'
        $r.Removed | Should -Be @('W11_2026-09_sealed')
    }

    It 'fails closed when Horizon usage cannot be read' {
        Set-State -Prod 'W11_2026-11_sealed' -Rollback 'W11_2026-10_sealed' -Testing $null
        Mock -ModuleName VDI-GIPipeline Get-GISnapshotUsage { throw 'Horizon down' }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Mode | Should -Be 'ReportOnly'
        $r.Warnings -join ' ' | Should -Match 'pruning disabled'
        Should -Invoke -ModuleName VDI-GIPipeline Remove-Snapshot -Times 0 -Exactly
    }

    It 'is report-only when Prune is off, and with -ReportOnly' {
        Set-State -Prod 'W11_2026-11_sealed' -Rollback 'W11_2026-10_sealed' -Testing $null
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-11_sealed'); Pending = @(); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg -ReportOnly
        $r.Mode | Should -Be 'ReportOnly'
        @($r.Plan | Where-Object Action -eq 'Remove').Count | Should -Be 1
        $cfg.Snapshots.Prune = $false
        (Invoke-GISnapshotLifecycle -Config $cfg).Mode | Should -Be 'ReportOnly'
        Should -Invoke -ModuleName VDI-GIPipeline Remove-Snapshot -Times 0 -Exactly
    }

    It 'removes nothing while a push is pending' {
        Set-State -Prod 'W11_2026-10_sealed' -Rollback 'W11_2026-09_sealed' -Testing $null
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-10_sealed'); Pending = @('W11_2026-11_sealed'); Unresolved = @() }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Mode | Should -Be 'ReportOnly'
        $r.Warnings -join ' ' | Should -Match 'push is pending'
    }

    It 'stops after a failed consolidation' {
        Set-State -Prod 'W11_2026-11_sealed' -Rollback $null -Testing $null
        $global:GISnapCtx.Usage = @{ Current = @('W11_2026-11_sealed'); Pending = @(); Unresolved = @() }
        $global:GISnapCtx.ConsolidateState = 'error'
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Removed | Should -Be @('W11_2026-09_sealed')
        $r.Errors -join ' ' | Should -Match 'disk locked'
        Should -Invoke -ModuleName VDI-GIPipeline Remove-Snapshot -Times 1 -Exactly
    }

    It 'stops when a pool snapshot no longer resolves in Horizon after a removal' {
        Set-State -Prod 'W11_2026-11_sealed' -Rollback $null -Testing $null
        $global:GISnapCtx.UsageCalls = 0
        Mock -ModuleName VDI-GIPipeline Get-GISnapshotUsage {
            $global:GISnapCtx.UsageCalls++
            if ($global:GISnapCtx.UsageCalls -eq 1) { @{ Current = @('W11_2026-11_sealed'); Pending = @(); Unresolved = @() } }
            else { @{ Current = @(); Pending = @(); Unresolved = @('PRD-W11') } }
        }
        $r = Invoke-GISnapshotLifecycle -Config $cfg
        $r.Removed | Should -Be @('W11_2026-09_sealed')
        $r.Errors -join ' ' | Should -Match 'PRD-W11'
    }

    It 'warns when the chain is deeper than MaxChainDepth' {
        $cfg.Snapshots.MaxChainDepth = 3
        (Invoke-GISnapshotLifecycle -Config $cfg -ReportOnly).Warnings -join ' ' | Should -Match 'chain depth 4 exceeds 3'
    }
}

Describe 'Invoke-GIGoldenConsolidation' {
    BeforeEach {
        InModuleScope VDI-GIPipeline {
            function script:Get-VM { param($Name, $Id) }
            function script:Get-View { param($Id, $Property) }
        }
        $global:GICons = @{ Need = $false; Calls = 0 }
        Mock -ModuleName VDI-GIPipeline Get-VM {
            $ed = [pscustomobject]@{ Runtime = [pscustomobject]@{ ConsolidationNeeded = $global:GICons.Need } }
            $ed | Add-Member -MemberType ScriptMethod -Name ConsolidateVMDisks_Task -Value { $global:GICons.Calls++; $global:GICons.Need = $false; 'task-1' }
            [pscustomobject]@{ Name = 'GI-VM'; Id = 'vm-1'; ExtensionData = $ed }
        }
        Mock -ModuleName VDI-GIPipeline Get-View { [pscustomobject]@{ Info = [pscustomobject]@{ State = 'success' } } }
        Mock -ModuleName VDI-GIPipeline Start-Sleep { }
    }
    AfterEach { Remove-Variable GICons -Scope Global -ErrorAction SilentlyContinue }

    It 'does nothing when vCenter does not flag the VM' {
        $r = Invoke-GIGoldenConsolidation -Config @{} -VM ([pscustomobject]@{ Id = 'vm-1' })
        $r.Needed | Should -BeFalse
        $global:GICons.Calls | Should -Be 0
    }

    It 'consolidates when ConsolidationNeeded is set' {
        $global:GICons.Need = $true
        $r = Invoke-GIGoldenConsolidation -Config @{} -VM ([pscustomobject]@{ Id = 'vm-1' })
        $r.Needed | Should -BeTrue
        $r.Ok | Should -BeTrue
        $global:GICons.Calls | Should -Be 1
    }
}

Describe 'ConvertTo-GISnapshotInfo' {
    It 'gives an IsCurrent flag, false when the source has none' {
        $i = [pscustomobject]@{ Id = 's1'; Name = 'GI-1'; Created = (Get-Date); ParentSnapshotId = $null } | ConvertTo-GISnapshotInfo
        $i.IsCurrent | Should -BeFalse
        ([pscustomobject]@{ Id = 's2'; Name = 'GI-2'; Created = (Get-Date); ParentSnapshotId = 's1'; IsCurrent = $true } | ConvertTo-GISnapshotInfo).IsCurrent | Should -BeTrue
    }
}
