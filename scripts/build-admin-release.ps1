$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')

Push-Location (Join-Path $StudyCompanionRoot 'digital-client')
try {
    & (Join-Path $PSScriptRoot 'flutter.ps1') build web --no-web-resources-cdn --dart-define=API_URL=same-origin
    if ($LASTEXITCODE -ne 0) { throw '构建同站点学习端失败' }
    $dart = Join-Path $StudyCompanionRoot '.tools/flutter/bin/cache/dart-sdk/bin/dart.exe'
    $bridgeCache = Join-Path $StudyCompanionRoot '.cache/admin-conversation-build'
    New-Item -ItemType Directory -Force -Path $bridgeCache | Out-Null
    $bridge = Join-Path $bridgeCache 'conversation_bridge.dart.js'
    & $dart compile js -O2 -o $bridge 'lib/admin_conversation_bridge.dart'
    if ($LASTEXITCODE -ne 0) { throw '构建会话只读接口失败' }
} finally {
    Pop-Location
}

Push-Location (Join-Path $StudyCompanionRoot 'digital-admin')
try {
    $public = Join-Path (Get-Location) 'public'
    New-Item -ItemType Directory -Force -Path $public | Out-Null
    Copy-Item -LiteralPath $bridge -Destination (Join-Path $public 'conversation_bridge.dart.js')
    & pnpm install --frozen-lockfile --ignore-scripts --store-dir ../.cache/pnpm-store
    if ($LASTEXITCODE -ne 0) { throw '安装管理后台依赖失败' }
    & pnpm run build
    if ($LASTEXITCODE -ne 0) { throw '构建管理后台失败' }
} finally {
    Pop-Location
}
