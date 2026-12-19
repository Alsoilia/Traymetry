param([Parameter(Mandatory)][string]$Executable)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') {
    throw 'Run this elevated window test on a GitHub-hosted runner.'
}

$testName = 'TraymetryMenuTest-' + [Guid]::NewGuid().ToString('N')
$userTemp = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp'
$testDirectory = Join-Path $userTemp $testName
New-Item -ItemType Directory -Path $testDirectory | Out-Null
$testScript = Join-Path $testDirectory 'test-pinned-menu.ps1'
$binary = Join-Path $testDirectory 'Traymetry.exe'
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'test-pinned-menu.ps1') -Destination $testScript
Copy-Item -LiteralPath (Resolve-Path -LiteralPath $Executable).Path -Destination $binary

# The hosted runner has no split UAC token. Give the widget test a
# restricted medium-integrity token and keep the receiver at high integrity.
Add-Type -Path (Join-Path $PSScriptRoot 'RestrictedTestProcess.cs')
$observerScript = @'
$ErrorActionPreference = 'Stop'
$log = Join-Path '{0}' 'observer.log'
try {{
    'Medium-integrity test process started.' | Set-Content -LiteralPath $log
    & '{1}' -Executable '{2}' -ElevatedReceiverDirectory '{0}' *>> $log
    exit 0
}} catch {{
    $_ | Out-String | Add-Content -LiteralPath $log
    exit 1
}}
'@ -f $testDirectory.Replace("'", "''"), $testScript.Replace("'", "''"), $binary.Replace("'", "''")
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($observerScript))
$powershell = Join-Path $env:WINDIR 'System32/WindowsPowerShell/v1.0/powershell.exe'

$receiver = $null
$observer = $null
try {
    $receiver = Start-Process -FilePath $powershell -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-STA', '-File', "`"$testScript`"", '-ReceiverDirectory', "`"$testDirectory`""
    )
    $observer = [RestrictedTestProcess]::Start($powershell, "-NoProfile -STA -EncodedCommand $encoded", $testDirectory)
    $finished = $observer.WaitForExit(45000)
    $log = Join-Path $testDirectory 'observer.log'
    if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log }
    if (!$finished) { throw 'The elevated-window test timed out.' }
    if ($observer.ExitCode -ne 0) { throw ('The elevated-window test returned 0x{0:X8}.' -f $observer.ExitCode) }
} finally {
    if ($observer -and !$observer.HasExited) { $observer.Kill() }
    if ($receiver -and !$receiver.HasExited) { $receiver.Kill() }
}
