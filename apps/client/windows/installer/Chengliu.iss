; Let Windows Installer own the service, UI, upgrades and uninstall entry.
[Setup]
AppName=澄流
AppVersion={#ProductVersion}
VersionInfoVersion={#ProductVersion}.0
SetupIconFile={#ProductIcon}
OutputDir={#TargetDir}
OutputBaseFilename={#TargetName}
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
MinVersion=10.0
CreateAppDir=no
Uninstallable=no
DisableWelcomePage=yes
DisableReadyPage=yes
DisableFinishedPage=yes
DisableStartupPrompt=yes
Compression=none
UsePreviousLanguage=no
[Files]
Source: "{#Payload}"; DestDir: "{tmp}"; DestName: "Chengliu.msi"; Flags: dontcopy
[Code]
var
  MsiResult: Integer;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Params: String;
begin
  if CurStep <> ssPostInstall then Exit;
  ExtractTemporaryFile('Chengliu.msi');
  Params := '/i "' + ExpandConstant('{tmp}\Chengliu.msi') + '" /norestart';
  if WizardSilent then Params := Params + ' /qn';
  if not Exec(ExpandConstant('{sys}\msiexec.exe'), Params, '', SW_SHOWNORMAL, ewWaitUntilTerminated, MsiResult) then
    RaiseException(SysErrorMessage(MsiResult));
end;

function GetCustomSetupExitCode: Integer;
begin
  Result := MsiResult;
end;
