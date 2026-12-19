param(
    [string]$Executable,
    [string]$ReceiverDirectory
)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') {
    throw 'Run this desktop-input test on a GitHub-hosted runner.'
}
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

if ($ReceiverDirectory) {
    $receiver = [Windows.Forms.Form]::new()
    $receiver.Text = 'Traymetry test click receiver'
    $receiver.StartPosition = 'Manual'
    $receiver.Bounds = [Drawing.Rectangle]::new(50, 180, 260, 180)
    $receiver.Add_Shown({
        $receiver.Activate()
        [IO.File]::WriteAllText((Join-Path $ReceiverDirectory 'ready'), '')
    })
    $receiver.Add_MouseDown({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [Windows.Forms.MouseButtons]::Left) {
            [IO.File]::WriteAllText((Join-Path $ReceiverDirectory 'clicked'), '')
        }
    })
    [Windows.Forms.Application]::Run($receiver)
    return
}

Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class MenuTestMouse
{
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")]
    public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, System.UIntPtr extra);
}
'@

function Wait-Until([scriptblock]$Condition, [string]$Failure) {
    $deadline = [DateTime]::UtcNow.AddSeconds(8)
    do {
        [Windows.Forms.Application]::DoEvents()
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 15
    } while ([DateTime]::UtcNow -lt $deadline)
    throw $Failure
}

$binary = (Resolve-Path -LiteralPath $Executable).Path
$assembly = [Reflection.Assembly]::LoadFrom($binary)
$formType = $assembly.GetType('Traymetry.MonitorForm', $true)
$instance = [Reflection.BindingFlags]'Instance,NonPublic'
$static = [Reflection.BindingFlags]'Static,NonPublic'
$formType.GetField('LayeredMode', $static).SetValue($null, $false)
$widget = [Activator]::CreateInstance($formType)
$receiverPath = Join-Path $env:RUNNER_TEMP ('traymetry-receiver-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $receiverPath | Out-Null
$other = $null
$savedCursor = [Windows.Forms.Cursor]::Position
try {
    $other = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
        '-NoProfile', '-STA', '-File', "`"$PSCommandPath`"", '-ReceiverDirectory', "`"$receiverPath`""
    )
    Wait-Until { Test-Path -LiteralPath (Join-Path $receiverPath 'ready') } 'Second application did not open'
    $null = $widget.Handle
    $formType.GetField('_pointerWatch', $instance).GetValue($widget).Stop()
    $formType.GetField('_pinned', $instance).SetValue($widget, $true)
    $formType.GetField('_backgroundless', $instance).SetValue($widget, $true)
    $menu = $widget.ContextMenuStrip
    $menu.Show([Drawing.Point]::new(380, 200))
    if (!$menu.Visible -or !$formType.GetField('_pinnedMenuInputRegistered', $instance).GetValue($widget)) {
        throw 'Pinned menu did not open with a registered raw-input receiver'
    }
    if (![MenuTestMouse]::SetCursorPos(120, 265)) { throw 'Could not move the runner cursor' }
    [MenuTestMouse]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    [MenuTestMouse]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Wait-Until { Test-Path -LiteralPath (Join-Path $receiverPath 'clicked') } 'The other process did not receive the click'
    Wait-Until { !$menu.Visible } 'Pinned backgroundless menu stayed open after a click in another process'
    if ($formType.GetField('_pinnedMenuInputRegistered', $instance).GetValue($widget)) {
        throw 'Mouse input stayed registered after the menu closed'
    }
    'A left click reached the other process and closed the pinned backgroundless menu.'
} finally {
    [Windows.Forms.Cursor]::Position = $savedCursor
    $widget.ContextMenuStrip.Close()
    [Windows.Forms.Application]::RemoveMessageFilter($widget)
    $widget.Dispose()
    if ($other -and !$other.HasExited) { $other.Kill() }
}
