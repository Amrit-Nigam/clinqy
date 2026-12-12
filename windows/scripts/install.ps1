# Installs Clinqy for the current user from an extracted release, a ZIP, or the Windows download endpoint.
param(
    [string]$Zip = '',
    [string]$Url = 'https://clinqy.vercel.app/api/windows-download',
    [switch]$NoStart,
    [switch]$Login,
    [switch]$Installer,
    [switch]$Interrupt,
    [string]$CancelFile = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$programs = Join-Path $env:LOCALAPPDATA 'Programs'
$dest = Join-Path $programs 'Clinqy'
$transaction = Join-Path $programs 'Clinqy.install-recovery'
$items = 'ClinqyApp.exe', 'clinqy.exe', 'extension', 'env.example', 'README.md', 'uninstall.ps1', 'Uninstall Clinqy.bat'
$runKey = 'Software\Microsoft\Windows\CurrentVersion\Run'
$temp = $null
$lock = $null
$ownsTransaction = $false
$committed = $false
$restartAfterFailure = $false
$exitCode = 0

function Say($message) { Write-Output $message }

function Assert-PlainPath($path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Clinqy cannot install through a redirected file or folder: $path"
    }
}

function Assert-PlainTree($path) {
    Assert-PlainPath $path
    if (Test-Path -LiteralPath $path -PathType Container) {
        foreach ($child in Get-ChildItem -LiteralPath $path -Force) {
            Assert-PlainTree $child.FullName
        }
    }
}

function Assert-Continue {
    if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {
        throw [OperationCanceledException]::new('Installation cancelled.')
    }
}

function Move-Owned($from, $to) {
    Assert-PlainPath $from
    Assert-PlainPath $to
    if (Test-Path -LiteralPath $from -PathType Container) { [IO.Directory]::Move($from, $to) }
    else { [IO.File]::Move($from, $to) }
}

function Remove-OwnedTree($path, $parent) {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($path)) -ne $parent) {
        throw "Unexpected cleanup location: $path"
    }
    Assert-PlainTree $path
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}

function Set-UserPath($value, $kind) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        if ($null -eq $value) { $key.DeleteValue('Path', $false) }
        else { $key.SetValue('Path', [string]$value, [Microsoft.Win32.RegistryValueKind]$kind) }
    } finally { $key.Dispose() }
    try {
        if (!('ClinqyEnvironment' -as [type])) {
            Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ClinqyEnvironment {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint msg, UIntPtr wParam,
        string lParam, uint flags, uint milliseconds, out UIntPtr result);
}
'@
        }
        $result = [UIntPtr]::Zero
        [ClinqyEnvironment]::SendMessageTimeout([IntPtr]0xffff, 0x1a, [UIntPtr]::Zero, 'Environment', 2, 1000, [ref]$result) | Out-Null
    } catch { Write-Warning 'Open a new Windows session if the PATH change is not visible in new terminals.' }
}

function Get-UserPath {
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $value = $key.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
        $kind = if ($null -eq $value) { 'ExpandString' } else { $key.GetValueKind('Path').ToString() }
        if ($kind -notin 'String', 'ExpandString') { throw 'The user PATH is not a string.' }
        [pscustomobject]@{ Value = $value; Kind = $kind }
    } finally { $key.Dispose() }
}

function Get-LinkPath($name) {
    if ($name -eq 'Desktop') {
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        if ($desktop) { Join-Path $desktop 'Clinqy.lnk' }
        return
    }
    $start = [Environment]::GetFolderPath('Programs')
    if (!$start) { throw 'Windows could not locate the Start menu.' }
    $filename = if ($name -eq 'Uninstall') { 'Uninstall Clinqy.lnk' } else { 'Clinqy.lnk' }
    Join-Path $start $filename
}

function Same-File($left, $right) {
    (Test-Path -LiteralPath $left -PathType Leaf) -and (Test-Path -LiteralPath $right -PathType Leaf) -and
        ((Get-FileHash -LiteralPath $left).Hash -eq (Get-FileHash -LiteralPath $right).Hash)
}

function Set-Shortcut($from, $to, $suffix) {
    $pending = "$to.clinqy-$suffix.tmp"
    Assert-PlainPath $pending
    Assert-PlainPath $to
    [IO.File]::Copy($from, $pending)
    if (Test-Path -LiteralPath $to) { [IO.File]::Replace($pending, $to, [NullString]::Value) }
    else { [IO.File]::Move($pending, $to) }
}

