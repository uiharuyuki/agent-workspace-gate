#requires -Version 5.1
# インストール・更新・削除の流れを TEMP 内の偽プロファイルだけで確認する。
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$gate = Join-Path $repo 'WorkspaceGate.ps1'
$fixture = Join-Path ([IO.Path]::GetTempPath().TrimEnd('\')) ('WorkspaceGateE2ETest.' + [guid]::NewGuid().ToString('N'))
$access = [Security.AccessControl.AccessControlSections]::Access
$saved = @{}
foreach ($name in 'USERPROFILE','LOCALAPPDATA','APPDATA') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$currentDirectory = [Environment]::CurrentDirectory

# 実機のアプリ・プロセスは参照しない。
function Get-AppxPackage([string]$Name) { [pscustomobject]@{ Name = $Name; PackageFamilyName = "$($Name)_test" } }
function Get-AppxPackageManifest($Package) {
    $scheme = if ($Package.Name -eq 'Claude') { 'claude' } else { 'codex' }
    [xml]"<Package><Protocol Name='$scheme'/></Package>"
}
$fake = @{ Running = $true; Prompts = 0 }
function Get-Process { if ($fake.Running) { [pscustomobject]@{ ProcessName = 'ChatGPT'; Path = $null } } }
function Read-Host($Prompt) { $fake.Prompts++; $fake.Running = $false; '' }
$messages = [Collections.Generic.List[string]]::new()
function Write-Host($Object) { $messages.Add("$Object") }

function Get-Dacl([string]$Path) { (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm($access) }
function Assert([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw "$Message`n$($messages -join "`n")" }
}
function Assert-Result([string]$App, [string]$Result) {
    Assert ([bool]($messages -like "$($App): $($Result)*")) "Expected $App = $Result"
}

try {
    $env:USERPROFILE = Join-Path $fixture 'User'
    $env:LOCALAPPDATA = Join-Path $fixture 'Local'
    $env:APPDATA = Join-Path $fixture 'Roaming'
    $install = Join-Path $env:LOCALAPPDATA 'AgentWorkspaceGate'
    $codex = Join-Path $env:USERPROFILE 'Documents\Codex'
    $day = Join-Path $codex '2025-01-01'
    $scratch = Join-Path $env:APPDATA 'Claude\scratch-workspaces'
    $org = Join-Path $scratch 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa\bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    foreach ($dir in $day, $org, $install, (Join-Path $fixture 'Programs'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'), (Join-Path $env:USERPROFILE '.local\bin')) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    [IO.File]::WriteAllText((Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'), '')
    [IO.File]::WriteAllText((Join-Path $env:USERPROFILE '.local\bin\claude.exe'), '')
    $original = @{}
    foreach ($path in $codex, $day, $scratch, $org) { $original[$path] = Get-Dacl $path }

    # v0: Codex の制限が有効、Claude は journal なし。
    Copy-Item -LiteralPath (Join-Path $repo 'tools\Manage-CodexWorkspaceGuard.ps1') -Destination $install
    Copy-Item -LiteralPath (Join-Path $repo 'tools\Manage-ClaudeScratchGuard.ps1') -Destination $install
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    [IO.File]::WriteAllText((Join-Path $install 'install.json'),
        ([pscustomobject]@{ Version=1; Sid=$sid; Components=@('Codex','ClaudeDesktop') } | ConvertTo-Json))
    & (Join-Path $install 'Manage-CodexWorkspaceGuard.ps1') -Action Apply | Out-Null

    foreach ($round in 'upgrade from v0', 'reinstall') {
        $messages.Clear()
        & $gate -Action Install -TestRoot $fixture
        Assert-Result Codex '制限あり'
        Assert-Result ClaudeDesktop '制限あり'
        Assert-Result ClaudeCli 'ランチャーのみ'
        $status = @(& $gate -Action Status -TestRoot $fixture)
        Assert (@($status | Where-Object LauncherReady).Count -eq 3) "$($round): launchers are not ready."
        Assert (@($status | Where-Object GuardActive).Count -eq 2) "$($round): guards are not active."
        Assert (Test-Path -LiteralPath (Join-Path $fixture 'uninstall-entry.txt')) 'No uninstall entry.'
    }
    Assert ($fake.Prompts -eq 1) 'The running application was not reported.'

    # Claude 側だけ失敗しても Codex は設定され、Claude は半端にならない。
    & (Join-Path $install 'Manage-ClaudeScratchGuard.ps1') -Action Restore | Out-Null
    $env:CLAUDE_USER_DATA_DIR = $fixture
    try {
        $messages.Clear()
        & $gate -Action Install -TestRoot $fixture
    } finally { Remove-Item Env:\CLAUDE_USER_DATA_DIR }
    Assert-Result Codex '制限あり'
    Assert-Result ClaudeDesktop 'ランチャーのみ'
    Assert ((Get-Dacl $org) -ceq $original[$org]) 'A failed Claude guard changed permissions.'

    # 解除できない制限があっても、他のアプリは更新する。
    & $gate -Action Install -TestRoot $fixture
    $acl = Get-Acl -LiteralPath $org
    $guarded = $acl.GetSecurityDescriptorSddlForm($access)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new('Everyone', 'Delete', 'Deny'))
    Set-Acl -LiteralPath $org -AclObject $acl
    $messages.Clear()
    & $gate -Action Install -TestRoot $fixture
    Assert-Result Codex '制限あり'
    Assert-Result ClaudeDesktop '要確認'
    Assert (Test-Path -LiteralPath (Join-Path $install 'scratch-access-backup.json')) 'The recovery journal was lost.'
    $acl = Get-Acl -LiteralPath $org
    $acl.SetSecurityDescriptorSddlForm($guarded, $access)
    Set-Acl -LiteralPath $org -AclObject $acl

    # 「設定 > アプリ」と同じく、インストール先のスクリプトで削除する。
    & (Join-Path $install 'WorkspaceGate.ps1') -Action Uninstall -TestRoot $fixture
    Assert (!(Test-Path -LiteralPath $install)) 'The install directory remains.'
    Assert (!(Test-Path -LiteralPath (Join-Path $fixture 'Programs\Agent Workspace Gate'))) 'The Start Menu folder remains.'
    Assert (!(Test-Path -LiteralPath (Join-Path $fixture 'uninstall-entry.txt'))) 'The uninstall entry remains.'
    foreach ($path in $original.Keys) { Assert ((Get-Dacl $path) -ceq $original[$path]) "Permissions were not restored: $path" }
    'PASS: v0 upgrade, reinstall, per-app failure isolation and uninstall work on a temporary profile.'
} finally {
    try {
        foreach ($guard in 'Manage-CodexWorkspaceGuard.ps1','Manage-ClaudeScratchGuard.ps1') {
            $script = Join-Path $env:LOCALAPPDATA "AgentWorkspaceGate\$guard"
            $backup = if ($guard -like '*Codex*') { 'access-backup.json' } else { 'scratch-access-backup.json' }
            if ($env:LOCALAPPDATA.StartsWith($fixture) -and (Test-Path -LiteralPath (Join-Path (Split-Path $script) $backup))) {
                try { & $script -Action Restore | Out-Null } catch { Write-Warning $_.Exception.Message }
            }
        }
    } finally {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        [Environment]::CurrentDirectory = $currentDirectory
        if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
    }
}
