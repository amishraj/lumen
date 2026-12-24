; Lumen for Windows installer (Inno Setup 6). Built by CI:
;   iscc /DAppVersion=1.2.3 windows\installer\lumen.iss
;
; Per-user install: no administrator prompt. Running a newer installer
; upgrades in place; AppId is what ties versions together, so never change it.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
AppId={{6B0E2C1D-6C1B-4E0B-9C55-3D0C3B1F7A42}
AppName=Lumen
AppVersion={#AppVersion}
AppPublisher=Lumen
AppPublisherURL=https://github.com/amishraj/lumen
DefaultDirName={autopf}\Lumen
DisableProgramGroupPage=yes
DisableDirPage=yes
DisableReadyPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\lumen.exe
UninstallDisplayName=Lumen
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
CloseApplications=yes
OutputDir=..\..\dist
OutputBaseFilename=Lumen-Windows-Setup

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"

[InstallDelete]
; Plugins come and go between versions; never leave a stale DLL behind.
Type: files; Name: "{app}\*.dll"
Type: filesandordirs; Name: "{app}\data"

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Lumen"; Filename: "{app}\lumen.exe"
Name: "{autodesktop}\Lumen"; Filename: "{app}\lumen.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\lumen.exe"; Description: "{cm:LaunchProgram,Lumen}"; Flags: nowait postinstall skipifsilent

[Code]
// Account data and downloads stay by default, so a reinstall picks up where
// it left off. But they can be many gigabytes, so offer to reclaim them.
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Data: String;
begin
  Data := ExpandConstant('{localappdata}\Lumen\Lumen');
  if (CurUninstallStep = usPostUninstall) and DirExists(Data) then
    if SuppressibleMsgBox('Also delete your Lumen sign-in, library and downloaded videos from this PC?',
        mbConfirmation, MB_YESNO or MB_DEFBUTTON2, IDNO) = IDYES then
      DelTree(Data, True, True, True);
end;
