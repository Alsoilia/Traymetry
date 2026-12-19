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

# The hosted runner runs as an administrator. Launch the widget test
# with the interactive user's limited token, and check both tokens in the test.
$observerScript = @'
$ErrorActionPreference = 'Stop'
$env:GITHUB_ACTIONS = 'true'
$log = Join-Path '{0}' 'observer.log'
$exitCode = 1
try {{
    & '{1}' -Executable '{2}' -ElevatedReceiverDirectory '{0}' *> $log
    $exitCode = 0
}} catch {{
    $_ | Out-String | Add-Content -LiteralPath $log
}} finally {{
    $exitCode | Set-Content -LiteralPath (Join-Path '{0}' 'exit-code')
}}
exit $exitCode
'@ -f $testDirectory.Replace("'", "''"), $testScript.Replace("'", "''"), $binary.Replace("'", "''")
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($observerScript))
$pwsh = (Get-Process -Id $PID).Path
$action = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -STA -WindowStyle Hidden -EncodedCommand $encoded"
$account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds 45)

$receiver = $null
$registered = $false
try {
    $receiver = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-STA', '-File', "`"$testScript`"", '-ReceiverDirectory', "`"$testDirectory`""
    )
    Register-ScheduledTask -TaskName $testName -Action $action -Principal $principal -Settings $settings | Out-Null
    $registered = $true
    Start-ScheduledTask -TaskName $testName

    $deadline = [DateTime]::UtcNow.AddSeconds(50)
    $resultPath = Join-Path $testDirectory 'exit-code'
    do {
        if ((Test-Path -LiteralPath $resultPath) -and (Get-ScheduledTask -TaskName $testName).State -ne 'Running') {
            Get-Content -LiteralPath (Join-Path $testDirectory 'observer.log')
            if ((Get-Content -LiteralPath $resultPath) -ne '0') { throw 'The elevated-window test failed.' }
            return
        }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "The limited test process did not complete. Task result $((Get-ScheduledTaskInfo -TaskName $testName).LastTaskResult)."
} finally {
    if ($registered) {
        Stop-ScheduledTask -TaskName $testName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $testName -Confirm:$false
    }
    if ($receiver -and !$receiver.HasExited) { $receiver.Kill() }
}
