param(
    [string]$Executable,
    [string]$ReceiverDirectory,
    [string]$ElevatedReceiverDirectory
)

$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') {
    throw 'Run this desktop-input test on a GitHub-hosted runner.'
}
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class MenuTestMouse
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Bounds { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")]
    public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, System.UIntPtr extra);
    [DllImport("user32.dll")]
    private static extern System.IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(System.IntPtr window, out uint pid);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", ExactSpelling = true)]
    private static extern int GetWindowLong(System.IntPtr window, int index);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool ShowWindowAsync(System.IntPtr window, int command);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsWindowVisible(System.IntPtr window);
    [DllImport("user32.dll")]
    public static extern System.IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SetForegroundWindow(System.IntPtr window);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetWindowRect(System.IntPtr window, out Bounds bounds);
    public static uint ProcessAt(int x, int y)
    {
        uint pid;
        GetWindowThreadProcessId(WindowFromPoint(new Point { X = x, Y = y }), out pid);
        return pid;
    }
    public static bool IsClickThrough(System.IntPtr window)
    {
        return (GetWindowLong(window, -20) & 0x20) != 0;
    }
}
'@

function Get-IntegrityLevel {
    $label = whoami.exe /groups /fo csv /nh | Select-String 'S-1-16-(\d+)'
    if (!$label) { throw 'Could not determine Windows integrity level' }
    return [int]$label.Matches[0].Groups[1].Value
}

if ($ReceiverDirectory) {
    $receiver = [Windows.Forms.Form]::new()
    $receiver.Text = 'Traymetry test click receiver'
    $receiver.StartPosition = 'Manual'
    $receiver.Bounds = [Drawing.Rectangle]::new(50, 180, 260, 180)
    $receiver.TopMost = $true
    $receiver.Add_Shown({
        $null = [MenuTestMouse]::ShowWindowAsync($receiver.Handle, 5)
        $statePath = Join-Path $ReceiverDirectory 'state'
        [IO.File]::WriteAllLines($statePath, [string[]]@($receiver.Handle.ToInt64(), $PID, (Get-IntegrityLevel)))
        [IO.File]::Move($statePath, (Join-Path $ReceiverDirectory 'ready'))
    })
    $receiver.Add_MouseDown({
        param($sender, $eventArgs)
        if ($eventArgs.Button -eq [Windows.Forms.MouseButtons]::Left) {
            [IO.File]::AppendAllText((Join-Path $ReceiverDirectory 'clicks'), 'click' + [Environment]::NewLine)
        }
    })
    [Windows.Forms.Application]::Run($receiver)
    return
}

function Wait-Until([scriptblock]$Condition, [string]$Failure) {
    $deadline = [DateTime]::UtcNow.AddSeconds(8)
    do {
        [Windows.Forms.Application]::DoEvents()
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 15
    } while ([DateTime]::UtcNow -lt $deadline)
    throw $Failure
}

function Click-At([int]$X, [int]$Y) {
    if (![MenuTestMouse]::SetCursorPos($X, $Y)) { throw 'Could not move the runner cursor' }
    [MenuTestMouse]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    [MenuTestMouse]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
}

