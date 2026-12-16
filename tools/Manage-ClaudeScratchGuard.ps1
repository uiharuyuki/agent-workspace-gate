[CmdletBinding()]
param(
    [ValidateSet('Status', 'Apply', 'Restore')]
    [string]$Action = 'Status',
    [string]$TestProfile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$access = [Security.AccessControl.AccessControlSections]::Access
$deny = [Security.AccessControl.AccessControlType]::Deny

if ($TestProfile) {
    $profileItem = Get-Item -LiteralPath $TestProfile -Force
    if (!$profileItem.PSIsContainer -or
        $profileItem.Parent.FullName -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        $profileItem.Name -notmatch '^ClaudeWorkspaceGateTest\.[0-9a-f]{32}$') {
        throw 'TestProfile must be a dedicated ClaudeWorkspaceGateTest directory under TEMP.'
    }
    $profileRoot = $profileItem.FullName
    $journal = Join-Path $profileRoot 'scratch-access-backup.json'
} else {
    $package = Get-AppxPackage -Name Claude | Select-Object -First 1
    if (!$package -and $Action -eq 'Apply') { throw 'The installed Windows Claude Desktop package was not found.' }

    $family = if ($package) { $package.PackageFamilyName } else { 'Claude_pzs8sxrjxfjjc' }
    $profileRoot = Join-Path $env:LOCALAPPDATA ('Claude-Data\' + $family)
    $journal = Join-Path $PSScriptRoot 'scratch-access-backup.json'
    if ($Action -eq 'Apply') {
        foreach ($scope in 'Process', 'User', 'Machine') {
            if ([Environment]::GetEnvironmentVariable('CLAUDE_USER_DATA_DIR', $scope)) {
                throw 'A Claude Desktop data-directory override requires separate review.'
            }
        }
    }
}
$root = Join-Path $profileRoot 'scratch-workspaces'

function Assert-PhysicalDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or $item.FullName -ne $Path) { throw "Unexpected directory: $Path" }
    for ($directory = $item; $directory; $directory = $directory.Parent) {
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "A scratch guard ancestor is a reparse point: $($directory.FullName)"
        }
    }
}

function Get-Descriptor {
    Assert-PhysicalDirectory $root
    (Get-Acl -LiteralPath $root).GetSecurityDescriptorSddlForm($access)
}

function Set-Descriptor([string]$Value) {
    Assert-PhysicalDirectory $root
    $acl = Get-Acl -LiteralPath $root
    $acl.SetSecurityDescriptorSddlForm($Value, $access)
    Set-Acl -LiteralPath $root -AclObject $acl
    if ((Get-Descriptor) -cne $Value) { throw 'The scratch directory DACL differs from its expected value.' }
}

function Read-Journal {
    $item = Get-Item -LiteralPath $journal -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The scratch-guard backup must be a regular file.'
    }
    $state = Get-Content -LiteralPath $journal -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($state.Version -ne 1 -or $state.Sid -cne $sid.Value -or $state.Path -ne $root -or
        $state.Before -notlike 'D:*' -or $state.After -notlike 'D:*' -or
        $state.Before -ceq $state.After) {
        throw 'The scratch-guard backup does not match this user and directory.'
    }
    $state
}

function Restore-ScratchGuard {
    $saved = Read-Journal
    $current = Get-Descriptor
    if ($current -ceq $saved.After) {
        Set-Descriptor $saved.Before
    } elseif ($current -cne $saved.Before) {
        throw 'Scratch access rules changed independently. The backup has been preserved.'
    }
    if ($saved.Created -and !@(Get-ChildItem -LiteralPath $root -Force).Count) {
        [IO.Directory]::Delete($root, $false)
    }
    [IO.File]::Delete($journal)
    [pscustomobject]@{ Active = $false; Path = $root }
}

Assert-PhysicalDirectory $profileRoot
if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root)).DriveFormat -ne 'NTFS') {
    throw 'The scratch guard requires a local NTFS directory.'
}

switch ($Action) {
    'Status' {
        $active = $false
        if (Test-Path -LiteralPath $journal -PathType Leaf) {
            $saved = Read-Journal
            $active = (Get-Descriptor) -ceq $saved.After
        }
        [pscustomobject]@{ Active = $active; Path = $root }
    }
    'Apply' {
        if (Test-Path -LiteralPath $journal) { throw 'A scratch-guard backup already exists.' }
        $created = $false
        $journalReady = $false
        try {
            if (!(Test-Path -LiteralPath $root)) {
                New-Item -Path $root -ItemType Directory | Out-Null
                $created = $true
            }
            Assert-PhysicalDirectory $root
            if (@(Get-ChildItem -LiteralPath $root -Force).Count) {
                throw 'The scratch directory already contains data. Existing scratch work has not been changed.'
            }
            $acl = Get-Acl -LiteralPath $root
            $before = $acl.GetSecurityDescriptorSddlForm($access)
            $explicitDeny = $acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.IdentityReference -eq $sid -and $_.AccessControlType -eq $deny }
            if ($explicitDeny) { throw 'An existing explicit deny rule requires review.' }
            $rule = [Security.AccessControl.FileSystemAccessRule]::new(
                $sid, [Security.AccessControl.FileSystemRights]::CreateDirectories,
                [Security.AccessControl.InheritanceFlags]::None,
                [Security.AccessControl.PropagationFlags]::None, $deny
            )
            $acl.AddAccessRule($rule)
            $after = $acl.GetSecurityDescriptorSddlForm($access)
            if ($before -ceq $after) { throw 'No additional scratch access rule was prepared.' }
            $data = [pscustomobject]@{
                Version = 1; Sid = $sid.Value; Path = $root; Before = $before; After = $after; Created = $created
            } | ConvertTo-Json
            $file = [IO.File]::Open($journal, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $contents = [Text.Encoding]::UTF8.GetBytes($data)
                $file.Write($contents, 0, $contents.Length)
                $file.Flush($true)
                $journalReady = $true
            } finally {
                $file.Dispose()
            }
            if ((Get-Descriptor) -cne $before -or @(Get-ChildItem -LiteralPath $root -Force).Count) {
                throw 'The scratch directory changed after preflight.'
            }
            Set-Descriptor $after
            if (@(Get-ChildItem -LiteralPath $root -Force).Count) {
                throw 'Scratch data appeared during application.'
            }
        } catch {
            $applyError = $_
            if ($journalReady) {
                try { Restore-ScratchGuard | Out-Null } catch {
                    throw "Apply failed: $($applyError.Exception.Message). Rollback failed: $($_.Exception.Message)"
                }
            } elseif ($created -and (Test-Path -LiteralPath $root) -and !@(Get-ChildItem -LiteralPath $root -Force).Count) {
                [IO.Directory]::Delete($root, $false)
            }
            throw $applyError
        }
        [pscustomobject]@{ Active = $true; Path = $root }
    }
    'Restore' { Restore-ScratchGuard }
}
