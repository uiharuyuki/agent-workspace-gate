#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('All','Codex','ClaudeDesktop')][string]$Component = 'All')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$tools = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools'
$temp = [IO.Path]::GetTempPath().TrimEnd('\')
$access = [Security.AccessControl.AccessControlSections]::Access

function Confirm-DirectoryDenied([string]$Path) {
    try { [void][IO.Directory]::CreateDirectory($Path) } catch {
        if ($_.Exception.GetBaseException() -is [UnauthorizedAccessException] -and !(Test-Path -LiteralPath $Path)) { return }
        throw
    }
    throw "The test directory could still be created: $Path"
}

function Test-CodexGuard {
    $script = Join-Path $tools 'Manage-CodexWorkspaceGuard.ps1'
    $fixture = Join-Path $temp ('CodexWorkspaceGateTest.' + [guid]::NewGuid().ToString('N'))
    $root = Join-Path $fixture 'Codex'
    $day = Join-Path $root '2025-01-01'
    $session = Join-Path $day 'existing-session'
    $existingWrite = Join-Path $session 'existing-writes'
    $sameDayProbe = Join-Path $day 'new-session'
    $newDayProbe = Join-Path $root '2025-01-02'
    try {
        [void][IO.Directory]::CreateDirectory($session)
        $before = (Get-Acl -LiteralPath $day).GetSecurityDescriptorSddlForm($access)
        $sessionBefore = (Get-Acl -LiteralPath $session).GetSecurityDescriptorSddlForm($access)
        $result = & $script -Action Apply -TestRoot $root
        if (!$result.Active -or $result.Verified -ne 2) { throw 'The Codex fixture guard did not verify.' }
        Confirm-DirectoryDenied $sameDayProbe
        Confirm-DirectoryDenied $newDayProbe
        [void][IO.Directory]::CreateDirectory($existingWrite)
        if ((Get-Acl -LiteralPath $session).GetSecurityDescriptorSddlForm($access) -cne $sessionBefore) {
            throw 'The existing Codex session folder DACL changed.'
        }
        $restored = & $script -Action Restore -TestRoot $root
        if ($restored.Active -or (Get-Acl -LiteralPath $day).GetSecurityDescriptorSddlForm($access) -cne $before) {
            throw 'Codex fixture rollback did not restore the original DACL.'
        }
        [void][IO.Directory]::CreateDirectory($sameDayProbe)
        'PASS: Codex guard blocks fresh folders, preserves existing work, and restores the original DACL.'
    } finally {
        if (Test-Path -LiteralPath (Join-Path $fixture 'access-backup.json') -PathType Leaf) {
            & $script -Action Restore -TestRoot $root | Out-Null
        }
        foreach ($path in $existingWrite,$session,$sameDayProbe,$newDayProbe,$day,$root,$fixture) {
            if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path, $false) }
        }
    }
}

