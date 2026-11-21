param([ValidateSet('backup','restore')][string]$Action = 'backup', [string]$Source)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
Push-Location (Join-Path $StudyCompanionRoot 'digital-backend')
try {
    $arguments = @('-m', 'app.knowledge.backup', $Action)
    if ($Source) { $arguments += @('--source', $Source) }
    & .venv/Scripts/python.exe @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Knowledge backup operation failed.' }
} finally { Pop-Location }