$binary = (Resolve-Path -LiteralPath $Executable).Path
$assembly = [Reflection.Assembly]::LoadFrom($binary)
$formType = $assembly.GetType('Traymetry.MonitorForm', $true)
$instance = [Reflection.BindingFlags]'Instance,NonPublic'
$static = [Reflection.BindingFlags]'Static,NonPublic'
$formType.GetField('LayeredMode', $static).SetValue($null, $false)
$widget = [Activator]::CreateInstance($formType)
$receiverPath = $ElevatedReceiverDirectory
$other = $null
$origin = $null
$savedCursor = [Windows.Forms.Cursor]::Position
try {
    if (!$ElevatedReceiverDirectory) {
        $receiverPath = Join-Path $env:RUNNER_TEMP ('traymetry-receiver-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $receiverPath | Out-Null
        $other = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @(
            '-NoProfile', '-STA', '-File', "`"$PSCommandPath`"", '-ReceiverDirectory', "`"$receiverPath`""
        )
    }
    Wait-Until { Test-Path -LiteralPath (Join-Path $receiverPath 'ready') } 'Second application did not open'
    $handleValue, $receiverPid, $receiverIntegrity = Get-Content -LiteralPath (Join-Path $receiverPath 'ready')
    $receiverHandle = [IntPtr][long]$handleValue
    Wait-Until { [MenuTestMouse]::IsWindowVisible($receiverHandle) } 'Receiver window remained hidden'
    $bounds = [MenuTestMouse+Bounds]::new()
    if (![MenuTestMouse]::GetWindowRect($receiverHandle, [ref]$bounds)) { throw 'No receiver bounds' }
    $clickX = [int](($bounds.Left + $bounds.Right) / 2)
    $clickY = [int](($bounds.Top + $bounds.Bottom) / 2)
    $clicks = Join-Path $receiverPath 'clicks'
    if ([MenuTestMouse]::ProcessAt($clickX, $clickY) -ne [int]$receiverPid) {
        $targetProcess = [MenuTestMouse]::ProcessAt($clickX, $clickY)
        throw "Test point ($clickX,$clickY) belongs to PID $targetProcess. Expected PID $receiverPid."
    }
    $null = $widget.Handle
    $pointerWatch = $formType.GetField('_pointerWatch', $instance).GetValue($widget)
    $pointerWatch.Stop()
    $rawInput = $formType.GetField('_pinnedMenuInputRegistered', $instance)
    $formType.GetField('_pinned', $instance).SetValue($widget, $true)
    $formType.GetField('_backgroundless', $instance).SetValue($widget, $true)
    $null = $formType.GetMethod('SyncPinnedClickThrough', $instance).Invoke($widget, @())
    if (![MenuTestMouse]::IsClickThrough($widget.Handle)) { throw 'The pinned window is not click-through' }
    $menu = $widget.ContextMenuStrip
    if ($ElevatedReceiverDirectory) {
        $observerIntegrity = Get-IntegrityLevel
        if ($observerIntegrity -lt 8192 -or $observerIntegrity -ge 12288 -or [int]$receiverIntegrity -lt 12288) {
            throw "Expected a medium-integrity widget and elevated receiver. Got $observerIntegrity and $receiverIntegrity."
        }
        "Verified the integrity levels of the widget ($observerIntegrity) and elevated receiver ($receiverIntegrity)."
    } else {
        Click-At $clickX $clickY
        Wait-Until { Test-Path -LiteralPath $clicks } 'The runner did not deliver the control click to the second process'
        $menu.Show([Drawing.Point]::new(380, 200))
        if (!$menu.Visible -or !$rawInput.GetValue($widget)) {
            throw 'Pinned menu did not open with a registered raw-input receiver'
        }
        if ([MenuTestMouse]::ProcessAt($clickX, $clickY) -ne [int]$receiverPid) {
            throw 'The pinned menu covered the test point'
        }
        Click-At $clickX $clickY
        Wait-Until { !$menu.Visible } 'Pinned backgroundless menu stayed open after a click in another process'
        if ($rawInput.GetValue($widget)) {
            throw 'Mouse input stayed registered after the menu closed'
        }
        $previousClicks = @(Get-Content -LiteralPath $clicks).Count
        Click-At $clickX $clickY
        Wait-Until { @(Get-Content -LiteralPath $clicks).Count -gt $previousClicks } 'The other process stopped receiving clicks after dismissal'
        'The pinned backgroundless menu closed on a click outside it, over another process.'
    }

    $origin = [Windows.Forms.Form]::new()
    $origin.Text = 'Traymetry test starting window'
    $origin.StartPosition = 'Manual'
    $origin.Bounds = [Drawing.Rectangle]::new(50, 30, 260, 125)
    $origin.TopMost = $true
    $origin.Show()
    Click-At 160 100
    Wait-Until { [MenuTestMouse]::GetForegroundWindow() -eq $origin.Handle } 'The starting window never received focus'

    $pointerWatch.Start()
    $menu.Show([Drawing.Point]::new(380, 200))
    [Windows.Forms.Application]::DoEvents()
    if (!$menu.Visible) { throw 'The menu did not stay open before switching applications' }
    $submenu = $formType.GetField('_headerMenu', $instance).GetValue($widget)
    $submenu.ShowDropDown()
    $menu.Close([Windows.Forms.ToolStripDropDownCloseReason]::AppFocusChange)
    [Windows.Forms.Application]::DoEvents()
    if (!$menu.Visible -or !$submenu.DropDown.Visible) {
        throw 'The menu closed during an internal focus change'
    }
    if ([MenuTestMouse]::GetForegroundWindow() -eq $receiverHandle) {
        throw 'The receiver already had focus before the switch'
    }
    $previousClicks = @(Get-Content -LiteralPath $clicks -ErrorAction SilentlyContinue).Count
    $null = [MenuTestMouse]::SetForegroundWindow($receiverHandle)
    Wait-Until { [MenuTestMouse]::GetForegroundWindow() -eq $receiverHandle } 'Could not switch focus to the other process'
    'Switched foreground to another process while testing the open menu.'
    Wait-Until { !$menu.Visible } 'The pinned menu stayed open after a foreground switch without an outside click'
    if ($submenu.DropDown.Visible) { throw 'A submenu stayed open after the foreground switch' }
    if (@(Get-Content -LiteralPath $clicks -ErrorAction SilentlyContinue).Count -ne $previousClicks) {
        throw 'A mouse click was delivered during the focus-only test'
    }
    if ($rawInput.GetValue($widget)) {
        throw 'Mouse input stayed registered after the foreground switch closed the menu'
    }
    if (![MenuTestMouse]::IsClickThrough($widget.Handle)) { throw 'Closing the menu made the pinned widget clickable' }
    'The pinned backgroundless menu closed after switching applications without clicking.'
} finally {
    [Windows.Forms.Cursor]::Position = $savedCursor
    $widget.ContextMenuStrip.Close()
    [Windows.Forms.Application]::RemoveMessageFilter($widget)
    $widget.Dispose()
    if ($origin) { $origin.Dispose() }
    if ($other -and !$other.HasExited) { $other.Kill() }
}
