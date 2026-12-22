; TinyDictation — Single-File Windows 10/11 Installer (Inno Setup 6)
; Builds: windows\dist\TinyDictation-Setup.exe
;
; Installs TinyDictation.exe (with embedded icon), downloads official speech.model
; and vad.model directly into the install folder next to TinyDictation.exe,
; creates Start Menu / Desktop shortcuts, and optionally enables Windows autostart.

#define MyAppName "TinyDictation"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "TinyDictation"
#define MyAppExeName "TinyDictation.exe"

[Setup]
AppId={{8D4F6A2E-1B9C-4E7A-9F12-6C5B3A4E8D01}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={localappdata}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist
OutputBaseFilename=TinyDictation-Setup
SetupIconFile=..\..\assets\AppIcon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"
Name: "autostart"; Description: "Запускать {#MyAppName} при входе в Windows"; GroupDescription: "Автозапуск:"; Flags: unchecked

[Files]
Source: "..\target\release\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\target\release\onnxruntime*.dll"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist
Source: "..\download_models.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\tinyasr\LICENSE"; DestDir: "{app}"; DestName: "LICENSE-GPL3.txt"; Flags: ignoreversion

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"
Name: "{group}\Удалить {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "{#MyAppName}"; ValueData: """{app}\{#MyAppExeName}"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
; Download speech.model (TinyASR), vad.model (Silero VAD), and mDeBERTa cleaner_fp16.onnx next to TinyDictation.exe
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\download_models.ps1"" -TargetDir ""{app}"""; StatusMsg: "Скачивание моделей распознавания и очистки текста (~580 МБ)..."; Flags: runhidden waituntilterminated
; Launch TinyDictation after installation finishes
Filename: "{app}\{#MyAppExeName}"; Description: "Запустить {#MyAppName}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: files; Name: "{app}\speech.model"
Type: files; Name: "{app}\speech.model.gz"
Type: files; Name: "{app}\vad.model"
Type: files; Name: "{app}\cleaner_fp16.onnx"
Type: files; Name: "{app}\tokenizer.json"
Type: files; Name: "{app}\cleaner_config.json"
