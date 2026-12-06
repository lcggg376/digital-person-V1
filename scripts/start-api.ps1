param([int]$Port = 8000, [int]$WebPort = 3000)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
& (Join-Path $PSScriptRoot 'prepare-demo.ps1')
Set-Location (Join-Path $StudyCompanionRoot 'digital-backend')
# Local development client origin. This does not expose the API publicly.
if (-not $env:DIGITAL_CORS_ORIGINS) {
    $env:DIGITAL_CORS_ORIGINS = @("http://localhost:$WebPort", "http://127.0.0.1:$WebPort") | ConvertTo-Json -Compress
}
$env:DIGITAL_ADMIN_API_ORIGIN = "http://127.0.0.1:$Port"
& '.\.venv\Scripts\python.exe' -m uvicorn app.main:app --host 127.0.0.1 --port $Port --workers 1
