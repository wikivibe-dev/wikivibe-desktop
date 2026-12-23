#Requires -Version 5.1
# The GUI smoke test opens real windows. Run in an interactive Windows session.
$ErrorActionPreference = 'Stop'

function Invoke-Checked {
    param([string]$Tool, [string[]]$Arguments)
    & $Tool @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "$Tool $Arguments failed with exit code $code" }
}

Push-Location -LiteralPath $PSScriptRoot
try {
    # Match the packaged runner, not a Node shim on PATH.
    $node = Join-Path $env:ProgramFiles 'nodejs\node.exe'
    if ((Get-Item -LiteralPath $node).VersionInfo.FileMajorPart -lt 22) {
        throw 'Install Node.js 22 or later in Program Files to run the adapter checks.'
    }
    $graph = Invoke-Checked cargo @('tree', '--locked', '--prefix', 'none', '--format', '{p}')
    if ($graph -match '^(tauri|electron|wry)(-| )') { throw 'Unexpected desktop framework' }
    Invoke-Checked cargo @('fmt', '--check')
    foreach ($file in Get-ChildItem -LiteralPath ui -Filter '*.js' -File) {
        Invoke-Checked $node @('--check', $file.FullName)
    }
    Invoke-Checked cargo @('test', '--locked')
    # Each smoke test needs its own process and temporary profile.
    foreach ($case in 'agents::tests::packaged_runner_round_trip', 'lifecycle::widget_survives_client_close') {
        $result = Invoke-Checked cargo @('test', '--locked', $case, '--', '--ignored', '--exact', '--test-threads=1')
        $result
        if (-not ($result -match '^test result: ok\. 1 passed;')) { throw "Did not run $case" }
    }
    Invoke-Checked $node @('--test', '../Tests/NativeAgentModels.test.mjs')
    Invoke-Checked cargo @('build', '--release', '--locked')
} finally {
    Pop-Location
}
