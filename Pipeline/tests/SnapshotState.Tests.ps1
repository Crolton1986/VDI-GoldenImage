BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'VDI-GIPipeline.psd1') -Force

    # Mock bodies run bound to the module, so test data is shared through one global hashtable
    $global:GISSCtx = @{}
    function New-TestPool {
        param($Id, $Name, $Snap = 'hz-old', $PendingSnap = $null, $PendingState = $null)
        [pscustomobject]@{
            id = $Id; name = $Name
            provisioning_settings = [pscustomobject]@{ parent_vm_id = 'vm-1'; base_snapshot_id = $Snap }
            provisioning_status_data = [pscustomobject]@{
                instant_clone_pending_image_snapshot_id = $PendingSnap
                instant_clone_pending_image_state       = $PendingState
            }
        }
    }
    function New-TestConfig {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $c = @{
            Root        = $root
            Paths       = @{ State = (Join-Path $root 'state'); Reports = (Join-Path $root 'reports'); Logs = (Join-Path $root 'logs') }
            GoldenImage = @{ VmName = 'W11' }
            Pools       = @{ Test = @{ Name = 'TST' }; Production = @(@{ Name = 'PRD-A' }, @{ Name = 'PRD-B' }); PushTimeoutMin = 5 }
            Snapshots   = @{ Prune = $true; CleanupWindow = @{ Start = '01:00'; End = '05:00' } }
        }
        New-Item -ItemType Directory -Path $c.Paths.State -Force | Out-Null
        $c
    }
    function Set-Roles($Config, $Prod, $Rollback, $Testing) {
        $st = Get-GISnapshotState -Config $Config
        $st.prod = $Prod; $st.rollback = $Rollback; $st.testing = $Testing
        Save-GISnapshotState -Config $Config -State $st
    }
    function Ref($Id, $Name, $RunId = $null) { [pscustomobject]@{ id = $Id; name = $Name; runId = $RunId } }
}

AfterAll { Remove-Variable -Name GISSCtx -Scope Global -ErrorAction SilentlyContinue }

