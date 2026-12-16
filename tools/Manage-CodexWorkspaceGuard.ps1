[CmdletBinding()]
param(
    [ValidateSet('Status', 'Apply', 'Restore')]
    [string]$Action = 'Status',
    [string]$TestRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
$access = [Security.AccessControl.AccessControlSections]::Access
$deny = [Security.AccessControl.AccessControlType]::Deny
$createDirectories = [Security.AccessControl.FileSystemRights]::CreateDirectories
$rule = [Security.AccessControl.FileSystemAccessRule]::new(
    $sid, $createDirectories, [Security.AccessControl.InheritanceFlags]::None,
    [Security.AccessControl.PropagationFlags]::None, $deny
)

$root = Join-Path $env:USERPROFILE 'Documents\Codex'
$journal = Join-Path $PSScriptRoot 'access-backup.json'
if ($TestRoot) {
    $fullTestRoot = [IO.Path]::GetFullPath($TestRoot)
    $fixture = [IO.Directory]::GetParent($fullTestRoot)
    if (!$fixture -or !$fixture.Parent -or
        $fixture.Parent.FullName -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        $fixture.Name -notmatch '^CodexWorkspaceGateTest\.[0-9a-f]{32}$' -or
        [IO.Path]::GetFileName($fullTestRoot) -cne 'Codex') {
        throw 'TestRoot must be Codex in a dedicated CodexWorkspaceGateTest fixture under TEMP.'
    }
    $root = $fullTestRoot
    $journal = Join-Path $fixture.FullName 'access-backup.json'
}

function Assert-LocalDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or $item.FullName -ne $Path) {
        throw "Unexpected guard directory: $Path"
    }
    for ($directory = $item; $directory; $directory = $directory.Parent) {
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "A directory in the guard path is a reparse point: $($directory.FullName)"
        }
    }
}

function Get-GuardTargets {
    Assert-LocalDirectory $root
    $root
    Get-ChildItem -LiteralPath $root -Directory -Force |
        Where-Object Name -Match '^\d{4}-\d{2}-\d{2}$' |
        Sort-Object Name | ForEach-Object {
            Assert-LocalDirectory $_.FullName
            $_.FullName
        }
}

function Get-AccessDescriptor([string]$Path) {
    (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm($access)
}

function Set-AccessDescriptor([string]$Path, [string]$Descriptor) {
    Assert-LocalDirectory $Path
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetSecurityDescriptorSddlForm($Descriptor, $access)
    Set-Acl -LiteralPath $Path -AclObject $acl
    if ((Get-AccessDescriptor $Path) -cne $Descriptor) {
        throw "The resulting DACL differs from the expected value: $Path"
    }
}

function Read-GuardJournal {
    $item = Get-Item -LiteralPath $journal -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The guard backup is not a regular file: $journal"
    }
    $state = Get-Content -LiteralPath $journal -Encoding UTF8 -Raw | ConvertFrom-Json
    if ($state.Version -ne 1 -or $state.Sid -cne $sid.Value -or $state.Root -ne $root -or
        @($state.Entries).Count -lt 1 -or $state.Entries[0].Path -ne $root) {
        throw 'The guard backup does not match the current user and workspace root.'
    }

    $seen = @{}
    foreach ($entry in $state.Entries) {
        if ($seen.ContainsKey($entry.Path) -or ($entry.Path -ne $root -and (
            [IO.Path]::GetDirectoryName($entry.Path) -ne $root -or
            [IO.Path]::GetFileName($entry.Path) -notmatch '^\d{4}-\d{2}-\d{2}$')) -or
            $entry.Before -notlike 'D:*' -or $entry.After -notlike 'D:*' -or
            $entry.Before -ceq $entry.After) {
            throw 'The guard backup contains an invalid directory or access descriptor.'
        }
        $seen[$entry.Path] = $true
    }
    $state
}

function Restore-Guard {
    $state = Read-GuardJournal
    $problems = @()
    for ($index = $state.Entries.Count - 1; $index -ge 0; $index--) {
        $entry = $state.Entries[$index]
        try {
            Assert-LocalDirectory $entry.Path
            $current = Get-AccessDescriptor $entry.Path
            if ($current -ceq $entry.After) {
                Set-AccessDescriptor $entry.Path $entry.Before
            } elseif ($current -cne $entry.Before) {
                $problems += $entry.Path
            }
        } catch {
            $problems += "$($entry.Path): $($_.Exception.Message)"
        }
    }
    if ($problems.Count) {
        throw "Some access rules were not restored. The backup remains at $journal. Affected paths: $($problems -join '; ')"
    }
    Remove-Item -LiteralPath $journal
    [pscustomobject]@{ Active = $false; Restored = $state.Entries.Count; Root = $root }
}

if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root)).DriveFormat -ne 'NTFS') {
    throw 'The guard requires the original projectless root to be on NTFS.'
}

switch ($Action) {
    'Status' {
        if (!(Test-Path -LiteralPath $journal -PathType Leaf)) {
            [pscustomobject]@{ Active = $false; Root = $root }
            return
        }
        $state = Read-GuardJournal
        $targets = @(Get-GuardTargets)
        $verified = @($state.Entries | Where-Object {
            $_.Path -in $targets -and (Get-AccessDescriptor $_.Path) -ceq $_.After
        }).Count
        [pscustomobject]@{
            Active = $verified -eq $targets.Count -and $verified -eq $state.Entries.Count
            Verified = $verified
            Targets = $targets.Count
            Root = $root
        }
    }
    'Apply' {
        if (Test-Path -LiteralPath $journal) {
            throw "An existing guard backup must be reviewed or restored before applying: $journal"
        }
        $entries = @(foreach ($path in Get-GuardTargets) {
            $acl = Get-Acl -LiteralPath $path
            $before = $acl.GetSecurityDescriptorSddlForm($access)
            $existingDeny = $acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.IdentityReference -eq $sid -and $_.AccessControlType -eq $deny }
            if ($existingDeny) {
                throw "The user already has an explicit deny rule. Review this directory separately: $path"
            }
            $acl.AddAccessRule($rule)
            $after = $acl.GetSecurityDescriptorSddlForm($access)
            if ($before -ceq $after) {
                throw "No additional access control could be prepared for $path"
            }
            [pscustomobject]@{ Path = $path; Before = $before; After = $after }
        })

        $state = [pscustomobject]@{ Version = 1; Sid = $sid.Value; Root = $root; Entries = $entries }
        $serialized = $state | ConvertTo-Json -Depth 5
        $file = [IO.File]::Open($journal, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($serialized)
            $file.Write($bytes, 0, $bytes.Length)
            $file.Flush($true)
        } finally {
            $file.Dispose()
        }

        try {
            foreach ($entry in $entries) {
                if ((Get-AccessDescriptor $entry.Path) -cne $entry.Before) {
                    throw "An access rule changed after preflight: $($entry.Path)"
                }
                Set-AccessDescriptor $entry.Path $entry.After
            }
            if (Compare-Object -ReferenceObject $entries.Path -DifferenceObject @(Get-GuardTargets)) {
                throw 'The projectless date folders changed during application.'
            }
        } catch {
            $applyError = $_
            try { Restore-Guard | Out-Null } catch {
                throw "Application failed: $($applyError.Exception.Message). Rollback failed: $($_.Exception.Message)"
            }
            throw $applyError
        }
        [pscustomobject]@{ Active = $true; Verified = $entries.Count; Targets = $entries.Count; Root = $root }
    }
    'Restore' {
        Restore-Guard
    }
}
