# Removes the current user's Clinqy install. Only -Purge also removes settings and data.
param([switch]$Purge)

$ErrorActionPreference = 'Stop'
$programs = Join-Path $env:LOCALAPPDATA 'Programs'
$dest = Join-Path $programs 'Clinqy'
$recovery = Join-Path $programs 'Clinqy.install-recovery'
$lock = $null

function Assert-PlainTree($path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (!$item) { return }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Cannot remove a redirected file or folder: $path" }
    if ($item.PSIsContainer) {
        foreach ($child in Get-ChildItem -LiteralPath $path -Force) { Assert-PlainTree $child.FullName }
    }
}

function Remove-ClinqyItem($path, $parent) {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($path)) -ne $parent) {
        throw "Unexpected uninstall location: $path"
    }
    Assert-PlainTree $path
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}

try {
    foreach ($parent in $env:LOCALAPPDATA, $programs, $dest) {
        $entry = Get-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
        if ($entry -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Clinqy cannot uninstall through a redirected folder: $parent"
        }
    }
    New-Item -ItemType Directory -Force -Path $programs | Out-Null
    $lockPath = Join-Path $programs 'Clinqy.install.lock'
    Assert-PlainTree $lockPath
    try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw 'Another Clinqy install, update, or uninstall is running, or the installation lock is unavailable.' }

    Assert-PlainTree $recovery
    if ((Test-Path -LiteralPath (Join-Path $recovery 'journal.json')) -and
        !(Test-Path -LiteralPath (Join-Path $recovery 'committed'))) {
        throw 'An interrupted installation needs recovery. Rerun the Clinqy installer before uninstalling.'
    }
    if (@(Get-Process clinqy -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -eq (Join-Path $dest 'clinqy.exe') -or ($_.Path -and $_.Path.StartsWith("$recovery\", [StringComparison]::OrdinalIgnoreCase))
    }).Count) {
        throw 'Close any coding agents and terminals using Clinqy, then run the uninstaller again.'
    }
    $exe = Join-Path $dest 'ClinqyApp.exe'
    foreach ($app in Get-Process ClinqyApp -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }) {
        Stop-Process -InputObject $app
        if (!$app.WaitForExit(10000)) { throw 'Quit Clinqy from its tray menu, then retry uninstalling.' }
    }

    Set-Location -LiteralPath $programs
    $items = 'ClinqyApp.exe', 'clinqy.exe', 'extension', 'env.example', 'README.md', 'ClinqyApp.exe.WebView2'
    $uninstallers = 'uninstall.ps1', 'Uninstall Clinqy.bat'
    foreach ($name in ($items + $uninstallers)) { Assert-PlainTree (Join-Path $dest $name) }
    Remove-ClinqyItem $recovery $programs
    foreach ($name in $items) { Remove-ClinqyItem (Join-Path $dest $name) $dest }
    if (Test-Path -LiteralPath $dest) {
        foreach ($old in Get-ChildItem -LiteralPath $dest -Force -File) {
            if ($old.Name -match '^(ClinqyApp|clinqy)\.exe\.old-[0-9a-f-]{36}$') { Remove-ClinqyItem $old.FullName $dest }
        }
    }

    $start = [Environment]::GetFolderPath('Programs')
    $desktop = [Environment]::GetFolderPath('DesktopDirectory')
    $shell = New-Object -ComObject WScript.Shell
    $shortcuts = @()
    if ($start) {
        $shortcuts += @{ Path = Join-Path $start 'Clinqy.lnk'; Target = $exe }
        $shortcuts += @{ Path = Join-Path $start 'Uninstall Clinqy.lnk'; Target = Join-Path $dest 'Uninstall Clinqy.bat' }
    }
    if ($desktop) { $shortcuts += @{ Path = Join-Path $desktop 'Clinqy.lnk'; Target = $exe } }
    foreach ($shortcut in $shortcuts) {
        if (Test-Path -LiteralPath $shortcut.Path -PathType Leaf) {
            Assert-PlainTree $shortcut.Path
            if ($shell.CreateShortcut($shortcut.Path).TargetPath -eq $shortcut.Target) {
                Remove-Item -LiteralPath $shortcut.Path -Force
            }
        }
    }

    $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $login = (Get-ItemProperty -LiteralPath $run -Name Clinqy -ErrorAction SilentlyContinue).Clinqy
    if ($login -eq ('"{0}" --login' -f $exe)) { Remove-ItemProperty -LiteralPath $run -Name Clinqy }
    $protocol = 'HKCU:\Software\Classes\clinqy'
    $open = Get-Item -LiteralPath "$protocol\shell\open\command" -ErrorAction SilentlyContinue
    if ($open -and $open.GetValue('') -eq ('"{0}" url "%1"' -f (Join-Path $dest 'clinqy.exe'))) {
        Remove-Item -LiteralPath $protocol -Recurse -Force
    }
    $envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    if ($envKey) {
        try {
            $path = $envKey.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
            if ($path -is [string]) {
                $kept = ($path -split ';' | Where-Object { $_.Trim().Trim('"').TrimEnd('\') -ne $dest }) -join ';'
                if ($kept -cne $path) {
                    $kind = $envKey.GetValueKind('Path')
                    [Environment]::SetEnvironmentVariable('Path', $kept, 'User')
                    if ($kept) { $envKey.SetValue('Path', $kept, $kind) }
                }
            }
        } finally { $envKey.Dispose() }
    }

    if ($Purge) {
        $config = Join-Path $env:USERPROFILE '.config'
        foreach ($root in $config, $env:APPDATA, $env:LOCALAPPDATA) {
            $entry = Get-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue
            if ($entry -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Cannot purge data through a redirected folder: $root"
            }
            Remove-ClinqyItem (Join-Path $root 'Clinqy') $root
        }
    }
    foreach ($name in $uninstallers) { Remove-ClinqyItem (Join-Path $dest $name) $dest }
    if ((Test-Path -LiteralPath $dest) -and !(Get-ChildItem -LiteralPath $dest -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'Clinqy is uninstalled.' -ForegroundColor Green
} catch {
    [Console]::Error.WriteLine("Clinqy could not finish uninstalling: $($_.Exception.Message)")
    exit 1
} finally {
    if ($lock) { $lock.Dispose() }
}