function Restore-Install {
    Assert-PlainTree $transaction
    $journalFile = Join-Path $transaction 'journal.json'
    if ((Test-Path -LiteralPath $journalFile) -and -not (Test-Path -LiteralPath (Join-Path $transaction 'committed'))) {
        $journal = Get-Content -LiteralPath $journalFile -Raw | ConvertFrom-Json
        if ($journal.ShortcutSuffix -notmatch '^[0-9a-f]{32}$' -or
            @($journal.Links | Where-Object { $_ -notin 'Start', 'Desktop', 'Uninstall' }).Count) {
            throw "The recovery journal is invalid. Keep the backup at $transaction."
        }
        Say 'Restoring the previous installation...'
        Assert-PlainPath $dest
        foreach ($item in $items) {
            $to = Join-Path $dest $item
            $incoming = Join-Path $transaction "incoming\$item"
            $backup = Join-Path $transaction "backup\$item"
            Assert-PlainTree $to
            # Move the attempted replacement back first. A retry can then resume even if restoring the backup failed.
            if (!(Test-Path -LiteralPath $incoming) -and (Test-Path -LiteralPath $to)) { Move-Owned $to $incoming }
            if (Test-Path -LiteralPath $backup) { Move-Owned $backup $to }
        }
        foreach ($name in $journal.Links) {
            if (!$name) { continue }
            $path = Get-LinkPath $name
            if (!$path) { continue }
            Assert-PlainPath $path
            $pendingLink = "$path.clinqy-$($journal.ShortcutSuffix).tmp"
            Assert-PlainPath $pendingLink
            if (Test-Path -LiteralPath $pendingLink) { Remove-Item -LiteralPath $pendingLink -Force }
            if (Same-File $path (Join-Path $transaction "new-$name.lnk")) {
                $old = Join-Path $transaction "old-$name.lnk"
                if (Test-Path -LiteralPath $old) { Set-Shortcut $old $path $journal.ShortcutSuffix }
                else { Remove-Item -LiteralPath $path -Force }
            }
        }
        if ($journal.NewPath -and (Get-UserPath).Value -ceq $journal.NewPath) {
            Set-UserPath $journal.OldPath $journal.PathKind
        }
        if ($journal.NewLogin) {
            $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($runKey)
            try {
                if ($key.GetValue('Clinqy', $null, 'DoNotExpandEnvironmentNames') -ceq $journal.NewLogin) {
                    if ($null -eq $journal.OldLogin) { $key.DeleteValue('Clinqy', $false) }
                    else { $key.SetValue('Clinqy', $journal.OldLogin, [Microsoft.Win32.RegistryValueKind]$journal.LoginKind) }
                }
            } finally { $key.Dispose() }
        }
    }
    # Once committed or restored, cleanup must never leave a journal that can roll the install back.
    if (Test-Path -LiteralPath $journalFile) { Remove-Item -LiteralPath $journalFile -Force }
    Remove-OwnedTree $transaction $programs
}

function Request-AppStop($cli, $stopMode) {
    $ErrorActionPreference = 'Continue'
    & $cli __installer-stop $stopMode 2>$null | Out-Null
    return $LASTEXITCODE
}

function Stop-InstalledApp {
    $app = Join-Path $dest 'ClinqyApp.exe'
    $processes = @(Get-Process ClinqyApp -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $app })
    if (!$processes) { return }
    $cli = Join-Path $source 'clinqy.exe'
    $stopMode = if ($Interrupt) { '--interrupt' } else { '--idle' }
    switch (Request-AppStop $cli $stopMode) {
        0 { }
        10 { throw [InvalidOperationException]::new('CLINQY_TASK_RUNNING') }
        13 {
            # The legacy Dashboard can hide to the tray instead of quitting.
            foreach ($process in $processes) {
                if ($process.HasExited -or ($process.CloseMainWindow() -and $process.WaitForExit(1000))) { continue }
                # shortcut: Legacy apps cannot reserve shutdown, so recheck their task status before terminating.
                $result = Request-AppStop $cli $stopMode
                if ($process.HasExited) { continue }
                if ($result -eq 10) { throw [InvalidOperationException]::new('CLINQY_TASK_RUNNING') }
                if ($result -ne 13) { throw 'Clinqy did not respond to the installer. Quit it from the tray menu, then retry.' }
                try { Stop-Process -InputObject $process -ErrorAction Stop }
                catch { if (!$process.HasExited) { throw } }
            }
        }
        default {
            if (@($processes | Where-Object { !$_.HasExited }).Count) {
                throw 'Clinqy did not respond to the installer. Quit it from the tray menu, then retry.'
            }
        }
    }
    foreach ($process in $processes) {
        if (!$process.WaitForExit(10000)) { throw 'Clinqy is still running. Quit it from the tray menu, then retry.' }
    }
    $script:restartAfterFailure = $true
}

