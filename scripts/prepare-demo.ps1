$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$demoEnv = Join-Path $StudyCompanionRoot 'digital-backend/.env'
if (-not (Test-Path -LiteralPath $demoEnv)) {
    Copy-Item -LiteralPath (Join-Path $StudyCompanionRoot 'digital-backend/.env.example') -Destination $demoEnv
    Write-Output 'Created digital-backend/.env. Fill DIGITAL_MIMO_API_KEY and DIGITAL_DEEPSEEK_API_KEY locally for the model features you use.'
} else {
    Write-Output 'Kept existing digital-backend/.env unchanged.'
}
