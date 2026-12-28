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
$createDirectories = [Security.AccessControl.FileSystemRights]::CreateDirectories
$guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$override = $false

if ($TestProfile) {
    $fixture = Get-Item -LiteralPath $TestProfile -Force
    if (!$fixture.PSIsContainer -or $fixture.Parent.FullName -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        $fixture.Name -notmatch '^ClaudeWorkspaceGateTest\.[0-9a-f]{32}$') {
        throw 'TestProfile must be a dedicated ClaudeWorkspaceGateTest directory under TEMP.'
    }
    $appData = $fixture.FullName
    $localAppData = $fixture.FullName
    $family = 'Claude_test'
    $journal = Join-Path $fixture.FullName 'scratch-access-backup.json'
} else {
    $appData = $env:APPDATA
    $localAppData = $env:LOCALAPPDATA
    $package = Get-AppxPackage -Name Claude | Select-Object -First 1
    $family = if ($package) { $package.PackageFamilyName } else { $null }
    $journal = Join-Path $PSScriptRoot 'scratch-access-backup.json'
    foreach ($scope in 'Process', 'User', 'Machine') {
        if ([Environment]::GetEnvironmentVariable('CLAUDE_USER_DATA_DIR', $scope)) { $override = $true }
    }
}

# 1件目が通常版、2件目がStore版の仮想化先。
$primary = Join-Path $appData 'Claude\scratch-workspaces'
$candidates = @($primary)
if ($family) { $candidates += Join-Path $localAppData "Claude-Data\$family\scratch-workspaces" }

function Get-ExistingRoots {
    $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

function Assert-PhysicalDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or $item.FullName -ne $Path) { throw "Unexpected directory: $Path" }
    for ($directory = $item; $directory; $directory = $directory.Parent) {
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "保存先の経路にリンク(reparse point)があります: $($directory.FullName)"
        }
    }
}

# ルート、account、org のみ。scratch-* セッションフォルダーは対象にしない。
function Get-Targets([string]$Root) {
    Assert-PhysicalDirectory $Root
    $Root
    foreach ($account in @(Get-ChildItem -LiteralPath $Root -Directory -Force | Where-Object Name -Match "^$guid`$")) {
        Assert-PhysicalDirectory $account.FullName
        $account.FullName
        foreach ($org in @(Get-ChildItem -LiteralPath $account.FullName -Directory -Force | Where-Object Name -Match "^$guid`$")) {
            Assert-PhysicalDirectory $org.FullName
            $org.FullName
        }
    }
}

function Get-Descriptor([string]$Path) {
    (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm($access)
}

function Set-Descriptor([string]$Path, [string]$Value) {
    Assert-PhysicalDirectory $Path
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetSecurityDescriptorSddlForm($Value, $access)
    Set-Acl -LiteralPath $Path -AclObject $acl
    if ((Get-Descriptor $Path) -cne $Value) { throw "権限の書き込みを確認できません: $Path" }
}

function Read-Journal {
    $item = Get-Item -LiteralPath $journal -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "回復用ファイルが通常のファイルではありません: $journal"
    }
    $state = Get-Content -LiteralPath $journal -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($state.Version -ne 2 -or $state.Sid -cne $sid.Value -or !@($state.Entries).Count) {
        throw "回復用ファイルがこのユーザーの形式と一致しません: $journal"
    }
    $storeRoot = '^' + [regex]::Escape((Join-Path $localAppData 'Claude-Data')) + '\\[^\\]+\\scratch-workspaces'
    $allowed = "(?:^$([regex]::Escape($primary))|$storeRoot)(?:\\$guid){0,2}`$"
    foreach ($entry in $state.Entries) {
        if ($entry.Path -notmatch $allowed -or $entry.Before -notlike 'D:*' -or
            $entry.After -notlike 'D:*' -or $entry.Before -ceq $entry.After) {
            throw "回復用ファイルに不正な項目があります: $journal"
        }
    }
    $state
}

function Get-GuardStatus {
    $roots = @(Get-ExistingRoots)
    $targets = @(foreach ($root in $roots) { Get-Targets $root })
    $verified = 0
    $entries = @()
    if (Test-Path -LiteralPath $journal -PathType Leaf) {
        $entries = @((Read-Journal).Entries)
        $verified = @($entries | Where-Object {
            $_.Path -in $targets -and (Get-Descriptor $_.Path) -ceq $_.After
        }).Count
    }
    [pscustomobject]@{
        Active = !$override -and $targets.Count -gt 0 -and $verified -eq $targets.Count -and $verified -eq $entries.Count
        Verified = $verified
        Targets = $targets.Count
        Paths = @($candidates | ForEach-Object {
            [pscustomobject]@{ Path = $_; Exists = (Test-Path -LiteralPath $_ -PathType Container) }
        })
    }
}

