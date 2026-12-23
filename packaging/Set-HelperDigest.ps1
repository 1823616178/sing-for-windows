[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BundleDirectory,
    [string]$RunnerFileName = 'chengliu.exe',
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$runner = (Get-Item -LiteralPath (Join-Path $BundleDirectory $RunnerFileName)).FullName
$helper = Join-Path $BundleDirectory 'chengliu-helper.exe'
$digest = [Convert]::FromHexString((Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash)

# Bind the exact helper bytes to the runner shared by all three editions.
if (-not ('Chengliu.HelperResource' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Chengliu {
    public static class HelperResource {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr BeginUpdateResource(string path, bool deleteExisting);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool UpdateResource(IntPtr handle, IntPtr type, string name,
                                                   ushort language, byte[] data, uint size);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool EndUpdateResource(IntPtr handle, bool discard);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindResource(IntPtr module, string name, IntPtr type);
        [DllImport("kernel32.dll")] private static extern uint SizeofResource(IntPtr module, IntPtr resource);
        [DllImport("kernel32.dll")] private static extern IntPtr LoadResource(IntPtr module, IntPtr resource);
        [DllImport("kernel32.dll")] private static extern IntPtr LockResource(IntPtr resource);
        [DllImport("kernel32.dll")] private static extern bool FreeLibrary(IntPtr module);

        private const string Name = "CHENGLIU_HELPER_SHA256";
        private static readonly IntPtr RcData = new IntPtr(10);

        public static void Verify(string path, byte[] digest) {
            var module = LoadLibraryEx(path, IntPtr.Zero, 2); // LOAD_LIBRARY_AS_DATAFILE
            if (module == IntPtr.Zero) throw new Win32Exception();
            try {
                var resource = FindResource(module, Name, RcData);
                if (resource == IntPtr.Zero || SizeofResource(module, resource) != digest.Length)
                    throw new InvalidOperationException("Missing helper digest in runner.");
                var data = LockResource(LoadResource(module, resource));
                if (data == IntPtr.Zero) throw new InvalidOperationException("Cannot read helper digest.");
                for (int i = 0; i < digest.Length; ++i)
                    if (Marshal.ReadByte(data, i) != digest[i])
                        throw new InvalidOperationException("Embedded helper digest mismatch.");
            } finally {
                FreeLibrary(module);
            }
        }

        public static void Write(string path, byte[] digest) {
            IntPtr update = BeginUpdateResource(path, false);
            if (update == IntPtr.Zero) throw new Win32Exception();
            if (!UpdateResource(update, RcData, Name,
                                0, digest, (uint)digest.Length)) {
                var error = new Win32Exception();
                EndUpdateResource(update, true);
                throw error;
            }
            if (!EndUpdateResource(update, false)) throw new Win32Exception();
            Verify(path, digest);
        }
    }
}
'@
}
if ($VerifyOnly) {
    [Chengliu.HelperResource]::Verify($runner, $digest)
} else {
    [Chengliu.HelperResource]::Write($runner, $digest)
}