Describe 'Snapshot state file' {
    BeforeEach { $cfg = New-TestConfig }

    It 'starts empty' {
        $s = Get-GISnapshotState -Config $cfg
        $s.prod | Should -BeNullOrEmpty
        $s.cleanupDue | Should -BeFalse
        @($s.rolledBack).Count | Should -Be 0
    }

    It 'seeds prod from lastKnownGood.json on an image that predates it, and marks the rollback for seeding' {
        @{ snapshotId = 's9'; snapshotName = 'Baseline 26.11.24.0131'; runId = '20261124-010000'; promotedAt = '2026-11-25T03:00:00Z' } | ConvertTo-Json | Set-Content (Join-Path $cfg.Paths.State 'lastKnownGood.json')
        $s = Get-GISnapshotState -Config $cfg
        $s.prod.name | Should -Be 'Baseline 26.11.24.0131'
        $s.seedRollback | Should -BeTrue
        ([datetime](Get-GILastKnownGood -Config $cfg).promotedAt).ToUniversalTime() | Should -Be ([datetime]::new(2026, 11, 25, 3, 0, 0, [DateTimeKind]::Utc))
    }

    It 'tolerates an old lastKnownGood.json without a snapshot id' {
        @{ snapshotName = 'GI-1' } | ConvertTo-Json | Set-Content (Join-Path $cfg.Paths.State 'lastKnownGood.json')
        (Get-GISnapshotState -Config $cfg).prod.name | Should -Be 'GI-1'
    }

    It 'promotion: old prod becomes the rollback point, testing clears, cleanup is due' {
        Set-Roles $cfg (Ref 'n1' 'W11_2026-10_sealed') (Ref 'n2' 'W11_2026-09_sealed') (Ref 'n' 'W11_2026-11_sealed' 'r')
        $run = [pscustomobject]@{ runId = 'r'; snapshot = [pscustomobject]@{ id = 'n'; name = 'W11_2026-11_sealed' } }
        $s = Set-GIPromotedSnapshot -Config $cfg -Run $run
        $s.prod.name | Should -Be 'W11_2026-11_sealed'
        $s.rollback.name | Should -Be 'W11_2026-10_sealed'
        $s.testing | Should -BeNullOrEmpty
        $s.cleanupDue | Should -BeTrue
    }

    It 'promoting the same snapshot twice does not make it its own rollback point' {
        Set-Roles $cfg (Ref 'n' 'W11_2026-11_sealed') (Ref 'n1' 'W11_2026-10_sealed') $null
        $s = Set-GIPromotedSnapshot -Config $cfg -Run ([pscustomobject]@{ runId = 'r'; snapshot = [pscustomobject]@{ id = 'n'; name = 'W11_2026-11_sealed' } })
        $s.rollback.name | Should -Be 'W11_2026-10_sealed'
    }

    It 'a fix-forward seal replaces its parent in testing, and the parent becomes a cleanup candidate' {
        Set-Roles $cfg (Ref 'n1' 'W11_2026-10_sealed') $null (Ref 'n' 'W11_2026-11_sealed' 'r1')
        Set-GITestingSnapshot -Config $cfg -Run ([pscustomobject]@{ runId = 'r2'; snapshot = [pscustomobject]@{ id = 'n.1'; name = 'W11_2026-11_sealed.1' } })
        $s = Get-GISnapshotState -Config $cfg
        $s.testing.name | Should -Be 'W11_2026-11_sealed.1'
        @($s.abandoned).name | Should -Be @('W11_2026-11_sealed')
        $s.cleanupDue | Should -BeTrue
    }

    It 'abandons only the testing snapshot of the given run' {
        Set-Roles $cfg $null $null (Ref 'n' 'W11_2026-11_sealed' 'r1')
        (Set-GIAbandonedSnapshot -Config $cfg -RunId 'other').testing.name | Should -Be 'W11_2026-11_sealed'
        (Set-GIAbandonedSnapshot -Config $cfg -RunId 'r1').testing | Should -BeNullOrEmpty
    }

    It 'lists the roles retention must keep' {
        Set-Roles $cfg (Ref 'n' 'N') (Ref 'n1' 'N-1') $null
        $st = Get-GISnapshotState -Config $cfg
        $st.rolledBack = @([pscustomobject]@{ id = 'x'; name = 'X'; runId = 'r'; at = '2026-11-30T10:00:00Z' })
        $keep = Get-GISnapshotKeepMap -State $st -InUseNames @('TST-snap')
        $keep['N'] | Should -Be 'Production snapshot'
        $keep['n1'] | Should -Be 'Rollback point (N-1)'
        $keep['X'] | Should -Match 'Rolled back from production on 2026-11-30'
        $keep['TST-snap'] | Should -Be 'In use by a pool'
    }
}

Describe 'New-GIGoldenSnapshot' {
    BeforeEach {
        $cfg = New-TestConfig
        InModuleScope VDI-GIPipeline {
            function script:Get-VM { param($Name, $Id, $ErrorAction) }
            function script:Get-Snapshot { param($VM, $ErrorAction) }
            function script:New-Snapshot { param($VM, $Name, $Description, [switch] $Memory, [switch] $Quiesce, [switch] $Confirm, $ErrorAction) }
        }
        $global:GISSCtx.Existing = @()
        Mock -ModuleName VDI-GIPipeline Get-VM { [pscustomobject]@{ Name = 'W11'; Id = 'vm-1'; PowerState = 'PoweredOff' } }
        Mock -ModuleName VDI-GIPipeline Get-Snapshot { $global:GISSCtx.Existing | ForEach-Object { [pscustomobject]@{ Name = $_ } } }
        Mock -ModuleName VDI-GIPipeline New-Snapshot { [pscustomobject]@{ Id = 'snap-new'; Name = $Name; Created = (Get-Date) } }
    }

    It 'names the snapshot Baseline yy.MM.dd.HHmm and puts run id and KBs in the description' {
        $run = New-GIRun -Config $cfg -RunId '20261130-084725'
        $s = New-GIGoldenSnapshot -Config $cfg -Run $run -Manifest @{ Horizon = '2512.0.0' } -Kbs @('KB5050001')
        $s.name | Should -Match '^Baseline \d{2}\.\d{2}\.\d{2}\.\d{4}$'
        @($s.kbs) | Should -Be @('KB5050001')
        Should -Invoke -ModuleName VDI-GIPipeline New-Snapshot -Times 1 -Exactly -ParameterFilter { $Description -like 'Run 20261130-084725. KBs: KB5050001. Manifest: *' -and -not $Memory }
    }

    It 'notes a fix forward in the description' {
        $run = New-GIRun -Config $cfg -RunId '20261201-090000'
        Set-GIRunOptions -Config $cfg -Run $run -FixForwardFrom '20261130-084725'
        Set-GIRunField -Run $run -Name 'startSnapshot' -Value ([pscustomobject]@{ id = 'n'; name = 'W11_2026-11_sealed' })
        $global:GISSCtx.Existing = @('W11_2026-11_sealed')
        $s = New-GIGoldenSnapshot -Config $cfg -Run $run
        $s.name | Should -Match '^Baseline '
        Should -Invoke -ModuleName VDI-GIPipeline New-Snapshot -Times 1 -Exactly -ParameterFilter { $Description -like '*Fix forward of W11_2026-11_sealed*' }
    }

    It 'refuses a VM that is still running' {
        Mock -ModuleName VDI-GIPipeline Get-VM { [pscustomobject]@{ Name = 'W11'; Id = 'vm-1'; PowerState = 'PoweredOn' } }
        { New-GIGoldenSnapshot -Config $cfg -Run (New-GIRun -Config $cfg) } | Should -Throw '*powered off*'
    }
}

