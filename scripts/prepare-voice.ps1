$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$voiceModelDir = Join-Path $StudyCompanionRoot 'digital-backend/runtime'
New-Item -ItemType Directory -Force $voiceModelDir | Out-Null
$voiceModelFile = Join-Path $voiceModelDir 'silero_vad.onnx'
if (-not (Test-Path -LiteralPath $voiceModelFile)) {
    $voiceDownloadFile = Join-Path $voiceModelDir 'silero_vad.onnx.download'
    Invoke-WebRequest 'https://raw.githubusercontent.com/snakers4/silero-vad/bfdc0193023f121ea5b3cc7b176dbed570a68a59/src/silero_vad/data/silero_vad.onnx' -OutFile $voiceDownloadFile
    if ((Get-FileHash -LiteralPath $voiceDownloadFile -Algorithm SHA256).Hash -ne '1A153A22F4509E292A94E67D6F9B85E8DEB25B4988682B7E174C65279D8788E3') { throw 'Unexpected Silero model checksum.' }
    Move-Item -LiteralPath $voiceDownloadFile -Destination $voiceModelFile
}
if ((Get-FileHash -LiteralPath $voiceModelFile -Algorithm SHA256).Hash -ne '1A153A22F4509E292A94E67D6F9B85E8DEB25B4988682B7E174C65279D8788E3') { throw 'Unexpected Silero model checksum.' }
Get-FileHash -LiteralPath $voiceModelFile -Algorithm SHA256
