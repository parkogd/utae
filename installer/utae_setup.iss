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

[Code]
var
  CachedUtaeDataDir: String;

function ExtractJsonStringValue(const Content, KeyName: String): String;
var
  SearchKey, Value: String;
  KeyPos, I, Len: Integer;
  Ch, NextCh: Char;
begin
  Result := '';
  SearchKey := '"' + KeyName + '"';
  KeyPos := Pos(SearchKey, Content);
  if KeyPos = 0 then
    Exit;

  Len := Length(Content);
  I := KeyPos + Length(SearchKey);

  while (I <= Len) and ((Content[I] = ' ') or (Content[I] = #9) or (Content[I] = #13) or (Content[I] = #10)) do
    I := I + 1;
  if (I > Len) or (Content[I] <> ':') then
    Exit;

  I := I + 1;
  while (I <= Len) and ((Content[I] = ' ') or (Content[I] = #9) or (Content[I] = #13) or (Content[I] = #10)) do
    I := I + 1;
  if (I > Len) or (Content[I] <> '"') then
    Exit;

  I := I + 1;
  Value := '';
  while I <= Len do
  begin
    Ch := Content[I];
    if (Ch = '\') and (I < Len) then
    begin
      NextCh := Content[I + 1];
      if NextCh = '\' then
        Value := Value + '\'
      else if NextCh = '/' then
        Value := Value + '/'
      else if NextCh = '"' then
        Value := Value + '"'
      else
        Value := Value + NextCh;
      I := I + 2;
    end
    else if Ch = '"' then
    begin
      Result := Value;
      Exit;
    end
    else
    begin
      Value := Value + Ch;
      I := I + 1;
    end;
  end;
end;

function DetectSavedUtaeDataDir(): String;
var
  Paths: array[0..1] of String;
  RawBytes: AnsiString;
  Text, Candidate: String;
  I: Integer;
begin
  Result := '';
  Paths[0] := ExpandConstant('{userappdata}\com.utae\utae\shared_preferences.json');
  Paths[1] := ExpandConstant('{localappdata}\com.utae\utae\shared_preferences.json');

  for I := 0 to 1 do
  begin
    if FileExists(Paths[I]) and LoadStringFromFile(Paths[I], RawBytes) then
    begin
      Text := Utf8Decode(RawBytes);
      Candidate := ExtractJsonStringValue(Text, 'flutter.utae_external_data_dir');
      if Candidate = '' then
        Candidate := ExtractJsonStringValue(Text, 'utae_external_data_dir');
      StringChangeEx(Candidate, '/', '\', True);
      Candidate := RemoveBackslashUnlessRoot(Trim(Candidate));
      if Candidate <> '' then
      begin
        Result := Candidate;
        Exit;
      end;
    end;
  end;
end;

function IsSafeUtaeDataDir(const RawDir: String): Boolean;
var
  Dir, BaseDir, ProtectedDir: String;
  ProtectedDirs: array[0..8] of String;
  I: Integer;
begin
  Result := False;
  Dir := RemoveBackslashUnlessRoot(Trim(RawDir));

  // 锁 1：禁止盘符根目录（如 C:\、E:\），且目录必须真实存在
  if (Length(Dir) <= 3) or (not DirExists(Dir)) then
    Exit;

  // 锁 2：禁止系统目录、用户主目录、桌面、文档、应用目录等敏感路径
  ProtectedDirs[0] := ExpandConstant('{userdesktop}');
  ProtectedDirs[1] := ExpandConstant('{userdocs}');
  ProtectedDirs[2] := ExpandConstant('{%USERPROFILE|}');
  ProtectedDirs[3] := ExpandConstant('{win}');
  ProtectedDirs[4] := ExpandConstant('{sys}');
  ProtectedDirs[5] := ExpandConstant('{app}');
  ProtectedDirs[6] := ExpandConstant('{userappdata}');
  ProtectedDirs[7] := ExpandConstant('{localappdata}');
  ProtectedDirs[8] := ExpandConstant('{commonappdata}');

  for I := 0 to 8 do
  begin
    ProtectedDir := RemoveBackslashUnlessRoot(Trim(ProtectedDirs[I]));
    if (ProtectedDir <> '') and (CompareText(Dir, ProtectedDir) = 0) then
      Exit;
  end;

  BaseDir := AddBackslash(Dir);

  // 锁 3：物理拦截任何 Git 代码仓库
  if DirExists(BaseDir + '.git') then
    Exit;

  // 锁 4：必须包含至少一项 Utae 数据特征
  if FileExists(BaseDir + 'library_index.json') or
     FileExists(BaseDir + 'config.json') or
     DirExists(BaseDir + 'songs') or
     DirExists(BaseDir + 'user_data') or
     DirExists(BaseDir + 'models') then
    Result := True;
end;

procedure CleanupUtaeDataDir(const RawDir: String);
var
  Dir, BaseDir: String;
begin
  Dir := RemoveBackslashUnlessRoot(Trim(RawDir));
  if Dir = '' then
    Exit;

  // 锁 5：仅当目录名为标准 Utae_Data 时整目录清理，否则仅精准删除 Utae 自有子项
  if CompareText(ExtractFileName(Dir), 'Utae_Data') = 0 then
  begin
    DelTree(Dir, True, True, True);
  end
  else
  begin
    BaseDir := AddBackslash(Dir);
    if DirExists(BaseDir + 'songs') then
      DelTree(BaseDir + 'songs', True, True, True);
    if DirExists(BaseDir + 'user_data') then
      DelTree(BaseDir + 'user_data', True, True, True);
    if DirExists(BaseDir + 'models') then
      DelTree(BaseDir + 'models', True, True, True);
    if FileExists(BaseDir + 'config.json') then
      DeleteFile(BaseDir + 'config.json');
    if FileExists(BaseDir + 'library_index.json') then
      DeleteFile(BaseDir + 'library_index.json');
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Prompt: String;
begin
  if CurUninstallStep = usUninstall then
  begin
    CachedUtaeDataDir := DetectSavedUtaeDataDir();
  end
  else if CurUninstallStep = usPostUninstall then
  begin
    if (not UninstallSilent) and (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir) then
    begin
      Prompt :=
        '检测到以下外置 Utae 数据目录（包含歌曲包、外置模型与个人学习笔记）：' + #13#10 +
        #13#10 +
        CachedUtaeDataDir + #13#10 +
        #13#10 +
        '是否随卸载一并彻底清理该目录中的 Utae 数据？' + #13#10 +
        '• 选择「否」（默认）：安全保留曲库、模型与全部学习记录。' + #13#10 +
        '• 选择「是」：永久删除且不可恢复。';
      if MsgBox(Prompt, mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
        CleanupUtaeDataDir(CachedUtaeDataDir);
    end;
  end;
end;
