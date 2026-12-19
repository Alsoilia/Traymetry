using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class RestrictedTestProcess
{
    private const uint DisableMaxPrivilege = 1;
    private const uint GroupIntegrity = 0x20;
    private const int TokenIntegrityLevel = 25;
    private const uint CreateNoWindow = 0x08000000;

    public static uint Run(string executable, string arguments, string workingDirectory)
    {
        using (WindowsIdentity identity = WindowsIdentity.GetCurrent(TokenAccessLevels.MaximumAllowed))
        {
            SecurityIdentifier administrators = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
            byte[] adminSid = new byte[administrators.BinaryLength];
            administrators.GetBinaryForm(adminSid, 0);
            GCHandle pinnedSid = GCHandle.Alloc(adminSid, GCHandleType.Pinned);
            try
            {
                SidAndAttributes disabled = new SidAndAttributes { Sid = pinnedSid.AddrOfPinnedObject() };
                SafeAccessTokenHandle restricted;
                if (!CreateRestrictedToken(identity.AccessToken, DisableMaxPrivilege, 1, ref disabled,
                    0, IntPtr.Zero, 0, IntPtr.Zero, out restricted))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateRestrictedToken");
                using (restricted)
                {
                    SetMediumIntegrity(restricted);
                    StartupInfo startup = new StartupInfo
                    {
                        Size = Marshal.SizeOf<StartupInfo>(),
                        Desktop = @"winsta0\default"
                    };
                    ProcessInformation child;
                    StringBuilder command = new StringBuilder("\"" + executable + "\" " + arguments);
                    if (!CreateProcessAsUser(restricted, executable, command, IntPtr.Zero, IntPtr.Zero,
                        false, CreateNoWindow, IntPtr.Zero, workingDirectory, ref startup, out child))
                        throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcessAsUser");
                    try
                    {
                        uint wait = WaitForSingleObject(child.Process, 45000);
                        if (wait == 258) // WAIT_TIMEOUT
                        {
                            TerminateProcess(child.Process, 1);
                            throw new TimeoutException("The medium-integrity test timed out.");
                        }
                        uint exitCode;
                        if (wait != 0 || !GetExitCodeProcess(child.Process, out exitCode))
                            throw new Win32Exception(Marshal.GetLastWin32Error(), "Read test process exit code");
                        return exitCode;
                    }
                    finally
                    {
                        CloseHandle(child.Thread);
                        CloseHandle(child.Process);
                    }
                }
            }
            finally { pinnedSid.Free(); }
        }
    }

    private static void SetMediumIntegrity(SafeAccessTokenHandle token)
    {
        SecurityIdentifier medium = new SecurityIdentifier("S-1-16-8192");
        byte[] sid = new byte[medium.BinaryLength];
        medium.GetBinaryForm(sid, 0);
        int headerSize = Marshal.SizeOf<SidAndAttributes>();
        IntPtr buffer = Marshal.AllocHGlobal(headerSize + sid.Length);
        try
        {
            IntPtr sidAddress = IntPtr.Add(buffer, headerSize);
            Marshal.Copy(sid, 0, sidAddress, sid.Length);
            SidAndAttributes label = new SidAndAttributes { Sid = sidAddress, Attributes = GroupIntegrity };
            Marshal.StructureToPtr(label, buffer, false);
            if (!SetTokenInformation(token, TokenIntegrityLevel, buffer, headerSize + sid.Length))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetTokenInformation");
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SidAndAttributes
    {
        public IntPtr Sid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int Size;
        public string Reserved, Desktop, Title;
        public uint X, Y, XSize, YSize, XChars, YChars, Fill, Flags;
        public ushort ShowWindow, ReservedSize;
        public IntPtr ReservedBytes, StandardInput, StandardOutput, StandardError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr Process, Thread;
        public int ProcessId, ThreadId;
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool CreateRestrictedToken(SafeAccessTokenHandle existing, uint flags,
        uint disabledCount, ref SidAndAttributes disabled, uint deletedCount, IntPtr deleted,
        uint restrictedCount, IntPtr restricted, out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int informationClass,
        IntPtr information, int length);

    [DllImport("advapi32.dll", EntryPoint = "CreateProcessAsUserW", ExactSpelling = true,
        CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessAsUser(SafeAccessTokenHandle token, string executable,
        StringBuilder command, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles,
        uint flags, IntPtr environment, string directory, ref StartupInfo startup, out ProcessInformation process);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

    [DllImport("kernel32.dll")]
    private static extern bool TerminateProcess(IntPtr process, uint exitCode);
}
