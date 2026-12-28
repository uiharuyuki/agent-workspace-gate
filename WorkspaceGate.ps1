#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Check','Test','Install','Status','ApplyGuard','RemoveGuard','Uninstall')]
    [string]$Action = 'Check',
    [ValidateSet('All','Codex','ClaudeCli','ClaudeDesktop')]
    [string]$Component = 'All',
    [switch]$ConfirmDefaultWorkspace,
    [switch]$Pause,
    # テスト専用。環境変数も TEMP 内の同じフォルダーへ向けた場合だけ受け付ける。
    [string]$TestRoot
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Windows is required.' }

$install = Join-Path $env:LOCALAPPDATA 'AgentWorkspaceGate'
$receipt = Join-Path $install 'install.json'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\AgentWorkspaceGate'
if ($TestRoot) {
    $prefix = $TestRoot + '\'
    if ((Split-Path $TestRoot -Parent) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        (Split-Path $TestRoot -Leaf) -notmatch '^WorkspaceGateE2ETest\.[0-9a-f]{32}$' -or
        @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA | Where-Object { !"$_".StartsWith($prefix) }).Count) {
        throw 'TestRoot requires a dedicated fixture with redirected profile variables.'
    }
    $menu = Join-Path $TestRoot 'Programs\Agent Workspace Gate'
    $uninstallKey = $null
} else {
    # 偽プロファイルでは解決できないため、テスト時は呼ばない。
    $menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Agent Workspace Gate'
}
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$csc = @('Microsoft.NET\Framework64\v4.0.30319\csc.exe','Microsoft.NET\Framework\v4.0.30319\csc.exe') |
    ForEach-Object { Join-Path $env:SystemRoot $_ } |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1

$catalog = [ordered]@{
    Codex = @{
        Title = 'Codex - Choose Workspace'; Exe = 'CodexWorkspaceLauncher.exe'
        Source = 'CodexWorkspaceLauncher.cs'; Define = $null
        Guard = 'Manage-CodexWorkspaceGuard.ps1'; Backup = 'access-backup.json'
    }
    ClaudeCli = @{
        Title = 'Claude Code CLI - Choose Workspace'; Exe = 'ClaudeCliWorkspaceLauncher.exe'
        Source = 'ClaudeWorkspaceLauncher.cs'; Define = $null; Guard = $null; Backup = $null
    }
    ClaudeDesktop = @{
        Title = 'Claude Desktop Code - Choose Workspace'; Exe = 'ClaudeDesktopWorkspaceLauncher.exe'
        Source = 'ClaudeWorkspaceLauncher.cs'; Define = '/define:CLAUDE_DESKTOP'
        Guard = 'Manage-ClaudeScratchGuard.ps1'; Backup = 'scratch-access-backup.json'
    }
}
$codexRoot = Join-Path $env:USERPROFILE 'Documents\Codex'
$codexMarker = Join-Path $install 'codex-root.created'

function Assert-PhysicalDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or $item.FullName -ne $Path) { throw "Unexpected directory: $Path" }
    for ($dir = $item; $dir; $dir = $dir.Parent) {
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "A directory is a reparse point: $($dir.FullName)" }
    }
}

