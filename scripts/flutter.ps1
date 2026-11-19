# Keep Flutter's -d/-v flags out of PowerShell's common-parameter binding.
[string[]]$FlutterArgs = $args
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'dev-env.ps1')
$flutterCommand = Join-Path $StudyCompanionRoot '.tools/flutter/bin/flutter.bat'
if (-not (Test-Path -LiteralPath $flutterCommand)) { throw 'Prepare the project Flutter SDK first.' }
$previousFlutterAppData = $env:APPDATA
$previousFlutterCI = $env:CI
try {
    # Flutter on Windows stores configuration under APPDATA. Scope the override
    # to this command, leaving the user's actual profile and other tools alone.
    $env:APPDATA = Join-Path $StudyCompanionRoot '.cache/flutter-config'
    $env:CI = 'true'
    New-Item -ItemType Directory -Force $env:APPDATA | Out-Null
    & $flutterCommand @FlutterArgs
    $flutterExitCode = $LASTEXITCODE
} finally {
    $env:APPDATA = $previousFlutterAppData
    $env:CI = $previousFlutterCI
}
exit $flutterExitCode
