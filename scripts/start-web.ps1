$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
Set-Location (Join-Path $StudyCompanionRoot 'digital-client')
& (Join-Path $PSScriptRoot 'flutter.ps1') run -d web-server --web-hostname 127.0.0.1 --web-port 3000 --web-header=Cross-Origin-Opener-Policy=same-origin --web-header=Cross-Origin-Embedder-Policy=credentialless --dart-define=API_URL=http://127.0.0.1:8000