Describe 'Lane 3: test pool fails' {
    BeforeEach {
        $cfg = New-TestConfig
        $global:GISSCtx.Calls = [System.Collections.Generic.List[string]]::new()
        $global:GISSCtx.Pools = @((New-TestPool -Id 'p-t' -Name 'TST' -Snap 'hz-new'))
        Mock -ModuleName VDI-GIPipeline Write-GILog { }
        Mock -ModuleName VDI-GIPipeline Start-Sleep { }
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonPool { $global:GISSCtx.Pools | Where-Object name -eq $Name | Select-Object -First 1 }
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonBaseImage { [pscustomobject]@{ BaseVm = [pscustomobject]@{ id = 'vm-1' }; Snapshot = [pscustomobject]@{ id = "hz-$SnapshotName" } } }
        Mock -ModuleName VDI-GIPipeline Invoke-GIHorizonPushImage {
            $global:GISSCtx.Calls.Add("push:${PoolId}:${SnapshotId}:$LogoffPolicy")
            foreach ($p in $global:GISSCtx.Pools | Where-Object id -eq $PoolId) { $p.provisioning_settings.base_snapshot_id = $SnapshotId }
        }
        Mock -ModuleName VDI-GIPipeline Stop-GIHorizonPushImage { $global:GISSCtx.Calls.Add("stop:$PoolId") }
        $run = New-GIRun -Config $cfg -RunId '20261130-084725'
        $run.snapshot = [pscustomobject]@{ id = 'n'; name = 'W11_2026-11_sealed'; manifest = [pscustomobject]@{} }
        Save-GIRun -Config $cfg -Run $run
    }

    It 'pushes the test pool back to production, keeps N, and parks the run as TestFailed' {
        Set-Roles $cfg (Ref 'n1' 'W11_2026-10_sealed') $null (Ref 'n' 'W11_2026-11_sealed' $run.runId)
        Mock -ModuleName VDI-GIPipeline Test-GIPoolHealth { [pscustomobject]@{ category = 'Guest'; name = 'Service:wsnm'; target = 'TST-1'; passed = $false; detail = 'Stopped' } }
        { Invoke-GIStage -Config $cfg -Run $run -Stage Validate -Action { Invoke-GIStageValidate -Config $cfg -Run $run } } | Should -Throw '*1 of 1 checks failed*'
        @($global:GISSCtx.Calls) | Should -Be @('push:p-t:hz-W11_2026-10_sealed:FORCE_LOGOFF')
        $saved = Get-GIRun -Config $cfg -RunId $run.runId
        $saved.status | Should -Be 'TestFailed'
        $saved.testFailed.testPool | Should -Be "Test pool 'TST' pushed back to W11_2026-10_sealed"
        $saved.testFailed.pushedBack | Should -BeTrue
        Get-GITestRetryStage -Run $saved | Should -Be 'TestPush'
        (Get-GISnapshotState -Config $cfg).testing.name | Should -Be 'W11_2026-11_sealed'
    }

    It 'leaves the test pool alone when no production snapshot is recorded yet' {
        Invoke-GITestPoolRevert -Config $cfg -Run $run | Should -Match 'no production snapshot'
        @($global:GISSCtx.Calls) | Should -BeNullOrEmpty
    }

    It 'fix forward: the new run starts on N and the failed run records the follow-up' {
        $run.status = 'TestFailed'; Save-GIRun -Config $cfg -Run $run
        $new = New-GIRun -Config $cfg -RunId '20261201-090000'
        Initialize-GIFollowUpRun -Config $cfg -Run $new -FromRunId $run.runId -Action FixForward
        Get-GIRunOption -Run $new -Name 'startSnapshot' | Should -Be 'W11_2026-11_sealed'
        Get-GIRunOption -Run $new -Name 'fixForwardFrom' | Should -Be $run.runId
        $src = Get-GIRun -Config $cfg -RunId $run.runId
        $src.testFailed.resolution.action | Should -Be 'FixForward'
        $src.testFailed.resolution.runId | Should -Be '20261201-090000'
        { Initialize-GIFollowUpRun -Config $cfg -Run $new -FromRunId $run.runId -Action Redo } | Should -Throw '*already followed up*'
    }

    It 'redo: N is abandoned and the new run starts from production' {
        Set-Roles $cfg (Ref 'n1' 'W11_2026-10_sealed') $null (Ref 'n' 'W11_2026-11_sealed' $run.runId)
        $run.status = 'TestFailed'; Save-GIRun -Config $cfg -Run $run
        $new = New-GIRun -Config $cfg -RunId '20261201-090000'
        Initialize-GIFollowUpRun -Config $cfg -Run $new -FromRunId $run.runId -Action Redo
        Get-GIRunOption -Run $new -Name 'startSnapshot' -Default '' | Should -Be 'W11_2026-10_sealed'
        $s = Get-GISnapshotState -Config $cfg
        $s.testing | Should -BeNullOrEmpty
        @($s.abandoned).name | Should -Be @('W11_2026-11_sealed')
    }

    It 'refuses a follow-up for a run that did not fail on the test pool' {
        { Initialize-GIFollowUpRun -Config $cfg -Run (New-GIRun -Config $cfg) -FromRunId $run.runId -Action FixForward } | Should -Throw '*failed on the test pool*'
    }
}

