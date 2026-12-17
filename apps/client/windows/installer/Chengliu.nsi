Unicode true
Name "澄流"
OutFile "${TargetFile}"
Icon "${ProductIcon}"
VIProductVersion "${ProductVersion}.0"
VIAddVersionKey "ProductName" "澄流"
VIAddVersionKey "FileDescription" "澄流安装程序"
VIAddVersionKey "FileVersion" "${ProductVersion}"
VIAddVersionKey "LegalCopyright" "澄流"
RequestExecutionLevel user
SetCompress off
AutoCloseWindow true
ShowInstDetails nevershow
Section
  InitPluginsDir
  SetOutPath "$PLUGINSDIR"
  File "/oname=Chengliu.msi" "${Payload}"
  StrCpy $0 ""
  IfSilent 0 +2
  StrCpy $0 " /qn"
  ClearErrors
  ExecWait '"$SYSDIR\msiexec.exe" /i "$PLUGINSDIR\Chengliu.msi" /norestart$0' $1
  IfErrors 0 +2
  StrCpy $1 1603
  SetErrorLevel $1
SectionEnd
