#requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Source = (Join-Path $PSScriptRoot '../apps/client/windows/installer/Chengliu.wxs'),
    [string]$MsiPath,
    [string]$RunnerPath
)
$ErrorActionPreference = 'Stop'
if ($RunnerPath) {
    $mt = Get-ChildItem "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/mt.exe" |
        Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
    if (!$mt) { throw 'Missing Windows SDK manifest tool (mt.exe)' }
    $runner = (Get-Item -LiteralPath $RunnerPath).FullName
    $tempManifest = New-TemporaryFile
    try {
        & $mt.FullName -nologo "-inputresource:$runner;#1" "-out:$($tempManifest.FullName)"
        if ($LASTEXITCODE) { throw 'Could not read embedded runner manifest' }
        [xml]$manifest = Get-Content -LiteralPath $tempManifest.FullName -Raw
    } finally {
        Remove-Item -LiteralPath $tempManifest.FullName -Force
    }
} else {
    [xml]$manifest = Get-Content -LiteralPath "$PSScriptRoot/../apps/client/windows/runner/runner.exe.manifest" -Raw
}
$settings = $manifest.SelectSingleNode("//*[local-name()='windowsSettings' and namespace-uri()='urn:schemas-microsoft-com:asm.v3']")
$legacy = $settings.SelectSingleNode("*[local-name()='dpiAware' and namespace-uri()='http://schemas.microsoft.com/SMI/2005/WindowsSettings']")
$modern = $settings.SelectSingleNode("*[local-name()='dpiAwareness' and namespace-uri()='http://schemas.microsoft.com/SMI/2016/WindowsSettings']")
if ($legacy.InnerText -cne 'true/pm' -or $modern.InnerText -cnotmatch '^PerMonitorV2,\s*PerMonitor$') {
    throw 'Windows 10 DPI fallback missing from runner manifest'
}
[xml]$xml = Get-Content -LiteralPath $Source -Raw
$search = $xml.SelectSingleNode("//*[local-name()='Property' and @Id='CHENGLIU_WINDOWS_BUILD']/*[local-name()='RegistrySearch']")
if (!$search -or $search.Root -ne 'HKLM' -or $search.Key -ne 'SOFTWARE\Microsoft\Windows NT\CurrentVersion' -or
    $search.Name -ne 'CurrentBuildNumber' -or $search.Type -ne 'raw' -or $search.Bitness -ne 'always64') {
    throw '缺少 Windows 64 位系统构建号查询'
}
$launch = $xml.SelectSingleNode("//*[local-name()='Launch' and contains(@Condition,'CHENGLIU_WINDOWS_BUILD')]")
if (!$launch -or $launch.Condition -cne 'Installed OR (CHENGLIU_WINDOWS_BUILD AND CHENGLIU_WINDOWS_BUILD >= 10240)') {
    throw 'Windows 版本安装条件不正确'
}
if ($MsiPath) {
    # Only evaluate expressions in an isolated session. Never run an MSI action.
    $installer = New-Object -ComObject WindowsInstaller.Installer
    try {
        $session = $installer.OpenPackage((Get-Item -LiteralPath $MsiPath).FullName, 1)
        $expression = $launch.Condition.Replace('Installed', 'TestMaintenance')
        foreach ($build in @('', '7601', '9200', '9600', '10240', '17763', '19044', '19045', '22631', '26300')) {
            $session.Property('CHENGLIU_WINDOWS_BUILD') = $build
            $expected = [int]([int]$build -ge 10240)
            if ($session.EvaluateCondition($expression) -ne $expected) {
                throw "Windows Installer 构建号判断不正确，测试值为 $build"
            }
        }
        $session.Property('CHENGLIU_WINDOWS_BUILD') = ''
        $session.Property('TestMaintenance') = '1'
        if ($session.EvaluateCondition($expression) -ne 1) { throw '维护或卸载不应受版本检查阻止' }
    } finally {
        if ($session) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($session) }
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
    }
}
Write-Host 'Windows 10 x64 安装条件与 DPI 兼容设置检查通过。'