Describe 'Lane 4: production rollback' {
    BeforeEach {
        $cfg = New-TestConfig
        InModuleScope VDI-GIPipeline {
            function script:Get-VM { param($Name, $Id, $ErrorAction) }
            function script:Get-Snapshot { param($VM, $ErrorAction) }
            function script:Set-Snapshot { param($Snapshot, $Description, [switch] $Confirm, $ErrorAction) }
        }
        $global:GISSCtx.Calls = [System.Collections.Generic.List[string]]::new()
        $global:GISSCtx.Pools = @((New-TestPool -Id 'p-a' -Name 'PRD-A' -Snap 'hz-n'), (New-TestPool -Id 'p-b' -Name 'PRD-B' -Snap 'hz-n' -PendingSnap 'hz-x' -PendingState 'IN_PROGRESS'))
        Mock -ModuleName VDI-GIPipeline Write-GILog { }
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonPool { $global:GISSCtx.Pools | Where-Object name -eq $Name | Select-Object -First 1 }
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonBaseImage { [pscustomobject]@{ BaseVm = [pscustomobject]@{ id = 'vm-1' }; Snapshot = [pscustomobject]@{ id = "hz-$SnapshotName" } } }
        Mock -ModuleName VDI-GIPipeline Invoke-GIHorizonPushImage { $global:GISSCtx.Calls.Add("push:${PoolId}:$SnapshotId") }
        Mock -ModuleName VDI-GIPipeline Stop-GIHorizonPushImage { $global:GISSCtx.Calls.Add("stop:$PoolId") }
        Mock -ModuleName VDI-GIPipeline Get-VM { [pscustomobject]@{ Name = 'W11'; Id = 'vm-1' } }
        Mock -ModuleName VDI-GIPipeline Get-Snapshot { [pscustomobject]@{ Id = 'n'; Name = 'W11_2026-11_sealed'; Description = 'Run r. KBs: none.' } }
        Mock -ModuleName VDI-GIPipeline Set-Snapshot { $global:GISSCtx.Calls.Add("describe:$Description") }
        $promoted = New-GIRun -Config $cfg -RunId '20261130-084725'
        $promoted.status = 'Completed'; Save-GIRun -Config $cfg -Run $promoted
        Set-Roles $cfg (Ref 'n' 'W11_2026-11_sealed' $promoted.runId) (Ref 'n1' 'W11_2026-10_sealed') $null
    }

    It 'pushes every production pool back to N-1, cancelling a pending push first' {
        $r = Invoke-GIRollbackProduction -Config $cfg
        $r.SnapshotName | Should -Be 'W11_2026-10_sealed'
        @($r.Pools) | Should -Be @('PRD-A', 'PRD-B')
        @($global:GISSCtx.Calls | Where-Object { $_ -notlike 'describe:*' }) | Should -Be @('stop:p-b', 'push:p-a:hz-W11_2026-10_sealed', 'push:p-b:hz-W11_2026-10_sealed')
    }

    It 'tags N as rolled back in state and in vCenter, keeps it, and marks its run RolledBack' {
        $null = Invoke-GIRollbackProduction -Config $cfg
        $s = Get-GISnapshotState -Config $cfg
        $s.prod.name | Should -Be 'W11_2026-10_sealed'
        $s.rollback | Should -BeNullOrEmpty
        @($s.rolledBack).name | Should -Be @('W11_2026-11_sealed')
        $global:GISSCtx.Calls | Where-Object { $_ -like 'describe:*' } | Should -BeLike 'describe:`[ROLLED BACK *`] Run r. KBs: none.'
        (Get-GIRun -Config $cfg -RunId '20261130-084725').status | Should -Be 'RolledBack'
    }

    It 'refuses without a rollback snapshot unless one is named' {
        Set-Roles $cfg (Ref 'n' 'W11_2026-11_sealed') $null $null
        { Invoke-GIRollbackProduction -Config $cfg } | Should -Throw '*No rollback snapshot*'
        (Invoke-GIRollbackProduction -Config $cfg -SnapshotName 'Baseline').SnapshotName | Should -Be 'Baseline'
    }
}

