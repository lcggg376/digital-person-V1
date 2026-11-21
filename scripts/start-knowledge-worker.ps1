$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
Set-Location (Join-Path $StudyCompanionRoot 'digital-backend')
& '.\.venv\Scripts\python.exe' -m app.knowledge.worker
exit $LASTEXITCODE
