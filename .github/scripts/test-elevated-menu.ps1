param([Parameter(Mandatory)][string]$Executable)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') {
    throw 'Run this elevated window test on a GitHub-hosted runner.'
}

$binary = (Resolve-Path -LiteralPath $Executable).Path
$testScript = Join-Path $PSScriptRoot 'test-pinned-menu.ps1'
$testName = 'TraymetryMenuTest-' + [Guid]::NewGuid().ToString('N')
$testDirectory = Join-Path $env:RUNNER_TEMP $testName
New-Item -ItemType Directory -Path $testDirectory | Out-Null

# The hosted runner has no split UAC token. Give the widget test a
# restricted medium-integrity token and keep the receiver at high integrity.
Add-Type -Path (Join-Path $PSScriptRoot 'RestrictedTestProcess.cs')
$observerScript = @'
$ErrorActionPreference = 'Stop'
$log = Join-Path '{0}' 'observer.log'
try {{
    & '{1}' -Executable '{2}' -ElevatedReceiverDirectory '{0}' *> $log
    exit 0
}} catch {{
    $_ | Out-String | Add-Content -LiteralPath $log
    exit 1
}}
'@ -f $testDirectory.Replace("'", "''"), $testScript.Replace("'", "''"), $binary.Replace("'", "''")
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($observerScript))
$pwsh = (Get-Process -Id $PID).Path

$receiver = $null
$observer = $null
try {
    $receiver = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-STA', '-File', "`"$testScript`"", '-ReceiverDirectory', "`"$testDirectory`""
    )
    $observer = [RestrictedTestProcess]::Start($pwsh, "-NoProfile -STA -EncodedCommand $encoded")
    $finished = $observer.WaitForExit(45000)
    $log = Join-Path $testDirectory 'observer.log'
    if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log }
    if (!$finished -or $observer.ExitCode -ne 0) { throw 'The elevated-window test failed.' }
} finally {
    if ($observer -and !$observer.HasExited) { $observer.Kill() }
    if ($receiver -and !$receiver.HasExited) { $receiver.Kill() }
}
