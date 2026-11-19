# Dot-source from the project: . .\scripts\dev-env.ps1
$StudyCompanionRoot = Split-Path -Parent $PSScriptRoot
$StudyCompanionTools = 'G:\AGI\.agent-tools'
$env:GSTACK_STATE_ROOT = Join-Path $StudyCompanionRoot '.gstack'
$env:GBRAIN_HOME = $StudyCompanionRoot
$env:NM_HOME = Join-Path $StudyCompanionRoot '.no-mistakes'
$env:XDG_CONFIG_HOME = Join-Path $StudyCompanionRoot '.cache\config'
$env:XDG_DATA_HOME = Join-Path $StudyCompanionRoot '.cache\data'
$env:XDG_CACHE_HOME = Join-Path $StudyCompanionRoot '.cache'
$env:BUN_INSTALL_CACHE_DIR = Join-Path $StudyCompanionRoot '.cache\bun'
$env:PLAYWRIGHT_BROWSERS_PATH = Join-Path $StudyCompanionRoot '.cache\browsers'
$env:npm_config_cache = Join-Path $StudyCompanionRoot '.cache\npm'
$env:PIP_CACHE_DIR = Join-Path $StudyCompanionRoot '.cache\pip'
$env:GH_CONFIG_DIR = Join-Path $StudyCompanionTools 'gh-config'
$env:LJ_SKILLS_STATE_DIR = Join-Path $StudyCompanionRoot '.lj-skills'
$env:LJ_PROJECTS_DIR = $StudyCompanionRoot
$env:TEMP = Join-Path $StudyCompanionRoot '.cache\tmp'
$env:TMP = $env:TEMP
$env:OPENSPEC_TELEMETRY = '0'
$env:DO_NOT_TRACK = '1'
$env:NO_MISTAKES_TELEMETRY = '0'
$env:NO_MISTAKES_UPDATE_CHECK = '0'
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8 = '1'
$env:PUB_CACHE = Join-Path $StudyCompanionRoot '.cache\pub'
$env:GRADLE_USER_HOME = Join-Path $StudyCompanionRoot '.cache\gradle'
$env:ANDROID_USER_HOME = Join-Path $StudyCompanionRoot '.cache\android-user'
$env:ANDROID_HOME = Join-Path $StudyCompanionRoot '.tools\android-sdk'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$demoExistingJdk = 'E:\pycharm\install\PyCharm Community Edition 2024.2.2\jbr'
if (Test-Path -LiteralPath (Join-Path $demoExistingJdk 'bin/java.exe')) {
    $env:JAVA_HOME = $demoExistingJdk
}
$studyToolPaths = @(
    (Join-Path $StudyCompanionRoot '.tools\flutter\bin'),
    (Join-Path $StudyCompanionRoot '.tools\android-sdk\platform-tools'),
    (Join-Path $StudyCompanionTools 'bin'),
    (Join-Path $StudyCompanionTools 'msys\usr\bin')
)
if ($env:JAVA_HOME) { $studyToolPaths = @((Join-Path $env:JAVA_HOME 'bin')) + $studyToolPaths }
$env:PATH = ($studyToolPaths -join ';') + ';' + $env:PATH
New-Item -ItemType Directory -Force $env:TEMP | Out-Null
