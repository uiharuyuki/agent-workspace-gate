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
    $scratch = Join-Path $fixture 'scratch-workspaces'
    $probe = Join-Path $scratch 'new-session'
    $history = Join-Path $fixture 'claude-code-sessions'
    $historyFile = Join-Path $history 'sentinel'
    try {
        [void][IO.Directory]::CreateDirectory($history)
        [IO.File]::WriteAllText($historyFile,'original')
        $before = (Get-Acl -LiteralPath $history).GetSecurityDescriptorSddlForm($access)
        if (!(& $script -Action Apply -TestProfile $fixture).Active) { throw 'Claude scratch guard did not verify.' }
        Confirm-DirectoryDenied $probe
        [IO.File]::AppendAllText($historyFile,' writable')
        if ((Get-Content -LiteralPath $historyFile -Raw) -cne 'original writable' -or
            (Get-Acl -LiteralPath $history).GetSecurityDescriptorSddlForm($access) -cne $before) {
            throw 'The separate Claude session data changed unexpectedly.'
        }
        if ((& $script -Action Restore -TestProfile $fixture).Active -or (Test-Path -LiteralPath $scratch)) {
            throw 'The Claude fixture failed to return to its original state.'
        }
        [void][IO.Directory]::CreateDirectory($probe)
        $scratchBefore = (Get-Acl -LiteralPath $scratch).GetSecurityDescriptorSddlForm($access)
        $refused = $false
        try { & $script -Action Apply -TestProfile $fixture | Out-Null } catch {
            if ($_.Exception.Message -notmatch 'already contains data') { throw }
            $refused = $true
        }
        if (!$refused -or (Get-Acl -LiteralPath $scratch).GetSecurityDescriptorSddlForm($access) -cne $scratchBefore) {
            throw 'The Claude guard must leave nonempty scratch data alone.'
        }
        'PASS: Claude guard blocks empty scratch roots, preserves session data, and skips existing scratch work.'
    } finally {
        if (Test-Path -LiteralPath (Join-Path $fixture 'scratch-access-backup.json') -PathType Leaf) {
            & $script -Action Restore -TestProfile $fixture | Out-Null
        }
        [IO.File]::Delete($historyFile)
        foreach ($path in $probe,$scratch,$history,$fixture) {
            if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path, $false) }
        }
    }
}

if ($Component -in 'All','Codex') { Test-CodexGuard }
if ($Component -in 'All','ClaudeDesktop') { Test-ClaudeScratchGuard }
