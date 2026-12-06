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
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: ".venv\*,.venv,Utae_Data\*,Utae_Data,.env,config.json,cookies.txt,.git\*,.git,__pycache__\*,__pycache__,*.pyc,*.pyo,*.log,*.tmp"

[Icons]
Name: "{autoprograms}\Utae\Utae"; Filename: "{app}\utae.exe"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\初始化制歌引擎"; Filename: "{app}\engine\setup_env.bat"; Parameters: "--cn-mirror"; WorkingDir: "{app}\engine"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\放行局域网防火墙"; Filename: "{app}\allow_firewall.bat"; Parameters: """{app}\utae.exe"""; WorkingDir: "{app}"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\卸载 Utae"; Filename: "{uninstallexe}"; Tasks: startmenuicon
Name: "{autodesktop}\Utae"; Filename: "{app}\utae.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\utae.exe"; Description: "立即启动 Utae"; Flags: nowait postinstall skipifsilent runasoriginaluser

[UninstallDelete]
; 仅保留必然属于程序本体的无害 Python 字节码与测试缓存；其余项均在 [Code] 中按用户勾选安全清理
Type: filesandordirs; Name: "{app}\engine\__pycache__"
Type: filesandordirs; Name: "{app}\engine\core\__pycache__"
Type: filesandordirs; Name: "{app}\engine\.pytest_cache"

[Code]
function GetFileAttributesW(lpFileName: String): DWORD;
  external 'GetFileAttributesW@kernel32.dll stdcall';

var
  CachedUtaeDataDir: String;
  CachedExternalVenvDir: String;
  CachedUvCacheDir: String;
  UninstallCheckList: TNewCheckListBox;

  OptCleanPrefs: Boolean;
  OptCleanLocalVenv: Boolean;
  OptCleanExternalVenv: Boolean;
  OptCleanModels: Boolean;
  OptCleanSongsAndConfig: Boolean;
  OptCleanUserData: Boolean;
  OptCleanFirewall: Boolean;
  OptCleanUvCache: Boolean;

function NormalizeLocalPath(const RawPath: String): String;
var
  P: String;
