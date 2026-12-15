; The Windows installer (Inno Setup 6), made by .github/workflows/windows.yml after the app is built:
;   ISCC.exe /DAppVersion=0.1.0.123 /DSourceDir=..\..\dist\Destinova Studio /DOutputDir=..\..\dist DestinovaStudio.iss
;
; It installs for the person only (no administrator needed) into %LOCALAPPDATA%\Programs\Destinova Studio. That
; folder stays theirs to write to, so the app can still update itself there (Windows/app/src/update), and Windows
; Settings > Apps lists it with an uninstaller. Projects in Documents\Destinova Studio are never touched.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\dist\Destinova Studio"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

[Setup]
; Never change AppId: it is how Windows knows a new installer updates the same app.
AppId={{6F0D3C2A-5B7E-4E43-9C1A-0D35A1B7E9D4}
AppName=Destinova Studio
AppVersion={#AppVersion}
AppVerName=Destinova Studio {#AppVersion}
AppPublisher=Destinova Studio
VersionInfoVersion={#AppVersion}
DefaultDirName={localappdata}\Programs\Destinova Studio
DisableDirPage=yes
DisableProgramGroupPage=yes
DefaultGroupName=Destinova Studio
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=..\app\assets\icon.ico
UninstallDisplayIcon={app}\DestinovaStudio.exe
UninstallDisplayName=Destinova Studio
OutputDir={#OutputDir}
OutputBaseFilename=DestinovaStudio-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; Tells Explorer the file types changed, so .destinova files show their icon and open with the app at once.
ChangesAssociations=yes
; Closes a running copy before replacing it, and starts it again afterwards when it was running.
CloseApplications=yes
RestartApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Put a shortcut on the desktop"; GroupDescription: "Shortcuts:"; Flags: unchecked

[Files]
Source: "{#SourceDir}\DestinovaStudio.exe"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\Destinova Studio"; Filename: "{app}\DestinovaStudio.exe"; Comment: "Edit videos"
Name: "{userdesktop}\Destinova Studio"; Filename: "{app}\DestinovaStudio.exe"; Tasks: desktopicon

[Registry]
; Per user (HKCU), like the install: double-clicking a .destinova project archive opens it in Destinova Studio.
; Removed again by the uninstaller (uninsdeletekey).
Root: HKCU; Subkey: "Software\Classes\.destinova"; ValueType: string; ValueName: ""; ValueData: "DestinovaStudio.Project"; Flags: uninsdeletevalue uninsdeletekeyifempty
Root: HKCU; Subkey: "Software\Classes\DestinovaStudio.Project"; ValueType: string; ValueName: ""; ValueData: "Destinova Studio project"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\DestinovaStudio.Project\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\DestinovaStudio.exe,0"
Root: HKCU; Subkey: "Software\Classes\DestinovaStudio.Project\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\DestinovaStudio.exe"" ""%1"""

[Run]
Filename: "{app}\DestinovaStudio.exe"; Description: "Start Destinova Studio now"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; What the app's own updates put there (newer files, `.old` copies being replaced), which the installer didn't.
Type: filesandordirs; Name: "{app}"
