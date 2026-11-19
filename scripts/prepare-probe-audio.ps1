$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$demoFixtureDir = Join-Path $StudyCompanionRoot '.cache/demo-fixtures'
New-Item -ItemType Directory -Force $demoFixtureDir | Out-Null
$demoSpeech = New-Object -ComObject SAPI.SpVoice
$demoChinese = @($demoSpeech.GetVoices() | Where-Object { $_.GetDescription() -like '*Huihui*' })
if ($demoChinese.Count -eq 0) { throw 'This probe requires the installed Microsoft Huihui Chinese voice.' }
$demoSpeech.Voice = $demoChinese[0]
$demoSpeech.Rate = 0
$demoOutput = New-Object -ComObject SAPI.SpFileStream
$demoOutput.Format.Type = 18 # PCM16, mono, 16 kHz
try {
    $demoOutput.Open((Join-Path $demoFixtureDir 'zh.wav'), 3, $false)
    $demoSpeech.AudioOutputStream = $demoOutput
    $demoSpeech.Speak('你好小七，我叫小林，正在学习中文，请给我一个简单的练习。') | Out-Null
} finally { $demoOutput.Close() }
Write-Output 'Prepared local Chinese TTS fixture (.cache/demo-fixtures/zh.wav); this is not MiMo output.'
