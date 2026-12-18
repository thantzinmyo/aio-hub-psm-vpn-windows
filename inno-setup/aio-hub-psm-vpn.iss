; AIO HUB PSM VPN — Windows installer (Inno Setup 6)
; v1.1.0 — signed locally after CI (self-signed AIO HUB PSM cert). Built by CI after `flutter build windows --release`.
; The Release folder (with v2ray/ staged by the workflow) is copied in full.

#define AppName "AIO HUB PSM VPN"
#define AppVersion "1.1.0"
#define AppPublisher "AIO HUB PSM"
#define AppExeName "aio_hub_psm_vpn.exe"

[Setup]
AppId={{6822bd5d-1cf7-486f-b537-2d96c08b69c3}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
PrivilegesRequired=lowest
OutputDir=..\installer-output
OutputBaseFilename=aio-hub-psm-vpn-windows-1.1.0-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\{#AppExeName}
DisableProgramGroupPage=yes

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(AppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent
