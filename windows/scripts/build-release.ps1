# Builds Clinqy for Windows as a ZIP and a standalone Inno Setup installer.
#   ClinqyApp.exe, clinqy.exe, extension\ (the browser extension, shared with the Mac app), Install Clinqy.bat
#   (double-click to install), install.ps1, Uninstall Clinqy.bat, uninstall.ps1, env.example and README.md.
# Usage (from anywhere):  powershell -ExecutionPolicy Bypass -File windows\scripts\build-release.ps1

$ErrorActionPreference = 'Stop'
$windows = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent $windows
$dist = Join-Path $windows 'dist'
$exe = Join-Path $dist 'Clinqy-windows-x64.exe'
$zip = Join-Path $dist 'Clinqy-windows-x64.zip'
$version = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $windows 'Cargo.toml')), '(?m)^version\s*=\s*"(\d+\.\d+\.\d+)"').Groups[1].Value
if (!$version) { throw 'Could not read the Windows workspace version from Cargo.toml.' }
foreach ($old in $exe, "$exe.sha256", "$zip.sha256") {
    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force }
}

Push-Location $windows
try {
    $cargo = (Get-Command cargo.exe -CommandType Application -ErrorAction SilentlyContinue).Source
    if (!$cargo) { throw 'Cargo was not found. Install the x86_64-pc-windows-msvc Rust toolchain and put Cargo on PATH.' }
    & $cargo build --release --locked --target x86_64-pc-windows-msvc
    if ($LASTEXITCODE -ne 0) { throw "cargo build failed" }
} finally { Pop-Location }

$stage = Join-Path $dist 'Clinqy'
if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($stage)) -ne $dist) { throw 'Unexpected release staging path.' }
if (Test-Path -LiteralPath $stage) {
    if ((Get-Item -LiteralPath $stage -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "The release staging folder is redirected: $stage"
    }
    Remove-Item -LiteralPath $stage -Recurse -Force
}
New-Item -ItemType Directory -Force $stage | Out-Null

$release = Join-Path $windows 'target\x86_64-pc-windows-msvc\release'
Copy-Item (Join-Path $release 'ClinqyApp.exe') $stage
Copy-Item (Join-Path $release 'clinqy.exe') $stage
Copy-Item -Recurse (Join-Path $repo 'extension') (Join-Path $stage 'extension')
Copy-Item (Join-Path $PSScriptRoot 'install.ps1') $stage
Copy-Item (Join-Path $PSScriptRoot 'uninstall.ps1') $stage
Copy-Item (Join-Path $PSScriptRoot 'Install Clinqy.bat') $stage
Copy-Item (Join-Path $PSScriptRoot 'Uninstall Clinqy.bat') $stage
Copy-Item (Join-Path $windows 'env.windows.example') (Join-Path $stage 'env.example')
Copy-Item (Join-Path $windows 'README.md') $stage

if (Test-Path $zip) { Remove-Item -Force $zip }
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip
$size = [math]::Round((Get-Item $zip).Length / 1MB, 1)
Write-Host "Built $zip ($size MB)"

function Write-Checksum($file) {
    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $([IO.Path]::GetFileName($file))" | Set-Content -LiteralPath "$file.sha256" -Encoding ASCII
}
Write-Checksum $zip

$compiler = (Get-Command ISCC.exe -CommandType Application -ErrorAction SilentlyContinue).Source
if (!$compiler -and ${env:ProgramFiles(x86)}) {
    $compiler = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'
}
if (!$compiler -or !(Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw 'The ZIP is ready. Install Inno Setup 6.7.4 and put ISCC.exe on PATH to build the EXE.'
}
try {
    & $compiler "/O$dist" "/DClinqyVersion=$version" (Join-Path $windows 'installer\Clinqy.iss')
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $exe -PathType Leaf)) {
        throw 'Inno Setup failed to produce the installer. The ZIP is ready.'
    }
    Write-Checksum $exe
} catch {
    foreach ($partial in $exe, "$exe.sha256") {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
    }
    throw
}
Write-Host "Built $exe"