function Remove-EmptyRoots($Roots) {
    foreach ($root in @($Roots)) {
        if ($root -in $candidates -and (Test-Path -LiteralPath $root -PathType Container) -and
            !@(Get-ChildItem -LiteralPath $root -Force).Count) {
            [IO.Directory]::Delete($root, $false)
        }
    }
}

function Restore-Guard {
    $state = Read-Journal
    $entries = @($state.Entries)
    [array]::Reverse($entries)
    $problems = @()
    foreach ($entry in $entries) {
        try {
            # 削除済みのフォルダーには戻す権限がない。
            if (!(Test-Path -LiteralPath $entry.Path)) { continue }
            Assert-PhysicalDirectory $entry.Path
            $current = Get-Descriptor $entry.Path
            if ($current -ceq $entry.After) {
                Set-Descriptor $entry.Path $entry.Before
            } elseif ($current -cne $entry.Before) {
                $problems += $entry.Path
            }
        } catch {
            $problems += "$($entry.Path): $($_.Exception.Message)"
        }
    }
    if ($problems.Count) {
        throw "権限を元に戻せないフォルダーがあります。回復用ファイルは残しました ($journal): $($problems -join '; ')"
    }
    Remove-EmptyRoots $state.CreatedRoots
    Remove-Item -LiteralPath $journal
    [pscustomobject]@{ Active = $false; Restored = $entries.Count }
}

function Enable-Guard {
    if ($override) {
        throw 'CLAUDE_USER_DATA_DIR が設定されているため、保存先を特定できません。設定を解除してから再実行してください。'
    }
    if (Test-Path -LiteralPath $journal) { throw "回復用ファイルが残っています。先に制限を解除してください: $journal" }

    $roots = @(Get-ExistingRoots)
    $created = @()
    if (!$roots.Count) {
        if (!(Test-Path -LiteralPath (Split-Path $primary -Parent) -PathType Container)) {
            throw 'Claude Desktop の保存先が見つかりません。Claude Desktop を一度起動してから再実行してください。'
        }
        $roots = @($primary)
        $created = @($primary)
    }

    $journalWritten = $false
    try {
        foreach ($root in $created) {
            Assert-PhysicalDirectory (Split-Path $root -Parent)
            New-Item -Path $root -ItemType Directory | Out-Null
        }
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid, $createDirectories, [Security.AccessControl.InheritanceFlags]::None,
            [Security.AccessControl.PropagationFlags]::None, $deny)
        $entries = @(foreach ($root in $roots) {
            if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($root)).DriveFormat -ne 'NTFS') {
                throw '保存先が NTFS ではありません。'
            }
            foreach ($path in @(Get-Targets $root)) {
                $acl = Get-Acl -LiteralPath $path
                $before = $acl.GetSecurityDescriptorSddlForm($access)
                $existing = $acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
                    Where-Object { $_.IdentityReference -eq $sid -and $_.AccessControlType -eq $deny }
                if ($existing) { throw "このユーザーの拒否設定がすでにあります。確認してください: $path" }
                $acl.AddAccessRule($rule)
                $after = $acl.GetSecurityDescriptorSddlForm($access)
                if ($before -ceq $after) { throw "制限を準備できません: $path" }
                [pscustomobject]@{ Path = $path; Before = $before; After = $after }
            }
        })

        $json = [pscustomobject]@{
            Version = 2; Sid = $sid.Value; CreatedRoots = $created; Entries = $entries
        } | ConvertTo-Json -Depth 5
        $file = [IO.File]::Open($journal, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $journalWritten = $true
            $bytes = [Text.Encoding]::UTF8.GetBytes($json)
            $file.Write($bytes, 0, $bytes.Length)
            $file.Flush($true)
        } finally {
            $file.Dispose()
        }

        foreach ($entry in $entries) {
            if ((Get-Descriptor $entry.Path) -cne $entry.Before) { throw "適用中に権限が変わりました: $($entry.Path)" }
            Set-Descriptor $entry.Path $entry.After
        }
        $status = Get-GuardStatus
        if (!$status.Active) { throw '適用後の確認に失敗しました。' }
        $status
    } catch {
        $applyError = $_
        if ($journalWritten) {
            try { Restore-Guard | Out-Null } catch {
                throw "適用に失敗し、復元にも失敗しました: $($applyError.Exception.Message) / $($_.Exception.Message)"
            }
        } else {
            Remove-EmptyRoots $created
        }
        throw $applyError
    }
}

switch ($Action) {
    'Status' { Get-GuardStatus }
    'Apply' { Enable-Guard }
    'Restore' { Restore-Guard }
}