Describe 'Lane 5: cleanup window and gate' {
    It 'checks a same-day window and one across midnight' {
        Test-GIInTimeWindow -Start '01:00' -End '05:00' -At ([datetime]'2026-11-30 03:00') | Should -BeTrue
        Test-GIInTimeWindow -Start '01:00' -End '05:00' -At ([datetime]'2026-11-30 05:00') | Should -BeFalse
        Test-GIInTimeWindow -Start '22:00' -End '04:00' -At ([datetime]'2026-11-30 23:30') | Should -BeTrue
        Test-GIInTimeWindow -Start '22:00' -End '04:00' -At ([datetime]'2026-11-30 03:59') | Should -BeTrue
        Test-GIInTimeWindow -Start '22:00' -End '04:00' -At ([datetime]'2026-11-30 12:00') | Should -BeFalse
    }

    Context 'gate' {
        BeforeEach {
            $cfg = New-TestConfig
            $global:GISSCtx.Pools = @((New-TestPool -Id 'p-t' -Name 'TST'), (New-TestPool -Id 'p-a' -Name 'PRD-A'), (New-TestPool -Id 'p-b' -Name 'PRD-B'))
            $global:GISSCtx.Machines = @([pscustomobject]@{ name = 'm1'; state = 'AVAILABLE' })
            Mock -ModuleName VDI-GIPipeline Get-GIHorizonPool { $global:GISSCtx.Pools | Where-Object name -eq $Name | Select-Object -First 1 }
            Mock -ModuleName VDI-GIPipeline Get-GIHorizonPoolMachines { $global:GISSCtx.Machines }
            $st = Get-GISnapshotState -Config $cfg; $st.cleanupDue = $true; Save-GISnapshotState -Config $cfg -State $st
        }
        It 'runs when due, inside the window and every pool is idle' {
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 02:00')).Run | Should -BeTrue
        }
        It 'waits outside the window unless forced' {
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 14:00')).Reason | Should -Match 'Outside the cleanup window \(01:00-05:00\)'
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 14:00') -Force).Run | Should -BeTrue
        }
        It 'waits while a pool is pushing or still provisioning' {
            $global:GISSCtx.Pools[1] = New-TestPool -Id 'p-a' -Name 'PRD-A' -PendingSnap 'hz-x' -PendingState 'IN_PROGRESS'
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 02:00')).Reason | Should -Be "Pool 'PRD-A' has a push in progress"
            $global:GISSCtx.Pools[1] = New-TestPool -Id 'p-a' -Name 'PRD-A'
            $global:GISSCtx.Machines = @([pscustomobject]@{ name = 'm1'; state = 'PROVISIONING' })
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 02:00')).Reason | Should -Match 'still provisioning'
        }
        It 'does nothing when no cleanup is due' {
            $st = Get-GISnapshotState -Config $cfg; $st.cleanupDue = $false; Save-GISnapshotState -Config $cfg -State $st
            (Get-GICleanupGate -Config $cfg -At ([datetime]'2026-11-30 02:00')).Reason | Should -Be 'No cleanup due'
        }
    }

    Context 'Invoke-GISnapshotCleanup' {
        BeforeEach {
            $cfg = New-TestConfig
            InModuleScope VDI-GIPipeline { function script:Get-VM { param($Name, $Id, $ErrorAction) } }
            $global:GISSCtx.Flagged = $false
            Mock -ModuleName VDI-GIPipeline Get-GICleanupGate { [pscustomobject]@{ Run = $true; Reason = 'Due' } }
            Mock -ModuleName VDI-GIPipeline Get-VM { [pscustomobject]@{ Name = 'W11'; Id = 'vm-1'; ExtensionData = [pscustomobject]@{ Runtime = [pscustomobject]@{ ConsolidationNeeded = $global:GISSCtx.Flagged } } } }
            Mock -ModuleName VDI-GIPipeline Invoke-GIGoldenConsolidation { [pscustomobject]@{ Needed = $true; Ok = $false; Message = 'Disk consolidation failed: locked' } }
            Mock -ModuleName VDI-GIPipeline Invoke-GISnapshotLifecycle {
                [pscustomobject]@{ Mode = 'Prune'; ChainDepth = 3; Plan = @(); Removed = @('W11_2026-09_sealed'); Consolidation = @(); SpaceBefore = $null; SpaceAfter = $null
                    Chain = 'Baseline > W11_2026-10_sealed > W11_2026-11_sealed'; Warnings = @(); Errors = @() }
            }
            Mock -ModuleName VDI-GIPipeline Write-GILog { }
            Mock -ModuleName VDI-GIPipeline Save-GIReport { }
            Mock -ModuleName VDI-GIPipeline Send-GIReport { }
            $promoted = New-GIRun -Config $cfg -RunId '20261130-084725'
            $promoted.status = 'Completed'; Save-GIRun -Config $cfg -Run $promoted
            Set-Roles $cfg (Ref 'n' 'W11_2026-11_sealed' $promoted.runId) (Ref 'n1' 'W11_2026-10_sealed') $null
            $st = Get-GISnapshotState -Config $cfg; $st.cleanupDue = $true; Save-GISnapshotState -Config $cfg -State $st
        }
        It 'records the result on the production run and clears cleanupDue' {
            $r = Invoke-GISnapshotCleanup -Config $cfg
            $r.Ran | Should -BeTrue
            $r.Removed | Should -Be @('W11_2026-09_sealed')
            (Get-GISnapshotState -Config $cfg).cleanupDue | Should -BeFalse
            (Get-GIRun -Config $cfg -RunId '20261130-084725').retention.chain | Should -Be 'Baseline > W11_2026-10_sealed > W11_2026-11_sealed'
            Should -Invoke -ModuleName VDI-GIPipeline Send-GIReport -Times 0 -Exactly
        }
        It 'alerts and stays due when vCenter still flags consolidation needed' {
            $global:GISSCtx.Flagged = $true
            $r = Invoke-GISnapshotCleanup -Config $cfg
            @($r.Attention) -join ' ' | Should -Match 'still flags the golden VM as needing consolidation'
            (Get-GISnapshotState -Config $cfg).cleanupDue | Should -BeTrue
            Should -Invoke -ModuleName VDI-GIPipeline Send-GIReport -Times 1 -Exactly -ParameterFilter { $Subject -like '*snapshot cleanup needs attention*' }
        }
        It 'does nothing when the gate says no' {
            Mock -ModuleName VDI-GIPipeline Get-GICleanupGate { [pscustomobject]@{ Run = $false; Reason = 'Outside the cleanup window (01:00-05:00)' } }
            (Invoke-GISnapshotCleanup -Config $cfg).Reason | Should -Match 'Outside'
            Should -Invoke -ModuleName VDI-GIPipeline Invoke-GISnapshotLifecycle -Times 0 -Exactly
        }
    }
}

