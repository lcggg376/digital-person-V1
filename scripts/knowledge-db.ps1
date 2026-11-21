param([ValidateSet('start','stop','status')][string]$Action = 'start')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$runtime = Join-Path $StudyCompanionRoot '.tools/knowledge-postgres'
$bin = Join-Path $runtime 'Library/bin'
$cluster = Join-Path $StudyCompanionRoot '.data/postgres'
$connectionFile = Join-Path $StudyCompanionRoot '.data/knowledge-connection.json'
$env:PATH = "$bin;$runtime;$env:PATH"
if (-not (Test-Path (Join-Path $bin 'pg_ctl.exe'))) { throw 'Run scripts/prepare-knowledge.ps1 first.' }
if ($Action -eq 'stop') {
    & (Join-Path $bin 'pg_ctl.exe') -D $cluster -m fast -w stop
    exit $LASTEXITCODE
}
if ($Action -eq 'status') {
    & (Join-Path $bin 'pg_ctl.exe') -D $cluster status
    exit $LASTEXITCODE
}
New-Item -ItemType Directory -Force (Join-Path $StudyCompanionRoot '.data') | Out-Null
if (-not (Test-Path (Join-Path $cluster 'PG_VERSION'))) {
    if (Test-Path $cluster) { throw 'Existing cluster path is not initialized; inspect it before retrying.' }
    $password = [Convert]::ToHexString([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $passwordFile = Join-Path $env:TEMP ('knowledge-db-' + [guid]::NewGuid() + '.txt')
    try {
        Set-Content -LiteralPath $passwordFile -Value $password -NoNewline
        & (Join-Path $bin 'initdb.exe') -D $cluster -U companion --auth=scram-sha-256 --encoding=UTF8 --locale=C --pwfile=$passwordFile
        if ($LASTEXITCODE -ne 0) { throw 'PostgreSQL initialization failed; original directory preserved.' }
        @{
            host='127.0.0.1'; port=55432; user='companion'; password=$password; dbname='learning_companion'
        } | ConvertTo-Json | Set-Content -LiteralPath $connectionFile
        Add-Content (Join-Path $cluster 'postgresql.conf') "`nlisten_addresses = '127.0.0.1'`nport = 55432`nshared_buffers = '64MB'`nmax_connections = 30`n"
    } finally {
        Remove-Item -LiteralPath $passwordFile -ErrorAction SilentlyContinue
    }
}
if (-not (Test-Path $connectionFile)) { throw 'Project connection file missing; do not recreate the cluster.' }
$connection = Get-Content $connectionFile -Raw | ConvertFrom-Json
& (Join-Path $bin 'pg_ctl.exe') -D $cluster status *> $null
if ($LASTEXITCODE -ne 0) {
    & (Join-Path $bin 'pg_ctl.exe') -D $cluster -l (Join-Path $StudyCompanionRoot '.data/postgres.log') -w start
    if ($LASTEXITCODE -ne 0) { throw 'Project database could not start. Check .data/postgres.log.' }
}
$previousPassword = $env:PGPASSWORD
try {
    $env:PGPASSWORD = $connection.password
    $exists = & (Join-Path $bin 'psql.exe') -h 127.0.0.1 -p 55432 -U companion -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname='learning_companion'"
    if ($LASTEXITCODE -ne 0) { throw 'Project database connection failed.' }
    if ($exists -ne '1') {
        & (Join-Path $bin 'createdb.exe') -h 127.0.0.1 -p 55432 -U companion learning_companion
        if ($LASTEXITCODE -ne 0) { throw 'Project database creation failed.' }
    }
    & (Join-Path $bin 'psql.exe') -h 127.0.0.1 -p 55432 -U companion -d learning_companion -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS vector;' -c 'SELECT version(), extversion FROM pg_extension WHERE extname=''vector'';'
    if ($LASTEXITCODE -ne 0) { throw 'pgvector validation failed.' }
} finally {
    $env:PGPASSWORD = $previousPassword
}
