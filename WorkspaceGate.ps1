#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Check','Test','Install','Status','ApplyGuard','RemoveGuard','Uninstall')]
    [string]$Action = 'Check',
    [ValidateSet('All','Codex','ClaudeCli','ClaudeDesktop')]
    [string]$Component = 'All',
    [switch]$ConfirmDefaultWorkspace
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Windows is required.' }

$install = Join-Path $env:LOCALAPPDATA 'AgentWorkspaceGate'
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Agent Workspace Gate'
$receipt = Join-Path $install 'install.json'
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
    $scratch = if ($claude) { Join-Path $env:LOCALAPPDATA ('Claude-Data\' + $claude.PackageFamilyName + '\scratch-workspaces') }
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

function Install-Launchers {
    $present = @(Get-SupportedApps | Where-Object { $_.Available -and ($Component -eq 'All' -or $_.Name -eq $Component) })
    if (!$present.Count) { throw 'No supported application was found for the selected component.' }
    if (Test-Path -LiteralPath $install) { throw 'The installation directory already exists. Use Status or Uninstall first.' }
    if (Test-Path -LiteralPath $menu) { throw 'The Start Menu folder already exists. Review it before installation.' }
    Assert-PhysicalDirectory ([IO.Path]::GetDirectoryName($install))
    Assert-PhysicalDirectory ([IO.Path]::GetDirectoryName($menu))
    $created = @()
    $links = @()
    $menuCreated = $false
    New-Item -Path $install -ItemType Directory | Out-Null
    try {
        New-Item -Path $menu -ItemType Directory | Out-Null
        $menuCreated = $true
        $wsh = New-Object -ComObject WScript.Shell
        foreach ($app in $present) {
            $item = $catalog[$app.Name]
            $exe = Join-Path $install $item.Exe
            $created += $exe
            Build-Launcher $app.Name $exe
            if ($item.Guard) {
                $guardPath = Join-Path $install $item.Guard
                $created += $guardPath
                Copy-Item -LiteralPath (Join-Path (Join-Path $PSScriptRoot 'tools') $item.Guard) -Destination $guardPath
            }
            $linkPath = Join-Path $menu ($item.Title + '.lnk')
            if (Test-Path -LiteralPath $linkPath) { throw "A shortcut already occupies $linkPath." }
            $link = $wsh.CreateShortcut($linkPath)
            $link.TargetPath = $exe
            $link.WorkingDirectory = $install
            $link.Save()
            $links += $linkPath
            $saved = Read-Shortcut $linkPath
            if ($saved.TargetPath -ne $exe -or $saved.Arguments) {
                throw "Shortcut verification failed: $linkPath"
            }
        }
        $created += $receipt
        $data = [pscustomobject]@{ Version=1; Sid=$sid; Components=@($present.Name) } | ConvertTo-Json
        [IO.File]::WriteAllText($receipt, $data)
    } catch {
        foreach ($link in $links) { [IO.File]::Delete($link) }
        foreach ($file in $created) { [IO.File]::Delete($file) }
        if ($menuCreated) { [IO.Directory]::Delete($menu, $false) }
        [IO.Directory]::Delete($install, $false)
        throw
    }
    Get-InstallStatus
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
        $guardState = if ($item.Guard -and (Test-Path -LiteralPath (Join-Path $install $item.Backup))) {
            (& (Join-Path $install $item.Guard) -Action Status).Active
        } else { $false }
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
    $state = Read-Receipt
    if (Test-Path -LiteralPath $menu) { Assert-PhysicalDirectory $menu }
    foreach ($name in $state.Components) {
        $item = $catalog[$name]
        $path = Join-Path $menu ($item.Title + '.lnk')
        if ((Test-Path -LiteralPath $path) -and (Read-Shortcut $path).TargetPath -ne (Join-Path $install $item.Exe)) {
            throw "An unrelated shortcut occupies the install location: $path"
        }
    }
    foreach ($name in $state.Components) {
        if ($catalog[$name].Guard) { Invoke-Guard $name 'Restore' }
    }
    foreach ($name in $state.Components) {
        $item = $catalog[$name]
        [IO.File]::Delete((Join-Path $menu ($item.Title + '.lnk')))
        [IO.File]::Delete((Join-Path $install $item.Exe))
        if ($item.Guard) { [IO.File]::Delete((Join-Path $install $item.Guard)) }
    }
    [IO.File]::Delete($receipt)
    foreach ($dir in $menu,$install) {
        if ((Test-Path -LiteralPath $dir) -and !@(Get-ChildItem -LiteralPath $dir -Force).Count) {
            [IO.Directory]::Delete($dir, $false)
        }
    }
    [pscustomobject]@{ Installed=$false }
}

$testScript = Join-Path (Join-Path $PSScriptRoot 'tests') 'Test-WorkspaceGuards.ps1'
switch ($Action) {
    'Check' {
        [pscustomobject]@{
            DotNetCompilerAvailable=[bool]$csc
            CDriveAvailable=[IO.Directory]::Exists('C:\')
            Apps=@(Get-SupportedApps)
        }
    }
    'Test' {
        if ($PSCmdlet.ShouldProcess('temporary directories', 'compile and test the launchers and access guards')) {
            Test-Builds
            & $testScript
        }
    }
    'Install' { if ($PSCmdlet.ShouldProcess($install, 'install workspace launchers for the current user')) { Install-Launchers } }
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
        if (@(Get-Process | Where-Object ProcessName -In $runningNames).Count) {
            throw 'Close the target desktop application before changing its default workspace permissions.'
        }
        if ($PSCmdlet.ShouldProcess($Component, 'test and apply a narrow Windows access rule to the default workspace')) {
            & $testScript -Component $Component
            Invoke-Guard $Component 'Apply'
        }
    }
    'Uninstall' { if ($PSCmdlet.ShouldProcess($install, 'restore workspace permissions and uninstall this tool')) { Uninstall-Launchers } }
}