try {
    Say 'Validating Clinqy installation files...'
    $source = $PSScriptRoot
    if ($Zip -or !$source -or !(Test-Path -LiteralPath (Join-Path $source 'ClinqyApp.exe'))) {
        $temp = Join-Path ([IO.Path]::GetTempPath()) ("clinqy-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $temp | Out-Null
        if (!$Zip) {
            Say 'Downloading Clinqy...'
            $Zip = Join-Path $temp 'Clinqy.zip'
            Invoke-WebRequest -Uri $Url -OutFile $Zip -UseBasicParsing
        }
        $source = Join-Path $temp 'payload'
        Expand-Archive -LiteralPath $Zip -DestinationPath $source
    }
    Assert-PlainPath $source
    foreach ($item in $items) {
        $from = Join-Path $source $item
        $type = if ($item -eq 'extension') { 'Container' } else { 'Leaf' }
        if (!(Test-Path -LiteralPath $from -PathType $type)) { throw "The package is missing $item." }
        Assert-PlainTree $from
    }
    $manifest = Get-Content -LiteralPath (Join-Path $source 'extension\manifest.json') -Raw | ConvertFrom-Json
    if (!$manifest.manifest_version -or !$manifest.name) { throw 'The browser extension manifest is invalid.' }
    Assert-Continue

    Assert-PlainPath $env:LOCALAPPDATA
    Assert-PlainPath $programs
    New-Item -ItemType Directory -Force -Path $programs | Out-Null
    $lockFile = Join-Path $programs 'Clinqy.install.lock'
    Assert-PlainPath $lockFile
    try { $lock = [IO.File]::Open($lockFile, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw 'Another Clinqy install, update, or uninstall is running, or the installation lock is unavailable.' }
    Assert-PlainPath $dest
    if (Test-Path -LiteralPath $transaction) {
        if (!(Test-Path -LiteralPath (Join-Path $transaction 'committed')) -and
            (Test-Path -LiteralPath (Join-Path $transaction 'journal.json'))) { Stop-InstalledApp }
        Restore-Install
    }

    Say 'Staging application files...'
    $incoming = Join-Path $transaction 'incoming'
    $backup = Join-Path $transaction 'backup'
    $ownsTransaction = $true
    New-Item -ItemType Directory -Path $incoming, $backup -Force | Out-Null
    foreach ($item in $items) {
        Assert-Continue
        Assert-PlainTree (Join-Path $dest $item)
        Copy-Item -LiteralPath (Join-Path $source $item) -Destination $incoming -Recurse
    }

    $path = Get-UserPath
    $journal = @{
        OldPath = $path.Value; PathKind = $path.Kind; NewPath = $null
        OldLogin = $null; LoginKind = 'String'; NewLogin = $null; Links = @()
        ShortcutSuffix = [guid]::NewGuid().ToString('N')
    }
    if (!(($path.Value -split ';') | Where-Object { $_.Trim().Trim('"').TrimEnd('\') -eq $dest })) {
        $parts = @($path.Value, $dest)
        $journal.NewPath = if ([string]::IsNullOrEmpty($path.Value)) { $dest } else { $parts -join ';' }
    }
    if ($Login) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($runKey)
        if ($key) {
            try {
                $journal.OldLogin = $key.GetValue('Clinqy', $null, 'DoNotExpandEnvironmentNames')
                if ($null -ne $journal.OldLogin) { $journal.LoginKind = $key.GetValueKind('Clinqy').ToString() }
            } finally { $key.Dispose() }
        }
        $journal.NewLogin = '"{0}" --login' -f (Join-Path $dest 'ClinqyApp.exe')
    }

    $links = @{}
    $shell = New-Object -ComObject WScript.Shell
    $names = if ($Installer) { 'Start', 'Desktop', 'Uninstall' } else { 'Start' }
    foreach ($name in $names) {
        $path = Get-LinkPath $name
        if (!$path) { continue }
        Assert-PlainPath (Split-Path -Parent $path)
        Assert-PlainPath $path
        $target = Join-Path $dest $(if ($name -eq 'Uninstall') { 'Uninstall Clinqy.bat' } else { 'ClinqyApp.exe' })
        if (Test-Path -LiteralPath $path) {
            if ($shell.CreateShortcut($path).TargetPath -ne $target) { continue }
            Copy-Item -LiteralPath $path -Destination (Join-Path $transaction "old-$name.lnk")
        }
        $link = $shell.CreateShortcut((Join-Path $transaction "new-$name.lnk"))
        $link.TargetPath = $target
        $link.WorkingDirectory = $dest
        $link.Save()
        $links[$name] = $path
        $journal.Links += $name
    }

    Assert-Continue
    Stop-InstalledApp
    Assert-Continue
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    $pending = Join-Path $transaction 'journal.pending'
    $journal | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $pending -Encoding UTF8
    Move-Owned $pending (Join-Path $transaction 'journal.json')
    Say 'Replacing Clinqy application files...'
    foreach ($item in $items) {
        Assert-Continue
        $to = Join-Path $dest $item
        if (Test-Path -LiteralPath $to) { Move-Owned $to (Join-Path $backup $item) }
        Move-Owned (Join-Path $incoming $item) $to
    }

    Say 'Setting up shortcuts and command-line access...'
    foreach ($name in $journal.Links) {
        Assert-Continue
        $target = $links[$name]
        $old = Join-Path $transaction "old-$name.lnk"
        if ((Test-Path -LiteralPath $old) -or (Test-Path -LiteralPath $target)) {
            if (!(Same-File $old $target)) { throw "A shortcut changed during installation: $target" }
        }
        Set-Shortcut (Join-Path $transaction "new-$name.lnk") $target $journal.ShortcutSuffix
    }
    if ($journal.NewPath) {
        $current = Get-UserPath
        if ($current.Value -cne $journal.OldPath -or $current.Kind -ne $journal.PathKind) {
            throw 'The user PATH changed during installation. Retry to keep the new entries.'
        }
        Set-UserPath $journal.NewPath $journal.PathKind
    }
    if ($journal.NewLogin) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($runKey)
        try {
            if ($key.GetValue('Clinqy', $null, 'DoNotExpandEnvironmentNames') -cne $journal.OldLogin) {
                throw 'The Clinqy login preference changed during installation. Retry to apply the requested preference.'
            }
            $key.SetValue('Clinqy', $journal.NewLogin, [Microsoft.Win32.RegistryValueKind]$journal.LoginKind)
        }
        finally { $key.Dispose() }
    }
    Assert-Continue
    New-Item -ItemType File -Path (Join-Path $transaction 'committed') | Out-Null
    $committed = $true
    try { Restore-Install } catch { Say 'A previous file is still in use. Close connected agents before the next install.' }

    $webViewId = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    $webViewKeys = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\$webViewId",
        "HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\$webViewId",
        "HKCU:\Software\Microsoft\EdgeUpdate\Clients\$webViewId"
    $webView = $webViewKeys | Where-Object {
        $version = (Get-ItemProperty -LiteralPath $_ -Name pv -ErrorAction SilentlyContinue).pv
        $version -and $version -ne '0.0.0.0'
    }
    if (!$webView) {
        Say 'WebView2 Runtime not found. Install it from https://go.microsoft.com/fwlink/p/?LinkId=2124703'
        if ($Installer) { $exitCode = 12 }
    }
    if (!$NoStart) {
        Start-Process -FilePath (Join-Path $dest 'ClinqyApp.exe')
    }
    if (!$Installer) {
        Say 'Done. Press Ctrl+Alt to open Clinqy, or hold Ctrl+H to talk.'
        Say 'Next: paste the setup prompt from clinqy.vercel.app into your coding agent, or run clinqy setup.'
    }
} catch {
    $message = $_.Exception.Message
    $exitCode = switch ($message) {
        'CLINQY_TASK_RUNNING' { 10 }
        'Installation cancelled.' { 11 }
        default { 1 }
    }
    if ($ownsTransaction -and !$committed -and (Test-Path -LiteralPath $transaction)) {
        try { Restore-Install } catch {
            $exitCode = 1
            $message += " Recovery is incomplete: $($_.Exception.Message) Close Clinqy and connected coding agents, then rerun this installer. Keep the backup at $transaction."
        }
    }
    if ($restartAfterFailure -and !$committed -and !(Test-Path -LiteralPath (Join-Path $transaction 'journal.json'))) {
        $app = Join-Path $dest 'ClinqyApp.exe'
        if (Test-Path -LiteralPath $app -PathType Leaf) {
            try { Start-Process -FilePath $app -ArgumentList '--login' }
            catch { $message += ' Open Clinqy from the Start menu to restart it.' }
        }
    }
    if ($message -eq 'CLINQY_TASK_RUNNING') { $message = 'Clinqy is running a task. Finish it or approve interruption before trying again.' }
    if ($committed) { $message = "Clinqy was installed. $message" }
    if ($Installer) { Say "ERROR: $message" }
    else { [Console]::Error.WriteLine($message) }
} finally {
    if ($lock) { $lock.Dispose() }
    if ($temp) {
        try { Remove-OwnedTree $temp ([IO.Path]::GetDirectoryName($temp)) } catch { Write-Warning $_.Exception.Message }
    }
}
if ($exitCode) { exit $exitCode }
