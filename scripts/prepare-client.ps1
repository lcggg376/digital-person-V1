$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$demoPython = Join-Path $StudyCompanionRoot 'digital-backend/.venv/Scripts/python.exe'
if (-not (Test-Path -LiteralPath $demoPython)) { throw 'Prepare digital-backend/.venv using its README first.' }
& (Join-Path $PSScriptRoot 'prepare-demo.ps1')
& $demoPython (Join-Path $PSScriptRoot 'prepare-avatar.py')
if ($LASTEXITCODE -ne 0) { throw 'Avatar preparation failed.' }
& (Join-Path $PSScriptRoot 'prepare-voice.ps1')
$demoPackageDir = Join-Path $StudyCompanionRoot '.cache/packages'
New-Item -ItemType Directory -Force $demoPackageDir | Out-Null
$demoPluginArchive = Join-Path $demoPackageDir 'live2d_flutter.tar.gz'
if (-not (Test-Path -LiteralPath $demoPluginArchive)) {
    Invoke-WebRequest 'https://pub.dev/api/archives/live2d_flutter-1.0.3.tar.gz' -OutFile $demoPluginArchive
}
& $demoPython (Join-Path $PSScriptRoot 'prepare-live2d.py')
if ($LASTEXITCODE -ne 0) { throw 'Live2D preparation failed.' }
Push-Location (Join-Path $StudyCompanionRoot '.tools/live2d_flutter/web_runtime')
try {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'live2d-web.bun.lock') -Destination 'bun.lock'
    bun install --frozen-lockfile
    if ($LASTEXITCODE -ne 0) { throw 'Live2D build dependency install failed.' }
    bun run build
    if ($LASTEXITCODE -ne 0) { throw 'Live2D Web runtime build failed.' }
} finally { Pop-Location }
Push-Location (Join-Path $StudyCompanionRoot 'digital-client')
try {
    & (Join-Path $PSScriptRoot 'flutter.ps1') pub get
    if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency install failed.' }
} finally { Pop-Location }
