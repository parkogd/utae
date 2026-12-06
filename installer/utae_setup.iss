#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\Utae-Windows-Portable"
#endif

[Setup]
AppId={{8F6E2B3D-9C4A-4D7E-A1E2-5B3F9E4A1C20}
AppName=Utae
AppVersion={#AppVersion}
AppPublisher=Utae Project
DefaultDirName={autopf}\Utae
DefaultGroupName=Utae
DisableProgramGroupPage=auto
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
SetupIconFile=..\app\platform_overrides\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\utae.exe
OutputDir=..\dist
OutputBaseFilename=Utae-Windows-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "default"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加快捷方式:"
Name: "startmenuicon"; Description: "创建开始菜单快捷方式"; GroupDescription: "附加快捷方式:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: ".venv\*,.venv,Utae_Data\*,Utae_Data,.env,config.json,__pycache__\*,__pycache__,*.pyc,*.pyo"

[Icons]
Name: "{autoprograms}\Utae\Utae"; Filename: "{app}\utae.exe"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\放行局域网防火墙"; Filename: "{app}\allow_firewall.bat"; Parameters: """{app}\utae.exe"""; WorkingDir: "{app}"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\卸载 Utae"; Filename: "{uninstallexe}"; Tasks: startmenuicon
Name: "{autodesktop}\Utae"; Filename: "{app}\utae.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\utae.exe"; Description: "立即启动 Utae"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""Utae LAN Sync"""; Flags: runhidden; RunOnceId: "RemoveUtaeFirewallRule"

[UninstallDelete]
; 清理安装目录内运行时衍生的 Python 缓存、测试缓存与虚拟环境
Type: filesandordirs; Name: "{app}\engine\__pycache__"
Type: filesandordirs; Name: "{app}\engine\core\__pycache__"
Type: filesandordirs; Name: "{app}\engine\.pytest_cache"
Type: filesandordirs; Name: "{app}\engine\.venv"
Type: dirifempty; Name: "{app}\engine\core"
Type: dirifempty; Name: "{app}\engine"
Type: dirifempty; Name: "{app}"
; 清理 Flutter 本地偏好缓存（绝不触碰用户外置 Utae_Data 曲库与笔记目录）
Type: filesandordirs; Name: "{userappdata}\com.utae\utae"
Type: dirifempty; Name: "{userappdata}\com.utae"
Type: filesandordirs; Name: "{localappdata}\com.utae\utae"
Type: dirifempty; Name: "{localappdata}\com.utae"
