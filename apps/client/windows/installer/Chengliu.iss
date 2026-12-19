; Independent installer. The MSI edition owns the separate system service.
[Setup]
AppId=Chengliu.Standalone
AppName=澄流
AppVersion={#ProductVersion}
VersionInfoVersion={#ProductVersion}.0
SetupIconFile={#ProductIcon}
OutputDir={#TargetDir}
OutputBaseFilename={#TargetName}
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
DefaultDirName={autopf}\Chengliu Setup
DisableDirPage=yes
DisableProgramGroupPage=yes
UninstallDisplayName=澄流 (Setup)
UninstallDisplayIcon={app}\chengliu.exe
Compression=lzma2
SolidCompression=yes
CloseApplications=yes
RestartApplications=no
[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
[INI]
Filename: "{app}\chengliu.setup"; Section: "Chengliu"; Key: "Format"; String: "Setup"; Flags: uninsdeleteentry uninsdeletesectionifempty
[UninstallDelete]
Type: files; Name: "{app}\chengliu.setup"
[Icons]
Name: "{autoprograms}\澄流 (Setup)"; Filename: "{app}\chengliu.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\澄流 (Setup)"; Filename: "{app}\chengliu.exe"; WorkingDir: "{app}"
[Run]
Filename: "{app}\chengliu.exe"; WorkingDir: "{app}"; Description: "安装完成后启动澄流"; Flags: postinstall nowait skipifsilent runasoriginaluser
