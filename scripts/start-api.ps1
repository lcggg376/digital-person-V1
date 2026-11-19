param([int]$Port = 8000)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
& (Join-Path $PSScriptRoot 'prepare-demo.ps1')
Set-Location (Join-Path $StudyCompanionRoot 'digital-backend')
# Fixed local development client port. This does not expose the API publicly.
if (-not $env:DIGITAL_CORS_ORIGINS) {
    $env:DIGITAL_CORS_ORIGINS = '["http://localhost:3000","http://127.0.0.1:3000"]'
}
& '.\.venv\Scripts\python.exe' -m uvicorn app.main:app --host 127.0.0.1 --port $Port
