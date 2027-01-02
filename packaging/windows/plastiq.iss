[Setup]
AppId={{8B1E5C2A-6F3D-4E7B-9A41-2D0C7F5B8E13}
AppName=Plastiq
AppVersion={#Version}
AppPublisher=Plastiq
DefaultDirName={autopf}\Plastiq
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
ChangesEnvironment=yes
CloseApplications=force
RestartApplications=no
UninstallDisplayIcon={app}\plastiq.exe
OutputDir=..\..\dist
OutputBaseFilename=plastiq-windows-x86_64-setup

[Files]
Source: "..\..\zig-out\bin\plastiq.exe"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\Plastiq"; Filename: "{app}\plastiq.exe"

[Registry]
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; Check: NeedsAddPath

[Code]
function NeedsAddPath: Boolean;
var
  Path: string;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    Path := '';
  Result := Pos(';' + Uppercase(ExpandConstant('{app}')) + ';', ';' + Uppercase(Path) + ';') = 0;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Path, Entry: string;
  P: Integer;
begin
  if CurUninstallStep <> usPostUninstall then
    exit;
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    exit;
  Entry := ';' + ExpandConstant('{app}');
  Path := ';' + Path;
  P := Pos(Uppercase(Entry), Uppercase(Path));
  if P = 0 then
    exit;
  Delete(Path, P, Length(Entry));
  Delete(Path, 1, 1);
  RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Path);
end;