function Get-SupportedApps {
    $codex = Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
    $claude = Get-AppxPackage -Name Claude | Select-Object -First 1
    $codexAlias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
    $cli = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    $codexAvailable = $false
    $desktopAvailable = $false
    if ($codex) {
        $protocol = (Get-AppxPackageManifest -Package $codex).SelectNodes("//*[local-name()='Protocol']") | ForEach-Object Name
        $codexAvailable = ($protocol -contains 'codex') -and (Test-Path -LiteralPath $codexAlias -PathType Leaf)
    }
    if ($claude) {
        $protocol = (Get-AppxPackageManifest -Package $claude).SelectNodes("//*[local-name()='Protocol']") | ForEach-Object Name
        $desktopAvailable = $protocol -contains 'claude'
    }
    $scratchCandidates = @(Join-Path $env:APPDATA 'Claude\scratch-workspaces')
    if ($claude) { $scratchCandidates += Join-Path $env:LOCALAPPDATA ('Claude-Data\' + $claude.PackageFamilyName + '\scratch-workspaces') }
    $scratch = @($scratchCandidates | ForEach-Object {
        $exists = if (Test-Path -LiteralPath $_ -PathType Container) { '存在する' } else { '存在しない' }
        "$_ [$exists]"
    })
    [pscustomobject]@{ Name='Codex'; Available=$codexAvailable; DefaultGuardPath=$codexRoot }
    [pscustomobject]@{ Name='ClaudeCli'; Available=(Test-Path -LiteralPath $cli -PathType Leaf); DefaultGuardPath=$null }
    [pscustomobject]@{ Name='ClaudeDesktop'; Available=$desktopAvailable; DefaultGuardPath=$scratch }
}

function Read-Receipt {
    if (!(Test-Path -LiteralPath $receipt -PathType Leaf)) { throw 'Agent Workspace Gate is not installed.' }
    Assert-PhysicalDirectory $install
    if ((Get-Item -LiteralPath $receipt -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The installation receipt is a reparse point.'
    }
    $state = Get-Content -LiteralPath $receipt -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($state.Version -ne 1 -or $state.Sid -cne $sid -or !@($state.Components).Count -or
        @($state.Components | Where-Object { $_ -notin $catalog.Keys }).Count) {
        throw 'The installation receipt does not match this user or package.'
    }
    $state
}

function Read-Shortcut([string]$Path) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "The shortcut is a reparse point: $Path"
    }
    (New-Object -ComObject WScript.Shell).CreateShortcut($Path)
}

function Invoke-PathCheck([string]$Exe, [string]$Path) {
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Arguments = '--check "' + ($Path -replace '(\\+)$','$1$1') + '"'
    $process = [Diagnostics.Process]::Start($start)
    try {
        if (!$process.WaitForExit(10000)) { $process.Kill(); throw "Launcher validation timed out: $Exe" }
        $process.ExitCode
    } finally { $process.Dispose() }
}

function Test-Launcher([string]$Exe) {
    if ((Invoke-PathCheck $Exe '') -ne 2 -or (Invoke-PathCheck $Exe '.') -ne 2) {
        throw "Launcher accepted an unspecified or relative workspace: $Exe"
    }
    if ((Invoke-PathCheck $Exe $env:SystemRoot) -ne 0) {
        throw "Launcher rejected an existing local workspace: $Exe"
    }
    $missing = Join-Path ([IO.Path]::GetTempPath()) ('WorkspaceGateMissing.' + [guid]::NewGuid().ToString('N'))
    if ((Invoke-PathCheck $Exe $missing) -ne 2 -or (Test-Path -LiteralPath $missing)) {
        throw "Launcher created or accepted a missing workspace: $Exe"
    }
}

function Build-Launcher([string]$Name, [string]$Destination) {
    if (!$csc) { throw 'Windows .NET Framework C# compiler (csc.exe) was not found.' }
    $item = $catalog[$Name]
    $sourceDirectory = Join-Path $PSScriptRoot 'src'
    $source = Join-Path $sourceDirectory $item.Source
    $commonSource = Join-Path $sourceDirectory 'WorkspaceLauncher.cs'
    $arguments = @('/nologo','/target:winexe','/codepage:65001','/optimize+',
        '/reference:System.Windows.Forms.dll',"/out:$Destination")
    if ($item.Define) { $arguments += $item.Define }
    & $csc @arguments $commonSource $source
    if ($LASTEXITCODE -ne 0) { throw "Launcher compilation failed for $Name." }
    Test-Launcher $Destination
}

function Test-Builds {
    $fixture = Join-Path ([IO.Path]::GetTempPath()) ('WorkspaceGateBuildTest.' + [guid]::NewGuid().ToString('N'))
    New-Item -Path $fixture -ItemType Directory | Out-Null
    try {
        foreach ($name in $catalog.Keys) { Build-Launcher $name (Join-Path $fixture $catalog[$name].Exe) }
    } finally {
        foreach ($item in $catalog.Values) { [IO.File]::Delete((Join-Path $fixture $item.Exe)) }
        [IO.Directory]::Delete($fixture, $false)
    }
}

function Get-RunningApps {
    @(Get-Process | Where-Object {
        $_.ProcessName -in 'ChatGPT','Codex','codex-code-mode-host' -or
        # Claude Code CLI も claude.exe のため、Desktop 本体(Store パッケージ)だけを対象にする。
        ($_.ProcessName -eq 'Claude' -and (!$_.Path -or $_.Path -like '*\WindowsApps\*'))
    } | Select-Object -ExpandProperty ProcessName -Unique)
}

function Wait-AppsClosed {
    for ($try = 0; $try -lt 5; $try++) {
        $running = @(Get-RunningApps)
        if (!$running.Count) { return }
        Write-Host "次のアプリが起動中です: $($running -join ', ')"
        if ((Read-Host '完全に終了してから Enter を押してください (中止する場合は q)') -eq 'q') { break }
    }
    if (@(Get-RunningApps).Count) { throw '対象アプリを終了してから、もう一度実行してください。何も変更していません。' }
}

function Set-UninstallEntry([string]$Script) {
    $command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $Script + '" -Action Uninstall -Pause'
    if (!$uninstallKey) { [IO.File]::WriteAllText((Join-Path $TestRoot 'uninstall-entry.txt'), $command); return }
    New-Item -Path $uninstallKey -Force | Out-Null
    Set-ItemProperty -Path $uninstallKey -Name DisplayName -Value 'Agent Workspace Gate'
    Set-ItemProperty -Path $uninstallKey -Name DisplayVersion -Value '1.0.0'
    Set-ItemProperty -Path $uninstallKey -Name UninstallString -Value $command
    Set-ItemProperty -Path $uninstallKey -Name InstallLocation -Value $install
    Set-ItemProperty -Path $uninstallKey -Name NoModify -Type DWord -Value 1
    Set-ItemProperty -Path $uninstallKey -Name NoRepair -Type DWord -Value 1
}

function Remove-UninstallEntry {
    if (!$uninstallKey) { [IO.File]::Delete((Join-Path $TestRoot 'uninstall-entry.txt')) }
    elseif (Test-Path -LiteralPath $uninstallKey) { Remove-Item -LiteralPath $uninstallKey -Recurse -Force }
}

function Remove-File([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) { [IO.File]::Delete($Path) }
}

# 旧版(v0)を含め、インストール済みのスクリプトで権限を戻してから削除する。
# -KeepFailed (更新時) は、戻せなかった制限のスクリプトと回復用ファイルを残して続行する。
function Remove-Installation([switch]$KeepFailed) {
    $state = Read-Receipt
    if (Test-Path -LiteralPath $menu) {
        Assert-PhysicalDirectory $menu
        foreach ($name in $state.Components) {
            $item = $catalog[$name]
            $path = Join-Path $menu ($item.Title + '.lnk')
            if ((Test-Path -LiteralPath $path) -and (Read-Shortcut $path).TargetPath -ne (Join-Path $install $item.Exe)) {
                throw "このツールのものではないショートカットがあります: $path"
            }
        }
    }
    $failed = @{}
    foreach ($name in $state.Components) {
        if (!$catalog[$name].Guard) { continue }
        try { Invoke-Guard $name 'Restore' | Out-Null } catch { $failed[$name] = $_.Exception.Message }
    }
    if ($failed.Count -and !$KeepFailed) {
        throw ('権限を元に戻せないため、削除を中止しました。' + (($failed.GetEnumerator() | ForEach-Object { "$($_.Key): $($_.Value)" }) -join ' / '))
    }
    foreach ($name in $state.Components) {
        $item = $catalog[$name]
        Remove-File (Join-Path $menu ($item.Title + '.lnk'))
        Remove-File (Join-Path $install $item.Exe)
        if ($item.Guard -and !$failed.ContainsKey($name)) { Remove-File (Join-Path $install $item.Guard) }
    }
    Remove-UninstallEntry
    Remove-File (Join-Path $install 'WorkspaceGate.ps1')
    Remove-File $receipt
    foreach ($dir in $menu, $install) {
        if ((Test-Path -LiteralPath $dir) -and !@(Get-ChildItem -LiteralPath $dir -Force).Count) {
            [IO.Directory]::Delete($dir, $false)
        }
    }
    $failed
}

function Install-Launcher([string]$Name, [string]$Staged, [bool]$CopyGuard) {
    $item = $catalog[$Name]
    $exe = Join-Path $install $item.Exe
    $linkPath = Join-Path $menu ($item.Title + '.lnk')
    if (Test-Path -LiteralPath $linkPath) { throw "同名のショートカットがすでにあります: $linkPath" }
    Copy-Item -LiteralPath $Staged -Destination $exe
    if ($CopyGuard) {
        Copy-Item -LiteralPath (Join-Path (Join-Path $PSScriptRoot 'tools') $item.Guard) -Destination (Join-Path $install $item.Guard)
    }
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($linkPath)
    $link.TargetPath = $exe
    $link.WorkingDirectory = $install
    $link.Save()
    $saved = Read-Shortcut $linkPath
    if ($saved.TargetPath -ne $exe -or $saved.Arguments) { throw "ショートカットを確認できません: $linkPath" }
}

function Install-OneClick {
    $apps = @(Get-SupportedApps)
    $old = if (Test-Path -LiteralPath $receipt -PathType Leaf) { Read-Receipt } else { $null }
    if (!$old -and (Test-Path -LiteralPath $install) -and @(Get-ChildItem -LiteralPath $install -Force).Count) {
        throw "install.json のないファイルが残っています。内容を確認してください: $install"
    }
    $previous = @(if ($old) { $old.Components })
    $selected = @($apps | Where-Object {
        $_.Available -and ($Component -eq 'All' -or $_.Name -eq $Component -or $_.Name -in $previous)
    } | ForEach-Object Name)
    if (!$selected.Count) { throw '対応アプリが見つかりません。何も変更していません。' }
    Wait-AppsClosed

    $errors = @{}
    $staging = Join-Path ([IO.Path]::GetTempPath()) ('WorkspaceGateStaging.' + [guid]::NewGuid().ToString('N'))
    New-Item -Path $staging -ItemType Directory | Out-Null
    try {
        # 旧版に触れる前にビルドする。
        foreach ($name in $selected) {
            try { Build-Launcher $name (Join-Path $staging $catalog[$name].Exe) } catch { $errors[$name] = $_.Exception.Message }
        }
        if ($errors.Count -eq $selected.Count) { throw "ランチャーを作成できません。何も変更していません: $($errors.Values | Select-Object -First 1)" }

        $stuck = if ($old) { Remove-Installation -KeepFailed } else { @{} }
        $components = @($catalog.Keys | Where-Object { $_ -in $selected -or $stuck.ContainsKey($_) })

        foreach ($dir in $install, $menu) {
            Assert-PhysicalDirectory (Split-Path (Split-Path $dir -Parent) -Parent)
            if (!(Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
            Assert-PhysicalDirectory $dir
        }
        # 途中で中断しても再実行・削除できるよう、receipt を最初に書く。
        [IO.File]::WriteAllText($receipt, ([pscustomobject]@{ Version=1; Sid=$sid; Components=$components } | ConvertTo-Json))
        $rootScript = Join-Path $install 'WorkspaceGate.ps1'
        Copy-Item -LiteralPath $PSCommandPath -Destination $rootScript
        Set-UninstallEntry $rootScript

        foreach ($name in $selected) {
            if ($errors.ContainsKey($name)) { continue }
            try {
                Install-Launcher $name (Join-Path $staging $catalog[$name].Exe) ([bool]$catalog[$name].Guard -and !$stuck.ContainsKey($name))
            } catch { $errors[$name] = $_.Exception.Message }
        }
    } finally {
        foreach ($item in $catalog.Values) { Remove-File (Join-Path $staging $item.Exe) }
        [IO.Directory]::Delete($staging, $false)
    }

    foreach ($app in $apps) {
        $name = $app.Name
        $result = 'ランチャーのみ'
        $reason = ''
        if ($stuck.ContainsKey($name)) {
            $result = '要確認'
            $reason = "以前の制限を解除できないため、再設定していません: $($stuck[$name])"
        } elseif ($name -notin $selected) {
            $result = '未対応'
            $reason = if ($app.Available) { '今回の対象外です。' } else { '対応アプリを検出できませんでした。' }
        } elseif ($errors.ContainsKey($name)) {
            $result = '未対応'
            $reason = "ランチャーを登録できませんでした: $($errors[$name])"
        } elseif (!$catalog[$name].Guard) {
            $reason = 'CLI には保存場所の制限はありません。'
        } else {
            try {
                if ($env:SystemDrive -ne 'C:' -or [IO.DriveInfo]::new('C:\').DriveFormat -ne 'NTFS') { throw 'C: の NTFS 環境が必要です。' }
                & $testScript -Component $name | Out-Null
                Invoke-Guard $name 'Apply' | Out-Null
                $result = '制限あり'
            } catch { $reason = "制限を設定できませんでした: $($_.Exception.Message)" }
        }
        [pscustomobject]@{ App=$name; Result=$result; Reason=$reason }
    }
}

function Get-InstallStatus {
    if (!(Test-Path -LiteralPath $receipt -PathType Leaf)) { [pscustomobject]@{ Installed=$false }; return }
    $state = Read-Receipt
    foreach ($name in $state.Components) {
        $item = $catalog[$name]
        $path = Join-Path $menu ($item.Title + '.lnk')
        $exe = Join-Path $install $item.Exe
        $ready = $false
        if ((Test-Path -LiteralPath $exe -PathType Leaf) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
            $shortcut = Read-Shortcut $path
            $ready = $shortcut.TargetPath -eq $exe -and !$shortcut.Arguments
        }
        $guardState = $false
        if ($item.Guard -and (Test-Path -LiteralPath (Join-Path $install $item.Backup))) {
            try { $guardState = (& (Join-Path $install $item.Guard) -Action Status).Active } catch { Write-Warning $_.Exception.Message }
        }
        [pscustomobject]@{ Component=$name; LauncherReady=$ready; GuardActive=$guardState }
    }
}

function Remove-CreatedCodexRoot {
    if (!(Test-Path -LiteralPath $codexMarker -PathType Leaf)) { return }
    if ((Get-Item -LiteralPath $codexMarker -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The Codex root marker is a reparse point.'
    }
    if ((Get-Content -LiteralPath $codexMarker -Raw -Encoding UTF8) -ne $codexRoot) {
        throw 'The Codex root marker does not match this user and default directory.'
    }
    if (Test-Path -LiteralPath $codexRoot) {
        Assert-PhysicalDirectory $codexRoot
        if (!@(Get-ChildItem -LiteralPath $codexRoot -Force).Count) { [IO.Directory]::Delete($codexRoot, $false) }
    }
    [IO.File]::Delete($codexMarker)
}

function Invoke-Guard([string]$Name, [string]$Operation) {
    $item = $catalog[$Name]
    $script = Join-Path $install $item.Guard
    $backup = Join-Path $install $item.Backup
    if ($Operation -eq 'Restore') {
        if (Test-Path -LiteralPath $backup -PathType Leaf) { & $script -Action Restore }
        if ($Name -eq 'Codex') { Remove-CreatedCodexRoot }
        return
    }
    if (Test-Path -LiteralPath $backup) {
        $status = & $script -Action Status
        if ($status.Active) { return $status }
        throw 'An inactive or changed guard has a recovery backup. Restore it before applying again.'
    }
    if ($Name -eq 'Codex' -and !(Test-Path -LiteralPath $codexRoot)) {
        Assert-PhysicalDirectory ([IO.Path]::GetDirectoryName($codexRoot))
        if (Test-Path -LiteralPath $codexMarker) { throw 'A prior Codex root marker needs recovery first.' }
        New-Item -Path $codexRoot -ItemType Directory | Out-Null
        try { [IO.File]::WriteAllText($codexMarker, $codexRoot) } catch {
            if (!@(Get-ChildItem -LiteralPath $codexRoot -Force).Count) { [IO.Directory]::Delete($codexRoot, $false) }
            throw
        }
    }
    try { & $script -Action Apply } catch {
        if ($Name -eq 'Codex' -and !(Test-Path -LiteralPath $backup)) { Remove-CreatedCodexRoot }
        throw
    }
}

function Uninstall-Launchers {
    if (!(Test-Path -LiteralPath $receipt -PathType Leaf)) {
        Write-Host 'Agent Workspace Gate はインストールされていません。'
        return
    }
    Wait-AppsClosed
    # インストール先がカレントディレクトリだと削除できない。
    [Environment]::CurrentDirectory = [IO.Path]::GetTempPath()
    Remove-Installation | Out-Null
    Write-Host '権限を元に戻し、Agent Workspace Gate を削除しました。'
}

$testScript = Join-Path (Join-Path $PSScriptRoot 'tests') 'Test-WorkspaceGuards.ps1'
switch ($Action) {
    'Check' {
        [pscustomobject]@{ DotNetCompilerAvailable=[bool]$csc; CDriveAvailable=[IO.Directory]::Exists('C:\') } | Format-List
        Get-SupportedApps | Format-List
    }
    'Test' {
        if ($PSCmdlet.ShouldProcess('temporary directories', 'compile and test the launchers and access guards')) {
            Test-Builds
            & $testScript
            & (Join-Path (Join-Path $PSScriptRoot 'tests') 'Test-Install.ps1')
        }
    }
    'Install' {
        if ($PSCmdlet.ShouldProcess($install, 'install workspace launchers and available guards for the current user')) {
            try {
                $results = @(Install-OneClick)
                Write-Host ''
                Write-Host '--- 結果 ---'
                foreach ($r in $results) { Write-Host ("{0}: {1} {2}" -f $r.App, $r.Result, $r.Reason) }
            } catch {
                Write-Host "インストールに失敗しました: $($_.Exception.Message)"
                exit 1
            }
        }
    }
    'Status' { Get-InstallStatus }
    { $_ -in 'ApplyGuard','RemoveGuard' } {
        if ($Component -notin 'Codex','ClaudeDesktop') { throw 'Specify -Component Codex or ClaudeDesktop.' }
        $state = Read-Receipt
        if ($Component -notin $state.Components) { throw "This component is not installed: $Component" }
        if ($Action -eq 'RemoveGuard') {
            if ($PSCmdlet.ShouldProcess($Component, 'restore the saved default workspace permissions')) {
                Invoke-Guard $Component 'Restore'
                Get-InstallStatus
            }
            return
        }
        if (!$ConfirmDefaultWorkspace) { throw 'Verify the app uses the default workspace location, then pass -ConfirmDefaultWorkspace.' }
        if ($env:SystemDrive -ne 'C:' -or [IO.DriveInfo]::new('C:\').DriveFormat -ne 'NTFS') {
            throw 'Production guards in this release require Windows on C: with NTFS.'
        }
        $runningNames = if ($Component -eq 'Codex') { @('ChatGPT','Codex','codex-code-mode-host') } else { @('Claude') }
        if (@(Get-RunningApps | Where-Object { $_ -in $runningNames }).Count) {
            throw 'Close the target desktop application before changing its default workspace permissions.'
        }
        if ($PSCmdlet.ShouldProcess($Component, 'test and apply a narrow Windows access rule to the default workspace')) {
            & $testScript -Component $Component
            Invoke-Guard $Component 'Apply'
        }
    }
    'Uninstall' {
        if ($PSCmdlet.ShouldProcess($install, 'restore workspace permissions and uninstall this tool')) {
            $code = 0
            try { Uninstall-Launchers } catch { Write-Host "削除に失敗しました: $($_.Exception.Message)"; $code = 1 }
            if ($Pause) { Read-Host 'Enter で閉じます' | Out-Null }
            exit $code
        }
    }
}
