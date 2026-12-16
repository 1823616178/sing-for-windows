[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string[]]$Path,
    [Parameter(Mandatory)]
    [ValidatePattern('^[A-Fa-f0-9]{40}$')]
    [string]$CertificateThumbprint,
    [ValidateSet('CurrentUser', 'LocalMachine')]
    [string]$CertificateStore = 'CurrentUser',
    [string]$TimestampServer = 'http://timestamp.digicert.com'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$cert = Get-Item -LiteralPath "Cert:\$CertificateStore\My\$CertificateThumbprint"
$now = Get-Date
if (!$cert.HasPrivateKey -or $cert.NotBefore -gt $now -or $cert.NotAfter -le $now -or
    '1.3.6.1.5.5.7.3.3' -notin $cert.EnhancedKeyUsageList.ObjectId) {
    throw 'A valid code signing certificate with a private key is required.'
}

$signtool = Get-ChildItem -Path "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/signtool.exe" -ErrorAction SilentlyContinue |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (!$signtool) { throw 'signtool.exe not found in Windows SDK.' }

# Check Authenticode without installing the selected certificate as a trusted root.
# Compare numeric errors so verification behaves the same on localized Windows.
if (-not ('Chengliu.Authenticode' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace Chengliu {
    public static class Authenticode {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FileInfo {
            public uint Size;
            [MarshalAs(UnmanagedType.LPWStr)] public string Path;
            public IntPtr FileHandle, KnownSubject;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct TrustData {
            public uint Size;
            public IntPtr PolicyCallbackData, SipClientData;
            public uint UiChoice, RevocationChecks, UnionChoice;
            public IntPtr FileInfo;
            public uint StateAction;
            public IntPtr StateData, UrlReference;
            public uint ProviderFlags, UiContext;
            public IntPtr SignatureSettings;
        }

        [DllImport("wintrust.dll", ExactSpelling = true)]
        private static extern uint WinVerifyTrust(IntPtr window, ref Guid action, ref TrustData data);

        public static uint Verify(string path) {
            var action = new Guid("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");
            var file = new FileInfo { Size = (uint)Marshal.SizeOf<FileInfo>(), Path = path };
            var filePtr = Marshal.AllocHGlobal((int)file.Size);
            Marshal.StructureToPtr(file, filePtr, false);
            try {
                var data = new TrustData {
                    Size = (uint)Marshal.SizeOf<TrustData>(),
                    UiChoice = 2, // WTD_UI_NONE
                    UnionChoice = 1, // WTD_CHOICE_FILE
                    FileInfo = filePtr
                };
                return WinVerifyTrust(new IntPtr(-1), ref action, ref data);
            } finally {
                Marshal.DestroyStructure<FileInfo>(filePtr);
                Marshal.FreeHGlobal(filePtr);
            }
        }
    }
}
'@
}

$signArgs = @('sign', '/fd', 'SHA256', '/s', 'My', '/sha1', $cert.Thumbprint)
if ($CertificateStore -eq 'LocalMachine') { $signArgs += '/sm' }
if ($TimestampServer) { $signArgs += @('/tr', $TimestampServer, '/td', 'SHA256') }

$selfSigned = [Convert]::ToBase64String($cert.SubjectName.RawData) -ceq [Convert]::ToBase64String($cert.IssuerName.RawData)
$untrustedRoot = [Convert]::ToUInt32('800B0109', 16) # CERT_E_UNTRUSTEDROOT
foreach ($item in $Path) {
    $file = Get-Item -LiteralPath $item
    & $signtool.FullName @signArgs $file.FullName
    if ($LASTEXITCODE -ne 0) { throw "Signing failed for $($file.FullName)." }

    $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
    if ($signature.SignatureType -ne 'Authenticode' -or
        $signature.SignerCertificate?.Thumbprint -ne $cert.Thumbprint -or
        ($TimestampServer -and !$signature.TimeStamperCertificate)) {
        throw "Incorrect signer or missing timestamp for $($file.FullName)."
    }

    $trustResult = [Chengliu.Authenticode]::Verify($file.FullName)
    if ($trustResult -eq 0) { continue }
    if ($selfSigned -and $trustResult -eq $untrustedRoot) {
        Write-Warning "Signed by $($cert.Subject), which Windows does not trust by default: $($file.Name)"
    } else {
        throw ('Authenticode verification failed with 0x{0:X8} for {1}.' -f $trustResult, $file.FullName)
    }
}
