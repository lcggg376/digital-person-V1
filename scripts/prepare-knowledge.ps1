param([string]$CondaExecutable = 'G:/anaconda/Scripts/conda.exe')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$packages = Get-Content (Join-Path $StudyCompanionRoot 'digital-backend/knowledge-runtime-lock.json') -Raw | ConvertFrom-Json
$cache = Join-Path $StudyCompanionRoot '.cache/knowledge-packages'
$runtime = Join-Path $StudyCompanionRoot '.tools/knowledge-postgres'
$installed = Test-Path (Join-Path $runtime 'Library/bin/postgres.exe')
if ((Test-Path $runtime) -and -not $installed) { throw 'Partial runtime exists; inspect it before preparing again.' }
New-Item -ItemType Directory -Force $cache | Out-Null
$explicit = @('@EXPLICIT')
foreach ($package in $packages) {
    if ($installed) {
        $recordPath = Join-Path $runtime ('conda-meta/' + [IO.Path]::GetFileNameWithoutExtension($package.file) + '.json')
        if (-not (Test-Path $recordPath)) { throw "Installed runtime differs from lock: $($package.name)" }
        $record = Get-Content $recordPath -Raw | ConvertFrom-Json
        if ($record.sha256 -ne $package.sha256) { throw "Installed package checksum record differs: $($package.name)" }
        continue
    }
    $file = Join-Path $cache $package.file
    if (-not (Test-Path $file) -or (Get-FileHash $file -Algorithm SHA256).Hash -ne $package.sha256) {
        Invoke-WebRequest $package.url -OutFile $file -TimeoutSec 240
    }
    if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $package.sha256) { throw "Checksum mismatch: $($package.name)" }
    $explicit += ([uri]$file).AbsoluteUri
}
$explicitFile = Join-Path $cache 'explicit.txt'
$explicit | Set-Content $explicitFile
$env:CONDA_PKGS_DIRS = Join-Path $StudyCompanionRoot '.cache/conda/pkgs'
if (-not $installed) {
    & $CondaExecutable create --yes --offline --prefix $runtime --file $explicitFile --no-default-packages
    if ($LASTEXITCODE -ne 0) { throw 'Project PostgreSQL package installation failed.' }
}
$model = Join-Path $StudyCompanionRoot '.cache/embeddings/bge-small-zh-v1.5'
New-Item -ItemType Directory -Force $model | Out-Null
$revision = '75c43b069aac4d136ba6bc1122f995fedcfd2781'
$modelFiles = @{
    'onnx/model_quantized.onnx'='15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc'
    'tokenizer.json'='48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26'
}
foreach ($entry in $modelFiles.GetEnumerator()) {
    $file = Join-Path $model ([IO.Path]::GetFileName($entry.Key))
    if (-not (Test-Path $file) -or (Get-FileHash $file -Algorithm SHA256).Hash -ne $entry.Value) {
        Invoke-WebRequest "https://huggingface.co/Xenova/bge-small-zh-v1.5/resolve/$revision/$($entry.Key)" -OutFile $file -TimeoutSec 240
    }
    if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $entry.Value) { throw 'Model checksum mismatch.' }
}
Write-Output 'Project database runtime and local model are ready. Run scripts/knowledge-db.ps1.'