begin
  P := Trim(RawPath);
  StringChangeEx(P, '/', '\', True);
  P := RemoveBackslashUnlessRoot(P);
  Result := P;
end;

function IsAbsoluteLocalDir(const Dir: String): Boolean;
var
  Padded: String;
begin
  Result := False;
  if (Length(Dir) <= 3) or (Dir[2] <> ':') or (Dir[3] <> '\') then
    Exit;
  Padded := '\' + Dir + '\';
  if (Pos('\..\', Padded) > 0) or (Pos('\.\', Padded) > 0) then
    Exit;
  Result := True;
end;

function IsReparsePoint(const Path: String): Boolean;
var
  Attr: DWORD;
begin
  Result := False;
  if Trim(Path) = '' then
    Exit;
  Attr := GetFileAttributesW(Path);
  Result := (Attr <> $FFFFFFFF) and ((Attr and $0400) <> 0);
end;

function IsPathEqualOrUnder(const Candidate, BaseDir: String): Boolean;
var
  NormCand, NormBase, BaseWithSlash: String;
begin
  Result := False;
  NormCand := NormalizeLocalPath(Candidate);
  NormBase := NormalizeLocalPath(BaseDir);
  if (NormCand = '') or (NormBase = '') then
    Exit;
  if CompareText(NormCand, NormBase) = 0 then
  begin
    Result := True;
    Exit;
  end;
  BaseWithSlash := AddBackslash(NormBase);
  if Length(NormCand) >= Length(BaseWithSlash) then
    Result := CompareText(Copy(NormCand, 1, Length(BaseWithSlash)), BaseWithSlash) = 0;
end;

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

function ReadSharedPrefString(const PrimaryKey, FallbackKey: String): String;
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
      Candidate := ExtractJsonStringValue(Text, PrimaryKey);
      if (Candidate = '') and (FallbackKey <> '') then
        Candidate := ExtractJsonStringValue(Text, FallbackKey);
      Candidate := NormalizeLocalPath(Candidate);
      if Candidate <> '' then
      begin
        Result := Candidate;
        Exit;
      end;
    end;
  end;
end;

function DetectSavedUtaeDataDir(): String;
begin
  Result := ReadSharedPrefString('flutter.utae_external_data_dir', 'utae_external_data_dir');
end;

function IsProtectedSystemOrUserTree(const Dir: String): Boolean;
var
  ProtectedDirs: array[0..11] of String;
  UserProfileDir: String;
  I: Integer;
begin
  Result := False;
  ProtectedDirs[0] := ExpandConstant('{win}');
  ProtectedDirs[1] := ExpandConstant('{sys}');
  ProtectedDirs[2] := ExpandConstant('{app}');
  ProtectedDirs[3] := ExpandConstant('{userappdata}');
  ProtectedDirs[4] := ExpandConstant('{localappdata}');
  ProtectedDirs[5] := ExpandConstant('{commonappdata}');
  ProtectedDirs[6] := ExpandConstant('{userdesktop}');
  ProtectedDirs[7] := ExpandConstant('{userdocs}');
  ProtectedDirs[8] := ExpandConstant('{commondesktop}');
  ProtectedDirs[9] := ExpandConstant('{commondocs}');
  ProtectedDirs[10] := ExpandConstant('{commonpf}');
  ProtectedDirs[11] := ExpandConstant('{userpf}');

  for I := 0 to 11 do
  begin
    if IsPathEqualOrUnder(Dir, ProtectedDirs[I]) then
    begin
      Result := True;
      Exit;
    end;
  end;

  UserProfileDir := NormalizeLocalPath(ExpandConstant('{%USERPROFILE|}'));
  if (UserProfileDir <> '') and (CompareText(Dir, UserProfileDir) = 0) then
    Result := True;
end;

function IsSafeUtaeDataDir(const RawDir: String): Boolean;
var
  Dir, BaseDir: String;
begin
  Result := False;
  Dir := NormalizeLocalPath(RawDir);

  // 锁 1：拒绝空串、盘符根目录、相对路径及 UNC 网络路径
  if not IsAbsoluteLocalDir(Dir) then
    Exit;

  // 锁 2：目录必须真实存在且绝非符号链接 / Junction
  if (not DirExists(Dir)) or IsReparsePoint(Dir) then
    Exit;

  // 锁 3：禁止系统目录、桌面、文档、AppData、安装目录及精确 USERPROFILE
  if IsProtectedSystemOrUserTree(Dir) then
    Exit;

  BaseDir := AddBackslash(Dir);

  // 锁 4：同时拦截 .git 目录与 .git 文件（子模块/worktree）
  if DirExists(BaseDir + '.git') or FileExists(BaseDir + '.git') then
    Exit;

  // 锁 5：必须包含至少一项 Utae 数据特征
  if FileExists(BaseDir + 'library_index.json') or
     FileExists(BaseDir + 'config.json') or
     DirExists(BaseDir + 'songs') or
     DirExists(BaseDir + 'user_data') or
     DirExists(BaseDir + 'models') then
    Result := True;
end;

function IsSafeVenvDir(const RawDir: String): Boolean;
var
  Dir, BaseDir: String;
begin
  Result := False;
  Dir := NormalizeLocalPath(RawDir);

  if not IsAbsoluteLocalDir(Dir) then
    Exit;
  if (not DirExists(Dir)) or IsReparsePoint(Dir) then
    Exit;
  if CompareText(ExtractFileName(Dir), '.venv') <> 0 then
    Exit;

  // 排除安装目录内部（{app}\engine\.venv 已单独列出，避免重复）
  if IsPathEqualOrUnder(Dir, ExpandConstant('{app}')) then
    Exit;

  // 禁止系统目录与敏感用户目录
  if IsProtectedSystemOrUserTree(Dir) then
    Exit;

  BaseDir := AddBackslash(Dir);
  if not FileExists(BaseDir + 'pyvenv.cfg') then
    Exit;
  if DirExists(BaseDir + '.git') or FileExists(BaseDir + '.git') then
    Exit;

  Result := True;
end;

function DetectExternalVenvDir(): String;
var
  PyPath, LowerPy, Marker, Candidate: String;
  Idx: Integer;
begin
  Result := '';
  PyPath := ReadSharedPrefString('flutter.utae_engine_python_override', 'utae_engine_python_override');
  if PyPath = '' then
    Exit;

  LowerPy := Lowercase(PyPath);
  Marker := '\.venv\scripts\python.exe';
  Idx := Pos(Marker, LowerPy);
  if (Idx <= 0) or ((Idx + Length(Marker) - 1) <> Length(LowerPy)) then
    Exit;

  Candidate := Copy(PyPath, 1, Idx + Length('\.venv') - 1);
  if IsSafeVenvDir(Candidate) then
    Result := Candidate;
end;

procedure ResetAllCleanupOptions();
begin
  OptCleanPrefs := False;
  OptCleanLocalVenv := False;
  OptCleanExternalVenv := False;
  OptCleanModels := False;
  OptCleanSongsAndConfig := False;
  OptCleanUserData := False;
  OptCleanFirewall := False;
  OptCleanUvCache := False;
end;

procedure OnSelectAllClick(Sender: TObject);
var
  I: Integer;
begin
  if UninstallCheckList = nil then
    Exit;
  for I := 0 to UninstallCheckList.Items.Count - 1 do
    UninstallCheckList.Checked[I] := True;
end;

procedure OnSelectNoneClick(Sender: TObject);
var
  I: Integer;
begin
  if UninstallCheckList = nil then
    Exit;
  for I := 0 to UninstallCheckList.Items.Count - 1 do
    UninstallCheckList.Checked[I] := False;
end;

procedure ShowUninstallOptionsDialog();
var
  Form: TSetupForm;
  HeaderLabel, NoteLabel: TNewStaticText;
  BtnSelectAll, BtnSelectNone, BtnKeepAll, BtnConfirm: TNewButton;
  IdxPrefs, IdxLocalVenv, IdxExternalVenv, IdxModels: Integer;
  IdxSongsAndConfig, IdxUserData, IdxFirewall, IdxUvCache: Integer;
  HasSafeDataDir: Boolean;
  BaseDataDir, LocalVenvDir: String;
begin
  ResetAllCleanupOptions();

  IdxPrefs := -1;
  IdxLocalVenv := -1;
  IdxExternalVenv := -1;
  IdxModels := -1;
  IdxSongsAndConfig := -1;
  IdxUserData := -1;
  IdxFirewall := -1;
  IdxUvCache := -1;

  HasSafeDataDir := (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir);
  if HasSafeDataDir then
    BaseDataDir := AddBackslash(CachedUtaeDataDir)
  else
    BaseDataDir := '';
  LocalVenvDir := ExpandConstant('{app}\engine\.venv');

#if VER >= 0x06060000
  Form := CreateCustomForm(620, 436, False, False);
#else
  Form := CreateCustomForm;
#endif
  try
#if VER < 0x06060000
    Form.ClientWidth := ScaleX(620);
    Form.ClientHeight := ScaleY(436);
#endif
    Form.BorderStyle := bsDialog;
    Form.Position := poScreenCenter;
    Form.Caption := 'Utae 卸载清理选项';

    HeaderLabel := TNewStaticText.Create(Form);
    HeaderLabel.Parent := Form;
    HeaderLabel.Left := ScaleX(16);
    HeaderLabel.Top := ScaleY(12);
    HeaderLabel.Width := ScaleX(588);
    HeaderLabel.Height := ScaleY(36);
    HeaderLabel.AutoSize := False;
    HeaderLabel.WordWrap := True;
    HeaderLabel.Caption := '请选择卸载 Utae 时需要一并清理的项目（个人曲库、模型与学习记录默认保留）：';

    UninstallCheckList := TNewCheckListBox.Create(Form);
    UninstallCheckList.Parent := Form;
    UninstallCheckList.Left := ScaleX(16);
    UninstallCheckList.Top := ScaleY(52);
    UninstallCheckList.Width := ScaleX(588);
    UninstallCheckList.Height := ScaleY(264);
    UninstallCheckList.Flat := True;

    // 1. 应用偏好、临时文件与残留缓存（默认勾选）
    IdxPrefs := UninstallCheckList.AddCheckBox(
      '应用偏好、临时文件与残留缓存（%APPDATA%\com.utae、%LOCALAPPDATA%\com.utae、%TEMP%\utae_*）',
      '', 0, True, True, False, False, nil);

    // 2. 安装目录内的 Python 虚拟环境（默认勾选）
    if DirExists(LocalVenvDir) and (not IsReparsePoint(LocalVenvDir)) then
      IdxLocalVenv := UninstallCheckList.AddCheckBox(
        '安装目录内的 Python 虚拟环境（含 static-ffmpeg）：' + LocalVenvDir,
        '', 0, True, True, False, False, nil);

    // 3. 外部手动指定的 Utae 虚拟环境（默认不勾）
    if CachedExternalVenvDir <> '' then
      IdxExternalVenv := UninstallCheckList.AddCheckBox(
        '外部手动指定的 Utae 虚拟环境：' + CachedExternalVenvDir,
        '', 0, False, True, False, False, nil);

    // 4. 已下载的 AI 模型缓存（默认不勾）
    if HasSafeDataDir and DirExists(BaseDataDir + 'models') then
      IdxModels := UninstallCheckList.AddCheckBox(
        '已下载的 AI 模型缓存（Whisper / Demucs / ONNX / TTS / yt-dlp）：' + BaseDataDir + 'models',
        '', 0, False, True, False, False, nil);

    // 5. 曲库歌曲包与个人配置（默认不勾）
    if HasSafeDataDir and
       (DirExists(BaseDataDir + 'songs') or
        FileExists(BaseDataDir + 'library_index.json') or
        FileExists(BaseDataDir + 'config.json')) then
      IdxSongsAndConfig := UninstallCheckList.AddCheckBox(
        '曲库歌曲包与个人配置（含 API 配置）：' + BaseDataDir + 'songs 与 config.json',
        '', 0, False, True, False, False, nil);

    // 6. 个人学习记录与生词本（默认不勾）
    if HasSafeDataDir and DirExists(BaseDataDir + 'user_data') then
      IdxUserData := UninstallCheckList.AddCheckBox(
        '个人学习记录与生词本：' + BaseDataDir + 'user_data',
        '', 0, False, True, False, False, nil);

    // 7. Windows 局域网同步防火墙规则（默认勾选）
    IdxFirewall := UninstallCheckList.AddCheckBox(
      'Windows 局域网同步防火墙规则（Utae LAN Sync，仅删当前安装路径规则）',
      '', 0, True, True, False, False, nil);

    // 8. 共享 uv 全局下载缓存（默认不勾）
    if (CachedUvCacheDir <> '') and DirExists(CachedUvCacheDir) and (not IsReparsePoint(CachedUvCacheDir)) then
      IdxUvCache := UninstallCheckList.AddCheckBox(
        '共享 uv 全局下载缓存：' + CachedUvCacheDir + '（与其他 uv 项目共享，谨慎勾选）',
        '', 0, False, True, False, False, nil);

    NoteLabel := TNewStaticText.Create(Form);
    NoteLabel.Parent := Form;
    NoteLabel.Left := ScaleX(16);
    NoteLabel.Top := ScaleY(324);
    NoteLabel.Width := ScaleX(588);
    NoteLabel.Height := ScaleY(46);
    NoteLabel.AutoSize := False;
    NoteLabel.WordWrap := True;
    NoteLabel.Caption := '不勾选的项目将安全保留；本项目不安装也不修改 WSL/VSL。选定后点击“确认并继续卸载”开始清理。';

    BtnSelectAll := TNewButton.Create(Form);
    BtnSelectAll.Parent := Form;
    BtnSelectAll.Left := ScaleX(16);
    BtnSelectAll.Top := ScaleY(384);
    BtnSelectAll.Width := ScaleX(72);
    BtnSelectAll.Height := ScaleY(28);
    BtnSelectAll.Caption := '全选';
    BtnSelectAll.OnClick := @OnSelectAllClick;

    BtnSelectNone := TNewButton.Create(Form);
    BtnSelectNone.Parent := Form;
    BtnSelectNone.Left := ScaleX(96);
    BtnSelectNone.Top := ScaleY(384);
    BtnSelectNone.Width := ScaleX(84);
    BtnSelectNone.Height := ScaleY(28);
    BtnSelectNone.Caption := '取消全选';
    BtnSelectNone.OnClick := @OnSelectNoneClick;

    BtnKeepAll := TNewButton.Create(Form);
    BtnKeepAll.Parent := Form;
    BtnKeepAll.Left := ScaleX(300);
    BtnKeepAll.Top := ScaleY(384);
    BtnKeepAll.Width := ScaleX(156);
    BtnKeepAll.Height := ScaleY(28);
    BtnKeepAll.Caption := '全部保留，仅卸载程序';
    BtnKeepAll.ModalResult := mrCancel;
    BtnKeepAll.Cancel := True;

    BtnConfirm := TNewButton.Create(Form);
    BtnConfirm.Parent := Form;
    BtnConfirm.Left := ScaleX(464);
    BtnConfirm.Top := ScaleY(384);
    BtnConfirm.Width := ScaleX(140);
    BtnConfirm.Height := ScaleY(28);
    BtnConfirm.Caption := '确认并继续卸载';
    BtnConfirm.ModalResult := mrOk;
    BtnConfirm.Default := True;

    if Form.ShowModal = mrOk then
    begin
      if IdxPrefs >= 0 then
        OptCleanPrefs := UninstallCheckList.Checked[IdxPrefs];
      if IdxLocalVenv >= 0 then
        OptCleanLocalVenv := UninstallCheckList.Checked[IdxLocalVenv];
      if IdxExternalVenv >= 0 then
        OptCleanExternalVenv := UninstallCheckList.Checked[IdxExternalVenv];
      if IdxModels >= 0 then
        OptCleanModels := UninstallCheckList.Checked[IdxModels];
      if IdxSongsAndConfig >= 0 then
        OptCleanSongsAndConfig := UninstallCheckList.Checked[IdxSongsAndConfig];
      if IdxUserData >= 0 then
        OptCleanUserData := UninstallCheckList.Checked[IdxUserData];
      if IdxFirewall >= 0 then
        OptCleanFirewall := UninstallCheckList.Checked[IdxFirewall];
      if IdxUvCache >= 0 then
        OptCleanUvCache := UninstallCheckList.Checked[IdxUvCache];
    end
    else
    begin
      ResetAllCleanupOptions();
    end;
  finally
    UninstallCheckList := nil;
    Form.Free;
  end;
end;

procedure SafeDeleteDir(const DirPath: String);
var
  NormDir: String;
begin
  NormDir := NormalizeLocalPath(DirPath);
  if (NormDir <> '') and DirExists(NormDir) and (not IsReparsePoint(NormDir)) then
    DelTree(NormDir, True, True, True);
end;

procedure SafeDeleteFile(const FilePath: String);
var
  NormFile: String;
begin
  NormFile := NormalizeLocalPath(FilePath);
  if (NormFile <> '') and FileExists(NormFile) and (not IsReparsePoint(NormFile)) then
    DeleteFile(NormFile);
end;

procedure CleanUserTempUtaeEntries();
var
  TempDir, BaseTemp, FullPath: String;
  FindRec: TFindRec;
begin
  TempDir := NormalizeLocalPath(GetEnv('TEMP'));
  if TempDir = '' then
    TempDir := NormalizeLocalPath(GetEnv('TMP'));
  if (TempDir = '') or (not DirExists(TempDir)) or IsReparsePoint(TempDir) then
    Exit;

  BaseTemp := AddBackslash(TempDir);
  if FindFirst(BaseTemp + 'utae_*', FindRec) then
  begin
    try
      repeat
        if (FindRec.Name <> '.') and (FindRec.Name <> '..') then
        begin
          FullPath := BaseTemp + FindRec.Name;
          if not IsReparsePoint(FullPath) then
          begin
            if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
              DelTree(FullPath, True, True, True)
            else
              DeleteFile(FullPath);
          end;
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  end;
end;

procedure RemoveScopedFirewallRule();
var
  ExePath, NetshParams: String;
  ResultCode: Integer;
begin
  ExePath := ExpandConstant('{app}\utae.exe');
  NetshParams := 'advfirewall firewall delete rule name="Utae LAN Sync" program="' + ExePath + '"';

  if IsAdmin() or UninstallSilent then
  begin
    Exec(ExpandConstant('{sys}\netsh.exe'), NetshParams, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end
  else
  begin
    ShellExec('runas', ExpandConstant('{sys}\netsh.exe'), NetshParams, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  DataDirSafe: Boolean;
  BaseDataDir, ExpectedUvCache: String;
begin
  if CurUninstallStep = usUninstall then
  begin
    CachedUtaeDataDir := DetectSavedUtaeDataDir();
    CachedExternalVenvDir := DetectExternalVenvDir();
    CachedUvCacheDir := NormalizeLocalPath(ExpandConstant('{localappdata}\uv\cache'));

    if UninstallSilent then
    begin
      ResetAllCleanupOptions();
      OptCleanLocalVenv := True;
    end
    else
    begin
      ShowUninstallOptionsDialog();
    end;
  end
  else if CurUninstallStep = usPostUninstall then
  begin
    // 1. 应用偏好、临时文件与残留缓存
    if OptCleanPrefs then
    begin
      SafeDeleteDir(ExpandConstant('{userappdata}\com.utae\utae'));
      RemoveDir(ExpandConstant('{userappdata}\com.utae'));
      SafeDeleteDir(ExpandConstant('{localappdata}\com.utae\utae'));
      RemoveDir(ExpandConstant('{localappdata}\com.utae'));
      CleanUserTempUtaeEntries();
    end;

    // 2. 安装目录内的 Python 虚拟环境
    if OptCleanLocalVenv then
      SafeDeleteDir(ExpandConstant('{app}\engine\.venv'));

    // 3. 外部手动指定的 Utae 虚拟环境（二次校验安全锁）
    if OptCleanExternalVenv and (CachedExternalVenvDir <> '') and IsSafeVenvDir(CachedExternalVenvDir) then
      SafeDeleteDir(CachedExternalVenvDir);

    // 4-7. 外置 Utae_Data 分项清理（删除前先做二次安全校验）
    DataDirSafe := (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir);
    if DataDirSafe then
    begin
      BaseDataDir := AddBackslash(CachedUtaeDataDir);

      if OptCleanModels then
        SafeDeleteDir(BaseDataDir + 'models');

      if OptCleanSongsAndConfig then
      begin
        SafeDeleteDir(BaseDataDir + 'songs');
        SafeDeleteFile(BaseDataDir + 'library_index.json');
        SafeDeleteFile(BaseDataDir + 'library_index.json.tmp');
        SafeDeleteFile(BaseDataDir + 'config.json');
        SafeDeleteFile(BaseDataDir + 'config.json.tmp');
      end;

      if OptCleanUserData then
        SafeDeleteDir(BaseDataDir + 'user_data');

      if (CompareText(ExtractFileName(CachedUtaeDataDir), 'Utae_Data') = 0) and
         DirExists(CachedUtaeDataDir) and
         (not IsReparsePoint(CachedUtaeDataDir)) then
        RemoveDir(CachedUtaeDataDir);
    end;

    // 8. 按安装路径精准删除 Windows 防火墙规则
    if OptCleanFirewall then
      RemoveScopedFirewallRule();

    // 9. 共享 uv 全局下载缓存
    ExpectedUvCache := NormalizeLocalPath(ExpandConstant('{localappdata}\uv\cache'));
    if OptCleanUvCache and
       (CachedUvCacheDir <> '') and
       (CompareText(CachedUvCacheDir, ExpectedUvCache) = 0) then
      SafeDeleteDir(CachedUvCacheDir);

    // 10. 清理空的安装目录外壳
    RemoveDir(ExpandConstant('{app}\engine\core'));
    RemoveDir(ExpandConstant('{app}\engine'));
    RemoveDir(ExpandConstant('{app}'));
  end;
end;
