param(
    [ValidateRange(1, 65535)][int]$Port = 3000,
    [ValidateSet('127.0.0.1', 'localhost')][string]$OriginHost = '127.0.0.1'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')

$artifacts = @(
    'digital-client/build/web/index.html',
    'digital-client/build/web/sqlite3.wasm',
    'digital-client/build/web/drift_worker.js',
    'digital-admin/dist/index.html',
    'digital-admin/dist/conversation_bridge.dart.js'
)
foreach ($artifact in $artifacts) {
    if (-not (Test-Path -LiteralPath (Join-Path $StudyCompanionRoot $artifact) -PathType Leaf)) {
        throw "缺少 $artifact。请先运行 scripts/build-admin-release.ps1"
    }
}

$previousReleaseOrigin = $env:DIGITAL_RELEASE_ORIGIN
$env:DIGITAL_RELEASE_ORIGIN = "http://${OriginHost}:$Port"
Write-Host "学习端 $env:DIGITAL_RELEASE_ORIGIN/"
Write-Host "管理后台 $env:DIGITAL_RELEASE_ORIGIN/admin/"
Push-Location (Join-Path $StudyCompanionRoot 'digital-backend')
try {
    & '.\.venv\Scripts\python.exe' -m uvicorn app.main:app --host 127.0.0.1 --port $Port --workers 1 --no-proxy-headers
    if ($LASTEXITCODE -ne 0) { throw '本机发布服务退出' }
} finally {
    Pop-Location
    $env:DIGITAL_RELEASE_ORIGIN = $previousReleaseOrigin
}