function Test-ClaudeScratchGuard {
    $script = Join-Path $tools 'Manage-ClaudeScratchGuard.ps1'
    $fixture = Join-Path $temp ('ClaudeWorkspaceGateTest.' + [guid]::NewGuid().ToString('N'))
    $journal = Join-Path $fixture 'scratch-access-backup.json'
    $orgId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    $scratch = Join-Path $fixture 'Claude\scratch-workspaces'
    $account = Join-Path $scratch 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    $org = Join-Path $account $orgId
    $session = Join-Path $org 'scratch-2025-01-01-abcdef'
    $storeScratch = Join-Path $fixture 'Claude-Data\Claude_test\scratch-workspaces'
    $sentinel = Join-Path $session 'sentinel.txt'
    function Get-Dacl([string]$Path) { (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm($access) }
    try {
        # 保存先がまだない場合は作成し、解除で削除する。
        [void][IO.Directory]::CreateDirectory((Join-Path $fixture 'Claude'))
        if (!(& $script -Action Apply -TestProfile $fixture).Active) { throw 'Empty-profile guard is inactive.' }
        Confirm-DirectoryDenied $account
        & $script -Action Restore -TestProfile $fixture | Out-Null
        if (Test-Path -LiteralPath $scratch) { throw 'A created scratch root was not removed on restore.' }

        [void][IO.Directory]::CreateDirectory($session)
        [void][IO.Directory]::CreateDirectory($storeScratch)
        [IO.File]::WriteAllText($sentinel, 'original')
        $original = @{}
        foreach ($path in $scratch,$account,$org,$session,$sentinel,$storeScratch) { $original[$path] = Get-Dacl $path }
        $result = & $script -Action Apply -TestProfile $fixture
        if (!$result.Active -or $result.Verified -ne 4) { throw 'Claude fixture guard did not verify all four directories.' }
        Confirm-DirectoryDenied (Join-Path $org 'scratch-2025-01-02-new')
        Confirm-DirectoryDenied (Join-Path $account 'cccccccc-cccc-4ccc-8ccc-cccccccccccc')
        Confirm-DirectoryDenied (Join-Path $scratch 'dddddddd-dddd-4ddd-8ddd-dddddddddddd')
        Confirm-DirectoryDenied (Join-Path $storeScratch 'dddddddd-dddd-4ddd-8ddd-dddddddddddd')
        [IO.File]::AppendAllText($sentinel, ' writable')
        [void][IO.Directory]::CreateDirectory((Join-Path $session 'work'))
        foreach ($path in $session,$sentinel) {
            if ((Get-Dacl $path) -cne $original[$path]) { throw "An existing session ACL changed: $path" }
        }

        # ACL の差し戻しと、未保護の account の出現はどちらも inactive。
        $acl = Get-Acl -LiteralPath $scratch
        $guarded = $acl.GetSecurityDescriptorSddlForm($access)
        $acl.SetSecurityDescriptorSddlForm($original[$scratch], $access)
        Set-Acl -LiteralPath $scratch -AclObject $acl
        if ((& $script -Action Status -TestProfile $fixture).Active) { throw 'ACL drift was not detected.' }
        $newAccount = Join-Path $scratch 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee'
        [void][IO.Directory]::CreateDirectory($newAccount)
        $acl.SetSecurityDescriptorSddlForm($guarded, $access)
        Set-Acl -LiteralPath $scratch -AclObject $acl
        if ((& $script -Action Status -TestProfile $fixture).Active) { throw 'A new account directory was not detected.' }

        & $script -Action Restore -TestProfile $fixture | Out-Null
        foreach ($path in $scratch,$account,$org,$session,$sentinel,$storeScratch) {
            if ((Get-Dacl $path) -cne $original[$path]) { throw "Claude restore was not exact: $path" }
        }
        [void][IO.Directory]::CreateDirectory((Join-Path $org 'scratch-2025-01-03-after'))

        # 適用できないフォルダーがあれば、何も変更しない。
        $acl = Get-Acl -LiteralPath $org
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.WindowsIdentity]::GetCurrent().User, 'CreateDirectories', 'None', 'None', 'Deny'))
        Set-Acl -LiteralPath $org -AclObject $acl
        $failed = $false
        try { & $script -Action Apply -TestProfile $fixture | Out-Null } catch { $failed = $true }
        if (!$failed -or (Test-Path -LiteralPath $journal) -or (Get-Dacl $scratch) -cne $original[$scratch]) {
            throw 'A refused apply left changes behind.'
        }
        'PASS: Claude guard blocks new account/org/session folders in both locations, keeps existing sessions, detects drift, and restores exact DACLs.'
    } finally {
        if (Test-Path -LiteralPath $journal -PathType Leaf) { & $script -Action Restore -TestProfile $fixture | Out-Null }
        if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
    }
}

if ($Component -in 'All','Codex') { Test-CodexGuard }
if ($Component -in 'All','ClaudeDesktop') { Test-ClaudeScratchGuard }