Describe 'Preflight: one snapshot awaiting promotion at a time' {
    BeforeEach {
        $cfg = New-TestConfig
        InModuleScope VDI-GIPipeline {
            function script:Get-VM { param($Name, $Id, $ErrorAction) }
            function script:Get-Snapshot { param($VM, $ErrorAction) }
        }
        Mock -ModuleName VDI-GIPipeline Get-VM { [pscustomobject]@{ Name = 'W11'; Id = 'vm-1'; PowerState = 'PoweredOff' } }
        Mock -ModuleName VDI-GIPipeline Get-Snapshot { }
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonBaseImage { [pscustomobject]@{ BaseVm = [pscustomobject]@{ id = 'vm-1' } } }
        Mock -ModuleName VDI-GIPipeline Get-GIInstallerStatus { [pscustomobject]@{ Folder = $null } }
        Set-Roles $cfg $null $null (Ref 'n' 'W11_2026-11_sealed' '20261130-084725')
    }
    It 'refuses a new run while another run''s snapshot is awaiting approval' {
        $h = New-GIRun -Config $cfg -RunId '20261130-084725'; $h.status = 'AwaitingApproval'; Save-GIRun -Config $cfg -Run $h
        { Invoke-GIStagePreflight -Config $cfg -Run (New-GIRun -Config $cfg -RunId '20261201-090000') } | Should -Throw "*'W11_2026-11_sealed' from run 20261130-084725 is AwaitingApproval*"
    }
    It 'lets a new run start after that run failed on the test pool' {
        $global:GISSCtx.Pools = @((New-TestPool -Id 'p-t' -Name 'TST'), (New-TestPool -Id 'p-a' -Name 'PRD-A'), (New-TestPool -Id 'p-b' -Name 'PRD-B'))
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonPool { $global:GISSCtx.Pools | Where-Object name -eq $Name | Select-Object -First 1 }
        $h = New-GIRun -Config $cfg -RunId '20261130-084725'; $h.status = 'TestFailed'; Save-GIRun -Config $cfg -Run $h
        { Invoke-GIStagePreflight -Config $cfg -Run (New-GIRun -Config $cfg -RunId '20261201-090000') } | Should -Not -Throw
    }
    It 'lets the fix-forward run of that snapshot through' {
        $global:GISSCtx.Pools = @((New-TestPool -Id 'p-t' -Name 'TST'), (New-TestPool -Id 'p-a' -Name 'PRD-A'), (New-TestPool -Id 'p-b' -Name 'PRD-B'))
        Mock -ModuleName VDI-GIPipeline Get-GIHorizonPool { $global:GISSCtx.Pools | Where-Object name -eq $Name | Select-Object -First 1 }
        $r = New-GIRun -Config $cfg -RunId '20261201-090000'
        Set-GIRunOptions -Config $cfg -Run $r -FixForwardFrom '20261130-084725'
        { Invoke-GIStagePreflight -Config $cfg -Run $r } | Should -Not -Throw
    }
}
